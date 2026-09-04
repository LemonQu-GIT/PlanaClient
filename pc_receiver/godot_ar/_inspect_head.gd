extends SceneTree

func _initialize() -> void:
	var ps: PackedScene = load("res://scene.glb")
	if ps == null:
		print("FAILED load")
		quit()
		return
	var root: Node = ps.instantiate()
	var sk := _find_skeleton(root)
	if sk == null:
		print("NO SKELETON")
		quit()
		return
	print("skeleton name=", sk.name)
	print("skeleton global_transform=", sk.global_transform)
	print("bone_count=", sk.get_bone_count())

	var targets := [
		"torso",
		"MCH-spine.003",
		"spine_fk.003",
		"MCH-ROT-neck",
		"neck",
		"MCH-ROT-head",
		"head",
		"ORG-spine.004",
		"DEF-spine.004",
	]

	for nm in targets:
		var i := sk.find_bone(nm)
		print("==== bone '%s' idx=%d ====" % [nm, i])
		if i < 0:
			print("   NOT FOUND")
			continue
		var parent := sk.get_bone_parent(i)
		print("   parent=", parent, " (", (sk.get_bone_name(parent) if parent >= 0 else "-"), ")")
		var rest := sk.get_bone_rest(i)
		var gp := sk.get_bone_global_pose(i)
		print("   rest.origin=", rest.origin)
		print("   rest.basis=", rest.basis)
		print("   rest.basis.det=", rest.basis.determinant())
		print("   global.origin=", gp.origin)
		print("   global.basis=", gp.basis)
		print("   global.basis.det=", gp.basis.determinant())
		# 局部三轴在世界空间的方向
		for a in [Vector3(1, 0, 0), Vector3(0, 1, 0), Vector3(0, 0, 1)]:
			var w: Vector3 = gp.basis * a
			print("   axis(", a, ") -> world ", w, "  yaw=", fmod(atan2(w.x, w.z), TAU))
	quit()

func _find_skeleton(n: Node) -> Skeleton3D:
	if n is Skeleton3D:
		return n as Skeleton3D
	for c in n.get_children():
		var f := _find_skeleton(c)
		if f != null:
			return f
	return null