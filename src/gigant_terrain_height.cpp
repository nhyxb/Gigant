#include "gigant_terrain_height.h"

#include "gigant_grid.h"

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/core/math.hpp>

#include <cmath>

using namespace godot;

namespace {
int64_t floor_div_i64(int64_t p_a, int64_t p_b) {
	int64_t q = p_a / p_b;
	int64_t r = p_a % p_b;
	if (r != 0 && ((r < 0) != (p_b < 0))) {
		q -= 1;
	}
	return q;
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
	// λ 为 2 的幂（≤2048）：整数米坐标下 wx/λ 为精确指数缩放；floor 语义对负坐标正确。
	// 分解后走 GigantLatticeNoise.sample_2d（ADR-09 哈希 + quintic fade，纯算术路径）。
	// frac 以 float 传递：λ ≤ 2048 ⇒ 整数米格点的 frac = k/λ（≤11 位尾数）精确表示；
	// 非整数坐标下同一 double 世界坐标恒映射同一 float frac（表示无关按位一致）。
	const double cx = std::floor(p_wx / p_lambda);
	const double cz = std::floor(p_wz / p_lambda);
	const double fx = (p_wx - cx * p_lambda) / p_lambda;
	const double fz = (p_wz - cz * p_lambda) / p_lambda;
	return (double)noise->sample_2d((int64_t)cx, (int64_t)cz, (float)fx, (float)fz);
}

void GigantTerrainHeight::_eval_base_layers(double p_wx, double p_wz,
		double &r_base, double &r_hills, double &r_river, double &r_ridge) const {
	_ensure_noise();

	// ---- base：8 m ×5 + 32 m ×2 双倍频缓起伏 ----
	r_base = BASE1_AMP * _sample_layer(p_wx, p_wz, BASE1_WAVELENGTH)
			+ BASE2_AMP * _sample_layer(p_wx, p_wz, BASE2_WAVELENGTH);

	// ---- hills：256 m 丘陵 + floor 量化台地（平滑阶地；纯算术 smoothstep）----
	const double n256 = _sample_layer(p_wx, p_wz, HILLS_WAVELENGTH);
	const double t = n256 * 0.5 + 0.5; // [0,1]
	const double f = t * HILLS_TERRACE_LEVELS;
	const double fl = std::floor(f);
	const double fr = f - fl; // [0,1)
	// 台地：每阶内前 60% 为平台（0），后 40% 平滑过渡到下一阶（smoothstep 纯算术）。
	const double trans = (fr - 0.6) / 0.4;
	const double tc = trans < 0.0 ? 0.0 : (trans > 1.0 ? 1.0 : trans);
	const double sm = tc * tc * (3.0 - 2.0 * tc);
	const double terrace = (fl + sm) / HILLS_TERRACE_LEVELS; // [0,1]
	r_hills = HILLS_AMP * (terrace * 2.0 - 1.0);

	// ---- river：512 m ridged 河谷网；谷线 = 噪声零等值线（1−|n| 脊化为谷线）----
	const double n512 = _sample_layer(p_wx, p_wz, RIVER_WAVELENGTH);
	const double band = (RIVER_HALF_BAND - std::abs(n512)) / RIVER_HALF_BAND;
	const double wc = band < 0.0 ? 0.0 : (band > 1.0 ? 1.0 : band);
	const double wsm = wc * wc * (3.0 - 2.0 * wc);
	r_river = -RIVER_DEPTH * wsm; // 浅滩缓坡下切（≤4 m；坡度 ~4/15 ≈ 15°）

	// ---- ridge：2048 m 远景山脊；幅值随离原点距离 0→250 m 渐升（近域缓丘、外围成山）----
	const double d = std::sqrt(p_wx * p_wx + p_wz * p_wz); // IEEE 正确舍入，跨端一致
	const double gate = (d - RIDGE_GATE_START_M) / (RIDGE_GATE_END_M - RIDGE_GATE_START_M);
	const double gc = gate < 0.0 ? 0.0 : (gate > 1.0 ? 1.0 : gate);
	const double gsm = gc * gc * (3.0 - 2.0 * gc);
	const double n2048 = _sample_layer(p_wx, p_wz, RIDGE_WAVELENGTH);
	const double rid = 1.0 - std::abs(n2048); // 脊线族（|n|≈0 处）
	r_ridge = RIDGE_AMP * gsm * rid;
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
	out["terrain_height_version"] = TERRAIN_HEIGHT_VERSION;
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
	ClassDB::bind_method(D_METHOD("set_world_seed", "seed"), &GigantTerrainHeight::set_world_seed);
	ClassDB::bind_method(D_METHOD("get_world_seed"), &GigantTerrainHeight::get_world_seed);
	ClassDB::bind_static_method("GigantTerrainHeight", D_METHOD("get_version"), &GigantTerrainHeight::get_version);
	ClassDB::bind_method(D_METHOD("sample_global", "chunk_x", "chunk_z", "offset"), &GigantTerrainHeight::sample_global);
	ClassDB::bind_method(D_METHOD("sample_world", "wx", "wz"), &GigantTerrainHeight::sample_world);
	ClassDB::bind_method(D_METHOD("sample_world_base", "wx", "wz"), &GigantTerrainHeight::sample_world_base);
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
