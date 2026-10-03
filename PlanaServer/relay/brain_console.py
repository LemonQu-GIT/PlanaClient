"""控制台状态机 UI（Chain of Brain）：上方固定框 + 下方滚动日志。

布局（仅在 stdout 是 tty 时启用；重定向时整层静默，log() 不受影响）：

  ┌──────────────────────────────────────────────────────┐
  │ 10/02 6:27:14 PM     Stream 27.0fps … | Sensor …     │ 头部：时间 + relay 备注（set_note）
  ├──────────────────────────────────────────────────────┤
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
"""
import asyncio
import atexit
import contextlib
import os
import shutil
import sys
import time
import unicodedata
from datetime import datetime

from .log_util import console_lock

_SPINNER_CHARS = "|/-\\"

_RESET = "\x1b[0m"
_WHITE = "\x1b[97m"      # 框线/正文
_CYAN = "\x1b[36m"       # 阶段名
_GREEN = "\x1b[32m"      # ✓ 完成
_YELLOW = "\x1b[33m"     # 转圈/事件
_RED = "\x1b[31m"        # → 准备做 / ✗ 异常
_DIM = "\x1b[90m"        # 思维链

_MARK_COLOR = {"✓": _GREEN, "→": _RED, "!": _YELLOW, "✗": _RED}

# 超长段落（流式 THINK/REPLY）重排时只取尾部：_wrap 是逐字符 O(n)，流式期间
# 每次重排都对全量文本跑一遍会随段落增长变成 O(n²)。截尾后行数必然超出内容区
# （2048 字 > 内容区可容纳的字符数），被截掉的头部反正会被裁掉，显示无差别。
_PARA_TAIL_CHARS = 2048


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
    框头右侧常驻备注走 set_note（relay 带宽统计等，无流量自动消失）。
    """

    def __init__(self) -> None:
        self._entries: list[dict] = []   # 当前框内内容（逻辑行）
        self._seq = 0
        self._status_id = None           # status() 原地更新用的条目 id
        self._notes: dict[str, str] = {}  # 框头备注（key 稳定，按插入序拼接）
        self._tick = 0                   # 渲染次数（转圈字符动画用）
        self._inited = False             # 滚动区域/首帧是否已建
        self._cols = 0
        self._rows = 0
        self._content_rows = 15          # 内容区行数（随终端高度自适应）
        self._tty = sys.stdout.isatty()
        if self._tty:
            if sys.platform == "win32":
                os.system("")            # 让老式 conhost 开启 ANSI/VT 转义
            with contextlib.suppress(Exception):
                sys.stdout.reconfigure(errors="replace")
            atexit.register(self._shutdown)

    # ---- 终端布局 ----

    def _ensure_layout(self) -> None:
        """首帧或终端尺寸变化时：清屏、画框区、把滚动区域设为框以下。"""
        size = shutil.get_terminal_size()
        if self._inited and size.columns == self._cols and size.lines == self._rows:
            return
        self._cols, self._rows = size.columns, size.lines
        self._content_rows = max(6, min(16, self._rows - 14))
        self._inited = True
        box_rows = self._content_rows + 4
        sys.stdout.write(
            "\x1b[2J\x1b[H"                          # 清屏、光标回位
            f"\x1b[{box_rows + 1};{self._rows}r"     # 滚动区域 = 框以下
            f"\x1b[{box_rows + 1};1H")               # 光标落到日志区顶部
        sys.stdout.flush()

    def _shutdown(self) -> None:
        """退出时解除滚动区域（否则 shell 里滚动会一直只滚框以下的行）。"""
        with contextlib.suppress(Exception):
            sys.stdout.write("\x1b[r")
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

        # 头部：时间（左）+ relay 备注（右）；放不下时丢最旧的备注
        stamp = datetime.now().strftime("%m/%d %I:%M:%S %p")
        keys = list(self._notes)
        notes = " | ".join(self._notes[k] for k in keys)
        while notes and _cells(f"{stamp}  {notes}") > inner:
            keys.pop(0)
            notes = " | ".join(self._notes[k] for k in keys)
        head = f"{stamp}  {notes}" if notes else stamp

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
        rows = [f"{_WHITE}┌{bar}┐{_RESET}", box_row(f"{_WHITE}{head}{_RESET}"),
                f"{_WHITE}├{bar}┤{_RESET}"]
        rows += [box_row(c) for c in content]
        rows.append(f"{_WHITE}└{bar}┘{_RESET}")
        return rows

    # ---- 框内内容 ----

    def round_start(self, trigger: str) -> None:
        """新一轮开始：清空框内容，只留触发行。"""
        with console_lock:
            self._entries = [
                {"kind": "raw", "mark": "", "text": f"触发: {trigger}"}]
            self._status_id = None
            self._render()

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
            self._render()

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
            self._render()

    def set_note(self, key: str, text: str) -> None:
        """更新/清除一条框头备注（relay 带宽统计等）；text 为空表示清除。"""
        text = " ".join(str(text).split())
        with console_lock:
            if text:
                self._notes[key] = text
            else:
                self._notes.pop(key, None)
            self._render()

    @contextlib.asynccontextmanager
    async def thinking(self, label: str, stream: bool = False):
        """包住一段耗时 await：框内加转圈行（首段为 tag，如 "CONTROL 大脑决策"）。

        stream=True 时 yield 一个 _StreamPrinter（作为 on_delta 回调传给
        run_llm_with_tools）：思维链/正文增量以 → THINK / → REPLY 段落实时
        续进框内，转圈行照常计时。
        """
        tag, _, rest = str(label).partition(" ")
        entry = {"kind": "busy", "tag": tag if rest else "",
                 "label": rest or tag, "t0": time.monotonic()}
        with console_lock:
            self._entries.append(entry)
            self._render()

        async def spin() -> None:
            while True:
                await asyncio.sleep(0.12)
                # 渲染持锁：与工作线程的增量追加、log() 输出互斥（与模块头
                # "共用 console_lock 串行化"的约定一致），锁内只有轻渲染
                with console_lock:
                    self._render()   # 耗时/转圈字符在渲染时重算

        task = asyncio.create_task(spin())
        printer = _StreamPrinter(self) if stream else None
        try:
            yield printer
        finally:
            if printer is not None:
                printer.close()
            task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await task
            with console_lock:
                if entry in self._entries:
                    self._entries.remove(entry)
                self._render()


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
        # 只攒文本，绝不在这里渲染。本回调跑在 LLM 的工作线程里，若每个 delta
        # 全量重画终端（O(段落长度) 逐字符重排 + Windows 控制台慢 flush），
        # 控制台写队列会被灌满：事件循环上 spin()/log() 的控制台写跟着排队
        # 阻塞，而循环线程一阻塞整个转发循环（传感器/回传帧）就冻结——表现
        # 为 AI 每次决策期间串流延迟飙升。增量由 spin() 以 ~8fps 统一重画。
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

    def close(self) -> None:
        self._kind, self._entry = None, None


brain = BrainConsole()
