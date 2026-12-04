"""数字身体的执行内核：把 `dsh --profile headless --json` 当子进程跑。

为什么要"外包"而不是自己写 agent：dsh 已经是带工具、带会话、带沙盒、带
权限模型的完整 agent，而且它吐的 NDJSON 事件（session/status/thinking/text/
tool_call/tool_result/final）刚好就是界面需要的东西。我们只负责：

  - 找到 CLI（应用自带，不在 PATH 里）；没有就优雅降级为"数字身体未就绪"；
  - 用干净的环境变量启动（清掉父进程的 DSH_SESSION_ID 等，防止串会话）；
  - 按任务类型设置 DSH_PERMISSION_MODE（见 digital/guard.py）；
  - 逐行解析事件、报给上层、处理总超时/空闲超时/取消；
  - 汇总 token usage 与最终答复。

登录：headless 默认要 DEEPSEEK_API_KEY；digital/dsh_profile.yml 里打开了
credentials/authorization/deepseek-account 三个插件，复用桌面端已登录的账号。
"""
import asyncio
import base64
import json
import os
import shutil
import subprocess
import time
from pathlib import Path

from relay.config_util import resolve_config_path
from relay.log_util import log

CREATE_NO_WINDOW = 0x08000000   # Windows：不要弹出控制台窗口

# 子进程继承这些变量会把数字身体串到"父会话/父 profile"里，必须清掉
_ENV_STRIP = ("DSH_SESSION_ID", "DSH_PROFILE", "DSH_PROFILE_DIR",
              "DSH_WEB_URL", "DSH_SHELL")

def _install_candidates() -> tuple[Path, ...]:
    """默认安装位置：先认环境变量 DSH_HOME（安装目录），再看各 Program Files。"""
    roots = [os.environ.get("DSH_HOME", "")]
    for variable in ("ProgramW6432", "ProgramFiles", "ProgramFiles(x86)"):
        value = os.environ.get(variable, "")
        if value:
            roots.append(os.path.join(value, "DeepseekHarness"))
    local = os.environ.get("LOCALAPPDATA", "")
    if local:
        roots.append(os.path.join(local, "Programs", "DeepseekHarness"))
    candidates = []
    for root in roots:
        path = Path(root)
        if root and path not in candidates:
            candidates.append(path)
    return tuple(candidates)


_INSTALL_CANDIDATES = _install_candidates()


def resolve_git_identity(cfg: dict, agent: str | None = None) -> dict:
    """从 digital 配置段取 git 身份；agent 可覆盖"当前身体"（任务级）。

    git_identity 支持两种写法（configs/config.json 的 digital 段）：
      - 按角色分组（多角色共存，普拉娜/阿罗娜各一份）：
        "agent": "Plana",
        "git_identity": {"Plana": {...}, "Arona": {...}}
      - 旧扁平写法（只有一份身份时）：
        "git_identity": {"name": ..., "email": ..., "token": ...}

    agent 优先级：显式参数（任务自带的 agent，阿罗娜的任务就传 "Arona"）>
    digital.agent > "Plana"。分组不存在返回空 dict（= 不注入身份）。
    """
    ident = (cfg or {}).get("git_identity")
    if not isinstance(ident, dict):
        return {}
    if "name" in ident or "email" in ident:   # 旧扁平写法，直接就是身份
        return ident
    name = str(agent or "").strip() \
        or str((cfg or {}).get("agent", "") or "Plana").strip() or "Plana"
    group = ident.get(name)
    if group is None:
        # 也接受 GitHub 登录名（AronaBlueArchive）——任务书里写的是账号名，
        # 配置里的分组键是角色名（Arona），两种叫法都该能取到同一身份。
        for key, value in ident.items():
            if isinstance(value, dict) and str(
                    value.get("name", "")).strip().lower() == name.lower():
                group = value
                break
    return group if isinstance(group, dict) else {}


def git_author_env(ident: dict) -> dict:
    """只注入 commit 归属（GIT_AUTHOR/COMMITTER_*），不碰 push。

    dsh 的工具 shell 里只应该"能提交、不能推送"：推送统一由父进程的
    workspace.push_branch 做。否则 `remote.origin.pushurl` 会被继承到角色
    操作的所有仓库上——比如在自己的主页仓库里 git push，会被改写成推老师
    的主仓库（2026-10-24 阿罗娜主页事故的第二个隐患）。
    """
    name = str((ident or {}).get("name", "") or "").strip()
    email = str((ident or {}).get("email", "") or "").strip()
    if not (name and email):
        return {}
    return {
        "GIT_AUTHOR_NAME": name,
        "GIT_COMMITTER_NAME": name,
        "GIT_AUTHOR_EMAIL": email,
        "GIT_COMMITTER_EMAIL": email,
    }


def git_push_env(ident: dict, repo: str | None = None) -> dict:
    """commit 归属 + 对指定仓库的 HTTPS token 认证（不强制 pushurl）。

    repo 缺省 = ident.base_repo。只用于父进程里真正要推送的那一次 git 调用；
    让调用方显式选择目标，避免把别的仓库的 push 改写到老师主仓库。
    """
    env = dict(git_author_env(ident))
    token = str((ident or {}).get("token", "") or "").strip()
    repo = str(repo or (ident or {}).get("base_repo", "") or "").strip()
    if not (env and token and repo):
        return env
    basic = base64.b64encode(f"x-access-token:{token}".encode()).decode()
    env["GIT_CONFIG_COUNT"] = "2"
    env["GIT_CONFIG_KEY_0"] = "remote.origin.pushurl"
    env["GIT_CONFIG_VALUE_0"] = f"https://github.com/{repo}.git"
    env["GIT_CONFIG_KEY_1"] = "http.https://github.com/.extraheader"
    env["GIT_CONFIG_VALUE_1"] = f"AUTHORIZATION: basic {basic}"
    return env


def git_identity_env(ident: dict) -> dict:
    """完整身份（commit + push 到 base_repo + token 变量）。

    历史接口：workspace.push_branch / 测试用。dsh 子进程现在只用
    git_author_env（见 DshRunner._apply_git_identity）。
    """
    env = git_push_env(ident)
    token = str((ident or {}).get("token", "") or "").strip()
    if token and env:
        env["DIGITAL_GITHUB_TOKEN"] = token
    return env


class DshRunner:
    def __init__(self, cfg: dict):
        self.cfg = cfg
        self.profile = str(cfg.get("profile", "headless"))
        patch = Path(str(cfg.get("patch", "digital/dsh_profile.yml")))
        if not patch.is_absolute():
            patch = Path(__file__).resolve().parent.parent / patch
        self.patch = patch
        self.exe = ""
        self.cli_js = ""
        self.command = ""
        self.reason = ""
        self.version = ""
        self._resolve()

    # ---------------------------------------------------------------- 定位 ----

    def _resolve(self) -> None:
        """三种启动方式，按优先级：显式 exe+cli.js > PATH 里的 dsh > 默认安装位置。"""
        exe = str(self.cfg.get("dsh_exe", "") or "")
        cli = str(self.cfg.get("dsh_cli_js", "") or "")
        if exe and cli and self._usable(exe, cli):
            self.exe, self.cli_js = exe, cli
            return
        found = shutil.which("dsh")
        if found:
            self.command = found
            return
        for base in _INSTALL_CANDIDATES:
            try:
                candidate_exe = base / "DeepSeek Harness.exe"
                candidate_cli = (base / "resources" / "app.asar" / "dsh" /
                                 "node_modules" / "@deepseek-ai" /
                                 "dsh-desktop-host" / "lib" / "cli.js")
                if self._usable(str(candidate_exe), str(candidate_cli)):
                    self.exe, self.cli_js = str(candidate_exe), str(candidate_cli)
                    return
            except OSError:
                continue
        self.reason = "找不到 dsh（配置 digital.dsh_exe/dsh_cli_js，或安装 DeepSeek Harness）"

    @staticmethod
    def _usable(exe: str, cli: str) -> bool:
        """exe 必须真实存在；cli.js 可能在 app.asar 内部（不是普通文件）。

        Electron 的 `ELECTRON_RUN_AS_NODE` 模式会接管 fs，能直接读 asar 里的
        路径，所以这里只要求：要么 cli 是普通文件，要么它所在的 .asar 存在。
        """
        try:
            if not Path(exe).is_file():
                return False
            if Path(cli).is_file():
                return True
            marker = cli.lower().find(".asar")
            if marker < 0:
                return False
            archive = Path(cli[:marker + len(".asar")])
            return archive.is_file()
        except OSError:
            return False

    def available(self) -> bool:
        return bool((self.exe and self.cli_js) or self.command)

    def _prefix(self) -> list[str]:
        if self.exe and self.cli_js:
            # 直接调 Electron 可执行文件（ELECTRON_RUN_AS_NODE=1 让它当 Node 用）
            return [self.exe, "--expose-internals", self.cli_js]
        return [self.command]

    # ---------------------------------------------------------------- 启动 ----

    def _env(self, permission: str, agent: str | None = None) -> dict:
        env = dict(os.environ)
        for key in _ENV_STRIP:
            env.pop(key, None)
        env["DSH_PERMISSION_MODE"] = str(permission)
        # dsh 的工具 shell 会把名字里含 TOKEN/SECRET 的环境变量过滤掉（实测
        # DIGITAL_GITHUB_TOKEN 在子进程里读不到），所以身份要再给一个不含敏感
        # 词的名字：github_tool.py 用 DIGITAL_AGENT 去 config 里取对应 token。
        env["DIGITAL_AGENT"] = str(
            agent or (self.cfg.get("agent") or "Plana")).strip() or "Plana"
        # 工作副本（worktree）里的代码可能是旧的；把主仓库与工具绝对路径给出去，
        # github_tool 也靠 DIGITAL_REPO 找到主仓库的 configs/config.json。
        # repo 配置允许相对路径（相对 PlanaServer），这里一律转成绝对路径。
        repo = resolve_config_path(self.cfg.get("repo"), "..")
        if repo is not None:
            repo = str(repo)
            env["DIGITAL_REPO"] = repo
            env["DIGITAL_TOOL"] = str(
                Path(repo) / "PlanaServer" / "digital" / "github_tool.py")
        if self.exe:
            # 只有直接调 exe 时才需要；走 dsh.cmd 的话它自己会设
            env["ELECTRON_RUN_AS_NODE"] = "1"
        self._apply_git_identity(env, agent)
        return env

    def _apply_git_identity(self, env: dict, agent: str | None = None) -> None:
        """把当前角色的 commit 归属注入子进程环境（configs 里没填就不动）。

        agent = 任务发起的角色（阿罗娜的任务 → "Arona"），缺省跟 digital.agent。
        **只注入作者身份，不注入 pushurl/token**：dsh 里的 git 只提交，不推送；
        推送由父进程 workspace.push_branch 用 git_push_env 做，目标仓库明确。
        """
        env.update(git_author_env(resolve_git_identity(self.cfg, agent)))

    def argv(self, task: dict) -> list[str]:
        argv = [*self._prefix(), "--profile", self.profile,
                "--patch", str(self.patch), "--json"]
        if task.get("mode") == "continue" and task.get("session_id"):
            argv += ["--session-id", str(task["session_id"])]
        argv.append(str(task.get("full_prompt") or task.get("prompt", "")))
        return argv

    async def probe(self) -> str:
        """启动自检：跑一次 --version，成功返回版本号（失败返回空串）。"""
        if not self.available():
            return ""
        try:
            proc = await asyncio.create_subprocess_exec(
                *self._prefix(), "--version",
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.DEVNULL,
                creationflags=CREATE_NO_WINDOW, env=self._env("read-only"))
            stdout, _ = await asyncio.wait_for(proc.communicate(), timeout=30)
        except (OSError, asyncio.TimeoutError, ValueError) as error:
            log(f"digital: dsh 自检失败：{error}", "WARNING", save=False)
            return ""
        text = stdout.decode("utf-8", "replace").strip().splitlines()
        self.version = text[0].strip() if text else ""
        return self.version

    async def run(self, task: dict, on_event, *,
                  total_timeout: float = 900.0,
                  idle_timeout: float = 180.0) -> dict:
        """跑一个任务。on_event(task, event:dict) 在读到每个事件时调用。

        返回 {"ok","final","error","usage","session_id","exit_code",
              "timed_out","idle_timed_out","stderr"}。
        """
        if not self.available():
            return {"ok": False, "final": "", "error": self.reason,
                    "usage": {}, "session_id": task.get("session_id", ""),
                    "exit_code": None, "timed_out": False,
                    "idle_timed_out": False, "stderr": ""}

        argv = self.argv(task)
        try:
            proc = await asyncio.create_subprocess_exec(
                *argv, cwd=str(task.get("workspace") or None),
                env=self._env(task.get("permission", "read-only"),
                              task.get("agent")),
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                creationflags=CREATE_NO_WINDOW)
        except OSError as error:
            return {"ok": False, "final": "", "error": f"启动 dsh 失败：{error}",
                    "usage": {}, "session_id": "", "exit_code": None,
                    "timed_out": False, "idle_timed_out": False, "stderr": ""}

        stderr_lines: list[str] = []
        stderr_task = asyncio.create_task(
            self._drain(proc.stderr, stderr_lines))
        result = {"ok": False, "final": "", "error": "",
                  "usage": {"input": 0, "output": 0, "total": 0},
                  "session_id": task.get("session_id", ""),
                  "exit_code": None, "timed_out": False,
                  "idle_timed_out": False, "stderr": ""}
        deadline = time.monotonic() + max(30.0, total_timeout)
        last_event = time.monotonic()

        try:
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    result["timed_out"] = True
                    break
                wait_idle = max(0.5, idle_timeout) if idle_timeout else remaining
                try:
                    raw = await asyncio.wait_for(
                        proc.stdout.readline(), timeout=min(remaining, wait_idle))
                except asyncio.TimeoutError:
                    if time.monotonic() - last_event >= idle_timeout:
                        result["idle_timed_out"] = True
                        break
                    continue
                if not raw:
                    break
                last_event = time.monotonic()
                line = raw.decode("utf-8", "replace").strip()
                if not line:
                    continue
                try:
                    event = json.loads(line)
                except ValueError:
                    event = {"type": "raw", "text": line}
                if isinstance(event, dict):
                    self._absorb(result, event)
                    try:
                        on_event(task, event)
                    except Exception as error:   # 上层回调出错不能拖垮任务
                        log(f"digital: 事件回调异常 {error}", "WARNING", save=False)
        finally:
            if result["timed_out"] or result["idle_timed_out"]:
                self._kill(proc)
            try:
                result["exit_code"] = await asyncio.wait_for(proc.wait(), 15)
            except asyncio.TimeoutError:
                self._kill(proc)
                result["exit_code"] = -1
            await stderr_task
            result["stderr"] = "\n".join(stderr_lines[-20:])[-4000:]

        if result["timed_out"]:
            result["error"] = f"任务超过总时限 {total_timeout:.0f}s，已终止"
        elif result["idle_timed_out"]:
            result["error"] = f"任务 {idle_timeout:.0f}s 没有新事件，疑似卡死，已终止"
        elif result["exit_code"] not in (0, None) and not result["final"]:
            tail = (result["stderr"] or "").splitlines()
            detail = tail[-1][:300] if tail else ""
            result["error"] = f"dsh 退出码 {result['exit_code']}：{detail}"
        result["ok"] = bool(result["final"]) and not result["error"]
        return result

    # ---------------------------------------------------------------- 细节 ----

    @staticmethod
    def _kill(proc) -> None:
        try:
            proc.kill()
        except (ProcessLookupError, OSError):
            pass

    @staticmethod
    async def _drain(stream, lines: list[str]) -> None:
        """排空 stderr（不排会写满管道把子进程卡住）；只留尾部若干行。"""
        if stream is None:
            return
        while True:
            raw = await stream.readline()
            if not raw:
                return
            text = raw.decode("utf-8", "replace").strip()
            if text:
                lines.append(text)

    @staticmethod
    def _absorb_usage(result: dict, usage: dict) -> None:
        """把 step_end.usage 合并进 result["usage"]。

        dsh 的 usage 是**会话累计值**（totalTokens 单调递增），所以取最大值；
        如果遇到按步给增量的 dsh 版本（数值回落），再累加兜底。
        """
        total = max(0, int(usage.get("totalTokens", 0) or 0))
        prompt = max(0, int(usage.get("inputTokens", 0) or 0))
        completion = max(0, int(usage.get("outputTokens", 0) or 0))
        current = result["usage"]
        if total >= current["total"]:
            current["input"] = max(current["input"], prompt)
            current["output"] = max(current["output"], completion)
            current["total"] = total
        else:
            current["input"] += prompt
            current["output"] += completion
            current["total"] += total

    @staticmethod
    def _absorb(result: dict, event: dict) -> None:
        """从事件里汇总会话 ID / 最终答复 / token 用量。"""
        kind = event.get("type")
        if kind == "session" and event.get("sessionId"):
            result["session_id"] = str(event["sessionId"])
        elif kind == "final":
            result["final"] = str(event.get("text", ""))
        elif kind == "status":
            usage = event.get("usage")
            if isinstance(usage, dict):
                DshRunner._absorb_usage(result, usage)
            reason = event.get("reason")
            if event.get("phase") == "turn_end" and isinstance(reason, dict) \
                    and reason.get("kind") == "error":
                error = reason.get("error") or {}
                result["error"] = str(error.get("message") or "dsh 执行失败")
