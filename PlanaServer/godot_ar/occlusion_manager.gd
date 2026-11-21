class_name OcclusionManager
extends RefCounted

# 深度遮挡：把模型材质替换为带深度比较的遮挡着色器材质，并维护共享的
# 深度纹理（遮挡材质与背景景深共用）。

const OCCLUSION_BIAS := 0.05           # 遮挡判定深度容差（米），模型比场景近于该差值时视为被遮挡
const OCCLUSION_FEATHER := 0.01        # 遮挡羽化带宽度（米），0 为硬边；>0 边界用 ALPHA 真透明度平滑过渡
const DEPTH_SMOOTH_RADIUS := 1         # 遮挡深度平滑半径（0=关闭；1=3x3；2=5x5），在 GPU 着色器内做邻域均值，无 CPU 开销
const MODEL_BRIGHTNESS := 0.9          # 模型亮度系数（<1 变暗，1 为原始亮度）
# 三渲二总开关（启动默认值）：true = 手工三渲二（MMD 式窄明暗带 + toon ramp 染色 +
# 轮廓线 + 自阴影，2026-11-21 起默认）；false = 纯 unshaded 平光（2026-09-26 定档的
# 旧观感）。运行时可经 /control 的 set_render_style 命令即时切换（receiver.gd 分发 /
# send_render_style.py 手动脚本）。
const TOON_SHADING := true
# 三渲二主光由着色器直接计算，不依赖 Godot/PBR 灯光；方向为世界空间中的「指向光源」。
const TOON_LIGHT_DIRECTION := Vector3(-0.45, 0.72, 0.52)
# —— MMD 风格明暗（窄过渡 + ramp 全量染色，2026-11-21 重做）——
const TOON_SHADOW_LEVEL := 0.72        # 无 ramp 材质（金属等）的阴影亮度
const TOON_TERMINATOR := 0.05          # 明暗分界位置（N·L）：0 = MMD 默认的球面正切线
const TOON_BAND_SOFTNESS := 0.10       # 明暗过渡半宽；0.5 接近旧版全程软渐变
const TOON_RAMP_STRENGTH := 1.0        # ramp 染色比例（MMD 语义：阴影色相全由 toon 贴图定）
const TOON_RIM_STRENGTH := 0.10        # 轮廓提亮强度；设为 0 可关闭
const TOON_RIM_POWER := 3.0
# —— 背面扩张轮廓线（MMD 边线，ar_shaders.OUTLINE_SHADER_SRC）——
const OUTLINE_ENABLED := true
const OUTLINE_WIDTH := 0.0022          # 世界宽度基准（米）
const OUTLINE_REF_DIST := 2.0          # ≤该视距屏幕恒宽；远处世界宽度固定 → 屏幕上变细（MMD 行为）
const OUTLINE_DARKENING := 0.50        # 轮廓色 = 该材质 albedo × 此系数（材质色深色版）
const OUTLINE_FACE_SCALE := 0.3        # 脸/眼/眉宽度比例（脸贴图自带线稿，全宽会脏）
# —— MMD 自己影（light-view 深度图，self_shadow_controller.gd 驱动）——
const SELF_SHADOW_ENABLED := true
const SELF_SHADOW_MAP_SIZE := 1024
const SELF_SHADOW_NEAR := 1.0
const SELF_SHADOW_FAR := 6.0
const SELF_SHADOW_BIAS := 0.0015       # 归一化深度偏移，防自遮蔽误判（≈7mm）
const SELF_SHADOW_SOFTNESS := 0.003    # 半影半宽（归一化深度）
const SELF_SHADOW_STRENGTH := 1.0

const TOON_RAMP_HAIR: Texture2D = preload("res://textures/Toon_Hair.bmp")
const TOON_RAMP_SCARF: Texture2D = preload("res://textures/Toon_Ribbon_Scarf.bmp")
const TOON_RAMP_SKIN: Texture2D = preload("res://textures/Toon_Skin.bmp")
const TOON_RAMP_TOOTH: Texture2D = preload("res://textures/Toon_Tooth.bmp")
const TOON_RAMP_UNIFORM: Texture2D = preload("res://textures/Toon_Uniform.bmp")

const ARShadersLib := preload("res://ar_shaders.gd")
const DepthDataScript := preload("res://depth_data.gd")

var depth_texture: ImageTexture
var occlusion_materials: Array = []
var materials_patched := false
var toon_shading := TOON_SHADING   # 当前渲染风格（make_material 取此值，后建材质也跟随）

# 无阴影环境光配置：全局色温染色 + 局部溢色点光源（见 ar_shaders.gd 注释）
const MAX_ENV_LIGHTS := 8
var ambient_tint := Color(1.0, 1.0, 1.0)
var env_lights: Array = []   # 每项 {"pos": Vector3, "color": Color, "energy": float, "range": float}

# 关键光数据（key_light_detector.gd 从摄像头亮斑 + 深度反投影得到）：仅供
# cast_shadow_controller 投影阴影选择光源；角色明暗由 toon ramp 自定义着色器计算。
const MAX_KEY_LIGHTS := 8
var key_lights: Array = []   # 每项 {"pos": Vector3, "color": Color, "energy": float, "range": float}

var _shader_back: Shader
var _shader_double: Shader
var _shader_outline: Shader
var _outline_materials: Array = []   # 各主材质的 next_pass 轮廓材质（深度换新/开关要同步广播）
var _white_texture: ImageTexture
var _depth: DepthDataScript
var _uv_rotation := 0
var _uv_scale := Vector2.ONE

# 自阴影状态缓存：self_shadow_controller.gd 每帧 broadcast 覆盖，
# make_material 取缓存值让后建材质（布料/Halo 幽灵副本）直接跟上
var _self_shadow_active := false
var _self_shadow_tex: Texture2D = null
var _self_shadow_cam_pos := Vector3.ZERO
var _self_shadow_basis := Basis.IDENTITY
var _self_shadow_ortho := 1.7


func setup(depth: DepthDataScript, uv_rotation: int, uv_scale: Vector2) -> void:
	_depth = depth
	_uv_rotation = uv_rotation
	_uv_scale = uv_scale


func prepare(scene_root: Node) -> void:
	if scene_root == null or materials_patched:
		return
	var wimg := Image.create(1, 1, false, Image.FORMAT_RGB8)
	wimg.fill(Color.WHITE)
	_white_texture = ImageTexture.create_from_image(wimg)
	depth_texture = ImageTexture.create_from_image(
		Image.create_from_data(1, 1, false, Image.FORMAT_RF, PackedByteArray([0, 0, 0, 0])))
	# 背面剔除版本（默认）
	_shader_back = Shader.new()
	_shader_back.code = ARShadersLib.OCCLUSION_SHADER_SRC
	# 双面渲染版本
	_shader_double = Shader.new()
	_shader_double.code = ARShadersLib.OCCLUSION_SHADER_SRC.replace(
		"render_mode unshaded, blend_mix, depth_draw_always;",
		"render_mode unshaded, blend_mix, depth_draw_always, cull_disabled;")
	# 背面扩张轮廓线（MMD 边线），作为主材质的 next_pass
	_shader_outline = Shader.new()
	_shader_outline.code = ARShadersLib.OUTLINE_SHADER_SRC
	patch_materials(scene_root)
	materials_patched = true


func patch_materials(node: Node) -> void:
	if node is MeshInstance3D:
		var mi := node as MeshInstance3D
		var mesh := mi.mesh
		if mesh != null:
			for i in mesh.get_surface_count():
				var src := mi.get_surface_override_material(i)
				if src == null:
					src = mesh.surface_get_material(i)
				if src is StandardMaterial3D:
					mi.set_surface_override_material(i, make_material(src as StandardMaterial3D, false, str(mi.name)))
	for c in node.get_children():
		patch_materials(c)


func make_material(src: StandardMaterial3D, force_double_sided := false, material_hint := "") -> ShaderMaterial:
	var double_sided: bool = force_double_sided or src.cull_mode == BaseMaterial3D.CULL_DISABLED
	var mat := ShaderMaterial.new()
	mat.shader = _shader_double if double_sided else _shader_back
	mat.set_shader_parameter("albedo_color", src.albedo_color)
	mat.set_shader_parameter("albedo_tex", src.albedo_texture if src.albedo_texture != null else _white_texture)
	# 表情叠层（腮红/怒纹/泪等）的贴图带透明背景、源材质声明了透明度
	#（glTF alphaMode），要让贴图 alpha 进 ALPHA；不透明材质关掉，避免 UV 岛
	# 边缘线性滤波采到透明 padding 出现细缝
	var use_texture_alpha := src.transparency != BaseMaterial3D.TRANSPARENCY_DISABLED
	mat.set_shader_parameter("use_texture_alpha", use_texture_alpha)
	mat.set_shader_parameter("use_emission", src.emission_enabled)
	mat.set_shader_parameter("emission_color", src.emission)
	mat.set_shader_parameter("emission_energy", src.emission_energy_multiplier)
	mat.set_shader_parameter("brightness", MODEL_BRIGHTNESS)
	mat.set_shader_parameter("toon_enabled", toon_shading)
	mat.set_shader_parameter("toon_light_direction", TOON_LIGHT_DIRECTION)
	mat.set_shader_parameter("toon_shadow_level", TOON_SHADOW_LEVEL)
	mat.set_shader_parameter("toon_terminator", TOON_TERMINATOR)
	mat.set_shader_parameter("toon_band_softness", TOON_BAND_SOFTNESS)
	var toon_ramp := _toon_ramp_for_material(src, material_hint)
	mat.set_shader_parameter("toon_ramp", toon_ramp if toon_ramp != null else _white_texture)
	mat.set_shader_parameter("has_toon_ramp", toon_ramp != null)
	mat.set_shader_parameter("toon_ramp_strength", TOON_RAMP_STRENGTH)
	mat.set_shader_parameter("toon_rim_strength", TOON_RIM_STRENGTH)
	mat.set_shader_parameter("toon_rim_power", TOON_RIM_POWER)
	# 自阴影（self_shadow_controller.build/update 广播覆盖纹理与相机基；缓存值
	# 让后建材质直接跟上）
	mat.set_shader_parameter("self_shadow_enabled", _self_shadow_active)
	mat.set_shader_parameter("self_shadow_tex", _self_shadow_tex if _self_shadow_tex != null else _white_texture)
	mat.set_shader_parameter("self_shadow_cam_pos", _self_shadow_cam_pos)
	mat.set_shader_parameter("self_shadow_cam_right", _self_shadow_basis.x)
	mat.set_shader_parameter("self_shadow_cam_up", _self_shadow_basis.y)
	mat.set_shader_parameter("self_shadow_cam_forward", -_self_shadow_basis.z)
	mat.set_shader_parameter("self_shadow_ortho", _self_shadow_ortho)
	mat.set_shader_parameter("self_shadow_near", SELF_SHADOW_NEAR)
	mat.set_shader_parameter("self_shadow_far", SELF_SHADOW_FAR)
	mat.set_shader_parameter("self_shadow_bias", SELF_SHADOW_BIAS)
	mat.set_shader_parameter("self_shadow_softness", SELF_SHADOW_SOFTNESS)
	mat.set_shader_parameter("self_shadow_strength", SELF_SHADOW_STRENGTH)
	mat.set_shader_parameter("depth_tex", depth_texture)
	mat.set_shader_parameter("depth_uv_rotation", _uv_rotation & 3)
	mat.set_shader_parameter("depth_uv_scale", _uv_scale)
	mat.set_shader_parameter("occlusion_enabled", true)
	mat.set_shader_parameter("occlusion_bias", OCCLUSION_BIAS)
	mat.set_shader_parameter("occlusion_feather", OCCLUSION_FEATHER)
	mat.set_shader_parameter("depth_smooth_radius", DEPTH_SMOOTH_RADIUS)
	mat.set_shader_parameter("depth_texel", Vector2(
		1.0 / _depth.width if _depth.width > 0 else 0.0,
		1.0 / _depth.height if _depth.height > 0 else 0.0))
	_apply_ambient(mat)
	_apply_env_lights_to(mat)
	# 背面扩张轮廓线（MMD 边线）：透明叠层/口内/Halo/无名幽灵副本不加
	if OUTLINE_ENABLED and not use_texture_alpha:
		mat.next_pass = _make_outline_material(src, str(src.resource_name) + " " + material_hint)
	occlusion_materials.append(mat)
	return mat


## 轮廓线 next_pass 材质：颜色 = 源材质 albedo 压暗（OUTLINE_DARKENING），
## 宽度按部位区分（脸/眼/眉用窄宽），遮挡参数与主材质一致
## （update_depth_texture / set_occlusion_enabled 会同步广播到 _outline_materials）。
## 返回 null = 该部位不描边。
func _make_outline_material(src: StandardMaterial3D, name_combined: String) -> ShaderMaterial:
	var key := name_combined.to_lower()
	if key.strip_edges() == "":
		return null # 无名材质（Halo 幽灵副本等）不描边
	if "halo" in key:
		return null
	if "tooth" in key or "歯" in key or "tongue" in key or "舌" in key or "mouth" in key or "口" in key:
		return null
	var om := ShaderMaterial.new()
	om.shader = _shader_outline
	var width := OUTLINE_WIDTH
	if "face" in key or "eye" in key or "brow" in key or "目" in key or "眉" in key or "顔" in key:
		width *= OUTLINE_FACE_SCALE
	om.set_shader_parameter("outline_width", width)
	om.set_shader_parameter("outline_ref_dist", OUTLINE_REF_DIST)
	om.set_shader_parameter("albedo_tex", src.albedo_texture if src.albedo_texture != null else _white_texture)
	om.set_shader_parameter("albedo_color", src.albedo_color)
	om.set_shader_parameter("outline_darkening", OUTLINE_DARKENING)
	om.set_shader_parameter("outline_enabled", toon_shading)
	om.set_shader_parameter("depth_tex", depth_texture)
	om.set_shader_parameter("depth_uv_rotation", _uv_rotation & 3)
	om.set_shader_parameter("depth_uv_scale", _uv_scale)
	om.set_shader_parameter("occlusion_enabled", true)
	om.set_shader_parameter("occlusion_bias", OCCLUSION_BIAS)
	om.set_shader_parameter("occlusion_feather", OCCLUSION_FEATHER)
	om.set_shader_parameter("depth_smooth_radius", DEPTH_SMOOTH_RADIUS)
	om.set_shader_parameter("depth_texel", Vector2(
		1.0 / _depth.width if _depth.width > 0 else 0.0,
		1.0 / _depth.height if _depth.height > 0 else 0.0))
	_outline_materials.append(om)
	return om


func _toon_ramp_for_material(src: StandardMaterial3D, material_hint: String) -> Texture2D:
	# GLB 保留了材质名，但 KHR_materials_unlit 没把 MMD 的 toon 贴图接进 Godot；
	# 按源材质名恢复项目中随模型保留的对应 ramp。
	var material_name := (str(src.resource_name) + " " + material_hint).to_lower()
	if "metal" in material_name or "金属" in material_name:
		return null
	if "hair" in material_name or "髪" in material_name:
		return TOON_RAMP_HAIR
	var is_skin := "skin" in material_name or "body" in material_name or "head" in material_name
	is_skin = is_skin or "hada" in material_name or "neck" in material_name or "face" in material_name or "肌" in material_name
	if is_skin:
		return TOON_RAMP_SKIN
	if "tooth" in material_name or "teeth" in material_name or "歯" in material_name:
		return TOON_RAMP_TOOTH
	if "scarf" in material_name or "ribbon" in material_name or "スカーフ" in material_name:
		return TOON_RAMP_SCARF
	var is_uniform := "cloth" in material_name or "uniform" in material_name or "skirt" in material_name
	is_uniform = is_uniform or "制服" in material_name or "ローファー" in material_name
	if is_uniform:
		return TOON_RAMP_UNIFORM
	return null


# 材质自发光增益：只调 ALBEDO 的乘法系数（如 Halo 真身提亮），不改动遮挡/环境光参数
func boost_mesh_materials(mi: MeshInstance3D, boost: float) -> void:
	if mi == null or mi.mesh == null:
		return
	for i in mi.mesh.get_surface_count():
		var mat := mi.get_surface_override_material(i) as ShaderMaterial
		if mat != null:
			mat.set_shader_parameter("albedo_boost", boost)


# 全局色温染色：暖灯 Color(1.0, 0.85, 0.7)，冷灯 Color(0.75, 0.85, 1.0) 之类
func set_ambient_tint(color: Color) -> void:
	ambient_tint = color
	for m in occlusion_materials:
		_apply_ambient(m as ShaderMaterial)


# 设置局部溢色点光源，覆盖式更新（传空数组即关闭）
func set_env_lights(lights: Array) -> void:
	env_lights = lights.slice(0, MAX_ENV_LIGHTS)
	for m in occlusion_materials:
		_apply_env_lights_to(m as ShaderMaterial)


# 设置关键光源，覆盖式更新（传空数组即无投影光源）。只存数据供 cast_shadow_controller 读取。
func set_key_lights(lights: Array) -> void:
	key_lights = lights.slice(0, MAX_KEY_LIGHTS)


# 渲染风格切换（toon=true 三渲二 / false 纯 unshaded）：改写所有已建遮挡材质的
# toon_enabled 与轮廓材质的 outline_enabled，之后经 make_material 新建的材质
# （布料跟随面/Halo 幽灵副本）取新值。
func set_toon_shading(enabled: bool) -> void:
	toon_shading = enabled
	for m in occlusion_materials:
		(m as ShaderMaterial).set_shader_parameter("toon_enabled", enabled)
	for m in _outline_materials:
		(m as ShaderMaterial).set_shader_parameter("outline_enabled", enabled)


# 自阴影控制器每帧写入：light-view 深度纹理 + 光相机基（active=false 时深度采样
# 在着色器里短路，等效关闭）。缓存进成员变量供 make_material 后建材质取值。
func broadcast_self_shadow(tex: Texture2D, cam_pos: Vector3, cam_basis: Basis, ortho: float, active: bool) -> void:
	_self_shadow_tex = tex
	_self_shadow_cam_pos = cam_pos
	_self_shadow_basis = cam_basis
	_self_shadow_ortho = ortho
	_self_shadow_active = active
	for m in occlusion_materials:
		_apply_self_shadow(m as ShaderMaterial, tex, cam_pos, cam_basis, ortho, active)


func _apply_self_shadow(mat: ShaderMaterial, tex: Texture2D, cam_pos: Vector3, cam_basis: Basis, ortho: float, active: bool) -> void:
	if mat == null:
		return
	mat.set_shader_parameter("self_shadow_enabled", active)
	mat.set_shader_parameter("self_shadow_tex", tex if tex != null else _white_texture)
	mat.set_shader_parameter("self_shadow_cam_pos", cam_pos)
	mat.set_shader_parameter("self_shadow_cam_right", cam_basis.x)
	mat.set_shader_parameter("self_shadow_cam_up", cam_basis.y)
	mat.set_shader_parameter("self_shadow_cam_forward", -cam_basis.z)
	mat.set_shader_parameter("self_shadow_ortho", ortho)


func _apply_ambient(mat: ShaderMaterial) -> void:
	if mat == null:
		return
	mat.set_shader_parameter("ambient_tint", Vector3(ambient_tint.r, ambient_tint.g, ambient_tint.b))


func _apply_env_lights_to(mat: ShaderMaterial) -> void:
	if mat == null:
		return
	var count := mini(env_lights.size(), MAX_ENV_LIGHTS)
	var positions := PackedVector3Array()
	var colors := PackedVector3Array()
	var ranges := PackedFloat32Array()
	positions.resize(count)
	colors.resize(count)
	ranges.resize(count)
	for i in count:
		var entry: Dictionary = env_lights[i]
		positions[i] = entry.get("pos", Vector3.ZERO)
		var color: Color = entry.get("color", Color.WHITE)
		var energy := float(entry.get("energy", 1.0))
		colors[i] = Vector3(color.r * energy, color.g * energy, color.b * energy)
		ranges[i] = float(entry.get("range", 2.0))
	mat.set_shader_parameter("env_light_count", count)
	mat.set_shader_parameter("env_light_pos", positions)
	mat.set_shader_parameter("env_light_color", colors)
	mat.set_shader_parameter("env_light_range", ranges)


## 遮挡总开关：共享 depth_tex 在停止喂深度后仍留着最后一帧录制深度（例如回放
## 预览退回工作室），模型会被旧深度整片 discard。关掉此开关后着色器直接跳过
## 遮挡判定（OCCLUSION_SHADER_SRC 的 occlusion_enabled 分支），恢复无遮挡外观。
func set_occlusion_enabled(on: bool) -> void:
	for m in occlusion_materials:
		var sm := m as ShaderMaterial
		if sm != null:
			sm.set_shader_parameter("occlusion_enabled", on)
	for m in _outline_materials:
		var om := m as ShaderMaterial
		if om != null:
			om.set_shader_parameter("occlusion_enabled", on)


func update_depth_texture() -> void:
	if not _depth.has_data or _depth.width <= 0 or _depth.height <= 0:
		return
	var img := Image.create_from_data(_depth.width, _depth.height, false, Image.FORMAT_RF, _depth.map.to_byte_array())
	if depth_texture == null or depth_texture.get_width() != _depth.width or depth_texture.get_height() != _depth.height:
		depth_texture = ImageTexture.create_from_image(img)
		for m in occlusion_materials:
			var sm := m as ShaderMaterial
			if sm != null:
				sm.set_shader_parameter("depth_tex", depth_texture)
				sm.set_shader_parameter("depth_texel", Vector2(1.0 / _depth.width, 1.0 / _depth.height))
		for m in _outline_materials:
			var om := m as ShaderMaterial
			if om != null:
				om.set_shader_parameter("depth_tex", depth_texture)
				om.set_shader_parameter("depth_texel", Vector2(1.0 / _depth.width, 1.0 / _depth.height))
	else:
		depth_texture.update(img)
