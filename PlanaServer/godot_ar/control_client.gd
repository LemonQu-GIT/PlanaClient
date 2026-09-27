class_name ControlClient
extends RefCounted

# 控制通道：连接统一中继服务器（server.py）的 /control，接收 Python 侧
# （AI 主循环 / send_expression.py 手动脚本）发来的 JSON 指令，如表情控制。
# 收到的指令经 command_received 信号交给 receiver.gd 分发执行；
# 执行结果/事件用 send_message 上报。断线（含服务器后启动）自动重连。

signal command_received(message: Dictionary)

const CONTROL_WS_URL := "ws://127.0.0.1:8765/control"
const RECONNECT_INTERVAL := 2.0

var socket := WebSocketPeer.new()
var url := CONTROL_WS_URL
var connected := false
var last_error := ""

var _reconnect_timer := 0.0


func connect_socket() -> void:
	var error := socket.connect_to_url(url)
	if error != OK:
		last_error = "connect error: %s" % error


func poll(delta: float) -> void:
	socket.poll()
	var state := socket.get_ready_state()
	if state == WebSocketPeer.STATE_OPEN:
		connected = true
		_reconnect_timer = 0.0
		while socket.get_available_packet_count() > 0:
			_consume_packet(socket.get_packet())
	elif state == WebSocketPeer.STATE_CLOSED:
		connected = false
		_reconnect_timer += delta
		if _reconnect_timer > RECONNECT_INTERVAL:
			_reconnect_timer = 0.0
			socket.connect_to_url(url)


## 上报一条 JSON 消息给服务器（如表情执行结果）；未连接时静默丢弃。
func send_message(message: Dictionary) -> void:
	if socket.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return
	socket.send_text(JSON.stringify(message))


func _consume_packet(packet: PackedByteArray) -> void:
	var parsed = JSON.parse_string(packet.get_string_from_utf8())
	if parsed is Dictionary:
		command_received.emit(parsed)
