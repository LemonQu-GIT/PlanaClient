#include "cloth_solver.h"

#include <godot_cpp/core/class_db.hpp>

#include <algorithm>
#include <cmath>
#include <cstring>

namespace godot {

void ClothSolver::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "rest"), &ClothSolver::setup);
	ClassDB::bind_method(D_METHOD("set_constraints", "structural_a", "structural_b", "structural_len",
					"bending_a", "bending_b", "bending_len"),
			&ClothSolver::set_constraints);
	ClassDB::bind_method(D_METHOD("set_pins", "indices"), &ClothSolver::set_pins);
	ClassDB::bind_method(D_METHOD("update_pin_positions", "targets"), &ClothSolver::update_pin_positions);
	ClassDB::bind_method(D_METHOD("set_rest_skin", "bones", "weights"), &ClothSolver::set_rest_skin);
	ClassDB::bind_method(D_METHOD("update_rest_deltas", "deltas"), &ClothSolver::update_rest_deltas);
	ClassDB::bind_method(D_METHOD("clear_colliders"), &ClothSolver::clear_colliders);
	ClassDB::bind_method(D_METHOD("add_collider", "capsule", "radius", "verts"), &ClothSolver::add_collider);
	ClassDB::bind_method(D_METHOD("update_colliders", "pa", "pb", "radii"), &ClothSolver::update_colliders);
	ClassDB::bind_method(D_METHOD("collide_body", "strength"), &ClothSolver::collide_body);
	ClassDB::bind_method(D_METHOD("collide_hands", "centers", "radii", "strength"), &ClothSolver::collide_hands);
	ClassDB::bind_method(D_METHOD("set_grabbed", "verts"), &ClothSolver::set_grabbed);
	ClassDB::bind_method(D_METHOD("release_grabbed", "verts"), &ClothSolver::release_grabbed);
	ClassDB::bind_method(D_METHOD("move_points", "indices", "positions"), &ClothSolver::move_points);
	ClassDB::bind_method(D_METHOD("force_set_point", "index", "position"), &ClothSolver::force_set_point);
	ClassDB::bind_method(D_METHOD("integrate", "delta", "down", "rest_strength", "rest_damping", "gravity", "damping"),
			&ClothSolver::integrate);
	ClassDB::bind_method(D_METHOD("solve", "iterations", "structural_stiffness", "bending_stiffness", "body_strength"),
			&ClothSolver::solve);
	ClassDB::bind_method(D_METHOD("solve_nonstretch", "max_iterations"), &ClothSolver::solve_nonstretch);
	ClassDB::bind_method(D_METHOD("compute_normals", "indices", "normal_sign"), &ClothSolver::compute_normals);
	ClassDB::bind_method(D_METHOD("get_positions"), &ClothSolver::get_positions);
	ClassDB::bind_method(D_METHOD("take_dirty"), &ClothSolver::take_dirty);
	ClassDB::bind_method(D_METHOD("get_count"), &ClothSolver::get_count);
}

void ClothSolver::setup(const PackedVector3Array &rest) {
	const int n = rest.size();
	rest_.resize(n);
	pos_.resize(n);
	prev_.resize(n);
	inv_mass_.assign(n, 1.0f);
	if (n > 0) {
		const Vector3 *rp = rest.ptr();
		std::copy(rp, rp + n, rest_.begin());
	}
	pos_ = rest_;
	prev_ = rest_;
	sa_.clear();
	sb_.clear();
	slen_.clear();
	ba_.clear();
	bb_.clear();
	blen_.clear();
	pin_idx_.clear();
	colliders_.clear();
	dirty_ = true;
}

void ClothSolver::set_constraints(const PackedInt32Array &sa, const PackedInt32Array &sb, const PackedFloat32Array &slen,
		const PackedInt32Array &ba, const PackedInt32Array &bb, const PackedFloat32Array &blen) {
	const int sn = sa.size();
	const int32_t *ap = sa.ptr();
	const int32_t *bp = sb.ptr();
	const float *lp = slen.ptr();
	sa_.assign(ap, ap + sn);
	sb_.assign(bp, bp + sn);
	slen_.assign(lp, lp + sn);
	const int bn = ba.size();
	const int32_t *bap = ba.ptr();
	const int32_t *bbp = bb.ptr();
	const float *blp = blen.ptr();
	ba_.assign(bap, bap + bn);
	bb_.assign(bbp, bbp + bn);
	blen_.assign(blp, blp + bn);
}

void ClothSolver::set_pins(const PackedInt32Array &indices) {
	const int n = indices.size();
	const int32_t *ip = indices.ptr();
	pin_idx_.assign(ip, ip + n);
	for (int k = 0; k < n; k++) {
		if (ip[k] >= 0 && ip[k] < (int32_t)inv_mass_.size()) {
			inv_mass_[ip[k]] = 0.0f;
		}
	}
}

void ClothSolver::update_pin_positions(const PackedVector3Array &targets) {
	const int np = (int)pin_idx_.size();
	if (targets.size() < np) {
		return;
	}
	bool moved = false;
	for (int k = 0; k < np; k++) {
		const int i = pin_idx_[k];
		const Vector3 t = targets[k];
		if ((pos_[i] - t).length_squared() > DIRTY_EPS2) {
			moved = true;
		}
		pos_[i] = t;
		prev_[i] = t;
	}
	if (moved) {
		dirty_ = true;
	}
}

void ClothSolver::clear_colliders() {
	colliders_.clear();
}

void ClothSolver::add_collider(bool capsule, double radius, const PackedInt32Array &verts) {
	Collider c;
	c.capsule = capsule;
	c.radius = (float)radius;
	const int n = verts.size();
	if (n > 0) {
		const int32_t *vp = verts.ptr();
		c.verts.assign(vp, vp + n);
	}
	colliders_.push_back(c);
}

void ClothSolver::update_colliders(const PackedVector3Array &pa, const PackedVector3Array &pb, const PackedFloat32Array &radii) {
	const int n = (int)colliders_.size();
	if (pa.size() < n || pb.size() < n || radii.size() < n) {
		return;
	}
	for (int i = 0; i < n; i++) {
		colliders_[i].pa = pa[i];
		colliders_[i].pb = pb[i];
		colliders_[i].radius = radii[i];
	}
}

void ClothSolver::push_out_sphere(const Collider &c, double strength, bool &touched) {
	const real_t radius = (real_t)c.radius;
	const Vector3 &center = c.pa;
	for (size_t k = 0; k < c.verts.size(); k++) {
		const int i = c.verts[k];
		if (inv_mass_[i] <= 0.0f) {
			continue;
		}
		const Vector3 d = pos_[i] - center;
		const real_t dd = d.length();
		if (dd >= radius || dd < (real_t)LEN_EPS) {
			continue;
		}
		pos_[i] += d * ((radius - dd) / dd * (real_t)strength);
		touched = true;
	}
}

void ClothSolver::push_out_capsule(const Collider &c, double strength, bool &touched) {
	const real_t radius = (real_t)c.radius;
	const Vector3 ab = c.pb - c.pa;
	const real_t ab2 = ab.length_squared();
	for (size_t k = 0; k < c.verts.size(); k++) {
		const int i = c.verts[k];
		if (inv_mass_[i] <= 0.0f) {
			continue;
		}
		const Vector3 d = pos_[i] - c.pa;
		real_t t = 0.0;
		if (ab2 > (real_t)SEG_EPS2) {
			const real_t dot = d.dot(ab) / ab2;
			t = dot < 0.0 ? 0.0 : (dot > 1.0 ? 1.0 : dot);
		}
		const Vector3 dv = pos_[i] - (c.pa + ab * t);
		const real_t dd = dv.length();
		if (dd >= radius || dd < (real_t)LEN_EPS) {
			continue;
		}
		pos_[i] += dv * ((radius - dd) / dd * (real_t)strength);
		touched = true;
	}
}

void ClothSolver::collide_body(double strength) {
	bool touched = false;
	for (size_t c = 0; c < colliders_.size(); c++) {
		if (colliders_[c].verts.empty()) {
			continue;
		}
		if (colliders_[c].capsule) {
			push_out_capsule(colliders_[c], strength, touched);
		} else {
			push_out_sphere(colliders_[c], strength, touched);
		}
	}
	if (touched) {
		dirty_ = true;
	}
}

void ClothSolver::collide_hands(const PackedVector3Array &centers, const PackedFloat32Array &radii, double strength) {
	const int count = centers.size();
	if (count == 0 || radii.size() < count) {
		return;
	}
	// 总 AABB 粗筛（手通常只占模型周围一小角），与 GDScript 版一致
	Vector3 mn(0, 0, 0);
	Vector3 mx(0, 0, 0);
	bool first = true;
	for (int k = 0; k < count; k++) {
		const Vector3 c = centers[k];
		const real_t r = (real_t)radii[k];
		const Vector3 lo(c.x - r, c.y - r, c.z - r);
		const Vector3 hi(c.x + r, c.y + r, c.z + r);
		if (first) {
			mn = lo;
			mx = hi;
			first = false;
		} else {
			mn = Vector3(mn.x < lo.x ? mn.x : lo.x, mn.y < lo.y ? mn.y : lo.y, mn.z < lo.z ? mn.z : lo.z);
			mx = Vector3(mx.x > hi.x ? mx.x : hi.x, mx.y > hi.y ? mx.y : hi.y, mx.z > hi.z ? mx.z : hi.z);
		}
	}
	bool touched = false;
	const int n = (int)pos_.size();
	for (int i = 0; i < n; i++) {
		if (inv_mass_[i] <= 0.0f) {
			continue;
		}
		const Vector3 p0 = pos_[i];
		if (p0.x < mn.x || p0.x > mx.x || p0.y < mn.y || p0.y > mx.y || p0.z < mn.z || p0.z > mx.z) {
			continue;
		}
		Vector3 p = p0;
		for (int k = 0; k < count; k++) {
			const real_t r = (real_t)radii[k];
			const Vector3 d = p - centers[k];
			const real_t dd = d.length();
			if (dd >= r || dd < (real_t)LEN_EPS) {
				continue;
			}
			p += d * ((r - dd) / dd * (real_t)strength);
			touched = true;
		}
		pos_[i] = p;
	}
	if (touched) {
		dirty_ = true;
	}
}

void ClothSolver::set_grabbed(const PackedInt32Array &verts) {
	const int n = verts.size();
	const int32_t *vp = verts.ptr();
	for (int k = 0; k < n; k++) {
		const int i = vp[k];
		inv_mass_[i] = 0.0f;
		prev_[i] = pos_[i]; // 抓取瞬间不注入速度
	}
	dirty_ = true;
}

void ClothSolver::release_grabbed(const PackedInt32Array &verts) {
	const int n = verts.size();
	const int32_t *vp = verts.ptr();
	for (int k = 0; k < n; k++) {
		inv_mass_[vp[k]] = 1.0f; // prev/pos 保持最后一帧差值，速度自然交还积分器
	}
}

void ClothSolver::move_points(const PackedInt32Array &indices, const PackedVector3Array &positions) {
	const int n = indices.size();
	if (positions.size() < n) {
		return;
	}
	const int32_t *ip = indices.ptr();
	for (int k = 0; k < n; k++) {
		const int i = ip[k];
		prev_[i] = pos_[i];
		pos_[i] = positions[k];
	}
	dirty_ = true;
}

void ClothSolver::force_set_point(int32_t index, const Vector3 &position) {
	if (index < 0 || index >= (int32_t)pos_.size()) {
		return;
	}
	pos_[index] = position;
	prev_[index] = position;
	dirty_ = true;
}

void ClothSolver::set_rest_skin(const PackedInt32Array &bones, const PackedFloat32Array &weights) {
	const int n = std::min(bones.size(), weights.size());
	skin_bones_.clear();
	skin_weights_.clear();
	rest_deltas_.clear();
	if (n <= 0) {
		skin_active_ = false;
		return;
	}
	const int32_t *bp = bones.ptr();
	const float *wp = weights.ptr();
	skin_bones_.assign(bp, bp + n);
	skin_weights_.assign(wp, wp + n);
	skin_active_ = true;
}

void ClothSolver::update_rest_deltas(const PackedFloat32Array &deltas) {
	// 布局：每骨骼 12 floats = basis 三列(x,y,z) + origin，与 GDScript 侧
	// Transform3D * Vector3 展开一致。与上轮逐分量比较，目标动了就并入 dirty——
	// 极慢转头时弹簧注入的每帧速度可能低于 DIRTY_EPS，单靠速度检查会漏上传。
	const int n = deltas.size() - deltas.size() % 12;
	if (n <= 0 || !skin_active_) {
		return;
	}
	const float *dp = deltas.ptr();
	bool moved = rest_deltas_.size() != (size_t)n;
	if (!moved) {
		for (int k = 0; k < n; k++) {
			if (std::abs(dp[k] - rest_deltas_[k]) > 1e-6f) {
				moved = true;
				break;
			}
		}
	}
	if (rest_deltas_.size() != (size_t)n) {
		rest_deltas_.resize(n);
	}
	std::memcpy(rest_deltas_.data(), dp, sizeof(float) * (size_t)n);
	deltas_moved_ = moved;
}

Vector3 ClothSolver::rest_target(int32_t i) const {
	// 未喂蒙皮数据时退回静态 rest（与旧行为逐位一致）
	if (!skin_active_) {
		return rest_[i];
	}
	const int base = i * 4;
	if ((size_t)(base + 4) > skin_bones_.size() || (size_t)(base + 4) > skin_weights_.size()) {
		return rest_[i];
	}
	const Vector3 &r = rest_[i];
	Vector3 out(0.0, 0.0, 0.0);
	real_t wsum = 0.0;
	for (int k = 0; k < 4; k++) {
		const real_t w = (real_t)skin_weights_[base + k];
		const int32_t b = skin_bones_[base + k];
		if (w <= 0.0 || b < 0) {
			continue;
		}
		const size_t off = (size_t)b * 12;
		if (off + 12 > rest_deltas_.size()) {
			continue;
		}
		const float *d = &rest_deltas_[off];
		out += Vector3(
					   (real_t)d[0] * r.x + (real_t)d[3] * r.y + (real_t)d[6] * r.z + (real_t)d[9],
					   (real_t)d[1] * r.x + (real_t)d[4] * r.y + (real_t)d[7] * r.z + (real_t)d[10],
					   (real_t)d[2] * r.x + (real_t)d[5] * r.y + (real_t)d[8] * r.z + (real_t)d[11]) *
				w;
		wsum += w;
	}
	if (wsum <= (real_t)1e-6) {
		return rest_[i]; // 无有效权重（无蒙皮数据顶点）：保持静态 rest
	}
	return out / wsum;
}

void ClothSolver::integrate(double delta, const Vector3 &down, double rest_strength, double rest_damping, double gravity, double damping) {
	// 复刻 skirt_cloth.gd::_integrate：重力 → 回位弹簧 → 阻尼 → Verlet
	const Vector3 acceleration = down * (real_t)gravity;
	const Vector3 g = acceleration * (real_t)(delta * delta);
	const real_t rps = (real_t)rest_strength;
	const real_t rpd = (real_t)rest_damping;
	const real_t damp = (real_t)damping;
	bool moved = deltas_moved_; // 回位目标随骨骼移动也算可见变化（低速转头兜底）
	deltas_moved_ = false;
	const int n = (int)pos_.size();
	for (int i = 0; i < n; i++) {
		if (inv_mass_[i] <= 0.0f) {
			continue;
		}
		Vector3 vel = (pos_[i] - prev_[i]) * damp;
		if (rps > 0.0) {
			const Vector3 to_rest = rest_target(i) - pos_[i];
			vel += to_rest * (rps * (real_t)delta);
			if (rpd > 0.0) {
				const Vector3 scaled = vel * (1.0 - rpd);
				vel = vel + (scaled - vel) * rpd; // 等价 vel.lerp(vel * (1-rpd), rpd)
			}
		}
		prev_[i] = pos_[i];
		pos_[i] = pos_[i] + vel + g;
		if (vel.length_squared() > DIRTY_EPS2) {
			moved = true;
		}
	}
	if (moved) {
		dirty_ = true;
	}
}

void ClothSolver::project_edges(const std::vector<int32_t> &ea, const std::vector<int32_t> &eb, const std::vector<float> &elen, double stiffness) {
	// 复刻 _project_distance：按逆质量加权，把两点沿连线投影回静止长度。
	// 注意：与 GDScript 一致，约束投影本身不置 dirty。
	const real_t stiff = (real_t)stiffness;
	const int m = (int)ea.size();
	for (int e = 0; e < m; e++) {
		const int a = ea[e];
		const int b = eb[e];
		const real_t wa = inv_mass_[a];
		const real_t wb = inv_mass_[b];
		const real_t wsum = wa + wb;
		if (wsum <= 0.0) {
			continue;
		}
		const Vector3 d = pos_[b] - pos_[a];
		const real_t len = d.length();
		if (len < (real_t)LEN_EPS) {
			continue;
		}
		const Vector3 corr = d * (((len - (real_t)elen[e]) / len) * stiff);
		pos_[a] += corr * (wa / wsum);
		pos_[b] -= corr * (wb / wsum);
	}
}

void ClothSolver::solve(int32_t iterations, double structural_stiffness, double bending_stiffness, double body_strength) {
	for (int32_t it = 0; it < iterations; it++) {
		project_edges(sa_, sb_, slen_, structural_stiffness);
		project_edges(ba_, bb_, blen_, bending_stiffness);
		collide_body(body_strength);
	}
}

int32_t ClothSolver::solve_nonstretch(int32_t max_iterations) {
	// 复刻 _solve_nonstretch_structural：只禁止超长（允许压缩），一轮无修正提前退出
	int32_t rounds = 0;
	const int m = (int)sa_.size();
	for (int32_t it = 0; it < max_iterations; it++) {
		bool touched = false;
		for (int e = 0; e < m; e++) {
			const int a = sa_[e];
			const int b = sb_[e];
			const real_t wa = inv_mass_[a];
			const real_t wb = inv_mass_[b];
			const real_t wsum = wa + wb;
			if (wsum <= 0.0) {
				continue;
			}
			const Vector3 d = pos_[b] - pos_[a];
			const real_t rl = (real_t)slen_[e];
			const real_t l2 = d.length_squared();
			if (l2 <= rl * rl || l2 < (real_t)1e-12) {
				continue;
			}
			const real_t len = std::sqrt(l2);
			const Vector3 corr = d * ((len - rl) / len);
			pos_[a] += corr * (wa / wsum);
			pos_[b] -= corr * (wb / wsum);
			touched = true;
		}
		rounds++;
		if (!touched) {
			break;
		}
	}
	return rounds;
}

PackedVector3Array ClothSolver::compute_normals(const PackedInt32Array &indices, double normal_sign) {
	// 复刻 _recompute_normals：面积加权叉积法线 + 全局符号修正（零向量保持零）
	const int n = (int)pos_.size();
	PackedVector3Array out;
	out.resize(n);
	if (n == 0) {
		return out;
	}
	std::vector<Vector3> acc(n, Vector3(0, 0, 0));
	const int tri_count = indices.size() / 3;
	const int32_t *ip = indices.ptr();
	for (int t = 0; t < tri_count; t++) {
		const int a = ip[t * 3 + 0];
		const int b = ip[t * 3 + 1];
		const int c = ip[t * 3 + 2];
		const Vector3 cn = (pos_[b] - pos_[a]).cross(pos_[c] - pos_[a]);
		acc[a] += cn;
		acc[b] += cn;
		acc[c] += cn;
	}
	const real_t sign = (real_t)normal_sign;
	Vector3 *wp = out.ptrw();
	for (int i = 0; i < n; i++) {
		const real_t len = acc[i].length();
		wp[i] = (len != 0.0 ? acc[i] / len : Vector3(0, 0, 0)) * sign;
	}
	return out;
}

PackedVector3Array ClothSolver::get_positions() const {
	PackedVector3Array out;
	const int n = (int)pos_.size();
	out.resize(n);
	if (n > 0) {
		// 单精度构建下 godot-cpp Vector3 与引擎 packed 布局一致，直接整块拷贝
		Vector3 *wp = out.ptrw();
		memcpy(wp, pos_.data(), sizeof(Vector3) * (size_t)n);
	}
	return out;
}

bool ClothSolver::take_dirty() {
	const bool d = dirty_;
	dirty_ = false;
	return d;
}

int32_t ClothSolver::get_count() const {
	return (int32_t)pos_.size();
}

} // namespace godot
