"""数字世界身体（Digital Body）。

模块：
  tasks.py      任务模型 + state/tasks.jsonl 持久化
  guard.py      权限模型（kind -> 沙盒档位、受保护路径、审批判定）
  dsh.py        `dsh --profile headless --json` 子进程执行器（事件解析/超时/取消）
  workspace.py  独立工作区（git worktree），她改代码永远碰不到主仓库
  prompts.py    任务书模板（家规 + 外部数据隔离）
  runtime.py    调度器：队列、审批、token 记账、状态/日志回流
  dsh_profile.yml  让 headless 复用桌面端账号登录的 patch 层

入口：digital/run_task.py（P0 验证用），生产由 ai_main.py 的 runtime 装配。
"""
