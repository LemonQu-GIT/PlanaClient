"""现实世界身体（AR 里的那个普拉娜）。

  brain.py    大脑 + 对话循环（原 ai_main.py 的核心，一行一行搬过来的）
  actions.py  表达层：说话/表情/视线/头部注视/动作编排/离线动作
  perceive.py 眼睛：Godot 回传流最新一帧

入口：embodiment.run(runtime) —— 起动作编排后台任务 + 大脑看门狗。
数字身体不在这里，见 digital/。
"""
import asyncio

from . import actions
from .brain import Brain


async def run(runtime) -> None:
    """把"嘴"接到路由上，启动后台动作任务与大脑循环（永不返回）。"""
    runtime.router.actions = actions          # router 说话时调用 actions.speak
    background = actions.start_background()   # 动作编排 / npz 看门（可为空）
    await asyncio.gather(Brain(runtime).watchdog(), *background)
