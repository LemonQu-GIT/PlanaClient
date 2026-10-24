"""控制台状态机 UI（Chain of Brain）：上方固定框 + 下方滚动日志。

布局（仅在 stdout 是 tty 时启用；重定向时整层静默，log() 不受影响）：

  ┌──────────────────────────────────────────────────────┐
  │ 10/02 6:27:14 PM  Stream 27fps | Sensor …   Token 1.2M│ 头部1：时间+备注（左），
  │ 内心 平静 · 关系[初识 0.35]                           │   累计token（右）；头部2：
  ├──────────────────────────────────────────────────────┤ 内心状态（set_mood）
  │ 触发: 用户消息                                        │
  │ ✓ VISION    拿到画面（JPEG 87KB，0.2s 前）             │ 内容区：行数随终端高度固定，
  │ | CONTROL   大脑决策 ... 8.1s                        │ 放不下丢最旧；REASON/REPLY
  │ → REPLY                                             │ 等 long text 单独成段自动换行
  │     ……嗯。那就好。                                    │
  └──────────────────────────────────────────────────────┘
  （下方为滚动日志区：DECSTBM 滚动区域锁定为框以下，log()/rich 在这里正常滚动，
    框外的行永不滚走）

框渲染：每次变化全量重画各行（绝对定位+清整行），光标用 ESC7/ESC8 保存恢复，
log() 打印始终落在滚动区内；终端尺寸变化时整框重建。所有输出（log() 与本类）
共用 log_util.console_lock 串行化，跨线程不撕裂。退出时解除滚动区域把终端
还原给用户（atexit）。

渲染线程化：Windows 终端写很慢（一次全量重画 5~30ms），而 relay 的事件循环
同时负责传感器/回传帧转发，任何在循环线程里的终端写都会变成转发停顿——AI
决策期间（转圈+流式回显 8fps 重画）曾表现为串流周期性卡顿。因此所有渲染都
在专用渲染线程执行：本类的事件循环侧 API（round_start/stage/status/set_note/
thinking）只改 _entries 后 _kick() 置脏，log() 的上屏也经 sink 入队由渲染线程
统一落盘。渲染线程阻塞自己，永远不阻塞转发循环。
"""
import atexit
import contextlib
import os
import queue
import shutil
import sys
import threading
import time
import unicodedata
from datetime import datetime
from io import StringIO

from rich.console import Console

from .log_util import console_lock, set_console_sink
from .llm_stats import format_total as _token_total

_SPINNER_CHARS = "|/-\\"

_RESET = "\x1b[0m"
_WHITE = "\x1b[97m"      # 框线/正文
_CYAN = "\x1b[36m"       # 阶段名
_GREEN = "\x1b[32m"      # ✓ 完成
_YELLOW = "\x1b[33m"     # 转圈/事件
_RED = "\x1b[31m"        # → 准备做 / ✗ 异常
_DIM = "\x1b[90m"        # 思维链

_MARK_COLOR = {"✓": _GREEN, "→": _RED, "!": _YELLOW, "✗": _RED}

# 渲染线程把日志行渲染成 ANSI 的 rich 控制台：file 指向内存 buffer 并
# force_terminal，rich 才不会因探测到非 tty 而降级成纯文本；配色/数字高亮
# 与 log_util 直写终端时完全同款（sink 收到的就是同一 style 串）
_ANSI_CONSOLE = Console(file=StringIO(), force_terminal=True)

# 超长段落（流式 THINK/REPLY）重排时只取尾部：_wrap 是逐字符 O(n)，流式期间
# 每次重排都对全量文本跑一遍会随段落增长变成 O(n²)。截尾后行数必然超出内容区
# （2048 字 > 内容区可容纳的字符数），被截掉的头部反正会被裁掉，显示无差别。
_PARA_TAIL_CHARS = 2048

# 状态镜像钩子：AgentRuntime 注册后，round_start/stage/status/set_mood 会把
# 当前进度同步进 state.brain(s)（PlanaDesktop 的"状态总览"）。回调必须轻量。
# 多角色共用一个终端框：调用方在写框前先 set_current_character()，
# 镜像里带上角色 id，桌面端才能把两个大脑的状态分开。
_STATE_HOOK = None
_CURRENT_CHARACTER = ""


def set_state_hook(fn) -> None:
    """注册状态镜像回调 fn(payload: dict)；传 None 取消。"""
    global _STATE_HOOK
    _STATE_HOOK = fn


def set_current_character(character_id) -> None:
    """标记接下来的框内容属于哪个角色（''/None = 主角色）。"""
    global _CURRENT_CHARACTER
    _CURRENT_CHARACTER = str(character_id or "")


def _fire_state(payload: dict) -> None:
    hook = _STATE_HOOK
    if hook is None:
        return
    payload.setdefault("character", _CURRENT_CHARACTER)
    try:
        hook(payload)
    except Exception:
        pass


def short(text, limit: int = 64) -> str:
    """单行摘要：折叠空白并截断（阶段行用）。"""
    line = " ".join(str(text).split())
    return line if len(line) <= limit else line[:limit] + "…"


def _cells(text: str) -> int:
    """终端显示宽度（CJK/emoji 按 2 格；ANSI 转义记 0），供框内对齐。"""
    width = 0
    in_ansi = False
    for ch in text:
        if in_ansi:
            if ch == "m":
                in_ansi = False
            continue
        if ch == "\x1b":
            in_ansi = True
            continue
        width += 2 if ord(ch) > 0xFFFF or unicodedata.east_asian_width(ch) in "WF" else 1
    return width


def _trunc(text: str, width: int) -> str:
    """按显示宽度硬截断（不带省略号，框内一行放不下就截）。"""
    if width <= 0:
        return ""
    out, w = [], 0
    for ch in text:
        cw = 2 if ord(ch) > 0xFFFF or unicodedata.east_asian_width(
            ch) in "WF" else 1
        if w + cw > width:
            break
        out.append(ch)
        w += cw
    return "".join(out)


def _wrap(text: str, width: int) -> list[str]:
    """按显示宽度逐字换行（中文友好；英文单词可能断在词中，状态框可接受）。"""
    if width <= 0:
        return [text]
    lines, cur, w = [], "", 0
    for ch in text:
        cw = 2 if ord(ch) > 0xFFFF or unicodedata.east_asian_width(
            ch) in "WF" else 1
        if w + cw > width and cur:
            lines.append(cur)
            cur, w = "", 0
        cur += ch
        w += cw
    if cur or not lines:
        lines.append(cur)
    return lines


class BrainConsole:
    """Brain 主循环的控制台状态层：顶部固定框（当前轮次）+ 底部滚动日志区。

    框内三类内容（round_start 清空重开）：
      stage()   静态阶段行（✓/→/!/✗ + 阶段名），para=True 时长文本单独成段换行
      thinking() 转圈行（|/-\\ + 已耗时秒数），stream=True 时 yield 流式打印机，
                 LLM 思维链/正文增量以 → THINK / → REPLY 段落实时续进框内
      status()  待机/休眠等长期状态（💤 进度），原地更新不叠加
    框头两行：第 1 行左侧时间 + relay 备注走 set_note（带宽统计等，无流量自动
    消失），右侧常驻累计 token（llm_stats 记账）；第 2 行内心状态走 set_mood。
    """

    def __init__(self) -> None:
        self._entries: list[dict] = []   # 当前框内内容（逻辑行）
        self._seq = 0
        self._round = 0                  # 轮次序号（状态快照镜像用）
        self._status_id = None           # status() 原地更新用的条目 id
        self._notes: dict[str, str] = {}  # 框头备注（key 稳定，按插入序拼接）
        self._mood = ""                  # 框头第 2 行：内心状态（set_mood）
        self._tick = 0                   # 渲染次数（转圈字符动画用）
        self._inited = False             # 滚动区域/首帧是否已建
        self._cols = 0
        self._rows = 0
        self._content_rows = 15          # 内容区行数（随终端高度自适应）
        self._tty = sys.stdout.isatty()
        self._dirty = False              # 事件循环侧置脏，渲染线程消费
        self._wake = threading.Event()   # 置脏/停止时唤醒渲染线程
        self._stopping = False
        self._log_queue: queue.SimpleQueue = queue.SimpleQueue()  # log() 上屏队列
        self._render_thread: threading.Thread | None = None
        if self._tty:
            if sys.platform == "win32":
                os.system("")            # 让老式 conhost 开启 ANSI/VT 转义
            with contextlib.suppress(Exception):
                sys.stdout.reconfigure(errors="replace")
            atexit.register(self._shutdown)
            self._render_thread = threading.Thread(
                target=self._render_loop, daemon=True, name="brain-console")
            self._render_thread.start()
            # log() 的控制台上屏交给渲染线程（见模块头），文件落盘仍在调用线程
            set_console_sink(self._enqueue_log)

    # ---- 渲染线程（唯一允许写终端的地方）----

    def _kick(self) -> None:
        """内容有变：置脏并唤醒渲染线程。事件循环/工作线程侧只做这两步。"""
        self._dirty = True
        self._wake.set()

    def _enqueue_log(self, line: str, style: str) -> None:
        """log_util 的控制台 sink：入队后唤醒渲染线程，本线程绝不写终端。"""
        self._log_queue.put((line, style))
        self._kick()

    def _flush_log_queue(self) -> None:
        """把攒下的日志行经 rich 渲染成 ANSI 写进滚动区（须持 console_lock，
        且先于框渲染）。宽度跟终端走，长行 rich 软换行，与旧直写一致。"""
        while True:
            try:
                line, style = self._log_queue.get_nowait()
            except queue.Empty:
                break
            buf = _ANSI_CONSOLE.file
            buf.seek(0)
            buf.truncate()
            _ANSI_CONSOLE.width = self._cols or shutil.get_terminal_size().columns
            _ANSI_CONSOLE.print(line, style=style, markup=False)
            sys.stdout.write(buf.getvalue())
        sys.stdout.flush()

    def _render_loop(self) -> None:
        """渲染线程体：置脏/有转圈行/有日志时重画，其余时候挂起零开销。

        转圈行（busy）在框内时要按 ~8fps 持续重画（动画+计时），即使没有新
        内容；本线程阻塞自己只影响控制台显示，不影响 relay 转发循环。
        """
        while not self._stopping:
            self._wake.wait(0.12)
            self._wake.clear()
            if self._stopping:
                break
            with console_lock:
                has_busy = any(e["kind"] == "busy" for e in self._entries)
                if not self._dirty and not has_busy and self._log_queue.empty():
                    continue
                self._dirty = False
                self._flush_log_queue()
                self._render()

    def _shutdown(self) -> None:
        """退出时停渲染线程、把残留日志落盘、解除滚动区域（否则 shell 里
        滚动会一直只滚框以下的行）。"""
        self._stopping = True
        self._wake.set()
        with contextlib.suppress(Exception):
            if self._render_thread is not None:
                self._render_thread.join(timeout=0.5)
            if self._tty:
                with console_lock:
                    self._flush_log_queue()
                sys.stdout.write("\x1b[r")
                sys.stdout.flush()

    # ---- 终端布局 ----

    def _ensure_layout(self) -> None:
        """首帧或终端尺寸变化时：清屏、画框区、把滚动区域设为框以下。"""
        size = shutil.get_terminal_size()
        if self._inited and size.columns == self._cols and size.lines == self._rows:
            return
        self._cols, self._rows = size.columns, size.lines
        self._content_rows = max(6, min(16, self._rows - 15))
        self._inited = True
        box_rows = self._content_rows + 5   # 上下边框 + 头部两行 + 分隔线
        sys.stdout.write(
            "\x1b[2J\x1b[H"                          # 清屏、光标回位
            f"\x1b[{box_rows + 1};{self._rows}r"     # 滚动区域 = 框以下
            f"\x1b[{box_rows + 1};1H")               # 光标落到日志区顶部
        sys.stdout.flush()

    # ---- 渲染 ----

    def _render(self) -> None:
        """全量重画框（非 tty 静默）。ESC7 先保存日志区光标，画完 ESC8 还原，
        保证 log() 的输出位置不被框渲染挪走。"""
        if not self._tty:
            return
        self._ensure_layout()
        buf = ["\x1b7"]
        for i, row in enumerate(self._frame_rows()):
            buf.append(f"\x1b[{i + 1};1H\x1b[2K{row}")
        buf.append("\x1b8")
        sys.stdout.write("".join(buf))
        sys.stdout.flush()

    def _frame_rows(self) -> list[str]:
        """组装整框（含边框/头部/内容）的各物理行。"""
        cols = self._cols
        inner = max(10, cols - 4)                    # 框内文本宽度

        # 头部第 1 行：时间 + relay 备注（左）+ 累计 token（右，常驻）；
        # 放不下时先丢最旧的备注，再截左边（token 总量保证可见）
        stamp = datetime.now().strftime("%m/%d %I:%M:%S %p")
        tok = f"{_CYAN}Token {_WHITE}{_token_total()}{_RESET}"
        keys = list(self._notes)
        notes = " | ".join(self._notes[k] for k in keys)
        head = f"{stamp}  {notes}" if notes else stamp
        while notes and _cells(head) + 2 + _cells(tok) > inner:
            keys.pop(0)
            notes = " | ".join(self._notes[k] for k in keys)
            head = f"{stamp}  {notes}" if notes else stamp
        if _cells(head) + 2 + _cells(tok) > inner:
            head = _trunc(head, inner - 2 - _cells(tok))
        gap = " " * max(0, inner - _cells(head) - _cells(tok))

        # 头部第 2 行：内心世界状态（set_mood，常驻；前缀"内心 "占 5 格）
        mood = f"{_CYAN}内心 {_WHITE}{_trunc(self._mood, inner - 5)}{_RESET}" \
            if self._mood else ""

        # 内容逻辑行
        content: list[str] = []
        for e in self._entries:
            kind = e["kind"]
            if kind == "busy":
                elapsed = time.monotonic() - e["t0"]
                mark = _SPINNER_CHARS[self._tick % 4]
                text = _trunc(f"{e['label']} ... {elapsed:.1f}s", inner - 12)
                if e["tag"]:
                    content.append(f"{_YELLOW}{mark} {_CYAN}{e['tag']:<10}"
                                   f"{_WHITE}{text}{_RESET}")
                else:
                    content.append(f"{_YELLOW}{mark} {_WHITE}{text}{_RESET}")
            elif kind == "line":
                mark, tag, text = e["mark"], e["tag"], e["text"]
                color = _MARK_COLOR.get(mark, _WHITE)
                content.append(f"{color}{mark} {_CYAN}{tag:<10}"
                               f"{_WHITE}{_trunc(text, inner - 12)}{_RESET}")
            elif kind == "para":
                color = _MARK_COLOR.get(e["mark"], _WHITE)
                content.append(f"{color}{e['mark']} {_CYAN}{e['tag']}{_RESET}")
                text = e["text"]
                if len(text) > _PARA_TAIL_CHARS:
                    text = text[-_PARA_TAIL_CHARS:]
                for chunk in _wrap(text, inner - 4):
                    content.append(
                        f"{e.get('style', _WHITE)}    {chunk}{_RESET}")
            elif kind == "raw":
                mark = e.get("mark", "")
                if mark:
                    content.append(
                        f"{_YELLOW}{mark} {_WHITE}{e['text']}{_RESET}")
                else:
                    content.append(f"{_WHITE}{e['text']}{_RESET}")
        if len(content) > self._content_rows:        # 放不下丢最旧
            content = content[-self._content_rows:]
        while len(content) < self._content_rows:
            content.append("")
        self._tick += 1

        def box_row(styled: str) -> str:
            pad = " " * max(0, inner - _cells(styled))
            return f"{_WHITE}│ {_RESET}{styled}{pad}{_WHITE} │{_RESET}"

        bar = "─" * (cols - 2)
        rows = [f"{_WHITE}┌{bar}┐{_RESET}",
                box_row(f"{_WHITE}{head}{_RESET}{gap}{tok}"),
                box_row(mood),
                f"{_WHITE}├{bar}┤{_RESET}"]
        rows += [box_row(c) for c in content]
        rows.append(f"{_WHITE}└{bar}┘{_RESET}")
        return rows

    # ---- 框内内容 ----

    def round_start(self, trigger: str) -> None:
        """新一轮开始：清空框内容，只留触发行。"""
        with console_lock:
            self._round += 1
            round_no = self._round
            self._entries = [
                {"kind": "raw", "mark": "", "text": f"触发: {trigger}"}]
            self._status_id = None
            self._kick()
        _fire_state({"round": round_no, "trigger": str(trigger),
                     "stage": "开始", "mark": "→", "status": "running"})

    def stage(self, mark: str, tag: str, text: str, para: bool = False) -> None:
        """追加一条阶段记录：✓ 完成 / → 准备做 / ! 事件 / ✗ 异常。

        para=True 时 text 单独成段（标记行 + 缩进换行正文），适合 REASON
        这类长文本；否则为单行（超宽自动截断）。
        """
        with console_lock:
            if para:
                self._entries.append({"kind": "para", "mark": mark, "tag": tag,
                                      "text": str(text), "style": _WHITE})
            else:
                self._entries.append({"kind": "line", "mark": mark, "tag": tag,
                                      "text": str(text)})
            self._kick()
            round_no = self._round
        _fire_state({"round": round_no, "stage": str(tag), "mark": str(mark),
                     "detail": str(text)[:240], "status": "running"})

    def status(self, mark: str, text: str) -> None:
        """待机/休眠等长期状态行：原地更新不叠加（round_start 后重新开行）。"""
        with console_lock:
            entry = next((e for e in self._entries
                          if e.get("id") == self._status_id), None)
            if entry is None:
                self._seq += 1
                self._status_id = self._seq
                entry = {"kind": "raw", "mark": mark, "text": str(text),
                         "id": self._status_id}
                self._entries.append(entry)
            else:
                entry["mark"], entry["text"] = mark, str(text)
            self._kick()
            round_no = self._round
        _fire_state({"round": round_no,
                     "status": "sleep" if mark == "💤" else "idle",
                     "status_text": str(text)[:160]})

    def set_mood(self, text: str) -> None:
        """更新框头第 2 行的内心状态（ai_main 的 world.console_note()）；空串清空。"""
        text = " ".join(str(text).split())
        with console_lock:
            self._mood = text
            self._kick()
        _fire_state({"mood": text})

    def set_note(self, key: str, text: str) -> None:
        """更新/清除一条框头备注（relay 带宽统计等）；text 为空表示清除。"""
        text = " ".join(str(text).split())
        with console_lock:
            if text:
                self._notes[key] = text
            else:
                self._notes.pop(key, None)
            self._kick()

    @contextlib.asynccontextmanager
    async def thinking(self, label: str, stream: bool = False):
        """包住一段耗时 await：框内加转圈行（首段为 tag，如 "CONTROL 大脑决策"）。

        stream=True 时 yield 一个 _StreamPrinter（作为 on_delta 回调传给
        run_llm_with_tools）：思维链/正文增量以 → THINK / → REPLY 段落实时
        续进框内，转圈行照常计时。转圈动画与流式回显的重画全部由渲染线程
        按 ~8fps 驱动（历史上 spin() 跑在事件循环里，决策期间周期性阻塞转发）。
        """
        tag, _, rest = str(label).partition(" ")
        entry = {"kind": "busy", "tag": tag if rest else "",
                 "label": rest or tag, "t0": time.monotonic()}
        with console_lock:
            self._entries.append(entry)
            self._kick()
        try:
            yield _StreamPrinter(self) if stream else None
        finally:
            with console_lock:
                if entry in self._entries:
                    self._entries.remove(entry)
                self._kick()


class _StreamPrinter:
    """LLM 流式增量写进框内段落：思维链灰（→ THINK）、正文亮白（→ REPLY）。

    作为 on_delta 回调在 run_llm_with_tools 的工作线程里被调：
      kind="reasoning"/"content" -> 同段续流；换段开新条目
      kind="iter"                -> 工具循环开启新一轮请求，收段（下个增量另起）
    """

    def __init__(self, brain: BrainConsole) -> None:
        self._brain = brain
        self._kind: str | None = None
        self._entry: dict | None = None

    def __call__(self, kind: str, text: str) -> None:
        if kind == "iter":
            self._kind, self._entry = None, None
            return
        if not text:
            return
        # 只攒文本+置脏，绝不在这里渲染。本回调跑在 LLM 的工作线程里，若每个
        # delta 全量重画终端（O(段落长度) 逐字符重排 + Windows 控制台慢 flush），
        # 控制台写会拖住整个进程；渲染由渲染线程以 ~8fps 统一执行。
        with console_lock:
            if not self._brain._tty:
                return
            if kind != self._kind or self._entry is None:
                self._kind = kind
                # 建段的那条增量本身就是段首文本，直接带上（否则每段开头丢一字）
                self._entry = {"kind": "para", "mark": "→",
                               "tag": "THINK" if kind == "reasoning" else "REPLY",
                               "text": str(text),
                               "style": _DIM if kind == "reasoning" else _WHITE}
                self._brain._entries.append(self._entry)
            else:
                self._entry["text"] += text
            self._brain._kick()

    def close(self) -> None:
        self._kind, self._entry = None, None

    def close(self) -> None:
        self._kind, self._entry = None, None


brain = BrainConsole()
