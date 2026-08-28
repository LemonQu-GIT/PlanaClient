import Foundation

enum PacketBuilder {
    static func makeFramePacket(_ frame: SensorFrame) throws -> Data {
        let metadata = FrameMetadata(
            type: "frame",
            protocolVersion: 1,
            timestamp: frame.timestamp,
            camera: frame.camera,
            trackingState: frame.trackingState,
            imageByteCount: frame.jpegData.count,
            imageEncoding: "jpeg",
            depth: frame.depth.map { DepthMetadata(width: $0.width, height: $0.height, encoding: "float32-meters") },
            depthByteCount: (frame.depth?.metersFloat32.count ?? 0) * MemoryLayout<Float32>.size,
            motion: frame.motion
        )

        let metadataData = try JSONEncoder().encode(metadata)
        var output = Data()
        output.append(contentsOf: UInt32(metadataData.count).bigEndianBytes)
        output.append(metadataData)
        output.append(frame.jpegData)

        if let depth = frame.depth {
            var depthValues = depth.metersFloat32
            let depthData = depthValues.withUnsafeBytes { Data($0) }
            output.append(depthData)
        }

        return output
    }
}

struct FrameMetadata: Codable {
    let type: String
    let protocolVersion: Int
    let timestamp: TimeInterval
    let camera: CameraInfo
    let trackingState: String
    let imageByteCount: Int
    let imageEncoding: String
    let depth: DepthMetadata?
    let depthByteCount: Int
    let motion: MotionSample?
}

struct DepthMetadata: Codable {
    let width: Int
    let height: Int
    let encoding: String
}

private extension UInt32 {
    var bigEndianBytes: [UInt8] {
        [
            UInt8((self >> 24) & 0xff),
            UInt8((self >> 16) & 0xff),
            UInt8((self >> 8) & 0xff),
            UInt8(self & 0xff)
        ]
    }
}
