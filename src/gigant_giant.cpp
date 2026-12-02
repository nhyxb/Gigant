#include "gigant_giant.h"

#include "gigant_grid.h"

#include <godot_cpp/core/class_db.hpp>

#include <algorithm>
#include <cmath>

using namespace godot;

namespace {

constexpr double S2_STEP_SECONDS = 0.25;
constexpr double MAX_GRADE = 0.40;
constexpr double MAX_LOCAL_RISE_HEIGHT_RATIO = 0.12;
constexpr double TURN_RATE = 1.25; // rad/s
constexpr double HALF_TURN = 3.14159265358979323846;
constexpr double SIT_SECONDS = 0.9;
constexpr double RISE_SECONDS = 0.75;
// Last peak-height samples before the right and left soles descend in gba's 50 m clip.
constexpr double APEX_PHASES[] = {0.40598744153976, 0.89940458536148};
constexpr double REFERENCE_HALF_STEP_SECONDS = 1.0;
constexpr double BASE_APEX_HOLD_SECONDS = 0.26;
constexpr double APEX_TIMING_SHARE = 0.80;

Vector2 heading(double p_yaw) {
	return Vector2(std::sin(p_yaw), std::cos(p_yaw));
}

double yaw_of(const Vector2 &p_direction) {
	return std::atan2(p_direction.x, p_direction.y);
}

} // namespace

const GigantGiantSimulation::SizeProfile GigantGiantSimulation::profiles[] = {
	{50, 7.2, 2.9, 8, 8, 47, 75, 512, 1200, 1750, 22},
	{100, 14.3, 5.8, 16, 14, 94, 78, 768, 2400, 3500, 48},
	{200, 28.5, 11.5, 32, 24, 188, 82, 1024, 4800, 7000, 100},
};

bool GigantGiantSimulation::valid_tier(int64_t p_tier) {
	// 50 m * 2^6 is the upper supported workload in ADR-20.
	return p_tier >= 0 && p_tier <= MAX_TIER;
}

GigantGiantSimulation::SizeProfile GigantGiantSimulation::profile_for(int64_t p_tier) {
	const int64_t last = int64_t(std::size(profiles)) - 1;
	if (p_tier <= last) {
		return profiles[p_tier];
	}
	const int up = int(p_tier - last);
	const double factor = std::ldexp(1.0, up);
	SizeProfile p = profiles[last];
	p.height *= factor;
	p.foot_length *= factor;
	p.foot_width *= factor;
	p.stride *= factor;
	for (int i = 0; i < up; ++i) {
		p.speed *= 1.5;
	}
	p.camera_y *= factor;
	p.fov = std::min(90.0, p.fov + 2.0 * up);
	p.s0 *= factor;
	p.s1 *= factor;
	p.roam *= factor;
	p.shock *= factor;
	return p;
}

Vector3 GigantGiantSimulation::Position::offset() const {
	return Vector3(x, y, z);
}

GigantGiantSimulation::Position GigantGiantSimulation::position_from(
		int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) {
	Position position{p_chunk_x, p_chunk_z, p_offset.x, p_offset.y, p_offset.z};
	gigant::grid::normalize(position.chunk_x, position.chunk_z, position.x, position.z);
	return position;
}

Vector2 GigantGiantSimulation::difference(const Position &p_to, const Position &p_from) {
	return Vector2(double(p_to.chunk_x - p_from.chunk_x) * gigant::grid::CHUNK_SIZE + (p_to.x - p_from.x),
			double(p_to.chunk_z - p_from.chunk_z) * gigant::grid::CHUNK_SIZE + (p_to.z - p_from.z));
}

double GigantGiantSimulation::world_x(const Position &p_position) {
	return double(p_position.chunk_x) * gigant::grid::CHUNK_SIZE + p_position.x;
}

double GigantGiantSimulation::world_z(const Position &p_position) {
	return double(p_position.chunk_z) * gigant::grid::CHUNK_SIZE + p_position.z;
}

Dictionary GigantGiantSimulation::position_data(const Position &p_position) {
	Dictionary data;
	// Canonicalize again after the conversion to GDScript's single-precision offset.
	Position exported = position_from(p_position.chunk_x, p_position.chunk_z, p_position.offset());
	data["chunk_x"] = exported.chunk_x;
	data["chunk_z"] = exported.chunk_z;
	data["offset"] = exported.offset();
	return data;
}

bool GigantGiantSimulation::setup(const Ref<GigantQualityProfile> &p_quality, const Ref<GigantTerrainHeight> &p_height,
		const Ref<GigantCityGenerator> &p_city, int64_t p_seed, int64_t p_tier,
		int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) {
	if (height.is_valid() || p_quality.is_null() || !p_quality->is_loaded() ||
			p_height.is_null() || p_city.is_null() || !p_city->uses_world(p_height, p_seed) ||
			!valid_tier(p_tier) || !p_offset.is_finite()) {
		return false;
	}
	height = p_height;
	city = p_city;
	s0_limit = p_quality->get_s0_fine_render_radius_m();
	s1_limit = p_quality->get_s1_far_lod_radius_m();
	tier = target_tier = p_tier;
	giant = position_from(p_chunk_x, p_chunk_z, p_offset);
	giant.y = height->sample_world_base(world_x(giant), world_z(giant));
	random_state = uint64_t(p_seed);
	time_to_action = 8.0 + 6.0 * random_unit();
	return true;
}

double GigantGiantSimulation::random_unit() {
	// SplitMix64 with a private stream so city-generation order does not affect the AI.
	uint64_t bits = (random_state += 0x9e3779b97f4a7c15ULL);
	bits = (bits ^ (bits >> 30)) * 0xbf58476d1ce4e5b9ULL;
	bits = (bits ^ (bits >> 27)) * 0x94d049bb133111ebULL;
	return double((bits ^ (bits >> 31)) >> 11) * (1.0 / 9007199254740992.0);
}

bool GigantGiantSimulation::request_tier_step(int64_t p_direction, double p_duration) {
	if (height.is_null() || !can_attack() || (p_direction != -1 && p_direction != 1) ||
			!(p_duration >= 0.5 && p_duration <= 1.0)) {
		return false;
	}
	const int next = tier + p_direction;
	if (!valid_tier(next)) {
		return false;
	}
	target_tier = next;
	transition_duration = p_duration;
	transition_elapsed = 0.0;
	return true;
}

void GigantGiantSimulation::set_action(Action p_action) {
	action = p_action;
	if (p_action != WALKING) {
		gait_hold_remaining = 0.0;
		gait_holding = false;
	}
	if (p_action == SITTING) {
		seat_committed = false;
	}
	action_elapsed = 0.0;
}

bool GigantGiantSimulation::request_sit_toggle() {
	if (!controlled || !can_attack() || action == RISING ||
			(action == SITTING && action_elapsed < SIT_SECONDS)) {
		return false;
	}
	set_action(action == WALKING ? SITTING : RISING);
	return true;
}

bool GigantGiantSimulation::can_attack() const {
	return tier == target_tier;
}

double GigantGiantSimulation::get_roaming_radius_m() const {
	return profile_for(tier).roam;
}

GigantGiantSimulation::Simulation GigantGiantSimulation::classify() const {
	const double distance = difference(giant, player).length();
	const SizeProfile profile = profile_for(tier);
	if (distance <= std::min(profile.s0, s0_limit)) {
		return S0;
	}
	return distance <= std::min(profile.s1, s1_limit) ? S1 : S2;
}

bool GigantGiantSimulation::macro_grade_allows(
		double p_wx, double p_wz, const Vector2 &p_direction, double p_reach) const {
	const double dx = p_direction.x * p_reach;
	const double dz = p_direction.y * p_reach;
	const double from = height->sample_world_before_river(p_wx - dx, p_wz - dz);
	const double to = height->sample_world_before_river(p_wx + dx, p_wz + dz);
	return std::abs(to - from) <= MAX_GRADE * (2.0 * p_reach);
}

bool GigantGiantSimulation::traversable(const Vector2 &p_delta) const {
	const double length = p_delta.length();
	if (length <= 0.0) {
		return true;
	}
	const SizeProfile profile = profile_for(tier);
	const double reach = std::max(profile.foot_length, profile.stride);
	const int samples = int(std::ceil(length / reach));
	const Vector2 direction = p_delta / length;
	const double gx = world_x(giant);
	const double gz = world_z(giant);
	double previous = giant.y;
	for (int i = 1; i <= samples; ++i) {
		const double middle = (double(i) - 0.5) / samples;
		if (!macro_grade_allows(gx + middle * p_delta.x, gz + middle * p_delta.y, direction, reach)) {
			return false;
		}
		const double end = double(i) / samples;
		const double next = height->sample_world_base(gx + end * p_delta.x, gz + end * p_delta.y);
		if (std::abs(next - previous) > profile.height * MAX_LOCAL_RISE_HEIGHT_RATIO) {
			return false;
		}
		previous = next;
	}
	return true;
}

void GigantGiantSimulation::choose_waypoint() {
	route = NO_ROUTE;
	const double radius = get_roaming_radius_m() - 96.0;
	const Vector2 from_player = difference(giant, player);
	const Vector2 forward = heading(yaw);
	const SizeProfile profile = profile_for(tier);
	const double reach = std::max(profile.foot_length, profile.stride);
	double best = -1e9;
	const double gx = world_x(giant);
	const double gz = world_z(giant);

	auto consider = [&](const Vector2 &p_delta, Route p_route, double p_preference) {
		const double length = p_delta.length();
		if (length < 32.0 || length > 1400.0 || (from_player + p_delta).length() > radius) {
			return;
		}
		const Vector2 direction = p_delta / length;
		const Vector2 side(-direction.y, direction.x);
		if (!macro_grade_allows(gx + p_delta.x, gz + p_delta.y, side, reach) ||
				!traversable(direction * std::min(length, 96.0))) {
			return;
		}
		const double score = p_preference + 1.25 * direction.dot(forward) - length / 1200.0 + 0.4 * random_unit();
		if (score > best) {
			best = score;
			route = p_route;
			waypoint = giant;
			waypoint.x += p_delta.x;
			waypoint.z += p_delta.y;
			gigant::grid::normalize(waypoint.chunk_x, waypoint.chunk_z, waypoint.x, waypoint.z);
		}
	};

	for (const auto &hint : city->roaming_hints(world_x(player), world_z(player), radius, gx, gz)) {
		consider(Vector2(hint.x - gx, hint.z - gz), hint.corridor ? CORRIDOR : SETTLEMENT, hint.corridor ? 4.0 : 4.5);
	}
	const double phase = random_unit() * HALF_TURN;
	for (int i = 0; i < 12; ++i) {
		const double angle = phase + i * (HALF_TURN / 6.0);
		consider(heading(angle) * (64.0 + 256.0 * random_unit()), OPEN_GROUND, 1.0);
	}
}

void GigantGiantSimulation::simulate(double p_delta, bool p_attack_locked) {
	++ticks;
	moving = false;
	p_delta = consume_gait_hold(p_delta);
	if (p_delta == 0.0) {
		return;
	}
	action_elapsed += p_delta;
	const SizeProfile profile = profile_for(tier);
	const Vector2 radial = difference(giant, player);
	const double distance = radial.length();
	const double turn_margin = std::max(56.0, profile.speed * 4.0);
	if (returning ? distance <= profile.roam - 2.0 * turn_margin : distance >= profile.roam - turn_margin) {
		returning = !returning;
		route = NO_ROUTE;
		turn_time = 0.0;
	}
	if (returning && action == SITTING) {
		set_action(RISING);
		time_to_action = RISE_SECONDS;
	}

	time_to_action -= p_delta;
	if (time_to_action <= 0.0) {
		switch (action) {
			case WALKING:
				time_to_action = 8.0 + 6.0 * random_unit();
				if (!returning && !p_attack_locked && random_unit() < 0.35) {
					set_action(SITTING);
					time_to_action = SIT_SECONDS + 0.6 + 2.0 * random_unit();
				}
				break;
			case SITTING:
				set_action(RISING);
				time_to_action = RISE_SECONDS;
				break;
			case RISING:
				set_action(WALKING);
				time_to_action = 8.0 + 6.0 * random_unit();
				break;
		}
	}
	if (action != WALKING) {
		progress_contacts(0.0, p_attack_locked);
		return;
	}

	const double speed = profile.stride / REFERENCE_HALF_STEP_SECONDS * (distance > profile.roam
			? 1.0 + std::min((distance - profile.roam) / profile.roam, 1.0) : 1.0);
	const double step_length = speed * p_delta;
	Vector2 desired;
	if (returning) {
		route = RETURN_INSIDE;
		const double inward = yaw_of(-radial);
		for (double angle : {0.0, 0.45, -0.45, 0.9, -0.9, 1.35, -1.35}) {
			const Vector2 candidate = heading(inward + angle);
			if (blocked_heading.dot(candidate) <= 0.62 && traversable(candidate * std::max(step_length, 4.0))) {
				desired = candidate;
				break;
			}
		}
	} else {
		turn_time -= p_delta;
		if (turn_time <= 0.0 || (route != NO_ROUTE && (difference(waypoint, giant).length() <= 12.0 ||
				difference(waypoint, player).length() >= profile.roam - turn_margin))) {
			choose_waypoint();
			turn_time = route == NO_ROUTE ? 0.75 : 12.0;
		}
		if (route != NO_ROUTE) {
			desired = difference(waypoint, giant).normalized();
		}
	}
	if (desired == Vector2()) {
		return;
	}

	const double turn = std::remainder(yaw_of(desired) - yaw, 2.0 * HALF_TURN);
	yaw = std::remainder(yaw + std::clamp(turn, -TURN_RATE * p_delta, TURN_RATE * p_delta), 2.0 * HALF_TURN);
	// Slow through a hard turn. A final swept-edge check also handles sharp
	// center movement between frames without teleporting the giant.
	const Vector2 facing = heading(yaw);
	const double alignment = std::clamp(double(facing.dot(desired)), 0.0, 1.0);
	if (alignment <= 0.0) {
		return;
	}
	if (!advance_walk(p_delta, facing, speed * alignment, p_attack_locked, true) && !returning) {
		route = NO_ROUTE;
		turn_time = 0.25;
	}
}

void GigantGiantSimulation::simulate_controlled(double p_delta, const Vector2 &p_move) {
	++ticks;
	moving = false;
	p_delta = consume_gait_hold(p_delta);
	if (p_delta == 0.0) {
		return;
	}
	action_elapsed += p_delta;
	if (action == RISING && action_elapsed >= RISE_SECONDS) {
		set_action(WALKING);
	}
	if (action != WALKING || p_move.is_zero_approx()) {
		progress_contacts(0.0, !can_attack());
		return;
	}
	const double turn = std::remainder(yaw_of(p_move) - yaw, 2.0 * HALF_TURN);
	yaw = std::remainder(yaw + std::clamp(turn, -TURN_RATE * p_delta, TURN_RATE * p_delta), 2.0 * HALF_TURN);
	const Vector2 facing = heading(yaw);
	const double alignment = std::max(double(facing.dot(p_move)), 0.0);
	const double speed = profile_for(tier).stride / REFERENCE_HALF_STEP_SECONDS;
	advance_walk(p_delta, facing, speed * alignment, !can_attack(), false);
}

double GigantGiantSimulation::apex_hold_seconds(const SizeProfile &p_profile) {
	const double additional = p_profile.stride / p_profile.speed - REFERENCE_HALF_STEP_SECONDS;
	return BASE_APEX_HOLD_SECONDS + std::max(0.0, additional) * APEX_TIMING_SHARE;
}

double GigantGiantSimulation::consume_gait_hold(double p_seconds) {
	const double paused = std::min(p_seconds, gait_hold_remaining);
	gait_hold_remaining -= paused;
	gait_holding = paused > 0.0 && p_seconds <= paused;
	return p_seconds - paused;
}

bool GigantGiantSimulation::advance_walk(double p_seconds, const Vector2 &p_facing, double p_speed,
		bool p_locked, bool p_limit_roaming) {
	if (p_speed <= 0.0 || blocked_heading.dot(p_facing) > 0.62) {
		return false;
	}
	const SizeProfile profile = profile_for(tier);
	while (p_seconds > 1e-9) {
		const double apex = APEX_PHASES[next_apex];
		double phase_to_apex = apex - gait_phase;
		if (phase_to_apex < 0.0) {
			phase_to_apex += 1.0;
		}
		const double distance_to_apex = phase_to_apex * 2.0 * profile.stride;
		const bool reaches_apex = p_speed * p_seconds >= distance_to_apex;
		const double distance = reaches_apex ? distance_to_apex : p_speed * p_seconds;
		const Vector2 delta = p_facing * distance;
		if (p_limit_roaming) {
			const Vector2 radial = difference(giant, player);
			if ((radial + delta).length() > std::max(profile.roam - 0.01, double(radial.length()))) {
				return false;
			}
		}
		if (!traversable(delta)) {
			return false;
		}
		if (distance > 0.0) {
			giant.x += delta.x;
			giant.z += delta.y;
			gigant::grid::normalize(giant.chunk_x, giant.chunk_z, giant.x, giant.z);
			giant.y = height->sample_world_base(world_x(giant), world_z(giant));
			moving = true;
			progress_contacts(distance, p_locked);
		}
		if (!reaches_apex) {
			return true;
		}
		gait_phase = apex;
		next_apex = 1 - next_apex;
		gait_hold_remaining = apex_hold_seconds(profile);
		const double time_left = p_seconds - distance / p_speed;
		p_seconds = consume_gait_hold(time_left);
		gait_holding = p_seconds <= 1e-9;
	}
	return true;
}

void GigantGiantSimulation::attach_world_core(const Ref<GigantWorldCore> &p_core) {
	if (world_core.is_null()) {
		world_core = p_core;
	}
}

void GigantGiantSimulation::report_contact(int64_t p_kind, int64_t p_cx, int64_t p_cz,
		const Vector3 &p_offset, double p_yaw) {
	if (world_core.is_null() || simulation != S0 || !can_attack() ||
			p_kind < gigant::LEFT_FOOT || p_kind > gigant::SIT_DOWN ||
			!p_offset.is_finite() || !std::isfinite(p_yaw)) {
		return;
	}
	if (p_kind == gigant::SIT_DOWN ? action != SITTING : action != WALKING || !moving) {
		return;
	}
	submit_contact(p_kind, position_from(p_cx, p_cz, p_offset), p_yaw);
}

void GigantGiantSimulation::submit_contact(int64_t p_kind, const Position &p_position, double p_yaw) {
	if (p_kind == gigant::SIT_DOWN) {
		if (seat_committed) {
			return;
		}
		seat_committed = true;
	} else {
		if (gait_distance - strike_distance[p_kind] < profile_for(tier).stride) {
			return;
		}
		strike_distance[p_kind] = gait_distance;
	}
	if (world_core->submit_contact(p_kind, ++contact_token, tier, p_position.chunk_x, p_position.chunk_z,
				p_position.offset(), p_yaw) && world_core->last_contact_blocked() && p_kind != gigant::SIT_DOWN) {
		blocked_heading = heading(yaw);
		blocked_at = giant;
		route = NO_ROUTE;
		turn_time = 0.0;
	}
}

void GigantGiantSimulation::logical_contact(int64_t p_kind) {
	const auto p = profile_for(tier);
	const Vector2 facing = heading(yaw);
	const Vector2 right(facing.y, -facing.x);
	const Vector2 offset = p_kind == gigant::SIT_DOWN ? facing * (-p.height * 0.04) :
			facing * (p.stride * 0.30) + right * (p.height * (p_kind == gigant::LEFT_FOOT ? 0.085 : -0.085));
	Position point = giant;
	point.x += offset.x;
	point.z += offset.y;
	gigant::grid::normalize(point.chunk_x, point.chunk_z, point.x, point.z);
	point.y = height->sample_world_base(world_x(point), world_z(point));
	// The octagonal sole is oriented down local -Z in the animation frame.
	submit_contact(p_kind, point, p_kind == gigant::SIT_DOWN ? yaw : yaw + HALF_TURN);
}

void GigantGiantSimulation::progress_contacts(double p_delta_m, bool p_locked) {
	const auto profile = profile_for(tier);
	const double stride = profile.stride;
	if (blocked_heading != Vector2() && difference(giant, blocked_at).length() > profile.foot_width * 2.0) {
		blocked_heading = Vector2();
	}
	gait_distance += p_delta_m;
	const double previous = gait_phase;
	const double next = previous + p_delta_m / (stride * 2.0);
	gait_phase = next - std::floor(next);
	if (world_core.is_null() || p_locked || simulation == S0) {
		return;
	}
	if (action == SITTING && action_elapsed >= SIT_SECONDS) {
		logical_contact(gigant::SIT_DOWN);
	}
	if (action == WALKING) {
		for (int foot = 0; foot < 2; ++foot) {
			const double phase = foot * 0.5;
			if (std::floor(next - phase) > std::floor(previous - phase)) {
				logical_contact(foot);
			}
		}
	}
}

Dictionary GigantGiantSimulation::step(
		double p_delta, int64_t p_player_chunk_x, int64_t p_player_chunk_z, const Vector3 &p_player_offset) {
	if (height.is_null() || controlled || !std::isfinite(p_delta) || p_delta < 0.0 || !p_player_offset.is_finite()) {
		return {};
	}
	player = position_from(p_player_chunk_x, p_player_chunk_z, p_player_offset);
	has_player_center = true;
	return advance_step(p_delta, nullptr);
}

Dictionary GigantGiantSimulation::step_controlled(double p_delta, const Vector2 &p_world_move) {
	if (height.is_null() || (!controlled && has_player_center) ||
			!std::isfinite(p_delta) || p_delta < 0.0 || !p_world_move.is_finite()) {
		return {};
	}
	controlled = true;
	simulation = S0;
	const Vector2 move = p_world_move.limit_length();
	Dictionary event = advance_step(p_delta, &move);
	player = giant;
	has_player_center = true;
	return event;
}

Dictionary GigantGiantSimulation::advance_step(double p_delta, const Vector2 *p_move) {
	Dictionary event;
	double roaming_budget = 1.0;
	auto advance = [&](double p_seconds, bool p_locked) {
		const double elapsed = std::min(p_seconds, roaming_budget);
		roaming_budget -= elapsed;
		if (p_move) {
			if (elapsed > 0.0) {
				simulate_controlled(elapsed, *p_move);
			}
			return;
		}
		roaming_time += elapsed;
		simulation = classify();
		while (roaming_time > 1e-9) {
			if (simulation == S2 && roaming_time + 1e-9 < S2_STEP_SECONDS) {
				break;
			}
			const double delta = simulation == S2 ? S2_STEP_SECONDS : std::min(roaming_time, S2_STEP_SECONDS);
			simulate(delta, p_locked);
			roaming_time = std::max(0.0, roaming_time - delta);
			simulation = classify();
		}
	};
	if (can_attack()) {
		advance(p_delta, false);
		return event;
	}

	const double remaining = transition_duration - transition_elapsed;
	advance(std::min(p_delta, remaining), true);
	transition_elapsed += p_delta;
	if (transition_elapsed + 1e-9 < transition_duration) {
		return event;
	}
	event["revision"] = ++collision_revision;
	event["from_tier"] = tier;
	tier = target_tier;
	event["to_tier"] = tier;
	event["collision_profile"] = get_profile(tier);
	route = NO_ROUTE;
	turn_time = 0.0;
	blocked_heading = Vector2();
	advance(std::max(p_delta - remaining, 0.0), false);
	return event;
}

Dictionary GigantGiantSimulation::get_profile(int64_t p_tier) {
	Dictionary data;
	if (!valid_tier(p_tier)) {
		return data;
	}
	const SizeProfile profile = profile_for(p_tier);
	data["height_m"] = profile.height;
	data["foot_length_m"] = profile.foot_length;
	data["foot_width_m"] = profile.foot_width;
	data["seat_length_m"] = profile.seat_length();
	data["seat_width_m"] = profile.seat_width();
	data["stride_m"] = profile.stride;
	data["speed_mps"] = profile.speed;
	data["active_walk_speed_mps"] = profile.stride / REFERENCE_HALF_STEP_SECONDS;
	data["apex_hold_s"] = apex_hold_seconds(profile);
	data["camera_height_m"] = profile.camera_y;
	data["camera_fov_degrees"] = profile.fov;
	data["s0_radius_m"] = profile.s0;
	data["s1_radius_m"] = profile.s1;
	data["roaming_radius_m"] = profile.roam;
	data["shock_radius_m"] = profile.shock;
	return data;
}

Dictionary GigantGiantSimulation::get_state() const {
	const SizeProfile from = profile_for(tier);
	const SizeProfile to = profile_for(target_tier);
	const double t = can_attack() ? 0.0 : std::clamp(transition_elapsed / transition_duration, 0.0, 1.0);
	const double smooth = t * t * (3.0 - 2.0 * t);
	auto interpolate = [smooth](double a, double b) { return a + (b - a) * smooth; };
	Dictionary data;
	data["position"] = position_data(giant);
	data["player_center"] = position_data(player);
	data["yaw_radians"] = yaw;
	data["tier"] = tier;
	data["target_tier"] = target_tier;
	data["height_m"] = from.height;
	data["target_height_m"] = to.height;
	data["can_increase_tier"] = valid_tier(tier + 1);
	data["gait_phase"] = gait_phase;
	data["gait_holding"] = gait_holding;
	data["simulation"] = simulation;
	data["simulation_ticks"] = ticks;
	data["action"] = action;
	data["moving"] = moving;
	data["action_progress"] = action == WALKING ? 0.0 :
			std::min(action_elapsed / (action == SITTING ? SIT_SECONDS : RISE_SECONDS), 1.0);
	data["route"] = route;
	data["waypoint"] = position_data(waypoint);
	data["s0_radius_m"] = std::min(from.s0, s0_limit);
	data["s1_radius_m"] = std::min(from.s1, s1_limit);
	data["roaming_radius_m"] = from.roam;
	data["collision_revision"] = collision_revision;
	data["attack_locked"] = !can_attack();
	data["visual_scale"] = interpolate(from.height, to.height) / profiles[TIER_50_M].height;
	data["camera_height_m"] = interpolate(from.camera_y, to.camera_y);
	data["camera_fov_degrees"] = interpolate(from.fov, to.fov);
	data["visual_stride_m"] = interpolate(from.stride, to.stride);
	data["visual_speed_mps"] = interpolate(from.speed, to.speed);
	return data;
}

void GigantGiantSimulation::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "quality", "height", "city", "seed", "tier", "chunk_x", "chunk_z", "offset"),
			&GigantGiantSimulation::setup);
	ClassDB::bind_method(D_METHOD("request_tier_step", "direction", "duration"), &GigantGiantSimulation::request_tier_step, DEFVAL(0.75));
	ClassDB::bind_method(D_METHOD("step", "delta", "player_chunk_x", "player_chunk_z", "player_offset"), &GigantGiantSimulation::step);
	ClassDB::bind_method(D_METHOD("step_controlled", "delta", "world_move"), &GigantGiantSimulation::step_controlled);
	ClassDB::bind_method(D_METHOD("request_sit_toggle"), &GigantGiantSimulation::request_sit_toggle);
	ClassDB::bind_method(D_METHOD("get_state"), &GigantGiantSimulation::get_state);
	ClassDB::bind_method(D_METHOD("can_attack"), &GigantGiantSimulation::can_attack);
	ClassDB::bind_static_method("GigantGiantSimulation", D_METHOD("get_profile", "tier"), &GigantGiantSimulation::get_profile);
	ClassDB::bind_method(D_METHOD("attach_world_core", "core"), &GigantGiantSimulation::attach_world_core);
	ClassDB::bind_method(D_METHOD("report_contact", "kind", "cx", "cz", "offset", "yaw"), &GigantGiantSimulation::report_contact);
	BIND_CONSTANT(TIER_50_M);
	BIND_CONSTANT(TIER_100_M);
	BIND_CONSTANT(TIER_200_M);
	BIND_CONSTANT(MAX_TIER);
	BIND_ENUM_CONSTANT(S0);
	BIND_ENUM_CONSTANT(S1);
	BIND_ENUM_CONSTANT(S2);
	BIND_ENUM_CONSTANT(WALKING);
	BIND_ENUM_CONSTANT(SITTING);
	BIND_ENUM_CONSTANT(RISING);
	BIND_ENUM_CONSTANT(NO_ROUTE);
	BIND_ENUM_CONSTANT(OPEN_GROUND);
	BIND_ENUM_CONSTANT(SETTLEMENT);
	BIND_ENUM_CONSTANT(CORRIDOR);
	BIND_ENUM_CONSTANT(RETURN_INSIDE);
}
