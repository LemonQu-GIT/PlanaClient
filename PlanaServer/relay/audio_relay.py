import asyncio
import json
import os
import threading
import time
from collections import deque

from websockets.exceptions import ConnectionClosed

from relay.config_util import load_config
from relay import events
from relay.log_util import log

# 音频链路（iPhone 麦克风 -> Whisper 整句转写；TTS/测试音 -> iPhone）
#
# 独立的 WebSocket 连接（/audio），与传感器视频/触摸完全不在一条 TCP 上：
#   - 大 JPEG 帧只会挤占视频连接的发送队列，永远阻塞不到小音频包（避免队头阻塞）。
#
# 上行（iPhone 麦克风，16kHz）：手机端做音量 VAD——持续监测 RMS，超过阈值认为
#   开口说话（连同之前 2s 的预滚缓冲一起算这句话），低于阈值持续几秒判为说完。
#   每句话一次性上传：文本 "asr_begin:<总字节数>" -> 二进制分块 -> 文本 "asr_end"。
#   本端收齐后入队，后台线程用 openai-whisper 整句转写；转写文本除了打印，
#   还会经 relay/events.py 投给 AI 主循环（作为用户说话触发 AI 决策）。按
#   no_speech_prob 过滤幻觉。整句转写没有窗口切词问题；转写节奏由手机端
#   VAD 的静默判定决定，积压超过几句时丢最旧保证对话实时性。
# 下行（TTS/测试音频，48kHz/16bit/双声道 PCM）：整段分块发给 iPhone，手机
#   收齐后经 AVAudioEngine 一次排入播放。局域网带宽充裕（约 1.5Mbps，仅为
#   视频流的几十分之一），不做有损压缩——少一层编解码就少一类音质问题。

_config = load_config()
AUDIO_SAMPLE_RATE = int(_config["audio"]["sample_rate"])
AUDIO_PHONES = set()                                  # 在线的 iPhone 音频连接
# websocket -> 当前整段音频确认 Future
AUDIO_ACKS = {}
AUDIO_ASR_MUTED = set()                               # 下行播放期间屏蔽回声上行
AUDIO_STATS = {"up_bytes": 0, "down_bytes": 0, "t0": time.monotonic()}

# --- Whisper 整句转写（切段在手机端 VAD 完成）---
# large-v3-turbo：large-v3 的蒸馏版（解码器 32 层减到 4 层），中文准确率接近
# large-v3、速度快一个量级；推理约占 6GB 显存，显存吃紧时把 config.json 的
# audio.asr_model 设为 small 回退（openai-whisper 20240930 之前的版本不认 turbo）。
ASR_MODEL = str(_config["audio"].get("asr_model", "large-v3-turbo"))
ASR_LANGUAGE = str(_config["audio"].get("asr_language") or "zh")  # None=自动检测
ASR_QUEUE_MAX = 4                                     # 待转写整句积压上限，超过丢最旧
ASR_QUEUE = deque()                                   # 说完的整句 PCM（16k s16 mono bytes）
ASR_LOCK = threading.Lock()
ASR_THREAD = {"started": False}
# websocket -> 正在上传的整句 {"buf": bytearray, "expect": 声明的总字节数}
ASR_PENDING = {}

# --- PC -> iPhone 测试音频 ---
# 下行直接发 48kHz/16bit/stereo PCM（约 1.5Mbps），局域网带宽可忽略。
BGM_SAMPLE_RATE = int(_config["audio"].get("bgm_sample_rate", 48000))
BGM_PATH = str(_config["audio"].get(
    "bgm_path", r"C:\Users\lemon\Desktop\BGM\優しさの記憶.m4a"))
# path -> 48k stereo s16 PCM bytes（编码前缓存）
BGM_PCM_CACHE = {}

BGM_CHUNK_SEC = 0.2                                   # 200ms/块
BGM_BURST_CHUNKS = 3                                  # 兼容旧配置，整段发送模式不使用
AUDIO_MESSAGE_CHUNK_BYTES = 128 * 1024                # 网络分块，手机端收到后再整段播放
PCM_CHANNELS = 2
FADE_EDGE_MS = 5.0                                    # 段首/段尾淡入淡出时长


def _decode_av(source, sample_rate: int, channels: int = 1) -> bytes:
    """PyAV 解码 -> 原始采样率 mono s16 -> soxr VHQ 重采样 -> 目标采样率 PCM。

    重采样绝不交给 av.AudioResampler（libswresample）：实测它在 44.1k->48k
    非整数倍转换的瞬态附近引入可闻咔哒声（|dx|>6000 的大跳变 4 -> 14 处，
    PC 直放同样可闻）；soxr VHQ 与源文件听感一致（大跳变 1 处，即源里原有）。
    解码阶段 swr 仅做 s16/mono/原采样率的格式归一（对 mono 源数值直通）。
    声道展开用复制（mono -> stereo），是纯线性操作无伪影。
    """
    import av
    import numpy as np
    import soxr

    container = av.open(source)
    try:
        src_rate = container.streams.audio[0].codec_context.sample_rate
        resampler = av.AudioResampler(
            format="s16", layout="mono", rate=src_rate)
        chunks = []
        for frame in container.decode(audio=0):
            for out in resampler.resample(frame):
                chunks.append(bytes(out.planes[0]))
    finally:
        container.close()
    mono = np.frombuffer(b"".join(chunks), dtype=np.int16)
    if src_rate != sample_rate:
        data = mono.astype(np.float32) / 32768.0
        data = soxr.resample(data, src_rate, sample_rate, quality="VHQ")
        mono = np.clip(data * 32768.0, -32768, 32767).astype(np.int16)
    if channels == 2:
        stereo = np.empty(len(mono) * 2, dtype=np.int16)
        stereo[0::2] = mono
        stereo[1::2] = mono
        return stereo.tobytes()
    return mono.tobytes()


def _decode_audio_to_pcm16(path: str, sample_rate: int, channels: int = 1) -> bytes:
    """用 PyAV 把任意音频文件解码成指定采样率和声道数的 16bit PCM。"""
    return _decode_av(path, sample_rate, channels)


def decode_audio_bytes_to_pcm16(source, sample_rate: int, channels: int = 1) -> bytes:
    """内存音频 -> 指定采样率和声道数的 16bit PCM。"""
    return _decode_av(source, sample_rate, channels)


def _fade_edges(pcm: bytes, sample_rate: int, channels: int = PCM_CHANNELS,
                fade_ms: float = FADE_EDGE_MS) -> bytes:
    """段首/段尾短余弦淡入淡出，避免整段 PCM 在非零振幅处硬起硬止的点击声。

    只处理首尾：整段传输模式下中途没有切点。旧版 _remove_pcm_clicks 的
    静音/有声边沿检测（按"单样本"能量从 <=128 跳到 >=512 判定）在真实
    语音上每秒触发上千次（摩擦音与零交叉附近的高斜率样本），等效于对
    整段音频做 kHz 级幅度调制——实测参考音频 9.9s 触发 11292 次，是
    下行音质"很糟糕"的主要来源，已删除。
    """
    import array
    import math

    frame_bytes = 2 * channels
    if len(pcm) < frame_bytes * 2:
        return pcm
    samples = array.array("h")
    samples.frombytes(pcm[:len(pcm) - len(pcm) % frame_bytes])
    frame_count = len(samples) // channels
    fade = min(max(1, int(sample_rate * fade_ms / 1000.0)), frame_count // 2)
    for i in range(fade):
        gain = 0.5 - 0.5 * math.cos(math.pi * (i + 1) / fade)
        for channel in range(channels):
            head = i * channels + channel
            samples[head] = int(samples[head] * gain)
            tail = (frame_count - 1 - i) * channels + channel
            samples[tail] = int(samples[tail] * gain)
    return samples.tobytes()


def _ensure_asr_thread() -> None:
    """首台手机接入时启动 Whisper 转写线程（模型加载也在该线程，不阻塞事件循环）。"""
    if ASR_THREAD["started"]:
        return
    ASR_THREAD["started"] = True
    threading.Thread(target=_asr_loop, daemon=True, name="whisper-asr").start()


def _asr_loop() -> None:
    try:
        import numpy as np
        import whisper
    except Exception as error:
        log(f"whisper unavailable (pip install openai-whisper): {error}", "ERROR")
        return
    log(f"whisper: loading model '{ASR_MODEL}' ...", "INFO")
    try:
        model = whisper.load_model(ASR_MODEL)
    except Exception as error:
        log(f"whisper load failed: {error}", "ERROR")
        return
    device = next(model.parameters()).device
    log(f"whisper: model '{ASR_MODEL}' ready on {device} (whole-utterance mode)", "INFO")

    while True:
        time.sleep(0.25)
        with ASR_LOCK:
            segment = ASR_QUEUE.popleft() if ASR_QUEUE else None
        if segment is None:
            continue
        # whisper 接收 float32 归一化波形
        audio = np.frombuffer(segment, dtype=np.int16).astype(
            np.float32) / 32768.0
        try:
            result = model.transcribe(
                audio,
                language=ASR_LANGUAGE,
                fp16=(device.type == "cuda"),
                condition_on_previous_text=False,  # 整句独立转写，避免复读/幻觉循环
            )
        except Exception as error:
            log(f"whisper transcribe error: {error}", "ERROR")
            events.notify_speech_settled()   # 这句转写失败，解除管线占位
            continue
        # 过滤幻觉：no_speech_prob 高的段落基本是静音/噪声里编出来的字
        kept = [s for s in result.get("segments", []) if s.get(
            "no_speech_prob", 0.0) < 0.6]
        text = " ".join(s["text"].strip() for s in kept).strip()
        if text:
            lang = result.get("language", "?")
            log(f"[ASR] ({lang}) {text}", "EVENT")
            # 转写文本投给 AI 主循环（内部刷新去抖窗口并解除管线占位）
            events.push_user_message(text)
        else:
            events.notify_speech_settled()   # 全被幻觉过滤，没有文本产出


def _enqueue_utterance(pcm: bytes) -> None:
    """说完的一句入队等待转写；转写跟不上时丢最旧，保证回应用的是最近说的话。"""
    with ASR_LOCK:
        while len(ASR_QUEUE) >= ASR_QUEUE_MAX:
            dropped = ASR_QUEUE.popleft()
            log(f"asr: queue full, dropped oldest utterance "
                f"({len(dropped) // 2 // AUDIO_SAMPLE_RATE}s)", "WARNING", save=False)
            events.notify_speech_settled()   # 被挤掉的这句走不到转写了
        ASR_QUEUE.append(pcm)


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
    """把一段 48k s16 stereo PCM 分块发给手机，手机收齐后一次排入播放器。

    手机完整收到并排入播放器后回 audio_ok。整段发送 + 整段排入，
    网络包边界不会成为播放边界。
    """
    pcm = _fade_edges(pcm, BGM_SAMPLE_RATE)
    bytes_per_frame = 2 * 2  # s16 * stereo channels
    duration = len(pcm) / bytes_per_frame / BGM_SAMPLE_RATE
    log(f"{label} sending PCM: {duration:.1f}s, {len(pcm) / 1024:.0f} KB",
        "INFO", save=False)
    loop = asyncio.get_running_loop()
    if websocket not in AUDIO_PHONES:
        return False
    ack = loop.create_future()
    AUDIO_ACKS[websocket] = ack
    AUDIO_ASR_MUTED.add(websocket)
    # 下行开始即静音上行（防回声），并把上传到一半的整句丢弃：
    # 播放期间收到的块会被跳过，凑不成完整的句子
    if ASR_PENDING.pop(websocket, None) is not None:
        events.notify_speech_settled()   # 被丢弃的半截上传解除管线占位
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
                log(f"{label} volume callback error: {error}", "ERROR", save=False)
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


async def broadcast_model_position(position) -> None:
    """把模型发声点位置（ARKit 世界坐标，米）以 JSON 文本推给所有在线手机。

    Godot 经 /control 低频上报（receiver.gd 约 10Hz，见 _send_model_pos），
    由 server.py 注册的 handler 转发到这里；手机端空间音频用它 + ARKit 相机
    位姿计算声源相对头部的方向。无手机接入时静默丢弃。
    """
    if not AUDIO_PHONES:
        return
    message = json.dumps({"type": "model_pos", "p": [float(v) for v in position]})
    for websocket in list(AUDIO_PHONES):
        try:
            await websocket.send(message)
        except ConnectionClosed:
            pass


async def _bgm_stream_task(websocket) -> None:
    """把测试音频按实时节奏发给 iPhone（BGM 解码 + 缓存后走通用推流）。"""
    try:
        if BGM_PATH not in BGM_PCM_CACHE:
            BGM_PCM_CACHE[BGM_PATH] = await asyncio.to_thread(
                _decode_audio_to_pcm16, BGM_PATH, BGM_SAMPLE_RATE, 2)
        pcm = BGM_PCM_CACHE[BGM_PATH]
    except Exception as error:
        log(f"bgm decode failed ({BGM_PATH}): {error}", "WARNING")
        return

    ok = await _pcm_stream_task(
        websocket, pcm, f"bgm({os.path.basename(BGM_PATH)})", None)
    if ok:
        log("bgm streaming finished", "INFO", save=False)


async def _handle_audio_phone(websocket) -> None:
    """iPhone 音频端点（/audio）：上行手机 VAD 切好的整句 PCM -> Whisper 转写。

    每句话的上传顺序：文本 "asr_begin:<总字节数>" -> 二进制分块 -> "asr_end"。
    没有进行中的整句上传时到达的散块一律丢弃（防旧客户端/状态错乱）。
    """
    log("phone audio connected", "INFO", save=False)
    AUDIO_PHONES.add(websocket)
    _ensure_asr_thread()
    try:
        async for message in websocket:
            if isinstance(message, bytes) and message:
                if websocket in AUDIO_ASR_MUTED:
                    continue
                state = ASR_PENDING.get(websocket)
                if state is not None:
                    state["buf"].extend(message)
                    AUDIO_STATS["up_bytes"] += len(message)
            elif isinstance(message, str):
                if message == "audio_ok":
                    ack = AUDIO_ACKS.get(websocket)
                    if ack is not None and not ack.done():
                        ack.set_result(True)
                elif message == "speech_start":
                    # 手机 VAD 确认用户开口：语音管线占用 +1，AI 去抖窗口开始刷新；
                    # TTS 播放期间收到的是回声误触发，忽略
                    if websocket not in AUDIO_ASR_MUTED:
                        events.push_speech_start()
                elif message.startswith("asr_begin:"):
                    if websocket in AUDIO_ASR_MUTED:
                        # TTS 播放期间开始的上传会被整句丢弃，解除其管线占位
                        events.notify_speech_settled()
                        continue
                    try:
                        expect = int(message[len("asr_begin:"):])
                    except ValueError:
                        continue
                    if expect > 0:
                        ASR_PENDING[websocket] = {"buf": bytearray(), "expect": expect}
                elif message == "asr_end":
                    state = ASR_PENDING.pop(websocket, None)
                    if state is None:
                        continue
                    if len(state["buf"]) < state["expect"]:
                        log(f"asr: utterance incomplete "
                            f"({len(state['buf'])}/{state['expect']}B), dropped",
                            "WARNING", save=False)
                        events.notify_speech_settled()
                        continue
                    _enqueue_utterance(bytes(state["buf"][:state["expect"]]))
    except ConnectionClosed as error:
        log(f"phone audio closed: code={error.code}", "INFO", save=False)
    finally:
        AUDIO_PHONES.discard(websocket)
        AUDIO_ASR_MUTED.discard(websocket)
        if ASR_PENDING.pop(websocket, None) is not None:
            events.notify_speech_settled()   # 断线时没传完的整句解除管线占位
        ack = AUDIO_ACKS.pop(websocket, None)
        if ack is not None and not ack.done():
            ack.cancel()
        log("phone audio disconnected", "INFO", save=False)
