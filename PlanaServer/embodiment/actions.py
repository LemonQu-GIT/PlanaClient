"""现实世界身体的"动作层"：说话、表情、视线、头部注视、动作编排、离线动作回放。

这一层只关心**怎么表达**，不关心**要不要表达**（那由 embodiment/brain.py 的
大脑与 runtime/router.py 的输出路由决定）。原来这些都堆在 ai_main.py 里，
重构时原样搬出来，行为保持不变；唯一的变化是 `_speak_text` 改名 `speak`，
并被 router 用来"用嘴说一句话"。

依赖链：embodiment/actions.py -> relay（control/audio/ardy/tts）
        embodiment/brain.py    -> actions + runtime
"""
import asyncio
import random
from pathlib import Path

import ai_utils
import inner_world
from relay import (
    ardy_motion,
    audio_relay,
    control_channel,
    tts_client,
)
from relay.brain_console import brain as _brain
from relay.config_util import load_config

config = load_config()

LIP_SHAPE = "あ"            # 口型形态键（张嘴，expression_catalog.gd 中的真键）
LIP_MAX = 0.7               # 口型强度上限
LIP_GAIN = 4.0              # RMS -> 表情值的增益（语音块 RMS 通常 0.02~0.25）
LIP_SMOOTH = 1.0            # 每块（200ms）向目标值趋近的比例，平滑口型
LIP_RELEASE_SEC = 0.0       # 说完后台嘴的渐变时长

DIALOG_HOLD_SEC = 6.0       # 说完话头顶气泡停留基数（秒），长句按字数延长

EXPR_FADE_SEC = 0.5         # expression 行为的表情渐变时长（秒），避免变脸瞬跳
EYESIGHT_MODES = ("gaze", "idle", "up", "down", "left", "right",
                  "hand", "Lhand", "Rhand")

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

# Godot 接入 /control 后自动循环播放的动捕 npz（mocap_recorder.py 产出，
# 放 motions/ 下；*_fixed.npz 是 --repair 修过解算跳变帧的版本）。
# 设为 None/"" 关闭"接入即播放"；resume_live_motion() 可退出。
GODOT_CONNECT_NPZ = ""
GODOT_CONNECT_DELAY_SEC = 1.0  # 等 Godot 场景/模型加载完再发播放命令

_speak_lock = asyncio.Lock()   # 防止上一段还没说完下一轮又叠加推流
_motion_task = None            # 动作编排任务引用（防 GC）
_npz_connect_task = None       # "Godot 接入即播放 npz"看门任务引用（防 GC）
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

    说话期间跳过切换（动作由 speak 切到 TALK_PROMPT），说完由 speak
    随机回到编排池，本任务只负责无语音时段的轮换。
    """
    last = None
    while True:
        try:
            await asyncio.sleep(
                random.uniform(MOTION_SWITCH_SEC_MIN, MOTION_SWITCH_SEC_MAX))
            if _npz_playing or _speak_lock.locked():
                continue   # npz 播放中/说话中：动作由对应流程控制，编排让位
            # 内心世界的活力低时不去蹦跳跳舞（犯懒），其余照常随机轮换
            world = inner_world.get_world()
            pool = world.motion_filter(MOTION_REPERTOIRE) if world \
                else MOTION_REPERTOIRE
            choice = last
            while choice == last:
                choice = random.choice(pool)
            last = choice
            await ardy_motion.set_prompt(choice)
            ai_utils.log(
                f"embodiment: motion -> {choice[:48]}...", "INFO", save=False)
        except Exception as error:
            ai_utils.log(f"embodiment choreography error: {error}", "ERROR")


async def speak(text: str, character=None) -> bool:
    """统一说话出口：GPT-SoVITS 合成 -> 推流手机 + 口型 + 说话动作。

    对话模型直接用 tts.text_lang（默认 zh）回复并按同一语言合成——日语参考
    音频跨语言合成中文，不经过翻译。说话期间持有 _speak_lock（动作编排据此让位）。
    character：哪个角色的声音（每个角色一套 TTS 权重；缺省普拉娜）。
    """
    if not text:
        return False
    speak_text = str(text)

    async with _speak_lock:
        ai_utils.log(f"embodiment: speaking: {speak_text}", "EVENT")
        # 头顶冒泡：开口即常驻显示台词（模型头顶气泡框，始终面向镜头）；
        # 说完按字数停留几秒自动淡出。TTS 失败也照常显示——听不到声音
        # 至少能看到台词。文本相同的二次下发只续期，不重播弹入动画。
        await control_channel.show_dialog(speak_text)
        drive, rest = _make_mouth_driver()
        async with _brain.thinking("TTS 合成语音"):
            pcm = await tts_client.synthesize_pcm(speak_text, character=character)
        if not pcm:
            ai_utils.log("embodiment: TTS failed (GPT-SoVITS API started? "
                         "see relay/tts_client.py header)", "ERROR")
            await control_channel.show_dialog(speak_text, DIALOG_HOLD_SEC)
            return False
        # 说话期间动作切到"边说边打手势"；说完随机回到编排池。
        # npz 播放期间不动 prompt（Godot 在播离线动作，实时流被忽略）
        if not _npz_playing:
            await ardy_motion.set_prompt(ardy_motion.TALK_PROMPT)
        sent = await audio_relay.stream_pcm_to_phones(pcm, "tts", drive)
        await rest()
        if not _npz_playing:
            await ardy_motion.set_prompt(random.choice(MOTION_REPERTOIRE))
        hold = min(12.0, DIALOG_HOLD_SEC + 0.08 * len(speak_text))
        await control_channel.show_dialog(speak_text, hold)
        if not sent:
            ai_utils.log("embodiment: phone audio not on /audio, speech not delivered",
                         "WARNING", save=False)
        return True


async def play_motion_npz(path: str) -> None:
    """让 Godot 循环播放离线动作 npz（如跳舞），并暂停 ardy 实时生成。"""
    global _npz_playing
    _npz_playing = True
    await ardy_motion.stop()   # 暂停实时生成（服务没开也不影响 Godot 播 npz）
    await pause_head_look()
    sent = await control_channel.send_command({"type": "play_npz", "path": path})
    ai_utils.log(f"embodiment: play npz {path} (delivered={sent})", "INFO")


async def resume_live_motion() -> None:
    """退出 npz 回放，恢复 ardy 实时动作流、动作编排与头部注视。"""
    global _npz_playing
    _npz_playing = False
    await control_channel.send_command({"type": "stop_npz"})
    await resume_head_look()
    ardy_motion.start()
    ai_utils.log("embodiment: resumed live motion", "INFO")


async def _play_npz_on_godot_connect() -> None:
    """看门 Godot 的 /control 接入：一连上（首次或断线重连）就循环播放
    GODOT_CONNECT_NPZ 指定的动捕 npz。"""
    if not GODOT_CONNECT_NPZ:
        return
    path = (Path(__file__).resolve().parent.parent /
            "motions" / GODOT_CONNECT_NPZ).as_posix()
    if not Path(path).exists():
        ai_utils.log(f"embodiment: 接入即播放的 npz 不存在: {path}", "ERROR")
        return
    was_connected = False
    while True:
        connected = bool(control_channel.CONTROL_CLIENTS)
        if connected and not was_connected:
            await asyncio.sleep(GODOT_CONNECT_DELAY_SEC)
            if control_channel.CONTROL_CLIENTS:   # 延迟里断开就不播了
                await play_motion_npz(path)
                await control_channel.set_mesh_visible("Plana's Umbrella_mesh", False)
        was_connected = connected
        await asyncio.sleep(0.5)


async def set_head_look(enabled: bool) -> None:
    """暂停/恢复头部实时看向相机（眼睛/眨眼/表情不受影响）。"""
    await control_channel.send_command({"type": "set_head_look", "enabled": enabled})


async def pause_head_look() -> None:
    await set_head_look(False)


async def resume_head_look() -> None:
    await set_head_look(True)


async def apply_expression(name: str, value: float = 1.0,
                           character=None) -> bool:
    """LLM expression 行为出口：按角色自己的表情目录设置表情。

    每个角色一套表情目录（characters.Character.expression，键是 PlanaModel 的
    形态键名）；换表情先把目录内其他键渐变归零再上目标键（表情互不残留），
    "default" 恢复默认脸（全部归零）。目录的 blink 字段经 set_blink 命令
    同步给 Godot：闭眼类表情（blink=False）暂停随机眨眼。返回是否命中已知表情名。
    """
    import characters as _characters

    char = character or _characters.get()
    catalog = char.expression or {}
    name = str(name)
    entry = catalog.get(name)
    if entry is None:
        ai_utils.log(f"embodiment: 角色 {char.id} 没有表情 {name}", "WARNING",
                     save=False)
        return False
    try:
        value = max(0.0, min(float(value), 1.0))
    except (TypeError, ValueError):
        value = 1.0
    if name == "default":
        for item in catalog.values():
            if "shape" in item:
                await control_channel.set_expression(item["shape"], 0.0, EXPR_FADE_SEC)
    else:
        shape = entry["shape"]
        for item in catalog.values():   # 旧表情先归零，避免多键残留叠加
            other = item.get("shape")
            if other and other != shape:
                await control_channel.set_expression(other, 0.0, EXPR_FADE_SEC)
        await control_channel.set_expression(shape, value, EXPR_FADE_SEC)
    # 眨眼策略跟表情走（default 恢复眨眼），独立命令、不参与渐变
    await control_channel.send_command(
        {"type": "set_blink", "enabled": bool(entry.get("blink", True))})
    return True


async def set_eyesight(mode: str) -> bool:
    """LLM eyesight 行为出口：切换视线模式（EYESIGHT_MODES / world:<物体名>）。"""
    mode = str(mode).strip()
    if mode.startswith("world:"):
        target = mode.split(":", 1)[1].strip()
        inner = inner_world.get_world()
        world = getattr(inner, "world", None) if inner else None
        arkit = (await asyncio.to_thread(world.target_arkit, target)
                 if world else None)
        if not arkit:
            reason = getattr(world, "last_target_error", "") if world else ""
            detail = {
                "no_marker": "当前会话没有可用的 marker 位姿（请确认标记在画面里/串流正常）",
                "no_entity": "world.json 里没有这个实体",
                "bad_transform": "marker 位姿无法解析",
            }.get(reason, "")
            ai_utils.log(f"embodiment: 世界记忆里找不到视线目标 {target}"
                         + (f"（{detail}）" if detail else ""), "WARNING")
            return False
        await control_channel.send_command({
            "type": "set_eyesight_arkit",
            "arkit": arkit,
            "target": target,
        })
        ai_utils.log(f"embodiment: eyesight -> world:{target} {arkit}", "INFO")
        return True
    if mode not in EYESIGHT_MODES:
        ai_utils.log(f"embodiment: 未知视线模式 {mode}", "WARNING", save=False)
        return False
    await control_channel.send_command({"type": "set_eyesight", "mode": mode})
    ai_utils.log(f"embodiment: eyesight -> {mode}", "INFO", save=False)
    return True


def start_background() -> list:
    """启动动作编排 / npz 看门任务（返回任务列表，供 ai_main 持有防 GC）。"""
    global _motion_task, _npz_connect_task
    tasks = []
    if config["ardy"].get("motion_choreography", True):
        _motion_task = asyncio.get_running_loop().create_task(_motion_choreography())
        tasks.append(_motion_task)
    if GODOT_CONNECT_NPZ:
        _npz_connect_task = asyncio.get_running_loop().create_task(
            _play_npz_on_godot_connect())
        tasks.append(_npz_connect_task)
    return tasks


def latest_frame() -> bytes | None:
    """兼容旧引用（真实实现在 embodiment/perceive.py）。"""
    from .perceive import latest_frame as _latest
    return _latest()
