extends SceneTree
## 布料系统 headless 测试：加载真实模型，按 receiver.gd 的 CLOTH_TASKS 配置建布料，
## 跑帧验证正确性（顶点数/UV/钉扎/胶囊碰撞/有限性）并测每帧耗时。

const SKIRT_CLOTH_SCRIPT := preload("res://skirt_cloth.gd")
const HAND_CLIENT_SCRIPT := preload("res://hand_client.gd")

var _fail := 0


func _check(cond: bool, msg: String) -> void:
	if cond:
		print("  OK   ", msg)
	else:
		_fail += 1
		printerr("  FAIL ", msg)


func _init() -> void:
	# _init 阶段节点尚未进入场景树（global_transform 不可用），推迟到首帧
	process_frame.connect(_run, CONNECT_ONE_SHOT)


func _run() -> void:
	var ps := ResourceLoader.load("res://scene.glb") as PackedScene
	if ps == null:
		printerr("scene.glb 加载失败"); quit(1); return
	var root := ps.instantiate()
	get_root().add_child(root)
	var skel: Skeleton3D = null
	var meshes := {}
	var stack := [root]
	while stack.size() > 0:
		var n: Node = stack.pop_back()
		if n is Skeleton3D:
			skel = n
		if n is MeshInstance3D:
			meshes[str(n.name)] = n
		for c in n.get_children():
			stack.append(c)
	if skel == null:
		printerr("无骨架"); quit(1); return

	# 1) 脚本编译检查（receiver/spring_bones 语法）+ 读生产布料配置
	var recv := load("res://receiver.gd")
	_check(recv != null, "receiver.gd 解析")
	var spring := load("res://spring_bones.gd")
	_check(spring != null, "spring_bones.gd 解析")
	# 布料任务已迁入 model_profiles.gd（2026-11-21 多模型），此处读普拉娜 profile
	var tasks: Array = load("res://model_profiles.gd").get_profile("plana")["cloth_tasks"]
	_check(tasks.size() >= 1, "布料任务数量 %d >= 1（当前激活 %d 个）" % [tasks.size(), tasks.size()])

	# 2) 建布料（同 receiver._setup_cloth 路径）
	var cloths := []
	for task in tasks:
		var mi: MeshInstance3D = meshes[task["mesh"]]
		var cloth = SKIRT_CLOTH_SCRIPT.new()
		cloth.name = "%sCloth" % task["mesh"]
		get_root().add_child(cloth)
		cloth.configure(task)
		var t0 := Time.get_ticks_usec()
		var ok: bool = cloth.setup(skel, mi)
		var setup_ms := (Time.get_ticks_usec() - t0) / 1000.0
		print("[%s] setup %.0f ms" % [task["mesh"], setup_ms])
		if not ok:
			_fail += 1
			printerr("  FAIL setup 失败: ", task["mesh"])
			continue
		cloths.append(cloth)
		_verify_setup(cloth, mi, task)

	# 3) 跑帧 + 计时（按生产 60Hz 步进：33ms 步长的模拟器自然隔帧运行）
	var frames := 180
	var totals := {}
	for cloth in cloths:
		totals[cloth.name] = 0.0
	var t_start := Time.get_ticks_usec()
	for f in frames:
		for cloth in cloths:
			var t0 := Time.get_ticks_usec()
			cloth.process_cloth(1.0 / 60.0)
			totals[cloth.name] += Time.get_ticks_usec() - t0
	var wall_ms := (Time.get_ticks_usec() - t_start) / 1000.0
	print("模拟 %d 帧墙钟 %.1f ms（%.2f ms/帧全部模拟器摊销）" % [frames, wall_ms, wall_ms / frames])
	for cloth in cloths:
		print("  %-12s %.2f ms/帧（60Hz 摊销）" % [cloth.name, totals[cloth.name] / 1000.0 / frames])

	# 4) 正确性：有限性、钉扎跟随、胶囊碰撞生效
	for cloth in cloths:
		_verify_runtime(cloth, skel)

	# 5) 腿部胶囊碰撞效果：取左大腿胶囊宽相位列表里的一颗质点，瞬移到胶囊内部
	# （偏离轴心 1cm 保证有推出方向），跑一次身体碰撞应被推到半径附近
	var skirt = cloths[0]
	var thigh := skel.find_bone("DEF-thigh.L")
	var thigh2 := skel.find_bone("DEF-thigh.L.001")
	_check(thigh >= 0 and thigh2 >= 0, "腿部胶囊骨骼存在")
	var pa: Vector3 = skel.get_bone_global_pose(thigh).origin
	var pb: Vector3 = skel.get_bone_global_pose(thigh2).origin
	var cap_def: Dictionary = {}
	for d in skirt._collider_defs:
		if d["capsule"] and d["ia"] == thigh:
			cap_def = d
			break
	_check(not cap_def.is_empty(), "找到左大腿胶囊定义")
	if not cap_def.is_empty():
		var verts: PackedInt32Array = cap_def["verts"]
		_check(verts.size() > 0, "左大腿胶囊宽相位列表非空（%d 质点）" % verts.size())
		var test_i: int = verts[0]
		var axis_dir := (pb - pa).normalized()
		var any_perp := axis_dir.cross(Vector3(0, 0, 1))
		if any_perp.length_squared() < 0.001:
			any_perp = axis_dir.cross(Vector3(1, 0, 0))
		any_perp = any_perp.normalized()
		var mid := (pa + pb) * 0.5 + any_perp * 0.01
		skirt.force_set_point(test_i, mid)
		skirt._refresh_collider_cache()
		skirt._collide_body()
		var d := _dist_point_segment(skirt._pos[test_i], pa, pb)
		_check(d >= 0.055, "胶囊把内部质点推出（到轴距离 %.3f >= 0.065-容差）" % d)

	# 6) 手部碰撞不崩溃
	skirt.hand_colliders = [{"pos": skirt.skeleton.to_global(Vector3(0, 0.6, 0)), "radius": 0.05}]
	for f in 5:
		skirt.process_cloth(0.05)
	_check(true, "手部碰撞球跑 5 帧无崩溃")

	# 7) 抬腿动作：绕世界 X 轴旋转左大腿骨 25° 跑 40 帧，布料应保持有限且产生形变
	var gb: Transform3D = skel.get_bone_global_pose(thigh)
	var world_swing := Quaternion(Vector3(1, 0, 0), deg_to_rad(25.0))
	var local_swing: Quaternion = (gb.basis.inverse() * Basis(world_swing) * gb.basis).get_rotation_quaternion()
	skel.set_bone_pose_rotation(thigh, local_swing * skel.get_bone_pose_rotation(thigh))
	var pa2: Vector3 = skel.get_bone_global_pose(thigh).origin
	var pb2: Vector3 = skel.get_bone_global_pose(thigh2).origin
	_check(pb.distance_to(pb2) > 0.03, "胶囊端点随骨骼移动（%.3f m）" % pb.distance_to(pb2))
	var saw_inside := 0
	for f in 40:
		skirt.process_cloth(1.0 / 60.0)
	# 帧末检查：当前姿态下，宽相位列表里的质点不应深陷胶囊内部
	var cap_cache: Dictionary = {}
	skirt._refresh_collider_cache()
	for c in skirt._collider_cache:
		if c["capsule"] and int(c["ia"]) == thigh:
			cap_cache = c
			break
	var min_d := INF
	if not cap_cache.is_empty():
		var seg_a: Vector3 = cap_cache["pa"]
		var seg_b: Vector3 = cap_cache["pb"]
		var list: PackedInt32Array = cap_cache["verts"]
		for k in list.size():
			min_d = minf(min_d, _dist_point_segment(skirt._pos[list[k]], seg_a, seg_b))
	skel.set_bone_pose_rotation(thigh, Quaternion.IDENTITY)
	var bad2 := 0
	for i in skirt._n:
		var p: Vector3 = skirt._pos[i]
		if not (is_finite(p.x) and is_finite(p.y) and is_finite(p.z)):
			bad2 += 1
	_check(bad2 == 0 and min_d >= 0.05, "抬腿 40 帧：位置有限且质点未被胶囊穿透（min_dist=%.3f >= 0.05）" % min_d)

	# 8) 捏合抓取：吸附→精确跟手→信号闪断不脱手→丢失超宽限帧后释放
	var free_i := -1
	for i in skirt._n:
		if skirt._inv_mass[i] > 0.0:
			free_i = i
			break
	_check(free_i >= 0, "裙子存在自由质点")
	var g0: Vector3 = skirt.skeleton.to_global(skirt._pos[free_i])
	_check(skirt.nearest_grab_distance(g0) < 0.001,
		"nearest_grab_distance 抓前≈0（%.4f m）" % skirt.nearest_grab_distance(g0))
	skirt.hand_grabs = [{"id": 99, "pos": g0}]
	for f in 3:
		skirt.process_cloth(1.0 / 60.0)
	var n_grabbed: int = (skirt._grabs.get(99, {"verts": PackedInt32Array()}) as Dictionary)["verts"].size()
	_check(skirt._grabs.has(99) and n_grabbed > 0, "捏合吸附裙摆（抓住 %d 质点）" % n_grabbed)
	_check(skirt.get_active_grab_ids().has(99), "get_active_grab_ids 报告抓取中的手")
	_check(skirt.nearest_grab_distance(g0) > 0.01,
		"nearest_grab_distance 排除已抓质点（%.3f m > 0.01）" % skirt.nearest_grab_distance(g0))
	var g1: Vector3 = g0 + Vector3(0.2, 0.1, 0.0)
	skirt.hand_grabs = [{"id": 99, "pos": g1}]
	skirt.process_cloth(1.0 / 60.0)
	var g1_local: Vector3 = skirt.skeleton.to_local(g1)
	var best_d2 := INF
	for i in skirt._n:
		best_d2 = minf(best_d2, skirt._pos[i].distance_squared_to(g1_local))
	_check(best_d2 < 0.0004, "锚点精确贴手（最近质点距捏合点 %.4f m）" % sqrt(best_d2))
	skirt.hand_grabs = []
	skirt.process_cloth(1.0 / 60.0)
	skirt.process_cloth(1.0 / 60.0)
	_check(skirt._grabs.has(99), "捏合信号闪断 2 帧不脱手")
	for f in skirt.grab_release_frames + 2:
		skirt.process_cloth(1.0 / 60.0)
	_check(not skirt._grabs.has(99), "信号丢失超宽限帧后释放")
	var bad3 := 0
	for i in skirt._n:
		var p: Vector3 = skirt._pos[i]
		if not (is_finite(p.x) and is_finite(p.y) and is_finite(p.z)):
			bad3 += 1
	_check(bad3 == 0, "抓取释放后质点位置全部有限")

	# 8c) hand_client 多布料仲裁：一次捏合只归最近的一块布；已抓中的手优先续抓
	var hc = HAND_CLIENT_SCRIPT.new()
	var cloth_a := MockCloth.new()
	var cloth_b := MockCloth.new()
	cloth_a.nearest = 0.10
	cloth_b.nearest = 0.05
	var asg: Dictionary = hc._arbitrate_grabs([cloth_a, cloth_b], [{"id": 1, "pos": Vector3.ZERO}])
	_check(asg.get(cloth_a, []).size() == 0 and asg.get(cloth_b, []).size() == 1,
		"仲裁：捏合点归更近的布料（A=%d B=%d）" % [asg.get(cloth_a, []).size(), asg.get(cloth_b, []).size()])
	cloth_a.held = [1]
	asg = hc._arbitrate_grabs([cloth_a, cloth_b], [{"id": 1, "pos": Vector3.ZERO}])
	_check(asg.get(cloth_a, []).size() == 1 and asg.get(cloth_b, []).size() == 0,
		"仲裁：已抓中的手优先续抓原布料（B 更近也不换）")
	cloth_a.held = []
	cloth_a.nearest = 0.01
	var asg2: Dictionary = hc._arbitrate_grabs([cloth_a, cloth_b],
		[{"id": 1, "pos": Vector3.ZERO}, {"id": 2, "pos": Vector3.ONE}])
	_check(asg2.get(cloth_a, []).size() == 2 and asg2.get(cloth_b, []).size() == 0,
		"仲裁：两手可同时归同一块布（A=%d B=%d）" % [asg2.get(cloth_a, []).size(), asg2.get(cloth_b, []).size()])

	# 8b) 回位目标蒙皮：转头 50° 后 acc hair（头巾）自由质点应跟着头走——
	#     收敛后贴近「蒙皮 rest 目标」（按质点蒙皮权重 LBS），而不是被弹簧拉回
	#     头没转时的静态姿态。gravity=0 + rps=0.5：收敛位置即回位目标本身，
	#     头巾区域也没有身体碰撞体干扰。
	var head_idx := skel.find_bone("head")
	_check(head_idx >= 0, "head 骨存在")
	# 模型导入姿态自带旋转（head 非 identity），复位必须还原原姿态而不是 identity
	var head_rot0: Quaternion = skel.get_bone_pose_rotation(head_idx)
	var acc_hair := -1
	for ci in cloths.size():
		if cloths[ci].name.begins_with("acc hair"):
			acc_hair = ci
			break
	if acc_hair < 0:
		print("  SKIP 回位目标蒙皮（acc hair 任务已停用）")
	else:
		var hair = cloths[acc_hair]
		_check(hair._rest_bones.size() > 0, "acc hair 回位目标已建蒙皮表（%d 骨）" % hair._rest_bones.size())
		var static_off := 0.0
		var free_cnt := 0
		for i in hair._n:
			if hair._inv_mass[i] <= 0.0:
				continue
			free_cnt += 1
			static_off = maxf(static_off, hair._pos[i].distance_to(hair._rest[i]))
		_check(static_off < 0.01, "转头前头巾贴静态 rest（最大偏离 %.4f）" % static_off)
		skel.set_bone_pose_rotation(head_idx, Quaternion(Vector3.RIGHT, deg_to_rad(-50.0)))
		for f in 300:
			hair.process_cloth(1.0 / 60.0)
		# 手算 LBS 目标与收敛位置比对；同时确认整体确实离开了静态姿态
		var worst_t := 0.0
		var moved_sum := 0.0
		for i in hair._n:
			if hair._inv_mass[i] <= 0.0:
				continue
			var t := Vector3.ZERO
			var wsum := 0.0
			for k in 4:
				var w: float = hair._rest_skin_weights[i * 4 + k]
				if w <= 0.0:
					continue
				var ref: int = hair._rest_skin_bones[i * 4 + k]
				var bm: Transform3D = skel.get_bone_global_pose(hair._rest_bones[ref]) * hair._rest_bone_bind[ref]
				t += bm * hair._rest[i] * w
				wsum += w
			if wsum > 0.001:
				t /= wsum
			else:
				t = hair._rest[i]
			worst_t = maxf(worst_t, hair._pos[i].distance_to(t))
			moved_sum += hair._pos[i].distance_to(hair._rest[i])
		var moved_avg := moved_sum / maxf(1.0, float(free_cnt))
		_check(worst_t < 0.03, "转头 50° 收敛：头巾跟随蒙皮 rest 目标（最大偏差 %.3f < 0.03）" % worst_t)
		_check(moved_avg > 0.02, "头巾整体随头离开静态姿态（平均位移 %.3f）" % moved_avg)
		skel.set_bone_pose_rotation(head_idx, head_rot0)
		for f in 300:
			hair.process_cloth(1.0 / 60.0)
		var back := 0.0
		for i in hair._n:
			if hair._inv_mass[i] <= 0.0:
				continue
			back = maxf(back, hair._pos[i].distance_to(hair._rest[i]))
		_check(back < 0.02, "头回正后头巾回到静态 rest（最大偏离 %.4f < 0.02）" % back)

	# 9) 弹簧骨长发穿模回归：後ろ髪 恢复弹簧驱动，抬头 50° 跑 90 帧后，
	#    每根发骨到各躯干碰撞球的距离不得小于 min(半径, 静止距离)（软推允许小容差）。
	#    此前只有 4 个上身后碰撞球，长发会从肚子里穿出来。
	#    排除表与生产一致（receiver._setup_spring_bones）：本步只测後ろ髪，
	#    若让默认链表把 スカーフ1/2 甩离 rest，第 10 步布料钉扎带与 rest 弹簧
	#    会形成永久争持的极限环（RMS ~4mm/tick 不衰减），静止收敛必挂。
	var spring_sim = (spring as GDScript).new()
	get_root().add_child(spring_sim)
	spring_sim.configure({"excluded_chain_bases": ["スカート", "ロングコート", "スカーフ"]})
	spring_sim.setup(skel)
	var hair_entries := []
	for e in spring_sim._entries:
		if skel.get_bone_name(e["bone"]).begins_with("後ろ髪"):
			hair_entries.append(e)
	_check(hair_entries.size() >= 88, "後ろ髪弹簧骨 %d 根（11 链 × 8）" % hair_entries.size())
	_check(spring_sim._body_colliders.size() >= 9, "身体碰撞球 %d 个（含脊柱 5 球）" % spring_sim._body_colliders.size())
	# 後ろ髪7 白名单：该发包在限位角度内绕不开 head 球，满力推会打转，已豁免
	var scarf7_flag := -1
	for e in spring_sim._entries:
		if skel.get_bone_name(e["bone"]) == "後ろ髪7":
			scarf7_flag = 1 if e["no_body_collide"] else 0
	_check(scarf7_flag == 1, "後ろ髪7 已豁免身体碰撞（白名单生效）")
	skel.set_bone_pose_rotation(head_idx, Quaternion(Vector3.RIGHT, deg_to_rad(-50.0)))
	for f in 90:
		spring_sim.process_spring(1.0 / 60.0)
	var worst := 0.0
	var worst_info := ""
	for e in hair_entries:
		if e["parent_spring"] < 0:
			# 链根骨焊死在头骨上（如后颈挂点），位置由骨骼动画决定，
			# 弹簧系统无权移动——极端抬头时骨架自身都会与胸口相交，不属于穿模
			continue
		var tip: Vector3 = skel.get_bone_global_pose(e["bone"]).origin
		var rest_tip: Vector3 = e["rest_tip"]
		for bc in spring_sim._body_colliders:
			var cp: Vector3 = skel.get_bone_global_pose(bc["idx"]).origin
			var cr: float = bc["radius"]
			var limit := minf(cr, rest_tip.distance_to(cp))
			var viol := limit - tip.distance_to(cp)
			if viol > worst:
				worst = viol
				worst_info = "%s vs %s: d=%.3f limit=%.3f (cr=%.2f rest_d=%.3f) tip=(%.2f,%.2f,%.2f)" % [
					skel.get_bone_name(e["bone"]), skel.get_bone_name(bc["idx"]),
					tip.distance_to(cp), limit, cr, rest_tip.distance_to(cp), tip.x, tip.y, tip.z]
	_check(worst <= 0.03, "抬头 50°：发骨未穿入躯干（最大越界 %.3f m <= 0.03）" % worst)
	if worst > 0.03:
		printerr("  worst: ", worst_info)
	# 9b) 抬头保持时的旋转回归：绕不开碰撞球的骨若不停挣扎会持续打转
	#     （静止参考用移动球心曾致後ろ髪7 达 0.295 rad/帧 ≈ 每秒 8 圈）。
	#     保持抬头 240 帧，任一发骨的平均帧间旋转必须低于自然摆动水平
	#     （风+弹簧无碰撞基线 ~0.005 rad/帧）。
	var prev_rot := {}
	for e in spring_sim._entries:
		if skel.get_bone_name(e["bone"]).begins_with("後ろ髪"):
			prev_rot[e["bone"]] = skel.get_bone_pose_rotation(e["bone"])
	var spin_sum := {}
	for f in 240:
		spring_sim.process_spring(1.0 / 60.0)
		for b in prev_rot.keys():
			var r: Quaternion = skel.get_bone_pose_rotation(b)
			spin_sum[b] = float(spin_sum.get(b, 0.0)) + r.angle_to(prev_rot[b])
			prev_rot[b] = r
	var worst_spin := 0.0
	var worst_spin_name := ""
	for b in spin_sum.keys():
		var avg_spin: float = spin_sum[b] / 240.0
		if avg_spin > worst_spin:
			worst_spin = avg_spin
			worst_spin_name = skel.get_bone_name(b)
	_check(worst_spin < 0.01, "抬头保持：发骨无持续打转（最大平均 %.4f rad/帧 %s < 0.01）" % [worst_spin, worst_spin_name])
	skel.set_bone_pose_rotation(head_idx, head_rot0)
	spring_sim.free()

	# 10) acc shirt 抖动回归：生产配置下弹簧骨与布料同跑。模型没有围巾网格，
	#     acc shirt 蒙皮全挂在 スカーフ 骨上——若弹簧空摆这些骨（未排除），钉扎点
	#     每帧被拽，gravity 不足以锚定时布料持续上下振荡不衰减。
	#     排除生效后钉扎骨骼静止，静止布料的质点速度必须衰减到近零
	#     （生产配置 gravity=0.0：rest_position_strength=0.5 的回位弹簧即回复锚；
	#     若换 2.0，重导出后的 surf1 上飘带末端会持续摆动不收敛，实测 RMS 0.022）。
	var spring_prod = (spring as GDScript).new()
	get_root().add_child(spring_prod)
	spring_prod.configure({
		"stiffness": 0.3, "damping": 0.78, "gravity": 1.0,
		"wind_enabled": true, "wind_strength": 0.2, "wind_gust": 0.7, "wind_speed": 0.2,
		"excluded_chain_bases": ["スカート", "ロングコート", "スカーフ"],
	})
	spring_prod.setup(skel)
	var scarf_in_spring := 0
	for e in spring_prod._entries:
		if skel.get_bone_name(e["bone"]).begins_with("スカーフ"):
			scarf_in_spring += 1
	_check(scarf_in_spring == 0, "スカーフ 骨已从弹簧链排除（残留 %d 根）" % scarf_in_spring)
	var shirt_active := false
	for t in tasks:
		if t["mesh"] == "acc shirt":
			shirt_active = true
			break
	var shirt_idx := -1
	if shirt_active:
		for ci in cloths.size():
			if cloths[ci].name.begins_with("acc shirt"):
				shirt_idx = ci
				break
		_check(shirt_idx >= 0, "acc shirt 布料实例存在")
	else:
		print("  SKIP acc shirt 抖动回归（任务已在 CLOTH_TASKS 停用）")
	if shirt_idx >= 0:
		var shirt = cloths[shirt_idx]
		# 防重导出 glb 再把面序翻回去：被模拟的必须是领结+飘带（千级质点），
		# 而不是 18 顶点的制服结下衬补丁（翻回去 = 领结整体塌缩消失）
		_check(shirt._n >= 1000, "acc shirt 模拟的是领结表面（%d 质点 >= 1000）" % shirt._n)
		var free_n := 0
		for i in shirt._n:
			if shirt._inv_mass[i] > 0.0:
				free_n += 1
		for f in 300:
			spring_prod.process_spring(1.0 / 60.0)
			shirt.process_cloth(1.0 / 60.0)
		var worst_v := 0.0
		for f in 60:
			spring_prod.process_spring(1.0 / 60.0)
			shirt.process_cloth(1.0 / 60.0)
			var vsum := 0.0
			for i in shirt._n:
				if shirt._inv_mass[i] <= 0.0:
					continue
				var v: Vector3 = shirt._pos[i] - shirt._prev[i]
				vsum += v.length_squared()
			worst_v = maxf(worst_v, sqrt(vsum / maxf(1.0, float(free_n))))
		_check(worst_v < 0.0005, "acc shirt 静止收敛（60 帧最大质点速度 %.6f m/tick < 0.0005，自由 %d 质点）" % [worst_v, free_n])
	spring_prod.free()

	print("")
	if _fail == 0:
		print("ALL PASS")
	else:
		printerr("FAILURES: ", _fail)
	quit(0 if _fail == 0 else 1)


func _verify_setup(cloth, mi: MeshInstance3D, task: Dictionary) -> void:
	var sim_surf := maxi(0, int(task.get("surface", 0)))
	var arr := mi.mesh.surface_get_arrays(sim_surf)
	var full_n: int = (arr[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	var decimated: bool = cloth._decimated
	# 渲染网格顶点数/索引/UV 必须与原网格一致（材质不变的关键）
	var uploaded_verts: int = cloth.array_mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX].size()
	_check(uploaded_verts == full_n, "渲染顶点数一致 %d == %d" % [uploaded_verts, full_n])
	var uploaded_uv: PackedVector2Array = cloth.array_mesh.surface_get_arrays(0)[Mesh.ARRAY_TEX_UV]
	var orig_uv: PackedVector2Array = arr[Mesh.ARRAY_TEX_UV]
	_check(uploaded_uv.size() == orig_uv.size(), "UV 数量一致 %d == %d" % [uploaded_uv.size(), orig_uv.size()])
	if decimated:
		_check(cloth._n < full_n, "抽稀生效：质点 %d < 顶点 %d" % [cloth._n, full_n])
		var kept := 0
		for v in cloth._bind_tri.size():
			if cloth._bind_tri[v] >= 0:
				kept += 1
		var ratio := float(kept) / float(full_n)
		_check(ratio > 0.98, "绑定覆盖率 %.1f%%" % (ratio * 100.0))
		_check(cloth._followers.size() == mi.mesh.get_surface_count() - 1,
			"跟随面数量 %d == %d" % [cloth._followers.size(), mi.mesh.get_surface_count() - 1])
	else:
		_check(cloth._n == full_n, "全量模式质点数一致")
	# 胶囊碰撞体数量（默认 8 腿部胶囊 + 髋部球）；task 显式关闭身体碰撞时应为 0
	var n_capsules := 0
	for d in cloth._collider_defs:
		if d["capsule"]:
			n_capsules += 1
	var want_capsules := 8 if bool(task.get("body_collide_enabled", true)) else 0
	_check(n_capsules == want_capsules, "腿部胶囊 %d == %d" % [n_capsules, want_capsules])
	var total_list := 0
	for d in cloth._collider_defs:
		total_list += (d["verts"] as PackedInt32Array).size()
	print("  宽相位邻接表合计 %d 质点" % total_list)


func _verify_runtime(cloth, skel: Skeleton3D) -> void:
	var bad := 0
	for i in cloth._n:
		var p: Vector3 = cloth._pos[i]
		if not (is_finite(p.x) and is_finite(p.y) and is_finite(p.z)):
			bad += 1
	_check(bad == 0, "%s 质点位置全部有限" % cloth.name)
	# 钉扎质点应贴合骨骼目标
	var pin_err := 0.0
	for k in cloth._pin_idx.size():
		var i: int = cloth._pin_idx[k]
		var target: Vector3 = skel.get_bone_global_pose(cloth._pin_bone[k]) * cloth._pin_bind[k]
		pin_err = maxf(pin_err, cloth._pos[i].distance_to(target))
	_check(pin_err < 0.001, "%s 钉扎贴合骨骼（最大误差 %.4f）" % [cloth.name, pin_err])
	# 无驱动静止收敛后，质点不应被弹离 rest 姿态过远（防「碰撞体把布料弹飞」类 bug）
	var drift := 0.0
	for i in cloth._n:
		drift = maxf(drift, cloth._pos[i].distance_to(cloth._rest[i]))
	_check(drift < 0.5, "%s 静止收敛后最大漂移 %.3f m < 0.5" % [cloth.name, drift])


func _dist_point_segment(p: Vector3, a: Vector3, b: Vector3) -> float:
	var ab := b - a
	var t := clampf((p - a).dot(ab) / maxf(ab.length_squared(), 0.000001), 0.0, 1.0)
	return p.distance_to(a + ab * t)


# 仲裁测试用布料桩：只实现 hand_client._arbitrate_grabs 需要的两个接口
class MockCloth extends RefCounted:
	var nearest := INF
	var held: Array = []
	func get_active_grab_ids() -> Array:
		return held
	func nearest_grab_distance(_world_pos) -> float:
		return nearest
