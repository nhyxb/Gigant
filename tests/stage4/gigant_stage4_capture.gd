extends "res://tests/stage4/gigant_presentation_test.gd"
## Draw the production sandbox with Vulkan, recording captures and render counters.
## godot --path . --rendering-method mobile --fixed-fps 120 --script res://tests/stage4/gigant_stage4_capture.gd -- builds/stage4-captures/mobile

var _sandbox: Sandbox
var _output: String
var _limits: Vector2i
var _peak := Vector2i.ZERO


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1 or DisplayServer.get_name() == "headless":
		printerr("A Vulkan display and one capture directory are required.")
		quit(2)
		return
	_output = args[0] if args[0].is_absolute_path() else ProjectSettings.globalize_path("res://" + args[0])
	if DirAccess.make_dir_recursive_absolute(_output) != OK:
		quit(2)
		return
	var mobile := RenderingServer.get_current_rendering_method() == "mobile"
	_limits = Vector2i(180, 450000) if mobile else Vector2i(600, 1500000)
	RenderingServer.render_loop_enabled = false
	await _capture_giant()
	await _capture_human()
	RenderingServer.render_loop_enabled = true
	print("[capture] peak calls=%d tris=%d failures=%d" % [_peak.x, _peak.y, _failures])
	quit(0 if _failures == 0 else 1)


func _start_round(role: int) -> void:
	_sandbox = Scene.instantiate() as Sandbox
	root.add_child(_sandbox)
	_sandbox._capture_mouse = false
	_expect(_sandbox.choose_role(role), "round starts")
	var world := _sandbox.world
	await _wait(func() -> bool: return _stream_settled(world), 2400, "initial streaming", 90000)
	print("[capture] city=%s rig=%s" % [_sandbox.world.catalog_report.mode, _sandbox.giant.rig.source])


func _capture_giant() -> void:
	await _start_round(Sandbox.Role.GIANT)
	var sandbox := _sandbox
	var world := sandbox.world
	await _shot("01-50m-third-person")
	sandbox.hud.action_requested.emit(&"camera")
	sandbox._pitch = -1.31
	await _walk_until(sandbox, 1)
	await _shot("02-50m-first-person-walking")
	await _check_interpolated_walk()
	var home := _find_loaded_building(sandbox)
	if not home.is_empty():
		await _impact_closeup(home, 0, "03-50m-impact")
	# Keep the actor in the same region for the return capture.
	for tier in [1, 2, 3]:
		await _change_tier(sandbox, 1, tier)
		await _wait(func() -> bool: return _ring_settled(world, S0), 600, "settle near city")
		await _shot("04-%dm-first-person" % (50 << tier))
	var city: Dictionary = world.city_renderer.get_stats()
	if world.catalog_report.kenney_ids.size() == world.catalog_report.archetype_count:
		_expect(city.s0_lod0 + city.s0_lod1 > 0 and city.s0_lod2 == 0,
				"400 m retains the real Kenney meshes")
	elif world.catalog_report.kenney_ids.is_empty():
		_expect(city.s0_buildings == city.s0_lod2, "400 m fallback still uses palette LOD2")
	home = _find_building(sandbox, false)
	if not home.is_empty():
		await _impact_closeup(home, 3, "05-400m-impact", 180.0)

	for tier in [4, 5, 6]:
		await _change_tier(sandbox, 1, tier)
	var strike: Dictionary = world.origin.global_from_local(sandbox.giant.global_position + Vector3(185, 0, 550))
	_commit_impact(strike, 6)
	await _shot("06-3200m-macro-footprint")
	_expect(world.footprints.get_stats().visible_footprints > 0, "3,200 m draws a vector footprint")
	for tier in [7, 8, 9, 10]:
		await _change_tier(sandbox, 1, tier)
	var target := _find_building(sandbox, false)
	_expect(not target.is_empty(), "an intact building is available for macro restoration")
	if not target.is_empty():
		_commit_impact(_building_point(target), 10)
	var distant: Dictionary = world.origin.global_from_local(sandbox.giant.global_position + Vector3(4700, 0, 18000))
	_commit_impact(distant, 10)
	await _shot("07-51200m-macro-footprints")
	_expect(world.footprints.get_stats().visible_footprints >= 2, "51,200 m draws the macro outlines")
	for tier in range(9, -1, -1):
		await _change_tier(sandbox, -1, tier)
	await _wait(func() -> bool: return _ring_settled(world, S0), 900, "close city has streamed in")
	if not target.is_empty():
		_expect(not world.city_renderer.lookup_building(target.id).exists, "the macro footprint stays cleared")
		await _detail_shot("08-return-to-50m-footprint", _building_point(target), 37.0)
	await _shot("09-return-to-50m-first-person")
	sandbox.queue_free()
	await process_frame


func _check_interpolated_walk() -> void:
	_expect(Engine.get_physics_ticks_per_second() == 60, "the sandbox runs 60 Hz physics")
	var samples := 0
	var advancing := 0
	var previous := _sandbox.camera.get_global_transform_interpolated().origin
	_sandbox.input.get_state().key_action(KEY_W, true)
	for i in 96:
		await process_frame
		var now := _sandbox.camera.get_global_transform_interpolated().origin
		var distance := previous.distance_to(now)
		if distance < 50.0: # Ignore floating-origin shifts.
			samples += 1
			if distance > 0.002:
				advancing += 1
		previous = now
	_sandbox.input.get_state().key_action(KEY_W, false)
	_expect(advancing > samples * 0.65, "camera advances between physics ticks at 120 Hz")
	print("[capture] 120 Hz camera moved on %d/%d samples (60 Hz physics)" % [advancing, samples])


func _building_point(building: Dictionary) -> Dictionary:
	return {"chunk_x": building.chunk_x, "chunk_z": building.chunk_z,
			"offset": Vector3(float(building.pos_wx) - float(building.chunk_x) * 64.0, float(building.base_h),
					float(building.pos_wz) - float(building.chunk_z) * 64.0)}


func _commit_impact(point: Dictionary, tier: int) -> void:
	var world := _sandbox.world
	# The test controls the contact placement and exercises the production commit/presentation path.
	var token := 1000 + int(world.authority.get_stats().events)
	_expect(world.authority.submit_contact(0, token, tier, point.chunk_x, point.chunk_z, point.offset, 0.24),
			"controlled impact commits")
	var impacts: Array = world.authority.drain_impacts()
	world.present_impacts(impacts)
	for impact: Dictionary in impacts:
		_sandbox._start_shake(impact)
		if _sandbox.get_role() == Sandbox.Role.GIANT:
			world.soundscape.play_contact(impact)


func _impact_closeup(building: Dictionary, tier: int, label: String, distance := 27.0) -> void:
	var point := _building_point(building)
	_commit_impact(point, tier)
	_expect(_sandbox.world.authority.is_destroyed(point.chunk_x, point.chunk_z, building.id),
			"controlled impact destroys its target")
	await _detail_shot(label, point, distance)


func _detail_shot(label: String, point: Dictionary, distance: float) -> void:
	var world := _sandbox.world
	var observer := Camera3D.new()
	observer.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	observer.far = _sandbox.camera.far
	observer.near = 0.15
	observer.fov = 67.0
	_sandbox.add_child(observer)
	var target: Vector3 = world.local_point(point)
	target.y = world.ground_at(target, true)
	observer.look_at_from_position(target + Vector3(-0.30, 0.86, 0.52) * distance, target)
	observer.make_current()
	await _shot(label, observer)
	_sandbox.camera.make_current()
	observer.queue_free()


func _capture_human() -> void:
	await _start_round(Sandbox.Role.HUMAN)
	_sandbox.hud.action_requested.emit(&"camera")
	var world := _sandbox.world
	var centre := _sandbox.human.global_position + Vector3(6.0, 0.0, 0.0)
	centre.y = world.ground_at(centre)
	var point: Dictionary = world.origin.global_from_local(centre)
	_commit_impact(point, 0)
	_sandbox._yaw = 0.0
	_sandbox.input.get_state().key_action(KEY_D, true)
	for frame in 118:
		await physics_frame
	_sandbox.input.get_state().key_action(KEY_D, false)
	for frame in 24:
		await physics_frame
	_expect(world.stream.get_stats().footprint_proxy_shapes > 0, "the human entered the convex hull proxy")
	await _detail_shot("10-human-at-crater-floor", point, 6.5)
	_sandbox.queue_free()
	await process_frame


func _shot(label: String, observer: Camera3D = null) -> void:
	var world := _sandbox.world
	RenderingServer.render_loop_enabled = true
	for frame in 3:
		await process_frame
		if observer != null:
			world._update_footprints(observer, observer.global_transform)
		await RenderingServer.frame_post_draw
	var calls := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)
	var tris := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
	_peak = Vector2i(maxi(_peak.x, calls), maxi(_peak.y, tris))
	var stats: Dictionary = world.city_renderer.get_stats()
	var effects: Dictionary = world.effects.get_stats()
	print("[capture] %s calls=%d tris=%d lod2=%d ruins=%d outlines=%d debris=%d dust=%d rings=%d" %
			[label, calls, tris, stats.s0_lod2, stats.s0_ruins, world.footprints.get_stats().visible_footprints,
			effects.debris, effects.dust, effects.rings])
	_expect(calls > 0 and calls < _limits.x and tris > 0 and tris < _limits.y, label + " stays within render budget")
	_expect(root.get_texture().get_image().save_png(_output.path_join(label + ".png")) == OK, label + " PNG saved")
	RenderingServer.render_loop_enabled = false
