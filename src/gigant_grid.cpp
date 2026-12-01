#include "gigant_grid.h"

#include <godot_cpp/core/class_db.hpp>

#include <cmath>

using namespace godot;

namespace gigant {
namespace grid {

void normalize(int64_t &r_chunk_x, int64_t &r_chunk_z, double &r_off_x, double &r_off_z) {
	const double size = static_cast<double>(CHUNK_SIZE);
	const int64_t dx = static_cast<int64_t>(std::floor(r_off_x / size));
	const int64_t dz = static_cast<int64_t>(std::floor(r_off_z / size));
	r_chunk_x += dx;
	r_chunk_z += dz;
	r_off_x -= static_cast<double>(dx) * size;
	r_off_z -= static_cast<double>(dz) * size;
}

Vector3 to_local(int64_t p_chunk_x, int64_t p_chunk_z,
		double p_off_x, double p_off_y, double p_off_z,
		int64_t p_origin_chunk_x, int64_t p_origin_chunk_z,
		double p_origin_off_x, double p_origin_off_y, double p_origin_off_z) {
	normalize(p_chunk_x, p_chunk_z, p_off_x, p_off_z);
	normalize(p_origin_chunk_x, p_origin_chunk_z, p_origin_off_x, p_origin_off_z);

	const double size = static_cast<double>(CHUNK_SIZE);
	// 区块差先做 int64 减法再转 double：±2^24 m 内无损（ADR-08 精度合同）。
	const double lx = static_cast<double>(p_chunk_x - p_origin_chunk_x) * size + (p_off_x - p_origin_off_x);
	const double ly = p_off_y - p_origin_off_y;
	const double lz = static_cast<double>(p_chunk_z - p_origin_chunk_z) * size + (p_off_z - p_origin_off_z);
	return Vector3(static_cast<float>(lx), static_cast<float>(ly), static_cast<float>(lz));
}

void to_global(const Vector3 &p_local,
		int64_t p_origin_chunk_x, int64_t p_origin_chunk_z,
		double p_origin_off_x, double p_origin_off_y, double p_origin_off_z,
		int64_t &r_chunk_x, int64_t &r_chunk_z,
		double &r_off_x, double &r_off_y, double &r_off_z) {
	normalize(p_origin_chunk_x, p_origin_chunk_z, p_origin_off_x, p_origin_off_z);

	const double size = static_cast<double>(CHUNK_SIZE);
	const double tx = p_origin_off_x + static_cast<double>(p_local.x);
	const double ty = p_origin_off_y + static_cast<double>(p_local.y);
	const double tz = p_origin_off_z + static_cast<double>(p_local.z);
	const int64_t dx = static_cast<int64_t>(std::floor(tx / size));
	const int64_t dz = static_cast<int64_t>(std::floor(tz / size));
	r_chunk_x = p_origin_chunk_x + dx;
	r_chunk_z = p_origin_chunk_z + dz;
	r_off_x = tx - static_cast<double>(dx) * size;
	r_off_z = tz - static_cast<double>(dz) * size;
	r_off_y = ty;
}

bool to_lattice(int64_t p_chunk_x, int64_t p_chunk_z,
		double p_off_x, double p_off_z, double p_lattice_scale,
		int64_t &r_cell_x, int64_t &r_cell_z, double &r_frac_x, double &r_frac_z) {
	if (!(p_lattice_scale >= 1.0 && p_lattice_scale <= 64.0)) {
		return false;
	}
	const double cells_per_chunk = 64.0 / p_lattice_scale;
	if (cells_per_chunk != std::floor(cells_per_chunk) || cells_per_chunk < 1.0) {
		return false;
	}
	const int64_t cells = static_cast<int64_t>(cells_per_chunk);
	if ((cells & (cells - 1)) != 0) {
		return false;
	}

	normalize(p_chunk_x, p_chunk_z, p_off_x, p_off_z);

	const int64_t fx_cell = static_cast<int64_t>(std::floor(p_off_x / p_lattice_scale));
	const int64_t fz_cell = static_cast<int64_t>(std::floor(p_off_z / p_lattice_scale));
	r_cell_x = p_chunk_x * cells + fx_cell;
	r_cell_z = p_chunk_z * cells + fz_cell;
	r_frac_x = (p_off_x - static_cast<double>(fx_cell) * p_lattice_scale) / p_lattice_scale;
	r_frac_z = (p_off_z - static_cast<double>(fz_cell) * p_lattice_scale) / p_lattice_scale;
	return true;
}

} // namespace grid
} // namespace gigant

int64_t GigantWorldGrid::get_chunk_size() {
	return CHUNK_SIZE;
}

Dictionary GigantWorldGrid::normalize_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) {
	double off_x = static_cast<double>(p_offset.x);
	double off_z = static_cast<double>(p_offset.z);
	gigant::grid::normalize(p_chunk_x, p_chunk_z, off_x, off_z);

	Dictionary out;
	out["chunk_x"] = p_chunk_x;
	out["chunk_z"] = p_chunk_z;
	out["offset"] = Vector3(static_cast<float>(off_x), p_offset.y, static_cast<float>(off_z));
	return out;
}

Vector3 GigantWorldGrid::global_to_local(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset,
		int64_t p_origin_chunk_x, int64_t p_origin_chunk_z, const Vector3 &p_origin_offset) {
	return gigant::grid::to_local(p_chunk_x, p_chunk_z,
			static_cast<double>(p_offset.x), static_cast<double>(p_offset.y), static_cast<double>(p_offset.z),
			p_origin_chunk_x, p_origin_chunk_z,
			static_cast<double>(p_origin_offset.x), static_cast<double>(p_origin_offset.y),
			static_cast<double>(p_origin_offset.z));
}

Dictionary GigantWorldGrid::local_to_global(const Vector3 &p_local,
		int64_t p_origin_chunk_x, int64_t p_origin_chunk_z, const Vector3 &p_origin_offset) {
	int64_t chunk_x = 0;
	int64_t chunk_z = 0;
	double off_x = 0.0;
	double off_y = 0.0;
	double off_z = 0.0;
	gigant::grid::to_global(p_local, p_origin_chunk_x, p_origin_chunk_z,
			static_cast<double>(p_origin_offset.x), static_cast<double>(p_origin_offset.y),
			static_cast<double>(p_origin_offset.z),
			chunk_x, chunk_z, off_x, off_y, off_z);

	Dictionary out;
	out["chunk_x"] = chunk_x;
	out["chunk_z"] = chunk_z;
	out["offset"] = Vector3(static_cast<float>(off_x), static_cast<float>(off_y), static_cast<float>(off_z));
	return out;
}

Dictionary GigantWorldGrid::global_to_lattice(int64_t p_chunk_x, int64_t p_chunk_z,
		float p_offset_x, float p_offset_z, double p_lattice_scale) {
	int64_t cell_x = 0;
	int64_t cell_z = 0;
	double frac_x = 0.0;
	double frac_z = 0.0;
	if (!gigant::grid::to_lattice(p_chunk_x, p_chunk_z,
				static_cast<double>(p_offset_x), static_cast<double>(p_offset_z), p_lattice_scale,
				cell_x, cell_z, frac_x, frac_z)) {
		return Dictionary();
	}

	Dictionary out;
	out["cell_x"] = cell_x;
	out["cell_z"] = cell_z;
	out["frac_x"] = static_cast<float>(frac_x);
	out["frac_z"] = static_cast<float>(frac_z);
	return out;
}

void GigantWorldGrid::_bind_methods() {
	ClassDB::bind_static_method("GigantWorldGrid", D_METHOD("get_chunk_size"), &GigantWorldGrid::get_chunk_size);
	ClassDB::bind_static_method("GigantWorldGrid", D_METHOD("normalize_global", "chunk_x", "chunk_z", "offset"),
			&GigantWorldGrid::normalize_global);
	ClassDB::bind_static_method("GigantWorldGrid",
			D_METHOD("global_to_local", "chunk_x", "chunk_z", "offset",
					"origin_chunk_x", "origin_chunk_z", "origin_offset"),
			&GigantWorldGrid::global_to_local);
	ClassDB::bind_static_method("GigantWorldGrid",
			D_METHOD("local_to_global", "local", "origin_chunk_x", "origin_chunk_z", "origin_offset"),
			&GigantWorldGrid::local_to_global);
	ClassDB::bind_static_method("GigantWorldGrid",
			D_METHOD("global_to_lattice", "chunk_x", "chunk_z", "offset_x", "offset_z", "lattice_scale"),
			&GigantWorldGrid::global_to_lattice);
}
