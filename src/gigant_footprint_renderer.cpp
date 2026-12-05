#include "gigant_footprint_renderer.h"

#include "gigant_terrain.h"

#include <godot_cpp/classes/image.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>

using namespace godot;

namespace {
constexpr int CHUNK_M = GigantTerrain::CHUNK_M;
constexpr int MAX_SHAPES = 255; // Bin bytes store index + 1; 0 is empty.
constexpr int BINS_PER_AXIS = 8;
constexpr int CELLS_PER_BIN = GigantTerrain::CELLS_PER_SIDE / BINS_PER_AXIS;
constexpr int STAMPS_PER_BIN = 8;
constexpr int BIN_COUNT = BINS_PER_AXIS * BINS_PER_AXIS * GigantTerrain::MAX_LEVEL_COUNT;
constexpr int BIN_TEX_WIDTH = BINS_PER_AXIS * STAMPS_PER_BIN / 4;
constexpr int BIN_TEX_HEIGHT = BINS_PER_AXIS * GigantTerrain::MAX_LEVEL_COUNT;
constexpr int FADE_STEPS = 8;
} // namespace

bool GigantFootprintRenderer::setup(int64_t p_cell_budget, double p_min_pixels) {
	ERR_FAIL_COND_V_MSG(shape_texture.is_valid(), false, "GigantFootprintRenderer.setup: already set up");
	ERR_FAIL_COND_V_MSG(p_cell_budget < 64 || p_cell_budget > 65536, false,
			"GigantFootprintRenderer.setup: cell budget must be within [64, 65536]");
	ERR_FAIL_COND_V_MSG(!std::isfinite(p_min_pixels) || p_min_pixels < 0.5, false,
			"GigantFootprintRenderer.setup: pixel threshold must be >= 0.5");
	cell_budget = p_cell_budget;
	min_pixels = p_min_pixels;
	shape_texture = ImageTexture::create_from_image(Image::create_empty(MAX_SHAPES, 2, false, Image::FORMAT_RGBAF));
	bin_texture = ImageTexture::create_from_image(Image::create_empty(BIN_TEX_WIDTH, BIN_TEX_HEIGHT, false, Image::FORMAT_RGBA8));
	_bind_surface();
	return true;
}

void GigantFootprintRenderer::set_terrain(GigantTerrain *p_terrain) {
	if (terrain == p_terrain) {
		return;
	}
	if (surface_bound) {
		terrain->enable_footprint_surface(false);
	}
	terrain = p_terrain;
	surface_bound = false;
	last_signature.clear();
	_bind_surface();
}

void GigantFootprintRenderer::_bind_surface() {
	if (terrain != nullptr && terrain->is_initialized() && shape_texture.is_valid() && !surface_bound) {
		terrain->set_footprint_surface(shape_texture, bin_texture);
		visible_footprints = visible_cells = 0;
		surface_bound = true;
	}
}

void GigantFootprintRenderer::set_world_core(const Ref<GigantWorldCore> &p_core) {
	world_core = p_core;
	last_signature.clear();
	if (world_core.is_null() && surface_bound && visible_footprints > 0) {
		terrain->enable_footprint_surface(false);
		visible_footprints = visible_cells = budget_dropped = 0;
	}
}

void GigantFootprintRenderer::update_view(const Transform3D &p_camera, double p_pixels_per_metre,
		const Vector2 &p_viewport, double p_far_m, int64_t p_origin_chunk_x, int64_t p_origin_chunk_z,
		const Vector3 &p_origin_offset) {
	_bind_surface();
	if (!surface_bound || world_core.is_null()) {
		return;
	}
	const double origin_x = double(p_origin_chunk_x) * CHUNK_M + p_origin_offset.x;
	const double origin_z = double(p_origin_chunk_z) * CHUNK_M + p_origin_offset.z;
	const double camera_x = origin_x + p_camera.origin.x;
	const double camera_y = p_camera.origin.y + p_origin_offset.y;
	const double camera_z = origin_z + p_camera.origin.z;
	const Basis &basis = p_camera.basis;
	const Vector3 forward = -basis.get_column(2);
	const Vector3 right = basis.get_column(0);
	const Vector3 up = basis.get_column(1);
	const double tan_vertical = double(p_viewport.y) * 0.5 / std::max(p_pixels_per_metre, 1.0);
	const double tan_horizontal = double(p_viewport.x) * 0.5 / std::max(p_pixels_per_metre, 1.0);

	struct Candidate {
		const gigant::MacroStamp *stamp;
		double pixels;
		int fade;
	};
	std::vector<Candidate> candidates;
	const auto nearby = world_core->deltas().footprints_in_region(camera_x, camera_z, std::max(p_far_m, 1.0));
	for (const gigant::MacroStamp *stamp : nearby) {
		const double reach = stamp->outline_radius();
		const double dx = stamp->x() - camera_x;
		const double dz = stamp->z() - camera_z;
		const double dy = terrain->surface_height(stamp->x(), stamp->z()) - camera_y;
		const double nearest = std::max(std::hypot(std::hypot(dx, dz), dy) - reach, 1.0);
		const double pixels = std::min(stamp->width, stamp->length) * p_pixels_per_metre / nearest;
		if (pixels < min_pixels) {
			++pixel_culled;
			continue;
		}
		const Vector3 relative(dx, dy, dz);
		const double depth = relative.dot(forward);
		const double sphere = reach * 1.5;
		if (depth + sphere < 0.25 || std::abs(relative.dot(right)) > depth * tan_horizontal + sphere ||
				std::abs(relative.dot(up)) > depth * tan_vertical + sphere) {
			++frustum_culled;
			continue;
		}
		const double fade = std::clamp((pixels - min_pixels) / (min_pixels * 2.0), 0.0, 1.0);
		const int fade_step = int(std::round(fade * (FADE_STEPS - 1)));
		if (fade_step > 0) {
			candidates.push_back({stamp, pixels, fade_step});
		}
	}

	if (candidates.empty()) {
		if (visible_footprints > 0) {
			terrain->enable_footprint_surface(false);
		}
		visible_footprints = visible_cells = budget_dropped = 0;
		last_signature.clear();
		return;
	}
	std::sort(candidates.begin(), candidates.end(), [](const Candidate &a, const Candidate &b) {
		return a.pixels == b.pixels ? a.stamp->id < b.stamp->id : a.pixels > b.pixels;
	});

	const int64_t levels = terrain->get_level_count();
	std::array<GigantTerrain::SurfaceWindow, GigantTerrain::MAX_LEVEL_COUNT> windows;
	std::vector<uint64_t> signature{uint64_t(p_origin_chunk_x), uint64_t(p_origin_chunk_z), uint64_t(levels)};
	signature.reserve(3 + size_t(levels) * 3 + candidates.size() * 2);
	for (int64_t level = 0; level < levels; ++level) {
		const auto window = terrain->surface_window(level);
		windows[size_t(level)] = window;
		signature.insert(signature.end(), {uint64_t(window.x), uint64_t(window.z), uint64_t(window.spacing)});
	}
	for (const Candidate &candidate : candidates) {
		signature.insert(signature.end(), {candidate.stamp->id, uint64_t(candidate.fade)});
	}
	const Vector2 origin_offset(p_origin_offset.x, p_origin_offset.z);
	if (signature == last_signature && origin_offset == last_origin_offset) {
		return;
	}
	last_signature = std::move(signature);
	last_origin_offset = origin_offset;
	++rebuilds;

	// Each bin at (x,z,level) holds its indices in two adjacent RGBA8 texels.
	std::array<uint8_t, BIN_COUNT> counts{};
	PackedByteArray bin_bytes;
	bin_bytes.resize(BIN_COUNT * STAMPS_PER_BIN);
	bin_bytes.fill(0);
	uint8_t *bin_data = bin_bytes.ptrw();
	// Row 0: local center and dimensions. Row 1: yaw, contact kind, fade and seed.
	std::array<float, MAX_SHAPES * 8> shapes{};
	std::vector<int> touched;
	touched.reserve(BIN_COUNT);
	int64_t shown = 0;
	int64_t cells = 0;
	budget_dropped = 0;
	for (const Candidate &candidate : candidates) {
		if (shown >= MAX_SHAPES || cells >= cell_budget) {
			++budget_dropped;
			continue;
		}
		const gigant::MacroStamp &stamp = *candidate.stamp;
		const auto outline = stamp.outline();
		const double pad = 0.20 * std::min(stamp.width, stamp.length);
		touched.clear();
		for (int level = 0; level < levels; ++level) {
			const auto window = windows[size_t(level)];
			const double step = double(window.spacing) * CELLS_PER_BIN;
			const double x = stamp.x() - double(window.x);
			const double z = stamp.z() - double(window.z);
			const auto first_bin = [step](double edge) {
				return int(std::clamp(std::floor(edge / step), 0.0, double(BINS_PER_AXIS)));
			};
			const auto last_bin = [step](double edge) {
				return int(std::clamp(std::floor(edge / step), -1.0, double(BINS_PER_AXIS - 1)));
			};
			const int x0 = first_bin(x + outline.left - pad);
			const int x1 = last_bin(x + outline.right + pad);
			const int z0 = first_bin(z + outline.top - pad);
			const int z1 = last_bin(z + outline.bottom + pad);
			for (int z = z0; z <= z1; ++z) {
				for (int x = x0; x <= x1; ++x) {
					const int bin = (level * BINS_PER_AXIS + z) * BINS_PER_AXIS + x;
					if (counts[bin] < STAMPS_PER_BIN) {
						touched.push_back(bin);
					}
				}
			}
		}
		if (touched.empty() || cells + int64_t(touched.size()) > cell_budget) {
			++budget_dropped;
			continue;
		}
		const size_t shape = size_t(shown) * 4;
		shapes[shape + 0] = float(stamp.x() - origin_x);
		shapes[shape + 1] = float(stamp.z() - origin_z);
		shapes[shape + 2] = float(stamp.width);
		shapes[shape + 3] = float(stamp.length);
		shapes[MAX_SHAPES * 4 + shape + 0] = float(std::atan2(stamp.sin_yaw, stamp.cos_yaw));
		shapes[MAX_SHAPES * 4 + shape + 1] = float(stamp.kind);
		shapes[MAX_SHAPES * 4 + shape + 2] = float(candidate.fade) / (FADE_STEPS - 1);
		shapes[MAX_SHAPES * 4 + shape + 3] = float(stamp.id % 1021);
		++shown;
		for (int bin : touched) {
			bin_data[bin * STAMPS_PER_BIN + counts[bin]++] = uint8_t(shown);
		}
		cells += int64_t(touched.size());
	}

	if (shown > 0) {
		PackedByteArray shape_bytes;
		shape_bytes.resize(shapes.size() * sizeof(float));
		std::memcpy(shape_bytes.ptrw(), shapes.data(), shapes.size() * sizeof(float));
		shape_texture->update(Image::create_from_data(MAX_SHAPES, 2, false, Image::FORMAT_RGBAF, shape_bytes));
		bin_texture->update(Image::create_from_data(BIN_TEX_WIDTH, BIN_TEX_HEIGHT, false, Image::FORMAT_RGBA8, bin_bytes));
	}
	if ((shown > 0) != (visible_footprints > 0)) {
		terrain->enable_footprint_surface(shown > 0);
	}
	visible_footprints = shown;
	visible_cells = cells;
}

Dictionary GigantFootprintRenderer::get_stats() const {
	Dictionary out;
	out["cell_budget"] = cell_budget;
	out["min_pixels"] = min_pixels;
	out["visible_footprints"] = visible_footprints;
	out["visible_cells"] = visible_cells;
	out["pixel_culled"] = pixel_culled;
	out["frustum_culled"] = frustum_culled;
	out["budget_dropped"] = budget_dropped;
	out["rebuilds"] = rebuilds;
	return out;
}

void GigantFootprintRenderer::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "cell_budget", "min_pixels"), &GigantFootprintRenderer::setup);
	ClassDB::bind_method(D_METHOD("set_terrain", "terrain"), &GigantFootprintRenderer::set_terrain);
	ClassDB::bind_method(D_METHOD("set_world_core", "core"), &GigantFootprintRenderer::set_world_core);
	ClassDB::bind_method(D_METHOD("update_view", "camera", "pixels_per_metre", "viewport", "far_m",
					"origin_chunk_x", "origin_chunk_z", "origin_offset"),
			&GigantFootprintRenderer::update_view);
	ClassDB::bind_method(D_METHOD("get_stats"), &GigantFootprintRenderer::get_stats);
}
