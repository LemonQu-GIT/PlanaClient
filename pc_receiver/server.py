import asyncio
import json
import os
import struct
import threading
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
#     AudioClient     -> ws://<pc>:8765/audio       上行麦克风（Whisper 转写）/下行测试音频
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
# websocket -> asyncio.Queue(maxsize=64)，触摸事件独立于帧队列，避免被高频视频帧挤掉
TOUCH_QUEUES = {}

SENSOR_STATS = {"frames": 0, "in_bytes": 0,
                "out_bytes": 0, "t0": time.monotonic()}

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
    print("phone sensor publisher connected")
    try:
        async for message in websocket:
            if isinstance(message, str):
                # 触摸拖动事件（JSON 文本）原样转发给所有订阅端
                try:
                    payload = json.loads(message)
                except ValueError:
                    payload = None
                if isinstance(payload, dict) and payload.get("type") == "touch":
                    _broadcast_touch(message, websocket)
                    continue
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

            _broadcast_sensor_frame(
                metadata, image_bytes, depth_bytes, websocket)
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
    SENSOR_SENDERS[websocket] = asyncio.create_task(
        _sensor_sender(websocket, queue))
    touch_queue = asyncio.Queue(maxsize=64)
    TOUCH_QUEUES[websocket] = touch_queue
    asyncio.create_task(_touch_sender(websocket, touch_queue))
    print(f"sensor subscriber connected (total={len(SENSOR_QUEUES)})")
    try:
        async for message in websocket:
            if isinstance(message, str):
                if message.strip().lower() == "hand-tracker":
                    SENSOR_KINDS[websocket] = "hand-tracker"
                    print(
                        "sensor subscriber identified as hand-tracker (depth stripped)")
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
    STREAM_TASKS[websocket] = asyncio.create_task(
        _stream_sender(websocket, queue))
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
        print(
            f"iphone stream subscriber disconnected (total={len(STREAM_QUEUES)})")


# ---------- 音频链路（iPhone 麦克风 -> Whisper 实时转写；BGM 测试音 -> iPhone） ----------
#
# 独立的 WebSocket 连接（/audio），与传感器视频/触摸完全不在一条 TCP 上：
#   - 大 JPEG 帧只会挤占视频连接的发送队列，永远阻塞不到小音频包（避免队头阻塞）；
#   - PCM 16kHz/16bit/单声道 = 256 kbps，仅为视频流的约 2%，带宽上可忽略。
#
# 上行（iPhone 麦克风，16kHz）：PCM 攒进 ASR 缓冲（有界，超限丢最旧保证实时性），
#   后台线程每攒够 PLANA_ASR_WINDOW 秒就用 openai-whisper 转写一次并打印到控制台；
#   切段时在切点附近找最安静的 20ms 下刀，避免截断词语；按 no_speech_prob 过滤幻觉。
# 下行（测试音频，24kHz）：手机音频接入后，把 PLANA_BGM_PATH 指定的文件解码成
#   24kHz/16bit/单声道 PCM，绝对时钟定速 + 开头 600ms 突发，流式发给 iPhone 播放。

AUDIO_SAMPLE_RATE = int(os.environ.get("PLANA_AUDIO_SR", "16000"))
AUDIO_PHONES = set()                                  # 在线的 iPhone 音频连接
AUDIO_STATS = {"up_bytes": 0, "down_bytes": 0, "t0": time.monotonic()}

# --- Whisper 实时转写 ---
ASR_MODEL = os.environ.get("PLANA_WHISPER_MODEL", "small")
ASR_LANGUAGE = os.environ.get("PLANA_WHISPER_LANGUAGE") or "zh"  # None=自动检测
ASR_MIN_CHUNK_SEC = float(os.environ.get(
    "PLANA_ASR_WINDOW", "4.0"))  # 攒够几秒转写一次
ASR_MAX_CHUNK_SEC = 8.0                               # 单次最多转写 8 秒，长段会拖慢实时性
ASR_BUFFER_MAX_SEC = 30.0                             # 缓冲上限（转写跟不上时丢最旧）
ASR_BUFFER = bytearray()
ASR_LOCK = threading.Lock()
ASR_THREAD = {"started": False}

# --- PC -> iPhone 测试音频 ---
# 下行单独用更高采样率（音乐 16k 会明显发闷）；24k = 384 kbps，带宽仍可忽略。
# iPhone 端 AudioClient.playerFormat 与此对应，两端必须一致。
BGM_SAMPLE_RATE = int(os.environ.get("PLANA_BGM_SR", "24000"))
BGM_PATH = os.environ.get(
    "PLANA_BGM_PATH", r"C:\Users\lemon\Desktop\BGM\優しさの記憶.m4a")
# path -> 24k mono s16 PCM bytes
BGM_PCM_CACHE = {}
BGM_CHUNK_SEC = 0.2                                   # 200ms/块
BGM_BURST_CHUNKS = 3                                  # 开头先突发 600ms，在手机端建立抖动缓冲


def _decode_audio_to_pcm16(path: str, sample_rate: int) -> bytes:
    """用 PyAV 把任意音频文件（m4a/mp3/wav...）解码成指定采样率的 16bit 单声道 PCM。"""
    import av
    container = av.open(path)
    try:
        resampler = av.AudioResampler(
            format="s16", layout="mono", rate=sample_rate)
        chunks = []
        for frame in container.decode(audio=0):
            for out in resampler.resample(frame):
                chunks.append(bytes(out.planes[0]))
        return b"".join(chunks)
    finally:
        container.close()


def _ensure_asr_thread() -> None:
    """首台手机接入时启动 Whisper 转写线程（模型加载也在该线程，不阻塞事件循环）。"""
    if ASR_THREAD["started"]:
        return
    ASR_THREAD["started"] = True
    threading.Thread(target=_asr_loop, daemon=True, name="whisper-asr").start()


def _find_quiet_cut(samples, target: int, search_sec: float = 0.5) -> int:
    """在目标切点 ±0.5s 内找能量最低的 20ms 窗口下刀，避免把词拦腰截断。"""
    import numpy as np
    win = int(0.02 * AUDIO_SAMPLE_RATE)
    search = int(search_sec * AUDIO_SAMPLE_RATE)
    lo = max(0, target - search)
    hi = min(len(samples), target + search)
    if hi - lo <= win:
        return min(target, len(samples))
    best, best_energy = target, None
    for start in range(lo, hi - win, win):
        energy = float(np.abs(samples[start:start + win]).mean())
        if best_energy is None or energy < best_energy:
            best_energy, best = energy, start + win
    return best


def _asr_loop() -> None:
    try:
        import numpy as np
        import whisper
    except Exception as error:
        print(f"whisper unavailable (pip install openai-whisper): {error}")
        return
    print(f"whisper: loading model '{ASR_MODEL}' ...")
    try:
        model = whisper.load_model(ASR_MODEL)
    except Exception as error:
        print(f"whisper load failed: {error}")
        return
    device = next(model.parameters()).device
    print(
        f"whisper: model '{ASR_MODEL}' ready on {device}, window={ASR_MIN_CHUNK_SEC}s")

    while True:
        time.sleep(0.25)
        with ASR_LOCK:
            buffered_sec = len(ASR_BUFFER) // 2 / AUDIO_SAMPLE_RATE
            if buffered_sec < ASR_MIN_CHUNK_SEC:
                continue
            take_sec = min(buffered_sec, ASR_MAX_CHUNK_SEC)
            samples = np.frombuffer(
                bytes(ASR_BUFFER[:int(take_sec * AUDIO_SAMPLE_RATE) * 2]), dtype=np.int16)
            # 先在安静处切下刀，再把这段从缓冲移除
            cut = _find_quiet_cut(samples, len(samples))
            cut -= cut % 2  # 保持偶数字节边界
            segment = bytes(ASR_BUFFER[:cut * 2])
            del ASR_BUFFER[:cut * 2]
        if len(segment) < int(1.0 * AUDIO_SAMPLE_RATE) * 2:
            continue  # 太短的尾巴不值得一次转写
        # whisper 接收 float32 归一化波形
        audio = np.frombuffer(segment, dtype=np.int16).astype(
            np.float32) / 32768.0
        try:
            result = model.transcribe(
                audio,
                language=ASR_LANGUAGE,
                fp16=(device.type == "cuda"),
                condition_on_previous_text=False,  # 分段转写必须关掉，否则会复读/幻觉循环
            )
        except Exception as error:
            print(f"whisper transcribe error: {error}")
            continue
        # 过滤幻觉：no_speech_prob 高的段落基本是静音/噪声里编出来的字
        kept = [s for s in result.get("segments", []) if s.get(
            "no_speech_prob", 0.0) < 0.6]
        text = " ".join(s["text"].strip() for s in kept).strip()
        if text:
            lang = result.get("language", "?")
            print(f"[ASR] ({lang}) {text}")


async def _bgm_stream_task(websocket) -> None:
    """把测试音频按实时节奏发给 iPhone。

    节奏用绝对时钟推进（next_t += 0.2），而不是每轮固定 sleep(0.2)：
    后者每轮的开销会累计漂移，实际速率永远略慢于实时，手机端缓冲越放越空，
    表现为越听越卡。开头先不发 sleep 连发 600ms，在手机播放队列里预置抖动缓冲，
    之后 WiFi 的几十毫秒抖动都被这份缓冲吸收，不会再出现空拍。"""
    try:
        if BGM_PATH not in BGM_PCM_CACHE:
            BGM_PCM_CACHE[BGM_PATH] = await asyncio.to_thread(
                _decode_audio_to_pcm16, BGM_PATH, BGM_SAMPLE_RATE)
        pcm = BGM_PCM_CACHE[BGM_PATH]
    except Exception as error:
        print(f"bgm decode failed ({BGM_PATH}): {error}")
        return

    duration = len(pcm) / 2 / BGM_SAMPLE_RATE
    chunk = int(BGM_SAMPLE_RATE * 2 * BGM_CHUNK_SEC)     # 200ms @ 24k s16 mono
    print(
        f"bgm streaming to phone: {os.path.basename(BGM_PATH)} ({duration:.1f}s, {BGM_SAMPLE_RATE} Hz)")
    loop = asyncio.get_running_loop()
    next_t = loop.time()
    sent_chunks = 0
    for offset in range(0, len(pcm), chunk):
        if websocket not in AUDIO_PHONES:
            return
        piece = pcm[offset:offset + chunk]
        try:
            await websocket.send(piece)
        except Exception:
            return
        AUDIO_STATS["down_bytes"] += len(piece)
        sent_chunks += 1
        if sent_chunks > BGM_BURST_CHUNKS:
            next_t += BGM_CHUNK_SEC
            delay = next_t - loop.time()
            if delay > 0:
                await asyncio.sleep(delay)
    print("bgm streaming finished")


async def _handle_audio_phone(websocket) -> None:
    """iPhone 音频端点（/audio）：上行麦克风 PCM -> Whisper 转写打印；下行 BGM 测试音。"""
    print("phone audio connected")
    AUDIO_PHONES.add(websocket)
    _ensure_asr_thread()
    # bgm_task = asyncio.create_task(_bgm_stream_task(websocket))
    try:
        async for message in websocket:
            if isinstance(message, bytes) and message:
                with ASR_LOCK:
                    ASR_BUFFER.extend(message)
                    # 转写跟不上时丢最旧的，保证永远处理"现在"说的话而不是积压
                    max_bytes = int(ASR_BUFFER_MAX_SEC * AUDIO_SAMPLE_RATE) * 2
                    if len(ASR_BUFFER) > max_bytes:
                        del ASR_BUFFER[:len(ASR_BUFFER) - max_bytes]
                AUDIO_STATS["up_bytes"] += len(message)
    except ConnectionClosed as error:
        print(f"phone audio closed: code={error.code}")
    finally:
        # bgm_task.cancel()
        AUDIO_PHONES.discard(websocket)
        print("phone audio disconnected")


# ---------- 路由与统计 ----------

async def handle(websocket):
    path = websocket.request.path
    if path.endswith("/publish"):
        await _handle_stream_producer(websocket)
    elif path.endswith("/subscribe"):
        await _handle_stream_subscriber(websocket)
    elif path.endswith("/phone"):
        await _handle_sensor_producer(websocket)
    elif path.endswith("/audio"):
        await _handle_audio_phone(websocket)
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
            print(
                f"sensor relay: {fps:.1f} fps | phone->PC {in_mbps:.1f} Mbps | PC->clients {out_mbps:.1f} Mbps")
            SENSOR_STATS.update(frames=0, in_bytes=0, out_bytes=0, t0=now)
        rdt = now - STREAM_STATS["t0"]
        if rdt > 0 and STREAM_STATS["frames"] > 0:
            fps = STREAM_STATS["frames"] / rdt
            avg_kb = STREAM_STATS["bytes"] / STREAM_STATS["frames"] / 1024
            mbps = STREAM_STATS["bytes"] * 8 / rdt / 1e6
            print(
                f"stream relay: {fps:.1f} fps, avg {avg_kb:.0f} KB/frame, {mbps:.1f} Mbps")
            STREAM_STATS.update(frames=0, bytes=0, t0=now)
        adt = now - AUDIO_STATS["t0"]
        if adt > 0 and (AUDIO_STATS["up_bytes"] > 0 or AUDIO_STATS["down_bytes"] > 0):
            up_kbps = AUDIO_STATS["up_bytes"] * 8 / adt / 1e3
            down_kbps = AUDIO_STATS["down_bytes"] * 8 / adt / 1e3
            print(
                f"audio relay: phone->PC {up_kbps:.0f} kbps | PC->phone {down_kbps:.0f} kbps")
            AUDIO_STATS.update(up_bytes=0, down_bytes=0, t0=now)


async def main() -> None:
    host = os.environ.get("PLANA_WS_HOST", "0.0.0.0")
    port = int(os.environ.get("PLANA_WS_PORT", "8765"))
    print(f"unified relay listening on ws://{host}:{port}")
    print("  phone  publishes sensors to       /phone")
    print("  godot / hand-tracker subscribe    /sensor")
    print("  godot publishes return stream to  /publish")
    print("  phone subscribes return stream at /subscribe")
    print("  phone audio (asr+test bgm) at     /audio")
    # compression=None：默认的 permessage-deflate 会对 JPEG/深度载荷逐帧做空转压缩，
    # CPU 开销大而 JPEG 几乎压不动；深度压缩改在转发时显式完成。
    async with websockets.serve(handle, host, port, max_size=64 * 1024 * 1024, compression=None):
        await asyncio.gather(asyncio.Future(), _stats_task())


if __name__ == "__main__":
    asyncio.run(main())
