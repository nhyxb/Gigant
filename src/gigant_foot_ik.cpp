#include "gigant_foot_ik.h"

#include "gigant_grid.h"

#include <godot_cpp/classes/engine.hpp>
#include <godot_cpp/classes/physics_direct_space_state3d.hpp>
#include <godot_cpp/classes/skeleton3d.hpp>
#include <godot_cpp/classes/world3d.hpp>
#include <godot_cpp/core/class_db.hpp>

#include <algorithm>
#include <chrono>
#include <cmath>

using namespace godot;

namespace {

constexpr float EPSILON_M = 0.001f;
constexpr Vector3 UP(0, 1, 0);
constexpr Vector3 FORWARD(0, 0, -1);
constexpr std::array<Vector2, 8> CONTACTS = {{
	{-1, -1}, {1, -1}, {-1, 1}, {1, 1}, {-1, 0}, {1, 0}, {0, -1}, {0, 1},
}};

} // namespace

void GigantFootIK::set_terrain_height(const Ref<GigantTerrainHeight> &p_height) {
	height = p_height;
}

void GigantFootIK::set_world_core(const Ref<GigantWorldCore> &p_core) {
	world_core = p_core;
}

void GigantFootIK::set_origin_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) {
	if (!p_offset.is_finite()) {
		return;
	}
	origin_x = double(p_chunk_x) * gigant::grid::CHUNK_SIZE + p_offset.x;
	origin_y = p_offset.y;
	origin_z = double(p_chunk_z) * gigant::grid::CHUNK_SIZE + p_offset.z;
}

bool GigantFootIK::set_leg(int p_foot, int p_hip, int p_knee, int p_ankle) {
	if (p_foot < 0 || p_foot > 1 || p_hip < 0 || p_knee < 0 || p_ankle < 0 ||
			p_hip == p_knee || p_hip == p_ankle || p_knee == p_ankle) {
		return false;
	}
	const BoneChain proposed{p_hip, p_knee, p_ankle};
	const BoneChain &other = legs[1 - p_foot];
	for (int bone : proposed) {
		if (std::find(other.begin(), other.end(), bone) != other.end()) {
			return false;
		}
	}
	legs[p_foot] = proposed;
	return true;
}

bool GigantFootIK::set_sole(double p_length_m, double p_width_m, double p_drop_m, int p_points_per_foot) {
	if (!(p_length_m >= EPSILON_M && p_width_m >= EPSILON_M && p_drop_m >= 0.0) ||
			!std::isfinite(float(p_length_m)) || !std::isfinite(float(p_width_m)) ||
			!std::isfinite(float(p_drop_m)) || (p_points_per_foot != 4 && p_points_per_foot != 8)) {
		return false;
	}
	sole_length = p_length_m;
	sole_width = p_width_m;
	ankle_drop = p_drop_m;
	points_per_foot = p_points_per_foot;
	return true;
}

bool GigantFootIK::set_foot_rest(int p_foot, const Basis &p_frame, double p_forward_m) {
	if (p_foot < 0 || p_foot > 1 || !p_frame.is_finite() || p_frame.determinant() <= EPSILON_M ||
			!std::isfinite(float(p_forward_m))) {
		return false;
	}
	inputs[p_foot].frame = p_frame.orthonormalized();
	inputs[p_foot].forward_offset = p_forward_m;
	return true;
}

void GigantFootIK::set_foot_goal(int p_foot, bool p_override, const Vector3 &p_sole, bool p_grounded,
		bool p_keep_pitch) {
	if (p_foot < 0 || p_foot > 1 || !p_sole.is_finite()) {
		return;
	}
	inputs[p_foot].use_goal = p_override;
	inputs[p_foot].goal = p_sole;
	inputs[p_foot].grounded = p_grounded;
	inputs[p_foot].keep_pitch = p_keep_pitch;
}

void GigantFootIK::set_world_transform_override(bool p_enabled, const Transform3D &p_transform) {
	use_world_transform_override = p_enabled;
	world_transform_override = p_transform;
}

void GigantFootIK::shift_local_frame(const Vector3 &p_offset) {
	if (!p_offset.is_finite()) {
		return;
	}
	for (FootInput &input : inputs) {
		input.goal += p_offset;
	}
	world_transform_override.origin += p_offset;
}

void GigantFootIK::set_proxy_mask(uint32_t p_mask) {
	proxy_mask = p_mask;
	if (proxy_mask != 0) {
		if (proxy_query.is_null()) {
			proxy_query.instantiate();
			hit_position_key = String("position");
		}
		proxy_query->set_collision_mask(proxy_mask);
	}
}

void GigantFootIK::set_timing_enabled(bool p_enabled) {
	timing_enabled = p_enabled;
	last_msec = 0.0;
}

float GigantFootIK::sample_ground(const Vector3 &p_probe, PhysicsDirectSpaceState3D *p_space) {
	++sample_count;
	if (p_space) {
		const float range = std::max(4.0f, sole_length * 0.5f);
		proxy_query->set_from(p_probe + UP * range);
		proxy_query->set_to(p_probe - UP * range);
		const Dictionary hit = p_space->intersect_ray(proxy_query);
		if (!hit.is_empty()) {
			++proxy_hits;
			return Vector3(hit[hit_position_key]).y;
		}
	}
	// Base land plus the L0 depressions and rims: the surface the Clipmap and the
	// human footprint proxy draw.
	const double x = origin_x + p_probe.x;
	const double z = origin_z + p_probe.z;
	const double ground = height->sample_world_base(x, z) + (world_core.is_null() ? 0.0 : world_core->height_delta(x, z));
	return ground - origin_y;
}

GigantFootIK::FootPose GigantFootIK::solve_leg(const std::array<Transform3D, 3> &p_bones, const FootInput &p_input,
		PhysicsDirectSpaceState3D *p_space) {
	FootPose result;
	const Vector3 hip = p_bones[0].origin;
	const Vector3 knee = p_bones[1].origin;
	const Vector3 ankle = p_bones[2].origin;
	const Vector3 upper = knee - hip;
	const Vector3 lower = ankle - knee;
	const float upper_length = upper.length();
	const float lower_length = lower.length();
	if (std::min(upper_length, lower_length) <= EPSILON_M) {
		return result;
	}

	const Basis &ankle_basis = p_bones[2].basis;
	const Basis sole_frame = ankle_basis * p_input.frame;
	Vector3 toe = -sole_frame.get_column(2);
	toe.y = 0.0f;
	if (toe.length_squared() < EPSILON_M * EPSILON_M) {
		toe = FORWARD;
	}
	toe.normalize();
	const Vector3 right = toe.cross(UP);
	const Vector3 sole_guess = p_input.use_goal ? p_input.goal :
			ankle - sole_frame.get_column(1).normalized() * ankle_drop + toe * p_input.forward_offset;
	const float half_width = sole_width * 0.5f;
	const float half_length = sole_length * 0.5f;
	float ground[8];
	float mean = 0.0f;
	float right_sum = 0.0f;
	float toe_sum = 0.0f;
	for (int i = 0; i < points_per_foot; ++i) {
		const Vector2 &point = CONTACTS[i];
		ground[i] = sample_ground(sole_guess + right * (point.x * half_width) + toe * (point.y * half_length), p_space);
		mean += ground[i];
		right_sum += point.x * ground[i];
		toe_sum += point.y * ground[i];
	}

	// The symmetric sample pattern diagonalizes the least-squares fit.
	const float axis_weight = points_per_foot == 4 ? 4.0f : 6.0f;
	const float right_delta = right_sum / axis_weight;
	const float toe_delta = toe_sum / axis_weight;
	float surface_y = mean / points_per_foot;
	for (int i = 0; i < points_per_foot; ++i) {
		surface_y = std::max(surface_y, ground[i] - right_delta * CONTACTS[i].x - toe_delta * CONTACTS[i].y);
	}
	const bool airborne = !p_input.grounded && sole_guess.y > surface_y + EPSILON_M;
	if (airborne && !p_input.use_goal) {
		return result;
	}
	if (airborne) {
		surface_y = sole_guess.y;
	}
	const Vector3 normal = (UP - right * (right_delta / half_width) - toe * (toe_delta / half_length)).normalized();
	const Vector3 aligned_toe = (toe - normal * toe.dot(normal)).normalized();
	const Vector3 aligned_right = aligned_toe.cross(normal);
	Basis foot_rotation;
	foot_rotation.set_columns(aligned_right, normal, -aligned_toe);
	float roll_lift = 0.0f;
	if (p_input.keep_pitch) {
		const float upward_toe = std::clamp(-sole_frame.get_column(2).normalized().y, -0.55f, 0.55f);
		foot_rotation.rotate_local(Vector3(1, 0, 0), std::asin(upward_toe));
		// Preserve the heel/toe roll while keeping the low edge on the fitted plane.
		roll_lift = airborne ? 0.0f : half_length * std::abs(upward_toe);
	}
	const Vector3 foot_up = foot_rotation.get_column(1);
	const Vector3 foot_forward = -foot_rotation.get_column(2);
	const Vector3 requested_sole = Vector3(sole_guess.x, surface_y, sole_guess.z) + normal * roll_lift;
	const Vector3 to_target = requested_sole + foot_up * ankle_drop - foot_forward * p_input.forward_offset - hip;

	const float requested_distance = to_target.length();
	const float min_reach = std::abs(upper_length - lower_length) + EPSILON_M;
	const float max_reach = upper_length + lower_length - EPSILON_M;
	const float reach = std::clamp(requested_distance, min_reach, max_reach);
	const Vector3 axis = requested_distance > EPSILON_M ? to_target / requested_distance : (ankle - hip).normalized();
	if (axis == Vector3()) {
		return result;
	}

	// Preserve the animated knee bend plane when it is defined.
	const Vector3 original_axis = (ankle - hip).normalized();
	const Vector3 bend_normal = original_axis.cross(upper);
	Vector3 bend = bend_normal.cross(axis);
	if (bend.length_squared() < EPSILON_M * EPSILON_M) {
		bend = toe - axis * toe.dot(axis);
		if (bend.length_squared() < EPSILON_M * EPSILON_M) {
			bend = right - axis * right.dot(axis);
		}
	}
	bend.normalize();
	const float along = (upper_length * upper_length - lower_length * lower_length + reach * reach) / (2.0f * reach);
	const float lateral = std::sqrt(std::max(0.0f, upper_length * upper_length - along * along));
	const Vector3 solved_knee = hip + axis * along + bend * lateral;
	const Vector3 solved_ankle = hip + axis * reach;
	const Basis hip_rotation(Quaternion(upper / upper_length, (solved_knee - hip).normalized()));
	const Basis knee_rotation(Quaternion(lower / lower_length, (solved_ankle - solved_knee).normalized()));
	result.bones = {{
		{hip_rotation * p_bones[0].basis, hip},
		{knee_rotation * p_bones[1].basis, solved_knee},
		{(foot_rotation * p_input.frame.transposed()).scaled_local(ankle_basis.get_scale()), solved_ankle},
	}};
	result.sole = solved_ankle - foot_up * ankle_drop + foot_forward * p_input.forward_offset - normal * roll_lift;
	result.normal = normal;
	result.forward = aligned_toe;
	result.grounded = !airborne && std::abs(result.sole.y - surface_y) < std::max(0.025f, sole_length * 0.035f);
	result.reachable = requested_distance >= min_reach && requested_distance <= max_reach;
	result.solved = true;
	return result;
}

void GigantFootIK::solve(Skeleton3D &p_skeleton) {
	sample_count = 0;
	proxy_hits = 0;
	const int count = p_skeleton.get_bone_count();
	const Transform3D to_world = use_world_transform_override ? world_transform_override : p_skeleton.get_global_transform();
	if (to_world.basis.determinant() <= 0.0f) {
		last_feet = {};
		return;
	}
	const Transform3D to_skeleton = to_world.affine_inverse();
	PhysicsDirectSpaceState3D *space = nullptr;
	if (proxy_mask && Engine::get_singleton()->is_in_physics_frame() &&
			p_skeleton.get_modifier_callback_mode_process() == Skeleton3D::MODIFIER_CALLBACK_MODE_PROCESS_PHYSICS) {
		const Ref<World3D> world = p_skeleton.get_world_3d();
		if (world.is_valid()) {
			space = world->get_direct_space_state();
		}
	}

	// Read/solve both legs before writing either one.
	const auto has_ancestor = [&](int p_bone, int p_ancestor) {
		for (int parent = p_skeleton.get_bone_parent(p_bone); parent >= 0;
				parent = p_skeleton.get_bone_parent(parent)) {
			if (parent == p_ancestor) {
				return true;
			}
		}
		return false;
	};
	for (size_t i = 0; i < legs.size(); ++i) {
		const auto &leg = legs[i];
		if (*std::min_element(leg.begin(), leg.end()) < 0 || *std::max_element(leg.begin(), leg.end()) >= count ||
				!has_ancestor(leg[1], leg[0]) || !has_ancestor(leg[2], leg[1])) {
			last_feet[i] = {};
			continue;
		}
		std::array<Transform3D, 3> bones;
		for (size_t j = 0; j < leg.size(); ++j) {
			bones[j] = to_world * p_skeleton.get_bone_global_pose(leg[j]);
		}
		last_feet[i] = solve_leg(bones, inputs[i], space);
	}
	for (size_t i = 0; i < legs.size(); ++i) {
		if (last_feet[i].solved) {
			for (size_t j = 0; j < legs[i].size(); ++j) {
				p_skeleton.set_bone_global_pose(legs[i][j], to_skeleton * last_feet[i].bones[j]);
			}
		}
	}
	++solves;
}

void GigantFootIK::_process_modification_with_delta(double) {
	if (height.is_null()) {
		return;
	}
	Skeleton3D *skeleton = get_skeleton();
	if (!skeleton) {
		return;
	}
	if (timing_enabled) {
		const auto start = std::chrono::steady_clock::now();
		solve(*skeleton);
		last_msec = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count();
	} else {
		solve(*skeleton);
	}
}

Dictionary GigantFootIK::get_last_solve() const {
	Dictionary data;
	data["solves"] = solves;
	data["samples"] = sample_count;
	data["proxy_hits"] = proxy_hits;
	data["msec"] = last_msec;
	Array feet;
	for (const FootPose &foot : last_feet) {
		Dictionary pose;
		pose["solved"] = foot.solved;
		pose["reachable"] = foot.reachable;
		pose["sole"] = foot.sole;
		pose["normal"] = foot.normal;
		pose["forward"] = foot.forward;
		pose["grounded"] = foot.grounded;
		if (foot.solved) {
			pose["hip"] = foot.bones[0];
			pose["knee"] = foot.bones[1];
			pose["ankle"] = foot.bones[2];
		}
		feet.push_back(pose);
	}
	data["feet"] = feet;
	return data;
}

void GigantFootIK::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_terrain_height", "height"), &GigantFootIK::set_terrain_height);
	ClassDB::bind_method(D_METHOD("set_world_core", "core"), &GigantFootIK::set_world_core);
	ClassDB::bind_method(D_METHOD("set_origin_global", "chunk_x", "chunk_z", "offset"), &GigantFootIK::set_origin_global);
	ClassDB::bind_method(D_METHOD("set_leg", "foot", "hip", "knee", "ankle"), &GigantFootIK::set_leg);
	ClassDB::bind_method(D_METHOD("set_sole", "length_m", "width_m", "ankle_drop_m", "points_per_foot"), &GigantFootIK::set_sole, DEFVAL(4));
	ClassDB::bind_method(D_METHOD("set_foot_rest", "foot", "frame", "forward_m"), &GigantFootIK::set_foot_rest);
	ClassDB::bind_method(D_METHOD("set_foot_goal", "foot", "use_goal", "sole", "grounded", "keep_pitch"),
			&GigantFootIK::set_foot_goal, DEFVAL(false));
	ClassDB::bind_method(D_METHOD("set_world_transform_override", "enabled", "transform"),
			&GigantFootIK::set_world_transform_override);
	ClassDB::bind_method(D_METHOD("shift_local_frame", "offset"), &GigantFootIK::shift_local_frame);
	ClassDB::bind_method(D_METHOD("set_proxy_mask", "collision_mask"), &GigantFootIK::set_proxy_mask);
	ClassDB::bind_method(D_METHOD("set_timing_enabled", "enabled"), &GigantFootIK::set_timing_enabled);
	ClassDB::bind_method(D_METHOD("get_last_solve"), &GigantFootIK::get_last_solve);
}
