"""Qwen3-ASR 语音识别 HTTP 服务（独立进程，替代原先进程内加载的 openai-whisper）。

ASR 模型不再加载进 server.py 进程（原先 relay/audio_relay.py 在进程内跑
whisper，整句转写占 ~6GB 显存还和主服务抢资源）；本服务单独加载
Qwen3-ASR（ModelScope Qwen/Qwen3-ASR-0.6B，对噪音/静音鲁棒：纯噪音不产字，
返回空文本，不会像 Whisper 那样把环境音编成一句话发给 AI）。

启动：  python asr_api.py
        （首次启动权重缺失时自动从 ModelScope 下载到 PlanaServer/models/；
          server 进程不依赖本服务也能跑，只是语音转写不可用）

接口：
  GET  /health  -> {"ok": true, "model": ..., "device": ..., "model_loaded": bool}
  POST /asr     -> 请求体为整句原始 PCM（s16le mono，采样率由 sample_rate 查询
                   参数指定，默认 16 kHz）；返回 {"text": ..., "language": ...}。
                   查询参数：
                     language  zh/en/ja/...（缺省用 config audio.asr_language，
                               auto/留空 = 自动检测语言）
                     context   热词/语境偏置文本（缺省用 config audio.asr_context）

转写前先做一次谱减法降噪（noisereduce，config audio.asr_denoise 开关）：
实测 Qwen3-ASR 对 10dB 信噪比几乎无损、0dB 下降噪后恢复明显更好、纯净语音
无损；注意别换深度降噪模型（DNS dns48 实测处理痕迹反而把转写带偏）。

所有配置在 configs/config.json 的 audio 段（asr_api_url / asr_api_host /
asr_api_port / asr_model / asr_language / asr_context / asr_denoise /
asr_denoise_strength）。
"""
import asyncio
import threading
from pathlib import Path

import uvicorn
from fastapi import FastAPI, Request

from relay.config_util import load_config
from relay.log_util import log

config = load_config()

app = FastAPI(title="Plana ASR API", version="1.0.0")

MODELS_DIR = Path(__file__).resolve().parent / "models"
# 语言名归一：whisper 时代的两位语言码 -> Qwen3-ASR 的规范语言名；
# 不在表里的值原样透传（直接填 "Chinese" 这类规范名也可以）
LANGUAGE_ALIASES = {
    "zh": "Chinese", "en": "English", "ja": "Japanese", "ko": "Korean",
    "yue": "Cantonese", "de": "German", "fr": "French", "ru": "Russian",
    "es": "Spanish", "pt": "Portuguese", "it": "Italian",
}

_MODEL = None
_MODEL_LOCK = threading.Lock()   # GPU 单路：串行化 transcribe 调用
_LOAD_LOCK = threading.Lock()


def _resolve_model_path(name: str) -> Path:
    """asr_model 配置 -> 本地权重目录；是 ModelScope id 时下载/续传到 models/ 下。"""
    path = Path(name)
    if path.is_dir():
        return path
    local = MODELS_DIR / Path(name).name
    if not (local / "config.json").exists():
        log(f"asr_api: 权重不存在，从 ModelScope 下载 '{name}' -> {local} ...", "INFO")
        from modelscope import snapshot_download
        snapshot_download(name, local_dir=str(local))
    return local


def get_model():
    global _MODEL
    if _MODEL is None:
        with _LOAD_LOCK:
            if _MODEL is None:
                import torch
                from qwen_asr import Qwen3ASRModel

                name = str(config["audio"].get(
                    "asr_model", "Qwen/Qwen3-ASR-0.6B"))
                path = _resolve_model_path(name)
                device = "cuda:0" if torch.cuda.is_available() else "cpu"
                dtype = (torch.bfloat16
                         if device.startswith("cuda") and torch.cuda.is_bf16_supported()
                         else (torch.float16 if device.startswith("cuda")
                               else torch.float32))
                log(f"asr_api: loading '{path}' on {device} ({dtype}) ...", "INFO")
                _MODEL = Qwen3ASRModel.from_pretrained(
                    str(path),
                    dtype=dtype,
                    device_map=device,
                    max_inference_batch_size=1,   # 上行是单路手机整句，串行足够
                    max_new_tokens=256,           # VAD 整句较短，256 token 上限充裕
                )
                log(f"asr_api: model ready on {device}", "INFO")
    return _MODEL


def _normalize_language(language: str) -> str | None:
    """两位语言码/auto -> Qwen3-ASR 规范语言名；auto/空 = None（自动检测）。"""
    value = (language or "").strip()
    if not value or value.lower() in ("auto", "none"):
        return None
    return LANGUAGE_ALIASES.get(value.lower(), value)


_denoise_module = None   # None=未加载，False=不可用（未安装），否则为模块


def _get_denoise_module():
    """懒加载 noisereduce；没装时只警告一次，降噪自动关闭（功能降级不报错）。"""
    global _denoise_module
    if _denoise_module is None:
        try:
            import noisereduce
            _denoise_module = noisereduce
        except ImportError as error:
            log(f"asr_api: noisereduce 未安装，降噪关闭（pip install "
                f"noisereduce）: {error}", "WARNING")
            _denoise_module = False
    return _denoise_module


def _denoise(audio, sample_rate: int):
    """谱减法降噪（noisereduce）。non-stationary 变体跟踪噪音谱变化；
    prop_decrease 控制降噪强度（0=不压 1=全压，默认 0.8 留点余量防音乐噪声）。"""
    strength = float(config["audio"].get("asr_denoise_strength", 0.8))
    module = _get_denoise_module()
    if not module or strength <= 0:
        return audio
    import numpy as np
    return module.reduce_noise(
        y=audio, sr=sample_rate, stationary=False,
        prop_decrease=strength).astype(np.float32)


def _transcribe_bytes(pcm: bytes, sample_rate: int,
                      language: str, context: str) -> tuple[str, str]:
    """s16le mono PCM -> (text, language)。纯噪音/静音返回空文本。"""
    import numpy as np

    samples = np.frombuffer(pcm[:len(pcm) // 2 * 2], dtype=np.int16)
    if samples.size < sample_rate * 0.2:   # <0.2s 的碎片不进模型
        return "", ""
    audio = samples.astype(np.float32) / 32768.0
    if bool(config["audio"].get("asr_denoise", True)):
        try:
            audio = _denoise(audio, sample_rate)
        except Exception as error:
            log(f"asr_api: denoise failed (skipped): {error}", "WARNING")
    model = get_model()
    with _MODEL_LOCK:
        results = model.transcribe(
            audio=(audio, sample_rate),
            language=_normalize_language(language),
            context=context or "",
        )
    result = results[0]
    return str(result.text or "").strip(), str(result.language or "")


@app.get("/health")
async def health():
    return {
        "ok": True,
        "model": str(config["audio"].get("asr_model", "Qwen/Qwen3-ASR-0.6B")),
        "device": "cuda" if _MODEL is not None else None,
        "model_loaded": _MODEL is not None,
    }


@app.post("/asr")
async def asr(request: Request):
    body = await request.body()
    if not body:
        return {"text": "", "language": ""}
    sample_rate = int(request.query_params.get(
        "sample_rate", str(int(config["audio"]["sample_rate"]))))
    language = request.query_params.get("language") or str(
        config["audio"].get("asr_language", "auto"))
    context = request.query_params.get("context") or str(
        config["audio"].get("asr_context", ""))
    try:
        text, lang = await asyncio.to_thread(
            _transcribe_bytes, body, sample_rate, language, context)
    except Exception as error:
        log(f"asr_api: transcribe failed: {error}", "ERROR")
        from fastapi import HTTPException
        raise HTTPException(status_code=500, detail=str(error))
    return {"text": text, "language": lang}


if __name__ == "__main__":
    host = str(config["audio"].get("asr_api_host", "127.0.0.1"))
    port = int(config["audio"].get("asr_api_port", 8768))
    get_model()   # 启动时加载完模型再开始监听（首次启动含下载，耗时较长）
    uvicorn.run(app, host=host, port=port, log_level="warning")
