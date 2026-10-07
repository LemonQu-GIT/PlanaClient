import asyncio
import gc
import sys
import threading
import time
import traceback

from .log_util import log

# 事件循环停顿 watchdog：relay 的事件循环同时驱动传感器/回传帧转发与 AI 主循环，
# 循环线程里任何同步慢操作（终端写/大 JSON/锁竞争……）都会直接表现为串流卡顿。
# 本任务每 0.2s 醒一次：await 的唤醒延迟超过阈值即说明循环发生了停顿，把停顿时长
# 与事件循环线程当时的调用栈写进 latest.log（栈直接指向拖住循环的那行代码）。
#
# 阈值 150ms：手机端"延迟暴涨 500ms"对应的循环停顿是百毫秒级，之前的 0.5s 阈值
# 实测全部漏掉。MERGE_SEC 内的连续停顿合并成一条防刷屏。
#
# GC 停顿监控：full GC 是 stop-the-world，所有线程（含事件循环）一起暂停几十到
# 几百 ms——此时 watchdog 抓到的栈没有指向性（可能停在任意 await 上），gc 回调
# 才是直接证据。任何代单次 pause 超 GC_PAUSE_MS 即记录。

TICK_SEC = 0.2            # 心跳间隔
STALL_THRESHOLD = 0.15    # 唤醒比预期慢超过该秒数视为停顿（即停顿 >350ms 记录）
MERGE_SEC = 1.5           # 相邻停顿记录的最小间隔，窗口内的合并为一条
GC_PAUSE_MS = 50.0        # 单次 GC 暂停超过该毫秒数记录

_gc_t0 = 0.0


def _gc_phase(phase, info) -> None:
    global _gc_t0
    if phase == "start":
        _gc_t0 = time.perf_counter()
        return
    pause_ms = (time.perf_counter() - _gc_t0) * 1000
    if pause_ms >= GC_PAUSE_MS:
        log(f"gc pause {pause_ms:.0f}ms (gen={info['generation']}, "
            f"collected={info.get('collected')}, "
            f"collections={info.get('collections')})", "WARNING")


gc.callbacks.append(_gc_phase)


async def loop_watchdog() -> None:
    loop = asyncio.get_running_loop()
    main_thread_id = threading.main_thread().ident
    last = loop.time()
    last_report = -MERGE_SEC
    suppressed = 0
    while True:
        await asyncio.sleep(TICK_SEC)
        now = loop.time()
        stalled = now - last - TICK_SEC
        last = now
        if stalled <= STALL_THRESHOLD:
            continue
        if now - last_report < MERGE_SEC:
            suppressed += 1
            continue
        stack = "<no stack>"
        frame = sys._current_frames().get(main_thread_id)
        if frame is not None:
            stack = "".join(traceback.format_stack(frame, limit=10))
        suffix = f" (+{suppressed} merged)" if suppressed else ""
        log(f"event loop stalled {stalled * 1000:.0f}ms{suffix} "
            f"(waking {TICK_SEC + stalled:.2f}s after previous tick), "
            f"event loop thread stack:\n{stack}", "WARNING")
        suppressed = 0
        last_report = now
