extends Node3D
## 弹簧骨（次生运动 / 二次运动）模拟。
## 让 VRoid 风格模型的头发 / 裙子 / 大衣 / 围巾骨骼相对父骨骼做带惯性的弹簧摆动，
## 模拟头发与衣物的自然晃动。命名符合规律即可自动识别，无需写死骨骼名。
## 额外叠加一阵「自然微风」：风力时大时小、方向缓缓变化，让模型静止时也能看出摆动。

var skeleton: Skeleton3D

# ---- 调参区（可在检查器 / 运行时修改）----
var stiffness := 0.3        # 回正力度：越大越硬、越跟手（约 0.02 ~ 0.6）
var damping := 0.78         # 阻力：越大摆动衰减越快（0 ~ 1，越接近 1 越稳，但过大会“回太慢”）
var gravity := 1            # 重力下垂强度：0 关闭，越大发梢/衣摆越垂
var gravity_direction := Vector3.DOWN
# 线性惯性（Dynamic Bone 的 inert 同思路）：链基座线加速度让梢部"滞后"——
# 走路上下颠簸 / 位置轨道平移 / 拖拽模型这些纯平移此前完全不激励旋转弹簧
# （外力只有重力+风，且竖直颠簸对竖直发段力矩≈0），行走剧情头发因此笔直
# 僵硬像杆。折算成等效角加速度并入 vel（力式，与重力同量纲：1g ≈ gravity 1.0），
# 受既有阻尼/限位/碰撞约束，不引入新的抖动源。0 关闭。
var inertia := 1.0
# 刚性随动系数（feedforward 占比）：1.0 = 父链转动完全刚性带动（现状）；
# <1 留出少量相对漂移 = 发丝拖尾。走路剧情注视系统持续转头（实测 ~50°/s），
# 完全刚性下长后髪绕竖直轴转动零相对形变（重力对绕竖轴旋转无力矩），
# 观感就是"头发没物理"。0.9 = 90% 即时跟随 + 10% 交还给弹簧动力学拖尾；
# 快速扫头时漂移变大会被既有角度限位兜住，不回到旧版全追 lag 的打转。
var follow := 0.9
var max_angle_deg := 18.0   # 每个骨节相对其父骨的最大偏离角（度）
var tip_angle_deg := 40.0   # 链末梢额外放宽的角度（度），让发梢更飘

# ---- 风（微风扰动，让静止时也能看到自然摇摆）----
var wind_enabled := true
var wind_strength := 0.2    # 风力基准大小，越大摆得越厉害
var wind_gust := 0.7        # 阵风波动幅度：风力在 [strength - gust, strength + gust] 间起伏
var wind_speed := 0.2       # 风变化快慢，越大风向/风力改变越频繁
var wind_tilt := 0.15       # 风的上下分量，0 为纯水平风
var wind_seed := 0          # 风场随机种子，0 表示每次运行取随机值
var excluded_chain_bases: Array = []  # 不由弹簧驱动的链组，例如布料裙子

# ---- 手部碰撞（软排斥，让头发/裙子不会被子直接穿过）----
var hand_colliders: Array = []          # [{ "pos": Vector3(世界坐标), "radius": float }]，由 receiver.gd 每帧写入
var hand_collide_enabled := true        # 是否启用手部碰撞
var hand_collider_strength := 0.5       # 单帧最多把骨尖旋离多少弧度（越大越“推不开”）
var hand_collider_radius_bonus := 0.02  # 在关键点半径之上附加的骨骼碰撞球半径（米）

# ---- 身体碰撞（让头发/裙子不穿入身体，身体是刚性、排斥更强）----
var body_collide_enabled := true
var body_push_accel := 120.0            # 穿透逃逸角加速度基数（rad/s²，ratio=1 时）。
# 身体碰撞以「力」形式并入 vel（角加速度），不直接转 cur：直接转 cur 是逐帧
# 位移注入——贴身发链（前髪/横髪贴着头球表面）在软弹簧追赶期间骨尖长时间
# 处于球内，位移式推力每帧都打满（实测推角预算 7.6°/帧持续饱和），表现为
# 头发持续抽搐；不限预算时单帧被多球合力推 45°+，与弹簧回正拉锯成推拉
# 极限环（发条每秒数圈打转）。力形式经 vel 积分是连续运动；配合非弹性
# 墙面（入射速度取消），贴面驻留时 ratio→0 力归零，无稳态激励。
var contact_vel_damp := 0.6             # 碰撞接触帧的额外角速度衰减（0~1，1=不衰减）。
# 碰撞是非弹性的：不泄速度的话骨尖被推出去又摆回来，无限循环。
# 身体碰撞骨：名称 → 半径（骨骼局部空间单位，即缩放前的模型单位；可在检查器/运行时改）。
# 脊柱从骨盆到头一圈球：长后髪（11 链 × 8 骨，发梢垂到膝高）在抬头时会整体
# 摆向躯干前方——没有腹部/胸口球时会直接从肚子里穿出来。
const BODY_COLLIDERS := [
	{"bone": "head", "radius": 0.11},          # 头：抬头/低头时长发扫过后脑不穿颅
	{"bone": "neck", "radius": 0.12},          # 脖子：防止后侧头发穿入脖颈
	{"bone": "ORG-spine.004", "radius": 0.30}, # 上胸/肩颈：防止头发穿入上背部
	{"bone": "ORG-shoulder.L", "radius": 0.13},# 左肩
	{"bone": "ORG-shoulder.R", "radius": 0.13},# 右肩
	{"bone": "ORG-spine.003", "radius": 0.16}, # 胸口：长发从胸口穿出
	{"bone": "ORG-spine.002", "radius": 0.14}, # 腰部
	{"bone": "ORG-spine.001", "radius": 0.14}, # 腹部：抬头时发梢从肚子穿出
	{"bone": "ORG-spine", "radius": 0.16},     # 骨盆
]

# 每根弹簧骨一份运行时状态，按「链根 → 链梢」顺序展开存储
var _entries: Array = []

# 角度限位回收：直接 slerp（不注入速度——速度注入会经阻尼残留累积成持续
# 打转），但 (a) 速率按超限量自适应：小超限（贴身发链自然贴面）用慢速率，
# 保住「链弯出身体所需角度」的缠绕语义；大超限（发丝被快扫动整条翻过头骨等
# 非物理折叠态）用快速率——慢速率下要 5s+ 才恢复，期间碰撞力在球内乱推
# （= 抽搐/打转）。(b) 恢复轴先经墙面投影，去掉「会加深穿透」的分量——
# 恢复沿体表滑向 goal，永不把骨尖拽进体内。
const CONTACT_RECOVER_RATE := 4.0        # 大超限（折叠态）的收回速率（弧度/秒）
const CONTACT_RECOVER_RATE_SLOW := 0.5   # 小超限（贴面缠绕）的收回速率（弧度/秒）
const CONTACT_RECOVER_EXCESS := 1.05     # 快慢速率之间的过渡超限量（弧度，≈60°）
var _contact := false               # 本帧该骨是否被碰撞体推出过
# 本帧穿透墙缓存（力阶段写入）：恢复轴投影用，元素 {cp: Vector3, n: Vector3, tip: Vector3}
var _walls: Array = []

# 身体碰撞白名单（精确骨名）：这些骨不做身体碰撞检测。它们在限位允许的角度内
# 绕不开碰撞球（如後ろ髪7 的后颈短发包，抬头时被 head 球压住），满力推只会和
# 弹簧回正拉锯、以每秒数圈的速率打转——宁可接受这一撮穿模，换其余头发满力
# 防穿模且不打转。
const NO_BODY_COLLIDE_BONES := ["後ろ髪7"]

# 身体碰撞骨（setup 时解析好索引，避免每帧查找）
var _body_colliders: Array = []   # [{ "idx": int, "radius": float, "rest_pos": Vector3 }]

# 平滑随机噪声，用来驱动风力和风向的「自然」起伏
var _noise := FastNoiseLite.new()
var _wind_time := 0.0

# 多节链根骨规律：<组><序号>_0[.L/.R]，子骨 _1、_2 …
const _MULTI_RE := "^(hairband|スカート|ロングコート|後ろ髪)([0-9]+)_0(\\.[LR])?$"
# 单节发丝/配饰规律：前髪1、横髪1、スカーフ1、後ろ髪7 等
const _SINGLE_RE := "^(前髪|横髪|スカーフ|後ろ髪)[0-9]+$"


func _init() -> void:
	# 用连续 simplex 噪声，让风平滑、无突变
	_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX
	_noise.frequency = 1.0
	_noise.seed = wind_seed if wind_seed != 0 else int(Time.get_ticks_usec() & 0x7fffffff)


func setup(sk: Skeleton3D) -> void:
	skeleton = sk
	_build_entries()
	_build_body_colliders()
	print("SpringBones: %d 条链 / %d 根弹簧骨 / %d 个身体碰撞球" % [_chains_count(), _entries.size(), _body_colliders.size()])


func configure(params: Dictionary) -> void:
	stiffness = maxf(0.0, float(params.get("stiffness", stiffness)))
	damping = clampf(float(params.get("damping", damping)), 0.0, 1.0)
	gravity = float(params.get("gravity", gravity))
	inertia = maxf(0.0, float(params.get("inertia", inertia)))
	follow = clampf(float(params.get("follow", follow)), 0.0, 1.0)
	wind_enabled = bool(params.get("wind_enabled", wind_enabled))
	wind_strength = maxf(0.0, float(params.get("wind_strength", wind_strength)))
	wind_gust = maxf(0.0, float(params.get("wind_gust", wind_gust)))
	wind_speed = maxf(0.0, float(params.get("wind_speed", wind_speed)))
	excluded_chain_bases = params.get("excluded_chain_bases", excluded_chain_bases) as Array
	body_push_accel = maxf(0.0, float(params.get("body_push_accel", body_push_accel)))
	contact_vel_damp = clampf(float(params.get("contact_vel_damp", contact_vel_damp)), 0.0, 1.0)


func reset_state() -> void:
	_build_entries()
	_build_body_colliders()


func _chains_count() -> int:
	var seen := {}
	for e in _entries:
		seen[e["chain_id"]] = true
	return seen.size()


# 根据命名规律识别所有弹簧骨链，并初始化每根骨的状态。
# 休息姿态在 setup 的这一刻采集（此刻即模型初始 rest 姿态）。
func _build_entries() -> void:
	var chains: Array = []
	var taken := {}

	var multi := RegEx.new()
	multi.compile(_MULTI_RE)
	for i in skeleton.get_bone_count():
		var name := skeleton.get_bone_name(i)
		var m := multi.search(name)
		if m == null:
			continue
		var base := m.get_string(1)
		if excluded_chain_bases.has(base):
			continue
		var num := m.get_string(2)
		var side := m.get_string(3)
		var chain := PackedInt32Array()
		var k := 0
		while true:
			var nm := "%s%s_%d%s" % [base, num, k, side]
			var b := skeleton.find_bone(nm)
			if b < 0:
				break
			chain.append(b)
			taken[nm] = true
			k += 1
		if chain.size() > 0:
			chains.append(chain)

	var single := RegEx.new()
	single.compile(_SINGLE_RE)
	for i in skeleton.get_bone_count():
		var name := skeleton.get_bone_name(i)
		if taken.has(name):
			continue
		var sm := single.search(name)
		# 单节链同样尊重 excluded_chain_bases：acc shirt（胸口蝴蝶结）的蒙皮
		# 全部挂在 スカーフ 骨上而模型里并没有围巾网格，弹簧摆这些骨没有
		# 任何视觉对象跟随，只会每帧拽布料的钉扎点，是布料持续抖动的激励源
		if sm != null and not excluded_chain_bases.has(sm.get_string(1)):
			var chain := PackedInt32Array()
			chain.append(i)
			chains.append(chain)

	_entries.clear()
	var max_rad := deg_to_rad(max_angle_deg)
	var tip_rad := deg_to_rad(tip_angle_deg)
	for ci in chains.size():
		var chain: PackedInt32Array = chains[ci]
		var prev := -1
		for j in chain.size():
			var b: int = chain[j]
			var parent := skeleton.get_bone_parent(b)
			var rest := Quaternion.IDENTITY
			if parent >= 0:
				var pb := skeleton.get_bone_global_pose(parent).basis
				var bb := skeleton.get_bone_global_pose(b).basis
				rest = (pb.inverse() * bb).get_rotation_quaternion()
			var is_tip := (j == chain.size() - 1)
			# sway：风对该骨的影响权重。越靠链梢越大，再叠加每根骨各自的差异，
			# 让不同发丝/衣摆不会整齐划一地同向摆动。
			var sway := (float(j + 1) / float(chain.size())) * (0.6 + 0.8 * _hash01(float(b)))
			_entries.append({
				"bone": b,
				"chain_id": ci,
				"anchor": parent if prev < 0 else -1,
				"parent_spring": prev,
				"next_spring": -1,
				"rest": rest,
				"max": max_rad + (tip_rad if is_tip else 0.0),
				"cur": skeleton.get_bone_global_pose(b).basis.get_rotation_quaternion(),
				"vel": Vector3.ZERO,
				"sway": sway,
				"rest_tip": skeleton.get_bone_global_pose(b).origin,
				"no_body_collide": NO_BODY_COLLIDE_BONES.has(skeleton.get_bone_name(b)),
			})
			if prev >= 0:
				_entries[prev]["next_spring"] = _entries.size() - 1
			prev = _entries.size() - 1


# 把 BODY_COLLIDERS 里的骨骼名解析成索引（找不到的骨骼自动跳过），避免每帧查找
func _build_body_colliders() -> void:
	_body_colliders.clear()
	for bc in BODY_COLLIDERS:
		var idx := skeleton.find_bone(bc["bone"])
		if idx < 0:
			push_warning("SpringBones: 找不到身体碰撞骨 %s，已跳过" % bc["bone"])
			continue
		# rest_pos：静止姿态下的球心。「静止贴合深度」参考必须用静止球心——
		# head/neck 等球随姿态移动，若用当前球心，球一移动 rest_d 就被动变小，
		# 贴身头发被误判"比静止更深"而遭持续推挤（抬头头发打转的元凶）
		_body_colliders.append({"idx": idx, "radius": float(bc["radius"]), "rest_pos": _bone_pos(idx)})


# 每帧驱动一次。delta 为秒。
func process_spring(delta: float) -> void:
	if skeleton == null or _entries.is_empty() or not is_instance_valid(skeleton):
		return
	delta = clampf(delta, 0.0, 0.05)
	var down := skeleton.global_transform.basis.inverse() * gravity_direction
	if down.length_squared() > 0.0001:
		down = down.normalized()
	var wind := _sample_wind(delta)
	var wind_dir: Vector3 = (skeleton.global_transform.basis.inverse() * (wind["dir"] as Vector3)).normalized()
	var wind_mag: float = wind["mag"]
	# 把手部碰撞球一次性变换到骨骼局部空间，避免在每根骨里重复变换
	var colliders := _prepare_colliders()
	var body_colliders := _prepare_body_colliders()
	for f in _entries.size():
		_step(int(f), down, wind_dir, wind_mag, delta, colliders, body_colliders)


func _step(f: int, down: Vector3, wind_dir: Vector3, wind_mag: float, delta: float, colliders: Array, body_colliders: Array) -> void:
	var e: Dictionary = _entries[f]
	var parent_rot := Quaternion.IDENTITY
	var ps: int = e["parent_spring"]
	if ps >= 0:
		parent_rot = _entries[ps]["cur"]
	else:
		var a: int = e["anchor"]
		if a >= 0:
			parent_rot = skeleton.get_bone_global_pose(a).basis.get_rotation_quaternion()

	var goal := (parent_rot * (e["rest"] as Quaternion)).normalized()
	# 刚性随动（feedforward）：真实头发长在头皮上，父链（头骨/上节发骨）转动时
	# 发骨应被刚性「带动」，弹簧只负责相对形变的缓慢动力学。旧实现把弹簧摆在
	# 骨架空间里逐帧追 goal，父链快转（剧情/导出里头随相机扫动 360°/s）时发丝
	# 滞后可达 120°+——整条刘海翻过头骨折进碰撞球内部，碰撞推力又在球内乱甩，
	# 蒙皮其上的布料（acc hair 缎带）rest 目标跟着甩 = 视频里头发抽搐/打转。
	# 本帧 goal 的旋转增量即父链增量（rest 恒定），以角速度并入 vel；放在阻尼
	# 与接触泄能之后——头动不是发动的，不吃发丝阻尼。弹簧追赶项不变。
	var prev_goal: Quaternion = e.get("prev_goal", goal)
	e["prev_goal"] = goal
	var cur: Quaternion = e["cur"]
	var dq := (goal * cur.inverse()).normalized()
	var axis := dq.get_axis()
	var ang := dq.get_angle()
	if ang > 0.0001 and axis.length_squared() > 0.0001:
		e["vel"] = (e["vel"] as Vector3) * damping + axis * (ang * stiffness)
	e["vel"] = (e["vel"] as Vector3) + down * (gravity * delta)
	if wind_dir.length_squared() > 0.0001 and wind_mag > 0.0:
		e["vel"] = (e["vel"] as Vector3) + wind_dir * (wind_mag * (e["sway"] as float) * delta)

	# 线性惯性激励：链基座（本骨原点）的世界线加速度 → 梢部滞后 → 等效角加速度。
	# 力式注入（与重力/风同通道），经阻尼/限位/碰撞消化，不会瞬移骨骼。
	# 传送级跳变（>0.3m，换 npz/scrub 重摆）直接重置速度记忆不激励；双重差分
	# 噪声大，逐帧向自身平滑一次并限幅 3g。
	var d := maxf(delta, 1e-4)
	var bp := skeleton.global_transform * _bone_pos(e["bone"])
	var pbp: Vector3 = e.get("prev_bp", bp)
	e["prev_bp"] = bp
	var acc := Vector3.ZERO
	if (bp - pbp).length() < 0.3:
		var bv := (bp - pbp) / d
		acc = (bv - (e.get("prev_bv", bv) as Vector3)) / d
		e["prev_bv"] = bv
	else:
		e["prev_bv"] = Vector3.ZERO
	acc = skeleton.global_transform.basis.inverse() * acc
	acc = (acc.lerp(e.get("sacc", acc) as Vector3, 0.4) as Vector3).limit_length(30.0)
	e["sacc"] = acc
	if inertia > 0.0 and acc.length_squared() > 1e-6:
		var seg := _tip_pos(e) - _bone_pos(e["bone"])   # 本段方向（枢轴→梢）
		var torque := seg.cross(-acc)                    # 梢滞后于基座加速度的方向
		if torque.length_squared() > 1e-10:
			e["vel"] = (e["vel"] as Vector3) + torque.normalized() \
				* (acc.length() / 9.8 * inertia * d)

	# 身体碰撞力：穿透排斥以角加速度并入 vel，随积分连续把骨尖推离身体。
	# 白名单骨不做身体碰撞（ 後ろ髪7：限位角度内绕不开 head 球，推只会打转）。
	_contact = false
	_walls.clear()
	e["push"] = 0.0   # 本帧身体碰撞并入 vel 的总角速度（诊断用，rad/s）
	if not body_colliders.is_empty() and not e["no_body_collide"]:
		_apply_body_collision_forces(e, cur, goal, body_colliders, delta)
	if _contact:
		# 非弹性碰撞：接触帧把摆动速度一并泄掉——不泄的话骨尖被推出又摆回，
		# 无限循环；贴着球面的骨尖也才能停住不颤。
		e["vel"] = (e["vel"] as Vector3) * contact_vel_damp

	var dcarry := goal * prev_goal.inverse()
	var caxis := dcarry.get_axis()
	var cang := dcarry.get_angle()
	var carry := Vector3.ZERO
	if cang > 0.0001 and caxis.length_squared() > 0.0001:
		carry = caxis * (cang / delta) * follow   # follow<1：留出的部分成为拖尾

	# 积分速度 = 相对动力学速度 + 刚性随动。随动不写回 e["vel"]：vel 是持久的
	# 相对动力学状态，混入随动会被下一帧阻尼残留、头动被二次计入而过冲。
	var vel: Vector3 = (e["vel"] as Vector3) + carry
	var vlen := vel.length()
	if vlen > 0.0001:
		var step := vlen * delta
		cur = (Quaternion(vel / vlen, step) * cur).normalized()

	# 手部碰撞：保持直接旋离 cur（触感：手推头发即刻让位）。放在积分之后、
	# 角度限位之前——限位把骨尖往目标姿态拉、碰撞往体外推方向相反，顺序错了
	# 限位会每帧把刚推出的骨尖又拉回体内。
	if not colliders.is_empty():
		cur = _resolve_collisions(e, cur, colliders, hand_collider_strength, hand_collider_radius_bonus)

	var dev := _q_angle(cur, goal)
	var maxa: float = e["max"]
	if dev > maxa and maxa > 0.0 and axis.length_squared() > 0.0001:
		# 超限收回：速率随超限量从慢（贴面缠绕语义）升到快（折叠态）；恢复轴
		# 经墙面投影，只保留不加深穿透的分量（沿体表滑向 goal）
		var excess := dev - maxa
		var rate := CONTACT_RECOVER_RATE_SLOW + (CONTACT_RECOVER_RATE - CONTACT_RECOVER_RATE_SLOW) \
			* clampf(excess / CONTACT_RECOVER_EXCESS, 0.0, 1.0)
		var rot_axis := axis
		var tip_now := _tip_pos(e)
		var pivot_now := _bone_pos(e["bone"])
		for w in _walls:
			var rcp: Vector3 = tip_now - (w["cp"] as Vector3)
			var e_out: Vector3 = rcp.cross(w["n"])
			var elen := e_out.length()
			if elen < 0.0001:
				continue
			e_out = e_out / elen
			# 恢复旋转在该墙上的径向分量 < 0 = 会加深穿透，投影掉
			var radial := rot_axis.dot(e_out)
			if radial < 0.0:
				rot_axis = rot_axis - e_out * radial
		var rlen2 := rot_axis.length()
		if rlen2 > 0.0001:
			cur = (Quaternion(rot_axis / rlen2, minf(ang, rate * delta)) * cur).normalized()

	e["cur"] = cur
	skeleton.set_bone_pose_rotation(e["bone"], (parent_rot.inverse() * cur).normalized())


# 采样当前这阵风：返回水平缓慢旋转的方向 + 时大时小的风力。
func _sample_wind(delta: float) -> Dictionary:
	if not wind_enabled:
		return {"dir": Vector3.ZERO, "mag": 0.0}
	_wind_time += delta
	var t := _wind_time * wind_speed
	var g := _noise.get_noise_1d(t)                    # -1 ~ 1，风力起伏
	var mag := wind_strength + g * wind_gust
	if mag < 0.0:
		mag = 0.0
	var angle := _noise.get_noise_1d(t + 37.0) * PI    # 水平方向角 -180° ~ 180°
	var tilt := _noise.get_noise_1d(t + 91.0) * wind_tilt
	var dir := Vector3(cos(angle), tilt, sin(angle))
	if dir.length_squared() < 0.0001:
		dir = Vector3.RIGHT
	return {"dir": dir.normalized(), "mag": mag}


func _q_angle(a: Quaternion, b: Quaternion) -> float:
	var d := clampf(absf(a.dot(b)), 0.0, 1.0)
	return 2.0 * acos(d)


# 把手部碰撞球从世界坐标变换到骨骼局部空间（含模型缩放/旋转/平移）
func _prepare_colliders() -> Array:
	var out: Array = []
	if not hand_collide_enabled or hand_colliders.is_empty():
		return out
	var inv := skeleton.global_transform.affine_inverse()
	for c in hand_colliders:
		if not c is Dictionary:
			continue
		var wp: Vector3 = c.get("pos", Vector3.INF)
		if not is_finite(wp.x) or not is_finite(wp.y) or not is_finite(wp.z):
			continue
		var r: float = float(c.get("radius", 0.0))
		out.append({"pos": inv * wp, "radius": r})
	return out


# 身体碰撞骨本身就是模型内骨骼，取当前全局位姿（骨骼局部空间）作为碰撞球位置，
# 并透传 setup 时记录的静止球心 rest_pos 供「静止贴合深度」参考使用。
func _prepare_body_colliders() -> Array:
	var out: Array = []
	if not body_collide_enabled or _body_colliders.is_empty():
		return out
	for bc in _body_colliders:
		out.append({"pos": _bone_pos(bc["idx"]), "radius": float(bc["radius"]), "rest_pos": bc["rest_pos"]})
	return out


# 骨段末端：旋转该骨时真正被移动的点——链中下一节的关节位置；
# 链末梢没有下一节，沿末段方向按其长度延长一节近似。
func _tip_pos(e: Dictionary) -> Vector3:
	var ns: int = e["next_spring"]
	if ns >= 0:
		return _bone_pos(_entries[ns]["bone"])
	var bl := _bone_pos(e["bone"])
	return bl + (bl - _pivot_pos(e))


# 骨段末端的静止位置（身体碰撞的静止参考用），与 _tip_pos 的运行时点配对
func _rest_tip_of(e: Dictionary) -> Vector3:
	var ns: int = e["next_spring"]
	if ns >= 0:
		return _entries[ns]["rest_tip"]
	var rt: Vector3 = e["rest_tip"]
	var pps: int = e["parent_spring"]
	if pps >= 0:
		return rt + (rt - _entries[pps]["rest_tip"])
	return rt  # 单节链：无父节可参照，退回本关节


# 把骨段末端沿枢轴软推开。枢轴＝该骨自身的原点（骨骼旋转的不动点），
# 被推出的点＝骨段末端（_tip_pos）。旧实现测试本关节位置却旋转本骨自身——
# 本关节位置由父骨决定、不随本骨旋转移动，推力永远作用不到被测点，
# 深穿透时完全失效（长发穿肚子的真正元凶）。
func _resolve_collisions(e: Dictionary, cur: Quaternion, colliders: Array, strength: float, radius_bonus: float) -> Quaternion:
	var pivot := _bone_pos(e["bone"])   # 旋转枢轴＝本骨原点（不动点）
	var tip := _tip_pos(e)              # 骨段末端＝被推出的点
	var r := tip - pivot
	var rlen := r.length()
	if rlen < 0.0001:
		return cur
	var rdir := r / rlen
	for c in colliders:
		var cp: Vector3 = c["pos"]
		var cr: float = float(c["radius"]) + radius_bonus
		var dv := tip - cp
		var d := dv.length()
		if d >= cr or d < 0.0001:
			continue
		var n := dv / d                        # 从碰撞球指向骨段末端的方向
		var axis := rdir.cross(n)              # 绕此轴旋转可把末端推开
		var alen := axis.length()
		if alen < 0.0001:
			continue
		axis = axis / alen
		var ratio := (cr - d) / cr             # 0~1，嵌入越深推得越狠
		var ang := clampf(ratio * strength, 0.0, 0.8)
		cur = (Quaternion(axis, ang) * cur).normalized()
		_contact = true
	return cur


# 身体碰撞力：与手部碰撞同源的「静止参考」判定——只有当骨段末端比静止时更
# 深入身体才会排斥，从而不会把本来就贴身的头发/裙摆从静止姿态里顶出来。
# 与手部碰撞的区别：不直接转 cur，而是把排斥角加速度并入 vel。直接转 cur 是
# 逐帧位移注入——贴身发链在软弹簧追赶期间骨尖长期处于球内，位移式推力每帧
# 都会注入（饱和 = 每帧抽搐；不限 = 打转极限环）；力形式经积分是连续运动，
# ratio→0 时力归零，无稳态激励。
# 推力方向按穿深混合：贴面（ratio 小）用「径向向外」——高效退出且在驻留点上
# 力归零，无抽搐；深入（ratio 大）用「goal 末点相对球心的方向」——骨尖深入
# 球心附近时径向方向本身不稳定（n 随位置剧变，推力乱甩），而 goal 方向稳定，
# 旋转沿枢轴球面把骨尖滑回发丝该在的区域。goal 末点在球内时该方向即最近的
# 球面逃逸点，仍是防穿模。
# 必须用静止球心 rest_pos 算静止距离——当前球心随姿态移动，球一动 rest_d 就
# 被动变小，贴身头发被误判深入而遭持续推挤。
func _apply_body_collision_forces(e: Dictionary, cur: Quaternion, goal: Quaternion, body_colliders: Array, delta: float) -> void:
	var pivot := _bone_pos(e["bone"])
	var tip := _tip_pos(e)
	var r := tip - pivot
	var rlen := r.length()
	if rlen < 0.0001:
		return
	var rdir := r / rlen
	var rest_tip := _rest_tip_of(e)
	var dq_goal := (goal * cur.inverse()).normalized()
	var goal_tip := pivot + (dq_goal * (tip - pivot))
	for c in body_colliders:
		var cp: Vector3 = c["pos"]
		var cr: float = float(c["radius"])
		var dv := tip - cp
		var d := dv.length()
		if d < 0.0001:
			continue
		var rest_d := (rest_tip - (c["rest_pos"] as Vector3)).length()
		var limit := minf(cr, rest_d)
		if d >= limit:
			continue
		_contact = true
		var ratio := (limit - d) / maxf(limit, 0.0001)
		var n_radial := dv / d
		var gv := goal_tip - cp
		var gl := gv.length()
		var n_goal := (gv / gl) if gl > 0.0001 else n_radial
		var n := (n_radial * (1.0 - ratio) + n_goal * ratio).normalized()
		var axis := rdir.cross(n)
		var alen := axis.length()
		if alen < 0.0001:
			continue
		axis = axis / alen
		_walls.append({"cp": cp, "n": n, "tip": tip})
		# 非弹性墙面：绕 axis 正转使骨尖朝 n 外移，vel 在 axis 上的负分量
		# （朝球心推的入射速度）整段取消——不发弹回。切向分量保留，
		# 骨尖贴面滑向 goal 的运动不受影响。
		var vin := (e["vel"] as Vector3).dot(axis)
		if vin < 0.0:
			e["vel"] = (e["vel"] as Vector3) - axis * vin
		# 逃逸力：只负责收缩「已有穿深」（墙面取消入射后不增长的部分），
		# 贴面驻留时 ratio→0 力归零，无稳态激励。
		var w := body_push_accel * ratio * delta
		e["push"] = float(e.get("push", 0.0)) + w
		e["vel"] = (e["vel"] as Vector3) + axis * w


func _bone_pos(idx: int) -> Vector3:
	if idx < 0 or skeleton == null or idx >= skeleton.get_bone_count():
		return Vector3.ZERO
	return skeleton.get_bone_global_pose(idx).origin


func _pivot_pos(e: Dictionary) -> Vector3:
	var ps: int = e["parent_spring"]
	if ps >= 0:
		return _bone_pos(_entries[ps]["bone"])
	var a: int = e["anchor"]
	if a >= 0:
		return _bone_pos(a)
	return Vector3.ZERO


# 把骨骼索引映射到 0~1 的确定性伪随机，给每根骨一个固定但不同的摇摆差异
func _hash01(x: float) -> float:
	return absf(fmod(sin(x * 12.9898) * 43758.5453, 1.0))
