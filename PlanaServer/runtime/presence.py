"""在场（Presence）：她现在"在哪个世界能被看见"。

三种模式决定数字身体和输出路由的行为：

  ar       手机 /audio 在线（AR 里能看到她）→ 语音/表情可用，重任务让路
  desktop  PlanaDesktop 心跳新鲜（30s 内请求过 /api/state）→ 桌面气泡汇报
  away     都没有 → 数字身体继续干活，结果只进记忆/日志，重要的才发邮件

心跳来源：
  - 手机：relay.audio_relay.AUDIO_PHONES（现成的连接集合）
  - Godot：relay.control_channel.CONTROL_CLIENTS
  - 桌面：state/desktop.json 的 mtime（PlanaDesktop 的 server.py 每次
    /api/state 请求时写一下，见 runtime/state.py:mark_desktop_seen）
"""
import json
import time
from pathlib import Path

from relay import audio_relay, control_channel

DESKTOP_FRESH_SEC = 30.0


class Presence:
    def __init__(self, state):
        self.state = state
        self.mode = "away"
        self._mood = ""

    # ---- 查询 ----

    def phone_online(self) -> bool:
        return bool(audio_relay.AUDIO_PHONES)

    def godot_online(self) -> bool:
        return bool(control_channel.CONTROL_CLIENTS)

    def desktop_online(self) -> bool:
        path = self.state.dir / "desktop.json"
        try:
            stamp = float(json.loads(path.read_text("utf-8")).get("ts", 0))
        except (OSError, ValueError, TypeError):
            return False
        return (time.time() - stamp) <= DESKTOP_FRESH_SEC

    def compute_mode(self) -> str:
        if self.phone_online():
            return "ar"
        if self.desktop_online():
            return "desktop"
        return "away"

    def snapshot(self) -> dict:
        return {
            "mode": self.mode,
            "phone": self.phone_online(),
            "godot": self.godot_online(),
            "desktop": self.desktop_online(),
            "mood": self._mood,
        }

    def set_mood(self, text: str) -> None:
        self._mood = str(text or "")

    # ---- 后台循环 ----

    async def serve(self, interval: float = 2.0) -> None:
        import asyncio
        while True:
            self.mode = self.compute_mode()
            self.state.update("presence", **self.snapshot())
            await asyncio.sleep(interval)
