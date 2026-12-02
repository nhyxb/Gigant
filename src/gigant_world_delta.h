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
		uint32_t format_version = 1;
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
	};

	const ChunkDelta *find(ChunkCoord key) const;
	bool is_destroyed(ChunkCoord key, uint64_t id) const;
	int16_t height_cm(int64_t wx, int64_t wz) const;
	double sample(double wx, double wz) const;
	size_t size() const { return chunks.size(); }

private:
	friend class WorldCore;
	std::unordered_map<ChunkCoord, ChunkDelta, ChunkHash> chunks;
	Metadata metadata;
	SnapshotSink *sink = nullptr;
	void commit(const std::vector<ChunkChange> &changes);
};

} // namespace gigant

#endif
