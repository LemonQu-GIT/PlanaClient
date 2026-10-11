class_name HandClient
extends RefCounted

# 手部追踪：连接手部关键点 WebSocket（ws://127.0.0.1:8767），解析关键点并
# 驱动手部覆盖层；把关键点经深度反投影重建为世界坐标系碰撞球，同步给
# 弹簧骨与布料模拟器做软排斥。

const HAND_WS_URL := "ws://127.0.0.1:8767"
const HAND_COLLIDER_RADIUS := 0.02     # 手部关键点碰撞球半径（米）
const HAND_COLLIDER_SAMPLE_RADIUS := 1 # 手部深度采样邻域半径（像素）

# MediaPipe 21 点布局中捏合/食指伸直判定用到的关键点索引
const LM_THUMB_TIP := 4
const LM_INDEX_TIP := 8
const LM_WRIST := 0
const LM_INDEX_MCP := 5
# 掌心锚点取腕+四指根（0/5/9/13/17）的平均，视线看手时盯这里
const LM_PALM_INDICES := [0, 5, 9, 13, 17]
# 食指伸直判定：腕→食指尖距离 / 腕→食指根距离（伸直≈2.0，半握≈1.3，握拳≈1.1），
# ON/OFF 双阈值滞回防临界抖动
const INDEX_EXT_ON_RATIO := 1.7
const INDEX_EXT_OFF_RATIO := 1.5

# MediaPipe 的 handedness 按"输入已镜像（前置自拍）"假设判定；本项目是后置
# 相机的非镜像画面，标签需互换才是用户的物理左右手（实测左右反了改此开关）
const SWAP_HANDEDNESS := true
const PINCH_ON_RATIO := 0.28   # 拇指尖-食指尖距离 / 手掌尺度，低于此值判定捏合
const PINCH_OFF_RATIO := 0.40  # 滞回：已捏合时超过此值才判定松开，防抖动
# 捏合深度采样：LiDAR 深度图远比图像粗，指尖细到常采不到自身深度——指尖取
# 邻域「最前」深度（percentile 0），掌面/腕/指根是大表面取中位数即可
const PINCH_TIP_SAMPLE_RADIUS := 3
const PINCH_PALM_SAMPLE_RADIUS := 2
const TIP_BEHIND_TOLERANCE := 0.04  # 指尖深度比掌面深出此值（米）= 采到身后背景，判不可靠

const DepthDataScript := preload("res://depth_data.gd")

var socket := WebSocketPeer.new()
var connected := false
var hand_count := 0
var landmarks_uv: Array = []     # 每只手：PackedVector2Array（归一化图像坐标）
var landmarks_world: Array = []  # 每只手：PackedVector3Array（MediaPipe 米制世界关键点，视角不变）
var hand_sides: Array = []       # 每只手的用户视角左右（"L"/"R"，与 landmarks_uv 平行）
var hand_anchors: Array = []     # 每只手的掌心锚点 [{"side": "L"/"R", "pos": Vector3(世界坐标)}]
var image_size := Vector2.ZERO   # 手部关键点对应的源图像分辨率
var world_points: Array = []     # 最近一次同步重建出的手部关键点世界坐标（Vector3，已剔除无效点）
var pinch_points: Array = []     # 当前捏合中的手：[{id, pos(世界坐标)}]，供布料抓取
var index_tips: Array = []       # 每只手的食指尖 [{side, pos(世界坐标), extended(bool)}]，供戳一戳检测
var last_error := ""

var _pinch_state := {}           # 手索引 -> 是否捏合中（带滞回）
var _index_ext_state := {}       # 手索引 -> 食指是否伸直（带滞回）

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
			landmarks_uv = []  # 断线即清空，避免最后一帧关键点冻结成永久碰撞/抓取
			landmarks_world = []
			hand_sides = []
			hand_anchors = []
			index_tips = []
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
	var world: Array = []
	var sides: Array = []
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
		var wls := PackedVector3Array()
		for lm in hand.get("world_landmarks", []):
			if lm is Array and lm.size() >= 3:
				wls.append(Vector3(float(lm[0]), float(lm[1]), float(lm[2])))
		prepared.append({"handedness": hand.get("handedness", ""), "landmarks": vecs})
		normalized.append(uvs)
		world.append(wls)
		sides.append(_user_side(str(hand.get("handedness", ""))))
	hand_count = prepared.size()
	landmarks_uv = normalized
	landmarks_world = world
	hand_sides = sides
	image_size = Vector2(w, h)
	if _overlay != null:
		_overlay.set_hand_data(prepared, Vector2(w, h))


# 把当前手部关键点重建为世界坐标系下的碰撞球，并同步给弹簧骨与布料模拟器。
# 重建出的世界坐标点同时存入 world_points，供摸头检测（character_controller）复用；
# 每只手单独做捏合判定，捏合中的手以指尖「最前深度」反投影中点作为拉布锚点
# 写入 pinch_points，再经 _arbitrate_grabs 仲裁分发（一次捏合至多一块布）。
func sync_colliders(cloth_simulators: Array, spring_simulator) -> void:
	var colliders: Array = []
	world_points.clear()
	pinch_points.clear()
	hand_anchors.clear()
	index_tips.clear()
	if _depth.has_data and not landmarks_uv.is_empty() and image_size.x > 0.0 and image_size.y > 0.0:
		for hi in landmarks_uv.size():
			var hand: PackedVector2Array = landmarks_uv[hi]
			var wlm: PackedVector3Array = landmarks_world[hi] if hi < landmarks_world.size() else PackedVector3Array()
			var wps := PackedVector3Array()
			wps.resize(hand.size())
			for pi in hand.size():
				var wp := _landmark_to_world(hand[pi], image_size)
				wps[pi] = wp
				if _is_finite_vec3(wp):
					colliders.append({"pos": wp, "radius": HAND_COLLIDER_RADIUS})
					world_points.append(wp)
			_update_pinch(hi, wlm, hand)
			var side: String = hand_sides[hi] if hi < hand_sides.size() else "R"
			_update_index_tip(hi, wps, side)
			var anchor := _palm_anchor(wps)
			if _is_finite_vec3(anchor):
				hand_anchors.append({"side": side, "pos": anchor})
	# 多布料仲裁后再分发：一次捏合最多吸附到最近的一块布，见 _arbitrate_grabs。
	# 有布料不具备仲裁接口（测试桩等）时退回全量分发，保持旧行为。
	var can_arbitrate := true
	for cloth in cloth_simulators:
		if not cloth.has_method("nearest_grab_distance"):
			can_arbitrate = false
			break
	var grab_assignment := _arbitrate_grabs(cloth_simulators, pinch_points) if can_arbitrate else {}
	for cloth in cloth_simulators:
		cloth.hand_colliders = colliders
		cloth.hand_grabs = grab_assignment.get(cloth, []) if can_arbitrate else pinch_points
	if spring_simulator != null:
		spring_simulator.hand_colliders = colliders


# 多布料仲裁：一块布一份 hand_grabs，一次捏合（每只手一个 id）最多归一块布。
# 已被某块布抓着的手 id 优先归该布（续抓：中途换布料会让布片在两块布间瞬移）；
# 空闲的捏合点归「最近自由质点」最近的布料，距离超该布 grab_search_radius 时
# 由布料端 _try_start_grab 自行拒绝。仅当所有布料都有仲裁接口时才会被调用。
func _arbitrate_grabs(cloth_simulators: Array, points: Array) -> Dictionary:
	var claimed := {}  # 手 id -> 已抓着它的布料
	for cloth in cloth_simulators:
		for id in cloth.get_active_grab_ids():
			claimed[int(id)] = cloth
	var assigned := {}
	for g in points:
		var id := int(g.get("id", -1))
		var target = claimed.get(id)
		if target == null:
			var best := INF
			for cloth in cloth_simulators:
				var d: float = cloth.nearest_grab_distance(g["pos"])
				if d < best:
					best = d
					target = cloth
		if target != null:
			if not assigned.has(target):
				assigned[target] = []
			assigned[target].append(g)
	return assigned


# 单手捏合判定：拇指尖-食指尖 3D 距离 / 手掌尺度（腕到食指根），ON/OFF 双阈值
# 滞回防临界抖动。指尖深度取邻域「最前」值（指尖细，中位数常落到身后表面），
# 并带可靠性否决：采到的指尖深度若比掌面深出容差，说明 LiDAR 没看到指尖、
# 采到的是身后背景——两个指尖坍缩到同一片深度，3D 距离退化成 2D 投影距离，
# 手指向相机或离得稍远时正是误触发捏合的根源，该帧直接视为未捏合。
# world landmarks 方案实测更糟（MediaPipe 对指向相机的手会把拇指-食指重建得
# 比真实更近），仅保留比值打进日志供对照调参，不参与判定。
func _update_pinch(hand_id: int, wlm: PackedVector3Array, hand: PackedVector2Array) -> void:
	var sample := _pinch_sample(hand, wlm)
	if sample.is_empty():
		_pinch_state[hand_id] = false
		return
	var was: bool = _pinch_state.get(hand_id, false)
	var ratio: float = sample["ratio"]
	if was:
		if ratio >= PINCH_OFF_RATIO:
			_pinch_state[hand_id] = false
	elif ratio <= PINCH_ON_RATIO:
		_pinch_state[hand_id] = true
	var now: bool = _pinch_state.get(hand_id, false)
	if now != was:
		print("[hand] 捏合%s id=%d depth=%.2f world=%.2f 2d=%.2f" % [
			"ON" if now else "OFF", hand_id, ratio, sample["world"], sample["flat"]])
	if now:
		pinch_points.append({"id": hand_id, "pos": sample["anchor"]})


# 捏合采样：深度反投影重建拇指/食指尖，返回 {"ratio", "anchor", "world", "flat"}；
# 关键点/深度无效或指尖深度不可靠（采到身后背景）时返回 {}。
# world/flat 两个比值不参与判定，只进状态切换日志做对照。
func _pinch_sample(hand: PackedVector2Array, wlm: PackedVector3Array) -> Dictionary:
	if hand.size() < 18:
		return {}
	var palm_uv := Vector2.ZERO
	for pi in LM_PALM_INDICES:
		palm_uv += hand[pi]
	palm_uv /= float(LM_PALM_INDICES.size())
	# 掌面/腕/指根是大表面，LiDAR 中位数可靠；指尖是细小前沿，取邻域最前值
	var palm_d: float = _sample_depth(palm_uv, PINCH_PALM_SAMPLE_RADIUS, 0.5)
	var thumb_d: float = _sample_depth(hand[LM_THUMB_TIP], PINCH_TIP_SAMPLE_RADIUS, 0.0)
	var index_d: float = _sample_depth(hand[LM_INDEX_TIP], PINCH_TIP_SAMPLE_RADIUS, 0.0)
	if not (is_finite(palm_d) and is_finite(thumb_d) and is_finite(index_d)):
		return {}
	if thumb_d > palm_d + TIP_BEHIND_TOLERANCE or index_d > palm_d + TIP_BEHIND_TOLERANCE:
		return {}
	var wrist_d: float = _sample_depth(hand[LM_WRIST], PINCH_PALM_SAMPLE_RADIUS, 0.5)
	var mcp_d: float = _sample_depth(hand[LM_INDEX_MCP], PINCH_PALM_SAMPLE_RADIUS, 0.5)
	if not (is_finite(wrist_d) and is_finite(mcp_d)):
		return {}
	var thumb := _project_at_uv(hand[LM_THUMB_TIP], thumb_d)
	var index := _project_at_uv(hand[LM_INDEX_TIP], index_d)
	var hand_scale := _project_at_uv(hand[LM_WRIST], wrist_d).distance_to(
		_project_at_uv(hand[LM_INDEX_MCP], mcp_d))
	if hand_scale < 0.01:
		return {}
	var out := {
		"ratio": thumb.distance_to(index) / hand_scale,
		"anchor": (thumb + index) * 0.5,
		"world": -1.0,
		"flat": -1.0,
	}
	if wlm.size() > LM_INDEX_MCP:
		var wscale := wlm[LM_WRIST].distance_to(wlm[LM_INDEX_MCP])
		if wscale > 0.01:
			out["world"] = wlm[LM_THUMB_TIP].distance_to(wlm[LM_INDEX_TIP]) / wscale
	var scale_px := _image_to_viewport_px(hand[LM_WRIST], image_size) \
		.distance_to(_image_to_viewport_px(hand[LM_INDEX_MCP], image_size))
	if scale_px > 1.0:
		out["flat"] = _image_to_viewport_px(hand[LM_THUMB_TIP], image_size) \
			.distance_to(_image_to_viewport_px(hand[LM_INDEX_TIP], image_size)) / scale_px
	return out


# 单手食指尖提取 + 伸直判定：腕→食指尖与腕→食指根的距离之比经 ON/OFF 双阈值
# 滞回判定伸直/收回，结果连同指尖世界坐标写入 index_tips（戳一戳检测用，
# character_controller 据此只认伸直的食指）；深度重建失败的帧直接视为收回。
func _update_index_tip(hand_id: int, wps: PackedVector3Array, side: String) -> void:
	if wps.size() <= LM_INDEX_TIP:
		_index_ext_state[hand_id] = false
		return
	var tip := wps[LM_INDEX_TIP]
	if not (_is_finite_vec3(tip) and _is_finite_vec3(wps[LM_WRIST])
			and _is_finite_vec3(wps[LM_INDEX_MCP])):
		_index_ext_state[hand_id] = false
		return
	var hand_scale := wps[LM_WRIST].distance_to(wps[LM_INDEX_MCP])
	if hand_scale < 0.01:
		_index_ext_state[hand_id] = false
		return
	var ratio := wps[LM_WRIST].distance_to(tip) / hand_scale
	if _index_ext_state.get(hand_id, false):
		if ratio < INDEX_EXT_OFF_RATIO:
			_index_ext_state[hand_id] = false
	elif ratio >= INDEX_EXT_ON_RATIO:
		_index_ext_state[hand_id] = true
	index_tips.append({
		"side": side,
		"pos": tip,
		"extended": _index_ext_state.get(hand_id, false),
	})


## 供外部（摸头检测）按帧拉取手部关键点世界坐标。
func get_world_points() -> Array:
	return world_points


## 供外部（视线看手）按帧拉取每只手的掌心锚点 [{side: "L"/"R", pos: Vector3}]。
func get_hand_anchors() -> Array:
	return hand_anchors


## 供外部（戳一戳检测）按帧拉取每只手的食指尖
## [{side: "L"/"R", pos: Vector3, extended: bool}]。
func get_index_tips() -> Array:
	return index_tips


## handedness 标签（MediaPipe "Left"/"Right"）→ 用户视角左右（"L"/"R"）。
## 标签缺失/无法识别时按默认右手处理（hand 模式的默认侧）。
func _user_side(handedness: String) -> String:
	var label := handedness.to_lower()
	var mp_left := label.begins_with("l")
	var mp_right := label.begins_with("r")
	if not mp_left and not mp_right:
		return "R"
	var user_left := (not mp_left) if SWAP_HANDEDNESS else mp_left
	return "L" if user_left else "R"


## 掌心锚点：腕+四指根（LM_PALM_INDICES）有限点的平均；这五个点全失效时
## 退回全部有限关键点的平均，再不行返回 INF（调用方丢弃）。
func _palm_anchor(wps: PackedVector3Array) -> Vector3:
	var sum := Vector3.ZERO
	var n := 0
	for pi in LM_PALM_INDICES:
		if pi < wps.size() and _is_finite_vec3(wps[pi]):
			sum += wps[pi]
			n += 1
	if n == 0:
		for wp in wps:
			if _is_finite_vec3(wp):
				sum += wp
				n += 1
	if n == 0:
		return Vector3(INF, INF, INF)
	return sum / float(n)


# 手部关键点（归一化图像坐标）→ 世界三维点（深度反投影，中位数采样）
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


# 归一化图像坐标 → 深度值（米）；出视口或无有效采样返回 INF。
func _sample_depth(n: Vector2, radius: int, percentile: float) -> float:
	var screen_px := _image_to_viewport_px(n, image_size)
	var vs := _viewport.size
	if screen_px.x < 0.0 or screen_px.y < 0.0 or screen_px.x >= float(vs.x) or screen_px.y >= float(vs.y):
		return INF
	var uv := Vector2(screen_px.x / float(vs.x), screen_px.y / float(vs.y))
	return _depth.sample(uv, radius, percentile)


# 归一化图像坐标 + 深度 → 世界三维点
func _project_at_uv(n: Vector2, d: float) -> Vector3:
	return _camera.project_position(_image_to_viewport_px(n, image_size), d)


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
