extends SceneTree

## 真模型 + 真 npz 的重定向对比诊断：对指定帧，打印 Godot 渲染出的骨骼段方向，
## 与 ardy posed_joints 的地面真值并排对比（假设 skeleton 空间 ≈ ardy 世界系）。
##   godot --headless --path godot_ar --script res://_compare_ardy.gd

const ClientScript := preload("res://ardy_motion_client.gd")
const NPZ := "E:/ardy/outputs/smoke_local.npz"

# 与 Python 侧 dump 相同的对比段（源骨名对）
const SEGMENTS := [
	["LeftArm", "LeftForeArm"], ["LeftForeArm", "LeftHand"],
	["RightArm", "RightForeArm"], ["RightForeArm", "RightHand"],
	["LeftUpLeg", "LeftLeg"], ["LeftLeg", "LeftFoot"],
	["RightUpLeg", "RightLeg"], ["RightLeg", "RightFoot"],
	["LeftFoot", "LeftToeBase"], ["RightFoot", "RightToeBase"],
]
# ardy 地面真值（Python dump 的输出，手工粘贴）
const TRUTH := {
	0: {
		"LeftArm|LeftForeArm": Vector3(0.295, -0.955, -0.043),
		"LeftForeArm|LeftHand": Vector3(0.119, -0.961, 0.248),
		"RightArm|RightForeArm": Vector3(-0.356, -0.926, -0.126),
		"RightForeArm|RightHand": Vector3(-0.075, -0.964, 0.253),
		"LeftUpLeg|LeftLeg": Vector3(0.072, -0.997, -0.036),
		"LeftLeg|LeftFoot": Vector3(0.049, -0.989, -0.139),
		"RightUpLeg|RightLeg": Vector3(-0.175, -0.985, 0.008),
		"RightLeg|RightFoot": Vector3(-0.095, -0.978, -0.187),
		"LeftFoot|LeftToeBase": Vector3(0.301, -0.313, 0.901),
		"RightFoot|RightToeBase": Vector3(-0.374, -0.316, 0.872),
	},
	30: {
		"LeftArm|LeftForeArm": Vector3(0.329, -0.917, -0.223),
		"LeftForeArm|LeftHand": Vector3(0.131, -0.959, 0.252),
		"RightArm|RightForeArm": Vector3(-0.433, -0.885, -0.172),
		"RightForeArm|RightHand": Vector3(-0.421, -0.595, 0.685),
		"LeftUpLeg|LeftLeg": Vector3(0.119, -0.992, 0.034),
		"LeftLeg|LeftFoot": Vector3(0.075, -0.972, -0.222),
		"RightUpLeg|RightLeg": Vector3(-0.179, -0.981, 0.076),
		"RightLeg|RightFoot": Vector3(-0.069, -0.967, -0.245),
		"LeftFoot|LeftToeBase": Vector3(0.292, -0.335, 0.896),
		"RightFoot|RightToeBase": Vector3(-0.330, -0.317, 0.889),
	},
}


func _process(_delta: float) -> bool:
	var scene = load("res://scene.glb")
	var node = scene.instantiate()
	get_root().add_child(node)
	var sk := _find_skeleton(node)
	var client = ClientScript.new()
	client.setup(sk, null)
	if not client.load_npz_loop(NPZ):
		quit()
		return true

	for f in TRUTH:
		client._playhead = float(f)   # 直接跳帧
		client.process_motion(0.0)
		print("=== frame %d ===" % f)
		for seg in SEGMENTS:
			var gb: int = sk.find_bone(client.BONE_MAP[seg[0]])
			var gc: int = sk.find_bone(client.BONE_MAP[seg[1]])
			var v: Vector3 = (sk.get_bone_global_pose(gc).origin
				- sk.get_bone_global_pose(gb).origin).normalized()
			var key := "%s|%s" % [seg[0], seg[1]]
			var t: Vector3 = TRUTH[f][key]
			var ang := rad_to_deg(acos(clampf(v.dot(t), -1.0, 1.0)))
			var flag := "  <<< 偏差大" if ang > 20.0 else ""
			print("  %-24s godot=(%+.3f,%+.3f,%+.3f) ardy=(%+.3f,%+.3f,%+.3f) 夹角=%5.1f°%s"
				% [key, v.x, v.y, v.z, t.x, t.y, t.z, ang, flag])
	quit()
	return true


func _find_skeleton(n) -> Skeleton3D:
	if n is Skeleton3D:
		return n
	for c in n.get_children():
		var r = _find_skeleton(c)
		if r != null:
			return r
	return null
