#include "gigant_noise.h"

#include "gigant_grid.h"

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>

#include <algorithm>
#include <cmath>

using namespace godot;

// ---- ADR-09 固定常数：变更任何一项都必须递增 NOISE_ALGORITHM_VERSION。----
static constexpr uint64_t SPLITMIX_GOLDEN = 0x9E3779B97F4A7C15ULL;
static constexpr uint64_t SPLITMIX_A = 0xBF58476D1CE4E5B9ULL;
static constexpr uint64_t SPLITMIX_B = 0x94D049BB133111EBULL;
static constexpr uint64_t VERSION_K1 = 0x9E3779B97F4A7C15ULL;
static constexpr uint64_t CELL_K2 = 0x165667B19E3779F9ULL;
static constexpr uint64_t CELL_K3 = 0xD6E8FEB86659FD93ULL;

uint64_t GigantLatticeNoise::splitmix64(uint64_t p_value) {
	p_value += SPLITMIX_GOLDEN;
	p_value = (p_value ^ (p_value >> 30)) * SPLITMIX_A;
	p_value = (p_value ^ (p_value >> 27)) * SPLITMIX_B;
	return p_value ^ (p_value >> 31);
}

uint64_t GigantLatticeNoise::hash_cell(uint64_t p_seed, uint64_t p_version, uint64_t p_cell_x, uint64_t p_cell_z) {
	uint64_t h = splitmix64(p_version + VERSION_K1);
	h = splitmix64(h ^ p_seed);
	h = splitmix64(h ^ (p_cell_x + CELL_K2));
	h = splitmix64(h ^ (p_cell_z * CELL_K3));
	return splitmix64(h);
}

double GigantLatticeNoise::cell_value(uint64_t p_hash) {
	// (hash >> 11) ∈ [0, 2^53)，乘 2^-53 得 [0, 1)（乘 2 的幂，精确且双端一致）。
	const double v = static_cast<double>(p_hash >> 11) * (1.0 / 9007199254740992.0);
	return 2.0 * v - 1.0;
}

double GigantLatticeNoise::quintic_fade(double p_t) {
	return p_t * p_t * p_t * (p_t * (p_t * 6.0 - 15.0) + 10.0);
}

void GigantLatticeNoise::set_world_seed(int64_t p_seed) {
	world_seed = p_seed;
}

int64_t GigantLatticeNoise::get_world_seed() const {
	return world_seed;
}

void GigantLatticeNoise::set_algorithm_version(int64_t p_version) {
	algorithm_version = p_version;
}

int64_t GigantLatticeNoise::get_algorithm_version() const {
	return algorithm_version;
}

float GigantLatticeNoise::lattice_value_2d(int64_t p_cell_x, int64_t p_cell_z) const {
	const uint64_t h = hash_cell(static_cast<uint64_t>(world_seed),
			static_cast<uint64_t>(algorithm_version),
			static_cast<uint64_t>(p_cell_x), static_cast<uint64_t>(p_cell_z));
	return static_cast<float>(cell_value(h));
}

double GigantLatticeNoise::sample_2d_double(int64_t p_cell_x, int64_t p_cell_z,
		double p_frac_x, double p_frac_z) const {
	const double fx = std::clamp(p_frac_x, 0.0, 0.9999999999999999);
	const double fz = std::clamp(p_frac_z, 0.0, 0.9999999999999999);

	const double c00 = cell_value(hash_cell(static_cast<uint64_t>(world_seed),
			static_cast<uint64_t>(algorithm_version),
			static_cast<uint64_t>(p_cell_x), static_cast<uint64_t>(p_cell_z)));
	const double c10 = cell_value(hash_cell(static_cast<uint64_t>(world_seed),
			static_cast<uint64_t>(algorithm_version),
			static_cast<uint64_t>(p_cell_x + 1), static_cast<uint64_t>(p_cell_z)));
	const double c01 = cell_value(hash_cell(static_cast<uint64_t>(world_seed),
			static_cast<uint64_t>(algorithm_version),
			static_cast<uint64_t>(p_cell_x), static_cast<uint64_t>(p_cell_z + 1)));
	const double c11 = cell_value(hash_cell(static_cast<uint64_t>(world_seed),
			static_cast<uint64_t>(algorithm_version),
			static_cast<uint64_t>(p_cell_x + 1), static_cast<uint64_t>(p_cell_z + 1)));

	const double u = quintic_fade(fx);
	const double v = quintic_fade(fz);
	const double a = c00 + (c10 - c00) * u;
	const double b = c01 + (c11 - c01) * u;
	return a + (b - a) * v;
}

float GigantLatticeNoise::sample_2d(int64_t p_cell_x, int64_t p_cell_z,
		float p_frac_x, float p_frac_z) const {
	return static_cast<float>(sample_2d_double(p_cell_x, p_cell_z,
			static_cast<double>(p_frac_x), static_cast<double>(p_frac_z)));
}

float GigantLatticeNoise::sample_global_2d(int64_t p_chunk_x, int64_t p_chunk_z,
		float p_offset_x, float p_offset_z, double p_lattice_scale) const {
	int64_t cell_x = 0;
	int64_t cell_z = 0;
	double frac_x = 0.0;
	double frac_z = 0.0;
	const bool ok = gigant::grid::to_lattice(p_chunk_x, p_chunk_z,
			static_cast<double>(p_offset_x), static_cast<double>(p_offset_z), p_lattice_scale,
			cell_x, cell_z, frac_x, frac_z);
	ERR_FAIL_COND_V_MSG(!ok, 0.0f,
			"GigantLatticeNoise: lattice_scale must be a power of two within [1, 64] meters.");
	// frac 直接以 double 传递，避免经 float 舍入破坏跨表示一致性。
	return static_cast<float>(sample_2d_double(cell_x, cell_z, frac_x, frac_z));
}

void GigantLatticeNoise::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_world_seed", "seed"), &GigantLatticeNoise::set_world_seed);
	ClassDB::bind_method(D_METHOD("get_world_seed"), &GigantLatticeNoise::get_world_seed);
	ClassDB::bind_method(D_METHOD("set_algorithm_version", "version"), &GigantLatticeNoise::set_algorithm_version);
	ClassDB::bind_method(D_METHOD("get_algorithm_version"), &GigantLatticeNoise::get_algorithm_version);
	ClassDB::bind_method(D_METHOD("lattice_value_2d", "cell_x", "cell_z"), &GigantLatticeNoise::lattice_value_2d);
	ClassDB::bind_method(D_METHOD("sample_2d", "cell_x", "cell_z", "frac_x", "frac_z"), &GigantLatticeNoise::sample_2d);
	ClassDB::bind_method(D_METHOD("sample_global_2d", "chunk_x", "chunk_z", "offset_x", "offset_z", "lattice_scale"),
			&GigantLatticeNoise::sample_global_2d);

	ADD_PROPERTY(PropertyInfo(Variant::INT, "world_seed"), "set_world_seed", "get_world_seed");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "algorithm_version"), "set_algorithm_version", "get_algorithm_version");
}
