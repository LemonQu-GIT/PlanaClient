"""手动切换模型渲染风格：三渲二（toon）/ 纯 unshaded 平光
=================================================
经 /control 总线给 Godot 广播 set_render_style，收到回报即切换成功，
即时生效、不用重启 Godot（启动默认值在 occlusion_manager.gd 的 TOON_SHADING）。

用法（PlanaServer 目录，conda pro 环境）：
  python send_render_style.py toon       # 手工三渲二（包裹漫反射 + toon ramp + 轮廓光）
  python send_render_style.py unshaded   # 纯 unshaded 平光（2026-09-26 定档旧观感）
  python send_render_style.py toon --port 8765

回报里是归一化后的风格：写错拼写（如 unsahded）会显示成 toon，便于发现。
超时未收到回报通常 = server.py 没在跑（连不上中继）或 Godot 没接入 /control。
"""

import argparse
import asyncio
import json

import websockets


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="切换 Plana 渲染风格：toon / unshaded")
    parser.add_argument("style", choices=["toon", "unshaded"], help="目标渲染风格")
    parser.add_argument("--port", type=int, default=8765, help="中继端口（默认 8765）")
    return parser.parse_args()


async def main() -> None:
    args = parse_args()
    url = f"ws://127.0.0.1:{args.port}/control"
    try:
        async with websockets.connect(url) as ws:
            await ws.send(json.dumps({"type": "set_render_style", "style": args.style}))
            # 等 Godot 回报；期间可能先收到 control_presence 等无关广播，逐条过滤
            try:
                while True:
                    message = await asyncio.wait_for(ws.recv(), timeout=3.0)
                    payload = json.loads(message)
                    if payload.get("type") == "set_render_style_result":
                        print(f"已切换: {payload.get('style')}")
                        return
            except asyncio.TimeoutError:
                print("超时未收到回报：中继在线但 Godot 未接入 /control")
    except (OSError, websockets.exceptions.WebSocketException) as error:
        print(f"连不上中继 {url}：{error}（server.py 没在跑？）")


if __name__ == "__main__":
    asyncio.run(main())
