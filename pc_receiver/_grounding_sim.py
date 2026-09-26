# 数值仿真：复现 receiver.gd 的 _apply_depth_grounding 管线，评估贴地误差。
#
# 【结论（2026-09）】根因 = 虚拟相机写死 60° FOV，而真实竖屏垂直 FOV = 2*atan(960/fx)：
#   14 Pro 及之后主摄 fx≈1330~1390 → 真实 ≈69~72°，桌面尺度俯视拖动时贴地收敛点
#   系统性沉 3~12cm（俯视看不出、平视就见脚陷地里）。60° 恰好是 12 Pro（fx≈1663）的值。
#   修复：receiver.gd 每帧用 metadata.camera.intrinsics 自校准 FOV（headless 测试
#   _test_fov_grounding.gd 验证校准后反投影精确归零）。本脚本保留作推导记录。
#
# 管线（真实几何）：
#   1. 手机相机（真实内参 fx）拍到的地面深度图，与相机图像同 FOV 对齐（Apple 文档）。
#   2. PC 画布 720x1280，相机图 960x1280 以 KEEP_ASPECT_COVERED 铺满（水平裁到 75%）。
#   3. 深度采样：canvas uv -> 图像 uv（cover 裁剪补偿 = 中心缩放 (fy,fx)）-> rot1 -> 深度图。
#      现有 DEPTH_UV_SCALE=(1,0.75) 与该推导在 9:16 画布下等价（此处直接按正确映射采样）。
#   4. 虚拟相机固定 fov=60（KEEP_HEIGHT，aspect 720/1280），
#      world = project_position(screen_px, d)，取 world.y 当地面高度。
#
# 真实相机竖屏垂直 FOV = 2*atan(960/fx)（fx 为 1920x1440 原始 capturedImage 的焦距）。
# 若 60° 与真实 FOV 不一致，采样到的深度 d 对应的真实射线与虚拟相机射线方向不同，
# 反投影出的世界点高度就会出现随俯仰角/距离变化的系统性偏差。

import math

CAM_H = 1.4          # 手持高度（米）
CANVAS_W, CANVAS_H = 720.0, 1280.0
IMG_W, IMG_H = 960.0, 1280.0
VFOV_VIRT = 60.0     # receiver.gd DEFAULT_FOV_DEGREES
ASPECT_V = CANVAS_W / CANVAS_H

# canvas uv -> 图像 uv（cover 裁剪：竖屏画布比 3:4 图像窄 → 水平裁剪）
FX = (CANVAS_W / CANVAS_H) / (IMG_W / IMG_H)   # 0.75，图像水平可见比例
FY = 1.0

def project_ray_angles(uv, vfov_real, hfov_real_img):
    """canvas uv -> (虚拟相机射线角, 真实相机射线角)（竖直平面内，向下为正，弧度）"""
    u, v = uv
    tan_v = math.tan(math.radians(VFOV_VIRT) / 2)
    theta_virt = math.atan((2 * v - 1) * tan_v)          # 虚拟相机竖直角
    tan_hr = math.tan(hfov_real_img / 2)
    iu = FX * u + (1 - FX) / 2
    iv = FY * v + (1 - FY) / 2
    phi_y = math.atan((2 * iv - 1) * math.tan(math.radians(vfov_real) / 2))
    phi_x = math.atan((2 * iu - 1) * tan_hr)
    return theta_virt, phi_y, phi_x

def floor_depth(phi_y, phi_x, pitch, fx_for_x=False):
    """真实相机俯角 pitch，射线角 (phi_y 竖直, phi_x 水平)，与地面 y=0 相交的 z 深度。"""
    # 相机系射线方向（y 上，-z 前）：dir = (sin phi_x * cos?, -sin?, ...)；直接构造后变换
    dx = math.tan(phi_x)
    dy = -math.tan(phi_y)
    dz = -1.0
    n = math.sqrt(dx * dx + dy * dy + dz * dz)
    dx, dy, dz = dx / n, dy / n, dz / n
    # 相机俯角 pitch（向下为正）→ 世界系：绕 x 轴旋转
    wy = dy * math.cos(pitch) + dz * math.sin(pitch) * -1  # 俯视时 -z 前方向下倾
    # 直接用几何：世界方向 = R * dir，R = 俯视 pitch 绕 x
    # forward = (0, -sin p, cos p), up = (0, cos p, sin p), right = (1,0,0)
    p = pitch
    fwd = (0.0, -math.sin(p), math.cos(p))
    up = (0.0, math.cos(p), math.sin(p))
    right = (1.0, 0.0, 0.0)
    wd = (dx * right[0] + dy * up[0] + dz * (-fwd[0]),
          dx * right[1] + dy * up[1] + dz * (-fwd[1]),
          dx * right[2] + dy * up[2] + dz * (-fwd[2]))
    if wd[1] >= 0:
        return None  # 射线不落地
    t = -CAM_H / wd[1]  # 欧氏距离
    # z 深度 = 相机平面法向（fwd）分量
    return t * (wd[0] * fwd[0] + wd[1] * fwd[1] + wd[2] * fwd[2])

def grounding_target(uv, pitch, vfov_real, hfov_real_img):
    """复现 _apply_depth_grounding 的单帧计算，返回 world.y。"""
    u, v = uv
    theta_virt, phi_y, phi_x = project_ray_angles(uv, vfov_real, hfov_real_img)
    d = floor_depth(phi_y, phi_x, pitch)
    if d is None:
        return None
    # project_position: 虚拟相机系 (x_v, y_v, -d)，屏幕 y 向下 → 相机系 y 取反
    tan_v = math.tan(math.radians(VFOV_VIRT) / 2)
    y_v = (1 - 2 * v) * tan_v * d
    x_v = (2 * u - 1) * ASPECT_V * tan_v * d
    # 相机系 -> 世界系：world = cam_pos + x_v*right + y_v*up + d*fwd
    p = pitch
    fwd = (0.0, -math.sin(p), math.cos(p))
    up = (0.0, math.cos(p), math.sin(p))
    right = (1.0, 0.0, 0.0)
    wy = CAM_H + x_v * right[1] + y_v * up[1] + d * fwd[1]
    return wy

def probe_uv_for_height(h, pitch, vfov_real, hfov_real_img, horiz_dist):
    """模型脚底位于世界 (0, h, 水平距离 horiz_dist) 时，其 canvas uv（虚拟相机 unproject）。"""
    p = pitch
    fwd = (0.0, -math.sin(p), math.cos(p))
    up = (0.0, math.cos(p), math.sin(p))
    rel = (0.0, h - CAM_H, horiz_dist)
    z_cam = rel[0] * fwd[0] + rel[1] * fwd[1] + rel[2] * fwd[2]   # 前向深度
    if z_cam <= 0.01:
        return None
    y_cam = rel[1] * up[1] + rel[2] * up[2]  # + x 分量为 0
    tan_v = math.tan(math.radians(VFOV_VIRT) / 2)
    v = 0.5 - (y_cam / z_cam) / (2 * tan_v)   # 屏幕向下的坐标系
    u = 0.5
    return (u, v)

def converge(pitch, vfov_real, hfov_real_img, horiz_dist, iters=400):
    """迭代 ground_y 平滑收敛（GROUND_SMOOTH=0.3, MAX_STEP=0.05, JUMP_REJECT=0.3）。"""
    h = 0.0
    ready = False
    for _ in range(iters):
        uv = probe_uv_for_height(h, pitch, vfov_real, hfov_real_img, horiz_dist)
        if uv is None or not (0.0 <= uv[1] <= 1.0):
            return h, False  # 出视口 → 贴地冻结
        t = grounding_target(uv, pitch, vfov_real, hfov_real_img)
        if t is None:
            return h, False
        if not ready:
            h = t
            ready = True
        else:
            delta = t - h
            if abs(delta) > 0.3:
                delta = max(-0.05, min(0.05, delta))
            h += delta * 0.3
    return h, True

print(f"{'fx':>6} {'vfov真实':>8} | 场景（俯角, 模型水平距离） -> 收敛脚底高度（误差 = 高于地面为正）")
print("-" * 100)
for cam_h, label in [(1.4, "手持"), (0.45, "桌面")]:
    CAM_H = cam_h
    for fx in [1330, 1390, 1500, 1663, 1730, 1800]:
        vfov_real = 2 * math.degrees(math.atan(960.0 / fx))
        hfov_img = 2 * math.atan((IMG_W / 2) / (fx * IMG_H / 1920.0))  # 竖屏水平 FOV（对应原图 1440 轴）
        row = f"{label} h={cam_h} fx={fx:>4} {vfov_real:>5.1f}° |"
        for pitch_deg, dist in [(45, 0.8), (45, 1.5), (30, 1.0), (30, 2.0), (15, 1.0), (0, 0.9), (0, 3.0)]:
            h, ok = converge(math.radians(pitch_deg), vfov_real, hfov_img, dist)
            row += f"  ({pitch_deg:>2}°,{dist}m):{'出界' if not ok else f'{h:+.3f}m'}"
        print(row)
