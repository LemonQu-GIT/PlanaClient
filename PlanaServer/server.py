import argparse
import asyncio
import logging
import os

import websockets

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
        if not (isinstance(position, list) and len(position) == 3):
            return
        # 多模型（2026-11-21）：非主模型的 model_pos 只记录不进空间音频——
        # 手机端的声源仍是主模型（阿罗娜 voice=False，无发声需求）
        model = payload.get("model")
        if model:
            from relay.log_util import log
            log(f"server: model_pos({model}) {position}", "UB", show=False, save=False)
            return
        return broadcast_model_position(position)
    elif payload.get("type") == "model_pose":
        p, fwd, user = payload.get("p"), payload.get("fwd"), payload.get("user")
        if all(isinstance(v, list) and len(v) == 3 for v in (p, fwd, user)):
            from inner_world import get_world   # 延迟导入防循环依赖
            world = getattr(get_world(), "world", None)
            if world is not None:
                world.on_model_pose(p, fwd, user)
    elif payload.get("type") == "head_pat":
        if not _ar_event_for_perceiver(payload):
            return
        events.push_head_pat()
    elif payload.get("type") == "poke":
        if not _ar_event_for_perceiver(payload):
            return
        events.push_poke()


def _ar_event_for_perceiver(payload: dict) -> bool:
    """摸头/戳一戳事件的归属过滤（多模型）：主模型（无 model 字段）照旧投给
    AI 主循环；其余模型只有 perceives.ar=True 的角色才触发决策（阿罗娜当前
    perceives_ar=False → 摸她只在画面里眯眼，不会触发她说话，AR 身体接入后
    放开即可）。未知 model 直接丢弃。"""
    model = payload.get("model")
    if not model:
        return True
    try:
        import characters as _characters
        char = _characters.load().maybe(str(model))
        if char is None:
            return False
        return bool(char.perceives_ar)
    except Exception:
        return False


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


async def main(story_path: str = "", replay_path: str = "",
               replay_rate: float = 1.0, replay_start: float = 0.0) -> None:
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
    if story_path:
        print(f"  剧情模式（不需要 LLM/TTS/ardy）: {story_path}")
    if replay_path:
        print(f"  回放模式（虚拟手机，AI/ASR/TTS 照常）: {replay_path}")
    # compression=None：默认的 permessage-deflate 会对 JPEG/深度载荷逐帧做空转压缩，
    # CPU 开销大而 JPEG 几乎压不动；深度压缩改在转发时显式完成。
    control_channel.set_main_loop(asyncio.get_running_loop())
    tasks = [asyncio.Future(), _stats_task(), loop_watchdog()]
    if story_path:
        # 剧情模式：只跑剧情播放器（不 import ai_main，避免拉起大脑/数字身体/邮件）
        from story_player import story_main
        tasks.append(story_main(story_path, config))
    else:
        from ai_main import ai_main
        tasks.append(ai_main())
    if replay_path:
        # 回放模式：AI 主循环照常跑，只是"手机"换成录制文件（relay/replay_feeder.py）
        from relay.replay_feeder import replay_main
        tasks.append(replay_main(replay_path, port, rate=replay_rate, start_at=replay_start))
    async with websockets.serve(handle, host, port, max_size=64 * 1024 * 1024, compression=None):
        await asyncio.gather(*tasks)


def _parse_args(argv=None):
    parser = argparse.ArgumentParser(
        description="PlanaClient 统一中继服务器（/phone /sensor /publish /subscribe "
        "/audio /control 共用一个端口）")
    source = parser.add_mutually_exclusive_group()
    source.add_argument(
        "--story", metavar="FILE", default=os.environ.get("PLANA_STORY", ""),
        help="剧情模式：播放指定剧情 JSON。"
        "不启动 AI 主循环，不需要 LLM / TTS / ardy API 进程")
    source.add_argument(
        "--replay", metavar="FILE", default="",
        help="回放模式：把手机录制的 .plnarec 文件当作虚拟手机喂进链路"
        "（录制功能见 PlanaClient-iOS-record 仓库）。AI/ASR/TTS/Godot 照常")
    parser.add_argument("--replay-rate", type=float, default=1.0,
                        help="回放倍速（默认 1.0 = 实时）")
    parser.add_argument("--replay-start", type=float, default=0.0,
                        help="从录制的第几秒开始回放（默认 0）")
    return parser.parse_args(argv)


if __name__ == "__main__":
    _args = _parse_args()
    try:
        asyncio.run(main(_args.story, _args.replay, _args.replay_rate, _args.replay_start))
    except KeyboardInterrupt:
        import ai_utils
        ai_utils.log("relay server exit", "EVENT")
    except:
        import traceback
        traceback.print_exc()
