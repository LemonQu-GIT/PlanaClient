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

# cskel27 源骨名 → 本模型目标骨（教程 §6.2 映射表；值为字符串或字符串数组）。
# Neck/Head 同时映射 DEF/ORG/MCH 三条头颈链：头 mesh 走 DEF 链，头发挂在
# MCH 链的 head(208) 下（_bones.txt：spine_fk.003→MCH-ROT-neck→neck→
# MCH-ROT-head→head→发根），三条一起动头发才跟头。
const BONE_MAP := {
	"Spine": "DEF-spine",
	"Spine1": "DEF-spine.001",
	"Spine2": "DEF-spine.002",
	"Spine3": "DEF-spine.003",
	"Neck": ["DEF-spine.004", "ORG-spine.004", "MCH-ROT-neck"],
	"Head": ["DEF-spine.005", "ORG-spine.005", "MCH-ROT-head"],
	"LeftShoulder": "DEF-shoulder.L", "RightShoulder": "DEF-shoulder.R",
	"LeftArm": "DEF-upper_arm.L", "RightArm": "DEF-upper_arm.R",
	"LeftForeArm": "DEF-forearm.L", "RightForeArm": "DEF-forearm.R",
	"LeftHand": "DEF-hand.L", "RightHand": "DEF-hand.R",
	"LeftUpLeg": "DEF-thigh.L", "RightUpLeg": "DEF-thigh.R",
	"LeftLeg": "DEF-shin.L", "RightLeg": "DEF-shin.R",
	"LeftFoot": "DEF-foot.L", "RightFoot": "DEF-foot.R",
	"LeftToeBase": "DEF-toe.L", "RightToeBase": "DEF-toe.R",
}

# 头颈骨的归属切换：look_at 开启时注视系统每帧后写覆盖这些骨（动作写入被
# 覆盖，等效于不写），关闭时动作的头颈旋转生效（头发经 MCH 链跟随）。
# 由 set_head_look() 切换；默认 false = 动作驱动头颈（配合暂停注视）。
const HEAD_BONES := ["Neck", "Head"]

# 附属映射目标（让"挂在不同骨架分支上的东西"跟着躯干一起动，_dump_clothes_
# hierarchy.gd 实测层级）：物理裙/臀链挂 ORG-spine、裙子挂 tweak_spine.001、
# 手臂/胸饰锚点挂 ORG-spine.003——都不在 DEF 脊柱链上，不驱动就保持静止。
# 这些骨与 DEF 脊柱平行，公式对任意 rest 框架成立，锚点路径机制自动适配。
const EXTRA_TARGETS := {
	"Hips": ["ORG-spine"],            # 骨盆旋转（含身体偏航）→ 大腿/臀/裙物理输入
	"Spine": ["tweak_spine.001"],     # 腰段 → 裙子挂点跟随
	"Spine3": ["ORG-spine.003"],      # 胸段 → 手臂/胸饰锚点跟随
}

# 根运动开关：false = 完整应用根位移（走路会真的走动；配合腿部 IK 脚步精确落位）。
# true = 锁 XZ 只留升降（AR 桌宠不想让它走远时用）——注意锁住后走路动画会原地踏步。
const LOCK_ROOT_XZ := false

# T-pose 补偿（翅膀手/外八修复）：源骨架 cskel27 的 rest 是标准 T-pose，本模型
# rest 是 A-pose 且脚/小臂方向也有差异（_audit_retarget.gd 实测：upper_arm 差 41.9°、
# 小臂段差 41°、脚段差 15°）。第六章公式的"世界增量传递"只在两边 rest 段方向一致时
# 精确——不一致处会出现恒定的姿势偏移。补偿：给差异大的链乘一个最短弧旋转
# R_swing（模型 rest 段方向 -> cskel27 T-pose 段方向，由 rest 位置自动算出）：
#   G_T(b) = G_S(b) · R_swing · R_T(b)
# 覆盖臂链（upper_arm/forearm/hand，差 41°）与脚链（foot/toe，差 15°）；
# 脊柱方向差异是骨骼分段不同所致、增量小，不补偿。
# 注意：四元数乘法在 Godot 里的复合顺序与矩阵直觉相反，所有复合一律用 Basis。
const TPOSE_FIX := true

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

# npz 播放期间的头部注视目标（世界系）：头部不直接用 npz 旋转重定向（DEF/MCH
# 头链实测大角度错位），而是把 npz 的头部朝向换算成：
#   npz_head_rot_delta —— 头部旋转增量（写死限位=头相对胸总角 75°），由
#                         character_controller 用 look_with_rotation 施加
#                         （look_at 同款三骨写入 + 眼球追踪）；
#   npz_look_target    —— 世界系目标点（眼球追踪用）。
# 关键：增量以"胸的世界旋转"为载体——弯腰时头跟着身体一起低（头胸夹角始终
# 在颈椎范围内），否则世界系包络会把头钉在原地、撕扯脸部蒙皮（实测撕裂根因）。
# npz_look_active 仅在循环回放且有帧时为 true。
var npz_look_target := Vector3.ZERO
var npz_head_rot_delta := Quaternion.IDENTITY
var npz_look_active := false
const NPZ_HEAD_REL_LIMIT_DEG := 75.0   # 头相对胸总角限位（写死，对齐旧头部限位）

var _model_stage                  # model_stage.gd 实例（写 motion_offset 根位移）
var _fps := 20.0
var _playhead := -1.0             # 单位：帧（float）
var _frames: Array = []           # [{t:int, pos:Vector3, rots:Array[Quaternion]×27}]
var _motion_id := -1
var _root_origin := Vector3.ZERO
var _stall_t := 0.0
var _loop_mode := false           # npz 调试回放：循环播放，忽略实时流消息
var _cursor := 0                  # 插值区间起点索引（f0 = _frames[_cursor]）
var _feet_origin := [Vector3.ZERO, Vector3.ZERO]   # 脚踝轨迹原点（[左,右]，ardy 米）

# 腿部两骨 IK：把脚踝精确踩到 ardy 轨迹上（旋转传递只能保证段方向，骨长比例
# 不同的两副骨架做不到脚贴地）。setup 时预计算，process_motion 末尾覆盖腿骨姿势。
var _leg_ik := {}                 # "L"/"R" -> 求解所需常量字典
var _gT_frame := {}               # 本帧各映射骨全局旋转 Basis（锚点与 IK 查询用）
var _look_driven := {}            # 头颈骨 g_idx -> true（注视系统所有物）
var _look_owns_head := false      # true = 注视接管头颈（动作跳过）；false = 动作驱动
var _fwd_rest_skel := Vector3(0, 0, 1)   # 模型 rest 脸朝向（骨架空间，setup 时算）
var _src_head_idx := 6            # 源 Head 在 SOURCE_NAMES 里的索引

# 头部限位（穿模防护）：对齐 look_at 的安全包络（max_yaw 60 / pitch_up 55 /
# pitch_down 45），对"头相对胸口"的旋转增量做欧拉限位——舞蹈甩头超出颈椎
# 自然范围的部分被削掉。相对 rest 头姿计增量，rest 姿势下零修正。
const HEAD_YAW_LIMIT_DEG := 60.0
const HEAD_PITCH_UP_DEG := 55.0
const HEAD_PITCH_DOWN_DEG := 45.0
const HEAD_ROLL_LIMIT_DEG := 30.0
const HEAD_TOTAL_LIMIT_DEG := 75.0   # 总摆角上限（对角方向也兜住）
var head_clamp_enabled := true
var _chest_idx := -1              # 胸段参考骨（DEF-spine.003）
var _head_probe_idx := -1         # 头部限位探针（DEF-spine.005）
var _head_rel_rest := {}          # 头颈目标骨 g_idx -> 相对胸口的 rest 旋转（Basis）

## 切换头颈骨归属：true = look_at 相机注视接管；false = 动作的头颈旋转生效
## （头发经 MCH 链跟随）。配 receiver 的 "set_head_look" 命令。
func set_head_look(enabled: bool) -> void:
	_look_owns_head = enabled

# --- setup 时缓存的常量（骨名 -> 数据都用 Godot 骨骼索引做键） ---
var _src_of_gidx := {}            # 映射骨 g_idx -> 源骨索引
var _rest_global_basis := {}      # g_idx -> rest 全局旋转（Basis，含未映射父骨）
var _rest_local_basis := {}       # g_idx -> rest 局部旋转（Basis）
var _anchor_ancestor := {}        # 映射骨 g_idx -> 最近映射祖先 g_idx（-1 = 无）
var _anchor_path := {}            # 映射骨 g_idx -> 祖先到父骨的 rest 局部旋转积（Basis）
var _parent_of := {}              # g_idx -> 父骨 g_idx（-1 = 无）
var _apply_order: Array = []      # 映射骨按骨骼深度升序（父先于子写入）
var _tpose_fix := {}              # T-pose 补偿（A-pose 模型）：g_idx -> R_swing 四元数
var _warned_names := false
var _primary_of_src: Array = []   # src 索引 -> 主目标骨 g_idx（BONE_MAP 值第一个；无则 -1）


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
		_rest_global_basis[i] = skeleton.get_bone_global_rest(i).basis
		_rest_local_basis[i] = skeleton.get_bone_rest(i).basis
		_parent_of[i] = skeleton.get_bone_parent(i)

	for src_name in BONE_MAP:
		var tlist: Array = BONE_MAP[src_name] if BONE_MAP[src_name] is Array \
			else [BONE_MAP[src_name]]
		for tname in tlist:
			var g_idx := skeleton.find_bone(tname)
			if g_idx < 0:
				push_warning("ArdyMotionClient: 找不到骨骼 %s，跳过" % tname)
				continue
			_src_of_gidx[g_idx] = src_idx[src_name]
			_apply_order.append(g_idx)
			if src_name in HEAD_BONES:
				_look_driven[g_idx] = true   # 注视系统所有物（set_head_look 切换归属）
	# 附属目标（衣服/骨盆/手臂锚点链，见 EXTRA_TARGETS 注释）
	for src_name in EXTRA_TARGETS:
		for target in EXTRA_TARGETS[src_name]:
			var g_idx := skeleton.find_bone(target)
			if g_idx < 0 or _src_of_gidx.has(g_idx):
				continue
			_src_of_gidx[g_idx] = src_idx[src_name]
			_apply_order.append(g_idx)
	_apply_order.sort_custom(func(a, b): return depth_of[a] < depth_of[b])

	# 锚点路径预计算：映射骨的父骨可能是"未映射的中间骨"（Rigify 的 .001 变体，
	# 它们是已映射骨的子骨、会跟着动画动，不能当作 rest 锚点）。对每根映射骨，
	# 向上找到最近的映射祖先 m，记录沿途的 rest 局部旋转积 P，则未映射父骨 p 的
	# 本帧全局旋转 = G(m) · P（G(m) 为该祖先本帧目标全局；无映射祖先时 G=单位阵，
	# 退化为 p 的 rest 全局——即旧逻辑，仅对链顶正确）。
	for g_idx in _apply_order:
		var path := Basis.IDENTITY
		var cur: int = _parent_of[g_idx]
		var anc := -1
		while cur >= 0:
			if _src_of_gidx.has(cur):
				anc = cur
				break
			path = _rest_local_basis[cur] * path
			cur = _parent_of[cur]
		_anchor_ancestor[g_idx] = anc
		_anchor_path[g_idx] = path

	# 头部限位基准：胸段参考骨 + 探针（DEF 头骨）+ 各头颈目标骨相对胸口的 rest 旋转
	_chest_idx = skeleton.find_bone(BONE_MAP["Spine3"])
	_head_probe_idx = skeleton.find_bone(BONE_MAP["Head"][0] if BONE_MAP["Head"] is Array \
		else BONE_MAP["Head"])
	if _chest_idx >= 0:
		for src_name in HEAD_BONES:
			var tlist: Array = BONE_MAP[src_name] if BONE_MAP[src_name] is Array \
				else [BONE_MAP[src_name]]
			for tname in tlist:
				var gi := skeleton.find_bone(tname)
				if gi >= 0:
					_head_rel_rest[gi] = _rest_global_basis[_chest_idx].inverse() \
						* _rest_global_basis[gi]

	if TPOSE_FIX:
		# 逐骨 rest 段方向对齐 cskel27 T-pose（方向取自 joints.p 实测值）。
		# 每根骨用"自己那段"的 rest 方向做最短弧 swing，段方向即可逐段精确复现；
		# 叶子骨（toe）沿用其父段的 swing。脊柱不做（分段差异大、增量小，避免扭转）。
		for s in [[1.0, "L"], [-1.0, "R"]]:
			var sx: float = s[0]
			var sd: String = s[1]
			_add_tpose_fix_bone("DEF-upper_arm." + sd, "DEF-upper_arm." + sd,
				"DEF-forearm." + sd, Vector3(sx, 0, 0))
			_add_tpose_fix_bone("DEF-forearm." + sd, "DEF-forearm." + sd,
				"DEF-hand." + sd, Vector3(sx, 0, 0))
			_add_tpose_fix_bone("DEF-hand." + sd, "DEF-hand." + sd,
				"DEF-palm.01." + sd, Vector3(sx, 0, 0))
			_add_tpose_fix_bone("DEF-thigh." + sd, "DEF-thigh." + sd,
				"DEF-shin." + sd, Vector3(0, -1, 0))
			_add_tpose_fix_bone("DEF-shin." + sd, "DEF-shin." + sd,
				"DEF-foot." + sd, Vector3(0, -1, 0))
			_add_tpose_fix_bone("DEF-foot." + sd, "DEF-foot." + sd,
				"DEF-toe." + sd, Vector3(0, -0.342, 0.94))
			_add_tpose_fix_bone("DEF-toe." + sd, "DEF-foot." + sd,
				"DEF-toe." + sd, Vector3(0, -0.342, 0.94))
		if _tpose_fix.is_empty():
			push_warning("ArdyMotionClient: T-pose 补偿未生效（找不到链骨）")

	# 腿部两骨 IK 常量（把脚踝精确踩到 ardy 轨迹上；旋转传递只保证段方向，
	# 两副骨架骨长比例不同，脚贴地/迈步必须靠位置级 IK）
	for side in ["L", "R"]:
		var th := skeleton.find_bone("DEF-thigh." + side)
		var sh := skeleton.find_bone("DEF-shin." + side)
		var fo := skeleton.find_bone("DEF-foot." + side)
		if th < 0 or sh < 0 or fo < 0:
			continue
		var h: Vector3 = skeleton.get_bone_global_rest(th).origin
		var k: Vector3 = skeleton.get_bone_global_rest(sh).origin
		var a: Vector3 = skeleton.get_bone_global_rest(fo).origin
		var ab := a - h
		var t := clampf((k - h).dot(ab) / ab.dot(ab), 0.0, 1.0)
		_leg_ik[side] = {
			"thigh": th, "shin": sh, "foot": fo,
			"l1": h.distance_to(k), "l2": k.distance_to(a),
			"pole": (k - (h + ab * t)).normalized(),      # 膝盖凸出方向（rest 世界系）
			"a_rest_thigh": (k - h).normalized(),          # 大腿段 rest 世界方向
			"a_rest_shin": (a - k).normalized(),           # 小腿段 rest 世界方向
			"rest_ankle": a,                               # rest 踝位置（骨架系）
		}
	# 主目标骨表（姿势编辑器导出/同步用，见 export_source_rotations 的公式注释）
	_primary_of_src.resize(SOURCE_NAMES.size())
	_primary_of_src.fill(-1)
	for src_name in BONE_MAP:
		var tlist: Array = BONE_MAP[src_name] if BONE_MAP[src_name] is Array \
			else [BONE_MAP[src_name]]
		var prim := skeleton.find_bone(tlist[0])
		if prim >= 0:
			_primary_of_src[src_idx[src_name]] = prim

	# 模型 rest 脸朝向（骨架空间）：npz 头部朝向换算注视目标时的基准向量。
	# 与 mmd_bone_api.HEAD_FORWARD_AXIS 同源（MCH-ROT-neck 局部 (0,-1,0)）；
	# 没有该骨（假骨架/异构 rig）退化用 DEF 头骨局部 +Z，再退 (0,0,1)。
	_src_head_idx = SOURCE_NAMES.find("Head")
	var mch_neck := skeleton.find_bone("MCH-ROT-neck")
	if mch_neck >= 0:
		_fwd_rest_skel = (_rest_global_basis[mch_neck] * Vector3(0, -1, 0)).normalized()
	else:
		var head_def := skeleton.find_bone("DEF-spine.005")
		if head_def >= 0:
			_fwd_rest_skel = (_rest_global_basis[head_def] * Vector3(0, 0, 1)).normalized()

	print("ArdyMotionClient: 就绪，映射 %d/%d 骨，T-pose 补偿 %d 骨，腿 IK %d 条"
		% [_apply_order.size(), BONE_MAP.size(), _tpose_fix.size(), _leg_ik.size()])


## 把 probe_parent->probe_child 的 rest 段方向旋到 target_dir（最短弧），
## swing 只给 bone_name 这一根骨。自带方向自检（防四元数约定翻车）。
func _add_tpose_fix_bone(bone_name: String, probe_parent: String, probe_child: String, target_dir: Vector3) -> void:
	var gb := skeleton.find_bone(bone_name)
	var gp := skeleton.find_bone(probe_parent)
	var gc := skeleton.find_bone(probe_child)
	if gb < 0 or gp < 0 or gc < 0:
		return
	var rest_dir: Vector3 = skeleton.get_bone_global_rest(gc).origin \
		- skeleton.get_bone_global_rest(gp).origin
	if rest_dir.length() < 1e-6:
		return
	rest_dir = rest_dir.normalized()
	var swing := _aligned_swing(rest_dir, target_dir)
	if (Basis(swing) * rest_dir).distance_to(target_dir.normalized()) > 1e-3:
		push_warning("ArdyMotionClient: R_swing 方向自检失败（%s）" % bone_name)
		return
	_tpose_fix[gb] = swing


# ---------------------------------------------------------------- 消息入口 ----

func on_frames(message: Dictionary) -> void:
	if skeleton == null or _loop_mode:
		return   # npz 调试回放进行中，忽略实时流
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
		_cursor = 0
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
		var feet_v = null   # 无脚踝数据（旧流/测试帧）时为 null，IK 跳过
		var feet_raw: Array = rf.get("feet", [])
		if feet_raw.size() >= 2:
			var fl: Array = feet_raw[0]
			var fr: Array = feet_raw[1]
			feet_v = [Vector3(fl[0], fl[1], fl[2]), Vector3(fr[0], fr[1], fr[2])]
		_frames.append({"t": int(rf.get("t", start)), "pos": Vector3(r[0], r[1], r[2]),
			"rots": rots, "feet": feet_v})

	while _frames.size() > MAX_BUFFER_FRAMES:
		_frames.pop_front()
		if _playhead >= 0.0:
			_playhead = maxf(_playhead, float(_frames[0]["t"]))

	# 首帧 / 大断流后重同步：直接跳到新数据起点（保留预滚）
	if _playhead < 0.0 or (_frames.size() > 0 and float(_frames[0]["t"]) > _playhead + _fps * 3.0):
		_playhead = float(_frames[0]["t"]) + PREROLL_FRAMES
		_cursor = 0
		_root_origin = _frames[0]["pos"]
		if _frames[0]["feet"] != null:
			_feet_origin = [_frames[0]["feet"][0], _frames[0]["feet"][1]]
	_stall_t = 0.0


func on_stop() -> void:
	if _loop_mode:
		return   # npz 调试回放不受实时流停流影响
	_frames.clear()
	_motion_id = -1
	_playhead = -1.0
	active = false
	npz_look_active = false
	if _model_stage != null:
		_model_stage.set_motion_offset(Vector3.ZERO)   # 根位移归零（模型回锚点）
	if skeleton != null:
		for g_idx in _apply_order:
			skeleton.reset_bone_pose(g_idx)   # 停流时回 rest（硬切；后续可改渐变）


## 退出 npz 循环回放（清缓冲回 rest），恢复实时流消费（配 "stop_npz" 命令）。
func exit_npz_loop() -> void:
	_loop_mode = false
	_frames.clear()
	_cursor = 0
	_motion_id = -1
	_playhead = -1.0
	active = false
	npz_look_active = false
	if _model_stage != null:
		_model_stage.set_motion_offset(Vector3.ZERO)
	if skeleton != null:
		for g_idx in _apply_order:
			skeleton.reset_bone_pose(g_idx)


# ------------------------------------------------------- npz 调试回放 ----

## 读 generate.py 格式的 .npz（ZIP 内 .npy，无 batch 维）并循环播放。
## 走与实时流完全相同的缓冲/插值/重定向路径，用于对照 viser 排查映射问题；
## 调试期间实时流消息（set_motion_frames/motion_stop）被忽略。
func load_npz_loop(path: String) -> bool:
	var npy := _read_npz(path)
	if not npy.has("global_rot_mats") or not npy.has("root_positions"):
		push_warning("ArdyMotionClient: npz 缺 global_rot_mats/root_positions: %s" % path)
		return false
	var shape: Array = npy["global_rot_mats"]["shape"]
	if shape.size() != 4 or int(shape[1]) != SOURCE_NAMES.size():
		push_warning("ArdyMotionClient: npz 形状异常 %s（期望 [T,27,3,3]）" % str(shape))
		return false
	var n_frames := int(shape[0])
	var data: PackedFloat32Array = npy["global_rot_mats"]["data"]
	var roots: PackedFloat32Array = npy["root_positions"]["data"]
	var has_pj: bool = npy.has("posed_joints")
	var pj: PackedFloat32Array = npy["posed_joints"]["data"] if has_pj \
		else PackedFloat32Array()
	_fps = float(npy["fps"]["data"][0]) \
		if npy.has("fps") and npy["fps"]["data"].size() > 0 else 20.0

	_frames.clear()
	for f in n_frames:
		var rots: Array = []
		rots.resize(SOURCE_NAMES.size())
		for j in SOURCE_NAMES.size():
			var base := (f * SOURCE_NAMES.size() + j) * 9
			# numpy 行主序 [m00..m22] -> Godot Basis 按列轴构造 -> 四元数
			var basis := Basis(
				Vector3(data[base], data[base + 3], data[base + 6]),
				Vector3(data[base + 1], data[base + 4], data[base + 7]),
				Vector3(data[base + 2], data[base + 5], data[base + 8]))
			rots[j] = basis.get_rotation_quaternion().normalized()
		var o := f * 3
		# 脚踝世界坐标（IK 用）：posed_joints 每帧 81 个 float，[骨*3+轴]。
		# 无 posed_joints 的 npz（如姿势编辑器导出）feet=null，IK 跳过、
		# 腿走纯旋转传递——不能退化成零向量，否则 IK 会把踝钉回 rest。
		var feet = null
		if has_pj:
			var pbase := f * 81
			feet = [Vector3(pj[pbase + 75], pj[pbase + 76], pj[pbase + 77]),   # 25 LeftFoot
				Vector3(pj[pbase + 63], pj[pbase + 64], pj[pbase + 65])]       # 21 RightFoot
		_frames.append({"t": f, "pos": Vector3(roots[o], roots[o + 1], roots[o + 2]),
			"rots": rots, "feet": feet})

	_motion_id = -2
	_loop_mode = true
	_playhead = 0.0
	_root_origin = _frames[0]["pos"]
	if _frames[0]["feet"] != null:
		_feet_origin = [_frames[0]["feet"][0], _frames[0]["feet"][1]]
	_stall_t = 0.0
	print("ArdyMotionClient: npz 循环回放 %d 帧 @%.0ffps (%s)" % [n_frames, _fps, path])
	return true


func _read_npz(path: String) -> Dictionary:
	var reader := ZIPReader.new()
	if reader.open(path) != OK:
		push_warning("ArdyMotionClient: 打不开 npz %s" % path)
		return {}
	var out := {}
	for fname in reader.get_files():
		if fname.ends_with(".npy"):
			var parsed := _parse_npy(reader.read_file(fname))
			if not parsed.is_empty():
				out[fname.get_file().trim_suffix(".npy")] = parsed
	reader.close()
	return out


func _parse_npy(bytes: PackedByteArray) -> Dictionary:
	# .npy v1.0：6B magic + 主/次版本各 1B + u16 头长 + ASCII 头 dict + 数据
	if bytes.size() < 12:
		return {}
	var buf := StreamPeerBuffer.new()
	buf.data_array = bytes
	buf.big_endian = false   # numpy 数据一律小端（StreamPeer 默认即小端，显式声明）
	if bytes[0] != 0x93 or bytes[1] != 0x4E or bytes[2] != 0x55 \
			or bytes[3] != 0x4D or bytes[4] != 0x50 or bytes[5] != 0x59:
		return {}   # \x93NUMPY
	buf.seek(6)   # magic 已在原始 bytes 上校验，指针跳到版本号
	var major := buf.get_u8()
	buf.get_u8()   # 次版本
	var header_len := buf.get_u16() if major < 3 else buf.get_u32()
	var header := buf.get_string(header_len)
	var descr := _np_header_field(header, "'descr': '", "'")
	var shape_str := _np_header_field(header, "'shape': (", ")")
	var itemsize := 4
	var is_int := false
	if descr.contains("f8"):
		itemsize = 8
	elif descr.contains("b1") or descr.contains("i1") or descr.contains("u1"):
		itemsize = 1
		is_int = true
	elif descr.contains("i") or descr.contains("u"):
		is_int = true   # i4/u4/i8/u8 等（如标量 fps 存成 <i4）
	var shape: Array = []
	for part in shape_str.split(",", false):
		shape.append(int(part.strip_edges()))
	if shape.is_empty():
		shape.append(1)   # 标量（fps）
	var count := 1
	for d in shape:
		count *= int(d)
	var data := PackedFloat32Array()
	data.resize(count)
	for i in count:
		match itemsize:
			8: data[i] = buf.get_double() if not is_int else float(buf.get_64())
			4: data[i] = buf.get_float() if not is_int else float(buf.get_32())
			_: data[i] = float(buf.get_u8())
	return {"shape": shape, "data": data}


func _np_header_field(header: String, prefix: String, suffix: String) -> String:
	var begin := header.find(prefix)
	if begin < 0:
		return ""
	begin += prefix.length()
	var end := header.find(suffix, begin)
	return header.substr(begin, end - begin) if end > begin else ""


# ------------------------------------------------ 姿势编辑器（同步/导出） ----

## 编辑器姿势同步：以各 src 主目标骨（DEF-*）的当前全局旋转为准，把附属目标骨
## （ORG-*/MCH-*/EXTRA，本函数不写主目标）写成与主目标一致的全局旋转——局部
## 姿势按播放公式 pose = anchor⁻¹·G_T 反推，与 process_motion 共用同一套
## _apply_order/_anchor_* 表。前提：主目标骨已由编辑器按用户输入摆好。
func sync_from_primary_targets() -> void:
	_gT_frame.clear()
	for g_idx in _apply_order:
		var prim: int = _primary_of_src[_src_of_gidx[g_idx]]
		if prim < 0 or g_idx == prim:
			_gT_frame[g_idx] = skeleton.get_bone_global_pose(g_idx).basis
			continue
		var gT := skeleton.get_bone_global_pose(prim).basis
		var anc: int = _anchor_ancestor[g_idx]
		var anchor_basis: Basis = (_gT_frame[anc] if anc >= 0 else Basis.IDENTITY) \
			* _anchor_path[g_idx]
		skeleton.set_bone_pose_rotation(g_idx,
			(anchor_basis.inverse() * gT).get_rotation_quaternion().normalized())
		_gT_frame[g_idx] = gT


## 编辑器导出：反解各 src 的 ardy 全局旋转 R_T。播放公式为
##   G_T = R_T · R_swing · G_S   （process_motion 里的 Basis 复合，矩阵语义）
## 故反解 R_T = G_T · G_S⁻¹ · R_swing⁻¹，G_T 取主目标骨当前全局（骨架系，不含
## 节点变换）。返回按 SOURCE_NAMES 顺序的 27 个四元数；无目标的 src（Hips、
## HandEnd/Thumb1）为单位阵。
func export_source_rotations() -> Array:
	var rots: Array = []
	rots.resize(SOURCE_NAMES.size())
	for src_i in SOURCE_NAMES.size():
		var prim: int = _primary_of_src[src_i]
		if prim < 0:
			rots[src_i] = Quaternion.IDENTITY
			continue
		var rt: Basis = skeleton.get_bone_global_pose(prim).basis \
			* _rest_global_basis[prim].inverse() \
			* Basis(_tpose_fix.get(prim, Quaternion.IDENTITY)).inverse()
		rots[src_i] = rt.get_rotation_quaternion().normalized()
	return rots


# ---------------------------------------------------------------- 每帧驱动 ----

func process_motion(delta: float) -> void:
	npz_look_active = false
	if skeleton == null or _frames.is_empty():
		active = false
		return
	_playhead += delta * _fps
	if _loop_mode and _frames.size() >= 2 and _playhead > float(_frames[_frames.size() - 1]["t"]):
		_playhead = float(_frames[0]["t"])   # 循环回绕（root 原点不变，位移自然归零）
		_cursor = 0

	# 丢弃已播完的帧（流式模式限制内存；循环回放不丢帧，回绕需完整数据）
	while not _loop_mode and _frames.size() >= 2 and float(_frames[1]["t"]) <= _playhead:
		_frames.pop_front()
		_cursor = maxi(_cursor - 1, 0)
	# 缓冲耗尽：保持最后一帧姿势；持续耗尽则视为停流（让 look_at 接管头部）
	if _frames.size() == 1 and float(_frames[0]["t"]) < _playhead - 1.0:
		_stall_t += delta
		if _stall_t > STALL_TIMEOUT_SEC:
			active = false
			return
	elif _frames.size() > 1:
		_stall_t = 0.0

	# 游标推进到 playhead 所在的插值区间 [frames[_cursor], frames[_cursor+1]]
	_cursor = mini(_cursor, _frames.size() - 1)
	while _cursor > 0 and float(_frames[_cursor]["t"]) > _playhead:
		_cursor -= 1
	while _cursor < _frames.size() - 1 and float(_frames[_cursor + 1]["t"]) <= _playhead:
		_cursor += 1

	var f0: Dictionary = _frames[_cursor]
	var f1: Dictionary = _frames[mini(_cursor + 1, _frames.size() - 1)]
	var span := float(int(f1["t"]) - int(f0["t"]))
	var alpha := clampf((_playhead - float(f0["t"])) / maxf(span, 1.0), 0.0, 1.0) \
		if _frames.size() >= 2 else 0.0

	# 插值源姿态（源全局四元数 + 根位移），再逐骨重定向写入
	var root_pos: Vector3 = f0["pos"].lerp(f1["pos"], alpha)
	_gT_frame.clear()            # 本帧已算出的映射骨全局旋转 Basis（供子骨锚点与 IK）

	# 根位移：整体作用于模型节点级 MotionAnchor（世界米 = ARDY 米 × 身高比例）。
	# anchor 在缩放过的 imported_scene 之外，不能用骨骼局部的 scale 换算。
	var world_factor: float = _model_stage.TARGET_MODEL_HEIGHT / ARDY_HUMAN_HEIGHT \
		if _model_stage != null else 1.0
	var root_delta: Vector3 = (root_pos - _root_origin) * world_factor
	if LOCK_ROOT_XZ:
		root_delta = Vector3(0.0, root_delta.y, 0.0)   # 原地动作：只保留蹲起/跳跃的升降
	if _model_stage != null:
		_model_stage.set_motion_offset(root_delta)

	var _head_delta_ready := false
	var _head_delta := Basis.IDENTITY   # 本帧头部限位的世界系修正增量

	for g_idx in _apply_order:
		if _look_owns_head and _look_driven.has(g_idx):
			continue   # 注视接管期间动作不写头颈骨（look_at 每帧覆盖，避免打架）
		var src_name: String = SOURCE_NAMES[_src_of_gidx[g_idx]]
		var parent_g: int = _parent_of[g_idx]
		var g_source: Quaternion = f0["rots"][_src_of_gidx[g_idx]]
		if _frames.size() >= 2:
			g_source = g_source.slerp(f1["rots"][_src_of_gidx[g_idx]], alpha)
		# G_T = G_S · R_swing(差异链) · R_T；无补偿时 R_swing=单位阵。
		# 全部用 Basis 复合（= 标准矩阵乘法，语义无歧义；四元数 * 的顺序别扭）。
		var gT_basis: Basis = Basis(g_source) * Basis(_tpose_fix.get(g_idx, Quaternion.IDENTITY)) \
			* _rest_global_basis[g_idx]

		# 头部限位：以 DEF 头骨为探针，在"胸口 × rest 头姿"坐标系里先限总摆角
		# 再限欧拉分量（对齐 look_at 包络），得出一个世界系修正增量，统一应用到
		# 全部 Head 目标（DEF/ORG/MCH 三链同步修正，头 mesh 与头发一致）。
		# rest 姿势零修正；look_at 接管期间跳过（注视有自己的限位）。
		if src_name == "Spine3" and g_idx == _chest_idx \
				and head_clamp_enabled and not _look_owns_head and _head_probe_idx >= 0:
			var gs_head: Quaternion = f0["rots"][_src_of_gidx[_head_probe_idx]]
			if _frames.size() >= 2:
				gs_head = gs_head.slerp(f1["rots"][_src_of_gidx[_head_probe_idx]], alpha)
			_head_delta = _compute_head_clamp_delta(gT_basis, gs_head)
			_head_delta_ready = true
		elif src_name == "Head" and head_clamp_enabled and not _look_owns_head \
				and _head_delta_ready:
			gT_basis = _head_delta * gT_basis

		# 锚点：最近映射祖先的本帧全局 × 沿途 rest 旋转积；无映射祖先时 path
		# 已是从骨架根到父骨的完整 rest 链（其上方全部静止）
		var anc: int = _anchor_ancestor[g_idx]
		var anchor_basis: Basis = (_gT_frame[anc] if anc >= 0 else Basis.IDENTITY) \
			* _anchor_path[g_idx]
		var pose_basis: Basis = anchor_basis.inverse() * gT_basis
		skeleton.set_bone_pose_rotation(g_idx, pose_basis.get_rotation_quaternion().normalized())
		_gT_frame[g_idx] = gT_basis

	# ---- npz 头部跟随：头不进重定向（DEF/MCH 头链实测错位）。旋转增量 =
	# 胸的世界旋转 ×（头相对胸的 npz 朝向，钳在写死包络内）。脸 rest 朝向
	# 被"胸×头相对量"带动：弯腰时头跟着身体一起低（头胸夹角始终在颈椎范围
	# 内，蒙皮不被撕扯——世界系包络会把头钉在原地，实测撕裂根因）。
	# 写入由 character_controller 走 look_with_rotation（look_at 同款三骨同步
	# + 眼球追踪）；最短弧构造免 roll、无万向锁退化。
	if _loop_mode and _head_probe_idx >= 0:
		var g_chest: Quaternion = f0["rots"][4]      # 源 Spine3
		var g_head: Quaternion = f0["rots"][_src_head_idx]
		if _frames.size() >= 2:
			g_chest = g_chest.slerp(f1["rots"][4], alpha)
			g_head = g_head.slerp(f1["rots"][_src_head_idx], alpha)
		var rel: Quaternion = g_chest.inverse() * g_head   # 头相对胸（源）
		var rel_ang := 2.0 * acos(clampf(absf(rel.w), -1.0, 1.0))
		if rel_ang > deg_to_rad(NPZ_HEAD_REL_LIMIT_DEG):
			rel = Quaternion.IDENTITY.slerp(rel.normalized(),
				deg_to_rad(NPZ_HEAD_REL_LIMIT_DEG) / rel_ang).normalized()
		var f_des: Vector3 = (Basis(g_chest * rel) * _fwd_rest_skel).normalized()
		npz_head_rot_delta = _aligned_swing(_fwd_rest_skel, f_des)   # 最短弧增量
		var head_world: Vector3 = skeleton.to_global(
			skeleton.get_bone_global_pose(_head_probe_idx).origin)
		npz_look_target = head_world + (skeleton.global_transform.basis * f_des) * 2.0
		npz_look_active = true

	# ---- 腿部两骨 IK：把脚踝精确踩到 ardy 轨迹（覆盖上面的腿骨旋转写入） ----
	# 旋转传递只保证段方向；ardy 里"骨盆移动、脚不动"的补偿编码在腿骨旋转里，
	# 而两副骨架骨长比例不同，只有位置级 IK 能同时做到脚贴地和走路真迈步。
	if not _leg_ik.is_empty() and f0["feet"] != null \
			and (_frames.size() < 2 or f1["feet"] != null):
		var skel_xf := skeleton.global_transform
		var model_scale: float = _model_stage.model_scale if _model_stage != null else 1.0
		var wfactor: float = _model_stage.TARGET_MODEL_HEIGHT / ARDY_HUMAN_HEIGHT \
			if _model_stage != null else 1.0
		var w_world: Vector3 = root_delta   # MotionAnchor 本帧的世界平移
		for side in ["L", "R"]:
			var leg: Dictionary = _leg_ik[side]
			var si := 0 if side == "L" else 1
			var f_now: Vector3 = f0["feet"][si].lerp(f1["feet"][si], alpha)
			# 世界系目标：rest 世界踝 + 踝轨迹增量·k（节点已被 W 平移，需扣除避免双重计入）
			var world_target: Vector3 = (skel_xf.origin - w_world) \
				+ skel_xf.basis * (leg.rest_ankle + (f_now - _feet_origin[si])
					* (wfactor / model_scale))
			_solve_leg_ik(leg, skel_xf.affine_inverse() * world_target,
				_gT_frame[leg.foot])

	active = true


## 解析两骨 IK：大腿/小腿写为摆动对齐后的 rest 姿势，脚保留 ardy 朝向
## （foot_gT 为重定向循环算出的脚的全局目标）、相对 IK 后的小腿全局重算局部。
## 膝盖极向取 rest 凸出方向（屈膝朝前）。
func _solve_leg_ik(leg: Dictionary, target: Vector3, foot_gT: Basis) -> void:
	var h: Vector3 = skeleton.get_bone_global_pose(leg.thigh).origin
	var d: Vector3 = target - h
	var dist: float = clampf(d.length(), absf(leg.l1 - leg.l2) + 1e-3, leg.l1 + leg.l2 - 1e-3)
	var dir: Vector3 = d.normalized() if d.length() > 1e-9 else Vector3(0, -1, 0)
	var cos_a: float = clampf((leg.l1 * leg.l1 + dist * dist - leg.l2 * leg.l2)
		/ (2.0 * leg.l1 * dist), -1.0, 1.0)
	var a1: float = acos(cos_a)
	var axis: Vector3 = dir.cross(leg.pole)
	axis = axis.normalized() if axis.length() > 1e-6 else Vector3(0, 0, 1)
	var thigh_dir: Vector3 = dir.rotated(axis, a1)
	var knee: Vector3 = h + thigh_dir * leg.l1
	var closest: Vector3 = h + dir * (dir.dot(knee - h))
	if (knee - closest).dot(leg.pole) < 0.0:   # 极向校验：膝盖必须在 pole 一侧
		thigh_dir = dir.rotated(axis, -a1)
		knee = h + thigh_dir * leg.l1
	var shin_dir: Vector3 = (target - knee).normalized()

	var gT_thigh: Basis = Basis(_aligned_swing(leg.a_rest_thigh, thigh_dir)) \
		* _rest_global_basis[leg.thigh]
	var anc: int = _anchor_ancestor[leg.thigh]
	var anchor_thigh: Basis = (_gT_frame[anc] if anc >= 0 else Basis.IDENTITY) \
		* _anchor_path[leg.thigh]
	skeleton.set_bone_pose_rotation(leg.thigh,
		(anchor_thigh.inverse() * gT_thigh).get_rotation_quaternion().normalized())

	var gT_shin: Basis = Basis(_aligned_swing(leg.a_rest_shin, shin_dir)) \
		* _rest_global_basis[leg.shin]
	var anchor_shin: Basis = gT_thigh * _anchor_path[leg.shin]
	skeleton.set_bone_pose_rotation(leg.shin,
		(anchor_shin.inverse() * gT_shin).get_rotation_quaternion().normalized())

	# 脚不进 IK：保留 ardy 脚部朝向（foot_gT），按 IK 后的小腿全局重算局部姿势
	var anchor_foot: Basis = gT_shin * _anchor_path[leg.foot]
	var pose_foot: Basis = anchor_foot.inverse() * foot_gT
	skeleton.set_bone_pose_rotation(leg.foot,
		pose_foot.get_rotation_quaternion().normalized())


## 取映射骨本帧的全局旋转目标（IK 阶段查询重定向循环的结果）。


## 最短弧 swing（a_from -> a_to），自带方向自检（防四元数约定翻车）。
func _aligned_swing(a_from: Vector3, a_to: Vector3) -> Quaternion:
	var nf := a_from.normalized()
	var nt := a_to.normalized()
	var q := Quaternion(nf, nt)
	if (Basis(q) * nf).distance_to(nt) > 1e-3:
		q = q.inverse()
	return q


## 头部限位：返回世界系修正增量（左乘到各 Head 目标的 gT 上）。
## 以 DEF 头骨为探针：rel = chest⁻¹·gT_probe（头相对胸的当前旋转），
## excess = RR⁻¹·rel（相对 rest 头姿的偏转，RR = rest 胸⁻¹·rest 头）。
## 修正目标：rel_new = RR·excess_clamped，即
##   gT_new = chest·RR·excess_clamped = D·gT_probe
##   =>  D = chest·RR·excess_clamped·rel⁻¹·chest⁻¹
## 未超限时 excess_clamped == excess_raw，D 恒为单位阵（源旋转忠实透传）。
## 旧实现在未超限时也返回 chest·excess·RR⁻¹·chest⁻¹，等效把偏转角翻倍
## （源转 θ 实际写 2θ），小角度看不出、甩头时脸/发整体甩飞。
func _compute_head_clamp_delta(chest_gT: Basis, gS_head: Quaternion) -> Basis:
	var gT_probe: Basis = Basis(gS_head) \
		* Basis(_tpose_fix.get(_head_probe_idx, Quaternion.IDENTITY)) \
		* _rest_global_basis[_head_probe_idx]
	var rel: Basis = chest_gT.inverse() * gT_probe
	var excess: Basis = _head_rel_rest[_head_probe_idx].inverse() * rel
	var q: Quaternion = excess.get_rotation_quaternion()
	var ang := q.get_angle()
	var axis := q.get_axis()
	if ang > PI:   # 转角以短方向计
		axis = -axis
		ang = TAU - ang
	var clamped := false
	if ang > deg_to_rad(HEAD_TOTAL_LIMIT_DEG):
		excess = Basis(Quaternion(axis, deg_to_rad(HEAD_TOTAL_LIMIT_DEG)))
		clamped = true
	var e: Vector3 = excess.get_euler(EULER_ORDER_YXZ)
	var c := Vector3(
		clampf(e.x, -deg_to_rad(HEAD_PITCH_DOWN_DEG), deg_to_rad(HEAD_PITCH_UP_DEG)),
		clampf(e.y, -deg_to_rad(HEAD_YAW_LIMIT_DEG), deg_to_rad(HEAD_YAW_LIMIT_DEG)),
		clampf(e.z, -deg_to_rad(HEAD_ROLL_LIMIT_DEG), deg_to_rad(HEAD_ROLL_LIMIT_DEG)))
	if (c - e).length() > 1e-6:
		excess = Basis.from_euler(c, EULER_ORDER_YXZ)
		clamped = true
	if not clamped:
		return Basis.IDENTITY
	# 世界系增量：使 gT_probe -> chest · RR · excess_clamped
	return chest_gT * _head_rel_rest[_head_probe_idx] * excess \
		* rel.inverse() * chest_gT.inverse()
