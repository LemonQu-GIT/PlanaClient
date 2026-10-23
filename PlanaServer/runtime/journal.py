"""结构化活动日志（state/journal.jsonl）：桌面端"活动记录 / 任务流水"的数据源。

和 relay/log_util.py 的分工：
  - log()：给人看的运行日志（latest.log，带文件:行号），排查用；
  - Journal：给界面看的**结构化事实**（谁、做了什么、成功没有），一条一行
    JSON，桌面端按增量拉取。这里只允许写真实发生的事——工具调用、任务状态、
    邮件收发、审批结果；不允许写"模型声称成功"的文案。

内存里保留最近 _BUFFER_MAX 条，tail() 直接读内存；进程重启后从文件尾部恢复。
"""
import json
import threading
import time
import uuid
from datetime import datetime
from pathlib import Path

STATE_DIR = Path(__file__).resolve().parent.parent / "state"
JOURNAL_PATH = STATE_DIR / "journal.jsonl"

_BUFFER_MAX = 400

_lock = threading.Lock()
_buffer: list[dict] = []
_loaded = False
_path = JOURNAL_PATH


def _init_locked() -> None:
    """首次访问读文件尾部若干行，让界面重启后还能看到历史。"""
    global _loaded, _buffer
    if _loaded:
        return
    _buffer = []
    try:
        lines = _path.read_text("utf-8").splitlines()
    except OSError:
        lines = []
    for line in lines[-_BUFFER_MAX:]:
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if isinstance(entry, dict):
            _buffer.append(entry)
    _loaded = True


def set_path(path) -> None:
    """改日志文件路径（测试用）。"""
    global _path, _loaded
    with _lock:
        _path = Path(path)
        _loaded = False


class Journal:
    """一个写入器（进程内共用一个；内部所有状态都是模块级+锁）。"""

    @property
    def path(self) -> Path:
        """当前日志文件路径（CLI/调试展示用）。"""
        return _path

    def record(self, kind: str, title: str, detail: str = "", *,
               status: str = "ok", source: str = "", task_id: str = "",
               **extra) -> dict:
        """写一条事实。kind 例：task/tool/mail/approval/chat/presence/error。"""
        now = time.time()
        entry = {
            "id": f"{int(now * 1000)}-{uuid.uuid4().hex[:6]}",
            "ts": now,
            "time": datetime.fromtimestamp(now).strftime("%H:%M:%S"),
            "kind": str(kind),
            "title": str(title),
            "detail": str(detail),
            "status": str(status),
            "source": str(source),
            "task_id": str(task_id),
        }
        for key, value in extra.items():
            if value is not None:
                entry[key] = value
        with _lock:
            _init_locked()
            _buffer.append(entry)
            if len(_buffer) > _BUFFER_MAX:
                del _buffer[:len(_buffer) - _BUFFER_MAX]
            try:
                _path.parent.mkdir(parents=True, exist_ok=True)
                with open(_path, "a", encoding="utf-8") as handle:
                    handle.write(json.dumps(entry, ensure_ascii=False) + "\n")
            except OSError:
                pass
        return entry

    def tail(self, limit: int = 100, after_id: str = "") -> list[dict]:
        """取最近 limit 条；after_id 给定时只返回它之后的新条目（增量滚动）。"""
        with _lock:
            _init_locked()
            entries = list(_buffer)
        if after_id:
            index = next((i for i, e in enumerate(entries)
                          if e.get("id") == after_id), None)
            if index is not None:
                entries = entries[index + 1:]
        return entries[-max(1, int(limit)):]

    def clear(self) -> None:
        """清空内存缓冲（文件保留；仅测试/调试用）。"""
        with _lock:
            _buffer.clear()


journal = Journal()
