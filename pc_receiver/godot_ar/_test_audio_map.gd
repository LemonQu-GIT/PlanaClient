extends SceneTree

# 临时白盒检查（跑完即删）：验证 pose_tracker.godot_to_arkit_map 的数值正确性。
# 不依赖模型/手机，用合成的 ARKit 位姿驱动真实的 update_pose 代码路径，断言：
#   1) receiver.gd 依赖链可编译
#   2) 有位姿时映射非空，且相机自身位置精确映射回原始 ARKit 坐标
#   3) 映射在会话内恒定（不同头部位姿求出的世界->世界刚体变换一致）
#   4) 静态点在 Godot 世界中的位置不随头部位姿漂移
#   5) ARKit 相机正前方 2m 的点，映射后在 Godot 相机正前方 2m（深度/轴向一致）
# 运行：./engine/Godot_v4.7.2-stable_win64.exe --headless --path godot_ar --script res://_check_audio_map.gd

const PoseTrackerScript := preload("res://pose_tracker.gd")
const TOL := 0.001


func _init() -> void:
	# _init 阶段树尚未就绪（root.add_child 后 is_inside_tree 仍为 false，
	# global_transform 返回单位阵），挂到第一帧再跑检查
	process_frame.connect(_run, CONNECT_ONE_SHOT)


func _run() -> void:
	var failures: Array[String] = []
	_check_compile(failures)
	_check_map(failures)
	_check_editor_mode_returns_null(failures)
	if failures.is_empty():
		print("audio map check: ALL PASS")
		quit(0)
	else:
		for failure in failures:
			printerr("FAIL: " + failure)
		quit(1)


func _check_compile(failures: Array[String]) -> void:
	for path in ["res://pose_tracker.gd", "res://receiver.gd"]:
		var script: Variant = load(path)
		if script == null or not script.can_instantiate():
			failures.append("%s 编译失败" % path)


## 合成一个 ARKit 相机位姿：返回 {metadata, position, basis}
func _make_pose(position: Vector3, yaw_deg: float, pitch_deg: float) -> Dictionary:
	var basis := Basis.from_euler(Vector3(deg_to_rad(pitch_deg), deg_to_rad(yaw_deg), 0.0))
	var q := basis.get_rotation_quaternion()
	return {
		"metadata": {"pose": {
			"position": [position.x, position.y, position.z],
			"quaternion": [q.x, q.y, q.z, q.w],
		}},
		"position": position,
		"basis": basis,
	}


func _check_map(failures: Array[String]) -> void:
	var camera := Camera3D.new()
	root.add_child(camera)
	# 模拟开局编辑器环视机位（非零的 initial_camera_position/rotation 路径）
	camera.position = Vector3(0.5, 1.2, 2.0)
	camera.quaternion = Basis.from_euler(Vector3(0.0, deg_to_rad(25.0), 0.0)).get_rotation_quaternion()

	var tracker: Variant = PoseTrackerScript.new()
	var frames := [
		_make_pose(Vector3(0.1, 1.4, 0.2), 10.0, -3.0),
		_make_pose(Vector3(0.35, 1.5, -0.12), 55.0, 6.0),
		_make_pose(Vector3(-0.2, 1.35, 0.4), -120.0, 0.0),
	]
	var maps: Array[Transform3D] = []
	var camera_transforms: Array[Transform3D] = []
	var timestamp := 0.0
	for frame: Dictionary in frames:
		timestamp += 0.033
		var parsed: Variant = tracker.update_pose(frame["metadata"], timestamp, camera)
		if parsed == null:
			failures.append("update_pose 未解析到位置（metadata 结构不匹配）")
			return
		camera_transforms.append(camera.global_transform)
		var map: Variant = tracker.godot_to_arkit_map(camera)
		if map == null:
			failures.append("有位姿时 godot_to_arkit_map 返回 null")
			return
		maps.append(map as Transform3D)
		var back: Vector3 = (map as Transform3D) * camera.global_transform.origin
		if back.distance_to(frame["position"]) > TOL:
			failures.append("相机位置回映射偏差 %s vs %s" % [back, frame["position"]])

	for i in range(1, maps.size()):
		var diff := _map_diff(maps[0], maps[i])
		if diff > TOL:
			failures.append("映射不恒定（frame0 vs frame%d，diff=%f）——W/t_M 推导有误" % [i, diff])

	# 静态点不变性：ARKit 世界固定的点，Godot 坐标不随头部位姿漂移
	var p_arkit := Vector3(0.5, 0.0, -1.5)
	var previous := Vector3.INF
	for map in maps:
		var p_godot: Vector3 = map.affine_inverse() * p_arkit
		if previous != Vector3.INF and previous.distance_to(p_godot) > TOL:
			failures.append("静态点 Godot 坐标随位姿漂移: %s vs %s" % [previous, p_godot])
		previous = p_godot

	# 声源在 ARKit 相机正前方 2m -> Godot 相机正前方 2m（两个相机局部系的
	# 差异是绕光轴旋转，固定光轴方向，因此正前方的深度必须严格保持）
	var frame: Dictionary = frames[0]
	var p_model_arkit: Vector3 = frame["position"] + (frame["basis"] as Basis) * Vector3(0.0, 0.0, -2.0)
	var p_model_godot: Vector3 = maps[0].affine_inverse() * p_model_arkit
	var local: Vector3 = camera_transforms[0].affine_inverse() * p_model_godot
	if local.distance_to(Vector3(0.0, 0.0, -2.0)) > TOL:
		failures.append("正前方 2m 的点映射后偏离正前方: local=%s" % local)


func _map_diff(a: Transform3D, b: Transform3D) -> float:
	var diff := (a.origin - b.origin).length()
	for i in 3:
		diff = maxf(diff, (a.basis[i] - b.basis[i]).length())
	return diff


func _check_editor_mode_returns_null(failures: Array[String]) -> void:
	var camera := Camera3D.new()
	root.add_child(camera)
	var tracker: Variant = PoseTrackerScript.new()
	if tracker.godot_to_arkit_map(camera) != null:
		failures.append("编辑器模式（无 ARKit 位姿）应返回 null")
