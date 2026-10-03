class_name PoseNpzExporter
extends RefCounted

## 单帧姿势 -> ardy generate.py 格式的 .npz（ZIP 内 .npy，小端，无 batch 维）。
## 键/形状/dtype 与 ardy 生成结果（如 motions/dance.npz）逐项一致：
##   global_rot_mats   [T,27,3,3] f4   全局旋转（行主序展平）
##   local_rot_mats    [T,27,3,3] f4   = 父全局⁻¹ · 全局（cskel27 rest 全局旋转全单位阵）
##   posed_joints      [T,27,3]   f4   cskel27 T-pose 偏移 + 全局旋转 FK（可选，见下）
##   root_positions / smooth_root_pos [T,3] f4
##   foot_contacts     [T,4]      b1   静态姿势全 false
##   global_root_heading [T,2]    f4   [cosθ, sinθ]，θ=atan2(fwd.x, fwd.z)，fwd=R_T(Hips)·+Z
##   fps               ()         f8   标量
##   text              ()         <U   prompt 字符串
##
## posed_joints 默认不写：load_npz_loop 的腿部 IK 以"踝相对第一帧的位移"为锚点，
## 静止姿势的 F-F0 恒为 0，会把编辑过的腿强制拉回 rest 踝位。省略该键时 IK 自动
## 跳过（与实时流无脚数据一致），旋转数据精确往返；visualize.py 缺该键会用
## local_rot_mats + root_positions 自行 FK，不受影响。
##
## T 帧内容全部相同（默认 20 帧 @20fps = 1s）：load_npz_loop 的停流保护只在
## 缓冲剩 1 帧时触发，多帧相同帧循环可无限播且视觉静止。

const CSKEL := preload("res://ardy_cskel27.gd")
const DEFAULT_FRAMES := 20


## rots：27 个 Quaternion（cskel27 顺序的全局旋转 R_T）。root_pos：根世界坐标（米）。
static func save_pose_npz(path: String, rots: Array, root_pos: Vector3,
		fps: float, text: String, frame_count: int = DEFAULT_FRAMES,
		include_posed_joints: bool = false) -> Error:
	if rots.size() != CSKEL.NAMES.size():
		push_error("PoseNpzExporter: rots 数量 %d != %d" % [rots.size(), CSKEL.NAMES.size()])
		return ERR_INVALID_DATA
	var bases: Array = []
	bases.resize(CSKEL.NAMES.size())
	for i in CSKEL.NAMES.size():
		bases[i] = Basis(rots[i])

	# posed_joints：沿 cskel27 父链 FK（公式已对 dance.npz 数值验证，误差 1e-7）
	var pj := PackedFloat32Array()
	if include_posed_joints:
		pj.resize(frame_count * 27 * 3)
	# local_rot_mats：父全局⁻¹ · 全局
	var lrm := PackedFloat32Array()
	lrm.resize(frame_count * 27 * 9)
	var grm := PackedFloat32Array()
	grm.resize(frame_count * 27 * 9)
	var roots := PackedFloat32Array()
	roots.resize(frame_count * 3)
	var heading := PackedFloat32Array()
	heading.resize(frame_count * 2)
	var smooth := PackedFloat32Array()
	smooth.resize(frame_count * 3)

	var fwd: Vector3 = bases[0] * Vector3(0, 0, 1)
	var yaw := atan2(fwd.x, fwd.z)

	for f in frame_count:
		var g9 := PackedFloat32Array()
		g9.resize(27 * 9)
		var l9 := PackedFloat32Array()
		l9.resize(27 * 9)
		var p3 := PackedFloat32Array()
		p3.resize(27 * 3)
		for i in CSKEL.NAMES.size():
			var p: int = CSKEL.PARENTS[i]
			var rot: Basis = bases[i]
			var local: Basis = rot if p < 0 else bases[p].inverse() * rot
			var pos: Vector3 = root_pos if p < 0 \
				else Vector3(p3[p * 3], p3[p * 3 + 1], p3[p * 3 + 2]) \
					+ bases[p] * (CSKEL.JOINTS[i] - CSKEL.JOINTS[p])
			for r in 3:
				for c in 3:
					# GDScript 的 Basis[i] 取第 i 列轴（与 x/y/z 同），故 m[r][c] = basis[c][r]
					g9[i * 9 + r * 3 + c] = rot[c][r]
					l9[i * 9 + r * 3 + c] = local[c][r]
			p3[i * 3] = pos.x
			p3[i * 3 + 1] = pos.y
			p3[i * 3 + 2] = pos.z
		for k in g9.size():
			grm[f * 27 * 9 + k] = g9[k]
			lrm[f * 27 * 9 + k] = l9[k]
		if include_posed_joints:
			for k in p3.size():
				pj[f * 27 * 3 + k] = p3[k]
		for k in 3:
			roots[f * 3 + k] = [root_pos.x, root_pos.y, root_pos.z][k]
			smooth[f * 3 + k] = roots[f * 3 + k]
		heading[f * 2] = cos(yaw)
		heading[f * 2 + 1] = sin(yaw)

	var contacts := PackedByteArray()
	contacts.resize(frame_count * 4)   # b1 全 0（无脚接触）

	var text_out := text if not text.is_empty() else "pose_editor"
	var files := {
		"global_rot_mats.npy": _npy("<f4", [frame_count, 27, 3, 3], _f32_bytes(grm)),
		"local_rot_mats.npy": _npy("<f4", [frame_count, 27, 3, 3], _f32_bytes(lrm)),
		"root_positions.npy": _npy("<f4", [frame_count, 3], _f32_bytes(roots)),
		"smooth_root_pos.npy": _npy("<f4", [frame_count, 3], _f32_bytes(smooth)),
		"foot_contacts.npy": _npy("|b1", [frame_count, 4], contacts),
		"global_root_heading.npy": _npy("<f4", [frame_count, 2], _f32_bytes(heading)),
		"fps.npy": _npy("<f8", [], _f64_bytes(fps)),
		"text.npy": _npy("<U%d" % text_out.length(), [], text_out.to_utf32_buffer()),
	}
	if include_posed_joints:
		files["posed_joints.npy"] = _npy("<f4", [frame_count, 27, 3], _f32_bytes(pj))

	return _zip_write(path, files)


# ---------------------------------------------------------------- ZIP/npy 编码 ----

## 手写"存储型"（不压缩）ZIP——np.savez 的 npz 就是不压缩 ZIP，而本 Godot 构建
## 只有 ZIPReader 没有 ZIPWriter。numpy 读取会校验 CRC32，表驱动实现。
static var _crc_table: PackedInt32Array = PackedInt32Array()

static func _crc32(data: PackedByteArray) -> int:
	if _crc_table.is_empty():
		_crc_table.resize(256)
		for n in 256:
			var c := n
			for _k in 8:
				c = ((c >> 1) ^ (0xEDB88320 if (c & 1) == 1 else 0)) & 0xFFFFFFFF
			_crc_table[n] = c
	var crc := 0xFFFFFFFF
	for b in data:
		crc = (_crc_table[(crc ^ b) & 0xFF] ^ (crc >> 8)) & 0xFFFFFFFF
	return (~crc) & 0xFFFFFFFF


static func _zip_write(path: String, files: Dictionary) -> Error:
	var fa := FileAccess.open(path, FileAccess.WRITE)
	if fa == null:
		push_error("PoseNpzExporter: 打不开 %s" % path)
		return ERR_CANT_OPEN
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	var names: Array = files.keys()
	var offsets := PackedInt32Array()
	offsets.resize(names.size())
	for i in names.size():
		var name_b: PackedByteArray = String(names[i]).to_utf8_buffer()
		var data: PackedByteArray = files[names[i]]
		offsets[i] = buf.get_position()
		buf.put_u32(0x04034b50)          # PK\x03\x04 本地文件头
		buf.put_u16(20)                  # 解压所需版本
		buf.put_u16(0)                   # 通用标志
		buf.put_u16(0)                   # 方法 0 = 存储
		buf.put_u16(0)                   # DOS 时间
		buf.put_u16(0x2121)              # DOS 日期 1996-01-01（合法占位）
		buf.put_u32(_crc32(data))
		buf.put_u32(data.size())         # 压缩后大小
		buf.put_u32(data.size())         # 原始大小
		buf.put_u16(name_b.size())
		buf.put_u16(0)                   # 额外字段长度
		buf.put_data(name_b)
		buf.put_data(data)
	var cd_offset := buf.get_position()
	for i in names.size():
		var name_b: PackedByteArray = String(names[i]).to_utf8_buffer()
		var data: PackedByteArray = files[names[i]]
		buf.put_u32(0x02014b50)          # PK\x01\x02 中央目录
		buf.put_u16(20)                  # 创建版本
		buf.put_u16(20)
		buf.put_u16(0)
		buf.put_u16(0)
		buf.put_u16(0)
		buf.put_u16(0x2121)
		buf.put_u32(_crc32(data))
		buf.put_u32(data.size())
		buf.put_u32(data.size())
		buf.put_u16(name_b.size())
		buf.put_u16(0)                   # 额外字段
		buf.put_u16(0)                   # 注释
		buf.put_u16(0)                   # 起始盘号
		buf.put_u16(0)                   # 内部属性
		buf.put_u32(0)                   # 外部属性
		buf.put_u32(offsets[i])
		buf.put_data(name_b)
	var cd_size := buf.get_position() - cd_offset
	buf.put_u32(0x06054b50)              # PK\x05\x06 目录结束
	buf.put_u16(0)
	buf.put_u16(0)
	buf.put_u16(names.size())
	buf.put_u16(names.size())
	buf.put_u32(cd_size)
	buf.put_u32(cd_offset)
	buf.put_u16(0)
	fa.store_buffer(buf.data_array)
	fa.close()
	return OK

## .npy v1.0：6B magic + 1B 主版本 + 1B 次版本 + u16 头长 + ASCII dict + 数据。
## 头部按 numpy 约定填充到 (10+头长) 为 64 的倍数，空格补位、'\n' 结尾。
static func _npy(descr: String, shape: Array, data: PackedByteArray) -> PackedByteArray:
	var shape_s := ""
	if shape.is_empty():
		shape_s = "()"
	else:
		var parts: Array = []
		for d in shape:
			parts.append(str(d))
		shape_s = "(" + ",".join(parts) + ("," if shape.size() == 1 else "") + ")"
	var dict_str := "{'descr': '%s', 'fortran_order': False, 'shape': %s, }" % [descr, shape_s]
	var total := 10 + dict_str.length() + 1   # 含结尾 '\n'
	var padded: String = dict_str + " ".repeat(ceili(total / 64.0) * 64 - total) + "\n"
	var out := PackedByteArray()
	out.append_array(PackedByteArray([0x93, 0x4E, 0x55, 0x4D, 0x50, 0x59, 1, 0]))
	var hl := StreamPeerBuffer.new()
	hl.put_u16(padded.length())
	out.append_array(hl.data_array)
	out.append_array(padded.to_ascii_buffer())
	out.append_array(data)
	return out


static func _f32_bytes(vals: PackedFloat32Array) -> PackedByteArray:
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	for v in vals:
		buf.put_float(v)
	return buf.data_array


static func _f64_bytes(v: float) -> PackedByteArray:
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.put_double(v)
	return buf.data_array
