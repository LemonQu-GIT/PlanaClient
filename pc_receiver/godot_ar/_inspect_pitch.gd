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
	_head_world = _sk.to_global(_sk.get_bone_global_pose(_sk.find_bone("MCH-ROT-neck")).origin)
	print("head_world=", _head_world)
	var tests := [
		["front", Vector3(0, 0, 3)],
		["above_front", Vector3(0, 1.5, 3)],
		["below_front", Vector3(0, -1.5, 3)],
		["right", Vector3(3, 0, 0)],
		["above_right", Vector3(3, 1.5, 0)],
		["above", Vector3(0, 3, 0.001)],
	]
	for t in tests:
		_test(t[0], t[1])
	quit()

func _test(label: String, off: Vector3) -> void:
	_ctrl.set("_cur_yaw", 0.0)
	_ctrl.set("_cur_pitch", 0.0)
	# 复位骨骼到 rest，避免上一轮残留
	for b in ["MCH-ROT-neck", "ORG-spine.004", "DEF-spine.004"]:
		var i: int = _sk.find_bone(b)
		if i >= 0:
			_sk.set_bone_pose_rotation(i, Quaternion.IDENTITY)
	_cam.global_position = _head_world + off
	for k in 240:
		_ctrl.process_character(1.0 / 60.0)
	_sk.force_update_all_bone_transforms()
	var yaw: float = _ctrl.get("_cur_yaw")
	var pitch: float = _ctrl.get("_cur_pitch")
	var neck: int = _sk.find_bone("MCH-ROT-neck")
	var face: Vector3 = _sk.get_bone_global_pose(neck).basis * Vector3(0, -1, 0)
	var upv: Vector3 = _sk.get_bone_global_pose(neck).basis * Vector3(0, 0, 1)
	var to_cam: Vector3 = (_cam.global_position - _head_world).normalized()
	print("%s: yaw=%+6.1f pitch=%+6.1f | face=%s | up=%s | to_cam=%s | facedot=%.3f" % [
		label, rad_to_deg(yaw), rad_to_deg(pitch),
		_s(face.normalized()), _s(upv.normalized()), _s(to_cam), face.normalized().dot(to_cam)])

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