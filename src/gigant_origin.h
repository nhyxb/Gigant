#ifndef GIGANT_ORIGIN_H
#define GIGANT_ORIGIN_H

#include <godot_cpp/classes/node.hpp>
#include <godot_cpp/classes/node3d.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/typed_array.hpp>
#include <godot_cpp/variant/vector3.hpp>

#include <cstdint>
#include <vector>

namespace godot {

/// L2/L3 同步浮动原点管理器（ADR-01 / ADR-10）：参考点偏离原点超过阈值时，
/// 同步反向平移全部受管 Node3D 并显式调用 reset_physics_interpolation()，
/// 然后发射 origin_shifted(offset) 信号。本类只实现机制，不执行 PoC-02 实机实验。
class GigantFloatingOrigin : public Node {
	GDCLASS(GigantFloatingOrigin, Node)

public:
	GigantFloatingOrigin();
	~GigantFloatingOrigin() override;

	// ---- 触发阈值（米，XZ 平面距离，> 阈值才触发；默认 512）----
	void set_shift_threshold(double p_meters);
	double get_shift_threshold() const;

	// ---- 受管节点接口 ----
	bool register_node(Node3D *p_node);
	bool unregister_node(Node3D *p_node);
	TypedArray<Node3D> get_managed_nodes() const;
	int64_t get_managed_node_count() const;

	// ---- 原点全局状态（ADR-08 表示：int64 区块 + 规范化偏移）----
	void set_origin_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset);
	int64_t get_origin_chunk_x() const;
	int64_t get_origin_chunk_z() const;
	Vector3 get_origin_offset() const;

	// ---- 原点基准的坐标换算（复用 ADR-08 静态换算）----
	Vector3 local_from_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) const;
	Dictionary global_from_local(const Vector3 &p_local) const;

	// ---- 平移触发 ----
	/// 每帧传入参考点（主角/相机）局部坐标。XZ 距离 > shift_threshold 时触发平移并返回 true。
	bool update_reference_position(const Vector3 &p_local_position);

	// ---- 可观测面（断言用，ADR-10 §4）----
	Dictionary get_last_shift_report() const;
	int64_t get_shift_count() const;
	int64_t get_last_reset_calls() const;
	int64_t get_total_reset_calls() const;

	static void _bind_methods();

private:
	double shift_threshold = 512.0;

	int64_t origin_chunk_x = 0;
	int64_t origin_chunk_z = 0;
	double origin_off_x = 0.0;
	double origin_off_y = 0.0;
	double origin_off_z = 0.0;

	std::vector<uint64_t> managed;

	int64_t shift_count = 0;
	int64_t last_reset_calls = 0;
	int64_t total_reset_calls = 0;
	Dictionary last_report;

	Dictionary _build_report(bool p_applied, const Vector3 &p_offset, double p_distance) const;
};

} // namespace godot

#endif // GIGANT_ORIGIN_H
