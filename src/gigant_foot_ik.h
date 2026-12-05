#ifndef GIGANT_FOOT_IK_H
#define GIGANT_FOOT_IK_H

#include "gigant_terrain_height.h"
#include "gigant_world_core.h"

#include <godot_cpp/classes/physics_ray_query_parameters3d.hpp>
#include <godot_cpp/classes/skeleton_modifier3d.hpp>

#include <array>

namespace godot {

class PhysicsDirectSpaceState3D;

/// ADR-18 terrain IK. The skeleton supplies each leg's animated hip, knee
/// and ankle poses; the ankle uses +Y up and -Z toe-forward.
class GigantFootIK : public SkeletonModifier3D {
	GDCLASS(GigantFootIK, SkeletonModifier3D)

public:
	void set_terrain_height(const Ref<GigantTerrainHeight> &p_height);
	void set_world_core(const Ref<GigantWorldCore> &p_core);
	void set_origin_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset);
	bool set_leg(int p_foot, int p_hip, int p_knee, int p_ankle);
	bool set_sole(double p_length_m, double p_width_m, double p_drop_m, int p_points_per_foot);
	bool set_foot_rest(int p_foot, const Basis &p_frame, double p_forward_m);
	void set_foot_goal(int p_foot, bool p_override, const Vector3 &p_sole, bool p_grounded,
			bool p_keep_pitch = false);
	void set_world_transform_override(bool p_enabled, const Transform3D &p_transform);
	/// The cached foot goals and the world transform override are stored in the local
	/// frame of the floating origin. advance() defers the solve to later in the frame,
	/// after a shift, so they must move with the managed nodes.
	void shift_local_frame(const Vector3 &p_offset);
	void set_proxy_mask(uint32_t p_mask);
	void set_timing_enabled(bool p_enabled);
	Dictionary get_last_solve() const;

	void _process_modification_with_delta(double p_delta) override;
	static void _bind_methods();

private:
	using BoneChain = std::array<int, 3>;

	struct FootPose {
		std::array<Transform3D, 3> bones;
		Vector3 sole;
		Vector3 normal;
		Vector3 forward;
		bool grounded = false;
		bool reachable = false;
		bool solved = false;
	};

	std::array<BoneChain, 2> legs{{{-1, -1, -1}, {-1, -1, -1}}};
	std::array<FootPose, 2> last_feet;
	Ref<GigantTerrainHeight> height;
	Ref<GigantWorldCore> world_core;
	Ref<PhysicsRayQueryParameters3D> proxy_query;
	Variant hit_position_key;
	double origin_x = 0.0;
	double origin_y = 0.0;
	double origin_z = 0.0;
	float sole_length = 7.2f;
	float sole_width = 2.9f;
	float ankle_drop = 0.0f;
	int points_per_foot = 4;
	struct FootInput {
		Basis frame;
		float forward_offset = 0.0f;
		Vector3 goal;
		bool use_goal = false;
		bool grounded = true;
		bool keep_pitch = false;
	};
	std::array<FootInput, 2> inputs;

	Transform3D world_transform_override;
	bool use_world_transform_override = false;
	uint32_t proxy_mask = 0;
	bool timing_enabled = false;
	int sample_count = 0;
	int proxy_hits = 0;
	int64_t solves = 0;
	double last_msec = 0.0;

	void solve(Skeleton3D &p_skeleton);
	FootPose solve_leg(const std::array<Transform3D, 3> &p_bones, const FootInput &p_input,
			PhysicsDirectSpaceState3D *p_space);
	float sample_ground(const Vector3 &p_probe, PhysicsDirectSpaceState3D *p_space);
};

} // namespace godot

#endif
