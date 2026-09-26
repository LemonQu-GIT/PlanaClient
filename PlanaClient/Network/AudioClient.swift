import Foundation
import AVFoundation

/// 音频对讲：麦克风上行 16kHz mono（PC 端 Whisper 转写）；下行 48kHz stereo
/// s16 PCM 整段接收（audio_begin: 声明总字节数），收齐后经 AVAudioEngine 播放。
/// 与传感器/回传使用独立的 WebSocket 连接，小音频包不会被大 JPEG 帧阻塞。
///
/// 引擎生命周期（重连闪退修复）：AVAudioEngine 的节点图只在 init 里搭建一次
/// （attach + connect），之后断开/重连只做 engine.stop()/start()。旧版每次连接
/// 都 attach→connect→installTap→start、断开时 detach→removeTap→stop，反复重建
/// 引擎图在时序敏感时会触发 AVAudioEngine 内部断言直接闪退（偶现于快速重连）。
/// 输入 tap 也跨连接保留（引擎停止期间不会回调），仅在硬件格式变化时重装。
@MainActor
final class AudioClient: ObservableObject {
    @Published private(set) var isConnected = false

    private var task: URLSessionWebSocketTask?
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    // 上行（麦克风→PC）16kHz mono s16：与 server.py 的 ASR 采样率对应
    private let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    // 下行（PC→扬声器）48kHz stereo s16：与 server.py 的 BGM_SAMPLE_RATE 对应
    private let playerFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 2, interleaved: true)!
    private let playbackPrefetchFrames: AVAudioFrameCount = 38400 // 0.8s @ 48kHz
    private var pendingPlayback: [AVAudioPCMBuffer] = []
    private var pendingPlaybackFrames: AVAudioFrameCount = 0
    private var playbackStarted = false
    private var playbackStartTask: Task<Void, Never>?
    private var playbackActive = false
    private var incomingAudio = Data()
    private var incomingAudioExpectedBytes = 0
    private var engineRunning = false
    private var pendingSends = 0
    // 当前已安装输入 tap 的格式；nil 表示尚未安装（如麦克风权限未授予）
    private var inputTapFormat: AVAudioFormat?

    /// tap 回调线程与主线程共享的转换器容器（tap 在音频线程执行，不能碰 MainActor 状态）
    private final class MicConverterBox {
        var converter: AVAudioConverter?
    }
    private let micConverterBox = MicConverterBox()

    init() {
        // 节点图一次搭建，终身复用：引擎未运行时也可以 attach/connect（官方推荐用法）
        engine.attach(playerNode)
        // 48k int16 输入给播放节点，引擎会自动适配硬件输出格式
        engine.connect(playerNode, to: engine.mainMixerNode, format: playerFormat)
    }

    func connect(to urlText: String) {
        guard let url = URL(string: urlText), url.host != nil else { return }
        disconnect()
        let task = URLSession.shared.webSocketTask(with: url)
        self.task = task
        task.resume()
        isConnected = true

        // 麦克风权限请求（首次会弹窗）与接收循环并行：
        // isConnected 与收包循环立即生效，引擎就绪前到达的音频直接丢弃（避免弹窗结束后堆积补播）
        Task { await requestMicPermissionAndStart() }
        Task {
            do {
                try await receiveLoop(from: task)
            } catch {
                guard self.task === task else { return }
                self.disconnect()
            }
        }
    }

    func disconnect() {
        // 统一用无条件 cancel：cancel(with:) 在握手未完成时有已知崩溃风险
        task?.cancel()
        task = nil
        isConnected = false
        stopEngine()
    }

    // MARK: - 麦克风采集

    private func requestMicPermissionAndStart() async {
        let granted: Bool = await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
        if !granted {
            print("audio: microphone permission denied (playback only)")
        }
        // 弹窗期间连接可能已断开且未重连：此时不再启动引擎空跑
        guard self.task != nil else { return }
        startEngine(recordEnabled: granted)
    }

    private func startEngine(recordEnabled: Bool) {
        guard !engineRunning else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            if recordEnabled {
                // default 避免 voiceChat 把下行语音限制到语音带宽并产生额外处理。
                // allowBluetoothA2DP：蓝牙时输出走高音质 A2DP（麦克风回落到手机内置）；
                // 不用 .allowBluetooth，否则 playAndRecord 会切到 HFP 通话音质。
                try session.setCategory(.playAndRecord, mode: .default,
                                        options: [.defaultToSpeaker, .allowBluetoothA2DP])
            } else {
                try session.setCategory(.playback, mode: .default)
            }
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
        } catch {
            print("audio: session setup failed: \(error.localizedDescription)")
            return
        }

        if recordEnabled {
            // 输入节点 tap 的格式必须与硬件输入格式（如 48kHz float32 mono）的采样率/通道数
            // 完全一致，否则 installTap 直接抛 ObjC 异常闪退：
            //   required condition is false: format.sampleRate == inputHWFormat.sampleRate
            // 16kHz 目标格式由 AVAudioConverter 重采样获得。
            let inputFormat = engine.inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0 else {
                print("audio: input format unavailable")
                return
            }
            reinstallInputTapIfNeeded(for: inputFormat)
        }
        do {
            try engine.start()
            playerNode.play()
            engineRunning = true
        } catch {
            print("audio: engine start failed: \(error.localizedDescription)")
        }
    }

    /// 格式没变就复用现有 tap；变了（如蓝牙切换采样率）才 remove+install。
    private func reinstallInputTapIfNeeded(for format: AVAudioFormat) {
        if let installed = inputTapFormat,
           installed.sampleRate == format.sampleRate,
           installed.channelCount == format.channelCount,
           installed.commonFormat == format.commonFormat {
            return
        }
        engine.inputNode.removeTap(onBus: 0)
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) {
            [weak self, targetFormat = self.pcmFormat, box = self.micConverterBox] buffer, _ in
            guard let self else { return }
            guard let converted = AudioClient.convert(buffer, to: targetFormat, using: box),
                  let pcm = converted.int16ChannelData, converted.frameLength > 0 else { return }
            let data = Data(bytes: pcm[0], count: Int(converted.frameLength) * MemoryLayout<Int16>.size)
            Task { @MainActor in self.send(data) }
        }
        inputTapFormat = format
    }

    private func stopEngine() {
        playbackStartTask?.cancel()
        playbackStartTask = nil
        pendingPlayback.removeAll(keepingCapacity: false)
        pendingPlaybackFrames = 0
        playbackStarted = false
        playbackActive = false
        incomingAudio.removeAll(keepingCapacity: false)
        incomingAudioExpectedBytes = 0
        if engineRunning {
            playerNode.stop()
            engine.stop()
            engineRunning = false
        }
        micConverterBox.converter = nil
        pendingSends = 0
    }

    // MARK: - 收发

    /// 硬件采样率（如 48k float32）重采样到 16k mono s16。tap 回调在音频线程执行，
    /// 必须保持 nonisolated：只通过参数访问状态（MicConverterBox），不直接读 self 的 MainActor 属性。
    private nonisolated static func convert(
        _ buffer: AVAudioPCMBuffer, to target: AVAudioFormat, using box: MicConverterBox
    ) -> AVAudioPCMBuffer? {
        let converter: AVAudioConverter
        if let existing = box.converter, existing.inputFormat == buffer.format {
            converter = existing
        } else {
            guard let created = AVAudioConverter(from: buffer.format, to: target) else { return nil }
            box.converter = created
            converter = created
        }
        let ratio = target.sampleRate / max(buffer.format.sampleRate, 1)
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        // AVAudioConverterInputBlock 签名：(inNumberOfPackets: AVAudioPacketCount,
        //   ioStatus: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer?
        // 只有 2 个参数；状态指针在第 2 位，别写成第 1 个（那是 UInt32 包计数）
        let status = converter.convert(to: out, error: &error) { _, ioStatus in
            if fed {
                ioStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            ioStatus.pointee = .haveData
            return buffer
        }
        // 关键：降采样时"当前块喂完"是常态，convert 返回 .inputRanDry 且 out 里
        // 已含本块应产出的全部输出（滤波器群延迟除外）。只认 .haveData 会把这些
        // 部分输出整块丢弃——这正是旧版实测吞掉约 70% 样本（256kbps 剩 76kbps）的原因。
        guard status == .haveData || status == .inputRanDry, error == nil, out.frameLength > 0 else { return nil }
        return out
    }

    func send(_ data: Data) {
        guard isConnected, !playbackActive, let task else { return }
        // 网络跟不上就丢新块：最多积压 8 块（32ms/块 ≈ 256ms），绝不反压采集线程
        guard pendingSends < 8 else { return }
        pendingSends += 1
        task.send(.data(data)) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.pendingSends = max(self.pendingSends - 1, 0)
            }
        }
    }

    private func receiveLoop(from task: URLSessionWebSocketTask) async throws {
        while self.task === task {
            let message = try await task.receive()
            switch message {
            case .string(let text):
                beginIncomingAudio(text)
            case .data(let data):
                receiveAudioChunk(data)
            @unknown default:
                break
            }
        }
    }

    private func beginIncomingAudio(_ text: String) {
        guard text.hasPrefix("audio_begin:"),
              let expected = Int(text.dropFirst("audio_begin:".count)),
              expected > 0 else { return }
        incomingAudio.removeAll(keepingCapacity: true)
        incomingAudioExpectedBytes = expected
        incomingAudio.reserveCapacity(expected)
    }

    private func receiveAudioChunk(_ data: Data) {
        guard incomingAudioExpectedBytes > 0 else {
            // 没有合法 audio_begin 头就到达的二进制数据一律丢弃：
            // 旧版会把它当 PCM 播出，产生满音量噪音。
            print("audio: stray binary chunk dropped (\(data.count)B)")
            return
        }
        incomingAudio.append(data)
        guard incomingAudio.count >= incomingAudioExpectedBytes else { return }
        let completeAudio = incomingAudio.prefix(incomingAudioExpectedBytes)
        incomingAudio.removeAll(keepingCapacity: true)
        incomingAudioExpectedBytes = 0
        schedulePlayback(Data(completeAudio))
    }

    private func schedulePlayback(_ data: Data) {
        guard engineRunning else { return }
        let bytesPerFrame = MemoryLayout<Int16>.size * 2
        let frames = data.count / bytesPerFrame
        let samples = data.count / MemoryLayout<Int16>.size
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: playerFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            buffer.int16ChannelData![0].update(
                from: base.assumingMemoryBound(to: Int16.self), count: samples)
        }
        if playbackStarted {
            scheduleBufferForPlayback(buffer)
            sendPlaybackAck()
            return
        }

        pendingPlayback.append(buffer)
        pendingPlaybackFrames += buffer.frameLength
        if pendingPlaybackFrames >= playbackPrefetchFrames {
            startPendingPlayback()
        } else if playbackStartTask == nil {
            // 短 TTS 也不能永久等不到完整预缓冲。
            playbackStartTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                self?.startPendingPlayback()
            }
        }
    }

    private func startPendingPlayback() {
        playbackStartTask = nil
        guard !playbackStarted, !pendingPlayback.isEmpty else { return }
        playbackStarted = true
        for buffer in pendingPlayback {
            scheduleBufferForPlayback(buffer)
        }
        sendPlaybackAck()
        pendingPlayback.removeAll(keepingCapacity: true)
        pendingPlaybackFrames = 0
    }

    private func scheduleBufferForPlayback(_ buffer: AVAudioPCMBuffer) {
        playbackActive = true
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) {
            [weak self] _ in
            Task { @MainActor in
                self?.playbackActive = false
            }
        }
    }

    private func sendPlaybackAck() {
        guard let task else { return }
        task.send(.string("audio_ok")) { error in
            if let error {
                print("audio: playback ack failed: \(error.localizedDescription)")
            }
        }
    }
}
