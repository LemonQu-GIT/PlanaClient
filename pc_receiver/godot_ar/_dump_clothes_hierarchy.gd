extends SceneTree

## 转储衣服/物理/脊柱相关骨骼的父链，定位"衣服不跟躯干"的挂载结构。
##   godot --headless --path godot_ar --script res://_dump_clothes_hierarchy.gd

const KEYWORDS := ["スカート", "skirt", "Skirt", "DEF-pelvis", "ORG-spine", "tweak_spine",
	"spine_fk", "MCH-spine", "torso", "chest", "hips", "DEF-spine", "ORG-shoulder",
	"DEF-breast", "MCH-ROT-neck", "ORG-spine.004", "root"]


func _process(_delta: float) -> bool:
	var scene = load("res://scene.glb")
	var node = scene.instantiate()
	get_root().add_child(node)
	var sk := _find_skeleton(node)
	if sk == null:
		print("no skeleton")
		quit()
		return true

	var printed := {}
	for i in sk.get_bone_count():
		var bn := sk.get_bone_name(i)
		var hit := false
		for kw in KEYWORDS:
			if bn.find(kw) >= 0:
				hit = true
				break
		if not hit or printed.has(bn):
			continue
		# 打印父链（最多 6 级）
		var chain := PackedStringArray()
		var cur := sk.get_bone_parent(i)
		var hops := 0
		while cur >= 0 and hops < 6:
			chain.append(sk.get_bone_name(cur))
			cur = sk.get_bone_parent(cur)
			hops += 1
		print("%-22s <- %s" % [bn, " / ".join(chain) if chain.size() > 0 else "(root)"])
	quit()
	return true


func _find_skeleton(n) -> Skeleton3D:
	if n is Skeleton3D:
		return n
	for c in n.get_children():
		var r = _find_skeleton(c)
		if r != null:
			return r
	return null
