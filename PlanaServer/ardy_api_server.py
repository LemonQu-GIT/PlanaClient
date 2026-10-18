"""ARDY 实时动作生成独立 HTTP API 服务器（从 server.py 进程分离出的模型加载端）。

背景：原实现（relay/ardy_motion.py 旧版）把 ARDY core 模型 + LLM2Vec 编码器加载进
中继服务器进程，8B 编码器常驻几十 GB 内存、模型加载 ~55s 且与传感器转发抢 GPU/线程。
本文件把整套生成管线搬进独立进程，server.py 进程内只留 relay/ardy_motion.py 这个
HTTP 薄客户端（接口签名不变，ai_main 无感知）。

职责：
  1. 后台线程加载 ARDY core 模型 + 本地 LLM2Vec 文本编码器（E:\ardy 教程 §3.2/§5.1）；
  2. 自回归循环生成动作窗（每窗 2s / 40 帧，§5.3），按墙钟对齐节奏；
  3. 作为 /control 客户端接入中继服务器（server.py），把每帧 27 关节全局四元数 +
     根位移的 JSON 广播给 Godot（godot_ar/ardy_motion_client.gd 消费）；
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
    api_host    HTTP 监听地址（默认 127.0.0.1）
    api_port    HTTP 端口（默认 8766）
    （/control 中继地址按 relay.port 推导；idle/talk prompt 同段配置）

Godot 在线检测：中继服务器在 /control 客户端接入/断开时广播 control_presence，
本服务收到后更新 godot 标志；无 Godot 时暂停生成省 GPU（恢复后开新动作会话）。
"""

import asyncio
import json
import os
import sys
import threading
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

SEND_FPS = 20.0          # core 模型输出帧率
DIFFUSION_STEPS = 10     # 每个自回归窗的去噪步数（≤ num_base_steps）
HISTORY_FRAMES = 160     # 自回归 history 裁剪（(10s*20 - 40) // 4 * 4，教程 §5.3）
MAX_BUFFER_FRAMES = 240  # 归一化特征缓冲上限（history 160 + horizon 40 + 余量）

# 生成暂停的原因码（仅日志用）
REASON_DISABLED = "disabled"
REASON_NO_RELAY = "no-relay"
REASON_NO_GODOT = "no-godot"

_cfg = {
    "running": True,      # 进程生命周期（收到 /stop 请求只是停生成，不退出）
    "enabled": False,     # 生成开关（/start /stop）
    "godot": False,       # /control 总线上除本服务外还有客户端（Godot 在线）
    "prompt": IDLE_PROMPT,
}
_lock = threading.Lock()
_state = {"model": None, "encoder": None,
          "fps": SEND_FPS, "names": [], "ready": False}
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
    encoder = LocalLLM2VecEncoder(device="cuda:0")
    model = load_model("core", device="cuda:0", text_encoder=encoder)
    _state["model"] = model
    _state["encoder"] = encoder
    _state["fps"] = float(model.motion_rep.fps)
    _state["names"] = list(model.motion_rep.skeleton.bone_order_names)
    _state["ready"] = True
    log(
        f"ardy api: model ready (fps={_state['fps']}, joints={len(_state['names'])})",
        "INFO")


def _encode(prompt: str):
    """prompt -> (feat, lens)，进程内缓存。CPU 编码约 4s/条（首次）。"""
    if prompt in _emb_cache:
        return _emb_cache[prompt]
    feat, lens = _state["encoder"]([prompt])
    _emb_cache[prompt] = (feat, lens)
    return feat, lens


def _generate_window(motion_tensor):
    """执行一个自回归步。返回 (new_frames_dict, motion_tensor_after)。

    motion_tensor 是归一化特征缓冲（教程 §5.3：history 必须传归一化特征而非关节）。
    """
    import torch

    model = _state["model"]
    horizon = model.gen_horizon_len
    with _lock:
        prompt = _cfg["prompt"]
    feat, lens = _encode(prompt)
    text_feat = feat.to(model.device)
    text_pad_mask = torch.tensor([lens], device=model.device) > 0
    device = model.device

    if motion_tensor is None:
        samples = model.autoregressive_step(
            num_frames=horizon,
            num_denoising_steps=DIFFUSION_STEPS,
            motion_mask=None, observed_motion=None,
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
        samples = model.autoregressive_step(
            num_frames=hist_len + horizon,
            num_denoising_steps=DIFFUSION_STEPS,
            motion_mask=None, observed_motion=None,
            text_feat=text_feat, text_pad_mask=text_pad_mask,
            init_history_sequence=motion_tensor[:, -hist_len:],
        )
        new = samples[:, hist_len:]
        motion_tensor = torch.cat([motion_tensor, new], dim=1)[
            :, -MAX_BUFFER_FRAMES:]

    out = model.motion_rep.inverse(new, is_normalized=True)
    out = {k: v[0].detach().to("cpu").numpy() for k, v in out.items()
           if hasattr(v, "shape")}
    return out, motion_tensor


def _frame_payload(motion_id: int, start_idx: int, out: dict) -> dict:
    """把一个窗口的解码结果打包成 Godot 协议帧（教程 §6.1 字段，无 batch 维）。

    rots: 每帧 27 个全局旋转四元数 [x,y,z,w]，按 cskel27 固定骨序展开成一维数组；
    root: 每帧 [x,y,z]（米，Y 上，世界系）。Godot 端用 names 校验骨序一致性。
    """
    rots = out["global_rot_mats"]   # [T, 27, 3, 3]
    root = out["root_positions"]    # [T, 3]
    joints = out["posed_joints"]    # [T, 27, 3]
    import torch as _torch
    from ardy.geometry import matrix_to_quaternion  # type: ignore[import]

    quats = matrix_to_quaternion(
        _torch.from_numpy(rots)).numpy()  # [T, 27, 4]，wxyz
    # ardy 的 matrix_to_quaternion 返回 (w,x,y,z)；Godot 是 (x,y,z,w)，统一重排
    quats = quats[..., [1, 2, 3, 0]]
    frames = []
    n = quats.shape[0]
    for i in range(n):
        frames.append({
            "t": start_idx + i,
            "root": [round(float(v), 4) for v in root[i]],
            # 脚踝世界坐标（米）：Godot 端两骨 IK 用，保证脚贴地/迈步精确
            "feet": [[round(float(v), 4) for v in joints[i][25]],   # LeftFoot
                     [round(float(v), 4) for v in joints[i][21]]],  # RightFoot
            "q": [round(float(v), 5) for v in quats[i].reshape(-1)],
        })
    return {
        "type": "set_motion_frames",
        "motion_id": motion_id,
        "fps": SEND_FPS,
        "start": start_idx,
        "names": _state["names"],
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
                window_sec = len(payload["frames"]) / SEND_FPS
            now = loop.time()
            next_deadline = max(now, next_deadline or now) + window_sec
            delay = next_deadline - now
            if delay > 0:
                await asyncio.sleep(delay)   # 播放端以 20fps 消耗，生成端按墙钟对齐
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
            self._json(200, {
                "ready": _state["ready"],
                "enabled": _cfg["enabled"],
                "prompt": _cfg["prompt"],
                "relay": _ws is not None,
                "godot": _cfg["godot"],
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
            if _loop is not None:
                asyncio.run_coroutine_threadsafe(
                    _send_json({"type": "motion_stop"}), _loop)
            self._json(200, {"ok": True, "enabled": False})
        elif self.path == "/prompt":
            prompt = str(body.get("prompt", "")).strip()
            if not prompt:
                self._json(400, {"error": "empty prompt"})
                return
            with _lock:
                _cfg["prompt"] = prompt
            self._json(200, {"ok": True, "prompt": _cfg["prompt"]})
        else:
            self._json(404, {"error": "not found"})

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
        await asyncio.gather(_control_link(), _service_loop())
    finally:
        server.shutdown()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        print("ardy api: bye")
