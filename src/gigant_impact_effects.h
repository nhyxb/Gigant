#ifndef GIGANT_IMPACT_EFFECTS_H
#define GIGANT_IMPACT_EFFECTS_H

#include <godot_cpp/classes/material.hpp>
#include <godot_cpp/classes/multi_mesh.hpp>
#include <godot_cpp/classes/multi_mesh_instance3d.hpp>
#include <godot_cpp/classes/node3d.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/transform3d.hpp>
#include <godot_cpp/variant/vector3.hpp>

#include <cstdint>
#include <vector>

namespace godot {

class GigantTerrain;

/// Impact presentation for settled contacts (ADR-20 表现层附录 §5): building debris,
/// low rim dust and an air ripple. All parts share the profile-controlled MultiMesh pools.
class GigantImpactEffects : public Node3D {
	GDCLASS(GigantImpactEffects, Node3D)

public:
	GigantImpactEffects();
	~GigantImpactEffects() override;

	/// Materials are created by GDScript from the project shaders and passed in.
	bool setup(const Ref<Material> &p_debris_material, const Ref<Material> &p_dust_material,
			const Ref<Material> &p_ripple_material,
			int64_t p_debris_capacity, int64_t p_dust_capacity, int64_t p_ring_capacity);
	void set_terrain(GigantTerrain *p_terrain);
	void configure(int64_t p_debris_per_impact, int64_t p_dust_per_impact);

	/// Scene coordinates of the particles follow the floating origin.
	void set_origin(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset);
	void shift(const Vector3 &p_offset);

	void present_impact(const Dictionary &p_impact, double p_observer_height_m);
	void advance(double p_delta);
	Dictionary get_stats() const;

	static void _bind_methods();

private:
	struct Debris {
		Vector3 position;
		Vector3 velocity;
		Basis rotation;
		Vector3 axis;
		float spin = 0.0f;
		float size = 1.0f;
		float life = 0.0f;
	};
	struct Dust {
		Vector3 position;
		Vector3 velocity;
		float size = 1.0f;
		float growth = 1.0f;
		float life = 0.0f;
		float max_life = 1.0f;
		float alpha = 1.0f;
	};
	struct Ring {
		Vector3 position;
		float from = 0.0f;
		float to = 0.0f;
		float life = 0.0f;
		float max_life = 1.0f;
		float alpha = 1.0f;
	};

	Ref<MultiMesh> debris_mesh, dust_mesh, ring_mesh;
	MultiMeshInstance3D *debris_node = nullptr;
	MultiMeshInstance3D *dust_node = nullptr;
	MultiMeshInstance3D *ripple_node = nullptr;
	GigantTerrain *terrain = nullptr;

	int64_t debris_capacity = 0;
	int64_t dust_capacity = 0;
	int64_t ring_capacity = 0;
	int64_t debris_per_impact = 0;
	int64_t dust_per_impact = 0;
	int64_t origin_chunk_x = 0;
	int64_t origin_chunk_z = 0;
	Vector3 origin_offset;

	std::vector<Debris> debris;
	std::vector<Dust> dust;
	std::vector<Ring> rings;
	uint64_t random_state = 0x9E3779B97F4A7C15ULL;
	std::vector<float> debris_buffer, dust_buffer;

	int64_t debris_spawned = 0;
	int64_t dust_spawned = 0;
	int64_t rings_spawned = 0;
	int64_t debris_dropped = 0;
	int64_t dust_dropped = 0;
	int64_t impacts = 0;

	double _random();
	void _upload_rings();
};

} // namespace godot

#endif
