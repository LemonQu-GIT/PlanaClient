import asyncio
import io
import urllib.parse
import urllib.request

from relay.audio_relay import decode_audio_bytes_to_pcm16
from relay.config_util import load_config
from relay.log_util import log

# GPT-SoVITS api_v2 客户端：合成语音（默认中文，日语参考音频跨语言合成）->
# 内存 WAV -> 解码成 48k s16 stereo PCM。
#
# API 服务器由用户自行启动（本模块只做 HTTP 调用）。注意：v2pro_250612 版
# api_v2.py 只接受 -c/-a/-p 三个参数（没有旧版的 -g/-s），Plana 权重由本模块
# 在首次合成前通过 /set_gpt_weights、/set_sovits_weights 热加载，因此直接：
#   cd E:\GPT-SoVITS_v2pro_250612
#   runtime\python.exe api_v2.py -a 127.0.0.1 -p 9880 -c GPT_SoVITS/configs/tts_infer.yaml
#
# 热加载的模型相对路径按 API 服务器的工作目录解析（即上面 cd 的目录）；
# 把 config.json 的 tts.gpt_model / tts.sovits_model 置空可关闭热加载。
# server.py 侧看到 "tts: gpt/sovits weights loaded: ..." 即热加载成功。
# 所有配置项在 configs/config.json 的 tts 段。

_tts_cfg = load_config()["tts"]
TTS_API_BASE = str(_tts_cfg.get("api", "http://127.0.0.1:9880")).rstrip("/")
TTS_REF_AUDIO = str(_tts_cfg.get("ref_audio", ""))
TTS_REF_TEXT = str(_tts_cfg.get("ref_text", ""))
# text_lang：合成语言（也决定对话模型的回复语言，见 ai_main/ai_utils；中文回复
#   直接合成，日语参考音频跨语言合成没问题）；
# ref_lang：参考音频/参考文本的语言。发给 api_v2 时参数名必须叫 prompt_lang
#   （/tts 签名里默认 None，缺了会直接 AttributeError），键名在配置里可以随意。
TTS_TEXT_LANG = str(_tts_cfg.get("text_lang", "zh"))
TTS_REF_LANG = str(_tts_cfg.get("ref_lang", "ja"))
TTS_GPT_MODEL = str(_tts_cfg.get("gpt_model", ""))
TTS_SOVITS_MODEL = str(_tts_cfg.get("sovits_model", ""))
TTS_REQUEST_TIMEOUT = float(_tts_cfg.get("timeout", 120))

# SPEECH_SAMPLE_RATE：解码后推给手机的采样率，必须与 audio_relay 的 BGM_SAMPLE_RATE
# 一致（iPhone 端 AudioClient.playerFormat 与此对应）。
SPEECH_SAMPLE_RATE = int(load_config()["audio"].get("bgm_sample_rate", 48000))

_weights_loaded = False


def _http_get(path: str, params: dict, timeout: float) -> tuple[int, bytes]:
    url = TTS_API_BASE + path + "?" + urllib.parse.urlencode(params)
    request = urllib.request.Request(url, method="GET")
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return response.status, response.read()
    except urllib.error.HTTPError as error:
        return error.code, error.read()


def _ensure_weights() -> None:
    """首次调用时热加载 GPT/SoVITS 权重（失败不致命：服务器可能已用同样权重启动）。"""
    global _weights_loaded
    if _weights_loaded:
        return
    _weights_loaded = True
    for endpoint, label, model_path in (
            ("/set_gpt_weights", "gpt", TTS_GPT_MODEL),
            ("/set_sovits_weights", "sovits", TTS_SOVITS_MODEL)):
        if not model_path:
            continue
        try:
            status, body = _http_get(
                endpoint, {"weights_path": model_path}, 60.0)
            message = body[:200].decode("utf-8", errors="replace")
            if status == 200:
                log(f"tts: {label} weights loaded: {model_path}", "INFO")
            else:
                log(
                    f"tts: {label} weights request failed (status={status}): {message}",
                    "WARNING")
        except Exception as error:
            log(f"tts: {label} weights request failed: {error}", "WARNING")


def _synthesize_sync(text: str) -> bytes:
    _ensure_weights()
    params = {
        "text": text,
        "text_lang": TTS_TEXT_LANG,
        "ref_audio_path": TTS_REF_AUDIO,
        "prompt_text": TTS_REF_TEXT,
        "prompt_lang": TTS_REF_LANG,
        "text_split_method": "cut5",
        "media_type": "wav",
        "streaming_mode": "false",
    }
    status, body = _http_get("/tts", params, TTS_REQUEST_TIMEOUT)
    if status != 200:
        raise RuntimeError(
            f"tts api status={status}: {body[:300].decode('utf-8', errors='replace')}")
    return body


def _decode_wav_sync(wav_bytes: bytes) -> bytes:
    """API 返回的 WAV（通常 32k 单声道）解码成 SPEECH_SAMPLE_RATE s16 mono。"""
    container = io.BytesIO(wav_bytes)
    return decode_audio_bytes_to_pcm16(container, SPEECH_SAMPLE_RATE, 2)


async def synthesize_pcm(text: str) -> bytes | None:
    """合成一段语音并解码成 PCM（48k s16 stereo）。失败时打印原因并返回 None。"""
    try:
        wav_bytes = await asyncio.to_thread(_synthesize_sync, text)
        return await asyncio.to_thread(_decode_wav_sync, wav_bytes)
    except Exception as error:
        log(f"tts: synthesize failed: {error}", "ERROR")
        return None
