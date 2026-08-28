import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var appState = SensorAppState()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack(alignment: .bottom) {
            ARPreviewView(sessionManager: appState.arSession)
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
    let motion = MotionManager()
    let arSession: ARSessionManager

    init() {
        arSession = ARSessionManager()
        arSession.onFrame = { [weak webSocket, weak motion] frame in
            var outbound = frame
            outbound.motion = motion?.latestMotion
            Task {
                await webSocket?.send(frame: outbound)
            }
        }
    }

    func start() {
        motion.start()
        arSession.start()
    }

    func stop() {
        arSession.stop()
        motion.stop()
        webSocket.disconnect()
    }

    func toggleConnection() {
        if webSocket.isConnected {
            webSocket.disconnect()
            isStreaming = false
            arSession.isStreaming = false
        } else {
            webSocket.connect(to: serverURL)
            arSession.isStreaming = true
            isStreaming = true
        }
    }

    func toggleStreaming() {
        isStreaming.toggle()
        arSession.isStreaming = isStreaming
    }
}

#Preview {
    ContentView()
}
