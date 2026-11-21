import json
import subprocess
from pathlib import Path

# 本脚本在 PlanaServer/ 下：配置/引擎/工程全部按脚本自身位置解析，
# 与启动时的工作目录无关
_PLANA_SERVER = Path(__file__).resolve().parent
CONFIG_PATH = _PLANA_SERVER / "configs" / "config.json"
GODOT_EXECUTABLE = _PLANA_SERVER / "engine" / "Godot_v4.7.2-stable_win64.exe"
GODOT_PROJECT_PATH = _PLANA_SERVER / "godot_ar"


def _ar_args(ar_cfg: dict) -> list[str]:
    # AR 多模型（2026-11-21）：config.json 的 ar 段经命令行 user args 传给
    # receiver.gd（-- 后的参数）。models/primary 对应 model_profiles.gd 的 id，
    # positions 是各模型的默认摆放（x,z 为世界坐标，yaw 度；y 由深度贴地维护）。
    models = list(ar_cfg.get("models") or ["plana"])
    args = ["--", f"--models={','.join(models)}"]
    args.append(f"--primary={ar_cfg.get('primary') or models[0]}")
    homes = []
    for mid, pos in (ar_cfg.get("positions") or {}).items():
        if mid in models:
            homes.append(f"{mid}:{float(pos.get('x', 0))},{float(pos.get('z', 0))},{float(pos.get('yaw_deg', 0))}")
    if homes:
        args.append("--homes=" + ";".join(homes))
    return args


def run_godot():
    ar_cfg = {}
    try:
        ar_cfg = json.loads(CONFIG_PATH.read_text(encoding="utf-8")).get("ar", {}) or {}
    except (OSError, ValueError) as e:
        print(f"config.json 读取失败（按默认单模型普拉娜启动）: {e}")

    try:
        subprocess.run([str(GODOT_EXECUTABLE), "--path",
                        str(GODOT_PROJECT_PATH), *_ar_args(ar_cfg)], check=True)
    except subprocess.CalledProcessError as e:
        print(f"Godot exited with an error: {e}")
    except FileNotFoundError:
        print(f"Godot executable not found: {GODOT_EXECUTABLE}")


if __name__ == "__main__":
    run_godot()
