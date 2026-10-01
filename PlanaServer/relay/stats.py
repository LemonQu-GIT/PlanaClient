import asyncio
import time

from .audio_relay import AUDIO_STATS
from .log_util import log
from .sensor_relay import SENSOR_STATS
from .stream_relay import STREAM_STATS


async def _stats_task() -> None:
    while True:
        await asyncio.sleep(5.0)
        now = time.monotonic()
        sdt = now - SENSOR_STATS["t0"]
        if sdt > 0 and SENSOR_STATS["frames"] > 0:
            fps = SENSOR_STATS["frames"] / sdt
            in_mbps = SENSOR_STATS["in_bytes"] * 8 / sdt / 1e6
            out_mbps = SENSOR_STATS["out_bytes"] * 8 / sdt / 1e6
            log(
                f"sensor relay: {fps:.1f} fps | phone->PC {in_mbps:.1f} Mbps | PC->clients {out_mbps:.1f} Mbps",
                "INFO", save=False)
            SENSOR_STATS.update(frames=0, in_bytes=0, out_bytes=0, t0=now)
        rdt = now - STREAM_STATS["t0"]
        if rdt > 0 and STREAM_STATS["frames"] > 0:
            fps = STREAM_STATS["frames"] / rdt
            avg_kb = STREAM_STATS["bytes"] / STREAM_STATS["frames"] / 1024
            mbps = STREAM_STATS["bytes"] * 8 / rdt / 1e6
            log(
                f"stream relay: {fps:.1f} fps, avg {avg_kb:.0f} KB/frame, {mbps:.1f} Mbps",
                "INFO", save=False)
            STREAM_STATS.update(frames=0, bytes=0, t0=now)
        adt = now - AUDIO_STATS["t0"]
        if adt > 0 and (AUDIO_STATS["up_bytes"] > 0 or AUDIO_STATS["down_bytes"] > 0):
            up_kbps = AUDIO_STATS["up_bytes"] * 8 / adt / 1e3
            down_kbps = AUDIO_STATS["down_bytes"] * 8 / adt / 1e3
            log(
                f"audio relay: phone->PC {up_kbps:.0f} kbps | PC->phone {down_kbps:.0f} kbps",
                "INFO", save=False)
            AUDIO_STATS.update(up_bytes=0, down_bytes=0, t0=now)
