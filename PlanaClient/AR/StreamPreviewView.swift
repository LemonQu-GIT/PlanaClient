import SwiftUI
import UIKit

/// 显示 Godot 回传画面的视图：未收到帧时透明，露出底下的 AR 实时画面；
/// 收到帧后以 aspect-fill 铺满屏幕，展示 Godot 的完整渲染结果。
///
/// 方向策略：Godot 端始终渲染竖屏画布（720x1280），画面里世界的方向完全由
/// ARKit 位姿决定——手机横持时相机物理上 roll 了 90 度，ARKit 把这个 roll
/// 记进了位姿，Godot 渲染出的画面内容也随之转了 90 度。因此横屏显示时这里
/// 把图像按界面方向转回去（转置显示），模型才保持正立（与 ARSCNView 背景
/// 由 ARKit 按界面方向自动校正的行为一致）；竖屏时按原样显示。
/// 转置后画面的长边方向恰好对应横屏的水平视野（竖屏垂直 FOV == 原生横帧
/// 水平 FOV），纵横比与物理视野一致。触摸坐标在 TouchRelayView 做同样的
/// 逆映射，拖动方向才与画面一致。
struct StreamPreviewView: UIViewRepresentable {
    let client: StreamClient

    func makeUIView(context: Context) -> UIImageView {
        let view = StreamImageView(frame: .zero)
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
            view?.showFrame(image)
        }
        return view
    }

    func updateUIView(_ uiView: UIImageView, context: Context) {}
}

/// 缓存最新帧的 CGImage：界面方向变化（旋转会触发 layoutSubviews）时按新方向
/// 重建 UIImage。用 imageOrientation 而不是 transform 旋转，aspect-fill 会按
/// 转置后的图像尺寸重新铺排，无需手工维护转置后的 frame。
final class StreamImageView: UIImageView {
    private var frameCGImage: CGImage?
    private var displayOrientation: UIImage.Orientation = .up

    func showFrame(_ image: UIImage) {
        guard let cg = image.cgImage else { return }
        frameCGImage = cg
        self.image = UIImage(cgImage: cg, scale: 1, orientation: displayOrientation)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 旋转动画期间本方法会被多次调用，orientation 未变时直接跳过。
        // 注意 UIInterfaceOrientation 的 left/right 与设备方向相反：
        // landscapeRight = 充电口/Home 键在物理右侧（设备逆时针转 90 度），
        // 此时相机逆时针 roll，画面需逆时针转 90 度回正
        let orientation: UIImage.Orientation
        switch window?.windowScene?.interfaceOrientation {
        case .landscapeLeft:  orientation = .right   // 充电口在左：画面顺时针转 90 度回正
        case .landscapeRight: orientation = .left    // 充电口在右：画面逆时针转 90 度回正
        default:              orientation = .up
        }
        guard orientation != displayOrientation else { return }
        displayOrientation = orientation
        if let cg = frameCGImage {
            image = UIImage(cgImage: cg, scale: 1, orientation: orientation)
        }
    }
}
