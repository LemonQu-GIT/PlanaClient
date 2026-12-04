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
# API 服务器由用户自行启动（本模块只做 HTTP 调用）；GPT-SoVITS 仓库位置在
# config tts.home（一键启动器会用它拉起）。注意：v2pro_250612 版 api_v2.py
# 只接受 -c/-a/-p 三个参数（没有旧版的 -g/-s），权重由本模块在首次合成前
# 通过 /set_gpt_weights、/set_sovits_weights 热加载，启动形如：
#   cd <GPT-SoVITS 仓库>
#   runtime\python.exe api_v2.py -a 127.0.0.1 -p 9880 -c GPT_SoVITS/configs/tts_infer.yaml
#
# 热加载的模型相对路径按 API 服务器的工作目录解析（即上面 cd 的目录）；
# 把 config.json 的 tts.gpt_model / tts.sovits_model 置空可关闭热加载。
# server.py 侧看到 "tts: gpt/sovits weights loaded: ..." 即热加载成功。
#
# 多角色（Phase 0/2）：每个角色在 characters.<id>.tts 里可以覆盖音色
# （api/ref_audio/ref_text/ref_lang/text_lang/gpt_model/sovits_model）。
# 合成按角色取参；权重按 (api, 字段) 记住"已经加载过什么"，角色不同才热切。
# 两人交替说话时如果换权重太慢（实测 > 2s），就在 config 里给阿罗娜配第二个
# api 实例（端口 9881），本模块已经按角色分别记缓存，不需要改代码。

_tts_cfg = load_config()["tts"]

# SPEECH_SAMPLE_RATE：解码后推给手机的采样率，必须与 audio_relay 的 BGM_SAMPLE_RATE
# 一致（iPhone 端 AudioClient.playerFormat 与此对应）。
SPEECH_SAMPLE_RATE = int(load_config()["audio"].get("bgm_sample_rate", 48000))

# (api_base, "gpt"|"sovits") -> 已加载的权重路径
_loaded_weights: dict[tuple[str, str], str] = {}


def _settings(character=None) -> dict:
    """取某个角色的 TTS 配置（缺省 = configs/config.json 的全局 tts 段）。"""
    base = dict(_tts_cfg)
    if character is not None:
        override = getattr(character, "tts", None) or {}
        if isinstance(override, dict):
            base.update({key: value for key, value in override.items()
                         if value not in (None, "")})
    return base


def _http_get(api_base: str, path: str, params: dict,
              timeout: float) -> tuple[int, bytes]:
    url = api_base + path + "?" + urllib.parse.urlencode(params)
    request = urllib.request.Request(url, method="GET")
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return response.status, response.read()
    except urllib.error.HTTPError as error:
        return error.code, error.read()


def _ensure_weights(settings: dict) -> None:
    """按角色热加载 GPT/SoVITS 权重（失败不致命：服务器可能已用同样权重启动）。"""
    api_base = str(settings.get("api", "http://127.0.0.1:9880")).rstrip("/")
    for endpoint, label, field in (
            ("/set_gpt_weights", "gpt", "gpt_model"),
            ("/set_sovits_weights", "sovits", "sovits_model")):
        model_path = str(settings.get(field, "") or "")
        if not model_path:
            continue
        key = (api_base, label)
        if _loaded_weights.get(key) == model_path:
            continue
        try:
            status, body = _http_get(
                api_base, endpoint, {"weights_path": model_path}, 60.0)
            message = body[:200].decode("utf-8", errors="replace")
            if status == 200:
                _loaded_weights[key] = model_path
                log(f"tts: {label} weights loaded: {model_path}", "INFO")
            else:
                log(
                    f"tts: {label} weights request failed (status={status}): {message}",
                    "WARNING")
        except Exception as error:
            log(f"tts: {label} weights request failed: {error}", "WARNING")


def _synthesize_sync(text: str, settings: dict) -> bytes:
    _ensure_weights(settings)
    api_base = str(settings.get("api", "http://127.0.0.1:9880")).rstrip("/")
    params = {
        "text": text,
        "text_lang": str(settings.get("text_lang", "zh")),
        "ref_audio_path": str(settings.get("ref_audio", "")),
        "prompt_text": str(settings.get("ref_text", "")),
        "prompt_lang": str(settings.get("ref_lang", "ja")),
        "text_split_method": "cut5",
        "media_type": "wav",
        "streaming_mode": "false",
    }
    timeout = float(settings.get("timeout", 120))
    status, body = _http_get(api_base, "/tts", params, timeout)
    if status != 200:
        raise RuntimeError(
            f"tts api status={status}: {body[:300].decode('utf-8', errors='replace')}")
    return body


def _decode_wav_sync(wav_bytes: bytes) -> bytes:
    """API 返回的 WAV（通常 32k 单声道）解码成 SPEECH_SAMPLE_RATE s16 mono。"""
    container = io.BytesIO(wav_bytes)
    return decode_audio_bytes_to_pcm16(container, SPEECH_SAMPLE_RATE, 2)


async def synthesize_pcm(text: str, character=None) -> bytes | None:
    """合成一段语音并解码成 PCM（48k s16 stereo）。失败时打印原因并返回 None。

    character：用谁的音色（Characters.Character；缺省普拉娜/全局 tts 段）。
    """
    settings = _settings(character)
    try:
        wav_bytes = await asyncio.to_thread(_synthesize_sync, text, settings)
        return await asyncio.to_thread(_decode_wav_sync, wav_bytes)
    except Exception as error:
        log(f"tts: synthesize failed: {error}", "ERROR")
        return None
