"""状态快照（state/state.json）+ 命令箱（state/inbox/）。

两条链路都刻意用"文件"而不是进程间协议：

  PlanaServer  --写-->  state/state.json  --读-->  PlanaDesktop (GET /api/state)
  PlanaServer  <--读--  state/inbox/*.json <--写--  PlanaDesktop (POST /api/command)

好处：零新依赖、不要求两个进程共用 Python 环境、PlanaServer 重启后命令还在、
桌面端没开也不影响数字身体干活。写文件一律"临时文件 + os.replace"原子替换，
读的一方永远看不到半个 JSON。

状态里的 sections（presence/brain/digital/workspace/inbox/services）由各自的
生产者 update()；tasks 与 tokens 是快照时现取的（task_provider / tokens 模块），
避免数字身体和 UI 层互相 import。
"""
import copy
import json
import os
import threading
import time
from pathlib import Path

import characters
from relay import tokens as token_ledger

STATE_DIR = Path(__file__).resolve().parent.parent / "state"

CHAT_MAX = 240           # 桌面聊天窗口保留的消息条数（3 个会话共用这个上限）
FLUSH_MIN_INTERVAL = 0.4  # 两次落盘的最小间隔（秒），避免高频更新打盘
DRAFT_FRESH_SEC = 8.0     # 草稿上报的新鲜期：超过视为老师没在打字（桌面端挂了）
TYPING_TTL = 120.0        # "正在输入"标记的默认寿命（秒）：大脑中途崩了也会自己消失


def conversation_of(character: str | None, conversation: str | None = None) -> tuple[str, str]:
    """归一化消息归属：缺 character -> plana；缺 conversation -> 该角色的私信。"""
    char_id = characters.normalize_id(character)
    text = str(conversation or "").strip()
    return char_id, (text or f"{char_id}_dm")


class CommandInbox:
    """桌面端 -> PlanaServer 的命令队列（目录里一个命令一个 JSON 文件）。"""

    def __init__(self, path: Path):
        self.path = Path(path)
        self.processed = self.path.parent / "processed"

    def poll(self) -> list[dict]:
        """取走全部待处理命令（按文件名排序 = 投递顺序），处理过的挪进 processed/。

        读失败（正在写入/坏文件）就跳过，下一轮再试；不会丢别的命令。
        """
        commands = []
        try:
            files = sorted(self.path.glob("*.json"))
        except OSError:
            return commands
        for file in files:
            try:
                payload = json.loads(file.read_text("utf-8"))
            except (OSError, ValueError):
                continue
            if not isinstance(payload, dict):
                payload = {"type": "unknown", "raw": payload}
            payload.setdefault("_file", file.name)
            commands.append(payload)
            self._archive(file)
        return commands

    def _archive(self, file: Path) -> None:
        try:
            self.processed.mkdir(parents=True, exist_ok=True)
            os.replace(file, self.processed / file.name)
        except OSError:
            try:
                file.unlink()
            except OSError:
                pass


class StateHub:
    """进程内唯一的状态中心（写盘节流；快照随时可取）。"""

    def __init__(self, state_dir: Path = STATE_DIR):
        self.dir = Path(state_dir)
        self.path = self.dir / "state.json"
        self.commands = CommandInbox(self.dir / "inbox")
        self._lock = threading.Lock()
        self._last_flush = 0.0
        self._dirty = False
        self.data: dict = {
            "presence": {},
            "brain": {},       # 兼容旧 UI：镜像主角色（plana）的当前轮
            "brains": {},      # 每个角色一份：{plana: {...}, arona: {...}}
            "digital": {},
            "workspace": {},
            "inbox": {},
            "services": {},
            "approvals": [],
            "chat": [],
            "typing": {},      # 每角色每会话的"正在输入"截止时间戳
        }
        self.task_provider = None   # () -> list[dict]，由 DigitalRuntime 注入
        self.dir.mkdir(parents=True, exist_ok=True)
        self._chat_path = self.dir / "chat.jsonl"
        self._load_chat()

    # ---- 聊天记录持久化 ----
    #
    # state.chat 以前只在内存里：PlanaServer 一重启，桌面端聊天页就空了
    # （上下文还在 chat_context.json，但界面没东西显示）。现在每条消息追加到
    # state/chat.jsonl，启动时读回最近 CHAT_MAX 条；文件过大时启动顺手裁剪。

    def _load_chat(self) -> None:
        try:
            lines = self._chat_path.read_text("utf-8").splitlines()
        except OSError:
            return
        messages = []
        for line in lines[-(CHAT_MAX * 2):]:
            try:
                item = json.loads(line)
            except ValueError:
                continue
            if isinstance(item, dict) and item.get("text"):
                # 旧条目没有 character/conversation：按 plana 的私信补上
                char_id, conversation = conversation_of(
                    item.get("character"), item.get("conversation"))
                item["character"] = char_id
                item["conversation"] = conversation
                messages.append(item)
        # 文件太长就顺手裁掉旧的一半（只在启动时做，避免运行时写放大）
        if len(lines) > CHAT_MAX * 2:
            try:
                tmp = self._chat_path.with_suffix(".jsonl.tmp")
                tmp.write_text("\n".join(
                    json.dumps(item, ensure_ascii=False)
                    for item in messages[-CHAT_MAX:]) + "\n", encoding="utf-8")
                os.replace(tmp, self._chat_path)
            except OSError:
                pass
        self.data["chat"] = messages[-CHAT_MAX:]

    # ---- 写入侧 ----

    def update(self, section: str, **fields) -> None:
        """合并一个 section 的字段（brain/digital/... 都是扁平 dict）。"""
        with self._lock:
            target = self.data.setdefault(section, {})
            if not isinstance(target, dict):
                target = {}
                self.data[section] = target
            target.update(fields)
            self.data[section]["updated"] = time.time()
            self._dirty = True

    def set_approvals(self, items: list[dict]) -> None:
        with self._lock:
            self.data["approvals"] = list(items)
            self._dirty = True

    def set_brains(self, character: str, **fields) -> None:
        """写某个角色的当前轮状态（桌面端按会话显示"正在想……"）。

        plana 同时镜像进旧 `brain` 段：老 UI / 老脚本不用改。
        """
        char_id = characters.normalize_id(character)
        with self._lock:
            brains = self.data.setdefault("brains", {})
            entry = brains.setdefault(char_id, {})
            entry.update(fields)
            entry["updated"] = time.time()
            if char_id == characters.LEGACY_CHARACTER_ID:
                self.data.setdefault("brain", {}).update(fields)
                self.data["brain"]["updated"] = entry["updated"]
            self._dirty = True

    def set_character_inbox(self, character: str, **fields) -> None:
        """按角色写收件箱快照；plana 同时镜像到旧的顶层字段。"""
        char_id = characters.normalize_id(character)
        with self._lock:
            inbox = self.data.setdefault("inbox", {})
            characters_map = inbox.setdefault("characters", {})
            entry = characters_map.setdefault(char_id, {})
            entry.update(fields)
            entry["updated"] = time.time()
            if char_id == characters.LEGACY_CHARACTER_ID:
                inbox.update(fields)
            self._dirty = True

    def push_chat(self, role: str, text: str, source: str = "",
                  character: str | None = None,
                  conversation: str | None = None,
                  image: str | None = None) -> None:
        """桌面聊天窗口的一条消息（role: user/assistant），并落盘。

        character/conversation 决定它属于哪个角色的哪条会话流水；缺省是
        plana 的私信（旧调用行为不变）。模型上下文不按会话拆——每条消息
        都进对应角色那一条合并上下文（见 runtime/runtime.py）。
        image：随消息的图片，相对 state 目录的路径（桌面端上传）。
        """
        text = str(text or "").strip()
        if not text:
            return
        char_id, conversation = conversation_of(character, conversation)
        entry = {"role": str(role), "text": text,
                 "source": str(source), "ts": time.time(),
                 "character": char_id, "conversation": conversation}
        if image:
            entry["image"] = str(image)
        with self._lock:
            chat = self.data.setdefault("chat", [])
            chat.append(entry)
            if len(chat) > CHAT_MAX:
                del chat[:len(chat) - CHAT_MAX]
            self._dirty = True
        try:
            self.dir.mkdir(parents=True, exist_ok=True)
            with open(self._chat_path, "a", encoding="utf-8") as handle:
                handle.write(json.dumps(entry, ensure_ascii=False) + "\n")
        except OSError:
            pass

    # ---- "正在输入" ----
    #
    # 大脑决定要说话（decision 里有 chat）到消息真正上屏之间有几秒的生成时间，
    # 桌面端在这段时间里画三个跳动的小球（代替以前的"某某正在想……"）。
    # 存的是**截止时间戳**而不是布尔值：大脑正常说完会 clear_typing，中途报错
    # 也不会让小球一直转下去（桌面端也会按时间戳自己收掉）。

    def set_typing(self, character: str | None = None,
                   conversation: str | None = None,
                   ttl: float | None = None) -> None:
        char_id, conv = conversation_of(character, conversation)
        try:
            seconds = float(ttl) if ttl is not None else TYPING_TTL
        except (TypeError, ValueError):
            seconds = TYPING_TTL
        until = time.time() + max(0.05, seconds)
        with self._lock:
            typing = self.data.setdefault("typing", {})
            typing.setdefault(char_id, {})[conv] = until
            self._dirty = True

    def clear_typing(self, character: str | None = None,
                     conversation: str | None = None) -> None:
        """清标记：不给 character = 全清；不给 conversation = 该角色所有会话。"""
        with self._lock:
            typing = self.data.setdefault("typing", {})
            changed = False
            if character is None:
                changed = bool(typing)
                typing.clear()
            else:
                char_id = characters.normalize_id(character)
                entry = typing.get(char_id)
                if entry:
                    if conversation is None:
                        typing.pop(char_id, None)
                        changed = True
                    else:
                        _, conv = conversation_of(char_id, conversation)
                        if entry.pop(conv, None) is not None:
                            changed = True
                        if not entry:
                            typing.pop(char_id, None)
            if changed:
                self._dirty = True

    def _prune_typing(self) -> None:
        """丢掉过期的"正在输入"（调用方持锁）。"""
        typing = self.data.get("typing")
        if not typing:
            return
        now = time.time()
        for char_id in list(typing):
            entry = typing.get(char_id) or {}
            for conv in list(entry):
                try:
                    alive = float(entry.get(conv) or 0) > now
                except (TypeError, ValueError):
                    alive = False
                if not alive:
                    entry.pop(conv, None)
            if entry:
                typing[char_id] = entry
            else:
                typing.pop(char_id, None)

    # ---- 读取侧 ----

    def snapshot(self) -> dict:
        """完整快照：各 section + 任务列表 + token 账本 + 时间戳。"""
        with self._lock:
            self._prune_typing()
            data = copy.deepcopy(self.data)
            provider = self.task_provider
        data["tasks"] = []
        if provider is not None:
            try:
                data["tasks"] = provider() or []
            except Exception:
                data["tasks"] = []
        data["tokens"] = token_ledger.snapshot()
        data["ts"] = time.time()
        return data

    # ---- 落盘 ----

    def flush(self, force: bool = False) -> None:
        now = time.monotonic()
        with self._lock:
            if not self._dirty and not force:
                return
            if not force and now - self._last_flush < FLUSH_MIN_INTERVAL:
                return
            self._last_flush = now
            self._dirty = False
            self._prune_typing()
            payload = copy.deepcopy(self.data)
            payload["tasks"] = []
            provider = self.task_provider
            if provider is not None:
                try:
                    payload["tasks"] = provider() or []
                except Exception:
                    payload["tasks"] = []
            payload["tokens"] = token_ledger.snapshot()
            payload["ts"] = time.time()
        try:
            self.dir.mkdir(parents=True, exist_ok=True)
            tmp = self.path.with_suffix(".json.tmp")
            tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=1),
                           encoding="utf-8")
            os.replace(tmp, self.path)
        except OSError:
            pass

    async def serve(self, interval: float = 0.5) -> None:
        """后台循环：定期把脏状态刷到磁盘（由 AgentRuntime 拉起）。"""
        import asyncio
        while True:
            await asyncio.sleep(interval)
            self.flush()

    def mark_desktop_seen(self) -> None:
        """桌面端心跳文件（Desktop 每次请求 /api/state 时刷新）。"""
        try:
            (self.dir / "desktop.json").write_text(
                json.dumps({"ts": time.time()}), encoding="utf-8")
        except OSError:
            pass

    def teacher_drafting(self) -> bool:
        """老师的聊天输入框里还有没发出去的草稿（PlanaDesktop 上报）。

        桌面聊天消息的去抖窗口据此等待：老师还在打下一句时不触发大脑。
        draft.json 由 PlanaDesktop 的 POST /api/draft 写（输入变化即时上报
        + 每次轮询随报）；上报过期（桌面端关了/卡了）视为没有草稿，不能把
        AI 永久卡住。
        """
        try:
            data = json.loads((self.dir / "draft.json").read_text("utf-8"))
        except (OSError, ValueError):
            return False
        if not isinstance(data, dict):
            return False
        try:
            fresh = time.time() - float(data.get("ts") or 0) <= DRAFT_FRESH_SEC
        except (TypeError, ValueError):
            return False
        return fresh and bool(data.get("drafting"))
