extends RefCounted

# MMD 自己影控制器：把模型（含布料网格）用正交相机从 toon 主光方向渲进一张小
# 深度图（RG 16bit 线性深度，白背景 = 解码深度 1.0 = 无遮挡），逐帧把纹理与光
# 相机基广播给所有遮挡材质；OCCLUSION_SHADER_SRC 的 toon 分支用世界坐标反投影
# 采样，被挡片段的明暗带直接压进阴影侧（= 落进 ramp 的阴影色），得到发丝上脸/
# 躯干投影裙子的自己影。
#
# 孪生体复用 halo_glow 幽灵副本的挂法：同 mesh/skin/skeleton NodePath/transform
# 且加在源网格同父节点下 → 骨骼姿态自动共享，无需逐帧搬运骨骼；布料 ArrayMesh
# 是原地 clear_surfaces/add_surface 更新，同一资源引用自动跟随。逐帧只同步
# transform/visible（Halo 浮动等节点级动态）。所有 SubViewport 共享同一 World3D
# （无 own_world_3d），深度相机放任意位置都能看到模型。
#
# 调参常量集中在 occlusion_manager.gd 的 SELF_SHADOW_* 段。

const ArShadersLib := preload("res://ar_shaders.gd")
const OcclusionManagerScript := preload("res://occlusion_manager.gd")

const SHADOW_LAYER := 4              # 第 3 视觉层（bit 值 4）：主相机剔除、深度相机独占
const CAM_DIST := 3.0                # 光相机到模型中心的距离（米）
const CENTER_HEIGHT_RATIO := 0.5     # 身体中心 = anchor + UP × target_height × 该比例
const ORTHO_HEIGHT_FACTOR := 1.2     # 正交视口全高 = 身高 × 该比例（覆盖全身 + 余量）
const ORTHO_SMOOTH := 4.0            # 视口尺寸平滑速度（每秒指数趋近）
const ORTHO_MIN := 1.5
const ORTHO_MAX := 4.0

var _occlusion = null                # OcclusionManager 实例（broadcast_self_shadow 的落点）
var _viewport: SubViewport
var _camera: Camera3D
var _depth_material: ShaderMaterial
var _twins: Array = []               # {"src": MeshInstance3D, "twin": MeshInstance3D}
var _bundles: Array = []             # [{"model_stage": …, "profile": …}, …]
var _ortho := 1.7
var _active := false                 # 上次广播的开关状态（变化时才写 uniform，省逐帧开销）
var _twins_visible := true


## host：SubViewport 挂载点（receiver 自己）；occlusion：共享 OcclusionManager；
## bundles：receiver.characters.values()（须在 _setup_bundle_systems 之后调用，
## 孪生体扫描才能吃到 SkirtCloth 等布料网格）；main_camera：虚拟相机，剔除深度层。
func build(host: Node, occlusion, bundles: Array, main_camera: Camera3D) -> void:
	_occlusion = occlusion
	_bundles = bundles
	var map_size := int(OcclusionManagerScript.SELF_SHADOW_MAP_SIZE)
	_viewport = SubViewport.new()
	_viewport.size = Vector2i(map_size, map_size)
	_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	host.add_child(_viewport)
	# 白色背景 = 深度编码 1.0（无遮挡）；用相机 Environment 指定，视口默认清屏色不可控
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color.WHITE
	_camera = Camera3D.new()
	_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	_camera.keep_aspect = Camera3D.KEEP_HEIGHT
	_camera.near = float(OcclusionManagerScript.SELF_SHADOW_NEAR)
	_camera.far = float(OcclusionManagerScript.SELF_SHADOW_FAR)
	_camera.cull_mask = SHADOW_LAYER
	_camera.environment = env
	_viewport.add_child(_camera)
	_camera.current = true

	_depth_material = ShaderMaterial.new()
	var shader := Shader.new()
	shader.code = ArShadersLib.SELF_SHADOW_DEPTH_SHADER_SRC
	_depth_material.shader = shader
	_depth_material.set_shader_parameter("cam_near", float(OcclusionManagerScript.SELF_SHADOW_NEAR))
	_depth_material.set_shader_parameter("cam_far", float(OcclusionManagerScript.SELF_SHADOW_FAR))

	for b in bundles:
		var stage = b.get("model_stage")
		if stage != null and stage.imported_scene != null:
			_scan_and_twin(stage.imported_scene)

	# 主相机看不到深度层（halo 幽灵副本第 2 层的同款处理）
	if main_camera != null:
		main_camera.cull_mask &= ~SHADOW_LAYER


## 每帧调用（receiver._process，cast_shadow.update 之后）。toon_on=false 时关闭
## 深度视口渲染并向材质广播 self_shadow_enabled=false。
func update(delta: float, bundles: Array, toon_on: bool) -> void:
	if _viewport == null:
		return
	if bundles != null and not bundles.is_empty():
		_bundles = bundles
	var active: bool = toon_on and bool(OcclusionManagerScript.SELF_SHADOW_ENABLED)
	if not active:
		if _viewport.render_target_update_mode != SubViewport.UPDATE_DISABLED:
			_viewport.render_target_update_mode = SubViewport.UPDATE_DISABLED
			_set_twins_visible(false)
		if _active:
			_active = false
			_broadcast(false)
		return
	if not _twins_visible:
		_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
		_set_twins_visible(true)
	# 孪生体逐帧同步：visible 跟随源网格（junk/换装），transform 覆盖 Halo 浮动等
	# 节点级动态；骨骼姿态经共享 skeleton 自动跟随，无需同步
	for t in _twins:
		var twin: MeshInstance3D = t["twin"]
		var src = t["src"]
		if not is_instance_valid(src):
			twin.visible = false
			continue
		twin.visible = src.visible
		twin.transform = src.transform
	# 相机取所有模型身体中心的最小覆盖（单模型 = 全身，多模型取中点 + 间距）
	var centers: Array = []
	var max_height := 0.0
	for b in _bundles:
		var stage = b.get("model_stage")
		if stage == null or stage.imported_scene == null:
			continue
		var anchor: Node = stage.imported_scene.get_parent()
		if anchor == null:
			continue
		var height: float = float(b.get("profile", {}).get("target_height", 1.0))
		max_height = maxf(max_height, height)
		centers.append(anchor.global_transform.origin + Vector3.UP * (height * CENTER_HEIGHT_RATIO))
	if centers.is_empty():
		return
	var mid := Vector3.ZERO
	for c in centers:
		mid += c
	mid /= float(centers.size())
	var spread := 0.0
	for c in centers:
		spread = maxf(spread, mid.distance_to(c))
	var want := clampf(spread + max_height * ORTHO_HEIGHT_FACTOR, ORTHO_MIN, ORTHO_MAX)
	_ortho = lerpf(_ortho, want, minf(1.0, delta * ORTHO_SMOOTH))
	# 正交相机基：z 轴指向光源（back），x/y 张成深度图 uv 平面；up 取世界 UP 的
	# 垂直分量（主光方向远非竖直，退化分支仅兜底）
	var back := Vector3(OcclusionManagerScript.TOON_LIGHT_DIRECTION).normalized()
	var right := Vector3.UP.cross(back)
	if right.length_squared() < 0.000001:
		right = Vector3.RIGHT
	right = right.normalized()
	var up := back.cross(right).normalized()
	_camera.global_transform = Transform3D(Basis(right, up, back), mid + back * CAM_DIST)
	_camera.size = _ortho
	_broadcast(true)


func _broadcast(active: bool) -> void:
	_active = active
	if _occlusion == null or _viewport == null:
		return
	var xf := _camera.global_transform
	_occlusion.broadcast_self_shadow(_viewport.get_texture(), xf.origin, xf.basis, _ortho, active)


func _set_twins_visible(v: bool) -> void:
	_twins_visible = v
	for t in _twins:
		(t["twin"] as MeshInstance3D).visible = v


## 扫描模型树：可见、非 Halo（真身光环/HaloGlowGhost 幽灵都不需要自己影）的
## MeshInstance3D 建孪生体。透明叠层（Facial 等）与脸同深度、不影响剪影，一并收录。
func _scan_and_twin(node: Node) -> void:
	if node is MeshInstance3D:
		var mi := node as MeshInstance3D
		if mi.mesh != null and mi.visible:
			var key := str(mi.name).to_lower()
			if "halo" not in key:
				var twin := MeshInstance3D.new()
				twin.name = "%s_ShadowDepth" % mi.name
				twin.mesh = mi.mesh
				twin.skin = mi.skin
				# 与真身同父 → skeleton NodePath 相对路径一致，姿态自动共享
				#（halo_glow 幽灵副本同款挂法）
				twin.skeleton = mi.skeleton
				twin.transform = mi.transform
				twin.layers = SHADOW_LAYER
				twin.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				twin.material_override = _depth_material
				mi.get_parent().add_child(twin)
				_twins.append({"src": mi, "twin": twin})
	for c in node.get_children():
		_scan_and_twin(c)
