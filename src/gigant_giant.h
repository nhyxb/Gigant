#ifndef GIGANT_GIANT_H
#define GIGANT_GIANT_H

#include "gigant_city.h"
#include "gigant_profile.h"
#include "gigant_world_core.h"

#include <godot_cpp/variant/vector2.hpp>

namespace godot {

/// ADR-18 L1 state for the one giant owned by a world. All inputs and outputs
/// are data. The caller supplies the clock and the player's global position.
class GigantGiantSimulation : public RefCounted {
	GDCLASS(GigantGiantSimulation, RefCounted)

public:
	// Legacy aliases for scene and test callers. Every tier is a doubling from 50 m.
	static constexpr int64_t TIER_50_M = 0;
	static constexpr int64_t TIER_100_M = 1;
	static constexpr int64_t TIER_200_M = 2;
	static constexpr int64_t MAX_TIER = 11; // ADR-20: 50 m * 2^11 = 102,400 m.
	enum Simulation { S0, S1, S2 };
	enum Action { WALKING, SITTING, RISING };
	enum StopPhase { STOP_NONE = 0, STOP_SWING = 1, STOP_SETTLE = 2 };
	enum Route { NO_ROUTE, OPEN_GROUND, SETTLEMENT, CORRIDOR, RETURN_INSIDE };

	struct Position {
		int64_t chunk_x = 0;
		int64_t chunk_z = 0;
		double x = 0.0;
		double y = 0.0;
		double z = 0.0;

		Vector3 offset() const;
	};

	bool setup(const Ref<GigantQualityProfile> &p_quality, const Ref<GigantTerrainHeight> &p_height,
			const Ref<GigantCityGenerator> &p_city, int64_t p_seed, int64_t p_tier,
			int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset);
	bool request_tier_step(int64_t p_direction, double p_duration);
	bool request_tier(int64_t p_target, double p_duration);
	void set_tier_transition_ready(bool p_ready) { transition_ready = p_ready; }
	/// One-shot collision replacement, returned only on the commit frame.
	Dictionary step(double p_delta, int64_t p_player_chunk_x, int64_t p_player_chunk_z, const Vector3 &p_player_offset);
	Dictionary step_controlled(double p_delta, const Vector2 &p_world_move);
	bool request_sit_toggle();

	struct SizeProfile {
		double height, foot_length, foot_width, stride, speed, camera_y, fov, s0, s1, roam, shock;
		double seat_length() const { return height * 0.36; }
		double seat_width() const { return height * 0.28; }
	};
	static bool valid_tier(int64_t p_tier);
	static SizeProfile profile_for(int64_t p_tier);

	void attach_world_core(const Ref<GigantWorldCore> &p_core);
	void report_contact(int64_t p_kind, int64_t p_cx, int64_t p_cz, const Vector3 &p_offset, double p_yaw);
	static Dictionary get_profile(int64_t p_tier);
	Dictionary get_state() const;
	bool can_attack() const;
	bool has_player() const { return has_player_center; }
	const Position &get_player_center() const { return player; }
	double get_roaming_radius_m() const;

	static void _bind_methods();

private:
	static const SizeProfile profiles[];
	Ref<GigantWorldCore> world_core;
	double gait_distance = 0.0;
	double gait_phase = 0.0;
	std::array<double, 2> strike_distance{{-1e9, -1e9}};
	bool seat_committed = false;
	int64_t contact_token = 0;
	Vector2 blocked_heading;
	Position blocked_at;

	bool advance_walk(double p_seconds, const Vector2 &p_facing, double p_speed,
			bool p_locked, bool p_limit_roaming);
	void progress_contacts(double p_delta_m, bool p_locked);
	void logical_contact(int64_t p_kind);
	void submit_contact(int64_t p_kind, const Position &p_position, double p_yaw);

	Ref<GigantTerrainHeight> height;
	Ref<GigantCityGenerator> city;
	Position giant;
	Position player;
	Position waypoint;
	double s0_limit = 0.0;
	double s1_limit = 0.0;
	bool has_player_center = false;
	int tier = TIER_50_M;
	int target_tier = TIER_50_M;
	bool transition_ready = true;
	double transition_duration = 0.0;
	double transition_elapsed = 0.0;
	int64_t collision_revision = 0;

	Simulation simulation = S0;
	Action action = WALKING;
	Route route = NO_ROUTE;
	double time_to_action = 8.0;
	double roaming_time = 0.0;
	double yaw = 0.0;
	double turn_time = 0.0;
	int64_t ticks = 0;
	uint64_t random_state = 0;
	bool returning = false;
	bool controlled = false;
	bool moving = false;
	bool was_moving = false;
	double action_elapsed = 0.0;
	StopPhase stop_phase = STOP_NONE;
	int stop_lead_foot = 0;
	double stop_elapsed = 0.0;
	double stop_duration = 0.0;
	double stop_swing_start_phase = 0.0;
	double stop_swing_target_phase = 0.0;
	double stop_carry_distance = 0.0;
	double stop_carry_traveled = 0.0;
	double stop_entry_speed = 0.0;

	void clear_stop();
	void begin_stop_from_walk();
	void begin_stop_settle(int p_lead_foot);
	void advance_controlled_stop(double p_delta, bool p_locked);

	static Position position_from(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset);
	static Vector2 difference(const Position &p_to, const Position &p_from);
	static double world_x(const Position &p_position);
	static double world_z(const Position &p_position);
	static Dictionary position_data(const Position &p_position);
	double ground_height(double p_wx, double p_wz) const;
	double random_unit();
	Simulation classify() const;
	bool traversable(const Vector2 &p_delta) const;
	bool macro_grade_allows(double p_wx, double p_wz, const Vector2 &p_direction, double p_reach) const;
	void choose_waypoint();
	void simulate(double p_delta, bool p_attack_locked);
	void simulate_controlled(double p_delta, const Vector2 &p_move);
	Dictionary advance_step(double p_delta, const Vector2 *p_move);
	void set_action(Action p_action);
};

} // namespace godot

VARIANT_ENUM_CAST(godot::GigantGiantSimulation::Simulation);
VARIANT_ENUM_CAST(godot::GigantGiantSimulation::Action);
VARIANT_ENUM_CAST(godot::GigantGiantSimulation::StopPhase);
VARIANT_ENUM_CAST(godot::GigantGiantSimulation::Route);

#endif
