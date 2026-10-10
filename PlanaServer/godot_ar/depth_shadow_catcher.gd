class_name DepthShadowCatcher
extends RefCounted

const ARShadersLib := preload("res://ar_shaders.gd")
const MAX_DEPTH_METERS := 8.0

var receiver: MeshInstance3D
var light: SpotLight3D
var material: ShaderMaterial
var camera: Camera3D
var depth_width := 0
var depth_height := 0
var uv_rotation := 1
var uv_scale := Vector2.ONE
var _depth_texture: Texture2D
var _camera_tan := Vector2.ZERO


func setup(cam: Camera3D, depth_texture: Texture2D, rotation: int, scale: Vector2) -> void:
	camera = cam
	uv_rotation = rotation & 3
	uv_scale = scale
	material = ShaderMaterial.new()
	var shader := Shader.new()
	shader.code = ARShadersLib.DEPTH_SHADOW_CATCHER_SHADER_SRC
	material.shader = shader
	material.set_shader_parameter("depth_uv_rotation", uv_rotation)
	material.set_shader_parameter("depth_uv_scale", uv_scale)
	material.set_shader_parameter("depth_max", MAX_DEPTH_METERS)

	receiver = MeshInstance3D.new()
	receiver.name = "LiDARShadowReceiver"
	receiver.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	receiver.material_override = material
	cam.add_child(receiver)
	set_depth_texture(depth_texture)

	light = SpotLight3D.new()
	light.name = "EstimatedShadowLight"
	light.spot_range = MAX_DEPTH_METERS
	light.spot_angle = 120.0
	light.spot_angle_attenuation = 0.2
	light.shadow_enabled = true
	light.shadow_opacity = 0.0
	light.shadow_bias = 0.025
	light.shadow_normal_bias = 0.15
	light.shadow_blur = 0.5
	light.light_energy = 1.5
	light.visible = false
	cam.add_child(light)


func set_depth_texture(tex: Texture2D) -> void:
	if tex == null or material == null:
		return
	if tex == _depth_texture:
		return
	_depth_texture = tex
	material.set_shader_parameter("depth_tex", tex)
	var w := tex.get_width()
	var h := tex.get_height()
	if w <= 1 or h <= 1:
		return
	if w == depth_width and h == depth_height:
		return
	depth_width = w
	depth_height = h
	# Rotation 1/3 swaps axes. Keep approximately one mesh cell per LiDAR sample;
	# the shader's linear depth sampling smooths vertex placement between samples.
	var grid_w := h if uv_rotation == 1 or uv_rotation == 3 else w
	var grid_h := w if uv_rotation == 1 or uv_rotation == 3 else h
	_build_screen_grid(grid_w, grid_h)
	material.set_shader_parameter("depth_texel", Vector2(1.0 / grid_w, 1.0 / grid_h))


func update_light(world_position: Vector3, target_world_position: Vector3, energy: float,
		light_range: float, opacity: float) -> void:
	if light == null or not is_instance_valid(light):
		return
	var enabled := energy > 0.001 and opacity > 0.001
	var local_position := camera.to_local(world_position)
	if light.position.distance_squared_to(local_position) > 0.000001:
		light.position = local_position
	# A broad spot aimed at the avatar needs one shadow map instead of the six views of an
	# omni light. The detector's range is only a blob-size estimate, so keep room-scale reach.
	var target_range := clampf(maxf(light_range, 5.0), 1.0, MAX_DEPTH_METERS)
	var target_energy := clampf(energy, 0.2, 2.0)
	var target_opacity := clampf(opacity, 0.0, 0.75)
	if absf(light.spot_range - target_range) > 0.01:
		light.spot_range = target_range
	var target_direction := (target_world_position - world_position).normalized()
	var light_forward := -light.global_transform.basis.z.normalized()
	if target_direction.length_squared() > 0.0 and light_forward.dot(target_direction) < 0.99995:
		light.look_at(target_world_position, Vector3.UP)
	if absf(light.light_energy - target_energy) > 0.01:
		light.light_energy = target_energy
	if absf(light.shadow_opacity - target_opacity) > 0.01:
		light.shadow_opacity = target_opacity
	if light.shadow_enabled != enabled:
		light.shadow_enabled = enabled
	if light.visible != enabled:
		light.visible = enabled


func sync_camera() -> void:
	if camera == null or not is_instance_valid(camera) or receiver == null or material == null:
		return
	var tan_y := tan(deg_to_rad(camera.fov) * 0.5)
	var aspect := 1.0
	if camera.get_viewport() != null and camera.get_viewport().size.y > 0:
		aspect = float(camera.get_viewport().size.x) / float(camera.get_viewport().size.y)
	var tan_value := Vector2(tan_y * aspect, tan_y)
	if _camera_tan.distance_squared_to(tan_value) > 0.000001:
		_camera_tan = tan_value
		material.set_shader_parameter("camera_tan", _camera_tan)


func _build_screen_grid(grid_w: int, grid_h: int) -> void:
	var vertices := PackedVector3Array()
	var uvs := PackedVector2Array()
	var indices := PackedInt32Array()
	vertices.resize((grid_w + 1) * (grid_h + 1))
	uvs.resize((grid_w + 1) * (grid_h + 1))
	indices.resize(grid_w * grid_h * 6)
	for y in range(grid_h + 1):
		for x in range(grid_w + 1):
			var i := y * (grid_w + 1) + x
			var uv := Vector2(float(x) / grid_w, float(y) / grid_h)
			uvs[i] = uv
			var ndc := Vector2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0)
			# Establish a conservative local AABB for shader-displaced vertices.
			vertices[i] = Vector3(ndc.x * 0.5 * MAX_DEPTH_METERS, ndc.y * 0.5 * MAX_DEPTH_METERS, -MAX_DEPTH_METERS)
	var index := 0
	for y in range(grid_h):
		for x in range(grid_w):
			var a := y * (grid_w + 1) + x
			var b := a + 1
			var c := a + grid_w + 1
			var d := c + 1
			indices[index] = a
			indices[index + 1] = c
			indices[index + 2] = b
			indices[index + 3] = b
			indices[index + 4] = c
			indices[index + 5] = d
			index += 6
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = indices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	receiver.mesh = mesh
	receiver.custom_aabb = AABB(Vector3(-MAX_DEPTH_METERS, -MAX_DEPTH_METERS, -MAX_DEPTH_METERS), Vector3(MAX_DEPTH_METERS * 2.0, MAX_DEPTH_METERS * 2.0, MAX_DEPTH_METERS))
