import asyncio
import json

from websockets.exceptions import ConnectionClosed

from relay.log_util import log

# 控制通道（/control）：Python -> Godot 的低频指令总线，与传感器/回传流独立。
#
#   - Godot（control_client.gd）常驻接入本端点收命令，断线自动重连；
#   - AI 主逻辑循环（之后接入 server 进程）直接 await 本模块的协程 API；
#     在普通线程里（如 ASR 线程）则用 *_threadsafe 入口提交到事件循环；
#   - Godot 上报的事件/结果交给 on_message 注册的处理器；
#   - 外部客户端（send_expression.py 手动测试脚本）也可接入：任何一个控制
#     客户端发来的 JSON 都会转发给其余客户端，手动脚本与 Godot 同总线互通。
#
# 消息统一为 JSON 文本，命令形如：
#   {"type": "set_expression", "shape": "なごみ", "value": 1.0, "duration": 0.5}

CONTROL_CLIENTS = set()      # 在线的控制端连接（Godot、手动测试脚本）
_MAIN_LOOP = None            # 事件循环引用，供线程侧 API run_coroutine_threadsafe 使用
_MESSAGE_HANDLERS = []       # 控制客户端上报消息的处理器（同步回调或返回协程）


def set_main_loop(loop) -> None:
    """server 启动时记录事件循环，线程侧 API 依赖它。"""
    global _MAIN_LOOP
    _MAIN_LOOP = loop


def on_message(handler) -> None:
    """注册控制客户端上报消息的处理器 handler(dict)；返回协程会被自动调度。"""
    _MESSAGE_HANDLERS.append(handler)


async def send_command(command: dict, exclude=None) -> int:
    """广播一条 JSON 命令给所有控制客户端，返回送达数量（0 = 没有接入方）。"""
    if not CONTROL_CLIENTS:
        return 0
    message = json.dumps(command, ensure_ascii=False)
    sent = 0
    for client in list(CONTROL_CLIENTS):
        if client is exclude:
            continue
        try:
            await client.send(message)
            sent += 1
        except ConnectionClosed:
            pass
    return sent


async def set_expression(shape_name: str, value: float, duration: float = 0.0,
                         model: str | None = None) -> int:
    """控制角色表情：把形态键 shape_name 设到 value（值域 [0,1]，>1 会失真）。
    duration > 0 时 Godot 端在该秒数内平滑渐变（character_controller.set_expression）；
    duration = 0 时立即生效。model = 目标模型 id（None = Godot 主模型，旧协议）。
    返回送达数量，0 表示 Godot 未接入。"""
    command = {
        "type": "set_expression",
        "shape": str(shape_name),
        "value": max(0.0, min(float(value), 1.0)),
        "duration": max(0.0, float(duration)),
    }
    if model:
        command["model"] = str(model)
    return await send_command(command)


def set_expression_threadsafe(shape_name: str, value: float, duration: float = 0.0):
    """线程侧入口（如 ASR/AI 线程调用）：把 set_expression 提交到服务器事件循环。
    返回 concurrent.futures.Future，不关心结果可以不等待。"""
    if _MAIN_LOOP is None:
        raise RuntimeError("control channel not started (server not running)")
    return asyncio.run_coroutine_threadsafe(
        set_expression(shape_name, value, duration), _MAIN_LOOP)


async def set_mesh_visible(node_name: str, visible: bool,
                           model: str | None = None) -> int:
    """控制模型内某个网格节点的显示/隐藏，如雨伞：
    ``await set_mesh_visible("Plana's Umbrella_mesh", False)``。
    Godot 端在导入的模型场景里按名字精确查找 MeshInstance3D 后设 visible，
    并回报 set_mesh_visible_result（found=false = 没有这个名字的网格）。
    model = 目标模型 id（None = Godot 主模型，旧协议）。
    返回送达数量，0 表示 Godot 未接入。"""
    command = {
        "type": "set_mesh_visible",
        "node": str(node_name),
        "visible": bool(visible),
    }
    if model:
        command["model"] = str(model)
    return await send_command(command)


def set_mesh_visible_threadsafe(node_name: str, visible: bool):
    """线程侧入口（如 ASR/AI 线程调用）：把 set_mesh_visible 提交到服务器事件循环。
    返回 concurrent.futures.Future，不关心结果可以不等待。"""
    if _MAIN_LOOP is None:
        raise RuntimeError("control channel not started (server not running)")
    return asyncio.run_coroutine_threadsafe(
        set_mesh_visible(node_name, visible), _MAIN_LOOP)


async def show_dialog(text: str, duration: float = 0.0) -> int:
    """模型头顶冒泡显示一句话（Godot 端二维气泡框，始终面向镜头，见
    dialog_bubble.gd）。台词气泡会跟随模型头顶（头部骨骼逐帧投影）。

    duration <= 0：常驻显示，直到下一次 show_dialog / hide_dialog（开口时用）；
    duration > 0：显示 duration 秒后自动淡出（说完话续期时用；文本相同只
    刷新淡出倒计时，不重播弹入动画）。text 为空等价 hide_dialog。
    返回送达数量，0 表示 Godot 未接入。
    """
    command = {
        "type": "show_dialog",
        "text": str(text),
        "duration": max(0.0, float(duration)),
    }
    return await send_command(command)


def show_dialog_threadsafe(text: str, duration: float = 0.0):
    """线程侧入口（如 ASR/AI 线程调用）：把 show_dialog 提交到服务器事件循环。
    返回 concurrent.futures.Future，不关心结果可以不等待。"""
    if _MAIN_LOOP is None:
        raise RuntimeError("control channel not started (server not running)")
    return asyncio.run_coroutine_threadsafe(
        show_dialog(text, duration), _MAIN_LOOP)


async def set_render_style(style: str) -> int:
    """切换模型渲染风格（send_render_style.py / AI 指令）：style 为
    "toon"（手工三渲二）或 "unshaded"（纯 unshaded 平光）。
    Godot 端即时改写全部模型材质的 toon_enabled，无需重启，并回报
    set_render_style_result。返回送达数量，0 表示 Godot 未接入。"""
    return await send_command({"type": "set_render_style", "style": str(style)})


def set_render_style_threadsafe(style: str):
    """线程侧入口：把 set_render_style 提交到服务器事件循环。
    返回 concurrent.futures.Future，不关心结果可以不等待。"""
    if _MAIN_LOOP is None:
        raise RuntimeError("control channel not started (server not running)")
    return asyncio.run_coroutine_threadsafe(set_render_style(style), _MAIN_LOOP)


async def hide_dialog() -> int:
    """立即隐藏头顶台词气泡。返回送达数量，0 表示 Godot 未接入。"""
    return await send_command({"type": "hide_dialog"})


def hide_dialog_threadsafe():
    """线程侧入口：把 hide_dialog 提交到服务器事件循环。"""
    if _MAIN_LOOP is None:
        raise RuntimeError("control channel not started (server not running)")
    return asyncio.run_coroutine_threadsafe(hide_dialog(), _MAIN_LOOP)


async def _handle_control_client(websocket) -> None:
    """控制通道端点（/control）：Godot 或手动测试客户端。"""
    log("control client connected", "INFO", save=False)
    CONTROL_CLIENTS.add(websocket)
    await _broadcast_presence()
    try:
        async for message in websocket:
            if isinstance(message, str):
                _dispatch_control_message(message, websocket)
    except ConnectionClosed:
        pass
    finally:
        CONTROL_CLIENTS.discard(websocket)
        log(f"control client disconnected (total={len(CONTROL_CLIENTS)})", "INFO", save=False)
        await _broadcast_presence()


async def _broadcast_presence() -> None:
    """客户端接入/断开时广播在线数量（含刚变化的那个连接自身）。

    供 ardy_api_server.py 这类外部进程判断总线上是否有 Godot 在线，
    没有 Godot 时暂停动作生成省 GPU。Godot 端无需处理该消息。
    """
    if CONTROL_CLIENTS:
        await send_command({"type": "control_presence", "clients": len(CONTROL_CLIENTS)})


def _dispatch_control_message(message: str, sender) -> None:
    """收到某个控制客户端的消息：交给处理器（Godot 上报的结果/事件），
    并转发给其余控制客户端（手动测试脚本 -> Godot 的通路）。"""
    try:
        payload = json.loads(message)
    except ValueError:
        log(f"control text: {message}", "WARNING", save=False)
        return
    if not isinstance(payload, dict):
        return
    for handler in _MESSAGE_HANDLERS:
        try:
            result = handler(payload)
        except Exception as error:
            log(f"control handler error: {error}", "ERROR")
            continue
        if asyncio.iscoroutine(result):
            asyncio.create_task(result)
    if len(CONTROL_CLIENTS) > 1:
        asyncio.create_task(send_command(payload, exclude=sender))


def _default_handler(payload: dict) -> None:
    """Godot 的 set_expression_result 回报不打印：口型驱动期间约每 200ms 一条，
    纯刷屏。排查表情问题时可在这里临时加 log(...)。"""
    return


on_message(_default_handler)
