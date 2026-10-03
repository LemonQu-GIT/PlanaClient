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

- **关节轴 gizmo**：22 个映射关节（`ardy_motion_client.gd::BONE_MAP`）处绘制 XYZ 旋转轴（红X/绿Y/蓝Z，无深度测试、透过身体可见），灰白细线是骨架连线。左键点击屏幕距离最近的关节选中（或右侧列表选择）。
- **关节旋转**：右侧面板三个 SpinBox，单位度、相对 rest 的局部欧拉角（0 = 自然 rest）。主目标 DEF 骨直接写局部旋转，附属目标（ORG-*/MCH-*/EXTRA，含头发 MCH 链）经 `ArdyMotionClient.sync_from_primary_targets()` 与主目标保持全局一致。
- **根位移**（米，ardy 单位）作用于 MotionAnchor，与播放路径同一比例（`TARGET_MODEL_HEIGHT/1.68`）；**整体旋转**在导出时叠加进所有骨的 R_T 并决定 `global_root_heading`。
- **保存 npz…**：默认存到 `PlanaServer/motions/`。格式与 ardy `generate.py` 一致（`global_rot_mats/local_rot_mats/root_positions/smooth_root_pos/foot_contacts/global_root_heading/fps/text`，20 帧 @20fps 相同帧静态循环）。默认**不含 posed_joints**——播放端的腿部 IK 以“踝相对第一帧的位移”为锚点，静止姿势的位移恒为 0 会把编辑过的腿拉回 rest 踝位；缺该键时 IK 自动跳过、腿走纯旋转传递（精确往返），`visualize.py` 缺该键会自行 FK，不受影响。
- **回放校验**：把当前姿势写成临时 npz 后走 `load_npz_loop` 完整重定向管线（含腿部 IK 的真实效果）；**播放 npz…** 可打开任意 ardy npz（如 `motions/dance.npz`）与手调姿势对照。两者进行时编辑被暂停，“停止回放”恢复。
- 视角：左键选关节、右键拖动旋转、滚轮缩放、中键平移、Esc 退出。

headless 测试（往返精度 / npz 格式 / FK 一致性 / 附属骨同步）：

```powershell
PlanaServer/engine/Godot_v4.7.2-stable_win64.exe --headless --path PlanaServer/godot_ar --script res://_test_pose_editor.gd
```

导出公式（`ardy_motion_client.gd::export_source_rotations`）：播放公式 `G_T = R_T · R_swing · G_S` 反解为 `R_T = G_T · G_S⁻¹ · R_swing⁻¹`，G_T 取主目标骨当前全局（骨架系）；cskel27 关节坐标来自 `ardy_cskel27.gd`（`E:\ardy\ardy\assets\skeletons\cskel27\joints.p`）。
