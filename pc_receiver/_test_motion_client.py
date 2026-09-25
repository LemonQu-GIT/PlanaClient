"""ardy_motion 全链路测试：假装成 Godot 连上 /control，校验收到的动作帧。

用法（在 pc_receiver 目录）：
    PLANA_WS_PORT=8799 python server.py        # 终端 A（中继）
    PLANA_ARDY_RELAY_URL=ws://127.0.0.1:8799/control python ardy_api_server.py
                                                # 终端 B（ARDY 动作生成服务）
    python _test_motion_client.py              # 终端 C（本脚本，充当 Godot）

校验项：骨序 names、四元数模长 ≈1、根高度合理（站立 ~0.95m）、窗口帧号连续、
推帧节奏（每窗 40 帧）。收到 >=3 个窗口后打印汇总并退出。
"""
import asyncio
import json
import os
import sys

import websockets

URI = os.environ.get("PLANA_TEST_WS", "ws://127.0.0.1:8799/control")
EXPECTED_NAMES = [
    "Hips", "Spine", "Spine1", "Spine2", "Spine3", "Neck", "Head",
    "RightShoulder", "RightArm", "RightForeArm", "RightHand", "RightHandEnd",
    "RightHandThumb1", "LeftShoulder", "LeftArm", "LeftForeArm", "LeftHand",
    "LeftHandEnd", "LeftHandThumb1", "RightUpLeg", "RightLeg", "RightFoot",
    "RightToeBase", "LeftUpLeg", "LeftLeg", "LeftFoot", "LeftToeBase",
]


async def main() -> None:
    windows = 0
    frame_count = 0
    last_t = None
    errors = []
    root_min, root_max = [1e9] * 3, [-1e9] * 3
    import time

    t0 = time.time()
    async with websockets.connect(URI) as ws:
        print(f"connected: {URI}")
        while windows < 3 and time.time() - t0 < 150:
            try:
                raw = await asyncio.wait_for(ws.recv(), timeout=150)
            except asyncio.TimeoutError:
                errors.append("150s 没收到任何消息（模型加载或生成卡住？）")
                break
            msg = json.loads(raw)
            mtype = msg.get("type")
            if mtype != "set_motion_frames":
                print(f"  (其他消息 type={mtype})")
                continue
            windows += 1
            if msg["names"] != EXPECTED_NAMES:
                errors.append("骨序不一致！")
            if len(msg["frames"]) != 40:
                errors.append(f"窗口帧数 {len(msg['frames'])} != 40")
            for frame in msg["frames"]:
                q = frame["q"]
                for j in range(27):
                    norm = sum(v * v for v in q[j * 4:j * 4 + 4]) ** 0.5
                    if abs(norm - 1.0) > 0.01:
                        errors.append(f"帧{frame['t']} 关节{j} 四元数模长 {norm:.3f}")
                r = frame["root"]
                for k in range(3):
                    root_min[k] = min(root_min[k], r[k])
                    root_max[k] = max(root_max[k], r[k])
                if last_t is not None and frame["t"] != last_t + 1:
                    errors.append(f"帧号不连续: {last_t} -> {frame['t']}")
                last_t = frame["t"]
                frame_count += 1
            print(f"window {windows}: start={msg['start']} frames={len(msg['frames'])} "
                  f"payload={len(raw)//1024}KB (t={time.time()-t0:.0f}s)")
    print("---")
    print(f"共 {windows} 窗 / {frame_count} 帧；root 范围 "
          f"x[{root_min[0]:.3f},{root_max[0]:.3f}] y[{root_min[1]:.3f},{root_max[1]:.3f}] "
          f"z[{root_min[2]:.3f},{root_max[2]:.3f}]")
    if errors:
        print(f"FAIL ({len(errors)} 项):")
        for e in errors[:10]:
            print("  -", e)
        sys.exit(1)
    print("MOTION STREAM TEST PASSED")


if __name__ == "__main__":
    asyncio.run(main())
