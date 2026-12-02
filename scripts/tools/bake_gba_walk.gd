extends SceneTree
## Run from Gigant with: godot --headless --path ../gba --fixed-fps 60 \
##   --script "$PWD/scripts/tools/bake_gba_walk.gd" -- "$PWD/data/animations/gba_walk.res"

const DT := 1.0 / 60.0
## 档位与 L1 的 tier 一一对应（50 m 起逐档翻倍，见 ADR-21）。
## 每个档位都要单独烘焙：gba 的顶点平台比例与上体侧摆随体型变化，相位→姿态映射不是同一张表。
const HEIGHTS := [50, 100, 200, 400, 800, 1600, 3200]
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
		quit(1)
		return
	seed(20261202)
	var ground := StaticBody3D.new()
	var collision := CollisionShape3D.new()
	collision.shape = WorldBoundaryShape3D.new()
	ground.add_child(collision)
	root.add_child(ground)
	var library := AnimationLibrary.new()
	for height: int in HEIGHTS:
		var source := scene.instantiate() as CharacterBody3D
		root.add_child(source)
		source.call("_set_skin", &"Snow Fox")
		var model := source.get_node("Model") as Node3D
		var skeleton := model.get_node("metarig/Skeleton3D") as Skeleton3D
		model.scale *= float(height) / 25.2
		var slots := _slots(skeleton)
		var clip := await _capture(source, skeleton, slots, height)
		source.queue_free()
		await process_frame
		if clip == null:
			quit(1)
			return
		library.add_animation(StringName(str(height)), clip)
	var status := ResourceSaver.save(library, args[0], ResourceSaver.FLAG_COMPRESS)
	print("[gba walk] saved %s: %s" % [args[0], error_string(status)])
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


func _capture(source: CharacterBody3D, skeleton: Skeleton3D, slots: Dictionary, height: float) -> Animation:
	var source_basis := TO_FORWARD * skeleton.global_basis.orthonormalized()
	var origin := source_basis * skeleton.get_bone_global_rest(slots["hips"]).origin
	var driver_height := 1.7047
	var points := {}
	var rest := {}
	for slot: String in slots:
		var pose := skeleton.get_bone_global_rest(slots[slot])
		points[slot] = (source_basis * pose.origin - origin) / driver_height
		rest[slot] = (source_basis * pose.basis).get_rotation_quaternion()
	var clip := Animation.new()
	clip.length = 1.0
	clip.loop_mode = Animation.LOOP_LINEAR
	clip.set_meta("rest_points", points)
	var rotations := {}
	for slot: String in slots:
		var track := clip.add_track(Animation.TYPE_ROTATION_3D)
		clip.track_set_path(track, NodePath("Humanoid:" + slot))
		rotations[slot] = track
	var hips := _position_track(clip, "pelvis")
	var soles := [_position_track(clip, "leftSole"), _position_track(clip, "rightSole")]
	var planted := []
	for side: String in ["left", "right"]:
		var track := clip.add_track(Animation.TYPE_VALUE)
		clip.track_set_path(track, NodePath("Humanoid:" + side + "Planted"))
		clip.value_track_set_update_mode(track, Animation.UPDATE_DISCRETE)
		planted.append(track)

	var size := height / 25.2
	var swing_time := 0.98 + 1.18 * (sqrt(size) - 1.0) / (sqrt(30.0) - 1.0)
	var speed := 7.0 * size * 0.98 / swing_time
	var previous := 0.0
	var wraps := 0
	var capture_start := Vector3.ZERO
	var count := 0
	# 5 个循环的等待在 3,200 m 档需要约 2,300 帧固定步进。
	for frame in 4200:
		await physics_frame
		source.velocity = Vector3(0.0, -2.0, -speed)
		source.move_and_slide()
		source.call("show_motion", speed, -1.0, DT)
		var phase: float = source.get("_cycle")
		if phase < previous:
			wraps += 1
			if wraps == 4:
				capture_start = source.position
			elif wraps == 5:
				clip.set_meta("half_travel", source.position.distance_to(capture_start) * 0.5)
				print("[gba walk] %.0f m, %d live samples, %d bones, half stride %.2f m" % [
						height, count, slots.size(), clip.get_meta("half_travel")])
				return clip
		previous = phase
		if wraps != 4:
			continue
		count += 1
		for slot: String in slots:
			var bone := skeleton.get_bone_global_pose(slots[slot])
			var rotation := (source_basis * bone.basis.orthonormalized()).get_rotation_quaternion()
			clip.rotation_track_insert_key(rotations[slot], phase, rotation * (rest[slot] as Quaternion).inverse())
		var pelvis := (source_basis * skeleton.get_bone_global_pose(slots["hips"]).origin - origin) / driver_height
		clip.position_track_insert_key(hips, phase, pelvis)
		for foot in 2:
			var leg: Variant = source.get("_left" if foot == 0 else "_right")
			var tracking: Variant = source.get("_foot_l" if foot == 0 else "_foot_r")
			var world: Vector3 = source.call("_source_sole_world", leg, skeleton.get_bone_global_pose(leg.foot))
			var relative := TO_FORWARD * (world - source.global_position) / height
			clip.position_track_insert_key(soles[foot], phase, relative)
			clip.track_insert_key(planted[foot], phase, tracking.planted)
	push_error("The source did not complete the reference walk.")
	return null


func _position_track(clip: Animation, path: String) -> int:
	var track := clip.add_track(Animation.TYPE_POSITION_3D)
	clip.track_set_path(track, NodePath("Humanoid:" + path))
	return track
