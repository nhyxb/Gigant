#ifndef GIGANT_GRID_H
#define GIGANT_GRID_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/vector3.hpp>

#include <cstdint>

namespace godot {

/// 大世界坐标静态工具（ADR-08）：int64 区块网格（64 m × 64 m）与
/// 单精度局部坐标的双向换算。全部方法为静态，GDScript 以 GigantWorldGrid.xxx() 调用。
/// 换算内部一律使用 IEEE754 double 中间精度（非引擎全局 double，见 ADR-08）。
class GigantWorldGrid : public RefCounted {
	GDCLASS(GigantWorldGrid, RefCounted)

public:
	/// 区块边长（米）。2 的幂，保证换算中乘除 64 精确。
	static constexpr int64_t CHUNK_SIZE = 64;

	static int64_t get_chunk_size();

	/// 将 (chunk, offset) 规范化为标准形：offset.x/z ∈ [0, 64)，负偏移按 floor 语义向下进位。
	/// 返回 { chunk_x: int, chunk_z: int, offset: Vector3 }。
	static Dictionary normalize_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset);

	/// 全局 → 局部（以浮动原点为基准）。origin_offset.x/z 应为规范化偏移。
	static Vector3 global_to_local(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset,
			int64_t p_origin_chunk_x, int64_t p_origin_chunk_z, const Vector3 &p_origin_offset);

	/// 局部 → 全局。返回 { chunk_x: int, chunk_z: int, offset: Vector3 }。
	static Dictionary local_to_global(const Vector3 &p_local,
			int64_t p_origin_chunk_x, int64_t p_origin_chunk_z, const Vector3 &p_origin_offset);

	/// 全局 → 噪声格点（ADR-08 §6）。p_lattice_scale 必须为 2 的幂且 ∈ [1, 64]（米），
	/// 否则返回空 Dictionary。返回 { cell_x: int, cell_z: int, frac_x: float, frac_z: float }。
	static Dictionary global_to_lattice(int64_t p_chunk_x, int64_t p_chunk_z,
			float p_offset_x, float p_offset_z, double p_lattice_scale);

	static void _bind_methods();
};

} // namespace godot

/// C++ 内部零 Variant 开销的坐标换算（供 GigantFloatingOrigin / GigantLatticeNoise 直调）。
/// 语义与 GigantWorldGrid 暴露方法一致，合同见 ADR-08。
namespace gigant {
namespace grid {

static constexpr int64_t CHUNK_SIZE = 64;

/// 规范化：偏移按 floor 语义进/退位到 [0, CHUNK_SIZE)。
void normalize(int64_t &r_chunk_x, int64_t &r_chunk_z, double &r_off_x, double &r_off_z);

/// 全局 → 局部。返回 float 局部坐标（Y = 高度差）。
godot::Vector3 to_local(int64_t p_chunk_x, int64_t p_chunk_z,
		double p_off_x, double p_off_y, double p_off_z,
		int64_t p_origin_chunk_x, int64_t p_origin_chunk_z,
		double p_origin_off_x, double p_origin_off_y, double p_origin_off_z);

/// 局部 → 全局。Y 原样传递（世界高度，不参与网格）。
void to_global(const godot::Vector3 &p_local,
		int64_t p_origin_chunk_x, int64_t p_origin_chunk_z,
		double p_origin_off_x, double p_origin_off_y, double p_origin_off_z,
		int64_t &r_chunk_x, int64_t &r_chunk_z,
		double &r_off_x, double &r_off_y, double &r_off_z);

/// 全局 → 噪声格点。scale 必须为 2 的幂且 ∈ [1, 64]；失败返回 false。
bool to_lattice(int64_t p_chunk_x, int64_t p_chunk_z,
		double p_off_x, double p_off_z, double p_lattice_scale,
		int64_t &r_cell_x, int64_t &r_cell_z, double &r_frac_x, double &r_frac_z);

} // namespace grid
} // namespace gigant

#endif // GIGANT_GRID_H
