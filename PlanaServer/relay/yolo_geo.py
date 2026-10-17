"""YOLO -> 3D 的纯几何工具（独立于 ultralytics，方便 headless 单测）。

链路约定
--------
iPhone 每帧发三样东西（经 relay 的 /sensor 转发给 yolo_api）：

  camera.jpg     竖屏、`oriented(.right)` 后的相机图（如 960x1280）
  depth          横向 LiDAR 深度图（默认 256x192），与原始相机图同 FOV
  metadata       camera.intrinsics（原始 1920x1440 像素坐标）、camera.pose
                 （ARKit 世界位姿）、marker（ARImageAnchor 位姿）

关键坐标：
  * ARKit 世界坐标：米，+Y 向上，相机朝 -Z。每次 ARSession.run 都会重置，
    所以不能直接当长期记忆。
  * 房间坐标：由桌面标记定义。原点 = 标记中心，+Y 仍取重力向上，
    X 取标记自身的 X 轴在水平面的投影。标记是实物、固定不动，所以
    房间坐标跨启动稳定——这是方案 B 的核心。
  * 本模块只做数学，不做模型推理，也不读 config。

像素方向（与 Godot 端 depth_data.gd 的 DEPTH_UV_ROTATION=1 一致）：
  竖屏图归一化坐标 (u, v) -> 原始横向深度图归一化坐标 (v, 1-u)
  Godot 里还要乘 DEPTH_UV_SCALE=(1,0.75)，那是因为串流画布对相机图做了
  COVERED 裁剪；yolo_api 拿到的是完整相机图，所以这里不缩放。

采样点：
  box_center       框中心（物体可见表面，默认）
  box_bottom_center 框底边中心（物体与桌面/地面的接触点）
  两者都只决定“从哪个像素取深度”，3D 反投影公式相同。
"""
from __future__ import annotations

import math
import zlib

import numpy as np

# 常见 COCO 类别的中文名；yolo_api 返回时用，未列出的保留英文
COCO_ZH = {
    "person": "人", "bicycle": "自行车", "car": "汽车", "motorcycle": "摩托车",
    "airplane": "飞机", "bus": "公交车", "train": "火车", "truck": "卡车",
    "boat": "船", "traffic light": "红绿灯", "fire hydrant": "消防栓",
    "stop sign": "停车标志", "parking meter": "停车计时器", "bench": "长椅",
    "bird": "鸟", "cat": "猫", "dog": "狗", "horse": "马", "sheep": "羊",
    "cow": "牛", "elephant": "大象", "bear": "熊", "zebra": "斑马",
    "giraffe": "长颈鹿", "backpack": "背包", "umbrella": "雨伞",
    "handbag": "手提包", "tie": "领带", "suitcase": "行李箱",
    "frisbee": "飞盘", "skis": "滑雪板", "snowboard": "单板滑雪板",
    "sports ball": "球", "kite": "风筝", "baseball bat": "棒球棒",
    "baseball glove": "棒球手套", "skateboard": "滑板",
    "surfboard": "冲浪板", "tennis racket": "网球拍", "bottle": "瓶子",
    "wine glass": "酒杯", "cup": "杯子", "fork": "叉子", "knife": "刀",
    "spoon": "勺子", "bowl": "碗", "banana": "香蕉", "apple": "苹果",
    "sandwich": "三明治", "orange": "橙子", "broccoli": "西兰花",
    "carrot": "胡萝卜", "hot dog": "热狗", "pizza": "披萨",
    "donut": "甜甜圈", "cake": "蛋糕", "chair": "椅子", "couch": "沙发",
    "potted plant": "盆栽", "bed": "床", "dining table": "桌子",
    "toilet": "马桶", "tv": "电视", "laptop": "笔记本电脑", "mouse": "鼠标",
    "remote": "遥控器", "keyboard": "键盘", "cell phone": "手机",
    "microwave": "微波炉", "oven": "烤箱", "toaster": "烤面包机",
    "sink": "水槽", "refrigerator": "冰箱", "book": "书", "clock": "钟",
    "vase": "花瓶", "scissors": "剪刀", "teddy bear": "玩偶熊",
    "hair drier": "吹风机", "toothbrush": "牙刷",
}


# ------------------------------------------------------------------ 深度 ----

def decode_depth(raw: bytes, width: int, height: int,
                 encoding: str) -> np.ndarray | None:
    """按 relay 的三种深度编码解码成 (height, width) float32 米。"""
    if not raw or width <= 0 or height <= 0:
        return None
    count = width * height
    try:
        if encoding == "float16-zlib":
            data = zlib.decompress(raw)
            if len(data) < count * 2:
                return None
            arr = np.frombuffer(data[:count * 2], dtype="<f2")
        elif encoding == "float16":
            if len(raw) < count * 2:
                return None
            arr = np.frombuffer(raw[:count * 2], dtype="<f2")
        elif encoding == "float32-meters":
            if len(raw) < count * 4:
                return None
            arr = np.frombuffer(raw[:count * 4], dtype="<f4")
        else:
            return None
    except (zlib.error, ValueError):
        return None
    return arr.astype(np.float32).reshape(height, width)


def depth_uv_from_portrait(u: float, v: float) -> tuple[float, float]:
    """竖屏相机图归一化 UV -> 原始横向深度图归一化 UV。"""
    return v, 1.0 - u


def sample_depth(depth: np.ndarray, u: float, v: float,
                 radius: int = 2) -> float | None:
    """在深度图上取邻域中值；无效返回 None。"""
    if depth is None or depth.size == 0:
        return None
    h, w = depth.shape
    x = int(round(u * (w - 1)))
    y = int(round(v * (h - 1)))
    x0, x1 = max(0, x - radius), min(w, x + radius + 1)
    y0, y1 = max(0, y - radius), min(h, y + radius + 1)
    window = depth[y0:y1, x0:x1]
    valid = window[np.isfinite(window) & (window > 0.05)]
    if valid.size == 0:
        return None
    return float(np.median(valid))


# ------------------------------------------------------------------ 位姿 ----

def matrix_from_column_major(values: list | tuple) -> np.ndarray:
    """Swift simd_float4x4 的 16 个列主序值 -> 4x4 行主序矩阵。"""
    return np.asarray(values, dtype=np.float64).reshape(4, 4).T


def pose_rt(pose: dict) -> tuple[np.ndarray, np.ndarray]:
    """metadata.camera.pose（position + xyzw 四元数）-> (R, t)。"""
    p = np.asarray(pose["position"], dtype=np.float64)
    x, y, z, w = (float(v) for v in pose["quaternion"])
    xx, yy, zz = x * x, y * y, z * z
    xy, xz, yz = x * y, x * z, y * z
    wx, wy, wz = w * x, w * y, w * z
    r = np.array([
        [1 - 2 * (yy + zz), 2 * (xy - wz), 2 * (xz + wy)],
        [2 * (xy + wz), 1 - 2 * (xx + zz), 2 * (yz - wx)],
        [2 * (xz - wy), 2 * (yz + wx), 1 - 2 * (xx + yy)],
    ], dtype=np.float64)
    return r, p


def intrinsics_fxfycxcy(values: list | tuple) -> tuple[float, float, float, float]:
    """simd_float3x3 列主序 intrinsics -> (fx, fy, cx, cy)。"""
    if len(values) < 9:
        raise ValueError("intrinsics needs 9 values")
    return (float(values[0]), float(values[4]),
            float(values[6]), float(values[7]))


# ------------------------------------------------------------ 2D -> 3D ----

def unproject_portrait_pixel(u_px: float, v_px: float, image_w: int,
                             image_h: int, depth_m: float,
                             intrinsics: tuple[float, float, float, float],
                             raw_w: int, raw_h: int,
                             camera_rt: tuple[np.ndarray, np.ndarray],
                             ) -> tuple[np.ndarray, tuple[float, float]]:
    """竖屏 JPEG 像素 + 平面深度 -> (ARKit 世界坐标, 深度图 UV)。

    ARKit sceneDepth 是沿相机光轴的平面深度（与 Godot project_position 的
    depth 参数一致），所以射线取 z=-1、按 depth 缩放，而不是欧氏距离。
    """
    u = u_px / max(image_w, 1)
    v = v_px / max(image_h, 1)
    du, dv = depth_uv_from_portrait(u, v)
    fx, fy, cx, cy = intrinsics
    u_raw = du * raw_w
    v_raw = dv * raw_h
    x_cam = (u_raw - cx) / fx * depth_m
    y_cam = -(v_raw - cy) / fy * depth_m
    z_cam = -depth_m
    r, t = camera_rt
    point = r @ np.array([x_cam, y_cam, z_cam], dtype=np.float64) + t
    return point, (du, dv)


# ------------------------------------------------------------ 房间坐标 ----

def room_from_marker(marker_values: list | tuple,
                     ) -> tuple[np.ndarray, np.ndarray]:
    """ARImageAnchor 变换 -> (R_room, origin)。

    R_room 的列是房间三轴在 ARKit 世界里的方向；p_room = R_room.T @ (p - origin)。
    +Y 强制取重力方向，X 取标记 X 轴的水平投影（标记竖直/平放都成立）。
    """
    m = matrix_from_column_major(marker_values)
    r = m[:3, :3]
    origin = m[:3, 3]
    up = np.array([0.0, 1.0, 0.0])
    axis = r[:, 0]
    horizontal = axis - up * float(np.dot(axis, up))
    if float(np.linalg.norm(horizontal)) < 0.2:
        axis = r[:, 1]
        horizontal = axis - up * float(np.dot(axis, up))
    norm = float(np.linalg.norm(horizontal))
    if norm < 1e-6:
        raise ValueError("marker has no horizontal axis")
    x_axis = horizontal / norm
    z_axis = np.cross(x_axis, up)
    z_norm = float(np.linalg.norm(z_axis))
    if z_norm < 1e-6:
        raise ValueError("degenerate room frame")
    z_axis = z_axis / z_norm
    return np.column_stack([x_axis, up, z_axis]), origin


def to_room(point: np.ndarray, room: tuple[np.ndarray, np.ndarray]) -> np.ndarray:
    r_room, origin = room
    return r_room.T @ (point - origin)


def from_room(point_room, room: tuple[np.ndarray, np.ndarray]) -> np.ndarray:
    """房间坐标 -> ARKit 世界坐标（to_room 的逆）。"""
    r_room, origin = room
    return r_room @ np.asarray(point_room, dtype=np.float64) + origin


# ------------------------------------------------------------------ 杂项 ----

def box_bottom_center(box: list | tuple) -> tuple[float, float]:
    """YOLO xyxy 像素框 -> 底边中心（物体与支撑面的接触点）。"""
    x1, y1, x2, y2 = (float(v) for v in box)
    return (x1 + x2) * 0.5, y2


def box_center(box: list | tuple) -> tuple[float, float]:
    """YOLO xyxy 像素框 -> 框中心（物体可见表面的中心）。"""
    x1, y1, x2, y2 = (float(v) for v in box)
    return (x1 + x2) * 0.5, (y1 + y2) * 0.5


def clamp(value: float, low: float, high: float) -> float:
    return max(low, min(high, value))


def distance(a, b) -> float:
    return float(np.linalg.norm(np.asarray(a, dtype=np.float64) -
                                np.asarray(b, dtype=np.float64)))


def ema(old, new, alpha: float) -> list[float]:
    a = np.asarray(old, dtype=np.float64)
    b = np.asarray(new, dtype=np.float64)
    return (a * (1.0 - alpha) + b * alpha).tolist()


def yaw_from_marker(marker_values: list | tuple) -> float:
    """标记绕重力轴的朝向（弧度，仅供调试/显示）。"""
    r_room, _ = room_from_marker(marker_values)
    return math.atan2(float(r_room[2, 0]), float(r_room[0, 0]))
