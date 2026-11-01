"""离线动作生成器：交互式输入英文 prompt -> SOMA delta npz，供 Godot 离线播放。

用法：
    1. conda pro 环境运行：python generate_motion_offline.py
    2. 模型加载一次后循环询问 prompt：输一行回车即生成，直接回车 / exit 退出
    3. Godot 侧由 embodiment.actions.play_motion_npz(path) 触发播放（经 /control 下发）

生成栈复用 ardy_api_server.py（同一套 SOMA 模型加载与自回归生成，导入无副作用，
它的 HTTP 服务只在其 __main__ 里启动），首次运行加载模型约 1 分钟。
输出 npz 为 SOMA delta 格式（soma_frames.save_delta_npz）：rot_deltas [T,23,4]
（驱动骨"T-pose→当前"世界增量，= SOMA 模型输出全局旋转直接抽取）/ root_positions /
feet / fps——Godot 端 load_npz_loop 直接入缓冲。文件名自动按 prompt + 时间戳生成。
"""
import os
import re
import time

MOTIONS_DIR = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "motions")

EXIT_WORDS = ("", "exit", "quit", "q")


def generate(api, prompt: str, output_path: str, duration: float) -> None:
    import numpy as np

    from soma_frames import drive_deltas_from_yup_globals, save_delta_npz

    model = api._state["model"]
    fps = float(model.motion_rep.fps)
    num_frames = int(duration * fps) // 4 * 4   # 帧数必须是 4 的倍数（token 对齐）

    api._cfg["prompt"] = prompt     # 离线生成直接写服务器的 prompt 配置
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
    names77 = api._state["names"]
    deltas = drive_deltas_from_yup_globals(merged["global_rot_mats"], names77)
    i_lf = names77.index("LeftFoot")
    i_rf = names77.index("RightFoot")
    feet = np.stack([merged["posed_joints"][:, i_lf],
                     merged["posed_joints"][:, i_rf]], axis=1)
    os.makedirs(os.path.dirname(output_path), exist_ok=True)
    save_delta_npz(output_path, deltas, merged["root_positions"], fps, feet)
    print(f"generate_motion_offline: saved {output_path} "
          f"({deltas.shape[0]} frames @ {fps:.0f} fps, SOMA delta npz)")


def output_path_for(prompt: str) -> str:
    slug = re.sub(r"[^\w]+", "_", prompt.lower()).strip("_")[:40]
    return os.path.join(
        MOTIONS_DIR,
        f"gen_{time.strftime('%Y%m%d_%H%M%S')}_{slug or 'motion'}.npz")


def main() -> None:
    import ardy_api_server as api   # 复用同一套模型栈（_load_once / _generate_window）

    api._load_once()
    while True:
        try:
            prompt = input("\nprompt（回车生成，直接回车/exit 退出）: ").strip()
        except (EOFError, KeyboardInterrupt):
            break
        if prompt.lower() in EXIT_WORDS:
            break
        try:
            duration = float(input("duration (秒): "))
        except (ValueError, EOFError, KeyboardInterrupt):
            print("generate_motion_offline: 无效的时长输入")
            continue
        path = output_path_for(prompt)
        try:
            generate(api, prompt, path, duration)
        except KeyboardInterrupt:
            # 中断本次生成但保留已加载的模型，回到询问循环
            print("generate_motion_offline: 已中断本次生成")


if __name__ == "__main__":
    main()
