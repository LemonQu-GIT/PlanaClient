class_name AmbientLightEstimator
extends RefCounted

# 环境溢色估计：从摄像头画面自动找出显著的强彩色区域（被灯光照亮的彩色物体，
# 如绿植、暖色灯罩），结合深度图反投影回世界坐标，生成无阴影溢色点光源列表，
# 交给 OcclusionManager.set_env_lights() 应用到模型着色器。
#
# 流程（按 SAMPLE_INTERVAL 节流）：
#   1. 摄像头帧缩成 GRID_W x GRID_H 小图，过滤低饱和度（白光/灰表面）与过暗/过曝像素；
#   2. 按色相分桶累积（含饱和度 x 亮度加权），桶即"颜色相近的色块"；
#   3. 面积达标的桶按加权强度排序，取前若干个作为溢色源；
#   4. 色块中心（归一化图像坐标）按 STRETCH_KEEP_ASPECT_COVERED 映射到视口像素，
#      用深度图采样得到距离，project_position 反投影回世界坐标；
#   5. 能量 = 平均亮度 x 面积占比，影响半径随色块视角大小增长（越近越大越强）。
#
# 已知取舍：色相分桶会把红/品红在 0° 附近劈成两个桶（单色块可能分裂成两个源）；
# 桶内若混有多个同色相的分离物体，位置取质心。溢色不判断遮挡（与 unshaded 一致，
# 无阴影），远处物体被墙挡住时仍会染色，属可接受的近似。

signal lights_updated(lights: Array)

const SAMPLE_INTERVAL := 0.33       # 分析间隔（秒）
const GRID_W := 64                  # 分析网格分辨率（缩图尺寸）
const GRID_H := 48
const MIN_SATURATION := 0.30        # 低于该饱和度视为白光/灰色表面，忽略
const MIN_VALUE := 0.18             # 过暗像素忽略（照不到光的物体不是有效溢色源）
const MAX_VALUE := 0.98             # 过曝像素忽略
const MIN_AREA := 0.015             # 色块至少占画面的面积比例
const MAX_LIGHTS := 8               # 与着色器 uniform 数组上限一致
const MAX_DISTANCE := 6.0           # 比该距离远的色块忽略（房间尺度）
const HUE_BINS := 24
const DEPTH_SAMPLE_RADIUS := 3
const ENERGY_SCALE := 1.1           # 能量 = 平均亮度 x 面积占比 x 该系数
const RANGE_BASE := 1.0             # 溢色影响半径下限（米）
const RANGE_PER_SIZE := 3.5         # 半径随色块视角大小（sqrt 面积占比）增长的系数

const DepthDataScript := preload("res://depth_data.gd")

var depth: DepthDataScript
var camera: Camera3D
var viewport: SubViewport
var source_image: Image  # 由外部每帧指向最新的摄像头帧（Image 会被重新赋值，不能只在 setup 时传一次）
var _timer := SAMPLE_INTERVAL  # 首帧尽快出结果


func setup(depth_data: DepthDataScript, cam: Camera3D, vp: SubViewport) -> void:
	depth = depth_data
	camera = cam
	viewport = vp


func update(delta: float) -> void:
	_timer += delta
	if _timer < SAMPLE_INTERVAL:
		return
	_timer = 0.0
	_analyze()


func _analyze() -> void:
	var image := source_image
	if image == null or image.is_empty():
		return
	var small := image.duplicate()
	small.resize(GRID_W, GRID_H, Image.INTERPOLATE_BILINEAR)

	# 色相分桶累积：count 为像素数，权重 = 饱和度 x 亮度（越鲜亮贡献越大）
	var count := PackedInt32Array()
	count.resize(HUE_BINS)
	var weight := PackedFloat64Array()
	weight.resize(HUE_BINS)
	var rgb_sum := PackedVector3Array()
	rgb_sum.resize(HUE_BINS)
	var pos_sum := PackedVector2Array()
	pos_sum.resize(HUE_BINS)
	var lit_pixels := 0

	for y in GRID_H:
		for x in GRID_W:
			var c: Color = small.get_pixel(x, y)
			if c.s < MIN_SATURATION or c.v < MIN_VALUE or c.v > MAX_VALUE:
				continue
			lit_pixels += 1
			var bin := int(c.h * float(HUE_BINS)) % HUE_BINS
			var w := c.s * c.v
			count[bin] += 1
			weight[bin] += w
			rgb_sum[bin] += Vector3(c.r, c.g, c.b)
			pos_sum[bin] += Vector2(float(x), float(y))

	if lit_pixels <= 0:
		return

	# 面积达标的桶按加权强度排序
	var candidates := []
	for bin in HUE_BINS:
		var area := float(count[bin]) / float(GRID_W * GRID_H)
		if area < MIN_AREA:
			continue
		candidates.append({"bin": bin, "area": area, "weight": weight[bin]})
	candidates.sort_custom(func(a, b): return a["weight"] > b["weight"])

	var vs := viewport.size
	if vs.x <= 0.0 or vs.y <= 0.0:
		return
	var img_size := Vector2(image.get_width(), image.get_height())
	var lights := []
	for entry in candidates:
		if lights.size() >= MAX_LIGHTS:
			break
		var bin: int = entry["bin"]
		var n := float(count[bin])
		var color3 := rgb_sum[bin] / n
		var center_norm := pos_sum[bin] / n / Vector2(float(GRID_W), float(GRID_H))
		var world := _backproject(center_norm, img_size, vs)
		if world == Vector3.INF:
			continue
		var area: float = entry["area"]
		var avg_v: float = clampf((color3.x + color3.y + color3.z) / 3.0, 0.0, 1.0)
		lights.append({
			"pos": world,
			"color": Color(color3.x, color3.y, color3.z),
			"energy": avg_v * area * ENERGY_SCALE,
			"range": RANGE_BASE + sqrt(area) * RANGE_PER_SIZE,
		})

	# 分析正常但找不到有效溢色源（色块移出画面/超距）时发空列表清掉旧溢色；
	# 仅在分析本身失败（无图像数据、无有效像素）时保留上一次结果，避免单帧抖动开关
	if not lights.is_empty():
		lights_updated.emit(lights)
	elif lit_pixels > 0 and depth.has_data:
		lights_updated.emit([])


# 归一化图像坐标 → 世界坐标：COVERED 显示映射 → 视口像素 → 深度采样 → 反投影
# （换算与 hand_client._landmark_to_world 一致）
func _backproject(n: Vector2, img_size: Vector2, vs: Vector2) -> Vector3:
	if img_size.x <= 0.0 or img_size.y <= 0.0:
		return Vector3.INF
	var scale := maxf(vs.x / img_size.x, vs.y / img_size.y)
	var displayed := img_size * scale
	var screen_px := Vector2(n.x * displayed.x, n.y * displayed.y) + (vs - displayed) * 0.5
	if screen_px.x < 0.0 or screen_px.y < 0.0 or screen_px.x >= vs.x or screen_px.y >= vs.y:
		return Vector3.INF
	var uv := screen_px / vs
	var d: float = depth.sample(uv, DEPTH_SAMPLE_RADIUS, 0.5)
	if not is_finite(d) or d > MAX_DISTANCE:
		return Vector3.INF
	return camera.project_position(screen_px, d)
