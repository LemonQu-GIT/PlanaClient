extends SceneTree

const CHARACTER_CONTROLLER_SCRIPT := preload("res://character_controller.gd")

var _ctrl
var _sk: Skeleton3D
var _cam: Camera3D
var _head_world := Vector3.ZERO

func _initialize() -> void:
	var holder := Node3D.new()
	root.add_child(holder)
	var model: Node3D = load("res://scene.glb").instantiate()
	holder.add_child(model)
	_cam = Camera3D.new()
	holder.add_child(_cam)
	_sk = _find_skeleton(model)
	_ctrl = CHARACTER_CONTROLLER_SCRIPT.new()
	_ctrl.setup(_sk, _cam)
	_run()

func _run() -> void:
	await process_frame
	await process_frame
	var neck: int = _sk.find_bone("MCH-ROT-neck")
	_head_world = _sk.to_global(_sk.get_bone_global_pose(neck).origin)
	# 打印三根骨 rest 姿态下 local Y/Z 轴的世界方向
	print("=== rest 姿态：local 轴 → 世界方向 ===")
	for b in ["MCH-ROT-neck", "ORG-spine.004", "DEF-spine.004"]:
		_dump_bone(b)
	# 让摄像机在右前方，触发 yaw
	_cam.global_position = _head_world + Vector3(3, 1.5, 3)
	for k in 240:
		_ctrl.process_character(1.0 / 60.0)
	_sk.force_update_all_bone_transforms()
	print("=== 转到摄像机(右前方)后 ===")
	print("camera to_cam=", (_cam.global_position - _head_world).normalized())
	for b in ["MCH-ROT-neck", "ORG-spine.004", "DEF-spine.004"]:
		_dump_bone(b)
	quit()

func _dump_bone(bn: String) -> void:
	var i: int = _sk.find_bone(bn)
	if i < 0:
		print("  ", bn, " NOT FOUND")
		return
	var gp: Transform3D = _sk.get_bone_global_pose(i)
	var y: Vector3 = gp.basis * Vector3(0, 1, 0)
	var z: Vector3 = gp.basis * Vector3(0, 0, 1)
	print("  %s idx=%d | +Yw=%s +Zw=%s" % [bn, i, _s(y), _s(z)])

func _s(v: Vector3) -> String:
	return "(%.2f,%.2f,%.2f)" % [v.x, v.y, v.z]

func _find_skeleton(n: Node) -> Skeleton3D:
	if n is Skeleton3D:
		return n as Skeleton3D
	for c in n.get_children():
		var f := _find_skeleton(c)
		if f != null:
			return f
	return null