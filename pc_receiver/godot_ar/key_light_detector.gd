class_name KeyLightDetector
extends RefCounted

# 关键光源检测（投影阴影主光）：从摄像头画面找出很亮的区域（灯、窗户、显示器、太阳），
# 结合深度图反投影回世界坐标，生成点光源列表交给 OcclusionManager.set_key_lights()，
# 作为模型投影阴影（cast_shadow_controller.gd）的光源。
#
# 带位置记忆：同一光源跨帧按世界距离匹配并指数平滑，短暂丢失（被手挡住、移出画面、
# 自动曝光变暗）时能量缓慢衰减、长时间不消失，避免阴影跟着检测抖动闪烁/瞬移。
#
# 流程（按 SAMPLE_INTERVAL 节流）：
#   1. 帧缩成 GRID_W x GRID_H 小图，亮度 >= MIN_LUMA 且饱和度不过高的像素记为亮斑；
#   2. 亮斑做 4 邻接连通域聚类，滤掉过小斑块；
#   3. 斑块按 亮度 x sqrt(面积) 排序取前 MAX_LIGHTS 个；
#   4. 质心（归一化图像坐标）按 STRETCH_KEEP_ASPECT_COVERED 映射到视口像素，
#      用深度图采样得到距离，project_position 反投影回世界坐标；
#   5. 与记忆列表按距离匹配合并/新增，未命中的旧光源 TTL 衰减后移除。
#
# 已知取舍：与溢色估计一样不判断遮挡（灯被墙挡住时仍发光）；深度缺失的亮斑
# （如窗外天空超出 LiDAR 量程）直接跳过，不生成光源。

signal lights_updated(lights: Array)

const SAMPLE_INTERVAL := 0.4        # 分析间隔（秒）
const GRID_W := 64                  # 分析网格分辨率（缩图尺寸，竖屏 2:3）
const GRID_H := 96
const MIN_LUMA := 0.72              # 亮度下限：低于该值不视作光源
const MAX_SATURATION := 0.55        # 饱和度上限：灯/太阳多为白亮，彩色 LED 放宽到该值
const MIN_BLOB_AREA := 0.002        # 斑块至少占画面的面积比例（约 12 个格子，滤掉高光噪点）
const MAX_LIGHTS := 8               # 与着色器 uniform 数组上限一致
const MAX_DISTANCE := 8.0           # 比该距离远的亮斑忽略（LiDAR 有效量程约 5m）
const DEPTH_SAMPLE_RADIUS := 3
const ENERGY_SCALE := 1.5           # 能量总系数
const RANGE_BASE := 2.2             # 影响半径下限（米）
const RANGE_PER_SIZE := 6.0         # 半径随斑块视角大小（sqrt 面积占比）增长的系数
const MATCH_DIST := 0.7             # 记忆匹配距离（米）：新探测与旧光源近于此距离视为同一灯
const POS_SMOOTH := 0.4             # 命中后位置/颜色向新探测趋近的比例
const POSITION_MERGE_DIST := 1.5    # 新亮斑与某旧光源近于此距离（略超匹配距离）时视为同一盏灯
                                    # 的质心跳变（深度误读/曝光变化）：并入旧条目而非新增，
                                    # 防止重复条目在旧条目过期后让阴影光源瞬移
const TTL_MAX := 24.0               # 未被重新探测到的存活时间（秒）：拉长让灯短暂丢失
                                    # （被挡/曝光变化/移出画面）后阴影仍在原位缓慢变淡
const TTL_ENERGY_DECAY := 0.92      # 每个分析间隔未命中时的能量衰减系数（越接近 1 衰减越慢）
const ENERGY_ATTACK := 0.5          # 新光源能量初始比例（随后命中平滑趋近全量，避免突然爆亮）
const ENERGY_HIT_SMOOTH := 0.35     # 命中时能量向新探测平滑趋近的比例（重新检测到时阴影渐浓）

const DepthDataScript := preload("res://depth_data.gd")

var depth: DepthDataScript
var camera: Camera3D
var viewport: SubViewport
var source_image: Image  # 由外部每帧指向最新的摄像头帧（Image 会被重新赋值，不能只在 setup 时传一次）
var _timer := SAMPLE_INTERVAL  # 首帧尽快出结果
var _remembered: Array = []    # 每项 {"pos","color","energy","range","ttl"}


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

	# 亮斑掩码 + 4 邻接连通域聚类
	var luma := PackedFloat32Array()
	luma.resize(GRID_W * GRID_H)
	var mask := PackedByteArray()
	mask.resize(GRID_W * GRID_H)
	for y in GRID_H:
		for x in GRID_W:
			var c: Color = small.get_pixel(x, y)
			var i := y * GRID_W + x
			luma[i] = 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b
			if luma[i] >= MIN_LUMA and c.s <= MAX_SATURATION:
				mask[i] = 1

	var visited := PackedByteArray()
	visited.resize(GRID_W * GRID_H)
	var detections := []
	var vs := viewport.size
	var img_size := Vector2(image.get_width(), image.get_height())
	for start in GRID_W * GRID_H:
		if mask[start] == 0 or visited[start] == 1:
			continue
		# 洪水填充收集一个斑块
		var queue := [start]
		visited[start] = 1
		var cells := PackedInt32Array()
		while not queue.is_empty():
			var cur: int = queue.pop_back()
			cells.append(cur)
			var cx := cur % GRID_W
			var cy := cur / GRID_W
			for n in _neighbors(cx, cy):
				if mask[n] == 1 and visited[n] == 0:
					visited[n] = 1
					queue.append(n)
		var area := float(cells.size()) / float(GRID_W * GRID_H)
		if area < MIN_BLOB_AREA:
			continue
		# 亮度加权质心与平均颜色
		var wsum := 0.0
		var pos_sum := Vector2.ZERO
		var rgb_sum := Vector3.ZERO
		for i in cells:
			var c: Color = small.get_pixel(i % GRID_W, i / GRID_W)
			var w := luma[i]
			wsum += w
			pos_sum += Vector2(float(i % GRID_W), float(i / GRID_W)) * w
			rgb_sum += Vector3(c.r, c.g, c.b) * w
		var center_norm := pos_sum / wsum / Vector2(float(GRID_W), float(GRID_H))
		var world := _backproject(center_norm, img_size, vs)
		if world == Vector3.INF:
			continue
		var avg_luma := wsum / float(cells.size())
		var color3 := rgb_sum / wsum
		# 能量：超出阈值的亮度比例决定主强度，斑块越大越亮加成越高
		var strength := clampf((avg_luma - MIN_LUMA) / (1.0 - MIN_LUMA), 0.0, 1.0)
		var size_boost := clampf(sqrt(area) * 4.0, 0.4, 1.2)
		detections.append({
			"pos": world,
			"color": Color(color3.x, color3.y, color3.z),
			"energy": (0.6 + 0.8 * strength) * size_boost * ENERGY_SCALE,
			"range": RANGE_BASE + sqrt(area) * RANGE_PER_SIZE,
			"score": avg_luma * sqrt(area),
		})

	# 按 亮度 x sqrt(面积) 取前 MAX_LIGHTS 个参与匹配
	detections.sort_custom(func(a, b): return a["score"] > b["score"])
	detections = detections.slice(0, MAX_LIGHTS)
	_merge(detections)
	_emit()


func _neighbors(cx: int, cy: int) -> Array:
	var out := []
	if cx > 0:
		out.append(cy * GRID_W + cx - 1)
	if cx < GRID_W - 1:
		out.append(cy * GRID_W + cx + 1)
	if cy > 0:
		out.append((cy - 1) * GRID_W + cx)
	if cy < GRID_H - 1:
		out.append((cy + 1) * GRID_W + cx)
	return out


# 记忆合并：探测命中记忆则平滑位置/颜色并刷新 TTL，未命中新增，旧光源 TTL 衰减
func _merge(detections: Array) -> void:
	var matched := {}
	for det in detections:
		var best := -1
		var best_d := MATCH_DIST
		for i in _remembered.size():
			if matched.has(i):
				continue
			var d: float = (_remembered[i]["pos"] as Vector3).distance_to(det["pos"])
			if d < best_d:
				best_d = d
				best = i
		if best >= 0:
			var r: Dictionary = _remembered[best]
			r["pos"] = (r["pos"] as Vector3).lerp(det["pos"], POS_SMOOTH)
			r["color"] = (r["color"] as Color).lerp(det["color"], POS_SMOOTH)
			r["energy"] = lerpf(float(r["energy"]), float(det["energy"]), ENERGY_HIT_SMOOTH)
			r["range"] = det["range"]
			r["ttl"] = TTL_MAX
			matched[best] = true
		elif _remembered.size() < MAX_LIGHTS:
			# 附近有旧光源时并入而非新增：质心跳变（深度误读/曝光变化）常略超匹配
			# 距离，若新增会形成重复条目，旧条目过期后阴影光源就会瞬移
			var near := -1
			var near_d := POSITION_MERGE_DIST
			for i in _remembered.size():
				if matched.has(i):
					continue
				var d: float = (_remembered[i]["pos"] as Vector3).distance_to(det["pos"])
				if d < near_d:
					near_d = d
					near = i
			if near >= 0:
				var r2: Dictionary = _remembered[near]
				r2["pos"] = (r2["pos"] as Vector3).lerp(det["pos"], POS_SMOOTH * 0.5)
				r2["energy"] = lerpf(float(r2["energy"]), float(det["energy"]), ENERGY_HIT_SMOOTH)
				r2["range"] = det["range"]
				r2["ttl"] = TTL_MAX
				matched[near] = true
			else:
				det["energy"] = float(det["energy"]) * ENERGY_ATTACK
				det["ttl"] = TTL_MAX
				det.erase("score")
				_remembered.append(det)
				# 新条目本轮已被探测到，标记 matched 防止末尾衰减循环立刻打折
				matched[_remembered.size() - 1] = true
	for i in range(_remembered.size() - 1, -1, -1):
		if not matched.has(i):
			var r: Dictionary = _remembered[i]
			r["ttl"] = float(r["ttl"]) - SAMPLE_INTERVAL
			if float(r["ttl"]) <= 0.0:
				_remembered.remove_at(i)
			else:
				r["energy"] = float(r["energy"]) * TTL_ENERGY_DECAY


func _emit() -> void:
	var lights := []
	for r in _remembered:
		lights.append({
			"pos": r["pos"],
			"color": r["color"],
			"energy": r["energy"],
			"range": r["range"],
		})
	lights_updated.emit(lights)


# 归一化图像坐标 → 世界坐标：COVERED 显示映射 → 视口像素 → 深度采样 → 反投影
# （换算与 ambient_light_estimator._backproject / hand_client._landmark_to_world 一致）
func _backproject(n: Vector2, img_size: Vector2, vs: Vector2) -> Vector3:
	if img_size.x <= 0.0 or img_size.y <= 0.0 or vs.x <= 0.0 or vs.y <= 0.0:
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
