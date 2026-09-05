import asyncio
import json
import os
import struct
import time
import zlib

import websockets
from websockets.exceptions import ConnectionClosed

# 统一中继服务器（原 server.py + stream_server.py 合并）：
# 单端口（默认 8765），按 URL path 区分四种角色：
#
#   iPhone (Swift)
#     WebSocketClient -> ws://<pc>:8765/phone      发布传感器帧（JPEG+深度+位姿）
#     StreamClient    -> ws://<pc>:8765/subscribe   订阅 Godot 回传画面（JPEG）
#   Godot (receiver.gd)
#     socket          -> ws://127.0.0.1:8765/sensor   订阅传感器帧
#     return_socket   -> ws://127.0.0.1:8765/publish  发布回传画面
#   hand_tracker.py
#     relay           -> ws://127.0.0.1:8765/sensor   订阅传感器帧
#                        （连接后发文本 "hand-tracker" 标识，转发时剥离深度）
#
# 传感器链路：每订阅者一条容量为 1 的发送队列，永远只保留最新一帧，
#   发送慢的下游会自动丢弃旧帧，绝不阻塞 iPhone 的读循环；
#   float16 深度转发前再压一层 zlib，旧版 float32 原样透传兼容。
# 回传流链路：每订阅者一条容量为 1 的队列，发布者只做纯入队（无 await），
#   绝不因某个订阅者接收慢而被阻塞（否则手机解码变慢会反向卡死 Godot 发布）。

# ==================== 传感器链路 ====================
SENSOR_CLIENTS = set()
SENSOR_QUEUES = {}   # websocket -> asyncio.Queue(maxsize=1)
SENSOR_SENDERS = {}  # websocket -> asyncio.Task
SENSOR_KINDS = {}    # websocket -> "receiver" | "hand-tracker"

SENSOR_STATS = {"frames": 0, "in_bytes": 0, "out_bytes": 0, "t0": time.monotonic()}

# ==================== 回传流链路 ====================
STREAM_LATEST = bytearray()  # 最新一帧 JPEG（bytearray 便于整体替换）
STREAM_QUEUES = {}           # websocket -> asyncio.Queue(maxsize=1)
STREAM_TASKS = {}            # websocket -> asyncio.Task

STREAM_STATS = {"frames": 0, "bytes": 0, "t0": time.monotonic()}


# ---------- 传感器链路 ----------

async def _sensor_sender(websocket, queue):
    """后台发送任务：消费最新一帧，发送较慢时旧帧已被覆盖丢掉。"""
    try:
        while True:
            data = await queue.get()
            await websocket.send(data)
            SENSOR_STATS["out_bytes"] += len(data)
    except Exception:
        pass
    finally:
        SENSOR_CLIENTS.discard(websocket)
        SENSOR_QUEUES.pop(websocket, None)
        SENSOR_SENDERS.pop(websocket, None)
        SENSOR_KINDS.pop(websocket, None)


def _enqueue(queue, message):
    # 容量为 1：满了就丢掉最旧一帧，再放入最新一帧
    while queue.full():
        try:
            queue.get_nowait()
        except asyncio.QueueEmpty:
            break
    queue.put_nowait(message)


def _pack(metadata: dict, image_bytes: bytes, depth_bytes: bytes) -> bytes:
    meta_bytes = json.dumps(metadata, separators=(",", ":")).encode("utf-8")
    return struct.pack(">I", len(meta_bytes)) + meta_bytes + image_bytes + depth_bytes


def _build_receiver_message(metadata: dict, image_bytes: bytes, depth_bytes: bytes) -> bytes:
    """Godot 端消息：float16 深度再压一层 zlib（Godot 的 COMPRESSION_DEFLATE
    即 zlib 封装格式，实测与 Python zlib.compress 默认 wbits 完全互通），
    98KB -> ~68KB；旧版 float32 深度原样透传保持兼容。"""
    meta = dict(metadata)
    meta["imageByteCount"] = len(image_bytes)
    depth_meta = metadata.get("depth")
    if depth_bytes and isinstance(depth_meta, dict):
        if depth_meta.get("encoding") == "float16":
            depth_bytes = zlib.compress(depth_bytes, 6)
            meta["depth"] = dict(depth_meta, encoding="float16-zlib")
        meta["depthByteCount"] = len(depth_bytes)
    else:
        meta.pop("depth", None)
        meta["depthByteCount"] = 0
    return _pack(meta, image_bytes, depth_bytes)


def _build_tracker_message(metadata: dict, image_bytes: bytes) -> bytes:
    """hand_tracker 端消息：MediaPipe 只消费 JPEG，剥离深度省一半回环流量。"""
    meta = dict(metadata)
    meta["imageByteCount"] = len(image_bytes)
    meta.pop("depth", None)
    meta["depthByteCount"] = 0
    return _pack(meta, image_bytes, b"")


def _broadcast_sensor_frame(metadata: dict, image_bytes: bytes, depth_bytes: bytes, sender) -> None:
    """按客户端类型重组转发；纯入队无 await，绝不阻塞 iPhone 读循环。"""
    receiver_msg = None
    tracker_msg = None
    for client, queue in list(SENSOR_QUEUES.items()):
        if client is sender:
            continue
        if SENSOR_KINDS.get(client) == "hand-tracker":
            if tracker_msg is None:
                tracker_msg = _build_tracker_message(metadata, image_bytes)
            message = tracker_msg
        else:
            if receiver_msg is None:
                receiver_msg = _build_receiver_message(metadata, image_bytes, depth_bytes)
            message = receiver_msg
        _enqueue(queue, message)


async def _handle_sensor_producer(websocket) -> None:
    """iPhone 传感器发布端（/phone）。"""
    print("phone sensor publisher connected")
    try:
        async for message in websocket:
            if isinstance(message, str):
                print("text:", message)
                continue
            if len(message) < 4:
                print("short binary packet")
                continue

            metadata_size = struct.unpack(">I", message[:4])[0]
            metadata_start = 4
            metadata_end = metadata_start + metadata_size
            if metadata_end > len(message):
                print("invalid metadata length")
                continue
            metadata = json.loads(message[metadata_start:metadata_end])

            image_start = metadata_end
            image_end = image_start + metadata["imageByteCount"]
            image_bytes = message[image_start:image_end]

            depth_start = image_end
            depth_end = depth_start + metadata.get("depthByteCount", 0)
            depth_bytes = message[depth_start:depth_end]

            if len(image_bytes) != metadata["imageByteCount"] or len(depth_bytes) != metadata.get("depthByteCount", 0):
                print("truncated binary packet")
                continue

            _broadcast_sensor_frame(metadata, image_bytes, depth_bytes, websocket)
            SENSOR_STATS["frames"] += 1
            SENSOR_STATS["in_bytes"] += len(message)
    except ConnectionClosed as error:
        print(f"phone sensor publisher closed: code={error.code}")
    finally:
        print("phone sensor publisher disconnected")


async def _handle_sensor_subscriber(websocket) -> None:
    """传感器订阅端（/sensor 或无路径的旧客户端）：Godot、hand_tracker。"""
    SENSOR_CLIENTS.add(websocket)
    SENSOR_KINDS[websocket] = "receiver"
    queue = asyncio.Queue(maxsize=1)
    SENSOR_QUEUES[websocket] = queue
    SENSOR_SENDERS[websocket] = asyncio.create_task(_sensor_sender(websocket, queue))
    print(f"sensor subscriber connected (total={len(SENSOR_QUEUES)})")
    try:
        async for message in websocket:
            if isinstance(message, str):
                if message.strip().lower() == "hand-tracker":
                    SENSOR_KINDS[websocket] = "hand-tracker"
                    print("sensor subscriber identified as hand-tracker (depth stripped)")
                else:
                    print("text:", message)
    except ConnectionClosed:
        pass
    finally:
        SENSOR_CLIENTS.discard(websocket)
        SENSOR_KINDS.pop(websocket, None)
        SENSOR_QUEUES.pop(websocket, None)
        task = SENSOR_SENDERS.pop(websocket, None)
        if task is not None:
            task.cancel()
        print(f"sensor subscriber disconnected (total={len(SENSOR_QUEUES)})")


# ---------- 回传流链路 ----------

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
    print("godot stream publisher connected")
    try:
        async for message in websocket:
            if isinstance(message, bytes) and message:
                STREAM_LATEST[:] = message
                _broadcast_stream_latest(bytes(STREAM_LATEST))
                STREAM_STATS["frames"] += 1
                STREAM_STATS["bytes"] += len(message)
    except ConnectionClosed:
        pass
    finally:
        print("godot stream publisher disconnected")


async def _handle_stream_subscriber(websocket) -> None:
    """iPhone 回传流订阅端（/subscribe）。"""
    queue = asyncio.Queue(maxsize=1)
    STREAM_QUEUES[websocket] = queue
    STREAM_TASKS[websocket] = asyncio.create_task(_stream_sender(websocket, queue))
    print(f"iphone stream subscriber connected (total={len(STREAM_QUEUES)})")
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
        print(f"iphone stream subscriber disconnected (total={len(STREAM_QUEUES)})")


# ---------- 路由与统计 ----------

async def handle(websocket):
    path = websocket.request.path
    if path.endswith("/publish"):
        await _handle_stream_producer(websocket)
    elif path.endswith("/subscribe"):
        await _handle_stream_subscriber(websocket)
    elif path.endswith("/phone"):
        await _handle_sensor_producer(websocket)
    else:
        # /sensor 及无路径的旧客户端一律按传感器订阅端处理
        await _handle_sensor_subscriber(websocket)


async def _stats_task() -> None:
    while True:
        await asyncio.sleep(5.0)
        now = time.monotonic()
        sdt = now - SENSOR_STATS["t0"]
        if sdt > 0 and SENSOR_STATS["frames"] > 0:
            fps = SENSOR_STATS["frames"] / sdt
            in_mbps = SENSOR_STATS["in_bytes"] * 8 / sdt / 1e6
            out_mbps = SENSOR_STATS["out_bytes"] * 8 / sdt / 1e6
            print(f"sensor relay: {fps:.1f} fps | phone->PC {in_mbps:.1f} Mbps | PC->clients {out_mbps:.1f} Mbps")
            SENSOR_STATS.update(frames=0, in_bytes=0, out_bytes=0, t0=now)
        rdt = now - STREAM_STATS["t0"]
        if rdt > 0 and STREAM_STATS["frames"] > 0:
            fps = STREAM_STATS["frames"] / rdt
            avg_kb = STREAM_STATS["bytes"] / STREAM_STATS["frames"] / 1024
            mbps = STREAM_STATS["bytes"] * 8 / rdt / 1e6
            print(f"stream relay: {fps:.1f} fps, avg {avg_kb:.0f} KB/frame, {mbps:.1f} Mbps")
            STREAM_STATS.update(frames=0, bytes=0, t0=now)


async def main() -> None:
    host = os.environ.get("PLANA_WS_HOST", "0.0.0.0")
    port = int(os.environ.get("PLANA_WS_PORT", "8765"))
    print(f"unified relay listening on ws://{host}:{port}")
    print("  phone  publishes sensors to       /phone")
    print("  godot / hand-tracker subscribe    /sensor")
    print("  godot publishes return stream to  /publish")
    print("  phone subscribes return stream at /subscribe")
    # compression=None：默认的 permessage-deflate 会对 JPEG/深度载荷逐帧做空转压缩，
    # CPU 开销大而 JPEG 几乎压不动；深度压缩改在转发时显式完成。
    async with websockets.serve(handle, host, port, max_size=64 * 1024 * 1024, compression=None):
        await asyncio.gather(asyncio.Future(), _stats_task())


if __name__ == "__main__":
    asyncio.run(main())
