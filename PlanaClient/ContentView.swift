import SwiftUI
import UIKit
import Combine

struct ContentView: View {
    @StateObject private var appState = SensorAppState()
    @Environment(\.scenePhase) private var scenePhase
    @State private var isPanelExpanded = true
    @State private var showStreamSettings = false
    @State private var showAbout = false
    // 界面方向（含横屏左右），决定控制栏对齐方式（竖屏居中 / 横屏贴充电口侧）
    @State private var interfaceOrientation: UIInterfaceOrientation = .portrait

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
                    // 录制进行中先记账（事件时间在主线程打），再照常发送
                    appState.recorder.appendTouch(packet)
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
        // 旋转时唤醒方向刷新：GeometryReader 捕捉尺寸变化（竖↔横），onReceive 捕捉
        // 横屏左右直接互翻（尺寸不变的情形）
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { refreshInterfaceOrientation() }
                    .onChange(of: geo.size) { _ in refreshInterfaceOrientation() }
            }
            .ignoresSafeArea()
        }
        // 全屏沉浸：隐藏顶部状态栏（时间/电量/Wi-Fi）与底部 Home 指示条
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: isPanelExpanded)
        // 两个横屏方向直接互翻（不经过竖屏）时视图尺寸不变，GeometryReader 不会
        // 回调，靠设备方向通知补一次方向刷新（只读 scene.interfaceOrientation，
        // 旋转锁定下值不变，无副作用）
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            refreshInterfaceOrientation()
        }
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

    // MARK: - 横竖屏自适应

    private var activeWindowScene: UIWindowScene? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }

    // 旋转时 UIKit 的 interfaceOrientation 先于 SwiftUI 布局更新为新值，这里读取即可
    private func refreshInterfaceOrientation() {
        if let scene = activeWindowScene {
            interfaceOrientation = scene.interfaceOrientation
        }
    }

    /// 控制栏水平对齐：横屏贴"充电口"一侧（竖屏方向的设备底边，该侧没有灵动岛，
    /// 可以真正贴到物理边）——UIInterfaceOrientation 的 left/right 与设备方向相反：
    /// landscapeRight = 充电口在物理右侧（贴 trailing），landscapeLeft = 在左侧（贴 leading）。
    /// App 已在 Info.plist 锁定竖屏（锁死后无系统旋转动画、串流显示方向恒定），
    /// 横屏分支保留但当前不会触发；将来放开横屏时改回 Info.plist 即可生效
    private var panelHorizontalAlignment: HorizontalAlignment {
        switch interfaceOrientation {
        case .landscapeLeft:  return .leading
        case .landscapeRight: return .trailing
        default:              return .center
        }
    }

    /// 竖屏屏幕宽度：取屏幕 bounds 宽高中的较小者。scene.screen.bounds 会随
    /// 界面方向返回横向尺寸（iOS 16 并不会固定竖屏），min 在任何系统版本下
    /// 都等于竖屏宽度
    private var portraitScreenWidth: CGFloat {
        let bounds = activeWindowScene?.screen.bounds ?? .zero
        return min(bounds.width, bounds.height)
    }

    /// 展开面板宽度上限：iPhone = 竖屏屏宽 - 两侧各 12pt，正好满宽；
    /// iPad 屏宽太大，整栏拉满会显得空旷，封顶 520pt 悬浮（竖屏居中）
    private var panelMaxWidth: CGFloat {
        let fullWidth = max(portraitScreenWidth - 24, 0)
        return UIDevice.current.userInterfaceIdiom == .pad
            ? min(fullWidth, 520) : fullWidth
    }

    /// 展开面板圆角：iPhone 16 屏幕显示区圆角 55pt，满宽面板与其同心贴合；
    /// iPad 面板不贴满屏宽，用更收敛的圆角
    private var panelCornerRadius: CGFloat {
        UIDevice.current.userInterfaceIdiom == .pad ? 36 : 55
    }

    /// 控制栏横向边距：竖屏 12pt；横屏加大到 20pt——贴充电口侧后端部恰好
    /// 落在屏幕物理圆角（55pt）缩进最深的区域，12pt 会让胶囊端部穿出屏幕
    private var panelHorizontalPadding: CGFloat {
        panelHorizontalAlignment == .center ? 12 : 20
    }

    // MARK: - 折叠态：底部胶囊，仅显示连接状态、回传 FPS 与网络延迟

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
            Text("\(appState.streamClient.framesPerSecond) FPS")
                .font(.subheadline.monospacedDigit().weight(.semibold))
            Text(appState.streamClient.latencyMs.map { "\($0) ms" } ?? "-- ms")
                .font(.subheadline.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
            // 录制中：胶囊尾部追加红点 + 时长
            if appState.recorder.isRecording {
                Rectangle()
                    .fill(.quaternary)
                    .frame(width: 1, height: 14)
                Circle()
                    .fill(Color.red)
                    .frame(width: 10, height: 10)
                Text("REC \(Self.recorderClock(appState.recorder.elapsed))")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.red)
            }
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
        // 横屏时胶囊贴"充电口"一侧（边距加大防圆角穿出）；竖屏保持居中。
        // 须忽略左右安全区：横屏时灵动岛/圆角侧有约 59pt 安全区，会把胶囊顶离物理边
        .padding(.horizontal, panelHorizontalPadding)
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: panelHorizontalAlignment, vertical: .bottom))
        .frame(maxHeight: .infinity, alignment: .bottom)
        .ignoresSafeArea(.container, edges: [.leading, .trailing, .bottom])
    }

    // MARK: - 展开态：底部圆角矩形（圆角与 iPhone 16 屏幕圆角一致）

    // 面板内容（不含容器）：竖屏空间充足时直接平铺
    private var panelContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Circle()
                    .fill(appState.webSocket.isConnected ? Color.green : Color.red)
                    .frame(width: 10, height: 10)
                Text(appState.webSocket.isConnected ? "Connected" : "Disconnected")
                    .font(.headline)
                Spacer()
                Text("\(appState.streamClient.framesPerSecond) FPS")
                    .font(.headline.monospacedDigit())
                Text(appState.streamClient.latencyMs.map { "\($0) ms" } ?? "--")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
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

                // 录制开关：不依赖连接状态（断网也能录，传感器本地拉起）
                Button {
                    appState.toggleRecording()
                } label: {
                    Label(appState.recorder.isRecording ? "Stop Debug" : "Debug",
                          systemImage: appState.recorder.isRecording ? "stop.circle.fill" : "record.circle")
                }
                .buttonStyle(.bordered)
                .tint(appState.recorder.isRecording ? .red : .primary)
            }

            // 录制状态行：进行中显示时长/帧数/体积；停止后提供分享
            if appState.recorder.isRecording {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 10, height: 10)
                    Text("REC \(Self.recorderClock(appState.recorder.elapsed))")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.red)
                    Spacer()
                    Text("\(appState.recorder.frames) 帧 · \(ByteCountFormatter.string(fromByteCount: appState.recorder.bytes, countStyle: .binary))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else if let recordingURL = appState.recorder.lastFileURL {
                HStack(spacing: 10) {
                    ShareLink(item: recordingURL) {
                        Label("分享录制", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    Text(recordingURL.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
            }

            HStack(spacing: 8) {
                Image(systemName: appState.arSession.markerDetected
                      ? "checkmark.seal.fill" : "viewfinder")
                    .foregroundStyle(appState.arSession.markerDetected
                                     ? Color.green : Color.orange)
                Text(appState.arSession.markerStateText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("房间锚点")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            streamSettingsSection

            aboutSection
        }
        // 圆角 55pt 较大：内容整体向内多缩一档，底部留得最多，
        // 避免底部两侧的文字/按钮压到圆角曲线
        .padding(EdgeInsets(top: 22, leading: 26, bottom: 32, trailing: 26))
    }

    private var expandedPanel: some View {
        // 竖屏空间充足时面板高度=内容高度（不可滚）；横屏放不下时切到
        // ScrollView 内部滚动，杜绝整栏溢出屏幕（此前溢出后折叠面板会闪退）
        ViewThatFits(in: .vertical) {
            panelContent
            ScrollView { panelContent }
        }
        // 面板宽度：横屏时与竖屏一致（竖屏屏宽 - 两侧 12pt 边距），不再拉满横屏
        .frame(maxWidth: panelMaxWidth, alignment: .leading)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: panelCornerRadius, style: .continuous))
        // 悬浮面板：四周与屏幕物理边缘留 padding（横向边距见 panelHorizontalPadding）。
        // 顺序关键：固定尺寸视图直接加 ignoresSafeArea 并不会下移（仍停在
        // 安全区上方约 34pt，导致面板偏上）；必须先用
        // frame(maxHeight:.infinity, alignment:.bottom) 把布局区域撑到全屏高度，
        // 再忽略底部容器安全区，底边距才真正以屏幕物理边缘为基准。
        // keyboard 区域不忽略，保留键盘避让
        .padding(.horizontal, panelHorizontalPadding)
        .padding(.bottom, 12)
        // 横屏时整栏贴"充电口"一侧（竖屏满宽，对齐方式无视觉效果）；同样须忽略
        // 左右安全区，否则灵动岛/圆角侧约 59pt 安全区会把面板顶离物理边
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: panelHorizontalAlignment, vertical: .center))
        .frame(maxHeight: .infinity, alignment: .bottom)
        .ignoresSafeArea(.container, edges: [.leading, .trailing, .bottom])
    }

    // MARK: - 串流设置（传出 = 手机→PC 摄像头流；传回 = PC→手机 Godot 回传流）

    private var streamSettingsSection: some View {
        DisclosureGroup(isExpanded: $showStreamSettings) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Outgoing · Camera → PC")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack {
                    Text("Resolution").font(.subheadline)
                    Spacer()
                    Picker("Resolution", selection: $appState.cameraLongSide) {
                        ForEach(ResolutionOption.all) { option in
                            Text(option.label).tag(option.longSide)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    Picker("FPS", selection: $appState.cameraFps) {
                        Text("30").tag(30)
                        Text("60").tag(60)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }

                Text("Return · PC → Phone")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack {
                    Text("Resolution").font(.subheadline)
                    Spacer()
                    Picker("Resolution", selection: $appState.returnLongSide) {
                        ForEach(ResolutionOption.all) { option in
                            Text(option.label).tag(option.longSide)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    Picker("FPS", selection: $appState.returnFps) {
                        Text("30").tag(30)
                        Text("60").tag(60)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
                HStack(spacing: 10) {
                    Text("Bitrate").font(.subheadline)
                    Slider(value: $appState.returnBitrateMbps, in: 1...50, step: 1)
                    Text("\(Int(appState.returnBitrateMbps)) Mbps")
                        .font(.caption.monospacedDigit())
                        .frame(width: 66, alignment: .trailing)
                }
                Text("Return JPEG quality is computed from resolution × fps × bitrate.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 2)
        } label: {
            Text("Stream Settings")
                .font(.subheadline.weight(.semibold))
        }
    }

    // MARK: - About：项目信息与 GitHub 链接

    private var aboutSection: some View {
        DisclosureGroup(isExpanded: $showAbout) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Project by LemonQu")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                Link(destination: ContentView.projectURL) {
                    HStack(spacing: 6) {
                        GitHubMark()
                            .frame(width: 16, height: 16)
                        Text("https://github.com/LemonQu-GIT/PlanaClient")
                            .font(.subheadline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                }
            }
            .padding(.top, 2)
        } label: {
            Text("About")
                .font(.subheadline.weight(.semibold))
        }
    }

    static let projectURL = URL(string: "https://github.com/LemonQu-GIT/PlanaClient")!

    /// 秒 → m:ss（录制时长展示）
    static func recorderClock(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }
}

@MainActor
final class SensorAppState: ObservableObject {
    // MARK: - 设置（UserDefaults 持久化，didSet 里同步生效/下发）
    // 传出（手机→PC 摄像头流）
    @Published var cameraLongSide: Int = (UserDefaults.standard.object(forKey: "cameraLongSide") as? Int) ?? 1280 {
        didSet {
            UserDefaults.standard.set(cameraLongSide, forKey: "cameraLongSide")
            arSession.cameraLongEdgeLimit = CGFloat(cameraLongSide)
        }
    }
    @Published var cameraFps: Int = (UserDefaults.standard.object(forKey: "cameraFps") as? Int) ?? 30 {
        didSet {
            UserDefaults.standard.set(cameraFps, forKey: "cameraFps")
            arSession.outgoingFps = cameraFps
        }
    }
    // 传回（PC→手机 Godot 回传流）：改动即防抖下发给 Godot
    @Published var returnLongSide: Int = (UserDefaults.standard.object(forKey: "returnLongSide") as? Int) ?? 1920 {
        didSet {
            UserDefaults.standard.set(returnLongSide, forKey: "returnLongSide")
            scheduleSettingsPush()
        }
    }
    @Published var returnFps: Int = (UserDefaults.standard.object(forKey: "returnFps") as? Int) ?? 30 {
        didSet {
            UserDefaults.standard.set(returnFps, forKey: "returnFps")
            scheduleSettingsPush()
        }
    }
    @Published var returnBitrateMbps: Double = (UserDefaults.standard.object(forKey: "returnBitrateMbps") as? Double) ?? 20.0 {
        didSet {
            UserDefaults.standard.set(returnBitrateMbps, forKey: "returnBitrateMbps")
            scheduleSettingsPush()
        }
    }

    @Published var serverURL: String = UserDefaults.standard.string(forKey: "serverURL") ?? "ws://192.168.1.12:8765" {
        didSet {
            UserDefaults.standard.set(serverURL, forKey: "serverURL")
        }
    }
    @Published var isStreaming = false

    let webSocket = WebSocketClient()
    let streamClient = StreamClient()
    let audioClient = AudioClient()
    let motion = MotionManager()
    let arSession: ARSessionManager
    let recorder = SessionRecorder()
    private var cancellables = Set<AnyCancellable>()
    private var settingsPushTask: Task<Void, Never>?

    init() {
        arSession = ARSessionManager()
        // 把持久化的传出设置应用到 AR 会话（@Published 默认值不触发 didSet）
        arSession.cameraLongEdgeLimit = CGFloat(cameraLongSide)
        arSession.outgoingFps = cameraFps
        arSession.onFrame = { [weak webSocket, weak motion] frame in
            var outbound = frame
            outbound.motion = motion?.latestMotion
            Task {
                await webSocket?.send(frame: outbound)
            }
        }
        // 录制：每帧喂给录制器（ARKit 线程回调；录制器内部异步编码落盘）。
        // motion 拼接点与串流路径一致——附最新的 CoreMotion 采样进元数据
        arSession.onRecordFrame = { [weak arSession, weak motion, weak recorder] frame in
            guard let recorder, recorder.isActive else { return }
            guard let sample = arSession?.makeRecordSample(from: frame, motion: motion?.latestMotion) else { return }
            recorder.captureFrame(sample)
        }
        // 音频协议事件 → 录制器（speech_start / asr_begin / 分块 / asr_end）
        audioClient.onRecordEvent = { [weak recorder] event in
            guard let recorder else { return }
            switch event {
            case .speechStart:
                recorder.appendSpeechStart()
            case .utteranceBegin(let byteCount):
                recorder.appendUtteranceBegin(byteCount: byteCount)
            case .utteranceChunk(let data):
                recorder.appendUtteranceChunk(data)
            case .utteranceEnd:
                recorder.appendUtteranceEnd()
            }
        }
        // 连续麦克风 PCM → 录制器（不走 VAD，全程环境音也落盘；通道 9）
        audioClient.onMicChunk = { [weak recorder] data in
            recorder?.appendMicChunk(data)
        }
        // 空间音频：ARKit 60fps 相机位姿喂给 AudioClient（在 ARKit 线程回调，
        // 切到主线程更新声源位置——转头时声音始终钉在模型的世界方向）
        arSession.onCameraTransform = { [weak audioClient] transform in
            Task { @MainActor in
                audioClient?.updateListenerTransform(transform)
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
                        self.motion.start()
                        // 离线录制中接入网络：AR 会话已在跑，不重新 run
                        // （resetTracking 会换世界原点，把录制里的坐标系切断）
                        if !self.recorder.isRecording {
                            self.arSession.start()
                        }
                        self.isStreaming = true
                        self.arSession.isStreaming = true
                        // 连接建立即下发当前串流设置（Godot 重启后靠它重新对齐）
                        await self.pushStreamSettings()
                    } else if self.recorder.isRecording {
                        // 录制进行中断线：传感器继续跑（录制不依赖连接），只停串流
                        self.isStreaming = false
                        self.arSession.isStreaming = false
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
        streamClient.objectWillChange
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
        recorder.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)
    }

    func stop() {
        // app 退出/视图卸载兜底：录制中的文件先收尾（写结束标记并关闭）
        recorder.stop()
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

    // MARK: - 录制

    /// 录制不依赖连接：断网时本地拉起 AR 会话/运动/麦克风（不连 PC）；
    /// 连接状态下只开关录制，传感器本来就由连接 sink 管理。
    /// 停止时若从未连接过，把本地拉起的传感器一并停掉。
    func toggleRecording() {
        if recorder.isRecording {
            recorder.stop()
            if !webSocket.isConnected {
                arSession.stop()
                motion.stop()
                audioClient.stopCaptureOnly()
            }
        } else {
            if !webSocket.isConnected {
                arSession.start()
                motion.start()
            }
            audioClient.startCaptureOnly()
            recorder.start()
        }
    }

    // MARK: - 串流设置下发

    /// 把当前设置以 JSON 文本发到 /phone，中继转发给 Godot（消费 return 部分）
    func pushStreamSettings() async {
        guard webSocket.isConnected else { return }
        let packet = StreamSettingsPacket(
            type: "stream_settings",
            camera: .init(longSide: cameraLongSide, fps: cameraFps),
            return: .init(longSide: returnLongSide, fps: returnFps, bitrateMbps: returnBitrateMbps)
        )
        guard let data = try? JSONEncoder().encode(packet),
              let text = String(data: data, encoding: .utf8) else { return }
        recorder.appendSettings(text)
        await webSocket.sendText(text)
    }

    /// 滑动条拖动会连续触发 didSet，防抖 250ms 合并成一次下发
    private func scheduleSettingsPush() {
        settingsPushTask?.cancel()
        settingsPushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await self?.pushStreamSettings()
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

// MARK: - GitHub 标志（内联矢量，不引入图片资源）
//
// Octocat mark 取自 Simple Icons（24x24 viewBox），路径只用到 M/m/C/c 四种指令，
// 手写一个极简 SVG path 解析器转成 SwiftUI Path，避免为此增加资产文件与三方依赖。

private struct GitHubMark: View {
    var body: some View {
        SVGPathShape(pathData: GitHubMark.octocatPath)
            .fill(Color.accentColor)
    }

    static let octocatPath = "M12 .297c-6.63 0-12 5.373-12 12 0 5.303 3.438 9.8 8.205 11.385.6.113.82-.258.82-.577 0-.285-.01-1.04-.015-2.04-3.338.724-4.042-1.61-4.042-1.61C4.422 18.07 3.633 17.7 3.633 17.7c-1.087-.744.084-.729.084-.729 1.205.084 1.838 1.236 1.838 1.236 1.07 1.835 2.809 1.305 3.495.998.108-.776.417-1.305.76-1.605-2.665-.3-5.466-1.332-5.466-5.93 0-1.31.465-2.38 1.235-3.22-.135-.303-.54-1.523.105-3.176 0 0 1.005-.322 3.3 1.23.96-.267 1.98-.399 3-.405 1.02.006 2.04.138 3 .405 2.28-1.552 3.285-1.23 3.285-1.23.645 1.653.24 2.873.12 3.176.765.84 1.23 1.91 1.23 3.22 0 4.61-2.805 5.625-5.475 5.92.42.36.81 1.096.81 2.22 0 1.606-.015 2.896-.015 3.286 0 .315.21.69.825.57C20.565 22.092 24 17.592 24 12.297c0-6.627-5.373-12-12-12"
}

private struct SVGPathShape: Shape {
    let pathData: String

    func path(in rect: CGRect) -> Path {
        var path = Path()
        var point = CGPoint.zero
        var cmd: Character = " "
        var nums: [Double] = []

        // M 之后的隐式坐标对按线段处理（SVG 规范）
        func applyGroup(_ values: [Double]) {
            switch cmd {
            case "M", "m":
                let p = CGPoint(x: values[0], y: values[1])
                point = cmd == "M" ? p : CGPoint(x: point.x + p.x, y: point.y + p.y)
                path.move(to: point)
                cmd = cmd == "M" ? "L" : "l"
            case "L", "l":
                let p = CGPoint(x: values[0], y: values[1])
                let target = cmd == "L" ? p : CGPoint(x: point.x + p.x, y: point.y + p.y)
                path.addLine(to: target)
                point = target
            case "C", "c":
                let c1 = CGPoint(x: values[0], y: values[1])
                let c2 = CGPoint(x: values[2], y: values[3])
                let end = CGPoint(x: values[4], y: values[5])
                if cmd == "C" {
                    path.addCurve(to: end, control1: c1, control2: c2)
                    point = end
                } else {
                    let a1 = CGPoint(x: point.x + c1.x, y: point.y + c1.y)
                    let a2 = CGPoint(x: point.x + c2.x, y: point.y + c2.y)
                    let ae = CGPoint(x: point.x + end.x, y: point.y + end.y)
                    path.addCurve(to: ae, control1: a1, control2: a2)
                    point = ae
                }
            case "z", "Z":
                path.closeSubpath()
            default:
                break
            }
        }

        for token in Self.tokenize(pathData) {
            switch token {
            case .command(let c):
                cmd = c
                nums = []
            case .number(let n):
                nums.append(n)
                let need = Self.arity(of: cmd)
                while need > 0, nums.count >= need {
                    applyGroup(Array(nums.prefix(need)))
                    nums.removeFirst(need)
                }
            }
        }

        // 24x24 viewBox 等比缩放到目标矩形（图标始终用正方形 frame）
        let scale = CGAffineTransform(scaleX: rect.width / 24, y: rect.height / 24)
        return path.applying(scale)
    }

    private enum Token {
        case command(Character)
        case number(Double)
    }

    private static func arity(of command: Character) -> Int {
        switch command {
        case "M", "m", "L", "l": return 2
        case "C", "c": return 6
        default: return 0
        }
    }

    // SVG 数字可由空白/逗号/正负号/小数点直接分隔（如 "5.373-12" ".82-.577"），
    // 逐字符扫描：字母即指令，其余按数字读取
    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if ch.isLetter {
                tokens.append(.command(ch))
                index = text.index(after: index)
            } else if ch.isWhitespace || ch == "," {
                index = text.index(after: index)
            } else {
                var end = index
                if text[end] == "-" || text[end] == "+" { end = text.index(after: end) }
                var seenDot = false
                while end < text.endIndex {
                    let c = text[end]
                    if c.isNumber {
                        end = text.index(after: end)
                    } else if c == "." && !seenDot {
                        seenDot = true
                        end = text.index(after: end)
                    } else {
                        break
                    }
                }
                tokens.append(.number(Double(text[index..<end]) ?? 0))
                index = end
            }
        }
        return tokens
    }
}

#Preview {
    ContentView()
}
