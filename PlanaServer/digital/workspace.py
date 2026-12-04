"""数字身体的工作区：独立的"工作副本"，她改代码永远碰不到主仓库。

布局（默认 ~/PlanaWork，见 config 的 digital.workspace_root）：

  PlanaWork/
    home/      只读/观察类任务的工作目录（dsh 会话按 cwd 存，稳定=可续聊）
    repo/      主仓库的 git worktree（一份独立检出，固定在 digital/workspace 分支）
    patches/   每个代码任务结束时的 diff 存档（给老师审查用）

代码任务的流程：
  prepare():  git checkout -B digital/<task_id>，reset 到 base，清掉未跟踪文件
  执行:       dsh 在这个 worktree 里改代码
  finalize(): git add -A + commit（只提交到任务分支，永不 merge/push）
              收集 diffstat / 文件列表 / patch 存档

为什么用同一个 worktree 而不是每个任务新建：仓库 200+ 文件、20MB 级，
checkout 一次就够；数字身体本来就是串行跑任务，复用 worktree 又快又干净。
合并由老师批准后在主仓库手动/由 wrapper 做，不在这里做。
"""
import asyncio
import os
import shutil
import subprocess
import time
from pathlib import Path

from relay.config_util import resolve_config_path
from relay.log_util import log

from digital.dsh import git_author_env, git_push_env, resolve_git_identity

STATE_DIR = Path(__file__).resolve().parent.parent / "state"


class Workspace:
    def __init__(self, cfg: dict):
        self.cfg = cfg
        # 相对路径按 PlanaServer 解析；".." = 本仓库根目录
        self.root = resolve_config_path(cfg.get("workspace_root"), "~/PlanaWork")
        self.repo = resolve_config_path(cfg.get("repo"), "..")
        self.base = str(cfg.get("base_branch", "main"))
        self.ident = resolve_git_identity(cfg)
        self.home = self.root / "home"
        self.tree = self.root / "repo"
        self.patch_dir = STATE_DIR / "patches"
        self.git = shutil.which("git") or "git"
        self.ready = False
        self.reason = ""

    # ---------------------------------------------------------------- 准备 ----

    async def ensure(self) -> bool:
        return await asyncio.to_thread(self._ensure)

    def _ensure(self) -> bool:
        try:
            self.root.mkdir(parents=True, exist_ok=True)
            self.home.mkdir(parents=True, exist_ok=True)
            self.patch_dir.mkdir(parents=True, exist_ok=True)
        except OSError as error:
            self.reason = f"工作区创建失败：{error}"
            return False
        if not (self.repo / ".git").exists():
            self.reason = f"仓库不存在：{self.repo}"
            self.ready = False
            return False
        if self._is_worktree():
            self.ready = True
            return True
        # 第一次：从主仓库检出一份独立 worktree（固定在 digital/workspace 分支）
        result = self._git(self.repo, "worktree", "add", "-f", str(self.tree),
                           "-B", "digital/workspace", self.base)
        if result.returncode != 0:
            self.reason = (result.stderr or result.stdout).strip()[-300:]
            log(f"digital: worktree 创建失败：{self.reason}", "WARNING")
            self.ready = False
            return False
        self.ready = True
        log(f"digital: 工作区就绪 {self.tree}（base={self.base}）", "INFO")
        return True

    def _is_worktree(self) -> bool:
        return (self.tree / ".git").exists()

    def _git(self, cwd: Path, *args: str, env: dict | None = None) -> subprocess.CompletedProcess:
        return subprocess.run([self.git, "-C", str(cwd), *args],
                              capture_output=True, text=True, timeout=180,
                              errors="ignore", env=env)

    # ---------------------------------------------------------------- 任务 ----

    def identity_for(self, task: dict) -> dict:
        """任务级 git 身份：task.agent（阿罗娜的任务 → "Arona"）优先。"""
        return resolve_git_identity(self.cfg, task.get("agent"))

    async def prepare(self, task: dict) -> str:
        """为任务准备 cwd：代码任务用 worktree，其它用主仓库（只读）。

        观察类任务直接在主仓库里跑：相对路径（PlanaServer/...）就是用户熟悉
        的那个，也能看到还没有提交的当前改动；沙盒是 read-only，改不了东西。
        代码任务才进 worktree——她改的是"已提交代码的副本"，不会污染主仓库。
        """
        if task.get("kind") == "code" and self.ready:
            return await asyncio.to_thread(self._prepare_code, task)
        cwd = str(self.repo) if (self.repo / ".git").exists() else str(self.home)
        if not (self.repo / ".git").exists():
            self.home.mkdir(parents=True, exist_ok=True)
        task["workspace"] = cwd
        return cwd

    def _prepare_code(self, task: dict) -> str:
        branch = f"digital/{task['id']}"
        task["branch"] = branch
        # 先把 worktree 归位到 base，再切任务分支（顺序很重要：带着改动切分支会失败）
        self._git(self.tree, "reset", "--hard", self.base)
        self._git(self.tree, "clean", "-fd")
        result = self._git(self.tree, "checkout", "-B", branch, self.base)
        if result.returncode != 0:
            log(f"digital: 切任务分支失败：{result.stderr.strip()[:200]}",
                "WARNING")
        task["workspace"] = str(self.tree)
        return str(self.tree)

    async def finalize(self, task: dict) -> dict:
        """代码任务收尾：提交到任务分支并收集 diff（不 push、不 merge）。"""
        if task.get("kind") != "code" or not self.ready:
            return {}
        return await asyncio.to_thread(self._finalize_code, task)

    def _finalize_code(self, task: dict) -> dict:
        branch = task.get("branch") or f"digital/{task['id']}"
        status = self._git(self.tree, "status", "--porcelain")
        if status.returncode != 0:
            return {"error": status.stderr.strip()[:300]}
        if not status.stdout.strip():
            return {"branch": branch, "files": [], "diffstat": "",
                    "commit": "", "patch": "", "note": "没有改动"}
        self._git(self.tree, "add", "-A")
        ident = git_author_env(self.identity_for(task))
        author = ["-c", f"user.name={ident.get('GIT_AUTHOR_NAME', 'Plana')}",
                  "-c", f"user.email={ident.get('GIT_AUTHOR_EMAIL', 'plana@local')}"]
        commit = self._git(self.tree, *author,
                           "commit", "--no-verify", "-m",
                           f"digital: {task.get('title', '')[:80]}")
        diffstat = self._git(self.tree, "diff", "--stat",
                             f"{self.base}...HEAD").stdout.strip()
        files = [line.strip() for line in self._git(
            self.tree, "diff", "--name-only", f"{self.base}...HEAD"
        ).stdout.splitlines() if line.strip()]
        patch = self._git(self.tree, "diff", f"{self.base}...HEAD").stdout
        patch_path = ""
        try:
            self.patch_dir.mkdir(parents=True, exist_ok=True)
            file = self.patch_dir / f"{task['id']}.patch"
            file.write_text(patch, encoding="utf-8")
            patch_path = str(file)
        except OSError:
            pass
        sha = ""
        if commit.returncode == 0:
            sha = self._git(self.tree, "rev-parse", "--short", "HEAD").stdout.strip()
        else:
            log(f"digital: 提交失败：{commit.stderr.strip()[:200]}", "WARNING")
        return {"branch": branch, "files": files, "diffstat": diffstat,
                "commit": sha, "patch": patch_path,
                "error": None if commit.returncode == 0
                else commit.stderr.strip()[:300]}

    async def push_branch(self, task: dict) -> dict:
        """把任务分支推到 GitHub（只在 git_identity 配了 token 时可用）。

        认证走当前角色自己的 PAT（pushurl 改 HTTPS + extraheader，见
        dsh.git_push_env），推的是 origin 上的任务分支，永远不碰 main。
        返回 {"ok", "error"}。
        """
        if task.get("kind") != "code" or not self.ready:
            return {"ok": False, "error": "非代码任务或工作区未就绪"}
        self_ident = self.identity_for(task)
        ident = git_push_env(self_ident,
                             str(self_ident.get("base_repo", "") or self.cfg.get("repo", "")))
        if not ident.get("GIT_CONFIG_VALUE_1"):
            return {"ok": False, "error": "git_identity 未配置 token"}
        branch = task.get("branch") or f"digital/{task['id']}"
        env = dict(os.environ)
        env.update(ident)
        result = await asyncio.to_thread(
            self._git, self.tree, "push", "--force", "origin",
            f"HEAD:refs/heads/{branch}", env=env)
        ok = result.returncode == 0
        if not ok:
            log(f"digital: 推送 {branch} 失败：{(result.stderr or '').strip()[-200:]}",
                "WARNING")
        return {"ok": ok,
                "error": None if ok else (result.stderr or "").strip()[-300:]}

    # ---------------------------------------------------------------- 状态 ----

    def snapshot(self) -> dict:
        """给状态快照的仓库概况（只读、失败不抛）。"""
        data = {"repo": str(self.repo), "workspace": str(self.root),
                "ready": self.ready, "branch": "", "dirty": 0, "worktree": ""}
        try:
            branch = self._git(self.repo, "branch", "--show-current")
            data["branch"] = branch.stdout.strip()
            dirty = self._git(self.repo, "status", "--porcelain")
            data["dirty"] = len([l for l in dirty.stdout.splitlines() if l.strip()])
            if self._is_worktree():
                tree_branch = self._git(self.tree, "branch", "--show-current")
                data["worktree"] = tree_branch.stdout.strip()
        except (OSError, subprocess.SubprocessError):
            pass
        return data


def now_stamp() -> str:
    return time.strftime("%Y-%m-%d %H:%M:%S")
