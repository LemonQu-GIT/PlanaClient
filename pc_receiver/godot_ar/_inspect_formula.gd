extends SceneTree

func _initialize() -> void:
	var holder := Node3D.new()
	root.add_child(holder)
	var model: Node3D = load("res://scene.glb").instantiate()
	holder.add_child(model)
	var cam := Camera3D.new()
	holder.add_child(cam)

	var sk := _find_skeleton(model)
	var neck := sk.find_bone("MCH-ROT-neck")
	var parent := sk.get_bone_parent(neck)

	print("in_tree=", sk.is_inside_tree(), " sk.global=", sk.global_transform)
	var rest_q: Quaternion = sk.get_bone_rest(neck).basis.get_rotation_quaternion()
	print("rest(neck) quat = ", rest_q)
	print("--- default ---")
	print("pose_rotation = ", sk.get_bone_pose_rotation(neck))
	print("global_rest   = ", sk.get_bone_global_rest(neck).basis.get_rotation_quaternion())
	print("global_pose   = ", sk.get_bone_global_pose(neck).basis.get_rotation_quaternion())

	print("--- set pose_rotation = IDENTITY, force update ---")
	sk.set_bone_pose_rotation(neck, Quaternion.IDENTITY)
	sk.force_update_all_bone_transforms()
	print("pose_rotation = ", sk.get_bone_pose_rotation(neck))
	print("global_pose   = ", sk.get_bone_global_pose(neck).basis.get_rotation_quaternion())

	print("--- set pose_rotation = Rot_X(30deg), force update ---")
	var q30 := Quaternion(Vector3(1, 0, 0), deg_to_rad(30.0))
	sk.set_bone_pose_rotation(neck, q30)
	sk.force_update_all_bone_transforms()
	print("pose_rotation = ", sk.get_bone_pose_rotation(neck))
	print("global_pose   = ", sk.get_bone_global_pose(neck).basis.get_rotation_quaternion())
	quit()

func _find_skeleton(n: Node) -> Skeleton3D:
	if n is Skeleton3D:
		return n as Skeleton3D
	for c in n.get_children():
		var f := _find_skeleton(c)
		if f != null:
			return f
	return null