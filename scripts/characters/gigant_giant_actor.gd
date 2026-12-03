extends Node3D
## Presents the sole L1 giant and publishes the contact contours used by this round.

signal foot_landed(foot: int, contact: Transform3D, length_m: float, width_m: float)
signal seated(contact: Transform3D, length_m: float, width_m: float)

const Loader = preload("res://scripts/characters/gigant_character_loader.gd")
const GbaWalk = preload("res://scripts/characters/gigant_gba_walk.gd")
const GbaWalkStop = preload("res://scripts/characters/gigant_gba_walk_stop.gd")

const BODY_FORWARD := Vector3.BACK
const SOLE_FRAME := Basis(Vector3.LEFT, Vector3.UP, Vector3.FORWARD)
const CONTACT_LAYER := 2
const FIRST_PERSON_HIDDEN_LAYER := 20
const GAIT_START_BLEND_RATE := 5.0  # Fully blended before the first swing at 50 m.
const GAIT_STOP_BLEND_RATE := 3.5
const GBA_REFERENCE_HEIGHT := 25.2
const FINGER_DIGITS := ["Index", "Middle", "Ring", "Little"]
const FINGER_SECTIONS := ["Proximal", "Intermediate", "Distal"]
const CORNERS := [
	Vector2(-0.30, -0.5), Vector2(0.30, -0.5), Vector2(0.50, -0.29), Vector2(0.50, 0.34),
	Vector2(0.37, 0.50), Vector2(-0.37, 0.50), Vector2(-0.50, 0.34), Vector2(-0.50, -0.29),
]

var rig: Loader.Rig
var ik: GigantFootIK
var contact_revision := 0
var collision_height_m := 0.0
var sitting_amount := 0.0
var visual_height_m := 50.0
var _previous_visual_height_m := 50.0
var _normalized_parent: SubViewport
var _silhouette_parent: SubViewport
var _skeleton_in_world := Transform3D.IDENTITY
var _mesh_shadow_modes: Dictionary[MeshInstance3D, int] = {}
var _first_person_bodies: Dictionary[MeshInstance3D, MeshInstance3D] = {}
var _first_person_eye_from_head := Vector3.ZERO
var _first_person := false
var _support_foot := -1
var _support_anchor := Vector3.ZERO
var _support_release := 0.0

var _distant: Loader.Rig
var _proxy_meshes: Array[MeshInstance3D] = []
var _proxy_full: Array[Mesh] = []
var _proxy_reduced: Array[Mesh] = []
var _proxy_full_detail := false
# Fraction of the vertical FOV occupied by the giant; hysteresis avoids
# switching the visible skin repeatedly during camera interpolation.
const PROXY_FULL_ENTER := 0.32
const PROXY_FULL_EXIT := 0.24
const HUMAN_S2_SHOW_PX := 5.0
const HUMAN_S2_HIDE_PX := 3.0
var _human_s2_visible := false
var _walk: GbaWalk
var _stop: GbaWalkStop
var _distant_walk: GbaWalk
var _distant_stop: GbaWalkStop
var _height: GigantTerrainHeight
var _authority: GigantWorldCore
var _tier: int = 0
var _origin: GigantFloatingOrigin
var _solved: Array = []
var _body: AnimatableBody3D
var _shapes: Array[CollisionShape3D] = []
var _contacts: Array[Dictionary] = [{}, {}, {}]
var _stance: Array[bool] = [false, false, false]
var _foot_centers: Array[Vector3] = []
var _foot_frames: Array[Basis] = []
var _drop_ratio := 0.0
var _foot_size := Vector2.ZERO
var _sit_size := Vector2.ZERO

var _gait := 0.0
var _gait_weight := 0.0
var _time := 0.0
var _breath_phase := 0.0
var _distant_time := 0.0
var _bound_feet := 0
var _ik_height := 0.0
var _solved_height := 0.0
var _solved_root := Vector3.ZERO

# Stop ("后脚靠前脚") state synced with C++ GigantGiantSimulation stop_phase.
var _action: int = GigantGiantSimulation.WALKING
var _was_moving := false
var _stop_phase: int = GigantGiantSimulation.STOP_NONE
var _stop_lead_foot := 0
var _stop_progress := 0.0
var _stop_support_foot := 0
var _stop_support_world := Vector3.ZERO
var _stop_lead_world := Vector3.ZERO
var _stop_trail_start_world := Vector3.ZERO
var _stop_trail_target_world := Vector3.ZERO
var _stop_settle_lift_scale := 1.0
var _has_posed := false

# Pose snapshot cross-fade across discontinuous transitions.
var _snap_rots: Dictionary = {}
var _snap_hip_pos := Vector3.ZERO
var _snap_blend := 0.0
var _snap_rate := 6.0

# Curved-walk turn cascade (head -> chest -> subtle inward bank; zero when straight).
var _prev_yaw := 0.0
var _yaw_initialized := false
var _yaw_rate := 0.0
var _turn_head_yaw := 0.0
var _turn_chest_yaw := 0.0
var _turn_lean := 0.0

# Damped micro-jolt impulse on foot landings and seating impact.
var _impact_jolt := 0.0
var _impact_jolt_vel := 0.0
var _impact_ready := false


func setup(world_height: GigantTerrainHeight, origin: GigantFloatingOrigin, paths: Array[String], authority: GigantWorldCore) -> void:
	_height = world_height
	_authority = authority
	_origin = origin
	rig = Loader.load_character(paths)
	for mesh: MeshInstance3D in rig.root.find_children("*", "MeshInstance3D", true, false):
		_mesh_shadow_modes[mesh] = mesh.cast_shadow
	rig.root.name = "DetailedGiant"
	add_child(rig.root)
	_distant = Loader.clone_visual_rig(rig)
	_distant.root.name = "DistantSilhouette"
	_distant.root.hide()
	var reductions := {}
	for mesh: MeshInstance3D in _distant.root.find_children("*", "MeshInstance3D", true, false):
		if mesh.mesh == null:
			continue
		var full := mesh.mesh
		if not reductions.has(full):
			reductions[full] = full if rig.source == "whitebox" else Loader.reduced_visual_mesh(full)
		_proxy_meshes.append(mesh)
		_proxy_full.append(full)
		_proxy_reduced.append(reductions[full])
		mesh.mesh = reductions[full]
		mesh.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(_distant.root)
	_walk = GbaWalk.new(rig)
	_stop = GbaWalkStop.new(rig)
	_distant_walk = GbaWalk.new(_distant)
	_distant_stop = GbaWalkStop.new(_distant)

	ik = GigantFootIK.new()
	ik.name = "FourPointFootIK"
	rig.skeleton.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
	rig.skeleton.add_child(ik)
	ik.set_terrain_height(_height)
	ik.set_world_core(authority)
	ik.modification_processed.connect(_capture_ik)
	for foot in 2:
		var leg: Array = Loader.LEGS[foot]
		var ankle: int = rig.bones[leg[2]]
		if ik.set_leg(foot, rig.bones[leg[0]], rig.bones[leg[1]], ankle):
			_bound_feet += 1
		var point := rig.rest_point(ankle)
		var toe := rig.rest_point(rig.bones[leg[3]]) if rig.bones.has(leg[3]) else point + BODY_FORWARD * 0.065
		var direction := Vector3(toe.x - point.x, 0, toe.z - point.z).normalized()
		if direction.is_zero_approx() or direction.dot(BODY_FORWARD) < 0.15:
			direction = BODY_FORWARD
		var rest_basis := (rig.rest_to_rig.basis * rig.skeleton.get_bone_global_rest(ankle).basis).orthonormalized()
		var foot_basis := Basis(direction.cross(Vector3.UP), Vector3.UP, -direction)
		_foot_frames.append(rest_basis.transposed() * foot_basis)
		_foot_centers.append(Vector3(point.x, 0.0, point.z) + direction * 0.52 * Vector2(toe.x - point.x, toe.z - point.z).length())
		_drop_ratio += maxf(point.y, 0.005) * 0.5

	_body = AnimatableBody3D.new()
	_body.name = "GiantContacts"
	_body.collision_layer = CONTACT_LAYER
	_body.collision_mask = 0
	_body.sync_to_physics = false
	add_child(_body)
	for index in 3:
		var shape := CollisionShape3D.new()
		shape.name = ["LeftSole", "RightSole", "Seat"][index]
		shape.disabled = true
		_body.add_child(shape)
		_shapes.append(shape)
	_origin.origin_shifted.connect(_on_origin_shifted)
	_on_origin_shifted(Vector3.ZERO)


func _on_origin_shifted(offset: Vector3) -> void:
	ik.set_origin_global(_origin.get_origin_chunk_x(), _origin.get_origin_chunk_z(), _origin.get_origin_offset())
	# advance() defers the IK solve to after this shift, so the goals it is about to
	# use and the model-to-world override must follow the nodes into the new frame.
	ik.shift_local_frame(offset)
	_skeleton_in_world.origin += offset
	_solved_root += offset
	_support_anchor += offset
	_stop_support_world += offset
	_stop_lead_world += offset
	_stop_trail_start_world += offset
	_stop_trail_target_world += offset
	for foot: Dictionary in _solved:
		if foot.get("solved", false):
			foot["sole"] = foot["sole"] + offset
	for contact: Dictionary in _contacts:
		if not contact.is_empty():
			var frame: Transform3D = contact["frame"]
			frame.origin += offset
			contact["frame"] = frame


func _capture_ik() -> void:
	_solved = ik.get_last_solve()["feet"]
	_solved_height = visual_height_m
	_solved_root = global_position
	# The shadow/low-detail caster follows the final S0 pose, including IK.
	if rig.root.visible and _distant.root.visible:
		for i in rig.skeleton.get_bone_count():
			_distant.skeleton.set_bone_pose_position(i, rig.skeleton.get_bone_pose_position(i))
			_distant.skeleton.set_bone_pose_rotation(i, rig.skeleton.get_bone_pose_rotation(i))
			_distant.skeleton.set_bone_pose_scale(i, rig.skeleton.get_bone_pose_scale(i))


func get_ik_bindings() -> int:
	return _bound_feet


func prepare_first_person() -> void:
	var head: int = rig.bones["head"]
	var head_rest := rig.rest_to_rig * rig.skeleton.get_bone_global_rest(head)
	var eye := head_rest.origin + Vector3.UP * 0.055
	if rig.bones.has("leftEye") and rig.bones.has("rightEye"):
		eye = rig.rest_point(rig.bones["leftEye"]).lerp(rig.rest_point(rig.bones["rightEye"]), 0.5)
	# Look down past the chest from just in front of the eye joints.
	_first_person_eye_from_head = head_rest.affine_inverse() * (eye + BODY_FORWARD * 0.10)
	for original in _mesh_shadow_modes:
		var body_mesh := Loader.first_person_mesh(original, rig)
		if body_mesh == original.mesh:
			continue
		# Camera culling leaves the full mesh available to the light.
		original.layers = 1 << (FIRST_PERSON_HIDDEN_LAYER - 1)
		if body_mesh == null:
			continue
		var body := MeshInstance3D.new()
		body.name = "FirstPersonBody"
		body.mesh = body_mesh
		body.skin = original.skin
		body.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		body.hide()
		original.add_child(body)
		body.skeleton = body.get_path_to(rig.skeleton)
		_first_person_bodies[original] = body


func set_first_person(enabled: bool) -> void:
	_first_person = enabled
	for body in _first_person_bodies.values():
		body.visible = enabled
	if enabled:
		_sync_first_person_blend_shapes()


func _sync_first_person_blend_shapes() -> void:
	for original in _first_person_bodies:
		var body := _first_person_bodies[original]
		for shape in body.get_blend_shape_count():
			body.set_blend_shape_value(shape, original.get_blend_shape_value(shape))


## The animated eye in unit-height rig coordinates, independent of render space.
func first_person_eye() -> Vector3:
	var head_pose := rig.skeleton.get_bone_global_pose(rig.bones["head"])
	return rig.rest_to_rig * head_pose * _first_person_eye_from_head


func commit_collision(profile: Dictionary, revision: int) -> void:
	var height_m := float(profile["height_m"])
	var foot_size := Vector2(profile["foot_width_m"], profile["foot_length_m"])
	var sit_size := Vector2(profile["seat_width_m"], profile["seat_length_m"])
	var replacements: Array[ConvexPolygonShape3D] = [
		_make_contact_shape(foot_size), _make_contact_shape(foot_size), _make_contact_shape(sit_size),
	]
	# Prepare all resources, then replace the shapes in this physics step before
	# contacts are read. The body carries no interpolated model scale.
	for index in 3:
		_shapes[index].shape = replacements[index]
	collision_height_m = height_m
	_foot_size = foot_size
	_sit_size = sit_size
	contact_revision = revision
	_ik_height = 0.0


func _make_contact_shape(size: Vector2) -> ConvexPolygonShape3D:
	var shape := ConvexPolygonShape3D.new()
	var points := PackedVector3Array()
	for corner: Vector2 in CORNERS:
		for y: float in [-0.09, 0.20]:
			points.append(Vector3(corner.x * size.x, y, corner.y * size.y))
	shape.points = points
	return shape


func set_render_spaces(foreground: SubViewport, silhouette: SubViewport) -> void:
	if foreground != _normalized_parent:
		_normalized_parent = foreground
		rig.root.reparent(foreground if foreground else self, false)
		rig.root.transform = Transform3D.IDENTITY
		for mesh in _mesh_shadow_modes:
			mesh.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if foreground else _mesh_shadow_modes[mesh]
		rig.root.reset_physics_interpolation()
	if silhouette != _silhouette_parent:
		_silhouette_parent = silhouette
		_distant.root.reparent(silhouette if silhouette else self, false)
		_distant.root.transform = Transform3D.IDENTITY
		_distant.root.reset_physics_interpolation()


func interpolated_visual_height() -> float:
	return lerpf(_previous_visual_height_m, visual_height_m, Engine.get_physics_interpolation_fraction())


func _set_proxy_detail(full_detail: bool) -> void:
	if full_detail == _proxy_full_detail:
		return
	_proxy_full_detail = full_detail
	for i in _proxy_meshes.size():
		_proxy_meshes[i].mesh = _proxy_full[i] if full_detail else _proxy_reduced[i]


func _proxy_screen_fraction(observer_at: Vector3, vertical_fov: float, height_m: float) -> float:
	if not observer_at.is_finite():
		return 0.0
	var to_base := global_position - observer_at
	var to_top := to_base + Vector3.UP * height_m
	return to_base.angle_to(to_top) / deg_to_rad(maxf(vertical_fov, 1.0))


## Conservative visual extent (skin, turn, stride and crouch), in the
## interpolated main camera's view space. The terrain remains on its own budget.
func human_actor_far(view: Transform3D, vertical_fov: float, aspect: float) -> float:
	if not rig.root.visible and not _distant.root.visible:
		return 0.0
	var h := interpolated_visual_height()
	var shape := rig.normalized_bounds
	# Allow horizontal motion of arms/feet and small IK excursions.
	shape = shape.grow(0.26)
	var location := get_global_transform_interpolated()
	var body := Transform3D(location.basis.scaled(Vector3.ONE * h), location.origin)
	var to_view := view.affine_inverse() * body
	var tan_half_y := tan(deg_to_rad(vertical_fov * 0.5))
	var tan_half_x := tan_half_y * aspect
	var depth := 0.0
	var outside_all := 31
	for i in 8:
		var point := to_view * shape.get_endpoint(i)
		var z := -point.z
		depth = maxf(depth, z)
		var outside := 0
		if z <= 0.06:
			outside |= 1
		if point.x < -z * tan_half_x:
			outside |= 2
		if point.x > z * tan_half_x:
			outside |= 4
		if point.y < -z * tan_half_y:
			outside |= 8
		if point.y > z * tan_half_y:
			outside |= 16
		outside_all &= outside
	if outside_all != 0:
		return 0.0
	return depth + maxf(8.0, h * 0.02)


func present(state: Dictionary, delta: float, observer_at := Vector3.INF,
		observer_fov := 70.0, observer_pixels := 0.0) -> void:
	var location: Dictionary = state["position"]
	global_position = _origin.local_from_global(location["chunk_x"], location["chunk_z"], location["offset"])
	rotation.y = state["yaw_radians"]
	_update_turn_dynamics(rotation.y, delta)
	_update_impact_jolt(delta)

	var mode := int(state["simulation"])
	sitting_amount = _sit_amount(state)
	_previous_visual_height_m = visual_height_m
	visual_height_m = float(state["visual_scale"]) * 50.0
	var height_m := visual_height_m
	var screen_fraction := _proxy_screen_fraction(observer_at, observer_fov, height_m)
	var s2_threshold := HUMAN_S2_HIDE_PX if _human_s2_visible else HUMAN_S2_SHOW_PX
	_human_s2_visible = screen_fraction * observer_pixels >= s2_threshold
	var was_proxy_visible := _distant.root.visible
	rig.root.visible = mode == GigantGiantSimulation.S0
	_distant.root.visible = mode != GigantGiantSimulation.S2 or _human_s2_visible
	var cast_mode := (GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY
			if rig.root.visible and not _silhouette_parent else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF)
	for mesh: MeshInstance3D in _proxy_meshes:
		if mesh.cast_shadow != cast_mode:
			mesh.cast_shadow = cast_mode
	var detail_threshold := PROXY_FULL_EXIT if _proxy_full_detail else PROXY_FULL_ENTER
	_set_proxy_detail(mode == GigantGiantSimulation.S1 and not _silhouette_parent
			and screen_fraction >= detail_threshold)
	var breath_scale := clampf(log(maxf(height_m, 50.0) / 50.0) / log(64.0), 0.0, 1.0)
	_time += delta
	_breath_phase = fposmod(_breath_phase + delta * lerpf(1.45, 0.85, breath_scale), TAU)

	var next_action := int(state["action"])
	var moving: bool = state["moving"]
	var next_stop_phase := int(state.get("stop_phase", GigantGiantSimulation.STOP_NONE))
	var next_stop_lead := int(state.get("stop_lead_foot", 0))
	var next_stop_progress := float(state.get("stop_progress", 0.0))
	var next_stop_carry := float(state.get("stop_carry_distance_m", 0.0))
	var state_changed := next_stop_phase != _stop_phase or next_action != _action
	var swing_window_s := float(state["swing_window_s"])
	var stride := float(state["visual_stride_m"])
	_gait = state["gait_phase"]
	_tier = state["tier"]

	if mode == GigantGiantSimulation.S0:
		rig.root.scale = Vector3.ONE * (1.0 if _normalized_parent else height_m)
		if _normalized_parent:
			rig.root.rotation.y = rotation.y
		_skeleton_in_world = (global_transform * Transform3D(Basis.from_scale(Vector3.ONE * height_m),
				Vector3.ZERO)) * rig.rest_to_rig
		ik.set_world_transform_override(_normalized_parent != null, _skeleton_in_world)
		_walk.sample(_gait, height_m, swing_window_s)
		_handle_state_transitions(next_action, moving, next_stop_phase, next_stop_lead,
				next_stop_carry, height_m, stride)
	else:
		_stop_phase = next_stop_phase
		_stop_lead_foot = next_stop_lead
		_action = next_action
		_was_moving = moving

	_stop_progress = next_stop_progress
	if _snap_blend > 0.0:
		_snap_blend = move_toward(_snap_blend, 0.0, delta * _snap_rate)

	if next_action != GigantGiantSimulation.WALKING:
		_gait_weight = 0.0
	elif _stop_phase != GigantGiantSimulation.STOP_NONE:
		_gait_weight = 1.0 if _stop_phase == GigantGiantSimulation.STOP_SWING else 0.0
	else:
		var blend_rate := GAIT_START_BLEND_RATE if moving else GAIT_STOP_BLEND_RATE
		_gait_weight = move_toward(_gait_weight, float(moving), delta * blend_rate)

	if mode == GigantGiantSimulation.S0:
		var authored := _pose(rig, state, _walk, _stop, true)
		_update_support_lock(state, height_m, stride, delta)
		_aim_feet(state, height_m, stride, authored)
		rig.skeleton.advance(delta)
		_has_posed = true
		_update_contacts()
		_impact_ready = true
	else:
		_clear_contacts()
		_impact_ready = false

	if _distant.root.visible:
		_distant.root.scale = Vector3.ONE * (1.0 if _silhouette_parent else height_m)
		if _silhouette_parent:
			_distant.root.rotation.y = rotation.y
		# S0 copies the finalized pose in the modifier callback. Beyond it
		# the proxy uses the cheaper pose path, without changing simulation.
		if mode != GigantGiantSimulation.S0:
			_distant_time += delta
			var pose_interval := 0.12 if mode == GigantGiantSimulation.S2 else 0.08
			if _distant_time >= pose_interval or state_changed or _proxy_full_detail or not was_proxy_visible:
				_distant_walk.sample(_gait, height_m, swing_window_s)
				_pose(_distant, state, _distant_walk, _distant_stop, false)
				_distant_time = 0.0
		else:
			_distant_time = 0.08


func _handle_state_transitions(next_action: int, moving: bool, next_stop_phase: int,
		next_stop_lead: int, next_stop_carry: float, height_m: float, stride: float) -> void:
	if _has_posed:
		if next_action != _action:
			_capture_pose_snapshot(5.5)
		elif _stop_phase != GigantGiantSimulation.STOP_NONE and next_stop_phase == GigantGiantSimulation.STOP_NONE and moving:
			_capture_pose_snapshot(7.0)
		elif not _was_moving and moving and _gait_weight < 0.99:
			_capture_pose_snapshot(7.0)
		elif next_stop_phase == GigantGiantSimulation.STOP_SETTLE and _stop_phase != GigantGiantSimulation.STOP_SETTLE and _stop_phase != GigantGiantSimulation.STOP_SWING:
			_capture_pose_snapshot(9.5)

	if next_stop_phase != _stop_phase or (next_stop_phase != GigantGiantSimulation.STOP_NONE and next_stop_lead != _stop_lead_foot):
		if next_stop_phase == GigantGiantSimulation.STOP_SWING:
			_stop_support_foot = 1 - next_stop_lead
			_stop_support_world = _current_sole_world(_stop_support_foot, height_m, stride)
		elif next_stop_phase == GigantGiantSimulation.STOP_SETTLE:
			var trail_foot := 1 - next_stop_lead
			_stop_lead_world = _current_sole_world(next_stop_lead, height_m, stride)
			_stop_trail_start_world = _current_sole_world(trail_foot, height_m, stride)
			var rot := Basis(Vector3.UP, rotation.y)
			var lead_neutral := _foot_centers[next_stop_lead] * height_m
			var trail_neutral := _foot_centers[trail_foot] * height_m
			var stance_sep := rot * Vector3(trail_neutral.x - lead_neutral.x, 0.0, trail_neutral.z - lead_neutral.z)
			_stop_trail_target_world = _stop_lead_world + stance_sep
			_stop_trail_target_world.y = _ground_at(_stop_trail_target_world)
			_stop.sample(0.0, height_m, next_stop_lead)
			var actual_span := Vector2(_stop_trail_target_world.x - _stop_trail_start_world.x,
					_stop_trail_target_world.z - _stop_trail_start_world.z).length()
			var baked_half := maxf(_stop.baked_walk_half_travel(), 0.01)
			var ref_span := maxf(next_stop_carry * 1.9, baked_half)
			_stop_settle_lift_scale = clampf(actual_span / ref_span, 0.45, 1.35)
		elif _stop_phase == GigantGiantSimulation.STOP_SETTLE and next_action == GigantGiantSimulation.WALKING and not moving:
			_gait_weight = 0.0

	_action = next_action
	_was_moving = moving
	_stop_phase = next_stop_phase
	_stop_lead_foot = next_stop_lead


func _current_sole_world(foot: int, height_m: float, stride: float) -> Vector3:
	if _solved.size() > foot:
		var solved_foot: Dictionary = _solved[foot]
		var sole: Variant = solved_foot.get("sole", Vector3.INF)
		if bool(solved_foot.get("solved", false)) and sole is Vector3 and (sole as Vector3).is_finite():
			var p: Vector3 = sole
			if Vector2(p.x - global_position.x, p.z - global_position.z).length() <= height_m * 0.55:
				p.y = _ground_at(p)
				return p
	var fallback := to_global(_walk.sole(foot, _foot_centers[foot], height_m, stride))
	fallback.y = _ground_at(fallback)
	return fallback


func _sit_amount(state: Dictionary) -> float:
	var progress := float(state["action_progress"])
	if state["action"] == GigantGiantSimulation.SITTING:
		return smoothstep(0.0, 1.0, progress)
	if state["action"] == GigantGiantSimulation.RISING:
		return 1.0 - smoothstep(0.0, 1.0, progress)
	return 0.0


func _pose(target: Loader.Rig, state: Dictionary, walk: GbaWalk, stop: GbaWalkStop, detailed: bool) -> bool:
	var sk := target.skeleton
	var animation := "idle"
	if state["action"] == GigantGiantSimulation.SITTING:
		animation = "sit"
	elif state["action"] == GigantGiantSimulation.RISING:
		animation = "rise"
	elif _stop_phase == GigantGiantSimulation.STOP_SETTLE or (_gait_weight > 0.15 and state["action"] == GigantGiantSimulation.WALKING):
		animation = "walk"
	if target.clips.has(animation):
		var clip: StringName = target.clips[animation]
		if target.player.assigned_animation != clip or not target.player.is_playing():
			sk.reset_bone_poses()
			target.player.play(clip)
		var length := target.player.get_animation(clip).length
		var fraction := float(state["action_progress"])
		if animation == "walk":
			fraction = _gait
		elif animation == "idle" and length > 0.0:
			fraction = fposmod(_time, length) / length
		var t := minf(fraction * length, maxf(0.0, length - 0.0001))
		target.player.seek(t, true)
		if detailed and _first_person:
			_sync_first_person_blend_shapes()
		var hips: int = target.bones["hips"]
		var hip_pose := sk.get_bone_pose_position(hips)
		var hip_rest := sk.get_bone_rest(hips).origin
		sk.set_bone_pose_position(hips, Vector3(hip_rest.x, hip_pose.y, hip_rest.z))
		return true
	if target.player != null and target.player.is_playing():
		target.player.stop()

	var height_m := visual_height_m
	sk.reset_bone_poses()

	if state["action"] == GigantGiantSimulation.WALKING and _stop_phase == GigantGiantSimulation.STOP_SETTLE:
		stop.sample(_stop_progress, height_m, _stop_lead_foot)
		stop.apply(1.0)
		var idle_tail := smoothstep(0.76, 1.0, _stop_progress)
		if idle_tail > 0.001:
			_blend_toward_idle_upper(target, state, height_m, idle_tail, detailed)
	elif state["action"] == GigantGiantSimulation.WALKING and _gait_weight >= 1.0:
		walk.apply(1.0)
	else:
		_apply_idle_sit_pose(target, state, height_m, detailed)
		if state["action"] == GigantGiantSimulation.WALKING and _gait_weight > 0.0:
			walk.apply(smoothstep(0.0, 1.0, _gait_weight))

	if detailed:
		_apply_turn_and_jolt(target, state, height_m)
		if _snap_blend > 0.001 and not _snap_rots.is_empty():
			_apply_pose_snapshot(target, smoothstep(0.0, 1.0, _snap_blend))
		if state["action"] == GigantGiantSimulation.WALKING and _stop_phase == GigantGiantSimulation.STOP_SETTLE:
			var cushion := 1.0 - smoothstep(0.45, 1.0, _stop_progress)
			if cushion > 0.001:
				var hips: int = target.bones["hips"]
				var hips_pose := sk.get_bone_global_pose(hips)
				var rig_to_rest := target.rest_to_rig.affine_inverse()
				hips_pose.origin += rig_to_rest.basis * Vector3(0.0, -0.024 * cushion, 0.0)
				sk.set_bone_global_pose(hips, hips_pose)
	return false


func _apply_idle_sit_pose(target: Loader.Rig, state: Dictionary, height_m: float, detailed: bool) -> void:
	var sk := target.skeleton
	var hips: int = target.bones["hips"]
	var hips_pose := sk.get_bone_global_rest(hips)
	var rig_to_rest := target.rest_to_rig.affine_inverse()
	var rest_height := target.rest_point(hips).y

	var breath := sin(_breath_phase)
	var action := int(state["action"])
	var progress := float(state["action_progress"])
	var transition_arc := sin(PI * clampf(progress, 0.0, 1.0)) if action != GigantGiantSimulation.WALKING else 0.0
	var idle_weight := clampf((1.0 - _gait_weight) * (1.0 - sitting_amount), 0.0, 1.0)
	var turn_calm := 1.0 - clampf(absf(_yaw_rate) * 1.5, 0.0, 1.0)
	var calm_idle := idle_weight * turn_calm
	var contra := (sin(_time * 0.42 + 0.5) * 0.72 + sin(_time * 0.19) * 0.28) * calm_idle

	var seat_height := -target.seat_from_hips.y
	if sitting_amount > 0.0:
		var support := to_global((target.seat_from_hips + Vector3(0.0, 0.0, -0.04)) * height_m)
		seat_height += (_ground_at(support) - global_position.y) / height_m

	var breath_amp := 0.0030 * calm_idle + 0.0018 * (1.0 - calm_idle)
	var down := lerpf(0.015 + breath * breath_amp, rest_height - seat_height, sitting_amount)
	var hip_back := -0.040 * sitting_amount - (0.014 * transition_arc if action == GigantGiantSimulation.SITTING else 0.008 * transition_arc)
	hips_pose.origin += rig_to_rest.basis * Vector3(contra * 0.008, -down, hip_back)
	sk.set_bone_global_pose(hips, hips_pose)

	if contra != 0.0:
		_turn_bone(target, "hips", Vector3.BACK, contra * 0.014)
		_turn_bone(target, "hips", Vector3.UP, contra * 0.012)

	for index in 2:
		var leg: Array = Loader.LEGS[index]
		_turn_bone(target, leg[0], Vector3.RIGHT, lerpf(-0.21, -1.56, sitting_amount))
		_turn_bone(target, leg[1], Vector3.RIGHT, lerpf(0.36, 0.34, sitting_amount))

	var torso_arc := (0.20 if action == GigantGiantSimulation.SITTING else 0.26) * transition_arc
	var idle_pitch := 0.048 + 0.022 * breath
	var sit_pitch := -0.042 + 0.015 * breath
	var torso_pitch := lerpf(idle_pitch, sit_pitch, sitting_amount) + torso_arc
	_turn_chain_split(target, ["spine", "chest", "upperChest"], [0.35, 0.45, 0.20], Vector3.RIGHT, torso_pitch)
	if contra != 0.0:
		_turn_chain_split(target, ["spine", "chest", "upperChest"], [0.30, 0.45, 0.25], Vector3.BACK, -contra * 0.015)

	if detailed:
		var head_yaw := (sin(_time * 0.31 + 0.7) * 0.045 + sin(_time * 0.13) * 0.025) * calm_idle
		var head_pitch := (sin(_time * 0.23 + 1.2) * 0.022 - 0.020 * breath) * calm_idle - torso_arc * 0.45
		if absf(head_yaw) > 0.0001:
			_turn_chain_split(target, ["neck", "head"], [0.35, 0.65], Vector3.UP, head_yaw)
		if absf(head_pitch) > 0.0001:
			_turn_chain_split(target, ["neck", "head"], [0.35, 0.65], Vector3.RIGHT, head_pitch)

	var finger_curl := lerpf(0.28, 0.38, sitting_amount)
	for side: String in ["left", "right"]:
		_pose_arm_idle_sit(target, side, breath, transition_arc, sitting_amount)
		if detailed:
			_pose_fingers(target, side, finger_curl)


func _blend_toward_idle_upper(target: Loader.Rig, state: Dictionary, height_m: float, weight: float, detailed: bool) -> void:
	var sk := target.skeleton
	var current_rots := {}
	for key: String in target.bones:
		var bone: int = target.bones[key]
		current_rots[bone] = sk.get_bone_pose_rotation(bone)
	var hips: int = target.bones["hips"]
	var current_hip_pos := sk.get_bone_pose_position(hips)

	sk.reset_bone_poses()
	_apply_idle_sit_pose(target, state, height_m, detailed)
	var idle_hip_pos := sk.get_bone_pose_position(hips)
	sk.set_bone_pose_position(hips, current_hip_pos.lerp(idle_hip_pos, weight))
	for key: String in target.bones:
		var bone: int = target.bones[key]
		var idle_rot := sk.get_bone_pose_rotation(bone)
		sk.set_bone_pose_rotation(bone, (current_rots[bone] as Quaternion).slerp(idle_rot, weight))


func _pose_arm_idle_sit(target: Loader.Rig, side: String, breath: float, transition_arc: float, sit: float) -> void:
	var upper := side + "UpperArm"
	var lower := side + "LowerArm"
	if not target.bones.has(upper) or not target.bones.has(lower):
		return
	var sk := target.skeleton
	var upper_id: int = target.bones[upper]
	var side_x := signf(target.rest_point(upper_id).x)
	var shoulder := side + "Shoulder"
	if target.bones.has(shoulder):
		_turn_bone(target, shoulder, Vector3.BACK, side_x * (-0.035 * (1.0 - sit) - 0.02 * transition_arc))
	var pose := sk.get_bone_global_pose(upper_id)
	var direction := (sk.get_bone_global_pose(target.bones[lower]).origin - pose.origin).normalized()
	var desired := Vector3(
		(0.18 - 0.04 * sit) * side_x,
		-1.0 + 0.34 * sit - 0.08 * transition_arc,
		0.08 + 0.56 * sit + 0.16 * transition_arc + 0.018 * breath
	)
	var aim := (target.rest_to_rig.basis.inverse() * desired).normalized()
	if not direction.is_zero_approx():
		pose.basis = Basis(Quaternion(direction, aim)) * pose.basis
		sk.set_bone_global_pose(upper_id, pose)
	var elbow_bend := lerpf(-0.20 - 0.03 * breath, -0.44, sit) - 0.18 * transition_arc
	_turn_bone(target, lower, Vector3.RIGHT, elbow_bend)


func _pose_fingers(target: Loader.Rig, side: String, curl: float) -> void:
	var lower_key := side + "LowerArm"
	var hand_key := side + "Hand"
	if not target.bones.has(lower_key) or not target.bones.has(hand_key):
		return
	var sk := target.skeleton
	var hips_pos := target.rest_to_rig * sk.get_bone_global_pose(target.bones["hips"]).origin
	var lower_pos := target.rest_to_rig * sk.get_bone_global_pose(target.bones[lower_key]).origin
	var hand_pos := target.rest_to_rig * sk.get_bone_global_pose(target.bones[hand_key]).origin
	var finger_dir := (hand_pos - lower_pos).normalized()
	var inward := Vector3(signf(hips_pos.x - hand_pos.x), 0.0, 0.0)
	var curl_axis := finger_dir.cross(inward).normalized()
	if curl_axis.length_squared() < 0.1:
		return
	for digit: String in FINGER_DIGITS:
		for s_idx in FINGER_SECTIONS.size():
			var key: String = side + digit + FINGER_SECTIONS[s_idx]
			if target.bones.has(key):
				_turn_bone(target, key, curl_axis, curl * (0.45 + 0.25 * float(s_idx)))


func _apply_turn_and_jolt(target: Loader.Rig, state: Dictionary, height_m: float) -> void:
	var walking := int(state["action"]) == GigantGiantSimulation.WALKING
	if walking and _gait_weight > 0.01:
		var active_w := smoothstep(0.0, 1.0, _gait_weight)
		if absf(_turn_chest_yaw) > 0.0001:
			_turn_chain_split(target, ["spine", "chest", "upperChest"], [0.30, 0.45, 0.25], Vector3.UP, _turn_chest_yaw * active_w)
		if absf(_turn_head_yaw) > 0.0001:
			_turn_chain_split(target, ["neck", "head"], [0.35, 0.65], Vector3.UP, _turn_head_yaw * active_w)
		if absf(_turn_lean) > 0.0001:
			_turn_chain_split(target, ["hips", "spine", "chest"], [0.35, 0.35, 0.30], Vector3.BACK, -_turn_lean * active_w)

	if _impact_ready and absf(_impact_jolt) > 0.0005:
		var sk := target.skeleton
		var hips: int = target.bones["hips"]
		var hips_pose := sk.get_bone_global_pose(hips)
		var rig_to_rest := target.rest_to_rig.affine_inverse()
		hips_pose.origin += rig_to_rest.basis * Vector3(0.0, -_impact_jolt * 0.0085, 0.0)
		sk.set_bone_global_pose(hips, hips_pose)
		_turn_chain_split(target, ["spine", "chest", "upperChest"], [0.35, 0.45, 0.20], Vector3.RIGHT, _impact_jolt * 0.022)
		_turn_chain_split(target, ["neck", "head"], [0.35, 0.65], Vector3.RIGHT, -_impact_jolt * 0.014)


func _update_turn_dynamics(yaw: float, delta: float) -> void:
	if not _yaw_initialized or delta <= 0.0001:
		_prev_yaw = yaw
		_yaw_initialized = true
		return
	var diff := angle_difference(_prev_yaw, yaw)
	_prev_yaw = yaw
	var instant_rate := clampf(diff / delta, -2.0, 2.0) if absf(diff) < 1.5 else 0.0
	_yaw_rate = lerpf(_yaw_rate, instant_rate, minf(delta * 10.0, 1.0))
	var ratio := maxf(collision_height_m, 50.0) / GBA_REFERENCE_HEIGHT
	var sway_scale := clampf(pow(3.5 / ratio, 0.62), 0.30, 1.0)
	var target_head := clampf(_yaw_rate * 0.18, -0.24, 0.24)
	var target_chest := clampf(_yaw_rate * 0.09, -0.12, 0.12)
	var target_lean := clampf(_yaw_rate * 0.055 * sway_scale, -0.075, 0.075)
	_turn_head_yaw = lerpf(_turn_head_yaw, target_head, minf(delta * 9.0, 1.0))
	_turn_chest_yaw = lerpf(_turn_chest_yaw, target_chest, minf(delta * 7.5, 1.0))
	_turn_lean = lerpf(_turn_lean, target_lean, minf(delta * 7.0, 1.0))


func _update_impact_jolt(delta: float) -> void:
	if delta <= 0.0:
		return
	var force := -_impact_jolt * 88.0 - _impact_jolt_vel * 14.0
	_impact_jolt_vel += force * delta
	_impact_jolt = clampf(_impact_jolt + _impact_jolt_vel * delta, -0.4, 1.0)


func _trigger_impact_impulse(strength: float) -> void:
	if _impact_ready:
		_impact_jolt_vel += strength * 9.5


func _capture_pose_snapshot(rate: float) -> void:
	if rig == null or rig.skeleton == null:
		return
	var sk := rig.skeleton
	_snap_rots.clear()
	for key: String in rig.bones:
		var bone: int = rig.bones[key]
		_snap_rots[bone] = sk.get_bone_pose_rotation(bone)
	_snap_hip_pos = sk.get_bone_pose_position(rig.bones["hips"])
	_snap_blend = 1.0
	_snap_rate = rate


func _apply_pose_snapshot(target: Loader.Rig, weight: float) -> void:
	var sk := target.skeleton
	for bone: int in _snap_rots:
		sk.set_bone_pose_rotation(bone, sk.get_bone_pose_rotation(bone).slerp(_snap_rots[bone] as Quaternion, weight))
	var hips: int = target.bones["hips"]
	sk.set_bone_pose_position(hips, sk.get_bone_pose_position(hips).lerp(_snap_hip_pos, weight))


func _turn_chain_split(target: Loader.Rig, keys: Array[String], weights: Array[float], axis: Vector3, angle: float) -> void:
	if absf(angle) <= 0.00001:
		return
	var total := 0.0
	for i in keys.size():
		if target.bones.has(keys[i]):
			total += weights[i]
	if total <= 0.0:
		return
	for i in keys.size():
		if target.bones.has(keys[i]):
			_turn_bone(target, keys[i], axis, angle * (weights[i] / total))


func _turn_bone(target: Loader.Rig, key: String, axis: Vector3, angle: float) -> void:
	var id: int = target.bones[key]
	var pose := target.skeleton.get_bone_global_pose(id)
	var rest_axis := (target.rest_to_rig.basis.inverse() * axis).normalized()
	pose.basis = Basis(rest_axis, angle) * pose.basis
	target.skeleton.set_bone_global_pose(id, pose)


func _update_support_lock(state: Dictionary, height_m: float, stride: float, delta: float) -> void:
	if not state["moving"] or _stop_phase != GigantGiantSimulation.STOP_NONE or state["attack_locked"]:
		_support_foot = -1
		return
	var swing := _walk.apex_foot()
	if swing >= 0 and 1 - swing != _support_foot:
		_support_foot = 1 - swing
		_support_anchor = _current_sole_world(_support_foot, height_m, stride)
		_support_release = 0.0
	if _support_foot != -1 and not _walk.planted(_support_foot):
		_support_release += delta / 0.10
		if _support_release >= 1.0:
			_support_foot = -1


func _aim_feet(state: Dictionary, height_m: float, stride: float, authored: bool) -> void:
	if not is_equal_approx(height_m, _ik_height):
		_ik_height = height_m
		var visual_factor := height_m / maxf(collision_height_m, 1.0)
		ik.set_sole(_foot_size.y * visual_factor, _foot_size.x * visual_factor, _drop_ratio * height_m, 4)
		for foot in 2:
			var rest_ankle := rig.rest_point(rig.bones[Loader.LEGS[foot][2]])
			var center := _foot_centers[foot]
			var forward_offset := Vector2(center.x - rest_ankle.x, center.z - rest_ankle.z).length()
			ik.set_foot_rest(foot, _foot_frames[foot], forward_offset * height_m)

	var walking_action := int(state["action"]) == GigantGiantSimulation.WALKING
	if authored:
		for foot in 2:
			var held := foot == _support_foot and _support_release == 0.0
			ik.set_foot_goal(foot, held, _support_anchor if held else Vector3.ZERO, held, true)
		return

	if walking_action and _stop_phase == GigantGiantSimulation.STOP_SETTLE:
		var u := clampf(_stop_progress, 0.0, 1.0)
		var lead_goal := Vector3(_stop_lead_world.x, _ground_at(_stop_lead_world), _stop_lead_world.z)
		ik.set_foot_goal(_stop_lead_foot, true, lead_goal, true, true)

		var trail_foot := 1 - _stop_lead_foot
		var trail_s := _stop.trail_world_progress(u, _stop_lead_foot)
		var trail_lift_y := 0.0 if u >= 0.92 else _stop.trail_lift(u, _stop_lead_foot) * _stop_settle_lift_scale * height_m
		var trail_xz := _stop_trail_start_world.lerp(_stop_trail_target_world, trail_s)
		# Keep trailing sole reachable during push-off and if terrain/city collision stopped root carry early.
		var local_trail := to_local(trail_xz)
		local_trail.z = clampf(local_trail.z, -height_m * 0.138, height_m * 0.22)
		trail_xz = to_global(local_trail)
		var trail_goal := Vector3(trail_xz.x, _ground_at(trail_xz) + trail_lift_y, trail_xz.z)
		var trail_planted := u < 0.08 or u >= 0.92 or _stop.trail_planted(u, _stop_lead_foot)
		ik.set_foot_goal(trail_foot, true, trail_goal, trail_planted, true)
		return

	if walking_action and _stop_phase == GigantGiantSimulation.STOP_SWING:
		for foot in 2:
			if foot == _stop_support_foot:
				var sup_goal := Vector3(_stop_support_world.x, _ground_at(_stop_support_world), _stop_support_world.z)
				ik.set_foot_goal(foot, true, sup_goal, true, true)
			else:
				var sole := _walk.sole(foot, _foot_centers[foot], height_m, stride)
				var goal := to_global(sole)
				goal.y = _ground_at(goal) + sole.y
				ik.set_foot_goal(foot, true, goal, _walk.planted(foot), true)
		return

	var walking := walking_action and _gait_weight > 0.0
	var smooth_gait := smoothstep(0.0, 1.0, _gait_weight)
	var smooth_sit := smoothstep(0.0, 0.90, sitting_amount)
	for foot in 2:
		var neutral := _foot_centers[foot]
		var target := neutral * height_m
		var planted := true
		if walking:
			target = target.lerp(_walk.sole(foot, neutral, height_m, stride), smooth_gait)
			planted = _gait_weight < 0.07 or _walk.planted(foot)
		else:
			target.z += height_m * 0.335 * smooth_sit
		var goal := to_global(target)
		goal.y = _ground_at(goal) + target.y
		if foot == _support_foot:
			goal = _support_anchor.lerp(goal, smoothstep(0.0, 1.0, _support_release))
		ik.set_foot_goal(foot, true, goal, planted, walking)


func _ground_at(point: Vector3) -> float:
	var coord := _origin.global_from_local(point)
	var offset: Vector3 = coord["offset"]
	var wx := float(coord["chunk_x"]) * 64.0 + offset.x
	var wz := float(coord["chunk_z"]) * 64.0 + offset.z
	# Base land plus the L0 depressions and rims: the surface the terrain and the human proxy draw.
	return _height.sample_world_base(wx, wz) + _authority.height_delta(wx, wz) - _origin.get_origin_offset().y


func _update_contacts() -> void:
	for index in 2:
		var foot: Dictionary = _solved[index] if _solved.size() > index else {}
		var planted := bool(foot.get("grounded", false))
		if planted:
			var forward: Vector3 = foot["forward"]
			var normal: Vector3 = foot["normal"]
			var frame := Basis(forward.cross(normal), normal, -forward)
			var sole: Vector3 = foot["sole"]
			if not is_equal_approx(collision_height_m, _solved_height):
				sole = _solved_root + (sole - _solved_root) * (collision_height_m / _solved_height)
				sole.y = _ground_at(sole)
			_set_contact(index, Transform3D(frame, sole), _foot_size)
		else:
			_disable_contact(index)
	if sitting_amount >= 0.995:
		var hips: Vector3 = rig.skeleton.get_bone_global_pose(rig.bones["hips"]).origin
		var support := _skeleton_in_world * hips + global_basis * rig.seat_from_hips * visual_height_m
		var seat := global_position + (support - global_position) * (collision_height_m / visual_height_m)
		var ground_y := _ground_at(seat)
		if absf(seat.y - ground_y) <= maxf(0.30, collision_height_m * 0.035):
			seat.y = ground_y
			_set_contact(2, Transform3D(global_basis, seat), _sit_size)
		else:
			_disable_contact(2)
	else:
		_disable_contact(2)


func _set_contact(index: int, frame: Transform3D, size: Vector2) -> void:
	_shapes[index].global_transform = frame
	_shapes[index].disabled = false
	_contacts[index] = {"frame": frame}
	if not _stance[index]:
		_stance[index] = true
		if index == 2:
			_trigger_impact_impulse(0.95)
			seated.emit(frame, size.y, size.x)
		else:
			if _gait_weight > 0.35 or _stop_phase != GigantGiantSimulation.STOP_NONE:
				_trigger_impact_impulse(0.45)
			foot_landed.emit(index, frame, size.y, size.x)


func _disable_contact(index: int) -> void:
	if _stance[index]:
		_shapes[index].disabled = true
		_contacts[index].clear()
		_stance[index] = false


func _clear_contacts() -> void:
	_solved.clear()
	for index in 3:
		_disable_contact(index)


func touches_human(feet: Vector3, radius: float) -> bool:
	for index in _contacts.size():
		var contact := _contacts[index]
		if not contact.is_empty() and _authority.contact_hits_human(index, _tier, contact["frame"], feet, radius):
			return true
	return false
