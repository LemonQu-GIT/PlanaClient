import Foundation
import AVFoundation

/// 音频对讲：麦克风 16kHz/16bit/单声道 PCM 经中继服务器 /audio 与 PC 互传。
/// 与传感器/回传使用独立的 WebSocket 连接，小音频包不会被大 JPEG 帧阻塞。
@MainActor
final class AudioClient: ObservableObject {
    @Published private(set) var isConnected = false

    private var task: URLSessionWebSocketTask?
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    // 16kHz mono s16 与 server.py 的 AUDIO_SAMPLE_RATE 对应；改采样率两端一起改
    private let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private let micConverterBox = MicConverterBox()
    private var engineRunning = false
    private var pendingSends = 0

    /// tap 回调线程与主线程共享的转换器容器（tap 在音频线程执行，不能碰 MainActor 状态）
    private final class MicConverterBox {
        var converter: AVAudioConverter?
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
        task?.cancel(with: .normalClosure, reason: nil)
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
                // playAndRecord + voiceChat：开启回声消除，iPhone 扬声器的声音不会回灌进麦克风
                try session.setCategory(.playAndRecord, mode: .voiceChat,
                                        options: [.defaultToSpeaker, .allowBluetooth])
            } else {
                try session.setCategory(.playback, mode: .default)
            }
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
        } catch {
            print("audio: session setup failed: \(error.localizedDescription)")
            return
        }

        engine.attach(playerNode)
        // 16k int16 输入给播放节点，引擎会自动重采样到硬件输出格式
        engine.connect(playerNode, to: engine.mainMixerNode, format: pcmFormat)

        if recordEnabled {
            let inputFormat = engine.inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0 else {
                engine.detach(playerNode)
                print("audio: input format unavailable")
                return
            }
            engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) {
                [weak self, targetFormat = self.pcmFormat, box = self.micConverterBox] buffer, _ in
                guard let self else { return }
                guard let converted = AudioClient.convert(buffer, to: targetFormat, using: box),
                      let pcm = converted.int16ChannelData, converted.frameLength > 0 else { return }
                let data = Data(bytes: pcm[0], count: Int(converted.frameLength) * MemoryLayout<Int16>.size)
                Task { @MainActor in self.send(data) }
            }
        }
        do {
            try engine.start()
            playerNode.play()
            engineRunning = true
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            engine.detach(playerNode)
            print("audio: engine start failed: \(error.localizedDescription)")
        }
    }

    private func stopEngine() {
        guard engineRunning else { return }
        engineRunning = false
        engine.inputNode.removeTap(onBus: 0)
        playerNode.stop()
        engine.stop()
        engine.detach(playerNode)
        micConverterBox.converter = nil
        pendingSends = 0
    }

    /// 重采样到 16k mono s16。tap 回调在音频线程执行，必须保持 nonisolated：
    /// 只通过参数访问状态（MicConverterBox），不直接读 self 的 MainActor 属性。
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
        guard status == .haveData, error == nil, out.frameLength > 0 else { return nil }
        return out
    }

    // MARK: - 收发

    func send(_ data: Data) {
        guard isConnected, let task else { return }
        // 网络跟不上就丢新块：最多积压 8 块（约 160ms），绝不反压采集线程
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
            if case .data(let data) = message {
                schedulePlayback(data)
            }
        }
    }

    private func schedulePlayback(_ data: Data) {
        guard engineRunning else { return }
        let frames = data.count / MemoryLayout<Int16>.size
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            buffer.int16ChannelData![0].update(
                from: base.assumingMemoryBound(to: Int16.self), count: frames)
        }
        playerNode.scheduleBuffer(buffer)
    }
}
