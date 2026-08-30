import SwiftUI
import UIKit

/// 显示 Godot 回传画面的视图：未收到帧时透明，露出底下的 AR 实时画面；
/// 收到帧后以 aspect-fill 铺满屏幕，展示 Godot 的完整渲染结果。
struct StreamPreviewView: UIViewRepresentable {
    let client: StreamClient

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView(frame: .zero)
        view.contentMode = .scaleAspectFill
        view.backgroundColor = .clear
        client.onFrame = { [weak view] image in
            view?.image = image
        }
        return view
    }

    func updateUIView(_ uiView: UIImageView, context: Context) {}
}