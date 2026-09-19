import asyncio
import os
import threading
import time

from websockets.exceptions import ConnectionClosed

# 音频链路（iPhone 麦克风 -> Whisper 实时转写；BGM 测试音 -> iPhone）
#
# 独立的 WebSocket 连接（/audio），与传感器视频/触摸完全不在一条 TCP 上：
#   - 大 JPEG 帧只会挤占视频连接的发送队列，永远阻塞不到小音频包（避免队头阻塞）；
#   - PCM 16kHz/16bit/单声道 = 256 kbps，仅为视频流的约 2%，带宽上可忽略。
#
# 上行（iPhone 麦克风，16kHz）：PCM 攒进 ASR 缓冲（有界，超限丢最旧保证实时性），
#   后台线程每攒够 PLANA_ASR_WINDOW 秒就用 openai-whisper 转写一次并打印到控制台；
#   切段时在切点附近找最安静的 20ms 下刀，避免截断词语；按 no_speech_prob 过滤幻觉。
# 下行（测试音频，48kHz）：手机音频接入后，把 PLANA_BGM_PATH 指定的文件解码成
#   48kHz/16bit/双声道 PCM，整段发给 iPhone 播放。

AUDIO_SAMPLE_RATE = int(os.environ.get("PLANA_AUDIO_SR", "16000"))
AUDIO_PHONES = set()                                  # 在线的 iPhone 音频连接
# websocket -> 当前整段音频确认 Future
AUDIO_ACKS = {}
AUDIO_ASR_MUTED = set()                               # 下行播放期间屏蔽回声上行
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
# 下行使用 48kHz/16bit/stereo PCM = 1536 kbps，保留 TTS 高频和左右声道。
# iPhone 端 AudioClient.playerFormat 与此对应，两端必须一致。
BGM_SAMPLE_RATE = int(os.environ.get("PLANA_BGM_SR", "48000"))
BGM_PATH = os.environ.get(
    "PLANA_BGM_PATH", r"C:\Users\lemon\Desktop\BGM\優しさの記憶.m4a")
# path -> 48k stereo s16 PCM bytes
BGM_PCM_CACHE = {}
BGM_CHUNK_SEC = 0.2                                   # 200ms/块
BGM_BURST_CHUNKS = 3                                  # 兼容旧配置，整段发送模式不使用
AUDIO_MESSAGE_CHUNK_BYTES = 128 * 1024                # 网络分块，手机端收到后再整段播放


def _decode_av(source, sample_rate: int, channels: int = 1) -> bytes:
    """用 PyAV 解码并重采样成 16bit PCM；上行默认单声道，下行可用双声道。"""
    import av
    container = av.open(source)
    try:
        layout = "stereo" if channels == 2 else "mono"
        resampler = av.AudioResampler(
            format="s16", layout=layout, rate=sample_rate)
        chunks = []
        for frame in container.decode(audio=0):
            for out in resampler.resample(frame):
                chunks.append(bytes(out.planes[0]))
        return b"".join(chunks)
    finally:
        container.close()


def _decode_audio_to_pcm16(path: str, sample_rate: int, channels: int = 1) -> bytes:
    """用 PyAV 把任意音频文件解码成指定采样率和声道数的 16bit PCM。"""
    return _decode_av(path, sample_rate, channels)


def decode_audio_bytes_to_pcm16(source, sample_rate: int, channels: int = 1) -> bytes:
    """内存音频 -> 指定采样率和声道数的 16bit PCM。"""
    return _decode_av(source, sample_rate, channels)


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


def _rms(chunk: bytes) -> float:
    """s16 PCM 块的 RMS 音量，归一化到 0..1（用于口型等实时驱动）。"""
    import array
    import math
    samples = array.array("h")  # int16，解码输出为小端，x86/ARM 均原生一致
    samples.frombytes(chunk[:len(chunk) // 2 * 2])
    if not samples:
        return 0.0
    acc = 0.0
    for value in samples:
        acc += float(value) * value
    return min(1.0, math.sqrt(acc / len(samples)) / 32768.0)


async def _pcm_stream_task(websocket, pcm: bytes, label: str,
                           volume_callback=None) -> bool:
    """把一整段 PCM 分成小消息发给手机，手机收齐后作为一个 buffer 播放。

    手机完整收到并排入播放器后回 audio_ok。这样网络包边界不会再成为播放
    边界，播放器也不会在下一段 PCM 到达前出现短暂断粮。
    """
    bytes_per_frame = 2 * 2  # s16 * stereo channels
    duration = len(pcm) / bytes_per_frame / BGM_SAMPLE_RATE
    print(f"{label} sending whole audio: {duration:.1f}s, {BGM_SAMPLE_RATE} Hz")
    loop = asyncio.get_running_loop()
    if websocket not in AUDIO_PHONES:
        return False
    ack = loop.create_future()
    AUDIO_ACKS[websocket] = ack
    AUDIO_ASR_MUTED.add(websocket)
    with ASR_LOCK:
        ASR_BUFFER.clear()
    try:
        await websocket.send(f"audio_begin:{len(pcm)}")
        for offset in range(0, len(pcm), AUDIO_MESSAGE_CHUNK_BYTES):
            await websocket.send(pcm[offset:offset + AUDIO_MESSAGE_CHUNK_BYTES])
        AUDIO_STATS["down_bytes"] += len(pcm)
        await asyncio.wait_for(ack, timeout=max(5.0, duration + 2.0))
    except asyncio.CancelledError:
        AUDIO_ASR_MUTED.discard(websocket)
        return False
    except Exception:
        AUDIO_ASR_MUTED.discard(websocket)
        return False
    finally:
        if AUDIO_ACKS.get(websocket) is ack:
            AUDIO_ACKS.pop(websocket, None)

    # 音频已在手机端排队后，再按音频时钟驱动口型，避免回调瞬间连发。
    if volume_callback is not None:
        chunk = int(BGM_SAMPLE_RATE * bytes_per_frame * BGM_CHUNK_SEC)
        next_t = loop.time()
        for offset in range(0, len(pcm), chunk):
            try:
                await volume_callback(_rms(pcm[offset:offset + chunk]))
            except Exception as error:
                print(f"{label} volume callback error: {error}")
            next_t += BGM_CHUNK_SEC
            delay = next_t - loop.time()
            if delay > 0:
                await asyncio.sleep(delay)
    else:
        await asyncio.sleep(duration)
    AUDIO_ASR_MUTED.discard(websocket)
    return True


async def stream_pcm_to_phones(pcm: bytes, label: str = "audio",
                               volume_callback=None) -> int:
    """把一段 48k s16 stereo PCM 整段推给当前所有在线手机，
    返回完整送达的连接数（0 = 手机音频未接入 /audio）。
    volume_callback 每块回调一次 RMS 音量（按连接各回调一次，通常只有一台手机）。"""
    tasks = [asyncio.create_task(_pcm_stream_task(ws, pcm, label, volume_callback))
             for ws in list(AUDIO_PHONES)]
    if not tasks:
        return 0
    results = await asyncio.gather(*tasks)
    return sum(1 for ok in results if ok)


async def _bgm_stream_task(websocket) -> None:
    """把测试音频按实时节奏发给 iPhone（BGM 解码 + 缓存后走通用推流）。"""
    try:
        if BGM_PATH not in BGM_PCM_CACHE:
            BGM_PCM_CACHE[BGM_PATH] = await asyncio.to_thread(
                _decode_audio_to_pcm16, BGM_PATH, BGM_SAMPLE_RATE, 2)
        pcm = BGM_PCM_CACHE[BGM_PATH]
    except Exception as error:
        print(f"bgm decode failed ({BGM_PATH}): {error}")
        return

    ok = await _pcm_stream_task(
        websocket, pcm, f"bgm({os.path.basename(BGM_PATH)})", None)
    if ok:
        print("bgm streaming finished")


async def _handle_audio_phone(websocket) -> None:
    """iPhone 音频端点（/audio）：上行麦克风 PCM -> Whisper 转写打印；下行 BGM 测试音。"""
    print("phone audio connected")
    AUDIO_PHONES.add(websocket)
    _ensure_asr_thread()
    # bgm_task = asyncio.create_task(_bgm_stream_task(websocket))
    try:
        async for message in websocket:
            if isinstance(message, str) and message == "audio_ok":
                ack = AUDIO_ACKS.get(websocket)
                if ack is not None and not ack.done():
                    ack.set_result(True)
            elif isinstance(message, bytes) and message:
                if websocket in AUDIO_ASR_MUTED:
                    continue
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
        AUDIO_ASR_MUTED.discard(websocket)
        ack = AUDIO_ACKS.pop(websocket, None)
        if ack is not None and not ack.done():
            ack.cancel()
        print("phone audio disconnected")
