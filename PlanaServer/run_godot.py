import subprocess


def run_godot():
    # Replace with the path to your Godot executable if necessary
    godot_executable = "./PlanaServer/engine/Godot_v4.7.2-stable_win64.exe"
    # Replace with the path to your Godot project
    godot_project_path = "./PlanaServer/godot_ar"

    try:
        subprocess.run([godot_executable, "--path",
                       godot_project_path], check=True)
    except subprocess.CalledProcessError as e:
        print(f"Godot exited with an error: {e}")
    except FileNotFoundError:
        print("Godot executable not found. Please ensure it is installed and in your PATH.")


if __name__ == "__main__":
    run_godot()
