extends SceneTree

const CHARACTER_CONTROLLER_SCRIPT := preload("res://character_controller.gd")

var _holder: Node3D
var _model: Node3D
var _sk: Skeleton3D
var _cam: Camera3D
var _ctrl
var _neck_idx := -1
var _head_world := Vector3.ZERO

func _initialize() -> void:
	_holder = Node3D.new()
	root.add_child(_holder)
	_model = load("res://scene.glb").instantiate()
	_holder.add_child(_model)
	_cam = Camera3D.new()
	_holder.add_child(_cam)
	_sk = _find_skeleton(_model)
	_neck_idx = _sk.find_bone("MCH-ROT-neck")
	_ctrl = CHARACTER_CONTROLLER_SCRIPT.new()
	_ctrl.setup(_sk, _cam)
	_run()

func _run() -> void:
	await process_frame
	await process_frame
	_head_world = _sk.to_global(_sk.get_bone_global_pose(_neck_idx).origin)
	print("head_world=", _head_world, " cam_in_tree=", _cam.is_inside_tree())

	var tests := [
		["right(+X)", Vector3(3, 0, 0)],
		["left(-X)", Vector3(-3, 0, 0)],
		["up(+Y)", Vector3(0, 3, 0)],
		["down(-Y)", Vector3(0, -3, 0)],
		["front(+Z)", Vector3(0, 0, 3)],
	]
	for t in tests:
		_test(t[0], t[1])
	quit()

func _test(label: String, off: Vector3) -> void:
	_ctrl.set("_cur_yaw", 0.0)
	_ctrl.set("_cur_pitch", 0.0)
	_cam.global_position = _head_world + off
	for i in 240:
		_ctrl.process_character(1.0 / 60.0)
	_sk.force_update_all_bone_transforms()
	var yaw: float = _ctrl.get("_cur_yaw")
	var pitch: float = _ctrl.get("_cur_pitch")
	var fwd: Vector3 = _sk.get_bone_global_pose(_neck_idx).basis * Vector3(0, -1, 0)
	var to_cam: Vector3 = (_cam.global_position - _head_world).normalized()
	print("%s: yaw=%.1f pitch=%.1f | head_fwd=%s | to_cam=%s | dot=%.3f" % [
		label, rad_to_deg(yaw), rad_to_deg(pitch),
		_s(fwd.normalized()), _s(to_cam), fwd.normalized().dot(to_cam)])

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