"""AI 触发事件汇聚 + 去抖窗口（外部线程/协程 -> AI 主循环 ai_main.py）。

触发源：
  - 用户开口：手机 VAD 确认说话开始时经 /audio 发 "speech_start" 文本
    （relay/audio_relay.py 转 push_speech_start），表示"语音管线开始"；
  - 用户说的话：ASR 转写线程（Qwen3-ASR，HTTP 调 asr_api.py）产出整句文本后
    push_user_message()；
  - 摸头：Godot（character_controller.gd）检测到手部贴近头部球体后经
    /control 上报 {"type": "head_pat"}，server.py 调 push_head_pat()；
  - 戳一戳：Godot 检测到伸直的食指伸入脸球并前后进出后经 /control 上报
    {"type": "poke"}，server.py 调 push_poke()。

去抖（ai_main 的休眠轮询按 ready 语义消费，而不是见事件就处理）：
  三类触发都只是"刷新触发时间"，AI 主循环在【最后一次触发后安静 QUIET_SEC
  秒且没有进行中的语音管线】时才开工。这样：
    - 说完一句话后等 2s 没下文才触发 AI（连着说下一句会刷新窗口）；
    - 窗口期间摸头同样只刷新窗口，摸头+说话会合成一轮处理；
    - speech_start 到文本产出之间（正在说话/转写中）管线占用，AI 必须等；
      说话中每块触发都会不断刷新窗口，直到说完+转写完再安静 2s。

管线占用计数：每个 utterance 从 speech_start 进管线，从"转写产出文本"或
"被丢弃"（上传不完整/队列满被挤掉/转写失败/被 TTS 回声屏蔽）出管线，各记
一次。断线等意外泄漏由 SPEECH_PIPELINE_TIMEOUT 兜底强制清零。旧版手机不发
speech_start 也不影响：计数恒为 0，去抖退化为纯"文本/摸头后 2s 静默"。
"""
import queue
import time

# 最后一次触发后需安静多久才交给 AI（秒）
QUIET_SEC = 2.0
# 语音管线占位兜底超时（秒）：speech_start 后管线异常（断线/转写崩溃）时，
# 超过该时长强制视为空闲，避免 AI 永久卡住
SPEECH_PIPELINE_TIMEOUT = 15.0

# 用户说的话（语音转文字）；元素为 str
user_message_queue: "queue.Queue[str]" = queue.Queue()
# 摸头事件；每次摸头开始投一个 True
head_pat_queue: "queue.Queue[bool]" = queue.Queue()
# 戳一戳事件；每次戳一戳开始投一个 True
poke_queue: "queue.Queue[bool]" = queue.Queue()
# 导航结果（go_to 走完/失败）；元素为 {"target","ok","reason"}
nav_done_queue: "queue.Queue[dict]" = queue.Queue()

_last_trigger = 0.0           # 最近一次触发（开口/成句/摸头）的 monotonic 时刻
_speech_pending = 0           # 语音管线中的 utterance 数（开口 -> 文本/丢弃）
_speech_pending_since = 0.0   # 最近一次管线从空变占用的时刻（兜底超时用）


def _mark_trigger() -> None:
    global _last_trigger
    _last_trigger = time.monotonic()


def push_speech_start() -> None:
    """手机 VAD 确认用户开口（/audio 的 speech_start）：管线 +1 并刷新窗口。"""
    global _speech_pending, _speech_pending_since
    _mark_trigger()
    if _speech_pending == 0:
        _speech_pending_since = time.monotonic()
    _speech_pending += 1


def notify_speech_settled() -> None:
    """一个 utterance 走完管线（产出文本或被丢弃），解除一次占用。"""
    global _speech_pending
    _speech_pending = max(0, _speech_pending - 1)


def speech_busy() -> bool:
    """用户正在说话/转写未完成（含兜底超时强制释放）。"""
    global _speech_pending
    if _speech_pending <= 0:
        return False
    if time.monotonic() - _speech_pending_since > SPEECH_PIPELINE_TIMEOUT:
        _speech_pending = 0
        return False
    return True


def quiet_for(quiet_sec: float = QUIET_SEC) -> bool:
    """距最后一次触发是否已安静 quiet_sec（期间无任何新触发）。"""
    return (time.monotonic() - _last_trigger) >= quiet_sec


def push_user_message(text: str) -> None:
    """投递一句转写完成的用户消息（ASR 转写线程调用）：刷新窗口并解除管线占用。"""
    _mark_trigger()
    notify_speech_settled()
    if text and str(text).strip():
        user_message_queue.put(str(text).strip())


def pop_user_message() -> str | None:
    """AI 主循环取走一条用户消息；没有返回 None。"""
    try:
        return user_message_queue.get_nowait()
    except queue.Empty:
        return None


def push_head_pat() -> None:
    """投递一次摸头事件（任意线程可调）：刷新窗口。"""
    _mark_trigger()
    head_pat_queue.put(True)


def pop_head_pat() -> bool:
    """AI 主循环取走摸头事件；没有返回 False。"""
    try:
        head_pat_queue.get_nowait()
        return True
    except queue.Empty:
        return False


def push_poke() -> None:
    """投递一次戳一戳事件（任意线程可调）：刷新窗口。"""
    _mark_trigger()
    poke_queue.put(True)


def pop_poke() -> bool:
    """AI 主循环取走戳一戳事件；没有返回 False。"""
    try:
        poke_queue.get_nowait()
        return True
    except queue.Empty:
        return False


def push_nav_done(target: str, ok: bool, reason: str = "") -> None:
    """投递导航结果（go_to 任务收尾时调，进程内直推）：唤醒大脑汇报。"""
    _mark_trigger()
    nav_done_queue.put({"target": str(target), "ok": bool(ok),
                        "reason": str(reason)})


def pop_nav_done() -> dict | None:
    """AI 主循环取走导航结果；没有返回 None。"""
    try:
        return nav_done_queue.get_nowait()
    except queue.Empty:
        return None
