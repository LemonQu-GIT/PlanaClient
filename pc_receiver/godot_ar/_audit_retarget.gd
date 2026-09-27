extends SceneTree

## 重定向 rest 姿势审计：对比模型 DEF 骨的 rest 方向与 cskel27 T-pose 方向，
## 定位"第六章公式假设两边 rest 是同一解剖姿势"是否成立（翅膀手/外八的根因排查）。
##   godot --headless --path godot_ar --script res://_audit_retarget.gd

# cskel27 T-pose 关节坐标（ardy/assets/skeletons/cskel27/joints.p，米）
const CSKEL27 := {
	"Hips": Vector3(0, 0, 0),
	"Spine": Vector3(0, 0.071, -0.0473),
	"Spine1": Vector3(0, 0.1642, -0.0638),
	"Spine2": Vector3(0, 0.2585, -0.072),
	"Spine3": Vector3(0, 0.3531, -0.072),
	"Neck": Vector3(0, 0.6016, -0.0365),
	"Head": Vector3(0, 0.7298, -0.0139),
	"RightShoulder": Vector3(-0.032, 0.5259, -0.0187),
	"RightArm": Vector3(-0.1909, 0.5259, -0.0187),
	"RightForeArm": Vector3(-0.4863, 0.5259, -0.0187),
	"RightHand": Vector3(-0.719, 0.5259, -0.0187),
	"LeftShoulder": Vector3(0.032, 0.5259, -0.0187),
	"LeftArm": Vector3(0.1909, 0.5259, -0.0187),
	"LeftForeArm": Vector3(0.4863, 0.5259, -0.0187),
	"LeftHand": Vector3(0.719, 0.5259, -0.0187),
	"RightUpLeg": Vector3(-0.0949, -0.0277, 0),
	"RightLeg": Vector3(-0.0949, -0.4398, 0),
	"RightFoot": Vector3(-0.0949, -0.8959, 0),
	"RightToeBase": Vector3(-0.0949, -0.9544, 0.1607),
	"LeftUpLeg": Vector3(0.0949, -0.0277, 0),
	"LeftLeg": Vector3(0.0949, -0.4398, 0),
	"LeftFoot": Vector3(0.0949, -0.8959, 0),
	"LeftToeBase": Vector3(0.0949, -0.9544, 0.1607),
}

# 与 ardy_motion_client.gd 的 BONE_MAP 相同：源骨名 -> DEF 骨名
const MAP := {
	"Spine": "DEF-spine", "Spine1": "DEF-spine.001", "Spine2": "DEF-spine.002",
	"Spine3": "DEF-spine.003", "Neck": "DEF-spine.004", "Head": "DEF-spine.005",
	"LeftShoulder": "DEF-shoulder.L", "RightShoulder": "DEF-shoulder.R",
	"LeftArm": "DEF-upper_arm.L", "RightArm": "DEF-upper_arm.R",
	"LeftForeArm": "DEF-forearm.L", "RightForeArm": "DEF-forearm.R",
	"LeftHand": "DEF-hand.L", "RightHand": "DEF-hand.R",
	"LeftUpLeg": "DEF-thigh.L", "RightUpLeg": "DEF-thigh.R",
	"LeftLeg": "DEF-shin.L", "RightLeg": "DEF-shin.R",
	"LeftFoot": "DEF-foot.L", "RightFoot": "DEF-foot.R",
	"LeftToeBase": "DEF-toe.L", "RightToeBase": "DEF-toe.R",
}
# 源骨架里每根骨的"方向子骨"（取其 rest 方向用）
const CHILD := {
	"Spine": "Spine1", "Spine1": "Spine2", "Spine2": "Spine3", "Spine3": "Neck",
	"Neck": "Head", "Head": null,
	"LeftShoulder": "LeftArm", "LeftArm": "LeftForeArm", "LeftForeArm": "LeftHand",
	"LeftHand": null, "RightShoulder": "RightArm", "RightArm": "RightForeArm",
	"RightForeArm": "RightHand", "RightHand": null,
	"LeftUpLeg": "LeftLeg", "LeftLeg": "LeftFoot", "LeftFoot": "LeftToeBase",
	"LeftToeBase": null, "RightUpLeg": "RightLeg", "RightLeg": "RightFoot",
	"RightFoot": "RightToeBase", "RightToeBase": null,
}


func _process(_delta: float) -> bool:
	var scene = load("res://scene.glb")
	if scene == null:
		print("scene.glb 加载失败")
		quit()
		return true
	var node = scene.instantiate()
	get_root().add_child(node)
	var sk := _find_skeleton(node)
	if sk == null:
		print("找不到 Skeleton3D")
		quit()
		return true

	print("%-18s %-18s %8s %8s   %s" % ["源骨", "DEF 骨", "夹角(deg)", "长度比", "DEF rest 方向 vs cskel27 T-pose 方向"])
	for src in MAP:
		var def_name: String = MAP[src]
		var gi := sk.find_bone(def_name)
		if gi < 0:
			print("%-18s %-18s  找不到" % [src, def_name])
			continue
		var child_src = CHILD.get(src)
		if child_src == null:
			# 叶子骨：用 rest 全局旋转的 -Y? 打印朝向备查
			var q: Quaternion = sk.get_bone_global_rest(gi).basis.get_rotation_quaternion()
			print("%-18s %-18s   （叶子骨，rest 全局四元数 w=% .3f xyz=%s）"
				% [src, def_name, q.w, str(Vector3(q.x, q.y, q.z).snapped(Vector3.ONE * 0.001))])
			continue
		var gc := sk.find_bone(MAP[child_src])
		if gc < 0:
			continue
		var o1: Vector3 = sk.get_bone_global_rest(gi).origin
		var o2: Vector3 = sk.get_bone_global_rest(gc).origin
		var d_godot := (o2 - o1)
		var len_godot := d_godot.length()
		d_godot = d_godot.normalized()
		var d_src: Vector3 = (CSKEL27[child_src] - CSKEL27[src]).normalized()
		var angle := rad_to_deg(acos(clampf(d_godot.dot(d_src), -1.0, 1.0)))
		var len_src: float = (CSKEL27[child_src] - CSKEL27[src]).length()
		var flag := "  <-- 不匹配" if angle > 15.0 else ""
		print("%-18s %-18s %8.1f %8.2f   godot=%s src=%s%s"
			% [src, def_name, angle, len_godot / maxf(len_src, 0.001),
			_v(d_godot), _v(d_src), flag])
	quit()
	return true


func _v(d: Vector3) -> String:
	return "(%.2f, %.2f, %.2f)" % [d.x, d.y, d.z]


func _find_skeleton(n) -> Skeleton3D:
	if n is Skeleton3D:
		return n
	for c in n.get_children():
		var r = _find_skeleton(c)
		if r != null:
			return r
	return null
