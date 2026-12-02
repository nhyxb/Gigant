#include "gigant_world_delta.h"

#include <cmath>

namespace gigant {

const MemoryDeltaStore::ChunkDelta *MemoryDeltaStore::find(ChunkCoord key) const {
	const auto it = chunks.find(key);
	return it == chunks.end() ? nullptr : &it->second;
}

bool MemoryDeltaStore::is_destroyed(ChunkCoord key, uint64_t id) const {
	const auto *chunk = find(key);
	return chunk && chunk->destroyed.count(id);
}

int16_t MemoryDeltaStore::height_cm(int64_t wx, int64_t wz) const {
	const auto local_x = int((wx % SIDE + SIDE) % SIDE);
	const auto local_z = int((wz % SIDE + SIDE) % SIDE);
	const auto *chunk = find({(wx - local_x) / SIDE, (wz - local_z) / SIDE});
	return chunk && chunk->heights ? (*chunk->heights)[local_z * SIDE + local_x] : 0;
}

double MemoryDeltaStore::sample(double wx, double wz) const {
	const int64_t x = int64_t(std::floor(wx));
	const int64_t z = int64_t(std::floor(wz));
	const double u = wx - double(x);
	const double v = wz - double(z);
	const double a = height_cm(x, z);
	const double b = height_cm(x + 1, z);
	const double c = height_cm(x, z + 1);
	const double d = height_cm(x + 1, z + 1);
	// Same diagonal as the local convex proxy.
	return (u + v <= 1.0 ? a + (b - a) * u + (c - a) * v :
			d + (c - d) * (1.0 - u) + (b - d) * (1.0 - v)) * 0.01;
}

void MemoryDeltaStore::commit(const std::vector<ChunkChange> &changes) {
	for (const ChunkChange &change : changes) {
		if (change.destroyed.empty() && change.heights.empty()) {
			continue;
		}
		auto &chunk = chunks[change.key];
		chunk.destroyed.insert(change.destroyed.begin(), change.destroyed.end());
		if (!change.heights.empty() && !chunk.heights) {
			chunk.heights = std::make_unique<HeightPatch>();
		}
		for (const auto &[index, value] : change.heights) {
			(*chunk.heights)[index] = value;
		}
	}
	if (sink && !changes.empty()) {
		std::vector<SnapshotView> snapshots;
		for (const ChunkChange &change : changes) {
			snapshots.push_back({change.key, find(change.key)});
		}
		sink->commit(metadata, snapshots);
	}
}

} // namespace gigant
