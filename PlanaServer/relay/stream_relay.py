import asyncio
import time

from websockets.exceptions import ConnectionClosed

from .queue_util import _enqueue
from .log_util import log

# 回传流链路：每订阅者一条容量为 1 的队列，发布者只做纯入队（无 await），
#   绝不因某个订阅者接收慢而被阻塞（否则手机解码变慢会反向卡死 Godot 发布）。

STREAM_LATEST = bytearray()  # 最新一帧 JPEG（bytearray 便于整体替换）
STREAM_LAST_TIME = 0.0       # 最新一帧的到达时刻（monotonic），AI 主循环判断画面新鲜度
STREAM_QUEUES = {}           # websocket -> asyncio.Queue(maxsize=1)
STREAM_TASKS = {}            # websocket -> asyncio.Task

STREAM_STATS = {"frames": 0, "bytes": 0, "t0": time.monotonic()}


async def _stream_sender(websocket, queue):
    """后台发送任务：只消费最新一帧，发送较慢时旧帧已被覆盖丢掉。"""
    try:
        while True:
            data = await queue.get()
            await websocket.send(data)
    except Exception:
        pass
    finally:
        STREAM_QUEUES.pop(websocket, None)
        task = STREAM_TASKS.pop(websocket, None)
        if task is not None:
            task.cancel()


def _broadcast_stream_latest(data: bytes) -> None:
    """纯入队，无 await：无论订阅者多慢都不会拖住发布方。"""
    for ws, queue in list(STREAM_QUEUES.items()):
        _enqueue(queue, data)


async def _handle_stream_producer(websocket) -> None:
    """Godot 回传流发布端（/publish）。"""
    log("godot stream publisher connected", "INFO", save=False)
    global STREAM_LAST_TIME
    try:
        async for message in websocket:
            if isinstance(message, bytes) and message:
                STREAM_LATEST[:] = message
                STREAM_LAST_TIME = time.monotonic()
                _broadcast_stream_latest(bytes(STREAM_LATEST))
                STREAM_STATS["frames"] += 1
                STREAM_STATS["bytes"] += len(message)
    except ConnectionClosed:
        pass
    finally:
        log("godot stream publisher disconnected", "INFO", save=False)


async def _handle_stream_subscriber(websocket) -> None:
    """iPhone 回传流订阅端（/subscribe）。"""
    queue = asyncio.Queue(maxsize=1)
    STREAM_QUEUES[websocket] = queue
    STREAM_TASKS[websocket] = asyncio.create_task(
        _stream_sender(websocket, queue))
    log(f"iphone stream subscriber connected (total={len(STREAM_QUEUES)})", "INFO", save=False)
    # 接入后立刻补发最新一帧，避免首屏黑屏等待下一帧
    if STREAM_LATEST:
        queue.put_nowait(bytes(STREAM_LATEST))
    try:
        async for _ in websocket:
            pass
    except ConnectionClosed:
        pass
    finally:
        STREAM_QUEUES.pop(websocket, None)
        task = STREAM_TASKS.pop(websocket, None)
        if task is not None:
            task.cancel()
        log(
            f"iphone stream subscriber disconnected (total={len(STREAM_QUEUES)})",
            "INFO", save=False)
