"""统一配置加载：configs/config.json。

原先散落在各模块的 os.environ 配置项（PLANA_*）全部收编到 config.json；
本模块负责加载并做缺省值兜底（DEFAULTS 深合并：config.json 缺哪个键，
就用这里的默认值），改配置只需要改 configs/config.json 一个文件。

首次运行会自动按 DEFAULTS 生成一份 config.json，之后以文件内容为准。
"""
import copy
import json
import os
from pathlib import Path

from relay.log_util import log

SERVER_DIR = Path(__file__).resolve().parent.parent      # .../PlanaServer
CONFIG_PATH = SERVER_DIR / "configs" / "config.json"


def resolve_config_path(value, default: str = "") -> Path | None:
    """配置里的路径 -> 绝对路径。

    相对路径一律按 PlanaServer 目录解析（与启动时的工作目录无关），"~/" 展开
    到用户目录，绝对路径原样返回；值与默认值都为空时返回 None。config.json
    里的路径类键（ardy.home / tts.* / digital.workspace_root ...）都走这里，
    默认值因此可以写成仓库相对路径，换机器不用改。
    """
    text = str(value or "").strip() or str(default or "").strip()
    if not text:
        return None
    path = Path(text).expanduser()
    path = path if path.is_absolute() else SERVER_DIR / path
    return Path(os.path.normpath(str(path)))   # 吃掉 ".." 等中段，输出干净绝对路径


DEFAULTS = {

    # 统一中继服务器（server.py 监听地址）
    "relay": {
        "host": "0.0.0.0",
        "port": 8765,
    },
    # 传感器总线地址（hand_tracker.py 等订阅相机帧用）
    "sensor": {
        "url": "ws://127.0.0.1:8765/sensor",
    },
    # 手部关键点推送服务（hand_tracker.py）
    "hand_tracker": {
        "host": "127.0.0.1",
        "port": 8767,
        "model": "hand_landmarker.task"
    },
    # 音频链路：手机麦克风上行（Qwen3-ASR 转写，独立进程 asr_api.py）与下行播放采样率
    "audio": {
        "sample_rate": 16000,
        # ASR 走 HTTP：PlanaServer/asr_api.py 单独加载 Qwen3-ASR（不在 server 进程内）
        "asr_api_url": "http://127.0.0.1:8768",
        "asr_api_host": "127.0.0.1",
        "asr_api_port": 8768,
        # ModelScope 模型 id 或本地权重目录；缺失时 asr_api.py 自动下载到 models/
        "asr_model": "Qwen/Qwen3-ASR-0.6B",
        # zh/en/ja/auto（asr_api 内归一化为 Qwen3-ASR 规范语言名）
        "asr_language": "zh",
        # 热词/语境偏置（Qwen3-ASR context 参数）：专有名词多时可填，如"普拉娜"
        "asr_context": "",
        # 转写前谱减法降噪（noisereduce，在 asr_api.py 内执行）；strength 0~1
        "asr_denoise": True,
        "asr_denoise_strength": 0.8,
        "bgm_sample_rate": 48000,
        # 下行测试音频（/audio 的 bgm 测试链路）；空 = 不配置
        "bgm_path": "",
    },
    # GPT-SoVITS api_v2（服务器由用户自行启动，启动命令见仓库根 README.md；
    # 一键启动器按 home 找到它的 runtime/python.exe）
    "tts": {
        "api": "http://127.0.0.1:9880",
        # GPT-SoVITS 仓库目录（相对 PlanaServer）
        "home": "third_party/GPT-SoVITS",
        # 参考音频（决定音色）：自己准备一段几秒的干声；绝对路径，或相对
        # GPT-SoVITS api_v2 工作目录的路径。空 = 未配置，合成会失败并提示
        "ref_audio": "",
        "ref_text": "理解しました。 先生は今、 特にやるべきことがないのですね。 暇なのですね。",
        # text_lang：合成语言，同时决定对话模型的回复语言（日语参考音频能跨语言
        # 合成中文，不需要翻译步骤）
        "text_lang": "zh",
        # ref_lang：参考音频/参考文本的语言（发给 api_v2 时参数名叫 prompt_lang）
        "ref_lang": "ja",
        "gpt_model": "GPT_weights_v2/Plana-e15.ckpt",
        "sovits_model": "SoVITS_weights_v2/Plana_e16_s208.pth",
        "timeout": 120,
    },
    # ARDY 实时动作服务（ardy_api_server.py 独立进程）
    "ardy": {
        # ARDY 仓库目录（相对 PlanaServer；装在别处就填绝对路径）
        "home": "third_party/ardy",
        # 模型昵称（registry）：soma = ARDY-SOMA-RP-30FPS-Horizon60（SOMA 直发）
        "model": "soma",
        "api_host": "127.0.0.1",
        "api_port": 8766,
        "api_url": "http://127.0.0.1:8766",
        "idle_prompt": ("standing idle, relaxed and cute, subtle weight shifts, "
                        "breathing softly, occasionally tilts head and sways gently"),
        "talk_prompt": ("talking cheerfully with lively hand gestures, "
                        "friendly and expressive body language"),
        # AI 主循环是否启动随机动作编排（空闲时随机跳跃/走动/跳舞/待机）
        "motion_choreography": True,
    },
    # MotionBricks 实时动作服务（motionbrick_api_server.py 独立进程，计划见
    # motionbrick_plan.md；姿势驱动 inbetweening，idle/jog 行为映射到目标姿势）
    "motionbrick": {
        "home": "third_party/motionbricks",
        "api_host": "127.0.0.1",
        # 8766=ardy、8767=hand_tracker、8768=asr、8769=yolo，本服务用 8770
        "api_port": 8770,
        "send_fps": 30.0,
        "jog_speed": 1.9,
        # walk 行为的步速（m/s）；位移目标由 /behavior 的 delta 给出（米）
        "walk_speed": 1.4,
        # jog 走法：circle = 绕圈跑（默认，桌宠不会跑出画面）；straight = 一路向前
        "jog_path": "circle",
        "circle_radius": 1.5,
        "circle_speed": 1.3,
        # idle 姿势/动画：一段 SOMA delta npz（rot_deltas/root/feet，循环回放全部
        # 帧，fps 取文件内字段）。默认 = 引擎自带 idle BVH 素材的 retarget 循环
        # （_mb_dump_idle_clip.py 产出；生成器 idle 实测含胸/低头/朝向漂移——
        # inbetweening 不保持静态 target，idle 循环素材才是正解）。
        # 空 = 用 SOMA idle 片段生成。
        "idle_pose_npz": "state/mb_idle_clip.npz",
    },
    # YOLO 检测服务（yolo_api.py 独立进程；server.py 进程不 import ultralytics）
    "yolo": {
        "enabled": True,
        "api_url": "http://127.0.0.1:8769",
        "api_host": "127.0.0.1",
        "api_port": 8769,
        # 模型名或本地路径；优先 models/yolo/<name>，缺失时 ultralytics 自动下载
        "model": "yolo26l.pt",
        # "" = 自动（有 CUDA 用 cuda:0，否则 cpu）
        "device": "",
        "conf": 0.35,
        "imgsz": 960,
        "max_det": 30,
        # 3D 采样点：center = 框中心（物体可见表面，默认）；
        # bottom_center = 框底边中心（与桌面/地面的接触点，更适合判断放在哪）
        "point_mode": "center",
        # 送 GPU 的最高帧率；传感器 30fps，检测 2fps 足够
        "max_fps": 2.0,
        "classes": [],
        # 标记超过这么久没被真正跟踪到就不再用于房间坐标（秒）。
        # 本会话内 transform 仍然有效；0 = 不限制，默认给一整天。
        "marker_max_age": 86400,
        "jpeg_quality": 85,
    },
    # 世界记忆（房间实体 + 空间坐标 + 移动/变化）
    "world": {
        "enabled": True,
        # 空闲轮最多多久更新一次房间（秒）；YOLO 不在线时自动跳过
        "scan_sec": 120,
        # 是否让 Gemma 对编号框写语义（颜色/材质/放在哪）；关闭则只有类别+坐标
        "semantic_scan": True,
        "match_radius": 0.55,
        "move_threshold": 0.30,
        "min_confidence": 0.35,
        "max_entities": 80,
        "max_changes": 80,
        "entity_retention_days": 60,
        # 人不算房间物品（在场/离开由 AI 的画面判断，不进世界实体表）
        "ignore_classes": ["person"],
    },
    # AI 大脑（对话/记忆）与视觉
    "llm": {
        "enabled": True,
        # OpenAI 兼容端点；模型需要支持图像输入（看 Godot 回传画面）
        "endpoint": "http://localhost:11434/v1",
        "api_key": "ollama",
        "model": "gemma4:31b-cloud",
        # "none"/"minimal"/"low"/"medium"/"high"；留空则不传该参数
        "reasoning_effort": "none",
        # 主动说话频率：low=20s normal=10s high=5s（空闲时间会自动拉长）
        "talk_frequency": "normal",
        # 主动说话共享冷却（秒）：任一人主动开口会重置两人的计时（§3.3）
        "proactive_cooldown_sec": 45,
        # 触发去抖：最后一次触发（用户开口/成句/摸头）后安静多少秒才交给 AI
        "trigger_quiet_sec": 2.0,
        # 长期记忆（memory.md）与对话上下文的存放目录
        "memory_dir": "./memory",
        # 控制大脑/对话模型保留的最近消息条数
        "max_recent": 15,
        # 工具开关（与 configs/tools.json 里的工具名对应）
        "tools": {
            "get_current_time": True,
            "run_command": False,
        },
    },
    # 数字世界身体（digital/）：任务队列 + dsh 子进程 + 独立工作区
    # 说明见 PlanaServer/DIGITAL_AGENT_DESIGN.md；P0 验证用 digital/run_task.py
    "digital": {
        "enabled": True,
        # dsh CLI：优先用 exe + cli.js 直调（无控制台窗口）；留空则自动探测
        # （PATH 里的 dsh，或 DeepSeek Harness 的默认安装位置）
        "dsh_exe": "",
        "dsh_cli_js": "",
        "profile": "headless",
        "patch": "digital/dsh_profile.yml",
        # 主仓库与独立工作区（她改代码只在 worktree 里，主仓库不受影响）；
        # 相对路径按 PlanaServer 解析，".." = 本仓库根目录
        "repo": "..",
        "base_branch": "main",
        "workspace_root": "~/PlanaWork",
        "max_concurrent": 1,
        "task_timeout_sec": 900,
        "idle_timeout_sec": 180,
        # 今日 harness token 超预算后只接受 observe 任务（0 = 不限制）。
        # 多角色按角色分池；角色自己的 characters.<id>.daily_token_budget 优先。
        "daily_token_budget": {"Plana": 400000, "Arona": 400000},
        # 自发任务（用户已同意允许 observe/code）：每天最多几个
        "self_initiated": {"enabled": True, "daily_tasks": 2,
                           "quiet_hours": [1, 7]},
        "guard": {"max_outbound_per_hour": 6},
    },
    # PlanaDesktop 桥（状态快照/命令箱，见 runtime/state.py）
    "desktop": {"enabled": True, "heartbeat_sec": 30},
    # 剧情模式（server.py --story / PLANA_STORY；story_player.py）：
    # 按剧情文件的时间轴驱动 Godot + 手机语音，不需要 LLM / TTS / ardy API 进程
    "story": {
        # Godot /control 与手机 /audio 都就绪后延迟多久开始（等场景稳定）
        "start_delay_sec": 1.5,
        # 等手机（/audio）接入再开演；没有手机只想在 PC 验证时设 false
        "require_phone": True,
        # 没有动作/基础动作事件时兜底循环的动作（相对 PlanaServer 目录）
        "idle_npz": "motions/idle.npz",
    },
    # 邮箱通道（Plana 的独立数字身份；channels/email.py）
    "email": {
        "enabled": True,
        "plana_email": "",
        "plana_password": "",
        "imap_host": "imap.qq.com",
        "imap_port": 993,
        "smtp_host": "smtp.qq.com",
        "smtp_port": 465,
        # 收件轮询间隔（秒）；imaplib 无 IDLE，30s 对邮件对话足够
        "poll_sec": 30,
        # 只接受白名单地址发来的邮件（From 可伪造，任务类邮件还要 task_token）；
        # 为空时所有来信都被拒收，角色也无处发信
        "allowlist": [],
        # 任务类邮件口令：主题或正文出现 #plana-<task_token> 才允许创建任务
        "task_token": "",
        "display_name": "普拉娜",
        "max_body_chars": 8000,
        "max_outbound_per_hour": 6,
    },
    # 角色注册表（Phase 0 多角色化；见 PlanaServer/characters.py）。
    # 缺省为空 = 自动折算成"只有普拉娜"：人设/表情/TTS/邮箱/GitHub 身份全部
    # 沿用上面的旧段，老配置不需要改动就能跑。
    "characters": {},
    # AR 场景模型（2026-11-21 多模型，见 godot_ar/model_profiles.gd）：
    # models = 在 AR 里显示哪些模型（id 列表，对应 model_profiles.PROFILES）；
    # primary = 主模型（不带 model 字段的控制命令/拖拽/空间音频的目标）；
    # positions = 各模型默认摆放（世界 XZ + yaw；主模型可留空 = 原点）。
    "ar": {
        "models": ["plana"],
        "primary": "plana",
        "positions": {},
    },
}

_cache: dict | None = None


def _deep_merge(base: dict, override: dict) -> None:
    for key, value in override.items():
        if isinstance(value, dict) and isinstance(base.get(key), dict):
            _deep_merge(base[key], value)
        else:
            base[key] = value


def load_config(reload: bool = False) -> dict:
    """加载 config.json（进程内缓存）；文件缺失/损坏时退回内置默认值。"""
    global _cache
    if _cache is not None and not reload:
        return _cache
    merged = copy.deepcopy(DEFAULTS)
    try:
        with open(CONFIG_PATH, "r", encoding="utf-8") as f:
            file_cfg = json.load(f)
    except FileNotFoundError:
        log(f"config: {CONFIG_PATH} 不存在，按内置默认值生成", "WARNING")
        try:
            CONFIG_PATH.parent.mkdir(parents=True, exist_ok=True)
            with open(CONFIG_PATH, "w", encoding="utf-8") as f:
                json.dump(merged, f, ensure_ascii=False, indent=4)
        except OSError as error:
            log(f"config: 默认 config.json 写入失败（{error}），继续用内存默认值", "WARNING")
    except ValueError as error:
        log(f"config: {CONFIG_PATH} 解析失败（{error}），使用内置默认值", "WARNING")
    else:
        _deep_merge(merged, file_cfg)
    _cache = merged
    return _cache
