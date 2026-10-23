"""P0 验证入口：在命令行跑一个数字任务，看它是否真的在干活。

用法（在 PlanaServer 目录下，或任意目录只要路径对）：

    python digital/run_task.py "统计 PlanaServer 下有多少个 py 文件"
    python digital/run_task.py --kind code "把 README 的标题改成 Plana"
    python digital/run_task.py --self "看看自己在 TODO 里还剩什么没做"   # 自发任务
    python digital/run_task.py --json "..."      # 额外打印原始 NDJSON 事件
    python digital/run_task.py --dry-run         # 只做自检，不跑任务

成功时退出码 0 并打印任务结果与 token 账本；失败 1。
生产环境不由这个脚本跑任务（ai_main 的 DigitalRuntime 常驻调度），它只用于
开发期验证 dsh 链路、工作区隔离和状态文件是否正常。
"""
import argparse
import asyncio
import json
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

# Windows 控制台默认可能是 GBK，中文报告会花屏；显式按 UTF-8 输出
try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")
except (AttributeError, OSError):
    pass

from digital.runtime import DigitalRuntime          # noqa: E402
from relay.config_util import load_config           # noqa: E402
from relay.log_util import log                      # noqa: E402
from runtime.journal import Journal                 # noqa: E402
from runtime.state import StateHub                  # noqa: E402


def _print_event(task: dict, event: dict) -> None:
    kind = event.get("type")
    if kind == "session":
        print(f"  · 会话 {event.get('sessionId', '')}")
    elif kind == "status" and event.get("phase") == "step_start":
        print(f"  · 第 {event.get('step')} 步")
    elif kind == "thinking":
        text = " ".join(str(event.get("text", "")).split())
        if text:
            print(f"  · 思考 {text[:160]}")
    elif kind == "tool_call":
        payload = event.get("input") or {}
        brief = ""
        if isinstance(payload, dict):
            brief = str(payload.get("command") or payload.get("file_path")
                        or payload.get("description") or payload.get("pattern")
                        or payload.get("path") or "")
        print(f"  · 工具 {event.get('tool')} {brief[:160]}")
    elif kind == "tool_result":
        status = event.get("status")
        text = " ".join(str(event.get("result", "")).split())
        print(f"  · 结果 [{status}] {text[:160]}")
    elif kind == "final":
        print("  · 完成")


async def _main() -> int:
    parser = argparse.ArgumentParser(description="跑一个数字身体任务（P0 验证）")
    parser.add_argument("prompt", nargs="*", help="任务文本")
    parser.add_argument("--kind", default="observe",
                        choices=("observe", "code", "system"))
    parser.add_argument("--title", default="")
    parser.add_argument("--self", dest="self_initiated", action="store_true",
                        help="标记为普拉娜自己决定要做的事")
    parser.add_argument("--json", action="store_true", help="打印原始事件")
    parser.add_argument("--timeout", type=float, default=0,
                        help="覆盖任务总时限（秒）")
    parser.add_argument("--dry-run", action="store_true", help="只自检，不跑任务")
    args = parser.parse_args()

    text = " ".join(args.prompt).strip()
    if not text and not args.dry_run:
        parser.error("需要任务文本（或用 --dry-run 只做自检）")

    cfg = load_config()["digital"]
    if args.timeout:
        cfg = {**cfg, "task_timeout_sec": args.timeout}
    state = StateHub()
    journal = Journal()
    digital = DigitalRuntime(cfg, state, journal)

    loop_done = asyncio.Event()
    outcome = {"task": None}

    def report(task: dict) -> None:
        outcome["task"] = task
        loop_done.set()

    digital.on_report = report
    if args.json:
        digital.on_event_extra = lambda task, event: print(json.dumps(
            event, ensure_ascii=False))
    else:
        digital.on_event_extra = _print_event

    await digital.start()
    print(f"数字身体：{digital.status} {digital.version or digital.reason}")
    print(f"工作区：{digital.workspace.tree}（repo={digital.workspace.repo}）")
    if args.dry_run:
        print(f"token 账本：{json.dumps(state.snapshot()['tokens'], ensure_ascii=False)}")
        return 0 if digital.status == "ready" else 1

    task = await digital.enqueue(
        kind=args.kind, title=args.title or text[:60], prompt=text,
        source={"kind": "user"}, self_initiated=args.self_initiated)
    if task.get("error"):
        print(f"任务被拒绝：{task['error']}")
        return 1
    print(f"任务 {task['id']} 已排队（{args.kind}）")

    serve = asyncio.create_task(digital.serve())
    state_loop = asyncio.create_task(state.serve())
    try:
        wait = float(cfg.get("task_timeout_sec", 900)) + 60
        await asyncio.wait_for(loop_done.wait(), timeout=wait)
    except asyncio.TimeoutError:
        print("等待任务超时（任务可能仍在跑）")
        return 1
    finally:
        state.flush(force=True)
        serve.cancel()
        state_loop.cancel()

    task = digital.tasks.get(task["id"]) or {}
    result = task.get("result") or {}
    print("\n=== 任务结果 ===")
    print(f"状态：{task.get('state')}")
    if result.get("text"):
        print(result["text"])
    if task.get("error"):
        print(f"错误：{task['error']}")
    if result.get("files"):
        print(f"改动文件：{', '.join(result['files'])}")
    if result.get("diffstat"):
        print(result["diffstat"])
    if result.get("patch"):
        print(f"patch 存档：{result['patch']}")
    tokens_now = state.snapshot()["tokens"]
    print("\n=== token 账本 ===")
    for name in ("ollama", "harness"):
        entry = tokens_now[name]
        print(f"{name:8s} 今日 {entry['today']:>8d} / 累计 {entry['total']:>8d}"
              f" / 本进程 {entry['session']}")
    print(f"\n状态文件：{state.path}")
    print(f"活动日志：{journal.path}")
    return 0 if task.get("state") == "done" else 1


if __name__ == "__main__":
    try:
        sys.exit(asyncio.run(_main()))
    except KeyboardInterrupt:
        log("digital run_task: 用户中断", "EVENT")
        sys.exit(130)
