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

	var names := ["head", "neck", "MCH-ROT-head", "MCH-ROT-neck",
		"nose", "nose.001", "nose.L", "nose.R",
		"master_eye.L", "master_eye.R", "eye L", "eye R", "eye.L", "eye.R"]
	for nm in names:
		var i := sk.find_bone(nm)
		if i < 0:
			print("bone '%s' : NOT FOUND" % nm)
			continue
		var o := sk.get_bone_global_pose(i).origin
		print("bone '%s' idx=%d global.origin=(%.4f, %.4f, %.4f)" % [nm, i, o.x, o.y, o.z])
	quit()

func _find_skeleton(n: Node) -> Skeleton3D:
	if n is Skeleton3D:
		return n as Skeleton3D
	for c in n.get_children():
		var f := _find_skeleton(c)
		if f != null:
			return f
	return null