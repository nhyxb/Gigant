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
	# ADR-20：根节点与鞋底读取「基准高度 + L0 当前差分」，不再浮在自己压出的坑上方。
	var seated_gap: float = giant_round.giant.global_position.y - giant_round.world.ground_at(giant_round.giant.global_position, true)
	_expect(absf(seated_gap) < 0.01, "seated root rests on the seat crater it wrote (%.3f m)" % seated_gap)
	giant_round.hud.action_requested.emit(&"sit")
	await _frames(50)
	_expect(is_zero_approx(giant_round.giant.sitting_amount) and seat.disabled, "rise clears seat contour")
	var risen_gap: float = giant_round.giant.global_position.y - giant_round.world.ground_at(giant_round.giant.global_position, true)
	_expect(absf(risen_gap) < 0.01, "risen root stands on the lowered ground (%.3f m)" % risen_gap)
	# The sole is supported by its four IK probes, which can bridge a narrower footprint.
	for foot: Dictionary in giant_round.giant.ik.get_last_solve()["feet"]:
		var sole: Vector3 = foot["sole"]
		var forward: Vector3 = foot["forward"]
		forward.y = 0.0
		var right := forward.normalized().cross(Vector3.UP)
		var normal: Vector3 = foot["normal"]
		var lowest := INF
		for corner: Vector2 in [Vector2(-1, -1), Vector2(1, -1), Vector2(-1, 1), Vector2(1, 1)]:
			var shift: Vector3 = right * (corner.x * 1.45) + forward * (corner.y * 3.6)
			var probe := Vector3(sole.x + shift.x, sole.y - (normal.x * shift.x + normal.z * shift.z) / normal.y, sole.z + shift.z)
			lowest = minf(lowest, probe.y - giant_round.world.ground_at(probe, true))
		_expect(foot["grounded"] and lowest > -0.05 and lowest < 0.3,
				"planted sole rests on the current surface at its probes (%.3f m)" % lowest)
	giant_round.queue_free()
	await process_frame
	var swing_paths: Array[String] = []
	if has_vrm:
		swing_paths.append(vrm)
	await _test_live_walk(swing_paths)
	await _test_origin_shift_pose()
	print("[stage3-sandbox] failures=", failures, " real_vrm=", has_vrm)
	quit(0 if failures == 0 else 1)


func _knee_degrees(foot: Dictionary) -> float:
	var upper: Vector3 = (foot["hip"] as Transform3D).origin - (foot["knee"] as Transform3D).origin
	var lower: Vector3 = (foot["ankle"] as Transform3D).origin - (foot["knee"] as Transform3D).origin
	return rad_to_deg(upper.normalized().angle_to(lower.normalized()))


func _test_origin_shift_pose() -> void:
	# ADR-10：advance() 把 IK 解算推迟到本帧稍后。present() 写入局部坐标的 foot_goal 之后，
	# 同一帧的浮动原点平移必须带着这些目标和模型到世界的变换一起走，
	# 否则推迟的解算会伸直双腿去够上一坐标系里的旧目标。
	const SEED := 20261204
	const DT := 1.0 / 60.0
	var height := GigantTerrainHeight.new()
	height.world_seed = SEED
	var city := GigantCityGenerator.new()
	var profile := GigantQualityProfile.new()
	_expect(city.setup(SEED, height) and profile.load_from_file("res://data/profiles/gigant_profile_linux.json"),
		"origin shift fixture setup")
	for space in [[3, false], [6, true]]:
		var tier: int = space[0]
		var size := GigantGiantSimulation.get_profile(tier)
		var label := "%.0f m %s" % [size.height_m, "normalized space" if space[1] else "model space"]
		var origin := GigantFloatingOrigin.new()
		root.add_child(origin)
		var actor := Actor.new()
		root.add_child(actor)
		actor.setup(height, origin, [], GigantWorldCore.new())
		origin.register_node(actor)
		var viewport: SubViewport = null
		if space[1]:
			viewport = SubViewport.new()
			root.add_child(viewport)
			actor.set_render_spaces(viewport, null)
		actor.commit_collision(size, tier + 1)
		# Standing 520 m from the origin puts the next reference update past the 512 m threshold.
		var sim := GigantGiantSimulation.new()
		_expect(sim.setup(profile, height, city, SEED, tier, 0, 0, Vector3(0.0, 0.0, 520.0)), "initialize %s shift pose" % label)
		sim.step_controlled(DT, Vector2.ZERO)
		actor.present(sim.get_state(), DT)
		await process_frame
		var before: Dictionary = actor.ik.get_last_solve()
		# Same frame and order as main.gd: present() queues the solve, then the origin shifts.
		sim.step_controlled(DT, Vector2.ZERO)
		actor.present(sim.get_state(), DT)
		var shifted := origin.update_reference_position(actor.global_position)
		await process_frame
		var after: Dictionary = actor.ik.get_last_solve()
		var offset: Vector3 = origin.get_last_shift_report().offset
		_expect(shifted and after.solves == int(before.solves) + 1, "%s shifts after the deferred solve is queued" % label)
		var worst_drift := 0.0
		var worst_knee := 0.0
		for foot in 2:
			var a: Dictionary = before.feet[foot]
			var b: Dictionary = after.feet[foot]
			var drift: float = (b["ankle"] as Transform3D).origin.distance_to((a["ankle"] as Transform3D).origin + offset)
			worst_drift = maxf(worst_drift, drift)
			worst_knee = maxf(worst_knee, absf(_knee_degrees(b) - _knee_degrees(a)))
			_expect(b["solved"] and b["reachable"] == a["reachable"] and b["grounded"] == a["grounded"] and
					drift < size.height_m * 0.005 and absf(_knee_degrees(b) - _knee_degrees(a)) < 1.0,
					"%s foot %d keeps its pose across the shift (ankle drift %.3f m, knee %.2f vs %.2f deg)" %
					[label, foot, drift, _knee_degrees(b), _knee_degrees(a)])
		print("[stage3-sandbox] %s shifts by (%.0f, %.0f) m: ankle drift %.4f m, knee change %.4f deg" %
			[label, offset.x, offset.z, worst_drift, worst_knee])
		if viewport != null:
			viewport.queue_free()
		actor.queue_free()
		origin.queue_free()
		await process_frame
	# Walking into a shift must not change the solved legs: the same gait without a
	# shift is the reference. It also carries the support anchor of the stance lock.
	var reference: Dictionary = await _walk_knees_through_origin(height, city, profile, false)
	var shifted: Dictionary = await _walk_knees_through_origin(height, city, profile, true)
	var worst := 0.0
	for index in reference["knees"].size():
		worst = maxf(worst, absf(shifted["knees"][index] - reference["knees"][index]))
	_expect(int(shifted["shift_frame"]) > 0 and worst < 0.5,
		"400 m gait solves the same legs with and without the shift at frame %d (largest knee difference %.3f deg)" %
		[shifted["shift_frame"], worst])
	print("[stage3-sandbox] 400 m walking shift at frame %d: largest knee difference %.4f deg" % [shifted["shift_frame"], worst])


func _walk_knees_through_origin(height: GigantTerrainHeight, city: GigantCityGenerator,
		profile: GigantQualityProfile, shifts: bool) -> Dictionary:
	const SEED := 20261204
	const DT := 1.0 / 60.0
	var origin := GigantFloatingOrigin.new()
	root.add_child(origin)
	var actor := Actor.new()
	root.add_child(actor)
	actor.setup(height, origin, [], GigantWorldCore.new())
	origin.register_node(actor)
	actor.commit_collision(GigantGiantSimulation.get_profile(3), 4)
	var sim := GigantGiantSimulation.new()
	sim.setup(profile, height, city, SEED, 3, 0, 0, Vector3(0.0, 0.0, 500.0))
	var knees: Array[float] = []
	var shift_frame := -1
	for frame in 60:
		sim.step_controlled(DT, Vector2.DOWN)
		actor.present(sim.get_state(), DT)
		if shifts and origin.update_reference_position(actor.global_position):
			shift_frame = frame
		await process_frame
		var solve: Dictionary = actor.ik.get_last_solve()
		for foot in 2:
			knees.append(_knee_degrees(solve.feet[foot]))
	actor.queue_free()
	origin.queue_free()
	await process_frame
	return {"knees": knees, "shift_frame": shift_frame}


func _test_live_walk(paths: Array[String]) -> void:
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
	for tier in [0, 3, 5, 6]:
		var sim := GigantGiantSimulation.new()
		_expect(sim.setup(profile, height, city, SEED, tier, 0, 0, Vector3.ZERO), "live gait simulation setup")
		await _check_walk_geometry(actor, origin, sim, tier, GigantGiantSimulation.S0, gait)
	var far := GigantGiantSimulation.new()
	_expect(far.setup(profile, height, city, SEED, 5, 0, 0, Vector3.ZERO), "distant gait simulation setup")
	await _check_walk_geometry(actor, origin, far, 5, GigantGiantSimulation.S1, gait)
	actor.queue_free()
	origin.queue_free()
	await process_frame


func _check_walk_geometry(actor: Actor, origin: GigantFloatingOrigin, sim: GigantGiantSimulation,
		tier: int, mode: int, gait: GbaWalk) -> void:
	# ADR-21：走完整表现链核对 gba 三个量——抬脚峰值、支撑脚不滑步（步幅×时钟一致）、
	# 行走中重锚浮动原点后世界根位置连续。顶点不再冻结世界，故没有 hold 帧可数。
	const DT := 1.0 / 60.0
	var size := GigantGiantSimulation.get_profile(tier)
	var body_m: float = size.height_m
	var stride_m: float = size.stride_m
	var speed_mps: float = size.active_walk_speed_mps
	actor.commit_collision(size, tier + 1)
	actor._gait_weight = 1.0
	var expected_lift := 0.0
	for index in range(512):
		gait.sample(float(index) / 512.0, body_m, float(size.swing_window_s))
		for foot in 2:
			expected_lift = maxf(expected_lift, gait.sole(foot, Vector3.ZERO, body_m, stride_m).y / body_m)
	var lift := 0.0
	# 支撑相滑移按「支撑脚世界位置的逐帧漂移速度」量，避免锚点跨步残留造成的假阳性。
	var slip_drift: Array[float] = [0.0, 0.0]
	var slip_seconds: Array[float] = [0.0, 0.0]
	var previous_sole: Array[Vector3] = [Vector3.INF, Vector3.INF]
	var stance: Array[bool] = [false, false]
	var reanchored := false
	var continuous := true
	var previous_root := Vector3.ZERO
	var frames := ceili(float(size.cycle_seconds) * 1.2 / DT)
	for frame in frames:
		sim.step_controlled(DT, Vector2.DOWN)
		var state := sim.get_state()
		state["simulation"] = mode
		actor.present(state, DT)
		await process_frame
		var root_world := _world_point(origin, actor.global_position)
		if frame > 0:
			var jump := root_world.distance_to(previous_root)
			continuous = continuous and jump <= speed_mps * DT * 1.6 + 0.001
		previous_root = root_world
		if frame == frames / 2:
			origin.update_reference_position(Vector3(700.0, 0.0, 0.0))
			reanchored = true
		if mode != GigantGiantSimulation.S0:
			continue
		for foot in 2:
			var solved: Dictionary = actor._solved[foot]
			var sole: Vector3 = solved["sole"]
			lift = maxf(lift, (sole.y - actor._ground_at(sole)) / body_m)
			var world := _world_point(origin, sole)
			# 每次 commit_collision 会瞬时换身高，前几帧与跳变帧不计入滑移。
			var moved := 0.0
			if previous_sole[foot] != Vector3.INF:
				moved = Vector2(world.x - previous_sole[foot].x, world.z - previous_sole[foot].z).length()
			var settled := frame > 8 and moved <= speed_mps * DT * 6.0
			if bool(solved.get("grounded", false)):
				if stance[foot] and previous_sole[foot] != Vector3.INF and settled:
					slip_drift[foot] += moved
					slip_seconds[foot] += DT
				stance[foot] = true
			else:
				stance[foot] = false
			previous_sole[foot] = world
	var worst_slip := 0.0
	for foot in 2:
		if slip_seconds[foot] > 0.0:
			worst_slip = maxf(worst_slip, slip_drift[foot] / slip_seconds[foot])
	_expect(reanchored and continuous, "%.0f m S%d keeps the world root continuous across a re-anchor" % [body_m, mode])
	if mode == GigantGiantSimulation.S0:
		_expect(absf(lift - expected_lift) < 0.004,
			"%.0f m S0 lifts the sole to the sampled gba peak (%.4f vs %.4f)" % [body_m, lift, expected_lift])
		_expect(worst_slip <= speed_mps * 0.05,
			"%.0f m S0 stance foot holds its world spot (drift %.2f m/s of %.2f m/s walk)" %
			[body_m, worst_slip, speed_mps])
		print("[stage3-sandbox] %.0fm S%d peak lift=%.4f stance drift=%.2f m/s (walk %.2f m/s, step %.2f m)" %
			[body_m, mode, lift, worst_slip, speed_mps, stride_m])
	else:
		print("[stage3-sandbox] %.0fm S%d world root continuous across re-anchor" % [body_m, mode])


func _world_point(origin: GigantFloatingOrigin, local: Vector3) -> Vector3:
	var at := origin.global_from_local(local)
	var offset: Vector3 = at["offset"]
	return Vector3(float(at["chunk_x"]) * 64.0 + offset.x, offset.y, float(at["chunk_z"]) * 64.0 + offset.z)


func _test_scaled_gait() -> void:
	# ADR-21 R2：腿部动作以 50 m 档为基准。七档的抬脚/摆腿/落脚实际时长与归一化角度曲线一致，
	# 只有顶点悬停随体型变长，且悬停期间髋、膝角度真正静止。
	var rig := Loader.make_whitebox()
	root.add_child(rig.root)
	var gait := GbaWalk.new(rig)
	var samples := 1024
	var swing_span := 1.0 - 0.60
	var baseline := Vector2.ZERO
	var reference_rate := 0.0
	for tier in range(GigantGiantSimulation.MAX_TIER + 1):
		var profile := GigantGiantSimulation.get_profile(tier)
		var height_m: float = profile.height_m
		var stride_m: float = profile.stride_m
		var window: float = profile.swing_window_s
		var cycle: float = profile.cycle_seconds
		var lift := 0.0
		var reach := 0.0
		var sway := 0.0
		for sample in samples + 1:
			var phase := float(sample) / float(samples)
			gait.sample(phase, height_m, window)
			gait.apply(1.0)
			for foot in 2:
				var sole := gait.sole(foot, Vector3.ZERO, height_m, stride_m) / height_m
				lift = maxf(lift, sole.y)
				reach = maxf(reach, absf(sole.z))
			sway = maxf(sway, absf(gait.pelvis_offset().x))
		# 摆动窗口内逐点量髋/膝角速度：抬脚段的速度应跨档一致，悬停段应为 0。
		var step_seconds := cycle * swing_span / float(samples)
		var hip_previous := NAN
		var knee_previous := NAN
		var static_seconds := 0.0
		var hip_rate := 0.0
		var knee_rate := 0.0
		for sample in samples + 1:
			var phase := 0.60 + swing_span * float(sample) / float(samples)
			gait.sample(phase, height_m, window)
			gait.apply(1.0)
			var hip: Vector3 = rig.skeleton.get_bone_global_pose(rig.bones["leftUpperLeg"]).origin
			var knee: Vector3 = rig.skeleton.get_bone_global_pose(rig.bones["leftLowerLeg"]).origin
			var ankle: Vector3 = rig.skeleton.get_bone_global_pose(rig.bones["leftFoot"]).origin
			var hip_angle := rad_to_deg((knee - hip).angle_to(Vector3.DOWN))
			var knee_angle := rad_to_deg((knee - hip).angle_to(ankle - knee))
			if not is_nan(hip_previous):
				hip_rate = maxf(hip_rate, absf(hip_angle - hip_previous) / step_seconds)
				knee_rate = maxf(knee_rate, absf(knee_angle - knee_previous) / step_seconds)
				if absf(hip_angle - hip_previous) / step_seconds < 1.0:
					static_seconds += step_seconds
			hip_previous = hip_angle
			knee_previous = knee_angle
		if tier == 0:
			baseline = Vector2(lift, reach)
			reference_rate = hip_rate
		_expect(absf(lift - baseline.x) < 0.002 and absf(reach - baseline.y) < 0.008,
			"%.0f m swing keeps the 50 m relative lift and reach (%.4f/%.4f)" % [height_m, lift, reach])
		_expect(hip_rate <= reference_rate * 1.02 + 1.0 and knee_rate <= reference_rate * 3.0 + 1.0,
			"%.0f m leg motion is not stretched (hip %.1f deg/s vs %.1f)" % [height_m, hip_rate, reference_rate])
		var expected_hold: float = window - float(GigantGiantSimulation.get_profile(0).swing_window_s)
		_expect(absf(static_seconds - expected_hold) < 0.05,
			"%.0f m holds the leg still for the size-scaled hover (%.3f s, expected %.3f s)" %
			[height_m, static_seconds, expected_hold])
		var ratio: float = height_m / 25.2
		var sway_scale := clampf(pow(3.5 / ratio, 0.62), 0.30, 1.0)
		var expected_sway: float = 0.058 / 1.7047 * lerpf(0.62, 1.0, sway_scale)
		_expect(absf(sway - expected_sway) < 0.0015,
			"%.0f m pelvis sway follows the gba size curve (%.4f vs %.4f of height)" %
			[height_m, sway, expected_sway])
		print("[stage3-sandbox] %.0f m gait: lift/height=%.4f reach=%.4f sway=%.4f hover=%.3fs hip=%.1f deg/s (window %.3f s)" %
			[height_m, lift, reach, sway, static_seconds, hip_rate, window])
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
