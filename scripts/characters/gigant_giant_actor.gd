extends Node3D
## Presents the sole L1 giant and publishes the contact contours used by this round.

signal foot_landed(foot: int, contact: Transform3D, length_m: float, width_m: float)
signal seated(contact: Transform3D, length_m: float, width_m: float)

const Loader = preload("res://scripts/characters/gigant_character_loader.gd")
const GbaWalk = preload("res://scripts/characters/gigant_gba_walk.gd")
const BODY_FORWARD := Vector3.BACK
const SOLE_FRAME := Basis(Vector3.LEFT, Vector3.UP, Vector3.FORWARD)
const CONTACT_LAYER := 2
const CORNERS := [
	Vector2(-0.30, -0.5), Vector2(0.30, -0.5), Vector2(0.50, -0.29), Vector2(0.50, 0.34),
	Vector2(0.37, 0.50), Vector2(-0.37, 0.50), Vector2(-0.50, 0.34), Vector2(-0.50, -0.29),
]

var rig: Loader.Rig
var ik: GigantFootIK
var contact_revision := 0
var collision_height_m := 0.0
var sitting_amount := 0.0
var _distant: Loader.Rig
var _proxy_mesh: MeshInstance3D
var _walk: GbaWalk
var _distant_walk: GbaWalk
var _height: GigantTerrainHeight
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
var _distant_time := 0.0
var _bound_feet := 0
var _ik_height := 0.0
var _solved_height := 0.0
var _solved_root := Vector3.ZERO


func setup(world_height: GigantTerrainHeight, origin: GigantFloatingOrigin, paths: Array[String]) -> void:
	_height = world_height
	_origin = origin
	rig = Loader.load_character(paths)
	rig.root.name = "DetailedGiant"
	add_child(rig.root)
	_distant = Loader.make_whitebox(Color("535b65"))
	_distant.root.name = "DistantSilhouette"
	add_child(_distant.root)
	_proxy_mesh = _distant.skeleton.get_child(0) as MeshInstance3D
	_distant.root.hide()
	_walk = GbaWalk.new(rig)
	_distant_walk = GbaWalk.new(_distant)

	ik = GigantFootIK.new()
	ik.name = "FourPointFootIK"
	rig.skeleton.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
	rig.skeleton.add_child(ik)
	ik.set_terrain_height(_height)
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
	_solved_root += offset
	for foot: Dictionary in _solved:
		if foot.get("solved", false):
			foot["sole"] = foot["sole"] + offset


func _capture_ik() -> void:
	_solved = ik.get_last_solve()["feet"]
	_solved_height = rig.root.scale.y
	_solved_root = global_position


func get_ik_bindings() -> int:
	return _bound_feet


func commit_collision(profile: Dictionary, revision: int) -> void:
	var height_m := float(profile["height_m"])
	var foot_size := Vector2(profile["foot_width_m"], profile["foot_length_m"])
	var pelvis_width := absf(rig.rest_point(rig.bones["leftUpperLeg"]).x - rig.rest_point(rig.bones["rightUpperLeg"]).x)
	var sit_size := Vector2(clampf(pelvis_width * 1.55, 0.13, 0.24), 0.145) * height_m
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


func present(state: Dictionary, delta: float) -> void:
	var location: Dictionary = state["position"]
	global_position = _origin.local_from_global(location["chunk_x"], location["chunk_z"], location["offset"])
	rotation.y = state["yaw_radians"]
	var mode := int(state["simulation"])
	rig.root.visible = mode == GigantGiantSimulation.S0
	_distant.root.visible = mode != GigantGiantSimulation.S2
	_proxy_mesh.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY if rig.root.visible else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	sitting_amount = _sit_amount(state)
	var height_m := float(state["visual_scale"]) * 50.0
	_time += delta
	_gait_weight = move_toward(_gait_weight, float(state["moving"]), delta * 3.5)
	if state["moving"]:
		_gait = fposmod(_gait + delta * float(state["visual_speed_mps"]) / (2.0 * float(state["visual_stride_m"])), 1.0)
	if mode == GigantGiantSimulation.S0:
		rig.root.scale = Vector3.ONE * height_m
		_walk.sample(_gait, height_m)
		var authored := _pose(rig, state, _walk)
		_aim_feet(state, height_m, authored)
		rig.skeleton.advance(delta)
		_update_contacts()
	else:
		_clear_contacts()
	if _distant.root.visible:
		_distant.root.scale = Vector3.ONE * height_m
		_distant_time += delta
		if _distant_time >= 0.08:
			_distant_walk.sample(_gait, height_m)
			_pose(_distant, state, _distant_walk)
			_distant_time = 0.0


func _sit_amount(state: Dictionary) -> float:
	var progress := float(state["action_progress"])
	if state["action"] == GigantGiantSimulation.SITTING:
		return smoothstep(0.0, 1.0, progress)
	if state["action"] == GigantGiantSimulation.RISING:
		return 1.0 - smoothstep(0.0, 1.0, progress)
	return 0.0


func _pose(target: Loader.Rig, state: Dictionary, walk: GbaWalk) -> bool:
	var sk := target.skeleton
	var animation := "idle"
	if state["action"] == GigantGiantSimulation.SITTING:
		animation = "sit"
	elif state["action"] == GigantGiantSimulation.RISING:
		animation = "rise"
	elif _gait_weight > 0.15:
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
		# Lock clip root motion to L1 while preserving authored vertical movement.
		var hips: int = target.bones["hips"]
		var hip_pose := sk.get_bone_pose_position(hips)
		var hip_rest := sk.get_bone_rest(hips).origin
		sk.set_bone_pose_position(hips, Vector3(hip_rest.x, hip_pose.y, hip_rest.z))
		return true
	if target.player != null and target.player.is_playing():
		target.player.stop()

	sk.reset_bone_poses()
	if animation == "walk" and _gait_weight >= 1.0:
		walk.apply(1.0)
		return false

	var hips: int = target.bones["hips"]
	var hips_pose := sk.get_bone_global_rest(hips)
	var rig_to_rest := target.rest_to_rig.affine_inverse()
	var rest_height := target.rest_point(hips).y
	var breath := sin(_time * 2.1) * 0.002
	var seat_height := -target.seat_from_hips.y
	if sitting_amount > 0.0:
		var height_m := target.root.scale.y
		var support := to_global((target.seat_from_hips + Vector3(0.0, 0.0, -0.04)) * height_m)
		seat_height += (_ground_at(support) - global_position.y) / height_m
	var down := lerpf(0.014 + breath, rest_height - seat_height, sitting_amount)
	hips_pose.origin += rig_to_rest.basis * Vector3(0.0, -down, -0.040 * sitting_amount)
	sk.set_bone_global_pose(hips, hips_pose)

	for index in 2:
		var leg: Array = Loader.LEGS[index]
		_turn_bone(target, leg[0], Vector3.RIGHT, lerpf(-0.21, -1.56, sitting_amount))
		_turn_bone(target, leg[1], Vector3.RIGHT, lerpf(0.36, 0.34, sitting_amount))
		_point_arm_down(target, "left" if index == 0 else "right")
	if target.bones.has("chest"):
		_turn_bone(target, "chest", Vector3.RIGHT, (0.06 + 0.025 * sin(_time * 2.1)) * (1.0 - sitting_amount) - 0.07 * sitting_amount)
	if state["action"] == GigantGiantSimulation.WALKING and _gait_weight > 0.0:
		walk.apply(_gait_weight)
	return false


func _turn_bone(target: Loader.Rig, key: String, axis: Vector3, angle: float) -> void:
	var id: int = target.bones[key]
	var pose := target.skeleton.get_bone_global_pose(id)
	var rest_axis := (target.rest_to_rig.basis.inverse() * axis).normalized()
	pose.basis = Basis(rest_axis, angle) * pose.basis
	target.skeleton.set_bone_global_pose(id, pose)


func _point_arm_down(target: Loader.Rig, side: String) -> void:
	var upper := side + "UpperArm"
	var lower := side + "LowerArm"
	if not target.bones.has(upper) or not target.bones.has(lower):
		return
	var sk := target.skeleton
	var upper_id: int = target.bones[upper]
	var pose := sk.get_bone_global_pose(upper_id)
	var direction := (sk.get_bone_global_pose(target.bones[lower]).origin - pose.origin).normalized()
	var side_x := signf(target.rest_point(upper_id).x)
	var desired := Vector3(0.19 * side_x, -1.0 + 0.32 * sitting_amount, 0.12 + 0.52 * sitting_amount)
	var aim := (target.rest_to_rig.basis.inverse() * desired).normalized()
	if not direction.is_zero_approx():
		pose.basis = Basis(Quaternion(direction, aim)) * pose.basis
		sk.set_bone_global_pose(upper_id, pose)
	_turn_bone(target, lower, Vector3.RIGHT, -0.10)


func _aim_feet(state: Dictionary, height_m: float, authored: bool) -> void:
	if not is_equal_approx(height_m, _ik_height):
		_ik_height = height_m
		var visual_factor := height_m / collision_height_m
		ik.set_sole(_foot_size.y * visual_factor, _foot_size.x * visual_factor, _drop_ratio * height_m, 4)
		for foot in 2:
			var rest_ankle := rig.rest_point(rig.bones[Loader.LEGS[foot][2]])
			var center := _foot_centers[foot]
			var forward_offset := Vector2(center.x - rest_ankle.x, center.z - rest_ankle.z).length()
			ik.set_foot_rest(foot, _foot_frames[foot], forward_offset * height_m)
	var stride := float(state["visual_stride_m"])
	var walking: bool = state["action"] == GigantGiantSimulation.WALKING and _gait_weight > 0.0
	for foot in 2:
		if authored:
			ik.set_foot_goal(foot, false, Vector3.ZERO, false)
			continue
		var neutral := _foot_centers[foot]
		var target := neutral * height_m
		var planted := true
		if walking:
			target = target.lerp(_walk.sole(foot, neutral, height_m, stride), _gait_weight)
			planted = _gait_weight < 0.07 or _walk.planted(foot)
		else:
			target.z += height_m * 0.335 * sitting_amount
		var goal := to_global(target)
		goal.y = _ground_at(goal) + target.y
		ik.set_foot_goal(foot, true, goal, planted, walking)


func _ground_at(point: Vector3) -> float:
	var coord := _origin.global_from_local(point)
	var offset: Vector3 = coord["offset"]
	return _height.sample_world_base(float(coord["chunk_x"]) * 64.0 + offset.x,
			float(coord["chunk_z"]) * 64.0 + offset.z) - _origin.get_origin_offset().y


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
		var support := rig.skeleton.to_global(hips) + global_basis * rig.seat_from_hips * rig.root.scale.y
		var seat := global_position + (support - global_position) * (collision_height_m / rig.root.scale.y)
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
	_contacts[index] = {"frame": frame, "size": size}
	if not _stance[index]:
		_stance[index] = true
		if index == 2:
			seated.emit(frame, size.y, size.x)
		else:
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
	for contact: Dictionary in _contacts:
		if contact.is_empty():
			continue
		var frame: Transform3D = contact["frame"]
		var local := frame.affine_inverse() * feet
		if absf(local.y) > 0.30:
			continue
		var size: Vector2 = contact["size"]
		var point := Vector2(local.x, local.z)
		var polygon := PackedVector2Array()
		for corner: Vector2 in CORNERS:
			polygon.append(corner * size)
		if Geometry2D.is_point_in_polygon(point, polygon):
			return true
		for index in polygon.size():
			var closest := Geometry2D.get_closest_point_to_segment(point, polygon[index], polygon[(index + 1) % polygon.size()])
			if point.distance_squared_to(closest) <= radius * radius:
				return true
	return false
