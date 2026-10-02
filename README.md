# PlanaClient

[English](README_en.md) | 简体中文

PlanaClient 是一套「手机 AR 采集 + PC 实时渲染」的桌面 AI 陪伴系统：iPhone 把 ARKit 相机画面、位姿、LiDAR 深度和触摸事件实时推给 PC，PC 端用 Godot 把二次元角色 **Plana** 渲染进你的真实房间（深度遮挡、贴地、真实光影），再把画面回传到手机全屏显示。角色会说话（GPT-SoVITS 日语语音 + 实时口型）、会动（NVIDIA ARDY 文本生成动作）、有光环与头发裙摆物理，声音从她所在的位置传来（手机端 HRTF 空间音频）。语音识别与 LLM 对话是下一步计划（麦克风上行链路已就绪）。

## 功能一览

### AR 渲染
- **透视融合**：iPhone 相机帧作为背景，ARKit 位姿与内参驱动 Godot 虚拟相机（FOV 由相机内参自校准），模型与实景对位
- **深度遮挡**：LiDAR 深度实时遮挡，模型能被桌子、手等真实物体挡住
- **稳定贴地**：深度反投影估计地面高度，模型稳定站在桌面上（平滑 + 遮挡跳变保护）
- **回传预览**：Godot 渲染画面以 JPEG 回传手机全屏显示；手机可下发码率/分辨率设置，中继与 Godot 闭环调节

### 角色表现
- **三渲二渲染**：纯 unshaded + rim 光边的 MMD 风格；检测画面主光源方向生成真实投影；画面平均色温实时染到模型上
- **镜头语言**：手机镜头贴近模型时自动景深虚化背景；头顶 Halo 光环辉光（合成层 bloom）
- **动作**：NVIDIA ARDY（core 模型）按文本生成动作，自回归 20 FPS 推流并重定向到 Rigify 骨架；另有离线烘焙动作库（npz 循环播放）；AI 编排每 18~30 秒随机切换跳跃/走动/跳舞/待机
- **物理与表情**：弹簧骨头发、裙布模拟、眨眼、MMD 风格表情形态键

### 语音
- **TTS**：GPT-SoVITS（v2pro api_v2）日语语音合成，Plana 音色权重在首次合成时热加载；整段音频推流到手机播放
- **口型**：推流时按每块音频的 RMS 实时驱动「あ」口型（指数平滑）
- **空间音频**：PC 以 10 Hz 上报模型发声点的 ARKit 世界坐标，手机端 AVAudioEngine + HRTF 把声像钉在模型方向，转头声像不漂移
- **语音感应（VAD）**：手机端持续监测麦克风音量，超阈值（连带开口前 2s 预滚）开始成句，静默 2s 判为说完；整句一次性上传（16 kHz mono），PC 端经 asr_api.py 服务用 Qwen3-ASR 整句转写（喂给 LLM 对话）

### 交互
- 手机屏幕拖动 = 移动 PC 端模型（触摸事件转发）
- MediaPipe 手部追踪（独立进程）：手部碰撞球与模型互动
- Godot 窗口内鼠标拖动 / 旋转 / 缩放模型

## 系统架构

```
 iPhone App（SwiftUI）
   │  上行：ARKit 相机帧 + 位姿/内参 + LiDAR 深度 + 触摸事件   →  /phone
   │  上行：说完的整句麦克风音频（端侧 VAD 切句，16 kHz）       →  /audio
   │  下行：Godot 渲染画面预览（JPEG）                        ←  /subscribe
   │  下行：TTS 语音（48 kHz stereo，手机端 HRTF 空间化播放）   ←  /audio
   ▼  ws://<PC 局域网 IP>:8765
 server.py 统一中继（单端口 8765，按 URL 路径分发；内含 ai_main.py AI 主循环）
   │
   ├─ /sensor   →  Godot AR 渲染端（godot_ar/）：相机背景、深度遮挡、角色渲染、画面回传
   ├─ /control  ←  ardy_api_server.py（:8766）：ARDY 文本→动作，20 FPS 推帧
   ├─ /control  ←→ ai_main.py：表情/口型指令、动作编排、离线动作播放
   ├─ HTTP      →  GPT-SoVITS api_v2（:9880）：日语语音合成（独立启动）
   └─ :8767     ←  hand_tracker.py：MediaPipe 手部关键点 → 手部交互
```

### 端口一览

| 端口 | 进程 | 用途 |
|---|---|---|
| 8765 | `server.py` | 统一 WebSocket 中继（`/phone` `/sensor` `/publish` `/subscribe` `/audio` `/control`） |
| 8766 | `ardy_api_server.py` | ARDY 动作生成 HTTP API（`/status` `/start` `/stop` `/prompt`） |
| 8767 | `hand_tracker.py` | 手部关键点推送（Godot 订阅） |
| 9880 | GPT-SoVITS api_v2 | 语音合成 HTTP API（由你自己启动） |

## 目录结构

```
PlanaClient/
├─ PlanaClient/               # iOS App（SwiftUI）
│  ├─ AR/                     #   ARKit 会话、AR 预览、回传画面预览
│  ├─ Network/                #   WebSocket 客户端、数据包编解码、音频对讲、触摸转发
│  ├─ Sensors/                #   CoreMotion 设备运动
│  └─ Models/                 #   传感器帧数据模型
├─ PlanaClient.xcodeproj      # Xcode 工程（GitHub Actions 用它出 IPA）
├─ PlanaModel/                # 角色模型的 Blender 源文件
├─ PlanaServer/               # PC 端
│  ├─ server.py               #   统一中继服务器（8765，总入口）
│  ├─ ai_main.py              #   AI 主循环（随 server.py 自动拉起）
│  ├─ ardy_api_server.py      #   ARDY 动作生成独立服务（8766）
│  ├─ hand_tracker.py         #   MediaPipe 手部追踪（8767）
│  ├─ generate_motion_offline.py  # 离线动作烘焙（prompt → npz）
│  ├─ motions/                #   离线动作 npz（如 dance.npz）
│  ├─ relay/                  #   传感器/回传/音频/控制各链路实现 + TTS 客户端
│  ├─ godot_ar/               #   Godot 4 AR 渲染工程（含 scene.glb 模型）
│  ├─ engine/                 #   Godot 4.7.2 可执行文件（自行下载，不入库）
│  └─ TUTORIAL.md             #   ARDY 集成教程（生成→重定向→推流细节）
└─ .github/workflows/         # iOS IPA 构建工作流
```

## 快速开始

### 0. 环境要求

- PC：Windows 10/11，NVIDIA GPU（实测 RTX 3060 12 GB 可跑全套；ARDY 与 GPT-SoVITS 需要 CUDA）
- Python 3.10+（建议用 conda 建独立环境）
- iPhone：建议带 LiDAR 的机型（深度遮挡与贴地依赖 LiDAR）
- 外部组件：
  - [GPT-SoVITS](https://github.com/RVC-Boss/GPT-SoVITS)（v2pro 版，api_v2 模式）
  - NVIDIA ARDY 仓库本地安装（默认路径 `E:\ardy`，含本地 LLM2Vec 文本编码器与权重准备，详见 [PlanaServer/TUTORIAL.md](PlanaServer/TUTORIAL.md)）
  - MediaPipe：`pip install mediapipe`，并把 [`hand_landmarker.task`](https://storage.googleapis.com/mediapipe-models/hand_landmarker/hand_landmarker/float16/1/hand_landmarker.task) 模型文件放到 `PlanaServer/` 目录

### 1. 安装 PC 依赖

```powershell
cd PlanaServer
pip install -r requirements.txt
pip install mediapipe      # 手部追踪用（未列入 requirements.txt）
```

### 2. 启动 PC 端（建议按此顺序）

**① GPT-SoVITS（语音功能需要，先启动它再启动 server.py）**

```bat
cd E:\GPT-SoVITS_v2pro_250612
runtime\python.exe api_v2.py -a 127.0.0.1 -p 9880 -c GPT_SoVITS/configs/tts_infer.yaml
```

Plana 的 GPT/SoVITS 权重不需要手动加载：首次合成时 `relay/tts_client.py` 会通过 `/set_gpt_weights`、`/set_sovits_weights` 热加载（权重相对路径按 api_v2 的工作目录解析，参考音频见下方配置表）。

**② 统一中继服务器（总入口，含 AI 主循环）**

```powershell
cd PlanaServer
python server.py
```

**③ 手部追踪（可选）**

```powershell
python hand_tracker.py
```

**④ ARDY 动作生成（可选，角色动作需要）**

```powershell
python ardy_api_server.py
```

首次启动要加载本地 LLM2Vec 文本编码器（CPU，约 1 分钟）+ core 模型（GPU）。就绪后经 `/control` 推 20 FPS 动作流；Godot 不在线时自动暂停生成省 GPU。可用 HTTP API 切换动作：`POST /prompt {"prompt": "..."}`。

**⑤ Godot 渲染端（在仓库根目录执行）**

```powershell
python run_godot.py
# 或者直接：
PlanaServer\engine\Godot_v4.7.2-stable_win64.exe --path PlanaServer\godot_ar
```

将 Godot 4.7.2 可执行文件（官网 portable zip）放到 `PlanaServer/engine/`（该目录不入库，需自行下载）。

**⑥ 离线烘焙动作（可选）**

```powershell
# 编辑 generate_motion_offline.py 顶部的 PROMPT / DURATION_SEC / OUTPUT_PATH
python generate_motion_offline.py
```

产出的 npz 放进 `PlanaServer/motions/`，运行时由 `ai_main.play_motion_npz(path)` 触发 Godot 循环播放（跳舞期间暂停实时生成）。

### 3. iPhone 端安装与连接

- **方式 A（开发）**：Xcode 打开 `PlanaClient.xcodeproj`，签名后真机运行。
- **方式 B（免 Mac）**：把仓库推到 GitHub，Actions 里运行 **Build iOS IPA**，下载 `PlanaClient-unsigned-ipa` 构建产物，用 Impactor/AltStore 以自己的 Apple 账号重签安装（免费账号 7 天有效期）。

App 与 PC 在同一局域网，在 App 内填入：

```text
ws://<PC 局域网 IP>:8765
```

Windows 防火墙需放行 Python 的专用网络入站。

## 配置参考

### 环境变量

**server.py（中继）**

| 变量 | 默认值 | 说明 |
|---|---|---|
| `PLANA_WS_HOST` | `0.0.0.0` | 监听地址 |
| `PLANA_WS_PORT` | `8765` | 监听端口 |

**hand_tracker.py（手部追踪）**

| 变量 | 默认值 | 说明 |
|---|---|---|
| `PLANA_WS_URL` | `ws://127.0.0.1:8765/sensor` | 中继传感器帧订阅地址 |
| `PLANA_HAND_HOST` | `127.0.0.1` | 手部关键点推送监听地址 |
| `PLANA_HAND_PORT` | `8767` | 手部关键点推送端口 |

**ardy_api_server.py（动作生成）**

| 变量 | 默认值 | 说明 |
|---|---|---|
| `PLANA_ARDY_HOME` | `E:\ardy` | ARDY 仓库路径 |
| `PLANA_ARDY_API_HOST` | `127.0.0.1` | HTTP API 监听地址 |
| `PLANA_ARDY_API_PORT` | `8766` | HTTP API 端口 |
| `PLANA_ARDY_RELAY_URL` | `ws://127.0.0.1:8765/control` | 中继控制总线地址 |
| `PLANA_MOTION_IDLE_PROMPT` | （英文待机描述） | 待机动作 prompt |
| `PLANA_MOTION_TALK_PROMPT` | （英文说话描述） | 说话时的动作 prompt |

**relay/tts_client.py（语音合成）**

| 变量 | 默认值 | 说明 |
|---|---|---|
| `PLANA_TTS_API` | `http://127.0.0.1:9880` | GPT-SoVITS api_v2 地址 |
| `PLANA_TTS_REF_AUDIO` | `F:\planatts\参考音频\NP0035_Work_Talk_5.ogg.wav` | 参考音频（绝对路径） |
| `PLANA_TTS_REF_TEXT` | （日语参考文本） | 参考音频转写 |
| `PLANA_TTS_LANG` | `ja` | 合成文本语言 |
| `PLANA_TTS_GPT_MODEL` | `GPT_weights_v2/Plana-e15.ckpt` | GPT 权重（相对 api_v2 工作目录） |
| `PLANA_TTS_SOVITS_MODEL` | `SoVITS_weights_v2/Plana_e16_s208.pth` | SoVITS 权重（同上） |
| `PLANA_TTS_TIMEOUT` | `120` | 合成请求超时（秒） |
| `PLANA_BGM_SR` | `48000` | 推流采样率（须与手机端一致） |

### 代码内常量

- `PlanaServer/ai_main.py` 顶部：`SPEAK_LOOP_ENABLED`（问候循环开关，**仓库默认 False = 诊断模式，只跑动作编排不出声**，改成 True 后每 15 秒随机说一句日语问候）、`SPEAK_INTERVAL_SEC`、口型参数（`LIP_SHAPE`/`LIP_GAIN` 等）、动作池 `MOTION_REPERTOIRE`
- `PlanaServer/godot_ar/receiver.gd` 顶部：环境光自动染色、地面贴合平滑、手部关键点叠加等开关
- `PlanaServer/relay/tts_client.py` 顶部：TTS 全部配置（均可用上表环境变量覆盖）

## WebSocket 协议

单端口 8765，按 URL 路径区分角色：

| 路径 | 角色 | 方向 |
|---|---|---|
| `/phone` | iPhone 发布传感器帧 | 手机 → 中继 |
| `/sensor` | Godot / hand_tracker 订阅传感器帧 | 中继 → 订阅者 |
| `/publish` | Godot 发布渲染回传画面 | Godot → 中继 |
| `/subscribe` | iPhone 订阅回传画面 | 中继 → 手机 |
| `/audio` | 手机音频（上行麦克风 / 下行 TTS 与 model_pos） | 双向 |
| `/control` | Python 指令总线（表情、口型、动作流、npz 播放） | 双向 |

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
```

Godot 还会以约 10 Hz 上报 `model_pos`（模型发声点世界坐标），中继转给手机驱动空间音频。

## 常见问题

- **手机连不上**：确认手机与 PC 同一局域网、地址是 `ws://<PC 局域网 IP>:8765`、防火墙放行了 Python。
- **没有语音**：① GPT-SoVITS 未启动（先于 server.py 启动）；② 权重热加载失败——看 server.py 日志里的 `tts: gpt/sovits weights loaded`；③ 问候循环默认关闭（`ai_main.py` 的 `SPEAK_LOOP_ENABLED = False`），改 True 才会说话。
- **角色不动**：`ardy_api_server.py` 未启动（首次加载约 1 分钟）；或 Godot 未接入 `/control`（此时 ARDY 自动暂停）。
- **8765 端口**：同一时刻只能有一个程序监听 8765（`server.py` 是唯一中继）。
- **模型缺失**：Godot 工程从 `godot_ar/scene.glb` 加载角色（仓库已含）；换模型用 `PlanaModel/` 里的 Blender 源文件重新导出 glTF。

## Roadmap

- 接入 LLM 对话（麦克风上行 + Qwen3-ASR 语音识别，链路已就绪）
- 更多表情与材质打磨（见 [PlanaServer/TODO.md](PlanaServer/TODO.md)）
