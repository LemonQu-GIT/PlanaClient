import asyncio
import json
import os
import threading
import time
import urllib.parse
import urllib.request
from collections import deque

from websockets.exceptions import ConnectionClosed

from relay.config_util import load_config
from relay import events
from relay.log_util import log

# 音频链路（iPhone 麦克风 -> Qwen3-ASR 整句转写；TTS/测试音 -> iPhone）
#
# 独立的 WebSocket 连接（/audio），与传感器视频/触摸完全不在一条 TCP 上：
#   - 大 JPEG 帧只会挤占视频连接的发送队列，永远阻塞不到小音频包（避免队头阻塞）。
#
# 上行（iPhone 麦克风，16kHz）：手机端做音量 VAD——持续监测 RMS，超过阈值认为
#   开口说话（连同之前 2s 的预滚缓冲一起算这句话），低于阈值持续几秒判为说完。
#   每句话一次性上传：文本 "asr_begin:<总字节数>" -> 二进制分块 -> 文本 "asr_end"。
#   本端收齐后入队，后台线程 HTTP 转发给 asr_api.py（Qwen3-ASR 独立进程，
#   见该文件头；模型不在本进程加载）；转写文本除了打印，还会经 relay/events.py
#   投给 AI 主循环（作为用户说话触发 AI 决策）。Qwen3-ASR 对噪音鲁棒：纯噪音
#   返回空文本直接丢弃（旧版 Whisper 会把环境音编成字，得靠 no_speech_prob
#   过滤幻觉）。整句转写没有窗口切词问题；转写节奏由手机端 VAD 的静默判定
#   决定，积压超过几句时丢最旧保证对话实时性。
# 下行（TTS/测试音频，48kHz/16bit/双声道 PCM）：整段分块发给 iPhone，手机
#   收齐后经 AVAudioEngine 一次排入播放。局域网带宽充裕（约 1.5Mbps，仅为
#   视频流的几十分之一），不做有损压缩——少一层编解码就少一类音质问题。

_config = load_config()
AUDIO_SAMPLE_RATE = int(_config["audio"]["sample_rate"])
AUDIO_PHONES = set()                                  # 在线的 iPhone 音频连接
# 上行转写开关：剧情模式（story_player.py）没有 LLM 消费语音，关掉后不启动
# ASR 线程（也就不用等 asr_api 进程），下行语音/音频播放完全不受影响。
ASR_ENABLED = True
# websocket -> 当前整段音频确认 Future
AUDIO_ACKS = {}
AUDIO_ASR_MUTED = set()                               # 下行播放期间屏蔽回声上行
AUDIO_STATS = {"up_bytes": 0, "down_bytes": 0, "t0": time.monotonic()}

# --- Qwen3-ASR 整句转写（切段在手机端 VAD 完成，转写在 asr_api.py 独立进程）---
# Qwen3-ASR-0.6B（qwen_asr 包）：显存约 2GB（whisper large-v3-turbo 的 1/3），
# 中文/多语种与抗噪表现更好。asr_api.py 没启动时只是转写不可用（每句报一次
# 错），其余功能不受影响。模型/语言/热词语境在 config.json 的 audio 段配置。
ASR_API_URL = str(_config["audio"].get("asr_api_url", "http://127.0.0.1:8768"))
ASR_LANGUAGE = str(_config["audio"].get("asr_language") or "auto")   # auto=自动检测
ASR_CONTEXT = str(_config["audio"].get("asr_context", ""))
ASR_HTTP_TIMEOUT = 30.0      # 单句转写 HTTP 超时
ASR_MIN_UTTERANCE_SEC = 0.3  # 短于此的整句直接丢弃（VAD 噪音/误触发碎片）
ASR_QUEUE_MAX = 4                                     # 待转写整句积压上限，超过丢最旧
# 噪音填充词过滤：Qwen3-ASR 对纯噪音/静音也会输出"嗯。""啊。"这类单字填充词
# （实测白噪声 -> "嗯。"），不拦住就会以"用户说话"的形式唤醒 AI。只拦
# "去标点后 ≤2 字且是填充词"的整句；"嗯，我觉得可以"这类正常语音不受影响。
ASR_FILLERS = {
    "嗯", "啊", "呃", "诶", "欸", "哦", "噢", "唔", "唉", "呀", "哈", "咳",
    "嗯嗯", "啊啊", "嗯呐", "uh", "um", "ah", "oh", "er", "hm", "hmm", "mm",
}
# 说完的整句 PCM（16k s16 mono bytes）
ASR_QUEUE = deque()
ASR_LOCK = threading.Lock()
ASR_THREAD = {"started": False}
# websocket -> 正在上传的整句 {"buf": bytearray, "expect": 声明的总字节数}
ASR_PENDING = {}

# --- PC -> iPhone 测试音频 ---
# 下行直接发 48kHz/16bit/stereo PCM（约 1.5Mbps），局域网带宽可忽略。
BGM_SAMPLE_RATE = int(_config["audio"].get("bgm_sample_rate", 48000))
# 测试音频路径（config audio.bgm_path）：绝对路径或相对 PlanaServer；空 = 不配置
BGM_PATH = str(_config["audio"].get("bgm_path", "") or "")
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
    """首台手机接入时启动转写线程（只做队列消费 + HTTP 调 asr_api，不加载模型）。"""
    if ASR_THREAD["started"]:
        return
    ASR_THREAD["started"] = True
    threading.Thread(target=_asr_loop, daemon=True, name="asr-client").start()


def _asr_api_alive(timeout: float = 3.0) -> bool:
    try:
        request = urllib.request.Request(
            ASR_API_URL.rstrip("/") + "/health", method="GET")
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return response.status == 200
    except Exception:
        return False


def _asr_request(pcm: bytes) -> tuple[str, str]:
    """整句 PCM -> asr_api /asr，返回 (text, language)；网络失败抛异常。"""
    params = {"language": ASR_LANGUAGE}
    if ASR_CONTEXT:
        params["context"] = ASR_CONTEXT
    url = ASR_API_URL.rstrip("/") + "/asr?" + urllib.parse.urlencode(params)
    request = urllib.request.Request(
        url, data=pcm, method="POST",
        headers={"Content-Type": "application/octet-stream"})
    with urllib.request.urlopen(request, timeout=ASR_HTTP_TIMEOUT) as response:
        payload = json.loads(response.read().decode("utf-8"))
    return str(payload.get("text", "")), str(payload.get("language", ""))


def _is_noise_text(text: str) -> bool:
    """整句只剩填充词（去标点后命中 ASR_FILLERS：中文 ≤2 字，英文不限长）视为噪音转写。"""
    import re
    stripped = re.sub(r"[\s。，、！？!?,.·…—\-\"']+", "", text).lower()
    return stripped in ASR_FILLERS and (len(stripped) <= 2 or stripped.isascii())


def _asr_loop() -> None:
    # 先等 asr_api 上线（独立进程，可能晚于本进程启动；期间整句照常入队，
    # 由积压上限兜底丢最旧）
    if not _asr_api_alive():
        log(f"asr_api ({ASR_API_URL}) 不在线，等待其启动（python asr_api.py）...",
            "WARNING")
        while not _asr_api_alive():
            time.sleep(5.0)
    log(f"asr_api ready: {ASR_API_URL} (Qwen3-ASR whole-utterance mode)", "INFO")

    while True:
        time.sleep(0.25)
        with ASR_LOCK:
            segment = ASR_QUEUE.popleft() if ASR_QUEUE else None
        if segment is None:
            continue
        try:
            text, lang = _asr_request(segment)
        except Exception as error:
            log(f"asr transcribe error: {error}", "ERROR")
            events.notify_speech_settled()   # 这句转写失败，解除管线占位
            continue
        if text and not _is_noise_text(text):
            log(f"asr: ({lang}) {text}", "EVENT")
            # 转写文本投给 AI 主循环（内部刷新去抖窗口并解除管线占位）
            events.push_user_message(text)
        else:
            # 空文本/填充词 = 噪音或静音，丢弃并解除管线占位
            if text:
                log(f"asr: noise utterance filtered: {text}", "INFO", save=False)
            events.notify_speech_settled()


def _enqueue_utterance(pcm: bytes) -> None:
    """说完的一句入队等待转写；过短的碎片（噪音/误触发）直接丢弃，
    转写跟不上时丢最旧，保证回应用的是最近说的话。"""
    duration = len(pcm) / 2 / AUDIO_SAMPLE_RATE
    if duration < ASR_MIN_UTTERANCE_SEC:
        log(f"asr: utterance too short ({duration:.2f}s), dropped",
            "WARNING", save=False)
        events.notify_speech_settled()   # 被丢弃的这句解除管线占位
        return
    with ASR_LOCK:
        while len(ASR_QUEUE) >= ASR_QUEUE_MAX:
            dropped = ASR_QUEUE.popleft()
            log(f"asr: queue full, dropped oldest utterance "
                f"({len(dropped) // 2 // AUDIO_SAMPLE_RATE}s)", "WARNING", save=False)
            events.notify_speech_settled()   # 被挤掉的这句走不到转写了
        ASR_QUEUE.append(pcm)


def _rms(chunk: bytes) -> float:
    """s16 PCM 块的 RMS 音量，归一化到 0..1（用于口型等实时驱动）。

    numpy 向量化：说话期间本函数每 200ms 被口型驱动回调一次，且跑在 relay
    的事件循环线程里——旧版纯 Python 逐样本累加要 2~5ms/次，38k 样本的块
    numpy 只要 <0.1ms。
    """
    import numpy as np
    if len(chunk) < 2:
        return 0.0
    samples = np.frombuffer(chunk[:len(chunk) // 2 * 2], dtype=np.int16)
    if not len(samples):
        return 0.0
    acc = float(np.dot(samples.astype(np.int64), samples))
    return min(1.0, (acc / len(samples)) ** 0.5 / 32768.0)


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
                log(f"{label} volume callback error: {error}",
                    "ERROR", save=False)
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
    message = json.dumps(
        {"type": "model_pos", "p": [float(v) for v in position]})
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
    """iPhone 音频端点（/audio）：上行手机 VAD 切好的整句 PCM -> Qwen3-ASR 转写
    （HTTP 调 asr_api.py，见 _asr_loop）。

    每句话的上传顺序：文本 "asr_begin:<总字节数>" -> 二进制分块 -> "asr_end"。
    没有进行中的整句上传时到达的散块一律丢弃（防旧客户端/状态错乱）。
    """
    log("phone audio connected", "INFO", save=False)
    AUDIO_PHONES.add(websocket)
    if ASR_ENABLED:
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
                        ASR_PENDING[websocket] = {
                            "buf": bytearray(), "expect": expect}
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
                    if not ASR_ENABLED:
                        continue   # 剧情模式：只收不发，整句直接丢弃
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
