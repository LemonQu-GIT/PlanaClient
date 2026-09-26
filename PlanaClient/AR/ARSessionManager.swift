import ARKit
import CoreImage
import UIKit

final class ARSessionManager: NSObject, ObservableObject, ARSessionDelegate {
    let session = ARSession()

    @Published var trackingStateText = "Starting"
    @Published var hasDepth = false
    @Published var framesPerSecond = 0

    var isStreaming = true
    var onFrame: ((SensorFrame) -> Void)?
    // 每帧（ARKit 60fps）回调当前相机变换，供空间音频做监听者位姿；
    // 在 ARKit 内部线程调用，消费方自行切线程（避开 30fps 的发送门控）
    var onCameraTransform: ((simd_float4x4) -> Void)?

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

    override init() {
        super.init()
        session.delegate = self
    }

    func start() {
        let configuration = ARWorldTrackingConfiguration()
        configuration.worldAlignment = .gravity

        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            configuration.frameSemantics.insert(.sceneDepth)
        }

        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }

    func stop() {
        session.pause()
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        onCameraTransform?(frame.camera.transform)
        updateStats(frame)

        guard isStreaming else { return }

        // 传出帧率由设置决定：30fps 隔帧发送，60fps 全发
        sentFrameCount += 1
        guard sentFrameCount % (outgoingFps >= 60 ? 1 : 2) == 0 else { return }

        guard let jpeg = makeJPEG(from: frame.capturedImage) else { return }
        let depthPayload = makeDepthPayload(from: frame.sceneDepth?.depthMap)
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
            motion: nil
        )

        onFrame?(sensorFrame)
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

    private func makeDepthPayload(from pixelBuffer: CVPixelBuffer?) -> DepthPayload? {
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
