import ARKit
import CoreImage
import ImageIO
import UIKit

final class ARSessionManager: NSObject, ObservableObject, ARSessionDelegate {
    let session = ARSession()

    @Published var trackingStateText = "Starting"
    @Published var hasDepth = false
    @Published var framesPerSecond = 0
    /// 房间标记（桌面黑白卡片）是否已锁定为本会话锚点；检测到后还需
    /// 手机稳定数秒才置位（见 updateMarkerStabilization）；YOLO 空间记忆依赖它
    @Published var markerDetected = false
    @Published var markerStateText = "Marker: searching"

    var isStreaming = true
    var onFrame: ((SensorFrame) -> Void)?
    // 每帧（ARKit 60fps）回调当前相机变换，供空间音频做监听者位姿；
    // 在 ARKit 内部线程调用，消费方自行切线程（避开 30fps 的发送门控）
    var onCameraTransform: ((simd_float4x4) -> Void)?
    // 录制钩子（SessionRecorder）：每帧必达——录制固定原生 2K@60fps，
    // 不受下方串流 fps 门控；回调在 ARKit 内部线程，录制器内部异步落盘
    var onRecordFrame: ((ARFrame) -> Void)?

    // 相机画面发送上限：ARKit 原始帧为 1920x1440，长边超过上限时等比缩小（GPU 侧，
    // 开销极小）；上限即手机端"传出分辨率"档位（2K=2560 会被钳制到原生 1920）。
    // 由 SensorAppState 依据用户设置写入。
    var cameraLongEdgeLimit: CGFloat = 1280
    // 传出帧率：30 = 每 2 帧发 1 帧，60 = 全发（ARKit 相机帧率为 60fps）
    var outgoingFps = 30
    private static let jpegQuality: CGFloat = 0.5

    private let ciContext = CIContext()
    private var lastSecond = Date()
    private var frameCount = 0
    private var sentFrameCount = 0

    // —— 标记稳定锁定参数（真机可调）——
    /// 检测到标记后要求手机保持稳定的时长（秒），到点才锁定房间锚点
    private static let markerHoldDuration: TimeInterval = 3.0
    /// 相对窗口起点，相机朝向偏转超过此角度（弧度）视为大幅晃动，重置计时
    private static let markerShakeAngle: Float = 5 * .pi / 180
    /// 相对窗口起点，相机平移超过此距离（米）视为大幅晃动，重置计时
    private static let markerShakeDistance: Float = 0.03

    // 房间标记锚点：检测到标记后不立刻锁定——刚检测到时手机往往还在晃，
    // ARKit 的位姿估计也偏粗。先经过稳定窗口（见 updateMarkerStabilization），
    // 窗口内对标记位姿逐帧采样，到点取平均并冻结为本会话唯一锚点；
    // YOLO 用它把 ARKit 坐标换算到“标记坐标系”，冻结保证已存的房间
    // 坐标不随锚点漂移。短暂移出视野时保留冻结位姿（age 递增）。
    private var markerAnchor: ARImageAnchor?
    private var markerTransform: simd_float4x4?
    private var markerLastSeen = 0.0
    private var markerLocked = false

    // 稳定窗口状态（检测到 → 锁定之间），只在 ARSession 回调线程访问
    private var stabilizeReference: simd_float4x4?
    private var stabilizeStart: TimeInterval = 0
    private var sampleCount = 0
    private var samplePosSum = SIMD3<Float>.zero
    private var sampleQuatSum = SIMD4<Float>.zero
    private var firstSampleQuat: SIMD4<Float>?
    /// 上次显示的剩余秒数：文字只在秒数变化时刷新，避免每帧刷 UI
    private var shownRemaining = -1

    override init() {
        super.init()
        session.delegate = self
    }

    func start() {
        // 每次连接都会重新 run（resetTracking）：旧会话的标记位姿作废，
        // 必须重新在画面里看到标记，YOLO 才能继续用房间坐标。
        markerAnchor = nil
        markerTransform = nil
        markerLastSeen = 0
        markerLocked = false
        stabilizeReference = nil
        shownRemaining = -1
        updateMarkerUI(detected: false)

        let configuration = ARWorldTrackingConfiguration()
        configuration.worldAlignment = .gravity

        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            configuration.frameSemantics.insert(.sceneDepth)
        }
        // 方案 B：桌面标记（ARReferenceImage）定义房间坐标系。
        // 不依赖 ARWorldMap 的重定位，每次启动只要看一眼标记即可。
        if let marker = Self.makeMarkerReference() {
            configuration.detectionImages = [marker]
            configuration.maximumNumberOfTrackedImages = 1
        } else {
            print("ARSessionManager: marker image not found in asset catalog")
        }

        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }

    func stop() {
        session.pause()
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        onCameraTransform?(frame.camera.transform)
        updateStats(frame)
        updateMarkerStabilization(frame)

        // 录制：每帧必达（固定原生分辨率 60fps），放在串流门控之前
        onRecordFrame?(frame)

        guard isStreaming else { return }

        // 传出帧率由设置决定：30fps 隔帧发送，60fps 全发
        sentFrameCount += 1
        guard sentFrameCount % (outgoingFps >= 60 ? 1 : 2) == 0 else { return }

        guard let jpeg = makeJPEG(from: frame.capturedImage) else { return }
        let depthPayload = Self.makeDepthPayload(from: frame.sceneDepth?.depthMap)
        let cameraTransform = frame.camera.transform
        let scaledSize = scaledCameraSize(of: frame.capturedImage)
        let sensorFrame = SensorFrame(
            timestamp: frame.timestamp,
            camera: CameraInfo(
                width: Int(scaledSize.width),
                height: Int(scaledSize.height),
                rawWidth: CVPixelBufferGetWidth(frame.capturedImage),
                rawHeight: CVPixelBufferGetHeight(frame.capturedImage),
                intrinsics: Matrix3x3(frame.camera.intrinsics),
                transform: Matrix4x4(cameraTransform),
                pose: CameraPose(cameraTransform)
            ),
            trackingState: trackingStateText,
            jpegData: jpeg,
            depth: depthPayload,
            marker: currentMarkerInfo(),
            motion: nil
        )

        onFrame?(sensorFrame)
    }

    // MARK: - 录制采样

    /// 为录制器组装一帧采样（ARKit 回调线程调用，只做轻量元数据打包）。
    /// 相机信息按原生分辨率表达（录制固定不缩放，语义与串流 2K 档一致：
    /// width/height = 竖屏取向后的原始尺寸，rawWidth/rawHeight = 横向传感器
    /// 原始分辨率，intrinsics 以 raw 分辨率表达）；JPEG 编码/深度转换在
    /// SessionRecorder 自己的队列上完成，不占 ARKit 线程。
    func makeRecordSample(from frame: ARFrame, motion: MotionSample?) -> SessionRecorder.FrameSample {
        let orientedSize = CIImage(cvPixelBuffer: frame.capturedImage)
            .oriented(.right)
            .extent.size
        return SessionRecorder.FrameSample(
            pixelBuffer: frame.capturedImage,
            depthBuffer: frame.sceneDepth?.depthMap,
            timestamp: frame.timestamp,
            camera: CameraInfo(
                width: Int(orientedSize.width),
                height: Int(orientedSize.height),
                rawWidth: CVPixelBufferGetWidth(frame.capturedImage),
                rawHeight: CVPixelBufferGetHeight(frame.capturedImage),
                intrinsics: Matrix3x3(frame.camera.intrinsics),
                transform: Matrix4x4(frame.camera.transform),
                pose: CameraPose(frame.camera.transform)
            ),
            trackingState: trackingStateText,
            marker: currentMarkerInfo(),
            motion: motion
        )
    }

    // MARK: - 房间标记（ARImageAnchor）

    // 语义：marker 是“本会话的房间锚点”，不是“此刻在不在画面里”。
    // 检测到 → 稳定窗口（倒数、晃动重置、采样平均）→ 锁定后一直显示
    // Marker: OK；ARKit 掉出画面也保留冻结位姿，YOLO 继续拿它换算房间
    // 坐标。只有 start() 重置 ARSession 才回到 searching，等待下一次检测。

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        for anchor in anchors {
            guard let imageAnchor = anchor as? ARImageAnchor else { continue }
            markerAnchor = imageAnchor
            markerLastSeen = Date().timeIntervalSinceReferenceDate
            // 已锁定过就不重新开窗：会话中途的重检测不改动冻结的锚点
            if markerLocked { continue }
            markerTransform = imageAnchor.transform
            // 不立刻锁定：下一帧相机回调里开稳定窗口
            stabilizeReference = nil
            shownRemaining = -1
            setMarkerText("Marker: hold \(Int(Self.markerHoldDuration))s")
        }
    }

    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        for anchor in anchors {
            guard let imageAnchor = anchor as? ARImageAnchor else { continue }
            markerAnchor = imageAnchor
            if imageAnchor.isTracked {
                markerLastSeen = Date().timeIntervalSinceReferenceDate
                // 锁定前跟随最新估计供稳定窗口采样；锁定后冻结
                if !markerLocked {
                    markerTransform = imageAnchor.transform
                }
            }
        }
    }

    /// 本会话锁定的房间锚点位姿；稳定窗口结束前为 nil（下游尚不可用）。
    /// 离开视野后仍返回冻结的平均位姿（AR 世界在本会话内连续），age 判断新鲜度。
    private func currentMarkerInfo() -> MarkerInfo? {
        guard markerLocked, let anchor = markerAnchor, let transform = markerTransform else {
            return nil
        }
        let age = Date().timeIntervalSinceReferenceDate - markerLastSeen
        return MarkerInfo(
            id: anchor.referenceImage.name ?? "plana-room-marker-v1",
            transform: Matrix4x4(transform),
            visible: anchor.isTracked,
            physicalWidth: Float(anchor.referenceImage.physicalSize.width),
            age: max(0, age)
        )
    }

    private func updateMarkerUI(detected: Bool) {
        DispatchQueue.main.async {
            self.markerDetected = detected
            self.markerStateText = detected ? "Marker: OK" : "Marker: searching"
        }
    }

    // MARK: - 标记稳定锁定

    // 检测到标记 ≠ 房间锚点就绪：刚检测到时手机常还在晃，ARKit 的标记
    // 位姿估计也偏粗。流程：检测到 → 手机相对窗口起点稳定满
    // markerHoldDuration 秒（期间文字倒数剩余秒数；大幅晃动或标记掉出
    // 视野就重置计时）→ 窗口内逐帧采样取平均 → 冻结为本会话唯一锚点。

    /// 每帧驱动稳定窗口：开窗/重置、采样、倒数文字、到点锁定。
    private func updateMarkerStabilization(_ frame: ARFrame) {
        guard let anchor = markerAnchor, !markerLocked else { return }
        let camera = frame.camera.transform

        if stabilizeReference == nil {
            beginStabilizeWindow(camera, at: frame.timestamp)
            return
        }
        // 大幅晃动（朝向/位置偏离窗口起点）或标记掉出视野：重置计时
        if !anchor.isTracked || Self.isCameraShaking(camera, from: stabilizeReference!) {
            beginStabilizeWindow(camera, at: frame.timestamp)
            return
        }
        if let live = markerTransform {
            accumulateMarkerSample(live)
        }
        let elapsed = frame.timestamp - stabilizeStart
        let remaining = Int((Self.markerHoldDuration - elapsed).rounded(.up))
        if remaining != shownRemaining {
            shownRemaining = remaining
            setMarkerText("Marker: hold \(remaining)s")
        }
        if elapsed >= Self.markerHoldDuration {
            lockMarker()
        }
    }

    private func beginStabilizeWindow(_ camera: simd_float4x4, at time: TimeInterval) {
        stabilizeReference = camera
        stabilizeStart = time
        sampleCount = 0
        samplePosSum = SIMD3<Float>.zero
        sampleQuatSum = SIMD4<Float>.zero
        firstSampleQuat = nil
        // 持续晃动时每帧都会走到这里，只在秒数变化时才刷 UI
        let full = Int(Self.markerHoldDuration)
        if shownRemaining != full {
            shownRemaining = full
            setMarkerText("Marker: hold \(full)s")
        }
    }

    private func accumulateMarkerSample(_ transform: simd_float4x4) {
        let quat = Self.rotationQuat(transform).vector
        if let first = firstSampleQuat {
            // 四元数 q 与 -q 表示同一姿态：符号不统一就平均会相互抵消，
            // 先统一到首样本所在半球再累加
            let dot = quat.x*first.x + quat.y*first.y + quat.z*first.z + quat.w*first.w
            sampleQuatSum = dot < 0 ? sampleQuatSum - quat : sampleQuatSum + quat
        } else {
            firstSampleQuat = quat
            sampleQuatSum = quat
        }
        samplePosSum += SIMD3(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)
        sampleCount += 1
    }

    /// 窗口到点：采样平均（位置算术平均，旋转四元数平均后归一）冻结为锚点
    private func lockMarker() {
        if sampleCount > 0 {
            var quat = sampleQuatSum / Float(sampleCount)
            let length = (quat.x*quat.x + quat.y*quat.y + quat.z*quat.z + quat.w*quat.w).squareRoot()
            if length > 0 {
                quat /= length
            }
            var averaged = simd_float4x4(simd_quatf(ix: quat.x, iy: quat.y, iz: quat.z, r: quat.w))
            let position = samplePosSum / Float(sampleCount)
            averaged.columns.3 = SIMD4(position.x, position.y, position.z, 1)
            markerTransform = averaged
        }
        markerLocked = true
        stabilizeReference = nil
        updateMarkerUI(detected: true)
    }

    /// 相机相对窗口起点的朝向/位置偏差是否超过晃动阈值
    private static func isCameraShaking(_ camera: simd_float4x4, from reference: simd_float4x4) -> Bool {
        let qc = rotationQuat(camera).vector
        let qr = rotationQuat(reference).vector
        let dot = min(1, abs(qc.x*qr.x + qc.y*qr.y + qc.z*qr.z + qc.w*qr.w))
        let angle = 2 * acos(dot)
        let dx = camera.columns.3.x - reference.columns.3.x
        let dy = camera.columns.3.y - reference.columns.3.y
        let dz = camera.columns.3.z - reference.columns.3.z
        let distance = (dx*dx + dy*dy + dz*dz).squareRoot()
        return angle > markerShakeAngle || distance > markerShakeDistance
    }

    /// 与 CameraPose 相同的取法：先抽 3x3 旋转再转四元数
    private static func rotationQuat(_ m: simd_float4x4) -> simd_quatf {
        let rotation = simd_float3x3(
            SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z),
            SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
            SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z)
        )
        return simd_quatf(rotation)
    }

    private func setMarkerText(_ text: String) {
        DispatchQueue.main.async {
            self.markerStateText = text
        }
    }

    /// 从 Assets.xcassets 加载打印用的黑白标记。
    /// physicalWidth = 0.18m：打印时按 A4 100% 输出，标记外沿正好 180mm
    ///（PDF 里留了 15mm 页边距，避开普通打印机不可打印区域）。
    private static func makeMarkerReference() -> ARReferenceImage? {
        guard let image = UIImage(named: "PlanaRoomMarker"),
              let cgImage = image.cgImage else {
            return nil
        }
        let reference = ARReferenceImage(
            cgImage, orientation: .up, physicalWidth: 0.18)
        reference.name = "plana-room-marker-v1"
        return reference
    }

    private func updateStats(_ frame: ARFrame) {
        DispatchQueue.main.async {
            self.hasDepth = frame.sceneDepth?.depthMap != nil
            self.trackingStateText = frame.camera.trackingState.shortText
        }

        frameCount += 1
        let now = Date()
        if now.timeIntervalSince(lastSecond) >= 1 {
            let fps = frameCount
            frameCount = 0
            lastSecond = now
            DispatchQueue.main.async {
                self.framesPerSecond = fps
            }
        }
    }

    // 竖屏帧（oriented(.right) 后）长边若超上限则等比缩小，GPU 侧完成，开销极小
    private func scaledCameraImage(_ image: CIImage) -> CIImage {
        let longEdge = max(image.extent.width, image.extent.height)
        guard longEdge > cameraLongEdgeLimit else { return image }
        let ratio = cameraLongEdgeLimit / longEdge
        let scaled = image.transformed(by: CGAffineTransform(scaleX: ratio, y: ratio))
        // 归一化 extent 原点到 (0,0)，保证 jpegRepresentation 输出区域正确
        return scaled.transformed(by: CGAffineTransform(
            translationX: -scaled.extent.minX, y: -scaled.extent.minY))
    }

    /// 缩放后实际发送的图像尺寸（用于元数据，保持与 JPEG 像素一致）
    private func scaledCameraSize(of pixelBuffer: CVPixelBuffer) -> CGSize {
        let oriented = CIImage(cvPixelBuffer: pixelBuffer).oriented(.right)
        return scaledCameraImage(oriented).extent.size
    }

    private func makeJPEG(from pixelBuffer: CVPixelBuffer) -> Data? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        return ciContext.jpegRepresentation(
            of: scaledCameraImage(image.oriented(.right)),
            colorSpace: colorSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: Self.jpegQuality]
        )
    }

    /// float32 深度 → float16 位模式。串流路径与录制器共用（录制器在自己的
    /// 队列上调用，像素缓冲由调用方持有）。static：不依赖实例状态。
    static func makeDepthPayload(from pixelBuffer: CVPixelBuffer?) -> DepthPayload? {
        guard let pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }

        // float32 -> float16 位模式：深度值域 0.1~10m 时半精度误差 <1mm，
        // 远小于 LiDAR 自身 ±5mm 噪声，体积直接减半（196KB -> 98KB）。
        // 进一步的 zlib 压缩由 PC 端中继完成（见 server.py）。
        var halves = [UInt16](repeating: 0, count: width * height)
        var index = 0
        for y in 0..<height {
            let row = baseAddress.advanced(by: y * rowBytes).assumingMemoryBound(to: Float32.self)
            for x in 0..<width {
                halves[index] = Float16(row[x]).bitPattern
                index += 1
            }
        }

        return DepthPayload(
            width: width,
            height: height,
            encoding: "float16",
            encoded: halves.withUnsafeBufferPointer { Data(buffer: $0) }
        )
    }
}

private extension ARCamera.TrackingState {
    var shortText: String {
        switch self {
        case .normal:
            return "Normal"
        case .notAvailable:
            return "Unavailable"
        case .limited(let reason):
            switch reason {
            case .excessiveMotion:
                return "Limited: Motion"
            case .insufficientFeatures:
                return "Limited: Features"
            case .initializing:
                return "Initializing"
            case .relocalizing:
                return "Relocalizing"
            @unknown default:
                return "Limited"
            }
        }
    }
}
