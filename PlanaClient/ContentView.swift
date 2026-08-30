import SwiftUI
import UIKit
import Combine

struct ContentView: View {
    @StateObject private var appState = SensorAppState()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack(alignment: .bottom) {
            ARPreviewView(sessionManager: appState.arSession)
                .ignoresSafeArea()

            StreamPreviewView(client: appState.streamClient)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Circle()
                        .fill(appState.webSocket.isConnected ? Color.green : Color.red)
                        .frame(width: 10, height: 10)
                    Text(appState.webSocket.isConnected ? "Connected" : "Disconnected")
                        .font(.headline)
                    Spacer()
                    Text("\(appState.arSession.framesPerSecond) FPS")
                        .font(.headline.monospacedDigit())
                }

                TextField("ws://192.168.1.12:8765", text: $appState.serverURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .textFieldStyle(.roundedBorder)

                HStack(spacing: 10) {
                    Button(appState.webSocket.isConnected ? "Disconnect" : "Connect") {
                        appState.toggleConnection()
                    }
                    .buttonStyle(.borderedProminent)

                    Button(appState.isStreaming ? "Stop Stream" : "Start Stream") {
                        appState.toggleStreaming()
                    }
                    .buttonStyle(.bordered)
                    .disabled(!appState.webSocket.isConnected)
                }

                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                    GridRow {
                        Text("Tracking")
                        Text(appState.arSession.trackingStateText)
                    }
                    GridRow {
                        Text("Depth")
                        Text(appState.arSession.hasDepth ? "Available" : "Unavailable")
                    }
                    GridRow {
                        Text("IMU")
                        Text(appState.motion.statusText)
                    }
                }
                .font(.caption.monospaced())
            }
            .padding(16)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .padding()
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            appState.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            appState.stop()
        }
        .onChange(of: scenePhase) { phase in
            UIApplication.shared.isIdleTimerDisabled = phase == .active
        }
    }
}

@MainActor
final class SensorAppState: ObservableObject {
    @Published var serverURL = "ws://192.168.1.12:8765"
    @Published var isStreaming = false

    let webSocket = WebSocketClient()
    let streamClient = StreamClient()
    let motion = MotionManager()
    let arSession: ARSessionManager
    private var cancellables = Set<AnyCancellable>()
    private let streamPort = 8768

    init() {
        arSession = ARSessionManager()
        arSession.onFrame = { [weak webSocket, weak motion] frame in
            var outbound = frame
            outbound.motion = motion?.latestMotion
            Task {
                await webSocket?.send(frame: outbound)
            }
        }

        // Forward WebSocketClient's objectWillChange so SwiftUI re-renders
        // when isConnected changes. Without this, the view keeps showing the
        // stale "Disconnected" state even though the socket actually connected.
        webSocket.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)
    }

    func start() {
        motion.start()
        arSession.start()
    }

    func stop() {
        arSession.stop()
        motion.stop()
        webSocket.disconnect()
        streamClient.disconnect()
    }

    func toggleConnection() {
        if webSocket.isConnected {
            webSocket.disconnect()
            streamClient.disconnect()
            isStreaming = false
            arSession.isStreaming = false
        } else {
            webSocket.connect(to: serverURL)
            if let streamURL = streamSubscribeURL(from: serverURL) {
                streamClient.connect(to: streamURL)
            }
            arSession.isStreaming = true
            isStreaming = true
        }
    }

    // 从 ws://HOST:8765 推导出回传订阅端点 ws://HOST:8768/subscribe
    private func streamSubscribeURL(from serverURL: String) -> String? {
        guard let url = URL(string: serverURL), let host = url.host else { return nil }
        return "ws://\(host):\(streamPort)/subscribe"
    }

    func toggleStreaming() {
        isStreaming.toggle()
        arSession.isStreaming = isStreaming
    }
}

#Preview {
    ContentView()
}
