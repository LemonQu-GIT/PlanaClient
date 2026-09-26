extends SceneTree

# 验证 receiver.gd 的 FOV 自校准与贴地反投影管线（headless 运行）：
#   godot --headless --path . --script res://_test_fov_grounding.gd
#
# 原理：虚拟相机摆到已知位姿，取地面上的已知点 P：
#   1. unproject(P) 得到画布像素（模拟 _apply_depth_grounding 的探针）；
#   2. 该像素在真实相机（fx=1350 的内参几何）下看到的深度图值 = 真实射线与地面
#      交点的 z 深度（模拟 LiDAR 深度图，与相机图像同 FOV）；
#   3. project_position(像素, d) 反投影 —— FOV 校准正确时应精确落回地面（y≈0）。
# 60° 写死 FOV 与真实 ≈71° 不一致时，反投影高度显著偏离，复现“俯视贴地/平视陷地”。

const ReceiverScript := preload("res://receiver.gd")

const FX := 1350.0             # 原始 capturedImage 焦距（像素），14 Pro 及之后主摄量级
const RAW_W := 1920.0
const RAW_H := 1440.0
const VFOV_REAL := 2.0 * atan(RAW_W * 0.5 / FX)             # 竖屏垂直 FOV（弧度）
const HFOV_IMG := 2.0 * atan((RAW_H * 1280.0 / 1920.0) * 0.5 / (FX * 1280.0 / 1920.0))  # 竖屏水平 FOV
const VS := Vector2(720, 1280)

var failures := 0


func _initialize() -> void:
	_run()

func _run() -> void:
	await process_frame  # 等待 root 就绪，节点 add_child 后才算进入场景树
	_test_fov_math()
	_test_grounding_roundtrip()
	_test_grounding_clamp()
	if failures == 0:
		print("ALL TESTS PASSED")
	else:
		print("%d TEST(S) FAILED" % failures)
	quit(1 if failures > 0 else 0)


func _check(label: String, ok: bool, detail: String) -> void:
	print("%s %s (%s)" % ["OK  " if ok else "FAIL", label, detail])
	if not ok:
		failures += 1


func _test_fov_math() -> void:
	var got := ReceiverScript.compute_vertical_fov(FX, RAW_W)
	_check("fov(fx=1350,1920)", absf(got - rad_to_deg(VFOV_REAL)) < 0.01, "%.2f° 期望 %.2f°" % [got, rad_to_deg(VFOV_REAL)])
	# 12 Pro 量级 fx≈1663 → 恰好 ≈60°，解释了当年 60° 的来源
	var got2 := ReceiverScript.compute_vertical_fov(1663.9, 1920.0)
	_check("fov(fx=1663.9,1920)", absf(got2 - 60.0) < 0.2, "%.2f°" % got2)
	_check("fov(0) 无效值", ReceiverScript.compute_vertical_fov(0.0, 1920.0) == 0.0, "返回 0")
	_check("fov(raw=0) 无效值", ReceiverScript.compute_vertical_fov(1350.0, 0.0) == 0.0, "返回 0")


func _make_camera(pos: Vector3, pitch_down_deg: float, fov_deg: float) -> Camera3D:
	var cam := Camera3D.new()
	root.add_child(cam)
	cam.position = pos
	cam.rotation_degrees.x = -pitch_down_deg
	cam.fov = fov_deg
	return cam


# 真实相机（LiDAR）在画布像素 uv 处的深度图值：真实射线与地面 y=0 交点的 z 深度。
# 深度图与相机图像同 FOV（Apple sceneDepth 对齐 capturedImage），fx 换算的
# 竖屏 FOV/VFOV_REAL 与水平 FOV/HFOV_IMG 描述真实视场。
func _real_floor_depth(cam: Camera3D, uv: Vector2, dbg := false) -> float:
	var iu := 0.75 * uv.x + 0.125  # cover 裁剪补偿（与 DepthData.transform_uv 等价）
	var iv := uv.y
	var dir_cam := Vector3(
		(2.0 * iu - 1.0) * tan(HFOV_IMG * 0.5),
		-(2.0 * iv - 1.0) * tan(VFOV_REAL * 0.5),
		-1.0).normalized()
	var b := cam.global_transform.basis
	var dir_world := (b * dir_cam).normalized()
	if dbg:
		print("  dbg uv=", uv, " iu=", iu, " iv=", iv, " VFOV_REAL=", VFOV_REAL,
			" HFOV_IMG=", HFOV_IMG, " dir_cam=", dir_cam, " dir_world=", dir_world)
	if dir_world.y >= -0.0001:
		return INF  # 射线不落地
	var t := -cam.global_position.y / dir_world.y
	return t * dir_world.dot(-b.z)  # z 深度（相机平面法向分量）


# 完整复刻 _apply_depth_grounding 的单帧计算（钳制采样 + project_position）
func _grounding_target(cam: Camera3D, probe: Vector3, dbg := false) -> float:
	var screen_px := cam.unproject_position(probe)
	var clamped := Vector2(
		clampf(screen_px.x, 0.0, VS.x - 1.0),
		clampf(screen_px.y, 0.0, VS.y - 1.0))
	var d := _real_floor_depth(cam, clamped / VS, dbg)
	if dbg:
		print("  dbg px=", screen_px, " clamped=", clamped, " d=", d)
	if not is_finite(d):
		return NAN
	return cam.project_position(clamped, d).y


func _test_grounding_roundtrip() -> void:
	# 桌面尺度：相机高 0.45m 俯视 45°，模型脚底在地面 1.5m 外（Python 仿真同款场景）
	var probe := Vector3(0.0, 0.0, -1.5)
	var cam_ok := _make_camera(Vector3(0, 0.45, 0), 45.0, ReceiverScript.compute_vertical_fov(FX, RAW_W))
	var y_ok := _grounding_target(cam_ok, probe)
	_check("校准 FOV 反投影落回地面", absf(y_ok) < 0.005, "y=%.4fm (fov=%.1f°)" % [y_ok, cam_ok.fov])

	var cam_60 := _make_camera(Vector3(0, 0.45, 0), 45.0, 60.0)
	var y_60 := _grounding_target(cam_60, probe)
	_check("60° FOV 反投影显著偏离", absf(y_60) > 0.05, "y=%.4fm（复现 bug：沉/浮数厘米~十几厘米）" % y_60)
	cam_ok.free()
	cam_60.free()


func _test_grounding_clamp() -> void:
	# 手持平视：相机高 1.4m，脚底探针视角 49° > 半 FOV 35.4°，必然出视口；
	# 钳制后沿底边射线采样地面，反投影高度应仍是地面高度（旧代码在此直接冻结）
	var probe := Vector3(0.0, 0.0, -1.2)
	var cam := _make_camera(Vector3(0, 1.4, 0), 0.0, ReceiverScript.compute_vertical_fov(FX, RAW_W))
	var outside := cam.unproject_position(probe).y > VS.y
	_check("探针确在视口外", outside, "screen_y=%.0f" % cam.unproject_position(probe).y)
	var y := _grounding_target(cam, probe)
	_check("钳制采样仍得到地面高度", absf(y) < 0.005, "y=%.4fm" % y)
	cam.free()
