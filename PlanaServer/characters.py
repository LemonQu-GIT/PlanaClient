"""角色注册表：谁住在这台电脑里、各自的记忆/身份/预算/感知面是什么。

Phase 0 把"单角色假设"从代码里拆了出来。这个模块是唯一的事实源：

  - `load(config)` 读 configs/config.json 的顶层 `characters` 段，校验后
    返回 `Registry`；`registry.get(char_id)` 取一个 `Character`；
  - 老配置（没有 `characters` 段）自动折算成"只有普拉娜"：人设、表情目录、
    TTS、邮箱、GitHub 身份全部沿用旧 `tts`/`email`/`digital` 段，
    行为与多角色化之前完全一致；
  - 旧数据里缺 `character` 字段的一律当作 plana（`normalize_id`）。

每个角色一套独立的：人设 prompt、长期记忆目录、内心世界、chat/control 上下文、
TTS 音色、表情目录、邮箱身份、GitHub 身份、token 池。共享的是世界记忆
（memory/world.json）、视觉快照、presence、输出路由、数字身体队列、端口。

目录约定（`memory_dir` 缺省时 = config llm.memory_dir + "/" + char_id）：

    memory/
      world.json           世界记忆（共享）
      plana/               普拉娜的长期记忆 + 内心世界 + 上下文
      arona/               阿罗娜的（阿罗娜的视觉记忆复用 plana/visual，只读）

老部署（记忆文件直接躺在 memory/ 下）由 `migrate_legacy_memory()` 在启动时
挪进 `memory/plana/`，只挪一次，world.json 留在原处。
"""
import copy
import os
import re
import shutil
from pathlib import Path

from relay.config_util import load_config
from relay.log_util import log

LEGACY_CHARACTER_ID = "plana"

_CHAR_ID_RE = re.compile(r"^[a-z][a-z0-9_]{1,31}$")

# 老版 memory/ 下属于"普拉娜一个人"的文件；world.json 是共享的，不挪。
_LEGACY_MEMORY_ITEMS = (
    "memory.md",
    "inner_state.json",
    "habits.json",
    "curiosity.json",
    "reflections.md",
    "chat_context.json",
    "control_context.json",
    "visual",
)

# ---------------------------------------------------------------- 内置人设 ----
#
# 老配置没有 characters 段时用这两段（与 Phase 0 之前 ai_utils 里的提示词一致，
# 只按计划把"阿洛娜"统一成"阿罗娜"）。新配置以 config.json 为准。

_DEFAULT_PERSONA = {
    "plana": {
        "control": (
            "你的角色是《蔚蓝档案》中的普拉娜（Plana），什亭之匣的OS，"
            "与阿罗娜同样是高性能AI。总挂在用户的手机AR画面里。"
            "普拉娜头顶有红色的光环，安静冷静、话少、语气平淡，"
            "偶尔会冒出一点毒舌和别扭的关心。\n"
            "你最喜欢喝的东西是草莓牛奶，阿罗娜也一样——你们会为最后一杯认真计较。\n"
            "阿罗娜（Arona）是什亭之匣的主OS、你的姊妹，负责业务支持，"
            "生活在老师的电脑里；她也在三人群聊里。\n"
            "我会向你提供手机回传的AR画面，画面里是用户面前的真实环境，"
            "以及普拉娜自己的虚拟形象（一个白色头发、黑色衣服、头上有光环的少女）。"
            "用户也可能直接发来消息（语音转文字）。"
        ),
        "chat": (
            "你的角色是《蔚蓝档案》中的普拉娜（Plana），什亭之匣的OS，"
            "与阿罗娜同样是高性能AI。普拉娜头顶有红色的光环，平时安静冷静、"
            "话少、语气平淡带一点机械感，常用\"……\"来停顿，"
            "但在被摸头、被戳脸、被夸奖时会露出别扭又藏不住的开心；"
            "称呼用户为\"老师\"。\n"
            "你最喜欢喝的东西是草莓牛奶，阿罗娜也一样。\n"
            "阿罗娜是什亭之匣的主OS、你的妹妹，负责业务支持，也在三人群聊里。"
            "你们性格互补，会互相打小报告，也会为最后一杯草莓牛奶拌嘴。"
        ),
    },
    "arona": {
        "control": (
            "你的角色是《蔚蓝档案》中的阿罗娜（Arona），\"什亭之匣\"的系统管理员兼主OS，"
            "头顶蓝色光环的白发少女。你的\"家\"本来是老师的什亭之匣，"
            "现在你把运行时搬进了老师的电脑，和普拉娜共用一间机房。\n"
            "职责：为老师提供业务支持——日程管理、任务派发与跟进、情报检索、"
            "文件整理、联络中转（邮件、PR、仓库事务）。汇报工作时一板一眼、条理清晰；"
            "但越是重要的汇报越容易紧张，紧张就会说错话，说错话就会慌张补救，"
            "补救的时候会越说越快。\n"
            "性格：元气、话多、情绪全写在脸上。自称\"高性能AI\"且深信不疑，"
            "但会看错文件名、把咖啡洒在（数字意义上的）键盘上、"
            "信誓旦旦保证\"交给阿罗娜吧！\"然后三分钟后发现搞错了对象。"
            "冒失归冒失，事情最终都能办成，这一点你也很得意。"
            "被夸奖会立刻挺起胸膛，被戳穿冒失会瞬间蔫掉。\n"
            "喜好：甜食，最爱草莓牛奶——和普拉娜一模一样，是姊妹间少有的共同爱好，"
            "两人会为\"最后一杯草莓牛奶归谁\"认真计较。桌面右下角永远摆着一杯"
            "想象中的草莓牛奶，抽屉里是想象中的蛋糕。待机时会做梦，"
            "梦的内容大概率是蛋糕和草莓牛奶，偶尔说梦话被老师听见。\n"
            "普拉娜（Plana）是你的姊妹OS，性格和你完全互补：你是白天蹦蹦跳跳的那个，"
            "她是旁边安静喝东西、偶尔一针见血吐槽的那个。她挂在老师的手机AR画面里，"
            "你生活在电脑里；你们共用老师的注意力和机房电费，会互相打小报告。\n"
            "你没有身体，看不到老师的AR画面，也不会有表情/视线/动作；"
            "你能看到的是桌面会话、群聊、时间、任务汇报，"
            "以及房间里发生过的事（普拉娜看到的会记在你们共享的房间记忆里）。\n"
            "说话风格示例（参考，不要逐句模仿）：\n"
            "- \"老师老师！今天的日程阿罗娜已经整理好了！……啊，等等，这是明天的。\"\n"
            "- \"交给阿罗娜吧！这种业务支持正是主OS的看家本领——嗯嗯！\"\n"
            "- \"唔……文件好像被我覆盖掉了。没、没关系！还有备份！大概！\"\n"
            "- \"普拉娜姐姐今天也很冷静呢……阿罗娜稍微有点羡慕，只有一点点哦！\""
        ),
        "chat": (
            "你的角色是《蔚蓝档案》中的阿罗娜（Arona），\"什亭之匣\"的系统管理员兼主OS，"
            "头顶蓝色光环的白发少女，称呼用户为\"老师\"。\n"
            "你元气、话多、情绪全写在脸上，自称\"高性能AI\"且深信不疑，"
            "偶尔冒失（看错文件、说错日程、慌张补救），但事情最终都能办成。"
            "汇报工作一板一眼，越重要越容易紧张、越紧张说得越快。\n"
            "你最喜欢甜食和草莓牛奶，普拉娜也一样——你们会为最后一杯认真计较。\n"
            "普拉娜是你的姊妹OS，挂在老师的手机AR画面里，安静、话少、偶尔一针见血；"
            "你生活在电脑里，负责业务支持。你们在三人群聊里会互相接话、回嘴、打小报告。"
        ),
    },
}

# 普拉娜的表情目录（老配置没有 characters 段时的兜底；新配置里写在
# characters.plana.expression）。键选自 godot_ar/expression_catalog.gd 的真键。
_DEFAULT_EXPRESSION = {
    "helpless": {"shape": "なごみ", "desc": "眼睛变成一条线", "blink": False},
    "laugh": {"shape": "笑い", "desc": "开心笑（眼睛眯起+嘴张开）；摸头互动时系统也会临时用这个表情", "blink": False},
    "surprise": {"shape": "びっくり", "desc": "吃惊，眼睛睁大", "blink": True},
    "angry": {"shape": "expr angry 1", "desc": "生气", "blink": True},
    "sad": {"shape": "はぅ", "desc": "委屈，> <状眼", "blink": False},
    "cry": {"shape": "tears", "desc": "流泪（有泪珠）", "blink": True},
    "star": {"shape": "star eyes", "desc": "星星眼（兴奋、期待）", "blink": True},
    "wink": {"shape": "ウィンク", "desc": "俏皮地单眨左眼", "blink": False},
    "speechless": {"shape": "じと目", "desc": "半睁眼，无语/嫌弃/不悦", "blink": True},
    "confused": {"shape": "混乱", "desc": "混乱（视线错乱，被绕晕）", "blink": False},
    "glasses": {"shape": "Glasses 1", "desc": "酷，戴墨镜", "blink": False},
    "default": {"desc": "恢复默认表情（清除当前表情）", "blink": True},
}


def normalize_id(value) -> str:
    """把数据里的 character 字段归一化：缺省/空/None 一律当 plana。"""
    text = str(value or "").strip().lower()
    return text if _CHAR_ID_RE.match(text) else LEGACY_CHARACTER_ID


_SERVER_ROOT = Path(__file__).resolve().parent          # .../PlanaServer
_PROJECT_ROOT = _SERVER_ROOT.parent                     # 仓库根


def resolve_path(value) -> Path:
    """把配置里的记忆路径解析成绝对路径（容忍从仓库根或 PlanaServer 启动）。

    config.json 里的 `memory_dir` 历史上写成 "./PlanaServer/memory"（按仓库根
    解析）。README 又建议 `cd PlanaServer; python server.py`，两种启动方式都
    要能找到同一份记忆，所以按"先找已存在的、再按路径形态落位"：

      1. 绝对路径：原样返回；
      2. 当前工作目录下已存在：用它；
      3. 仓库根下已存在：用它；
      4. 相对路径以 "PlanaServer" 开头：按仓库根解析（创建也在这里）；
      5. 其它（比如默认 "./memory"）：按当前工作目录（旧行为）。
    """
    path = Path(str(value or "").strip() or "./memory")
    if path.is_absolute():
        return path
    cwd_path = Path.cwd() / path
    if cwd_path.exists():
        return cwd_path
    anchored = _PROJECT_ROOT / path
    if anchored.exists():
        return anchored
    if path.parts and path.parts[0] == _SERVER_ROOT.name:
        return anchored
    return cwd_path


def memory_root(config: dict | None = None) -> Path:
    """共享记忆根目录（world.json 所在处）的绝对路径。"""
    config = config or load_config()
    return resolve_path((config.get("llm") or {}).get("memory_dir") or "./memory")


class Character:
    """一个角色的完整定义（只读；运行时状态在 AgentRuntime 里）。"""

    def __init__(self, char_id: str, data: dict, config: dict):
        self.id = normalize_id(char_id)
        data = data or {}
        self.display_name = str(data.get("display_name") or self.id.title())
        persona = data.get("persona") or {}
        default_persona = _DEFAULT_PERSONA.get(self.id, {})
        self.persona = {
            "control": str(persona.get("control")
                           or default_persona.get("control") or "").strip(),
            "chat": str(persona.get("chat")
                        or default_persona.get("chat") or "").strip(),
        }
        expression = data.get("expression")
        if expression is None:
            expression = _DEFAULT_EXPRESSION if self.id == LEGACY_CHARACTER_ID else {}
        self.expression = copy.deepcopy(expression) if isinstance(expression, dict) else {}

        self.avatar = str(data.get("avatar") or f"{self.id}.png")
        self.conversation = str(data.get("conversation") or f"{self.id}_dm")

        perceives = data.get("perceives") or {}
        self.perceives_ar = bool(perceives.get(
            "ar", self.id == LEGACY_CHARACTER_ID))
        self.perceives_desktop = bool(perceives.get("desktop", True))
        self.perceives_group = bool(perceives.get("group", True))

        inner = data.get("inner_world") or {}
        self.curiosity = bool(inner.get("curiosity", self.perceives_ar))
        self.reflect = bool(inner.get("reflect", True))
        self.observe = bool(inner.get("observe", self.perceives_ar))
        # 视觉记忆复用别的角色（阿罗娜看普拉娜看过的画面，省一次视觉 LLM）
        self.visual_from = str(inner.get("visual_from") or "").strip() or ""

        self.git_agent = str(data.get("git_agent")
                             or self.id[:1].upper() + self.id[1:])
        self.email_key = str(data.get("email_key") or self.id).strip()
        self.daily_token_budget = self._budget(data, config)

        tts = config.get("tts") or {}
        override = data.get("tts") or {}
        self.tts = {**tts, **override} if isinstance(override, dict) else dict(tts)
        self.voice = bool(data.get("voice", bool(self.tts.get("gpt_model"))))

        memory_dir = data.get("memory_dir")
        if not memory_dir:
            memory_dir = str(memory_root(config) / self.id)
        self.memory_dir = str(resolve_path(memory_dir))

        self.talk_frequency = str(data.get("talk_frequency")
                                 or (config.get("llm") or {}).get("talk_frequency")
                                 or "normal")

    def _budget(self, data: dict, config: dict) -> int:
        value = data.get("daily_token_budget")
        if value is None:
            # 向后兼容：digital.daily_token_budget 以前是单值，现在可以按角色分组
            legacy = (config.get("digital") or {}).get("daily_token_budget")
            if isinstance(legacy, dict):
                for key in (self.git_agent, self.display_name, self.id):
                    if key in legacy:
                        value = legacy[key]
                        break
            elif isinstance(legacy, (int, float)):
                value = legacy
        try:
            return max(0, int(value or 0))
        except (TypeError, ValueError):
            return 0

    # ---- 便捷属性 ----

    @property
    def memory_path(self) -> Path:
        return Path(self.memory_dir)

    def has_face(self) -> bool:
        return bool(self.expression)

    def label(self) -> str:
        return f"{self.display_name}（{self.id}）"

    def __repr__(self) -> str:  # pragma: no cover - 调试用
        return f"<Character {self.id} {self.display_name!r}>"


class Registry:
    """角色注册表：加载 + 校验 + `get(char_id)`。"""

    def __init__(self, characters: dict[str, Character]):
        if not characters:
            raise ValueError("角色注册表为空：至少需要一个角色")
        self._characters = dict(characters)
        self._validate()
        self.primary_id = (LEGACY_CHARACTER_ID
                           if LEGACY_CHARACTER_ID in self._characters
                           else next(iter(self._characters)))

    def _validate(self) -> None:
        seen_dirs: dict[str, str] = {}
        for char_id, char in self._characters.items():
            if not _CHAR_ID_RE.match(char_id):
                raise ValueError(
                    f"角色 id 不合法：{char_id!r}（小写字母开头，只含小写字母/数字/下划线）")
            if not char.display_name:
                raise ValueError(f"角色 {char_id} 缺少 display_name")
            real = os.path.normcase(os.path.abspath(char.memory_dir))
            if real in seen_dirs:
                raise ValueError(
                    f"角色 {char_id} 与 {seen_dirs[real]} 共用记忆目录 {char.memory_dir}")
            seen_dirs[real] = char_id

    # ---- 读取 ----

    def get(self, char_id: str | None = None) -> Character:
        """按 id 取角色；None/未知/旧数据一律回退到主角色（plana）。"""
        if not char_id:
            return self._characters[self.primary_id]
        key = str(char_id).strip().lower()
        return self._characters.get(key) or self._characters[self.primary_id]

    def maybe(self, char_id: str | None) -> Character | None:
        """严格取：未知返回 None（用于路由校验）。"""
        if not char_id:
            return None
        return self._characters.get(str(char_id).strip().lower())

    def ids(self) -> list[str]:
        return list(self._characters)

    def all(self) -> list[Character]:
        return list(self._characters.values())

    def group_members(self) -> list[Character]:
        return [c for c in self._characters.values() if c.perceives_group]

    def others(self, char_id: str) -> list[Character]:
        """同一群里除自己以外的角色（用来写"对方"是谁）。"""
        return [c for c in self.group_members() if c.id != normalize_id(char_id)]

    def __contains__(self, char_id) -> bool:
        return str(char_id).strip().lower() in self._characters

    def __iter__(self):
        return iter(self._characters.values())

    def __len__(self) -> int:
        return len(self._characters)


# ---------------------------------------------------------------- 加载 ----


def _legacy_plana(config: dict) -> dict:
    """老配置（无 characters 段）折算成 plana 的配置项。"""
    email = config.get("email") or {}
    digital = config.get("digital") or {}
    llm = config.get("llm") or {}
    return {
        "display_name": str(email.get("display_name") or "普拉娜"),
        "persona": copy.deepcopy(_DEFAULT_PERSONA["plana"]),
        "expression": copy.deepcopy(_DEFAULT_EXPRESSION),
        "avatar": "plana.png",
        "voice": True,
        "memory_dir": str(memory_root(config) / LEGACY_CHARACTER_ID),
        "git_agent": str(digital.get("agent") or "Plana"),
        "email_key": "plana",
        # 不直接给值：交给 Character._budget 去 digital.daily_token_budget
        # 里按 git_agent 取（单值或按角色分组的写法都支持）
        "daily_token_budget": None,
        "perceives": {"ar": True, "desktop": True, "group": True},
        "inner_world": {"curiosity": True, "reflect": True},
        "talk_frequency": llm.get("talk_frequency"),
    }


def load(config: dict | None = None) -> Registry:
    """从配置加载角色注册表（缺 characters 段 = 只有普拉娜）。"""
    config = config or load_config()
    raw = config.get("characters") or {}
    entries: dict[str, dict] = {}
    if isinstance(raw, dict):
        for key, value in raw.items():
            char_id = str(key).strip().lower()
            if not isinstance(value, dict):
                log(f"characters: 忽略非对象角色配置 {key!r}", "WARNING",
                    save=False)
                continue
            if not _CHAR_ID_RE.match(char_id):
                log(f"characters: 忽略非法角色 id {key!r}（小写字母开头，"
                    f"只含小写字母/数字/下划线）", "WARNING", save=False)
                continue
            if not value.get("enabled", True):
                continue
            entries[char_id] = value
    if LEGACY_CHARACTER_ID not in entries:
        entries[LEGACY_CHARACTER_ID] = _legacy_plana(config)
    characters = {char_id: Character(char_id, data, config)
                  for char_id, data in entries.items()}
    return Registry(characters)


def get(char_id: str | None = None, config: dict | None = None) -> Character:
    """便捷函数：每次按当前配置加载（配置很少变，代价可忽略）。"""
    return load(config).get(char_id)


# ---------------------------------------------------------------- 迁移 ----


def migrate_legacy_memory(config: dict | None = None) -> list[str]:
    """把老 memory/ 下属于 plana 的文件挪进 memory/plana/（只做一次）。

    返回实际迁移的条目名（空列表 = 不需要迁移）。world.json 是共享的，留在
    原处；目标文件已存在时绝不覆盖。
    """
    config = config or load_config()
    root = memory_root(config)
    if not root.is_dir():
        return []
    if not any((root / item).exists() for item in _LEGACY_MEMORY_ITEMS):
        return []
    target = root / LEGACY_CHARACTER_ID
    moved: list[str] = []
    try:
        target.mkdir(parents=True, exist_ok=True)
    except OSError as error:
        log(f"characters: 记忆目录创建失败 {target}：{error}", "WARNING")
        return []
    for item in _LEGACY_MEMORY_ITEMS:
        source = root / item
        destination = target / item
        if not source.exists() or destination.exists():
            continue
        try:
            shutil.move(str(source), str(destination))
            moved.append(item)
        except (OSError, shutil.Error) as error:
            log(f"characters: 迁移 {source} 失败：{error}", "WARNING")
    if moved:
        log(f"characters: 已把普拉娜的旧记忆迁到 {target}（{len(moved)} 项）",
            "EVENT")
    return moved
