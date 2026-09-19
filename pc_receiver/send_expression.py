"""手动测试表情控制：连接 server 的 /control 总线，把命令转发给 Godot。

用法（在 pc_receiver 目录，先启动 server.py 和 Godot）：
    python send_expression.py なごみ            # 微笑拉满（立即）
    python send_expression.py なごみ 1.0 0.8    # 0.8 秒渐变到满
    python send_expression.py なごみ 0.0 1.2    # 1.2 秒渐变回 0

可选形态键见 godot_ar/expression_catalog.gd（常用：なごみ 微笑、笑い 大笑、
怒り 生气眉、びっくり 吃惊、はぅ 委屈、Blush 1 脸红、あ 张嘴）。
Godot 执行后会回报结果，本脚本等待并打印（最多 2 秒）。
"""
import asyncio
import json
import sys

import websockets

CONTROL_URI = "ws://127.0.0.1:8765/control"


async def main() -> None:
    if len(sys.argv) < 2 or len(sys.argv) > 4:
        print(__doc__)
        sys.exit(1)
    shape = sys.argv[1]
    value = float(sys.argv[2]) if len(sys.argv) > 2 else 1.0
    duration = float(sys.argv[3]) if len(sys.argv) > 3 else 0.0

    async with websockets.connect(CONTROL_URI) as ws:
        command = {"type": "set_expression", "shape": shape,
                   "value": value, "duration": duration}
        await ws.send(json.dumps(command, ensure_ascii=False))
        print(f"sent: {command}")
        while True:
            try:
                reply = await asyncio.wait_for(ws.recv(), timeout=2.0)
            except asyncio.TimeoutError:
                print("(2s 内没有收到回报：Godot 是否已启动并连上 /control？)")
                return
            print("reply:", reply)


if __name__ == "__main__":
    asyncio.run(main())
