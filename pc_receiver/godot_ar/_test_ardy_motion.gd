extends SceneTree

## ardy_motion_client.gd 重定向数学的 headless 单元测试（无需模型）：
##   godot --headless --path godot_ar --script res://_test_ardy_motion.gd
##
## 构造一副带随机 rest 的假骨架（含未映射的 ORG-* 祖先链），验证教程 §6.3 的
## 核心不变量：动作应用后，映射骨的全局旋转必须等于 G_T(b) = G_S(b) · R_T(b)。
## 另验证：全 identity 帧精确回到 rest、根位移落到链顶骨平移、active 标志。

const ClientScript := preload("res://ardy_motion_client.gd")

var _failed := false


func _process(_delta: float) -> bool:
	_run()
	quit()
	return true


func _run() -> void:
	var sk := Skeleton3D.new()
	get_root().add_child(sk)
	_build_fake_rig(sk)

	var client = ClientScript.new()
	client.setup(sk, null)
	if client._apply_order.size() < 12:
		_fail("映射骨数量异常: %d" % client._apply_order.size())

	# ---- 测试 A：全 identity 帧 -> 所有映射骨精确回 rest ----
	client.on_frames(_make_frames(0, 2, {}, Vector3(0, 0.954, 0)))
	client.process_motion(0.05)   # playhead 进入第一帧
	for g_idx in client._apply_order:
		var got: Quaternion = sk.get_bone_global_pose(g_idx).basis.get_rotation_quaternion()
		var want: Quaternion = sk.get_bone_global_rest(g_idx).basis.get_rotation_quaternion()
		if not _quat_close(got, want):
			_fail("A: %s 未回 rest (dot=%f)" % [sk.get_bone_name(g_idx), absf(got.dot(want))])
	print("A rest-identity: OK")

	# ---- 测试 B：已知旋转 -> 全局 == G_S · R_T（含映射父链与未映射祖先） ----
	var yaw90 := Quaternion(Vector3.UP, PI / 2.0)
	var pitch90 := Quaternion(Vector3(1, 0, 0), PI / 2.0)
	var src_rots := {
		"Spine": yaw90, "Spine1": yaw90,          # 脊柱整体转 90 度
		"RightArm": pitch90, "RightForeArm": pitch90, "RightHand": pitch90,
		"LeftUpLeg": yaw90, "LeftLeg": pitch90,
	}
	client.on_frames(_make_frames(2, 2, src_rots, Vector3(0.2, 0.854, -0.3)))
	client.process_motion(0.05)
	var src_idx := _src_index()
	for g_idx in client._apply_order:
		var src_name: String = client.SOURCE_NAMES[client._src_of_gidx[g_idx]]
		var gs: Quaternion = src_rots.get(src_name, Quaternion.IDENTITY)
		var want: Quaternion = (gs * sk.get_bone_global_rest(g_idx).basis.get_rotation_quaternion()).normalized()
		var got: Quaternion = sk.get_bone_global_pose(g_idx).basis.get_rotation_quaternion()
		if not _quat_close(got, want):
			_fail("B: %s 全局旋转偏差 (dot=%f)" % [src_name, absf(got.dot(want))])
	print("B known-rotations: OK")

	# ---- 测试 C：根位移 -> 链顶骨平移（其余骨不平移） ----
	for g_idx in client._chain_tops:
		var rest_pos: Vector3 = sk.get_bone_rest(g_idx).origin
		var pose_pos: Vector3 = sk.get_bone_pose_position(g_idx)
		var parent_q: Quaternion = Quaternion.IDENTITY
		var p: int = sk.get_bone_parent(g_idx)
		if p >= 0:
			parent_q = sk.get_bone_global_rest(p).basis.get_rotation_quaternion()
		var world_delta: Vector3 = Vector3(0.2, -0.1, -0.3)   # 相对 origin(0,0.954,0) 的位移
		var want: Vector3 = rest_pos + parent_q.inverse() * world_delta
		if pose_pos.distance_to(want) > 1e-4:
			_fail("C: %s 平移偏差 %f" % [sk.get_bone_name(g_idx), pose_pos.distance_to(want)])
	var non_top := sk.find_bone("DEF-shin.L")
	if sk.get_bone_pose_position(non_top).distance_to(sk.get_bone_rest(non_top).origin) > 1e-6:
		_fail("C: 非链顶骨 DEF-shin.L 不应有平移")
	print("C root-translation: OK")

	# ---- 测试 D：足量帧 + 连续推进 2s（60 帧缓冲 > 消耗 40 帧），active 保持 ----
	client.on_frames(_make_frames(4, 60, src_rots, Vector3(0.2, 0.854, -0.3)))
	for i in 120:
		client.process_motion(1.0 / 60.0)
	if not client.active:
		_fail("D: 播放期间 active 应为 true")
	print("D playback: OK")

	# ---- 测试 E：缓冲耗尽 -> 停流保护（active=false，姿势冻结不崩） ----
	for i in 120:
		client.process_motion(1.0 / 60.0)
	if client.active:
		_fail("E: 缓冲耗尽超时后 active 应为 false")
	print("E stall-protection: OK")

	if not _failed:
		print("ALL TESTS PASSED")


func _build_fake_rig(sk: Skeleton3D) -> void:
	# 模仿真实骨架的拓扑：未映射的 root/ORG-* 祖先（随机 rest 朝向）+ DEF 映射链。
	var rng := RandomNumberGenerator.new()
	rng.seed = 42
	var defs := {
		"root": -1, "ORG-spine": "root",
		"DEF-spine": "ORG-spine", "DEF-spine.001": "DEF-spine",
		"DEF-spine.002": "DEF-spine.001", "DEF-spine.003": "DEF-spine.002",
		"DEF-spine.004": "DEF-spine.003", "DEF-spine.005": "DEF-spine.004",
		"DEF-shoulder.L": "DEF-spine.003", "DEF-upper_arm.L": "DEF-shoulder.L",
		"DEF-forearm.L": "DEF-upper_arm.L", "DEF-hand.L": "DEF-forearm.L",
		"DEF-shoulder.R": "DEF-spine.003", "DEF-upper_arm.R": "DEF-shoulder.R",
		"DEF-forearm.R": "DEF-upper_arm.R", "DEF-hand.R": "DEF-forearm.R",
		"DEF-thigh.L": "ORG-spine", "DEF-shin.L": "DEF-thigh.L",
		"DEF-foot.L": "DEF-shin.L", "DEF-toe.L": "DEF-foot.L",
		"DEF-thigh.R": "ORG-spine", "DEF-shin.R": "DEF-thigh.R",
		"DEF-foot.R": "DEF-shin.R", "DEF-toe.R": "DEF-foot.R",
	}
	for bone_name in defs:
		var idx := sk.add_bone(bone_name)
		var parent_name = defs[bone_name]
		var parent_idx: int = -1 if parent_name is int else sk.find_bone(parent_name)
		sk.set_bone_parent(idx, parent_idx)
		var axis := Vector3(rng.randf_range(-1, 1), rng.randf_range(-1, 1), rng.randf_range(-1, 1)).normalized()
		var rest := Transform3D(Basis(axis, rng.randf_range(-2.5, 2.5)),
			Vector3(rng.randf_range(-0.1, 0.1), rng.randf_range(-0.5, 0.5), rng.randf_range(-0.1, 0.1)))
		sk.set_bone_rest(idx, rest)
		sk.set_bone_pose_position(idx, rest.origin)
		sk.set_bone_pose_rotation(idx, rest.basis.get_rotation_quaternion())


func _make_frames(start: int, count: int, src_rots: Dictionary, root_pos: Vector3) -> Dictionary:
	var frames: Array = []
	for i in count:
		var q: Array = []
		for src_name in client_src_names():
			var rot: Quaternion = src_rots.get(src_name, Quaternion.IDENTITY)
			q.append_array([rot.x, rot.y, rot.z, rot.w])
		frames.append({"t": start + i, "root": [root_pos.x, root_pos.y, root_pos.z], "q": q})
	return {"type": "set_motion_frames", "motion_id": 1, "fps": 20.0, "start": start,
		"names": client_src_names(), "frames": frames}


func client_src_names() -> Array:
	return preload("res://ardy_motion_client.gd").SOURCE_NAMES


func _src_index() -> Dictionary:
	var out := {}
	var names := client_src_names()
	for i in names.size():
		out[names[i]] = i
	return out


func _quat_close(a: Quaternion, b: Quaternion) -> bool:
	return absf(a.dot(b)) > 0.99999


func _fail(msg: String) -> void:
	_failed = true
	print("FAIL: ", msg)
