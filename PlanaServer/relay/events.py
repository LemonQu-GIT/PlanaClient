"""AI 触发事件汇聚：外部线程/协程 -> AI 主循环（ai_main.py）。

两路触发源：
  - 用户说话：Whisper 转写线程（relay/audio_relay.py 的 _asr_loop）产出整句
    文本后经 push_user_message() 投递；
  - 摸头：Godot 端（character_controller.gd）检测到手部贴近头部球体后经
    /control 总线上报 {"type": "head_pat"}，由 server.py 的 handler 调
    push_head_pat() 投递。

用 queue.Queue（线程安全、非阻塞 get_nowait）而不是 asyncio.Queue：
生产者既有后台线程（Whisper）也有事件循环协程（/control handler），
消费方 ai_main 在自己的循环里以 get_nowait 轮询，与桌宠项目（Azalea/pet）
的 ai_brain_core 消费方式一致。
"""
import queue

# 用户说的话（语音转文字）；元素为 str
user_message_queue: "queue.Queue[str]" = queue.Queue()
# 摸头事件；每次摸头开始投一个 True
head_pat_queue: "queue.Queue[bool]" = queue.Queue()


def push_user_message(text: str) -> None:
    """投递一句用户消息（任意线程可调）。"""
    if text and str(text).strip():
        user_message_queue.put(str(text).strip())


def pop_user_message() -> str | None:
    """AI 主循环取走一条用户消息；没有返回 None。"""
    try:
        return user_message_queue.get_nowait()
    except queue.Empty:
        return None


def push_head_pat() -> None:
    """投递一次摸头事件（任意线程可调）。"""
    head_pat_queue.put(True)


def pop_head_pat() -> bool:
    """AI 主循环取走摸头事件；没有返回 False。"""
    try:
        head_pat_queue.get_nowait()
        return True
    except queue.Empty:
        return False
