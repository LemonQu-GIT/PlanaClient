extends SceneTree
## A/B 对比：GDScript 模拟 vs ClothSolver（C++ GDExtension）。
## 同网格、同参数、同帧数，输出每帧耗时与稳定后最大位置偏差。
## skirt / acc hair 用 receiver.CLOTH_TASKS 生产参数；Jacket 用 CLOTH_TASKS 注释里
## 的参数但不开抽稀（全量模拟），验证 C++ 内核能否吃下大网格。
## 用法：Godot headless -s res://_bench_cloth_ab.gd

const SETTLE_FRAMES := 60
const TIMED_FRAMES := 90


func _init() -> void:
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

	if not ClassDB.class_exists("ClothSolver"):
		printerr("ClothSolver 扩展未加载"); quit(1); return

	var recv := load("res://receiver.gd")
	var bench: Array = []
	# 布料任务已迁入 model_profiles.gd（2026-11-21 多模型），此处读普拉娜 profile
	for task in load("res://model_profiles.gd").get_profile("plana")["cloth_tasks"]:
		if task["mesh"] in ["skirt", "acc hair"]:
			bench.append(task.duplicate())
	bench.append({
		"mesh": "Jacket", "damping": 0.86, "constraint_iterations": 2,
		"structural_stiffness": 1.0, "bending_stiffness": 0.55, "gravity": 7.0,
		"pin_edge": "top", "pin_y_margin": 0.4,
		"rest_position_strength": 0.8, "rest_position_damping": 0.35,
	})

	for task in bench:
		var mesh_name: String = task["mesh"]
		var mi: MeshInstance3D = meshes.get(mesh_name)
		if mi == null:
			printerr("未找到网格 ", mesh_name); continue
		var a := _build(task, skel, mi, false)
		var b := _build(task, skel, mi, true)
		if a == null or b == null:
			continue
		_run_frames(a, SETTLE_FRAMES)
		_run_frames(b, SETTLE_FRAMES)
		var ta := _time_frames(a)
		var tb := _time_frames(b)
		var dev := 0.0
		for i in a._n:
			dev = maxf(dev, a._pos[i].distance_to(b._pos[i]))
		print("[%s] %d 质点 / %d 结构边: GDScript %.2f ms/帧 | C++ %.2f ms/帧 | 加速 %.1fx | 位置最大偏差 %.5f m" % [
			mesh_name, a._n, a._sa.size(), ta, tb, ta / maxf(tb, 0.0001), dev])
		var finite_ok := true
		for i in b._n:
			var p: Vector3 = b._pos[i]
			if not (is_finite(p.x) and is_finite(p.y) and is_finite(p.z)):
				finite_ok = false
				break
		print("  C++ 路径位置有限性: %s" % ("OK" if finite_ok else "FAIL"))
		a.queue_free()
		b.queue_free()
	quit(0)


func _build(task: Dictionary, skel: Skeleton3D, mi: MeshInstance3D, use_cpp: bool) -> Node:
	var cloth = load("res://skirt_cloth.gd").new()
	cloth.name = "%sBench%s" % [task["mesh"], "Cpp" if use_cpp else "Gd"]
	get_root().add_child(cloth)
	var params := task.duplicate()
	params["use_cpp"] = use_cpp
	cloth.configure(params)
	if not cloth.setup(skel, mi):
		cloth.queue_free()
		return null
	return cloth


func _run_frames(cloth: Node, frames: int) -> void:
	for f in frames:
		cloth.process_cloth(1.0 / 60.0)


func _time_frames(cloth: Node) -> float:
	var t0 := Time.get_ticks_usec()
	_run_frames(cloth, TIMED_FRAMES)
	return (Time.get_ticks_usec() - t0) / 1000.0 / TIMED_FRAMES
