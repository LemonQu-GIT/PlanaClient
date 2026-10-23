"""AI 主逻辑入口（server.py 启动时自动拉起）。

重构后的结构（2026-10-23）：这个文件只负责**装配**，不再堆业务逻辑。

    共享脊柱  runtime/
      AgentRuntime     记忆 / 内心 / 状态快照 / 活动日志 / 在场 / 输出路由
      DigitalRuntime   数字身体的任务队列（由 AgentRuntime 持有）
    现实身体  embodiment/
      Brain            看 AR 回传画面 -> 决策 -> 说话/表情/视线/动作
    数字身体  digital/
      DshRunner        子进程跑 `dsh --profile headless --json`（代码/电脑操作）
      channels/        邮箱（独立数字身份）+ 桌面（状态式）
    观察窗口  PlanaDesktop（另一个进程，读 PlanaServer/state/*.json）

原先的行为都保留了：大脑-对话双模型、语音 + 口型、表情/视线、动作编排、
长期记忆 + 内心世界、触发去抖；新增的是：
  - 没有手机也能工作（数字身体独立于 /audio 连接运行）；
  - 邮件 / 桌面消息 / 数字任务汇报都能触发一轮大脑；
  - 大脑可以出 digital 行为，把重活交给 dsh，不阻塞 AR；
  - 所有状态写 state/state.json，PlanaDesktop 显示真实的运行状态与 token。
"""
import asyncio

import ai_utils
from embodiment import run as embodiment_run
from runtime.runtime import AgentRuntime


async def ai_main() -> None:
    """装配 Agent Runtime + 两个身体，并行运行（永不返回）。"""
    runtime = await AgentRuntime.create()
    await runtime.digital.start()   # 幂等：先自检，日志里就能看到真实状态
    ai_utils.log(
        f"ai_main: 启动完成 · 记忆 {len(runtime.manager.entries)} 条 · "
        f"数字身体 {runtime.digital.status} {runtime.digital.version} · "
        f"邮箱 {'开启' if runtime.email else '关闭'}", "EVENT")
    await asyncio.gather(
        runtime.serve(),          # 状态/在场/命令/数字身体/邮箱
        embodiment_run(runtime),  # 大脑 + 动作层
    )
