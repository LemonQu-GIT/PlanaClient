"""输出路由：一句话该从哪个"身体/会话"说出来。

以前 `_speak_text` 隐含了一个假设——只有手机能听、只有一个角色。现在每个
角色有多个出口：

    来源 email   -> 该角色的邮件回信（同一线程）
    来源 desktop -> 桌面聊天窗口（角色私信）
    群聊会话     -> 桌面群聊线程（老师 + 两人）
    在场 ar      -> AR 语音（TTS + 口型 + 动作；只有普拉娜有 AR 身体）
    都不在       -> 只记进活动日志/记忆；urgency=high 才发邮件找你

路由只决定"从哪出去"，不生成内容；内容仍由大脑/对话模型产生。
发言锁（router.lock）：群聊里两个大脑可能同时开口，输出串行化（先到先说），
事件本身按到达顺序入各自队列。
"""
import asyncio

from relay.log_util import log

from .state import conversation_of


class OutputRouter:
    def __init__(self, presence, state, journal):
        self.presence = presence
        self.state = state
        self.journal = journal
        self.actions = None    # embodiment.actions（注入，避免 runtime 反向依赖）
        self.desktop = None    # channels/desktop.py
        self.email = None      # 兼容旧引用 = 主角色（plana）的邮箱
        self.emails: dict = {}  # character -> EmailChannel
        self.characters = None  # characters.Registry（runtime 注入）
        self.lock = asyncio.Lock()   # 群聊/多人同时说话时的发言锁

    # ---- 角色/邮箱 ----

    def _character(self, character):
        if hasattr(character, "id"):
            return character
        if self.characters is None:
            return None
        return self.characters.get(character)

    def email_for(self, character):
        return self.emails.get(getattr(character, "id", character))

    # ---- 路由判定 ----

    def routes_to_ar_speech(self, character, conversation: str | None = None,
                            source: str = "auto") -> bool:
        """这条消息会不会走 AR 语音出口（actions.speak -> TTS）。

        runtime.speak 用它决定 [SEP] 分条要不要合并成整段：语音一整段只发
        一次合成请求，逐条发每条都要付一次固定开销，总时长显著变长。
        只判断路由去向，不真投递；条件须与 speak() 的 AR 分支保持一致。
        """
        char = self._character(character)
        if source in ("email", "desktop") or conversation == "group":
            return False
        return bool(char and char.perceives_ar
                    and self.presence.mode == "ar"
                    and self.actions is not None)

    # ---- 说话 ----

    async def speak(self, text: str, *, character: str | None = None,
                    conversation: str | None = None,
                    source: str = "auto", urgency: str = "normal",
                    destination: str | None = None) -> bool:
        """说一句话。

        character：谁说的（缺省 plana，旧调用不变）
        conversation：落到哪条会话流水（缺省该角色的私信）
        destination：模型给的 "group"/"dm"（只影响会话归属，不强制渠道）
        """
        text = str(text or "").strip()
        if not text:
            return False
        char = self._character(character)
        char_id, conv = conversation_of(
            getattr(char, "id", character), conversation)
        if destination == "group" and char and char.perceives_group:
            conv = "group"
        elif destination == "dm":
            conv = char.conversation if char else f"{char_id}_dm"

        async with self.lock:      # 群聊轮次串行化：先到先说
            # 桌面聊天窗口永远留一份（历史/回看），投递与否看下面的路由
            self.state.push_chat("assistant", text, source, char_id, conv)

            delivered = False
            online_desktop = self.presence.desktop_online()
            email = self.email_for(char_id)
            if source == "email" and email is not None:
                delivered = await email.deliver(text)
            elif source == "desktop" or conv == "group" or not (
                    char and char.perceives_ar):
                if self.desktop is not None:
                    self.desktop.push_reply(text, character=char_id,
                                            conversation=conv)
                    delivered = online_desktop
            elif self.presence.mode == "ar" and self.actions is not None:
                delivered = await self.actions.speak(text, character=char)
            elif self.desktop is not None and online_desktop:
                self.desktop.push_reply(text, character=char_id,
                                        conversation=conv)
                delivered = True
            elif urgency == "high" and email is not None:
                delivered = await email.notify(text)

            if not delivered:
                log(f"router: 没有可用输出（{char_id}, source={source}, "
                    f"conv={conv}, mode={self.presence.mode}）", "INFO", save=False)
            name = char.display_name if char else char_id
            self.journal.record("chat", f"{name}说话", text[:400],
                                status="ok" if delivered else "undelivered",
                                source=source, character=char_id,
                                conversation=conv)
            return delivered

    # ---- 通知 ----

    async def notify(self, text: str, *, character: str | None = None,
                     source: str = "system") -> bool:
        """主动通知（任务失败/需要审批）：优先桌面，其次邮件，限速由通道负责。"""
        text = str(text or "").strip()
        if not text:
            return False
        char = self._character(character)
        char_id, conv = conversation_of(
            getattr(char, "id", character), None)
        email = self.email_for(char_id)
        if self.desktop is not None and self.presence.desktop_online():
            self.desktop.push_reply(text, character=char_id,
                                    conversation=conv)
            self.state.push_chat("assistant", text, source, char_id, conv)
            return True
        if email is not None:
            return await email.notify(text)
        return await self.speak(text, character=char_id,
                                conversation=conv,
                                source=source, urgency="high")
