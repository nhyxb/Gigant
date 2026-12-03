#ifndef GIGANT_WORLD_DELTA_H
#define GIGANT_WORLD_DELTA_H

#include <algorithm>
#include <array>
#include <cmath>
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

/// The same contact polygon is used for gameplay, regional masks and rim effects.
struct ContactOutline {
	struct Point { double x, z; };
	static constexpr std::array<Point, 8> CORNERS = {{{-0.30, -0.5}, {0.30, -0.5},
			{0.50, -0.29}, {0.50, 0.34}, {0.37, 0.50}, {-0.37, 0.50},
			{-0.50, 0.34}, {-0.50, -0.29}}};
	std::array<Point, 8> vertices;
	double left = 0.0, right = 0.0, top = 0.0, bottom = 0.0;

	ContactOutline(double p_width, double p_length, double p_cos, double p_sin);
	bool intersects_box(Point p_center, double p_half_x, double p_half_z) const;
	double square_coverage(Point p_center, double p_size) const;
};

// Version 3, stored once per accepted contact. Horizontal offsets are centimeters
// within a 64 m chunk and bearing is in 1/65536 turns. Every contact keeps its
// vector outline (ADR-20 §4); from 800 m the same record is also the damage stamp.
// Version 3 attenuates the depth of the taller tiers.
struct MacroStamp {
	static constexpr uint32_t RULE_VERSION = 3;
	uint64_t id;
	ChunkCoord chunk;
	uint16_t offset_x_cm, offset_z_cm, bearing;
	uint8_t kind;
	bool damage;
	double height, width, length, shock;
	double cos_yaw, sin_yaw;

	double x() const { return double(chunk.x) * 64.0 + offset_x_cm * 0.01; }
	double z() const { return double(chunk.z) * 64.0 + offset_z_cm * 0.01; }
	double index_radius() const;
	double outline_radius() const { return std::hypot(width, length) * 0.5; }
	ContactOutline outline() const { return ContactOutline(width, length, cos_yaw, sin_yaw); }
	double yaw() const { return bearing * (6.2831853071795864769 / 65536.0); }
	int16_t height_cm(double wx, double wz) const;
};

class WorldCore;

/// Depression depth follows the linear stage 4 values up to this scale (800 m).
constexpr double DEPTH_LINEAR_SCALE = 16.0;
/// Depth of the taller tiers grows with the square root of the scale and stops at
/// the former linear depth of 3,200 m, well inside the signed centimetre range.
constexpr double DEPTH_CAP_SCALE = 64.0;

/// Depth in metres of a foot or seat contact by a giant of the given height.
double contact_depth(double p_height, bool p_sitting);

/// Index cell of a chunk for cells `size` chunks wide (floored division).
inline int64_t coarse_cell(int64_t chunk, int64_t size) {
	return chunk / size - (chunk % size < 0);
}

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
	size_t size() const { return chunks.size(); }
	size_t macro_count() const { return damage_stamps; }
	size_t footprint_count() const { return stamps.size(); }
	size_t macro_index_entries() const { return index_entries; }
	/// Damage stamps whose bounds meet a 64 m chunk.
	std::vector<const MacroStamp *> macro_candidates(ChunkCoord key) const;
	const MacroStamp *footprint(uint64_t p_id) const;
	/// Every outline whose bounds meet a circle, each listed once.
	std::vector<const MacroStamp *> footprints_in_region(double p_wx, double p_wz, double p_radius) const;
	/// Calls visit(stamp) for outlines whose bounding circle meets a square texel.
	template <typename Visitor>
	void for_each_stamp_near(double p_wx, double p_wz, double p_spacing, Visitor visit) const;
	float footprint_coverage(double p_wx, double p_wz, double p_spacing) const;
	static int16_t height_profile_cm(double dx, double dz, double a, double b,
			double c, double s, double depth);
	static int16_t combine_height(int16_t a, int16_t b);

private:
	friend class WorldCore;
	std::unordered_map<ChunkCoord, ChunkDelta, ChunkHash> chunks;
	Metadata metadata;
	SnapshotSink *sink = nullptr;
	void commit(const std::vector<ChunkChange> &changes);
	bool commit_footprint(const MacroStamp &stamp);

	using StampBucket = std::unordered_map<ChunkCoord, std::vector<uint64_t>, ChunkHash>;
	/// Visits every bucket of an index whose coarse cell meets the [lo, hi] chunk range.
	template <typename Merge>
	void _scan_index(const std::vector<StampBucket> &index, ChunkCoord lo, ChunkCoord hi, Merge merge) const;
	std::unordered_map<uint64_t, MacroStamp> stamps;
	std::vector<StampBucket> stamp_index; ///< damage stamps only, at most four cells each
	std::vector<StampBucket> outline_index; ///< presentation-only outlines of the lower tiers
	size_t index_entries = 0;
	size_t damage_stamps = 0;
	double widest_reach = 0.0; ///< Largest outline half diagonal, for region queries.
};

template <typename Visitor>
void MemoryDeltaStore::for_each_stamp_near(double p_wx, double p_wz, double p_spacing, Visitor visit) const {
	const double reach = widest_reach;
	if (stamps.empty() || reach == 0.0) {
		return;
	}
	const double half = p_spacing * 0.5;
	const ChunkCoord lo{int64_t(std::floor((p_wx - half - reach) / SIDE)),
			int64_t(std::floor((p_wz - half - reach) / SIDE))};
	const ChunkCoord hi{int64_t(std::floor((p_wx + half + reach) / SIDE)),
			int64_t(std::floor((p_wz + half + reach) / SIDE))};
	const auto merge = [&](const std::vector<uint64_t> &ids) {
		for (uint64_t id : ids) {
			const MacroStamp &stamp = stamps.at(id);
			const double dx = std::max(0.0, std::abs(stamp.x() - p_wx) - half);
			const double dz = std::max(0.0, std::abs(stamp.z() - p_wz) - half);
			// Stamps outside this texel's reach can still share a coarse cell.
			if (const double radius = stamp.outline_radius(); dx * dx + dz * dz <= radius * radius) {
				visit(stamp);
			}
		}
	};
	// Damage stamps and plain outlines never share an id, so both indexes are scanned.
	_scan_index(stamp_index, lo, hi, merge);
	_scan_index(outline_index, lo, hi, merge);
}

template <typename Merge>
void MemoryDeltaStore::_scan_index(const std::vector<StampBucket> &index, ChunkCoord lo, ChunkCoord hi,
		Merge merge) const {
	int64_t size = 1;
	for (const auto &level : index) {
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
}

} // namespace gigant

#endif
