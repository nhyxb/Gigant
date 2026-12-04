#ifndef GIGANT_CITY_H
#define GIGANT_CITY_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/classes/ref.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/vector3.hpp>

#include "gigant_terrain_height.h"
#include "gigant_world_delta.h"

#include <cstdint>
#include <vector>

namespace godot {

/// L1 纯 C++ 五层确定性城市生成与永久建筑 ID（ADR-16；设计文档 §四）。
///
/// 五层管线（全部无状态纯函数，零 Godot 场景树节点依赖——设计文档 §二 L1 行；
/// 可被 GigantStreamScheduler 后台线程安全调用）：
///   * L1 大区域（12288 m 格）：城市聚落锚点；与宏观河谷浅滩正联动
///     （浅滩平地概率加成）、深河道/过陡山坡/远域山脊避让（ADR-16 §4）；
///   * L2 区域交通（≤24000 m）：城市间轴对齐 L 形主干走廊 + 跨河桥梁锚点
///     （阶段 3 巨人漫游引导预留数据；ADR-16 §5）；
///   * L3 城市功能分区（名义直径约 4.10–7.68 km）：CBD/商业/住宅/工业/郊野
///     五类，8 扇区径向扰动打破正圆（ADR-16 §6）；
///   * L4 街区与路网（128 m 街区 ∈64–256 m）：街道段/十字路口隐式路网 +
///     每街区独立 2 m 量化阶梯台地（不把城市压成超平坦）+ 16×16 @4 m
///     地表控制/路网权重（u_layer3_control 数据源；ADR-16 §7/§9）；
///   * L5 建筑槽位与永久 ID：每街区 ≤16 槽，uint64 永久 ID =
///     hash(BUILDING_ID_VERSION, seed, block_x, block_z, lot)——
///     严禁按加载顺序自增（设计文档 §四铁律；ADR-16 §8）。
///
/// 确定性合同（ADR-16 §11）：仅 +−×÷ / floor / clamp / abs / IEEE sqrt 与整数哈希，
/// 零 cos/sin/pow/libm 黑盒（朝向四向轴对齐、走廊 L 形、扇区符号判定）；
/// 构建沿 SConstruct -ffp-contract=off。高度/河道/山脊语义一律经
/// GigantTerrainHeight 公开采样（ADR-15 §6 单一权威源）。
///
/// 线程安全合同（ADR-16 §10）：setup 后全部生成方法为 const 且无共享可变态
/// （无缓存/计数器/惰性初始化），任意并发调用安全。
class GigantCityGenerator : public RefCounted {
	GDCLASS(GigantCityGenerator, RefCounted)

public:
	// ---- 版本号（ADR-16 §3；变更必须递增，旧版本语义永不原地修改）----
	static constexpr int64_t LEGACY_CITY_ALGORITHM_VERSION = 3;
	static constexpr int64_t CITY_ALGORITHM_VERSION = 4; ///< 五层管线形态/阈值版本
	static constexpr int64_t LEGACY_BUILDING_ID_VERSION = 1;
	static constexpr int64_t BUILDING_ID_VERSION = 2; ///< 永久建筑 ID 哈希域版本

	// ---- 层尺度（ADR-16 §2）----
	static constexpr int64_t L1_CELL_M = 12288; ///< L1 大区域格（∈10–50 km）
	static constexpr int64_t BLOCK_M = 128; ///< L4 街区格（∈64–256 m）
	static constexpr int64_t SURFACE_N = 16; ///< 地表控制 16×16 @4 m/区块
	static constexpr double SURFACE_STEP_M = 4.0;

	// ---- L1 锚点阈值（ADR-16 §4）----
	static constexpr double ANCHOR_P_BASE = 0.80; ///< 基准存在概率，锚点仍需通过地形校验
	static constexpr double ANCHOR_P_SHALLOW_BONUS = 0.20; ///< 河谷浅滩加成
	static constexpr int ANCHOR_SITE_ATTEMPTS = 3;
	static constexpr double ANCHOR_SHALLOW_LO = -1.2; ///< 浅滩带下界（river 下切）
	static constexpr double ANCHOR_SHALLOW_HI = -0.15; ///< 浅滩带上界
	static constexpr double ANCHOR_RIVER_REJECT_M = -1.2; ///< 深河道禁城
	static constexpr double ANCHOR_MAX_GRADE = 0.15; ///< 过陡山坡禁城（±128 m）
	static constexpr double ANCHOR_RIDGE_REJECT_M = 180.0; ///< 山脊线带避让（ridge 层门控外
	/// 全场 0–250 m，仅脊线带 ≥180 m 拒绝；山坡缓坡由坡度校验把关，防止双重过滤）
	static constexpr double CITY_R_MIN_M = 2048.0; ///< 城市半径下限
	static constexpr double CITY_R_SPAN_M = 1792.0; ///< 城市半径跨度（上限 3840）
	static constexpr double CITY_GRADING_EDGE = 1.25; ///< 整地过渡的最远半径
	static constexpr int64_t ANCHOR_JITTER_MAX_M =
			L1_CELL_M / 2 - int64_t(CITY_GRADING_EDGE * (CITY_R_MIN_M + CITY_R_SPAN_M));

	// ---- L2 走廊阈值（ADR-16 §5）----
	static constexpr double CORRIDOR_MAX_LEN_M = 24000.0; ///< 连接距离上限
	static constexpr double CORRIDOR_HALF_M = 14.0; ///< 走廊半宽
	static constexpr double CORRIDOR_FALLOFF_M = 6.0; ///< 走廊权重衰减带
	static constexpr double BRIDGE_RIVER_M = -2.0; ///< 桥梁锚点深槽阈值（64 m 步进）
	static constexpr int64_t BRIDGE_STEP_M = 64;

	// ---- L3 分区阈值（ADR-16 §6，r_eff = ratio × (1 + 0.18 × 扇区扰动)）----
	static constexpr double ZONE_R_CBD = 0.20;
	static constexpr double ZONE_R_COMMERCIAL = 0.42;
	static constexpr double ZONE_R_RESIDENTIAL = 0.70;
	static constexpr double ZONE_R_INDUSTRIAL = 0.92;
	static constexpr double ZONE_SECTOR_BIAS = 0.18;
	static_assert(CITY_GRADING_EDGE * (1.0 - ZONE_SECTOR_BIAS) >= 1.0);
	static_assert(ANCHOR_JITTER_MAX_M > 0);

	// ---- L4 街区阈值（ADR-16 §7）----
	static constexpr double BLOCK_RIVER_REJECT_M = -0.8; ///< 河道禁建
	static constexpr double BLOCK_MAX_GRADE = 0.25; ///< 陡坡禁建（56 m 对角）
	static constexpr double TERRACE_STEP_M = 2.0; ///< 台地量化阶
	static constexpr double ROAD_HALF_M = 8.0; ///< 街道半宽
	static constexpr double ROAD_FALLOFF_M = 4.0; ///< 街道权重衰减带
	static constexpr double ROAD_MARGIN_M = 8.0; ///< 街区内让空（112 m 内庭）

	// ---- 分区与类别枚举（GDScript 侧同值断言）----
	static constexpr int64_t ZONE_WILDERNESS = 0;
	static constexpr int64_t ZONE_SUBURB = 1;
	static constexpr int64_t ZONE_RESIDENTIAL = 2;
	static constexpr int64_t ZONE_COMMERCIAL = 3;
	static constexpr int64_t ZONE_INDUSTRIAL = 4;
	static constexpr int64_t ZONE_CBD = 5;
	static constexpr int64_t CAT_RESIDENTIAL = 0;
	static constexpr int64_t CAT_COMMERCIAL = 1;
	static constexpr int64_t CAT_INDUSTRIAL = 2;
	static constexpr int64_t CAT_CBD = 3;
	static constexpr int64_t FAR_LOT_STRIDE = 7;

	GigantCityGenerator();
	~GigantCityGenerator() override;

	/// 初始化（世界种子 + 权威高度源；预热采样确保噪声基座就位，后台只读）。
	bool setup(int64_t p_world_seed, const Ref<GigantTerrainHeight> &p_height);
	bool uses_world(const Ref<GigantTerrainHeight> &p_height, int64_t p_seed) const {
		return initialized && height == p_height && world_seed == p_seed;
	}

	/// 生成完整城市区块负载（L1–L5 全确定性，无任何时序/计时字段——
	/// 同 seed 同坐标跨实例 var_to_bytes 按位一致；const 线程安全）。
	/// 结构见 ADR-16 §9：buildings / block_proxies / bridges / corridors /
	/// surface_control(16×16) / counts。
	Dictionary generate_chunk(int64_t p_chunk_x, int64_t p_chunk_z) const;

	struct Building {
		uint64_t id;
		double x, z, width, depth, height, base_y;
		int64_t durability, category, floors;
		double heading_deg = 0.0;
	};
	// Lifetime is one L1 query. Buildings are generated from their 64 m owner bucket.
	class BuildingQuery;
	class SurfaceQuery;

	/// 扫描区块周边 L1 格（chebyshev 环 0..max_ring_cells），返回最近城市锚点：
	/// { exists, l1_x, l1_z, anchor_wx, anchor_wz, radius_m, chunk_x, chunk_z }。
	Dictionary find_city_near(int64_t p_chunk_x, int64_t p_chunk_z, int64_t p_max_ring_cells) const;

	struct RoamingHint {
		double x;
		double z;
		bool corridor;
	};
	/// ADR-18: anchors and nearby points on real corridor segments inside the roaming circle.
	std::vector<RoamingHint> roaming_hints(double p_center_x, double p_center_z, double p_radius,
			double p_giant_x, double p_giant_z) const;

	/// 配置统计（无生成计数——生成路径 const 无共享可变态，线程安全合同）。
	Dictionary get_stats() const;
	Vector3 sample_layout_surface(double p_x, double p_z) const;
	std::vector<GigantTerrainHeight::CityAnchor> layout_sites(int64_t p_chunk_x, int64_t p_chunk_z) const;
	bool uses_city_layout() const { return height.is_valid() && height->get_city_layout(); }

	// ---- 常量查询（测试交叉核对 ADR-16 阈值）----
	static int64_t get_city_algorithm_version();
	static int64_t get_building_id_version();
	static int64_t get_l1_cell_m();
	static int64_t get_block_size_m();
	static int64_t get_surface_cells_per_side();

	static void _bind_methods();

private:
	/// 城市锚点（L1 校验通过后成立；ADR-16 §4）。
	using CityAnchor = GigantTerrainHeight::CityAnchor;

	/// L2 走廊（A → 角点 → B 的 L 形折线；ADR-16 §5）。
	struct Corridor {
		CityAnchor a;
		CityAnchor b;
		int64_t corner_x = 0;
		int64_t corner_z = 0;
		int64_t id_hash = 0;
	};

	int64_t world_seed = 0;
	bool initialized = false;
	Ref<GigantTerrainHeight> height; ///< 权威高度源（setup 后只读采样）

	Dictionary _generate_chunk(int64_t p_chunk_x, int64_t p_chunk_z, std::vector<Building> *p_buildings_only,
			const std::vector<CityAnchor> *p_region = nullptr) const;

	void _authored_buildings(int64_t p_chunk_x, int64_t p_chunk_z, const std::vector<CityAnchor> &p_cities,
			std::vector<Building> *p_logic, Array &r_buildings, Array &r_decorations, Array &r_proxies,
			int64_t (&r_categories)[4]) const;
	gigant::CityLayout::Surface _authored_surface(const std::vector<CityAnchor> &p_cities, double p_x, double p_z) const;
	const CityAnchor *_layout_anchor(const std::vector<CityAnchor> &p_cities, double p_x, double p_z) const;

	// ---- L1 ----
	/// L1 格锚点判定（存在性 + 禁建校验）；不存在时 exists=false。
	void _city_anchor(int64_t p_l1_x, int64_t p_l1_z, CityAnchor &r_out) const;
	/// 收集区块周边 3×3 L1 格内全部有效城市（固定扫描序，确定性）。
	void _gather_cities(int64_t p_chunk_x, int64_t p_chunk_z, std::vector<CityAnchor> &r_out) const;
	/// 点所属最近城市（并列取 (l1_x, l1_z) 字典序最小；无覆盖返回 -1）。
	int64_t _city_index_at(const std::vector<CityAnchor> &p_cities, double p_wx, double p_wz) const;
	/// 点所在扇区 0..7（sign/主轴符号判定，零三角函数）。
	static int64_t _sector_of(double p_dx, double p_dz);
	/// r_eff = ratio × (1 + 0.18 × signed_hash(city, sector))。
	double _r_eff(const CityAnchor &p_city, double p_wx, double p_wz) const;
	/// 点的分区（ZONE_*；无城市覆盖 = WILDERNESS）。
	int64_t _zone_at(const std::vector<CityAnchor> &p_cities, double p_wx, double p_wz) const;

	// ---- L2 ----
	/// 城市对走廊判定（8 邻域 + 距离上限；归属低坐标端避免重复）。
	bool _corridor_between(const CityAnchor &p_a, const CityAnchor &p_b, Corridor &r_out) const;
	/// 收集与区块 AABB（外扩走廊影响带）相交的走廊。
	void _gather_corridors(const std::vector<CityAnchor> &p_cities,
			int64_t p_chunk_x, int64_t p_chunk_z, std::vector<Corridor> &r_out) const;

	// ---- L4/L5 ----
	/// 点到轴对齐走廊折线的距离（两段）。
	double _corridor_dist(const Corridor &p_c, double p_wx, double p_wz) const;
	/// 街道段存在性（相邻街区在城 + 段哈希跳过；ADR-16 §7.4）。
	bool _street_segment_exists(const std::vector<CityAnchor> &p_cities,
			int64_t p_bx_a, int64_t p_bz_a, int64_t p_bx_b, int64_t p_bz_b) const;
	/// 街区在城内且通过河道/坡度校验（含台地基座输出）。
	bool _block_buildable(double p_center_wx, double p_center_wz, double &r_base_h) const;
	/// 地表控制采样（街道 + 走廊权重最大值；ADR-16 §9.2）。
	double _surface_weight(const std::vector<CityAnchor> &p_cities,
			const std::vector<Corridor> &p_corridors, double p_wx, double p_wz) const;

	// ---- 地形采样辅助（经 GigantTerrainHeight 公开 API；int64 世界米坐标）----
	/// 分层诊断采样（river / ridge 等层贡献）。
	double _layer_at(double p_wx, double p_wz, const char *p_layer) const;
	/// 权威静态高度（不含陨坑；ADR-15 §6）。
	double _height_at(double p_wx, double p_wz) const;
};

class GigantCityGenerator::BuildingQuery {
public:
	explicit BuildingQuery(const GigantCityGenerator &p_city) : city(p_city) {}
	std::vector<Building> buildings_at(gigant::ChunkCoord p_chunk);

private:
	const GigantCityGenerator &city;
	std::unordered_map<gigant::ChunkCoord, std::vector<CityAnchor>, gigant::ChunkHash> anchors_by_region;
};

// Render-thread cache of regional descriptors. No buildings or 64 m blocks are
// generated for this query.
class GigantCityGenerator::SurfaceQuery {
public:
	explicit SurfaceQuery(const GigantCityGenerator &p_city) : city(p_city) {}
	std::pair<double, double> sample(int64_t p_wx, int64_t p_wz, int64_t p_spacing);

	// Sparse L1 raster for distant coverage at a fixed world resolution.
	PackedByteArray rasterize(int64_t p_min_x, int64_t p_min_z, int p_size, int p_spacing) const;

private:
	struct Region {
		std::vector<CityAnchor> cities;
		std::vector<Corridor> corridors;
	};
	const CityAnchor &anchor_for(gigant::ChunkCoord p_cell);
	const GigantCityGenerator &city;
	std::unordered_map<gigant::ChunkCoord, Region, gigant::ChunkHash> regions;
	std::unordered_map<gigant::ChunkCoord, CityAnchor, gigant::ChunkHash> anchors;
};

} // namespace godot

#endif // GIGANT_CITY_H
