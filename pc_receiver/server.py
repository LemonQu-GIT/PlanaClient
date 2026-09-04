import asyncio
import json
import os
import struct
from pathlib import Path

import websockets
from websockets.exceptions import ConnectionClosed


OUTPUT_DIR = Path(__file__).resolve().parent / "received"
OUTPUT_DIR.mkdir(exist_ok=True)

CLIENTS = set()
# 每个下游客户端一条容量为 1 的发送队列：永远只保留最新一帧。
# 发送慢的下游（如 Godot）会自动丢弃旧帧，绝不阻塞 iPhone 的读循环，
# 从而避免反向积压把"过期帧"传导给 hand_tracker，导致延迟持续变大。
QUEUES = {}    # websocket -> asyncio.Queue(maxsize=1)
SENDERS = {}   # websocket -> asyncio.Task


async def _sender(websocket, queue):
    """后台发送任务：消费最新一帧，发送较慢时旧帧已被覆盖丢掉。"""
    try:
        while True:
            message = await queue.get()
            await websocket.send(message)
    except Exception:
        pass
    finally:
        CLIENTS.discard(websocket)
        QUEUES.pop(websocket, None)
        SENDERS.pop(websocket, None)


def broadcast(message, sender):
    # 纯入队，无 await：无论下游多慢都不会拖住调用方（iPhone 读循环）。
    for client, queue in list(QUEUES.items()):
        if client is sender:
            continue
        # 容量为 1：满了就丢掉最旧一帧，再放入最新一帧
        while queue.full():
            try:
                queue.get_nowait()
            except asyncio.QueueEmpty:
                break
        queue.put_nowait(message)


async def handle_client(websocket):
    CLIENTS.add(websocket)
    queue = asyncio.Queue(maxsize=1)
    QUEUES[websocket] = queue
    SENDERS[websocket] = asyncio.create_task(_sender(websocket, queue))
    print(f"client connected (total={len(CLIENTS)})")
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

            metadata_bytes = json.dumps(metadata, separators=(",", ":")).encode("utf-8")
            corrected_message = struct.pack(">I", len(metadata_bytes)) + metadata_bytes + message[metadata_end:]
            broadcast(corrected_message, websocket)
    except ConnectionClosed as error:
        print(f"client closed: code={error.code} reason={error.reason or '-'}")
    finally:
        CLIENTS.discard(websocket)
        QUEUES.pop(websocket, None)
        task = SENDERS.pop(websocket, None)
        if task is not None:
            task.cancel()
        print(f"client disconnected (total={len(CLIENTS)})")


async def main():
    host = os.environ.get("PLANA_WS_HOST", "0.0.0.0")
    port = int(os.environ.get("PLANA_WS_PORT", "8765"))
    print(f"listening on ws://{host}:{port}")
    async with websockets.serve(handle_client, host, port, max_size=64 * 1024 * 1024):
        await asyncio.Future()


if __name__ == "__main__":
    asyncio.run(main())