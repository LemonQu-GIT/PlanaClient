class_name DialogBubble
extends Control

# 头顶冒泡对话框：AI 说话时（Python ai_main._speak_text 经 /control 下发
# show_dialog 命令，receiver._on_control_command 转发到这里）在模型头顶显示
# 一句台词。气泡是屏幕空间的 2D Control，锚点每帧由头部骨骼世界坐标投影
# （virtual_camera.unproject_position）得到——2D 画在屏幕上，天然始终面向
# 镜头，不受模型转向/相机俯仰/横竖屏影响；头顶点跑出画布时气泡钳在边缘内。
#
# 协议：
#   {"type": "show_dialog", "text": "...", "duration": 0.0}
#     duration <= 0：常驻，直到下一次 show_dialog / hide_dialog（开口时用）；
#     duration > 0：显示 duration 秒后自动淡出（说完话续期时用；文本相同只
#     刷新淡出倒计时，不重播弹入动画）。
#   {"type": "hide_dialog"}：立即淡出。

const HEAD_BONES := ["DEF-head", "head", "ヘッド"]  # 与 receiver._voice_origin_godot 同列表
const ANCHOR_UP := 0.30          # 锚点在头顶骨骼上方的距离（米；138cm 模型留出发梢余量）
# 以下像素常量均按设计画布（720 宽）标定，运行时乘 _ui_scale 随串流画布等比缩放
const EDGE_MARGIN := 10.0        # 气泡钳制在画布内的边距（px）
const TAIL_SIZE := 14.0          # 气泡尾巴宽/高（px），尖角指向头顶锚点
const MIN_WIDTH := 48.0          # 气泡最小宽度（px）
const MAX_WIDTH_RATIO := 0.62    # 气泡最大宽度占画布比例（长句自动折行）
const FALLBACK_MAX_WIDTH := 446.0  # 画布尺寸未知时的最大宽度兜底（720 * 0.62）
const FONT_SIZE := 17
const FADE_SEC := 0.18           # 淡入/淡出时长（秒）

# Godot 内置字体没有 CJK 字形（中文会显示成方块），按常见程度依次尝试
# Windows 系统字体（Godot 跑在 PC 端）；都没有时退回默认字体，只影响观感。
const FONT_CANDIDATES := [
	"C:/Windows/Fonts/msyh.ttc",     # 微软雅黑
	"C:/Windows/Fonts/msyh.ttf",
	"C:/Windows/Fonts/simhei.ttf",   # 黑体
	"C:/Windows/Fonts/simsun.ttc",   # 宋体
	"C:/Windows/Fonts/Deng.ttf",     # 等线
]

var _skeleton: Skeleton3D
var _camera: Camera3D
var _head_bone := -1
var _bubble: Control
var _panel: PanelContainer
var _label: Label
var _tail: Polygon2D
var _style: StyleBoxFlat
var _font: FontFile
var _fade_tween: Tween
var _duration := 0.0     # >0：倒计时结束自动淡出；<=0：常驻
var _visible_text := ""  # 当前台词；空 = 气泡隐藏中
var _usable := false     # setup 成功（找到头骨 + 相机就绪）才响应冒泡命令
var _ui_scale := 1.0     # 画布缩放（串流画布宽/设计画布宽），像素指标随它缩放
var _font_size := FONT_SIZE  # 应用缩放后的实际字号（折行测量用，保持一致）


func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	_font = _load_cjk_font()
	if _font == null:
		push_warning("dialog_bubble: 未找到系统中文字体，中文将显示为方块")
	_bubble = Control.new()
	_bubble.name = "Bubble"
	_bubble.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_bubble.visible = false
	add_child(_bubble)

	# 尾巴先加（画在面板下层），顶端伸进面板 3px 防接缝
	_tail = Polygon2D.new()
	_tail.color = Color(1.0, 1.0, 1.0, 0.92)
	_bubble.add_child(_tail)

	_style = StyleBoxFlat.new()
	_style.bg_color = Color(1.0, 1.0, 1.0, 0.92)
	_style.shadow_color = Color(0.0, 0.0, 0.0, 0.22)
	_panel = PanelContainer.new()
	_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_panel.add_theme_stylebox_override("panel", _style)
	_bubble.add_child(_panel)

	_label = Label.new()
	_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_label.add_theme_color_override("font_color", Color(0.13, 0.13, 0.16))
	if _font != null:
		_label.add_theme_font_override("font", _font)
	_panel.add_child(_label)
	_apply_metrics()
	set_process(false)


func setup(skeleton: Skeleton3D, camera: Camera3D, head_bones: Array = HEAD_BONES) -> void:
	_skeleton = skeleton
	_camera = camera
	_head_bone = -1
	if skeleton != null:
		for bone_name in head_bones:
			_head_bone = skeleton.find_bone(bone_name)
			if _head_bone >= 0:
				break
	if _head_bone < 0:
		push_warning("dialog_bubble: 未找到头部骨骼 %s，气泡不可用" % str(head_bones))
		return
	if camera == null:
		push_warning("dialog_bubble: 无相机引用，气泡不可用")
		return
	_usable = true
	set_process(true)


## 画布缩放变更（receiver 在串流分辨率变化时调用）：像素指标按画布等比缩放，
## 气泡在画面中的相对大小与设计分辨率一致。须在节点入树后调用。
func set_ui_scale(scale: float) -> void:
	scale = maxf(scale, 0.01)
	if is_equal_approx(scale, _ui_scale):
		return
	_ui_scale = scale
	if _label == null:
		return   # 尚未构建（_ready 未跑），_apply_metrics 会在 _ready 里补上
	_apply_metrics()
	if _bubble != null and _bubble.visible:
		_sync_size()   # 尺寸指标变了，正在显示的气泡立即重排


# 像素指标应用（常量 × _ui_scale）：_ready 构建与 set_ui_scale 变更时调用
func _apply_metrics() -> void:
	_font_size = maxi(int(round(FONT_SIZE * _ui_scale)), 1)
	_label.add_theme_font_size_override("font_size", _font_size)
	_tail.polygon = PackedVector2Array([
		Vector2(0, 0), Vector2(_px(TAIL_SIZE), 0), Vector2(_px(TAIL_SIZE) * 0.5, _px(TAIL_SIZE))])
	_style.set_corner_radius_all(maxi(int(round(12.0 * _ui_scale)), 1))
	_style.shadow_size = maxi(int(round(5.0 * _ui_scale)), 1)
	_style.content_margin_left = _px(12.0)
	_style.content_margin_right = _px(12.0)
	_style.content_margin_top = _px(8.0)
	_style.content_margin_bottom = _px(8.0)


# 设计像素 → 当前画布像素
func _px(v: float) -> float:
	return v * _ui_scale


## 显示/续期一句台词（receiver 的 show_dialog 命令转发到这里）。
func show_dialog(text: String, duration: float = 0.0) -> void:
	if not _usable:
		return   # setup 未成功（模型没加载等），忽略冒泡请求
	text = text.strip_edges()
	if text.is_empty():
		hide_dialog()
		return
	_duration = maxf(0.0, duration)
	if text == _visible_text and _bubble.visible:
		return   # 同一句话续期（说完话转自动淡出），不重播弹入
	_visible_text = text
	_label.text = text
	_layout_text(text)
	_sync_size()
	_bubble.visible = true
	if _fade_tween != null and _fade_tween.is_valid():
		_fade_tween.kill()
	_bubble.modulate.a = 0.0
	_bubble.scale = Vector2(0.5, 0.5)
	_fade_tween = create_tween().set_parallel(true)
	_fade_tween.tween_property(_bubble, "modulate:a", 1.0, FADE_SEC)
	_fade_tween.tween_property(_bubble, "scale", Vector2.ONE, 0.24) \
		.set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)


## 立即淡出（receiver 的 hide_dialog 命令 / 自动淡出到点）。
func hide_dialog() -> void:
	_duration = 0.0
	_visible_text = ""
	if _bubble == null or not _bubble.visible:
		return
	if _fade_tween != null and _fade_tween.is_valid():
		_fade_tween.kill()
	_fade_tween = create_tween()
	_fade_tween.tween_property(_bubble, "modulate:a", 0.0, FADE_SEC)
	_fade_tween.tween_callback(_bubble.hide)


func _process(delta: float) -> void:
	if _visible_text.is_empty() or _bubble == null:
		return
	if _duration > 0.0:
		_duration -= delta
		if _duration <= 0.0:
			hide_dialog()
			return
	var anchor := _head_anchor()
	if anchor == Vector3.INF or _camera == null or _camera.is_position_behind(anchor):
		_bubble.visible = false
		return
	if not _bubble.visible:
		_bubble.visible = true
	_sync_size()
	# 气泡底边中心对齐锚点（尾巴尖恰好指向头顶）；左右/上下钳在画布内
	var screen := _camera.unproject_position(anchor)
	var half := _bubble.size.x * 0.5
	var canvas := size
	var min_x := half + _px(EDGE_MARGIN)
	var min_y := _bubble.size.y + _px(EDGE_MARGIN)
	screen.x = clampf(screen.x, min_x, maxf(min_x, canvas.x - half - _px(EDGE_MARGIN)))
	screen.y = clampf(screen.y, min_y,
		maxf(min_y, canvas.y - _px(TAIL_SIZE) - _px(EDGE_MARGIN)))
	_bubble.position = Vector2(screen.x - half, screen.y - _bubble.size.y)


## 头顶锚点世界坐标：头部骨骼全局位置向上偏移；骨骼尚未就绪返回 INF。
func _head_anchor() -> Vector3:
	if _skeleton == null or not _skeleton.is_inside_tree():
		return Vector3.INF
	if _head_bone < 0:
		for bone_name in HEAD_BONES:
			_head_bone = _skeleton.find_bone(bone_name)
			if _head_bone >= 0:
				break
	if _head_bone < 0:
		return Vector3.INF
	return _skeleton.to_global(_skeleton.get_bone_global_pose(_head_bone).origin) \
		+ Vector3.UP * ANCHOR_UP


## 面板包住文本自适应尺寸；尾巴挂在面板正下方，整体计入 _bubble 高度，
## pivot 设在底部中心（弹入动画从锚点长出来）。
func _sync_size() -> void:
	var panel_size := _panel.get_minimum_size()
	_panel.size = panel_size
	_bubble.size = Vector2(panel_size.x, panel_size.y + _px(TAIL_SIZE))
	_tail.position = Vector2(_bubble.size.x * 0.5 - _px(TAIL_SIZE) * 0.5, panel_size.y - _px(3.0))
	_bubble.pivot_offset = Vector2(_bubble.size.x * 0.5, _bubble.size.y)


## 折行宽度：按最长行量宽，超过画布比例上限则固定宽度自动折行。
func _layout_text(text: String) -> void:
	var max_line := 0.0
	for line in text.split("\n"):
		var width := 0.0
		if _font != null:
			width = _font.get_string_size(
				line, HORIZONTAL_ALIGNMENT_LEFT, -1, _font_size).x
		else:
			width = line.length() * float(_font_size)
		max_line = maxf(max_line, width)
	var max_width := size.x * MAX_WIDTH_RATIO
	if max_width < _px(MIN_WIDTH):
		max_width = _px(FALLBACK_MAX_WIDTH)
	_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_label.custom_minimum_size = Vector2(clampf(max_line, _px(MIN_WIDTH), max_width), 0.0)


static func _load_cjk_font() -> FontFile:
	for path in FONT_CANDIDATES:
		if not FileAccess.file_exists(path):
			continue
		var font := FontFile.new()
		if font.load_dynamic_font(path) == OK:
			return font
	return null
