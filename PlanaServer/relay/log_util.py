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

console = Console()

LOG_PATH = Path(__file__).resolve().parent.parent / "latest.log"

_FILE_LOCK = threading.Lock()

# 控制台互斥锁：log() 的上屏与 brain_console 的框渲染（光标定位+多行重画）
# 共用，跨线程输出不会互相撕裂。RLock 允许钩子里重入。
console_lock = threading.RLock()

# 控制台前置钩子：log() 上屏前调用（brain_console 曾用它清状态行，现备用）
_PRE_LOG_HOOKS: list = []


def register_pre_log_hook(fn) -> None:
    """注册一个无参回调，在每次 log() 往控制台输出前调用（重复注册无害）。"""
    if fn not in _PRE_LOG_HOOKS:
        _PRE_LOG_HOOKS.append(fn)


def log(content: str, eventType: str, show: bool = True, save: bool = True):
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
        with console_lock:
            for hook in _PRE_LOG_HOOKS:
                try:
                    hook()
                except Exception:
                    pass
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
