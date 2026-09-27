extends SceneTree
## 布料系统 headless 测试：加载真实模型，按 receiver.gd 的 CLOTH_TASKS 配置建布料，
## 跑帧验证正确性（顶点数/UV/钉扎/胶囊碰撞/有限性）并测每帧耗时。

const SKIRT_CLOTH_SCRIPT := preload("res://skirt_cloth.gd")

var _fail := 0


func _check(cond: bool, msg: String) -> void:
	if cond:
		print("  OK   ", msg)
	else:
		_fail += 1
		printerr("  FAIL ", msg)


func _init() -> void:
	# _init 阶段节点尚未进入场景树（global_transform 不可用），推迟到首帧
	process_frame.connect(_run, CONNECT_ONE_SHOT)


func _run() -> void:
	var ps := ResourceLoader.load("res://scene.glb") as PackedScene
	if ps == null:
		printerr("scene.glb 加载失败"); quit(1); return
	var root := ps.instantiate()
	get_root().add_child(root)
	var skel: Skeleton3D = null
	var meshes := {}
	var stack := [root]
	while stack.size() > 0:
		var n: Node = stack.pop_back()
		if n is Skeleton3D:
			skel = n
		if n is MeshInstance3D:
			meshes[str(n.name)] = n
		for c in n.get_children():
			stack.append(c)
	if skel == null:
		printerr("无骨架"); quit(1); return

	# 1) 脚本编译检查（receiver/spring_bones 语法）+ 读生产布料配置
	var recv := load("res://receiver.gd")
	_check(recv != null, "receiver.gd 解析")
	var spring := load("res://spring_bones.gd")
	_check(spring != null, "spring_bones.gd 解析")
	var tasks: Array = recv.CLOTH_TASKS
	_check(tasks.size() == 4, "CLOTH_TASKS 数量 %d == 4" % tasks.size())

	# 2) 建布料（同 receiver._setup_cloth 路径）
	var cloths := []
	for task in tasks:
		var mi: MeshInstance3D = meshes[task["mesh"]]
		var cloth = SKIRT_CLOTH_SCRIPT.new()
		cloth.name = "%sCloth" % task["mesh"]
		get_root().add_child(cloth)
		cloth.configure(task)
		var t0 := Time.get_ticks_usec()
		var ok: bool = cloth.setup(skel, mi)
		var setup_ms := (Time.get_ticks_usec() - t0) / 1000.0
		print("[%s] setup %.0f ms" % [task["mesh"], setup_ms])
		if not ok:
			_fail += 1
			printerr("  FAIL setup 失败: ", task["mesh"])
			continue
		cloths.append(cloth)
		_verify_setup(cloth, mi, task)

	# 3) 跑帧 + 计时（按生产 60Hz 步进：33ms 步长的模拟器自然隔帧运行）
	var frames := 180
	var totals := {}
	for cloth in cloths:
		totals[cloth.name] = 0.0
	var t_start := Time.get_ticks_usec()
	for f in frames:
		for cloth in cloths:
			var t0 := Time.get_ticks_usec()
			cloth.process_cloth(1.0 / 60.0)
			totals[cloth.name] += Time.get_ticks_usec() - t0
	var wall_ms := (Time.get_ticks_usec() - t_start) / 1000.0
	print("模拟 %d 帧墙钟 %.1f ms（%.2f ms/帧全部模拟器摊销）" % [frames, wall_ms, wall_ms / frames])
	for cloth in cloths:
		print("  %-12s %.2f ms/帧（60Hz 摊销）" % [cloth.name, totals[cloth.name] / 1000.0 / frames])

	# 4) 正确性：有限性、钉扎跟随、胶囊碰撞生效
	for cloth in cloths:
		_verify_runtime(cloth, skel)

	# 5) 腿部胶囊碰撞效果：取左大腿胶囊宽相位列表里的一颗质点，瞬移到胶囊内部
	# （偏离轴心 1cm 保证有推出方向），跑一次身体碰撞应被推到半径附近
	var skirt = cloths[0]
	var thigh := skel.find_bone("DEF-thigh.L")
	var thigh2 := skel.find_bone("DEF-thigh.L.001")
	_check(thigh >= 0 and thigh2 >= 0, "腿部胶囊骨骼存在")
	var pa: Vector3 = skel.get_bone_global_pose(thigh).origin
	var pb: Vector3 = skel.get_bone_global_pose(thigh2).origin
	var cap_def: Dictionary = {}
	for d in skirt._collider_defs:
		if d["capsule"] and d["ia"] == thigh:
			cap_def = d
			break
	_check(not cap_def.is_empty(), "找到左大腿胶囊定义")
	if not cap_def.is_empty():
		var verts: PackedInt32Array = cap_def["verts"]
		_check(verts.size() > 0, "左大腿胶囊宽相位列表非空（%d 质点）" % verts.size())
		var test_i: int = verts[0]
		var axis_dir := (pb - pa).normalized()
		var any_perp := axis_dir.cross(Vector3(0, 0, 1))
		if any_perp.length_squared() < 0.001:
			any_perp = axis_dir.cross(Vector3(1, 0, 0))
		any_perp = any_perp.normalized()
		var mid := (pa + pb) * 0.5 + any_perp * 0.01
		skirt._pos[test_i] = mid
		skirt._prev[test_i] = mid
		skirt._refresh_collider_cache()
		skirt._collide_body()
		var d := _dist_point_segment(skirt._pos[test_i], pa, pb)
		_check(d >= 0.055, "胶囊把内部质点推出（到轴距离 %.3f >= 0.065-容差）" % d)

	# 6) 手部碰撞不崩溃
	skirt.hand_colliders = [{"pos": skirt.skeleton.to_global(Vector3(0, 0.6, 0)), "radius": 0.05}]
	for f in 5:
		skirt.process_cloth(0.05)
	_check(true, "手部碰撞球跑 5 帧无崩溃")

	# 7) 抬腿动作：绕世界 X 轴旋转左大腿骨 25° 跑 40 帧，布料应保持有限且产生形变
	var gb: Transform3D = skel.get_bone_global_pose(thigh)
	var world_swing := Quaternion(Vector3(1, 0, 0), deg_to_rad(25.0))
	var local_swing: Quaternion = (gb.basis.inverse() * Basis(world_swing) * gb.basis).get_rotation_quaternion()
	skel.set_bone_pose_rotation(thigh, local_swing * skel.get_bone_pose_rotation(thigh))
	var pa2: Vector3 = skel.get_bone_global_pose(thigh).origin
	var pb2: Vector3 = skel.get_bone_global_pose(thigh2).origin
	_check(pb.distance_to(pb2) > 0.03, "胶囊端点随骨骼移动（%.3f m）" % pb.distance_to(pb2))
	var saw_inside := 0
	for f in 40:
		skirt.process_cloth(1.0 / 60.0)
	# 帧末检查：当前姿态下，宽相位列表里的质点不应深陷胶囊内部
	var cap_cache: Dictionary = {}
	skirt._refresh_collider_cache()
	for c in skirt._collider_cache:
		if c["capsule"] and int(c["ia"]) == thigh:
			cap_cache = c
			break
	var min_d := INF
	if not cap_cache.is_empty():
		var seg_a: Vector3 = cap_cache["pa"]
		var seg_b: Vector3 = cap_cache["pb"]
		var list: PackedInt32Array = cap_cache["verts"]
		for k in list.size():
			min_d = minf(min_d, _dist_point_segment(skirt._pos[list[k]], seg_a, seg_b))
	skel.set_bone_pose_rotation(thigh, Quaternion.IDENTITY)
	var bad2 := 0
	for i in skirt._n:
		var p: Vector3 = skirt._pos[i]
		if not (is_finite(p.x) and is_finite(p.y) and is_finite(p.z)):
			bad2 += 1
	_check(bad2 == 0 and min_d >= 0.05, "抬腿 40 帧：位置有限且质点未被胶囊穿透（min_dist=%.3f >= 0.05）" % min_d)

	print("")
	if _fail == 0:
		print("ALL PASS")
	else:
		printerr("FAILURES: ", _fail)
	quit(0 if _fail == 0 else 1)


func _verify_setup(cloth, mi: MeshInstance3D, task: Dictionary) -> void:
	var arr := mi.mesh.surface_get_arrays(0)
	var full_n: int = (arr[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	var decimated: bool = cloth._decimated
	# 渲染网格顶点数/索引/UV 必须与原网格一致（材质不变的关键）
	var uploaded_verts: int = cloth.array_mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX].size()
	_check(uploaded_verts == full_n, "渲染顶点数一致 %d == %d" % [uploaded_verts, full_n])
	var uploaded_uv: PackedVector2Array = cloth.array_mesh.surface_get_arrays(0)[Mesh.ARRAY_TEX_UV]
	var orig_uv: PackedVector2Array = arr[Mesh.ARRAY_TEX_UV]
	_check(uploaded_uv.size() == orig_uv.size(), "UV 数量一致 %d == %d" % [uploaded_uv.size(), orig_uv.size()])
	if decimated:
		_check(cloth._n < full_n, "抽稀生效：质点 %d < 顶点 %d" % [cloth._n, full_n])
		var kept := 0
		for v in cloth._bind_tri.size():
			if cloth._bind_tri[v] >= 0:
				kept += 1
		var ratio := float(kept) / float(full_n)
		_check(ratio > 0.98, "绑定覆盖率 %.1f%%" % (ratio * 100.0))
		_check(cloth._followers.size() == mi.mesh.get_surface_count() - 1,
			"跟随面数量 %d == %d" % [cloth._followers.size(), mi.mesh.get_surface_count() - 1])
	else:
		_check(cloth._n == full_n, "全量模式质点数一致")
	# 胶囊碰撞体数量（默认 8 腿部胶囊 + 髋部球）
	var n_capsules := 0
	for d in cloth._collider_defs:
		if d["capsule"]:
			n_capsules += 1
	var want_capsules := 8
	_check(n_capsules == want_capsules, "腿部胶囊 %d == %d" % [n_capsules, want_capsules])
	var total_list := 0
	for d in cloth._collider_defs:
		total_list += (d["verts"] as PackedInt32Array).size()
	print("  宽相位邻接表合计 %d 质点" % total_list)


func _verify_runtime(cloth, skel: Skeleton3D) -> void:
	var bad := 0
	for i in cloth._n:
		var p: Vector3 = cloth._pos[i]
		if not (is_finite(p.x) and is_finite(p.y) and is_finite(p.z)):
			bad += 1
	_check(bad == 0, "%s 质点位置全部有限" % cloth.name)
	# 钉扎质点应贴合骨骼目标
	var pin_err := 0.0
	for k in cloth._pin_idx.size():
		var i: int = cloth._pin_idx[k]
		var target: Vector3 = skel.get_bone_global_pose(cloth._pin_bone[k]) * cloth._pin_bind[k]
		pin_err = maxf(pin_err, cloth._pos[i].distance_to(target))
	_check(pin_err < 0.001, "%s 钉扎贴合骨骼（最大误差 %.4f）" % [cloth.name, pin_err])


func _dist_point_segment(p: Vector3, a: Vector3, b: Vector3) -> float:
	var ab := b - a
	var t := clampf((p - a).dot(ab) / maxf(ab.length_squared(), 0.000001), 0.0, 1.0)
	return p.distance_to(a + ab * t)
