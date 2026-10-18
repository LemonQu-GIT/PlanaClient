"""Windows desktop shell for Plana Desktop, backed by WebView2 via pywebview."""

from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import ctypes
from ctypes import wintypes
import threading


ROOT = Path(__file__).resolve().parent
_window_procedures = {}


def install_window_behavior(window):
    """Add native resize hit targets and smooth DWM rounded corners."""
    native = window.native
    hwnd = wintypes.HWND(native.Handle.ToInt32())
    user32 = ctypes.WinDLL("user32", use_last_error=True)
    comctl32 = ctypes.WinDLL("comctl32", use_last_error=True)

    hit_test = ctypes.WINFUNCTYPE(
        ctypes.c_ssize_t,
        wintypes.HWND,
        wintypes.UINT,
        ctypes.c_size_t,
        ctypes.c_ssize_t,
        ctypes.c_size_t,
        ctypes.c_size_t,
    )
    def_subclass_proc = comctl32.DefSubclassProc
    def_subclass_proc.argtypes = (
        wintypes.HWND, wintypes.UINT, ctypes.c_size_t, ctypes.c_ssize_t
    )
    def_subclass_proc.restype = ctypes.c_ssize_t
    set_window_subclass = comctl32.SetWindowSubclass
    set_window_subclass.argtypes = (
        wintypes.HWND, hit_test, ctypes.c_size_t, ctypes.c_size_t
    )
    set_window_subclass.restype = wintypes.BOOL

    get_window_rect = user32.GetWindowRect
    get_window_rect.argtypes = (wintypes.HWND, ctypes.POINTER(wintypes.RECT))
    get_window_rect.restype = wintypes.BOOL
    is_zoomed = user32.IsZoomed
    is_zoomed.argtypes = (wintypes.HWND,)
    is_zoomed.restype = wintypes.BOOL
    get_dpi = user32.GetDpiForWindow
    get_dpi.argtypes = (wintypes.HWND,)
    get_dpi.restype = wintypes.UINT

    get_window_long = user32.GetWindowLongPtrW
    get_window_long.argtypes = (wintypes.HWND, ctypes.c_int)
    get_window_long.restype = ctypes.c_ssize_t
    set_window_long = user32.SetWindowLongPtrW
    set_window_long.argtypes = (wintypes.HWND, ctypes.c_int, ctypes.c_ssize_t)
    set_window_long.restype = ctypes.c_ssize_t
    set_window_pos = user32.SetWindowPos
    set_window_pos.argtypes = (
        wintypes.HWND, wintypes.HWND, ctypes.c_int, ctypes.c_int,
        ctypes.c_int, ctypes.c_int, wintypes.UINT
    )
    set_window_pos.restype = wintypes.BOOL
    dwm_set_window_attribute = ctypes.WinDLL("dwmapi", use_last_error=True).DwmSetWindowAttribute
    dwm_set_window_attribute.argtypes = (
        wintypes.HWND, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD
    )
    dwm_set_window_attribute.restype = ctypes.c_long

    WM_NCHITTEST = 0x0084
    WM_NCCALCSIZE = 0x0083
    WM_SIZE = 0x0005
    WM_SIZE_MAXIMIZED = 2
    WM_SIZE_MINIMIZED = 1

    # Keep native resize hit targets without restoring a visible title bar.
    GWL_STYLE = -16
    WS_THICKFRAME = 0x00040000
    SWP_NOSIZE, SWP_NOMOVE, SWP_NOZORDER = 0x0001, 0x0002, 0x0004
    SWP_NOACTIVATE, SWP_FRAMECHANGED = 0x0010, 0x0020
    style = get_window_long(hwnd, GWL_STYLE)
    set_window_long(hwnd, GWL_STYLE, style | WS_THICKFRAME)
    set_window_pos(
        hwnd, None, 0, 0, 0, 0,
        SWP_NOSIZE | SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED,
    )
    no_border = ctypes.c_int(0xFFFFFFFE)  # DWMWA_COLOR_NONE
    dwm_set_window_attribute(hwnd, 34, ctypes.byref(no_border), ctypes.sizeof(no_border))
    rounded = ctypes.c_int(2)  # DWMWCP_ROUND: let DWM draw antialiased corners
    dwm_set_window_attribute(hwnd, 33, ctypes.byref(rounded), ctypes.sizeof(rounded))

    # pywebview enables DWM non-client rendering for borderless windows
    # (`shadow=True`). When "show accent color on title bars and window borders"
    # is on, Windows then paints a thick accent-colored strip across the top
    # edge. Turn non-client rendering off: DWM still draws the drop shadow and
    # rounded corners, but the accent strip is gone.
    no_nc_rendering = ctypes.c_int(1)  # DWMNCRP_DISABLED
    dwm_set_window_attribute(
        hwnd, 2, ctypes.byref(no_nc_rendering), ctypes.sizeof(no_nc_rendering)
    )

    def native_proc(callback_hwnd, message, wparam, lparam, subclass_id, ref_data):
        if message == WM_NCCALCSIZE:
            # Expand the client area over the non-client frame so no accent-colored
            # resize border peeks through along the top edge.
            return 0

        if message == WM_NCHITTEST:
            rect = wintypes.RECT()
            if get_window_rect(callback_hwnd, ctypes.byref(rect)):
                scale = get_dpi(callback_hwnd) / 96.0
                x = ctypes.c_short(lparam & 0xFFFF).value - rect.left
                y = ctypes.c_short((lparam >> 16) & 0xFFFF).value - rect.top
                width, height = rect.right - rect.left, rect.bottom - rect.top
                edge = max(8, round(12 * scale))
                if not is_zoomed(callback_hwnd) and (
                    x < edge or x >= width - edge or y < edge or y >= height - edge
                ):
                    # Keep resize input in the WebView so its pointer handler can
                    # resize without restoring any visible non-client frame.
                    return 1  # HTCLIENT

        result = def_subclass_proc(callback_hwnd, message, wparam, lparam)
        if message == WM_SIZE and wparam != WM_SIZE_MINIMIZED:
            corner_preference = ctypes.c_int(1 if wparam == WM_SIZE_MAXIMIZED or is_zoomed(callback_hwnd) else 2)
            dwm_set_window_attribute(
                callback_hwnd, 33, ctypes.byref(corner_preference), ctypes.sizeof(corner_preference)
            )
        return result

    callback = hit_test(native_proc)
    subclass_id = id(window) & 0xFFFFFFFF
    if not set_window_subclass(hwnd, callback, subclass_id, 0):
        raise ctypes.WinError(ctypes.get_last_error())
    _window_procedures[hwnd.value] = callback
    initial_corner = ctypes.c_int(1 if is_zoomed(hwnd) else 2)
    dwm_set_window_attribute(hwnd, 33, ctypes.byref(initial_corner), ctypes.sizeof(initial_corner))


class DesktopHandler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(ROOT), **kwargs)

    def log_message(self, fmt, *args):
        pass


class WindowApi:
    def __init__(self):
        self._window = None

    def close_window(self):
        if self._window:
            self._window.destroy()

    def minimize_window(self):
        if self._window:
            self._window.minimize()

    def begin_window_drag(self, screen_x, screen_y, pointer_x, pointer_y):
        if not self._window:
            return {"offset_x": 0, "offset_y": 0}

        window = self._window
        hwnd = wintypes.HWND(window.native.Handle.ToInt32())
        if ctypes.windll.user32.IsZoomed(hwnd):
            maximized_width = max(1, window.width)
            horizontal_ratio = max(0.0, min(1.0, pointer_x / maximized_width))
            vertical_offset = max(0, min(round(pointer_y), 48))
            window.restore()
            restored_width = window.width
            offset_x = round(horizontal_ratio * restored_width)
            offset_y = vertical_offset
            window.move(round(screen_x - offset_x), round(screen_y - offset_y))
        else:
            offset_x = round(screen_x - window.x)
            offset_y = round(screen_y - window.y)

        return {"offset_x": offset_x, "offset_y": offset_y}

    def move_window(self, x, y):
        if self._window:
            self._window.move(round(x), round(y))

    def begin_window_resize(self, edges):
        if not self._window:
            return {"maximized": True}
        hwnd = wintypes.HWND(self._window.native.Handle.ToInt32())
        if ctypes.windll.user32.IsZoomed(hwnd):
            return {"maximized": True}
        return {
            "maximized": False,
            "width": self._window.width,
            "height": self._window.height,
            "anchor_east": "left" in edges,
            "anchor_south": "top" in edges,
        }

    def resize_window(self, width, height, anchor_east, anchor_south):
        if not self._window:
            return
        from webview.window import FixPoint

        fix_point = FixPoint.EAST if anchor_east else FixPoint.WEST
        fix_point |= FixPoint.SOUTH if anchor_south else FixPoint.NORTH
        width = max(self._window.min_size[0], round(width))
        height = max(self._window.min_size[1], round(height))
        self._window.resize(width, height, fix_point)

    def toggle_maximize(self):
        if not self._window:
            return False
        hwnd = wintypes.HWND(self._window.native.Handle.ToInt32())
        if ctypes.windll.user32.IsZoomed(hwnd):
            self._window.restore()
            return False
        else:
            self._window.maximize()
            return True


def main():
    try:
        import webview
    except ImportError as exc:
        raise SystemExit(
            "pywebview is not installed. Run start.bat to create the app environment."
        ) from exc

    api = WindowApi()
    server = ThreadingHTTPServer(("127.0.0.1", 0), DesktopHandler)
    host, port = server.server_address
    threading.Thread(target=server.serve_forever, daemon=True).start()

    window = webview.create_window(
        "Plana Desktop",
        url=f"http://{host}:{port}/",
        js_api=api,
        width=1280,
        height=760,
        min_size=(900, 600),
        frameless=True,
        easy_drag=False,
        shadow=True,
        background_color="#f3f5f8",
        text_select=True,
    )
    api._window = window

    def configure_native_window():
        # Load pythonnet's System module dynamically; it is supplied by the
        # WebView2 runtime environment rather than as a Python package.
        import importlib

        Action = importlib.import_module("System").Action

        window.native.Invoke(Action(lambda: install_window_behavior(window)))

    window.events.shown += configure_native_window
    try:
        webview.start(gui="edgechromium")
    finally:
        server.shutdown()
        server.server_close()


if __name__ == "__main__":
    main()
