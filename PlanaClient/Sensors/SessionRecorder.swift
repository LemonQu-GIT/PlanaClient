import ARKit
import CoreImage
import Darwin
import Foundation
import QuartzCore
import zlib

/// 传感器会话录制器：把手机侧的全部输入（相机原生 2K@60fps、LiDAR 深度、
/// ARKit 位姿/内参/标记、IMU、触摸、串流设置、麦克风整句）录成一个 .plnarec
/// 文件，传到电脑后用 PlanaServer 的 `server.py --replay 文件` 当作"虚拟手机"
/// 离线回放，等价于真机在线。
///
/// 文件格式（详见仓库 README，单文件流式追加，容器字段全部小端）：
///   头 = magic "PLNAREC1" + u32 LE 头 JSON 长 + JSON
///   记录 = u32 LE payloadLen + u8 channel + f64 LE t(相对起点秒) + payload
/// frame 载荷与 /phone 线格式完全一致（BE u32 元数据长 + JSON + JPEG + 深度），
/// 仅深度在录制端先 zlib 压缩（元数据 depth.encoding = "float16-zlib"，
/// 与 PC 中继转发给 Godot 的编码相同；压缩失败回落原始 float16）。
///
/// 线程模型：写盘全部在私有串行队列上。captureFrame 由 ARKit 回调线程调用，
/// 只打时间戳后异步派发——像素缓冲被 FrameSample 保留到队列处理完，JPEG 编码
/// /深度转换/zlib 都不占用 ARKit 线程，对串流路径零影响（编码跟不上 60fps 时
/// ARKit 会自行丢帧，与线上背压行为一致）。触摸/设置/音频事件由主线程调用，
/// 同样只派发不阻塞。
///
/// 录制不依赖连接状态：断网时 AR 会话与麦克风由 SensorAppState 本地拉起，
/// 本类只管把喂进来的事件按时间轴落盘。
final class SessionRecorder: ObservableObject {
    /// 通道号（与 README 格式表一致，回放端按此分发）
    private enum Channel {
        static let frame: UInt8 = 1
        static let touch: UInt8 = 2
        static let settings: UInt8 = 3
        static let speechStart: UInt8 = 4
        static let asrBegin: UInt8 = 5
        static let asrChunk: UInt8 = 6
        static let asrEnd: UInt8 = 7
        static let stop: UInt8 = 8
        /// 连续麦克风 PCM（16kHz mono s16le）：不走 VAD，只要在录制就一直落盘，
        /// 环境音/未成句的话都保留（4~7 只覆盖 VAD 命中的整句，供 ASR 回放用）
        static let mic: UInt8 = 9
    }

    /// 一帧的待录采样。像素缓冲在结构体里被持有，直到录制队列编码完成
    /// （ARKit 的缓冲池有限：编码线程落后太多会让 ARKit 丢新帧，属预期背压）。
    struct FrameSample {
        let pixelBuffer: CVPixelBuffer
        let depthBuffer: CVPixelBuffer?
        /// ARKit 帧时间戳（进元数据，pose_tracker 用它的差分）
        let timestamp: TimeInterval
        /// 相机信息按原生分辨率表达（录制固定不缩放，等价串流 2K 档）
        let camera: CameraInfo
        let trackingState: String
        let marker: MarkerInfo?
        let motion: MotionSample?
    }

    static let jpegQuality: CGFloat = 0.5

    // MARK: - 对 UI 发布的状态（主线程写）

    @Published private(set) var isRecording = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var bytes: Int64 = 0
    @Published private(set) var frames = 0
    /// 最近一次录制完成（或 app 退出兜底收尾）的文件；停止后 UI 提供分享
    @Published private(set) var lastFileURL: URL?

    // MARK: - 内部状态

    private let queue = DispatchQueue(label: "plana.session-recorder", qos: .userInitiated)
    /// 录制专用的 CIContext：与串流路径（ARSessionManager）各一个，互不抢上下文
    private let ciContext = CIContext()
    private let lock = NSLock()
    /// 快速通道标志：active 与 startClock 都在锁内读写（ARKit 线程读、主线程写）
    private var active = false
    private var startClock: TimeInterval = 0
    private var fileHandle: FileHandle?
    private var fileURL: URL?
    private var bytesWritten: Int64 = 0
    private var frameTotal = 0
    private var lastPublishAt: TimeInterval = 0
    private var timer: Timer?

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    /// 事件时间戳（相对录制起点的秒）。必须在事件发生线程同步取值，
    /// 不能等队列写入时再取（队列积压会系统性偏晚）。
    private func eventTime() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return active ? CACurrentMediaTime() - startClock : 0
    }

    // MARK: - 启停

    func start() {
        lock.lock()
        guard !active else {
            lock.unlock()
            return
        }
        active = true
        startClock = CACurrentMediaTime()
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.openFile()
            self.publishStats(force: true)
        }

        isRecording = true
        elapsed = 0
        bytes = 0
        frames = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.elapsed = self.eventTime()
        }
    }

    func stop() {
        lock.lock()
        guard active else {
            lock.unlock()
            return
        }
        active = false
        let t = CACurrentMediaTime() - startClock
        lock.unlock()
        timer?.invalidate()
        timer = nil
        isRecording = false

        queue.async { [weak self] in
            guard let self else { return }
            // 干净结束标记（回放端可据此区分"录完了"与"半截文件"）
            if let handle = self.fileHandle {
                self.writeRecord(handle: handle, channel: Channel.stop, t: t, payload: Data())
                try? handle.close()
            }
            let url = self.fileURL
            self.fileHandle = nil
            self.fileURL = nil
            self.publishStats(force: true)
            DispatchQueue.main.async {
                self.lastFileURL = url
            }
        }
    }

    // MARK: - 帧录制（ARKit 回调线程调用）

    func captureFrame(_ sample: FrameSample) {
        guard isActive else { return }
        let t = eventTime()
        queue.async { [weak self] in
            guard let self, self.isActive, let handle = self.fileHandle else { return }
            self.encodeAndWriteFrame(sample, t: t, handle: handle)
        }
    }

    /// 编码并落盘一帧（录制队列上执行）：竖屏取向 + 原生分辨率 JPEG，
    /// 深度 float32→float16 位模式 + zlib；打包成与 /phone 相同的线格式。
    private func encodeAndWriteFrame(_ sample: FrameSample, t: TimeInterval, handle: FileHandle) {
        let image = CIImage(cvPixelBuffer: sample.pixelBuffer).oriented(.right)
        guard let jpeg = ciContext.jpegRepresentation(
            of: image,
            colorSpace: CGColorSpaceCreateDeviceRGB(),
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: Self.jpegQuality]
        ) else { return }

        var depthMetadata: DepthMetadata?
        var depthBytes = Data()
        if let depth = ARSessionManager.makeDepthPayload(from: sample.depthBuffer) {
            if let packed = Zlib.compress(depth.encoded) {
                depthMetadata = DepthMetadata(width: depth.width, height: depth.height, encoding: "float16-zlib")
                depthBytes = packed
            } else {
                depthMetadata = DepthMetadata(width: depth.width, height: depth.height, encoding: "float16")
                depthBytes = depth.encoded
            }
        }

        let metadata = FrameMetadata(
            type: "frame",
            protocolVersion: 1,
            timestamp: sample.timestamp,
            camera: sample.camera,
            trackingState: sample.trackingState,
            imageByteCount: jpeg.count,
            imageEncoding: "jpeg",
            depth: depthMetadata,
            depthByteCount: depthBytes.count,
            marker: sample.marker,
            motion: sample.motion
        )
        guard let metadataData = try? JSONEncoder().encode(metadata) else { return }

        // 线格式包：[BE u32 元数据长][元数据 JSON][JPEG][深度]
        var packet = Data(capacity: 4 + metadataData.count + jpeg.count + depthBytes.count)
        Self.appendUInt32BE(&packet, UInt32(metadataData.count))
        packet.append(metadataData)
        packet.append(jpeg)
        if !depthBytes.isEmpty {
            packet.append(depthBytes)
        }

        writeRecord(handle: handle, channel: Channel.frame, t: t, payload: packet)
        frameTotal += 1
    }

    // MARK: - 事件录制（主线程调用）

    func appendTouch(_ packet: TouchPacket) {
        guard let data = try? JSONEncoder().encode(packet) else { return }
        append(channel: Channel.touch, payload: data)
    }

    func appendSettings(_ jsonText: String) {
        append(channel: Channel.settings, payload: Data(jsonText.utf8))
    }

    func appendSpeechStart() {
        append(channel: Channel.speechStart, payload: Data())
    }

    /// 载荷 = ASCII 十进制的整句总字节数（回放端据此拼 asr_begin:<N>）
    func appendUtteranceBegin(byteCount: Int) {
        append(channel: Channel.asrBegin, payload: Data(String(byteCount).utf8))
    }

    func appendUtteranceChunk(_ data: Data) {
        append(channel: Channel.asrChunk, payload: data)
    }

    func appendUtteranceEnd() {
        append(channel: Channel.asrEnd, payload: Data())
    }

    /// 连续麦克风 PCM（16kHz mono s16le，与 asr_chunk 同格式）：VAD 之外的
    /// 全程环境音/半句话也落盘。频率 ≈ 每 1024 硬件帧一块（~21ms），单块 <1KB。
    func appendMicChunk(_ data: Data) {
        append(channel: Channel.mic, payload: data)
    }

    private func append(channel: UInt8, payload: Data) {
        guard isActive else { return }
        let t = eventTime()
        queue.async { [weak self] in
            guard let self, let handle = self.fileHandle else { return }
            self.writeRecord(handle: handle, channel: channel, t: t, payload: payload)
        }
    }

    // MARK: - 文件写入（录制队列）

    private func openFile() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = documents.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let stamp = Self.fileNameFormatter.string(from: Date())
        var url = directory.appendingPathComponent("Recording_\(stamp).plnarec")
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("Recording_\(stamp)_\(suffix).plnarec")
            suffix += 1
        }

        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: url.path) else {
            print("recorder: cannot open file \(url.path)")
            return
        }
        fileHandle = handle
        fileURL = url
        bytesWritten = 0
        frameTotal = 0

        // 文件头：magic + u32 LE JSON 长 + JSON
        let header: [String: Any] = [
            "formatVersion": 1,
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "deviceModel": Self.deviceModel(),
            "iosVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            "jpegQuality": Double(Self.jpegQuality),
        ]
        let jsonData = (try? JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])) ?? Data()
        var head = Data()
        head.append(contentsOf: Array(Self.magic.utf8))
        Self.appendLE(&head, UInt32(jsonData.count))
        head.append(jsonData)
        handle.write(head)
        bytesWritten += Int64(head.count)
    }

    private func writeRecord(handle: FileHandle, channel: UInt8, t: TimeInterval, payload: Data) {
        var record = Data(capacity: 13 + payload.count)
        Self.appendLE(&record, UInt32(payload.count))
        record.append(channel)
        Self.appendLE(&record, t)
        record.append(payload)
        handle.write(record)
        bytesWritten += Int64(record.count)
        publishStats()
    }

    /// 状态节流发布（0.5s）：写盘高频，不能逐条触发 objectWillChange
    private func publishStats(force: Bool = false) {
        let now = CACurrentMediaTime()
        guard force || now - lastPublishAt >= 0.5 else { return }
        lastPublishAt = now
        let bytes = bytesWritten
        let frames = frameTotal
        DispatchQueue.main.async {
            self.bytes = bytes
            self.frames = frames
        }
    }

    // MARK: - 小工具

    private static let magic = "PLNAREC1"

    private static let fileNameFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter
    }()

    private static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    private static func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        let little = value.littleEndian
        withUnsafeBytes(of: little) { data.append(contentsOf: $0) }
    }

    private static func appendLE(_ data: inout Data, _ value: Double) {
        let little = value.bitPattern.littleEndian
        withUnsafeBytes(of: little) { data.append(contentsOf: $0) }
    }

    private static func deviceModel() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: &systemInfo.machine) { raw -> String in
            let bytes = raw.bindMemory(to: CChar.self)
            return String(cString: bytes.baseAddress!)
        }
    }
}

/// zlib 压缩（zlib 格式，与 Python `zlib.compress` 兼容，回放端直接解）。
/// 深度 98KB/帧在 level 1 下不到 1ms，LiDAR 深度图平滑，通常能压掉一半体积。
enum Zlib {
    static func compress(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        // compressBound 等价上限：n + n/1000 + 12
        var dest = [UInt8](repeating: 0, count: data.count + data.count / 1000 + 512)
        var destLen = uLong(dest.count)
        let result = data.withUnsafeBytes { raw -> Int32 in
            guard let source = raw.bindMemory(to: Bytef.self).baseAddress else { return Z_BUF_ERROR }
            return compress2(&dest, &destLen, source, uLong(data.count), 1)
        }
        guard result == Z_OK else { return nil }
        return Data(dest.prefix(Int(destLen)))
    }
}
