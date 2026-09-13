import Foundation
import AVFoundation

/// 音频对讲：麦克风上行 16kHz（PC 端 Whisper 转写），PC 下行音频 24kHz（播放）。
/// 与传感器/回传使用独立的 WebSocket 连接，小音频包不会被大 JPEG 帧阻塞。
@MainActor
final class AudioClient: ObservableObject {
    @Published private(set) var isConnected = false

    private var task: URLSessionWebSocketTask?
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    // 上行（麦克风→PC）16kHz mono s16：与 server.py 的 ASR 采样率对应
    private let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    // 下行（PC→扬声器）24kHz mono s16：与 server.py 的 BGM_SAMPLE_RATE 对应，音乐 16k 会发闷
    private let playerFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true)!
    private var engineRunning = false
    private var pendingSends = 0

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
        // 24k int16 输入给播放节点，引擎会自动重采样到硬件输出格式
        engine.connect(playerNode, to: engine.mainMixerNode, format: playerFormat)

        if recordEnabled {
            // tap 直接请求 16k 目标格式，由引擎内部完成重采样。
            // 不要在手写 AVAudioConverter 里做"喂一块就 noDataNow"的实时重采样：
            // 降采样滤波需要跨多块积累，实测会吞掉约 70% 样本（256kbps 只剩 76kbps）。
            engine.inputNode.installTap(onBus: 0, bufferSize: 512, format: pcmFormat) {
                [weak self] buffer, _ in
                guard let self, let pcm = buffer.int16ChannelData, buffer.frameLength > 0 else { return }
                let data = Data(bytes: pcm[0], count: Int(buffer.frameLength) * MemoryLayout<Int16>.size)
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
        pendingSends = 0
    }

    // MARK: - 收发

    func send(_ data: Data) {
        guard isConnected, let task else { return }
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
            if case .data(let data) = message {
                schedulePlayback(data)
            }
        }
    }

    private func schedulePlayback(_ data: Data) {
        guard engineRunning else { return }
        let frames = data.count / MemoryLayout<Int16>.size
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: playerFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            buffer.int16ChannelData![0].update(
                from: base.assumingMemoryBound(to: Int16.self), count: frames)
        }
        playerNode.scheduleBuffer(buffer)
    }
}
