"""TUI 基础设施：画布、圆角面板、输入（键盘+鼠标）与终端控制。

只用标准库 + ctypes：Windows 控制台开 VT 转义后自绘界面，输入走
ReadConsoleInputW 原生事件（支持鼠标点击/滚轮，不需要任何第三方依赖）。
设计约定：所有字符走 UTF-8（启动时切 65001 代码页），圆角用 ╭ ╮ ╰ ╯，
界面不使用 emoji。
"""
from __future__ import annotations

import ctypes
import ctypes.wintypes as wt
import os
import sys
import threading
import queue
import time

# ---------------------------------------------------------------- 常量 ----

# 外观（ANSI SGR 前缀； None = 终端默认色）
C_BORDER = "\x1b[38;5;240m"      # 面板边框
C_BORDER_HI = "\x1b[38;5;250m"   # 焦点面板边框
C_TITLE = "\x1b[1;38;5;252m"     # 标题
C_TEXT = "\x1b[38;5;252m"        # 正文
C_DIM = "\x1b[38;5;243m"         # 置灰/次要
C_DIMMER = "\x1b[38;5;238m"      # 已安装项
C_ACCENT = "\x1b[38;5;75m"       # 高亮/选中（蓝）
C_OK = "\x1b[38;5;114m"          # 成功（绿）
C_WARN = "\x1b[38;5;179m"        # 警告（黄）
C_ERR = "\x1b[38;5;174m"         # 失败（红）
C_BAR = "\x1b[38;5;75m"          # 进度条
C_BAR_BG = "\x1b[38;5;236m"      # 进度条底
C_RESET = "\x1b[0m"

R_TL, R_TR, R_BL, R_BR = "╭", "╮", "╰", "╯"
H_LINE, V_LINE = "─", "│"

VK = {"UP": 0x26, "DOWN": 0x28, "LEFT": 0x25, "RIGHT": 0x27,
      "PRIOR": 0x21, "NEXT": 0x22, "HOME": 0x24, "END": 0x23,
      "SPACE": 0x20, "RETURN": 0x0D, "ESC": 0x1B, "TAB": 0x09,
      "BACK": 0x08}


def char_width(char: str) -> int:
    """终端显示宽度：CJK/全角 = 2，框线/方块/几何符号等 East-Asian-Ambiguous
    在 Windows Terminal 里按 1 格渲染（不排除的话整行会错位）。"""
    code = ord(char) if char else 0
    if code < 0x1100:
        return 1
    if 0x2500 <= code <= 0x27BF:      # 框线、方块、几何、杂项符号、装饰
        return 1
    if (0x1100 <= code <= 0x115F or 0x2E80 <= code <= 0xA4CF
            or 0xAC00 <= code <= 0xD7A3 or 0xF900 <= code <= 0xFAFF
            or 0xFE30 <= code <= 0xFE6F or 0xFF00 <= code <= 0xFF60
            or 0xFFE0 <= code <= 0xFFE6):
        return 2
    return 1


def text_width(text: str) -> int:
    return sum(char_width(char) for char in text)


def clip(text: str, width: int) -> str:
    """按终端显示宽度截断（CJK 按 2 列计），避免表格错位。"""
    if width <= 0:
        return ""
    used = 0
    for index, char in enumerate(text):
        used += char_width(char)
        if used > width:
            return text[:index]
    return text


# ---------------------------------------------------------------- 画布 ----

class Canvas:
    """字符网格：先在内存里排版，一帧一次性格式化输出（避免闪烁）。"""

    def __init__(self, width: int, height: int):
        self.width = max(width, 20)
        self.height = max(height, 6)
        self.cells: list[list[str]] = [
            [" "] * self.width for _ in range(self.height)]
        self.styles: list[list[str]] = [
            [""] * self.width for _ in range(self.height)]

    def put(self, x: int, y: int, text: str, style: str = "") -> None:
        """写字符串：按显示宽度推进（CJK 占两格，右半格记为空占位）。"""
        if y < 0 or y >= self.height:
            return
        column = x
        for char in text:
            if char == "\n":
                break
            width = char_width(char)
            if column + width > self.width:
                break
            self.cells[y][column] = char
            self.styles[y][column] = style
            if width == 2 and column + 1 < self.width:
                # 终端的宽字符会吃掉右半格；这里记成空串避免再输出一个字
                self.cells[y][column + 1] = ""
                self.styles[y][column + 1] = style
            column += width

    def fill(self, x: int, y: int, w: int, h: int, char: str = " ",
             style: str = "") -> None:
        for row in range(y, min(y + h, self.height)):
            for column in range(x, min(x + w, self.width)):
                self.cells[row][column] = char
                self.styles[row][column] = style

    def box(self, x: int, y: int, w: int, h: int, title: str = "",
            style: str = C_BORDER, title_style: str = C_TITLE) -> None:
        """圆角边框（可带嵌在顶边里的标题）。w/h 含边框本身。"""
        if w < 2 or h < 2:
            return
        right, bottom = x + w - 1, y + h - 1
        self.put(x, y, R_TL, style)
        self.put(right, y, R_TR, style)
        self.put(x, bottom, R_BL, style)
        self.put(right, bottom, R_BR, style)
        for column in range(x + 1, right):
            self.cells[y][column] = H_LINE
            self.styles[y][column] = style
            self.cells[bottom][column] = H_LINE
            self.styles[bottom][column] = style
        for row in range(y + 1, bottom):
            self.cells[row][x] = V_LINE
            self.styles[row][x] = style
            self.cells[row][right] = V_LINE
            self.styles[row][right] = style
        if title:
            title = clip(title, max(0, w - 4))
            self.put(x + 2, y, title, title_style)
            for column in range(x + 2 + max(1, text_width(title)), right):
                self.cells[y][column] = H_LINE
                self.styles[y][column] = style

    def render(self) -> str:
        """整帧编码：逐行拼样式切换，单次 write 减少闪烁。"""
        out = []
        for row in range(self.height):
            line_style = None
            line = []
            for column in range(self.width):
                style = self.styles[row][column]
                if style != line_style:
                    line.append(style or C_RESET)
                    line_style = style
                line.append(self.cells[row][column])
            out.append("".join(line))
            if line_style not in (None, ""):
                out.append(C_RESET)
            if row + 1 < self.height:
                out.append("\x1b[%d;1H" % (row + 2))
        return "".join(out)


# ---------------------------------------------------------------- 输入 ----

class Event:
    __slots__ = ("kind", "key", "x", "y", "button", "wheel")

    def __init__(self, kind: str, key: str = "", x: int = 0, y: int = 0,
                 button: int = 0, wheel: int = 0):
        self.kind = kind          # key / click / wheel / move / resize
        self.key = key            # "UP" / "a" / "ENTER" ...
        self.x = x
        self.y = y
        self.button = button      # 1 = 左键
        self.wheel = wheel        # +1 向上 / -1 向下


KEY_NAMES = {
    0x21: "PGUP", 0x22: "PGDN", 0x23: "END", 0x24: "HOME",
    0x25: "LEFT", 0x26: "UP", 0x27: "RIGHT", 0x28: "DOWN",
    0x09: "TAB", 0x0D: "ENTER", 0x1B: "ESC", 0x20: "SPACE",
    0x08: "BACK", 0x2E: "DELETE",
}


# ---------------------------------------------------------------- 结构体 ----
# wincon.h 对应定义；放模块级（嵌套 class 体不构成闭包，互相引用不到）。

class COORD(ctypes.Structure):
    _fields_ = [("X", ctypes.c_short), ("Y", ctypes.c_short)]


class KEY_EVENT_RECORD(ctypes.Structure):
    _fields_ = [("bKeyDown", wt.BOOL), ("wRepeatCount", wt.WORD),
                ("wVirtualKeyCode", wt.WORD), ("wVirtualScanCode", wt.WORD),
                ("UnicodeChar", wt.WCHAR)]


class MOUSE_EVENT_RECORD(ctypes.Structure):
    _fields_ = [("dwMousePosition", COORD), ("dwButtonState", wt.DWORD),
                ("dwControlKeyState", wt.DWORD), ("dwEventFlags", wt.DWORD)]


class WINDOW_BUFFER_SIZE_RECORD(ctypes.Structure):
    _fields_ = [("dwSize", COORD)]


class _INPUT_EVENT(ctypes.Union):
    _fields_ = [("KeyEvent", KEY_EVENT_RECORD),
                ("MouseEvent", MOUSE_EVENT_RECORD),
                ("WindowSizeEvent", WINDOW_BUFFER_SIZE_RECORD)]


class INPUT_RECORD(ctypes.Structure):
    _fields_ = [("EventType", wt.WORD), ("Event", _INPUT_EVENT)]


class CONSOLE_SCREEN_BUFFER_INFO(ctypes.Structure):
    _fields_ = [("dwSize", COORD), ("dwCursorPosition", COORD),
                ("wAttributes", wt.WORD), ("srWindow", wt.SMALL_RECT),
                ("dwMaximumWindowSize", COORD)]


class ConsoleInput:
    """后台线程读控制台原始输入事件（键盘 + 鼠标 + 窗口尺寸变化）。

    只解析我们关心的三种记录；QuickEdit 必须关掉（否则点击会冻结输出）。
    """

    ENABLE_EXTENDED_FLAGS = 0x0080
    ENABLE_MOUSE_INPUT = 0x0010
    ENABLE_WINDOW_INPUT = 0x0008
    KEY_EVENT = 0x0001
    MOUSE_EVENT = 0x0002
    WINDOW_BUFFER_SIZE_EVENT = 0x0004
    MOUSE_WHEELED = 0x0004
    DOUBLE_CLICK = 0x0002
    FROM_LEFT_1ST = 0x0001

    def __init__(self):
        self.queue: queue.Queue = queue.Queue()
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self._handle = None
        self._old_mode = None

    def start(self) -> bool:
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        handle = kernel32.GetStdHandle(ctypes.c_uint(-10))   # STD_INPUT_HANDLE
        mode = wt.DWORD()
        if not kernel32.GetConsoleMode(handle, ctypes.byref(mode)):
            return False
        self._handle = handle
        self._kernel32 = kernel32
        self._old_mode = mode.value
        # 关 QuickEdit（否则鼠标选择会冻结输出）、开鼠标/窗口事件
        new_mode = (self.ENABLE_EXTENDED_FLAGS | self.ENABLE_MOUSE_INPUT |
                    self.ENABLE_WINDOW_INPUT)
        kernel32.SetConsoleMode(handle, wt.DWORD(new_mode))
        self._thread = threading.Thread(target=self._loop, daemon=True,
                                        name="console-input")
        self._thread.start()
        return True

    def stop(self) -> None:
        self._stop.set()
        if self._handle is not None and self._old_mode is not None:
            self._kernel32.SetConsoleMode(self._handle, wt.DWORD(self._old_mode))

    def _loop(self) -> None:
        record = INPUT_RECORD()
        count = wt.DWORD()
        handle = self._handle
        read = self._kernel32.ReadConsoleInputW
        while not self._stop.is_set():
            # ReadConsoleInputW 阻塞读一个事件；stop 靠进程退出兜底
            if not read(handle, ctypes.byref(record), 1, ctypes.byref(count)):
                time.sleep(0.05)
                continue
            if count.value < 1:
                continue
            event = self._translate(record)
            if event is not None:
                self.queue.put(event)

    def _translate(self, record) -> Event | None:
        kind = record.EventType
        if kind == self.KEY_EVENT:
            key = record.Event.KeyEvent
            if not key.bKeyDown or key.wRepeatCount < 1:
                return None
            code = key.wVirtualKeyCode
            char = key.UnicodeChar
            if code in KEY_NAMES:
                return Event("key", key=KEY_NAMES[code])
            if 0x41 <= code <= 0x5A and char in ("\x00", ""):
                return Event("key", key=chr(code).lower())
            if char and char >= " ":
                return Event("key", key=str(char))
            if code in (VK["SPACE"],):
                return Event("key", key="SPACE")
            return None
        if kind == self.MOUSE_EVENT:
            mouse = record.Event.MouseEvent
            x, y = mouse.dwMousePosition.X, mouse.dwMousePosition.Y
            if mouse.dwEventFlags & self.MOUSE_WHEELED:
                delta = ctypes.c_short((mouse.dwButtonState >> 16) & 0xFFFF)
                return Event("wheel", x=x, y=y,
                             wheel=1 if delta.value > 0 else -1)
            if mouse.dwButtonState & self.FROM_LEFT_1ST:
                if not mouse.dwEventFlags or \
                        mouse.dwEventFlags & self.DOUBLE_CLICK:
                    return Event("click", x=x, y=y, button=1)
                return None
            if not mouse.dwEventFlags and not mouse.dwButtonState:
                return Event("move", x=x, y=y)
            return None
        if kind == self.WINDOW_BUFFER_SIZE_EVENT:
            return Event("resize")
        return None


class Terminal:
    """控制台全屏模式管理：VT 输出、备用缓冲区、代码页与光标。"""

    def __init__(self):
        self.kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        self._out = None
        self._old_mode = None
        self._old_cp = None
        self.enabled = False

    def enter(self) -> bool:
        kernel32 = self.kernel32
        out = kernel32.GetStdHandle(ctypes.c_uint(-11))   # STD_OUTPUT_HANDLE
        self._out = out
        mode = wt.DWORD()
        if not kernel32.GetConsoleMode(out, ctypes.byref(mode)):
            print("错误：标准输出不是控制台，请在终端里运行（不要重定向）。")
            return False
        self._old_mode = mode.value
        if not kernel32.SetConsoleMode(out, wt.DWORD(mode.value | 0x0004)):
            print("错误：控制台不支持 VT 转义（需要 Windows 10 以上）。")
            return False
        self._old_cp = kernel32.GetConsoleOutputCP()
        kernel32.SetConsoleOutputCP(65001)
        try:
            sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, OSError):
            pass
        # 进备用屏幕、藏光标、清屏
        sys.stdout.write("\x1b[?1049h\x1b[?25l\x1b[2J")
        sys.stdout.flush()
        self.enabled = True
        return True

    def leave(self) -> None:
        if not self.enabled:
            return
        sys.stdout.write("\x1b[?25h\x1b[?1049l")
        sys.stdout.flush()
        if self._old_mode is not None:
            self.kernel32.SetConsoleMode(self._out, wt.DWORD(self._old_mode))
        if self._old_cp is not None:
            self.kernel32.SetConsoleOutputCP(self._old_cp)
        self.enabled = False

    def size(self) -> tuple[int, int]:
        info = CONSOLE_SCREEN_BUFFER_INFO()
        if self.kernel32.GetConsoleScreenBufferInfo(
                self._out, ctypes.byref(info)):
            return info.dwSize.X, info.dwSize.Y
        cols = os.environ.get("COLUMNS")
        rows = os.environ.get("LINES")
        try:
            return int(cols or 120), int(rows or 30)
        except ValueError:
            return 120, 30

    def write(self, text: str) -> None:
        sys.stdout.write(text)
        sys.stdout.flush()
