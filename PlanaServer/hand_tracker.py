import asyncio
import json
import struct
import time
from pathlib import Path

import cv2
import numpy as np
import websockets
from websockets.exceptions import ConnectionClosed

from relay.config_util import load_config
from relay.log_util import log

import mediapipe as mp
from mediapipe.tasks import python as mp_python
from mediapipe.tasks.python import vision

# 连接到统一中继服务器（server.py，单端口 8765），订阅 iPhone 相机帧
_cfg = load_config()
RELAY_URL = str(_cfg["sensor"]["url"])
# 供 Godot 连接的手部关键点推送服务
HAND_HOST = str(_cfg["hand_tracker"]["host"])
HAND_PORT = int(_cfg["hand_tracker"]["port"])
# MediaPipe HandLandmarker 模型（首次运行前需放到本目录）
MODEL_PATH = (Path(__file__).resolve().parent / "models" /
              "tensorflow" / _cfg["hand_tracker"]["model"])
# 丢弃积压帧时，每次探测 socket 是否还有新帧的等待时间（秒）
DRAIN_TIMEOUT = 0.005

HAND_CLIENTS = set()


def parse_packet(message: bytes):
    """解析与 server.py 相同的二进制包：4 字节元数据长度 + JSON + JPEG。"""
    if len(message) < 4:
        raise ValueError("binary packet is shorter than metadata header")

    metadata_size = struct.unpack(">I", message[:4])[0]
    metadata_start = 4
    metadata_end = metadata_start + metadata_size
    metadata = json.loads(message[metadata_start:metadata_end])

    image_start = metadata_end
    image_end = image_start + metadata["imageByteCount"]
    image_bytes = message[image_start:image_end]

    return metadata, image_bytes


async def _receive_latest(ws):
    """读取最新一帧：丢弃积压的旧帧，只保留最新，避免处理延迟逐帧累积。"""
    message = await ws.recv()
    while isinstance(message, str):
        message = await ws.recv()

    dropped = 0
    while True:
        try:
            nxt = await asyncio.wait_for(ws.recv(), timeout=DRAIN_TIMEOUT)
            if isinstance(nxt, str):
                continue
            message = nxt
            dropped += 1
        except asyncio.TimeoutError:
            return message, dropped
        except ConnectionClosed:
            return message, dropped


async def broadcast_hands(text: str) -> None:
    dead = []
    for ws in list(HAND_CLIENTS):
        try:
            await ws.send(text)
        except Exception:
            dead.append(ws)
    for ws in dead:
        HAND_CLIENTS.discard(ws)


async def handle_hands_client(websocket):
    if websocket.request.path.endswith("/probe"):
        # PlanaDesktop ServiceProbe 的连通性探测：握手完成即算在线，
        # 不计入客户端数也不打连上/断开日志
        return
    HAND_CLIENTS.add(websocket)
    log(
        f"godot hand client connected (total={len(HAND_CLIENTS)})", "INFO", save=False)
    try:
        async for _ in websocket:
            pass
    except ConnectionClosed:
        pass
    finally:
        HAND_CLIENTS.discard(websocket)
        log(
            f"godot hand client disconnected (total={len(HAND_CLIENTS)})", "INFO", save=False)


async def hand_server() -> None:
    # compression=None：关键点 JSON 很小，压缩收益可忽略，省掉逐帧 deflate CPU
    async with websockets.serve(handle_hands_client, HAND_HOST, HAND_PORT, max_size=4 * 1024 * 1024, compression=None):
        await asyncio.Future()


def build_payload(result, width: int, height: int, timestamp: float) -> dict:
    hands_out = []
    if result.hand_landmarks:
        for idx, landmarks in enumerate(result.hand_landmarks):
            hand = {"landmarks": [
                [float(lm.x), float(lm.y), float(lm.z)] for lm in landmarks]}
            # 米制世界关键点（原点在手部几何中心）：图像坐标在手指向相机时会透视
            # 缩短，捏合判定改用它才能区分「真捏合」和「手竖着朝屏幕的假性接近」
            if result.hand_world_landmarks and idx < len(result.hand_world_landmarks):
                hand["world_landmarks"] = [
                    [float(lm.x), float(lm.y), float(lm.z)]
                    for lm in result.hand_world_landmarks[idx]]
            if result.handedness and idx < len(result.handedness) and len(result.handedness[idx]) > 0:
                cat = result.handedness[idx][0]
                hand["handedness"] = cat.category_name
                hand["score"] = float(cat.score)
            hands_out.append(hand)

    return {
        "timestamp": timestamp,
        "width": width,
        "height": height,
        "hands": hands_out,
    }


async def run_tracker() -> None:
    if not MODEL_PATH.exists():
        log(f"缺少模型文件：{MODEL_PATH}\n"
            "请下载 hand_landmarker.task 到本目录：\n"
            "https://storage.googleapis.com/mediapipe-models/hand_landmarker/hand_landmarker/float16/latest/hand_landmarker.task",
            "ERROR")
        return

    base_options = mp_python.BaseOptions(model_asset_path=str(MODEL_PATH))
    options = vision.HandLandmarkerOptions(
        base_options=base_options,
        running_mode=vision.RunningMode.VIDEO,
        num_hands=2,
        min_hand_detection_confidence=0.5,
        min_hand_presence_confidence=0.5,
        min_tracking_confidence=0.5,
    )
    detector = vision.HandLandmarker.create_from_options(options)
    log("HandLandmarker ready", "INFO")

    # MediaPipe VIDEO 模式要求时间戳严格单调递增（相等也会报错）。
    # Windows 的 time.monotonic() 粒度约 15.6ms，两帧落在同一 tick 时
    # 毫秒值相同，触发 "Input timestamp must be monotonically increasing"。
    # 用高精度 perf_counter，并保证每次至少 +1ms 双保险。
    last_ts_ms = 0

    while True:
        try:
            # compression=None：JPEG 载荷逐帧 deflate 空转，纯耗 CPU（见 server.py）
            async with websockets.connect(RELAY_URL, max_size=64 * 1024 * 1024, compression=None) as relay:
                # 身份标识：让 server.py 把本连接标记为 hand-tracker，
                # 转发时剥离深度载荷（MediaPipe 只需要 JPEG）
                await relay.send("hand-tracker")
                log(f"hand tracker connected to {RELAY_URL}", "INFO")
                processed = 0
                dropped_total = 0
                last_report = time.monotonic()
                while True:
                    # 只处理最新一帧，丢弃积压的旧帧，保证实时性
                    message, dropped = await _receive_latest(relay)
                    if isinstance(message, str):
                        continue
                    try:
                        metadata, image_bytes = parse_packet(message)
                    except (ValueError, KeyError):
                        continue

                    encoded = np.frombuffer(image_bytes, dtype=np.uint8)
                    bgr = cv2.imdecode(encoded, cv2.IMREAD_COLOR)
                    if bgr is None:
                        continue

                    rgb = cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB)
                    mp_image = mp.Image(
                        image_format=mp.ImageFormat.SRGB, data=rgb)
                    now_ms = int(time.perf_counter() * 1000)
                    if now_ms <= last_ts_ms:
                        now_ms = last_ts_ms + 1
                    last_ts_ms = now_ms
                    result = detector.detect_for_video(mp_image, now_ms)

                    payload = build_payload(
                        result,
                        bgr.shape[1],
                        bgr.shape[0],
                        float(metadata.get("timestamp", 0.0)),
                    )
                    if HAND_CLIENTS:
                        await broadcast_hands(json.dumps(payload, separators=(",", ":")))

                    processed += 1
                    dropped_total += dropped
                    now = time.monotonic()
                    if now - last_report >= 2.0:
                        fps = processed / (now - last_report)
                        log(f"hand tracker: {fps:.1f} fps, dropped {dropped_total} frames",
                            "INFO", save=False)
                        processed = 0
                        dropped_total = 0
                        last_report = now
        except (ConnectionClosed, OSError) as error:
            log(f"relay connection lost: {error}; retrying in 2s",
                "WARNING", save=False)
            await asyncio.sleep(2.0)


async def main() -> None:
    print(f"hand keypoint server listening on ws://{HAND_HOST}:{HAND_PORT}")
    await asyncio.gather(hand_server(), run_tracker())


if __name__ == "__main__":
    asyncio.run(main())
