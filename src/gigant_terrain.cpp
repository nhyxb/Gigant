#include "gigant_terrain.h"

#include "gigant_grid.h"

#include <godot_cpp/classes/array_mesh.hpp>
#include <godot_cpp/classes/geometry_instance3d.hpp>
#include <godot_cpp/classes/mesh.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/core/memory.hpp>
#include <godot_cpp/variant/array.hpp>

#include <chrono>
#include <cmath>
#include <cstring>

using namespace godot;

namespace {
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
}

void GigantTerrain::_update_wrap_uniform(int64_t p_level) {
	// u_wrap = S mod 129（整数 ∈ [0,128]，fp16 精确；着色器端 mod(k+u_wrap,129)）。
	const int64_t wrap_x = slot_index(_start_cell_x(p_level));
	const int64_t wrap_z = slot_index(_start_cell_z(p_level));
	if (materials[(size_t)p_level].is_valid()) {
		materials[(size_t)p_level]->set_shader_parameter("u_wrap",
				Vector2((float)(double)wrap_x, (float)(double)wrap_z));
	}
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
}

void GigantTerrain::_full_regen_level(int64_t p_level) {
	// 全量重算该级窗口（初始烘焙 / reset / 瞬移退化路径）。
	const int64_t s = _spacing(p_level);
	const int64_t start_x = _start_cell_x(p_level);
	const int64_t start_z = _start_cell_z(p_level);
	std::vector<float> &data = tile[(size_t)p_level];
	for (int64_t cz = 0; cz < TEX_N; cz++) {
		const int64_t wz = start_z + cz;
		const double world_z = (double)(wz * s);
		for (int64_t cx = 0; cx < TEX_N; cx++) {
			const int64_t wx = start_x + cx;
			data[(size_t)(slot_index(wz) * TEX_N + slot_index(wx))] =
					height->sample_world((double)(wx * s), world_z);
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
			indices.push_back(i00);
			indices.push_back(i01);
			indices.push_back(i11);
			indices.push_back(i00);
			indices.push_back(i11);
			indices.push_back(i10);
		}
	}

	// 裙边闭环（外缘自上面看顺时针；孔缘朝孔内——法线恒朝材料外侧，同 PoC-04）。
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
			indices.push_back(b);
			indices.push_back(bottom[k2]);
			indices.push_back(a);
			indices.push_back(bottom[k2]);
			indices.push_back(bottom[k]);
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
		nrm_arr.set((int64_t)i, Vector3(0.0f, 1.0f, 0.0f)); // 真实法线由片元导数计算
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
	// 4 层地表着色通道（layer3 = 路网/CraterStamp 预留扩展，当前恒 0 权重）。
	mat->set_shader_parameter("u_layer0_albedo", Vector3(0.34, 0.44, 0.24)); // 河谷草甸/浅滩
	mat->set_shader_parameter("u_layer1_albedo", Vector3(0.47, 0.40, 0.28)); // 丘陵台地
	mat->set_shader_parameter("u_layer2_albedo", Vector3(0.42, 0.39, 0.36)); // 山脊岩
	mat->set_shader_parameter("u_layer3_albedo", Vector3(0.24, 0.22, 0.20)); // 路网/贴花扩展占位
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
	}
	for (int64_t l = 0; l < level_count; l++) {
		_build_level(l, p_shader);
	}
	const auto t0 = std::chrono::steady_clock::now();
	for (int64_t l = 0; l < level_count; l++) {
		_full_regen_level(l);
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

		const auto recompute_cell = [&](int64_t p_wx, int64_t p_wz) {
			data[(size_t)(slot_index(p_wz) * TEX_N + slot_index(p_wx))] =
					height->sample_world((double)(p_wx * s), (double)(p_wz * s));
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
	for (int64_t l = 0; l < level_count; l++) {
		_update_node_position(l);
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
						height->sample_world((double)(wx * s), (double)(wz * s));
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
			const float expect = height->sample_world((double)(wx * s), (double)(wz * s));
			checked++;
			if (got != expect) { // 按位一致合同（同一求值路径，必须精确相等）
				mismatched++;
				if (errors.size() < 8) {
					errors.push_back(String("L") + _i(l) + " cell (" + _i(wx) + "," + _i(wz) + ") stored "
							+ String::num(got, 6) + " != recompute " + String::num(expect, 6));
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
						height->sample_world((double)(wx * s), (double)(wz * s));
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
	out["cells_per_side"] = CELLS_PER_SIDE;
	out["world_seed"] = height.is_valid() ? height->get_world_seed() : 0;
	out["terrain_height_version"] = GigantTerrainHeight::TERRAIN_HEIGHT_VERSION;
	out["scrolls"] = scrolls;
	out["full_regens"] = full_regens;
	out["origin_shifts"] = origin_shifts;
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
	return out;
}

int64_t GigantTerrain::get_level_count() const {
	return level_count;
}

void GigantTerrain::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "world_seed", "shader", "height", "level_count",
					"cam_chunk_x", "cam_chunk_z", "cam_offset"),
			&GigantTerrain::setup);
	ClassDB::bind_method(D_METHOD("set_camera_global", "chunk_x", "chunk_z", "offset"),
			&GigantTerrain::set_camera_global);
	ClassDB::bind_method(D_METHOD("on_origin_shifted", "offset"), &GigantTerrain::on_origin_shifted);
	ClassDB::bind_method(D_METHOD("stamp_crater", "chunk_x", "chunk_z", "offset", "semi_a", "semi_b", "rotation_deg", "depth"),
			&GigantTerrain::stamp_crater);
	ClassDB::bind_method(D_METHOD("reset_heights"), &GigantTerrain::reset_heights);
	ClassDB::bind_method(D_METHOD("sample_height_global", "chunk_x", "chunk_z", "offset"),
			&GigantTerrain::sample_height_global);
	ClassDB::bind_method(D_METHOD("read_slot", "level", "slot_x", "slot_z"), &GigantTerrain::read_slot);
	ClassDB::bind_static_method("GigantTerrain", D_METHOD("slot_index", "world_cell"), &GigantTerrain::slot_index);
	ClassDB::bind_method(D_METHOD("get_level_stats", "level"), &GigantTerrain::get_level_stats);
	ClassDB::bind_method(D_METHOD("verify_consistency", "samples_per_level"), &GigantTerrain::verify_consistency);
	ClassDB::bind_method(D_METHOD("full_reindex_benchmark"), &GigantTerrain::full_reindex_benchmark);
	ClassDB::bind_method(D_METHOD("get_stats"), &GigantTerrain::get_stats);
	ClassDB::bind_method(D_METHOD("get_level_count"), &GigantTerrain::get_level_count);
}
