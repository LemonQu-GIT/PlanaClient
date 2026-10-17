import Foundation
import simd

struct SensorFrame {
    let timestamp: TimeInterval
    let camera: CameraInfo
    let trackingState: String
    let jpegData: Data
    let depth: DepthPayload?
    /// 房间标记（方案 B 的物理锚点）在本会话里的位姿。
    /// 没检测到过标记时为 nil；检测到后即使暂时离开视野，也继续带着最后一次有效变换。
    let marker: MarkerInfo?
    var motion: MotionSample?
}

struct MarkerInfo: Codable {
    /// ARReferenceImage.name，用于区分房间/更换标记
    let id: String
    /// ARKit 世界坐标（列主序，与 CameraInfo.transform 相同）
    let transform: Matrix4x4
    /// 此刻标记是否仍在画面里被跟踪
    let visible: Bool
    /// 打印出来的物理宽度（米）
    let physicalWidth: Float
    /// 距最后一次真正看到标记的秒数
    let age: TimeInterval
}

struct CameraInfo: Codable {
    let width: Int
    let height: Int
    /// 原始 capturedImage 分辨率（如 1920x1440）。intrinsics 以此分辨率表达，
    /// PC 端据此把 fx 换算成竖屏垂直 FOV：2*atan(rawWidth/2/fx)。
    let rawWidth: Int
    let rawHeight: Int
    let intrinsics: Matrix3x3
    let transform: Matrix4x4
    let pose: CameraPose
}

struct CameraPose: Codable {
    let position: [Float]
    let quaternion: [Float]

    init(_ matrix: simd_float4x4) {
        position = [matrix.columns.3.x, matrix.columns.3.y, matrix.columns.3.z]
        let rotationMatrix = simd_float3x3(
            SIMD3(matrix.columns.0.x, matrix.columns.0.y, matrix.columns.0.z),
            SIMD3(matrix.columns.1.x, matrix.columns.1.y, matrix.columns.1.z),
            SIMD3(matrix.columns.2.x, matrix.columns.2.y, matrix.columns.2.z)
        )
        let rotation = simd_quatf(rotationMatrix)
        quaternion = [rotation.vector.x, rotation.vector.y, rotation.vector.z, rotation.vector.w]
    }
}

struct DepthPayload: Codable {
    let width: Int
    let height: Int
    /// 深度编码：当前为 "float16"（半精度位模式，小端），由 ARSessionManager 生成；
    /// PC 端中继转发前会再压一层 zlib 并改写为 "float16-zlib"。
    let encoding: String
    /// 已编码的深度字节流（不含元数据）
    let encoded: Data
}

struct MotionSample: Codable {
    let timestamp: TimeInterval
    let acceleration: [Double]
    let gyro: [Double]
    let attitudeQuaternion: [Double]
}

struct Matrix3x3: Codable {
    let values: [Float]

    init(_ matrix: simd_float3x3) {
        values = [
            matrix.columns.0.x, matrix.columns.0.y, matrix.columns.0.z,
            matrix.columns.1.x, matrix.columns.1.y, matrix.columns.1.z,
            matrix.columns.2.x, matrix.columns.2.y, matrix.columns.2.z
        ]
    }
}

struct Matrix4x4: Codable {
    let values: [Float]

    init(_ matrix: simd_float4x4) {
        values = [
            matrix.columns.0.x, matrix.columns.0.y, matrix.columns.0.z, matrix.columns.0.w,
            matrix.columns.1.x, matrix.columns.1.y, matrix.columns.1.z, matrix.columns.1.w,
            matrix.columns.2.x, matrix.columns.2.y, matrix.columns.2.z, matrix.columns.2.w,
            matrix.columns.3.x, matrix.columns.3.y, matrix.columns.3.z, matrix.columns.3.w
        ]
    }

}
