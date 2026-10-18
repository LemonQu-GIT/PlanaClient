import asyncio
import json
import struct
import threading
import time
import zlib

from websockets.exceptions import ConnectionClosed

from .queue_util import _enqueue
from .log_util import log

# 传感器链路：每订阅者一条容量为 1 的发送队列，永远只保留最新一帧，
#   发送慢的下游会自动丢弃旧帧，绝不阻塞 iPhone 的读循环；
#   float16 深度转发前再压一层 zlib，旧版 float32 原样透传兼容。
# 触摸事件走独立的容量 64 队列，避免被高频视频帧挤掉。

SENSOR_CLIENTS = set()
SENSOR_QUEUES = {}   # websocket -> asyncio.Queue(maxsize=1)
SENSOR_SENDERS = {}  # websocket -> asyncio.Task
SENSOR_KINDS = {}    # websocket -> "receiver" | "hand-tracker"
# websocket -> asyncio.Queue(maxsize=64)，触摸事件独立于帧队列，避免被高频视频帧挤掉
TOUCH_QUEUES = {}

SENSOR_STATS = {"frames": 0, "in_bytes": 0,
                "out_bytes": 0, "t0": time.monotonic()}

# 最新一帧里的房间标记位姿（手机每帧 metadata.marker 携带）。
# 世界记忆的“看向某个东西”只需要它 + world.json，不必等 YOLO 扫描：
#   room 坐标 --(marker 位姿)--> ARKit --(Godot map 求逆)--> 角色世界点
# 手机重连/ARSession reset 后 marker 会暂时缺席，这里清空，等重新检测。
_MARKER_LOCK = threading.Lock()
MARKER_LATEST: dict = {}


def _store_marker(metadata: dict) -> None:
    """从 /phone 帧 metadata 更新最新 marker；没有 marker 就清空（新会话）。"""
    global MARKER_LATEST
    marker = metadata.get("marker")
    with _MARKER_LOCK:
        if isinstance(marker, dict) and \
                isinstance(marker.get("transform"), dict) and \
                marker["transform"].get("values"):
            MARKER_LATEST = {
                "id": str(marker.get("id") or ""),
                "transform": marker["transform"],
                "visible": bool(marker.get("visible", False)),
                "age": marker.get("age"),
                "ts": time.monotonic(),
            }
        else:
            MARKER_LATEST = {}


def get_latest_marker(max_age: float = 15.0) -> dict | None:
    """取最新的 marker 位姿；超过 max_age 秒没有新帧视为不可用。"""
    with _MARKER_LOCK:
        if not MARKER_LATEST:
            return None
        data = dict(MARKER_LATEST)
    if time.monotonic() - float(data.get("ts") or 0) > max_age:
        return None
    return data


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
                receiver_msg = _build_receiver_message(
                    metadata, image_bytes, depth_bytes)
            message = receiver_msg
        _enqueue(queue, message)


async def _touch_sender(websocket, queue):
    """触摸事件发送任务：与帧发送分开，down/up 等关键事件不会被丢帧。"""
    try:
        while True:
            data = await queue.get()
            await websocket.send(data)
    except Exception:
        pass
    finally:
        TOUCH_QUEUES.pop(websocket, None)


def _broadcast_touch(message: str, sender) -> None:
    for queue in list(TOUCH_QUEUES.values()):
        while queue.full():
            try:
                queue.get_nowait()
            except asyncio.QueueEmpty:
                break
        queue.put_nowait(message)


async def _handle_sensor_producer(websocket) -> None:
    """iPhone 传感器发布端（/phone）。"""
    log("phone sensor publisher connected", "INFO", save=False)
    try:
        async for message in websocket:
            if isinstance(message, str):
                # 触摸事件与手机下发的串流设置（JSON 文本）原样转发给所有订阅端，
                # 都走触摸队列：小消息不能被高频视频帧挤掉
                try:
                    payload = json.loads(message)
                except ValueError:
                    payload = None
                if isinstance(payload, dict) and payload.get("type") in ("touch", "stream_settings"):
                    _broadcast_touch(message, websocket)
                    continue
                log(f"text: {message}", "WARNING", save=False)
                continue
            if len(message) < 4:
                log("short binary packet", "WARNING", save=False)
                continue

            metadata_size = struct.unpack(">I", message[:4])[0]
            metadata_start = 4
            metadata_end = metadata_start + metadata_size
            if metadata_end > len(message):
                log("invalid metadata length", "WARNING", save=False)
                continue
            metadata = json.loads(message[metadata_start:metadata_end])
            _store_marker(metadata)

            image_start = metadata_end
            image_end = image_start + metadata["imageByteCount"]
            image_bytes = message[image_start:image_end]

            depth_start = image_end
            depth_end = depth_start + metadata.get("depthByteCount", 0)
            depth_bytes = message[depth_start:depth_end]

            if len(image_bytes) != metadata["imageByteCount"] or len(depth_bytes) != metadata.get("depthByteCount", 0):
                log("truncated binary packet", "WARNING", save=False)
                continue

            _broadcast_sensor_frame(
                metadata, image_bytes, depth_bytes, websocket)
            SENSOR_STATS["frames"] += 1
            SENSOR_STATS["in_bytes"] += len(message)
    except ConnectionClosed as error:
        log(f"phone sensor publisher closed: code={error.code}", "INFO", save=False)
    finally:
        log("phone sensor publisher disconnected", "INFO", save=False)


async def _handle_sensor_subscriber(websocket) -> None:
    """传感器订阅端（/sensor 或无路径的旧客户端）：Godot、hand_tracker。"""
    SENSOR_CLIENTS.add(websocket)
    SENSOR_KINDS[websocket] = "receiver"
    queue = asyncio.Queue(maxsize=1)
    SENSOR_QUEUES[websocket] = queue
    SENSOR_SENDERS[websocket] = asyncio.create_task(
        _sensor_sender(websocket, queue))
    touch_queue = asyncio.Queue(maxsize=64)
    TOUCH_QUEUES[websocket] = touch_queue
    asyncio.create_task(_touch_sender(websocket, touch_queue))
    log(f"sensor subscriber connected (total={len(SENSOR_QUEUES)})", "INFO", save=False)
    try:
        async for message in websocket:
            if isinstance(message, str):
                if message.strip().lower() == "hand-tracker":
                    SENSOR_KINDS[websocket] = "hand-tracker"
                    log("sensor subscriber identified as hand-tracker (depth stripped)", "INFO")
                elif message.strip().lower() == "yolo":
                    # YOLO 服务需要深度做反投影：保持与 Godot 相同的完整载荷
                    SENSOR_KINDS[websocket] = "yolo"
                    log("sensor subscriber identified as yolo (depth kept)", "INFO")
                else:
                    log(f"text: {message}", "WARNING", save=False)
    except ConnectionClosed:
        pass
    finally:
        SENSOR_CLIENTS.discard(websocket)
        SENSOR_KINDS.pop(websocket, None)
        SENSOR_QUEUES.pop(websocket, None)
        task = SENSOR_SENDERS.pop(websocket, None)
        if task is not None:
            task.cancel()
        log(f"sensor subscriber disconnected (total={len(SENSOR_QUEUES)})", "INFO", save=False)
