# PlanaClient 开发文档

简体中文 | [English](DEVELOPMENT_en.md)

本文件收录面向开发者的内容：系统架构、端口一览、目录结构、配置参考、WebSocket 协议与 Godot 工程进阶。项目简介与快速上手见 [README.md](README.md)。

## 系统架构

```
 iPhone App（SwiftUI）                      PlanaDesktop（pywebview 桌面窗）
   │ 上行：相机帧+位姿/内参+深度+触摸 → /phone    │ 只读 state/*.json（状态/聊天/日志/任务）
   │ 上行：整句麦克风音频 → /audio               │ POST /api/command → state/inbox/ 命令文件
   │ 下行：回传画面 ← /subscribe                 ▼        （聊天/审批/取消/超级模式）
   │ 下行：TTS 语音 ← /audio（HRTF 空间化）
   ▼                                      PlanaServer/state/（文件桥，两进程零耦合）
 server.py 统一中继（ws://0.0.0.0:8765）
   │  内含 AI 主循环 ai_main.py
   ▼
 AgentRuntime（runtime/）—— 全角色共享的脊柱
   ├─ 状态 state.json / 活动日志 journal / 在场 presence / 输出路由 router（发言锁）
   ├─ 数字身体 DigitalRuntime（digital/）：串行任务队列 → dsh headless 子进程
   │    git worktree 工作区 · 按角色 GitHub 身份 push/PR · token 预算 · 自发任务
   ├─ 通道：桌面（状态式）+ 每角色一个 EmailChannel（IMAP 收 / SMTP 回）
   └─ 角色注册表（characters.py）
        ├─ 普拉娜 CharacterRuntime ── 记忆 + 内心世界 + 合并上下文 + 触发队列
        │     └─ Brain（embodiment/）：看 AR 回传画面 → 行为 JSON → 说话/表情/视线/动作
        └─ 阿罗娜 CharacterRuntime ── 同上，感知面没有 AR（桌面/群聊/邮箱/任务）

 独立服务进程：
   ├─ Godot AR 渲染端（godot_ar/）⇄ /sensor 收传感器帧、/publish 发回传画面、/control 收指令
   ├─ ardy_api_server.py（:8766）  ARDY 文本→动作，20 FPS 推帧
   ├─ hand_tracker.py（:8767）     MediaPipe 手部关键点
   ├─ asr_api.py（:8768）          Qwen3-ASR 整句转写（HTTP）
   ├─ yolo_api.py（:8769）         YOLO 检测 + 深度反投影（世界记忆的眼睛）
   └─ GPT-SoVITS api_v2（:9880）   语音合成（由你自己启动）
```

### 端口一览

| 端口 | 进程 | 用途 |
|---|---|---|
| 8765 | `server.py` | 统一 WebSocket 中继（`/phone` `/sensor` `/publish` `/subscribe` `/audio` `/control`） |
| 8766 | `ardy_api_server.py` | ARDY 动作生成 HTTP API（`/status` `/start` `/stop` `/prompt` `/navigate` `/generate_offline`） |
| 8767 | `hand_tracker.py` | 手部关键点推送（Godot 订阅） |
| 8768 | `asr_api.py` | Qwen3-ASR 语音转写 HTTP API（`POST /asr`） |
| 8769 | `yolo_api.py` | YOLO 检测 HTTP API（`/health` `/status` `/snapshot`） |
| 9880 | GPT-SoVITS api_v2 | 语音合成 HTTP API（由你自己启动） |
| 随机 | PlanaDesktop | 本机 127.0.0.1 随机端口（只监听本机，不对外） |

## 目录结构

```
PlanaClient/
├─ PlanaClient/               # iOS App（SwiftUI）
│  ├─ AR/                     #   ARKit 会话、AR 预览、回传画面预览
│  ├─ Network/                #   WebSocket 客户端、数据包编解码、音频对讲、触摸转发
│  ├─ Sensors/                #   CoreMotion 设备运动
│  └─ Models/                 #   传感器帧数据模型
├─ PlanaClient.xcodeproj      # Xcode 工程（GitHub Actions 用它出 IPA）
├─ PlanaDesktop/              # 桌面聊天窗（独立进程，pywebview + WebView2）
│  ├─ desktop.py              #   本地 HTTP 网关 + 无边框窗（/api/state /api/journal /api/memory /api/profile /api/command）
│  └─ index.html / app.js / styles.css / assets/
├─ start.bat                  # 一键启动器入口（安装依赖/模型 + 一键运行）
├─ PlanaModel/                # 角色模型的 Blender 源文件（不入库）
├─ PlanaServer/               # PC 端
│  ├─ server.py               #   统一中继服务器（8765，总入口）
│  ├─ run_launcher.py         #   启动器入口（纯标准库 TUI；launcher/ 里是 ui/tasks/runner/app）
│  ├─ pyproject.toml          #   uv 依赖清单（组件组：gpu/asr/yolo/hands/desktop/dev）
│  ├─ uv.lock                 #   锁定版本（默认清华 PyPI 镜像；torch 走 pytorch cu126 索引）
│  ├─ ai_main.py              #   AI 装配入口（AgentRuntime + 现实身体并行；随 server.py 拉起）
│  ├─ runtime/                #   AgentRuntime：状态/日志/在场/输出路由/命令箱/数字身体调度
│  ├─ embodiment/             #   现实身体：brain（大脑循环）+ actions（说话/表情/动作）+ perceive（眼睛）
│  ├─ digital/                #   数字身体：dsh 子进程、任务队列、GitHub 工具、护栏、自发任务
│  │  └─ channels/            #     桌面通道（状态式）+ 邮箱通道（IMAP/SMTP）
│  ├─ characters.py           #   角色注册表（多角色唯一事实源）
│  ├─ inner_world.py          #   内心世界（情绪/关系/时间感/好奇/视觉记忆/反思）
│  ├─ world_memory.py         #   世界记忆（房间实体地图，memory/world.json）
│  ├─ yolo_api.py             #   YOLO 检测独立服务（8769）
│  ├─ asr_api.py              #   Qwen3-ASR 语音识别独立服务（8768）
│  ├─ ardy_api_server.py      #   ARDY 动作生成独立服务（8766）
│  ├─ hand_tracker.py         #   MediaPipe 手部追踪（8767）
│  ├─ ai_utils.py / memory_utils.py  # LLM 调用与人设 / 长期记忆读写抽取
│  ├─ generate_motion_offline.py  # 离线动作烘焙（prompt → npz）
│  ├─ run_godot.py            #   Godot 主场景启动器
│  ├─ relay/                  #   传感器/回传/音频/控制链路 + TTS/YOLO 客户端 + token 记账 + 日志
│  ├─ configs/                #   config.json（首次自动生成，不入库）+ tools.json（LLM 工具定义）
│  ├─ memory/                 #   world.json + 每角色目录（运行时生成，可手编，不入库）
│  ├─ state/                  #   状态快照/聊天/日志/命令箱（运行时生成，不入库，PlanaDesktop 读它）
│  ├─ markers/                #   房间标记（A4 PDF/PNG + 生成脚本）
│  ├─ godot_ar/               #   Godot 4 AR 渲染工程（含 scene.glb 模型）
│  ├─ cloth_ext/              #   布料 C++ GDExtension 源码（ClothSolver）
│  ├─ third_party/            #   ARDY / GPT-SoVITS 等外部仓库（不入库）
│  └─ engine/                 #   Godot 4.7.2 可执行文件（一键启动器自动下载，不入库）
└─ .github/workflows/         # iOS IPA 构建工作流（release.conf 控制发布）
```

## 环境与依赖（uv）

Python 依赖全部由 uv 管理：`PlanaServer/pyproject.toml` 声明组件组，`uv.lock` 锁定版本。默认索引是清华 PyPI 镜像（`pypi.tuna.tsinghua.edu.cn`），torch/torchvision 走 pytorch 官方 `cu126` 索引（PyPI 只有 CPU 版）。

| 组件组 | 内容 | 对应服务 |
|---|---|---|
| （基础依赖） | websockets / numpy / opencv / rich / openai / av / soxr | `server.py`、桌面桥 |
| `gpu` | torch + torchvision（CUDA 12.6） | ARDY / ASR / YOLO 的 GPU 推理 |

torch/torchvision 的 CUDA 轮子从 pytorch 官方 `cu126` 索引获取；国内直连很慢（实测 ~250KB/s），一键启动器的 GPU 安装项会先从**阿里云镜像**（`mirrors.aliyun.com/pytorch-wheels/cu126`，15MB/s）按 uv.lock 的锁定版本预取，再用 `uv pip install --no-deps` 装进 venv，并从锁文件读出 torch 的运行依赖、只补缺的那几个（清华源）。asr/yolo 组会传递依赖 torch，因此这些组的 `uv sync` 统一带 `--no-install-package torch --no-install-package torchvision`，torch 只由上面的预取流程负责（无 N 卡时改装 PyPI 的 CPU 版）。
| `asr` | qwen-asr（钉 transformers 4.57.6）、modelscope、noisereduce、fastapi | `asr_api.py` |
| `yolo` | ultralytics、fastapi | `yolo_api.py` |
| `hands` | mediapipe | `hand_tracker.py` |
| `desktop` | pywebview（仅 Windows） | `PlanaDesktop/desktop.py` |
| `dev` | scons（构建 GDExtension 用，默认不装） | `cloth_ext` / `jpeg_ext` |

一键启动器（仓库根 `start.bat` → `PlanaServer/run_launcher.py`）是纯标准库 TUI：安装页 = 上述组件组 + Godot/模型权重/扩展 DLL 的下载与构建，运行页按依赖顺序拉起进程并用左侧列表切换分进程日志。缓存与 uv 管理的解释器放在 `PlanaServer/state/cache/uv{,-python}`（可被 `UV_CACHE_DIR` / `UV_PYTHON_INSTALL_DIR` 覆盖）。配置里的路径类键（`ardy.home`、`tts.home`、`digital.repo` …）相对路径一律按 `PlanaServer/` 解析（`relay/config_util.py: resolve_config_path`），默认值因此可以写成仓库相对路径。

## 配置参考

**所有配置集中在 `PlanaServer/configs/config.json`**（首次运行按内置默认值自动生成；缺失键自动兜底，改完重启对应进程生效；该文件不入库）。常用键：

**relay / sensor / hand_tracker**

| 键 | 默认值 | 说明 |
|---|---|---|
| `relay.host` / `relay.port` | `0.0.0.0` / `8765` | 中继监听地址与端口 |
| `sensor.url` | `ws://127.0.0.1:8765/sensor` | 传感器总线地址（hand_tracker / yolo_api 订阅用） |
| `hand_tracker.host` / `.port` | `127.0.0.1` / `8767` | 手部关键点推送监听 |

**audio（ASR 与音频链路）**

| 键 | 默认值 | 说明 |
|---|---|---|
| `audio.sample_rate` | `16000` | 手机麦克风上行采样率 |
| `audio.asr_api_url` | `http://127.0.0.1:8768` | asr_api 服务地址 |
| `audio.asr_model` | `Qwen/Qwen3-ASR-0.6B` | ModelScope 模型 id 或本地权重目录 |
| `audio.asr_language` | `zh` | 转写语言（zh/en/ja/auto） |
| `audio.asr_context` | （空） | 热词/语境偏置（专有名词多时可填，如「普拉娜」） |
| `audio.asr_denoise` / `.asr_denoise_strength` | `true` / `0.8` | 转写前谱减法降噪 |
| `audio.bgm_sample_rate` | `48000` | 下行推流采样率（须与手机端一致） |

**tts（GPT-SoVITS）**

| 键 | 默认值 | 说明 |
|---|---|---|
| `tts.api` | `http://127.0.0.1:9880` | GPT-SoVITS api_v2 地址 |
| `tts.home` | `third_party/GPT-SoVITS` | GPT-SoVITS 仓库目录（相对 PlanaServer；一键运行从这里拉起 api_v2） |
| `tts.ref_audio` / `tts.ref_text` | （空） | 参考音频与转写（决定音色；空 = 未配置，合成失败会提示） |
| `tts.ref_lang` | `ja` | 参考音频语言 |
| `tts.text_lang` | `zh` | 合成语言，**同时决定对话模型的回复语言** |
| `tts.gpt_model` / `tts.sovits_model` | （Plana 权重） | 相对 api_v2 工作目录，首次合成时热加载 |
| `tts.timeout` | `120` | 合成请求超时（秒） |

**ardy（动作生成服务）**

| 键 | 默认值 | 说明 |
|---|---|---|
| `ardy.home` | `third_party/ardy` | ARDY 仓库路径（相对 PlanaServer，可填绝对路径） |
| `ardy.api_host` / `.api_port` | `127.0.0.1` / `8766` | HTTP API 监听 |
| `ardy.idle_prompt` / `ardy.talk_prompt` | （英文待机/说话描述） | 待机与说话时的动作 prompt（LLM2Vec 英文最佳） |
| `ardy.motion_choreography` | `true` | 是否启动空闲随机动作编排 |

**llm（AI 大脑）**

| 键 | 默认值 | 说明 |
|---|---|---|
| `llm.enabled` | `true` | `false` 时大脑待机（数字身体照常） |
| `llm.endpoint` / `llm.api_key` | `http://localhost:11434/v1` / `ollama` | OpenAI 兼容端点 |
| `llm.model` | `gemma4:31b-cloud` | 模型名，**需支持图像输入** |
| `llm.reasoning_effort` | `none` | 推理力度（留空不传该参数） |
| `llm.talk_frequency` | `normal` | 主动说话频率：`low`=20 s / `normal`=10 s / `high`=5 s 基础间隔 |
| `llm.proactive_cooldown_sec` | `45` | 主动说话共享冷却（任一人开口重置全员计时） |
| `llm.trigger_quiet_sec` | `2.0` | 触发去抖：最后一次触发后安静这么久才交给 AI |
| `llm.sep_delay_sec` | `0.6` | `[SEP]` 连发消息之间的基础停顿（再按上一条长度加最多 0.9 s，总上限 2.5 s） |
| `llm.typing_timeout_sec` | `120` | 桌面端"正在输入"小球的兜底寿命（说完即清，大脑异常时到点自动消失） |
| `llm.memory_dir` | `./memory` | 长期记忆根目录（每角色一个子目录） |
| `llm.max_recent` | `15` | 大脑/对话模型保留的最近消息条数（超出滚动截断） |
| `llm.tools` | `get_current_time: true` | LLM 工具开关（定义见 `configs/tools.json`；`run_command` 默认关闭；`recall_scenes` 检索视觉情景记忆） |

**yolo / world（世界记忆）**

| 键 | 默认值 | 说明 |
|---|---|---|
| `yolo.enabled` | `true` | 是否启用世界记忆链路（yolo_api.py 仍需单独启动） |
| `yolo.model` / `.conf` / `.imgsz` | `yolo26l.pt` / `0.35` / `960` | 模型、置信度阈值、输入尺寸 |
| `yolo.point_mode` | `center` | 3D 采样点：`center` 物体表面 / `bottom_center` 与桌面接触点 |
| `yolo.max_fps` | `2.0` | 送 GPU 的最高检测帧率 |
| `world.scan_sec` / `.semantic_scan` | `60` / `true` | 扫描间隔与 Gemma 语义扫描开关 |
| `world.match_radius` / `.move_threshold` | `0.55` / `0.3` | 实体匹配半径与「移动」判定阈值（米） |
| `world.ignore_classes` | `['person']` | 不进世界记忆的检测类别 |

**inner_world（内心世界，每角色可覆盖）**

| 键 | 默认值 | 说明 |
|---|---|---|
| `inner_world.enabled` | `true` | 内心世界总开关 |
| `inner_world.visual_snapshot_sec` | `600` | 视觉情景记忆快照间隔 |
| `inner_world.curiosity_scan_sec` | `480` | 好奇心观察间隔 |
| `inner_world.album_importance` | `7` | 重要度达到该值的画面原图存进相册 |
| `inner_world.scene_retention_days` | `14` | 情景记忆保留天数 |

**email（邮箱通道）**

| 键 | 默认值 | 说明 |
|---|---|---|
| `email.enabled` | `true` | 总开关（没配账号时自动失效） |
| `email.plana_email` / `.plana_password` | （空） | 普拉娜的邮箱与 IMAP/SMTP 授权码（每角色一个 `*_email`/`*_password` 键） |
| `email.imap_host` / `.smtp_host` | `imap.qq.com` / `smtp.qq.com` | 服务器 |
| `email.poll_sec` | `30` | 收件轮询间隔 |
| `email.allowlist` | `[]` | 只接受这些地址的来信（空 = 全部拒收，角色也无处发信） |
| `email.task_token` | （空） | 任务类邮件口令：主题/正文需含 `#plana-<token>` |
| `email.max_outbound_per_hour` | `6` | 主动发信每小时上限 |

**desktop / digital（桌面桥与数字身体）**

| 键 | 默认值 | 说明 |
|---|---|---|
| `desktop.enabled` / `.heartbeat_sec` | `true` / `30` | 桌面状态桥与心跳超时 |
| `digital.enabled` | `true` | 数字身体总开关 |
| `digital.dsh_exe` / `.dsh_cli_js` | （空 = 自动探测） | dsh 可执行与 CLI 入口（PATH 里的 dsh、`DSH_HOME`、或 DeepSeek Harness 默认安装位置） |
| `digital.repo` / `.base_branch` | `..` / `main` | 主仓库（相对 PlanaServer）与基线分支（PR 目标） |
| `digital.workspace_root` | `~/PlanaWork` | 任务 worktree 工作区根目录 |
| `digital.max_concurrent` / `.task_timeout_sec` | `1` / `900` | 任务串行度与单任务超时 |
| `digital.daily_token_budget` | `{"Plana": 400000, "Arona": 400000}` | 每角色每日 token 预算（超了只收观察类任务） |
| `digital.self_initiated` | `enabled/daily_tasks/quiet_hours` | 自发任务开关、每日数量、静默时段 |
| `digital.guard.max_outbound_per_hour` | `6` | 外发护栏 |
| `digital.git_identity` | 每角色一组 | GitHub 身份（name/email/token/base_repo），写操作前强制核对登录名 |

**characters（角色注册表）**

每个角色一个子段（如 `characters.plana`）：`display_name`、`avatar`、`voice`（有无 TTS 语音）、`memory_dir`、`persona.control` / `persona.chat`（人设 prompt）、`expression`（表情目录，加一行即进 prompt）、`perceives`（`ar` / `desktop` / `group` 感知面）、`inner_world`（好奇心/反思/观察开关，`visual_from` 可只读复用别人的视觉记忆）、`git_agent` / `email_key` / `daily_token_budget`（身份与预算）。没有该段时自动折算成只有普拉娜。

少量仍写在代码顶部的常量：`embodiment/actions.py`（口型参数 `LIP_SHAPE`/`LIP_GAIN`、动作池 `MOTION_REPERTOIRE`、气泡停留 `DIALOG_HOLD_SEC`）、`godot_ar/receiver.gd`（环境光自动染色、地面贴合平滑等渲染开关）。

## WebSocket 协议

单端口 8765，按 URL 路径区分角色：

| 路径 | 角色 | 方向 |
|---|---|---|
| `/phone` | iPhone 发布传感器帧 | 手机 → 中继 |
| `/sensor` | Godot / hand_tracker / yolo_api 订阅传感器帧 | 中继 → 订阅者 |
| `/publish` | Godot 发布渲染回传画面 | Godot → 中继 |
| `/subscribe` | iPhone 订阅回传画面 | 中继 → 手机 |
| `/audio` | 手机音频（上行麦克风 / 下行 TTS 与 model_pos） | 双向 |
| `/control` | Python 指令总线（行为 JSON 执行、表情、视线、动作流、npz 播放） | 双向 |

**二进制传感器帧**（手机 → 中继）：

```text
4 字节  大端 UInt32：元数据 JSON 长度
N 字节  UTF-8 JSON：相机内参、位姿、跟踪状态、字节数、运动数据
M 字节  JPEG 相机图像
K 字节  可选深度 float32（米）
```

中继转发给 Godot 时深度压缩为 float16 + zlib（兼容旧版 float32 透传）；每个订阅者只保留最新一帧，慢的下游自动丢帧不阻塞上游。手机另可发 `stream_settings` 文本帧调节回传码率/分辨率（闭环作用于 Godot 的 `frame_publisher`）。

**`/control` 指令**（JSON 文本，任何控制端互发互通）：

```json
{"type": "set_expression", "shape": "なごみ", "value": 1.0, "duration": 0.5}
{"type": "set_motion_frames", ...}    // ARDY 动作窗：27 关节四元数 + 根位移
{"type": "play_npz", "path": "..."}   // 循环播放离线动作
{"type": "set_eyesight", "mode": "hand"}   // 视线模式（gaze/idle/up/down/left/right/hand/Lhand/Rhand）；可选 "fade": 秒 = 渐变转头（省略=指数平滑）
{"type": "set_head_look", "enabled": false}  // 暂停/恢复头部看向相机
{"type": "set_blink", "enabled": false}      // 开关随机眨眼（闭眼类表情联动）
{"type": "show_dialog", "text": "..."}       // 头顶对话气泡
```

Godot 还会上报 `model_pos`（模型发声点世界坐标，约 10 Hz，驱动手机端空间音频）与 `head_pat`/`poke` 交互事件（触发 AI）。

## Godot 工程进阶

### 布料 C++ 内核（ClothSolver GDExtension）

衣物布料（`skirt_cloth.gd`）的重循环——Verlet 积分 / PBD 距离投影 / 身体与手部碰撞 / 法线重算——在 C++ GDExtension `ClothSolver` 中运行（headless 实测：skirt 0.85 ms、Jacket 全量 1.18 万质点 0.76 ms 每帧，比 GDScript 快 6~21 倍）。扩展缺失时**自动回退**纯 GDScript 路径（行为一致、明显变慢，启动日志有「ClothSolver 未加载」提示），也可用 `"use_cpp": false` 强制关闭。

- 源码：`PlanaServer/cloth_ext/`（`SConstruct` + `src/`）；产物：`godot_ar/bin/libplana_cloth.windows.editor.x86_64.dll` + `plana_cloth.gdextension`
- 工具链、godot-cpp 上游与构建产物不进库（见根 `.gitignore`）

**构建**：依赖 scons（`pip install scons` 或 `uv sync --group dev`）+ MinGW-w64 GCC 16+（[mingw-builds](https://github.com/niXman/mingw-builds-binaries/releases)，选 `x86_64-*-posix-seh-*`）。工具链三选一：解压到 `cloth_ext/mingw64/`；或设环境变量 `CLOTH_MINGW_BIN` 指向其 `bin`；或加入 `PATH`。一键启动器的「Godot 扩展 DLL」安装项会自动完成下面两步（检测到 g++ 时才默认可用）。

```bash
# Git Bash，cloth_ext 目录下
./build.sh                          # editor 目标（日常开发用）
./build.sh target=template_release  # 导出正式包前需要
```

构建默认使用与运行引擎精确同版本的 API 定义 `cloth_ext/extension_api.json`（已入库）；升级 Godot 版本后需重新导出：`Godot --headless --dump-extension-api`。

**新 clone 首次运行**：`.godot/` 不进库，运行模式因此不知道要加载哪些 GDExtension——先跑一次编辑器扫描生成扩展清单：

```powershell
PlanaServer/engine/Godot_v4.7.2-stable_win64.exe --headless --editor --quit --path PlanaServer/godot_ar
```

没构建 DLL 也能跑（自动回退 GDScript）。

**headless 测试与基准**：

```powershell
# 布料回归（胶囊碰撞/捏合抓取/钉扎跟随/抬腿防穿模等）
PlanaServer/engine/Godot_v4.7.2-stable_win64.exe --headless --path PlanaServer/godot_ar --script res://_test_cloth_harness.gd
# GDScript vs C++ A/B 计时与位置偏差（含 Jacket 全量可行性）
PlanaServer/engine/Godot_v4.7.2-stable_win64.exe --headless --path PlanaServer/godot_ar --script res://_bench_cloth_ab.gd
```
