#ifndef GIGANT_TERRAIN_H
#define GIGANT_TERRAIN_H

#include <godot_cpp/classes/image.hpp>
#include <godot_cpp/classes/image_texture.hpp>
#include <godot_cpp/classes/mesh_instance3d.hpp>
#include <godot_cpp/classes/node3d.hpp>
#include <godot_cpp/classes/shader.hpp>
#include <godot_cpp/classes/shader_material.hpp>
#include <godot_cpp/templates/vector.hpp>
#include <godot_cpp/variant/color.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_string_array.hpp>
#include <godot_cpp/variant/packed_vector3_array.hpp>
#include <godot_cpp/variant/vector2.hpp>
#include <godot_cpp/variant/vector3.hpp>
#include <godot_cpp/variant/vector4.hpp>

#include "gigant_terrain_height.h"
#include "gigant_world_core.h"

#include <cstdint>
#include <unordered_map>
#include <vector>

namespace godot {

/// 正式 Toroidal 2.5D Clipmap 地形（ADR-15 §5；PoC-04 `GigantClipmapTerrain` 的正式化后继，
/// PoC 类保留于 src 作为基准回归存档，两者并存至阶段 2 结束）。
///
/// 结构（沿用 PoC-04 已验证拓扑，ADR-14 §3.1）：
///   * level_count 级嵌套 clipmap（默认 8 级），每级 128 格、间距 s = 2^level ∈ [1, 2^(levels-1)]，
///     L0 全方形 + 其余环形（孔 64 格），裙边遮挡 LOD 硬切换接缝；
///   * 每级一张 129×129 R32F 高度纹理 + VTF 顶点位移（H2 已验证，ADR-06 §7）；
///   * 8 级默认覆盖 128 m – 16 km ≥ S1 上限 8 km。
///
/// toroidal 存储（消除 PoC-04 跨 64 m 瓦片 24.825 ms 全量重索引尖峰，ADR-15 §5.3）：
///   * 存储槽位 = 世界格点 mod 129（`slot = euclid_mod(world_cell, 129)`），数据永不整体搬移；
///   * 窗口起点 S = floor(C/s) − 64（C = 相机全局位置，不再 64 m 吸附）；
///   * 相机任意移动只重算"新窗口 ∖ 旧窗口"的 L 形暴露带（约每米移动 257 纹素/级的比例增量）；
///   * |Δcell| ≥ 129 的瞬移退化为该级全量重算（计数观测 full_regens）。
///
/// 浮动原点（ADR-10 / ADR-15 §5.3）：窗口与存储全局锚定 ⇒ origin_shifted 只平移层级节点，
/// 纹理字节与 uniform 按位不变（结构零重索引）。
///
/// 高度权威 = GigantTerrainHeight（多层宏观地貌，含 CraterStamp 渲染层陨坑差分）。
class GigantTerrain : public Node3D {
	GDCLASS(GigantTerrain, Node3D)

public:
	static constexpr int64_t DEFAULT_LEVEL_COUNT = 8; ///< 覆盖 128 m – 16 km
	static constexpr int64_t MAX_LEVEL_COUNT = 9; ///< s ≤ 256 m/格（更大的远景按需另立决策）
	static constexpr int64_t CELLS_PER_SIDE = 128; ///< 每级格数（129×129 顶点/纹素）
	static constexpr int64_t CHUNK_M = 64; ///< ADR-08 区块边长

	GigantTerrain();
	~GigantTerrain() override;

	/// 一次性构建（网格/材质/纹理/层级节点 + 全量初始烘焙）。shader 由 GDScript preload 后传入
	/// （保证导出依赖扫描收录 .gdshader）。height 为共享权威高度源（物理圈同源）。
	bool setup(int64_t p_world_seed, const Ref<Shader> &p_shader,
			const Ref<GigantTerrainHeight> &p_height, int64_t p_level_count,
			int64_t p_cam_chunk_x, int64_t p_cam_chunk_z, const Vector3 &p_cam_offset);

	/// 每帧传入相机全局位置：toroidal 增量滚动——每级只重算新暴露的 L 形带。
	/// 返回 { shifted, levels_shifted, scroll_usec, texels_recomputed, full_regens,
	///        teleport_full_regens, shift_cells_x, shift_cells_z, center_chunk_x, center_chunk_z }。
	Dictionary set_camera_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset);
	// Advance at most one logical level per frame. Returns the radius covered by
	// the active window after its coarsest texel and seam margin are reserved.
	double update_horizon(double p_requested_radius_m, bool p_keep_ground_detail);

	/// GigantFloatingOrigin.origin_shifted(offset) 联动：层级节点位置 += offset，origin 全局 −= offset；
	/// 窗口/存储/u_wrap 按位不变（断言 regens 不增）。返回 { elapsed_usec, shifted_nodes,
	/// origin_chunk_x, origin_chunk_z, regens }。
	Dictionary on_origin_shifted(const Vector3 &p_offset);

	/// 单次 CraterStamp 渲染层写入（ADR-05 §3.2 唯一足印凹陷通道）：陨坑入权威高度源 →
	/// 各级仅重算受影响世界格点（torus 槽位直写）→ 纹理发布。返回 { elapsed_usec,
	/// touched_texels, levels_updated, crater_index }。
	Dictionary stamp_crater(int64_t p_chunk_x, int64_t p_chunk_z, const Vector2 &p_offset,
			double p_semi_a, double p_semi_b, double p_rotation_deg, double p_depth);

	/// 清空陨坑并全量重算（重置基准）。返回 { elapsed_usec, levels }。
	Dictionary reset_heights();

	void set_world_core(const Ref<GigantWorldCore> &p_core);
	void set_regional_city_surface(const Ref<GigantCityGenerator> &p_city, bool p_enabled);
	void set_city_color_atlas(const Ref<Texture2D> &p_texture);
	void set_city_color_blend(double p_blend);
	void clear_streamed_surface_control();
	int64_t apply_crater_changes(const Array &p_impacts);

	// ---- 地表控制与 u_layer3_control 路网/城市/浅滩写入（ADR-16 §9 / ADR-17 §4）----
	/// 开启或关闭地表控制渲染（同步更新全部层级 u_layer3_control；开启时全量刷新当前窗口遮罩）。
	void enable_surface_control(bool p_enabled);
	bool is_surface_control_enabled() const;
	/// 写入某 64 m 区块的 16×16 @4 m 路网权重与城市硬化权重，按 toroidal 槽位覆写覆盖层级。
	bool set_chunk_surface_control(int64_t p_chunk_x, int64_t p_chunk_z,
			const PackedFloat32Array &p_surface_16x16, float p_urban_weight, bool p_flush_now = false);
	/// 清除某 64 m 区块的路网与硬化权重（保留河道），用于流式卸载时回收。
	void clear_chunk_surface_control(int64_t p_chunk_x, int64_t p_chunk_z, bool p_flush_now = false);
	/// 批量提交脏地表遮罩纹理到 GPU（返回本次更新的层级数）。
	int64_t flush_surface_control();
	/// 读取某级 toroidal 槽位现值（RGBA8 归一化 Color；测试断言用）。
	Color read_surface_slot(int64_t p_level, int64_t p_slot_x, int64_t p_slot_z) const;
	/// 读取某级 u_layer3_control uniform（测试断言用）。
	Vector4 get_layer3_control(int64_t p_level) const;

	/// 渲染层真值采样（含陨坑；与 GigantTerrainHeight.sample_global 同源）。
	float sample_height_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) const;

	/// Height of the surface the Clipmap actually draws at a world position, including
	/// the relief attenuation. It follows the level choice, seam stitching, triangle
	/// split and relief fade of the terrain shader, so
	/// ground-hugging geometry can be placed on the rendered surface (ADR-20 表现层附录 §4).
	double surface_height(double p_wx, double p_wz) const;
	/// Grid spacing in metres of the level that draws a world position.
	int64_t surface_spacing(double p_wx, double p_wz) const;
	// World-space extent of a level before its inner seam is stitched.
	struct SurfaceWindow {
		int64_t x, z, spacing;
	};
	SurfaceWindow surface_window(int64_t p_level) const;
	void set_footprint_surface(const Ref<ImageTexture> &p_shapes, const Ref<ImageTexture> &p_bins);
	void enable_footprint_surface(bool p_enabled);

	// Relief attenuation (ADR-20 表现层附录 §2). Only hill and ridge relief is scaled;
	// footprint depth stays. The area within p_inner_m of the focus keeps its full relief.
	void set_relief_scale(double p_scale);
	void set_macro_blend(double p_blend);
	void set_horizon_far(double p_distance);
	void set_giant_shadow(const Ref<Texture2D> &p_mask, const Vector3 &p_center,
			const Vector3 &p_u, const Vector3 &p_v, double p_strength);
	void set_relief_focus(double p_wx, double p_wz, double p_inner_m, double p_outer_m);
	double get_relief_scale() const { return relief_scale; }

	/// 读取某级存储槽位现值（R32F；快照/一致性断言用）。
	float read_slot(int64_t p_level, int64_t p_slot_x, int64_t p_slot_z) const;

	/// 世界格点在某级的存储槽位（测试核对 torus 编址）。
	static int64_t slot_index(int64_t p_world_cell);

	/// 某级窗口与 uniform 状态：{ level, spacing, extent, start_cell_x, start_cell_z,
	/// wrap_x, wrap_z, texel_count, verts, tris, texture_bytes, node_pos_local }。
	Dictionary get_level_stats(int64_t p_level) const;

	/// torus 一致性校验：对每级窗口内确定性抽样世界格点，断言存储值 == 权威重算（按位一致合同）。
	/// 返回 { ok, errors, checked, mismatched }。
	Dictionary verify_consistency(int64_t p_samples_per_level) const;

	/// 全量重索引基准（不改变状态；供同机比值对照 PoC-04 真机 24.825 ms 信息项）。
	/// 返回 { elapsed_usec, texels }。
	Dictionary full_reindex_benchmark() const;

	/// 生命周期与结构统计：{ levels, cells_per_side, world_seed, terrain_height_version,
	/// scrolls, full_regens, origin_shifts, craters, total_scroll_usec, total_full_regen_usec,
	/// last_scroll_usec, last_scroll_texels, vertices, triangles, draw_calls, vram_bytes }。
	Dictionary get_stats() const;

	int64_t get_level_count() const;
	bool is_initialized() const { return initialized; }
	int64_t get_base_level() const { return base_level; }

	static void _bind_methods();

private:
	int64_t level_count = 0;
	int64_t base_level = 0;
	int64_t horizon_level_changes = 0;
	std::vector<Ref<ImageTexture>> textures; ///< R32F 129×129
	std::vector<Ref<Image>> images; ///< 最近发布载体
	std::vector<std::vector<float>> tile; ///< CPU 权威纹素数据（torus 存储，129×129/级）
	std::vector<Ref<ImageTexture>> relief_textures; ///< R32F 129×129 丘陵与山脊的起伏量
	std::vector<std::vector<float>> relief_tile; ///< CPU 权威起伏纹素（与高度同址）
	double relief_scale = 1.0;
	double macro_blend = 0.0;
	double horizon_far = 0.0;
	bool shadow_active = false;
	double relief_focus_x = 0.0;
	double relief_focus_z = 0.0;
	double relief_inner_m = 0.0;
	double relief_outer_m = 1.0;
	bool relief_focus_valid = false;
	std::vector<Ref<ImageTexture>> surface_textures; ///< RGBA8 129×129 地表控制遮罩
	std::vector<Ref<Image>> surface_images;
	std::vector<std::vector<uint8_t>> surface_tile; ///< 129×129×4（R路网/G城市/B河道/A保留）
	std::vector<bool> surface_dirty;
	std::vector<MeshInstance3D *> nodes; ///< 层级节点（场景树持有）
	std::vector<Ref<ShaderMaterial>> materials;
	std::vector<Ref<ArrayMesh>> meshes;

	struct SurfaceChunkKey {
		int64_t x = 0;
		int64_t z = 0;
		bool operator==(const SurfaceChunkKey &o) const { return x == o.x && z == o.z; }
	};
	struct SurfaceChunkKeyHash {
		size_t operator()(const SurfaceChunkKey &k) const {
			const uint64_t h = ((uint64_t)k.x * 0xBF58476D1CE4E5B9ULL)
					^ ((uint64_t)k.z * 0x94D049BB133111EBULL);
			return (size_t)(h ^ (h >> 32));
		}
	};
	struct SurfaceChunkData {
		PackedFloat32Array road; ///< 256 个 float（16×16 @4 m）
		float urban_weight = 0.0f;
	};
	std::unordered_map<SurfaceChunkKey, SurfaceChunkData, SurfaceChunkKeyHash> surface_chunks;
	bool surface_control_enabled = false;
	Ref<GigantCityGenerator> regional_city;
	std::unique_ptr<GigantCityGenerator::SurfaceQuery> regional_surface;
	uint16_t regional_dirty = 0;
	bool regional_enabled = false;
	Ref<ImageTexture> regional_atlas;
	int64_t regional_center_x = 0;
	int64_t regional_center_z = 0;
	void _update_regional_atlas();
	void _bind_regional_atlas_origin();
	Ref<Texture2D> city_color_atlas;
	double city_color_blend = 0.0;
	bool city_atlas_sites_valid = false;
	gigant::ChunkCoord city_atlas_region{};
	std::vector<GigantTerrainHeight::CityAnchor> city_atlas_sites;
	void _update_city_atlas_sites(int64_t p_chunk_x, int64_t p_chunk_z);
	void _bind_city_atlas_sites();
	int64_t surface_flushes = 0;

	Ref<GigantTerrainHeight> height;

	// 相机窗口中心与原点（全局，ADR-08 标准形）
	double cam_gx = 0.0; ///< C（相机全局 X，米）
	double cam_gz = 0.0;
	bool camera_set = false;
	int64_t origin_chunk_x = 0;
	int64_t origin_chunk_z = 0;
	double origin_off_x = 0.0;
	double origin_off_z = 0.0;

	bool initialized = false;

	// 生命周期计数
	int64_t scrolls = 0;
	int64_t full_regens = 0; /// 含初始烘焙与 reset；瞬移退化计数单独在 last_scroll 报告
	int64_t origin_shifts = 0;
	int64_t total_scroll_usec = 0;
	int64_t total_full_regen_usec = 0;
	int64_t last_scroll_usec = 0;
	int64_t last_scroll_texels = 0;

	int64_t _spacing(int64_t p_level) const { return int64_t(1) << (base_level + p_level); }
	static double _skirt_depth_for_spacing(int64_t p_spacing);
	double _skirt_depth(int64_t p_level) const { return _skirt_depth_for_spacing(_spacing(p_level)); }
	double _coverage_radius() const;
	void _shift_base_level(int64_t p_direction);
	static int64_t _floor_div(int64_t p_a, int64_t p_b);
	static int64_t _euclid_mod(int64_t p_a, int64_t p_b);

	/// 每级窗口起点（世界格点，= floor(C/s) − 64）。
	int64_t _start_cell_x(int64_t p_level) const;
	int64_t _start_cell_z(int64_t p_level) const;

	void _build_level(int64_t p_level, const Ref<Shader> &p_shader);
	AABB _level_bounds(int64_t p_level, float p_extent) const;
	void _full_regen_level(int64_t p_level); ///< 全量重算 + 发布
	void _publish_tile(int64_t p_level); ///< tile → Image → ImageTexture.update
	Ref<GigantWorldCore> world_core;
	int64_t crater_texels = 0;
	float _sample_height(int64_t p_wx, int64_t p_wz, int64_t p_spacing, float *r_relief = nullptr) const;
	void _publish_surface_tile(int64_t p_level); ///< surface_tile → Image → ImageTexture.update
	void _eval_surface_cell(int64_t p_level, int64_t p_wx_cell, int64_t p_wz_cell, uint8_t *r_rgba) const;
	void _full_regen_surface_level(int64_t p_level);
	void _stamp_chunk_to_surface_tiles(int64_t p_chunk_x, int64_t p_chunk_z);
	void _update_node_position(int64_t p_level);
	void _update_wrap_uniform(int64_t p_level);
	void _bind_level_textures(int64_t p_level);
	void _update_relief_uniforms(int64_t p_level);
	void _publish_relief_tile(int64_t p_level);
	/// Mirrors of the terrain shader's per-vertex sampling, in level index coordinates.
	float _texel(int64_t p_level, int64_t p_wx_cell, int64_t p_wz_cell, bool p_relief = false) const;
	double _vertex_height(int64_t p_level, int64_t p_ix, int64_t p_iz, bool p_relief = false) const;
	Vector2 _vertex_shift(int64_t p_level, int64_t p_ix, int64_t p_iz) const;
	/// Whether level p_level draws a point with window index coordinates (p_kx, p_kz).
	/// p_child_x / p_child_z are the centre cell indices of the finer level.
	bool _window_draws(double p_kx, double p_kz, int64_t p_level, int64_t p_child_x, int64_t p_child_z) const;
	Vector3 _window_center_local(int64_t p_level) const; ///< 窗口中心 Godot 局部坐标
};

} // namespace godot

#endif // GIGANT_TERRAIN_H
