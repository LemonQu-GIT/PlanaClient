"""统一日志（复刻自桌宠项目 Azalea/pet/utils.py 的 log 写法）。

用法：
    log("模型已就绪", "INFO")               # 控制台绿色 + 写入 latest.log
    log("模型已就绪", "INFO", save=False)   # 只上控制台，不进文件（周期性/琐碎信息）
    log("模型未就绪", "ERROR", show=False)  # 只写文件，不上控制台

级别与颜色：INFO=绿 / WARNING=黄 / EVENT=橙 / ERROR=红 / CRITICAL=粗红。
每行带调用点的 文件:行号 与函数名。latest.log 固定写在 PlanaServer 根目录
（按本文件位置解析，不随启动工作目录漂移）。
"""
import contextlib
import os
import sys
import threading
from datetime import datetime
from pathlib import Path

from rich.console import Console


def _make_console() -> Console:
    """日志控制台。

    stdout 是管道（一键启动器的日志面板）时，rich 在 Windows 上会误判成
    legacy 控制台（color_system=windows），走 Win32 API 写管道等于没有颜色。
    启动器会给子进程设 PLANA_LOG_COLORS=1，这里显式用 truecolor + 强制终端，
    让 ANSI 原样写进管道，由日志面板解析上色；普通终端里保持自动检测。
    """
    if os.environ.get("PLANA_LOG_COLORS") == "1":
        # legacy_windows=False 必须显式给：rich 在 Windows 上若自判 legacy
        # 且 stdout 是 fd 1，会改走 Win32 控制台 API（管道里等于没颜色）
        return Console(color_system="truecolor", force_terminal=True,
                       legacy_windows=False)
    return Console()


console = _make_console()

LOG_PATH = Path(__file__).resolve().parent.parent / "latest.log"

_FILE_LOCK = threading.Lock()

# 控制台互斥锁：log() 的上屏与 brain_console 的框渲染（光标定位+多行重画）
# 共用，跨线程输出不会互相撕裂。RLock 允许钩子里重入。
console_lock = threading.RLock()

# 控制台前置钩子：log() 上屏前调用（brain_console 曾用它清状态行，现备用）
_PRE_LOG_HOOKS: list = []

# 控制台输出 sink：注册后（tty 模式下 brain_console 的渲染线程注册）log() 的
# 上屏改经它异步落终端，调用线程（含 relay 事件循环）不再同步写终端——Windows
# 终端写慢，曾把转发循环一起拖卡。sink 收 (line, style)，style 是 rich 样式串，
# 渲染线程用同款 rich 渲染（配色/数字高亮与直写一致）。未注册（重定向/管道）
# 时保持 rich 直写。
_CONSOLE_SINK = None


def set_console_sink(fn) -> None:
    """注册/替换控制台 sink：fn(line, style)，由 brain_console 调用。"""
    global _CONSOLE_SINK
    _CONSOLE_SINK = fn


def register_pre_log_hook(fn) -> None:
    """注册一个无参回调，在每次 log() 往控制台输出前调用（重复注册无害）。"""
    if fn not in _PRE_LOG_HOOKS:
        _PRE_LOG_HOOKS.append(fn)


def log(content: str, eventType: str = "UB", show: bool = True, save: bool = True):
    back_frame = sys._getframe().f_back
    if back_frame is not None:
        back_filename = os.path.basename(back_frame.f_code.co_filename)
        back_funcname = back_frame.f_code.co_name
        back_lineno = back_frame.f_lineno
    else:
        back_filename = "Unknown"
        back_funcname = "Unknown"
        back_lineno = "Unknown"
    now = datetime.now()
    time = now.strftime("%Y-%m-%d %H:%M:%S")
    logger = f"[{time}] <{back_filename}:{back_lineno}> <{back_funcname}()> {eventType}: {content.strip()}"
    if eventType.lower() == "info":
        style = "green"
    elif eventType.lower() == "error":
        style = "red"
    elif eventType.lower() == "critical":
        style = "bold red"
    elif eventType.lower() == "event":
        style = "#ffab70"
    elif eventType.lower() == "warning":
        style = "yellow"
    else:
        style = ""
    if show:
        for hook in _PRE_LOG_HOOKS:
            try:
                hook()
            except Exception:
                pass
        if _CONSOLE_SINK is not None:
            # tty 模式：交给渲染线程异步上屏（调用线程零终端写）
            _CONSOLE_SINK(logger, style)
        else:
            with console_lock:
                # markup=False：ASR/工具输出里可能带 [xxx]/[/] 文本，会被 rich 当标记
                # 解析甚至抛 MarkupError；日志内容一律按字面输出
                console.print(logger, style=style, markup=False)
                with contextlib.suppress(Exception):
                    console.file.flush()
    if save:
        try:
            with _FILE_LOCK, open(LOG_PATH, "a", encoding="utf-8") as f:
                f.write(f'{logger}\n')
        except OSError:
            pass
