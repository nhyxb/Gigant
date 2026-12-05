#include "gigant_city.h"

#include "gigant_grid.h"

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/core/math.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_int64_array.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <limits>

using namespace godot;

namespace {

constexpr int64_t CHUNK_M = gigant::grid::CHUNK_SIZE;

int64_t floor_div_i64(int64_t p_a, int64_t p_b) {
	int64_t q = p_a / p_b;
	int64_t r = p_a % p_b;
	if (r != 0 && ((r < 0) != (p_b < 0))) {
		q -= 1;
	}
	return q;
}

int64_t ceil_div_i64(int64_t p_a, int64_t p_b) {
	return -floor_div_i64(-p_a, p_b);
}

// ---- ADR-16 §3 私有哈希域（与 ADR-09 冻结常数独立；每函数首轮混入所属版本号）----
// splitmix64 标准混合 + 域标签链；h01 映射到 [0,1)（(h>>11)×2^-53，乘 2 的幂精确）。
constexpr uint64_t K_DOMAIN = 0xC2B2AE3D27D4EB4FULL;
constexpr uint64_t K_MIX = 0x165667B19E3779F9ULL;

constexpr uint64_t LBL_SECTOR = 5;
constexpr uint64_t LBL_INDUSTRY = 6;
constexpr uint64_t LBL_CORRIDOR = 7;
constexpr uint64_t LBL_STREET = 8;
constexpr uint64_t LBL_LOT = 9;
constexpr uint64_t LBL_BUILDING_ID = 10;

uint64_t sm64(uint64_t p_v) {
	p_v += 0x9E3779B97F4A7C15ULL;
	p_v = (p_v ^ (p_v >> 30)) * 0xBF58476D1CE4E5B9ULL;
	p_v = (p_v ^ (p_v >> 27)) * 0x94D049BB133111EBULL;
	return p_v ^ (p_v >> 31);
}

uint64_t mix64(uint64_t p_h, uint64_t p_v) {
	return sm64(p_h ^ sm64(p_v + K_MIX));
}

uint64_t domain(uint64_t p_label) {
	return sm64(p_label + K_DOMAIN);
}

double h01(uint64_t p_h) {
	return (double)(p_h >> 11) * (1.0 / 9007199254740992.0);
}

/// 道路/走廊权重衰减：d ≤ half → 1；half+band 以外 → 0；其间线性。
double road_falloff(double p_d, double p_half, double p_band) {
	if (p_d <= p_half) {
		return 1.0;
	}
	if (p_d >= p_half + p_band) {
		return 0.0;
	}
	return (p_half + p_band - p_d) / p_band;
}

const char *zone_name(int64_t p_zone) {
	switch (p_zone) {
		case GigantCityGenerator::ZONE_WILDERNESS: return "wilderness";
		case GigantCityGenerator::ZONE_SUBURB: return "suburb";
		case GigantCityGenerator::ZONE_RESIDENTIAL: return "residential";
		case GigantCityGenerator::ZONE_COMMERCIAL: return "commercial";
		case GigantCityGenerator::ZONE_INDUSTRIAL: return "industrial";
		case GigantCityGenerator::ZONE_CBD: return "cbd";
		default: return "unknown";
	}
}

const char *category_name(int64_t p_cat) {
	switch (p_cat) {
		case GigantCityGenerator::CAT_RESIDENTIAL: return "residential";
		case GigantCityGenerator::CAT_COMMERCIAL: return "commercial";
		case GigantCityGenerator::CAT_INDUSTRIAL: return "industrial";
		case GigantCityGenerator::CAT_CBD: return "cbd";
		default: return "unknown";
	}
}

} // namespace

// ---- 生命周期 ----

GigantCityGenerator::GigantCityGenerator() {
}

GigantCityGenerator::~GigantCityGenerator() {
}

bool GigantCityGenerator::setup(int64_t p_world_seed, const Ref<GigantTerrainHeight> &p_height) {
	ERR_FAIL_COND_V_MSG(initialized, false, "GigantCityGenerator.setup: already initialized");
	ERR_FAIL_COND_V_MSG(p_height.is_null(), false, "GigantCityGenerator.setup: height authority must not be null");
	world_seed = p_world_seed;
	height = p_height;
	// 预热：确保 GigantTerrainHeight 噪声基座就位（后台线程只读合同，ADR-16 §10）。
	height->sample_world_base(0.0, 0.0);
	height->sample_layers_global(0, 0, Vector3(0.0f, 0.0f, 0.0f));
	initialized = true;
	return true;
}

// ---- 地形采样辅助（int64 世界米坐标；经 GigantTerrainHeight 公开 API，单一权威源）----

double GigantCityGenerator::_height_at(double p_wx, double p_wz) const {
	return (double)height->sample_world_base(p_wx, p_wz);
}

double GigantCityGenerator::_layer_at(double p_wx, double p_wz, const char *p_layer) const {
	// 调用点全部为整数米坐标（锚点/街区角/桥点/地表样素），int64 分解精确。
	const int64_t chunk_x = floor_div_i64((int64_t)p_wx, CHUNK_M);
	const int64_t chunk_z = floor_div_i64((int64_t)p_wz, CHUNK_M);
	const double off_x = p_wx - (double)(chunk_x * CHUNK_M);
	const double off_z = p_wz - (double)(chunk_z * CHUNK_M);
	const Dictionary layers = height->sample_layers_global(chunk_x, chunk_z,
			Vector3((float)off_x, 0.0f, (float)off_z));
	return (double)layers[String(p_layer)];
}

// ---- L1：聚落锚点（ADR-16 §4）----

void GigantCityGenerator::_city_anchor(int64_t p_l1_x, int64_t p_l1_z, CityAnchor &r_out) const {
	r_out = height->sample_city_anchor(world_seed, p_l1_x, p_l1_z);
}

void GigantCityGenerator::_gather_cities(int64_t p_chunk_x, int64_t p_chunk_z,
		std::vector<CityAnchor> &r_out) const {
	const int64_t ccx = p_chunk_x * CHUNK_M + CHUNK_M / 2;
	const int64_t ccz = p_chunk_z * CHUNK_M + CHUNK_M / 2;
	const int64_t l1_cx = floor_div_i64(ccx, L1_CELL_M);
	const int64_t l1_cz = floor_div_i64(ccz, L1_CELL_M);
	for (int64_t dz = -1; dz <= 1; dz++) {
		for (int64_t dx = -1; dx <= 1; dx++) {
			CityAnchor a;
			_city_anchor(l1_cx + dx, l1_cz + dz, a);
			if (a.radius > 0.0) {
				r_out.push_back(a); // 固定扫描序 → 确定性
			}
		}
	}
}

int64_t GigantCityGenerator::_sector_of(double p_dx, double p_dz) {
	// 8 扇区符号判定（零三角函数）：sx | sz<<1 | major<<2。
	const int64_t sx = p_dx >= 0.0 ? 1 : 0;
	const int64_t sz = p_dz >= 0.0 ? 1 : 0;
	const int64_t major = std::abs(p_dx) > std::abs(p_dz) ? 1 : 0;
	return sx | (sz << 1) | (major << 2);
}

double GigantCityGenerator::_r_eff(const CityAnchor &p_city, double p_wx, double p_wz) const {
	const double dx = p_wx - (double)p_city.ax;
	const double dz = p_wz - (double)p_city.az;
	const double dist = std::sqrt(dx * dx + dz * dz); // IEEE 正确舍入（ADR-15 §6.3 允许集）
	const double ratio = dist / p_city.radius;
	const int64_t sector = _sector_of(dx, dz);
	uint64_t h = domain(LBL_SECTOR);
	h = mix64(h, (uint64_t)LEGACY_CITY_ALGORITHM_VERSION);
	h = mix64(h, (uint64_t)world_seed);
	h = mix64(h, (uint64_t)p_city.l1_x);
	h = mix64(h, (uint64_t)p_city.l1_z);
	h = mix64(h, (uint64_t)sector);
	const double signed01 = 2.0 * h01(h) - 1.0;
	return ratio * (1.0 + ZONE_SECTOR_BIAS * signed01);
}

int64_t GigantCityGenerator::_city_index_at(const std::vector<CityAnchor> &p_cities,
		double p_wx, double p_wz) const {
	int64_t best = -1;
	double best_r = 0.0;
	for (size_t i = 0; i < p_cities.size(); i++) {
		const double r = _r_eff(p_cities[i], p_wx, p_wz);
		if (r <= 1.0 && (best < 0 || r < best_r)) {
			best_r = r;
			best = (int64_t)i;
		}
	}
	return best;
}

int64_t GigantCityGenerator::_zone_at(const std::vector<CityAnchor> &p_cities,
		double p_wx, double p_wz) const {
	const int64_t idx = _city_index_at(p_cities, p_wx, p_wz);
	if (idx < 0) {
		return ZONE_WILDERNESS;
	}
	const CityAnchor &city = p_cities[(size_t)idx];
	const double r = _r_eff(city, p_wx, p_wz);
	if (r <= ZONE_R_CBD) {
		return ZONE_CBD;
	}
	if (r <= ZONE_R_COMMERCIAL) {
		return ZONE_COMMERCIAL;
	}
	if (r <= ZONE_R_RESIDENTIAL) {
		return ZONE_RESIDENTIAL;
	}
	if (r <= ZONE_R_INDUSTRIAL) {
		// 工业只落在本城哈希选中的 2/8 扇区；其余扇区该环带降级为住宅（ADR-16 §6）。
		uint64_t h = domain(LBL_INDUSTRY);
		h = mix64(h, (uint64_t)LEGACY_CITY_ALGORITHM_VERSION);
		h = mix64(h, (uint64_t)world_seed);
		h = mix64(h, (uint64_t)city.l1_x);
		h = mix64(h, (uint64_t)city.l1_z);
		const int64_t s1 = (int64_t)(h01(h) * 8.0); // [0,7]
		const int64_t s2 = (s1 + 1 + (int64_t)(h01(mix64(h, LBL_INDUSTRY)) * 6.0)) % 8;
		const double dx = p_wx - (double)city.ax;
		const double dz = p_wz - (double)city.az;
		const int64_t sector = _sector_of(dx, dz);
		if (sector == s1 || sector == s2) {
			return ZONE_INDUSTRIAL;
		}
		return ZONE_RESIDENTIAL;
	}
	if (r <= 1.0) {
		return ZONE_SUBURB;
	}
	return ZONE_WILDERNESS;
}

// ---- L2：主干走廊与桥梁（ADR-16 §5）----

bool GigantCityGenerator::_corridor_between(const CityAnchor &p_a, const CityAnchor &p_b,
		Corridor &r_out) const {
	// 8 邻域（chebyshev ≤1）+ 世界距离上限。
	const int64_t gx = p_a.l1_x - p_b.l1_x;
	const int64_t gz = p_a.l1_z - p_b.l1_z;
	if (gx > 1 || gx < -1 || gz > 1 || gz < -1) {
		return false;
	}
	const double dx = (double)(p_b.ax - p_a.ax);
	const double dz = (double)(p_b.az - p_a.az);
	if (std::sqrt(dx * dx + dz * dz) > CORRIDOR_MAX_LEN_M) {
		return false;
	}
	r_out.a = p_a;
	r_out.b = p_b;
	r_out.corner_x = p_b.ax; // L 形折线：A → (Bx, Az) → B
	r_out.corner_z = p_a.az;
	// 走廊 ID：按 (l1_x, l1_z) 字典序取双城，域内混入（对称，与枚举序无关）。
	const CityAnchor *lo = &p_a;
	const CityAnchor *hi = &p_b;
	if (p_b.l1_x < p_a.l1_x || (p_b.l1_x == p_a.l1_x && p_b.l1_z < p_a.l1_z)) {
		lo = &p_b;
		hi = &p_a;
	}
	uint64_t h = domain(LBL_CORRIDOR);
	h = mix64(h, (uint64_t)LEGACY_CITY_ALGORITHM_VERSION);
	h = mix64(h, (uint64_t)world_seed);
	h = mix64(h, (uint64_t)lo->l1_x);
	h = mix64(h, (uint64_t)lo->l1_z);
	h = mix64(h, (uint64_t)hi->l1_x);
	h = mix64(h, (uint64_t)hi->l1_z);
	r_out.id_hash = (int64_t)sm64(h);
	return true;
}

void GigantCityGenerator::_gather_corridors(const std::vector<CityAnchor> &p_cities,
		int64_t p_chunk_x, int64_t p_chunk_z, std::vector<Corridor> &r_out) const {
	const double ox = (double)(p_chunk_x * CHUNK_M);
	const double oz = (double)(p_chunk_z * CHUNK_M);
	const double margin = CORRIDOR_HALF_M + CORRIDOR_FALLOFF_M;
	for (size_t i = 0; i < p_cities.size(); i++) {
		for (size_t j = i + 1; j < p_cities.size(); j++) {
			Corridor c;
			if (!_corridor_between(p_cities[i], p_cities[j], c)) {
				continue;
			}
			// 走廊影响盒（折线 AABB 外扩半宽+衰减带）与区块 AABB 相交判定。
			const double min_x = (double)(c.a.ax < c.b.ax ? c.a.ax : c.b.ax) - margin;
			const double max_x = (double)(c.a.ax > c.b.ax ? c.a.ax : c.b.ax) + margin;
			const double min_z = (double)(c.a.az < c.b.az ? c.a.az : c.b.az) - margin;
			const double max_z = (double)(c.a.az > c.b.az ? c.a.az : c.b.az) + margin;
			if (max_x < ox || min_x > ox + (double)CHUNK_M || max_z < oz || min_z > oz + (double)CHUNK_M) {
				continue;
			}
			r_out.push_back(c); // 固定双循环序 → 确定性
		}
	}
}

double GigantCityGenerator::_corridor_dist(const Corridor &p_c, double p_wx, double p_wz) const {
	// 段 1：沿 x（z 固定 = a.az），从 a.ax 到 corner_x。
	{
		const double x0 = (double)p_c.a.ax;
		const double x1 = (double)p_c.corner_x;
		const double lo = x0 < x1 ? x0 : x1;
		const double hi = x0 < x1 ? x1 : x0;
		const double px = p_wx < lo ? lo : (p_wx > hi ? hi : p_wx);
		const double ddx = p_wx - px;
		const double ddz = p_wz - (double)p_c.a.az;
		const double d1 = std::sqrt(ddx * ddx + ddz * ddz);
		// 段 2：沿 z（x 固定 = corner_x），从 a.az 到 b.az。
		const double z0 = (double)p_c.a.az;
		const double z1 = (double)p_c.b.az;
		const double zlo = z0 < z1 ? z0 : z1;
		const double zhi = z0 < z1 ? z1 : z0;
		const double pz = p_wz < zlo ? zlo : (p_wz > zhi ? zhi : p_wz);
		const double ddx2 = p_wx - (double)p_c.corner_x;
		const double ddz2 = p_wz - pz;
		const double d2 = std::sqrt(ddx2 * ddx2 + ddz2 * ddz2);
		return d1 < d2 ? d1 : d2;
	}
}

// ---- L4：街区、路网与台地（ADR-16 §7）----

bool GigantCityGenerator::_street_segment_exists(const std::vector<CityAnchor> &p_cities,
		int64_t p_bx_a, int64_t p_bz_a, int64_t p_bx_b, int64_t p_bz_b) const {
	// 相邻街区任一在城 → 段存在候选；住宅/郊野段 10% 哈希跳过（节奏）。
	const int64_t zone_a = _zone_at(p_cities,
			(double)(p_bx_a * BLOCK_M + BLOCK_M / 2), (double)(p_bz_a * BLOCK_M + BLOCK_M / 2));
	const int64_t zone_b = _zone_at(p_cities,
			(double)(p_bx_b * BLOCK_M + BLOCK_M / 2), (double)(p_bz_b * BLOCK_M + BLOCK_M / 2));
	if (zone_a == ZONE_WILDERNESS && zone_b == ZONE_WILDERNESS) {
		return false;
	}
	double skip = 0.0;
	if (zone_a == ZONE_RESIDENTIAL || zone_a == ZONE_SUBURB
			|| zone_b == ZONE_RESIDENTIAL || zone_b == ZONE_SUBURB) {
		skip = 0.10;
	}
	uint64_t h = domain(LBL_STREET);
	h = mix64(h, (uint64_t)LEGACY_CITY_ALGORITHM_VERSION);
	h = mix64(h, (uint64_t)world_seed);
	h = mix64(h, (uint64_t)p_bx_a);
	h = mix64(h, (uint64_t)p_bz_a);
	h = mix64(h, (uint64_t)p_bx_b);
	h = mix64(h, (uint64_t)p_bz_b);
	return h01(h) >= skip;
}

bool GigantCityGenerator::_block_buildable(double p_center_wx, double p_center_wz,
		double &r_base_h) const {
	// 河道禁建：9 点网格（中心 + 四角 + 四边中点，±56 m 内缩街沿）任一点
	// river 下切 ≤ −0.8 m → 拒绝（窄深槽缝隙由槽位级校验兜底，ADR-16 §7.2/§8.5）。
	const double probe_pts[8][2] = {
		{ -56.0, -56.0 }, { 56.0, -56.0 }, { -56.0, 56.0 }, { 56.0, 56.0 },
		{ -56.0, 0.0 }, { 56.0, 0.0 }, { 0.0, -56.0 }, { 0.0, 56.0 },
	};
	if (_layer_at(p_center_wx, p_center_wz, "river") <= BLOCK_RIVER_REJECT_M) {
		return false;
	}
	for (int i = 0; i < 8; i++) {
		if (_layer_at(p_center_wx + probe_pts[i][0], p_center_wz + probe_pts[i][1], "river")
				<= BLOCK_RIVER_REJECT_M) {
			return false;
		}
	}
	// 陡坡禁建：中心与四边中点（±56 m 横距）最大坡度 > 0.25 → 拒绝。
	const double hc = _height_at(p_center_wx, p_center_wz);
	const double mids[4][2] = { { -56.0, 0.0 }, { 56.0, 0.0 }, { 0.0, -56.0 }, { 0.0, 56.0 } };
	for (int i = 0; i < 4; i++) {
		const double hn = _height_at(p_center_wx + mids[i][0], p_center_wz + mids[i][1]);
		if (std::abs(hn - hc) / 56.0 > BLOCK_MAX_GRADE) {
			return false;
		}
	}
	// 阶梯台地基座：2 m 量化（每街区独立 → 城市不压平，跟随宏观起伏；ADR-16 §7.3）。
	r_base_h = std::floor(hc / TERRACE_STEP_M) * TERRACE_STEP_M;
	return true;
}

double GigantCityGenerator::_surface_weight(const std::vector<CityAnchor> &p_cities,
		const std::vector<Corridor> &p_corridors, double p_wx, double p_wz) const {
	double best = 0.0;
	// 走廊（跨城/荒野恒在）。
	for (const Corridor &c : p_corridors) {
		const double w = road_falloff(_corridor_dist(c, p_wx, p_wz), CORRIDOR_HALF_M, CORRIDOR_FALLOFF_M);
		if (w > best) {
			best = w;
		}
	}
	if (uses_city_layout()) {
		const auto authored = _authored_surface(p_cities, p_wx, p_wz);
		// Urban streets are authored, including the space within each park.
		return _layout_anchor(p_cities, p_wx, p_wz) ? authored.road : best;
	}
	if (best >= 1.0) {
		return best;
	}
	// 城内街道：区块两侧候选纵/横线（街区边界即街道中心线）。
	const int64_t wx_i = (int64_t)p_wx;
	const int64_t wz_i = (int64_t)p_wz;
	const int64_t bx = floor_div_i64(wx_i, BLOCK_M);
	const int64_t bz = floor_div_i64(wz_i, BLOCK_M);
	for (int64_t line = 0; line <= 1; line++) {
		const int64_t x_line = (bx + line) * BLOCK_M;
		if (_street_segment_exists(p_cities, bx + line - 1, bz, bx + line, bz)) {
			const double w = road_falloff(std::abs((double)wx_i - (double)x_line),
					ROAD_HALF_M, ROAD_FALLOFF_M);
			if (w > best) {
				best = w;
			}
		}
	}
	if (best >= 1.0) {
		return best;
	}
	for (int64_t line = 0; line <= 1; line++) {
		const int64_t z_line = (bz + line) * BLOCK_M;
		if (_street_segment_exists(p_cities, bx, bz + line - 1, bx, bz + line)) {
			const double w = road_falloff(std::abs((double)wz_i - (double)z_line),
					ROAD_HALF_M, ROAD_FALLOFF_M);
			if (w > best) {
				best = w;
			}
		}
	}
	return best;
}

// ---- 区块负载生成（ADR-16 §2/§9）----

const GigantCityGenerator::CityAnchor *GigantCityGenerator::_layout_anchor(
		const std::vector<CityAnchor> &p_cities, double p_x, double p_z) const {
	const CityAnchor *best = nullptr;
	double best_distance = std::numeric_limits<double>::infinity();
	for (const CityAnchor &city : p_cities) {
		const double x = p_x - city.ax;
		const double z = p_z - city.az;
		if (gigant::CityLayout::in_core(x, z)) {
			return &city;
		}
		const double distance = x * x + z * z;
		if (distance <= city.radius * city.radius && distance < best_distance) {
			best_distance = distance;
			best = &city;
		}
	}
	return best;
}

gigant::CityLayout::Surface GigantCityGenerator::_authored_surface(
		const std::vector<CityAnchor> &p_cities, double p_x, double p_z) const {
	const CityAnchor *anchor = _layout_anchor(p_cities, p_x, p_z);
	return anchor ? height->get_city_layout()->sample(p_x - anchor->ax, p_z - anchor->az)
				  : gigant::CityLayout::Surface{};
}

std::vector<GigantTerrainHeight::CityAnchor> GigantCityGenerator::layout_sites(int64_t p_chunk_x, int64_t p_chunk_z) const {
	std::vector<CityAnchor> sites;
	if (uses_city_layout()) {
		_gather_cities(p_chunk_x, p_chunk_z, sites);
	}
	return sites;
}

Vector3 GigantCityGenerator::sample_layout_surface(double p_x, double p_z) const {
	if (!uses_city_layout()) {
		return Vector3();
	}
	std::vector<CityAnchor> cities;
	_gather_cities(floor_div_i64(int64_t(std::floor(p_x)), CHUNK_M),
			floor_div_i64(int64_t(std::floor(p_z)), CHUNK_M), cities);
	const auto sample = _authored_surface(cities, p_x, p_z);
	return Vector3(sample.road, sample.urban, sample.water);
}

void GigantCityGenerator::_authored_buildings(int64_t p_chunk_x, int64_t p_chunk_z,
		const std::vector<CityAnchor> &p_cities, std::vector<Building> *p_logic, Array &r_buildings,
		Array &r_decorations, Array &r_proxies, int64_t (&r_categories)[4]) const {
	const gigant::CityLayout &layout = *height->get_city_layout();
	const double left = double(p_chunk_x * CHUNK_M);
	const double top = double(p_chunk_z * CHUNK_M);
	const int64_t bx = floor_div_i64(p_chunk_x, 2);
	const int64_t bz = floor_div_i64(p_chunk_z, 2);
	const bool emit_proxy = !p_logic && (p_chunk_x - bx * 2 == 1) && (p_chunk_z - bz * 2 == 1);
	const double proxy_left = double(bx * BLOCK_M);
	const double proxy_top = double(bz * BLOCK_M);
	const double query_left = emit_proxy ? proxy_left : left;
	const double query_top = emit_proxy ? proxy_top : top;
	int64_t proxy_count = 0;
	double max_height = 0.0;
	struct ProxySample {
		uint64_t id = 0;
		double x = 0.0;
		double z = 0.0;
		const gigant::CityLayout::Lot *lot = nullptr;
	};
	std::vector<ProxySample> samples;
	for (const CityAnchor &anchor : p_cities) {
		const double reach = std::max(anchor.radius, gigant::CityLayout::WIDTH * 0.5);
		if (std::abs(left + CHUNK_M / 2 - anchor.ax) > reach + BLOCK_M ||
				std::abs(top + CHUNK_M / 2 - anchor.az) > reach + BLOCK_M) {
			continue;
		}
		layout.query(query_left - anchor.ax, query_top - anchor.az, left + CHUNK_M - anchor.ax,
				top + CHUNK_M - anchor.az,
				[&](const gigant::CityLayout::Lot &lot, uint32_t index, int64_t tx, int64_t tz, double x, double z) {
			const double wx = x + anchor.ax;
			const double wz = z + anchor.az;
			if (_layout_anchor(p_cities, wx, wz) != &anchor) {
				return;
			}
			uint64_t id = mix64(domain(LBL_BUILDING_ID), BUILDING_ID_VERSION);
			for (int64_t key : {world_seed, anchor.l1_x, anchor.l1_z, tx, tz, int64_t(index)}) {
				id = mix64(id, uint64_t(key));
			}
			id = sm64(id);
			if (!lot.decoration() && emit_proxy) {
				++proxy_count;
				max_height = std::max(max_height, double(lot.height));
				samples.push_back({id, wx, wz, &lot});
			}
			if ((p_logic && lot.decoration()) || wx < left || wz < top) {
				return;
			}
			const double ground = lot.model == gigant::CityLayout::BRIDGE_MODEL
					? height->sample_world_before_river(wx, wz) : _height_at(wx, wz);
			const double base = ground + lot.lift;
			const int category = lot.category();
			const int floors = std::max(1, int(std::lround(lot.height / (category == CAT_INDUSTRIAL ? 4.5 : 3.1))));
			const int durability = 60 + category * 20 + floors * 4 + int(id & 31);
			if (p_logic) {
				p_logic->push_back({id, wx, wz, lot.width, lot.depth, lot.height, base, durability,
						category, floors, lot.heading});
				return;
			}
			Dictionary b;
			b["id"] = int64_t(id);
			b["category"] = category;
			b["category_name"] = String(category_name(category));
			b["block_x"] = bx;
			b["block_z"] = bz;
			b["lot"] = int64_t(index);
			b["chunk_x"] = p_chunk_x;
			b["chunk_z"] = p_chunk_z;
			b["pos_wx"] = wx;
			b["pos_wz"] = wz;
			b["size_w"] = lot.width;
			b["size_d"] = lot.depth;
			b["height_m"] = lot.height;
			b["floors"] = floors;
			b["floor_height_m"] = lot.height / floors;
			b["orient_deg"] = lot.heading;
			b["base_h"] = base;
			b["surface_lift"] = lot.lift;
			b["durability"] = durability;
			b["archetype"] = gigant::CityLayout::MODEL_BASE + lot.model;
			b["roof_color"] = Color::hex(lot.color);
			if (lot.decoration()) {
				b["decoration"] = true;
				r_decorations.append(b);
			} else {
				r_buildings.append(b);
				++r_categories[category];
			}
		});
	}
	if (emit_proxy && proxy_count > 0) {
		const double center_x = proxy_left + BLOCK_M * 0.5;
		const double center_z = proxy_top + BLOCK_M * 0.5;
		Dictionary proxy;
		proxy["block_x"] = bx;
		proxy["block_z"] = bz;
		proxy["zone"] = ZONE_RESIDENTIAL;
		proxy["zone_name"] = String(zone_name(ZONE_RESIDENTIAL));
		proxy["base_h"] = _height_at(center_x, center_z);
		proxy["origin_wx"] = proxy_left;
		proxy["origin_wz"] = proxy_top;
		proxy["size_m"] = BLOCK_M;
		proxy["building_count"] = proxy_count;
		proxy["height_max"] = max_height;
		PackedInt64Array ids;
		PackedInt32Array colors;
		PackedFloat32Array poses;
		ids.resize(proxy_count);
		colors.resize(proxy_count);
		poses.resize(proxy_count * FAR_LOT_STRIDE);
		int64_t *id_data = ids.ptrw();
		int32_t *color_data = colors.ptrw();
		float *pose_data = poses.ptrw();
		for (size_t index = 0; index < samples.size(); ++index) {
			const ProxySample &sample = samples[index];
			id_data[index] = int64_t(sample.id);
			color_data[index] = int32_t(sample.lot->color);
			// Block-relative coordinates preserve the lot's position at large world coordinates.
			float *pose = pose_data + index * FAR_LOT_STRIDE;
			pose[0] = float(sample.x - proxy_left);
			pose[1] = float(_height_at(sample.x, sample.z) + sample.lot->lift);
			pose[2] = float(sample.z - proxy_top);
			pose[3] = sample.lot->width;
			pose[4] = sample.lot->height;
			pose[5] = sample.lot->depth;
			pose[6] = sample.lot->heading;
		}
		proxy["lot_ids"] = ids;
		proxy["lot_colors"] = colors;
		proxy["lot_poses"] = poses;
		r_proxies.append(proxy);
	}
}

Dictionary GigantCityGenerator::generate_chunk(int64_t p_chunk_x, int64_t p_chunk_z) const {
	return _generate_chunk(p_chunk_x, p_chunk_z, nullptr);
}

const GigantCityGenerator::CityAnchor &GigantCityGenerator::SurfaceQuery::anchor_for(gigant::ChunkCoord p_cell) {
	const auto existing = anchors.find(p_cell);
	if (existing != anchors.end()) {
		return existing->second;
	}
	if (anchors.size() >= 32768) {
		anchors.clear();
	}
	auto &anchor = anchors[p_cell];
	city._city_anchor(p_cell.x, p_cell.z, anchor);
	return anchor;
}

std::pair<double, double> GigantCityGenerator::SurfaceQuery::sample(int64_t p_wx, int64_t p_wz, int64_t p_spacing) {
	const gigant::ChunkCoord key{floor_div_i64(p_wx, L1_CELL_M), floor_div_i64(p_wz, L1_CELL_M)};
	auto it = regions.find(key);
	if (it == regions.end()) {
		if (regions.size() >= 4096) {
			regions.clear();
		}
		auto &region = regions[key];
		// Adjacent regions repeatedly ask for the same nine deterministic anchors.
		// Cache empty anchors too so coarse rings do not resample barren terrain.
		for (int64_t dz = -1; dz <= 1; ++dz) {
			for (int64_t dx = -1; dx <= 1; ++dx) {
				const auto &anchor = anchor_for({key.x + dx, key.z + dz});
				if (anchor.radius > 0.0) {
					region.cities.push_back(anchor);
				}
			}
		}
		for (size_t i = 0; i < region.cities.size(); ++i) {
			for (size_t j = i + 1; j < region.cities.size(); ++j) {
				Corridor corridor;
				if (city._corridor_between(region.cities[i], region.cities[j], corridor)) {
					region.corridors.push_back(corridor);
				}
			}
		}
		it = regions.find(key);
	}
	const auto &region = it->second;
	const double wx = p_wx;
	const double wz = p_wz;
	const double half = p_spacing * 0.5;
	if (city.uses_city_layout() && p_spacing <= 128) {
		double urban = 0.0;
		double road = 0.0;
		if (p_spacing <= 2) {
			const auto surface = city._authored_surface(region.cities, wx, wz);
			urban = surface.urban;
			road = surface.road;
		} else {
			for (double dz : {-half * 0.5, half * 0.5}) {
				for (double dx : {-half * 0.5, half * 0.5}) {
					const auto surface = city._authored_surface(region.cities, wx + dx, wz + dz);
					urban += surface.urban * 0.25;
					road += surface.road * 0.25;
				}
			}
		}
		const auto *anchor = city._layout_anchor(region.cities, wx, wz);
		if (anchor && p_spacing >= 8) {
			const double distance = city.height->get_city_layout()->arterial_distance(wx - anchor->ax, wz - anchor->az);
			const double prominence = road_falloff(distance, p_spacing * 0.19, p_spacing * 0.55);
			road = std::max(road, prominence * std::clamp(1.04 - p_spacing / 210.0, 0.34, 0.97));
		}
		if (!anchor) {
			for (const auto &corridor : region.corridors) {
				const double d = city._corridor_dist(corridor, wx, wz);
				road = std::max(road, road_falloff(d, CORRIDOR_HALF_M, CORRIDOR_FALLOFF_M + half * 0.5));
			}
		}
		return {road, urban};
	}
	double urban = 0.0;
	for (const auto &anchor : region.cities) {
		const double dx = std::abs(double(anchor.ax) - wx);
		const double dz = std::abs(double(anchor.az) - wz);
		if (std::max(dx, dz) > anchor.radius * 1.3 + half) {
			continue;
		}
		if (p_spacing <= 512) {
			// Four subcell areas. At fine scales the same district envelope also
			// underlies the street-block proxies.
			double coverage = 0.0;
			for (double oz : {-half * 0.5, half * 0.5}) {
				for (double ox : {-half * 0.5, half * 0.5}) {
					const double r = city._r_eff(anchor, wx + ox, wz + oz);
					coverage += std::clamp((1.0 - r) * 4.0, 0.0, 1.0);
				}
			}
			urban = std::max(urban, coverage * 0.25);
		} else {
			// Box-filter a separable envelope for anchors smaller than the texel.
			// Treat a city on a boundary as two partial texels, never a duplicate.
			const double radius = anchor.radius * 0.8;
			const auto overlap = [&](double distance) {
				return std::clamp(std::min(half, distance + radius) -
						std::max(-half, distance - radius), 0.0, p_spacing * 1.0) / p_spacing;
			};
			const double coverage = overlap(dx) * overlap(dz);
			urban = std::min(1.0, urban + std::pow(coverage, 0.65));
		}
	}
	double road = 0.0;
	if (p_spacing <= 8) {
		road = city._surface_weight(region.cities, region.corridors, wx, wz);
	} else {
		for (const auto &corridor : region.corridors) {
			const double d = city._corridor_dist(corridor, wx, wz);
			const double width = half * 0.38 + CORRIDOR_HALF_M;
			const double visibility = std::clamp(96.0 / p_spacing, 0.06, 1.0);
			road = std::max(road, road_falloff(d, width, CORRIDOR_FALLOFF_M + half * 0.8) * visibility);
		}
		if (p_spacing < BLOCK_M && urban > 0.0) {
			const double offset = p_spacing * 0.25;
			double coverage = 0.0;
			for (double dz : {-offset, offset}) {
				for (double dx : {-offset, offset}) {
					coverage += city._surface_weight(region.cities, region.corridors, wx + dx, wz + dz);
				}
			}
			road = std::max(road, coverage * 0.25);
		}
	}
	return {road, urban};
}

PackedByteArray GigantCityGenerator::SurfaceQuery::rasterize(int64_t p_min_x, int64_t p_min_z,
		int p_size, int p_spacing) const {
	PackedByteArray image;
	image.resize(int64_t(p_size) * p_size * 2);
	image.fill(0);
	uint8_t *pixels = image.ptrw();
	const auto paint = [&](double x0, double z0, double x1, double z1, int channel, auto coverage) {
		const int left = std::max(0, int(std::floor((x0 - p_min_x) / p_spacing)));
		const int top = std::max(0, int(std::floor((z0 - p_min_z) / p_spacing)));
		const int right = std::min(p_size, int(std::ceil((x1 - p_min_x) / p_spacing)));
		const int bottom = std::min(p_size, int(std::ceil((z1 - p_min_z) / p_spacing)));
		for (int z = top; z < bottom; ++z) {
			for (int x = left; x < right; ++x) {
				const double wx = p_min_x + (x + 0.5) * p_spacing;
				const double wz = p_min_z + (z + 0.5) * p_spacing;
				const uint8_t value = uint8_t(std::lround(255.0 * coverage(wx, wz)));
				uint8_t &pixel = pixels[2 * (z * p_size + x) + channel];
				pixel = std::max(pixel, value);
			}
		}
	};

	// The one-cell anchor margin includes any corridor crossing the window.
	const int64_t first_x = floor_div_i64(p_min_x, L1_CELL_M) - 1;
	const int64_t first_z = floor_div_i64(p_min_z, L1_CELL_M) - 1;
	const int64_t last_x = floor_div_i64(p_min_x + int64_t(p_size) * p_spacing, L1_CELL_M) + 1;
	const int64_t last_z = floor_div_i64(p_min_z + int64_t(p_size) * p_spacing, L1_CELL_M) + 1;
	std::unordered_map<gigant::ChunkCoord, CityAnchor, gigant::ChunkHash> anchors;
	for (int64_t z = first_z; z <= last_z; ++z) {
		for (int64_t x = first_x; x <= last_x; ++x) {
			CityAnchor anchor;
			city._city_anchor(x, z, anchor);
			if (anchor.radius <= 0.0) {
				continue;
			}
			anchors.emplace(gigant::ChunkCoord{x, z}, anchor);
			const double extent = anchor.radius * 1.35 + p_spacing;
			paint(anchor.ax - extent, anchor.az - extent, anchor.ax + extent, anchor.az + extent, 1,
					[&](double wx, double wz) {
						double sum = 0.0;
						const double sub = 0.25 * p_spacing;
						for (double dz : {-sub, sub}) {
							for (double dx : {-sub, sub}) {
								sum += std::clamp((1.0 - city._r_eff(anchor, wx + dx, wz + dz)) * 5.0, 0.0, 1.0);
							}
						}
						return sum * 0.25;
					});
		}
	}
	const double outer_width = p_spacing * 0.98;
	for (const auto &[cell, anchor] : anchors) {
		// Match the original L1 row order and the existing L-shaped corridor.
		for (const auto delta : {gigant::ChunkCoord{1, 0}, {-1, 1}, {0, 1}, {1, 1}}) {
			const auto other = anchors.find({cell.x + delta.x, cell.z + delta.z});
			Corridor corridor;
			if (other == anchors.end() || !city._corridor_between(anchor, other->second, corridor)) {
				continue;
			}
			const auto draw_segment = [&](double ax, double az, double bx, double bz) {
				paint(std::min(ax, bx) - outer_width, std::min(az, bz) - outer_width,
						std::max(ax, bx) + outer_width, std::max(az, bz) + outer_width, 0,
						[&](double wx, double wz) {
							const double distance = city._corridor_dist(corridor, wx, wz);
							return road_falloff(distance, p_spacing * 0.06, p_spacing * 0.90);
						});
			};
			draw_segment(anchor.ax, anchor.az, corridor.corner_x, corridor.corner_z);
			draw_segment(corridor.corner_x, corridor.corner_z, other->second.ax, other->second.az);
		}
	}
	return image;
}

std::vector<GigantCityGenerator::Building> GigantCityGenerator::BuildingQuery::buildings_at(gigant::ChunkCoord p_chunk) {
	constexpr int64_t region_chunks = L1_CELL_M / CHUNK_M;
	const gigant::ChunkCoord region{floor_div_i64(p_chunk.x, region_chunks), floor_div_i64(p_chunk.z, region_chunks)};
	auto [entry, inserted] = anchors_by_region.try_emplace(region);
	if (inserted) {
		city._gather_cities(p_chunk.x, p_chunk.z, entry->second);
	}
	std::vector<Building> buildings;
	city._generate_chunk(p_chunk.x, p_chunk.z, &buildings, &entry->second);
	return buildings;
}

Dictionary GigantCityGenerator::_generate_chunk(int64_t p_chunk_x, int64_t p_chunk_z,
		std::vector<Building> *p_buildings_only, const std::vector<CityAnchor> *p_region) const {
	Dictionary out;
	ERR_FAIL_COND_V_MSG(!initialized, out, "GigantCityGenerator.generate_chunk: not initialized");

	std::vector<CityAnchor> local_anchors;
	if (!p_region) {
		_gather_cities(p_chunk_x, p_chunk_z, local_anchors);
	}
	const auto &cities = p_region ? *p_region : local_anchors;
	std::vector<Corridor> corridors;
	if (!p_buildings_only) {
		_gather_corridors(cities, p_chunk_x, p_chunk_z, corridors);
	}

	const double ox = (double)(p_chunk_x * CHUNK_M);
	const double oz = (double)(p_chunk_z * CHUNK_M);

	Array buildings;
	Array decorations;
	Array proxies;
	Array bridges;
	int64_t cat_counts[4] = { 0, 0, 0, 0 };

	// ---- L4/L5：本区块所在的唯一街区（64 m 区块整嵌于 128 m 街区）----
	const int64_t bx = floor_div_i64(p_chunk_x, BLOCK_M / CHUNK_M);
	const int64_t bz = floor_div_i64(p_chunk_z, BLOCK_M / CHUNK_M);
	const double block_ox = (double)(bx * BLOCK_M);
	const double block_oz = (double)(bz * BLOCK_M);
	const double bcx = block_ox + (double)BLOCK_M * 0.5;
	const double bcz = block_oz + (double)BLOCK_M * 0.5;

	int64_t zone = ZONE_WILDERNESS;
	int64_t block_building_count = 0;
	double block_height_max = 0.0;
	double block_base_h = 0.0;

	zone = _zone_at(cities, bcx, bcz);
	if (uses_city_layout()) {
		_authored_buildings(p_chunk_x, p_chunk_z, cities, p_buildings_only, buildings, decorations, proxies, cat_counts);
	} else if (zone != ZONE_WILDERNESS && _block_buildable(bcx, bcz, block_base_h)) {
		// 槽位网格（ADR-16 §8.1）。
		int64_t lot_n = 4;
		switch (zone) {
			case ZONE_CBD: lot_n = 2; break;
			case ZONE_COMMERCIAL: lot_n = 3; break;
			case ZONE_INDUSTRIAL: lot_n = 2; break;
			case ZONE_RESIDENTIAL: lot_n = 4; break;
			default: lot_n = 4; break; // SUBURB
		}
		const double pitch = ((double)BLOCK_M - 2.0 * ROAD_MARGIN_M) / (double)lot_n; // 112/n
		double occupancy = 0.35;
		switch (zone) {
			case ZONE_CBD: occupancy = 0.95; break;
			case ZONE_COMMERCIAL: occupancy = 0.85; break;
			case ZONE_RESIDENTIAL: occupancy = 0.78; break;
			case ZONE_INDUSTRIAL: occupancy = 0.60; break;
			default: occupancy = 0.35; break; // SUBURB
		}
		int64_t category = CAT_RESIDENTIAL;
		double floor_h = 3.0;
		switch (zone) {
			case ZONE_CBD: category = CAT_CBD; floor_h = 3.2; break;
			case ZONE_COMMERCIAL: category = CAT_COMMERCIAL; floor_h = 3.5; break;
			case ZONE_INDUSTRIAL: category = CAT_INDUSTRIAL; floor_h = 4.5; break;
			default: category = CAT_RESIDENTIAL; floor_h = 2.9; break; // RESIDENTIAL/SUBURB
		}

		for (int64_t lz = 0; lz < lot_n; lz++) {
			for (int64_t li = 0; li < lot_n; li++) {
				const int64_t lot = lz * lot_n + li;
				const double lwxc = block_ox + ROAD_MARGIN_M + ((double)li + 0.5) * pitch;
				const double lwzc = block_oz + ROAD_MARGIN_M + ((double)lz + 0.5) * pitch;

				// 槽位哈希链（block + lot → 属性流；与查询区块无关，两半区块同源）。
				uint64_t hl = domain(LBL_LOT);
				hl = mix64(hl, (uint64_t)LEGACY_CITY_ALGORITHM_VERSION);
				hl = mix64(hl, (uint64_t)world_seed);
				hl = mix64(hl, (uint64_t)bx);
				hl = mix64(hl, (uint64_t)bz);
				hl = mix64(hl, (uint64_t)lot);
				if (h01(mix64(hl, 11)) >= occupancy) {
					continue; // 空槽
				}

				// 槽位级河道兜底校验（ADR-16 §8.5）：窄深槽（带宽 ~5 m）可能从
				// 街区 9 点采样缝隙漏入，逐建筑位置精确把关（零违规合同路径）。
				if (_layer_at(lwxc, lwzc, "river") <= BLOCK_RIVER_REJECT_M) {
					continue; // 该槽位为河槽空地
				}

				const double r_size_w = h01(mix64(hl, 12));
				const double r_size_d = h01(mix64(hl, 13));
				const double r_floors = h01(mix64(hl, 14));
				const double r_orient = h01(mix64(hl, 15));
				const double r_dura = h01(mix64(hl, 16));

				// 层数（ADR-16 §8.3；floor(×k) 纯算术确定性）。
				int64_t floors = 1;
				switch (zone) {
					case ZONE_CBD: floors = 10 + (int64_t)std::floor(r_floors * 31.0); break; // 10–40
					case ZONE_COMMERCIAL: floors = 2 + (int64_t)std::floor(r_floors * 7.0); break; // 2–8
					case ZONE_RESIDENTIAL: floors = 2 + (int64_t)std::floor(r_floors * 5.0); break; // 2–6
					case ZONE_INDUSTRIAL: floors = 1 + (int64_t)std::floor(r_floors * 2.0); break; // 1–2
					default: floors = 1 + (int64_t)std::floor(r_floors * 2.0); break; // SUBURB 1–2
				}
				// 足印：槽距 × (0.55 + 0.25×h)；CBD 额外收窄 10%；上限槽距−4。
				double sw = pitch * (0.55 + 0.25 * r_size_w);
				double sd = pitch * (0.55 + 0.25 * r_size_d);
				if (zone == ZONE_CBD) {
					sw *= 0.90;
					sd *= 0.90;
				}
				const double cap = pitch - 4.0;
				if (sw > cap) {
					sw = cap;
				}
				if (sd > cap) {
					sd = cap;
				}
				const int64_t orient_deg = (int64_t)std::floor(r_orient * 4.0) * 90; // 0/90/180/270
				const double height_m = (double)floors * floor_h;
				// 耐久度（ADR-16 §8.3；CBD 高层为"钢筋受阻"数值基础）。
				double d_lo = 60.0;
				double d_hi = 120.0;
				switch (category) {
					case CAT_COMMERCIAL: d_lo = 80.0; d_hi = 180.0; break;
					case CAT_INDUSTRIAL: d_lo = 100.0; d_hi = 200.0; break;
					case CAT_CBD: d_lo = 150.0; d_hi = 350.0; break;
					default: break;
				}
				const int64_t durability = (int64_t)(d_lo + std::floor(r_dura * (d_hi - d_lo)));

				// 永久建筑 ID（ADR-16 §8.4）：BUILDING_ID_VERSION + seed + 全局街区坐标 + 槽位；
				// 严禁加载顺序/计数器参与（结构性保证：无跨调用状态）。
				uint64_t hid = domain(LBL_BUILDING_ID);
				hid = mix64(hid, (uint64_t)LEGACY_BUILDING_ID_VERSION);
				hid = mix64(hid, (uint64_t)world_seed);
				hid = mix64(hid, (uint64_t)bx);
				hid = mix64(hid, (uint64_t)bz);
				hid = mix64(hid, (uint64_t)lot);
				const int64_t building_id = (int64_t)sm64(hid); // uint64 位型，GDScript int64 透传

				block_building_count += 1;
				if (height_m > block_height_max) {
					block_height_max = height_m;
				}

				// 归属判定：建筑中心所在 64 m 区块 == 查询区块才输出（每栋恰属一区块）。
				if (lwxc >= ox && lwxc < ox + (double)CHUNK_M
						&& lwzc >= oz && lwzc < oz + (double)CHUNK_M) {
					if (p_buildings_only) {
						const bool quarter_turn = orient_deg % 180 != 0;
						p_buildings_only->push_back({uint64_t(building_id), lwxc, lwzc,
								quarter_turn ? sd : sw, quarter_turn ? sw : sd, height_m, block_base_h,
								durability, category, floors});
						continue;
					}
					Dictionary b;
					b["id"] = building_id;
					b["category"] = category;
					b["category_name"] = String(category_name(category));
					b["block_x"] = bx;
					b["block_z"] = bz;
					b["lot"] = lot;
					b["chunk_x"] = p_chunk_x;
					b["chunk_z"] = p_chunk_z;
					b["pos_wx"] = lwxc;
					b["pos_wz"] = lwzc;
					b["size_w"] = sw;
					b["size_d"] = sd;
					b["floors"] = floors;
					b["floor_height_m"] = floor_h;
					b["height_m"] = height_m;
					b["orient_deg"] = orient_deg;
					b["base_h"] = block_base_h; // 台地基座（每建筑 +0.0 槽位垫高预留）
					b["durability"] = durability;
					buildings.append(b);
					cat_counts[category] += 1;
				}
			}
		}

		// 街区级合并 Proxy（S1 远景圈负载）：归街区中心所在区块输出。
		if (!p_buildings_only && bcx >= ox && bcx < ox + (double)CHUNK_M && bcz >= oz && bcz < oz + (double)CHUNK_M) {
			Dictionary proxy;
			proxy["block_x"] = bx;
			proxy["block_z"] = bz;
			proxy["zone"] = zone;
			proxy["zone_name"] = String(zone_name(zone));
			proxy["base_h"] = block_base_h;
			proxy["origin_wx"] = block_ox;
			proxy["origin_wz"] = block_oz;
			proxy["size_m"] = (int64_t)BLOCK_M;
			proxy["building_count"] = block_building_count; // 全街区（跨两半区块）
			proxy["height_max"] = block_height_max;
			proxy["lot_grid_n"] = lot_n;
			proxies.append(proxy);
		}
	}

	if (p_buildings_only) {
		return {};
	}

	// ---- L2：走廊描述 + 跨河桥梁锚点（64 m 步进，深槽 ≤ −2.0 m）----
	Array corridor_dicts;
	for (const Corridor &c : corridors) {
		Dictionary cd;
		cd["id"] = c.id_hash;
		cd["ax"] = c.a.ax;
		cd["az"] = c.a.az;
		cd["corner_x"] = c.corner_x;
		cd["corner_z"] = c.corner_z;
		cd["bx"] = c.b.ax;
		cd["bz"] = c.b.az;
		const double ddx = (double)(c.b.ax - c.a.ax);
		const double ddz = (double)(c.b.az - c.a.az);
		cd["length_m"] = std::sqrt(ddx * ddx + ddz * ddz);
		corridor_dicts.append(cd);

		// 段 1（沿 x，z 固定）：垂向坐标入区块才有桥点落在本区块。
		if ((double)c.a.az >= oz && (double)c.a.az < oz + (double)CHUNK_M) {
			const int64_t delta = c.corner_x - c.a.ax;
			const int64_t dir = delta >= 0 ? 1 : -1;
			const int64_t n_steps = (delta >= 0 ? delta : -delta) / BRIDGE_STEP_M;
			int64_t i_lo = 1;
			int64_t i_hi = n_steps - 1; // 端点（锚点/角点）不计
			if (dir > 0) {
				i_lo = ceil_div_i64(p_chunk_x * CHUNK_M - c.a.ax, BRIDGE_STEP_M);
				i_hi = floor_div_i64(p_chunk_x * CHUNK_M + CHUNK_M - 1 - c.a.ax, BRIDGE_STEP_M);
			} else {
				i_hi = floor_div_i64(c.a.ax - p_chunk_x * CHUNK_M, BRIDGE_STEP_M);
				i_lo = floor_div_i64(c.a.ax - (p_chunk_x * CHUNK_M + CHUNK_M), BRIDGE_STEP_M) + 1;
			}
			if (i_lo < 1) {
				i_lo = 1;
			}
			if (i_hi > n_steps - 1) {
				i_hi = n_steps - 1;
			}
			for (int64_t i = i_lo; i <= i_hi; i++) {
				const int64_t px = c.a.ax + dir * i * BRIDGE_STEP_M;
				if (_layer_at((double)px, (double)c.a.az, "river") <= BRIDGE_RIVER_M) {
					Dictionary br;
					br["wx"] = px;
					br["wz"] = c.a.az;
					br["corridor_id"] = c.id_hash;
					bridges.append(br);
				}
			}
		}
		// 段 2（沿 z，x 固定 = corner_x）。
		if ((double)c.corner_x >= ox && (double)c.corner_x < ox + (double)CHUNK_M) {
			const int64_t delta = c.b.az - c.a.az;
			const int64_t dir = delta >= 0 ? 1 : -1;
			const int64_t n_steps = (delta >= 0 ? delta : -delta) / BRIDGE_STEP_M;
			int64_t i_lo = 1;
			int64_t i_hi = n_steps - 1;
			if (dir > 0) {
				i_lo = ceil_div_i64(p_chunk_z * CHUNK_M - c.a.az, BRIDGE_STEP_M);
				i_hi = floor_div_i64(p_chunk_z * CHUNK_M + CHUNK_M - 1 - c.a.az, BRIDGE_STEP_M);
			} else {
				i_hi = floor_div_i64(c.a.az - p_chunk_z * CHUNK_M, BRIDGE_STEP_M);
				i_lo = floor_div_i64(c.a.az - (p_chunk_z * CHUNK_M + CHUNK_M), BRIDGE_STEP_M) + 1;
			}
			if (i_lo < 1) {
				i_lo = 1;
			}
			if (i_hi > n_steps - 1) {
				i_hi = n_steps - 1;
			}
			for (int64_t i = i_lo; i <= i_hi; i++) {
				const int64_t pz = c.a.az + dir * i * BRIDGE_STEP_M;
				if (_layer_at((double)c.corner_x, (double)pz, "river") <= BRIDGE_RIVER_M) {
					Dictionary br;
					br["wx"] = c.corner_x;
					br["wz"] = pz;
					br["corridor_id"] = c.id_hash;
					bridges.append(br);
				}
			}
		}
	}

	// ---- 地表控制/路网权重（16×16 @4 m；u_layer3_control 数据源，ADR-16 §9.2）----
	PackedFloat32Array surface;
	surface.resize(SURFACE_N * SURFACE_N);
	for (int64_t iz = 0; iz < SURFACE_N; iz++) {
		for (int64_t ix = 0; ix < SURFACE_N; ix++) {
			const double sx = ox + ((double)ix + 0.5) * SURFACE_STEP_M;
			const double sz = oz + ((double)iz + 0.5) * SURFACE_STEP_M;
			surface.set(iz * SURFACE_N + ix, (float)_surface_weight(cities, corridors, sx, sz));
		}
	}

	Dictionary counts;
	Dictionary by_cat;
	by_cat["residential"] = cat_counts[CAT_RESIDENTIAL];
	by_cat["commercial"] = cat_counts[CAT_COMMERCIAL];
	by_cat["industrial"] = cat_counts[CAT_INDUSTRIAL];
	by_cat["cbd"] = cat_counts[CAT_CBD];
	counts["buildings"] = (int64_t)buildings.size();
	counts["blocks"] = (int64_t)proxies.size();
	counts["bridges"] = (int64_t)bridges.size();
	counts["corridors"] = (int64_t)corridor_dicts.size();
	counts["categories"] = by_cat;

	out["chunk_x"] = p_chunk_x;
	out["chunk_z"] = p_chunk_z;
	out["city_version"] = uses_city_layout() ? CITY_ALGORITHM_VERSION : LEGACY_CITY_ALGORITHM_VERSION;
	out["id_version"] = uses_city_layout() ? BUILDING_ID_VERSION : LEGACY_BUILDING_ID_VERSION;
	out["buildings"] = buildings;
	if (uses_city_layout()) {
		out["decorations"] = decorations;
	}
	out["block_proxies"] = proxies;
	out["bridges"] = bridges;
	out["corridors"] = corridor_dicts;
	out["surface_control"] = surface;
	out["counts"] = counts;
	// 全字段确定性（无时序/计时字段）：同 seed 同坐标跨实例 var_to_bytes 按位一致。
	return out;
}

// ---- 查询面 ----

Dictionary GigantCityGenerator::find_city_near(int64_t p_chunk_x, int64_t p_chunk_z,
		int64_t p_max_ring_cells) const {
	Dictionary out;
	out["exists"] = false;
	ERR_FAIL_COND_V_MSG(!initialized, out, "GigantCityGenerator.find_city_near: not initialized");
	ERR_FAIL_COND_V_MSG(p_max_ring_cells < 0, out,
			"GigantCityGenerator.find_city_near: max_ring_cells must be >= 0");
	const int64_t ccx = p_chunk_x * CHUNK_M + CHUNK_M / 2;
	const int64_t ccz = p_chunk_z * CHUNK_M + CHUNK_M / 2;
	const int64_t l1_cx = floor_div_i64(ccx, L1_CELL_M);
	const int64_t l1_cz = floor_div_i64(ccz, L1_CELL_M);
	bool found = false;
	int64_t best_l1_x = 0;
	int64_t best_l1_z = 0;
	CityAnchor best_anchor;
	double best_d2 = 0.0;
	for (int64_t ring = 0; ring <= p_max_ring_cells; ring++) {
		for (int64_t dz = -ring; dz <= ring; dz++) {
			for (int64_t dx = -ring; dx <= ring; dx++) {
				if (std::abs(dx) != ring && std::abs(dz) != ring) {
					continue; // 只扫本环（避免重复扫内环）
				}
				CityAnchor a;
				_city_anchor(l1_cx + dx, l1_cz + dz, a);
				if (a.radius <= 0.0) {
					continue;
				}
				const double ddx = (double)(a.ax - ccx);
				const double ddz = (double)(a.az - ccz);
				const double d2 = ddx * ddx + ddz * ddz;
				if (!found || d2 < best_d2) {
					found = true;
					best_d2 = d2;
					best_l1_x = l1_cx + dx;
					best_l1_z = l1_cz + dz;
					best_anchor = a;
				}
			}
		}
		if (found) {
			break; // 最近环内已有城市即返回（环序确定性）
		}
	}
	if (found) {
		out["exists"] = true;
		out["l1_x"] = best_l1_x;
		out["l1_z"] = best_l1_z;
		out["anchor_wx"] = best_anchor.ax;
		out["anchor_wz"] = best_anchor.az;
		out["radius_m"] = best_anchor.radius;
		out["chunk_x"] = floor_div_i64(best_anchor.ax, CHUNK_M);
		out["chunk_z"] = floor_div_i64(best_anchor.az, CHUNK_M);
	}
	return out;
}

std::vector<GigantCityGenerator::RoamingHint> GigantCityGenerator::roaming_hints(
		double p_center_x, double p_center_z, double p_radius, double p_giant_x, double p_giant_z) const {
	std::vector<RoamingHint> hints;
	if (!initialized) {
		return hints;
	}

	// Both endpoint cells of a straight segment crossing the circle are in or next
	// to the cells intersecting it, since a corridor joins immediate neighbours.
	const int64_t min_x = (int64_t)std::floor((p_center_x - p_radius) / L1_CELL_M) - 1;
	const int64_t max_x = (int64_t)std::floor((p_center_x + p_radius) / L1_CELL_M) + 1;
	const int64_t min_z = (int64_t)std::floor((p_center_z - p_radius) / L1_CELL_M) - 1;
	const int64_t max_z = (int64_t)std::floor((p_center_z + p_radius) / L1_CELL_M) + 1;
	std::vector<CityAnchor> cities;
	const double radius_squared = p_radius * p_radius;
	for (int64_t z = min_z; z <= max_z; ++z) {
		for (int64_t x = min_x; x <= max_x; ++x) {
			CityAnchor city;
			_city_anchor(x, z, city);
			if (city.radius <= 0.0) {
				continue;
			}
			cities.push_back(city);
			const double dx = city.ax - p_center_x;
			const double dz = city.az - p_center_z;
			if (dx * dx + dz * dz <= radius_squared) {
				hints.push_back({double(city.ax), double(city.az), false});
			}
		}
	}

	// Clip each axis-aligned segment to the circle before projecting onto it.
	// The look-ahead points keep the giant moving along a road after reaching it.
	auto add_segment = [&](double p_start, double p_end, double p_fixed, bool p_along_x) {
		const double cross = p_fixed - (p_along_x ? p_center_z : p_center_x);
		if (cross * cross >= radius_squared || p_start == p_end) {
			return;
		}
		const double mid = p_along_x ? p_center_x : p_center_z;
		const double reach = std::sqrt(radius_squared - cross * cross);
		const double lo = std::max(std::min(p_start, p_end), mid - reach);
		const double hi = std::min(std::max(p_start, p_end), mid + reach);
		if (lo > hi) {
			return;
		}
		const double closest = std::clamp(p_along_x ? p_giant_x : p_giant_z, lo, hi);
		for (double advance : {0.0, -320.0, 320.0}) {
			const double along = std::clamp(closest + advance, lo, hi);
			hints.push_back(p_along_x ? RoamingHint{along, p_fixed, true} : RoamingHint{p_fixed, along, true});
		}
	};

	for (size_t i = 0; i < cities.size(); ++i) {
		for (size_t j = i + 1; j < cities.size(); ++j) {
			Corridor corridor;
			if (_corridor_between(cities[i], cities[j], corridor)) {
				add_segment(corridor.a.ax, corridor.corner_x, corridor.corner_z, true);
				add_segment(corridor.corner_z, corridor.b.az, corridor.corner_x, false);
			}
		}
	}
	return hints;
}

Dictionary GigantCityGenerator::get_stats() const {
	Dictionary out;
	out["initialized"] = initialized;
	out["world_seed"] = world_seed;
	out["city_algorithm_version"] = uses_city_layout() ? CITY_ALGORITHM_VERSION : LEGACY_CITY_ALGORITHM_VERSION;
	out["building_id_version"] = uses_city_layout() ? BUILDING_ID_VERSION : LEGACY_BUILDING_ID_VERSION;
	out["l1_cell_m"] = L1_CELL_M;
	out["block_m"] = BLOCK_M;
	out["surface_cells_per_side"] = SURFACE_N;
	out["surface_step_m"] = SURFACE_STEP_M;
	out["corridor_max_len_m"] = CORRIDOR_MAX_LEN_M;
	out["terrace_step_m"] = TERRACE_STEP_M;
	out["anchor_river_reject_m"] = ANCHOR_RIVER_REJECT_M;
	out["anchor_max_grade"] = ANCHOR_MAX_GRADE;
	out["block_river_reject_m"] = BLOCK_RIVER_REJECT_M;
	out["block_max_grade"] = BLOCK_MAX_GRADE;
	if (uses_city_layout()) {
		out["layout_buildings"] = height->get_city_layout()->building_count();
		out["layout_period_x_m"] = gigant::CityLayout::WIDTH;
		out["layout_period_z_m"] = gigant::CityLayout::DEPTH;
	}
	return out;
}

int64_t GigantCityGenerator::get_city_algorithm_version() {
	return CITY_ALGORITHM_VERSION;
}

int64_t GigantCityGenerator::get_building_id_version() {
	return BUILDING_ID_VERSION;
}

int64_t GigantCityGenerator::get_l1_cell_m() {
	return L1_CELL_M;
}

int64_t GigantCityGenerator::get_block_size_m() {
	return BLOCK_M;
}

int64_t GigantCityGenerator::get_surface_cells_per_side() {
	return SURFACE_N;
}

void GigantCityGenerator::_bind_methods() {
	ClassDB::bind_method(D_METHOD("uses_city_layout"), &GigantCityGenerator::uses_city_layout);
	ClassDB::bind_method(D_METHOD("sample_layout_surface", "x", "z"), &GigantCityGenerator::sample_layout_surface);
	ClassDB::bind_method(D_METHOD("setup", "world_seed", "height"), &GigantCityGenerator::setup);
	ClassDB::bind_method(D_METHOD("generate_chunk", "chunk_x", "chunk_z"),
			&GigantCityGenerator::generate_chunk);
	ClassDB::bind_method(D_METHOD("find_city_near", "chunk_x", "chunk_z", "max_ring_cells"),
			&GigantCityGenerator::find_city_near);
	ClassDB::bind_method(D_METHOD("get_stats"), &GigantCityGenerator::get_stats);
	ClassDB::bind_static_method("GigantCityGenerator",
			D_METHOD("get_city_algorithm_version"), &GigantCityGenerator::get_city_algorithm_version);
	ClassDB::bind_static_method("GigantCityGenerator",
			D_METHOD("get_building_id_version"), &GigantCityGenerator::get_building_id_version);
	ClassDB::bind_static_method("GigantCityGenerator",
			D_METHOD("get_l1_cell_m"), &GigantCityGenerator::get_l1_cell_m);
	ClassDB::bind_static_method("GigantCityGenerator",
			D_METHOD("get_block_size_m"), &GigantCityGenerator::get_block_size_m);
	ClassDB::bind_static_method("GigantCityGenerator",
			D_METHOD("get_surface_cells_per_side"), &GigantCityGenerator::get_surface_cells_per_side);
}
