#ifndef GIGANT_CITY_RENDERER_H
#define GIGANT_CITY_RENDERER_H

#include <godot_cpp/classes/material.hpp>
#include <godot_cpp/classes/mesh.hpp>
#include <godot_cpp/classes/multi_mesh.hpp>
#include <godot_cpp/classes/multi_mesh_instance3d.hpp>
#include <godot_cpp/classes/node3d.hpp>
#include <godot_cpp/variant/aabb.hpp>
#include <godot_cpp/variant/color.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/transform3d.hpp>
#include <godot_cpp/variant/vector3.hpp>

#include "gigant_multimesh.h"
#include "gigant_terrain_height.h"
#include "gigant_world_core.h"

#include <cstdint>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace godot {

/// 阶段 2 第三步：城市分组 MultiMesh 渲染与 S0/S1/桥梁/浮动原点管理器（ADR-17 §3）。
///
/// 职责：
///   * S0 精细渲染圈：按（建筑原型 × LOD 级）分组管理 MultiMeshInstance3D + GigantMultiMeshPool，
///     并维护共享 S0FarPool 承载远距 S0 建筑，保持“uint64 永久建筑 ID ↔ (pool, slot)”双向映射；
///   * S1 远景圈（2–8 km）：渲染街区级合并 Proxy 块体（零物理节点），自动避让 S0 活跃街区；
///   * 跨河桥梁锚点：挂载极简桥梁占位实例（S0/S1 去重引用计数，零物理节点）；
///   * 浮动原点联动：on_origin_shifted 批量平移全部池内实例变换并调用 reset_physics_interpolation()；
///   * 缓坡/台地防悬空：结合建筑归一化 5.0 m 地基基座，采样足印四角取贴地高程，杜绝悬空或倒置。
class GigantCityRenderer : public Node3D {
	GDCLASS(GigantCityRenderer, Node3D)

public:
	static constexpr int64_t ZONE_BIT_SUBURB = 1;
	static constexpr int64_t ZONE_BIT_RESIDENTIAL = 2;
	static constexpr int64_t ZONE_BIT_COMMERCIAL = 4;
	static constexpr int64_t ZONE_BIT_INDUSTRIAL = 8;
	static constexpr int64_t ZONE_BIT_CBD = 16;

	static constexpr int32_t LOD_0 = 0;
	static constexpr int32_t LOD_1 = 1;
	static constexpr int32_t LOD_2 = 2;
	static constexpr int32_t LOD_S0_FAR = 3;

	GigantCityRenderer();
	~GigantCityRenderer() override;

	/// 设置权威高度源（用于贴地高程、S1 块基座与桥梁桥面采样）。
	void set_height_authority(const Ref<GigantTerrainHeight> &p_height);

	void set_world_core(const Ref<GigantWorldCore> &p_core);
	Array apply_destruction(const Array &p_impacts);

	/// 配置 LOD 切换阈值与阴影投射策略（带 12 m 滞后环防抖）。
	void configure_lod_distances(double p_lod0_m, double p_lod1_m, double p_lod2_m,
			bool p_lod1_cast_shadow);
	void configure_kenney_lod(double p_shadow_m, double p_model_m, int64_t p_triangle_budget,
			int32_t p_shadow_passes);
	void configure_authored_full_models(double p_base_radius, double p_growth_per_tier, double p_stream_radius);
	void set_palette_only(bool p_enabled);

	/// 注册建筑原型（LOD0 必填，LOD1/LOD2 可为空；内部创建对应 GigantMultiMeshPool）。
	bool register_archetype(int64_t p_arch_id, int64_t p_zone_mask, int64_t p_min_floors,
			int64_t p_max_floors, const Vector3 &p_natural_size, const Color &p_proxy_color,
			const Ref<Mesh> &p_lod0, const Ref<Mesh> &p_lod1, const Ref<Mesh> &p_lod2,
			int64_t p_pool_capacity, const Ref<Mesh> &p_palette_lod2 = Ref<Mesh>());

	/// 初始化共享远景/桥梁池（S0FarPool、S1ProxyPool、BridgePool）。
	bool setup_shared_pools(const Ref<Mesh> &p_s0_far_mesh, const Ref<Material> &p_s0_far_mat,
			int64_t p_s0_far_cap, const Ref<Mesh> &p_s1_proxy_mesh, const Ref<Material> &p_s1_proxy_mat,
			int64_t p_s1_proxy_cap, const Ref<Mesh> &p_bridge_mesh, const Ref<Material> &p_bridge_mat,
			int64_t p_bridge_cap);

	/// 四套程序化废墟堆共享同一材质，各自成一个尾部交换池（ADR-20 表现层附录 §3）。
	bool setup_ruin_pools(const Array &p_meshes, const Ref<Material> &p_material, int64_t p_capacity);

	/// 设置地基基座深度（默认 5.0 m，与资产目录归一化对齐）。
	void set_foundation_depth_m(double p_depth_m);

	/// S0 城市区块挂载/卸载。
	void on_s0_chunk_loaded(int64_t p_chunk_x, int64_t p_chunk_z, const Dictionary &p_city);
	void on_s0_chunk_unloaded(int64_t p_chunk_x, int64_t p_chunk_z);

	/// S1 远景区块挂载/卸载（街区 Proxy 与桥梁占位，零物理节点）。
	void on_s1_chunk_loaded(int64_t p_chunk_x, int64_t p_chunk_z, const Dictionary &p_city);
	void on_s1_chunk_unloaded(int64_t p_chunk_x, int64_t p_chunk_z);

	/// 相机移动更新 S0 动态 LOD（移动 >= 16 m 触发增量重评）。
	int64_t update_camera_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset,
			double p_giant_height_m = 0.0, double p_pullback_m = 0.0,
			const Vector2 &p_focus_offset_xz = Vector2(), double p_delta = 0.0);

	/// Trim a follow camera's local-space offset against nearby streamed bounds.
	Vector3 clip_camera_local(const Vector3 &p_anchor, const Vector3 &p_camera, double p_clearance) const;

	/// 浮动原点平移联动（同步平移全部 MultiMesh 实例并重置物理插值）。
	Dictionary on_origin_shifted(const Vector3 &p_offset);

	/// 查询永久建筑 ID 当前所在池与槽位。
	Dictionary lookup_building(int64_t p_building_id) const;

	/// 按永久 ID O(1) 尾部交换移除单栋建筑（验证双向映射与未来破坏通路）。
	bool remove_building(int64_t p_building_id);

	/// 校验全部池与 building_map 100% 双向一致。
	Dictionary verify_all_mappings() const;

	/// 渲染与池化统计。
	Dictionary get_stats() const;

	/// 清空全部已挂载建筑/Proxy/桥梁（保留原型注册）。
	void clear_instances();

	static void _bind_methods();

private:
	struct ChunkKey {
		int64_t x = 0;
		int64_t z = 0;
		bool operator==(const ChunkKey &o) const { return x == o.x && z == o.z; }
	};
	struct ChunkKeyHash {
		size_t operator()(const ChunkKey &k) const {
			const uint64_t h = ((uint64_t)k.x * 0xBF58476D1CE4E5B9ULL)
					^ ((uint64_t)k.z * 0x94D049BB133111EBULL);
			return (size_t)(h ^ (h >> 32));
		}
	};

	struct PoolEntry {
		int64_t pool_id = -1;
		int32_t arch_id = -1;
		int32_t lod_tier = -1;
		MultiMeshInstance3D *node = nullptr;
		Ref<MultiMesh> multimesh;
		Ref<GigantMultiMeshPool> pool;
		bool use_colors = false;
	};

	struct Archetype {
		int64_t arch_id = 0;
		int64_t zone_mask = 0;
		int64_t min_floors = 0;
		int64_t max_floors = 100;
		Vector3 natural_size = Vector3(10.0f, 10.0f, 10.0f);
		Color proxy_color = Color(0.8f, 0.8f, 0.8f, 1.0f);
		int64_t pool_ids[3] = { -1, -1, -1 }; // LOD0, LOD1, LOD2
		int32_t kenney_triangles = 0;
		int32_t kenney_mid_triangles = 0;
		bool fixed_authored_lod = false;
		Ref<Mesh> standard_lod2;
		Ref<Mesh> palette_lod2;
	};

	struct BuildingRecord {
		int64_t building_id = 0;
		int64_t chunk_x = 0;
		int64_t chunk_z = 0;
		int64_t block_x = 0;
		int64_t block_z = 0;
		int32_t arch_idx = 0;
		int32_t lod_tier = LOD_0;
		int64_t pool_id = -1;
		double world_x = 0.0;
		double world_z = 0.0;
		double placed_y = 0.0;
		Vector3 ruin_size;
		double orient_deg = 0.0;
		bool decoration = false;
		Vector3 scale_vec = Vector3(1.0f, 1.0f, 1.0f);
		Vector3 far_scale_vec = Vector3(10.0f, 10.0f, 10.0f);
		Color far_color = Color(0.8f, 0.8f, 0.8f, 1.0f);
	};

	struct LodTransition {
		int64_t previous_pool;
		int64_t overlap_triangles;
		double elapsed = 0.0;
	};

	struct S1ProxyRecord {
		struct Silhouette {
			int64_t id;
			ChunkKey chunk;
			Transform3D transform;
			Color color;
			bool destroyed = false;
		};
		std::vector<Silhouette> silhouettes;
		int64_t proxy_id = 0;
		int64_t chunk_x = 0;
		int64_t chunk_z = 0;
		int64_t block_x = 0;
		int64_t block_z = 0;
		Transform3D transform;
		Color color;
		double original_height = 0;
		int64_t original_count = 0;
		int64_t remaining = 0;
		bool visible_in_pool = false;
	};

	struct BridgeRecord {
		int64_t bridge_id = 0;
		int32_t ref_count = 0;
		Transform3D transform;
	};

	struct OwnerTag {
		int64_t chunk_x = 0;
		int64_t chunk_z = 0;
		int32_t ring = 0; // 1 = S0, 2 = S1
		bool operator==(const OwnerTag &o) const {
			return chunk_x == o.chunk_x && chunk_z == o.chunk_z && ring == o.ring;
		}
	};

	Ref<GigantTerrainHeight> height;
	Ref<GigantWorldCore> world_core;
	double lod0_m = 180.0;
	double lod1_m = 360.0;
	double lod2_m = 540.0;
	bool lod1_cast_shadow = true;
	bool palette_only = false;
	double foundation_depth_m = 5.0;
	double kenney_shadow_m = 0.0;
	double kenney_model_m = 0.0;
	double authored_full_model_radius = 0.0;
	double authored_full_model_base = 0.0;
	double authored_full_model_step = 0.0;
	double authored_stream_radius = 0.0;
	double last_authored_radius = 0.0;
	int64_t kenney_triangle_budget = 0;
	int32_t kenney_shadow_passes = 0;

	// 相机与浮动原点全局状态（ADR-08 / ADR-10）
	double cam_gx = 0.0;
	double cam_gy = 0.0;
	double cam_gz = 0.0;
	double last_lod_eval_gx = 0.0;
	double last_lod_eval_gy = 0.0;
	double last_lod_eval_gz = 0.0;
	double focus_gx = 0.0;
	double focus_gz = 0.0;
	double last_lod_focus_gx = 0.0;
	double last_lod_focus_gz = 0.0;
	double lod1_extension_m = 0.0;
	double lod2_extension_m = 0.0;
	double last_lod2_extension_m = 0.0;
	bool lod_eval_valid = false;
	int64_t origin_chunk_x = 0;
	int64_t origin_chunk_z = 0;
	double origin_off_x = 0.0;
	double origin_off_z = 0.0;

	// 池注册表
	std::vector<PoolEntry> pools;
	std::vector<Archetype> archetypes;
	int64_t s0_far_pool_id = -1;
	int64_t s1_proxy_pool_id = -1;
	int64_t bridge_pool_id = -1;
	std::vector<int64_t> ruin_pool_ids;
	int64_t ruin_capacity_overflows = 0;

	// 活跃实例跟踪
	std::unordered_map<int64_t, BuildingRecord> building_map;
	std::unordered_set<int64_t> decoration_ids;
	std::unordered_map<int64_t, LodTransition> lod_transitions;
	int64_t lod_overlap_triangles = 0;
	std::unordered_map<ChunkKey, std::vector<int64_t>, ChunkKeyHash> s0_chunk_buildings;
	std::unordered_map<ChunkKey, int32_t, ChunkKeyHash> s0_block_refcount;
	std::unordered_map<ChunkKey, std::vector<int64_t>, ChunkKeyHash> s0_chunk_blocks;

	std::unordered_map<ChunkKey, S1ProxyRecord, ChunkKeyHash> s1_proxies_by_block;
	std::unordered_map<ChunkKey, std::vector<ChunkKey>, ChunkKeyHash> s1_chunk_blocks;

	std::unordered_map<int64_t, BridgeRecord> bridge_map;
	std::unordered_map<ChunkKey, std::vector<int64_t>, ChunkKeyHash> s0_chunk_bridges;
	std::unordered_map<ChunkKey, std::vector<int64_t>, ChunkKeyHash> s1_chunk_bridges;

	// 统计
	int64_t lod_switches = 0;
	int64_t origin_shifts = 0;
	int64_t capacity_overflows = 0;
	int64_t last_impact_id = 0;

	int64_t _create_pool_entry(const String &p_name, int32_t p_arch_id, int32_t p_lod_tier,
			const Ref<Mesh> &p_mesh, const Ref<Material> &p_override_mat, int64_t p_capacity,
			bool p_use_colors, bool p_cast_shadow);
	int32_t _select_archetype(int64_t p_category, int64_t p_floors, uint64_t p_building_id) const;
	int32_t _choose_lod_tier(const Archetype &p_arch, double p_dist, int32_t p_current_tier) const;
	int64_t _pool_for_tier(const Archetype &p_arch, int32_t p_tier) const;
	int64_t _kenney_cost(const Archetype &p_arch, int32_t p_tier) const;
	int32_t _authored_lod(const BuildingRecord &p_rec, int32_t p_current_tier) const;
	bool _switch_lod_tier(BuildingRecord &p_rec, int32_t p_tier, bool p_crossfade = false);
	void _advance_lod_transitions(double p_delta);
	void _release_lod_source(int64_t p_building_id, const LodTransition &p_transition);
	Transform3D _make_building_transform(const BuildingRecord &p_rec, int32_t p_tier) const;
	void _sync_pool_visibility(int64_t p_pool_id);
	double _distance_to_camera(const BuildingRecord &p_rec) const;
	double _distance_to_focus(const BuildingRecord &p_rec) const;
	void _add_bridge_refs(int64_t p_chunk_x, int64_t p_chunk_z, const Dictionary &p_city, bool p_is_s0);
	void _release_bridge_refs(int64_t p_chunk_x, int64_t p_chunk_z, bool p_is_s0);
	bool _remove_building(int64_t p_building_id);
	bool _footprint_clears_mesh(const AABB &p_bounds, const Transform3D &p_pose) const;
	void _clear_footprint_objects();
	int64_t _ruin_pool_of(int64_t p_building_id) const;
	void _place_ruin(int64_t p_id, double p_wx, double p_wz, const Vector3 &p_size, double p_orient_deg);
	void _refresh_ruin_heights(const std::vector<int64_t> &p_ids);
	void _collapse_active_building(int64_t p_id);
	void _refresh_s1_proxy_damage(const ChunkKey &p_block_key);
	void _remove_s1_proxy_instances(S1ProxyRecord &p_record);
	void _refresh_s1_proxy_visibility(const ChunkKey &p_block_key);

	static Basis _basis_from_orient_and_scale(double p_orient_deg, const Vector3 &p_scale);
	static Color _zone_proxy_color(int64_t p_zone);
	static int64_t _hash_pair(int64_t p_salt, int64_t p_a, int64_t p_b);
};

} // namespace godot

#endif // GIGANT_CITY_RENDERER_H
