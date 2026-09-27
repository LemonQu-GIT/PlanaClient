extends SceneTree

## 深挖 forearm/foot 补偿失效原因：打印真骨架上的索引、父子、fix 四元数、
## 计算出的 gT、锚点、最终全局旋转，以及"四元数推出的段方向 vs 原点推出的段方向"。
##   godot --headless --path godot_ar --script res://_debug_forearm.gd

const ClientScript := preload("res://ardy_motion_client.gd")
const NPZ := "E:/ardy/outputs/smoke_local.npz"


func _process(_delta: float) -> bool:
	var scene = load("res://scene.glb")
	var node = scene.instantiate()
	get_root().add_child(node)
	var sk := _find_skeleton(node)
	var client = ClientScript.new()
	client.setup(sk, null)
	client.load_npz_loop(NPZ)
	client._playhead = 0.0
	client.process_motion(0.0)

	for pair in [["DEF-upper_arm.L", "DEF-forearm.L", "DEF-hand.L"],
			["DEF-forearm.L", "DEF-hand.L", ""],
			["DEF-foot.L", "DEF-toe.L", ""]]:
		var gb: int = sk.find_bone(pair[0])
		print("\n=== ", pair[0], " idx=", gb, " parent=", sk.get_bone_parent(gb),
			"(", sk.get_bone_name(sk.get_bone_parent(gb)), ")")
		var fix: Quaternion = client._tpose_fix.get(gb, Quaternion.IDENTITY)
		print("  fix = ", fix)
		var gq: Quaternion = sk.get_bone_global_pose(gb).basis.get_rotation_quaternion()
		var rest_q: Quaternion = sk.get_bone_global_rest(gb).basis.get_rotation_quaternion()
		var dT: Quaternion = gq * rest_q.inverse()   # 实际的世界增量 D_T
		print("  rest_q  = ", rest_q)
		print("  global  = ", gq)
		print("  D_T=G·R⁻¹ = ", dT)
		# 该骨的"段方向"：子骨原点 - 本骨原点（姿势后），及其由 D_T 推出的版本
		var child_name: String = pair[1]
		if child_name != "":
			var gc: int = sk.find_bone(child_name)
			var v_origin: Vector3 = (sk.get_bone_global_pose(gc).origin
				- sk.get_bone_global_pose(gb).origin).normalized()
			var rest_local_child: Vector3 = sk.get_bone_rest(gc).origin
			var v_quat: Vector3 = (Basis(gq) * rest_local_child).normalized()
			var v_rest_world: Vector3 = (sk.get_bone_global_rest(gc).origin
				- sk.get_bone_global_rest(gb).origin).normalized()
			print("  段方向(origin法) = ", v_origin)
			print("  段方向(四元数法) = ", v_quat)
			print("  rest 段方向(世界) = ", v_rest_world)
	# fix 字典内容
	print("\n_tpose_fix 共 ", client._tpose_fix.size(), " 项:")
	for k in client._tpose_fix:
		print("  idx ", k, " (", sk.get_bone_name(k), ") = ", client._tpose_fix[k])
	quit()
	return true


func _find_skeleton(n) -> Skeleton3D:
	if n is Skeleton3D:
		return n
	for c in n.get_children():
		var r = _find_skeleton(c)
		if r != null:
			return r
	return null
