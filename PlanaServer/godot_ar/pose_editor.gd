extends Node3D

## 姿势调试编辑器（独立场景，不影响 AR 主流程）。
## 启动：仓库根目录 `python run_pose_editor.py`，或
##   PlanaServer/engine/Godot_v4.7.2-stable_win64.exe --path PlanaServer/godot_ar res://pose_editor.tscn
##
## 功能：
##  • 22 个映射关节（ardy_motion_client.BONE_MAP）处绘制 XYZ 旋转轴 gizmo
##    （红X/绿Y/蓝Z，无深度测试，透过身体可见），左键点击屏幕距离最近的关节选中；
##  • 右侧面板用 SpinBox 以"相对 rest 的局部欧拉角（度）"驱动各关节的主目标
##    DEF 骨；附属目标（ORG-*/MCH-*/EXTRA）经 ArdyMotionClient.sync_from_primary_
##    targets 同步到与主目标一致的全局旋转（与播放路径共用同一套锚点表）；
##  • 根位移（米，ardy 单位）作用于 MotionAnchor，整体旋转在导出时叠加进数据；
##  • 保存 npz：反解 R_T = G_T·G_S⁻¹·R_swing⁻¹ + cskel27 FK 的 posed_joints，
##    格式与 ardy generate.py 一致（PoseNpzExporter），可直接 play_npz /
##    load_npz_loop 回放，或丢给 visualize.py 查看；
##  • 回放校验：把当前姿势写成临时 npz 后用 load_npz_loop 播放，验证数据经过
##    完整重定向管线（含腿部 IK）后的效果；"播放 npz…"可打开任意 ardy npz 对照。
##
## 视角：左键选关节，右键拖动旋转视角，滚轮缩放，中键拖动平移，Esc 退出。

const PREVIEW_PATH := "user://pose_editor_preview.npz"
const GIZMO_LEN := 0.06           # 常态轴长（世界米）
const GIZMO_LEN_SELECTED := 0.11  # 选中关节轴长
const PICK_RADIUS_PX := 32.0      # 关节点选半径（屏幕像素）
const AXIS_DIRS := [Vector3.RIGHT, Vector3.UP, Vector3.BACK]   # 局部 X/Y/Z
const DRAG_HIT_PX := 14.0         # 轴手柄抓取半径（屏幕像素）
const CIRCLE_SEGS := 24           # 旋转圈分段数
const RING_ALPHA_DIM := 0.22      # 未选中关节旋转圈的透明度
const RING_ALPHA_SEL := 0.6       # 选中关节旋转圈的透明度
const RING_ALPHA_HOT := 0.95      # 正在拖拽的轴的旋转圈透明度

const UNDO_LIMIT := 64            # 撤销栈深度
const UNDO_COALESCE_MSEC := 800   # SpinBox 连续微调合并为一步撤销的时间窗

const CskelLib := preload("res://ardy_cskel27.gd")
const ExporterLib := preload("res://pose_npz_exporter.gd")

const COL_X := Color(0.95, 0.25, 0.25)
const COL_Y := Color(0.3, 0.95, 0.3)
const COL_Z := Color(0.35, 0.55, 1.0)
const COL_WIRE := Color(1, 1, 1, 0.25)
const COL_SEL_X := Color(1.0, 0.55, 0.1)
const COL_SEL_Y := Color(0.7, 1.0, 0.1)
const COL_SEL_Z := Color(0.8, 0.75, 1.0)

var stage: ModelStage
var client: ArdyMotionClient
var skeleton: Skeleton3D

# 编辑状态：关节欧拉增量（弧度，主目标骨局部、相对 rest）；根位移（米，ardy 单位）；
# 整体旋转（弧度，导出时叠加进各骨 R_T 并决定 heading）。
var _joint_euler := {}
var _root_pos := Vector3.ZERO
var _root_rot := Vector3.ZERO

var _edit_joints: Array = []      # 可编辑 src 名（BONE_MAP 键序）
var _prim_of := {}                # src 名 -> 主目标骨 g_idx
var _prim_bones := {}             # 主目标 g_idx -> src 名（连线查找用）
var _selected := -1               # _edit_joints 索引；-1 = 未选中
var _previewing := false
var _factor := 1.0                # ardy 米 -> 世界米的根位移比例

# gizmo 轴拖拽（Blender 式）：抓取选中关节的轴手柄，鼠标位移沿"绕轴正转的屏幕
# 切线"投影成角度，捕获鼠标下可无限拖拽，松开左键结束
var _drag_axis := -1              # 正在拖拽的轴（0/1/2 = 局部 X/Y/Z）；-1 = 无
var _drag_acc := 0.0              # 累计角（弧度）
var _drag_applied := 0.0          # 已应用到骨骼的累计角
var _drag_t := Vector2.ZERO       # 绕轴正转在关节处的屏幕切线（单位向量）
var _drag_rpx := 100.0            # 旋转半径（屏幕像素），决定灵敏度
var _drag_axis_w := Vector3.ZERO  # 抓取时的世界轴方向（局部轴旋转下拖拽期间固定）
var _drag_v0 := Vector3.ZERO      # 抓取参考方向（⊥ 轴，拖拽弧线起点）
var _drag_origin := Vector3.ZERO  # 抓取时关节世界位置

# 撤销/恢复：整姿势快照栈（各关节欧拉 + 根位移/整体旋转）。SpinBox 的连续
# 微调按合并键+时间窗算一步；gizmo 拖拽开始时记一步（不合并）。
var _undo_stack: Array = []
var _redo_stack: Array = []
var _last_edit_key := ""
var _last_edit_msec := -100000

# 相机轨道
var _cam_yaw := 0.5
var _cam_pitch := 0.25
var _cam_dist := 2.1
var _cam_target := Vector3(0, 0.72, 0)

var _camera: Camera3D
var _gizmo_mesh: ImmediateMesh
var _panel: PanelContainer
var _joint_list: ItemList
var _rot_boxes: Array = []        # 选中关节的 X/Y/Z SpinBox
var _pos_boxes: Array = []        # 根位移 X/Y/Z SpinBox
var _rot_root_boxes: Array = []   # 整体旋转 Yaw/Pitch/Roll SpinBox
var _status: Label
var _ui_refreshing := false


func _ready() -> void:
	# 项目本身是竖屏流媒体配置（720×1280 + canvas_items 拉伸），编辑器是桌面
	# 调试工具：禁用内容缩放按 1:1 像素布局，窗口横屏、支持任意比例拉伸
	get_window().content_scale_mode = Window.CONTENT_SCALE_MODE_DISABLED
	get_window().content_scale_aspect = Window.CONTENT_SCALE_ASPECT_EXPAND
	get_window().size = Vector2i(1500, 900)
	get_window().move_to_center()
	get_window().title = "Plana Pose Editor"

	_setup_environment()
	_camera = Camera3D.new()
	add_child(_camera)

	stage = ModelStage.new()
	stage.setup(self)
	if stage.load_scene() == null:
		push_error("PoseEditor: 模型加载失败: %s" % stage.last_error)
		return
	skeleton = stage.skeleton
	_factor = ModelStage.TARGET_MODEL_HEIGHT / ArdyMotionClient.ARDY_HUMAN_HEIGHT

	client = ArdyMotionClient.new()
	client.setup(skeleton, stage)
	client.head_clamp_enabled = false   # 编辑器导出/回放不做头部限位，保证往返一致

	_edit_joints.assign(ArdyMotionClient.BONE_MAP.keys())
	for src_name in _edit_joints:
		var prim: int = client._primary_of_src[client.SOURCE_NAMES.find(src_name)]
		_prim_of[src_name] = prim
		if prim >= 0:
			_prim_bones[prim] = src_name
		_joint_euler[src_name] = Vector3.ZERO

	_setup_gizmo()
	_build_ui()
	_apply_all()
	_update_root_visual()


# ---------------------------------------------------------------- 场景搭建 ----

func _setup_environment() -> void:
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.13, 0.13, 0.16)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.7, 0.7, 0.75)
	env.ambient_light_energy = 0.7
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-45, 30, 0)
	add_child(sun)


func _setup_gizmo() -> void:
	_gizmo_mesh = ImmediateMesh.new()
	var mi := MeshInstance3D.new()
	mi.name = "PoseGizmo"
	mi.mesh = _gizmo_mesh
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.vertex_color_use_as_albedo = true
	mat.no_depth_test = true          # 轴透过身体可见（调试工具宁可见勿遮挡）
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA   # 旋转圈半透明
	mat.render_priority = 10
	mi.material_override = mat
	add_child(mi)


func _build_ui() -> void:
	var layer := CanvasLayer.new()
	add_child(layer)
	_panel = PanelContainer.new()
	_panel.custom_minimum_size = Vector2(344, 0)
	_panel.set_anchors_preset(Control.PRESET_RIGHT_WIDE)
	_panel.offset_left = -344.0
	_panel.offset_right = -6.0
	_panel.offset_top = 6.0
	_panel.offset_bottom = -6.0
	layer.add_child(_panel)

	var margin := MarginContainer.new()
	for m in ["margin_left", "margin_right", "margin_top", "margin_bottom"]:
		margin.add_theme_constant_override(m, 8)
	_panel.add_child(margin)
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 4)
	margin.add_child(box)

	var title := Label.new()
	title.text = "姿势编辑器（ardy npz 导出）"
	title.add_theme_font_size_override("font_size", 16)
	box.add_child(title)

	box.add_child(_mklabel("关节（左键点模型或列表选择）"))
	_joint_list = ItemList.new()
	_joint_list.custom_minimum_size = Vector2(0, 170)
	_joint_list.size_flags_vertical = Control.SIZE_EXPAND_FILL
	for i in _edit_joints.size():
		var src_name: String = _edit_joints[i]
		var prim: int = _prim_of[src_name]
		var target := "（缺失）" if prim < 0 else skeleton.get_bone_name(prim)
		_joint_list.add_item("%s → %s" % [src_name, target])
	_joint_list.item_selected.connect(func(idx: int): _select(idx))
	box.add_child(_joint_list)

	box.add_child(_mklabel("旋转（度，相对 rest 局部轴）"))
	var rot_grid := GridContainer.new()
	rot_grid.columns = 2
	box.add_child(rot_grid)
	for axis in ["X", "Y", "Z"]:
		rot_grid.add_child(_mklabel(axis))
		var sb := _mkspin(-180.0, 180.0, 0.5, 0.0, 96.0)
		sb.value_changed.connect(func(v: float): _on_rot_changed(v, sb))
		rot_grid.add_child(sb)
		_rot_boxes.append(sb)

	box.add_child(HSeparator.new())
	box.add_child(_mklabel("根位移（米，ardy 单位；作用于 MotionAnchor）"))
	var pos_grid := GridContainer.new()
	pos_grid.columns = 2
	box.add_child(pos_grid)
	for axis in ["X", "Y", "Z"]:
		pos_grid.add_child(_mklabel(axis))
		var sb := _mkspin(-2.0, 2.0, 0.01, 0.0, 96.0)
		sb.value_changed.connect(func(v: float): _on_root_pos_changed(v, sb))
		pos_grid.add_child(sb)
		_pos_boxes.append(sb)

	box.add_child(_mklabel("整体旋转（度；导出时叠加进所有骨并决定 heading）"))
	var rr_grid := GridContainer.new()
	rr_grid.columns = 2
	box.add_child(rr_grid)
	for axis in ["Yaw", "Pitch", "Roll"]:
		rr_grid.add_child(_mklabel(axis))
		var sb := _mkspin(-180.0, 180.0, 0.5, 0.0, 96.0)
		sb.value_changed.connect(func(v: float): _on_root_rot_changed(v, sb))
		rr_grid.add_child(sb)
		_rot_root_boxes.append(sb)

	var btn_row1 := HBoxContainer.new()
	btn_row1.add_theme_constant_override("separation", 6)
	box.add_child(btn_row1)
	btn_row1.add_child(_mkbtn("重置此关节", func(): _reset_joint()))
	btn_row1.add_child(_mkbtn("重置全部", func(): _reset_all()))

	var btn_row2 := HBoxContainer.new()
	btn_row2.add_theme_constant_override("separation", 6)
	box.add_child(btn_row2)
	btn_row2.add_child(_mkbtn("保存 npz…", func(): _open_save_dialog()))
	btn_row2.add_child(_mkbtn("回放校验", func(): _on_preview_pressed()))

	var btn_row3 := HBoxContainer.new()
	btn_row3.add_theme_constant_override("separation", 6)
	box.add_child(btn_row3)
	btn_row3.add_child(_mkbtn("播放 npz…", func(): _open_load_dialog()))
	btn_row3.add_child(_mkbtn("停止回放", func(): _stop_preview()))

	_status = Label.new()
	_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_status.custom_minimum_size = Vector2(0, 56)
	_status.add_theme_font_size_override("font_size", 12)
	box.add_child(_status)
	_set_status("左键选关节/抓轴拖转 | 右键旋转视角 | 滚轮缩放 | 中键平移 | Ctrl+Z 撤销 / Ctrl+Y 恢复 | Esc 退出")


func _mklabel(text: String) -> Label:
	var l := Label.new()
	l.text = text
	return l


func _mkspin(min_v: float, max_v: float, step: float, value: float, width: float) -> SpinBox:
	var sb := SpinBox.new()
	sb.min_value = min_v
	sb.max_value = max_v
	sb.step = step
	sb.value = value
	sb.custom_minimum_size = Vector2(width, 0)
	return sb


func _mkbtn(text: String, on_pressed: Callable) -> Button:
	var b := Button.new()
	b.text = text
	b.pressed.connect(on_pressed)
	b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	return b


# ---------------------------------------------------------------- 每帧驱动 ----

func _process(delta: float) -> void:
	if _previewing and client != null:
		client.process_motion(delta)
	_update_camera()
	if skeleton != null:
		_rebuild_gizmo()


func _update_camera() -> void:
	var dir := Vector3(cos(_cam_pitch) * sin(_cam_yaw), sin(_cam_pitch),
		cos(_cam_pitch) * cos(_cam_yaw))
	_camera.position = _cam_target + dir * _cam_dist
	_camera.look_at(_cam_target)


func _rebuild_gizmo() -> void:
	var im := _gizmo_mesh
	im.clear_surfaces()
	im.surface_begin(Mesh.PRIMITIVE_LINES)
	# 关节连线：沿骨架父链连到最近的另一个编辑关节（真实骨架层级）
	for src_name in _edit_joints:
		var prim: int = _prim_of[src_name]
		if prim < 0:
			continue
		var p := skeleton.get_bone_parent(prim)
		while p >= 0:
			if _prim_bones.has(p):
				_line(_bone_world_pos(prim), _bone_world_pos(p), COL_WIRE)
				break
			p = skeleton.get_bone_parent(p)
	# 每个关节的三轴 = 主目标骨当前全局基（骨架系→世界）
	for i in _edit_joints.size():
		var src_name: String = _edit_joints[i]
		var prim: int = _prim_of[src_name]
		if prim < 0:
			continue
		var xf: Transform3D = skeleton.global_transform * skeleton.get_bone_global_pose(prim)
		var sel := i == _selected
		var axis_len := GIZMO_LEN_SELECTED if sel else GIZMO_LEN
		_axis(xf, Vector3.RIGHT, COL_SEL_X if sel else COL_X, axis_len)
		_axis(xf, Vector3.UP, COL_SEL_Y if sel else COL_Y, axis_len)
		_axis(xf, Vector3.BACK, COL_SEL_Z if sel else COL_Z, axis_len)
		# 旋转圈：每根轴一个以关节为圆心、位于轴垂直平面的圆（半径 = 轴长）
		var ring_alpha := RING_ALPHA_SEL if sel else RING_ALPHA_DIM
		for a in 3:
			var axis_w: Vector3 = (xf.basis * AXIS_DIRS[a]).normalized()
			var base: Color = [COL_X, COL_Y, COL_Z][a]
			var hot := sel and a == _drag_axis
			var alpha := RING_ALPHA_HOT if hot else ring_alpha
			_circle(xf.origin, axis_w, axis_len, Color(base.r, base.g, base.b, alpha))
	# 拖拽弧线：从抓取参考方向扫到当前累计角（Blender 式旋转反馈）
	if _drag_axis >= 0:
		_drag_arc()
	im.surface_end()


func _axis(xf: Transform3D, axis: Vector3, color: Color, length: float) -> void:
	var dir := (xf.basis * axis).normalized()
	_line(xf.origin, xf.origin + dir * length, color)


## 以 center 为圆心、axis 为法向的旋转圈（半径 = 对应轴长）
func _circle(center: Vector3, axis: Vector3, radius: float, color: Color) -> void:
	var u := axis.cross(Vector3.UP)
	if u.length() < 1e-4:
		u = axis.cross(Vector3.RIGHT)
	u = u.normalized()
	var w := axis.cross(u).normalized()
	var prev := center + u * radius
	for s in range(1, CIRCLE_SEGS + 1):
		var ang := TAU * s / CIRCLE_SEGS
		var p := center + (u * cos(ang) + w * sin(ang)) * radius
		_line(prev, p, color)
		prev = p


## 拖拽中扫过的弧线：绕固定的抓取轴，从参考方向 _drag_v0 扫到 _drag_acc。
## 局部轴旋转下抓取轴的世界方向在拖拽期间不变，弧线平面稳定。
func _drag_arc() -> void:
	if absf(_drag_acc) < 1e-4:
		return
	var w := _drag_axis_w.cross(_drag_v0).normalized()
	var steps := maxi(int(absf(_drag_acc) * 180.0 / PI / 4.0), 2)   # 约 4° 一段
	var prev := _drag_origin + _drag_v0 * GIZMO_LEN_SELECTED
	for s in range(1, steps + 1):
		var t := _drag_acc * s / steps
		var p := _drag_origin + (_drag_v0 * cos(t) + w * sin(t)) * GIZMO_LEN_SELECTED
		_line(prev, p, Color(1, 1, 1, 0.95))
		prev = p


func _line(a: Vector3, b: Vector3, color: Color) -> void:
	_gizmo_mesh.surface_set_color(color)
	_gizmo_mesh.surface_add_vertex(a)
	_gizmo_mesh.surface_set_color(color)
	_gizmo_mesh.surface_add_vertex(b)


func _bone_world_pos(prim: int) -> Vector3:
	return skeleton.global_transform * skeleton.get_bone_global_pose(prim).origin


# ---------------------------------------------------------------- 交互输入 ----

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and event.keycode == KEY_ESCAPE:
		if _drag_axis >= 0:
			_end_drag()
		else:
			get_tree().quit()
		return
	var mb := event as InputEventMouseButton
	if mb != null and skeleton != null:
		if mb.button_index == MOUSE_BUTTON_LEFT:
			if mb.pressed:
				# 先试抓选中关节的轴手柄（Blender 式拖转），没抓到再点选关节
				if _try_begin_drag(mb.position):
					Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
				else:
					_select(_pick_joint(mb.position))
			elif _drag_axis >= 0:
				_end_drag()
		elif mb.pressed and mb.button_index == MOUSE_BUTTON_WHEEL_UP:
			_cam_dist = maxf(_cam_dist * 0.9, 0.4)
		elif mb.pressed and mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			_cam_dist = minf(_cam_dist * 1.1, 8.0)
	var mm := event as InputEventMouseMotion
	if mm != null:
		if _drag_axis >= 0:
			_drag_acc += mm.relative.dot(_drag_t) / _drag_rpx
			_drag_apply()
		elif mm.button_mask & MOUSE_BUTTON_MASK_RIGHT:
			_cam_yaw -= mm.relative.x * 0.008
			_cam_pitch = clampf(_cam_pitch + mm.relative.y * 0.008, -1.4, 1.4)
		elif mm.button_mask & MOUSE_BUTTON_MASK_MIDDLE:
			var cam := get_viewport().get_camera_3d()
			if cam != null:
				var right := cam.global_transform.basis.x
				var up := cam.global_transform.basis.y
				_cam_target += (-right * mm.relative.x + up * mm.relative.y) \
					* _cam_dist * 0.0016


func _input(event: InputEvent) -> void:
	# 撤销/恢复快捷键在 _input 里拦（先于 GUI）：SpinBox 获得焦点时 Ctrl+Z
	# 会被 LineEdit 拿去当文本撤销，姿势撤销必须优先
	if event is InputEventKey and event.pressed and event.ctrl_pressed:
		if event.keycode == KEY_Z:
			if event.shift_pressed:
				_do_redo()   # Ctrl+Shift+Z 也恢复（与常见编辑器一致）
			else:
				_do_undo()
			get_viewport().set_input_as_handled()
			return
		if event.keycode == KEY_Y:
			_do_redo()
			get_viewport().set_input_as_handled()
			return
	# 拖拽中鼠标移到面板上释放时事件会被 GUI 吃掉（收不到 _unhandled_input），
	# 在 _input 里兜底结束拖拽
	if _drag_axis >= 0 and event is InputEventMouseButton \
			and event.button_index == MOUSE_BUTTON_LEFT and not event.pressed:
		_end_drag()


func _end_drag() -> void:
	_drag_axis = -1
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE


# ------------------------------------------------ gizmo 轴拖转（Blender 式） ----

## 试图抓取选中关节的某根轴手柄：命中返回 true 并进入拖拽状态。轴的世界方向 =
## 主目标骨当前全局基的轴（与 gizmo 红绿蓝一致）；抓取段从轴的 30% 处起，靠关节
## 中心的点击留给关节选择。
func _try_begin_drag(screen_pos: Vector2) -> bool:
	if _selected < 0 or skeleton == null:
		return false
	var prim: int = _prim_of[_edit_joints[_selected]]
	if prim < 0:
		return false
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return false
	var xf: Transform3D = skeleton.global_transform * skeleton.get_bone_global_pose(prim)
	var o_s: Vector2 = cam.unproject_position(xf.origin)
	var best := -1
	var best_d := DRAG_HIT_PX
	for a in 3:
		var dir_w: Vector3 = (xf.basis * AXIS_DIRS[a]).normalized()
		var inner: Vector3 = xf.origin + dir_w * GIZMO_LEN_SELECTED * 0.3
		var tip: Vector3 = xf.origin + dir_w * GIZMO_LEN_SELECTED
		if cam.is_position_behind(tip):
			continue
		var d := _px_dist_to_seg(screen_pos, cam.unproject_position(inner),
			cam.unproject_position(tip))
		if d < best_d:
			best_d = d
			best = a
	if best < 0:
		return false
	# 绕轴正转在关节处的屏幕切线与半径像素：角度 = 位移在切线上的投影 / 半径
	var axis_w: Vector3 = (xf.basis * AXIS_DIRS[best]).normalized()
	var view: Vector3 = xf.origin - cam.global_position
	var v0 := axis_w.cross(view)
	if v0.length() < 1e-4:   # 轴与视线近平行时退化，换相机上向量兜底
		v0 = axis_w.cross(cam.global_transform.basis.y)
	v0 = v0.normalized()
	var r_world := 0.18
	var edge_s := cam.unproject_position(xf.origin + v0 * r_world)
	_drag_rpx = maxf(edge_s.distance_to(o_s), 24.0)
	var t_w := axis_w.cross(v0)   # v0 端点绕轴正转的一阶方向（符号自动正确）
	var t_s: Vector2 = cam.unproject_position(xf.origin + t_w * r_world) - o_s
	if t_s.length() < 1e-3:
		return false
	_drag_t = t_s.normalized()
	_drag_axis_w = axis_w
	_drag_v0 = v0
	_drag_origin = xf.origin
	_drag_acc = 0.0
	_drag_applied = 0.0
	_push_undo()   # 一次拖拽 = 一步撤销（快照拖拽前姿势，不合并）
	_drag_axis = best
	return true


## 把累计拖拽角应用到骨骼：局部姿势右乘绕局部轴的旋转 = 绕骨自身当前轴
## （gizmo 显示的那根）旋转，子骨跟随；再反解欧拉增量保持数值栏同源。
func _drag_apply() -> void:
	var d_theta: float = _drag_acc - _drag_applied
	if absf(d_theta) < 1e-7:
		return
	_drag_applied = _drag_acc
	var src_name: String = _edit_joints[_selected]
	var prim: int = _prim_of[src_name]
	var new_local := Basis(skeleton.get_bone_pose_rotation(prim)) \
		* Basis(AXIS_DIRS[_drag_axis], d_theta)
	skeleton.set_bone_pose_rotation(prim, new_local.get_rotation_quaternion().normalized())
	var e: Vector3 = (skeleton.get_bone_rest(prim).basis.inverse() * new_local).get_euler()
	_joint_euler[src_name] = e
	client.sync_from_primary_targets()
	_ui_refreshing = true
	for i in 3:
		_rot_boxes[i].set_value(rad_to_deg(e[i]))
	_ui_refreshing = false


func _px_dist_to_seg(p: Vector2, a: Vector2, b: Vector2) -> float:
	var ab := b - a
	var t := clampf((p - a).dot(ab) / maxf(ab.length_squared(), 1e-6), 0.0, 1.0)
	return p.distance_to(a + ab * t)


# ---------------------------------------------------------------- 撤销/恢复 ----

func _capture_state() -> Dictionary:
	return {"joints": _joint_euler.duplicate(), "root_pos": _root_pos, "root_rot": _root_rot}


func _restore_state(s: Dictionary) -> void:
	_joint_euler = s.joints.duplicate()
	_root_pos = s.root_pos
	_root_rot = s.root_rot
	_apply_all()
	_update_root_visual()
	_refresh_edit_ui()


## 记录一步撤销（快照当前状态）。key 非空时按"同键+时间窗"合并连续微调；
## 空 key 表示独立一步（如 gizmo 拖拽、重置）。
func _push_undo(key: String = "") -> void:
	var now := Time.get_ticks_msec()
	if key != "" and key == _last_edit_key and now - _last_edit_msec < UNDO_COALESCE_MSEC:
		_last_edit_msec = now
		return
	_last_edit_key = key
	_last_edit_msec = now
	_undo_stack.append(_capture_state())
	if _undo_stack.size() > UNDO_LIMIT:
		_undo_stack.pop_front()
	_redo_stack.clear()


func _do_undo() -> void:
	if _previewing:
		_set_status("回放中不可撤销，先停止回放")
		return
	if _undo_stack.is_empty():
		_set_status("没有可撤销的操作")
		return
	_redo_stack.append(_capture_state())
	_restore_state(_undo_stack.pop_back())
	_set_status("已撤销（还可撤销 %d 步 / 恢复 %d 步）" % [_undo_stack.size(), _redo_stack.size()])


func _do_redo() -> void:
	if _previewing:
		_set_status("回放中不可恢复，先停止回放")
		return
	if _redo_stack.is_empty():
		_set_status("没有可恢复的操作")
		return
	_undo_stack.append(_capture_state())
	_restore_state(_redo_stack.pop_back())
	_set_status("已恢复（还可撤销 %d 步 / 恢复 %d 步）" % [_undo_stack.size(), _redo_stack.size()])


## 撤销/恢复后把全部数值栏刷新回当前状态
func _refresh_edit_ui() -> void:
	_ui_refreshing = true
	for i in _pos_boxes.size():
		_pos_boxes[i].set_value(_root_pos[i])
	for i in _rot_root_boxes.size():
		_rot_root_boxes[i].set_value(rad_to_deg(_root_rot[i]))
	if _selected >= 0:
		var e: Vector3 = _joint_euler[_edit_joints[_selected]]
		for i in 3:
			_rot_boxes[i].set_value(rad_to_deg(e[i]))
	_ui_refreshing = false


func _pick_joint(screen_pos: Vector2) -> int:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return -1
	var best := -1
	var best_d := PICK_RADIUS_PX
	for i in _edit_joints.size():
		var prim: int = _prim_of[_edit_joints[i]]
		if prim < 0:
			continue
		var wp := _bone_world_pos(prim)
		if cam.is_position_behind(wp):
			continue
		var d := cam.unproject_position(wp).distance_to(screen_pos)
		if d < best_d:
			best_d = d
			best = i
	return best


# ---------------------------------------------------------------- 姿势编辑 ----

func _select(idx: int) -> void:
	_selected = idx
	_ui_refreshing = true
	if idx >= 0 and _joint_list != null and not _joint_list.is_selected(idx):
		_joint_list.select(idx)
	for i in _rot_boxes.size():
		var v := 0.0
		if idx >= 0:
			v = rad_to_deg(_joint_euler[_edit_joints[idx]][i])
		_rot_boxes[i].set_value(v)
	_ui_refreshing = false
	if idx >= 0:
		var src_name: String = _edit_joints[idx]
		var prim: int = _prim_of[src_name]
		var target := "（缺失）" if prim < 0 else skeleton.get_bone_name(prim)
		_set_status("选中 %s → %s" % [src_name, target])


func _on_rot_changed(value: float, sb: SpinBox) -> void:
	if _ui_refreshing or _selected < 0 or _previewing:
		return
	var src_name: String = _edit_joints[_selected]
	var axis: int = _rot_boxes.find(sb)
	_push_undo("rot:%s:%d" % [src_name, axis])
	var e: Vector3 = _joint_euler[src_name]
	e[axis] = deg_to_rad(value)
	_joint_euler[src_name] = e
	_apply_joint(src_name)
	client.sync_from_primary_targets()


func _on_root_pos_changed(value: float, sb: SpinBox) -> void:
	if _ui_refreshing or _previewing:
		return
	_push_undo("pos:%d" % _pos_boxes.find(sb))
	_root_pos[_pos_boxes.find(sb)] = value
	_update_root_visual()


func _on_root_rot_changed(value: float, sb: SpinBox) -> void:
	if _ui_refreshing or _previewing:
		return
	_push_undo("rrot:%d" % _rot_root_boxes.find(sb))
	_root_rot[_rot_root_boxes.find(sb)] = deg_to_rad(value)
	_update_root_visual()


## 关节欧拉增量 -> 主目标骨局部姿势（rest 局部 × 欧拉增量，绕骨自身当前轴旋转）
func _apply_joint(src_name: String) -> void:
	var prim: int = _prim_of[src_name]
	if prim < 0:
		return
	var e: Vector3 = _joint_euler[src_name]
	skeleton.set_bone_pose_rotation(prim, (skeleton.get_bone_rest(prim).basis
		* Basis.from_euler(e)).get_rotation_quaternion().normalized())


func _apply_all() -> void:
	for src_name in _edit_joints:
		_apply_joint(src_name)
	client.sync_from_primary_targets()


func _reset_joint() -> void:
	if _selected < 0 or _previewing:
		return
	var src_name: String = _edit_joints[_selected]
	_push_undo("reset:" + src_name)
	_joint_euler[src_name] = Vector3.ZERO
	_apply_joint(src_name)
	client.sync_from_primary_targets()
	_select(_selected)


func _reset_all() -> void:
	if _previewing:
		return
	_push_undo("reset_all")
	for src_name in _edit_joints:
		_joint_euler[src_name] = Vector3.ZERO
	_apply_joint_all_only()
	client.sync_from_primary_targets()
	if _selected >= 0:
		_select(_selected)


func _apply_joint_all_only() -> void:
	for src_name in _edit_joints:
		_apply_joint(src_name)


func _update_root_visual() -> void:
	if stage == null or _previewing:
		return
	stage.set_model_rotation(_root_rot)
	stage.set_motion_offset(_root_pos * _factor)


func _set_status(text: String) -> void:
	if _status != null:
		_status.text = text


# ------------------------------------------------------------ npz 保存/回放 ----

func _write_pose_npz(path: String, frames: int = ExporterLib.DEFAULT_FRAMES) -> Error:
	if _previewing:
		_stop_preview()
	# 反解出的 R_T 再左乘整体旋转（世界系叠加，heading 由 R_T(Hips) 的 +Z 推出）
	var rots: Array = client.export_source_rotations()
	var root_rot := Basis.from_euler(_root_rot)
	for i in rots.size():
		rots[i] = (root_rot * Basis(rots[i])).get_rotation_quaternion().normalized()
	var world_root: Vector3 = Vector3(0, CskelLib.ROOT_Y, 0) \
		+ Basis(Vector3.UP, _root_rot.y) * _root_pos
	return ExporterLib.save_pose_npz(path, rots, world_root, 20.0, "pose_editor", frames)


func _default_dir() -> String:
	var motions := ProjectSettings.globalize_path("res://..") + "/motions"
	if DirAccess.dir_exists_absolute(motions):
		return motions
	return ProjectSettings.globalize_path("res://")


func _open_save_dialog() -> void:
	var dlg := FileDialog.new()
	dlg.file_mode = FileDialog.FILE_MODE_SAVE_FILE
	dlg.access = FileDialog.ACCESS_FILESYSTEM
	dlg.filters = PackedStringArray(["*.npz ; ardy motion npz"])
	dlg.current_dir = _default_dir()
	var t := Time.get_datetime_dict_from_system()
	dlg.current_file = "pose_%04d%02d%02d_%02d%02d%02d.npz" % [t.year, t.month, t.day,
		t.hour, t.minute, t.second]
	dlg.file_selected.connect(func(path: String):
		var err := _write_pose_npz(path)
		_set_status("已保存 %s（%s）" % [path, "成功" if err == OK else "失败 %d" % err])
		dlg.queue_free())
	dlg.canceled.connect(func(): dlg.queue_free())
	add_child(dlg)
	dlg.popup_centered(Vector2i(760, 520))


func _open_load_dialog() -> void:
	var dlg := FileDialog.new()
	dlg.file_mode = FileDialog.FILE_MODE_OPEN_FILE
	dlg.access = FileDialog.ACCESS_FILESYSTEM
	dlg.filters = PackedStringArray(["*.npz ; ardy motion npz"])
	dlg.current_dir = _default_dir()
	dlg.file_selected.connect(func(path: String):
		if _previewing:
			_stop_preview()
		stage.set_model_rotation(Vector3.ZERO)
		if client.load_npz_loop(path):
			_previewing = true
			_set_status("回放 %s（编辑被暂停，停止回放后恢复）" % path)
		else:
			_set_status("npz 解析失败：%s" % path)
		dlg.queue_free())
	dlg.canceled.connect(func(): dlg.queue_free())
	add_child(dlg)
	dlg.popup_centered(Vector2i(760, 520))


## 回放校验：当前姿势 -> 临时 npz -> load_npz_loop（完整重定向管线，含腿部 IK）。
## 编辑视口的整体旋转先归零（旋转已编码进数据，避免叠加）。
func _on_preview_pressed() -> void:
	var err := _write_pose_npz(PREVIEW_PATH, 2)
	if err != OK:
		_set_status("回放校验失败：npz 写入错误 %d" % err)
		return
	stage.set_model_rotation(Vector3.ZERO)
	if not client.load_npz_loop(PREVIEW_PATH):
		_set_status("回放校验失败：临时 npz 解析错误")
		return
	_previewing = true
	_set_status("回放校验中：姿势经完整重定向管线（含腿部 IK），\"停止回放\"恢复编辑")


func _stop_preview() -> void:
	if not _previewing:
		return
	client.exit_npz_loop()   # 骨骼回 rest、MotionAnchor 归零
	_apply_all()
	_update_root_visual()
	_previewing = false
	_set_status("已退出回放，恢复编辑姿势")
