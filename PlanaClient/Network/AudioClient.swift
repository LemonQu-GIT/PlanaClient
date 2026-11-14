import Foundation
import AVFoundation
import simd

/// 音频对讲：麦克风上行 16kHz mono（带端侧 VAD，说完一句才上传，PC 端整句
/// Whisper 转写）；下行 48kHz stereo s16 PCM 整段接收（audio_begin: 声明总
/// 字节数），手机端下混 mono 后经 AVAudioEngine + AVAudioEnvironmentNode 做
/// HRTF 空间化播放。
///
/// 语音感应（VAD）：tap 转换出的每个块都算 RMS，平时只维护最近 2s 的预滚
/// 缓冲；RMS 超过阈值即认为开口说话（预滚并入整句，把开口前的声音也带上），
/// 确认开口时先发一条 "speech_start" 文本（AI 去抖用），低于阈值持续
/// silenceHoldSec 判为说完，截掉尾部静音后按
/// asr_begin:<总字节数> -> 二进制分块 -> asr_end 整句上传。下行播放期间
/// 麦克风只会收到 TTS 回声，期间丢弃块并清空 VAD 状态，播完再静默一小段
/// （echoGuardSec）滤掉房间回声尾巴，防止把回声当成说话。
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
/// 录制器需要的音频事件（与上行协议一一对应，顺序即线上顺序）。
/// 断网录制时也会照常产生（本地 VAD 照跑，只是不上传）。
enum AudioRecordEvent {
    case speechStart
    case utteranceBegin(byteCount: Int)
    case utteranceChunk(Data)
    case utteranceEnd
}

@MainActor
final class AudioClient: ObservableObject {
    @Published private(set) var isConnected = false

    /// 录制钩子：语音事件逐个喂给 SessionRecorder（由 SensorAppState 接线）
    var onRecordEvent: ((AudioRecordEvent) -> Void)?
    /// 录制钩子：连续麦克风 PCM（16kHz mono s16，VAD 之前的一切有效块）。
    /// 下行播放期间的回声块不回调（与 ASR 路径同口径，避免 TTS 灌进麦克风轨）。
    var onMicChunk: ((Data) -> Void)?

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
    // 当前已安装输入 tap 的格式；nil 表示尚未安装（如麦克风权限未授予）
    private var inputTapFormat: AVAudioFormat?

    // MARK: - 语音感应（VAD）参数与状态
    // 数值按真机实测调整：阈值对麦克风增益和环境噪音敏感

    private enum VadConfig {
        /// 触发"开始说话"的 RMS 阈值（0..1，口径与 PC 端 _rms 一致：sqrt(均方)/32768）
        static let startThreshold: Float = 0.02
        /// 低于阈值持续多久判为说完一句（同时决定回应延迟，别太长）
        static let silenceHoldSec: Double = 2.0
        /// 触发时回溯的预滚时长（把开口前 2s 的声音也带上）
        static let preRollSec: Double = 2.0
        /// 句尾保留的静音余量，避免截掉收尾的轻音
        static let tailPadSec: Double = 0.3
        /// 单句时长上限，防止一直出声导致永远不上传（超时强制成句）
        static let maxUtteranceSec: Double = 30.0
        /// 下行播放结束后的静默期，滤掉房间回声尾巴误触发
        static let echoGuardSec: Double = 0.3
    }

    private enum VadState { case idle, speaking }
    private var vadState: VadState = .idle
    // 预滚缓冲：chunk 列表 + 已攒帧数，保持最近 preRollSec 的音频
    private var preRoll: [Data] = []
    private var preRollFrames = 0
    // 正在积累的整句（含预滚）+ 末尾连续静音帧数 + 段内最后一个有声块的结束位置
    private var utterance: [Data] = []
    private var utteranceFrames = 0
    private var silenceFrames = 0
    private var lastVoiceFrames = 0
    private var isSendingUtterance = false
    // 下行播放结束时刻（systemUptime），配合 echoGuardSec 抑制回声误触发
    private var playbackEndedAt: TimeInterval = 0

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

    // MARK: - 录制用麦克风采集（不建立连接）

    /// 离线录制：只拉起引擎与输入 tap，不连 WebSocket。已连接时引擎本来
    /// 就在跑（startEngine 有幂等护栏），这里直接 no-op。
    func startCaptureOnly() {
        guard task == nil, !engineRunning else { return }
        Task {
            let granted: Bool = await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
            guard granted else {
                print("audio: microphone permission denied (recording capture disabled)")
                return
            }
            self.startEngine(recordEnabled: true)
        }
    }

    /// 离线录制结束：仅在从未连接过的情况下停引擎（连接场景由 disconnect 负责）
    func stopCaptureOnly() {
        guard task == nil else { return }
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
            Task { @MainActor in self.handleMicChunk(data) }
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
        playbackEndedAt = ProcessInfo.processInfo.systemUptime
        resetVad()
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

    // MARK: - 语音感应（VAD）与整句上传

    /// s16 PCM 块的 RMS 音量（0..1，口径与 PC 端 _rms 一致）
    private static func rms(of data: Data) -> Float {
        guard !data.isEmpty else { return 0 }
        return data.withUnsafeBytes { raw -> Float in
            let samples = raw.bindMemory(to: Int16.self)
            guard !samples.isEmpty else { return 0 }
            var acc: Double = 0
            for sample in samples {
                acc += Double(sample) * Double(sample)
            }
            return Float(min(1.0, (acc / Double(samples.count)).squareRoot() / 32768.0))
        }
    }

    /// tap 转出的 16k 块在主线程做 VAD：维护预滚 -> 触发成句 -> 句尾上传。
    /// 不再 guard isConnected：离线录制（startCaptureOnly）也要喂 VAD 与
    /// 录制事件；不在线时 sendUtterance 内部会跳过上传。
    private func handleMicChunk(_ data: Data) {
        // 下行播放期间麦克风收到的是 TTS 回声：整段丢弃并清空 VAD 状态，
        // 播完再静默一小段，滤掉房间回声尾巴
        let now = ProcessInfo.processInfo.systemUptime
        if playbackActive || now - playbackEndedAt < VadConfig.echoGuardSec {
            resetVad()
            return
        }
        let rms = AudioClient.rms(of: data)
        let frames = data.count / MemoryLayout<Int16>.size
        // 连续麦克风录制：过了回声闸门的块一律落盘（VAD 之外的也录）
        onMicChunk?(data)
        // 预滚缓冲始终维护：触发块先并入预滚，触发时整个预滚（含触发块）作为句子开头
        preRoll.append(data)
        preRollFrames += frames
        let preRollCapFrames = Int(VadConfig.preRollSec * pcmFormat.sampleRate)
        while preRollFrames > preRollCapFrames, let oldest = preRoll.first {
            preRollFrames -= oldest.count / MemoryLayout<Int16>.size
            preRoll.removeFirst()
        }
        switch vadState {
        case .idle:
            guard rms >= VadConfig.startThreshold else { return }
            vadState = .speaking
            utterance = preRoll
            utteranceFrames = preRollFrames
            preRoll.removeAll(keepingCapacity: true)
            preRollFrames = 0
            silenceFrames = 0
            lastVoiceFrames = utteranceFrames
            // 通知 PC 用户开口了：AI 侧据此进入"说话中"占位，去抖等待窗口不会
            // 在这句话转写完成前把触发交给 AI（见 relay/events.py 的去抖说明）
            onRecordEvent?(.speechStart)
            if let task {
                Task { try? await task.send(.string("speech_start")) }
            }
        case .speaking:
            utterance.append(data)
            utteranceFrames += frames
            if rms >= VadConfig.startThreshold {
                silenceFrames = 0
                lastVoiceFrames = utteranceFrames
            } else {
                silenceFrames += frames
                let spokenSec = Double(utteranceFrames) / pcmFormat.sampleRate
                let silenceSec = Double(silenceFrames) / pcmFormat.sampleRate
                if silenceSec >= VadConfig.silenceHoldSec || spokenSec >= VadConfig.maxUtteranceSec {
                    finishUtterance()
                }
            }
        }
    }

    private func resetVad() {
        vadState = .idle
        preRoll.removeAll(keepingCapacity: true)
        preRollFrames = 0
        utterance.removeAll(keepingCapacity: true)
        utteranceFrames = 0
        silenceFrames = 0
        lastVoiceFrames = 0
    }

    /// 句尾：截掉最后一个有声块之后的静音（只留 tailPadSec 余量）再上传，
    /// 尾部静音拖进 Whisper 容易编出幻觉字。
    private func finishUtterance() {
        vadState = .idle
        silenceFrames = 0
        let keepFrames = lastVoiceFrames + Int(VadConfig.tailPadSec * pcmFormat.sampleRate)
        var pcm = Data()
        pcm.reserveCapacity(keepFrames * MemoryLayout<Int16>.size)
        var keptFrames = 0
        for part in utterance {
            guard keptFrames < keepFrames else { break }
            let partFrames = part.count / MemoryLayout<Int16>.size
            if keptFrames + partFrames <= keepFrames {
                pcm.append(part)
                keptFrames += partFrames
            } else {
                pcm.append(part.prefix((keepFrames - keptFrames) * MemoryLayout<Int16>.size))
                keptFrames = keepFrames
            }
        }
        utterance.removeAll(keepingCapacity: true)
        utteranceFrames = 0
        lastVoiceFrames = 0
        // 预滚里是句尾静默期的音频：正常成句时清掉无损；
        // 超长强制成句时不清会让下一句带 2s 重复内容，转写出重复文本
        preRoll.removeAll(keepingCapacity: true)
        preRollFrames = 0
        guard pcm.count >= MemoryLayout<Int16>.size else { return }
        Task { await self.sendUtterance(pcm) }
    }

    /// 整句上传：asr_begin:<总字节数> -> 64KB 二进制分块 -> asr_end，
    /// PC 收齐后整句 Whisper 转写。await 每个 send 天然保序并施加背压。
    /// 录制：每个协议事件按"发送成功后"记账（离线不发送则直接记账），
    /// 保证录制文件里的协议序列 == PC 实际收到的序列。
    private func sendUtterance(_ pcm: Data) async {
        guard !isSendingUtterance, task != nil || onRecordEvent != nil else { return }
        isSendingUtterance = true
        defer { isSendingUtterance = false }
        let duration = Double(pcm.count) / 2 / pcmFormat.sampleRate
        print("audio: sending utterance \(String(format: "%.1f", duration))s")
        do {
            if let task {
                try await task.send(.string("asr_begin:\(pcm.count)"))
            }
            onRecordEvent?(.utteranceBegin(byteCount: pcm.count))
            let chunkBytes = 64 * 1024
            var offset = 0
            while offset < pcm.count {
                let end = min(offset + chunkBytes, pcm.count)
                let chunk = pcm.subdata(in: offset..<end)
                if let task {
                    try await task.send(.data(chunk))
                }
                onRecordEvent?(.utteranceChunk(chunk))
                offset = end
            }
            if let task {
                try await task.send(.string("asr_end"))
            }
            onRecordEvent?(.utteranceEnd)
        } catch {
            print("audio: utterance send failed: \(error.localizedDescription)")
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
                guard let self, self.playbackActive else { return }
                self.playbackActive = false
                self.playbackEndedAt = ProcessInfo.processInfo.systemUptime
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
