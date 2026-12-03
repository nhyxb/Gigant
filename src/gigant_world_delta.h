#ifndef GIGANT_WORLD_DELTA_H
#define GIGANT_WORLD_DELTA_H

#include <array>
#include <cstdint>
#include <memory>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace gigant {

struct ChunkCoord {
	int64_t x = 0;
	int64_t z = 0;
	bool operator==(const ChunkCoord &other) const { return x == other.x && z == other.z; }
};
struct ChunkHash {
	size_t operator()(const ChunkCoord &key) const {
		const uint64_t bits = uint64_t(key.x) * 0xBF58476D1CE4E5B9ULL ^ uint64_t(key.z) * 0x94D049BB133111EBULL;
		return size_t(bits ^ (bits >> 32));
	}
};

// Version 1, stored once per accepted contact. Horizontal offsets are centimeters
// within a 64 m chunk and bearing is in 1/65536 turns.
struct MacroStamp {
	static constexpr uint32_t RULE_VERSION = 1;
	uint64_t id;
	ChunkCoord chunk;
	uint16_t offset_x_cm, offset_z_cm, bearing;
	uint8_t kind;
	double height, width, length, shock;
	double cos_yaw, sin_yaw;

	double x() const { return double(chunk.x) * 64.0 + offset_x_cm * 0.01; }
	double z() const { return double(chunk.z) * 64.0 + offset_z_cm * 0.01; }
	double index_radius() const;
	int16_t height_cm(double wx, double wz) const;
};

class WorldCore;

class MemoryDeltaStore {
public:
	static constexpr int SIDE = 64;
	using HeightPatch = std::array<int16_t, SIDE * SIDE>;

	struct Metadata {
		int64_t seed = 0;
		int64_t terrain_version = 0;
		int64_t city_version = 0;
		int64_t building_id_version = 0;
		uint32_t format_version = 2;
	};

	struct ChunkDelta {
		std::unordered_set<uint64_t> destroyed;
		std::unique_ptr<HeightPatch> heights;
	};
	struct ChunkChange {
		ChunkCoord key;
		std::vector<uint64_t> destroyed;
		std::vector<std::pair<uint16_t, int16_t>> heights;
	};

	// Phase 5 receives the complete transaction. Views are borrowed only during commit.
	struct SnapshotView {
		ChunkCoord key;
		const ChunkDelta *snapshot;
	};
	class SnapshotSink {
	public:
		virtual ~SnapshotSink() = default;
		virtual void commit(const Metadata &world, const std::vector<SnapshotView> &snapshots) = 0;
		virtual void commit_macro(const Metadata &world, const MacroStamp &stamp) = 0;
	};

	const ChunkDelta *find(ChunkCoord key) const;
	bool is_destroyed(ChunkCoord key, uint64_t id) const;
	int16_t height_cm(int64_t wx, int64_t wz) const;
	double sample(double wx, double wz) const;
	float macro_coverage(double wx, double wz, double spacing) const;
	size_t size() const { return chunks.size(); }
	size_t macro_count() const { return stamps.size(); }
	size_t macro_index_entries() const { return index_entries; }
	std::vector<const MacroStamp *> macro_candidates(ChunkCoord key) const;
	static int16_t height_profile_cm(double dx, double dz, double a, double b,
			double c, double s, double depth);
	static int16_t combine_height(int16_t a, int16_t b);

private:
	friend class WorldCore;
	std::unordered_map<ChunkCoord, ChunkDelta, ChunkHash> chunks;
	Metadata metadata;
	SnapshotSink *sink = nullptr;
	void commit(const std::vector<ChunkChange> &changes);
	bool commit_macro(const MacroStamp &stamp);

	using StampBucket = std::unordered_map<ChunkCoord, std::vector<uint64_t>, ChunkHash>;
	std::unordered_map<uint64_t, MacroStamp> stamps;
	std::vector<StampBucket> stamp_index;
	size_t index_entries = 0;
};

} // namespace gigant

#endif
