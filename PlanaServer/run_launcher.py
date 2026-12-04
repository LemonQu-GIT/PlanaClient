"""PlanaClient 一键启动器入口（纯标准库，无第三方依赖）。

用法：
    python run_launcher.py              # 交互 TUI（推荐用仓库根的 start.bat）
    python run_launcher.py --snapshot install|run [文件]
                                        # 无终端渲染一帧到文件（自检/CI 用）
"""
from __future__ import annotations

import re
import sys
import time
from pathlib import Path

SERVER_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SERVER_DIR))


def _snapshot(view: str, out_path: str, cols: int = 110, rows: int = 32) -> int:
    """无终端环境渲染一帧：把画布导出成纯文本，供自检与界面回归。"""
    import queue

    from launcher.app import App

    class FakeTerm:
        enabled = True

        def __init__(self):
            self.chunks: list[str] = []

        def size(self):
            return cols, rows

        def write(self, text):
            self.chunks.append(text)

    class FakeInput:
        def __init__(self):
            self.queue = queue.Queue()

    term, console_input = FakeTerm(), FakeInput()
    app = App(term, console_input)
    app.view = "run" if view == "run" else "install"
    app._detect_thread.join(300)            # 等检测完成（界面显示真实状态）
    app.frame_dirty = True
    app.draw()
    raw = "".join(term.chunks)
    Path(out_path + ".ansi").write_text(raw, encoding="utf-8")
    text = raw.replace("\x1b[H", "\n")
    text = re.sub(r"\x1b\[\d+;1H", "\n", text)
    text = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", text)
    Path(out_path).write_text(text, encoding="utf-8")
    print(f"快照已写入 {out_path}（{view}，{cols}x{rows}）")
    return 0


def main(argv: list[str]) -> int:
    if argv and argv[0] == "--snapshot":
        view = argv[1] if len(argv) > 1 else "install"
        out = argv[2] if len(argv) > 2 else f"launcher-snapshot-{view}.txt"
        return _snapshot(view, out)
    from launcher.ui import Terminal, ConsoleInput
    from launcher.app import App

    term = Terminal()
    if not term.enter():
        time.sleep(2)
        return 1
    console_input = ConsoleInput()
    console_input.start()
    app = App(term, console_input)
    code = 0
    try:
        app.run()
    except KeyboardInterrupt:
        pass
    finally:
        console_input.stop()
        term.leave()
        print("启动器已退出。")
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
