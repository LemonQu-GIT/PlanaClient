"""一键运行：子进程管理（启动 / 停止 / 日志环形缓冲）。

每个进程规格用"函数解析当前配置后给出命令行"：GPT-SoVITS 的 home、
各 API 端口都从 configs/config.json 读（launcher 不 import relay 包，
保持零第三方依赖——直接用 json 读文件）。
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import threading
import time
from collections import deque
from pathlib import Path

from launcher.tasks import (
    SERVER_DIR, ROOT_DIR, VENV_PYTHON, godot_executable,
)

CONFIG_PATH = SERVER_DIR / "configs" / "config.json"
_DESKTOP_DIR = ROOT_DIR / "PlanaDesktop"

# 子进程输出里的 ANSI：SGR 换出颜色段，其它 CSI/OSC/控制字符丢掉
_ANSI_TOKEN = re.compile(
    r"\x1b\[[0-9;:]*m"                       # SGR
    r"|\x1b\[[0-9;?]*[A-Za-z]"               # 其它 CSI（光标等）
    r"|\x1b\][^\x07]*(?:\x07|\x1b\\)"        # OSC
    r"|[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")


def _sgr_state_prefix(fg: str | None, bg: str | None,
                      bold: bool, dim: bool) -> str:
    parts = []
    if bold:
        parts.append("1")
    if dim:
        parts.append("2")
    if fg:
        parts.append(fg)
    if bg:
        parts.append(bg)
    return "\x1b[" + ";".join(parts) + "m" if parts else ""


def parse_colored_line(text: str) -> list[tuple[str, str]]:
    """把一行带 ANSI 的日志切成 [(文本, SGR 前缀)]。

    rich 日志是 green/red/yellow/#ffab70 这类样式（含 256 色与真彩色），
    这里只保留前景/背景/粗体/暗淡，得到可以直接交给画布的颜色前缀；
    其它转义与控制字符剔除。tqdm 那种用 \\r 原地刷新的行只保留最后一版。
    """
    text = text.replace("\t", "    ")
    text = text.rstrip("\r\n")
    if "\r" in text:                          # 残留的原地刷新（tqdm）只留最后一版
        text = text.split("\r")[-1]
    segments: list[tuple[str, str]] = []
    fg: str | None = None
    bg: str | None = None
    bold = dim = False
    position = 0

    def push(chunk: str) -> None:
        if chunk:
            segments.append((chunk, _sgr_state_prefix(fg, bg, bold, dim)))

    for match in _ANSI_TOKEN.finditer(text):
        push(text[position:match.start()])
        position = match.end()
        token = match.group(0)
        if not token.startswith("\x1b["):
            continue                          # 控制字符等直接丢弃
        if not token.endswith("m"):
            continue                          # 非 SGR 的 CSI（光标/清屏）
        params = [part for part in token[2:-1].split(";") if part != ""]
        codes = [int(part) if part.isdigit() else 0 for part in params]
        if not codes:
            codes = [0]
        index = 0
        while index < len(codes):
            code = codes[index]
            if code == 0:
                fg = bg = None
                bold = dim = False
            elif code == 1:
                bold = True
            elif code == 2:
                dim = True
            elif code == 22:
                bold = dim = False
            elif 30 <= code <= 37 or 90 <= code <= 97:
                fg = str(code)
            elif code == 39:
                fg = None
            elif 40 <= code <= 47 or 100 <= code <= 107:
                bg = str(code)
            elif code == 49:
                bg = None
            elif code in (38, 48) and index + 1 < len(codes):
                kind = codes[index + 1]
                target = "fg" if code == 38 else "bg"
                if kind == 5 and index + 2 < len(codes):
                    value = f"{code};5;{codes[index + 2]}"
                    index += 2
                elif kind == 2 and index + 4 < len(codes):
                    value = f"{code};2;{codes[index + 2]};{codes[index + 3]};{codes[index + 4]}"
                    index += 4
                else:
                    value = None
                if value:
                    if target == "fg":
                        fg = value
                    else:
                        bg = value
            index += 1
    push(text[position:])
    return segments


def _load_config() -> dict:
    try:
        return json.loads(CONFIG_PATH.read_text("utf-8"))
    except (OSError, ValueError):
        return {}


def _resolve(base: Path, value, default: str = "") -> Path | None:
    """配置路径 -> 绝对路径（相对 base 解析；空值用 default）。"""
    text = str(value or "").strip() or default
    if not text:
        return None
    path = Path(text).expanduser()
    return path if path.is_absolute() else base / path


def _child_env() -> dict:
    env = os.environ.copy()
    env.setdefault("PYTHONIOENCODING", "utf-8")
    # 管道不是 tty：强制让 rich / tqdm / colorama 仍然输出 ANSI 颜色，
    # 否则子进程日志在日志面板里全是黑白（原始终端里是有颜色的）
    env["FORCE_COLOR"] = "1"
    env["CLICOLOR_FORCE"] = "1"
    env["PY_COLORS"] = "1"
    env["TERM"] = "xterm-256color"
    # 项目的 log_util 认这个开关：管道下也输出 ANSI（rich 的 Windows legacy 判断）
    env["PLANA_LOG_COLORS"] = "1"
    # rich 按 COLUMNS 折行：给宽一点，避免 80 列硬折，面板自己裁剪
    env["COLUMNS"] = "220"
    env["UV_CACHE_DIR"] = str(SERVER_DIR / "state" / "cache" / "uv")
    env["UV_PYTHON_INSTALL_DIR"] = str(SERVER_DIR / "state" / "cache" / "uv-python")
    env["UV_LINK_MODE"] = "copy"
    return env


class ProcessSpec:
    """一个可启动的进程：key + 显示名 + 解析命令行（None = 当前不可启动）。"""

    def __init__(self, key: str, title: str, note: str,
                 build, start_order: int = 99):
        self.key = key
        self.title = title
        self.note = note
        self.build = build          # () -> (argv, cwd) | (None, reason)
        self.start_order = start_order


def _build_tts(config: dict):
    tts = config.get("tts") or {}
    home = _resolve(SERVER_DIR, tts.get("home"), "")
    if home is None or not home.is_dir():
        return None, "GPT-SoVITS 仓库未就位（config tts.home）"
    runtime = home / "runtime" / "python.exe"
    if not runtime.is_file():
        return None, f"缺 runtime/python.exe：{home}"
    api = str(tts.get("api") or "http://127.0.0.1:9880")
    host = "127.0.0.1"
    port = 9880
    try:
        from urllib.parse import urlsplit
        parts = urlsplit(api)
        host = parts.hostname or host
        port = parts.port or port
    except ValueError:
        pass
    argv = [str(runtime), "api_v2.py", "-a", host, "-p", str(port),
            "-c", "GPT_SoVITS/configs/tts_infer.yaml"]
    return argv, home


def _build_server(config: dict):
    if not VENV_PYTHON.is_file():
        return None, "Python 环境未安装（先在安装页装依赖）"
    return [str(VENV_PYTHON), "server.py"], SERVER_DIR


def _build_script(name: str):
    def build(config: dict):
        if not VENV_PYTHON.is_file():
            return None, "Python 环境未安装（先在安装页装依赖）"
        return [str(VENV_PYTHON), name], SERVER_DIR
    return build


def _build_ardy(config: dict):
    ardy_home = _resolve(SERVER_DIR, (config.get("ardy") or {}).get("home"),
                         "third_party/ardy")
    if ardy_home is None or not (ardy_home / "ardy").is_dir():
        return None, "ARDY 仓库未就位（config ardy.home）"
    return _build_script("ardy_api_server.py")(config)


def _build_godot(config: dict):
    exe = godot_executable()
    if not exe.is_file():
        return None, "Godot 引擎未安装（先在安装页下载）"
    argv = [str(exe), "--path", str(SERVER_DIR / "godot_ar")]
    # 与 run_godot.py 相同的 AR 多模型参数（config ar 段 -> user args）
    ar = config.get("ar") or {}
    models = list(ar.get("models") or ["plana"])
    argv += ["--", f"--models={','.join(models)}"]
    argv.append(f"--primary={ar.get('primary') or models[0]}")
    homes = []
    for mid, pos in (ar.get("positions") or {}).items():
        if mid in models:
            homes.append(f"{mid}:{float(pos.get('x', 0))},"
                         f"{float(pos.get('z', 0))},{float(pos.get('yaw_deg', 0))}")
    if homes:
        argv.append("--homes=" + ";".join(homes))
    return argv, SERVER_DIR


def _build_desktop(config: dict):
    if not VENV_PYTHON.is_file():
        return None, "Python 环境未安装（先在安装页装依赖）"
    if not (_DESKTOP_DIR / "desktop.py").is_file():
        return None, "找不到 PlanaDesktop/desktop.py"
    return [str(VENV_PYTHON), str(_DESKTOP_DIR / "desktop.py")], _DESKTOP_DIR


def build_specs(config: dict | None = None) -> list[ProcessSpec]:
    """按当前配置生成进程清单（build() 无参，配置在这里捕获）。"""
    cfg = config if config is not None else _load_config()

    def make(key, title, note, builder, order):
        return ProcessSpec(key, title, note, lambda: builder(cfg), order)

    # 启动顺序：先 TTS（README 约定 server 之前起），再主服务端，其余并行无依赖
    return [
        make("tts", "GPT-SoVITS 语音合成", "api_v2（:9880）", _build_tts, 0),
        make("server", "主服务端", "server.py 统一中继 + AI 主循环（:8765）",
             _build_server, 1),
        make("asr", "ASR 语音识别", "Qwen3-ASR API（:8768）",
             _build_script("asr_api.py"), 2),
        make("hand", "手部检测 API", "MediaPipe 关键点（:8767）",
             _build_script("hand_tracker.py"), 3),
        make("yolo", "YOLO 检测 API", "世界记忆的眼睛（:8769）",
             _build_script("yolo_api.py"), 4),
        make("ardy", "ardy 动作生成", "NVIDIA ARDY 实时动作（:8766）",
             _build_ardy, 5),
        make("godot", "Godot 渲染端", "AR 场景窗口",
             _build_godot, 6),
        make("desktop", "PlanaDesktop 桌面窗", "聊天 / 状态面板",
             _build_desktop, 7),
    ]


class ManagedProcess:
    """一个被管理的子进程：状态 + 环形日志缓冲（读线程逐行喂）。"""

    def __init__(self, spec: ProcessSpec):
        self.spec = spec
        self.process: subprocess.Popen | None = None
        self.status = "stopped"        # stopped/starting/running/exited/failed
        self.exit_code: int | None = None
        self.reason = ""               # 不可启动的原因
        self.started_at = 0.0
        # (时间戳, [(文本, SGR 颜色前缀)])；颜色在 append_log 里解析好
        self.lines: deque[tuple[str, list[tuple[str, str]]]] = deque(maxlen=4000)
        self._version = 0              # 日志行数计数（UI 判断有无新行）

    @property
    def version(self) -> int:
        return self._version

    def available(self) -> bool:
        argv, _reason = self.spec.build()
        return argv is not None

    def append_log(self, text: str) -> None:
        segments = parse_colored_line(text)
        if segments:
            self.lines.append((time.strftime("%H:%M:%S"), segments))
            self._version += 1


class ProcessManager:
    def __init__(self):
        self.config = _load_config()
        self.specs = build_specs(self.config)
        self.procs: dict[str, ManagedProcess] = {
            spec.key: ManagedProcess(spec) for spec in self.specs}
        # 停止"纪元"：stop_all() 递增；start_selected 批次发现纪元变了就中止，
        # 避免"用户已停止/退出，后台线程 1 秒后又把剩下的进程拉起来"。
        self._epoch = 0

    def refresh_config(self) -> None:
        self.config = _load_config()
        self.specs = build_specs(self.config)
        for spec in self.specs:
            if spec.key not in self.procs:
                self.procs[spec.key] = ManagedProcess(spec)
            else:
                self.procs[spec.key].spec = spec

    # ------------------------------------------------------------ 启停 ----

    def start(self, key: str) -> bool:
        proc = self.procs.get(key)
        if proc is None or proc.status in ("starting", "running"):
            return False
        argv, info = proc.spec.build()
        if argv is None:
            proc.reason = info
            proc.append_log(f"[启动器] 无法启动：{info}")
            return False
        proc.reason = ""
        proc.status = "starting"
        proc.append_log(f"[启动器] 启动：{proc.spec.title}")
        try:
            process = subprocess.Popen(
                argv, cwd=str(info), env=_child_env(),
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                text=True, encoding="utf-8", errors="replace", bufsize=1)
        except OSError as error:
            proc.status = "failed"
            proc.append_log(f"[启动器] 启动失败：{error}")
            return False
        proc.process = process
        proc.started_at = time.monotonic()
        threading.Thread(target=self._reader, args=(proc,), daemon=True,
                         name=f"log-{key}").start()
        return True

    def _reader(self, proc: ManagedProcess) -> None:
        process = proc.process
        assert process is not None and process.stdout is not None
        proc.status = "running"
        try:
            for line in process.stdout:
                proc.append_log(line)
            code = process.wait()
        except (OSError, ValueError):
            code = process.wait() if process.poll() is not None else -1
        if proc.status == "stopping":
            proc.status = "stopped"
            proc.append_log("[启动器] 已停止")
        elif code == 0:
            proc.status = "exited"
            proc.append_log("[启动器] 进程退出（code=0）")
        else:
            proc.status = "failed"
            proc.exit_code = code
            proc.append_log(f"[启动器] 进程异常退出（code={code}）")

    def stop(self, key: str) -> bool:
        proc = self.procs.get(key)
        if proc is None or proc.process is None or proc.process.poll() is not None:
            return False
        proc.status = "stopping"
        proc.append_log("[启动器] 正在停止...")
        try:
            subprocess.run(["taskkill", "/PID", str(proc.process.pid), "/T", "/F"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=10)
        except (OSError, subprocess.TimeoutExpired):
            try:
                proc.process.kill()
            except OSError:
                pass
        return True

    def stop_all(self) -> None:
        self._epoch += 1                     # 中止还没拉起的启动批次
        for key in list(self.procs):
            self.stop(key)
        deadline = time.monotonic() + 5
        for proc in self.procs.values():
            while proc.process is not None and proc.process.poll() is None \
                    and time.monotonic() < deadline:
                time.sleep(0.05)

    def start_selected(self, keys: list[str]) -> None:
        """按 start_order 依次启动（间隔 1s，让中继先就绪）。"""
        epoch = self._epoch
        ordered = sorted(keys, key=lambda k: next(
            (s.start_order for s in self.specs if s.key == k), 99))
        for index, key in enumerate(ordered):
            if epoch != self._epoch:         # 期间被 stop_all 取消
                return
            self.start(key)
            if index + 1 < len(ordered):
                time.sleep(1.0)

    def alive(self, key: str) -> bool:
        proc = self.procs.get(key)
        return bool(proc and proc.process and proc.process.poll() is None)
