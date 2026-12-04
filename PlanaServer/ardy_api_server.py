"""ARDY 实时动作生成独立 HTTP API 服务器（SOMA 直发版）。

背景：原实现（relay/ardy_motion.py 旧版）把 ARDY core 模型 + LLM2Vec 编码器加载进
中继服务器进程，8B 编码器常驻几十 GB 内存、模型加载 ~55s 且与传感器转发抢 GPU/线程。
本文件把整套生成管线搬进独立进程，server.py 进程内只留 relay/ardy_motion.py 这个
HTTP 薄客户端（接口签名不变，ai_main 无感知）。

职责：
  1. 后台线程加载 ARDY SOMA 模型 + 本地 LLM2Vec 文本编码器（ARDY 仓库教程 §3.2/§5.1）；
  2. 自回归循环生成动作窗（每窗 2s / 60 帧，§5.3），按墙钟对齐节奏；
  3. 作为 /control 客户端接入中继服务器（server.py），把每帧 23 驱动骨
     "T-pose→当前"世界增量 + 根位移 + 踝位置的 JSON 以 set_soma_frames 广播给
     Godot（godot_ar/ardy_motion_client.gd 消费）。SOMA 模型输出的 77 全局旋转
     本身就是 delta（identity 局部=标准 T-pose，实证见 _ardy_soma_probe.py），
     按 SOMA_DRIVE_NAMES 抽取即可；
  4. HTTP API（默认 127.0.0.1:8766）：
       GET  /status                     -> {"ready":bool,"enabled":bool,"prompt":str,
                                           "relay":bool,"godot":bool,"offline":{...}}
       POST /start                      -> 开始生成（幂等）
       POST /stop                       -> 停止生成并通知 Godot 回 rest
       POST /prompt  {"prompt": "..."}  -> 切换动作语义（英文，下一窗生效）
       POST /navigate {"dx","dz"}       -> Root2D 约束走到目标点（长轮询）
       POST /generate_offline           -> 离线生成一个 SOMA delta npz（异步任务）
            {"prompt":str, "duration":秒, "output":npz 路径|null,
             "continue_from":已有 npz 路径|null, "history_frames":int|null,
             "seed":int|null}
            -> {"ok","job","path","frames"(新增),"history"(续接历史帧),"fps"}
       GET  /generate_offline/status    -> 最近一次离线任务的进度/结果
       POST /generate_offline/cancel    -> 取消正在跑的离线任务（不落盘）

用法（与 server.py 分开的终端 / 进程）：
    python ardy_api_server.py
配置（configs/config.json 的 ardy 段，relay/config_util.py 加载）：
    home        ardy 仓库路径（相对 PlanaServer；默认 third_party/ardy）
    model       模型昵称（默认 "soma" → ARDY-SOMA-RP-30FPS-Horizon60）
    api_host    HTTP 监听地址（默认 127.0.0.1）
    api_port    HTTP 端口（默认 8766）
    （/control 中继地址按 relay.port 推导；idle/talk prompt 同段配置）

Godot 在线检测：中继服务器在 /control 客户端接入/断开时广播 control_presence，
本服务收到后更新 godot 标志；无 Godot 时暂停生成省 GPU（恢复后开新动作会话）。
"""

import asyncio
import json
import math
import os
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import websockets

from relay.config_util import load_config, resolve_config_path
from relay.log_util import log

_ardy_cfg = load_config()["ardy"]
ARDY_HOME = str(resolve_config_path(_ardy_cfg.get("home"), "third_party/ardy"))
API_HOST = str(_ardy_cfg.get("api_host", "127.0.0.1"))
API_PORT = int(_ardy_cfg.get("api_port", 8766))
_relay_host = str(load_config()["relay"]["host"])
if _relay_host in ("0.0.0.0", "", "::"):
    _relay_host = "127.0.0.1"
RELAY_URL = f"ws://{_relay_host}:{load_config()['relay']['port']}/control"

IDLE_PROMPT = str(_ardy_cfg.get(
    "idle_prompt",
    "standing idle, relaxed and cute, subtle weight shifts, breathing softly, "
    "occasionally tilts head and sways gently"))
TALK_PROMPT = str(_ardy_cfg.get(
    "talk_prompt",
    "talking cheerfully with lively hand gestures, friendly and expressive body language"))

MODEL_NAME = str(_ardy_cfg.get("model", "soma"))
DIFFUSION_STEPS = 10     # 每个自回归窗的去噪步数（≤ num_base_steps；SOMA=10）
HISTORY_FRAMES = 160     # 自回归 history 裁剪（必须为 num_frames_per_token 整倍数）
MAX_BUFFER_FRAMES = 240  # 归一化特征缓冲上限（history 160 + horizon 60 + 余量）

# CFG 权重必须是 **(文本, 约束)** 二元组：SOMA 模型 config 是 cfg_type=separated，
# 只给一个 float 时 ardy_model.denoising_step 把约束权重设成 0（w_cstr=0），
# 所有 Root2D/FullBody 约束就**完全不起作用**——模型只按 prompt 自然走（实测
# 每个 2s 窗固定走 ~1.5m、横向目标完全不转向，nav 永远超时冲出房间）。
# 官方 generate.py 默认 [2.0, 2.0]，export_onnx 用 (3.5, 1.5)。
CFG_TEXT_WEIGHT = float(_ardy_cfg.get("cfg_text_weight", 2.0))
CFG_CSTR_WEIGHT = float(_ardy_cfg.get("cfg_cstr_weight", 2.0))

# ---- 导航会话（/navigate）：Root2D 约束走到局部目标点（实测见 _test_ardy_speed.py）----
NAV_PROMPT = "a cute girl walking forward at a steady pace"
NAV_ARRIVE_M = 0.35      # 到达判定：模型 root 与目标点的水平距离（米）
NAV_TRUNC_M = 0.6        # 最近经过点在这个范围内就截断（宁可停在目标附近也别冲过去）
NAV_PATH_SPEED_MPS = 1.2  # 约束路径的推进速度（米/秒，SOMA 自然步速同量级）
NAV_TIMEOUT_SEC = 14.0   # 导航超时（目标过远/卡住）
NAV_MAX_TRAVEL_M = 2.6   # 单次导航累计位移上限（小房间保护：绝不允许走丢）
NAV_MAX_OVERSHOOT_M = 0.5  # 允许越过目标点的余量
NAV_HTTP_WAIT_SEC = 45.0 # /navigate 长轮询等待上限（> NAV_TIMEOUT_SEC + 加载余量）

# 生成暂停的原因码（仅日志用）
REASON_DISABLED = "disabled"
REASON_NO_RELAY = "no-relay"
REASON_NO_GODOT = "no-godot"
REASON_NAV = "navigating"
REASON_OFFLINE = "offline-generating"

_cfg = {
    "running": True,      # 进程生命周期（收到 /stop 请求只是停生成，不退出）
    "enabled": True,      # 生成开关。默认开：无 relay/Godot 时本来就不会生成，
                          # /stop 仍可暂停（npz 回放用）。曾经默认 False +
                          # relay 侧只在启动时重试 /start 2 分钟 => ardy 服务
                          # 后启动时没人再 /start，LLM 点了动作也不生成。
    "godot": False,       # /control 总线上除本服务外还有客户端（Godot 在线）
    "prompt": IDLE_PROMPT,
    "nav": None,          # 活动导航：{"dx","dz","prompt_after","event","result"}
}
_lock = threading.Lock()
_state = {"model": None, "encoder": None,
          "fps": 30.0, "names": [], "ready": False}
_emb_cache = {}           # prompt -> (feat, lens)（进程内缓存；张量在 CPU）
_motion_seq = 0           # motion_id 计数器（每次从零重开生成时 +1）
_loop = None              # asyncio 事件循环（HTTP 线程桥接用）
_ws = None                 # 当前的 /control 连接（None = 未接入中继）


# ---------------------------------------------------------------- 模型与生成 ----

def _load_once() -> None:
    """加载本地编码器与 core 模型（阻塞，跑在后台线程；详见教程 §3.2/§5.1）。"""
    if _state["ready"]:
        return
    os.environ.setdefault("HF_HUB_OFFLINE", "1")   # 权重已全部本地化，禁网最稳
    os.environ.setdefault("TOKENIZERS_PARALLELISM", "false")
    if ARDY_HOME not in sys.path:
        sys.path.insert(0, ARDY_HOME)
    from ardy.model import load_model              # type: ignore[import]
    from ardy.tools import seed_everything         # type: ignore[import]
    from local_encoder import LocalLLM2VecEncoder  # type: ignore[import]

    seed_everything(0)
    # 编码器必须留 CPU：8B bf16 实占 15GB 超过 12GB 显存，Windows WDDM 统一内存
    # 会"假装装下"（不报 OOM）但 denoiser 慢 30 倍（热窗 5.05s vs 2s 预算，
    # RTF=2.52 追不上播放）；CPU 版 0.17s/窗（RTF=0.09）。实测见 _test_ardy_speed.py。
    encoder = LocalLLM2VecEncoder(device="cpu")
    model = load_model(MODEL_NAME, device="cuda:0", text_encoder=encoder)
    _state["model"] = model
    _state["encoder"] = encoder
    _state["fps"] = float(model.motion_rep.fps)
    # names 用 77 骨序（SOMA 模型是 30 骨，output_to_SOMASkeleton77 扩展后广播）
    _skel = model.motion_rep.skeleton
    if hasattr(_skel, "somaskel77"):
        _state["names"] = list(_skel.somaskel77.bone_order_names)
    else:
        _state["names"] = list(_skel.bone_order_names)
    _state["ready"] = True
    log(
        f"ardy api: model ready (model={MODEL_NAME}, fps={_state['fps']}, "
        f"joints={len(_state['names'])})",
        "INFO")
    # 预编码导航 prompt（8B 编码器 CPU 一条 ~2s）：不预热的话进程刚起时第一次
    # "走到门口" 要干等 5s 才起步。失败不影响服务（首次用到时再编码）。
    try:
        _encode(NAV_PROMPT)
    except Exception as error:
        log(f"ardy api: nav prompt preload skipped ({type(error).__name__})",
            "WARNING", save=False)


def _encode(prompt: str):
    """prompt -> (feat, lens)，进程内缓存。CPU 编码约 4s/条（首次）。"""
    if prompt in _emb_cache:
        return _emb_cache[prompt]
    feat, lens = _state["encoder"]([prompt])
    _emb_cache[prompt] = (feat, lens)
    return feat, lens


def _generate_window(motion_tensor, constraints=None, prompt=None):
    """执行一个自回归步。返回 (new_frames_dict, motion_tensor_after)。

    motion_tensor 是归一化特征缓冲（教程 §5.3：history 必须传归一化特征而非关节）。
    constraints: (observed_motion, motion_mask) 或 None——导航窗的 Root2D 约束
    （帧索引必须留 CPU，历史段由本函数清零）。prompt: 覆盖当前配置的生成语义。
    """
    import torch

    model = _state["model"]
    horizon = model.gen_horizon_len
    if prompt is None:
        with _lock:
            prompt = _cfg["prompt"]
    feat, lens = _encode(prompt)
    text_feat = feat.to(model.device)
    text_pad_mask = torch.tensor([lens], device=model.device) > 0
    device = model.device
    obs = mask = None
    if constraints is not None:
        obs, mask = constraints

    if motion_tensor is None:
        samples = model.autoregressive_step(
            num_frames=horizon,
            num_denoising_steps=DIFFUSION_STEPS,
            cfg_weight=(CFG_TEXT_WEIGHT, CFG_CSTR_WEIGHT),
            motion_mask=mask, observed_motion=obs,
            text_feat=text_feat, text_pad_mask=text_pad_mask,
            init_history_sequence=None,
            init_global_translation=torch.zeros(1, 3, device=device),
            init_first_heading_angle=torch.zeros(1, device=device),
        )
        new = samples
        motion_tensor = samples
    else:
        # history 长度按缓冲实际帧数截取（首窗后只有 horizon 帧，未攒满 HISTORY_FRAMES），
        # 返回值前 hist_len 帧是 history 回显，新帧从该偏移开始
        hist_len = min(motion_tensor.shape[1], HISTORY_FRAMES)
        if mask is not None:
            # 历史段清零（demo 惯例）：history 已生成，不再受约束
            mask = mask.clone()
            obs = obs.clone()
            mask[:, :hist_len] = 0.0
            obs[:, :hist_len] = 0.0
        samples = model.autoregressive_step(
            num_frames=hist_len + horizon,
            num_denoising_steps=DIFFUSION_STEPS,
            cfg_weight=(CFG_TEXT_WEIGHT, CFG_CSTR_WEIGHT),
            motion_mask=mask, observed_motion=obs,
            text_feat=text_feat, text_pad_mask=text_pad_mask,
            init_history_sequence=motion_tensor[:, -hist_len:],
        )
        new = samples[:, hist_len:]
        motion_tensor = torch.cat([motion_tensor, new], dim=1)[
            :, -MAX_BUFFER_FRAMES:]

    out = model.motion_rep.inverse(new, is_normalized=True)
    # SOMA 模型是 30 骨输出：按官方路径扩到 77 骨（手部 relaxed rest pose 补齐 +
    # 重跑 FK），后续按 somaskel77 骨序抽取 23 驱动骨
    _skel = model.motion_rep.skeleton
    if hasattr(_skel, "output_to_SOMASkeleton77"):
        out = _skel.output_to_SOMASkeleton77(out)
    out = {k: v[0].detach().to("cpu").numpy() for k, v in out.items()
           if hasattr(v, "shape")}
    return out, motion_tensor


def _nav_path(cur_xz, target_xz, n_new, fps, frame_offset, heading=None):
    """导航窗的 Root2D**整段路径**约束（而不是只有窗尾一个点）。

    实测（_test_ardy_speed.py Phase 3 + _tmp_nav_harness.py）：只给窗尾一个
    waypoint 时模型会按自己的自然步速走完整个窗（约 1.5~2m），根本不理会
    0.9m 的牵引点——小房间里第一窗就冲出房间、后面每窗都在"往回拉"但历史
    仍让它前进，err 越来越大直到超时。

    这里给新段的**每一帧**一个目标 root（沿 cur→target 直线匀速推进，到点后
    保持原地），等价于把"走到哪、什么时候停"写进约束。**还要同时给
    global_root_heading**：只约束位置时模型不会转向，永远沿会话初始朝向 +Z
    走（实测斜前方目标 (0.5,0.5) 走出 (0,2.2)，x 几乎不动）——这是 go_to
    一直超时的真正原因。heading 用 ardy 约定：0=+Z，pi/2=+X，即
    atan2(dx, dz)。

    坐标是 ardy 会话局部系（米，root 从会话原点出发）。
    frame_offset = 本窗新段在整窗里的起始帧号（首窗 0，带历史时 hist_len）。
    帧索引留 CPU（FullBody/Root2D 内部与 CPU arange 组合，实测见 _test_ardy_speed.py）。
    """
    import torch

    from ardy.constraints import Root2DConstraintSet

    rx = target_xz[0] - cur_xz[0]
    rz = target_xz[1] - cur_xz[1]
    dist = math.hypot(rx, rz)
    ux, uz = (rx / dist, rz / dist) if dist > 1e-6 else (0.0, 0.0)
    points = []
    for j in range(n_new):
        travel = min(dist, NAV_PATH_SPEED_MPS * (j + 1) / fps)
        points.append([cur_xz[0] + ux * travel, cur_xz[1] + uz * travel])
    model = _state["model"]
    frame_indices = torch.arange(frame_offset, frame_offset + n_new,
                                 dtype=torch.long)
    heading_t = None
    if heading is not None:
        heading_t = torch.tensor([float(heading)] * n_new,
                                 dtype=torch.float32, device=model.device)
    lst = [Root2DConstraintSet(
        model.motion_rep.skeleton,
        frame_indices=frame_indices,
        root_2d=torch.tensor(points, dtype=torch.float32,
                             device=model.device),
        global_root_heading=heading_t)]
    total = frame_offset + n_new
    return model.motion_rep.create_conditions_from_constraints_batched(
        lst, torch.tensor([total]), True, model.device)


def _frame_payload(motion_id: int, start_idx: int, out: dict,
                   limit: int | None = None) -> dict:
    """把一个窗口的解码结果打包成 Godot set_soma_frames 协议（无 batch 维）。

    SOMA 模型输出的 77 全局旋转本身就是 23 驱动骨的"T-pose→当前"世界增量
    （identity 局部=标准 T-pose，实证 _ardy_soma_probe.py），按 SOMA_DRIVE_NAMES
    抽取。q: 每帧 23×4 [x,y,z,w]；root: 每帧 [x,y,z]（米，Y 上，世界系）；
    feet: 踝世界坐标（SOMA posed_joints，LeftFoot/RightFoot 按骨名查序）。

    limit: 只发前 limit 帧（导航在目标点截断用——模型每个 2s 窗会自然走
    1.5m 左右，短距离必须只播到目标那一帧，剩下的丢掉，否则一步跨出房间）。
    """
    import numpy as _np

    from soma_frames import SOMA_DRIVE_NAMES, drive_deltas_from_yup_globals

    G = out["global_rot_mats"]      # [T, 77, 3, 3]（somaskel77 骨序）
    root = out["root_positions"]    # [T, 3]
    joints = out["posed_joints"]    # [T, 77, 3]
    names = _state["names"]
    deltas = drive_deltas_from_yup_globals(G, names)   # [T, 23, 4] xyzw
    i_lf = names.index("LeftFoot")
    i_rf = names.index("RightFoot")

    frames = []
    n = deltas.shape[0] if limit is None else max(1, min(deltas.shape[0], limit))
    for i in range(n):
        frames.append({
            "t": start_idx + i,
            "root": [round(float(v), 4) for v in root[i]],
            # 脚踝世界坐标（米）：Godot 端两骨 IK 用，保证脚贴地/迈步精确
            "feet": [[round(float(v), 4) for v in joints[i][i_lf]],
                     [round(float(v), 4) for v in joints[i][i_rf]]],
            "q": [round(float(v), 5) for v in deltas[i].reshape(-1)],
        })
    return {
        "type": "set_soma_frames",
        "motion_id": motion_id,
        "fps": _state["fps"],
        "pace": "adaptive",
        "start": start_idx,
        "names": list(SOMA_DRIVE_NAMES),
        "frames": frames,
    }


# ---------------------------------------------------------------- 离线生成 ----
# /generate_offline：原来 generate_motion_offline.py 的整条生成管线搬进服务端。
# 脚本退化成纯 HTTP 客户端（不再 import torch、不再自己加载模型），但效果不变：
# 还是同一个 _generate_window 自回归栈、同样的 CFG 权重/扩散步数/窗口节拍，
# 输出还是 soma_frames.save_delta_npz 格式（Godot load_npz_loop 直接播）。
#
# 续接（continue_from）：读入已有 npz，把它的帧还原成归一化特征缓冲当自回归
# history（与在线生成 _service_loop 的 motion_tensor 完全同语义，模型并不知道
# 这段是"以前的动作"），新帧接在它后面，输出 = 原动作全部帧 + 新生成帧——
# 所以能从一段短动作继续滚出更长的动作文件。
# 注意：history 必须裁到 num_frames_per_token 的整倍数（模型按 token 切块），
# 且只取最后 OFFLINE_HISTORY_FRAMES 帧（与在线一致，长文件不爆显存）。

OFFLINE_HISTORY_FRAMES = HISTORY_FRAMES   # 续接时喂给模型的历史帧上限
OFFLINE_DEFAULT_DURATION = 4.0            # 没给 duration 时的默认新增长度（秒）
OFFLINE_POLL_HINT = "GET /generate_offline/status 查进度"
MOTIONS_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "motions")

_offline = {
    "job": 0,             # 最近一次任务 id（0 = 从未跑过）
    "active": False,      # 正在生成（服务端此时暂停在线生成，独占模型）
    "done": False,        # 最近一次任务已结束
    "ok": False,          # 最近一次任务是否成功
    "cancel": False,      # 取消请求（worker 每次窗口前检查）
    "cancelled": False,   # 最近一次任务是否被 /generate_offline/cancel 取消
    "error": "",          # 失败原因（ok=False 时）
    "prompt": "",         # 生成用 prompt
    "path": "",           # 输出 npz 路径
    "source": "",         # 续接来源 npz（空 = 从零生成）
    "frames": 0,          # 本次新增已生成帧数（进度）
    "total": 0,           # 本次新增目标帧数
    "history": 0,         # 续接时实际喂给模型的历史帧数
    "saved_frames": 0,    # 落盘 npz 的总帧数（续接时 = 历史 + 新增）
    "fps": 0.0,           # 本次任务用的帧率（模型 motion_rep.fps）
    "started": 0.0,
    "elapsed": 0.0,
}
_offline_lock = threading.Lock()   # 保护 _offline 的整块读取/写入


class _OfflineCancelled(RuntimeError):
    """离线任务被 /generate_offline/cancel 取消（不落盘）。"""


def _offline_update(job: int, **fields) -> None:
    """只在 job 仍是当前任务时更新进度（旧任务收尾不覆盖新任务状态）。"""
    with _offline_lock:
        if int(_offline["job"]) != int(job):
            return
        _offline.update(fields)


def _offline_snapshot() -> dict:
    """当前（或最近一次）离线任务的一致快照。"""
    with _offline_lock:
        return dict(_offline)


def _npz_arrays(path: str) -> dict:
    """读 SOMA delta npz -> {键: numpy 数组}（rot_deltas/root_positions/feet/…）。"""
    import numpy as np

    if not os.path.isfile(path):
        raise FileNotFoundError(path)
    with np.load(path, allow_pickle=False) as data:
        return {name: np.array(data[name]) for name in data.files}


def _npz_scalar(arrays: dict, key: str, default: float) -> float:
    """取 npz 里的标量（fps/text 之类 0 维数组）；缺失/异常回退默认值。"""
    value = arrays.get(key)
    if value is None:
        return float(default)
    try:
        return float(value.reshape(-1)[0])
    except (AttributeError, IndexError, TypeError, ValueError):
        return float(default)


def _planned_history(total_frames: int, history_frames: int, unit: int) -> int:
    """按 _history_tensor 的规则估算实际会用到的历史帧数（回报/日志用）。"""
    limit = int(history_frames) if int(history_frames or 0) > 0 \
        else OFFLINE_HISTORY_FRAMES
    hist = max(unit, min(int(total_frames), max(limit, unit)) // unit * unit)
    return min(hist, max(int(total_frames), unit))


def _globals_from_drives(deltas, names, frames: int):
    """23 驱动骨 delta（本身即"T-pose→当前"全局旋转）-> 77 骨全局旋转 [T,77,3,3]。

    只有旧 npz（姿势编辑器保存/裁剪出来的文件没有 global_rot_mats）才走这里。
    驱动骨的父骨也全是驱动骨（脊柱/四肢），所以它们的全局旋转增量是精确的；
    眼/颚/手指末端这些不在驱动骨表里的骨继承父骨（局部单位阵），只影响最后的
    77 关节可视化，不影响喂给模型的 30 骨局部旋转。
    """
    import numpy as np

    from soma_frames import SOMA_DRIVE_NAMES, quat_to_mat

    deltas = np.asarray(deltas, dtype=np.float64)
    skel77 = _state["model"].motion_rep.skeleton.somaskel77
    parents = [int(p) for p in skel77.joint_parents.tolist()]
    out = np.zeros((frames, len(names), 3, 3), dtype=np.float64)
    drive_at = {name: i for i, name in enumerate(SOMA_DRIVE_NAMES)}
    eye = np.eye(3)
    for i, name in enumerate(names):
        parent = parents[i]
        if name in drive_at:
            quats = deltas[:, drive_at[name]]
            for t in range(frames):
                out[t, i] = quat_to_mat(quats[t])
        elif 0 <= parent < len(names):
            out[:, i] = out[:, parent]
        else:
            out[:, i] = eye
    return out


def _features_from_arrays(arrays: dict):
    """SOMA delta 数组 -> 归一化特征缓冲 [1,T,dim]（自回归 history，CPU/GPU 由模型定）。

    还原链：77 全局旋转 → 局部旋转 77 → 取模型 30 骨子集 → motion_rep 编码成
    归一化特征（root/朝向/关节位置/速度/脚接触都由 motion_rep 现算，与在线生成
    的 motion_tensor 同源）。缺 global_rot_mats 时用 23 驱动骨 delta 重建。
    """
    import numpy as np
    import torch

    from ardy.skeleton.transforms import global_rots_to_local_rots

    model = _state["model"]
    rep = model.motion_rep
    skel30 = rep.skeleton
    names = _state["names"]
    root = np.asarray(arrays["root_positions"], dtype=np.float32)
    if root.ndim != 2 or root.shape[1] != 3:
        raise ValueError(f"root_positions 形状异常: {root.shape}")
    frames = int(root.shape[0])
    if frames < 1:
        raise ValueError("npz 里没有帧")
    deltas = np.asarray(arrays["rot_deltas"], dtype=np.float64)
    if deltas.ndim != 3 or deltas.shape[0] != frames or deltas.shape[-1] != 4:
        raise ValueError(f"rot_deltas 形状异常: {deltas.shape}（期望 [T,23,4]）")
    grot = arrays.get("global_rot_mats")
    if grot is not None and np.asarray(grot).shape == (frames, len(names), 3, 3):
        g77 = np.asarray(grot, dtype=np.float32)
    else:
        g77 = _globals_from_drives(deltas, names, frames).astype(np.float32)
    # 77 全局旋转 -> 30 骨全局旋转 -> **按 30 骨自己的层级**反解局部旋转。
    # 不能先按 77 骨层级反解再取子集：两者层级不完全一样（如 ThumbEnd/MiddleEnd
    # 在 77 里挂 Thumb3/Middle4、在 30 里直接挂 Hand），那样这几根手骨的局部旋转
    # 会差一整个松手姿势的旋转（实测 max |Δ| ≈ 0.96），喂给模型的 6D 旋转通道就
    # 不精确了。驱动骨两套层级一致，所以机器人/躯干无论如何都是精确的。
    slice30 = skel30.get_skel_slice(skel30.somaskel77)
    with torch.no_grad():
        g30 = torch.from_numpy(g77[:, slice30])
        local30 = global_rots_to_local_rots(g30, skel30).to(model.device)
        root_t = torch.from_numpy(root).to(model.device)
        # motion_rep 只接受带 batch 维的输入（[1,T,30,3,3] + [1,T,3]）
        feats = rep(local30.unsqueeze(0), root_t.unsqueeze(0), to_normalize=True)
    return feats.float().contiguous()


def _history_tensor(arrays: dict, history_frames: int = 0):
    """npz 数组 -> 续接用 history 缓冲 [1,hist,dim]（hist 为 token 单元的整倍数）。"""
    import torch

    model = _state["model"]
    unit = max(1, int(getattr(model, "num_frames_per_token", 4)))
    feats = _features_from_arrays(arrays)
    total = int(feats.shape[1])
    if total < unit:
        # 帧数不足一个 token 块（单帧姿势 npz）：复制首帧补齐，模型照样能续
        pad = feats[:, :1].repeat(1, unit - total, 1)
        return torch.cat([pad, feats], dim=1).contiguous()
    limit = int(history_frames) if int(history_frames or 0) > 0 \
        else OFFLINE_HISTORY_FRAMES
    hist = max(unit, min(total, max(limit, unit)) // unit * unit)
    return feats[:, total - hist:].contiguous()


def _concat_frames(first, second, first_frames: int, second_frames: int):
    """按帧拼接可选数组：缺键/形状不符/帧数不齐一律丢弃该键。

    宁可少一个可视化数组（Godot 只认 rot_deltas/root/feet/fps），也绝不能写出
    长度对不齐的 npz——那会让播放端缓存一半帧错位。
    """
    import numpy as np

    if first is None or second is None:
        return None
    first = np.asarray(first)
    second = np.asarray(second)
    if first.ndim != second.ndim or first.shape[1:] != second.shape[1:]:
        return None
    if int(first.shape[0]) != int(first_frames) \
            or int(second.shape[0]) != int(second_frames):
        return None
    return np.concatenate([first, second], axis=0)


def _offline_generate(job: int, prompt: str, num_frames: int, output_path: str,
                      source_arrays: dict | None, history_frames: int,
                      seed: int | None) -> None:
    """跑完整离线生成并落盘（后台线程；进度写 _offline，HTTP 线程读）。"""
    import numpy as np

    from soma_frames import drive_deltas_from_yup_globals, save_delta_npz

    names77 = _state["names"]
    fps = float(_state["fps"])
    started = time.time()
    history = 0
    try:
        if seed is not None:
            from ardy.tools import seed_everything      # type: ignore[import]
            seed_everything(int(seed))
        motion_tensor = None
        if source_arrays is not None:
            motion_tensor = _history_tensor(source_arrays, history_frames)
            history = int(motion_tensor.shape[1])
            _offline_update(job, history=history)
            log(f"ardy api: offline generate continues from "
                f"{_offline['source']} (history={history} frames)", "INFO")
        chunks = []
        got = 0
        while got < num_frames:
            if _offline["cancel"]:
                raise _OfflineCancelled()
            # 与在线生成同一窗函数：prompt 显式传入，不动 _cfg（不干扰在线会话）
            out, motion_tensor = _generate_window(motion_tensor, None, prompt)
            chunks.append(out)
            got += int(len(out["root_positions"]))
            _offline_update(job, frames=min(got, num_frames))
            print(f"ardy api: offline generate {min(got, num_frames)}/{num_frames} "
                  f"frames", flush=True)

        merged = {k: np.concatenate([c[k] for c in chunks], axis=0)[:num_frames]
                  for k in chunks[0]}
        deltas = drive_deltas_from_yup_globals(merged["global_rot_mats"], names77)
        i_lf = names77.index("LeftFoot")
        i_rf = names77.index("RightFoot")
        feet = np.stack([merged["posed_joints"][:, i_lf],
                         merged["posed_joints"][:, i_rf]], axis=1)
        roots = merged["root_positions"]
        posed = merged["posed_joints"]
        grot = merged["global_rot_mats"]
        if source_arrays is not None:
            # 输出 = 原动作全部帧 + 新生成帧（"在某个 npz 上继续延长"）
            src_frames = int(np.asarray(source_arrays["rot_deltas"]).shape[0])
            deltas = _concat_frames(source_arrays["rot_deltas"], deltas,
                                    src_frames, num_frames)
            roots = _concat_frames(source_arrays["root_positions"], roots,
                                   src_frames, num_frames)
            feet = _concat_frames(source_arrays.get("feet"), feet,
                                  src_frames, num_frames)
            posed = _concat_frames(source_arrays.get("posed_joints"), posed,
                                   src_frames, num_frames)
            grot = _concat_frames(source_arrays.get("global_rot_mats"), grot,
                                  src_frames, num_frames)
        folder = os.path.dirname(os.path.abspath(output_path))
        if folder:
            os.makedirs(folder, exist_ok=True)
        save_delta_npz(output_path, deltas, roots, fps, feet,
                       posed_joints=posed, global_rot_mats=grot, text=prompt)
        saved = int(np.asarray(deltas).shape[0])
        _offline_update(job, active=False, done=True, ok=True, error="",
                        path=output_path, saved_frames=saved,
                        elapsed=round(time.time() - started, 1))
        log(f"ardy api: offline generate saved {output_path} "
            f"({saved} frames = {history} 历史 + {num_frames} 新增 @ {fps:.0f}fps)",
            "INFO")
    except Exception as error:
        cancelled = isinstance(error, _OfflineCancelled)
        _offline_update(job, active=False, done=True, ok=False,
                        cancelled=cancelled,
                        error="cancelled" if cancelled
                        else f"{type(error).__name__}: {error}",
                        elapsed=round(time.time() - started, 1))
        if cancelled:
            log(f"ardy api: offline generate cancelled "
                f"({_offline['frames']}/{num_frames} frames)", "INFO")
        else:
            log(f"ardy api: offline generate failed ({type(error).__name__}: "
                f"{error})", "ERROR", save=False)


def _offline_start(prompt: str, num_frames: int, output_path: str,
                   source_arrays: dict | None, source_path: str,
                   history_frames: int, seed: int | None, fps: float) -> int:
    """登记任务并起后台线程；返回 job id（已有任务在跑时返回 -1）。"""
    with _offline_lock:
        if _offline["active"]:
            return -1
        job = int(_offline["job"]) + 1
        _offline.update({
            "job": job, "active": True, "done": False, "ok": False,
            "cancel": False, "cancelled": False, "error": "", "prompt": prompt,
            "path": output_path, "source": source_path,
            "frames": 0, "total": num_frames, "history": 0, "saved_frames": 0,
            "fps": float(fps), "started": time.time(), "elapsed": 0.0,
        })
    threading.Thread(
        target=_offline_generate, name=f"ardy-offline-{job}", daemon=True,
        args=(job, prompt, num_frames, output_path, source_arrays,
              history_frames, seed),
    ).start()
    return job


def _offline_name(prompt: str) -> str:
    """prompt + 时间戳输出文件名（与旧 generate_motion_offline.py 命名一致）。"""
    slug = re.sub(r"[^\w]+", "_", prompt.lower()).strip("_")[:40]
    return os.path.join(
        MOTIONS_DIR,
        f"gen_{time.strftime('%Y%m%d_%H%M%S')}_{slug or 'motion'}.npz")


# ---------------------------------------------------------------- 事件循环任务 ----

async def _control_link() -> None:
    """作为客户端接入中继 /control 总线：断线自动重连；收 control_presence 更新 Godot 在线标志。"""
    global _ws
    while _cfg["running"]:
        was_linked = False
        try:
            async with websockets.connect(RELAY_URL, compression=None,
                                          max_size=64 * 1024 * 1024) as ws:
                _ws = ws
                was_linked = True
                log("ardy api: linked to relay /control", "INFO")
                async for message in ws:
                    # 只关心中继广播的在线数量；其他消息（表情结果等）忽略
                    try:
                        payload = json.loads(message)
                    except ValueError:
                        continue
                    if isinstance(payload, dict) and payload.get("type") == "control_presence":
                        _cfg["godot"] = int(payload.get("clients", 0)) >= 2
        except Exception:
            pass
        finally:
            _ws = None
            if was_linked:
                log("ardy api: relay link lost, retrying", "WARNING")
        await asyncio.sleep(2.0)
    log("ardy api: control link exited", "INFO")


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


async def _nav_loop() -> None:
    """导航会话：/navigate 请求后接管生成，Root2D 整段路径约束走到局部目标点。

    与 _service_loop 互斥（nav 活动时 service 以 REASON_NAV 暂停并清缓冲）；
    结束（到达/超时/stop）后恢复导航前的 prompt 并唤醒等待的 HTTP 请求。
    """
    global _motion_seq
    loop = asyncio.get_running_loop()
    while _cfg["running"]:
        nav = _cfg["nav"]
        if nav is None or _ws is None or not _cfg["godot"] \
                or _offline["active"]:
            # 离线生成占用模型时先不接管（/navigate 在 busy 时已被拒）
            await asyncio.sleep(0.2)
            continue
        dx, dz = float(nav["dx"]), float(nav["dz"])
        target = (dx, dz)
        dist_total = math.hypot(dx, dz)
        prompt_after = str(nav.get("prompt_after") or IDLE_PROMPT)
        log(f"ardy api: navigate -> local ({dx:+.2f},{dz:+.2f})m "
            f"(dist={dist_total:.2f}m)", "INFO")
        motion_tensor = None
        motion_id = None
        frame_cursor = 0
        ok = False
        reason = "timeout"
        started = loop.time()
        out_last = (0.0, 0.0)   # 上一窗解码的 root (x,z)；首窗从局部原点出发
        travel = 0.0            # 累计实际位移（小房间保护上限用）
        prev_err = dist_total
        best_err = dist_total
        windows = 0
        fps = _state["fps"]
        horizon = _state["model"].gen_horizon_len
        try:
            while _cfg["running"] and _cfg["nav"] is nav:
                if loop.time() - started > NAV_TIMEOUT_SEC:
                    reason = "timeout"
                    break
                hist = 0 if motion_tensor is None else \
                    min(motion_tensor.shape[1], HISTORY_FRAMES)
                # 整段路径 + 朝向约束：模型必须在窗内沿直线走到目标并停住，
                # 而不是按自己的步速冲过整个窗（旧实现滑行/瞬移的根因）；
                # 朝向也必须显式给（否则只沿 +Z 走，横向目标永远到不了）。
                heading = math.atan2(target[0] - out_last[0],
                                     target[1] - out_last[1])
                cons = _nav_path(out_last, target, horizon, fps, hist, heading)
                out, motion_tensor = await asyncio.to_thread(
                    _generate_window, motion_tensor, cons, NAV_PROMPT)
                if motion_id is None:
                    _motion_seq += 1
                    motion_id = _motion_seq
                    frame_cursor = 0
                roots = [(float(r[0]), float(r[2]))
                         for r in out["root_positions"]]
                # 目标点截断：整段路径约束会让模型在窗中途就精确到达目标并
                # 原地保持（实测误差 0.00~0.05m），没必要让客户端把后面 1s+
                # 的"原地踏步"也播完——只发到第一次到达目标的那一帧。截断后
                # 要等这批真的播完再切会话：客户端在新会话切换时会把当时显示
                # 的根位移烧进模型基础位置，播完才切才停得准（否则停在半路）。
                dists = [math.hypot(dx - x, dz - z) for x, z in roots]
                closest = min(dists)
                best_err = min(best_err, dists[-1], closest)
                cap = min(NAV_MAX_TRAVEL_M, dist_total + NAV_MAX_OVERSHOOT_M)
                # 逐帧累计路程：无论模型往哪走，超过上限就截断（小房间硬保护）
                cum = 0.0
                prev_xz = out_last
                cut_travel = None
                for i, (x, z) in enumerate(roots):
                    cum += math.hypot(x - prev_xz[0], z - prev_xz[1])
                    prev_xz = (x, z)
                    if travel + cum > cap:
                        cut_travel = i
                        break
                cut = None
                if closest <= NAV_TRUNC_M:
                    # 第一次"足够接近目标"的那一帧就截断（不是最后一个）——
                    # 到达后模型会原地保持到窗尾，没必要再让客户端播完整个 2s。
                    hit = closest + 0.05
                    for i, d in enumerate(dists):
                        if d <= hit:
                            cut = i + 1
                            break
                if cut_travel is not None:
                    cut = cut_travel if cut is None else min(cut, cut_travel)
                cut = None if cut is None else min(len(roots) - 1, cut)
                limit = None if cut is None else cut + 1
                payload = _frame_payload(motion_id, frame_cursor, out, limit)
                frame_cursor += len(payload["frames"])
                if not await _send_json(payload):
                    reason = "no-relay"
                    break
                end_xz = roots[len(payload["frames"]) - 1]
                travel += math.hypot(end_xz[0] - out_last[0],
                                     end_xz[1] - out_last[1])
                out_last = end_xz
                windows += 1
                err = math.hypot(dx - end_xz[0], dz - end_xz[1])
                log(f"ardy api: nav win{windows} hist={hist} "
                    f"end=({end_xz[0]:+.2f},{end_xz[1]:+.2f}) err={err:.2f}m "
                    f"closest={closest:.2f}m travel={travel:.2f}m"
                    + (f" cut={limit}/{len(roots)}" if limit else ""), "INFO")
                if cut is not None:
                    ok = err <= NAV_ARRIVE_M
                    reason = "arrived" if ok else "overrun"
                    # 客户端播放头落后最新帧约 TARGET_LEAD_FRAMES(15) 帧：
                    # 等到这批（含缓冲）真的播完再切会话；客户端在新会话切换
                    # 时会把当时显示的根位移烧进模型基础位置，播完才切才停得准。
                    await asyncio.sleep((limit + 24) / fps + 0.5)
                    break
                if travel > cap:
                    reason = "overrun"
                    break
                if windows >= 2 and err > prev_err - 0.05:
                    # 不再靠近（卡住/被历史推着走）：立刻停，绝不再跑一整窗
                    reason = "no-progress"
                    break
                prev_err = err
                # 与 service_loop 相同的开环节拍：每窗对齐 2s 墙钟
                await asyncio.sleep(
                    max(0.0, len(payload["frames"]) / fps))
        except Exception as error:
            reason = f"error:{type(error).__name__}"
            log(f"ardy api: navigate failed ({error})", "ERROR", save=False)
        # /stop 可能已经替我们写了 result（stopped）并唤醒了 HTTP：别覆盖
        if nav.get("result") is None:
            nav["result"] = {"ok": ok, "reason": reason,
                             "elapsed": round(loop.time() - started, 1),
                             "travel": round(travel, 2),
                             "best": round(best_err, 2)}
        with _lock:
            # 导航中到达的 /prompt 存在 nav["prompt_after"]：用最新的，别丢
            _cfg["prompt"] = str(nav.get("prompt_after") or prompt_after)
        _cfg["nav"] = None                  # service_loop 恢复（新会话回 prompt）
        nav["event"].set()
        log(f"ardy api: navigate done ok={ok} reason={reason} "
            f"travel={travel:.2f}m best={best_err:.2f}m "
            f"({nav['result'].get('elapsed')}s)", "INFO")


async def _service_loop() -> None:
    """生成主循环：等模型就绪 -> 总线上有 Godot 才生成 -> 逐窗推帧。"""
    global _motion_seq
    try:
        await asyncio.to_thread(_load_once)
    except Exception as error:
        log(
            f"ardy api: load failed, motion disabled ({type(error).__name__}: {error})",
            "ERROR")
        return

    import torch  # noqa: _generate_window 内部也需要
    motion_tensor = None
    frame_cursor = 0        # 已生成的总帧数（motion 内绝对帧号）
    motion_id = None
    loop = asyncio.get_running_loop()
    next_deadline = None    # 开环节拍器：每窗对齐 horizon/fps 秒墙钟，防止缓冲无限增长
    window_sec = None
    while _cfg["running"]:
        if not _cfg["enabled"]:
            reason = REASON_DISABLED
        elif _offline["active"]:
            # 离线生成独占模型：GPU 被占时在线窗会追不上 2s 墙钟，宁可暂停
            # （Godot 端按 motion_id 变化硬重同步，离线任务收尾后自动恢复）
            reason = REASON_OFFLINE
        elif _ws is None:
            reason = REASON_NO_RELAY
        elif not _cfg["godot"]:
            reason = REASON_NO_GODOT
        elif _cfg["nav"] is not None:
            reason = REASON_NAV   # 导航会话在 _nav_loop 里接管生成
        else:
            reason = None
        if reason is not None:
            # 暂停生成省 GPU。丢弃当前会话：恢复后开新 motion_id，
            # Godot 端按 motion_id 变化硬重同步（教程 §6.6 缓冲策略）。
            if motion_tensor is not None:
                log(f"ardy api: generation paused ({reason})",
                    "INFO", save=False)
            motion_tensor = None
            motion_id = None
            next_deadline = None
            await asyncio.sleep(1.0)
            continue
        try:
            if motion_tensor is None:
                motion_id = None   # 从零开新会话时分配新 id
                next_deadline = None
            out, motion_tensor = await asyncio.to_thread(_generate_window, motion_tensor)
            if motion_id is None:
                _motion_seq += 1
                motion_id = _motion_seq
                frame_cursor = 0
                next_deadline = None
            payload = _frame_payload(motion_id, frame_cursor, out)
            frame_cursor += len(payload["frames"])
            sent = await _send_json(payload)
            if not sent:
                await asyncio.sleep(0.5)
                continue
            if window_sec is None:
                window_sec = len(payload["frames"]) / _state["fps"]
            now = loop.time()
            next_deadline = max(now, next_deadline or now) + window_sec
            delay = next_deadline - now
            if delay > 0:
                await asyncio.sleep(delay)   # 播放端按模型 fps 消耗，生成端按墙钟对齐
            else:
                next_deadline = now   # 落后了：立即补生成，不无限追赶
        except Exception as error:
            log(
                f"ardy api: generation error ({type(error).__name__}: {error})",
                "ERROR", save=False)   # 持续失败时每窗一条，不进文件防刷屏
            motion_tensor = None   # 出错即重开会话，避免带着坏缓冲续写
            next_deadline = None
            await asyncio.sleep(1.0)
    log("ardy api: service loop exited", "INFO")


# ---------------------------------------------------------------- HTTP API ----

class _Handler(BaseHTTPRequestHandler):
    """POST/GET 处理；简单字典/布尔状态直接读写（GIL 下原子），跨线程协程经 _loop 桥接。"""

    def log_message(self, fmt, *args):
        pass  # 安静模式：访问日志太吵

    def do_GET(self):
        path = self.path.split("?", 1)[0].rstrip("/") or "/"
        if path == "/status":
            nav = _cfg["nav"]
            offline = _offline_snapshot()
            self._json(200, {
                "ready": _state["ready"],
                "enabled": _cfg["enabled"],
                "prompt": _cfg["prompt"],
                "relay": _ws is not None,
                "godot": _cfg["godot"],
                "nav": None if nav is None else {
                    "dx": nav["dx"], "dz": nav["dz"]},
                "offline": {
                    "job": offline["job"], "active": offline["active"],
                    "done": offline["done"], "ok": offline["ok"],
                    "frames": offline["frames"], "total": offline["total"],
                },
            })
        elif path == "/generate_offline/status":
            self._json(200, _offline_snapshot())
        else:
            self._json(404, {"error": "not found"})

    def do_POST(self):
        path = self.path.split("?", 1)[0].rstrip("/") or "/"
        try:
            length = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(length)) if length else {}
        except ValueError:
            self._json(400, {"error": "bad json"})
            return
        if not isinstance(body, dict):
            body = {}
        if path == "/start":
            _cfg["enabled"] = True
            self._json(200, {"ok": True, "enabled": True})
        elif path == "/stop":
            _cfg["enabled"] = False
            nav = _cfg["nav"]
            if nav is not None:   # 中止进行中的导航，唤醒等待的 HTTP 请求
                nav["result"] = {"ok": False, "reason": "stopped",
                                 "elapsed": 0.0}
                _cfg["nav"] = None
                nav["event"].set()
            if _loop is not None:
                asyncio.run_coroutine_threadsafe(
                    _send_json({"type": "motion_stop"}), _loop)
            self._json(200, {"ok": True, "enabled": False})
        elif path == "/navigate":
            self._navigate(body)
        elif path == "/prompt":
            prompt = str(body.get("prompt", "")).strip()
            if not prompt:
                self._json(400, {"error": "empty prompt"})
                return
            _cfg["enabled"] = True   # 有人点名动作=要用：顺手解开暂停
            if _cfg["nav"] is not None:
                # 导航会话固定走 walk prompt，切语义请求挂起待导航结束恢复
                _cfg["nav"]["prompt_after"] = prompt
                self._json(200, {"ok": True, "deferred": True})
                return
            with _lock:
                _cfg["prompt"] = prompt
            self._json(200, {"ok": True, "prompt": _cfg["prompt"]})
        elif path == "/generate_offline":
            self._generate_offline(body)
        elif path == "/generate_offline/cancel":
            if not _offline["active"]:
                self._json(200, {"ok": True, "job": _offline["job"],
                                 "active": False})
                return
            _offline["cancel"] = True
            self._json(200, {"ok": True, "job": _offline["job"], "active": True,
                             "cancel": True})
        else:
            self._json(404, {"error": "not found"})

    def _generate_offline(self, body: dict) -> None:
        """离线生成一个 npz（异步任务）：校验参数 -> 起后台线程 -> 立即返回。

        长动作会生成很久（每窗 2s 动作 + 去噪），所以不像 /navigate 那样挂起
        HTTP，而是返回 job id 让调用方轮询 /generate_offline/status。
        """
        if not _state["ready"]:
            self._json(503, {"ok": False, "error": "model-not-ready",
                             "hint": "模型还在加载，稍后重试或先查 /status"})
            return
        if _offline["active"]:
            snap = _offline_snapshot()
            self._json(409, {"ok": False, "error": "busy",
                             "job": snap["job"], "path": snap["path"],
                             "frames": snap["frames"], "total": snap["total"]})
            return
        if _cfg["nav"] is not None:
            self._json(409, {"ok": False, "error": "nav-busy",
                             "hint": "等导航结束再离线生成"})
            return
        prompt = str(body.get("prompt", "")).strip()
        if not prompt:
            self._json(400, {"ok": False, "error": "empty prompt"})
            return
        try:
            duration = float(body.get("duration", OFFLINE_DEFAULT_DURATION))
        except (TypeError, ValueError):
            self._json(400, {"ok": False, "error": "bad duration"})
            return
        if not math.isfinite(duration) or duration <= 0.0:
            self._json(400, {"ok": False, "error": "bad duration"})
            return
        fps = float(_state["fps"])
        num_frames = max(4, int(duration * fps) // 4 * 4)   # 4 帧对齐（token 块）
        output_path = str(body.get("output") or "").strip() or _offline_name(prompt)
        source_raw = str(body.get("continue_from") or "").strip()
        try:
            history_frames = int(body.get("history_frames") or 0)
        except (TypeError, ValueError):
            history_frames = 0
        seed = body.get("seed")
        try:
            seed = None if seed in (None, "") else int(seed)
        except (TypeError, ValueError):
            seed = None

        source_arrays = None
        source_path = ""
        if source_raw:
            # 路径按服务端进程的当前目录解析（客户端会先转成绝对路径）；
            # 人肉 curl 时相对路径再按服务端 motions/ 兜底找一次
            source_path = os.path.abspath(os.path.expanduser(source_raw))
            if not os.path.isfile(source_path) and not os.path.isabs(source_raw):
                alt = os.path.join(MOTIONS_DIR, source_raw)
                if os.path.isfile(alt):
                    source_path = alt
            if not os.path.isfile(source_path):
                self._json(400, {"ok": False, "error": "continue-from-not-found",
                                 "path": source_path})
                return
            try:
                source_arrays = _npz_arrays(source_path)
                if "rot_deltas" not in source_arrays \
                        or "root_positions" not in source_arrays:
                    raise ValueError(
                        "缺 rot_deltas/root_positions，不是 SOMA delta npz")
                src_frames = int(source_arrays["rot_deltas"].shape[0])
                if int(source_arrays["root_positions"].shape[0]) != src_frames:
                    raise ValueError("rot_deltas/root_positions 帧数不一致")
                prev_fps = _npz_scalar(source_arrays, "fps", fps)
                if abs(prev_fps - fps) > 0.5:
                    log(f"ardy api: offline continue fps 不一致 "
                        f"({prev_fps:.1f} vs 模型 {fps:.1f})，按模型 fps 输出",
                        "WARNING", save=False)
            except Exception as error:
                self._json(400, {"ok": False,
                                 "error": f"bad continue_from ({error})",
                                 "path": source_path})
                return
        if os.path.abspath(output_path) == os.path.abspath(source_path or ""):
            self._json(400, {"ok": False, "error": "output-would-overwrite-source",
                             "path": output_path})
            return

        job = _offline_start(prompt, num_frames, output_path, source_arrays,
                            source_path, history_frames, seed, fps)
        if job < 0:      # 并发请求抢先起了任务：这里再复核一次
            snap = _offline_snapshot()
            self._json(409, {"ok": False, "error": "busy", "job": snap["job"],
                             "path": snap["path"], "frames": snap["frames"],
                             "total": snap["total"]})
            return
        history_hint = 0
        if source_arrays is not None:
            unit = max(1, int(getattr(_state["model"], "num_frames_per_token", 4)))
            history_hint = _planned_history(
                int(source_arrays["root_positions"].shape[0]),
                history_frames, unit)
        self._json(200, {
            "ok": True, "job": job, "path": output_path,
            "frames": num_frames, "history": history_hint,
            "source": source_path, "fps": fps,
            "hint": OFFLINE_POLL_HINT,
        })

    def _navigate(self, body: dict) -> None:
        """长轮询导航：挂起直到到达/失败/HTTP 超时，直接把结果返回给调用方。

        dx/dz 是角色局部系目标偏移（米）：+z 前方、+x 左方（ardy 约定）。
        """
        if not _state["ready"]:
            self._json(503, {"ok": False, "reason": "model-not-ready"})
            return
        try:
            dx = float(body.get("dx", 0.0))
            dz = float(body.get("dz", 0.0))
        except (TypeError, ValueError):
            self._json(400, {"ok": False, "reason": "bad dx/dz"})
            return
        if not (math.isfinite(dx) and math.isfinite(dz)):
            self._json(400, {"ok": False, "reason": "bad dx/dz"})
            return
        if math.hypot(dx, dz) < 1e-3:
            self._json(200, {"ok": True, "reason": "already-there"})
            return
        if _cfg["nav"] is not None:
            self._json(409, {"ok": False, "reason": "nav-busy"})
            return
        if _offline["active"]:
            self._json(409, {"ok": False, "reason": "offline-busy"})
            return
        _cfg["enabled"] = True   # 导航即生成
        nav = {
            "dx": dx, "dz": dz,
            "prompt_after": str(body.get("prompt_after") or IDLE_PROMPT),
            "event": threading.Event(),
            "result": None,
        }
        _cfg["nav"] = nav
        if not nav["event"].wait(NAV_HTTP_WAIT_SEC):
            # 生成循环没能在窗口内收尾（极端阻塞）：收回控制权，导航作废
            if _cfg["nav"] is nav:
                nav["result"] = {"ok": False, "reason": "http-timeout",
                                 "elapsed": NAV_HTTP_WAIT_SEC}
                _cfg["nav"] = None
        self._json(200, nav["result"] or
                   {"ok": False, "reason": "http-timeout"})

    def _json(self, code, obj):
        data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def _start_http() -> ThreadingHTTPServer:
    server = ThreadingHTTPServer((API_HOST, API_PORT), _Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True,
                              name="ardy-api-http")
    thread.start()
    return server


async def main() -> None:
    global _loop
    # 后台/重定向运行时 stdout 变成块缓冲，加载与暂停日志会迟迟不出现
    sys.stdout.reconfigure(line_buffering=True)
    _loop = asyncio.get_running_loop()
    server = _start_http()
    print(f"ardy api: http://{API_HOST}:{API_PORT} "
          f"(relay={RELAY_URL}, model loads in background)")
    try:
        await asyncio.gather(_control_link(), _service_loop(), _nav_loop())
    finally:
        server.shutdown()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        print("ardy api: bye")
