#include "gigant_footprint_renderer.h"

#include "gigant_terrain.h"

#include <godot_cpp/classes/array_mesh.hpp>
#include <godot_cpp/classes/geometry_instance3d.hpp>
#include <godot_cpp/classes/image.hpp>
#include <godot_cpp/classes/image_texture.hpp>
#include <godot_cpp/classes/rendering_server.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/core/memory.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_vector2_array.hpp>
#include <godot_cpp/variant/packed_vector3_array.hpp>

#include <algorithm>
#include <cmath>
#include <cstring>

using namespace godot;

namespace {
constexpr int64_t CHUNK_M = 64;
constexpr int64_t MAX_PATCH_BUILDS_PER_FRAME = 24;
constexpr size_t MAX_CACHED_PATCHES = 4096;
constexpr int MAX_CELLS_PER_AXIS = 32;
constexpr int FADE_STEPS = 8;
constexpr int INSTANCE_STRIDE = 20;
} // namespace

GigantFootprintRenderer::GigantFootprintRenderer() {
}

GigantFootprintRenderer::~GigantFootprintRenderer() {
}

bool GigantFootprintRenderer::setup(const Ref<Shader> &p_shader, int64_t p_cell_budget, double p_min_pixels) {
	ERR_FAIL_COND_V_MSG(node != nullptr, false, "GigantFootprintRenderer.setup: already set up");
	ERR_FAIL_COND_V_MSG(p_shader.is_null(), false, "GigantFootprintRenderer.setup: shader must not be null");
	ERR_FAIL_COND_V_MSG(p_cell_budget < 64 || p_cell_budget > 65536, false,
			"GigantFootprintRenderer.setup: cell budget must be within [64, 65536]");
	ERR_FAIL_COND_V_MSG(!std::isfinite(p_min_pixels) || p_min_pixels < 0.5, false,
			"GigantFootprintRenderer.setup: pixel threshold must be >= 0.5");
	cell_budget = p_cell_budget;
	min_pixels = p_min_pixels;

	// Instances are stored in scene coordinates. The node itself must stay at the
	// identity transform so the shader can read the corners from the instance matrix.
	set_as_top_level(true);
	set_transform(Transform3D());

	// Canonical cell: unit square in XZ with UV equal to the corner coordinates.
	const Vector3 corners[4] = { Vector3(0, 0, 0), Vector3(1, 0, 0), Vector3(0, 0, 1), Vector3(1, 0, 1) };
	const Vector2 uvs[4] = { Vector2(0, 0), Vector2(1, 0), Vector2(0, 1), Vector2(1, 1) };
	PackedVector3Array vertices;
	PackedVector3Array normals;
	PackedVector2Array texcoords;
	for (int i = 0; i < 4; ++i) {
		vertices.append(corners[i]);
		normals.append(Vector3(0, 1, 0));
		texcoords.append(uvs[i]);
	}
	PackedInt32Array indices;
	// Same diagonal as the terrain cells, so aligned patches share the triangle split.
	for (int index : { 0, 1, 3, 0, 3, 2 }) {
		indices.append(index);
	}
	Array arrays;
	arrays.resize(Mesh::ARRAY_MAX);
	arrays[Mesh::ARRAY_VERTEX] = vertices;
	arrays[Mesh::ARRAY_NORMAL] = normals;
	arrays[Mesh::ARRAY_TEX_UV] = texcoords;
	arrays[Mesh::ARRAY_INDEX] = indices;
	Ref<ArrayMesh> quad;
	quad.instantiate();
	quad->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, arrays);

	multimesh.instantiate();
	multimesh->set_mesh(quad);
	multimesh->set_transform_format(MultiMesh::TRANSFORM_3D);
	multimesh->set_use_colors(true);
	multimesh->set_use_custom_data(true);
	multimesh->set_instance_count(cell_budget);
	multimesh->set_visible_instance_count(0);

	// One row per shape: width, length, kind and side in metres and codes.
	shape_bytes.resize(MAX_SHAPES * 4 * sizeof(float));
	Ref<Image> image = Image::create_from_data((int32_t)MAX_SHAPES, 1, false, Image::FORMAT_RGBAF, shape_bytes);
	shape_texture = ImageTexture::create_from_image(image);

	material.instantiate();
	material->set_shader(p_shader);
	material->set_shader_parameter("u_shapes", shape_texture);

	node = memnew(MultiMeshInstance3D);
	node->set_name("FootprintQuads");
	node->set_physics_interpolation_mode(Node::PHYSICS_INTERPOLATION_MODE_OFF);
	node->set_multimesh(multimesh);
	node->set_material_override(material);
	node->set_custom_aabb(AABB(Vector3(-40000.0f, -6000.0f, -40000.0f), Vector3(80000.0f, 12000.0f, 80000.0f)));
	node->set_cast_shadows_setting(GeometryInstance3D::SHADOW_CASTING_SETTING_OFF);
	add_child(node);
	RenderingServer::get_singleton()->multimesh_set_physics_interpolated(multimesh->get_rid(), false);

	instance_buffer.resize(cell_budget * INSTANCE_STRIDE);
	instance_buffer.fill(0.0f);
	return true;
}

void GigantFootprintRenderer::set_terrain(GigantTerrain *p_terrain) {
	terrain = p_terrain;
}

void GigantFootprintRenderer::set_world_core(const Ref<GigantWorldCore> &p_core) {
	world_core = p_core;
}

void GigantFootprintRenderer::invalidate() {
	cache.clear();
	++revision;
}

const GigantFootprintRenderer::Patch *GigantFootprintRenderer::_patch(const gigant::MacroStamp &stamp) {
	if (terrain == nullptr || !terrain->is_initialized()) {
		return nullptr;
	}
	const int64_t level = terrain->get_base_level();
	const int64_t window_spacing = terrain->surface_spacing(stamp.x(), stamp.z());
	const auto found = cache.find(stamp.id);
	if (found != cache.end() && found->second.base_level == level && found->second.window_spacing == window_spacing) {
		return &found->second;
	}
	// A window that moved to another base level draws a different surface.
	if (builds_this_frame >= MAX_PATCH_BUILDS_PER_FRAME) {
		return nullptr;
	}
	if (cache.size() >= MAX_CACHED_PATCHES) {
		cache.clear();
	}
	++builds_this_frame;
	++patch_builds;
	++revision;
	Patch &patch = cache[stamp.id];
	patch.base_level = level;
	patch.window_spacing = window_spacing;
	const double width = stamp.width;
	const double length = stamp.length;
	const double c = std::abs(stamp.cos_yaw), s = std::abs(stamp.sin_yaw);
	// Align the quad grid and its diagonal to the terrain. Rotate the SDF inside
	// the cells so it does not lift off the crater when the footprint is turned.
	const double extent_x = 0.5 * (width * c + length * s);
	const double extent_z = 0.5 * (width * s + length * c);
	patch.spacing = double(window_spacing);
	while (2.0 * std::max(extent_x, extent_z) > (MAX_CELLS_PER_AXIS - 4) * patch.spacing) {
		patch.spacing *= 2.0;
	}
	const double pad = std::min(patch.spacing, std::max(0.1, width * 0.06));
	const double step = patch.spacing;
	patch.x = std::floor((stamp.x() - extent_x - pad) / step) * step;
	patch.z = std::floor((stamp.z() - extent_z - pad) / step) * step;
	patch.nx = int(std::ceil((stamp.x() + extent_x + pad - patch.x) / step));
	patch.nz = int(std::ceil((stamp.z() + extent_z + pad - patch.z) / step));
	patch.heights.assign((size_t)(patch.nx + 1) * (patch.nz + 1), 0.0f);
	for (int j = 0; j <= patch.nz; ++j) {
		for (int i = 0; i <= patch.nx; ++i) {
			patch.heights[(size_t)(j * (patch.nx + 1) + i)] = (float)terrain->surface_height(
					patch.x + i * step, patch.z + j * step);
		}
	}
	return &patch;
}

void GigantFootprintRenderer::update_view(const Transform3D &p_camera, double p_pixels_per_metre,
		const Vector2 &p_viewport, double p_far_m, int64_t p_origin_chunk_x, int64_t p_origin_chunk_z,
		const Vector3 &p_origin_offset) {
	if (node == nullptr || terrain == nullptr || world_core.is_null() || !terrain->is_initialized()) {
		return;
	}
	builds_this_frame = 0;
	const double origin_x = (double)p_origin_chunk_x * (double)CHUNK_M + (double)p_origin_offset.x;
	const double origin_y = (double)p_origin_offset.y;
	const double origin_z = (double)p_origin_chunk_z * (double)CHUNK_M + (double)p_origin_offset.z;
	const double camera_x = origin_x + (double)p_camera.origin.x;
	const double camera_y = origin_y + (double)p_camera.origin.y;
	const double camera_z = origin_z + (double)p_camera.origin.z;
	const Basis &basis = p_camera.basis;
	const Vector3 forward = -basis.get_column(2);
	const Vector3 right = basis.get_column(0);
	const Vector3 up = basis.get_column(1);
	const double tan_vertical = ((double)p_viewport.y * 0.5) / std::max(p_pixels_per_metre, 1.0);
	const double tan_horizontal = ((double)p_viewport.x * 0.5) / std::max(p_pixels_per_metre, 1.0);

	struct Candidate {
		const gigant::MacroStamp *stamp;
		double pixels;
		double ground;
	};
	std::vector<Candidate> candidates;
	std::vector<const gigant::MacroStamp *> near = world_core->deltas().footprints_in_region(
			camera_x, camera_z, std::max(p_far_m, 1.0));
	for (const gigant::MacroStamp *stamp : near) {
		const double reach = 0.5 * std::hypot(stamp->width, stamp->length);
		const double ground = terrain->surface_height(stamp->x(), stamp->z());
		const double dx = stamp->x() - camera_x;
		const double dz = stamp->z() - camera_z;
		// Distance from the camera to the outline, in three dimensions so that an
		// observer high above still sees small outlines shrink.
		const double nearest = std::max(std::hypot(std::hypot(dx, dz), ground - camera_y) - reach, 1.0);
		// The short side decides whether the outline can be told apart at all.
		const double pixels = std::min(stamp->width, stamp->length) * p_pixels_per_metre / nearest;
		if (pixels < min_pixels) {
			++pixel_culled;
			continue;
		}
		const Vector3 relative((float)dx, (float)(ground - camera_y), (float)dz);
		const double depth = (double)relative.dot(forward);
		const double sphere = reach * 1.5;
		if (depth + sphere < 0.25 || (double)std::abs((float)relative.dot(right)) > depth * tan_horizontal + sphere ||
				(double)std::abs((float)relative.dot(up)) > depth * tan_vertical + sphere) {
			++frustum_culled;
			continue;
		}
		candidates.push_back({ stamp, pixels, ground });
	}
	// Spend the cell budget on the largest outlines first.
	std::sort(candidates.begin(), candidates.end(), [](const Candidate &a, const Candidate &b) {
		return a.pixels > b.pixels;
	});

	std::vector<float> shape_row((size_t)MAX_SHAPES * 4, 0.0f);
	std::vector<uint64_t> signature;
	signature.reserve(candidates.size() * 2 + 4);
	// Instance positions are scene coordinates, so a floating origin shift rewrites them.
	signature.push_back((uint64_t)p_origin_chunk_x);
	signature.push_back((uint64_t)p_origin_chunk_z);
	float *buffer = instance_buffer.ptrw();
	size_t cells = 0;
	int64_t shown = 0;
	budget_dropped = 0;
	deferred = 0;
	for (const Candidate &candidate : candidates) {
		if (shown >= MAX_SHAPES) {
			++budget_dropped;
			continue;
		}
		// Fade in over the threshold; the quantised fade keeps the buffer stable.
		const double fade = std::clamp((candidate.pixels - min_pixels) / (min_pixels * 2.0), 0.0, 1.0);
		const int fade_step = (int)std::round(fade * (FADE_STEPS - 1));
		const Patch *patch = _patch(*candidate.stamp);
		if (patch == nullptr) {
			++deferred;
			continue;
		}
		const size_t needed = (size_t)patch->nx * (size_t)patch->nz;
		if (cells + needed > (size_t)cell_budget) {
			++budget_dropped;
			continue;
		}
		const gigant::MacroStamp &stamp = *candidate.stamp;
		const int shape = (int)shown;
		shape_row[(size_t)shape * 4 + 0] = (float)stamp.width;
		shape_row[(size_t)shape * 4 + 1] = (float)stamp.length;
		shape_row[(size_t)shape * 4 + 2] = (float)(int)stamp.kind;
		shape_row[(size_t)shape * 4 + 3] = (float)(int)stamp.kind;
		signature.push_back(stamp.id);
		signature.push_back((uint64_t)(fade_step * 131 + shape));
		++shown;

		const double c = stamp.cos_yaw, s = stamp.sin_yaw;
		const double step = patch->spacing;
		const float yaw = (float)std::atan2(s, c);
		const double distance = std::hypot(stamp.x() - camera_x, stamp.z() - camera_z);
		const float lift = (float)(0.035 + 0.0005 * distance + 0.04 * step);
		for (int j = 0; j < patch->nz; ++j) {
			for (int i = 0; i < patch->nx; ++i) {
				const double x = patch->x + i * step;
				const double z = patch->z + j * step;
				const double dx = x - stamp.x();
				const double dz = z - stamp.z();
				const float h00 = patch->heights[(size_t)(j * (patch->nx + 1) + i)];
				const float h10 = patch->heights[(size_t)(j * (patch->nx + 1) + i + 1)];
				const float h01 = patch->heights[(size_t)((j + 1) * (patch->nx + 1) + i)];
				const float h11 = patch->heights[(size_t)((j + 1) * (patch->nx + 1) + i + 1)];
				float *instance = buffer + cells * INSTANCE_STRIDE;
				// Rows of the 3x4 instance matrix: X column, Y column (0,1,0), Z column and origin.
				instance[0] = (float)step;
				instance[1] = 0.0f;
				instance[2] = 0.0f;
				instance[3] = (float)(x - origin_x);
				instance[4] = h10 - h00;
				instance[5] = 1.0f;
				instance[6] = h01 - h00;
				instance[7] = (float)(h00 - origin_y) + lift;
				instance[8] = 0.0f;
				instance[9] = 0.0f;
				instance[10] = (float)step;
				instance[11] = (float)(z - origin_z);
				// The fourth corner is not affine: store its height twist in the colour.
				instance[12] = h11 - h10 - h01 + h00;
				instance[13] = (float)shape;
				instance[14] = (float)fade_step / float(FADE_STEPS - 1);
				instance[15] = yaw;
				instance[16] = (float)(dx * c - dz * s);
				instance[17] = (float)(dx * s + dz * c);
				instance[18] = (float)step;
				instance[19] = 0.0f;
				++cells;
			}
		}
	}

	if (signature != last_signature || revision != last_revision || p_origin_offset != last_origin_offset) {
		last_signature = signature;
		last_revision = revision;
		last_origin_offset = p_origin_offset;
		++rebuilds;
		visible_footprints = shown;
		visible_cells = (int64_t)cells;
		std::memcpy(shape_bytes.ptrw(), shape_row.data(), shape_row.size() * sizeof(float));
		Ref<Image> image = Image::create_from_data((int32_t)MAX_SHAPES, 1, false, Image::FORMAT_RGBAF, shape_bytes);
		shape_texture->update(image);
		multimesh->set_buffer(instance_buffer);
		multimesh->set_visible_instance_count((int32_t)cells);
	}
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
	out["deferred"] = deferred;
	out["cached_patches"] = (int64_t)cache.size();
	out["patch_builds"] = patch_builds;
	out["rebuilds"] = rebuilds;
	return out;
}

void GigantFootprintRenderer::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "shader", "cell_budget", "min_pixels"), &GigantFootprintRenderer::setup);
	ClassDB::bind_method(D_METHOD("set_terrain", "terrain"), &GigantFootprintRenderer::set_terrain);
	ClassDB::bind_method(D_METHOD("set_world_core", "core"), &GigantFootprintRenderer::set_world_core);
	ClassDB::bind_method(D_METHOD("invalidate"), &GigantFootprintRenderer::invalidate);
	ClassDB::bind_method(D_METHOD("update_view", "camera", "pixels_per_metre", "viewport", "far_m",
					"origin_chunk_x", "origin_chunk_z", "origin_offset"),
			&GigantFootprintRenderer::update_view);
	ClassDB::bind_method(D_METHOD("get_stats"), &GigantFootprintRenderer::get_stats);
}
