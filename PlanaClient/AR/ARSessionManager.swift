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
        updateStats(frame)

        guard isStreaming else { return }

        // Keep the first build conservative for Wi-Fi and free sideload testing.
        sentFrameCount += 1
        guard sentFrameCount % 2 == 0 else { return }

        guard let jpeg = makeJPEG(from: frame.capturedImage) else { return }
        let depthPayload = makeDepthPayload(from: frame.sceneDepth?.depthMap)
        let cameraTransform = frame.camera.transform
        let sensorFrame = SensorFrame(
            timestamp: frame.timestamp,
            camera: CameraInfo(
                width: CVPixelBufferGetWidth(frame.capturedImage),
                height: CVPixelBufferGetHeight(frame.capturedImage),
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

    private func makeJPEG(from pixelBuffer: CVPixelBuffer) -> Data? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        return ciContext.jpegRepresentation(
            of: image.oriented(.right),
            colorSpace: colorSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.55]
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

        var values = [Float]()
        values.reserveCapacity(width * height)

        for y in 0..<height {
            let row = baseAddress.advanced(by: y * rowBytes).assumingMemoryBound(to: Float32.self)
            for x in 0..<width {
                values.append(row[x])
            }
        }

        return DepthPayload(width: width, height: height, metersFloat32: values)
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
