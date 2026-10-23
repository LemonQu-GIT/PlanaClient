# Plana Agent Runtime 共享层：
#
#   state.py    状态快照（state/state.json）与命令箱（state/inbox/），桌面端的数据源/入口
#   journal.py  结构化活动日志（state/journal.jsonl），"活动记录/任务流水"用
#   presence.py 在场判定（ar / desktop / away），决定输出路由与数字身体让不让路
#   router.py   输出路由：一句话按来源与在场决定走 AR 语音 / 桌面气泡 / 邮件
#
# 依赖方向：runtime -> relay（底层链路），digital/embodiment -> runtime。
# 这里不 import digital，避免环（任务列表由 DigitalRuntime 注入 task_provider）。
