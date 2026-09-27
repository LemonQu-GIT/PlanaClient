"""AI 主逻辑循环入口（必须跑在 server 进程内，server.py 启动时自动拉起）。

当前循环：每 10 秒随机挑一句日语问候 -> GPT-SoVITS api_v2 合成语音 ->
把完整语音发送到手机（/audio 下行，48k s16 stereo PCM；手机收齐后一次播放），
推流过程中按每块音频的 RMS 音量实时驱动 "あ" 口型（0~0.5，指数平滑），
说完渐变回 0。

GPT-SoVITS API 服务器由用户自行启动（推荐命令见 relay/tts_client.py 文件头）。
ARDY 动作模型不在本进程加载：另开终端跑 `python ardy_api_server.py`
（HTTP API + 自回归生成，经 /control 总线推帧给 Godot；本进程经
relay/ardy_motion.py 的 HTTP 薄客户端控制它，服务没开时只打一条警告）。

之后接入真正的 AI：改写 ai_main() 的循环体即可，可用接口：
    tts_client.synthesize_pcm(text)                     # 合成语音（48k s16 stereo）
    audio_relay.stream_pcm_to_phones(pcm, label, cb)    # 推流到手机（cb 收每块 RMS）
    control_channel.set_expression(shape, value, dur)   # 表情控制
    control_channel.on_message(handler)                 # 收 Godot 上报
    control_channel.set_expression_threadsafe(...)      # 从线程驱动
    ardy_motion.start() / set_prompt(...) / stop()      # ARDY 动作流（转发给 ardy_api_server.py）
    MOTION_REPERTOIRE / _motion_choreography()          # 动作编排（随机跳跃/走动/跳舞/待机）
"""
import asyncio
import random

from relay import ardy_motion, audio_relay, control_channel, tts_client

SPEAK_INTERVAL_SEC = 10.0   # 每次问候的间隔
SPEAK_LOOP_ENABLED = True   # 诊断结束，恢复问候循环
LIP_SHAPE = "あ"            # 口型形态键（张嘴，expression_catalog.gd 中的真键）
LIP_MAX = 0.7               # 口型强度上限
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

# 动作编排池（英文 prompt：LLM2Vec 编码器英文最佳）。换动作在下一生成窗生效，
# ardy 侧自然过渡不重启。走动会真的在摆放点附近走动（LOCK_ROOT_XZ=false）。
MOTION_REPERTOIRE = [
    "jumping in place joyfully, hopping on both feet with lively energy",
    "walking around casually with a relaxed cheerful stride, strolling here and there",
    "dancing happily, cute rhythmic dance with arm swings and hip sways",
    "twirling around playfully, light dance steps, spinning with arms out",
    "standing idle relaxed, subtle weight shifts, breathing softly, occasionally looking around",
]
MOTION_SWITCH_SEC_MIN = 18.0   # 每个动作的持续范围（秒），随机取值制造不规律感
MOTION_SWITCH_SEC_MAX = 30.0

_speak_lock = asyncio.Lock()   # 防止上一段还没说完下一轮又叠加推流
_motion_task = None            # 动作编排任务引用（防 GC）
_npz_playing = False           # Godot 正在循环播放离线动作 npz（编排/说话不切动作）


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


async def _motion_choreography() -> None:
    """动作编排：每 18~30 秒随机切换跳跃/走动/跳舞/待机。

    说话期间跳过切换（动作由 _speak_once 切到 TALK_PROMPT），说完由
    _speak_once 随机回到编排池，本任务只负责无语音时段的轮换。
    """
    last = None
    while True:
        try:
            await asyncio.sleep(
                random.uniform(MOTION_SWITCH_SEC_MIN, MOTION_SWITCH_SEC_MAX))
            if _npz_playing or _speak_lock.locked():
                continue   # npz 播放中/说话中：动作由对应流程控制，编排让位
            choice = last
            while choice == last:
                choice = random.choice(MOTION_REPERTOIRE)
            last = choice
            await ardy_motion.set_prompt(choice)
            print(f"ai_main: motion -> {choice[:48]}...")
        except Exception as error:
            print(f"ai_main choreography error: {error}")


async def _speak_once() -> None:
    """一个周期：随机问候 -> TTS 合成 -> 推流到手机 + 口型驱动 + 动作切换。"""
    text = random.choice(GREETINGS)
    print(f"ai_main: speaking: {text}")
    drive, rest = _make_mouth_driver()
    pcm = await tts_client.synthesize_pcm(text)
    if not pcm:
        print(
            "ai_main: TTS failed (GPT-SoVITS API started? see relay/tts_client.py header)")
        return
    # 说话期间动作切到"边说边打手势"；说完随机回到编排池（跳跃/走动/跳舞/待机）。
    # npz 播放期间不动 prompt（Godot 在播离线动作，实时流被忽略）
    if not _npz_playing:
        await ardy_motion.set_prompt(ardy_motion.TALK_PROMPT)
    sent = await audio_relay.stream_pcm_to_phones(pcm, "tts", drive)
    await rest()
    if not _npz_playing:
        await ardy_motion.set_prompt(random.choice(MOTION_REPERTOIRE))
    if not sent:
        print("ai_main: phone audio not on /audio, speech not delivered")


async def play_motion_npz(path: str) -> None:
    """让 Godot 循环播放离线动作 npz（如跳舞），并暂停 ardy 实时生成。

    npz 先用 generate_motion_offline.py 离线产出；播放期间动作编排与说话
    都不切 prompt，且自动暂停头部看向相机（大幅舞蹈下注视会扭脖子穿模）。
    配 resume_live_motion() 恢复实时动作流。
    """
    global _npz_playing
    _npz_playing = True
    await ardy_motion.stop()   # 暂停实时生成（服务没开也不影响 Godot 播 npz）
    await pause_head_look()
    sent = await control_channel.send_command({"type": "play_npz", "path": path})
    print(f"ai_main: play npz {path} (delivered={sent})")


async def resume_live_motion() -> None:
    """退出 npz 回放，恢复 ardy 实时动作流、动作编排与头部注视。"""
    global _npz_playing
    _npz_playing = False
    await control_channel.send_command({"type": "stop_npz"})
    await resume_head_look()
    ardy_motion.start()
    print("ai_main: resumed live motion")


async def set_head_look(enabled: bool) -> None:
    """暂停/恢复头部实时看向相机（眼睛/眨眼/表情不受影响）。

    暂停后头颈骨由身体动作自然带动（动作不映射头颈骨）；恢复后注视平滑
    重新接管。独立方法，可随时手动调用。
    """
    await control_channel.send_command({"type": "set_head_look", "enabled": enabled})


async def pause_head_look() -> None:
    """暂停头部看向相机。"""
    await set_head_look(False)


async def resume_head_look() -> None:
    """恢复头部看向相机。"""
    await set_head_look(True)


async def ai_main() -> None:
    """AI 主循环入口（问候 + 口型 + 动作编排：随机跳跃/走动/跳舞/待机）。"""
    global _motion_task
    ardy_motion.start()   # 转发给 ardy_api_server.py（独立进程）；Godot 接入 /control 后自动推帧
    _motion_task = asyncio.get_running_loop().create_task(_motion_choreography())

    if not SPEAK_LOOP_ENABLED:
        print("ai_main: greeting loop disabled (diagnostic mode), motion choreography only")
        return
    while True:
        # await play_motion_npz(r"E:\PlanaClient\PlanaServer\motions\ball.npz")
        try:
            if _speak_lock.locked():
                print("ai_main: previous speech still streaming, skip this cycle")
                continue
            async with _speak_lock:
                await _speak_once()
        except Exception as error:
            # 循环常驻，单次失败只记录不退出
            print(f"ai_main error: {error}")
        await asyncio.sleep(SPEAK_INTERVAL_SEC)
