"""ARDY 实时动作生成独立 HTTP API 服务器（SOMA 直发版）。

背景：原实现（relay/ardy_motion.py 旧版）把 ARDY core 模型 + LLM2Vec 编码器加载进
中继服务器进程，8B 编码器常驻几十 GB 内存、模型加载 ~55s 且与传感器转发抢 GPU/线程。
本文件把整套生成管线搬进独立进程，server.py 进程内只留 relay/ardy_motion.py 这个
HTTP 薄客户端（接口签名不变，ai_main 无感知）。

职责：
  1. 后台线程加载 ARDY SOMA 模型 + 本地 LLM2Vec 文本编码器（E:\ardy 教程 §3.2/§5.1）；
  2. 自回归循环生成动作窗（每窗 2s / 60 帧，§5.3），按墙钟对齐节奏；
  3. 作为 /control 客户端接入中继服务器（server.py），把每帧 23 驱动骨
     "T-pose→当前"世界增量 + 根位移 + 踝位置的 JSON 以 set_soma_frames 广播给
     Godot（godot_ar/ardy_motion_client.gd 消费）。SOMA 模型输出的 77 全局旋转
     本身就是 delta（identity 局部=标准 T-pose，实证见 _ardy_soma_probe.py），
     按 SOMA_DRIVE_NAMES 抽取即可；
  4. HTTP API（默认 127.0.0.1:8766）：
       GET  /status                     -> {"ready":bool,"enabled":bool,"prompt":str,
                                           "relay":bool,"godot":bool}
       POST /start                      -> 开始生成（幂等）
       POST /stop                       -> 停止生成并通知 Godot 回 rest
       POST /prompt  {"prompt": "..."}  -> 切换动作语义（英文，下一窗生效）

用法（与 server.py 分开的终端 / 进程）：
    python ardy_api_server.py
配置（configs/config.json 的 ardy 段，relay/config_util.py 加载）：
    home        ardy 仓库路径（默认 E:\ardy）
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
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import websockets

from relay.config_util import load_config
from relay.log_util import log

_ardy_cfg = load_config()["ardy"]
ARDY_HOME = str(_ardy_cfg.get("home", r"E:\ardy"))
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
        if nav is None or _ws is None or not _cfg["godot"]:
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
        if self.path == "/status":
            nav = _cfg["nav"]
            self._json(200, {
                "ready": _state["ready"],
                "enabled": _cfg["enabled"],
                "prompt": _cfg["prompt"],
                "relay": _ws is not None,
                "godot": _cfg["godot"],
                "nav": None if nav is None else {
                    "dx": nav["dx"], "dz": nav["dz"]},
            })
        else:
            self._json(404, {"error": "not found"})

    def do_POST(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(length)) if length else {}
        except ValueError:
            self._json(400, {"error": "bad json"})
            return
        if not isinstance(body, dict):
            body = {}
        if self.path == "/start":
            _cfg["enabled"] = True
            self._json(200, {"ok": True, "enabled": True})
        elif self.path == "/stop":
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
        elif self.path == "/navigate":
            self._navigate(body)
        elif self.path == "/prompt":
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
        else:
            self._json(404, {"error": "not found"})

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
