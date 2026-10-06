# PlanaClient Spatial Receiver

Godot 4 client for the existing `PlanaServer` WebSocket stream.

## Run

1. Start the Python receiver from the parent folder:

   ```powershell
   python server.py
   ```

2. Open this folder in Godot 4 and run the project.
3. Configure the iPhone app to connect to `ws://YOUR_PC_LAN_IP:8765`.

The Godot client accepts the same packet as `viewer.py`: 4-byte big-endian metadata length, JSON metadata, JPEG camera bytes, then little-endian float32 depth in meters.

## Controls

- `R`: reset the virtual camera orientation.
- `Esc`: quit.

The receiver now renders the Blender scene as an AR overlay. Export `purana-new.blend` from Blender as glTF 2.0 (`.glb`) and place the result at `godot_receiver/scene.glb`. Godot loads that scene once at startup, displays the live JPEG camera frame behind it, and updates the `Camera3D` from `camera.pose.position` and `camera.pose.quaternion` on every frame. Depth is ignored.

The Blender export and the phone pose must use the same world origin, scale, and handedness. If the scene appears mirrored, rotated, or offset, correct the export transform or the sender's pose conversion; do not re-enable depth for alignment. Without `scene.glb`, the receiver still starts and shows the camera feed with a `missing scene.glb` status.

Run it from the repository root:

```powershell
python server.py
& .\engine\Godot_v4.7.2-stable_win64.exe --path .\godot_receiver
```

Use the existing iPhone sender as the WebSocket client. The phone and PC must be on the same network, and the sender should connect to the PC's LAN address on port `8765`.

Mouse controls operate on the imported model: left-drag moves it, right-drag rotates it, and the mouse wheel scales it. Press `R` to reset the model transform and `Esc` to quit. The camera image is the full-window background; `received/latest.jpg` is used until the first live frame arrives.

## Pose Editor（姿势调试编辑器）

独立调试场景（不影响 AR 主流程），用于手调模型姿势并把结果导出成 ardy 格式的 `.npz`：

```powershell
# 仓库根目录
python run_pose_editor.py
# 或
PlanaServer/engine/Godot_v4.7.2-stable_win64.exe --path PlanaServer/godot_ar res://pose_editor.tscn
```

- **关节轴 gizmo**：22 个映射关节（`ardy_motion_client.gd::BONE_MAP`）处绘制 XYZ 旋转轴（红X/绿Y/蓝Z，无深度测试、透过身体可见）+ 每根轴一个以关节为圆心、位于轴垂直平面的**旋转圈**（未选中淡显、选中加亮、拖拽中的轴全亮并叠加白色扫过弧线），灰白细线是骨架连线。左键点击屏幕距离最近的关节选中（或右侧列表选择）。
- **关节旋转**：两种方式——① 选中关节后直接拖 gizmo 轴手柄（Blender 式：抓取红/绿/蓝轴拖动，鼠标被捕获可无限拖，松开左键结束；抓取段从轴的 30% 处起，靠关节中心的点击留给选择）；② 右侧面板三个 SpinBox，单位度、相对 rest 的局部欧拉角（0 = 自然 rest）。两者共用同一份数据。主目标 DEF 骨直接写局部旋转，附属目标（ORG-*/MCH-*/EXTRA，含头发 MCH 链）经 `ArdyMotionClient.sync_from_primary_targets()` 按播放公式同步（每根目标骨套**自己的** rest/swing 框架，rest 状态下同步是零操作——不能对齐主目标全局，否则头发/衣物锚点一启动就被扭歪）。
- **根位移**（米，ardy 单位）作用于 MotionAnchor，与播放路径同一比例（`TARGET_MODEL_HEIGHT/1.68`）；**整体旋转**在导出时叠加进所有骨的 R_T 并决定 `global_root_heading`。
- **保存 npz…**：默认存到 `PlanaServer/motions/`。格式与 ardy `generate.py` 一致（`global_rot_mats/local_rot_mats/root_positions/smooth_root_pos/foot_contacts/global_root_heading/fps/text`，20 帧 @20fps 相同帧静态循环）。默认**不含 posed_joints**——播放端的腿部 IK 以“踝相对第一帧的位移”为锚点，静止姿势的位移恒为 0 会把编辑过的腿拉回 rest 踝位；缺该键时 IK 自动跳过、腿走纯旋转传递（精确往返），`visualize.py` 缺该键会自行 FK，不受影响。
- **回放校验**：把当前姿势写成临时 npz 后走 `load_npz_loop` 完整重定向管线（含腿部 IK 的真实效果）；**播放 npz…** 可打开任意 ardy npz（如 `motions/dance.npz`）与手调姿势对照。两者进行时编辑被暂停，“停止回放”恢复。
- **npz 回放语义（主文件同样适用）**：npz 循环回放期间动作**无条件接管头颈**——期间收到的 `set_head_look`/`set_eyesight` 只记录、退出回放后恢复，头部限位也跳过（离线 npz 是选定内容，与 pose_editor 回放一致）。此前大脑在 npz 播放中下发 `set_eyesight` 会把头颈归属夺走，头冻结不再跟随 npz。
- **撤销/恢复**：Ctrl+Z 撤销、Ctrl+Y（或 Ctrl+Shift+Z）恢复，最多 64 步。整姿势快照（所有关节欧拉 + 根位移 + 整体旋转），回放期间不可撤销。SpinBox 拖动产生的连续微调按 0.8s 时间窗合并为一步，gizmo 拖拽开始即记一步；快捷键在 `_input()` 拦截（先于 GUI），避免 SpinBox 聚焦时 Ctrl+Z 被 LineEdit 的文本撤销吃掉。
- 视角：左键选关节/抓轴拖转、右键拖动旋转、滚轮缩放、中键平移、Esc 结束拖拽或退出。
- **窗口**：启动即横屏（1500×900）并禁用项目的 canvas_items 画布拉伸（`CONTENT_SCALE_MODE_DISABLED` + `ASPECT_EXPAND`），可任意比例缩放/最大化，右侧面板跟随。

headless 测试（往返精度 / npz 格式 / FK 一致性 / 附属骨同步）：

```powershell
PlanaServer/engine/Godot_v4.7.2-stable_win64.exe --headless --path PlanaServer/godot_ar --script res://_test_pose_editor.gd
```

导出公式（`ardy_motion_client.gd::export_source_rotations`）：播放公式 `G_T = R_T · R_swing · G_S` 反解为 `R_T = G_T · G_S⁻¹ · R_swing⁻¹`，G_T 取主目标骨当前全局（骨架系）；cskel27 关节坐标来自 `ardy_cskel27.gd`（`E:\ardy\ardy\assets\skeletons\cskel27\joints.p`）。

## 布料 C++ 内核（ClothSolver GDExtension）

衣物布料（`skirt_cloth.gd`）的重循环——Verlet 积分 / PBD 距离投影 / 身体与手部碰撞 / 法线重算——在 C++ GDExtension `ClothSolver` 中运行（headless 实测：skirt 0.85ms、acc hair 0.08ms、Jacket 全量 1.18 万质点 0.76ms 每帧，比 GDScript 快 6~21 倍）。扩展缺失时**自动回退**纯 GDScript 路径（行为一致、慢），也可用 `"use_cpp": false` 强制关闭。

- 源码：`PlanaServer/cloth_ext/`（`SConstruct` + `src/`）；产物：`godot_ar/bin/libplana_cloth.windows.editor.x86_64.dll` + `plana_cloth.gdextension`
- 工具链、godot-cpp 上游与构建产物不进库（见根 `.gitignore`）

### 构建

依赖：**scons**（`pip install scons`，任意 python 环境）+ **MinGW-w64 GCC 16+**（[mingw-builds](https://github.com/niXman/mingw-builds-binaries/releases)，选 `x86_64-*-posix-seh-*` 版）。工具链三选一：解压到 `cloth_ext/mingw64/`；或放任意位置后设环境变量 `CLOTH_MINGW_BIN` 指向其 `bin`；或加入 `PATH`。

```bash
# Git Bash，cloth_ext 目录下
./build.sh                          # editor 目标（日常开发用）
./build.sh target=template_release  # 导出正式包前需要
```

DLL 输出到 `godot_ar/bin/`。构建默认使用与运行引擎精确同版本的 API 定义 `cloth_ext/extension_api.json`（已入库）；升级 Godot 版本后需重新导出：`Godot --headless --dump-extension-api`。

### 新 clone 首次运行

`.godot/` 不进库，运行模式因此不知道要加载哪些 GDExtension——先跑一次编辑器扫描生成扩展清单：

```powershell
PlanaServer/engine/Godot_v4.7.2-stable_win64.exe --headless --editor --quit --path PlanaServer/godot_ar
```

没构建 DLL 也能跑：布料自动回退 GDScript（明显变卡，启动日志有 "ClothSolver 未加载" 提示行）。

### headless 测试与基准

```powershell
# 布料回归（胶囊碰撞/捏合抓取/钉扎跟随/抬腿防穿模等）
PlanaServer/engine/Godot_v4.7.2-stable_win64.exe --headless --path PlanaServer/godot_ar --script res://_test_cloth_harness.gd
# GDScript vs C++ A/B 计时与位置偏差（含 Jacket 全量可行性）
PlanaServer/engine/Godot_v4.7.2-stable_win64.exe --headless --path PlanaServer/godot_ar --script res://_bench_cloth_ab.gd
```
