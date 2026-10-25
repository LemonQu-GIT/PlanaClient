"""普拉娜的内心世界（Inner World）：情绪 / 关系 / 时间感 / 好奇心 / 视觉记忆 / 自我反思。

复刻 ChatGPT_TODO.md 里"小型心智模型"的设想：LLM 不再每轮凭空扮演一个状态，
而是维护一套**持续存在、跨轮演化、落盘持久**的内部状态，由三类通道共同驱动：

    事件（摸头/戳一戳/说话/计划完成）──固定规则────────┐
    时间流逝（tick：情绪回归基线、孤独累积、习惯观测）──┤
    LLM 反思（每轮对话后judge情绪/关系变化、沉淀准则、
             解答好奇问题；空闲时观察画面提出好奇问题、
             给看到的场景写情景记忆）──────────────────┴→ InnerWorld
                                                        ↓
                    control/chat 两个 system prompt（内心状态块）
                    空闲触发内容（好奇提问/重逢/作息偏离备注）
                    休眠时长调制（energy 低睡更久、loneliness 高更想找老师）

六个子系统（同类之间互不依赖，由 InnerWorld 门面聚合）：
  Emotions       情绪状态机：happiness/affection/energy/curiosity/loneliness/surprise
                 六维 [0,1]，事件冲量 + 时间回归基线 + 反思增量的三通道演化
  Relationship   关系成长：trust/familiarity/affection/respect/dependence 五维
                 → 加权综合分映射到 陌生→熟悉→亲近→信赖→默契 五个阶段，阶段决定
                 提示词里的相处方式（不是"好感度+1"，是长期互动模式的沉淀）
  TimeSense      时间感：按小时累计互动直方图 + 每天首次/末次互动时间，学出
                 "老师通常几点出现、几点最活跃"，偏离时（来晚了/深夜还在线）
                 生成一次性备注供 AI 自然说出口
  CuriosityBoard 主动好奇心：空闲轮观察画面，看到不认识的东西就记下想问的问题；
                 同一问题被反复"看见"会攒确定性，攒够了在安静时主动问老师，
                 得到回答后由反思闭环写进长期记忆（[object] 条目）
  VisualMemory   视觉情景记忆：按间隔给画面写"此刻看到了什么"（+重要度），
                 重要度 ≥ 阈值的瞬间把原图存进 album/（普拉娜的相册）；
                 近两天的情景直接注入提示词，更早的靠 recall_scenes 工具检索
  Reflections    自我反思：对话攒够 reflect_every_rounds 轮才做一次，以第一
                 人称整体回想"发生了什么/学到什么/下次怎么做"，
                 准则沉淀成行为策略注入后续提示词，
                 反思原文追加到 reflections.md

持久化（全部在 memory_dir 下，与 memory.md 同级，可直接手动改）：
  inner_state.json  情绪 + 关系 + 行为准则 + 各类一次性备注的当日标记
  habits.json       时间感（小时直方图 / 每日首次末次互动）
  curiosity.json    好奇问题列表
  visual/scenes.json + visual/album/*.jpg  情景记忆与相册
  reflections.md    反思日志（追加，人类可读）

LLM 调用（generate_response，同步阻塞，ai_main 里一律 asyncio.to_thread）：
  reflect_round()  攒够 reflect_every_rounds 轮 chat 回复后调用一次：整体
                   回顾这几轮，情绪/关系增量 + 准则 + 解答好奇
  queue_round()    每轮有 chat 回复后调用：只把本轮记进缓冲，攒够了才触发
                   上面那一次反思（中间的轮次不调 LLM）
  observe()        空闲轮间隔到点且有画面时调用：情景记忆 + 好奇扫描（一次调用合并）
"""
import json
import math
import os
import statistics
import time
from datetime import datetime

import ai_utils
import characters
from world_memory import WorldMemory

config = ai_utils.config

# 持久化文件名（相对 memory_dir）
_INNER_STATE_FILE = "inner_state.json"
_HABITS_FILE = "habits.json"
_CURIOSITY_FILE = "curiosity.json"
_VISUAL_DIR = "visual"
_SCENES_FILE = os.path.join(_VISUAL_DIR, "scenes.json")
_ALBUM_DIR = os.path.join(_VISUAL_DIR, "album")
_REFLECTIONS_FILE = "reflections.md"

# inner_world 配置（configs/config.json 的 inner_world 节，缺省全兼容）
_DEFAULTS = {
    "enabled": True,
    "visual_snapshot_sec": 600,     # 情景记忆最小间隔（秒）
    "curiosity_scan_sec": 480,      # 好奇扫描最小间隔（秒）
    "album_importance": 7,          # 重要度 ≥ 此值才把原图存进相册
    "scene_retention_days": 14,     # 情景条目保留天数（低重要度的先淘汰）
    "scene_max_entries": 400,       # 情景条目总量上限
    "ask_seen_min": 2,              # 好奇问题至少被"看见"这么多次才值得问
    "ask_cooldown_sec": 1800,       # 问出一个问题后多久内不再问下一个
    "reflect_max_policies": 8,      # 行为准则最多保留条数
    "reflect_every_rounds": 10,     # 每攒够几轮对话才做一次 LLM 反思（省 token）
}

# 情绪维度（顺序即展示顺序）；基线为时间流逝的回归目标
EMOTION_KEYS = ("happiness", "affection", "energy", "curiosity",
                "loneliness", "surprise")
_EMOTION_META = {
    # key: (中文名, 基线, 回归时间常数秒, 描述分档[(阈值, 文案)])
    "happiness": ("快乐", 0.5, 6 * 3600, [
        (0.75, "心情很好，开心藏不住"),
        (0.55, "心情不错"),
        (0.35, "心情平静"),
        (0.2, "有点低落"),
        (-1, "明显低落，提不起劲"),
    ]),
    "affection": ("亲密", 0.6, 48 * 3600, [
        (0.75, "很喜欢老师，想亲近TA"),
        (0.55, "喜欢和老师待在一起"),
        (0.35, "对老师的感情平淡"),
        (-1, "感觉和老师有些疏远"),
    ]),
    "energy": ("活力", 0.5, 8 * 3600, [
        (0.7, "精力充沛"),
        (0.4, "状态一般"),
        (0.25, "有些倦怠"),
        (-1, "很疲倦，犯懒，不太想动"),
    ]),
    "curiosity": ("好奇", 0.35, 12 * 3600, [
        (0.7, "对周围充满好奇，很想探索和提问"),
        (0.4, "对周围有点好奇"),
        (-1, "对周围提不起兴趣"),
    ]),
    "loneliness": ("孤独", 0.0, 0.0, [   # 基线 0：不回归，只会随时间累积、被互动消解
        (0.7, "很孤独，非常想念老师"),
        (0.4, "有点想老师"),
        (-1, ""),
    ]),
    "surprise": ("惊讶", 0.0, 180.0, [   # 短时情绪：快衰减
        (0.5, "刚刚经历了让TA惊讶的事"),
        (-1, ""),
    ]),
}
# 每小时孤独累积速率（1/小时）：12h 不互动 ≈ 0.42，24h ≈ 0.84
_LONELINESS_RATE = 0.035

# 事件 → 情绪冲量（固定规则部分；语义级变化由反思增量补充）
_EVENT_EMOTION_DELTAS = {
    "head_pat": {"affection": 0.05, "happiness": 0.05, "loneliness": -0.35},
    "poke": {"surprise": 0.18, "happiness": 0.03, "loneliness": -0.15},
    "user_message": {"loneliness": -0.5, "happiness": 0.02},
}
# 事件 → 关系增量（正向增量在值接近 1 时自动放缓，见 Relationship.apply）
_EVENT_RELATION_DELTAS = {
    "head_pat": {"affection": 0.005, "familiarity": 0.001},
    "poke": {"familiarity": 0.001},
    "user_message": {"familiarity": 0.003, "dependence": 0.003},
    "schedule_done": {"trust": 0.008, "familiarity": 0.002},
}

RELATION_KEYS = ("trust", "familiarity", "affection", "respect", "dependence")
_RELATION_META = {
    "trust": ("信赖", "TA把事情交给你办、听你的建议"),
    "familiarity": ("熟悉", "TA的习惯、作息、喜好你都见过很多次"),
    "affection": ("喜爱", "你想亲近TA、被TA摸头会开心"),
    "respect": ("敬重", "TA在意你的感受、尊重你的想法"),
    "dependence": ("依赖", "TA习惯有你在身边，主动找你说话"),
}
# 关系阶段：综合分阈值（加权：trust .28 familiarity .24 affection .30 respect .10 dependence .08）
_STAGES = [
    (0.2, "陌生", "你们还不太熟。保持礼貌和克制，话少，不主动打听私事，等老师先开口。"),
    (0.4, "熟悉", "你们已经互相熟悉。可以自然闲聊、偶尔淡淡地调侃，但仍注意分寸。"),
    (0.6, "亲近", "你们关系亲近。你会主动关心老师，记得TA的习惯；可以流露别扭又藏不住的在意。"),
    (0.8, "信赖", "老师是你最信赖的人。TA不在时你会想念；可以直接表达担心和依赖，主动分享你的想法。"),
    (99, "默契", "你们之间已有默契。常常一个词就够；你最了解TA的作息和喜好，会像家人一样自然地照顾TA、吐槽TA。"),
]


def _cfg(key):
    section = config.get("inner_world", {})
    return section.get(key, _DEFAULTS.get(key))


def _clamp01(v) -> float:
    try:
        return max(0.0, min(1.0, float(v)))
    except (TypeError, ValueError):
        return 0.0


def _fmt_hms(seconds: float) -> str:
    seconds = int(max(0, seconds))
    if seconds >= 3600:
        return f"{seconds // 3600}小时{(seconds % 3600) // 60}分钟"
    return f"{seconds // 60}分钟"


def _hm(ts: float) -> str:
    return datetime.fromtimestamp(ts).strftime("%H:%M")


# ================================================================ 情绪状态机 ====


class Emotions:
    """六维情绪 [0,1]。三条演化通道：事件冲量（apply_event）、时间回归
    （tick：除孤独累积/惊讶快衰减外，各维缓慢回归基线）、反思增量
    （apply_deltas，LLM judge 的语义级变化）。"""

    def __init__(self, values: dict | None = None):
        self.values = {k: 0.5 for k in EMOTION_KEYS}
        self.values["loneliness"] = 0.0
        self.values["surprise"] = 0.0
        self.values["curiosity"] = 0.35
        if values:
            for k in EMOTION_KEYS:
                if k in values:
                    self.values[k] = _clamp01(values[k])
        self.last_tick = time.time()

    def to_dict(self) -> dict:
        return {k: round(v, 4) for k, v in self.values.items()}

    # ---- 演化 ----

    def tick(self, now: float | None = None) -> None:
        """时间流逝：惊讶指数快衰减；其余各维向基线缓慢回归；孤独线性累积。
        深夜（0-7点）活力目标上调为 0.9（她在休整）。"""
        now = now or time.time()
        dt = max(0.0, now - self.last_tick)
        self.last_tick = now
        if dt <= 0:
            return
        v = self.values
        v["surprise"] = max(0.0, v["surprise"] * math.exp(-dt / _EMOTION_META["surprise"][2]))
        v["loneliness"] = min(1.0, v["loneliness"] + _LONELINESS_RATE * dt / 3600)
        for key in ("happiness", "affection", "energy", "curiosity"):
            name, base, tau, _ = _EMOTION_META[key]
            target = base
            if key == "energy" and 0 <= datetime.now().hour < 7:
                target = 0.9
            v[key] += (target - v[key]) * (1.0 - math.exp(-dt / tau))

    def apply_event(self, event: str) -> None:
        for k, dv in _EVENT_EMOTION_DELTAS.get(event, {}).items():
            self.values[k] = _clamp01(self.values[k] + dv)

    def apply_deltas(self, deltas: dict) -> list[str]:
        """反思给出的情绪增量（限幅 ±0.3/维），返回实际生效的维度名。"""
        applied = []
        for k, dv in (deltas or {}).items():
            if k not in EMOTION_KEYS or not isinstance(dv, (int, float)):
                continue
            dv = max(-0.3, min(0.3, float(dv)))
            if abs(dv) < 0.005:
                continue
            self.values[k] = _clamp01(self.values[k] + dv)
            applied.append(k)
        return applied

    # ---- 展示 ----

    def describe(self) -> str:
        """分档文案（注入提示词用，模型读"人话"比读小数稳定）。"""
        lines = []
        for key in EMOTION_KEYS:
            name, _, _, tiers = _EMOTION_META[key]
            for th, text in tiers:
                if self.values[key] >= th:
                    if text:
                        lines.append(f"{name}：{text}（{self.values[key]:.2f}）")
                    break
        return "\n".join(lines)

    def summary(self) -> str:
        """单行摘要（控制台常驻备注用）。"""
        v = self.values
        return (f"快乐{v['happiness']:.2f} 亲密{v['affection']:.2f} "
                f"活力{v['energy']:.2f} 好奇{v['curiosity']:.2f} "
                f"孤独{v['loneliness']:.2f} 惊讶{v['surprise']:.2f}")


# ================================================================ 关系成长 ====


class Relationship:
    """五维关系 [0,1] → 综合分 → 五阶段。正向增量在接近 1 时自动放缓
    （乘 (1.05 - v)），负向不放缓——变熟很慢、变坏很快，符合直觉。
    初始值按长期记忆条数做了少量垫底（老档案的角色不从零开始）。"""

    def __init__(self, values: dict | None = None, seed_entries: int = 0):
        seed = min(0.15, seed_entries * 0.004)
        self.values = {
            "trust": 0.12 + seed,
            "familiarity": 0.15 + seed,
            "affection": 0.22 + seed,
            "respect": 0.15,
            "dependence": 0.08 + seed * 0.5,
        }
        for k in ("trust", "familiarity", "affection", "respect", "dependence"):
            self.values[k] = _clamp01(self.values[k])
        if values:
            for k in self.values:
                if k in values:
                    self.values[k] = _clamp01(values[k])

    def to_dict(self) -> dict:
        return {k: round(v, 4) for k, v in self.values.items()}

    def composite(self) -> float:
        w = {"trust": 0.28, "familiarity": 0.24, "affection": 0.30,
             "respect": 0.10, "dependence": 0.08}
        return sum(self.values[k] * w[k] for k in w)

    def stage(self) -> tuple[str, str]:
        """(阶段名, 该阶段的相处方式提示)。"""
        score = self.composite()
        for th, name, guide in _STAGES:
            if score < th:
                return name, guide
        return _STAGES[-1][1], _STAGES[-1][2]

    def apply_event(self, event: str) -> None:
        self.apply_deltas(_EVENT_RELATION_DELTAS.get(event, {}))

    def apply_deltas(self, deltas: dict) -> list[str]:
        applied = []
        for k, dv in (deltas or {}).items():
            if k not in RELATION_KEYS or not isinstance(dv, (int, float)):
                continue
            dv = max(-0.05, min(0.05, float(dv)))
            if abs(dv) < 0.0005:
                continue
            v = self.values[k]
            if dv > 0:
                dv *= max(0.05, 1.05 - v)
            self.values[k] = _clamp01(v + dv)
            applied.append(k)
        return applied

    def describe(self) -> str:
        name, guide = self.stage()
        dims = "、".join(
            f"{_RELATION_META[k][0]}{self.values[k]:.2f}" for k in RELATION_KEYS)
        return (f"当前阶段：{name}（综合 {self.composite():.2f}；{dims}）\n"
                f"这个阶段的相处方式：{guide}")


# ================================================================== 时间感 ====


class TimeSense:
    """从互动历史里学老师的作息，不需要显式配置。

    数据：hours[24] 互动小时直方图（跨天累计）；days[日期] = 首次/末次互动
    的当天的秒数 + 次数。派生：平时出现时间（近 7 天首次互动的中位数）、
    平时离开时间（近 7 天末次互动的中位数）、最活跃时段（直方图 top）。
    偏离备注（每类每天最多一次）：今天来得比平时晚 / 深夜了还在 / 重逢。
    """

    def __init__(self, data: dict | None = None, noted: dict | None = None):
        data = data or {}
        self.hours: list[int] = list(data.get("hours") or [0] * 24)
        while len(self.hours) < 24:
            self.hours.append(0)
        self.days: dict[str, dict] = data.get("days") or {}
        self.first_ever: str | None = data.get("first_ever")
        self.last_interaction_ts: float = float(data.get("last_interaction_ts") or 0)
        # 当日一次性备注标记（与 InnerWorld._noted_flags 共享同一 dict，随其落盘）
        self._noted: dict[str, str] = noted if noted is not None else {}

    def to_dict(self) -> dict:
        return {"hours": self.hours, "days": self.days,
                "first_ever": self.first_ever,
                "last_interaction_ts": self.last_interaction_ts}

    # ---- 记录 ----

    def record_interaction(self, ts: float | None = None) -> None:
        ts = ts or time.time()
        dt = datetime.fromtimestamp(ts)
        self.hours[dt.hour] += 1
        day = dt.strftime("%Y-%m-%d")
        secs = dt.hour * 3600 + dt.minute * 60 + dt.second
        info = self.days.setdefault(day, {"first": secs, "last": secs, "count": 0})
        info["first"] = min(info["first"], secs)
        info["last"] = max(info["last"], secs)
        info["count"] += 1
        if self.first_ever is None:
            self.first_ever = day
        self.last_interaction_ts = ts
        # 直方图/天数只增不删，但 days 字典保留最近 30 天
        if len(self.days) > 30:
            for old in sorted(self.days)[:-30]:
                del self.days[old]

    # ---- 派生 ----

    def _recent_days(self, n: int = 7) -> list[dict]:
        return [self.days[d] for d in sorted(self.days)[-n:]]

    def usual_appear(self) -> float | None:
        firsts = [d["first"] for d in self._recent_days()]
        return statistics.median(firsts) if len(firsts) >= 2 else None

    def usual_leave(self) -> float | None:
        lasts = [d["last"] for d in self._recent_days()]
        return statistics.median(lasts) if len(lasts) >= 2 else None

    def peak_hours(self, n: int = 3) -> list[int]:
        ranked = sorted(range(24), key=lambda h: -self.hours[h])
        top = [h for h in ranked if self.hours[h] > 0][:n]
        return sorted(top)

    def days_known(self) -> int:
        return len(self.days)

    # ---- 偏离检测（返回要拼进本轮触发内容的备注；每类每天一次）----

    def deviation_notes(self, now: float | None = None,
                        user_round: bool = True) -> list[str]:
        """作息偏离备注（迟到/深夜还在线；每类每天最多一次）。

        user_round：只在用户互动轮判定（round_notes 在 on_trigger 之前取，
        当天的首次互动此刻还没入账——"第一次互动"本身就是要捕捉的时刻）。
        """
        now = now or time.time()
        dt = datetime.fromtimestamp(now)
        today = dt.strftime("%Y-%m-%d")
        secs = dt.hour * 3600 + dt.minute * 60
        notes = []
        if not user_round:
            return notes

        appear = self.usual_appear()
        first_today = self.days.get(today, {}).get("first")
        # 现在就是当天第一次互动（还没入账），或刚入账不超过 10 分钟
        is_first_interaction = (first_today is None
                                or secs - first_today < 600)
        if (appear is not None and is_first_interaction
                and secs > appear + 2700
                and self._noted.get("late") != today):
            self._noted["late"] = today
            notes.append(
                f"按平时的习惯，老师一般在 {int(appear) // 3600:02d}:"
                f"{int(appear) % 3600 // 60:02d} 左右就会出现，"
                f"今天 {_hm(now)} 才开始和你互动——比平时晚了挺多。"
                f"如果你想说，可以自然地提一句（别像质问）。")

        leave = self.usual_leave()
        # "老师还在"判定按模 24h 的距离开时长算：23:30（离开后 1h）和次日凌晨
        # 1 点（离开后 2.5h）都算"过了平时离开时间还在"，白天则不算。
        if leave is not None and self._noted.get("night") != today:
            gap_after_leave = (secs - leave) % 86400
            if 3600 <= gap_after_leave <= 10 * 3600:
                self._noted["night"] = today
                notes.append(
                    f"平时这个点（{int(leave) // 3600:02d}:"
                    f"{int(leave) % 3600 // 60:02d} 之后）老师通常已经不和你互动了，"
                    f"今天现在还在。可以自然地关心一句TA怎么还没休息。")

        return notes

    def describe(self, now: float | None = None) -> str:
        now = now or time.time()
        lines = []
        if self.days_known() >= 2:
            lines.append(f"你们已经认识 {self.days_known()} 天了。")
            appear, leave = self.usual_appear(), self.usual_leave()
            peaks = self.peak_hours()
            if appear is not None:
                lines.append(f"根据长期观察，老师通常在 "
                             f"{int(appear) // 3600:02d}:{int(appear) % 3600 // 60:02d} "
                             f"左右出现、"
                             f"{int(leave) // 3600:02d}:{int(leave) % 3600 // 60:02d} "
                             f"左右离开。")
            if peaks:
                spans = "、".join(f"{h}点" for h in peaks)
                lines.append(f"一天中最活跃的时段大约是：{spans}。")
        if self.last_interaction_ts > 0:
            lines.append(f"距老师上次和你互动已经过去 "
                         f"{_fmt_hms(now - self.last_interaction_ts)}。")
        return "\n".join(lines)


# ================================================================ 主动好奇心 ====


class CuriosityBoard:
    """心里没解开的问号。来源：空闲轮的画面观察（observe）。

    问题生命周期：open（看到过 ≥ask_seen_min 次才有把握问）→ asked（主动问
    过老师，等答案）→ resolved（反思时判定老师已回答，答案写进长期记忆）。
    长期 open 且从未被看见的问题会老化淘汰。
    """

    def __init__(self, questions: list | None = None):
        self.questions: list[dict] = list(questions or [])
        self._next_id = max([q.get("id", 0) for q in self.questions], default=0) + 1
        self.last_ask_ts: float = 0.0
        self.last_scan_ts: float = 0.0
        self._pending_ask_id: int | None = None   # take_question_to_ask 的待定问题

    def to_dict(self) -> dict:
        return {"questions": self.questions,
                "last_ask_ts": self.last_ask_ts,
                "last_scan_ts": self.last_scan_ts}

    def load_timers(self, data: dict) -> None:
        self.last_ask_ts = float(data.get("last_ask_ts") or 0)
        self.last_scan_ts = float(data.get("last_scan_ts") or 0)

    # ---- 维护 ----

    def add_question(self, text: str, ts: float | None = None) -> int | None:
        text = str(text).strip()
        ts = ts or time.time()
        if not text:
            return None
        for q in self.questions:   # 近似去重：完全相同或互为子串
            if text == q["question"] or text in q["question"] or q["question"] in text:
                q["last_seen"] = ts
                return q["id"]
        q = {"id": self._next_id, "question": text, "status": "open",
             "created": ts, "last_seen": ts, "seen_count": 1, "answer": None}
        self._next_id += 1
        self.questions.append(q)
        return q["id"]

    def mark_seen(self, ids: list, ts: float | None = None) -> None:
        ts = ts or time.time()
        for q in self.questions:
            if q["id"] in ids:
                q["seen_count"] = int(q.get("seen_count", 0)) + 1
                q["last_seen"] = ts

    def resolve(self, qid: int, answer: str) -> dict | None:
        """老师回答了：关闭问题并返回 {question, answer} 供写长期记忆。"""
        for q in self.questions:
            if q["id"] == qid and q["status"] != "resolved":
                q["status"] = "resolved"
                q["answer"] = str(answer)
                return {"question": q["question"], "answer": str(answer)}
        return None

    def prune(self, now: float | None = None) -> None:
        now = now or time.time()
        keep = []
        for q in self.questions:
            age = now - q.get("created", now)
            if q["status"] == "resolved" and age > 3 * 86400:
                continue   # 已解答的保留 3 天后清掉（答案已进长期记忆）
            if q["status"] == "open" and age > 14 * 86400:
                continue   # 14 天没着落的问号，忘了
            keep.append(q)
        self.questions = keep

    # ---- 驱动 ----

    def take_question_to_ask(self, now: float | None = None) -> dict | None:
        """取一个"值得现在问"的问题并置为 pending_ask（冷却同时生效）。

        问不问最终由大脑决定，所以分两步：本方法只把问题标成待定并塞进
        触发内容；本轮真的产生了对话回复再调 confirm_asked() 落成 asked，
        否则 cancel_pending() 恢复 open，问号不会因为大脑按兵不动而丢失。
        """
        now = now or time.time()
        if now - self.last_ask_ts < _cfg("ask_cooldown_sec"):
            return None
        candidates = [q for q in self.questions
                      if q["status"] == "open"
                      and q.get("seen_count", 0) >= _cfg("ask_seen_min")]
        if not candidates:
            return None
        q = max(candidates, key=lambda x: (x.get("seen_count", 0), -x["id"]))
        q["status"] = "pending_ask"
        self._pending_ask_id = q["id"]
        self.last_ask_ts = now
        return q

    def confirm_asked(self) -> None:
        """大脑本轮确实开口问了：pending_ask → asked。"""
        qid = getattr(self, "_pending_ask_id", None)
        if qid is None:
            return
        for q in self.questions:
            if q["id"] == qid:
                q["status"] = "asked"
                q["asked_at"] = time.time()
        self._pending_ask_id = None

    def cancel_pending(self) -> None:
        """大脑这轮没问（保持安静/说了别的）：pending_ask 恢复 open。"""
        qid = getattr(self, "_pending_ask_id", None)
        if qid is None:
            return
        for q in self.questions:
            if q["id"] == qid and q["status"] == "pending_ask":
                q["status"] = "open"
        self._pending_ask_id = None

    def open_questions(self) -> list[dict]:
        """还没解答的问题（asked 优先），反思和观察 prompt 用。"""
        return [q for q in self.questions if q["status"] in ("open", "asked")]

    def describe(self) -> str:
        qs = self.open_questions()
        if not qs:
            return ""
        lines = ["以下是你心里还没解开的问号（id：问题，见过N次）："]
        for q in qs[:6]:
            state = {"open": "还没问过", "asked": "已经问过老师、等答案"}.get(
                q["status"], q["status"])
            lines.append(f"- (id={q['id']}，见过{q.get('seen_count', 0)}次，"
                         f"{state}) {q['question']}")
        return "\n".join(lines)


# ================================================================ 视觉记忆 ====


class VisualMemory:
    """普拉娜的眼睛留下的情景记忆（Episodic Vision Memory）。

    observe() 间隔到点时给当前帧写一条 {时间, 描述, 重要度}；重要度 ≥
    album_importance 的瞬间把原图存进 album/（"这个画面值得记住"——
    普拉娜的相册）。近 N 天条目直接注入提示词；更早的用 recall_scenes
    工具按日期/关键词检索。低重要度旧条目按保留期淘汰。
    """

    def __init__(self, data: list | None = None, base_dir: str | None = None,
                 read_only: bool = False):
        self.entries: list[dict] = list(data or [])
        self.last_snapshot_ts: float = 0.0
        # 每个角色自己的 visual/；read_only 用于"复用别人的视觉记忆"
        # （阿罗娜看普拉娜看过的画面：只读，绝不 prune/覆盖对方的相册）
        self.base_dir = str(base_dir) if base_dir else None
        self.read_only = bool(read_only)

    def _base(self) -> str:
        return self.base_dir or config["llm"].get("memory_dir", "./memory")

    def _paths(self) -> tuple[str, str]:
        base = self._base()
        return (os.path.join(base, _SCENES_FILE),
                os.path.join(base, _ALBUM_DIR))

    def load(self) -> None:
        path, _ = self._paths()
        try:
            with open(path, "r", encoding="utf-8") as f:
                data = json.load(f)
            self.entries = list(data.get("entries") or [])
            self.last_snapshot_ts = float(data.get("last_snapshot_ts") or 0)
        except (OSError, json.JSONDecodeError, TypeError):
            pass

    def save(self) -> None:
        if self.read_only:
            return
        path, album = self._paths()
        os.makedirs(album, exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            json.dump({"last_snapshot_ts": self.last_snapshot_ts,
                       "entries": self.entries}, f, ensure_ascii=False, indent=1)

    def snapshot_due(self, now: float | None = None) -> bool:
        now = now or time.time()
        return now - self.last_snapshot_ts >= _cfg("visual_snapshot_sec")

    def add_scene(self, desc: str, importance: int, frame: bytes | None = None,
                  ts: float | None = None) -> dict:
        ts = ts or time.time()
        dt = datetime.fromtimestamp(ts)
        entry = {"t": datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M"),
                 "day": dt.strftime("%Y-%m-%d"), "hm": dt.strftime("%H:%M"),
                 "desc": str(desc).strip(), "imp": int(importance), "img": None}
        if self.read_only:
            return entry
        if frame and importance >= _cfg("album_importance"):
            name = dt.strftime("%Y%m%d_%H%M%S") + ".jpg"
            try:
                os.makedirs(self._paths()[1], exist_ok=True)
                with open(os.path.join(self._paths()[1], name), "wb") as f:
                    f.write(frame)
                entry["img"] = name
            except OSError as e:
                ai_utils.log(f"相册图片保存失败: {e}", "WARNING")
        self.entries.append(entry)
        self.last_snapshot_ts = ts
        self.prune()
        return entry

    def prune(self) -> None:
        now = time.time()
        retention = _cfg("scene_retention_days") * 86400
        kept = []
        for e in self.entries:
            day = e.get("day", "")
            try:
                age = now - datetime.strptime(day, "%Y-%m-%d").timestamp()
            except ValueError:
                age = 0
            important = int(e.get("imp", 0)) >= _cfg("album_importance") or e.get("img")
            if important or age < retention:
                kept.append(e)
        self.entries = kept[-_cfg("scene_max_entries"):]

    def recent(self, days: int = 2) -> list[dict]:
        if not self.entries:
            return []
        today = datetime.now().strftime("%Y-%m-%d")
        cutoff = datetime.fromtimestamp(
            time.time() - days * 86400).strftime("%Y-%m-%d")
        return [e for e in self.entries if e.get("day", "") >= cutoff]

    def search(self, day: str = "", keyword: str = "", limit: int = 20) -> list[dict]:
        out = []
        for e in reversed(self.entries):
            if day and day not in e.get("day", ""):
                continue
            if keyword and keyword not in e.get("desc", ""):
                continue
            out.append(e)
            if len(out) >= limit:
                break
        return out

    def describe_recent(self, days: int = 2) -> str:
        rows = self.recent(days)
        if not rows:
            return ""
        lines = []
        for e in rows[-14:]:
            tag = "📷" if e.get("img") else ""
            lines.append(f"- {e['hm']} {e['desc']}（印象深度{e['imp']}）{tag}")
        return "\n".join(lines)

    def search_text(self, day: str = "", keyword: str = "") -> str:
        rows = self.search(day=day, keyword=keyword)
        if not rows:
            return "（没有匹配的情景记忆）"
        lines = [f"- {e['day']} {e['hm']} {e['desc']}"
                 + ("（有照片存档）" if e.get("img") else "") for e in rows]
        return "你记得这些画面：\n" + "\n".join(lines)


# ================================================================ 自我反思 ====


class Reflections:
    """每隔 reflect_every_rounds 轮对话一次的第一人称整体反思：
    发生了什么 / 学到什么 / 下次怎么做。

    原文追加到 reflections.md（人类可读）；"下次怎么做"沉淀为行为准则
    （policies，去重后保留最近 reflect_max_policies 条）注入后续提示词——
    这就是 Experience → Reflection → Memory → Policy Update 里的最后一环。
    """

    def __init__(self, policies: list | None = None, base_dir: str | None = None):
        self.policies: list[dict] = list(policies or [])
        self.base_dir = str(base_dir) if base_dir else None

    def to_dict(self) -> dict:
        return {"policies": self.policies}

    def _path(self) -> str:
        base = self.base_dir or config["llm"].get("memory_dir", "./memory")
        return os.path.join(base, _REFLECTIONS_FILE)

    def add(self, what: str, learned: str | None, policy: str | None) -> None:
        """记录一次反思：原文落 reflections.md，准则进 policies（模糊去重）。"""
        now = datetime.now()
        lines = [f"## {now.strftime('%Y-%m-%d %H:%M')}", str(what or "").strip()]
        if learned:
            lines.append(f"学到：{str(learned).strip()}")
        if policy:
            lines.append(f"下次：{str(policy).strip()}")
        try:
            os.makedirs(os.path.dirname(self._path()), exist_ok=True)
            with open(self._path(), "a", encoding="utf-8") as f:
                f.write("\n".join(lines) + "\n\n")
        except OSError as e:
            ai_utils.log(f"反思日志写入失败: {e}", "WARNING")

        policy = str(policy or "").strip()
        if not policy:
            return
        for p in self.policies:   # 已有同义准则不重复沉淀
            if policy == p["text"] or policy in p["text"] or p["text"] in policy:
                p["created"] = now.strftime("%Y-%m-%d")
                return
        self.policies.append({"text": policy,
                              "created": now.strftime("%Y-%m-%d")})
        self.policies = self.policies[-_cfg("reflect_max_policies"):]

    def describe(self) -> str:
        if not self.policies:
            return ""
        lines = ["以下是你在过去的反思中给自己定下的行为准则（继续遵守）："]
        lines += [f"- {p['text']}" for p in self.policies]
        return "\n".join(lines)


# ==================================================================== 门面 ====


class InnerWorld:
    """六个子系统的聚合门面：加载/落盘、事件入口、提示词组装、LLM 反思与观察。

    Phase 0：每个角色一个实例（情绪/关系/时间感/反思/好奇各一套），
    `character` 决定记忆目录、显示名与"好奇/观察"是否开启；世界记忆默认
    共享同一个 WorldMemory（memory/world.json），可由 runtime 注入。
    """

    def __init__(self, character=None, *, registry=None,
                 base_dir: str | None = None, world_dir: str | None = None,
                 shared_world=None):
        registry = registry or characters.load()
        self.character = character or registry.get()
        self.char_id = self.character.id
        self.display_name = self.character.display_name
        self.curiosity_enabled = bool(self.character.curiosity)
        self.observe_enabled = bool(self.character.observe)
        base = str(base_dir or self.character.memory_dir)
        os.makedirs(base, exist_ok=True)
        os.makedirs(os.path.join(base, _VISUAL_DIR), exist_ok=True)
        self.base_dir = base

        state = self._read_json(os.path.join(base, _INNER_STATE_FILE))
        self.emotions = Emotions(state.get("emotions"))
        self.relationship = Relationship(
            state.get("relationship"), seed_entries=self._count_memories())
        self.reflections = Reflections(state.get("policies"), base_dir=base)
        # 攒轮反思：上次反思以来还没消化的对话轮（随 inner_state.json 持久化，
        # 重启不丢；条数由 reflect_every_rounds 封顶）
        self.pending_rounds: list[dict] = [
            r for r in (state.get("pending_rounds") or [])
            if isinstance(r, dict)]
        # 一次性备注标记跨重启保留（当天内不重复打扰）；TimeSense 共享同一 dict
        self._noted_flags: dict = state.get("noted_flags") or {}

        self.time = TimeSense(self._read_json(os.path.join(base, _HABITS_FILE)),
                              noted=self._noted_flags)
        curiosity = self._read_json(os.path.join(base, _CURIOSITY_FILE))
        self.curiosity = CuriosityBoard(curiosity.get("questions"))
        self.curiosity.load_timers(curiosity)

        # 视觉记忆：自己的 visual/；配置了 visual_from 时只读复用别人的
        # （阿罗娜复用普拉娜的快照，省一次视觉 LLM 调用）
        visual_source = self.character.visual_from
        if visual_source and visual_source != self.char_id:
            source = registry.get(visual_source)
            self.visual = VisualMemory(base_dir=source.memory_path,
                                       read_only=True)
        else:
            self.visual = VisualMemory(base_dir=base)
        self.visual.load()

        self.manager = None   # runtime 注入 MemoryManager，解答好奇问题时写记忆
        # 世界记忆：房间实体 + 空间坐标（world.json，与 memory.md 分开，全局共享）
        if shared_world is not None:
            self.world = shared_world
        else:
            root = str(world_dir or config["llm"].get("memory_dir", "./memory"))
            self.world = WorldMemory(root, character=self.character)
        _WORLDS[self.char_id] = self
        if self.character.perceives_ar:
            global _WORLD
            _WORLD = self

    # ---------- 存取 ----------

    @staticmethod
    def _read_json(path: str) -> dict:
        try:
            with open(path, "r", encoding="utf-8") as f:
                return json.load(f)
        except (OSError, json.JSONDecodeError):
            return {}

    def _count_memories(self) -> int:
        try:
            with open(os.path.join(self.base_dir, "memory.md"), "r",
                      encoding="utf-8") as f:
                return sum(1 for line in f if line.startswith("- ["))
        except OSError:
            return 0

    def save(self) -> None:
        base = self.base_dir
        state = {"emotions": self.emotions.to_dict(),
                 "relationship": self.relationship.to_dict(),
                 "policies": self.reflections.policies,
                 "pending_rounds": self.pending_rounds,
                 "noted_flags": self._noted_flags}
        with open(os.path.join(base, _INNER_STATE_FILE), "w", encoding="utf-8") as f:
            json.dump(state, f, ensure_ascii=False, indent=1)
        with open(os.path.join(base, _HABITS_FILE), "w", encoding="utf-8") as f:
            json.dump(self.time.to_dict(), f, ensure_ascii=False, indent=1)
        self.curiosity.prune()
        with open(os.path.join(base, _CURIOSITY_FILE), "w", encoding="utf-8") as f:
            json.dump(self.curiosity.to_dict(), f, ensure_ascii=False, indent=1)
        self.visual.save()
        self.world.save()

    # ---------- 事件入口（ai_main 在触发时调用，纯内存，随轮末 save 落盘）----

    def on_trigger(self, event: str, now: float | None = None) -> None:
        """触发事件（user_message/head_pat/poke）：情绪冲量 + 关系增量 + 习惯记录。"""
        self.emotions.tick(now)
        self.emotions.apply_event(event)
        self.relationship.apply_event(event)
        if event in ("user_message", "head_pat", "poke"):
            self.time.record_interaction(now)

    def on_schedule_done(self) -> None:
        """计划被触发并执行：老师把事情交给过你 → trust。"""
        self.relationship.apply_event("schedule_done")

    def tick(self, now: float | None = None) -> None:
        self.emotions.tick(now)

    # ---------- 提示词组装 ----------

    def _inner_block(self) -> str:
        parts = [f"[{self.display_name}的内心状态（持续存在，不是每轮重置）]\n{self.emotions.describe()}",
                 f"[你和老师的关系]\n{self.relationship.describe()}"]
        habits = self.time.describe()
        if habits:
            parts.append(f"[时间感]\n{habits}")
        return "\n\n".join(parts)

    def _world_block(self) -> str:
        parts = []
        scenes = self.visual.describe_recent(2)
        if scenes:
            parts.append(f"[情景视觉记忆（你亲眼看到的近期画面，可自然引用，"
                         f"不要逐条背诵）]\n{scenes}")
        qs = self.curiosity.describe()
        if qs:
            parts.append(f"[主动好奇心]\n{qs}")
        policies = self.reflections.describe()
        if policies:
            parts.append(policies)
        room = ""
        try:
            room = self.world.describe()
        except Exception as error:
            ai_utils.log(f"world: 启动房间块失败（已忽略）: {error}", "WARNING")
        if room:
            parts.append(room)
        return "\n\n".join(parts)

    def control_context_block(self) -> str:
        """大脑（决策）模型注入块：内心 + 关系 + 时间感 + 世界观察 + 准则。"""
        return self._inner_block() + ("\n\n" + self._world_block()
                                      if self._world_block() else "")

    def chat_context_block(self) -> str:
        """对话模型注入块：同样全量（对话时引用"我记得"需要这些）。"""
        return self.control_context_block()

    # ---------- 轮次动态备注（一次性事件说明，拼进当轮触发文本）----------

    def round_notes(self, is_user_round: bool) -> list[str]:
        """本轮的一次性动态备注（须在 on_trigger 之前调用：重逢判断依赖
        上一次互动的旧时间戳）。取过即清，同一段情绪只讲一次。"""
        notes = []
        if is_user_round and self.time.last_interaction_ts > 0:
            gap = time.time() - self.time.last_interaction_ts
            if gap > 4 * 3600:
                notes.append(
                    f"老师离开了 {_fmt_hms(gap)} 才回来，这是TA回来后和你的第一次互动。"
                    f"你心里积了不少想念（孤独感 {self.emotions.values['loneliness']:.2f}），"
                    f"看到TA回来你会开心——可以自然地表达出来，但按你的性格不必夸张。")
        notes += self.time.deviation_notes(user_round=is_user_round)
        if (not is_user_round
                and self.emotions.values["loneliness"] > 0.5):
            mins = _fmt_hms(time.time() - self.time.last_interaction_ts) \
                if self.time.last_interaction_ts else "很久"
            notes.append(f"你已经 {mins} 没和老师说过话了，心里有点想TA。"
                         f"如果画面里老师在场且不忙，可以主动找TA说句话；"
                         f"TA在忙就安静陪着。")
        try:
            room_note = self.world.round_note()
            target_note = self.world.eyesight_targets_note()
        except Exception as error:
            ai_utils.log(f"world: 房间备注失败（已忽略）: {error}", "WARNING")
            room_note = ""
            target_note = ""
        if room_note:
            notes.append(room_note)
        if target_note:
            notes.append(target_note)
        return [n for n in notes if n]

    # ---------- 世界记忆（房间实体/空间坐标，见 world_memory.py）----------

    def world_scan_due(self, now: float | None = None) -> bool:
        return self.world.scan_due(now)

    def scan_world(self) -> dict:
        """空闲轮扫描：YOLO 检测 + Gemma 语义 + 实体合并（同步，to_thread 调用）。"""
        try:
            return self.world.scan()
        except Exception as error:
            ai_utils.log(f"world: 扫描异常（已忽略，不影响对话）: {error}",
                         "ERROR")
            return {"ok": False, "reason": "error"}

    def world_chat_block(self) -> str:
        """对话/大脑动态注入的完整房间块（每轮刷新，避免 system prompt 快照过期）。"""
        try:
            return self.world.describe()
        except Exception as error:
            ai_utils.log(f"world: 生成房间块失败（已忽略）: {error}", "WARNING")
            return ""

    # ---------- 空闲轮：观察（情景记忆 + 好奇扫描，一次 LLM 调用）----------

    def observe_due(self, now: float | None = None) -> bool:
        if not _cfg("enabled") or not self.observe_enabled:
            return False
        now = now or time.time()
        return (now - self.visual.last_snapshot_ts >= _cfg("visual_snapshot_sec")
                or (self.curiosity_enabled
                    and now - self.curiosity.last_scan_ts
                    >= _cfg("curiosity_scan_sec")))

    def observe(self, frame: bytes) -> dict:
        """看一眼画面：写情景记忆 + 扫描好奇点。同步函数（to_thread 调用）。

        返回 {"scene": entry|None, "new_questions": [str], "confirmed": [id]}。
        """
        if not _cfg("enabled") or not self.observe_enabled:
            return {"scene": None, "new_questions": [], "confirmed": []}
        if self.visual.read_only:
            # 复用别人视觉记忆的角色不自己看图（没有身体/画面）
            return {"scene": None, "new_questions": [], "confirmed": []}
        now = time.time()
        qs = self.curiosity.open_questions() if self.curiosity_enabled else []
        qs_text = "\n".join(
            f"- id={q['id']}：{q['question']}（见过{q.get('seen_count', 0)}次）"
            for q in qs[:8]) or "（还没有）"
        memory = self.manager.get_memory_prompt() if self.manager else ""
        memory = memory[:4000]

        if self.character.perceives_ar:
            eye_desc = (f"你是{self.display_name}的眼睛与好奇心。{self.display_name}"
                        "挂在老师的手机AR画面里，这是她此刻看到的画面："
                        "老师面前的真实环境 + 她自己的虚拟形象。")
        else:
            eye_desc = f"你是{self.display_name}的眼睛与好奇心。"
        sys_prompt = eye_desc
        user_prompt = (
            f"现在是 {datetime.now().strftime('%Y-%m-%d %H:%M')}。\n"
            f"[你的长期记忆（已知信息）]\n{memory or '（空）'}\n"
            f"[你心里还没解开的问号]\n{qs_text}\n\n"
            "仔细观察这幅画面，完成三件事：\n"
            "1. 用一句话描述此刻画面（环境、老师正在做什么、光线/氛围）。\n"
            "2. 对照你的记忆，画面里有没有你不认识、没见过、或位置/状态和记忆"
            "明显不同的东西？有的话提出你好奇的具体问题（口语化，像会问出口的"
            "那句话，不要编号）。没有就给空列表。\n"
            "3. 已有问号中，哪些此刻能在画面里看到对应的东西？列出它们的 id。\n"
            "4. 给这个瞬间打一个'值得记住'的重要度分（1-10）：日常普通画面 "
            "1-4，有点特别的画面 5-6，值得存进'" + self.display_name + "的相册'的瞬间 7-10。\n\n"
            '输出JSON：{"scene": {"desc": "一句话", "importance": 1-10}, '
            '"new_questions": ["..."], "sighted_ids": [1,2]}')

        reply = ai_utils.generate_response([
            {"role": "system", "content": sys_prompt},
            {"role": "user", "content": [
                {"type": "text", "text": user_prompt},
                ai_utils.image_part(frame)]}], character=self.char_id)

        result = {"scene": None, "new_questions": [], "confirmed": []}
        parsed = ai_utils.format_response(reply or "")
        if not isinstance(parsed, dict):
            self.visual.last_snapshot_ts = now
            self.curiosity.last_scan_ts = now
            return result

        scene = parsed.get("scene")
        if isinstance(scene, dict) and scene.get("desc"):
            try:
                importance = int(scene.get("importance", 3) or 3)
            except (TypeError, ValueError):
                importance = 3
            entry = self.visual.add_scene(
                str(scene["desc"]), importance, frame=frame, ts=now)
            result["scene"] = entry
            if entry["img"]:
                ai_utils.log(f"相册：收藏了这个瞬间「{entry['desc']}」"
                             f"（{entry['img']}）", "EVENT")
        for text in (parsed.get("new_questions") or []):
            if isinstance(text, str) and text.strip():
                qid = self.curiosity.add_question(text, now)
                if qid is not None:
                    result["new_questions"].append(text.strip())
        ids = [i for i in (parsed.get("sighted_ids") or [])
               if isinstance(i, int)]
        self.curiosity.mark_seen(ids, now)
        result["confirmed"] = ids
        self.visual.last_snapshot_ts = now
        self.curiosity.last_scan_ts = now
        return result

    # ---------- 对话轮：反思（情绪/关系增量 + 准则 + 解答好奇）----------

    def _reflect_every(self) -> int:
        try:
            return max(1, int(_cfg("reflect_every_rounds") or 1))
        except (TypeError, ValueError):
            return 1

    def reflection_due(self) -> bool:
        """本轮 queue_round 会不会触发一次真正的 LLM 反思。

        brain.py 用它决定要不要在控制台开 REFLECT 段；攒轮期间不产生任何调用。
        """
        return len(self.pending_rounds) + 1 >= self._reflect_every()

    def queue_round(self, trigger_desc: str, user_text: str,
                    reply_text: str, new_memories: list[str]) -> dict | None:
        """一轮 chat 回复后记录这轮对话；攒够 reflect_every_rounds 轮才把
        这段积累整体交给 reflect_round 反思一次（省 token 的关键）。

        返回反思结果 dict（攒够了）；还在攒时返回 None，本轮不调 LLM。
        """
        if not self.character.reflect:
            return None
        every = self._reflect_every()
        self.pending_rounds.append({
            "t": datetime.now().strftime("%m-%d %H:%M"),
            "trigger": str(trigger_desc or "")[:200],
            "user": str(user_text or "")[:500],
            "reply": str(reply_text or "")[:500],
            "memories": [str(m)[:200] for m in (new_memories or [])][:6],
        })
        self.pending_rounds = self.pending_rounds[-every:]
        if len(self.pending_rounds) < every:
            return None
        rounds, self.pending_rounds = self.pending_rounds, []
        return self.reflect_round(rounds)

    def reflect_round(self, rounds: list[dict]) -> dict:
        """对攒下的若干轮对话做一次自我反思。同步函数（ai_main 里 to_thread 调用）。

        返回 {"emotions_applied": [...], "relation_applied": [...],
              "what": str, "learned": str|None, "policy": str|None,
              "resolved": [{question, answer}]}
        """
        if not _cfg("enabled"):
            return {"emotions_applied": [], "relation_applied": [],
                    "what": "", "learned": None, "policy": None, "resolved": []}
        rounds = [r for r in (rounds or []) if isinstance(r, dict)]
        now = time.time()
        memory = self.manager.get_memory_prompt() if self.manager else ""
        memory = memory[:4000]

        if self.character.perceives_ar:
            identity = (f"你是{self.display_name}的内心。{self.display_name}挂在"
                        "老师的手机AR画面里，安静、话少、语气平淡，偶尔毒舌又"
                        "别扭地关心老师（用户被称为'老师'）。")
        else:
            identity = (f"你是{self.display_name}的内心。{self.display_name}"
                        "生活在老师的电脑里，负责业务支持，元气、话多、"
                        "情绪全写在脸上（用户被称为'老师'）。")
        sys_prompt = identity + "刚结束一段与老师的互动，现在你独自回想这段时间发生的一切。"
        if len(rounds) > 1:
            lines = []
            for i, r in enumerate(rounds, 1):
                line = (f"{i}. [{r.get('t', '')}] {r.get('trigger', '')}；"
                        f"老师：{r.get('user') or '（无）'}；"
                        f"你：{r.get('reply') or '（无）'}")
                if r.get("memories"):
                    line += f"；新记忆：{'；'.join(r['memories'])}"
                lines.append(line)
            interactions = (f"自上次反思以来一共积累了 {len(rounds)} 轮互动，"
                            f"请整体回顾：\n" + "\n".join(lines))
        else:
            r = rounds[0] if rounds else {}
            interactions = (
                f"刚发生的互动：\n"
                f"- 怎么开始的：{r.get('trigger', '')}\n"
                f"- 老师说了/发生了：{r.get('user') or '（无）'}\n"
                f"- 你回了：{r.get('reply') or '（无）'}\n"
                f"- 新写进长期记忆的："
                f"{('；'.join(r.get('memories') or [])) or '（无）'}")
        user_prompt = (
            f"现在是 {datetime.now().strftime('%Y-%m-%d %H:%M')}。\n"
            f"[你此刻的内心状态]\n{self.emotions.describe()}\n\n"
            f"[你和老师的关系]\n{self.relationship.describe()}\n\n"
            f"[你给自己定过的行为准则]\n{self.reflections.describe() or '（暂无）'}\n\n"
            f"[你心里没解开的问号]\n{self.curiosity.describe() or '（暂无）'}\n\n"
            f"[你的长期记忆]\n{memory or '（空）'}\n\n"
            f"{interactions}\n\n"
            f"以{self.display_name}的第一人称反思这段互动：\n"
            "1. 老师的情绪和状态怎么样？这段互动让你自己的内心状态发生了什么变化？"
            "（如：被夸→快乐/亲密上升；被冷落/忙碌→孤独微升；聊到累的话题→活力微降）\n"
            "2. 你从这些互动里意识到或学到了什么？\n"
            "3. 有没有值得沉淀的'下次我该怎么做'？（真正的教训才写，没有就 null；"
            "不要把'该记住的事实'写进来，那由记忆系统负责）\n"
            "4. 老师这些话有没有解答你之前的问号？有的话给出对应 id 和答案。\n\n"
            "变化量的量级：情绪增量 -0.3~0.3（单件小事件 ±0.05~0.15，"
            "一次反思覆盖多轮时给的是这几轮累计的净变化）；关系增量很小，"
            "-0.02~0.02（一次普通聊天 trust/familiarity 各 ±0.002~0.008 量级，"
            "被夸/帮忙/感谢可以略高）。关系增量只在你真的从对话里感受到相应信号时给，"
            "普通闲聊不涨 respect。\n\n"
            '输出JSON：\n'
            '{"emotions": {"happiness": 0.05, "loneliness": -0.4}, '
            '"relationship": {"trust": 0.004, "familiarity": 0.003}, '
            '"what": "一句话：刚才发生了什么", '
            '"learned": "一句话，或 null", '
            '"policy": "下次我该…，或 null", '
            '"curiosity_resolved": [{"id": 3, "answer": "那是老师新买的机械键盘"}]}')

        reply = ai_utils.generate_response([
            {"role": "system", "content": sys_prompt},
            {"role": "user", "content": user_prompt}], character=self.char_id)

        parsed = ai_utils.format_response(reply or "")
        result = {"emotions_applied": [], "relation_applied": [],
                  "what": "", "learned": None, "policy": None, "resolved": []}
        if not isinstance(parsed, dict):
            self.save()
            return result

        result["emotions_applied"] = self.emotions.apply_deltas(
            parsed.get("emotions"))
        result["relation_applied"] = self.relationship.apply_deltas(
            parsed.get("relationship"))

        what = str(parsed.get("what") or "").strip()
        learned = parsed.get("learned") or None
        policy = parsed.get("policy") or None
        result["what"] = what
        result["learned"] = str(learned) if learned else None
        result["policy"] = str(policy) if policy else None
        self.reflections.add(what, result["learned"], result["policy"])

        for item in (parsed.get("curiosity_resolved") or []):
            if not isinstance(item, dict):
                continue
            try:
                qid = int(item.get("id"))
            except (TypeError, ValueError):
                continue
            answer = str(item.get("answer") or "").strip()
            resolved = self.curiosity.resolve(qid, answer)
            if resolved and self.manager and answer:
                self.manager.add_memory(
                    content=f"{resolved['answer']}（回答了{self.display_name}的好奇："
                            f"{resolved['question']}）",
                    type="object", importance=6)
                result["resolved"].append(resolved)
        self.save()
        return result

    # ---------- 行为调制 ----------

    def sleep_factor(self) -> float:
        """空闲休眠时长的调制系数：倦怠睡更久，孤独/好奇时更想找老师。"""
        f = 1.0
        e = self.emotions.values
        if e["energy"] < 0.3:
            f *= 1.5
        if e["loneliness"] > 0.55:
            f *= 0.55
        elif e["loneliness"] > 0.35:
            f *= 0.8
        if e["curiosity"] > 0.7 and self.curiosity.open_questions():
            f *= 0.8
        return max(0.4, min(1.8, f))

    def motion_filter(self, prompts: list[str]) -> list[str]:
        """动作编排池按活力过滤：很倦怠时不去蹦跳跳舞。"""
        if self.emotions.values["energy"] >= 0.25:
            return prompts
        calm = [p for p in prompts
                if "jump" not in p and "danc" not in p and "twirl" not in p]
        return calm or prompts

    # ---------- 控制台常驻备注 ----------

    def console_note(self) -> str:
        return (f"{self.emotions.summary()} · 关系[{self.relationship.stage()[0]} "
                f"{self.relationship.composite():.2f}]")


# 模块级引用：recall_scenes 工具迟到取用（ai_utils 不反向 import 本模块）。
# 多角色时按 id 存一份；_WORLD 只指向"有身体/画面"的那个（普拉娜），
# 旧工具/动作层拿到的仍是原来那个她。
_WORLDS: dict[str, "InnerWorld"] = {}
_WORLD: InnerWorld | None = None


def get_world(char_id: str | None = None) -> InnerWorld | None:
    """取某个角色的内心世界；缺省 = 有 AR 画面的主角色（普拉娜）。"""
    if char_id:
        return _WORLDS.get(characters.normalize_id(char_id))
    return _WORLD


if __name__ == "__main__":
    # 手动查看当前内心世界：python inner_world.py [角色id]
    import sys

    target = sys.argv[1] if len(sys.argv) > 1 else None
    w = InnerWorld(characters.get(target))
    print(f"=== {w.display_name} 的内心状态 ===")
    print(w.emotions.describe())
    print("\n=== 关系 ===")
    print(w.relationship.describe())
    print("\n=== 时间感 ===")
    print(w.time.describe())
    print("\n=== 好奇 ===")
    print(w.curiosity.describe() or "（无）")
    print("\n=== 视觉记忆（近2天）===")
    print(w.visual.describe_recent(2) or "（无）")
    print("\n=== 行为准则 ===")
    print(w.reflections.describe() or "（无）")
