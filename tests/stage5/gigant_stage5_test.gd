extends "res://tests/stage4/gigant_presentation_test.gd"
## Headless contracts for render spaces, rolling masks, apex support and near-field recovery.

func _run() -> void:
	var sandbox := Scene.instantiate() as Sandbox
	sandbox.model_paths = []
	root.add_child(sandbox)
	_expect(sandbox.choose_role(Sandbox.Role.GIANT), "giant round starts")
	var world := sandbox.world
	await _wait(func() -> bool: return _ring_settled(world, S0), 600, "initial close city")
	await _check_walk_hold(sandbox)
	await _check_dust_lifetime()
	await _check_extreme_view_and_recovery(sandbox)
	sandbox.queue_free()
	await process_frame
	print("[stage5] failures=", _failures)
	quit(0 if _failures == 0 else 1)


func _check_dust_lifetime() -> void:
	var effects := GigantImpactEffects.new()
	root.add_child(effects)
	var material := StandardMaterial3D.new()
	_expect(effects.setup(material, material, material, 16, 16, 4), "isolated contact effect fixture")
	effects.configure(4, 8)
	var impact := {"chunk_x": 0, "chunk_z": 0, "offset": Vector3.ZERO,
		"footprint_width_m": 2.9, "footprint_length_m": 7.2, "shock_radius_m": 5000.0}
	effects.present_impact(impact, 50.0)
	effects.advance(0.05)
	var stats := effects.get_stats()
	_expect(stats.dust == 8 and stats.rings == 0 and effects.get_node_or_null("DustRings") == null,
			"a wide shock radius cannot create a ground dust disc")
	for sample in 10:
		effects.advance(0.1)
	_expect(effects.get_stats().dust == 0, "the light rim dust clears within one second")
	effects.queue_free()
	await process_frame


func _check_walk_hold(sandbox: Sandbox) -> void:
	_expect(sandbox.simulation.request_tier(4), "request 800 m")
	await _wait(func() -> bool: return sandbox.simulation.get_state().tier == 4, 120, "800 m commit")
	var actor := sandbox.giant
	sandbox._yaw = actor.rotation.y + PI
	sandbox.input.get_state().key_action(KEY_W, true)
	var last_foot := -1
	var last := Vector2.ZERO
	var peak := 0.0
	var hold_pairs := 0
	for frame in 210:
		await physics_frame
		var foot := actor._support_foot
		if foot < 0 or actor._walk.apex_foot() != 1 - foot or actor._solved.size() != 2:
			last_foot = -1
			continue
		var solved: Dictionary = actor._solved[foot]
		if not solved.get("grounded", false):
			last_foot = -1
			continue
		var point := sandbox.world.origin.global_from_local(solved["sole"])
		var offset: Vector3 = point["offset"]
		var position := Vector2(float(point["chunk_x"]) * 64.0 + offset.x,
				float(point["chunk_z"]) * 64.0 + offset.z)
		if foot == last_foot:
			hold_pairs += 1
			peak = maxf(peak, last.distance_to(position))
		last = position
		last_foot = foot
	sandbox.input.get_state().key_action(KEY_W, false)
	print("[stage5] apex support consecutive=%d maximum horizontal drift=%.5fm" % [hold_pairs, peak])
	_expect(hold_pairs > 20 and peak < 0.08, "support sole stays on its world anchor during the apex")


func _check_extreme_view_and_recovery(sandbox: Sandbox) -> void:
	var world := sandbox.world
	var giant := sandbox.giant
	var layer := sandbox._giant_presentation
	var home := _find_building(sandbox, false)
	_expect(not home.is_empty(), "building fixture for direct recovery")
	_expect(sandbox.simulation.request_tier(GigantGiantSimulation.MAX_TIER), "request 102,400 m")
	await _wait(func() -> bool: return sandbox.simulation.get_state().tier == GigantGiantSimulation.MAX_TIER,
			240, "102,400 m commit")
	for frame in 100:
		await process_frame
	var state := sandbox.simulation.get_state()
	_expect(absf(angle_difference(giant.rig.root.rotation.y, giant.rotation.y)) < 0.001,
			"the normalized rig carries the physical actor yaw")
	_expect(state.height_m == 102400.0 and is_equal_approx(giant.rig.root.scale.y, 1.0) and
			giant.rig.root.get_parent() == layer.foreground and giant._distant.root.get_parent() == layer.silhouette,
			"the largest tier uses a unit rig and two isolated render passes")
	_expect(layer.foreground.find_world_3d() != root.find_world_3d() and
			layer.silhouette.find_world_3d() != layer.foreground.find_world_3d(),
			"the foreground and silhouette cannot draw world geometry")
	_expect(layer.foreground_camera.near < 0.01 and layer.foreground_camera.far == 8.0 and
			sandbox.camera.near > 10.0 and sandbox.camera.far > 300000.0,
			"foreground depth stays normalized while the main view covers hundreds of kilometres")
	var stats := world.terrain.get_stats()
	_expect(stats.giant_shadow and stats.macro_blend > 0.95 and world._clouds.visible,
			"macro geography, the cloud sheet and projected ground shadow are active")
	_check_rolling_mask(world.terrain)

	if not home.is_empty():
		var x: int = home.chunk_x
		var z: int = home.chunk_z
		var offset := Vector3(float(home.pos_wx) - x * 64.0, 0.0, float(home.pos_wz) - z * 64.0)
		_expect(world.authority.submit_contact(2, 987654, GigantGiantSimulation.MAX_TIER, x, z, offset, 0.0),
				"largest seat imprint commits")
		world.present_impacts(world.authority.drain_impacts())
		_expect(world.authority.is_destroyed(x, z, home.id), "macro stamp destroys the fixture's permanent ID")
	_expect(sandbox.simulation.request_tier(0), "request one-step descent to 50 m")
	world.prepare_tier_view(50.0)
	await _wait(func() -> bool: return sandbox.simulation.get_state().tier == 0, 800, "50 m commit")
	await _wait(func() -> bool: return world._prefetched_city.is_empty() and _ring_settled(world, S0),
			900, "settled close city")
	_expect(giant.rig.root.get_parent() == giant and not world.terrain.get_stats().giant_shadow,
			"normal near-depth rendering resumes at 50 m")
	_expect(world._city_commit_peak <= (16 if world.mobile else 48), "city batches never exceed the frame cap")
	if not home.is_empty():
		_expect(world.city_renderer.get_stats().s0_ruins == 0 and not world.city_renderer.lookup_building(home.id).get("exists", false),
				"near city preserves the clearing inside the largest seat footprint")
	_expect(world.city_renderer.verify_all_mappings().ok, "world-stream IDs stay aligned through the direct transition")


func _check_rolling_mask(terrain: GigantTerrain) -> void:
	# Retained texels are addressed by their world cells, even across the atlas wrap.
	var level := mini(2, terrain.get_level_count() - 1)
	var window := terrain.get_level_stats(level)
	var x := int(window.start_cell_x) + 56
	var z := int(window.start_cell_z) + 56
	var slot := Vector2i(GigantTerrain.slot_index(x), GigantTerrain.slot_index(z))
	var prior := terrain.read_surface_slot(level, slot.x, slot.y)
	var spacing := int(window.spacing)
	var centre := Vector3((x + 7) * spacing, 0, (z + 11) * spacing)
	terrain.set_camera_global(0, 0, centre)
	_expect(terrain.read_surface_slot(level, slot.x, slot.y) == prior,
			"rolling coarse windows preserve overlapping RGBA coverage")
	var cities := 0
	var roads := 0
	for iz in range(0, 129, 2):
		for ix in range(0, 129, 2):
			var texel := terrain.read_surface_slot(level, ix, iz)
			cities += int(texel.g > 0.1)
			roads += int(texel.r > 0.03)
	print("[stage5] coarse city samples=%d corridor samples=%d spacing=%dm" % [cities, roads, spacing])
	_expect(cities > 8 and roads > 16, "regional surfaces retain city and corridor coverage past the local rings")
