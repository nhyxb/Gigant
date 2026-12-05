#include "gigant_city_renderer.h"

#include "gigant_city.h"
#include "gigant_grid.h"

#include <godot_cpp/classes/array_mesh.hpp>
#include <godot_cpp/classes/geometry_instance3d.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/core/math.hpp>
#include <godot_cpp/core/memory.hpp>
#include <godot_cpp/variant/aabb.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_int64_array.hpp>
#include <godot_cpp/variant/packed_string_array.hpp>
#include <godot_cpp/variant/vector2.hpp>

#include <algorithm>
#include <unordered_set>
#include <chrono>
#include <cmath>

using namespace godot;

namespace {
constexpr int64_t CHUNK_M = gigant::grid::CHUNK_SIZE;
int64_t block_coord(int64_t chunk) {
	return (chunk - (chunk % 2 + 2) % 2) / 2;
}

constexpr double LOD_HYSTERESIS_M = 12.0;
constexpr double LOD_EVAL_MOVE_M = 16.0;
constexpr double LOD_FADE_SECONDS = 0.22;
constexpr size_t MAX_LOD_TRANSITIONS = 96;

double lod_band(int32_t p_tier, int32_t p_boundary) {
	return p_tier < 0 ? 0.0 : (p_tier <= p_boundary ? LOD_HYSTERESIS_M : -LOD_HYSTERESIS_M);
}

uint64_t splitmix64(uint64_t p_x) {
	p_x += 0x9E3779B97F4A7C15ULL;
	p_x = (p_x ^ (p_x >> 30)) * 0xBF58476D1CE4E5B9ULL;
	p_x = (p_x ^ (p_x >> 27)) * 0x94D049BB133111EBULL;
	return p_x ^ (p_x >> 31);
}
} // namespace

GigantCityRenderer::GigantCityRenderer() {
}

GigantCityRenderer::~GigantCityRenderer() {
}

void GigantCityRenderer::set_height_authority(const Ref<GigantTerrainHeight> &p_height) {
	height = p_height;
}

void GigantCityRenderer::configure_lod_distances(double p_lod0_m, double p_lod1_m, double p_lod2_m,
		bool p_lod1_cast_shadow) {
	ERR_FAIL_COND_MSG(p_lod0_m <= 0.0 || p_lod1_m < p_lod0_m || p_lod2_m < p_lod1_m,
			"GigantCityRenderer.configure_lod_distances: invalid LOD distance ordering");
	const bool shadow_changed = (lod1_cast_shadow != p_lod1_cast_shadow);
	lod0_m = p_lod0_m;
	lod1_m = p_lod1_m;
	lod2_m = p_lod2_m;
	lod1_cast_shadow = p_lod1_cast_shadow;
	if (shadow_changed) {
		for (const Archetype &arch : archetypes) {
			if (arch.kenney_triangles == 0 && arch.pool_ids[LOD_1] >= 0) {
				pools[(size_t)arch.pool_ids[LOD_1]].node->set_cast_shadows_setting(lod1_cast_shadow
						? GeometryInstance3D::SHADOW_CASTING_SETTING_ON
						: GeometryInstance3D::SHADOW_CASTING_SETTING_OFF);
			}
		}
	}
	lod_eval_valid = false;
}

void GigantCityRenderer::configure_kenney_lod(double p_shadow_m, double p_model_m,
		int64_t p_triangle_budget, int32_t p_shadow_passes) {
	ERR_FAIL_COND_MSG(p_shadow_m <= LOD_HYSTERESIS_M || p_model_m <= p_shadow_m + 2.0 * LOD_HYSTERESIS_M ||
			p_triangle_budget <= 0 || p_shadow_passes < 0, "GigantCityRenderer: invalid Kenney LOD limits");
	kenney_shadow_m = p_shadow_m;
	kenney_model_m = p_model_m;
	kenney_triangle_budget = p_triangle_budget;
	kenney_shadow_passes = p_shadow_passes;
	lod_eval_valid = false;
}

void GigantCityRenderer::configure_authored_full_models(double p_base_radius, double p_growth_per_tier,
		double p_stream_radius) {
	ERR_FAIL_COND(!std::isfinite(p_base_radius) || p_base_radius <= kenney_shadow_m ||
			!std::isfinite(p_growth_per_tier) || p_growth_per_tier < 0.0 ||
			!std::isfinite(p_stream_radius) || p_stream_radius <= p_base_radius);
	authored_full_model_base = p_base_radius;
	authored_full_model_step = p_growth_per_tier;
	authored_full_model_radius = p_base_radius;
	authored_stream_radius = p_stream_radius;
	lod_eval_valid = false;
}

void GigantCityRenderer::set_foundation_depth_m(double p_depth_m) {
	ERR_FAIL_COND_MSG(p_depth_m < 0.0, "GigantCityRenderer.set_foundation_depth_m: must be >= 0");
	foundation_depth_m = p_depth_m;
}

void GigantCityRenderer::set_palette_only(bool p_enabled) {
	if (palette_only == p_enabled) {
		return;
	}
	palette_only = p_enabled;
	lod_eval_valid = false;
	for (const Archetype &arch : archetypes) {
		if (arch.palette_lod2.is_valid() && arch.pool_ids[2] >= 0) {
			pools[(size_t)arch.pool_ids[2]].multimesh->set_mesh(p_enabled ? arch.palette_lod2 : arch.standard_lod2);
		}
	}
}

int64_t GigantCityRenderer::_create_pool_entry(const String &p_name, int32_t p_arch_id, int32_t p_lod_tier,
		const Ref<Mesh> &p_mesh, const Ref<Material> &p_override_mat, int64_t p_capacity,
		bool p_use_colors, bool p_cast_shadow) {
	ERR_FAIL_COND_V_MSG(p_mesh.is_null(), -1, "GigantCityRenderer._create_pool_entry: mesh must not be null");
	ERR_FAIL_COND_V_MSG(p_capacity < 1, -1, "GigantCityRenderer._create_pool_entry: capacity must be >= 1");

	Ref<MultiMesh> mm;
	mm.instantiate();
	mm->set_mesh(p_mesh);

	Ref<GigantMultiMeshPool> pool;
	pool.instantiate();
	if (!pool->attach_with_colors(mm, p_capacity, p_use_colors)) {
		return -1;
	}

	MultiMeshInstance3D *mmi = memnew(MultiMeshInstance3D);
	mmi->set_name(p_name);
	mmi->set_multimesh(mm);
	if (p_override_mat.is_valid()) {
		mmi->set_material_override(p_override_mat);
	}
	if (p_arch_id < gigant::CityLayout::MODEL_BASE || p_lod_tier < 0) {
		mmi->set_custom_aabb(AABB(Vector3(-12000.0f, -500.0f, -12000.0f), Vector3(24000.0f, 1500.0f, 24000.0f)));
	}
	mmi->set_cast_shadows_setting(p_cast_shadow
			? GeometryInstance3D::SHADOW_CASTING_SETTING_ON
			: GeometryInstance3D::SHADOW_CASTING_SETTING_OFF);
	mmi->set_visible(false);
	add_child(mmi);

	PoolEntry entry;
	entry.pool_id = (int64_t)pools.size();
	entry.arch_id = p_arch_id;
	entry.lod_tier = p_lod_tier;
	entry.node = mmi;
	entry.multimesh = mm;
	entry.pool = pool;
	entry.use_colors = p_use_colors;
	pools.push_back(entry);
	return entry.pool_id;
}

bool GigantCityRenderer::register_archetype(int64_t p_arch_id, int64_t p_zone_mask, int64_t p_min_floors,
		int64_t p_max_floors, const Vector3 &p_natural_size, const Color &p_proxy_color,
		const Ref<Mesh> &p_lod0, const Ref<Mesh> &p_lod1, const Ref<Mesh> &p_lod2,
		int64_t p_pool_capacity, const Ref<Mesh> &p_palette_lod2) {
	ERR_FAIL_COND_V_MSG(p_lod0.is_null(), false, "GigantCityRenderer.register_archetype: lod0 must not be null");
	ERR_FAIL_COND_V_MSG(p_pool_capacity < 1, false, "GigantCityRenderer.register_archetype: capacity < 1");

	Archetype arch;
	arch.arch_id = p_arch_id;
	arch.zone_mask = p_zone_mask;
	arch.min_floors = p_min_floors;
	arch.max_floors = p_max_floors;
	arch.natural_size = Vector3(
			std::max(p_natural_size.x, 1.0f),
			std::max(p_natural_size.y, 1.0f),
			std::max(p_natural_size.z, 1.0f));
	arch.proxy_color = p_proxy_color;

	const String prefix = String("Arch_") + String::num_int64(p_arch_id);
	const bool authored = p_arch_id >= gigant::CityLayout::MODEL_BASE;
	arch.pool_ids[0] = _create_pool_entry(prefix + String("_LOD0"), (int32_t)p_arch_id, LOD_0,
			p_lod0, Ref<Material>(), p_pool_capacity, authored, true);
	if (arch.pool_ids[0] < 0) {
		return false;
	}
	arch.fixed_authored_lod = authored && authored_full_model_radius > 0.0 && p_lod1.is_valid() && p_lod2.is_valid();
	if (p_lod1 == p_lod0 && (p_lod2.is_null() || arch.fixed_authored_lod) && kenney_triangle_budget > 0) {
		// The catalog supplies one indexed triangle surface for each Kenney model.
		const Ref<ArrayMesh> mesh = p_lod0;
		const Ref<ArrayMesh> mid = arch.fixed_authored_lod ? p_lod2 : p_lod1;
		if (mesh.is_valid() && mid.is_valid() && mesh->get_surface_count() == 1 && mid->get_surface_count() == 1) {
			arch.kenney_triangles = mesh->surface_get_array_index_len(0) / 3;
			arch.kenney_mid_triangles = mid->surface_get_array_index_len(0) / 3;
		}
	}
	if (p_lod1.is_valid() && p_lod1 != p_lod2 && (p_lod1 != p_lod0 || arch.kenney_triangles > 0)) {
		arch.pool_ids[1] = _create_pool_entry(prefix + String("_LOD1"), (int32_t)p_arch_id, LOD_1,
				p_lod1, Ref<Material>(), p_pool_capacity, authored, arch.kenney_triangles == 0 && lod1_cast_shadow);
	}
	if (p_lod2.is_valid() && p_lod2 != p_lod0) {
		arch.standard_lod2 = p_lod2;
		arch.palette_lod2 = p_palette_lod2;
		arch.pool_ids[2] = _create_pool_entry(prefix + String("_LOD2"), (int32_t)p_arch_id, LOD_2,
				palette_only && p_palette_lod2.is_valid() ? p_palette_lod2 : p_lod2,
				Ref<Material>(), p_pool_capacity, arch.fixed_authored_lod, false);
	}
	archetypes.push_back(arch);
	return true;
}

bool GigantCityRenderer::setup_shared_pools(const Ref<Mesh> &p_s0_far_mesh, const Ref<Material> &p_s0_far_mat,
		int64_t p_s0_far_cap, const Ref<Mesh> &p_s1_proxy_mesh, const Ref<Material> &p_s1_proxy_mat,
		int64_t p_s1_proxy_cap, const Ref<Mesh> &p_bridge_mesh, const Ref<Material> &p_bridge_mat,
		int64_t p_bridge_cap) {
	s0_far_pool_id = _create_pool_entry("S0FarBuildings", -1, LOD_S0_FAR,
			p_s0_far_mesh, p_s0_far_mat, p_s0_far_cap, true, false);
	s1_proxy_pool_id = _create_pool_entry("S1FarBlockProxies", -2, -1,
			p_s1_proxy_mesh, p_s1_proxy_mat, p_s1_proxy_cap, true, false);
	bridge_pool_id = _create_pool_entry("RiverBridgeProxies", -3, -1,
			p_bridge_mesh, p_bridge_mat, p_bridge_cap, false, false);
	return s0_far_pool_id >= 0 && s1_proxy_pool_id >= 0 && bridge_pool_id >= 0;
}

bool GigantCityRenderer::setup_ruin_pools(const Array &p_meshes, const Ref<Material> &p_material,
		int64_t p_capacity) {
	ERR_FAIL_COND_V_MSG(ruin_pool_ids.size() + p_meshes.size() > 4, false,
			"GigantCityRenderer.setup_ruin_pools: at most four ruin sets");
	ERR_FAIL_COND_V_MSG(p_capacity < 1, false, "GigantCityRenderer.setup_ruin_pools: capacity must be >= 1");
	for (int64_t i = 0; i < p_meshes.size(); ++i) {
		const Ref<Mesh> mesh = p_meshes[i];
		ERR_FAIL_COND_V_MSG(mesh.is_null(), false, "GigantCityRenderer.setup_ruin_pools: mesh must not be null");
		// Instance colours tint the vertex-colour fallback; the palette material ignores them.
		const int64_t id = _create_pool_entry("CollapsedBuildingRubble" + String::num_int64(i), -4, -1,
				mesh, p_material, p_capacity, true, false);
		ERR_FAIL_COND_V(id < 0, false);
		ruin_pool_ids.push_back(id);
	}
	return !ruin_pool_ids.empty();
}

int32_t GigantCityRenderer::_select_archetype(int64_t p_category, int64_t p_floors,
		uint64_t p_building_id) const {
	if (archetypes.empty()) {
		return -1;
	}
	int64_t zone_bit = ZONE_BIT_RESIDENTIAL;
	switch (p_category) {
		case GigantCityGenerator::CAT_CBD:
			zone_bit = ZONE_BIT_CBD;
			break;
		case GigantCityGenerator::CAT_COMMERCIAL:
			zone_bit = ZONE_BIT_COMMERCIAL;
			break;
		case GigantCityGenerator::CAT_INDUSTRIAL:
			zone_bit = ZONE_BIT_INDUSTRIAL;
			break;
		default:
			zone_bit = (p_floors <= 2) ? ZONE_BIT_SUBURB : ZONE_BIT_RESIDENTIAL;
			break;
	}

	std::vector<int32_t> strict_matches;
	std::vector<int32_t> zone_matches;
	for (size_t i = 0; i < archetypes.size(); i++) {
		const Archetype &a = archetypes[i];
		if ((a.zone_mask & zone_bit) != 0) {
			zone_matches.push_back((int32_t)i);
			if (p_floors >= a.min_floors && p_floors <= a.max_floors) {
				strict_matches.push_back((int32_t)i);
			}
		}
	}
	if (!strict_matches.empty()) {
		return strict_matches[p_building_id % strict_matches.size()];
	}
	if (!zone_matches.empty()) {
		return zone_matches[p_building_id % zone_matches.size()];
	}
	return (int32_t)(p_building_id % archetypes.size());
}

int32_t GigantCityRenderer::_choose_lod_tier(const Archetype &p_arch, double p_dist,
		int32_t p_current_tier) const {
	if (palette_only && p_arch.pool_ids[2] >= 0) {
		return LOD_2;
	}
	if (p_dist <= lod0_m + lod_band(p_current_tier, LOD_0)) {
		return LOD_0;
	}
	if (p_dist <= lod1_m + lod1_extension_m + lod_band(p_current_tier, LOD_1)) {
		if (p_arch.pool_ids[1] >= 0) {
			return LOD_1;
		}
		return p_arch.pool_ids[2] >= 0 ? LOD_2 : LOD_0;
	}
	if (p_dist <= lod2_m + lod2_extension_m + lod_band(p_current_tier, LOD_2) && p_arch.pool_ids[2] >= 0) {
		return LOD_2;
	}
	if (s0_far_pool_id >= 0) {
		return LOD_S0_FAR;
	}
	if (p_arch.pool_ids[2] >= 0) {
		return LOD_2;
	}
	return (p_arch.pool_ids[1] >= 0) ? LOD_1 : LOD_0;
}

int64_t GigantCityRenderer::_pool_for_tier(const Archetype &p_arch, int32_t p_tier) const {
	if (p_tier == LOD_0) {
		return p_arch.pool_ids[0];
	}
	if (p_tier == LOD_1 && p_arch.pool_ids[1] >= 0) {
		return p_arch.pool_ids[1];
	}
	if (p_tier == LOD_2 && p_arch.pool_ids[2] >= 0) {
		return p_arch.pool_ids[2];
	}
	return (s0_far_pool_id >= 0) ? s0_far_pool_id : p_arch.pool_ids[0];
}

Basis GigantCityRenderer::_basis_from_orient_and_scale(double p_orient_deg, const Vector3 &p_scale) {
	Vector3 cx(1.0f, 0.0f, 0.0f);
	Vector3 cy(0.0f, 1.0f, 0.0f);
	Vector3 cz(0.0f, 0.0f, 1.0f);
	const double heading = std::fmod(p_orient_deg + 360.0, 360.0);
	if (heading != 0.0 && heading != 90.0 && heading != 180.0 && heading != 270.0) {
		return Basis(Vector3(0, 1, 0), Math::deg_to_rad(heading)).scaled_local(p_scale);
	}
	switch (int(heading)) {
		case 90:
			cx = Vector3(0.0f, 0.0f, -1.0f);
			cz = Vector3(1.0f, 0.0f, 0.0f);
			break;
		case 180:
			cx = Vector3(-1.0f, 0.0f, 0.0f);
			cz = Vector3(0.0f, 0.0f, -1.0f);
			break;
		case 270:
			cx = Vector3(0.0f, 0.0f, 1.0f);
			cz = Vector3(-1.0f, 0.0f, 0.0f);
			break;
		default:
			break;
	}
	return Basis(cx * p_scale.x, cy * p_scale.y, cz * p_scale.z);
}

Transform3D GigantCityRenderer::_make_building_transform(const BuildingRecord &p_rec, int32_t p_tier) const {
	const double ogx = (double)origin_chunk_x * CHUNK_M + origin_off_x;
	const double ogz = (double)origin_chunk_z * CHUNK_M + origin_off_z;
	const Vector3 pos((float)(p_rec.world_x - ogx), (float)p_rec.placed_y, (float)(p_rec.world_z - ogz));
	const Vector3 sc = (p_tier == LOD_S0_FAR) ? p_rec.far_scale_vec : p_rec.scale_vec;
	return Transform3D(_basis_from_orient_and_scale(p_rec.orient_deg, sc), pos);
}

void GigantCityRenderer::_sync_pool_visibility(int64_t p_pool_id) {
	if (p_pool_id < 0 || p_pool_id >= (int64_t)pools.size()) {
		return;
	}
	PoolEntry &pe = pools[(size_t)p_pool_id];
	if (pe.node != nullptr) {
		pe.node->set_visible(pe.pool->get_active_count() > 0);
	}
}

Vector3 GigantCityRenderer::clip_camera_local(const Vector3 &p_anchor, const Vector3 &p_camera, double p_clearance) const {
	const Vector3 path = p_camera - p_anchor;
	if (!p_anchor.is_finite() || !p_camera.is_finite() || path.length_squared() > 400.0 * 400.0 ||
			path.is_zero_approx() || !std::isfinite(p_clearance)) {
		return p_camera;
	}
	const double origin_x = double(origin_chunk_x) * CHUNK_M + origin_off_x;
	const double origin_z = double(origin_chunk_z) * CHUNK_M + origin_off_z;
	const auto first_x = int64_t(std::floor((origin_x + std::min(p_anchor.x, p_camera.x)) / CHUNK_M)) - 1;
	const auto last_x = int64_t(std::floor((origin_x + std::max(p_anchor.x, p_camera.x)) / CHUNK_M)) + 1;
	const auto first_z = int64_t(std::floor((origin_z + std::min(p_anchor.z, p_camera.z)) / CHUNK_M)) - 1;
	const auto last_z = int64_t(std::floor((origin_z + std::max(p_anchor.z, p_camera.z)) / CHUNK_M)) + 1;
	const float clearance = std::clamp(float(p_clearance), 0.02f, 1.0f);
	const float distance = path.length();
	float nearest = 1.0f;
	for (int64_t z = first_z; z <= last_z; ++z) {
		for (int64_t x = first_x; x <= last_x; ++x) {
			const auto owner = s0_chunk_buildings.find(ChunkKey{x, z});
			if (owner == s0_chunk_buildings.end()) {
				continue;
			}
			for (int64_t id : owner->second) {
				const auto item = building_map.find(id);
				if (item == building_map.end()) {
					continue;
				}
				const BuildingRecord &record = item->second;
				if (record.decoration) {
					continue;
				}
				const Vector3 size = record.far_scale_vec;
				const bool authored = archetypes[record.arch_idx].arch_id >= gigant::CityLayout::MODEL_BASE;
				const float base = (authored ? 0.28f : float(foundation_depth_m)) * record.scale_vec.y;
				const AABB local_box(Vector3(-size.x * 0.5f, -base, -size.z * 0.5f), size + Vector3(0, base, 0));
				const Transform3D pose(_basis_from_orient_and_scale(record.orient_deg, Vector3(1, 1, 1)),
						Vector3(record.world_x - origin_x, record.placed_y, record.world_z - origin_z));
				const Transform3D inverse = pose.affine_inverse();
				const Vector3 start = inverse.xform(p_anchor);
				const Vector3 end = inverse.xform(p_camera);
				const AABB bounds = local_box.grow(clearance);
				if (bounds.has_point(start)) {
					continue;
				}
				Vector3 cut;
				if (bounds.intersects_segment(start, end, &cut)) {
					nearest = std::min(nearest, std::max(0.0f, (cut - start).length() / distance - 0.002f));
				}
			}
		}
	}
	return p_anchor + nearest * path;
}

Color GigantCityRenderer::_zone_proxy_color(int64_t p_zone) {
	switch (p_zone) {
		case GigantCityGenerator::ZONE_CBD:
			return Color(0.376f, 0.435f, 0.502f, 1.0f); // #606F80
		case GigantCityGenerator::ZONE_COMMERCIAL:
			return Color(0.710f, 0.612f, 0.510f, 1.0f); // #B59C82
		case GigantCityGenerator::ZONE_RESIDENTIAL:
			return Color(0.710f, 0.620f, 0.557f, 1.0f); // #B59E8E
		case GigantCityGenerator::ZONE_INDUSTRIAL:
			return Color(0.455f, 0.490f, 0.482f, 1.0f); // #747D7B
		case GigantCityGenerator::ZONE_SUBURB:
			return Color(0.624f, 0.639f, 0.541f, 1.0f); // #9FA38A
		default:
			return Color(0.58f, 0.57f, 0.55f, 1.0f);
	}
}

int64_t GigantCityRenderer::_hash_pair(int64_t p_salt, int64_t p_a, int64_t p_b) {
	uint64_t h = splitmix64((uint64_t)p_salt);
	h = splitmix64(h ^ (uint64_t)p_a);
	h = splitmix64(h ^ (uint64_t)p_b);
	return (int64_t)h;
}

void GigantCityRenderer::set_world_core(const Ref<GigantWorldCore> &p_core) {
	if (world_core.is_null()) {
		world_core = p_core;
	}
}

Array GigantCityRenderer::apply_destruction(const Array &p_impacts) {
	Array slots;
	if (world_core.is_null()) {
		return slots;
	}
	const int64_t previous_impact_id = last_impact_id;
	std::unordered_set<ChunkKey, ChunkKeyHash> changed_blocks;
	for (int64_t i = 0; i < p_impacts.size(); ++i) {
		const Dictionary event = p_impacts[i];
		const int64_t id = event["id"];
		if (id <= last_impact_id) {
			continue;
		}
		last_impact_id = id;
		const Array terrain_chunks = event["terrain_chunks"];
		for (int64_t j = 0; j < terrain_chunks.size(); ++j) {
			const Dictionary bounds = terrain_chunks[j];
			const auto owned = s0_chunk_buildings.find({int64_t(bounds["chunk_x"]), int64_t(bounds["chunk_z"])});
			if (owned != s0_chunk_buildings.end()) {
				_refresh_ruin_heights(owned->second);
			}
		}
		const Array ruins = event["ruins"];
		for (int64_t j = 0; j < ruins.size(); ++j) {
			const Dictionary slot = ruins[j];
			const int64_t cx = slot["chunk_x"];
			const int64_t cz = slot["chunk_z"];
			const int64_t id = slot["building_id"];
			if (!world_core->is_destroyed(cx, cz, id)) {
				continue;
			}
			_collapse_active_building(id);
			changed_blocks.insert({block_coord(cx), block_coord(cz)});
			slots.append(slot);
		}
		const double macro = event.get("macro_radius_m", 0.0);
		if (macro <= 0.0) {
			continue;
		}
		const Vector3 offset = event["offset"];
		const double wx = double(event["chunk_x"]) * CHUNK_M + offset.x;
		const double wz = double(event["chunk_z"]) * CHUNK_M + offset.z;
		const auto touches = [&](const ChunkKey &key, double side) {
			const double x = double(key.x) * side;
			const double z = double(key.z) * side;
			return wx - macro <= x + side && wx + macro >= x && wz - macro <= z + side && wz + macro >= z;
		};
		for (const auto &[key, buildings] : s0_chunk_buildings) {
			if (!buildings.empty() && touches(key, CHUNK_M)) {
				_refresh_ruin_heights(buildings);
				for (uint64_t building_id : world_core->destroyed_ids({key.x, key.z})) {
					const int64_t id = int64_t(building_id);
					const auto active = building_map.find(id);
					if (active == building_map.end()) {
						continue;
					}
					const auto &b = active->second;
					Dictionary slot;
					slot["building_id"] = id;
					slot["chunk_x"] = key.x;
					slot["chunk_z"] = key.z;
					slot["offset"] = Vector3(b.world_x - key.x * CHUNK_M, b.placed_y, b.world_z - key.z * CHUNK_M);
					slots.append(slot);
					_collapse_active_building(id);
				}
			}
		}
		for (const auto &[key, proxy] : s1_proxies_by_block) {
			if (touches(key, GigantCityGenerator::BLOCK_M)) {
				changed_blocks.insert(key);
			}
		}
	}
	for (const auto &key : changed_blocks) {
		_refresh_s1_proxy_damage(key);
		_refresh_s1_proxy_visibility(key);
	}
	if (last_impact_id != previous_impact_id) {
		_clear_footprint_objects();
	}
	return slots;
}

bool GigantCityRenderer::_footprint_clears_mesh(const AABB &p_bounds, const Transform3D &p_pose) const {
	const Vector3 center = p_pose.xform(p_bounds.get_center());
	const Vector3 x_axis = p_pose.basis.get_column(0);
	const Vector3 z_axis = p_pose.basis.get_column(2);
	return world_core->deltas().footprint_overlaps(double(origin_chunk_x) * CHUNK_M + origin_off_x + center.x,
			double(origin_chunk_z) * CHUNK_M + origin_off_z + center.z, 0.5 * p_bounds.size.x * x_axis.length(),
			0.5 * p_bounds.size.z * z_axis.length(), std::atan2(z_axis.x, z_axis.z));
}

void GigantCityRenderer::_clear_footprint_objects() {
	const auto &deltas = world_core->deltas();
	for (auto it = decoration_ids.begin(); it != decoration_ids.end();) {
		const int64_t id = *it++;
		const BuildingRecord &rec = building_map.at(id);
		if (deltas.footprint_overlaps(rec.world_x, rec.world_z, rec.far_scale_vec.x * 0.5, rec.far_scale_vec.z * 0.5,
				Math::deg_to_rad(rec.orient_deg))) {
			_remove_building(id);
		}
	}
	for (int64_t pool_id : ruin_pool_ids) {
		const PoolEntry &entry = pools[size_t(pool_id)];
		const AABB bounds = entry.multimesh->get_mesh()->get_aabb();
		for (int64_t slot = entry.pool->get_active_count(); slot-- > 0;) {
			if (_footprint_clears_mesh(bounds, entry.pool->get_transform_by_index(slot))) {
				entry.pool->remove_instance(entry.pool->get_logical_id_at(slot));
			}
		}
		_sync_pool_visibility(pool_id);
	}
	if (bridge_pool_id >= 0 && !bridge_map.empty()) {
		const PoolEntry &entry = pools[size_t(bridge_pool_id)];
		const AABB bounds = entry.multimesh->get_mesh()->get_aabb();
		for (auto it = bridge_map.begin(); it != bridge_map.end();) {
			if (_footprint_clears_mesh(bounds, it->second.transform)) {
				entry.pool->remove_instance(it->first);
				it = bridge_map.erase(it);
			} else {
				++it;
			}
		}
		_sync_pool_visibility(bridge_pool_id);
	}
}

int64_t GigantCityRenderer::_ruin_pool_of(int64_t p_building_id) const {
	if (ruin_pool_ids.empty()) {
		return -1;
	}
	return ruin_pool_ids[size_t(splitmix64((uint64_t)p_building_id) % ruin_pool_ids.size())];
}

void GigantCityRenderer::_place_ruin(int64_t p_id, double p_wx, double p_wz, const Vector3 &p_size,
		double p_orient_deg) {
	const int64_t pool_id = _ruin_pool_of(p_id);
	if (pool_id < 0 || height.is_null() || world_core.is_null()) {
		return;
	}
	const PoolEntry &entry = pools[size_t(pool_id)];
	const auto &pool = entry.pool;
	// The permanent ID picks the set; a second hash varies the stretch and shade.
	const uint64_t variety = splitmix64((uint64_t)p_id >> 7);
	const float stretch = 0.90f + 0.20f * float((variety >> 40) & 0xFFu) / 255.0f;
	const Vector3 scaled(p_size.x * stretch, p_size.y, p_size.z * (2.0f - stretch));
	Transform3D pose(_basis_from_orient_and_scale(p_orient_deg, scaled),
			Vector3(p_wx - double(origin_chunk_x) * CHUNK_M - origin_off_x, 0.0,
					p_wz - double(origin_chunk_z) * CHUNK_M - origin_off_z));
	if (_footprint_clears_mesh(entry.multimesh->get_mesh()->get_aabb(), pose)) {
		return;
	}
	if (pool->get_active_count() >= pool->get_capacity()) {
		++ruin_capacity_overflows;
		return;
	}
	// Seat the rubble on the lowest ground under the lot and sink it slightly.
	const auto ground_at = [&](double x, double z) {
		return height->sample_world_base(x, z) + world_core->height_delta(x, z);
	};
	double ground_y = ground_at(p_wx, p_wz);
	const double hx = p_size.x * 0.5, hz = p_size.z * 0.5;
	for (const double sx : { -1.0, 1.0 }) {
		for (const double sz : { -1.0, 1.0 }) {
			ground_y = std::min(ground_y, ground_at(p_wx + sx * hx, p_wz + sz * hz));
		}
	}
	pose.origin.y = ground_y - p_size.y * 0.15;
	const float shade = 0.90f + 0.20f * float((variety >> 48) & 0xFFu) / 255.0f;
	if (pool->add_instance_colored(p_id, pose, Color(shade, shade, shade))) {
		_sync_pool_visibility(pool_id);
	}
}

void GigantCityRenderer::_collapse_active_building(int64_t p_id) {
	const auto active = building_map.find(p_id);
	if (active != building_map.end()) {
		const auto &b = active->second;
		_place_ruin(p_id, b.world_x, b.world_z, b.ruin_size, b.orient_deg);
		_remove_building(p_id);
	}
}

void GigantCityRenderer::_refresh_ruin_heights(const std::vector<int64_t> &p_ids) {
	if (height.is_null() || world_core.is_null()) {
		return;
	}
	// A later footprint can deepen the ground under rubble that is already placed.
	for (int64_t id : p_ids) {
		for (const int64_t pool_id : ruin_pool_ids) {
			auto &pool = pools[(size_t)pool_id].pool;
			const int64_t index = pool->get_instance_index(id);
			if (index < 0) {
				continue;
			}
			auto pose = pool->get_transform_by_index(index);
			const double wx = double(origin_chunk_x) * CHUNK_M + origin_off_x + pose.origin.x;
			const double wz = double(origin_chunk_z) * CHUNK_M + origin_off_z + pose.origin.z;
			const float seat = height->sample_world_base(wx, wz) + world_core->height_delta(wx, wz) -
					0.15f * std::abs(pose.basis.get_column(1).y);
			if (!Math::is_equal_approx(seat, pose.origin.y)) {
				pose.origin.y = seat;
				pool->update_instance_transform(id, pose);
			}
		}
	}
}
void GigantCityRenderer::_remove_s1_proxy_instances(S1ProxyRecord &p_record) {
	if (!p_record.visible_in_pool) {
		return;
	}
	auto &pool = pools[s1_proxy_pool_id].pool;
	if (p_record.silhouettes.empty()) {
		pool->remove_instance(p_record.proxy_id);
	} else {
		for (const auto &sample : p_record.silhouettes) {
			if (pool->get_instance_index(sample.id) >= 0) {
				pool->remove_instance(sample.id);
			}
		}
	}
	p_record.visible_in_pool = false;
	_sync_pool_visibility(s1_proxy_pool_id);
}

void GigantCityRenderer::_refresh_s1_proxy_damage(const ChunkKey &p_block_key) {
	auto it = s1_proxies_by_block.find(p_block_key);
	if (world_core.is_null() || it == s1_proxies_by_block.end()) {
		return;
	}
	auto &record = it->second;
	const auto [remaining, tallest] = world_core->block_survivors(p_block_key.x, p_block_key.z);
	if (remaining < 0 || remaining == record.remaining) {
		return;
	}
	_remove_s1_proxy_instances(record);
	record.remaining = remaining;
	if (!record.silhouettes.empty()) {
		std::unordered_map<ChunkKey, std::vector<uint64_t>, ChunkKeyHash> destroyed;
		for (auto &sample : record.silhouettes) {
			auto [entry, inserted] = destroyed.try_emplace(sample.chunk);
			if (inserted) {
				entry->second = world_core->destroyed_ids({sample.chunk.x, sample.chunk.z});
			}
			sample.destroyed = std::binary_search(entry->second.begin(), entry->second.end(), uint64_t(sample.id));
		}
		return;
	}
	const double span = 104.0 * std::sqrt(double(remaining) / double(record.original_count));
	record.transform.basis = _basis_from_orient_and_scale(0,
			Vector3(span, std::min(record.original_height, std::max(8.0, tallest * 0.62)), span));
}

void GigantCityRenderer::_refresh_s1_proxy_visibility(const ChunkKey &p_block_key) {
	if (s1_proxy_pool_id < 0) {
		return;
	}
	auto pit = s1_proxies_by_block.find(p_block_key);
	if (pit == s1_proxies_by_block.end()) {
		return;
	}
	S1ProxyRecord &pr = pit->second;
	PoolEntry &s1_pe = pools[(size_t)s1_proxy_pool_id];
	if (pr.remaining == 0) {
		_remove_s1_proxy_instances(pr);
	} else if (!pr.silhouettes.empty()) {
		pr.visible_in_pool = false;
		for (const auto &sample : pr.silhouettes) {
			const bool present = s1_pe.pool->get_instance_index(sample.id) >= 0;
			const bool needed = !sample.destroyed && building_map.count(sample.id) == 0;
			if (needed && !present) {
				const bool added = s1_pe.pool->add_instance_colored(sample.id, sample.transform, sample.color);
				pr.visible_in_pool |= added;
				capacity_overflows += !added;
			} else if (needed) {
				pr.visible_in_pool = true;
			} else if (present) {
				s1_pe.pool->remove_instance(sample.id);
			}
		}
		_sync_pool_visibility(s1_proxy_pool_id);
	} else {
		const auto sit = s0_block_refcount.find(p_block_key);
		if (sit != s0_block_refcount.end() && sit->second > 0) {
			_remove_s1_proxy_instances(pr);
		} else if (!pr.visible_in_pool) {
			pr.visible_in_pool = s1_pe.pool->add_instance_colored(pr.proxy_id, pr.transform, pr.color);
			capacity_overflows += !pr.visible_in_pool;
			_sync_pool_visibility(s1_proxy_pool_id);
		}
	}
}

void GigantCityRenderer::_add_bridge_refs(int64_t p_chunk_x, int64_t p_chunk_z,
		const Dictionary &p_city, bool p_is_s0) {
	if (bridge_pool_id < 0 || !p_city.has("bridges")) {
		return;
	}
	const Array bridges = p_city["bridges"];
	if (bridges.is_empty()) {
		return;
	}
	const Array corridors = p_city.has("corridors") ? Array(p_city["corridors"]) : Array();
	const ChunkKey ckey{ p_chunk_x, p_chunk_z };
	std::vector<int64_t> &owned = p_is_s0 ? s0_chunk_bridges[ckey] : s1_chunk_bridges[ckey];
	PoolEntry &bpe = pools[(size_t)bridge_pool_id];
	const AABB bounds = bpe.multimesh->get_mesh()->get_aabb();
	const double ogx = (double)origin_chunk_x * CHUNK_M + origin_off_x;
	const double ogz = (double)origin_chunk_z * CHUNK_M + origin_off_z;

	for (int64_t i = 0; i < bridges.size(); i++) {
		const Dictionary br = bridges[i];
		const int64_t wx = (int64_t)br["wx"];
		const int64_t wz = (int64_t)br["wz"];
		const int64_t cid = (int64_t)br["corridor_id"];
		const int64_t bid = _hash_pair(0x425249444745ULL, wx, wz);
		owned.push_back(bid);

		auto bit = bridge_map.find(bid);
		if (bit != bridge_map.end()) {
			bit->second.ref_count += 1;
			continue;
		}

		// 从走廊角点判断桥向：段 1 (z == az) 沿 X，段 2 (x == corner_x) 沿 Z。
		bool along_x = false;
		for (int64_t j = 0; j < corridors.size(); j++) {
			const Dictionary c = corridors[j];
			if ((int64_t)c["id"] == cid) {
				const int64_t az = (int64_t)c["az"];
				const int64_t cx = (int64_t)c["corner_x"];
				if (wz == az && wx != cx) {
					along_x = true;
				}
				break;
			}
		}

		double hc = 0.0;
		double h_neg = 0.0;
		double h_pos = 0.0;
		double mid_max = -1e9;
		if (height.is_valid()) {
			hc = (double)height->sample_world_base((double)wx, (double)wz);
			h_neg = along_x
					? (double)height->sample_world_base((double)wx - 36.0, (double)wz)
					: (double)height->sample_world_base((double)wx, (double)wz - 36.0);
			h_pos = along_x
					? (double)height->sample_world_base((double)wx + 36.0, (double)wz)
					: (double)height->sample_world_base((double)wx, (double)wz + 36.0);
			const double hm1 = along_x
					? (double)height->sample_world_base((double)wx - 18.0, (double)wz)
					: (double)height->sample_world_base((double)wx, (double)wz - 18.0);
			const double hp1 = along_x
					? (double)height->sample_world_base((double)wx + 18.0, (double)wz)
					: (double)height->sample_world_base((double)wx, (double)wz + 18.0);
			mid_max = std::max(hm1, hp1);
		}
		const double bank_top = std::max(h_neg, h_pos);
		const double deck_y = std::max({ bank_top + 0.35, hc + 3.6, mid_max + 0.5 });
		const int32_t orient_deg = along_x ? 90 : 0;
		const Transform3D xform(
				_basis_from_orient_and_scale(orient_deg, Vector3(1.0f, 1.0f, 1.0f)),
				Vector3((float)((double)wx - ogx), (float)deck_y, (float)((double)wz - ogz)));
		if (world_core.is_valid() && _footprint_clears_mesh(bounds, xform)) {
			continue;
		}

		BridgeRecord rec;
		rec.bridge_id = bid;
		rec.ref_count = 1;
		rec.transform = xform;
		if (bpe.pool->get_active_count() < bpe.pool->get_capacity()) {
			if (bpe.pool->add_instance(bid, xform)) {
				bridge_map[bid] = rec;
				_sync_pool_visibility(bridge_pool_id);
			}
		} else {
			capacity_overflows += 1;
		}
	}
}

void GigantCityRenderer::_release_bridge_refs(int64_t p_chunk_x, int64_t p_chunk_z, bool p_is_s0) {
	if (bridge_pool_id < 0) {
		return;
	}
	const ChunkKey ckey{ p_chunk_x, p_chunk_z };
	auto &map_ref = p_is_s0 ? s0_chunk_bridges : s1_chunk_bridges;
	auto it = map_ref.find(ckey);
	if (it == map_ref.end()) {
		return;
	}
	PoolEntry &bpe = pools[(size_t)bridge_pool_id];
	for (int64_t bid : it->second) {
		auto bit = bridge_map.find(bid);
		if (bit != bridge_map.end()) {
			bit->second.ref_count -= 1;
			if (bit->second.ref_count <= 0) {
				bpe.pool->remove_instance(bid);
				bridge_map.erase(bit);
			}
		}
	}
	map_ref.erase(it);
	_sync_pool_visibility(bridge_pool_id);
}

void GigantCityRenderer::on_s0_chunk_loaded(int64_t p_chunk_x, int64_t p_chunk_z,
		const Dictionary &p_city) {
	if (archetypes.empty() || !p_city.has("buildings")) {
		return;
	}
	const ChunkKey ckey{ p_chunk_x, p_chunk_z };
	if (s0_chunk_buildings.find(ckey) != s0_chunk_buildings.end()) {
		on_s0_chunk_unloaded(p_chunk_x, p_chunk_z);
	}

	Array buildings = p_city["buildings"];
	if (p_city.has("decorations")) {
		buildings = buildings.duplicate();
		buildings.append_array(p_city["decorations"]);
	}
	const auto collapsed = world_core.is_valid() ? world_core->destroyed_ids({p_chunk_x, p_chunk_z}) : std::vector<uint64_t>();
	std::vector<int64_t> owned_ids;
	owned_ids.reserve((size_t)buildings.size());
	std::vector<int64_t> block_keys_seen;

	for (int64_t i = 0; i < buildings.size(); i++) {
		const Dictionary b = buildings[i];
		const int64_t bid = (int64_t)b["id"];
		if (building_map.find(bid) != building_map.end()) {
			continue;
		}
		const int64_t category = (int64_t)b["category"];
		const int64_t floors = (int64_t)b["floors"];
		const int64_t bx = (int64_t)b["block_x"];
		const int64_t bz = (int64_t)b["block_z"];
		const double wx = (double)b["pos_wx"];
		const double wz = (double)b["pos_wz"];
		const double sw = (double)b["size_w"];
		const double sd = (double)b["size_d"];
		const double height_m = (double)b["height_m"];
		const double orient_deg = double(b["orient_deg"]);
		const bool authored = b.has("archetype");
		const bool decoration = b.has("decoration");
		if (decoration && world_core.is_valid() && world_core->deltas().footprint_overlaps(wx, wz, sw * 0.5, sd * 0.5,
				Math::deg_to_rad(orient_deg))) {
			continue;
		}
		const Vector3 ruin_size(sw * 0.82, std::clamp(height_m * 0.16, 1.1, 5.0), sd * 0.82);
		if (std::binary_search(collapsed.begin(), collapsed.end(), uint64_t(bid))) {
			_place_ruin(bid, wx, wz, ruin_size, orient_deg);
			owned_ids.push_back(bid);
			continue;
		}

		int32_t arch_idx = -1;
		if (authored) {
			const int64_t requested = b["archetype"];
			for (size_t j = 0; j < archetypes.size(); ++j) {
				if (archetypes[j].arch_id == requested) {
					arch_idx = int32_t(j);
					break;
				}
			}
		}
		if (arch_idx < 0) {
			arch_idx = _select_archetype(category, floors, uint64_t(bid));
		}
		if (arch_idx < 0) {
			continue;
		}
		const Archetype &arch = archetypes[(size_t)arch_idx];

		const bool rot_90 = (orient_deg == 90 || orient_deg == 270);
		const double fit_x = (rot_90 ? sd : sw) / (double)arch.natural_size.x;
		const double fit_z = (rot_90 ? sw : sd) / (double)arch.natural_size.z;
		const double scale_xz = std::clamp(std::min(fit_x, fit_z), 0.52, 1.30);
		double scale_y = std::clamp(height_m / (double)arch.natural_size.y,
				scale_xz * 0.78, scale_xz * 1.45);
		scale_y = std::clamp(scale_y, 0.85, 1.65);

		// 足印四角采高 + 地基防悬空贴地公式（ADR-17 §2.3）。
		const double half_wx = 0.5 * (double)arch.natural_size.x * scale_xz;
		const double half_wz = 0.5 * (double)arch.natural_size.z * scale_xz;
		const double span_x = rot_90 ? half_wz : half_wx;
		const double span_z = rot_90 ? half_wx : half_wz;
		double placed_y = (double)b["base_h"];
		if (!authored && height.is_valid()) {
			const double hc = (double)height->sample_world_base(wx, wz);
			const double h0 = (double)height->sample_world_base(wx - span_x, wz - span_z);
			const double h1 = (double)height->sample_world_base(wx + span_x, wz - span_z);
			const double h2 = (double)height->sample_world_base(wx - span_x, wz + span_z);
			const double h3 = (double)height->sample_world_base(wx + span_x, wz + span_z);
			const double h_min = std::min({ hc, h0, h1, h2, h3 });
			const double h_max = std::max({ hc, h0, h1, h2, h3 });
			const double eff_foundation = foundation_depth_m * scale_y;
			placed_y = std::min(h_max + 0.15, h_min + std::max(eff_foundation - 0.6, 0.0));
		}

		BuildingRecord probe;
		probe.world_x = wx;
		probe.world_z = wz;
		probe.placed_y = placed_y;
		// Kenney instances enter through the proxy pool so chunk commits cannot exceed
		// the detailed mesh budget before the next view update ranks them by distance.
		int32_t tier = LOD_S0_FAR;
		if (arch.fixed_authored_lod) {
			tier = _authored_lod(probe, -1);
		} else if (arch.kenney_triangles == 0) {
			tier = _choose_lod_tier(arch, _distance_to_camera(probe), -1);
		}
		int64_t pid = _pool_for_tier(arch, tier);
		if (pid >= 0 && pools[(size_t)pid].pool->get_active_count() >= pools[(size_t)pid].pool->get_capacity()) {
			if (s0_far_pool_id >= 0 && pools[(size_t)s0_far_pool_id].pool->get_active_count()
					< pools[(size_t)s0_far_pool_id].pool->get_capacity()) {
				tier = LOD_S0_FAR;
				pid = s0_far_pool_id;
			} else {
				capacity_overflows += 1;
				continue;
			}
		}

		BuildingRecord rec;
		rec.building_id = bid;
		rec.chunk_x = p_chunk_x;
		rec.chunk_z = p_chunk_z;
		rec.block_x = bx;
		rec.block_z = bz;
		rec.arch_idx = arch_idx;
		rec.lod_tier = tier;
		rec.pool_id = pid;
		rec.world_x = wx;
		rec.world_z = wz;
		rec.placed_y = placed_y;
		rec.ruin_size = ruin_size;
		rec.orient_deg = orient_deg;
		rec.decoration = decoration;
		rec.scale_vec = Vector3((float)scale_xz, (float)scale_y, (float)scale_xz);
		rec.far_scale_vec = Vector3(
				arch.natural_size.x * (float)scale_xz,
				arch.natural_size.y * (float)scale_y,
				arch.natural_size.z * (float)scale_xz);
		if (authored) {
			rec.scale_vec = Vector3(sw, height_m, sd) / arch.natural_size;
			rec.far_scale_vec = Vector3(sw, height_m, sd);
			rec.far_color = b["roof_color"];
			if (decoration && (arch.arch_id == gigant::CityLayout::MODEL_BASE + 46 ||
					arch.arch_id == gigant::CityLayout::MODEL_BASE + 47)) {
				rec.far_color = Color(0.43f, 0.56f, 0.33f);
			}
		} else {
			static const Color JP_FAR_PALETTE[8] = {
				Color(0.824f, 0.769f, 0.678f, 1.0f), // #D2C4AD
				Color(0.651f, 0.616f, 0.565f, 1.0f), // #A69D90
				Color(0.706f, 0.737f, 0.710f, 1.0f), // #B4BCB5
				Color(0.710f, 0.518f, 0.420f, 1.0f), // #B5846B
				Color(0.478f, 0.537f, 0.588f, 1.0f), // #7A8996
				Color(0.682f, 0.557f, 0.435f, 1.0f), // #AE8E6F
				Color(0.784f, 0.725f, 0.624f, 1.0f), // #C8B99F
				Color(0.573f, 0.604f, 0.627f, 1.0f), // #929AA0
			};
			const uint64_t hv = splitmix64((uint64_t)bid);
			const Color &jp = JP_FAR_PALETTE[hv % 8ULL];
			const float jitter = 0.95f + 0.10f * ((float)((hv >> 8) & 0xFFULL) / 255.0f);
			rec.far_color = Color(
					std::clamp((arch.proxy_color.r * 0.65f + jp.r * 0.35f) * jitter, 0.0f, 1.0f),
					std::clamp((arch.proxy_color.g * 0.65f + jp.g * 0.35f) * jitter, 0.0f, 1.0f),
					std::clamp((arch.proxy_color.b * 0.65f + jp.b * 0.35f) * jitter, 0.0f, 1.0f),
					1.0f);
		}

		const Transform3D xform = _make_building_transform(rec, tier);
		PoolEntry &pe = pools[(size_t)pid];
		const bool inserted = pe.use_colors
				? pe.pool->add_instance_colored(bid, xform, rec.far_color)
				: pe.pool->add_instance(bid, xform);
		if (inserted) {
			building_map[bid] = rec;
			if (decoration) {
				decoration_ids.insert(bid);
			}
			owned_ids.push_back(bid);
			_sync_pool_visibility(pid);
			if (arch.kenney_triangles > 0 && _distance_to_focus(rec) <= kenney_model_m + LOD_HYSTERESIS_M) {
				lod_eval_valid = false;
			}
		}
	}
	s0_chunk_buildings[ckey] = std::move(owned_ids);

	// 按 128 m 街区追踪 S0 引用计数并抑制重叠的 S1 Proxy（一个区块整嵌于一个街区）。
	const int64_t bx = (p_chunk_x >= 0) ? (p_chunk_x / 2) : ((p_chunk_x - 1) / 2);
	const int64_t bz = (p_chunk_z >= 0) ? (p_chunk_z / 2) : ((p_chunk_z - 1) / 2);
	const ChunkKey bkey{ bx, bz };
	block_keys_seen.push_back(bx);
	block_keys_seen.push_back(bz);
	s0_chunk_blocks[ckey] = std::move(block_keys_seen);
	s0_block_refcount[bkey] += 1;
	_refresh_s1_proxy_visibility(bkey);

	_add_bridge_refs(p_chunk_x, p_chunk_z, p_city, true);
}

void GigantCityRenderer::on_s0_chunk_unloaded(int64_t p_chunk_x, int64_t p_chunk_z) {
	const ChunkKey ckey{ p_chunk_x, p_chunk_z };
	auto it = s0_chunk_buildings.find(ckey);
	if (it != s0_chunk_buildings.end()) {
		for (int64_t bid : it->second) {
			for (const int64_t pool_id : ruin_pool_ids) {
				if (pools[(size_t)pool_id].pool->get_instance_index(bid) >= 0) {
					pools[(size_t)pool_id].pool->remove_instance(bid);
					_sync_pool_visibility(pool_id);
				}
			}
			_remove_building(bid);
		}
		s0_chunk_buildings.erase(it);
	}

	auto bit = s0_chunk_blocks.find(ckey);
	if (bit != s0_chunk_blocks.end()) {
		if (bit->second.size() >= 2) {
			const ChunkKey bkey{ bit->second[0], bit->second[1] };
			auto rit = s0_block_refcount.find(bkey);
			if (rit != s0_block_refcount.end()) {
				rit->second -= 1;
				if (rit->second <= 0) {
					s0_block_refcount.erase(rit);
				}
				_refresh_s1_proxy_visibility(bkey);
			}
		}
		s0_chunk_blocks.erase(bit);
	}

	_release_bridge_refs(p_chunk_x, p_chunk_z, true);
}

void GigantCityRenderer::on_s1_chunk_loaded(int64_t p_chunk_x, int64_t p_chunk_z,
		const Dictionary &p_city) {
	const ChunkKey ckey{ p_chunk_x, p_chunk_z };
	if (s1_chunk_blocks.find(ckey) != s1_chunk_blocks.end()) {
		on_s1_chunk_unloaded(p_chunk_x, p_chunk_z);
	}

	std::vector<ChunkKey> owned_blocks;
	if (s1_proxy_pool_id >= 0 && p_city.has("block_proxies")) {
		const Array proxies = p_city["block_proxies"];
		const double ogx = (double)origin_chunk_x * CHUNK_M + origin_off_x;
		const double ogz = (double)origin_chunk_z * CHUNK_M + origin_off_z;

		for (int64_t i = 0; i < proxies.size(); i++) {
			const Dictionary px = proxies[i];
			const int64_t bcnt = (int64_t)px["building_count"];
			if (bcnt <= 0) {
				continue;
			}
			const int64_t bx = (int64_t)px["block_x"];
			const int64_t bz = (int64_t)px["block_z"];
			const ChunkKey bkey{ bx, bz };
			if (s1_proxies_by_block.find(bkey) != s1_proxies_by_block.end()) {
				continue;
			}

			const double wx = (double)px["origin_wx"] + 64.0;
			const double wz = (double)px["origin_wz"] + 64.0;
			const double base_h = height.is_valid()
					? (double)height->sample_world_base(wx, wz)
					: (double)px["base_h"];
			const double h_max = std::max((double)px["height_max"] * 0.62, 8.0);
			const int64_t zone = (int64_t)px["zone"];

			S1ProxyRecord rec;
			rec.proxy_id = _hash_pair(0x533150524F5859ULL, bx, bz);
			rec.chunk_x = p_chunk_x;
			rec.chunk_z = p_chunk_z;
			rec.block_x = bx;
			rec.block_z = bz;
			{
				const Color base_c = _zone_proxy_color(zone);
				const uint64_t hv = splitmix64((uint64_t)rec.proxy_id);
				const float b_var = 0.94f + 0.12f * ((float)(hv & 0xFFULL) / 255.0f);
				const float warm = -0.03f + 0.06f * ((float)((hv >> 8) & 0xFFULL) / 255.0f);
				rec.color = Color(
						std::clamp(base_c.r * b_var + warm, 0.0f, 1.0f),
						std::clamp(base_c.g * b_var, 0.0f, 1.0f),
						std::clamp(base_c.b * b_var - warm * 0.7f, 0.0f, 1.0f),
						1.0f);
			}
			rec.transform = Transform3D(
					_basis_from_orient_and_scale(0, Vector3(104.0f, (float)h_max, 104.0f)),
					Vector3((float)(wx - ogx), (float)base_h, (float)(wz - ogz)));
			if (px.has("lot_ids")) {
				const PackedInt64Array ids = px["lot_ids"];
				const PackedInt32Array colors = px["lot_colors"];
				const PackedFloat32Array poses = px["lot_poses"];
				const int64_t sample_count = ids.size();
				ERR_CONTINUE_MSG(sample_count != colors.size() ||
						poses.size() != sample_count * GigantCityGenerator::FAR_LOT_STRIDE, "Invalid far city lot data");
				const float *pose_data = poses.ptr();
				rec.silhouettes.reserve(size_t(sample_count));
				for (int64_t j = 0; j < sample_count; ++j) {
					const float *pose = pose_data + j * GigantCityGenerator::FAR_LOT_STRIDE;
					const double sx = wx - 64.0 + pose[0];
					const double sz = wz - 64.0 + pose[2];
					const ChunkKey owner{int64_t(std::floor(sx / CHUNK_M)), int64_t(std::floor(sz / CHUNK_M))};
					const Transform3D transform(_basis_from_orient_and_scale(pose[6], Vector3(pose[3], pose[4], pose[5])),
							Vector3(sx - ogx, pose[1], sz - ogz));
					rec.silhouettes.push_back({ids[j], owner, transform, Color::hex(uint32_t(colors[j]))});
				}
			}
			rec.original_height = h_max;
			rec.original_count = rec.remaining = bcnt;
			rec.visible_in_pool = false;

			s1_proxies_by_block.emplace(bkey, std::move(rec));
			_refresh_s1_proxy_damage(bkey);
			owned_blocks.push_back(bkey);
			_refresh_s1_proxy_visibility(bkey);
		}
	}
	s1_chunk_blocks[ckey] = std::move(owned_blocks);
	_add_bridge_refs(p_chunk_x, p_chunk_z, p_city, false);
}

void GigantCityRenderer::on_s1_chunk_unloaded(int64_t p_chunk_x, int64_t p_chunk_z) {
	const ChunkKey ckey{ p_chunk_x, p_chunk_z };
	auto it = s1_chunk_blocks.find(ckey);
	if (it != s1_chunk_blocks.end()) {
		for (const ChunkKey &bkey : it->second) {
			auto pit = s1_proxies_by_block.find(bkey);
			if (pit != s1_proxies_by_block.end()) {
				_remove_s1_proxy_instances(pit->second);
				s1_proxies_by_block.erase(pit);
			}
		}
		s1_chunk_blocks.erase(it);
	}
	_release_bridge_refs(p_chunk_x, p_chunk_z, false);
}

int64_t GigantCityRenderer::update_camera_global(int64_t p_chunk_x, int64_t p_chunk_z,
		const Vector3 &p_offset, double p_giant_height_m, double p_pullback_m, const Vector2 &p_focus_offset_xz,
		double p_delta) {
	const bool crossfade = p_delta > 0.0 && std::isfinite(p_delta);
	_advance_lod_transitions(crossfade ? p_delta : LOD_FADE_SECONDS);
	int64_t cx = p_chunk_x;
	int64_t cz = p_chunk_z;
	double ox = (double)p_offset.x;
	double oz = (double)p_offset.z;
	gigant::grid::normalize(cx, cz, ox, oz);
	cam_gx = (double)cx * (double)CHUNK_M + ox;
	cam_gz = (double)cz * (double)CHUNK_M + oz;
	cam_gy = (double)p_offset.y;
	focus_gx = cam_gx + (double)p_focus_offset_xz.x;
	focus_gz = cam_gz + (double)p_focus_offset_xz.y;
	const double size_tier = std::clamp(std::log2(std::max(p_giant_height_m, 50.0) / 50.0), 0.0, 5.0);
	authored_full_model_radius = authored_full_model_base + authored_full_model_step * size_tier;
	const double blend = std::clamp((p_giant_height_m - 50.0) / 50.0, 0.0, 1.0);
	// Legacy archetypes still use the camera slant range with a bounded allowance.
	lod1_extension_m = blend * std::min(p_pullback_m * 0.12, 12.0);
	lod2_extension_m = blend * std::min(p_giant_height_m * 0.95 + p_pullback_m * 0.45, 190.0);

	if (lod_eval_valid) {
		const double dx = cam_gx - last_lod_eval_gx;
		const double dy = cam_gy - last_lod_eval_gy;
		const double dz = cam_gz - last_lod_eval_gz;
		const double focus_dx = focus_gx - last_lod_focus_gx;
		const double focus_dz = focus_gz - last_lod_focus_gz;
		if (dx * dx + dy * dy + dz * dz < LOD_EVAL_MOVE_M * LOD_EVAL_MOVE_M &&
				focus_dx * focus_dx + focus_dz * focus_dz < LOD_EVAL_MOVE_M * LOD_EVAL_MOVE_M &&
				std::abs(authored_full_model_radius - last_authored_radius) < 1.0 &&
				std::abs(lod2_extension_m - last_lod2_extension_m) < LOD_HYSTERESIS_M * 0.5) {
			return 0;
		}
	}
	last_lod_eval_gx = cam_gx;
	last_lod_eval_gy = cam_gy;
	last_lod_eval_gz = cam_gz;
	last_lod_focus_gx = focus_gx;
	last_lod_focus_gz = focus_gz;
	last_authored_radius = authored_full_model_radius;
	last_lod2_extension_m = lod2_extension_m;
	lod_eval_valid = true;

	int64_t switched = 0;
	struct KenneyCandidate {
		BuildingRecord *building;
		double distance;
		int32_t tier = LOD_S0_FAR;
	};
	std::vector<KenneyCandidate> candidates;
	int64_t used_triangles = 0;
	for (auto &kv : building_map) {
		BuildingRecord &rec = kv.second;
		const Archetype &arch = archetypes[(size_t)rec.arch_idx];
		if (arch.fixed_authored_lod) {
			switched += _switch_lod_tier(rec, _authored_lod(rec, rec.lod_tier), crossfade);
		} else if (arch.kenney_triangles == 0) {
			const int32_t tier = _choose_lod_tier(arch, _distance_to_camera(rec), rec.lod_tier);
			switched += _switch_lod_tier(rec, tier);
		} else {
			const double distance = _distance_to_focus(rec);
			const double model_exit_margin = rec.lod_tier <= LOD_1 ? LOD_HYSTERESIS_M : 0.0;
			if (distance <= kenney_model_m + model_exit_margin) {
				candidates.push_back({ &rec, distance });
			} else {
				switched += _switch_lod_tier(rec, LOD_S0_FAR, crossfade);
			}
			used_triangles += _kenney_cost(arch, rec.lod_tier);
		}
	}

	std::sort(candidates.begin(), candidates.end(), [](const KenneyCandidate &a, const KenneyCandidate &b) {
		if (a.distance != b.distance) {
			return a.distance < b.distance;
		}
		return a.building->building_id < b.building->building_id;
	});
	int64_t remaining = kenney_triangle_budget;
	for (KenneyCandidate &candidate : candidates) {
		const BuildingRecord &rec = *candidate.building;
		const Archetype &arch = archetypes[(size_t)rec.arch_idx];
		const int64_t mid_cost = _kenney_cost(arch, LOD_1);
		if (remaining < mid_cost) {
			// Keep a contiguous detailed area, including in dense city centers.
			break;
		}
		const int64_t shadow_cost = _kenney_cost(arch, LOD_0);
		const double shadow_exit_margin = rec.lod_tier == LOD_0 ? LOD_HYSTERESIS_M : 0.0;
		const bool casts_shadow = candidate.distance <= kenney_shadow_m + shadow_exit_margin && remaining >= shadow_cost;
		candidate.tier = casts_shadow ? LOD_0 : LOD_1;
		remaining -= casts_shadow ? shadow_cost : mid_cost;
	}
	// Free slots before moving new buildings in, furthest demotions first.
	for (auto it = candidates.rbegin(); it != candidates.rend(); ++it) {
		BuildingRecord &rec = *it->building;
		if (it->tier > rec.lod_tier) {
			const Archetype &arch = archetypes[(size_t)rec.arch_idx];
			const int64_t before = _kenney_cost(arch, rec.lod_tier);
			if (_switch_lod_tier(rec, it->tier, crossfade)) {
				used_triangles += _kenney_cost(arch, rec.lod_tier) - before;
				++switched;
			}
		}
	}
	for (const KenneyCandidate &candidate : candidates) {
		BuildingRecord &rec = *candidate.building;
		if (candidate.tier >= rec.lod_tier) {
			continue;
		}
		const Archetype &arch = archetypes[(size_t)rec.arch_idx];
		const int64_t extra = _kenney_cost(arch, candidate.tier) - _kenney_cost(arch, rec.lod_tier);
		if (used_triangles + extra <= kenney_triangle_budget && _switch_lod_tier(rec, candidate.tier, crossfade)) {
			used_triangles += extra;
			++switched;
		}
	}
	return switched;
}

int64_t GigantCityRenderer::_kenney_cost(const Archetype &p_arch, int32_t p_tier) const {
	if (p_tier == LOD_0) {
		return int64_t(p_arch.kenney_triangles) * (1 + kenney_shadow_passes);
	}
	if (p_tier == LOD_1) {
		return p_arch.kenney_triangles;
	}
	return p_tier == LOD_2 ? p_arch.kenney_mid_triangles : 0;
}

int32_t GigantCityRenderer::_authored_lod(const BuildingRecord &p_rec, int32_t p_current_tier) const {
	const double distance = _distance_to_focus(p_rec);
	const double shadow_exit = p_current_tier == LOD_0 ? LOD_HYSTERESIS_M : 0.0;
	// The shader finishes fading before this pool boundary. Allow one full LOD
	// reevaluation step so a moving player already has casters in the fade band.
	if (distance <= kenney_shadow_m + LOD_EVAL_MOVE_M + shadow_exit) {
		return LOD_0;
	}
	const uint64_t spread = splitmix64(uint64_t(p_rec.building_id));
	const double full_spread = double(spread & 0xffffu) / 65535.0;
	const double middle_spread = double((spread >> 16) & 0xffffu) / 65535.0;
	// All inner lots stay full. Spread the two outer handoffs per lot so a moving
	// center does not turn a circular row of buildings over in the same frame.
	const double full_tail = std::clamp(authored_stream_radius - authored_full_model_radius - 150.0, 0.0, 110.0);
	const double full_limit = authored_full_model_radius + full_tail * full_spread;
	const double full_exit = p_current_tier >= LOD_0 && p_current_tier <= LOD_1 ? LOD_HYSTERESIS_M : 0.0;
	if (distance <= full_limit + full_exit) {
		return LOD_1;
	}
	const double middle_end = authored_stream_radius - 48.0;
	const double middle_start = std::max(full_limit + 16.0, middle_end - 166.0);
	const double middle_limit = middle_start + std::max(middle_end - middle_start, 0.0) * middle_spread;
	const double middle_exit = p_current_tier == LOD_2 ? LOD_HYSTERESIS_M : 0.0;
	return distance <= middle_limit + middle_exit ? LOD_2 : LOD_S0_FAR;
}

bool GigantCityRenderer::_switch_lod_tier(BuildingRecord &p_rec, int32_t p_tier, bool p_crossfade) {
	if (p_tier == p_rec.lod_tier || lod_transitions.count(p_rec.building_id) != 0) {
		return false;
	}
	const Archetype &arch = archetypes[(size_t)p_rec.arch_idx];
	const bool can_fade = p_crossfade && !p_rec.decoration && arch.fixed_authored_lod;
	const int64_t overlap_budget = kenney_triangle_budget / 10;
	if (can_fade && p_rec.lod_tier == LOD_0 && p_tier == LOD_2 &&
			_kenney_cost(arch, LOD_0) > overlap_budget) {
		// The mesh is identical at LOD 1. Release the shadow pass before fading the mesh.
		p_tier = LOD_1;
		lod_eval_valid = false;
	}
	const int64_t pool_id = _pool_for_tier(arch, p_tier);
	if (pool_id < 0 || pool_id == p_rec.pool_id) {
		return false;
	}
	const bool fade = can_fade && ((p_rec.lod_tier == LOD_2) != (p_tier == LOD_2));
	const int64_t overlap_cost = p_rec.lod_tier == LOD_S0_FAR ? 6 : _kenney_cost(arch, p_rec.lod_tier);
	if (fade && (lod_transitions.size() >= MAX_LOD_TRANSITIONS ||
				lod_overlap_triangles + overlap_cost > overlap_budget)) {
		return false;
	}
	PoolEntry &next = pools[(size_t)pool_id];
	if (next.pool->get_active_count() >= next.pool->get_capacity()) {
		capacity_overflows += 1;
		return false;
	}
	const Transform3D xf = _make_building_transform(p_rec, p_tier);
	Color color = p_rec.far_color;
	if (fade) {
		color.a = 0.0f;
	}
	const bool inserted = next.use_colors
			? next.pool->add_instance_colored(p_rec.building_id, xf, color)
			: next.pool->add_instance(p_rec.building_id, xf);
	if (!inserted) {
		return false;
	}
	if (fade) {
		lod_transitions.emplace(p_rec.building_id, LodTransition{ p_rec.pool_id, overlap_cost });
		lod_overlap_triangles += overlap_cost;
	} else {
		pools[(size_t)p_rec.pool_id].pool->remove_instance(p_rec.building_id);
		_sync_pool_visibility(p_rec.pool_id);
	}
	p_rec.lod_tier = p_tier;
	p_rec.pool_id = pool_id;
	_sync_pool_visibility(pool_id);
	lod_switches += 1;
	return true;
}

void GigantCityRenderer::_advance_lod_transitions(double p_delta) {
	for (auto it = lod_transitions.begin(); it != lod_transitions.end();) {
		const int64_t id = it->first;
		LodTransition &fade = it->second;
		const BuildingRecord &rec = building_map.at(id);
		fade.elapsed += p_delta;
		const float progress = float(std::min(fade.elapsed / LOD_FADE_SECONDS, 1.0));
		Color color = rec.far_color;
		color.a = progress * progress * (3.0f - 2.0f * progress);
		pools[(size_t)rec.pool_id].pool->update_instance_color(id, color);
		if (progress >= 1.0f) {
			_release_lod_source(id, fade);
			it = lod_transitions.erase(it);
			// Retry budget- or slot-limited switches even if the camera has stopped.
			lod_eval_valid = false;
		} else {
			color.a = 1.0f - color.a;
			pools[(size_t)fade.previous_pool].pool->update_instance_color(id, color);
			++it;
		}
	}
}

void GigantCityRenderer::_release_lod_source(int64_t p_building_id, const LodTransition &p_transition) {
	pools[(size_t)p_transition.previous_pool].pool->remove_instance(p_building_id);
	_sync_pool_visibility(p_transition.previous_pool);
	lod_overlap_triangles -= p_transition.overlap_triangles;
}

double GigantCityRenderer::_distance_to_camera(const BuildingRecord &p_rec) const {
	// Slant range: a giant's camera sits high above the blocks below it, and those
	// are as far from the eye as the blocks at the same height near the horizon.
	const double dx = p_rec.world_x - cam_gx;
	const double dz = p_rec.world_z - cam_gz;
	const double dy = cam_gy - p_rec.placed_y;
	return std::sqrt(dx * dx + dz * dz + dy * dy);
}

double GigantCityRenderer::_distance_to_focus(const BuildingRecord &p_rec) const {
	const double dx = p_rec.world_x - focus_gx;
	const double dz = p_rec.world_z - focus_gz;
	return std::sqrt(dx * dx + dz * dz);
}

Dictionary GigantCityRenderer::on_origin_shifted(const Vector3 &p_offset) {
	const auto t0 = std::chrono::steady_clock::now();
	const double ogx = (double)origin_chunk_x * (double)CHUNK_M + origin_off_x - (double)p_offset.x;
	const double ogz = (double)origin_chunk_z * (double)CHUNK_M + origin_off_z - (double)p_offset.z;
	origin_chunk_x = (int64_t)std::floor(ogx / (double)CHUNK_M);
	origin_chunk_z = (int64_t)std::floor(ogz / (double)CHUNK_M);
	origin_off_x = ogx - (double)(origin_chunk_x * CHUNK_M);
	origin_off_z = ogz - (double)(origin_chunk_z * CHUNK_M);

	int64_t shifted_instances = 0;
	int64_t pools_shifted = 0;
	for (PoolEntry &pe : pools) {
		const int64_t n = pe.pool->shift_all_transforms(p_offset);
		shifted_instances += n;
		if (n > 0) {
			pools_shifted += 1;
		}
		if (pe.node != nullptr) {
			pe.node->reset_physics_interpolation();
		}
	}
	for (auto &kv : s1_proxies_by_block) {
		kv.second.transform.origin += p_offset;
		for (auto &sample : kv.second.silhouettes) {
			sample.transform.origin += p_offset;
		}
	}
	for (auto &kv : bridge_map) {
		kv.second.transform.origin += p_offset;
	}

	origin_shifts += 1;
	const int64_t elapsed = std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now() - t0).count();

	Dictionary out;
	out["elapsed_usec"] = elapsed;
	out["shifted_instances"] = shifted_instances;
	out["pools_shifted"] = pools_shifted;
	out["origin_chunk_x"] = origin_chunk_x;
	out["origin_chunk_z"] = origin_chunk_z;
	return out;
}

Dictionary GigantCityRenderer::lookup_building(int64_t p_building_id) const {
	Dictionary out;
	auto it = building_map.find(p_building_id);
	if (it == building_map.end()) {
		out["exists"] = false;
		return out;
	}
	const BuildingRecord &rec = it->second;
	int64_t slot = -1;
	Transform3D xf;
	if (rec.pool_id >= 0 && rec.pool_id < (int64_t)pools.size()) {
		slot = pools[(size_t)rec.pool_id].pool->get_instance_index(p_building_id);
		if (slot >= 0) {
			xf = pools[(size_t)rec.pool_id].pool->get_transform_by_index(slot);
		}
	}
	out["exists"] = true;
	out["pool_id"] = rec.pool_id;
	out["arch_id"] = archetypes[(size_t)rec.arch_idx].arch_id;
	out["lod_tier"] = rec.lod_tier;
	out["lod_transition"] = lod_transitions.count(p_building_id) != 0;
	out["slot_index"] = slot;
	out["transform"] = xf;
	out["orient_deg"] = rec.orient_deg;
	out["roof_color"] = rec.far_color;
	out["size_m"] = rec.far_scale_vec;
	out["world_x"] = rec.world_x;
	out["world_z"] = rec.world_z;
	out["placed_y"] = rec.placed_y;
	return out;
}

bool GigantCityRenderer::remove_building(int64_t p_building_id) {
	return world_core.is_null() && _remove_building(p_building_id);
}

bool GigantCityRenderer::_remove_building(int64_t p_building_id) {
	auto it = building_map.find(p_building_id);
	if (it == building_map.end()) {
		return false;
	}
	const BuildingRecord &rec = it->second;
	if (rec.decoration) {
		decoration_ids.erase(p_building_id);
	}
	const auto fade = lod_transitions.find(p_building_id);
	if (fade != lod_transitions.end()) {
		_release_lod_source(p_building_id, fade->second);
		lod_transitions.erase(fade);
		lod_eval_valid = false;
	}
	if (rec.lod_tier <= LOD_1 && archetypes[(size_t)rec.arch_idx].kenney_triangles > 0) {
		lod_eval_valid = false;
	}
	const int64_t pid = rec.pool_id;
	bool removed = false;
	if (pid >= 0 && pid < (int64_t)pools.size()) {
		removed = pools[(size_t)pid].pool->remove_instance(p_building_id);
		_sync_pool_visibility(pid);
	}
	building_map.erase(it);
	return removed;
}

Dictionary GigantCityRenderer::verify_all_mappings() const {
	Dictionary out;
	PackedStringArray errors;
	int64_t checked_buildings = 0;
	int64_t checked_pools = 0;
	int64_t s0_slots = 0;

	for (const PoolEntry &pe : pools) {
		const Dictionary pv = pe.pool->verify_mapping();
		checked_pools += 1;
		if (pe.lod_tier >= 0) {
			s0_slots += pe.pool->get_active_count();
		}
		if (!bool(pv["consistent"])) {
			errors.append(String("Pool ") + String::num_int64(pe.pool_id) + " inconsistent");
		}
	}

	for (const auto &kv : building_map) {
		const BuildingRecord &rec = kv.second;
		checked_buildings += 1;
		if (rec.pool_id < 0 || rec.pool_id >= (int64_t)pools.size()) {
			errors.append("Invalid pool_id in building_map");
			continue;
		}
		const Ref<GigantMultiMeshPool> &pool = pools[(size_t)rec.pool_id].pool;
		const int64_t slot = pool->get_instance_index(rec.building_id);
		if (slot < 0 || pool->get_logical_id_at(slot) != rec.building_id) {
			errors.append("Bidirectional mismatch for building_id");
		}
	}

	for (const auto &kv : lod_transitions) {
		const auto building = building_map.find(kv.first);
		const int64_t source = kv.second.previous_pool;
		if (building == building_map.end() || source == building->second.pool_id ||
				pools[(size_t)source].pool->get_instance_index(kv.first) < 0) {
			errors.append("LOD transition source mismatch");
		}
	}
	if (s0_slots != checked_buildings + (int64_t)lod_transitions.size()) {
		errors.append("Unexpected number of S0 instances");
	}

	// Authored lots are exclusive by ID. Legacy aggregate proxies remain exclusive by block.
	int64_t overlap_s0_s1 = 0;
	for (const auto &kv : s1_proxies_by_block) {
		if (kv.second.visible_in_pool) {
			if (kv.second.silhouettes.empty()) {
				const auto rit = s0_block_refcount.find(kv.first);
				overlap_s0_s1 += rit != s0_block_refcount.end() && rit->second > 0;
			} else {
				const Ref<GigantMultiMeshPool> &proxy_pool = pools[(size_t)s1_proxy_pool_id].pool;
				for (const auto &sample : kv.second.silhouettes) {
					overlap_s0_s1 += building_map.count(sample.id) != 0 && proxy_pool->get_instance_index(sample.id) >= 0;
				}
			}
		}
	}
	if (overlap_s0_s1 > 0) {
		errors.append(String("S0/S1 proxy overlap count = ") + String::num_int64(overlap_s0_s1));
	}

	out["ok"] = errors.is_empty();
	out["checked_pools"] = checked_pools;
	out["checked_buildings"] = checked_buildings;
	out["overlap_s0_s1"] = overlap_s0_s1;
	out["errors"] = errors;
	return out;
}

Dictionary GigantCityRenderer::get_stats() const {
	int64_t lod_counts[4] = { 0, 0, 0, 0 };
	int64_t active_pools = 0;
	int64_t ruins = 0;
	for (const int64_t pool_id : ruin_pool_ids) {
		ruins += pools[(size_t)pool_id].pool->get_active_count();
	}
	int64_t total_uploads = 0;
	for (const PoolEntry &pe : pools) {
		if (pe.pool->get_active_count() > 0) {
			active_pools += 1;
		}
		const Dictionary m = pe.pool->get_metrics();
		total_uploads += (int64_t)m["buffer_uploads"];
		if (pe.lod_tier >= 0 && pe.lod_tier < 4) {
			lod_counts[pe.lod_tier] += pe.pool->get_active_count();
		}
	}
	const int64_t s1_active = (s1_proxy_pool_id >= 0)
			? pools[(size_t)s1_proxy_pool_id].pool->get_active_count()
			: 0;
	const int64_t bridges_active = (bridge_pool_id >= 0)
			? pools[(size_t)bridge_pool_id].pool->get_active_count()
			: 0;

	Dictionary out;
	out["archetypes"] = (int64_t)archetypes.size();
	out["s0_chunks"] = (int64_t)s0_chunk_buildings.size();
	out["s1_chunks"] = (int64_t)s1_chunk_blocks.size();
	out["s0_buildings"] = (int64_t)building_map.size();
	out["s0_ruins"] = ruins;
	out["ruin_sets"] = (int64_t)ruin_pool_ids.size();
	out["ruin_capacity_overflows"] = ruin_capacity_overflows;
	out["s0_lod0"] = lod_counts[0];
	out["s0_lod1"] = lod_counts[1];
	out["s0_lod2"] = lod_counts[2];
	out["s0_far"] = lod_counts[3];
	out["s1_proxies"] = s1_active;
	out["bridges"] = bridges_active;
	out["active_pools"] = active_pools;
	out["total_pools"] = (int64_t)pools.size();
	out["buffer_uploads"] = total_uploads;
	out["lod_switches"] = lod_switches;
	out["lod_transitions"] = (int64_t)lod_transitions.size();
	out["lod_overlap_triangles"] = lod_overlap_triangles;
	out["authored_full_model_radius_m"] = authored_full_model_radius;
	out["origin_shifts"] = origin_shifts;
	out["capacity_overflows"] = capacity_overflows;
	out["s1_physics_nodes"] = 0;
	return out;
}

void GigantCityRenderer::clear_instances() {
	for (PoolEntry &pe : pools) {
		pe.pool->reset();
		if (pe.node != nullptr) {
			pe.node->set_visible(false);
		}
	}
	building_map.clear();
	decoration_ids.clear();
	lod_transitions.clear();
	lod_overlap_triangles = 0;
	s0_chunk_buildings.clear();
	s0_block_refcount.clear();
	s0_chunk_blocks.clear();
	s1_proxies_by_block.clear();
	s1_chunk_blocks.clear();
	bridge_map.clear();
	s0_chunk_bridges.clear();
	s1_chunk_bridges.clear();
	lod_eval_valid = false;
}

void GigantCityRenderer::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_palette_only", "enabled"), &GigantCityRenderer::set_palette_only);
	ClassDB::bind_method(D_METHOD("set_height_authority", "height"),
			&GigantCityRenderer::set_height_authority);
	ClassDB::bind_method(D_METHOD("configure_lod_distances", "lod0_m", "lod1_m", "lod2_m",
					"lod1_cast_shadow"),
			&GigantCityRenderer::configure_lod_distances);
	ClassDB::bind_method(D_METHOD("configure_kenney_lod", "shadow_m", "model_m", "triangle_budget", "shadow_passes"),
			&GigantCityRenderer::configure_kenney_lod);
	ClassDB::bind_method(D_METHOD("configure_authored_full_models", "base_radius", "growth_per_tier", "stream_radius"),
			&GigantCityRenderer::configure_authored_full_models);
	ClassDB::bind_method(D_METHOD("set_foundation_depth_m", "depth_m"),
			&GigantCityRenderer::set_foundation_depth_m);
	ClassDB::bind_method(D_METHOD("setup_ruin_pools", "meshes", "material", "capacity"),
			&GigantCityRenderer::setup_ruin_pools);
	ClassDB::bind_method(D_METHOD("register_archetype", "arch_id", "zone_mask", "min_floors",
					"max_floors", "natural_size", "proxy_color", "lod0", "lod1", "lod2", "pool_capacity", "palette_lod2"),
			&GigantCityRenderer::register_archetype, DEFVAL(Variant()));
	ClassDB::bind_method(D_METHOD("setup_shared_pools", "s0_far_mesh", "s0_far_mat", "s0_far_cap",
					"s1_proxy_mesh", "s1_proxy_mat", "s1_proxy_cap",
					"bridge_mesh", "bridge_mat", "bridge_cap"),
			&GigantCityRenderer::setup_shared_pools);
	ClassDB::bind_method(D_METHOD("on_s0_chunk_loaded", "chunk_x", "chunk_z", "city"),
			&GigantCityRenderer::on_s0_chunk_loaded);
	ClassDB::bind_method(D_METHOD("on_s0_chunk_unloaded", "chunk_x", "chunk_z"),
			&GigantCityRenderer::on_s0_chunk_unloaded);
	ClassDB::bind_method(D_METHOD("on_s1_chunk_loaded", "chunk_x", "chunk_z", "city"),
			&GigantCityRenderer::on_s1_chunk_loaded);
	ClassDB::bind_method(D_METHOD("on_s1_chunk_unloaded", "chunk_x", "chunk_z"),
			&GigantCityRenderer::on_s1_chunk_unloaded);
	ClassDB::bind_method(D_METHOD("update_camera_global", "chunk_x", "chunk_z", "offset", "giant_height_m", "pullback_m",
					"focus_offset_xz", "delta"),
			&GigantCityRenderer::update_camera_global, DEFVAL(0.0), DEFVAL(0.0), DEFVAL(Vector2()), DEFVAL(0.0));
	ClassDB::bind_method(D_METHOD("clip_camera_local", "anchor", "camera", "clearance"),
			&GigantCityRenderer::clip_camera_local);
	ClassDB::bind_method(D_METHOD("on_origin_shifted", "offset"),
			&GigantCityRenderer::on_origin_shifted);
	ClassDB::bind_method(D_METHOD("lookup_building", "building_id"),
			&GigantCityRenderer::lookup_building);
	ClassDB::bind_method(D_METHOD("set_world_core", "core"), &GigantCityRenderer::set_world_core);
	ClassDB::bind_method(D_METHOD("apply_destruction", "impacts"), &GigantCityRenderer::apply_destruction);
	ClassDB::bind_method(D_METHOD("remove_building", "building_id"),
			&GigantCityRenderer::remove_building);
	ClassDB::bind_method(D_METHOD("verify_all_mappings"),
			&GigantCityRenderer::verify_all_mappings);
	ClassDB::bind_method(D_METHOD("get_stats"), &GigantCityRenderer::get_stats);
	ClassDB::bind_method(D_METHOD("clear_instances"), &GigantCityRenderer::clear_instances);
}
