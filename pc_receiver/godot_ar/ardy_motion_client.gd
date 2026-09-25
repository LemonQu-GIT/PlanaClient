class_name ArdyMotionClient
extends RefCounted
## ARDY 实时动作流客户端（配套 Python 端 ardy_api_server.py，教程 E:\ardy\TUTORIAL.md §6/§8-B）。
##
## 数据流：Python 每个自回归窗推来 40 帧（27 关节全局四元数 + 根位移，米制、Y 上、
## 面朝 +Z）→ 本类缓冲、按渲染帧率插值 → 用第六章重定向公式换算成 DEF-* 骨的
## 局部旋转并逐帧写入 Skeleton3D。不需要 IK / 约束；表情、眨眼、弹簧骨各系统照常叠加。
##
## 重定向公式（cskel27 的 rest 全局旋转全为单位阵，故每骨只需一个常量偏移）：
##   G_T(b) = G_S(b) · R_T(b)              # 目标全局旋转 = 源全局 × Godot rest 全局
##   pose(b) = anchor⁻¹ · G_T(b)           # anchor = 父骨当前帧全局（父已映射）
##                                          #        或 Godot 父骨 rest 全局（父未映射）
## 数学性质：rest 时（G_S=单位阵）pose 精确等于 Godot rest 局部旋转，因此只要
## 停止写入骨骼就自然回到 rest；父链上的未映射骨（ORG-* 等）保持 rest 即可。
##
## 根位移（root_positions）作用于 model_stage 的 MotionAnchor 节点（整体平移模型，
## 骨盆/裙骨等所有子树一起动）。旧实现只平移 DEF-spine/DEF-thigh 三根链顶骨，
## 而 DEF-pelvis.L/R 和 スカート* 链挂在 ORG-spine/tweak_spine 子树下不在其内，
## 导致"衣服留在原地、躯干漂移"的骨架撕裂。默认锁定水平位移（原地动作），
## 只保留蹲起/跳跃的 Y 升降：自回归生成的根轨迹会无界漂移（越走越远），
## 对 AR 桌面陪伴角色不适用。偏航已包含在各骨全局旋转内自动生效。
##
## 用法（receiver.gd 已接入）：
##   var c := ArdyMotionClient.new()
##   c.setup(model_stage.skeleton, model_stage)
##   c.on_frames(message)          # /control 收到 type="set_motion_frames" 时
##   c.on_stop()                   # 收到 type="motion_stop" 时
##   c.process_motion(delta)       # 每帧调用（在 character_controller 之前）
##   c.active                      # true 时建议停用 look_at（头颈骨被动作接管）

# cskel27 源骨名 → 本模型 DEF 蒙皮骨（教程 §6.2 映射表）。
# Neck/Head 与 spine.004/005 的对应需按实际模型目检校准（打印 rest 高度即可判断）。
const BONE_MAP := {
	"Spine": "DEF-spine",
	"Spine1": "DEF-spine.001",
	"Spine2": "DEF-spine.002",
	"Spine3": "DEF-spine.003",
	"Neck": "DEF-spine.004",
	"Head": "DEF-spine.005",
	"LeftShoulder": "DEF-shoulder.L", "RightShoulder": "DEF-shoulder.R",
	"LeftArm": "DEF-upper_arm.L", "RightArm": "DEF-upper_arm.R",
	"LeftForeArm": "DEF-forearm.L", "RightForeArm": "DEF-forearm.R",
	"LeftHand": "DEF-hand.L", "RightHand": "DEF-hand.R",
	"LeftUpLeg": "DEF-thigh.L", "RightUpLeg": "DEF-thigh.R",
	"LeftLeg": "DEF-shin.L", "RightLeg": "DEF-shin.R",
	"LeftFoot": "DEF-foot.L", "RightFoot": "DEF-foot.R",
	"LeftToeBase": "DEF-toe.L", "RightToeBase": "DEF-toe.R",
}

# 原地动作开关：true 锁定根位移的 XZ（角色不会走离锚点，只保留 Y 升降），
# false 时根位移整体平移模型（角色会在自己的朝向方向上走动）。
const LOCK_ROOT_XZ := true

# cskel27 固定骨序（ardy/skeleton/definitions.py::CoreSkeleton27）。
# Python 端按此顺序展开四元数数组；首个 motion 消息会带 names 字段做一致性校验。
const SOURCE_NAMES := [
	"Hips", "Spine", "Spine1", "Spine2", "Spine3", "Neck", "Head",
	"RightShoulder", "RightArm", "RightForeArm", "RightHand", "RightHandEnd",
	"RightHandThumb1", "LeftShoulder", "LeftArm", "LeftForeArm", "LeftHand",
	"LeftHandEnd", "LeftHandThumb1", "RightUpLeg", "RightLeg", "RightFoot",
	"RightToeBase", "LeftUpLeg", "LeftLeg", "LeftFoot", "LeftToeBase",
]

const ARDY_HUMAN_HEIGHT := 1.68   # cskel27 T-pose 总身高（米），根位移比例基准
const PREROLL_FRAMES := 4.0       # 首帧到达后预滚的帧数，吸收网络/生成抖动
const MAX_BUFFER_FRAMES := 240    # 缓冲上限（超过按丢帧处理）
const STALL_TIMEOUT_SEC := 1.0    # 缓冲耗尽超过该时长视为停流（active=false，恢复注视）

var skeleton: Skeleton3D
var active := false               # 缓冲里有动作在播（true 时建议停用头部注视）

var _model_stage                  # model_stage.gd 实例（写 motion_offset 根位移）
var _fps := 20.0
var _playhead := -1.0             # 单位：帧（float）
var _frames: Array = []           # [{t:int, pos:Vector3, rots:Array[Quaternion]×27}]
var _motion_id := -1
var _root_origin := Vector3.ZERO
var _stall_t := 0.0

# --- setup 时缓存的常量（骨名 -> 数据都用 Godot 骨骼索引做键） ---
var _src_of_gidx := {}            # 映射骨 g_idx -> 源骨索引
var _rest_global_q := {}          # g_idx -> rest 全局旋转（Quaternion，含未映射父骨）
var _parent_of := {}              # g_idx -> 父骨 g_idx（-1 = 无）
var _apply_order: Array = []      # 映射骨按骨骼深度升序（父先于子写入）
var _warned_names := false


func setup(sk: Skeleton3D, model_stage) -> void:
	skeleton = sk
	_model_stage = model_stage
	if skeleton == null or not is_instance_valid(skeleton):
		push_error("ArdyMotionClient: Skeleton3D 为空")
		return
	var src_idx := {}
	for i in SOURCE_NAMES.size():
		src_idx[SOURCE_NAMES[i]] = i

	var depth_of := {}
	for i in skeleton.get_bone_count():
		var d := 0
		var p := skeleton.get_bone_parent(i)
		while p >= 0:
			d += 1
			p = skeleton.get_bone_parent(p)
		depth_of[i] = d
		_rest_global_q[i] = skeleton.get_bone_global_rest(i).basis.get_rotation_quaternion()
		_parent_of[i] = skeleton.get_bone_parent(i)

	for src_name in BONE_MAP:
		var g_idx := skeleton.find_bone(BONE_MAP[src_name])
		if g_idx < 0:
			push_warning("ArdyMotionClient: 找不到骨骼 %s，跳过" % BONE_MAP[src_name])
			continue
		_src_of_gidx[g_idx] = src_idx[src_name]
		_apply_order.append(g_idx)
	_apply_order.sort_custom(func(a, b): return depth_of[a] < depth_of[b])
	print("ArdyMotionClient: 就绪，映射 %d/%d 骨"
		% [_apply_order.size(), BONE_MAP.size()])


# ---------------------------------------------------------------- 消息入口 ----

func on_frames(message: Dictionary) -> void:
	if skeleton == null:
		return
	_fps = float(message.get("fps", 20.0))
	var mid := int(message.get("motion_id", 0))
	var names: Array = message.get("names", [])
	if not _warned_names and not names.is_empty():
		_warned_names = true
		if names.size() != SOURCE_NAMES.size() or names != SOURCE_NAMES:
			push_warning("ArdyMotionClient: 源骨序与 Godot 端 SOURCE_NAMES 不一致，动作会错乱！")
	var start := int(message.get("start", 0))
	var raw_frames: Array = message.get("frames", [])
	if raw_frames.is_empty():
		return

	if mid != _motion_id:
		_motion_id = mid
		_frames.clear()
		_playhead = -1.0   # 首帧处理时重置到 start + preroll

	for rf in raw_frames:
		var q_flat: Array = rf.get("q", [])
		if q_flat.size() < SOURCE_NAMES.size() * 4:
			continue
		var rots: Array = []
		rots.resize(SOURCE_NAMES.size())
		for j in SOURCE_NAMES.size():
			var o := j * 4
			rots[j] = Quaternion(q_flat[o], q_flat[o + 1], q_flat[o + 2], q_flat[o + 3]).normalized()
		var r: Array = rf.get("root", [0.0, 0.0, 0.0])
		_frames.append({"t": int(rf.get("t", start)), "pos": Vector3(r[0], r[1], r[2]), "rots": rots})

	while _frames.size() > MAX_BUFFER_FRAMES:
		_frames.pop_front()
		if _playhead >= 0.0:
			_playhead = maxf(_playhead, float(_frames[0]["t"]))

	# 首帧 / 大断流后重同步：直接跳到新数据起点（保留预滚）
	if _playhead < 0.0 or (_frames.size() > 0 and float(_frames[0]["t"]) > _playhead + _fps * 3.0):
		_playhead = float(_frames[0]["t"]) + PREROLL_FRAMES
		_root_origin = _frames[0]["pos"]
	_stall_t = 0.0


func on_stop() -> void:
	_frames.clear()
	_motion_id = -1
	_playhead = -1.0
	active = false
	if _model_stage != null:
		_model_stage.set_motion_offset(Vector3.ZERO)   # 根位移归零（模型回锚点）
	if skeleton != null:
		for g_idx in _apply_order:
			skeleton.reset_bone_pose(g_idx)   # 停流时回 rest（硬切；后续可改渐变）


# ---------------------------------------------------------------- 每帧驱动 ----

func process_motion(delta: float) -> void:
	if skeleton == null or _frames.is_empty():
		active = false
		return
	_playhead += delta * _fps

	# 丢弃已播完的帧（保留 frames[0] 作为插值下界）
	while _frames.size() >= 2 and float(_frames[1]["t"]) <= _playhead:
		_frames.pop_front()
	# 缓冲耗尽：保持最后一帧姿势；持续耗尽则视为停流（让 look_at 接管头部）
	if _frames.size() == 1 and float(_frames[0]["t"]) < _playhead - 1.0:
		_stall_t += delta
		if _stall_t > STALL_TIMEOUT_SEC:
			active = false
			return
	elif _frames.size() > 1:
		_stall_t = 0.0

	var f0: Dictionary = _frames[0]
	var f1: Dictionary = _frames[_frames.size() - 1] if _frames.size() == 1 else _frames[1]
	var span := float(int(f1["t"]) - int(f0["t"]))
	var alpha := clampf((_playhead - float(f0["t"])) / maxf(span, 1.0), 0.0, 1.0) \
		if _frames.size() >= 2 else 0.0

	# 插值源姿态（源全局四元数 + 根位移），再逐骨重定向写入
	var root_pos: Vector3 = f0["pos"].lerp(f1["pos"], alpha)
	var gT_parent_mapped := {}   # 本帧已算出的映射骨全局旋转（供子骨当锚点）

	# 根位移：整体作用于模型节点级 MotionAnchor（世界米 = ARDY 米 × 身高比例）。
	# anchor 在缩放过的 imported_scene 之外，不能用骨骼局部的 scale 换算。
	var world_factor: float = _model_stage.TARGET_MODEL_HEIGHT / ARDY_HUMAN_HEIGHT \
		if _model_stage != null else 1.0
	var root_delta: Vector3 = (root_pos - _root_origin) * world_factor
	if LOCK_ROOT_XZ:
		root_delta = Vector3(0.0, root_delta.y, 0.0)   # 原地动作：只保留蹲起/跳跃的升降
	if _model_stage != null:
		_model_stage.set_motion_offset(root_delta)

	for g_idx in _apply_order:
		var parent_g: int = _parent_of[g_idx]
		var g_source: Quaternion = f0["rots"][_src_of_gidx[g_idx]]
		if _frames.size() >= 2:
			g_source = g_source.slerp(f1["rots"][_src_of_gidx[g_idx]], alpha)
		var gT: Quaternion = (g_source * _rest_global_q[g_idx]).normalized()

		# 锚点：父骨已映射 -> 用其本帧目标全局；未映射（ORG/控制骨等）-> 保持 rest
		var anchor: Quaternion = gT_parent_mapped.get(parent_g,
			_rest_global_q.get(parent_g, Quaternion.IDENTITY))
		var pose: Quaternion = (anchor.inverse() * gT).normalized()
		skeleton.set_bone_pose_rotation(g_idx, pose)
		gT_parent_mapped[g_idx] = gT

	active = true
