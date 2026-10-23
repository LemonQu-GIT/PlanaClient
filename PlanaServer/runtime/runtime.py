"""AgentRuntime：两个身体共享的那根脊柱。

它拥有的东西（进程内唯一）：

  - 记忆：MemoryManager（memory.md）+ 对话/决策上下文（control/chat_context）
  - 内心：InnerWorld（情绪/关系/时间感/好奇/视觉记忆/反思）
  - 状态：StateHub（写 state/state.json，桌面端读）
  - 日志：Journal（写 state/journal.jsonl，桌面端"活动记录"）
  - 在场：Presence（ar / desktop / away）
  - 路由：OutputRouter（一句话从哪个身体说出去）
  - 数字身体：DigitalRuntime（任务队列 + dsh）
  - 通道：DesktopChannel（状态式，无需后台线程）+ EmailChannel（轮询）
  - 触发：统一的一个 asyncio 队列（邮件/桌面/数字汇报都从这里进大脑）

两个身体都只跟这个对象打交道，彼此不直接 import——`embodiment` 和 `digital`
谁都不认识谁，这正是"同一个她、两种身体"的代码表达。

启动顺序（ai_main.py）：
    runtime = await AgentRuntime.create()
    runtime.router.actions = embodiment.actions   # 现实身体的"嘴"
    await asyncio.gather(runtime.serve(), Brain(runtime).watchdog())
"""
import asyncio
import json
import os
import re
import time

import ai_utils
import inner_world
import memory_utils
from relay import brain_console
from relay.config_util import load_config
from relay.log_util import log

from .journal import Journal
from .presence import Presence
from .router import OutputRouter
from .state import StateHub


class AgentRuntime:
    def __init__(self, config: dict | None = None):
        self.config = config or load_config()
        self.state = StateHub()
        self.journal = Journal()
        self.presence = Presence(self.state)
        self.router = OutputRouter(self.presence, self.state, self.journal)

        self.mind = None              # inner_world.InnerWorld
        self.manager = None           # memory_utils.MemoryManager
        self.control_sys_prompt = ""
        self.chat_sys_prompt = ""
        self.control_messages: list = []
        self.chat_messages: list = []

        self.triggers: asyncio.Queue = asyncio.Queue()
        self.schedule: list[dict] = []   # 大脑排的计划（时间戳 + 内容）

        # 超级模式（桌面端聊天右上角开关）：开 = 数字身体完全权限。
        # 落盘在 state/settings.json，重启后保留（开关本身就是要用户手动关的）。
        self._settings_path = self.state.dir / "settings.json"
        self.super_mode = False
        self._load_settings()

        # 数字身体（任务队列 + dsh）；on_report 把完成事件送回大脑
        from digital.runtime import DigitalRuntime
        self.digital = DigitalRuntime(
            self.config["digital"], self.state, self.journal,
            on_report=self._on_digital_report)
        self.digital.super_mode_provider = lambda: self.super_mode

        from digital.channels.desktop import DesktopChannel
        self.desktop = DesktopChannel(self.state, self.journal)
        self.router.desktop = self.desktop
        self.email = None

        self._background: list = []
        self._started = False

    # ---------------------------------------------------------------- 启动 ----

    @classmethod
    async def create(cls, config: dict | None = None) -> "AgentRuntime":
        runtime = cls(config)
        await runtime._bootstrap()
        return runtime

    async def _bootstrap(self) -> None:
        # 内心世界 + 长期记忆（都是同步 IO，丢线程里加载）
        self.mind = await asyncio.to_thread(inner_world.InnerWorld)
        await asyncio.to_thread(self.mind.tick)
        self.manager = await asyncio.to_thread(memory_utils.MemoryManager)
        self.mind.manager = self.manager

        inner_block = self.mind.control_context_block()
        self.control_sys_prompt = ai_utils.control_sys_prompt + (
            f"\n\n{inner_block}" if inner_block else "")
        self.chat_sys_prompt = self._compose_chat_prompt(inner_block)

        # 恢复上下文（跨重启续聊；system 里的记忆/内心是旧快照，刷成当前）
        self.control_messages = await asyncio.to_thread(
            ai_utils.load_context, "control_context")
        if self.control_messages and self.control_messages[0].get("role") == "system":
            self.control_messages[0]["content"] = self.control_sys_prompt
        else:
            self.control_messages = [
                {"role": "system", "content": self.control_sys_prompt}]
            await asyncio.to_thread(ai_utils.save_context,
                                    self.control_messages, "control_context")

        self.chat_messages = await asyncio.to_thread(
            ai_utils.load_context, "chat_context")
        if self.chat_messages and self.chat_messages[0].get("role") == "system":
            self.chat_messages[0]["content"] = self.chat_sys_prompt
        else:
            self.chat_messages = [
                {"role": "system", "content": self.chat_sys_prompt}]
            await asyncio.to_thread(ai_utils.save_context,
                                    self.chat_messages, "chat_context")

        # 聊天记录从旧上下文回填（只在第一次没有 chat.jsonl 时做）
        self._seed_chat_from_context()

        # 邮箱通道（有账号且启用才建；失败不影响其它功能）
        email_cfg = self.config.get("email") or {}
        if email_cfg.get("enabled") and email_cfg.get("plana_email"):
            from digital.channels.email import EmailChannel
            self.email = EmailChannel(email_cfg, self.state, self.journal,
                                      self.enqueue_trigger)
            self.router.email = self.email

        # 控制台状态 -> 桌面状态快照（一轮的阶段/决策能实时出现在桌面端）
        brain_console.set_state_hook(self._mirror_console)
        self.state.update("presence", **self.presence.snapshot())
        self.state.update("digital", enabled=bool(
            self.config["digital"].get("enabled")))
        self.state.update("settings", super_mode=self.super_mode)
        self.journal.record("runtime", "Agent Runtime 启动",
                            f"记忆 {len(self.manager.entries)} 条 · "
                            f"内心 {self.mind.console_note()}",
                            status="ok")

    def _compose_chat_prompt(self, inner_block: str, memory_prompt: str | None = None) -> str:
        prompt = ai_utils.chat_sys_prompt
        text = memory_prompt if memory_prompt is not None \
            else self.manager.get_memory_prompt() if self.manager else ""
        if text:
            prompt += f"\n\n{text}"
        if inner_block:
            prompt += f"\n\n{inner_block}"
        return prompt

    def _seed_chat_from_context(self) -> None:
        """第一次启用聊天持久化时，用 chat_context 回填界面能看到的历史。

        chat_context 里存的是"喂给模型的整段提示"（带时间/原因/图片），直接
        显示会很脏；这里只抽用户原话（'''...'''）和助手回复，像数字汇报这类
        内部触发跳过。只在 state.chat 为空时执行一次。
        """
        if self.state.data.get("chat"):
            return
        seeded = 0
        for message in self.chat_messages[1:]:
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
                                         "restored")
                    seeded += 1
                elif "邮件" in text and "主题：" in text:
                    subject = text.split("主题：", 1)[1].splitlines()[0].strip()
                    self.state.push_chat("user", f"（邮件）{subject}", "restored")
                    seeded += 1
            elif role == "assistant" and isinstance(content, str) \
                    and content.strip():
                self.state.push_chat("assistant", content.strip(), "restored")
                seeded += 1
        if seeded:
            self.journal.record("runtime", "聊天记录回填",
                                f"{seeded} 条（来自 chat_context）", status="ok")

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
        if self.email is not None:
            self._background.append(asyncio.create_task(self.email.serve()))
        await asyncio.gather(
            self.presence.serve(),
            self.state.serve(),
            self._command_loop(),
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

    async def _handle_command(self, command: dict) -> None:
        kind = str(command.get("type", ""))
        if kind == "chat":
            text = str(command.get("text", "")).strip()
            if not text:
                return
            self.state.push_chat("user", text, "desktop")
            self.enqueue_trigger("desktop_message", text=text)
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
                source={"kind": "desktop"})
        elif kind == "ping":
            self.state.mark_desktop_seen()
        elif kind == "super_mode":
            await self.set_super_mode(bool(command.get("enabled")))
        else:
            self.journal.record("error", "未知桌面命令", kind, status="warn")

    # ---------------------------------------------------------------- 触发 ----

    def enqueue_trigger(self, kind: str, **payload) -> None:
        """把一条外部事件送进大脑（非阻塞；大脑在自己的节奏里消费）。"""
        item = {"kind": str(kind), **payload}
        self.triggers.put_nowait(item)

    def take_trigger(self) -> dict | None:
        try:
            return self.triggers.get_nowait()
        except asyncio.QueueEmpty:
            return None

    def _on_digital_report(self, task: dict) -> None:
        """数字身体干完活 -> 触发一轮汇报（不抢用户说话，普通优先级）。"""
        self.enqueue_trigger("digital_report", task=task)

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

    async def send_mail(self, subject: str, text: str) -> bool:
        """普拉娜主动给老师发邮件（大脑的 mail 行为出口）。

        正文由对话模型用她的口吻写好再传进来；这里只负责递送、记日志，
        并把"我发了封信"留在桌面聊天记录里，方便回看。
        """
        if self.email is None:
            self.journal.record("mail", "发信失败", "邮箱通道未配置", status="error")
            return False
        sent = await self.email.send_mail(subject, text)
        if sent:
            self.state.push_chat("assistant", f"（邮件）{subject}\n{text}", "email")
        return sent

    # ---------------------------------------------------------------- 记忆 ----

    def refresh_chat_prompt(self) -> None:
        """记忆/内心变化后重建对话 system prompt（下一轮生效）。"""
        inner_block = self.mind.control_context_block() if self.mind else ""
        self.chat_sys_prompt = self._compose_chat_prompt(inner_block)
        if self.chat_messages and self.chat_messages[0].get("role") == "system":
            self.chat_messages[0] = {"role": "system",
                                     "content": self.chat_sys_prompt}

    async def save(self) -> None:
        """一轮结束：上下文 + 内心状态落盘。"""
        await asyncio.to_thread(ai_utils.save_context,
                                self.control_messages, "control_context")
        await asyncio.to_thread(ai_utils.save_context,
                                self.chat_messages, "chat_context")
        await asyncio.to_thread(self.mind.save)
        self.state.flush()

    # ---------------------------------------------------------------- 镜像 ----

    def _mirror_console(self, payload: dict) -> None:
        """控制台状态机 -> state.brain（桌面端状态总览用）。"""
        self.state.update("brain", **payload)
        if "mood" in payload:
            self.presence.set_mood(str(payload["mood"]))
            self.state.update("presence", mood=str(payload["mood"]))
