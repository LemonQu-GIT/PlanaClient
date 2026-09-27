extends SceneTree

## 验证头/颈限位：遍历 dance.npz 全帧，测量实际施加后的颈/头相对胸口
## 欧拉增量，确认不超过包络。

func _process(_delta: float) -> bool:
	var scene = load("res://scene.glb")
	var node = scene.instantiate()
	get_root().add_child(node)
	var sk := _find(node)
	var client = preload("res://ardy_motion_client.gd").new()
	client.setup(sk, null)
	if not client.load_npz_loop("E:/PlanaClient/pc_receiver/motions/dance.npz"):
		print("LOAD FAIL")
		quit()
		return true
	client.set_head_look(false)   # 模拟 play_motion_npz 的暂停注视：动作接管头颈
	var chest: int = sk.find_bone("DEF-spine.003")
	var neck: int = sk.find_bone("DEF-spine.004")
	var head: int = sk.find_bone("DEF-spine.005")
	var mx_n := Vector3.ZERO
	var mx_h := Vector3.ZERO
	for f in client._frames.size():
		client._playhead = float(f)
		client.process_motion(0.0)
		var ec: Basis = sk.get_bone_global_pose(chest).basis
		var en: Basis = client._head_rel_rest[neck].inverse() * (ec.inverse() * sk.get_bone_global_pose(neck).basis)
		var eh: Basis = client._head_rel_rest[head].inverse() * (ec.inverse() * sk.get_bone_global_pose(head).basis)
		var en_e: Vector3 = en.get_euler(EULER_ORDER_YXZ)
		var eh_e: Vector3 = eh.get_euler(EULER_ORDER_YXZ)
		mx_n = Vector3(maxf(mx_n.x, absf(en_e.x)), maxf(mx_n.y, absf(en_e.y)), maxf(mx_n.z, absf(en_e.z)))
		mx_h = Vector3(maxf(mx_h.x, absf(eh_e.x)), maxf(mx_h.y, absf(eh_e.y)), maxf(mx_h.z, absf(eh_e.z)))
	print("颈段最大增量(deg): pitch=%.1f yaw=%.1f roll=%.1f (限位 35/40/25)"
		% [rad_to_deg(mx_n.x), rad_to_deg(mx_n.y), rad_to_deg(mx_n.z)])
	print("头段最大增量(deg): pitch=%.1f yaw=%.1f roll=%.1f (限位 55/60/30)"
		% [rad_to_deg(mx_h.x), rad_to_deg(mx_h.y), rad_to_deg(mx_h.z)])
	quit()
	return true

func _find(n) -> Skeleton3D:
	if n is Skeleton3D:
		return n
	for c in n.get_children():
		var r = _find(c)
		if r != null:
			return r
	return null
