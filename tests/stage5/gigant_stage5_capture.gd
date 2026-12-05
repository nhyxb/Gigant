extends "res://tests/stage4/gigant_stage4_capture.gd"
## Dynamic Mobile and Forward+ capture of the first stage 5 presentation pass.

const HEIGHTS := [800, 1600, 3200, 6400, 51200, 102400]


func _capture_giant() -> void:
	await _start_round(Sandbox.Role.GIANT)
	await _shot("0050m-baseline")
	var world := _sandbox.world
	var target := _find_building(_sandbox, false)
	var sole := _sandbox.giant.global_position + Vector3(10.0, 0.0, 12.0)
	var rim := world.origin.global_from_local(sole)
	_commit_impact(rim, 0)
	await _detail_shot("0050m-foot-edge-dust", rim, 11.5)
	for height_m: int in HEIGHTS:
		var tier := roundi(log(float(height_m) / 50.0) / log(2.0))
		if height_m == 6400:
			await _capture_continuous_transition(tier)
		else:
			_expect(_sandbox.simulation.request_tier(tier), "start tier %d" % tier)
		await _wait(func() -> bool: return _sandbox.simulation.get_state().tier == tier, 600, "settle tier")
		await _wait(func() -> bool: return world.terrain.get_stats().pending_surface_levels == 0,
				90, "settle surface coverage")
		for frame in 40:
			await process_frame
		_sandbox._pitch = -0.68
		_sandbox._yaw = _sandbox.giant.rotation.y + PI
		await _shot("%06dm-third-person" % height_m)
		if height_m == 6400 or height_m == 102400:
			_sandbox._pitch = -0.36
			for frame in 6:
				await process_frame
			await _shot("%06dm-horizon" % height_m)
		_sandbox.hud.action_requested.emit(&"camera")
		_sandbox._pitch = -1.41
		_sandbox._yaw = _sandbox.giant.rotation.y + PI
		for frame in 12:
			await process_frame
		await _moving_shot(height_m)
		_sandbox.hud.action_requested.emit(&"camera")
		await physics_frame

	if not target.is_empty():
		var point := _building_point(target)
		# Return to the city used for the recovery fixture after the movement shots.
		_sandbox.simulation = GigantGiantSimulation.new()
		_expect(_sandbox.simulation.setup(world.profile, world.height, world.city, world.WORLD_SEED, 11,
				point.chunk_x, point.chunk_z, point.offset), "reposition high-tier capture at the city")
		_sandbox.simulation.attach_world_core(world.authority)
		for frame in 24:
			await process_frame
		_commit_impact(point, 11)
		_expect(world.authority.is_destroyed(point.chunk_x, point.chunk_z, target.id), "macro hit destroys the fixture")
		await _shot("102400m-atmospheric-impact")
	_expect(_sandbox.simulation.request_tier(0), "request direct return to 50 m")
	world.prepare_tier_view(50.0)
	await _wait(func() -> bool: return _sandbox.simulation.get_state().tier == 0, 1500, "direct descent")
	await _wait(func() -> bool: return world._prefetched_city.is_empty() and _ring_settled(world, S0),
			1200, "bounded near city mount")
	await _shot("0050m-return")
	if not target.is_empty():
		_expect(not world.city_renderer.lookup_building(target.id).exists, "the macro footprint stays cleared")
		await _detail_shot("0050m-remaining-footprint", _building_point(target), 48.0)
	print("[stage5] city batch peak=%d" % world._city_commit_peak)
	_sandbox.queue_free()
	await process_frame


# One camera and one world position before, through, and after the request.
# Capturing only settled height tiers hides any one-frame proxy/texture pop.
func _capture_continuous_transition(tier: int) -> void:
	var world := _sandbox.world
	_sandbox._pitch = -0.90
	_sandbox._yaw = _sandbox.giant.rotation.y + PI
	# Settle the preceding first-to-third-person switch before recording.
	for frame in 16:
		await process_frame
	var forward := -Basis(Vector3.UP, _sandbox._yaw).z
	var mark := world.origin.global_from_local(_sandbox.giant.global_position + forward * 1400.0)
	_commit_impact(mark, tier - 1)
	var folder := _output.path_join("transition-003200-006400")
	_expect(DirAccess.make_dir_recursive_absolute(folder) == OK, "create transition capture directory")
	RenderingServer.render_loop_enabled = true
	var settled_frames := 0
	var peak := Vector2i.ZERO
	for frame in 480:
		if frame == 12:
			_expect(_sandbox.simulation.request_tier(tier), "request 6,400 m during recording")
		await process_frame
		await RenderingServer.frame_post_draw
		var state: Dictionary = _sandbox.simulation.get_state()
		var calls := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)
		var tris := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
		peak = Vector2i(maxi(peak.x, calls), maxi(peak.y, tris))
		if frame % 2 == 0:
			var path := folder.path_join("%04d.png" % (frame / 2))
			_expect(root.get_texture().get_image().save_png(path) == OK, "write continuous transition frame")
		if state.tier == tier and world.terrain.get_stats().pending_surface_levels == 0:
			settled_frames += 1
			if settled_frames == 30:
				print("[stage5] continuous transition settled at frame=%d calls=%d tris=%d" % [frame, peak.x, peak.y])
				break
		else:
			settled_frames = 0
	RenderingServer.render_loop_enabled = false
	_expect(settled_frames == 30, "continuous capture reaches a settled 6,400 m")
	_expect(peak.x > 0 and peak.x < _limits.x and peak.y > 0 and peak.y < _limits.y,
			"continuous transition stays within render budget")
	_peak = Vector2i(maxi(_peak.x, peak.x), maxi(_peak.y, peak.y))


func _moving_shot(height_m: int) -> void:
	var initial := _sandbox.world.origin.global_from_local(_sandbox.camera.global_position)
	var peak := Vector2i.ZERO
	RenderingServer.render_loop_enabled = true
	_sandbox.input.get_state().key_action(KEY_W, true)
	for frame in 30:
		await process_frame
		await RenderingServer.frame_post_draw
		var calls := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)
		var tris := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
		peak = Vector2i(maxi(peak.x, calls), maxi(peak.y, tris))
		if frame % 3 == 0:
			var filename := "%06dm-moving-%02d.png" % [height_m, frame / 3]
			_expect(root.get_texture().get_image().save_png(_output.path_join(filename)) == OK, filename)
	_sandbox.input.get_state().key_action(KEY_W, false)
	var final := _sandbox.world.origin.global_from_local(_sandbox.camera.global_position)
	_expect(initial != final, "camera traverses the world at %d m" % height_m)
	_expect(peak.x > 0 and peak.x < _limits.x and peak.y > 0 and peak.y < _limits.y,
			"moving at %d m stays within render budget" % height_m)
	_peak = Vector2i(maxi(_peak.x, peak.x), maxi(_peak.y, peak.y))
	var active_shadow: bool = _sandbox.world.terrain.get_stats().giant_shadow
	print("[stage5] height=%d moving calls=%d tris=%d foreground=%s shadow=%s" % [
		height_m, peak.x, peak.y, _sandbox._giant_presentation._layer.visible, active_shadow])
	RenderingServer.render_loop_enabled = false
