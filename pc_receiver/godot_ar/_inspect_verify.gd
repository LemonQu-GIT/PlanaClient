extends SceneTree

const CHARACTER_CONTROLLER_SCRIPT := preload("res://character_controller.gd")

func _initialize() -> void:
	var ps: PackedScene = load("res://scene.glb")
	var model: Node3D = ps.instantiate() as Node3D
	var sk := _find_skeleton(model)
	var neck_idx := sk.find_bone("MCH-ROT-neck")
	var head_world: Vector3 = sk.to_global(sk.get_bone_global_pose(neck_idx).origin)

	var cam := Camera3D.new()
	var ctrl = CHARACTER_CONTROLLER_SCRIPT.new()
	ctrl.setup(sk, cam)

	cam.position = head_world + Vector3(3, 0, 0)
	ctrl.set("_cur_yaw", 0.0)
	ctrl.set("_cur_pitch", 0.0)
	for i in 240:
		ctrl.process_character(1.0 / 60.0)

	print("yaw_deg=", rad_to_deg(ctrl.get("_cur_yaw")))
	print("pitch_deg=", rad_to_deg(ctrl.get("_cur_pitch")))
	print("local_pose_rot=", sk.get_bone_pose_rotation(neck_idx))
	print("global_basis=", sk.get_bone_global_pose(neck_idx).basis)
	var fwd: Vector3 = sk.get_bone_global_pose(neck_idx).basis * Vector3(0, -1, 0)
	print("head_fwd=", fwd.normalized())
	print("to_camera=", (cam.position - head_world).normalized())
	quit()

func _find_skeleton(n: Node) -> Skeleton3D:
	if n is Skeleton3D:
		return n as Skeleton3D
	for c in n.get_children():
		var f := _find_skeleton(c)
		if f != null:
			return f
	return null