#include "gigant_clipmap.h"

#include "gigant_grid.h"

#include <godot_cpp/classes/array_mesh.hpp>
#include <godot_cpp/classes/geometry_instance3d.hpp>
#include <godot_cpp/classes/mesh.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/core/memory.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_string_array.hpp>

#include <chrono>
#include <cmath>
#include <cstring>

using namespace godot;

namespace {
// 每级纹素边长（129x129，128 格）。
constexpr int64_t TEX_N = GigantClipmapTerrain::CELLS_PER_SIDE + 1;

int64_t steady_elapsed_usec(std::chrono::steady_clock::time_point p_start) {
	const auto now = std::chrono::steady_clock::now();
	const auto d = std::chrono::duration_cast<std::chrono::microseconds>(now - p_start);
	return d.count();
}

String _i(int64_t p_v) {
	return String::num_int64(p_v);
}

String _f(double p_v) {
	return String::num(p_v, 4);
}
} // namespace

int64_t GigantClipmapTerrain::_floor_div(int64_t p_a, int64_t p_b) {
	int64_t q = p_a / p_b;
	int64_t r = p_a % p_b;
	if (r != 0 && ((r < 0) != (p_b < 0))) {
		q -= 1;
	}
	return q;
}

int64_t GigantClipmapTerrain::_snap64(double p_global_m) {
	// 取整到最近 64 m（区块格）：floor((g + 32) / 64) * 64。相机与 C 的偏差 <= 32 m。
	const int64_t g = (int64_t)std::floor(p_global_m);
	return CHUNK_M * _floor_div(g + CHUNK_M / 2, CHUNK_M);
}

double GigantClipmapTerrain::_base_height(double p_gx, double p_gz) const {
	// base = 5.0 * noise(lattice 8m) + 2.0 * noise(lattice 32m)（ADR-14 §3.2）。
	// 分解到 ADR-08 标准形后走 GigantLatticeNoise 公开 API（与 GDScript 交叉核对同一路径）。
	const int64_t gx = (int64_t)std::floor(p_gx);
	const int64_t gz = (int64_t)std::floor(p_gz);
	const int64_t cx = _floor_div(gx, CHUNK_M);
	const int64_t cz = _floor_div(gz, CHUNK_M);
	const float off_x = (float)(p_gx - (double)(cx * CHUNK_M));
	const float off_z = (float)(p_gz - (double)(cz * CHUNK_M));
	const float h1 = noise->sample_global_2d(cx, cz, off_x, off_z, OCT1_SCALE);
	const float h2 = noise->sample_global_2d(cx, cz, off_x, off_z, OCT2_SCALE);
	return (double)h1 * OCT1_AMP + (double)h2 * OCT2_AMP;
}

double GigantClipmapTerrain::_crater_delta(const Crater &p_c, double p_gx, double p_gz) const {
	// 椭圆 raised-cosine 凹陷（局部坐标系旋转到陨坑朝向后按半轴归一化）。
	const double dx = p_gx - p_c.cx;
	const double dz = p_gz - p_c.cz;
	const double lx = dx * p_c.cos_r + dz * p_c.sin_r;
	const double lz = -dx * p_c.sin_r + dz * p_c.cos_r;
	const double ex = lx / p_c.semi_a;
	const double ez = lz / p_c.semi_b;
	const double e = std::sqrt(ex * ex + ez * ez);
	if (e >= 1.0) {
		return 0.0;
	}
	return -p_c.depth * 0.5 * (1.0 + std::cos(Math::PI * e));
}

float GigantClipmapTerrain::_eval_height(double p_gx, double p_gz) const {
	double h = _base_height(p_gx, p_gz);
	for (const Crater &c : craters) {
		h += _crater_delta(c, p_gx, p_gz);
	}
	return (float)h;
}

Vector3 GigantClipmapTerrain::_center_local() const {
	// C 的 Godot 局部坐标（整数偏移下精确表示；ADR-14 §3.5）。
	return Vector3((float)((double)center_gx - (double)(origin_chunk_x * CHUNK_M) - origin_off_x), 0.0f,
			(float)((double)center_gz - (double)(origin_chunk_z * CHUNK_M) - origin_off_z));
}

void GigantClipmapTerrain::_update_node_position(int64_t p_level) {
	ERR_FAIL_COND(p_level < 0 || p_level >= LEVEL_COUNT);
	nodes[(size_t)p_level]->set_position(_center_local());
}

void GigantClipmapTerrain::_publish_tile(int64_t p_level) {
	// tile（CPU 权威 float32）→ Image R32F → ImageTexture（首建 create_from_image / 后续 update），
	// 并把材质 u_height 指到有效纹理（构建期纹理未创建时先置占位）。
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

void GigantClipmapTerrain::_regen_tile(int64_t p_level) {
	// 全量重算该级瓦片（重索引路径，ADR-14 §3.2；PoC 不做 toroidal 增量）。
	const int64_t s = _spacing(p_level);
	const double wx = (double)_tile_origin_gx(p_level);
	const double wz = (double)_tile_origin_gz(p_level);
	std::vector<float> &data = tile[(size_t)p_level];
	int64_t i = 0;
	for (int64_t iz = 0; iz < TEX_N; iz++) {
		for (int64_t ix = 0; ix < TEX_N; ix++) {
			data[(size_t)i++] = _eval_height(wx + (double)(ix * s), wz + (double)(iz * s));
		}
	}
	_publish_tile(p_level);
}

void GigantClipmapTerrain::_build_level(int64_t p_level, const Ref<Shader> &p_shader) {
	// ---- 网格：L0 全方形；L1..L4 环形（孔 = 中央 64 格，孔缘与细级外缘精确重合，ADR-14 §3.1）----
	const int64_t s = _spacing(p_level);
	const double sd = _skirt_depth(p_level);
	const bool ring = p_level > 0;

	// 顶点索引表（环级的孔内顶点不分配）。
	std::vector<int32_t> grid((size_t)(TEX_N * TEX_N), -1);
	std::vector<Vector3> positions;
	positions.reserve((size_t)(TEX_N * TEX_N));
	const auto vert_exists = [&](int64_t ix, int64_t iz) -> bool {
		if (!ring) {
			return true;
		}
		// 孔：顶点 ix/iz ∈ [32,96]（65x65）；严格内部（[33,95]²）才剔除。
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

	// 四边形（环级跳过孔内 cell），绕序 (00,01,11) / (00,11,10) → 面法线 +Y（cull_back 正面朝上）。
	std::vector<int32_t> indices;
	indices.reserve((size_t)(2 * 128 * 128 - (ring ? 2 * 64 * 64 : 0)));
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

	// 裙边：边界闭环遍历，每段 (a,b,b2)/(a,b2,a2)——外缘自上面看顺时针、孔缘朝孔内，法线恒朝材料外侧。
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
	// 外缘（自上面看顺时针）：下(+x) → 右(+z) → 上(−x) → 左(−z)。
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
		// 孔缘（朝孔内）：左(+z) → 上(+x) → 右(−z) → 下(−x)。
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
		nrm_arr.set((int64_t)i, Vector3(0.0f, 1.0f, 0.0f)); // 真实法线由片元导数计算。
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

	// ---- 材质：每级常量 uniform（uv 精确命中纹素中心；世界量零进入，ADR-14 §3.3）----
	Ref<ShaderMaterial> mat;
	mat.instantiate();
	mat->set_shader(p_shader);
	const double inv = 1.0 / (double)(TEX_N * s);
	const double half = ((double)CELLS_PER_SIDE / 2.0 + 0.5) / (double)TEX_N; // 64.5 / 129
	mat->set_shader_parameter("u_height", textures[(size_t)p_level]); // 占位；_publish_tile 建纹理后重设
	mat->set_shader_parameter("u_inv", Vector2((float)inv, (float)inv));
	mat->set_shader_parameter("u_half", Vector2((float)half, (float)half));
	mat->set_shader_parameter("u_albedo_a", Vector3(0.36, 0.44, 0.26));
	mat->set_shader_parameter("u_albedo_b", Vector3(0.46, 0.41, 0.35));
	materials[(size_t)p_level] = mat;

	Ref<ArrayMesh> mesh;
	mesh.instantiate();
	mesh->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, arrays);
	mesh->surface_set_material(0, mat);
	meshes[(size_t)p_level] = mesh;

	MeshInstance3D *mi = memnew(MeshInstance3D);
	mi->set_name(String("ClipmapL") + _i(p_level));
	mi->set_mesh(mesh);
	mi->set_cast_shadows_setting(GeometryInstance3D::SHADOW_CASTING_SETTING_OFF); // 红线 ③ 口径干净（ADR-14 §3.3.5）
	nodes[(size_t)p_level] = mi;
	add_child(mi);
	_update_node_position(p_level);
}

bool GigantClipmapTerrain::setup(int64_t p_world_seed, const Ref<Shader> &p_shader,
		int64_t p_cam_chunk_x, int64_t p_cam_chunk_z, const Vector3 &p_cam_offset) {
	if (initialized) {
		return false;
	}
	if (p_shader.is_null()) {
		ERR_FAIL_V_MSG(false, "GigantClipmapTerrain.setup: shader must not be null");
	}
	const int64_t n = LEVEL_COUNT;
	textures.resize((size_t)n);
	images.resize((size_t)n);
	tile.resize((size_t)n);
	nodes.resize((size_t)n);
	materials.resize((size_t)n);
	meshes.resize((size_t)n);

	noise.instantiate();
	noise->set_world_seed(p_world_seed);

	int64_t cx = p_cam_chunk_x;
	int64_t cz = p_cam_chunk_z;
	double ox = p_cam_offset.x;
	double oz = p_cam_offset.z;
	gigant::grid::normalize(cx, cz, ox, oz);
	center_gx = _snap64((double)cx * CHUNK_M + ox);
	center_gz = _snap64((double)cz * CHUNK_M + oz);
	// origin 初始 (0,0,0)（与新建 GigantFloatingOrigin 的默认状态一致，ADR-14 §3.5）。
	origin_chunk_x = 0;
	origin_chunk_z = 0;
	origin_off_x = 0.0;
	origin_off_z = 0.0;

	for (int64_t l = 0; l < n; l++) {
		tile[(size_t)l].resize((size_t)(TEX_N * TEX_N), 0.0f);
	}
	for (int64_t l = 0; l < n; l++) {
		_build_level(l, p_shader);
	}
	const auto t0 = std::chrono::steady_clock::now();
	for (int64_t l = 0; l < n; l++) {
		_regen_tile(l);
	}
	regens += 1;
	total_regen_usec += steady_elapsed_usec(t0);

	initialized = true;
	return true;
}

Dictionary GigantClipmapTerrain::set_camera_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) {
	Dictionary out;
	if (!initialized) {
		out["recentred"] = false;
		out["error"] = "not initialized";
		return out;
	}
	int64_t cx = p_chunk_x;
	int64_t cz = p_chunk_z;
	double ox = p_offset.x;
	double oz = p_offset.z;
	gigant::grid::normalize(cx, cz, ox, oz);
	const int64_t new_cx = _snap64((double)cx * CHUNK_M + ox);
	const int64_t new_cz = _snap64((double)cz * CHUNK_M + oz);
	if (new_cx == center_gx && new_cz == center_gz) {
		return _camera_report(false, 0);
	}
	const auto t0 = std::chrono::steady_clock::now();
	center_gx = new_cx;
	center_gz = new_cz;
	for (int64_t l = 0; l < LEVEL_COUNT; l++) {
		_regen_tile(l);
		_update_node_position(l);
	}
	const int64_t us = steady_elapsed_usec(t0);
	regens += 1;
	total_regen_usec += us;
	return _camera_report(true, us);
}

Dictionary GigantClipmapTerrain::_camera_report(bool p_recentred, int64_t p_regen_usec) const {
	Dictionary out;
	out["recentred"] = p_recentred;
	out["regen_usec"] = p_regen_usec;
	out["regen_levels"] = p_recentred ? LEVEL_COUNT : 0;
	out["center_chunk_x"] = _floor_div(center_gx, CHUNK_M);
	out["center_chunk_z"] = _floor_div(center_gz, CHUNK_M);
	out["center_offset"] = Vector3(0.0f, 0.0f, 0.0f); // C 恒为区块角点（64 的倍数）
	out["regen_count_total"] = regens;
	return out;
}

Dictionary GigantClipmapTerrain::stamp_crater(int64_t p_chunk_x, int64_t p_chunk_z, const Vector2 &p_offset,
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
			"GigantClipmapTerrain.stamp_crater: semi axes must be positive");
	const auto t0 = std::chrono::steady_clock::now();

	int64_t cx = p_chunk_x;
	int64_t cz = p_chunk_z;
	double ox = p_offset.x;
	double oz = p_offset.y; // Vector2: (x, z)
	gigant::grid::normalize(cx, cz, ox, oz);

	Crater c;
	c.cx = (double)cx * CHUNK_M + ox;
	c.cz = (double)cz * CHUNK_M + oz;
	c.semi_a = p_semi_a;
	c.semi_b = p_semi_b;
	const double rad = Math::deg_to_rad(p_rotation_deg);
	c.cos_r = std::cos(rad);
	c.sin_r = std::sin(rad);
	c.depth = p_depth;
	c.reach = p_semi_a > p_semi_b ? p_semi_a : p_semi_b;
	craters.push_back(c);

	// 各级受影响纹素 AABB → 仅重算 AABB 内纹素（局部写）→ 纹理发布（ADR-14 §3.4）。
	int64_t touched_total = 0;
	int64_t levels_updated = 0;
	for (int64_t l = 0; l < LEVEL_COUNT; l++) {
		const int64_t s = _spacing(l);
		const double wx = (double)_tile_origin_gx(l);
		const double wz = (double)_tile_origin_gz(l);
		const int64_t ix_min = Math::clamp((int64_t)std::ceil((c.cx - c.reach - wx) / (double)s), (int64_t)0, TEX_N - 1);
		const int64_t ix_max = Math::clamp((int64_t)std::floor((c.cx + c.reach - wx) / (double)s), (int64_t)0, TEX_N - 1);
		const int64_t iz_min = Math::clamp((int64_t)std::ceil((c.cz - c.reach - wz) / (double)s), (int64_t)0, TEX_N - 1);
		const int64_t iz_max = Math::clamp((int64_t)std::floor((c.cz + c.reach - wz) / (double)s), (int64_t)0, TEX_N - 1);
		if (ix_min > ix_max || iz_min > iz_max) {
			continue; // 陨坑影响域与该级瓦片无交集（如陨坑贴瓦片边角）。
		}
		int64_t touched = 0;
		std::vector<float> &data = tile[(size_t)l];
		for (int64_t iz = iz_min; iz <= iz_max; iz++) {
			for (int64_t ix = ix_min; ix <= ix_max; ix++) {
				data[(size_t)(iz * TEX_N + ix)] = _eval_height(wx + (double)(ix * s), wz + (double)(iz * s));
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

	const int64_t us = steady_elapsed_usec(t0);
	stamps += 1;
	total_stamp_usec += us;
	out["elapsed_usec"] = us;
	out["touched_texels"] = touched_total;
	out["levels_updated"] = levels_updated;
	out["crater_index"] = (int64_t)craters.size() - 1;
	out["center_chunk_x"] = cx;
	out["center_chunk_z"] = cz;
	out["center_offset"] = Vector3((float)ox, 0.0f, (float)oz);
	return out;
}

Dictionary GigantClipmapTerrain::reset_heights() {
	Dictionary out;
	if (!initialized) {
		out["error"] = "not initialized";
		return out;
	}
	const auto t0 = std::chrono::steady_clock::now();
	craters.clear();
	for (int64_t l = 0; l < LEVEL_COUNT; l++) {
		_regen_tile(l);
	}
	const int64_t us = steady_elapsed_usec(t0);
	regens += 1;
	total_regen_usec += us;
	out["elapsed_usec"] = us;
	out["levels"] = LEVEL_COUNT;
	out["craters_remaining"] = (int64_t)craters.size();
	return out;
}

Dictionary GigantClipmapTerrain::on_origin_shifted(const Vector3 &p_offset) {
	Dictionary out;
	if (!initialized) {
		out["error"] = "not initialized";
		return out;
	}
	const auto t0 = std::chrono::steady_clock::now();
	// origin 全局推进 −offset（ADR-10：node_shift = −ref_local；本类层级节点同向同量平移）。
	// C/W_L 全局不变 → 纹理字节与着色器 uniform 按位不变（ADR-14 §3.5，基准断言对象）。
	const double ogx = (double)origin_chunk_x * CHUNK_M + origin_off_x - (double)p_offset.x;
	const double ogz = (double)origin_chunk_z * CHUNK_M + origin_off_z - (double)p_offset.z;
	origin_chunk_x = _floor_div((int64_t)std::floor(ogx), CHUNK_M);
	origin_chunk_z = _floor_div((int64_t)std::floor(ogz), CHUNK_M);
	origin_off_x = ogx - (double)(origin_chunk_x * CHUNK_M);
	origin_off_z = ogz - (double)(origin_chunk_z * CHUNK_M);
	for (int64_t l = 0; l < LEVEL_COUNT; l++) {
		_update_node_position(l);
	}
	origin_shifts += 1;
	out["elapsed_usec"] = steady_elapsed_usec(t0);
	out["shifted_nodes"] = LEVEL_COUNT;
	out["origin_chunk_x"] = origin_chunk_x;
	out["origin_chunk_z"] = origin_chunk_z;
	out["origin_offset"] = Vector3((float)origin_off_x, 0.0f, (float)origin_off_z);
	out["regen_count_total"] = regens; // 断言：平移零重索引（regens 不变）
	return out;
}

float GigantClipmapTerrain::sample_height_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) const {
	int64_t cx = p_chunk_x;
	int64_t cz = p_chunk_z;
	double ox = p_offset.x;
	double oz = p_offset.z;
	gigant::grid::normalize(cx, cz, ox, oz);
	return _eval_height((double)cx * CHUNK_M + ox, (double)cz * CHUNK_M + oz);
}

float GigantClipmapTerrain::read_texel(int64_t p_level, int64_t p_ix, int64_t p_iz) const {
	ERR_FAIL_COND_V(p_level < 0 || p_level >= LEVEL_COUNT, 0.0f);
	ERR_FAIL_COND_V(p_ix < 0 || p_ix >= TEX_N || p_iz < 0 || p_iz >= TEX_N, 0.0f);
	return tile[(size_t)p_level][(size_t)(p_iz * TEX_N + p_ix)];
}

Dictionary GigantClipmapTerrain::texel_global_pos(int64_t p_level, int64_t p_ix, int64_t p_iz) const {
	Dictionary out;
	ERR_FAIL_COND_V(p_level < 0 || p_level >= LEVEL_COUNT, out);
	const int64_t s = _spacing(p_level);
	const int64_t gx = _tile_origin_gx(p_level) + p_ix * s;
	const int64_t gz = _tile_origin_gz(p_level) + p_iz * s;
	const int64_t chx = _floor_div(gx, CHUNK_M);
	const int64_t chz = _floor_div(gz, CHUNK_M);
	out["chunk_x"] = chx;
	out["chunk_z"] = chz;
	out["offset"] = Vector3((float)((double)gx - (double)(chx * CHUNK_M)), 0.0f,
			(float)((double)gz - (double)(chz * CHUNK_M)));
	return out;
}

Dictionary GigantClipmapTerrain::get_level_stats(int64_t p_level) const {
	Dictionary out;
	ERR_FAIL_COND_V(p_level < 0 || p_level >= LEVEL_COUNT, out);
	const int64_t s = _spacing(p_level);
	const bool ring = p_level > 0;
	const int64_t verts = ring ? (TEX_N * TEX_N - 63 * 63) + 512 + 256 : TEX_N * TEX_N + 512;
	const int64_t tris = ring
			? 2 * (CELLS_PER_SIDE * CELLS_PER_SIDE - 64 * 64) + 2 * 512 + 2 * 256
			: 2 * (CELLS_PER_SIDE * CELLS_PER_SIDE) + 2 * 512;
	out["level"] = p_level;
	out["spacing"] = s;
	out["extent"] = CELLS_PER_SIDE * s;
	out["texel_count"] = TEX_N * TEX_N;
	out["verts"] = verts;
	out["tris"] = tris;
	out["skirt_depth"] = _skirt_depth(p_level);
	out["tile_origin_chunk_x"] = _floor_div(_tile_origin_gx(p_level), CHUNK_M);
	out["tile_origin_chunk_z"] = _floor_div(_tile_origin_gz(p_level), CHUNK_M);
	out["node_pos_local"] = nodes[(size_t)p_level]->get_position();
	const double inv = 1.0 / (double)(TEX_N * s);
	const double half = ((double)CELLS_PER_SIDE / 2.0 + 0.5) / (double)TEX_N;
	out["u_inv"] = Vector2((float)inv, (float)inv);
	out["u_half"] = Vector2((float)half, (float)half);
	out["texture_bytes"] = TEX_N * TEX_N * 4;
	return out;
}

Dictionary GigantClipmapTerrain::verify_grid() const {
	Dictionary out;
	PackedStringArray errors;
	int64_t checks = 0;

	const auto fail = [&](const String &p_msg) { errors.push_back(p_msg); };

	for (int64_t l = 0; l < LEVEL_COUNT; l++) {
		const int64_t s = _spacing(l);
		const bool ring = l > 0;

		// 1) 瓦片原点：区块对齐 + 与 C 的关系。
		const int64_t wx = _tile_origin_gx(l);
		const int64_t wz = _tile_origin_gz(l);
		checks += 2;
		if (wx % CHUNK_M != 0 || wz % CHUNK_M != 0) {
			fail(String("L") + _i(l) + " tile origin not chunk-aligned: (" + _i(wx) + "," + _i(wz) + ")");
		}
		if (wx != center_gx - 64 * s || wz != center_gz - 64 * s) {
			fail(String("L") + _i(l) + " tile origin != C - 64s");
		}

		// 2) 纹理与 CPU 数据尺寸。
		checks += 1;
		if (images[(size_t)l].is_valid()) {
			if (images[(size_t)l]->get_width() != (int32_t)TEX_N || images[(size_t)l]->get_height() != (int32_t)TEX_N
					|| images[(size_t)l]->get_format() != Image::FORMAT_RF) {
				fail(String("L") + _i(l) + " image is not 129x129 R32F");
			}
		} else {
			fail(String("L") + _i(l) + " image missing");
		}

		// 3) 网格内容回读：顶点数/三角数/绕序/网格对齐/裙边。
		checks += 4;
		if (meshes[(size_t)l].is_valid()) {
			const Array arrays = meshes[(size_t)l]->surface_get_arrays(0);
			const PackedVector3Array pos = arrays[Mesh::ARRAY_VERTEX];
			const PackedInt32Array idx = arrays[Mesh::ARRAY_INDEX];
			// 顶点数公式：L0 = 129² + 外裙 512；环级 = (129² − 63²) + 外裙 512 + 孔裙 256。
			const int64_t expect_verts = ring ? (TEX_N * TEX_N - 63 * 63) + 512 + 256 : TEX_N * TEX_N + 512;
			// 三角数公式：面片 2×(128² − (环级 64²)) + 外裙 1024 + (环级孔裙 512)。
			const int64_t expect_tris = 2 * (CELLS_PER_SIDE * CELLS_PER_SIDE - (ring ? 64 * 64 : 0)) + 2 * 512
					+ (ring ? 2 * 256 : 0);
			if ((int64_t)pos.size() != expect_verts) {
				fail(String("L") + _i(l) + " verts " + _i((int64_t)pos.size()) + " != formula "
						+ _i(expect_verts));
			}
			if ((int64_t)idx.size() != expect_tris * 3) {
				fail(String("L") + _i(l) + " index count " + _i((int64_t)idx.size()) + " != "
						+ _i(expect_tris * 3));
			}
			if ((int64_t)idx.size() >= 3) {
				// 首面绕序：面法线必须 +Y（cull_back 正面朝上）。
				const Vector3 pa = pos[idx[0]];
				const Vector3 pb = pos[idx[1]];
				const Vector3 pc = pos[idx[2]];
				if ((pb - pa).cross(pc - pa).y <= 0.0f) {
					fail(String("L") + _i(l) + " first face not +Y winding");
				}
			}
			// 网格对齐：抽样顶点必须是 s 的整数倍且 y ∈ {0, −skirt_depth}。
			const double sd = _skirt_depth(l);
			bool grid_ok = true;
			for (int64_t i = 0; i < (int64_t)pos.size(); i += 97) {
				const Vector3 v = pos[i];
				const double ay = std::abs((double)v.y);
				const bool ok_y = (ay < 1e-4) || (v.y < 0.0f && std::abs(ay - sd) < 1e-4);
				if (!ok_y || std::abs(std::fmod((double)v.x, (double)s)) > 1e-4
						|| std::abs(std::fmod((double)v.z, (double)s)) > 1e-4) {
					fail(String("L") + _i(l) + " vertex " + _i(i) + " off-grid: ("
							+ _f(v.x) + ", " + _f(v.y) + ", " + _f(v.z) + ")");
					grid_ok = false;
					break;
				}
			}
			if (!grid_ok) {
				// 已记录错误，继续下一级。
			}
		} else {
			fail(String("L") + _i(l) + " mesh missing");
		}

		// 4) 材质常量（mediump 规避的不变量，ADR-14 §3.3）。
		checks += 2;
		if (materials[(size_t)l].is_valid()) {
			const double inv = 1.0 / (double)(TEX_N * s);
			const double half = ((double)CELLS_PER_SIDE / 2.0 + 0.5) / (double)TEX_N;
			const Vector2 inv_ref2 = Vector2((float)inv, (float)inv);
			const Vector2 half_ref2 = Vector2((float)half, (float)half);
			const Vector2 inv_got = materials[(size_t)l]->get_shader_parameter("u_inv");
			const Vector2 half_got = materials[(size_t)l]->get_shader_parameter("u_half");
			if (inv_got != inv_ref2 || half_got != half_ref2) {
				fail(String("L") + _i(l) + " shader constants mismatch");
			}
		} else {
			fail(String("L") + _i(l) + " material missing");
		}

		// 5) 节点位置 = C − origin_global（整数偏移下精确相等）。
		checks += 1;
		const Vector3 expect_pos = _center_local();
		const Vector3 got_pos = nodes[(size_t)l]->get_position();
		if (got_pos != expect_pos) {
			fail(String("L") + _i(l) + " node pos (" + _f(got_pos.x) + ", " + _f(got_pos.z) + ") != C-local ("
					+ _f(expect_pos.x) + ", " + _f(expect_pos.z) + ")");
		}

		// 6) 纹素数据：全量有限 + 抽样重算一致（容差 = R32F 存储舍入级）。
		checks += 2;
		const std::vector<float> &data = tile[(size_t)l];
		bool all_finite = true;
		for (float v : data) {
			if (!std::isfinite(v)) {
				all_finite = false;
				break;
			}
		}
		if (!all_finite) {
			fail(String("L") + _i(l) + " tile contains non-finite height");
		}
		const double wxf = (double)wx;
		const double wzf = (double)wz;
		for (int64_t k = 0; k < 64; k++) {
			const int64_t ix = (k * 37) % TEX_N; // 确定性抽样（覆盖角/边/内部）
			const int64_t iz = (k * 53) % TEX_N;
			const double expect = (double)_eval_height(wxf + (double)(ix * s), wzf + (double)(iz * s));
			const float got = data[(size_t)(iz * TEX_N + ix)];
			if (std::abs((double)got - expect) > 1e-5) {
				fail(String("L") + _i(l) + " texel (" + _i(ix) + "," + _i(iz) + ") " + _f(got)
						+ " != recompute " + _f(expect));
				break;
			}
		}
	}

	out["ok"] = errors.is_empty();
	out["checks"] = checks;
	out["errors"] = errors;
	out["levels"] = LEVEL_COUNT;
	out["texel_side"] = TEX_N;
	out["center_chunk_x"] = _floor_div(center_gx, CHUNK_M);
	out["center_chunk_z"] = _floor_div(center_gz, CHUNK_M);
	return out;
}

Dictionary GigantClipmapTerrain::get_stats() const {
	Dictionary out;
	out["levels"] = LEVEL_COUNT;
	out["cells_per_side"] = CELLS_PER_SIDE;
	out["oct1_scale"] = OCT1_SCALE;
	out["oct1_amp"] = OCT1_AMP;
	out["oct2_scale"] = OCT2_SCALE;
	out["oct2_amp"] = OCT2_AMP;
	out["stamps"] = stamps;
	out["regens"] = regens;
	out["origin_shifts"] = origin_shifts;
	out["craters"] = (int64_t)craters.size();
	out["total_stamp_usec"] = total_stamp_usec;
	out["total_regen_usec"] = total_regen_usec;
	out["world_seed"] = noise.is_valid() ? noise->get_world_seed() : 0;
	// 顶点/三角总量（构建公式，ADR-14 §3.1）。
	const int64_t l0_verts = TEX_N * TEX_N + 512;
	const int64_t ring_verts = (TEX_N * TEX_N - 63 * 63) + 512 + 256;
	const int64_t l0_tris = 2 * (CELLS_PER_SIDE * CELLS_PER_SIDE) + 2 * 512;
	const int64_t ring_tris = 2 * (CELLS_PER_SIDE * CELLS_PER_SIDE - 64 * 64) + 2 * 512 + 2 * 256;
	out["vertices"] = l0_verts + (LEVEL_COUNT - 1) * ring_verts;
	out["triangles"] = l0_tris + (LEVEL_COUNT - 1) * ring_tris;
	out["draw_calls"] = LEVEL_COUNT; // 每级 1 个 MeshInstance3D / 1 surface
	out["vram_bytes"] = LEVEL_COUNT * TEX_N * TEX_N * 4;
	return out;
}

int64_t GigantClipmapTerrain::get_level_count() const {
	return LEVEL_COUNT;
}

void GigantClipmapTerrain::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "world_seed", "shader", "cam_chunk_x", "cam_chunk_z", "cam_offset"),
			&GigantClipmapTerrain::setup);
	ClassDB::bind_method(D_METHOD("set_camera_global", "chunk_x", "chunk_z", "offset"),
			&GigantClipmapTerrain::set_camera_global);
	ClassDB::bind_method(D_METHOD("stamp_crater", "chunk_x", "chunk_z", "offset", "semi_a", "semi_b", "rotation_deg", "depth"),
			&GigantClipmapTerrain::stamp_crater);
	ClassDB::bind_method(D_METHOD("reset_heights"), &GigantClipmapTerrain::reset_heights);
	ClassDB::bind_method(D_METHOD("on_origin_shifted", "offset"), &GigantClipmapTerrain::on_origin_shifted);
	ClassDB::bind_method(D_METHOD("sample_height_global", "chunk_x", "chunk_z", "offset"),
			&GigantClipmapTerrain::sample_height_global);
	ClassDB::bind_method(D_METHOD("read_texel", "level", "ix", "iz"), &GigantClipmapTerrain::read_texel);
	ClassDB::bind_method(D_METHOD("texel_global_pos", "level", "ix", "iz"), &GigantClipmapTerrain::texel_global_pos);
	ClassDB::bind_method(D_METHOD("get_level_stats", "level"), &GigantClipmapTerrain::get_level_stats);
	ClassDB::bind_method(D_METHOD("verify_grid"), &GigantClipmapTerrain::verify_grid);
	ClassDB::bind_method(D_METHOD("get_stats"), &GigantClipmapTerrain::get_stats);
	ClassDB::bind_method(D_METHOD("get_level_count"), &GigantClipmapTerrain::get_level_count);
}
