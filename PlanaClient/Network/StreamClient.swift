import Foundation
import UIKit
import ImageIO

/// 订阅统一中继服务器（server.py）的 /subscribe 端点，接收 Godot 回传的 JPEG 帧。
/// 同时负责两个面板指标：
///   framesPerSecond —— 每秒实际解码出的回传帧数（Godot 串流的真实帧率）
///   latencyMs       —— 流连接上的 WebSocket ping/pong 往返延迟
@MainActor
final class StreamClient: ObservableObject {
    @Published private(set) var isConnected = false
    @Published private(set) var framesPerSecond = 0
    @Published private(set) var latencyMs: Int?

    /// 每解码出一帧 JPEG 就回调一次（在主线程）。
    var onFrame: ((UIImage) -> Void)?

    private var task: URLSessionWebSocketTask?
    private var pingTask: Task<Void, Never>?
    private var receiveCount = 0
    private var lastStatsSecond = Date()

    func connect(to urlText: String) {
        guard let url = URL(string: urlText), url.host != nil else { return }
        disconnect()
        receiveCount = 0
        lastStatsSecond = Date()
        let task = URLSession.shared.webSocketTask(with: url)
        self.task = task
        task.resume()

        startPingLoop(task: task)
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
        // 统一用无条件 cancel：cancel(with:) 在握手未完成时有已知崩溃风险
        task?.cancel()
        task = nil
        pingTask?.cancel()
        pingTask = nil
        isConnected = false
        framesPerSecond = 0
        latencyMs = nil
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
                recordFrame()
                onFrame?(image)
            }
        }
    }

    private func recordFrame() {
        receiveCount += 1
        let now = Date()
        if now.timeIntervalSince(lastStatsSecond) >= 1 {
            framesPerSecond = receiveCount
            receiveCount = 0
            lastStatsSecond = now
        }
    }

    // MARK: - 延迟测量

    private func startPingLoop(task: URLSessionWebSocketTask) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, let self, self.task === task else { return }
                let rtt = await Self.measurePing(on: task)
                guard self.task === task else { return }
                self.latencyMs = rtt
            }
        }
    }

    /// ping RTT，3s 无响应按超时丢弃（返回 nil，面板显示 --）。
    /// sendPing 的 completion 不可取消，用 once-box 让 ping 与超时任务竞速，
    /// 只有先到者恢复 continuation，避免 TaskGroup 结构化等待把超时拖失效。
    private nonisolated static func measurePing(on task: URLSessionWebSocketTask) async -> Int? {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            private let cont: CheckedContinuation<Int?, Never>
            init(_ cont: CheckedContinuation<Int?, Never>) { self.cont = cont }
            func finish(_ value: Int?) {
                lock.lock()
                let first = !done
                done = true
                lock.unlock()
                if first { cont.resume(returning: value) }
            }
        }
        return await withCheckedContinuation { (cont: CheckedContinuation<Int?, Never>) in
            let once = Once(cont)
            let startedAt = Date()
            task.sendPing { error in
                once.finish(error == nil ? Int(Date().timeIntervalSince(startedAt) * 1000) : nil)
            }
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                once.finish(nil)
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
