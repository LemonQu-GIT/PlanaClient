"""数字世界身体：任务队列 + 调度 + dsh 执行 + 状态/日志回流。

生命周期（由 AgentRuntime 或 digital/run_task.py 拉起）：

    await digital.start()      # 自检 dsh、准备 worktree、恢复上次没跑完的任务
    await digital.serve()      # 串行消费任务队列（与 embodiment 并行）
    await digital.enqueue(...)  # 大脑/邮件/桌面随时投任务，立即返回不阻塞

设计要点：
  - **串行**：max_concurrent 默认 1。两个 dsh 同时跑会抢账号/上下文，收益也低；
  - **不阻塞**：enqueue 只入队；AR 那边绝不等子进程；
  - **真实回流**：每个 tool_call/tool_result/usage 都进任务 steps 和 journal，
    界面看到的是真实执行过程；
  - **完成汇报**：任务结束后调 on_report(task)，由上层决定"要不要说、怎么说"
    （见 runtime/router.py），数字身体本身不直接说话。
"""
import asyncio
import time

import characters
from relay import tokens
from relay.log_util import log

from . import github_tool, guard, prompts
from .dsh import DshRunner, resolve_git_identity
from .tasks import TaskStore
from .workspace import Workspace


def _short(value, limit: int = 160) -> str:
    text = " ".join(str(value or "").split())
    return text if len(text) <= limit else text[:limit] + "…"


def _is_self_repo_task(task: dict, char, cfg: dict | None = None) -> bool:
    """任务是不是在给角色自己的 GitHub 仓库干活（个人主页等）。

    这类任务的产物应该由 github_tool.file-put 直接传到角色自己的仓库，
    不能被任务收尾的"自动 push 任务分支 + PR 到老师主仓库"误伤。
    """
    agent = str(getattr(char, "git_agent", "") or "").strip()
    if not agent:
        return False
    markers = {f"{agent}/", f"github.com/{agent}"}
    if cfg:
        account = str(resolve_git_identity(cfg, agent).get("name", "") or "")
        if account:
            markers |= {f"{account}/", f"github.com/{account}"}
    text = f"{task.get('title', '')}\n{task.get('prompt', '')}"
    return any(marker in text for marker in markers)


class DigitalRuntime:
    def __init__(self, cfg: dict, state, journal, *, on_report=None,
                 registry=None):
        self.cfg = cfg
        self.state = state
        self.journal = journal
        self.on_report = on_report
        self.characters = registry or characters.load()
        self.tasks = TaskStore()
        self.runner = DshRunner(cfg)
        self.workspace = Workspace(cfg)
        self.status = "starting"
        self.reason = ""
        self.version = ""
        self._queue: asyncio.Queue = asyncio.Queue()
        self._approvals: dict[str, dict] = {}
        self._current_id = ""
        self._current_proc = None
        self._cancel_requested = False
        self._today = {"done": 0, "failed": 0}
        self._started = False
        self.on_event_extra = None   # 测试/CLI 用：额外的事件回调
        # 超级模式（桌面端开关）：为 True 时所有任务都用 danger-full-access
        self.super_mode_provider = lambda: False
        state.task_provider = self._task_views

    # ---------------------------------------------------------------- 启动 ----

    async def start(self) -> None:
        if self._started:
            return
        self._started = True
        if not self.cfg.get("enabled", True):
            self.status = "disabled"
            self.reason = "config digital.enabled=false"
            self.journal.record("digital", "数字身体未启用", self.reason,
                                status="warn")
            self._publish()
            return
        await self.workspace.ensure()
        if self.runner.available():
            self.version = await self.runner.probe()
        if not self.runner.available():
            self.status = "unavailable"
            self.reason = self.runner.reason
        elif not self.version:
            self.status = "degraded"
            self.reason = "dsh 存在但自检失败（检查数字身体的登录配置）"
        else:
            self.status = "ready"
            self.reason = ""
        self._recover()
        self.journal.record(
            "digital", "数字身体启动",
            f"dsh {self.version or '未就绪'} · 工作区 {self.workspace.tree}",
            status="ok" if self.status == "ready" else "warn")
        log(f"digital: 数字身体 {self.status} {self.version}", "INFO")
        self._publish()

    def _recover(self) -> None:
        """进程重启：排队中的继续排队；上次跑到一半的标成中断（不假装成功）。"""
        for task in self.tasks.list(limit=200):
            state = task.get("state")
            if state == "queued":
                self._queue.put_nowait(task["id"])
            elif state == "waiting_approval":
                # 审批只存在内存里，重启后按任务上记录的 action 重建，
                # 否则这些任务会永远卡在"待批准"而权限中心是空的。
                self._raise_approval(
                    task, action=task.get("approval_action") or "run",
                    kind=task.get("kind", ""), risk="high",
                    reason=task.get("approval_reason")
                    or "进程重启，恢复待审批状态")
            elif state == "running":
                self.tasks.update(task, state="failed",
                                  error="数字身体进程重启，任务被中断")
                self.journal.record("task", task["title"],
                                    "进程重启，任务中断", status="error",
                                    task_id=task["id"])

    def _raise_approval(self, task: dict, *, action: str, reason: str,
                        kind: str = "", risk: str = "high",
                        title: str = "") -> None:
        """把一个任务放进审批队列（内存 + 任务字段 + journal 三处同步）。"""
        entry = {
            "id": task["id"], "task_id": task["id"],
            "title": title or task.get("title", ""),
            "kind": kind or task.get("kind", ""),
            "risk": risk, "reason": str(reason), "action": str(action),
            "created": time.time(),
        }
        self._approvals[task["id"]] = entry
        self.tasks.update(task, state="waiting_approval",
                          approval_action=str(action),
                          approval_reason=str(reason))
        self.journal.record("approval", entry["title"], str(reason),
                            status="pending", task_id=task["id"])

    # ---------------------------------------------------------------- 入队 ----

    async def enqueue(self, *, kind: str, title: str, prompt: str,
                      source: dict | None = None,
                      self_initiated: bool = False,
                      mode: str = "oneshot",
                      character: str | None = None,
                      skip_pr: bool = False) -> dict:
        """投一个任务。返回任务 dict；被拒绝时返回 {"error": ...}。

        character：谁发起的（决定 git 身份与 token 池）；缺省 plana。
        skip_pr：只改角色自己的 GitHub 仓库时置 True（收尾不开 PR 到主仓库）。
        """
        if self.status == "disabled":
            return {"error": "数字身体未启用（config digital.enabled=false）"}
        char = self.characters.get(character)
        force_full = bool(self.super_mode_provider())
        decision = guard.decide(kind, self_initiated=self_initiated,
                               source_kind=(source or {}).get("kind", "user"),
                               force_full=force_full)
        if not decision["allowed"]:
            self.journal.record("task", title or "（任务）", decision["reason"],
                                status="error", source=(source or {}).get("kind", ""),
                                character=char.id)
            return {"error": decision["reason"]}

        denied = self._budget_denied(kind, self_initiated, char)
        if denied:
            self.journal.record("task", title or "（任务）", denied,
                                status="error", source=(source or {}).get("kind", ""),
                                character=char.id)
            return {"error": denied}

        task = self.tasks.create(
            kind=kind, title=title, prompt=prompt, source=source,
            permission=decision["mode"], mode=mode,
            workspace=str(self.workspace.tree), self_initiated=self_initiated,
            character=char.id, agent=char.git_agent, skip_pr=skip_pr)
        # 普通模式下任务明确指向工作区之外：先要授权，别让她跑一半再道歉
        if decision["mode"] != "danger-full-access":
            outside = guard.outside_paths(prompt, str(self.workspace.repo))
            if outside:
                self._raise_approval(
                    task, action="retry_super", kind=kind,
                    title=f"{task['title']}（需要访问工作区外）",
                    reason=("任务涉及工作区之外的路径，普通模式无法访问："
                            + "、".join(outside[:3])
                            + "。允许以完全权限执行吗？"))
                self._publish()
                return task
        if decision["needs_approval"]:
            self._raise_approval(task, action="run", kind=kind,
                                 risk=guard.risk_of(kind),
                                 reason=decision["reason"])
        else:
            self._queue.put_nowait(task["id"])
            self.journal.record("task", "任务已排队", task["title"],
                                status="queued", task_id=task["id"],
                                source=(source or {}).get("kind", ""),
                                character=task.get("character", ""))
        self._publish()
        return task

    def _budget_denied(self, kind: str, self_initiated: bool,
                       char=None) -> str:
        """按角色分池的预算检查：各角色 40w/日（数字身体 harness 消耗）。

        口径沿用旧版：只看 dsh 子进程的 harness 用量（不是 ollama 的对话消耗），
        只是从"全局一个池"改成"每个角色一个池"。
        """
        char = char or self.characters.get()
        cfg = self.cfg
        budget = int(getattr(char, "daily_token_budget", 0) or 0)
        if budget > 0 and kind != "observe":
            used = int(tokens.today(char.id, "harness"))
            if used >= budget:
                return (f"{char.display_name}今日数字身体 token 已用 {used}，"
                        f"超过预算 {budget}，只接受只读任务")
        if self_initiated:
            limit = int((cfg.get("self_initiated") or {}).get("daily_tasks", 0) or 0)
            if limit > 0:
                today = time.strftime("%Y-%m-%d")
                used = sum(1 for task in self.tasks.tasks.values()
                           if task.get("self_initiated")
                           and time.strftime(
                               "%Y-%m-%d", time.localtime(task.get("created", 0))
                           ) == today)
                if used >= limit:
                    return f"今天自发任务已做 {used} 个（上限 {limit}）"
        return ""

    # ---------------------------------------------------------------- 审批 ----

    async def approve(self, task_id: str) -> bool:
        task = self.tasks.get(task_id)
        if not task:
            return False
        approval = self._approvals.get(task_id) or {}
        if approval.get("action") == "merge":
            # 代码已在工作副本里提交，这一步只批准"允许合并"
            self.tasks.update(task, state="done")
            self._approvals.pop(task_id, None)
            self.journal.record("approval", task["title"],
                                "老师批准合并该工作副本", status="approved",
                                task_id=task_id)
            self._publish()
            return True
        if approval.get("action") == "retry_super":
            # 上次因为越界/权限失败：这次用完全权限重跑（只对这一个任务生效）
            self.tasks.update(task, state="queued", steps=[], result={},
                              error=None, permission="danger-full-access")
            self._approvals.pop(task_id, None)
            self._queue.put_nowait(task_id)
            self.journal.record("approval", task["title"],
                                "老师批准以完全权限重试", status="approved",
                                task_id=task_id)
            self._publish()
            return True
        if task.get("state") != "waiting_approval":
            return False
        self.tasks.update(task, state="queued")
        self._approvals.pop(task_id, None)
        self._queue.put_nowait(task_id)
        self.journal.record("approval", task["title"], "老师已批准，任务排队",
                            status="approved", task_id=task_id)
        self._publish()
        return True

    async def reject(self, task_id: str) -> bool:
        task = self.tasks.get(task_id)
        if not task:
            return False
        approval = self._approvals.get(task_id) or {}
        if approval.get("action") == "merge":
            self.tasks.update(task, state="rejected")
            self._approvals.pop(task_id, None)
            self.journal.record("approval", task["title"],
                                "老师拒绝合并，改动留在工作副本分支",
                                status="rejected", task_id=task_id)
            self._publish()
            return True
        if task.get("state") != "waiting_approval":
            return False
        self.tasks.update(task, state="rejected")
        self._approvals.pop(task_id, None)
        self.journal.record("approval", task["title"], "老师拒绝了该任务",
                            status="rejected", task_id=task_id)
        self._publish()
        return True

    async def cancel(self, task_id: str) -> bool:
        task = self.tasks.get(task_id)
        if not task:
            return False
        state = task.get("state")
        if state == "queued":
            self.tasks.update(task, state="cancelled")
            self.journal.record("task", task["title"], "已取消（未开始）",
                                status="cancelled", task_id=task_id)
            self._publish()
            return True
        if state == "running" and task_id == self._current_id:
            self._cancel_requested = True
            if self._current_proc is not None:
                try:
                    self._current_proc.kill()
                except (ProcessLookupError, OSError):
                    pass
            return True
        return False

    # ---------------------------------------------------------------- 调度 ----

    async def serve(self) -> None:
        """串行消费任务队列；不可用时只等待（不影响 AR）。"""
        while True:
            if self.status in ("unavailable", "disabled"):
                await asyncio.sleep(10.0)
                continue
            task_id = await self._queue.get()
            try:
                task = self.tasks.get(task_id)
                if task and task.get("state") == "queued":
                    await self._run(task)
            except Exception as error:   # 单个任务失败不能拖垮调度器
                log(f"digital: 任务执行异常 {error}", "ERROR")
                if task_id:
                    task = self.tasks.get(task_id)
                    if task:
                        self.tasks.update(task, state="failed", error=str(error))
            finally:
                self._queue.task_done()
                self._publish()

    async def _run(self, task: dict) -> None:
        self._current_id = task["id"]
        self._cancel_requested = False
        if self.super_mode_provider():
            # 超级模式：排队期间被打开也算数，统一走完全权限
            self.tasks.update(task, permission="danger-full-access")
        cwd = await self.workspace.prepare(task)
        prompt = prompts.build_prompt(
            task, self.cfg, self.characters.get(task.get("character")))
        self.tasks.update(task, state="running", workspace=cwd,
                          full_prompt=prompt, error=None)
        tokens.bump_requests("harness", character=task.get("character"))
        self.journal.record("task", "开始执行", task["title"], status="running",
                            task_id=task["id"],
                            character=task.get("character", ""))
        self._publish()

        started = time.monotonic()
        result = await self.runner.run(
            task, self._on_event,
            total_timeout=float(self.cfg.get("task_timeout_sec", 900) or 900),
            idle_timeout=float(self.cfg.get("idle_timeout_sec", 180) or 180))

        # 给角色自己的仓库干活：上传走 github_tool，收尾不要往老师主仓库开 PR
        if not task.get("skip_pr") and _is_self_repo_task(
                task, self.characters.get(task.get("character")), self.cfg):
            task["skip_pr"] = True
            log(f"digital: 任务 {task['id']} 目标是角色自己的仓库，跳过自动 PR",
                "INFO", save=False)
        extra = await self.workspace.finalize(task)
        elapsed = time.monotonic() - started
        usage = result.get("usage") or {}
        final_text = result.get("final") or ""
        error = result.get("error") or extra.get("error") or ""
        if self._cancel_requested:
            error = "老师取消了任务"
        ok = bool(final_text) and not error

        payload = {
            "text": final_text,
            "usage": usage,
            "elapsed": round(elapsed, 1),
            "files": extra.get("files") or [],
            "diffstat": extra.get("diffstat") or "",
            "patch": extra.get("patch") or "",
            "commit": extra.get("commit") or "",
        }
        # GitHub 提交：配置了她自己的账号（git_identity.token）且改动真的
        # commit 上了，就把任务分支推到 GitHub 并开 PR，由老师在 GitHub
        # （或本地批准流）审查合并。失败只记日志，不影响任务成败。
        if ok and extra.get("commit"):
            payload["pr"] = await self._submit_pull_request(task, extra, payload)
        state_name = "done" if ok else ("cancelled" if self._cancel_requested
                                       else "failed")
        # 合并闸门：改动碰到受保护文件时，任务本身算完成，但必须先经老师批准
        # 才能合并到主仓库（guard.py 的 PROTECTED_PATTERNS）。
        hits = guard.protected_hits(payload.get("files") or []) if ok else []
        if hits:
            state_name = "waiting_approval"
            self._approvals[task["id"]] = {
                "id": task["id"], "task_id": task["id"],
                "title": f"{task['title']}（合并审查）",
                "kind": "merge", "risk": "high", "action": "merge",
                "reason": "改动涉及受保护文件：" + "、".join(hits[:5]),
                "created": time.time(),
            }
            self.journal.record("approval", task["title"],
                                "改动涉及受保护文件，需批准合并：" + "、".join(hits[:5]),
                                status="pending", task_id=task["id"])
        self.tasks.update(task, state=state_name,
                          session_id=result.get("session_id") or "",
                          result=payload, error=(None if ok else
                                                 (error or "任务没有产出结果")))
        # 普通模式下因为"越界/没权限"失败（或汇报里说自己被权限挡住）：
        # 给老师一个完全权限重试入口，而不是让她只能在聊天里道个歉。
        permission_blocked = (
            (not ok and guard.looks_like_permission_denial(error))
            or (ok and guard.looks_like_permission_block(final_text)))
        if permission_blocked and not self.super_mode_provider():
            self._raise_approval(
                task, action="retry_super", kind=task.get("kind", ""),
                title=f"{task['title']}（权限不足）",
                reason=("任务被沙盒权限挡住（工作区之外/无权访问），"
                        "是否允许以完全权限重试？"
                        + str(error or final_text or "")[:160]))
        if state_name == "done":
            self._today["done"] += 1
        elif state_name in ("failed", "cancelled"):
            self._today["failed"] += 1
        self.journal.record(
            "task", task["title"] + (" 完成" if ok else " 失败"),
            (payload["text"] or error)[:800],
            status=("pending" if hits else ("ok" if ok else "error")),
            task_id=task["id"], character=task.get("character", ""),
            tokens=usage.get("total", 0), elapsed=round(elapsed, 1))
        self._current_id = ""
        self.state.update("digital", current_step="", current_tool="")
        self._publish()

        if self.on_report is not None:
            try:
                maybe = self.on_report(task)
                if asyncio.iscoroutine(maybe):
                    await maybe
            except Exception as error:
                log(f"digital: 汇报回调失败 {error}", "WARNING", save=False)

    async def _submit_pull_request(self, task: dict, extra: dict,
                                   payload: dict) -> str:
        """推任务分支 + 开 PR（git_identity 没配 token 时直接返回空串）。

        commit 已用当前角色（普拉娜/阿罗娜）的 GitHub 身份落盘，push 走
        她自己的 PAT，PR 由她的账号创建——整个过程对桌主的全局
        git/gh 配置零依赖。

        task.skip_pr 为真（给角色自己的仓库干活）时直接跳过：那种产物由
        github_tool 直接上传，不属于老师主仓库的改动。
        """
        if task.get("skip_pr"):
            return ""
        ident = resolve_git_identity(self.cfg, task.get("agent"))
        token = str(ident.get("token", "") or "").strip()
        repo = str(ident.get("base_repo", "") or "").strip()
        branch = extra.get("branch") or f"digital/{task['id']}"
        if not (token and repo):
            return ""
        try:
            pushed = await self.workspace.push_branch(task)
            if not pushed.get("ok"):
                log(f"digital: 跳过 PR（推送失败）：{pushed.get('error')}",
                    "WARNING")
                return ""
            try:
                pr = await asyncio.to_thread(
                    github_tool.pr_create, repo, token, branch,
                    task.get("title", ""), self.workspace.base,
                    _short(payload.get("text"), 2000) or "（无汇报）")
                url = str(pr.get("html_url", ""))
                log(f"digital: 已开 PR {url}", "INFO")
                return url
            except RuntimeError as error:
                # 分支重推后 PR 已存在：找回那条，不重复开
                if "already exists" not in str(error):
                    raise
                pr = await asyncio.to_thread(
                    github_tool.pr_find, repo, token, branch)
                return str((pr or {}).get("html_url", ""))
        except Exception as error:   # 网络/权限问题不能拖垮任务本身
            log(f"digital: 开 PR 失败：{_short(error, 200)}", "WARNING")
            return ""

    # ---------------------------------------------------------------- 事件 ----

    def _on_event(self, task: dict, event: dict) -> None:
        """把 dsh 的 NDJSON 事件翻译成界面的"步骤"与 journal 事实。"""
        kind = event.get("type")
        step = None
        if kind == "session":
            step = {"type": "session", "summary": "会话已建立"}
        elif kind == "status":
            phase = event.get("phase")
            if phase == "step_start":
                step = {"type": "step", "turn": event.get("turn"),
                        "step": event.get("step"),
                        "summary": f"第 {event.get('step')} 步"}
            elif phase == "step_end":
                usage = event.get("usage") or {}
                if usage:
                    self._account_usage(task, usage)
                    step = {"type": "usage",
                            "summary": f"累计 {usage.get('totalTokens', 0)} tokens",
                            "usage": usage}
            elif phase == "turn_end":
                reason = event.get("reason") or {}
                if isinstance(reason, dict) and reason.get("kind") == "error":
                    message = str((reason.get("error") or {}).get("message", ""))
                    step = {"type": "error", "summary": message[:300] or "执行失败"}
        elif kind == "thinking":
            text = _short(event.get("text"), 200)
            if text:
                step = {"type": "thinking", "summary": text}
        elif kind == "tool_call":
            tool = str(event.get("tool", "?"))
            summary = _short(self._tool_summary(event.get("input")), 160)
            step = {"type": "tool", "tool": tool, "summary": summary}
            self.journal.record("tool", f"{tool}", summary, status="running",
                                task_id=task["id"])
        elif kind == "tool_result":
            status = str(event.get("status", ""))
            summary = _short(event.get("result"), 200)
            step = {"type": "tool_result", "tool": event.get("tool", ""),
                    "status": status, "summary": summary}
            self.journal.record("tool", "工具返回", summary,
                                status="ok" if status == "completed" else "error",
                                task_id=task["id"])
        elif kind == "raw":
            text = _short(event.get("text"), 200)
            if text:
                step = {"type": "raw", "summary": text}
        if step is not None:
            self.tasks.add_step(task, step)
            if step.get("type") in ("tool", "step", "thinking", "error"):
                self.state.update("digital",
                                  current_step=step.get("summary", ""),
                                  current_tool=step.get("tool", ""))
        if self.on_event_extra is not None:
            try:
                self.on_event_extra(task, event)
            except Exception:
                pass

    @staticmethod
    def _account_usage(task: dict, usage: dict) -> None:
        """把 dsh 的 step_end.usage 记进 token 账本。

        dsh 每条 step_end 给的 usage 是**本次会话的累计值**（totalTokens 随步骤
        单调增长），不是单步增量；逐条累加会把 10 万 token 的任务记成几百万。
        这里只记相对上次记录的增长；会话重置（数值变小）时按新值重新计。
        """
        mark = task.setdefault("_usage_mark", {})
        total = max(0, int(usage.get("totalTokens", 0) or 0))
        prompt = max(0, int(usage.get("inputTokens", 0) or 0))
        completion = max(0, int(usage.get("outputTokens", 0) or 0))
        prev_total = max(0, int(mark.get("total", 0) or 0))
        if total < prev_total:
            delta_total, delta_prompt, delta_completion = total, prompt, completion
        else:
            delta_total = total - prev_total
            delta_prompt = max(0, prompt - int(mark.get("input", 0) or 0))
            delta_completion = max(0, completion - int(mark.get("output", 0) or 0))
        if delta_total or delta_prompt or delta_completion:
            tokens.add("harness", prompt=delta_prompt,
                       completion=delta_completion, total=delta_total,
                       character=task.get("character"))
        mark.update({"total": total, "input": prompt,
                     "output": completion})

    @staticmethod
    def _tool_summary(payload) -> str:
        """工具输入里挑最有信息量的一两个字段做摘要（不把整段命令塞进状态）。"""
        if isinstance(payload, dict):
            for key in ("command", "description", "path", "file_path",
                        "pattern", "query", "url"):
                value = payload.get(key)
                if value:
                    return f"{key}={value}"
            pairs = [f"{k}={v}" for k, v in list(payload.items())[:2]]
            return " ".join(pairs)
        return str(payload or "")

    # ---------------------------------------------------------------- 状态 ----

    def _task_views(self) -> list[dict]:
        return [self.tasks.view(task) for task in self.tasks.list(limit=12)]

    def _publish(self) -> None:
        current = None
        if self._current_id:
            task = self.tasks.get(self._current_id)
            if task:
                current = self.tasks.view(task)
        stats = self.tasks.today_stats()
        token_snap = tokens.snapshot()
        self.state.update(
            "digital",
            status=self.status,
            version=self.version,
            reason=self.reason,
            queued=self._queue.qsize(),
            current=current,
            today=stats,
            tokens_today=int(token_snap["harness"]["today"]),
            tokens_by_character={
                char_id: int(view.get("today", 0))
                for char_id, view in (token_snap.get("characters") or {}).items()},
        )
        self.state.update("workspace", **self.workspace.snapshot())
        self.state.set_approvals(list(self._approvals.values()))
