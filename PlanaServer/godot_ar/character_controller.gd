extends Node3D
## 角色控制器：统一管理角色的程序化动作与表情。
##   1. 头部注视摄像头（延迟转头，头/发/颈部同步）——转发给 MMDBoneAPI.look_at_point；
##   2. 眼球实时追踪摄像头（无延迟，快于头部，头跟上后眼球自动回中）——MMDBoneAPI 内部完成；
##   3. 随机眨眼——优先用 まばたき 形态键（scene.glb 已换用无修改器导出版本，
##      v1.1 带 47 个真形态键）；找不到形态键的模型回退 DEF-lid 骨骼摆动。
##   4. 摸头互动——手部关键点（receiver 注入 hand_client.get_world_points）进入
##      头顶判定球（球心抬高到头顶），且手掌锚点在球内沿相机水平轴扫过的
##      路程超过阈值，才确认摸头：表情渐变到 笑い；手离开后渐变回 0。
##      摸头期间（表情强度上来后）暂停随机眨眼，避免眯眼状态上再叠闭眼。
##   5. 戳一戳互动——伸直的食指尖（receiver 注入 hand_client.get_index_tips）
##      伸入脸部判定球，且指尖沿戳入方向的进出路程超过阈值，确认戳一戳并
##      上报 poke 事件（与摸头同构，只是不驱动表情）。
##   6. 远程表情控制——Python 控制通道（control_client.gd → receiver.gd）下发
##      set_expression（可带渐变时长），供 AI 主循环驱动表情。摸头期间
##      笑い 被临时占用，摸头结束后按远程设置的基准值自动恢复。
##   7. 远程视线控制——Python 控制通道下发 set_eyesight 切换注视模式：
##      gaze（注视相机，默认）/ idle（停写头颈/眼球，视线停在原地）/
##      up/down/left/right（看向用户视角的四个方向）/
##      hand/Lhand/Rhand（盯着用户举起的手看，默认右手/左手/右手；手不在画面
##      时自动回看相机，模式保持，手回到画面继续看手——切换与回退全在本节点
##      每帧完成，Python 端无需感知手的出没）。
##   8. 程序化呼吸——非对称正弦（吸快呼慢）驱动胸段脊柱+双肩轻微起伏，
##      与眨眼一样走 MMDBoneAPI（set_breath）。动作流/npz 播放期间自动
##      让位（motion 每帧绝对写脊柱/肩骨），结束后从当前姿势淡入恢复。
## 本节点只负责持有 API 实例、参数与各状态机，每帧转发调用。

# 骨骼动作 API（转头、姿势、手指等统一由它实现）
const MMDBoneAPIScript := preload("res://mmd_bone_api.gd")

# 眨眼用的形态键名（MMD 标准“闭眼”键）
const BLINK_SHAPE := "まばたき"

# 摸头时渐变的表情键（expression_catalog.gd 中“笑”真键：眼睛眯起+嘴张开）
const PET_SHAPE := "笑い"

# 多模型（2026-11-21）：形态键与摸头锚点骨改为实例变量（缺省=普拉娜 const），
# 由 profile 注入。阿罗娜无任何形态键 → blink_shape/pet_shape 为空：
# 眨眼走眼睑骨摆动 fallback，摸头反馈改为眼睑"眯眼"（无笑脸键可驱动）。
var blink_shape := BLINK_SHAPE
var pet_shape := PET_SHAPE
var pet_eye_l_bone := "MCH-eye.L"
var pet_eye_r_bone := "MCH-eye.R"
var pet_head_bone_name := "head"
var pet_neck_bone_name := "DEF-spine.003"
# 无表情键模型的摸头"眯眼"幅度（set_blink 的 amount 上限）
var pet_squint_amount := 0.55

var api: MMDBoneAPIScript = MMDBoneAPIScript.new()

var skeleton: Skeleton3D
var camera: Camera3D

# ---- 头部朝向（look-at）调参（转发给 MMDBoneAPI）----
# 注意：yaw/pitch 都是**相对身体（肩/胸）朝向**的偏角，限位也在相对坐标系里。
# 动作把身体转过去（背对相机）时头只会在肩膀允许的范围内偏，不会拧 180°
# 从背后看回来（参考骨与实现见 mmd_bone_api.gd 的 BODY_REF_BONE）。
var look_enabled := true
var look_speed := 10.0                      # 头转向摄像机的平滑速度，越大越跟手
var look_delay := 0.2                       # 摄像机目标延迟（秒）
var max_yaw_deg := 60.0                     # 左右摇头最大角度（相对肩部朝向）
var max_pitch_up_deg := 55.0                # 抬头最大角度（相对身体姿态）
var max_pitch_down_deg := 45.0              # 低头最大角度（相对身体姿态）
var look_fade_sec := -1.0                   # 本次视线切换的渐变秒数（<0 = 指数平滑）

# ---- 视线模式（AI 远程控制，set_eyesight）----
# gaze=注视相机（默认）；idle=停止跟踪（process_character 停写头颈/眼球，
# 视线停在原地，眨眼/表情照常；receiver 会同步让动作跳过头颈写入防打架）；
# up/down/left/right=模型**自己**的四个极限转头角度（相对肩/胸、与相机位置无关，
#   见 mmd_bone_api.look_at_fixed；方向沿用旧版用户视角：面朝相机时「看左」= 画面左）；
# hand/Lhand/Rhand=盯着用户的手（锚点见 _hand_look_target，手不在画面回看相机）；
# world=看向世界记忆里的某个东西（目标点由 receiver 的 set_eyesight_arkit 换算后注入）
var eyesight_mode := "gaze"
var eyesight_world_point: Variant = null
var _look_written := false                  # 上一帧是否在写头颈（重新接管时同步角度）

# 动作客户端引用（receiver 注入）：呼吸系统读 motion_client.active 判断
# 动作/npz 播放是否激活（激活时呼吸让位）。
var motion_client = null

# ---- 眼球追踪（实时、无延迟）----
var move_eyes := true                       # 眼球实时看向摄像机
var eye_speed := 20.0                       # 眼球平滑速度，远大于头部，形成“眼先头后”
var max_eye_angle_deg := 30.0               # 眼球相对头部朝向的最大偏角

# ---- 随机眨眼 ----
var blink_enabled := true
var blink_expression_enabled := true        # 当前表情是否允许眨眼（ai_main 按
                                            # expression_dict 的 blink 经 set_blink 下发）
var blink_interval_min := 2.0               # 两次眨眼的最小间隔（秒）
var blink_interval_max := 5.0               # 两次眨眼的最大间隔（秒）
var blink_duration := 0.22                  # 一次眨眼的总时长（秒）
var blink_upper_deg := 45.0                 # 形态键缺失时 fallback 骨摆：上眼睑下压角
var blink_lower_deg := -10.0                # 形态键缺失时 fallback 骨摆：下眼睑角（负=上抬）

# ---- 程序化呼吸 ----
# 胸口上浮 + 胸段后仰 + 双肩微耸的周期起伏（吸气抬、呼气落），让静立模型有"活着"
# 的感觉。曲线非对称（前 35% 周期吸气、余下呼气），周期带随机浮动避免节奏机械。
# 幅度参数经 setup 转发给 MMDBoneAPI（骨名/轴向等实现细节在 API 侧）。
var breathe_enabled := true
var breathe_period := 3.8                   # 一个呼吸周期的时长（秒）
var breathe_period_jitter := 0.15           # 每周期时长的随机浮动（±比例）
var breathe_fade_in := 1.2                  # （重新）接管呼吸骨的淡入时长（秒）
var breathe_spine_deg := 0.6                # 吸气末 DEF 链每根胸段骨的后仰角（度）
var breathe_fk_spine_deg := 0.9             # 吸气末 FK 链每根胸段骨的后仰角（度，与 DEF 链合计角对齐）
var breathe_shoulder_deg := 2.0             # 吸气末肩骨上耸角（度）
var breathe_rise_m := 0.004                 # 吸气末胸口上浮量（米）

# 形态键索引：shape 名 -> [ [MeshInstance3D, blend_shape_idx], ... ]
var _expression_cache: Dictionary = {}
# 眨眼专用的缓存列表（setup 时收集，避免每帧查字典）
var _blink_targets: Array = []

# ---- 摸头互动 ----
# 判定（两步都过才确认摸头）：
#   1. 手部关键点世界坐标进入"头顶判定球"——球心在两眼中点上方
#      pet_head_up_scale × 两眼间距处（抬高到头顶，不再盖住整张脸），半径 =
#      两眼间距 × pet_radius_scale；头部转动、模型缩放都自动跟随；
#   2. 手掌锚点在判定球内期间，沿接触开始时记录的相机水平轴扫出的"左右
#      路程"（投影跨度）达到 pet_travel_threshold——手放头上不动不算，得真摸。
# 进/出用不同距离（迟滞）防止临界抖动；手退出迟滞圈清空跨度，下次重新累计。
var petting_enabled := true
var hand_points_provider: Callable = Callable()  # receiver 注入 hand_client.get_world_points
var hand_look_provider: Callable = Callable()    # receiver 注入 hand_client.get_hand_anchors
var hand_index_provider: Callable = Callable()   # receiver 注入 hand_client.get_index_tips
var pet_radius_scale := 1.3        # 触发半径 = 头部尺寸基准（两眼间距）× 该系数
var pet_head_up_scale := 1.1       # 球心位于两眼中点上方的偏移（× 两眼间距），抬高到头顶
var pet_exit_scale := 1.7          # 退出判定半径放大系数（迟滞；须 > 1）
var pet_travel_threshold := 0.10   # 确认摸头需要的水平左右累计路程（米，投影跨度）
var pet_fade_in_time := 0.15       # 摸头确认后表情渐入到满值的时长（秒）
var pet_fade_out_time := 0.20       # 停止摸头后表情渐出回 0 的时长（秒）
var pet_blink_block_strength := 0.3  # 摸头表情强度超过该值时暂停眨眼（眼睛已眯起）

# ---- 戳一戳互动 ----
# 与摸头同构：伸直的食指尖进入"脸部判定球"（球心=两眼中点、不加上偏移——
# 戳的是脸不是头顶），且指尖沿戳入方向（首次进入时 指尖→球心 的方向）的
# 进出路程（投影跨度）达到 poke_travel_threshold → 确认戳一戳，上报 poke 事件。
# 指尖退出迟滞圈或食指收回（伸直判定失效）即结束，下次戳要重新伸入。
var poke_enabled := true
var poke_radius_scale := 1.15      # 脸部判定半径 = 两眼间距 × 该系数
var poke_exit_scale := 1.5         # 退出判定半径放大系数（迟滞；须 > 1）
var poke_travel_threshold := 0.04  # 确认戳一戳需要的前后进出累计路程（米，投影跨度）

# 摸头/戳一戳状态
var _pet_petting := false
var _pet_strength := 0.0
var _pet_span := {}                # 手侧别 -> {"axis": Vector3, "min": float, "max": float}
var _poke_poking := false
var _poke_span := {}               # 手侧别 -> {"axis": Vector3, "min": float, "max": float}
var _pet_eye_l := -1                        # MCH-eye.L 骨骼索引
var _pet_eye_r := -1                        # MCH-eye.R 骨骼索引
var _pet_head := -1                         # head 骨骼索引（眼球缺失时的回退锚点）
var _pet_neck := -1                         # DEF-spine.003 骨骼索引（回退时的尺寸基准）

# 眨眼状态机
var _blink_t := 0.0
var _next_blink := 2.0
var _blink_phase := -1.0                    # <0 = 等待下次眨眼

# 呼吸状态机
var _breathe_t := 0.0                       # 当前周期内已进行的时间（秒）
var _breathe_period_cur := 0.0              # 当前周期时长（含随机浮动）
var _breathe_gain := 0.0                    # 接管淡入系数 0→1（防从中途姿势跳切）
var _breathe_applied := false               # 上一帧呼吸是否在实际写骨

# 远程表情渐变状态：shape 名 -> {"from": float, "to": float, "t": float, "dur": float}
# 注意：眨眼仍每帧直接驱动 まばたき，对该键的远程渐变会被覆盖；
# 摸头只在摸头期间临时占用 笑い，结束后自动恢复远程基准值（见 _process_petting）。
var _transitions: Dictionary = {}
# 远程表情基准值（set_expression 记录）：摸头占用 笑い 结束后按它恢复
var _remote_expressions: Dictionary = {}

# 摸头确认开始（每次摸头会话只发一次）；receiver.gd 连接后经 /control 上报
# {"type": "head_pat"} 给 Python，触发 AI 主循环的"摸头说话"决策
signal head_pat_started

# 戳一戳确认开始（每次戳一戳会话只发一次）；receiver.gd 连接后经 /control 上报
# {"type": "poke"} 给 Python，触发 AI 主循环的"戳一戳说话"决策
signal poke_started


func setup(sk: Skeleton3D, cam: Camera3D, profile: Dictionary = {}) -> void:
	skeleton = sk
	camera = cam
	apply_profile(profile)
	api.setup(skeleton, profile)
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
	api.breathe_spine_deg = breathe_spine_deg
	api.breathe_fk_spine_deg = breathe_fk_spine_deg
	api.breathe_shoulder_deg = breathe_shoulder_deg
	api.breathe_rise_m = breathe_rise_m
	_collect_blink_meshes()
	# 摸头判定用的头部锚点骨骼
	_pet_eye_l = api.bone_idx(pet_eye_l_bone)
	_pet_eye_r = api.bone_idx(pet_eye_r_bone)
	_pet_head = api.bone_idx(pet_head_bone_name)
	_pet_neck = api.bone_idx(pet_neck_bone_name)
	if _expression_targets(pet_shape).is_empty():
		if pet_shape == "":
			print("character_controller: 模型无表情键，摸头反馈走眼睑眯眼")
		else:
			push_warning("character_controller: 模型没有 %s 形态键，摸头表情无效" % pet_shape)


## 注入模型 profile（形态键名 / 摸头锚点骨）。缺键保持当前值（= 普拉娜）。
func apply_profile(p: Dictionary) -> void:
	if p.is_empty():
		return
	blink_shape = str(p.get("blink_shape", blink_shape))
	pet_shape = str(p.get("pet_shape", pet_shape))
	var eyes: Dictionary = p.get("pet_eye_bones", pet_eye_bones())
	if eyes.has("L"):
		pet_eye_l_bone = str(eyes["L"])
	if eyes.has("R"):
		pet_eye_r_bone = str(eyes["R"])
	pet_head_bone_name = str(p.get("pet_head_bone", pet_head_bone_name))
	pet_neck_bone_name = str(p.get("pet_neck_bone", pet_neck_bone_name))


func pet_eye_bones() -> Dictionary:
	return {"L": pet_eye_l_bone, "R": pet_eye_r_bone}


# 每帧入口：呼吸起伏 + 头部延迟转头 + 眼球实时追踪 + 随机眨眼 + 表情渐变
func process_character(delta: float) -> void:
	if skeleton == null or not is_instance_valid(skeleton):
		return
	# 呼吸先写胸段（注视在其上叠头颈，蒙皮连续）；动作流激活时内部自动让位
	_process_breathing(delta)
	# look_enabled=false 时完全停写头颈/眼球（npz 播放等场景，头随身体动作）；
	# eyesight_mode=idle 时同样停写（视线冻结在原地），眨眼/表情照常推进。
	# 重新接管头颈（npz/冻结/暂停注视之后）时先把当前头姿读成注视角度，否则会从
	# 陈旧角度起步——切回注视的第一帧头会跳一下。
	var look_active: bool = camera != null and look_enabled and eyesight_mode != "idle"
	if look_active:
		if not _look_written:
			api.sync_look_pose()
		_look_written = true
		if eyesight_mode in ["up", "down", "left", "right"]:
			# 模型自己的四个极限转头角度（相对肩/胸），不随相机位置变化
			var angles := _fixed_look_angles(eyesight_mode)
			api.look_at_fixed(angles.x, angles.y, delta)
		elif eyesight_mode in ["hand", "Lhand", "Rhand"]:
			# 看手：手不在画面（没检测到/该侧手缺失）时回看相机，模式不变，
			# 手回来继续看——look_at_point 自带平滑，两种目标切换不跳变
			var hand_target = _hand_look_target(eyesight_mode)
			api.look_at_point(
				hand_target if hand_target != null else camera.global_position, delta)
		elif eyesight_mode == "world":
			# 看世界记忆里的东西：目标点由 receiver 从 ARKit 坐标换算成 Godot 世界点
			var world_target: Vector3 = camera.global_position
			if eyesight_world_point is Vector3:
				world_target = eyesight_world_point
			api.look_at_point(world_target, delta)
		else:
			api.look_at_point(camera.global_position, delta)
	else:
		_look_written = false
		# "npz 原始头部"的交还渐变：动作客户端本帧已写过头颈，这里再往注视旧姿势混
		api.process_release(delta)
	_process_petting(delta)
	_process_poking()
	_process_blink(delta)
	_process_expressions(delta)


## 切换视线模式（receiver 转发 Python 的 set_eyesight 命令）。
## fade：本次切换的"渐变转头"秒数（剧情/编辑器视线事件的 fade）；
## 负数/省略 = 不指定，用 look_speed 的指数平滑（AI 实时视线一直是这个语义）。
## 未知模式回退 gaze；idle 由 process_character 停写、receiver 让动作跳过头颈；
## hand/Lhand/Rhand 的看手/回看相机切换在 process_character 每帧完成。
func set_eyesight(mode: String, fade := -1.0) -> void:
	if not mode in ["gaze", "idle", "up", "down", "left", "right",
			"hand", "Lhand", "Rhand", "world"]:
		print("character_controller: 未知视线模式 %s，回退 gaze" % mode)
		mode = "gaze"
	eyesight_mode = mode
	look_fade_sec = fade
	if api != null:
		api.request_look_fade(fade)
	if mode != "world":
		eyesight_world_point = null


## 看向世界里的一个点（set_eyesight_arkit 换算后的 Godot 世界坐标）。
## 与 set_eyesight("world") 的区别：后者只切模式、没有目标时回看相机。
func set_eyesight_world_point(point: Vector3) -> void:
	eyesight_world_point = point
	eyesight_mode = "world"


## 把头部交还给动作（剧情「npz 原始头部」）：注视停止写头颈，fade 秒内从当前
## 注视头姿缓缓淡到动作 npz / 实时流写的头姿（fade < 0 = 立刻交还，旧语义）。
## 与 set_eyesight 的 fade 是同一套语义（视线事件的「渐变 s」）。
func release_eyesight(fade := -1.0) -> void:
	look_enabled = false
	_look_written = false
	look_fade_sec = fade
	if api != null:
		api.release_look(fade)


## up/down/left/right 的固定相对角度（yaw°, pitch°）：就是头相对肩/胸的四个极限
## 转头角度，和相机/手机位置无关。方向沿用旧版"用户视角"的约定（模型面朝相机时
## 「看左」= 画面左、「看右」= 画面右），只是不再随相机位置变化：
## 左 = -max_yaw、右 = +max_yaw、上 = +max_pitch_up、下 = -max_pitch_down。
func _fixed_look_angles(mode: String) -> Vector2:
	match mode:
		"up":
			return Vector2(0.0, max_pitch_up_deg)
		"down":
			return Vector2(0.0, -max_pitch_down_deg)
		"left":
			return Vector2(-max_yaw_deg, 0.0)
		"right":
			return Vector2(max_yaw_deg, 0.0)
	return Vector2.ZERO


## hand/Lhand/Rhand 模式的注视目标（世界坐标）。Lhand 只看左手、Rhand 只看
## 右手；hand 默认右手，右手不在时退而看左手（有手看总比看相机自然）。
## 找不到目标手（未检测到手/该侧手不在画面/收不到手部数据）返回 null，
## 调用方回退看相机。锚点每帧由 hand_client 重算，无残留。
func _hand_look_target(mode: String) -> Variant:
	if not hand_look_provider.is_valid():
		return null
	var want := "L" if mode == "Lhand" else "R"
	var fallback = null
	for anchor in hand_look_provider.call():
		if not (anchor is Dictionary and anchor.get("pos") is Vector3):
			continue
		if anchor.get("side") == want:
			return anchor["pos"]
		if mode == "hand" and fallback == null:
			fallback = anchor["pos"]
	return fallback


## 通用表情接口（远程/AI 入口）：设置一个形态键的强度（0=原样，1=完全变形）。
## 所有含该 blend shape 的 MeshInstance3D 都会被设置（含配饰上的空壳键，无副作用）。
## duration > 0 时从当前值线性渐变到目标值（每帧在 _process_expressions 推进），
## 渐变途中再次调用会从当前插值位置重新出发；duration = 0 时立即生效。
## 请求值会记入 _remote_expressions 作为基准：摸头期间 笑い 被临时占用，
## 摸头结束后按该基准自动恢复。返回值：命中网格数量（0 = 模型没有该键）。
func set_expression(shape_name: String, value: float, duration: float = 0.0) -> int:
	var targets := _expression_targets(shape_name)
	_remote_expressions[shape_name] = value
	if duration <= 0.0:
		_transitions.erase(shape_name)
		for pair in targets:
			(pair[0] as MeshInstance3D).set_blend_shape_value(pair[1], value)
		return targets.size()
	_transitions[shape_name] = {
		"from": _current_expression_value(shape_name, targets),
		"to": value,
		"t": 0.0,
		"dur": duration,
	}
	return targets.size()


## 直接写入一个形态键（本地系统用，如摸头）：不记远程基准、不碰渐变状态。
func _apply_expression(shape_name: String, value: float) -> void:
	for pair in _expression_targets(shape_name):
		(pair[0] as MeshInstance3D).set_blend_shape_value(pair[1], value)


## 每帧推进表情渐变：线性插值 from -> to，到达目标后移除（值保持不再改写）。
func _process_expressions(delta: float) -> void:
	if _transitions.is_empty():
		return
	var done: Array = []
	for shape_name in _transitions:
		var tr: Dictionary = _transitions[shape_name]
		tr["t"] = float(tr["t"]) + delta
		var k := clampf(float(tr["t"]) / maxf(float(tr["dur"]), 0.0001), 0.0, 1.0)
		var value := lerpf(float(tr["from"]), float(tr["to"]), k)
		for pair in _expression_targets(shape_name):
			(pair[0] as MeshInstance3D).set_blend_shape_value(pair[1], value)
		if k >= 1.0:
			done.append(shape_name)
	for shape_name in done:
		_transitions.erase(shape_name)


## 形态键当前实际值：渐变中取插值当前位置，否则取首个命中网格的现值（无键视为 0）。
func _current_expression_value(shape_name: String, targets: Array) -> float:
	if _transitions.has(shape_name):
		var tr: Dictionary = _transitions[shape_name]
		var k := clampf(float(tr["t"]) / maxf(float(tr["dur"]), 0.0001), 0.0, 1.0)
		return lerpf(float(tr["from"]), float(tr["to"]), k)
	if targets.is_empty():
		return 0.0
	var pair: Array = targets[0]
	return (pair[0] as MeshInstance3D).get_blend_shape_value(pair[1])


## 摸头互动：确认摸头（进头顶判定球 + 水平扫动达标，见 _process_pat_detect）
## → 表情渐入 PET_SHAPE，手离开后渐出回 0。
## 每帧调用；接收不到手部数据（未连接/无深度）时视作未摸头，自然衰减。
func _process_petting(delta: float) -> void:
	var touching := _process_pat_detect()
	# 表情线性渐变：渐入/渐出各按固定时长，到端点后保持。
	# 完全空闲（没在摸头、强度已归零）时不再每帧改写 笑い，否则远程表情
	# 永远会被压成 0；摸头占用结束后，按远程基准值把表情渐变回来。
	var step := delta / (pet_fade_in_time if touching else pet_fade_out_time)
	var fading := touching or _pet_strength > 0.0
	if touching:
		_pet_strength = minf(_pet_strength + step, 1.0)
		if _transitions.has(pet_shape):
			_transitions.erase(pet_shape)  # 摸头占用期间停掉远程渐变，避免双写
	else:
		_pet_strength = maxf(_pet_strength - step, 0.0)
	if pet_shape == "":
		# 无形态键模型（阿罗娜）：摸头反馈 = 眼睑"眯眼"（骨摆，无笑脸键可用）
		if fading:
			api.set_blink(_pet_strength * pet_squint_amount)
		return
	if fading:
		_apply_expression(pet_shape, _pet_strength)
	if not touching and _pet_strength <= 0.0 and not _transitions.has(pet_shape):
		var remote_value: float = float(_remote_expressions.get(pet_shape, 0.0))
		var current := _current_expression_value(pet_shape, _expression_targets(pet_shape))
		if remote_value > 0.0 and absf(current - remote_value) > 0.001:
			_transitions[pet_shape] = {
				"from": current,
				"to": remote_value,
				"t": 0.0,
				"dur": pet_fade_out_time,
			}


## 摸头检测：手部关键点进头顶判定球，且手掌锚点在球内沿相机水平轴的扫动
## 跨度达标 → 确认摸头（head_pat_started 上报一次，表情由 _process_petting 接管）。
## 手退出迟滞圈即结束并清空跨度，下次接触重新累计。返回是否正在摸头。
func _process_pat_detect() -> bool:
	var sphere := _head_sphere(pet_head_up_scale, pet_radius_scale)
	var radius: float = sphere[1]
	if radius <= 0.0 or not hand_points_provider.is_valid():
		return false
	var nearest := _nearest_hand_distance(sphere[0])
	if _pet_petting:
		# 已在摸头：手退到迟滞圈外才算离开
		if nearest > radius * pet_exit_scale:
			_pet_petting = false
			_pet_span.clear()
			print("character_controller: 摸头结束")
		return _pet_petting
	if nearest > radius:
		_pet_span.clear()  # 不在判定球内：跨度不累计（悬空晃手不触发）
		return false
	# 在判定球内：跟踪每只手掌心锚点的水平扫动跨度，任一只达标即确认
	if hand_look_provider.is_valid():
		var axis := _camera_flat_right()
		for anchor in hand_look_provider.call():
			if not (anchor is Dictionary and anchor.get("pos") is Vector3):
				continue
			_span_update(_pet_span, str(anchor.get("side", "R")), anchor["pos"], axis)
		for st in _pet_span.values():
			if float(st["max"]) - float(st["min"]) >= pet_travel_threshold:
				_pet_petting = true
				print("character_controller: 摸头开始")
				head_pat_started.emit()
				break
	return _pet_petting


## 戳一戳检测：伸直的食指尖进脸部判定球，且指尖沿戳入方向的进出跨度达标
## → 确认戳一戳（poke_started 上报一次）。指尖退出迟滞圈或食指收回即结束。
func _process_poking() -> void:
	if not poke_enabled:
		_poke_poking = false
		_poke_span.clear()
		return
	var sphere := _head_sphere(0.0, poke_radius_scale)
	var radius: float = sphere[1]
	if radius <= 0.0 or not hand_index_provider.is_valid():
		return
	var tips: Array = hand_index_provider.call()
	# 只认伸直的食指：取伸直指尖里离球心最近的距离（收回的手不参与判定）
	var nearest := INF
	for tip in tips:
		if not (tip is Dictionary and tip.get("pos") is Vector3):
			continue
		if not bool(tip.get("extended", false)):
			continue
		nearest = minf(nearest, sphere[0].distance_to(tip["pos"]))
	if _poke_poking:
		# 已在戳一戳：指尖退到迟滞圈外（含收回手指）才算结束
		if nearest > radius * poke_exit_scale:
			_poke_poking = false
			_poke_span.clear()
			print("character_controller: 戳一戳结束")
		return
	if nearest > radius:
		_poke_span.clear()  # 指尖不在脸球内：跨度不累计
		return
	# 指尖在脸球内：跟踪伸直食指尖沿戳入轴（首次进入时 指尖→球心 方向）的
	# 进出跨度，任一只达标即确认
	for tip in tips:
		if not (tip is Dictionary and tip.get("pos") is Vector3):
			continue
		if not bool(tip.get("extended", false)):
			continue
		var inward: Vector3 = sphere[0] - tip["pos"]
		if inward.length_squared() < 0.000001:
			continue  # 指尖恰在球心，方向退化，本帧跳过
		_span_update(_poke_span, str(tip.get("side", "R")), tip["pos"],
			inward.normalized())
	for st in _poke_span.values():
		if float(st["max"]) - float(st["min"]) >= poke_travel_threshold:
			_poke_poking = true
			print("character_controller: 戳一戳开始")
			poke_started.emit()
			break


## 更新某只手的扫动跨度跟踪：投影轴固定取首次记录时传入的 axis（摸头=相机
## 水平右向，戳一戳=指尖→球心的戳入方向），之后每帧只把位置投影到该轴上记
## min/max。路程用"极差"而不是逐帧位移累加：深度反投影有毫米级抖动，逐帧
## 累加会把抖动攒成假路程（手放头上不动也在涨）；极差只认真实扫过的范围，
## 抖动影响只有 ±几毫米。按侧别分键，双手各自独立累计。
func _span_update(state: Dictionary, side: String, pos: Vector3, axis: Vector3) -> void:
	var st = state.get(side)
	if st == null:
		state[side] = {"axis": axis, "min": axis.dot(pos), "max": axis.dot(pos)}
		return
	var p: float = (st["axis"] as Vector3).dot(pos)
	st["min"] = minf(float(st["min"]), p)
	st["max"] = maxf(float(st["max"]), p)


## 相机水平右向（摸头"左右路程"的投影轴）：取相机 basis.x 压平到水平面。
func _camera_flat_right() -> Vector3:
	var axis := Vector3.RIGHT
	if camera != null:
		axis = camera.global_transform.basis.x
	axis.y = 0.0
	return axis.normalized() if axis.length_squared() > 0.000001 else Vector3.RIGHT


## 头部锚定球体 [中心(世界坐标), 半径(米)]。
## 优先以两眼中点为锚、两眼间距为尺度（自动跟随头部姿势与模型缩放）；
## 找不到眼球骨骼时回退 head 骨骼，以 head→颈部骨距为尺度；都缺失则半径 0（永不触发）。
## 摸头球心加上偏移（center_up_scale）抬高到头顶；戳一戳取两眼中点（脸）。
func _head_sphere(center_up_scale: float, radius_scale: float) -> Array:
	var center := Vector3.ZERO
	var unit := 0.0
	if _pet_eye_l >= 0 and _pet_eye_r >= 0:
		var l := _bone_world_pos(_pet_eye_l)
		var r := _bone_world_pos(_pet_eye_r)
		center = (l + r) * 0.5
		unit = l.distance_to(r)
	if unit <= 0.0 and _pet_head >= 0:
		center = _bone_world_pos(_pet_head)
		if _pet_neck >= 0:
			unit = center.distance_to(_bone_world_pos(_pet_neck))
	return [center + Vector3.UP * (unit * center_up_scale), unit * radius_scale]


## 手部关键点到头部球心的最近距离（无手部数据时返回 INF）。
func _nearest_hand_distance(center: Vector3) -> float:
	var nearest := INF
	for p in hand_points_provider.call():
		if p is Vector3:
			nearest = minf(nearest, center.distance_to(p))
	return nearest


## 骨骼关节点的世界坐标（与 look_at_point 的取法一致）。
func _bone_world_pos(idx: int) -> Vector3:
	return skeleton.to_global(skeleton.get_bone_global_pose(idx).origin)


## 随机眨眼：sin 曲线驱动一次“闭→睁”，间隔随机。
## 优先形态键（まばたき），模型没有该键时回退骨骼摆动。
## 摸头表情（笑い）眯眼期间或当前表情自带闭眼（blink=false，set_blink 下发）
## 时暂停眨眼；若眨到一半被屏蔽，立即复位睁眼（眼睛冻在半闭很怪）。
func _process_blink(delta: float) -> void:
	if not blink_enabled:
		return
	# 无形态键模型：摸头眯眼期间完全停眨（眯眼走的是同一条骨摆 fallback，别打架）
	var block_threshold := 0.0 if pet_shape == "" else pet_blink_block_strength
	if _pet_strength > block_threshold or not blink_expression_enabled:
		if _blink_phase >= 0.0:
			_blink_phase = -1.0
			_blink_t = 0.0
			_next_blink = randf_range(blink_interval_min, blink_interval_max)
			if not _blink_targets.is_empty():
				for pair in _blink_targets:
					(pair[0] as MeshInstance3D).set_blend_shape_value(pair[1], 0.0)
			else:
				api.set_blink(0.0)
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
	_blink_targets = _expression_targets(blink_shape) if blink_shape != "" else []
	if _blink_targets.is_empty():
		push_warning("character_controller: 模型没有眨眼形态键，眨眼回退骨骼摆动")
	else:
		print("character_controller: 眨眼走形态键，命中 %d 个网格" % _blink_targets.size())


## 程序化呼吸：_breathe_amount 非对称曲线驱动胸口起伏（api.set_breath 落骨，
## DEF 皮肤链 / spine_fk 控制链 / ORG 肩三链同步，见 API 侧注释）。
## 动作流/npz 播放期间让位——motion 每帧绝对写 DEF 脊柱/肩骨，这里后写会覆盖
## 动作；接管瞬间只复位 motion 不写的呼吸独占骨（FK 胸段/ORG 肩/双链平移，
## reset_breath_exclusive），DEF 链旋转留给 motion 本帧的写入。
## 本地停用（breathe_enabled=false）且无动作时全量复位一次（reset_breath），
## 防止胸口冻在半口气的姿势。
## 动作结束（on_stop 已把驱动骨归 rest）或重新启用后，从当前姿势按
## _breathe_gain 淡入（weight 插值，接管任何残留姿势都不跳切）。
func _process_breathing(delta: float) -> void:
	var motion_active: bool = motion_client != null and motion_client.active
	if not breathe_enabled or motion_active:
		if _breathe_applied:
			if motion_active:
				api.reset_breath_exclusive()
			else:
				api.reset_breath()
		_breathe_applied = false
		_breathe_gain = 0.0
		return
	if not _breathe_applied:
		_breathe_gain = 0.0
	_breathe_applied = true
	_breathe_gain = minf(_breathe_gain + delta / maxf(breathe_fade_in, 0.001), 1.0)
	if _breathe_period_cur <= 0.0:
		_breathe_period_cur = breathe_period
	_breathe_t += delta
	if _breathe_t >= _breathe_period_cur:
		_breathe_t -= _breathe_period_cur
		# 周期结束换一个新的随机时长，呼吸节奏不死板
		_breathe_period_cur = breathe_period * randf_range(
			1.0 - breathe_period_jitter, 1.0 + breathe_period_jitter)
	api.set_breath(_breathe_amount(_breathe_t / _breathe_period_cur), _breathe_gain)


## 呼吸包络：phase∈[0,1) → 0..1..0。前 35% 吸气（较快、平滑升），余下呼气
## （较慢、平滑降）——真人静息呼吸吸呼比约 1:1.8；两端与衔接点导数为零，
## 循环衔接无折角。
static func _breathe_amount(phase: float) -> float:
	if phase < 0.35:
		return 0.5 - 0.5 * cos(phase / 0.35 * PI)
	return 0.5 + 0.5 * cos((phase - 0.35) / 0.65 * PI)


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
