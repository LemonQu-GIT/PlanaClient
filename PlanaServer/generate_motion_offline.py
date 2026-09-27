"""离线动作生成器：一段英文 prompt -> 动作 npz，供 Godot 离线播放（不占实时算力）。

用法：
    1. 改下面的 PROMPT / DURATION_SEC / OUTPUT_PATH
    2. conda pro 环境运行：python generate_motion_offline.py
    3. Godot 侧由 ai_main.play_motion_npz(path) 触发播放（经 /control 下发）

生成栈复用 ardy_api_server.py（同一套模型加载与自回归生成，导入无副作用，
它的 HTTP 服务只在其 __main__ 里启动），首次运行加载模型约 1 分钟。
输出 npz 含 global_rot_mats / root_positions / posed_joints / fps / text——
Godot 端 ardy_motion_client.gd::load_npz_loop 直接可读（posed_joints 供腿部 IK）。
"""
import os

PROMPT = "playing basketball, run forward, jump, do a between-the-legs dribble, then take a Three-step layup"
DURATION_SEC = 10.0    # 舞蹈时长（秒）；帧数会自动对齐到 4 的倍数
OUTPUT_PATH = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "motions", "ball.npz")


def main() -> None:
    import numpy as np
    import ardy_api_server as api   # 复用同一套模型栈（_load_once / _generate_window）

    api._load_once()
    model = api._state["model"]
    fps = float(model.motion_rep.fps)
    num_frames = int(DURATION_SEC * fps) // 4 * 4   # 帧数必须是 4 的倍数（token 对齐）

    api._cfg["prompt"] = PROMPT     # 离线生成直接写服务器的 prompt 配置
    motion_tensor = None
    chunks = []
    got = 0
    while got < num_frames:
        out, motion_tensor = api._generate_window(motion_tensor)
        chunks.append(out)
        got += int(len(out["root_positions"]))
        print(f"generate_motion_offline: {got}/{num_frames} frames")

    merged = {k: np.concatenate([c[k] for c in chunks], axis=0)[:num_frames]
              for k in chunks[0]}
    os.makedirs(os.path.dirname(OUTPUT_PATH), exist_ok=True)
    np.savez(OUTPUT_PATH, **merged, fps=np.asarray(fps),
             text=np.asarray(PROMPT))
    print(f"generate_motion_offline: saved {OUTPUT_PATH} "
          f"({merged['posed_joints'].shape[0]} frames @ {fps:.0f} fps)")


if __name__ == "__main__":
    main()
