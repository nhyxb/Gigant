#include "gigant_terrain.h"

#include <godot_cpp/variant/packed_vector4_array.hpp>

#include "gigant_giant.h"
#include "gigant_grid.h"

#include <godot_cpp/classes/array_mesh.hpp>
#include <godot_cpp/classes/geometry_instance3d.hpp>
#include <godot_cpp/classes/mesh.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/core/memory.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/vector2.hpp>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>

using namespace godot;

namespace {
constexpr int REGIONAL_PIXELS = 512;
constexpr int REGIONAL_STEP_M = 512;
constexpr int REGIONAL_SIZE_M = REGIONAL_PIXELS * REGIONAL_STEP_M;
constexpr int64_t TEX_N = GigantTerrain::CELLS_PER_SIDE + 1; ///< 129

String _i(int64_t p_v) {
	return String::num_int64(p_v);
}
} // namespace

GigantTerrain::GigantTerrain() {
}

GigantTerrain::~GigantTerrain() {
	// 层级节点由场景树持有（add_child），此处无需手工释放。
}

int64_t GigantTerrain::_floor_div(int64_t p_a, int64_t p_b) {
	int64_t q = p_a / p_b;
	int64_t r = p_a % p_b;
	if (r != 0 && ((r < 0) != (p_b < 0))) {
		q -= 1;
	}
	return q;
}

int64_t GigantTerrain::_euclid_mod(int64_t p_a, int64_t p_b) {
	// 欧几里得模：结果恒 ∈ [0, p_b)（对负世界格点正确）。
	int64_t r = p_a % p_b;
	if (r < 0) {
		r += p_b;
	}
	return r;
}

int64_t GigantTerrain::slot_index(int64_t p_world_cell) {
	return _euclid_mod(p_world_cell, TEX_N);
}

double GigantTerrain::_skirt_depth_for_spacing(int64_t p_spacing) {
	return std::clamp(4.0 * p_spacing + 8.0, 12.0, 1350.0);
}

double GigantTerrain::_coverage_radius() const {
	return level_count > 0 ? (CELLS_PER_SIDE / 2 - 2) * double(_spacing(level_count - 1)) : 0.0;
}

double GigantTerrain::update_horizon(double p_requested_radius_m, bool p_keep_ground_detail) {
	if (!initialized || !std::isfinite(p_requested_radius_m)) {
		return _coverage_radius();
	}
	const double radius = _coverage_radius();
	if (base_level > 0 && (p_keep_ground_detail || p_requested_radius_m < radius * 0.39)) {
		_shift_base_level(-1);
	} else if (!p_keep_ground_detail && p_requested_radius_m > radius * 0.84 && base_level < 16) {
		_shift_base_level(1);
	}
	// One additional mask per frame when the city changes representation.
	// Refresh the central, most visible level first.
	for (int64_t l = 0; regional_dirty && l < level_count; ++l) {
		if (regional_dirty & (1 << l)) {
			_full_regen_surface_level(l);
			break;
		}
	}
	if (base_level > 0) {
		_update_regional_atlas();
	}
	return _coverage_radius();
}

void GigantTerrain::_shift_base_level(int64_t p_direction) {
	// The logical overlap uses the same world-cell addressing. Rebind these
	// textures to the appropriate meshes and recycle just the outgoing pair.
	const auto rotate = [p_direction](auto &v) {
		std::rotate(v.begin(), p_direction > 0 ? v.begin() + 1 : v.end() - 1, v.end());
	};
	rotate(tile);
	rotate(images);
	rotate(textures);
	rotate(relief_tile);
	rotate(relief_textures);
	rotate(surface_tile);
	rotate(surface_images);
	rotate(surface_textures);
	rotate(surface_dirty);
	const uint16_t all = (1 << level_count) - 1;
	regional_dirty = p_direction > 0 ? regional_dirty >> 1 : (regional_dirty << 1) & all;
	base_level += p_direction;
	const int64_t incoming = p_direction > 0 ? level_count - 1 : 0;
	_full_regen_level(incoming);
	_full_regen_surface_level(incoming);
	const float scale = float(int64_t(1) << base_level);
	for (int64_t l = 0; l < level_count; ++l) {
		const int64_t mesh_spacing = int64_t(1) << l;
		const float extent = float(CELLS_PER_SIDE / 2 * mesh_spacing);
		nodes[l]->set_scale(Vector3(scale, 1, scale));
		nodes[l]->set_custom_aabb(_level_bounds(l, extent));
		_bind_level_textures(l);
		materials[l]->set_shader_parameter("u_skirt_scale",
				_skirt_depth(l) / _skirt_depth_for_spacing(mesh_spacing));
		_update_node_position(l);
		_update_wrap_uniform(l);
	}
	++horizon_level_changes;
}

AABB GigantTerrain::_level_bounds(int64_t p_level, float p_extent) const {
	static const double deepest_seat = std::ceil(gigant::contact_depth(
			GigantGiantSimulation::profile_for(GigantGiantSimulation::MAX_TIER).height, true));
	const double damage_depth = world_core.is_valid() ? deepest_seat : 0.0;
	const float bottom = -120.0f - float(_skirt_depth(p_level) + damage_depth);
	return AABB(Vector3(-p_extent, bottom, -p_extent), Vector3(2.0f * p_extent, 360.0f - bottom, 2.0f * p_extent));
}

int64_t GigantTerrain::_start_cell_x(int64_t p_level) const {
	// 窗口起点世界格点 = floor(C / s) − 64（s 为 2 的幂：除法为精确指数缩放）。
	return (int64_t)std::floor(cam_gx / (double)_spacing(p_level)) - 64;
}

int64_t GigantTerrain::_start_cell_z(int64_t p_level) const {
	return (int64_t)std::floor(cam_gz / (double)_spacing(p_level)) - 64;
}

Vector3 GigantTerrain::_window_center_local(int64_t p_level) const {
	// 窗口中心 = (S + 64)·s（全局米）→ Godot 局部 = 全局 − origin_global。
	const int64_t s = _spacing(p_level);
	const int64_t start_x = _start_cell_x(p_level);
	const int64_t start_z = _start_cell_z(p_level);
	const double gx = (double)((start_x + 64) * s);
	const double gz = (double)((start_z + 64) * s);
	const double ogx = (double)origin_chunk_x * CHUNK_M + origin_off_x;
	const double ogz = (double)origin_chunk_z * CHUNK_M + origin_off_z;
	return Vector3((float)(gx - ogx), 0.0f, (float)(gz - ogz));
}

void GigantTerrain::_update_node_position(int64_t p_level) {
	ERR_FAIL_COND(p_level < 0 || p_level >= level_count);
	nodes[(size_t)p_level]->set_position(_window_center_local(p_level));
	constexpr int64_t macro_period = 4194304;
	const int64_t spacing = _spacing(p_level);
	materials[p_level]->set_shader_parameter("u_macro_center", Vector2(
			_euclid_mod((_start_cell_x(p_level) + 64) * spacing, macro_period),
			_euclid_mod((_start_cell_z(p_level) + 64) * spacing, macro_period)));
}

void GigantTerrain::_update_wrap_uniform(int64_t p_level) {
	// u_wrap = S mod 129（整数 ∈ [0,128]，fp16 精确；着色器端 mod(k+u_wrap,129)）。
	const int64_t wrap_x = slot_index(_start_cell_x(p_level));
	const int64_t wrap_z = slot_index(_start_cell_z(p_level));
	if (materials[(size_t)p_level].is_valid()) {
		materials[(size_t)p_level]->set_shader_parameter("u_wrap",
				Vector2((float)(double)wrap_x, (float)(double)wrap_z));
		if (p_level + 1 < level_count) {
			materials[p_level]->set_shader_parameter("u_coarser_wrap", Vector2(
					slot_index(_start_cell_x(p_level + 1)), slot_index(_start_cell_z(p_level + 1))));
			materials[p_level]->set_shader_parameter("u_coarser_bias", Vector2(
					_euclid_mod(_start_cell_x(p_level) + 64, 2) * 0.5,
					_euclid_mod(_start_cell_z(p_level) + 64, 2) * 0.5));
		}
		if (p_level > 0) {
			// The child snaps at half the parent's spacing. Move the inner
			// boundary to the child's center while the outer boundary stays put.
			const int64_t child_x = _start_cell_x(p_level - 1) + CELLS_PER_SIDE / 2;
			const int64_t child_z = _start_cell_z(p_level - 1) + CELLS_PER_SIDE / 2;
			const float half_mesh_spacing = float(int64_t(1) << (p_level - 1));
			materials[p_level]->set_shader_parameter("u_inner_shift",
					Vector2(_euclid_mod(child_x, 2) * half_mesh_spacing,
							_euclid_mod(child_z, 2) * half_mesh_spacing));
			materials[p_level]->set_shader_parameter("u_finer_wrap",
					Vector2(slot_index(child_x - CELLS_PER_SIDE / 2), slot_index(child_z - CELLS_PER_SIDE / 2)));
		}
	}
}

void GigantTerrain::_bind_level_textures(int64_t p_level) {
	auto &material = materials[p_level];
	material->set_shader_parameter("u_height", textures[p_level]);
	material->set_shader_parameter("u_surface_mask", surface_textures[p_level]);
	material->set_shader_parameter("u_relief", relief_textures[p_level]);
	material->set_shader_parameter("u_spacing", double(_spacing(p_level)));
	if (p_level + 1 < level_count) {
		material->set_shader_parameter("u_coarser_surface", surface_textures[p_level + 1]);
	}
	if (p_level > 0) {
		material->set_shader_parameter("u_finer_height", textures[p_level - 1]);
		material->set_shader_parameter("u_finer_relief", relief_textures[p_level - 1]);
	}
	_update_relief_uniforms(p_level);
}

void GigantTerrain::_update_relief_uniforms(int64_t p_level) {
	const Ref<ShaderMaterial> &material = materials[(size_t)p_level];
	if (material.is_null()) {
		return;
	}
	material->set_shader_parameter("u_relief_scale", relief_scale);
	// The focus is a world position; the shader compares it with local scene positions.
	const double ogx = (double)origin_chunk_x * CHUNK_M + origin_off_x;
	const double ogz = (double)origin_chunk_z * CHUNK_M + origin_off_z;
	material->set_shader_parameter("u_relief_focus",
			Vector2((float)(relief_focus_x - ogx), (float)(relief_focus_z - ogz)));
	material->set_shader_parameter("u_relief_range", Vector2((float)relief_inner_m, (float)relief_outer_m));
}

void GigantTerrain::set_relief_scale(double p_scale) {
	if (!initialized || !std::isfinite(p_scale) || p_scale == relief_scale) {
		return;
	}
	relief_scale = std::clamp(p_scale, 0.0, 1.0);
	for (int64_t l = 0; l < level_count; ++l) {
		materials[(size_t)l]->set_shader_parameter("u_relief_scale", relief_scale);
	}
}

void GigantTerrain::set_horizon_far(double p_distance) {
	if (std::abs(horizon_far - p_distance) < 0.05) {
		return;
	}
	horizon_far = p_distance;
	for (const auto &material : materials) {
		material->set_shader_parameter("u_horizon_far", horizon_far);
	}
}

void GigantTerrain::set_macro_blend(double p_blend) {
	const double blend = std::clamp(p_blend, 0.0, 1.0);
	if (blend == macro_blend) {
		return;
	}
	macro_blend = blend;
	for (const auto &material : materials) {
		material->set_shader_parameter("u_macro_blend", macro_blend);
	}
}

void GigantTerrain::set_giant_shadow(const Ref<Texture2D> &p_mask, const Vector3 &p_center,
		const Vector3 &p_u, const Vector3 &p_v, double p_strength) {
	if (p_strength <= 0.0 && !shadow_active) {
		return;
	}
	shadow_active = p_strength > 0.0;
	for (const auto &material : materials) {
		if (shadow_active) {
			material->set_shader_parameter("u_giant_shadow", p_mask);
			material->set_shader_parameter("u_shadow_center", p_center);
			material->set_shader_parameter("u_shadow_u", p_u);
			material->set_shader_parameter("u_shadow_v", p_v);
		}
		material->set_shader_parameter("u_shadow_strength", p_strength);
	}
}

void GigantTerrain::set_relief_focus(double p_wx, double p_wz, double p_inner_m, double p_outer_m) {
	if (!initialized || !std::isfinite(p_wx) || !std::isfinite(p_wz)) {
		return;
	}
	relief_focus_valid = true;
	relief_focus_x = p_wx;
	relief_focus_z = p_wz;
	relief_inner_m = std::max(0.0, p_inner_m);
	relief_outer_m = std::max(relief_inner_m + 1.0, p_outer_m);
	for (int64_t l = 0; l < level_count; ++l) {
		_update_relief_uniforms(l);
	}
}

void GigantTerrain::_publish_relief_tile(int64_t p_level) {
	std::vector<float> &data = relief_tile[(size_t)p_level];
	PackedByteArray bytes;
	bytes.resize((int64_t)(data.size()) * 4);
	std::memcpy(bytes.ptrw(), data.data(), data.size() * sizeof(float));
	Ref<Image> img = Image::create_from_data((int32_t)TEX_N, (int32_t)TEX_N, false, Image::FORMAT_RF, bytes);
	if (relief_textures[(size_t)p_level].is_null()) {
		relief_textures[(size_t)p_level] = ImageTexture::create_from_image(img);
	} else {
		relief_textures[(size_t)p_level]->update(img);
	}
	if (materials[(size_t)p_level].is_valid()) {
		materials[(size_t)p_level]->set_shader_parameter("u_relief", relief_textures[(size_t)p_level]);
	}
}

float GigantTerrain::_texel(int64_t p_level, int64_t p_wx_cell, int64_t p_wz_cell, bool p_relief) const {
	const std::vector<float> &source = p_relief ? relief_tile[(size_t)p_level] : tile[(size_t)p_level];
	return source[(size_t)(slot_index(p_wz_cell) * TEX_N + slot_index(p_wx_cell))];
}

Vector2 GigantTerrain::_vertex_shift(int64_t p_level, int64_t p_ix, int64_t p_iz) const {
	// Coarse rings move the four cells next to their inner seam onto the finer grid.
	if (p_level <= 0) {
		return Vector2();
	}
	const int64_t child_x = _start_cell_x(p_level - 1) + CELLS_PER_SIDE / 2;
	const int64_t child_z = _start_cell_z(p_level - 1) + CELLS_PER_SIDE / 2;
	const int64_t edge = std::max(std::llabs(p_ix - CELLS_PER_SIDE / 2), std::llabs(p_iz - CELLS_PER_SIDE / 2));
	const double weight = std::clamp((36.0 - (double)edge) / 4.0, 0.0, 1.0);
	// u_inner_shift is half a mesh cell per unit of parity, i.e. half an index cell.
	return Vector2(0.5 * (double)(_euclid_mod(child_x, 2)) * weight,
			0.5 * (double)(_euclid_mod(child_z, 2)) * weight);
}

double GigantTerrain::_vertex_height(int64_t p_level, int64_t p_ix, int64_t p_iz, bool p_relief) const {
	const int64_t wx = _start_cell_x(p_level) + p_ix;
	const int64_t wz = _start_cell_z(p_level) + p_iz;
	const int64_t edge = std::max(std::llabs(p_ix - CELLS_PER_SIDE / 2), std::llabs(p_iz - CELLS_PER_SIDE / 2));
	if (p_level > 0 && edge == 32) {
		// The inner boundary reads the finer level at even fine indices.
		return _texel(p_level - 1, _start_cell_x(p_level - 1) + 2 * (p_ix - 32),
				_start_cell_z(p_level - 1) + 2 * (p_iz - 32), p_relief);
	}
	const float own = _texel(p_level, wx, wz, p_relief);
	if (p_level + 1 < level_count && edge == CELLS_PER_SIDE / 2) {
		// Odd vertices on the outer edge lie between two coarser samples.
		const int64_t odd_x = _euclid_mod(p_ix, 2);
		const int64_t odd_z = _euclid_mod(p_iz, 2);
		if (odd_x + odd_z > 0) {
			return 0.5 * (_texel(p_level, wx - odd_x, wz - odd_z, p_relief) + _texel(p_level, wx + odd_x, wz + odd_z, p_relief));
		}
		return own;
	}
	const Vector2 fraction = _vertex_shift(p_level, p_ix, p_iz);
	if (fraction.x + fraction.y > 0.0) {
		const double major = std::max(fraction.x, fraction.y);
		const double minor = std::min(fraction.x, fraction.y);
		const bool along_x = fraction.x >= fraction.y;
		return own * (1.0 - major) + _texel(p_level, wx + (along_x ? 1 : 0), wz + (along_x ? 0 : 1), p_relief) * (major - minor) +
				_texel(p_level, wx + 1, wz + 1, p_relief) * minor;
	}
	return own;
}

// The finest level covers its whole window; each coarser ring draws only the part
// of its window outside the hole that the finer level fills. The finer window is
// offset by half a cell whenever its centre index is odd.
bool GigantTerrain::_window_draws(double p_kx, double p_kz, int64_t p_level, int64_t p_child_x, int64_t p_child_z) const {
	if (p_kx < 0.0 || p_kx > (double)(TEX_N - 1) || p_kz < 0.0 || p_kz > (double)(TEX_N - 1)) {
		return false; // Outside this level's window; a coarser ring draws it.
	}
	if (p_level == 0) {
		return true;
	}
	const double lo_x = 32.0 + 0.5 * (double)_euclid_mod(p_child_x, 2);
	const double lo_z = 32.0 + 0.5 * (double)_euclid_mod(p_child_z, 2);
	// Inside the hole a finer level draws it. That level is visited first.
	return !(p_kx > lo_x && p_kx < lo_x + 64.0 && p_kz > lo_z && p_kz < lo_z + 64.0);
}

int64_t GigantTerrain::surface_spacing(double p_wx, double p_wz) const {
	ERR_FAIL_COND_V(!initialized, 1);
	for (int64_t l = 0; l < level_count; ++l) {
		const int64_t s = _spacing(l);
		const int64_t child_x = l > 0 ? _start_cell_x(l - 1) + CELLS_PER_SIDE / 2 : 0;
		const int64_t child_z = l > 0 ? _start_cell_z(l - 1) + CELLS_PER_SIDE / 2 : 0;
		const double kx = p_wx / (double)s - (double)_start_cell_x(l);
		const double kz = p_wz / (double)s - (double)_start_cell_z(l);
		// The finer window is offset by half a cell whenever its centre index is odd.
		if (!_window_draws(kx, kz, l, child_x, child_z)) {
			continue;
		}
		return s;
	}
	return _spacing(level_count - 1);
}

GigantTerrain::SurfaceWindow GigantTerrain::surface_window(int64_t p_level) const {
	const int64_t spacing = _spacing(p_level);
	return {_start_cell_x(p_level) * spacing, _start_cell_z(p_level) * spacing, spacing};
}

void GigantTerrain::set_footprint_surface(const Ref<ImageTexture> &p_shapes, const Ref<ImageTexture> &p_bins) {
	const PackedVector2Array sole = GigantWorldCore::get_contact_outline(gigant::LEFT_FOOT);
	const PackedVector2Array seat = GigantWorldCore::get_contact_outline(gigant::SIT_DOWN);
	for (int64_t level = 0; level < level_count; ++level) {
		const Ref<ShaderMaterial> &material = materials[size_t(level)];
		material->set_shader_parameter("u_footprint_shapes", p_shapes);
		material->set_shader_parameter("u_footprint_bins", p_bins);
		material->set_shader_parameter("u_footprint_level", level);
		material->set_shader_parameter("u_sole", sole);
		material->set_shader_parameter("u_seat", seat);
		material->set_shader_parameter("u_footprint_enabled", false);
	}
}

void GigantTerrain::enable_footprint_surface(bool p_enabled) {
	for (const Ref<ShaderMaterial> &material : materials) {
		material->set_shader_parameter("u_footprint_enabled", p_enabled);
	}
}

double GigantTerrain::surface_height(double p_wx, double p_wz) const {
	ERR_FAIL_COND_V(!initialized || !std::isfinite(p_wx) || !std::isfinite(p_wz), 0.0);
	const Vector2 point(p_wx, p_wz);
	for (int64_t l = 0; l < level_count; ++l) {
		const int64_t s = _spacing(l);
		const int64_t child_x = l > 0 ? _start_cell_x(l - 1) + CELLS_PER_SIDE / 2 : 0;
		const int64_t child_z = l > 0 ? _start_cell_z(l - 1) + CELLS_PER_SIDE / 2 : 0;
		const double kx = p_wx / (double)s - (double)_start_cell_x(l);
		const double kz = p_wz / (double)s - (double)_start_cell_z(l);
		if (!_window_draws(kx, kz, l, child_x, child_z)) {
			continue;
		}
		const int64_t ix = std::clamp(int64_t(std::floor(kx)), int64_t(0), TEX_N - 2);
		const int64_t iz = std::clamp(int64_t(std::floor(kz)), int64_t(0), TEX_N - 2);
		const int64_t sx = _start_cell_x(l);
		const int64_t sz = _start_cell_z(l);
		// Corner positions follow the same lateral seam shift as the mesh vertices.
		const auto corner = [&](int64_t cx, int64_t cz) {
			const Vector2 shift = _vertex_shift(l, cx, cz);
			return Vector2((double)(sx + cx) * (double)s + (double)shift.x * (double)s,
					(double)(sz + cz) * (double)s + (double)shift.y * (double)s);
		};
		const Vector2 p00 = corner(ix, iz), p10 = corner(ix + 1, iz), p01 = corner(ix, iz + 1), p11 = corner(ix + 1, iz + 1);
		double h00 = _vertex_height(l, ix, iz), h10 = _vertex_height(l, ix + 1, iz);
		double h01 = _vertex_height(l, ix, iz + 1), h11 = _vertex_height(l, ix + 1, iz + 1);
		if (relief_scale < 1.0 && relief_focus_valid) {
			// Same fade as the shader: full relief near the focus, attenuated far away.
			const auto fade = [&](const Vector2 &at, double &r_height, double relief) {
				const double from_focus = std::hypot((double)at.x - relief_focus_x, (double)at.y - relief_focus_z);
				const double span = relief_outer_m - relief_inner_m;
				const double t = span > 0.0 ? std::clamp((from_focus - relief_inner_m) / span, 0.0, 1.0) : 1.0;
				r_height -= relief * (1.0 - relief_scale * (1.0 - 0.74 * macro_blend)) * t * t * (3.0 - 2.0 * t);
			};
			fade(p00, h00, _vertex_height(l, ix, iz, true));
			fade(p10, h10, _vertex_height(l, ix + 1, iz, true));
			fade(p01, h01, _vertex_height(l, ix, iz + 1, true));
			fade(p11, h11, _vertex_height(l, ix + 1, iz + 1, true));
		}
		// The mesh splits each cell along the (0,0)-(1,1) diagonal.
		const auto inside = [](const Vector2 &a, const Vector2 &b, const Vector2 &c, const Vector2 &p, double &r_wa, double &r_wb) {
			const Vector2 v0 = b - a, v1 = c - a, v2 = p - a;
			const double den = v0.x * v1.y - v1.x * v0.y;
			r_wa = 1.0, r_wb = 0.0;
			if (std::abs(den) < 1e-12) {
				return false;
			}
			r_wb = (v2.x * v1.y - v1.x * v2.y) / den;
			const double wc = (v0.x * v2.y - v2.x * v0.y) / den;
			r_wa = 1.0 - r_wb - wc;
			return r_wa >= -1e-9 && r_wb >= -1e-9 && wc >= -1e-9;
		};
		double wa = 0.0, wb = 0.0;
		if (inside(p00, p10, p11, point, wa, wb)) {
			return wa * h00 + wb * h10 + (1.0 - wa - wb) * h11;
		}
		inside(p00, p11, p01, point, wa, wb);
		return wa * h00 + wb * h11 + (1.0 - wa - wb) * h01;
	}
	return (double)_sample_height(int64_t(std::floor(p_wx)), int64_t(std::floor(p_wz)), 1);
}

void GigantTerrain::_publish_tile(int64_t p_level) {
	std::vector<float> &data = tile[(size_t)p_level];
	PackedByteArray bytes;
	bytes.resize((int64_t)(data.size()) * 4);
	std::memcpy(bytes.ptrw(), data.data(), data.size() * sizeof(float));
	Ref<Image> img = Image::create_from_data((int32_t)TEX_N, (int32_t)TEX_N, false, Image::FORMAT_RF, bytes);
	images[(size_t)p_level] = img;
	if (textures[(size_t)p_level].is_null()) {
		textures[(size_t)p_level] = ImageTexture::create_from_image(img);
	} else {
		textures[(size_t)p_level]->update(img);
	}
	if (materials[(size_t)p_level].is_valid()) {
		materials[(size_t)p_level]->set_shader_parameter("u_height", textures[(size_t)p_level]);
	}
	_publish_relief_tile(p_level);
}

void GigantTerrain::_publish_surface_tile(int64_t p_level) {
	std::vector<uint8_t> &sdata = surface_tile[(size_t)p_level];
	PackedByteArray bytes;
	bytes.resize((int64_t)sdata.size());
	std::memcpy(bytes.ptrw(), sdata.data(), sdata.size());
	Ref<Image> img = Image::create_from_data((int32_t)TEX_N, (int32_t)TEX_N, false, Image::FORMAT_RGBA8, bytes);
	surface_images[(size_t)p_level] = img;
	if (surface_textures[(size_t)p_level].is_null()) {
		surface_textures[(size_t)p_level] = ImageTexture::create_from_image(img);
	} else {
		surface_textures[(size_t)p_level]->update(img);
	}
	if (materials[(size_t)p_level].is_valid()) {
		materials[(size_t)p_level]->set_shader_parameter("u_surface_mask", surface_textures[(size_t)p_level]);
	}
	surface_dirty[(size_t)p_level] = false;
}

void GigantTerrain::_eval_surface_cell(int64_t p_level, int64_t p_wx_cell, int64_t p_wz_cell, uint8_t *r_rgba) const {
	const int64_t s = _spacing(p_level);
	const int64_t world_x = p_wx_cell * s;
	const int64_t world_z = p_wz_cell * s;

	float river_w = 0.0f;
	float road_w = 0.0f;
	float urban_w = 0.0f;
	const auto river_at = [&](double x, double z) {
		return height.is_valid() ? std::clamp(-height->sample_world_river(x, z) / 2.5f, 0.0f, 1.0f) : 0.0f;
	};
	const auto streamed_at = [&](int64_t x, int64_t z) {
		const int64_t cx = _floor_div(x, CHUNK_M);
		const int64_t cz = _floor_div(z, CHUNK_M);
		const auto it = surface_chunks.find(SurfaceChunkKey{ cx, cz });
		if (it == surface_chunks.end()) {
			return Vector2();
		}
		const int64_t ix = (x - cx * CHUNK_M) / 4;
		const int64_t iz = (z - cz * CHUNK_M) / 4;
		return Vector2(it->second.road[iz * 16 + ix], it->second.urban_weight);
	};

	if (s < 8) {
		river_w = river_at(world_x, world_z);
		if (!surface_chunks.empty()) {
			const int64_t x = 4 * _floor_div(world_x - 2, 4) + 2;
			const int64_t z = 4 * _floor_div(world_z - 2, 4) + 2;
			const double tx = (world_x - x) * 0.25;
			const double tz = (world_z - z) * 0.25;
			const Vector2 weights = streamed_at(x, z).lerp(streamed_at(x + 4, z), tx).lerp(
					streamed_at(x, z + 4).lerp(streamed_at(x + 4, z + 4), tx), tz);
			road_w = weights.x;
			urban_w = weights.y;
		}
	} else {
		// Integrate coverage over the texel rather than testing the lattice centre.
		// Subpixel local details are omitted once their reference layer has faded.
		if (s <= 512) {
			for (int iz : {-1, 1}) {
				for (int ix : {-1, 1}) {
					river_w += river_at(world_x + s * ix * 0.28125, world_z + s * iz * 0.28125);
				}
			}
			river_w *= 0.25f * std::clamp((768.0f - s) / 640.0f, 0.0f, 1.0f);
		}
		if (s <= 32 && !surface_chunks.empty()) {
			const int64_t step = std::max(int64_t(4), s / 4);
			for (int64_t z = world_z - s / 2 + step / 2; z < world_z + s / 2; z += step) {
				for (int64_t x = world_x - s / 2 + step / 2; x < world_x + s / 2; x += step) {
					const Vector2 weights = streamed_at(x, z);
					road_w += weights.x;
					urban_w += weights.y;
				}
			}
			const float inv_samples = float(step * step) / float(s * s);
			road_w *= inv_samples;
			urban_w *= inv_samples;
		}
	}
	if (regional_surface && (regional_enabled || s >= 32)) {
		const auto [road, urban] = regional_surface->sample(world_x, world_z, s);
		road_w = std::max(road_w, float(road));
		urban_w = std::max(urban_w, float(urban));
	}

	const auto to_u8 = [](float p_v) -> uint8_t {
		if (p_v <= 0.0f) {
			return 0;
		}
		if (p_v >= 1.0f) {
			return 255;
		}
		return (uint8_t)std::lround(p_v * 255.0f);
	};
	r_rgba[0] = to_u8(road_w);
	r_rgba[1] = to_u8(urban_w);
	r_rgba[2] = to_u8(river_w);
	// Keep coverage linear so filtering across texels and rings preserves the mask.
	r_rgba[3] = world_core.is_valid() ? to_u8(world_core->deltas().footprint_coverage(world_x, world_z, double(s))) : 0;
}

void GigantTerrain::_full_regen_surface_level(int64_t p_level) {
	const int64_t start_x = _start_cell_x(p_level);
	const int64_t start_z = _start_cell_z(p_level);
	std::vector<uint8_t> &sdata = surface_tile[(size_t)p_level];
	for (int64_t cz = 0; cz < TEX_N; cz++) {
		const int64_t wz = start_z + cz;
		const int64_t sz = slot_index(wz);
		for (int64_t cx = 0; cx < TEX_N; cx++) {
			const int64_t wx = start_x + cx;
			const int64_t sx = slot_index(wx);
			_eval_surface_cell(p_level, wx, wz, &sdata[(size_t)((sz * TEX_N + sx) * 4)]);
		}
	}
	_publish_surface_tile(p_level);
	regional_dirty &= ~(1 << p_level);
}

void GigantTerrain::_stamp_chunk_to_surface_tiles(int64_t p_chunk_x, int64_t p_chunk_z) {
	const int64_t min_wx = p_chunk_x * CHUNK_M - 4;
	const int64_t max_wx = p_chunk_x * CHUNK_M + CHUNK_M + 4;
	const int64_t min_wz = p_chunk_z * CHUNK_M - 4;
	const int64_t max_wz = p_chunk_z * CHUNK_M + CHUNK_M + 4;
	for (int64_t l = 0; l < level_count; l++) {
		const int64_t s = _spacing(l);
		if (s > 32) {
			continue;
		}
		const int64_t start_x = _start_cell_x(l);
		const int64_t start_z = _start_cell_z(l);
		const int64_t lo_x = std::max(start_x, _floor_div(min_wx - s / 2, s));
		const int64_t hi_x = std::min(start_x + 128, _floor_div(max_wx + s / 2, s));
		const int64_t lo_z = std::max(start_z, _floor_div(min_wz - s / 2, s));
		const int64_t hi_z = std::min(start_z + 128, _floor_div(max_wz + s / 2, s));
		if (lo_x > hi_x || lo_z > hi_z) {
			continue;
		}
		std::vector<uint8_t> &sdata = surface_tile[(size_t)l];
		for (int64_t wz = lo_z; wz <= hi_z; wz++) {
			const int64_t sz = slot_index(wz);
			for (int64_t wx = lo_x; wx <= hi_x; wx++) {
				const int64_t sx = slot_index(wx);
				_eval_surface_cell(l, wx, wz, &sdata[(size_t)((sz * TEX_N + sx) * 4)]);
			}
		}
		surface_dirty[(size_t)l] = true;
	}
}

void GigantTerrain::_full_regen_level(int64_t p_level) {
	// 全量重算该级窗口（初始烘焙 / reset / 瞬移退化路径）。
	const int64_t s = _spacing(p_level);
	const int64_t start_x = _start_cell_x(p_level);
	const int64_t start_z = _start_cell_z(p_level);
	std::vector<float> &data = tile[(size_t)p_level];
	std::vector<float> &relief = relief_tile[(size_t)p_level];
	for (int64_t cz = 0; cz < TEX_N; cz++) {
		const int64_t wz = start_z + cz;
		for (int64_t cx = 0; cx < TEX_N; cx++) {
			const int64_t wx = start_x + cx;
			const size_t slot = size_t(slot_index(wz) * TEX_N + slot_index(wx));
			float relief_m = 0.0f;
			data[slot] = _sample_height(wx * s, wz * s, s, &relief_m);
			relief[slot] = relief_m;
		}
	}
	_publish_tile(p_level);
}

void GigantTerrain::_build_level(int64_t p_level, const Ref<Shader> &p_shader) {
	// ---- 网格：L0 全方形；L1..Ln 环形（孔 = 中央 64 格），裙边遮挡 LOD 硬切换接缝
	//（拓扑沿用 PoC-04 已验证方案，ADR-14 §3.1）----
	const int64_t s = _spacing(p_level);
	const double sd = _skirt_depth(p_level);
	const bool ring = p_level > 0;

	std::vector<int32_t> grid((size_t)(TEX_N * TEX_N), -1);
	std::vector<Vector3> positions;
	positions.reserve((size_t)(TEX_N * TEX_N));
	const auto vert_exists = [&](int64_t ix, int64_t iz) -> bool {
		if (!ring) {
			return true;
		}
		return !(ix >= 33 && ix <= 95 && iz >= 33 && iz <= 95);
	};
	for (int64_t iz = 0; iz < TEX_N; iz++) {
		for (int64_t ix = 0; ix < TEX_N; ix++) {
			if (vert_exists(ix, iz)) {
				grid[(size_t)(iz * TEX_N + ix)] = (int32_t)positions.size();
				positions.push_back(Vector3((float)((ix - 64) * s), 0.0f, (float)((iz - 64) * s)));
			}
		}
	}

	std::vector<int32_t> indices;
	indices.reserve((size_t)(2 * CELLS_PER_SIDE * CELLS_PER_SIDE - (ring ? 2 * 64 * 64 : 0)));
	const auto in_hole = [&](int64_t ix, int64_t iz) -> bool {
		return ring && ix >= 32 && ix <= 95 && iz >= 32 && iz <= 95;
	};
	for (int64_t iz = 0; iz < CELLS_PER_SIDE; iz++) {
		for (int64_t ix = 0; ix < CELLS_PER_SIDE; ix++) {
			if (in_hole(ix, iz)) {
				continue;
			}
			const int32_t i00 = grid[(size_t)(iz * TEX_N + ix)];
			const int32_t i10 = grid[(size_t)(iz * TEX_N + ix + 1)];
			const int32_t i01 = grid[(size_t)((iz + 1) * TEX_N + ix)];
			const int32_t i11 = grid[(size_t)((iz + 1) * TEX_N + ix + 1)];
			// Godot ArrayMesh CW 正面绕序（自上俯视 +Y 法线朝上）
			indices.push_back(i00);
			indices.push_back(i10);
			indices.push_back(i11);
			indices.push_back(i00);
			indices.push_back(i11);
			indices.push_back(i01);
		}
	}

	// 裙边闭环（CW 正面绕序，法线恒朝材料外侧）。
	const auto add_skirt_loop = [&](const std::vector<int64_t> &p_order) {
		if (p_order.size() < 2) {
			return;
		}
		std::vector<int32_t> bottom;
		bottom.reserve(p_order.size());
		for (int64_t g : p_order) {
			const Vector3 top = positions[(size_t)grid[(size_t)g]];
			bottom.push_back((int32_t)positions.size());
			positions.push_back(Vector3(top.x, (float)-sd, top.z));
		}
		for (size_t k = 0; k < p_order.size(); k++) {
			const size_t k2 = (k + 1) % p_order.size();
			const int32_t a = grid[(size_t)p_order[k]];
			const int32_t b = grid[(size_t)p_order[k2]];
			indices.push_back(a);
			indices.push_back(bottom[k]);
			indices.push_back(bottom[k2]);
			indices.push_back(a);
			indices.push_back(bottom[k2]);
			indices.push_back(b);
		}
	};
	std::vector<int64_t> outer;
	for (int64_t ix = 0; ix <= 128; ix++) {
		outer.push_back(0 * TEX_N + ix);
	}
	for (int64_t iz = 1; iz <= 128; iz++) {
		outer.push_back(iz * TEX_N + 128);
	}
	for (int64_t ix = 127; ix >= 0; ix--) {
		outer.push_back(128 * TEX_N + ix);
	}
	for (int64_t iz = 127; iz >= 1; iz--) {
		outer.push_back(iz * TEX_N + 0);
	}
	add_skirt_loop(outer);
	if (ring) {
		std::vector<int64_t> hole;
		for (int64_t iz = 32; iz <= 96; iz++) {
			hole.push_back(iz * TEX_N + 32);
		}
		for (int64_t ix = 33; ix <= 96; ix++) {
			hole.push_back(96 * TEX_N + ix);
		}
		for (int64_t iz = 95; iz >= 32; iz--) {
			hole.push_back(iz * TEX_N + 96);
		}
		for (int64_t ix = 95; ix >= 33; ix--) {
			hole.push_back(32 * TEX_N + ix);
		}
		add_skirt_loop(hole);
	}

	PackedVector3Array pos_arr;
	PackedVector3Array nrm_arr;
	PackedInt32Array idx_arr;
	pos_arr.resize((int64_t)positions.size());
	nrm_arr.resize((int64_t)positions.size());
	for (size_t i = 0; i < positions.size(); i++) {
		pos_arr.set((int64_t)i, positions[i]);
		nrm_arr.set((int64_t)i, Vector3(0.0f, 1.0f, 0.0f)); // 位移后由高度中心差分更新
	}
	idx_arr.resize((int64_t)indices.size());
	for (size_t i = 0; i < indices.size(); i++) {
		idx_arr.set((int64_t)i, indices[i]);
	}
	Array arrays;
	arrays.resize(Mesh::ARRAY_MAX);
	arrays[Mesh::ARRAY_VERTEX] = pos_arr;
	arrays[Mesh::ARRAY_NORMAL] = nrm_arr;
	arrays[Mesh::ARRAY_INDEX] = idx_arr;

	// ---- 材质：每级常量（mediump 安全整数路径，ADR-15 §5.4）----
	Ref<ShaderMaterial> mat;
	mat.instantiate();
	mat->set_shader(p_shader);
	const double inv_s = 1.0 / (double)s;
	const double inv_129 = 1.0 / (double)TEX_N;
	mat->set_shader_parameter("u_height", textures[(size_t)p_level]); // 占位；发布后重设
	mat->set_shader_parameter("u_inv_s", Vector2((float)inv_s, (float)inv_s));
	mat->set_shader_parameter("u_inv_129", Vector2((float)inv_129, (float)inv_129));
	mat->set_shader_parameter("u_wrap", Vector2(0.0f, 0.0f)); // setup 末尾按窗口统一刷新
	mat->set_shader_parameter("u_has_finer", ring);
	mat->set_shader_parameter("u_has_coarser", p_level + 1 < level_count);
	// 4 层地表着色通道（Godot vec3 uniform 为线性 RGB；layer3 = 路网/城市硬化/浅滩河谷 + CraterStamp 预留，初始 control 恒 0）。
	mat->set_shader_parameter("u_surface_mask", surface_textures[(size_t)p_level]);
	mat->set_shader_parameter("u_layer0_albedo", Vector3(0.065, 0.155, 0.038)); // 荒野河谷草甸
	mat->set_shader_parameter("u_layer1_albedo", Vector3(0.165, 0.115, 0.055)); // 丘陵台地坡面
	mat->set_shader_parameter("u_layer2_albedo", Vector3(0.145, 0.135, 0.125)); // 山脊岩
	mat->set_shader_parameter("u_layer3_albedo", Vector3(0.028, 0.030, 0.035)); // 道路沥青主色
	mat->set_shader_parameter("u_urban_albedo", Vector3(0.270, 0.240, 0.198)); // 城市水泥硬化基底
	mat->set_shader_parameter("u_river_sand_albedo", Vector3(0.280, 0.220, 0.125)); // 浅滩砂砾岸线
	mat->set_shader_parameter("u_river_water_albedo", Vector3(0.025, 0.115, 0.185)); // 浅滩河水
	mat->set_shader_parameter("u_layer3_control", Vector4(0.0, 0.0, 0.0, 0.0));
	materials[(size_t)p_level] = mat;

	Ref<ArrayMesh> mesh;
	mesh.instantiate();
	mesh->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, arrays);
	mesh->surface_set_material(0, mat);
	meshes[(size_t)p_level] = mesh;

	MeshInstance3D *mi = memnew(MeshInstance3D);
	mi->set_name(String("TerrainL") + _i(p_level));
	mi->set_mesh(mesh);
	const float ext = (float)(CELLS_PER_SIDE * s);
	mi->set_custom_aabb(_level_bounds(p_level, ext));
	mi->set_cast_shadows_setting(GeometryInstance3D::SHADOW_CASTING_SETTING_OFF);
	nodes[(size_t)p_level] = mi;
	add_child(mi);
}

bool GigantTerrain::setup(int64_t p_world_seed, const Ref<Shader> &p_shader,
		const Ref<GigantTerrainHeight> &p_height, int64_t p_level_count,
		int64_t p_cam_chunk_x, int64_t p_cam_chunk_z, const Vector3 &p_cam_offset) {
	if (initialized) {
		return false;
	}
	ERR_FAIL_COND_V_MSG(p_shader.is_null(), false, "GigantTerrain.setup: shader must not be null");
	ERR_FAIL_COND_V_MSG(p_level_count < 1 || p_level_count > MAX_LEVEL_COUNT, false,
			"GigantTerrain.setup: level_count out of range [1, 9]");
	if (p_height.is_null()) {
		height.instantiate();
	} else {
		height = p_height;
	}
	height->set_world_seed(p_world_seed);

	level_count = p_level_count;
	textures.resize((size_t)level_count);
	images.resize((size_t)level_count);
	tile.resize((size_t)level_count);
	relief_tile.resize((size_t)level_count);
	relief_textures.resize((size_t)level_count);
	surface_textures.resize((size_t)level_count);
	surface_images.resize((size_t)level_count);
	surface_tile.resize((size_t)level_count);
	surface_dirty.assign((size_t)level_count, false);
	nodes.resize((size_t)level_count);
	materials.resize((size_t)level_count);
	meshes.resize((size_t)level_count);

	int64_t cx = p_cam_chunk_x;
	int64_t cz = p_cam_chunk_z;
	double ox = (double)p_cam_offset.x;
	double oz = (double)p_cam_offset.z;
	gigant::grid::normalize(cx, cz, ox, oz);
	cam_gx = (double)cx * CHUNK_M + ox;
	cam_gz = (double)cz * CHUNK_M + oz;
	camera_set = true;
	origin_chunk_x = 0;
	origin_chunk_z = 0;
	origin_off_x = 0.0;
	origin_off_z = 0.0;

	for (int64_t l = 0; l < level_count; l++) {
		tile[(size_t)l].resize((size_t)(TEX_N * TEX_N), 0.0f);
		relief_tile[(size_t)l].assign((size_t)(TEX_N * TEX_N), 0.0f);
		surface_tile[(size_t)l].assign((size_t)(TEX_N * TEX_N * 4), 0);
	}
	for (int64_t l = 0; l < level_count; l++) {
		_build_level(l, p_shader);
		_publish_surface_tile(l);
	}
	const auto t0 = std::chrono::steady_clock::now();
	for (int64_t l = 0; l < level_count; l++) {
		_full_regen_level(l);
		_bind_level_textures(l);
		_update_node_position(l);
		_update_wrap_uniform(l);
	}
	const int64_t us = std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now() - t0).count();
	full_regens += 1;
	total_full_regen_usec += us;

	initialized = true;
	return true;
}

Dictionary GigantTerrain::set_camera_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) {
	Dictionary out;
	if (!initialized) {
		out["error"] = "not initialized";
		return out;
	}
	int64_t cx = p_chunk_x;
	int64_t cz = p_chunk_z;
	double ox = (double)p_offset.x;
	double oz = (double)p_offset.z;
	gigant::grid::normalize(cx, cz, ox, oz);
	const double new_gx = (double)cx * CHUNK_M + ox;
	const double new_gz = (double)cz * CHUNK_M + oz;

	// 无移动 → 零成本 no-op（每帧调用的稳态路径）。
	if (camera_set && new_gx == cam_gx && new_gz == cam_gz) {
		out["shifted"] = false;
		out["levels_shifted"] = 0;
		out["scroll_usec"] = 0;
		out["texels_recomputed"] = 0;
		out["full_levels_recomputed"] = 0;
		return out;
	}

	const auto t0 = std::chrono::steady_clock::now();
	const double old_gx = cam_gx;
	const double old_gz = cam_gz;
	cam_gx = new_gx;
	cam_gz = new_gz;
	camera_set = true;
	_update_city_atlas_sites(cx, cz);

	int64_t total_texels = 0;
	int64_t levels_shifted = 0;
	int64_t full_levels = 0;

	for (int64_t l = 0; l < level_count; l++) {
		const int64_t s = _spacing(l);
		// 新旧窗口起点（世界格点）。
		const int64_t new_sx = (int64_t)std::floor(new_gx / (double)s) - 64;
		const int64_t new_sz = (int64_t)std::floor(new_gz / (double)s) - 64;
		const int64_t old_sx = (int64_t)std::floor(old_gx / (double)s) - 64;
		const int64_t old_sz = (int64_t)std::floor(old_gz / (double)s) - 64;
		if (new_sx == old_sx && new_sz == old_sz) {
			// The parent window can stay still while its child moves.
			if (l > 0) {
				_update_wrap_uniform(l);
			}
			continue; // 该级窗口未移动
		}
		levels_shifted++;

		// 暴露带：新窗口 ∖ 旧窗口（每轴至多两段；瞬移退化为全窗口，公式自然覆盖）。
		const auto exposed_ranges = [](int64_t p_new, int64_t p_old,
				int64_t &r_lo, int64_t &r_hi, bool &r_has) {
			r_has = false;
			r_lo = 0;
			r_hi = -1;
			if (p_new < p_old) {
				r_lo = p_new;
				r_hi = p_old - 1 < p_new + 128 ? p_old - 1 : p_new + 128;
				r_has = true;
			} else if (p_new > p_old) {
				r_lo = p_old + 129 > p_new ? p_old + 129 : p_new;
				r_hi = p_new + 128;
				r_has = true;
			}
			if (r_hi < r_lo) {
				r_has = false; // 空段（整数边界下不出现，防御式收尾）
			}
		};
		int64_t xlo = 0, xhi = -1, zlo = 0, zhi = -1;
		bool xband = false, zband = false;
		exposed_ranges(new_sx, old_sx, xlo, xhi, xband);
		exposed_ranges(new_sz, old_sz, zlo, zhi, zband);

		// 旧窗口 x 轴覆盖与新窗口的重叠段（z 带重算的 x 域）。
		const int64_t ov_x_lo = new_sx > old_sx ? new_sx : old_sx;
		const int64_t ov_x_hi = (new_sx + 128) < (old_sx + 128) ? (new_sx + 128) : (old_sx + 128);
		const bool has_overlap_x = ov_x_lo <= ov_x_hi;

		std::vector<float> &data = tile[(size_t)l];
		int64_t level_texels = 0;
		const bool do_surface = surface_control_enabled;
		std::vector<uint8_t> &sdata = surface_tile[(size_t)l];

		const auto recompute_cell = [&](int64_t p_wx, int64_t p_wz) {
			const int64_t sx = slot_index(p_wx);
			const int64_t sz = slot_index(p_wz);
			float relief_m = 0.0f;
			data[(size_t)(sz * TEX_N + sx)] = _sample_height(p_wx * s, p_wz * s, s, &relief_m);
			relief_tile[(size_t)l][(size_t)(sz * TEX_N + sx)] = relief_m;
			if (do_surface) {
				_eval_surface_cell(l, p_wx, p_wz, &sdata[(size_t)((sz * TEX_N + sx) * 4)]);
			}
			level_texels++;
		};

		// x 暴露带 × 全 z 新窗口。
		if (xband) {
			for (int64_t wx = xlo; wx <= xhi; wx++) {
				for (int64_t wz = new_sz; wz <= new_sz + 128; wz++) {
					recompute_cell(wx, wz);
				}
			}
		}
		// z 暴露带 × x 重叠域（避免与 x 带重复）。
		if (zband && has_overlap_x) {
			for (int64_t wx = ov_x_lo; wx <= ov_x_hi; wx++) {
				for (int64_t wz = zlo; wz <= zhi; wz++) {
					recompute_cell(wx, wz);
				}
			}
		}
		// 无重叠（瞬移 ≥ 129 格）⇒ x/z 带单侧即覆盖整窗口（计数恰为 129²）。
		if (level_texels >= TEX_N * TEX_N) {
			full_levels++;
		}

		if (level_texels > 0) {
			_publish_tile(l);
			if (do_surface) {
				_publish_surface_tile(l);
			}
			_update_node_position(l);
			_update_wrap_uniform(l);
			total_texels += level_texels;
		}
	}

	const int64_t us = std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now() - t0).count();
	scrolls += 1;
	total_scroll_usec += us;
	last_scroll_usec = us;
	last_scroll_texels = total_texels;

	out["shifted"] = true;
	out["levels_shifted"] = levels_shifted;
	out["scroll_usec"] = us;
	out["texels_recomputed"] = total_texels;
	out["full_levels_recomputed"] = full_levels;
	out["shift_cells_l0_x"] = _floor_div((int64_t)std::floor(new_gx), 1) - _floor_div((int64_t)std::floor(old_gx), 1);
	out["center_chunk_x"] = cx;
	out["center_chunk_z"] = cz;
	return out;
}

Dictionary GigantTerrain::on_origin_shifted(const Vector3 &p_offset) {
	Dictionary out;
	if (!initialized) {
		out["error"] = "not initialized";
		return out;
	}
	const auto t0 = std::chrono::steady_clock::now();
	// origin 全局推进 −offset（ADR-10：node_shift = −ref_local）；窗口/存储/u_wrap 全局锚定
	// ⇒ 纹理字节与着色器 uniform 按位不变（结构零重索引，ADR-15 §5.3）。
	const double ogx = (double)origin_chunk_x * CHUNK_M + origin_off_x - (double)p_offset.x;
	const double ogz = (double)origin_chunk_z * CHUNK_M + origin_off_z - (double)p_offset.z;
	origin_chunk_x = _floor_div((int64_t)std::floor(ogx), CHUNK_M);
	origin_chunk_z = _floor_div((int64_t)std::floor(ogz), CHUNK_M);
	origin_off_x = ogx - (double)(origin_chunk_x * CHUNK_M);
	origin_off_z = ogz - (double)(origin_chunk_z * CHUNK_M);
	_bind_regional_atlas_origin();
	_bind_city_atlas_sites();
	for (int64_t l = 0; l < level_count; l++) {
		_update_node_position(l);
		if (relief_focus_valid) {
			_update_relief_uniforms(l);
		}
	}
	origin_shifts += 1;
	const int64_t us = std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now() - t0).count();
	out["elapsed_usec"] = us;
	out["shifted_nodes"] = level_count;
	out["origin_chunk_x"] = origin_chunk_x;
	out["origin_chunk_z"] = origin_chunk_z;
	out["origin_offset"] = Vector3((float)origin_off_x, 0.0f, (float)origin_off_z);
	out["regens"] = full_regens; // 断言：平移零重索引（scrolls/full_regens 均不变）
	out["scrolls"] = scrolls;
	return out;
}

float GigantTerrain::_sample_height(int64_t p_wx, int64_t p_wz, int64_t p_spacing, float *r_relief) const {
	if (world_core.is_null()) {
		return height->sample_world(double(p_wx), double(p_wz));
	}
	float ground;
	double relief = 0.0;
	if (p_spacing >= 256) {
		// Area-filter the procedural ground so the macro rings cannot fall
		// entirely on integer lattice zeros. Keep damage at its world position.
		const double delta = std::min(p_spacing * 0.27, 977.0);
		float sum = 0.0f;
		for (double dz : { -delta, delta }) {
			for (double dx : { -delta, delta }) {
				double sample_relief = 0.0;
				sum += height->sample_world_with_relief(p_wx + dx, p_wz + dz, sample_relief);
				relief += sample_relief;
			}
		}
		ground = sum * 0.25f;
		relief *= 0.25;
	} else {
		ground = height->sample_world_with_relief(double(p_wx), double(p_wz), relief);
	}
	if (r_relief != nullptr) {
		*r_relief = float(relief);
	}
	return ground + world_core->deltas().height_cm(p_wx, p_wz) * 0.01f;
}

void GigantTerrain::set_world_core(const Ref<GigantWorldCore> &p_core) {
	if (!initialized || world_core.is_valid() || p_core.is_null()) {
		return;
	}
	world_core = p_core;
	enable_surface_control(true);
	for (int64_t l = 0; l < level_count; ++l) {
		const float extent = nodes[l]->get_custom_aabb().size.x * 0.5f;
		nodes[l]->set_custom_aabb(_level_bounds(l, extent));
		_full_regen_level(l);
		_full_regen_surface_level(l);
	}
}

void GigantTerrain::set_regional_city_surface(const Ref<GigantCityGenerator> &p_city, bool p_enabled) {
	const bool enabled = p_enabled && p_city.is_valid();
	if (enabled == regional_enabled && regional_city == p_city) {
		return;
	}
	regional_enabled = enabled;
	if (p_city.is_valid() && regional_city != p_city) {
		regional_atlas.unref();
		regional_city = p_city;
		regional_surface = std::make_unique<GigantCityGenerator::SurfaceQuery>(*p_city.ptr());
		city_atlas_sites_valid = false;
	}
	for (const auto &material : materials) {
		if (material.is_valid()) {
			material->set_shader_parameter("u_authored_city_surface", p_city.is_valid() && p_city->uses_city_layout());
		}
	}
	regional_dirty = (1 << level_count) - 1;
}

void GigantTerrain::set_city_color_atlas(const Ref<Texture2D> &p_texture) {
	city_color_atlas = p_texture;
	city_atlas_sites_valid = false;
	for (const auto &material : materials) {
		material->set_shader_parameter("u_city_color_atlas", city_color_atlas);
	}
	_update_city_atlas_sites(int64_t(std::floor(cam_gx / CHUNK_M)), int64_t(std::floor(cam_gz / CHUNK_M)));
}

void GigantTerrain::set_city_color_blend(double p_blend) {
	const double blend = std::clamp(p_blend, 0.0, 1.0);
	if (city_color_blend == blend) {
		return;
	}
	city_color_blend = blend;
	for (const auto &material : materials) {
		material->set_shader_parameter("u_city_color_blend", city_color_blend);
	}
}

void GigantTerrain::_update_city_atlas_sites(int64_t p_chunk_x, int64_t p_chunk_z) {
	if (city_color_atlas.is_null() || regional_city.is_null()) {
		return;
	}
	constexpr int64_t region_chunks = GigantCityGenerator::L1_CELL_M / CHUNK_M;
	const gigant::ChunkCoord key{_floor_div(p_chunk_x, region_chunks), _floor_div(p_chunk_z, region_chunks)};
	if (city_atlas_sites_valid && city_atlas_region == key) {
		return;
	}
	city_atlas_sites_valid = true;
	city_atlas_region = key;
	city_atlas_sites = regional_city->layout_sites(p_chunk_x, p_chunk_z);
	_bind_city_atlas_sites();
}

void GigantTerrain::_bind_city_atlas_sites() {
	if (city_color_atlas.is_null()) {
		return;
	}
	const double ox = origin_chunk_x * double(CHUNK_M) + origin_off_x;
	const double oz = origin_chunk_z * double(CHUNK_M) + origin_off_z;
	PackedVector4Array sites;
	sites.resize(9);
	const int count = std::min(9, int(city_atlas_sites.size()));
	for (int i = 0; i < count; ++i) {
		const auto &site = city_atlas_sites[i];
		sites.set(i, Vector4(site.ax - ox, site.az - oz, site.radius, 0.0));
	}
	for (const auto &material : materials) {
		material->set_shader_parameter("u_city_atlas_sites", sites);
		material->set_shader_parameter("u_city_site_count", count);
	}
}

void GigantTerrain::_update_regional_atlas() {
	if (!regional_surface) {
		return;
	}
	constexpr int snap = REGIONAL_SIZE_M / 4;
	const int64_t x = int64_t(std::floor(cam_gx / snap + 0.5)) * snap;
	const int64_t z = int64_t(std::floor(cam_gz / snap + 0.5)) * snap;
	if (regional_atlas.is_valid() && x == regional_center_x && z == regional_center_z) {
		return;
	}
	regional_center_x = x;
	regional_center_z = z;
	const auto pixels = regional_surface->rasterize(x - REGIONAL_SIZE_M / 2, z - REGIONAL_SIZE_M / 2,
			REGIONAL_PIXELS, REGIONAL_STEP_M);
	const Ref<Image> image = Image::create_from_data(REGIONAL_PIXELS, REGIONAL_PIXELS, false, Image::FORMAT_RG8, pixels);
	if (regional_atlas.is_null()) {
		regional_atlas = ImageTexture::create_from_image(image);
		for (const auto &material : materials) {
			material->set_shader_parameter("u_regional_map", regional_atlas);
			material->set_shader_parameter("u_regional_extent", REGIONAL_SIZE_M);
		}
	} else {
		regional_atlas->update(image);
	}
	_bind_regional_atlas_origin();
}

void GigantTerrain::_bind_regional_atlas_origin() {
	if (regional_atlas.is_null()) {
		return;
	}
	const Vector2 center(double(regional_center_x) - (double(origin_chunk_x) * CHUNK_M + origin_off_x),
			double(regional_center_z) - (double(origin_chunk_z) * CHUNK_M + origin_off_z));
	for (const auto &material : materials) {
		material->set_shader_parameter("u_regional_center", center);
	}
}

void GigantTerrain::clear_streamed_surface_control() {
	if (!surface_chunks.empty()) {
		surface_chunks.clear();
		regional_dirty = (1 << level_count) - 1;
	}
}

int64_t GigantTerrain::apply_crater_changes(const Array &p_impacts) {
	if (!initialized || world_core.is_null()) {
		return 0;
	}
	struct PatchBounds { Vector2i min, max; };
	struct ImpactBounds { double x, z, radius; bool has_macro_surface; };
	std::unordered_map<gigant::ChunkCoord, PatchBounds, gigant::ChunkHash> changed;
	std::vector<ImpactBounds> outlines;
	for (int64_t i = 0; i < p_impacts.size(); ++i) {
		const Dictionary event = p_impacts[i];
		const double macro = event.get("macro_radius_m", 0.0);
		const double length = event.get("footprint_length_m", 0.0);
		const double width = event.get("footprint_width_m", 0.0);
		const double radius = std::max(macro, std::hypot(length, width) * 0.5);
		if (radius > 0.0) {
			const Vector3 offset = event["offset"];
			outlines.push_back({double(event["chunk_x"]) * CHUNK_M + offset.x,
					double(event["chunk_z"]) * CHUNK_M + offset.z, radius, macro > 0.0});
		}
		const Array chunks = event["terrain_chunks"];
		for (int64_t j = 0; j < chunks.size(); ++j) {
			const Dictionary coord = chunks[j];
			const gigant::ChunkCoord key{int64_t(coord["chunk_x"]), int64_t(coord["chunk_z"])};
			const PatchBounds bounds{Vector2i(coord["min"]), Vector2i(coord["max"])};
			auto [it, inserted] = changed.emplace(key, bounds);
			if (!inserted) {
				it->second.min = it->second.min.min(bounds.min);
				it->second.max = it->second.max.max(bounds.max);
			}
		}
	}
	int64_t touched = 0;
	for (int64_t l = 0; l < level_count; ++l) {
		const int64_t s = _spacing(l);
		const int64_t start_x = _start_cell_x(l);
		const int64_t start_z = _start_cell_z(l);
		const int64_t before = touched;
		const auto refresh = [&](double min_x, double min_z, double max_x, double max_z, bool update_height) {
			const int64_t lo_x = std::max(start_x, int64_t(std::ceil(min_x / s)));
			const int64_t hi_x = std::min(start_x + TEX_N - 1, int64_t(std::floor(max_x / s)));
			const int64_t lo_z = std::max(start_z, int64_t(std::ceil(min_z / s)));
			const int64_t hi_z = std::min(start_z + TEX_N - 1, int64_t(std::floor(max_z / s)));
			for (int64_t z = lo_z; z <= hi_z; ++z) {
				for (int64_t x = lo_x; x <= hi_x; ++x) {
					const size_t slot = size_t(slot_index(z) * TEX_N + slot_index(x));
					if (update_height) {
						tile[l][slot] = _sample_height(x * s, z * s, s, &relief_tile[l][slot]);
					}
					_eval_surface_cell(l, x, z, &surface_tile[l][slot * 4]);
					++touched;
				}
			}
		};
		for (const auto &[key, bounds] : changed) {
			const int64_t wx = key.x * CHUNK_M;
			const int64_t wz = key.z * CHUNK_M;
			refresh(wx + bounds.min.x, wz + bounds.min.y, wx + bounds.max.x, wz + bounds.max.y, true);
		}
		for (const auto &bounds : outlines) {
			const double radius = bounds.radius + 0.5 * s;
			refresh(bounds.x - radius, bounds.z - radius, bounds.x + radius, bounds.z + radius, bounds.has_macro_surface);
		}
		if (touched != before) {
			_publish_tile(l);
			surface_dirty[l] = true;
		}
	}
	crater_texels += touched;
	return touched;
}

Dictionary GigantTerrain::stamp_crater(int64_t p_chunk_x, int64_t p_chunk_z, const Vector2 &p_offset,
		double p_semi_a, double p_semi_b, double p_rotation_deg, double p_depth) {
	Dictionary out;
	out["elapsed_usec"] = 0;
	out["touched_texels"] = 0;
	out["levels_updated"] = 0;
	if (!initialized) {
		out["error"] = "not initialized";
		return out;
	}
	if (world_core.is_valid()) {
		out["error"] = "runtime crater changes come from WorldCore";
		return out;
	}
	ERR_FAIL_COND_V_MSG(p_semi_a <= 0.0 || p_semi_b <= 0.0, out,
			"GigantTerrain.stamp_crater: semi axes must be positive");
	const auto t0 = std::chrono::steady_clock::now();

	int64_t cx = p_chunk_x;
	int64_t cz = p_chunk_z;
	double ox = (double)p_offset.x;
	double oz = (double)p_offset.y; // Vector2: (x, z)
	gigant::grid::normalize(cx, cz, ox, oz);
	const double wx_c = (double)cx * CHUNK_M + ox;
	const double wz_c = (double)cz * CHUNK_M + oz;
	const double reach = p_semi_a > p_semi_b ? p_semi_a : p_semi_b;

	const int64_t crater_index = height->add_crater(wx_c, wz_c, p_semi_a, p_semi_b, p_rotation_deg, p_depth);

	// 各级受影响世界格点带（±1 格余量）→ clamp 到窗口 → 重算 → 发布。
	int64_t touched_total = 0;
	int64_t levels_updated = 0;
	for (int64_t l = 0; l < level_count; l++) {
		const int64_t s = _spacing(l);
		const int64_t start_x = _start_cell_x(l);
		const int64_t start_z = _start_cell_z(l);
		const int64_t c_lo_x = (int64_t)std::floor((wx_c - reach) / (double)s) - 1;
		const int64_t c_hi_x = (int64_t)std::floor((wx_c + reach) / (double)s) + 1;
		const int64_t c_lo_z = (int64_t)std::floor((wz_c - reach) / (double)s) - 1;
		const int64_t c_hi_z = (int64_t)std::floor((wz_c + reach) / (double)s) + 1;
		const int64_t lo_x = c_lo_x > start_x ? c_lo_x : start_x;
		const int64_t hi_x = c_hi_x < (start_x + 128) ? c_hi_x : (start_x + 128);
		const int64_t lo_z = c_lo_z > start_z ? c_lo_z : start_z;
		const int64_t hi_z = c_hi_z < (start_z + 128) ? c_hi_z : (start_z + 128);
		if (lo_x > hi_x || lo_z > hi_z) {
			continue; // 陨坑影响域与该级窗口无交集
		}
		std::vector<float> &data = tile[(size_t)l];
		int64_t touched = 0;
		for (int64_t wz = lo_z; wz <= hi_z; wz++) {
			for (int64_t wx = lo_x; wx <= hi_x; wx++) {
				data[(size_t)(slot_index(wz) * TEX_N + slot_index(wx))] =
						_sample_height(wx * s, wz * s, s);
				touched++;
			}
		}
		if (touched == 0) {
			continue;
		}
		touched_total += touched;
		levels_updated++;
		_publish_tile(l);
	}

	const int64_t us = std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now() - t0).count();
	out["elapsed_usec"] = us;
	out["touched_texels"] = touched_total;
	out["levels_updated"] = levels_updated;
	out["crater_index"] = crater_index;
	return out;
}

Dictionary GigantTerrain::reset_heights() {
	Dictionary out;
	if (!initialized) {
		out["error"] = "not initialized";
		return out;
	}
	const auto t0 = std::chrono::steady_clock::now();
	if (world_core.is_valid()) {
		out["error"] = "runtime crater changes come from WorldCore";
		return out;
	}
	height->clear_craters();
	for (int64_t l = 0; l < level_count; l++) {
		_full_regen_level(l);
	}
	const int64_t us = std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now() - t0).count();
	full_regens += 1;
	total_full_regen_usec += us;
	out["elapsed_usec"] = us;
	out["levels"] = level_count;
	out["craters_remaining"] = height->get_crater_count();
	return out;
}

float GigantTerrain::sample_height_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) const {
	if (world_core.is_valid()) {
		const double x = double(p_chunk_x) * CHUNK_M + p_offset.x;
		const double z = double(p_chunk_z) * CHUNK_M + p_offset.z;
		return height->sample_world_base(x, z) + world_core->height_delta(x, z);
	}
	return height->sample_global(p_chunk_x, p_chunk_z, p_offset);
}

float GigantTerrain::read_slot(int64_t p_level, int64_t p_slot_x, int64_t p_slot_z) const {
	ERR_FAIL_COND_V(p_level < 0 || p_level >= level_count, 0.0f);
	ERR_FAIL_COND_V(p_slot_x < 0 || p_slot_x >= TEX_N || p_slot_z < 0 || p_slot_z >= TEX_N, 0.0f);
	return tile[(size_t)p_level][(size_t)(p_slot_z * TEX_N + p_slot_x)];
}

Dictionary GigantTerrain::get_level_stats(int64_t p_level) const {
	Dictionary out;
	ERR_FAIL_COND_V(p_level < 0 || p_level >= level_count, out);
	const int64_t s = _spacing(p_level);
	const bool ring = p_level > 0;
	const int64_t verts = ring ? (TEX_N * TEX_N - 63 * 63) + 512 + 256 : TEX_N * TEX_N + 512;
	const int64_t tris = ring
			? 2 * (CELLS_PER_SIDE * CELLS_PER_SIDE - 64 * 64) + 2 * 512 + 2 * 256
			: 2 * (CELLS_PER_SIDE * CELLS_PER_SIDE) + 2 * 512;
	const int64_t start_x = _start_cell_x(p_level);
	const int64_t start_z = _start_cell_z(p_level);
	out["level"] = p_level;
	out["logical_level"] = base_level + p_level;
	out["spacing"] = s;
	out["extent"] = CELLS_PER_SIDE * s;
	out["texel_count"] = TEX_N * TEX_N;
	out["verts"] = verts;
	out["tris"] = tris;
	out["skirt_depth"] = _skirt_depth(p_level);
	out["start_cell_x"] = start_x;
	out["start_cell_z"] = start_z;
	out["wrap_x"] = slot_index(start_x);
	out["wrap_z"] = slot_index(start_z);
	out["world_origin_x"] = start_x * s;
	out["world_origin_z"] = start_z * s;
	out["node_pos_local"] = nodes[(size_t)p_level]->get_position();
	out["texture_bytes"] = TEX_N * TEX_N * 4;
	return out;
}

Dictionary GigantTerrain::verify_consistency(int64_t p_samples_per_level) const {
	Dictionary out;
	PackedStringArray errors;
	int64_t checked = 0;
	int64_t mismatched = 0;
	ERR_FAIL_COND_V_MSG(p_samples_per_level < 1, out, "samples_per_level must be >= 1");

	for (int64_t l = 0; l < level_count; l++) {
		const int64_t s = _spacing(l);
		const int64_t start_x = _start_cell_x(l);
		const int64_t start_z = _start_cell_z(l);
		const std::vector<float> &data = tile[(size_t)l];
		for (int64_t k = 0; k < p_samples_per_level; k++) {
			// 确定性抽样：覆盖角/边/内部（步进 37/53 与窗口尺寸互素）。
			const int64_t wx = start_x + (k * 37) % TEX_N;
			const int64_t wz = start_z + (k * 53) % TEX_N;
			const float got = data[(size_t)(slot_index(wz) * TEX_N + slot_index(wx))];
			float relief_m = 0.0f;
			const float expect = _sample_height(wx * s, wz * s, s, &relief_m);
			checked++;
			if (got != expect) { // 按位一致合同（同一求值路径，必须精确相等）
				mismatched++;
				if (errors.size() < 8) {
					errors.push_back(String("L") + _i(l) + " cell (" + _i(wx) + "," + _i(wz) + ") stored "
							+ String::num(got, 6) + " != recompute " + String::num(expect, 6));
				}
			}
			// Relief is verified alongside each height sample; it does not add to the count.
			const float relief_got = relief_tile[(size_t)l][(size_t)(slot_index(wz) * TEX_N + slot_index(wx))];
			if (relief_got != relief_m) {
				mismatched++;
				if (errors.size() < 8) {
					errors.push_back(String("L") + _i(l) + " relief (" + _i(wx) + "," + _i(wz) + ") stored "
							+ String::num(relief_got, 6) + " != recompute " + String::num(relief_m, 6));
				}
			}
		}
		// uniform 与节点位置同步校验。
		const Vector2 wrap_expect((float)(double)slot_index(start_x), (float)(double)slot_index(start_z));
		const Vector2 wrap_got = materials[(size_t)l]->get_shader_parameter("u_wrap");
		checked++;
		if (wrap_got != wrap_expect) {
			mismatched++;
			errors.push_back(String("L") + _i(l) + " u_wrap mismatch");
		}
	}
	out["ok"] = mismatched == 0;
	out["checked"] = checked;
	out["mismatched"] = mismatched;
	out["errors"] = errors;
	out["levels"] = level_count;
	return out;
}

Dictionary GigantTerrain::full_reindex_benchmark() const {
	Dictionary out;
	if (!initialized) {
		out["error"] = "not initialized";
		return out;
	}
	// 与 PoC-04 全量重索引同口径：重算全部窗口纹素（写入临时缓冲，不改状态、不发布纹理）。
	const auto t0 = std::chrono::steady_clock::now();
	int64_t texels = 0;
	std::vector<float> scratch((size_t)(TEX_N * TEX_N));
	for (int64_t l = 0; l < level_count; l++) {
		const int64_t s = _spacing(l);
		const int64_t start_x = _start_cell_x(l);
		const int64_t start_z = _start_cell_z(l);
		for (int64_t cz = 0; cz < TEX_N; cz++) {
			const int64_t wz = start_z + cz;
			for (int64_t cx = 0; cx < TEX_N; cx++) {
				const int64_t wx = start_x + cx;
				scratch[(size_t)(slot_index(wz) * TEX_N + slot_index(wx))] =
						_sample_height(wx * s, wz * s, s);
				texels++;
			}
		}
	}
	const int64_t us = std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now() - t0).count();
	out["elapsed_usec"] = us;
	out["texels"] = texels;
	out["levels"] = level_count;
	return out;
}

Dictionary GigantTerrain::get_stats() const {
	Dictionary out;
	out["levels"] = level_count;
	out["base_level"] = base_level;
	out["coverage_radius_m"] = _coverage_radius();
	out["horizon_level_changes"] = horizon_level_changes;
	out["cells_per_side"] = CELLS_PER_SIDE;
	out["world_seed"] = height.is_valid() ? height->get_world_seed() : 0;
	out["terrain_height_version"] = GigantTerrainHeight::TERRAIN_HEIGHT_VERSION;
	out["scrolls"] = scrolls;
	out["full_regens"] = full_regens;
	out["origin_shifts"] = origin_shifts;
	out["crater_texels"] = crater_texels;
	out["craters"] = height.is_valid() ? height->get_crater_count() : 0;
	out["total_scroll_usec"] = total_scroll_usec;
	out["total_full_regen_usec"] = total_full_regen_usec;
	out["last_scroll_usec"] = last_scroll_usec;
	out["last_scroll_texels"] = last_scroll_texels;
	const int64_t l0_verts = TEX_N * TEX_N + 512;
	const int64_t ring_verts = (TEX_N * TEX_N - 63 * 63) + 512 + 256;
	const int64_t l0_tris = 2 * (CELLS_PER_SIDE * CELLS_PER_SIDE) + 2 * 512;
	const int64_t ring_tris = 2 * (CELLS_PER_SIDE * CELLS_PER_SIDE - 64 * 64) + 2 * 512 + 2 * 256;
	out["vertices"] = l0_verts + (level_count - 1) * ring_verts;
	out["triangles"] = l0_tris + (level_count - 1) * ring_tris;
	out["draw_calls"] = level_count;
	out["vram_bytes"] = level_count * TEX_N * TEX_N * 4;
	out["surface_vram_bytes"] = level_count * TEX_N * TEX_N * 4;
	out["surface_control_enabled"] = surface_control_enabled;
	out["relief_scale"] = relief_scale;
	out["macro_blend"] = macro_blend;
	out["giant_shadow"] = shadow_active;
	out["relief_vram_bytes"] = level_count * TEX_N * TEX_N * 4;
	out["regional_vram_bytes"] = regional_atlas.is_valid() ? REGIONAL_PIXELS * REGIONAL_PIXELS * 2 : 0;
	out["regional_city_surface"] = regional_enabled;
	out["pending_surface_levels"] = int64_t(regional_dirty);
	out["surface_chunks"] = (int64_t)surface_chunks.size();
	out["surface_flushes"] = surface_flushes;
	return out;
}

void GigantTerrain::enable_surface_control(bool p_enabled) {
	if (!initialized) {
		return;
	}
	const bool changed = (surface_control_enabled != p_enabled);
	surface_control_enabled = p_enabled;
	const Vector4 ctrl = p_enabled ? Vector4(1.0f, world_core.is_valid() ? 1.0f : 0.0f, 1.0f, 1.0f) : Vector4(0.0f, 0.0f, 0.0f, 0.0f);
	for (int64_t l = 0; l < level_count; l++) {
		if (materials[(size_t)l].is_valid()) {
			materials[(size_t)l]->set_shader_parameter("u_layer3_control", ctrl);
		}
		if (p_enabled && changed) {
			_full_regen_surface_level(l);
		}
	}
}

bool GigantTerrain::is_surface_control_enabled() const {
	return surface_control_enabled;
}

bool GigantTerrain::set_chunk_surface_control(int64_t p_chunk_x, int64_t p_chunk_z,
		const PackedFloat32Array &p_surface_16x16, float p_urban_weight, bool p_flush_now) {
	ERR_FAIL_COND_V_MSG(!initialized, false, "GigantTerrain.set_chunk_surface_control: not initialized");
	ERR_FAIL_COND_V_MSG(p_surface_16x16.size() != 256, false,
			"GigantTerrain.set_chunk_surface_control: surface_16x16 size must be 256");
	if (!surface_control_enabled) {
		enable_surface_control(true);
	}
	SurfaceChunkData sc;
	sc.road = p_surface_16x16;
	sc.urban_weight = p_urban_weight < 0.0f ? 0.0f : (p_urban_weight > 1.0f ? 1.0f : p_urban_weight);
	const SurfaceChunkKey key{ p_chunk_x, p_chunk_z };
	const auto previous = surface_chunks.find(key);
	if (previous == surface_chunks.end() || previous->second.urban_weight != sc.urban_weight ||
			previous->second.road != sc.road) {
		surface_chunks[key] = std::move(sc);
		_stamp_chunk_to_surface_tiles(p_chunk_x, p_chunk_z);
	}
	if (p_flush_now) {
		flush_surface_control();
	}
	return true;
}

void GigantTerrain::clear_chunk_surface_control(int64_t p_chunk_x, int64_t p_chunk_z, bool p_flush_now) {
	if (!initialized) {
		return;
	}
	const auto it = surface_chunks.find(SurfaceChunkKey{ p_chunk_x, p_chunk_z });
	if (it == surface_chunks.end()) {
		return;
	}
	surface_chunks.erase(it);
	if (surface_control_enabled) {
		_stamp_chunk_to_surface_tiles(p_chunk_x, p_chunk_z);
		if (p_flush_now) {
			flush_surface_control();
		}
	}
}

int64_t GigantTerrain::flush_surface_control() {
	if (!initialized) {
		return 0;
	}
	int64_t flushed = 0;
	for (int64_t l = 0; l < level_count; l++) {
		if (surface_dirty[(size_t)l]) {
			_publish_surface_tile(l);
			flushed++;
		}
	}
	surface_flushes += flushed;
	return flushed;
}

Color GigantTerrain::read_surface_slot(int64_t p_level, int64_t p_slot_x, int64_t p_slot_z) const {
	ERR_FAIL_COND_V(p_level < 0 || p_level >= level_count, Color());
	ERR_FAIL_COND_V(p_slot_x < 0 || p_slot_x >= TEX_N || p_slot_z < 0 || p_slot_z >= TEX_N, Color());
	const size_t idx = (size_t)((p_slot_z * TEX_N + p_slot_x) * 4);
	const std::vector<uint8_t> &sdata = surface_tile[(size_t)p_level];
	return Color(
			(float)sdata[idx] / 255.0f,
			(float)sdata[idx + 1] / 255.0f,
			(float)sdata[idx + 2] / 255.0f,
			(float)sdata[idx + 3] / 255.0f);
}

Vector4 GigantTerrain::get_layer3_control(int64_t p_level) const {
	ERR_FAIL_COND_V(p_level < 0 || p_level >= level_count, Vector4());
	if (materials[(size_t)p_level].is_null()) {
		return Vector4();
	}
	return materials[(size_t)p_level]->get_shader_parameter("u_layer3_control");
}

int64_t GigantTerrain::get_level_count() const {
	return level_count;
}

void GigantTerrain::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_city_color_atlas", "atlas"), &GigantTerrain::set_city_color_atlas);
	ClassDB::bind_method(D_METHOD("set_city_color_blend", "weight"), &GigantTerrain::set_city_color_blend);
	ClassDB::bind_method(D_METHOD("setup", "world_seed", "shader", "height", "level_count",
					"cam_chunk_x", "cam_chunk_z", "cam_offset"),
			&GigantTerrain::setup);
	ClassDB::bind_method(D_METHOD("set_camera_global", "chunk_x", "chunk_z", "offset"),
			&GigantTerrain::set_camera_global);
	ClassDB::bind_method(D_METHOD("update_horizon", "requested_radius_m", "keep_ground_detail"),
			&GigantTerrain::update_horizon);
	ClassDB::bind_method(D_METHOD("on_origin_shifted", "offset"), &GigantTerrain::on_origin_shifted);
	ClassDB::bind_method(D_METHOD("set_world_core", "core"), &GigantTerrain::set_world_core);
	ClassDB::bind_method(D_METHOD("set_regional_city_surface", "city", "enabled"),
			&GigantTerrain::set_regional_city_surface);
	ClassDB::bind_method(D_METHOD("clear_streamed_surface_control"), &GigantTerrain::clear_streamed_surface_control);
	ClassDB::bind_method(D_METHOD("apply_crater_changes", "impacts"), &GigantTerrain::apply_crater_changes);
	ClassDB::bind_method(D_METHOD("stamp_crater", "chunk_x", "chunk_z", "offset", "semi_a", "semi_b", "rotation_deg", "depth"),
			&GigantTerrain::stamp_crater);
	ClassDB::bind_method(D_METHOD("reset_heights"), &GigantTerrain::reset_heights);
	ClassDB::bind_method(D_METHOD("enable_surface_control", "enabled"), &GigantTerrain::enable_surface_control);
	ClassDB::bind_method(D_METHOD("is_surface_control_enabled"), &GigantTerrain::is_surface_control_enabled);
	ClassDB::bind_method(D_METHOD("set_chunk_surface_control", "chunk_x", "chunk_z", "surface_16x16", "urban_weight", "flush_now"),
			&GigantTerrain::set_chunk_surface_control, DEFVAL(false));
	ClassDB::bind_method(D_METHOD("clear_chunk_surface_control", "chunk_x", "chunk_z", "flush_now"),
			&GigantTerrain::clear_chunk_surface_control, DEFVAL(false));
	ClassDB::bind_method(D_METHOD("flush_surface_control"), &GigantTerrain::flush_surface_control);
	ClassDB::bind_method(D_METHOD("read_surface_slot", "level", "slot_x", "slot_z"),
			&GigantTerrain::read_surface_slot);
	ClassDB::bind_method(D_METHOD("get_layer3_control", "level"), &GigantTerrain::get_layer3_control);
	ClassDB::bind_method(D_METHOD("sample_height_global", "chunk_x", "chunk_z", "offset"),
			&GigantTerrain::sample_height_global);
	ClassDB::bind_method(D_METHOD("surface_height", "wx", "wz"), &GigantTerrain::surface_height);
	ClassDB::bind_method(D_METHOD("surface_spacing", "wx", "wz"), &GigantTerrain::surface_spacing);
	ClassDB::bind_method(D_METHOD("set_horizon_far", "distance"), &GigantTerrain::set_horizon_far);
	ClassDB::bind_method(D_METHOD("set_macro_blend", "blend"), &GigantTerrain::set_macro_blend);
	ClassDB::bind_method(D_METHOD("set_giant_shadow", "mask", "center", "u", "v", "strength"),
			&GigantTerrain::set_giant_shadow);
	ClassDB::bind_method(D_METHOD("set_relief_scale", "scale"), &GigantTerrain::set_relief_scale);
	ClassDB::bind_method(D_METHOD("set_relief_focus", "wx", "wz", "inner_m", "outer_m"),
			&GigantTerrain::set_relief_focus);
	ClassDB::bind_method(D_METHOD("get_relief_scale"), &GigantTerrain::get_relief_scale);
	ClassDB::bind_method(D_METHOD("is_initialized"), &GigantTerrain::is_initialized);
	ClassDB::bind_method(D_METHOD("get_base_level"), &GigantTerrain::get_base_level);
	ClassDB::bind_method(D_METHOD("read_slot", "level", "slot_x", "slot_z"), &GigantTerrain::read_slot);
	ClassDB::bind_static_method("GigantTerrain", D_METHOD("slot_index", "world_cell"), &GigantTerrain::slot_index);
	ClassDB::bind_method(D_METHOD("get_level_stats", "level"), &GigantTerrain::get_level_stats);
	ClassDB::bind_method(D_METHOD("verify_consistency", "samples_per_level"), &GigantTerrain::verify_consistency);
	ClassDB::bind_method(D_METHOD("full_reindex_benchmark"), &GigantTerrain::full_reindex_benchmark);
	ClassDB::bind_method(D_METHOD("get_stats"), &GigantTerrain::get_stats);
	ClassDB::bind_method(D_METHOD("get_level_count"), &GigantTerrain::get_level_count);
}
