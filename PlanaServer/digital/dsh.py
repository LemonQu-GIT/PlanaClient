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
import json
import os
import shutil
import subprocess
import time
from pathlib import Path

from relay.log_util import log

CREATE_NO_WINDOW = 0x08000000   # Windows：不要弹出控制台窗口

# 子进程继承这些变量会把数字身体串到"父会话/父 profile"里，必须清掉
_ENV_STRIP = ("DSH_SESSION_ID", "DSH_PROFILE", "DSH_PROFILE_DIR",
              "DSH_WEB_URL", "DSH_SHELL")

# 常见安装位置（本机实测是第一项；换机器时只要配置里写了就不走这里）
_INSTALL_CANDIDATES = (
    Path(r"D:\Program Files\DeepseekHarness"),
    Path(r"C:\Program Files\DeepseekHarness"),
    Path(os.environ.get("LOCALAPPDATA", "")) / "Programs" / "DeepseekHarness",
)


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

    def _env(self, permission: str) -> dict:
        env = dict(os.environ)
        for key in _ENV_STRIP:
            env.pop(key, None)
        env["DSH_PERMISSION_MODE"] = str(permission)
        if self.exe:
            # 只有直接调 exe 时才需要；走 dsh.cmd 的话它自己会设
            env["ELECTRON_RUN_AS_NODE"] = "1"
        return env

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
                env=self._env(task.get("permission", "read-only")),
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
                result["usage"]["input"] += int(usage.get("inputTokens", 0) or 0)
                result["usage"]["output"] += int(usage.get("outputTokens", 0) or 0)
                result["usage"]["total"] += int(usage.get("totalTokens", 0) or 0)
            reason = event.get("reason")
            if event.get("phase") == "turn_end" and isinstance(reason, dict) \
                    and reason.get("kind") == "error":
                error = reason.get("error") or {}
                result["error"] = str(error.get("message") or "dsh 执行失败")
