#ifndef GIGANT_MULTIMESH_H
#define GIGANT_MULTIMESH_H

#include <godot_cpp/classes/multi_mesh.hpp>
#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/templates/hash_map.hpp>
#include <godot_cpp/variant/color.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_int64_array.hpp>
#include <godot_cpp/variant/transform3d.hpp>

#include <cstdint>
#include <vector>

namespace godot {

/// MultiMesh 密集数组尾部交换池（ADR-03 / ADR-13，PoC-03 核心模块）：
/// 维护"全局逻辑 ID ↔ 缓冲区索引"双向映射与每实例权威变换副本；
/// 移除实例时把末尾活跃实例交换进被移除槽位并递减 visible_instance_count，
/// 每次移除至多发生 1 次单实例 RS 写入，生命周期内从不调用 set_buffer（零全量重传）。
/// 缓冲容量在 attach 时一次性分配，此后 instance_count 不再变化。
class GigantMultiMeshPool : public RefCounted {
	GDCLASS(GigantMultiMeshPool, RefCounted)

public:
	/// 一次性附加到 MultiMesh 并分配容量（instance_count = capacity）。重复附加先清理旧状态。
	bool attach(const Ref<MultiMesh> &p_multimesh, int64_t p_capacity);
	/// 同 attach，允许开启每实例颜色（set_use_colors 必须在 set_instance_count 前调用）。
	bool attach_with_colors(const Ref<MultiMesh> &p_multimesh, int64_t p_capacity, bool p_use_colors);

	int64_t get_capacity() const;
	int64_t get_active_count() const;

	/// 尾部追加实例。logical_id 必须唯一，重复或超容量返回 false。
	bool add_instance(int64_t p_logical_id, const Transform3D &p_transform);
	/// 尾部追加带逐实例颜色的实例（attach_with_colors(..., true) 时写入 instance_color）。
	bool add_instance_colored(int64_t p_logical_id, const Transform3D &p_transform, const Color &p_color);
	bool update_instance_transform(int64_t p_logical_id, const Transform3D &p_transform);
	bool update_instance_color(int64_t p_logical_id, const Color &p_color);

	/// 尾部交换移除单实例。逻辑 ID 不存在返回 false。
	bool remove_instance(int64_t p_logical_id);

	/// 浮动原点同步平移：将所有活跃实例变换原点加上 p_offset 并写入 MultiMesh（O(active)）。
	int64_t shift_all_transforms(const Vector3 &p_offset);

	/// 单帧批量移除（PoC-03 基准入口）。返回：
	/// { removed, elapsed_usec, transform_updates, visible_count_updates, buffer_uploads }
	/// 计数为累计值，调用方按批求增量；elapsed_usec 为本批 C++ 侧耗时（steady_clock）。
	Dictionary remove_batch(const PackedInt64Array &p_logical_ids);

	// ---- 映射查询（逻辑 ID ↔ 缓冲区索引）----
	/// 逻辑 ID → 缓冲区索引；不存在返回 -1。
	int64_t get_instance_index(int64_t p_logical_id) const;
	/// 缓冲区索引 → 逻辑 ID；索引无效返回 -1。
	int64_t get_logical_id_at(int64_t p_index) const;
	/// C++ 侧自持的权威变换（headless 下 RS 不回读实例数据，见 ADR-13 §2）。
	Transform3D get_transform_by_index(int64_t p_index) const;

	/// 全量双向一致性校验（PoC 断言 100% 一致）。返回：
	/// { consistent, checked_pairs, active_count, visible_count, capacity, errors }
	Dictionary verify_mapping() const;

	/// 可观测计数（证明零全量重传）：
	/// { adds, removals, transform_updates, visible_count_updates, buffer_uploads, allocations }
	Dictionary get_metrics() const;

	/// 清空全部状态（释放缓冲与映射；重新 attach 可重分配）。
	void clear();

	/// 软复位：清空映射与活跃实例，但**保留**已分配的缓冲容量与 MultiMesh 附加
	/// （instance_count 不变、visible_instance_count 归零；不发生缓冲重分配/重传）。
	/// 供排空后重填复用（正式用法：区块对象池复用同一缓冲）。
	void reset();

	static void _bind_methods();

private:
	Ref<MultiMesh> multimesh;

	/// 正向映射：全局逻辑 ID → 缓冲区索引（哈希表，键空间稀疏）。
	HashMap<int64_t, int32_t> index_of_id;
	/// 反向映射：缓冲区索引 → 逻辑 ID（密集数组，键空间 [0, active) 稠密整型，
	/// 恒等散列即最优哈希，见 ADR-13 §2）。
	std::vector<int64_t> id_at_index;
	/// 权威变换副本（与 id_at_index 同长，索引一致）。
	std::vector<Transform3D> transform_at_index;
	/// 逐实例颜色副本（use_colors == true 时与 id_at_index 同长）。
	std::vector<Color> color_at_index;

	bool use_colors = false;
	int32_t active = 0;
	int32_t capacity = 0;

	// 可观测计数
	int64_t adds = 0;
	int64_t removals = 0;
	int64_t transform_updates = 0;
	int64_t visible_count_updates = 0;
	int64_t buffer_uploads = 0;
	int64_t allocations = 0;

	/// 尾部交换核心（ADR-13 §3）。前提：id 在正向表中且索引 < active。
	void _remove_mapped(int64_t p_logical_id, int32_t p_index);
};

} // namespace godot

#endif // GIGANT_MULTIMESH_H
