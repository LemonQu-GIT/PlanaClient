class_name ArdyMotionClient
extends RefCounted
## SOMA 直发动作流客户端（配套 Python 端 ardy_api_server.py / motionbrick_api_server.py）。
##
## 数据流：服务端推来 23 驱动骨的"T-pose→当前"世界增量四元数（set_soma_frames，
## 米制、Y 上）+ 根位移 + 踝位置 → 本类缓冲、按渲染帧率插值 → 每骨
##   G_T(b) = q(b) · T(b)
## 写入 DEF-* 骨（T(b) = 一致 T-pose 链，见 _build_chain_tpose）。不需要 IK / 约束；
## 表情、眨眼、弹簧骨各系统照常叠加。
##
## 源约定（两种服务端，零点同为 somaskel77 标准 T-pose，基线残差几度级）：
##   - ardy SOMA 模型：输出 77 全局旋转 = delta 本身（identity 局部=T-pose）；
##   - MotionBricks runtime：SomaRetargeter 构造的 delta（MMM 躺姿 rest 约定）。
##
## 根位移（root_positions）作用于 model_stage 的 MotionAnchor 节点（整体平移模型，
## 骨盆/裙骨等所有子树一起动）。默认锁定水平位移（原地动作）时只保留蹲起/跳跃的
## Y 升降。偏航已包含在各骨世界增量内自动生效。
##
## 用法（receiver.gd 已接入）：
##   var c := ArdyMotionClient.new()
##   c.setup(model_stage.skeleton, model_stage)
##   c.on_frames(message)          # /control 收到 type="set_soma_frames" 时
##   c.on_stop()                   # 收到 type="motion_stop" 时
##   c.process_motion(delta)       # 每帧调用（在 character_controller 之前）
##   c.active                      # true 时建议停用 look_at（头颈骨被动作接管）

# 头颈骨的归属切换：look_at 开启时注视系统每帧后写覆盖这些骨（动作写入被
# 覆盖，等效于不写），关闭时动作的头颈旋转生效（头发经 MCH 链跟随）。
# 由 set_head_look() 切换；默认 false = 动作驱动头颈（配合暂停注视）。
## look_at 拥有的头颈骨：SOMA 驱动骨里的整条颈链。Neck1 必须在内——它映射
## DEF-spine.003（胸颈段），漏掉的话注视接管期间 Neck1 仍被动作驱动、Neck2/Head
## 被 look 驱动，脖子三段两套系统打架（真机"下巴对相机但脸朝天"的叠加感）。
const HEAD_BONES := ["Neck1", "Neck2", "Head"]

# 根运动开关：false = 完整应用根位移（走路会真的走动；配合腿部 IK 脚步精确落位）。
# true = 锁 XZ 只留升降（AR 桌宠不想让它走远时用）——注意锁住后走路动画会原地踏步。
const LOCK_ROOT_XZ := false

# 四元数乘法在 Godot 里的复合顺序与矩阵直觉相反，所有复合一律用 Basis。
# （原 c27 双模式时代的 TPOSE_FIX 逐骨 swing 表、EXTRA_TARGETS 附属映射、
# CHEST_TWIST 胸段扭转补偿已随 c27 路径删除；SOMA_MAP 内嵌了全部平行链。）

# ============ SOMA 直发模式（消息 type=set_soma_frames，唯一模式）============
# 服务端每骨发"T-pose→当前"的世界增量（ardy SOMA 模型输出直接抽取；
# MotionBricks 由 SomaRetargeter 构造），客户端用本模型的一致 T-pose 摆 DEF 骨：
#   G_T = q · T(b)
# 没有 c27 中转的 27 骨映射损失；脊柱/锁骨/手都能按 SOMA 的段方向做**一致递推**
# （父骨局部最短弧），扭转是确定的。
const SOMA_DRIVE_NAMES := [
	"Hips", "Spine1", "Spine2", "Chest", "Neck1", "Neck2", "Head",
	"LeftShoulder", "LeftArm", "LeftForeArm", "LeftHand",
	"RightShoulder", "RightArm", "RightForeArm", "RightHand",
	"LeftLeg", "LeftShin", "LeftFoot", "LeftToeBase",
	"RightLeg", "RightShin", "RightFoot", "RightToeBase",
]

# SOMA 骨 → 本模型 DEF 骨（数组 = 同一旋转驱动多条平行骨链，值第一个是主目标）。
# 躯干按 5↔5 对位：Spine1..Chest ↔ DEF-spine..002，Neck1/Neck2 ↔ .003/.004。
# 骨盆/裙/胸锚点走 ORG/tweak 平行链（内嵌在本表里）。
const SOMA_MAP := {
	"Hips": ["ORG-spine"],
	"Spine1": ["DEF-spine", "tweak_spine.001"],
	"Spine2": "DEF-spine.001",
	"Chest": "DEF-spine.002",
	"Neck1": ["DEF-spine.003", "ORG-spine.003"],
	"Neck2": ["DEF-spine.004", "ORG-spine.004", "MCH-ROT-neck"],
	"Head": ["DEF-spine.005", "ORG-spine.005", "MCH-ROT-head"],
	"LeftShoulder": "DEF-shoulder.L", "RightShoulder": "DEF-shoulder.R",
	"LeftArm": "DEF-upper_arm.L", "RightArm": "DEF-upper_arm.R",
	"LeftForeArm": "DEF-forearm.L", "RightForeArm": "DEF-forearm.R",
	"LeftHand": "DEF-hand.L", "RightHand": "DEF-hand.R",
	"LeftLeg": "DEF-thigh.L", "RightLeg": "DEF-thigh.R",
	"LeftShin": "DEF-shin.L", "RightShin": "DEF-shin.R",
	"LeftFoot": "DEF-foot.L", "RightFoot": "DEF-foot.R",
	"LeftToeBase": "DEF-toe.L", "RightToeBase": "DEF-toe.R",
}

# 一致 T-pose 的段目标：T(b) 的「本段」要指向的方向。
# 数据源 = somaskel77 标准 T-pose（_mb_dump_ardy_tpose.py →
# _mb_gen_client_consts.py 生成，与 soma_frames.SOMA_SEG_CHILD 同源）。
# 头/手/脚趾无对应段 → 不做修正（继承父骨），与服务端段集纪律一致。
const SOMA_TPOSE_SEGS := [
	["DEF-spine", "DEF-spine.001", Vector3(-0.000, 1.000, -0.004)],
	["DEF-spine.001", "DEF-spine.002", Vector3(-0.000, 0.994, -0.107)],
	["DEF-spine.002", "DEF-spine.003", Vector3(-0.007, 1.000, -0.021)],
	["DEF-spine.003", "DEF-spine.004", Vector3(-0.000, 0.958, 0.286)],
	["DEF-spine.004", "DEF-spine.005", Vector3(-0.000, 0.953, 0.304)],
	["DEF-shoulder.L", "DEF-upper_arm.L", Vector3(0.938, 0.000, -0.346)],
	["DEF-upper_arm.L", "DEF-forearm.L", Vector3(1.000, 0.000, -0.000)],
	["DEF-forearm.L", "DEF-hand.L", Vector3(1.000, -0.000, 0.000)],
	["DEF-thigh.L", "DEF-shin.L", Vector3(-0.000, -1.000, -0.019)],
	["DEF-shin.L", "DEF-foot.L", Vector3(0.000, -0.997, -0.082)],
	["DEF-foot.L", "DEF-toe.L", Vector3(0.000, -0.357, 0.934)],
	["DEF-shoulder.R", "DEF-upper_arm.R", Vector3(-0.938, 0.000, -0.346)],
	["DEF-upper_arm.R", "DEF-forearm.R", Vector3(-1.000, 0.000, -0.000)],
	["DEF-forearm.R", "DEF-hand.R", Vector3(-1.000, -0.000, 0.000)],
	["DEF-thigh.R", "DEF-shin.R", Vector3(0.000, -1.000, -0.019)],
	["DEF-shin.R", "DEF-foot.R", Vector3(0.000, -0.997, -0.082)],
	["DEF-foot.R", "DEF-toe.R", Vector3(-0.000, -0.357, 0.934)],
]

# somaskel77 标准 T-pose 总身高（米），根位移比例基准
const SOMA_HUMAN_HEIGHT := 1.7641

# ---- 多模型（2026-11-21）：映射/T-pose/腿 IK 骨名改为实例变量（缺省=普拉娜
# const），由 profile 注入（setup 的 profile 参数）。源侧约定（SOMA_DRIVE_NAMES、
# 身高/髋踝距/站立脚位）是 somaskel77 标准量，与目标模型无关，保持 const。
var soma_map: Dictionary = SOMA_MAP
var soma_tpose_segs: Array = SOMA_TPOSE_SEGS
var leg_ik_bones := {
	"L": {"thigh": "DEF-thigh.L", "shin": "DEF-shin.L", "foot": "DEF-foot.L"},
	"R": {"thigh": "DEF-thigh.R", "shin": "DEF-shin.R", "foot": "DEF-foot.R"},
}
var rest_pelvis_bone := "ORG-spine"
# 头部限位基准骨：胸段参考（Neck1 主目标）+ 头部探针（Head 主目标）
var motion_chest_bone := "DEF-spine.003"
var motion_head_probe_bone := "DEF-spine.005"
# somaskel77 标准 T-pose 骨盆在踝上方的高度（米；与总身高同源，somaskel77
# neutral joints：Hips.y − mean(LeftFoot.y, RightFoot.y) = 0.9379）。
# 根位移 Y 用"直腿髋踝距"比例缩放（腿形保持），XZ 仍用总身高比例。
const SOMA_STAND_PELVIS_ABV_ANKLE := 0.9379
# somaskel77 标准 T-pose 站立脚位（踝 xz，米；neutral：±0.1004 / −0.0169）。
# 脚踝锚定的"站立参考"：坐姿等首帧非站立的 npz/流，脚相对站立位的前伸量
# 必须保留——否则脚踝被钉在髋正下方，大腿抬不成水平（坐着但腿是站的）。
const SOMA_STAND_FOOT_L := Vector2(0.1004, -0.0169)
const SOMA_STAND_FOOT_R := Vector2(-0.1005, -0.0166)

# ---- 流式缓冲/节拍（仅当消息带 "pace":"adaptive" 时启用，ardy 老流保持原行为） ----
# 服务端以固定 30fps 产帧、每 15 帧广播一批；生产速率只要略低于消费速率，老实现
# （播放头只按 delta 前进）就会周期性跑水，然后一次跳过数帧——真机表现是"每隔
# 不到一秒原地瞬移一下"。adaptive 模式按缓冲余量闭环变速 + 断粮冻结播放头。
const PREROLL_FRAMES := 4.0       # 老流（ardy）：首帧到达后预滚帧数
const TARGET_LEAD_FRAMES := 15.0  # adaptive：稳态缓冲目标（帧；30fps 下 0.5s = 一批）
const MIN_LEAD_FRAMES := 2.0      # adaptive：余量低于此值立即冻结播放头等数据
const PLAYBACK_SPEED_MIN := 0.7   # adaptive：生产略慢时靠放慢播放吸收
const PLAYBACK_SPEED_MAX := 1.3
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
var _applied_offset := Vector3.ZERO  # 本帧写给 MotionAnchor 的根位移（commit 用）
var _stall_t := 0.0
var _loop_mode := false           # npz 调试回放：循环播放，忽略实时流消息
var _adaptive := false            # 实时流是否用"缓冲余量闭环变速"（消息 pace=adaptive）
var _cursor := 0                  # 插值区间起点索引（f0 = _frames[_cursor]）
var _feet_origin := [Vector3.ZERO, Vector3.ZERO]   # 脚踝轨迹原点（[左,右]，ardy 米）
var _feet_pose_off := [Vector3.ZERO, Vector3.ZERO] # 首帧脚位−站立脚位的姿态偏移（soma 米）
var _soma_pelvis_above_ankle := 0.0  # 模型 rest 直腿髋踝距（ardy 米，setup 实测）
var _leg_yfactor := 0.0              # 根位移 Y 的腿长比例因子（0 = 退回总身高比例）

# 腿部两骨 IK：把脚踝精确踩到 ardy 轨迹上（旋转传递只能保证段方向，骨长比例
# 不同的两副骨架做不到脚贴地）。setup 时预计算，process_motion 末尾覆盖腿骨姿势。
var _leg_ik := {}                 # "L"/"R" -> 求解所需常量字典
var _gT_frame := {}               # 本帧各映射骨全局旋转 Basis（锚点与 IK 查询用）
var _look_driven := {}            # 头颈骨 g_idx -> true（注视系统所有物）
var _look_requested := false      # 外部请求的注视归属（set_head_look 命令的原值）
var _look_owns_head := false      # 生效的注视归属：请求值且（非 npz 回放 或 开了
                                  # npz_look_capture）。否则 npz 循环回放期间动作必须
                                  # 无条件接管头颈（与 pose_editor 回放同语义），避免
                                  # 大脑在 npz 期间下发 set_eyesight 把头写跳过后冻结
## npz 回放期间的头颈归属：false（默认，与 pose_editor 回放一致）= 动作完全接管头颈；
## true = npz 只驱动身体、头颈交给 look_at。剧情模式必须开（视线事件要能生效，
## 而剧情里 idle 基础动作是一直在播的）。
var npz_look_capture := false

# ---- npz 循环回放的播放控制（姿势编辑器时间轴用；对实时流无影响）----
## 暂停：播放头不前进，但仍按当前播放头写骨骼（拖时间轴可逐帧看姿势）。
var npz_paused := false
## 循环区间（帧号，含头不含尾；-1 = 不限制）。裁剪动作长度 = 只播这个区间。
var npz_loop_start := -1
var npz_loop_end := -1
var _npz_raw := {}                # 最近一次 load_npz_loop 的原始 .npy 解析结果
var _npz_path := ""
var _anchor_missing_warned := false   # 锚点帧缺失诊断只打一次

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
## npz 循环回放期间请求被挂起（回放结束自动恢复）——大脑在 npz 播放中下发的
## set_eyesight/set_head_look 不再夺走头颈，动作的头始终跟随 npz。
func set_head_look(enabled: bool) -> void:
	_look_requested = enabled
	_look_owns_head = enabled and (not _loop_mode or npz_look_capture)


## npz 回放期间的头部归属（剧情模式）：true = npz 只驱动身体，头颈继续由 look_at
## 接管（视线事件要生效）；false = 默认语义，npz 完全接管头颈。
func set_npz_look_capture(enabled: bool) -> void:
	npz_look_capture = enabled
	if _loop_mode:
		_look_owns_head = enabled and _look_requested


## 是否正在循环回放 npz（receiver 的注视挂起判定用）
func npz_playing() -> bool:
	return _loop_mode


## 把当前 ARDY 根位移"烧"进模型基础位置（model_stage.model_position），
## 再把 MotionAnchor 偏移归零。新会话从 root=0 重新生成时角色才不会瞬移回
## 摆放点：位置属于物理世界（用户拖拽摆放的模型位置），不随动作会话重置。
## 根位移是"模型局部系世界米"，MotionAnchor 按 model_rotation 旋转后才生效，
## 所以搬运时也要乘同一个旋转。
## _applied_offset 是客户端自己缓存的本帧偏移（不读 stage 属性：测试替身
## FakeStage 只实现 set_motion_offset；没有位置 API 时退化为只归零偏移）。
func _commit_motion_offset() -> void:
	if _model_stage == null:
		return
	var offset: Vector3 = _applied_offset
	if offset.length_squared() < 1e-10:
		return
	if _model_stage.has_method("set_model_position"):
		var world: Vector3 = Basis.from_euler(_model_stage.model_rotation) * offset
		world.y = 0.0   # Y 不入位置：根高是会话内姿态（坐/蹲），平坦世界持久化
		# 会让会话结束回站立 rest 的模型沉进地面
		_model_stage.set_model_position(_model_stage.model_position + world)
	_model_stage.set_motion_offset(Vector3.ZERO)
	_applied_offset = Vector3.ZERO


## 外部（receiver 的 recenter_model 命令）把累积位移清零并回到初始摆放点。
## 必须把"会话原点/脚踝原点"一起重定到当前播放帧：否则下一帧 process_motion
## 又会用旧的 (root - _root_origin) 把偏移写回去（原地弹回），脚踝 IK 也会
## 因为 (feet - _feet_origin) 是整段路程而甩到旧位置。
## 返回 true = 归位成功。
func recenter_motion() -> bool:
	if _model_stage == null or skeleton == null:
		return false
	if not _frames.is_empty():
		var cursor: int = clampi(_cursor, 0, _frames.size() - 1)
		_anchor_session_origin(_frames[cursor])
	# recenter_to_home 内部会 motion_offset=0 + 位置回 home + apply_transform
	if _model_stage.has_method("recenter_to_home"):
		_model_stage.recenter_to_home()
	else:
		_model_stage.set_motion_offset(Vector3.ZERO)
	_applied_offset = Vector3.ZERO
	return true

# --- setup 时缓存的常量（骨名 -> 数据都用 Godot 骨骼索引做键） ---
var _src_of_gidx := {}            # 映射骨 g_idx -> 源骨索引
var _rest_global_basis := {}      # g_idx -> rest 全局旋转（Basis，含未映射父骨）
var _rest_local_basis := {}       # g_idx -> rest 局部旋转（Basis）
var _anchor_ancestor := {}        # 映射骨 g_idx -> 最近映射祖先 g_idx（-1 = 无）
var _anchor_path := {}            # 映射骨 g_idx -> 祖先到父骨的 rest 局部旋转积（Basis）
var _parent_of := {}              # g_idx -> 父骨 g_idx（-1 = 无）
var _apply_order: Array = []      # 映射骨按骨骼深度升序（父先于子写入）
var _tpose_seg := {}              # g_idx -> [child_g_idx, 目标段方向]
var _tpose_chain := {}            # g_idx -> 一致 T-pose 全局 Basis
var _warned_names := false
var _primary_of_src: Array = []   # src 索引 -> 主目标骨 g_idx（映射值第一个；无则 -1）
var _src_names: Array = SOMA_DRIVE_NAMES   # 源骨序（消息 q 的索引顺序）
var _chest_src_name := "Neck1"    # 胸口对应的源骨名（头部限位用）


## 注入模型 profile（SOMA 映射 / T-pose 段 / 腿 IK 骨名）。缺键保持当前值。
func apply_profile(p: Dictionary) -> void:
	if p.is_empty():
		return
	soma_map = p.get("soma_map", soma_map)
	soma_tpose_segs = p.get("soma_tpose_segs", soma_tpose_segs)
	leg_ik_bones = p.get("leg_ik_bones", leg_ik_bones)
	rest_pelvis_bone = str(p.get("rest_pelvis_bone", rest_pelvis_bone))
	motion_chest_bone = str(p.get("motion_chest_bone", motion_chest_bone))
	motion_head_probe_bone = str(p.get("motion_head_probe_bone", motion_head_probe_bone))


func setup(sk: Skeleton3D, model_stage, profile: Dictionary = {}) -> void:
	skeleton = sk
	_model_stage = model_stage
	if not profile.is_empty():
		apply_profile(profile)
	if skeleton == null or not is_instance_valid(skeleton):
		push_error("ArdyMotionClient: Skeleton3D 为空")
		return
	var src_idx := {}
	for i in _src_names.size():
		src_idx[_src_names[i]] = i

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

	var bone_map: Dictionary = soma_map
	for src_name in bone_map:
		var tlist: Array = bone_map[src_name] if bone_map[src_name] is Array \
			else [bone_map[src_name]]
		for tname in tlist:
			var g_idx := skeleton.find_bone(tname)
			if g_idx < 0:
				push_warning("ArdyMotionClient: 找不到骨骼 %s，跳过" % tname)
				continue
			_src_of_gidx[g_idx] = src_idx[src_name]
			_apply_order.append(g_idx)
			if src_name in HEAD_BONES:
				_look_driven[g_idx] = true   # 注视系统所有物（set_head_look 切换归属）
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

	# 头部限位基准：胸段参考骨 + 探针（profile 提供，普拉娜 = DEF-spine.003/.005）
	_chest_idx = skeleton.find_bone(motion_chest_bone)
	_head_probe_idx = skeleton.find_bone(motion_head_probe_bone)
	if _chest_idx >= 0:
		for src_name in HEAD_BONES:
			if not bone_map.has(src_name):
				continue
			var tlist: Array = bone_map[src_name] if bone_map[src_name] is Array \
				else [bone_map[src_name]]
			for tname in tlist:
				var gi := skeleton.find_bone(tname)
				if gi >= 0:
					_head_rel_rest[gi] = _rest_global_basis[_chest_idx].inverse() \
						* _rest_global_basis[gi]

	# 主目标骨表（姿势编辑器导出/同步用，见 export_source_rotations 的公式注释）。
	# 必须在 _build_chain_tpose 之前：附属骨的 T-pose 帧按"主目标 + rest 偏移"构造。
	_primary_of_src.resize(_src_names.size())
	_primary_of_src.fill(-1)
	for src_name in bone_map:
		var tlist: Array = bone_map[src_name] if bone_map[src_name] is Array \
			else [bone_map[src_name]]
		# 目标列表可为空（阿罗娜 Neck2 无对应骨）：该源骨没有主目标，增量被丢弃
		if tlist.is_empty():
			continue
		var prim := skeleton.find_bone(tlist[0])
		if prim >= 0:
			_primary_of_src[src_idx[src_name]] = prim

	# 一致 T-pose（父骨递推 + 局部最短弧）。各段方向自检 0.00°；脊柱/锁骨/手都
	# 按 SOMA 标准段方向摆，扭转确定。段目标与 soma_frames.SOMA_SEG_CHILD 同源。
	for seg in soma_tpose_segs:
		_add_tpose_seg(seg[0], seg[1], seg[2])
	_build_chain_tpose()

	# 腿部两骨 IK 常量（把脚踝精确踩到 ardy 轨迹上；旋转传递只保证段方向，
	# 两副骨架骨长比例不同，脚贴地/迈步必须靠位置级 IK）。骨名来自 profile。
	for side in ["L", "R"]:
		var th := skeleton.find_bone(leg_ik_bones[side]["thigh"])
		var sh := skeleton.find_bone(leg_ik_bones[side]["shin"])
		var fo := skeleton.find_bone(leg_ik_bones[side]["foot"])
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
			"pole": (k - (h + ab * t)).normalized(),      # 膝极向回退（逐帧极向退化时用；rest 世界系）
			"a_rest_thigh": (k - h).normalized(),          # 大腿段 rest 世界方向
			"a_rest_shin": (a - k).normalized(),           # 小腿段 rest 世界方向
			"rest_ankle": a,                               # rest 踝位置（骨架系）
		}

	# SOMA 根高度基准：模型 rest（站立，脚踩地）时骨盆在踝上方的高度，折算成
	# ardy 米。会话根锚点 Y 用"踝高 + somaskel77 直腿髋踝距"而不是首帧根——
	# 生成/npz 的首帧可能已经是坐姿等非站立姿态（SOMA 直出坐姿 root_y≈0.57 vs
	# 站立≈0.99），按首帧锚定会把初始下落整个吞掉：node 不降 + 腿 IK 把踝钉在
	# 站立 rest → 坐姿动作全程直腿站立渲染（上半身却是坐姿）。
	# Y 位移按"模型髋踝距 / somaskel77 髋踝距"缩放（腿形保持：坐得同样深时
	# 大腿方向与 soma 一致）；XZ 仍用总身高比例（步幅语义不变）。
	var rest_pelvis := skeleton.find_bone(rest_pelvis_bone)
	var foot_l := skeleton.find_bone(leg_ik_bones["L"]["foot"])
	var foot_r := skeleton.find_bone(leg_ik_bones["R"]["foot"])
	_soma_pelvis_above_ankle = 0.0
	if rest_pelvis >= 0 and foot_l >= 0 and _model_stage != null:
		var ankle_y: float = skeleton.get_bone_global_rest(foot_l).origin.y
		if foot_r >= 0:
			ankle_y = (ankle_y + skeleton.get_bone_global_rest(foot_r).origin.y) * 0.5
		var hip_above_ankle: float = skeleton.get_bone_global_rest(rest_pelvis).origin.y - ankle_y
		# 骨架(GLB)单位 → 世界米(×model_scale) → ardy 米(×SOMA_H/TARGET)
		_soma_pelvis_above_ankle = maxf(hip_above_ankle * _model_stage.model_scale
			* SOMA_HUMAN_HEIGHT / _model_stage.target_height, 0.0)
		_leg_yfactor = _soma_pelvis_above_ankle * (_model_stage.target_height
			/ SOMA_HUMAN_HEIGHT) / SOMA_STAND_PELVIS_ABV_ANKLE

	print("ArdyMotionClient: 就绪，映射 %d 骨，一致 T-pose 链 %d 骨，腿 IK %d 条，根高基准 %.3fm（Y 比例 %.3f）"
		% [_apply_order.size(), _tpose_chain.size(), _leg_ik.size(), _soma_pelvis_above_ankle, _leg_yfactor])


## 会话锚点：根原点 Y = "踝高 + somaskel77 直腿髋踝距"（"模型呈 rest 站立"
## 对应的 soma 根高）；脚踝原点取首帧（轨迹参考），另存"首帧脚位 − 站立脚位"
## 的姿态偏移（按腿长比例缩放，见 process_motion 踝目标）。无 feet 退回首帧（旧语义）。
func _anchor_session_origin(f: Dictionary) -> void:
	_root_origin = f["pos"]
	if f["feet"] != null:
		_feet_origin = [f["feet"][0], f["feet"][1]]
		_root_origin.y = (_feet_origin[0].y + _feet_origin[1].y) * 0.5 + SOMA_STAND_PELVIS_ABV_ANKLE
		# 姿态偏移：坐姿等首帧脚相对站立脚位的前伸量，按腿长比例折算（骨架单位）。
		# 走路步幅走总身高比例（k），这里只修"脚相对髋的静止几何"。
		var pose_ratio := _feet_pose_ratio()
		_feet_pose_off = [
			(Vector3(_feet_origin[0].x, 0.0, _feet_origin[0].z) - Vector3(SOMA_STAND_FOOT_L.x, 0.0, SOMA_STAND_FOOT_L.y)) * pose_ratio,
			(Vector3(_feet_origin[1].x, 0.0, _feet_origin[1].z) - Vector3(SOMA_STAND_FOOT_R.x, 0.0, SOMA_STAND_FOOT_R.y)) * pose_ratio,
		]
	else:
		_feet_pose_off = [Vector3.ZERO, Vector3.ZERO]


## 首帧脚位偏移的缩放比 = 腿长比例 / 总身高比例（无模型基准时退 1 = 旧行为）。
func _feet_pose_ratio() -> float:
	if _model_stage == null or _leg_yfactor <= 0.0:
		return 1.0
	return _leg_yfactor / (_model_stage.target_height / SOMA_HUMAN_HEIGHT)


## SOMA 一致 T-pose 的段目标（bone→child 在 T-pose 里指向 target_dir）。
func _add_tpose_seg(bone_name: String, child_name: String, target_dir: Vector3) -> void:
	var gb := skeleton.find_bone(bone_name)
	var gc := skeleton.find_bone(child_name)
	if gb < 0 or gc < 0:
		return
	_tpose_seg[gb] = [gc, target_dir.normalized()]


## 按父骨递推构造一致 T-pose：T(b)=T(parent)·L_rest(b)·X(b)，X 为**骨局部**
## 最短弧（把本段方向摆到 SOMA 标准方向，不引入轴向扭转）。父骨可能是未映射的
## 中间骨，此时用"最近映射祖先的 T-pose × 沿途 rest 局部积"（与 _anchor_path 同法）。
## 附属目标骨（同 src 的非主目标，如 ORG-spine.003/tweak_spine.001）不走层级
## 递推，而是 **T(g) = T(prim)·(rest(prim)⁻¹·rest(g))**——刚体跟随主目标的
## T-pose 帧并保持各自 rest 偏移。它们由主目标的源增量驱动
## （G_T(g) = q(src)·T(g)），若用自己层级的递推帧，与主目标反解出的增量不闭合，
## rest 往返/E1 零操作都会破（实测 ORG-spine.003 偏 5~15°）。
## 自检：每段方向误差应 0.00°。
func _build_chain_tpose() -> void:
	if _tpose_seg.is_empty():
		return
	_tpose_chain.clear()
	# 第一遍：主目标骨的层级递推（_apply_order 深度序，父先于子）
	for g_idx in _apply_order:
		var src_i: int = _src_of_gidx[g_idx]
		var prim: int = _primary_of_src[src_i] if src_i < _primary_of_src.size() else -1
		if prim >= 0 and prim != g_idx:
			continue   # 附属骨第二遍处理（其主目标可能比它深）
		var anc: int = _anchor_ancestor.get(g_idx, -1)
		var parent_t: Basis = (_tpose_chain[anc] if anc >= 0 else Basis.IDENTITY) \
			* _anchor_path.get(g_idx, Basis.IDENTITY)
		var base: Basis = parent_t * _rest_local_basis[g_idx]
		if _tpose_seg.has(g_idx):
			var pair: Array = _tpose_seg[g_idx]
			var gc: int = pair[0]
			var target: Vector3 = pair[1]
			var d_world: Vector3 = skeleton.get_bone_global_rest(gc).origin \
				- skeleton.get_bone_global_rest(g_idx).origin
			if d_world.length() > 1e-6:
				var u_local: Vector3 = (_rest_global_basis[g_idx].inverse() * d_world).normalized()
				var tgt_local: Vector3 = (base.inverse() * target).normalized()
				var q := _aligned_swing(u_local, tgt_local)
				if (Basis(q) * u_local).distance_to(tgt_local) > 1e-3:
					push_warning("ArdyMotionClient: 一致 T-pose swing 自检失败（%s）"
						% skeleton.get_bone_name(g_idx))
				else:
					base = base * Basis(q)
		_tpose_chain[g_idx] = base
	# 第二遍：附属骨 = 主目标的 T-pose × rest 偏移（刚体跟随）
	for g_idx in _apply_order:
		var src_i: int = _src_of_gidx[g_idx]
		var prim: int = _primary_of_src[src_i] if src_i < _primary_of_src.size() else -1
		if prim < 0 or prim == g_idx or not _tpose_chain.has(prim):
			continue
		_tpose_chain[g_idx] = _tpose_chain[prim] \
			* (_rest_global_basis[prim].inverse() * _rest_global_basis[g_idx])


## 当前 T-pose 全局帧（一致递推版；未映射骨回退 rest 全局——防御性，主链全覆盖）。
func _tpose_of(g_idx: int) -> Basis:
	if _tpose_chain.has(g_idx):
		return _tpose_chain[g_idx]
	return _rest_global_basis[g_idx]


# ---------------------------------------------------------------- 消息入口 ----

func on_frames(message: Dictionary) -> void:
	if skeleton == null or _loop_mode:
		return   # npz 调试回放进行中，忽略实时流
	_fps = float(message.get("fps", 20.0))
	_adaptive = str(message.get("pace", "")) == "adaptive"
	var mid := int(message.get("motion_id", 0))
	var names: Array = message.get("names", [])
	if not _warned_names and not names.is_empty():
		_warned_names = true
		if names.size() != _src_names.size() or names != _src_names:
			push_warning("ArdyMotionClient: 源骨序与 Godot 端 SOMA_DRIVE_NAMES 不一致，动作会错乱！消息 names=%s"
				% str(names))
	var start := int(message.get("start", 0))
	var raw_frames: Array = message.get("frames", [])
	if raw_frames.is_empty():
		return

	var session_changed := mid != _motion_id
	if session_changed:
		# 新会话：先把上一会话走出来的根位移"烧"进模型基础位置，再重置
		# 会话原点。否则新会话从 root=0 重新开始时 MotionAnchor 归零，
		# 角色会瞬移回摆放点（go_to 走到目的地又弹回家、暂停/重连也会跳）。
		_commit_motion_offset()
		_motion_id = mid
		_frames.clear()
		_cursor = 0
		_playhead = -1.0

	for rf in raw_frames:
		var q_flat: Array = rf.get("q", [])
		if q_flat.size() < _src_names.size() * 4:
			continue
		var rots: Array = []
		rots.resize(_src_names.size())
		for j in _src_names.size():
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

	# 首帧 / 大断流后重同步。
	# 新会话（motion_id 变）**必须从这批的第一帧开始播**：以前 adaptive 流
	# 一律把播放头放到"最新帧 − 15"，新会话第一批 60 帧时直接跳过前 0.5s
	# 的位移——真机表现就是"开始走的前几步瞬移、后面正常"（跳过的 0.5s 里
	# root 已经走了 ~1m，MotionAnchor 一步到位）。断流重同步仍用尾部回退
	# 保缓冲：那是同一会话掉帧，必须追赶。
	if _playhead < 0.0 or (_frames.size() > 0 and float(_frames[0]["t"]) > _playhead + _fps * 3.0):
		_commit_motion_offset()   # 大断流重同步：位置不丢
		if _adaptive:
			if session_changed:
				_playhead = float(_frames[0]["t"])   # 新会话：从第一帧播
			else:
				var newest := float(_frames[_frames.size() - 1]["t"])
				_playhead = maxf(float(_frames[0]["t"]), newest - TARGET_LEAD_FRAMES)
		else:
			_playhead = float(_frames[0]["t"]) + PREROLL_FRAMES
		_cursor = 0
		_anchor_session_origin(_frames[0])
	_stall_t = 0.0


func on_stop() -> void:
	if _loop_mode:
		return   # npz 调试回放不受实时流停流影响
	_frames.clear()
	_motion_id = -1
	_playhead = -1.0
	active = false
	_commit_motion_offset()   # 停流也保留当前位置（不瞬移回摆放点）
	if skeleton != null:
		for g_idx in _apply_order:
			skeleton.reset_bone_pose(g_idx)   # 停流时回 rest（硬切；后续可改渐变）


## 退出 npz 循环回放（清缓冲回 rest），恢复实时流消费（配 "stop_npz" 命令）。
## 头颈归属恢复为回放前外部请求的状态（回放期间 set_head_look 的请求被挂起）。
func exit_npz_loop() -> void:
	_loop_mode = false
	npz_paused = false
	npz_loop_start = -1
	npz_loop_end = -1
	_npz_raw = {}
	_npz_path = ""
	_look_owns_head = _look_requested
	_frames.clear()
	_cursor = 0
	_motion_id = -1
	_playhead = -1.0
	active = false
	_commit_motion_offset()
	if skeleton != null:
		for g_idx in _apply_order:
			skeleton.reset_bone_pose(g_idx)


# ------------------------------------------------------- npz 调试回放 ----

## 读 SOMA delta npz（ZIP 内 .npy，无 batch 维；soma_frames.save_delta_npz 格式：
## rot_deltas [T,23,4] / root_positions [T,3] / feet [T,2,3] 可选 / fps）并循环播放。
## npz 存的就是与服务端流同语义的 23 驱动骨"T-pose→当前"世界增量，直接入缓冲，
## 走与实时流完全相同的插值/重定向/腿 IK 路径；调试期间实时流消息被忽略。
func load_npz_loop(path: String) -> bool:
	var npy := _read_npz(path)
	if not npy.has("rot_deltas") or not npy.has("root_positions"):
		push_warning("ArdyMotionClient: npz 缺 rot_deltas/root_positions: %s" % path)
		return false
	var shape: Array = npy["rot_deltas"]["shape"]
	if shape.size() != 3 or int(shape[1]) != _src_names.size():
		push_warning("ArdyMotionClient: npz 形状异常 %s（期望 [T,%d,4]）"
			% [str(shape), _src_names.size()])
		return false
	var n_frames := int(shape[0])
	var data: PackedFloat32Array = npy["rot_deltas"]["data"]
	var roots: PackedFloat32Array = npy["root_positions"]["data"]
	var has_feet: bool = npy.has("feet")
	var feet_data: PackedFloat32Array = npy["feet"]["data"] if has_feet \
		else PackedFloat32Array()
	_fps = float(npy["fps"]["data"][0]) \
		if npy.has("fps") and npy["fps"]["data"].size() > 0 else 20.0

	_frames.clear()
	for f in n_frames:
		var rots: Array = []
		rots.resize(_src_names.size())
		for j in _src_names.size():
			var base := (f * _src_names.size() + j) * 4
			rots[j] = Quaternion(data[base], data[base + 1], data[base + 2],
				data[base + 3]).normalized()
		var o := f * 3
		# 踝世界坐标（IK 用）：feet 每帧 6 个 float [L(3), R(3)]。
		# 无 feet 的 npz（姿势编辑器未开 FK 时）feet=null，IK 跳过、腿走纯旋转
		# 传递——不能退化成零向量，否则 IK 会把踝钉回 rest。
		var feet = null
		if has_feet:
			var fb := f * 6
			feet = [Vector3(feet_data[fb], feet_data[fb + 1], feet_data[fb + 2]),
				Vector3(feet_data[fb + 3], feet_data[fb + 4], feet_data[fb + 5])]
		_frames.append({"t": f, "pos": Vector3(roots[o], roots[o + 1], roots[o + 2]),
			"rots": rots, "feet": feet})

	_motion_id = -2
	_loop_mode = true
	npz_paused = false
	npz_loop_start = -1
	npz_loop_end = -1
	_npz_raw = npy
	_npz_path = path
	# 回放期间动作无条件接管头颈（挂起注视归属请求）；剧情模式 npz_look_capture=true
	# 时例外：npz 只驱动身体，头颈交给 look_at（否则一直播 idle 就永远改不了视线）
	_look_owns_head = npz_look_capture and _look_requested
	_playhead = 0.0
	_anchor_session_origin(_frames[0])
	_stall_t = 0.0
	print("ArdyMotionClient: npz 循环回放 %d 帧 @%.0ffps (%s)" % [n_frames, _fps, path])
	return true


# ------------------------------------------------- npz 回放控制（时间轴/裁剪） ----

## 当前回放的帧数（未在回放返回 0）。
func npz_frame_count() -> int:
	return _frames.size() if _loop_mode else 0


## 当前回放的 fps（未在回放返回 0）。
func npz_fps() -> float:
	return _fps if _loop_mode else 0.0


## 当前回放的文件路径（未在回放为空串）。
func npz_source_path() -> String:
	return _npz_path if _loop_mode else ""


## 播放头位置（帧，float；未在回放返回 -1）。
func npz_playhead() -> float:
	return _playhead if _loop_mode else -1.0


## 可播放区间（帧号，含头不含尾）：没裁剪时 = [0, 帧数]。
func npz_range() -> Vector2i:
	var n := npz_frame_count()
	if n <= 0:
		return Vector2i(0, 0)
	if npz_loop_start < 0 or npz_loop_end <= npz_loop_start:
		return Vector2i(0, n)
	var lo := clampi(npz_loop_start, 0, n - 1)
	var hi := clampi(npz_loop_end, lo + 1, n)
	return Vector2i(lo, hi)


## 可播放的第一帧（区间头，含）。
func npz_play_min() -> int:
	return npz_range().x


## 可播放的最后一帧（区间尾减一，含）。
func npz_play_max() -> int:
	var r := npz_range()
	return maxi(r.y - 1, r.x)


## 设置循环区间（裁剪动作长度）：只播 [start, end) 帧，播放头被拉到区间内。
## 传整段 = 恢复全片循环。
func set_npz_range(start: int, end: int) -> void:
	var n := npz_frame_count()
	if n <= 0:
		return
	var lo := clampi(start, 0, n - 1)
	var hi := clampi(end, lo + 1, n)
	if lo <= 0 and hi >= n:
		npz_loop_start = -1          # 整段 = 不裁剪
		npz_loop_end = -1
	else:
		npz_loop_start = lo
		npz_loop_end = hi
	if _playhead < float(npz_play_min()) or _playhead > float(npz_play_max()):
		npz_seek(float(npz_play_min()))


## 跳转到某一帧（暂停时可直接逐帧看姿势）。
func npz_seek(frame: float) -> void:
	if not _loop_mode or _frames.is_empty():
		return
	_playhead = clampf(frame, float(npz_play_min()), float(npz_play_max()))
	_cursor = 0


## 回放缓冲某一帧的拷贝（裁剪导出用）：{pos: Vector3, rots: Array[Quaternion], feet}。
func npz_frame_at(index: int) -> Dictionary:
	if not _loop_mode or index < 0 or index >= _frames.size():
		return {}
	return _frames[index]


## 回放文件的原始 .npy 解析结果（键 -> {shape, data}，Global_rot_mats/posed_joints 等
## 附加数组裁剪时要原样切帧带过去；rot_deltas/root_positions/feet/fps 由帧数据重写）。
func npz_raw_arrays() -> Dictionary:
	return _npz_raw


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

## 编辑器姿势同步：从各 src 主目标骨（DEF-*）的当前全局反解源增量
##   q(src) = G_T(prim) · T(prim)⁻¹
## 再按播放公式 G_T(sub) = q(src) · T(sub) 重写附属目标骨（ORG-*/MCH-*/tweak）。
## 注意附属骨**不是**对齐到主目标的全局——每根目标骨都有自己的 rest 框架
## （头发挂在 MCH 链，Rigify 的 MCH rest 与 DEF rest 朝向不同），必须套自己的
## T-pose 帧；rest 状态下本函数必须是零操作（pose 回 rest），否则一进编辑器
## 头发/衣物锚点就被扭歪。锚点机制与 process_motion 完全一致，前提同样是主目标
## 骨已由编辑器按用户输入摆好。
func sync_from_primary_targets() -> void:
	var rt_of: Array = []
	rt_of.resize(_src_names.size())
	for src_i in _src_names.size():
		var prim: int = _primary_of_src[src_i]
		if prim < 0:
			continue
		rt_of[src_i] = skeleton.get_bone_global_pose(prim).basis \
			* _tpose_of(prim).inverse()
	_gT_frame.clear()
	for g_idx in _apply_order:
		var src_i: int = _src_of_gidx[g_idx]
		var prim: int = _primary_of_src[src_i]
		if prim < 0 or g_idx == prim:
			_gT_frame[g_idx] = skeleton.get_bone_global_pose(g_idx).basis
			continue
		var gT: Basis = Basis(rt_of[src_i]) * _tpose_of(g_idx)
		var anc: int = _anchor_ancestor[g_idx]
		var anchor_basis: Basis = (_gT_frame[anc] if anc >= 0 else Basis.IDENTITY) \
			* _anchor_path[g_idx]
		skeleton.set_bone_pose_rotation(g_idx,
			(anchor_basis.inverse() * gT).get_rotation_quaternion().normalized())
		_gT_frame[g_idx] = gT


## 编辑器导出：反解各 src 的源增量 q = G_T · T⁻¹（G_T 取主目标骨当前全局，
## 骨架系，不含节点变换）。返回按 _src_names 顺序的 23 个四元数（= SOMA delta
## 语义，npz 的 rot_deltas 直接用）；未映射 src 为单位阵。
func export_source_rotations() -> Array:
	var rots: Array = []
	rots.resize(_src_names.size())
	for src_i in _src_names.size():
		var prim: int = _primary_of_src[src_i]
		if prim < 0:
			rots[src_i] = Quaternion.IDENTITY
			continue
		var rt: Basis = skeleton.get_bone_global_pose(prim).basis \
			* _tpose_of(prim).inverse()
		rots[src_i] = rt.get_rotation_quaternion().normalized()
	return rots


# ---------------------------------------------------------------- 每帧驱动 ----

func process_motion(delta: float) -> void:
	if skeleton == null or _frames.is_empty():
		active = false
		return
	# ---- 播放头推进：adaptive 流按缓冲余量闭环变速；其余恒定速率 ----
	# 稳态目标 = TARGET_LEAD_FRAMES 帧余量。生产略慢 → 放慢播放吸收；略快 → 加速
	# 排掉积压；余量见底 → 冻结播放头等下一批（**绝不跳帧追时间**，跳帧就是真机
	# 看到的"瞬移"）。持续断粮超过 STALL_TIMEOUT_SEC 才认定停流，交回头部给注视。
	var speed := 1.0
	if _loop_mode and npz_paused:
		speed = 0.0      # 时间轴暂停：播放头不动，但仍按当前帧写骨骼（可逐帧看）
	elif _adaptive and not _loop_mode:
		var newest := float(_frames[_frames.size() - 1]["t"])
		var lead := newest - _playhead
		if lead <= MIN_LEAD_FRAMES:
			speed = 0.0
			_stall_t += delta
			if _stall_t > STALL_TIMEOUT_SEC:
				active = false
				return
		else:
			_stall_t = 0.0
			var err: float = (lead - TARGET_LEAD_FRAMES) / TARGET_LEAD_FRAMES
			speed = clampf(1.0 + err * 0.6, PLAYBACK_SPEED_MIN, PLAYBACK_SPEED_MAX)
	_playhead += delta * _fps * speed
	if _loop_mode and _frames.size() >= 2:
		# 循环回绕：只在裁剪区间内绕（区间由姿势编辑器时间轴设定，默认全片）
		var lo := float(npz_play_min())
		var hi := float(npz_play_max())
		if _playhead > hi or _playhead < lo:
			_playhead = lo
			_cursor = 0

	# 丢弃已播完的帧（流式模式限制内存；循环回放不丢帧，回绕需完整数据）
	while not _loop_mode and _frames.size() >= 2 and float(_frames[1]["t"]) <= _playhead:
		_frames.pop_front()
		_cursor = maxi(_cursor - 1, 0)
	# 老流（ardy）：缓冲耗尽保持最后一帧姿势；持续耗尽视为停流（让 look_at 接管头部）
	if not _adaptive and not _loop_mode:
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
	var world_factor: float = _model_stage.target_height / SOMA_HUMAN_HEIGHT \
		if _model_stage != null else 1.0
	var root_delta: Vector3 = (root_pos - _root_origin) * world_factor
	# Y 改按腿长比例：髋踝垂直压缩等比 → 坐/蹲深度与 soma 腿形一致（总身高比例
	# 会过度下压——模型腿占身比小于 somaskel77）。无 feet 的会话退回总身高比例。
	if _leg_yfactor > 0.0 and f0["feet"] != null:
		root_delta.y = (root_pos.y - _root_origin.y) * _leg_yfactor
	if LOCK_ROOT_XZ:
		root_delta = Vector3(0.0, root_delta.y, 0.0)   # 原地动作：只保留蹲起/跳跃的升降
	if _model_stage != null:
		_model_stage.set_motion_offset(root_delta)
		_applied_offset = root_delta

	var _head_delta_ready := false
	var _head_delta := Basis.IDENTITY   # 本帧头部限位的世界系修正增量

	for g_idx in _apply_order:
		var src_name: String = _src_names[_src_of_gidx[g_idx]]
		var g_source: Quaternion = f0["rots"][_src_of_gidx[g_idx]]
		if _frames.size() >= 2:
			g_source = g_source.slerp(f1["rots"][_src_of_gidx[g_idx]], alpha)
		# G_T = q · T(b)：T(b) 是该骨的一致 T-pose 全局帧（父骨递推 + 局部最短
		# 弧，扭转确定）。全用 Basis 复合（= 标准矩阵乘法，语义无歧义；四元数 *
		# 的顺序别扭）。
		var gT_basis: Basis = Basis(g_source) * _tpose_of(g_idx)
		# 注视接管期间动作不写头颈骨的 pose（look_at 每帧覆盖，避免打架），
		# 但 _gT_frame 必须照常更新：它是所有映射骨的锚点帧缓存，跳过写入会让
		# "以头颈骨为锚祖先的骨"拿到陈旧/缺失的键（真机 Out of bounds 252 刷屏
		# + process_motion 中断 + 上半身停更只剩根位移 = 模型滑行瞬移的根因）。
		if _look_owns_head and _look_driven.has(g_idx):
			# 注视全权接管：头颈链必须和"未接入动作"时**完全同一套骨、同一个
			# rest 姿态**。只写 _gT_frame 不够——Neck1（DEF/ORG-spine.003）
			# 不在 look 的写入集里（HEAD_SYNC_BONES 是 .004/.005/MCH），留下
			# 动作写的前倾/侧弯脖子，look 的转头就会以歪脖子为支点：抬头时
			# 后脑/头顶插进胸口（真机"头嵌入身体"）。这里每帧把动作驱动过的
			# 头颈骨复位到 rest，随后 look_at 再按它自己的骨集写（等价无动作）。
			# _gT_frame 必须写**复位后的真实全局**（锚×rest 局部），不能写动作帧
			# gT_basis：手臂链的锚点祖先正是 ORG-spine.003，若按动作帧算手臂
			# 局部、父骨却已复位，双臂会整体差"复位差"（坐姿颈前倾 53° → 双臂
			# 拧 53°，上身看着后仰——story/look 模式专属，站走不暴露）。
			var anc0: int = _anchor_ancestor[g_idx]
			var anchor0: Basis = (_gT_frame[anc0] if (anc0 >= 0 and _gT_frame.has(anc0))
				else Basis.IDENTITY) * _anchor_path[g_idx]
			_gT_frame[g_idx] = anchor0 * _rest_local_basis[g_idx]
			skeleton.reset_bone_pose(g_idx)
			continue

		# 头部限位：以 DEF 头骨为探针，在"胸口 × rest 头姿"坐标系里先限总摆角
		# 再限欧拉分量（对齐 look_at 包络），得出一个世界系修正增量，统一应用到
		# 全部 Head 目标（DEF/ORG/MCH 三链同步修正，头 mesh 与头发一致）。
		# rest 姿势零修正；look_at 接管期间跳过（注视有自己的限位）；npz 循环回放
		# 期间也跳过——离线 npz 是用户选定的内容，与 pose_editor 回放保持一致。
		var clamp_active := head_clamp_enabled and not _loop_mode and not _look_owns_head
		if src_name == _chest_src_name and g_idx == _chest_idx \
				and clamp_active and _head_probe_idx >= 0:
			var gs_head: Quaternion = f0["rots"][_src_of_gidx[_head_probe_idx]]
			if _frames.size() >= 2:
				gs_head = gs_head.slerp(f1["rots"][_src_of_gidx[_head_probe_idx]], alpha)
			_head_delta = _compute_head_clamp_delta(gT_basis, gs_head)
			_head_delta_ready = true
		elif src_name == "Head" and clamp_active and _head_delta_ready:
			gT_basis = _head_delta * gT_basis

		# 锚点：最近映射祖先的本帧全局 × 沿途 rest 旋转积；无映射祖先时 path
		# 已是从骨架根到父骨的完整 rest 链（其上方全部静止）。
		# _gT_frame 理论上恒有键（跳过骨也更新），这里防御性退化到 rest 帧
		# 并打一次诊断（缺键意味着上游有时序洞，宁可姿势退 rest 也不中断
		# process_motion——中断会让炸点之后的所有骨骼停更）。
		var anc: int = _anchor_ancestor[g_idx]
		if anc >= 0 and not _gT_frame.has(anc):
			if not _anchor_missing_warned:
				_anchor_missing_warned = true
				push_warning("ArdyMotionClient: 锚点帧缺失 anc=%d g_idx=%d src=%s look_owns_head=%s —— 退化 rest 帧（一次性诊断）"
						% [anc, g_idx, src_name, _look_owns_head])
		var anchor_basis: Basis = (_gT_frame[anc] if (anc >= 0 and _gT_frame.has(anc)) else Basis.IDENTITY) \
			* _anchor_path[g_idx]
		var pose_basis: Basis = anchor_basis.inverse() * gT_basis
		skeleton.set_bone_pose_rotation(g_idx, pose_basis.get_rotation_quaternion().normalized())
		_gT_frame[g_idx] = gT_basis

	# ---- 腿部两骨 IK：把脚踝精确踩到 ardy 轨迹（覆盖上面的腿骨旋转写入） ----
	# 旋转传递只保证段方向；ardy 里"骨盆移动、脚不动"的补偿编码在腿骨旋转里，
	# 而两副骨架骨长比例不同，只有位置级 IK 能同时做到脚贴地和走路真迈步。
	# 目标在骨架系内直接补偿根位移：MotionAnchor 与骨架同父链，两者基包含相同
	# 的节点旋转（转台 model_rotation、AR 位姿），世界系做 B⁻¹·W 时旋转严格
	# 抵消。曾在世界系用未旋转的 root_delta 扣除，转视角（模型旋转）时坐姿
	# 踝目标摆动 0.5m+，腿跟着视角转、只有 model_rotation=0 时正确。
	if not _leg_ik.is_empty() and f0["feet"] != null \
			and (_frames.size() < 2 or f1["feet"] != null):
		var model_scale: float = _model_stage.model_scale if _model_stage != null else 1.0
		var wfactor: float = _model_stage.target_height / SOMA_HUMAN_HEIGHT \
			if _model_stage != null else 1.0
		var k := wfactor / model_scale   # ardy 米 -> 骨架（GLB）单位
		for side in ["L", "R"]:
			var leg: Dictionary = _leg_ik[side]
			var si := 0 if side == "L" else 1
			var f_now: Vector3 = f0["feet"][si].lerp(f1["feet"][si], alpha)
			# 骨架系目标 = rest 踝 + 踝轨迹增量 − 根位移（LOCK_ROOT_XZ 后的
			# root_delta 就是 anchor 实际应用的偏移，骨架系里只差除以 model_scale）
			var target: Vector3 = leg.rest_ankle \
				+ (f_now - _feet_origin[si]) * k + _feet_pose_off[si] * k \
				- root_delta / model_scale
			_solve_leg_ik(leg, target, _gT_frame[leg.foot])

	active = true


## 解析两骨 IK：大腿/小腿写为摆动对齐后的 rest 姿势，脚保留 ardy 朝向
## （foot_gT 为重定向循环算出的脚的全局目标）、相对 IK 后的小腿全局重算局部。
## 膝极向逐帧取"旋转传递路径膝盖"（本函数覆盖前的 DEF-shin 全局位姿）相对
## 髋→踝目标 连线的凸向——盘腿等深屈姿势的腿平面随姿态旋转，固定 rest 极向
## （屈膝朝前）会把膝盖压向地面；旋转路径的膝凸向编码了 ardy 腿平面，走路时
## 与固定极向等价。凸向退化（腿伸直）时回退 rest 极向。
func _solve_leg_ik(leg: Dictionary, target: Vector3, foot_gT: Basis) -> void:
	var h: Vector3 = skeleton.get_bone_global_pose(leg.thigh).origin
	var knee_rot: Vector3 = skeleton.get_bone_global_pose(leg.shin).origin
	var d: Vector3 = target - h
	var pole: Vector3 = leg.pole
	if d.length_squared() > 1e-12:
		var t_proj := clampf((knee_rot - h).dot(d) / d.length_squared(), 0.0, 1.0)
		var bulge: Vector3 = knee_rot - (h + d * t_proj)
		if bulge.length() > 1e-4:
			pole = bulge.normalized()
	var dist: float = clampf(d.length(), absf(leg.l1 - leg.l2) + 1e-3, leg.l1 + leg.l2 - 1e-3)
	var dir: Vector3 = d.normalized() if d.length() > 1e-9 else Vector3(0, -1, 0)
	var cos_a: float = clampf((leg.l1 * leg.l1 + dist * dist - leg.l2 * leg.l2)
		/ (2.0 * leg.l1 * dist), -1.0, 1.0)
	var a1: float = acos(cos_a)
	var axis: Vector3 = dir.cross(pole)
	axis = axis.normalized() if axis.length() > 1e-6 else Vector3(0, 0, 1)
	var thigh_dir: Vector3 = dir.rotated(axis, a1)
	var knee: Vector3 = h + thigh_dir * leg.l1
	var closest: Vector3 = h + dir * (dir.dot(knee - h))
	if (knee - closest).dot(pole) < 0.0:   # 极向校验：膝盖必须在 pole 一侧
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
## 以 DEF 头骨为探针：先限"头相对胸口的 rest 增量"的总摆角，再按 look_at 包络
## （yaw/pitch/roll）限欧拉分量；未超限时返回单位阵。
func _compute_head_clamp_delta(chest_gT: Basis, gS_head: Quaternion) -> Basis:
	var gT_probe: Basis = Basis(gS_head) * _tpose_of(_head_probe_idx)
	var rel: Basis = chest_gT.inverse() * gT_probe
	var excess: Basis = _head_rel_rest[_head_probe_idx].inverse() * rel
	var q: Quaternion = excess.get_rotation_quaternion()
	var ang := q.get_angle()
	var axis := q.get_axis()
	if ang > PI:   # 转角以短方向计
		axis = -axis
		ang = TAU - ang
	if ang > deg_to_rad(HEAD_TOTAL_LIMIT_DEG):
		excess = Basis(Quaternion(axis, deg_to_rad(HEAD_TOTAL_LIMIT_DEG)))
	var e: Vector3 = excess.get_euler(EULER_ORDER_YXZ)
	var c := Vector3(
		clampf(e.x, -deg_to_rad(HEAD_PITCH_DOWN_DEG), deg_to_rad(HEAD_PITCH_UP_DEG)),
		clampf(e.y, -deg_to_rad(HEAD_YAW_LIMIT_DEG), deg_to_rad(HEAD_YAW_LIMIT_DEG)),
		clampf(e.z, -deg_to_rad(HEAD_ROLL_LIMIT_DEG), deg_to_rad(HEAD_ROLL_LIMIT_DEG)))
	if (c - e).length() > 1e-6:
		excess = Basis.from_euler(c, EULER_ORDER_YXZ)
	# 世界系增量：使 gT_probe -> chest · rel_rest · excess_clamped
	return chest_gT * excess * _head_rel_rest[_head_probe_idx].inverse() * chest_gT.inverse()

