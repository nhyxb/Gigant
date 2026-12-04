#ifndef GIGANT_TERRAIN_HEIGHT_H
#define GIGANT_TERRAIN_HEIGHT_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/classes/ref.hpp>
#include <godot_cpp/templates/vector.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/vector2.hpp>
#include <godot_cpp/variant/vector3.hpp>

#include "gigant_noise.h"
#include "gigant_city_layout.h"

#include <cstdint>
#include <memory>
#include <vector>

namespace godot {

/// 正式地形多层宏观地貌权威高度函数（ADR-15 §6；L1 语义：渲染 torus、物理圈高度场、
/// 后续城市放置共用同一高度源，杜绝多套实现漂移）。
///
/// 分层（全部确定性、跨端按位一致——仅 +−×÷ / floor / clamp / abs / IEEE sqrt 与 ADR-09 噪声；
/// 无 cos/pow 等 libm 黑盒；构建带 -ffp-contract=off）：
///   * base  ：8 m ×5 + 32 m ×2 双倍频缓起伏（承接 PoC-04 量级）；
///   * hills ：256 m 波长丘陵 + floor 量化台地（幅值 ~12 m，平滑阶地）；
///   * river ：512 m 波长 ridged 河谷网（1−|n| 脊线取谷线），谷底浅滩缓坡下切 ≤4 m
///             （设计文档 §三.4：河流设为可涉水浅滩）；
///   * ridge ：2048 m 山脊受 65536 m 盆地／山脉带调幅，按 1.5–4.5 km 门控平滑渐入。
///   * crater：CraterStamp 渲染层陨坑差分（ADR-05 §3.2：渲染层为权威数据源；纯算术四次碗形
///             (1−e²)²，跨端按位一致——cos 剖面仅存于 PoC-04 存档类）。
///
/// 波长 > 64 m 的层不经过 GigantLatticeNoise.sample_global_2d 的 [1,64] m 格点限制，改以
/// int64 世界格点 + double 小数分解直调 sample_2d（2 的幂波长 ≤ 65536 m，分解精确，
/// 不触碰 ADR-09 冻结契约，仅复用其哈希与 quintic fade）。
///
/// 精度合同（ADR-08）：int64 区块坐标；游戏世界 ±2^24 m 内换算无损。整数米采样
/// （渲染 torus 纹素与物理高度场全部为整数米格点）为按位一致合同路径；任意 (chunk, offset)
/// 表示的同一点换算到同一 double 世界坐标后输出按位一致。
class GigantTerrainHeight : public RefCounted {
	GDCLASS(GigantTerrainHeight, RefCounted)

public:
	/// 高度函数版本号（ADR-15 §6.4）：任何层参数/形态/常数变更必须递增，旧版本语义永不原地修改。
	static constexpr int64_t TERRAIN_HEIGHT_VERSION = 4;

	GigantTerrainHeight();
	~GigantTerrainHeight() override;

	// ---- 分层参数（ADR-15 §6.2 / ADR-17 §6：低频缓起伏，抑制城区蛋托碎包）----
	static constexpr double BASE1_WAVELENGTH = 64.0; ///< m（2 的幂）
	static constexpr double BASE1_AMP = 0.60; ///< m
	static constexpr double BASE2_WAVELENGTH = 128.0; ///< m
	static constexpr double BASE2_AMP = 2.20; ///< m
	static constexpr double HILLS_WAVELENGTH = 256.0; ///< m
	static constexpr double HILLS_AMP = 12.0; ///< m
	static constexpr double HILLS_TERRACE_LEVELS = 4.0; ///< 台地阶数
	static constexpr double HILLS_MEAN = 5.0; ///< 丘陵层取值范围 [-1, 11] 的均值
	static constexpr double RIVER_WAVELENGTH = 512.0; ///< m
	static constexpr double RIVER_DEPTH = 4.0; ///< m（浅滩下切上限）
	static constexpr double RIVER_HALF_BAND = 0.06; ///< 谷线带（|n| ≤ 此值为谷）
	static constexpr double RIVER_BANK_HALF_BAND = 0.11;
	static constexpr double RIDGE_WAVELENGTH = 2048.0; ///< m
	static constexpr double RIDGE_REGION_WAVELENGTH = 65536.0; ///< 连片盆地与山脉带
	static constexpr double RIDGE_AMP = 250.0; ///< m（"外围 0–250 m 远景山脊"上限）
	static constexpr double RIDGE_GATE_START_M = 1500.0; ///< 幅值渐升起点（离原点）
	static constexpr double RIDGE_GATE_END_M = 4500.0; ///< 幅值满幅点（离原点）

	void set_world_seed(int64_t p_seed);
	int64_t get_world_seed() const;
	static int64_t get_version();
	bool load_city_layout(const String &p_records, const String &p_surface);
	const gigant::CityLayout *get_city_layout() const { return city_layout.get(); }

	/// 全局采样（ADR-08 标准形 (chunk, offset)；含陨坑差分 = 渲染层真值）。
	float sample_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) const;
	/// 世界坐标采样（米；含陨坑差分）。
	float sample_world(double p_wx, double p_wz) const;
	/// 世界坐标采样（不含陨坑 = 物理层静态基座；ADR-05 方案 B：物理高度场为纯净宏观地貌）。
	float sample_world_base(double p_wx, double p_wz) const;
	/// The same height with the hill and ridge relief around its mean written to r_relief.
	/// Rendering attenuates only that part at high observation scales (ADR-20 表现层附录 §2).
	float sample_world_with_relief(double p_wx, double p_wz, double &r_relief) const;
	// The same land and ridge before the fordable river/bank profile is applied.
	float sample_world_before_river(double p_wx, double p_wz) const;
	/// 快速采样 river 层下切深度（<= 0，m；与 sample_layers_global["river"] 精确同源）。
	float sample_world_river(double p_wx, double p_wz) const;
	bool is_river_bed_or_bank(double p_wx, double p_wz) const;

	struct CityAnchor {
		int64_t l1_x = 0;
		int64_t l1_z = 0;
		int64_t ax = 0; ///< 锚点世界坐标（整数米）
		int64_t az = 0;
		double radius = 0.0;
	};
	/// Uses the raw terrain so settlement placement and grading share one anchor.
	CityAnchor sample_city_anchor(int64_t p_seed, int64_t p_l1_x, int64_t p_l1_z) const;

	/// 分层诊断采样（测试断言各层贡献用；含 base/hills/river/ridge/crater/total）。
	Dictionary sample_layers_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) const;

	/// 添加 CraterStamp 陨坑（渲染层权威数据；旋转角在入栈时一次性算好 cos/sin——
	/// 每次采样为纯算术；持久化按 ADR-02 语义存陨坑参数本身）。返回陨坑索引。
	int64_t add_crater(double p_cx, double p_cz, double p_semi_a, double p_semi_b,
			double p_rotation_deg, double p_depth);
	void clear_craters();
	int64_t get_crater_count() const;

	/// 批量烘焙 65×65 @1 m 区块高度场（物理圈负载；不含陨坑）。
	/// 返回 (n+1)² 行主序 PackedFloat32Array（iz 外圈 / ix 内圈，与 PoC-01 口径一致）。
	PackedFloat32Array bake_chunk_heightfield(int64_t p_chunk_x, int64_t p_chunk_z,
			int64_t p_cells_per_side) const;

	static void _bind_methods();

private:
	struct Crater {
		double cx = 0.0;
		double cz = 0.0;
		double semi_a = 1.0;
		double semi_b = 1.0;
		double cos_r = 1.0;
		double sin_r = 0.0;
		double depth = 1.0;
		double reach = 1.0; ///< max(semi_a, semi_b)
	};

	/// 惰性初始化需要 const 采样路径内可写（首次采样确保噪声基座就位；之后只读）。
	mutable Ref<GigantLatticeNoise> noise;
	std::vector<Crater> craters; ///< 顺序即索引（持久化语义）

	void _ensure_noise() const;

	/// λ 波长格点采样：int64 世界格点 + double 小数分解 → sample_2d（2 的幂 λ ≤ 65536）。
	double _sample_layer(double p_wx, double p_wz, double p_lambda) const;
	double _eval_raw_hills(double p_wx, double p_wz) const;
	double _eval_ridge(double p_wx, double p_wz) const;
	double _eval_ungraded_height(double p_wx, double p_wz) const;
	bool _is_city_site(double p_wx, double p_wz, double p_roll) const;
	const CityAnchor &_cached_city_anchor(double p_wx, double p_wz) const;
	double _eval_city_weight(double p_wx, double p_wz) const;
	double _authored_weight(const CityAnchor &p_anchor, double p_wx, double p_wz) const;
	std::unique_ptr<gigant::CityLayout> city_layout;

	/// 各层贡献（不含陨坑）。
	void _eval_base_layers(double p_wx, double p_wz,
			double &r_base, double &r_hills, double &r_river, double &r_ridge,
			bool p_shape_river = true) const;
	double _crater_delta(const Crater &p_c, double p_wx, double p_wz) const;
};

} // namespace godot

#endif // GIGANT_TERRAIN_HEIGHT_H
