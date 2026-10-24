"""现实世界身体（AR 里的那个普拉娜）+ 电脑里的大脑（阿罗娜）。

  brain.py    每个角色一条的大脑/对话循环（同一条循环，不同的感知面）
  actions.py  表达层：说话/表情/视线/头部注视/动作编排/离线动作（AR 专属）
  perceive.py 眼睛：Godot 回传流最新一帧（只有有 AR 画面的角色读）

入口：embodiment.run(runtime) —— 起动作编排后台任务 + 每个角色一个大脑看门狗。
数字身体不在这里，见 digital/。
"""
import asyncio

from . import actions
from .brain import Brain


async def run(runtime) -> None:
    """把"嘴"接到路由上，启动后台动作任务与每个角色的大脑循环（永不返回）。"""
    runtime.router.actions = actions          # router 说话时调用 actions.speak
    background = actions.start_background()   # 动作编排 / npz 看门（可为空）
    brains = [Brain(runtime, char.id).watchdog()
              for char in runtime.characters.all()]
    await asyncio.gather(*brains, *background)
