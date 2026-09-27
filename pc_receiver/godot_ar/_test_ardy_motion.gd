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
	client.head_clamp_enabled = false   # 假骨架随机 rest 会触发限位，A/B 验证的是数学本身
	if client._apply_order.size() < 12:
		_fail("映射骨数量异常: %d" % client._apply_order.size())

	# ---- 测试 A：全 identity 帧（源 T-pose）-> 未补偿骨回 rest，补偿骨到 T-pose ----
	client.on_frames(_make_frames(0, 2, {}, Vector3(0, 0.954, 0)))
	client.process_motion(0.05)   # playhead 进入第一帧
	for g_idx in client._apply_order:
		var fix: Quaternion = client._tpose_fix.get(g_idx, Quaternion.IDENTITY)
		var want: Quaternion = (Basis(fix)
			* sk.get_bone_global_rest(g_idx).basis).get_rotation_quaternion().normalized()
		var got: Quaternion = sk.get_bone_global_pose(g_idx).basis.get_rotation_quaternion()
		if not _quat_close(got, want):
			_fail("A: %s 未落到 T-pose/rest (dot=%f)" % [sk.get_bone_name(g_idx), absf(got.dot(want))])
	# 补偿方向自检：R_swing 必须把 rest 臂方向旋到 T-pose 方向
	for side in [[sk.find_bone("DEF-upper_arm.L"), sk.find_bone("DEF-forearm.L"), Vector3(1, 0, 0)],
			[sk.find_bone("DEF-upper_arm.R"), sk.find_bone("DEF-forearm.R"), Vector3(-1, 0, 0)]]:
		var gu: int = side[0]
		var v: Vector3 = (sk.get_bone_global_rest(side[1]).origin
			- sk.get_bone_global_rest(gu).origin).normalized()
		var swung: Vector3 = Basis(client._tpose_fix[gu]) * v
		if swung.distance_to(side[2]) > 1e-3:
			_fail("A: R_swing 方向校验失败 %s -> %s" % [_v3(v), _v3(swung)])
	print("A tpose-identity: OK")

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
		var fix: Quaternion = client._tpose_fix.get(g_idx, Quaternion.IDENTITY)
		var want: Quaternion = (Basis(gs) * Basis(fix)
			* sk.get_bone_global_rest(g_idx).basis).get_rotation_quaternion().normalized()
		var got: Quaternion = sk.get_bone_global_pose(g_idx).basis.get_rotation_quaternion()
		if not _quat_close(got, want):
			_fail("B: %s 全局旋转偏差 (dot=%f)" % [src_name, absf(got.dot(want))])
	print("B known-rotations: OK")

	# ---- 测试 C：根位移 -> 模型节点 MotionAnchor（世界米×身高比；LOCK_ROOT_XZ 只留 Y） ----
	var stage := FakeStage.new()
	var client_c = ClientScript.new()
	client_c.setup(sk, stage)
	client_c.head_clamp_enabled = false
	client_c.on_frames(_make_frames(0, 10, {}, Vector3(0.0, 0.954, 0.0)))   # 首窗建立 root 原点
	client_c.on_frames(_make_frames(10, 10, {}, Vector3(0.2, 0.854, -0.3)))  # 后续帧离开原点
	client_c.process_motion(0.5)   # playhead 越过第一批（origin 值）进入第二批
	var k: float = stage.TARGET_MODEL_HEIGHT / client_c.ARDY_HUMAN_HEIGHT
	var expect: Vector3 = Vector3(0.2, -0.1, -0.3) * k   # LOCK_ROOT_XZ=false：全量根位移
	if stage.last_offset.distance_to(expect) > 1e-4:
		_fail("C: MotionOffset 偏差 %s（期望 %s）" % [stage.last_offset, expect])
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

	# ---- 测试 F：npz 循环回放（依赖 smoke_local.npz，缺失则跳过） ----
	var npz_path := "E:/ardy/outputs/smoke_local.npz"
	if FileAccess.file_exists(npz_path):
		var client2 = ClientScript.new()
		client2.setup(sk, null)
		if not client2.load_npz_loop(npz_path):
			_fail("F: npz 加载失败")
		else:
			if client2._frames.size() != 60:
				_fail("F: 帧数 %d != 60" % client2._frames.size())
			if absf(client2._fps - 20.0) > 0.01:
				_fail("F: fps 解析异常 %f" % client2._fps)
			# IK 踩点校验：帧 0 的踝目标 = rest 踝（F(0)=原点），两骨 IK 应精确到达
			client2.process_motion(0.0)
			var foot_idx: int = sk.find_bone("DEF-foot.L")
			var ankle: Vector3 = sk.get_bone_global_pose(foot_idx).origin
			var rest_ankle: Vector3 = sk.get_bone_global_rest(foot_idx).origin
			if ankle.distance_to(rest_ankle) > 0.02:
				_fail("F: IK 踩点偏差 %f m" % ankle.distance_to(rest_ankle))
			for i in 90:   # 3s > 60帧@20fps，覆盖一次循环回绕
				client2.process_motion(1.0 / 30.0)
			if not client2.active:
				_fail("F: 循环回放 active 应为 true")
			print("F npz-loop: OK (frames=%d fps=%.0f)" % [client2._frames.size(), client2._fps])
	else:
		print("F npz-loop: SKIP (无 %s)" % npz_path)

	if not _failed:
		print("ALL TESTS PASSED")


class FakeStage:
	## 替身 model_stage：捕获 set_motion_offset，验证节点级根位移。
	var TARGET_MODEL_HEIGHT := 1.38
	var model_scale := 1.0
	var last_offset := Vector3.ZERO

	func set_motion_offset(v: Vector3) -> void:
		last_offset = v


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


func _v3(v: Vector3) -> String:
	return "(%.3f, %.3f, %.3f)" % [v.x, v.y, v.z]


func _fail(msg: String) -> void:
	_failed = true
	print("FAIL: ", msg)
