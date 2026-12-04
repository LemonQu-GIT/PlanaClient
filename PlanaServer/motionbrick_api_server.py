r"""MotionBricks 实时动作生成独立服务器（SOMA 直发版）。

（raw 字符串：内文含 Windows 路径反斜杠）
与 ardy_api_server.py 同形态：独立进程 + HTTP API + /control 总线客户端。
管线：行为→目标姿势→接龙生成（P1）→ SOMA77 直发出帧（soma_frames.py：
23 驱动骨"T-pose→当前"世界增量，set_soma_frames 协议）→ 批量广播给 Godot
（fps=30）。会话帧序列仍落盘 state/motionbrick_capture.npz 供调试。

数据流（Runtime API 的 GeneratedMotionPlayer 接龙范式，docs/examples/locomotion_loop.py）：
  POST /behavior {"name":"idle"|"jog", ...}（行为即意图；目标姿势由本服务摆放）
    → 行为状态机把行为翻成目标姿势：
        idle：idle 片段窗口（时钟推进取片段不同段）摆到当前位置/朝向 → 原地待机
        jog ：标准 jog 窗口摆到前方 speed*LEAD 秒行程处并缩放到目标速度 → 走跑
    → player.generate（context=实际播放过的最后 4 帧 → 接龙天然无跳变）
    → 30Hz sample + record_pose → 连续性审计（新块首帧 root 与已播 root 的距离）

用法（必须用 motionbricks 自带环境里的解释器，见 motionbrick_plan.md 第三节）：
    <motionbricks>/.venv/Scripts/python.exe motionbrick_api_server.py
HTTP API（默认 127.0.0.1:8770；8766=ardy、8767=hand_tracker、8768=asr、8769=yolo）：
    GET  /status   -> {"ready","enabled","behavior","generations","capture_frames",
                       "tick_fps","outbox",...}（tick_fps 应≈send_fps，低于 26 会记 WARNING）
    POST /start    -> 开新会话（原地 idle 起步；已 enabled 时是空操作）
    POST /stop     -> 停止并落盘 capture
    POST /behavior -> {"name":"idle"} / {"name":"jog","path":"circle"|"straight",
                      "radius":1.5,"speed":1.3,"heading":弧度可省}
                      （jog 默认绕圈：圆心=起步位置，纯追踪控向，不会跑出画面）
                      / {"name":"walk","delta":[dx,dy],"speed":可省}
                      （delta 单位米、角色当前朝向系：x=前 y=左；(1,0)=向前 1 米，
                       (1,1)=斜前方 √2 米；角色转向移动方向，到点减速停车并保持
                       该朝向回 idle 循环）
    POST /save_capture -> 把当前会话帧序列写到 state/motionbrick_capture.npz
**只跑一份**：端口独占绑定，重复启动会直接报错退出（Windows 的 SO_REUSEADDR 曾
允许双绑，两份服务的帧序列互相插队会让客户端每批瞬跳）。
配置（configs/config.json 的 motionbrick 段）：
    home / api_host / api_port / send_fps / jog_speed
"""

import os
from pathlib import Path

# 必须在 import warp 之前：内核/JIT 缓存默认落在仓库的 state/cache/ 下（与仓库
# 同盘，不占系统盘）；已经设置过环境变量的不覆盖
_CACHE_DIR = Path(__file__).resolve().parent / "state" / "cache"
os.environ.setdefault("WARP_CACHE_PATH", str(_CACHE_DIR / "warp"))
os.environ.setdefault("CUDA_CACHE_PATH", str(_CACHE_DIR / "cuda"))

import asyncio
import json
import math
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import numpy as np
import websockets

from relay.config_util import load_config, resolve_config_path
from relay.log_util import log

_mb_cfg = load_config().get("motionbrick", {})
MB_HOME = str(resolve_config_path(_mb_cfg.get("home"), "third_party/motionbricks"))
API_HOST = str(_mb_cfg.get("api_host", "127.0.0.1"))
API_PORT = int(_mb_cfg.get("api_port", 8770))
SEND_FPS = float(_mb_cfg.get("send_fps", 30.0))
JOG_SPEED = float(_mb_cfg.get("jog_speed", 1.9))
# jog 走法：circle = 绕圈跑（默认，桌宠不会跑出画面）；straight = 一路向前
JOG_PATH = str(_mb_cfg.get("jog_path", "circle")).strip().lower()
CIRCLE_RADIUS = float(_mb_cfg.get("circle_radius", 1.5))
CIRCLE_SPEED = float(_mb_cfg.get("circle_speed", 1.3))
WALK_SPEED = float(_mb_cfg.get("walk_speed", 1.4))   # walk 步速（m/s）
# idle 待机循环来源（可选）：SOMA delta npz（rot_deltas/root/feet，姿势编辑器或
# generate 产出）。空 = 用 SOMA idle 片段生成（自带含胸/低头体态）。相对路径按
# PlanaServer 解析。
IDLE_POSE_NPZ = str(_mb_cfg.get("idle_pose_npz", "")).strip()

sys.path.insert(0, MB_HOME)

import warp as wp  # noqa: E402  # 环境变量与 sys.path 就位后才能 import

from soma_frames import (  # noqa: E402
    M,
    SOMA_DRIVE_NAMES,
    build_from_ref_json,
    quat_to_mat,
)
from motionbricks.io.bvh import load_bvh  # noqa: E402
from motionbricks.io.usd import load_skeleton_from_usd  # noqa: E402
from motionbricks.io.utils import SOMA_SKELETON_PRIM_PATH, get_asset_file  # noqa: E402
from motionbricks.model.contract import (  # noqa: E402
    MODEL_POSES_PER_TOKEN,
    MODEL_SAMPLE_RATE,
)
from motionbricks.model.soma.contract import SOMA_N1_FP32_ONNX_PATH  # noqa: E402
from motionbricks.model.soma.engine import MotionBricksSOMAEngine  # noqa: E402
from motionbricks.runtime.motion_player import GeneratedMotionPlayer  # noqa: E402
from motionbricks.runtime.target_pose import (  # noqa: E402
    TargetPoseInferenceParams,
    adjust_target_pose_speed,
    place_target_poses,
)
from motionbricks.utils.space_conversion_utils import (  # noqa: E402
    FacingDirectionType,
    SpaceConverter,
)

# _rig.py（docs/examples）的等价物：一个引擎配多个 clip，方便 idle/jog/walk 共用
ASSETS = os.path.join(MB_HOME, "assets", "motions")
IDLE_CLIP_REL = "soma/locomotion/idle/idle_loop_001__A268.bvh"
JOG_CLIP_REL = "soma/locomotion/bs_1d_linear/neutral_jog_ff_180_R_001__A534.bvh"
WALK_CLIP_REL = "soma/locomotion/bs_1d_linear/Neutral_walk_forward_002__A057.bvh"
IDLE_TARGET_TIME = 1.0    # idle 片段的起播窗口（时钟随后按生成时长推进）
JOG_TARGET_TIME = 1.8     # jog 片段的目标窗口（locomotion_loop 同款）
WALK_TARGET_TIME = 1.8    # walk 片段的目标窗口
LEAD_SECONDS = 1.0        # jog/walk 目标放在前方多少秒行程处
TRANSITION_EARLY_BY = 4   # 过渡点提前帧数（locomotion_loop 同款）
TURN_THRESHOLD_DEG = 15.0 # 航向偏差超过该角度提前重生成
CIRCLE_TURN_DEG = 25.0    # 绕圈连续转向：阈值放宽，避免每 0.1s 重生成
MAX_TURN_PER_GEN = 45.0   # 每块生成的最大转向角（度）：walk/jog 的大角度航向
                          # 变化必须分摊到多块——inbetweening 对瞬转（90~180°）
                          # 会生成翻滚垃圾（真机：模型倒立、脚朝天）
WINDOW_SEC = (MODEL_POSES_PER_TOKEN - 1) / MODEL_SAMPLE_RATE   # 0.1s 四帧窗口
WALK_STOP_RADIUS = 0.08   # walk 到点判定（米）：剩余距离小于该值切回 idle；
                          # 减速由"目标收敛到终点 + 速度按剩余距离缩放"完成
BLEND_TICKS = 12          # 移动→idle 的客户端侧融合帧数（0.4s，逐骨 slerp）
BROADCAST_BATCH = 15      # set_soma_frames 批大小（0.5s/批，30fps）
BROADCAST_MARGIN = 2      # 攒满 BATCH*MARGIN 帧才发最旧一批：首包前留出两批余量。
                          # 真机"每批瞬跳"的根因是**产帧节拍漂移**（旧版节拍 22~29fps
                          # 却标 fps=30）+ 重复进程插队，已被绝对时间轴节拍、8770
                          # 独占绑定和客户端 pace=adaptive 变速播放治掉；这里的余量
                          # 现在只是吸收启动/网络抖动。
_motion_seq = [0]         # motion_id 计数器（每次 /start 开新会话 +1）
_ws = None                # /control 连接（_control_link 维护，_send_json 使用）

RELAY_URL = None   # main() 里按 relay 配置推导
REASON_DISABLED = "disabled"

_state = {
    "ready": False,
    "enabled": False,
    "behavior": "idle",
    "path": "-",            # jog 走法（circle/straight）
    "generations": 0,
    "capture_frames": 0,
    "playback_time": 0.0,
    "time_to_transition": 0.0,
    "tick_fps": 0.0,        # 实测出帧节拍（应≈send_fps；低于 26 会记 WARNING）
    "outbox": 0,            # 待广播帧数（缓冲余量）
    "relay": False,
    "godot": False,
}
_lock = threading.Lock()
_pending_behavior = None   # /behavior 写入、循环消费（dict 或 None）


# ---------------------------------------------------------------- 资产与引擎 ----

class _World:
    """引擎 + 骨架 + 规范化目标姿势（原点朝 +X），进程内唯一。"""

    def __init__(self) -> None:
        wp.init()
        wp.set_device("cuda:0")
        # SOMA 模型空间 Y-up，世界 Z-up（MuJoCo 朝向约定，与 G1 一致）
        self.model_to_runtime = SpaceConverter(FacingDirectionType.MUJOCO).convert_transform(
            wp.transform_identity())
        self.skeleton = load_skeleton_from_usd(
            get_asset_file("human", "soma_base_skel_minimal_no_root.usd"),
            SOMA_SKELETON_PRIM_PATH)
        self.idle_clip = load_bvh(os.path.join(ASSETS, IDLE_CLIP_REL), self.skeleton)
        self.jog_clip = load_bvh(os.path.join(ASSETS, JOG_CLIP_REL), self.skeleton)
        self.walk_clip = load_bvh(os.path.join(ASSETS, WALK_CLIP_REL), self.skeleton)
        self.engine = MotionBricksSOMAEngine(SOMA_N1_FP32_ONNX_PATH,
                                             model_to_runtime=self.model_to_runtime)
        self.engine.__enter__()   # 进程生命周期使用，不退出
        self.player = GeneratedMotionPlayer(self.engine, self.skeleton)
        self.settings = TargetPoseInferenceParams(
            transition_early_by_frames=TRANSITION_EARLY_BY, num_poses_to_use=4)
        self.target_poses = wp.empty((MODEL_POSES_PER_TOKEN, self.skeleton.num_joints),
                                     dtype=wp.transform, device=self.engine.device)
        # 规范化片段窗口（根在原点、朝 +X）：place_target_poses 的前置
        self.idle_canonical = wp.empty_like(self.target_poses)
        self.jog_canonical = wp.empty_like(self.target_poses)
        self.walk_canonical = wp.empty_like(self.target_poses)
        self._canonical(self.idle_clip, IDLE_TARGET_TIME, self.idle_canonical, "yaw")
        self._canonical(self.jog_clip, JOG_TARGET_TIME, self.jog_canonical, "travel")
        self._canonical(self.walk_clip, WALK_TARGET_TIME, self.walk_canonical, "travel")
        self._self_check()

        # SOMA 直发出帧器：标准 T-pose 方向 + 规范参考帧（roll 基线）来自
        # state/soma77_tpose.json，与 ardy 服务/离线工具共享同一零点。
        # offsets/ref 不再用引擎种子（保证跨服务与跨会话 bit 一致）。
        self.retargeter = build_from_ref_json()
        if list(self.skeleton.joint_names) != self.retargeter.soma_names:
            raise RuntimeError("引擎 SOMA 骨序与 state/soma77_tpose.json 不一致")
        log("mb api: soma retargeter ready (tpose dir err %.2fdeg)" %
            self.retargeter.tpose_dir_err, "INFO")

    def _sample_window(self, clip, start_time: float, poses, root_offset=None) -> None:
        """_rig.sample_window 同款：30Hz 采 4 帧窗口，根偏移与世界变换复合。"""
        offset = wp.mul(root_offset, self.model_to_runtime) if root_offset is not None \
            else self.model_to_runtime
        for index in range(MODEL_POSES_PER_TOKEN):
            clip.sample(start_time + index / MODEL_SAMPLE_RATE, poses[index],
                        root_offset=offset, stream=self.engine.stream)

    def _canonical(self, clip, time_s: float, out, mode: str) -> None:
        """把 clip 在 time_s 的窗口规范成"根在原点、朝 +X"（place 的前置）。

        mode="travel"：用窗口内根位移方向定 yaw（locomotion，位移方向=行进方向）；
        mode="yaw"：用根四元数定 yaw（idle 位移≈0，位移方向是噪声不可用）。
        """
        self._sample_window(clip, time_s, out)
        flat = out.numpy().reshape(out.shape[0], -1)          # [4, J*7]，根骨在前
        roots = flat[:, :3]
        if mode == "travel":
            off = roots[-1, :2] - roots[0, :2]
            yaw = math.atan2(float(off[1]), float(off[0])) if float(np.hypot(*off)) > 1e-6 else 0.0
        else:
            yaw = _yaw_of(flat[0].reshape(-1, 7)[0])
        origin = wp.transform(wp.vec3(float(roots[0, 0]), float(roots[0, 1]), 0.0),
                              wp.quat_from_axis_angle(wp.vec3(0.0, 0.0, 1.0), yaw))
        self._sample_window(clip, time_s, out, root_offset=wp.transform_inverse(origin))

    def _self_check(self) -> None:
        """规范化自检。travel 模式查"规范后根位移沿 +X"；yaw 模式查"根四元数 yaw≈0"
        （自洽即可：canonical 剥掉的 Δyaw 与 place 复合的 Δyaw 同公式，相对朝向守恒）。
        实测备注：SOMA 根四元数带骨盆步态摆动（不等于语义朝向），jog 片段
        180_R 转弯变体的 facing 与 travel 差 ~15° 属素材本身特性，非放置错误。"""
        for name, poses, mode in (("idle", self.idle_canonical, "yaw"),
                                  ("jog", self.jog_canonical, "travel"),
                                  ("walk", self.walk_canonical, "travel")):
            flat = poses.numpy().reshape(poses.shape[0], -1)
            root = flat[0].reshape(-1, 7)[0]
            pos_err = float(np.hypot(root[0], root[1]))
            if mode == "travel":
                off = flat[-1].reshape(-1, 7)[0][:2] - root[:2]
                err = math.degrees(math.atan2(float(off[1]), float(off[0])))
                desc = f"travel_yaw={err:.1f}deg"
                bad = abs(err) > 5.0
            else:
                err = _yaw_of(root)
                desc = f"quat_yaw={err:.3f}rad"
                bad = abs(err) > 0.1
            if pos_err > 0.02 or bad:
                log(f"mb api: canonical self-check FAILED ({name}: pos_err={pos_err:.3f}m "
                    f"{desc})", "ERROR")
            else:
                log(f"mb api: canonical self-check ok ({name}: pos_err={pos_err * 100:.1f}cm "
                    f"{desc})", "INFO", save=False)


def _yaw_of(pose7) -> float:
    """wp.transform 行（[px,py,pz,qx,qy,qz,qw]）的 Z-up 地面朝向角。"""
    x, y, z, w = (float(v) for v in pose7[3:7])
    return math.atan2(2.0 * (w * z + x * y), 1.0 - 2.0 * (y * y + z * z))


_world: _World | None = None
# idle 循环动画（SOMA delta 语义）：{"fps","q":[T,92],"root":[T,3]}。MotionBricks
# 是姿势驱动 inbetweening，静态 target 不会"保持"，它会自己生成一个含胸/低头的
# 姿态（实测 target 段方向逐段精确也照样偏），所以 idle 不做生成，直接循环回放
# 一段编辑好的 SOMA delta npz（全部帧，按文件 fps 重采样到 30Hz）。jog/行走仍走
# 生成器。
STATIC_IDLE = None


def _slerp_quats(q0: np.ndarray, q1: np.ndarray, a: float) -> np.ndarray:
    """逐骨四元数 slerp（xyzw，[N,4]；近平行退化为 lerp+归一化）。"""
    q0 = np.asarray(q0, dtype=np.float64)
    q1 = np.asarray(q1, dtype=np.float64).copy()
    dot = np.sum(q0 * q1, axis=1)
    flip = dot < 0.0
    q1[flip] *= -1.0
    dot = np.abs(dot)
    out = np.empty_like(q0)
    near = dot > 0.9995
    if near.any():   # 近平行：lerp + 归一化
        l = q0[near] + (q1[near] - q0[near]) * a
        out[near] = l / np.linalg.norm(l, axis=1, keepdims=True)
    far = ~near
    if far.any():
        theta = np.arccos(np.clip(dot[far], -1.0, 1.0))
        s = np.sin(theta)
        out[far] = (np.sin((1.0 - a) * theta)[:, None] * q0[far]
                    + np.sin(a * theta)[:, None] * q1[far]) / s[:, None]
    return out


def _quat_yaw(q4) -> float:
    """xyzw 四元数的地面朝向角（ardy 系 Y-up，绕 +Y 上轴，前方 +Z）。"""
    x, y, z, w = (float(v) for v in q4)
    # forward = R@(0,0,1) = (2(xz+yw), 2(yz-xw), 1-2(x²+y²))；heading = atan2(fx, fz)
    return math.atan2(2.0 * (x * z + y * w), 1.0 - 2.0 * (x * x + y * y))


def _spin_yaw(quats: np.ndarray, delta: float) -> np.ndarray:
    """全部四元数左乘世界 yaw 旋转（ardy 系绕上轴转 delta 弧度）→ 整体转体。

    q' = q_yaw ⊗ q（Hamilton，xyzw）；世界系左乘对层级里每根骨同等生效，
    与 ardy 行走转弯的表示方式一致。"""
    s, c = math.sin(delta * 0.5), math.cos(delta * 0.5)
    w1, x1, y1, z1 = c, 0.0, s, 0.0          # 绕 +Y 的 xyzw 四元数（半角）
    q = np.asarray(quats, dtype=np.float64)
    # q 是 xyzw：w2=q[:,3]、x2=q[:,0]……（曾误按 wxyz 解包，计算在错位分量上
    # 进行，输出变成绕水平轴的翻转四元数——真机"模型倒立"根因）
    w2, x2, y2, z2 = q[:, 3], q[:, 0], q[:, 1], q[:, 2]
    out = np.empty_like(q)
    out[:, 0] = w1 * x2 + x1 * w2 + y1 * z2 - z1 * y2
    out[:, 1] = w1 * y2 - x1 * z2 + y1 * w2 + z1 * x2
    out[:, 2] = w1 * z2 + x1 * y2 - y1 * x2 + z1 * w2
    out[:, 3] = w1 * w2 - x1 * x2 - y1 * y2 - z1 * z2
    return out


def _load_idle_clip(rel_path: str) -> dict:
    """读一段 SOMA delta npz 为 idle 循环：每帧 23 骨 delta 四元数 + 根位移。

    格式见 soma_frames.save_delta_npz：rot_deltas [T,23,4]（xyzw，"T-pose→当前"
    世界增量）、root_positions [T,3]、feet [T,2,3]（可选）、fps。feet 缺失时为
    None（客户端跳过腿部 IK，腿纯按 delta 旋转渲染）。
    """
    path = rel_path if os.path.isabs(rel_path) else os.path.join(
        os.path.dirname(os.path.abspath(__file__)), rel_path)
    data = np.load(path, allow_pickle=True)
    q = np.asarray(data["rot_deltas"], dtype=np.float64)          # [T,23,4]
    if q.ndim == 2:                         # 单帧 [23,4] → [1,23,4]
        q = q[None]
    T = int(q.shape[0])
    fps = float(data["fps"]) if "fps" in data.files else 20.0
    if fps <= 1e-3:
        fps = 20.0
    roots = np.asarray(data["root_positions"], dtype=np.float64)[:T]
    root = roots - roots[0]                  # 锚定首帧（客户端再做自己的差值）
    feet = None
    if "feet" in data.files:
        feet = np.asarray(data["feet"], dtype=np.float64)[:T]     # [T,2,3]
    base_yaw = _quat_yaw(q[0, 0])            # 循环原生朝向（Hips delta 的 yaw）
    return {"fps": fps, "q": q.reshape(T, -1), "root": root,
            "feet": feet, "T": T, "base_yaw": base_yaw}


def _load_once() -> None:
    """加载引擎与片段（阻塞，跑在后台线程）。plan 已缓存时秒级。"""
    global _world, STATIC_IDLE
    if _world is not None:
        return
    _world = _World()
    if IDLE_POSE_NPZ:
        try:
            STATIC_IDLE = _load_idle_clip(IDLE_POSE_NPZ)
            log("mb api: idle = %d-frame loop @%.0ffps of %s"
                % (STATIC_IDLE["T"], STATIC_IDLE["fps"],
                   os.path.basename(IDLE_POSE_NPZ)), "INFO")
        except Exception as error:
            log("mb api: idle clip load failed (%s: %s)"
                % (type(error).__name__, error), "ERROR")
    _state["ready"] = True
    log(f"mb api: engine ready (soma, {len(_world.skeleton.joint_names)} joints, "
        f"fps={MODEL_SAMPLE_RATE})", "INFO")


# ---------------------------------------------------------------- 会话与生成 ----

class _Session:
    """一次 /start 到 /stop 的生成会话：行为状态机 + 30Hz 出帧 + 连续性审计。"""

    def __init__(self, world: _World) -> None:
        self.world = world
        self.player = world.player
        self.current_pose = None          # wp.array (J,) wp.transform
        self.foot_contacts = wp.zeros(4, dtype=wp.float32, device=world.engine.device)
        self.behavior = "idle"
        self.jog_heading = None           # None = 保持当前朝向；弧度（世界 Z-up）
        self.jog_speed = JOG_SPEED
        self.path = JOG_PATH              # "circle" | "straight"
        self.circle_center = None         # np [2]：圆的中心（世界地面坐标）
        self.circle_radius = CIRCLE_RADIUS
        # walk：位移目标（世界地面坐标）+ 朝向（=移动向量方向，世界系）
        self.walk_target = None
        self.walk_speed = WALK_SPEED
        self.walk_heading_final = None    # walk 终点朝向（移动向量方向，到点自旋用）
        self._gen_yaw = None              # 上一块的生成朝向（限步转向的基准）
        self._idle_t = 0.0                # idle 循环时钟（秒）
        self._idle_yaw = None             # idle 循环朝向（弧度；None=未初始化）
        self._blend_left = 0              # 移动→idle 融合剩余帧
        self._blend_from = None           # 融合起点 q [108]（上一发送帧）
        self._blend_root = None           # 融合起点 root [3]
        self._last_q = None               # 上一发送帧 q（融合起点用）
        self._last_root = None
        self.generated_direction = None   # np [2]，上次生成时的行进/朝向方向
        self.idle_clock = IDLE_TARGET_TIME
        self.frame_idx = 0
        # 视觉朝向：根"位移方向"的 EMA（移动才更新）。SOMA 根四元数带骨盆步态
        # 摆动且 idle 片段内会缓转（实测 5s 漂 131°），不能当朝向用；位移方向
        # 才是干净的行进语义。
        self.facing = np.array([1.0, 0.0], dtype=np.float32)
        self._prev_pos = None
        # 身体朝向纠偏量（弧度）：生成片段里 Hips 偏航相对位移方向的漂移，
        # 出帧前整具身体绕竖轴拧回来（见 _update_align）
        self._align_spin = 0.0
        self._align_prev = None
        # P2：重定向出帧。motion_id 会话级递增（Godot 按 id 硬重同步）；
        # 攒满 BROADCAST_BATCH 帧由事件循环经 /control 广播。
        self.retargeter = world.retargeter
        self.motion_id = None
        self._root_ref = None
        self._outbox = []
        self.capture = {"t": [], "root": [], "pose": [], "fc": [], "behavior": []}

    # ---- 行为 → 目标姿势（本服务把"意图"翻译成"目的地"，模型负责怎么走过去）----

    def _current_root(self):
        flat = self.current_pose.numpy().reshape(-1, 7)
        return flat[0], _yaw_of(flat[0])

    def _update_align(self, quats, root_send, feet) -> tuple:
        """把身体朝向拧回行进方向，返回 (修正后的 quats, 同步旋转后的 feet)。

        实测（2026-11-01，108 帧直行）：MotionBricks 生成时 Hips 的世界偏航会
        从 0 一路漂到 +37°，而 root 位移方向稳定在 −6~+11°——**原始 SOMA 数据
        里就是这样**（不是重定向引入的）。真机表现：躯干不朝前、脚外八、头跟着
        歪。生成器只保证"目标姿势的样子"，不保证"身体朝着行进方向"。
        这里在出帧前把整具身体绕竖轴拧回位移方向（迟滞 ~0.15s）。**脚尖位置
        必须一起转**：客户端腿 IK 直接把踝踩到 feet 上，只转骨头不转脚会变成
        "上身朝前、脚朝老方向"的扭腰（真机截图里的歪斜主因）。
        idle 时修正量 0.9/帧衰减回 0，避免切换时突然转一下。
        """
        if self.behavior not in ("jog", "walk"):
            self._align_prev = None
            self._align_spin *= 0.9
            return quats, feet
        q = np.asarray(quats, dtype=np.float64)
        fwd = quat_to_mat(q[0]) @ np.array([0.0, 0.0, 1.0])
        body_yaw = math.atan2(float(fwd[0]), float(fwd[2]))
        root_now = np.asarray(root_send, dtype=np.float64)
        prev = self._align_prev
        self._align_prev = root_now.copy()
        if prev is not None:
            delta = root_now - prev
            if math.hypot(float(delta[0]), float(delta[2])) > 0.002:
                travel = math.atan2(float(delta[0]), float(delta[2]))
                err = (travel - body_yaw + math.pi) % (2.0 * math.pi) - math.pi
                step = (err - self._align_spin + math.pi) % (2.0 * math.pi) - math.pi
                self._align_spin += 0.2 * step
                if self.frame_idx % 30 == 0:
                    log("mb api: body align %+.1fdeg (travel %+.1f / body %+.1f)"
                        % (math.degrees(self._align_spin), math.degrees(travel),
                           math.degrees(body_yaw)), "INFO")
        if abs(self._align_spin) < 1e-4:
            return quats, feet
        spin = self._align_spin
        c, s = math.cos(spin), math.sin(spin)
        feet_out = np.array(feet, dtype=np.float64, copy=True)
        for i in range(len(feet_out)):
            dx = feet_out[i][0] - root_now[0]
            dz = feet_out[i][2] - root_now[2]
            feet_out[i][0] = root_now[0] + c * dx + s * dz
            feet_out[i][2] = root_now[2] - s * dx + c * dz
        return _spin_yaw(q, spin), feet_out

    def _generate_toward_behavior(self) -> None:
        """按当前行为摆放目标姿势并生成。调用点：行为切换、转向、过渡点。

        生成朝向 _gen_yaw 从当前值向期望航向**限步逼近**（每块
        ≤MAX_TURN_PER_GEN）：inbetweening 对瞬转（90~180°）会生成倒立垃圾
        （真机：模型倒立脚朝天），大角度转向必须分摊到多块。
        期望航向：walk = 指向目标点（纯追踪，随位置收敛）；jog = 指令/控向航向。
        """
        world = self.world
        root7, _ = self._current_root()
        pos = root7[:3]
        facing_yaw = math.atan2(float(self.facing[1]), float(self.facing[0]))
        if self.behavior in ("jog", "walk"):
            if self.behavior == "walk" and self.walk_target is not None:
                to_t = self.walk_target - np.asarray(pos[:2], dtype=np.float64)
                if float(np.hypot(to_t[0], to_t[1])) > 1e-6:
                    desired = math.atan2(float(to_t[1]), float(to_t[0]))
                else:
                    desired = facing_yaw
            else:
                desired = self.jog_heading if self.jog_heading is not None else facing_yaw
            cur = self._gen_yaw if self._gen_yaw is not None else facing_yaw
            diff = (desired - cur + math.pi) % (2.0 * math.pi) - math.pi
            yaw = cur + math.copysign(min(abs(diff), math.radians(MAX_TURN_PER_GEN)), diff)
            self._gen_yaw = yaw       # 下一块从这里继续向期望转
        else:
            self._gen_yaw = None
            yaw = facing_yaw
        facing = wp.vec3(math.cos(yaw), math.sin(yaw), 0.0)
        ground = wp.vec3(float(pos[0]), float(pos[1]), 0.0)
        if self.behavior == "idle":
            # idle 片段窗口摆到当前位置/朝向：目标即"待在这"，原地待机
            place_target_poses(ground, facing, world.idle_canonical,
                               world.target_poses, stream=world.engine.stream)
        elif self.behavior == "walk":
            # walk 三段式（纯追踪 + 限步转向下，步行目标会对固定点形成稳定
            # 轨道兜圈不收敛——生成器的步速缩放对慢速无效，实测 0.2m/s 目标
            # 走 1.1m/s）：
            #   航向误差 >60° → 停车转身：idle 目标摆在当前位置、朝限步 yaw；
            #   剩余 <0.6m   → idle 目标直接摆在终点上，走过去停住（必然收敛）；
            #   其余         → walk 目标摆前方 lead 处，速度按剩余距离与
            #                   转向余弦折减。
            diff_deg = math.degrees(abs(diff))
            remaining = float(np.hypot(*(self.walk_target - np.asarray(pos[:2]))))
            if diff_deg > 60.0:
                place_target_poses(ground, facing, world.idle_canonical,
                                   world.target_poses, stream=world.engine.stream)
            elif remaining < 0.6:
                tgt_ground = wp.vec3(float(self.walk_target[0]),
                                     float(self.walk_target[1]), 0.0)
                place_target_poses(tgt_ground, facing, world.idle_canonical,
                                   world.target_poses, stream=world.engine.stream)
            else:
                lead = min(self.walk_speed * LEAD_SECONDS, remaining)
                spd = max(min(self.walk_speed, max(remaining / LEAD_SECONDS, 0.25))
                          * max(0.2, math.cos(diff)), 0.18)
                ahead = wp.vec3(float(pos[0]) + math.cos(yaw) * lead,
                                float(pos[1]) + math.sin(yaw) * lead, 0.0)
                place_target_poses(ahead, facing, world.walk_canonical,
                                   world.target_poses, stream=world.engine.stream)
                adjust_target_pose_speed(world.target_poses, spd,
                                         stream=world.engine.stream)
            self.generated_direction = np.array([math.cos(yaw), math.sin(yaw)], dtype=np.float32)
        else:
            # jog 窗口摆到前方 speed*LEAD 秒行程处，并缩放到目标速度
            lead = self.jog_speed * LEAD_SECONDS
            ahead = wp.vec3(float(pos[0]) + math.cos(yaw) * lead,
                            float(pos[1]) + math.sin(yaw) * lead, 0.0)
            place_target_poses(ahead, facing, world.jog_canonical,
                               world.target_poses, stream=world.engine.stream)
            adjust_target_pose_speed(world.target_poses, self.jog_speed,
                                     stream=world.engine.stream)
            self.generated_direction = np.array([math.cos(yaw), math.sin(yaw)], dtype=np.float32)

        last_root = pos.copy()
        self.player.generate(world.target_poses, world.settings)
        _state["generations"] += 1
        out_roots = self.player.output.root_transforms()   # np [num_frames, 7]
        jump = float(np.linalg.norm(out_roots[0, :3] - last_root))
        frames = int(self.player.output.num_frames)
        log(f"mb api: gen#{_state['generations']} {frames}f/{frames / MODEL_SAMPLE_RATE:.2f}s "
            f"jump={jump * 100:.1f}cm {self.behavior}",
            "INFO", save=False)
        if jump > 0.05:
            log(f"mb api: chunk jump {jump * 100:.1f}cm 超阈值（context 纪律被破坏？）",
                "WARNING", save=False)
        if self.behavior == "idle":
            # idle 时钟按生成时长推进，让待机姿势在片段内游走（重量转移/张望等）
            span = max(float(world.idle_clip.duration) - WINDOW_SEC - 0.01, 0.0)
            self.idle_clock = IDLE_TARGET_TIME + (
                (self.idle_clock - IDLE_TARGET_TIME + frames / MODEL_SAMPLE_RATE) % span)

    def _tick_idle_clip(self, dt: float) -> None:
        """idle 循环回放出帧（与 jog 共用 outbox/批次协议）。

        30Hz 重采样：按 idle 时钟在 clip 帧间插值（npz 是 20fps，出帧 30fps）。
        进入 idle 时若刚从移动行为切来（_blend_left>0），先逐骨 slerp 从上一
        发送帧融到循环姿势（0.4s），再进入循环，避免走路步态硬切站姿。
        """
        clip = STATIC_IDLE
        T = clip["T"]
        if self._idle_yaw is None:
            self._idle_yaw = clip["base_yaw"]    # 默认朝向 = 循环原生朝向
        with _lock:
            frame_index = self.frame_idx
            self.frame_idx += 1
            _state["capture_frames"] = 0
        self._idle_t += dt
        pos_f = self._idle_t * clip["fps"]
        i0 = int(pos_f) % T
        i1 = (i0 + 1) % T
        alpha = pos_f - math.floor(pos_f)
        # idle 循环帧：npz 存的就是 SOMA delta（与实时流同一语义/基线），插值
        # 后直接进批次。clip["q"] 是拍平的 [T,23*4]。
        q_loop = _slerp_quats(clip["q"][i0].reshape(-1, 4),
                              clip["q"][i1].reshape(-1, 4), alpha)
        root_loop = clip["root"][i0] * (1.0 - alpha) + clip["root"][i1] * alpha
        # walk 后朝向 = 移动方向：整帧世界 yaw 自旋（循环原生朝向 → 指令朝向）
        spin = self._idle_yaw - clip["base_yaw"]
        if abs(spin) > 1e-4:
            q_loop = _spin_yaw(q_loop, spin)
        # root 基准继承上一发送帧（走到的点上待机）：idle 循环自身的 root 是
        # 相对零点，若直接用会把模型"滑回"会话原点，且与 player 内部位置分裂
        base_root = self._last_root if self._last_root is not None else np.zeros(3)
        root_loop = base_root + root_loop
        if self._blend_left > 0 and self._blend_from is not None:
            a = 1.0 - (self._blend_left - 1) / BLEND_TICKS   # 0→1 渐进
            q = _slerp_quats(self._blend_from.reshape(-1, 4), q_loop, a)
            root = self._blend_root * (1.0 - a) + root_loop * a
            self._blend_left -= 1
        else:
            q, root = q_loop, root_loop
        frame = {
            "t": int(frame_index),
            "root": [round(float(v), 4) for v in root],
            "q": [round(float(v), 5) for v in q.reshape(-1)],
        }
        if clip["feet"] is not None:
            frame["feet"] = [[round(float(v), 4) for v in clip["feet"][i0][0]],
                             [round(float(v), 4) for v in clip["feet"][i0][1]]]
        self._outbox.append(frame)
        if len(self._outbox) >= BROADCAST_BATCH * BROADCAST_MARGIN:
            batch = {
                "type": "set_soma_frames",
                "motion_id": self.motion_id,
                "fps": MODEL_SAMPLE_RATE,
                "pace": "adaptive",
                "start": int(self._outbox[0]["t"]),
                "names": list(SOMA_DRIVE_NAMES),
                "frames": self._outbox[:BROADCAST_BATCH],
            }
            self._outbox = self._outbox[BROADCAST_BATCH:]
            return batch
        return None

    def apply_behavior(self, spec: dict) -> None:
        """应用 /behavior 请求（循环线程内调用；切换行为立即重生成）。

        spec 字段：name=idle|jog|walk。
        jog：可选 path=circle|straight（默认 jog_path）、radius（米，0.6~4）、
             speed（m/s）、heading（弧度）。绕圈时圆心 = 起步位置，纯追踪控向。
        walk：可选 delta=[dx,dy]（米，默认 [1,0]，**角色当前朝向系**：x=前、y=左）、
             speed（m/s）。角色转向移动向量方向，走到目标点后减速停车回 idle。
        idle：从移动行为切来时先逐骨 slerp 融合（0.4s）再进 idle 循环。
        """
        name = str(spec.get("name", "")).strip()
        if name not in ("idle", "jog", "walk"):
            raise ValueError(f"unknown behavior {name!r}")
        was_moving = self.behavior in ("jog", "walk")
        path = str(spec.get("path", JOG_PATH if name == "jog" else "straight")).strip().lower()
        if path not in ("circle", "straight"):
            raise ValueError(f"unknown path {path!r}")
        self.behavior = name
        self.path = path
        _state["behavior"] = name
        _state["path"] = path if name == "jog" else "-"
        if "radius" in spec:
            self.circle_radius = max(0.6, min(float(spec["radius"]), 4.0))
        if name == "jog":
            if "speed" in spec:
                self.jog_speed = max(0.2, min(float(spec["speed"]), 6.0))
            elif path == "circle":
                self.jog_speed = CIRCLE_SPEED
            else:
                self.jog_speed = JOG_SPEED
            if path == "circle":
                root, _ = self._current_root()
                # 绕"起步位置"跑（≈用户面前那块地），范围只有 ±R，不会越跑越远
                self.circle_center = np.asarray(root[:2], dtype=np.float64).copy()
                self.jog_heading = math.atan2(float(self.facing[1]), float(self.facing[0]))
            else:
                self.circle_center = None
                # auto 航向 = 位移 EMA 跟踪的视觉朝向（根四元数相位不可用，见注）
                self.jog_heading = math.atan2(float(self.facing[1]), float(self.facing[0])) \
                    if spec.get("heading") is None else float(spec["heading"])
        elif name == "walk":
            self.circle_center = None
            delta = spec.get("delta", [1.0, 0.0])
            try:
                dx, dy = float(delta[0]), float(delta[1])
            except (TypeError, KeyError, IndexError) as error:
                raise ValueError(f"bad delta {delta!r}（应为 [dx,dy] 米）") from error
            mag = math.hypot(dx, dy)
            if mag > 8.0:                  # 桌宠活动范围保护
                dx, dy = dx / mag * 8.0, dy / mag * 8.0
            if "speed" in spec:
                self.walk_speed = max(0.3, min(float(spec["speed"]), 3.0))
            else:
                self.walk_speed = WALK_SPEED
            root, _ = self._current_root()
            pos2 = np.asarray(root[:2], dtype=np.float64)
            yaw0 = math.atan2(float(self.facing[1]), float(self.facing[0]))
            # delta 在角色当前朝向系（x=前、y=左）→ 世界位移与航向
            world_v = np.array([dx * math.cos(yaw0) - dy * math.sin(yaw0),
                                dx * math.sin(yaw0) + dy * math.cos(yaw0)])
            self.walk_target = pos2 + world_v
            self.walk_heading_final = math.atan2(float(world_v[1]), float(world_v[0]))
            self.jog_heading = self.walk_heading_final   # 期望航向（生成时限步逼近）
        else:   # idle
            self.circle_center = None
            self.walk_target = None
            self.jog_heading = None
            # 移动→idle：保留上一发送帧做逐骨融合，避免步态硬切站姿
            if was_moving and self._last_q is not None:
                self._blend_left = BLEND_TICKS
                self._blend_from = np.asarray(self._last_q, dtype=np.float64).copy()
                self._blend_root = np.asarray(self._last_root, dtype=np.float64).copy()
                self._idle_t = 0.0
        self._gen_yaw = None               # 生成朝向从当前 facing 重新限步起步
        self.generated_direction = None
        if name in ("jog", "walk"):
            # 行为切换立即生成一块（否则要等上一块的过渡点，转向响应迟钝；
            # STATIC_IDLE 时 player 里还是残帧，更是必须）
            self._generate_toward_behavior()
        log(f"mb api: behavior -> {name} path={path} (speed={self.jog_speed:.2f}, "
            f"radius={self.circle_radius:.2f}, "
            f"heading={'auto' if self.jog_heading is None else f'{self.jog_heading:.2f}'})"
            + (f" walk_target={np.round(self.walk_target, 2).tolist()}"
               if name == "walk" else ""), "INFO")

    def start(self) -> None:
        """开新会话：原地 idle 起步（locomotion_loop 的"仿佛一直保持该姿势"种子法）。"""
        world = self.world
        seed = wp.clone(world.idle_canonical[MODEL_POSES_PER_TOKEN - 1])
        self.current_pose = wp.clone(seed)
        self.player.seed_history_from_pose(seed)
        self.behavior = "idle"
        self.jog_heading = None
        self.jog_speed = JOG_SPEED
        self.walk_target = None
        self.walk_speed = WALK_SPEED
        self.walk_heading_final = None
        self._gen_yaw = None
        self.generated_direction = None
        self.idle_clock = IDLE_TARGET_TIME
        self.frame_idx = 0
        self.facing = np.array([1.0, 0.0], dtype=np.float32)
        self._prev_pos = None
        self._idle_t = 0.0
        self._blend_left = 0
        self._blend_from = None
        self._blend_root = None
        self._last_q = None
        self._last_root = None
        self._idle_yaw = None              # idle 循环朝向（None=未初始化，用原生）
        _motion_seq[0] += 1
        self.motion_id = _motion_seq[0]
        self._root_ref = None
        self._outbox = []
        self.capture = {"t": [], "root": [], "pose": [], "fc": [], "behavior": []}
        if STATIC_IDLE is None:
            self._generate_toward_behavior()
        # STATIC_IDLE 时 current_pose 就是 idle_canonical 种子（只用于 jog 切换时的
        # 根位置/朝向），不需要跑生成器。

    def _steer_circle(self) -> None:
        """绕圈：纯追踪（pure pursuit）把航向指向圆周前视点。

        每 tick 按**实际根位置**重算（不是按时间积分），所以模型跑快了/慢了、
        半径漂了都会自然收敛，不会螺旋跑出画面。前视角 0.45 rad ≈ 26°：
        既给出足够向心力，又不会让目标朝向抖动。
        """
        root, _ = self._current_root()
        pos = np.asarray(root[:2], dtype=np.float64)
        c = self.circle_center
        d = pos - c
        r = float(np.hypot(d[0], d[1]))
        if r < 0.25 * self.circle_radius:
            # 还在圆心附近（刚起步）：沿当前朝向跑到圆周上，避免角度奇异
            f = np.array([math.cos(self.jog_heading), math.sin(self.jog_heading)])
            aim = c + self.circle_radius * f
        else:
            theta = math.atan2(float(d[1]), float(d[0]))
            step = 0.45
            aim = c + self.circle_radius * np.array(
                [math.cos(theta + step), math.sin(theta + step)], dtype=np.float64)
        v = aim - pos
        n = float(np.hypot(v[0], v[1]))
        if n > 1e-6:
            self.jog_heading = math.atan2(float(v[1]), float(v[0]))

    def tick(self, dt: float) -> None:
        """一个出帧节拍：决定是否重生成 → sample → record → capture。"""
        world = self.world
        player = self.player
        if self.behavior == "idle" and STATIC_IDLE is not None:
            # idle 循环回放：直接发编辑好的 SOMA delta npz 帧。MotionBricks 是
            # 姿势驱动 inbetweening，给它静态 target 并不会"保持"——实测它会
            # 自己生成一个含胸/低头的偏离姿态（即使 target 方向逐段精确）。
            # 要改 idle 动画，编辑 idle npz（或改配置 idle_pose_npz 指向别的 npz）。
            return self._tick_idle_clip(dt)
        if self.behavior == "walk" and self.walk_target is not None:
            root_now, _ = self._current_root()
            remaining = float(np.hypot(
                self.walk_target[0] - root_now[0], self.walk_target[1] - root_now[1]))
            if remaining <= WALK_STOP_RADIUS:
                self._idle_yaw = self.walk_heading_final   # 到点朝向 = 移动向量方向
                self.apply_behavior({"name": "idle"})
                return self._tick_idle_clip(dt)
        if self.behavior == "jog" and self.path == "circle" and self.circle_center is not None:
            self._steer_circle()
            # 绕圈是持续转向：控向航向漂移超过 25° 就提前重生成（否则每 0.1s 转一次）
            if self.jog_heading is not None and self.generated_direction is not None:
                desired = np.array([math.cos(self.jog_heading), math.sin(self.jog_heading)])
                turn_deg = math.degrees(math.acos(
                    min(1.0, float(desired @ self.generated_direction))))
                if turn_deg > CIRCLE_TURN_DEG:
                    self._generate_toward_behavior()
        if player.time_to_transition <= dt:
            self._generate_toward_behavior()

        player.sample(dt, self.current_pose, self.foot_contacts)
        # （P2 起在 sample 与 record 之间插入重定向/根锁定等"实际播放"修正）
        player.record_pose(dt, self.current_pose)
        _state["playback_time"] = player.playback_time
        _state["time_to_transition"] = player.time_to_transition

        root7 = self.current_pose.numpy().reshape(-1, 7)[0]
        # 视觉朝向 EMA：位移方向（阈值挡住 idle 摆动；jog 期间跟随行进方向）
        pos2 = root7[:2].copy()
        if self._prev_pos is not None:
            delta = pos2 - self._prev_pos
            norm = float(np.hypot(delta[0], delta[1]))
            if norm > 0.015:
                self.facing = self.facing * 0.85 + (delta / norm) * 0.15
                self.facing = self.facing / float(np.linalg.norm(self.facing))
        self._prev_pos = pos2
        # capture 列表与 /save_capture 的线程共享，读写都在 _lock 里（否则
        # np.asarray 会撞上"长度变化"的 RuntimeError）
        with _lock:
            cap = self.capture
            cap["t"].append(self.frame_idx)
            cap["root"].append(root7.copy())
            cap["pose"].append(self.current_pose.numpy().copy())
            cap["fc"].append(self.foot_contacts.numpy().copy())
            cap["behavior"].append(self.behavior)
            self.frame_idx += 1
            _state["capture_frames"] = len(cap["t"])
            frame_index = self.frame_idx - 1

        # SOMA 直发出帧（攒批由事件循环广播）：delta = "T-pose→当前"世界增量
        #（soma_frames.SomaRetargeter），root/feet 为 Y-up 世界坐标（feet 用
        # SOMA 77 骨 FK 踝位置，客户端两骨腿 IK 用）。
        if self._root_ref is None:
            self._root_ref = root7[:3].copy()
        pose_np = self.current_pose.numpy()
        G = self.retargeter.soma_globals(pose_np)
        quats = self.retargeter.deltas_from_globals_zup(G)
        root_send = M @ (pose_np[0, :3] - self._root_ref)
        feet = self.retargeter.feet_from_globals_zup(G, pose_np, self._root_ref)
        quats, feet = self._update_align(quats, root_send, feet)
        self._outbox.append({
            "t": int(frame_index),
            "root": [round(float(v), 4) for v in root_send],
            "feet": [[round(float(v), 4) for v in feet[0]],
                     [round(float(v), 4) for v in feet[1]]],
            "q": [round(float(v), 5) for v in quats.reshape(-1)],
        })
        # 移动→idle 融合的起点（上一发送帧；round 前的原始值）
        self._last_q = np.asarray(quats, dtype=np.float64).copy()
        self._last_root = np.asarray(root_send, dtype=np.float64).copy()
        if len(self._outbox) >= BROADCAST_BATCH * BROADCAST_MARGIN:
            batch = {
                "type": "set_soma_frames",
                "motion_id": self.motion_id,
                "fps": MODEL_SAMPLE_RATE,
                # 客户端按缓冲余量闭环变速播放（见 ardy_motion_client.gd 的
                # adaptive 分支）
                "pace": "adaptive",
                "start": int(self._outbox[0]["t"]),
                "names": list(SOMA_DRIVE_NAMES),
                "frames": self._outbox[:BROADCAST_BATCH],
            }
            self._outbox = self._outbox[BROADCAST_BATCH:]
            return batch
        return None

    def save_capture(self, path: str) -> int:
        """帧序列落盘（P2 重定向的离线素材）。返回帧数。"""
        # 与 tick 的写入线程互斥：这里做快照，避免 np.asarray 撞上列表增长
        with _lock:
            cap = {key: list(value) for key, value in self.capture.items()}
        if not cap["t"]:
            return 0
        os.makedirs(os.path.dirname(path), exist_ok=True)
        np.savez_compressed(
            path,
            fps=np.float32(MODEL_SAMPLE_RATE),
            t=np.asarray(cap["t"], dtype=np.int64),
            root=np.asarray(cap["root"], dtype=np.float32),      # [T,7] 根全局位姿
            pose=np.asarray(cap["pose"], dtype=np.float32),      # [T,J,7] 局部关节变换
            fc=np.asarray(cap["fc"], dtype=np.float32),          # [T,4] 脚接触置信度
            behavior=np.asarray(cap["behavior"]),
            joint_names=np.asarray(self.world.skeleton.joint_names),
            parent_indices=self.world.skeleton._np_parent_indices,
        )
        log(f"mb api: capture saved -> {path} ({len(cap['t'])} frames, "
            f"{len(cap['t']) / MODEL_SAMPLE_RATE:.1f}s)", "INFO")
        return len(cap["t"])


_session: _Session | None = None
CAPTURE_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                            "state", "motionbrick_capture.npz")


# ---------------------------------------------------------------- 事件循环任务 ----

async def _control_link() -> None:
    """接入中继 /control 总线：收 Godot 在线状态；断线自动重连。"""
    global _ws
    while True:
        try:
            async with websockets.connect(RELAY_URL, compression=None) as ws:
                _ws = ws
                _state["relay"] = True
                log("mb api: linked to relay /control", "INFO")
                async for message in ws:
                    try:
                        payload = json.loads(message)
                    except ValueError:
                        continue
                    if isinstance(payload, dict) and payload.get("type") == "control_presence":
                        _state["godot"] = int(payload.get("clients", 0)) >= 2
        except Exception:
            pass
        _ws = None
        _state["relay"] = False
        await asyncio.sleep(2.0)


async def _send_json(payload: dict) -> bool:
    """经 /control 总线广播一条 JSON；未连接/失败返回 False。"""
    ws = _ws
    if ws is None:
        return False
    try:
        await ws.send(json.dumps(payload, ensure_ascii=False))
        return True
    except Exception:
        return False


async def _service_loop() -> None:
    """生成主循环：等引擎就绪 → enabled 时按 SEND_FPS 节拍 tick（生成 5.6ms/次，内联够快）。

    节拍用**绝对时间轴**累加（next_time += 1/SEND_FPS），单次慢一拍时下一拍
    自动缩短等待，长期平均严格等于 SEND_FPS。旧实现每轮 `deadline = now + 1/fps`
    会把每次溢出的亚毫秒全部累积成漂移（实测 29.1~29.4fps），而消息里 fps=30：
    Godot 按 30fps 消费、服务端只产 29.x → 客户端缓冲持续缓慢抽干，真机上就是
    隔一阵子卡一下/瞬移一下（配合客户端变速播放彻底消除）。
    """
    global _session
    try:
        await asyncio.to_thread(_load_once)
    except Exception as error:
        log(f"mb api: load failed, motion disabled ({type(error).__name__}: {error})", "ERROR")
        return

    loop = asyncio.get_running_loop()
    next_time = loop.time()
    stat_t = next_time
    stat_n = 0
    with wp.ScopedStream(_world.engine.stream):
        while True:
            if not _state["enabled"]:
                if _session is not None and _session.capture["t"]:
                    await asyncio.to_thread(_session.save_capture, CAPTURE_PATH)
                    await _send_json({"type": "motion_stop"})
                _session = None
                _state["capture_frames"] = 0
                next_time = loop.time()
                await asyncio.sleep(1.0)
                continue
            if _session is None:
                _session = _Session(_world)
                _session.start()
                log("mb api: session started (idle at origin, facing +X, "
                    "motion_id=%d)" % _session.motion_id, "INFO")
                next_time = loop.time()
            pending = None
            with _lock:
                pending, globals()["_pending_behavior"] = _pending_behavior, None
            if pending is not None:
                try:
                    _session.apply_behavior(pending)
                except (ValueError, TypeError) as error:
                    log(f"mb api: bad behavior {pending} ({error})", "WARNING")
            try:
                batch = _session.tick(1.0 / SEND_FPS)
            except Exception as error:
                log(f"mb api: tick error ({type(error).__name__}: {error})", "ERROR", save=False)
                _session = None   # 下轮重开会话，不带坏状态续写
                next_time = loop.time()
                await asyncio.sleep(1.0)
                continue
            if batch is not None:
                await _send_json(batch)
            stat_n += 1
            now = loop.time()
            if now - stat_t >= 3.0:
                fps = stat_n / (now - stat_t)
                _state["tick_fps"] = round(fps, 2)
                _state["outbox"] = len(_session._outbox)
                if fps < 26.0:
                    log(f"mb api: tick rate low ({fps:.1f} fps < {SEND_FPS:.0f})，"
                        "动作会拖慢/卡顿（检查是不是重复启动多个服务/GPU 被占）",
                        "WARNING", save=False)
                stat_t, stat_n = now, 0
            next_time += 1.0 / SEND_FPS
            delay = next_time - now
            if delay > 0.0:
                await asyncio.sleep(delay)
            elif delay < -1.0:
                next_time = now   # 落后超过 1s：放弃追赶，重新对齐（避免突发生成风暴）


# ---------------------------------------------------------------- HTTP API ----

class _Handler(BaseHTTPRequestHandler):
    """简单字典状态跨线程读写（GIL 下原子）；行为请求经 _pending_behavior 交循环线程。"""

    def log_message(self, fmt, *args):
        pass  # 安静模式

    def do_GET(self):
        if self.path == "/status":
            self._json(200, dict(_state))
        else:
            self._json(404, {"error": "not found"})

    def do_POST(self):
        global _pending_behavior
        try:
            length = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(length)) if length else {}
        except ValueError:
            self._json(400, {"error": "bad json"})
            return
        if not isinstance(body, dict):
            body = {}
        if self.path == "/start":
            _state["enabled"] = True
            self._json(200, {"ok": True})
        elif self.path == "/stop":
            _state["enabled"] = False
            self._json(200, {"ok": True})
        elif self.path == "/behavior":
            if not _state["ready"]:
                self._json(503, {"error": "engine not ready"})
                return
            with _lock:
                _pending_behavior = body
            self._json(200, {"ok": True})
        elif self.path == "/save_capture":
            session = _session
            if session is None:
                self._json(409, {"error": "no active session"})
                return
            frames = session.save_capture(CAPTURE_PATH)
            self._json(200, {"ok": True, "frames": frames, "path": CAPTURE_PATH})
        else:
            self._json(404, {"error": "not found"})

    def _json(self, code, obj):
        data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class _HttpServer(ThreadingHTTPServer):
    """独占端口：Windows 的 SO_REUSEADDR 允许第二个进程偷偷绑同一端口（实测
    曾同时跑两份服务，两份的 motion_id 都从 1 开始、帧序列互相插队，客户端
    姿态每批瞬跳一次）。allow_reuse_address=False 让重复启动直接报错。"""
    allow_reuse_address = False
    daemon_threads = True


def _start_http() -> ThreadingHTTPServer:
    try:
        server = _HttpServer((API_HOST, API_PORT), _Handler)
    except OSError as error:
        log(f"mb api: 端口 {API_PORT} 已被占用（是不是已经有一份 motionbrick 服务在跑？）"
            f" ({error})", "ERROR")
        raise SystemExit(1) from error
    thread = threading.Thread(target=server.serve_forever, daemon=True,
                              name="mb-api-http")
    thread.start()
    return server


async def main() -> None:
    global RELAY_URL
    sys.stdout.reconfigure(line_buffering=True)
    if sys.platform == "win32":
        try:
            import ctypes
            # Windows 默认睡眠粒度 15.6ms，会把 30Hz 节拍拖到 ~20Hz（实测）；提到 1ms
            ctypes.windll.winmm.timeBeginPeriod(1)
        except Exception:
            pass
    _relay_cfg = load_config()["relay"]
    host = str(_relay_cfg["host"])
    if host in ("0.0.0.0", "", "::"):
        host = "127.0.0.1"
    RELAY_URL = f"ws://{host}:{_relay_cfg['port']}/control"
    server = _start_http()
    print(f"mb api: http://{API_HOST}:{API_PORT} (relay={RELAY_URL}, "
          f"engine loads in background)")
    try:
        await asyncio.gather(_control_link(), _service_loop())
    finally:
        server.shutdown()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        print("mb api: bye")



