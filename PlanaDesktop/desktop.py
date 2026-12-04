"""Windows desktop shell for Plana Desktop, backed by WebView2 via pywebview.

同时是 PlanaServer 状态快照的只读网关：

    GET  /api/state            PlanaServer/state/state.json（并刷新桌面心跳）
    GET  /api/journal[?after]  PlanaServer/state/journal.jsonl 的尾部增量
    GET  /api/memory           PlanaServer/memory/memory.md 解析成条目
    GET  /api/stickers         PlanaServer/stickers/stickers.json（表情包清单）
    GET  /api/profile          state/profile.json（我的资料：用户名/头像）
    POST /api/profile          写 state/profile.json（名字 + 头像路径）
    POST /api/command          往 state/inbox/ 投一个命令文件（聊天/审批/取消）
    POST /api/draft            写 state/draft.json：输入框有没有没发的草稿
                                （PlanaServer 的桌面消息去抖等老师把话打完）

用文件而不是进程间协议：两个进程不需要共用 Python 环境，PlanaServer 重启
命令也不会丢。写文件一律原子替换。
"""

from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import base64
import ctypes
from ctypes import wintypes
import json
import os
import re
import socket
import threading
import time
import urllib.parse
import uuid


ROOT = Path(__file__).resolve().parent
SERVER_DIR = ROOT.parent / "PlanaServer"
STATE_DIR = Path(os.environ.get("PLANA_STATE_DIR") or (SERVER_DIR / "state"))
MEMORY_DIR = SERVER_DIR / "memory"
CONFIG_FILE = SERVER_DIR / "configs" / "config.json"
ICON_FILE = ROOT / "assets" / "plana.ico"
STICKER_DIR = SERVER_DIR / "stickers"
UPLOAD_DIR = STATE_DIR / "uploads"
PROFILE_FILE = STATE_DIR / "profile.json"
# 任务栏按 AppUserModelID 分组；不设的话会落到 python.exe 的图标上
APP_USER_MODEL_ID = "PlanaClient.PlanaDesktop"
COMMAND_TYPES = {"chat", "approve", "reject", "cancel", "enqueue", "ping",
                 "super_mode"}
_MEMORY_RE = re.compile(r"^- \[(\d+)\]\[(\w+)\]\[(\d{4}-\d{2}-\d{2})\] (.+)$")
_MEDIA_TYPES = {".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
                ".gif": "image/gif", ".webp": "image/webp"}
# 头像路径白名单：只认 /api/upload 返回的 uploads/<文件名> 形态
_AVATAR_RE = re.compile(r"^uploads/[A-Za-z0-9._-]{1,120}$")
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


def install_window_icon(hwnd):
    """Give the taskbar / Alt-Tab the Plana icon instead of python.exe's.

    WM_SETICON does not copy the handle, so the loaded HICONs are simply
    never destroyed for the lifetime of the process.
    """
    if not ICON_FILE.is_file():
        return
    user32 = ctypes.WinDLL("user32", use_last_error=True)
    load_image = user32.LoadImageW
    load_image.argtypes = (
        wintypes.HINSTANCE, wintypes.LPCWSTR, wintypes.UINT,
        ctypes.c_int, ctypes.c_int, wintypes.UINT,
    )
    load_image.restype = wintypes.HANDLE
    send_message = user32.SendMessageW
    send_message.argtypes = (wintypes.HWND, wintypes.UINT, wintypes.WPARAM,
                             wintypes.LPARAM)
    send_message.restype = ctypes.c_ssize_t

    IMAGE_ICON = 1
    LR_LOADFROMFILE = 0x0010
    WM_SETICON = 0x0080
    ICON_SMALL, ICON_BIG = 0, 1
    SM_CXICON, SM_CXSMICON = 11, 49
    for kind, size in ((ICON_SMALL, user32.GetSystemMetrics(SM_CXSMICON)),
                       (ICON_BIG, user32.GetSystemMetrics(SM_CXICON))):
        if size <= 0:
            size = 16 if kind == ICON_SMALL else 32
        icon = load_image(None, str(ICON_FILE), IMAGE_ICON, size, size,
                          LR_LOADFROMFILE)
        if icon:
            send_message(hwnd, WM_SETICON, kind, icon)


class ServiceProbe:
    """后台线程定期探测各本地 api 端（端口来自 PlanaServer 的 config.json）。

    探测结果叠进 /api/state 的 services 段：桌面端活着而 PlanaServer 挂了时，
    "主服务端 离线" 也能如实显示，所以探测放在 PlanaDesktop 而不是状态文件里。
    HTTP 端（asr/yolo/ardy/tts）裸 TCP connect 即可；WebSocket 端（relay/
    hand_tracker）必须走一次真正的握手再干净关闭——裸 connect 后立刻断开，
    websockets 服务端解析 HTTP 请求行时撞 EOF，会往主程序控制台每 4 秒刷一条
    InvalidMessage traceback。
    """

    INTERVAL = 4.0
    TIMEOUT = 0.5
    # ws 握手读回包单独放宽：relay 事件循环转发大帧时可能一时腾不出手发 101，
    # 等不到回包就断开又是一条 handshake failed；探测在自己线程里，等得起
    WS_READ_TIMEOUT = 2.0
    # relay / hand_tracker 是 WebSocket 端口，其余目标按 HTTP 处理
    WS_TARGETS = {"relay", "hand"}

    def __init__(self, config_path: Path):
        self.config_path = Path(config_path)
        self._lock = threading.Lock()
        self._results: dict = {}
        self._config: dict = {}
        self._config_mtime = -1.0

    def snapshot(self) -> dict:
        with self._lock:
            return {key: dict(value) for key, value in self._results.items()}

    def _load_config(self) -> dict:
        try:
            mtime = self.config_path.stat().st_mtime
            if mtime != self._config_mtime:
                data = json.loads(self.config_path.read_text("utf-8"))
                self._config = data if isinstance(data, dict) else {}
                self._config_mtime = mtime
        except (OSError, ValueError):
            pass
        return self._config

    def _targets(self) -> dict:
        """config -> {key: (host, port)}。relay 监听 0.0.0.0 时探测 127.0.0.1。"""

        def normalize(host, fallback="127.0.0.1"):
            host = str(host or fallback)
            return "127.0.0.1" if host in ("0.0.0.0", "::", "") else host

        cfg = self._load_config()
        targets = {}
        for key, section, host_field, port_field in (
            ("relay", "relay", "host", "port"),
            ("hand", "hand_tracker", "host", "port"),
            ("asr", "audio", "asr_api_host", "asr_api_port"),
            ("yolo", "yolo", "api_host", "api_port"),
            ("ardy", "ardy", "api_host", "api_port"),
        ):
            try:
                port = int((cfg.get(section) or {}).get(port_field) or 0)
            except (TypeError, ValueError):
                continue
            if port > 0:
                targets[key] = (normalize((cfg.get(section) or {}).get(host_field)),
                                port)
        # GPT-SoVITS 只有一个 api URL，没有独立 host/port 字段
        api_url = str((cfg.get("tts") or {}).get("api") or "")
        if api_url:
            split = urllib.parse.urlsplit(api_url)
            if split.hostname:
                try:
                    port = split.port or (443 if split.scheme == "https" else 80)
                except ValueError:
                    port = 0
                if port > 0:
                    targets["tts"] = (normalize(split.hostname), port)
        return targets

    def _tcp_probe(self, host: str, port: int) -> bool:
        try:
            with socket.create_connection((host, port), self.TIMEOUT):
                return True
        except OSError:
            return False

    def _ws_probe(self, host: str, port: int) -> bool:
        """标准库版 WebSocket 探测：GET /probe，完成 101 握手和 close 握手再关。

        /probe 是和 PlanaServer 约定的探测路径：relay / hand_tracker 对它
        握手完成即静默返回，不注册不记日志。发完 close 帧不能立刻关 TCP：
        本地还有服务端没读完的回包时 close() 会走 RST，服务端 close 握手
        中断又是一条 handshake failed。
        """
        try:
            with socket.create_connection((host, port), self.TIMEOUT) as sock:
                sock.settimeout(self.WS_READ_TIMEOUT)
                key = base64.b64encode(os.urandom(16)).decode("ascii")
                request = ("GET /probe HTTP/1.1\r\n"
                           f"Host: {host}:{port}\r\n"
                           "Upgrade: websocket\r\n"
                           "Connection: Upgrade\r\n"
                           f"Sec-WebSocket-Key: {key}\r\n"
                           "Sec-WebSocket-Version: 13\r\n\r\n")
                sock.sendall(request.encode("ascii"))
                response = b""
                while b"\r\n\r\n" not in response and len(response) < 8192:
                    chunk = sock.recv(4096)
                    if not chunk:
                        break
                    response += chunk
                if not response.startswith(b"HTTP/1.1 101"):
                    return False
                # 客户端→服务端帧必须掩码：FIN+close(0x88)、0 长度(0x80)+4 字节掩码
                sock.sendall(b"\x88\x80\x00\x00\x00\x00")
                # 读完服务端的 close 回包（收到 EOF 即握手完成），再干净关闭
                try:
                    while sock.recv(4096):
                        pass
                except OSError:
                    pass
                return True
        except OSError:
            return False

    def _probe_once(self) -> None:
        results = {}
        for key, (host, port) in self._targets().items():
            if key in self.WS_TARGETS:
                online = self._ws_probe(host, port)
            else:
                online = self._tcp_probe(host, port)
            results[key] = {"host": host, "port": port, "online": online}
        with self._lock:
            self._results = results

    def serve(self) -> None:
        while True:
            self._probe_once()
            time.sleep(self.INTERVAL)


service_probe = ServiceProbe(CONFIG_FILE)


class DesktopHandler(SimpleHTTPRequestHandler):
    """静态文件 + 四个 /api 端点（只读状态 / 增量日志 / 记忆 / 命令）。"""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(ROOT), **kwargs)

    def log_message(self, fmt, *args):
        pass

    # ---------------------------------------------------------------- GET ----

    def do_GET(self):
        route = urllib.parse.urlsplit(self.path)
        if route.path == "/api/state":
            return self._handle_state()
        if route.path == "/api/journal":
            return self._handle_journal(route.query)
        if route.path == "/api/memory":
            return self._handle_memory(route.query)
        if route.path == "/api/stickers":
            return self._handle_stickers()
        if route.path == "/api/profile":
            return self._handle_profile_get()
        if route.path.startswith("/media/"):
            return self._handle_media(route.path)
        if route.path == "/api/health":
            return self._send_json({"ok": True, "state_dir": str(STATE_DIR)})
        return super().do_GET()

    def _handle_stickers(self):
        """表情包清单（PlanaServer/stickers/stickers.json）。

        name 是聊天协议里的标记名（[表情:name]）；没写 name 就用文件名
        去扩展名。url 指向本进程的 /media 路由，前端直接 <img>。
        """
        items = []
        try:
            raw = json.loads((STICKER_DIR / "stickers.json").read_text("utf-8"))
        except (OSError, ValueError):
            raw = []
        for entry in raw if isinstance(raw, list) else []:
            if not isinstance(entry, dict):
                continue
            filename = Path(str(entry.get("filename", ""))).name
            if not filename or not (STICKER_DIR / filename).is_file():
                continue
            ext = Path(filename).suffix.lower()
            if ext not in _MEDIA_TYPES:
                continue
            name = str(entry.get("name") or Path(filename).stem).strip()
            if not name:
                continue
            items.append({
                "name": name,
                "file": filename,
                "desc": str(entry.get("content") or "").strip(),
                "tags": [str(tag) for tag in entry.get("tags") or []],
                "url": f"/media/stickers/{urllib.parse.quote(filename)}",
            })
        return self._send_json({"items": items})

    def _handle_media(self, path: str):
        """只读地吐 stickers/ 或 state/uploads/ 里的图片文件。"""
        kind, _, relative = path.removeprefix("/media/").partition("/")
        relative = urllib.parse.unquote(relative)
        base = {"stickers": STICKER_DIR, "uploads": UPLOAD_DIR}.get(kind)
        if base is None or not relative:
            return self._send_json({"ok": False, "error": "not found"}, 404)
        target = (base / Path(relative).name).resolve()
        if target.parent != base.resolve() or not target.is_file():
            return self._send_json({"ok": False, "error": "not found"}, 404)
        content_type = _MEDIA_TYPES.get(target.suffix.lower())
        if content_type is None:
            return self._send_json({"ok": False, "error": "unsupported"}, 415)
        try:
            data = target.read_bytes()
        except OSError:
            return self._send_json({"ok": False, "error": "read failed"}, 500)
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "max-age=3600")
        self.end_headers()
        self.wfile.write(data)

    def _handle_state(self):
        # 每次拉状态都刷新心跳文件：PlanaServer 的 presence 由此判断"桌面在不在"
        self._touch_desktop()
        payload = self._read_json(STATE_DIR / "state.json", fallback=self._empty_state())
        payload["services"] = {**(payload.get("services") or {}),
                               **service_probe.snapshot()}
        payload["characters"] = self._characters()
        return self._send_json(payload)

    @staticmethod
    def _characters() -> dict:
        """角色显示名/头像（配置驱动；配置读不到时退回只有普拉娜）。"""
        fallback = {"plana": {"display_name": "普拉娜", "avatar": "plana.png",
                              "conversation": "plana_dm"}}
        try:
            config = json.loads(CONFIG_FILE.read_text("utf-8"))
        except (OSError, ValueError):
            return fallback
        raw = config.get("characters")
        if not isinstance(raw, dict) or not raw:
            return fallback
        result = {}
        for char_id, item in raw.items():
            if not isinstance(item, dict) or not item.get("enabled", True):
                continue
            result[str(char_id)] = {
                "display_name": str(item.get("display_name") or char_id),
                "avatar": str(item.get("avatar") or f"{char_id}.png"),
                "conversation": str(item.get("conversation") or f"{char_id}_dm"),
            }
        return result or fallback

    def _handle_journal(self, query: str):
        params = urllib.parse.parse_qs(query)
        after = (params.get("after") or [""])[0]
        try:
            limit = max(1, min(500, int((params.get("limit") or ["80"])[0])))
        except ValueError:
            limit = 80
        entries = self._read_journal()
        if after:
            index = next((i for i, item in enumerate(entries)
                          if item.get("id") == after), None)
            if index is not None:
                entries = entries[index + 1:]
        return self._send_json({"items": entries[-limit:]})

    def _handle_memory(self, query: str = ""):
        params = urllib.parse.parse_qs(query)
        character = (params.get("character") or ["plana"])[0]
        character = re.sub(r"[^a-z0-9_]", "", str(character).lower()) or "plana"
        # 多角色：memory/{char}/memory.md；老路径 memory/memory.md 作为兜底
        candidates = [MEMORY_DIR / character / "memory.md",
                      MEMORY_DIR / "memory.md"]
        path = next((item for item in candidates if item.is_file()), candidates[0])
        items = []
        text = self._read_text(path)
        for line in text.splitlines():
            match = _MEMORY_RE.match(line.strip())
            if match:
                items.append({"importance": int(match.group(1)),
                              "type": match.group(2),
                              "created": match.group(3),
                              "content": match.group(4).strip()})
        return self._send_json({"items": items, "path": str(path),
                                "character": character})

    # ---------------------------------------------------------------- POST ----

    def do_POST(self):
        route = urllib.parse.urlsplit(self.path)
        if route.path == "/api/draft":
            return self._handle_draft()
        if route.path == "/api/upload":
            return self._handle_upload()
        if route.path == "/api/profile":
            return self._handle_profile()
        if route.path != "/api/command":
            return self._send_json({"ok": False, "error": "not found"}, 404)
        length = int(self.headers.get("Content-Length", 0) or 0)
        if length <= 0 or length > 64 * 1024:
            return self._send_json({"ok": False, "error": "bad body"}, 400)
        try:
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return self._send_json({"ok": False, "error": "bad json"}, 400)
        kind = str(payload.get("type", ""))
        if kind not in COMMAND_TYPES:
            return self._send_json({"ok": False, "error": "unknown type"}, 400)
        command_id = f"cmd-{int(time.time() * 1000)}-{uuid.uuid4().hex[:6]}"
        inbox = STATE_DIR / "inbox"
        try:
            inbox.mkdir(parents=True, exist_ok=True)
            temp = inbox / f".{command_id}.tmp"
            temp.write_text(json.dumps(payload, ensure_ascii=False),
                            encoding="utf-8")
            os.replace(temp, inbox / f"{command_id}.json")
        except OSError as error:
            return self._send_json({"ok": False, "error": str(error)}, 500)
        if kind == "ping":
            self._touch_desktop()
        return self._send_json({"ok": True, "id": command_id})

    # -------------------------------------------------------------- 内部 ----

    @staticmethod
    def _profile_avatar(value) -> str:
        """校验头像路径：必须是 uploads/ 里真实存在的文件，防目录穿越。"""
        text = str(value or "")
        if not _AVATAR_RE.match(text):
            return ""
        if not (UPLOAD_DIR / Path(text).name).is_file():
            return ""
        return text

    def _handle_profile_get(self):
        """我的资料（state/profile.json；文件不存在 = 前端用兜底显示）。"""
        data = self._read_json(PROFILE_FILE, fallback={})
        if not isinstance(data, dict):
            data = {}
        return self._send_json({
            "name": str(data.get("name") or "").strip()[:24],
            "avatar": self._profile_avatar(data.get("avatar")),
        })

    def _handle_profile(self):
        """保存我的资料：{"name": 显示名, "avatar": "uploads/<文件>"}。"""
        length = int(self.headers.get("Content-Length", 0) or 0)
        if length <= 0 or length > 4096:
            return self._send_json({"ok": False, "error": "bad body"}, 400)
        try:
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return self._send_json({"ok": False, "error": "bad json"}, 400)
        if not isinstance(payload, dict):
            return self._send_json({"ok": False, "error": "bad json"}, 400)
        name = str(payload.get("name") or "").strip()[:24]
        avatar = self._profile_avatar(payload.get("avatar"))
        try:
            STATE_DIR.mkdir(parents=True, exist_ok=True)
            temp = STATE_DIR / ".profile.json.tmp"
            temp.write_text(json.dumps(
                {"name": name, "avatar": avatar}, ensure_ascii=False),
                encoding="utf-8")
            os.replace(temp, PROFILE_FILE)
        except OSError as error:
            return self._send_json({"ok": False, "error": str(error)}, 500)
        return self._send_json({"ok": True, "name": name, "avatar": avatar})

    def _handle_upload(self):
        """聊天图片上传：原始字节 + X-Filename 头，存 state/uploads/。

        文件名重命名成 img-<时间戳>-<随机>.<ext>，PlanaServer 和桌面端
        共享 state 目录，两边都能按相对路径读到同一张图。
        """
        length = int(self.headers.get("Content-Length", 0) or 0)
        if length <= 0 or length > 12 * 1024 * 1024:
            return self._send_json({"ok": False, "error": "bad size"}, 400)
        raw_name = urllib.parse.unquote(
            self.headers.get("X-Filename", "") or "")
        ext = Path(raw_name).suffix.lower()
        if ext not in _MEDIA_TYPES:
            ext = ".png"
        data = self.rfile.read(length)
        name = f"img-{int(time.time() * 1000)}-{uuid.uuid4().hex[:6]}{ext}"
        try:
            UPLOAD_DIR.mkdir(parents=True, exist_ok=True)
            (UPLOAD_DIR / name).write_bytes(data)
        except OSError as error:
            return self._send_json({"ok": False, "error": str(error)}, 500)
        return self._send_json({"ok": True, "image": f"uploads/{name}"})

    def _handle_draft(self):
        """桌面端上报"聊天输入框里还有没有没发的草稿"（写 state/draft.json）。

        PlanaServer 的桌面消息去抖窗口读它：老师还在打字时 AI 会等这句话
        发出来或清空再进去抖。输入变化时前端即时上报，轮询时也随报保鲜。
        """
        length = int(self.headers.get("Content-Length", 0) or 0)
        if length <= 0 or length > 4096:
            return self._send_json({"ok": False, "error": "bad body"}, 400)
        try:
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return self._send_json({"ok": False, "error": "bad json"}, 400)
        if not isinstance(payload, dict):
            return self._send_json({"ok": False, "error": "bad json"}, 400)
        try:
            STATE_DIR.mkdir(parents=True, exist_ok=True)
            temp = STATE_DIR / ".draft.json.tmp"
            temp.write_text(json.dumps({
                "drafting": bool(payload.get("drafting")),
                "conversation": str(payload.get("conversation") or ""),
                "ts": time.time()}, ensure_ascii=False), encoding="utf-8")
            os.replace(temp, STATE_DIR / "draft.json")
        except OSError as error:
            return self._send_json({"ok": False, "error": str(error)}, 500)
        return self._send_json({"ok": True})

    @staticmethod
    def _empty_state() -> dict:
        return {"presence": {}, "brain": {}, "brains": {}, "digital": {},
                "workspace": {}, "inbox": {"characters": {}}, "services": {},
                "approvals": [], "chat": [], "typing": {},
                "settings": {"super_mode": False},
                "tasks": [], "tokens": {"characters": {}, "ollama": {},
                                        "harness": {}},
                "characters": {}, "ts": 0}

    @staticmethod
    def _read_json(path: Path, fallback: dict) -> dict:
        try:
            data = json.loads(DesktopHandler._read_text(path) or "")
            return data if isinstance(data, dict) else fallback
        except ValueError:
            return fallback

    @staticmethod
    def _read_text(path: Path) -> str:
        """读文本；Windows 上偶发共享冲突（写入方正在 os.replace）就重试。"""
        for _ in range(5):
            try:
                return path.read_text("utf-8")
            except FileNotFoundError:
                return ""
            except OSError:
                time.sleep(0.02)
        return ""

    @staticmethod
    def _read_journal() -> list:
        lines = DesktopHandler._read_text(
            STATE_DIR / "journal.jsonl").splitlines()
        entries = []
        for line in lines[-600:]:
            try:
                item = json.loads(line)
            except ValueError:
                continue
            if isinstance(item, dict):
                entries.append(item)
        return entries

    @staticmethod
    def _touch_desktop() -> None:
        try:
            STATE_DIR.mkdir(parents=True, exist_ok=True)
            (STATE_DIR / "desktop.json").write_text(
                json.dumps({"ts": time.time()}), encoding="utf-8")
        except OSError:
            pass

    def _send_json(self, payload, status: int = 200):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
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
    ctypes.windll.shell32.SetCurrentProcessExplicitAppUserModelID(
        APP_USER_MODEL_ID)
    server = ThreadingHTTPServer(("127.0.0.1", 0), DesktopHandler)
    host, port = server.server_address
    threading.Thread(target=server.serve_forever, daemon=True).start()
    threading.Thread(target=service_probe.serve, daemon=True).start()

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

        def configure():
            install_window_behavior(window)
            install_window_icon(
                wintypes.HWND(window.native.Handle.ToInt32()))

        window.native.Invoke(Action(configure))

    window.events.shown += configure_native_window
    try:
        webview.start(gui="edgechromium")
    finally:
        server.shutdown()
        server.server_close()


if __name__ == "__main__":
    main()
