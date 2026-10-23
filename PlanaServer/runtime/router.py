"""输出路由：一句话该从哪个"身体"说出来。

以前 `_speak_text` 隐含了一个假设——只有手机能听。现在她有多个出口：

    来源 email   -> 邮件回信（同一线程）
    来源 desktop -> 桌面聊天窗口
    在场 ar      -> AR 语音（TTS + 口型 + 动作）
    在场 desktop -> 桌面聊天窗口（没有手机也能说话）
    都不在       -> 只记进活动日志/记忆；urgency=high 才发邮件找你

路由只决定"从哪出去"，不生成内容；内容仍由大脑/对话模型产生。
"""
from relay.log_util import log


class OutputRouter:
    def __init__(self, presence, state, journal):
        self.presence = presence
        self.state = state
        self.journal = journal
        self.actions = None    # embodiment.actions（注入，避免 runtime 反向依赖）
        self.desktop = None    # channels/desktop.py
        self.email = None      # channels/email.py

    async def speak(self, text: str, *, source: str = "ar",
                    urgency: str = "normal") -> bool:
        text = str(text or "").strip()
        if not text:
            return False
        # 桌面聊天窗口永远留一份（历史/回看），投递与否看下面的路由
        self.state.push_chat("assistant", text, source)

        delivered = False
        online_desktop = self.presence.desktop_online()
        if source == "email" and self.email is not None:
            delivered = await self.email.deliver(text)
        elif source == "desktop" and self.desktop is not None:
            self.desktop.push_reply(text)
            delivered = online_desktop
        elif self.presence.mode == "ar" and self.actions is not None:
            delivered = await self.actions.speak(text)
        elif self.desktop is not None and online_desktop:
            self.desktop.push_reply(text)
            delivered = True
        elif urgency == "high" and self.email is not None:
            delivered = await self.email.notify(text)

        if not delivered:
            log(f"router: 没有可用输出（source={source}, mode={self.presence.mode}）",
                "INFO", save=False)
        self.journal.record("chat", "普拉娜说话", text[:400],
                            status="ok" if delivered else "undelivered",
                            source=source)
        return delivered

    async def notify(self, text: str, *, source: str = "system") -> bool:
        """主动通知（任务失败/需要审批）：优先桌面，其次邮件，限速由通道负责。"""
        text = str(text or "").strip()
        if not text:
            return False
        if self.desktop is not None and self.presence.desktop_online():
            self.desktop.push_reply(text)
            self.state.push_chat("assistant", text, source)
            return True
        if self.email is not None:
            return await self.email.notify(text)
        return await self.speak(text, source=source, urgency="high")
