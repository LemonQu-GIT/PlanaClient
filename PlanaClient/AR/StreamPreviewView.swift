import SwiftUI
import UIKit

/// 显示 Godot 回传画面的视图：未收到帧时透明，露出底下的 AR 实时画面；
/// 收到帧后以 aspect-fill 铺满屏幕，展示 Godot 的完整渲染结果。
struct StreamPreviewView: UIViewRepresentable {
    let client: StreamClient

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView(frame: .zero)
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        view.backgroundColor = .clear
        // UIImage(cgImage:) 默认 scale = 1，导致 intrinsicContentSize 等于 JPEG 像素尺寸
        // （往往大于屏幕点数）。首帧到达后会把外层 ZStack 撑大，底部控件被挤出屏幕。
        // 这里调低优先级，让 SwiftUI 忽略 intrinsic 尺寸、把视图拉伸铺满屏幕。
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        client.onFrame = { [weak view] image in
            view?.image = image
        }
        return view
    }

    func updateUIView(_ uiView: UIImageView, context: Context) {}
}