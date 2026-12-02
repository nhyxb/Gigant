#ifndef GIGANT_GIANT_H
#define GIGANT_GIANT_H

#include "gigant_city.h"
#include "gigant_profile.h"

#include <godot_cpp/variant/vector2.hpp>

namespace godot {

/// ADR-18 L1 state for the one giant owned by a world. All inputs and outputs
/// are data. The caller supplies the clock and the player's global position.
class GigantGiantSimulation : public RefCounted {
	GDCLASS(GigantGiantSimulation, RefCounted)

public:
	enum Tier { TIER_50_M, TIER_100_M, TIER_200_M };
	enum Simulation { S0, S1, S2 };
	enum Action { WALKING, SITTING, RISING };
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
	/// One-shot collision replacement, returned only on the commit frame.
	Dictionary step(double p_delta, int64_t p_player_chunk_x, int64_t p_player_chunk_z, const Vector3 &p_player_offset);
	Dictionary step_controlled(double p_delta, const Vector2 &p_world_move);
	bool request_sit_toggle();

	static Dictionary get_profile(int64_t p_tier);
	Dictionary get_state() const;
	bool can_attack() const;
	bool has_player() const { return has_player_center; }
	const Position &get_player_center() const { return player; }
	double get_roaming_radius_m() const;

	static void _bind_methods();

private:
	struct SizeProfile {
		double height, foot_length, foot_width, stride, speed, camera_y, fov, s0, s1, roam;
	};
	static const SizeProfile profiles[3];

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
	double action_elapsed = 0.0;

	static Position position_from(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset);
	static Vector2 difference(const Position &p_to, const Position &p_from);
	static double world_x(const Position &p_position);
	static double world_z(const Position &p_position);
	static Dictionary position_data(const Position &p_position);
	double random_unit();
	Simulation classify() const;
	bool traversable(const Vector2 &p_delta) const;
	void choose_waypoint();
	void simulate(double p_delta, bool p_attack_locked);
	void simulate_controlled(double p_delta, const Vector2 &p_move);
	Dictionary advance_step(double p_delta, const Vector2 *p_move);
	void set_action(Action p_action);
};

} // namespace godot

VARIANT_ENUM_CAST(godot::GigantGiantSimulation::Tier);
VARIANT_ENUM_CAST(godot::GigantGiantSimulation::Simulation);
VARIANT_ENUM_CAST(godot::GigantGiantSimulation::Action);
VARIANT_ENUM_CAST(godot::GigantGiantSimulation::Route);

#endif
