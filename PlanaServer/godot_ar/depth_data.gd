class_name DepthData
extends RefCounted

# 深度图状态与采样：解码传感器帧里的深度数据，并提供屏幕 UV → 深度值 的采样。

const DEPTH_MIN_METERS := 0.05       # 有效深度下限（米），过滤掉噪声/零值
const DEPTH_SAMPLE_RADIUS := 2       # 深度采样邻域半径（像素）
const DEPTH_GROUND_PERCENTILE := 0.7 # 取偏远处的分位数，抗前面物体的遮挡
const DEPTH_UV_ROTATION := 1         # 深度图相对屏幕的 90° 步进旋转（0~3），补偿传感器方向差异
# 深度图相对屏幕在中心处的缩放：ARKit sceneDepth 深度图与相机图像同 FOV 对齐，而
# 720x1280 画布以 COVERED 显示 960x1280 相机图（水平只见到 75%），旋转后该裁剪恰好
# 表现为 y 轴 0.75 的中心缩放。画布或相机图比例改变时需按 画布宽高比/图像宽高比 重算。
const DEPTH_UV_SCALE := Vector2(1, 0.75)

var width := 0
var height := 0
var map := PackedFloat32Array()
var has_data := false
# 深度图→屏幕的方向/裁剪补偿（实例可覆盖）：默认值按"9:16 画布 + 3:4 相机图"
# 标定；导出画布与图像同分辨率（3:4）时裁剪消失，须按画布/图像几何重算
# （公式：s=max(画宽/图宽,画高/图高)，scale=(画高/(图高·s), 画宽/(图宽·s))）
var uv_rotation := DEPTH_UV_ROTATION
var uv_scale := DEPTH_UV_SCALE


func update_from_bytes(data: PackedByteArray, w: int, h: int, encoding: String) -> void:
	map = decode(data, w, h, encoding)
	width = w
	height = h
	has_data = map.size() >= w * h


# 深度解码：兼容三种编码
#   "float32-meters"  旧版 iPhone 直接发原始 float32（196KB/帧）
#   "float16"         新版 iPhone 发半精度位模式（98KB/帧），0.1~10m 值域内误差 <1mm（LiDAR 本身噪声 ±5mm）
#   "float16-zlib"    中继服务器转发前再用 zlib 压一道（~68KB/帧）
func decode(data: PackedByteArray, w: int, h: int, encoding: String) -> PackedFloat32Array:
	var count := w * h
	if encoding == "float32-meters":
		var floats := data.to_float32_array()
		if floats.size() > count:
			floats = floats.slice(0, count)
		return floats
	var raw := data
	if encoding == "float16-zlib":
		# Godot 的 COMPRESSION_DEFLATE 即 zlib 封装格式（RFC1950），与 Python zlib.compress 默认参数互通
		raw = data.decompress(count * 2, FileAccess.COMPRESSION_DEFLATE)
	if raw.size() < count * 2:
		return PackedFloat32Array()
	var half := Image.create_from_data(w, h, false, Image.FORMAT_RH, raw)
	half.convert(Image.FORMAT_RF)
	return half.get_data().to_float32_array()


# 屏幕 UV → 深度图 UV：先旋转补偿传感器方向，再在中心缩放视场差异
func transform_uv(uv: Vector2) -> Vector2:
	var duv := uv
	match uv_rotation & 3:
		1:
			duv = Vector2(uv.y, 1.0 - uv.x)
		2:
			duv = Vector2(1.0 - uv.x, 1.0 - uv.y)
		3:
			duv = Vector2(1.0 - uv.y, uv.x)
	return (duv - Vector2(0.5, 0.5)) * uv_scale + Vector2(0.5, 0.5)


## 底部带多采样地面估计：把画面底部一条带的深度点反投影回世界，取偏低分位的 y
## 当作地面高度。单点探测依赖"模型脚底那个像素恰好是地面"——相机接近水平时
## 该像素常落在墙/床上，首帧一锁就锁在相机高度（贴地 gating 只在拖动或未贴地时
## 跑，锁错后永远修不回来，模型从此悬浮）。地面必然低于相机：用这条硬约束过滤
## 墙面点，再取 30% 分位偏向最低的大平面（地板），抗床/桌面占满底带的干扰。
## 候选不足（当前画面看不到地面）返回 NAN，调用方保持未贴地下帧重试。
static func estimate_floor_y(depth: DepthData, camera: Camera3D, vs: Vector2) -> float:
	if depth == null or not depth.has_data or camera == null:
		return NAN
	var cam_y := camera.global_position.y
	var ys := PackedFloat32Array()
	for row in 3:
		for col in 4:
			var u := 0.125 + 0.25 * float(col)
			var v := 0.74 + 0.09 * float(row)   # 底部带三行：0.74 / 0.83 / 0.92
			var d := depth.sample(Vector2(u, v), DEPTH_SAMPLE_RADIUS, DEPTH_GROUND_PERCENTILE)
			if not is_finite(d) or d <= DEPTH_MIN_METERS:
				continue
			var world := camera.project_position(Vector2(u * vs.x, v * vs.y), d)
			if not is_finite(world.y):
				continue
			if world.y > cam_y - 0.35:
				continue
			ys.append(world.y)
	if ys.size() < 4:
		return NAN
	ys.sort()
	return ys[int(0.3 * float(ys.size() - 1))]


# 邻域采样：取 radius 邻域内的有效深度值，返回 percentile 分位数（0.5 = 中值，滤噪）。
# percentile 取偏大值（如 0.7）可用于地面估计，抗前方物体遮挡。
func sample(uv: Vector2, radius: int, percentile: float) -> float:
	if not has_data or width <= 0 or height <= 0:
		return INF
	var duv := transform_uv(uv)
	var px := int(duv.x * width)
	var py := int(duv.y * height)
	var samples := PackedFloat32Array()
	for dy in range(-radius, radius + 1):
		for dx in range(-radius, radius + 1):
			var x := clampi(px + dx, 0, width - 1)
			var y := clampi(py + dy, 0, height - 1)
			var d := map[y * width + x]
			if is_finite(d) and d > DEPTH_MIN_METERS:
				samples.append(d)
	if samples.is_empty():
		return INF
	samples.sort()
	return samples[int(percentile * (samples.size() - 1))]
