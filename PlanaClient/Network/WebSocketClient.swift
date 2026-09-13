import Foundation

@MainActor
final class WebSocketClient: ObservableObject {
    @Published private(set) var isConnected = false

    private var task: URLSessionWebSocketTask?
    private let encoder = JSONEncoder()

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
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        isConnected = false
    }

    func send(frame: SensorFrame) async {
        guard isConnected, let task else { return }

        do {
            let packet = try PacketBuilder.makeFramePacket(frame)
            try await task.send(.data(packet))
        } catch {
            await MainActor.run {
                self.disconnect()
            }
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
            await MainActor.run {
                self.disconnect()
            }
        }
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
