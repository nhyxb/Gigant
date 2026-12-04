#include "gigant_world_core.h"

#include "gigant_giant.h"

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/variant/packed_int64_array.hpp>

#include <algorithm>
#include <cmath>

using namespace gigant;
using namespace godot;

namespace {

constexpr int64_t SIDE = MemoryDeltaStore::SIDE;
// The largest ADR-16 lot is 56 m wide; its building half extents are < 23 m.
constexpr double MAX_BUILDING_HALF = 23.0;

template <typename Visitor>
void visit_chunks(WorldPoint center, const ContactOutline &bounds, double padding, Visitor visit) {
	const auto chunk = [](double meters) { return int64_t(std::floor(meters / SIDE)); };
	for (int64_t z = chunk(center.z + bounds.top - padding); z <= chunk(center.z + bounds.bottom + padding); ++z) {
		for (int64_t x = chunk(center.x + bounds.left - padding); x <= chunk(center.x + bounds.right + padding); ++x) {
			visit(ChunkCoord{x, z});
		}
	}
}

WorldPoint world_point(int64_t cx, int64_t cz, const Vector3 &offset) {
	return {double(cx) * SIDE + offset.x, offset.y, double(cz) * SIDE + offset.z};
}

Dictionary point_data(WorldPoint point) {
	const int64_t cx = int64_t(std::floor(point.x / SIDE));
	const int64_t cz = int64_t(std::floor(point.z / SIDE));
	Dictionary data;
	data["chunk_x"] = cx;
	data["chunk_z"] = cz;
	data["offset"] = Vector3(point.x - double(cx) * SIDE, point.y, point.z - double(cz) * SIDE);
	return data;
}

ContactEvent make_event(ContactKind kind, const GigantGiantSimulation::SizeProfile &profile,
		WorldPoint center, double yaw) {
	const bool sitting = kind == SIT_DOWN;
	return {0, kind, center, yaw, profile.height, sitting ? profile.seat_length() : profile.foot_length,
			sitting ? profile.seat_width() : profile.foot_width, profile.shock};
}

MacroStamp encode_stamp(const ContactEvent &event) {
	constexpr int64_t side_cm = SIDE * 100;
	const auto coordinate = [](double world_m) {
		const int64_t cm = std::llround(world_m * 100.0);
		const int64_t offset = (cm % side_cm + side_cm) % side_cm;
		return std::pair{(cm - offset) / side_cm, uint16_t(offset)};
	};
	const auto [cx, x] = coordinate(event.center.x);
	const auto [cz, z] = coordinate(event.center.z);
	constexpr double turn = 6.2831853071795864769;
	const auto bearing = uint16_t(std::llround(std::remainder(event.yaw, turn) * (65536.0 / turn)));
	const double yaw = bearing * (turn / 65536.0);
	return {event.id, {cx, cz}, x, z, bearing, uint8_t(event.kind), event.height >= 800.0, event.height,
		event.width, event.length, event.shock_radius, std::cos(yaw), std::sin(yaw)};
}

bool building_overlaps(const ContactOutline &shape, WorldPoint center,
		const GigantCityGenerator::Building &building) {
	const ContactOutline::Point relative{building.x - center.x, building.z - center.z};
	if (building.heading_deg == 0.0) {
		return shape.intersects_box(relative, building.width * 0.5, building.depth * 0.5);
	}
	const double angle = building.heading_deg * (3.14159265358979323846 / 180.0);
	const double c = std::cos(angle);
	const double s = std::sin(angle);
	const auto local = [&](ContactOutline::Point p) {
		return ContactOutline::Point{p.x * c - p.z * s, p.z * c + p.x * s};
	};
	ContactOutline rotated = shape;
	rotated.left = rotated.right = rotated.top = rotated.bottom = 0.0;
	for (auto &point : rotated.vertices) {
		point = local(point);
		rotated.left = std::min(rotated.left, point.x);
		rotated.right = std::max(rotated.right, point.x);
		rotated.top = std::min(rotated.top, point.z);
		rotated.bottom = std::max(rotated.bottom, point.z);
	}
	return rotated.intersects_box(local(relative), building.width * 0.5, building.depth * 0.5);
}

} // namespace

WorldCore::Impact WorldCore::settle(const ContactEvent &event, const GigantCityGenerator &city) {
	Impact result;
	// Every contact keeps its vector outline; from 800 m it is also the damage stamp.
	const auto stamp = encode_stamp(event);
	if (stamp.damage) {
		result.macro = store.commit_footprint(stamp);
		result.macro_radius = stamp.index_radius();
		return result;
	}
	store.commit_footprint(stamp);
	std::vector<MemoryDeltaStore::ChunkChange> changes;
	const ContactOutline shape = stamp.outline();
	const double scale = event.height / 50.0;
	const double s = std::sin(event.yaw);
	const double c = std::cos(event.yaw);
	const double a = event.width * 0.60;
	const double b = event.length * 0.60;
	const double reach_x = std::hypot(a * c, b * s);
	const double reach_z = std::hypot(a * s, b * c);
	const double depth = contact_depth(event.height, event.kind == SIT_DOWN);
	GigantCityGenerator::BuildingQuery building_buckets(city);
	visit_chunks(event.center, shape, city.uses_city_layout() ? CityLayout::MAX_BUILDING_REACH : MAX_BUILDING_HALF, [&](ChunkCoord key) {
		MemoryDeltaStore::ChunkChange change;
		change.key = key;
		const auto *snapshot = store.find(key);
		const double block_x = double(key.x) * SIDE - event.center.x;
		const double block_z = double(key.z) * SIDE - event.center.z;
		const int lo_x = std::max(0, int(std::ceil(-reach_x - block_x)));
		const int hi_x = std::min(int(SIDE) - 1, int(std::floor(reach_x - block_x)));
		const int lo_z = std::max(0, int(std::ceil(-reach_z - block_z)));
		const int hi_z = std::min(int(SIDE) - 1, int(std::floor(reach_z - block_z)));
		CraterStamp stamp{key, int(SIDE), int(SIDE), 0, 0};
		for (int z = lo_z; z <= hi_z; ++z) {
			for (int x = lo_x; x <= hi_x; ++x) {
				const double dx = block_x + x;
				const double dz = block_z + z;
				const int16_t cm = MemoryDeltaStore::height_profile_cm(dx, dz, a, b, c, s, depth);
				if (cm == 0) {
					continue;
				}
				const uint16_t index = z * SIDE + x;
				const int16_t previous = snapshot && snapshot->heights ? (*snapshot->heights)[index] : 0;
				const int16_t next = MemoryDeltaStore::combine_height(cm, previous);
				if (next != previous) {
					change.heights.emplace_back(index, next);
					stamp.min_x = std::min(stamp.min_x, x);
					stamp.min_z = std::min(stamp.min_z, z);
					stamp.max_x = std::max(stamp.max_x, x);
					stamp.max_z = std::max(stamp.max_z, z);
				}
			}
		}
		if (!change.heights.empty()) {
			result.changed_terrain.push_back(stamp);
		}

		for (const auto &building : building_buckets.buildings_at(key)) {
			if (!building_overlaps(shape, event.center, building) || building_destroyed(key, building)) {
				continue;
			}
			const double power = 138.0 * scale;
			if (scale == 1.0 && building.category == GigantCityGenerator::CAT_CBD) {
				result.blocked.push_back(building.id);
				continue;
			}
			if (power < double(building.durability)) {
				continue;
			}
			change.destroyed.push_back(building.id);
			result.destroyed.push_back({key, building.id, {building.x, building.base_y, building.z},
					building.width * building.depth * building.height, true});
		}
		if (!change.heights.empty() || !change.destroyed.empty()) {
			changes.push_back(std::move(change));
		}
	});
	store.commit(changes);
	return result;
}

bool WorldCore::building_destroyed(ChunkCoord key, const GigantCityGenerator::Building &building) const {
	if (store.is_destroyed(key, building.id)) {
		return true;
	}
	for (const auto *stamp : store.macro_candidates(key)) {
		if (138.0 * (stamp->height / 50.0) >= building.durability &&
				building_overlaps(stamp->outline(), {stamp->x(), 0.0, stamp->z()}, building)) {
			return true;
		}
	}
	return false;
}

bool WorldCore::human_hit(const ContactEvent &event, WorldPoint feet, double radius) {
	if (feet.y > event.center.y + 0.30 || feet.y < event.center.y - 1.8) {
		return false;
	}
	const ContactOutline contact(event.width, event.length, std::cos(event.yaw), std::sin(event.yaw));
	const auto &shape = contact.vertices;
	const ContactOutline::Point p{feet.x - event.center.x, feet.z - event.center.z};
	bool inside = true;
	for (size_t i = 0; i < shape.size(); ++i) {
		const ContactOutline::Point a = shape[i];
		const ContactOutline::Point b = shape[(i + 1) % shape.size()];
		const double x = b.x - a.x;
		const double z = b.z - a.z;
		const double px = p.x - a.x;
		const double pz = p.z - a.z;
		inside &= x * pz - z * px >= 0.0;
		const double t = std::clamp((px * x + pz * z) / (x * x + z * z), 0.0, 1.0);
		if (std::hypot(px - x * t, pz - z * t) <= radius) {
			return true;
		}
	}
	return inside;
}

bool GigantWorldCore::setup(const Ref<GigantCityGenerator> &p_city, const Ref<GigantTerrainHeight> &p_height, int64_t p_seed) {
	if (city.is_valid() || p_city.is_null() || p_height.is_null() || !p_city->uses_world(p_height, p_seed)) {
		return false;
	}
	city = p_city;
	core.set_metadata({p_seed, GigantTerrainHeight::TERRAIN_HEIGHT_VERSION,
			GigantCityGenerator::CITY_ALGORITHM_VERSION, GigantCityGenerator::BUILDING_ID_VERSION});
	return true;
}

bool GigantWorldCore::submit_contact(int64_t p_kind, int64_t p_token, int64_t p_tier,
		int64_t p_cx, int64_t p_cz, const Vector3 &p_offset, double p_yaw) {
	if (city.is_null() || p_kind < LEFT_FOOT || p_kind > SIT_DOWN || p_token <= tokens[p_kind] ||
			!GigantGiantSimulation::valid_tier(p_tier) || !p_offset.is_finite() || !std::isfinite(p_yaw)) {
		return false;
	}
	tokens[p_kind] = p_token;
	auto event = make_event(ContactKind(p_kind), GigantGiantSimulation::profile_for(p_tier),
			world_point(p_cx, p_cz, p_offset), p_yaw);
	event.id = ++event_count;
	const auto result = core.settle(event, *city.ptr());
	destroyed_count += result.destroyed.size();
	blocked_count += result.blocked.size();
	blocked_last = !result.blocked.empty();

	sound.enqueue({event.kind == SIT_DOWN ? SoundDelay::SEAT : SoundDelay::FOOTSTEP, event.center,
			event.height / 50.0, 0, event.id});
	struct Collapse {
		WorldPoint offset;
		double weight = 0;
		int count = 0;
	};
	Collapse collapse[2];
	Array ruins;
	for (const auto &building : result.destroyed) {
		auto &group = collapse[building.direct ? 0 : 1];
		group.offset.x += (building.position.x - event.center.x) * building.weight;
		group.offset.y += (building.position.y - event.center.y) * building.weight;
		group.offset.z += (building.position.z - event.center.z) * building.weight;
		group.weight += building.weight;
		++group.count;
		Dictionary slot = point_data(building.position);
		slot["building_id"] = int64_t(building.id);
		slot["direct"] = building.direct;
		ruins.append(slot);
	}
	for (int i = 0; i < 2; ++i) {
		const auto &group = collapse[i];
		if (group.count == 0) {
			continue;
		}
		const WorldPoint source{event.center.x + group.offset.x / group.weight,
				event.center.y + group.offset.y / group.weight, event.center.z + group.offset.z / group.weight};
		sound.enqueue({i == 0 ? SoundDelay::COLLAPSE_DIRECT : SoundDelay::COLLAPSE_INDIRECT,
				source, group.weight, group.count, event.id});
	}
	Array terrain;
	for (const auto &stamp : result.changed_terrain) {
		Dictionary coord;
		coord["chunk_x"] = stamp.chunk.x;
		coord["chunk_z"] = stamp.chunk.z;
		coord["min"] = Vector2i(stamp.min_x, stamp.min_z);
		coord["max"] = Vector2i(stamp.max_x, stamp.max_z);
		terrain.append(coord);
	}
	PackedInt64Array blocked;
	for (uint64_t id : result.blocked) {
		blocked.append(int64_t(id));
	}
	Dictionary impact = point_data(event.center);
	impact["id"] = int64_t(event.id);
	impact["kind"] = p_kind;
	impact["yaw"] = event.yaw;
	impact["terrain_chunks"] = terrain;
	impact["macro_radius_m"] = result.macro_radius;
	impact["ruins"] = ruins;
	impact["blocked"] = blocked;
	impact["shock_radius_m"] = event.shock_radius;
	impact["height_m"] = event.height;
	impact["footprint_length_m"] = event.length;
	impact["footprint_width_m"] = event.width;
	impact["side"] = p_kind;
	impact["shock_strength"] = listening ? event.height / 50.0 *
			std::max(0.0, 1.0 - std::hypot(listener.x - event.center.x, listener.z - event.center.z) / event.shock_radius) : 0.0;
	impacts.append(impact);
	return true;
}

bool GigantWorldCore::contact_hits_human(int64_t p_kind, int64_t p_tier, const Transform3D &p_contact,
		const Vector3 &p_feet, double p_radius) const {
	if (p_kind < LEFT_FOOT || p_kind > SIT_DOWN || !GigantGiantSimulation::valid_tier(p_tier)) {
		return false;
	}
	const Vector3 forward = p_contact.basis.get_column(2);
	const Vector3 center = p_contact.origin;
	const auto event = make_event(ContactKind(p_kind), GigantGiantSimulation::profile_for(p_tier),
			{center.x, center.y, center.z}, std::atan2(forward.x, forward.z));
	WorldPoint feet{p_feet.x, p_feet.y, p_feet.z};
	// The S0 solved plane can tilt on inclines.
	feet.y = center.y + p_contact.basis.get_column(1).dot(p_feet - center);
	return gigant::WorldCore::human_hit(event, feet, p_radius);
}

bool GigantWorldCore::is_destroyed(int64_t p_cx, int64_t p_cz, int64_t p_id) const {
	const ChunkCoord key{p_cx, p_cz};
	if (core.store.is_destroyed(key, uint64_t(p_id))) {
		return true;
	}
	if (city.is_null() || core.store.macro_candidates(key).empty()) {
		return false;
	}
	GigantCityGenerator::BuildingQuery query(*city.ptr());
	for (const auto &building : query.buildings_at(key)) {
		if (building.id == uint64_t(p_id)) {
			return core.building_destroyed(key, building);
		}
	}
	return false;
}

std::vector<uint64_t> GigantWorldCore::destroyed_ids(ChunkCoord p_key) const {
	std::vector<uint64_t> ids;
	if (const auto *chunk = core.store.find(p_key)) {
		ids.assign(chunk->destroyed.begin(), chunk->destroyed.end());
	}
	if (city.is_valid() && !core.store.macro_candidates(p_key).empty()) {
		GigantCityGenerator::BuildingQuery query(*city.ptr());
		for (const auto &building : query.buildings_at(p_key)) {
			if (core.building_destroyed(p_key, building)) {
				ids.push_back(building.id);
			}
		}
	}
	std::sort(ids.begin(), ids.end());
	ids.erase(std::unique(ids.begin(), ids.end()), ids.end());
	return ids;
}

Dictionary GigantWorldCore::get_chunk_delta(int64_t p_cx, int64_t p_cz) const {
	Dictionary out;
	const ChunkCoord key{p_cx, p_cz};
	const auto *chunk = core.store.find(key);
	const auto stamps = core.store.macro_candidates(key);
	if (chunk || !stamps.empty()) {
		PackedInt64Array ids;
		for (uint64_t id : destroyed_ids(key)) {
			ids.append(int64_t(id));
		}
		bool has_crater = chunk && chunk->heights;
		for (const auto *stamp : stamps) {
			if (has_crater) {
				break;
			}
			const double wx = double(key.x) * SIDE;
			const double wz = double(key.z) * SIDE;
			const double reach = std::max(stamp->width, stamp->length) * 0.60;
			if (stamp->x() + reach < wx || stamp->x() - reach >= wx + SIDE ||
					stamp->z() + reach < wz || stamp->z() - reach >= wz + SIDE) {
				continue;
			}
			for (int z = 0; !has_crater && z < SIDE; ++z) {
				for (int x = 0; x < SIDE; ++x) {
					if (stamp->height_cm(wx + x, wz + z) != 0) {
						has_crater = true;
						break;
					}
				}
			}
		}
		out["destroyed"] = ids;
		out["has_crater"] = has_crater;
	}
	return out;
}

Dictionary GigantWorldCore::get_footprint(int64_t p_id) const {
	Dictionary out;
	const auto *stamp = core.store.footprint(uint64_t(p_id));
	if (stamp == nullptr) {
		return out;
	}
	out["chunk_x"] = stamp->chunk.x;
	out["chunk_z"] = stamp->chunk.z;
	out["offset_x_cm"] = stamp->offset_x_cm;
	out["offset_z_cm"] = stamp->offset_z_cm;
	out["yaw"] = stamp->yaw();
	out["length_m"] = stamp->length;
	out["width_m"] = stamp->width;
	out["side"] = int64_t(stamp->kind);
	out["height_m"] = stamp->height;
	out["damage"] = stamp->damage;
	out["shock_radius_m"] = stamp->shock;
	return out;
}

std::pair<int32_t, double> GigantWorldCore::block_survivors(int64_t p_bx, int64_t p_bz) const {
	if (city.is_null()) {
		return {-1, 0.0};
	}
	bool dirty = false;
	for (int z = 0; z < 2; ++z) {
		for (int x = 0; x < 2; ++x) {
			const ChunkCoord key{2 * p_bx + x, 2 * p_bz + z};
			const auto *chunk = core.store.find(key);
			dirty |= (chunk && !chunk->destroyed.empty()) || !core.store.macro_candidates(key).empty();
		}
	}
	if (!dirty) {
		return {-1, 0.0};
	}
	int32_t survivors = 0;
	double tallest = 0;
	GigantCityGenerator::BuildingQuery building_buckets(*city.ptr());
	for (int z = 0; z < 2; ++z) {
		for (int x = 0; x < 2; ++x) {
			const ChunkCoord key{2 * p_bx + x, 2 * p_bz + z};
			for (const auto &building : building_buckets.buildings_at(key)) {
				if (!core.building_destroyed(key, building)) {
					++survivors;
					tallest = std::max(tallest, building.height);
				}
			}
		}
	}
	return {survivors, tallest};
}

void GigantWorldCore::set_listener(int64_t p_cx, int64_t p_cz, const Vector3 &p_offset) {
	if (p_offset.is_finite()) {
		listener = world_point(p_cx, p_cz, p_offset);
		listening = true;
		sound.set_listener(listener);
	}
}

void GigantWorldCore::reset_listener() {
	listening = false;
	sound.reset_listener();
}

Array GigantWorldCore::advance_sound(double p_seconds) {
	Array ready;
	if (std::isfinite(p_seconds) && p_seconds >= 0) {
		for (const auto &trigger : sound.advance(p_seconds)) {
			Dictionary item = point_data(trigger.source);
			item["kind"] = int64_t(trigger.kind);
			item["contact_id"] = int64_t(trigger.contact_id);
			item["delay_s"] = trigger.delay;
			item["weight"] = trigger.weight;
			item["buildings"] = trigger.buildings;
			ready.append(item);
		}
	}
	return ready;
}

Array GigantWorldCore::drain_impacts() {
	Array result = impacts;
	impacts = Array();
	return result;
}

Dictionary GigantWorldCore::get_stats() const {
	Dictionary out;
	out["events"] = int64_t(event_count);
	out["dirty_chunks"] = int64_t(core.store.size());
	out["macro_stamps"] = int64_t(core.store.macro_count());
	out["macro_index_entries"] = int64_t(core.store.macro_index_entries());
	out["footprints"] = int64_t(core.store.footprint_count());
	out["destroyed"] = int64_t(destroyed_count);
	out["blocked"] = int64_t(blocked_count);
	out["sound_pending"] = int64_t(sound.pending());
	out["sound_range_drops"] = int64_t(sound.dropped_range());
	out["sound_capacity_drops"] = int64_t(sound.dropped_capacity());
	return out;
}

void GigantWorldCore::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "city", "height", "seed"), &GigantWorldCore::setup);
	ClassDB::bind_method(D_METHOD("submit_contact", "kind", "token", "tier", "cx", "cz", "offset", "yaw"), &GigantWorldCore::submit_contact);
	ClassDB::bind_method(D_METHOD("contact_hits_human", "kind", "tier", "contact", "feet", "radius"), &GigantWorldCore::contact_hits_human);
	ClassDB::bind_method(D_METHOD("is_destroyed", "cx", "cz", "id"), &GigantWorldCore::is_destroyed);
	ClassDB::bind_method(D_METHOD("get_footprint", "id"), &GigantWorldCore::get_footprint);
	ClassDB::bind_method(D_METHOD("get_chunk_delta", "cx", "cz"), &GigantWorldCore::get_chunk_delta);
	ClassDB::bind_method(D_METHOD("height_delta", "wx", "wz"), &GigantWorldCore::height_delta);
	ClassDB::bind_method(D_METHOD("get_stats"), &GigantWorldCore::get_stats);
	ClassDB::bind_method(D_METHOD("set_listener", "cx", "cz", "offset"), &GigantWorldCore::set_listener);
	ClassDB::bind_method(D_METHOD("reset_listener"), &GigantWorldCore::reset_listener);
	ClassDB::bind_method(D_METHOD("advance_sound", "seconds"), &GigantWorldCore::advance_sound);
	ClassDB::bind_method(D_METHOD("drain_impacts"), &GigantWorldCore::drain_impacts);
}
