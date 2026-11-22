class_name ModelProfiles
extends RefCounted
## 按角色的模型参数表：骨骼映射、布料任务、动作重定向、外观配置。
##
## AR 侧所有"针对某个模型写死的常量"集中到这里（2026-11-21 起支持多模型：
## 普拉娜 scene.glb + 阿罗娜 arona.glb）。receiver 按激活模型各建一套子系统，
## 把对应 profile 注入 MMDBoneAPI / CharacterController / ArdyMotionClient /
## ModelStage / 布料任务。profile 缺省 = 普拉娜现值（与旧常量一致，零回归）。
##
## 阿罗娜骨架是英文游戏骨架（Hips/Spine/Chest/Upper Chest/Neck/Head、
## Left arm/Left knee、SkirtB00…），与普拉娜的 Rigify+日文 MMD 名零重叠；
## 无任何面部形态键（表情/口型不可用，眨眼走眼睑骨摆动）；
## 模型面朝 +Z（Head/Eye 骨 local +Z → 世界 +Z，已实测）。
## 裙子已由 split_skirt.py 从 Body 网格拆成独立网格 "Arona Skirt"。

const PLANAR_ID := "plana"
const ARONA_ID := "arona"

const PROFILES := {
	PLANAR_ID: {
		"scene_path": "res://scene.glb",
		"target_height": 1.38,
		"ground_offset": 0.0,
		# ---- 骨骼语义映射（mmd_bone_api）----
		"bone_aliases": {
			"spine": "DEF-spine",
			"spine.001": "DEF-spine.001",
			"spine.002": "DEF-spine.002",
			"spine.003": "DEF-spine.003",
			"upper_arm.L": "DEF-upper_arm.L",
			"upper_arm.R": "DEF-upper_arm.R",
			"forearm.L": "DEF-forearm.L",
			"forearm.R": "DEF-forearm.R",
			"hand.L": "DEF-hand.L",
			"hand.R": "DEF-hand.R",
			"shoulder.L": "DEF-shoulder.L",
			"shoulder.R": "DEF-shoulder.R",
			"thigh.L": "DEF-thigh.L",
			"thigh.R": "DEF-thigh.R",
			"shin.L": "DEF-shin.L",
			"shin.R": "DEF-shin.R",
			"foot.L": "DEF-foot.L",
			"foot.R": "DEF-foot.R",
			"toe.L": "DEF-toe.L",
			"toe.R": "DEF-toe.R",
		},
		"head_bone": "MCH-ROT-neck",
		"head_sync_bones": ["ORG-spine.004", "DEF-spine.004",
			"ORG-spine.005", "DEF-spine.005", "MCH-ROT-head"],
		"head_forward_axis": Vector3(0, -1, 0),
		"body_ref_bone": "spine.002",
		"body_ref_fallback": ["spine.003", "spine"],
		"eye_bones": {"L": "MCH-eye.L", "R": "MCH-eye.R"},
		"eye_rest_forward": Vector3(0, 0, 1),
		# 眼睑弧链（显式段表，替代旧的 base+后缀展开）
		"lid_upper_bones": {
			"L": ["DEF-lid.T.L", "DEF-lid.T.L.001", "DEF-lid.T.L.002", "DEF-lid.T.L.003"],
			"R": ["DEF-lid.T.R", "DEF-lid.T.R.001", "DEF-lid.T.R.002", "DEF-lid.T.R.003"],
		},
		"lid_lower_bones": {
			"L": ["DEF-lid.B.L", "DEF-lid.B.L.001", "DEF-lid.B.L.002", "DEF-lid.B.L.003"],
			"R": ["DEF-lid.B.R", "DEF-lid.B.R.001", "DEF-lid.B.R.002", "DEF-lid.B.R.003"],
		},
		# ---- 呼吸 ----
		"breathe_spine_bones": ["spine.001", "spine.002", "spine.003"],
		"breathe_fk_spine_bones": ["spine_fk.002", "spine_fk.003"],
		"breathe_rise_bones": ["spine.002", "spine_fk.002"],
		"breathe_shoulder_bones": ["ORG-shoulder.L", "ORG-shoulder.R"],
		# ---- 摸头/戳戳锚点（character_controller）----
		"pet_eye_bones": {"L": "MCH-eye.L", "R": "MCH-eye.R"},
		"pet_head_bone": "head",
		"pet_neck_bone": "DEF-spine.003",
		# ---- 表情形态键 ----
		"blink_shape": "まばたき",
		"pet_shape": "笑い",
		# ---- SOMA/npz 动作重定向（ardy_motion_client）----
		"soma_map": {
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
		},
		"soma_tpose_segs": [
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
		],
		"leg_ik_bones": {
			"L": {"thigh": "DEF-thigh.L", "shin": "DEF-shin.L", "foot": "DEF-foot.L"},
			"R": {"thigh": "DEF-thigh.R", "shin": "DEF-shin.R", "foot": "DEF-foot.R"},
		},
		"rest_pelvis_bone": "ORG-spine",
		# 头部限位基准骨（Neck1 主目标 / Head 主目标）
		"motion_chest_bone": "DEF-spine.003",
		"motion_head_probe_bone": "DEF-spine.005",
		# ---- 布料（receiver 逐任务实例化 skirt_cloth）----
		# surface（默认 0）：被模拟表面，其余表面全变跟随面。acc shirt 必须 1——
		# 其 surf0 是 18 顶点制服结下衬补丁，领结+飘带在 surf1（2026-10-05 重导出后如此）。
		# Jacket rps 2.4：回位目标是蒙皮 LBS，弹簧要压住重力把外套保持在"披在腿上"
		# 的蒙皮形态附近——坐姿（腿前伸）下弱弹簧会让前摆面板被腿扫到身后、垂在
		# 大腿后侧，腿整段外露（真机/导出实测）。配合 play_npz/stop_npz 的
		# reseat_to_rest_targets（起播按新姿势重垂）。长发（Hair）已退回弹簧骨模拟
		# （布料版抽稀后乱且卡），由 spring_bones 脊柱碰撞球防穿模。
		"cloth_tasks": [
			{"mesh": "skirt", "damping": 0.8, "constraint_iterations": 5, "structural_stiffness": 0.9, "bending_stiffness": 0.7, "gravity": 9.8, "rest_position_strength": 0.08, "rest_position_damping": 0.35},
			{"mesh": "Jacket", "damping": 0.86, "constraint_iterations": 5, "structural_stiffness": 0.8, "bending_stiffness": 0.7, "gravity": 3.0, "pin_edge": "top", "pin_y_margin": 0.4, "rest_position_strength": 2.4, "rest_position_damping": 0.35, "simulation_interval": 0.033},
			# acc hair（头部蝴蝶结+缎带）：rest_position_strength 1.2——缎带系在
			# 头发上几乎随头刚体运动；0.5 时头部快转（剧情/导出相机绕模型走）
			# 自由端被甩起后要 1-2s 才被弱弹簧拉回，肉眼即「缎带尾端反复卷曲」
			{"mesh": "acc hair", "damping": 0.9, "constraint_iterations": 5, "structural_stiffness": 1.0, "bending_stiffness": 1.0, "gravity": 0.0, "pin_region": {"min": Vector3(-0.13, 1.25, -0.10), "max": Vector3(-0.025, 1.38, 0.10)}, "rest_position_strength": 1.2, "rest_position_damping": 0.35, "simulation_interval": 0.033},
			{"mesh": "acc shirt", "surface": 1, "damping": 0.9, "constraint_iterations": 5, "structural_stiffness": 1.0, "bending_stiffness": 1.0, "gravity": 0.0, "nonstretch_iterations": 12, "pin_edge": "top", "pin_y_margin": 0.10, "rest_position_strength": 0.5, "rest_position_damping": 0.35, "simulation_interval": 0.033, "body_collide_enabled": false},
		],
		# 身体碰撞缺省：空 = skirt_cloth.gd 的 DEFAULT_BODY_CAPSULES（本模型 Rigify 腿）
		"body_capsules": [],
		"body_collider_bone": "hips",
		"body_collider_radius": 0.16,
		# ---- 弹簧骨（後ろ髪/前髪/横髪链；空 = 禁用）----
		"spring_config": {
			"stiffness": 0.3,
			"damping": 0.78,
			"gravity": 1.0,
			"inertia": 1.0,
			"wind_enabled": true,
			"wind_strength": 0.2,
			"wind_gust": 0.7,
			"wind_speed": 0.2,
			"excluded_chain_bases": ["スカート", "ロングコート", "スカーフ"],
		},
		# ---- 外观/杂项 ----
		"junk_meshes": ["Plana's Umbrella_mesh"],
		"halo_mesh_name": "Halo",
		"halo_glow_color": Color(1.0, 0.25, 0.8),
		"dialog_head_bones": ["DEF-head", "head", "ヘッド"],
		"toon_ramp_overrides": {},
		"expression_catalog_id": PLANAR_ID,
	},

	ARONA_ID: {
		"scene_path": "res://arona.glb",
		"target_height": 1.38,
		"ground_offset": 0.0,
		"bone_aliases": {},   # 英文原名可直接查找
		"head_bone": "Head",
		"head_sync_bones": ["Neck"],
		"head_forward_axis": Vector3(0, 0, 1),   # Head 骨 local +Z = 脸朝向（实测）
		"body_ref_bone": "Chest",
		"body_ref_fallback": ["Upper Chest", "Spine"],
		"eye_bones": {"L": "Eye_L", "R": "Eye_R"},
		"eye_rest_forward": Vector3(0, 0, 1),    # Eye 骨 local +Z = 瞳孔朝向（实测）
		"lid_upper_bones": {
			"L": ["EyeLU1", "EyeLU2", "EyeLU3"],
			"R": ["EyeRU1", "EyeRU2", "EyeRU3"],
		},
		"lid_lower_bones": {
			"L": ["EyeLD1", "EyeLD2", "EyeLD3"],
			"R": ["EyeRD1", "EyeRD2", "EyeRD3"],
		},
		"breathe_spine_bones": ["Spine", "Chest", "Upper Chest"],
		"breathe_fk_spine_bones": [],
		"breathe_rise_bones": ["Chest"],
		"breathe_shoulder_bones": ["Left shoulder", "Right shoulder"],
		"pet_eye_bones": {"L": "Eye_L", "R": "Eye_R"},
		"pet_head_bone": "Head",
		"pet_neck_bone": "Neck",
		"blink_shape": "",    # 无形态键：眨眼走眼睑骨摆动 fallback
		"pet_shape": "",      # 无形态键：摸头反馈走眼睑"眯眼"
		"soma_map": {
			"Hips": ["Hips"],
			"Spine1": ["Spine"],
			"Spine2": ["Chest"],
			"Chest": ["Upper Chest"],
			"Neck1": ["Neck"],
			"Neck2": [],   # 单段颈：无对应骨，增量由 Neck1/Head 覆盖
			"Head": ["Head"],
			"LeftShoulder": ["Left shoulder"], "RightShoulder": ["Right shoulder"],
			"LeftArm": ["Left arm"], "RightArm": ["Right arm"],
			"LeftForeArm": ["Left elbow"], "RightForeArm": ["Right elbow"],
			"LeftHand": ["Left wrist"], "RightHand": ["Right wrist"],
			"LeftLeg": ["Left leg"], "RightLeg": ["Right leg"],
			"LeftShin": ["Left knee"], "RightShin": ["Right knee"],
			"LeftFoot": ["Left ankle"], "RightFoot": ["Right ankle"],
			"LeftToeBase": ["Left toe"], "RightToeBase": ["Right toe"],
		},
		# 段方向 = somaskel77 标准 T-pose（state/soma77_tpose.json，与普拉娜表同源；
		# Neck2 塌缩进 Neck → 取 Neck1→Head 合并段方向）
		"soma_tpose_segs": [
			["Spine", "Chest", Vector3(0.0, 1.000, -0.004)],
			["Chest", "Upper Chest", Vector3(0.0, 0.994, -0.107)],
			["Upper Chest", "Neck", Vector3(-0.007, 1.000, -0.021)],
			["Neck", "Head", Vector3(0.0, 0.956, 0.294)],
			["Left shoulder", "Left arm", Vector3(0.938, 0.0, -0.346)],
			["Left arm", "Left elbow", Vector3(1.000, 0.0, 0.0)],
			["Left elbow", "Left wrist", Vector3(1.000, 0.0, 0.0)],
			["Left leg", "Left knee", Vector3(0.0, -1.000, -0.019)],
			["Left knee", "Left ankle", Vector3(0.0, -0.997, -0.082)],
			["Left ankle", "Left toe", Vector3(0.0, -0.357, 0.934)],
			["Right shoulder", "Right arm", Vector3(-0.938, 0.0, -0.346)],
			["Right arm", "Right elbow", Vector3(-1.000, 0.0, 0.0)],
			["Right elbow", "Right wrist", Vector3(-1.000, 0.0, 0.0)],
			["Right leg", "Right knee", Vector3(0.0, -1.000, -0.019)],
			["Right knee", "Right ankle", Vector3(0.0, -0.997, -0.082)],
			["Right ankle", "Right toe", Vector3(0.0, -0.357, 0.934)],
		],
		"leg_ik_bones": {
			"L": {"thigh": "Left leg", "shin": "Left knee", "foot": "Left ankle"},
			"R": {"thigh": "Right leg", "shin": "Right knee", "foot": "Right ankle"},
		},
		"rest_pelvis_bone": "Hips",
		"motion_chest_bone": "Neck",
		"motion_head_probe_bone": "Head",
		# 头发（3899 顶点整张头发）：顶部钉住跟随 Head，重力 0 + 蒙皮回位弹簧。
		# 裙子（split_skirt.py 拆出，1578 顶点，Y 0.638-0.903）：顶部腰圈钉 +
		# 腿部胶囊防穿模（骨架原生单位，Q 版腿比普拉娜细，真机再调半径）。
		# 两个任务都显式给 body_capsules/body_collider（skirt_cloth 的缺省值是
		# 普拉娜 DEF-* 骨，阿罗娜骨架不存在）。
		"cloth_tasks": [
			{"mesh": "Arona Hair", "damping": 0.9, "constraint_iterations": 5, "structural_stiffness": 1.0, "bending_stiffness": 1.0, "gravity": 0.0, "pin_region": {"min": Vector3(-0.16, 1.32, -0.20), "max": Vector3(0.16, 1.50, 0.14)}, "rest_position_strength": 0.5, "rest_position_damping": 0.35, "simulation_interval": 0.033, "body_capsules": [
				{"a": "Left leg", "b": "Left knee", "radius": 0.055},
				{"a": "Left knee", "b": "Left ankle", "radius": 0.048},
				{"a": "Left ankle", "b": "Left toe", "radius": 0.038},
				{"a": "Right leg", "b": "Right knee", "radius": 0.055},
				{"a": "Right knee", "b": "Right ankle", "radius": 0.048},
				{"a": "Right ankle", "b": "Right toe", "radius": 0.038},
			], "body_collider_bone": "Hips", "body_collider_radius": 0.10},
			{"mesh": "Arona Skirt", "damping": 0.8, "constraint_iterations": 5, "structural_stiffness": 0.9, "bending_stiffness": 0.7, "gravity": 9.8, "pin_edge": "top", "pin_y_margin": 0.05, "rest_position_strength": 0.08, "rest_position_damping": 0.35, "body_capsules": [
				{"a": "Left leg", "b": "Left knee", "radius": 0.055},
				{"a": "Left knee", "b": "Left ankle", "radius": 0.048},
				{"a": "Left ankle", "b": "Left toe", "radius": 0.038},
				{"a": "Right leg", "b": "Right knee", "radius": 0.055},
				{"a": "Right knee", "b": "Right ankle", "radius": 0.048},
				{"a": "Right ankle", "b": "Right toe", "radius": 0.038},
			], "body_collider_bone": "Hips", "body_collider_radius": 0.10},
		],
		"body_capsules": [],
		"body_collider_bone": "Hips",
		"body_collider_radius": 0.10,
		# 无头发/裙子弹簧链（英文名不匹配正则，头发走布料）→ 禁用
		"spring_config": {},
		"junk_meshes": [],
		"halo_mesh_name": "Arona Halo",
		"halo_glow_color": Color(0.35, 0.62, 1.0),
		"dialog_head_bones": ["Head"],
		# Body 材质（皮肤+衣服一体）按衣服为主用制服 ramp；其余走名称启发式
		"toon_ramp_overrides": {"arona body": "uniform"},
		"expression_catalog_id": "",   # 无形态键：表情目录为空
	},
}


## 取 profile（未知 id 回退普拉娜，保持旧行为）。
static func get_profile(id: String) -> Dictionary:
	if PROFILES.has(id):
		return PROFILES[id]
	push_warning("ModelProfiles: 未知模型 id '%s'，回退 plana" % id)
	return PROFILES[PLANAR_ID]


## 解析激活列表（命令行/配置传入 "plana,arona"）。空 = 仅普拉娜。
static func parse_model_list(raw: String) -> PackedStringArray:
	var out := PackedStringArray()
	for part in raw.split(",", false):
		var id := part.strip_edges()
		if id != "" and not out.has(id) and PROFILES.has(id):
			out.append(id)
	if out.is_empty():
		out.append(PLANAR_ID)
	return out
