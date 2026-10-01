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
var body_collider_strength := 0.9       # 身体刚性，单帧最大旋离弧度（比手更大）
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

# 碰撞接触中的角度限位回收：碰撞把骨尖推出体外、限位又把骨尖往「跟随父骨的
# 目标姿态」拉，两者方向相反。若限位硬性生效，链永远弯不出绕开身体所需的角度
# （长发穿肚子的元凶）。因此接触中按慢速率收回、松开后按快速率收回，都不突跳。
const CONTACT_RECOVER_RATE := 4.0   # 未接触时超限角的收回速率（弧度/秒）
const CONTACT_RECOVER_RATE_SLOW := 0.5  # 接触中超限角的收回速率（弧度/秒），远小于碰撞推力
var _contact := false               # 本帧该骨是否被碰撞体推出过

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
	wind_enabled = bool(params.get("wind_enabled", wind_enabled))
	wind_strength = maxf(0.0, float(params.get("wind_strength", wind_strength)))
	wind_gust = maxf(0.0, float(params.get("wind_gust", wind_gust)))
	wind_speed = maxf(0.0, float(params.get("wind_speed", wind_speed)))
	excluded_chain_bases = params.get("excluded_chain_bases", excluded_chain_bases) as Array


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
	var cur: Quaternion = e["cur"]
	var dq := (goal * cur.inverse()).normalized()
	var axis := dq.get_axis()
	var ang := dq.get_angle()
	if ang > 0.0001 and axis.length_squared() > 0.0001:
		e["vel"] = (e["vel"] as Vector3) * damping + axis * (ang * stiffness)
	e["vel"] = (e["vel"] as Vector3) + down * (gravity * delta)
	if wind_dir.length_squared() > 0.0001 and wind_mag > 0.0:
		e["vel"] = (e["vel"] as Vector3) + wind_dir * (wind_mag * (e["sway"] as float) * delta)

	var vel: Vector3 = e["vel"]
	var vlen := vel.length()
	if vlen > 0.0001:
		var step := vlen * delta
		cur = (Quaternion(vel / vlen, step) * cur).normalized()

	# 碰撞先于角度限位：限位把骨尖往目标姿态拉、碰撞把骨尖往体外推，方向相反，
	# 顺序错了限位会每帧把刚推出的骨尖又拉回体内。白名单骨不做身体碰撞。
	_contact = false
	if not colliders.is_empty():
		cur = _resolve_collisions(e, cur, colliders, hand_collider_strength, hand_collider_radius_bonus)
	if not body_colliders.is_empty() and not e["no_body_collide"]:
		cur = _resolve_body_collisions(e, cur, body_colliders)

	var dev := _q_angle(cur, goal)
	var maxa: float = e["max"]
	if dev > maxa and maxa > 0.0:
		# 超限角按限速收回（接触中用慢速率），不再一帧拉回——既允许链为绕开
		# 身体临时弯出更大角度，松开后也平滑回正不突跳
		var rate := CONTACT_RECOVER_RATE_SLOW if _contact else CONTACT_RECOVER_RATE
		var back := minf(dev - maxa, rate * delta)
		cur = goal.slerp(cur, (dev - back) / dev).normalized()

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


# 身体碰撞：与手部碰撞类似，但带了「静止参考」——只有当骨段末端比静止时更深入
# 身体才会施加排斥，从而不会把本来就贴身的头发/裙摆从静止姿态里顶出来。
func _resolve_body_collisions(e: Dictionary, cur: Quaternion, body_colliders: Array) -> Quaternion:
	var pivot := _bone_pos(e["bone"])
	var tip := _tip_pos(e)
	var r := tip - pivot
	var rlen := r.length()
	if rlen < 0.0001:
		return cur
	var rdir := r / rlen
	var rest_tip := _rest_tip_of(e)
	for c in body_colliders:
		var cp: Vector3 = c["pos"]
		var cr: float = float(c["radius"])
		var dv := tip - cp
		var d := dv.length()
		if d < 0.0001:
			continue
		# 静止姿态下末端到静止球心的距离；只允许比静止更深入时才排斥。
		# 必须用静止球心——当前球心随姿态移动，球一动 rest_d 就被动变小，
		# 贴身头发被误判深入而遭持续推挤
		var rest_d := (rest_tip - (c["rest_pos"] as Vector3)).length()
		var limit := minf(cr, rest_d)
		if d >= limit:
			continue
		var n := dv / d
		var axis := rdir.cross(n)
		var alen := axis.length()
		if alen < 0.0001:
			continue
		axis = axis / alen
		var ratio := (limit - d) / maxf(limit, 0.0001)
		var ang := clampf(ratio * body_collider_strength, 0.0, 0.5)
		cur = (Quaternion(axis, ang) * cur).normalized()
		_contact = true
	return cur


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
