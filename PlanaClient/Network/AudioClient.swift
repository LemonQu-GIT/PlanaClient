import Foundation
import AVFoundation
import simd

/// 音频对讲：麦克风上行 16kHz mono（PC 端 Whisper 转写）；下行 48kHz stereo
/// s16 PCM 整段接收（audio_begin: 声明总字节数），手机端下混 mono 后经
/// AVAudioEngine + AVAudioEnvironmentNode 做 HRTF 空间化播放。
///
/// 空间音频：声源位置由 PC 低频上报（model_pos JSON，模型发声点的 ARKit
/// 世界坐标），监听者用 ARKit 相机变换逐帧刷新——每帧把声源世界坐标变换到
/// 相机局部系（+Y 上、-Z 朝前，与 Apple 3D 音频约定一致）直接作为声源位置，
/// 监听者保持在原点。转头时局部坐标随帧更新，声像严格钉在模型的世界方向；
/// 模型位置 10Hz 低频更新只影响模型自身移动的实时性（模型移动很慢，足够）。
///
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
    // 空间化节点：playerNode -> environmentNode -> mainMixerNode，
    // 声源位置/监听者按上面的约定更新（渲染算法 .HRTF 在 playerNode 上设置）
    private let environmentNode = AVAudioEnvironmentNode()
    // 上行（麦克风→PC）16kHz mono s16：与 server.py 的 ASR 采样率对应
    private let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    // 播放格式 48kHz mono s16：线上是 48kHz stereo s16（与 server.py 的
    // BGM_SAMPLE_RATE 对应），但双声道内容是 PC 端 mono 复制展开的，
    // 进环境节点前下混回 mono（HRTF 定位要 mono 声源）
    private let playerFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 1, interleaved: true)!
    // 模型发声点在 ARKit 世界坐标的位置（米）；未收到 model_pos 时默认正前方 2m
    // （等价于无声像偏置，行为与旧版一致）
    private var modelWorldPosition = SIMD3<Float>(0, 0, -2)
    // 最近一帧 ARKit 相机变换（updateListenerTransform 逐帧刷新）
    private var listenerTransform = matrix_identity_float4x4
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
        engine.attach(environmentNode)
        // playerNode -> 环境节点（HRTF 空间化 + 距离衰减）-> 主混音
        engine.connect(playerNode, to: environmentNode, format: playerFormat)
        engine.connect(environmentNode, to: engine.mainMixerNode, format: nil)
        playerNode.renderingAlgorithm = .HRTF
        // 距离衰减：AR 典型距离 1.5~3m，指数衰减（ref/dist^rolloff）别太陡，
        // 模型走远会自然变小声但不足以完全听不见
        let attenuation = environmentNode.distanceAttenuationParameters
        attenuation.distanceAttenuationModel = .exponential
        attenuation.referenceDistance = 1.0
        attenuation.rolloffFactor = 1.0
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
                if text.hasPrefix("{") {
                    handleControlMessage(text)
                } else {
                    beginIncomingAudio(text)
                }
            case .data(let data):
                receiveAudioChunk(data)
            @unknown default:
                break
            }
        }
    }

    /// PC 下发的 JSON 控制消息：目前只有 model_pos（模型发声点 ARKit 世界坐标，
    /// Godot 经 /control 上报、Python 转发，约 10Hz）。未知类型静默忽略。
    private func handleControlMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              payload["type"] as? String == "model_pos",
              let values = payload["p"] as? [Any], values.count == 3 else { return }
        let xyz = values.compactMap { ($0 as? NSNumber)?.doubleValue }
        guard xyz.count == 3, xyz.allSatisfy({ $0.isFinite }) else { return }
        modelWorldPosition = SIMD3(Float(xyz[0]), Float(xyz[1]), Float(xyz[2]))
        updateSourcePosition()
    }

    /// ARKit 相机变换（60fps，经 ContentView 从 ARKit 线程切到主线程）。
    /// 只存位姿，声源位置换算在 updateSourcePosition 统一做。
    func updateListenerTransform(_ transform: simd_float4x4) {
        listenerTransform = transform
        updateSourcePosition()
    }

    /// 把声源世界坐标变换到相机局部系（+Y 上、-Z 朝前，ARKit 与 Apple 3D 音频
    /// 坐标约定一致），直接作为声源位置；监听者固定在原点。转头时逐帧刷新，
    /// 声像保持钉在模型的世界方向上。位姿/属性设置对渲染线程是安全的。
    private func updateSourcePosition() {
        let local = listenerTransform.inverse * SIMD4<Float>(
            modelWorldPosition.x, modelWorldPosition.y, modelWorldPosition.z, 1)
        playerNode.position = AVAudio3DPoint(x: local.x, y: local.y, z: local.z)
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
        // 线上是 48k stereo s16（PC 端 mono 复制展开，L/R 一致），取均值下混成
        // mono 喂空间化渲染器；HRTF 定位要求 mono 声源
        let bytesPerFrame = MemoryLayout<Int16>.size * 2
        let frames = data.count / bytesPerFrame
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: playerFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let source = base.assumingMemoryBound(to: Int16.self)
            let destination = buffer.int16ChannelData![0]
            for index in 0..<Int(frames) {
                destination[index] = Int16((Int32(source[index * 2]) + Int32(source[index * 2 + 1])) >> 1)
            }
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
