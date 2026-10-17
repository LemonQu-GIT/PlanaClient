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
            depth: frame.depth.map { DepthMetadata(width: $0.width, height: $0.height, encoding: $0.encoding) },
            depthByteCount: frame.depth?.encoded.count ?? 0,
            marker: frame.marker,
            motion: frame.motion
        )

        let metadataData = try JSONEncoder().encode(metadata)
        var output = Data()
        output.append(contentsOf: UInt32(metadataData.count).bigEndianBytes)
        output.append(metadataData)
        output.append(frame.jpegData)

        if let depth = frame.depth {
            output.append(depth.encoded)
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
    /// 房间标记位姿（方案 B）；没检测到过标记时为 nil
    let marker: MarkerInfo?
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

// 手机端下发的串流设置（JSON 文本，经中继转发）：
//   camera -> 手机→PC 传感器流（手机本地生效，Godot 不消费）
//   return -> PC→手机 回传流（Godot frame_publisher 消费，quality 由码率自动算出）
// 分辨率统一用长边像素描述（竖屏流的长边是高度）。
struct StreamSettingsPacket: Codable {
    struct CameraConfig: Codable {
        let longSide: Int
        let fps: Int
    }

    struct ReturnConfig: Codable {
        let longSide: Int
        let fps: Int
        let bitrateMbps: Double
    }

    let type: String   // 固定 "stream_settings"
    let camera: CameraConfig
    let `return`: ReturnConfig
}

/// 分辨率档位：长边像素 + 展示名。2K 档在 iPhone 相机端会被钳制到原生 1920（不做放大）。
struct ResolutionOption: Identifiable {
    let label: String
    let longSide: Int
    var id: Int { longSide }

    static let all: [ResolutionOption] = [
        .init(label: "2K", longSide: 2560),
        .init(label: "1080p", longSide: 1920),
        .init(label: "720p", longSide: 1280),
        .init(label: "540p", longSide: 960)
    ]
}
