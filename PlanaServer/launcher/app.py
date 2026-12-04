"""TUI 主应用：安装视图 + 一键运行视图。

界面约定（无 emoji，圆角边框）：
  安装视图   左：安装项清单（勾选/置灰）  右：详情与安装进度/日志
  运行视图   左：进程清单（勾选启动项）    右：选中进程的日志面板（可滚动）
  底部       按键提示条；Tab 在两个视图间切换；Q 退出（确认弹窗）

交互：键盘（方向键/Space/Enter/Esc/Tab/翻页）与鼠标（点击选择、滚轮滚动）。
"""
from __future__ import annotations

import queue
import threading
import time

from launcher import ui
from launcher.ui import (
    Canvas, Terminal, ConsoleInput, Event,
    C_BORDER, C_BORDER_HI, C_TITLE, C_TEXT, C_DIM, C_DIMMER, C_ACCENT,
    C_OK, C_WARN, C_ERR, C_BAR, C_BAR_BG, clip, text_width,
)
from launcher.tasks import TaskContext, TaskCancelled, build_items
from launcher.runner import ProcessManager

BG_ROW = "\x1b[48;5;235m"          # 光标行底色
BG_PANEL = "\x1b[48;5;233m"        # 整体内容底色
FRAME_INTERVAL = 0.12              # 进度类重绘节流（秒）


class App:
    def __init__(self, term: Terminal, console_input: ConsoleInput):
        self.term = term
        self.console_input = console_input
        self.items = build_items()
        self.item_status: dict[str, tuple[bool, str]] = {}
        self.status_ready = False
        self.selected = {item.id: True for item in self.items}
        self.reinstall: set[str] = set()      # 用户手动动过的项（勾上=重装）
        self.cursor = 0
        self.list_scroll = 0
        self._run_scroll = 0

        self.manager = ProcessManager()
        self.run_cursor = 0
        self.run_selected = {spec.key: True for spec in self.manager.specs}
        self.log_scroll: dict[str, int | None] = {}   # None=跟随 / 距底行数
        self.starting_thread: threading.Thread | None = None

        self.view = "install"
        self.task: TaskContext | None = None
        self.task_queue: list = []
        self.task_done = 0
        self.task_total = 0
        self.task_thread: threading.Thread | None = None

        self.regions: dict[tuple[int, int], tuple[str, str]] = {}
        self.frame_dirty = True
        self.quit_confirm = False
        self.exit = False
        self.notices: list[str] = []          # 启动器提示（不安装可装项等）
        self._detect_thread = threading.Thread(target=self._detect_all,
                                               daemon=True)
        self._detect_thread.start()

    # ------------------------------------------------------------ 检测 ----

    def _detect_all(self) -> None:
        for item in self.items:
            self._check_item(item)
        self.status_ready = True
        self.frame_dirty = True

    def _check_item(self, item) -> None:
        try:
            installed, detail = item.check()
        except Exception as error:
            installed, detail = False, str(error)
        self.item_status[item.id] = (installed, detail)
        # 没被用户动过的项：未安装的默认勾上（默认全选），已安装的取消勾选
        # （置灰显示；用户按 Space 重新勾上 = 重装）
        if item.id not in self.reinstall and item.available:
            self.selected[item.id] = not installed
        self.frame_dirty = True

    # ------------------------------------------------------------ 安装 ----

    def start_install(self) -> None:
        if self.task_thread and self.task_thread.is_alive():
            return
        jobs = []
        for item in self.items:
            if not self.selected.get(item.id) or not item.available:
                continue
            installed, _ = self.item_status.get(item.id, (False, ""))
            if installed and item.id not in self.reinstall:
                continue            # 已安装且没手动勾选 = 跳过
            jobs.append(item)
        if not jobs:
            self.notices.append("没有要安装的项。已安装的项想重装：先按 Space 勾上。")
            self.frame_dirty = True
            return
        self.task_queue = list(jobs)
        self.task_total = len(jobs)
        self.task_done = 0
        self.task_thread = threading.Thread(target=self._install_worker,
                                            daemon=True)
        self.task_thread.start()
        self.frame_dirty = True

    def _install_worker(self) -> None:
        while self.task_queue:
            item = self.task_queue.pop(0)
            ctx = TaskContext(item.title)
            self.task = ctx
            try:
                item.install(ctx)
                ctx.state = "ok"
                ctx.progress(1.0, "完成")
            except TaskCancelled:
                ctx.state = "fail"
                ctx.note = "已取消"
                ctx.log("已取消", "warn")
            except Exception as error:
                ctx.state = "fail"
                ctx.note = str(error)
                ctx.log(f"失败：{error}", "err")
            self.task_done += 1
            self.task = None
            self._check_item(item)
            self.frame_dirty = True
        self.task_total = 0
        self.task_done = 0
        self.frame_dirty = True

    def cancel_install(self) -> None:
        if self.task is not None:
            self.task.cancelled = True
            self.frame_dirty = True

    # ------------------------------------------------------------ 运行 ----

    def start_selected_processes(self) -> None:
        if self.starting_thread and self.starting_thread.is_alive():
            return
        keys = [spec.key for spec in self.manager.specs
                if self.run_selected.get(spec.key)
                and self.manager.procs[spec.key].available()
                and not self.manager.alive(spec.key)]
        if not keys:
            self.notices.append("没有可启动的勾选项（不可用的项已跳过；运行中的不会重复启动）。")
            self.frame_dirty = True
            return
        self.starting_thread = threading.Thread(
            target=self.manager.start_selected, args=(keys,), daemon=True)
        self.starting_thread.start()
        self.frame_dirty = True

    def restart_focused(self) -> None:
        key = self.manager.specs[self.run_cursor].key
        proc = self.manager.procs[key]
        if proc.process is not None and proc.process.poll() is None:
            self.manager.stop(key)
            deadline = time.monotonic() + 5
            while proc.process.poll() is None and time.monotonic() < deadline:
                time.sleep(0.05)
        self.manager.start(key)
        self.frame_dirty = True

    # ------------------------------------------------------------ 事件 ----

    def handle_event(self, event: Event) -> None:
        if event.kind == "resize":
            self.frame_dirty = True
            return
        if event.kind == "move":
            return
        if event.kind == "wheel":
            self._handle_wheel(event)
            return
        if event.kind == "click":
            action = self.regions.get((event.x, event.y))
            if action:
                self._handle_click(action[0], action[1])
            return
        if event.kind != "key":
            return
        key = event.key
        if self.quit_confirm:
            if key == "ENTER":
                self.exit = True
            elif key in ("ESC", "q", "Q"):
                self.quit_confirm = False
                self.frame_dirty = True
            return
        if key in ("q", "Q"):
            self.quit_confirm = True
            self.frame_dirty = True
            return
        if key in ("TAB", "1", "2"):
            if key == "1":
                self.view = "install"
            elif key == "2":
                self.view = "run"
            else:
                self.view = "run" if self.view == "install" else "install"
            self.frame_dirty = True
            return
        if self.view == "install":
            self._handle_install_key(key)
        else:
            self._handle_run_key(key)

    def _handle_install_key(self, key: str) -> None:
        count = len(self.items)
        if key == "UP":
            self.cursor = (self.cursor - 1) % count
        elif key == "DOWN":
            self.cursor = (self.cursor + 1) % count
        elif key == "HOME":
            self.cursor = 0
        elif key == "END":
            self.cursor = count - 1
        elif key in ("PGUP", "PGDN"):
            step = 8
            self.cursor = max(0, min(
                count - 1, self.cursor + (step if key == "PGDN" else -step)))
        elif key == "SPACE":
            item = self.items[self.cursor]
            if item.available:
                self.selected[item.id] = not self.selected.get(item.id, False)
                self.reinstall.add(item.id)
        elif key == "ENTER":
            self.start_install()
        elif key == "ESC":
            self.cancel_install()
        else:
            return
        self.frame_dirty = True

    def _handle_run_key(self, key: str) -> None:
        count = len(self.manager.specs)
        if key == "UP":
            self.run_cursor = (self.run_cursor - 1) % count
        elif key == "DOWN":
            self.run_cursor = (self.run_cursor + 1) % count
        elif key == "HOME":
            self.run_cursor = 0
        elif key == "END":
            key_focus = self.manager.specs[self.run_cursor].key
            self.log_scroll[key_focus] = None      # 回到底部跟随
        elif key in ("PGUP", "PGDN"):
            self._scroll_log(10 if key == "PGUP" else -10)
            return
        elif key == "SPACE":
            spec = self.manager.specs[self.run_cursor]
            if self.manager.procs[spec.key].available():
                self.run_selected[spec.key] = not self.run_selected.get(
                    spec.key, False)
        elif key == "ENTER":
            self.start_selected_processes()
        elif key in ("s", "S"):
            threading.Thread(target=self.manager.stop_all, daemon=True).start()
        elif key in ("r", "R"):
            threading.Thread(target=self.restart_focused, daemon=True).start()
        else:
            return
        self.frame_dirty = True

    def _handle_wheel(self, event: Event) -> None:
        x = event.x
        if x < (46 if self.view == "install" else 34):
            if self.view == "install":
                self.cursor = max(0, min(len(self.items) - 1,
                                         self.cursor - event.wheel))
            else:
                self.run_cursor = max(0, min(len(self.manager.specs) - 1,
                                             self.run_cursor - event.wheel))
        else:
            self._scroll_log(3 * event.wheel)      # wheel=+1 向上回看
        self.frame_dirty = True

    def _scroll_log(self, delta: int) -> None:
        """delta>0 向上回看，delta<0 向底部走；到 0 恢复跟随。"""
        if self.view != "run":
            return
        key = self.manager.specs[self.run_cursor].key
        current = self.log_scroll.get(key)
        if current is None:
            current = 0
        current = max(0, current + delta)
        self.log_scroll[key] = current if current > 0 else None
        self.frame_dirty = True

    def _handle_click(self, action: str, arg: str) -> None:
        if action == "tab":
            self.view = arg
        elif action == "item_row":
            self.cursor = int(arg)
        elif action == "item_check":
            self.cursor = int(arg)
            item = self.items[self.cursor]
            if item.available:
                self.selected[item.id] = not self.selected.get(item.id, False)
                self.reinstall.add(item.id)
        elif action == "proc_row":
            self.run_cursor = int(arg)
        elif action == "proc_check":
            self.run_cursor = int(arg)
            spec = self.manager.specs[self.run_cursor]
            if self.manager.procs[spec.key].available():
                self.run_selected[spec.key] = not self.run_selected.get(
                    spec.key, False)
        elif action == "install_btn":
            self.start_install()
        elif action == "cancel_btn":
            self.cancel_install()
        elif action == "start_btn":
            self.start_selected_processes()
        elif action == "stop_btn":
            threading.Thread(target=self.manager.stop_all, daemon=True).start()
        elif action == "restart_btn":
            threading.Thread(target=self.restart_focused, daemon=True).start()
        self.frame_dirty = True

    # ------------------------------------------------------------ 绘制 ----

    def draw(self) -> None:
        cols, rows = self.term.size()
        if cols < 96 or rows < 24:
            self.term.write("\x1b[H\x1b[2J" + C_ERR +
                            "终端窗口太小（至少 96x24），请拉大窗口。\x1b[0m")
            return
        canvas = Canvas(cols, rows)
        canvas.fill(0, 0, cols, rows, " ", BG_PANEL)
        self.regions = {}
        self._draw_frame(canvas, cols, rows)
        self.term.write("\x1b[H" + canvas.render())

    def _draw_frame(self, canvas: Canvas, cols: int, rows: int) -> None:
        canvas.box(0, 0, cols, rows, "", C_BORDER)
        canvas.put(2, 0, " PlanaClient 控制台 ", C_TITLE)
        # 视图切换页签（嵌在顶边右侧，可点击）
        x = cols - 3
        for name, label in (("run", " 一键运行 "), ("install", " 安装 ")):
            label_w = text_width(label)
            x -= label_w
            active = self.view == name
            canvas.put(x, 0, label, C_ACCENT if active else C_DIM)
            for column in range(x, x + label_w):
                self.regions[(column, 0)] = ("tab", name)
            x -= 1
        content_top = 2
        content_h = rows - content_top - 2
        if self.view == "install":
            self._draw_install(canvas, cols, rows, content_top, content_h)
            hints = ("↑↓ 选择   Space 勾选（已装=重装）   Enter 安装   "
                     "Esc 取消安装   Tab 一键运行   Q 退出")
        else:
            self._draw_run(canvas, cols, rows, content_top, content_h)
            hints = ("↑↓ 进程   Space 勾选   Enter 启动   s 停止全部   "
                     "r 重启当前   PgUp/PgDn 日志   Tab 安装   Q 退出")
        # 底部分隔条 + 按键提示
        canvas.put(1, rows - 2, "─" * (cols - 2), C_BORDER)
        canvas.put(3, rows - 2, clip(hints, cols - 8), C_DIM)
        if self.quit_confirm:
            self._draw_quit_modal(canvas, cols, rows)

    # ---------------------------------------------------------- 安装视图 ----

    def _draw_install(self, canvas: Canvas, cols: int, rows: int,
                      top: int, height: int) -> None:
        left_w = 46
        canvas.box(1, top, left_w, height, " 安装项目 ", C_BORDER_HI)
        right_box_x = left_w + 2
        canvas.box(right_box_x, top, cols - right_box_x - 1, height,
                   " 详情 / 进度 ", C_BORDER)
        right_x = right_box_x + 2
        inner_x, inner_w = 3, left_w - 4
        visible = height - 2
        self.cursor = max(0, min(self.cursor, len(self.items) - 1))
        if self.cursor < self.list_scroll:
            self.list_scroll = self.cursor
        if self.cursor >= self.list_scroll + visible:
            self.list_scroll = self.cursor - visible + 1
        queued = {item.id for item in self.task_queue}
        for row in range(visible):
            index = self.list_scroll + row
            if index >= len(self.items):
                break
            item = self.items[index]
            y = top + 1 + row
            installed, _ = self.item_status.get(item.id, (False, ""))
            focused = index == self.cursor
            mark = "[x]" if self.selected.get(item.id) else "[ ]"
            tag = ""
            if not item.available:
                tag = "不可用"
            elif installed:
                tag = "已安装"
            elif item.id in queued:
                tag = "排队中"
            tag_w = text_width(tag) + 1 if tag else 0
            title_w = inner_w - tag_w
            if focused:      # 整行铺光标底色（含标签与空白）
                canvas.fill(inner_x - 1, y, inner_w + 2, 1, " ", BG_ROW)
            if not item.available:
                canvas.put(inner_x, y,
                           clip(f" - {item.title}", title_w),
                           C_DIM + (BG_ROW if focused else ""))
            else:
                style = C_DIMMER if installed else C_TEXT
                if focused:
                    style += BG_ROW
                canvas.put(inner_x, y, clip(f"{mark} {item.title}", title_w),
                           style)
            if tag:
                canvas.put(inner_x + inner_w - text_width(tag), y, tag,
                           C_OK if installed else
                           (C_DIM if not item.available else C_ACCENT))
            for column in range(inner_x - 1, inner_x + inner_w):
                self.regions[(column, y)] = \
                    ("item_check" if column < inner_x + 3 else "item_row",
                     str(index))

        # 右栏：详情 + 队列 + 进度 + 日志
        right_w = cols - right_x - 2
        item = self.items[self.cursor]
        installed, _ = self.item_status.get(item.id, (False, ""))
        y = top + 1
        state = "已安装" if installed else \
            ("不可用" if not item.available else "未安装")
        state_style = C_OK if installed else \
            (C_DIM if not item.available else C_WARN)
        canvas.put(right_x, y, clip(item.title, right_w - 2), C_TITLE)
        canvas.put(right_x + right_w - text_width(state) - 2, y, state,
                   state_style)
        canvas.put(right_x, y + 1, clip(item.note, right_w - 2), C_DIM)
        if not item.available and item.unavailable_note:
            canvas.put(right_x, y + 2,
                       clip(item.unavailable_note, right_w - 2), C_ERR)
        y += 3
        if self.task_total:
            current = clip(self.task.title if self.task else "准备中…",
                           max(10, right_w - 22))
            canvas.put(right_x, y,
                       f"队列 {self.task_done}/{self.task_total}  当前：{current}",
                       C_ACCENT)
            y += 1
        task = self.task
        if task is not None:
            self._draw_bar(canvas, right_x, y, max(12, right_w - 4),
                           task.ratio, task.note)
            y += 2
            for text, log_style in task.lines[-max(3, top + height - 2 - y):]:
                if y >= top + height - 1:
                    break
                style = {"out": C_TEXT, "dim": C_DIM, "err": C_ERR,
                         "warn": C_WARN}.get(log_style, C_TEXT)
                canvas.put(right_x, y, clip(text, right_w - 2), style)
                y += 1
        else:
            if self.status_ready:
                ok = sum(1 for entry in self.items
                         if self.item_status.get(entry.id, (False, ""))[0])
                canvas.put(right_x, y,
                           f"共 {len(self.items)} 项，已安装 {ok} 项。"
                           f"按 Enter 安装勾选的未装项。", C_DIM)
            else:
                canvas.put(right_x, y, "正在检测本机已装组件...", C_DIM)
            y += 2
            for text in self.notices[-max(2, top + height - 2 - y):]:
                if y >= top + height - 1:
                    break
                canvas.put(right_x, y, clip(text, right_w - 2), C_WARN)
                y += 1
            if y < top + height - 1 and self.status_ready:
                label = " [Enter] 开始安装 "
                button_y = top + height - 2
                canvas.put(right_x, button_y, label, C_ACCENT)
                for column in range(right_x, right_x + text_width(label)):
                    self.regions[(column, button_y)] = ("install_btn", "")

    @staticmethod
    def _draw_bar(canvas: Canvas, x: int, y: int, width: int, ratio: float,
                  note: str) -> None:
        if ratio < 0:
            phase = int(time.monotonic() * 6) % max(1, width - 8)
            canvas.put(x, y, "░" * (width - 2), C_BAR_BG)
            canvas.put(x + 2 + phase, y, "███", C_BAR)
        else:
            filled = int(round(ratio * (width - 2)))
            canvas.put(x, y, "█" * filled, C_BAR)
            canvas.put(x + filled, y, "░" * (width - 2 - filled), C_BAR_BG)
        canvas.put(x + width - 1, y, clip(note, 60), C_DIM)

    # ----------------------------------------------------------- 运行视图 ----

    def _draw_run(self, canvas: Canvas, cols: int, rows: int,
                  top: int, height: int) -> None:
        left_w = 34
        canvas.box(1, top, left_w, height, " 进程 ", C_BORDER_HI)
        right_box_x = left_w + 2
        canvas.box(right_box_x, top, cols - right_box_x - 1, height, "",
                   C_BORDER)
        right_x = right_box_x + 2
        inner_x, inner_w = 3, left_w - 4
        specs = self.manager.specs
        self.run_cursor = max(0, min(self.run_cursor, len(specs) - 1))
        visible = height - 2
        if self.run_cursor < self._run_scroll:
            self._run_scroll = self.run_cursor
        if self.run_cursor >= self._run_scroll + visible:
            self._run_scroll = self.run_cursor - visible + 1
        status_marks = {"running": ("●", C_OK), "starting": ("●", C_WARN),
                        "stopping": ("●", C_WARN), "exited": ("○", C_DIM),
                        "failed": ("×", C_ERR), "stopped": ("○", C_DIM)}
        for row in range(visible):
            index = self._run_scroll + row
            if index >= len(specs):
                break
            spec = specs[index]
            proc = self.manager.procs[spec.key]
            y = top + 1 + row
            focused = index == self.run_cursor
            available = proc.available()
            mark = "[x]" if self.run_selected.get(spec.key) else "[ ]"
            if not available:
                mark = " - "
            mark_char, mark_style = status_marks.get(proc.status, ("○", C_DIM))
            style = (C_DIM if not available else C_TEXT) + \
                (BG_ROW if focused else "")
            if focused:      # 整行铺光标底色
                canvas.fill(inner_x - 1, y, inner_w + 2, 1, " ", BG_ROW)
            canvas.put(inner_x, y, clip(f"{mark} {spec.title}", inner_w), style)
            canvas.put(inner_x + inner_w - 1, y, mark_char, mark_style)
            for column in range(inner_x - 1, inner_x + inner_w):
                self.regions[(column, y)] = \
                    ("proc_check" if column < inner_x + 3 else "proc_row",
                     str(index))

        # 右栏：标题行 + 日志
        spec = specs[self.run_cursor]
        proc = self.manager.procs[spec.key]
        right_w = cols - right_x - 2
        status_text = {"running": "运行中", "starting": "启动中",
                       "stopping": "停止中", "exited": "已退出",
                       "failed": "异常退出", "stopped": "已停止"}[proc.status]
        status_style = {"running": C_OK, "starting": C_WARN,
                        "stopping": C_WARN, "exited": C_DIM,
                        "failed": C_ERR, "stopped": C_DIM}[proc.status]
        canvas.put(right_x, top, f" {spec.title} ", C_TITLE)
        canvas.put(right_x + 2 + text_width(f" {spec.title} "), top, "",
                   C_BORDER)
        canvas.put(right_x + right_w - text_width(status_text) - 2, top,
                   status_text, status_style)
        body_y = top + 1
        if proc.reason:
            canvas.put(right_x, body_y,
                       clip(f"无法启动：{proc.reason}", right_w - 2), C_ERR)
            body_y += 1
        self._draw_log_lines(canvas, right_x, body_y, right_w,
                             top + height - 1 - body_y, proc, spec.key)
        if not proc.lines:
            hint = "（还没有输出：按 Enter 启动后，这个进程的日志会实时出现在这里）"
            canvas.put(right_x, body_y, clip(hint, right_w - 2), C_DIM)

    def _draw_log_lines(self, canvas: Canvas, x: int, y: int, width: int,
                        height: int, proc, key: str) -> None:
        inner_w = width - 2
        lines = list(proc.lines)
        total = len(lines)
        follow = self.log_scroll.get(key) is None
        offset = self.log_scroll.get(key) or 0
        offset = min(offset, max(0, total - 1))
        if follow:
            start = max(0, total - height)
        else:
            start = max(0, total - height - offset)
        end = min(total, start + height)
        for row, (stamp, segments) in enumerate(lines[start:end]):
            line_y = y + row
            prefix = clip(f"{stamp} ", inner_w)
            canvas.put(x, line_y, prefix, C_DIM)
            used = text_width(prefix)
            remaining = inner_w - used
            for text, style in segments:
                if remaining <= 0:
                    break
                piece = clip(text, remaining)
                if not piece:
                    continue
                canvas.put(x + used, line_y, piece, style or C_TEXT)
                step = text_width(piece)
                used += step
                remaining -= step
        if not follow and total:
            hint = f"-- 回看中（距底部 {offset} 行，End/滚到底 跟随） --"
            canvas.put(x, y + height - 1, clip(hint, inner_w), C_DIM)

    # ------------------------------------------------------------ 弹窗 ----

    def _draw_quit_modal(self, canvas: Canvas, cols: int, rows: int) -> None:
        w, h = 46, 7
        x = (cols - w) // 2
        y = (rows - h) // 2
        canvas.fill(x + 1, y + 1, w - 2, h - 2, " ", BG_PANEL)
        canvas.box(x, y, w, h, " 退出 ", C_BORDER_HI)
        canvas.put(x + 3, y + 2, "退出前会停止所有由启动器拉起的子进程。",
                   C_TEXT)
        canvas.put(x + 3, y + 4, "[Enter] 确认退出        [Esc] 返回",
                   C_ACCENT)

    # ------------------------------------------------------------ 主循环 ----

    def run(self) -> None:
        last_draw = 0.0
        while not self.exit:
            try:
                event = self.console_input.queue.get(timeout=0.08)
            except queue.Empty:
                event = None
            else:
                self.handle_event(event)
                while True:                    # 排空积压事件
                    try:
                        self.handle_event(
                            self.console_input.queue.get_nowait())
                    except queue.Empty:
                        break
            now = time.monotonic()
            active = (self.task is not None
                      or (self.starting_thread and self.starting_thread.is_alive())
                      or not self.status_ready)
            if self.frame_dirty or (active and now - last_draw >= FRAME_INTERVAL):
                self.draw()
                self.frame_dirty = False
                last_draw = now
        # 退出前：取消进行中的安装并等它收尾，再停掉所有子进程
        self.cancel_install()
        if self.task_thread and self.task_thread.is_alive():
            self.task_thread.join(10)
        self.manager.stop_all()
