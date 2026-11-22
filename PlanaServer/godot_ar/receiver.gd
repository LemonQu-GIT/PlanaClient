extends Control

# 主控制器（协调层）：负责组装各模块并驱动帧循环，具体逻辑见各模块：
#   ar_shaders.gd       着色器源码
#   depth_data.gd       深度解码与采样
#   pose_tracker.gd     ARKit 位姿坐标系转换与积分
#   sensor_client.gd    /sensor 传感器 WebSocket（图像/深度/位姿原始帧）
#   hand_client.gd      手部追踪 WebSocket + 手部碰撞球同步
#   control_client.gd   /control 控制 WebSocket（Python 下发表情等指令）
#   frame_publisher.gd  渲染画面 JPEG 回传
#   model_stage.gd      模型加载/等比缩放/变换/地面阴影/Halo 浮动
#   occlusion_manager.gd 深度遮挡材质与深度纹理
#   dof_controller.gd   摄像头背景景深

const HAND_OVERLAY_SCRIPT := preload("res://hand_overlay.gd")
const CHARACTER_CONTROLLER_SCRIPT := preload("res://character_controller.gd")
const SKIRT_CLOTH_SCRIPT := preload("res://skirt_cloth.gd")
const SPRING_BONES_SCRIPT := preload("res://spring_bones.gd")
const DIALOG_BUBBLE_SCRIPT := preload("res://dialog_bubble.gd")

# 拆分出的模块（preload 引用，避免依赖 class_name 全局缓存）
const SensorClientScript := preload("res://sensor_client.gd")
const HandClientScript := preload("res://hand_client.gd")
const ControlClientScript := preload("res://control_client.gd")
const FramePublisherScript := preload("res://frame_publisher.gd")
const DepthDataScript := preload("res://depth_data.gd")
const PoseTrackerScript := preload("res://pose_tracker.gd")
const ModelStageScript := preload("res://model_stage.gd")
const ArdyMotionClientScript := preload("res://ardy_motion_client.gd")
# 动作流源：SOMA 直发（set_soma_frames，23 驱动骨"T-pose→当前"世界增量）。
# ardy SOMA 模型与 MotionBricks 都发这套协议，零点同为 somaskel77 标准 T-pose。
# npz 回放（play_npz / DEBUG_ARDY_NPZ）也用同一格式（soma_frames.save_delta_npz）。
const DEBUG_ARDY_NPZ := ""  # 填 npz 路径 = 启动即循环播放（重定向调试开关）；空 = 走实时流
const OcclusionManagerScript := preload("res://occlusion_manager.gd")
const DofControllerScript := preload("res://dof_controller.gd")
const AmbientLightEstimatorScript := preload("res://ambient_light_estimator.gd")
const KeyLightDetectorScript := preload("res://key_light_detector.gd")
const CastShadowControllerScript := preload("res://cast_shadow_controller.gd")
const HaloGlowScript := preload("res://halo_glow.gd")
const SelfShadowScript := preload("res://self_shadow_controller.gd")
const StoryDataScript := preload("res://story_data.gd")
const ModelProfilesLib := preload("res://model_profiles.gd")

const DEFAULT_FOV_DEGREES := 60.0
# 旧版 iPhone 应用不发原始分辨率时的回退（现役 LiDAR 机型 capturedImage 均为 1920x1440）
const FALLBACK_RAW_IMAGE_WIDTH := 1920.0

# 是否在摄像头画面上绘制手部关键点蓝线（hand_overlay）；运行时也可调 hand_overlay.set_draw_enabled()
const SHOW_HAND_OVERLAY := false

# 环境色温自动估计：定期把摄像头帧缩成小图取平均色，经亮度归一后作为模型全局染色，
# 指数平滑避免画面内容突变导致颜色跳变。关掉后可回退到手动指定的 AMBIENT_TINT_FALLBACK。
const AMBIENT_AUTO_ENABLED := true
const AMBIENT_TINT_FALLBACK := Color(0.9, 0.87, 0.72)  # 手动模式下的暖色示例
const AMBIENT_SAMPLE_INTERVAL := 0.5                   # 采样间隔（秒）
const AMBIENT_SMOOTH := 0.8                            # 每次采样向目标色趋近的比例
const AMBIENT_SATURATION := 0.5                       # 染色饱和度折减，1.0 = 直接用画面平均色

# 地面贴合平滑（model_position.y 由深度反投影驱动）
const GROUND_SMOOTH := 0.3           # 地面高度平滑系数（每帧趋近比例）
const GROUND_MAX_STEP := 0.05        # 每帧允许的最大高度变化（米），防止遮挡时瞬移
const GROUND_JUMP_REJECT := 0.3      # 单帧高度跳变超过此值视为遮挡，仅按最大步进逼近
# 贴地参数运行时可覆盖（run_video_export 导出时放缓连续贴地，见 set_ground_tracking；
# 空载荷 / story_reset 恢复常量默认）。实时串流与编辑器预览不受影响。
var _ground_smooth := GROUND_SMOOTH
var _ground_max_step := GROUND_MAX_STEP
var _ground_jump_reject := GROUND_JUMP_REJECT

# 环境光照（色温自动染色 + 溢色补光）运行时可关（run_video_export 导出时关闭，
# 见 set_ambient_light；空载荷 / story_reset 恢复默认开）。不影响关键光/投影阴影。
var _ambient_light_enabled := true

# 鼠标拖拽移动速度（米/像素）
const DRAG_FORWARD_SPEED := 0.003    # 前后方向（主要）
const DRAG_LATERAL_SPEED := 0.0025   # 左右方向（辅助）

# 每个目标网格都是一个独立的布料任务（已迁入 model_profiles.gd 的 per-model
# cloth_tasks：普拉娜 skirt/Jacket/acc hair/acc shirt，阿罗娜 Arona Hair/Skirt）。
# surface（默认 0）：被模拟的表面索引，其余表面全部变跟随面。普拉娜 acc shirt
# 必须为 1——其 surf0 是 18 顶点的制服结下衬补丁，领结+飘带整体在 surf1。
# sample_cell（米）：>0 = 抽稀模拟（大网格头发/外套必开）；simulation_interval
# （秒）>0 = 固定步长；rest_normal_blend 缓解抽稀后 toon 明暗锯齿（头发 0.5 左右）。

# 模块实例
var sensor_client := SensorClientScript.new()
var hand_client: HandClientScript
var control_client := ControlClientScript.new()
var frame_publisher := FramePublisherScript.new()
var depth_data := DepthDataScript.new()
var pose_tracker := PoseTrackerScript.new()
var model_stage := ModelStageScript.new()
var occlusion: OcclusionManagerScript
var ambient_estimator  # 环境溢色估计（ambient_light_estimator.gd）
var key_light_detector  # 三渲二关键光源检测（key_light_detector.gd）
var story_light := {}  # 剧情自定义光源（set_story_light 下发；空 = 自动检测）
var cast_shadow  # 模型投影阴影（cast_shadow_controller.gd）
var halo_glow  # Halo 辉光（halo_glow.gd）
var self_shadow  # MMD 自己影（self_shadow_controller.gd，light-view 深度图）
var dof: DofControllerScript

# UI 与渲染节点
var started_at := 0.0
var export_mode := false   # 离线视频导出模式（run_video_export.py）：线上链路全部停用
var _export_canvas := Vector2i.ZERO   # 导出画布（请求指定；ZERO=默认 1080x1920）
var frames := 0
var last_error := ""
var camera_texture: ImageTexture
var latest_image := Image.new()
var virtual_camera := Camera3D.new()
# 回放地平线：剧情回放事件带 up（录制里哪根轴朝上）时，相机挂到这个反向旋转的
# 父节点下——录制位姿与深度反投影一起转到"+Y 就是录制的上"的世界，模型重新站直。
var horizon_frame := Node3D.new()
var replay_horizon := StoryDataScript.HORIZON_DEFAULT
var world_root := Node3D.new()
var preview_viewport := SubViewport.new()
var model_view := TextureRect.new()
var camera_view := TextureRect.new()
var status_label := Label.new()
var hand_overlay: Control
var dialog_bubble  # 头顶冒泡对话框（dialog_bubble.gd，AI 说话台词）
# 串流合成视口：整个 AR 画面（背景+相机+模型+覆盖层）的渲染目标，分辨率只由
# 手机端下发的回传长边决定，与桌面窗口大小彻底解耦；桌面窗口只是它的显示面
var stream_viewport: SubViewport
var stream_display := TextureRect.new()  # 串流画面在桌面窗口里的预览显示面

# 角色动画 / 物理模拟
var character_controller  # 角色控制器（character_controller.gd 的实例）
var motion_client  # ARDY 实时动作流客户端（ardy_motion_client.gd，Python 经 /control 推帧）
var cloth_simulators: Array = []  # 仍使用布料模拟的对象
var spring_simulator  # 头发/大衣/配饰共享的弹簧骨模拟器

# npz 循环回放期间的注视挂起：回放前的 look_enabled / eyesight_mode，退出回放后
# 恢复。回放中收到的 set_head_look/set_eyesight 只记录到这里（否则大脑在 npz
# 播放中下发 set_eyesight 会把头颈归属夺走，头冻结不再跟随 npz）。
var _npz_look_saved := {}
# npz 回放期间头颈是否交给注视系统（剧情模式 story_player.py 的 set_npz_look_capture
# 命令打开；默认 false = 主程序语义，npz 完全接管头颈）
var npz_look_capture := false
# 剧情模式（npz_look_capture）下的注视意图，由 set_eyesight 更新：
#   "look" = 注视系统接管头颈（gaze/up/down/left/right）
#   "idle" = 视线冻结（注视停写，头保持）
#   "npz"  = 用动作 npz 自带的头部转向（注视完全让位）
# 动作 npz 切换 / 重进回放时按它重新落一次头颈归属；非剧情模式不使用。
var npz_look_intent := "look"
# 切到 "npz" 意图时要用的渐变秒数（视线事件的 fade；-1 = 立刻交还头颈）。
# 只对**这一次**交还生效，应用后清回 -1。
var npz_look_intent_fade := -1.0

# 编辑器（未追踪到 AR 位姿时）的环视视角
var editor_target := Vector3(0.0, 0.0, -2.0)
var editor_yaw := 0.0
var editor_pitch := 0.08
var editor_distance := 3.0
var orbit_dragging := false
var pan_dragging := false
var view_initialized := false

# 地面贴合状态
var ground_y := 0.0
var ground_y_ready := false
var _story_track_needs_ground := false   # 剧情位置轨道移动了模型（x/z 变了）→ 触发重新贴地
# 剧情位置事件的 y（相对地面的高度偏移，如坐在床/椅上）：贴地写入模型 y 时必须
# 叠回这个偏移，否则"回放轨道在场、首帧贴地锁先于位置事件"的时序会把 y 整个
# 吞掉——编辑器回放预览每帧按 ground_y + 事件 y 合成模型高度，最终渲染却只剩
# ground_y，表现为"预览摆好的位置，导出/正式播放整体偏高一个事件 y"。
var _story_y_offset := 0.0

# 环境色温估计状态
var _ambient_tint := Color(1.0, 1.0, 1.0)
var _ambient_timer := 0.0

# 模型位置上报（手机端空间音频声源坐标，ARKit 世界坐标）
const MODEL_POS_INTERVAL := 0.1  # 上报间隔（秒），10Hz 对缓慢移动的模型足够
var _model_pos_timer := 0.0
var _voice_bone_idx := -1
var _voice_bone_resolved := false

# ---- 多模型实例表（2026-11-21，见 model_profiles.gd）----
# characters[id] -> bundle 字典：
#   id / profile / model_stage / character_controller / motion_client /
#   cloth_simulators / spring_simulator / ground_y / ground_y_ready /
#   story_y_offset / voice_bone_idx / voice_bone_resolved
# 主模型（primary，命令缺省目标）的字段与上面同名成员变量指向同一批对象——
# 旧的单模型代码路径（拖拽/贴地/剧情/导出/投影阴影/辉光）原样工作；
# 其余模型按 bundle 循环驱动，命令经 "model" 字段路由。
var characters := {}
var primary_id := ModelProfilesLib.PLANAR_ID
var _drag_id := ""   # 拖拽/滚轮当前作用的目标模型（按下时按屏幕投影最近选取）


func _ready() -> void:
	started_at = Time.get_ticks_msec() / 1000.0
	# 导出模式必须最先判定：_build_preview 会摆编辑器轨道机位，pose_tracker 又以
	# "首个位姿帧那一刻的机位"为参考系基准——导出时相机必须停在原点等位姿，
	# 否则整条录制轨迹相对编辑器预览整体偏移一个轨道机位（模型小一半、位置偏后）
	var export_request := _export_request_path()
	export_mode = export_request != ""
	if export_mode:
		# 导出画布在 _build_interface 前生效：请求里带画布尺寸（与回放录制同
		# 分辨率）+ 按该几何重算的深度 UV 裁剪补偿（遮挡/贴地/投影都吃它）
		_apply_export_request_canvas(export_request)
	_build_interface()
	_build_preview()
	_build_hand_overlay()
	_build_dialog_bubble()
	if export_request == "":
		sensor_client.frame_received.connect(_on_sensor_frame)
		sensor_client.touch_received.connect(_on_touch_message)
		sensor_client.settings_received.connect(_on_stream_settings)
		sensor_client.connect_socket()
		control_client.command_received.connect(_on_control_command)
		control_client.connect_socket()
	hand_client = HandClientScript.new()
	hand_client.setup(hand_overlay, depth_data, virtual_camera, preview_viewport)
	if export_request == "":
		hand_client.connect_socket()
	# 摸头互动：把手部关键点世界坐标的获取方式注入角色控制器（每个模型一份）
	for id in characters:
		var cc = characters[id]["character_controller"]
		if cc != null:
			cc.hand_points_provider = hand_client.get_world_points
			# 视线看手（set_eyesight hand/Lhand/Rhand）：掌心锚点获取方式
			cc.hand_look_provider = hand_client.get_hand_anchors
			# 戳一戳检测：食指尖位置/伸直判定获取方式
			cc.hand_index_provider = hand_client.get_index_tips
	if export_request != "":
		# 离线视频导出模式（run_video_export.py）：不连任何线上服务，场景树
		# 由 export_controller 暂停并逐帧驱动（传感器帧/手部/剧情指令都由它注入）
		# export_controller.gd 不入库（本地调试组件）：顶层 preload 会让新 clone
		# 编译失败，因此在导出分支内按需加载
		var controller_script: GDScript = load("res://export_controller.gd")
		if controller_script == null:
			push_error("res://export_controller.gd 缺失：离线视频导出组件（本地工具，不入库）")
			return
		var controller: Node = controller_script.new()
		controller.name = "ExportController"
		# 先 setup 再入树：_ready（建 WS 连接、暂停场景树）要用到 setup 的结果
		controller.setup(self, export_request)
		add_child(controller)
		return
	frame_publisher.setup(self, stream_viewport)
	frame_publisher.connect_socket()
	RenderingServer.frame_post_draw.connect(_on_frame_post_draw)
	set_process(true)
	set_physics_process(true)


## 离线视频导出的请求文件路径：引擎命令行 user args 带 --plana-export=<路径>。
static func _export_request_path() -> String:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--plana-export="):
			return arg.substr("--plana-export=".length())
	return ""


## 导出画布（请求里编排器按回放录制分辨率写好的 canvas 字段）：
## stream_viewport 用它当尺寸，深度 UV 裁剪补偿按同几何重算。
## 无该字段（旧编排器）保持默认 1080x1920 + 类常量，行为不变。
func _apply_export_request_canvas(request_path: String) -> void:
	var file := FileAccess.open(request_path, FileAccess.READ)
	if file == null:
		return
	var parsed: Variant = JSON.parse_string(file.get_as_text())
	if not parsed is Dictionary:
		return
	var canvas: Dictionary = parsed.get("canvas", {}) if parsed.has("canvas") else {}
	var w := int(canvas.get("w", 0))
	var h := int(canvas.get("h", 0))
	if w > 0 and h > 0:
		_export_canvas = Vector2i(w, h)
	var scale: Variant = canvas.get("depth_uv_scale", null)
	if scale is Array and (scale as Array).size() >= 2:
		depth_data.uv_scale = Vector2(float(scale[0]), float(scale[1]))


## 导出模式专用的手动步进：按固定 delta 跑一遍"物理链 + 每帧链"，模拟与
## 输出帧严格 1:1（正常运行的实时驱动见 _process / _physics_process）。
func step_frame(delta: float) -> void:
	_physics_process(delta)
	_process(delta)


func _build_interface() -> void:
	# 串流合成视口：整个 AR 画面画在这个独立分辨率的 SubViewport 里（手机端
	# 下发回传设置时经 _resize_stream_viewport 重建），桌面窗口大小不再影响
	# 串流分辨率；窗口里只放一个预览显示面 + HUD
	stream_viewport = SubViewport.new()
	stream_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	stream_viewport.transparent_bg = true   # 双通道导出：FG 通道抓模型层需要透明底
	                                        # （合成时 camera_view 全覆盖，常态不可见）
	add_child(stream_viewport)
	_resize_stream_viewport()

	var background := ColorRect.new()
	background.name = "Backdrop"   # 双通道导出（export_controller）按名字切可见性
	background.color = Color("#080b10")
	background.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	background.mouse_filter = Control.MOUSE_FILTER_IGNORE
	stream_viewport.add_child(background)

	camera_view.name = "LiveCamera"
	camera_view.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	camera_view.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	camera_view.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	camera_view.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR
	camera_view.modulate = Color.WHITE
	camera_view.mouse_filter = Control.MOUSE_FILTER_IGNORE
	camera_view.visible = true
	stream_viewport.add_child(camera_view)
	camera_texture = ImageTexture.create_from_image(Image.create(1, 1, false, Image.FORMAT_RGB8))
	camera_view.texture = camera_texture
	dof = DofControllerScript.new()
	dof.build(camera_view, virtual_camera, DepthDataScript.DEPTH_UV_ROTATION)

	# 模型层显示节点：透明 SubViewport 渲染的模型经它合成到背景上，材质挂模型
	# 层景深（dof.build_model_layer）。不用 SubViewportContainer 直接显示，是因为
	# 合成结果需要过一道 canvas_item 着色器才能参与景深模糊
	model_view.name = "ModelView"
	model_view.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	model_view.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	model_view.stretch_mode = TextureRect.STRETCH_SCALE
	model_view.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR
	model_view.mouse_filter = Control.MOUSE_FILTER_IGNORE
	stream_viewport.add_child(model_view)

	# 桌面显示面：把串流视口画面铺进窗口（串流画布与设计画布同为 9:16，不会
	# 出现内层信箱），只做本地预览，与串流分辨率无关
	stream_display.name = "StreamDisplay"
	stream_display.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	stream_display.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	stream_display.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	stream_display.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR
	stream_display.mouse_filter = Control.MOUSE_FILTER_IGNORE
	stream_display.texture = stream_viewport.get_texture()
	add_child(stream_display)

	# 左上角极简 HUD（NVIDIA 风格）：单行小字 = 状态 / FPS / 手数，黑描边保证亮背景下可读。
	# 挂在根视口（桌面调试信息），不进串流画面
	status_label.position = Vector2(10, 8)
	status_label.add_theme_font_size_override("font_size", 14)
	status_label.add_theme_color_override("font_color", Color("#8ef0c7"))
	status_label.add_theme_constant_override("outline_size", 4)
	status_label.add_theme_color_override("font_outline_color", Color(0.0, 0.0, 0.0, 0.55))
	status_label.text = "Disconnected"
	add_child(status_label)


func _build_preview() -> void:
	preview_viewport.transparent_bg = true
	preview_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	preview_viewport.size = _canvas_size()
	preview_viewport.msaa_3d = Viewport.MSAA_4X
	# SubViewport 挂在根节点下只负责渲染（不经容器显示），画面由 model_view 合成；
	# 尺寸每帧与串流画布同步（原 SubViewportContainer.stretch 的职责）
	add_child(preview_viewport)
	preview_viewport.add_child(world_root)
	model_view.texture = preview_viewport.get_texture()
	horizon_frame.name = "ReplayHorizon"
	world_root.add_child(horizon_frame)
	horizon_frame.add_child(virtual_camera)
	virtual_camera.current = true
	virtual_camera.fov = DEFAULT_FOV_DEGREES
	virtual_camera.near = 0.01
	virtual_camera.far = 50.0
	# 模型材质用自定义着色器计算柔和卡通明暗，不走 Godot/PBR 灯光；
	# 摄像头亮斑检测的关键光仍只用于背景投影阴影（见 cast_shadow_controller.gd）。
	# 多模型：按 --models（run_godot.py 依 config.json 的 ar.models 传 user args）
	# 各建一套模型实例；成员变量指向主模型，旧的单模型代码路径原样工作。
	var ids := _active_model_ids()
	primary_id = ids[0]
	for id in ids:
		characters[id] = _build_model_bundle(id)
	model_stage = characters[primary_id]["model_stage"]
	if model_stage.last_error != "":
		last_error = model_stage.last_error
	occlusion = OcclusionManagerScript.new()
	occlusion.setup(depth_data, depth_data.uv_rotation, depth_data.uv_scale)
	occlusion.prepare(model_stage.imported_scene)
	for id in characters:
		if id != primary_id:
			# prepare 的 materials_patched 门只对首个场景生效，其余场景直接补材质
			occlusion.patch_materials(characters[id]["model_stage"].imported_scene)

	# 环境色温和局部溢色给卡通明暗叠加柔和补光，不驱动实时投影；
	# 全局色温：默认从摄像头画面自动估计（见 _update_ambient_tint）；
	# 需要固定色温时把 AMBIENT_AUTO_ENABLED 设为 false，用 AMBIENT_TINT_FALLBACK 手动指定。
	if not AMBIENT_AUTO_ENABLED:
		occlusion.set_ambient_tint(AMBIENT_TINT_FALLBACK)
	# 局部溢色：从摄像头画面 + 深度图自动提取彩色溢色源（如被灯光照亮的绿植），
	# 色块中心经深度反投影得到世界坐标，模型靠近的一侧自动被染上对应颜色。
	ambient_estimator = AmbientLightEstimatorScript.new()
	ambient_estimator.setup(depth_data, virtual_camera, preview_viewport)
	ambient_estimator.lights_updated.connect(occlusion.set_env_lights)

	# 关键光：从摄像头画面检测很亮的区域（灯/窗户/屏幕），深度反投影出世界坐标
	# 并跨帧记忆位置，作为模型投影阴影的光源（模型挡住光源时地面/墙面出现投影）。
	key_light_detector = KeyLightDetectorScript.new()
	key_light_detector.setup(depth_data, virtual_camera, preview_viewport)
	key_light_detector.lights_updated.connect(occlusion.set_key_lights)

	if occlusion.depth_texture != null:
		dof.set_depth_texture(occlusion.depth_texture)
	dof.set_skeleton(model_stage.skeleton)
	# 模型层景深：与背景共享对焦距离/景深总量（须先于 cast_shadow.build，
	# 后者要把胶囊/相机基写进 dof.model_material）
	dof.build_model_layer(model_view, preview_viewport)

	# 模型投影阴影：把骨骼胶囊在最强关键光下的剪影投到带深度的摄像头背景上
	# （复用背景景深材质，逐帧解析骨架 → 胶囊 → 着色器 uniform）
	cast_shadow = CastShadowControllerScript.new()
	cast_shadow.build([dof.material, dof.model_material], virtual_camera, model_stage.skeleton, preview_viewport, depth_data.uv_scale)
	# Halo 辉光：掩码视口 + 合成层加法混合（须在 occlusion.prepare 之后，材质工厂才可用）
	halo_glow = HaloGlowScript.new()
	halo_glow.build(stream_viewport, camera_view, model_stage, occlusion, virtual_camera)
	halo_glow.process(_canvas_size())
	# 每个模型一套子系统（角色控制器/动作客户端/布料/弹簧骨）
	for id in characters:
		_setup_bundle_systems(characters[id])
	# MMD 自己影：轮廓线材质已随 occlusion.make_material 挂上（next_pass）；深度
	# 视口/孪生体在布料创建之后建（扫描要吃到 SkirtCloth 等布料网格，共享同一
	# ArrayMesh 资源自动跟随）。toon 关闭时控制器自动停渲并向材质广播关闭。
	if occlusion != null:
		self_shadow = SelfShadowScript.new()
		self_shadow.build(self, occlusion, characters.values(), virtual_camera)
	# 主模型的实例赋回成员变量（旧的单模型路径全部吃主模型）
	character_controller = characters[primary_id]["character_controller"]
	motion_client = characters[primary_id]["motion_client"]
	cloth_simulators = characters[primary_id]["cloth_simulators"]
	spring_simulator = characters[primary_id]["spring_simulator"]
	_drag_id = primary_id
	# 重定向调试开关：非空则启动即循环播放该 npz（走与实时流相同的重定向路径，
	# 便于对照 viser 排查映射；调试完置空即恢复实时流）。主模型专用。
	if DEBUG_ARDY_NPZ != "" and motion_client != null and FileAccess.file_exists(DEBUG_ARDY_NPZ):
		if motion_client.load_npz_loop(DEBUG_ARDY_NPZ):
			_start_npz_visual_gate()
	_apply_default_homes()
	if not export_mode:
		_update_editor_camera()


## 解析启动参数的激活模型列表：--models=plana,arona（缺省 = 仅普拉娜）。
## --primary=<id> 缺省取列表第一个。--homes 由 _apply_default_homes 单独解析。
static func _active_model_ids() -> PackedStringArray:
	var models_raw := ""
	var primary := ""
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--models="):
			models_raw = arg.substr("--models=".length())
		elif arg.begins_with("--primary="):
			primary = arg.substr("--primary=".length())
	var ids := ModelProfilesLib.parse_model_list(models_raw)
	if primary != "" and ids.has(primary):
		var ordered := PackedStringArray([primary])
		for id in ids:
			if id != primary:
				ordered.append(id)
		ids = ordered
	return ids


## 应用 --homes=id:x,z,yaw;... 的默认摆放（config.json ar.positions 经 run_godot
## 传入）。y 不在此设置（深度贴地首锁后接管）；主模型偏移也照常生效。
func _apply_default_homes() -> void:
	for arg in OS.get_cmdline_user_args():
		if not arg.begins_with("--homes="):
			continue
		for entry in arg.substr("--homes=".length()).split(";", false):
			var parts := entry.split(":")
			if parts.size() != 2 or not characters.has(parts[0]):
				continue
			var xyz := parts[1].split(",")
			if xyz.size() < 3:
				continue
			var stage = characters[parts[0]]["model_stage"]
			if stage == null or stage.imported_scene == null:
				continue
			var px := float(xyz[0])
			var pz := float(xyz[1])
			var yaw := float(xyz[2])
			stage.set_model_position(Vector3(px, stage.model_position.y, pz))
			stage.set_model_rotation(Vector3(0.0, deg_to_rad(yaw), 0.0))
			stage.mark_home()
			print("receiver: default home %s (%.2f, %.2f) yaw=%.1f" % [parts[0], px, pz, yaw])


## 构建一个模型的实例束：加载 glb、隐藏废件网格、预置运行时状态。
func _build_model_bundle(id: String) -> Dictionary:
	var profile := ModelProfilesLib.get_profile(id)
	var stage = ModelStageScript.new()
	stage.setup(world_root)
	stage.apply_profile(profile)
	stage.load_scene()
	for mesh_name in profile.get("junk_meshes", []):
		if stage.imported_scene == null:
			break
		var junk := ModelStageScript.find_mesh_instance(stage.imported_scene, str(mesh_name))
		if junk != null:
			junk.visible = false
	return {
		"id": id,
		"profile": profile,
		"model_stage": stage,
		"character_controller": null,
		"motion_client": null,
		"cloth_simulators": [],
		"spring_simulator": null,
		"ground_y": 0.0,
		"ground_y_ready": false,
		"story_y_offset": 0.0,
		"voice_bone_idx": -1,
		"voice_bone_resolved": false,
	}


## 给一个实例束装配子系统：角色控制器（注视/眨眼/摸头）、动作客户端（npz/SOMA）、
## 布料任务、弹簧骨（profile 未配 = 禁用）。摸头/戳戳事件带 model 上报。
func _setup_bundle_systems(b: Dictionary) -> void:
	var stage = b["model_stage"]
	var profile: Dictionary = b["profile"]
	if stage.skeleton == null:
		return
	var cc = CHARACTER_CONTROLLER_SCRIPT.new()
	cc.name = "CharacterController_%s" % b["id"]
	world_root.add_child(cc)
	cc.setup(stage.skeleton, virtual_camera, profile)
	cc.head_pat_started.connect(_on_head_pat_started.bind(b["id"]))
	cc.poke_started.connect(_on_poke_started.bind(b["id"]))
	b["character_controller"] = cc
	# ARDY 实时动作：Python 端（relay/ardy_motion.py）经 /control 推帧，本端
	# 缓冲/插值/重定向后驱动目标骨；无帧或停流时自动交回头部给 look_at。
	var mc = ArdyMotionClientScript.new()
	mc.setup(stage.skeleton, stage, profile)
	# 注入给 character_controller（呼吸系统读 motion_client.active 判断让位）
	cc.motion_client = mc
	# 注视归属必须和角色真实的注视状态同步（look_enabled 默认 true）：
	# motion client 自己默认 false（动作接管头颈），两者不一致时接入 ardy
	# 后动作和 look 双写头颈。起手就让 look 全权拥有头颈。
	mc.set_head_look(cc.look_enabled)
	b["motion_client"] = mc
	# 布料任务（profile.cloth_tasks；已由布料模拟覆盖的网格不再走弹簧骨）
	for task in profile.get("cloth_tasks", []):
		var mesh_name: String = task["mesh"]
		var mesh_instance := ModelStageScript.find_mesh_instance(stage.imported_scene, mesh_name)
		if mesh_instance == null:
			push_warning("receiver: 未找到 %s 网格（%s），跳过布料模拟" % [mesh_name, b["id"]])
			continue
		var cloth = SKIRT_CLOTH_SCRIPT.new()
		cloth.name = "%s_%sCloth" % [b["id"], mesh_name.replace(" ", "_")]
		world_root.add_child(cloth)
		cloth.configure(task)
		if not cloth.setup(stage.skeleton, mesh_instance):
			cloth.queue_free()
			continue
		var base_mat := mesh_instance.mesh.surface_get_material(maxi(0, int(task.get("surface", 0))))
		if base_mat is StandardMaterial3D:
			cloth.set_material(occlusion.make_material(base_mat as StandardMaterial3D, false, mesh_name))
		b["cloth_simulators"].append(cloth)
	# 弹簧骨（阿罗娜无日文名头发链 → profile 不配 = 禁用）
	var spring_cfg: Dictionary = profile.get("spring_config", {})
	if not spring_cfg.is_empty():
		var spring = SPRING_BONES_SCRIPT.new()
		spring.name = "SpringBones_%s" % b["id"]
		world_root.add_child(spring)
		spring.configure(spring_cfg)
		spring.setup(stage.skeleton)
		b["spring_simulator"] = spring


func _build_hand_overlay() -> void:
	hand_overlay = HAND_OVERLAY_SCRIPT.new()
	hand_overlay.name = "HandOverlay"
	hand_overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	hand_overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	hand_overlay.set_draw_enabled(SHOW_HAND_OVERLAY)
	stream_viewport.add_child(hand_overlay)


func _build_dialog_bubble() -> void:
	# 头顶冒泡对话框（AI 说话台词，show_dialog 命令驱动）：屏幕空间 2D Control，
	# 锚点 = 头部骨骼逐帧投影，天然始终面向镜头。挂在串流画布最顶层（手部叠加层之上）
	dialog_bubble = DIALOG_BUBBLE_SCRIPT.new()
	dialog_bubble.name = "DialogBubble"
	dialog_bubble.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	dialog_bubble.mouse_filter = Control.MOUSE_FILTER_IGNORE
	# 导出模式整棵树暂停、逐帧手动步进，气泡的 _process/弹入 tween 若跟着暂停
	# 会永远停在 modulate.a=0（show_dialog 先置 0 再淡入）→ 导出视频里气泡隐形。
	# ALWAYS 让它跟引擎帧走（live 不暂停无影响）；台词的定长消失由导出端
	# 在 t+dur 调度 hide_dialog，不依赖气泡自己的 _duration 倒计时（那是墙钟）。
	dialog_bubble.process_mode = Node.PROCESS_MODE_ALWAYS
	stream_viewport.add_child(dialog_bubble)
	var primary_bones: Array = ModelProfilesLib.get_profile(primary_id) \
		.get("dialog_head_bones", ["DEF-head", "head", "ヘッド"])
	dialog_bubble.setup(model_stage.skeleton, virtual_camera, primary_bones)
	# 串流画布比设计画布大时像素指标等比放大，保持画面内相对大小
	dialog_bubble.set_ui_scale(_stream_ui_scale())


## 摸头确认开始：上报一次 head_pat 事件（AI 端每轮循环只消费一次；带 model）。
func _on_head_pat_started(model_id: String) -> void:
	var msg := {"type": "head_pat", "model": model_id}
	if model_id == primary_id:
		msg.erase("model")   # 主模型保持旧协议（无 model 字段）
	control_client.send_message(msg)


## 戳一戳确认开始：上报一次 poke 事件（AI 端每轮循环只消费一次；带 model）。
func _on_poke_started(model_id: String) -> void:
	var msg := {"type": "poke", "model": model_id}
	if model_id == primary_id:
		msg.erase("model")
	control_client.send_message(msg)


func _process(delta: float) -> void:
	# 模型视口分辨率跟随串流画布（原 SubViewportContainer.stretch 的职责），保证
	# 1:1 像素映射——贴地/手部碰撞球都依赖 virtual_camera.unproject 的视口尺寸
	var canvas := _canvas_size()
	if preview_viewport.size != canvas:
		preview_viewport.size = canvas
		# 渲染目标随尺寸重建，旧纹理会失效成白图，必须重抓（同 halo_glow 的掩码视口）
		model_view.texture = preview_viewport.get_texture()
	for id in characters:
		characters[id]["model_stage"].update_halo(delta)
	if halo_glow != null:
		halo_glow.process(canvas)
	if _ambient_light_enabled and AMBIENT_AUTO_ENABLED:
		_update_ambient_tint(delta)
	if ambient_estimator != null and _ambient_light_enabled:
		ambient_estimator.source_image = latest_image
		ambient_estimator.update(delta)
	if key_light_detector != null:
		if story_light.is_empty():
			# 自动检测：从摄像头画面亮斑 + 深度反投影找投影光源
			key_light_detector.source_image = latest_image
			key_light_detector.update(delta)
		else:
			# 剧情自定义光源：固定位置覆盖式刷新（防止其他路径清掉灯光）
			occlusion.set_key_lights([story_light])
	if cast_shadow != null:
		cast_shadow.update(delta, occlusion.key_lights)
		# 真实投影阴影激活时调暗地面假阴影贴片，避免双重阴影
		model_stage.set_ground_shadow_opacity(0.18 * (1.0 - 0.8 * cast_shadow.strength))
	if self_shadow != null:
		self_shadow.update(delta, characters.values(), occlusion.toon_shading)
	if not export_mode:
		# 导出模式：socket 全部未连接，轮询只会做无谓的重连尝试（还可能与
		# 注入的手部数据竞争），全部跳过；其余视觉更新照常
		sensor_client.poll(delta)
		control_client.poll(delta)
	if not pose_tracker.has_pose:
		# 导出模式相机必须停在原点等位姿：pose_tracker 以"收到首帧位姿那一刻的
		# 机位"为参考系基准（initial_camera_position），编辑器回放预览正是从
		# 原点播种的——若让编辑器轨道机位（editor_target+3m）当基准，整条录制
		# 轨迹会整体偏移一个机位，导出画面里模型比预览小一半、位置偏后。
		# 地平线非默认时也不能摆轨道机位：look_at 会在相机父节点旋转之后写入
		# 本地位姿，把地平线旋转烘进参考系，等于把录制世界又转回去。
		if not export_mode and replay_horizon == StoryDataScript.HORIZON_DEFAULT:
			_update_editor_camera()
	elif pan_dragging or not ground_y_ready or _story_track_needs_ground 			or _companion_grounded_pending():
		# 只在拖拽移动模型、首次尚未贴地、或剧情位置轨道搬动了模型时，才根据
		# 深度更新模型高度（连续贴地：模型高度跟随新位置脚下的真实地面，平滑/
		# 跳变拒绝沿用现有参数不会瞬跳）；平时深度变化（如手挡在镜头前）不改。
		_apply_depth_grounding()
		_apply_depth_grounding_companions()
		_story_track_needs_ground = false
	if not export_mode:
		hand_client.poll(delta)
		frame_publisher.poll(delta)
	dof.update(delta, latest_image.get_size(), depth_data.has_data, model_stage.imported_scene != null)
	_model_pos_timer += delta
	if _model_pos_timer >= MODEL_POS_INTERVAL:
		_model_pos_timer = 0.0
		_send_model_pos()
		_send_model_pose()
	_update_hud()


func _physics_process(delta: float) -> void:
	# 手部碰撞球喂给所有模型的布料/弹簧（捏布仲裁跨布料统一处理）
	var all_cloths: Array = []
	for id in characters:
		all_cloths.append_array(characters[id]["cloth_simulators"])
	hand_client.sync_colliders(all_cloths, spring_simulator)
	# 每模型一套：动作流先写身体骨骼 → 角色控制器（注视/眨眼/呼吸）→ 弹簧骨 → 布料
	for id in characters:
		var b: Dictionary = characters[id]
		if b["motion_client"] != null:
			b["motion_client"].process_motion(delta)
		if b["character_controller"] != null:
			b["character_controller"].process_character(delta)
		if b["spring_simulator"] != null:
			b["spring_simulator"].process_spring(delta)
		for cloth in b["cloth_simulators"]:
			cloth.process_cloth(delta)


# 传感器帧：解码图像与深度，更新位姿
func _on_sensor_frame(metadata: Dictionary, image_bytes: PackedByteArray, depth_bytes: PackedByteArray) -> void:
	if image_bytes.size() > 0:
		var image := Image.new()
		if image.load_jpg_from_buffer(image_bytes) == OK:
			latest_image = image
			# 相机帧尺寸恒定：尺寸/格式没变走 update() 复用 GPU 存储，
			# set_image 每帧重新分配纹理，30fps 下是不小的驱动开销
			if camera_texture.get_width() == image.get_width() and camera_texture.get_height() == image.get_height() \
					and camera_texture.get_format() == image.get_format():
				camera_texture.update(image)
			else:
				camera_texture.set_image(image)
		else:
			last_error = "JPEG decode failed"
	var depth_meta: Variant = metadata.get("depth")
	if depth_bytes.size() > 0 and depth_meta is Dictionary:
		var dw := int(depth_meta.get("width", 0))
		var dh := int(depth_meta.get("height", 0))
		if dw > 0 and dh > 0:
			# 具体体积校验交给 DepthData.decode 按编码自行处理（压缩后体积可小于像素数）
			depth_data.update_from_bytes(depth_bytes, dw, dh, str(depth_meta.get("encoding", "float32-meters")))
			occlusion.update_depth_texture()
			dof.sync_depth_texture(occlusion.depth_texture, Vector2(depth_data.width, depth_data.height))
	_update_virtual_camera_fov(metadata)
	var position: Variant = pose_tracker.update_pose(metadata, float(metadata.get("timestamp", 0.0)), virtual_camera)
	if position != null and not view_initialized:
		editor_target = pose_tracker.integrated_position + pose_tracker.integrated_rotation * Vector3(0.0, 0.0, -2.0)
		view_initialized = true
	frames += 1


# 竖屏图像的垂直 FOV（度）由真实内参决定。fx 是原始 capturedImage（横屏
# rawWidth x rawHeight）的焦距，竖屏图像的高度对应原图的长边，因此
# vfov = 2*atan(rawWidth/2/fx)。参数无效或结果超出合理范围时返回 0。
static func compute_vertical_fov(fx: float, raw_width: float) -> float:
	if fx <= 1.0 or raw_width <= 1.0:
		return 0.0
	var vfov := 2.0 * rad_to_deg(atan(raw_width * 0.5 / fx))
	return vfov if vfov > 30.0 and vfov < 120.0 else 0.0


# 虚拟相机 FOV 自校准：写死的 60° 与真机不符（如 14 Pro 及之后主摄竖屏 ≈70°）。
# FOV 偏差会让所有深度反投影（贴地/手部碰撞球/光源定位）沿错误角度射线，
# 收敛点系统性偏离真实表面数厘米到十几厘米，且随相机俯仰角变化——表现为
# “俯视拖动时贴地、平视时脚陷进地里”。
func _update_virtual_camera_fov(metadata: Dictionary) -> void:
	var camera_meta: Variant = metadata.get("camera")
	if not camera_meta is Dictionary:
		return
	var intrinsics: Variant = camera_meta.get("intrinsics")
	if not intrinsics is Dictionary:
		return
	var values: Array = intrinsics.get("values", [])
	if values.is_empty():
		return
	var vfov := compute_vertical_fov(float(values[0]), float(camera_meta.get("rawWidth", FALLBACK_RAW_IMAGE_WIDTH)))
	if vfov > 0.0 and absf(vfov - virtual_camera.fov) > 0.01:
		virtual_camera.fov = vfov


func _on_frame_post_draw() -> void:
	frame_publisher.capture_and_send()


# 串流画布尺寸（stream_viewport 的渲染分辨率）：只由手机端下发的回传长边决定，
# 与桌面窗口大小无关；模型视口与覆盖层画布须与之一致，才能保证 unproject/贴地/
# 手部碰撞球的 1:1 像素映射
func _canvas_size() -> Vector2i:
	var sz := stream_viewport.size
	if sz.x <= 0 or sz.y <= 0:
		return Vector2i(720, 1280)
	return sz


# 串流视口分辨率：长边 = 手机端下发的回传长边（默认 1920），短边按设计画布
#（竖屏 9:16）比例推算。桌面窗口大小不参与，串流分辨率与窗口彻底解耦
func _resize_stream_viewport() -> void:
	var target: Vector2i
	if _export_canvas != Vector2i.ZERO:
		target = _export_canvas   # 导出：画布=回放录制分辨率（请求指定）
	else:
		var design := get_window().content_scale_size
		if design.x <= 0 or design.y <= 0:
			design = Vector2i(720, 1280)
		var long_side := frame_publisher.max_long_side
		target = Vector2i(
			maxi(int(round(float(long_side) * float(design.x) / float(design.y))), 1),
			long_side)
	if stream_viewport.size == target:
		return
	stream_viewport.size = target
	# 渲染目标随尺寸重建，旧纹理会失效成白图，必须重抓（同 halo_glow 的掩码视口）
	stream_display.texture = stream_viewport.get_texture()
	if dialog_bubble != null:
		dialog_bubble.set_ui_scale(_stream_ui_scale())


# 串流画布相对设计画布的缩放：覆盖层的像素指标（气泡字号/边距等）按此缩放，
# 画面内相对大小与设计分辨率一致
func _stream_ui_scale() -> float:
	var design := get_window().content_scale_size
	if design.x <= 0 or stream_viewport == null or stream_viewport.size.x <= 0:
		return 1.0
	return float(stream_viewport.size.x) / float(design.x)


# 从摄像头画面估计环境色温：小图平均色 -> 亮度归一（只取色相，不改变模型亮度）
# -> 向白色折减饱和度（防止画面里大面积彩色物体把模型染过头）-> 指数平滑应用
func _update_ambient_tint(delta: float) -> void:
	_ambient_timer += delta
	if _ambient_timer < AMBIENT_SAMPLE_INTERVAL:
		return
	_ambient_timer = 0.0
	if occlusion == null or latest_image.is_empty():
		return
	var small := latest_image.duplicate()
	small.resize(16, 16, Image.INTERPOLATE_BILINEAR)
	var r := 0.0
	var g := 0.0
	var b := 0.0
	for y in 16:
		for x in 16:
			var c: Color = small.get_pixel(x, y)
			r += c.r
			g += c.g
			b += c.b
	r /= 256.0
	g /= 256.0
	b /= 256.0
	var lum := 0.2126 * r + 0.7152 * g + 0.0722 * b
	if lum < 0.003:
		return  # 画面近乎全黑，没有色温信息，保持当前染色
	var target := Color(r / lum, g / lum, b / lum)
	target = Color.WHITE.lerp(target, AMBIENT_SATURATION)
	_ambient_tint = _ambient_tint.lerp(target, AMBIENT_SMOOTH)
	occlusion.set_ambient_tint(_ambient_tint)


# 用深度图把模型脚底贴合到场景地面上
func _apply_depth_grounding() -> void:
	if not depth_data.has_data or model_stage.imported_scene == null:
		return
	if not ground_y_ready:
		# 首锁用底带多采样估计：单点探测在近水平相机下会锁到墙面高度（=相机
		# 高度），而贴地只在"未贴地/拖动"时跑，锁错后模型就一直悬浮。
		# 导出（逐帧）与实时回放共用这里，保证和编辑器回放预览所见一致。
		var est := DepthDataScript.estimate_floor_y(
			depth_data, virtual_camera, Vector2(preview_viewport.size))
		if is_finite(est):
			ground_y = est
			ground_y_ready = true
			model_stage.set_model_position(Vector3(
				model_stage.model_position.x,
				ground_y + ModelStageScript.MODEL_GROUND_OFFSET + _story_y_offset,
				model_stage.model_position.z))
			return
	var probe := Vector3(
		model_stage.model_position.x,
		ground_y if ground_y_ready else model_stage.model_position.y,
		model_stage.model_position.z)
	if virtual_camera.is_position_behind(probe):
		return
	var screen_px: Vector2 = virtual_camera.unproject_position(probe)
	var vs := Vector2(preview_viewport.size)
	# 平视时脚底常落在视口外（视角超过半 FOV），此前直接放弃更新会让错误高度
	# 永远无法修正。钳制到视口边缘继续采样：列方向不变，地面近似平坦时边缘点
	# 的反投影高度仍是地面高度。
	var clamped_px := Vector2(
		clampf(screen_px.x, 0.0, vs.x - 1.0),
		clampf(screen_px.y, 0.0, vs.y - 1.0))
	var uv := clamped_px / vs
	var d: float = depth_data.sample(uv, DepthDataScript.DEPTH_SAMPLE_RADIUS, DepthDataScript.DEPTH_GROUND_PERCENTILE)
	if not is_finite(d):
		return
	var world := virtual_camera.project_position(clamped_px, d)
	var target_y := world.y
	if not is_finite(target_y):
		return
	# 地面必然低于相机：高于此约束的采样来自墙面/家具，拒绝（防正反馈越修越高）
	if target_y > virtual_camera.global_position.y - 0.25:
		return
	if not ground_y_ready:
		ground_y = target_y
		ground_y_ready = true
	else:
		var delta := target_y - ground_y
		if absf(delta) > _ground_jump_reject:
			delta = clampf(delta, -_ground_max_step, _ground_max_step)
		ground_y += delta * _ground_smooth
	model_stage.set_model_position(Vector3(
		model_stage.model_position.x,
		ground_y + ModelStageScript.MODEL_GROUND_OFFSET + _story_y_offset,
		model_stage.model_position.z))


## 主模型以外的模型各自的贴地（同一套逻辑，状态存 bundle；story_y_offset 恒 0）。
func _apply_depth_grounding_companions() -> void:
	for id in characters:
		if id == primary_id:
			continue
		_apply_depth_grounding_for(characters[id])


## 某个 bundle 的深度贴地（主模型走 _apply_depth_grounding，用全局状态）。
func _apply_depth_grounding_for(b: Dictionary) -> void:
	var stage = b["model_stage"]
	if not depth_data.has_data or stage.imported_scene == null:
		return
	if not b["ground_y_ready"]:
		var est := DepthDataScript.estimate_floor_y(
			depth_data, virtual_camera, Vector2(preview_viewport.size))
		if is_finite(est):
			b["ground_y"] = est
			b["ground_y_ready"] = true
			stage.set_model_position(Vector3(
				stage.model_position.x,
				est + ModelStageScript.MODEL_GROUND_OFFSET + float(b["story_y_offset"]),
				stage.model_position.z))
			return
	var probe := Vector3(
		stage.model_position.x,
		float(b["ground_y"]) if bool(b["ground_y_ready"]) else stage.model_position.y,
		stage.model_position.z)
	if virtual_camera.is_position_behind(probe):
		return
	var screen_px: Vector2 = virtual_camera.unproject_position(probe)
	var vs := Vector2(preview_viewport.size)
	var clamped_px := Vector2(
		clampf(screen_px.x, 0.0, vs.x - 1.0),
		clampf(screen_px.y, 0.0, vs.y - 1.0))
	var uv := clamped_px / vs
	var d: float = depth_data.sample(uv, DepthDataScript.DEPTH_SAMPLE_RADIUS, DepthDataScript.DEPTH_GROUND_PERCENTILE)
	if not is_finite(d):
		return
	var world := virtual_camera.project_position(clamped_px, d)
	var target_y := world.y
	if not is_finite(target_y):
		return
	if target_y > virtual_camera.global_position.y - 0.25:
		return
	if not b["ground_y_ready"]:
		b["ground_y"] = target_y
		b["ground_y_ready"] = true
	else:
		var delta := target_y - float(b["ground_y"])
		if absf(delta) > _ground_jump_reject:
			delta = clampf(delta, -_ground_max_step, _ground_max_step)
		b["ground_y"] = float(b["ground_y"]) + delta * _ground_smooth
	stage.set_model_position(Vector3(
		stage.model_position.x,
		float(b["ground_y"]) + ModelStageScript.MODEL_GROUND_OFFSET + float(b["story_y_offset"]),
		stage.model_position.z))


## 还有未完成首锁贴地的非主模型（驱动 _process 的贴地条件）。
func _companion_grounded_pending() -> bool:
	for id in characters:
		if id != primary_id and not bool(characters[id]["ground_y_ready"]):
			return true
	return false


## 按"模型半身高的屏幕投影离指针最近"选取拖拽目标模型 id。
func _pick_model_id(screen_pos: Vector2) -> String:
	var best := primary_id
	var best_d := INF
	for id in characters:
		var stage = characters[id]["model_stage"]
		if stage.imported_scene == null:
			continue
		var probe: Vector3 = stage.imported_scene.global_position \
			+ Vector3.UP * (stage.target_height * 0.5)
		if virtual_camera.is_position_behind(probe):
			continue
		var d := virtual_camera.unproject_position(probe).distance_to(screen_pos)
		if d < best_d:
			best_d = d
			best = id
	return best


## 当前拖拽/滚轮目标模型的 ModelStage（_drag_id 失效时回主模型）。
func _drag_stage() -> ModelStage:
	if characters.has(_drag_id):
		return characters[_drag_id]["model_stage"]
	return characters[primary_id]["model_stage"]


## 按 bundle 取贴地基准 [ground_y_ready, ground_y]（主模型用全局状态）。
func _ground_state_for(b: Dictionary) -> Array:
	if str(b["id"]) == primary_id:
		return [ground_y_ready, ground_y]
	return [bool(b["ground_y_ready"]), float(b["ground_y"])]


## 导出/实时播放的位姿参考系播种（剧情回放）：以录制**首帧**为参考，与编辑器
## 回放预览一致。导出从事件的 rec_t 帧起播（跳过了前面那段），若拿 rec_t 帧当参考，
## 整条录制的世界朝向会跟预览差一个"首帧→rec_t 帧"的旋转（模型方向/位置对不上）。
func seed_replay_pose(meta: Dictionary) -> void:
	pose_tracker.reset()
	_on_sensor_frame(meta, PackedByteArray(), PackedByteArray())


## 全局模型尺寸（剧情属性「模型尺寸」的倍数）：1.0 = 自动拟合的默认身高，
## 导出/实时播放与编辑器预览吃同一个值。见 ModelStage.set_size_factor。
func set_model_size_factor(factor: float) -> void:
	if model_stage != null:
		model_stage.set_size_factor(factor)
		print("receiver: model size x%.2f" % model_stage.size_factor)


## 回放地平线方向（剧情回放事件的 up，story_player / run_video_export 下发）：
## 把相机挂到反向旋转的父节点下，让录制里"朝上的那根轴"变成 +Y。模型与贴地仍以
## +Y 为上——录制世界没对准重力（刚开录 Tracking 还没 Normal / 陀螺仪漂移）导致
## 模型躺倒/歪斜时，靠它人工摆正。默认 +Y = 不旋转（旧行为完全不变）。
func set_replay_horizon(up: String) -> void:
	var mode := StoryDataScript.horizon_up(up)
	if mode == replay_horizon:
		return
	replay_horizon = mode
	horizon_frame.transform = Transform3D(
		StoryDataScript.horizon_basis(mode).inverse(), Vector3.ZERO)
	# 参考系还没建立（首帧位姿未到）：机位复位，否则首帧那一刻的编辑器机位会被
	# 当成参考系基准、把地平线旋转烘进去（等于又转回去，模型照样躺倒）。
	if not pose_tracker.has_pose_reference:
		virtual_camera.position = Vector3.ZERO
		virtual_camera.quaternion = Quaternion.IDENTITY
	# 换了"上"轴 = 地面参照整套换了：贴地复位，下一帧按新轴重新锁一次
	ground_y = 0.0
	ground_y_ready = false
	for id in characters:
		characters[id]["ground_y"] = 0.0
		characters[id]["ground_y_ready"] = false
	print("receiver: replay horizon -> %s" % mode)


# ---------- iPhone 触摸拖动：把手机屏幕拖动转成与鼠标一致的平移/旋转/缩放 ----------
var touch_active := false
var touch_last := Vector2.ZERO

func _on_touch_message(message: Dictionary) -> void:
	var action := str(message.get("action", ""))
	match action:
		"down":
			touch_active = true
			touch_last = _touch_viewport_pos(message)
			# 按下时按屏幕投影选最近的模型作为拖拽/缩放目标（多模型）
			_drag_id = _pick_model_id(touch_last)
			if int(message.get("button", 0)) == 1:
				orbit_dragging = true
			else:
				pan_dragging = true
		"move":
			if not touch_active:
				return
			var pos := _touch_viewport_pos(message)
			var relative := pos - touch_last
			touch_last = pos
			_apply_drag_motion(relative)
		"up":
			touch_active = false
			orbit_dragging = false
			pan_dragging = false
		"zoom":
			var factor := clampf(float(message.get("scale", 1.0)), 0.1, 10.0)
			var stage := _drag_stage()
			stage.set_model_scale(clampf(stage.model_scale * factor, 0.01, 100.0))


func _touch_viewport_pos(message: Dictionary) -> Vector2:
	# iPhone 发来 0..1 归一化坐标（原点左上），映射到 Godot 视口像素
	var vp_size := get_viewport().get_visible_rect().size
	return Vector2(float(message.get("x", 0.0)), float(message.get("y", 0.0))) * vp_size


func _apply_drag_motion(relative: Vector2) -> void:
	# 手机横屏时串流画面转置显示，相机也随之 roll ≈±90°（basis.x.y ≈ ±1），
	# 画面轴与屏幕轴互换：拖动轴按 roll 交换并翻转符号，拖动方向才与屏幕直觉
	# 一致；竖屏（roll≈0）保持原语义。目标 = 按下时选中的模型。
	var stage := _drag_stage()
	var roll: float = virtual_camera.global_transform.basis.x.y
	if orbit_dragging:
		if absf(roll) > 0.7:
			stage.set_model_rotation(Vector3(
				stage.model_rotation.x - relative.x * roll * 0.01,
				stage.model_rotation.y + relative.y * roll * 0.01,
				stage.model_rotation.z))
		else:
			stage.set_model_rotation(Vector3(
				stage.model_rotation.x + relative.y * 0.01,
				stage.model_rotation.y + relative.x * 0.01,
				stage.model_rotation.z))
	elif pan_dragging:
		_apply_pan_motion(relative)


func _apply_pan_motion(relative: Vector2) -> void:
	var stage := _drag_stage()
	var basis := virtual_camera.global_transform.basis
	var fwd := -basis.z
	fwd.y = 0.0
	fwd = fwd.normalized() if fwd.length() > 0.0001 else Vector3.FORWARD
	var roll: float = basis.x.y
	var offset: Vector3
	if absf(roll) > 0.7:
		# 手机横屏：画面 x 轴≈世界垂直，basis.x 水平化会退化（旧回退 RIGHT 与
		# 画面方向无关，横向拖动错乱）。此时画面 y 轴是水平的，取 -basis.y 作
		# 平移轴（屏幕左右拖=左右平移，跟手）；画面 x 位移（屏幕上下拖）没有
		# 地面投影（模型升降会被深度贴地覆盖），退而映射到 fwd 远近，保证可控
		var lateral := -basis.y
		lateral.y = 0.0
		lateral = lateral.normalized() if lateral.length() > 0.0001 else Vector3.RIGHT
		offset = lateral * (relative.y * DRAG_FORWARD_SPEED)
		offset += fwd * (relative.x * roll * DRAG_LATERAL_SPEED)
	else:
		var right := basis.x
		right.y = 0.0
		right = right.normalized() if right.length() > 0.0001 else Vector3.RIGHT
		# 垂直拖拽控制前后（主要），水平拖拽控制左右（辅助）
		offset = fwd * (-relative.y) * DRAG_FORWARD_SPEED + right * relative.x * DRAG_LATERAL_SPEED
	stage.set_model_position(stage.model_position + offset)
	stage.mark_home()   # 用户最后手动摆的位置 = "家"（recenter_model 回这里）


# ---------- iPhone 下发串流设置：只消费 return 部分（回传流），见 frame_publisher.gd ----------

func _on_stream_settings(message: Dictionary) -> void:
	frame_publisher.apply_stream_settings(message)
	# 回传长边可能变化：串流视口随之重建（模型视口在 _process 里跟随串流画布）
	_resize_stream_viewport()


# ---------- 模型位置上报：/control -> Python -> 手机 /audio，空间音频声源坐标 ----------

## 把模型发声点换算到 ARKit 世界坐标后低频上报；手机端用它 + ARKit 相机位姿
## 计算"声音相对头部"的方向。无 ARKit 位姿（编辑器模式）时跳过，手机端沿用
## 上一次位置/默认正前方。主模型保持旧协议；其余模型带 model 字段（空间音频
## 仍只吃主模型，Python 侧仅记录）。
func _send_model_pos() -> void:
	for id in characters:
		var b: Dictionary = characters[id]
		var stage = b["model_stage"]
		if stage.imported_scene == null:
			continue
		var map: Variant = pose_tracker.godot_to_arkit_map(virtual_camera)
		if map == null:
			return
		var p: Vector3 = map * _voice_origin_for(b)
		var msg := {
			"type": "model_pos",
			"p": [p.x, p.y, p.z],
		}
		if id != primary_id:
			msg["model"] = id
		control_client.send_message(msg)


## 发声点世界坐标（Godot 世界）：优先头部骨骼（跟随动作/蹲起姿态），
## 骨骼缺失时退回模型原点（脚底）沿模型朝向上移 90% 身高。
func _voice_origin_for(b: Dictionary) -> Vector3:
	var stage = b["model_stage"]
	if stage.skeleton != null:
		if not bool(b["voice_bone_resolved"]):
			b["voice_bone_resolved"] = true
			var head_bones: Array = b["profile"].get("dialog_head_bones", ["DEF-head", "head", "ヘッド"])
			for bone_name in head_bones:
				b["voice_bone_idx"] = stage.skeleton.find_bone(str(bone_name))
				if int(b["voice_bone_idx"]) >= 0:
					break
		if int(b["voice_bone_idx"]) >= 0:
			return stage.skeleton.to_global(
				stage.skeleton.get_bone_global_pose(int(b["voice_bone_idx"])).origin)
	return stage.imported_scene.global_transform * Vector3(
		0.0, stage.target_height * 0.9, 0.0)


# ---------- 模型位姿上报：/control -> Python（waypoint 记录 / go_to 导航） ----------

## 模型"脚底"位置（含 ARDY 根位移 MotionAnchor）+ 模型前方地面单位向量 +
## 用户头部位置，全部换算到 ARKit 世界系。Python 侧（world_memory.on_model_pose）
## 缓存最新一份：老师说"记住这里"就存这份脚底位置，"走到 x"就据此算局部偏移。
func _send_model_pose() -> void:
	if model_stage.imported_scene == null:
		return
	var map: Variant = pose_tracker.godot_to_arkit_map(virtual_camera)
	if map == null:
		return
	var p: Vector3 = map * model_stage.imported_scene.global_position
	# 模型面朝 +Z（model_stage 约定）；地面投影成单位向量（导航平面运动）
	var fwd: Vector3 = map.basis * (model_stage.imported_scene
			.global_transform.basis * Vector3(0, 0, 1))
	fwd.y = 0.0
	fwd = fwd.normalized() if fwd.length() > 0.0001 else Vector3(0, 0, 1)
	var user: Vector3 = map * virtual_camera.global_position
	control_client.send_message({
		"type": "model_pose",
		"p": [p.x, p.y, p.z],
		"fwd": [fwd.x, fwd.y, fwd.z],
		"user": [user.x, user.y, user.z],
	})


# ---------- Python 控制通道：表情等指令（/control，见 control_client.gd） ----------

func _on_control_command(message: Dictionary) -> void:
	match str(message.get("type", "")):
		"set_expression":
			var b := _resolve_bundle(message)
			if b["character_controller"] == null:
				return
			var shape := str(message.get("shape", ""))
			# duration > 0 时 Godot 端按秒数渐变；返回命中网格数供 Python 端排查键名
			var targets: int = b["character_controller"].set_expression(
				shape, float(message.get("value", 0.0)), float(message.get("duration", 0.0)))
			var result := {
				"type": "set_expression_result",
				"shape": shape,
				"targets": targets,
			}
			if str(b["id"]) != primary_id:
				result["model"] = str(b["id"])
			control_client.send_message(result)
		"set_soma_frames":
			# SOMA 直发帧（23 驱动骨"T-pose→当前"世界增量）：ardy_api_server.py
			# 与 motionbrick_api_server.py 同协议，经 /control 转发
			var b := _resolve_bundle(message)
			if b["motion_client"] != null:
				b["motion_client"].on_frames(message)
		"motion_stop":
			var b := _resolve_bundle(message)
			if b["motion_client"] != null:
				b["motion_client"].on_stop()
		"recenter_model":
			# 把 ARDY 累积根位移清零并回到用户最后一次摆放的位置（"走丢了回家"）。
			# go_to 失败/走太远时的兜底；纯客户端操作，不需要重启动作会话。
			var b := _resolve_bundle(message)
			if b["motion_client"] != null:
				b["motion_client"].recenter_motion()
		"set_npz_look_capture":
			# 剧情模式（story_player.py）：npz 回放期间头颈是否交给注视系统。
			# false（默认）= 主程序语义：npz 完全接管头颈（pose_editor 回放同语义）；
			# true = npz 只驱动身体，视线事件照常生效（剧情里 idle 基础动作一直在播，
			# 不开这个就永远改不了看的方向）。
			npz_look_capture = bool(message.get("enabled", true))
			if motion_client != null:
				motion_client.set_npz_look_capture(npz_look_capture)
			if npz_look_capture:
				_npz_look_saved = {}
				npz_look_intent = "look"
				_apply_npz_look_intent()
			print("receiver: npz_look_capture=%s" % str(npz_look_capture))
		"play_npz":
			# 播放离线动作 npz（循环）；播放期间实时流被忽略（ai_main.play_motion_npz）。
			# 回放成功后动作完全接管头颈（挂起注视，与 pose_editor 回放同语义）。
			# 主模型带剧情/编辑器的注视挂起门控；其余模型用简化语义（动作接管头颈）。
			var b := _resolve_bundle(message)
			if str(b["id"]) != primary_id:
				var mc = b["motion_client"]
				if mc != null and mc.load_npz_loop(str(message.get("path", ""))):
					mc.process_motion(0.0)
					for cloth in b["cloth_simulators"]:
						cloth.reseat_to_rest_targets()
					mc.set_head_look(false)
				return
			if motion_client != null \
					and motion_client.load_npz_loop(str(message.get("path", ""))):
				# 先把 npz 第 0 帧落到骨架（与 story_editor 同款），再把布料按新
				# 姿势重新垂坠：布料残留上一姿势的形态，坐姿等大姿态变化下起步
				# 会被腿扫到身后且 rest 弹簧拉不回（外套挂大腿后、腿整段外露）
				motion_client.process_motion(0.0)
				for cloth in cloth_simulators:
					cloth.reseat_to_rest_targets()
				_start_npz_visual_gate()
		"stop_npz":
			# 退出 npz 回放，恢复实时流（含回放前的注视状态）
			var b := _resolve_bundle(message)
			if str(b["id"]) != primary_id:
				var mc = b["motion_client"]
				if mc != null:
					mc.exit_npz_loop()
					for cloth in b["cloth_simulators"]:
						cloth.reseat_to_rest_targets()
					mc.set_head_look(true)
				return
			if motion_client != null:
				motion_client.exit_npz_loop()
				# 骨架已回 rest：布料同样回到站立垂形（残留坐姿垂形会被弱弹簧
				# 拉好几秒才恢复）
				for cloth in cloth_simulators:
					cloth.reseat_to_rest_targets()
				_end_npz_visual_gate()
		"set_head_look":
			# 暂停/恢复头部实时看向相机（眼睛/眨眼/表情不受影响）。
			# 暂停：注视停写 + 头颈骨回 rest，动作的头颈旋转接管（头发经 MCH 链跟随）；
			# 恢复：注视平滑重新接管（每帧覆盖动作写入）。
			# 主程序 npz 回放期间只记录请求，退出回放后恢复（回放中动作始终接管头颈）；
			# 剧情模式（npz_look_capture）直接生效——"npz 原始头部"就靠这个开关。
			# 非主模型无剧情门控，直接生效。
			var b := _resolve_bundle(message)
			if str(b["id"]) != primary_id:
				_handle_set_head_look_for(b, bool(message.get("enabled", true)))
			elif motion_client != null and motion_client.npz_playing() \
					and not npz_look_capture:
				_npz_look_saved["look"] = bool(message.get("enabled", true))
			else:
				_handle_set_head_look(bool(message.get("enabled", true)))
		"set_eyesight":
			# AI 视线控制（ai_main.set_eyesight）：gaze=注视用户（默认）；
			# idle=停止跟踪（视线停在原地）；up/down/left/right=模型自己的四个极限
			# 转头角度（相对肩/胸，与相机位置无关）；hand/Lhand/Rhand=盯着手看
			# （手不在画面 Godot 端自动回看相机，模式不变）；
			# npz=不接管头部、用动作 npz 自带的头部转向（剧情模式专用，见 npz_look_intent）。
			# fade（可选）= 渐变转头秒数（剧情/编辑器视线事件的设置；缺省 = 指数平滑）。
			# idle 时头颈骨也要冻结在原地：动作同步跳过头颈写入（复用 set_head_look
			# 的归属标志），恢复其他模式时动作恢复写头颈、注视接管。
			# 主程序 npz 回放期间只记录请求，退出回放后恢复；剧情模式直接生效。
			# 非主模型无剧情/npz 门控，直接落到该模型的注视系统。
			var look_fade := float(message.get("fade", -1.0))
			var b := _resolve_bundle(message)
			if str(b["id"]) != primary_id:
				var cc = b["character_controller"]
				if cc != null:
					cc.set_eyesight(str(message.get("mode", "gaze")), look_fade)
				if b["motion_client"] != null:
					b["motion_client"].set_head_look(str(message.get("mode", "gaze")) != "idle")
			elif motion_client != null and motion_client.npz_playing() \
					and not npz_look_capture:
				_npz_look_saved["eyesight"] = str(message.get("mode", "gaze"))
				_npz_look_saved["eyesight_fade"] = look_fade
			else:
				_handle_set_eyesight(str(message.get("mode", "gaze")), look_fade)
		"set_eyesight_arkit":
			# ai_main.set_eyesight("world:<名字>")：Python 已把 world.json 里的
			# 房间坐标换成 ARKit 世界坐标；这里再换算到 Godot 世界，交给角色看向该点。
			if motion_client != null and motion_client.npz_playing() \
					and not npz_look_capture:
				_npz_look_saved["eyesight"] = "world"
				_npz_look_saved["eyesight_arkit"] = message.get("arkit")
			else:
				_handle_set_eyesight_arkit(message)
		"set_blink":
			# AI 表情级眨眼开关（ai_main.apply_expression，按 expression_dict 的
			# blink 字段下发）：闭眼类表情（笑い/> <眼/墨镜等）暂停随机眨眼，
			# default 等恢复。与摸头的眨眼屏蔽共用复位逻辑（眨到一半立即睁眼）。
			var b := _resolve_bundle(message)
			if b["character_controller"] != null:
				b["character_controller"].blink_expression_enabled = bool(message.get("enabled", true))
		"set_mesh_visible":
			# Python 侧控制模型内网格显隐（control_channel.set_mesh_visible），
			# 如雨伞 "Plana's Umbrella_mesh"。按名字精确查找 MeshInstance3D 后
			# 设 visible；found=false 回报给 Python 排查名字写错的情况。
			var b := _resolve_bundle(message)
			var stage = b["model_stage"]
			if stage != null and stage.imported_scene != null:
				var mesh_name := str(message.get("node", ""))
				var mesh := ModelStageScript.find_mesh_instance(stage.imported_scene, mesh_name)
				if mesh != null:
					mesh.visible = bool(message.get("visible", true))
				var result := {
					"type": "set_mesh_visible_result",
					"node": mesh_name,
					"found": mesh != null,
				}
				if str(b["id"]) != primary_id:
					result["model"] = str(b["id"])
				control_client.send_message(result)
		"set_model_position":
			# 剧情模式（story_player.py）：把角色摆到剧情坐标。
			# x/z 是世界坐标（AR 会话原点 = 手机开始串流时的位置），yaw 是朝向角（度），
			# y 是相对地面的高度偏移。手机接入后 model_position.y 由深度贴地维护，
			# 这里优先用 ground_y，保证剧情里 y=0 就是站在真实地面上。
			# 记下偏移量：贴地（首帧锁/拖动）重写模型 y 时叠回（主模型在全局
			# _story_y_offset，其余模型在 bundle.story_y_offset）。
			# quiet=true：位置轨道插值的逐帧更新（60Hz），不打印不发回执。
			var b := _resolve_bundle(message)
			var stage = b["model_stage"]
			var quiet := bool(message.get("quiet", false))
			if stage != null:
				var gs := _ground_state_for(b)
				var px := float(message.get("x", stage.model_position.x))
				var pz := float(message.get("z", stage.model_position.z))
				# 剧情轨道把模型搬到了新的 x/z（关键帧插值/单点跳位）：地面高度
				# 随位置变化，一次性锁定的贴地不再适用 → 触发连续贴地，模型高度
				# 跟随新位置脚下的深度反投影地面（与拖拽摆位同一路径）
				if absf(px - stage.model_position.x) > 0.0005 						or absf(pz - stage.model_position.z) > 0.0005:
					_story_track_needs_ground = true
				var py: float = stage.model_position.y
				if bool(gs[0]):
					py = float(gs[1]) + ModelStageScript.MODEL_GROUND_OFFSET
				var y_off := float(message.get("y", 0.0))
				py += y_off
				if str(b["id"]) == primary_id:
					_story_y_offset = y_off
				else:
					b["story_y_offset"] = y_off
				var yaw := float(message.get("yaw", 0.0))
				stage.set_model_position(Vector3(px, py, pz))
				stage.set_model_rotation(Vector3(0.0, deg_to_rad(yaw), 0.0))
				stage.mark_home()
				if not quiet:
					print("receiver: set_model_position (%s) (%.2f, %.2f, %.2f) yaw=%.1f"
						% [str(b["id"]), px, py, pz, yaw])
			if not quiet:
				var result := {
					"type": "set_model_position_result",
					"ok": stage != null,
				}
				if str(b["id"]) != primary_id:
					result["model"] = str(b["id"])
				control_client.send_message(result)
		"set_replay_horizon":
			# 剧情回放：录制里哪根世界轴朝上（+x/-x/+y/-y/+z/-z），见 set_replay_horizon
			set_replay_horizon(str(message.get("up", StoryDataScript.HORIZON_DEFAULT)))
		"set_model_scale":
			# 剧情全局模型尺寸（倍数）：导出/实时播放与编辑器预览一致
			set_model_size_factor(float(message.get("scale", 1.0)))
		"set_story_light":
			# 剧情全局自定义光源（编辑器「自定义光源位置」勾选时下发）：投影阴影
			# 固定用这个位置（剧情世界坐标，与位置事件同参照系），不再跟随相机
			# 亮斑自动检测——录制镜头走动时检测光源一直变，阴影方向跟着摇摆。
			# 带 x/y/z = 设置；空载荷 = 清除（回自动检测）。story_reset 也会清除。
			if message.has("x"):
				story_light = {
					"pos": Vector3(float(message.get("x", 0.0)), float(message.get("y", 1.8)),
						float(message.get("z", 1.5))),
					"color": Color(1.0, 1.0, 1.0),
					"energy": clampf(float(message.get("energy", StoryDataScript.LIGHT_ENERGY_DEFAULT)), 0.0, 1.0),
					"range": 8.0,
				}
				print("receiver: story light -> (%.2f, %.2f, %.2f) energy=%.2f"
					% [story_light["pos"].x, story_light["pos"].y, story_light["pos"].z,
					story_light["energy"]])
			else:
				story_light = {}
				print("receiver: story light -> auto")
		"set_ground_tracking":
			# 导出防抖：放缓连续贴地。60fps 逐帧单点深度探测的噪声会直通模型 y
			# （实测草地场景帧间 ~8mm、5s 峰峰 ~80mm；GROUND_SMOOTH=0.3@60fps
			# 时间常数 55ms ≈ 全通）。导出下发放缓参数：α=0.02 → 时间常数 ~0.8s、
			# 白噪声 ×0.1；真有台阶/坡度仍按 max_step 在 2~3 秒内跟上。
			# 空载荷 = 恢复常量默认；story_reset 同样恢复。
			if message.has("smooth") or message.has("max_step") or message.has("jump_reject"):
				_ground_smooth = float(message.get("smooth", GROUND_SMOOTH))
				_ground_max_step = float(message.get("max_step", GROUND_MAX_STEP))
				_ground_jump_reject = float(message.get("jump_reject", GROUND_JUMP_REJECT))
				print("receiver: ground tracking -> smooth=%.3f max_step=%.3f jump_reject=%.3f"
					% [_ground_smooth, _ground_max_step, _ground_jump_reject])
			else:
				_ground_smooth = GROUND_SMOOTH
				_ground_max_step = GROUND_MAX_STEP
				_ground_jump_reject = GROUND_JUMP_REJECT
				print("receiver: ground tracking -> default")
		"set_ambient_light":
			# 环境光照开关：色温自动染色（_update_ambient_tint）+ 溢色补光
			# （ambient_estimator）。不含关键光/投影阴影/自阴影——阴影是画面
			# 的一部分要保留。导出渲染关闭：模型层不带画面估出来的染色，
			# PR 合成用模型本色。enabled=false 关闭（同时清掉已生效的染色与
			# 溢色灯）；true / 空载荷 = 恢复默认开；story_reset 同样恢复。
			_ambient_light_enabled = bool(message.get("enabled", true))
			if not _ambient_light_enabled:
				_ambient_tint = Color.WHITE
				if occlusion != null:
					occlusion.set_ambient_tint(_ambient_tint)
					occlusion.set_env_lights([])
			print("receiver: ambient light -> %s"
				% ["on" if _ambient_light_enabled else "off"])
		"story_reset":
			# 剧情重播前的清场：停 npz 回放、关台词气泡、清全部表情、视线回 gaze。
			# 故意不动模型位置：由剧情自己的位置事件决定，没有位置事件就保留
			# 老师手动摆放的地方（"家"）。
			_story_y_offset = 0.0   # 高度偏移属于位置事件，随剧情清场归零
			# 贴地参数属于下发方（导出放缓 / 实时默认）：清场恢复常量默认
			_ground_smooth = GROUND_SMOOTH
			_ground_max_step = GROUND_MAX_STEP
			_ground_jump_reject = GROUND_JUMP_REJECT
			# 环境光照同贴地参数：清场恢复默认开
			_ambient_light_enabled = true
			# 自定义光源属于剧情：清场回自动检测（下一个剧情没带光源时不残留）
			story_light = {}
			if occlusion != null:
				occlusion.set_key_lights([])
			# 地平线是回放轨道专属状态：清场回到默认 +Y（上次播放中断时不残留旋转）
			set_replay_horizon(StoryDataScript.HORIZON_DEFAULT)
			set_model_size_factor(StoryDataScript.MODEL_SCALE_DEFAULT)
			if motion_client != null and motion_client.npz_playing():
				motion_client.exit_npz_loop()
				_end_npz_visual_gate()
			if dialog_bubble != null:
				dialog_bubble.hide_dialog()
			if character_controller != null:
				for entry in ExpressionCatalog.keys_for(ModelProfilesLib.PLANAR_ID):
					character_controller.set_expression(str(entry.get("name", "")), 0.0, 0.0)
				character_controller.blink_expression_enabled = true
				_handle_set_eyesight("gaze")
				print("receiver: story_reset")
		"show_dialog":
			# AI 说话冒泡（ai_main._speak_text）：模型头顶显示台词气泡。
			# duration<=0 常驻；>0 显示指定秒数后自动淡出（协议见 dialog_bubble.gd 头）。
			# model 字段切换锚定骨架（气泡只有一个，谁说话锚谁）。
			if dialog_bubble != null:
				var b := _resolve_bundle(message)
				var stage = b["model_stage"]
				if stage != null and stage.skeleton != null:
					var head_bones: Array = b["profile"].get("dialog_head_bones", ["DEF-head", "head", "ヘッド"])
					dialog_bubble.setup(stage.skeleton, virtual_camera, head_bones)
				dialog_bubble.show_dialog(
					str(message.get("text", "")), float(message.get("duration", 0.0)))
		"hide_dialog":
			if dialog_bubble != null:
				dialog_bubble.hide_dialog()
		"list_shapes":
			# 调试（send_expression.py --list）：收集模型实际加载的形态键
			#（跨网格去重 + 命中网格数），附表情目录的键信息（max_delta/note，
			# 目录没有的键标记 -1），经 /control 回给请求方打印。
			var b := _resolve_bundle(message)
			var stage = b["model_stage"]
			if stage != null and stage.skeleton != null:
				var shape_root: Node = stage.skeleton.owner
				if shape_root == null:
					shape_root = stage.skeleton
				var result := {
					"type": "shapes_list",
					"shapes": _collect_shape_info(shape_root),
				}
				if str(b["id"]) != primary_id:
					result["model"] = str(b["id"])
				control_client.send_message(result)
		"screenshot":
			# 调试（send_expression.py --snap 路径）：当前串流合成画面存 PNG（存 Godot 本机）。
			# 与手机端看到的 AR 合成画面同源（同一串流合成视口）。
			var snap_path := str(message.get("path", "user://debug_snap.png"))
			var snap_img := stream_viewport.get_texture().get_image()
			var snap_err := snap_img.save_png(snap_path)
			print("receiver: screenshot -> %s (err=%d)" % [snap_path, snap_err])
		"set_render_style":
			# 渲染风格切换（send_render_style.py 手动 / AI 指令）："unshaded" =
			# 纯 unshaded 平光，其余值一律视为 "toon"（手工三渲二）。即时生效无需重启。
			var style := str(message.get("style", "toon"))
			if occlusion != null:
				occlusion.set_toon_shading(style != "unshaded")
			control_client.send_message({
				"type": "set_render_style_result",
				"style": "unshaded" if style == "unshaded" else "toon",
			})
		"control_presence":
			pass   # 中继广播的 /control 在线数量（ardy 动作服务用来判断 Godot 是否在线），无需处理
		_:
			print("receiver: 未知控制命令 type=%s" % str(message.get("type", "")))


## 控制命令的目标实例束：message 可带 "model" 字段；缺省/未知 = 主模型
## （旧协议完全兼容——不带 model 的命令一律打主模型）。
func _resolve_bundle(message: Dictionary) -> Dictionary:
	var id := str(message.get("model", ""))
	if id != "" and characters.has(id):
		return characters[id]
	if id != "" and not characters.has(id):
		push_warning("receiver: 命令 model='%s' 不在激活列表，回落主模型" % id)
	return characters[primary_id]


## 收集 root 树内全部形态键（跨网格去重）：[{name, hits, max_delta, note}]。
## max_delta/note 取自 expression_catalog.gd；模型上有但目录没有的键 max_delta=-1
## （note=目录外键）。调试用（list_shapes 命令）；静态便于 headless 白盒测试。
static func _collect_shape_info(root: Node) -> Array:
	var counts := {}
	for node in root.find_children("*", "MeshInstance3D", true, false):
		var mi := node as MeshInstance3D
		var array_mesh := mi.mesh as ArrayMesh
		if array_mesh == null:
			continue   # glb 导入的网格都是 ArrayMesh；其余类型没有形态键名单可查
		for i in array_mesh.get_blend_shape_count():
			var key: String = array_mesh.get_blend_shape_name(i)
			counts[key] = int(counts.get(key, 0)) + 1
	var out: Array = []
	for key in counts:
		var info := ExpressionCatalog.get_info(key)
		out.append({
			"name": key,
			"hits": int(counts[key]),
			"max_delta": float(info.get("max_delta", -1.0)),
			"note": "（目录外键）" if info.is_empty() else str(info.get("note", "")),
		})
	return out


# ------------------------------------------------ npz 回放的注视挂起 ----

## 进入 npz 循环回放：主程序语义下动作完全接管头颈（与 pose_editor 回放同语义），
## look_at 停写头颈/眼球，回放前的注视状态记入 _npz_look_saved，退出时恢复。
## 剧情模式（npz_look_capture）下按当前注视意图决定归属（见 npz_look_intent）。
func _start_npz_visual_gate() -> void:
	if motion_client == null:
		return
	if npz_look_capture:
		# 剧情模式：npz 只驱动身体，但"视线冻结"/"npz 原始头部"两种意图例外。
		# 动作切换/重进回放时按当前意图重新落一次头颈归属，否则会被默认的
		# 注视接管覆盖（冻结失效 / npz 头部看不到）。
		_apply_npz_look_intent()
		return
	if _npz_look_saved.is_empty() and character_controller != null:
		_npz_look_saved = {"look": character_controller.look_enabled,
			"eyesight": character_controller.eyesight_mode}
	if character_controller != null:
		character_controller.look_enabled = false
	motion_client.set_head_look(false)   # 挂起注视归属请求，动作接管头颈


## 剧情模式下按注视意图设置头颈归属（receiver 侧与 story_editor 的
## _apply_look_state 同语义）：
##   look = 注视系统接管头颈；idle = 注视停写（冻结）；npz = 用动作自带的头部转向
func _apply_npz_look_intent() -> void:
	if character_controller == null:
		return
	match npz_look_intent:
		"npz":
			# 交还头颈：有 fade 时从当前注视头姿缓缓淡到动作 npz 的头姿；
			# 眼球回正（npz 不驱动眼球，停在上一帧注视方向会像斜视）。
			var fade := npz_look_intent_fade
			npz_look_intent_fade = -1.0
			character_controller.release_eyesight(fade)
			if motion_client != null:
				motion_client.set_head_look(false)
		"idle":
			character_controller.look_enabled = true
			if motion_client != null:
				motion_client.set_head_look(false)
		_:
			character_controller.look_enabled = true
			if motion_client != null:
				motion_client.set_head_look(true)


## 退出 npz 循环回放：按回放前的状态恢复注视（期间记录的 set_head_look/
## set_eyesight 请求一并生效）。
func _end_npz_visual_gate() -> void:
	if _npz_look_saved.is_empty():
		return
	var look: bool = _npz_look_saved.get("look", true)
	var eyesight: String = _npz_look_saved.get("eyesight", "gaze")
	var look_fade: float = float(_npz_look_saved.get("eyesight_fade", -1.0))
	var saved_arkit: Variant = _npz_look_saved.get("eyesight_arkit")
	_npz_look_saved = {}
	_handle_set_head_look(look)
	if eyesight == "world" and saved_arkit is Array:
		_handle_set_eyesight_arkit({"arkit": saved_arkit})
	else:
		_handle_set_eyesight(eyesight, look_fade)


## set_head_look 命令的处理体（npz 回放挂起时由 _end_npz_visual_gate 复用）。
## 头颈复位链取自主模型 profile（head_bone + head_sync_bones，普拉娜 =
## MCH-ROT-neck + ORG/DEF-spine.004/.005 + MCH-ROT-head，与旧硬编码一致）。
func _handle_set_head_look(enabled: bool) -> void:
	_handle_set_head_look_for(characters[primary_id], enabled)


## set_head_look 的按实例处理体（主/非主模型共用）。
func _handle_set_head_look_for(b: Dictionary, enabled: bool) -> void:
	var cc = b["character_controller"]
	if cc == null:
		return
	cc.look_enabled = enabled
	if cc.look_enabled and cc.eyesight_mode == "idle":
		cc.set_eyesight("gaze")   # 恢复注视时退出视线冻结
	if not cc.look_enabled and cc.api != null:
		# 复位整条头颈链（主骨 + 同步骨；普拉娜含 MCH-ROT-head：脸跟它）
		var reset_chain: Array = [str(b["profile"].get("head_bone", ""))]
		reset_chain.append_array(b["profile"].get("head_sync_bones", []))
		for bn in reset_chain:
			if bn != "":
				cc.api.reset_bone(bn)
	if b["motion_client"] != null:
		b["motion_client"].set_head_look(enabled)


## set_eyesight 命令的处理体（npz 回放挂起时由 _end_npz_visual_gate 复用）。
## 剧情模式（npz_look_capture）额外支持 "npz"：不接管头部、用动作自带的头部转向。
## fade = 渐变转头秒数（视线事件的设置；<0 = 不指定，用指数平滑）。
func _handle_set_eyesight(mode: String, fade := -1.0) -> void:
	if character_controller == null:
		return
	if mode == "npz" and npz_look_capture:
		npz_look_intent = "npz"
		npz_look_intent_fade = fade
		_apply_npz_look_intent()
		return
	npz_look_intent = "idle" if mode == "idle" else "look"
	npz_look_intent_fade = -1.0
	character_controller.set_eyesight(mode, fade)
	if npz_look_capture:
		# 剧情模式：从 npz/冻结切回来时同时恢复 look_enabled 与头颈归属
		_apply_npz_look_intent()
	elif motion_client != null:
		motion_client.set_head_look(character_controller.eyesight_mode != "idle")


## set_eyesight_arkit 命令的处理体：ARKit 世界点 -> Godot 世界点 -> 角色看向它。
## Python 端用 world.json 的房间坐标 + marker 位姿反算出 ARKit 点；这里用
## pose_tracker 的 Godot↔ARKit 刚体映射求逆。没有 AR 位姿（编辑器模式）时忽略。
func _handle_set_eyesight_arkit(message: Dictionary) -> void:
	if character_controller == null:
		return
	var arkit = message.get("arkit")
	if not (arkit is Array and arkit.size() >= 3):
		return
	var map: Variant = pose_tracker.godot_to_arkit_map(virtual_camera)
	if map == null:
		print("receiver: set_eyesight_arkit ignored (no ARKit map; editor mode?)")
		return
	var p_arkit := Vector3(float(arkit[0]), float(arkit[1]), float(arkit[2]))
	var target: Vector3 = map.affine_inverse() * p_arkit
	print("receiver: eyesight world arkit=%s godot=%s cam=%s"
		% [p_arkit, target, virtual_camera.global_position])
	character_controller.set_eyesight_world_point(target)
	if motion_client != null:
		motion_client.set_head_look(true)


func _update_editor_camera() -> void:
	var horizontal := cos(editor_pitch) * editor_distance
	var camera_offset := Vector3(sin(editor_yaw) * horizontal, sin(editor_pitch) * editor_distance, cos(editor_yaw) * horizontal)
	virtual_camera.position = editor_target + camera_offset
	virtual_camera.look_at(editor_target, Vector3.UP)


func _update_hud() -> void:
	var elapsed: float = maxf((Time.get_ticks_msec() / 1000.0) - started_at, 0.001)
	var fps: float = frames / elapsed
	var state := "Connected"
	if sensor_client.is_connecting():
		state = "Connecting"
	elif not sensor_client.connected:
		state = "Disconnected"
	# 手机端下发了回传码率目标时，附带当前 JPEG 质量与实测码率（码率闭环是否工作）；
	# 出栈积压（KB）持续增长说明 WiFi 下行跟不上码率，回传在丢帧；
	# C/E 分别是抓帧 GPU 读回与 JPEG 编码的单帧耗时（ms），二者相加决定回传帧率上限
	var extra := ""
	if frame_publisher.target_frame_bytes > 0:
		extra = "  |  Q %.2f  %.1f Mbps" % [frame_publisher.jpeg_quality, frame_publisher.measured_mbps]
	if sensor_client.connected:
		extra += "  |  Buf %dKB" % (frame_publisher.socket.get_current_outbound_buffered_amount() / 1024)
		extra += "  |  C %.1fms  E %.1fms" % [frame_publisher.last_capture_cost_ms, frame_publisher.last_encode_ms]
	status_label.text = "%s  |  %d FPS  |  Hands %d  |  FOV %.0f°%s" % [state, roundi(fps), hand_client.hand_count, virtual_camera.fov, extra]
	status_label.add_theme_color_override("font_color", Color("#8ef0c7") if sensor_client.connected else Color("#ff7a7a"))


func _input(event: InputEvent) -> void:
	if event.is_action_pressed("reset_view"):
		pose_tracker.reset()
		editor_target = Vector3(0.0, 0.0, -2.0)
		editor_yaw = 0.0
		editor_pitch = 0.08
		editor_distance = 3.0
		view_initialized = false
		ground_y = 0.0
		ground_y_ready = false
		for id in characters:
			var b: Dictionary = characters[id]
			b["ground_y"] = 0.0
			b["ground_y_ready"] = false
			b["model_stage"].reset_transform()
		_update_editor_camera()
	elif event is InputEventKey and event.pressed and event.keycode == KEY_ESCAPE:
		get_tree().quit()
	elif event is InputEventMouseButton:
		if event.button_index == MOUSE_BUTTON_LEFT:
			if event.pressed:
				_drag_id = _pick_model_id(event.position)
			pan_dragging = event.pressed
		elif event.button_index == MOUSE_BUTTON_RIGHT:
			if event.pressed:
				_drag_id = _pick_model_id(event.position)
			orbit_dragging = event.pressed
		elif event.pressed and event.button_index == MOUSE_BUTTON_WHEEL_UP:
			var stage := _drag_stage()
			stage.set_model_scale(minf(stage.model_scale * 1.1, 100.0))
		elif event.pressed and event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			var stage := _drag_stage()
			stage.set_model_scale(maxf(stage.model_scale / 1.1, 0.01))
	elif event is InputEventMouseMotion:
		if orbit_dragging:
			var stage := _drag_stage()
			stage.set_model_rotation(Vector3(
				stage.model_rotation.x + event.relative.y * 0.01,
				stage.model_rotation.y + event.relative.x * 0.01,
				stage.model_rotation.z))
		elif pan_dragging:
			_apply_pan_motion(event.relative)
