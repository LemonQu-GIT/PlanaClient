extends Node3D
## 角色控制器：统一管理角色的表情（blend shape）与骨骼动作。
## 当前：头部注视摄像头（延迟转头，头/发/颈部同步）已迁移到 MMDBoneAPI.look_at_point，
## 本节点只负责持有 API 实例与参数，每帧转发调用。

# 骨骼动作 API（转头、姿势、手指等统一由它实现）
const MMDBoneAPIScript := preload("res://mmd_bone_api.gd")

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
var move_eyes := true                       # 眼球额外看向摄像机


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


# 每帧入口：骨骼动作 + 表情（后续扩展）
func process_character(delta: float) -> void:
	if skeleton == null or not is_instance_valid(skeleton):
		return
	if camera != null:
		api.look_at_point(camera.global_position, delta)
