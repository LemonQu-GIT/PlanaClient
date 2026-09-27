# ARDY 集成教程 —— 在 PlanaClient 里用 ARDY 驱动 Godot 角色

> 本文档是针对**本项目**（PlanaClient：PC 端 Python + Godot AR 手机端，角色为 scene.glb 的
> Rigify 骨架模型）写的 ARDY 上手与集成指南，不是上游 README 的翻译。
> 上游英文 README 见 [README.md](README.md)；本文聚焦三个问题：
>
> 1. ARDY 怎么调用来生成动作（CLI / Python 一次性 / 实时自回归）？
> 2. 生成的动作怎么套到 Godot 里的人物模型上（重定向 retarget）？
> 3. **要不要加 constraints？—— 结论：不需要在 Godot 侧加任何约束/IK；**
>    ARDY 的 "constraints" 是生成时可选的输入条件，纯文本驱动完全不用管它（详见 §7）。

---

## 0. TL;DR

- **用哪个模型**：`core`（ARDY-Core-RP-20FPS-Horizon40）。它是 27 关节的 Mixamo 风格人形骨架
  （cskel27），和我们的 Rigify 模型重定向最直接；G1 是宇树机器人骨架，SOMA 尚未发布权重。
- **输出是什么**：每帧 27 个关节的世界坐标 `posed_joints`、全局旋转 `global_rot_mats`、
  局部旋转 `local_rot_mats`、根（骨盆）位置 `root_positions`、脚接触 `foot_contacts`。
  单位米、Y 向上、面朝 +Z、20 FPS。
- **怎么上模型**：Python 侧把 cskel27 的旋转**重定向**到模型的 `DEF-*` 变形骨骼（一个
  逐骨 rest 偏移四元数即可解决两副骨架 rest 姿势不同的问题，§6 给了现成公式和代码），
  然后流式推给 Godot，用 `Skeleton3D.set_bone_pose_rotation()` 逐帧驱动——
  这和现有 `mmd_bone_api.gd` 直驱 DEF 骨是同一套路，**不需要 IK、不需要约束、
  不需要在 Blender 里加任何东西**。
- **推荐架构**：PC 端常驻 ARDY 进程（可并入 `ai_main.py` 的 asyncio 循环），文本 prompt
  变化时触发自回归生成，按 20 FPS 把「根位移 + 每骨四元数」经 WebSocket 推给 Godot，
  Godot 端缓冲 + 插值后写骨骼（§8）。数据量约 5 KB/s，链路毫无压力。
- **两个已知坑的处理**（2026-09-25 更新，实测已解决/有现成方案）：
  1. editable 安装指向 `E:\ardy`——仓库**已移回 `E:\ardy`**，`import ardy` 与 C++ 后处理
     扩展均验证可用（§3.1）；
  2. RTX 3060 12 GB 装不下 bf16 的 8B 文本编码器（约 14 GB）——用 **CPU 编码 + 本地文件
     装载**（`E:\ardy\local_encoder.py`，配合 F:\model 原版 Llama 与 F:\McGill-NLP 两个
     LoRA 适配器，§3.2/§3.3）。实测：编码器加载约 55 s（每进程一次）、编码每条 prompt
     约 4 s，生成端 60 帧仅 2.4 s——实时流式毫无压力。

---

## 1. ARDY 是什么：30 秒概念

ARDY 是 NVIDIA 的**自回归扩散**动作生成模型：输入一段文字（可叠加可选的运动学约束），
流式地产出人形骨架的动作帧。对我们重要的数字（core 模型，来自 HF 上的 config.yaml）：

| 概念 | 值 | 含义 |
|---|---|---|
| FPS | 20 | 输出动作帧率 |
| token | 4 帧 = 0.2 s | 模型内部最小时间单元；所有帧数参数必须是 4 的倍数 |
| 生成视野 gen_horizon_len | 40 帧 = 2 s | 每次自回归步生成 2 秒动作 |
| 扩散步数 num_base_steps | 10 | 每步去噪迭代上限，越少越快越糙 |
| 训练窗口 | 10 s = 200 帧 | history+future 总预算；超窗长生成必须裁剪 history（否则抖动） |
| 文本编码 | LLM2Vec（Llama-3-8B 底模）→ 1×4096 向量 | 唯一的"大件"，显存问题都出在它身上（§9） |
| checkpoint | HF `nvidia/ARDY-Core-*`，**不门控**，含 denoiser.safetensors + tokenizer.safetensors + stats | 首次调用自动下载；文本编码器模型**要门控授权**（§3.2） |

工作方式（两种入口，都在 `ardy/model/ardy_model.py`）：

- **一次性**：`model(texts, num_frames, ...)` 内部自动循环自回归步直到凑满 num_frames，
  返回整段归一化特征序列。`scripts/generate.py` 就是这么用的。
- **实时**：`model.autoregressive_step(...)` 生成接下来的 2 秒（40 帧），把上次输出的
  归一化特征作为 history 传回，就能无限续下去；播放侧趁剩余帧没播完时提前触发下一步
  （interactive demo 的 replan 机制，§5.3）。

输出经 `model.motion_rep.inverse(motion, is_normalized=True)` 解码成上面说的关节
位置/旋转字典。

---

## 2. 模型选型：为什么是 core

| 模型 | 骨架 | 关节数 | 适合场景 | 对我们的适配 |
|---|---|---|---|---|
| **core** | cskel27 | 27 | 真人形（Mixamo 命名风格） | ✅ 骨名几乎一一对应 Rigify DEF 骨 |
| g1 | g1skel34 | 34 | 宇树 G1 机器人（本体控制） | ❌ 机器人骨架、无头/脊柱段 |
| soma | somaskel30/77 | 30/77 | 高精度人体（含手指） | ⚠️ 权重"coming soon"，暂不可用 |

core 的 27 关节（`ardy/skeleton/definitions.py::CoreSkeleton27`，顺序即索引）：

```
Hips(根)
├ Spine → Spine1 → Spine2 → Spine3 → Neck → Head
│   Spine3 ├ RightShoulder → RightArm → RightForeArm → RightHand → RightHandEnd
│   │                        └ RightHandThumb1
│   │        └ LeftShoulder → LeftArm → LeftForeArm → LeftHand → LeftHandEnd
│   │                          └ LeftHandThumb1
├ RightUpLeg → RightLeg → RightFoot → RightToeBase
└ LeftUpLeg  → LeftLeg  → LeftFoot  → LeftToeBase
```

它的 T-pose（`ardy/assets/skeletons/cskel27/joints.p`，实测值，单位米，根在原点）：

- 双臂水平伸直（标准 T-pose），肩高 y≈0.526，指尖距离中线约 0.79；
- 髋 y=0，脚踝 y≈-0.896，脚尖 y≈-0.954，头顶 y≈0.73 → **总身高约 1.68 m**；
- 坐标系：**Y 向上，面朝 +Z，+X 是角色的左侧**（LeftShoulder 在 +X）。

> 骨长信息都在这套 T-pose 坐标里（父子关节坐标相减即骨向量）；旋转的 rest 全部是单位阵
> （该骨架没有 `standard_t_pose_global_offsets_rots.p`），这一点让重定向公式特别简单（§6.3）。

---

## 3. 环境准备（含本次实测发现的坑）

### 3.1 【已解决】仓库位置与 editable 安装

历史情况：editable 安装的 finder 指向 `E:\ardy`，期间仓库一度搬到 `E:\PlanaClient\ardy`
导致 `import ardy` 失败。**2026-09-25 仓库已移回 `E:\ardy`，路径重新对上**，实测：

- `import ardy, ardy.model` ✅
- `import motion_correction`（C++ 后处理扩展）✅

以后若再移动仓库，用 `pip install -e .` 在新位置重装一次即可；同时注意 cwd 陷阱：
在任何包含名为 `ardy` 子目录的路径下跑 Python，本地目录可能以命名空间包形式抢在
真包之前（`ardy.model` 会不存在）。

### 3.2 HuggingFace：checkpoint 免门控；文本编码器已改为纯本地文件装载

- **ARDY 权重**（`nvidia/ARDY-Core-RP-20FPS-Horizon40`）：**gated=False**，已缓存在
  本机 HF 缓存（`E:\huggingface\hub\models--nvidia--ARDY-Core-RP-20FPS-Horizon40`），
  配 `HF_HUB_OFFLINE=1` 可完全离线。若需重下：直连 huggingface.co 超时，
  设 `HF_ENDPOINT=https://hf-mirror.com` 走镜像。
- **文本编码器 = 本地三件套，已跑通，无需 token / 无需联网**：
  - 完整权重：`F:\model`（meta-llama/Meta-Llama-3-8B-Instruct 原版，约 16 GB，
    ModelScope 下载的那份正好可用）；
  - 适配器 A：`F:\McGill-NLP\LLM2Vec-Meta-Llama-3-8B-Instruct-mntp`（MNTP LoRA，
    其中 `adapter_config.json` 的 `base_model_name_or_path` 已改为 `F:/model`）；
  - 适配器 B：`F:\McGill-NLP\LLM2Vec-Meta-Llama-3-8B-Instruct-mntp-supervised`
    （监督微调 LoRA）。
  装载用 **`E:\ardy\local_encoder.py`**（见 §5.1）——它按 LLM2Vec 官方配方手动组装
  （原版权重 → 挂 MNTP LoRA 并 merge → 挂 supervised LoRA），并把
  `config._name_or_path` 改回 `meta-llama/Meta-Llama-3-8B-Instruct`
  （`encode()` 靠这个字符串选择 Llama-3 聊天模板，本地加载会丢掉它）。
  > **为什么不用 ardy 内置的加载路径**：`LLM2VecEncoder` → `LLM2Vec.from_pretrained`
  > 直接把"适配器仓库"当 base 喂给 transformers 5.8.1，会报
  > `no file named model.safetensors`（transformers 不会自动把适配器目录解析成
  > base+LoRA）——也就是说 `scripts/run_text_encoder_server.py` 与内置 preset 在
  > Llama-3 适配器布局下都跑不通，必须走 local_encoder.py 这条手动组装路线。

### 3.3 硬件现状与显存预算（RTX 3060 12 GB，含实测数字）

实测 pro 环境：`torch 2.10.0+cu126`，CUDA 可用，GPU 为 RTX 3060（12 GB）。
2026-09-25 端到端实测（`E:\ardy\local_encoder.py` + core40）：

| 环节 | 实测耗时 | 备注 |
|---|---|---|
| 文本编码器装载（CPU, bf16） | ~55 s | 每进程一次；8B 权重占内存约 16 GB |
| 单条 prompt 编码（CPU） | ~4 s | 结果可缓存，预设库可离线算好 |
| 动作模型装载（GPU） | ~3 s | denoiser+tokenizer 很小 |
| 生成 60 帧（3 s 动作，2 个自回归窗 × 10 步） | **2.4 s** | 远低于 2 s/窗的实时预算 ✅ |

- **文本编码器 8B bf16 约 14 GB 显存，12 GB 卡装不下 → 编码器放 CPU**（上面数字即
  CPU 成绩）。三个出路：
  1. **进程内 CPU 编码 + 缓存（当前方案）**：`LocalLLM2VecEncoder(device="cpu")`，
     预设动作库的 embedding 用磁盘缓存离线算好，运行时零编码开销；
  2. 独占显存模式下不加载编码器：`load_model(..., text_encoder=False)`，
     然后把现成的 4096 维 embedding 直接喂给模型（`text_feat=` 参数）；
  3. 如果以后换 ≥16 GB 的卡，才可以默认 `cuda/bfloat16` 进程内编码。

### 3.4 运行时环境变量速查

| 变量 | 作用 |
|---|---|
| `HF_ENDPOINT=https://hf-mirror.com` | 模型/编码器下载走镜像 |
| `CHECKPOINTS_DIR=/path/to/ckpt_root` | 从本地目录读模型（目录下放 `ARDY-Core-.../` 文件夹），不联网 |
| `TEXT_ENCODER_MODE=auto/api/local` | 编码器走服务/强制本地；auto 先探 9550 端口 |
| `TEXT_ENCODER_URL=http://127.0.0.1:9550/` | 编码服务地址 |

---

## 4. 调用方式 A：命令行（最快验证）

```bash
cd /e/PlanaClient/ardy
export HF_ENDPOINT=https://hf-mirror.com

# 最简单：默认 core 模型，5 秒动作 → outputs/output.npz
C:/Users/lemon/.conda/envs/pro/python.exe scripts/generate.py "A person waves happily."

# 指定时长/种子/文件名（→ outputs/jump.npz）
C:/Users/lemon/.conda/envs/pro/python.exe scripts/generate.py "A person jumps." \
    --model core --duration 8.0 --seed 0 --output jump

# 4 个候选样本 → outputs/waves/waves_00.npz ...
C:/Users/lemon/.conda/envs/pro/python.exe scripts/generate.py "A person waves." \
    --num_samples 4 --output waves
```

常用 flag：`--model core|g1|core8|g152|完整文件夹名`（`core` = core40，即 2 s 视野版；
`core8` 是 0.4 s 快响应版）、`--duration`、`--seed`、`--diffusion_steps`（≤10）、
`--no-postprocess`、`--output`、`--history_frames`（默认 160，见 §5.3）。

浏览器里回看结果（viser 视图，可播放/拖时间轴）：

```bash
C:/Users/lemon/.conda/envs/pro/python.exe scripts/visualize.py outputs/jump.npz
# 打开 http://localhost:2334
```

> **第一次跑建议先到这一步为止**：能出一个能看的 npz，说明安装、下载、CUDA 全通了。

---

## 5. 调用方式 B/C：Python API

### 5.1 一次性生成整段动作（等价于 generate.py 的核心）

```python
import torch
from ardy.model import load_model
from ardy.motion_rep.tools import length_to_mask
from ardy.tools import seed_everything, to_numpy

device = "cuda:0"
model = load_model("core", device=device)   # 首次自动下载；可传 checkpoints_dir=
fps = model.motion_rep.fps                  # 20.0

duration_s = 5.0
num_frames = int(duration_s * fps)          # 100；必须是 num_frames_per_token=4 的倍数

seed_everything(0)                          # 可复现
texts = ["A girl waves her hand cheerfully."]   # batch 里放多条可一次出多份

with torch.no_grad():
    motion = model(
        texts,
        num_frames,
        num_denoising_steps=10,                       # ≤ num_base_steps(10)
        pad_mask=length_to_mask(torch.tensor([num_frames], device=device)),
        first_heading_angle=torch.zeros(len(texts), device=device),  # 初始朝向：面朝 +Z
        motion_mask=None,                             # 无约束（§7）
        observed_motion=None,
        cfg_weight=2.0,                               # 文本引导强度；(文本, 约束) 二元组也可
        crop_history_length=160,                      # 10s 窗口预算下的默认 history 裁剪
    )
    out = model.motion_rep.inverse(motion, is_normalized=True)   # 解码成关节

out = to_numpy(out)   # 见 §6.1 的字段表；batch 维 B=1
```

要离线复用文本向量（推荐，配合 §3.3 的方案 2），用本地编码器装载器：

```python
from local_encoder import LocalLLM2VecEncoder      # E:\ardy\local_encoder.py
enc = LocalLLM2VecEncoder(device="cpu")            # 装载约 55 s，每进程一次
feat, lens = enc(["A girl waves her hand cheerfully."])   # feat: [B, 1, 4096]
mask = torch.tensor([lens], device=model.device) > 0
# 之后 model(..., texts=None, text_feat=feat.to(model.device), text_pad_mask=mask)
# 或 load_model("core", device=device, text_encoder=False) 省显存
```

完整可运行示例见 `E:\ardy\outputs\smoke_local.npz` 对应的验证脚本（local_encoder.py
的 `__main__` 与本文 §11 的冒烟步骤）；文本编码器与动作模型的组装方式：

```python
from ardy.model import load_model
from local_encoder import LocalLLM2VecEncoder

enc = LocalLLM2VecEncoder(device="cpu")            # 编码器在 CPU（12 GB 卡装不下 GPU 版）
model = load_model("core", device="cuda:0", text_encoder=enc)
```

### 5.2 输出数据格式（`inverse()` 的返回 / npz 内容）

`generate.py` 存的 `.npz` = 下表全部字段 + `fps`（标量 20.0）+ `text`（prompt 字符串）。
下表以 batch=1、T 帧计（npz 里已去掉 batch 维）：

| 键 | 形状 | 含义 |
|---|---|---|
| `posed_joints` | [T, 27, 3] | 世界空间关节坐标（米）。可视化/对位检查用 |
| `global_rot_mats` | [T, 27, 3, 3] | **全局**旋转矩阵（T-pose 时全单位阵）。**重定向主要用它** |
| `local_rot_mats` | [T, 27, 3, 3] | 相对父骨的局部旋转。备用 |
| `root_positions` | [T, 3] | 根（Hips/骨盆）世界坐标。站立时 y≈0.954（骨盆离地高度） |
| `foot_contacts` | [T, 4] bool | 脚接触地面，顺序 **[左脚掌, 左脚尖, 右脚掌, 右脚尖]** |
| `global_root_heading` | [T, 2] | 根朝向 [cosθ, sinθ]，θ 是绕 Y 的偏航角 |
| `smooth_root_pos` | [T, 3] | 同 root_positions（平滑通道，core 上两者一致） |

坐标系约定（再强调一遍，写协议/对位时全靠它）：
**单位米；+Y 上；面朝 +Z；+X 角色左侧；世界原点在脚下地面。**

### 5.3 实时自回归（对接 AI 主循环的正确姿势）

参考实现：`scripts/interactive_demo/generation.py::GenerationMixin._generate_step`。
自己实现时的最小骨架：

```python
# Python 侧：一个循环 = "生成 2s → 播放消耗 → 剩余不足时再生成 2s"
HORIZON = 40            # gen_horizon_len：每步固定新生成 40 帧（返回值里也恒是这么多）
HISTORY = 160           # 默认 history 裁剪长度（(200-40)//4*4）；越小对新 prompt 反应越快

motion_tensor = None    # 归一化特征缓冲 [1, t, D]，D = model.motion_rep.motion_rep_dim(core=330)

def generate_step(prompt_feat):
    """返回新生成的 40 帧（已解码为关节）；motion_tensor 里留着归一化特征供下一步续写。"""
    global motion_tensor
    pad_mask = torch.ones_like(prompt_feat[..., 0], dtype=torch.bool)
    if motion_tensor is None:
        # 从零开始：指定出生点/初始朝向；num_frames=视窗总长（这里没有 history）
        samples = model.autoregressive_step(
            num_frames=HORIZON,
            num_denoising_steps=10,
            motion_mask=None, observed_motion=None,
            text_feat=prompt_feat, text_pad_mask=pad_mask,
            init_history_sequence=None,
            init_global_translation=torch.zeros(1, 3, device=device),   # 出生点
            init_first_heading_angle=torch.zeros(1, device=device),     # 面朝 +Z
        )
        motion_tensor = samples
        new = samples                                   # 40 帧，全是新的
    else:
        # 有 history：num_frames = history + horizon（模型可见窗口），返回值前 HISTORY 帧是回显
        samples = model.autoregressive_step(
            num_frames=HISTORY + HORIZON,
            num_denoising_steps=10,
            motion_mask=None, observed_motion=None,
            text_feat=prompt_feat, text_pad_mask=pad_mask,
            init_history_sequence=motion_tensor[:, -HISTORY:],          # ★ 接着上次生成
        )
        motion_tensor = torch.cat([motion_tensor, samples[:, HISTORY:]], dim=1)
        new = samples[:, HISTORY:]                      # 新的 40 帧
        # 缓冲无限增长时，可裁掉前端：motion_tensor = motion_tensor[:, -200:]
    return model.motion_rep.inverse(model.motion_rep.unnormalize(new), is_normalized=False)
```

节奏控制（照抄 demo 的设计）：

- 播放时钟以 20 FPS 消费帧；**当"已生成未播放"的帧数低于阈值（如 8 帧 = 0.4 s）时触发
  下一次 `autoregressive_step`**。要求单步生成耗时 < 视野时长 2 s，否则会追不上播放。
- `history` 必须传**归一化特征张量**（上面代码里的 `motion_tensor`），不是解码后的关节——
  `_encode_init_history` 吃的就是模型自己的特征空间。
- 切 prompt = 换 `text_feat`，下一次 replan 自动生效；想立即生效就主动触发一步。
- `HISTORY` 越大语义连贯性越好但反应越慢；demo 里history/replan buffer 都是可调 GUI 参数，
  拿不准就用默认值。
- core8（Horizon8 版）视野只有 0.4 s、响应极快，但长语义稳定性差；做"边说边动"的
  低延迟反应可以试，主动作用 core40。

---

## 6. 重定向到 Godot 模型（本章是核心）

### 6.1 目标模型现状（本项目实测）

- `scene.glb`：Blender Rigify 骨架导出，908 根骨。**glTF 不携带 Blender 约束/IK**，
  所以只有 `DEF-*` 蒙皮骨（和部分 MCH 机构骨）转了才会带动网格——
  这正是 `godot_ar/mmd_bone_api.gd` 直接驱动 DEF 骨的原因；ARDY 方案沿用同一原则。
- 模型由 `model_stage.gd` 等比缩放到身高 1.38 m（`auto_fit_height`，scale≈0.4，
  精确值运行时以 `model_stage.model_scale` 为准），面朝 **+Z**，原点在脚底。
- 可驱动的身体变形骨（实测存在的全名）：
  `DEF-spine`、`DEF-spine.001` ~ `DEF-spine.006`、
  `DEF-shoulder.L/R`、`DEF-upper_arm.L/R`、`DEF-forearm.L/R`、`DEF-hand.L/R`、
  `DEF-thigh.L/R`、`DEF-shin.L/R`、`DEF-foot.L/R`、`DEF-toe.L/R`、
  `DEF-pelvis.L/R`（臀）。
  手指 `DEF-f_*.0x.*`、脸、头发等由现有系统管（表情/弹簧骨），ARDY 不管。
- Godot 4 的骨骼语义（已由现有代码在真机验证）：`set_bone_pose_rotation()` 写的是
  **绝对局部旋转**（未写时等于 rest），FK 链为 `全局 = 父全局 × 局部`。
  `mmd_bone_api.gd::set_bone_rotation(name, rot)` 里 `pose = rest × rot` 的写法等价于
  "在 rest 上叠 delta"，两种写法都可以，本文用绝对式。

### 6.2 骨名映射表（cskel27 → 本模型 DEF 骨）

| cskel27 | 本模型骨骼 | 备注 |
|---|---|---|
| Hips | **根位移 → 模型节点**；旋转 → 见下 | 根不做骨旋转（§6.4） |
| Spine | `DEF-spine` | |
| Spine1 | `DEF-spine.001` | |
| Spine2 | `DEF-spine.002` | |
| Spine3 | `DEF-spine.003` | 胸/肩附着段 |
| Neck | `DEF-spine.004` | 该模型的"颈"在 spine 链里（`mmd_bone_api.gd` 的 HEAD_SYNC_BONES 可证） |
| Head | `DEF-spine.005` | 头骨；`DEF-spine.006` 若是头顶装饰可让其随动或保持 rest，需视觉校准 |
| Shoulder.L/R | `DEF-shoulder.L/R` | |
| Arm.L/R | `DEF-upper_arm.L/R` | |
| ForeArm.L/R | `DEF-forearm.L/R` | |
| Hand.L/R | `DEF-hand.L/R` | |
| UpLeg.L/R | `DEF-thigh.L/R` | |
| Leg.L/R | `DEF-shin.L/R` | |
| Foot.L/R | `DEF-foot.L/R` | |
| ToeBase.L/R | `DEF-toe.L/R` | |

> 两处需要**视觉校准**：① Neck/Head 在 spine.004/005/006 之间的具体划分
> （打印 `get_bone_global_rest(idx).origin` 看高度即可判断谁在脖子谁在头）；
> ② 该模型 rest 是 T-pose 还是 A-pose、双臂角度多少——**这不影响公式正确性**
> （rest 差异被 §6.3 的偏移项吸收），只影响最终视觉是否自然。

### 6.3 重定向公式（两行数学 + 为什么这么简单）

设源骨 `b`（cskel27）在帧 t 的**全局**旋转为 `G_S(b)`（就是 `global_rot_mats[t, idx_b]`），
目标骨在 Godot 里的 **rest 全局旋转**为 `R_T(b)`（`get_bone_global_rest(idx).basis`）。
定义每骨一个**常量** rest 偏移四元数：

```
Δ(b) = G_S_rest(b)⁻¹ · R_T(b)
```

cskel27 的 rest 全局旋转 `G_S_rest` 全是单位阵（§2），所以直接就是：

```
Δ(b) = R_T(b)                    # 每根骨启动时算一次
G_T(b) = G_S(b) · Δ(b)           # 目标全局旋转（模型空间）
L_T(b) = G_T(parent)⁻¹ · G_T(b)  # 目标局部旋转 → set_bone_pose_rotation
```

原理：给源动画的每个全局旋转右乘一个 rest 差异偏移，使得"源 T-pose"映射到
"目标 rest 姿势"；再对目标链做一次普通的父子相除得到局部旋转。推导对整条链
归纳即可验证（父链结果与逐骨一致），这是标准的全局-偏移重定向法。

> **⚠️ 前提：两边 rest 必须是同一解剖姿势。** 本模型 rest 是 A-pose（臂下垂 41.9°，
> `_audit_retarget.gd` 审计实测），cskel27 是 T-pose——不满足时源"从 T-pose 放下手臂"
> 的 ~90° 旋转会叠加到已下垂的臂上（手别到身后的"翅膀手"）。修复：臂链
> （upper_arm/forearm/hand）的偏移多乘一个最短弧 R_swing（rest 臂方向 → T-pose 臂
> 方向，由 rest 位置自动算出），即 `G_T = G_S · R_swing · R_T`，已实现在
> `ardy_motion_client.gd` 的 `ARM_TPOSE_FIX`。脊柱骨向量方向的差异（分段不同）不参与
> 旋转数学，无需补偿；**不需要去 Blender 手动摆 rest**。

Python 端实现（向量化思路，单帧几十微秒级）：

```python
import numpy as np
from scipy.spatial.transform import Rotation as R

BONE_MAP = {  # cskel27 -> Godot DEF 骨
    "Spine": "DEF-spine",   "Spine1": "DEF-spine.001", "Spine2": "DEF-spine.002",
    "Spine3": "DEF-spine.003", "Neck": "DEF-spine.004", "Head": "DEF-spine.005",
    "LeftShoulder": "DEF-shoulder.L",  "RightShoulder": "DEF-shoulder.R",
    "LeftArm": "DEF-upper_arm.L",      "RightArm": "DEF-upper_arm.R",
    "LeftForeArm": "DEF-forearm.L",    "RightForeArm": "DEF-forearm.R",
    "LeftHand": "DEF-hand.L",          "RightHand": "DEF-hand.R",
    "LeftUpLeg": "DEF-thigh.L",        "RightUpLeg": "DEF-thigh.R",
    "LeftLeg": "DEF-shin.L",           "RightLeg": "DEF-shin.R",
    "LeftFoot": "DEF-foot.L",          "RightFoot": "DEF-foot.R",
    "LeftToeBase": "DEF-toe.L",        "RightToeBase": "DEF-toe.R",
}
# src_idx: cskel27 名 -> 索引（见 definitions.py 顺序）；godot_rest: 骨名 -> R_T 四元数
# godot_parent: 骨名 -> 父 DEF 骨名（根映射骨的父记 None）
# delta[b] = quat(godot_rest[b]);  G_T[b] = quat_mul(quat(src_global[t, src_idx[b]]), delta[b])
# L_T[b]  = quat_mul(quat_inv(G_T[parent[b]]), G_T[b])

def retarget_frame(src_global_T):        # [27,3,3] 一帧
    out = {}
    for name, gname in BONE_MAP.items():
        g = (R.from_matrix(src_global_T[src_idx[name]]) * R.from_matrix(delta[gname]))
        out[gname] = g
    local = {}
    for name, gname in BONE_MAP.items():
        p = parent_map[gname]
        loc = out[gname] * (out[p].inv() if p else R.identity())
        local[gname] = loc.as_quat().tolist()   # [x,y,z,w] 传给 Godot
    return local
```

**单位测试（强烈建议写）**：把一帧 T-pose（`global_rot_mats` 全单位阵）喂进去，
Godot 里所有映射骨应精确回到 rest 姿势（`L_T = G_T(parent)⁻¹·G_T = R_T(parent)⁻¹·R_T`
= Godot 的 rest 局部旋转）。这一步过了，公式和映射表就都对了一半。

### 6.4 根运动（Hips）：位置上节点、旋转给哪？

- **位置**：不要写任何骨的 position。用 `root_positions` 驱动模型节点：

  ```
  node.position.xz = model_scale * root_positions[t].xz
  node.position.y  = model_scale * (root_positions[t].y − 0.9544) + MODEL_GROUND_OFFSET
  ```

  `0.9544` = cskel27 骨盆到脚尖的长度（`-neutral_joints[ToeBase].y`，§2），
  减掉它 = "站直时节点 y 归零（脚底贴地），下蹲/跳跃时自然升降"。若只想让 AR 小人
  原地做表情动作，可以只用 y 差值、x/z 置零，或干脆锁 x/z 只留朝向。
- **旋转**：Hips 的全局旋转 `G_S(Hips)` 包含整个身体的偏航/侧倾。推荐先只把
  **偏航分量**（可用 `global_root_heading` 反正弦得到 θ）加到模型节点的 yaw 上；
  骨盆的 roll/pitch 初期忽略（影响很小）。如果之后想要完整的骨盆运动，
  把 Hips 当作一个映射骨（父=模型节点，即 G_T(Hips) 直接赋给某根盆骨）——
  但该模型盆骨区（DEF-pelvis.L/R 是左右两瓣）没有单一骨盆变形骨，
  建议第一版不做，看效果再说。
- **朝向对齐**：ardy 与本模型的约定一致（都面朝 +Z、+X 左侧、Y 上），
  理论上无镜像。上模型前用一帧数据目检一下：生成的"抬左手"，模型抬的必须是左手
  （左手在 +X）。若发现镜像，在 delta 里给 `R_T` 左乘一个 180° 绕 Y 旋转即可修正。

### 6.5 手指、表情、头发、裙子的分工

- cskel27 手上只有 `Hand` + `HandEnd` + `HandThumb1`，**没有可用的手指动画**——
  手指保持 rest，或按情绪用现有 `MMDBoneAPI.set_finger_curl()` 叠加（如说话时轻握）。
- 表情/口型继续走现有 control 通道（`set_expression`），与身体动作完全正交；
  头部 look-at（`look_at_point`）与动作里的 Head 旋转会打架，**同帧只留一个来源**：
  要么动作驱动头（look 关掉），要么 look 只在 idle 时启用。
- 头发/裙子弹簧骨（spring_bones.gd / skirt_cloth.gd）是 SkeletonModifier，
  在 pose 写入之后解算，与流式驱动天然兼容，不用改。

### 6.6 20 FPS → 渲染帧率：Godot 端插值

Godot 收到的是 20 FPS 的关键帧流，渲染通常 60/90 FPS。标准做法（demo 的
playback 也是这个思路，只是它 1:1 播放）：

```gdscript
# motion_stream.gd 骨架
var _queue: Array = []           # 每项 {t: float, root: Vector3, yaw: float, bones: Dictionary}
var _play_time := 0.0

func _process(delta: float) -> void:
    _play_time += delta
    # 找到 _play_time 前后两帧
    while _queue.size() >= 2 and _queue[1].t <= _play_time:
        _queue.pop_front()
    if _queue.size() < 2:
        return                    # 缓冲不足：保持上一姿势（或触发 Python 补帧信号）
    var a := _queue[0]; var b := _queue[1]
    var alpha := clampf((_play_time - a.t) / (b.t - a.t), 0.0, 1.0)
    for bone in a.bones:
        var q := a.bones[bone].slerp(b.bones[bone], alpha).normalized()
        skeleton.set_bone_pose_rotation(skeleton.find_bone(bone), q)
    # root: a.root.lerp(b.root, alpha)，yaw 用 lerp_angle
```

四元数 `slerp` 对 0.05 s 间隔的相邻帧完全够平滑；根位移线性插值即可。
**缓冲策略**：攒 3~5 帧（0.2 s）再开始播，容忍网络/生成抖动；队列低于阈值时
通过 WebSocket 通知 Python 端触发 replan（§5.3 的低水位机制）。

---

## 7. Constraints 详解：你问的"要不要加"，答案在这里

**先回答：不需要。** 这个词在两边的含义要分开：

### 7.1 Godot / Blender 侧的"约束" —— 不需要加

- **Blender 侧**：不需要为 ARDY 添加任何约束。glTF 导出本来就会丢掉 Blender 约束与
  IK，而我们采用的是"Python 算好每根 DEF 骨的绝对局部旋转 → Godot 直接写 pose"的
  方案，约束/IK 在这条管线里没有角色。**也不需要重新导出模型**。
- **Godot 侧**：不需要 `SkeletonIK3D`、LookAt、SkeletonModifier 之类的约束节点。
  ARDY 输出的已经是解算完毕的全身旋转（它内部就是用端点约束训练/修正的），
  我们只做"抄姿势"。唯一可叠加的是现有的 look-at 头部注视（§6.5 的互斥提醒）。
- 脚不贴地/滑步的问题**不在 Godot 解决**，在 Python 侧用后处理解决（§7.4）。

### 7.2 ARDY 的 "kinematic constraints" —— 生成器的可选输入

ARDY 论文/README 里的 constraints 指**生成时喂给模型的条件**（不是输出端的限制）：
根轨迹/路径点（waypoint）、全身关键帧、手脚端点位置/朝向。代码里体现为
`model.motion_rep.create_conditions_from_constraints_batched(constraint_lst, ...)`
产出的 `motion_mask`（哪些通道被观测）+ `observed_motion`（观测值），传给
`model(...)` 或 `autoregressive_step(...)`。约束类在 `ardy/constraints.py`：

- `Root2DConstraintSet`：根 XZ 轨迹/waypoint（做"走到桌子边"用）；
- `FullBodyConstraintSet`：整帧全身锁定（做精准关键帧）；
- `EndEffectorConstraintSet`（及 Left/RightHand/Foot 子类）：手脚端点位置/朝向。

### 7.3 决策表：什么时候需要它

| 需求 | 做法 |
|---|---|
| 文本说了算（挥手/跳舞/走路） | **不用约束**，`motion_mask=None, observed_motion=None` |
| 让角色走到/面向某点 | `Root2DConstraintSet` 在未来帧上给 XZ 采样点 |
| 卡点做某个固定姿势 | `FullBodyConstraintSet` 锁若干帧 |
| 精确的手/脚落点 | EndEffector 约束 |
| 约束数据从哪来 | demo 从 Bones SEED 数据集采样；我们自己造则按 constraints.py 的字段构造，`save_constraints_lst/load_constraints_lst` 可存取 |

**建议**：第一版完全不用约束；等产品要"边走位边说话"时再引入 Root2D。

### 7.4 后处理（可选，解决滑脚）

`ardy/postprocess.py::post_process_motion(local_rot_mats, root_positions,
foot_contacts, skeleton, constraint_lst=None)` 用 C++ 扩展 `motion_correction`
减小脚滑、提高约束符合度。`generate.py` 默认开启（G1 除外）；实时管线里 demo
也只对生成视野段调用。若扩展没编译成功或嫌慢，`--no-postprocess` 跳过。
参数 `contact_threshold`/`root_margin` 有默认值，一般不动。

---

## 8. 集成架构：三种方案与推荐

### 方案 A：离线烘焙动作库（最稳，先做这个验证全链路）

`generate.py` 批量生成预设动作（待机、挥手、点头、跳舞…）→ Python 侧重定向成
"每骨四元数序列" → 烘成 Godot `Animation` 资源（`.tres`：每骨一条
`TYPE_ROTATION_3D_Quaternion` 轨道 + 根位移轨道）→ 运行时 `AnimationPlayer` 播放，
现有表情/口型系统照常叠加。
优点：零运行时显存、零延迟、可人工筛选掉抽帧；缺点：动作固定、不会响应文本。
适合作为兜底动作库，也适合做 §6.3 单元测试的素材。

> 烘焙也可以不走 Animation 资源：把 npz 帧直接塞进一个 GDScript 数组/二进制文件，
> 用 §6.6 的插值循环播放——同一套运行时代码既吃实时流也吃离线文件，推荐这样统一。

### 方案 B：实时流式（✅ 2026-09-25 已按此方案落地并测通）

```
relay/ardy_motion.py（server.py 进程内，asyncio + to_thread）
  ├─ 后台线程加载本地编码器(CPU) + core 模型(GPU)，~55s 就绪
  ├─ 自回归循环：每窗 40 帧（2s），按墙钟 2s/窗 对齐节奏（开环节拍器）
  ├─ prompt 切换即时生效于下一窗（动作自然过渡，不重启会话）
  └─ 每窗一条 JSON 经 /control 广播：27 关节全局四元数(wxyz→xyzw) + 根位移
                                     ▼
godot_ar/ardy_motion_client.gd（receiver.gd 的 _physics_process 驱动）
  ├─ 缓冲 + 20FPS→物理帧率插值（slerp/lerp，§6.6）
  ├─ 重定向：G_T(b)=G_S(b)·R_T(b)，pose(b)=anchor⁻¹·G_T(b)
  │   （anchor=父骨本帧全局（已映射）或 rest 全局（未映射祖先）——§6.3 公式的
  │     动态锚点版；rest 时精确回 rest；全部在 Godot 端算，无握手协议）
  ├─ 根位移 → 链顶骨（Spine/UpLeg×2）set_bone_pose_position，不碰节点变换
  └─ active 标志：动作接管头颈时 receiver 自动停用 look_at（眼球/表情不受影响）
```

- 传输：复用 `/control` 总线，`type: "set_motion_frames"`（每窗 41KB JSON）+
  `type: "motion_stop"`。帧号全会话连续，断流超 1s 自动判停、大空洞自动重同步。
- 说话协同：`_speak_once` 说话前 `set_prompt(TALK_PROMPT)`、说完回 `IDLE_PROMPT`。
- 已验证：Godot headless 单测（rest 恒等 / 已知旋转不变量 / 根位移 / 停流保护）
  全过；假 Godot 客户端全链路 3 窗连续 40 帧且间隔精确 2s。
- 已知限制（v2 方向）：未启 post-process（滑脚，§7.4）；根位移比例按
  TARGET_MODEL_HEIGHT/1.68 折算，骨长差异大的模型需校准；动作在角色局部空间
  播放（不跟随世界坐标行走）。
- 生命周期：无新指令时让模型持续生成 idle 类动作（prompt="standing idle, relaxed"），
  或者暂停生成、Godot 端回退到离线 idle 库（方案 A 的产物）——后者省 GPU，推荐。

### 方案 C：直接跑 interactive_demo 预览（不进 AR）

`python scripts/run_demo.py` → 浏览器 `http://localhost:2333`，实时打字看动作、
试 waypoint/速度控制。**用于调 prompt 和参数，不是产品路径**（viser 视图、无 Godot）。

---

## 9. 性能与显存预算（RTX 3060 12 GB 实测前提）

| 组件 | 显存 | 备注 |
|---|---|---|
| denoiser + tokenizer（core） | < 1 GB | 10 步去噪/2 s 动作，3060 上单步预计几百 ms 级 |
| 文本编码器 bf16 GPU | ~14 GB | **装不下**，见 §3.3 |
| 文本编码器 CPU（服务模式） | 0（GPU） | 短句数秒级；配 embedding 缓存后运行时为 0 |
| TensorRT（可选 `.[trt]`） | 略增 | 引擎首次导出慢；`Model` 页/acceleration 可选 |

实时性关键不等式：**单步生成时间 < 视野时长（2 s）**（否则播放追上生成会卡顿）。
3060 + core40 + 10 步大概率满足；不满足就 `--diffusion_steps` 降到 5~6 或换 core8。
首次运行还有一次性成本：HF 下载权重 + 编码器加载（服务模式只付一次）。

---

## 10. 坑清单（本次探索实测/代码里读出的）

1. **仓库路径**：仓库曾在 `E:\PlanaClient\ardy` 与 editable 安装（指向 `E:\ardy`）脱节导致
   import 失败；**已移回 `E:\ardy`，问题消失**。再移动仓库时要重装 `pip install -e .`（§3.1）。
2. **cwd 命名冲突**：在任何包含名为 `ardy` 子目录的路径下运行 Python，本地目录会以
   命名空间包形式遮住真包（`ardy.model` 不存在）。ARDY 脚本别放在这类目录下跑。
3. **HF 直连超时**：设 `HF_ENDPOINT=https://hf-mirror.com`（本机已验证可达）；
   权重已在缓存时配 `HF_HUB_OFFLINE=1` 最稳。
4. **文本编码器装载**：McGill 的 Llama-3 版只有 LoRA 适配器，transformers 5.8.1 不能把
   适配器目录当 base 加载 → ardy 内置 preset / 编码服务脚本跑不通；**用
   `local_encoder.py` 手动组装**（base=本地原版权重 + MNTP merge + supervised），且
   必须把 `config._name_or_path` 改回 `meta-llama/Meta-Llama-3-8B-Instruct` 否则聊天
   模板不生效（§3.2）。
5. **帧数必须是 4 的倍数**（token），`num_frames`、`history_frames` 都受此约束；
   `diffusion_steps ≤ 10`；约束帧索引必须 < num_frames（generate.py 有校验）。
6. **长生成必须裁 history**（默认 160）：不裁的话注意力窗超出训练的 10 s，动作会抖。
7. **坐标系/单位**：米、Y 上、+Z 前、+X 左；根站立高度 ≈0.954 m；npz 的
   `foot_contacts` 顺序是 **左掌、左尖、右掌、右尖**。
8. **重定向视觉校准点**：Neck/Head 与 spine.004/005/006 的对应、左右手镜像自检（§6.4）。
9. **look-at 与动作头旋转互斥**（§6.5）；手指/表情/裙摆各归各的系统（§6.5）。
10. **G1 专属输出**（MuJoCo qpos CSV）、SOMA 输出的 77 关节扩展，我们用 core 都碰不到。
11. Windows 构建后处理 C++ 扩展需要 CMake + MinGW/MSVC（本机都有，已构建通过）。
12. HF 缓存在 `E:\huggingface\hub`（系统已设 HF_HOME/HUGGINGFACE_HUB_CACHE），
    `LOCAL_CACHE=true` 时优先读缓存。

---

## 11. 建议的落地顺序（每步都可独立验证）

1. ~~修安装~~ **已完成**（2026-09-25）：仓库在 `E:\ardy`，`import ardy`、
   `motion_correction`、文本编码器本地装载、端到端生成全部实测通过。
2. **CLI 冒烟**：`HF_ENDPOINT=... python scripts/generate.py "A person waves." --seed 0`
   → `visualize.py` 浏览器里确认动作合理（§4）。
   *（注意：CLI 的文本编码也走内置 preset，Llama-3 适配器布局下会报 §10-4 的错误；
   CLI 想跑通同样要临时换用 local_encoder.py，或等上游修适配器解析。）*
3. ~~文本编码器~~ **已完成**：`F:\model` + `F:\McGill-NLP` 双适配器 + `local_encoder.py`。
4. **Python API 冒烟**：跑 §5.1 代码，检查 npz 字段形状与 §5.2 表格一致；
   打印第一帧 `posed_joints` 确认脚底 y≈0。→ 样例已生成：`E:\ardy\outputs\smoke_local.npz`。
5. **重定向单元测试**：T-pose 帧 → Godot 全骨回 rest（§6.3）；
   然后拿一段"挥手"npz 离线播到 Godot 里看（先方案 A 的数组回放，§8-A）。
6. **接参数校准**：Neck/Head 归属、镜像自检、根位移系数（§6.4）、`model_scale` 读取。
7. **实时链路**：Python replan 循环 + Godot `/motion` 通道 + 插值（§5.3、§6.6、§8-B）。
8. **进 ai_main**：意图 → prompt/embedding 缓存 → 生成 → 推流；idle 回退到离线库（§8-B）。

---

## 12. 文件地图（用得上的都在哪）

| 路径 | 内容 |
|---|---|
| `E:\ardy\local_encoder.py` | **本地文本编码器装载器（本次新增，已验证）** |
| `E:\ardy\outputs\smoke_local.npz` | 端到端冒烟样例（60 帧"挥手"，137 KB） |
| `F:\model` | Meta-Llama-3-8B-Instruct 原版权重（编码器 base） |
| `F:\McGill-NLP\LLM2Vec-…-{mntp,-supervised}` | 两个 LoRA 适配器（mntp 的 base 已指向 F:\model） |
| `ardy/model/ardy_model.py` | `Ardy.__call__`（整段）/ `autoregressive_step`（实时） |
| `ardy/model/load_model.py` | `load_model` / `load_text_encoder`，HF 下载与服务探测 |
| `ardy/model/registry.py` | `core`/`g1`/`core8`… 昵称解析 |
| `ardy/motion_rep/reps/ardy_motionrep.py` | `inverse()`（特征→关节）与约束条件装配 |
| `ardy/skeleton/definitions.py` | cskel27/g1 骨架定义（骨名、层级） |
| `ardy/assets/skeletons/cskel27/` | T-pose 关节坐标 `joints.p`、LBS 蒙皮 `skin_standard.npz` |
| `ardy/constraints.py` | Root2D/FullBody/EndEffector 约束类与存取 |
| `ardy/postprocess.py` | 防滑/贴约束后处理（依赖 C++ 扩展） |
| `scripts/generate.py` | CLI 生成（npz 输出格式即最终格式） |
| `scripts/visualize.py` | npz 浏览器回放（:2334） |
| `scripts/run_text_encoder_server.py` | 文本编码服务（:9550）——**Llama-3 适配器布局下不可用，见 §10-4** |
| `scripts/interactive_demo/generation.py` | 实时自回归 + replan 的参考实现 |
| `scripts/interactive_demo/embedding_cache.py` | prompt embedding 磁盘缓存 |
| `E:\PlanaClient\PlanaServer\godot_ar\mmd_bone_api.gd` | 现有 DEF 骨驱动 API（pose 语义的既成事实） |
| `E:\PlanaClient\PlanaServer\godot_ar\model_stage.gd` | 模型缩放/摆放（`model_scale`、地面偏移） |
| `E:\PlanaClient\PlanaServer\godot_ar\control_client.gd` | `/control` WebSocket 通道（动作流可仿此开新通道） |
| `E:\PlanaClient\PlanaServer\ai_main.py` | AI 主循环（ARDY 服务的最终宿主） |

---

---

## 13. FAQ

**Q：文本编码器必须用 Llama 吗？能不能换成 Qwen3-8B 这种更强的？**
不能换。文本编码器和动作模型是**联合训练、焊死的一对**，链路是：
LLM2Vec（= Llama-3-8B 经 MNTP+监督 LoRA 改造成的双向 embedding 模型，mean pooling）
→ `[B, 1, 4096]` 向量 → denoiser 里**训练好的** `embed_text = nn.Linear(4096 → latent)`
（`ardy/model/backbone.py:239`）→ 作为注意力前缀参与去噪。
整个去噪器只见过 LLM2Vec-Llama-3 的 embedding 分布；换任何别的编码器（哪怕 Qwen3-8B
恰好也是 4096 维、哪怕用 LLM2Vec 配方重做 Qwen 版）都是喂分布外向量，文本跟随会失效
（轻则被忽略，重则扰乱生成；CFG 强度也是按原分布标定的）。代码层面同样锁死：
`TEXT_ENCODER_PRESETS` 只有 `"llm2vec"` 一个预设（`load_model.py`），`llm_dim: 4096`
写在模型 config.yaml 里，且本仓库只有推理代码、没有训练管线，无法自行重训适配。
想要的效果请这样达成：
- **中文 prompt**：Llama-3 以英文为主，中文描述编码质量差 → **先翻译成英文再编码**
  （零成本，效果提升明显；demo 的预设 prompt 也全是英文）；
- **显存/速度**：CPU 编码服务 + embedding 缓存 / 离线预算（§3.3、§9）；
- 编码器"更强"不是瓶颈：它只负责把一句话压成一个向量，动作质量由动作模型决定。

---

*文档基于 2026-09-25 的代码实测（ardy 0.2.0 @ E:\ardy，torch 2.10.0+cu126，
RTX 3060，Godot 4.7.2；当日已完成：本地文本编码器装载 + 端到端生成冒烟）。
上游模型/参数如有更新，以 HF config.yaml 为准。*
