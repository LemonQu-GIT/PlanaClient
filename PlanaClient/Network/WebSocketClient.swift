import Foundation

@MainActor
final class WebSocketClient: ObservableObject {
    @Published private(set) var isConnected = false

    private var task: URLSessionWebSocketTask?
    private let encoder = JSONEncoder()

    func connect(to urlText: String) {
        guard let url = URL(string: urlText) else { return }
        let task = URLSession.shared.webSocketTask(with: url)
        self.task = task
        task.resume()
        isConnected = false

        Task {
            do {
                try await sendHello()
                isConnected = true
            } catch {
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

    private func sendHello() async throws {
        guard let task else { throw URLError(.cancelled) }
        let hello = HelloPacket(type: "hello", protocolVersion: 1, client: "PlanaClient-iOS")
        let data = try encoder.encode(hello)
        guard let text = String(data: data, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
        try await task.send(.string(text))
    }
}

struct HelloPacket: Codable {
    let type: String
    let protocolVersion: Int
    let client: String
}
