import CoreMotion
import Foundation

final class MotionManager: ObservableObject {
    @Published var statusText = "Stopped"

    private let manager = CMMotionManager()
    private let queue = OperationQueue()
    private(set) var latestMotion: MotionSample?

    func start() {
        guard manager.isDeviceMotionAvailable else {
            statusText = "Unavailable"
            return
        }

        manager.deviceMotionUpdateInterval = 1.0 / 60.0
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            self.latestMotion = MotionSample(
                timestamp: motion.timestamp,
                acceleration: [
                    motion.userAcceleration.x,
                    motion.userAcceleration.y,
                    motion.userAcceleration.z
                ],
                gyro: [
                    motion.rotationRate.x,
                    motion.rotationRate.y,
                    motion.rotationRate.z
                ],
                attitudeQuaternion: [
                    motion.attitude.quaternion.x,
                    motion.attitude.quaternion.y,
                    motion.attitude.quaternion.z,
                    motion.attitude.quaternion.w
                ]
            )

            DispatchQueue.main.async {
                self.statusText = "Streaming"
            }
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
        statusText = "Stopped"
    }
}
