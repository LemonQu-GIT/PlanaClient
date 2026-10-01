"""ARDY 实时动作流 — HTTP 薄客户端（模型加载已分离到 ardy_api_server.py 独立进程）。

模型本体（ARDY core + LLM2Vec 编码器）不再加载进 server.py 进程；本模块只是
对独立动作服务（PlanaServer/ardy_api_server.py，默认 http://127.0.0.1:8766）的
异步封装，接口签名与旧版进程内实现一致，ai_main 无感知：

    ardy_motion.start()                    # POST /start（服务未启动时仅警告一次）
    await ardy_motion.set_prompt("...")    # POST /prompt（英文，下一生成窗生效）
    await ardy_motion.stop()               # POST /stop（服务端会通知 Godot 回 rest）

服务端把每窗 40 帧的 27 关节全局四元数 + 根位移经中继 /control 总线推给 Godot
（godot_ar/ardy_motion_client.gd 缓冲/插值/重定向）。启动方式见
ardy_api_server.py 文件头（python ardy_api_server.py）。
"""
import asyncio
import json
import urllib.error
import urllib.request

from relay.config_util import load_config
from relay.log_util import log

_ardy_cfg = load_config()["ardy"]
ARDY_API_URL = str(_ardy_cfg.get("api_url", "http://127.0.0.1:8766"))

IDLE_PROMPT = str(_ardy_cfg.get(
    "idle_prompt",
    "jumping in place, occasionally looking around, shifting weight from foot to foot"))
TALK_PROMPT = str(_ardy_cfg.get(
    "talk_prompt",
    "talking cheerfully with lively hand gestures, friendly and expressive body language"))

_warned_offline = False    # 服务不在时只警告一次，避免刷屏
_start_task = None         # start() 的重试任务（服务可能晚于本进程启动）


async def _request(method: str, path: str, payload: dict | None = None) -> dict | None:
    """同步 urllib 提交到线程池执行；失败（服务未启动等）返回 None 并打印一次警告。"""
    global _warned_offline
    url = ARDY_API_URL.rstrip("/") + path
    data = json.dumps(payload, ensure_ascii=False).encode(
        "utf-8") if payload is not None else b""
    headers = {"Content-Type": "application/json"} if payload is not None else {}

    def call() -> dict:
        req = urllib.request.Request(
            url, data=data, headers=headers, method=method)
        with urllib.request.urlopen(req, timeout=5.0) as resp:
            body = resp.read()
        return json.loads(body) if body else {}

    try:
        return await asyncio.to_thread(call)
    except (urllib.error.URLError, OSError, ValueError) as error:
        if not _warned_offline:
            _warned_offline = True
            log(f"ardy_motion: ardy api server not reachable at {ARDY_API_URL} "
                f"({type(error).__name__}); start it with: python ardy_api_server.py",
                "WARNING")
        return None


async def _start_with_retry() -> None:
    """重试 /start 直到成功（最多 ~2 分钟）：允许 ardy_api_server 晚于 server.py 启动。"""
    for _ in range(24):
        if await _request("POST", "/start") is not None:
            return
        await asyncio.sleep(5.0)


def start() -> None:
    """启动动作服务（幂等）。不阻塞；服务就绪前不会产生任何帧。

    服务暂时不可达（尚未启动）时每 5s 重试一次；迟到 2 分钟内仍能自动接上。
    """
    global _start_task
    if _start_task is not None and not _start_task.done():
        return
    _start_task = asyncio.get_running_loop().create_task(_start_with_retry())


async def stop() -> None:
    """停止生成；服务端会经 /control 通知 Godot 清缓冲回到 rest 姿势。"""
    await _request("POST", "/stop")


async def set_prompt(prompt: str) -> None:
    """切换动作语义（英文）。下一次自回归生成生效，动作自然过渡不重启。"""
    await _request("POST", "/prompt", {"prompt": prompt})


async def status() -> dict | None:
    """查询服务状态（ready/enabled/prompt/relay/godot）；服务未启动返回 None。"""
    return await _request("GET", "/status")
