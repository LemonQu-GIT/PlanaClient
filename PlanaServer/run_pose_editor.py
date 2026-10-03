import subprocess


def run_pose_editor():
    # 与 run_godot.py 同一套引擎/工程，只是把启动场景换成姿势调试编辑器
    godot_executable = "./PlanaServer/engine/Godot_v4.7.2-stable_win64.exe"
    godot_project_path = "./PlanaServer/godot_ar"

    try:
        subprocess.run([godot_executable, "--path", godot_project_path,
                        "res://pose_editor.tscn"], check=True)
    except subprocess.CalledProcessError as e:
        print(f"Godot exited with an error: {e}")
    except FileNotFoundError:
        print("Godot executable not found. Please ensure it is installed and in your PATH.")


if __name__ == "__main__":
    run_pose_editor()
