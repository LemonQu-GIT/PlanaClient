#ifndef PLANACLOTH_CLOTH_SOLVER_H
#define PLANACLOTH_CLOTH_SOLVER_H

// skirt_cloth.gd 的 C++ 内核：把每帧最热的循环（Verlet 积分 / PBD 距离投影 /
// 身体与手部碰撞 / 法线重算）搬进 GDExtension，GDScript 侧只保留骨骼读取、
// 钉扎目标计算、抓取判定与网格上传。
// 数学语义逐条复刻 skirt_cloth.gd，包括 dirty 判定阈值与提前退出条件。

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_vector3_array.hpp>
#include <godot_cpp/variant/vector3.hpp>

#include <vector>

namespace godot {

class ClothSolver : public RefCounted {
	GDCLASS(ClothSolver, RefCounted)

private:
	std::vector<Vector3> pos_;      // 当前质点位置（模型空间）
	std::vector<Vector3> prev_;     // 上一帧位置（Verlet 隐式速度）
	std::vector<Vector3> rest_;     // 静止位置（回位弹簧基准）
	std::vector<float> inv_mass_;   // 逆质量（0 = 钉死/抓取锚点）

	std::vector<int32_t> sa_, sb_;  // 结构边（软约束，逐迭代刚度投影）
	std::vector<float> slen_;
	std::vector<int32_t> ba_, bb_;  // 弯曲约束（共边三角形对顶点）
	std::vector<float> blen_;

	std::vector<int32_t> pin_idx_;  // 钉扎质点（每帧贴骨骼）

	// 回位弹簧目标的蒙皮数据：目标 = Σ w·(骨骼当帧全局位姿×bind 位姿)·rest，
	// rest 姿态下增量为单位阵（与静态 rest 恒等），骨骼转动时目标跟随骨骼——
	// 否则头巾类配饰会被弹簧拉回「头没转」的静态姿态。
	std::vector<int32_t> skin_bones_;   // 每质点 4 个骨骼引用（指向 rest_deltas_ 列表）
	std::vector<float> skin_weights_;   // 每质点 4 个权重（GDScript 侧已归一化）
	std::vector<float> rest_deltas_;    // 每个被引用骨骼 12 floats：basis 三列 + origin
	bool skin_active_ = false;
	bool deltas_moved_ = false;         // 本轮增量相对上轮变化（integrate 时并入 dirty）

	struct Collider {
		bool capsule = false;
		Vector3 pa, pb;             // 球：pa 生效；胶囊：pa-pb 线段
		float radius = 0.0f;
		std::vector<int32_t> verts; // 宽相位：静止姿态预建的邻接质点表
	};
	std::vector<Collider> colliders_;

	bool dirty_ = true;

	static constexpr double DIRTY_EPS2 = 1e-8;   // 位移平方阈值（0.1mm），与 GDScript 一致
	static constexpr double LEN_EPS = 1e-6;      // 长度下限，避免除零
	static constexpr double SEG_EPS2 = 1e-6;     // 胶囊线段长度平方下限

	void project_edges(const std::vector<int32_t> &ea, const std::vector<int32_t> &eb, const std::vector<float> &elen, double stiffness);
	void push_out_sphere(const Collider &c, double strength, bool &touched);
	void push_out_capsule(const Collider &c, double strength, bool &touched);
	Vector3 rest_target(int32_t i) const;

protected:
	static void _bind_methods();

public:
	ClothSolver() = default;
	~ClothSolver() = default;

	void setup(const PackedVector3Array &rest);
	void set_constraints(const PackedInt32Array &sa, const PackedInt32Array &sb, const PackedFloat32Array &slen,
			const PackedInt32Array &ba, const PackedInt32Array &bb, const PackedFloat32Array &blen);
	void set_pins(const PackedInt32Array &indices);
	void update_pin_positions(const PackedVector3Array &targets);
	void set_rest_skin(const PackedInt32Array &bones, const PackedFloat32Array &weights);
	void update_rest_deltas(const PackedFloat32Array &deltas);

	void clear_colliders();
	void add_collider(bool capsule, double radius, const PackedInt32Array &verts);
	void update_colliders(const PackedVector3Array &pa, const PackedVector3Array &pb, const PackedFloat32Array &radii);
	void collide_body(double strength);
	void collide_hands(const PackedVector3Array &centers, const PackedFloat32Array &radii, double strength);

	void set_grabbed(const PackedInt32Array &verts);
	void release_grabbed(const PackedInt32Array &verts);
	void move_points(const PackedInt32Array &indices, const PackedVector3Array &positions);
	void force_set_point(int32_t index, const Vector3 &position);

	void integrate(double delta, const Vector3 &down, double rest_strength, double rest_damping, double gravity, double damping);
	void solve(int32_t iterations, double structural_stiffness, double bending_stiffness, double body_strength);
	int32_t solve_nonstretch(int32_t max_iterations);
	PackedVector3Array compute_normals(const PackedInt32Array &indices, double normal_sign);

	PackedVector3Array get_positions() const;
	bool take_dirty();
	int32_t get_count() const;
};

} // namespace godot

#endif // PLANACLOTH_CLOTH_SOLVER_H
