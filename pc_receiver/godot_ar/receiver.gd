extends Control

# 统一中继服务器（server.py，单端口 8765）：/sensor 订阅传感器帧
const WS_URL := "ws://127.0.0.1:8765/sensor"
const DEFAULT_FOV_DEGREES := 60.0
const SOCKET_BUFFER_SIZE := 64 * 1024 * 1024
const SCENE_PATH := "res://scene.glb"
var socket := WebSocketPeer.new()
var socket_url := WS_URL
var connected := false
var last_error := ""
var frames := 0
var started_at := 0.0
var latest_metadata: Dictionary = {}
var latest_image := Image.new()
var camera_texture: ImageTexture
var virtual_camera := Camera3D.new()
var world_root := Node3D.new()
var imported_scene: Node3D
var preview_viewport := SubViewport.new()
var preview_container := SubViewportContainer.new()
var camera_view := TextureRect.new()
var status_label := Label.new()
var last_timestamp := 0.0
var integrated_rotation := Quaternion.IDENTITY
var integrated_position := Vector3.ZERO
var has_pose := false
var pose_reference_rotation := Quaternion.IDENTITY
var pose_reference_position := Vector3.ZERO
var has_pose_reference := false
var initial_camera_position := Vector3.ZERO
var initial_camera_rotation := Quaternion.IDENTITY
var editor_target := Vector3(0.0, 0.0, -2.0)
var editor_yaw := 0.0
var editor_pitch := 0.08
var editor_distance := 3.0
var orbit_dragging := false
var pan_dragging := false
var view_initialized := false
const TARGET_MODEL_HEIGHT := 1.38  # 模型目标高度（米），等价 138 cm
var model_scale := 0.4
var model_position := Vector3.ZERO
var model_rotation := Vector3.ZERO
var model_footprint := Vector2(0.6, 0.6)  # 模型原始包围盒在 XZ 平面的尺寸（米）
var arkit_to_godot := Basis(Vector3(0.0, 0.0, 1.0), -PI * 0.5)
var ground_shadow: MeshInstance3D
var halo_object: MeshInstance3D
var halo_base_position := Vector3.ZERO
var halo_time := 0.0

const HALO_FLOAT_AMPLITUDE := 0.01
const HALO_FLOAT_SPEED := 2.0

# 手部追踪相关
const HAND_OVERLAY_SCRIPT := preload("res://hand_overlay.gd")
const CHARACTER_CONTROLLER_SCRIPT := preload("res://character_controller.gd")
const SKIRT_CLOTH_SCRIPT := preload("res://skirt_cloth.gd")
const SPRING_BONES_SCRIPT := preload("res://spring_bones.gd")
const HAND_WS_URL := "ws://127.0.0.1:8767"
var hand_socket := WebSocketPeer.new()
var hand_connected := false
var hand_overlay: Control
var hand_count := 0
var _hand_reconnect_timer := 0.0
var character_controller  # 角色控制器（character_controller.gd 的实例）
var cloth_simulators: Array = []  # 仍使用布料模拟的对象
var spring_simulator  # 头发/大衣/配饰共享的弹簧骨模拟器

# 每个目标网格都是一个独立的布料任务，可单独调整物理参数。
# sample_quantization: 1=完整采样，2/4=把该对象的 CPU 布料采样预算降低为 1/2 或 1/4。
const CLOTH_TASKS := [
	{"mesh": "skirt", "damping": 0.8, "constraint_iterations": 5, "structural_stiffness": 0.9, "bending_stiffness": 0.7, "gravity": 9.8,"rest_position_strength": 0.08, "rest_position_damping": 0.35, "sample_quantization": 1},
	#{"mesh": "Hair", "damping": 0.7, "constraint_iterations": 1, "structural_stiffness": 1, "bending_stiffness": 0.1, "gravity": 0, "pin_edge": "top", "pin_y_margin": 0.2, "rest_position_strength": 1, "rest_position_damping": 0.35,"sample_quantization": 1},
	#{"mesh": "Jacket", "damping": 0.86, "constraint_iterations": 1, "structural_stiffness": 0.8, "bending_stiffness": 0.55, "gravity": 7.0, "pin_edge": "top", "pin_y_margin": 0.4, "rest_position_strength": 0.8, "rest_position_damping": 0.35,"sample_quantization": 1},
	#{"mesh": "acc hair", "damping": 0.9, "constraint_iterations": 1, "structural_stiffness": 1, "bending_stiffness":1, "gravity": 0, "pin_region": {"min": Vector3(-0.13, 1.25, -0.10), "max": Vector3(-0.025, 1.38, 0.10)}, "rest_position_strength": 0.5, "rest_position_damping": 0.35, "sample_quantization": 1},
	#{"mesh": "acc shirt", "damping": 0.84, "constraint_iterations": 3, "structural_stiffness": 0.8, "bending_stiffness": 0.45, "gravity": 9.8, "pin_edge": "top", "pin_y_margin": 0.2,"sample_quantization": 1},
]

# 回传线程：把整个 Godot 窗口渲染结果（相机背景+模型+手部覆盖+标签）编码成 JPEG，通过
# WebSocket 推给统一中继服务器（server.py）的 /publish，再由 iPhone 订阅显示。
const RETURN_WS_URL := "ws://127.0.0.1:8765/publish"
const RETURN_JPEG_QUALITY := 0.5
const RETURN_CAPTURE_MS := 33  # 目标约 30fps
# 回传画面长边上限：stretch=canvas_items 时渲染分辨率=窗口物理分辨率，
# 窗口最大化（如 4K）会让 get_image() 直接抓回 4K 帧并把单帧 JPEG 推到 1~2MB，
# 30fps 下码率高达数百 Mbps。手机屏幕 ~460ppi，长边 1920 已是视频可分辨极限
# （1080p 级别，Moonlight 同级），超发纯属浪费。默认 720x1280 窗口不受影响。
const RETURN_MAX_LONG_SIDE := 1920
var return_socket := WebSocketPeer.new()
var return_connected := false
var _return_reconnect_timer := 0.0
var _return_last_capture_ms := 0

# 手部碰撞球重建（供布料模拟做软排斥）
const HAND_COLLIDER_RADIUS := 0.02     # 手部关键点碰撞球半径（米）
const HAND_COLLIDER_SAMPLE_RADIUS := 1  # 手部深度采样邻域半径（像素）
var _hand_landmarks_uv: Array = []      # 每只手：PackedVector2Array（归一化图像坐标）
var _hand_image_size := Vector2.ZERO    # 手部关键点对应的源图像分辨率

# 深度数据处理相关
const DEPTH_MIN_METERS := 0.05       # 有效深度下限（米），过滤掉噪声/零值
const DEPTH_SAMPLE_RADIUS := 2       # 深度采样邻域半径（像素）
const DEPTH_GROUND_PERCENTILE := 0.7 # 取偏远处的分位数，抗前面物体的遮挡
const DEPTH_UV_ROTATION := 1         # 深度图相对屏幕的 90° 步进旋转（0~3），补偿传感器方向差异
const DEPTH_UV_SCALE := Vector2(1, 0.75)  # 深度图相对屏幕在中心处的缩放（>1 表示深度视场比屏幕窄，采样向外扩）
const GROUND_SMOOTH := 0.3           # 地面高度平滑系数（每帧趋近比例）
const GROUND_MAX_STEP := 0.05        # 每帧允许的最大高度变化（米），防止遮挡时瞬移
const GROUND_JUMP_REJECT := 0.3      # 单帧高度跳变超过此值视为遮挡，仅按最大步进逼近

# 鼠标拖拽移动速度（米/像素）
const DRAG_FORWARD_SPEED := 0.003    # 前后方向（主要）
const DRAG_LATERAL_SPEED := 0.0025   # 左右方向（辅助）

# 模型原点相对脚底的高度偏移（米），如果模型原点不在脚底可调整此值
const MODEL_GROUND_OFFSET := 0.0
const SHADOW_Y_OFFSET := 0.01  # 地面阴影相对地面抬升，避免与地面重叠闪烁
const SHADOW_SCALE := 0.8        # 阴影贴片相对模型足底范围的缩小比例
const MODEL_BRIGHTNESS := 0.9     # 模型亮度系数（<1 变暗，1 为原始亮度）

# 深度遮挡相关
const OCCLUSION_BIAS := 0.05           # 遮挡判定深度容差（米），模型比场景近于该差值时视为被遮挡
const OCCLUSION_FEATHER := 0.03        # 遮挡羽化带宽度（米），0 为硬边（原逻辑）；>0 在边界用抖动做软边
const DEPTH_SMOOTH_RADIUS := 1         # 遮挡深度平滑半径（0=关闭；1=3x3；2=5x5），在 GPU 着色器内做邻域均值，无 CPU 开销
const OCCLUSION_SHADER_SRC := """
shader_type spatial;
render_mode unshaded;

uniform vec4 albedo_color : source_color = vec4(1.0);
uniform sampler2D albedo_tex : source_color, filter_linear, repeat_disable;
uniform vec4 emission_color : source_color = vec4(0.0);
uniform float emission_energy = 1.0;
uniform bool use_emission = false;
uniform float brightness = 1.0;

uniform sampler2D depth_tex : filter_linear, repeat_disable;
uniform int depth_uv_rotation = 0;
uniform vec2 depth_uv_scale = vec2(1.0, 1.0);
uniform bool occlusion_enabled = true;
uniform float occlusion_bias = 0.05;
uniform float occlusion_feather = 0.0;
uniform int depth_smooth_radius = 0;
uniform vec2 depth_texel = vec2(0.0);

varying float v_view_depth;

void vertex() {
	v_view_depth = -(MODELVIEW_MATRIX * vec4(VERTEX, 1.0)).z;
}

vec2 rotate_depth_uv(vec2 uv, int rot) {
	if (rot == 1) { return vec2(uv.y, 1.0 - uv.x); }
	if (rot == 2) { return vec2(1.0 - uv.x, 1.0 - uv.y); }
	if (rot == 3) { return vec2(1.0 - uv.y, uv.x); }
	return uv;
}

// 在 GPU 内对深度做邻域均值，平滑低分辨率深度带来的块状边界（避免 CPU 每帧遍历整图）
float sample_scene_depth(vec2 duv) {
	if (depth_smooth_radius <= 0) {
		return texture(depth_tex, duv).r;
	}
	int r = depth_smooth_radius;
	float acc = 0.0;
	float n = 0.0;
	for (int dy = -2; dy <= 2; dy++) {
		for (int dx = -2; dx <= 2; dx++) {
			if (abs(dx) <= r && abs(dy) <= r) {
				float d = texture(depth_tex, duv + vec2(float(dx), float(dy)) * depth_texel).r;
				if (d > 0.01) {
					acc += d;
					n += 1.0;
				}
			}
		}
	}
	if (n > 0.5) {
		return acc / n;
	}
	return texture(depth_tex, duv).r;
}

float hash12(vec2 p) {
	vec3 p3 = fract(vec3(p.xyx) * 0.1031);
	p3 += dot(p3, p3.yzx + 33.33);
	return fract((p3.x + p3.y) * p3.z);
}

void fragment() {
	if (occlusion_enabled) {
		vec2 duv = rotate_depth_uv(SCREEN_UV, depth_uv_rotation);
		duv = (duv - vec2(0.5)) * depth_uv_scale + vec2(0.5);
		float scene_depth = sample_scene_depth(duv);
		float diff = v_view_depth - scene_depth - occlusion_bias;
		if (scene_depth > 0.01 && diff > 0.0) {
			if (occlusion_feather <= 0.0 || diff >= occlusion_feather) {
				discard;
			} else if (hash12(FRAGCOORD.xy) < diff / occlusion_feather) {
				discard;
			}
		}
	}
	vec3 color = albedo_color.rgb * texture(albedo_tex, UV).rgb;
	if (use_emission) {
		color += emission_color.rgb * emission_energy;
	}
	ALBEDO = color * brightness;
}
"""

# 地面软阴影着色器：中心不透明、向边缘逐渐透明，形成淡阴影
const GROUND_SHADOW_SHADER := """
shader_type spatial;
render_mode unshaded, blend_mix, cull_disabled;

uniform float opacity = 0.18;
uniform vec2 softness = vec2(0.2, 0.5);

void fragment() {
	float d = distance(UV, vec2(0.5, 0.5));
	float a = smoothstep(softness.x, softness.y, d);
	ALBEDO = vec3(0.0);
	ALPHA = (1.0 - a) * opacity;
}
"""

# 摄像头背景景深（DOF）模拟：真实手机镜头对焦在近处时背景会虚化，但 ARKit 不提供
# 对焦控制（AVCaptureDevice 的手动对焦只对自建采集会话有效），因此用深度图在
# Godot 侧模拟：对焦距离 = 沿视线发射采样射线、与模型「骨骼胶囊」解析求交得到的
# 表面距离——背对模型或视线偏离模型时无命中，景深随之关闭。弥散圆 CoC = 1/对焦
# 距离 - 1/场景深度，只有比对焦面更远的背景才虚化，镜头越贴近模型表面对焦距离
# 越小、背景虚化越强。
const DOF_BLUR_STRENGTH := 5.0    # CoC(1/米) → 模糊半径（画布像素）换算系数
const DOF_MAX_BLUR_PX := 20.0     # 单像素最大模糊半径（画布像素）
const DOF_MIN_FOCUS := 0.05       # 对焦距离下限（米）
const DOF_MAX_FOCUS := 8.0        # 对焦距离上限（米），超过后背景虚化弱到可忽略
const DOF_NEAR_SHARP_MARGIN := 0.5  # 近场清晰容差（米）：比对焦面略远的近物（如用户
                                    # 伸到模型旁边的手，常与模型距离相当甚至略远）
                                    # 保持清晰，只有明显更远的背景才虚化。容差带之后
                                    # 再用一个容差带宽度平滑过渡到全强度虚化。
const DOF_FOCUS_SMOOTH := 6.0     # 对焦距离平滑速率（1/秒），避免焦点呼吸式抖动
const DOF_AMOUNT_SPEED := 8.0     # 景深开/关淡入淡出速率（1/秒），避免模糊突然出现/消失
const DOF_RAY_RADIUS := 0.10      # 骨骼胶囊半径（米）：视线射线与「骨骼→父骨骼」线段的求交半径
const DOF_RAY_OFFSETS := [        # 视线采样射线（相机朝向的右/上偏移，0.22 ≈ 视野中央 ±13°）：
	Vector2(0.0, 0.0),            # 中心 + 4 条对角线，覆盖视野中央区域
	Vector2(0.22, 0.22), Vector2(0.22, -0.22),
	Vector2(-0.22, 0.22), Vector2(-0.22, -0.22),
]
const BG_DOF_SHADER_SRC := """
shader_type canvas_item;

// 相机背景景深：CPU 侧算好对焦距离 focus_distance（摄像机到视野内模型表面）与
// 景深总量 dof_amount（模型不可见时淡出），每个背景像素按其真实深度计算弥散圆
// 并做盘形采样模糊。
uniform sampler2D depth_tex : filter_linear, repeat_disable;
uniform vec2 depth_texel = vec2(0.0, 0.0);
uniform int depth_uv_rotation = 1;
uniform float focus_distance = 0.0;
uniform float dof_amount = 0.0;
uniform float blur_strength = 5.0;
uniform float max_blur_px = 20.0;
uniform float near_sharp_margin = 0.5;
uniform vec2 blur_texel = vec2(0.00104166667, 0.00078125);

vec2 rotate_depth_uv(vec2 uv, int rot) {
	if (rot == 1) { return vec2(uv.y, 1.0 - uv.x); }
	if (rot == 2) { return vec2(1.0 - uv.x, 1.0 - uv.y); }
	if (rot == 3) { return vec2(1.0 - uv.y, uv.x); }
	return uv;
}

float hash12(vec2 p) {
	vec3 p3 = fract(vec3(p.xyx) * 0.1031);
	p3 += dot(p3, p3.yzx + 33.33);
	return fract((p3.x + p3.y) * p3.z);
}

// 3x3 邻域均值（跳过无效值），抑制深度噪声让模糊半径更平稳
float sample_scene_depth(vec2 duv) {
	float acc = 0.0;
	float n = 0.0;
	for (int dy = -1; dy <= 1; dy++) {
		for (int dx = -1; dx <= 1; dx++) {
			float d = texture(depth_tex, duv + vec2(float(dx), float(dy)) * depth_texel).r;
			if (d > 0.01) {
				acc += d;
				n += 1.0;
			}
		}
	}
	if (n > 0.5) {
		return acc / n;
	}
	return 0.0;
}

void fragment() {
	vec4 base = texture(TEXTURE, UV);
	float blur_px = 0.0;
	// 阈值 0.02 必须小于 GDScript 侧的 DOF_MIN_FOCUS(0.05)：对焦距离被钳制在
	// 下限时 float32 下 focus_distance 可能正好等于 0.05，若用 > 0.05 判断，
	// 贴近模型时模糊会因浮点相等而突然消失。
	if (dof_amount > 0.001 && focus_distance > 0.02) {
		// 相机图（竖屏）与深度图（横屏传感器朝向）逐像素对齐，只差一个旋转
		vec2 duv = rotate_depth_uv(UV, depth_uv_rotation);
		float scene_depth = sample_scene_depth(duv);
		if (scene_depth > focus_distance) {
			float coc = 1.0 / focus_distance - 1.0 / scene_depth;
			// 近场清晰容差：对焦面 ~ 对焦面+容差内完全清晰（略比对焦面远的近物，
			// 如伸到模型旁的手），之后一个容差带宽度内平滑渐入到全强度虚化，
			// 避免容差边界处模糊突然跳变。
			float sharp_until = focus_distance + near_sharp_margin;
			float near_fade = smoothstep(sharp_until, sharp_until + near_sharp_margin, scene_depth);
			blur_px = clamp(coc * blur_strength, 0.0, max_blur_px) * near_fade * dof_amount;
		}
	}
	vec3 result = base.rgb;
	if (blur_px > 0.5) {
		// 黄金角螺旋 + 逐像素抖动：用少量采样点覆盖大半径圆盘，避免环形伪影
		vec2 radius_uv = blur_px * blur_texel;
		float jitter = hash12(FRAGCOORD.xy) * 6.2831853;
		vec3 acc = base.rgb;
		for (int i = 1; i <= 16; i++) {
			float fi = float(i) / 16.0;
			float ang = float(i) * 2.39996323 + jitter;
			vec2 off = vec2(cos(ang), sin(ang)) * sqrt(fi) * radius_uv;
			acc += texture(TEXTURE, UV + off).rgb;
		}
		result = acc / 17.0;
	}
	COLOR = vec4(result, base.a);
}
"""

var depth_width := 0
var depth_height := 0
var depth_map := PackedFloat32Array()
var has_depth := false
var ground_y := 0.0
var ground_y_ready := false
var depth_texture: ImageTexture
var occlusion_materials: Array = []
var occlusion_shader_back: Shader
var occlusion_shader_double: Shader
var _white_texture: ImageTexture
var materials_patched := false

# 景深相关
var dof_material: ShaderMaterial
var focus_distance := 0.0            # 当前平滑后的对焦距离（米），0 = 未初始化
var dof_amount := 0.0                # 景深总量 0~1（模型不可见时淡出）
var _model_skeleton: Skeleton3D      # 模型骨骼（视线射线 × 骨骼胶囊求交算对焦距离）
var _dof_image_size := Vector2i.ZERO # 相机图尺寸缓存（blur_texel 换算用）

func _ready() -> void:
	started_at = Time.get_ticks_msec() / 1000.0
	_build_interface()
	_build_preview()
	_build_hand_overlay()
	_connect_socket()
	_connect_hand_socket()
	_connect_return_socket()
	RenderingServer.frame_post_draw.connect(_on_frame_post_draw)
	set_process(true)
	set_physics_process(true)

func _build_interface() -> void:
	var background := ColorRect.new()
	background.color = Color("#080b10")
	background.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	background.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(background)

	camera_view.name = "LiveCamera"
	camera_view.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	camera_view.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	camera_view.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	camera_view.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR
	camera_view.modulate = Color.WHITE
	camera_view.mouse_filter = Control.MOUSE_FILTER_IGNORE
	camera_view.visible = true
	add_child(camera_view)
	camera_texture = ImageTexture.create_from_image(Image.create(1, 1, false, Image.FORMAT_RGB8))
	camera_view.texture = camera_texture
	_build_dof_material()

	add_child(preview_container)
	preview_container.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	preview_container.mouse_filter = Control.MOUSE_FILTER_IGNORE
	preview_container.stretch = true

	# 左上角极简 HUD（NVIDIA 风格）：单行小字 = 状态 / FPS / 手数，黑描边保证亮背景下可读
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
	preview_viewport.size = Vector2i(720, 1280)
	preview_viewport.msaa_3d = Viewport.MSAA_4X
	preview_container.add_child(preview_viewport)
	preview_viewport.add_child(world_root)
	world_root.add_child(virtual_camera)
	virtual_camera.current = true
	virtual_camera.fov = DEFAULT_FOV_DEGREES
	virtual_camera.near = 0.01
	virtual_camera.far = 50.0
	var light := DirectionalLight3D.new()
	light.rotation = Vector3(-0.8, 0.5, 0.0)
	world_root.add_child(light)
	_create_ground_shadow()
	_load_scene()
	_update_editor_camera()

func _load_scene() -> void:
	if not ResourceLoader.exists(SCENE_PATH):
		last_error = "missing %s; export purana-new.blend as scene.glb" % SCENE_PATH
		return
	var packed_scene := load(SCENE_PATH) as PackedScene
	if packed_scene == null:
		last_error = "failed to load %s" % SCENE_PATH
		return
	imported_scene = packed_scene.instantiate()
	world_root.add_child(imported_scene)
	_auto_fit_model_height()
	_model_skeleton = _find_skeleton(imported_scene)
	_apply_model_transform()
	_prepare_occlusion()
	_setup_halo_float()
	_setup_character_controller()
	_setup_cloth()
	_setup_spring_bones()


func _find_skeleton(node: Node) -> Skeleton3D:
	if node is Skeleton3D:
		return node as Skeleton3D
	for c in node.get_children():
		var found := _find_skeleton(c)
		if found != null:
			return found
	return null


func _setup_character_controller() -> void:
	if imported_scene == null:
		return
	var sk := _find_skeleton(imported_scene)
	if sk == null:
		return
	character_controller = CHARACTER_CONTROLLER_SCRIPT.new()
	character_controller.name = "CharacterController"
	world_root.add_child(character_controller)
	character_controller.setup(sk, virtual_camera)


func _setup_cloth() -> void:
	if imported_scene == null:
		return
	var sk := _find_skeleton(imported_scene)
	if sk == null:
		return
	cloth_simulators.clear()
	for task in CLOTH_TASKS:
		var mesh_name: String = task["mesh"]
		var mesh_instance := _find_mesh_instance_named(imported_scene, mesh_name)
		if mesh_instance == null:
			push_warning("receiver: 未找到 %s 网格，跳过布料模拟" % mesh_name)
			continue
		var cloth = SKIRT_CLOTH_SCRIPT.new()
		cloth.name = "%sCloth" % mesh_name.replace(" ", "_")
		world_root.add_child(cloth)
		cloth.configure(task)
		if not cloth.setup(sk, mesh_instance):
			cloth.queue_free()
			continue
		var base_mat := mesh_instance.mesh.surface_get_material(0)
		if base_mat is StandardMaterial3D:
			cloth.set_material(_make_occlusion_material(base_mat as StandardMaterial3D))
		cloth_simulators.append(cloth)


func _setup_spring_bones() -> void:
	if imported_scene == null:
		return
	var sk := _find_skeleton(imported_scene)
	if sk == null:
		return
	spring_simulator = SPRING_BONES_SCRIPT.new()
	spring_simulator.name = "SpringBones"
	world_root.add_child(spring_simulator)
	spring_simulator.configure({
		"stiffness": 0.3,
		"damping": 0.78,
		"gravity": 1.0,
		"wind_enabled": true,
		"wind_strength": 0.2,
		"wind_gust": 0.7,
		"wind_speed": 0.2,
		"excluded_chain_bases": ["スカート"]
	})
	spring_simulator.setup(sk)


func _find_mesh_instance_named(node: Node, wanted: String) -> MeshInstance3D:
	if node is MeshInstance3D and node.name == wanted:
		return node as MeshInstance3D
	for c in node.get_children():
		var found := _find_mesh_instance_named(c, wanted)
		if found != null:
			return found
	return null


func _setup_halo_float() -> void:
	if imported_scene == null:
		return
	halo_object = _find_mesh_instance_named(imported_scene, "Halo")
	if halo_object == null:
		halo_object = _find_mesh_instance_named(imported_scene, "HALO")
	if halo_object != null:
		halo_base_position = halo_object.position


func _update_halo_float(delta: float) -> void:
	if halo_object == null or not is_instance_valid(halo_object):
		return
	halo_time += delta
	halo_object.position = halo_base_position + Vector3.UP * (sin(halo_time * HALO_FLOAT_SPEED) * HALO_FLOAT_AMPLITUDE)


# 收集所有网格在世界空间中的包围盒，合并为一个整体包围盒
func _gather_mesh_aabb(node: Node, out: Dictionary) -> void:
	if node is MeshInstance3D:
		var mi := node as MeshInstance3D
		var mesh := mi.mesh
		if mesh != null:
			var aabb: AABB = mi.global_transform * mesh.get_aabb()
			if out.has("aabb"):
				out["aabb"] = (out["aabb"] as AABB).merge(aabb)
			else:
				out["aabb"] = aabb
	for c in node.get_children():
		_gather_mesh_aabb(c, out)

# 按原始尺寸计算模型高度，反推缩放系数使模型等高为 TARGET_MODEL_HEIGHT（138cm）
func _auto_fit_model_height() -> void:
	if imported_scene == null:
		return
	imported_scene.transform = Transform3D.IDENTITY
	var out := {}
	_gather_mesh_aabb(imported_scene, out)
	if not out.has("aabb"):
		return
	var aabb: AABB = out["aabb"]
	var natural_height := aabb.size.y
	if natural_height <= 0.0001:
		return
	model_scale = TARGET_MODEL_HEIGHT / natural_height
	model_footprint = Vector2(aabb.size.x, aabb.size.z)

func _connect_socket() -> void:
	socket.inbound_buffer_size = SOCKET_BUFFER_SIZE
	socket.outbound_buffer_size = SOCKET_BUFFER_SIZE
	var error := socket.connect_to_url(socket_url)
	if error != OK:
		last_error = "connect error: %s" % error

func _connect_hand_socket() -> void:
	hand_socket.inbound_buffer_size = 4 * 1024 * 1024
	var error := hand_socket.connect_to_url(HAND_WS_URL)
	if error != OK:
		last_error = "hand connect error: %s" % error

func _connect_return_socket() -> void:
	return_socket.inbound_buffer_size = 1024 * 1024
	# 回传帧是整张渲染画面的 JPEG，通常 100KB~数 MB，远大于 WebSocketPeer 默认的出栈
	# 缓冲（约 64KB）。不调大时，画面一复杂（正对角色）单帧就超过配额，put_packet
	# 每帧都返回 ERR_OUT_OF_MEMORY、帧被丢弃，手机端就卡死。这里放宽到 8MB。
	return_socket.outbound_buffer_size = 8 * 1024 * 1024
	var error := return_socket.connect_to_url(RETURN_WS_URL)
	if error != OK:
		last_error = "return connect error: %s" % error

func _build_hand_overlay() -> void:
	hand_overlay = HAND_OVERLAY_SCRIPT.new()
	hand_overlay.name = "HandOverlay"
	hand_overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	hand_overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(hand_overlay)

func _poll_hand_socket(delta: float) -> void:
	hand_socket.poll()
	var state := hand_socket.get_ready_state()
	if state == WebSocketPeer.STATE_OPEN:
		hand_connected = true
		_hand_reconnect_timer = 0.0
		while hand_socket.get_available_packet_count() > 0:
			_consume_hand_packet(hand_socket.get_packet())
	elif state == WebSocketPeer.STATE_CLOSED:
		if hand_connected:
			hand_connected = false
			hand_count = 0
			if hand_overlay != null:
				hand_overlay.set_hand_data([], Vector2.ZERO)
		_hand_reconnect_timer += delta
		if _hand_reconnect_timer > 1.0:
			_hand_reconnect_timer = 0.0
			hand_socket.connect_to_url(HAND_WS_URL)

func _poll_return_socket(delta: float) -> void:
	return_socket.poll()
	var state := return_socket.get_ready_state()
	if state == WebSocketPeer.STATE_OPEN:
		return_connected = true
		_return_reconnect_timer = 0.0
	elif state == WebSocketPeer.STATE_CLOSED:
		if return_connected:
			return_connected = false
		_return_reconnect_timer += delta
		if _return_reconnect_timer > 1.0:
			_return_reconnect_timer = 0.0
			return_socket.connect_to_url(RETURN_WS_URL)

# 在每帧渲染结束后抓取整个窗口内容（含相机背景、模型、手部覆盖与标签），编码为 JPEG 回传。
func _on_frame_post_draw() -> void:
	if not return_connected:
		return
	var now := Time.get_ticks_msec()
	if now - _return_last_capture_ms < RETURN_CAPTURE_MS:
		return
	_return_last_capture_ms = now
	var img := get_viewport().get_texture().get_image()
	if img == null or img.is_empty():
		return
	img = _clamp_return_image(img)
	var jpeg := img.save_jpg_to_buffer(RETURN_JPEG_QUALITY)
	if jpeg.size() > 0:
		return_socket.put_packet(jpeg)


# 把回传帧限制在固定码率预算内：先裁掉 canvas_items + aspect=keep 产生的信箱黑边，
# 再把长边压回 RETURN_MAX_LONG_SIDE。保证回传码率与窗口大小解耦，
# 默认 720x1280 窗口时本函数为纯透传（无裁剪、无缩放、无行为变化）。
func _clamp_return_image(img: Image) -> Image:
	var win := img.get_size()
	if win.x <= 0.0 or win.y <= 0.0:
		return img
	# 内容基准尺寸（project.godot 的 viewport 720x1280）；取不到时退回常量
	var base: Vector2 = get_window().content_scale_size
	if base.x <= 0.0 or base.y <= 0.0:
		base = Vector2(720.0, 1280.0)
	if get_window().content_scale_aspect == Window.CONTENT_SCALE_ASPECT_KEEP:
		var scale := minf(win.x / base.x, win.y / base.y)
		if scale > 0.0:
			var cw := int(base.x * scale)
			var ch := int(base.y * scale)
			var ox := (int(win.x) - cw) / 2
			var oy := (int(win.y) - ch) / 2
			if cw > 0 and ch > 0 and (ox > 0 or oy > 0 or cw != int(win.x) or ch != int(win.y)):
				img = img.get_region(Rect2i(ox, oy, cw, ch))
	var longest := maxi(img.get_width(), img.get_height())
	if longest > RETURN_MAX_LONG_SIDE:
		var s := float(RETURN_MAX_LONG_SIDE) / float(longest)
		var tw := maxi(int(img.get_width() * s), 1)
		var th := maxi(int(img.get_height() * s), 1)
		img.resize(tw, th, Image.INTERPOLATE_BILINEAR)
	return img

func _consume_hand_packet(packet: PackedByteArray) -> void:
	var parsed = JSON.parse_string(packet.get_string_from_utf8())
	if not parsed is Dictionary:
		return
	var raw_hands: Array = parsed.get("hands", [])
	var w := float(parsed.get("width", 0.0))
	var h := float(parsed.get("height", 0.0))
	var prepared: Array = []
	var normalized: Array = []
	for hand in raw_hands:
		if not hand is Dictionary:
			continue
		var raw_lm: Array = hand.get("landmarks", [])
		var vecs := PackedVector3Array()
		var uvs := PackedVector2Array()
		for lm in raw_lm:
			if lm is Array and lm.size() >= 3:
				vecs.append(Vector3(float(lm[0]), float(lm[1]), float(lm[2])))
				uvs.append(Vector2(float(lm[0]), float(lm[1])))
		prepared.append({"handedness": hand.get("handedness", ""), "landmarks": vecs})
		normalized.append(uvs)
	hand_count = prepared.size()
	_hand_landmarks_uv = normalized
	_hand_image_size = Vector2(w, h)
	if hand_overlay != null:
		hand_overlay.set_hand_data(prepared, Vector2(w, h))

# 把当前手部关键点重建为世界坐标系下的碰撞球，并同步给弹簧骨与布料模拟器
func _sync_hand_colliders() -> void:
	var colliders: Array = []
	if has_depth and not _hand_landmarks_uv.is_empty() and _hand_image_size.x > 0.0 and _hand_image_size.y > 0.0:
		for hand in _hand_landmarks_uv:
			for p in hand:
				var wp := _landmark_to_world(p, _hand_image_size)
				if _is_finite_vec3(wp):
					colliders.append({"pos": wp, "radius": HAND_COLLIDER_RADIUS})
	for cloth in cloth_simulators:
		cloth.hand_colliders = colliders
	if spring_simulator != null:
		spring_simulator.hand_colliders = colliders

# 手部关键点（归一化图像坐标）→ 世界三维点（深度反投影）
func _landmark_to_world(n: Vector2, img_size: Vector2) -> Vector3:
	var screen_px := _image_to_viewport_px(n, img_size)
	var vs := preview_viewport.size
	if screen_px.x < 0.0 or screen_px.y < 0.0 or screen_px.x >= float(vs.x) or screen_px.y >= float(vs.y):
		return Vector3(INF, INF, INF)
	var uv := Vector2(screen_px.x / float(vs.x), screen_px.y / float(vs.y))
	var d := _sample_hand_depth(uv)
	if not is_finite(d):
		return Vector3(INF, INF, INF)
	return virtual_camera.project_position(screen_px, d)

# 归一化图像坐标 → 预览视口像素坐标（与 camera_view 的 STRETCH_KEEP_ASPECT_COVERED 保持一致）
func _image_to_viewport_px(n: Vector2, img_size: Vector2) -> Vector2:
	var rect := Vector2(preview_viewport.size)
	if rect.x <= 0.0 or rect.y <= 0.0 or img_size.x <= 0.0 or img_size.y <= 0.0:
		return Vector2(-1e9, -1e9)
	var scale := maxf(rect.x / img_size.x, rect.y / img_size.y)
	var displayed := img_size * scale
	var offset := (rect - displayed) * 0.5
	return Vector2(n.x * displayed.x, n.y * displayed.y) + offset

# 手部关键点深度采样：取邻域中值，滤除噪声与无效值
func _sample_hand_depth(uv: Vector2) -> float:
	if not has_depth or depth_width <= 0 or depth_height <= 0:
		return INF
	var duv := uv
	match DEPTH_UV_ROTATION & 3:
		1:
			duv = Vector2(uv.y, 1.0 - uv.x)
		2:
			duv = Vector2(1.0 - uv.x, 1.0 - uv.y)
		3:
			duv = Vector2(1.0 - uv.y, uv.x)
	duv = (duv - Vector2(0.5, 0.5)) * DEPTH_UV_SCALE + Vector2(0.5, 0.5)
	var px := int(duv.x * depth_width)
	var py := int(duv.y * depth_height)
	var samples := PackedFloat32Array()
	var r := HAND_COLLIDER_SAMPLE_RADIUS
	for dy in range(-r, r + 1):
		for dx in range(-r, r + 1):
			var x := clampi(px + dx, 0, depth_width - 1)
			var y := clampi(py + dy, 0, depth_height - 1)
			var d := depth_map[y * depth_width + x]
			if is_finite(d) and d > DEPTH_MIN_METERS:
				samples.append(d)
	if samples.is_empty():
		return INF
	samples.sort()
	return samples[int(0.5 * (samples.size() - 1))]

func _is_finite_vec3(v: Vector3) -> bool:
	return is_finite(v.x) and is_finite(v.y) and is_finite(v.z)


func _process(delta: float) -> void:
	_update_halo_float(delta)
	socket.poll()
	var state := socket.get_ready_state()
	if state == WebSocketPeer.STATE_OPEN:
		if not connected:
			connected = true
		while socket.get_available_packet_count() > 0:
			_consume_packet(socket.get_packet())
	elif state == WebSocketPeer.STATE_CONNECTING:
		pass
	else:
		connected = false
		if socket.get_close_code() != -1:
			last_error = "socket closed: %s" % socket.get_close_code()
	if not has_pose:
		_update_editor_camera()
	elif pan_dragging or not ground_y_ready:
		# 只在拖拽移动模型、或首次尚未贴地时，才根据深度更新模型高度；
		# 平时深度变化（如手挡在镜头前）不改变模型位置。
		_apply_depth_grounding()
	_poll_hand_socket(delta)
	_poll_return_socket(delta)
	_update_dof(delta)
	_update_hud()


func _physics_process(delta: float) -> void:
	_sync_hand_colliders()
	if character_controller != null:
		character_controller.process_character(delta)
	if spring_simulator != null:
		spring_simulator.process_spring(delta)
	for cloth in cloth_simulators:
		cloth.process_cloth(delta)


func _consume_packet(packet: PackedByteArray) -> void:
	if packet.size() < 4:
		return
	var metadata_size := _read_u32_be(packet, 0)
	if metadata_size <= 0 or 4 + metadata_size > packet.size():
		return
	var metadata_text := packet.slice(4, 4 + metadata_size).get_string_from_utf8()
	var parsed = JSON.parse_string(metadata_text)
	if not parsed is Dictionary:
		return
	latest_metadata = parsed
	var image_start := 4 + metadata_size
	var image_bytes := _read_blob(packet, image_start, int(latest_metadata.get("imageByteCount", 0)))
	var depth_start := image_start + int(latest_metadata.get("imageByteCount", 0))
	var depth_bytes := _read_blob(packet, depth_start, int(latest_metadata.get("depthByteCount", 0)))
	if image_bytes.size() > 0:
		var image := Image.new()
		if image.load_jpg_from_buffer(image_bytes) == OK:
			latest_image = image
			camera_texture.set_image(image)
		else:
			last_error = "JPEG decode failed"
	var depth_meta: Variant = latest_metadata.get("depth")
	if depth_bytes.size() > 0 and depth_meta is Dictionary:
		var dw := int(depth_meta.get("width", 0))
		var dh := int(depth_meta.get("height", 0))
		if dw > 0 and dh > 0:
			# 具体体积校验交给 _decode_depth 按编码自行处理（压缩后体积可小于像素数）
			depth_map = _decode_depth(depth_bytes, dw, dh, str(depth_meta.get("encoding", "float32-meters")))
			depth_width = dw
			depth_height = dh
			has_depth = depth_map.size() >= dw * dh
			_update_depth_texture()
	_update_pose(latest_metadata, float(latest_metadata.get("timestamp", 0.0)))
	frames += 1

func _read_blob(packet: PackedByteArray, start: int, count: int) -> PackedByteArray:
	if start < 0 or count <= 0 or start >= packet.size():
		return PackedByteArray()
	return packet.slice(start, min(start + count, packet.size()))

func _read_u32_be(bytes: PackedByteArray, offset: int) -> int:
	return (int(bytes[offset]) << 24) | (int(bytes[offset + 1]) << 16) | (int(bytes[offset + 2]) << 8) | int(bytes[offset + 3])

func _update_pose(metadata: Dictionary, timestamp: float) -> void:
	var rotation: Quaternion = _find_quaternion(metadata)
	var position: Variant = _find_position(metadata)
	var converted_rotation := _convert_rotation(rotation) if rotation != Quaternion.IDENTITY else Quaternion.IDENTITY
	var converted_position := _convert_position(position) if position != null else Vector3.ZERO
	if not has_pose_reference and (position != null or rotation != Quaternion.IDENTITY):
		pose_reference_rotation = converted_rotation
		pose_reference_position = converted_position
		initial_camera_position = virtual_camera.position
		initial_camera_rotation = virtual_camera.quaternion
		has_pose_reference = true
	if position != null:
		integrated_position = pose_reference_rotation.inverse() * (converted_position - pose_reference_position)
	if rotation != Quaternion.IDENTITY:
		integrated_rotation = pose_reference_rotation.inverse() * converted_rotation
		has_pose = true
	if has_pose:
		virtual_camera.position = initial_camera_position + initial_camera_rotation * integrated_position
		virtual_camera.quaternion = (initial_camera_rotation * integrated_rotation).normalized()
	elif metadata.has("motion"):
		var motion: Dictionary = metadata["motion"]
		var gyro: Array = motion.get("gyro", [0.0, 0.0, 0.0])
		var dt: float = clampf(timestamp - last_timestamp, 0.001, 0.1) if last_timestamp > 0.0 else 0.016
		var angular_velocity := _convert_vector(Vector3(float(gyro[0]), float(gyro[1]), float(gyro[2])))
		var angle: float = angular_velocity.length() * dt
		if angle > 0.00001:
			integrated_rotation = (Quaternion(angular_velocity.normalized(), angle) * integrated_rotation).normalized()
			has_pose = true
	if not view_initialized and position != null:
		editor_target = integrated_position + integrated_rotation * Vector3(0.0, 0.0, -2.0)
		view_initialized = true
	last_timestamp = timestamp

func _convert_vector(value: Vector3) -> Vector3:
	return arkit_to_godot * value

func _convert_position(value: Variant) -> Vector3:
	return _convert_vector(value as Vector3)

func _convert_rotation(value: Quaternion) -> Quaternion:
	var conversion := arkit_to_godot.get_rotation_quaternion()
	return (conversion * value * conversion.inverse()).normalized()

# 深度解码：兼容三种编码
#   "float32-meters"  旧版 iPhone 直接发原始 float32（196KB/帧）
#   "float16"         新版 iPhone 发半精度位模式（98KB/帧），0.1~10m 值域内误差 <1mm（LiDAR 本身噪声 ±5mm）
#   "float16-zlib"    中继服务器转发前再用 zlib 压一道（~68KB/帧）
func _decode_depth(data: PackedByteArray, width: int, height: int, encoding: String) -> PackedFloat32Array:
	var count := width * height
	if encoding == "float32-meters":
		var floats := data.to_float32_array()
		if floats.size() > count:
			floats = floats.slice(0, count)
		return floats
	var raw := data
	if encoding == "float16-zlib":
		# Godot 的 COMPRESSION_DEFLATE 即 zlib 封装格式（RFC1950），与 Python zlib.compress 默认参数互通
		raw = data.decompress(count * 2, FileAccess.COMPRESSION_DEFLATE)
	if raw.size() < count * 2:
		return PackedFloat32Array()
	var half := Image.create_from_data(width, height, false, Image.FORMAT_RH, raw)
	half.convert(Image.FORMAT_RF)
	return half.get_data().to_float32_array()

func _sample_ground_depth(uv: Vector2) -> float:
	if not has_depth:
		return INF
	# 先把屏幕 UV 旋转到深度图的坐标方向，补偿传感器与显示方向的差异
	var duv := uv
	match DEPTH_UV_ROTATION & 3:
		1:
			duv = Vector2(uv.y, 1.0 - uv.x)
		2:
			duv = Vector2(1.0 - uv.x, 1.0 - uv.y)
		3:
			duv = Vector2(1.0 - uv.y, uv.x)
	duv = (duv - Vector2(0.5, 0.5)) * DEPTH_UV_SCALE + Vector2(0.5, 0.5)
	var px := int(duv.x * depth_width)
	var py := int(duv.y * depth_height)
	var samples := PackedFloat32Array()
	var r := DEPTH_SAMPLE_RADIUS
	for dy in range(-r, r + 1):
		for dx in range(-r, r + 1):
			var x := clampi(px + dx, 0, depth_width - 1)
			var y := clampi(py + dy, 0, depth_height - 1)
			var d := depth_map[y * depth_width + x]
			if is_finite(d) and d > DEPTH_MIN_METERS:
				samples.append(d)
	if samples.is_empty():
		return INF
	samples.sort()
	var idx := int(DEPTH_GROUND_PERCENTILE * (samples.size() - 1))
	return samples[idx]

func _apply_depth_grounding() -> void:
	if not has_depth or imported_scene == null:
		return
	var probe := Vector3(model_position.x, ground_y if ground_y_ready else model_position.y, model_position.z)
	if virtual_camera.is_position_behind(probe):
		return
	var screen_px: Vector2 = virtual_camera.unproject_position(probe)
	var vs := preview_viewport.size
	if screen_px.x < 0.0 or screen_px.y < 0.0 or screen_px.x >= float(vs.x) or screen_px.y >= float(vs.y):
		return
	var uv := Vector2(screen_px.x / float(vs.x), screen_px.y / float(vs.y))
	var d: float = _sample_ground_depth(uv)
	if not is_finite(d):
		return
	var world := virtual_camera.project_position(screen_px, d)
	var target_y := world.y
	if not ground_y_ready:
		ground_y = target_y
		ground_y_ready = true
	else:
		var delta := target_y - ground_y
		if absf(delta) > GROUND_JUMP_REJECT:
			delta = clampf(delta, -GROUND_MAX_STEP, GROUND_MAX_STEP)
		ground_y += delta * GROUND_SMOOTH
	model_position.y = ground_y + MODEL_GROUND_OFFSET
	_apply_model_transform()

func _apply_pan_motion(relative: Vector2) -> void:
	var basis := virtual_camera.global_transform.basis
	var fwd := -basis.z
	fwd.y = 0.0
	fwd = fwd.normalized() if fwd.length() > 0.0001 else Vector3.FORWARD
	var right := basis.x
	right.y = 0.0
	right = right.normalized() if right.length() > 0.0001 else Vector3.RIGHT
	# 垂直拖拽控制前后（主要），水平拖拽控制左右（辅助）
	model_position += fwd * (-relative.y) * DRAG_FORWARD_SPEED
	model_position += right * relative.x * DRAG_LATERAL_SPEED
	_apply_model_transform()

func _update_editor_camera() -> void:
	var horizontal := cos(editor_pitch) * editor_distance
	var camera_offset := Vector3(sin(editor_yaw) * horizontal, sin(editor_pitch) * editor_distance, cos(editor_yaw) * horizontal)
	virtual_camera.position = editor_target + camera_offset
	virtual_camera.look_at(editor_target, Vector3.UP)

func _apply_model_transform() -> void:
	if imported_scene == null:
		return
	imported_scene.position = model_position
	imported_scene.rotation = model_rotation
	imported_scene.scale = Vector3.ONE * model_scale
	_update_ground_shadow()

# 在地面下创建一个淡淡的软阴影贴片，弥补无真实光源时模型脚下空荡荡的违和感
func _create_ground_shadow() -> void:
	ground_shadow = MeshInstance3D.new()
	ground_shadow.name = "GroundShadow"
	var plane := PlaneMesh.new()
	plane.size = Vector2(model_footprint.x * model_scale, model_footprint.y * model_scale) * SHADOW_SCALE
	var shader := Shader.new()
	shader.code = GROUND_SHADOW_SHADER
	var mat := ShaderMaterial.new()
	mat.shader = shader
	mat.set_shader_parameter("opacity", 0.18)
	mat.set_shader_parameter("softness", Vector2(0.2, 0.5))
	plane.material = mat
	ground_shadow.mesh = plane
	world_root.add_child(ground_shadow)

func _update_ground_shadow() -> void:
	if ground_shadow == null:
		return
	var w := model_footprint.x * model_scale * SHADOW_SCALE
	var d := model_footprint.y * model_scale * SHADOW_SCALE
	if w <= 0.001 or d <= 0.001:
		ground_shadow.visible = false
		return
	ground_shadow.visible = true
	var plane := ground_shadow.mesh as PlaneMesh
	if plane != null:
		plane.size = Vector2(w, d)
	ground_shadow.position = Vector3(
		model_position.x,
		model_position.y - MODEL_GROUND_OFFSET + SHADOW_Y_OFFSET,
		model_position.z)

func _prepare_occlusion() -> void:
	if imported_scene == null or materials_patched:
		return
	var wimg := Image.create(1, 1, false, Image.FORMAT_RGB8)
	wimg.fill(Color.WHITE)
	_white_texture = ImageTexture.create_from_image(wimg)
	depth_texture = ImageTexture.create_from_image(
		Image.create_from_data(1, 1, false, Image.FORMAT_RF, PackedByteArray([0, 0, 0, 0])))
	if dof_material != null:
		dof_material.set_shader_parameter("depth_tex", depth_texture)
		dof_material.set_shader_parameter("depth_texel", Vector2(1.0 / maxf(depth_width, 1), 1.0 / maxf(depth_height, 1)))
	# 背面剔除版本（默认）
	occlusion_shader_back = Shader.new()
	occlusion_shader_back.code = OCCLUSION_SHADER_SRC
	# 双面渲染版本
	occlusion_shader_double = Shader.new()
	occlusion_shader_double.code = OCCLUSION_SHADER_SRC.replace(
		"render_mode unshaded;",
		"render_mode unshaded, cull_disabled;")
	_patch_materials(imported_scene)
	materials_patched = true

func _patch_materials(node: Node) -> void:
	if node is MeshInstance3D:
		var mi := node as MeshInstance3D
		var mesh := mi.mesh
		if mesh != null:
			for i in mesh.get_surface_count():
				var src := mi.get_surface_override_material(i)
				if src == null:
					src = mesh.surface_get_material(i)
				if src is StandardMaterial3D:
					mi.set_surface_override_material(i, _make_occlusion_material(src as StandardMaterial3D))
	for c in node.get_children():
		_patch_materials(c)

func _make_occlusion_material(src: StandardMaterial3D, force_double_sided := false) -> ShaderMaterial:
	var double_sided: bool = force_double_sided or src.cull_mode == BaseMaterial3D.CULL_DISABLED
	var mat := ShaderMaterial.new()
	mat.shader = occlusion_shader_double if double_sided else occlusion_shader_back
	mat.set_shader_parameter("albedo_color", src.albedo_color)
	mat.set_shader_parameter("albedo_tex", src.albedo_texture if src.albedo_texture != null else _white_texture)
	mat.set_shader_parameter("use_emission", src.emission_enabled)
	mat.set_shader_parameter("emission_color", src.emission)
	mat.set_shader_parameter("emission_energy", src.emission_energy_multiplier)
	mat.set_shader_parameter("brightness", MODEL_BRIGHTNESS)
	mat.set_shader_parameter("depth_tex", depth_texture)
	mat.set_shader_parameter("depth_uv_rotation", DEPTH_UV_ROTATION & 3)
	mat.set_shader_parameter("depth_uv_scale", DEPTH_UV_SCALE)
	mat.set_shader_parameter("occlusion_enabled", true)
	mat.set_shader_parameter("occlusion_bias", OCCLUSION_BIAS)
	mat.set_shader_parameter("occlusion_feather", OCCLUSION_FEATHER)
	mat.set_shader_parameter("depth_smooth_radius", DEPTH_SMOOTH_RADIUS)
	mat.set_shader_parameter("depth_texel", Vector2(1.0 / depth_width if depth_width > 0 else 0.0, 1.0 / depth_height if depth_height > 0 else 0.0))
	occlusion_materials.append(mat)
	return mat

func _update_depth_texture() -> void:
	if not has_depth or depth_width <= 0 or depth_height <= 0:
		return
	var img := Image.create_from_data(depth_width, depth_height, false, Image.FORMAT_RF, depth_map.to_byte_array())
	if depth_texture == null or depth_texture.get_width() != depth_width or depth_texture.get_height() != depth_height:
		depth_texture = ImageTexture.create_from_image(img)
		for m in occlusion_materials:
			var sm := m as ShaderMaterial
			if sm != null:
				sm.set_shader_parameter("depth_tex", depth_texture)
				sm.set_shader_parameter("depth_texel", Vector2(1.0 / depth_width, 1.0 / depth_height))
		if dof_material != null:
			dof_material.set_shader_parameter("depth_tex", depth_texture)
			dof_material.set_shader_parameter("depth_texel", Vector2(1.0 / depth_width, 1.0 / depth_height))
	else:
		depth_texture.update(img)

# ---------- 摄像头背景景深（DOF） ----------

func _build_dof_material() -> void:
	var shader := Shader.new()
	shader.code = BG_DOF_SHADER_SRC
	dof_material = ShaderMaterial.new()
	dof_material.shader = shader
	dof_material.set_shader_parameter("depth_uv_rotation", DEPTH_UV_ROTATION & 3)
	dof_material.set_shader_parameter("blur_strength", DOF_BLUR_STRENGTH)
	dof_material.set_shader_parameter("max_blur_px", DOF_MAX_BLUR_PX)
	dof_material.set_shader_parameter("near_sharp_margin", DOF_NEAR_SHARP_MARGIN)
	camera_view.material = dof_material


# 摄像头→模型表面距离（纯射线法，无需物理碰撞体）：从相机沿视线发射 5 条采样
# 射线（中心 + 4 条对角线），与模型骨架的「骨骼胶囊」（骨骼→父骨骼线段，半径
# DOF_RAY_RADIUS）解析求交——胶囊天然跟随蒙皮/布料/弹簧骨动画。最近命中距离即
# 「正在注视的模型表面」；全部未命中（背对模型、视线偏离模型）返回 0.0，景深随
# 之淡出。相比屏幕投影法：
#   1. 命中距离沿视线连续变化，不存在骨骼恰好出/入视口边界的焦点跳变；
#   2. 不会因相机贴近模型（进入胶囊半径）得到负距离而被误判为"不可见"——
#      这正是"离得很近虚化突然消失、稍远又出现"的根源；
#   3. 胶囊而非骨骼球：骨架是稀疏点列，球之间有缝隙，视线会从骨骼间穿过；
#      胶囊把骨架连成连续体积，贴合身体形状。
func _ray_model_surface_distance() -> float:
	if _model_skeleton == null or not is_instance_valid(_model_skeleton):
		return 0.0
	var cam := virtual_camera
	var origin := cam.global_position
	var basis := cam.global_transform.basis
	var forward := -basis.z
	var right := basis.x
	var up := basis.y
	# 本帧骨骼世界坐标 + 父骨骼索引（胶囊 = 骨骼→父骨骼线段），供 5 条射线复用
	var sk := _model_skeleton
	var bone_count := sk.get_bone_count()
	var bones := PackedVector3Array()
	bones.resize(bone_count)
	var parents := PackedInt32Array()
	parents.resize(bone_count)
	var skeleton_xf := sk.global_transform
	for i in range(bone_count):
		bones[i] = skeleton_xf * sk.get_bone_global_pose(i).origin
		parents[i] = sk.get_bone_parent(i)
	var best := INF
	for off: Vector2 in DOF_RAY_OFFSETS:
		var dir := (forward + right * off.x + up * off.y).normalized()
		var hit := _ray_capsules_min_hit(origin, dir, bones, parents)
		if hit < best:
			best = hit
	return best if best < INF else 0.0


# 单条射线 vs 全部骨骼胶囊的最近命中距离（无命中返回 INF）。
# 射线×线段最近点对（Ericson《Real-Time Collision Detection》5.1.9 的半线段简化），
# 命中判定 = 最近点距离 < 半径；命中距离 ≈ 射线参数 t − sqrt(r²−d²)（把胶囊在
# 最近点处近似为球求入射点）。相机位于胶囊内部时命中距离取 0.01（表面就在眼前，
# 保持最大虚化，绝不会被判成"不可见"）。
func _ray_capsules_min_hit(origin: Vector3, dir: Vector3, bones: PackedVector3Array, parents: PackedInt32Array) -> float:
	var best := INF
	var r := DOF_RAY_RADIUS
	var r_sq := r * r
	for i in range(bones.size()):
		var p := parents[i]
		if p < 0:
			continue
		var a := bones[i]
		var b := bones[p]
		# 胶囊两端都在射线反方向 → 整条胶囊在身后，跳过
		if (a - origin).dot(dir) <= 0.0 and (b - origin).dot(dir) <= 0.0:
			continue
		var v := b - a
		var w := origin - a
		var vv := v.dot(v)
		if vv <= 0.000001:
			continue  # 零长度骨骼
		var dv := dir.dot(v)
		var dw := dir.dot(w)
		var vw := v.dot(w)
		var s := 0.0  # 线段参数 ∈ [0,1]
		var denom := vv - dv * dv  # |dir| = 1，Cauchy-Schwarz 保证 ≥ 0
		if denom > 0.000001:
			s = clampf((vw - dw * dv) / denom, 0.0, 1.0)
		else:
			s = clampf(vw / vv, 0.0, 1.0)  # 射线与骨骼近似平行：退化为端点到线段投影
		var t := dv * s - dw  # 射线参数（最近点）
		if t < 0.0:
			t = 0.0
			s = clampf((vw + t * dv) / vv, 0.0, 1.0)
		var diff := origin + dir * t - (a + v * s)
		var dist_sq := diff.length_squared()
		if dist_sq >= r_sq:
			continue
		var hit_t := t - sqrt(r_sq - dist_sq)
		if hit_t < 0.0:
			hit_t = 0.01  # 相机在胶囊内部：表面就在眼前
		if hit_t < best:
			best = hit_t
	return best


func _update_dof(delta: float) -> void:
	if dof_material == null:
		return
	var target := 0.0
	if has_depth and imported_scene != null:
		# 对焦距离 = 视线采样射线到模型骨骼胶囊的最近命中距离（背对模型/视线
		# 偏离模型时无命中 → 0 → 关闭景深）
		target = _ray_model_surface_distance()
		if target > 0.0:
			target = clampf(target, DOF_MIN_FOCUS, DOF_MAX_FOCUS)
	if target > 0.0:
		if focus_distance <= 0.0:
			focus_distance = target
		else:
			focus_distance = lerpf(focus_distance, target, clampf(delta * DOF_FOCUS_SMOOTH, 0.0, 1.0))
		dof_amount = minf(dof_amount + delta * DOF_AMOUNT_SPEED, 1.0)
	else:
		# 模型不可见：保持对焦距离、把景深总量淡出，避免模糊突兀地消失
		dof_amount = maxf(dof_amount - delta * DOF_AMOUNT_SPEED, 0.0)
	dof_material.set_shader_parameter("focus_distance", focus_distance)
	dof_material.set_shader_parameter("dof_amount", dof_amount)
	#if Engine.get_process_frames() % 30 == 0:
		#print("DOF dbg focus=%.3f amount=%.2f margin=%s has_depth=%s" % [
		#	focus_distance, dof_amount,
		#	dof_material.get_shader_parameter("near_sharp_margin"), has_depth])
	_update_dof_blur_texel()


# blur_texel = 画布像素 → 相机图 UV 的换算系数（COVERED 显示尺寸的倒数），
# 相机图尺寸变化时才重算
func _update_dof_blur_texel() -> void:
	var img_size := latest_image.get_size()
	if img_size.x <= 1 or img_size.y <= 1:
		return
	if img_size == _dof_image_size:
		return
	_dof_image_size = img_size
	var canvas := Vector2(get_window().content_scale_size)
	if canvas.x <= 0.0 or canvas.y <= 0.0:
		canvas = Vector2(720.0, 1280.0)
	var fs := Vector2(img_size)
	var cover := maxf(canvas.x / fs.x, canvas.y / fs.y)
	var displayed := fs * cover
	dof_material.set_shader_parameter("blur_texel", Vector2(1.0 / displayed.x, 1.0 / displayed.y))

func _find_quaternion(value: Variant) -> Quaternion:
	if value is Dictionary:
		var dict: Dictionary = value
		for key in ["attitude", "quaternion", "rotation", "orientation", "pose", "camera"]:
			if dict.has(key):
				var found := _find_quaternion(dict[key])
				if found != Quaternion.IDENTITY:
					return found
		if dict.has_all(["x", "y", "z", "w"]):
			return Quaternion(float(dict["x"]), float(dict["y"]), float(dict["z"]), float(dict["w"]))
	elif value is Array and value.size() >= 4:
		return Quaternion(float(value[0]), float(value[1]), float(value[2]), float(value[3]))
	return Quaternion.IDENTITY

func _find_position(value: Variant) -> Variant:
	if value is Dictionary:
		var dict: Dictionary = value
		for key in ["position", "translation"]:
			if dict.has(key):
				var found: Variant = _find_position(dict[key])
				if found != null:
					return found
		for key in ["pose", "camera"]:
			if dict.has(key):
				var found: Variant = _find_position(dict[key])
				if found != null:
					return found
	elif value is Array and value.size() >= 3:
		return Vector3(float(value[0]), float(value[1]), float(value[2]))
	return null

func _update_hud() -> void:
	var elapsed: float = maxf((Time.get_ticks_msec() / 1000.0) - started_at, 0.001)
	var fps: float = frames / elapsed
	var state := "Connected"
	if socket.get_ready_state() == WebSocketPeer.STATE_CONNECTING:
		state = "Connecting"
	elif not connected:
		state = "Disconnected"
	status_label.text = "%s  |  %d FPS  |  Hands %d" % [state, roundi(fps), hand_count]
	status_label.add_theme_color_override("font_color", Color("#8ef0c7") if connected else Color("#ff7a7a"))

func _input(event: InputEvent) -> void:
	if event.is_action_pressed("reset_view"):
		integrated_rotation = Quaternion.IDENTITY
		integrated_position = Vector3.ZERO
		pose_reference_rotation = Quaternion.IDENTITY
		pose_reference_position = Vector3.ZERO
		has_pose_reference = false
		initial_camera_position = Vector3.ZERO
		initial_camera_rotation = Quaternion.IDENTITY
		editor_target = Vector3(0.0, 0.0, -2.0)
		editor_yaw = 0.0
		editor_pitch = 0.08
		editor_distance = 3.0
		view_initialized = false
		has_pose = false
		_auto_fit_model_height()
		model_position = Vector3.ZERO
		model_rotation = Vector3.ZERO
		ground_y = 0.0
		ground_y_ready = false
		_apply_model_transform()
		_update_editor_camera()
	elif event is InputEventKey and event.pressed and event.keycode == KEY_ESCAPE:
		get_tree().quit()
	elif event is InputEventMouseButton:
		if event.button_index == MOUSE_BUTTON_LEFT:
			pan_dragging = event.pressed
		elif event.button_index == MOUSE_BUTTON_RIGHT:
			orbit_dragging = event.pressed
		elif event.pressed and event.button_index == MOUSE_BUTTON_WHEEL_UP:
			model_scale = minf(model_scale * 1.1, 100.0)
			_apply_model_transform()
		elif event.pressed and event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			model_scale = maxf(model_scale / 1.1, 0.01)
			_apply_model_transform()
	elif event is InputEventMouseMotion:
		if orbit_dragging:
			model_rotation.y += event.relative.x * 0.01
			model_rotation.x += event.relative.y * 0.01
			_apply_model_transform()
		elif pan_dragging:
			_apply_pan_motion(event.relative)
