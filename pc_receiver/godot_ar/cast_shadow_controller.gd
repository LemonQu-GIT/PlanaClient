class_name CastShadowController
extends RefCounted

# 模型投影阴影：每帧把骨架解析成一组「骨骼胶囊」（跟随蒙皮/动作），连同关键光
# 位置、虚拟相机参数一起写入相机背景材质（BG_DOF_SHADER_SRC 的阴影段）。背景每个
# 像素按深度重建世界坐标后与「光源 → 该点」线段做胶囊求交，命中即压暗——阴影因此
# 投在真实地板/墙面上并贴合其起伏（深度自适应），而不是一块贴在固定平面的假影子。
#
# 光源选择带滞回与平滑（防止阴影瞬移）：优先跟随上一帧的光源（按距离识别同一盏），
# 只有另一盏灯明显更亮（超 HYSTERESIS 倍）才切换；光源位置再做指数平滑，检测端的
# 残余抖动不会直接写进阴影。灯短暂丢失时其能量在检测端缓慢衰减，阴影渐淡而非立即消失。
#
# 已知取舍：胶囊是人形体积的近似（头发/裙摆细节不投影），半影为固定窄带；
# 只有 1 个关键光投影，多光源不叠加阴影。内建实时阴影 + shadow_to_opacity 捕捉面
# （路线 A）在 gl_compatibility 下实测不可用（透明材质收不到阴影，godot#91496），
# 已回退；若将来换 Forward+/Mobile 渲染器可重启该方案。

const MAX_CAPSULES := 20            # 与着色器 uniform 数组上限一致
const SHADOW_MAX_STRENGTH := 0.75   # 阴影最大压暗量（0~1）
const SHADOW_SPEED := 5.0           # 阴影淡入淡出速率（1/秒）
const LIGHT_SWITCH_DIST := 0.5      # 相距小于该值（米）视为同一盏灯的位置漂移
const LIGHT_SWITCH_HYSTERESIS := 1.3  # 别的灯能量超过当前灯该倍数且位置不同才切换光源
const LIGHT_POS_SMOOTH := 4.0       # 光源位置指数平滑速率（1/秒）：越大跟随越快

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

var _materials: Array = []  # [0] = 背景材质，其余为共享胶囊/相机基的材质（模型层景深）
var _camera: Camera3D
var _skeleton: Skeleton3D
var _viewport: SubViewport
var _bone_indices := []   # 与 CAPSULE_SPEC 对齐：[骨A索引, 骨B索引(-1=尖端延长)]
var _base_scale := 1.0    # build 时的骨架世界缩放，用于半径随模型缩放换算
var _has_light := false   # 是否已有跟随中的光源（跨帧滞回状态）
var _light_pos := Vector3.ZERO  # 平滑后的投影光源世界坐标


func build(materials: Array, camera: Camera3D, skeleton: Skeleton3D, vp: SubViewport, depth_uv_scale: Vector2) -> void:
	_materials = materials
	_camera = camera
	_skeleton = skeleton
	_viewport = vp
	if _materials.is_empty() or _skeleton == null:
		return
	_base_scale = maxf(_skeleton.global_transform.basis.get_scale().y, 0.0001)
	for spec in CAPSULE_SPEC:
		var a := _skeleton.find_bone(spec[0])
		var b := _skeleton.find_bone(spec[1]) if spec[1] != "" else -1
		_bone_indices.append([a, b])
	for m in _materials:
		m.set_shader_parameter("shadow_depth_uv_scale", depth_uv_scale)


# 每帧调用：lights 为 OcclusionManager.key_lights（可能为空数组）
func update(delta: float, lights: Array) -> void:
	if _materials.is_empty():
		return
	var caps_ok := false
	var target := 0.0
	if _skeleton != null and is_instance_valid(_skeleton):
		var pick := _pick_light(lights, delta)
		# 胶囊与相机基每帧都写、与有没有灯光无关：模型层景深（dof_controller 的
		# 模型模糊材质）同样依赖它们；背景阴影另有 strength 门控，不受影响
		caps_ok = _write_capsules()
		if bool(pick["picked"]):
			target = clampf(float(pick["energy"]), 0.0, 1.0) * SHADOW_MAX_STRENGTH
	strength = move_toward(strength, target, delta * SHADOW_SPEED)
	# 虚拟相机世界参数（像素 → 视线/世界坐标 的重建基）
	var xf := _camera.global_transform
	var tan_y := tan(deg_to_rad(_camera.fov) * 0.5)
	var aspect := 1.0
	if _viewport != null and _viewport.size.y > 0:
		aspect = float(_viewport.size.x) / float(_viewport.size.y)
	var cam_tan := Vector2(tan_y * aspect, tan_y)
	for m in _materials:
		m.set_shader_parameter("shadow_strength", strength)
		m.set_shader_parameter("shadow_cam_pos", xf.origin)
		m.set_shader_parameter("shadow_cam_right", xf.basis.x)
		m.set_shader_parameter("shadow_cam_up", xf.basis.y)
		m.set_shader_parameter("shadow_cam_back", xf.basis.z)
		m.set_shader_parameter("shadow_cam_tan", cam_tan)
		if caps_ok:
			m.set_shader_parameter("shadow_light_pos", _light_pos)
		else:
			m.set_shader_parameter("shadow_cap_count", 0)


# 光源选择（滞回 + 位置平滑）：返回 {"picked": bool, "energy": float}，
# 平滑后的位置写入 _light_pos。优先跟随上一帧的光源（按距离识别同一盏灯，
# 其能量衰减时阴影跟着变淡）；只有另一盏灯明显更亮且位置不同才切换；无记忆
# 或记忆中的灯已从列表消失时取最强关键光。灯列表为空时清空记忆。
func _pick_light(lights: Array, delta: float) -> Dictionary:
	var out := {"picked": false, "energy": 0.0}
	if lights.is_empty():
		_has_light = false
		return out
	var picked_pos := Vector3.ZERO
	var picked_energy := 0.0
	var found := false
	if _has_light:
		# 跟随记忆中的灯：数组里找距上次位置最近（< SWITCH_DIST）的条目
		var best_d := LIGHT_SWITCH_DIST
		for entry in lights:
			var p: Vector3 = entry.get("pos", Vector3.ZERO)
			var d := p.distance_to(_light_pos)
			if d < best_d:
				best_d = d
				picked_pos = p
				picked_energy = float(entry.get("energy", 0.0))
				found = true
	if not found:
		# 无记忆或记忆已消失：取最强关键光
		var best_energy := 0.0
		for entry in lights:
			var e := float(entry.get("energy", 0.0))
			if e > best_energy:
				best_energy = e
				picked_pos = entry.get("pos", Vector3.ZERO)
				picked_energy = e
				found = true
	else:
		# 滞回：别的灯明显更亮（超倍数）且位置不同才切换，防止亮度接近的灯
		# 因检测噪声来回互换导致阴影瞬移
		var strongest_energy := picked_energy
		var strongest_pos := picked_pos
		for entry in lights:
			var e := float(entry.get("energy", 0.0))
			if e > strongest_energy:
				strongest_energy = e
				strongest_pos = entry.get("pos", Vector3.ZERO)
		if strongest_energy > picked_energy * LIGHT_SWITCH_HYSTERESIS \
				and strongest_pos.distance_to(picked_pos) > LIGHT_SWITCH_DIST:
			picked_pos = strongest_pos
			picked_energy = strongest_energy
	if not found:
		return out
	if _has_light:
		# 指数平滑：检测端的残余位置抖动不再直接写进阴影
		_light_pos = _light_pos.lerp(picked_pos, 1.0 - exp(-LIGHT_POS_SMOOTH * delta))
	else:
		_light_pos = picked_pos
		_has_light = true
	out["picked"] = true
	out["energy"] = picked_energy
	return out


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
	for m in _materials:
		m.set_shader_parameter("shadow_cap_count", count)
		m.set_shader_parameter("shadow_cap_a", caps_a)
		m.set_shader_parameter("shadow_cap_b", caps_b)
		m.set_shader_parameter("shadow_cap_r", caps_r)
	return true
