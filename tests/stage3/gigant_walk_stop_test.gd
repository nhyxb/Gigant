extends SceneTree
## Headless integration test for ADR-21 R3 formal walk-stop ("后脚靠前脚") and motion polish.
## Run with: godot --headless --path . --fixed-fps 60 --script res://tests/stage3/gigant_walk_stop_test.gd

const Loader = preload("res://scripts/characters/gigant_character_loader.gd")
const Actor = preload("res://scripts/characters/gigant_giant_actor.gd")
const Main = preload("res://scripts/main/main.gd")
const Scene = preload("res://scenes/main/main.tscn")

const SEED := 20261204
const DT := 1.0 / 60.0

var _failures := 0


func _initialize() -> void:
	_run.call_deferred()


func _expect(cond: bool, msg: String) -> void:
	if not cond:
		_failures += 1
		printerr("[stage3-walk-stop] FAIL: ", msg)


func _world_point(origin: GigantFloatingOrigin, local: Vector3) -> Vector3:
	var at := origin.global_from_local(local)
	var offset: Vector3 = at["offset"]
	return Vector3(float(at["chunk_x"]) * 64.0 + offset.x, offset.y, float(at["chunk_z"]) * 64.0 + offset.z)


func _run() -> void:
	root.size = Vector2i(1280, 720)
	var vrm := "res://assets/external/characters/giant.vrm"
	var has_vrm := FileAccess.file_exists(vrm)

	var variants: Array[Dictionary] = [{"label": "whitebox", "paths": ([] as Array[String])}]
	if has_vrm:
		variants.append({"label": "vrm", "paths": ([vrm] as Array[String])})

	for variant: Dictionary in variants:
		var label: String = variant["label"]
		var paths: Array[String] = variant["paths"]
		await _test_tiers_and_phases(label, paths)
		await _test_reanchor_and_interrupts(label, paths)
		await _test_turn_dynamics(label, paths)

	await _test_formal_main_round(has_vrm)

	print("[stage3-walk-stop] failures=%d real_vrm=%s" % [_failures, str(has_vrm)])
	quit(0 if _failures == 0 else 1)


func _make_rigged_sim(tier: int, paths: Array[String]) -> Dictionary:
	var height := GigantTerrainHeight.new()
	height.world_seed = SEED
	var city := GigantCityGenerator.new()
	var profile := GigantQualityProfile.new()
	_expect(city.setup(SEED, height) and profile.load_from_file("res://data/profiles/gigant_profile_linux.json"),
		"setup city & profile")
	var origin := GigantFloatingOrigin.new()
	root.add_child(origin)
	var core := GigantWorldCore.new()
	var actor := Actor.new()
	root.add_child(actor)
	actor.setup(height, origin, paths, core)
	origin.register_node(actor)
	var sim := GigantGiantSimulation.new()
	_expect(sim.setup(profile, height, city, SEED, tier, 0, 0, Vector3.ZERO), "setup sim tier %d" % tier)
	sim.attach_world_core(core)
	var p := GigantGiantSimulation.get_profile(tier)
	actor.commit_collision(p, 1)
	return {"origin": origin, "actor": actor, "sim": sim, "profile": p}


func _free_rigged_sim(ctx: Dictionary) -> void:
	(ctx["actor"] as Node).queue_free()
	(ctx["origin"] as Node).queue_free()
	await process_frame


func _test_tiers_and_phases(label: String, paths: Array[String]) -> void:
	for tier: int in [0, 2, 4, 6]:
		var ctx := _make_rigged_sim(tier, paths)
		var origin: GigantFloatingOrigin = ctx["origin"]
		var actor: Actor = ctx["actor"]
		var sim: GigantGiantSimulation = ctx["sim"]
		var profile: Dictionary = ctx["profile"]
		var h_m: float = profile["height_m"]
		var walk_speed: float = profile["active_walk_speed_mps"]

		# Test both direct STOP_SETTLE (release in double support) and STOP_SWING -> STOP_SETTLE (release mid-swing).
		var phase_targets: Array[Dictionary] = [
			{"name": "left_double", "min_p": 0.02, "max_p": 0.08, "expect_swing": false},
			{"name": "right_swing", "min_p": 0.24, "max_p": 0.36, "expect_swing": true},
			{"name": "right_double", "min_p": 0.52, "max_p": 0.58, "expect_swing": false},
			{"name": "left_swing", "min_p": 0.74, "max_p": 0.86, "expect_swing": true},
		]
		for target: Dictionary in phase_targets:
			# Walk until target phase range.
			var reached := false
			for _w in 420:
				sim.step_controlled(DT, Vector2.DOWN)
				var st := sim.get_state()
				actor.present(st, DT)
				await process_frame
				var gp := float(st["gait_phase"])
				if gp >= float(target["min_p"]) and gp <= float(target["max_p"]) and _w >= 20:
					reached = true
					break
			_expect(reached, "%s %0.fm reached phase %s" % [label, h_m, target["name"]])

			var saw_swing := false
			var saw_settle := false
			var returned_idle := false
			var settle_lead_anchor := Vector3.INF
			var max_lead_slip := 0.0
			var max_speed := 0.0
			var prev_root := _world_point(origin, actor.global_position)
			var all_reachable := true
			var settle_frames := 0

			var max_stop_frames := maxi(360, ceili(float(profile["cycle_seconds"]) * 1.4 / DT))
			for _s in max_stop_frames:
				sim.step_controlled(DT, Vector2.ZERO)
				var st := sim.get_state()
				actor.present(st, DT)
				await process_frame
				var root_world := _world_point(origin, actor.global_position)
				var inst_speed := Vector2(root_world.x - prev_root.x, root_world.z - prev_root.z).length() / DT
				max_speed = maxf(max_speed, inst_speed)
				prev_root = root_world

				var sp := int(st["stop_phase"])
				if sp == GigantGiantSimulation.STOP_SWING:
					saw_swing = true
				elif sp == GigantGiantSimulation.STOP_SETTLE:
					saw_settle = true
					settle_frames += 1
					var lead := int(st["stop_lead_foot"])
					var lead_solved: Dictionary = actor._solved[lead]
					var trail_solved: Dictionary = actor._solved[1 - lead]
					all_reachable = all_reachable and bool(lead_solved.get("reachable", false)) and bool(trail_solved.get("reachable", false))
					if settle_frames > 2:
						var lw := _world_point(origin, lead_solved["sole"])
						if settle_lead_anchor == Vector3.INF:
							settle_lead_anchor = lw
						else:
							max_lead_slip = maxf(max_lead_slip, Vector2(lw.x - settle_lead_anchor.x, lw.z - settle_lead_anchor.z).length())
				elif sp == GigantGiantSimulation.STOP_NONE and (saw_settle or saw_swing):
					returned_idle = true
					break

			_expect(bool(target["expect_swing"]) == saw_swing,
				"%s %.0fm %s swing=%s (expected %s)" % [label, h_m, target["name"], str(saw_swing), str(target["expect_swing"])])
			_expect(saw_settle and returned_idle,
				"%s %.0fm %s settled -> idle cleanly" % [label, h_m, target["name"]])
			_expect(max_speed <= walk_speed * 1.18 + 0.05,
				"%s %.0fm %s bounded stop carry speed (%.2f <= %.2f)" % [label, h_m, target["name"], max_speed, walk_speed * 1.18])
			_expect(max_lead_slip <= h_m * 0.025,
				"%s %.0fm %s front foot locked slip %.3fm (limit %.3fm)" % [label, h_m, target["name"], max_lead_slip, h_m * 0.025])
			_expect(all_reachable, "%s %.0fm %s IK reachable throughout stop" % [label, h_m, target["name"]])

			if actor._solved.size() == 2:
				var l_local := actor.to_local(actor._solved[0]["sole"])
				var r_local := actor.to_local(actor._solved[1]["sole"])
				_expect(absf(l_local.z - r_local.z) <= h_m * 0.05,
					"%s %.0fm %s back foot closed beside front foot (|dZ|=%.3fm)" % [label, h_m, target["name"], absf(l_local.z - r_local.z)])

		print("[stage3-walk-stop] %s tier=%d (%.0fm) all stop phases PASS" % [label, tier, h_m])
		await _free_rigged_sim(ctx)


func _test_reanchor_and_interrupts(label: String, paths: Array[String]) -> void:
	var ctx := _make_rigged_sim(2, paths) # 200m
	var origin: GigantFloatingOrigin = ctx["origin"]
	var actor: Actor = ctx["actor"]
	var sim: GigantGiantSimulation = ctx["sim"]
	var speed: float = ctx["profile"]["active_walk_speed_mps"]

	for _w in 80:
		sim.step_controlled(DT, Vector2.DOWN)
		actor.present(sim.get_state(), DT)
		await process_frame

	# Trigger stop and re-anchor mid STOP_SETTLE.
	var reanchored := false
	var prev_world := _world_point(origin, actor.global_position)
	var max_jump := 0.0
	for _s in 90:
		sim.step_controlled(DT, Vector2.ZERO)
		var st := sim.get_state()
		actor.present(st, DT)
		await process_frame
		var now_world := _world_point(origin, actor.global_position)
		max_jump = maxf(max_jump, now_world.distance_to(prev_world))
		prev_world = now_world
		if not reanchored and int(st["stop_phase"]) == GigantGiantSimulation.STOP_SETTLE and float(st["stop_progress"]) > 0.35:
			origin.update_reference_position(Vector3(640.0, 0.0, -512.0))
			reanchored = true
	_expect(reanchored and max_jump <= speed * DT * 1.8 + 0.01,
		"%s floating origin shift mid-stop stays continuous (jump=%.3fm)" % [label, max_jump])

	# Interrupt mid-stop by resuming walk.
	for _w in 60:
		sim.step_controlled(DT, Vector2.DOWN)
		actor.present(sim.get_state(), DT)
		await process_frame
	for _s in 12:
		sim.step_controlled(DT, Vector2.ZERO)
		actor.present(sim.get_state(), DT)
		await process_frame
	sim.step_controlled(DT, Vector2.DOWN)
	var walk_resume := sim.get_state()
	actor.present(walk_resume, DT)
	await process_frame
	_expect(int(walk_resume["stop_phase"]) == GigantGiantSimulation.STOP_NONE and bool(walk_resume["moving"]),
		"%s resuming walk cancels stop cleanly" % label)

	# Interrupt mid-stop by requesting sit toggle.
	for _s in 15:
		sim.step_controlled(DT, Vector2.ZERO)
		actor.present(sim.get_state(), DT)
		await process_frame
	_expect(sim.request_sit_toggle(), "%s sit toggle allowed during stop" % label)
	for _sit in 65:
		sim.step_controlled(DT, Vector2.ZERO)
		actor.present(sim.get_state(), DT)
		await process_frame
	_expect(actor.sitting_amount > 0.99 and int(sim.get_state()["stop_phase"]) == GigantGiantSimulation.STOP_NONE,
		"%s sit interrupt cancels stop and reaches full sit" % label)

	await _free_rigged_sim(ctx)


func _test_turn_dynamics(label: String, paths: Array[String]) -> void:
	var ctx := _make_rigged_sim(0, paths)
	var actor: Actor = ctx["actor"]
	var sim: GigantGiantSimulation = ctx["sim"]

	# Walk in a sharp curve (turn left) and verify head leads turn smoothly without NaN.
	var max_head_turn := 0.0
	for i in 60:
		var ang := float(i) * DT * 1.1
		sim.step_controlled(DT, Vector2(sin(ang), cos(ang)))
		actor.present(sim.get_state(), DT)
		await process_frame
		max_head_turn = maxf(max_head_turn, absf(actor._turn_head_yaw))
	_expect(max_head_turn > 0.05 and is_finite(actor._turn_head_yaw),
		"%s curved walk drives smooth hierarchical turn dynamics (max_head=%.3f rad)" % [label, max_head_turn])

	# Straighten out and verify turn dynamics return cleanly toward 0.
	var final_dir := Vector2(sin(1.1), cos(1.1))
	for _i in 60:
		sim.step_controlled(DT, final_dir)
		actor.present(sim.get_state(), DT)
		await process_frame
	_expect(absf(actor._turn_head_yaw) < 0.01 and absf(actor._turn_lean) < 0.005,
		"%s straight walk zeros out turn offsets cleanly" % label)

	await _free_rigged_sim(ctx)


func _test_formal_main_round(has_vrm: bool) -> void:
	var main_round := Scene.instantiate() as Main
	if not has_vrm:
		main_round.model_paths = [] as Array[String]
	root.add_child(main_round)
	_expect(main_round.choose_role(Main.Role.GIANT), "formal Main starts giant role")
	for _f in 10:
		await physics_frame
	main_round.input.get_state().key_action(KEY_W, true)
	for _w in 70:
		await physics_frame
	main_round.input.get_state().key_action(KEY_W, false)
	var saw_stop := false
	for _s in 120:
		await physics_frame
		if int(main_round.simulation.get_state()["stop_phase"]) != GigantGiantSimulation.STOP_NONE:
			saw_stop = true
		elif saw_stop:
			break
	_expect(saw_stop and int(main_round.simulation.get_state()["stop_phase"]) == GigantGiantSimulation.STOP_NONE,
		"formal Main walk -> stop -> idle cycle completes")
	main_round.queue_free()
	await process_frame
