"""yolo_api.py 的瘦 HTTP 客户端（server.py 进程只依赖 urllib）。

server.py / ai_main / world_memory 都通过这里取 YOLO 结果，**不 import
ultralytics**。yolo_api.py 是独立进程，没启动时所有调用返回 None，世界记忆
自动降级，不影响聊天/语音链路。
"""
from __future__ import annotations

import json
import time
import urllib.request

from relay.config_util import load_config

config = load_config()

_AVAILABLE_CACHE: tuple[float, bool] | None = None
_AVAILABLE_TTL = 5.0


def api_url() -> str:
    return str(config.get("yolo", {}).get(
        "api_url", "http://127.0.0.1:8769")).rstrip("/")


def _get(path: str, timeout: float) -> dict | None:
    try:
        with urllib.request.urlopen(api_url() + path, timeout=timeout) as resp:
            if resp.status != 200:
                return None
            return json.loads(resp.read().decode("utf-8"))
    except Exception:
        return None


def available(force: bool = False) -> bool:
    """YOLO 服务是否在线（缓存 5 秒，避免 AI 每轮都打 HTTP）。"""
    global _AVAILABLE_CACHE
    now = time.monotonic()
    if not force and _AVAILABLE_CACHE is not None:
        cached_at, ok = _AVAILABLE_CACHE
        if now - cached_at < _AVAILABLE_TTL:
            return ok
    ok = _get("/health", timeout=0.5) is not None
    _AVAILABLE_CACHE = (now, ok)
    return ok


def status() -> dict | None:
    return _get("/status", timeout=2.0)


def snapshot(include_image: bool = True) -> dict | None:
    """最新一帧：detections + marker + 带编号框的 JPEG(base64)。

    没有帧/服务未启动时返回 None。
    """
    data = _get("/snapshot" + ("" if include_image else "?image=0"),
                timeout=5.0)
    if not data or not data.get("ok"):
        return None
    return data.get("snapshot")
