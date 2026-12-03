class_name GigantWalkStopPreviewController
extends RefCounted
## Preview-only locomotion & walk-stop ("后脚靠前脚") controller for Gigant.
## Combines gba_walk.res (walk & STOP_SWING completion) with gba_walk_stop.res
## (STOP_SETTLE: locked front foot, body forward carry, back foot closing beside front foot)
## and solves terrain-aware legs through C++ GigantFootIK.
## Not wired into production gameplay yet.

const Loader = preload("res://scripts/characters/gigant_character_loader.gd")
const GbaWalk = preload("res://scripts/characters/gigant_gba_walk.gd")
const GbaWalkStop = preload("res://scripts/characters/gigant_gba_walk_stop.gd")

const BODY_FORWARD := Vector3.BACK
const CHAINS := GbaWalk.CHAINS
const SIDES := GbaWalk.SIDES

const DOUBLE_SUPPORT_EPS := 0.105
const LEFT_LAND_PHASE := 0.0265
const RIGHT_LAND_PHASE := 0.5274
const DEFAULT_GIGANT_STRIDES := {50: 13.9321, 100: 27.8642, 200: 55.7285}
const DEFAULT_GIGANT_SPEEDS := {50: 12.5124, 100: 21.8607, 200: 37.2882}

enum State {
	IDLE,
	WALK,
	STOP_SWING,
	STOP_SETTLE,
}


var root_node: Node3D
var rig: Loader.Rig
var ik: GigantFootIK
var state: int = State.IDLE
var height_m := 50.0
var stride_m := 13.9321
var walk_speed_mps := 12.5124
var swing_window_s := 0.891
var yaw := 0.0
var world_pos := Vector3.ZERO
var gait_phase := 0.0

var _walk: GbaWalk
var _stop: GbaWalkStop
var _height: GigantTerrainHeight
var _foot_centers: Array[Vector3] = []
var _foot_frames: Array[Basis] = []
var _drop_ratio := 0.0
var _ik_height := 0.0
var _time := 0.0

# STOP_SWING state
var _swing_support_foot := 0
var _swing_support_world := Vector3.ZERO
var _swing_start_phase := 0.0
var _swing_target_phase := 0.5
var _swing_elapsed := 0.0
var _swing_dur := 0.3

# STOP_SETTLE state
var _lead_foot := 0
var _lead_world := Vector3.ZERO
var _trail_start_world := Vector3.ZERO
var _trail_target_world := Vector3.ZERO
var _settle_start_pos := Vector3.ZERO
var _settle_carry_dist := 0.0
var _settle_heading := Vector3.BACK
var _settle_elapsed := 0.0
var _settle_dur := 0.95
var _settle_lift_scale := 1.0
var _entry_blend := 0.0
var _entry_rots: Dictionary = {}
var _entry_hip_pos := Vector3.ZERO
var _walk_enter_weight := 1.0

# Last computed sole goals (for preview HUD / ground rings / telemetry)
var last_goals: Array[Vector3] = [Vector3.ZERO, Vector3.ZERO]
var last_planted: Array[bool] = [true, true]
var last_solved: Array = []
var _foot_landed_pulse := -1


var _ik_physics_mode := false


func _init(parent: Node3D, use_vrm := true, initial_height_m := 50.0, use_physics_ground := false) -> void:
	height_m = initial_height_m
	_ik_physics_mode = use_physics_ground
	_sync_tier_defaults()
	_height = GigantTerrainHeight.new()
	_height.world_seed = 20261204

	root_node = Node3D.new()
	root_node.name = "PreviewGiantRoot"
	parent.add_child(root_node)

	var candidates: Array[String] = Loader.CANDIDATES if use_vrm else ([] as Array[String])
	rig = Loader.load_character(candidates)
	rig.root.name = "PreviewGiantRig"
	root_node.add_child(rig.root)

	_walk = GbaWalk.new(rig)
	_stop = GbaWalkStop.new(rig)

	ik = GigantFootIK.new()
	ik.name = "PreviewFootIK"
	if _ik_physics_mode:
		rig.skeleton.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_PHYSICS
		ik.set_proxy_mask(1)
	else:
		rig.skeleton.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
	rig.skeleton.add_child(ik)
	ik.set_terrain_height(_height)
	ik.set_origin_global(0, 0, Vector3(0.0, _height.sample_world_base(0.0, 0.0), 0.0))
	ik.modification_processed.connect(_on_ik_solved)
	for foot in 2:
		var leg: Array = Loader.LEGS[foot]
		var ankle: int = rig.bones[leg[2]]
		ik.set_leg(foot, rig.bones[leg[0]], rig.bones[leg[1]], ankle)
		var point := rig.rest_point(ankle)
		var toe := rig.rest_point(rig.bones[leg[3]]) if rig.bones.has(leg[3]) else point + BODY_FORWARD * 0.065
		var direction := Vector3(toe.x - point.x, 0.0, toe.z - point.z).normalized()
		if direction.is_zero_approx() or direction.dot(BODY_FORWARD) < 0.15:
			direction = BODY_FORWARD
		var rest_basis := (rig.rest_to_rig.basis * rig.skeleton.get_bone_global_rest(ankle).basis).orthonormalized()
		var foot_basis := Basis(direction.cross(Vector3.UP), Vector3.UP, -direction)
		_foot_frames.append(rest_basis.transposed() * foot_basis)
		_foot_centers.append(Vector3(point.x, 0.0, point.z) + direction * 0.52 * Vector2(toe.x - point.x, toe.z - point.z).length())
		_drop_ratio += maxf(point.y, 0.005) * 0.5

	reset_idle()


func _on_ik_solved() -> void:
	last_solved = ik.get_last_solve().get("feet", [])


func dispose() -> void:
	if is_instance_valid(root_node):
		root_node.queue_free()


func set_height_tier(next_height_m: float) -> void:
	height_m = next_height_m
	_sync_tier_defaults()


func _sync_tier_defaults() -> void:
	var h_key := int(round(height_m))
	stride_m = float(DEFAULT_GIGANT_STRIDES.get(h_key, 0.27864 * height_m))
	walk_speed_mps = float(DEFAULT_GIGANT_SPEEDS.get(h_key, 12.5124 * pow(height_m / 50.0, 0.72)))
	swing_window_s = 0.891
	if ClassDB.class_exists(&"GigantGiantSimulation"):
		for tier in range(GigantGiantSimulation.MAX_TIER + 1):
			var profile: Dictionary = GigantGiantSimulation.get_profile(tier)
			if int(round(float(profile["height_m"]))) == h_key:
				stride_m = float(profile["stride_m"])
				walk_speed_mps = float(profile["speed_mps"])
				swing_window_s = float(profile["swing_window_s"])
				break


func reset_idle(pos := Vector3.ZERO, next_yaw := 0.0) -> void:
	state = State.IDLE
	world_pos = Vector3(pos.x, 0.0, pos.z)
	yaw = next_yaw
	gait_phase = 0.0
	_time = 0.0
	_walk_enter_weight = 0.0
	_foot_landed_pulse = -1
	_apply_transform_and_pose(0.0)


func start_walk(pos := Vector3.ZERO, next_yaw := 0.0, phase := 0.0) -> void:
	state = State.WALK
	world_pos = Vector3(pos.x, 0.0, pos.z)
	yaw = next_yaw
	gait_phase = fposmod(phase, 1.0)
	_walk_enter_weight = 1.0
	_foot_landed_pulse = -1
	_apply_transform_and_pose(0.0)


func refresh_pose() -> void:
	_apply_transform_and_pose(0.0)


func step(dt: float, move_dir: Vector2 = Vector2.ZERO, turn_rate := 0.0, apply_pose := true) -> void:
	_foot_landed_pulse = -1
	var step_dt := clampf(dt, 0.0, 0.05)
	_time += step_dt

	var want_walk := move_dir.length_squared() > 0.01
	if want_walk:
		if state != State.WALK:
			if state == State.IDLE:
				gait_phase = 0.14
				_walk_enter_weight = 0.0
			else:
				if apply_pose:
					_capture_bone_snapshot()
				_walk_enter_weight = 0.25
			state = State.WALK
		_walk_enter_weight = move_toward(_walk_enter_weight, 1.0, step_dt * 4.5)
		var desired_yaw := atan2(move_dir.x, move_dir.y)
		var yaw_diff := angle_difference(yaw, desired_yaw)
		var max_turn := (1.25 if turn_rate <= 0.0 else turn_rate) * step_dt
		yaw = wrapf(yaw + clampf(yaw_diff, -max_turn, max_turn), -PI, PI)
		var heading := _heading_vec()
		var align := clampf(heading.dot(Vector3(move_dir.x, 0.0, move_dir.y).normalized()), 0.25, 1.0)
		var speed := walk_speed_mps * align * clampf(move_dir.length(), 0.0, 1.0)
		world_pos += heading * (speed * step_dt)
		gait_phase = fposmod(gait_phase + (speed * step_dt) / maxf(2.0 * stride_m, 0.001), 1.0)
		if apply_pose:
			_apply_transform_and_pose(step_dt)
		return

	if state == State.WALK:
		trigger_stop(apply_pose)

	if state == State.STOP_SWING:
		_swing_elapsed += step_dt
		var u := clampf(_swing_elapsed / maxf(_swing_dur, 0.001), 0.0, 1.0)
		# Smooth mild deceleration during final airborne swing (slope 1.12 -> 0.88).
		var phase_u := u + 0.12 * u * (1.0 - u)
		var phase_now := lerpf(_swing_start_phase, _swing_target_phase, clampf(phase_u, 0.0, 1.0))
		gait_phase = fposmod(phase_now, 1.0)
		_walk.sample(gait_phase, height_m, swing_window_s)
		var sup_local := _walk.sole(_swing_support_foot, _foot_centers[_swing_support_foot], height_m, stride_m)
		var sup_off := Basis(Vector3.UP, yaw) * Vector3(sup_local.x, 0.0, sup_local.z)
		world_pos = Vector3(_swing_support_world.x - sup_off.x, 0.0, _swing_support_world.z - sup_off.z)
		if u >= 1.0:
			var next_lead := 1 - _swing_support_foot
			_foot_landed_pulse = next_lead
			_enter_stop_settle(next_lead, gait_phase, true, apply_pose)
		if apply_pose:
			_apply_transform_and_pose(step_dt)
		return

	if state == State.STOP_SETTLE:
		_settle_elapsed += step_dt
		var u := clampf(_settle_elapsed / maxf(_settle_dur, 0.001), 0.0, 1.0)
		_stop.sample(u, height_m, _lead_foot)
		var carry_frac := _stop.carry_fraction(u)
		world_pos = _settle_start_pos + _settle_heading * (_settle_carry_dist * carry_frac)
		if _entry_blend > 0.0:
			_entry_blend = move_toward(_entry_blend, 0.0, step_dt * 10.0)
		if u >= 1.0:
			world_pos = _settle_start_pos + _settle_heading * _settle_carry_dist
			_foot_landed_pulse = 1 - _lead_foot
			state = State.IDLE
		if apply_pose:
			_apply_transform_and_pose(step_dt)
		return

	# IDLE
	if apply_pose:
		_apply_transform_and_pose(step_dt)


func trigger_stop(capture_snapshot := true) -> void:
	if state != State.WALK:
		return
	var p := fposmod(gait_phase, 1.0)
	var heading := _heading_vec()
	var left_double := p >= 0.01 and p <= DOUBLE_SUPPORT_EPS
	var right_double := p >= 0.51 and p <= (0.50 + DOUBLE_SUPPORT_EPS)
	if left_double:
		_enter_stop_settle(0, p, false, capture_snapshot)
	elif right_double:
		_enter_stop_settle(1, p, false, capture_snapshot)
	else:
		state = State.STOP_SWING
		if p > DOUBLE_SUPPORT_EPS and p < 0.51:
			_swing_support_foot = 0
			_swing_start_phase = p
			_swing_target_phase = RIGHT_LAND_PHASE
		else:
			_swing_support_foot = 1
			_swing_start_phase = p if p >= 0.60 else (p + 1.0)
			_swing_target_phase = 1.0 + LEFT_LAND_PHASE
		_walk.sample(p, height_m, swing_window_s)
		var sup_local := _walk.sole(_swing_support_foot, _foot_centers[_swing_support_foot], height_m, stride_m)
		_swing_support_world = world_pos + Basis(Vector3.UP, yaw) * Vector3(sup_local.x, 0.0, sup_local.z)
		var cycle_rate := walk_speed_mps / maxf(2.0 * stride_m, 0.001)
		var rem_phase := maxf(_swing_target_phase - _swing_start_phase, 0.01)
		_swing_dur = clampf(rem_phase / maxf(cycle_rate * 0.88, 0.001), 0.05, 1.25)
		_swing_elapsed = 0.0
		_settle_heading = heading


func _enter_stop_settle(lead_foot: int, current_phase: float, from_swing: bool, capture_snapshot := true) -> void:
	var nominal := LEFT_LAND_PHASE if lead_foot == 0 else RIGHT_LAND_PHASE
	var needs_entry_blend := capture_snapshot and not from_swing and absf(angle_difference(current_phase * TAU, nominal * TAU)) > 0.06
	if needs_entry_blend:
		_capture_bone_snapshot()
		_entry_blend = 1.0
	else:
		_entry_blend = 0.0

	state = State.STOP_SETTLE
	_lead_foot = lead_foot
	var trail_foot := 1 - lead_foot
	_walk.sample(current_phase, height_m, swing_window_s)
	var rot := Basis(Vector3.UP, yaw)
	_settle_heading = _heading_vec()
	_settle_start_pos = world_pos

	var lead_local := _walk.sole(_lead_foot, _foot_centers[_lead_foot], height_m, stride_m)
	var trail_local := _walk.sole(trail_foot, _foot_centers[trail_foot], height_m, stride_m)
	_lead_world = world_pos + rot * Vector3(lead_local.x, 0.0, lead_local.z)
	_trail_start_world = world_pos + rot * Vector3(trail_local.x, 0.0, trail_local.z)

	var lead_neutral := _foot_centers[_lead_foot] * height_m
	var trail_neutral := _foot_centers[trail_foot] * height_m
	var lead_ahead := (_lead_world - world_pos).dot(_settle_heading) - lead_neutral.z
	_settle_carry_dist = maxf(lead_ahead, 0.0)
	var end_pos := world_pos + _settle_heading * _settle_carry_dist
	# Align back foot closing Z strictly with front foot world line, at natural stance X.
	var end_trail_x := (rot * Vector3(trail_neutral.x, 0.0, 0.0))
	var lead_line_world := _lead_world - rot * Vector3(lead_neutral.x, 0.0, 0.0)
	_trail_target_world = Vector3(lead_line_world.x + end_trail_x.x, 0.0, lead_line_world.z + end_trail_x.z)
	# Keep end_pos consistent with lead_world so front foot equals lead_neutral relative to root.
	var expected_end := _lead_world - rot * Vector3(lead_neutral.x, 0.0, lead_neutral.z)
	_settle_carry_dist = maxf((expected_end - _settle_start_pos).dot(_settle_heading), 0.0)
	end_pos = _settle_start_pos + _settle_heading * _settle_carry_dist
	_trail_target_world = end_pos + rot * Vector3(trail_neutral.x, 0.0, trail_neutral.z)

	_stop.sample(0.0, height_m, _lead_foot)
	var baked_dur := _stop.baked_duration()
	var gba_half_travel := _stop.baked_walk_half_travel()
	var actual_span := Vector2(_trail_target_world.x - _trail_start_world.x, _trail_target_world.z - _trail_start_world.z).length()
	var span_ratio := clampf(actual_span / maxf(gba_half_travel, 0.01), 0.45, 1.35)
	_settle_lift_scale = lerpf(1.0, span_ratio, 0.45)

	var ideal_dur := (PI * 0.5) * _settle_carry_dist / maxf(walk_speed_mps * (0.88 if from_swing else 1.0), 1.0)
	_settle_dur = clampf(maxf(baked_dur * 0.85, ideal_dur), 0.78, 1.35)
	_settle_elapsed = 0.0


func _apply_transform_and_pose(delta: float) -> void:
	root_node.global_position = world_pos
	root_node.rotation = Vector3(0.0, yaw, 0.0)
	rig.root.scale = Vector3.ONE * height_m
	ik.set_origin_global(0, 0, Vector3(0.0, _height.sample_world_base(world_pos.x, world_pos.z), 0.0))
	_update_ik_sole_config()

	var sk := rig.skeleton
	sk.reset_bone_poses()

	if state == State.WALK or state == State.STOP_SWING:
		var walk_weight := _walk_enter_weight if state == State.WALK else 1.0
		if walk_weight < 1.0:
			_apply_idle_pose()
		_walk.sample(gait_phase, height_m, swing_window_s)
		_walk.apply(walk_weight)
		var rot := Basis(Vector3.UP, yaw)
		for foot in 2:
			var neutral_world := world_pos + rot * (_foot_centers[foot] * height_m)
			var local_sole := _walk.sole(foot, _foot_centers[foot], height_m, stride_m)
			var goal := neutral_world.lerp(world_pos + rot * local_sole, walk_weight)
			var planted := walk_weight < 0.08 or _walk.planted(foot)
			if state == State.STOP_SWING and foot == _swing_support_foot:
				goal = Vector3(_swing_support_world.x, 0.0, _swing_support_world.z)
				planted = true
			last_goals[foot] = goal
			last_planted[foot] = planted
			ik.set_foot_goal(foot, true, goal, planted, true)
	elif state == State.STOP_SETTLE:
		var u := clampf(_settle_elapsed / maxf(_settle_dur, 0.001), 0.0, 1.0)
		_stop.sample(u, height_m, _lead_foot)
		_stop.apply(1.0)
		if _entry_blend > 0.001:
			_apply_entry_blend(smoothstep(0.0, 1.0, _entry_blend))
		var idle_tail := smoothstep(0.76, 1.0, u)
		if idle_tail > 0.001:
			_blend_toward_idle_upper(idle_tail)

		var trail_foot := 1 - _lead_foot
		var trail_s := _stop.trail_world_progress(u, _lead_foot)
		var trail_y := _stop.trail_lift(u, _lead_foot) * _settle_lift_scale * height_m
		var trail_xz := _trail_start_world.lerp(_trail_target_world, trail_s)
		var trail_goal := Vector3(trail_xz.x, trail_y, trail_xz.z)
		var trail_planted := u < 0.08 or u >= 0.92 or _stop.trail_planted(u, _lead_foot)
		if u >= 0.92:
			trail_goal.y = 0.0

		last_goals[_lead_foot] = Vector3(_lead_world.x, 0.0, _lead_world.z)
		last_planted[_lead_foot] = true
		last_goals[trail_foot] = trail_goal
		last_planted[trail_foot] = trail_planted
		ik.set_foot_goal(_lead_foot, true, last_goals[_lead_foot], true, true)
		ik.set_foot_goal(trail_foot, true, last_goals[trail_foot], trail_planted, true)
	else:
		_apply_idle_pose()
		var rot := Basis(Vector3.UP, yaw)
		for foot in 2:
			var goal := world_pos + rot * (_foot_centers[foot] * height_m)
			goal.y = 0.0
			last_goals[foot] = goal
			last_planted[foot] = true
			ik.set_foot_goal(foot, true, goal, true, false)

	if not _ik_physics_mode:
		sk.advance(delta)
	var solve := ik.get_last_solve()
	last_solved = solve.get("feet", [])


func _update_ik_sole_config() -> void:
	if is_equal_approx(height_m, _ik_height):
		return
	_ik_height = height_m
	var foot_len := 7.2 * (height_m / 50.0)
	var foot_w := 2.9 * (height_m / 50.0)
	ik.set_sole(foot_len, foot_w, _drop_ratio * height_m, 4)
	for foot in 2:
		var rest_ankle := rig.rest_point(rig.bones[Loader.LEGS[foot][2]])
		var center := _foot_centers[foot]
		var forward_offset := Vector2(center.x - rest_ankle.x, center.z - rest_ankle.z).length()
		ik.set_foot_rest(foot, _foot_frames[foot], forward_offset * height_m)


func _apply_idle_pose() -> void:
	var sk := rig.skeleton
	var hips: int = rig.bones["hips"]
	var hips_pose := sk.get_bone_global_rest(hips)
	var rig_to_rest := rig.rest_to_rig.affine_inverse()
	var breath := sin(_time * 2.1) * 0.002
	hips_pose.origin += rig_to_rest.basis * Vector3(0.0, -(0.014 + breath), 0.0)
	sk.set_bone_global_pose(hips, hips_pose)
	for index in 2:
		var leg: Array = Loader.LEGS[index]
		_turn_bone(leg[0], Vector3.RIGHT, -0.21)
		_turn_bone(leg[1], Vector3.RIGHT, 0.36)
		_point_arm_down("left" if index == 0 else "right")
	if rig.bones.has("chest"):
		_turn_bone("chest", Vector3.RIGHT, 0.06 + 0.025 * sin(_time * 2.1))


func _blend_toward_idle_upper(weight: float) -> void:
	var sk := rig.skeleton
	var current_rots := {}
	for key: String in rig.bones:
		var b: int = rig.bones[key]
		current_rots[b] = sk.get_bone_pose_rotation(b)
	var hips: int = rig.bones["hips"]
	var current_hip_pos := sk.get_bone_pose_position(hips)

	sk.reset_bone_poses()
	_apply_idle_pose()
	var idle_hip_pos := sk.get_bone_pose_position(hips)
	sk.set_bone_pose_position(hips, current_hip_pos.lerp(idle_hip_pos, weight))
	for key: String in rig.bones:
		var b: int = rig.bones[key]
		var idle_rot := sk.get_bone_pose_rotation(b)
		sk.set_bone_pose_rotation(b, (current_rots[b] as Quaternion).slerp(idle_rot, weight))


func _capture_bone_snapshot() -> void:
	var sk := rig.skeleton
	_entry_rots.clear()
	for key: String in rig.bones:
		var b: int = rig.bones[key]
		_entry_rots[b] = sk.get_bone_pose_rotation(b)
	_entry_hip_pos = sk.get_bone_pose_position(rig.bones["hips"])


func _apply_entry_blend(weight: float) -> void:
	var sk := rig.skeleton
	for b: int in _entry_rots:
		sk.set_bone_pose_rotation(b, sk.get_bone_pose_rotation(b).slerp(_entry_rots[b], weight))
	var hips: int = rig.bones["hips"]
	sk.set_bone_pose_position(hips, sk.get_bone_pose_position(hips).lerp(_entry_hip_pos, weight))


func _turn_bone(key: String, axis: Vector3, angle: float) -> void:
	var id: int = rig.bones[key]
	var pose := rig.skeleton.get_bone_global_pose(id)
	var rest_axis := (rig.rest_to_rig.basis.inverse() * axis).normalized()
	pose.basis = Basis(rest_axis, angle) * pose.basis
	rig.skeleton.set_bone_global_pose(id, pose)


func _point_arm_down(side: String) -> void:
	var upper := side + "UpperArm"
	var lower := side + "LowerArm"
	if not rig.bones.has(upper) or not rig.bones.has(lower):
		return
	var sk := rig.skeleton
	var upper_id: int = rig.bones[upper]
	var pose := sk.get_bone_global_pose(upper_id)
	var direction := (sk.get_bone_global_pose(rig.bones[lower]).origin - pose.origin).normalized()
	var side_x := signf(rig.rest_point(upper_id).x)
	var desired := Vector3(0.19 * side_x, -1.0, 0.12)
	var aim := (rig.rest_to_rig.basis.inverse() * desired).normalized()
	if not direction.is_zero_approx():
		pose.basis = Basis(Quaternion(direction, aim)) * pose.basis
		sk.set_bone_global_pose(upper_id, pose)
	_turn_bone(lower, Vector3.RIGHT, -0.10)


func _heading_vec() -> Vector3:
	return Vector3(sin(yaw), 0.0, cos(yaw))


func get_telemetry() -> Dictionary:
	var settle_u := clampf(_settle_elapsed / maxf(_settle_dur, 0.001), 0.0, 1.0) if state == State.STOP_SETTLE else (1.0 if state == State.IDLE else 0.0)
	var swing_u := clampf(_swing_elapsed / maxf(_swing_dur, 0.001), 0.0, 1.0) if state == State.STOP_SWING else 0.0
	var solved_l: Dictionary = last_solved[0] if last_solved.size() > 0 else {}
	var solved_r: Dictionary = last_solved[1] if last_solved.size() > 1 else {}
	return {
		"state": state,
		"height_m": height_m,
		"stride_m": stride_m,
		"world_pos": world_pos,
		"yaw": yaw,
		"gait_phase": gait_phase,
		"lead_foot": _lead_foot,
		"lead_world": _lead_world,
		"trail_start_world": _trail_start_world,
		"trail_target_world": _trail_target_world,
		"settle_u": settle_u,
		"settle_dur": _settle_dur,
		"carry_dist": _settle_carry_dist,
		"swing_u": swing_u,
		"swing_support_foot": _swing_support_foot,
		"swing_support_world": _swing_support_world,
		"foot_landed_pulse": _foot_landed_pulse,
		"left_goal": last_goals[0],
		"right_goal": last_goals[1],
		"left_planted": last_planted[0],
		"right_planted": last_planted[1],
		"left_solved_sole": solved_l.get("sole", last_goals[0]),
		"right_solved_sole": solved_r.get("sole", last_goals[1]),
		"left_reachable": bool(solved_l.get("reachable", true)),
		"right_reachable": bool(solved_r.get("reachable", true)),
		"left_grounded": bool(solved_l.get("grounded", true)),
		"right_grounded": bool(solved_r.get("grounded", true)),
	}
