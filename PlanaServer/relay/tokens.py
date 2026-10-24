"""Token 账本（按角色分账，落盘到 state/tokens.json）。

为什么要分两类：一个角色的两个"大脑"花的是两笔账，用户需要分开看。

  - ollama  ：本地大脑/对话模型（relay/llm_stats.py 记账：ai_utils 的每次
              补全、记忆抽取、反思、观察、扫描都走这里）。计的是
              prompt+completion。
  - harness ：数字身体（digital/dsh.py）跑 `dsh` 子进程的消耗。dsh 的
              NDJSON 事件里每个 step_end 带 usage，其中 totalTokens 含
              cacheRead/cacheWrite，直接累加即是这一步的真实计费量。

多角色（Phase 0）：每个角色一个独立 token 池，记账时带 `character`
（缺省 = plana，旧调用行为不变）。对外快照兼容旧格式：

    {"characters": {"plana": {"ollama": {...}, "harness": {...}, "today": N},
                    "arona": {...}},
     "ollama": <plana 的 ollama>,   # 旧 UI 先看这里
     "harness": <plana 的 harness>,
     "updated": ts}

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
DEFAULT_CHARACTER = "plana"
# 单角色部署时只出现 plana；多角色时快照按这个顺序排（未列出的排后面）
KNOWN_CHARACTERS = ("plana", "arona")

_lock = threading.Lock()
_loaded = False
_path = TOKENS_PATH
_data: dict[str, dict[str, dict]] = {}     # character -> category -> entry
_session: dict[str, dict[str, int]] = {}    # character -> category -> 本进程用量


def _blank() -> dict:
    return {"total": 0, "prompt": 0, "completion": 0, "requests": 0,
            "today": 0, "date": date.today().isoformat()}


def _normalize_character(character) -> str:
    text = str(character or "").strip().lower()
    return text or DEFAULT_CHARACTER


def _blank_character() -> dict:
    return {name: _blank() for name in CATEGORIES}


def _read_entry(src: dict, entry: dict) -> None:
    """把落盘的数值读进 entry（容错：坏值跳过）。"""
    for key in ("total", "prompt", "completion", "requests", "today"):
        try:
            entry[key] = max(0, int(src.get(key, 0) or 0))
        except (TypeError, ValueError):
            pass
    stamp = src.get("date")
    if isinstance(stamp, str) and len(stamp) == 10:
        entry["date"] = stamp


def _init_locked() -> None:
    """首次访问时读盘（不存在的文件按空账本处理）。"""
    global _loaded, _data, _session
    if _loaded:
        return
    try:
        raw = json.loads(_path.read_text("utf-8"))
    except (OSError, ValueError):
        raw = {}
    if not isinstance(raw, dict):
        raw = {}

    groups: dict[str, dict] = {}
    characters = raw.get("characters")
    if isinstance(characters, dict):
        for character, payload in characters.items():
            if isinstance(payload, dict):
                groups[_normalize_character(character)] = payload
    # 旧格式（只有 ollama/harness 两栏）折算成 plana
    legacy = {name: raw.get(name) for name in CATEGORIES}
    if any(isinstance(value, dict) for value in legacy.values()):
        plana = groups.setdefault(DEFAULT_CHARACTER, {})
        for name, value in legacy.items():
            if isinstance(value, dict) and not isinstance(plana.get(name), dict):
                plana[name] = value

    _data = {}
    _session = {}
    for character, payload in groups.items():
        entries = _blank_character()
        for name in CATEGORIES:
            src = payload.get(name)
            if isinstance(src, dict):
                _read_entry(src, entries[name])
        _data[character] = entries
        _session[character] = {name: 0 for name in CATEGORIES}
    if DEFAULT_CHARACTER not in _data:
        _data[DEFAULT_CHARACTER] = _blank_character()
        _session[DEFAULT_CHARACTER] = {name: 0 for name in CATEGORIES}
    _loaded = True


def _ensure_locked(character: str) -> None:
    if character not in _data:
        _data[character] = _blank_character()
        _session[character] = {name: 0 for name in CATEGORIES}


def _roll_locked(character: str, name: str) -> None:
    """跨日把 today 清零（total 不动）。"""
    today = date.today().isoformat()
    entry = _data[character][name]
    if entry["date"] != today:
        entry["date"] = today
        entry["today"] = 0


def set_path(path) -> None:
    """测试/特殊部署时改账本路径（会重置已加载状态）。"""
    global _path, _loaded
    with _lock:
        _path = Path(path)
        _loaded = False


def add(category: str, prompt: int = 0, completion: int = 0,
        total: int | None = None, requests: int = 0,
        character: str | None = None) -> None:
    """记一笔账。total 缺省时按 prompt+completion 计；character 缺省 plana。"""
    if category not in CATEGORIES:
        raise ValueError(f"unknown token category: {category}")
    character = _normalize_character(character)
    prompt = max(0, int(prompt or 0))
    completion = max(0, int(completion or 0))
    amount = max(0, int(total)) if total is not None else prompt + completion
    if not amount and not requests:
        return
    with _lock:
        _init_locked()
        _ensure_locked(character)
        _roll_locked(character, category)
        entry = _data[character][category]
        entry["prompt"] += prompt
        entry["completion"] += completion
        entry["total"] += amount
        entry["today"] += amount
        entry["requests"] += max(0, int(requests or 0))
        _session[character][category] += amount
        _save_locked()


def bump_requests(category: str, count: int = 1,
                  character: str | None = None) -> None:
    """只计次不计 token（数字身体每跑一个任务是 1 次）。"""
    if category not in CATEGORIES:
        raise ValueError(f"unknown token category: {category}")
    character = _normalize_character(character)
    with _lock:
        _init_locked()
        _ensure_locked(character)
        _roll_locked(character, category)
        _data[character][category]["requests"] += max(0, int(count))
        _save_locked()


def ensure(character: str | None = None) -> None:
    """确保账本里有这个角色（注册后调用，UI 的 token 面板才能分列显示）。"""
    character = _normalize_character(character)
    with _lock:
        _init_locked()
        if character in _data:
            return
        _ensure_locked(character)
        _save_locked()


def today(character: str | None = None, category: str | None = None) -> int:
    """某角色今天的用量（category 缺省 = 两类合计）。"""
    character = _normalize_character(character)
    with _lock:
        _init_locked()
        _ensure_locked(character)
        names = (category,) if category in CATEGORIES else CATEGORIES
        total = 0
        for name in names:
            _roll_locked(character, name)
            total += int(_data[character][name]["today"])
        return total


def _character_view_locked(character: str) -> dict:
    """单个角色的账本视图（锁内调用）。"""
    for name in CATEGORIES:
        _roll_locked(character, name)
    view = copy.deepcopy(_data[character])
    session = dict(_session.get(character) or {})
    total_today = 0
    for name in CATEGORIES:
        view[name]["session"] = session.get(name, 0)
        total_today += int(view[name]["today"])
    view["today"] = total_today
    return view


def character_view(character: str | None = None) -> dict:
    """单个角色的账本视图（含 today 合计与本次进程用量）。"""
    character = _normalize_character(character)
    with _lock:
        _init_locked()
        _ensure_locked(character)
        return _character_view_locked(character)


def _ordered_characters() -> list[str]:
    known = [name for name in KNOWN_CHARACTERS if name in _data]
    return known + [name for name in _data if name not in KNOWN_CHARACTERS]


def _save_locked() -> None:
    """原子落盘（锁内调用）。失败只吞掉：账本丢一次不影响主流程。"""
    try:
        _path.parent.mkdir(parents=True, exist_ok=True)
        payload = {"characters": copy.deepcopy(_data)}
        # 旧格式兼容栏：永远镜像 plana 的两类账
        plana = _data.get(DEFAULT_CHARACTER) or _blank_character()
        payload["ollama"] = copy.deepcopy(plana["ollama"])
        payload["harness"] = copy.deepcopy(plana["harness"])
        tmp = _path.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=1),
                       encoding="utf-8")
        os.replace(tmp, _path)
    except OSError:
        pass


def snapshot() -> dict:
    """给状态快照/UI 的只读视图（按角色分账 + 旧格式兼容栏）。"""
    with _lock:
        _init_locked()
        characters = {
            character: _character_view_locked(character)
            for character in _ordered_characters()
        }
        plana = copy.deepcopy(
            characters.get(DEFAULT_CHARACTER)
            or _character_view_locked(DEFAULT_CHARACTER))
    payload = {
        "characters": characters,
        # UI 兼容旧格式：先看 plana
        "ollama": plana.get("ollama", {}),
        "harness": plana.get("harness", {}),
        "updated": time.time(),
    }
    return payload
