"""桌面通道：PlanaDesktop 是"观察窗口"，不是推送目标。

和邮箱不同，桌面端没有"投递"这一步——它直接读 state/state.json。所以这里
只做两件小事：

  - push_reply()：把刚说的话记进 state.desktop（桌面端聊天页/通知用；
    聊天气泡本身在 state.chat 里，由 router 统一写）；
  - 心跳：桌面端每次 /api/state 请求时写 state/desktop.json，
    在场判定（presence.desktop_online）读它的 mtime。

真正的双向通道是 runtime/state.py 的命令箱：桌面 POST /api/command 写文件，
AgentRuntime._command_loop 轮询执行。
"""
import time


class DesktopChannel:
    def __init__(self, state, journal):
        self.state = state
        self.journal = journal

    def push_reply(self, text: str, character: str = "plana",
                   conversation: str = "") -> None:
        self.state.update("desktop", last_reply=str(text),
                          last_reply_ts=time.time(),
                          last_reply_character=str(character),
                          last_reply_conversation=str(conversation or ""))

    def notify(self, text: str, character: str = "plana") -> None:
        self.state.update("desktop", notification=str(text),
                          notification_ts=time.time(),
                          notification_character=str(character))
