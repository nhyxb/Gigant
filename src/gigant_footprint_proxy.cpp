#include "gigant_stream.h"

#include "gigant_grid.h"

#include <godot_cpp/classes/collision_shape3d.hpp>
#include <godot_cpp/classes/convex_polygon_shape3d.hpp>
#include <godot_cpp/classes/physics_server3d.hpp>

#include <algorithm>
#include <cmath>

using namespace godot;

namespace {
constexpr uint32_t FOOTPRINT_LAYER = 4;

int64_t tile_of(int64_t world_m) {
	constexpr int64_t side = gigant::grid::CHUNK_SIZE;
	return (world_m - (world_m % side + side) % side) / side;
}
} // namespace

void GigantStreamScheduler::set_world_core(const Ref<GigantWorldCore> &p_core) {
	if (world_core.is_null()) {
		world_core = p_core;
	}
}

void GigantStreamScheduler::_remove_footprint_exception(const RID &p_tile) {
	auto it = std::find(proxy_exceptions.begin(), proxy_exceptions.end(), p_tile);
	if (it == proxy_exceptions.end()) {
		return;
	}
	if (ObjectDB::get_instance(proxy_human)) {
		PhysicsServer3D::get_singleton()->body_remove_collision_exception(proxy_human_rid, p_tile);
	}
	proxy_exceptions.erase(it);
}

void GigantStreamScheduler::_release_footprint_proxy() {
	if (!footprint_proxy) {
		return;
	}
	while (!proxy_exceptions.empty()) {
		_remove_footprint_exception(proxy_exceptions.back());
	}
	ring_root->remove_child(footprint_proxy);
	footprint_proxy->queue_free();
	footprint_proxy = nullptr;
	proxy_shapes = 0;
}

void GigantStreamScheduler::update_footprint_proxy(CharacterBody3D *p_human) {
	if (!initialized || world_core.is_null() || !p_human || !p_human->is_inside_tree()) {
		_release_footprint_proxy();
		return;
	}
	const Vector3 local = p_human->get_global_position();
	const double world_x = double(origin_chunk_x) * gigant::grid::CHUNK_SIZE + origin_off_x + local.x;
	const double world_z = double(origin_chunk_z) * gigant::grid::CHUNK_SIZE + origin_off_z + local.z;
	const int64_t x = int64_t(std::floor(world_x * 0.25 + 0.5)) * 4 - PROXY_SIDE / 2;
	const int64_t z = int64_t(std::floor(world_z * 0.25 + 0.5)) * 4 - PROXY_SIDE / 2;
	constexpr int step = PROXY_SIDE + 1;
	std::array<int32_t, PROXY_POINTS> depths;
	bool altered = false;
	for (int j = 0; j < step; ++j) {
		for (int i = 0; i < step; ++i) {
			const int32_t value = world_core->deltas().height_cm(x + i, z + j);
			depths[j * step + i] = value;
			altered |= value != 0;
		}
	}
	if (!altered) {
		_release_footprint_proxy();
		return;
	}

	if (!footprint_proxy || x != proxy_x || z != proxy_z || depths != proxy_heights ||
			p_human->get_instance_id() != uint64_t(proxy_human)) {
		_release_footprint_proxy();
		proxy_x = x;
		proxy_z = z;
		proxy_heights = depths;
		proxy_human = p_human->get_instance_id();
		proxy_human_rid = p_human->get_rid();
		p_human->set_collision_mask(p_human->get_collision_mask() | FOOTPRINT_LAYER);

		footprint_proxy = memnew(StaticBody3D);
		footprint_proxy->set_name("HumanFootprintProxy");
		footprint_proxy->set_collision_layer(FOOTPRINT_LAYER);
		footprint_proxy->set_collision_mask(0);
		footprint_proxy->set_position(Vector3(local.x + (double(x) - world_x), -origin_off_y,
				local.z + (double(z) - world_z)));
		std::array<Vector3, PROXY_POINTS> surface;
		for (int j = 0; j < step; ++j) {
			for (int i = 0; i < step; ++i) {
				const float y = height->sample_world_base(x + i, z + j) + depths[j * step + i] * 0.01f;
				surface[j * step + i] = Vector3(i, y, j);
			}
		}
		auto add_triangle = [&](int a, int b, int c) {
			PackedVector3Array vertices;
			const Vector3 center = (surface[a] + surface[b] + surface[c]) / 3.0f;
			for (int index : {a, b, c}) {
				const Vector3 top = surface[index] - center;
				vertices.append(top);
				vertices.append(top - Vector3(0, 0.08f, 0));
			}
			Ref<ConvexPolygonShape3D> shape;
			shape.instantiate();
			shape->set_margin(0.001f);
			shape->set_points(vertices);
			CollisionShape3D *slot = memnew(CollisionShape3D);
			slot->set_position(center);
			slot->set_shape(shape);
			footprint_proxy->add_child(slot);
			++proxy_shapes;
		};
		for (int j = 0; j < PROXY_SIDE; ++j) {
			for (int i = 0; i < PROXY_SIDE; ++i) {
				const int a = j * step + i;
				// Match the Clipmap's diagonal so the capsule and the rendered pit share a floor.
				add_triangle(a, a + 1, a + step + 1);
				add_triangle(a, a + step + 1, a + step);
			}
		}
		ring_root->add_child(footprint_proxy);
		footprint_proxy->reset_physics_interpolation();
		++proxy_builds;
	}

	// Only the active human ignores the base surfaces intersecting its proxy.
	// Tiles may mount asynchronously after the proxy was built.
	for (int64_t cz = tile_of(z); cz <= tile_of(z + PROXY_SIDE); ++cz) {
		for (int64_t cx = tile_of(x); cx <= tile_of(x + PROXY_SIDE); ++cx) {
			const auto tile = active[RING_PHYSICS].find({cx, cz, RING_PHYSICS});
			if (tile == active[RING_PHYSICS].end() || !tile->second.body) {
				continue;
			}
			const RID tile_rid = tile->second.body->get_rid();
			if (std::find(proxy_exceptions.begin(), proxy_exceptions.end(), tile_rid) == proxy_exceptions.end()) {
				PhysicsServer3D::get_singleton()->body_add_collision_exception(proxy_human_rid, tile_rid);
				proxy_exceptions.push_back(tile_rid);
			}
		}
	}
}
