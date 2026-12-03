#include "gigant_impact_effects.h"

#include "gigant_terrain.h"
#include "gigant_world_delta.h"

#include <godot_cpp/classes/array_mesh.hpp>
#include <godot_cpp/classes/geometry_instance3d.hpp>
#include <godot_cpp/classes/quad_mesh.hpp>
#include <godot_cpp/classes/rendering_server.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/core/memory.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/color.hpp>
#include <godot_cpp/variant/packed_color_array.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_vector2_array.hpp>
#include <godot_cpp/variant/packed_vector3_array.hpp>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <utility>

using namespace godot;

namespace {
constexpr double GRAVITY = 9.81;
constexpr int64_t CHUNK_M = 64;

MultiMeshInstance3D *make_pool_node(Node *p_parent, const char *p_name, const Ref<Mesh> &p_mesh,
		const Ref<Material> &p_material, int64_t p_capacity) {
	Ref<MultiMesh> multimesh;
	multimesh.instantiate();
	multimesh->set_mesh(p_mesh);
	multimesh->set_transform_format(MultiMesh::TRANSFORM_3D);
	multimesh->set_use_colors(true);
	multimesh->set_instance_count(p_capacity);
	multimesh->set_visible_instance_count(0);
	MultiMeshInstance3D *node = memnew(MultiMeshInstance3D);
	node->set_name(p_name);
	node->set_physics_interpolation_mode(Node::PHYSICS_INTERPOLATION_MODE_OFF);
	node->set_multimesh(multimesh);
	node->set_material_override(p_material);
	node->set_custom_aabb(AABB(Vector3(-40000.0f, -6000.0f, -40000.0f), Vector3(80000.0f, 12000.0f, 80000.0f)));
	node->set_cast_shadows_setting(GeometryInstance3D::SHADOW_CASTING_SETTING_OFF);
	p_parent->add_child(node);
	RenderingServer::get_singleton()->multimesh_set_physics_interpolated(multimesh->get_rid(), false);
	return node;
}

/// A shaded box with vertex colours, sized for one building fragment.
Ref<Mesh> make_debris_mesh() {
	const Vector3 half(0.5f, 0.28f, 0.38f);
	const Vector3 faces[6][2] = {
		{ Vector3(0, 0, 1), Vector3(0, 0, -1) }, { Vector3(0, 1, 0), Vector3(0, -1, 0) },
		{ Vector3(1, 0, 0), Vector3(-1, 0, 0) },
	};
	PackedVector3Array vertices;
	PackedVector3Array normals;
	PackedColorArray colors;
	PackedInt32Array indices;
	for (int f = 0; f < 6; ++f) {
		const Vector3 normal = faces[f / 2][f % 2];
		const Vector3 tangent = std::abs(normal.y) > 0.5f ? Vector3(1, 0, 0) : Vector3(0, 1, 0);
		const Vector3 bitangent = normal.cross(tangent);
		// Concrete, slate and charred fragments alternate so the spray reads as building debris.
		const Color tone[3] = { Color(0.46f, 0.45f, 0.43f), Color(0.30f, 0.30f, 0.29f), Color(0.16f, 0.15f, 0.14f) };
		const Color color = tone[f % 3] * (normal.y > 0.5f ? 1.0f : (normal.y < -0.5f ? 0.7f : 0.88f));
		const int first = (int)vertices.size();
		for (const Vector2 corner : { Vector2(-1, -1), Vector2(1, -1), Vector2(1, 1), Vector2(-1, 1) }) {
			vertices.append(normal * half + tangent * half * corner.x + bitangent * half * corner.y);
			normals.append(normal);
			colors.append(color);
		}
		indices.append(first);
		indices.append(first + 2);
		indices.append(first + 1);
		indices.append(first);
		indices.append(first + 3);
		indices.append(first + 2);
	}
	Array arrays;
	arrays.resize(Mesh::ARRAY_MAX);
	arrays[Mesh::ARRAY_VERTEX] = vertices;
	arrays[Mesh::ARRAY_NORMAL] = normals;
	arrays[Mesh::ARRAY_COLOR] = colors;
	arrays[Mesh::ARRAY_INDEX] = indices;
	Ref<ArrayMesh> mesh;
	mesh.instantiate();
	mesh->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, arrays);
	return mesh;
}

/// Flat annulus of unit outer radius; UV.y runs from the inner to the outer edge.
Ref<Mesh> make_ring_mesh() {
	constexpr int SEGMENTS = 48;
	constexpr float INNER = 0.71f;
	PackedVector3Array vertices;
	PackedVector3Array normals;
	PackedVector2Array uvs;
	PackedInt32Array indices;
	for (int i = 0; i <= SEGMENTS; ++i) {
		const float angle = 6.28318530718f * float(i) / float(SEGMENTS);
		const Vector3 direction(std::sin(angle), 0.0f, std::cos(angle));
		vertices.append(direction * INNER);
		vertices.append(direction);
		normals.append(Vector3(0, 1, 0));
		normals.append(Vector3(0, 1, 0));
		uvs.append(Vector2(float(i) / float(SEGMENTS), 0.0f));
		uvs.append(Vector2(float(i) / float(SEGMENTS), 1.0f));
	}
	for (int i = 0; i < SEGMENTS; ++i) {
		const int a = i * 2;
		indices.append(a);
		indices.append(a + 2);
		indices.append(a + 1);
		indices.append(a + 1);
		indices.append(a + 2);
		indices.append(a + 3);
	}
	Array arrays;
	arrays.resize(Mesh::ARRAY_MAX);
	arrays[Mesh::ARRAY_VERTEX] = vertices;
	arrays[Mesh::ARRAY_NORMAL] = normals;
	arrays[Mesh::ARRAY_TEX_UV] = uvs;
	arrays[Mesh::ARRAY_INDEX] = indices;
	Ref<ArrayMesh> mesh;
	mesh.instantiate();
	mesh->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, arrays);
	return mesh;
}
} // namespace

GigantImpactEffects::GigantImpactEffects() {
}

GigantImpactEffects::~GigantImpactEffects() {
}

bool GigantImpactEffects::setup(const Ref<Material> &p_debris_material, const Ref<Material> &p_dust_material,
		const Ref<Material> &p_ripple_material,
		int64_t p_debris_capacity, int64_t p_dust_capacity, int64_t p_ring_capacity) {
	ERR_FAIL_COND_V_MSG(debris_node != nullptr, false, "GigantImpactEffects.setup: already set up");
	ERR_FAIL_COND_V_MSG(p_debris_material.is_null() || p_dust_material.is_null() ||
			p_ripple_material.is_null(), false, "GigantImpactEffects.setup: materials must not be null");
	ERR_FAIL_COND_V_MSG(p_debris_capacity < 0 || p_dust_capacity < 0 || p_ring_capacity < 1, false,
			"GigantImpactEffects.setup: invalid capacities");
	debris_capacity = p_debris_capacity;
	dust_capacity = p_dust_capacity;
	ring_capacity = p_ring_capacity;
	set_as_top_level(true);
	set_transform(Transform3D());

	Ref<QuadMesh> quad;
	quad.instantiate();
	quad->set_size(Vector2(1.0f, 1.0f));
	Ref<Mesh> ring = make_ring_mesh();
	debris_node = make_pool_node(this, "Debris", make_debris_mesh(), p_debris_material, debris_capacity);
	dust_node = make_pool_node(this, "Dust", quad, p_dust_material, dust_capacity);
	ripple_node = make_pool_node(this, "AirRipples", ring, p_ripple_material, ring_capacity);
	debris_buffer.assign((size_t)std::max<int64_t>(debris_capacity, 1) * 16, 0.0f);
	dust_buffer.assign((size_t)std::max<int64_t>(dust_capacity, 1) * 16, 0.0f);
	return true;
}

void GigantImpactEffects::set_terrain(GigantTerrain *p_terrain) {
	terrain = p_terrain;
}

void GigantImpactEffects::configure(int64_t p_debris_per_impact, int64_t p_dust_per_impact) {
	debris_per_impact = std::max<int64_t>(p_debris_per_impact, 0);
	dust_per_impact = std::max<int64_t>(p_dust_per_impact, 0);
}

void GigantImpactEffects::set_origin(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) {
	origin_chunk_x = p_chunk_x;
	origin_chunk_z = p_chunk_z;
	origin_offset = p_offset;
}

void GigantImpactEffects::shift(const Vector3 &p_offset) {
	for (Debris &piece : debris) {
		piece.position += p_offset;
	}
	for (Dust &puff : dust) {
		puff.position += p_offset;
	}
	for (Ring &ring : rings) {
		ring.position += p_offset;
	}
}

double GigantImpactEffects::_random() {
	uint64_t bits = (random_state += 0x9e3779b97f4a7c15ULL);
	bits = (bits ^ (bits >> 30)) * 0xbf58476d1ce4e5b9ULL;
	bits = (bits ^ (bits >> 27)) * 0x94d049bb133111ebULL;
	return double((bits ^ (bits >> 31)) >> 11) * (1.0 / 9007199254740992.0);
}

void GigantImpactEffects::present_impact(const Dictionary &p_impact, double p_observer_height_m) {
	if (debris_node == nullptr) {
		return;
	}
	const int64_t chunk_x = p_impact["chunk_x"];
	const int64_t chunk_z = p_impact["chunk_z"];
	const Vector3 offset = p_impact["offset"];
	const double world_x = (double)chunk_x * (double)CHUNK_M + (double)offset.x;
	const double world_z = (double)chunk_z * (double)CHUNK_M + (double)offset.z;
	const double height = (double)p_impact.get("height_m", 50.0);
	const double length = (double)p_impact.get("footprint_length_m", 7.0);
	const double width = (double)p_impact.get("footprint_width_m", 2.9);
	const double yaw = (double)p_impact.get("yaw", 0.0);
	const bool seated = (int64_t)p_impact.get("kind", 0) == 2;
	const double scale = std::max(height, 1.0) / 50.0;
	const double ground = terrain != nullptr && terrain->is_initialized()
			? terrain->surface_height(world_x, world_z) : (double)offset.y;
	const Vector3 centre((float)(world_x - ((double)origin_chunk_x * (double)CHUNK_M + (double)origin_offset.x)),
			(float)(ground - (double)origin_offset.y),
			(float)(world_z - ((double)origin_chunk_z * (double)CHUNK_M + (double)origin_offset.z)));

	// Close observers see fragments. The faint atmospheric pressure front becomes useful at altitude.
	const double far_mix = std::clamp(std::log2(std::max(p_observer_height_m, 1.0) / 200.0) / 3.0, 0.0, 1.0);
	const double amount = seated ? 1.5 : 1.0;
	const int64_t debris_count = std::llround((double)debris_per_impact * amount * (1.0 - far_mix));
	const int64_t dust_count = std::llround((double)dust_per_impact * amount * (1.0 - 0.75 * far_mix));
	const float lifetime = 1.0f + 0.35f * (float)std::log2(scale + 1.0);
	const double speed = 6.0 + 0.35 * std::min(length, 400.0);
	const double cos_yaw = std::cos(yaw), sin_yaw = std::sin(yaw);
	const auto outward = [&](double &r_x, double &r_z) {
		const double angle = _random() * 6.283185307179586;
		const double along = std::sin(angle), across = std::cos(angle);
		r_x = across * cos_yaw + along * sin_yaw;
		r_z = along * cos_yaw - across * sin_yaw;
		return std::make_pair(across, along);
	};
	for (int64_t i = 0; i < debris_count; ++i) {
		if ((int64_t)debris.size() >= debris_capacity) {
			++debris_dropped;
			break;
		}
		double dir_x, dir_z;
		const auto local = outward(dir_x, dir_z);
		// Fragments leave from anywhere inside the outline and fly outwards.
		const double reach = std::sqrt(_random()) * 0.5;
		Debris piece;
		piece.position = centre + Vector3((float)(local.first * reach * width), 0.0f, (float)(local.second * reach * length));
		const double launch = speed * (0.45 + 0.65 * _random());
		piece.velocity = Vector3((float)(dir_x * launch * (0.5 + 0.5 * _random())),
				(float)(launch * (0.55 + 0.6 * _random())), (float)(dir_z * launch * (0.5 + 0.5 * _random())));
		piece.axis = Vector3((float)_random() - 0.5f, (float)_random() - 0.5f, (float)_random() - 0.5f).normalized();
		piece.rotation = Basis(piece.axis, (float)(_random() * 6.28318530718));
		piece.spin = (float)(2.0 + 7.0 * _random());
		piece.size = (float)std::clamp(width * 0.05, 0.35, 12.0) * (float)(0.6 + 0.8 * _random());
		piece.life = lifetime * (float)(0.8 + 0.5 * _random());
		debris.push_back(piece);
		++debris_spawned;
	}
	const gigant::ContactOutline rim(width, length, cos_yaw, sin_yaw);
	for (int64_t i = 0; i < dust_count; ++i) {
		if ((int64_t)dust.size() >= dust_capacity) {
			++dust_dropped;
			break;
		}
		const size_t edge = size_t(i) % rim.vertices.size();
		const auto &a = rim.vertices[edge];
		const auto &b = rim.vertices[(edge + 1) % rim.vertices.size()];
		const double t = _random();
		const double x = a.x + (b.x - a.x) * t;
		const double z = a.z + (b.z - a.z) * t;
		const float drift = float(std::clamp(width * 0.033, 0.15, 55.0));
		Dust puff;
		puff.size = float(std::clamp(width * 0.15, 0.30, 240.0));
		const float edge_ground = terrain != nullptr && terrain->is_initialized()
				? float(terrain->surface_height(world_x + x, world_z + z) - origin_offset.y)
				: centre.y;
		puff.position = Vector3(centre.x + float(x), edge_ground + puff.size * 0.10f, centre.z + float(z));
		puff.velocity = Vector3(float(x), 0, float(z)).normalized() * drift;
		puff.velocity.y = puff.size * 0.11f;
		puff.growth = float(0.35 + 0.18 * _random());
		puff.max_life = float(0.55 + 0.27 * _random());
		puff.life = puff.max_life;
		puff.alpha = float(0.075 + 0.035 * _random());
		dust.push_back(puff);
		++dust_spawned;
	}
	if (far_mix > 0.02 && (int64_t)rings.size() < ring_capacity) {
		Ring ripple;
		ripple.position = centre;
		ripple.from = float(length * 0.56);
		ripple.to = float(length * 1.55);
		ripple.max_life = float(1.05 + 0.35 * std::log2(scale + 1.0));
		ripple.alpha = float(0.22 * far_mix);
		rings.push_back(ripple);
		++rings_spawned;
	}
	++impacts;
}

void GigantImpactEffects::advance(double p_delta) {
	if (debris_node == nullptr || !std::isfinite(p_delta) || p_delta <= 0.0) {
		return;
	}
	const float dt = (float)std::min(p_delta, 0.1);
	const double origin_x = (double)origin_chunk_x * (double)CHUNK_M + (double)origin_offset.x;
	const double origin_z = (double)origin_chunk_z * (double)CHUNK_M + (double)origin_offset.z;
	size_t alive = 0;
	for (size_t i = 0; i < debris.size(); ++i) {
		Debris &piece = debris[i];
		piece.life -= dt;
		piece.velocity.y -= (float)GRAVITY * dt;
		piece.position += piece.velocity * dt;
		if (terrain != nullptr && terrain->is_initialized()) {
			const double ground = terrain->surface_height(origin_x + (double)piece.position.x,
					origin_z + (double)piece.position.z) - (double)origin_offset.y;
			if ((double)piece.position.y < ground) {
				// Bounce once or twice, then settle on the rendered surface.
				piece.position.y = (float)ground;
				piece.velocity.y = std::abs(piece.velocity.y) * 0.32f;
				piece.velocity.x *= 0.62f;
				piece.velocity.z *= 0.62f;
				piece.spin *= 0.6f;
			}
		}
		piece.rotation = Basis(piece.axis, piece.spin * dt) * piece.rotation;
		if (piece.life > 0.0f) {
			if (alive != i) {
				debris[alive] = piece;
			}
			++alive;
		}
	}
	debris.resize(alive);
	for (size_t i = 0; i < debris.size(); ++i) {
		const Debris &piece = debris[i];
		const float shade = 0.8f + 0.4f * ((float)((i * 37) % 11) / 11.0f);
		const Basis basis = piece.rotation.scaled(Vector3(piece.size * 1.3f, piece.size, piece.size * 0.9f));
		const size_t t = i * 16;
		for (int row = 0; row < 3; ++row) {
			for (int column = 0; column < 3; ++column) {
				debris_buffer[t + row * 4 + column] = basis.rows[row][column];
			}
			debris_buffer[t + row * 4 + 3] = piece.position[row];
		}
		debris_buffer[t + 12] = shade;
		debris_buffer[t + 13] = shade;
		debris_buffer[t + 14] = shade;
		debris_buffer[t + 15] = 1.0f;
	}
	{
		PackedFloat32Array buffer;
		buffer.resize((int64_t)debris_buffer.size());
		std::memcpy(buffer.ptrw(), debris_buffer.data(), debris_buffer.size() * sizeof(float));
		RenderingServer::get_singleton()->multimesh_set_buffer(debris_node->get_multimesh()->get_rid(), buffer);
		debris_node->get_multimesh()->set_visible_instance_count((int32_t)debris.size());
	}

	alive = 0;
	for (size_t i = 0; i < dust.size(); ++i) {
		Dust &puff = dust[i];
		puff.life -= dt;
		puff.position += puff.velocity * dt;
		puff.velocity *= 1.0f - 0.9f * dt;
		puff.size += puff.growth * dt * puff.size;
		if (puff.life > 0.0f) {
			if (alive != i) {
				dust[alive] = puff;
			}
			++alive;
		}
	}
	dust.resize(alive);
	for (size_t i = 0; i < dust.size(); ++i) {
		const Dust &puff = dust[i];
		const float left = puff.life / puff.max_life;
		const Basis basis = Basis::from_scale(Vector3(puff.size, puff.size * 0.24f, puff.size));
		const size_t t = i * 16;
		for (int row = 0; row < 3; ++row) {
			for (int column = 0; column < 3; ++column) {
				dust_buffer[t + row * 4 + column] = basis.rows[row][column];
			}
			dust_buffer[t + row * 4 + 3] = puff.position[row];
		}
		dust_buffer[t + 12] = 1.0f;
		dust_buffer[t + 13] = 1.0f;
		dust_buffer[t + 14] = 1.0f;
		dust_buffer[t + 15] = puff.alpha * left * left;
	}
	{
		PackedFloat32Array buffer;
		buffer.resize((int64_t)dust_buffer.size());
		std::memcpy(buffer.ptrw(), dust_buffer.data(), dust_buffer.size() * sizeof(float));
		RenderingServer::get_singleton()->multimesh_set_buffer(dust_node->get_multimesh()->get_rid(), buffer);
		dust_node->get_multimesh()->set_visible_instance_count((int32_t)dust.size());
	}

	alive = 0;
	for (size_t i = 0; i < rings.size(); ++i) {
		Ring &ring = rings[i];
		ring.life += dt;
		if (ring.life < ring.max_life) {
			if (alive != i) {
				rings[alive] = ring;
			}
			++alive;
		}
	}
	rings.resize(alive);
	_upload_rings();
}

void GigantImpactEffects::_upload_rings() {
	Ref<MultiMesh> multimesh = ripple_node->get_multimesh();
	int32_t shown = 0;
	for (const Ring &ring : rings) {
		if (shown >= (int32_t)multimesh->get_instance_count()) {
			continue;
		}
		const float t = std::clamp(ring.life / ring.max_life, 0.0f, 1.0f);
		// Eases out: the front slows down while it fades.
		const float radius = ring.from + (ring.to - ring.from) * (1.0f - (1.0f - t) * (1.0f - t));
		const float lift = radius * 0.025f;
		const Transform3D pose(Basis::from_scale(Vector3(radius, 1.0f, radius)), ring.position + Vector3(0, lift, 0));
		const float alpha = ring.alpha * (1.0f - t) * (1.0f - t);
		multimesh->set_instance_transform(shown, pose);
		multimesh->set_instance_color(shown, Color(1.0f, 1.0f, 1.0f, alpha));
		++shown;
	}
	multimesh->set_visible_instance_count(shown);
}

Dictionary GigantImpactEffects::get_stats() const {
	Dictionary out;
	out["debris_capacity"] = debris_capacity;
	out["dust_capacity"] = dust_capacity;
	out["debris_per_impact"] = debris_per_impact;
	out["dust_per_impact"] = dust_per_impact;
	out["debris"] = (int64_t)debris.size();
	out["dust"] = (int64_t)dust.size();
	out["rings"] = (int64_t)rings.size();
	out["debris_spawned"] = debris_spawned;
	out["dust_spawned"] = dust_spawned;
	out["rings_spawned"] = rings_spawned;
	out["debris_dropped"] = debris_dropped;
	out["dust_dropped"] = dust_dropped;
	out["impacts"] = impacts;
	return out;
}

void GigantImpactEffects::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "debris_material", "dust_material", "ripple_material",
					"debris_capacity", "dust_capacity", "ring_capacity"),
			&GigantImpactEffects::setup);
	ClassDB::bind_method(D_METHOD("set_terrain", "terrain"), &GigantImpactEffects::set_terrain);
	ClassDB::bind_method(D_METHOD("configure", "debris_per_impact", "dust_per_impact"), &GigantImpactEffects::configure);
	ClassDB::bind_method(D_METHOD("set_origin", "chunk_x", "chunk_z", "offset"), &GigantImpactEffects::set_origin);
	ClassDB::bind_method(D_METHOD("shift", "offset"), &GigantImpactEffects::shift);
	ClassDB::bind_method(D_METHOD("present_impact", "impact", "observer_height_m"), &GigantImpactEffects::present_impact);
	ClassDB::bind_method(D_METHOD("advance", "delta"), &GigantImpactEffects::advance);
	ClassDB::bind_method(D_METHOD("get_stats"), &GigantImpactEffects::get_stats);
}
