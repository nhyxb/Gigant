#ifndef GIGANT_PROFILE_H
#define GIGANT_PROFILE_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/dictionary.hpp>

#include <cstdint>

namespace godot {

/// 双端平台质量 Profile（ADR-15 §2）：Linux Forward+ / Android Mobile 两份 JSON 数据文件
/// （data/profiles/）的加载、字段完整性与值域校验，以及 GDScript 可读的 to_dictionary()。
///
/// Profile 是数据，不自动改写 project.godot / WorldEnvironment（渲染末端调参属阶段 5）；
/// 本类只提供配置与消费通路（调度器取线程数/缓存上限/四套半径，测试断言阴影/雾效/贴花预算字段）。
///
/// 值域合同（ADR-15 §2.2，违反任一条 load 返回 false 并给出 errors 列表）：
///   * profile_version == 1
///   * physics_radius_m ∈ [128, 256]（设计文档 §三.1 极小物理圈）
///   * s0_fine_render_radius_m ≥ 256
///   * s1_far_lod_radius_m ∈ [2048, 8192]（2–8 km 远景圈）
///   * s2_roaming_base_radius_m ≥ 512
///   * background_threads_max ∈ [1, 8]；lru_chunk_cache_max ≥ 16
///   * shadow.max_distance_m ≥ 0（Android 档 250–400 m，由数据文件表达，不在代码内钳制）
///   * fog.max_distance_m ≥ 0；decals.max_on_screen ≥ 0
class GigantQualityProfile : public RefCounted {
	GDCLASS(GigantQualityProfile, RefCounted)

public:
	static constexpr int64_t SCHEMA_VERSION = 1;

	GigantQualityProfile();
	~GigantQualityProfile() override;

	/// 从 JSON 文件加载（res:// 或绝对路径）。任一字段缺失/类型错误/值域违规 → 返回 false，
	/// 错误明细见 get_last_errors()。加载成功后 is_loaded() 为 true。
	bool load_from_file(const String &p_path);
	bool load_from_dictionary(const Dictionary &p_data);

	bool is_loaded() const;
	String get_path() const;
	PackedStringArray get_last_errors() const;

	// ---- 标识 ----
	int64_t get_profile_version() const;
	String get_platform() const;
	String get_renderer() const;

	// ---- 调度消费参数（ADR-15 §3）----
	int64_t get_background_threads_max() const;
	int64_t get_lru_chunk_cache_max() const;

	// ---- 四套加载半径（米；ADR-15 §3.1）----
	double get_physics_radius_m() const;
	double get_s0_fine_render_radius_m() const;
	double get_s1_far_lod_radius_m() const;
	double get_s2_roaming_base_radius_m() const;

	// ---- 阴影 / 雾效 / 贴花预算（数据落地；阶段 5 才应用到 WorldEnvironment）----
	bool is_shadow_enabled() const;
	double get_shadow_max_distance_m() const;
	int64_t get_shadow_cascades() const;
	String get_fog_mode() const;
	bool is_fog_volumetric_enabled() const;
	double get_fog_density() const;
	double get_fog_max_distance_m() const;
	int64_t get_decal_max_on_screen() const;
	double get_decal_near_max_radius_m() const;

	// ---- 阶段 4 表现层（ADR-20 表现层附录 §2 / §4 / §5）----
	// 可选的 effects 段；缺省值按 1.8 m 至 400 m 档的近景给出。
	int64_t get_effect_debris_per_impact() const;
	int64_t get_effect_dust_per_impact() const;
	int64_t get_effect_particle_capacity_scale() const;
	int64_t get_footprint_cell_budget() const;
	double get_palette_ring_radius_m() const;

	/// 全字段字典（GDScript 胶水与测试断言用）。
	Dictionary to_dictionary() const;

	static void _bind_methods();

private:
	bool loaded = false;
	String path;
	PackedStringArray errors;

	int64_t profile_version = 0;
	String platform;
	String renderer;
	int64_t background_threads_max = 0;
	int64_t lru_chunk_cache_max = 0;
	double physics_radius_m = 0.0;
	double s0_radius_m = 0.0;
	double s1_radius_m = 0.0;
	double s2_base_radius_m = 0.0;
	bool shadow_enabled = false;
	double shadow_max_distance_m = 0.0;
	int64_t shadow_cascades = 0;
	String fog_mode;
	bool fog_volumetric = false;
	double fog_density = 0.0;
	double fog_max_distance_m = 0.0;
	int64_t decal_max_on_screen = 0;
	double decal_near_max_radius_m = 0.0;
	int64_t effect_debris_per_impact = 72;
	int64_t effect_dust_per_impact = 48;
	int64_t effect_particle_capacity_scale = 4;
	int64_t footprint_cell_budget = 12288;
	double palette_ring_radius_m = 1024.0;

	bool _validate_and_store(const Dictionary &p_data);
	void _err(const String &p_msg);
};

} // namespace godot

#endif // GIGANT_PROFILE_H
