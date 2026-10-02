import SwiftUI
import UIKit

/// 触摸事件 JSON 包，经中继服务器转发给 Godot 端
/// x/y 为 0..1 归一化屏幕坐标（原点左上，与 Godot 视口同向）
struct TouchPacket: Codable {
    let type: String
    let action: String   // "down" | "move" | "up" | "zoom"
    let x: Double
    let y: Double
    let button: Int      // 0 = 单指（对应鼠标左键平移），1 = 双指（对应鼠标右键旋转）
    let scale: Double    // 仅 zoom 用，双指捏合的累计缩放比
}

/// 全屏透明触摸转发层：按住屏幕拖动，把 down/move/up 发给 PC 端，
/// Godot 侧转换成与鼠标拖动完全相同的平移/旋转/缩放。
/// 单指拖动 = 鼠标左键（平移模型），双指拖动 = 鼠标右键（旋转视角），
/// 双指捏合 = 滚轮（缩放模型）。
struct TouchRelayView: UIViewRepresentable {
    /// 仅在 WebSocket 已连接时发送，避免空转发
    let canSend: () -> Bool
    let send: (TouchPacket) -> Void

    func makeUIView(context: Context) -> TouchRelayUIView {
        let view = TouchRelayUIView()
        view.canSend = canSend
        view.send = send
        return view
    }

    func updateUIView(_ uiView: TouchRelayUIView, context: Context) {
        uiView.canSend = canSend
        uiView.send = send
    }
}

final class TouchRelayUIView: UIView {
    var canSend: () -> Bool = { false }
    var send: (TouchPacket) -> Void = { _ in }

    /// 手势开始时确定本次拖动模式（单指/双指），中途不切换
    private var activeButton = 0
    private var isDragging = false
    private var pinchBaseScale: CGFloat = 1

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 2
        addGestureRecognizer(pan)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        addGestureRecognizer(pinch)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func normalizedLocation(of gesture: UIGestureRecognizer) -> (Double, Double) {
        let point = gesture.location(in: self)
        let width = max(bounds.width, 1)
        let height = max(bounds.height, 1)
        var x = Double(point.x / width)
        var y = Double(point.y / height)
        // 横屏时串流画面在 StreamPreviewView 转置显示，而 Godot 仍是竖屏视口，
        // 屏幕归一化坐标须逆变换回竖屏画面坐标，拖动方向才与画面一致
        // （UIInterfaceOrientation 的 left/right 与设备方向相反：landscapeRight = 充电口在右）：
        //   landscapeRight = 充电口在右，画面逆时针转 90 度显示 → (x, y) = (1-y, x)
        //   landscapeLeft  = 充电口在左，画面顺时针转 90 度显示 → (x, y) = (y, 1-x)
        switch window?.windowScene?.interfaceOrientation {
        case .landscapeLeft:
            (x, y) = (y, 1 - x)
        case .landscapeRight:
            (x, y) = (1 - y, x)
        default:
            break
        }
        return (x, y)
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        // 双指捏合期间不让拖动事件穿插
        if gesture.numberOfTouches == 0 && !isDragging { return }

        switch gesture.state {
        case .began:
            isDragging = true
            activeButton = gesture.numberOfTouches >= 2 ? 1 : 0
            let (x, y) = normalizedLocation(of: gesture)
            sendIfEnabled(TouchPacket(type: "touch", action: "down", x: x, y: y, button: activeButton, scale: 1))
        case .changed:
            let (x, y) = normalizedLocation(of: gesture)
            sendIfEnabled(TouchPacket(type: "touch", action: "move", x: x, y: y, button: activeButton, scale: 1))
        case .ended, .cancelled, .failed:
            let (x, y) = normalizedLocation(of: gesture)
            sendIfEnabled(TouchPacket(type: "touch", action: "up", x: x, y: y, button: activeButton, scale: 1))
            isDragging = false
        default:
            break
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchBaseScale = gesture.scale
            sendIfEnabled(TouchPacket(type: "touch", action: "zoom", x: 0, y: 0, button: 0, scale: 1))
        case .changed:
            let relative = Double(gesture.scale / max(pinchBaseScale, 0.0001))
            sendIfEnabled(TouchPacket(type: "touch", action: "zoom", x: 0, y: 0, button: 0, scale: relative))
            pinchBaseScale = gesture.scale
        default:
            break
        }
    }

    private func sendIfEnabled(_ packet: TouchPacket) {
        guard canSend() else { return }
        send(packet)
    }
}
