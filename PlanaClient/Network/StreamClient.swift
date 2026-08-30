import Foundation
import UIKit

/// 订阅 stream_server.py 的 /subscribe 端点，接收 Godot 回传的 JPEG 帧。
@MainActor
final class StreamClient: ObservableObject {
    @Published private(set) var isConnected = false

    /// 每解码出一帧 JPEG 就回调一次（在 MainActor 上）。
    var onFrame: ((UIImage) -> Void)?

    private var task: URLSessionWebSocketTask?

    func connect(to urlText: String) {
        guard let url = URL(string: urlText), url.host != nil else { return }
        disconnect()
        let task = URLSession.shared.webSocketTask(with: url)
        self.task = task
        task.resume()

        Task {
            do {
                self.isConnected = true
                try await self.receiveLoop(from: task)
            } catch {
                guard self.task === task else { return }
                self.disconnect()
            }
        }
    }

    func disconnect() {
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        isConnected = false
    }

    private func receiveLoop(from task: URLSessionWebSocketTask) async throws {
        while self.task === task {
            let message = try await task.receive()
            guard case .data(let data) = message, let image = UIImage(data: data) else { continue }
            onFrame?(image)
        }
    }
}