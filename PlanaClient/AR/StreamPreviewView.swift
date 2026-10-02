import SwiftUI
import UIKit

/// 显示 Godot 回传画面的视图：未收到帧时透明，露出底下的 AR 实时画面；
/// 收到帧后以 aspect-fill 铺满屏幕，展示 Godot 的完整渲染结果。
///
/// 方向策略：Godot 端始终渲染竖屏画布（720x1280），画面里世界的方向完全由
/// ARKit 位姿决定——手机横持时相机物理上 roll 了 90 度，ARKit 把这个 roll
/// 记进了位姿，Godot 渲染出的画面内容也随之转了 90 度。因此横屏显示时把
/// 画面转置回正（transform 旋转 ±90°），模型保持正立；界面其余部分（控制
/// 栏等）随系统转屏正常旋转，文字横屏可读。
///
/// 转置用 imageView 的 transform 实现（bounds 恒为竖屏物理尺寸，只旋转），
/// 方向变化时用与系统转屏同长的动画过渡：画面与界面同步转过去，避免
/// "orientation 瞬跳 + 界面慢转"叠加出的诡异观感。触摸坐标在 TouchRelayView
/// 做同样的逆映射，拖动方向才与画面一致。
struct StreamPreviewView: UIViewRepresentable {
    let client: StreamClient

    func makeUIView(context: Context) -> RotationCompensatingView {
        let view = RotationCompensatingView(frame: .zero)
        client.onFrame = { [weak view] image in
            view?.streamImage = image
        }
        return view
    }

    func updateUIView(_ uiView: RotationCompensatingView, context: Context) {}
}

/// 容器由 SwiftUI 铺满全屏；内部 imageView 手动布局：
///   竖屏         transform = identity，铺满
///   横屏（右）    逆时针转 90°  + 尺寸转置（充电口在右）
///   横屏（左）    顺时针转 90°  + 尺寸转置（充电口在左）
/// imageView 的 bounds 恒为竖屏物理尺寸（短边 x 长边），横竖屏只差 transform
/// ——转屏动画因此是纯旋转插值，画面不会先胀后缩。
final class RotationCompensatingView: UIView {
    private let imageView = UIImageView()
    private var appliedOrientation: UIInterfaceOrientation?
    /// 与系统转屏动画时长对齐，让画面旋转和界面旋转同步完成
    private static let rotationDuration: TimeInterval = 0.3

    /// Godot 回传帧（方向恒 .up，转置由 transform 负责）
    var streamImage: UIImage? {
        didSet { imageView.image = streamImage }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        imageView.backgroundColor = .clear
        addSubview(imageView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 转屏动画期间本方法会逐帧调用，方向未变时直接跳过
        let orientation = window?.windowScene?.interfaceOrientation ?? .portrait
        guard orientation != appliedOrientation else { return }
        let isFirstLayout = appliedOrientation == nil
        appliedOrientation = orientation
        if isFirstLayout {
            applyLayout(for: orientation)
        } else {
            UIView.animate(withDuration: Self.rotationDuration, delay: 0,
                           options: [.beginFromCurrentState, .curveEaseInOut]) {
                self.applyLayout(for: orientation)
            }
        }
    }

    private func applyLayout(for orientation: UIInterfaceOrientation) {
        // bounds 的短/长边与当前方向无关（min/max 免疫转屏动画中的中间尺寸），
        // 中心也恒为容器中心，所以横竖屏切换只有 transform 在动
        let short = min(bounds.width, bounds.height)
        let long = max(bounds.width, bounds.height)
        imageView.bounds = CGRect(x: 0, y: 0, width: short, height: long)
        imageView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        switch orientation {
        case .landscapeLeft:   // 充电口在左：画面顺时针转 90 度回正
            imageView.transform = CGAffineTransform(rotationAngle: .pi / 2)
        case .landscapeRight:  // 充电口在右：画面逆时针转 90 度回正
            imageView.transform = CGAffineTransform(rotationAngle: -.pi / 2)
        default:
            imageView.transform = .identity
        }
    }
}
