extends SceneTree

func _initialize() -> void:
	var ps: PackedScene = load("res://scene.glb")
	if ps == null:
		print("FAILED to load scene.glb")
		quit()
		return
	var root: Node = ps.instantiate()
	_walk(root, 0)
	quit()

func _walk(n: Node, depth: int) -> void:
	if n is MeshInstance3D:
		var mi := n as MeshInstance3D
		var m := mi.mesh
		if m == null:
			print("MESH ", n.name, " (no mesh)")
		else:
			print("MESH ", n.name, " surfaces=", m.get_surface_count())
			for i in m.get_surface_count():
				var mat := mi.get_surface_override_material(i)
				if mat == null:
					mat = m.surface_get_material(i)
				if mat == null:
					print("  surf ", i, " mat=null")
					continue
				print("  surf ", i, " class=", mat.get_class(), " name=", mat.resource_name)
				if mat is StandardMaterial3D:
					var sm := mat as StandardMaterial3D
					print("    albedo_color=", sm.albedo_color, " albedo_tex=", str(sm.albedo_texture))
					print("    metallic=", sm.metallic, " metallic_tex=", str(sm.metallic_texture))
					print("    roughness=", sm.roughness, " roughness_tex=", str(sm.roughness_texture))
					print("    normal_tex=", str(sm.normal_texture), " normal_enabled=", sm.normal_enabled)
					print("    emission=", str(sm.emission_texture), " emission_enabled=", sm.emission_enabled)
					print("    ao_tex=", str(sm.ao_texture), " ao_enabled=", sm.ao_enabled)
					print("    transparency=", sm.transparency, " cull=", sm.cull_mode)
				elif mat is ShaderMaterial:
					print("    (ShaderMaterial) path=", mat.shader.resource_path if mat.shader else "-")
	for c in n.get_children():
		_walk(c, depth + 1)