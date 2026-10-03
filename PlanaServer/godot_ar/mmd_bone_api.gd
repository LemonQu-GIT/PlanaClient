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
##   api.set_breath(0.5)                                            # 呼吸起伏（0=呼气末，1=吸气末）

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

# 眼球驱动骨（注意不是 eye.L/R：眼球网格节点刚性挂在 MCH-eye.* 之下，
# eye.L/R 只是 Blender 里的控制骨，在 Godot 里转动不会带动任何网格）
const EYE_BONES := {"L": "MCH-eye.L", "R": "MCH-eye.R"}
# rest 姿势下瞳孔的朝向（模型面朝 +Z，MCH-eye.* 的 rest 全局朝向≈恒等）
const EYE_REST_FORWARD := Vector3(0, 0, 1)

# 眼睑基骨（眨眼的骨骼摆动 fallback。旧 scene.glb 形态键全空时曾走这条路，
# 刚体摆动会让眼睑外凸；新 scene.glb 已带 まばたき 真形态键，
# character_controller 优先用 blend shape 眨眼，仅无键模型才调用 set_blink）。
# 注意：绕骨骼自身原点（眼角）转会以眼角为铰链甩，盖不住眼球，必须绕眼心摆。
const LID_UPPER_BONES := {"L": "DEF-lid.T.L", "R": "DEF-lid.T.R"}
const LID_LOWER_BONES := {"L": "DEF-lid.B.L", "R": "DEF-lid.B.R"}

var skeleton: Skeleton3D

# 头部注视参数（与 character_controller.gd 同名参数含义一致）
var look_enabled := true
var look_speed := 10.0            # 头转向目标的平滑速度，越大越跟手
var look_delay := 0.2             # 目标延迟（秒），用历史队列实现
var max_yaw_deg := 60.0           # 左右摇头最大角度
var max_pitch_up_deg := 55.0      # 抬头最大角度
var max_pitch_down_deg := 45.0    # 低头最大角度
var move_eyes := false            # 眼球实时追踪目标（无延迟；character_controller 中默认开启）
var eye_speed := 20.0             # 眼球平滑速度，远大于头部 look_speed，形成“眼先头后”
var max_eye_angle_deg := 30.0     # 眼球相对头部朝向的最大偏角
var blink_upper_deg := 45.0       # 完全闭眼时上眼睑下压角（绕模型 +X 轴）
var blink_lower_deg := -10.0      # 完全闭眼时下眼睑角（负值=上抬）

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
var _eye_cur: Dictionary = {}  # side -> Quaternion（眼球当前模型空间朝向）
var _lid_seg_cache: Dictionary = {}  # 眼睑弧基名 -> 段骨名列表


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
	_eye_cur.clear()
	for side in EYE_BONES:
		var e_idx := bone_idx(EYE_BONES[side])
		if e_idx >= 0:
			_eye_cur[side] = _rest_global_rot[e_idx]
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

	# 可选：眼球实时追踪目标（无延迟，快于头部，头跟上后眼球自动回中）
	if move_eyes:
		_track_eyes(world_pos, delta, rot_delta)


## 按"注视同款三骨写入"直接施加一个头部旋转增量（npz 头部跟随用）：
## 转动 MCH-ROT-neck 并同步 ORG-spine.004 / DEF-spine.004（同 look_at_point
## 的写入段），眼球朝 eye_target 追踪。与 look_at_point 的区别：旋转增量由
## 调用方给（npz 头相对胸的朝向，已含写死限位），不做世界系 yaw/pitch 限位
## ——弯腰时头要跟着身体一起低，世界系包络会把头"钉"在原地、撕扯脸部蒙皮。
func look_with_rotation(rot_delta: Quaternion, eye_target: Vector3, delta: float) -> void:
	if skeleton == null or not is_instance_valid(skeleton) or not look_enabled:
		return
	var head_idx := bone_idx(HEAD_BONE)
	if head_idx < 0:
		return
	_set_bone_global_rotation(head_idx, (rot_delta * _rest_global_rot[head_idx]).normalized())
	for bn in HEAD_SYNC_BONES:
		var idx := bone_idx(bn)
		if idx >= 0:
			_set_bone_global_rotation(idx, (rot_delta * _rest_global_rot[idx]).normalized())
	if move_eyes:
		_track_eyes(eye_target, delta, rot_delta)


## 眼球实时追踪（每帧调用，由 look_at_point 内部触发）。
## 眼球网格节点经 MCH-eye.* ← master_eye.* ← ORG-face ← ORG-spine.004 继承头部旋转，
## 因此以"头部实际转角 head_rot 下的正前方"为基准，向目标方向偏转并限制最大偏角；
## eye_speed 远大于头部 look_speed，摄像机移动时眼睛先到位、头随后跟上、眼球自动回中。
func _track_eyes(world_pos: Vector3, delta: float, head_rot: Quaternion) -> void:
	var max_eye := deg_to_rad(max_eye_angle_deg)
	var k := 1.0 - exp(-eye_speed * delta)
	var fwd := (head_rot * EYE_REST_FORWARD).normalized()
	for side in EYE_BONES:
		var e_idx := bone_idx(EYE_BONES[side])
		if e_idx < 0 or not _eye_cur.has(side):
			continue
		# 用眼球自身关节位置计算目标方向（近距离时比头骨位置更准）
		var e_pos := skeleton.to_global(skeleton.get_bone_global_pose(e_idx).origin)
		var tgt := world_pos - e_pos
		if tgt.length_squared() < 0.0001:
			continue
		tgt = (skeleton.global_transform.basis.inverse() * tgt).normalized()
		# 基准朝向 = 随头转动后的 rest 朝向；偏转角限制在 max_eye 内
		var target_global: Quaternion = (head_rot * (_rest_global_rot[e_idx] as Quaternion)).normalized()
		var dev := fwd.angle_to(tgt)
		if dev > 0.0001:
			var full := Quaternion(fwd, tgt)
			var limited: Quaternion = full if dev <= max_eye else Quaternion.IDENTITY.slerp(full, max_eye / dev)
			target_global = (limited * target_global).normalized()
		_eye_cur[side] = (_eye_cur[side] as Quaternion).slerp(target_global, k).normalized()
		_set_bone_global_rotation(e_idx, _eye_cur[side])


## 设置眨眼程度（0=完全睁开，1=完全闭合）。相对 rest 的绝对设置，可每帧驱动。
## 闭眼 = 整条眼睑弧链绕眼球中心（MCH-eye.* 的 rest 位置）的模型空间 X 轴刚体旋转：
## 上睑下压、下睑微抬，眼睑缘沿眼球表面下滑合拢。
## 注意：Rigify 导出把 DEF-lid 链拍平成兄弟骨（.001/.002/.003 不再是 .T.L 的子骨），
## 必须对每一段单独施加同一个刚体变换，转基骨只会带动眼角一小块。
func set_blink(amount: float) -> void:
	if skeleton == null or not is_instance_valid(skeleton):
		return
	amount = clampf(amount, 0.0, 1.0)
	for side in EYE_BONES:
		var e_idx := bone_idx(EYE_BONES[side])
		if e_idx < 0:
			continue
		var pivot := skeleton.get_bone_global_rest(e_idx).origin
		var rot_u := deg_to_rad(blink_upper_deg * amount)
		var rot_l := deg_to_rad(blink_lower_deg * amount)
		for bn in _lid_segment_names(LID_UPPER_BONES[side]):
			_swing_lid(bn, pivot, rot_u)
		for bn in _lid_segment_names(LID_LOWER_BONES[side]):
			_swing_lid(bn, pivot, rot_l)


## 某条眼睑弧链的全部段骨名（base, base.001, ...）。结果缓存。
func _lid_segment_names(base: String) -> Array:
	if _lid_seg_cache.has(base):
		return _lid_seg_cache[base]
	var out: Array = []
	for suffix in ["", ".001", ".002", ".003", ".004", ".005"]:
		if skeleton.find_bone(base + suffix) >= 0:
			out.append(base + suffix)
	_lid_seg_cache[base] = out
	return out


## 把某根眼睑骨绕 pivot 点的模型空间 X 轴旋转 angle 弧度（刚体摆动）。
func _swing_lid(bone_name: String, pivot: Vector3, angle: float) -> void:
	var idx := bone_idx(bone_name)
	if idx < 0:
		return
	var rest: Transform3D = skeleton.get_bone_global_rest(idx)
	if is_zero_approx(angle):
		_set_bone_global_transform(idx, rest)
		return
	var pivot_tf := Transform3D(Basis(), pivot)
	var rot := Transform3D(Basis(Vector3(1, 0, 0), angle), Vector3.ZERO)
	_set_bone_global_transform(idx, pivot_tf * rot * pivot_tf.inverse() * rest)


# ---------------------------------------------------------------- 呼吸 ----

# 呼吸驱动骨。Rigify 导出后躯干是并行的多条链（同 look_at_point 头颈三骨同步
# 的原因）：DEF 链带躯干皮肤；spine_fk 控制链下挂手臂组件（ORG-spine.003→
# ORG-shoulder→DEF-upper_arm）、头组件与眼球（ORG-spine.004+ / MCH-ROT-neck）；
# ORG-shoulder 是肩真实父骨（DEF-shoulder 与 DEF-upper_arm 都挂它下面）。
# 只写一条链会出现皮肤与手臂/头脱节，必须按链同步。
const BREATHE_SPINE_BONES := ["spine.001", "spine.002", "spine.003"]   # DEF 胸段（皮肤）
const BREATHE_FK_SPINE_BONES := ["spine_fk.002", "spine_fk.003"]       # FK 胸段（手臂/头组件）
const BREATHE_RISE_BONES := ["spine.002", "spine_fk.002"]              # 胸口上浮平移（双链胸基）
const BREATHE_SHOULDER_BONES := ["ORG-shoulder.L", "ORG-shoulder.R"]   # 耸肩

var breathe_spine_deg := 0.6     # amount=1 时 DEF 链每根胸段骨的后仰角（度，三根合计 1.8°）
var breathe_fk_spine_deg := 0.9  # amount=1 时 FK 链每根胸段骨的后仰角（度，两根合计同为 1.8°，颈水平两链对齐）
var breathe_shoulder_deg := 2.0  # amount=1 时肩骨上耸角（度）
var breathe_rise_m := 0.004      # amount=1 时胸口上浮量（米，骨架原生单位，随模型缩放）

var _shrug_sign_cache: Dictionary = {}   # 肩骨名 -> ±1（绕模型 +Z 上耸的旋转符号）

## 设置呼吸程度（0=呼气末，1=吸气末），相对 rest 的绝对设置，可每帧驱动。
## 吸气 = 胸口上浮（双链胸基骨沿模型 +Y 平移，头颈/手臂/胸整体起伏）
## + 胸段后仰（DEF 皮肤链与 FK 控制链同步挺胸，颈水平累计角一致不脱节）
## + 双肩微耸；呼气自然回落。裙/外套挂在更低的 spine_fk.001 链上不受影响。
## 与注视（头颈骨在 spine_fk.003/DEF-spine.003 之上，全局旋转写入自动吸收
## 父骨变化）、眨眼/表情（形态键）互不冲突；动作流激活时由
## character_controller 停用本调用（motion 每帧绝对写 DEF 脊柱/肩骨）。
## weight < 1 时从骨骼当前姿势向目标插值——接管动作残留姿势时平滑淡入。
func set_breath(amount: float, weight := 1.0) -> void:
	if skeleton == null or not is_instance_valid(skeleton):
		return
	amount = clampf(amount, 0.0, 1.0)
	var w := clampf(weight, 0.0, 1.0)
	# 1) 胸口上浮：前视角最直观的呼吸起伏
	for bn in BREATHE_RISE_BONES:
		_set_bone_rest_offset(bn, _model_up_local(bn) * (breathe_rise_m * amount), w)
	# 2) 胸段后仰（挺胸）：绕模型 X 轴负角 = 后仰，正角 = 前俯
	for bn in BREATHE_SPINE_BONES:
		set_bone_rotation(bn, _model_axis_delta(bn,
			Vector3(1, 0, 0), -breathe_spine_deg * amount), w)
	for bn in BREATHE_FK_SPINE_BONES:
		set_bone_rotation(bn, _model_axis_delta(bn,
			Vector3(1, 0, 0), -breathe_fk_spine_deg * amount), w)
	# 3) 双肩微耸
	for bn in BREATHE_SHOULDER_BONES:
		set_bone_rotation(bn, _model_axis_delta(bn,
			Vector3(0, 0, 1), breathe_shoulder_deg * amount * _shrug_sign(bn)), w)

## 把呼吸骨全部复位到 rest（character_controller 本地停用呼吸且无动作时用）。
func reset_breath() -> void:
	for bn in BREATHE_SPINE_BONES + BREATHE_FK_SPINE_BONES \
			+ BREATHE_SHOULDER_BONES + BREATHE_RISE_BONES:
		reset_bone(bn)

## 动作流接管瞬间复位"呼吸独占骨"：FK 胸段/ORG 肩 motion 不写（残留会让动作
## 期间身体微歪），旋转位移都归 rest；双链胸基只复位平移——motion 不写骨位移，
## 但 DEF-spine.002 的旋转 motion 本帧刚写过，reset_bone 会连旋转一起抹掉。
func reset_breath_exclusive() -> void:
	for bn in BREATHE_FK_SPINE_BONES + BREATHE_SHOULDER_BONES:
		reset_bone(bn)
	for bn in BREATHE_RISE_BONES:
		var idx := bone_idx(bn)
		if idx >= 0:
			skeleton.set_bone_pose_position(idx, skeleton.get_bone_rest(idx).origin)

## 把 bone 的位移设为 rest 位置 + offset（weight 从当前值插值，语义同 set_bone_rotation）。
func _set_bone_rest_offset(bone_name: String, offset: Vector3, weight: float) -> void:
	var idx := bone_idx(bone_name)
	if idx < 0:
		return
	var target: Vector3 = skeleton.get_bone_rest(idx).origin + offset
	if weight >= 1.0:
		skeleton.set_bone_pose_position(idx, target)
	else:
		skeleton.set_bone_pose_position(idx,
			skeleton.get_bone_pose_position(idx).lerp(target, weight))

## 模型空间 +Y 在 bone 父骨 rest 空间中的方向（骨平移偏移的方向换算）。
func _model_up_local(bone_name: String) -> Vector3:
	var idx := bone_idx(bone_name)
	if idx < 0:
		return Vector3.UP
	var p := skeleton.get_bone_parent(idx)
	if p < 0:
		return Vector3.UP
	return (skeleton.get_bone_global_rest(p).basis.inverse() * Vector3.UP).normalized()

## 模型空间绕 axis 转 angle_deg 的旋转，换算成该骨 rest 局部空间的等价旋转
## （可直接喂 set_bone_rotation）。父骨处于 rest 时精确成立；呼吸这类小角
## 分布式写入时，链上各骨的旋转近似按角度叠加（正是想要的分段弯）。
func _model_axis_delta(bone_name: String, axis: Vector3, angle_deg: float) -> Quaternion:
	var idx := bone_idx(bone_name)
	if idx < 0 or is_zero_approx(angle_deg):
		return Quaternion.IDENTITY
	var q := Quaternion(axis.normalized(), deg_to_rad(angle_deg))
	var rest_g: Quaternion = _rest_global_rot[idx]
	return (rest_g.inverse() * q * rest_g).normalized()

## 肩骨上耸符号：rest 位置 x 靠模型 +X 侧的肩绕 +Z 正转抬升，另一侧反号。
## 用双肩 rest 位置现场推断，与 .L/.R 命名约定、导出镜像解耦（耸反方向很显眼）。
func _shrug_sign(bone_name: String) -> float:
	if _shrug_sign_cache.is_empty():
		var x0_idx := bone_idx(BREATHE_SHOULDER_BONES[0])
		var x1_idx := bone_idx(BREATHE_SHOULDER_BONES[1])
		var x0 := skeleton.get_bone_global_rest(x0_idx).origin.x if x0_idx >= 0 else -1.0
		var x1 := skeleton.get_bone_global_rest(x1_idx).origin.x if x1_idx >= 0 else 1.0
		var s0 := 1.0 if x0 >= x1 else -1.0
		_shrug_sign_cache[BREATHE_SHOULDER_BONES[0]] = s0
		_shrug_sign_cache[BREATHE_SHOULDER_BONES[1]] = -s0
	return _shrug_sign_cache.get(bone_name, 1.0)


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


## 把某根骨骼的“模型空间全局变换”（旋转+位移）直接设为指定值。
func _set_bone_global_transform(idx: int, xf: Transform3D) -> void:
	var parent := skeleton.get_bone_parent(idx)
	var pg := Transform3D()
	if parent >= 0:
		pg = skeleton.get_bone_global_pose(parent)
	var local := pg.inverse() * xf
	skeleton.set_bone_pose_position(idx, local.origin)
	skeleton.set_bone_pose_rotation(idx, local.basis.get_rotation_quaternion())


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
