class_name ModelStage
extends RefCounted

# 模型舞台：加载 GLB 场景、等比缩放到目标身高、位置/旋转/缩放变换、
# 地面软阴影贴片与 Halo 浮动动画。

const SCENE_PATH := "res://scene.glb"
const TARGET_MODEL_HEIGHT := 1.38  # 模型目标高度（米），等价 138 cm
const MODEL_GROUND_OFFSET := 0.0   # 模型原点相对脚底的高度偏移（米），如果模型原点不在脚底可调整此值
const SHADOW_Y_OFFSET := 0.01      # 地面阴影相对地面抬升，避免与地面重叠闪烁
const SHADOW_SCALE := 0.8          # 阴影贴片相对模型足底范围的缩小比例
const HALO_FLOAT_AMPLITUDE := 0.01
const HALO_FLOAT_SPEED := 2.0

# 多模型：实例参数（缺省 = 普拉娜），由 profile 注入（apply_profile）。
# 上面的 const 保留给诊断脚本/pose_editor 等旧引用。
var scene_path := SCENE_PATH
var target_height := TARGET_MODEL_HEIGHT
var ground_offset := MODEL_GROUND_OFFSET
# halo 网格名（浮空动画用；profile 提供，缺省普拉娜的 "Halo"）
var halo_mesh_name := "Halo"

const ARShadersLib := preload("res://ar_shaders.gd")

var imported_scene: Node3D
var skeleton: Skeleton3D
var model_scale := 0.4
# auto_fit_height 算出的"1.0 倍"比例；剧情全局尺寸（size_factor）叠加在它之上
var base_scale := 0.4
# 剧情属性「模型尺寸」的倍数（1.0 = 默认身高 ≈1.38m）。放进 model_scale 而不是
# 单独一套变换，动作根位移换算/贴地阴影/投影阴影半径等既有链路自动跟随。
var size_factor := 1.0
var model_position := Vector3.ZERO
var model_rotation := Vector3.ZERO
var model_footprint := Vector2(0.6, 0.6)  # 模型原始包围盒在 XZ 平面的尺寸（米）
var last_error := ""

# ARDY 动作根位移（角色局部空间、世界米）。作用于 _motion_anchor 节点整体平移模型，
# 与 model_position（用户拖拽/贴地摆放）相加互不冲突；朝向随 model_rotation 旋转。
var motion_offset := Vector3.ZERO
# 用户手动摆放的"家"位置（XZ；Y 每次贴地重算）。recenter_model 命令把角色
# 从走远的位置拉回这里；用户拖动模型时自动更新，所以"家"= 最后一次手动摆的位置。
var home_position := Vector3.ZERO

var _world_root: Node3D
var _motion_anchor: Node3D
var _ground_shadow: MeshInstance3D
var _halo_object: MeshInstance3D
var _halo_base_position := Vector3.ZERO
var _halo_time := 0.0


func setup(world_root: Node3D) -> void:
	_world_root = world_root


## 注入模型 profile（必须在 load_scene 之前调用；空 profile = 普拉娜默认值）
func apply_profile(profile: Dictionary) -> void:
	scene_path = str(profile.get("scene_path", scene_path))
	target_height = float(profile.get("target_height", target_height))
	ground_offset = float(profile.get("ground_offset", ground_offset))
	halo_mesh_name = str(profile.get("halo_mesh_name", halo_mesh_name))


# 加载模型 → 贴地阴影 → 等比缩放 → 应用变换 → 记录骨骼与 Halo。
# 失败时 last_error 给出原因，imported_scene 保持 null。
func load_scene() -> Node3D:
	if not ResourceLoader.exists(scene_path):
		last_error = "missing %s; export the character glb into the godot_ar project" % scene_path
		return null
	var packed_scene := load(scene_path) as PackedScene
	if packed_scene == null:
		last_error = "failed to load %s" % SCENE_PATH
		return null
	imported_scene = packed_scene.instantiate()
	_motion_anchor = Node3D.new()
	_motion_anchor.name = "MotionAnchor"
	_world_root.add_child(_motion_anchor)
	_motion_anchor.add_child(imported_scene)
	_create_ground_shadow()
	auto_fit_height()
	apply_transform()
	skeleton = find_skeleton(imported_scene)
	_setup_halo()
	return imported_scene


static func find_skeleton(node: Node) -> Skeleton3D:
	if node is Skeleton3D:
		return node as Skeleton3D
	for c in node.get_children():
		var found := find_skeleton(c)
		if found != null:
			return found
	return null


static func find_mesh_instance(node: Node, wanted: String) -> MeshInstance3D:
	if node is MeshInstance3D and node.name == wanted:
		return node as MeshInstance3D
	for c in node.get_children():
		var found := find_mesh_instance(c, wanted)
		if found != null:
			return found
	return null


# 重置视角/拖拽时调用：重新按原始尺寸计算缩放，归零位置与旋转
func reset_transform() -> void:
	auto_fit_height()
	model_position = Vector3.ZERO
	model_rotation = Vector3.ZERO
	motion_offset = Vector3.ZERO
	apply_transform()


# ARDY 动作根位移入口（角色局部空间、世界米；ardy_motion_client 每帧调用）
func set_motion_offset(offset: Vector3) -> void:
	motion_offset = offset
	_update_motion_anchor()


# 根位移写进 MotionAnchor 的 position（角色局部向量按模型朝向旋转到世界方向）；
# anchor 在缩放的 imported_scene 之外，因此偏移量是世界米，不随模型缩放。
func _update_motion_anchor() -> void:
	if _motion_anchor == null:
		return
	_motion_anchor.position = Basis.from_euler(model_rotation) * motion_offset


func set_model_position(value: Vector3) -> void:
	model_position = value
	apply_transform()


## 记下当前**视觉位置**的 XZ 为"家"（用户拖拽模型时调用）。
## 必须算上 MotionAnchor 的动作根位移：拖动时角色显示在 base+offset，
## 用户眼里的"这里"是视觉位置，不是底层 base。Y 由贴地逻辑独立维护。
func mark_home() -> void:
	var visual: Vector3 = model_position \
		+ Basis.from_euler(model_rotation) * motion_offset
	home_position = Vector3(visual.x, 0.0, visual.z)


## 回到"家"的位置（recenter_model 命令）：清掉动作累积位移，XZ 回 home，
## Y 保留当前贴地高度，避免高度跳变。
func recenter_to_home() -> void:
	motion_offset = Vector3.ZERO
	model_position = Vector3(home_position.x, model_position.y, home_position.z)
	apply_transform()


func set_model_rotation(value: Vector3) -> void:
	model_rotation = value
	apply_transform()


func set_model_scale(value: float) -> void:
	model_scale = value
	apply_transform()


## 全局尺寸倍数（剧情属性「模型尺寸」）：叠加在自动拟合比例上，1.0 = 默认身高，
## 2.0 = 两倍大。改完立刻重算变换与脚下软阴影。
func set_size_factor(value: float) -> void:
	size_factor = clampf(value, 0.05, 10.0)
	model_scale = base_scale * size_factor
	apply_transform()


func apply_transform() -> void:
	if imported_scene == null:
		return
	imported_scene.position = model_position
	imported_scene.rotation = model_rotation
	imported_scene.scale = Vector3.ONE * model_scale
	_update_motion_anchor()
	_update_ground_shadow()


func update_halo(delta: float) -> void:
	if _halo_object == null or not is_instance_valid(_halo_object):
		return
	_halo_time += delta
	_halo_object.position = _halo_base_position + Vector3.UP * (sin(_halo_time * HALO_FLOAT_SPEED) * HALO_FLOAT_AMPLITUDE)


func _setup_halo() -> void:
	_halo_object = find_mesh_instance(imported_scene, halo_mesh_name)
	if _halo_object == null:
		_halo_object = find_mesh_instance(imported_scene, "HALO")
	if _halo_object != null:
		_halo_base_position = _halo_object.position


func get_halo() -> MeshInstance3D:
	return _halo_object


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


# 按原始尺寸计算模型高度，反推缩放系数使模型等高为 target_height（默认 138cm）
func auto_fit_height() -> void:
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
	base_scale = target_height / natural_height
	model_scale = base_scale * size_factor
	model_footprint = Vector2(aabb.size.x, aabb.size.z)


# 在地面下创建一个淡淡的软阴影贴片，弥补无真实光源时模型脚下空荡荡的违和感
func _create_ground_shadow() -> void:
	_ground_shadow = MeshInstance3D.new()
	_ground_shadow.name = "GroundShadow"
	var plane := PlaneMesh.new()
	plane.size = Vector2(model_footprint.x * model_scale, model_footprint.y * model_scale) * SHADOW_SCALE
	var shader := Shader.new()
	shader.code = ARShadersLib.GROUND_SHADOW_SHADER
	var mat := ShaderMaterial.new()
	mat.shader = shader
	mat.set_shader_parameter("opacity", 0.18)
	mat.set_shader_parameter("softness", Vector2(0.2, 0.5))
	plane.material = mat
	_ground_shadow.mesh = plane
	# 假阴影贴片不参与真实投影：它悬在真阴影捕捉面（cast_shadow_controller）上方，
	# 若投进 shadow map 会把灯挡住、让整个捕捉面变黑
	_ground_shadow.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_world_root.add_child(_ground_shadow)


func _update_ground_shadow() -> void:
	if _ground_shadow == null:
		return
	var w := model_footprint.x * model_scale * SHADOW_SCALE
	var d := model_footprint.y * model_scale * SHADOW_SCALE
	if w <= 0.001 or d <= 0.001:
		_ground_shadow.visible = false
		return
	_ground_shadow.visible = true
	var plane := _ground_shadow.mesh as PlaneMesh
	if plane != null:
		plane.size = Vector2(w, d)
	_ground_shadow.position = Vector3(
		model_position.x,
		model_position.y - ground_offset + SHADOW_Y_OFFSET,
		model_position.z)


# 调整地面软阴影贴片的强度（真实投影阴影激活时外部调低它，避免双重阴影）
func set_ground_shadow_opacity(value: float) -> void:
	if _ground_shadow == null:
		return
	var mat := _ground_shadow.mesh.material as ShaderMaterial
	if mat != null:
		mat.set_shader_parameter("opacity", value)
