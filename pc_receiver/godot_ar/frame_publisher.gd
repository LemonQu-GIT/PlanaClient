class_name FramePublisher
extends RefCounted

# 回传：把整个 Godot 窗口渲染结果（相机背景+模型+手部覆盖+标签）编码成 JPEG，
# 通过 WebSocket 推给统一中继服务器（server.py）的 /publish，再由 iPhone 订阅显示。

const RETURN_WS_URL := "ws://127.0.0.1:8765/publish"
const RETURN_JPEG_QUALITY := 0.5
const RETURN_CAPTURE_MS := 33  # 目标约 30fps
# 回传画面长边上限：stretch=canvas_items 时渲染分辨率=窗口物理分辨率，
# 窗口最大化（如 4K）会让 get_image() 直接抓回 4K 帧并把单帧 JPEG 推到 1~2MB，
# 30fps 下码率高达数百 Mbps。手机屏幕 ~460ppi，长边 1920 已是视频可分辨极限
# （1080p 级别，Moonlight 同级），超发纯属浪费。默认 720x1280 窗口不受影响。
const RETURN_MAX_LONG_SIDE := 1920

var socket := WebSocketPeer.new()
var connected := false
var last_error := ""

var _owner: Node
var _reconnect_timer := 0.0
var _last_capture_ms := 0


func setup(owner_node: Node) -> void:
	_owner = owner_node


func connect_socket() -> void:
	socket.inbound_buffer_size = 1024 * 1024
	# 回传帧是整张渲染画面的 JPEG，通常 100KB~数 MB，远大于 WebSocketPeer 默认的出栈
	# 缓冲（约 64KB）。不调大时，画面一复杂（正对角色）单帧就超过配额，put_packet
	# 每帧都返回 ERR_OUT_OF_MEMORY、帧被丢弃，手机端就卡死。这里放宽到 8MB。
	socket.outbound_buffer_size = 8 * 1024 * 1024
	var error := socket.connect_to_url(RETURN_WS_URL)
	if error != OK:
		last_error = "return connect error: %s" % error


func poll(delta: float) -> void:
	socket.poll()
	var state := socket.get_ready_state()
	if state == WebSocketPeer.STATE_OPEN:
		connected = true
		_reconnect_timer = 0.0
	elif state == WebSocketPeer.STATE_CLOSED:
		if connected:
			connected = false
		_reconnect_timer += delta
		if _reconnect_timer > 1.0:
			_reconnect_timer = 0.0
			socket.connect_to_url(RETURN_WS_URL)


# 在每帧渲染结束后抓取整个窗口内容（含相机背景、模型、手部覆盖与标签），编码为 JPEG 回传。
func capture_and_send() -> void:
	if not connected or _owner == null:
		return
	var now := Time.get_ticks_msec()
	if now - _last_capture_ms < RETURN_CAPTURE_MS:
		return
	_last_capture_ms = now
	var img := _owner.get_viewport().get_texture().get_image()
	if img == null or img.is_empty():
		return
	img = _clamp_image(img)
	var jpeg := img.save_jpg_to_buffer(RETURN_JPEG_QUALITY)
	if jpeg.size() > 0:
		socket.put_packet(jpeg)


# 把回传帧限制在固定码率预算内：先裁掉 canvas_items + aspect=keep 产生的信箱黑边，
# 再把长边压回 RETURN_MAX_LONG_SIDE。保证回传码率与窗口大小解耦，
# 默认 720x1280 窗口时本函数为纯透传（无裁剪、无缩放、无行为变化）。
func _clamp_image(img: Image) -> Image:
	var win := img.get_size()
	if win.x <= 0.0 or win.y <= 0.0:
		return img
	# 内容基准尺寸（project.godot 的 viewport 720x1280）；取不到时退回常量
	var base: Vector2 = _owner.get_window().content_scale_size
	if base.x <= 0.0 or base.y <= 0.0:
		base = Vector2(720.0, 1280.0)
	if _owner.get_window().content_scale_aspect == Window.CONTENT_SCALE_ASPECT_KEEP:
		var scale := minf(win.x / base.x, win.y / base.y)
		if scale > 0.0:
			var cw := int(base.x * scale)
			var ch := int(base.y * scale)
			var ox := (int(win.x) - cw) / 2
			var oy := (int(win.y) - ch) / 2
			if cw > 0 and ch > 0 and (ox > 0 or oy > 0 or cw != int(win.x) or ch != int(win.y)):
				img = img.get_region(Rect2i(ox, oy, cw, ch))
	var longest := maxi(img.get_width(), img.get_height())
	if longest > RETURN_MAX_LONG_SIDE:
		var s := float(RETURN_MAX_LONG_SIDE) / float(longest)
		var tw := maxi(int(img.get_width() * s), 1)
		var th := maxi(int(img.get_height() * s), 1)
		img.resize(tw, th, Image.INTERPOLATE_BILINEAR)
	return img
