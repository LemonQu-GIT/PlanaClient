import Foundation
import simd

struct SensorFrame {
    let timestamp: TimeInterval
    let camera: CameraInfo
    let trackingState: String
    let jpegData: Data
    let depth: DepthPayload?
    var motion: MotionSample?
}

struct CameraInfo: Codable {
    let width: Int
    let height: Int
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
    let metersFloat32: [Float]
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
