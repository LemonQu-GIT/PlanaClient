class_name DofController
extends RefCounted

# 摄像头背景景深（DOF）：对焦距离 = 沿视线发射采样射线、与模型「骨骼胶囊」
# 解析求交得到的表面距离（背对模型/视线偏离模型时无命中 → 景深淡出），
# 每帧把对焦距离与景深总量写入相机背景的 canvas_item 模糊材质。

const DOF_BLUR_STRENGTH := 5.0    # CoC(1/米) → 模糊半径（画布像素）换算系数
const DOF_MAX_BLUR_PX := 20.0     # 单像素最大模糊半径（画布像素）
const DOF_BOKEH_MIX := 1.0        # 0=旧均值盘形 1=bokeh（亮度加权+max 混合）
const DOF_BOKEH_GAIN := 2.0       # 高光采样权重放大系数
const DOF_BOKEH_THRESHOLD := 0.5  # 视为「高光」的亮度下限
const DOF_BOKEH_MAX_GAIN := 0.85  # max 混合的最亮采样保留比例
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

const ARShadersLib := preload("res://ar_shaders.gd")


var material: ShaderMaterial
var model_material: ShaderMaterial    # 模型图层景深材质（挂在模型层显示节点上）
var focus_distance := 0.0            # 当前平滑后的对焦距离（米），0 = 未初始化
var dof_amount := 0.0                # 景深总量 0~1（模型不可见时淡出）

var _skeleton: Skeleton3D
var _camera: Camera3D
var _camera_view: TextureRect      # 背景显示节点（全幅），其尺寸即合成画布尺寸
var _image_size := Vector2i.ZERO   # 相机图尺寸缓存（blur_texel 换算用）
var _canvas_size := Vector2i.ZERO  # 合成画布尺寸缓存（随串流分辨率变化）
var _model_viewport: SubViewport
var _model_viewport_size := Vector2i.ZERO


func build(camera_view: TextureRect, camera: Camera3D, depth_uv_rotation: int) -> void:
	var shader := Shader.new()
	shader.code = ARShadersLib.BG_DOF_SHADER_SRC
	material = ShaderMaterial.new()
	material.shader = shader
	material.set_shader_parameter("depth_uv_rotation", depth_uv_rotation & 3)
	material.set_shader_parameter("blur_strength", DOF_BLUR_STRENGTH)
	material.set_shader_parameter("max_blur_px", DOF_MAX_BLUR_PX)
	material.set_shader_parameter("near_sharp_margin", DOF_NEAR_SHARP_MARGIN)
	material.set_shader_parameter("bokeh_mix", DOF_BOKEH_MIX)
	material.set_shader_parameter("bokeh_gain", DOF_BOKEH_GAIN)
	material.set_shader_parameter("bokeh_threshold", DOF_BOKEH_THRESHOLD)
	material.set_shader_parameter("bokeh_max_gain", DOF_BOKEH_MAX_GAIN)
	camera_view.material = material
	_camera_view = camera_view
	_camera = camera


func set_skeleton(value: Skeleton3D) -> void:
	_skeleton = value


# 模型图层（透明 SubViewport 的显示 TextureRect）接入同一套景深：focus_distance /
# dof_amount 每帧随背景一起更新；胶囊与相机基由 cast_shadow_controller 同步写入
# 背景与模型两份材质。对焦距离 = 模型最近表面，因此模型层模糊只落在「比对焦面
# 远出近场清晰容差」的身体部分（镜头贴近时的躯干/腿脚、伸向镜头的手反衬出的身体）。
func build_model_layer(model_view: TextureRect, viewport: SubViewport) -> void:
	var shader := Shader.new()
	shader.code = ARShadersLib.MODEL_DOF_SHADER_SRC
	model_material = ShaderMaterial.new()
	model_material.shader = shader
	model_material.set_shader_parameter("blur_strength", DOF_BLUR_STRENGTH)
	model_material.set_shader_parameter("max_blur_px", DOF_MAX_BLUR_PX)
	model_material.set_shader_parameter("near_sharp_margin", DOF_NEAR_SHARP_MARGIN)
	model_material.set_shader_parameter("bokeh_mix", DOF_BOKEH_MIX)
	model_material.set_shader_parameter("bokeh_gain", DOF_BOKEH_GAIN)
	model_material.set_shader_parameter("bokeh_threshold", DOF_BOKEH_THRESHOLD)
	model_material.set_shader_parameter("bokeh_max_gain", DOF_BOKEH_MAX_GAIN)
	model_view.material = model_material
	_model_viewport = viewport


# 首次接入深度纹理（1x1 占位）
func set_depth_texture(tex: Texture2D) -> void:
	if material != null and tex != null:
		material.set_shader_parameter("depth_tex", tex)


# 深度纹理尺寸变化时同步纹理与 texel
func sync_depth_texture(tex: Texture2D, size: Vector2) -> void:
	if material == null:
		return
	material.set_shader_parameter("depth_tex", tex)
	material.set_shader_parameter("depth_texel", Vector2(1.0 / maxf(size.x, 1), 1.0 / maxf(size.y, 1)))


func update(delta: float, image_size: Vector2, has_depth: bool, model_visible: bool) -> void:
	if material == null:
		return
	var target := 0.0
	if has_depth and model_visible:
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
	material.set_shader_parameter("focus_distance", focus_distance)
	material.set_shader_parameter("dof_amount", dof_amount)
	if model_material != null:
		model_material.set_shader_parameter("focus_distance", focus_distance)
		model_material.set_shader_parameter("dof_amount", dof_amount)
		_update_model_blur_texel()
	#if Engine.get_process_frames() % 30 == 0:
		#print("DOF dbg focus=%.3f amount=%.2f margin=%s has_depth=%s" % [
		#	focus_distance, dof_amount,
		#	material.get_shader_parameter("near_sharp_margin"), has_depth])
	_update_blur_texel(image_size)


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
	if _skeleton == null or not is_instance_valid(_skeleton):
		return 0.0
	var cam := _camera
	var origin := cam.global_position
	var basis := cam.global_transform.basis
	var forward := -basis.z
	var right := basis.x
	var up := basis.y
	# 本帧骨骼世界坐标 + 父骨骼索引（胶囊 = 骨骼→父骨骼线段），供 5 条射线复用
	var sk := _skeleton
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


# blur_texel = 画布像素 → 相机图 UV 的换算系数（COVERED 显示尺寸的倒数），
# 相机图或画布尺寸变化时才重算。画布 = camera_view 的实际尺寸（全幅锚点下
# 等于串流合成视口分辨率），不再依赖窗口 content_scale
func _update_blur_texel(image_size: Vector2) -> void:
	if image_size.x <= 1 or image_size.y <= 1:
		return
	if _camera_view == null:
		return
	var canvas := _camera_view.size
	if canvas.x <= 1.0 or canvas.y <= 1.0:
		return
	if image_size == Vector2(_image_size) and canvas == Vector2(_canvas_size):
		return
	_image_size = Vector2i(image_size)
	_canvas_size = Vector2i(canvas)
	var fs := Vector2(image_size)
	var cover := maxf(canvas.x / fs.x, canvas.y / fs.y)
	var displayed := fs * cover
	material.set_shader_parameter("blur_texel", Vector2(1.0 / displayed.x, 1.0 / displayed.y))


# 模型层 blur_texel = 画布像素 → 模型视口 UV 的换算系数。模型视口以画布设计分辨率
# 渲染且显示时无裁剪（1 画布像素 = 1 视口像素），所以 = 1/视口分辨率，尺寸变化才重算
func _update_model_blur_texel() -> void:
	if _model_viewport == null:
		return
	var sz := Vector2(_model_viewport.size)
	if sz.x <= 1.0 or sz.y <= 1.0 or sz == Vector2(_model_viewport_size):
		return
	_model_viewport_size = Vector2i(sz)
	model_material.set_shader_parameter("blur_texel", Vector2(1.0 / sz.x, 1.0 / sz.y))
