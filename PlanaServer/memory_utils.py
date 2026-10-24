"""长期记忆（memory.md 全量注入版，替代原 FAISS 向量检索方案）。

记忆以 Markdown 纯文本存储（memory_dir/memory.md），一行一条：
    - [重要度1-10][类型][日期] 内容
每轮对话把全部记忆整块注入对话模型的 system prompt（全量在场，
无检索环节、零召回失败），对话后由 LLM 抽取值得长期保存的新条目
（generate_memories，prompt 里带现有记忆防重复）。
量级到几百条之前不需要向量检索；届时再考虑按重要度淘汰垫底条目，
或对超长记忆块重新引入检索。
"""
import json
import os
import re
from datetime import datetime

import ai_utils

config = ai_utils.config

# 标准条目行：- [重要度][类型][日期] 内容
_ENTRY_RE = re.compile(r"^- \[(\d+)\]\[(\w+)\]\[(\d{4}-\d{2}-\d{2})\] (.+)$")
# 手写的裸条目行：- 内容（按默认元数据收编，保证手动增删改不丢）
_PLAIN_RE = re.compile(r"^- (.+)$")

_MD_HEADER = """\
# {name}的长期记忆

<!-- 每行一条，格式：- [重要度1-10][类型][日期] 内容；可直接手动增删改，重启后生效 -->
"""


class MemoryManager:
    def __init__(self, path: str | None = None, *,
                 character: str = "plana", display_name: str = "普拉娜"):
        self.character = str(character or "plana")
        self.display_name = str(display_name or "普拉娜")
        self.path = path or config["llm"].get("memory_dir", "./memory")
        self.memory_file = os.path.join(self.path, "memory.md")
        self.entries: list[dict] = []

        os.makedirs(self.path, exist_ok=True)
        self.load()

    # ---------- 存取 ----------

    def load(self):
        if not os.path.exists(self.memory_file):
            self._migrate_legacy_json()
            return

        with open(self.memory_file, "r", encoding="utf8") as f:
            text = f.read()

        self.entries = []
        for line in text.splitlines():
            line = line.strip()
            m = _ENTRY_RE.match(line)
            if m:
                self.entries.append({
                    "importance": int(m.group(1)),
                    "type": m.group(2),
                    "created": m.group(3),
                    "content": m.group(4).strip(),
                })
                continue
            m = _PLAIN_RE.match(line)
            if m:
                self.entries.append({
                    "importance": 5,
                    "type": "fact",
                    "created": datetime.now().strftime("%Y-%m-%d"),
                    "content": m.group(1).strip(),
                })

    def _migrate_legacy_json(self):
        """旧版 FAISS 方案的 memory.json 迁移成 memory.md（一次性）。"""
        legacy = os.path.join(self.path, "memory.json")
        old = {}
        if os.path.exists(legacy):
            try:
                with open(legacy, "r", encoding="utf8") as f:
                    old = json.load(f)
            except Exception as e:
                ai_utils.log(f"旧 memory.json 读取失败，跳过迁移: {e}",
                             "ERROR", save=False)

        for m in old.values():
            created = str(m.get("created", ""))[:10]
            self.entries.append({
                "importance": int(m.get("importance", 5)),
                "type": str(m.get("type", "fact")),
                "created": created or datetime.now().strftime("%Y-%m-%d"),
                "content": str(m.get("content", "")).strip(),
            })

        self.save()
        if old:
            ai_utils.log(f"已从旧版 memory.json 迁移 {len(old)} 条记忆到 "
                         f"memory.md", "INFO", save=False)

    def save(self):
        lines = [_MD_HEADER.replace("{name}", self.display_name), ""]
        for m in sorted(self.entries,
                        key=lambda x: (-x["importance"], x["created"])):
            lines.append(
                f"- [{m['importance']}][{m['type']}][{m['created']}] "
                f"{m['content']}")

        with open(self.memory_file, "w", encoding="utf8") as f:
            f.write("\n".join(lines) + "\n")

    # ---------- 注入 ----------

    def get_memory_prompt(self) -> str:
        """全部记忆整块注入用文本（按重要度降序）。"""
        if not self.entries:
            return ""
        lines = [f"- {m['content']}"
                 for m in sorted(self.entries,
                                 key=lambda x: (-x["importance"],
                                                x["created"]))]
        return ("[长期记忆]\n"
                "以下是你真实记得的关于老师（用户）的事，"
                "对话时可以自然引用，但不要逐条复述：\n" + "\n".join(lines))

    # ---------- 抽取 ----------

    def generate_memories(self, userInput: str, llmInput: str | None):
        """从一轮对话里抽取值得长期保存的新信息，返回记忆条目列表。

        抽取 prompt 里带现有全部记忆做查重，避免同一条信息反复入库。
        """
        existing = "\n".join(f"- {m['content']}" for m in self.entries)
        if not existing:
            existing = "（还没有任何记忆）"

        mem_sys_prompt = f"""你是一个AI伙伴的长期记忆管理器。
你的任务是从用户和AI的对话中提取值得长期保存的信息。
注意：AI伙伴是《蔚蓝档案》中的{self.display_name}，会把用户称作"老师"（旧文本里也可能写作"先生"）。因此"老师/先生"实际是指用户本人。你可能需要把所有的"老师/先生"换成"用户"以便长期记忆的保存。
应该保存：
- 用户身份信息
- 用户长期兴趣
- 用户习惯和偏好
- 用户长期项目
- 用户重要经历

不要保存：
- 一次性问题
- 临时状态
- 普通聊天
- 当前正在做的小事情

你已经知道的长期记忆（禁止输出与下面任何一条重复、或只是换种说法的内容；某条已经涵盖的信息也不要再输出）：
{existing}

输出JSON列表：

[
 {{
   "type":"fact|preference|identity|experience",
   "content":"一句完整描述",
   "importance":1-10
 }}
]

如果没有值得保存的新信息，返回[]。"""

        reply = ai_utils.generate_response([
            {"role": "system", "content": mem_sys_prompt},
            {"role": "user",
             "content": f"用户输入：{userInput}\nAI回复：{llmInput}"},
        ], character=self.character)

        if not reply:
            return []

        result = ai_utils.format_response(reply)

        if isinstance(result, list):
            return result

        return []

    def add_memory(self, content, type="fact", importance=5):
        if content is None:
            return None
        content = str(content).strip()
        if not content:
            return None
        if any(m["content"] == content for m in self.entries):
            return None

        try:
            imp = max(1, min(10, int(importance)))
        except (TypeError, ValueError):
            imp = 5

        self.entries.append({
            "importance": imp,
            "type": str(type),
            "created": datetime.now().strftime("%Y-%m-%d"),
            "content": content,
        })
        self.save()

        return content


if __name__ == "__main__":
    manager = MemoryManager()
    print(f"共 {len(manager.entries)} 条记忆")
    print(manager.get_memory_prompt())
