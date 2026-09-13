import SwiftUI
import UIKit
import Combine

/// iPhone 16 屏幕显示区圆角半径（pt），底部展开面板与其保持一致，
/// 视觉上与设备屏幕圆角同心贴合
private let screenCornerRadius: CGFloat = 55

struct ContentView: View {
    @StateObject private var appState = SensorAppState()
    @Environment(\.scenePhase) private var scenePhase
    @State private var isPanelExpanded = true

    var body: some View {
        ZStack(alignment: .bottom) {
            ARPreviewView(sessionManager: appState.arSession)
                .ignoresSafeArea()

            StreamPreviewView(client: appState.streamClient)
                .ignoresSafeArea()

            // 触摸转发层：在预览之上、控制面板之下，拖动屏幕即拖动 PC 端模型
            TouchRelayView(
                canSend: { appState.webSocket.isConnected },
                send: { packet in
                    Task { await appState.webSocket.sendTouch(packet) }
                }
            )
            .ignoresSafeArea()

            if isPanelExpanded {
                expandedPanel
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                collapsedPanel
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // 全屏沉浸：隐藏顶部状态栏（时间/电量/Wi-Fi）与底部 Home 指示条
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: isPanelExpanded)
        .onAppear {
            // 注意：这里不再启动 AR/IMU——传感器仅在 WebSocket 连接成功后启动，
            // 避免打开 App 就空转激光雷达与陀螺仪耗电（见 SensorAppState）
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            appState.stop()
        }
        .onChange(of: scenePhase) { phase in
            UIApplication.shared.isIdleTimerDisabled = phase == .active
        }
    }

    // MARK: - 折叠态：底部胶囊，仅显示连接状态与 FPS

    private var collapsedPanel: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(appState.webSocket.isConnected ? Color.green : Color.red)
                .frame(width: 10, height: 10)
            Text(appState.webSocket.isConnected ? "Connected" : "Disconnected")
                .font(.subheadline.weight(.semibold))
            Rectangle()
                .fill(.quaternary)
                .frame(width: 1, height: 14)
            Text("\(appState.arSession.framesPerSecond) FPS")
                .font(.subheadline.monospacedDigit().weight(.semibold))
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 18)
        .frame(height: 44)
        .background(.ultraThinMaterial, in: Capsule())
        .contentShape(Capsule())
        .onTapGesture { isPanelExpanded = true }
        // 与展开面板同理：frame + ignoresSafeArea 让胶囊贴住屏幕物理底边（12pt）。
        // 点击区域须在 frame 之内定义，否则全高 frame 会把可点区域撑满整屏
        .padding(.bottom, 12)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .ignoresSafeArea(.container, edges: .bottom)
    }

    // MARK: - 展开态：底部圆角矩形（圆角与 iPhone 16 屏幕圆角一致）

    private var expandedPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Circle()
                    .fill(appState.webSocket.isConnected ? Color.green : Color.red)
                    .frame(width: 10, height: 10)
                Text(appState.webSocket.isConnected ? "Connected" : "Disconnected")
                    .font(.headline)
                Spacer()
                Text("\(appState.arSession.framesPerSecond) FPS")
                    .font(.headline.monospacedDigit())
                Button {
                    isPanelExpanded = false
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                        .background(.quaternary, in: Circle())
                }
                .buttonStyle(.plain)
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
        // 圆角 55pt 较大：内容整体向内多缩一档，底部留得最多，
        // 避免底部两侧的文字/按钮压到圆角曲线
        .padding(EdgeInsets(top: 22, leading: 26, bottom: 32, trailing: 26))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: screenCornerRadius, style: .continuous))
        // 悬浮面板：四周与屏幕物理边缘留 12pt padding（左边距 == 底边距）。
        // 顺序关键：固定尺寸视图直接加 ignoresSafeArea 并不会下移（仍停在
        // 安全区上方约 34pt，导致面板偏上）；必须先用
        // frame(maxHeight:.infinity, alignment:.bottom) 把布局区域撑到全屏高度，
        // 再忽略底部容器安全区，底边距才真正以屏幕物理边缘为基准。
        // keyboard 区域不忽略，保留键盘避让
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .ignoresSafeArea(.container, edges: .bottom)
    }
}

@MainActor
final class SensorAppState: ObservableObject {
    @Published var serverURL = "ws://192.168.1.12:8765"
    @Published var isStreaming = false

    let webSocket = WebSocketClient()
    let streamClient = StreamClient()
    let audioClient = AudioClient()
    let motion = MotionManager()
    let arSession: ARSessionManager
    private var cancellables = Set<AnyCancellable>()

    init() {
        arSession = ARSessionManager()
        arSession.onFrame = { [weak webSocket, weak motion] frame in
            var outbound = frame
            outbound.motion = motion?.latestMotion
            Task {
                await webSocket?.send(frame: outbound)
            }
        }

        // 省电核心：只有 WebSocket 真正连接成功后才启动 AR 会话（激光雷达+相机）
        // 与运动传感器（陀螺仪）；断开或连接失败立即停止，App 启动时不空转。
        webSocket.$isConnected
            .removeDuplicates()
            .sink { [weak self] connected in
                Task { @MainActor in
                    guard let self else { return }
                    if connected {
                        self.arSession.start()
                        self.motion.start()
                        self.isStreaming = true
                        self.arSession.isStreaming = true
                    } else {
                        self.arSession.stop()
                        self.motion.stop()
                        self.isStreaming = false
                        self.arSession.isStreaming = false
                    }
                }
            }
            .store(in: &cancellables)

        // 把子 ObservableObject 的变化转发给 SwiftUI（连接状态、FPS、Tracking 等）
        webSocket.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)
        arSession.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)
        motion.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)
    }

    func stop() {
        arSession.stop()
        motion.stop()
        webSocket.disconnect()
        streamClient.disconnect()
        audioClient.disconnect()
        isStreaming = false
        arSession.isStreaming = false
    }

    func toggleConnection() {
        if webSocket.isConnected {
            // isConnected -> false 会触发上面的 sink 自动停止传感器
            webSocket.disconnect()
            streamClient.disconnect()
            audioClient.disconnect()
        } else {
            if let sensorURL = phonePublishURL(from: serverURL) {
                webSocket.connect(to: sensorURL)
            }
            if let streamURL = streamSubscribeURL(from: serverURL) {
                streamClient.connect(to: streamURL)
            }
            // 音频对讲（麦克风上行 + PC 声音下行），独立的 WebSocket 连接
            if let audioURL = audioEndpointURL(from: serverURL) {
                audioClient.connect(to: audioURL)
            }
            // 传感器不在这里启动：等握手成功 isConnected 变 true 后由 sink 启动
        }
    }

    // 统一中继服务器（server.py，单端口）：
    // 从 ws://HOST:PORT 推导传感器发布端点 ws://HOST:PORT/phone
    private func phonePublishURL(from serverURL: String) -> String? {
        guard let url = URL(string: serverURL), let host = url.host else { return nil }
        let port = url.port ?? 8765
        return "ws://\(host):\(port)/phone"
    }

    // 从 ws://HOST:PORT 推导出回传订阅端点 ws://HOST:PORT/subscribe
    private func streamSubscribeURL(from serverURL: String) -> String? {
        guard let url = URL(string: serverURL), let host = url.host else { return nil }
        let port = url.port ?? 8765
        return "ws://\(host):\(port)/subscribe"
    }

    // 从 ws://HOST:PORT 推导出音频对讲端点 ws://HOST:PORT/audio
    private func audioEndpointURL(from serverURL: String) -> String? {
        guard let url = URL(string: serverURL), let host = url.host else { return nil }
        let port = url.port ?? 8765
        return "ws://\(host):\(port)/audio"
    }

    func toggleStreaming() {
        isStreaming.toggle()
        arSession.isStreaming = isStreaming
    }
}

#Preview {
    ContentView()
}
