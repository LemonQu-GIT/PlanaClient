"""现实身体的眼睛：拿 Godot 回传流的最新一帧（手机屏幕上的 AR 合成画面）。

超过 FRAME_MAX_AGE_SEC 没有新帧（Godot 没在跑/没接 /publish）就视为"没有画面"，
让大脑只凭文本语境决策，而不是盯着旧图瞎猜。
"""
import time

from relay import stream_relay

FRAME_MAX_AGE_SEC = 30.0


def latest_frame() -> bytes | None:
    """Godot 回传流最新一帧 JPEG；过期或无帧返回 None。"""
    if not stream_relay.STREAM_LATEST:
        return None
    age = time.monotonic() - stream_relay.STREAM_LAST_TIME
    if age > FRAME_MAX_AGE_SEC:
        return None
    return bytes(stream_relay.STREAM_LATEST)


def frame_hint(frame: bytes | None) -> str:
    """没有画面时给模型的提示（有画面就不加，让模型自己看图）。"""
    return "" if frame is not None else "（当前拿不到画面，不要描述你看到的东西。）"
