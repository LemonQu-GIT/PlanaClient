"""AI 主逻辑循环入口（必须跑在 server 进程内，server.py 启动时自动拉起）。

复刻自桌宠项目（E:/Azalea/pet/ai.py）的大脑-对话双模型架构，适配到 AR 场景：

  每轮循环取"Godot 回传流的最新一帧"当眼睛（/publish 总线上的 JPEG，即手机
  屏幕上的 AR 合成画面：真实环境 + 模型本体），按优先级组装触发语境：
      用户说话（Qwen3-ASR 语音转文字，relay/events.py 队列）
      > 摸头（Godot character_controller.gd 检测手部贴头，经 /control 上报）
      > 戳一戳（Godot 检测伸直的食指伸入脸球，经 /control 上报）
      > 计划触发（大脑自己排的 schedule）
      > 空闲主动说话
  触发经过去抖（relay/events.py）：手机 VAD 开口时发 speech_start，此后
  "最后一次触发（开口/成句/摸头/戳一戳）后安静 trigger_quiet_sec 秒且没有
  进行中的语音管线（话说完+转写出文本）"才开工，期间新触发刷新窗口。手机
  没接入 /audio 时整个 AI 循环待机，连上后自动恢复。
  先过"大脑"模型（control）：带工具调用，输出行为 JSON
  （chat/motion/schedule/expression/eyesight）；
  chat 行为再交给"对话"模型生成回复（system prompt 带全量长期记忆），最后
  GPT-SoVITS 合成语音推流到手机（/audio 下行），推流中按 RMS 驱动 "あ" 口型。
  长期记忆：memory.md 一行一条存 memory_dir（memory_utils.py），每轮全量
  注入对话 system prompt，对话后由 LLM 抽取新条目（带查重）。
  桌宠特有的移动/爬窗等动作不做。

GPT-SoVITS API 服务器由用户自行启动（推荐命令见 relay/tts_client.py 文件头）。
Qwen3-ASR 转写同样走独立进程 `python asr_api.py`（HTTP API + Qwen3-ASR-0.6B，
relay/audio_relay.py 经 HTTP 调用它；服务没开时只影响语音转写，其余照常）。
ARDY 动作模型不在本进程加载：另开终端跑 `python ardy_api_server.py`
（HTTP API + 自回归生成，经 /control 总线推帧给 Godot；本进程经
relay/ardy_motion.py 的 HTTP 薄客户端控制它，服务没开时只打一条警告）。

所有配置在 configs/config.json（relay/config_util.py 加载）。
"""
import asyncio
import random
import time
import traceback
from datetime import datetime
from pathlib import Path

from openai.types.chat import ChatCompletionMessageParam

from relay import (
    ardy_motion,
    audio_relay,
    control_channel,
    events,
    stream_relay,
    tts_client,
)
from relay.config_util import load_config
import ai_utils
import inner_world
import memory_utils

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
# eyesight 行为的视线模式：gaze=注视用户（默认）；idle=停止跟踪（视线停在原地）；
# up/down/left/right=看向用户视角的四个方向；hand/Lhand/Rhand=盯着手看
# （hand 默认右手，Lhand 左手，Rhand 右手）。手不在画面时 Godot 端每帧自动
# 回看相机（模式保持不变），手回到画面继续看手，Python 端无需感知手的出没；
# world:<物体名> = 看向世界记忆（world.json）里某个东西记住的位置，
# 目标名由 WorldMemory.find_entity 解析，坐标由 room -> ARKit 反算后发给 Godot。
# Godot 端见 receiver 的 set_eyesight / set_eyesight_arkit。

FRAME_MAX_AGE_SEC = 30.0    # 回传帧超过该秒数视为过期（Godot 没在跑），不喂给大脑

# 主动说话的基础间隔（秒），由 llm.talk_frequency 决定；空闲轮次会自动拉长
TALK_FREQUENCY_SLEEP = {"low": 20.0, "high": 5.0}
SLEEP_TIME_DEFAULT = 10.0
SLEEP_TIME_MAX = 90.0       # 空闲间隔拉长上限（用户说话/摸头随时打断，不会迟钝）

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

# "gen_20261005_125553_a_japanese_girl_jumping_happily.npz"
GODOT_CONNECT_NPZ = ""
GODOT_CONNECT_DELAY_SEC = 1.0  # 等 Godot 场景/模型加载完再发播放命令

_speak_lock = asyncio.Lock()   # 防止上一段还没说完下一轮又叠加推流
_motion_task = None            # 动作编排任务引用（防 GC）
_npz_connect_task = None       # "Godot 接入即播放 npz"看门任务引用（防 GC）
_npz_playing = False           # Godot 正在循环播放离线动作 npz（编排/说话不切动作）

# 控制台状态机 UI（Chain of Brain：转圈状态行/阶段行/LLM 流式回显，只上控制台
# 不写 latest.log），独立成模块以便 relay/stats.py 等复用 set_note
from relay.brain_console import brain as _brain, short as _short  # noqa: E402


def _base_sleep_time() -> float:
    return TALK_FREQUENCY_SLEEP.get(
        str(config["llm"].get("talk_frequency", "normal")), SLEEP_TIME_DEFAULT)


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

    说话期间跳过切换（动作由 _speak_text 切到 TALK_PROMPT），说完由
    _speak_text 随机回到编排池，本任务只负责无语音时段的轮换。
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
                f"ai_main: motion -> {choice[:48]}...", "INFO", save=False)
        except Exception as error:
            ai_utils.log(f"ai_main choreography error: {error}", "ERROR")


async def _speak_text(text: str) -> bool:
    """统一说话出口：GPT-SoVITS 合成 -> 推流手机 + 口型 + 说话动作。

    对话模型直接用 tts.text_lang（默认 zh）回复并按同一语言合成——日语参考
    音频跨语言合成中文，不经过翻译。说话期间持有 _speak_lock（动作编排据此让位）。
    """
    if not text:
        return False
    speak_text = str(text)

    async with _speak_lock:
        ai_utils.log(f"ai_main: speaking: {speak_text}", "EVENT")
        # 头顶冒泡：开口即常驻显示台词（模型头顶气泡框，始终面向镜头）；
        # 说完按字数停留几秒自动淡出。TTS 失败也照常显示——听不到声音
        # 至少能看到台词。文本相同的二次下发只续期，不重播弹入动画。
        await control_channel.show_dialog(speak_text)
        drive, rest = _make_mouth_driver()
        async with _brain.thinking("TTS 合成语音"):
            pcm = await tts_client.synthesize_pcm(speak_text)
        if not pcm:
            ai_utils.log("ai_main: TTS failed (GPT-SoVITS API started? "
                         "see relay/tts_client.py header)", "ERROR")
            await control_channel.show_dialog(speak_text, DIALOG_HOLD_SEC)
            return False
        # 说话期间动作切到"边说边打手势"；说完随机回到编排池（跳跃/走动/跳舞/待机）。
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
            ai_utils.log("ai_main: phone audio not on /audio, speech not delivered",
                         "WARNING", save=False)
        return True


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
    ai_utils.log(f"ai_main: play npz {path} (delivered={sent})", "INFO")


async def resume_live_motion() -> None:
    """退出 npz 回放，恢复 ardy 实时动作流、动作编排与头部注视。"""
    global _npz_playing
    _npz_playing = False
    await control_channel.send_command({"type": "stop_npz"})
    await resume_head_look()
    ardy_motion.start()
    ai_utils.log("ai_main: resumed live motion", "INFO")


async def _play_npz_on_godot_connect() -> None:
    """看门 Godot 的 /control 接入：一连上（首次或断线重连）就循环播放
    GODOT_CONNECT_NPZ 指定的动捕 npz。

    重连也重放（Godot 重启后动作从头循环）；期间 _npz_playing 置位，
    动作编排与大脑 motion 行为自动让位。发 0.5s 轮询足够，不值得动 relay。
    """

    if not GODOT_CONNECT_NPZ:
        return
    path = (Path(__file__).resolve().parent /
            "motions" / GODOT_CONNECT_NPZ).as_posix()
    if not Path(path).exists():
        ai_utils.log(f"ai_main: 接入即播放的 npz 不存在: {path}", "ERROR")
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


async def apply_expression(name: str, value: float = 1.0) -> bool:
    """LLM expression 行为出口：按 ai_utils.expression_dict 设置表情。

    与口型驱动同一通路（control_channel.set_expression，带渐变时长）。
    每次设置先把目录内其他表情键渐变归零再上目标键（表情互不残留），
    "default" 恢复默认脸（全部归零）。目录的 blink 字段经 set_blink 命令
    同步给 Godot：闭眼类表情（blink=False）暂停随机眨眼，避免跟表情打架；
    不随 set_expression 携带是因为口型驱动的高频 あ 命令会把它冲掉。
    口型 あ、眨眼 まばたき 仍由系统自驱动；摸头期间 笑い 的临时占用由
    character_controller 按远程基准值自动恢复。返回是否命中已知表情名。
    """
    name = str(name)
    entry = ai_utils.expression_dict.get(name)
    if entry is None:
        ai_utils.log(f"ai_main: 未知表情 {name}", "WARNING", save=False)
        return False
    try:
        value = max(0.0, min(float(value), 1.0))
    except (TypeError, ValueError):
        value = 1.0
    if name == "default":
        for e in ai_utils.expression_dict.values():
            if "shape" in e:
                await control_channel.set_expression(e["shape"], 0.0, EXPR_FADE_SEC)
    else:
        shape = entry["shape"]
        for e in ai_utils.expression_dict.values():   # 旧表情先归零，避免多键残留叠加
            other = e.get("shape")
            if other and other != shape:
                await control_channel.set_expression(other, 0.0, EXPR_FADE_SEC)
        await control_channel.set_expression(shape, value, EXPR_FADE_SEC)
    # 眨眼策略跟表情走（default 恢复眨眼），独立命令、不参与渐变
    await control_channel.send_command(
        {"type": "set_blink", "enabled": bool(entry.get("blink", True))})
    return True


async def set_eyesight(mode: str) -> bool:
    """LLM eyesight 行为出口：切换视线模式（EYESIGHT_MODES / world:<物体名>）。

    gaze=注视用户；idle=停止跟踪（Godot 端停写头颈/眼球，视线停在原地，
    动作同步跳过头颈写入防打架）；up/down/left/right=看向用户视角四方向；
    hand/Lhand/Rhand=盯着手看（手不在画面 Godot 端自动回看相机，模式保持）；
    world:<物体名> = 看向世界记忆里某个东西记住的位置（房间坐标 -> ARKit，
    Godot 再换算到自己的世界）。找不到目标时返回 False、保持原视线。
    """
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
            ai_utils.log(f"ai_main: 世界记忆里找不到视线目标 {target}"
                         + (f"（{detail}）" if detail else ""), "WARNING")
            return False
        await control_channel.send_command({
            "type": "set_eyesight_arkit",
            "arkit": arkit,
            "target": target,
        })
        ai_utils.log(f"ai_main: eyesight -> world:{target} {arkit}",
                     "INFO")
        return True
    if mode not in EYESIGHT_MODES:
        ai_utils.log(f"ai_main: 未知视线模式 {mode}", "WARNING", save=False)
        return False
    await control_channel.send_command({"type": "set_eyesight", "mode": mode})
    ai_utils.log(f"ai_main: eyesight -> {mode}", "INFO", save=False)
    return True


def _latest_frame() -> bytes | None:
    """Godot 回传流最新一帧 JPEG（手机屏幕上的 AR 合成画面）。

    超过 FRAME_MAX_AGE_SEC 没有新帧（Godot 没在跑/没接 /publish）时视为
    没有画面，让大脑只凭文本语境决策。
    """
    if not stream_relay.STREAM_LATEST:
        return None
    age = time.monotonic() - stream_relay.STREAM_LAST_TIME
    if age > FRAME_MAX_AGE_SEC:
        return None
    return bytes(stream_relay.STREAM_LATEST)


def _frame_or_none_text(frame: bytes | None) -> str:
    return "" if frame is not None else "（当前拿不到画面，不要描述你看到的东西。）"


async def ai_brain_core() -> None:
    """大脑主循环（用户消息 > 摸头 > 计划 > 空闲主动说话）。

    控制台另有状态机式实时日志层（_brain：转圈状态行 / 阶段行 / LLM 流式
    回显，见 relay/brain_console.py），不写 latest.log；ai_utils.log 只保留
    要落文件的事件（控制台上屏前会经钩子先清掉状态行）。
    """
    control_sys_prompt = ai_utils.control_sys_prompt
    chat_sys_prompt = ai_utils.chat_sys_prompt

    # 内心世界：情绪/关系/时间感/好奇/视觉记忆/反思（跨轮持续、落盘持久，
    # 见 inner_world.py）。MemoryManager 随后注入（反思解答好奇时写记忆）。
    async with _brain.thinking("INNER 内心世界加载"):
        world = await asyncio.to_thread(inner_world.InnerWorld)
        await asyncio.to_thread(world.tick)
    _brain.stage("✓", "INNER",
                 f"{world.relationship.stage()[0]} · {world.emotions.summary()}")
    _brain.set_mood(world.console_note())

    # 内心状态块并入大脑 system prompt（须在 control_context 首次落盘前就位）
    inner_block = world.control_context_block()
    if inner_block:
        control_sys_prompt += f"\n\n{inner_block}"

    fcm = await asyncio.to_thread(ai_utils.load_context, "control_context")
    if fcm:
        control_messages: list[ChatCompletionMessageParam] = fcm
        # 上次保存的 system 消息里是旧的内心状态快照，刷成当前内容
        if control_messages and control_messages[0].get("role") == "system":
            control_messages[0]["content"] = control_sys_prompt
    else:
        control_messages: list[ChatCompletionMessageParam] = [
            {"role": "system", "content": control_sys_prompt}]
        await asyncio.to_thread(
            ai_utils.save_context, control_messages, "control_context")

    # 长期记忆整块并入对话 system prompt（全量在场，无检索环节）
    async with _brain.thinking("MEMORY 记忆库加载"):
        manager = await asyncio.to_thread(memory_utils.MemoryManager)
        mem_prompt = manager.get_memory_prompt()
    world.manager = manager
    if mem_prompt:
        _brain.stage("✓", "MEMORY",
                     f"记忆库 {len(manager.entries)} 条，全量注入")
    else:
        _brain.stage("✓", "MEMORY", "记忆库为空")
    # 对话模型与大脑共用同一份内心认知（记忆 + 内心状态块）
    chat_sys_prompt = ai_utils.chat_sys_prompt + \
        (f"\n\n{mem_prompt}" if mem_prompt else "")
    if inner_block:
        chat_sys_prompt += f"\n\n{inner_block}"

    fcm_chat = await asyncio.to_thread(ai_utils.load_context, "chat_context")
    if fcm_chat:
        chat_messages: list[ChatCompletionMessageParam] = fcm_chat
        # 上次保存的 system 消息里是旧记忆快照，刷成当前内容
        if chat_messages and chat_messages[0].get("role") == "system":
            chat_messages[0]["content"] = chat_sys_prompt
    else:
        chat_messages: list[ChatCompletionMessageParam] = [
            {"role": "system", "content": chat_sys_prompt}]
        await asyncio.to_thread(ai_utils.save_context, chat_messages, "chat_context")

    last_activity_time = time.time()

    base_sleep = _base_sleep_time()

    schedule: list[dict] = []
    schedule_run = None

    consecutive_failures = 0
    no_respond_loops = 0
    # 休眠轮询里取到但还没处理的触发事件（带到下一轮循环顶，防止 pop 后丢失）
    pending_user_msg: str | None = None
    pending_head_pat = False
    pending_poke = False
    # 触发去抖窗口（秒）：最后一次触发后安静这么久才交给 AI
    quiet_sec = float(config["llm"].get("trigger_quiet_sec", 2.0))

    while True:
        # 手机没接入（/audio）：说话没人收、回复没人听，AI 循环整体待机，
        # 直到手机连上再恢复（触发的去抖与事件队列不受待机影响）
        if not audio_relay.AUDIO_PHONES:
            _brain.status("⏸", "待机  等待手机接入 /audio ...")
            await asyncio.sleep(2.0)
            continue

        this_round_user_msg = pending_user_msg
        pending_user_msg = None
        if this_round_user_msg is None:
            this_round_user_msg = events.pop_user_message()
        this_round_head_pat = pending_head_pat or events.pop_head_pat()
        pending_head_pat = False
        this_round_poke = pending_poke or events.pop_poke()
        pending_poke = False

        user_triggered = this_round_user_msg is not None
        head_pat_triggered = bool(this_round_head_pat)
        poke_triggered = bool(this_round_poke)

        triggers = [name for flag, name in (
            (user_triggered, "用户消息"),
            (head_pat_triggered, "摸头"),
            (poke_triggered, "戳一戳"),
            (schedule_run is not None, "计划")) if flag] or ["空闲"]
        _brain.round_start("+".join(triggers))

        try:
            now = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
            now_time = time.time()

            frame = _latest_frame()
            if frame is not None:
                frame_age = max(0.0, time.monotonic() -
                                stream_relay.STREAM_LAST_TIME)
                _brain.stage("✓", "VISION",
                             f"拿到画面（JPEG {len(frame) // 1024}KB，{frame_age:.1f}s 前）")
            else:
                _brain.stage("!", "VISION", "无画面（Godot 未回传），仅凭文本决策")

            # 触发类型（内心世界的事件入账与观察调度用）
            if user_triggered and this_round_user_msg:
                trigger_kind = "user_message"
            elif head_pat_triggered:
                trigger_kind = "head_pat"
            elif poke_triggered:
                trigger_kind = "poke"
            elif schedule_run:
                trigger_kind = "schedule"
            else:
                trigger_kind = "idle"

            # 空闲轮到点的"观察"：情景视觉记忆 + 好奇扫描（合并一次视觉 LLM 调用）。
            # 用户触发轮不做——用户在等回复，观察留到安静时。
            observed = False
            if (trigger_kind == "idle" and frame is not None
                    and world.observe_due(now_time)):
                observed = True
                async with _brain.thinking("OBSERVE 观察画面"):
                    obs = await asyncio.to_thread(world.observe, frame)
                scene = obs.get("scene")
                if scene:
                    _brain.stage("✓", "OBSERVE",
                                 f"{scene['hm']} {scene['desc']}"
                                 + ("（📷存入相册）" if scene.get("img") else ""))
                for nq in obs.get("new_questions", []):
                    _brain.stage("✓", "CURIOSITY", f"新的好奇：{_short(nq, 60)}")

            # 空闲轮的房间扫描：YOLO 框 + 深度 -> 房间坐标，Gemma 补语义。
            # 与 OBSERVE 同一轮只跑一个视觉调用（用户不在等，下一轮再补）。
            if (trigger_kind == "idle" and not observed
                    and world.world_scan_due(now_time)):
                async with _brain.thinking("WORLD 更新房间记忆"):
                    wres = await asyncio.to_thread(world.scan_world)
                if wres.get("ok"):
                    for name in wres.get("new", []):
                        _brain.stage("✓", "WORLD", f"新看到：{name}")
                    for name in wres.get("moved", []):
                        _brain.stage("✓", "WORLD", f"移动：{name}")
                elif wres.get("reason") == "no_marker":
                    _brain.stage("!", "WORLD", "没看到房间标记")

            # ========= 优先级：用户聊天 > 摸头 > 戳一戳 > 计划触发 > 常规 idle =========
            # 全部统一进入 control_reply 大脑决策，不再绕过大脑
            if user_triggered and this_round_user_msg:
                no_respond_loops = 0
                user_text = this_round_user_msg
                _brain.stage("✓", "INPUT", f"用户消息：{_short(user_text)}")
                ai_utils.log(f"处理用户消息：{user_text}", "INFO", show=False)
                assembled_content = (
                    f"现在是 {now}。用户对你说了一句话（语音转文字），消息内容为：\n"
                    f"'''{user_text}'''\n请根据画面判断你的行为。"
                    + _frame_or_none_text(frame))
                schedule_run = None

            elif head_pat_triggered:
                no_respond_loops = 0
                _brain.stage("✓", "INPUT", "摸头事件")
                ai_utils.log("处理摸头事件", "INFO", show=False)
                assembled_content = (
                    f"现在是 {now}。用户伸手摸了摸你的头。请根据画面判断你的行为。"
                    + _frame_or_none_text(frame))
                schedule_run = None

            elif poke_triggered:
                no_respond_loops = 0
                _brain.stage("✓", "INPUT", "戳一戳事件")
                ai_utils.log("处理戳一戳事件", "INFO", show=False)
                assembled_content = (
                    f"现在是 {now}。用户伸出食指戳了戳你的脸。请根据画面判断你的行为。"
                    + _frame_or_none_text(frame))
                schedule_run = None

            elif schedule_run:
                no_respond_loops += 1
                _brain.stage("✓", "INPUT",
                             f"计划触发：{schedule_run['content']}")
                ai_utils.log(
                    f"计划触发: {schedule_run['content']} (计划时间: "
                    f"{datetime.fromtimestamp(schedule_run['time']).strftime('%Y-%m-%d %H:%M:%S')})",
                    "INFO", show=False)
                assembled_content = (
                    f"计划触发: {schedule_run['content']} "
                    f"(计划时间: {datetime.fromtimestamp(schedule_run['time']).strftime('%Y-%m-%d %H:%M:%S')})")
                schedule.remove(schedule_run)
                schedule_run = None
            else:
                no_respond_loops += 1
                _brain.stage("→", "INPUT",
                             f"空闲窗口主动醒来（距上次行为 "
                             f"{now_time - last_activity_time:.0f}s）")
                assembled_content = (
                    f"现在是 {now}，距离你上一次做出行为过去了"
                    f"{now_time - last_activity_time:.2f}秒。请根据画面判断你的行为。"
                    + _frame_or_none_text(frame))

            # 内心世界：备注先取（重逢/偏离判断依赖上一次互动的旧时间戳），
            # 再入账（情绪冲量/关系增量/习惯记录）。计划完成算帮老师办成了事。
            round_notes = world.round_notes(trigger_kind == "user_message")
            if trigger_kind == "schedule":
                world.on_schedule_done()
            else:
                world.on_trigger(trigger_kind, now_time)
            pending_ask = None
            if trigger_kind == "idle":
                pending_ask = world.curiosity.take_question_to_ask(now_time)
                if pending_ask is not None:
                    round_notes.append(
                        f"你心里一直好奇一个问题（已经看到过"
                        f"{pending_ask.get('seen_count', 0)}次）："
                        f"「{pending_ask['question']}」。"
                        f"如果画面里老师在场且不忙，可以主动问问TA。")
            if round_notes:
                assembled_content += "\n\n[内心动态]\n" + "\n".join(
                    f"- {n}" for n in round_notes)
            chat_executed = False

            if config["llm"]["talk_frequency"] == "low":
                assembled_content = "用户希望普拉娜尽量少说话。" + assembled_content
            elif config["llm"]["talk_frequency"] == "high":
                assembled_content = "用户希望普拉娜尽量多说话。" + assembled_content

            content_parts: list[dict] = [
                {"type": "text", "text": assembled_content}]
            if frame is not None:
                content_parts.append(ai_utils.image_part(frame))
            control_messages.append({"role": "user", "content": content_parts})

            async with _brain.thinking("CONTROL 大脑决策", stream=True) as sink:
                control_reply = str(await asyncio.to_thread(
                    ai_utils.run_llm_with_tools, control_messages, on_delta=sink))
            ai_utils.remove_image(control_messages)
            control_messages = ai_utils.truncate_context(
                control_messages, sys_prompt=control_sys_prompt)

            if control_reply:
                last_activity_time = time.time()
                control_reply_json = ai_utils.format_response(control_reply)
                if isinstance(control_reply_json, dict):
                    control_reply_json = [control_reply_json]

                if isinstance(control_reply_json, list):
                    if not control_reply_json:
                        _brain.stage("✓", "DECISION", "空列表（保持安静）")
                    for task in control_reply_json:
                        if not isinstance(task, dict):
                            continue
                        _brain.stage("✓", "DECISION", str(
                            task.get("action", "?")))
                        reason = task.get("reason", "")
                        if reason:
                            _brain.stage("→", "REASON", str(reason), para=True)

                    # 第一遍：chat 任务先跑对话模型（长期记忆已在 system prompt）
                    # 拿到回复文本
                    for task in control_reply_json:
                        if not isinstance(task, dict) or task.get("action") != "chat":
                            continue
                        reason = task.get("reason", "")

                        ai_utils.log(
                            f"正在处理"
                            f"{'用户消息' if user_triggered and this_round_user_msg else '对话任务'}"
                            f"，原因: {reason}",
                            "EVENT", show=False)

                        chat_frame = _latest_frame()
                        if user_triggered and this_round_user_msg:
                            chat_user_prompt_text = (
                                f"现在是:{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}。"
                                f"用户对你说（语音转文字）：\n'''{this_round_user_msg}'''\n"
                                f"大脑给出的对话原因：{reason}" + _frame_or_none_text(chat_frame))
                        elif head_pat_triggered:
                            chat_user_prompt_text = (
                                f"现在是:{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}。"
                                f"用户摸了摸你的头。大脑给出的对话原因：{reason}"
                                + _frame_or_none_text(chat_frame))
                        elif poke_triggered:
                            chat_user_prompt_text = (
                                f"现在是:{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}。"
                                f"用户伸出食指戳了戳你的脸。大脑给出的对话原因：{reason}"
                                + _frame_or_none_text(chat_frame))
                        else:
                            chat_user_prompt_text = (
                                f"现在是:{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}。"
                                f"大脑指令对话原因：{reason}" + _frame_or_none_text(chat_frame))

                        # 房间记忆动态块（每轮刷新；system prompt 里的
                        # inner_block 是启动快照，房间变化不能只靠它）
                        room_block = world.world_chat_block()
                        if room_block:
                            chat_user_prompt_text += "\n\n" + room_block

                        chat_parts: list[dict] = [
                            {"type": "text", "text": chat_user_prompt_text}]
                        if chat_frame is not None:
                            chat_parts.append(ai_utils.image_part(chat_frame))
                        chat_messages.append(
                            {"role": "user", "content": chat_parts})  # type:ignore

                        async with _brain.thinking("CHAT 生成回复", stream=True) as sink:
                            chat_reply = await asyncio.to_thread(
                                ai_utils.run_llm_with_tools, chat_messages,
                                on_delta=sink)
                        ai_utils.remove_image(chat_messages)
                        chat_messages = ai_utils.truncate_context(
                            chat_messages, sys_prompt=chat_sys_prompt)

                        if chat_reply:
                            reply_text = str(chat_reply)
                            task["reply_text"] = reply_text
                            _brain.stage("✓", "CHAT",
                                         f"回复完成（{len(reply_text)} 字）")
                            if user_triggered and this_round_user_msg:
                                mem_for = this_round_user_msg
                            else:
                                mem_for = reason
                            async with _brain.thinking("LEARN 整理长期记忆"):
                                new_memories = await asyncio.to_thread(
                                    manager.generate_memories, mem_for, chat_reply)
                            added_texts: list[str] = []
                            for mem in new_memories:
                                if not isinstance(mem, dict):
                                    continue
                                mem_content = await asyncio.to_thread(
                                    manager.add_memory,
                                    content=mem.get("content"),
                                    type=mem.get("type", "fact"),
                                    importance=mem.get("importance", 5),
                                )
                                if not mem_content:  # 空内容或与现有记忆重复
                                    continue
                                added_texts.append(mem_content)
                                ai_utils.log(
                                    f"新记忆已添加: {mem_content}", "INFO", show=False)
                                _brain.stage("✓", "LEARN",
                                             f"新记忆：{_short(mem_content, 80)}")
                            if added_texts:
                                # 新记忆并入对话 system prompt，本轮即生效
                                chat_sys_prompt = ai_utils.chat_sys_prompt + \
                                    f"\n\n{manager.get_memory_prompt()}" + \
                                    (f"\n\n{inner_block}" if inner_block else "")
                                if chat_messages and \
                                        chat_messages[0].get("role") == "system":
                                    chat_messages[0] = {
                                        "role": "system",
                                        "content": chat_sys_prompt,
                                    }

                            # 自我反思：以第一人称回想这一轮——情绪/关系增量、
                            # 行为准则沉淀、解答心里没解开的问号（inner_world.py）
                            trigger_desc = {
                                "user_message": "用户主动找你说话",
                                "head_pat": "用户伸手摸了摸你的头",
                                "poke": "用户戳了戳你的脸",
                            }.get(trigger_kind, "你主动找老师说话（或到点的计划）")
                            async with _brain.thinking("REFLECT 自我反思"):
                                refl = await asyncio.to_thread(
                                    world.reflect_round, trigger_desc,
                                    this_round_user_msg or reason,
                                    reply_text, added_texts)
                            if refl.get("what"):
                                _brain.stage("✓", "REFLECT",
                                             _short(refl["what"], 80))
                            if refl.get("policy"):
                                _brain.stage("✓", "REFLECT",
                                             f"准则：{_short(refl['policy'], 80)}")
                            for r in refl.get("resolved", []):
                                _brain.stage("✓", "CURIOSITY",
                                             f"解开了：{_short(r['question'], 60)}")

                    # 第二遍：按顺序执行行为（说话/排计划/切动作）
                    for task in control_reply_json:
                        if not isinstance(task, dict):
                            continue
                        action = task.get("action")
                        if action == "chat":
                            last_activity_time = now_time
                            reply_text = task.get("reply_text", "")
                            if not reply_text:
                                continue
                            _brain.stage("→", "ACTION",
                                         f"speak（{len(reply_text)} 字）")
                            await _speak_text(reply_text)
                            chat_executed = True
                        elif action == "schedule":
                            time_str = task.get("time")
                            content = task.get("content")
                            if time_str and content:
                                parse_time = ai_utils.parse_time(
                                    int(now_time), str(time_str))
                                schedule.append(
                                    {"time": parse_time, "content": content})
                                _brain.stage("→", "ACTION",
                                             f"schedule {time_str} · {content}")
                                ai_utils.log(
                                    f"成功添加计划: {time_str} - {content}",
                                    "EVENT", show=False)
                        elif action == "motion":
                            prompt = task.get("prompt")
                            if prompt and not _npz_playing:
                                last_activity_time = now_time
                                _brain.stage("→", "ACTION",
                                             f"motion {_short(prompt, 60)}")
                                await ardy_motion.set_prompt(str(prompt))
                        elif action == "expression":
                            name = str(task.get("name", ""))
                            if await apply_expression(name, task.get("value", 1.0)):
                                last_activity_time = now_time
                                _brain.stage(
                                    "→", "ACTION", f"expression {name}")
                        elif action == "eyesight":
                            mode = str(task.get("mode", ""))
                            if await set_eyesight(mode):
                                last_activity_time = now_time
                                _brain.stage("→", "ACTION", f"eyesight {mode}")
                else:
                    _brain.stage("✗", "DECISION",
                                 f"{control_reply} 无法解析成行为 JSON")
            else:
                _brain.stage("✗", "CONTROL", "无有效回复（工具迭代耗尽？）")

            # 好奇提问收尾：大脑真的开口问了才落成"已问"，按兵不动则恢复 open
            if pending_ask is not None:
                if chat_executed:
                    world.curiosity.confirm_asked()
                    ai_utils.log(f"好奇提问已发出: {pending_ask['question']}",
                                 "EVENT", show=False)
                else:
                    world.curiosity.cancel_pending()

            await asyncio.to_thread(
                ai_utils.save_context, control_messages, "control_context")
            await asyncio.to_thread(ai_utils.save_context, chat_messages, "chat_context")
            await asyncio.to_thread(world.save)
            _brain.set_mood(world.console_note())

            consecutive_failures = 0

        except Exception:
            consecutive_failures += 1
            backoff = min(base_sleep * consecutive_failures, 60)
            _brain.stage("✗", "ERROR",
                         f"本轮异常（连续失败 {consecutive_failures} 次），退避 {backoff}s")
            ai_utils.log(
                f"本轮执行异常 (连续失败 {consecutive_failures} 次, "
                f"将退避 {backoff}s 后继续)\n{traceback.format_exc()}", "ERROR")
            async with _brain.thinking("退避等待"):
                await asyncio.sleep(backoff)
            continue

        # ---- 休眠：轮询触发事件，凑齐去抖窗口才打断 ----
        # 最后一次触发（用户开口/成句/摸头/戳一戳）后安静 quiet_sec 秒且语音
        # 管线空闲（话没说完/转写没出文本就继续等），AI 才开始处理；期间任何
        # 新触发都会刷新窗口。每 0.2s 轮询一次，空闲计时到点同样要避开说话间隙。
        # 时长受内心世界调制：倦怠睡更久，孤独/好奇时更想找老师（sleep_factor）。
        sleep_secs = base_sleep + (no_respond_loops // 4) * 5
        sleep_secs *= world.sleep_factor()
        sleep_secs = min(sleep_secs, SLEEP_TIME_MAX)
        sleep_started = time.monotonic()
        deadline = sleep_started + sleep_secs
        while True:
            elapsed = min(time.monotonic() - sleep_started, sleep_secs)
            if events.speech_busy():
                detail = "语音管线处理中"
            elif pending_user_msg is not None:
                detail = "用户消息 · 等去抖"
            elif pending_head_pat:
                detail = "摸头 · 等去抖"
            elif pending_poke:
                detail = "戳一戳 · 等去抖"
            else:
                detail = "waiting"
            _brain.status(
                "💤", f"SLEEP {elapsed:.0f}s / {sleep_secs:.0f}s · {detail}")
            # 到期计划无条件打断（AI 自己排的提醒不被去抖拖住）
            now_time = time.time()
            for task in schedule:
                if now_time >= task["time"]:
                    schedule_run = task
                    break
            if schedule_run is not None:
                break
            # 收事件（已有 pending 不覆盖，多出的留在队列里给后续轮次）
            if pending_user_msg is None:
                got_msg = events.pop_user_message()
                if got_msg is not None:
                    pending_user_msg = got_msg
            if events.pop_head_pat():
                pending_head_pat = True
            if events.pop_poke():
                pending_poke = True
            have_trigger = (pending_user_msg is not None
                            or pending_head_pat or pending_poke)
            if not events.speech_busy():
                if have_trigger and events.quiet_for(quiet_sec):
                    break   # 有触发且已安静 quiet_sec -> 交给 AI
                if time.monotonic() >= deadline and events.quiet_for(quiet_sec):
                    break   # 空闲轮次到点（且不在话音中间/刚落音 2s 内不开口）
            await asyncio.sleep(0.2)


async def ai_brain_loop() -> None:
    """大脑循环的看门狗：崩溃后退避重启；llm.enabled=false 时待机。"""
    crash_count = 0
    while True:   # 崩溃后恢复默认脸
        try:
            if config["llm"]["enabled"]:
                await ai_brain_core()
            else:
                _brain.status("⏸", "待机  LLM 未启用（config llm.enabled=false）")
                while not config["llm"]["enabled"]:
                    await asyncio.sleep(2.0)
        except asyncio.CancelledError:
            raise
        except Exception:
            crash_count += 1
            backoff = min(5 * (2 ** min(crash_count, 5)), 60)
            header = (f"AI 决策崩溃 (第 {crash_count} 次), {backoff}s 后重启\n"
                      f"{traceback.format_exc()}")
            ai_utils.log(header, "CRITICAL")
            _brain.stage("✗", "CRASH",
                         f"大脑循环第 {crash_count} 次崩溃，{backoff}s 后重启")
            async with _brain.thinking("重启退避"):
                await asyncio.sleep(backoff)


async def ai_main() -> None:
    """AI 主循环入口（大脑决策 + 语音 + 口型 + 动作编排）。"""
    global _motion_task, _npz_connect_task
    # ardy_motion.start()   # 转发给 ardy_api_server.py（独立进程）；Godot 接入 /control 后自动推帧
    if config["ardy"].get("motion_choreography", True):
        _motion_task = asyncio.get_running_loop().create_task(_motion_choreography())
    if GODOT_CONNECT_NPZ:
        _npz_connect_task = asyncio.get_running_loop().create_task(
            _play_npz_on_godot_connect())
    await ai_brain_loop()
