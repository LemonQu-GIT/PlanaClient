extends Node3D
## 通用衣物布料模拟（CPU 版：PBD / Verlet 位置动力学）。
##
## 思路：把目标网格的被模拟表面（surface_index，默认 surf0）的每个顶点当成一个布料质点，
## 用「结构约束（三角形边）+ 弯曲约束（相邻三角形对顶点）」做位置投影，模拟布的
## 拉伸与弯曲；顶部一圈（腰）钉在身体骨骼上跟随身体，手部碰撞球直接推质点，
## 从而产生布料才有的褶皱、局部凹陷与相邻裙摆联动。
##
## 顶点数超出预算的大网格（头发/外套）可开启「抽稀模拟」（sample_cell > 0）：
## 只模拟按空间网格采样的质点子集，渲染网格保留全部原始顶点（UV/顶点色/索引
## 原封不动，材质不可能错），每个原始顶点绑定到最近的粗三角形上跟随变形；
## 位置偏移与法线都取三个质点法线的重心插值（跨粗三角形边界 C0 连续，无硬边），
## 大网格的逐顶点展开用 WorkerThreadPool 分块并行，主线程只做拼接与上传。
##
## 关键前提（已实测确认）：本模型网格顶点本地坐标 == 骨架 rest 世界坐标，
## bind 矩阵在 rest 态恒等，因此直接用顶点原始坐标当 rest 位置即可，无需做 CPU 蒙皮。
##
## 碰撞体：手指碰撞球（世界坐标，每帧由 receiver 写入）+ 身体碰撞（髋部球 +
## 腿部胶囊，挂在骨骼上）。身体碰撞用静止姿态预建的质点邻接表做宽相位，
## 每帧只遍历各碰撞体附近的质点，并放进约束迭代循环里反复推出。


# 跟随面：内衬、描边或其他不属于「被模拟外层」的
# 表面，把它们每个顶点绑定到布料表面（最近三角形重心坐标 + 法向偏移），每帧跟随变形。
class Follower:
	extends RefCounted
	var mesh_instance: MeshInstance3D
	var array_mesh: ArrayMesh
	var n := 0
	var indices := PackedInt32Array()
	var uv := PackedVector2Array()
	var colors := PackedColorArray()
	var positions := PackedVector3Array()
	var normals := PackedVector3Array()
	var normal_sign := 1.0             # 叉积法线 → 存储法线的整体符号（见 _detect_normal_sign）
	# 每个顶点对布料表面的绑定
	var tri := PackedInt32Array()      # 三角形索引；-1-(质点) = 挂点（跟随单质点）
	var bu := PackedFloat32Array()     # 重心坐标 u
	var bv := PackedFloat32Array()     # 重心坐标 v
	var bw := PackedFloat32Array()     # 重心坐标 w
	var noff := PackedFloat32Array()   # 沿三角形法线偏移（带符号）
	var anchor_off := PackedVector3Array()  # 挂点相对质点的静止偏移


var skeleton: Skeleton3D
var cloth_mesh_instance: MeshInstance3D
var array_mesh: ArrayMesh

# 被模拟的表面索引（默认 0）。同网格其余表面全部变成跟随面。
# 用途：acc shirt 的 surf0 是 18 顶点的制服结下衬补丁（2026-10-05 重导出后排在
# surf0），真正的领结+飘带在 surf1，必须指定 surface=1 才能模拟对对象。
var surface_index := 0

# ---- 布料物理参数（可在检查器/运行时调）----
var gravity := 9.8              # 重力加速度（米/秒²）
var damping := 0.8         # Verlet 每帧速度衰减（空气阻力，越接近 1 摆动越持久）
var constraint_iterations := 5  # 每帧约束求解迭代次数，越多越接近刚性布料
var structural_stiffness := 0.9 # 结构（边）刚度 0~1，越大越抗拉伸
var bending_stiffness := 0.7   # 弯曲刚度 0~1，越大越不容易起褶、越挺
var pin_y_margin := 0.075       # 顶部多高的一圈算「腰钉」（米）；越大钉得越牢、露肉越少

# ---- 抽稀模拟（大网格专用）----
var sample_cell := 0.0          # 抽稀格边长（米）。>0 = 只模拟空间网格采样的质点子集，
                                # 渲染仍用全部原始顶点（材质/UV 不变）；0 = 全量模拟
var simulation_interval := 0.0  # 模拟步长（秒）。0 = 自动（质点多用 33ms，少用 16ms）

# ---- 手部碰撞（每帧由 receiver.gd 写入，世界坐标）----
var hand_colliders: Array = []
var hand_collide_enabled := true
var hand_collider_radius_bonus := 0.02   # 手指碰撞球半径附加（米）
var hand_push_strength := 0.85           # 手指推动强度 0~1，越大顶得越开

# ---- 手部捏合拉布（每帧由 hand_client 写入，世界坐标）----
# 捏合开始时吸附捏合点附近的自由质点：inv_mass 置 0 变成随手移动的运动学锚点，
# 其余布料经距离约束挂在锚点上被拉起；捏合消失（手指张开/手离开画面）即释放，
# 释放时保留手部最后速度让布料自然回摆。
# 手感细节：
# - 锚点精确贴在捏合点上（偏移相对最近质点记录），布不会悬在指尖一段距离外；
# - 捏合信号短暂丢失（手部追踪抖动/深度失败）有宽限帧，不会一帧闪断就脱手；
# - 抓取期间 rest_position_strength 按比例削弱，否则头发类强回位布料拉不动。
var hand_grabs: Array = []               # [{id, pos}]：捏合中手的锚点
var grab_enabled := true
var grab_search_radius := 0.15           # 捏合点吸附布料的最大距离（米），捏合点离布超过此值抓不到
var grab_patch_radius := 0.05            # 捏住时带动的邻域半径（米），捏出一小片「捏住」的布面
var grab_release_frames := 10            # 捏合信号丢失后仍保持抓取的模拟帧数（防抖脱手）
var grab_rest_strength_scale := 0.3      # 抓取期间 rest_position_strength 的削弱比例

# ---- 身体碰撞（髋部球 + 腿部胶囊，防止布料穿进身体/腿）----
var body_collide_enabled := true
var body_collider_bone := "hips"         # 用于躯干碰撞的骨骼
var body_collider_radius := 0.16         # 躯干碰撞球半径（米）
var body_push_strength := 0.9
var capsule_margin := 0.15               # 静止姿态预建宽相位邻接表的裕量（米）
# 腿部胶囊：{a, b, radius}，a/b 为骨骼名，胶囊段 = 两骨骼原点连线。
# 为空时用下面的默认值（本模型 Rigify 骨架实测）。半径为模型空间单位，可按体型微调。
var body_capsules: Array = []
const DEFAULT_BODY_CAPSULES := [
	{"a": "DEF-thigh.L", "b": "DEF-thigh.L.001", "radius": 0.065},
	{"a": "DEF-thigh.L.001", "b": "DEF-shin.L", "radius": 0.060},
	{"a": "DEF-shin.L", "b": "DEF-shin.L.001", "radius": 0.050},
	{"a": "DEF-shin.L.001", "b": "DEF-foot.L", "radius": 0.042},
	{"a": "DEF-thigh.R", "b": "DEF-thigh.R.001", "radius": 0.065},
	{"a": "DEF-thigh.R.001", "b": "DEF-shin.R", "radius": 0.060},
	{"a": "DEF-shin.R", "b": "DEF-shin.R.001", "radius": 0.050},
	{"a": "DEF-shin.R.001", "b": "DEF-foot.R", "radius": 0.042},
]

# ---- 内部状态 ----
var _n := 0
var _rest := PackedVector3Array()   # 静止位置（模型空间，质点 = 原顶点或采样代表）
var _pos := PackedVector3Array()    # 当前质点位置
var _prev := PackedVector3Array()   # 上一帧位置（Verlet）
var _inv_mass := PackedFloat32Array()  # 逆质量（0 = 钉死）

# 结构性/弯曲约束
var _sa := PackedInt32Array()
var _sb := PackedInt32Array()
var _slen := PackedFloat32Array()
var _ba := PackedInt32Array()
var _bb := PackedInt32Array()
var _blen := PackedFloat32Array()

# 腰钉（跟随骨骼）
var _pin_idx := PackedInt32Array()
var _pin_bone := PackedInt32Array()
var _pin_bind := PackedVector3Array()  # bind_pose(bone) * rest（骨骼局部静止坐标）

# 原始网格数据（被模拟表面全量，渲染用）
var _decimated := false
var _full_n := 0
var _full_rest := PackedVector3Array()
var _full_uv := PackedVector2Array()
var _full_colors := PackedColorArray()
var _full_indices := PackedInt32Array()
var _full_normals := PackedVector3Array()
var _sample_root := PackedInt32Array()   # 原始顶点 → 质点（抽稀模式）
var _src := PackedInt32Array()           # 质点 → 原始顶点（读蒙皮权重用；全量模式为恒等）
var _skin: Skin                          # bind pose 取钉扎骨骼的静止变换用
var _skin_bones := PackedInt32Array()
var _skin_weights := PackedFloat32Array()
# 渲染顶点 → 粗三角形绑定（抽稀模式）；tri=-1 表示挂点（跟随单质点，见 _bind_anchor/anchor_off）
var _bind_tri := PackedInt32Array()
var _bind_u := PackedFloat32Array()
var _bind_v := PackedFloat32Array()
var _bind_w := PackedFloat32Array()
var _bind_noff := PackedFloat32Array()
var _bind_anchor := PackedInt32Array()
var _bind_anchor_off := PackedVector3Array()

# 被模拟表面（全量模式 = 原索引；抽稀模式 = 粗三角形）
var _uv := PackedVector2Array()
var _colors := PackedColorArray()
var _indices := PackedInt32Array()
var _normals := PackedVector3Array()
var _normal_sign := 1.0  # 叉积法线 → 存储法线的整体符号（镜像拓扑网格为 -1，见 _detect_normal_sign）

var _body_bone_idx := -1
var _followers: Array = []          # 跟随面（内衬/描边）
var _vert_tris: Array = []          # 每个质点 -> 邻接三角形索引列表（绑定查找/法线累积）
var _grabs := {}                    # 活动抓取：手 id -> {verts: PackedInt32Array, offsets: PackedVector3Array}
var _simulation_interval_actual := 0.033
var _simulation_elapsed := 0.0
var _dirty := true                  # 几何是否有可见变化（静止时跳过整面重建上传）

# ---- C++ 求解器（GDExtension ClothSolver，可选加速）----
# 命中时积分/约束/碰撞/法线重算跑在 C++ 里，_pos 只是帧末镜像（每帧从求解器取回）；
# 扩展缺失或 use_cpp=false 时走纯 GDScript 路径（行为等价，慢）。
var _use_cpp := true
var _solver: RefCounted = null      # ClothSolver 实例（ClassDB 反射创建，避免硬依赖）
var _pin_targets := PackedVector3Array()
var _collider_pa := PackedVector3Array()
var _collider_pb := PackedVector3Array()
var _collider_r := PackedFloat32Array()

# ---- 回位弹簧目标蒙皮 ----
# rest_position_strength 的回位目标默认是 setup 时刻的静态模型空间位置：头部转动时
# 自由质点会被弹簧拉向「头没转」的旧姿态（头巾被拉回正面而不是跟着头走）。
# 把目标改为按每个质点自身蒙皮权重对当前骨架姿态做 LBS 的位置：模型 bind 矩阵在
# rest 态恒等（见文件头关键前提），所以 rest 姿态下目标与静态 _rest 逐位一致，
# 不改变现有收敛行为；骨骼转动时目标跟着骨骼走，弹簧变成「跟随所附骨骼的形状记忆」。
var _rest_target := PackedVector3Array()    # 回位弹簧目标（GDScript 路径；C++ 路径在求解器内算）
var _rest_skin_bones := PackedInt32Array()  # 每质点 4 个骨骼引用（指向 _rest_bones）
var _rest_skin_weights := PackedFloat32Array()
var _rest_bones := PackedInt32Array()       # 被引用的骨架骨骼（去重）
var _rest_bone_bind: Array = []             # 对应的 bind 位姿（蒙皮逆绑定）
var _rest_delta_buf := PackedFloat32Array() # C++ 路径：每骨骼 12 floats 增量矩阵缓存

# 渲染顶点展开（抽稀模式）：位置偏移沿「插值质点法线」而非粗三角形面法线，
# 跨粗三角形边界 C0 连续，消除量化硬边；大网格用 WorkerThreadPool 分块并行展开。
var _rest_particle_normals := PackedVector3Array()  # 静止姿态质点法线（带符号），绑定偏移的基准
var _upload_threads := 0            # 0 = 串行展开；>0 = 并行分块数
var _rest_normal_blend := 0.0       # 着色法线向原始平滑法线混合比例（toon 分界防锯齿）
var _nonstretch_iterations := 4     # 不可伸长投影每 tick 最大轮数（一轮无修正即提前退出）

const _DIRTY_EPS2 := 1e-8           # 位移平方低于此值视为未动（0.1mm）

# 身体碰撞体定义（setup 时解析）与每帧缓存
# def: {capsule: bool, ia: int, ib: int, radius: float, verts: PackedInt32Array}
var _collider_defs: Array = []
var _collider_cache: Array = []     # [{pa, pb, radius, verts}]

# setup 阶段的质点空间哈希（绑定查找用）
var _setup_grid := {}
var _grid_cell := 0.05

const MAX_SIMULATION_VERTICES := 18000
const FOLLOWER_VERTEX_BUDGET := 7000


func configure(params: Dictionary) -> void:
	gravity = float(params.get("gravity", gravity))
	damping = clampf(float(params.get("damping", damping)), 0.0, 0.999)
	constraint_iterations = maxi(1, int(params.get("constraint_iterations", constraint_iterations)))
	structural_stiffness = clampf(float(params.get("structural_stiffness", structural_stiffness)), 0.0, 1.0)
	bending_stiffness = clampf(float(params.get("bending_stiffness", bending_stiffness)), 0.0, 1.0)
	pin_y_margin = maxf(0.0, float(params.get("pin_y_margin", pin_y_margin)))
	# 不可伸长解算每 tick 最大轮数：gravity 越大每帧注入的拉伸越多，需要的
	# 轮数也越多（轮数不足时残留在稳态位置上，表现为布料被重力拉长）
	_nonstretch_iterations = maxi(1, int(params.get("nonstretch_iterations", _nonstretch_iterations)))
	hand_collide_enabled = bool(params.get("hand_collide_enabled", hand_collide_enabled))
	hand_push_strength = clampf(float(params.get("hand_push_strength", hand_push_strength)), 0.0, 1.0)
	grab_enabled = bool(params.get("grab_enabled", grab_enabled))
	grab_search_radius = maxf(0.0, float(params.get("grab_search_radius", grab_search_radius)))
	grab_patch_radius = maxf(0.0, float(params.get("grab_patch_radius", grab_patch_radius)))
	grab_release_frames = maxi(0, int(params.get("grab_release_frames", grab_release_frames)))
	grab_rest_strength_scale = clampf(float(params.get("grab_rest_strength_scale", grab_rest_strength_scale)), 0.0, 1.0)
	body_collide_enabled = bool(params.get("body_collide_enabled", body_collide_enabled))
	body_push_strength = clampf(float(params.get("body_push_strength", body_push_strength)), 0.0, 1.0)
	# 躯干碰撞骨/半径 per-model（缺省 = 普拉娜 "hips"/0.16；阿罗娜 "Hips"/0.10）
	body_collider_bone = str(params.get("body_collider_bone", body_collider_bone))
	body_collider_radius = maxf(0.01, float(params.get("body_collider_radius", body_collider_radius)))
	sample_cell = maxf(0.0, float(params.get("sample_cell", sample_cell)))
	simulation_interval = maxf(0.0, float(params.get("simulation_interval", simulation_interval)))
	capsule_margin = maxf(0.02, float(params.get("capsule_margin", capsule_margin)))
	body_capsules = params.get("body_capsules", body_capsules) as Array
	_pin_edge = str(params.get("pin_edge", _pin_edge))
	_pin_region = params.get("pin_region", {}) as Dictionary
	_rest_position_strength = maxf(0.0, float(params.get("rest_position_strength", 0.0)))
	_rest_position_damping = clampf(float(params.get("rest_position_damping", 0.0)), 0.0, 1.0)
	_rest_normal_blend = clampf(float(params.get("rest_normal_blend", 0.0)), 0.0, 1.0)
	_nonstretch_iterations = maxi(1, int(params.get("nonstretch_iterations", 4)))
	_structural_hard = structural_stiffness >= 0.999
	_use_cpp = bool(params.get("use_cpp", _use_cpp))
	surface_index = maxi(0, int(params.get("surface", surface_index)))


var _pin_edge := "top"
var _pin_region: Dictionary = {}
var _structural_hard := false
var _rest_position_strength := 0.0
var _rest_position_damping := 0.0


func setup(sk: Skeleton3D, source_mesh: MeshInstance3D) -> bool:
	skeleton = sk
	if surface_index >= source_mesh.mesh.get_surface_count():
		push_warning("Cloth: %s 只有 %d 个表面，surface=%d 越界" % [source_mesh.name, source_mesh.mesh.get_surface_count(), surface_index])
		return false
	_extract(source_mesh)
	if _n > MAX_SIMULATION_VERTICES:
		push_warning("Cloth: %s 有 %d 个质点，超出预算 %d，保留原始蒙皮" % [source_mesh.name, _n, MAX_SIMULATION_VERTICES])
		return false
	_build_rest_skin()
	_build_constraints()
	_build_vertex_triangles()
	_compute_rest_particle_normals()
	if _decimated:
		_build_bindings(source_mesh)
	_build_pins(source_mesh)
	_build_mesh(source_mesh)
	var follower_budget := 0
	for surf_idx in source_mesh.mesh.get_surface_count():
		if surf_idx == surface_index:
			continue
		var follower_arrays := source_mesh.mesh.surface_get_arrays(surf_idx)
		if follower_arrays.size() > Mesh.ARRAY_VERTEX and follower_arrays[Mesh.ARRAY_VERTEX] != null:
			follower_budget += (follower_arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	if follower_budget <= FOLLOWER_VERTEX_BUDGET:
		_build_followers(source_mesh)
	else:
		push_warning("Cloth: %s 附加表面共 %d 个顶点，跳过跟随面" % [source_mesh.name, follower_budget])
	_simulation_interval_actual = simulation_interval if simulation_interval > 0.0 else (0.033 if _n > 6000 else 0.016)
	_upload_threads = clampi(OS.get_processor_count(), 2, 8) if _decimated and _full_n >= 6000 else 0
	_body_bone_idx = sk.find_bone(body_collider_bone)
	if body_collide_enabled:
		_build_collider_defs()
	_init_solver()
	print("Cloth: %s / surf%d / %s%d 个质点 / 结构边 %d / 弯曲约束 %d / 钉扎 %d / 跟随面 %d / 身体碰撞体 %d / 步长 %.0fms / 求解器 %s" % [
		source_mesh.name, surface_index, "采样自 %d 顶点, " % _full_n if _decimated else "", _n,
		_sa.size(), _ba.size(), _pin_idx.size(), _followers.size(),
		_collider_defs.size(), _simulation_interval_actual * 1000.0,
		"C++" if _solver != null else "GDScript"])
	return true


# 初始化 C++ 求解器（GDExtension ClothSolver）：喂入静止位置/约束/钉扎/碰撞体宽相位表。
# 扩展缺失（ClassDB 查不到类）时保持 _solver=null，走纯 GDScript 路径。
func _init_solver() -> void:
	if not _use_cpp or not ClassDB.class_exists("ClothSolver"):
		if _use_cpp:
			print("Cloth: GDExtension ClothSolver 未加载，使用 GDScript 模拟")
		return
	_solver = ClassDB.instantiate("ClothSolver")
	_solver.setup(_rest)
	_solver.set_constraints(_sa, _sb, _slen, _ba, _bb, _blen)
	_pin_targets.resize(_pin_idx.size())
	_solver.set_pins(_pin_idx)
	if not _rest_bones.is_empty():
		_solver.set_rest_skin(_rest_skin_bones, _rest_skin_weights)
	for c in _collider_defs:
		_solver.add_collider(c["capsule"], c["radius"], c["verts"])


# 提取被模拟表面：全量模式直接用原顶点；抽稀模式按空间网格采样质点子集
func _extract(source_mesh: MeshInstance3D) -> void:
	var arr := source_mesh.mesh.surface_get_arrays(surface_index)
	var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
	var indices: PackedInt32Array = arr[Mesh.ARRAY_INDEX]
	_full_n = verts.size()
	_full_rest = verts
	_full_indices = indices
	_normal_sign = _detect_normal_sign(verts, indices, arr[Mesh.ARRAY_NORMAL])
	if arr.size() > Mesh.ARRAY_TEX_UV and arr[Mesh.ARRAY_TEX_UV] != null:
		_full_uv = arr[Mesh.ARRAY_TEX_UV]
	if arr.size() > Mesh.ARRAY_COLOR and arr[Mesh.ARRAY_COLOR] != null:
		_full_colors = arr[Mesh.ARRAY_COLOR]
	if arr.size() > Mesh.ARRAY_NORMAL and arr[Mesh.ARRAY_NORMAL] != null:
		_full_normals = arr[Mesh.ARRAY_NORMAL]
	if _full_normals.size() != _full_n:
		_full_normals = PackedVector3Array()
		_full_normals.resize(_full_n)
		for i in _full_n:
			_full_normals[i] = Vector3.UP
	if arr.size() > Mesh.ARRAY_BONES and arr[Mesh.ARRAY_BONES] != null:
		_skin_bones = arr[Mesh.ARRAY_BONES]
	if arr.size() > Mesh.ARRAY_WEIGHTS and arr[Mesh.ARRAY_WEIGHTS] != null:
		_skin_weights = arr[Mesh.ARRAY_WEIGHTS]
	_skin = source_mesh.skin
	_decimated = sample_cell > 0.0
	if not _decimated:
		_n = _full_n
		_rest = verts.duplicate()
		_pos = verts.duplicate()
		_prev = verts.duplicate()
		_uv = _full_uv
		_colors = _full_colors
		_indices = indices
		_src = PackedInt32Array()
		_src.resize(_n)
		var all := PackedInt32Array()
		all.resize(_n)
		var mnv := Vector3(INF, INF, INF)
		var mxv := Vector3(-INF, -INF, -INF)
		for i in _n:
			_src[i] = i
			all[i] = i
			mnv = mnv.min(verts[i])
			mxv = mxv.max(verts[i])
		# 绑定查找网格：格边长 ≈ 平均质点间距（包围盒最长边 / √质点数），限制在合理区间
		var extent := maxf(mxv.x - mnv.x, maxf(mxv.y - mnv.y, mxv.z - mnv.z))
		_grid_cell = clampf(extent / sqrt(maxf(float(_n), 1.0)), 0.008, 0.08)
		_grid_fill(verts, all)
	else:
		_build_sampled_set(verts, indices)
	_inv_mass.resize(_n)
	for i in _n:
		_inv_mass[i] = 1.0


# 空间网格采样：每个格子保留第一个顶点作质点；粗三角形 = 三顶点映射互不相同的原三角形（去重）
func _build_sampled_set(verts: PackedVector3Array, indices: PackedInt32Array) -> void:
	_grid_cell = maxf(sample_cell, 0.005)
	_sample_root = PackedInt32Array()
	_sample_root.resize(_full_n)
	var samples := PackedInt32Array()
	_setup_grid.clear()
	for v in _full_n:
		var key := _cell_key(verts[v])
		if _setup_grid.has(key):
			_sample_root[v] = _setup_grid[key]
		else:
			var si := samples.size()
			samples.append(v)
			_setup_grid[key] = si
			_sample_root[v] = si
	_grid_fill(verts, samples)
	_src = samples
	_n = samples.size()
	_rest = PackedVector3Array()
	_rest.resize(_n)
	for i in _n:
		_rest[i] = verts[samples[i]]
	_pos = _rest.duplicate()
	_prev = _rest.duplicate()
	# 粗三角形：三顶点映射到不同质点的原三角形，按排序键去重
	var cidx := PackedInt32Array()
	var seen := {}
	var tri_count := indices.size() / 3
	for t in tri_count:
		var a := _sample_root[indices[t * 3 + 0]]
		var b := _sample_root[indices[t * 3 + 1]]
		var c := _sample_root[indices[t * 3 + 2]]
		if a == b or b == c or a == c:
			continue
		var k0 := mini(a, mini(b, c))
		var k2 := maxi(a, maxi(b, c))
		var key := (k0 * _n + (a + b + c - k0 - k2)) * _n + k2
		if seen.has(key):
			continue
		seen[key] = true
		cidx.append(a)
		cidx.append(b)
		cidx.append(c)
	_indices = cidx
	_uv = PackedVector2Array()
	_colors = PackedColorArray()


func _cell_key(p: Vector3) -> Vector3i:
	return Vector3i(floori(p.x / _grid_cell), floori(p.y / _grid_cell), floori(p.z / _grid_cell))


# 从质点对应原始顶点的蒙皮数据建回位目标的蒙皮表（无蒙皮数据时目标保持静态 rest）。
# 骨骼引用重映射到去重的 _rest_bones 列表：每帧只需为这些骨骼算增量矩阵。
func _build_rest_skin() -> void:
	_rest_target = _rest.duplicate()
	_rest_bones = PackedInt32Array()
	_rest_bone_bind = []
	_rest_skin_bones = PackedInt32Array()
	_rest_skin_weights = PackedFloat32Array()
	if _skin_bones.size() < _full_n * 4 or _skin_weights.size() < _full_n * 4:
		return
	var bone_count := skeleton.get_bone_count()
	var bone_map := {}
	_rest_skin_bones.resize(_n * 4)
	_rest_skin_weights.resize(_n * 4)
	for i in _n:
		var orig := _src[i]
		var wsum := 0.0
		for k in 4:
			var w := _skin_weights[orig * 4 + k]
			var b := _skin_bones[orig * 4 + k]
			if w <= 0.0 or b < 0 or b >= bone_count:
				_rest_skin_weights[i * 4 + k] = 0.0
				_rest_skin_bones[i * 4 + k] = 0
				continue
			if not bone_map.has(b):
				bone_map[b] = _rest_bones.size()
				_rest_bones.append(b)
				_rest_bone_bind.append(_skin.get_bind_pose(b) if _skin != null else skeleton.get_bone_global_pose(b).affine_inverse())
			_rest_skin_bones[i * 4 + k] = bone_map[b]
			_rest_skin_weights[i * 4 + k] = w
			wsum += w
		if wsum > 0.0 and absf(wsum - 1.0) > 0.001:
			for k in 4:
				_rest_skin_weights[i * 4 + k] /= wsum


# 每帧刷新回位弹簧目标：C++ 路径只推骨骼增量矩阵（蒙皮在求解器内算，每骨骼
# 12 floats = basis 三列 + origin）；GDScript 路径逐质点算 LBS 目标。
# 无蒙皮数据时目标恒为静态 rest，此处直接跳过（_rest_target 已复制自 _rest）。
func _update_rest_targets() -> void:
	if _rest_bones.is_empty():
		return
	var nb := _rest_bones.size()
	if _solver != null:
		if _rest_delta_buf.size() != nb * 12:
			_rest_delta_buf.resize(nb * 12)
		for k in nb:
			var m: Transform3D = skeleton.get_bone_global_pose(_rest_bones[k]) * _rest_bone_bind[k]
			var b: Basis = m.basis
			var o := k * 12
			_rest_delta_buf[o + 0] = b.x.x; _rest_delta_buf[o + 1] = b.x.y; _rest_delta_buf[o + 2] = b.x.z
			_rest_delta_buf[o + 3] = b.y.x; _rest_delta_buf[o + 4] = b.y.y; _rest_delta_buf[o + 5] = b.y.z
			_rest_delta_buf[o + 6] = b.z.x; _rest_delta_buf[o + 7] = b.z.y; _rest_delta_buf[o + 8] = b.z.z
			_rest_delta_buf[o + 9] = m.origin.x; _rest_delta_buf[o + 10] = m.origin.y; _rest_delta_buf[o + 11] = m.origin.z
		_solver.update_rest_deltas(_rest_delta_buf)
		return
	var deltas: Array = []
	deltas.resize(nb)
	for k in nb:
		deltas[k] = skeleton.get_bone_global_pose(_rest_bones[k]) * _rest_bone_bind[k]
	for i in _n:
		if _inv_mass[i] <= 0.0:
			continue
		var t := Vector3.ZERO
		var wsum := 0.0
		var base := i * 4
		for k in 4:
			var w := _rest_skin_weights[base + k]
			if w <= 0.0:
				continue
			t += (deltas[_rest_skin_bones[base + k]] as Transform3D) * _rest[i] * w
			wsum += w
		var target := t / wsum if wsum > 0.001 else _rest[i]
		if _rest_target[i].distance_squared_to(target) > _DIRTY_EPS2:
			_dirty = true
		_rest_target[i] = target


# 绑定查找用空间哈希：cell -> 质点索引列表（采样后调用；每格可有多个质点）。
# 注意 PackedArray 嵌套在 Dictionary 里按值共享（CoW），必须取出的副本改完再写回。
func _grid_fill(verts: PackedVector3Array, sample_list: PackedInt32Array) -> void:
	_setup_grid.clear()
	for si in sample_list.size():
		var key := _cell_key(verts[sample_list[si]])
		var cell: PackedInt32Array = _setup_grid.get(key, PackedInt32Array())
		cell.append(si)
		_setup_grid[key] = cell


# 质点 i 的当前蒙皮回位目标（C++ 路径 _rest_target 镜像不更新，这里直接按
# _update_rest_targets 的 GDScript 分支同式现算；无蒙皮数据 = 静态 rest）。
func _lbs_target_of(i: int) -> Vector3:
	if _rest_bones.is_empty():
		return _rest[i]
	var t := Vector3.ZERO
	var wsum := 0.0
	var base := i * 4
	for k in 4:
		var w := _rest_skin_weights[base + k]
		if w <= 0.0:
			continue
		t += (skeleton.get_bone_global_pose(_rest_bones[_rest_skin_bones[base + k]])
			* _rest_bone_bind[_rest_skin_bones[base + k]]) * _rest[i] * w
		wsum += w
	return t / wsum if wsum > 0.001 else _rest[i]


## 把自由质点瞬移到当前姿势的蒙皮回位目标（"按当前姿势重新垂坠"），并清掉
## Verlet 速度。新动作会话起播时调用：布料状态是上一个姿势的残留（rest 是
## 站立垂形），坐姿等大姿态变化下起步时腿会把前摆面板扫到身后，之后 rest
## 弹簧（远弱于重力）拉不回来——外套挂在大腿后，腿整段露在外面。钉扎/抓取
## 质点不动。必须在动作姿势已落到骨架上之后调用（否则 LBS 目标还是旧姿势）。
func reseat_to_rest_targets() -> void:
	if _n == 0 or skeleton == null:
		return
	_update_pins()          # 钉扎目标先对齐当前姿态
	_update_rest_targets()  # C++ 路径喂 LBS 增量；GDScript 路径刷新 _rest_target
	for i in _n:
		if _inv_mass[i] <= 0.0:
			continue
		var target := _rest_target[i] if _solver == null else _lbs_target_of(i)
		force_set_point(i, target)
	_dirty = true
	_upload_mesh()
	_update_followers()
	_dirty = false


# 环形扩展搜索最近质点；要求带邻接三角形时跳过孤岛质点。
# 返回 -1 表示网格邻域完全找不到（兜底走全量扫描）。
func _nearest_sample(p: Vector3, need_tris: bool) -> int:
	var c0 := _cell_key(p)
	var best := -1
	var best_d2 := INF
	for r in 6:
		for dx in range(-r, r + 1):
			for dy in range(-r, r + 1):
				for dz in range(-r, r + 1):
					if r > 0 and maxi(maxi(absi(dx), absi(dy)), absi(dz)) != r:
						continue
					var cell: PackedInt32Array = _setup_grid.get(c0 + Vector3i(dx, dy, dz), PackedInt32Array())
					for si in cell:
						var v: int = si
						if need_tris and (_vert_tris[v] as PackedInt32Array).is_empty():
							continue
						var d2 := _rest[v].distance_squared_to(p)
						if d2 < best_d2:
							best_d2 = d2
							best = v
		if best >= 0 and r >= 1:
			return best
	if best >= 0:
		return best
	# 兜底：全量扫描（setup 一次性成本）
	for i in _n:
		if need_tris and (_vert_tris[i] as PackedInt32Array).is_empty():
			continue
		var d2 := _rest[i].distance_squared_to(p)
		if d2 < best_d2:
			best_d2 = d2
			best = i
	return best


# 从三角形索引构建结构边与弯曲约束。
# 全量模式：结构边 = 原三角形边；弯曲 = 共边三角形对的顶点。
# 抽稀模式：结构边 = 原网格边两端映射（保证被采塌缩的中间点链仍然连通）；
# 弯曲 = 粗三角形共边对的顶点。孤立质点（无任何结构边）降级为骨骼钉。
func _build_constraints() -> void:
	_sa.clear(); _sb.clear(); _slen.clear()
	_ba.clear(); _bb.clear(); _blen.clear()
	var n64 := _n
	var struct_set := {}
	var edge_tris := {}  # key -> 三角形索引数组，用于找共边三角形做弯曲约束
	var has_edge := PackedByteArray()
	has_edge.resize(_n)

	if _decimated:
		var fine_count := _full_indices.size() / 3
		for t in fine_count:
			for e in [[_full_indices[t * 3 + 0], _full_indices[t * 3 + 1]],
					[_full_indices[t * 3 + 1], _full_indices[t * 3 + 2]],
					[_full_indices[t * 3 + 2], _full_indices[t * 3 + 0]]]:
				var ra := _sample_root[e[0]]
				var rb := _sample_root[e[1]]
				if ra == rb:
					continue
				var x := mini(ra, rb)
				var y := maxi(ra, rb)
				var key := x * n64 + y
				if not struct_set.has(key):
					struct_set[key] = true
					_sa.append(x); _sb.append(y)
					_slen.append(_rest[x].distance_to(_rest[y]))
					has_edge[x] = 1
					has_edge[y] = 1
		var tri_count := _indices.size() / 3
		for t in tri_count:
			var a := _indices[t * 3 + 0]
			var b := _indices[t * 3 + 1]
			var c := _indices[t * 3 + 2]
			for e in [[a, b], [b, c], [c, a]]:
				var x2: int = e[0]
				var y2: int = e[1]
				if x2 > y2:
					var tmp := x2; x2 = y2; y2 = tmp
				var key2 := x2 * n64 + y2
				if not edge_tris.has(key2):
					edge_tris[key2] = []
				(edge_tris[key2] as Array).append(t)
	else:
		var tri_count := _indices.size() / 3
		for t in tri_count:
			var a := _indices[t * 3 + 0]
			var b := _indices[t * 3 + 1]
			var c := _indices[t * 3 + 2]
			for e in [[a, b], [b, c], [c, a]]:
				var x: int = e[0]
				var y: int = e[1]
				if x > y:
					var tmp := x; x = y; y = tmp
				var key := x * n64 + y
				if not struct_set.has(key):
					struct_set[key] = true
					_sa.append(x); _sb.append(y)
					_slen.append(_rest[x].distance_to(_rest[y]))
					has_edge[x] = 1
					has_edge[y] = 1
				if not edge_tris.has(key):
					edge_tris[key] = []
				(edge_tris[key] as Array).append(t)

	# 弯曲约束：每条内部边有恰好两个三角形，取两三角形的「对顶点」形成约束
	for key in edge_tris:
		var tris: Array = edge_tris[key]
		if tris.size() != 2:
			continue
		var t0: int = tris[0]
		var t1: int = tris[1]
		var e0 := [_indices[t0 * 3 + 0], _indices[t0 * 3 + 1], _indices[t0 * 3 + 2]]
		var e1 := [_indices[t1 * 3 + 0], _indices[t1 * 3 + 1], _indices[t1 * 3 + 2]]
		var x: int = int(key / n64)
		var y: int = int(key % n64)
		var va := _third_vertex(e0, x, y)
		var vb := _third_vertex(e1, x, y)
		if va < 0 or vb < 0:
			continue
		_ba.append(va); _bb.append(vb)
		_blen.append(_rest[va].distance_to(_rest[vb]))

	# 孤立质点：没有任何结构边（采样塌缩导致），钉到主导骨骼保持原位
	for i in _n:
		if has_edge[i] == 0 and _inv_mass[i] > 0.0:
			_add_bone_pin(i, _src[i])


# 在三角形三顶点里，找出不是边 (x,y) 的那个
func _third_vertex(tri: Array, x: int, y: int) -> int:
	for v in tri:
		if int(v) != x and int(v) != y:
			return int(v)
	return -1


# 识别「腰钉」：rest y 最高的那一圈；并记录其主导骨骼，用于每帧跟随骨骼
func _build_pins(source_mesh: MeshInstance3D) -> void:
	_pin_idx.clear(); _pin_bone.clear(); _pin_bind.clear()
	var use_region := not _pin_region.is_empty()
	var edge_y := -INF if _pin_edge == "top" else INF
	if not use_region:
		for i in _n:
			if _pin_edge == "top":
				edge_y = maxf(edge_y, _rest[i].y)
			else:
				edge_y = minf(edge_y, _rest[i].y)
	var threshold := edge_y - pin_y_margin if _pin_edge == "top" else edge_y + pin_y_margin
	for i in _n:
		var is_pinned := _is_in_pin_region(_rest[i]) if use_region else (_rest[i].y >= threshold if _pin_edge == "top" else _rest[i].y <= threshold)
		if not is_pinned:
			continue
		if _inv_mass[i] <= 0.0:
			continue
		_add_bone_pin(i, _src[i])


func _is_in_pin_region(p: Vector3) -> bool:
	var min_p: Vector3 = _pin_region.get("min", Vector3(-INF, -INF, -INF))
	var max_p: Vector3 = _pin_region.get("max", Vector3(INF, INF, INF))
	return p.x >= min_p.x and p.x <= max_p.x and p.y >= min_p.y and p.y <= max_p.y and p.z >= min_p.z and p.z <= max_p.z


# 把质点 i 钉到其蒙皮主导骨骼上（孤岛质点也走这里），每帧由 _update_pins 跟随
func _add_bone_pin(i: int, orig_v: int) -> void:
	var best_bone := -1
	if _skin_bones.size() > orig_v * 4 and _skin_weights.size() > orig_v * 4:
		var best_w := 0.0
		for k in 4:
			var w := _skin_weights[orig_v * 4 + k]
			if w > best_w:
				best_w = w
				best_bone = _skin_bones[orig_v * 4 + k]
	if best_bone < 0:
		best_bone = 0
	_inv_mass[i] = 0.0
	_pin_idx.append(i)
	_pin_bone.append(best_bone)
	var bind := _skin.get_bind_pose(best_bone) if _skin != null else skeleton.get_bone_global_pose(best_bone).affine_inverse()
	_pin_bind.append(bind * _rest[i])


# 创建独立布料 MeshInstance3D 并隐藏原裙子；材质由 receiver 通过 set_material() 注入
func _build_mesh(source_mesh: MeshInstance3D) -> void:
	array_mesh = ArrayMesh.new()
	_upload_mesh()
	cloth_mesh_instance = MeshInstance3D.new()
	cloth_mesh_instance.name = "SkirtCloth"
	cloth_mesh_instance.mesh = array_mesh
	# 挂到原裙子所在父节点下，保证与骨架同处模型空间、继承模型缩放/旋转/平移
	var parent := source_mesh.get_parent()
	if parent != null:
		parent.add_child(cloth_mesh_instance)
	source_mesh.visible = false


# 由 receiver 注入已注册进 occlusion_materials 的双面遮挡材质（保证 depth_tex 每帧刷新）
func set_material(mat: Material) -> void:
	if cloth_mesh_instance != null and mat != null:
		cloth_mesh_instance.material_override = mat


# 预计算每个质点所属的三角形列表（加速绑定查找与法线累积）
func _build_vertex_triangles() -> void:
	_vert_tris.resize(_n)
	for i in _n:
		_vert_tris[i] = PackedInt32Array()
	var tri_count := _indices.size() / 3
	for t in tri_count:
		for k in 3:
			var v := _indices[t * 3 + k]
			var list: PackedInt32Array = _vert_tris[v]
			list.append(t)
			_vert_tris[v] = list


# 静止姿态质点法线（面积加权 + 符号修正）：绑定偏移 noff 的基准方向。
# 运行时位置偏移沿「插值质点法线」施加，与这里定义一致，rest 姿态可精确还原。
func _compute_rest_particle_normals() -> void:
	_rest_particle_normals.resize(_n)
	for i in _n:
		_rest_particle_normals[i] = Vector3.ZERO
	var tri_count := _indices.size() / 3
	for t in tri_count:
		var a := _indices[t * 3 + 0]
		var b := _indices[t * 3 + 1]
		var c := _indices[t * 3 + 2]
		var n := (_rest[b] - _rest[a]).cross(_rest[c] - _rest[a])
		_rest_particle_normals[a] += n
		_rest_particle_normals[b] += n
		_rest_particle_normals[c] += n
	for i in _n:
		var nn := _rest_particle_normals[i]
		_rest_particle_normals[i] = nn.normalized() * _normal_sign if nn.length_squared() > 0.000001 else Vector3.UP


# 抽稀模式：把被模拟表面每个原始顶点绑定到粗布料（最近质点的邻接粗三角形）
func _build_bindings(source_mesh: MeshInstance3D) -> void:
	_bind_tri.resize(_full_n)
	_bind_u.resize(_full_n)
	_bind_v.resize(_full_n)
	_bind_w.resize(_full_n)
	_bind_noff.resize(_full_n)
	_bind_anchor.resize(_full_n)
	_bind_anchor_off.resize(_full_n)
	_bind_anchor.fill(-1)
	for v in _full_n:
		var b := _bind_point(_full_rest[v])
		_bind_tri[v] = b["tri"]
		if b["tri"] < 0:
			_bind_anchor[v] = b["anchor"]
			_bind_anchor_off[v] = _full_rest[v] - _rest[b["anchor"]]
		else:
			_bind_u[v] = b["u"]
			_bind_v[v] = b["v"]
			_bind_w[v] = b["w"]
			_bind_noff[v] = b["noff"]


# 点 → 布料表面绑定：最近质点（带三角形）的邻接三角形中找最近投影，
# 返回 {tri, u, v, w, noff}；找不到三角形时返回挂点 {tri=-1, anchor=质点}
func _bind_point(p: Vector3) -> Dictionary:
	var best_v := _nearest_sample(p, true)
	if best_v < 0:
		best_v = _nearest_sample(p, false)
	if best_v < 0:
		return {"tri": -1, "anchor": 0}
	var best_tri := -1
	var best_u := 0.0; var best_v2 := 0.0; var best_w := 0.0
	var best_dist2 := INF
	var best_q := Vector3.ZERO
	for t in (_vert_tris[best_v] as PackedInt32Array):
		var a := _indices[t * 3 + 0]
		var b := _indices[t * 3 + 1]
		var c := _indices[t * 3 + 2]
		var r := _closest_on_triangle(p, _rest[a], _rest[b], _rest[c])
		var q: Vector3 = r[0]
		var dd := q.distance_squared_to(p)
		if dd < best_dist2:
			best_dist2 = dd
			best_tri = t
			best_q = q
			best_u = r[1]; best_v2 = r[2]; best_w = r[3]
	if best_tri < 0:
		return {"tri": -1, "anchor": best_v}
	var a := _indices[best_tri * 3 + 0]
	var b := _indices[best_tri * 3 + 1]
	var c := _indices[best_tri * 3 + 2]
	# noff 沿「插值质点法线」定义（而非面法线），与运行时展开一致：
	# 相邻顶点跨粗三角形边界时偏移方向连续，几何上不会出现量化硬边。
	var rn := _rest_particle_normals[a] * best_u + _rest_particle_normals[b] * best_v2 + _rest_particle_normals[c] * best_w
	var noff := rn.normalized().dot(p - best_q) if rn.length_squared() > 0.000001 else 0.0
	return {"tri": best_tri, "u": best_u, "v": best_v2, "w": best_w, "noff": noff}


# 为被模拟表面以外的所有表面各建一个跟随面，绑定到布料表面
func _build_followers(source_mesh: MeshInstance3D) -> void:
	_followers.clear()
	var parent := source_mesh.get_parent()
	for surf_idx in source_mesh.mesh.get_surface_count():
		if surf_idx == surface_index:
			continue
		var mat: Material = source_mesh.get_surface_override_material(surf_idx)
		if mat == null:
			mat = source_mesh.mesh.surface_get_material(surf_idx)
		var f := _make_follower(source_mesh, surf_idx, parent, mat)
		if f != null:
			_followers.append(f)


func _make_follower(source_mesh: MeshInstance3D, surf_idx: int, parent: Node, mat: Material) -> Follower:
	var arr := source_mesh.mesh.surface_get_arrays(surf_idx)
	var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
	if verts.size() == 0:
		return null
	var f := Follower.new()
	f.n = verts.size()
	f.indices = arr[Mesh.ARRAY_INDEX]
	f.normal_sign = _detect_normal_sign(verts, f.indices, arr[Mesh.ARRAY_NORMAL])
	if arr.size() > Mesh.ARRAY_TEX_UV and arr[Mesh.ARRAY_TEX_UV] != null:
		f.uv = arr[Mesh.ARRAY_TEX_UV]
	if arr.size() > Mesh.ARRAY_COLOR and arr[Mesh.ARRAY_COLOR] != null:
		f.colors = arr[Mesh.ARRAY_COLOR]
	f.positions = verts.duplicate()
	f.normals = verts.duplicate()
	f.tri.resize(f.n); f.bu.resize(f.n); f.bv.resize(f.n); f.bw.resize(f.n); f.noff.resize(f.n)
	f.anchor_off.resize(f.n)
	for vi in f.n:
		# 跟随面顶点也绑定到质点表面的邻接三角形（与渲染顶点同一套绑定）
		var b := _bind_point(verts[vi])
		if b["tri"] < 0:
			var anchor: int = b["anchor"]
			f.tri[vi] = -1 - anchor  # 负编码：挂点跟随单个质点
			f.anchor_off[vi] = verts[vi] - _rest[anchor]
		else:
			f.tri[vi] = b["tri"]
			f.bu[vi] = b["u"]; f.bv[vi] = b["v"]; f.bw[vi] = b["w"]
			f.noff[vi] = b["noff"]
	f.array_mesh = ArrayMesh.new()
	_upload_follower(f)
	f.mesh_instance = MeshInstance3D.new()
	f.mesh_instance.name = "SkirtClothFollower_%d" % surf_idx
	f.mesh_instance.mesh = f.array_mesh
	f.mesh_instance.material_override = mat
	if parent != null:
		parent.add_child(f.mesh_instance)
	return f


# 点到三角形最近点，返回 [closest, u, v, w]，q = u*a + v*b + w*c
func _closest_on_triangle(p: Vector3, a: Vector3, b: Vector3, c: Vector3) -> Array:
	var ab := b - a
	var ac := c - a
	var ap := p - a
	var d1 := ab.dot(ap)
	var d2 := ac.dot(ap)
	if d1 <= 0.0 and d2 <= 0.0:
		return [a, 1.0, 0.0, 0.0]
	var bp := p - b
	var d3 := ab.dot(bp)
	var d4 := ac.dot(bp)
	if d3 >= 0.0 and d4 <= d3:
		return [b, 0.0, 1.0, 0.0]
	var vc := d1 * d4 - d3 * d2
	if vc <= 0.0 and d1 >= 0.0 and d3 <= 0.0:
		var v := d1 / (d1 - d3)
		return [a + ab * v, 1.0 - v, v, 0.0]
	var cp := p - c
	var d5 := ab.dot(cp)
	var d6 := ac.dot(cp)
	if d6 >= 0.0 and d5 <= d6:
		return [c, 0.0, 0.0, 1.0]
	var vb := d5 * d2 - d1 * d6
	if vb <= 0.0 and d2 >= 0.0 and d6 <= 0.0:
		var w := d2 / (d2 - d6)
		return [a + ac * w, 1.0 - w, 0.0, w]
	var va := d3 * d6 - d5 * d4
	if va <= 0.0 and (d4 - d3) >= 0.0 and (d5 - d6) >= 0.0:
		var w2 := (d4 - d3) / ((d4 - d3) + (d5 - d6))
		return [b + (c - b) * w2, 0.0, 1.0 - w2, w2]
	var denom := 1.0 / (va + vb + vc)
	var v2 := vb * denom
	var w2 := vc * denom
	return [a + ab * v2 + ac * w2, 1.0 - v2 - w2, v2, w2]


# 每帧根据布料当前姿态更新所有跟随面顶点
func _update_followers() -> void:
	var idx := _indices
	var ppos := _pos
	var pn := _normals
	for f in _followers:
		var fobj := f as Follower
		var ft := fobj.tri
		var fbu := fobj.bu
		var fbv := fobj.bv
		var fbw := fobj.bw
		var fnoff := fobj.noff
		var fpos := fobj.positions
		var fao := fobj.anchor_off
		for vi in fobj.n:
			var code := ft[vi]
			if code < 0:
				# 挂点：跟随单个质点并保持静止偏移
				var anchor := -code - 1
				fpos[vi] = ppos[anchor] + fao[vi]
				continue
			var i0 := idx[code * 3 + 0]
			var i1 := idx[code * 3 + 1]
			var i2 := idx[code * 3 + 2]
			var u := fbu[vi]
			var v := fbv[vi]
			var w := fbw[vi]
			# 偏移沿插值质点法线（跨三角形边界连续，避免量化硬边）
			var nn := pn[i0] * u + pn[i1] * v + pn[i2] * w
			var l2 := nn.length_squared()
			var n := nn / sqrt(l2) if l2 > 0.000001 else Vector3.UP
			fpos[vi] = ppos[i0] * u + ppos[i1] * v + ppos[i2] * w + n * fnoff[vi]
		_recompute_follower_normals(fobj)
		_upload_follower(fobj)


func _recompute_follower_normals(f: Follower) -> void:
	f.normals.resize(f.n)
	for i in f.n:
		f.normals[i] = Vector3.ZERO
	var tri_count := f.indices.size() / 3
	for t in tri_count:
		var a := f.indices[t * 3 + 0]
		var b := f.indices[t * 3 + 1]
		var c := f.indices[t * 3 + 2]
		var n := (f.positions[b] - f.positions[a]).cross(f.positions[c] - f.positions[a])
		f.normals[a] += n
		f.normals[b] += n
		f.normals[c] += n
	for i in f.n:
		f.normals[i] = f.normals[i].normalized() * f.normal_sign


func _upload_follower(f: Follower) -> void:
	f.array_mesh.clear_surfaces()
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = f.positions
	arrays[Mesh.ARRAY_NORMAL] = f.normals
	if f.uv.size() > 0:
		arrays[Mesh.ARRAY_TEX_UV] = f.uv
	if f.colors.size() > 0:
		arrays[Mesh.ARRAY_COLOR] = f.colors
	arrays[Mesh.ARRAY_INDEX] = f.indices
	f.array_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)


# 把当前质点位置/法线写回网格。
# 全量模式：质点 = 原顶点，直接上传；抽稀模式：全部原始顶点按绑定跟随质点，
# 位置 = 重心插值 + 沿当前面法线的偏移，法线 = 质点法线重心插值。
func _upload_mesh() -> void:
	if not _decimated:
		if _solver != null:
			_normals = _solver.compute_normals(_indices, _normal_sign)
		else:
			_recompute_normals()
		array_mesh.clear_surfaces()
		var arrays := []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = _pos
		arrays[Mesh.ARRAY_NORMAL] = _normals
		if _uv.size() > 0:
			arrays[Mesh.ARRAY_TEX_UV] = _uv
		if _colors.size() > 0:
			arrays[Mesh.ARRAY_COLOR] = _colors
		arrays[Mesh.ARRAY_INDEX] = _indices
		array_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		return
	_update_sim_normals()
	var pos: PackedVector3Array
	var nrm: PackedVector3Array
	if _upload_threads > 0:
		var both := _expand_parallel()
		pos = both[0]
		nrm = both[1]
	else:
		pos = PackedVector3Array()
		pos.resize(_full_n)
		nrm = PackedVector3Array()
		nrm.resize(_full_n)
		_expand_range(0, _full_n, pos, nrm)
	array_mesh.clear_surfaces()
	var arrays2 := []
	arrays2.resize(Mesh.ARRAY_MAX)
	arrays2[Mesh.ARRAY_VERTEX] = pos
	arrays2[Mesh.ARRAY_NORMAL] = nrm
	if _full_uv.size() > 0:
		arrays2[Mesh.ARRAY_TEX_UV] = _full_uv
	if _full_colors.size() > 0:
		arrays2[Mesh.ARRAY_COLOR] = _full_colors
	arrays2[Mesh.ARRAY_INDEX] = _full_indices
	array_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays2)


# 抽稀模式渲染顶点展开（供串行/并行共用）：把 [start, end) 内的原始顶点按绑定
# 写入 out_pos/out_nrm（下标 v-start，调用方预分配 end-start 大小）。
# 位置 = 重心插值 + 插值质点法线 × noff（跨粗三角形边界 C0 连续，无量化硬边）；
# 法线 = 质点法线重心插值，可按 _rest_normal_blend 向原始平滑法线混合（toon 防锯齿）。
func _expand_range(start: int, end: int, out_pos: PackedVector3Array, out_nrm: PackedVector3Array) -> void:
	var ppos := _pos
	var pn := _normals
	var idx := _indices
	var bt := _bind_tri
	var bu := _bind_u
	var bv := _bind_v
	var bw := _bind_w
	var bn := _bind_noff
	var ba := _bind_anchor
	var bao := _bind_anchor_off
	var fn := _full_normals
	var blend := _rest_normal_blend
	for v in range(start, end):
		var o := v - start
		var t := bt[v]
		if t < 0:
			# 挂点绑定：跟随单个质点并保持静止偏移
			var anchor := ba[v]
			out_pos[o] = ppos[anchor] + bao[v]
			var an := pn[anchor]
			if blend > 0.0:
				an = an.lerp(fn[v], blend)
			out_nrm[o] = an.normalized() if an.length_squared() > 0.000001 else fn[v]
			continue
		var i0 := idx[t * 3 + 0]
		var i1 := idx[t * 3 + 1]
		var i2 := idx[t * 3 + 2]
		var u := bu[v]
		var vv := bv[v]
		var w := bw[v]
		var nn := pn[i0] * u + pn[i1] * vv + pn[i2] * w
		if blend > 0.0:
			nn = nn.lerp(fn[v], blend)
		var l2 := nn.length_squared()
		if l2 > 0.000001:
			nn /= sqrt(l2)
		else:
			nn = fn[v]
		out_nrm[o] = nn
		out_pos[o] = ppos[i0] * u + ppos[i1] * vv + ppos[i2] * w + nn * bn[v]


# WorkerThreadPool 分块并行展开：每块在子线程内跑自己的循环写入本地数组，
# 主线程等待后按序拼接（append_array 为 C 层批量拷贝）。任务在同一调用内等待
# 完成，不会跨帧悬挂，节点析构无竞争。
func _expand_parallel() -> Array:
	var results := {}
	var ids := PackedInt32Array()
	var chunk := (_full_n + _upload_threads - 1) / _upload_threads
	var ci := 0
	var start := 0
	while start < _full_n:
		var end := mini(start + chunk, _full_n)
		results[ci] = null  # 预置键：子线程只覆盖已存在的槽位，避免字典并发扩容
		ids.append(WorkerThreadPool.add_task(_expand_task.bind(start, end, results, ci)))
		ci += 1
		start = end
	var pos := PackedVector3Array()
	var nrm := PackedVector3Array()
	for i in ids.size():
		WorkerThreadPool.wait_for_task_completion(ids[i])
		var pair: Array = results[i]
		pos.append_array(pair[0])
		nrm.append_array(pair[1])
	return [pos, nrm]


func _expand_task(start: int, end: int, results: Dictionary, key: int) -> void:
	var pos := PackedVector3Array()
	pos.resize(end - start)
	var nrm := PackedVector3Array()
	nrm.resize(end - start)
	_expand_range(start, end, pos, nrm)
	results[key] = [pos, nrm]


# 挂点法线在 _upload_mesh 内直接取质点法线（_normals 已带符号修正）
func _recompute_normals() -> void:
	_normals.resize(_n)
	for i in _n:
		_normals[i] = Vector3.ZERO
	var tri_count := _indices.size() / 3
	for t in tri_count:
		var a := _indices[t * 3 + 0]
		var b := _indices[t * 3 + 1]
		var c := _indices[t * 3 + 2]
		var n := (_pos[b] - _pos[a]).cross(_pos[c] - _pos[a])
		_normals[a] += n
		_normals[b] += n
		_normals[c] += n
	for i in _n:
		_normals[i] = _normals[i].normalized() * _normal_sign


# 抽稀模式：质点法线 = 相邻粗三角形面积加权（带符号修正）
func _update_sim_normals() -> void:
	_normals.resize(_n)
	for i in _n:
		_normals[i] = Vector3.ZERO
	var tri_count := _indices.size() / 3
	for t in tri_count:
		var a := _indices[t * 3 + 0]
		var b := _indices[t * 3 + 1]
		var c := _indices[t * 3 + 2]
		var n := (_pos[b] - _pos[a]).cross(_pos[c] - _pos[a])
		_normals[a] += n
		_normals[b] += n
		_normals[c] += n
	for i in _n:
		var nn := _normals[i]
		_normals[i] = nn.normalized() * _normal_sign if nn.length_squared() > 0.000001 else Vector3.UP


# 检测「索引绕向叉积出的几何法线」与「网格存储法线」的整体方向关系。
# 镜像拓扑的 glTF 导入（本模型 skirt/Hair/Jacket 实测如此）两者恒相反（点积≈-1）。
# 布料/跟随面每帧重算法线时必须乘回该符号，否则三渲二的明暗分界与逆光轮廓光
# 判定全部颠倒——表现为整片衣物被轮廓光刷成纯白。
func _detect_normal_sign(verts: PackedVector3Array, idx: PackedInt32Array, stored: PackedVector3Array) -> float:
	if stored == null or idx == null or stored.size() != verts.size():
		return 1.0
	var vote := 0
	var cross_n := PackedVector3Array()
	cross_n.resize(verts.size())
	var t_count := idx.size() / 3
	for t in t_count:
		var a := idx[t * 3 + 0]
		var b := idx[t * 3 + 1]
		var c := idx[t * 3 + 2]
		var n := (verts[b] - verts[a]).cross(verts[c] - verts[a])
		cross_n[a] += n
		cross_n[b] += n
		cross_n[c] += n
	for i in verts.size():
		var cn := cross_n[i]
		var sn := stored[i]
		if cn.length_squared() < 0.000001 or sn.length_squared() < 0.000001:
			continue
		if cn.normalized().dot(sn.normalized()) < 0.0:
			vote += 1
		else:
			vote -= 1
	return -1.0 if vote > 0 else 1.0


# 每帧入口
func process_cloth(delta: float) -> void:
	if skeleton == null or not is_instance_valid(skeleton) or _n == 0:
		return
	_simulation_elapsed += delta
	if _simulation_elapsed < _simulation_interval_actual:
		return
	delta = _simulation_elapsed
	_simulation_elapsed = 0.0
	delta = clampf(delta, 0.0, 0.05)
	var down := skeleton.global_transform.basis.inverse() * Vector3.DOWN
	if _solver != null:
		_process_cloth_cpp(delta, down)
		return
		_update_pins()
		_update_grabs()
		_update_rest_targets()
		_integrate(delta, down)
	_refresh_collider_cache()
	for _it in constraint_iterations:
		_solve_structural()
		_solve_bending()
		_collide_body()
	if _structural_hard:
		# 不可伸长只禁止边长超过 rest 长度，允许压缩以保留头发弯曲能力。
		# 逐轮提前退出：一轮内没有任何修正即收敛，静止时一轮就结束。
		for _it in _nonstretch_iterations:
			if not _solve_nonstretch_structural():
				break
	_collide_body()
	_collide_hands()
	if _dirty:
		_dirty = false
		_upload_mesh()
		_update_followers()


# C++ 求解器路径：流程与 GDScript 路径逐阶段对应，重循环全在 ClothSolver 里。
# _pos 在帧末从求解器取回（作为镜像供抓取判定/测试脚本/抽稀展开读取）。
func _process_cloth_cpp(delta: float, down: Vector3) -> void:
	_update_pins()
	_update_grabs()
	_update_rest_targets()
	var rps := _rest_position_strength
	if rps > 0.0 and not _grabs.is_empty():
		rps *= grab_rest_strength_scale
	_solver.integrate(delta, down, rps, _rest_position_damping, gravity, damping)
	_refresh_collider_cache()
	_push_colliders_to_solver()
	_solver.solve(constraint_iterations, structural_stiffness, bending_stiffness, body_push_strength)
	if _structural_hard:
		_solver.solve_nonstretch(_nonstretch_iterations)
	_solver.collide_body(body_push_strength)
	_collide_hands()
	_pos = _solver.get_positions()
	if _solver.take_dirty():
		_dirty = true
	if _dirty:
		_dirty = false
		_upload_mesh()
		_update_followers()


# 把 _collider_cache（骨骼当帧位置）摊平喂给 C++ 求解器（顺序与 setup 时 add_collider 一致）
func _push_colliders_to_solver() -> void:
	var count := _collider_cache.size()
	if count == 0:
		return
	if _collider_pa.size() != count:
		_collider_pa.resize(count)
		_collider_pb.resize(count)
		_collider_r.resize(count)
	for c in count:
		var d: Dictionary = _collider_cache[c]
		_collider_pa[c] = d["pa"]
		_collider_pb[c] = d["pb"]
		_collider_r[c] = d["radius"]
	_solver.update_colliders(_collider_pa, _collider_pb, _collider_r)


# 强制写入单个质点（测试/调试用）：镜像与求解器同步置位
func force_set_point(i: int, p: Vector3) -> void:
	_pos[i] = p
	_prev[i] = p
	if _solver != null:
		_solver.force_set_point(i, p)


# 每帧把钉扎质点贴到骨架当前姿态，保证布料上沿跟随身体
func _update_pins() -> void:
	var use_solver := _solver != null
	if use_solver and _pin_targets.size() != _pin_idx.size():
		_pin_targets.resize(_pin_idx.size())
	for p in _pin_idx.size():
		var i := _pin_idx[p]
		var target: Vector3 = skeleton.get_bone_global_pose(_pin_bone[p]) * _pin_bind[p]
		if use_solver:
			_pin_targets[p] = target
			continue
		if _pos[i].distance_squared_to(target) > _DIRTY_EPS2:
			_dirty = true
		_pos[i] = target
		_prev[i] = target
	if use_solver:
		_solver.update_pin_positions(_pin_targets)


# ---- 手部捏合抓取 ----
# 锚点质点每帧先行钉到捏合点（inv_mass=0，积分/约束/碰撞都不会再动它），
# 随后 _integrate/_solve/_collide 看到的是「无穷重」的抓取点，布料经约束整体挂上去。
# 抓取期间保留 prev→pos 的帧间差作为速度，松手瞬间该速度交还 Verlet 积分，布料顺势回摆。

func _update_grabs() -> void:
	if not grab_enabled:
		if not _grabs.is_empty():
			_release_all_grabs()
		return
	# 按 id 收集本帧有效的捏合点（世界 → 模型空间）
	var alive_pos := {}
	for g in hand_grabs:
		if not g is Dictionary:
			continue
		var wp: Vector3 = g.get("pos", Vector3.INF)
		if not is_finite(wp.x) or not is_finite(wp.y) or not is_finite(wp.z):
			continue
		alive_pos[int(g.get("id", -1))] = skeleton.to_local(wp)
	# 已有抓取：信号在则刷新计数；丢失则累计宽限帧，超阈值才释放。
	# 宽限期间锚点冻结在原位（inv_mass=0，约束/积分都不动它），信号恢复即无缝续抓。
	for id in _grabs.keys():
		if alive_pos.has(id):
			_grabs[id]["missed"] = 0
		else:
			var grab: Dictionary = _grabs[id]
			grab["missed"] = int(grab.get("missed", 0)) + 1
			if grab["missed"] > grab_release_frames:
				_release_grab(id)
	for id in alive_pos.keys():
		var center: Vector3 = alive_pos[id]
		if _grabs.has(id):
			var grab: Dictionary = _grabs[id]
			var verts: PackedInt32Array = grab["verts"]
			var offsets: PackedVector3Array = grab["offsets"]
			if _solver != null:
				var targets := PackedVector3Array()
				targets.resize(verts.size())
				for k in verts.size():
					targets[k] = center + offsets[k]
				_solver.move_points(verts, targets)
			else:
				for k in verts.size():
					var i := verts[k]
					_prev[i] = _pos[i]
					_pos[i] = center + offsets[k]
			_dirty = true
		else:
			_try_start_grab(id, center)


# 新捏合：在吸附半径内找最近的自由质点作锚，再把它 grab_patch_radius 邻域内的
# 自由质点一起钉住。偏移相对锚点质点记录，锚点每帧精确贴在捏合点上，
# 整片布以「锚点贴在指尖」的方式随手刚体移动，捏住感更实。
func _try_start_grab(id: int, center: Vector3) -> void:
	var anchor := -1
	var best_d := grab_search_radius
	for i in _n:
		if _inv_mass[i] <= 0.0:
			continue
		var d := _pos[i].distance_to(center)
		if d < best_d:
			best_d = d
			anchor = i
	if anchor < 0:
		return
	var verts := PackedInt32Array()
	var offsets := PackedVector3Array()
	var r2 := grab_patch_radius * grab_patch_radius
	for i in _n:
		if _inv_mass[i] <= 0.0:
			continue
		if _pos[i].distance_squared_to(_pos[anchor]) <= r2:
			verts.append(i)
			offsets.append(_pos[i] - _pos[anchor])
			_inv_mass[i] = 0.0
			_prev[i] = _pos[i]  # 抓取瞬间不注入速度
	if _solver != null:
		_solver.set_grabbed(verts)
	_grabs[id] = {"verts": verts, "offsets": offsets, "missed": 0}


func _release_grab(id: int) -> void:
	if not _grabs.has(id):
		return
	var grab: Dictionary = _grabs[id]
	var verts: PackedInt32Array = grab["verts"]
	for k in verts.size():
		_inv_mass[verts[k]] = 1.0  # prev/pos 保持最后一帧差值，速度自然交还积分器
	if _solver != null:
		_solver.release_grabbed(verts)
	_grabs.erase(id)


func _release_all_grabs() -> void:
	for id in _grabs.keys():
		_release_grab(id)


## 当前抓取中的手 id 列表。供 hand_client 多布料仲裁：已被本布抓着的手
## 优先续抓（中途换布会让布片在两块布之间瞬移）。
func get_active_grab_ids() -> Array:
	return _grabs.keys()


## 捏合点（世界坐标）到本布最近「自由」质点的距离（米），无自由质点返回 INF。
## 供 hand_client 多布料仲裁：一次捏合只归最近的一块布；已抓中的质点
## inv_mass=0 不参与，避免「已经捏在手里的布反而抢不到新捏合」。
func nearest_grab_distance(world_pos: Vector3) -> float:
	var center := skeleton.to_local(world_pos)
	var best := INF
	for i in _n:
		if _inv_mass[i] > 0.0:
			var d := _pos[i].distance_to(center)
			if d < best:
				best = d
	return best


# Verlet 积分：位置 + 隐式速度，施加重力与空气阻力
func _integrate(delta: float, down: Vector3) -> void:
	var acceleration := down * gravity
	var g := acceleration * (delta * delta)
	# 抓取期间削弱回位力：头发类 rest_position_strength=1.0 的布料否则根本拉离原位
	var rps := _rest_position_strength
	if rps > 0.0 and not _grabs.is_empty():
		rps *= grab_rest_strength_scale
	for i in _n:
		if _inv_mass[i] <= 0.0:
			continue
		var vel := (_pos[i] - _prev[i]) * damping
		if rps > 0.0:
			var to_rest := _rest_target[i] - _pos[i]
			vel += to_rest * (rps * delta)
			if _rest_position_damping > 0.0:
				vel = vel.lerp(vel * (1.0 - _rest_position_damping), _rest_position_damping)
		_prev[i] = _pos[i]
		_pos[i] = _pos[i] + vel + g
		if vel.length_squared() > _DIRTY_EPS2:
			_dirty = true


func _solve_structural() -> void:
	for e in _sa.size():
		_project_distance(_sa[e], _sb[e], _slen[e], structural_stiffness)


# 不可伸长投影一轮：返回是否有任何边被修正（供外层提前退出）。
# 先用长度平方做粗筛，只有超长的边才开方，静止/近静止时几乎零修正。
func _solve_nonstretch_structural() -> bool:
	var touched := false
	for e in _sa.size():
		var a := _sa[e]
		var b := _sb[e]
		var wa := _inv_mass[a]
		var wb := _inv_mass[b]
		var wsum := wa + wb
		if wsum <= 0.0:
			continue
		var d := _pos[b] - _pos[a]
		var rl := _slen[e]
		var l2 := d.length_squared()
		if l2 <= rl * rl or l2 < 0.000000000001:
			continue
		var len := sqrt(l2)
		var corr := d * ((len - rl) / len)
		_pos[a] += corr * (wa / wsum)
		_pos[b] -= corr * (wb / wsum)
		touched = true
	return touched


func _solve_bending() -> void:
	for e in _ba.size():
		_project_distance(_ba[e], _bb[e], _blen[e], bending_stiffness)


# 位置距离约束：把两点沿连线投影回静止长度
func _project_distance(a: int, b: int, rest_len: float, stiffness: float) -> void:
	var wa := _inv_mass[a]
	var wb := _inv_mass[b]
	var wsum := wa + wb
	if wsum <= 0.0:
		return
	var d := _pos[b] - _pos[a]
	var len := d.length()
	if len < 0.000001:
		return
	var corr := d * ((len - rest_len) / len * stiffness)
	_pos[a] += corr * (wa / wsum)
	_pos[b] -= corr * (wb / wsum)


# ---- 身体碰撞（髋部球 + 腿部胶囊）----

# setup 时解析碰撞体定义：骨骼索引 + 静止姿态下的质点邻接表（宽相位）
func _build_collider_defs() -> void:
	_collider_defs.clear()
	var caps := body_capsules
	if caps.is_empty():
		caps = DEFAULT_BODY_CAPSULES
	for cap in caps:
		if not cap is Dictionary:
			continue
		var ia := skeleton.find_bone(str(cap.get("a", "")))
		var ib := skeleton.find_bone(str(cap.get("b", "")))
		if ia < 0 or ib < 0:
			push_warning("Cloth: 腿部胶囊骨骼缺失 %s/%s，跳过" % [cap.get("a"), cap.get("b")])
			continue
		var radius := float(cap.get("radius", 0.06))
		_collider_defs.append({
			"capsule": true, "ia": ia, "ib": ib, "radius": radius,
			"verts": _collect_near_segment(
				skeleton.get_bone_global_pose(ia).origin,
				skeleton.get_bone_global_pose(ib).origin,
				radius + capsule_margin),
		})
	if body_collide_enabled and _body_bone_idx >= 0:
		var center := skeleton.get_bone_global_pose(_body_bone_idx).origin
		_collider_defs.append({
			"capsule": false, "ia": _body_bone_idx, "ib": -1, "radius": body_collider_radius,
			"verts": _collect_near_point(center, body_collider_radius + capsule_margin),
		})


func _collect_near_segment(a: Vector3, b: Vector3, reach: float) -> PackedInt32Array:
	var out := PackedInt32Array()
	var ab := b - a
	var ab2 := ab.length_squared()
	for i in _n:
		var d := _rest[i] - a
		var t := 0.0
		if ab2 > 0.000001:
			t = clampf(d.dot(ab) / ab2, 0.0, 1.0)
		if _rest[i].distance_squared_to(a + ab * t) <= reach * reach:
			out.append(i)
	return out


func _collect_near_point(c: Vector3, reach: float) -> PackedInt32Array:
	var out := PackedInt32Array()
	var r2 := reach * reach
	for i in _n:
		if _rest[i].distance_squared_to(c) <= r2:
			out.append(i)
	return out


# 每帧把碰撞体当前位置解析成缓存（骨骼位姿一帧内不变，约束迭代间复用）
func _refresh_collider_cache() -> void:
	_collider_cache.clear()
	if not body_collide_enabled:
		return
	for d in _collider_defs:
		var pa: Vector3 = skeleton.get_bone_global_pose(d["ia"]).origin
		var pb: Vector3 = pa
		if d["capsule"]:
			pb = skeleton.get_bone_global_pose(d["ib"]).origin
		_collider_cache.append({"capsule": d["capsule"], "ia": d["ia"], "ib": d["ib"], "pa": pa, "pb": pb, "radius": d["radius"], "verts": d["verts"]})


# 身体碰撞：在约束迭代循环内调用，反复把附近质点推出球/胶囊
func _collide_body() -> void:
	if _solver != null:
		# 直调入口（测试/调试用；主循环走 _solver.solve 内部的碰撞）：同步回镜像
		_push_colliders_to_solver()
		_solver.collide_body(body_push_strength)
		_pos = _solver.get_positions()
		return
	for c in _collider_cache:
		var verts: PackedInt32Array = c["verts"]
		if verts.is_empty():
			continue
		if c["capsule"]:
			_push_out_capsule(c["pa"], c["pb"], c["radius"], body_push_strength, verts)
		else:
			_push_out_list(c["pa"], c["radius"], body_push_strength, verts)


# 手部碰撞球（世界坐标 → 模型空间）：约束求解后调用一次。
# 先用所有手指球的总 AABB 粗筛质点（手通常只占模型周围一小角），再逐球推出。
func _collide_hands() -> void:
	if not hand_collide_enabled or hand_colliders.is_empty():
		return
	var scale := skeleton.global_transform.basis.get_scale()
	var scl := (scale.x + scale.y + scale.z) / 3.0
	if scl < 0.0001:
		scl = 1.0
	var centers := PackedVector3Array()
	var radii := PackedFloat32Array()
	var mn := Vector3(INF, INF, INF)
	var mx := Vector3(-INF, -INF, -INF)
	for c in hand_colliders:
		if not c is Dictionary:
			continue
		var wp: Vector3 = c.get("pos", Vector3.INF)
		if not is_finite(wp.x) or not is_finite(wp.y) or not is_finite(wp.z):
			continue
		var center := skeleton.to_local(wp)
		var radius := float(c.get("radius", 0.0)) / scl + hand_collider_radius_bonus
		centers.append(center)
		radii.append(radius)
		mn = mn.min(center - Vector3(radius, radius, radius))
		mx = mx.max(center + Vector3(radius, radius, radius))
	var count := centers.size()
	if count == 0:
		return
	if _solver != null:
		# collide_hands 无返回值；内部置的 dirty 由帧末 take_dirty() 统一取回
		_solver.collide_hands(centers, radii, hand_push_strength)
		return
	for i in _n:
		if _inv_mass[i] <= 0.0:
			continue
		var p := _pos[i]
		if p.x < mn.x or p.x > mx.x or p.y < mn.y or p.y > mx.y or p.z < mn.z or p.z > mx.z:
			continue
		for k in count:
			var r := radii[k]
			var d := p - centers[k]
			var dd := d.length()
			if dd >= r or dd < 0.000001:
				continue
			p += d * ((r - dd) / dd * hand_push_strength)
			_dirty = true
		_pos[i] = p


# 把质点列表里未被钉死的点沿法向推出碰撞球（strength 控制软硬程度）
func _push_out_list(center: Vector3, radius: float, strength: float, verts: PackedInt32Array) -> void:
	for k in verts.size():
		var i := verts[k]
		if _inv_mass[i] <= 0.0:
			continue
		var d := _pos[i] - center
		var dd := d.length()
		if dd >= radius or dd < 0.000001:
			continue
		_pos[i] += d * ((radius - dd) / dd * strength)
		_dirty = true


# 把质点列表里未被钉死的点推出胶囊（线段 a-b + radius），沿用球推法
func _push_out_capsule(a: Vector3, b: Vector3, radius: float, strength: float, verts: PackedInt32Array) -> void:
	var ab := b - a
	var ab2 := ab.length_squared()
	for k in verts.size():
		var i := verts[k]
		if _inv_mass[i] <= 0.0:
			continue
		var d := _pos[i] - a
		var t := 0.0
		if ab2 > 0.000001:
			t = clampf(d.dot(ab) / ab2, 0.0, 1.0)
		var dv := _pos[i] - (a + ab * t)
		var dd := dv.length()
		if dd >= radius or dd < 0.000001:
			continue
		_pos[i] += dv * ((radius - dd) / dd * strength)
		_dirty = true
