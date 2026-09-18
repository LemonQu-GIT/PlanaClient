class_name HandClient
extends RefCounted

# 手部追踪：连接手部关键点 WebSocket（ws://127.0.0.1:8767），解析关键点并
# 驱动手部覆盖层；把关键点经深度反投影重建为世界坐标系碰撞球，同步给
# 弹簧骨与布料模拟器做软排斥。

const HAND_WS_URL := "ws://127.0.0.1:8767"
const HAND_COLLIDER_RADIUS := 0.02     # 手部关键点碰撞球半径（米）
const HAND_COLLIDER_SAMPLE_RADIUS := 1 # 手部深度采样邻域半径（像素）

const DepthDataScript := preload("res://depth_data.gd")

var socket := WebSocketPeer.new()
var connected := false
var hand_count := 0
var landmarks_uv: Array = []     # 每只手：PackedVector2Array（归一化图像坐标）
var image_size := Vector2.ZERO   # 手部关键点对应的源图像分辨率
var world_points: Array = []     # 最近一次同步重建出的手部关键点世界坐标（Vector3，已剔除无效点）
var last_error := ""

var _overlay: Control
var _depth: DepthDataScript
var _camera: Camera3D
var _viewport: SubViewport
var _reconnect_timer := 0.0


func setup(overlay: Control, depth: DepthDataScript, camera: Camera3D, viewport: SubViewport) -> void:
	_overlay = overlay
	_depth = depth
	_camera = camera
	_viewport = viewport


func connect_socket() -> void:
	socket.inbound_buffer_size = 4 * 1024 * 1024
	var error := socket.connect_to_url(HAND_WS_URL)
	if error != OK:
		last_error = "hand connect error: %s" % error


func poll(delta: float) -> void:
	socket.poll()
	var state := socket.get_ready_state()
	if state == WebSocketPeer.STATE_OPEN:
		connected = true
		_reconnect_timer = 0.0
		while socket.get_available_packet_count() > 0:
			_consume_packet(socket.get_packet())
	elif state == WebSocketPeer.STATE_CLOSED:
		if connected:
			connected = false
			hand_count = 0
			if _overlay != null:
				_overlay.set_hand_data([], Vector2.ZERO)
		_reconnect_timer += delta
		if _reconnect_timer > 1.0:
			_reconnect_timer = 0.0
			socket.connect_to_url(HAND_WS_URL)


func _consume_packet(packet: PackedByteArray) -> void:
	var parsed = JSON.parse_string(packet.get_string_from_utf8())
	if not parsed is Dictionary:
		return
	var raw_hands: Array = parsed.get("hands", [])
	var w := float(parsed.get("width", 0.0))
	var h := float(parsed.get("height", 0.0))
	var prepared: Array = []
	var normalized: Array = []
	for hand in raw_hands:
		if not hand is Dictionary:
			continue
		var raw_lm: Array = hand.get("landmarks", [])
		var vecs := PackedVector3Array()
		var uvs := PackedVector2Array()
		for lm in raw_lm:
			if lm is Array and lm.size() >= 3:
				vecs.append(Vector3(float(lm[0]), float(lm[1]), float(lm[2])))
				uvs.append(Vector2(float(lm[0]), float(lm[1])))
		prepared.append({"handedness": hand.get("handedness", ""), "landmarks": vecs})
		normalized.append(uvs)
	hand_count = prepared.size()
	landmarks_uv = normalized
	image_size = Vector2(w, h)
	if _overlay != null:
		_overlay.set_hand_data(prepared, Vector2(w, h))


# 把当前手部关键点重建为世界坐标系下的碰撞球，并同步给弹簧骨与布料模拟器。
# 重建出的世界坐标点同时存入 world_points，供摸头检测（character_controller）复用。
func sync_colliders(cloth_simulators: Array, spring_simulator) -> void:
	var colliders: Array = []
	world_points.clear()
	if _depth.has_data and not landmarks_uv.is_empty() and image_size.x > 0.0 and image_size.y > 0.0:
		for hand in landmarks_uv:
			for p in hand:
				var wp := _landmark_to_world(p, image_size)
				if _is_finite_vec3(wp):
					colliders.append({"pos": wp, "radius": HAND_COLLIDER_RADIUS})
					world_points.append(wp)
	for cloth in cloth_simulators:
		cloth.hand_colliders = colliders
	if spring_simulator != null:
		spring_simulator.hand_colliders = colliders


## 供外部（摸头检测）按帧拉取手部关键点世界坐标。
func get_world_points() -> Array:
	return world_points


# 手部关键点（归一化图像坐标）→ 世界三维点（深度反投影）
func _landmark_to_world(n: Vector2, img_size: Vector2) -> Vector3:
	var screen_px := _image_to_viewport_px(n, img_size)
	var vs := _viewport.size
	if screen_px.x < 0.0 or screen_px.y < 0.0 or screen_px.x >= float(vs.x) or screen_px.y >= float(vs.y):
		return Vector3(INF, INF, INF)
	var uv := Vector2(screen_px.x / float(vs.x), screen_px.y / float(vs.y))
	var d: float = _depth.sample(uv, HAND_COLLIDER_SAMPLE_RADIUS, 0.5)
	if not is_finite(d):
		return Vector3(INF, INF, INF)
	return _camera.project_position(screen_px, d)


# 归一化图像坐标 → 预览视口像素坐标（与 camera_view 的 STRETCH_KEEP_ASPECT_COVERED 保持一致）
func _image_to_viewport_px(n: Vector2, img_size: Vector2) -> Vector2:
	var rect := Vector2(_viewport.size)
	if rect.x <= 0.0 or rect.y <= 0.0 or img_size.x <= 0.0 or img_size.y <= 0.0:
		return Vector2(-1e9, -1e9)
	var scale := maxf(rect.x / img_size.x, rect.y / img_size.y)
	var displayed := img_size * scale
	var offset := (rect - displayed) * 0.5
	return Vector2(n.x * displayed.x, n.y * displayed.y) + offset


func _is_finite_vec3(v: Vector3) -> bool:
	return is_finite(v.x) and is_finite(v.y) and is_finite(v.z)
