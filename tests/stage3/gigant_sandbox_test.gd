extends SceneTree
## Run with --headless --fixed-fps 60. --require-vrm fails if the local VRM is absent.

const Actor = preload("res://scripts/characters/gigant_giant_actor.gd")
const Main = preload("res://scripts/main/main.gd")
const Scene = preload("res://scenes/main/main.tscn")
const GbaWalk = preload("res://scripts/characters/gigant_gba_walk.gd")
const Loader = preload("res://scripts/characters/gigant_character_loader.gd")
var failures := 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	root.size = Vector2i(1280, 720)
	_test_compatibility()
	_test_scaled_gait()
	var vrm := "res://assets/external/characters/giant.vrm"
	var has_vrm := FileAccess.file_exists(vrm)
	if not has_vrm:
		_expect(not "--require-vrm" in OS.get_cmdline_user_args(), "optional local VRM")
	var human_round := Scene.instantiate() as Main
	human_round.model_paths = [vrm]
	root.add_child(human_round)
	human_round.hud.touch_controls = true
	_expect(human_round.get_role() == Main.Role.NONE, "Main waits for identity")
	await process_frame
	await process_frame
	var human_button := human_round.hud.find_child("HumanChoice", true, false) as Button
	var choose := InputEventScreenTouch.new()
	choose.position = human_button.get_global_rect().get_center()
	choose.index = 1
	choose.pressed = true
	root.push_input(choose, true)
	_expect(human_round.get_role() == Main.Role.HUMAN, "touch selects human")
	choose.pressed = false
	root.push_input(choose, true)
	if human_round.get_role() != Main.Role.HUMAN:
		quit(1)
		return
	_expect(not human_round.choose_role(Main.Role.GIANT), "role locked to human")
	await _frames(24)
	var rig := human_round.giant.rig
	if has_vrm:
		_expect(rig.source == vrm and rig.format_version.begins_with("VRM"), "native VRM loaded")
	else:
		_expect(rig.source == "whitebox", "missing VRM uses public fallback")
	_expect(is_zero_approx(rig.normalized_bounds.position.y) and is_equal_approx(rig.normalized_bounds.size.y, 1.0), "AABB ground and height")
	for leg: Array in Loader.LEGS:
		if rig.bones.has(leg[3]):
			var toe_z := rig.rest_point(rig.bones[leg[3]]).z
			_expect(toe_z > rig.rest_point(rig.bones[leg[2]]).z, "model and toes face movement")
	_expect(human_round.giant.get_ik_bindings() == 2, "both mapped leg chains")
	var result := human_round.giant.ik.get_last_solve()
	_expect(result["solves"] > 0 and result["samples"] == 8, "live C++ four-point IK")
	var contact := Vector3.INF
	for attempt in 120:
		for foot: Dictionary in human_round.giant.ik.get_last_solve()["feet"]:
			if foot["grounded"]:
				contact = foot["sole"]
				break
		if contact.is_finite():
			break
		await _frames(1)
	_expect(contact.is_finite(), "at least one live planted foot")
	var prior_ticks: int = human_round.simulation.get_state()["simulation_ticks"]
	var prior_world := human_round.world.stream
	if contact.is_finite():
		contact.y = human_round.world.ground_at(contact) + 0.04
		human_round.human.global_position = contact
		await _frames(4)
		_expect(human_round.deaths == 1, "live contact kills human")
		_expect(human_round.human.global_position.distance_to(human_round.world.local_point(human_round.world.spawn)) < 0.3, "human respawns at original point")
		_expect(human_round.world.stream == prior_world and human_round.simulation.get_state()["simulation_ticks"] > prior_ticks, "world and roaming continue across death")
	var camera_button := human_round.hud.find_child("CameraAction", true, false) as Button
	var tap := InputEventScreenTouch.new()
	tap.index = 1
	tap.position = camera_button.get_global_rect().get_center()
	tap.pressed = true
	root.push_input(tap, true)
	tap.pressed = false
	root.push_input(tap, true)
	var synthetic_mouse := InputEventMouseButton.new()
	synthetic_mouse.device = InputEvent.DEVICE_ID_EMULATION
	synthetic_mouse.position = tap.position
	synthetic_mouse.button_index = MOUSE_BUTTON_LEFT
	synthetic_mouse.pressed = true
	root.push_input(synthetic_mouse, true)
	synthetic_mouse.pressed = false
	root.push_input(synthetic_mouse, true)
	await _frames(2)
	_expect(human_round.third_person and human_round.human.visible, "one touch switches perspective once")
	var input_state := human_round.input.get_state()
	var screen := input_state.get_screen_size()
	var walk := InputEventScreenTouch.new()
	walk.position = screen * Vector2(0.16, 0.65)
	walk.index = 2
	walk.pressed = true
	root.push_input(walk, true)
	var drag := InputEventScreenDrag.new()
	drag.index = 2
	drag.relative = Vector2(0, -input_state.get_joystick_radius())
	drag.position = walk.position + drag.relative
	root.push_input(drag, true)
	_expect(input_state.get_joystick_vector().y > 0.5, "touch is assigned to the left joystick")
	var start_human := human_round.human.global_position
	await _frames(20)
	_expect(human_round.human.global_position.distance_to(start_human) > 0.2, "touch joystick walks human")
	walk.pressed = false
	root.push_input(walk, true)
	human_round.set_physics_process(false)
	var giant_location: Dictionary = human_round.simulation.get_state()["position"]
	for case: Vector2i in [Vector2i(9, GigantGiantSimulation.S1), Vector2i(24, GigantGiantSimulation.S2)]:
		human_round.simulation.step(0.0, giant_location["chunk_x"] + case.x,
				giant_location["chunk_z"], giant_location["offset"])
		var level_state := human_round.simulation.get_state()
		human_round.giant.present(level_state, 0.0)
		var silhouette: Node3D = human_round.giant.get_node("DistantSilhouette")
		_expect(level_state["simulation"] == case.y and not rig.root.visible and
				silhouette.visible == (case.y == GigantGiantSimulation.S1), "presentation leaves S0 for L1 tier %d" % case.y)
	human_round.queue_free()
	await process_frame

	var giant_round := Scene.instantiate() as Main
	giant_round.model_paths = ["user://gigant-sandbox-test/assets-absent.vrm"]
	root.add_child(giant_round)
	_expect(giant_round.choose_role(Main.Role.GIANT), "select giant")
	_expect(not giant_round.choose_role(Main.Role.HUMAN), "role locked to giant")
	await _frames(3)
	_expect(giant_round.giant.rig.source == "whitebox" and giant_round.giant.get_ik_bindings() == 2, "whitebox is skinned and binds IK")
	var previous_shape := giant_round.giant.get_node("GiantContacts/LeftSole").shape as Shape3D
	for tier in [100, 200, 100, 50]:
		var prior_height := giant_round.giant.collision_height_m
		var prior_fov := giant_round.camera.fov
		var prior_revision := giant_round.giant.contact_revision
		giant_round.hud.action_requested.emit(&"up" if tier > prior_height else &"down")
		await _frames(22)
		var state := giant_round.simulation.get_state()
		_expect(state["attack_locked"] and giant_round.giant.collision_height_m == prior_height, "old collision held throughout transition")
		_expect(giant_round.giant.get_node("GiantContacts/LeftSole").shape == previous_shape, "collider identity stable mid-transition")
		_expect(not is_equal_approx(giant_round.giant.rig.root.scale.y, prior_height) and not is_equal_approx(giant_round.camera.fov, prior_fov), "model and camera interpolated")
		_expect(not giant_round.simulation.request_sit_toggle(), "sit input locked during scale")
		await _frames(28)
		_expect(giant_round.giant.collision_height_m == tier and giant_round.giant.contact_revision == prior_revision + 1, "one collision commit for tier %d" % tier)
		var new_shape := giant_round.giant.get_node("GiantContacts/LeftSole").shape as Shape3D
		_expect(new_shape != previous_shape, "physical shape replaced on commit")
		previous_shape = new_shape
	var seat_count := [0]
	var steps := [0]
	giant_round.giant.seated.connect(func(_a: Transform3D, _b: float, _c: float) -> void: seat_count[0] += 1)
	giant_round.giant.foot_landed.connect(func(_a: int, _b: Transform3D, _c: float, _d: float) -> void: steps[0] += 1)
	var start := giant_round.giant.global_position
	giant_round.input.get_state().key_action(KEY_W, true)
	var peak_lift := 0.0
	for frame in 96:
		await physics_frame
		for foot: Dictionary in giant_round.giant.ik.get_last_solve()["feet"]:
			if foot["solved"] and not foot["grounded"]:
				var sole: Vector3 = foot["sole"]
				peak_lift = maxf(peak_lift, sole.y - giant_round.world.ground_at(sole))
	giant_round.input.get_state().key_action(KEY_W, false)
	_expect(giant_round.giant.global_position.distance_to(start) > 4.0 and steps[0] > 0, "controlled gait and footstep hook")
	_expect(peak_lift > giant_round.giant.collision_height_m * 0.16, "sampled gba walk retains its high swing")
	giant_round.hud.action_requested.emit(&"sit")
	await _frames(61)
	_expect(giant_round.giant.sitting_amount > 0.99 and seat_count[0] == 1, "seated pose and contact hook")
	var seat: CollisionShape3D = giant_round.giant.get_node("GiantContacts/Seat")
	_expect(not seat.disabled and giant_round.giant.touches_human(seat.global_position, 0.27), "seat uses live contact contour")
	giant_round.hud.action_requested.emit(&"sit")
	await _frames(50)
	_expect(is_zero_approx(giant_round.giant.sitting_amount) and seat.disabled, "rise clears seat contour")
	giant_round.queue_free()
	await process_frame
	var swing_paths: Array[String] = []
	if has_vrm:
		swing_paths.append(vrm)
	await _test_live_apex(swing_paths)
	print("[stage3-sandbox] failures=", failures, " real_vrm=", has_vrm)
	quit(0 if failures == 0 else 1)


func _test_live_apex(paths: Array[String]) -> void:
	const SEED := 20261204
	var height := GigantTerrainHeight.new()
	height.world_seed = SEED
	var city := GigantCityGenerator.new()
	var profile := GigantQualityProfile.new()
	_expect(city.setup(SEED, height) and profile.load_from_file("res://data/profiles/gigant_profile_linux.json"),
		"live gait fixture setup")
	var origin := GigantFloatingOrigin.new()
	root.add_child(origin)
	var actor := Actor.new()
	root.add_child(actor)
	actor.setup(height, origin, paths, GigantWorldCore.new())
	origin.register_node(actor)
	var gait := GbaWalk.new(actor.rig)
	var peak_y: Array[float] = [0.0, 0.0]
	for index in range(1024):
		gait.sample(float(index) / 1024.0)
		for foot in 2:
			peak_y[foot] = maxf(peak_y[foot], gait.sole(foot, Vector3.ZERO, 1.0, 0.16).y)
	for tier in [0, 3, 5, 6]:
		var sim := GigantGiantSimulation.new()
		_expect(sim.setup(profile, height, city, SEED, tier, 0, 0, Vector3.ZERO), "live gait simulation setup")
		await _check_apex_pose(actor, origin, sim, tier, GigantGiantSimulation.S0, peak_y)
	var far := GigantGiantSimulation.new()
	_expect(far.setup(profile, height, city, SEED, 5, 0, 0, Vector3.ZERO), "distant gait simulation setup")
	await _check_apex_pose(actor, origin, far, 5, GigantGiantSimulation.S1, peak_y)
	actor.queue_free()
	origin.queue_free()
	await process_frame


func _check_apex_pose(actor: Actor, origin: GigantFloatingOrigin, sim: GigantGiantSimulation,
		tier: int, mode: int, peak_y: Array[float]) -> void:
	const DT := 1.0 / 60.0
	var size := GigantGiantSimulation.get_profile(tier)
	var body_m: float = size.height_m
	actor.commit_collision(size, tier + 1)
	actor._gait_weight = 0.0
	var rig := actor.rig if mode == GigantGiantSimulation.S0 else actor._distant
	var walk := actor._walk if mode == GigantGiantSimulation.S0 else actor._distant_walk
	var snapshots: Array = [[], []]
	var sole_anchors: Array = [[], []]
	var anchors: Array = [{}, {}]
	var hold_frames := [0, 0]
	var valid := true
	for frame in ceili((2.0 + 2.0 * float(size.apex_hold_s) + 0.05) / DT):
		sim.step_controlled(DT, Vector2.DOWN)
		var state := sim.get_state()
		state["simulation"] = mode
		actor.present(state, DT)
		await process_frame
		if not state["gait_holding"]:
			continue
		var foot := 1 if float(state["gait_phase"]) < 0.5 else 0
		var sample := walk.sole(foot, Vector3.ZERO, 1.0, 0.16)
		valid = valid and absf(sample.y - peak_y[foot]) < 0.00002 and not walk.planted(foot)
		var current: Array[Transform3D] = []
		for bone in rig.skeleton.get_bone_count():
			current.append(rig.skeleton.get_bone_global_pose(bone))
		var world_root := origin.global_from_local(actor.global_position)
		if snapshots[foot].is_empty():
			snapshots[foot] = current
			anchors[foot] = world_root
		else:
			var old_offset: Vector3 = anchors[foot]["offset"]
			var new_offset: Vector3 = world_root["offset"]
			valid = (valid and world_root["chunk_x"] == anchors[foot]["chunk_x"]
				and world_root["chunk_z"] == anchors[foot]["chunk_z"] and old_offset.is_equal_approx(new_offset))
			for bone in current.size():
				valid = valid and current[bone].is_equal_approx(snapshots[foot][bone])
		hold_frames[foot] += 1
		if mode == GigantGiantSimulation.S0:
			var solved: Dictionary = actor._solved[foot]
			var sole: Vector3 = solved["sole"]
			var lift := (sole.y - actor._ground_at(sole)) / body_m
			valid = valid and bool(solved["reachable"]) and absf(lift - peak_y[foot]) < 0.001
			for side in 2:
				var at := origin.global_from_local(actor._solved[side]["sole"])
				var world_sole: Vector3 = GigantWorldGrid.global_to_local(
					at["chunk_x"], at["chunk_z"], at["offset"], 0, 0, Vector3.ZERO)
				if hold_frames[foot] == 1:
					sole_anchors[foot].append(world_sole)
				else:
					valid = valid and world_sole.distance_to(sole_anchors[foot][side]) < 0.002
		if hold_frames[foot] == 4 and foot == 1:
			origin.update_reference_position(Vector3(700.0, 0.0, 0.0))
	_expect(valid and absf(hold_frames[0] * DT - size.apex_hold_s) <= DT
		and absf(hold_frames[1] * DT - size.apex_hold_s) <= DT,
		"%.0f m S%d freezes every bone and the world root at peak height for both feet" % [body_m, mode])
	print("[stage3-sandbox] %.0fm S%d peak lift=%.5f whole-body hold frames L/R=%d/%d" %
		[body_m, mode, peak_y.max(), hold_frames[0], hold_frames[1]])


func _test_scaled_gait() -> void:
	var rig := Loader.make_whitebox()
	root.add_child(rig.root)
	var gait := GbaWalk.new(rig)
	var baseline: Array[Vector3] = []
	for tier in range(GigantGiantSimulation.MAX_TIER + 1):
		var profile := GigantGiantSimulation.get_profile(tier)
		var height_m: float = profile.height_m
		var stride_m: float = profile.stride_m
		var error := 0.0
		var horizontal := 0.0
		var lift := 0.0
		var lowest_apex := INF
		for sample in 48:
			var phase := float(sample) / 48.0
			gait.sample(phase)
			for foot in 2:
				var normalized := gait.sole(foot, Vector3.ZERO, height_m, stride_m) / height_m
				if tier == 0:
					baseline.append(normalized)
				else:
					error = maxf(error, normalized.distance_to(baseline[sample * 2 + foot]))
				horizontal = maxf(horizontal, absf(normalized.z))
				lift = maxf(lift, normalized.y)
				var half_phase := phase - (0.5 if foot == 0 else 0.0)
				if half_phase >= 0.27 and half_phase <= 0.40:
					lowest_apex = minf(lowest_apex, normalized.y)
		_expect(lowest_apex >= lift - 0.0001, "the retimed segment stays at peak lift for both feet")
		_expect(error < 0.00001 and horizontal > 0.05 and lift > 0.1,
			"%.0f m walk uses the 50 m relative stride and lift (error=%.4f)" % [height_m, error])
		if tier == 0 or tier == 5:
			print("[stage3-sandbox] %.0f m gait: fore-aft/height=%.4f lift/height=%.4f" % [height_m, horizontal, lift])
	rig.root.queue_free()


func _test_compatibility() -> void:
	var sample := Loader.make_whitebox()
	root.add_child(sample.root)
	var player := AnimationPlayer.new()
	sample.root.add_child(player)
	var library := AnimationLibrary.new()
	for label: String in ["Idle", "Walking", "Sit Down", "Stand Up"]:
		var clip := Animation.new()
		var track := clip.add_track(Animation.TYPE_ROTATION_3D)
		var skeleton_path := sample.root.get_path_to(sample.skeleton)
		clip.track_set_path(track, NodePath(String(skeleton_path) + ":head"))
		clip.rotation_track_insert_key(track, 0.0, Quaternion.IDENTITY)
		clip.rotation_track_insert_key(track, 1.0, Quaternion(Vector3.UP, 0.5))
		library.add_animation(label, clip)
	player.add_animation_library(&"", library)
	var exporter := GLTFDocument.new()
	var gltf := GLTFState.new()
	_expect(exporter.append_from_scene(sample.root, gltf) == OK, "generate synthetic glTF fixture")
	var bytes := exporter.generate_buffer(gltf)
	_expect(bytes.size() > 20, "fixture is a GLB")
	sample.root.free()
	if bytes.size() <= 20:
		return

	var stem := "user://gigant-stage3-fixture-%d" % OS.get_process_id()
	_write_bytes(stem + ".glb", bytes)
	var glb := Loader.load_character([stem + ".glb"])
	_expect(glb.format_version == "glb" and glb.clips.size() == 4, "GLB name mapping and four embedded clips")
	glb.root.free()

	var json_end := 20 + int(bytes.decode_u32(12))
	var metadata: Dictionary = JSON.parse_string(bytes.slice(20, json_end).get_string_from_utf8())
	var mapping := {}
	var nodes: Array = metadata["nodes"]
	for index in nodes.size():
		var name_key: String = nodes[index].get("name", "")
		if sample.bones.has(name_key):
			mapping[name_key] = {"node": index}
			nodes[index]["name"] = "joint_%d" % index
	var extensions: Dictionary = metadata.get("extensions", {})
	extensions["VRMC_vrm"] = {"specVersion": "1.0", "humanoid": {"humanBones": mapping}}
	metadata["extensions"] = extensions
	var used: Array = metadata.get("extensionsUsed", [])
	metadata["extensionsUsed"] = used + ["VRMC_vrm"]
	metadata["extensionsRequired"] = ["VRMC_vrm"]
	var header := JSON.stringify(metadata).to_utf8_buffer()
	while header.size() % 4 != 0:
		header.append(32)
	var fixture := bytes.slice(0, 20)
	fixture.append_array(header)
	fixture.append_array(bytes.slice(json_end))
	fixture.encode_u32(8, fixture.size())
	fixture.encode_u32(12, header.size())
	_write_bytes(stem + ".vrm", fixture)
	var vrm1 := Loader.load_character([stem + ".vrm", stem + ".glb"])
	_expect(vrm1.format_version == "VRM 1.0" and vrm1.bones.size() == mapping.size(), "VRM 1 uses node IDs before generic names")
	if vrm1.format_version == "VRM 1.0":
		var leg: Array = Loader.LEGS[0]
		_expect(vrm1.rest_point(vrm1.bones[leg[3]]).z > vrm1.rest_point(vrm1.bones[leg[2]]).z, "VRM 1 faces forward")
	vrm1.root.free()
	DirAccess.remove_absolute(stem + ".vrm")
	DirAccess.remove_absolute(stem + ".glb")


func _write_bytes(path: String, bytes: PackedByteArray) -> void:
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		_expect(false, "write temporary format fixture")
		return
	file.store_buffer(bytes)


func _frames(count: int) -> void:
	for index in count:
		await physics_frame


func _expect(condition: bool, description: String) -> void:
	if not condition:
		failures += 1
		printerr("[stage3-sandbox] FAIL ", description)
