"""离线动作生成器：交互式输入英文 prompt -> SOMA delta npz，供 Godot 离线播放。

**本脚本不加载模型**：模型只由 ardy_api_server.py 进程持有，这里是一个纯 HTTP
客户端（不 import torch，秒启动）。生成走服务端的 /generate_offline 任务：
服务端复用与在线生成完全相同的 _generate_window 自回归栈（同 CFG 权重/扩散
步数/窗口函数），所以生成效果与旧版"进程内直接调 _generate_window"一致。

用法：
    1. 另一个终端先起动作服务：python ardy_api_server.py
       （首次加载模型约 1 分钟；/status 里 ready=true 之后才能生成）
    2. 交互模式：python generate_motion_offline.py
       prompt 输一行回车即生成；直接回车 / exit 退出
    3. 非交互（脚本/批量）：
       python generate_motion_offline.py --prompt "a cute girl waving" --duration 6
    4. 在已有动作基础上继续延长（续接）：
       python generate_motion_offline.py --continue motions/gen_xxx.npz --duration 4
       输出 = 原动作全部帧 + 新生成帧（比原文件更长）；交互模式每轮也会问
       "续接 npz"，回车沿用上一次选择。

输出 npz 为 SOMA delta 格式（soma_frames.save_delta_npz）：rot_deltas [T,23,4]
（23 驱动骨"T-pose→当前"世界增量，= SOMA 模型输出全局旋转直接抽取）/
root_positions / feet / fps——Godot 端 load_npz_loop 直接入缓冲；另带 77 关节
全量 posed_joints / global_rot_mats / text，供 ardy 上游 visualize.py 原生
可视化（含手指）。文件名自动按 prompt + 时间戳生成。

HTTP 接口（详见 ardy_api_server.py 文件头）：
    POST /generate_offline        -> {"job", "path", ...}（异步任务，立即返回）
    GET  /generate_offline/status -> 进度/结果（frames/total/saved_frames/…）
    POST /generate_offline/cancel -> 取消（不落盘）
"""
import argparse
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

MOTIONS_DIR = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "motions")

EXIT_WORDS = ("", "exit", "quit", "q")
NO_WORDS = ("-", "n", "no", "none", "skip")
DEFAULT_DURATION = 4.0
DEFAULT_API_URL = "http://127.0.0.1:8766"
DEFAULT_HISTORY_FRAMES = 160    # 续接时喂给模型的历史帧上限（与在线生成一致）
READY_TIMEOUT_SEC = 300.0   # 等模型加载（首次 ~1 分钟，给了富余）
POLL_SEC = 0.4              # 轮询 /generate_offline/status 的间隔


# ---------------------------------------------------------------- HTTP 基础 ----

def api_url() -> str:
    """动作服务地址：优先 config.json 的 ardy.api_url（与 relay 客户端同源）。"""
    try:
        from relay.config_util import load_config

        return str(load_config()["ardy"].get("api_url", DEFAULT_API_URL)).rstrip("/")
    except Exception:
        return DEFAULT_API_URL


def _request(method: str, path: str, payload: dict | None = None,
             timeout: float = 10.0) -> dict:
    """同步 JSON 请求；网络/HTTP 错误统一抛出带提示的 RuntimeError。"""
    url = path if path.startswith("http") else api_url() + path
    data = json.dumps(payload, ensure_ascii=False).encode("utf-8") \
        if payload is not None else None
    headers = {"Content-Type": "application/json"} if data is not None else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            body = resp.read()
    except urllib.error.HTTPError as error:
        # 服务端把失败原因放在 JSON body 里（400/409/503 都是"可预期"的拒绝）
        detail = ""
        try:
            detail = json.dumps(json.loads(error.read().decode("utf-8")),
                                ensure_ascii=False)
        except Exception:
            pass
        raise RuntimeError(f"{method} {url} -> HTTP {error.code} {detail}") from None
    except (urllib.error.URLError, OSError) as error:
        raise RuntimeError(
            f"连不上动作服务 {api_url()}（{error.reason if hasattr(error, 'reason') else error}）；"
            f"先在另一个终端跑：python ardy_api_server.py") from None
    try:
        return json.loads(body.decode("utf-8")) if body else {}
    except ValueError:
        raise RuntimeError(f"{method} {url} 返回了非 JSON 内容") from None


def wait_ready(base_url: str = "", timeout: float = READY_TIMEOUT_SEC) -> bool:
    """等 /status 的 ready=true（模型加载中）。服务没起时打印一次启动提示。"""
    base = (base_url or api_url()).rstrip("/")
    deadline = time.time() + timeout
    warned = False
    waiting = False
    while time.time() < deadline:
        try:
            status = _request("GET", base + "/status", timeout=3.0)
        except RuntimeError as error:
            if not warned:
                warned = True
                print(f"generate_motion_offline: {error}", flush=True)
            time.sleep(1.5)
            continue
        if status.get("ready"):
            return True
        if not waiting:
            waiting = True
            print("generate_motion_offline: 等模型加载完成…", flush=True)
        time.sleep(1.0)
    return False


# ---------------------------------------------------------------- 生成流程 ----

def output_path_for(prompt: str) -> str:
    slug = re.sub(r"[^\w]+", "_", prompt.lower()).strip("_")[:40]
    return os.path.join(
        MOTIONS_DIR,
        f"gen_{time.strftime('%Y%m%d_%H%M%S')}_{slug or 'motion'}.npz")


def generate(base_url: str, prompt: str, duration: float, output: str = "",
             continue_from: str = "", history_frames: int = 0,
             seed: int | None = None, quiet: bool = False) -> dict:
    """提交一个离线生成任务并轮询到结束；返回服务端的最终状态字典。

    continue_from 非空 = 在那个 npz 的末尾继续生成（输出含原动作全部帧）。
    """
    payload: dict = {"prompt": prompt, "duration": float(duration)}
    if output:
        payload["output"] = output
    if continue_from:
        payload["continue_from"] = continue_from
    if history_frames:
        payload["history_frames"] = int(history_frames)
    if seed is not None:
        payload["seed"] = int(seed)
    started = _request("POST", base_url.rstrip("/") + "/generate_offline",
                       payload, timeout=60.0)
    job = int(started["job"])
    path = str(started.get("path") or output)
    total = int(started.get("frames") or 0)
    history = int(started.get("history") or 0)
    if not quiet:
        note = f"（续接 {history} 帧历史）" if history else ""
        print(f"generate_motion_offline: job {job} {note}-> {path}", flush=True)

    last = -1
    try:
        while True:
            status = _request("GET",
                              base_url.rstrip("/") + "/generate_offline/status",
                              timeout=30.0)
            if int(status.get("job", -1)) != job:
                raise RuntimeError("任务被新的生成任务替换（服务端刚重启？）")
            got = int(status.get("frames") or 0)
            if got != last and not quiet:
                print(f"generate_motion_offline: {got}/{total} frames", flush=True)
                last = got
            if not status.get("active"):
                if not status.get("ok"):
                    reason = str(status.get("error") or "生成失败")
                    if status.get("cancelled"):
                        raise KeyboardInterrupt
                    raise RuntimeError(reason)
                saved = int(status.get("saved_frames") or 0)
                print(f"generate_motion_offline: saved {path} "
                      f"({saved} frames @ {float(status.get('fps') or 0):.0f} fps, "
                      f"SOMA delta npz)", flush=True)
                return status
            time.sleep(POLL_SEC)
    except KeyboardInterrupt:
        # Ctrl+C 现在只中断"等待"：还要让服务端停掉任务，否则它会跑完再落盘
        try:
            _request("POST", base_url.rstrip("/") + "/generate_offline/cancel",
                     {}, timeout=5.0)
            print("generate_motion_offline: 已请求取消，服务端停在下一次窗口前",
                  flush=True)
        except RuntimeError:
            pass
        raise


# ---------------------------------------------------------------- 交互模式 ----

def _ask(text: str, default: str = "") -> str:
    """读一行（EOF/Ctrl+C 抛 KeyboardInterrupt 让上层退出）。"""
    suffix = f" [{default}]" if default else ""
    try:
        return input(f"{text}{suffix}: ").strip()
    except EOFError:
        raise KeyboardInterrupt from None


def _clean_path(text: str) -> str:
    """去掉拖拽文件到终端时可能带上的引号/空白。"""
    return os.path.abspath(os.path.expanduser(text.strip().strip('"').strip("'")))


def interactive(base_url: str, source: str = "",
                duration: float = DEFAULT_DURATION) -> None:
    """循环询问 prompt/duration/续接 npz，逐个生成（Ctrl+C 只取消当前这次）。"""
    source = _clean_path(source) if source else ""
    if source and not os.path.isfile(source):
        print(f"generate_motion_offline: 找不到续接文件 {source}（改为从零生成）")
        source = ""
    while True:
        try:
            prompt = _ask("prompt（回车生成，直接回车/exit 退出）")
        except KeyboardInterrupt:
            break
        if prompt.lower() in EXIT_WORDS:
            break
        try:
            raw = _ask("duration（秒；续接时=新增时长）", f"{duration:g}")
        except KeyboardInterrupt:
            break
        if raw:
            try:
                duration = float(raw)
            except ValueError:
                print("generate_motion_offline: 无效的时长输入")
                continue
        if duration <= 0:
            print("generate_motion_offline: 时长必须 > 0")
            continue
        hint = f"回车沿用 {os.path.basename(source)}，- 不续接" if source \
            else "回车不续接，或输入 npz 路径"
        try:
            raw = _ask(f"续接 npz（{hint}）")
        except KeyboardInterrupt:
            break
        if raw and raw.lower() in NO_WORDS:
            source = ""
        elif raw:
            picked = _clean_path(raw)
            if not os.path.isfile(picked):
                print(f"generate_motion_offline: 找不到 {picked}，本次不续接")
                source = ""
            else:
                source = picked
        path = output_path_for(prompt)
        if source and os.path.abspath(path) == os.path.abspath(source):
            path = path[:-4] + "_ext.npz"      # 绝不覆盖续接来源
        try:
            generate(base_url, prompt, duration, path, source)
        except KeyboardInterrupt:
            print("generate_motion_offline: 已取消本次生成（模型仍在服务端，"
                  "继续询问下一条 prompt）")
        except RuntimeError as error:
            print(f"generate_motion_offline: {error}")
        except Exception as error:      # noqa: BLE001 交互模式不因单次失败退出
            print(f"generate_motion_offline: 生成失败 ({type(error).__name__}: "
                  f"{error})")


# ---------------------------------------------------------------- 入口 ----

def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="离线动作生成（HTTP 客户端；模型在 ardy_api_server.py 进程里）")
    parser.add_argument("--prompt", "-p", default="",
                        help="英文动作描述；给了就生成一次后退出（不进交互模式）")
    parser.add_argument("--duration", "-d", type=float, default=DEFAULT_DURATION,
                        help=f"时长（秒，4 的倍数帧对齐）；续接时=新增长度 "
                             f"（默认 {DEFAULT_DURATION:g}）")
    parser.add_argument("--continue", dest="continue_from", default="",
                        help="在已有 SOMA delta npz 末尾继续生成（输出=原动作+新帧）")
    parser.add_argument("--history-frames", type=int, default=0,
                        help=f"续接时喂给模型的历史帧数（默认取最后 "
                             f"{DEFAULT_HISTORY_FRAMES} 帧；会向下取到 4 的倍数）")
    parser.add_argument("--output", "-o", default="",
                        help="输出 npz 路径（默认 motions/gen_<时间戳>_<prompt>.npz）")
    parser.add_argument("--seed", type=int, default=None,
                        help="可选随机种子（复现同一次生成）")
    parser.add_argument("--url", default="",
                        help=f"动作服务地址（默认 config.json 的 ardy.api_url，"
                             f"或 {DEFAULT_API_URL}）")
    parser.add_argument("--quiet", "-q", action="store_true",
                        help="只打印最终结果（脚本调用）")
    args = parser.parse_args(argv)

    base_url = (args.url or api_url()).rstrip("/")
    if not args.quiet:
        print(f"generate_motion_offline: 动作服务 {base_url}", flush=True)
    if not wait_ready(base_url):
        print("generate_motion_offline: 动作服务未就绪（/status ready!=true），"
              "先启动 python ardy_api_server.py")
        return 1

    if args.prompt:
        output = args.output or output_path_for(args.prompt)
        source = _clean_path(args.continue_from) if args.continue_from else ""
        if source and not os.path.isfile(source):
            print(f"generate_motion_offline: 找不到续接文件 {source}")
            return 1
        if source and os.path.abspath(output) == os.path.abspath(source):
            print("generate_motion_offline: 输出路径不能等于续接来源")
            return 1
        try:
            generate(base_url, args.prompt, args.duration, output, source,
                     args.history_frames, args.seed, args.quiet)
        except KeyboardInterrupt:
            print("generate_motion_offline: 已取消")
            return 130
        except RuntimeError as error:
            print(f"generate_motion_offline: {error}")
            return 1
        return 0

    try:
        interactive(base_url, args.continue_from, args.duration)
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
