extends SceneTree
## Bake gba's walk-stop ("后脚靠前脚" STOP_SETTLE) clips into a portable Humanoid AnimationLibrary.
## Run from Gigant with:
##   godot --headless --path ../gba --fixed-fps 60 \
##     --script "$PWD/scripts/tools/bake_gba_walk_stop.gd" -- "$PWD/data/animations/gba_walk_stop.res"

const DT := 1.0 / 60.0
const HEIGHTS: Array[int] = [50, 100, 200, 400, 800, 1600, 3200]
const LEAD_TARGETS := {
	"left": 0.02,
	"right": 0.52,
}
const TO_FORWARD := Basis(Vector3.UP, PI)
const TORSO := {
	"hips": "spine", "spine": "spine.001", "chest": "spine.002",
	"upperChest": "spine.003", "neck": "Neck", "head": "Head",
}
const LIMBS := {
	"Shoulder": "shoulder", "UpperArm": "upper_arm", "LowerArm": "forearm", "Hand": "hand",
	"UpperLeg": "thigh", "LowerLeg": "shin", "Foot": "foot", "Toes": "toe",
}
const FINGERS := {"Index": "f_index", "Middle": "f_middle", "Ring": "f_ring", "Little": "f_pinky", "Thumb": "thumb"}
const SECTIONS := ["Proximal", "Intermediate", "Distal"]


func _initialize() -> void:
	_bake.call_deferred()


func _bake() -> void:
	var args := OS.get_cmdline_user_args()
	var scene := load("res://scenes/giant.tscn") as PackedScene
	if args.size() != 1 or scene == null:
		printerr("Expected output path argument and res://scenes/giant.tscn in gba.")
		quit(1)
		return
	var out_dir := args[0].get_base_dir()
	if not out_dir.is_empty():
		DirAccess.make_dir_recursive_absolute(out_dir)

	var ground := StaticBody3D.new()
	var collision := CollisionShape3D.new()
	collision.shape = WorldBoundaryShape3D.new()
	ground.add_child(collision)
	root.add_child(ground)

	var library := AnimationLibrary.new()
	for height: int in HEIGHTS:
		for lead_side: String in ["left", "right"]:
			seed(20261202)
			var source := scene.instantiate() as CharacterBody3D
			root.add_child(source)
			source.call("_set_skin", &"Snow Fox")
			var model := source.get_node("Model") as Node3D
			var skeleton := model.get_node("metarig/Skeleton3D") as Skeleton3D
			model.scale *= float(height) / 25.2
			var slots := _slots(skeleton)
			var clip := await _capture_stop(source, skeleton, slots, float(height), lead_side)
			source.queue_free()
			await process_frame
			if clip == null:
				quit(1)
				return
			library.add_animation(StringName("%d_%s" % [height, lead_side]), clip)

	var status := ResourceSaver.save(library, args[0], ResourceSaver.FLAG_COMPRESS)
	print("[gba walk_stop] saved %s: %s" % [args[0], error_string(status)])
	quit(0 if status == OK else 1)


func _slots(skeleton: Skeleton3D) -> Dictionary:
	var names := TORSO.duplicate()
	for side: String in ["left", "right"]:
		var suffix := ".L" if side == "left" else ".R"
		for limb: String in LIMBS:
			names[side + limb] = LIMBS[limb] + suffix
		for digit: String in FINGERS:
			for section in 3:
				var slot: String = side + digit + SECTIONS[section]
				names[slot] = "%s.%02d%s" % [FINGERS[digit], section + 1, suffix]
	var slots := {}
	for slot: String in names:
		var bone := skeleton.find_bone(names[slot])
		if bone >= 0:
			slots[slot] = bone
	return slots


func _capture_stop(source: CharacterBody3D, skeleton: Skeleton3D, slots: Dictionary,
		height: float, lead_side: String) -> Animation:
	var source_basis := TO_FORWARD * skeleton.global_basis.orthonormalized()
	var origin := source_basis * skeleton.get_bone_global_rest(slots["hips"]).origin
	var driver_height := 1.7047
	var points := {}
	var rest := {}
	for slot: String in slots:
		var pose := skeleton.get_bone_global_rest(slots[slot])
		points[slot] = (source_basis * pose.origin - origin) / driver_height
		rest[slot] = (source_basis * pose.basis).get_rotation_quaternion()

	var size := height / 25.2
	var swing_time := 0.98 + 1.18 * (sqrt(size) - 1.0) / (sqrt(30.0) - 1.0)
	var speed := 7.0 * size * 0.98 / swing_time
	var target_phase: float = LEAD_TARGETS[lead_side]

	var previous := 0.0
	var wraps := 0
	var wrap4_start := Vector3.ZERO
	var walk_half_travel := 0.0
	var ready_to_stop := false
	for _frame in 4200:
		await physics_frame
		source.velocity = Vector3(0.0, -2.0, -speed)
		source.move_and_slide()
		source.call("show_motion", speed, -1.0, DT)
		var phase: float = source.get("_cycle")
		if phase < previous:
			wraps += 1
			if wraps == 4:
				wrap4_start = source.position
			elif wraps == 5:
				walk_half_travel = source.position.distance_to(wrap4_start) * 0.5
		previous = phase
		if wraps >= 5 and phase >= target_phase and phase < target_phase + 0.04:
			ready_to_stop = true
			break
	if not ready_to_stop:
		push_error("Source did not reach stop phase %.2f" % target_phase)
		return null

	var start_phase: float = source.get("_cycle")
	var start_pos := source.global_position
	var samples := []
	var prev_rots := {}

	# Record frame 0 at the exact walk landing frame so STOP_SETTLE aligns 1:1 with gba_walk.res.
	samples.append(_sample_frame(source, skeleton, slots, source_basis, origin, driver_height,
			rest, start_pos, height, 0.0, prev_rots))

	var settle_started := false
	for step_idx in 240:
		await physics_frame
		var carry: Vector3 = source.call("stop_carry_velocity", DT)
		source.velocity = Vector3(carry.x, -2.0, carry.z)
		source.move_and_slide()
		source.call("show_motion", 0.0, -1.0, DT)
		var stop_phase := int(source.get("_stop_phase"))
		if stop_phase == 2:
			settle_started = true
		var elapsed := float(step_idx + 1) * DT
		if settle_started and stop_phase == 0:
			# Final settled frame (keep final planted pose without _sync_feet_to_rest lateral snap).
			var final_sample := _sample_frame(source, skeleton, slots, source_basis, origin,
					driver_height, rest, start_pos, height, elapsed, prev_rots)
			final_sample["leftPlanted"] = true
			final_sample["rightPlanted"] = true
			samples.append(final_sample)
			break
		samples.append(_sample_frame(source, skeleton, slots, source_basis, origin, driver_height,
				rest, start_pos, height, elapsed, prev_rots))

	if samples.size() < 4:
		push_error("Stop settle captured too few frames.")
		return null

	var duration := float(samples[samples.size() - 1]["time"])
	var carry_end: Vector3 = samples[samples.size() - 1]["rootCarry"]
	var clip := Animation.new()
	clip.length = 1.0
	clip.loop_mode = Animation.LOOP_NONE
	clip.set_meta("rest_points", points)
	clip.set_meta("lead_side", lead_side)
	clip.set_meta("start_phase", start_phase)
	clip.set_meta("duration", duration)
	clip.set_meta("carry_distance", carry_end.z * height)
	clip.set_meta("walk_half_travel", walk_half_travel)

	var rotations := {}
	for slot: String in slots:
		var track := clip.add_track(Animation.TYPE_ROTATION_3D)
		clip.track_set_path(track, NodePath("Humanoid:" + slot))
		rotations[slot] = track
	var hips := _position_track(clip, "pelvis")
	var carry_track := _position_track(clip, "rootCarry")
	var soles := [_position_track(clip, "leftSole"), _position_track(clip, "rightSole")]
	var planted := []
	for side: String in ["left", "right"]:
		var track := clip.add_track(Animation.TYPE_VALUE)
		clip.track_set_path(track, NodePath("Humanoid:" + side + "Planted"))
		clip.value_track_set_update_mode(track, Animation.UPDATE_DISCRETE)
		planted.append(track)

	for s: Dictionary in samples:
		var u := clampf(float(s["time"]) / maxf(duration, 0.001), 0.0, 1.0)
		var rots: Dictionary = s["rots"]
		for slot: String in slots:
			clip.rotation_track_insert_key(rotations[slot], u, rots[slot])
		clip.position_track_insert_key(hips, u, s["pelvis"])
		clip.position_track_insert_key(carry_track, u, s["rootCarry"])
		clip.position_track_insert_key(soles[0], u, s["leftSole"])
		clip.position_track_insert_key(soles[1], u, s["rightSole"])
		clip.track_insert_key(planted[0], u, s["leftPlanted"])
		clip.track_insert_key(planted[1], u, s["rightPlanted"])

	print("[gba walk_stop] %.0f m (%s lead), start_phase=%.4f, %d frames (%.3f s), carry=%.2f m" % [
		height, lead_side, start_phase, samples.size(), duration, carry_end.z * height,
	])
	return clip


func _sample_frame(source: CharacterBody3D, skeleton: Skeleton3D, slots: Dictionary,
		source_basis: Basis, origin: Vector3, driver_height: float, rest: Dictionary,
		start_pos: Vector3, height: float, elapsed: float, prev_rots: Dictionary) -> Dictionary:
	var rots := {}
	for slot: String in slots:
		var bone := skeleton.get_bone_global_pose(slots[slot])
		var rotation := (source_basis * bone.basis.orthonormalized()).get_rotation_quaternion()
		var q := rotation * (rest[slot] as Quaternion).inverse()
		if prev_rots.has(slot) and q.dot(prev_rots[slot] as Quaternion) < 0.0:
			q = Quaternion(-q.x, -q.y, -q.z, -q.w)
		prev_rots[slot] = q
		rots[slot] = q
	var pelvis := (source_basis * skeleton.get_bone_global_pose(slots["hips"]).origin - origin) / driver_height
	var left_leg: Variant = source.get("_left")
	var right_leg: Variant = source.get("_right")
	var left_track: Variant = source.get("_foot_l")
	var right_track: Variant = source.get("_foot_r")
	var left_world: Vector3 = source.call("_source_sole_world", left_leg, skeleton.get_bone_global_pose(left_leg.foot))
	var right_world: Vector3 = source.call("_source_sole_world", right_leg, skeleton.get_bone_global_pose(right_leg.foot))
	var root_carry := TO_FORWARD * (source.global_position - start_pos) / height
	return {
		"time": elapsed,
		"rots": rots,
		"pelvis": pelvis,
		"rootCarry": root_carry,
		"leftSole": TO_FORWARD * (left_world - source.global_position) / height,
		"rightSole": TO_FORWARD * (right_world - source.global_position) / height,
		"leftPlanted": bool(left_track.planted),
		"rightPlanted": bool(right_track.planted),
	}


func _position_track(clip: Animation, path: String) -> int:
	var track := clip.add_track(Animation.TYPE_POSITION_3D)
	clip.track_set_path(track, NodePath("Humanoid:" + path))
	return track
