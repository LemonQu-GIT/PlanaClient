class_name MMDBoneAPI
extends RefCounted
## 基于骨骼的模型动作控制 API（针对 scene.glb 的 Rigify 骨架）。
##
## 重要背景：glTF 导出不会携带 Blender 的约束（Constraint）与 IK 求解器，
## 因此 Rigify 的控制骨骼（upper_arm_fk、foot_ik 等）在 Godot 里转动不会带动模型。
## 本 API 直接驱动实际蒙皮的 DEF-* 变形骨骼，并允许用语义名（如 "upper_arm.L"），
## 会自动映射到对应的 DEF 骨骼；找不到映射时按原名查找。
##
## 所有旋转都是“在 rest 姿势的基础上叠加”，reset_pose() 可一键还原。
##
## 用法示例：
##   var api := MMDBoneAPI.new()
##   api.setup($Model/Armature/Skeleton3D)
##   api.rotate_bone_deg("upper_arm.L", Vector3(0, 0, 1), 70.0)   # 抬左臂
##   api.set_finger_curl("L", 0.7)                                 # 左手握拳
##   api.look_at_point(camera.global_position, delta)              # 延迟转头看相机（含头发/颈部同步）
##   api.set_breath(0.5)                                            # 呼吸起伏（0=呼气末，1=吸气末）

const SIDE_L := "L"
const SIDE_R := "R"

# 语义名 → 蒙皮骨骼名 映射。左侧是直觉写法，右侧是 glb 中实际存在的骨骼。
# 未列出的名字会依次尝试 "DEF-<name>" 与原名。
const BONE_ALIASES := {
	"spine": "DEF-spine",
	"spine.001": "DEF-spine.001",
	"spine.002": "DEF-spine.002",
	"spine.003": "DEF-spine.003",
	"upper_arm.L": "DEF-upper_arm.L",
	"upper_arm.R": "DEF-upper_arm.R",
	"forearm.L": "DEF-forearm.L",
	"forearm.R": "DEF-forearm.R",
	"hand.L": "DEF-hand.L",
	"hand.R": "DEF-hand.R",
	"shoulder.L": "DEF-shoulder.L",
	"shoulder.R": "DEF-shoulder.R",
	"thigh.L": "DEF-thigh.L",
	"thigh.R": "DEF-thigh.R",
	"shin.L": "DEF-shin.L",
	"shin.R": "DEF-shin.R",
	"foot.L": "DEF-foot.L",
	"foot.R": "DEF-foot.R",
	"toe.L": "DEF-toe.L",
	"toe.R": "DEF-toe.R",
}

# 手指名称前缀（按食指→拇指顺序）。与 <01/02/03> 节组合成完整骨骼名。
const FINGERS := ["f_index", "f_middle", "f_ring", "f_pinky", "thumb"]

# 头部转头机制（与 character_controller.gd 的实现保持一致）：
# MCH-ROT-neck 是转头主骨（其子级包含 head，head 带动头发/装饰），
# ORG-spine.004 / DEF-spine.004 是真正控制头颈的脊柱骨骼，需与转头角同步。
# DEF/ORG-spine.005 是颈部皮肤/头骨段，也要同步。
# **MCH-ROT-head 必须在同步集里**（实锤 _diag_face_look.gd + _diag_head_weights.gd）：
# Face 网格 78% 蒙皮在 **DEF-spine.006** 上，而 .006 挂在
# MCH-ROT-neck→neck→MCH-ROT-head→head 之下——脸不是跟 DEF .005，而是跟 MCH
# 控制链。只写 .004/.005 时，动作流每帧写进 MCH-ROT-head 的"头部姿态"残留在
# 脸上，look 的转角又叠在它上面 ⇒ 真机"接入 ardy 后始终拿下巴看人"（实测脸
# 偏 68°）；单独跑 look（无动作）时 MCH-ROT-head 是 rest 所以正常。把 look 增量
# 也写进 MCH-ROT-head 后，整颗头（脸/五官/头发）刚性跟随 look，偏差回到 3.5°
# 的固定标定残差。
# 动作流接管头颈时这些骨归 ardy_motion_client 写（HEAD_BONES 互斥），
# 两侧集合覆盖同一条链。
#
# 多模型（2026-11-21）：以下 Per-model 配置改为**实例变量**（缺省值=普拉娜），
# 由 profile 注入（见 setup / apply_profile）。const 保留为缺省来源与旧引用。
# 阿罗娜：head_bone="Head"（无 MCH 链）、sync=["Neck"]、forward=(0,0,1)。
const HEAD_BONE := "MCH-ROT-neck"
const HEAD_SYNC_BONES := ["ORG-spine.004", "DEF-spine.004",
		"ORG-spine.005", "DEF-spine.005", "MCH-ROT-head"]
const HEAD_FORWARD_AXIS := Vector3(0, -1, 0)  # MCH-ROT-neck 局部“脸朝向”轴
const BODY_REF_BONE := "spine.002"
const BODY_REF_FALLBACK := ["spine.003", "spine"]
const EYE_BONES := {"L": "MCH-eye.L", "R": "MCH-eye.R"}
const EYE_REST_FORWARD := Vector3(0, 0, 1)

var head_bone := HEAD_BONE
var head_sync_bones: Array = HEAD_SYNC_BONES
var head_forward_axis := HEAD_FORWARD_AXIS

# ---- 转头限位的基准：身体（肩/胸）而不是 rest 的绝对朝向 ----
# 转头角（yaw）限位必须是"头相对肩膀的最大偏角"。用 rest 绝对朝向当基准时，
# 动作把身体转过去（背对相机）以后，注视系统仍然按 rest 朝向算出 ~180° 转角，
# 脖子被硬拧成从背后看回来——不是正常人的头。改为相对身体后：身体背对时头最多
# 偏 max_yaw_deg（像人扭过头看肩膀后方），要"看后面"只能靠身体自己转过去。
# 参考骨取**胸段** DEF-spine.002：look 接管头颈时动作层会把 .003（Neck1）复位到
# rest，头颈链继承下来的正好是胸骨的旋转 ⇒ "头随身体"的中性朝向 = 胸骨 delta ×
# rest 头姿，在有动作/无动作两种情况下都一致（不把颈部的额外前倾算进基准）。
var body_ref_bone := BODY_REF_BONE
var body_ref_fallback: Array = BODY_REF_FALLBACK
# |相对身体 yaw| 接近正后方（>160°）时限位方向本身没有意义：atan2 在 ±180° 处
# 会变号，身体正好背对时动画噪声会让头在左右极限之间来回跳。这个带内沿用
# "已经转过去的那一侧"（没转过就保持正前方）；带外一律按正常限幅——目标从一侧
# 绕到另一侧时头会从正面扫过去，和真人"目光跟着人走"一致。
const BEHIND_YAW_RAD := PI * 160.0 / 180.0
const KEEP_SIDE_MIN_RAD := PI * 5.0 / 180.0  # 已经转过去 5° 以上才沿用该侧

# 眼球驱动骨（普拉娜注意不是 eye.L/R：眼球网格节点刚性挂在 MCH-eye.* 之下，
# eye.L/R 只是 Blender 里的控制骨，在 Godot 里转动不会带动任何网格；
# 阿罗娜眼球网格蒙皮在 Eye_L/Eye_R 上，直接转骨即可）
var eye_bones := EYE_BONES
# rest 姿势下瞳孔的朝向（两模型都面朝 +Z；阿罗娜 Eye_L/R 骨 local +Z→世界 +Z 实测）
var eye_rest_forward := EYE_REST_FORWARD

# 眼睑骨（眨眼的骨骼摆动 fallback；形态键缺失的模型走这条路）。
# 格式 {"L": [段骨名...], "R": [...]}：显式段表（绕骨骼自身原点（眼角）转会以
# 眼角为铰链甩，盖不住眼球，必须逐段绕眼心摆）。普拉娜 DEF-lid 链被 Rigify
# 导出拍平成兄弟骨；阿罗娜 EyeLU/LD/RU/RD 是层级链，段名逐个列出。
var lid_upper_bones := {"L": ["DEF-lid.T.L", "DEF-lid.T.L.001", "DEF-lid.T.L.002", "DEF-lid.T.L.003"],
		"R": ["DEF-lid.T.R", "DEF-lid.T.R.001", "DEF-lid.T.R.002", "DEF-lid.T.R.003"]}
var lid_lower_bones := {"L": ["DEF-lid.B.L", "DEF-lid.B.L.001", "DEF-lid.B.L.002", "DEF-lid.B.L.003"],
		"R": ["DEF-lid.B.R", "DEF-lid.B.R.001", "DEF-lid.B.R.002", "DEF-lid.B.R.003"]}

# 语义名 → 蒙皮骨骼名 映射的实例版（缺省 = BONE_ALIASES 普拉娜表；阿罗娜为空）
var bone_aliases := BONE_ALIASES

var skeleton: Skeleton3D

# 头部注视参数（与 character_controller.gd 同名参数含义一致）
var look_enabled := true
var look_speed := 10.0            # 头转向目标的平滑速度，越大越跟手
var look_delay := 0.2             # 目标延迟（秒），用历史队列实现
var max_yaw_deg := 60.0           # 左右摇头最大角度（相对身体/肩部朝向，不是绝对朝向）
var max_pitch_up_deg := 55.0      # 抬头最大角度（相对身体姿态）
var max_pitch_down_deg := 45.0    # 低头最大角度（相对身体姿态）
var move_eyes := false            # 眼球实时追踪目标（无延迟；character_controller 中默认开启）
var eye_speed := 20.0             # 眼球平滑速度，远大于头部 look_speed，形成“眼先头后”
var max_eye_angle_deg := 30.0     # 眼球相对头部朝向的最大偏角
var blink_upper_deg := 45.0       # 完全闭眼时上眼睑下压角（绕模型 +X 轴）
var blink_lower_deg := -10.0      # 完全闭眼时下眼睑角（负值=上抬）

# 每根骨骼的 rest 姿势缓存（局部四元数 + rest 全局朝向），用于叠加旋转与还原。
var _rest_local: Dictionary = {}        # idx -> Quaternion（局部 rest）
var _rest_global_rot: Dictionary = {}   # idx -> Quaternion（skeleton 空间 rest 朝向）
var _alias_cache: Dictionary = {}       # 语义名 -> 骨骼索引

# 手指弯曲轴（手指骨骼 rest 局部空间）。若方向不对，调整此轴即可。
var finger_curl_axis := Vector3(0, 0, 1)

# 头部注视运行时状态
var _look_time := 0.0
var _cur_yaw := 0.0
var _cur_pitch := 0.0
var _look_history: Array = []  # [{"time": float, "yaw": float, "pitch": float}]
var _eye_cur: Dictionary = {}  # side -> Quaternion（眼球当前模型空间朝向）
var _lid_seg_cache: Dictionary = {}  # 眼睑弧基名 -> 段骨名列表
# 身体参考骨（BODY_REF_BONE）解析结果：-2=还没解析，-1=模型没有该骨（退化为旧语义）
var _body_ref_idx := -2
var _body_ref_rest := Quaternion.IDENTITY  # 该骨 rest 全局旋转
# 注视过渡（视线事件的"渐变时间"，见 request_look_fade()）：
var look_fade_sec := -1.0        # 渐变秒数；<0 = 不指定（用 look_speed 指数平滑）
var _transition_pending := false # 有一条待开始的渐变（下次写注视时生效）
var _trans_active := false       # 渐变进行中
var _trans_dur := 0.0
var _trans_t := 0.0
var _trans_from_yaw := 0.0
var _trans_from_pitch := 0.0
var _trans_snap := false         # fade=0 的请求：这一次直接对齐到目标（瞬转）
# 交还头颈（"npz 原始头部"）时的渐变，见 release_look()：
var _release_active := false
var _release_t := 0.0
var _release_dur := 0.0
var _release_from_head := {}     # bone idx -> 注视写下的**局部**四元数（起点）
var _release_from_eye := {}      # 眼球骨 idx -> 注视写下的局部四元数


func setup(sk: Skeleton3D, profile: Dictionary = {}) -> void:
	apply_profile(profile)
	skeleton = sk
	_rest_local.clear()
	_rest_global_rot.clear()
	_alias_cache.clear()
	_body_ref_idx = -2
	if skeleton == null or not is_instance_valid(skeleton):
		push_error("MMDBoneAPI: Skeleton3D 为空")
		return
	for i in skeleton.get_bone_count():
		_rest_local[i] = skeleton.get_bone_rest(i).basis.get_rotation_quaternion()
		_rest_global_rot[i] = skeleton.get_bone_global_rest(i).basis.get_rotation_quaternion()
	_eye_cur.clear()
	for side in eye_bones:
		var e_idx := bone_idx(eye_bones[side])
		if e_idx >= 0:
			_eye_cur[side] = _rest_global_rot[e_idx]
	_reset_look_state()
	print("MMDBoneAPI: 已就绪，共 %d 根骨骼" % skeleton.get_bone_count())


## 注入模型 profile（head/sync/eye/lid/body_ref 呼吸等骨骼映射）。
## 缺键保持当前值（= 普拉娜默认），必须在 setup 的骨骼缓存构建前调用。
func apply_profile(p: Dictionary) -> void:
	if p.is_empty():
		return
	if p.has("bone_aliases"):
		bone_aliases = p["bone_aliases"]
	head_bone = str(p.get("head_bone", head_bone))
	head_sync_bones = p.get("head_sync_bones", head_sync_bones)
	head_forward_axis = p.get("head_forward_axis", head_forward_axis)
	body_ref_bone = str(p.get("body_ref_bone", body_ref_bone))
	body_ref_fallback = p.get("body_ref_fallback", body_ref_fallback)
	eye_bones = p.get("eye_bones", eye_bones)
	eye_rest_forward = p.get("eye_rest_forward", eye_rest_forward)
	lid_upper_bones = p.get("lid_upper_bones", lid_upper_bones)
	lid_lower_bones = p.get("lid_lower_bones", lid_lower_bones)
	breathe_spine_bones = p.get("breathe_spine_bones", breathe_spine_bones)
	breathe_fk_spine_bones = p.get("breathe_fk_spine_bones", breathe_fk_spine_bones)
	breathe_rise_bones = p.get("breathe_rise_bones", breathe_rise_bones)
	breathe_shoulder_bones = p.get("breathe_shoulder_bones", breathe_shoulder_bones)


# ---------------------------------------------------------------- 查找 ----

## 按语义名解析骨骼索引。支持 "upper_arm.L" / "DEF-upper_arm.L" / "head" 等写法。
func bone_idx(bone_name: String) -> int:
	if skeleton == null:
		return -1
	if _alias_cache.has(bone_name):
		return _alias_cache[bone_name]
	var idx := -1
	if bone_aliases.has(bone_name):
		idx = skeleton.find_bone(bone_aliases[bone_name])
	if idx < 0:
		idx = skeleton.find_bone("DEF-" + bone_name)
	if idx < 0:
		idx = skeleton.find_bone(bone_name)
	_alias_cache[bone_name] = idx
	if idx < 0:
		push_warning("MMDBoneAPI: 找不到骨骼 %s" % bone_name)
	return idx


func has_bone(bone_name: String) -> bool:
	return bone_idx(bone_name) >= 0


# ---------------------------------------------------------------- 姿势 ----

## 在骨骼 rest 局部空间中叠加旋转（角度制）。axis 为该骨骼 rest 局部空间的轴。
func rotate_bone_deg(bone_name: String, axis: Vector3, angle_deg: float) -> void:
	var idx := bone_idx(bone_name)
	if idx < 0 or is_zero_approx(angle_deg):
		return
	var delta := Quaternion(axis.normalized(), deg_to_rad(angle_deg))
	var cur := skeleton.get_bone_pose_rotation(idx)
	skeleton.set_bone_pose_rotation(idx, cur * delta)


## 在 skeleton（模型）空间中叠加旋转：axis 为模型空间的轴，绕骨骼当前全局朝向旋转。
## 适合“让整条手臂朝世界某方向抬”这类直觉操作，不必关心每根骨骼的局部轴向。
func rotate_bone_model_deg(bone_name: String, axis: Vector3, angle_deg: float) -> void:
	var idx := bone_idx(bone_name)
	if idx < 0 or is_zero_approx(angle_deg):
		return
	var g := skeleton.get_bone_global_pose(idx).basis.get_rotation_quaternion()
	var delta := Quaternion(axis.normalized(), deg_to_rad(angle_deg))
	var new_g := (delta * g).normalized()
	var p := skeleton.get_bone_parent(idx)
	var pg: Quaternion = _rest_global_rot.get(p, Quaternion.IDENTITY) if p >= 0 else Quaternion.IDENTITY
	# 用父骨骼的当前全局朝向（而非 rest）换算局部，避免父骨已转动时跳变
	if p >= 0:
		pg = skeleton.get_bone_global_pose(p).basis.get_rotation_quaternion()
	skeleton.set_bone_pose_rotation(idx, (pg.inverse() * new_g).normalized())


## 绝对设置骨骼相对 rest 的旋转（局部空间，四元数）。weight 用于与当前姿势混合。
func set_bone_rotation(bone_name: String, rot: Quaternion, weight := 1.0) -> void:
	var idx := bone_idx(bone_name)
	if idx < 0:
		return
	var target: Quaternion = _rest_local[idx] * rot
	var cur := skeleton.get_bone_pose_rotation(idx)
	skeleton.set_bone_pose_rotation(idx, cur.slerp(target, clampf(weight, 0.0, 1.0)).normalized())


## 平滑地把骨骼转向目标相对 rest 的旋转（每帧调用，speed 为收敛速度）。
func blend_bone_to(bone_name: String, rot: Quaternion, delta: float, speed := 8.0) -> void:
	var idx := bone_idx(bone_name)
	if idx < 0:
		return
	var target: Quaternion = _rest_local[idx] * rot
	var cur := skeleton.get_bone_pose_rotation(idx)
	var w := 1.0 - exp(-speed * delta)
	skeleton.set_bone_pose_rotation(idx, cur.slerp(target, w).normalized())


## 还原单根骨骼到 rest 姿势。
func reset_bone(bone_name: String) -> void:
	var idx := bone_idx(bone_name)
	if idx >= 0:
		skeleton.set_bone_pose_rotation(idx, _rest_local[idx])
		skeleton.set_bone_pose_position(idx, skeleton.get_bone_rest(idx).origin)


## 眼球回到 rest 朝向（跟随头部的正前方）。
## 剧情"npz 原始头部"用：npz 不驱动眼球，不复位就会停在上一帧注视方向——头被
## 动作 npz 转开时看起来像斜视。同时清掉追踪平滑状态（_eye_cur），之后重新接管
## 注视时不会从旧朝向跳一下。
func reset_eyes() -> void:
	for side in eye_bones:
		var idx := bone_idx(eye_bones[side])
		if idx < 0:
			continue
		skeleton.set_bone_pose_rotation(idx, _rest_local[idx])
		skeleton.set_bone_pose_position(idx, skeleton.get_bone_rest(idx).origin)
		_eye_cur[side] = _rest_global_rot[idx]


## 还原全部骨骼到 rest 姿势（含位移）。
func reset_pose() -> void:
	if skeleton == null:
		return
	for i in skeleton.get_bone_count():
		skeleton.reset_bone_pose(i)


# ---------------------------------------------------------------- 头/眼 ----

func _reset_look_state() -> void:
	_look_time = 0.0
	_cur_yaw = 0.0
	_cur_pitch = 0.0
	_look_history.clear()
	_transition_pending = false
	_trans_active = false
	_trans_dur = 0.0
	_trans_t = 0.0
	_trans_snap = false
	_release_active = false
	_release_t = 0.0
	_release_dur = 0.0
	_release_from_head.clear()
	_release_from_eye.clear()


## 让角色转头看向模型空间中的一个世界坐标点（默认看向摄像头）。
## 机制与 character_controller.gd 完全一致：
##   1. 只用两个自由度——绕竖直轴的 yaw 与绕头部水平右轴的 pitch，竖直方向锁定为世界上，
##      因此永远不会 roll 到上下颠倒；
##   2. yaw/pitch 是**相对身体（肩/胸）朝向**的偏角，限位也在这个相对坐标系里——
##      动作把身体转过去时头不会硬拧 180° 从背后看回来（见 BODY_REF_BONE）；
##   3. 用目标历史队列制造 look_delay 秒的跟随延迟；
##   4. 角度推进默认是 look_speed 的指数平滑；若收到 request_look_fade（视线事件的
##      "渐变时间"），则在指定时长内按 smoothstep 从当时的头姿转到目标；
##   5. 转动 MCH-ROT-neck（其子级带动 head/头发）的同时，把相同转角同步到
##      ORG-spine.004 / DEF-spine.004——真正控制头颈的脊柱骨骼。
## 每帧调用。
func look_at_point(world_pos: Vector3, delta := 0.016) -> void:
	if skeleton == null or not is_instance_valid(skeleton) or not look_enabled:
		return
	var head_idx := bone_idx(head_bone)
	if head_idx < 0:
		return
	_release_active = false   # 注视重新接管：取消"交还头颈"的渐变，别两套系统抢
	# 世界竖直方向转到模型空间（模型被缩放/旋转也能保持竖直基准）
	var up := _model_up()
	if up == Vector3.ZERO:
		return

	# 转头主骨关节世界坐标 → 指向目标的方向（模型空间）
	var bone_pos := skeleton.to_global(skeleton.get_bone_global_pose(head_idx).origin)
	var tgt_world := world_pos - bone_pos
	if tgt_world.length_squared() < 0.0001:
		return
	var tgt := (skeleton.global_transform.basis.inverse() * tgt_world).normalized()

	# 身体（肩/胸）本帧相对 rest 的旋转：头颈链"跟着身体"的那部分朝向就是它。
	# 后面所有 yaw/pitch 都相对它计算与限位。
	var body := _body_delta()
	var fwd := _neutral_forward(head_idx, body)
	var fwd_h := _horizontal(fwd, up)
	if fwd_h == Vector3.ZERO:
		return
	var tgt_h := _horizontal(tgt, up)
	if tgt_h == Vector3.ZERO:
		return

	# yaw：相对**身体**的左右摇头角（绕竖直轴）；pitch：相对身体姿态的抬头/低头角
	# （正值=抬头）。相对量的好处：身体转身/前倾时头自然跟随，偏角仍是"正常人"范围。
	var yaw := atan2(up.dot(fwd_h.cross(tgt_h)), clampf(fwd_h.dot(tgt_h), -1.0, 1.0))
	var tgt_elev := asin(clampf(tgt.dot(up), -1.0, 1.0))
	var fwd_elev := asin(clampf(fwd.normalized().dot(up), -1.0, 1.0))
	var pitch := tgt_elev - fwd_elev

	# 限位到“正常人”范围：yaw 是相对肩膀的偏角，所以身体背对相机时头最多偏
	# max_yaw_deg（不会出现"背对着你、头却 180° 转过来看你"）。
	var yaw_limit := deg_to_rad(max_yaw_deg)
	if absf(yaw) > BEHIND_YAW_RAD:
		# 目标几乎在正后方：脖子看不过去，且左右哪边都没意义。沿用已经转过去的
		# 那一侧（避免 ±180° 处 atan2 变号让头来回跳）；还没转过就保持正前方。
		yaw = signf(_cur_yaw) * yaw_limit \
			if absf(_cur_yaw) > KEEP_SIDE_MIN_RAD else 0.0
	else:
		yaw = clampf(yaw, -yaw_limit, yaw_limit)
	pitch = clampf(pitch, deg_to_rad(-max_pitch_down_deg), deg_to_rad(max_pitch_up_deg))

	# 使用历史目标而不是当前目标，制造稳定的 look_delay 秒跟随延迟
	_look_time += delta
	_look_history.append({"time": _look_time, "yaw": yaw, "pitch": pitch})
	var delayed: Dictionary = _look_history[0]
	var target_time := _look_time - look_delay
	while _look_history.size() > 1 and float(_look_history[1]["time"]) <= target_time:
		_look_history.pop_front()
		delayed = _look_history[0]
	yaw = float(delayed["yaw"])
	pitch = float(delayed["pitch"])

	# 角度推进（指数平滑 / 视线事件指定的渐变）
	_begin_pending_transition()
	_advance_look_angles(delta, yaw, pitch)

	var head_rot := _compose_head_rotation(up, body, fwd_h)
	_write_head_pose(head_idx, head_rot)

	# 可选：眼球实时追踪目标（无延迟，快于头部，头跟上后眼球自动回中）
	if move_eyes:
		_track_eyes(world_pos, delta, head_rot)


## 固定相对角度注视：`up` / `down` / `left` / `right` 用。
## yaw/pitch **相对肩/胸朝向**、与相机位置无关——正好是"模型自己的四个极限转头
## 角度"，所以手机/相机怎么动它们都不变。yaw 正 = 绕竖直轴正向（模型面朝 +Z 时
## 脸转向 +X，也就是面朝相机画面里的左侧）；具体"左/右"对应哪个符号由调用方
## （character_controller._fixed_look_angles）按旧版用户视角的约定决定。
## 渐变同样走 request_look_fade（视线事件的 fade）。
func look_at_fixed(yaw_deg: float, pitch_deg: float, delta: float) -> void:
	if skeleton == null or not is_instance_valid(skeleton) or not look_enabled:
		return
	var head_idx := bone_idx(head_bone)
	if head_idx < 0:
		return
	_release_active = false   # 注视重新接管：取消"交还头颈"的渐变
	var up := _model_up()
	if up == Vector3.ZERO:
		return
	var body := _body_delta()
	var fwd_h := _horizontal(_neutral_forward(head_idx, body), up)
	if fwd_h == Vector3.ZERO:
		return
	var target_yaw := clampf(deg_to_rad(yaw_deg),
		-deg_to_rad(max_yaw_deg), deg_to_rad(max_yaw_deg))
	var target_pitch := clampf(deg_to_rad(pitch_deg),
		-deg_to_rad(max_pitch_down_deg), deg_to_rad(max_pitch_up_deg))
	_begin_pending_transition()
	_advance_look_angles(delta, target_yaw, target_pitch)
	var head_rot := _compose_head_rotation(up, body, fwd_h)
	_write_head_pose(head_idx, head_rot)
	# 固定角度注视没有世界目标：眼球回正（看向头部正前方）
	if move_eyes:
		_center_eyes(delta, head_rot)


## 模型空间里的"世界竖直"方向（模型/骨架被缩放旋转也保持竖直基准）。
## 退化时返回零向量（调用方直接返回，不做半帧假动作）。
func _model_up() -> Vector3:
	var up := skeleton.global_transform.basis.inverse() * Vector3.UP
	if up.length_squared() < 0.0001:
		return Vector3.ZERO
	return up.normalized()


## 向量在水平面（法线 up）上的归一化投影；竖直向量退化时返回零向量。
func _horizontal(v: Vector3, up: Vector3) -> Vector3:
	var h := v - v.dot(up) * up
	return h.normalized() if h.length_squared() > 0.0001 else Vector3.ZERO


## "头随身体"的中性脸朝向（模型空间，未投影）：胸骨 delta × rest 头姿的脸朝向。
func _neutral_forward(head_idx: int, body: Quaternion) -> Vector3:
	return body * (_rest_global_rot[head_idx] * head_forward_axis)


## 由当前 _cur_yaw/_cur_pitch 组合出头颈最终旋转：
## 身体朝向 → 绕竖直 yaw → 绕头部右轴 pitch（锁定竖直，绝不翻转）。
func _compose_head_rotation(up: Vector3, body: Quaternion, fwd_h: Vector3) -> Quaternion:
	var rot_yaw := Quaternion(up, _cur_yaw)
	var right := rot_yaw * fwd_h.cross(up)
	var rot_pitch := Quaternion(right, _cur_pitch)
	return ((rot_pitch * rot_yaw) * body).normalized()


## 把 head_rot 写进转头主骨与同步脊柱骨（头/发 + 颈一起转）。
func _write_head_pose(head_idx: int, head_rot: Quaternion) -> void:
	_set_bone_global_rotation(head_idx, (head_rot * _rest_global_rot[head_idx]).normalized())
	for bn in head_sync_bones:
		var idx := bone_idx(bn)
		if idx >= 0:
			_set_bone_global_rotation(idx, (head_rot * _rest_global_rot[idx]).normalized())


## 请求一次"渐变转头"：下一次写注视时，从当时的头姿在 seconds 秒内按 smoothstep
## 转到目标角度（剧情/编辑器每条视线事件的 fade）。seconds < 0 = 不指定渐变，
## 沿用 look_speed 的指数平滑（AI 实时视线一直是这个语义）。
func request_look_fade(seconds: float) -> void:
	look_fade_sec = seconds
	_transition_pending = true


## 把当前头姿读成注视的内部角度（重新接管头颈时调用）。不复位的话会从很久以前
## 的 _cur_yaw 起步——切回注视的第一帧头会跳一下。
func sync_look_pose() -> void:
	if skeleton == null or not is_instance_valid(skeleton):
		return
	var head_idx := bone_idx(head_bone)
	if head_idx < 0:
		return
	_release_active = false
	var up := _model_up()
	if up == Vector3.ZERO:
		return
	var body := _body_delta()
	var neutral := _neutral_forward(head_idx, body)
	var neutral_h := _horizontal(neutral, up)
	if neutral_h == Vector3.ZERO:
		return
	var rest: Quaternion = _rest_global_rot[head_idx]
	var head_q: Quaternion = skeleton.get_bone_global_pose(head_idx) \
		.basis.get_rotation_quaternion()
	var head_delta: Quaternion = (head_q * rest.inverse()).normalized()
	var cur := head_delta * (rest * HEAD_FORWARD_AXIS)
	var cur_h := _horizontal(cur, up)
	if cur_h == Vector3.ZERO:
		return
	_cur_yaw = atan2(up.dot(neutral_h.cross(cur_h)),
		clampf(neutral_h.dot(cur_h), -1.0, 1.0))
	_cur_pitch = asin(clampf(cur.normalized().dot(up), -1.0, 1.0)) \
		- asin(clampf(neutral.normalized().dot(up), -1.0, 1.0))
	_look_history.clear()
	_look_time = 0.0


## 有排队的渐变请求时，以"现在的角度"为起点开一段 smoothstep 过渡；
## fade=0（明确写了 0）表示瞬转，下一次写注视直接对齐目标。
func _begin_pending_transition() -> void:
	if not _transition_pending:
		return
	_transition_pending = false
	_trans_from_yaw = _cur_yaw
	_trans_from_pitch = _cur_pitch
	_trans_t = 0.0
	_trans_dur = maxf(look_fade_sec, 0.0)
	_trans_active = _trans_dur > 0.0
	_trans_snap = look_fade_sec >= 0.0 and look_fade_sec < 0.0001


## 推进注视角度：渐变中用 smoothstep 走到目标，否则按 look_speed 指数平滑。
func _advance_look_angles(delta: float, target_yaw: float, target_pitch: float) -> void:
	if _trans_snap:
		_trans_snap = false
		_cur_yaw = target_yaw
		_cur_pitch = target_pitch
		return
	if _trans_active:
		_trans_t = minf(_trans_t + delta, _trans_dur)
		var w := smoothstep(0.0, 1.0, _trans_t / maxf(_trans_dur, 0.0001))
		_cur_yaw = lerp_angle(_trans_from_yaw, target_yaw, w)
		_cur_pitch = lerp_angle(_trans_from_pitch, target_pitch, w)
		if _trans_t >= _trans_dur - 0.0001:
			_trans_active = false
		return
	var k := 1.0 - exp(-look_speed * delta)
	_cur_yaw = lerp_angle(_cur_yaw, target_yaw, k)
	_cur_pitch = lerp_angle(_cur_pitch, target_pitch, k)


## 固定角度注视时眼球回正（看向头部正前方），按 eye_speed 平滑。
func _center_eyes(delta: float, head_rot: Quaternion) -> void:
	var k := 1.0 - exp(-eye_speed * delta)
	for side in eye_bones:
		var e_idx := bone_idx(eye_bones[side])
		if e_idx < 0 or not _eye_cur.has(side):
			continue
		var target_global: Quaternion = (head_rot
			* (_rest_global_rot[e_idx] as Quaternion)).normalized()
		_eye_cur[side] = (_eye_cur[side] as Quaternion).slerp(target_global, k).normalized()
		_set_bone_global_rotation(e_idx, _eye_cur[side])


## 把头部交还给动作（剧情「npz 原始头部」）：注视从此停写头颈，fade 秒内从**当前
## 注视头姿**淡到**动作 npz 写的头姿**（否则头会像瞬移一样一下跳到 npz 的姿势）。
## 混合的是**局部姿势**（每个头颈骨相对父骨的旋转）：父链带着身体，所以渐变的
## 偏移是"相对身体"的——身体在渐变中转身时偏移跟着转；同时 w=1 时精确等于动作
## 写出的头姿，不会在收尾时抖一下。
## 动作客户端每帧先绝对写头颈骨，所以混合放在它之后（process_release）。
## fade < 0 或 0 = 立刻交还（旧语义：眼球直接回正）。
func release_look(fade: float) -> void:
	if skeleton == null or not is_instance_valid(skeleton):
		return
	_cancel_look_transition()
	_release_from_head.clear()
	_release_from_eye.clear()
	var head_idx := bone_idx(head_bone)
	if head_idx >= 0:
		_release_from_head[head_idx] = skeleton.get_bone_pose_rotation(head_idx)
	for bn in head_sync_bones:
		var idx := bone_idx(bn)
		if idx >= 0:
			_release_from_head[idx] = skeleton.get_bone_pose_rotation(idx)
	for side in eye_bones:
		var e_idx := bone_idx(eye_bones[side])
		if e_idx >= 0:
			_release_from_eye[e_idx] = skeleton.get_bone_pose_rotation(e_idx)
	_release_t = 0.0
	_release_dur = maxf(fade, 0.0)
	_release_active = _release_dur > 0.0001
	if not _release_active:
		_release_from_head.clear()
		_release_from_eye.clear()
		reset_eyes()   # 瞬切：眼球直接回正（npz 不驱动眼球）


## 交还渐变的每帧推进。**必须在动作客户端写完头颈之后调用**：此时头颈骨里是
## 动作 npz 本帧的局部姿势，这里按 smoothstep 从"注视旧姿势"混过去。
func process_release(delta: float) -> void:
	if not _release_active:
		return
	_release_t = minf(_release_t + delta, _release_dur)
	var w := smoothstep(0.0, 1.0, _release_t / maxf(_release_dur, 0.0001))
	for key in _release_from_head:
		var idx := int(key)
		var from: Quaternion = _release_from_head[key]
		var to: Quaternion = skeleton.get_bone_pose_rotation(idx)   # 动作本帧写的局部
		skeleton.set_bone_pose_rotation(idx, from.slerp(to, w).normalized())
	# 眼球：从注视朝向淡回 rest（跟随头部正前方），收尾时再 reset_eyes 清状态
	for key in _release_from_eye:
		var e_idx := int(key)
		var from_local: Quaternion = _release_from_eye[key]
		var rest_local: Quaternion = _rest_local[e_idx]
		skeleton.set_bone_pose_rotation(e_idx,
			from_local.slerp(rest_local, w).normalized())
	if _release_t >= _release_dur - 0.0001:
		_release_active = false
		_release_from_head.clear()
		_release_from_eye.clear()
		reset_eyes()


## 是否正在做"交还头颈"的渐变（调试/测试用）。
func is_releasing_look() -> bool:
	return _release_active


## 取消排队的注视渐变（交还头颈时用，避免以后重新接管时补一次过期渐变）。
func _cancel_look_transition() -> void:
	_transition_pending = false
	_trans_active = false
	_trans_snap = false


## 身体（肩/胸）当前朝向相对 rest 的旋转（模型空间）。注视的 yaw 限位以它为基准。
## 取胸骨 DEF-spine.002：look 接管头颈时动作层会把 .003（Neck1）复位回 rest，
## 头颈链继承下来的就是胸骨的旋转，所以"头随身体"的中性朝向在有/无动作时一致。
## 模型没有该骨（旧模型）时返回单位阵 = 退化为旧的"绝对朝向"语义。
func _body_delta() -> Quaternion:
	if _body_ref_idx == -2:
		_body_ref_idx = bone_idx(body_ref_bone)
		if _body_ref_idx < 0:
			for bn in body_ref_fallback:
				_body_ref_idx = bone_idx(bn)
				if _body_ref_idx >= 0:
					break
		if _body_ref_idx >= 0:
			_body_ref_rest = _rest_global_rot.get(_body_ref_idx, Quaternion.IDENTITY)
	if _body_ref_idx < 0:
		return Quaternion.IDENTITY
	var cur: Quaternion = skeleton.get_bone_global_pose(_body_ref_idx) \
		.basis.get_rotation_quaternion()
	return (cur * _body_ref_rest.inverse()).normalized()


## 眼球实时追踪（每帧调用，由 look_at_point 内部触发）。
## 眼球网格节点经 MCH-eye.* ← master_eye.* ← ORG-face ← ORG-spine.004 继承头部旋转，
## 因此以"头部实际转角 head_rot 下的正前方"为基准，向目标方向偏转并限制最大偏角；
## eye_speed 远大于头部 look_speed，摄像机移动时眼睛先到位、头随后跟上、眼球自动回中。
func _track_eyes(world_pos: Vector3, delta: float, head_rot: Quaternion) -> void:
	var max_eye := deg_to_rad(max_eye_angle_deg)
	var k := 1.0 - exp(-eye_speed * delta)
	var fwd := (head_rot * eye_rest_forward).normalized()
	for side in eye_bones:
		var e_idx := bone_idx(eye_bones[side])
		if e_idx < 0 or not _eye_cur.has(side):
			continue
		# 用眼球自身关节位置计算目标方向（近距离时比头骨位置更准）
		var e_pos := skeleton.to_global(skeleton.get_bone_global_pose(e_idx).origin)
		var tgt := world_pos - e_pos
		if tgt.length_squared() < 0.0001:
			continue
		tgt = (skeleton.global_transform.basis.inverse() * tgt).normalized()
		# 基准朝向 = 随头转动后的 rest 朝向；偏转角限制在 max_eye 内
		var target_global: Quaternion = (head_rot * (_rest_global_rot[e_idx] as Quaternion)).normalized()
		var dev := fwd.angle_to(tgt)
		if dev > 0.0001:
			var full := Quaternion(fwd, tgt)
			var limited: Quaternion = full if dev <= max_eye else Quaternion.IDENTITY.slerp(full, max_eye / dev)
			target_global = (limited * target_global).normalized()
		_eye_cur[side] = (_eye_cur[side] as Quaternion).slerp(target_global, k).normalized()
		_set_bone_global_rotation(e_idx, _eye_cur[side])


## 设置眨眼程度（0=完全睁开，1=完全闭合）。相对 rest 的绝对设置，可每帧驱动。
## 闭眼 = 整条眼睑弧链绕眼球中心（eye 骨 rest 位置）的模型空间 X 轴刚体旋转：
## 上睑下压、下睑微抬，眼睑缘沿眼球表面下滑合拢。
## 注意：Rigify 导出把 DEF-lid 链拍平成兄弟骨（.001/.002/.003 不再是 .T.L 的子骨），
## 必须对每一段单独施加同一个刚体变换，转基骨只会带动眼角一小块。
## 段表来自 profile 的 lid_upper_bones/lid_lower_bones（{"L": [...], "R": [...]}）；
## 旧格式（值为单个基骨名字符串）按 base+.001… 后缀展开兼容。
func set_blink(amount: float) -> void:
	if skeleton == null or not is_instance_valid(skeleton):
		return
	amount = clampf(amount, 0.0, 1.0)
	for side in eye_bones:
		var e_idx := bone_idx(eye_bones[side])
		if e_idx < 0:
			continue
		var pivot := skeleton.get_bone_global_rest(e_idx).origin
		var rot_u := deg_to_rad(blink_upper_deg * amount)
		var rot_l := deg_to_rad(blink_lower_deg * amount)
		for bn in _lid_segments(side, lid_upper_bones):
			_swing_lid(bn, pivot, rot_u)
		for bn in _lid_segments(side, lid_lower_bones):
			_swing_lid(bn, pivot, rot_l)


## 某侧眼睑链的全部段骨名。profile 显式数组直接用；字符串基骨按 .001… 展开。
func _lid_segments(side: String, table: Dictionary) -> Array:
	var entry: Variant = table.get(side, null)
	if entry is Array:
		return entry
	if entry is String and entry != "":
		if _lid_seg_cache.has(entry):
			return _lid_seg_cache[entry]
		var out: Array = []
		for suffix in ["", ".001", ".002", ".003", ".004", ".005"]:
			if skeleton.find_bone(entry + suffix) >= 0:
				out.append(entry + suffix)
		_lid_seg_cache[entry] = out
		return out
	return []


## 把某根眼睑骨绕 pivot 点的模型空间 X 轴旋转 angle 弧度（刚体摆动）。
func _swing_lid(bone_name: String, pivot: Vector3, angle: float) -> void:
	var idx := bone_idx(bone_name)
	if idx < 0:
		return
	var rest: Transform3D = skeleton.get_bone_global_rest(idx)
	if is_zero_approx(angle):
		_set_bone_global_transform(idx, rest)
		return
	var pivot_tf := Transform3D(Basis(), pivot)
	var rot := Transform3D(Basis(Vector3(1, 0, 0), angle), Vector3.ZERO)
	_set_bone_global_transform(idx, pivot_tf * rot * pivot_tf.inverse() * rest)


# ---------------------------------------------------------------- 呼吸 ----

# 呼吸驱动骨。Rigify 导出后躯干是并行的多条链（同 look_at_point 头颈三骨同步
# 的原因）：DEF 链带躯干皮肤；spine_fk 控制链下挂手臂组件（ORG-spine.003→
# ORG-shoulder→DEF-upper_arm）、头组件与眼球（ORG-spine.004+ / MCH-ROT-neck）；
# ORG-shoulder 是肩真实父骨（DEF-shoulder 与 DEF-upper_arm 都挂它下面）。
# 只写一条链会出现皮肤与手臂/头脱节，必须按链同步。
const BREATHE_SPINE_BONES := ["spine.001", "spine.002", "spine.003"]   # DEF 胸段（皮肤）
const BREATHE_FK_SPINE_BONES := ["spine_fk.002", "spine_fk.003"]       # FK 胸段（手臂/头组件）
const BREATHE_RISE_BONES := ["spine.002", "spine_fk.002"]              # 胸口上浮平移（双链胸基）
const BREATHE_SHOULDER_BONES := ["ORG-shoulder.L", "ORG-shoulder.R"]   # 耸肩

# 呼吸骨实例版（缺省 = 普拉娜双链；阿罗娜单条 Spine/Chest/Upper Chest 链，fk 为空）
var breathe_spine_bones: Array = BREATHE_SPINE_BONES
var breathe_fk_spine_bones: Array = BREATHE_FK_SPINE_BONES
var breathe_rise_bones: Array = BREATHE_RISE_BONES
var breathe_shoulder_bones: Array = BREATHE_SHOULDER_BONES

var breathe_spine_deg := 0.6     # amount=1 时 DEF 链每根胸段骨的后仰角（度，三根合计 1.8°）
var breathe_fk_spine_deg := 0.9  # amount=1 时 FK 链每根胸段骨的后仰角（度，两根合计同为 1.8°，颈水平两链对齐）
var breathe_shoulder_deg := 2.0  # amount=1 时肩骨上耸角（度）
var breathe_rise_m := 0.004      # amount=1 时胸口上浮量（米，骨架原生单位，随模型缩放）

var _shrug_sign_cache: Dictionary = {}   # 肩骨名 -> ±1（绕模型 +Z 上耸的旋转符号）

## 设置呼吸程度（0=呼气末，1=吸气末），相对 rest 的绝对设置，可每帧驱动。
## 吸气 = 胸口上浮（双链胸基骨沿模型 +Y 平移，头颈/手臂/胸整体起伏）
## + 胸段后仰（DEF 皮肤链与 FK 控制链同步挺胸，颈水平累计角一致不脱节）
## + 双肩微耸；呼气自然回落。裙/外套挂在更低的 spine_fk.001 链上不受影响。
## 与注视（头颈骨在 spine_fk.003/DEF-spine.003 之上，全局旋转写入自动吸收
## 父骨变化）、眨眼/表情（形态键）互不冲突；动作流激活时由
## character_controller 停用本调用（motion 每帧绝对写 DEF 脊柱/肩骨）。
## weight < 1 时从骨骼当前姿势向目标插值——接管动作残留姿势时平滑淡入。
func set_breath(amount: float, weight := 1.0) -> void:
	if skeleton == null or not is_instance_valid(skeleton):
		return
	amount = clampf(amount, 0.0, 1.0)
	var w := clampf(weight, 0.0, 1.0)
	# 1) 胸口上浮：前视角最直观的呼吸起伏
	for bn in breathe_rise_bones:
		_set_bone_rest_offset(bn, _model_up_local(bn) * (breathe_rise_m * amount), w)
	# 2) 胸段后仰（挺胸）：绕模型 X 轴负角 = 后仰，正角 = 前俯
	for bn in breathe_spine_bones:
		set_bone_rotation(bn, _model_axis_delta(bn,
			Vector3(1, 0, 0), -breathe_spine_deg * amount), w)
	for bn in breathe_fk_spine_bones:
		set_bone_rotation(bn, _model_axis_delta(bn,
			Vector3(1, 0, 0), -breathe_fk_spine_deg * amount), w)
	# 3) 双肩微耸
	for bn in breathe_shoulder_bones:
		set_bone_rotation(bn, _model_axis_delta(bn,
			Vector3(0, 0, 1), breathe_shoulder_deg * amount * _shrug_sign(bn)), w)

## 把呼吸骨全部复位到 rest（character_controller 本地停用呼吸且无动作时用）。
func reset_breath() -> void:
	for bn in breathe_spine_bones + breathe_fk_spine_bones \
			+ breathe_shoulder_bones + breathe_rise_bones:
		reset_bone(bn)

## 动作流接管瞬间复位"呼吸独占骨"：FK 胸段/ORG 肩 motion 不写（残留会让动作
## 期间身体微歪），旋转位移都归 rest；双链胸基只复位平移——motion 不写骨位移，
## 但 DEF-spine.002 的旋转 motion 本帧刚写过，reset_bone 会连旋转一起抹掉。
func reset_breath_exclusive() -> void:
	for bn in breathe_fk_spine_bones + breathe_shoulder_bones:
		reset_bone(bn)
	for bn in breathe_rise_bones:
		var idx := bone_idx(bn)
		if idx >= 0:
			skeleton.set_bone_pose_position(idx, skeleton.get_bone_rest(idx).origin)

## 把 bone 的位移设为 rest 位置 + offset（weight 从当前值插值，语义同 set_bone_rotation）。
func _set_bone_rest_offset(bone_name: String, offset: Vector3, weight: float) -> void:
	var idx := bone_idx(bone_name)
	if idx < 0:
		return
	var target: Vector3 = skeleton.get_bone_rest(idx).origin + offset
	if weight >= 1.0:
		skeleton.set_bone_pose_position(idx, target)
	else:
		skeleton.set_bone_pose_position(idx,
			skeleton.get_bone_pose_position(idx).lerp(target, weight))

## 模型空间 +Y 在 bone 父骨 rest 空间中的方向（骨平移偏移的方向换算）。
func _model_up_local(bone_name: String) -> Vector3:
	var idx := bone_idx(bone_name)
	if idx < 0:
		return Vector3.UP
	var p := skeleton.get_bone_parent(idx)
	if p < 0:
		return Vector3.UP
	return (skeleton.get_bone_global_rest(p).basis.inverse() * Vector3.UP).normalized()

## 模型空间绕 axis 转 angle_deg 的旋转，换算成该骨 rest 局部空间的等价旋转
## （可直接喂 set_bone_rotation）。父骨处于 rest 时精确成立；呼吸这类小角
## 分布式写入时，链上各骨的旋转近似按角度叠加（正是想要的分段弯）。
func _model_axis_delta(bone_name: String, axis: Vector3, angle_deg: float) -> Quaternion:
	var idx := bone_idx(bone_name)
	if idx < 0 or is_zero_approx(angle_deg):
		return Quaternion.IDENTITY
	var q := Quaternion(axis.normalized(), deg_to_rad(angle_deg))
	var rest_g: Quaternion = _rest_global_rot[idx]
	return (rest_g.inverse() * q * rest_g).normalized()

## 肩骨上耸符号：rest 位置 x 靠模型 +X 侧的肩绕 +Z 正转抬升，另一侧反号。
## 用双肩 rest 位置现场推断，与 .L/.R 命名约定、导出镜像解耦（耸反方向很显眼）。
func _shrug_sign(bone_name: String) -> float:
	if _shrug_sign_cache.is_empty():
		var x0_idx := bone_idx(breathe_shoulder_bones[0])
		var x1_idx := bone_idx(breathe_shoulder_bones[1])
		var x0 := skeleton.get_bone_global_rest(x0_idx).origin.x if x0_idx >= 0 else -1.0
		var x1 := skeleton.get_bone_global_rest(x1_idx).origin.x if x1_idx >= 0 else 1.0
		var s0 := 1.0 if x0 >= x1 else -1.0
		_shrug_sign_cache[breathe_shoulder_bones[0]] = s0
		_shrug_sign_cache[breathe_shoulder_bones[1]] = -s0
	return _shrug_sign_cache.get(bone_name, 1.0)


# ---------------------------------------------------------------- 手指 ----

## 弯曲/伸直一只手的全部手指。amount: 0=伸直，1=握拳。
func set_finger_curl(side: String, amount: float) -> void:
	for finger in FINGERS:
		set_finger_curl_individual(side, finger, amount)


## 弯曲单根手指（finger 为 "f_index"/"f_middle"/"f_ring"/"f_pinky"/"thumb"）。
func set_finger_curl_individual(side: String, finger: String, amount: float) -> void:
	var mult := 1.0
	match finger:
		"thumb":
			mult = 0.6
		"f_pinky":
			mult = 0.9
	for seg in [1, 2, 3]:
		var bn := "DEF-%s.%02d.%s" % [finger, seg, side]
		var seg_amount := amount * mult * (1.0 if seg == 1 else (1.15 if seg == 2 else 0.8))
		var idx := bone_idx(bn)
		if idx < 0:
			continue
		var rest: Quaternion = _rest_local[idx]
		var target := rest * Quaternion(finger_curl_axis.normalized(), deg_to_rad(70.0) * seg_amount)
		skeleton.set_bone_pose_rotation(idx, target)


# ---------------------------------------------------------------- 实用姿势 ----

## A/T 姿势：手臂沿身体两侧水平张开（amount=1 为标准 T-pose）。
func set_tpose(amount := 1.0) -> void:
	for side in [SIDE_L, SIDE_R]:
		# 先把手臂从自然下垂转到水平：绕模型前后轴旋转
		var axis := Vector3(0, 0, 1) if side == SIDE_L else Vector3(0, 0, -1)
		rotate_bone_model_deg("upper_arm." + side, axis, 75.0 * amount)
		set_finger_curl(side, 0.15)


## 自然站姿（手臂微垂、微弯）。
func set_idle_pose() -> void:
	reset_pose()
	for side in [SIDE_L, SIDE_R]:
		var inward := Vector3(0, 0, -1) if side == SIDE_L else Vector3(0, 0, 1)
		rotate_bone_model_deg("upper_arm." + side, inward, 8.0)   # 手臂略贴近身体
		rotate_bone_deg("forearm." + side, Vector3(0, 0, 1), 12.0)  # 肘部微弯
		set_finger_curl(side, 0.25)


# ---------------------------------------------------------------- 内部 ----

## 把某根骨骼的“模型空间全局朝向”直接设为指定值（父骨骼按当前姿势换算局部）。
func _set_bone_global_rotation(idx: int, target_global: Quaternion) -> void:
	var parent := skeleton.get_bone_parent(idx)
	var parent_global := Quaternion.IDENTITY
	if parent >= 0:
		parent_global = skeleton.get_bone_global_pose(parent).basis.get_rotation_quaternion()
	skeleton.set_bone_pose_rotation(idx, (parent_global.inverse() * target_global).normalized())


## 把某根骨骼的“模型空间全局变换”（旋转+位移）直接设为指定值。
func _set_bone_global_transform(idx: int, xf: Transform3D) -> void:
	var parent := skeleton.get_bone_parent(idx)
	var pg := Transform3D()
	if parent >= 0:
		pg = skeleton.get_bone_global_pose(parent)
	var local := pg.inverse() * xf
	skeleton.set_bone_pose_position(idx, local.origin)
	skeleton.set_bone_pose_rotation(idx, local.basis.get_rotation_quaternion())


## 把“模型空间目标朝向”写进某根骨骼（与当前姿势按 w 混合）。
func _apply_model_rotation(idx: int, target_model_rot: Quaternion, w: float) -> void:
	var p := skeleton.get_bone_parent(idx)
	var pg := Quaternion.IDENTITY
	if p >= 0:
		pg = skeleton.get_bone_global_pose(p).basis.get_rotation_quaternion()
	var target_local := (pg.inverse() * target_model_rot).normalized()
	var cur := skeleton.get_bone_pose_rotation(idx)
	skeleton.set_bone_pose_rotation(idx, cur.slerp(target_local, clampf(w, 0.0, 1.0)).normalized())


## 打印全部骨骼名（调试用）。
func print_bones() -> void:
	for i in skeleton.get_bone_count():
		print(i, ": ", skeleton.get_bone_name(i))
