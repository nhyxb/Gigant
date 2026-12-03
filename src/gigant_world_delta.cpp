#include "gigant_world_delta.h"

#include <algorithm>
#include <cmath>
#include <limits>

namespace gigant {

namespace {

int64_t coarse_cell(int64_t chunk, int64_t size) {
	return chunk / size - (chunk % size < 0);
}

} // namespace

double MacroStamp::index_radius() const {
	// Rotated damage outline plus the largest building half diagonal.
	return std::max(shock, std::hypot(width + height * 0.14, length + height * 0.14) * 0.5) + 33.0;
}

int16_t MacroStamp::height_cm(double wx, double wz) const {
	return MemoryDeltaStore::height_profile_cm(wx - x(), wz - z(), width * 0.60,
			length * 0.60, cos_yaw, sin_yaw, (kind == 2 ? 2.4 : 1.55) * height / 50.0);
}

int16_t MemoryDeltaStore::height_profile_cm(double dx, double dz, double a, double b,
		double c, double s, double depth) {
	const double u = (dx * c - dz * s) / a;
	const double v = (dx * s + dz * c) / b;
	const double r2 = u * u + v * v;
	if (r2 >= 1.0) {
		return 0;
	}
	const double profile = r2 < 0.81 ? -(1.0 - r2 / 0.81) * (1.0 - r2 / 0.81) :
			0.06 * (r2 - 0.81) * (1.0 - r2) / (0.095 * 0.095);
	return int16_t(std::clamp(std::lround(profile * depth * 100.0),
			long(std::numeric_limits<int16_t>::min()), long(std::numeric_limits<int16_t>::max())));
}

int16_t MemoryDeltaStore::combine_height(int16_t a, int16_t b) {
	return a < 0 || b < 0 ? std::min(a, b) : std::max(a, b);
}

bool MemoryDeltaStore::commit_macro(const MacroStamp &stamp) {
	if (!stamps.emplace(stamp.id, stamp).second) {
		return false;
	}
	const double radius = stamp.index_radius();
	const ChunkCoord lo{int64_t(std::floor((stamp.x() - radius) / SIDE)),
			int64_t(std::floor((stamp.z() - radius) / SIDE))};
	const ChunkCoord hi{int64_t(std::floor((stamp.x() + radius) / SIDE)),
			int64_t(std::floor((stamp.z() + radius) / SIDE))};
	const int64_t span = std::max(hi.x - lo.x, hi.z - lo.z) + 1;
	int64_t size = 1;
	size_t level = 0;
	while (size < span) {
		size *= 2;
		++level;
	}
	if (level >= stamp_index.size()) {
		stamp_index.resize(level + 1);
	}
	for (int64_t z = coarse_cell(lo.z, size); z <= coarse_cell(hi.z, size); ++z) {
		for (int64_t x = coarse_cell(lo.x, size); x <= coarse_cell(hi.x, size); ++x) {
			stamp_index[level][{x, z}].push_back(stamp.id);
			++index_entries;
		}
	}
	if (sink) {
		sink->commit_macro(metadata, stamp);
	}
	return true;
}

std::vector<const MacroStamp *> MemoryDeltaStore::macro_candidates(ChunkCoord key) const {
	std::vector<const MacroStamp *> result;
	int64_t size = 1;
	for (const auto &level : stamp_index) {
		if (!level.empty()) {
			const auto bucket = level.find({coarse_cell(key.x, size), coarse_cell(key.z, size)});
			if (bucket != level.end()) {
				for (uint64_t id : bucket->second) {
					const auto &stamp = stamps.at(id);
					const double radius = stamp.index_radius();
					const double x = double(key.x) * SIDE;
					const double z = double(key.z) * SIDE;
					if (stamp.x() + radius >= x && stamp.x() - radius < x + SIDE &&
							stamp.z() + radius >= z && stamp.z() - radius < z + SIDE) {
						result.push_back(&stamp);
					}
				}
			}
		}
		size *= 2;
	}
	return result;
}

float MemoryDeltaStore::macro_coverage(double wx, double wz, double spacing) const {
	const double half = spacing * 0.5;
	const ChunkCoord lo{int64_t(std::floor((wx - half) / SIDE)), int64_t(std::floor((wz - half) / SIDE))};
	const ChunkCoord hi{int64_t(std::floor((wx + half) / SIDE)), int64_t(std::floor((wz + half) / SIDE))};
	double coverage = 0.0;
	const auto merge = [&](const std::vector<uint64_t> &ids) {
		for (uint64_t id : ids) {
			const auto &stamp = stamps.at(id);
			const double dx = std::max(0.0, std::abs(stamp.x() - wx) - half);
			const double dz = std::max(0.0, std::abs(stamp.z() - wz) - half);
			const double shock = 1.0 - std::hypot(dx, dz) / stamp.shock;
			if (shock > 0.0) {
				const double area = std::min(1.0, 2.0 * stamp.shock / spacing);
				coverage = std::max(coverage, std::min(1.0, shock * 1.8) * area);
			}
		}
	};
	int64_t size = 1;
	for (const auto &level : stamp_index) {
		const int64_t x0 = coarse_cell(lo.x, size);
		const int64_t z0 = coarse_cell(lo.z, size);
		const int64_t x1 = coarse_cell(hi.x, size);
		const int64_t z1 = coarse_cell(hi.z, size);
		if (uint64_t(x1 - x0 + 1) * uint64_t(z1 - z0 + 1) > level.size()) {
			for (const auto &[key, ids] : level) {
				if (x0 <= key.x && key.x <= x1 && z0 <= key.z && key.z <= z1) {
					merge(ids);
				}
			}
		} else {
			for (int64_t z = z0; z <= z1; ++z) {
				for (int64_t x = x0; x <= x1; ++x) {
					const auto found = level.find({x, z});
					if (found != level.end()) {
						merge(found->second);
					}
				}
			}
		}
		size *= 2;
	}
	return float(coverage);
}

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
	const ChunkCoord key{(wx - local_x) / SIDE, (wz - local_z) / SIDE};
	const auto *chunk = find(key);
	int16_t result = chunk && chunk->heights ? (*chunk->heights)[local_z * SIDE + local_x] : 0;
	for (const auto *stamp : macro_candidates(key)) {
		result = combine_height(result, stamp->height_cm(double(wx), double(wz)));
	}
	return result;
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
