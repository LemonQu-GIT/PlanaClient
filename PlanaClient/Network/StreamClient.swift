import Foundation
import UIKit
import ImageIO

/// 订阅统一中继服务器（server.py）的 /subscribe 端点，接收 Godot 回传的 JPEG 帧。
@MainActor
final class StreamClient: ObservableObject {
    @Published private(set) var isConnected = false

    /// 每解码出一帧 JPEG 就回调一次（在主线程）。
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
            guard case .data(let data) = message else { continue }
            // JPEG 解码挪到后台线程，避免画面复杂/帧较大时阻塞主线程导致 UI 卡死
            let image = await Task.detached(priority: .userInitiated) {
                StreamClient.decodeJPEG(data)
            }.value
            if let image {
                onFrame?(image)
            }
        }
    }

    /// 强制立即解码（在后台线程执行），返回的 UIImage 已包含解压后的位图。
    private nonisolated static func decodeJPEG(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, options) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}