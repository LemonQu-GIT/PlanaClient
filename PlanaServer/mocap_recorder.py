"""动捕录制器：把镜头前的人录成 ardy 格式的动作 npz，供 Godot 直接播放。

与 hand_tracker.py 同款链路：连接 server.py 的 /sensor 通道订阅 iPhone 的
JPEG + LiDAR 深度（无需 Godot、无需 ardy 模型参与），用 MediaPipe PoseLandmarker
读 33 个身体关键点，再用深度图把关键点抬到 ARKit 世界坐标（米、Y 上），
逐帧解算 cskel27 全局旋转，停止录制时写盘：

    motions/mocap_YYYYmmdd_HHMMSS.npz

字段与 generate_motion_offline.py / TUTORIAL.md 5.2 完全一致
（global_rot_mats [T,27,3,3]、root_positions、posed_joints、fps、text，另附
local_rot_mats / foot_contacts / global_root_heading / smooth_root_pos），
Godot 端 ardy_motion_client.gd::load_npz_loop 可直接循环播放：
    /control 发 {"type":"play_npz","path":"<绝对路径>"}

3D 估计策略（深度只做"定位+前后"，不做逐点修正）：
  1) MediaPipe world landmarks（髋部原点、米）提供骨架的相对形状/方向——2D 稳定
     但绝对比例因人而异，因此先按 S 做 8 秒 A-pose 体型标定（骨长存
     mocap_body.json），运行时把 MP 骨架逐段重建为"方向 MP、长度标定值"；
  2) 深度锚点（肩/髋/膝等）经 Umeyama 相似变换（镜像候选自动判定并持久化到
     mocap_calibration.json）给骨架做全局定位/朝向——这就是深度的"基本位置
     +前后"职责。镜像候选加滞后：证据不足沿用上一帧，防对称姿势逐帧翻转。
  3) 不做逐关键点的深度位置替换：轮廓边缘/手持物会让深度采样采到背景或
     物体表面，反而把姿势带歪（实测直立被识别成弯腰）。

conda pro 环境运行：python mocap_recorder.py
依赖：websockets numpy opencv-python mediapipe(>=1.0 tasks API)
模型：pose_landmarker_full.task（与本脚本同目录，下载地址见 MODEL_URL）

预览窗口按键：  空格=开始/停止录制  S=体型标定（8秒走到位后自动采集A-pose）
                C=重新判定手性  Q/Esc=退出
无预览模式（--no-preview）在控制台输入：r=开始/停止  s=体型标定  q=退出
自检（无需手机）：python mocap_recorder.py --selftest
"""

import argparse
import asyncio
import json
import struct
import sys
import threading
import time
import tempfile
import zlib
from pathlib import Path

import cv2
import numpy as np
import websockets
from websockets.exceptions import ConnectionClosed

from relay.config_util import load_config

import mediapipe as mp
from mediapipe.tasks import python as mp_python
from mediapipe.tasks.python import vision

# ---------------------------------------------------------------------------
# 常量与骨架定义
# ---------------------------------------------------------------------------

RELAY_URL = str(load_config()["sensor"]["url"])
MODEL_PATH = Path(__file__).resolve().parent / "pose_landmarker_full.task"
MODEL_URL = ("https://storage.googleapis.com/mediapipe-models/pose_landmarker/"
             "pose_landmarker_full/float16/latest/pose_landmarker_full.task")
OUT_DIR = Path(__file__).resolve().parent / "motions"

DRAIN_TIMEOUT = 0.005      # 丢积压帧的探测窗口（秒）
VIS_MIN = 0.5              # 关键点可见性门槛
_HEAD_REL_NECK_LIMIT = np.radians(60.0)   # 头相对颈的总角限位（转头 >90° 时 MediaPipe
# 会把远侧耳朵估到错误一侧，耳线翻转会让头 180° "镜像"+甩出身体，这里兜底）

# cskel27 骨序（ardy/skeleton/definitions.py::CoreSkeleton27），
# npz 的 global_rot_mats/posed_joints 轴 1 必须严格按此顺序。
BONE_NAMES = [
    "Hips", "Spine", "Spine1", "Spine2", "Spine3", "Neck", "Head",
    "RightShoulder", "RightArm", "RightForeArm", "RightHand", "RightHandEnd",
    "RightHandThumb1", "LeftShoulder", "LeftArm", "LeftForeArm", "LeftHand",
    "LeftHandEnd", "LeftHandThumb1", "RightUpLeg", "RightLeg", "RightFoot",
    "RightToeBase", "LeftUpLeg", "LeftLeg", "LeftFoot", "LeftToeBase",
]
BONE_INDEX = {n: i for i, n in enumerate(BONE_NAMES)}
PARENT_IDX = np.array([
    -1,               # Hips
    0, 1, 2, 3, 4, 5,  # Spine..Head
    4, 7, 8, 9, 10, 10,   # R shoulder/arm/forearm/hand/end/thumb1
    4, 13, 14, 15, 16, 16,  # L ...
    0, 19, 20, 21,        # R upleg/leg/foot/toebase
    0, 23, 24, 25,        # L ...
], dtype=np.int64)

# T-pose 关节坐标（髋部为原点，Y 上，面朝 +Z，+X 角色左侧），单位米。
# 来源：E:/ardy/ardy/assets/skeletons/cskel27/joints.p（torch.load 后原样抄录）。
REST = np.array([
    [0.0000, 0.0000, 0.0000],     # Hips
    [0.0000, 0.0710, -0.0473],    # Spine
    [0.0000, 0.1642, -0.0638],    # Spine1
    [0.0000, 0.2585, -0.0720],    # Spine2
    [0.0000, 0.3531, -0.0720],    # Spine3
    [0.0000, 0.6016, -0.0365],    # Neck
    [0.0000, 0.7298, -0.0139],    # Head
    [-0.0320, 0.5259, -0.0187],   # RightShoulder
    [-0.1909, 0.5259, -0.0187],   # RightArm
    [-0.4863, 0.5259, -0.0187],   # RightForeArm
    [-0.7190, 0.5259, -0.0187],   # RightHand
    [-0.7886, 0.5259, -0.0187],   # RightHandEnd
    [-0.7468, 0.5074, 0.0277],    # RightHandThumb1
    [0.0320, 0.5259, -0.0187],    # LeftShoulder
    [0.1909, 0.5259, -0.0187],    # LeftArm
    [0.4863, 0.5259, -0.0187],    # LeftForeArm
    [0.7190, 0.5259, -0.0187],    # LeftHand
    [0.7886, 0.5259, -0.0187],    # LeftHandEnd
    [0.7468, 0.5074, 0.0277],     # LeftHandThumb1
    [-0.0949, -0.0277, 0.0000],   # RightUpLeg
    [-0.0949, -0.4398, 0.0000],   # RightLeg
    [-0.0949, -0.8959, 0.0000],   # RightFoot
    [-0.0949, -0.9544, 0.1607],   # RightToeBase
    [0.0949, -0.0277, 0.0000],    # LeftUpLeg
    [0.0949, -0.4398, 0.0000],    # LeftLeg
    [0.0949, -0.8959, 0.0000],    # LeftFoot
    [0.0949, -0.9544, 0.1607],    # LeftToeBase
])
# 骨向量：parent -> child 的 T-pose 偏移。cskel27 的 rest 全局旋转全为单位阵，
# 故该"T-pose 世界偏移"同时就是父骨局部系里的 rest 偏移。
REST_BONE = REST - REST[PARENT_IDX.clip(0)]
REST_BONE[0] = 0.0

# MediaPipe BlazePose 33 关键点索引（左右按被拍摄者的解剖学命名）
MP = dict(nose=0, l_ear=7, r_ear=8, l_sho=11, r_sho=12, l_elb=13, r_elb=14,
          l_wri=15, r_wri=16, l_pinky=17, r_pinky=18, l_index=19, r_index=20,
          l_thumb=21, r_thumb=22, l_hip=23, r_hip=24, l_knee=25, r_knee=26,
          l_ank=27, r_ank=28, l_heel=29, r_heel=30, l_toe=31, r_toe=32)

# 参与深度标定的关键点。手腕必须排除：手持物体（平板/手机/道具）时该处深度
# 采到的是物体表面，比真实手腕靠前 20cm+，会把整个相似变换拖歪（实测脊柱倾斜）。
# 躯干+腿为主，肘部保留（四肢出画时补充展开度，偶发污染由截断拟合兜底）。
CALIB_LANDMARKS = [0, 7, 8, 11, 12, 13, 14, 23, 24, 25, 26, 27, 28]


# ---------------------------------------------------------------------------
# 小型数学工具（Wahba/Umeyama 的 SVD 解、swing、四元数，全部 numpy 实现）
# ---------------------------------------------------------------------------

def rodrigues(axis, angle: float) -> np.ndarray:
    """轴角 -> 旋转矩阵。"""
    axis = np.asarray(axis, dtype=np.float64)
    n = np.linalg.norm(axis)
    if n < 1e-12:
        return np.eye(3)
    axis = axis / n
    c, s = np.cos(angle), np.sin(angle)
    K = np.array([[0, -axis[2], axis[1]],
                  [axis[2], 0, -axis[0]],
                  [-axis[1], axis[0], 0]])
    return c * np.eye(3) + s * K + (1.0 - c) * np.outer(axis, axis)


def swing(a, b) -> np.ndarray:
    """把向量 a 转到向量 b 的最短弧旋转（绕 a×b 轴）。"""
    a = np.asarray(a, float)
    b = np.asarray(b, float)
    a = a / (np.linalg.norm(a) + 1e-12)
    b = b / (np.linalg.norm(b) + 1e-12)
    axis = np.cross(a, b)
    s = np.linalg.norm(axis)
    c = float(np.dot(a, b))
    if s < 1e-9:
        if c > 0:
            return np.eye(3)
        ref = np.array([1.0, 0, 0]) if abs(a[0]) < 0.9 else np.array([0, 1.0, 0])
        return rodrigues(np.cross(a, ref), np.pi)
    return rodrigues(axis, np.arctan2(s, c))


def wahba(pairs, default=None) -> np.ndarray:
    """加权 Wahba 问题：求 R 最小化 sum w*||R a - b||^2。

    pairs: [(a_i, b_i, w_i), ...]；a/b 任一为 None/NaN/零向量的项自动跳过。
    只有一个有效向量时退化为 swing（最短弧，扭转自由），没有则返回 default。
    """
    valid = []
    for a, b, w in pairs:
        if a is None or b is None:
            continue
        a = np.asarray(a, float)
        b = np.asarray(b, float)
        if not (np.all(np.isfinite(a)) and np.all(np.isfinite(b))):
            continue
        if np.linalg.norm(a) < 1e-6 or np.linalg.norm(b) < 1e-6:
            continue
        valid.append((a, b, w))
    if not valid:
        return np.eye(3) if default is None else default
    if len(valid) == 1:
        a, b, _ = valid[0]
        return swing(a, b)
    H = np.zeros((3, 3))
    for a, b, w in valid:
        a = a / np.linalg.norm(a)
        b = b / np.linalg.norm(b)
        H += w * np.outer(a, b)
    U, _S, Vt = np.linalg.svd(H)
    D = np.diag([1.0, 1.0, float(np.sign(np.linalg.det(U @ Vt)))])
    R = (U @ D @ Vt).T        # 列向量约定（与 umeyama 一致）
    if not np.isfinite(R).all():
        return np.eye(3) if default is None else default
    return R


def umeyama(src: np.ndarray, dst: np.ndarray, w: np.ndarray = None):
    """带缩放的相似变换对齐（无反射）：dst ≈ s * R @ src + t。返回 (s, R, t)。

    w: 可选逐点权重（如躯干拟合时给头部低权重）。
    """
    src = np.asarray(src, float)
    dst = np.asarray(dst, float)
    if w is None:
        mu_s = src.mean(axis=0)
        mu_d = dst.mean(axis=0)
        sc = src - mu_s
        dc = dst - mu_d
        wsum = len(src)
    else:
        w = np.asarray(w, float)
        wsum = float(w.sum())
        mu_s = (w[:, None] * src).sum(axis=0) / wsum
        mu_d = (w[:, None] * dst).sum(axis=0) / wsum
        sc = src - mu_s
        dc = dst - mu_d
    H = (sc * (w[:, None] if w is not None else 1.0)).T @ dc / wsum
    U, S, Vt = np.linalg.svd(H)
    D = np.diag([1.0, 1.0, float(np.sign(np.linalg.det(U @ Vt)))])
    R = (U @ D @ Vt).T          # 列向量约定：b = R a
    var_s = float(((sc ** 2).sum(axis=1) * (w if w is not None else 1.0)).sum() / wsum)
    s = float((S * np.diag(D)).sum() / var_s) if var_s > 1e-9 else 1.0
    t = mu_d - s * R @ mu_s
    return s, R, t


def apply_similarity(points: np.ndarray, s: float, R: np.ndarray, t: np.ndarray) -> np.ndarray:
    return (R @ np.asarray(points).T).T * s + t


def mat_to_quat(R: np.ndarray) -> np.ndarray:
    """旋转矩阵 -> 四元数 [x,y,z,w]（Godot 约定）。"""
    m = R
    tr = m[0, 0] + m[1, 1] + m[2, 2]
    if tr > 0:
        s = np.sqrt(tr + 1.0) * 2
        q = np.array([(m[2, 1] - m[1, 2]) / s, (m[0, 2] - m[2, 0]) / s,
                      (m[1, 0] - m[0, 1]) / s, 0.25 * s])
    elif m[0, 0] > m[1, 1] and m[0, 0] > m[2, 2]:
        s = np.sqrt(1.0 + m[0, 0] - m[1, 1] - m[2, 2]) * 2
        q = np.array([0.25 * s, (m[0, 1] + m[1, 0]) / s,
                      (m[0, 2] + m[2, 0]) / s, (m[2, 1] - m[1, 2]) / s])
    elif m[1, 1] > m[2, 2]:
        s = np.sqrt(1.0 + m[1, 1] - m[0, 0] - m[2, 2]) * 2
        q = np.array([(m[0, 1] + m[1, 0]) / s, 0.25 * s,
                      (m[1, 2] + m[2, 1]) / s, (m[0, 2] - m[2, 0]) / s])
    else:
        s = np.sqrt(1.0 + m[2, 2] - m[0, 0] - m[1, 1]) * 2
        q = np.array([(m[0, 2] + m[2, 0]) / s, (m[1, 2] + m[2, 1]) / s,
                      0.25 * s, (m[1, 0] - m[0, 1]) / s])
    return q / (np.linalg.norm(q) + 1e-12)


def quat_to_mat(q: np.ndarray) -> np.ndarray:
    """四元数 [x,y,z,w] -> 旋转矩阵。"""
    x, y, z, w = np.asarray(q) / (np.linalg.norm(q) + 1e-12)
    return np.array([
        [1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
        [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
        [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)],
    ])


def quat_slerp(qa: np.ndarray, qb: np.ndarray, t: float) -> np.ndarray:
    """四元数球面插值（[x,y,z,w]）。"""
    qa = np.asarray(qa, float)
    qb = np.asarray(qb, float)
    d = float(np.clip(np.dot(qa, qb), -1.0, 1.0))
    if d < 0:
        qb, d = -qb, -d
    if d > 0.9995:
        q = qa + t * (qb - qa)
        return q / (np.linalg.norm(q) + 1e-12)
    theta = np.arccos(d)
    q = np.sin((1 - t) * theta) / np.sin(theta) * qa \
        + np.sin(t * theta) / np.sin(theta) * qb
    return q / (np.linalg.norm(q) + 1e-12)


def fk_from_global(root_pos: np.ndarray, glob: np.ndarray) -> np.ndarray:
    """全局旋转 FK：posed[j] = posed[parent] + G[parent] @ rest_bone[j]。

    与 ardy 的约定一致：global_rot_mats 全为单位阵时 posed 就是 T-pose。
    """
    posed = np.zeros((27, 3))
    posed[0] = root_pos
    for j in range(1, 27):
        p = PARENT_IDX[j]
        posed[j] = posed[p] + glob[p] @ REST_BONE[j]
    return posed


# ---------------------------------------------------------------------------
# 包解析：4B 大端元数据长度 + JSON + JPEG + 深度（float16 位模式，转发端 zlib）
# ---------------------------------------------------------------------------

def parse_packet(message: bytes):
    if len(message) < 4:
        raise ValueError("binary packet is shorter than metadata header")
    metadata_size = struct.unpack(">I", message[:4])[0]
    metadata_end = 4 + metadata_size
    if metadata_end > len(message):
        raise ValueError("invalid metadata length")
    metadata = json.loads(message[4:metadata_end])
    image_start = metadata_end
    image_end = image_start + metadata["imageByteCount"]
    image_bytes = message[image_start:image_end]
    depth_end = image_end + metadata.get("depthByteCount", 0)
    depth_bytes = message[image_end:depth_end]
    return metadata, image_bytes, depth_bytes


def decode_depth(depth_bytes: bytes, encoding: str, width: int, height: int) -> np.ndarray:
    """深度字节流 -> float32 [H,W]（米），无效处为 NaN。"""
    if not depth_bytes or width <= 0 or height <= 0:
        return np.zeros((0, 0), dtype=np.float32)
    if encoding == "float16-zlib":
        depth_bytes = zlib.decompress(depth_bytes)
    raw = np.frombuffer(depth_bytes, dtype="<f2")   # float16 位模式，小端
    if raw.size < width * height:
        return np.zeros((0, 0), dtype=np.float32)
    depth = raw[: width * height].reshape(height, width).astype(np.float32)
    depth[~np.isfinite(depth) | (depth <= 0.05) | (depth > 12.0)] = np.nan
    return depth


def camera_geometry(metadata: dict):
    """从元数据取内参（raw 分辨率像素单位）与相机->ARKit 世界变换。

    Swift Matrix4x4.values 为列主序（columns 顺次拼接），reshape(4,4).T 还原；
    相机系：x 右、y 上、看向 -z；深度值为沿光轴的前向距离（>0）。
    """
    cam = metadata["camera"]
    intr = np.asarray(cam["intrinsics"]["values"], dtype=np.float64)
    fx, fy, cx, cy = intr[0], intr[4], intr[6], intr[7]   # 列主序 3x3
    T = np.asarray(cam["transform"]["values"], dtype=np.float64).reshape(4, 4).T
    return fx, fy, cx, cy, int(cam["rawWidth"]), int(cam["rawHeight"]), T


# 竖屏 JPEG = capturedImage 顺时针转 90°（ARSessionManager .oriented(.right)）：
#   竖屏归一化 (u_p, v_p) -> 横向原图归一化 (u_raw, v_raw) = (v_p, 1 - u_p)
# 深度图与 capturedImage 对齐（同为横向），像素坐标按分辨率比例缩放即可。
def portrait_uv_to_raw_uv(u_p: float, v_p: float):
    return v_p, 1.0 - u_p


def sample_depth(depth: np.ndarray, u_raw: float, v_raw: float, win: int = 4) -> float:
    """在深度图 (u_raw,v_raw) 处取 (2*win+1)^2 邻域有效值的中位数。"""
    h, w = depth.shape
    px = int(round(u_raw * (w - 1)))
    py = int(round(v_raw * (h - 1)))
    x0, x1 = max(0, px - win), min(w, px + win + 1)
    y0, y1 = max(0, py - win), min(h, py + win + 1)
    patch = depth[y0:y1, x0:x1]
    valid = patch[np.isfinite(patch)]
    if valid.size == 0:
        return float("nan")
    return float(np.median(valid))


def unproject_to_world(u_raw: float, v_raw: float, z: float,
                       fx, fy, cx, cy, depth_w: int, depth_h: int,
                       raw_w: int, raw_h: int, cam_T: np.ndarray) -> np.ndarray:
    """深度像素 -> 相机系 -> ARKit 世界系（米）。"""
    sx, sy = depth_w / raw_w, depth_h / raw_h
    fx_d, fy_d, cx_d, cy_d = fx * sx, fy * sy, cx * sx, cy * sy
    x_cam = (u_raw * depth_w - cx_d) / fx_d * z
    y_cam = -(v_raw * depth_h - cy_d) / fy_d * z   # 图像 v 向下，相机 y 向上
    p_cam = np.array([x_cam, y_cam, -z, 1.0])
    return (cam_T @ p_cam)[:3]


def project_world_to_portrait(p_world: np.ndarray, cam_T_inv: np.ndarray,
                              fx, fy, cx, cy, raw_w: int, raw_h: int):
    """ARKit 世界点 -> 竖屏 JPEG 归一化坐标 (u_p, v_p)（预览叠加用）。"""
    p_cam = (cam_T_inv @ np.append(np.asarray(p_world, float), 1.0))[:3]
    zf = -p_cam[2]
    if zf < 1e-3:
        return float("nan"), float("nan")
    u_raw = (cx + fx * p_cam[0] / zf) / raw_w
    v_raw = (cy - fy * p_cam[1] / zf) / raw_h
    return 1.0 - v_raw, u_raw    # (u_p, v_p)


# ---------------------------------------------------------------------------
# 目标点提取 + 旋转解算（预览与离线共用）
# ---------------------------------------------------------------------------

def _unit(v):
    v = np.asarray(v, float)
    n = np.linalg.norm(v)
    return v / n if n > 1e-6 else None


def _perp(v, axis):
    """v 垂直于 axis 的分量（归一化）。"""
    v = np.asarray(v, float)
    n = _unit(axis)
    if n is None or not np.all(np.isfinite(v)):
        return None
    p = v - np.dot(v, n) * n
    return _unit(p)


def build_targets(wp: np.ndarray, vis: np.ndarray):
    """33 个世界关键点 -> cskel27 各关节的驱动目标位置（含可见度权重）。

    返回 targets: dict[name, vec3]（不可用为 NaN）与 tvis: dict[name, w]。
    """
    def lm(i):
        if vis[i] >= VIS_MIN and np.all(np.isfinite(wp[i])):
            return wp[i], float(vis[i])
        return None, 0.0

    def mid(i, j):
        a, va = lm(i)
        b, vb = lm(j)
        if a is None or b is None:
            return np.full(3, np.nan), 0.0
        return (a + b) * 0.5, min(va, vb)

    targets, tvis = {}, {}

    def put(name, pos, w):
        targets[name] = np.asarray(pos, float)
        tvis[name] = w

    pelvis, v_pelvis = mid(MP["l_hip"], MP["r_hip"])
    chest, v_chest = mid(MP["l_sho"], MP["r_sho"])
    ears, v_ears = mid(MP["l_ear"], MP["r_ear"])
    nose, v_nose = lm(MP["nose"])
    head_ref, head_w = (ears, v_ears) if v_ears > 0 else (nose, v_nose)
    put("Hips", pelvis, v_pelvis)

    # 躯干架：用 骨盆+双髋+肩线中点+头 的测量点对 rest 骨架做加权 Kabsch，
    # 脊柱内点 = rest 坐标经该架变换 —— 保住 cskel27 脊柱的后凸曲率
    # （rest 脊柱骨方向与竖直差 ~30°，直线插值会让 Wahba 的方向约束自相矛盾）。
    # 注意肩线中点必须配 rest 的肩线中点（肩球高度），不能配 Spine3（胸腔内，
    # 两者差 17cm，会把躯干架扭歪）。
    r_sho_m, v_r_sho_m = lm(MP["r_sho"])
    l_sho_m, v_l_sho_m = lm(MP["l_sho"])
    torso_rest_idx = [BONE_INDEX[n] for n in ("Hips", "RightUpLeg", "LeftUpLeg",
                                              "Head")]
    torso_meas = [pelvis, wp[MP["r_hip"]], wp[MP["l_hip"]], head_ref]
    torso_w = np.array([3.0, 2.0, 2.0, 1.0])
    if r_sho_m is not None and l_sho_m is not None:
        torso_rest_idx.insert(3, BONE_INDEX["RightArm"])   # rest 肩线中点 = 双肩球中点
        torso_meas.insert(3, (r_sho_m + l_sho_m) * 0.5)
        torso_w = np.insert(torso_w, 3, 3.0)
    ok_torso = [np.all(np.isfinite(p)) for p in torso_meas]
    if sum(ok_torso) >= 3:
        idx_t = [i for i, ok in enumerate(ok_torso) if ok]
        s_t, R_t, t_t = umeyama(
            REST[torso_rest_idx][idx_t], np.stack(torso_meas)[idx_t],
            torso_w[idx_t])
        s_t = float(np.clip(s_t, 0.7, 1.4))
        for name in ("Spine", "Spine1", "Spine2", "Spine3", "Neck"):
            j = BONE_INDEX[name]
            put(name, apply_similarity(REST[j:j + 1], s_t, R_t, t_t)[0],
                min(v_pelvis, v_chest))
    else:
        for name in ("Spine", "Spine1", "Spine2", "Spine3", "Neck"):
            put(name, np.full(3, np.nan), 0.0)
    put("Head", head_ref, head_w)

    # 肩：测量点是孟肱关节（≈cskel27 的 Arm）。锁骨端取 胸架点->测量肩 的中点，
    # 保持 Spine3->Shoulder->Arm 方向连贯且不受身材比例影响
    for side, idx in (("Right", MP["r_sho"]), ("Left", MP["l_sho"])):
        p, w = lm(idx)
        origin = targets["Spine3"]
        if not np.all(np.isfinite(origin)):
            origin = chest
        if p is not None and np.all(np.isfinite(origin)):
            put(f"{side}Shoulder", (origin + p) * 0.5, w)
            put(f"{side}Arm", p, w)
        else:
            put(f"{side}Shoulder", np.full(3, np.nan), 0.0)
            put(f"{side}Arm", np.full(3, np.nan), 0.0)

    for side, e_i, w_i in (("Right", MP["r_elb"], MP["r_wri"]),
                           ("Left", MP["l_elb"], MP["l_wri"])):
        pe, ve = lm(e_i)
        pw, vw = lm(w_i)
        put(f"{side}ForeArm", pe, ve)
        put(f"{side}Hand", pw, vw)
        put(f"{side}HandEnd", pw, vw)   # 方向约束里当作"手指方向"锚

    for side, h_i in (("Right", MP["r_hip"]), ("Left", MP["l_hip"])):
        p, w = lm(h_i)
        put(f"{side}UpLeg", p, w)
    for side, k_i, a_i in (("Right", MP["r_knee"], MP["r_ank"]),
                           ("Left", MP["l_knee"], MP["l_ank"])):
        pk, vk = lm(k_i)
        pa, va = lm(a_i)
        put(f"{side}Leg", pk, vk)
        put(f"{side}Foot", pa, va)

    # 供约束用的末端方向锚点（不进 FK 位置表，只取方向）
    for key, idx in (("_r_toe", MP["r_toe"]), ("_l_toe", MP["l_toe"]),
                     ("_r_thumb", MP["r_thumb"]), ("_l_thumb", MP["l_thumb"]),
                     ("_r_ear", MP["r_ear"]), ("_l_ear", MP["l_ear"])):
        p, w = lm(idx)
        put(key, p if p is not None else np.full(3, np.nan), w)
    for side, a_i, p_i in (("r", MP["r_index"], MP["r_pinky"]),
                           ("l", MP["l_index"], MP["l_pinky"])):
        p, w = mid(a_i, p_i)
        put(f"_{side}_handmid", p, w)
    return targets, tvis


def _dir(a, b):
    if a is None or b is None:
        return None
    d = np.asarray(b, float) - np.asarray(a, float)
    if not np.all(np.isfinite(d)):
        return None
    return _unit(d)


def solve_global_rotations(targets: dict, tvis: dict) -> np.ndarray:
    """驱动目标 -> cskel27 每骨全局旋转（T-pose = 单位阵约定）。

    每骨用其子骨方向做加权 Wahba；单子骨的链（脊柱/颈）补一条肩线侧向约束，
    四肢补"弯矩面/拇指"参考约束定扭转；叶子骨沿用父骨旋转。
    """
    T = targets

    def sho_line(primary):
        """肩线方向去掉沿 primary 的分量（脊柱/颈的扭转参考）。"""
        ls, rs = T.get("LeftShoulder"), T.get("RightShoulder")
        if ls is None or rs is None:
            return None
        if not (np.all(np.isfinite(ls)) and np.all(np.isfinite(rs))):
            return None
        return _perp(ls - rs, primary)

    glob = np.tile(np.eye(3), (27, 1, 1))

    def pair(parent, child):
        a = REST_BONE[BONE_INDEX[child]]
        b = _dir(T.get(parent), T.get(child))
        return (a, b, tvis.get(child, 0.0))

    # Hips：脊柱主方向 + 髋线侧向。不能用大腿方向约束——rest 的 UpLeg 偏移
    # 带 -0.0277 下沉，而 MediaPipe 双髋等高，方向差 16° 会把 Hips 拉偏
    hip_pairs = [pair("Hips", "Spine")]
    spine_dir = _dir(T.get("Hips"), T.get("Spine"))
    lh, rh = T.get("LeftUpLeg"), T.get("RightUpLeg")
    if spine_dir is not None and lh is not None and rh is not None \
            and np.all(np.isfinite(lh)) and np.all(np.isfinite(rh)):
        lat = _perp(lh - rh, spine_dir)
        if lat is not None:
            hip_pairs.append(((1.0, 0, 0), lat, tvis.get("LeftUpLeg", 0.5)))
    glob[0] = wahba(hip_pairs)

    # 脊柱链：主方向 + 肩线侧向
    for j, child in (("Spine", "Spine1"), ("Spine1", "Spine2"), ("Spine2", "Spine3")):
        primary = _dir(T.get(j), T.get(child))
        pairs = [pair(j, child)]
        if primary is not None:
            lat = sho_line(primary)
            if lat is not None:
                pairs.append(((1.0, 0, 0), lat, 0.5 * tvis.get(child, 0.5)))
        glob[BONE_INDEX[j]] = wahba(pairs, glob[PARENT_IDX[BONE_INDEX[j]]])

    # 胸：颈 + 两锁骨。肩点权重压到 0.5——MediaPipe 肩点随手臂抬升移动
    # （举平板/举手时肩点被带得远离 rest 方向），权重高会把胸解算带翻、
    # 骨架超出身体
    glob[BONE_INDEX["Spine3"]] = wahba(
        [pair("Spine3", "Neck"),
         (REST_BONE[BONE_INDEX["RightShoulder"]],
          _dir(T.get("Spine3"), T.get("RightShoulder")),
          0.5 * tvis.get("RightShoulder", 0.0)),
         (REST_BONE[BONE_INDEX["LeftShoulder"]],
          _dir(T.get("Spine3"), T.get("LeftShoulder")),
          0.5 * tvis.get("LeftShoulder", 0.0))],
        glob[BONE_INDEX["Spine2"]])

    # 颈：头方向 + 肩线侧向
    primary = _dir(T.get("Neck"), T.get("Head"))
    neck_pairs = [pair("Neck", "Head")]
    if primary is not None:
        lat = sho_line(primary)
        if lat is not None:
            neck_pairs.append(((1.0, 0, 0), lat, 0.5 * tvis.get("Head", 0.5)))
    glob[BONE_INDEX["Neck"]] = wahba(neck_pairs, glob[BONE_INDEX["Spine3"]])

    # 头：耳线定侧向、鼻尖定前向。双耳可见度都要够——转头超过 ~90° 时远侧
    # 耳朵被头挡住，MediaPipe 会把它估到错误一侧，耳线一翻转头就 180° "镜像"；
    # 不够就退化为跟随颈部
    head_pairs = []
    le, re, nose = T.get("_l_ear"), T.get("_r_ear"), T.get("Head")
    ok_ears = (le is not None and re is not None
               and tvis.get("_l_ear", 0.0) >= 0.55
               and tvis.get("_r_ear", 0.0) >= 0.55
               and np.all(np.isfinite(le)) and np.all(np.isfinite(re)))
    if ok_ears:
        head_pairs.append(((1.0, 0, 0), _unit(le - re), tvis.get("_l_ear", 0.0)))
        if nose is not None and np.all(np.isfinite(nose)):
            fwd = _perp(nose - (le + re) * 0.5, le - re)
            if fwd is not None:
                head_pairs.append(((0.0, 0, 1.0), fwd, tvis.get("Head", 0.0)))
    glob[BONE_INDEX["Head"]] = wahba(head_pairs, glob[BONE_INDEX["Neck"]])
    # 头相对颈的总角限位：超出颈椎范围的部分向"与颈同向"收缩（翻车兜底）
    i_neck, i_head = BONE_INDEX["Neck"], BONE_INDEX["Head"]
    rel_q = mat_to_quat(glob[i_neck].T @ glob[i_head])
    ang = 2.0 * float(np.arccos(np.clip(abs(rel_q[3]), -1.0, 1.0)))
    if ang > _HEAD_REL_NECK_LIMIT:
        q_clamped = quat_slerp(np.array([0.0, 0, 0, 1.0]), rel_q,
                               _HEAD_REL_NECK_LIMIT / ang)
        glob[i_head] = glob[i_neck] @ quat_to_mat(q_clamped)

    # 锁骨：摆向测量肩点，但与 Spine3 系 rest 方向各占一半（MediaPipe 肩点
    # 随手臂抬升移动，不阻尼会让锁骨跟着手臂大幅甩动）
    for side in ("Right", "Left"):
        i_s = BONE_INDEX[f"{side}Shoulder"]
        a_rest = REST_BONE[BONE_INDEX[f"{side}Arm"]]
        meas_dir = _dir(T.get(f"{side}Shoulder"), T.get(f"{side}Arm"))
        hold_dir = (glob[BONE_INDEX["Spine3"]] @ a_rest)
        n = np.linalg.norm(hold_dir)
        pairs = []
        if meas_dir is not None and n > 1e-6:
            hold_dir = hold_dir / n
            blend = meas_dir + hold_dir
            nb = np.linalg.norm(blend)
            if nb > 1e-6:
                pairs.append((a_rest, blend / nb, tvis.get(f"{side}Arm", 0.5)))
        glob[i_s] = wahba(pairs, glob[BONE_INDEX["Spine3"]])

    # 四肢：主方向 + 弯矩面参考定扭转
    for side in ("Right", "Left"):
        low = side.lower()
        i_arm = BONE_INDEX[f"{side}Arm"]
        i_fore = BONE_INDEX[f"{side}ForeArm"]
        i_hand = BONE_INDEX[f"{side}Hand"]

        upper_dir = _dir(T.get(f"{side}Arm"), T.get(f"{side}ForeArm"))
        fore_dir = _dir(T.get(f"{side}ForeArm"), T.get(f"{side}HandEnd"))

        # 上臂：肘方向 + 肘弯方向（肘窝 rest 朝前）
        pairs = [pair(f"{side}Arm", f"{side}ForeArm")]
        if upper_dir is not None and fore_dir is not None:
            bend = _perp(fore_dir, upper_dir)
            if bend is not None:
                rest_ref = (0.0, 0, 1.0)   # 手臂自然下垂时肘窝朝 +z
                pairs.append((rest_ref, bend, 0.6 * tvis.get(f"{side}Hand", 0.5)))
        glob[i_arm] = wahba(pairs, glob[PARENT_IDX[i_arm]])

        # 前臂：腕方向（swing）。拇指方向随手腕转动，不能当前臂扭转参考；
        # 前臂扭转取最短弧，手的朝向由下面手的约束决定
        glob[i_fore] = wahba([pair(f"{side}ForeArm", f"{side}Hand")], glob[i_arm])

        # 手：指方向（HandEnd rest 偏移）+ 拇指方向（都相对腕点，不受前臂影响）
        wrist, thumb = T.get(f"{side}Hand"), T.get(f"_{low}_thumb")
        handmid = T.get(f"_{low}_handmid")
        pairs3 = []
        if handmid is not None and wrist is not None and np.all(np.isfinite(handmid)):
            pairs3.append((REST_BONE[i_hand + 1], _dir(wrist, handmid),
                           tvis.get(f"_{low}_handmid", 0.0)))
        if thumb is not None and wrist is not None and np.all(np.isfinite(thumb)):
            pairs3.append((REST_BONE[i_hand + 2], _dir(wrist, thumb),
                           tvis.get(f"_{low}_thumb", 0.0)))
        glob[i_hand] = wahba(pairs3, glob[i_fore])

        # 腿：大腿（膝方向 + 膝弯方向，腘窝 rest 朝后）、小腿（踝方向 + 脚尖参考）、脚
        i_ul = BONE_INDEX[f"{side}UpLeg"]
        i_leg = BONE_INDEX[f"{side}Leg"]
        i_foot = BONE_INDEX[f"{side}Foot"]
        i_toe = BONE_INDEX[f"{side}ToeBase"]
        thigh_dir = _dir(T.get(f"{side}UpLeg"), T.get(f"{side}Leg"))
        shin_dir = _dir(T.get(f"{side}Leg"), T.get(f"{side}Foot"))
        pairs = [pair(f"{side}UpLeg", f"{side}Leg")]
        if thigh_dir is not None and shin_dir is not None:
            bend = _perp(shin_dir, thigh_dir)
            if bend is not None:
                pairs.append(((0.0, 0, -1.0), bend, 0.6 * tvis.get(f"{side}Foot", 0.5)))
        glob[i_ul] = wahba(pairs, glob[0])

        # 小腿：踝方向（swing）。脚尖方向随踝俯仰转，不能当小腿扭转参考
        glob[i_leg] = wahba([pair(f"{side}Leg", f"{side}Foot")], glob[i_ul])

        # 脚：踝->脚尖方向（rest 为踝->趾根）
        ankle, toe = T.get(f"{side}Foot"), T.get(f"_{low}_toe")
        pairs3 = [(REST_BONE[i_toe], _dir(ankle, toe),
                   tvis.get(f"_{low}_toe", 0.0))]
        glob[i_foot] = wahba(pairs3, glob[i_leg])
        glob[i_toe] = glob[i_foot]

    # 手末端/拇指1 叶子骨沿用父骨
    for j in ("RightHandEnd", "RightHandThumb1", "LeftHandEnd", "LeftHandThumb1"):
        glob[BONE_INDEX[j]] = glob[PARENT_IDX[BONE_INDEX[j]]]
    return glob


def solve_frame(wp: np.ndarray, vis: np.ndarray):
    """单帧完整解算：目标点 -> 全局旋转 + 根位置 + FK。

    返回 (glob[27,3,3], posed[27,3] 或 None, root[3] 或 None)。
    根位置（骨盆）无效时 posed 为 None（调用方沿用上一帧）。
    """
    targets, tvis = build_targets(wp, vis)
    glob = solve_global_rotations(targets, tvis)
    root = targets["Hips"]
    if not np.all(np.isfinite(root)):
        return glob, None, None
    posed = fk_from_global(root, glob)
    return glob, posed, root


# ---------------------------------------------------------------------------
# 标定：MediaPipe 世界系 -> ARKit 世界系（镜像 + Umeyama）
# ---------------------------------------------------------------------------

# MediaPipe 世界系的手性（人的左在 +x 还是 -x）是模型自身的固定性质，与场景无关：
# 首次自动判定后写入 mocap_calibration.json，之后每次启动直接沿用，不再逐帧重判，
# 从根上避免运行中"镜像翻转又恢复"的抖动。按 C 可强制重判（锁定后覆盖文件）。
CALIB_JSON = Path(__file__).resolve().parent / "mocap_calibration.json"


class Aligner:
    """MediaPipe 世界系 -> ARKit 世界系：Umeyama 相似变换。

    稳定性措施：
    - 每帧跑 正/镜像 两个候选拟合，输出严格使用"本帧所选手性"配套的 (s,R,t)，
      检测窗口期内也不会出现变换与手性不配套的镜像垃圾；
    - 手性按 RMS 差 + 连续帧数锁定，锁定后持久化、不再自动翻转；
    - 锚点外点剔除（单点坏深度不会拖歪整体），缩放钳制、单帧跳变保护；
    - (s,R,t) 做轻量 EMA，抑制锚点集合进出引起的跳变；
    - 锚点不足时退化为仅平移拟合（快速运动/局部遮挡时位置不失联）。
    """

    LOCK_MARGIN = 0.05     # 判定手性所需的最小 RMS 差（米）
    LOCK_FRAMES = 12
    EMA = 0.35             # 变换时域平滑的新值权重
    MIN_SPREAD = 0.35      # 锚点包围盒最小尺寸（米），太小不可信
    MIN_FIT_ANCHORS = 5    # 全量拟合所需锚点数
    S_RANGE = (0.55, 1.7)  # 合理缩放范围，超出视为退化
    JUMP_GUARD = 1.0       # 全量拟合单帧平移跳变上限（米）
    T_JUMP_GUARD = 0.5     # 仅平移拟合单帧跳变上限（米）

    def __init__(self, persist: bool = True):
        self.mirror = None          # None=未锁定，False/True=已锁定
        self.confident_frames = 0
        self.last_choice = None
        self.rms = float("nan")
        self.n_anchors = 0
        self.n_used = 0
        self.mode = "hold"          # fit / t-only / hold（HUD 用）
        self.s, self.R, self.t = 1.0, np.eye(3), np.zeros(3)
        self._last_chosen = None   # 本帧实际使用的手性（to_world 与之配套）；None=尚无
        self._has_fit = False
        self._bad_rms_warned = False
        self._calib_path = CALIB_JSON if persist else None
        if self._calib_path is not None and self._calib_path.exists():
            try:
                data = json.loads(self._calib_path.read_text(encoding="utf-8"))
                self.mirror = bool(data["mirror"])
                self._last_chosen = self.mirror
                print(f"[align] 已加载手性标定 mirror={self.mirror}"
                      f"（若骨架持续异常请按 C 重新判定）")
            except (ValueError, KeyError, OSError) as e:
                print(f"[align] 标定文件读取失败（忽略）: {e}")

    def _fit_one(self, wl: np.ndarray, an: np.ndarray, w: np.ndarray):
        """抗污染 Umeyama。

        手持物体/局部坏深度会让个别锚点偏离 20cm+，普通最小二乘会被拖歪
        （坏点占 ~15% 时残差中位数被抬高，逐轮剔除收敛不了）。改为截断式：
        先用残差最小的 60% 锚点拟合出可信骨架，再把残差合格
        （<= max(3*中位数, 6cm)）的锚点纳入做最终拟合。返回 (s, R, t, rms, n_used)。
        """
        n = len(an)
        s, R, t = umeyama(wl, an, w)
        resid = np.linalg.norm(an - apply_similarity(wl, s, R, t), axis=1)
        core = np.argsort(resid)[:max(4, int(n * 0.6))]
        s, R, t = umeyama(wl[core], an[core], w[core])
        resid = np.linalg.norm(an - apply_similarity(wl, s, R, t), axis=1)
        keep = resid <= max(3.0 * float(np.median(resid)), 0.06)
        if int(keep.sum()) >= max(4, int(n * 0.5)) and not keep.all():
            s, R, t = umeyama(wl[keep], an[keep], w[keep])
            resid = np.linalg.norm(an - apply_similarity(wl, s, R, t), axis=1)
        good = resid[keep]
        rms = float(np.sqrt(np.mean(good ** 2))) if good.size else float("nan")
        return s, R, t, rms, int(keep.sum())

    def _ema_update(self, s: float, R: np.ndarray, t: np.ndarray) -> None:
        if not self._has_fit:
            self.s, self.R, self.t = s, R, t
            self._has_fit = True
            return
        a = self.EMA
        self.t = (1.0 - a) * self.t + a * t
        self.s = (1.0 - a) * self.s + a * float(s)
        qa = mat_to_quat(self.R)
        qb = mat_to_quat(R)
        self.R = quat_to_mat(quat_slerp(qa, qb, a))

    def _persist(self) -> None:
        if self._calib_path is None:
            return
        try:
            self._calib_path.write_text(json.dumps(
                {"mirror": self.mirror, "rms": round(self.rms, 4),
                 "saved_at": time.strftime("%Y-%m-%d %H:%M:%S")},
                ensure_ascii=False, indent=2), encoding="utf-8")
            print(f"[align] 手性已保存到 {self._calib_path.name}")
        except OSError as e:
            print(f"[align] 标定文件写入失败: {e}")

    def update(self, world_lm: np.ndarray, vis: np.ndarray, depth_pts: dict) -> None:
        """depth_pts: {landmark_idx: vec3} 本帧深度反投影有效的世界点。"""
        self.n_anchors = len(depth_pts)
        self.mode = "hold"
        idx = [i for i in CALIB_LANDMARKS
               if i in depth_pts and vis[i] >= 0.45
               and np.all(np.isfinite(world_lm[i]))]
        if not idx:
            return
        an_all = np.stack([depth_pts[i] for i in idx])
        mirror_sign = np.array([-1.0, 1.0, 1.0])

        if len(idx) >= self.MIN_FIT_ANCHORS:
            spread = float(np.ptp(an_all, axis=0).max())
            if spread >= self.MIN_SPREAD:
                wl = world_lm[idx]
                w = vis[idx]
                fit0 = self._fit_one(wl, an_all, w)
                fit1 = self._fit_one(wl * mirror_sign, an_all, w)
                mirror_now = fit1[3] < fit0[3]
                if self.mirror is None:
                    margin = abs(fit0[3] - fit1[3])
                    if self.last_choice is not None \
                            and mirror_now == self.last_choice \
                            and margin > self.LOCK_MARGIN:
                        self.confident_frames += 1
                    else:
                        self.confident_frames = 0
                    self.last_choice = mirror_now
                    if self.confident_frames >= self.LOCK_FRAMES:
                        self.mirror = mirror_now
                        self._persist()
                        print(f"[align] 手性锁定 mirror={self.mirror} "
                              f"(rms={min(fit0[3], fit1[3]):.3f}m)")
                # 手性选择：已锁定用锁定值；检测期证据不足（两候选 RMS 差
                # ≤3cm，多见于对称姿势）时沿用上一帧，避免逐帧翻转出现"镜像"
                if self.mirror is not None:
                    chosen = bool(self.mirror)
                elif self._last_chosen is not None and mirror_now != self._last_chosen \
                        and abs(fit0[3] - fit1[3]) <= 0.03:
                    chosen = self._last_chosen
                else:
                    chosen = mirror_now
                fit = fit1 if chosen else fit0
                s, R, t, rms = fit[0], fit[1], fit[2], fit[3]
                self.n_used = fit[4]
                if self.S_RANGE[0] <= s <= self.S_RANGE[1] \
                        and (not self._has_fit
                             or np.linalg.norm(t - self.t) <= self.JUMP_GUARD):
                    self._last_chosen = chosen
                    self._ema_update(s, R, t)
                    self.rms = rms
                    self.mode = "fit"
                if self.mirror is not None and np.isfinite(self.rms) \
                        and self.rms > 0.12 and not self._bad_rms_warned:
                    self._bad_rms_warned = True
                    print("[align] 锁定手性的拟合偏差偏大（>12cm），若骨架持续"
                          "异常请按 C 重新判定手性")
                return

        # 锚点不足：保持 s/R，只把锚点拉回去（平移拟合）——快速运动或局部
        # 遮挡时位置不失联，也不会被单点坏深度拖歪旋转
        chosen = self._last_chosen
        wl = world_lm[idx] * (mirror_sign if chosen else 1.0)
        t_new = np.mean(an_all - (self.s * self.R @ wl.T).T, axis=0)
        if not self._has_fit or np.linalg.norm(t_new - self.t) <= self.T_JUMP_GUARD:
            self.t = t_new if not self._has_fit else \
                (1.0 - self.EMA) * self.t + self.EMA * t_new
            self._has_fit = True
            resid = an_all - (self.s * self.R @ wl.T).T - self.t
            self.rms = float(np.sqrt(np.mean(np.sum(resid ** 2, axis=1))))
            self.mode = "t-only"
            self.n_used = len(idx)

    def to_world(self, world_lm: np.ndarray) -> np.ndarray:
        wl = np.asarray(world_lm, float).copy()
        if self._last_chosen:
            wl[:, 0] *= -1.0
        return apply_similarity(wl, self.s, self.R, self.t)

    def recalibrate(self) -> None:
        self.mirror = None
        self.confident_frames = 0
        self.last_choice = None
        self._bad_rms_warned = False
        print("[align] 手动重新判定手性（锁定后将覆盖标定文件）")


# ---------------------------------------------------------------------------
# 体型标定：A-pose 采集骨长，运行时"方向用 MediaPipe、长度用标定值"重建骨架。
# 深度只负责全局定位/朝向（对齐器锚点）与前后关系，不再逐点修正位置。
# ---------------------------------------------------------------------------

BODY_FILE = Path(__file__).resolve().parent / "mocap_body.json"
CALIB_DELAY_SEC = 8.0    # 按 S 后走到镜头前摆好 A-pose 的准备时间
CALIB_CAPTURE_SEC = 2.0  # 到位后的采集时长（平均多帧抗抖动）
CALIB_MIN_FRAMES = 20    # 采集期有效帧下限（不足判失败）


def compute_body_lengths(frames) -> dict:
    """A-pose 采集帧（raw MP world [33,3] 列表）-> 每段骨长（米）。"""
    m = np.mean(np.stack(frames), axis=0)
    pelvis = (m[23] + m[24]) * 0.5
    sho_mid = (m[11] + m[12]) * 0.5
    ear_mid = (m[7] + m[8]) * 0.5
    return {
        "torso": float(np.linalg.norm(sho_mid - pelvis)),
        "neck_head": float(np.linalg.norm(ear_mid - sho_mid)),
        "shoulder_half": float(np.linalg.norm(m[11] - sho_mid)),
        "upper_arm": float(np.mean([np.linalg.norm(m[13] - m[11]),
                                    np.linalg.norm(m[14] - m[12])])),
        "forearm": float(np.mean([np.linalg.norm(m[15] - m[13]),
                                  np.linalg.norm(m[16] - m[14])])),
        "thigh": float(np.mean([np.linalg.norm(m[25] - m[23]),
                                np.linalg.norm(m[26] - m[24])])),
        "shin": float(np.mean([np.linalg.norm(m[27] - m[25]),
                               np.linalg.norm(m[28] - m[26])])),
        "foot": float(np.mean([np.linalg.norm(m[31] - m[27]),
                               np.linalg.norm(m[32] - m[28])])),
    }


def save_body_lengths(L: dict) -> None:
    BODY_FILE.write_text(json.dumps(
        {"lengths": L, "saved_at": time.strftime("%Y-%m-%d %H:%M:%S")},
        ensure_ascii=False, indent=2), encoding="utf-8")


def load_body_lengths():
    if not BODY_FILE.exists():
        return None
    try:
        return json.loads(BODY_FILE.read_text(encoding="utf-8"))["lengths"]
    except (ValueError, KeyError, OSError) as e:
        print(f"[body] 体型文件读取失败（忽略）: {e}")
        return None


def rescale_to_body(wl: np.ndarray, L: dict) -> np.ndarray:
    """按标定骨长重建 MP 世界骨架：方向用 MediaPipe 的，长度用标定值。

    原数组不改；某段关键点缺失/退化时该段保持 MP 原样。"""
    out = wl.copy()

    def seg(parent: np.ndarray, child: int, length: float) -> None:
        d = wl[child] - parent
        u = _unit(d)
        if u is not None:
            out[child] = parent + u * length

    pelvis = (wl[23] + wl[24]) * 0.5
    sho_mid = (wl[11] + wl[12]) * 0.5
    d = _unit(sho_mid - pelvis)
    if d is not None:
        sho_mid = pelvis + d * L["torso"]           # 躯干
    for i in (11, 12):                              # 双肩（半肩宽）
        u = _unit(wl[i] - (wl[11] + wl[12]) * 0.5)
        if u is not None:
            out[i] = sho_mid + u * L["shoulder_half"]
    for sho, elb, wri in ((11, 13, 15), (12, 14, 16)):   # 大小臂
        if np.all(np.isfinite(out[sho])):
            seg(out[sho], elb, L["upper_arm"])
        if np.all(np.isfinite(out[elb])):
            seg(out[elb], wri, L["forearm"])
    ear_mid = (wl[7] + wl[8]) * 0.5                 # 头：耳中点沿颈方向重建
    d = _unit(ear_mid - (wl[11] + wl[12]) * 0.5)
    if d is not None:
        off = sho_mid + d * L["neck_head"] - ear_mid
        for i in (7, 8, 0):                          # 耳/鼻保持相对偏移
            if np.all(np.isfinite(wl[i])):
                out[i] = wl[i] + off
    for hip, knee, ank, toe, heel in ((23, 25, 27, 31, 29), (24, 26, 28, 32, 30)):
        seg(wl[hip], knee, L["thigh"])               # 大小腿/脚
        if np.all(np.isfinite(out[knee])):
            seg(out[knee], ank, L["shin"])
        if np.all(np.isfinite(out[ank])):
            seg(out[ank], toe, L["foot"])
            if np.all(np.isfinite(wl[heel])):
                out[heel] = out[ank] + (wl[heel] - wl[ank])
    for wri, extras in ((15, (17, 19, 21)), (16, (18, 20, 22))):   # 手指保持相对腕偏移
        if np.all(np.isfinite(out[wri])):
            for e in extras:
                if np.all(np.isfinite(wl[e])):
                    out[e] = out[wri] + (wl[e] - wl[wri])
    return out


# ---------------------------------------------------------------------------
# 录制缓存 + 离线后处理 + npz 写盘
# ---------------------------------------------------------------------------

class Recording:
    def __init__(self):
        self.ts = []
        self.wp = []       # 每帧 [33,3] ARKit 世界
        self.vis = []      # 每帧 [33]

    def add(self, ts, wp, vis):
        self.ts.append(float(ts))
        self.wp.append(np.asarray(wp, float))
        self.vis.append(np.asarray(vis, float))

    def __len__(self):
        return len(self.ts)


def finalize_and_save(rec: Recording, out_dir: Path):
    """插值 -> 平滑 -> 逐帧解算 -> 跳变修复 -> 写 ardy npz。返回 (path, n, fps)。"""
    ts = np.asarray(rec.ts, dtype=np.float64)
    wp = np.stack(rec.wp)                       # [N,33,3]
    vis = np.stack(rec.vis)                     # [N,33]
    n = len(ts)

    # 时间戳必须单调（手机重连/会话重置会回跳，丢掉回跳后的帧）
    keep = np.ones(n, dtype=bool)
    keep[1:] = np.diff(ts) > 0
    if keep.sum() < 8:
        raise ValueError(f"有效帧太少（{int(keep.sum())}），不保存")
    ts, wp, vis = ts[keep], wp[keep], vis[keep]
    n = len(ts)

    # 关键点级缺口填充：无效帧按时间线性插值（两端外推），填充后给中等权重
    for i in range(33):
        ok = (vis[:, i] >= VIS_MIN) & np.all(np.isfinite(wp[:, i]), axis=1)
        if ok.sum() >= 2:
            for ax in range(3):
                wp[~ok, i, ax] = np.interp(ts[~ok], ts[ok], wp[ok, i, ax])
        elif ok.sum() == 1:
            wp[~ok, i] = wp[ok, i][0]
        else:
            wp[:, i] = 0.0
        vis[ok] = np.maximum(vis[ok], VIS_MIN)
        vis[~ok] = 0.7 if ok.sum() >= 2 else 0.0

    # Savitzky-Golay 式多项平滑（window 9 / poly 2）
    win = min(9, n if n % 2 == 1 else n - 1)
    if win >= 5:
        wp = _savgol(wp, win, 2)

    globs = np.zeros((n, 27, 3, 3), dtype=np.float64)
    roots = np.full((n, 3), np.nan)
    for i in range(n):
        globs[i], _, root = solve_frame(wp[i], vis[i])
        if root is not None:
            roots[i] = root
    # 根位置缺口同样插值（全缺则退化为站立高度）
    ok = np.all(np.isfinite(roots), axis=1)
    if ok.sum() >= 2:
        for ax in range(3):
            roots[~ok, ax] = np.interp(ts[~ok], ts[ok], roots[ok, ax])
    elif ok.sum() == 1:
        roots[~ok] = roots[ok][0]
    else:
        roots[:] = (0.0, 0.954, 0.0)

    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    path = out_dir / time.strftime("mocap_%Y%m%d_%H%M%S.npz")
    posed = np.zeros((n, 27, 3), dtype=np.float64)
    for i in range(n):
        posed[i] = fk_from_global(roots[i], globs[i])

    # 局部旋转（父系），供参考/其他工具链
    local = np.zeros_like(globs)
    local[:, 0] = globs[:, 0]
    for j in range(1, 27):
        p = PARENT_IDX[j]
        local[:, j] = globs[:, p].transpose(0, 2, 1) @ globs[:, j]

    contacts = _foot_contacts(ts, posed)
    fwd = globs[:, 0] @ np.array([0.0, 0.0, 1.0])     # 根前向 -> 偏航 [cos, sin]
    heading = np.stack([fwd[:, 0], fwd[:, 2]], axis=1)
    heading /= np.maximum(np.linalg.norm(heading, axis=1, keepdims=True), 1e-9)

    dt = np.diff(ts)
    dt = dt[(dt > 1e-4) & (dt < 2.0)]
    fps = float(1.0 / np.median(dt)) if dt.size else 20.0

    np.savez(
        path,
        global_rot_mats=globs.astype(np.float32),
        local_rot_mats=local.astype(np.float32),
        posed_joints=posed.astype(np.float32),
        root_positions=roots.astype(np.float32),
        smooth_root_pos=roots.astype(np.float32),
        foot_contacts=contacts,
        global_root_heading=heading.astype(np.float32),
        fps=np.asarray(fps),
        text=np.asarray(f"mocap-recorder {time.strftime('%Y-%m-%d %H:%M:%S')}"),
    )
    return path, n, fps


def _savgol(arr: np.ndarray, win: int, poly: int) -> np.ndarray:
    """沿轴 0 的 Savitzky-Golay 平滑（自实现，避免引入 scipy）。"""
    half = win // 2
    shape = arr.shape
    flat = arr.reshape(shape[0], -1)
    out = flat.copy()
    for i in range(shape[0]):
        lo, hi = max(0, i - half), min(shape[0], i + half + 1)
        tt = np.arange(lo - i, hi - i)
        Vw = np.vander(tt, poly + 1, increasing=True)
        c = np.linalg.lstsq(Vw, flat[lo:hi], rcond=None)[0]   # [poly+1, D]
        out[i] = c[0]
    return out.reshape(shape)


def _foot_contacts(ts: np.ndarray, posed: np.ndarray) -> np.ndarray:
    """[左掌, 左尖, 右掌, 右尖]（TUTORIAL 5.2 顺序）；Godot 播放器目前不读。"""
    out = np.zeros((len(ts), 4), dtype=bool)
    for k, foot in ((0, 25), (2, 21)):    # 25=LeftFoot 21=RightFoot
        y = posed[:, foot, 1]
        vy = np.gradient(y, ts)
        out[:, k] = (y < np.nanmin(y) + 0.06) & (np.abs(vy) < 0.5)
        out[:, k + 1] = out[:, k]         # 脚尖跟随脚掌
    return out


# ---------------------------------------------------------------------------
# npz 结构校验（模拟 Godot 端 ZIPReader + npy v1 解析的前置条件）
# ---------------------------------------------------------------------------

def validate_npz(path) -> list:
    import zipfile
    problems = []
    with zipfile.ZipFile(path) as zf:
        names = {n[:-4] for n in zf.namelist() if n.endswith(".npy")}
        for key in ("global_rot_mats", "root_positions", "posed_joints", "fps"):
            if key not in names:
                problems.append(f"缺少 {key}")
        for name in sorted(names):
            raw = zf.read(name + ".npy")
            if raw[:6] != b"\x93NUMPY":
                problems.append(f"{name}: 非法 magic")
                continue
            major = raw[6]
            hlen = struct.unpack("<H" if major < 3 else "<I",
                                 raw[8:8 + (2 if major < 3 else 4)])[0]
            hstart = 10 if major < 3 else 12
            header = raw[hstart:hstart + hlen].decode("latin1")
            if "'fortran_order': True" in header:
                problems.append(f"{name}: fortran_order 必须为 False")
            descr = header.split("'descr': '")[1].split("'")[0]
            if descr not in ("<f4", "<f8", "|b1", "<i4", "<i8") and not descr.startswith("<U"):
                problems.append(f"{name}: dtype {descr} Godot 端解析不了")
            if name == "global_rot_mats":
                shape_str = header.split("'shape': (")[1].split(")")[0]
                dims = [int(s) for s in shape_str.split(",") if s.strip()]
                if len(dims) != 4 or dims[1] != 27:
                    problems.append(f"global_rot_mats 形状异常: {dims}")
    return problems


# ---------------------------------------------------------------------------
# 实时进程：接收（asyncio 主线程）+ 推理（worker 线程）+ 预览（gui 线程）
# ---------------------------------------------------------------------------

class Shared:
    def __init__(self):
        self.lock = threading.Lock()
        self.latest = None            # (metadata, jpeg_bytes, depth_bytes)
        self.display = None           # 标注后的 BGR 图
        self.recording = False
        self.saving = False
        self.recalib = False
        self.calib_request = False    # GUI/控制台置位 -> worker 跑 A-pose 骨长标定
        self.stop_request = False     # GUI/控制台置位，worker 线程里落盘
        self.quit_after_save = False
        self.rec = Recording()
        self.quit = threading.Event()


def annotate(bgr, pose_lms, wp, vis, posed, geom, depth, status):
    """预览叠加：MediaPipe 2D 点 + 反投影 cskel27 骨架 + 深度小窗 + HUD。"""
    img = bgr.copy()
    h, w = img.shape[:2]
    if pose_lms is not None:
        for i in range(len(pose_lms)):
            p = pose_lms[i]
            if p.visibility < VIS_MIN:
                continue
            cv2.circle(img, (int(p.x * w), int(p.y * h)), 3, (0, 255, 0), -1)
    if wp is not None and geom is not None:
        fx, fy, cx, cy, raw_w, raw_h, cam_T = geom
        cam_T_inv = np.linalg.inv(cam_T)
        if posed is not None:
            pts2 = []
            for j in range(27):
                u, v = project_world_to_portrait(posed[j], cam_T_inv,
                                                 fx, fy, cx, cy, raw_w, raw_h)
                pts2.append((int(u * w) if np.isfinite(u) else -1,
                             int(v * h) if np.isfinite(v) else -1))
            for j in range(1, 27):
                a, b = pts2[PARENT_IDX[j]], pts2[j]
                if a[0] >= 0 and b[0] >= 0:
                    cv2.line(img, a, b, (255, 0, 255), 2)
            for p in pts2:
                if p[0] >= 0:
                    cv2.circle(img, p, 3, (255, 0, 255), -1)
    if depth is not None and depth.size:
        d = depth.copy()
        good = np.isfinite(d)
        if good.any():
            lo, hi = np.nanpercentile(d[good], 2), np.nanpercentile(d[good], 98)
            dn = np.clip((d - lo) / max(hi - lo, 1e-3), 0, 1)
            dm = cv2.applyColorMap((dn * 255).astype(np.uint8), cv2.COLORMAP_TURBO)
            dm[~good] = 0
            dm = cv2.rotate(dm, cv2.ROTATE_90_CLOCKWISE)   # 转正成竖屏，与 JPEG 对齐
            scale = 200 / dm.shape[0]
            dm = cv2.resize(dm, (int(dm.shape[1] * scale), 200))
            img[10:10 + dm.shape[0], 10:10 + dm.shape[1]] = dm
    y = 24
    for line in status:
        cv2.putText(img, line, (14, y), cv2.FONT_HERSHEY_SIMPLEX, 0.55,
                    (0, 0, 255) if line.startswith("REC") else (255, 255, 255),
                    2, cv2.LINE_AA)
        y += 24
    return img


def worker_loop(sh: Shared, out_dir: Path) -> None:
    """推理线程：取最新帧 -> MediaPipe -> 深度 3D -> 标定 -> 解算 -> 预览/录制。"""
    base = mp_python.BaseOptions(model_asset_path=str(MODEL_PATH))
    options = vision.PoseLandmarkerOptions(
        base_options=base,
        running_mode=vision.RunningMode.VIDEO,
        num_poses=1,
        min_pose_detection_confidence=0.5,
        min_pose_presence_confidence=0.5,
        min_tracking_confidence=0.5,
    )
    detector = vision.PoseLandmarker.create_from_options(options)
    print("PoseLandmarker ready")
    aligner = Aligner()
    last_ts_ms = 0
    smooth_wp = None            # 预览用的轻量 EMA
    last_posed = None
    fps_counter, fps_t0 = 0, time.monotonic()
    proc_msg = ""
    rec_start_ts = None
    body_lengths = load_body_lengths()   # 体型标定（S 键 A-pose 采集）
    if body_lengths:
        print("[body] 已加载体型标定：torso=%.3fm upper_arm=%.3fm thigh=%.3fm"
              % (body_lengths["torso"], body_lengths["upper_arm"],
                 body_lengths["thigh"]))
    else:
        print("[body] 未标定体型（预览窗按 S 做 8 秒 A-pose 标定，骨架比例更准）")
    calib_phase = None         # None / "wait"（走到位倒计时）/ "capture"（采集中）
    calib_deadline = 0.0
    calib_frames = []

    while not sh.quit.is_set():
        if sh.recalib:
            sh.recalib = False
            aligner.recalibrate()
        if sh.calib_request:
            sh.calib_request = False
            calib_phase = "wait"
            calib_deadline = time.monotonic() + CALIB_DELAY_SEC
            print(f"[body] {CALIB_DELAY_SEC:.0f} 秒内走到镜头前、摆好 A-pose"
                  f"（正对镜头、全身入画）...")
        with sh.lock:
            packet = sh.latest
            sh.latest = None
        if sh.stop_request:
            sh.stop_request = False
            _do_stop(sh, out_dir)
            if sh.quit_after_save:
                sh.quit.set()
        if packet is None:
            time.sleep(0.004)
            continue
        metadata, jpeg_bytes, depth_bytes = packet
        bgr = cv2.imdecode(np.frombuffer(jpeg_bytes, dtype=np.uint8), cv2.IMREAD_COLOR)
        if bgr is None:
            continue
        try:
            d_info = metadata.get("depth") or {}
            depth = decode_depth(depth_bytes, d_info.get("encoding", ""),
                                 int(d_info.get("width", 0)), int(d_info.get("height", 0)))
            geom = camera_geometry(metadata)
        except (KeyError, ValueError, IndexError) as e:
            proc_msg = f"bad metadata: {e}"
            continue

        rgb = cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB)
        mp_image = mp.Image(image_format=mp.ImageFormat.SRGB, data=rgb)
        now_ms = int(time.perf_counter() * 1000)
        if now_ms <= last_ts_ms:
            now_ms = last_ts_ms + 1
        last_ts_ms = now_ms
        result = detector.detect_for_video(mp_image, now_ms)

        pose_lms = result.pose_landmarks[0] if result.pose_landmarks else None
        world_lms = result.pose_world_landmarks[0] if result.pose_world_landmarks else None

        wp = vis33 = None
        posed = None
        if world_lms is not None:
            wl = np.array([[p.x, p.y, p.z] for p in world_lms], dtype=np.float64)
            vis33 = np.array([getattr(p, "visibility", 1.0) for p in world_lms],
                             dtype=np.float64)
            # 体型标定：wait 倒计时（走到位）-> capture 采 2 秒 -> 求骨长存盘。
            # 采集期间用原始 MP world（不做骨长重建）；只收全部所需关键点
            # 都有效的帧，不足则判失败提示重试。
            if calib_phase == "wait" and time.monotonic() >= calib_deadline:
                calib_phase = "capture"
                calib_deadline = time.monotonic() + CALIB_CAPTURE_SEC
                calib_frames = []
                print("[body] 开始采集 A-pose（保持不动）...")
            if calib_phase == "capture":
                need = [7, 8, 11, 12, 13, 14, 15, 16, 23, 24, 25, 26, 27, 28, 31, 32]
                if all(np.all(np.isfinite(wl[i])) for i in need):
                    calib_frames.append(wl.copy())
                if time.monotonic() >= calib_deadline:
                    if len(calib_frames) >= CALIB_MIN_FRAMES:
                        body_lengths = compute_body_lengths(calib_frames)
                        save_body_lengths(body_lengths)
                        print("[body] 标定完成已保存 %s：torso=%.3fm upper_arm=%.3fm "
                              "forearm=%.3fm thigh=%.3fm shin=%.3fm"
                              % (BODY_FILE.name, body_lengths["torso"],
                                 body_lengths["upper_arm"], body_lengths["forearm"],
                                 body_lengths["thigh"], body_lengths["shin"]))
                    else:
                        print(f"[body] 标定失败：有效帧只有 {len(calib_frames)} 帧"
                              f"（需 ≥{CALIB_MIN_FRAMES}）——确认全身入画后再按 S 重试")
                    calib_phase = None
                    calib_frames = []
            elif body_lengths:
                wl = rescale_to_body(wl, body_lengths)   # 方向 MP、长度标定
            # 深度反投影：竖屏归一化 -> 横向 -> 深度采样 -> ARKit 世界
            depth_pts = {}
            if pose_lms is not None and depth.size:
                fx, fy, cx, cy, raw_w, raw_h, cam_T = geom
                dw, dh = int(d_info.get("width", 0)), int(d_info.get("height", 0))
                if dw and dh:
                    for i in CALIB_LANDMARKS:
                        if vis33[i] < 0.45:
                            continue
                        u_raw, v_raw = portrait_uv_to_raw_uv(pose_lms[i].x, pose_lms[i].y)
                        # 两级采样：9x9 取不到（轮廓边缘/空洞）再试 17x17
                        z = sample_depth(depth, u_raw, v_raw, win=4)
                        if not np.isfinite(z):
                            z = sample_depth(depth, u_raw, v_raw, win=8)
                        if not np.isfinite(z):
                            continue
                        depth_pts[i] = unproject_to_world(
                            u_raw, v_raw, z, fx, fy, cx, cy, dw, dh, raw_w, raw_h, cam_T)
            aligner.update(wl, vis33, depth_pts)
            wp = aligner.to_world(wl)

            # 预览 EMA：只平滑显示；录制存原始值（离线统一做正规平滑）
            smooth_wp = wp.copy() if smooth_wp is None else \
                smooth_wp + 0.4 * (wp - smooth_wp)
            _, posed, _root = solve_frame(smooth_wp, vis33)
            if posed is not None:
                last_posed = posed

        # 录制：存原始 wp/vis（无效帧跳过，离线插值兜底）
        if sh.recording and wp is not None:
            ts = float(metadata.get("timestamp", 0.0))
            if rec_start_ts is None:
                rec_start_ts = ts
            if ts >= rec_start_ts:
                sh.rec.add(ts, wp, vis33 if vis33 is not None else np.ones(33))
            else:
                print("[rec] 检测到时间戳回跳（手机重连？），丢弃该帧")

        fps_counter += 1
        now = time.monotonic()
        if now - fps_t0 >= 2.0:
            proc_msg = f"proc {fps_counter / (now - fps_t0):.1f} fps"
            fps_counter, fps_t0 = 0, now

        status = []
        if sh.saving:
            status.append("SAVING...")
        elif sh.recording:
            status.append(f"REC {len(sh.rec)} frames  [SPACE stop]")
        else:
            status.append("IDLE  [SPACE rec]  [C calib]  [Q quit]")
        status.append(f"anchors={aligner.n_used}/{aligner.n_anchors} {aligner.mode} "
                      f"rms={aligner.rms:.2f}m s={aligner.s:.2f} "
                      f"mirror={aligner._last_chosen}"
                      f"{'L' if aligner.mirror is not None else '?'} {proc_msg}")
        if calib_phase is not None:
            remain = max(0.0, calib_deadline - time.monotonic())
            status.append("BODY CALIB " + ("到位倒计时 %.1fs" % remain
                                           if calib_phase == "wait" else "采集中"))
        else:
            status.append("body:calib" if body_lengths else "body:raw  [S calib]")

        img = annotate(bgr, pose_lms, smooth_wp, vis33,
                       posed if posed is not None else last_posed,
                       geom, depth, status)
        with sh.lock:
            sh.display = img


def _do_stop(sh: Shared, out_dir: Path) -> None:
    """停止录制并在 worker 线程内解算写盘（GUI 不卡）。调用方保证 recording=True。"""
    sh.recording = False
    sh.saving = True
    rec = sh.rec
    print(f"[rec] 停止，{len(rec)} 帧，开始解算写盘...")
    try:
        if len(rec) < 8:
            print("[rec] 帧数太少，放弃保存")
        else:
            path, kept, fps = finalize_and_save(rec, out_dir)
            problems = validate_npz(path)
            print(f"[rec] 已保存 {path}（有效帧 {kept}，{fps:.1f} fps）")
            if problems:
                print("[rec] npz 校验问题：", "; ".join(problems))
            else:
                print("[rec] npz 结构校验通过。Godot 播放：/control 发 "
                      '{"type":"play_npz","path":"<该文件绝对路径>"}')
    except Exception as e:  # noqa: BLE001
        print(f"[rec] 保存失败: {e}")
    finally:
        sh.saving = False
        sh.rec = Recording()


def _request_stop(sh: Shared, quit_after: bool) -> None:
    """GUI/控制台线程置停止标记；落盘在 worker 线程完成（避免 GUI 冻结）。"""
    if sh.recording and not sh.stop_request:
        sh.stop_request = True
        sh.quit_after_save = quit_after
        print("[rec] 停止，解算写盘中...")
    elif quit_after:
        sh.quit.set()


def gui_loop(sh: Shared, out_dir: Path) -> None:
    """预览线程：显示 + 按键（HighGUI 只在本线程触碰）。"""
    window = "mocap-recorder (SPACE=rec S=calib C=mirror Q=quit)"
    cv2.namedWindow(window, cv2.WINDOW_NORMAL)
    while not sh.quit.is_set():
        with sh.lock:
            img = sh.display
        if img is not None:
            cv2.imshow(window, img)
        key = cv2.waitKey(30) & 0xFF
        if key in (ord('q'), ord('Q'), 27):
            _request_stop(sh, True)
            break
        elif key == ord(' '):
            if not sh.recording and not sh.saving and not sh.stop_request:
                sh.rec = Recording()
                sh.recording = True
                print("[rec] 开始录制")
            else:
                _request_stop(sh, False)
        elif key == ord('s'):
            sh.calib_request = True   # A-pose 体型标定（8 秒）
        elif key in (ord('c'), ord('C')):
            sh.recalib = True
    cv2.destroyAllWindows()


def console_loop(sh: Shared, out_dir: Path) -> None:
    """无预览模式的控制台控制：r=开始/停止录制，s=A-pose 体型标定，q=退出。"""
    print("控制台命令：r=开始/停止录制，s=A-pose 体型标定（8 秒），q=退出")
    while not sh.quit.is_set():
        try:
            cmd = input().strip().lower()
        except EOFError:
            break
        if cmd == "q":
            _request_stop(sh, True)
        elif cmd == "s":
            sh.calib_request = True
        elif cmd == "r":
            if not sh.recording and not sh.saving and not sh.stop_request:
                sh.rec = Recording()
                sh.recording = True
                print("[rec] 开始录制")
            else:
                _request_stop(sh, False)


async def receiver_loop(sh: Shared, url: str) -> None:
    """订阅 /sensor（不带 hand-tracker 身份 -> 中继保留深度）。"""
    while not sh.quit.is_set():
        try:
            async with websockets.connect(url, max_size=64 * 1024 * 1024,
                                          compression=None) as ws:
                print(f"connected to {url}（等待手机串流帧...）")
                async for message in ws:
                    if sh.quit.is_set():
                        break
                    if isinstance(message, str):
                        continue   # touch / stream_settings 文本与录制无关
                    try:
                        metadata, image_bytes, depth_bytes = parse_packet(message)
                    except (ValueError, KeyError, json.JSONDecodeError):
                        continue
                    with sh.lock:
                        sh.latest = (metadata, image_bytes, depth_bytes)
        except (ConnectionClosed, OSError) as e:
            print(f"relay connection lost: {e}; retrying in 2s")
            await asyncio.sleep(2.0)


async def amain(sh: Shared, url: str) -> None:
    recv = asyncio.create_task(receiver_loop(sh, url))
    while not sh.quit.is_set():
        await asyncio.sleep(0.2)
    recv.cancel()


def main() -> None:
    parser = argparse.ArgumentParser(description="动捕录制器：手机深度+MediaPipe -> ardy npz")
    parser.add_argument("--url", default=RELAY_URL, help="server.py 的 /sensor 地址")
    parser.add_argument("--out-dir", default=str(OUT_DIR))
    parser.add_argument("--no-preview", action="store_true", help="不开预览窗，用控制台 r/q 控制")
    parser.add_argument("--selftest", action="store_true", help="跑合成数据自检（无需手机）")
    args = parser.parse_args()

    if args.selftest:
        sys.exit(selftest())

    if not MODEL_PATH.exists():
        print(f"缺少模型文件：{MODEL_PATH}")
        print(f"请下载：{MODEL_URL}")
        sys.exit(1)

    sh = Shared()
    out_dir = Path(args.out_dir)
    threading.Thread(target=worker_loop, args=(sh, out_dir), daemon=True).start()
    if args.no_preview:
        threading.Thread(target=console_loop, args=(sh, out_dir), daemon=True).start()
    else:
        threading.Thread(target=gui_loop, args=(sh, out_dir), daemon=True).start()
    try:
        asyncio.run(amain(sh, args.url))
    except KeyboardInterrupt:
        sh.quit.set()
    print("bye")


# ---------------------------------------------------------------------------
# 自检：合成骨架运动 -> 走完整求解链路 -> 对比真值 + npz 结构校验
# ---------------------------------------------------------------------------

def selftest() -> int:
    rng = np.random.default_rng(7)
    failures = []

    def check(name, ok, detail=""):
        print(f"  [{'PASS' if ok else 'FAIL'}] {name} {detail}")
        if not ok:
            failures.append(name)

    print("[1] 基础数学")
    Rt = rodrigues([0, 0, 1], 1.234)
    check("rodrigues 正交", np.allclose(Rt @ Rt.T, np.eye(3), atol=1e-9))
    a = rng.normal(size=3)
    a /= np.linalg.norm(a)
    b = rng.normal(size=3)
    b /= np.linalg.norm(b)
    check("swing 映射", np.allclose(swing(a, b) @ a, b, atol=1e-9))
    R_true = rodrigues([0.3, -0.8, 0.5], 1.1)
    pairs = []
    for _ in range(6):
        v = rng.normal(size=3)
        pairs.append((v, R_true @ v + rng.normal(scale=1e-4, size=3), 1.0))
    R_fit = wahba(pairs)
    err = np.degrees(np.arccos(np.clip((np.trace(R_fit.T @ R_true) - 1) / 2, -1, 1)))
    check("wahba 恢复已知旋转", err < 0.5, f"err={err:.3f}deg")
    s_t, R_t, t_t = 1.17, rodrigues([0.1, 1.0, 0.2], 0.7), np.array([0.3, 1.2, -0.5])
    pts = rng.normal(scale=0.4, size=(12, 3))
    s_f, R_f, t_f = umeyama(pts, apply_similarity(pts, s_t, R_t, t_t))
    check("umeyama 相似恢复",
          np.allclose(apply_similarity(pts, s_f, R_f, t_f),
                      apply_similarity(pts, s_t, R_t, t_t), atol=1e-6),
          f"s={s_f:.4f} (true {s_t})")
    check("mat<->quat 往返",
          np.allclose(quat_to_mat(mat_to_quat(R_true)), R_true, atol=1e-9))

    print("[2] 合成运动 -> 对齐 + 求解链路")
    n_frames = 60
    ts = np.arange(n_frames) / 20.0
    # 真值只含"可观测"自由度：MediaPipe 只测得到骨盆/胸/头/四肢关节，
    # 脊柱逐节内旋本质不可恢复，故躯干做成刚体倾角（经 Hips 旋转）；
    # 另给头部点头（耳鼻可观测）与四肢摆动。旋转轴不与骨向平行。
    true_local = np.tile(np.eye(3), (n_frames, 27, 1, 1))
    for f in range(n_frames):
        lean = (rodrigues([1, 0, 0], 0.18 * np.sin(2 * np.pi * ts[f]))
                @ rodrigues([0, 1, 0], 0.12 * np.cos(2 * np.pi * ts[f])))
        true_local[f, BONE_INDEX["Hips"]] = lean
        true_local[f, BONE_INDEX["Head"]] = rodrigues(
            [1, 0, 0], 0.3 * np.sin(2 * np.pi * ts[f] + 0.7))
    for side in ("Right", "Left"):
        for name, ax, a in (("Arm", [0, 0, 1], 0.9), ("ForeArm", [0, 1, 0], 1.2),
                            ("UpLeg", [1, 0, 0], 0.7), ("Leg", [1, 0, 0], 0.9),
                            ("Foot", [0, 1, 0], 0.4), ("Shoulder", [1, 0, 0], 0.2)):
            j = BONE_INDEX[f"{side}{name}"]
            phase = 0.0 if side == "Right" else 1.0
            sign = 1.0 if (side == "Right" or ax[0] == 1) else -1.0
            for f in range(n_frames):
                true_local[f, j] = rodrigues(
                    ax, sign * a * (0.5 + 0.5 * np.sin(2 * np.pi * ts[f] + phase)))
    true_root = np.stack([0.3 * ts, 0.954 + 0.02 * np.sin(2 * np.pi * 2 * ts),
                          -0.2 * ts], axis=1)
    true_glob = np.tile(np.eye(3), (n_frames, 27, 1, 1))
    true_posed = np.zeros((n_frames, 27, 3))
    for f in range(n_frames):
        for j in range(27):
            p = PARENT_IDX[j]
            true_glob[f, j] = true_glob[f, p] @ true_local[f, j] if p >= 0 else true_local[f, j]
        true_posed[f, 0] = true_root[f]
        for j in range(1, 27):
            p = PARENT_IDX[j]
            true_posed[f, j] = true_posed[f, p] + true_glob[f, p] @ REST_BONE[j]

    # 伪"测量"：真值骨架经全局相似变换 + 四肢沿骨向拉长 + 5mm 噪声，
    # 抽成 33 关键点布局；再往回映射出模拟的 MediaPipe 世界系输入
    sim_s, sim_R, sim_t = 1.05, rodrigues([0, 1, 0], 0.35), np.array([0.5, 0.0, 2.0])
    lm_map = {  # 关键点 -> 骨骼关节
        MP["l_sho"]: "LeftArm", MP["r_sho"]: "RightArm",
        MP["l_elb"]: "LeftForeArm", MP["r_elb"]: "RightForeArm",
        MP["l_wri"]: "LeftHand", MP["r_wri"]: "RightHand",
        MP["l_hip"]: "LeftUpLeg", MP["r_hip"]: "RightUpLeg",
        MP["l_knee"]: "LeftLeg", MP["r_knee"]: "RightLeg",
        MP["l_ank"]: "LeftFoot", MP["r_ank"]: "RightFoot",
        MP["l_toe"]: "LeftToeBase", MP["r_toe"]: "RightToeBase",
        MP["l_heel"]: "LeftFoot", MP["r_heel"]: "RightFoot",
        MP["l_thumb"]: "LeftHandEnd", MP["r_thumb"]: "RightHandEnd",
        MP["l_index"]: "LeftHandEnd", MP["r_index"]: "RightHandEnd",
        MP["l_pinky"]: "LeftHandEnd", MP["r_pinky"]: "RightHandEnd",
    }
    stretch = {"LeftArm": 1.08, "RightArm": 1.08, "LeftForeArm": 1.08,
               "RightForeArm": 1.08, "LeftUpLeg": 1.06, "RightUpLeg": 1.06,
               "LeftLeg": 1.06, "RightLeg": 1.06}
    vis = np.ones((n_frames, 33))
    wl_seq = np.zeros((n_frames, 33, 3))     # 模拟 MediaPipe 世界系（髋部原点）
    wp_seq = np.zeros((n_frames, 33, 3))     # 模拟深度反投影锚点（ARKit 世界）
    for f in range(n_frames):
        joints = true_posed[f].copy()
        for jname, k in stretch.items():
            j = BONE_INDEX[jname]
            p = PARENT_IDX[j]
            joints[j] = joints[p] + (joints[j] - joints[p]) * k
        pelvis = true_posed[f, 0]
        head = joints[BONE_INDEX["Head"]]
        lm_src = {}
        for i, jname in lm_map.items():
            lm_src[i] = joints[BONE_INDEX[jname]]
        for i, off in ((MP["l_ear"], (0.08, 0.02, 0.0)), (MP["r_ear"], (-0.08, 0.02, 0.0)),
                       (MP["nose"], (0.0, 0.02, 0.1))):
            lm_src[i] = head + np.asarray(off)
        for i, p3 in lm_src.items():
            # 深度锚点 = 真值经全局相似变换 + 噪声（扮演 ARKit 世界）
            wp_seq[f, i] = sim_s * (sim_R @ p3) + sim_t + rng.normal(scale=0.005, size=3)
            # MediaPipe 世界系 = 髋部原点的真值骨架（与锚点差一个相似变换）
            wl_seq[f, i] = p3 - pelvis
    # 丢一段中间帧模拟遮挡
    vis[20:26, MP["l_wri"]] = 0.1
    wp_seq[20:26, MP["l_wri"]] = np.nan
    wl_seq[20:26, MP["l_wri"]] = np.nan

    # 走真实链路：aligner 把"MediaPipe 世界系"对齐到"深度锚点（ARKit 世界）"
    al = Aligner(persist=False)
    wl_world = np.zeros_like(wl_seq)
    for f in range(n_frames):
        anchors = {i: wp_seq[f, i] for i in CALIB_LANDMARKS if vis[f, i] >= 0.6
                   and np.all(np.isfinite(wp_seq[f, i]))}
        al.update(wl_seq[f], vis[f], anchors)
        wl_world[f] = al.to_world(wl_seq[f])
    print(f"  aligner: mirror={al.mirror} rms={al.rms:.3f}m s={al.s:.3f}")
    check("手性判定（应 False）", al.mirror is False)

    rec = Recording()
    for f in range(n_frames):
        rec.add(float(ts[f]), wl_world[f], vis[f])
    with tempfile.TemporaryDirectory() as td:
        path, kept, fps = finalize_and_save(rec, Path(td))
        print(f"  输出 {path.name} kept={kept} fps={fps:.1f}")
        with np.load(path) as data:
            globs = data["global_rot_mats"]
            posed = data["posed_joints"].astype(np.float64)
            # 主指标：FK 关节位置误差。Godot 端消费的是 posed_joints（腿部 IK）
            # 和骨骼观感；绕骨轴的不可观扭转不改变关节位置、也不影响观感，
            # 所以位置误差比裸旋转角更能反映"动起来像不像"。
            # 测量系 -> 真值系：p_true ≈ R^T (p_meas - t) / s
            flat = posed.reshape(-1, 3)
            posed_back = (sim_R.T @ (flat - sim_t).T / sim_s).T.reshape(posed.shape)
            perr = np.linalg.norm((posed_back - posed_back.mean(axis=0))
                                  - (true_posed - true_posed.mean(axis=0)), axis=2)
            med = float(np.median(perr))
            p90 = float(np.percentile(perr, 90))
            check("动作位置误差中位数 < 4cm", med < 0.04,
                  f"median={med * 100:.1f}cm p90={p90 * 100:.1f}cm")
            check("动作位置误差 p90 < 9cm", p90 < 0.09)
            bias = np.linalg.norm(posed_back.mean(axis=0) - true_posed.mean(axis=0),
                                  axis=1)
            check("静态骨架偏差中位 < 8cm", float(np.median(bias)) < 0.08,
                  f"median={np.median(bias) * 100:.1f}cm")
            # 旋转角参考检查（阈值宽：铅直腿绕轴自转不可观，但视觉无影响）
            errs = []
            for f in range(n_frames):
                for j in range(1, 27):
                    ref = sim_R @ true_glob[f, j]
                    d = np.trace(globs[f, j].T @ ref)
                    errs.append(np.degrees(np.arccos(np.clip((d - 1) / 2, -1, 1))))
            errs = np.asarray(errs)
            gmed = float(np.median(errs))
            check("旋转误差中位数 < 15deg", gmed < 15.0, f"median={gmed:.2f}deg")

            print("[3] npz 结构（Godot 加载前置条件）")
            problems = validate_npz(path)
            check("validate_npz 无问题", not problems, "; ".join(problems))
            check("global_rot_mats [T,27,3,3] f4",
                  data["global_rot_mats"].shape[1:] == (27, 3, 3)
                  and data["global_rot_mats"].dtype == np.float32)
            check("root_positions [T,3]", data["root_positions"].shape[1] == 3)
            check("posed_joints [T,27,3]", data["posed_joints"].shape[1:] == (27, 3))
            check("fps 标量", data["fps"].shape == ())
            check("数值全部有限",
                  all(np.isfinite(data[k]).all() for k in
                      ("global_rot_mats", "root_positions", "posed_joints")))
            check("全局旋转正交",
                  np.allclose(
                      data["global_rot_mats"] @ data["global_rot_mats"].transpose(0, 1, 3, 2),
                      np.eye(3), atol=1e-4))

    # 污染锚点回归：模拟"手持平板，关节处深度采到物体表面"，验证截断拟合
    # 不再被少量坏锚点拖歪（2026-10 真机实测脊柱倾斜的根因）
    print("[2b] 污染锚点回归")
    al2 = Aligner(persist=False)
    contaminated = {11, 26}   # 左肩 + 右膝，13 个锚点里污染 2 个（~15%）
    for f in range(n_frames):
        anchors = {}
        for i in CALIB_LANDMARKS:
            if vis[f, i] >= 0.6 and np.all(np.isfinite(wp_seq[f, i])):
                p = wp_seq[f, i].copy()
                if i in contaminated:
                    p = p + np.array([0.0, 0.0, -0.25])   # 偏向相机 25cm
                anchors[i] = p
        al2.update(wl_seq[f], vis[f], anchors)
    rot_err = float(np.degrees(np.arccos(
        np.clip((np.trace(al2.R.T @ sim_R) - 1) / 2, -1, 1))))
    check("污染 2/13 锚点旋转仍准 (<3deg)", rot_err < 3.0, f"err={rot_err:.2f}deg")
    check("污染下 rms < 5cm", bool(np.isfinite(al2.rms)) and al2.rms < 0.05,
          f"rms={al2.rms:.3f}m")

    print()
    if failures:
        print(f"SELFTEST FAIL: {failures}")
        return 1
    print("SELFTEST PASS")
    return 0


if __name__ == "__main__":
    main()
