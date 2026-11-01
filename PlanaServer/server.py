import asyncio
import logging

import websockets

from ai_main import ai_main
from relay import control_channel, events
from relay.config_util import load_config
from relay.audio_relay import (
    _bgm_stream_task,
    _handle_audio_phone,
    broadcast_model_position,
)
from relay.sensor_relay import _handle_sensor_producer, _handle_sensor_subscriber
from relay.loop_watchdog import loop_watchdog
from relay.stats import _stats_task
from relay.stream_relay import _handle_stream_producer, _handle_stream_subscriber

# 统一中继服务器（原 server.py + stream_server.py 合并）：
# 单端口（默认 8765），按 URL path 区分四种角色：
#
#   iPhone (Swift)
#     WebSocketClient -> ws://<pc>:8765/phone      发布传感器帧（JPEG+深度+位姿）
#     StreamClient    -> ws://<pc>:8765/subscribe   订阅 Godot 回传画面（JPEG）
#     AudioClient     -> ws://<pc>:8765/audio       上行麦克风（Qwen3-ASR 转写，asr_api.py）/下行测试音频
#   Godot (receiver.gd)
#     socket          -> ws://127.0.0.1:8765/sensor   订阅传感器帧
#     return_socket   -> ws://127.0.0.1:8765/publish  发布回传画面
#   hand_tracker.py
#     relay           -> ws://127.0.0.1:8765/sensor   订阅传感器帧
#                        （连接后发文本 "hand-tracker" 标识，转发时剥离深度）
#   Python 指令通道（AI 主循环 / send_expression.py 手动测试脚本）
#     control_client  -> ws://127.0.0.1:8765/control  Godot 收命令、回报结果
#
# 各链路的实现拆在同目录 relay/ 包里（见 relay/__init__.py）。

# 裸 TCP 探测/端口扫描连上 WebSocket 端口后一个字节没发就断开，websockets
# 服务端解析 HTTP 请求行时撞 EOF，每条都往控制台刷 InvalidMessage traceback。
# PlanaDesktop 的服务探测已改成真握手，这里再兜底挡掉其它探测器（杀毒软件、
# 扫描工具等）。这类空连接对内网中继纯属噪音，按日志约定不上屏；只过滤根因
# 是 EOF 的记录，其余握手错误（TLS 冲突、坏请求头）照常显示。连接日志都走
# websockets.server 这个 logger（连接的 LoggerAdapter 包装的也是它）。
class _EmptyHandshakeFilter(logging.Filter):
    def filter(self, record: logging.LogRecord) -> bool:
        exc = record.exc_info[1] if record.exc_info else None
        while exc is not None:
            if isinstance(exc, EOFError):
                return False
            exc = exc.__cause__ or exc.__context__
        return True


logging.getLogger("websockets.server").addFilter(_EmptyHandshakeFilter())


def _forward_model_position(payload: dict):
    """Godot 上报的事件转发（receiver.gd）。

    - model_pos（约 10Hz）：模型发声点位置转发到手机 /audio，空间音频用；
    - model_pose（约 10Hz）：模型脚底/前方/用户头（ARKit 系）快照，存进
      世界记忆供 waypoint 记录与 go_to 导航换算；
    - head_pat：摸头开始（character_controller.gd 检测手部贴近头部球体），
      投给 AI 主循环的摸头队列触发一轮大脑决策。返回协程由 control_channel
      自动调度。
    - poke：戳一戳开始（character_controller.gd 检测伸直的食指伸入脸球），
      同样投给 AI 主循环触发一轮大脑决策。
    """
    if payload.get("type") == "model_pos":
        position = payload.get("p")
        if isinstance(position, list) and len(position) == 3:
            return broadcast_model_position(position)
    elif payload.get("type") == "model_pose":
        p, fwd, user = payload.get("p"), payload.get("fwd"), payload.get("user")
        if all(isinstance(v, list) and len(v) == 3 for v in (p, fwd, user)):
            from inner_world import get_world   # 延迟导入防循环依赖
            world = getattr(get_world(), "world", None)
            if world is not None:
                world.on_model_pose(p, fwd, user)
    elif payload.get("type") == "head_pat":
        events.push_head_pat()
    elif payload.get("type") == "poke":
        events.push_poke()


control_channel.on_message(_forward_model_position)


async def handle(websocket):
    path = websocket.request.path
    if path.endswith("/probe"):
        # PlanaDesktop ServiceProbe 的连通性探测：握手完成即算服务在线，
        # 不注册不记日志（走下面的 sensor 分支会每 4 秒刷一对连上/断开 INFO）
        return
    elif path.endswith("/publish"):
        await _handle_stream_producer(websocket)
    elif path.endswith("/subscribe"):
        await _handle_stream_subscriber(websocket)
    elif path.endswith("/phone"):
        await _handle_sensor_producer(websocket)
    elif path.endswith("/audio"):
        # await _bgm_stream_task(websocket)  # 先发一段测试音频，建立抖动缓冲
        await _handle_audio_phone(websocket)
    elif path.endswith("/control"):
        await control_channel._handle_control_client(websocket)
    else:
        # /sensor 及无路径的旧客户端一律按传感器订阅端处理
        await _handle_sensor_subscriber(websocket)


async def main() -> None:
    config = load_config()
    host = str(config["relay"]["host"])
    port = int(config["relay"]["port"])
    print(f"unified relay listening on ws://{host}:{port}")
    print("  phone  publishes sensors to       /phone")
    print("  godot / hand-tracker subscribe    /sensor")
    print("  godot publishes return stream to  /publish")
    print("  phone subscribes return stream at /subscribe")
    print("  phone audio (asr+test bgm) at     /audio")
    print("  control commands (expressions) at /control")
    # compression=None：默认的 permessage-deflate 会对 JPEG/深度载荷逐帧做空转压缩，
    # CPU 开销大而 JPEG 几乎压不动；深度压缩改在转发时显式完成。
    control_channel.set_main_loop(asyncio.get_running_loop())
    async with websockets.serve(handle, host, port, max_size=64 * 1024 * 1024, compression=None):
        await asyncio.gather(asyncio.Future(), _stats_task(), loop_watchdog(), ai_main())


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        import ai_utils
        ai_utils.log("relay server exit", "EVENT")
    except:
        import traceback
        traceback.print_exc()
