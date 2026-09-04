extends SceneTree

func _process(_delta: float) -> bool:
	var s = load("res://scene.glb")
	if s:
		var node = s.instantiate()
		var sk: Skeleton3D = _find(node)
		if sk:
			for i in sk.get_bone_count():
				print(i, "\t", sk.get_bone_name(i), "\tparent=", sk.get_bone_parent(i))
	quit()
	return true

func _find(n) -> Skeleton3D:
	if n is Skeleton3D:
		return n
	for c in n.get_children():
		var r = _find(c)
		if r:
			return r
	return null