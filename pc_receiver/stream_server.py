import asyncio
import os

import websockets
from websockets.exceptions import ConnectionClosed

# MJPEG 回传中继：
#   Godot (receiver.gd) 连接 ws://127.0.0.1:8768/publish 发布渲染画面（JPEG 二进制帧）
#   iPhone (StreamClient) 连接 ws://<PC>:8768/subscribe 订阅最新画面
# 同一端口用 URL path 区分角色，始终只广播最新一帧，天然丢弃积压帧。
#
# 关键：每个订阅者各持有一条容量为 1 的发送队列。发布者只做纯入队（无 await），
# 绝不因某个订阅者接收慢而被阻塞。否则当角色画面（JPEG 更大）导致 iPhone 侧瞬时
# 解码/接收变慢时，旧实现里 `await ws.send()` 会卡住发布者的读循环，形成反向积压，
# 手机端看起来就像“一指向角色就卡死”。

LATEST = bytearray()                       # 最新一帧 JPEG（bytearray 便于整体替换）
# websocket -> asyncio.Queue(maxsize=1)
SUBSCRIBER_QUEUES = {}
SUBSCRIBER_TASKS = {}                      # websocket -> asyncio.Task


async def _sender(websocket, queue):
    """后台发送任务：只消费最新一帧，发送较慢时旧帧已被覆盖丢掉。"""
    try:
        while True:
            data = await queue.get()
            await websocket.send(data)
    except Exception:
        pass
    finally:
        SUBSCRIBER_QUEUES.pop(websocket, None)
        task = SUBSCRIBER_TASKS.pop(websocket, None)
        if task is not None:
            task.cancel()


def broadcast_latest(data: bytes) -> None:
    """纯入队，无 await：无论订阅者多慢都不会拖住发布方。"""
    for ws, queue in list(SUBSCRIBER_QUEUES.items()):
        # 容量为 1：满了就丢掉最旧一帧，再放入最新一帧
        while queue.full():
            try:
                queue.get_nowait()
            except asyncio.QueueEmpty:
                break
        queue.put_nowait(data)


async def handle(websocket):
    if websocket.request.path.endswith("/publish"):
        await handle_producer(websocket)
    else:
        await handle_subscriber(websocket)


async def handle_producer(websocket) -> None:
    print("godot publisher connected")
    try:
        async for message in websocket:
            if isinstance(message, bytes) and message:
                LATEST[:] = message
                broadcast_latest(bytes(LATEST))
    except ConnectionClosed:
        pass
    finally:
        print("godot publisher disconnected")


async def handle_subscriber(websocket) -> None:
    queue = asyncio.Queue(maxsize=1)
    SUBSCRIBER_QUEUES[websocket] = queue
    SUBSCRIBER_TASKS[websocket] = asyncio.create_task(
        _sender(websocket, queue))
    print(
        f"iphone stream subscriber connected (total={len(SUBSCRIBER_QUEUES)})")
    # 接入后立刻补发最新一帧，避免首屏黑屏等待下一帧
    if LATEST:
        queue.put_nowait(bytes(LATEST))
    try:
        async for _ in websocket:
            pass
    except ConnectionClosed:
        pass
    finally:
        SUBSCRIBER_QUEUES.pop(websocket, None)
        task = SUBSCRIBER_TASKS.pop(websocket, None)
        if task is not None:
            task.cancel()
        print(
            f"iphone stream subscriber disconnected (total={len(SUBSCRIBER_QUEUES)})")


async def main() -> None:
    host = os.environ.get("PLANA_STREAM_HOST", "0.0.0.0")
    port = int(os.environ.get("PLANA_STREAM_PORT", "8768"))
    print(f"stream relay listening on ws://{host}:{port}")
    print("  Godot publishes to  /publish")
    print("  iPhone subscribes to /subscribe")
    async with websockets.serve(handle, host, port, max_size=8 * 1024 * 1024):
        await asyncio.Future()


if __name__ == "__main__":
    asyncio.run(main())
