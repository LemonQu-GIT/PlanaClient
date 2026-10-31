"""AgentRuntime：两个身体共享的那根脊柱，现在住着两个（或更多）角色。

它拥有的东西（进程内唯一，全角色共用）：

  - 状态：StateHub（写 state/state.json，桌面端读）
  - 日志：Journal（写 state/journal.jsonl，桌面端"活动记录"）
  - 在场：Presence（ar / desktop / away）
  - 路由：OutputRouter（一句话从哪个身体/会话说出去，带发言锁）；
    chat 模型的 [SEP] 分条在这里拆成多条消息，但群聊只广播一次
  - 桌面聊天去抖：老师连发/没打完的消息攒到安静后再触发（_desktop_chat_loop）
  - 数字身体：DigitalRuntime（任务队列 + dsh，按角色扣 token 池）
  - 通道：DesktopChannel + 每个角色一个 EmailChannel
  - 角色注册表：characters.Registry（配置里有多少角色就有多少）

每个角色一份（`CharacterRuntime`）：

  - 长期记忆 MemoryManager + 内心世界 InnerWorld（memory/{char}/）
  - chat / control 上下文（各自一条合并上下文，私信+群聊按时间序流入）
  - 触发队列（按 §3.1 路由表分发，不再是一个大锅）
  - 计划 schedule / 最近活动时间

世界记忆（memory/world.json）、视觉快照、数字身体队列是共享的。

启动顺序（ai_main.py）：
    runtime = await AgentRuntime.create()
    runtime.router.actions = embodiment.actions   # 现实身体的"嘴"
    await asyncio.gather(runtime.serve(),
                         embodiment.run(runtime))  # 每个角色一个 Brain
"""
import asyncio
import copy
import json
import os
import random
import re
import time
from datetime import date
from pathlib import Path

import ai_utils
import characters
import inner_world
import memory_utils
from relay import brain_console
from relay import tokens as token_ledger
from relay.config_util import load_config
from relay.log_util import log

from .journal import Journal
from .presence import Presence
from .router import OutputRouter
from .state import StateHub, conversation_of

# 触发类型 —— 路由表（§3.1）。每个角色能收到哪些，由能力位再筛一遍：
#   ar_*           AR 画面/语音/触摸：只有有 AR 身体（perceives_ar）的角色
#   desktop_message 角色私信：只给该角色（互不干扰，拍板 #7）
#   group_message  老师在群里的发言：所有能进群的角色
#   group_bicker   群里对方的发言（拌嘴）：除说话者外的群成员
#   email          按收件地址路由到对应角色
#   digital_report 只给任务发起者
#   schedule/idle  各自的大脑（各有一套静默/计划）
AR_TRIGGERS = ("user_message", "head_pat", "poke")
GROUP_TRIGGERS = ("group_message", "group_bicker")

# 群聊拌嘴护栏（拍板 #9 修订：prompt 自律为主，这里只加轻量机械护栏）。
# 连续 AI 互聊按"链"计数（老师发言或超时归零，见 _reset_bicker_chain）：
# 预算内必唤醒对方大脑，预算外只概率唤醒——抬杠链平均 2~5 条自然断掉，
# 抽到大预算的那段链就是偶尔放飞吵一场；省下的是每次唤醒必烧的 CONTROL 决策。
BICKER_BUDGET_RANGE = (2, 5)   # 每段链的唤醒预算（链重置时随机抽）
BICKER_WAKE_P = 0.2            # 预算用完后仍唤醒的概率
BICKER_NUDGE_AT = 4            # 连续第几条起，唤醒时附带"收尾"提示
BICKER_CHAIN_RESET_SEC = 600   # 距上一条 AI 群聊发言超过这么久，链归零

# chat 模型用 [SEP] 把一次回复拆成几条消息（规则写在 build_chat_prompt 里）
SEP_PATTERN = re.compile(r"\[SEP\]", re.IGNORECASE)


def split_utterances(text: str) -> list[str]:
    """把 chat 输出按 [SEP] 拆成多条消息；没有分隔符就是原文本一条。"""
    parts = [part.strip() for part in SEP_PATTERN.split(str(text or ""))]
    return [part for part in parts if part]


def join_utterances(parts: list[str]) -> str:
    """把 [SEP] 分条拼回一整段（AR 语音整段合成用）。

    分条语义上是句子间的停顿：前一条没有句末标点就补个句号，让
    GPT-SoVITS 的 cut5 正常断句，合成出来的整段音频停顿自然。
    """
    joined = ""
    for part in parts:
        if not part:
            continue
        if joined and joined[-1] not in "。！？!?…～~”』」）)":
            joined += "。"
        joined += part
    return joined


class CharacterRuntime:
    """一个角色的运行时状态（记忆/内心/上下文/队列/计划）。"""

    def __init__(self, character: characters.Character):
        self.character = character
        self.id = character.id
        self.conversation = character.conversation
        self.mind = None                 # inner_world.InnerWorld
        self.manager = None              # memory_utils.MemoryManager
        self.control_sys_prompt = ""
        self.chat_sys_prompt = ""
        self.control_messages: list = []
        self.chat_messages: list = []
        self.triggers: asyncio.Queue = asyncio.Queue()
        self.schedule: list[dict] = []
        self.last_activity = time.time()
        self.last_proactive = 0.0

    @property
    def display_name(self) -> str:
        return self.character.display_name

    def take_trigger(self) -> dict | None:
        try:
            return self.triggers.get_nowait()
        except asyncio.QueueEmpty:
            return None

    def __repr__(self) -> str:  # pragma: no cover
        return f"<CharacterRuntime {self.id}>"


class AgentRuntime:
    def __init__(self, config: dict | None = None, *,
                 state_dir=None):
        self.config = config or load_config()
        self.characters = characters.load(self.config)
        self.primary_id = self.characters.primary_id
        self.char_runtime: dict[str, CharacterRuntime] = {
            char.id: CharacterRuntime(char) for char in self.characters}

        self.state = StateHub(state_dir) if state_dir else StateHub()
        self.journal = Journal()
        self.presence = Presence(self.state)
        self.router = OutputRouter(self.presence, self.state, self.journal)
        self.router.characters = self.characters

        self.emails: dict = {}          # character -> EmailChannel
        self.email = None               # 兼容旧引用 = 主角色（plana）的邮箱
        self._last_proactive = 0.0      # 主动说话共享冷却（两个角色一起算）

        # 桌面聊天去抖：老师连发的消息先攒着，安静 trigger_quiet_sec 且
        # 输入框里没有草稿了再一起触发大脑（详见 _desktop_chat_loop）。
        self._desktop_chat_pending: list[dict] = []
        self._desktop_chat_last = 0.0

        # 群聊拌嘴链状态（见顶部 BICKER_* 常量）
        self._bicker_chain = 0
        self._bicker_budget = random.randint(*BICKER_BUDGET_RANGE)
        self._bicker_last_ts = 0.0

        # 超级模式（桌面端聊天右上角开关）：开 = 数字身体完全权限。
        # 落盘在 state/settings.json，重启后保留（开关本身就是要用户手动关的）。
        self._settings_path = self.state.dir / "settings.json"
        self.super_mode = False
        self._load_settings()

        # 数字身体（任务队列 + dsh）；on_report 把完成事件送回发起者的大脑
        from digital.runtime import DigitalRuntime
        self.digital = DigitalRuntime(
            self.config["digital"], self.state, self.journal,
            on_report=self._on_digital_report, registry=self.characters)
        self.digital.super_mode_provider = lambda: self.super_mode

        from digital.channels.desktop import DesktopChannel
        self.desktop = DesktopChannel(self.state, self.journal)
        self.router.desktop = self.desktop

        self._background: list = []
        self._started = False
        # 两个大脑会在同一时刻落盘（各自轮末），上下文文件是共享的，
        # 必须串行化，否则 to_thread 的两个写线程会互相截断 JSON。
        self._save_lock = asyncio.Lock()

    # ---------------------------------------------------------------- 兼容 ----
    #
    # 旧代码/测试按单角色写的（runtime.mind、runtime.triggers ...），这里
    # 把它们指向主角色（plana），行为与多角色化之前一致。

    def _primary(self) -> CharacterRuntime:
        return self.char_runtime[self.primary_id]

    @property
    def mind(self):
        return self._primary().mind

    @property
    def manager(self):
        return self._primary().manager

    @property
    def control_sys_prompt(self) -> str:
        return self._primary().control_sys_prompt

    @control_sys_prompt.setter
    def control_sys_prompt(self, value: str) -> None:
        self._primary().control_sys_prompt = value

    @property
    def chat_sys_prompt(self) -> str:
        return self._primary().chat_sys_prompt

    @chat_sys_prompt.setter
    def chat_sys_prompt(self, value: str) -> None:
        self._primary().chat_sys_prompt = value

    @property
    def control_messages(self) -> list:
        return self._primary().control_messages

    @control_messages.setter
    def control_messages(self, value: list) -> None:
        self._primary().control_messages = value

    @property
    def chat_messages(self) -> list:
        return self._primary().chat_messages

    @chat_messages.setter
    def chat_messages(self, value: list) -> None:
        self._primary().chat_messages = value

    @property
    def triggers(self) -> asyncio.Queue:
        return self._primary().triggers

    @property
    def schedule(self) -> list:
        return self._primary().schedule

    @schedule.setter
    def schedule(self, value: list) -> None:
        self._primary().schedule = value

    # ---------------------------------------------------------------- 启动 ----

    @classmethod
    async def create(cls, config: dict | None = None, *,
                     state_dir=None) -> "AgentRuntime":
        runtime = cls(config, state_dir=state_dir)
        await runtime._bootstrap()
        return runtime

    async def _bootstrap(self) -> None:
        # 老部署的记忆文件直接躺在 memory/ 下：先挪进 memory/plana/（只做一次）
        await asyncio.to_thread(characters.migrate_legacy_memory, self.config)
        # 每个角色都先在 token 账本里开一个空池（桌面端 token 面板分列显示）
        for char in self.characters.all():
            token_ledger.ensure(char.id)

        # 世界记忆（memory/world.json）全局共享：第一个有 AR 画面的角色建，
        # 其它角色直接引用同一个对象。按"有 AR 画面的排前面"遍历，
        # 保证共享世界与视觉记忆的来源角色先初始化。
        shared_world = None
        world_dir = str(characters.memory_root(self.config))
        ordered = sorted(self.characters.all(),
                         key=lambda char: 0 if char.perceives_ar else 1)
        for char in ordered:
            cr = self.char_runtime[char.id]
            char.memory_path.mkdir(parents=True, exist_ok=True)
            mind = await asyncio.to_thread(
                inner_world.InnerWorld, char, registry=self.characters,
                base_dir=char.memory_dir, world_dir=world_dir,
                shared_world=shared_world)
            if shared_world is None and char.perceives_ar:
                shared_world = mind.world
            await asyncio.to_thread(mind.tick)
            manager = await asyncio.to_thread(
                memory_utils.MemoryManager, char.memory_dir,
                character=char.id, display_name=char.display_name)
            mind.manager = manager
            cr.mind, cr.manager = mind, manager

            inner_block = mind.control_context_block()
            cr.control_sys_prompt = ai_utils.build_control_prompt(
                char, self.characters) + (
                f"\n\n{inner_block}" if inner_block else "")
            cr.chat_sys_prompt = self._compose_chat_prompt(cr, inner_block)

            # 恢复上下文（跨重启续聊；system 里的记忆/内心是旧快照，刷成当前）
            cr.control_messages = await asyncio.to_thread(
                ai_utils.load_context, "control_context", char.memory_dir)
            if cr.control_messages \
                    and cr.control_messages[0].get("role") == "system":
                cr.control_messages[0]["content"] = cr.control_sys_prompt
            else:
                cr.control_messages = [
                    {"role": "system", "content": cr.control_sys_prompt}]
                await asyncio.to_thread(ai_utils.save_context,
                                        cr.control_messages, "control_context",
                                        char.memory_dir)

            cr.chat_messages = await asyncio.to_thread(
                ai_utils.load_context, "chat_context", char.memory_dir)
            if cr.chat_messages and cr.chat_messages[0].get("role") == "system":
                cr.chat_messages[0]["content"] = cr.chat_sys_prompt
            else:
                cr.chat_messages = [
                    {"role": "system", "content": cr.chat_sys_prompt}]
                await asyncio.to_thread(ai_utils.save_context,
                                        cr.chat_messages, "chat_context",
                                        char.memory_dir)

        # 上下文都恢复完了：第一次启用聊天持久化时回填界面历史
        self._seed_chat_from_context()

        # 邮箱通道：每个角色一个独立数字身份；授权码没到就只显示"等授权码"
        self._setup_email()

        # 控制台状态 -> 桌面状态快照（每轮的阶段/决策能实时出现在桌面端）
        brain_console.set_state_hook(self._mirror_console)
        self.state.update("presence", **self.presence.snapshot())
        self.state.update("digital", enabled=bool(
            self.config["digital"].get("enabled")))
        self.state.update("settings", super_mode=self.super_mode)
        self.journal.record(
            "runtime", "Agent Runtime 启动",
            " · ".join(f"{c.display_name} 记忆 "
                       f"{len(self.char_runtime[c.id].manager.entries)} 条"
                       for c in self.characters.all()),
            status="ok")

    def _compose_chat_prompt(self, cr: CharacterRuntime,
                             inner_block: str,
                             memory_prompt: str | None = None) -> str:
        prompt = ai_utils.build_chat_prompt(cr.character, self.characters)
        text = memory_prompt if memory_prompt is not None \
            else cr.manager.get_memory_prompt() if cr.manager else ""
        if text:
            prompt += f"\n\n{text}"
        if inner_block:
            prompt += f"\n\n{inner_block}"
        sticker_block = self.sticker_prompt_block()
        if sticker_block:
            prompt += f"\n\n{sticker_block}"
        return prompt

    # ---------------------------------------------------------------- 表情包 ----

    def sticker_items(self) -> list[dict]:
        """stickers/stickers.json 的清单（带 mtime 缓存，改了文件即时生效）。

        name 是聊天标记 [表情:name] 里的名字；缺省用文件名去扩展名。
        """
        directory = self.state.dir.parent / "stickers"
        manifest = directory / "stickers.json"
        try:
            stamp = manifest.stat().st_mtime_ns
        except OSError:
            return []
        if getattr(self, "_sticker_stamp", None) == stamp:
            return self._sticker_items
        items: list[dict] = []
        try:
            raw = json.loads(manifest.read_text("utf-8"))
        except (OSError, ValueError):
            raw = []
        for entry in raw if isinstance(raw, list) else []:
            if not isinstance(entry, dict):
                continue
            filename = Path(str(entry.get("filename", ""))).name
            if not filename or not (directory / filename).is_file():
                continue
            name = str(entry.get("name") or Path(filename).stem).strip()
            desc = str(entry.get("content") or "").strip()
            if name:
                items.append({"name": name, "file": filename, "desc": desc})
        self._sticker_stamp = stamp
        self._sticker_items = items
        return items

    def sticker_prompt_block(self) -> str:
        """聊天系统提示里的表情包说明书；没有表情包时返回空串。"""
        items = self.sticker_items()
        if not items:
            return ""
        lines = "\n".join(
            f"- [表情:{item['name']}]：{item['desc'] or item['name']}"
            for item in items)
        return (
            "表情包\n"
            f"你有下面这些表情包（名字要一字不差地照抄）：\n{lines}\n"
            "想发表情时，单独发一条内容只有 [表情:名字] 的消息，"
            "不要在里面掺别的文字；文字和表情混着说时只发文字。\n"
            "老师的消息里出现 [表情:xxx]，意思是老师发了一个表情包，"
            "含义就是那个表情本身。不要发明列表以外的表情，"
            "也不要把 [表情:xxx] 嵌进长句子里。")

    def _seed_chat_from_context(self) -> None:
        """第一次启用聊天持久化时，用 chat_context 回填界面能看到的历史。

        chat_context 里存的是"喂给模型的整段提示"（带时间/原因/图片），直接
        显示会很脏；这里只抽用户原话（'''...'''）和助手回复，像数字汇报这类
        内部触发跳过。只在 state.chat 为空时执行一次（用主角色的旧上下文）。
        """
        if self.state.data.get("chat"):
            return
        cr = self._primary()
        seeded = 0
        for message in cr.chat_messages[1:]:
            role = message.get("role")
            content = message.get("content")
            if role == "user":
                if isinstance(content, str):
                    text = content
                elif isinstance(content, list):
                    text = " ".join(
                        str(part.get("text", "")) for part in content
                        if isinstance(part, dict) and part.get("type") == "text")
                else:
                    text = ""
                match = re.search(r"'''(.+?)'''", text, re.S)
                if match:
                    self.state.push_chat("user", match.group(1).strip(),
                                         "restored", cr.id, cr.conversation)
                    seeded += 1
                elif "邮件" in text and "主题：" in text:
                    subject = text.split("主题：", 1)[1].splitlines()[0].strip()
                    self.state.push_chat("user", f"（邮件）{subject}", "restored",
                                         "teacher", cr.conversation)
                    seeded += 1
            elif role == "assistant" and isinstance(content, str) \
                    and content.strip():
                for part in split_utterances(content):
                    self.state.push_chat("assistant", part, "restored",
                                         cr.id, cr.conversation)
                    seeded += 1
        if seeded:
            self.journal.record("runtime", "聊天记录回填",
                                f"{seeded} 条（来自 chat_context）", status="ok")

    def _setup_email(self) -> None:
        email_cfg = self.config.get("email") or {}
        if not email_cfg.get("enabled"):
            return
        from digital.channels.email import EmailChannel
        for char in self.characters.all():
            key = char.email_key
            address = str(email_cfg.get(f"{key}_email")
                          or (email_cfg.get("plana_email")
                              if char.id == self.primary_id else "") or "")
            password = str(email_cfg.get(f"{key}_password")
                           or (email_cfg.get("plana_password")
                               if char.id == self.primary_id else "") or "")
            if not address:
                continue
            if not password:
                # 拍板 #5：授权码没到手，通道留桩不启用，状态页如实显示
                self.state.set_character_inbox(
                    char.id, address=address, configured=False,
                    waiting_code=True, unread=0, last=[])
                self.journal.record(
                    "mail", f"{char.display_name}的邮箱通道待启用",
                    f"{address} 缺少授权码（email.{key}_password 为空）",
                    status="warn", character=char.id)
                continue
            channel = EmailChannel(
                email_cfg, self.state, self.journal,
                self._email_trigger_for(char.id), character=char)
            self.emails[char.id] = channel
        self.email = self.emails.get(self.primary_id)
        self.router.email = self.email
        self.router.emails = dict(self.emails)

    def _email_trigger_for(self, char_id: str):
        def enqueue(kind: str, **payload):
            self.enqueue_trigger(kind, character=char_id, **payload)
        return enqueue

    def email_for(self, character) -> object | None:
        char_id = getattr(character, "id", character)
        return self.emails.get(char_id)

    # ---------------------------------------------------------------- 设置 ----

    def _load_settings(self) -> None:
        try:
            data = json.loads(self._settings_path.read_text("utf-8"))
        except (OSError, ValueError):
            data = {}
        self.super_mode = bool(data.get("super_mode", False))

    def _save_settings(self) -> None:
        try:
            self.state.dir.mkdir(parents=True, exist_ok=True)
            tmp = self._settings_path.with_suffix(".json.tmp")
            tmp.write_text(json.dumps(
                {"super_mode": bool(self.super_mode), "updated": time.time()},
                ensure_ascii=False, indent=1), encoding="utf-8")
            os.replace(tmp, self._settings_path)
        except OSError:
            pass

    async def set_super_mode(self, enabled: bool) -> bool:
        """开/关超级模式：数字身体从下一轮任务开始用完全权限（无需审批）。"""
        self.super_mode = bool(enabled)
        self._save_settings()
        self.state.update("settings", super_mode=self.super_mode,
                          updated=time.time())
        self.journal.record(
            "presence", "超级模式" + ("开启" if self.super_mode else "关闭"),
            ("数字身体可访问任意路径、修改任意文件，且不再经过权限审批"
             if self.super_mode else "回到普通权限：只读工作区/工作副本内改动"),
            status="warn" if self.super_mode else "ok")
        log(f"runtime: super_mode={self.super_mode}", "WARNING", save=False)
        return self.super_mode

    # ---------------------------------------------------------------- 循环 ----

    async def serve(self) -> None:
        """拉起所有后台循环：状态落盘、在场、命令、数字身体、邮箱。"""
        if self._started:
            return
        self._started = True
        await self.digital.start()
        for channel in self.emails.values():
            self._background.append(asyncio.create_task(channel.serve()))
        await asyncio.gather(
            self.presence.serve(),
            self.state.serve(),
            self._command_loop(),
            self._desktop_chat_loop(),
            self.digital.serve(),
            *self._background,
        )

    async def _command_loop(self) -> None:
        """轮询桌面端投递的命令文件（state/inbox/*.json）。"""
        while True:
            for command in self.state.commands.poll():
                try:
                    await self._handle_command(command)
                except Exception as error:
                    log(f"runtime: 命令处理失败 {error}", "ERROR")
                    self.journal.record("error", "桌面命令处理失败", str(error),
                                        status="error")
            await asyncio.sleep(0.4)

    async def _desktop_chat_loop(self) -> None:
        """桌面聊天消息的去抖窗口（语音去抖的桌面版，见 relay/events.py）。

        老师发一条消息后：安静 trigger_quiet_sec 且输入框没有草稿了，攒下的
        消息才一起触发大脑——连发几条只算一轮，两个角色一起等。老师在输入
        框里继续打字（PlanaDesktop 随轮询上报 state/draft.json）时窗口一直
        不开；草稿被发出或清空算一次新的"老师还在输入"，重新进去抖。
        """
        quiet_sec = self._desktop_quiet_sec()
        drafting = False
        while True:
            await asyncio.sleep(0.25)
            now_drafting = self.state.teacher_drafting()
            if now_drafting != drafting:
                # 草稿发出/清空是新的输入活动：安静期从这里重新起算
                drafting = now_drafting
                self._desktop_chat_last = time.monotonic()
            if not self._desktop_chat_pending or now_drafting:
                continue
            if time.monotonic() - self._desktop_chat_last < quiet_sec:
                continue
            self._flush_desktop_chat()

    def _desktop_quiet_sec(self) -> float:
        try:
            value = float((self.config.get("llm") or {}).get(
                "trigger_quiet_sec", 2.0) or 0.0)
        except (TypeError, ValueError):
            value = 2.0
        return max(0.0, value)

    def _flush_desktop_chat(self) -> None:
        """去抖窗口结束：把攒下的桌面消息一起交给大脑（一轮看完）。"""
        pending, self._desktop_chat_pending = self._desktop_chat_pending, []
        group_texts: list[str] = []
        group_images: list[str] = []
        dm_texts: dict[str, list[str]] = {}
        dm_images: dict[str, list[str]] = {}
        for item in pending:
            images = [str(img) for img in item.get("images") or []
                      if str(img).strip()]
            if item["conversation"] == "group":
                group_texts.append(item["text"])
                group_images.extend(images)
            else:
                dm_texts.setdefault(item["conversation"], []).append(
                    item["text"])
                dm_images.setdefault(item["conversation"], []).extend(images)
        if group_texts:
            # 逐条进两人的合并上下文（保留"老师连发几条"的节奏），
            # 但触发只发一次、文本合并，两个大脑各醒一轮就够
            for cr in self.group_members():
                for text in group_texts:
                    self._append_chat_context(
                        cr, f"【老师在群里说】\n{text}", "group_teacher")
                self.enqueue_trigger(
                    "group_message", character=cr.id,
                    text="\n".join(group_texts),
                    images=group_images or None)
        for conversation, texts in dm_texts.items():
            char = self.characters.maybe(
                conversation.replace("_dm", "")
                if conversation.endswith("_dm") else None
            ) or self.characters.get()
            self.enqueue_trigger("desktop_message", character=char.id,
                                 text="\n".join(texts),
                                 images=dm_images.get(conversation) or None,
                                 conversation=char.conversation)

    async def _handle_command(self, command: dict) -> None:
        kind = str(command.get("type", ""))
        if kind == "chat":
            text = str(command.get("text", "")).strip()
            # 兼容旧单图字段 image；新协议是多图 images 列表
            images = [str(item) for item in command.get("images") or []
                      if str(item).strip()]
            legacy = str(command.get("image") or "").strip()
            if legacy and legacy not in images:
                images.insert(0, legacy)
            if not text and not images:
                return
            if not text:
                text = "（图片）"
            conversation = str(command.get("conversation") or "").strip()
            if conversation == "group":
                chat_conversation = "group"
            else:
                char = self.characters.maybe(
                    conversation.replace("_dm", "")
                    if conversation.endswith("_dm") else None
                ) or self.characters.get()
                chat_conversation = char.conversation
            # 消息立刻上屏（桌面端轮询 state.chat 马上能看到），但触发大脑
            # 要走去抖：老师可能正在输入框里打下一句，等安静下来一起触发。
            self.state.push_chat("user", text, "desktop", "teacher",
                                 chat_conversation,
                                 image=images[0] if images else None)
            self._desktop_chat_pending.append(
                {"text": text, "conversation": chat_conversation,
                 "images": images})
            self._desktop_chat_last = time.monotonic()
        elif kind == "approve":
            await self.digital.approve(str(command.get("id", "")))
        elif kind == "reject":
            await self.digital.reject(str(command.get("id", "")))
        elif kind == "cancel":
            await self.digital.cancel(str(command.get("id", "")))
        elif kind == "enqueue":
            await self.digital.enqueue(
                kind=str(command.get("kind", "observe")),
                title=str(command.get("title", "")),
                prompt=str(command.get("prompt", "")),
                source={"kind": "desktop"},
                character=str(command.get("character") or self.primary_id))
        elif kind == "ping":
            self.state.mark_desktop_seen()
        elif kind == "super_mode":
            await self.set_super_mode(bool(command.get("enabled")))
        else:
            self.journal.record("error", "未知桌面命令", kind, status="warn")

    # ---------------------------------------------------------------- 触发 ----

    def _cr(self, character=None) -> CharacterRuntime:
        if getattr(character, "id", None):
            return self.char_runtime[self.characters.get(character.id).id]
        char = self.characters.get(character)
        return self.char_runtime[char.id]

    def group_members(self) -> list[CharacterRuntime]:
        return [self.char_runtime[char.id]
                for char in self.characters.group_members()]

    def enqueue_trigger(self, kind: str, character=None, **payload) -> None:
        """把一条外部事件送进某个角色的大脑（非阻塞）。

        character 缺省时按类型路由：群聊消息发给所有群成员，其它给主角色。
        """
        kind = str(kind)
        if character is None:
            if kind in GROUP_TRIGGERS:
                for cr in self.group_members():
                    self._enqueue(cr, kind, **payload)
                return
            character = self.primary_id
        self._enqueue(self._cr(character), kind, **payload)

    def _enqueue(self, cr: CharacterRuntime, kind: str, **payload) -> None:
        """能力位过滤 + 入队（阿罗娜没有 AR 感知，AR 事件永远不进她的队列）。"""
        char = cr.character
        if kind in AR_TRIGGERS and not char.perceives_ar:
            return
        if kind in GROUP_TRIGGERS and not char.perceives_group:
            return
        if kind == "desktop_message" and not char.perceives_desktop:
            return
        item = {"kind": kind, "character": char.id, **payload}
        cr.triggers.put_nowait(item)

    def take_trigger(self, character=None) -> dict | None:
        return self._cr(character).take_trigger()

    async def teacher_group_message(self, text: str) -> None:
        """老师在群里的发言：进每条可见上下文，并同时触发所有群成员。"""
        text = str(text or "").strip()
        if not text:
            return
        self._reset_bicker_chain()
        self.state.push_chat("user", text, "desktop", "teacher", "group")
        for cr in self.group_members():
            self._append_chat_context(
                cr, f"【老师在群里说】\n{text}", "group_teacher")
            self.enqueue_trigger("group_message", character=cr.id, text=text)

    def _append_chat_context(self, cr: CharacterRuntime, text: str,
                             source: str) -> None:
        """把一条"别人说的话"按来源标注塞进该角色的合并 chat 上下文。"""
        cr.chat_messages.append({"role": "user", "content": text,
                                 "source": source})

    def _reset_bicker_chain(self) -> None:
        """老师开口（或链超时）后重置：新的一段互聊，重抽唤醒预算。"""
        self._bicker_chain = 0
        self._bicker_budget = random.randint(*BICKER_BUDGET_RANGE)
        self._bicker_last_ts = 0.0

    async def broadcast_group_utterance(self, speaker: CharacterRuntime,
                                        text: str) -> None:
        """一个角色在群里说话了：记进其他群成员的上下文，按预算唤醒他们（拌嘴）。

        上下文永远写入（消息不丢，对方"看到但没被叫醒"）；预算外且没被
        点名的发言只按 BICKER_WAKE_P 概率唤醒对方大脑，避免两个 AI 无限
        乒乓互回烧 token。
        """
        now = time.monotonic()
        if self._bicker_last_ts and \
                now - self._bicker_last_ts > BICKER_CHAIN_RESET_SEC:
            self._reset_bicker_chain()
        self._bicker_chain += 1
        self._bicker_last_ts = now
        # 越过 nudge 阈值、或已经超出预算还醒着的，都带一句"收尾"提示
        nudge = (self._bicker_chain >= BICKER_NUDGE_AT
                 or self._bicker_chain > self._bicker_budget)
        for cr in self.group_members():
            if cr.id == speaker.id:
                continue
            self._append_chat_context(
                cr, f"【{speaker.display_name}在群里说】\n{text}", "group_peer")
            addressed = cr.display_name in text   # 点名必唤醒
            if (self._bicker_chain <= self._bicker_budget or addressed
                    or random.random() < BICKER_WAKE_P):
                self.enqueue_trigger("group_bicker", character=cr.id,
                                     text=text, speaker=speaker.id,
                                     chain=self._bicker_chain, nudge=nudge)
            else:
                log(f"[拌嘴] 连续第{self._bicker_chain}条（预算{self._bicker_budget}），"
                    f"{speaker.display_name}的发言只同步不唤醒 {cr.display_name}",
                    save=False)

    def _on_digital_report(self, task: dict) -> None:
        """数字身体干完活 -> 只触发发起者的那一轮汇报。"""
        self.enqueue_trigger("digital_report", character=task.get("character"),
                             task=task)

    # ---------------------------------------------------------------- 说话 ----

    async def speak(self, text: str, *, character=None,
                    conversation: str | None = None,
                    source: str = "auto", urgency: str = "normal",
                    destination: str | None = None) -> bool:
        """统一出口：路由 + 群聊广播（拌嘴素材）。返回是否投递成功。

        chat 模型可以用 [SEP] 把一次回复拆成几条消息（像真人连发）：桌面
        路由逐条走（各自成一条气泡），但对群友只算**一次**发言——上下文
        合并成一条、拌嘴触发只发一次，避免拆条把对方叫醒两轮。AR 语音
        出口例外：合并成一整段只发一次合成请求（逐条合成太慢），见下。
        """
        cr = self._cr(character)
        char_id, conv = conversation_of(cr.id, conversation)
        if destination == "group" and cr.character.perceives_group:
            conv = "group"
        elif destination == "dm":
            conv = cr.conversation
        if conv == "group" and not cr.character.perceives_group:
            conv = cr.conversation
        parts = split_utterances(text)
        # 要开口了：把这个角色所有会话的"正在输入"都收掉（她一次只说一件事）
        self.clear_typing(character=cr.id, all_conversations=True)
        if not parts:
            return False
        # AR 语音整段合成：[SEP] 分条只对桌面气泡有意义，语音逐条发的话每条
        # 都要付一次 GPT-SoVITS 请求的固定开销，总时长显著变长。桌面分条不变。
        spoken_parts = parts
        if len(parts) > 1 and self.router.routes_to_ar_speech(
                cr.character, conv, source):
            spoken_parts = [join_utterances(parts)]
        delivered = False
        try:
            for index, part in enumerate(spoken_parts):
                if index:
                    # 连发的几条之间停一下：一下子蹦出两条气泡太假
                    await asyncio.sleep(self._sep_delay(part))
                delivered = await self.router.speak(
                    part, character=cr.id, conversation=conv, source=source,
                    urgency=urgency, destination=destination) or delivered
        finally:
            self.clear_typing(character=cr.id, all_conversations=True)
        if conv == "group":
            await self.broadcast_group_utterance(cr, "\n".join(parts))
        return delivered

    def _sep_delay(self, previous: str = "") -> float:
        """[SEP] 分条之间的停顿：配置里的基准值 + 按上一条长度加一点点。"""
        try:
            base = float((self.config.get("llm") or {}).get(
                "sep_delay_sec", 0.6) or 0.0)
        except (TypeError, ValueError):
            base = 0.6
        base = max(0.0, min(base, 5.0))
        extra = min(0.9, len(str(previous or "")) * 0.012)
        return min(2.5, base + extra)

    # ------------------------------------------------------- 正在输入（typing）----

    def set_typing(self, conversation: str | None = None, *,
                   character=None, ttl: float | None = None) -> None:
        """大脑决定要说话后打个"正在输入"标记（桌面端画三个跳动的球）。"""
        cr = self._cr(character)
        if ttl is None:
            try:
                ttl = float((self.config.get("llm") or {}).get(
                    "typing_timeout_sec", 120.0) or 120.0)
            except (TypeError, ValueError):
                ttl = 120.0
        self.state.set_typing(cr.id, conversation or cr.conversation, ttl=ttl)

    def clear_typing(self, conversation: str | None = None, *,
                     character=None, all_conversations: bool = False) -> None:
        cr = self._cr(character)
        self.state.clear_typing(
            cr.id, None if all_conversations else conversation)

    def proactive_ready(self) -> bool:
        """主动说话共享冷却：任一人主动开口都会重置两人的计时。"""
        return (time.time() - self._last_proactive) >= self._proactive_cooldown()

    def mark_proactive(self) -> None:
        self._last_proactive = time.time()

    def _proactive_cooldown(self) -> float:
        try:
            value = float((self.config.get("llm") or {}).get(
                "proactive_cooldown_sec", 45.0) or 0.0)
        except (TypeError, ValueError):
            value = 45.0
        return max(0.0, value)

    def duty_character(self) -> CharacterRuntime:
        """自发任务值日表：今天轮到谁，谁才可以自己找活干。"""
        ids = self.characters.ids()
        if len(ids) <= 1:
            return self._cr(ids[0] if ids else None)
        try:
            allowed = (self.config.get("digital") or {}).get(
                "self_initiated", {}).get("duty") or ids
            allowed = [characters.normalize_id(item)
                       for item in allowed if characters.normalize_id(item) in ids]
        except (AttributeError, TypeError):
            allowed = ids
        if not allowed:
            allowed = ids
        return self._cr(allowed[date.today().toordinal() % len(allowed)])

    def self_initiated_allowed(self, character=None) -> bool:
        """自发任务：总开关 + 今天轮到这个角色值班（值日表）。"""
        settings = (self.config.get("digital") or {}).get("self_initiated") or {}
        if not settings.get("enabled", True):
            return False
        return self.duty_character().id == self._cr(character).id

    # ---------------------------------------------------------------- 提示块 ----

    def digital_block(self) -> str:
        """当前数字身体状态（注入决策/对话，回答"你在干嘛"时不用猜）。"""
        digital = self.digital
        lines = []
        current = digital.tasks.get(digital._current_id) \
            if digital._current_id else None
        if current:
            steps = current.get("steps") or []
            last = steps[-1].get("summary", "") if steps else ""
            lines.append(f"你正在替老师做：{current['title']}"
                         + (f"（最近一步：{last[:120]}）" if last else ""))
        queued = digital._queue.qsize()
        if queued:
            lines.append(f"还有 {queued} 个任务排队。")
        stats = digital.tasks.today_stats()
        if stats.get("done") or stats.get("failed"):
            lines.append(f"今天你已完成 {stats.get('done', 0)} 个任务，"
                         f"失败 {stats.get('failed', 0)} 个。")
        if not lines:
            return ""
        return "[数字身体（你在电脑里的部分）]\n" + "\n".join(lines)

    # ---------------------------------------------------------------- 邮件 ----

    async def send_mail(self, subject: str, text: str, *,
                        character=None) -> bool:
        """角色主动给老师发邮件（大脑的 mail 行为出口）。

        正文由对话模型用她自己的口吻写好再传进来；这里只负责递送、记日志，
        并把"我发了封信"留在桌面聊天记录里，方便回看。
        """
        cr = self._cr(character)
        channel = self.emails.get(cr.id)
        if channel is None:
            self.journal.record("mail", "发信失败",
                                f"{cr.display_name}的邮箱通道未配置",
                                status="error", character=cr.id)
            return False
        sent = await channel.send_mail(subject, text)
        if sent:
            self.state.push_chat("assistant", f"（邮件）{subject}\n{text}",
                                 "email", cr.id, cr.conversation)
        return sent

    # ---------------------------------------------------------------- 记忆 ----

    def refresh_chat_prompt(self, character=None) -> None:
        """记忆/内心变化后重建对话 system prompt（下一轮生效）。

        character 缺省 = 所有角色（记忆抽取/反思通常只动一个，调用方传 id）。
        """
        targets = [self._cr(character)] if character is not None \
            else list(self.char_runtime.values())
        for cr in targets:
            inner_block = cr.mind.control_context_block() if cr.mind else ""
            cr.chat_sys_prompt = self._compose_chat_prompt(cr, inner_block)
            if cr.chat_messages and cr.chat_messages[0].get("role") == "system":
                cr.chat_messages[0] = {"role": "system",
                                       "content": cr.chat_sys_prompt}

    async def save(self) -> None:
        """一轮结束：所有角色的上下文 + 内心状态落盘（多大脑串行）。"""
        async with self._save_lock:
            for char in self.characters.all():
                cr = self.char_runtime[char.id]
                if cr.manager is None:
                    continue
                # 深拷贝：另一个大脑可能正在往自己的上下文里追加消息，
                # to_thread 的写线程不能直接迭代会变的 list。
                control = copy.deepcopy(cr.control_messages)
                chat = copy.deepcopy(cr.chat_messages)
                await asyncio.to_thread(ai_utils.save_context,
                                        control, "control_context",
                                        char.memory_dir)
                await asyncio.to_thread(ai_utils.save_context,
                                        chat, "chat_context",
                                        char.memory_dir)
                await asyncio.to_thread(cr.mind.save)
            self.state.flush()

    # ---------------------------------------------------------------- 状态 ----

    def update_brain(self, character, **fields) -> None:
        self.state.set_brains(getattr(character, "id", character), **fields)

    def _mirror_console(self, payload: dict) -> None:
        """控制台状态机 -> state.brains（桌面端按角色显示当前轮）。"""
        data = dict(payload or {})
        char_id = data.pop("character", "") or self.primary_id
        self.state.set_brains(char_id, **data)
        if "mood" in data and data["mood"]:
            self.presence.set_mood(str(data["mood"]))
            self.state.update("presence", mood=str(data["mood"]))
