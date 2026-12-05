#ifndef GIGANT_WORLD_CORE_H
#define GIGANT_WORLD_CORE_H

#include "gigant_city.h"
#include "gigant_sound_delay.h"
#include "gigant_world_delta.h"

#include <godot_cpp/variant/packed_vector2_array.hpp>
#include <godot_cpp/variant/transform3d.hpp>

namespace gigant {

struct ContactEvent {
	uint64_t id;
	ContactKind kind;
	WorldPoint center;
	double yaw, height, length, width, shock_radius;
};

class WorldCore {
public:
	struct BuildingHit {
		ChunkCoord owner;
		uint64_t id;
		WorldPoint position;
		double weight;
		bool direct;
	};
	struct CraterStamp {
		ChunkCoord chunk;
		int min_x, min_z, max_x, max_z;
	};
	struct Impact {
		std::vector<CraterStamp> changed_terrain;
		std::vector<BuildingHit> destroyed;
		std::vector<uint64_t> blocked;
		bool macro = false;
		double macro_radius = 0.0;
	};
	MemoryDeltaStore store;
	void set_metadata(const MemoryDeltaStore::Metadata &metadata) { store.metadata = metadata; }
	void set_snapshot_sink(MemoryDeltaStore::SnapshotSink *sink) { store.sink = sink; }
	Impact settle(const ContactEvent &event, const godot::GigantCityGenerator &city);
	bool building_destroyed(ChunkCoord key, const godot::GigantCityGenerator::Building &building) const;
	static bool human_hit(const ContactEvent &event, WorldPoint feet, double radius);
};

} // namespace gigant

namespace godot {

class GigantGiantSimulation;

class GigantWorldCore : public RefCounted {
	GDCLASS(GigantWorldCore, RefCounted)

public:
	bool setup(const Ref<GigantCityGenerator> &p_city, const Ref<GigantTerrainHeight> &p_height, int64_t p_seed);
	bool submit_contact(int64_t p_kind, int64_t p_token, int64_t p_tier, int64_t p_cx, int64_t p_cz,
			const Vector3 &p_offset, double p_yaw);
	bool contact_hits_human(int64_t p_kind, int64_t p_tier, const Transform3D &p_contact,
			const Vector3 &p_feet, double p_radius) const;
	static PackedVector2Array get_contact_outline(int64_t p_kind);
	bool last_contact_blocked() const { return blocked_last; }
	bool is_destroyed(int64_t p_cx, int64_t p_cz, int64_t p_id) const;
	std::vector<uint64_t> destroyed_ids(gigant::ChunkCoord p_key) const;
	Dictionary get_chunk_delta(int64_t p_cx, int64_t p_cz) const;
	/// Vector outline of one contact: { chunk_x, chunk_z, offset_x_cm, offset_z_cm,
	/// yaw, length_m, width_m, side, height_m, damage, shock_radius_m }.
	Dictionary get_footprint(int64_t p_id) const;
	double height_delta(double p_x, double p_z) const { return core.store.sample(p_x, p_z); }
	const gigant::MemoryDeltaStore &deltas() const { return core.store; }

	void set_listener(int64_t p_cx, int64_t p_cz, const Vector3 &p_offset);
	void reset_listener();
	Array advance_sound(double p_seconds);
	Array drain_impacts();
	Dictionary get_stats() const;

	// Remaining count and max height for an S1 proxy. -1 indicates an untouched block.
	std::pair<int32_t, double> block_survivors(int64_t p_bx, int64_t p_bz) const;
	static void _bind_methods();

private:
	Ref<GigantCityGenerator> city;
	gigant::WorldCore core;
	std::array<int64_t, 3> tokens{{-1, -1, -1}};
	gigant::SoundDelay sound;
	gigant::WorldPoint listener;
	bool listening = false;
	Array impacts;
	uint64_t event_count = 0;
	uint64_t destroyed_count = 0;
	uint64_t blocked_count = 0;
	bool blocked_last = false;
};

} // namespace godot

#endif
