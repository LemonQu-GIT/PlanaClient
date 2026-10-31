class_name FramePublisher
extends RefCounted

# 回传：把串流合成视口（receiver 的 stream_viewport：相机背景+模型+手部覆盖+气泡）
# 渲染结果编码成 JPEG，通过 WebSocket 推给统一中继服务器（server.py）的 /publish，
# 再由 iPhone 订阅显示。串流视口分辨率只由回传长边决定，与桌面窗口大小彻底解耦。
#
# 回传参数（长边上限/帧率/码率）由手机端在面板里配置，经中继转发文本
# {"type":"stream_settings", "return":{...}} 下发（见 receiver.gd 的 _on_stream_settings）。
# 未收到设置时使用下面的默认值，行为与旧常量版完全一致。

const RETURN_WS_URL := "ws://127.0.0.1:8765/publish"
const RETURN_DEFAULT_LONG_SIDE := 1920
const RETURN_DEFAULT_FPS := 30
const RETURN_DEFAULT_JPEG_QUALITY := 0.9
# 回传画面长边上限：串流视口按该值建（receiver._resize_stream_viewport），
# 与桌面窗口大小无关。手机屏幕 ~460ppi，长边 1920 已是视频可分辨极限
#（1080p 级别，Moonlight 同级）
const RETURN_MIN_LONG_SIDE := 240
const RETURN_MAX_LONG_SIDE_LIMIT := 4096
# 码率闭环：每秒用实测平均帧体积与目标比较，偏差超 ±20% 才调一档质量（0.05），
# 避免画面内容波动引起质量抖动。JPEG 体积 bpp ≈ 0.12 + 2.1*q²（q=0.9 → ~1.8bpp，
# 实测标定），手机端用同一模型算初始质量，闭环在此之上微调逼近目标码率。
const BITRATE_LOOP_INTERVAL := 1.0
const QUALITY_MIN := 0.25
const QUALITY_MAX := 0.95
# 出栈积压上限（按最近一帧体积的 2 倍浮动，最小 256KB≈2 帧）：WiFi 下行跟不上
# 编码码率时，8MB 出栈缓冲会把延迟攒到数秒。超过就跳过抓帧（丢帧代替排队），
# 回传延迟封顶在 1-2 帧。
const BACKLOG_SKIP_BYTES_MIN := 256 * 1024

var socket := WebSocketPeer.new()
var connected := false
var last_error := ""

# 可配置回传参数（手机端下发）
var max_long_side := RETURN_DEFAULT_LONG_SIDE
var capture_ms := int(1000.0 / RETURN_DEFAULT_FPS)  # 目标 RETURN_DEFAULT_FPS fps
var jpeg_quality := RETURN_DEFAULT_JPEG_QUALITY
var target_frame_bytes := 0  # >0 时按实测帧均值闭环逼近目标码率
var measured_mbps := 0.0     # 闭环窗口内的实测码率（HUD 显示用）

var _owner: Node
var _source_viewport: Viewport  # 串流合成视口（抓帧目标，由 receiver 注入）
var _reconnect_timer := 0.0
var _last_capture_ms := 0
var _bitrate_timer := 0.0
var _bytes_in_window := 0
var _frames_in_window := 0
var _last_jpeg_bytes := 0

# 最近一帧的分段耗时（HUD 显示，用于真机定位瓶颈）：
# capture = GPU 读回 get_image（主线程），encode = 裁剪/缩放/JPEG 编码（工作线程）
var last_capture_cost_ms := 0.0
var last_encode_ms := 0.0

# 快速编码器（jpeg_ext 的 libjpeg-turbo，SIMD）：比内置 save_jpg_to_buffer 快
# 4-5 倍（2K 单帧 ~4ms），且产物字节数与内置一致，码率闭环模型无需重标定。
# ClassDB 动态探测而非直接引用类名，扩展缺失（如 bin 下 dll 未构建）时整体
# 回退内置编码器，不产生编译期依赖。
var _fast_encoder: Object = null
var _fast_fail_warned := false

# JPEG 编码单飞任务：主线程只做 GPU 读回（get_image 必须主线程）和发送
#（WebSocketPeer 非线程安全），裁剪/缩放/编码在 WorkerThreadPool 线程跑，
# 与下一帧渲染重叠。上一张没编完就不抓新帧，天然自节流。
var _encode_task_id := -1
var _encode_mutex := Mutex.new()
var _encode_result := PackedByteArray()


func setup(owner_node: Node, source_viewport: Viewport) -> void:
	_owner = owner_node
	_source_viewport = source_viewport
	if ClassDB.class_exists("FastJpeg"):
		_fast_encoder = ClassDB.instantiate("FastJpeg")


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
	_collect_encoded_frame()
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
	_update_bitrate_loop(delta)


# 应用手机端下发的回传设置：
#   {"type":"stream_settings", "return":{"longSide":1920, "fps":30, "bitrateMbps":20.0}}
func apply_stream_settings(cfg: Dictionary) -> void:
	var ret: Variant = cfg.get("return")
	if not ret is Dictionary:
		return
	var fps := clampi(int(ret.get("fps", roundi(1000.0 / capture_ms))), 5, 60)
	capture_ms = clampi(int(1000.0 / fps), 8, 200)
	max_long_side = clampi(int(ret.get("longSide", max_long_side)), RETURN_MIN_LONG_SIDE, RETURN_MAX_LONG_SIDE_LIMIT)
	var bitrate_mbps := maxf(float(ret.get("bitrateMbps", 0.0)), 0.0)
	if bitrate_mbps <= 0.0:
		target_frame_bytes = 0
		return
	target_frame_bytes = int(bitrate_mbps * 1000000.0 / 8.0 / fps)
	# 经验初始质量：由目标 bpp 反解 q（闭环会继续微调）
	var pixels := float(max_long_side) * max_long_side * 9.0 / 16.0
	var bpp := float(target_frame_bytes) * 8.0 / maxf(pixels, 1.0)
	jpeg_quality = clampf(sqrt(maxf((bpp - 0.12) / 2.1, 0.001)), QUALITY_MIN, QUALITY_MAX)
	_bytes_in_window = 0
	_frames_in_window = 0
	print("frame_publisher: return settings -> long_side=%d capture=%dms target=%.1fMbps q0=%.2f" % [
		max_long_side, capture_ms, bitrate_mbps, jpeg_quality])


# 码率闭环：偏差超 ±20% 才动，每步 0.05，收敛后稳定在目标码率附近
func _update_bitrate_loop(delta: float) -> void:
	if target_frame_bytes <= 0:
		return
	_bitrate_timer += delta
	if _bitrate_timer < BITRATE_LOOP_INTERVAL:
		return
	_bitrate_timer = 0.0
	if _frames_in_window <= 0:
		return
	var avg := float(_bytes_in_window) / float(_frames_in_window)
	measured_mbps = avg * 8.0 * float(_frames_in_window) / BITRATE_LOOP_INTERVAL / 1000000.0
	var ratio := avg / float(target_frame_bytes)
	if ratio > 1.2:
		jpeg_quality = maxf(jpeg_quality - 0.05, QUALITY_MIN)
	elif ratio < 0.8:
		jpeg_quality = minf(jpeg_quality + 0.05, QUALITY_MAX)
	_bytes_in_window = 0
	_frames_in_window = 0


# 在每帧渲染结束后抓取串流合成视口（含相机背景、模型、手部覆盖与气泡），
# GPU 读回后交编码线程，编码完成由 poll() 在主线程发送。
func capture_and_send() -> void:
	if not connected or _source_viewport == null:
		return
	var now := Time.get_ticks_msec()
	if now - _last_capture_ms < capture_ms:
		return
	if _encode_task_id != -1:
		return   # 上一张还在编码：单飞不排队，跳过本帧
	# 出栈积压（WiFi 跟不上码率）时丢帧而不是继续排队，避免延迟无限增长
	if socket.get_current_outbound_buffered_amount() > maxi(_last_jpeg_bytes * 2, BACKLOG_SKIP_BYTES_MIN):
		return
	_last_capture_ms = now
	var t0 := Time.get_ticks_usec()
	var img := _source_viewport.get_texture().get_image()
	last_capture_cost_ms = (Time.get_ticks_usec() - t0) / 1000.0
	if img == null or img.is_empty():
		return
	_encode_task_id = WorkerThreadPool.add_task(_encode_frame.bind(img))


# 编码线程体：只用参数和成员标量，不碰 _owner/场景树。
func _encode_frame(img: Image) -> void:
	var t0 := Time.get_ticks_usec()
	var clamped := _clamp_image(img)
	var jpeg := _encode_image(clamped)
	last_encode_ms = (Time.get_ticks_usec() - t0) / 1000.0
	_encode_mutex.lock()
	_encode_result = jpeg
	_encode_mutex.unlock()


# 单帧编码：优先 libjpeg-turbo 扩展（SIMD，快 4-5 倍），产出为空（编码失败或
# 扩展未加载）时回退 Godot 内置 save_jpg_to_buffer。
func _encode_image(img: Image) -> PackedByteArray:
	if _fast_encoder != null:
		var jpeg: PackedByteArray = _fast_encoder.call("encode_buffer", img, jpeg_quality)
		if jpeg.size() > 0:
			return jpeg
		if not _fast_fail_warned:
			push_warning("frame_publisher: FastJpeg 编码失败(%s)，回退内置编码器" % _fast_encoder.call("get_last_error"))
			_fast_fail_warned = true
	return img.save_jpg_to_buffer(jpeg_quality)


# 主线程收取编码成果并发送（WebSocketPeer 只能在主线程操作）。
func _collect_encoded_frame() -> void:
	if _encode_task_id == -1 or not WorkerThreadPool.is_task_completed(_encode_task_id):
		return
	WorkerThreadPool.wait_for_task_completion(_encode_task_id)
	_encode_task_id = -1
	_encode_mutex.lock()
	var jpeg := _encode_result
	_encode_result = PackedByteArray()
	_encode_mutex.unlock()
	if jpeg.size() <= 0 or not connected:
		return
	socket.put_packet(jpeg)
	_last_jpeg_bytes = jpeg.size()
	if target_frame_bytes > 0:
		_bytes_in_window += jpeg.size()
		_frames_in_window += 1


# 长边压回 max_long_side：正常情况下串流视口就是按该值建的，此处为纯透传，
# 仅兜底手机端中途下调分辨率与视口重建完成之间的竞态帧。
func _clamp_image(img: Image) -> Image:
	var longest := maxi(img.get_width(), img.get_height())
	if longest > max_long_side:
		var s := float(max_long_side) / float(longest)
		var tw := maxi(int(img.get_width() * s), 1)
		var th := maxi(int(img.get_height() * s), 1)
		img.resize(tw, th, Image.INTERPOLATE_BILINEAR)
	return img
