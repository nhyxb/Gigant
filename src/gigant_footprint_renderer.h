#ifndef GIGANT_FOOTPRINT_RENDERER_H
#define GIGANT_FOOTPRINT_RENDERER_H

#include <godot_cpp/classes/image_texture.hpp>
#include <godot_cpp/classes/node3d.hpp>
#include <godot_cpp/variant/transform3d.hpp>
#include <godot_cpp/variant/vector2.hpp>

#include "gigant_world_core.h"

#include <cstdint>
#include <vector>

namespace godot {

class GigantTerrain;

/// Publishes visible vector footprints for shading directly on the Clipmap surface.
/// Each level has a small grid of bins with indices into one shared stamp texture.
class GigantFootprintRenderer : public Node3D {
	GDCLASS(GigantFootprintRenderer, Node3D)

public:
	bool setup(int64_t p_cell_budget, double p_min_pixels);
	void set_terrain(GigantTerrain *p_terrain);
	void set_world_core(const Ref<GigantWorldCore> &p_core);

	/// Call with the interpolated camera after positioning the Clipmap windows.
	void update_view(const Transform3D &p_camera, double p_pixels_per_metre, const Vector2 &p_viewport,
			double p_far_m, int64_t p_origin_chunk_x, int64_t p_origin_chunk_z, const Vector3 &p_origin_offset);

	Dictionary get_stats() const;
	static void _bind_methods();

private:
	void _bind_surface();

	GigantTerrain *terrain = nullptr;
	Ref<GigantWorldCore> world_core;
	Ref<ImageTexture> shape_texture;
	Ref<ImageTexture> bin_texture;
	bool surface_bound = false;

	int64_t cell_budget = 4096;
	double min_pixels = 2.0;
	std::vector<uint64_t> last_signature;
	Vector2 last_origin_offset;

	int64_t visible_footprints = 0;
	int64_t visible_cells = 0;
	int64_t pixel_culled = 0;
	int64_t frustum_culled = 0;
	int64_t budget_dropped = 0;
	int64_t rebuilds = 0;
};

} // namespace godot

#endif
