#include "gigant_world_delta.h"

#include "gigant_city_layout.h"

#include <algorithm>
#include <cmath>

namespace gigant {

const ContactOutline::Vertices &ContactOutline::normalized(ContactKind p_kind) {
	// Both outlines wind counterclockwise. The shoe points towards local -Z;
	// the broader rear of the seat is also at -Z, with the legs towards +Z.
	static constexpr Vertices left{{
			{-0.29, -0.50}, {0.22, -0.50}, {0.38, -0.455}, {0.47, -0.38}, {0.50, -0.26}, {0.47, -0.08},
			{0.35, 0.38}, {0.28, 0.47}, {0.16, 0.50}, {-0.17, 0.50}, {-0.28, 0.47}, {-0.34, 0.37},
			{-0.50, -0.23}, {-0.44, -0.42},
	}};
	static constexpr Vertices right = [] {
		Vertices mirrored{};
		for (size_t i = 0; i < left.size(); ++i) {
			const Point source = left[left.size() - 1 - i];
			mirrored[i] = {-source.x, source.z};
		}
		return mirrored;
	}();
	static constexpr Vertices seat{{
			{-0.16, -0.50}, {0.16, -0.50}, {0.34, -0.45}, {0.46, -0.34}, {0.50, -0.18}, {0.47, 0.06},
			{0.34, 0.34}, {0.14, 0.50}, {-0.14, 0.50}, {-0.34, 0.34}, {-0.47, 0.06}, {-0.50, -0.18},
			{-0.46, -0.34}, {-0.34, -0.45},
	}};
	return p_kind == SIT_DOWN ? seat : (p_kind == RIGHT_FOOT ? right : left);
}

ContactOutline::ContactOutline(ContactKind p_kind, double p_width, double p_length, double p_cos, double p_sin) {
	const Vertices &corners = normalized(p_kind);
	for (size_t i = 0; i < corners.size(); ++i) {
		const Point &corner = corners[i];
		const double x = corner.x * p_width;
		const double z = corner.z * p_length;
		const Point p{x * p_cos + z * p_sin, z * p_cos - x * p_sin};
		vertices[i] = p;
		left = std::min(left, p.x);
		right = std::max(right, p.x);
		top = std::min(top, p.z);
		bottom = std::max(bottom, p.z);
	}
}

bool ContactOutline::intersects_box(Point center, double hw, double hd, double yaw) const {
	if (yaw != 0.0) {
		const double c = std::cos(yaw);
		const double s = std::sin(yaw);
		const auto unrotate = [=](Point p) { return Point{p.x * c - p.z * s, p.z * c + p.x * s}; };
		ContactOutline local = *this;
		local.left = local.right = local.top = local.bottom = 0.0;
		for (Point &point : local.vertices) {
			point = unrotate(point);
			local.left = std::min(local.left, point.x);
			local.right = std::max(local.right, point.x);
			local.top = std::min(local.top, point.z);
			local.bottom = std::max(local.bottom, point.z);
		}
		return local.intersects_box(unrotate(center), hw, hd);
	}
	if (center.x + hw < left || center.x - hw > right ||
			center.z + hd < top || center.z - hd > bottom) {
		return false;
	}
	for (size_t i = 0; i < vertices.size(); ++i) {
		const Point a = vertices[i];
		const Point b = vertices[(i + 1) % vertices.size()];
		const Point inward{a.z - b.z, b.x - a.x};
		const double offset = (center.x - a.x) * inward.x + (center.z - a.z) * inward.z;
		if (offset + hw * std::abs(inward.x) + hd * std::abs(inward.z) < 0.0) {
			return false;
		}
	}
	return true;
}

double ContactOutline::square_coverage(Point center, double size) const {
	const double half = size * 0.5;
	if (center.x + half < left || center.x - half > right || center.z + half < top || center.z - half > bottom) {
		return 0.0;
	}
	bool square_inside = true;
	for (size_t i = 0; i < vertices.size(); ++i) {
		const Point a = vertices[i];
		const Point b = vertices[(i + 1) % vertices.size()];
		const Point inward{a.z - b.z, b.x - a.x};
		const double offset = (center.x - a.x) * inward.x + (center.z - a.z) * inward.z;
		const double reach = half * (std::abs(inward.x) + std::abs(inward.z));
		if (offset + reach < 0.0) {
			return 0.0;
		}
		square_inside &= offset >= reach;
	}
	if (square_inside) {
		return 1.0;
	}
	// Clip the convex outline against the four texel edges. A partial square
	// retains its actual covered area even when its centre misses the footprint.
	std::array<Point, Vertices{}.size() + 4> clipped, scratch;
	std::copy(vertices.begin(), vertices.end(), clipped.begin());
	size_t count = vertices.size();
	const auto clip = [&](auto signed_distance) {
		if (count == 0) {
			return;
		}
		size_t written = 0;
		Point prev = clipped[count - 1];
		double prev_d = signed_distance(prev);
		for (size_t i = 0; i < count; ++i) {
			const Point p = clipped[i];
			const double d = signed_distance(p);
			if ((d < 0.0 && prev_d > 0.0) || (d > 0.0 && prev_d < 0.0)) {
				const double t = prev_d / (prev_d - d);
				scratch[written++] = {prev.x + t * (p.x - prev.x), prev.z + t * (p.z - prev.z)};
			}
			if (d >= 0.0) {
				scratch[written++] = p;
			}
			prev = p;
			prev_d = d;
		}
		std::copy_n(scratch.begin(), written, clipped.begin());
		count = written;
	};
	clip([&](Point p) { return half + p.x - center.x; });
	clip([&](Point p) { return half - p.x + center.x; });
	clip([&](Point p) { return half + p.z - center.z; });
	clip([&](Point p) { return half - p.z + center.z; });
	double twice_area = 0.0;
	for (size_t i = 0; i < count; ++i) {
		const Point a = clipped[i];
		const Point b = clipped[(i + 1) % count];
		twice_area += (a.x - center.x) * (b.z - center.z) - (b.x - center.x) * (a.z - center.z);
	}
	return std::clamp(twice_area * 0.5 / (size * size), 0.0, 1.0);
}

double MacroStamp::index_radius() const {
	// Preserve the original narrow raised terrain rim and the building query margin.
	return std::max(outline_radius(), std::max(width, length) * 0.60) + CityLayout::MAX_BUILDING_REACH;
}

double contact_depth(double p_height, bool p_sitting) {
	const double scale = p_height / 50.0;
	const double effective = scale <= DEPTH_LINEAR_SCALE ? scale : std::sqrt(DEPTH_LINEAR_SCALE * scale);
	return (p_sitting ? 2.4 : 1.55) * effective;
}

int32_t MacroStamp::height_cm(double wx, double wz) const {
	return MemoryDeltaStore::height_profile_cm(wx - x(), wz - z(), width * 0.60,
			length * 0.60, cos_yaw, sin_yaw, contact_depth(height, kind == SIT_DOWN));
}

int32_t MemoryDeltaStore::height_profile_cm(double dx, double dz, double a, double b,
		double c, double s, double depth) {
	const double u = (dx * c - dz * s) / a;
	const double v = (dx * s + dz * c) / b;
	const double r2 = u * u + v * v;
	if (r2 >= 1.0) {
		return 0;
	}
	const double profile = r2 < 0.81 ? -(1.0 - r2 / 0.81) * (1.0 - r2 / 0.81) :
			0.06 * (r2 - 0.81) * (1.0 - r2) / (0.095 * 0.095);
	return int32_t(std::lround(profile * depth * 100.0));
}

int32_t MemoryDeltaStore::combine_height(int32_t a, int32_t b) {
	return a < 0 || b < 0 ? std::min(a, b) : std::max(a, b);
}

bool MemoryDeltaStore::commit_footprint(const MacroStamp &stamp) {
	if (!stamps.emplace(stamp.id, stamp).second) {
		return false;
	}
	const double radius = stamp.index_radius();
	widest_reach = std::max(widest_reach, radius);
	std::vector<StampBucket> &index = stamp.damage ? stamp_index : outline_index;
	if (stamp.damage) {
		++damage_stamps;
	}
	const ChunkCoord lo{int64_t(std::floor((stamp.x() - radius) / SIDE)),
			int64_t(std::floor((stamp.z() - radius) / SIDE))};
	const ChunkCoord hi{int64_t(std::floor((stamp.x() + radius) / SIDE)),
			int64_t(std::floor((stamp.z() + radius) / SIDE))};
	// The cell width holds the whole outline, so each stamp lands in at most four cells.
	const int64_t span = std::max(hi.x - lo.x, hi.z - lo.z) + 1;
	int64_t size = 1;
	size_t level = 0;
	while (size < span) {
		size *= 2;
		++level;
	}
	if (level >= index.size()) {
		index.resize(level + 1);
	}
	for (int64_t z = coarse_cell(lo.z, size); z <= coarse_cell(hi.z, size); ++z) {
		for (int64_t x = coarse_cell(lo.x, size); x <= coarse_cell(hi.x, size); ++x) {
			index[level][{x, z}].push_back(stamp.id);
			// The published count describes damage stamps only.
			if (stamp.damage) {
				++index_entries;
			}
		}
	}
	if (stamp.damage && sink) {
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

const MacroStamp *MemoryDeltaStore::footprint(uint64_t p_id) const {
	const auto it = stamps.find(p_id);
	return it == stamps.end() ? nullptr : &it->second;
}

std::vector<const MacroStamp *> MemoryDeltaStore::footprints_in_region(double p_wx, double p_wz,
		double p_radius) const {
	std::vector<const MacroStamp *> result;
	if (stamps.empty()) {
		return result;
	}
	const double reach = widest_reach;
	const ChunkCoord lo{int64_t(std::floor((p_wx - p_radius - reach) / SIDE)),
			int64_t(std::floor((p_wz - p_radius - reach) / SIDE))};
	const ChunkCoord hi{int64_t(std::floor((p_wx + p_radius + reach) / SIDE)),
			int64_t(std::floor((p_wz + p_radius + reach) / SIDE))};
	// A stamp that spans several coarse cells is reached through each of them.
	std::unordered_set<uint64_t> seen;
	const auto merge = [&](const std::vector<uint64_t> &ids) {
		for (uint64_t id : ids) {
			if (!seen.insert(id).second) {
				continue;
			}
			const MacroStamp &stamp = stamps.at(id);
			const double dx = std::max(0.0, std::abs(stamp.x() - p_wx) - stamp.index_radius());
			const double dz = std::max(0.0, std::abs(stamp.z() - p_wz) - stamp.index_radius());
			if (dx * dx + dz * dz <= p_radius * p_radius) {
				result.push_back(&stamp);
			}
		}
	};
	_scan_index(stamp_index, lo, hi, merge);
	_scan_index(outline_index, lo, hi, merge);
	return result;
}

float MemoryDeltaStore::footprint_coverage(double p_wx, double p_wz, double p_spacing) const {
	double coverage = 0.0;
	for_each_stamp_near(p_wx, p_wz, p_spacing, [&](const MacroStamp &stamp) {
		if (coverage < 1.0) {
			coverage = std::max(coverage, stamp.outline().square_coverage(
					{p_wx - stamp.x(), p_wz - stamp.z()}, p_spacing));
		}
	});
	return float(coverage);
}

bool MemoryDeltaStore::footprint_overlaps(double p_wx, double p_wz, double p_half_x, double p_half_z,
		double p_yaw) const {
	bool overlaps = false;
	for_each_stamp_near(p_wx, p_wz, 2.0 * std::hypot(p_half_x, p_half_z), [&](const MacroStamp &stamp) {
		if (!overlaps) {
			overlaps = stamp.outline().intersects_box({p_wx - stamp.x(), p_wz - stamp.z()}, p_half_x, p_half_z, p_yaw);
		}
	});
	return overlaps;
}

const MemoryDeltaStore::ChunkDelta *MemoryDeltaStore::find(ChunkCoord key) const {
	const auto it = chunks.find(key);
	return it == chunks.end() ? nullptr : &it->second;
}

bool MemoryDeltaStore::is_destroyed(ChunkCoord key, uint64_t id) const {
	const auto *chunk = find(key);
	return chunk && chunk->destroyed.count(id);
}

int32_t MemoryDeltaStore::height_cm(int64_t wx, int64_t wz) const {
	const auto local_x = int((wx % SIDE + SIDE) % SIDE);
	const auto local_z = int((wz % SIDE + SIDE) % SIDE);
	const ChunkCoord key{(wx - local_x) / SIDE, (wz - local_z) / SIDE};
	const auto *chunk = find(key);
	int32_t result = chunk && chunk->heights ? (*chunk->heights)[local_z * SIDE + local_x] : 0;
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
