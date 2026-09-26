import Foundation

@MainActor
final class WebSocketClient: ObservableObject {
    @Published private(set) var isConnected = false

    private var task: URLSessionWebSocketTask?
    private let encoder = JSONEncoder()
    // 传感器帧发送背压：上一帧还没发完就丢弃新帧（AR 数据贵新不贵全），
    // 否则网络拥塞时 task.send 挂起、每秒 30~60 个携带数百 KB 的 Task 无限堆积，内存暴涨
    private var frameSendInFlight = false

    func connect(to urlText: String) {
        guard let url = URL(string: urlText) else { return }
        disconnect()
        let task = URLSession.shared.webSocketTask(with: url)
        self.task = task
        task.resume()
        isConnected = false

        Task {
            do {
                try await sendHello()
                guard self.task === task else { return }
                isConnected = true
                try await receiveMessages(from: task)
            } catch {
                guard self.task === task else { return }
                disconnect()
            }
        }
    }

    func disconnect() {
        // 统一用无条件 cancel：cancel(with:.normalClosure) 在连接仍处于握手阶段时
        // 有已知的底层崩溃报告，快速断开->重连正是最容易踩中的路径
        task?.cancel()
        task = nil
        isConnected = false
        frameSendInFlight = false
    }

    func send(frame: SensorFrame) async {
        guard isConnected, let task, !frameSendInFlight else { return }
        frameSendInFlight = true
        defer { frameSendInFlight = false }

        do {
            let packet = try PacketBuilder.makeFramePacket(frame)
            try await task.send(.data(packet))
        } catch {
            disconnect()
        }
    }

    /// 触摸拖动事件（JSON 文本），经中继转发给 Godot
    func sendTouch(_ packet: TouchPacket) async {
        guard isConnected, let task else { return }
        do {
            let data = try encoder.encode(packet)
            guard let text = String(data: data, encoding: .utf8) else { return }
            try await task.send(.string(text))
        } catch {
            disconnect()
        }
    }

    /// 低频控制文本（串流设置等），经中继转发给 Godot
    func sendText(_ text: String) async {
        guard isConnected, let task else { return }
        try? await task.send(.string(text))
    }

    private func sendHello() async throws {
        guard let task else { throw URLError(.cancelled) }
        let hello = HelloPacket(type: "hello", protocolVersion: 1, client: "PlanaClient-iOS")
        let data = try encoder.encode(hello)
        guard let text = String(data: data, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
        try await task.send(.string(text))
    }

    private func receiveMessages(from task: URLSessionWebSocketTask) async throws {
        while self.task === task {
            _ = try await task.receive()
        }
    }
}

struct HelloPacket: Codable {
    let type: String
    let protocolVersion: Int
    let client: String
}
