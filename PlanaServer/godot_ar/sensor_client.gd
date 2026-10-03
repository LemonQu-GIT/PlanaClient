class_name SensorClient
extends RefCounted

# 传感器帧订阅：连接统一中继服务器（server.py）的 /sensor，
# 每个数据包 = 4 字节大端元数据长度 + JSON 元数据 + JPEG 图像 + 深度数据。
# 断线（含服务器/手机端后启动）自动重连。

signal frame_received(metadata: Dictionary, image_bytes: PackedByteArray, depth_bytes: PackedByteArray)
signal touch_received(message: Dictionary)  # iPhone 触摸拖动事件（down/move/up/zoom）
signal settings_received(message: Dictionary)  # iPhone 下发的串流设置（分辨率/fps/码率）

const WS_URL := "ws://127.0.0.1:8765/sensor"
const SOCKET_BUFFER_SIZE := 64 * 1024 * 1024
const RECONNECT_INTERVAL := 1.0  # 断线重连间隔（秒）

var socket := WebSocketPeer.new()
var url := WS_URL
var connected := false
var last_error := ""

var _reconnect_timer := 0.0


func connect_socket() -> void:
	socket.inbound_buffer_size = SOCKET_BUFFER_SIZE
	socket.outbound_buffer_size = SOCKET_BUFFER_SIZE
	var error := socket.connect_to_url(url)
	if error != OK:
		last_error = "connect error: %s" % error


func poll(delta: float) -> void:
	socket.poll()
	var state := socket.get_ready_state()
	if state == WebSocketPeer.STATE_OPEN:
		connected = true
		_reconnect_timer = 0.0
		# 手机 30fps 发送、渲染只有 ~5fps 时，包会积压：逐帧解码把单次 _process
		# 的开销放大 N 倍（恶性循环掉帧），且 64MB 入栈缓冲能把延迟攒到数秒。
		# 只解最后一包：积压的中间二进制传感器帧直接丢弃，延迟封顶在 1-2 帧；
		# 文本包（触摸/串流设置）数量少且不可丢，始终处理。
		var pending := socket.get_available_packet_count()
		for i in pending:
			var packet := socket.get_packet()
			if i < pending - 1 and packet.size() > 0 and packet[0] != 0x7B:
				continue
			_consume_packet(packet)
	elif state == WebSocketPeer.STATE_CONNECTING or state == WebSocketPeer.STATE_CLOSING:
		pass
	else:
		connected = false
		if socket.get_close_code() != -1:
			last_error = "socket closed: %s" % socket.get_close_code()
		# 断线后定时重连（含启动时服务器未就绪的情形）
		_reconnect_timer += delta
		if _reconnect_timer >= RECONNECT_INTERVAL:
			_reconnect_timer = 0.0
			connect_socket()


func is_connecting() -> bool:
	return socket.get_ready_state() == WebSocketPeer.STATE_CONNECTING


func _consume_packet(packet: PackedByteArray) -> void:
	# 文本包以 '{' 开头（触摸 JSON / 手机串流设置），二进制帧包以 4 字节大端长度前缀开头
	if packet.size() > 0 and packet[0] == 0x7B:
		var parsed = JSON.parse_string(packet.get_string_from_utf8())
		if parsed is Dictionary:
			match str(parsed.get("type", "")):
				"touch":
					touch_received.emit(parsed)
				"stream_settings":
					settings_received.emit(parsed)
		return
	if packet.size() < 4:
		return
	var metadata_size := _read_u32_be(packet, 0)
	if metadata_size <= 0 or 4 + metadata_size > packet.size():
		return
	var metadata_text := packet.slice(4, 4 + metadata_size).get_string_from_utf8()
	var parsed = JSON.parse_string(metadata_text)
	if not parsed is Dictionary:
		return
	var metadata: Dictionary = parsed
	var image_start := 4 + metadata_size
	var image_count := int(metadata.get("imageByteCount", 0))
	var image_bytes := _read_blob(packet, image_start, image_count)
	var depth_start := image_start + image_count
	var depth_bytes := _read_blob(packet, depth_start, int(metadata.get("depthByteCount", 0)))
	frame_received.emit(metadata, image_bytes, depth_bytes)


func _read_blob(packet: PackedByteArray, start: int, count: int) -> PackedByteArray:
	if start < 0 or count <= 0 or start >= packet.size():
		return PackedByteArray()
	return packet.slice(start, min(start + count, packet.size()))


func _read_u32_be(bytes: PackedByteArray, offset: int) -> int:
	return (int(bytes[offset]) << 24) | (int(bytes[offset + 1]) << 16) | (int(bytes[offset + 2]) << 8) | int(bytes[offset + 3])
