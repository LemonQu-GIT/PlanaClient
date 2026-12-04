"""一键安装：依赖/引擎/模型的检测与安装任务。

每个 InstallItem 只做两件事：
  check()   -> (installed, detail)：已安装的项在界面上置灰（仍可勾选重装）；
  install() -> 通过 ctx 汇报进度与日志（后台线程里跑，界面只读快照）。

下载源（国内可直连，已在实现时逐个探测）：
  uv / pip 包    https://pypi.tuna.tsinghua.edu.cn/simple（pyproject.toml 已设为默认索引）
  Godot 引擎     https://github.com/godotengine/godot-builds/releases
  Qwen3-ASR      https://www.modelscope.cn（文件列表 API + 分片下载，带 sha256）
  MediaPipe .task https://storage.googleapis.com/mediapipe-models/...
  yolo26l.pt     https://github.com/ultralytics/assets/releases（v8.4.0）
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import time
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path

SERVER_DIR = Path(__file__).resolve().parent.parent          # PlanaServer/
ROOT_DIR = SERVER_DIR.parent                                 # 仓库根
ENGINE_DIR = SERVER_DIR / "engine"
MODELS_DIR = SERVER_DIR / "models"
VENV_DIR = SERVER_DIR / ".venv"
VENV_PYTHON = VENV_DIR / "Scripts" / "python.exe"
GODOT_BIN_DIR = SERVER_DIR / "godot_ar" / "bin"
CLOTH_DIR = SERVER_DIR / "cloth_ext"
JPEG_DIR = SERVER_DIR / "jpeg_ext"
CACHE_DIR = SERVER_DIR / "state" / "cache"

TUNA = "https://pypi.tuna.tsinghua.edu.cn/simple"
GODOT_VERSION = "4.7.2-stable"
GODOT_ZIP_URL = (f"https://github.com/godotengine/godot-builds/releases/"
                 f"download/{GODOT_VERSION}/Godot_v{GODOT_VERSION}_win64.exe.zip")
GODOT_EXE = ENGINE_DIR / f"Godot_v{GODOT_VERSION}_win64.exe"
ASR_REPO = "Qwen/Qwen3-ASR-0.6B"
ASR_DIR = MODELS_DIR / "Qwen3-ASR-0.6B"
MEDIAPIPE_URLS = {
    "hand_landmarker.task": ("https://storage.googleapis.com/mediapipe-models/"
                             "hand_landmarker/hand_landmarker/float16/1/"
                             "hand_landmarker.task"),
    "pose_landmarker_full.task": ("https://storage.googleapis.com/mediapipe-models/"
                                  "pose_landmarker/pose_landmarker_full/float16/1/"
                                  "pose_landmarker_full.task"),
}
YOLO_URL = ("https://github.com/ultralytics/assets/releases/download/"
            "v8.4.0/yolo26l.pt")

# torch/torchvision 的 CUDA 轮子在官方索引上只有 ~250KB/s（国内实测，2.6GB
# 要下几个小时）；阿里云的同版本镜像单线程 15MB/s。这里从镜像预取锁定的
# 两个 wheel，再用 uv pip --no-deps 装进 venv，最后 uv sync 补齐依赖。
TORCH_MIRROR = "https://mirrors.aliyun.com/pytorch-wheels/cu126"
TORCH_WHEEL_DIR = CACHE_DIR / "torch-wheels"

# uv sync 的公共环境：缓存与 Python 安装目录都压到仓库盘（不占 C 盘）
def _uv_env() -> dict:
    env = dict(os.environ)
    env["UV_CACHE_DIR"] = str(CACHE_DIR / "uv")
    env["UV_PYTHON_INSTALL_DIR"] = str(CACHE_DIR / "uv-python")
    env["UV_LINK_MODE"] = "copy"
    env["UV_HTTP_TIMEOUT"] = "120"
    return env


class TaskCancelled(Exception):
    """安装被用户取消。"""


class TaskContext:
    """安装任务的汇报通道（运行在后台线程，UI 读它的公开字段）。"""

    def __init__(self, title: str):
        self.title = title
        self.lines: list[tuple[str, str]] = []       # (text, style) 日志
        self.ratio = -1.0                            # -1 = 不确定（转圈）
        self.note = ""
        self.state = "pending"                       # pending/running/ok/fail
        self.cancelled = False
        self.started = time.monotonic()

    # -- 供安装函数调用 ------------------------------------------------------
    def log(self, text: str, style: str = "text") -> None:
        self.lines.append((text, style))
        del self.lines[:-120]                        # 只保留最近 120 行

    def progress(self, ratio: float, note: str = "") -> None:
        self.ratio = max(-1.0, min(1.0, ratio))
        if note:
            self.note = note

    def check_cancel(self) -> None:
        if self.cancelled:
            raise TaskCancelled()


# ---------------------------------------------------------------- 子进程 ----

def run_stream(ctx: TaskContext, args: list[str], cwd: Path | None = None,
               env: dict | None = None, label: str = "") -> int:
    """跑子进程，输出逐行进日志；返回退出码。取消时杀进程。"""
    ctx.log(f"$ {subprocess.list2cmdline(args)}", "dim")
    try:
        process = subprocess.Popen(
            args, cwd=str(cwd) if cwd else None,
            env=env if env is not None else os.environ.copy(),
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, encoding="utf-8", errors="replace", bufsize=1)
    except FileNotFoundError:
        ctx.log(f"找不到可执行文件：{args[0]}", "err")
        raise
    try:
        assert process.stdout is not None
        for line in process.stdout:
            text = line.rstrip()
            if text:
                ctx.log(text, "out")
            ctx.check_cancel()
        return process.wait()
    except TaskCancelled:
        _kill_tree(process)
        raise
    finally:
        if process.poll() is None:
            _kill_tree(process)


def _kill_tree(process: subprocess.Popen) -> None:
    """Windows 下杀掉整棵进程树（taskkill /T），避免留下孤儿子进程。"""
    try:
        subprocess.run(["taskkill", "/PID", str(process.pid), "/T", "/F"],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                       timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        try:
            process.kill()
        except OSError:
            pass


# ---------------------------------------------------------------- 下载 ----

def _find_curl() -> str | None:
    """系统自带的 curl.exe（Windows 10 1803+ 在 System32 里）。

    大文件（torch 2.6GB）实测：同一时刻 curl 走 HTTP/2 能到 20MB/s，而
    Python urllib（HTTP/1.1）在同一条 CDN 上只有 0.3MB/s，所以大下载优先
    交给 curl，urllib 只作兜底。
    """
    found = shutil.which("curl")
    if found:
        return found
    fallback = Path(os.environ.get("SystemRoot", r"C:\Windows")) / "System32" / "curl.exe"
    return str(fallback) if fallback.is_file() else None


def _remote_size(url: str) -> int:
    """HEAD 拿文件总大小（拿不到返回 0，只影响进度条）。"""
    try:
        request = urllib.request.Request(url, method="HEAD",
                                         headers={"User-Agent": "PlanaClient-Launcher/1.0"})
        with urllib.request.urlopen(request, timeout=20) as response:
            return int(response.headers.get("Content-Length") or 0)
    except Exception:                      # noqa: BLE001
        return 0


def download(ctx: TaskContext, url: str, dest: Path,
             label: str = "", retries: int = 3) -> Path:
    """带断点续传的下载：写 <dest>.part，完成后原子替换。校验交给调用方。

    优先用 curl.exe（快）；没有 curl 时用 urllib（慢但可用）。网络抖动时
    自动续传重试（最多 retries 次），每次从已写入的 .part 大小继续。
    """
    last_error: Exception | None = None
    for attempt in range(1, retries + 1):
        ctx.check_cancel()
        try:
            return _download_once(ctx, url, dest, label)
        except TaskCancelled:
            raise
        except Exception as error:          # noqa: BLE001 - 网络错误都值得重试
            last_error = error
            if attempt < retries:
                ctx.log(f"下载中断（第 {attempt} 次）：{error}；2s 后继续",
                        "warn")
                time.sleep(2.0)
    raise RuntimeError(f"下载失败（重试 {retries} 次）：{last_error}")


def _download_once(ctx: TaskContext, url: str, dest: Path,
                   label: str = "") -> Path:
    curl = _find_curl()
    if curl:
        return _download_curl(ctx, curl, url, dest, label)
    return _download_urllib(ctx, url, dest, label)


def _download_curl(ctx: TaskContext, curl: str, url: str, dest: Path,
                   label: str) -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    part = dest.with_name(dest.name + ".part")
    total = _remote_size(url)
    args = [curl, "-L", "--fail", "--silent", "--show-error",
            "--retry", "3", "--retry-delay", "2",
            "-A", "PlanaClient-Launcher/1.0", "-o", str(part)]
    if part.is_file() and part.stat().st_size > 0:
        args += ["-C", "-"]                # 断点续传
    args.append(url)
    ctx.log(f"curl 下载 {label or dest.name}"
            + (f"（共 {total / 1e6:.1f} MB，已续传）" if part.is_file() else ""),
            "dim")
    proc = subprocess.Popen(args, stdout=subprocess.DEVNULL,
                            stderr=subprocess.PIPE)
    try:
        while proc.poll() is None:
            ctx.check_cancel()
            size = part.stat().st_size if part.is_file() else 0
            if total:
                ctx.progress(min(0.999, size / total),
                             f"{label} {size / 1e6:.1f}/{total / 1e6:.1f} MB")
            else:
                ctx.progress(-1.0, f"{label} {size / 1e6:.1f} MB")
            time.sleep(0.25)
        stderr = (proc.stderr.read() or b"").decode("utf-8", "replace").strip()
        if proc.returncode != 0:
            raise RuntimeError(f"curl exit={proc.returncode} {stderr[-200:]}")
    except TaskCancelled:
        proc.kill()
        raise
    finally:
        if proc.poll() is None:
            proc.kill()
    size = part.stat().st_size if part.is_file() else 0
    if total and size < total:
        raise RuntimeError(f"下载不完整：{size}/{total}")
    if size == 0:
        raise RuntimeError("下载结果为 0 字节")
    part.replace(dest)
    return dest


def _download_urllib(ctx: TaskContext, url: str, dest: Path,
                     label: str = "") -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    part = dest.with_name(dest.name + ".part")
    done = 0
    headers = {"User-Agent": "PlanaClient-Launcher/1.0"}
    if part.exists():
        done = part.stat().st_size
        if done > 0:
            headers["Range"] = f"bytes={done}-"
    request = urllib.request.Request(url, headers=headers)
    try:
        response = urllib.request.urlopen(request, timeout=45)
    except urllib.error.HTTPError as error:
        if error.code == 416 and part.exists():      # 已下完（Range 越界）
            part.replace(dest)
            return dest
        raise
    total = int(response.headers.get("Content-Length") or 0)
    resumed = done > 0 and response.status == 206
    if not resumed:
        done = 0                                     # 不支持续传/全新下载：重来
    total += done
    mode = "ab" if resumed else "wb"
    with open(part, mode) as file:
        while True:
            ctx.check_cancel()
            chunk = response.read(1 << 20)
            if not chunk:
                break
            file.write(chunk)
            done += len(chunk)
            if total:
                ctx.progress(done / total,
                             f"{label} {done / 1e6:.1f}/{total / 1e6:.1f} MB")
            else:
                ctx.progress(-1.0, f"{label} {done / 1e6:.1f} MB")
    file_size = part.stat().st_size
    if total and file_size < total:
        raise RuntimeError(f"下载不完整：{file_size}/{total}")
    part.replace(dest)
    return dest


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as file:
        while True:
            chunk = file.read(1 << 22)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


# ---------------------------------------------------------------- 检测 ----

def _venv_ok() -> bool:
    return VENV_PYTHON.is_file()


def _venv_import_ok(modules: list[str]) -> bool:
    """venv 里这些模块能不能 import（检测已装依赖；一条子进程全查完）。"""
    if not _venv_ok():
        return False
    script = "import importlib\n" + "".join(
        f"importlib.import_module({name!r})\n" for name in modules)
    try:
        result = subprocess.run(
            [str(VENV_PYTHON), "-I", "-c", script + "print('IMPORTS_OK')"],
            capture_output=True, text=True, timeout=300)
        return result.returncode == 0 and "IMPORTS_OK" in result.stdout
    except (OSError, subprocess.TimeoutExpired):
        return False


def _find_uv() -> str | None:
    found = shutil.which("uv")
    if found:
        return found
    for candidate in (
            Path(os.environ.get("LOCALAPPDATA", "")) / "Programs" / "uv" / "uv.exe",
            Path.home() / ".local" / "bin" / "uv.exe",
            Path(os.environ.get("USERPROFILE", "")) / ".cargo" / "bin" / "uv.exe"):
        if candidate.is_file():
            return str(candidate)
    return None


def _find_python() -> str | None:
    for name in ("python", "python3", "py"):
        found = shutil.which(name)
        if found:
            return found
    return None


def _find_mingw() -> str | None:
    """返回包含 g++.exe 的 bin 目录（构建 GDExtension 用）。"""
    candidates = []
    env_bin = os.environ.get("CLOTH_MINGW_BIN")
    if env_bin:
        candidates.append(Path(env_bin))
    candidates.append(CLOTH_DIR / "mingw64" / "bin")
    found = shutil.which("g++")
    if found:
        candidates.append(Path(found).parent)
    for candidate in candidates:
        if (candidate / "g++.exe").is_file():
            return str(candidate)
    return None


def _model_ok(path: Path, min_size: int = 1_000_000) -> bool:
    try:
        return path.is_file() and path.stat().st_size > min_size
    except OSError:
        return False


def _import_check_map() -> dict[str, list[str]]:
    return {
        "deps_core": ["websockets", "numpy", "cv2", "rich", "openai", "av",
                      "soxr", "requests"],
        "deps_asr": ["qwen_asr", "modelscope", "noisereduce", "fastapi"],
        "deps_yolo": ["ultralytics"],
        "deps_hands": ["mediapipe"],
        "deps_gpu": ["torch", "torchvision"],
        "deps_desktop": ["webview"],
    }


# ---------------------------------------------------------------- 安装项 ----

class InstallItem:
    def __init__(self, item_id: str, title: str, note: str,
                 check, install, available: bool = True,
                 unavailable_note: str = ""):
        self.id = item_id
        self.title = title
        self.note = note
        self.check = check
        self.install = install
        self.available = available          # False = 当前机器装不了（置灰禁选）
        self.unavailable_note = unavailable_note


def _install_uv(ctx: TaskContext) -> None:
    if _find_uv():
        ctx.progress(1.0, "uv 已存在")
        return
    python = _find_python()
    if not python:
        ctx.log("没有可用的 Python（需要 3.10+），无法自动安装 uv。", "err")
        ctx.log("请先安装 Python，或从 https://docs.astral.sh/uv/ 手动安装 uv。", "err")
        raise RuntimeError("需要 Python")
    ctx.log("用 pip 安装 uv（清华源）...")
    ctx.progress(-1.0, "pip install uv")
    code = run_stream(ctx, [python, "-m", "pip", "install", "--upgrade",
                            "--index-url", TUNA, "uv"])
    if code != 0:
        raise RuntimeError(f"pip install uv 失败（exit={code}）")
    if not _find_uv():
        # pip 装完 PATH 未必刷新：问一下这个解释器自己的 Scripts 目录
        try:
            result = subprocess.run(
                [python, "-c",
                 "import sysconfig;print(sysconfig.get_path('scripts'))"],
                capture_output=True, text=True, timeout=30)
            scripts = Path(result.stdout.strip())
            if (scripts / "uv.exe").is_file():
                os.environ["PATH"] = str(scripts) + os.pathsep + os.environ.get(
                    "PATH", "")
        except (OSError, subprocess.TimeoutExpired):
            pass
    if not _find_uv():
        raise RuntimeError("uv 安装后仍找不到，请重开终端再试")
    ctx.progress(1.0, "uv 就绪")


def _sync_item(groups: list[str]):
    """生成 uv sync 安装函数：core 只装基础依赖，其余各装一个组件组。

    torch/torchvision 一律不让 sync 装（--no-install-package）：asr/yolo 组会
    传递依赖 torch，若交给 sync 就会去官方 pytorch 索引下 2.6GB（国内几小时）。
    需要的 torch 统一走 _install_gpu 的阿里云预取（幂等、已装则秒过）。
    """
    def install(ctx: TaskContext) -> None:
        uv = _find_uv()
        if not uv:
            raise RuntimeError("找不到 uv（先安装上面的 uv 包管理器）")
        needs_torch = bool(set(groups) & {"asr", "yolo"})
        if needs_torch and not (VENV_DIR / "Lib" / "site-packages"
                                / "torch" / "__init__.py").is_file():
            if shutil.which("nvidia-smi"):
                ctx.log("ASR/YOLO 依赖 torch，先准备 CUDA 轮子...")
                _install_gpu(ctx)
            else:
                # 无 N 卡：装 PyPI 的 CPU 版（清华源，几十 MB 级）
                ctx.log("ASR/YOLO 依赖 torch（未检测到 N 卡，装 CPU 版）...")
                code = run_stream(ctx, [uv, "pip", "install", "--python",
                                        str(VENV_PYTHON), "--index-url", TUNA,
                                        "torch", "torchvision"], env=_uv_env())
                if code != 0:
                    raise RuntimeError(f"torch（CPU）安装失败（exit={code}）")
        args = [uv, "sync", "--frozen", "--no-group", "dev"]
        for group in groups:
            args += ["--inexact", "--group", group]
        args += ["--no-install-package", "torch",
                 "--no-install-package", "torchvision"]
        ctx.log("uv sync " + " ".join(args[2:]), "dim")
        ctx.progress(-1.0, "解析并安装依赖（首次可能要几分钟）")
        code = run_stream(ctx, args, cwd=SERVER_DIR, env=_uv_env())
        if code != 0:
            raise RuntimeError(f"uv sync 失败（exit={code}）")
        ctx.progress(1.0, "依赖就绪")
    return install


def _install_godot(ctx: TaskContext) -> None:
    ctx.log(f"下载 Godot {GODOT_VERSION}（约 60MB，GitHub Release）...")
    zip_path = CACHE_DIR / "godot" / Path(GODOT_ZIP_URL).name
    download(ctx, GODOT_ZIP_URL, zip_path, "godot")
    ctx.progress(-1.0, "解压引擎...")
    ENGINE_DIR.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(zip_path) as archive:
        for member in archive.infolist():
            name = Path(member.filename).name
            if name.endswith(".exe"):
                target = ENGINE_DIR / name
                with archive.open(member) as src, open(target, "wb") as dst:
                    shutil.copyfileobj(src, dst)
                ctx.log(f"  -> {target.name}")
    zip_path.unlink(missing_ok=True)
    if not GODOT_EXE.is_file():
        raise RuntimeError("解压后没有找到 Godot 主程序")
    ctx.progress(1.0, "Godot 就绪")


def _locked_versions() -> dict[str, str]:
    """从 uv.lock 读 torch / torchvision 的锁定版本（不写死在代码里）。"""
    versions: dict[str, str] = {}
    try:
        text = (SERVER_DIR / "uv.lock").read_text(encoding="utf-8")
    except OSError:
        return versions
    for name in ("torch", "torchvision"):
        match = re.search(
            r'\[\[package\]\]\nname = "' + name + r'"\nversion = "([^"]+)"',
            text)
        if match:
            versions[name] = match.group(1)
    return versions


def _venv_python_tag() -> str:
    """venv 解释器的 wheel 标签（cp312 -> '312'）；拿不到就按 3.12。"""
    try:
        result = subprocess.run(
            [str(VENV_PYTHON), "-c",
             "import sys;print(f'{sys.version_info.major}{sys.version_info.minor}')"],
            capture_output=True, text=True, timeout=30)
        tag = result.stdout.strip()
        if tag.isdigit():
            return tag
    except (OSError, subprocess.TimeoutExpired):
        pass
    return "312"


def _strip_direct_url() -> None:
    """删掉本地 wheel 安装留下的 direct_url.json。

    uv pip install <本地 wheel> 会写 dist-info/direct_url.json（标记"URL 来源"），
    uv sync 看到它就把包当成不匹配 lock 的来源重新下载——torch 2.6GB 会白下
    第二遍（实测）。阿里云镜像的轮子与 lock 里的 sha256 完全一致，删掉这个
    标记后按已安装版本判定即可。
    """
    site = VENV_DIR / "Lib" / "site-packages"
    for dist_info in site.glob("torch*.dist-info"):
        target = dist_info / "direct_url.json"
        if target.is_file():
            target.unlink(missing_ok=True)


def _locked_torch_deps() -> list[str]:
    """uv.lock 里 torch 声明的运行依赖名（不写死，跟着锁文件走）。"""
    try:
        text = (SERVER_DIR / "uv.lock").read_text(encoding="utf-8")
    except OSError:
        return []
    match = re.search(
        r'\[\[package\]\]\nname = "torch"\nversion = "[^"]+"\n(.*?)(?=\[\[package\]\])',
        text, re.S)
    if not match:
        return []
    block = match.group(1)
    deps = re.search(r"dependencies = \[(.*?)\n\]", block, re.S)
    if not deps:
        return []
    names = []
    for name in re.findall(r'name = "([^"]+)"', deps.group(1)):
        # 锁文件按平台分叉，Linux 专属的 CUDA 运行库（cuda-*/nvidia-*/triton）
        # 在 Windows 上没有轮子，不能装
        if name.lower().startswith(("cuda-", "nvidia-", "triton")):
            continue
        if name not in names:
            names.append(name)
    return names


def _venv_dist_names() -> set[str]:
    """venv 里已安装的发行包名（小写）。"""
    script = ("import importlib.metadata as m, json\n"
              "print(json.dumps(sorted({d.metadata['Name'].lower() "
              "for d in m.distributions() if d.metadata['Name']})))")
    try:
        result = subprocess.run([str(VENV_PYTHON), "-I", "-c", script],
                                capture_output=True, text=True, timeout=120)
        return set(json.loads(result.stdout or "[]"))
    except (OSError, subprocess.TimeoutExpired, ValueError):
        return set()


def _install_gpu(ctx: TaskContext) -> None:
    """GPU 组：阿里云镜像预取 CUDA 轮子 + 只补缺失的依赖。

    不走 `uv sync --group gpu`：官方 pytorch 索引在国内既慢（~250KB/s）又
    元数据难查（实测 sync 能卡 25 分钟还在反复处理），而阿里云镜像同版本
    轮子与 uv.lock 的 sha256 完全一致、curl 能跑满带宽。这里：
      1. 按 uv.lock 的锁定版本从阿里云预取 torch/torchvision；
      2. uv pip install --no-deps 装进 venv，再删掉 direct_url.json；
      3. 从 uv.lock 读 torch 的运行依赖名，只装 venv 里缺的那几个（清华源）。
    镜像不可用时才回退 `uv sync --group gpu`。
    """
    uv = _find_uv()
    if not uv:
        raise RuntimeError("找不到 uv（先安装上面的 uv 包管理器）")
    if not VENV_PYTHON.is_file():
        raise RuntimeError("需要先安装「服务端依赖（基础）」创建虚拟环境")
    versions = _locked_versions()
    tag = _venv_python_tag()
    wheels: list[Path] = []
    prefetched = True
    for name in ("torch", "torchvision"):
        version = versions.get(name)
        if not version:
            prefetched = False
            break
        filename = f"{name}-{version}-cp{tag}-cp{tag}-win_amd64.whl"
        dest = TORCH_WHEEL_DIR / filename
        if not dest.is_file():
            ctx.log(f"从阿里云镜像预取 {name}（官方源约 250KB/s，镜像 15MB/s）...")
            try:
                download(ctx, TORCH_MIRROR + "/" + urllib.parse.quote(filename),
                         dest, name)
            except Exception as error:      # noqa: BLE001
                ctx.log(f"镜像预取失败：{error}", "warn")
                prefetched = False
                break
        wheels.append(dest)
    if not prefetched or len(wheels) != 2:
        ctx.log("回退官方 pytorch 索引（国内可能非常慢，请耐心等待）...", "warn")
        code = run_stream(ctx, [uv, "sync", "--frozen", "--inexact",
                                "--no-group", "dev", "--group", "gpu"],
                          cwd=SERVER_DIR, env=_uv_env())
        if code != 0:
            raise RuntimeError(f"uv sync 失败（exit={code}）")
        ctx.progress(1.0, "GPU 依赖就绪")
        return
    ctx.log("安装已下载的 CUDA 轮子（--no-deps）...")
    code = run_stream(ctx, [uv, "pip", "install", "--python",
                            str(VENV_PYTHON), "--no-deps",
                            *map(str, wheels)], env=_uv_env())
    if code != 0:
        raise RuntimeError(f"uv pip install 失败（exit={code}）")
    _strip_direct_url()
    # torch 的运行依赖按 uv.lock 补（只补缺的，避免升级 numpy 等已锁版本）
    installed = _venv_dist_names()
    missing = [name for name in _locked_torch_deps()
               if name.lower() not in installed and name.lower() != "torch"]
    if missing:
        ctx.log(f"补齐 torch 的运行依赖：{', '.join(missing)}")
        code = run_stream(ctx, [uv, "pip", "install", "--python",
                                str(VENV_PYTHON), "--index-url", TUNA,
                                *missing], env=_uv_env())
        if code != 0:
            raise RuntimeError(f"补齐 torch 依赖失败（exit={code}）")
    ctx.log("验证 torch 导入...")
    code = run_stream(ctx, [str(VENV_PYTHON), "-I", "-c",
                            "import torch;print('torch', torch.__version__, "
                            "'cuda', torch.cuda.is_available())"], env=_uv_env())
    if code != 0:
        raise RuntimeError("torch 导入失败（见上方日志）")
    ctx.progress(1.0, "GPU 依赖就绪")


def _install_asr_model(ctx: TaskContext) -> None:
    list_url = (f"https://www.modelscope.cn/api/v1/models/{ASR_REPO}/"
                f"repo/files?Revision=master")
    ctx.log("获取 ModelScope 文件清单...")
    with urllib.request.urlopen(list_url, timeout=60) as response:
        payload = json.loads(response.read().decode("utf-8"))
    files = [entry for entry in (payload.get("Data") or {}).get("Files") or []
             if entry.get("Type") == "blob" and not str(entry.get("Path", "")).startswith(".")]
    if not files:
        raise RuntimeError("ModelScope 文件清单为空")
    total = sum(int(entry.get("Size") or 0) for entry in files)
    ctx.log(f"共 {len(files)} 个文件，{total / 1e9:.2f} GB")
    base = f"https://www.modelscope.cn/models/{ASR_REPO}/resolve/master/"
    fetched = 0
    for entry in files:
        ctx.check_cancel()
        name = str(entry["Path"])
        size = int(entry.get("Size") or 0)
        sha = str(entry.get("Sha256") or "")
        dest = ASR_DIR / name
        if dest.is_file() and dest.stat().st_size == size:
            ctx.log(f"  跳过（已存在）{name}", "dim")
            fetched += size
            continue
        ctx.log(f"  下载 {name}（{size / 1e6:.1f} MB）")
        download(ctx, base + urllib.parse.quote(name), dest, name)
        if sha and _sha256(dest) != sha.lower():
            dest.unlink(missing_ok=True)
            raise RuntimeError(f"sha256 不匹配：{name}")
        fetched += size
        ctx.progress(fetched / total, f"{fetched / 1e9:.2f}/{total / 1e9:.2f} GB")
    ctx.progress(1.0, "ASR 模型就绪")


def _install_mediapipe(ctx: TaskContext) -> None:
    target = MODELS_DIR / "tensorflow"
    total = len(MEDIAPIPE_URLS)
    for index, (name, url) in enumerate(sorted(MEDIAPIPE_URLS.items())):
        ctx.check_cancel()
        ctx.log(f"下载 {name} ...")
        download(ctx, url, target / name, name)
        ctx.progress((index + 1) / total, name)
    ctx.progress(1.0, "MediaPipe 模型就绪")


def _install_yolo(ctx: TaskContext) -> None:
    ctx.log("下载 yolo26l.pt（约 50MB，GitHub Release）...")
    download(ctx, YOLO_URL, MODELS_DIR / "yolo" / "yolo26l.pt", "yolo26l.pt")
    if not zipfile.is_zipfile(MODELS_DIR / "yolo" / "yolo26l.pt"):
        raise RuntimeError("下载的权重不是有效的模型文件")
    ctx.progress(1.0, "YOLO 权重就绪")


def _install_extensions(ctx: TaskContext) -> None:
    mingw = _find_mingw()
    if not mingw:
        raise RuntimeError("找不到 MinGW g++（需要 GCC 13+，见 DEVELOPMENT.md）")
    uv = _find_uv()
    if not uv or not _venv_ok():
        raise RuntimeError("需要先安装 Python 环境与依赖")
    # scons 进 venv（dev 组也声明了它，这里确保存在）
    if subprocess.run([str(VENV_PYTHON), "-I", "-c", "import SCons"],
                      capture_output=True).returncode != 0:
        ctx.log("安装 scons 到虚拟环境...")
        code = run_stream(ctx, [uv, "pip", "install", "--python",
                                str(VENV_PYTHON), "--index-url", TUNA, "scons"])
        if code != 0:
            raise RuntimeError("scons 安装失败")
    env = _uv_env()
    env["PATH"] = mingw + os.pathsep + env.get("PATH", "")
    jobs = str(max(4, min(24, os.cpu_count() or 8)))
    for label, directory in (("布料内核 cloth_ext", CLOTH_DIR),
                             ("快速 JPEG jpeg_ext", JPEG_DIR)):
        ctx.check_cancel()
        ctx.log(f"构建 {label}（g++: {mingw}）...")
        code = run_stream(ctx, [str(VENV_PYTHON), "-m", "SCons",
                                "platform=windows", "target=editor",
                                "arch=x86_64", "use_mingw=yes", f"-j{jobs}"],
                          cwd=directory, env=env)
        if code != 0:
            raise RuntimeError(f"SCons 构建失败（{label}，exit={code}）")
    ctx.progress(1.0, "扩展 DLL 就绪")


# ---------------------------------------------------------------- 清单 ----

def _check_deps(modules_key: str):
    def check() -> tuple[bool, str]:
        return _venv_import_ok(_import_check_map()[modules_key]), ""
    return check


def build_items() -> list[InstallItem]:
    has_nvidia = shutil.which("nvidia-smi") is not None
    has_mingw = _find_mingw() is not None
    return [
        InstallItem("uv", "uv 包管理器",
                    "Python 依赖管理（pip 兜底安装，清华源）",
                    lambda: (bool(_find_uv()), _find_uv() or ""),
                    _install_uv),
        InstallItem("deps_core", "服务端依赖（基础）",
                    "server.py / 中继 / AI 主循环（websockets/opencv/openai/av...）",
                    _check_deps("deps_core"), _sync_item([])),
        InstallItem("deps_asr", "ASR 语音识别依赖",
                    "Qwen3-ASR + 降噪（asr_api.py）",
                    _check_deps("deps_asr"), _sync_item(["asr"])),
        InstallItem("deps_yolo", "YOLO 检测依赖",
                    "ultralytics（yolo_api.py）",
                    _check_deps("deps_yolo"), _sync_item(["yolo"])),
        InstallItem("deps_hands", "手部追踪依赖",
                    "MediaPipe（hand_tracker.py）",
                    _check_deps("deps_hands"), _sync_item(["hands"])),
        InstallItem("deps_gpu", "GPU 加速 torch（CUDA 12.6）",
                    "阿里云镜像预取 CUDA 轮子（官方源国内很慢）；无 N 卡可跳过",
                    _check_deps("deps_gpu"), _install_gpu,
                    available=has_nvidia,
                    unavailable_note="未检测到 NVIDIA 显卡（nvidia-smi）"),
        InstallItem("deps_desktop", "PlanaDesktop 桌面端依赖",
                    "pywebview 桌面窗",
                    _check_deps("deps_desktop"), _sync_item(["desktop"])),
        InstallItem("godot", "Godot 引擎 4.7.2",
                    "AR 渲染端（解压到 PlanaServer/engine/）",
                    lambda: (GODOT_EXE.is_file(), str(GODOT_EXE)),
                    _install_godot),
        InstallItem("model_asr", "Qwen3-ASR-0.6B 语音模型",
                    "ModelScope 下载到 models/（约 1.8GB，断点续传）",
                    lambda: (_model_ok(ASR_DIR / "model.safetensors",
                                       1_000_000_000), str(ASR_DIR)),
                    _install_asr_model),
        InstallItem("model_mediapipe", "MediaPipe 手部/姿态模型",
                    "两个 .task 文件下载到 models/tensorflow/",
                    lambda: (_model_ok(MODELS_DIR / "tensorflow"
                                       / "hand_landmarker.task"), ""),
                    _install_mediapipe),
        InstallItem("model_yolo", "YOLO 权重 yolo26l.pt",
                    "下载到 models/yolo/（约 50MB）",
                    lambda: (_model_ok(MODELS_DIR / "yolo" / "yolo26l.pt"), ""),
                    _install_yolo),
        InstallItem("ext_dll", "Godot 扩展 DLL（布料 / 快速 JPEG）",
                    "用 MinGW g++ 编译 GDExtension（可选；缺了自动回退慢速实现）",
                    lambda: ((GODOT_BIN_DIR / "libplana_cloth.windows.editor.x86_64.dll").is_file()
                             and (GODOT_BIN_DIR / "libplana_jpeg.windows.editor.x86_64.dll").is_file(),
                             ""),
                    _install_extensions,
                    available=has_mingw,
                    unavailable_note="未检测到 MinGW g++（装好后重启启动器）"),
    ]


# 供 runner / app 复用的入口路径
def godot_executable() -> Path:
    return GODOT_EXE


def venv_python() -> Path:
    return VENV_PYTHON
