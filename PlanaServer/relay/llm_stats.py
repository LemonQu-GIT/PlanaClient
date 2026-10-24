"""LLM token 用量累计（ai_utils 记账，brain_console 头部渲染的共享小账本）。

每次请求回填一次：端点返回 usage 时记真实值（OpenAI 兼容的非流式都带；
流式部分端点只在最后一个 chunk 附带），拿不到时按文本粗估——CJK/全角约
1 字 1 token，其余约 4 字符 1 token，图像 part 按固定值记账（base64 本体
绝不按字符估，否则一帧就虚增几十万）。prompt+completion 全部累计，展示的
总量是“运行以来发出去+收回来”的合计。

多线程安全：LLM 跑在 asyncio.to_thread 的工作线程里记账，渲染线程随时读，
dict 读写走锁（量级极小，无争用）。
"""
import threading
import unicodedata

from relay import tokens

_stats = {"prompt": 0, "completion": 0, "requests": 0}
_lock = threading.Lock()

# 一帧图像（image_url part）视觉输入的粗估 token：不同模型/分辨率差异大，
# 按固定值记账。
IMAGE_TOKEN_EST = 1000


def estimate_text_tokens(text: str) -> int:
    """按字符粗估一段文本的 token 数（无 usage 时的兜底）。"""
    if not text:
        return 0
    wide = sum(1 for ch in text
               if ord(ch) > 0xFFFF or unicodedata.east_asian_width(ch) in "WF")
    return wide + (len(text) - wide) // 4


def estimate_messages_tokens(messages) -> int:
    """粗估一次请求的 prompt token：文本按 estimate_text_tokens，图像 part
    按 IMAGE_TOKEN_EST，另计每条消息 ~4 的对话结构开销。"""
    total = 0
    for msg in messages or []:
        total += 4
        if not isinstance(msg, dict):
            msg = {"content": getattr(msg, "content", None)}
        content = msg.get("content")
        if isinstance(content, str):
            total += estimate_text_tokens(content)
        elif isinstance(content, list):
            for part in content:
                if isinstance(part, dict):
                    if part.get("type") == "text":
                        total += estimate_text_tokens(str(part.get("text", "")))
                    elif part.get("type") == "image_url":
                        total += IMAGE_TOKEN_EST
        for tc in msg.get("tool_calls") or []:
            func = tc.get("function") or {} if isinstance(tc, dict) else {}
            total += estimate_text_tokens(str(func.get("arguments", "")))
    return total


def record_llm_usage(prompt: int, completion: int,
                     character: str | None = None) -> None:
    """记账一次请求（真实 usage 或估算值，调用方决定）。

    character 缺省 = plana（旧调用行为不变）；多角色时各记各的池。
    """
    with _lock:
        _stats["prompt"] += max(0, int(prompt))
        _stats["completion"] += max(0, int(completion))
        _stats["requests"] += 1
    # 同步进 token 账本的 ollama 栏（state/tokens.json，桌面端展示）
    tokens.add("ollama", prompt=prompt, completion=completion, requests=1,
               character=character)


def record_response_usage(response, prompt_est: int = 0,
                          completion_est: int = 0,
                          character: str | None = None) -> None:
    """非流式响应记账：优先取 response.usage，没有则退回调用方给的估算值。"""
    usage = getattr(response, "usage", None)
    if usage is not None and (getattr(usage, "total_tokens", 0) or 0):
        record_llm_usage(getattr(usage, "prompt_tokens", 0) or 0,
                         getattr(usage, "completion_tokens", 0) or 0,
                         character=character)
    else:
        record_llm_usage(prompt_est, completion_est, character=character)


def record_chunk_usage(chunk, character: str | None = None) -> int | None:
    """流式 chunk 记账：部分兼容端点在最后一个 chunk（choices 为空）附带
    usage。带有效 usage 返回 1（调用方据此跳过估算），否则 None。"""
    usage = getattr(chunk, "usage", None)
    if usage is not None and (getattr(usage, "total_tokens", 0) or 0):
        record_llm_usage(getattr(usage, "prompt_tokens", 0) or 0,
                         getattr(usage, "completion_tokens", 0) or 0,
                         character=character)
        return 1
    return None


def format_total() -> str:
    """累计总量的人类可读格式：899 / 12.3k / 1.23M。"""
    with _lock:
        total = _stats["prompt"] + _stats["completion"]
    if total >= 1_000_000:
        return f"{total / 1e6:.2f}M"
    if total >= 10_000:
        return f"{total / 1e3:.1f}k"
    return str(total)
