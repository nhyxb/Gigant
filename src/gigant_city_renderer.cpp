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
	mmi->set_custom_aabb(AABB(Vector3(-12000.0f, -500.0f, -12000.0f), Vector3(24000.0f, 1500.0f, 24000.0f)));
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
	arch.pool_ids[0] = _create_pool_entry(prefix + String("_LOD0"), (int32_t)p_arch_id, LOD_0,
			p_lod0, Ref<Material>(), p_pool_capacity, false, true);
	if (arch.pool_ids[0] < 0) {
		return false;
	}
	if (p_lod1 == p_lod0 && p_lod2.is_null() && kenney_triangle_budget > 0) {
		// The catalog supplies one indexed triangle surface for each Kenney model.
		const Ref<ArrayMesh> mesh = p_lod0;
		if (mesh.is_valid() && mesh->get_surface_count() == 1) {
			arch.kenney_triangles = mesh->surface_get_array_index_len(0) / 3;
		}
	}
	if (p_lod1.is_valid() && p_lod1 != p_lod2 && (p_lod1 != p_lod0 || arch.kenney_triangles > 0)) {
		arch.pool_ids[1] = _create_pool_entry(prefix + String("_LOD1"), (int32_t)p_arch_id, LOD_1,
				p_lod1, Ref<Material>(), p_pool_capacity, false, arch.kenney_triangles == 0 && lod1_cast_shadow);
	}
	if (p_lod2.is_valid() && p_lod2 != p_lod0) {
		arch.standard_lod2 = p_lod2;
		arch.palette_lod2 = p_palette_lod2;
		arch.pool_ids[2] = _create_pool_entry(prefix + String("_LOD2"), (int32_t)p_arch_id, LOD_2,
				palette_only && p_palette_lod2.is_valid() ? p_palette_lod2 : p_lod2,
				Ref<Material>(), p_pool_capacity, false, false);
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

Basis GigantCityRenderer::_basis_from_orient_and_scale(int32_t p_orient_deg, const Vector3 &p_scale) {
	Vector3 cx(1.0f, 0.0f, 0.0f);
	Vector3 cy(0.0f, 1.0f, 0.0f);
	Vector3 cz(0.0f, 0.0f, 1.0f);
	switch (p_orient_deg) {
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
				const Vector3 size = record.far_scale_vec;
				const float base = foundation_depth_m * record.scale_vec.y;
				const AABB local_box(Vector3(-size.x * 0.5f, -base, -size.z * 0.5f), size + Vector3(0, base, 0));
				const Transform3D pose(_basis_from_orient_and_scale(record.orient_deg, Vector3(1, 1, 1)),
						Vector3(record.world_x - origin_x, record.placed_y, record.world_z - origin_z));
				const AABB bounds = pose.xform(local_box).grow(clearance);
				if (bounds.has_point(p_anchor)) {
					continue;
				}
				Vector3 cut;
				if (bounds.intersects_segment(p_anchor, p_camera, &cut)) {
					nearest = std::min(nearest, std::max(0.0f, (cut - p_anchor).length() / distance - 0.002f));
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
	return slots;
}

int64_t GigantCityRenderer::_ruin_pool_of(int64_t p_building_id) const {
	if (ruin_pool_ids.empty()) {
		return -1;
	}
	return ruin_pool_ids[size_t(splitmix64((uint64_t)p_building_id) % ruin_pool_ids.size())];
}

void GigantCityRenderer::_place_ruin(int64_t p_id, double p_wx, double p_wz, const Vector3 &p_size,
		int32_t p_orient_deg) {
	const int64_t pool_id = _ruin_pool_of(p_id);
	if (pool_id < 0 || height.is_null() || world_core.is_null()) {
		return;
	}
	auto &pool = pools[(size_t)pool_id].pool;
	if (pool->get_active_count() >= pool->get_capacity()) {
		++ruin_capacity_overflows;
		return;
	}
	const double local_x = p_wx - double(origin_chunk_x) * CHUNK_M - origin_off_x;
	const double local_z = p_wz - double(origin_chunk_z) * CHUNK_M - origin_off_z;
	// Rest on the lowest ground under the footprint and sink in slightly, so the
	// pile stays seated on slopes and inside the crater its building fell into.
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
	// The permanent ID picks the set; a second hash varies the stretch and shade.
	const uint64_t variety = splitmix64((uint64_t)p_id >> 7);
	const float stretch = 0.90f + 0.20f * float((variety >> 40) & 0xFFu) / 255.0f;
	const float shade = 0.90f + 0.20f * float((variety >> 48) & 0xFFu) / 255.0f;
	const Vector3 scaled(p_size.x * stretch, p_size.y, p_size.z * (2.0f - stretch));
	const Transform3D pose(_basis_from_orient_and_scale(p_orient_deg, scaled),
			Vector3(local_x, ground_y - p_size.y * 0.15, local_z));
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
	if (record.visible_in_pool) {
		pools[s1_proxy_pool_id].pool->remove_instance(record.proxy_id);
		record.visible_in_pool = false;
		_sync_pool_visibility(s1_proxy_pool_id);
	}
	record.remaining = remaining;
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
	const auto sit = s0_block_refcount.find(p_block_key);
	const bool hidden = pr.remaining == 0 || (sit != s0_block_refcount.end() && sit->second > 0);
	PoolEntry &s1_pe = pools[(size_t)s1_proxy_pool_id];

	if (hidden && pr.visible_in_pool) {
		s1_pe.pool->remove_instance(pr.proxy_id);
		pr.visible_in_pool = false;
		_sync_pool_visibility(s1_proxy_pool_id);
	} else if (!hidden && !pr.visible_in_pool) {
		if (s1_pe.pool->get_active_count() < s1_pe.pool->get_capacity()) {
			if (s1_pe.pool->add_instance_colored(pr.proxy_id, pr.transform, pr.color)) {
				pr.visible_in_pool = true;
				_sync_pool_visibility(s1_proxy_pool_id);
			}
		} else {
			capacity_overflows += 1;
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

	const Array buildings = p_city["buildings"];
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
		const int32_t orient_deg = (int32_t)(int64_t)b["orient_deg"];
		const Vector3 ruin_size(sw * 0.82, std::clamp(height_m * 0.16, 1.1, 5.0), sd * 0.82);
		if (std::binary_search(collapsed.begin(), collapsed.end(), uint64_t(bid))) {
			_place_ruin(bid, wx, wz, ruin_size, orient_deg);
			owned_ids.push_back(bid);
			continue;
		}

		const int32_t arch_idx = _select_archetype(category, floors, (uint64_t)bid);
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
		if (height.is_valid()) {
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
		int32_t tier = arch.kenney_triangles > 0 ? LOD_S0_FAR : _choose_lod_tier(arch, _distance_to_camera(probe), -1);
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
		rec.scale_vec = Vector3((float)scale_xz, (float)scale_y, (float)scale_xz);
		rec.far_scale_vec = Vector3(
				arch.natural_size.x * (float)scale_xz,
				arch.natural_size.y * (float)scale_y,
				arch.natural_size.z * (float)scale_xz);
		{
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
			rec.original_height = h_max;
			rec.original_count = rec.remaining = bcnt;
			rec.visible_in_pool = false;

			s1_proxies_by_block[bkey] = rec;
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
				if (pit->second.visible_in_pool && s1_proxy_pool_id >= 0) {
					pools[(size_t)s1_proxy_pool_id].pool->remove_instance(pit->second.proxy_id);
					_sync_pool_visibility(s1_proxy_pool_id);
				}
				s1_proxies_by_block.erase(pit);
			}
		}
		s1_chunk_blocks.erase(it);
	}
	_release_bridge_refs(p_chunk_x, p_chunk_z, false);
}

int64_t GigantCityRenderer::update_camera_global(int64_t p_chunk_x, int64_t p_chunk_z,
		const Vector3 &p_offset, double p_giant_height_m, double p_pullback_m, const Vector2 &p_focus_offset_xz) {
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
				std::abs(lod2_extension_m - last_lod2_extension_m) < LOD_HYSTERESIS_M * 0.5) {
			return 0;
		}
	}
	last_lod_eval_gx = cam_gx;
	last_lod_eval_gy = cam_gy;
	last_lod_eval_gz = cam_gz;
	last_lod_focus_gx = focus_gx;
	last_lod_focus_gz = focus_gz;
	last_lod2_extension_m = lod2_extension_m;
	lod_eval_valid = true;

	int64_t switched = 0;
	struct KenneyCandidate {
		BuildingRecord *building;
		double distance;
		int32_t tier = LOD_S0_FAR;
	};
	std::vector<KenneyCandidate> candidates;
	for (auto &kv : building_map) {
		BuildingRecord &rec = kv.second;
		const Archetype &arch = archetypes[(size_t)rec.arch_idx];
		if (arch.kenney_triangles == 0) {
			const int32_t tier = _choose_lod_tier(arch, _distance_to_camera(rec), rec.lod_tier);
			switched += _switch_lod_tier(rec, tier);
		} else {
			const double distance = _distance_to_focus(rec);
			const double model_exit_margin = rec.lod_tier <= LOD_1 ? LOD_HYSTERESIS_M : 0.0;
			if (distance <= kenney_model_m + model_exit_margin) {
				candidates.push_back({ &rec, distance });
			} else {
				switched += _switch_lod_tier(rec, LOD_S0_FAR);
			}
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
		const int64_t triangles = archetypes[(size_t)rec.arch_idx].kenney_triangles;
		if (remaining < triangles) {
			// Keep a contiguous detailed area, including in dense city centers.
			break;
		}
		const int64_t shadow_cost = triangles * kenney_shadow_passes;
		const double shadow_exit_margin = rec.lod_tier == LOD_0 ? LOD_HYSTERESIS_M : 0.0;
		const bool casts_shadow = candidate.distance <= kenney_shadow_m + shadow_exit_margin &&
				remaining >= triangles + shadow_cost;
		candidate.tier = casts_shadow ? LOD_0 : LOD_1;
		remaining -= triangles + (casts_shadow ? shadow_cost : 0);
	}
	// Free slots before moving new buildings in, furthest demotions first.
	for (auto it = candidates.rbegin(); it != candidates.rend(); ++it) {
		if (it->tier > it->building->lod_tier) {
			switched += _switch_lod_tier(*it->building, it->tier);
		}
	}
	for (const KenneyCandidate &candidate : candidates) {
		switched += _switch_lod_tier(*candidate.building, candidate.tier);
	}
	return switched;
}

bool GigantCityRenderer::_switch_lod_tier(BuildingRecord &p_rec, int32_t p_tier) {
	if (p_tier == p_rec.lod_tier) {
		return false;
	}
	const int64_t pool_id = _pool_for_tier(archetypes[(size_t)p_rec.arch_idx], p_tier);
	if (pool_id < 0 || pool_id == p_rec.pool_id) {
		return false;
	}
	PoolEntry &next = pools[(size_t)pool_id];
	if (next.pool->get_active_count() >= next.pool->get_capacity()) {
		capacity_overflows += 1;
		return false;
	}
	const Transform3D xf = _make_building_transform(p_rec, p_tier);
	const bool inserted = next.use_colors
			? next.pool->add_instance_colored(p_rec.building_id, xf, p_rec.far_color)
			: next.pool->add_instance(p_rec.building_id, xf);
	if (!inserted) {
		return false;
	}
	pools[(size_t)p_rec.pool_id].pool->remove_instance(p_rec.building_id);
	_sync_pool_visibility(p_rec.pool_id);
	p_rec.lod_tier = p_tier;
	p_rec.pool_id = pool_id;
	_sync_pool_visibility(pool_id);
	lod_switches += 1;
	return true;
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
	out["slot_index"] = slot;
	out["transform"] = xf;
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

	for (const PoolEntry &pe : pools) {
		const Dictionary pv = pe.pool->verify_mapping();
		checked_pools += 1;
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

	// 检查 S0 活跃街区与 S1 可见 Proxy 严格互斥。
	int64_t overlap_s0_s1 = 0;
	for (const auto &kv : s1_proxies_by_block) {
		if (kv.second.visible_in_pool) {
			auto rit = s0_block_refcount.find(kv.first);
			if (rit != s0_block_refcount.end() && rit->second > 0) {
				overlap_s0_s1 += 1;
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
					"focus_offset_xz"),
			&GigantCityRenderer::update_camera_global, DEFVAL(0.0), DEFVAL(0.0), DEFVAL(Vector2()));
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
