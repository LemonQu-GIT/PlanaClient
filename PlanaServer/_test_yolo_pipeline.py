"""端到端联调：伪造一帧 /phone 数据，验证 relay -> yolo_api 的深度/位姿/marker 链路。

前置：
  1) python server.py
  2) python yolo_api.py
运行：
  python _test_yolo_pipeline.py
然后：
  curl http://127.0.0.1:8769/snapshot
"""
from __future__ import annotations

import asyncio
import json
import os
import struct

import cv2
import numpy as np
import websockets


def make_frame() -> bytes:
    # 优先用 ultralytics 自带的 bus.jpg（能真的检出 bus/person），没有就画灰图
    bus = ("C:/Users/lemon/.conda/envs/pro/Lib/site-packages/"
           "ultralytics/assets/bus.jpg")
    image = cv2.imread(bus) if os.path.exists(bus) else None
    if image is None:
        image = np.full((1280, 960, 3), 160, dtype=np.uint8)
        cv2.rectangle(image, (380, 900), (580, 1100), (40, 40, 40), -1)
    height, width = image.shape[:2]
    ok, jpeg = cv2.imencode(".jpg", image, [int(cv2.IMWRITE_JPEG_QUALITY), 85])
    assert ok
    jpeg_bytes = jpeg.tobytes()

    depth = np.full((192, 256), 2.0, dtype=np.float16).tobytes()

    identity = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
    marker = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, -1, 1]
    metadata = {
        "timestamp": 0.0,
        "camera": {
            "width": width,
            "height": height,
            "rawWidth": width,
            "rawHeight": height,
            "intrinsics": {"values": [
                width * 0.7, 0, 0, 0, width * 0.7, 0,
                width / 2, height / 2, 1]},
            "transform": {"values": identity},
            "pose": {"position": [0, 0, 0],
                     "quaternion": [0, 0, 0, 1]},
        },
        "trackingState": "Normal",
        "imageByteCount": len(jpeg_bytes),
        "depth": {"width": 256, "height": 192, "encoding": "float16"},
        "depthByteCount": len(depth),
        "marker": {
            "id": "plana-room-marker-v1",
            "transform": {"values": marker},
            "visible": True,
            "physicalWidth": 0.2,
            "age": 0.1,
        },
    }
    meta = json.dumps(metadata, separators=(",", ":")).encode("utf-8")
    return struct.pack(">I", len(meta)) + meta + jpeg_bytes + depth


async def main() -> None:
    packet = make_frame()
    async with websockets.connect("ws://127.0.0.1:8765/phone",
                                  compression=None) as ws:
        for _ in range(3):
            await ws.send(packet)
            await asyncio.sleep(0.6)
    print(f"sent {len(packet)} bytes x3")


if __name__ == "__main__":
    asyncio.run(main())
