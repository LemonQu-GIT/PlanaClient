extends Node3D
## 通用衣物布料模拟（CPU 版：PBD / Verlet 位置动力学）。
##
## 思路：把目标网格的第一个表面（surf0）的每个顶点当成一个布料质点，
## 用「结构约束（三角形边）+ 弯曲约束（相邻三角形对顶点）」做位置投影，模拟布的
## 拉伸与弯曲；顶部一圈（腰）钉在身体骨骼上跟随身体，手部碰撞球直接推质点，
## 从而产生布料才有的褶皱、局部凹陷与相邻裙摆联动。
##
## 关键前提（已实测确认）：本模型网格顶点本地坐标 == 骨架 rest 世界坐标，
## bind 矩阵在 rest 态恒等，因此直接用顶点原始坐标当 rest 位置即可，无需做 CPU 蒙皮。


# 跟随面：内衬、描边或其他不属于「被模拟外层」的
# 表面，把它们每个顶点绑定到外层布料表面（最近三角形重心坐标 + 法向偏移），每帧跟随外层变形。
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
	# 每个顶点对外层布料的绑定
	var tri := PackedInt32Array()      # 外层三角形索引
	var bu := PackedFloat32Array()     # 重心坐标 u
	var bv := PackedFloat32Array()     # 重心坐标 v
	var bw := PackedFloat32Array()     # 重心坐标 w
	var noff := PackedFloat32Array()   # 沿三角形法线偏移（带符号）


var skeleton: Skeleton3D
var cloth_mesh_instance: MeshInstance3D
var array_mesh: ArrayMesh

# ---- 布料物理参数（可在检查器/运行时调）----
var gravity := 9.8              # 重力加速度（米/秒²）
var damping := 0.8         # Verlet 每帧速度衰减（空气阻力，越接近 1 摆动越持久）
var constraint_iterations := 5  # 每帧约束求解迭代次数，越多越接近刚性布料
var structural_stiffness := 0.9 # 结构（边）刚度 0~1，越大越抗拉伸
var bending_stiffness := 0.7   # 弯曲刚度 0~1，越大越不容易起褶、越挺
var pin_y_margin := 0.075       # 顶部多高的一圈算「腰钉」（米）；越大钉得越牢、露肉越少

# ---- 手部碰撞（每帧由 receiver.gd 写入，世界坐标）----
var hand_colliders: Array = []
var hand_collide_enabled := true
var hand_collider_radius_bonus := 0.02   # 手指碰撞球半径附加（米）
var hand_push_strength := 0.85           # 手指推动强度 0~1，越大顶得越开

# ---- 手部捏合拉布（每帧由 hand_client 写入，世界坐标）----
# 捏合开始时吸附捏合点附近的自由质点：inv_mass 置 0 变成随手移动的运动学锚点，
# 其余布料经距离约束挂在锚点上被拉起；捏合消失（手指张开/手离开画面）即释放，
# 释放时保留手部最后速度让布料自然回摆。
var hand_grabs: Array = []               # [{id, pos}]：捏合中手的锚点
var grab_enabled := true
var grab_search_radius := 0.15           # 捏合点吸附布料的最大距离（米），捏合点离布超过此值抓不到
var grab_patch_radius := 0.035           # 捏住时带动的邻域半径（米），捏出一小片「捏住」的布面

# ---- 身体碰撞（髋部，防止裙子穿进腿）----
var body_collide_enabled := true
var body_collider_bone := "hips"         # 用于躯干碰撞的骨骼
var body_collider_radius := 0.16         # 躯干碰撞球半径（米）
var body_push_strength := 0.9

# ---- 内部状态 ----
var _n := 0
var _rest := PackedVector3Array()   # 静止位置（模型空间）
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

# 网格原始数据
var _uv := PackedVector2Array()
var _colors := PackedColorArray()
var _indices := PackedInt32Array()
var _normals := PackedVector3Array()
var _normal_sign := 1.0  # 叉积法线 → 存储法线的整体符号（镜像拓扑网格为 -1，见 _detect_normal_sign）

var _body_bone_idx := -1
var _followers: Array = []          # 跟随面（内衬/描边）
var _vert_tris: Array = []          # 外层每个顶点 -> 邻接三角形索引列表（用于绑定查找）
var _grabs := {}                    # 活动抓取：手 id -> {verts: PackedInt32Array, offsets: PackedVector3Array}
var _simulation_interval := 0.033
var _simulation_elapsed := 0.0
var _pin_edge := "top"
var _pin_region: Dictionary = {}
var _structural_hard := false
var _rest_position_strength := 0.0
var _rest_position_damping := 0.0

const MAX_SIMULATION_VERTICES := 12000
const FOLLOWER_VERTEX_BUDGET := 7000
var _sample_quantization := 1


func configure(params: Dictionary) -> void:
	gravity = float(params.get("gravity", gravity))
	damping = clampf(float(params.get("damping", damping)), 0.0, 0.999)
	constraint_iterations = maxi(1, int(params.get("constraint_iterations", constraint_iterations)))
	structural_stiffness = clampf(float(params.get("structural_stiffness", structural_stiffness)), 0.0, 1.0)
	_structural_hard = structural_stiffness >= 0.999
	bending_stiffness = clampf(float(params.get("bending_stiffness", bending_stiffness)), 0.0, 1.0)
	pin_y_margin = maxf(0.0, float(params.get("pin_y_margin", pin_y_margin)))
	hand_collide_enabled = bool(params.get("hand_collide_enabled", hand_collide_enabled))
	hand_push_strength = clampf(float(params.get("hand_push_strength", hand_push_strength)), 0.0, 1.0)
	grab_enabled = bool(params.get("grab_enabled", grab_enabled))
	grab_search_radius = maxf(0.0, float(params.get("grab_search_radius", grab_search_radius)))
	grab_patch_radius = maxf(0.0, float(params.get("grab_patch_radius", grab_patch_radius)))
	body_collide_enabled = bool(params.get("body_collide_enabled", body_collide_enabled))
	body_push_strength = clampf(float(params.get("body_push_strength", body_push_strength)), 0.0, 1.0)
	_pin_edge = str(params.get("pin_edge", _pin_edge))
	_pin_region = params.get("pin_region", {}) as Dictionary
	_rest_position_strength = maxf(0.0, float(params.get("rest_position_strength", 0.0)))
	_rest_position_damping = clampf(float(params.get("rest_position_damping", 0.0)), 0.0, 1.0)
	_sample_quantization = maxi(1, int(params.get("sample_quantization", 1)))


func setup(sk: Skeleton3D, source_mesh: MeshInstance3D) -> bool:
	skeleton = sk
	_extract(source_mesh)
	var sample_budget := maxi(1, int(float(MAX_SIMULATION_VERTICES) / float(_sample_quantization)))
	if _n > sample_budget:
		push_warning("Cloth: %s 有 %d 个质点，量化 %d 后预算为 %d，保留原始蒙皮" % [source_mesh.name, _n, _sample_quantization, sample_budget])
		return false
	_build_constraints()
	_build_vertex_triangles()
	_build_pins(source_mesh)
	_build_mesh(source_mesh)
	var follower_budget := 0
	for surf_idx in range(1, source_mesh.mesh.get_surface_count()):
		var follower_arrays := source_mesh.mesh.surface_get_arrays(surf_idx)
		if follower_arrays.size() > Mesh.ARRAY_VERTEX and follower_arrays[Mesh.ARRAY_VERTEX] != null:
			follower_budget += (follower_arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	if follower_budget <= FOLLOWER_VERTEX_BUDGET:
		_build_followers(source_mesh)
	else:
		push_warning("Cloth: %s 附加表面共 %d 个顶点，跳过跟随面" % [source_mesh.name, follower_budget])
	_simulation_interval = 0.033 if _n > 6000 else 0.016
	if _sample_quantization > 1:
		_simulation_interval *= minf(_sample_quantization, 4)
	constraint_iterations = 3 if _n > 6000 else constraint_iterations
	_body_bone_idx = sk.find_bone(body_collider_bone)
	print("Cloth: %s / %d 个质点 / 采样量化 %d / 结构边 %d / 弯曲约束 %d / 腰钉 %d / 跟随面 %d" % [source_mesh.name, _n, _sample_quantization, _sa.size(), _ba.size(), _pin_idx.size(), _followers.size()])
	return true


# 提取裙子外层（surf0）顶点/索引/UV/颜色/蒙皮权重
func _extract(source_mesh: MeshInstance3D) -> void:
	var arr := source_mesh.mesh.surface_get_arrays(0)
	var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
	_indices = arr[Mesh.ARRAY_INDEX]
	_normal_sign = _detect_normal_sign(verts, _indices, arr[Mesh.ARRAY_NORMAL])
	if arr.size() > Mesh.ARRAY_TEX_UV and arr[Mesh.ARRAY_TEX_UV] != null:
		_uv = arr[Mesh.ARRAY_TEX_UV]
	if arr.size() > Mesh.ARRAY_COLOR and arr[Mesh.ARRAY_COLOR] != null:
		_colors = arr[Mesh.ARRAY_COLOR]
	_n = verts.size()
	_rest = verts
	_pos = verts.duplicate()
	_prev = verts.duplicate()
	_normals = verts.duplicate()  # 先占位，帧内重算
	_inv_mass.resize(_n)
	for i in _n:
		_inv_mass[i] = 1.0


# 从三角形索引构建结构边（三角形边，去重）与弯曲约束（共边两三角形的对顶点）
func _build_constraints() -> void:
	_sa.clear(); _sb.clear(); _slen.clear()
	_ba.clear(); _bb.clear(); _blen.clear()
	var n64 := _n
	var struct_set := {}
	var edge_tris := {}  # key -> 三角形索引数组，用于找共边三角形做弯曲约束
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


# 在三角形三顶点里，找出不是边 (x,y) 的那个
func _third_vertex(tri: Array, x: int, y: int) -> int:
	for v in tri:
		if int(v) != x and int(v) != y:
			return int(v)
	return -1


# 识别「腰钉」：rest y 最高的那一圈；并记录其主导骨骼，用于每帧跟随骨骼
func _build_pins(source_mesh: MeshInstance3D) -> void:
	_pin_idx.clear(); _pin_bone.clear(); _pin_bind.clear()
	var arr := source_mesh.mesh.surface_get_arrays(0)
	var bones: PackedInt32Array = arr[Mesh.ARRAY_BONES]
	var weights: PackedFloat32Array = arr[Mesh.ARRAY_WEIGHTS]
	var skin: Skin = source_mesh.skin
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
		_inv_mass[i] = 0.0
		# 取权重最大的主导骨骼
		var best_bone := -1
		var best_w := 0.0
		for k in 4:
			var w := weights[i * 4 + k]
			if w > best_w:
				best_w = w
				best_bone = bones[i * 4 + k]
		if best_bone < 0:
			best_bone = 0
		_pin_idx.append(i)
		_pin_bone.append(best_bone)
		_pin_bind.append(skin.get_bind_pose(best_bone) * _rest[i])


func _is_in_pin_region(p: Vector3) -> bool:
	var min_p: Vector3 = _pin_region.get("min", Vector3(-INF, -INF, -INF))
	var max_p: Vector3 = _pin_region.get("max", Vector3(INF, INF, INF))
	return p.x >= min_p.x and p.x <= max_p.x and p.y >= min_p.y and p.y <= max_p.y and p.z >= min_p.z and p.z <= max_p.z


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


# 预计算外层每个顶点所属的三角形列表（加速内衬/描边绑定查找）
func _build_vertex_triangles() -> void:
	_vert_tris.resize(_n)
	for i in _n:
		_vert_tris[i] = PackedInt32Array()
	var tri_count := _indices.size() / 3
	for t in tri_count:
		for k in 3:
			var v := _indices[t * 3 + k]
			(_vert_tris[v] as PackedInt32Array).append(t)


	# 为外层以外的所有表面各建一个跟随面，绑定到外层布料
func _build_followers(source_mesh: MeshInstance3D) -> void:
	_followers.clear()
	var parent := source_mesh.get_parent()
	for surf_idx in range(1, source_mesh.mesh.get_surface_count()):
		if surf_idx >= source_mesh.mesh.get_surface_count():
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
	for vi in f.n:
		_bind_follower_vertex(f, vi, verts[vi])

	f.array_mesh = ArrayMesh.new()
	_upload_follower(f)
	f.mesh_instance = MeshInstance3D.new()
	f.mesh_instance.name = "SkirtClothFollower_%d" % surf_idx
	f.mesh_instance.mesh = f.array_mesh
	f.mesh_instance.material_override = mat
	if parent != null:
		parent.add_child(f.mesh_instance)
	return f


# 把跟随面单个顶点绑定到外层布料：最近三角形 + 重心坐标 + 法向偏移
func _bind_follower_vertex(f: Follower, vi: int, p: Vector3) -> void:
	# 1) 最近外层顶点
	var best_v := 0
	var best_d2 := INF
	for i in _n:
		var d2 := _rest[i].distance_squared_to(p)
		if d2 < best_d2:
			best_d2 = d2
			best_v = i
	# 2) 在邻接三角形中找最近投影
	var best_tri := -1
	var best_u := 0.0; var best_v2 := 0.0; var best_w := 0.0
	var best_q := Vector3.ZERO
	var best_dist2 := INF
	var tris := [(_vert_tris[best_v] as PackedInt32Array)]
	if (tris[0] as PackedInt32Array).size() == 0:
		# 兜底：全量搜索
		tris = [_all_triangle_indices()]
	for t in tris[0]:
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
		return
	f.tri[vi] = best_tri
	f.bu[vi] = best_u; f.bv[vi] = best_v2; f.bw[vi] = best_w
	var a := _indices[best_tri * 3 + 0]
	var b := _indices[best_tri * 3 + 1]
	var c := _indices[best_tri * 3 + 2]
	var nrm := (_rest[b] - _rest[a]).cross(_rest[c] - _rest[a])
	var nl := nrm.length()
	f.noff[vi] = nrm.normalized().dot(p - best_q) if nl > 0.000001 else 0.0


func _all_triangle_indices() -> PackedInt32Array:
	var out := PackedInt32Array()
	var tri_count := _indices.size() / 3
	for t in tri_count:
		out.append(t)
	return out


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


# 每帧根据外层布料当前姿态更新所有跟随面顶点
func _update_followers() -> void:
	for f in _followers:
		var fobj := f as Follower
		for vi in fobj.n:
			var t := fobj.tri[vi]
			var i0 := _indices[t * 3 + 0]
			var i1 := _indices[t * 3 + 1]
			var i2 := _indices[t * 3 + 2]
			var p0 := _pos[i0]; var p1 := _pos[i1]; var p2 := _pos[i2]
			var nrm := (p1 - p0).cross(p2 - p0)
			var nl := nrm.length()
			var n := nrm / nl if nl > 0.000001 else Vector3.UP
			var q := fobj.bu[vi] * p0 + fobj.bv[vi] * p1 + fobj.bw[vi] * p2
			fobj.positions[vi] = q + n * fobj.noff[vi]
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


# 把当前质点位置/法线写回网格（CPU 版：整面重建，裙面很小，开销可忽略）
func _upload_mesh() -> void:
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
	if _simulation_elapsed < _simulation_interval:
		return
	delta = _simulation_elapsed
	_simulation_elapsed = 0.0
	delta = clampf(delta, 0.0, 0.033)
	var down := skeleton.global_transform.basis.inverse() * Vector3.DOWN
	_update_pins()
	_update_grabs()
	_integrate(delta, down)
	for _it in constraint_iterations:
		_solve_structural()
		_solve_bending()
	_collide(down)
	if _structural_hard:
		# 不可伸长只禁止边长超过 rest 长度，允许压缩以保留头发弯曲能力。
		for _it in 8:
			_solve_nonstretch_structural()
	_upload_mesh()
	_update_followers()


# 每帧把腰钉质点贴到骨架当前姿态，保证裙子上沿跟随身体
func _update_pins() -> void:
	for p in _pin_idx.size():
		var i := _pin_idx[p]
		var bp := skeleton.get_bone_global_pose(_pin_bone[p])
		var target := bp * _pin_bind[p]
		_pos[i] = target
		_prev[i] = target


# ---- 手部捏合抓取 ----
# 锚点质点每帧先行钉到捏合点（inv_mass=0，积分/约束/碰撞都不会再动它），
# 随后 _integrate/_solve/_collide 看到的是「无穷重」的抓取点，布料经约束整体挂上去。
# 抓取期间保留 prev→pos 的帧间差作为速度，松手瞬间该速度交还 Verlet 积分，布料顺势回摆。

func _update_grabs() -> void:
	if not grab_enabled:
		if not _grabs.is_empty():
			_release_all_grabs()
		return
	var alive := {}
	for g in hand_grabs:
		if g is Dictionary:
			alive[int(g.get("id", -1))] = true
	for id in _grabs.keys():
		if not alive.has(id):
			_release_grab(id)
	for g in hand_grabs:
		if not g is Dictionary:
			continue
		var id := int(g.get("id", -1))
		var wp: Vector3 = g.get("pos", Vector3.INF)
		if not is_finite(wp.x) or not is_finite(wp.y) or not is_finite(wp.z):
			continue
		var center := skeleton.to_local(wp)
		if _grabs.has(id):
			var grab: Dictionary = _grabs[id]
			var verts: PackedInt32Array = grab["verts"]
			var offsets: PackedVector3Array = grab["offsets"]
			for k in verts.size():
				var i := verts[k]
				_prev[i] = _pos[i]
				_pos[i] = center + offsets[k]
		else:
			_try_start_grab(id, center)


# 新捏合：在吸附半径内找最近的自由质点作锚，再把它 grab_patch_radius 邻域内的
# 自由质点一起钉住（各记相对捏合点的偏移，整片随手刚体移动，捏住感更实）。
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
			offsets.append(_pos[i] - center)
			_inv_mass[i] = 0.0
			_prev[i] = _pos[i]  # 抓取瞬间不注入速度
	_grabs[id] = {"verts": verts, "offsets": offsets}


func _release_grab(id: int) -> void:
	if not _grabs.has(id):
		return
	var grab: Dictionary = _grabs[id]
	var verts: PackedInt32Array = grab["verts"]
	for k in verts.size():
		_inv_mass[verts[k]] = 1.0  # prev/pos 保持最后一帧差值，速度自然交还积分器
	_grabs.erase(id)


func _release_all_grabs() -> void:
	for id in _grabs.keys():
		_release_grab(id)


# Verlet 积分：位置 + 隐式速度，施加重力与空气阻力
func _integrate(delta: float, down: Vector3) -> void:
	var acceleration := down * gravity
	var g := acceleration * (delta * delta)
	for i in _n:
		if _inv_mass[i] <= 0.0:
			continue
		var vel := (_pos[i] - _prev[i]) * damping
		if _rest_position_strength > 0.0:
			var to_rest := _rest[i] - _pos[i]
			vel += to_rest * (_rest_position_strength * delta)
			if _rest_position_damping > 0.0:
				vel = vel.lerp(vel * (1.0 - _rest_position_damping), _rest_position_damping)
		_prev[i] = _pos[i]
		_pos[i] = _pos[i] + vel + g


func _solve_structural() -> void:
	for e in _sa.size():
		_project_distance(_sa[e], _sb[e], _slen[e], structural_stiffness)


func _solve_nonstretch_structural() -> void:
	for e in _sa.size():
		_project_nonstretch(_sa[e], _sb[e], _slen[e])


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


func _project_nonstretch(a: int, b: int, rest_len: float) -> void:
	var wa := _inv_mass[a]
	var wb := _inv_mass[b]
	var wsum := wa + wb
	if wsum <= 0.0:
		return
	var d := _pos[b] - _pos[a]
	var len := d.length()
	if len <= rest_len or len < 0.000001:
		return
	var corr := d * ((len - rest_len) / len)
	_pos[a] += corr * (wa / wsum)
	_pos[b] -= corr * (wb / wsum)


# 碰撞：手指碰撞球（世界坐标 → 模型空间）+ 髋部身体碰撞
func _collide(down: Vector3) -> void:
	var scale := skeleton.global_transform.basis.get_scale()
	var scl := (scale.x + scale.y + scale.z) / 3.0
	if scl < 0.0001:
		scl = 1.0
	if hand_collide_enabled:
		for c in hand_colliders:
			if not c is Dictionary:
				continue
			var wp: Vector3 = c.get("pos", Vector3.INF)
			if not is_finite(wp.x) or not is_finite(wp.y) or not is_finite(wp.z):
				continue
			var center := skeleton.to_local(wp)
			var radius := float(c.get("radius", 0.0)) / scl + hand_collider_radius_bonus
			_push_out(center, radius, hand_push_strength)
	if body_collide_enabled and _body_bone_idx >= 0:
		var ctrl := skeleton.get_bone_global_pose(_body_bone_idx).origin
		_push_out(ctrl, body_collider_radius, body_push_strength)


# 把所有未被钉死的质点沿法线推出碰撞球（strength 控制软硬程度）
func _push_out(center: Vector3, radius: float, strength: float) -> void:
	for i in _n:
		if _inv_mass[i] <= 0.0:
			continue
		var d := _pos[i] - center
		var dd := d.length()
		if dd >= radius or dd < 0.000001:
			continue
		var n := d / dd if dd > 0.000001 else Vector3.UP
		_pos[i] += n * ((radius - dd) * strength)