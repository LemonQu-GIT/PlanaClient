# ardy 动作系统集成计划（SOMA → Godot → world.json）

> 2026-11-01 实测定稿。测速与能力验证脚本：`_test_ardy_speed.py`（conda pro，
> `ARDY_ENC_DEV=cpu C:/Users/lemon/.conda/envs/pro/python.exe _test_ardy_speed.py`）。
> 所有数字为 RTX 3060 12GB 本机实测，模型 `ARDY-SOMA-RP-30FPS-Horizon60`
> （fps=30、horizon=60 帧=2s/窗、nfpt=4、特征维 366、base_steps=10、SOMASkeleton30）。

---

## 0. 实测结论速览

| 问题 | 结论 | 数字 |
|---|---|---|
| 生成速度能否跟上播放？ | **编码器必须放 CPU**：CPU 版热窗 0.17s/2s 动作，RTF=0.09，余量 12 倍 ✅；GPU 版（现服务代码 `encoder=cuda:0`）热窗 5.05s，RTF=2.52，**跟不上** ❌ | 见 §1 |
| 从指定位置/朝向开始？ | **原生支持，实测精确生效**（`init_global_translation` + `init_first_heading_angle`） | §2-A |
| 走到指定目标点？ | **可行但要上层闭环**：`Root2DConstraintSet` 能牵引方向与路径（1m/s 直线行走），但单点 waypoint 不会停车 | §2-B |
| 从指定姿势开始（坐→站）？ | **FullBody 约束起步实测打通**：坐姿帧锁 3 帧 + "stands up" prompt，root_y 0.553→0.991 自然起身 | §2-C |

**一句话：当前服务唯一拦路虎是编码器 device；三个能力（出生点/导航/姿势起步）模型侧全部可用，缺的都是上层编排。**

---

## 1. 测速详情：编码器 device 是生死线

真实服务路径（horizon60、10 步去噪、history 160、idle prompt）连续 13 窗：

| encoder device | 冷窗 | 热窗稳态 | 2s 预算下 | VRAM peak |
|---|---|---|---|---|
| `cuda:0`（**ardy_api_server.py 现状**） | 2.35s | **5.05s/窗** | RTF=2.52 ❌ 追不上 | **15.0 GiB** |
| `cpu`（教程 §3.3 原方案） | 0.76s | **0.17s/窗** | RTF=0.09 ✅ | 0.86 GiB |

- GPU 版为什么慢 30 倍：8B 编码器 bf16 实占 15GB > 12GB 显存，Windows WDDM 统一内存
  会"假装装下"（不报 OOM），但 denoiser 的每一次 kernel 都被 PCIe 搬运拖垮。
  `torch.cuda.max_memory_allocated()=15GiB` 是直接证据。
- 结论：**M0 = ardy_api_server.py:105 的 `LocalLLM2VecEncoder(device="cuda:0")`
  改回 `device="cpu"`**（一行，教程 §3.3 本来就写 12GB 卡必须 CPU）。改完真机
  Godot 端 adaptive 缓冲（`pace=adaptive`，TARGET_LEAD=15 帧）会恒满，现在的卡顿应消失。
- CPU 编码 2.1s/条，进程内 `_emb_cache` 已缓存 → 动作目录（§3）每条只付一次。
- 编码器装载：CPU 23s（本机实测，比教程 55s 快）；encoder CPU 占内存 ~16GB，注意与
  ollama 等大内存进程共存。
- GPU 上只剩 denoiser+tokenizer（0.86GB），与 YOLO(8769)/ASR(8768)/ollama 并发无压力。

---

## 2. 能力验证详情（全部为实测，非推断）

### A. 出生点/初始朝向 —— 原生支持 ✅

`autoregressive_step(..., init_global_translation=[[1,0,0.5]], init_first_heading_angle=[π/2])`
→ 首帧 root **精确**落在 (1.000, 0.993, 0.500)，heading cos/sin=(0.018, 1.000)（面朝 +X）。

- y 给 0 即可，模型自己站到 0.99m（无需手调根高）。
- **坑**：带约束（motion_mask 非空）时 init 的 y 必须 = 0（`ardy_model.py:31` 断言），
  高度由约束数据自带。
- 用途：任意会话起点 = 角色当前 Godot 位置（坐标系换算见 §5）。

### B. Root2D waypoint 导航 —— 方向可行，停车要上层 ✅/⚠️

`Root2DConstraintSet`（`ardy/constraints.py:32`，root_2d=[x,z] 世界系米）每窗注入：

- 实测：目标 (0, 0.5/1.0/1.5)，模型沿 +Z 稳定行走 ~1m/s，x 漂移 <0.7m —— **路径牵引有效**；
  但它路过目标点继续走（err 1.78→3.30→4.89m），单点 waypoint ≠ 停车点。
- 接口：`model.motion_rep.create_conditions_from_constraints_batched(lst, lengths, to_normalize=True, device)` → (observed_motion, motion_mask)。
- **工程坑（两处，都已踩过）**：
  1. 约束的 `frame_indices` 必须留在 **CPU**（FullBody 内部与 CPU `arange` 做 meshgrid）；
  2. history 段的 mask/observed 要清零（demo `generation.py:233-236` 惯例）。
- **到点即停的上层方案（导航控制器，服务端实现）**：
  1. 每窗把"目标点折算成下一窗窗尾 waypoint"；
  2. 每窗末检查模型 root 位置与目标距离，<0.35m 判到达；
  3. 到达后：停约束 + `prompt→idle` + **重开会话**（防止 walk 语义残留）。
  走直线即可（RoomScale 内无避障需求；卡住超时可让 LLM 汇报失败）。

### C. FullBody 姿势起步（坐→站）—— 打通 ✅

`FullBodyConstraintSet`（锁全身关节位置+root_2d+root_y+heading）实测：

1. 生成 "slowly sits down on a chair and stays seated" 4s → root_y 0.997→0.554（真坐下）；
2. 取末帧关节（posed_joints/global_rot_mats，30 骨）复制 3 份锁帧 0-2，
   init_global_translation=(x, **0**, z) + prompt "stands up from a chair" 新会话；
3. 起身窗 root_y：0.553（坐，锁住）→ 0.889 → 0.991（站直）——**自然起身，无跳变**。

- 任意姿势起步都走这条路：躺姿、床沿坐姿同理，只需姿势种子数据（§5）。
- 姿势帧来源：让 SOMA 自己生成（"sits down on the edge of the bed"）取末帧，
  离线跑一次存 `state/soma_pose_seeds.json`；以后也可从姿势编辑器 npz 取帧。

---

## 3. Control LLM 自选动作（M1，✅ 2026-11-01 已实施）

**原状**：`embodiment/actions.py` 的 `_motion_choreography()` 每 18~30s 从写死的
`MOTION_REPERTOIRE`（5 条英文 prompt）随机轮换；speak() 说话切 TALK_PROMPT、说完随机回池。
brain.py 虽有 motion 行为执行分支，但决策提示词里从未告诉 LLM 有这个行为。

**设计（拍板：不设动作目录，LLM 自由写 prompt）**：

1. **prompt 规则**：LLM 在决策 JSON 的 `{"action": "motion", "prompt": ...}` 里自己写
   英文动作描述，**必须以 "a cute girl" 作为主语**（如 "a cute girl waving hands"）——
   SOMA 训练数据的人称描述习惯，主语统一避免 LLM2Vec 编码分布外。服务端兜底：
   `actions._ensure_subject()` 检测非该主语开头自动补前缀。
2. **`ai_utils.build_control_prompt`**：perceives_ar 角色的决策提示词新增 motion 行为块
   （格式、a cute girl 主语+示例、"动作会一直保持直到下一次下发"、与 chat/expression 搭配
   的建议、静下来用 "a cute girl standing idle, ..."）。
3. **`embodiment/actions.py`**：
   - **编排池全删**（MOTION_REPERTOIRE / MOTION_SWITCH_SEC_* / _motion_choreography /
     start_background 的编排任务启动）；动作唯一来源 = control LLM。
   - 新增 `set_motion(prompt)`：主语兜底 → `ardy_motion.set_prompt` → 记住到
     `_motion_prompt`。
   - `speak()`：说话切 TALK_PROMPT 不变；**说完回到 LLM 最近点名的动作**（从未点名过
     回 IDLE_PROMPT），不再随机回池。
4. **brain.py motion 分支**改走 `actions.set_motion`（主语兜底统一在 actions 层）。
5. prompt 编码缓存：ardy_api_server 的 `_emb_cache` 进程内生效；LLM 自由 prompt 每条
   首次编码 ~2s（CPU），下一窗才生效所以不阻塞播放，但会造成动作切换的一次性延迟——
   常用动作语义重复率高，实际命中缓存即可。

**验收**：真机对 Plana 说"跳个舞"→ 决策 JSON 出 `{"action": "motion",
"prompt": "a cute girl dancing happily"}` → 下一窗起舞，动作保持到 LLM 换或让她 idle。

---

## 4. 导航：走到指定点（M2，✅ 2026-11-01 已实施，真机待验证）

**数据流（Godot 上报位姿 → Python 全权换算，ardy 只收局部偏移）**：

```
Godot receiver.gd _send_model_pose()（约 10Hz，与 _send_model_pos 同 timer）
    p=模型脚底（含 MotionAnchor 根位移）、fwd=前方地面单位向量（面朝+Z 约定）、
    user=ARKit 相机位置，全部 pose_tracker.godot_to_arkit_map 换算成 ARKit 系
  → server.py _forward_model_position 增 model_pose 分支
  → world_memory.on_model_pose() 缓存最新快照
      记录：record_waypoint(name) = 快照 to_room(marker 系) 存
            world.json rooms[<room>]["waypoints"][name] = {"pos":[x,y,z],"created"}
            （用户把模型拖到位后说"这里是门口" → LLM 出 waypoint 行为）
      使用：waypoint_arkit(name) = from_room 还原 ARKit 坐标
  → actions._go_to_run：delta·前向=dz、delta·(up×fwd)=dx（局部偏移）
  → ardy_motion.navigate(dx, dz)（HTTP 长轮询）
  → ardy_api_server /navigate 接管生成循环（service_loop 让位 REASON_NAV）
      每窗 Root2D 约束：waypoint=当前 root 朝目标 ≤0.9m 的窗尾点（帧索引 CPU、
      history 段 mask 清零、prompt 固定 walk）；每窗末 err<0.35m 判到达
  → 到达/超时(30s)/stop：恢复导航前 prompt + 重开会话，长轮询返回
    {"ok","reason","elapsed"} → events.push_nav_done → 大脑下一轮汇报
    （"我到门口啦" / "没走到，因为…"）
```

**行为出口**（brain.py 决策 JSON，提示词在 ai_utils.build_control_prompt 的
perceives_ar 块）：`{"action":"waypoint","name":"门口"}`（记录）、
`{"action":"go_to","target":"门口"|"user"}`（导航，后台任务防重入；
"user"=走到用户面前）。waypoints 列表经 world_memory.describe() 注入两侧提示词
（"[记住的位置]"段）。

**验证**：`_test_m2_smoke.py` 六项全过（marker↔ARKit round-trip、局部偏移四例、
events 队列、行为块、describe 注入、过期位姿拒绝）；服务级冒烟过（/navigate
参数门、nav 状态可见、/stop 中止唤醒长轮询返回 stopped）。**真机待验证**：
- 拖模型到门口 → 说"记住这里，这是门口" → 查 world.json waypoints 出现"门口"
- 说"走到门口" → 模型真实走过去停下 → LLM 汇报到达
- 说"到我面前来" → go_to("user") 走到用户跟前
- 已知边界：导航期间 ardy 的身体朝向变化不回写节点 basis（fwd 快照是发起时刻的
  节点朝向）；waypoint 牵引目标是"到达点"不含终点朝向，到位后身体朝向由模型定。

---

## 5. 姿势状态机：床/椅子联动原语（M3）

**目标**："从床上下来" = `lying → sitting(床沿) → standing → walk → idle` 的状态机，
每段转移都是 §2 已验证的原语组合。

1. **姿势种子库**（一次性离线生成，`state/soma_pose_seeds.json`）：
   每个姿势一条记录 `{name, root:[x,y,z], heading, joints_pos:[30,3], joints_rot:[30,3,3]}`。
   生成方式 = §2-C 流程离线跑（"lies on back on a bed" / "sits on the edge of a bed"
   / "stands still" 各生成 4~6s 取末帧）；来源也可以是姿势编辑器导出的 npz。
2. **新 API**（ardy_api_server）：`POST /pose_start {"seed": "sitting_bed",
   "prompt": "stands up and stretches", "dx":0, "dz":0}`：
   - FullBody 约束锁种子帧 0-2 + init_global_translation=(dx, 0, dz)（y 必须 0）+
     init_first_heading_angle；生成的动作就从该姿势开始；
   - 窗 1 结束后约束自动撤掉，纯 prompt 续写（起身/下床动作由 prompt 语义接管）。
3. **姿势状态跟踪**：embodiment 侧维护 `plana.pose ∈ {lying, sitting, standing, walking}`，
   转移成功后更新（LLM 提示词里带当前姿势，让它知道"现在躺着，要先起身"）。
4. **组合编排**（embodiment/actions 新任务函数，串行 await）：
   `stand_up_from_bed = pose_start(sitting_bed) → pose_start(standing, "stands up") → done`，
   失败任一步即上报 LLM。

**验收**：角色摆床上 → 指令"起床" → 坐起（床沿）→ 站到床边 → idle。

---

## 6. world.json 联动（M4，终局）

**坐标链**（谁换算什么，一次说清）：

```
world.json entities.pos   marker 系（YOLO 房间坐标，绝不存 Godot 坐标）
   │  Godot 端：marker 摆放 + ARKit↔marker 已有换算（world_memory.last_marker_transform /
   │  Godot 场景里 marker 与角色都在同一世界系）
   ▼
Godot 角色位姿（position + yaw，Godot 世界系）
   │  relay 下发时换算成"角色局部系偏移"：dx/dz = R(-yaw)·(target - pos)
   ▼
ardy_api_server /navigate /pose_start 收局部偏移（§2-A 已验证出生点即角色位姿）
```

- **实体的锚点语义**：world.json entity 只有中心点 pos；坐/躺需要"接触点"（床沿）。
  第一版在 motion_catalog/姿势种子旁配**实体类目偏移表**（`bed → 床沿 = pos + 朝向偏移`），
  后续可给 entity 加 `anchor` 字段（world_memory 写入时人工/Gemma 标）。
- **LLM 工具**（brain.py 决策 JSON 扩展，或工具调用）：
  `go_to(entity_id | "user")`、`sit_on(entity_id)`、`lie_on(entity_id)`、`stand_up`；
  relay 收到后查 world.json 拿 pos → 换算局部偏移 → 调 ardy API → 状态机跑完回报。
- **示例剧本（最终验收）**：用户对 Plana 说"从床上下来，到我面前来"→
  LLM 出 `stand_up` + `go_to("user")` → lying 种子起步 → 床沿坐 → 站起 →
  Root2D 走到用户面前 1m → 停 + idle + TALK_PROMPT 说话。
- 前置依赖：Godot 场景里 marker 系实体（床）已按 world.json 摆放且位置可信
  （`memory/world.json` 的 plana-room-marker-v1 已有 bed-1 实测条目）。

---

## 7. 实施顺序（每步独立可验证，前面都是后面的地基）

| 里程碑 | 内容 | 改动面 | 预估 |
|---|---|---|---|
| **M0** ✅ | 编码器 cuda:0→cpu（`ardy_api_server.py` 已改并冒烟通过：model ready）；真机确认动作流不再卡顿 | 1 行 | 完成 |
| **M1** ✅ | LLM 自由写 prompt（a cute girl 主语）+ set_motion + 提示词 motion 块 + 编排池删除（已实施，冒烟过） | actions.py、brain.py、ai_utils.py | 完成 |
| **M2** | `/navigate` + Root2D 每窗约束 + 到达判定/超时 + relay `navigate()` | ardy_api_server.py 为主 | 半天 |
| **M3** | 姿势种子库离线生成 + `/pose_start` + embodiment 姿势状态机 | 脚本 + ardy_api_server.py + actions.py | 半天 |
| **M4** | world.json 查询 + 坐标换算（relay/Godot）+ LLM 工具 go_to/sit_on/… | brain.py、relay、world_memory 只读 | 一天 |
| **M5** | 整合剧本真机验收："从床上下来走到我面前" | 无新代码，调参 | - |

## 8. 风险与已知坑（全部实测踩过/规避）

1. **WDDM 陷阱**：12GB 卡上任何 >10GB 的模型 `.to("cuda")` 不报错但性能崩塌
   （`max_memory_allocated` 可到 15GiB）。以后装大模型一律先算 bf16 字节数。
2. waypoint 单点不会停 → 到达判定必须在服务端闭环（§2-B），LLM 不负责精确停车。
3. 约束 `frame_indices` 留 CPU；带约束时 `init_global_translation` 的 y=0。
4. 帧数一律 4 的倍数（nfpt=4）；history 必须传归一化特征（服务现有代码已对）。
5. 滑脚：实时管线未接 `post_process_motion`（C++ 扩展，demo 只对视野段调）。
   真机观察，明显滑步再评估（会加 ~几十 ms/窗，余量足够）。
6. 到达后必须**重开会话**再回 idle：walk history 残留会让 idle 带残余步态。
7. 编码器 CPU 化后首次编码 ~2s/条：目录预热解决；用户临时自由 prompt 会有一次性卡顿
   （可接受，缓冲 0.5s+0.17s 生成足够跨过 2s 编码 —— 不，2s>缓冲，会掉一次帧；
   所以坚持"目录制"，禁 LLM 自由发挥 prompt）。
8. 姿势种子与模型骨架绑定（SOMASkeleton30 的 posed_joints/global_rot_mats），
   换模型版本需重新生成种子库。
9. 内存预算：encoder CPU 常驻 ~16GB + ollama/其他进程——32GB 机器实测可跑，
   但别再往同进程塞大件。

## 2026-11-01 下午：导航/注视两 bug 真根因（修正 §2-B 与上文头颈结论）

- **Root2D 约束为什么不生效**：SOMA config 是 `cfg_type: separated`，`autoregressive_step`
  的 `cfg_weight` 必须是 `(text, constraint)` 二元组；只传 `2.0` 时
  `ardy_model.denoising_step` 把 `w_cstr` 设成 0 ⇒ 所有 Root2D/FullBody 约束被完全忽略
  （模型每 2s 窗自然走 ~1.5m、不转向，nav 必然超时冲出小房间）。改传 (2.0,2.0) 后
  约束精确到 0.00~0.05m。
- **导航实现升级**：`_nav_path` 给新段逐帧 root 路径（1.2 m/s 直线到点后保持）+
  `global_root_heading=atan2(dx,dz)`；首窗也传约束；到达后按"第一次进入
  closest+0.05m"截断帧数，等客户端播完这批再切会话；累计路程
  > min(2.6, dist+0.5) 或第二窗 err 不降即停（overrun/no-progress）。
- **走完弹回摆放点**：根位移是会话局部偏移，ardy 新会话 root 归零 ⇒ 客户端把
  MotionAnchor 归零。现在客户端在新 motion_id / 断流重同步 / on_stop 时把偏移
  commit 进 `model_stage.model_position`；新增 `recenter_model` 命令 +
  LLM `recenter` 行为把角色拉回最后一次手动摆放的位置。
- **「拿下巴看人」**：`_diag_head_weights.gd` 实测 Face 网格 78% 蒙皮在
  **DEF-spine.006**，它挂在 `MCH-ROT-neck→neck→MCH-ROT-head→head` 下——脸跟
  **MCH 控制链**，不是上文误判的 DEF-spine.005。动作流写进 MCH-ROT-head 的生成
  头姿残留 + look 叠加 = 恒定下巴偏差（实测 68°）。修复：`HEAD_SYNC_BONES` 加
  **MCH-ROT-head**（含 ORG/DEF .004/.005），验证脚本 `_diag_face_look.gd`。
- 详见 memory `ardy-nav-look-fix.md`；回归测试 `_test_motion_commit.gd`。

**2026-11-01 16:4x 二轮真机补充**：①look 必须**全权拥有头颈**——receiver 在
`_setup_motion_client` 里按 `look_enabled` 同步 `set_head_look`，`process_motion`
在 `_look_owns_head` 时把动作驱动过的头颈骨每帧 `reset_bone_pose` 再交 look 写；
否则 Neck1 残留 ardy 前倾脖子，抬头时头插进身体（`_test_head_ownership.gd` 验证：
与无动作基线头颈链差 2.85°，脸 dot 1.000，Neck1 相对 rest <1°）。
②新会话不能从"最新帧−15"起播：那会跳过前 0.5s 位移，表现为"走过前几步瞬移"；
现在新会话从 `frames[0].t` 开播，只有同会话断流重同步才回退（`_test_motion_commit.gd` E）。
