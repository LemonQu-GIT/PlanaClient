"""Token 账本（两类来源，落盘到 state/tokens.json）。

为什么要分两类：普拉娜的两个"大脑"花的是两笔账，用户需要分开看。

  - ollama  ：本地大脑/对话模型（relay/llm_stats.py 记账：ai_utils 的每次
              补全、记忆抽取、反思、观察、扫描都走这里）。计的是
              prompt+completion。
  - harness ：数字身体（digital/dsh.py）跑 `dsh` 子进程的消耗。dsh 的
              NDJSON 事件里每个 step_end 带 usage，其中 totalTokens 含
              cacheRead/cacheWrite，直接累加即是这一步的真实计费量。

对外提供：add() 记账、bump_requests() 计次、snapshot() 给 UI/状态快照。
按天滚动：每类都有 total（累计）与 today（当天，跨日自动清零）。

线程安全：记账发生在 LLM 工作线程 / dsh 读行协程，UI 线程随时读，
dict 读写走锁；落盘是原子替换（临时文件 + os.replace），进程被杀也不会
留下半个 JSON。
"""
import copy
import json
import os
import threading
import time
from datetime import date
from pathlib import Path

STATE_DIR = Path(__file__).resolve().parent.parent / "state"
TOKENS_PATH = STATE_DIR / "tokens.json"

# 两类来源（顺序即 UI 展示顺序）
CATEGORIES = ("ollama", "harness")

_lock = threading.Lock()
_loaded = False
_path = TOKENS_PATH
_data: dict = {}
_session: dict = {}


def _blank() -> dict:
    return {"total": 0, "prompt": 0, "completion": 0, "requests": 0,
            "today": 0, "date": date.today().isoformat()}


def _init_locked() -> None:
    """首次访问时读盘（不存在的文件按空账本处理）。"""
    global _loaded, _data, _session
    if _loaded:
        return
    _data = {name: _blank() for name in CATEGORIES}
    _session = {name: 0 for name in CATEGORIES}
    try:
        raw = json.loads(_path.read_text("utf-8"))
    except (OSError, ValueError):
        raw = {}
    for name in CATEGORIES:
        src = raw.get(name) if isinstance(raw, dict) else None
        if not isinstance(src, dict):
            continue
        for key in ("total", "prompt", "completion", "requests", "today"):
            try:
                _data[name][key] = max(0, int(src.get(key, 0) or 0))
            except (TypeError, ValueError):
                pass
        stamp = src.get("date")
        if isinstance(stamp, str) and len(stamp) == 10:
            _data[name]["date"] = stamp
    _loaded = True


def _roll_locked(name: str) -> None:
    """跨日把 today 清零（total 不动）。"""
    today = date.today().isoformat()
    if _data[name]["date"] != today:
        _data[name]["date"] = today
        _data[name]["today"] = 0


def set_path(path) -> None:
    """测试/特殊部署时改账本路径（会重置已加载状态）。"""
    global _path, _loaded
    with _lock:
        _path = Path(path)
        _loaded = False


def add(category: str, prompt: int = 0, completion: int = 0,
        total: int | None = None, requests: int = 0) -> None:
    """记一笔账。total 缺省时按 prompt+completion 计。"""
    if category not in CATEGORIES:
        raise ValueError(f"unknown token category: {category}")
    prompt = max(0, int(prompt or 0))
    completion = max(0, int(completion or 0))
    amount = max(0, int(total)) if total is not None else prompt + completion
    if not amount and not requests:
        return
    with _lock:
        _init_locked()
        _roll_locked(category)
        entry = _data[category]
        entry["prompt"] += prompt
        entry["completion"] += completion
        entry["total"] += amount
        entry["today"] += amount
        entry["requests"] += max(0, int(requests or 0))
        _session[category] += amount
        _save_locked()


def bump_requests(category: str, count: int = 1) -> None:
    """只计次不计 token（数字身体每跑一个任务是 1 次）。"""
    if category not in CATEGORIES:
        raise ValueError(f"unknown token category: {category}")
    with _lock:
        _init_locked()
        _roll_locked(category)
        _data[category]["requests"] += max(0, int(count))
        _save_locked()


def _save_locked() -> None:
    """原子落盘（锁内调用）。失败只吞掉：账本丢一次不影响主流程。"""
    try:
        _path.parent.mkdir(parents=True, exist_ok=True)
        tmp = _path.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(_data, ensure_ascii=False, indent=1),
                       encoding="utf-8")
        os.replace(tmp, _path)
    except OSError:
        pass


def snapshot() -> dict:
    """给状态快照/UI 的只读视图（含本次进程启动以来的 session 用量）。"""
    with _lock:
        _init_locked()
        for name in CATEGORIES:
            _roll_locked(name)
        data = copy.deepcopy(_data)
        session = dict(_session)
    for name in CATEGORIES:
        data[name]["session"] = session.get(name, 0)
    data["updated"] = time.time()
    return data
