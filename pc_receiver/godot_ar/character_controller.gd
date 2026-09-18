extends Node3D
## 角色控制器：统一管理角色的程序化动作与表情。
##   1. 头部注视摄像头（延迟转头，头/发/颈部同步）——转发给 MMDBoneAPI.look_at_point；
##   2. 眼球实时追踪摄像头（无延迟，快于头部，头跟上后眼球自动回中）——MMDBoneAPI 内部完成；
##   3. 随机眨眼——优先用 まばたき 形态键（scene.glb 已换用无修改器导出版本，
##      v1.1 带 47 个真形态键）；找不到形态键的模型回退 DEF-lid 骨骼摆动。
## 本节点只负责持有 API 实例、参数与眨眼状态机，每帧转发调用。

# 骨骼动作 API（转头、姿势、手指等统一由它实现）
const MMDBoneAPIScript := preload("res://mmd_bone_api.gd")

# 眨眼用的形态键名（MMD 标准“闭眼”键）
const BLINK_SHAPE := "まばたき"

var api: MMDBoneAPIScript = MMDBoneAPIScript.new()

var skeleton: Skeleton3D
var camera: Camera3D

# ---- 头部朝向（look-at）调参（转发给 MMDBoneAPI）----
var look_enabled := true
var look_speed := 10.0                      # 头转向摄像机的平滑速度，越大越跟手
var look_delay := 0.2                       # 摄像机目标延迟（秒）
var max_yaw_deg := 60.0                     # 左右摇头最大角度
var max_pitch_up_deg := 55.0                # 抬头最大角度
var max_pitch_down_deg := 45.0              # 低头最大角度

# ---- 眼球追踪（实时、无延迟）----
var move_eyes := true                       # 眼球实时看向摄像机
var eye_speed := 20.0                       # 眼球平滑速度，远大于头部，形成“眼先头后”
var max_eye_angle_deg := 30.0               # 眼球相对头部朝向的最大偏角

# ---- 随机眨眼 ----
var blink_enabled := true
var blink_interval_min := 2.0               # 两次眨眼的最小间隔（秒）
var blink_interval_max := 5.0               # 两次眨眼的最大间隔（秒）
var blink_duration := 0.22                  # 一次眨眼的总时长（秒）
var blink_upper_deg := 45.0                 # 形态键缺失时 fallback 骨摆：上眼睑下压角
var blink_lower_deg := -10.0                # 形态键缺失时 fallback 骨摆：下眼睑角（负=上抬）

# 形态键索引：shape 名 -> [ [MeshInstance3D, blend_shape_idx], ... ]
var _expression_cache: Dictionary = {}
# 眨眼专用的缓存列表（setup 时收集，避免每帧查字典）
var _blink_targets: Array = []

# 眨眼状态机
var _blink_t := 0.0
var _next_blink := 2.0
var _blink_phase := -1.0                    # <0 = 等待下次眨眼


func setup(sk: Skeleton3D, cam: Camera3D) -> void:
	skeleton = sk
	camera = cam
	api.setup(skeleton)
	# 转发调参
	api.look_enabled = look_enabled
	api.look_speed = look_speed
	api.look_delay = look_delay
	api.max_yaw_deg = max_yaw_deg
	api.max_pitch_up_deg = max_pitch_up_deg
	api.max_pitch_down_deg = max_pitch_down_deg
	api.move_eyes = move_eyes
	api.eye_speed = eye_speed
	api.max_eye_angle_deg = max_eye_angle_deg
	api.blink_upper_deg = blink_upper_deg
	api.blink_lower_deg = blink_lower_deg
	_collect_blink_meshes()


# 每帧入口：头部延迟转头 + 眼球实时追踪 + 随机眨眼
func process_character(delta: float) -> void:
	if skeleton == null or not is_instance_valid(skeleton):
		return
	if camera != null:
		api.look_at_point(camera.global_position, delta)
	_process_blink(delta)


## 通用表情接口：设置一个形态键的强度（0=原样，1=完全变形）。
## 所有含该 blend shape 的 MeshInstance3D 都会被设置（含配饰上的空壳键，无副作用）。
func set_expression(shape_name: String, value: float) -> void:
	var targets := _expression_targets(shape_name)
	for pair in targets:
		(pair[0] as MeshInstance3D).set_blend_shape_value(pair[1], value)


## 随机眨眼：sin 曲线驱动一次“闭→睁”，间隔随机。
## 优先形态键（まばたき），模型没有该键时回退骨骼摆动。
func _process_blink(delta: float) -> void:
	if not blink_enabled:
		return
	if _blink_phase < 0.0:
		_blink_t += delta
		if _blink_t >= _next_blink:
			_blink_phase = 0.0
		return
	_blink_phase += delta / blink_duration
	var amount := sin(minf(_blink_phase, 1.0) * PI)
	if not _blink_targets.is_empty():
		for pair in _blink_targets:
			(pair[0] as MeshInstance3D).set_blend_shape_value(pair[1], amount)
	else:
		api.set_blink(amount)
	if _blink_phase >= 1.0:
		_blink_phase = -1.0
		_blink_t = 0.0
		_next_blink = randf_range(blink_interval_min, blink_interval_max)


# 收集含 まばたき 形态键的网格（从骨架 owner 找到 glb 场景根再整树遍历）
func _collect_blink_meshes() -> void:
	_blink_targets = _expression_targets(BLINK_SHAPE)
	if _blink_targets.is_empty():
		push_warning("character_controller: 模型没有 %s 形态键，眨眼回退骨骼摆动" % BLINK_SHAPE)
	else:
		print("character_controller: 眨眼走形态键，命中 %d 个网格" % _blink_targets.size())


func _expression_targets(shape_name: String) -> Array:
	if _expression_cache.has(shape_name):
		return _expression_cache[shape_name]
	var targets: Array = []
	if skeleton != null and is_instance_valid(skeleton):
		var root: Node = skeleton.owner
		if root == null:
			root = skeleton
		for n in root.find_children("*", "MeshInstance3D", true, false):
			var mi := n as MeshInstance3D
			var idx := mi.find_blend_shape_by_name(shape_name)
			if idx >= 0:
				targets.append([mi, idx])
	_expression_cache[shape_name] = targets
	return targets
