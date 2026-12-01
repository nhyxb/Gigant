#ifndef GIGANT_NOISE_H
#define GIGANT_NOISE_H

#include <godot_cpp/classes/ref_counted.hpp>

#include <cstdint>

namespace godot {

/// 确定性整数格点哈希噪声（ADR-09）：int64 格点坐标经 64 位整数哈希后做局部插值，
/// 大坐标不直接进入浮点噪声（设计文档 §三.2）。同一 seed + 格点 + 版本号在
/// Linux x86_64 与 Android ARM64 上输出按位一致。
class GigantLatticeNoise : public RefCounted {
	GDCLASS(GigantLatticeNoise, RefCounted)

public:
	/// 显式算法版本号（ADR-09 §5）：任何哈希常数/混合次序/插值方式的变更都必须递增此值，
	/// 旧版本语义永不原地修改。
	static constexpr int64_t NOISE_ALGORITHM_VERSION = 1;

	void set_world_seed(int64_t p_seed);
	int64_t get_world_seed() const;

	void set_algorithm_version(int64_t p_version);
	int64_t get_algorithm_version() const;

	/// 单个 int64 格点的哈希值，∈ [−1, 1)。纯整数路径，双端按位一致。
	float lattice_value_2d(int64_t p_cell_x, int64_t p_cell_z) const;

	/// 格点 + 小数插值采样，∈ [−1, 1]。frac 合同 ∈ [0, 1)，越界截断到 [0, 1)。
	/// 内部 double 插值 + quintic fade，最终 cast float。
	float sample_2d(int64_t p_cell_x, int64_t p_cell_z, float p_frac_x, float p_frac_z) const;

	/// 按全局位置采样（内部先经 ADR-08 global → lattice 换算，格点尺度必须是
	/// 2 的幂且 ∈ [1, 64] 米）。同一世界点无论以何种 (chunk, offset) 表示，输出按位一致。
	float sample_global_2d(int64_t p_chunk_x, int64_t p_chunk_z,
			float p_offset_x, float p_offset_z, double p_lattice_scale) const;

	static void _bind_methods();

private:
	int64_t world_seed = 0;
	int64_t algorithm_version = NOISE_ALGORITHM_VERSION;

	static uint64_t splitmix64(uint64_t p_value);
	static uint64_t hash_cell(uint64_t p_seed, uint64_t p_version, uint64_t p_cell_x, uint64_t p_cell_z);
	static double cell_value(uint64_t p_hash);
	static double quintic_fade(double p_t);
	double sample_2d_double(int64_t p_cell_x, int64_t p_cell_z, double p_frac_x, double p_frac_z) const;
};

} // namespace godot

#endif // GIGANT_NOISE_H
