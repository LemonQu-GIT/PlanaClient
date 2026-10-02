import asyncio
import time

from .audio_relay import AUDIO_STATS
from .brain_console import brain
from .sensor_relay import SENSOR_STATS
from .stream_relay import STREAM_STATS


async def _stats_task() -> None:
    """每 5s 汇总各 relay 的速率，写进 BrainConsole 状态行尾部的常驻备注
    （原地刷新不刷屏、不进 latest.log）；对应 relay 没有流量时该条备注消失，
    窗口计数器照常滚动重置。"""
    while True:
        await asyncio.sleep(5.0)
        now = time.monotonic()
        sdt = now - SENSOR_STATS["t0"]
        if sdt > 0:
            if SENSOR_STATS["frames"] > 0:
                fps = SENSOR_STATS["frames"] / sdt
                in_mbps = SENSOR_STATS["in_bytes"] * 8 / sdt / 1e6
                out_mbps = SENSOR_STATS["out_bytes"] * 8 / sdt / 1e6
                brain.set_note(
                    "sensor",
                    f"Sensor {fps:.1f}fps ↑{in_mbps:.1f} ↓{out_mbps:.1f}Mbps")
            else:
                brain.set_note("sensor", "")
            SENSOR_STATS.update(frames=0, in_bytes=0, out_bytes=0, t0=now)
        rdt = now - STREAM_STATS["t0"]
        if rdt > 0:
            if STREAM_STATS["frames"] > 0:
                fps = STREAM_STATS["frames"] / rdt
                avg_kb = STREAM_STATS["bytes"] / STREAM_STATS["frames"] / 1024
                mbps = STREAM_STATS["bytes"] * 8 / rdt / 1e6
                brain.set_note(
                    "stream",
                    f"Stream {fps:.1f}fps {avg_kb:.0f}KB {mbps:.1f}Mbps")
            else:
                brain.set_note("stream", "")
            STREAM_STATS.update(frames=0, bytes=0, t0=now)
        adt = now - AUDIO_STATS["t0"]
        if adt > 0:
            if AUDIO_STATS["up_bytes"] > 0 or AUDIO_STATS["down_bytes"] > 0:
                up_kbps = AUDIO_STATS["up_bytes"] * 8 / adt / 1e3
                down_kbps = AUDIO_STATS["down_bytes"] * 8 / adt / 1e3
                brain.set_note(
                    "audio", f"Audio ↑{up_kbps:.0f} ↓{down_kbps:.0f}kbps")
            else:
                brain.set_note("audio", "")
            AUDIO_STATS.update(up_bytes=0, down_bytes=0, t0=now)
