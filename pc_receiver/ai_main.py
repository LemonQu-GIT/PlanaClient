"""AI 主逻辑循环入口（必须跑在 server 进程内，server.py 启动时自动拉起）。

当前循环：每 10 秒随机挑一句日语问候 -> GPT-SoVITS api_v2 合成语音 ->
把完整语音发送到手机（/audio 下行，48k s16 stereo PCM；手机收齐后一次播放），
推流过程中按每块音频的 RMS 音量实时驱动 "あ" 口型（0~0.5，指数平滑），
说完渐变回 0。

GPT-SoVITS API 服务器由用户自行启动（推荐命令见 relay/tts_client.py 文件头）。

之后接入真正的 AI：改写 ai_main() 的循环体即可，可用接口：
    tts_client.synthesize_pcm(text)                     # 合成语音（48k s16 stereo）
    audio_relay.stream_pcm_to_phones(pcm, label, cb)    # 推流到手机（cb 收每块 RMS）
    control_channel.set_expression(shape, value, dur)   # 表情控制
    control_channel.on_message(handler)                 # 收 Godot 上报
    control_channel.set_expression_threadsafe(...)      # 从线程驱动
"""
import asyncio
import random

from relay import audio_relay, control_channel, tts_client

SPEAK_INTERVAL_SEC = 15.0   # 每次问候的间隔
SPEAK_LOOP_ENABLED = False  # 诊断参考音频期间暂停问候循环（True 恢复）
LIP_SHAPE = "あ"            # 口型形态键（张嘴，expression_catalog.gd 中的真键）
LIP_MAX = 0.6               # 口型强度上限
LIP_GAIN = 4.0              # RMS -> 表情值的增益（语音块 RMS 通常 0.02~0.25）
LIP_SMOOTH = 1.0            # 每块（200ms）向目标值趋近的比例，平滑口型
LIP_RELEASE_SEC = 0.0       # 说完后台嘴的渐变时长

GREETINGS = [
    "おはようございます、先生！今日もよろしくお願いしますね。",
    "こんにちは！先生、お仕事お疲れ様です。",
    "あの、先生、ちょっとお話しませんか？",
    "こんばんは。今日も一日、お疲れ様でした。",
    "先生、おかえりなさい！ずっと待ってました。",
    "ねえねえ、先生、お茶でも飲みませんか？",
    "ふふ、先生の顔を見ると安心します。",
    "先生、無理しないでくださいね。休んでください。",
]

_speak_lock = asyncio.Lock()  # 防止上一段还没说完下一轮又叠加推流


def _make_mouth_driver():
    """口型驱动器：推流每块音频回调一次 RMS，平滑推进 あ 的强度。"""
    state = {"value": 0.0}

    async def drive(rms: float) -> None:
        target = min(LIP_MAX, rms * LIP_GAIN)
        state["value"] += (target - state["value"]) * LIP_SMOOTH
        await control_channel.set_expression(LIP_SHAPE, state["value"])

    async def rest() -> None:
        state["value"] = 0.0
        await control_channel.set_expression(LIP_SHAPE, 0.0, LIP_RELEASE_SEC)

    return drive, rest


async def _speak_once() -> None:
    """一个周期：随机问候 -> TTS 合成 -> 推流到手机 + 口型驱动。"""
    text = random.choice(GREETINGS)
    print(f"ai_main: speaking: {text}")
    drive, rest = _make_mouth_driver()
    pcm = await tts_client.synthesize_pcm(text)
    if not pcm:
        print(
            "ai_main: TTS failed (GPT-SoVITS API started? see relay/tts_client.py header)")
        return
    sent = await audio_relay.stream_pcm_to_phones(pcm, "tts", drive)
    await rest()
    if not sent:
        print("ai_main: phone audio not on /audio, speech not delivered")


async def ai_main() -> None:
    """AI 主循环入口（当前：每 10s 随机日语问候 + 口型）。"""
    if not SPEAK_LOOP_ENABLED:
        print("ai_main: greeting loop disabled (diagnostic mode)")
        return
    print(f"ai_main: speech loop started (every {SPEAK_INTERVAL_SEC:.0f}s, "
          f"lip '{LIP_SHAPE}' 0~{LIP_MAX})")
    while True:
        await asyncio.sleep(SPEAK_INTERVAL_SEC)
        try:
            if _speak_lock.locked():
                print("ai_main: previous speech still streaming, skip this cycle")
                continue
            async with _speak_lock:
                await _speak_once()
        except Exception as error:
            # 循环常驻，单次失败只记录不退出
            print(f"ai_main error: {error}")
