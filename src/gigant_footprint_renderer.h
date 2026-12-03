#ifndef GIGANT_FOOTPRINT_RENDERER_H
#define GIGANT_FOOTPRINT_RENDERER_H

#include <godot_cpp/classes/image_texture.hpp>
#include <godot_cpp/classes/multi_mesh.hpp>
#include <godot_cpp/classes/multi_mesh_instance3d.hpp>
#include <godot_cpp/classes/node3d.hpp>
#include <godot_cpp/classes/shader.hpp>
#include <godot_cpp/classes/shader_material.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/packed_vector4_array.hpp>
#include <godot_cpp/variant/transform3d.hpp>
#include <godot_cpp/variant/vector2.hpp>

#include "gigant_world_core.h"

#include <cstdint>
#include <unordered_map>
#include <vector>

namespace godot {

class GigantTerrain;

/// Vector footprints of every contact, drawn as ground-hugging instanced quads with a
/// sole SDF shader (ADR-20 表现层附录 §4).
///
/// Each outline is split into cells about one terrain texel wide. Every instance is one
/// cell: its transform stores three corners (X and Z columns plus origin) and the colour
/// stores the fourth corner's height twist, so the quad follows the rendered terrain
/// surface. The fragment shader evaluates the octagonal sole or the seat outline from
/// footprint-local coordinates, which keeps the edge sharp at every scale. Outlines
/// whose short side projects below a pixel threshold are not drawn.
class GigantFootprintRenderer : public Node3D {
	GDCLASS(GigantFootprintRenderer, Node3D)

public:
	static constexpr int64_t MAX_SHAPES = 256;

	GigantFootprintRenderer();
	~GigantFootprintRenderer() override;

	bool setup(const Ref<Shader> &p_shader, int64_t p_cell_budget, double p_min_pixels);
	void set_terrain(GigantTerrain *p_terrain);
	void set_world_core(const Ref<GigantWorldCore> &p_core);

	/// Drops the cached ground samples. New craters change the surface under older outlines.
	void invalidate();

	/// Call once per render frame with the interpolated camera. p_pixels_per_metre is the
	/// viewport height divided by twice the tangent of half the vertical field of view.
	void update_view(const Transform3D &p_camera, double p_pixels_per_metre, const Vector2 &p_viewport,
			double p_far_m, int64_t p_origin_chunk_x, int64_t p_origin_chunk_z, const Vector3 &p_origin_offset);

	Dictionary get_stats() const;

	static void _bind_methods();

private:
	struct Patch {
		int64_t base_level = -1;
		int64_t window_spacing = 0;
		double x = 0.0, z = 0.0, spacing = 1.0;
		int nx = 0, nz = 0;
		std::vector<float> heights; ///< (nx + 1) × (nz + 1) corner heights, metres
	};

	Ref<MultiMesh> multimesh;
	MultiMeshInstance3D *node = nullptr;
	Ref<ShaderMaterial> material;
	GigantTerrain *terrain = nullptr;
	Ref<GigantWorldCore> world_core;

	int64_t cell_budget = 4096;
	double min_pixels = 2.0;
	PackedFloat32Array instance_buffer; ///< 12 transform, 4 color, 4 custom floats per instance.
	PackedByteArray shape_bytes; ///< MAX_SHAPES rows of (width, length, kind, side) floats
	Ref<ImageTexture> shape_texture;
	std::unordered_map<uint64_t, Patch> cache;
	uint64_t revision = 0; ///< Bumped whenever cached ground samples may have changed
	uint64_t last_revision = 0;
	std::vector<uint64_t> last_signature; ///< Drawn outlines and fade steps of the last upload
	Vector3 last_origin_offset;

	int64_t visible_footprints = 0;
	int64_t visible_cells = 0;
	int64_t pixel_culled = 0;
	int64_t frustum_culled = 0;
	int64_t budget_dropped = 0;
	int64_t deferred = 0;
	int64_t patch_builds = 0;
	int64_t rebuilds = 0;
	int64_t builds_this_frame = 0;

	const Patch *_patch(const gigant::MacroStamp &stamp);
};

} // namespace godot

#endif
