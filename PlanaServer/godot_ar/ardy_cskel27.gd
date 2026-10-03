class_name ArdyCskel27
extends RefCounted

## ardy 源骨架 cskel27 的静态数据（教程 E:\ardy\TUTORIAL.md §2/§5.2）：
## 关节名、父索引、T-pose 关节坐标。姿势编辑器（pose_editor.gd）导出 npz 时
## 用它对 global_rot_mats 做前向运动学得到 posed_joints。
##
## 坐标约定（与 npz 一致）：单位米、+Y 上、面朝 +Z、根（Hips）在原点，
## 站立 T-pose 下趾关节 y=-0.954（即根离地 0.954 m）。
## 数值取自 E:\ardy\ardy\assets\skeletons\cskel27\joints.p（torch.save 的 [27,3]），
## 顺序与 ardy_motion_client.SOURCE_NAMES 一致（ardy/skeleton/definitions.py::CoreSkeleton27）。

const NAMES := [
	"Hips", "Spine", "Spine1", "Spine2", "Spine3", "Neck", "Head",
	"RightShoulder", "RightArm", "RightForeArm", "RightHand", "RightHandEnd",
	"RightHandThumb1", "LeftShoulder", "LeftArm", "LeftForeArm", "LeftHand",
	"LeftHandEnd", "LeftHandThumb1", "RightUpLeg", "RightLeg", "RightFoot",
	"RightToeBase", "LeftUpLeg", "LeftLeg", "LeftFoot", "LeftToeBase",
]

const PARENTS := [
	-1, 0, 1, 2, 3, 4, 5,
	4, 7, 8, 9, 10, 10,
	4, 13, 14, 15, 16, 16,
	0, 19, 20, 21,
	0, 23, 24, 25,
]

const JOINTS := [
	Vector3(0.0, 0.0, 0.0),
	Vector3(0.0, 0.0709891, -0.0473261),
	Vector3(0.0, 0.16420332, -0.06376229),
	Vector3(0.0, 0.25849533, -0.07201182),
	Vector3(0.0, 0.35314753, -0.07201192),
	Vector3(0.0, 0.60160955, -0.03651757),
	Vector3(0.0, 0.72977934, -0.01391790),
	Vector3(-0.0319949, 0.52591957, -0.01868729),
	Vector3(-0.1909029, 0.52591952, -0.01868729),
	Vector3(-0.4863389, 0.52591941, -0.01868729),
	Vector3(-0.7189909, 0.52591933, -0.01868729),
	Vector3(-0.7886024, 0.52591931, -0.01868729),
	Vector3(-0.7468355, 0.50735627, 0.02772042),
	Vector3(0.0319949, 0.52591957, -0.01868729),
	Vector3(0.1909029, 0.52591957, -0.01868729),
	Vector3(0.4863389, 0.52591957, -0.01868729),
	Vector3(0.7189909, 0.52591957, -0.01868729),
	Vector3(0.7886024, 0.52591957, -0.01868729),
	Vector3(0.7468355, 0.50735652, 0.02772042),
	Vector3(-0.0949182, -0.0277289, 0.0),
	Vector3(-0.0949182, -0.4398469, 0.0),
	Vector3(-0.0949182, -0.8959379, 0.0),
	Vector3(-0.0949182, -0.95441283, 0.16065827),
	Vector3(0.0949182, -0.0277289, 0.0),
	Vector3(0.0949182, -0.4398469, 0.0),
	Vector3(0.0949182, -0.8959379, 0.0),
	Vector3(0.0949182, -0.95441283, 0.16065827),
]

## 站立 T-pose 的根离地高度（趾/踝链最低点取正）。npz 里站立 root_positions.y 即此值。
const ROOT_Y := 0.9544128252334833
