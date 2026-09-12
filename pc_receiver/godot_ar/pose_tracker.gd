class_name PoseTracker
extends RefCounted

# ARKit 位姿处理：递归解析元数据里的四元数/位置，做 ARKit → Godot 坐标系转换，
# 相对首帧参考位姿积分，驱动虚拟相机；无位姿数据时退化为陀螺仪积分。

const ARKIT_TO_GODOT := Basis(Vector3(0.0, 0.0, 1.0), -PI * 0.5)

var integrated_rotation := Quaternion.IDENTITY
var integrated_position := Vector3.ZERO
var has_pose := false
var pose_reference_rotation := Quaternion.IDENTITY
var pose_reference_position := Vector3.ZERO
var has_pose_reference := false
var initial_camera_position := Vector3.ZERO
var initial_camera_rotation := Quaternion.IDENTITY
var last_timestamp := 0.0


# 返回解析到的位置（Vector3）或 null（无位置数据）。
# 首帧收到位姿时会把当前相机姿态记为参考系快照。
func update_pose(metadata: Dictionary, timestamp: float, camera: Camera3D) -> Variant:
	var rotation: Quaternion = find_quaternion(metadata)
	var position: Variant = find_position(metadata)
	var converted_rotation := convert_rotation(rotation) if rotation != Quaternion.IDENTITY else Quaternion.IDENTITY
	var converted_position := convert_position(position) if position != null else Vector3.ZERO
	if not has_pose_reference and (position != null or rotation != Quaternion.IDENTITY):
		pose_reference_rotation = converted_rotation
		pose_reference_position = converted_position
		initial_camera_position = camera.position
		initial_camera_rotation = camera.quaternion
		has_pose_reference = true
	if position != null:
		integrated_position = pose_reference_rotation.inverse() * (converted_position - pose_reference_position)
	if rotation != Quaternion.IDENTITY:
		integrated_rotation = pose_reference_rotation.inverse() * converted_rotation
		has_pose = true
	if has_pose:
		camera.position = initial_camera_position + initial_camera_rotation * integrated_position
		camera.quaternion = (initial_camera_rotation * integrated_rotation).normalized()
	elif metadata.has("motion"):
		var motion: Dictionary = metadata["motion"]
		var gyro: Array = motion.get("gyro", [0.0, 0.0, 0.0])
		var dt: float = clampf(timestamp - last_timestamp, 0.001, 0.1) if last_timestamp > 0.0 else 0.016
		var angular_velocity := convert_vector(Vector3(float(gyro[0]), float(gyro[1]), float(gyro[2])))
		var angle: float = angular_velocity.length() * dt
		if angle > 0.00001:
			integrated_rotation = (Quaternion(angular_velocity.normalized(), angle) * integrated_rotation).normalized()
			has_pose = true
	last_timestamp = timestamp
	return position


func reset() -> void:
	integrated_rotation = Quaternion.IDENTITY
	integrated_position = Vector3.ZERO
	pose_reference_rotation = Quaternion.IDENTITY
	pose_reference_position = Vector3.ZERO
	has_pose_reference = false
	initial_camera_position = Vector3.ZERO
	initial_camera_rotation = Quaternion.IDENTITY
	has_pose = false
	last_timestamp = 0.0


func convert_vector(value: Vector3) -> Vector3:
	return ARKIT_TO_GODOT * value


func convert_position(value: Variant) -> Vector3:
	return convert_vector(value as Vector3)


func convert_rotation(value: Quaternion) -> Quaternion:
	var conversion := ARKIT_TO_GODOT.get_rotation_quaternion()
	return (conversion * value * conversion.inverse()).normalized()


func find_quaternion(value: Variant) -> Quaternion:
	if value is Dictionary:
		var dict: Dictionary = value
		for key in ["attitude", "quaternion", "rotation", "orientation", "pose", "camera"]:
			if dict.has(key):
				var found := find_quaternion(dict[key])
				if found != Quaternion.IDENTITY:
					return found
		if dict.has_all(["x", "y", "z", "w"]):
			return Quaternion(float(dict["x"]), float(dict["y"]), float(dict["z"]), float(dict["w"]))
	elif value is Array and value.size() >= 4:
		return Quaternion(float(value[0]), float(value[1]), float(value[2]), float(value[3]))
	return Quaternion.IDENTITY


func find_position(value: Variant) -> Variant:
	if value is Dictionary:
		var dict: Dictionary = value
		for key in ["position", "translation"]:
			if dict.has(key):
				var found: Variant = find_position(dict[key])
				if found != null:
					return found
		for key in ["pose", "camera"]:
			if dict.has(key):
				var found: Variant = find_position(dict[key])
				if found != null:
					return found
	elif value is Array and value.size() >= 3:
		return Vector3(float(value[0]), float(value[1]), float(value[2]))
	return null
