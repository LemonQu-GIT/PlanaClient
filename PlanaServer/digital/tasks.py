"""数字身体的任务模型与持久化（state/tasks.jsonl）。

一个任务 = 一次"交给数字身体去做的事"，从排队到结束的全过程都记在这里。
持久化策略：每次变更往 JSONL **追加一份完整快照**，加载时"同 id 后面的覆盖
前面的"——好处是进程被杀也不会丢掉最后一步（最多丢一条），坏处是文件会慢慢
变大；数字任务频率很低（一天几十条），暂时不需要压缩。

字段说明：
  kind        observe（只读）/ code（在独立 worktree 改代码）/ system（真机操作，需审批）
  permission  由 kind 映射来的 dsh 沙盒档位（LLM 不能指定）
  mode        oneshot | continue（继续同一个 dsh 会话）
  session_id  dsh 会话 ID（会话按 cwd 分目录，续聊必须同 cwd）
  source      来源：{"kind": "user|email|desktop|self", ...}
  steps       真实事件流水（tool_call/tool_result/usage/error），UI 的"当前步骤"
"""
import json
import os
import random
import time
from datetime import datetime
from pathlib import Path

STATE_DIR = Path(__file__).resolve().parent.parent / "state"

# UI 里展示的步骤上限（只裁显示，不裁存档）
VIEW_STEPS = 24
VIEW_PROMPT_CHARS = 600


def new_task_id() -> str:
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    return f"task-{stamp}-{random.randint(0x1000, 0xffff):04x}"


class TaskStore:
    def __init__(self, path: Path = STATE_DIR / "tasks.jsonl"):
        self.path = Path(path)
        self.tasks: dict[str, dict] = {}
        self._load()

    def _load(self) -> None:
        try:
            lines = self.path.read_text("utf-8").splitlines()
        except OSError:
            return
        for line in lines:
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if isinstance(record, dict) and record.get("id"):
                self.tasks[record["id"]] = record

    def _append(self, task: dict) -> None:
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            with open(self.path, "a", encoding="utf-8") as handle:
                handle.write(json.dumps(task, ensure_ascii=False) + "\n")
        except OSError:
            pass

    # ---- 写 ----

    def create(self, *, kind: str, title: str, prompt: str,
               source: dict | None = None, permission: str = "",
               mode: str = "oneshot", workspace: str = "",
               self_initiated: bool = False,
               character: str = "plana", agent: str = "",
               skip_pr: bool = False) -> dict:
        now = time.time()
        task = {
            "id": new_task_id(),
            "created": now,
            "updated": now,
            "title": str(title).strip()[:200] or "（无标题任务）",
            "prompt": str(prompt),
            "kind": str(kind),
            "permission": str(permission),
            "mode": str(mode),
            "session_id": "",
            "workspace": str(workspace),
            "source": source or {"kind": "user"},
            "self_initiated": bool(self_initiated),
            # 谁发起的这个任务：决定 token 扣谁的池、commit/push/PR 用谁的 GitHub 身份
            "character": str(character or "plana"),
            "agent": str(agent or ""),
            # True = 这件事只改角色自己的 GitHub 仓库，收尾不要往老师主仓库开 PR
            "skip_pr": bool(skip_pr),
            "state": "queued",
            "steps": [],
            "result": {},
            "error": None,
        }
        self.tasks[task["id"]] = task
        self._append(task)
        return task

    def update(self, task: dict, **fields) -> dict:
        task.update(fields)
        task["updated"] = time.time()
        self._append(task)
        return task

    def add_step(self, task: dict, step: dict) -> None:
        step.setdefault("t", time.time())
        task["steps"].append(step)
        # 步骤是高频增量的，单独 append 只为 UI/断点；文件体积可接受
        task["updated"] = time.time()
        self._append(task)

    def get(self, task_id: str) -> dict | None:
        return self.tasks.get(task_id)

    def list(self, limit: int = 50) -> list[dict]:
        items = sorted(self.tasks.values(), key=lambda t: t.get("created", 0),
                       reverse=True)
        return items[:max(1, int(limit))]

    # ---- 读 ----

    def view(self, task: dict, steps: int = VIEW_STEPS) -> dict:
        """给状态快照的裁剪视图（不把整封邮件正文/所有步骤塞给 UI）。"""
        result = task.get("result") or {}
        source = task.get("source") or {}
        return {
            "id": task.get("id"),
            "title": task.get("title"),
            "kind": task.get("kind"),
            "state": task.get("state"),
            "created": task.get("created"),
            "updated": task.get("updated"),
            "permission": task.get("permission"),
            "character": task.get("character", "plana"),
            "agent": task.get("agent", ""),
            "branch": task.get("branch", ""),
            "source": {k: source.get(k) for k in ("kind", "from", "subject")
                       if source.get(k) is not None},
            "prompt": str(task.get("prompt", ""))[:VIEW_PROMPT_CHARS],
            "steps": (task.get("steps") or [])[-max(1, steps):],
            "result": {"text": str(result.get("text", ""))[:4000],
                       "usage": result.get("usage") or {},
                       "files": result.get("files") or [],
                       "diffstat": result.get("diffstat", "")},
            "error": task.get("error"),
        }

    def today_stats(self) -> dict:
        """按创建日期统计（done/failed/running/queued），桌面端"今天"用。"""
        today = datetime.now().strftime("%Y-%m-%d")
        stats = {"done": 0, "failed": 0, "running": 0, "queued": 0,
                 "cancelled": 0, "total": 0}
        for task in self.tasks.values():
            created = datetime.fromtimestamp(task.get("created", 0))
            if created.strftime("%Y-%m-%d") != today:
                continue
            stats["total"] += 1
            state = task.get("state")
            if state in stats:
                stats[state] += 1
        return stats
