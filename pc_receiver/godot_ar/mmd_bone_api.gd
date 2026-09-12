class_name MMDBoneAPI
extends RefCounted
## 基于骨骼的模型动作控制 API（针对 scene.glb 的 Rigify 骨架）。
##
## 重要背景：glTF 导出不会携带 Blender 的约束（Constraint）与 IK 求解器，
## 因此 Rigify 的控制骨骼（upper_arm_fk、foot_ik 等）在 Godot 里转动不会带动模型。
## 本 API 直接驱动实际蒙皮的 DEF-* 变形骨骼，并允许用语义名（如 "upper_arm.L"），
## 会自动映射到对应的 DEF 骨骼；找不到映射时按原名查找。
##
## 所有旋转都是“在 rest 姿势的基础上叠加”，reset_pose() 可一键还原。
##
## 用法示例：
##   var api := MMDBoneAPI.new()
##   api.setup($Model/Armature/Skeleton3D)
##   api.rotate_bone_deg("upper_arm.L", Vector3(0, 0, 1), 70.0)   # 抬左臂
##   api.set_finger_curl("L", 0.7)                                 # 左手握拳
##   api.look_at_point(camera.global_position, delta)              # 延迟转头看相机（含头发/颈部同步）

const SIDE_L := "L"
const SIDE_R := "R"

# 语义名 → 蒙皮骨骼名 映射。左侧是直觉写法，右侧是 glb 中实际存在的骨骼。
# 未列出的名字会依次尝试 "DEF-<name>" 与原名。
const BONE_ALIASES := {
	"spine": "DEF-spine",
	"spine.001": "DEF-spine.001",
	"spine.002": "DEF-spine.002",
	"spine.003": "DEF-spine.003",
	"upper_arm.L": "DEF-upper_arm.L",
	"upper_arm.R": "DEF-upper_arm.R",
	"forearm.L": "DEF-forearm.L",
	"forearm.R": "DEF-forearm.R",
	"hand.L": "DEF-hand.L",
	"hand.R": "DEF-hand.R",
	"shoulder.L": "DEF-shoulder.L",
	"shoulder.R": "DEF-shoulder.R",
	"thigh.L": "DEF-thigh.L",
	"thigh.R": "DEF-thigh.R",
	"shin.L": "DEF-shin.L",
	"shin.R": "DEF-shin.R",
	"foot.L": "DEF-foot.L",
	"foot.R": "DEF-foot.R",
	"toe.L": "DEF-toe.L",
	"toe.R": "DEF-toe.R",
}

# 手指名称前缀（按食指→拇指顺序）。与 <01/02/03> 节组合成完整骨骼名。
const FINGERS := ["f_index", "f_middle", "f_ring", "f_pinky", "thumb"]

# 头部转头机制（与 character_controller.gd 的实现保持一致）：
# MCH-ROT-neck 是转头主骨（其子级包含 head，head 只带动头发/装饰），
# ORG-spine.004 / DEF-spine.004 是真正控制头颈的脊柱骨骼，需与转头角同步。
const HEAD_BONE := "MCH-ROT-neck"
const HEAD_SYNC_BONES := ["ORG-spine.004", "DEF-spine.004"]
const HEAD_FORWARD_AXIS := Vector3(0, -1, 0)  # MCH-ROT-neck 局部“脸朝向”轴

# 眼球骨骼
const EYE_BONES := {"L": "eye.L", "R": "eye.R"}

var skeleton: Skeleton3D

# 头部注视参数（与 character_controller.gd 同名参数含义一致）
var look_enabled := true
var look_speed := 10.0            # 头转向目标的平滑速度，越大越跟手
var look_delay := 0.2             # 目标延迟（秒），用历史队列实现
var max_yaw_deg := 60.0           # 左右摇头最大角度
var max_pitch_up_deg := 55.0      # 抬头最大角度
var max_pitch_down_deg := 45.0    # 低头最大角度
var move_eyes := false            # 是否让眼球额外看向目标（现有控制器没有此行为，默认关闭）

# 每根骨骼的 rest 姿势缓存（局部四元数 + rest 全局朝向），用于叠加旋转与还原。
var _rest_local: Dictionary = {}        # idx -> Quaternion（局部 rest）
var _rest_global_rot: Dictionary = {}   # idx -> Quaternion（skeleton 空间 rest 朝向）
var _alias_cache: Dictionary = {}       # 语义名 -> 骨骼索引

# 手指弯曲轴（手指骨骼 rest 局部空间）。若方向不对，调整此轴即可。
var finger_curl_axis := Vector3(0, 0, 1)

# 头部注视运行时状态
var _look_time := 0.0
var _cur_yaw := 0.0
var _cur_pitch := 0.0
var _look_history: Array = []  # [{"time": float, "yaw": float, "pitch": float}]


func setup(sk: Skeleton3D) -> void:
	skeleton = sk
	_rest_local.clear()
	_rest_global_rot.clear()
	_alias_cache.clear()
	if skeleton == null or not is_instance_valid(skeleton):
		push_error("MMDBoneAPI: Skeleton3D 为空")
		return
	for i in skeleton.get_bone_count():
		_rest_local[i] = skeleton.get_bone_rest(i).basis.get_rotation_quaternion()
		_rest_global_rot[i] = skeleton.get_bone_global_rest(i).basis.get_rotation_quaternion()
	_reset_look_state()
	print("MMDBoneAPI: 已就绪，共 %d 根骨骼" % skeleton.get_bone_count())


# ---------------------------------------------------------------- 查找 ----

## 按语义名解析骨骼索引。支持 "upper_arm.L" / "DEF-upper_arm.L" / "head" 等写法。
func bone_idx(bone_name: String) -> int:
	if skeleton == null:
		return -1
	if _alias_cache.has(bone_name):
		return _alias_cache[bone_name]
	var idx := -1
	if BONE_ALIASES.has(bone_name):
		idx = skeleton.find_bone(BONE_ALIASES[bone_name])
	if idx < 0:
		idx = skeleton.find_bone("DEF-" + bone_name)
	if idx < 0:
		idx = skeleton.find_bone(bone_name)
	_alias_cache[bone_name] = idx
	if idx < 0:
		push_warning("MMDBoneAPI: 找不到骨骼 %s" % bone_name)
	return idx


func has_bone(bone_name: String) -> bool:
	return bone_idx(bone_name) >= 0


# ---------------------------------------------------------------- 姿势 ----

## 在骨骼 rest 局部空间中叠加旋转（角度制）。axis 为该骨骼 rest 局部空间的轴。
func rotate_bone_deg(bone_name: String, axis: Vector3, angle_deg: float) -> void:
	var idx := bone_idx(bone_name)
	if idx < 0 or is_zero_approx(angle_deg):
		return
	var delta := Quaternion(axis.normalized(), deg_to_rad(angle_deg))
	var cur := skeleton.get_bone_pose_rotation(idx)
	skeleton.set_bone_pose_rotation(idx, cur * delta)


## 在 skeleton（模型）空间中叠加旋转：axis 为模型空间的轴，绕骨骼当前全局朝向旋转。
## 适合“让整条手臂朝世界某方向抬”这类直觉操作，不必关心每根骨骼的局部轴向。
func rotate_bone_model_deg(bone_name: String, axis: Vector3, angle_deg: float) -> void:
	var idx := bone_idx(bone_name)
	if idx < 0 or is_zero_approx(angle_deg):
		return
	var g := skeleton.get_bone_global_pose(idx).basis.get_rotation_quaternion()
	var delta := Quaternion(axis.normalized(), deg_to_rad(angle_deg))
	var new_g := (delta * g).normalized()
	var p := skeleton.get_bone_parent(idx)
	var pg: Quaternion = _rest_global_rot.get(p, Quaternion.IDENTITY) if p >= 0 else Quaternion.IDENTITY
	# 用父骨骼的当前全局朝向（而非 rest）换算局部，避免父骨已转动时跳变
	if p >= 0:
		pg = skeleton.get_bone_global_pose(p).basis.get_rotation_quaternion()
	skeleton.set_bone_pose_rotation(idx, (pg.inverse() * new_g).normalized())


## 绝对设置骨骼相对 rest 的旋转（局部空间，四元数）。weight 用于与当前姿势混合。
func set_bone_rotation(bone_name: String, rot: Quaternion, weight := 1.0) -> void:
	var idx := bone_idx(bone_name)
	if idx < 0:
		return
	var target: Quaternion = _rest_local[idx] * rot
	var cur := skeleton.get_bone_pose_rotation(idx)
	skeleton.set_bone_pose_rotation(idx, cur.slerp(target, clampf(weight, 0.0, 1.0)).normalized())


## 平滑地把骨骼转向目标相对 rest 的旋转（每帧调用，speed 为收敛速度）。
func blend_bone_to(bone_name: String, rot: Quaternion, delta: float, speed := 8.0) -> void:
	var idx := bone_idx(bone_name)
	if idx < 0:
		return
	var target: Quaternion = _rest_local[idx] * rot
	var cur := skeleton.get_bone_pose_rotation(idx)
	var w := 1.0 - exp(-speed * delta)
	skeleton.set_bone_pose_rotation(idx, cur.slerp(target, w).normalized())


## 还原单根骨骼到 rest 姿势。
func reset_bone(bone_name: String) -> void:
	var idx := bone_idx(bone_name)
	if idx >= 0:
		skeleton.set_bone_pose_rotation(idx, _rest_local[idx])
		skeleton.set_bone_pose_position(idx, skeleton.get_bone_rest(idx).origin)


## 还原全部骨骼到 rest 姿势（含位移）。
func reset_pose() -> void:
	if skeleton == null:
		return
	for i in skeleton.get_bone_count():
		skeleton.reset_bone_pose(i)


# ---------------------------------------------------------------- 头/眼 ----

func _reset_look_state() -> void:
	_look_time = 0.0
	_cur_yaw = 0.0
	_cur_pitch = 0.0
	_look_history.clear()


## 让角色转头看向模型空间中的一个世界坐标点（默认看向摄像头）。
## 机制与 character_controller.gd 完全一致：
##   1. 只用两个自由度——绕竖直轴的 yaw 与绕头部水平右轴的 pitch，竖直方向锁定为世界上，
##      因此永远不会 roll 到上下颠倒；
##   2. 用目标历史队列制造 look_delay 秒的跟随延迟；
##   3. 在角度域做帧率无关平滑，避免摄像机抖动导致头乱抖；
##   4. 转动 MCH-ROT-neck（其子级带动 head/头发）的同时，把相同转角同步到
##      ORG-spine.004 / DEF-spine.004——真正控制头颈的脊柱骨骼。
## 每帧调用。
func look_at_point(world_pos: Vector3, delta := 0.016) -> void:
	if skeleton == null or not is_instance_valid(skeleton) or not look_enabled:
		return
	var head_idx := bone_idx(HEAD_BONE)
	if head_idx < 0:
		return

	# 世界竖直方向转到模型空间（模型被缩放/旋转也能保持竖直基准）
	var up := skeleton.global_transform.basis.inverse() * Vector3.UP
	if up.length_squared() < 0.0001:
		return
	up = up.normalized()

	# 转头主骨关节世界坐标 → 指向目标的方向（模型空间）
	var bone_pos := skeleton.to_global(skeleton.get_bone_global_pose(head_idx).origin)
	var tgt_world := world_pos - bone_pos
	if tgt_world.length_squared() < 0.0001:
		return
	var tgt := (skeleton.global_transform.basis.inverse() * tgt_world).normalized()

	# rest 时脸朝向（模型空间），并投影到水平面
	var fwd: Vector3 = _rest_global_rot[head_idx] * HEAD_FORWARD_AXIS
	var fwd_h := fwd - fwd.dot(up) * up
	if fwd_h.length_squared() < 0.0001:
		return
	fwd_h = fwd_h.normalized()
	var tgt_h := tgt - tgt.dot(up) * up
	if tgt_h.length_squared() < 0.0001:
		return
	tgt_h = tgt_h.normalized()

	# yaw：左右摇头角（绕竖直轴）；pitch：抬头/低头角（相对 rest 俯仰的增量，正值=抬头）
	var yaw := atan2(up.dot(fwd_h.cross(tgt_h)), clampf(fwd_h.dot(tgt_h), -1.0, 1.0))
	var tgt_elev := asin(clampf(tgt.dot(up), -1.0, 1.0))
	var fwd_elev := asin(clampf(fwd.normalized().dot(up), -1.0, 1.0))
	var pitch := tgt_elev - fwd_elev

	# 限位到“正常人”范围
	yaw = clampf(yaw, deg_to_rad(-max_yaw_deg), deg_to_rad(max_yaw_deg))
	pitch = clampf(pitch, deg_to_rad(-max_pitch_down_deg), deg_to_rad(max_pitch_up_deg))

	# 使用历史目标而不是当前目标，制造稳定的 look_delay 秒跟随延迟
	_look_time += delta
	_look_history.append({"time": _look_time, "yaw": yaw, "pitch": pitch})
	var delayed: Dictionary = _look_history[0]
	var target_time := _look_time - look_delay
	while _look_history.size() > 1 and float(_look_history[1]["time"]) <= target_time:
		_look_history.pop_front()
		delayed = _look_history[0]
	yaw = float(delayed["yaw"])
	pitch = float(delayed["pitch"])

	# 在角度域做帧率无关平滑
	var k := 1.0 - exp(-look_speed * delta)
	_cur_yaw = lerp_angle(_cur_yaw, yaw, k)
	_cur_pitch = lerp_angle(_cur_pitch, pitch, k)

	# 组合：rest → 绕竖直 yaw → 绕头部右轴 pitch（锁定竖直，绝不翻转）
	var rot_yaw := Quaternion(up, _cur_yaw)
	var right := rot_yaw * fwd_h.cross(up)
	var rot_pitch := Quaternion(right, _cur_pitch)
	var rot_delta := (rot_pitch * rot_yaw).normalized()

	# 应用到转头主骨，并把相同转角同步到脊柱骨骼（头/发 + 颈一起转）
	_set_bone_global_rotation(head_idx, (rot_delta * _rest_global_rot[head_idx]).normalized())
	for bn in HEAD_SYNC_BONES:
		var idx := bone_idx(bn)
		if idx >= 0:
			_set_bone_global_rotation(idx, (rot_delta * _rest_global_rot[idx]).normalized())

	# 可选：眼球额外多转一点看向目标
	if move_eyes:
		for side in EYE_BONES:
			var e_idx := bone_idx(EYE_BONES[side])
			if e_idx < 0:
				continue
			var e_rest: Quaternion = _rest_global_rot[e_idx]
			var e_fwd := -e_rest * HEAD_FORWARD_AXIS
			if e_fwd.length_squared() < 0.001:
				continue
			var e_delta := Quaternion(e_fwd, tgt).normalized()
			_set_bone_global_rotation(e_idx, (e_delta * e_rest).normalized())


# ---------------------------------------------------------------- 手指 ----

## 弯曲/伸直一只手的全部手指。amount: 0=伸直，1=握拳。
func set_finger_curl(side: String, amount: float) -> void:
	for finger in FINGERS:
		set_finger_curl_individual(side, finger, amount)


## 弯曲单根手指（finger 为 "f_index"/"f_middle"/"f_ring"/"f_pinky"/"thumb"）。
func set_finger_curl_individual(side: String, finger: String, amount: float) -> void:
	var mult := 1.0
	match finger:
		"thumb":
			mult = 0.6
		"f_pinky":
			mult = 0.9
	for seg in [1, 2, 3]:
		var bn := "DEF-%s.%02d.%s" % [finger, seg, side]
		var seg_amount := amount * mult * (1.0 if seg == 1 else (1.15 if seg == 2 else 0.8))
		var idx := bone_idx(bn)
		if idx < 0:
			continue
		var rest: Quaternion = _rest_local[idx]
		var target := rest * Quaternion(finger_curl_axis.normalized(), deg_to_rad(70.0) * seg_amount)
		skeleton.set_bone_pose_rotation(idx, target)


# ---------------------------------------------------------------- 实用姿势 ----

## A/T 姿势：手臂沿身体两侧水平张开（amount=1 为标准 T-pose）。
func set_tpose(amount := 1.0) -> void:
	for side in [SIDE_L, SIDE_R]:
		# 先把手臂从自然下垂转到水平：绕模型前后轴旋转
		var axis := Vector3(0, 0, 1) if side == SIDE_L else Vector3(0, 0, -1)
		rotate_bone_model_deg("upper_arm." + side, axis, 75.0 * amount)
		set_finger_curl(side, 0.15)


## 自然站姿（手臂微垂、微弯）。
func set_idle_pose() -> void:
	reset_pose()
	for side in [SIDE_L, SIDE_R]:
		var inward := Vector3(0, 0, -1) if side == SIDE_L else Vector3(0, 0, 1)
		rotate_bone_model_deg("upper_arm." + side, inward, 8.0)   # 手臂略贴近身体
		rotate_bone_deg("forearm." + side, Vector3(0, 0, 1), 12.0)  # 肘部微弯
		set_finger_curl(side, 0.25)


# ---------------------------------------------------------------- 内部 ----

## 把某根骨骼的“模型空间全局朝向”直接设为指定值（父骨骼按当前姿势换算局部）。
func _set_bone_global_rotation(idx: int, target_global: Quaternion) -> void:
	var parent := skeleton.get_bone_parent(idx)
	var parent_global := Quaternion.IDENTITY
	if parent >= 0:
		parent_global = skeleton.get_bone_global_pose(parent).basis.get_rotation_quaternion()
	skeleton.set_bone_pose_rotation(idx, (parent_global.inverse() * target_global).normalized())


## 把“模型空间目标朝向”写进某根骨骼（与当前姿势按 w 混合）。
func _apply_model_rotation(idx: int, target_model_rot: Quaternion, w: float) -> void:
	var p := skeleton.get_bone_parent(idx)
	var pg := Quaternion.IDENTITY
	if p >= 0:
		pg = skeleton.get_bone_global_pose(p).basis.get_rotation_quaternion()
	var target_local := (pg.inverse() * target_model_rot).normalized()
	var cur := skeleton.get_bone_pose_rotation(idx)
	skeleton.set_bone_pose_rotation(idx, cur.slerp(target_local, clampf(w, 0.0, 1.0)).normalized())


## 打印全部骨骼名（调试用）。
func print_bones() -> void:
	for i in skeleton.get_bone_count():
		print(i, ": ", skeleton.get_bone_name(i))
