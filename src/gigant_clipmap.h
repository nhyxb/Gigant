#ifndef GIGANT_CLIPMAP_H
#define GIGANT_CLIPMAP_H

#include <godot_cpp/classes/image.hpp>
#include <godot_cpp/classes/image_texture.hpp>
#include <godot_cpp/classes/mesh_instance3d.hpp>
#include <godot_cpp/classes/node3d.hpp>
#include <godot_cpp/classes/shader.hpp>
#include <godot_cpp/classes/shader_material.hpp>
#include <godot_cpp/templates/vector.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_vector3_array.hpp>
#include <godot_cpp/variant/vector2.hpp>
#include <godot_cpp/variant/vector3.hpp>

#include "gigant_noise.h"

#include <cstdint>
#include <vector>

namespace godot {

/// 2.5D Clipmap 地形 PoC-04 核心模块（ADR-06 §5 / ADR-14）：
/// 5 级嵌套 clipmap（每级 128 格，间距 1/2/4/8/16 m），共享区块对齐中心 C = snap(cam_global, 64)；
/// 每级一张 129x129 R32F 高度纹理（LOD 金字塔，全局锚定瓦片 W_L = C - 64*s_L）+ VTF 顶点位移。
///
/// mediump 规避核心（ADR-14 §3.3）：世界量（相机/原点/瓦片原点）永不着色器化——着色器只消费
/// 网格局部属性（s_L 整数倍，值域 <=1024）与每级常量 uv = attr*(1/(129s)) + 64.5/129（精确纹素中心）。
///
/// 浮动原点联动（ADR-14 §3.5）：瓦片全局锚定 ⇒ origin_shifted 只平移 5 个层级节点（同向同量），
/// 纹理字节与 uniform 按位不变（结构保证，headless 以快照断言）。
///
/// 本类仅 PoC 使用，不构成正式地形系统 API（ADR-14 §6）。
class GigantClipmapTerrain : public Node3D {
	GDCLASS(GigantClipmapTerrain, Node3D)

public:
	static constexpr int64_t LEVEL_COUNT = 5; ///< LOD 级数（L0 最细 1 m/格）
	static constexpr int64_t CELLS_PER_SIDE = 128; ///< 每级格数（129x129 顶点/纹素）
	static constexpr int64_t CHUNK_M = 64; ///< ADR-08 区块边长
	static constexpr double OCT1_SCALE = 8.0; ///< 主倍频格点尺度（m）
	static constexpr double OCT1_AMP = 5.0; ///< 主倍频幅值（m）
	static constexpr double OCT2_SCALE = 32.0; ///< 低频起伏尺度（m）
	static constexpr double OCT2_AMP = 2.0; ///< 低频幅值（m）

	/// 一次性构建（网格/材质/纹理/层级节点）。shader 由 GDScript preload 后传入
	/// （保证导出依赖扫描收录 .gdshader）。origin 初始为 (0,0,0)（与新建 GigantFloatingOrigin 一致）。
	bool setup(int64_t p_world_seed, const Ref<Shader> &p_shader,
			int64_t p_cam_chunk_x, int64_t p_cam_chunk_z, const Vector3 &p_cam_offset);

	/// 更新相机全局位置；C 跨 64 m 格时重居中并全量重生成 5 级瓦片（测量值单独汇报，ADR-14 §3.2）。
	/// 返回 { recentred, regen_usec, regen_levels, center_chunk_x, center_chunk_z, center_offset }。
	Dictionary set_camera_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset);

	/// 单次踩踏 CraterStamp（渲染层写入，红线 ④）：陨坑加入列表 → 各级仅重算受影响纹素（局部写）
	/// → 5 级 ImageTexture.update。返回 { elapsed_usec, touched_texels, levels_updated,
	/// crater_index, center_chunk_x, center_chunk_z, center_offset }。
	Dictionary stamp_crater(int64_t p_chunk_x, int64_t p_chunk_z, const Vector2 &p_offset,
			double p_semi_a, double p_semi_b, double p_rotation_deg, double p_depth);

	/// 清空陨坑列表并全量重生成（重置基准数据）。返回 { elapsed_usec, levels }。
	Dictionary reset_heights();

	/// GigantFloatingOrigin.origin_shifted(offset) 的联动入口：5 个层级节点位置 += offset，
	/// 内部 origin 全局状态 -= offset。纹理与 uniform 不动（ADR-14 §3.5）。
	/// 返回 { elapsed_usec, shifted_nodes, origin_chunk_x, origin_chunk_z }。
	Dictionary on_origin_shifted(const Vector3 &p_offset);

	/// 权威 CPU 采样（纯函数 base + Sigma craters，与瓦片/原点状态无关 → 平移前后按位一致的断言对象）。
	float sample_height_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) const;

	/// 读取某级瓦片纹素现值（R32F 存储；平移前后快照按位比较用）。
	float read_texel(int64_t p_level, int64_t p_ix, int64_t p_iz) const;

	/// 某级纹素 (ix, iz) 的全局坐标分解（ADR-08 标准形），供 GDScript 用 GigantLatticeNoise 交叉核对。
	Dictionary texel_global_pos(int64_t p_level, int64_t p_ix, int64_t p_iz) const;

	/// 某级结构统计：{ level, spacing, extent, texel_count, verts, tris, skirt_depth,
	/// tile_origin_chunk_x, tile_origin_chunk_z, node_pos_local, u_inv, u_half, texture_bytes }。
	Dictionary get_level_stats(int64_t p_level) const;

	/// 网格/数据结构校验（计数公式、纹素对齐、区块对齐、有限性、抽样式重算一致、着色器常量）。
	/// 返回 { ok, errors, checks }。
	Dictionary verify_grid() const;

	/// 生命周期计数：{ stamps, regens, origin_shifts, craters, total_stamp_usec, total_regen_usec,
	/// vertices, triangles, draw_calls, vram_bytes }。
	Dictionary get_stats() const;

	int64_t get_level_count() const;

	static void _bind_methods();

private:
	struct Crater {
		double cx = 0.0; ///< 全局 X（m）
		double cz = 0.0; ///< 全局 Z（m）
		double semi_a = 3.6;
		double semi_b = 1.45;
		double cos_r = 1.0; ///< 旋转预计算
		double sin_r = 0.0;
		double depth = 1.5;
		double reach = 0.0; ///< 影响半径（max(semi_a, semi_b)，AABB 用）
	};

	// 每级状态（MeshInstance3D 是 Node 非 RefCounted → 裸指针，节点作为本节点子级由场景树持有）
	std::vector<Ref<ImageTexture>> textures; ///< R32F 129x129
	std::vector<Ref<Image>> images; ///< 最近一次发布用的 Image（update 载体）
	std::vector<std::vector<float>> tile; ///< CPU 侧权威纹素数据（16641/级）
	std::vector<MeshInstance3D *> nodes;
	std::vector<Ref<ShaderMaterial>> materials;
	std::vector<Ref<ArrayMesh>> meshes;

	Ref<GigantLatticeNoise> noise;
	std::vector<Crater> craters;

	// 中心与原点（全局，ADR-08；origin_* 以区块+偏移表达，offset 为规范形）
	int64_t center_gx = 0; ///< C（m，区块对齐整数）
	int64_t center_gz = 0;
	int64_t origin_chunk_x = 0;
	int64_t origin_chunk_z = 0;
	double origin_off_x = 0.0;
	double origin_off_z = 0.0;

	bool initialized = false;

	// 生命周期计数
	int64_t stamps = 0;
	int64_t regens = 0;
	int64_t origin_shifts = 0;
	int64_t total_stamp_usec = 0;
	int64_t total_regen_usec = 0;

	// ---- 内部几何/数据工具 ----
	static int64_t _snap64(double p_global_m);
	static int64_t _floor_div(int64_t p_a, int64_t p_b);
	static int64_t _spacing(int64_t p_level) { return (int64_t)1 << p_level; }
	static double _skirt_depth(int64_t p_level) { return 4.0 * (double)_spacing(p_level) + 8.0; }
	int64_t _tile_origin_gx(int64_t p_level) const { return center_gx - 64 * _spacing(p_level); }
	int64_t _tile_origin_gz(int64_t p_level) const { return center_gz - 64 * _spacing(p_level); }

	double _base_height(double p_gx, double p_gz) const;
	double _crater_delta(const Crater &p_c, double p_gx, double p_gz) const;
	float _eval_height(double p_gx, double p_gz) const;

	void _build_level(int64_t p_level, const Ref<Shader> &p_shader);
	void _regen_tile(int64_t p_level); // 全量重算 + 发布纹理
	void _publish_tile(int64_t p_level); // tile → Image → ImageTexture.update
	void _update_node_position(int64_t p_level);

	Vector3 _center_local() const; // C 的 Godot 局部坐标（C - origin_global）
	Dictionary _camera_report(bool p_recentred, int64_t p_regen_usec) const;
};

} // namespace godot

#endif // GIGANT_CLIPMAP_H
