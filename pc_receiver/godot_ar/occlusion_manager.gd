class_name OcclusionManager
extends RefCounted

# 深度遮挡：把模型材质替换为带深度比较的遮挡着色器材质，并维护共享的
# 深度纹理（遮挡材质与背景景深共用）。

const OCCLUSION_BIAS := 0.05           # 遮挡判定深度容差（米），模型比场景近于该差值时视为被遮挡
const OCCLUSION_FEATHER := 0.01        # 遮挡羽化带宽度（米），0 为硬边；>0 边界用 ALPHA 真透明度平滑过渡
const DEPTH_SMOOTH_RADIUS := 1         # 遮挡深度平滑半径（0=关闭；1=3x3；2=5x5），在 GPU 着色器内做邻域均值，无 CPU 开销
const MODEL_BRIGHTNESS := 0.9          # 模型亮度系数（<1 变暗，1 为原始亮度）

const ARShadersLib := preload("res://ar_shaders.gd")
const DepthDataScript := preload("res://depth_data.gd")

var depth_texture: ImageTexture
var occlusion_materials: Array = []
var materials_patched := false

# 无阴影环境光配置：全局色温染色 + 局部溢色点光源（见 ar_shaders.gd 注释）
const MAX_ENV_LIGHTS := 8
var ambient_tint := Color(1.0, 1.0, 1.0)
var env_lights: Array = []   # 每项 {"pos": Vector3, "color": Color, "energy": float, "range": float}

# 三渲二关键光配置（key_light_detector.gd 从摄像头亮斑 + 深度反投影得到）
const MAX_KEY_LIGHTS := 8
const TOON_SHADOW_COLOR := Color(0.50, 0.48, 0.58)  # 暗部底色（微偏蓝的灰，压暗拉开色阶对比）
const TOON_SHADOW_THRESHOLD := 0.15                 # NdotL 明暗硬分界
const TOON_RIM_THRESHOLD := 0.55                    # 轮廓光硬边阈值（调低光边更宽更频繁）
const TOON_RIM_POWER := 3.0                         # 菲涅尔指数，越大光边越窄
const TOON_RIM_STRENGTH := 1.2                      # 轮廓光强度
var key_lights: Array = []   # 每项 {"pos": Vector3, "color": Color, "energy": float, "range": float}

var _shader_back: Shader
var _shader_double: Shader
var _white_texture: ImageTexture
var _depth: DepthDataScript
var _uv_rotation := 0
var _uv_scale := Vector2.ONE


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
					mi.set_surface_override_material(i, make_material(src as StandardMaterial3D))
	for c in node.get_children():
		patch_materials(c)


func make_material(src: StandardMaterial3D, force_double_sided := false) -> ShaderMaterial:
	var double_sided: bool = force_double_sided or src.cull_mode == BaseMaterial3D.CULL_DISABLED
	var mat := ShaderMaterial.new()
	mat.shader = _shader_double if double_sided else _shader_back
	mat.set_shader_parameter("albedo_color", src.albedo_color)
	mat.set_shader_parameter("albedo_tex", src.albedo_texture if src.albedo_texture != null else _white_texture)
	mat.set_shader_parameter("use_emission", src.emission_enabled)
	mat.set_shader_parameter("emission_color", src.emission)
	mat.set_shader_parameter("emission_energy", src.emission_energy_multiplier)
	mat.set_shader_parameter("brightness", MODEL_BRIGHTNESS)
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
	_apply_toon(mat)
	_apply_key_lights_to(mat)
	occlusion_materials.append(mat)
	return mat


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


# 设置三渲二关键光源，覆盖式更新（传空数组即退回平光观感）
func set_key_lights(lights: Array) -> void:
	key_lights = lights.slice(0, MAX_KEY_LIGHTS)
	for m in occlusion_materials:
		_apply_key_lights_to(m as ShaderMaterial)


func _apply_toon(mat: ShaderMaterial) -> void:
	if mat == null:
		return
	mat.set_shader_parameter("shadow_color", Vector3(TOON_SHADOW_COLOR.r, TOON_SHADOW_COLOR.g, TOON_SHADOW_COLOR.b))
	mat.set_shader_parameter("shadow_threshold", TOON_SHADOW_THRESHOLD)
	mat.set_shader_parameter("rim_threshold", TOON_RIM_THRESHOLD)
	mat.set_shader_parameter("rim_power", TOON_RIM_POWER)
	mat.set_shader_parameter("rim_strength", TOON_RIM_STRENGTH)


func _apply_key_lights_to(mat: ShaderMaterial) -> void:
	if mat == null:
		return
	var count := mini(key_lights.size(), MAX_KEY_LIGHTS)
	var positions := PackedVector3Array()
	var colors := PackedVector3Array()
	var ranges := PackedFloat32Array()
	positions.resize(count)
	colors.resize(count)
	ranges.resize(count)
	for i in count:
		var entry: Dictionary = key_lights[i]
		positions[i] = entry.get("pos", Vector3.ZERO)
		var color: Color = entry.get("color", Color.WHITE)
		var energy := float(entry.get("energy", 1.0))
		colors[i] = Vector3(color.r * energy, color.g * energy, color.b * energy)
		ranges[i] = float(entry.get("range", 3.0))
	mat.set_shader_parameter("key_light_count", count)
	mat.set_shader_parameter("key_light_pos", positions)
	mat.set_shader_parameter("key_light_color", colors)
	mat.set_shader_parameter("key_light_range", ranges)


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
	else:
		depth_texture.update(img)
