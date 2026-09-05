extends Node3D
## 角色控制器：统一管理角色的表情（blend shape）与骨骼动作。
## 当前：让 head 骨骼像正常人一样看向摄像机——只做左右摇头（yaw）和上下点头（pitch），
## 锁定竖直向上、绝不翻转，并限制转动角度，避免“后脑勺/倒头”这类惊悚姿态。

var skeleton: Skeleton3D
var camera: Camera3D

# ---- 头部朝向（look-at）调参 ----
var look_enabled := true
var look_speed := 10.0                      # 头转向摄像机的平滑速度，越大越跟手
var look_delay := 0.2                       # 摄像机目标延迟（秒）
var head_forward_axis := Vector3(0, -1, 0)  # MCH-ROT-neck 局部“脸朝向”轴：该机制骨 +Y 朝世界后方、+Z 朝头顶，故脸朝 -Y（世界 +Z）
var max_yaw_deg := 60.0                     # 左右摇头最大角度
var max_pitch_up_deg := 55.0                # 抬头最大角度
var max_pitch_down_deg := 45.0              # 低头最大角度

# 与 head 同步旋转的骨骼：head 其实只带动头发/面部装饰，真正转头颈的是这两根脊柱骨骼
const SYNC_BONE_NAMES := ["ORG-spine.004", "DEF-spine.004"]

# 运行时状态
var _head_idx := -1
var _head_rest_global := Quaternion.IDENTITY
var _cur_yaw := 0.0
var _cur_pitch := 0.0
var _sync_bones: Array = []  # 与 head 同步旋转的脊柱骨骼（索引 + rest 朝向）
var _look_history: Array = []  # [{"time": float, "yaw": float, "pitch": float}]
var _look_time := 0.0


func setup(sk: Skeleton3D, cam: Camera3D) -> void:
	skeleton = sk
	camera = cam
	_head_idx = skeleton.find_bone("MCH-ROT-neck")
	if _head_idx < 0:
		push_warning("character_controller: 未找到 MCH-ROT-neck 骨骼")
		return
	_head_rest_global = skeleton.get_bone_global_pose(_head_idx).basis.get_rotation_quaternion()
	_cur_yaw = 0.0
	_cur_pitch = 0.0
	_look_history.clear()
	_look_time = 0.0
	# 收集需要与 head 同步旋转的骨骼
	_sync_bones.clear()
	for bn in SYNC_BONE_NAMES:
		var idx := skeleton.find_bone(bn)
		if idx >= 0:
			_sync_bones.append({"idx": idx, "rest": skeleton.get_bone_global_pose(idx).basis.get_rotation_quaternion()})
		else:
			push_warning("character_controller: 未找到骨骼 %s" % bn)
	print("CharacterController: head 骨骼索引 %d，同步骨骼 %d 根" % [_head_idx, _sync_bones.size()])


# 每帧入口：骨骼动作 + 表情（后续扩展）
func process_character(delta: float) -> void:
	if skeleton == null or not is_instance_valid(skeleton):
		return
	_update_head_look(delta)


# 让 head 骨骼像正常人一样看向摄像机。
# 只用两个自由度：绕竖直轴的左右摇头（yaw），绕头部水平右轴的抬头/低头（pitch）。
# 竖直方向始终锁定为世界“上”，因此永不会 roll 到上下颠倒。
func _update_head_look(delta: float) -> void:
	if _head_idx < 0 or camera == null or not look_enabled:
		return
	# 世界竖直方向转到模型空间（模型被缩放/旋转也能保持竖直基准）
	var up := skeleton.global_transform.basis.inverse() * Vector3.UP
	if up.length_squared() < 0.0001:
		return
	up = up.normalized()

	# head 关节世界坐标 → 指向摄像机的方向（模型空间）
	var head_local := skeleton.get_bone_global_pose(_head_idx).origin
	var head_world := skeleton.to_global(head_local)
	var tgt_world := camera.global_position - head_world
	if tgt_world.length_squared() < 0.0001:
		return
	var tgt := (skeleton.global_transform.basis.inverse() * tgt_world).normalized()

	# rest 时脸朝向（模型空间），并投影到水平面
	var fwd := _head_rest_global * head_forward_axis
	var fwd_h := fwd - fwd.dot(up) * up
	if fwd_h.length_squared() < 0.0001:
		return
	fwd_h = fwd_h.normalized()
	var tgt_h := tgt - tgt.dot(up) * up
	if tgt_h.length_squared() < 0.0001:
		return
	tgt_h = tgt_h.normalized()

	# yaw：左右摇头角（绕竖直轴）
	var yaw := atan2(up.dot(fwd_h.cross(tgt_h)), clampf(fwd_h.dot(tgt_h), -1.0, 1.0))
	# pitch：抬头/低头角（相对 rest 俯仰的增量，正值=抬头）
	var tgt_elev := asin(clampf(tgt.dot(up), -1.0, 1.0))
	var fwd_elev := asin(clampf(fwd.normalized().dot(up), -1.0, 1.0))
	var pitch := tgt_elev - fwd_elev

	# 限位到“正常人”范围
	yaw = clampf(yaw, deg_to_rad(-max_yaw_deg), deg_to_rad(max_yaw_deg))
	pitch = clampf(pitch, deg_to_rad(-max_pitch_down_deg), deg_to_rad(max_pitch_up_deg))

	# 使用历史目标而不是当前摄像机目标，制造稳定的 200ms 跟随延迟。
	_look_time += delta
	_look_history.append({"time": _look_time, "yaw": yaw, "pitch": pitch})
	var delayed: Dictionary = _look_history[0]
	var target_time := _look_time - look_delay
	while _look_history.size() > 1 and float(_look_history[1]["time"]) <= target_time:
		_look_history.pop_front()
		delayed = _look_history[0]
	yaw = float(delayed["yaw"])
	pitch = float(delayed["pitch"])

	# 在角度域做帧率无关平滑，避免摄像机抖动导致头乱抖
	var k := 1.0 - exp(-look_speed * delta)
	_cur_yaw = lerp_angle(_cur_yaw, yaw, k)
	_cur_pitch = lerp_angle(_cur_pitch, pitch, k)

	# 组合：rest → 绕竖直 yaw → 绕头部右轴 pitch（锁定竖直，绝不翻转）
	var rot_yaw := Quaternion(up, _cur_yaw)
	var right := rot_yaw * fwd_h.cross(up)
	var rot_pitch := Quaternion(right, _cur_pitch)
	var rot_delta := (rot_pitch * rot_yaw).normalized()
	var target_global := (rot_delta * _head_rest_global).normalized()
	_apply_global_rotation(_head_idx, target_global)

	# head 骨骼只带动头发；把相同的转头转角同步到真正控制头颈的脊柱骨骼
	for sb in _sync_bones:
		var idx: int = sb["idx"]
		var rest: Quaternion = sb["rest"]
		_apply_global_rotation(idx, (rot_delta * rest).normalized())


func _apply_global_rotation(bone_idx: int, target_global: Quaternion) -> void:
	var parent := skeleton.get_bone_parent(bone_idx)
	var parent_global := Quaternion.IDENTITY
	if parent >= 0:
		parent_global = skeleton.get_bone_global_pose(parent).basis.get_rotation_quaternion()
	skeleton.set_bone_pose_rotation(bone_idx, (parent_global.inverse() * target_global).normalized())