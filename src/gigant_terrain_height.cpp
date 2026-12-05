#include "gigant_terrain_height.h"

#include "gigant_city.h"
#include "gigant_grid.h"

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/core/math.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>

using namespace godot;

namespace {
constexpr uint64_t TH_K_DOMAIN = 0xC2B2AE3D27D4EB4FULL;
constexpr uint64_t TH_K_MIX = 0x165667B19E3779F9ULL;
constexpr uint64_t TH_LBL_ANCHOR = 1;
constexpr uint64_t TH_LBL_JITTER_X = 2;
constexpr uint64_t TH_LBL_JITTER_Z = 3;
constexpr uint64_t TH_LBL_RADIUS = 4;
constexpr uint64_t TH_LBL_ALTERNATE_SITE = 11;

uint64_t th_sm64(uint64_t p_v) {
	p_v += 0x9E3779B97F4A7C15ULL;
	p_v = (p_v ^ (p_v >> 30)) * 0xBF58476D1CE4E5B9ULL;
	p_v = (p_v ^ (p_v >> 27)) * 0x94D049BB133111EBULL;
	return p_v ^ (p_v >> 31);
}

uint64_t th_mix64(uint64_t p_h, uint64_t p_v) {
	return th_sm64(p_h ^ th_sm64(p_v + TH_K_MIX));
}

uint64_t th_domain(uint64_t p_label) {
	return th_sm64(p_label + TH_K_DOMAIN);
}

double th_h01(uint64_t p_h) {
	return (double)(p_h >> 11) * (1.0 / 9007199254740992.0);
}

double th_smooth01(double p_t) {
	const double c = p_t < 0.0 ? 0.0 : (p_t > 1.0 ? 1.0 : p_t);
	return c * c * (3.0 - 2.0 * c);
}
} // namespace

void GigantTerrainHeight::_ensure_noise() const {
	// const 语义下的惰性初始化：首次采样前 set_world_seed 已就位（构造后立即调用者占绝大多数；
	// 未设 seed 时按 seed=0 采样，仍为确定性输出）。
	if (noise.is_null()) {
		noise.instantiate();
	}
}

void GigantTerrainHeight::set_world_seed(int64_t p_seed) {
	_ensure_noise();
	noise->set_world_seed(p_seed);
}

int64_t GigantTerrainHeight::get_world_seed() const {
	return noise.is_valid() ? noise->get_world_seed() : 0;
}

int64_t GigantTerrainHeight::get_version() {
	return TERRAIN_HEIGHT_VERSION;
}

double GigantTerrainHeight::_sample_layer(double p_wx, double p_wz, double p_lambda) const {
	// λ 为 2 的幂（≤65536）：整数米坐标下 wx/λ 为精确指数缩放；floor 语义对负坐标正确。
	// 分解后走 GigantLatticeNoise.sample_2d（ADR-09 哈希 + quintic fade，纯算术路径）。
	// frac 以 float 传递：λ ≤ 65536 ⇒ 整数米格点的 frac = k/λ（≤16 位尾数）精确表示；
	// 非整数坐标下同一 double 世界坐标恒映射同一 float frac（表示无关按位一致）。
	const double cx = std::floor(p_wx / p_lambda);
	const double cz = std::floor(p_wz / p_lambda);
	const double fx = (p_wx - cx * p_lambda) / p_lambda;
	const double fz = (p_wz - cz * p_lambda) / p_lambda;
	return (double)noise->sample_2d((int64_t)cx, (int64_t)cz, (float)fx, (float)fz);
}

double GigantTerrainHeight::_eval_raw_hills(double p_wx, double p_wz) const {
	// 256 m 丘陵 + 4 阶平滑台地，范围 [-1.0, +11.0] m（保持近域 < 40 m 合约与远景山脊兼容）。
	const double n256 = _sample_layer(p_wx, p_wz, HILLS_WAVELENGTH);
	const double t = n256 * 0.5 + 0.5;
	const double f = t * HILLS_TERRACE_LEVELS;
	const double fl = std::floor(f);
	const double fr = f - fl;
	const double sm = th_smooth01((fr - 0.6) / 0.4);
	const double terrace = (fl + sm) / HILLS_TERRACE_LEVELS;
	return -1.0 + 12.0 * terrace;
}

double GigantTerrainHeight::_eval_ungraded_height(double p_wx, double p_wz) const {
	const double base = BASE1_AMP * _sample_layer(p_wx, p_wz, BASE1_WAVELENGTH)
			+ BASE2_AMP * _sample_layer(p_wx, p_wz, BASE2_WAVELENGTH);
	const double hills = _eval_raw_hills(p_wx, p_wz);
	const double n512 = _sample_layer(p_wx, p_wz, RIVER_WAVELENGTH);
	const double wsm = th_smooth01((RIVER_HALF_BAND - std::abs(n512)) / RIVER_HALF_BAND);
	const double river = -RIVER_DEPTH * wsm;
	return base + hills + river + _eval_ridge(p_wx, p_wz);
}

double GigantTerrainHeight::_eval_ridge(double p_wx, double p_wz) const {
	const double distance = std::sqrt(p_wx * p_wx + p_wz * p_wz);
	if (distance <= RIDGE_GATE_START_M) {
		return 0.0;
	}
	const double gate = th_smooth01((distance - RIDGE_GATE_START_M) / (RIDGE_GATE_END_M - RIDGE_GATE_START_M));
	const double region = _sample_layer(p_wx + 32768.0, p_wz - 32768.0, RIDGE_REGION_WAVELENGTH);
	const double amplitude = 0.12 + 0.88 * th_smooth01((region + 0.16) / 0.42);
	const double ridge = 1.0 - std::abs(_sample_layer(p_wx, p_wz, RIDGE_WAVELENGTH));
	return RIDGE_AMP * gate * amplitude * ridge;
}

GigantTerrainHeight::CityAnchor GigantTerrainHeight::sample_city_anchor(
		int64_t p_seed, int64_t p_l1_x, int64_t p_l1_z) const {
	using City = GigantCityGenerator;
	_ensure_noise();

	uint64_t h = th_domain(TH_LBL_ANCHOR);
	h = th_mix64(h, uint64_t(City::LEGACY_CITY_ALGORITHM_VERSION));
	h = th_mix64(h, uint64_t(p_seed));
	h = th_mix64(h, uint64_t(p_l1_x));
	h = th_mix64(h, uint64_t(p_l1_z));
	const double roll = th_h01(h);
	constexpr int64_t jitter = City::ANCHOR_JITTER_MAX_M;
	const int64_t centre_x = p_l1_x * City::L1_CELL_M + City::L1_CELL_M / 2;
	const int64_t centre_z = p_l1_z * City::L1_CELL_M + City::L1_CELL_M / 2;
	uint64_t site = h;
	for (int attempt = 0; attempt < City::ANCHOR_SITE_ATTEMPTS; ++attempt) {
		const int64_t ax = centre_x + int64_t(th_h01(th_mix64(site, TH_LBL_JITTER_X)) * (2 * jitter)) - jitter;
		const int64_t az = centre_z + int64_t(th_h01(th_mix64(site, TH_LBL_JITTER_Z)) * (2 * jitter)) - jitter;
		if (_is_city_site(ax, az, roll)) {
			const double radius = City::CITY_R_MIN_M + th_h01(th_mix64(h, TH_LBL_RADIUS)) * City::CITY_R_SPAN_M;
			return {p_l1_x, p_l1_z, ax, az, radius};
		}
		site = th_mix64(site, TH_LBL_ALTERNATE_SITE);
	}
	return {};
}

bool GigantTerrainHeight::_is_city_site(double p_wx, double p_wz, double p_roll) const {
	using City = GigantCityGenerator;
	const double n512 = _sample_layer(p_wx, p_wz, RIVER_WAVELENGTH);
	const double river = -RIVER_DEPTH * th_smooth01((RIVER_HALF_BAND - std::abs(n512)) / RIVER_HALF_BAND);
	if (river <= City::ANCHOR_RIVER_REJECT_M) {
		return false;
	}
	const bool shallow = river >= City::ANCHOR_SHALLOW_LO && river <= City::ANCHOR_SHALLOW_HI;
	if (p_roll >= City::ANCHOR_P_BASE + (shallow ? City::ANCHOR_P_SHALLOW_BONUS : 0.0)) {
		return false;
	}
	if (_eval_ridge(p_wx, p_wz) >= City::ANCHOR_RIDGE_REJECT_M) {
		return false;
	}

	const double centre_height = _eval_ungraded_height(p_wx, p_wz);
	const int64_t offsets[4][2] = {{128, 0}, {-128, 0}, {0, 128}, {0, -128}};
	for (const auto &offset : offsets) {
		const double nearby_height = _eval_ungraded_height(p_wx + offset[0], p_wz + offset[1]);
		if (std::abs(nearby_height - centre_height) / 128.0 > City::ANCHOR_MAX_GRADE) {
			return false;
		}
	}
	return true;
}

const GigantTerrainHeight::CityAnchor &GigantTerrainHeight::_cached_city_anchor(double p_wx, double p_wz) const {
	using City = GigantCityGenerator;
	const int64_t l1_x = int64_t(std::floor(p_wx / double(City::L1_CELL_M)));
	const int64_t l1_z = int64_t(std::floor(p_wz / double(City::L1_CELL_M)));
	const int64_t seed = get_world_seed();

	struct CityCacheSlot {
		bool valid = false;
		int64_t seed = 0;
		int64_t l1_x = 0;
		int64_t l1_z = 0;
		CityAnchor anchor;
	};
	thread_local CityCacheSlot cache[4];
	const size_t cache_idx = (size_t)(((uint64_t)l1_x * 73856093ULL ^ (uint64_t)l1_z * 19349663ULL) & 3ULL);
	CityCacheSlot &slot = cache[cache_idx];

	if (!slot.valid || slot.seed != seed || slot.l1_x != l1_x || slot.l1_z != l1_z) {
		slot.valid = true;
		slot.seed = seed;
		slot.l1_x = l1_x;
		slot.l1_z = l1_z;
		slot.anchor = sample_city_anchor(seed, l1_x, l1_z);
	}

	return slot.anchor;
}

double GigantTerrainHeight::_eval_city_weight(double p_wx, double p_wz) const {
	using City = GigantCityGenerator;
	const auto &anchor = _cached_city_anchor(p_wx, p_wz);
	if (anchor.radius <= 0.0) {
		return 0.0;
	}
	const double dx = p_wx - anchor.ax;
	const double dz = p_wz - anchor.az;
	const double dist = std::sqrt(dx * dx + dz * dz);
	return th_smooth01((City::CITY_GRADING_EDGE - dist / anchor.radius) / 0.35);
}

bool GigantTerrainHeight::load_city_layout(const String &p_records, const String &p_surface) {
	if (city_layout) {
		return false;
	}
	auto layout = std::make_unique<gigant::CityLayout>();
	if (!layout->load(p_records, p_surface)) {
		return false;
	}
	city_layout = std::move(layout);
	return true;
}

double GigantTerrainHeight::_authored_weight(const CityAnchor &p_anchor, double p_wx, double p_wz) const {
	if (p_anchor.radius <= 0.0) {
		return 0.0;
	}
	const double edge = gigant::CityLayout::edge_distance(p_wx - p_anchor.ax, p_wz - p_anchor.az, p_anchor.radius);
	return th_smooth01((112.0 - edge) / 112.0);
}

void GigantTerrainHeight::_eval_base_layers(double p_wx, double p_wz,
		double &r_base, double &r_hills, double &r_river, double &r_ridge, bool p_shape_river) const {
	_ensure_noise();

	// ---- 1) base：低频缓起伏（64 m × 0.60 m + 128 m × 2.20 m）----
	r_base = BASE1_AMP * _sample_layer(p_wx, p_wz, BASE1_WAVELENGTH)
			+ BASE2_AMP * _sample_layer(p_wx, p_wz, BASE2_WAVELENGTH);

	// ---- 2) hills：256 m 丘陵 + 4 阶平滑台地 ----
	r_hills = _eval_raw_hills(p_wx, p_wz);

	// ---- 3) river：512 m ridged 河谷网（river 语义合同保持不变）----
	const double n512 = _sample_layer(p_wx, p_wz, RIVER_WAVELENGTH);
	const double a = std::abs(n512);
	const double wsm = th_smooth01((RIVER_HALF_BAND - a) / RIVER_HALF_BAND);
	r_river = -RIVER_DEPTH * wsm;

	// ---- 4) ridge：2048 m 山脊，受盆地与山脉带调幅 ----
	r_ridge = _eval_ridge(p_wx, p_wz);

	// ---- 5) 城市聚落缓坡台地整地：压低城内微起伏并用 128 m 街区中心平滑台地 ----
	double authored_w = 0.0;
	double authored_channel = 0.0;
	if (city_layout) {
		const auto &anchor = _cached_city_anchor(p_wx, p_wz);
		authored_w = _authored_weight(anchor, p_wx, p_wz);
		if (authored_w > 0.0) {
			r_base *= 1.0 - 0.96 * authored_w;
			const double gradation = 3.5 + 0.65 * _sample_layer(p_wx, p_wz, HILLS_WAVELENGTH * 2.0);
			r_hills += authored_w * (gradation - r_hills);
			const double anchor_ridge = _eval_ridge(anchor.ax, anchor.az);
			r_ridge += authored_w * 0.78 * (anchor_ridge - r_ridge);
			if (p_shape_river) {
				authored_channel = -2.8 * city_layout->water(p_wx - anchor.ax, p_wz - anchor.az);
			}
		}
	}
	const double city_w = city_layout ? 0.0 : _eval_city_weight(p_wx, p_wz);
	if (city_w > 0.0) {
		r_base *= (1.0 - 0.85 * city_w);

		const int64_t cx = (int64_t)std::floor((p_wx - 64.0) / 128.0);
		const int64_t cz = (int64_t)std::floor((p_wz - 64.0) / 128.0);
		const double fx = std::clamp((p_wx - ((double)cx * 128.0 + 64.0)) / 128.0, 0.0, 1.0);
		const double fz = std::clamp((p_wz - ((double)cz * 128.0 + 64.0)) / 128.0, 0.0, 1.0);
		const double sx = th_smooth01((fx - 0.39) / 0.22);
		const double sz = th_smooth01((fz - 0.39) / 0.22);
		const double bx_w0 = 1.0 - sx;
		const double bx_w1 = sx;
		const double bz_w0 = 1.0 - sz;
		const double bz_w1 = sz;

		auto block_h = [&](int64_t p_bx, int64_t p_bz) -> double {
			const double h = _eval_raw_hills((double)p_bx * 128.0 + 64.0, (double)p_bz * 128.0 + 64.0);
			return std::floor(h / 2.0) * 2.0;
		};
		double terrace_h = 0.0;
		if (bx_w0 > 0.0 && bz_w0 > 0.0) {
			terrace_h += (bx_w0 * bz_w0) * block_h(cx, cz);
		}
		if (bx_w1 > 0.0 && bz_w0 > 0.0) {
			terrace_h += (bx_w1 * bz_w0) * block_h(cx + 1, cz);
		}
		if (bx_w0 > 0.0 && bz_w1 > 0.0) {
			terrace_h += (bx_w0 * bz_w1) * block_h(cx, cz + 1);
		}
		if (bx_w1 > 0.0 && bz_w1 > 0.0) {
			terrace_h += (bx_w1 * bz_w1) * block_h(cx + 1, cz + 1);
		}
		r_hills = r_hills + (0.88 * city_w) * (terrace_h - r_hills);
	}

	if (!p_shape_river) {
		r_river = 0.0;
		return;
	}

	// ---- 6) 河床统一平缓水位与两岸堤岸平滑过渡（相对 ridge 叠加，杜绝远域山脊深切峡谷）----
	const double local_land = r_base + r_hills;
	const double water_bed_local = -3.0;
	const double bank_target_local = 1.5;
	const double vw = th_smooth01((RIVER_BANK_HALF_BAND - a) / (RIVER_BANK_HALF_BAND - 0.044));
	const double carved_local = local_land + (0.60 * vw) * (bank_target_local - local_land);
	const double cw = th_smooth01((0.044 - a) / (0.044 - 0.030));
	const double final_local = carved_local + cw * (water_bed_local - carved_local);

	// 将局部河道整平形变合入 hills 差值，保持 sample_world_base == base + hills + river + ridge 精确闭合。
	r_river = (1.0 - authored_w) * r_river + authored_w * authored_channel;
	r_hills = (1.0 - authored_w) * final_local + authored_w * (local_land + authored_channel) - r_base - r_river;
}

double GigantTerrainHeight::_crater_delta(const Crater &p_c, double p_wx, double p_wz) const {
	// 纯算术四次碗形 (1−e²)²（ADR-15 §6.3：跨端按位一致；cos 剖面仅存于 PoC-04 存档类）。
	const double dx = p_wx - p_c.cx;
	const double dz = p_wz - p_c.cz;
	const double lx = dx * p_c.cos_r + dz * p_c.sin_r;
	const double lz = -dx * p_c.sin_r + dz * p_c.cos_r;
	const double ex = lx / p_c.semi_a;
	const double ez = lz / p_c.semi_b;
	const double e2 = ex * ex + ez * ez;
	if (e2 >= 1.0) {
		return 0.0;
	}
	const double one_minus = 1.0 - e2;
	return -p_c.depth * one_minus * one_minus;
}

float GigantTerrainHeight::sample_world_base(double p_wx, double p_wz) const {
	double base = 0.0;
	double hills = 0.0;
	double river = 0.0;
	double ridge = 0.0;
	_eval_base_layers(p_wx, p_wz, base, hills, river, ridge);
	return (float)(base + hills + river + ridge);
}

float GigantTerrainHeight::sample_world_with_relief(double p_wx, double p_wz, double &r_relief) const {
	double base = 0.0;
	double hills = 0.0;
	double river = 0.0;
	double ridge = 0.0;
	_eval_base_layers(p_wx, p_wz, base, hills, river, ridge);
	r_relief = (hills - HILLS_MEAN) + ridge;
	return (float)(base + hills + river + ridge);
}

float GigantTerrainHeight::sample_world_before_river(double p_wx, double p_wz) const {
	double base, hills, river, ridge;
	_eval_base_layers(p_wx, p_wz, base, hills, river, ridge, false);
	return float(base + hills + ridge);
}

bool GigantTerrainHeight::is_river_bed_or_bank(double p_wx, double p_wz) const {
	if (city_layout) {
		const auto &anchor = _cached_city_anchor(p_wx, p_wz);
		if (_authored_weight(anchor, p_wx, p_wz) > 0.5) {
			return city_layout->water(p_wx - anchor.ax, p_wz - anchor.az) > 0.12;
		}
	}
	_ensure_noise();
	return std::abs(_sample_layer(p_wx, p_wz, RIVER_WAVELENGTH)) < RIVER_BANK_HALF_BAND;
}

float GigantTerrainHeight::sample_world_river(double p_wx, double p_wz) const {
	_ensure_noise();
	const double n512 = _sample_layer(p_wx, p_wz, RIVER_WAVELENGTH);
	const double band = (RIVER_HALF_BAND - std::abs(n512)) / RIVER_HALF_BAND;
	const double wc = band < 0.0 ? 0.0 : (band > 1.0 ? 1.0 : band);
	const double wsm = wc * wc * (3.0 - 2.0 * wc);
	const double natural = -RIVER_DEPTH * wsm;
	if (city_layout) {
		const auto &anchor = _cached_city_anchor(p_wx, p_wz);
		const double weight = _authored_weight(anchor, p_wx, p_wz);
		if (weight > 0.0) {
			return float(natural * (1.0 - weight) - weight * 2.8 * city_layout->water(p_wx - anchor.ax, p_wz - anchor.az));
		}
	}
	return float(natural);
}

float GigantTerrainHeight::sample_world(double p_wx, double p_wz) const {
	double h = (double)sample_world_base(p_wx, p_wz);
	for (const Crater &c : craters) {
		h += _crater_delta(c, p_wx, p_wz);
	}
	return (float)h;
}

float GigantTerrainHeight::sample_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) const {
	int64_t cx = p_chunk_x;
	int64_t cz = p_chunk_z;
	double ox = (double)p_offset.x;
	double oz = (double)p_offset.z;
	gigant::grid::normalize(cx, cz, ox, oz);
	return sample_world((double)cx * (double)gigant::grid::CHUNK_SIZE + ox,
			(double)cz * (double)gigant::grid::CHUNK_SIZE + oz);
}

Dictionary GigantTerrainHeight::sample_layers_global(int64_t p_chunk_x, int64_t p_chunk_z,
		const Vector3 &p_offset) const {
	int64_t cx = p_chunk_x;
	int64_t cz = p_chunk_z;
	double ox = (double)p_offset.x;
	double oz = (double)p_offset.z;
	gigant::grid::normalize(cx, cz, ox, oz);
	const double wx = (double)cx * (double)gigant::grid::CHUNK_SIZE + ox;
	const double wz = (double)cz * (double)gigant::grid::CHUNK_SIZE + oz;

	double base = 0.0;
	double hills = 0.0;
	double river = 0.0;
	double ridge = 0.0;
	_eval_base_layers(wx, wz, base, hills, river, ridge);
	double crater = 0.0;
	for (const Crater &c : craters) {
		crater += _crater_delta(c, wx, wz);
	}

	Dictionary out;
	out["base"] = base;
	out["hills"] = hills;
	out["river"] = river;
	out["ridge"] = ridge;
	out["crater"] = crater;
	out["total"] = base + hills + river + ridge + crater;
	out["terrain_height_version"] = city_layout ? TERRAIN_HEIGHT_VERSION : 3;
	return out;
}

int64_t GigantTerrainHeight::add_crater(double p_cx, double p_cz, double p_semi_a, double p_semi_b,
		double p_rotation_deg, double p_depth) {
	ERR_FAIL_COND_V_MSG(p_semi_a <= 0.0 || p_semi_b <= 0.0, -1,
			"GigantTerrainHeight.add_crater: semi axes must be positive");
	Crater c;
	c.cx = p_cx;
	c.cz = p_cz;
	c.semi_a = p_semi_a;
	c.semi_b = p_semi_b;
	const double rad = Math::deg_to_rad(p_rotation_deg);
	// 旋转角仅入栈时经一次 libm（存参数本身即权威数据，ADR-02 语义）；采样路径纯算术。
	c.cos_r = std::cos(rad);
	c.sin_r = std::sin(rad);
	c.depth = p_depth;
	c.reach = p_semi_a > p_semi_b ? p_semi_a : p_semi_b;
	craters.push_back(c);
	return (int64_t)craters.size() - 1;
}

void GigantTerrainHeight::clear_craters() {
	craters.clear();
}

int64_t GigantTerrainHeight::get_crater_count() const {
	return (int64_t)craters.size();
}

PackedFloat32Array GigantTerrainHeight::bake_chunk_heightfield(int64_t p_chunk_x, int64_t p_chunk_z,
		int64_t p_cells_per_side) const {
	ERR_FAIL_COND_V_MSG(p_cells_per_side < 1 || p_cells_per_side > 4096, PackedFloat32Array(),
			"GigantTerrainHeight.bake_chunk_heightfield: cells_per_side out of range");
	const int64_t n = p_cells_per_side + 1;
	const double origin_x = (double)p_chunk_x * (double)gigant::grid::CHUNK_SIZE;
	const double origin_z = (double)p_chunk_z * (double)gigant::grid::CHUNK_SIZE;
	const double step = (double)gigant::grid::CHUNK_SIZE / (double)p_cells_per_side;
	// 1 m 整数格点为按位一致合同路径；非 1 m 步长为 double 直采（仍确定性）。
	PackedFloat32Array out;
	out.resize(n * n);
	for (int64_t iz = 0; iz < n; iz++) {
		for (int64_t ix = 0; ix < n; ix++) {
			out.set(iz * n + ix, sample_world_base(origin_x + (double)ix * step, origin_z + (double)iz * step));
		}
	}
	return out;
}

void GigantTerrainHeight::_bind_methods() {
	ClassDB::bind_method(D_METHOD("load_city_layout", "records", "surface"), &GigantTerrainHeight::load_city_layout);
	ClassDB::bind_method(D_METHOD("set_world_seed", "seed"), &GigantTerrainHeight::set_world_seed);
	ClassDB::bind_method(D_METHOD("get_world_seed"), &GigantTerrainHeight::get_world_seed);
	ClassDB::bind_static_method("GigantTerrainHeight", D_METHOD("get_version"), &GigantTerrainHeight::get_version);
	ClassDB::bind_method(D_METHOD("sample_global", "chunk_x", "chunk_z", "offset"), &GigantTerrainHeight::sample_global);
	ClassDB::bind_method(D_METHOD("sample_world", "wx", "wz"), &GigantTerrainHeight::sample_world);
	ClassDB::bind_method(D_METHOD("sample_world_base", "wx", "wz"), &GigantTerrainHeight::sample_world_base);
	ClassDB::bind_method(D_METHOD("sample_world_river", "wx", "wz"), &GigantTerrainHeight::sample_world_river);
	ClassDB::bind_method(D_METHOD("sample_layers_global", "chunk_x", "chunk_z", "offset"), &GigantTerrainHeight::sample_layers_global);
	ClassDB::bind_method(D_METHOD("add_crater", "cx", "cz", "semi_a", "semi_b", "rotation_deg", "depth"), &GigantTerrainHeight::add_crater);
	ClassDB::bind_method(D_METHOD("clear_craters"), &GigantTerrainHeight::clear_craters);
	ClassDB::bind_method(D_METHOD("get_crater_count"), &GigantTerrainHeight::get_crater_count);
	ClassDB::bind_method(D_METHOD("bake_chunk_heightfield", "chunk_x", "chunk_z", "cells_per_side"), &GigantTerrainHeight::bake_chunk_heightfield);

	ADD_PROPERTY(PropertyInfo(Variant::INT, "world_seed"), "set_world_seed", "get_world_seed");
}

GigantTerrainHeight::GigantTerrainHeight() {
}

GigantTerrainHeight::~GigantTerrainHeight() {
}
