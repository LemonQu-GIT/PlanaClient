class_name HaloGlow
extends RefCounted

# Halo 辉光：屏幕空间 bloom，三层结构——
#   幽灵副本  Halo 网格复制一份挂进同一个 Skeleton3D（共享蒙皮姿态），换纯色遮挡
#           材质、放进仅掩码视口可见的第 2 视觉层；每帧同步节点变换（浮动动画）
#           与 blend shape（表情切换 halo 形状），掩码与真身逐像素一致。
#   掩码视口  低分辨率透明 SubViewport，相机只渲染第 2 层，输出干净的 Halo 剪影。
#   叠加层    掩码做盘形模糊后以加法混合叠在摄像头背景之上、模型层之下——模型
#           不透明像素把光晕盖住（模型遮挡辉光），模型透明处光晕漫到背景上；
#           串流画面（合成视口）同样可见。
# 为什么不用 Environment 辉光见 ar_shaders.HALO_GLOW_SHADER_SRC 注释。
# 真身光环另经 occlusion.boost_mesh_materials 做 albedo_boost 自发光提亮。

const HALO_GLOW_COLOR := Color(1.0, 0.25, 0.8)  # 光色：取自 scene_HALO.png 的品红主色
const HALO_GLOW_INTENSITY := 1.2                # 光晕总亮度
const HALO_GLOW_RADIUS := 0.045                 # 光晕扩散半径（屏幕 UV 比例）
const HALO_ALBEDO_BOOST := 1.5                  # 真身光环自发光增益
const MASK_VIEWPORT_DIVISOR := 3.0              # 掩码视口相对画布的缩比（模糊用的掩码无需全分辨率）
const MASK_MIN_SIZE := 64

const ARShadersLib := preload("res://ar_shaders.gd")

var mask_viewport: SubViewport

var _mask_camera: Camera3D
var _overlay: TextureRect
var _halo: MeshInstance3D
var _ghost: MeshInstance3D
var _source_camera: Camera3D


# 须在 occlusion.prepare 之后调用（材质工厂与深度纹理依赖它）。
# overlay_parent 是串流合成视口（receiver 的 stream_viewport）：叠加层插在
# camera_view 之上、模型层之下；掩码视口也挂在其下（只负责渲染，不占 2D 绘制序）。
# halo 不存在（如换了没有 Halo 网格的模型）时返回 false，本模块保持空转。
func build(overlay_parent: Node, camera_view: Control, model_stage, occlusion, camera: Camera3D) -> bool:
	_halo = model_stage.get_halo()
	if _halo == null:
		return false
	_source_camera = camera

	_ghost = MeshInstance3D.new()
	_ghost.name = "HaloGlowGhost"
	_ghost.mesh = _halo.mesh
	_ghost.skin = _halo.skin
	_ghost.skeleton = _halo.skeleton  # 与真身同父（Skeleton3D），相对路径一致，姿态自动共享
	_ghost.transform = _halo.transform
	_ghost.layers = 2  # 第 2 视觉层：主相机剔除、掩码相机独占
	_ghost.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var flat := StandardMaterial3D.new()
	flat.albedo_color = HALO_GLOW_COLOR
	_ghost.material_override = occlusion.make_material(flat, true)
	_halo.get_parent().add_child(_ghost)

	# 主相机看不到第 2 层，真身画面不受幽灵副本影响
	camera.cull_mask &= ~2

	mask_viewport = SubViewport.new()
	mask_viewport.transparent_bg = true
	mask_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	overlay_parent.add_child(mask_viewport)
	_mask_camera = Camera3D.new()
	_mask_camera.cull_mask = 2
	mask_viewport.add_child(_mask_camera)
	_mask_camera.current = true
	_sync_camera()

	_overlay = TextureRect.new()
	_overlay.name = "HaloGlow"
	_overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_overlay.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_overlay.stretch_mode = TextureRect.STRETCH_SCALE
	_overlay.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR
	_overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_overlay.texture = mask_viewport.get_texture()
	var shader := Shader.new()
	shader.code = ARShadersLib.HALO_GLOW_SHADER_SRC
	var mat := ShaderMaterial.new()
	mat.shader = shader
	mat.set_shader_parameter("intensity", HALO_GLOW_INTENSITY)
	mat.set_shader_parameter("radius", HALO_GLOW_RADIUS)
	_overlay.material = mat
	overlay_parent.add_child(_overlay)
	# 紧贴摄像头背景之上、模型层之下：模型不透明像素直接盖住光晕 → 模型遮挡辉光；
	# 模型透明处光晕照常漫到背景上
	overlay_parent.move_child(_overlay, camera_view.get_index() + 1)

	occlusion.boost_mesh_materials(_halo, HALO_ALBEDO_BOOST)
	return true


func process(canvas: Vector2i) -> void:
	if _halo == null or _ghost == null:
		return
	if not is_instance_valid(_halo):
		_ghost.visible = false
		return
	_sync_viewport_size(canvas)
	_sync_camera()
	# 浮动动画动的是节点 transform，蒙皮/表情走共享骨骼与形态键，都要逐帧对齐
	_ghost.transform = _halo.transform
	for i in _halo.mesh.get_blend_shape_count():
		_ghost.set_blend_shape_value(i, _halo.get_blend_shape_value(i))
	_ghost.visible = _halo.visible


func _sync_viewport_size(canvas: Vector2i) -> void:
	var target := Vector2i(
		maxi(int(canvas.x / MASK_VIEWPORT_DIVISOR), MASK_MIN_SIZE),
		maxi(int(canvas.y / MASK_VIEWPORT_DIVISOR), MASK_MIN_SIZE))
	if mask_viewport.size != target:
		mask_viewport.size = target
		# 渲染目标随尺寸重建，旧纹理会失效成白图，必须重抓
		_overlay.texture = mask_viewport.get_texture()


# 掩码相机逐帧跟随虚拟相机（FOV 校准、贴地/拖拽都会改变投影与位姿）
func _sync_camera() -> void:
	if _source_camera == null or _mask_camera == null:
		return
	_mask_camera.global_transform = _source_camera.global_transform
	_mask_camera.fov = _source_camera.fov
	_mask_camera.near = _source_camera.near
	_mask_camera.far = _source_camera.far
	_mask_camera.keep_aspect = _source_camera.keep_aspect
