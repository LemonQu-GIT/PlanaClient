class_name CastShadowController
extends RefCounted

# 模型投影阴影：每帧把骨架解析成一组「骨骼胶囊」（跟随蒙皮/动作），连同最强关键光
# 位置、虚拟相机参数一起写入相机背景材质（BG_DOF_SHADER_SRC 的阴影段）。背景每个
# 像素按深度重建世界坐标后与「光源 → 该点」线段做胶囊求交，命中即压暗——阴影因此
# 投在真实地板/墙面上并贴合其起伏（深度自适应），而不是一块贴在固定平面的假影子。
#
# 已知取舍：胶囊是人形体积的近似（头发/裙摆细节不投影），半影为固定窄带；
# 只有最强的 1 个关键光投影，多光源不叠加阴影。

const MAX_CAPSULES := 20            # 与着色器 uniform 数组上限一致
const SHADOW_MAX_STRENGTH := 0.75   # 阴影最大压暗量（0~1）
const SHADOW_SPEED := 5.0           # 阴影淡入淡出速率（1/秒）

# 胶囊规格：[骨A, 骨B, 半径(米), 尖端延长(米)]；骨B 为空时以骨A 的 Y 轴延长 tip 做端点。
# 半径按模型目标身高 1.38m 标定，运行时随用户缩放等比放大。
const CAPSULE_SPEC := [
	["DEF-spine", "chest", 0.130, 0.0],   # 骨盆→胸廓
	["chest", "neck", 0.115, 0.0],        # 胸腔
	["neck", "head", 0.050, 0.0],         # 脖子
	["head", "", 0.105, 0.140],           # 头（沿头骨轴向延伸）
	["DEF-shoulder.L", "DEF-upper_arm.L", 0.060, 0.0],
	["DEF-upper_arm.L", "DEF-forearm.L", 0.050, 0.0],
	["DEF-forearm.L", "DEF-hand.L", 0.045, 0.0],
	["DEF-hand.L", "", 0.050, 0.090],     # 手掌
	["DEF-shoulder.R", "DEF-upper_arm.R", 0.060, 0.0],
	["DEF-upper_arm.R", "DEF-forearm.R", 0.050, 0.0],
	["DEF-forearm.R", "DEF-hand.R", 0.045, 0.0],
	["DEF-hand.R", "", 0.050, 0.090],
	["DEF-thigh.L", "DEF-shin.L", 0.070, 0.0],
	["DEF-shin.L", "DEF-foot.L", 0.055, 0.0],
	["DEF-foot.L", "DEF-toe.L", 0.050, 0.0],
	["DEF-thigh.R", "DEF-shin.R", 0.070, 0.0],
	["DEF-shin.R", "DEF-foot.R", 0.055, 0.0],
	["DEF-foot.R", "DEF-toe.R", 0.050, 0.0],
]

var strength := 0.0  # 当前阴影强度（淡入淡出后），供外部调暗地面假阴影贴片

var _material: ShaderMaterial
var _camera: Camera3D
var _skeleton: Skeleton3D
var _viewport: SubViewport
var _bone_indices := []   # 与 CAPSULE_SPEC 对齐：[骨A索引, 骨B索引(-1=尖端延长)]
var _base_scale := 1.0    # build 时的骨架世界缩放，用于半径随模型缩放换算


func build(material: ShaderMaterial, camera: Camera3D, skeleton: Skeleton3D, vp: SubViewport, depth_uv_scale: Vector2) -> void:
	_material = material
	_camera = camera
	_skeleton = skeleton
	_viewport = vp
	if _material == null or _skeleton == null:
		return
	_base_scale = maxf(_skeleton.global_transform.basis.get_scale().y, 0.0001)
	for spec in CAPSULE_SPEC:
		var a := _skeleton.find_bone(spec[0])
		var b := _skeleton.find_bone(spec[1]) if spec[1] != "" else -1
		_bone_indices.append([a, b])
	_material.set_shader_parameter("shadow_depth_uv_scale", depth_uv_scale)


# 每帧调用：lights 为 OcclusionManager.key_lights（可能为空数组）
func update(delta: float, lights: Array) -> void:
	if _material == null:
		return
	var target := 0.0
	var light_pos := Vector3.ZERO
	if _skeleton != null and is_instance_valid(_skeleton) and not lights.is_empty():
		# 最强关键光作为投影光源
		var best_energy := -1.0
		for entry in lights:
			var e := float(entry.get("energy", 0.0))
			if e > best_energy:
				best_energy = e
				light_pos = entry.get("pos", Vector3.ZERO)
		if best_energy > 0.0 and _write_capsules():
			target = clampf(best_energy, 0.0, 1.0) * SHADOW_MAX_STRENGTH
	strength = move_toward(strength, target, delta * SHADOW_SPEED)
	_material.set_shader_parameter("shadow_strength", strength)
	if strength <= 0.001:
		_material.set_shader_parameter("shadow_cap_count", 0)
		return
	_material.set_shader_parameter("shadow_light_pos", light_pos)
	# 虚拟相机世界参数（背景像素 + 深度 → 世界坐标 的重建基）
	var xf := _camera.global_transform
	_material.set_shader_parameter("shadow_cam_pos", xf.origin)
	_material.set_shader_parameter("shadow_cam_right", xf.basis.x)
	_material.set_shader_parameter("shadow_cam_up", xf.basis.y)
	_material.set_shader_parameter("shadow_cam_back", xf.basis.z)
	var tan_y := tan(deg_to_rad(_camera.fov) * 0.5)
	var aspect := 1.0
	if _viewport != null and _viewport.size.y > 0:
		aspect = float(_viewport.size.x) / float(_viewport.size.y)
	_material.set_shader_parameter("shadow_cam_tan", Vector2(tan_y * aspect, tan_y))


# 把胶囊规格解析成世界坐标写入着色器数组；全部骨骼缺失时返回 false
func _write_capsules() -> bool:
	var count := 0
	var caps_a := PackedVector3Array()
	var caps_b := PackedVector3Array()
	var caps_r := PackedFloat32Array()
	caps_a.resize(MAX_CAPSULES)
	caps_b.resize(MAX_CAPSULES)
	caps_r.resize(MAX_CAPSULES)
	var sk_xf := _skeleton.global_transform
	var radius_scale := sk_xf.basis.get_scale().y / _base_scale
	for i in range(_bone_indices.size()):
		if count >= MAX_CAPSULES:
			break
		var pair: Array = _bone_indices[i]
		var ia: int = pair[0]
		if ia < 0:
			continue
		var spec: Array = CAPSULE_SPEC[i]
		var pose_a := sk_xf * _skeleton.get_bone_global_pose(ia)
		var a := pose_a.origin
		var b := Vector3.ZERO
		var ib: int = pair[1]
		if ib >= 0:
			b = (sk_xf * _skeleton.get_bone_global_pose(ib)).origin
		else:
			# 尖端延长：沿骨骼 Y 轴（指向骨尾）延伸 tip 长度
			b = a + pose_a.basis.y.normalized() * float(spec[3]) * radius_scale
		caps_a[count] = a
		caps_b[count] = b
		caps_r[count] = float(spec[2]) * radius_scale
		count += 1
	if count == 0:
		return false
	_material.set_shader_parameter("shadow_cap_count", count)
	_material.set_shader_parameter("shadow_cap_a", caps_a)
	_material.set_shader_parameter("shadow_cap_b", caps_b)
	_material.set_shader_parameter("shadow_cap_r", caps_r)
	return true
