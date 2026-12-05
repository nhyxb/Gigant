extends SceneTree
## ADR-20. Run with godot --headless --path . --script res://tests/stage4/gigant_world_destruction_test.gd

const Main = preload("res://scripts/main/main.gd")
const MainScene = preload("res://scenes/main/main.tscn")
const Catalog = preload("res://scripts/world/gigant_building_catalog.gd")
const TERRAIN_SHADER = preload("res://assets/shaders/gigant_terrain_clipmap.gdshader")
const SEED := 20261204
const LEFT := 0
const RIGHT := 1
const SEAT := 2
const PHYSICS := 0
const S0 := 1
const S1 := 2

var failures := 0
var height := GigantTerrainHeight.new()
var city := GigantCityGenerator.new()
var quality := GigantQualityProfile.new()


func _initialize() -> void:
	_run.call_deferred()


func _expect(condition: bool, label: String) -> void:
	if not condition:
		printerr("[stage4] FAIL ", label)
		failures += 1


func _run() -> void:
	height.world_seed = SEED
	_expect(city.setup(SEED, height), "city baseline")
	_expect(quality.load_from_file("res://data/profiles/gigant_profile_android.json"), "Android baseline")
	_check_extended_tiers()
	_check_depth_scaling()
	_check_giant_grounding()
	_check_sound()
	_check_contact_shapes()
	await _check_contact_scope()
	await _check_streaming_and_destruction()
	await _check_physics()
	await _check_live_hooks()
	print("[stage4] failures=", failures)
	quit(0 if failures == 0 else 1)


func _authority() -> GigantWorldCore:
	var core := GigantWorldCore.new()
	_expect(core.setup(city, height, SEED), "world identity")
	return core


func _coordinate(wx: float, wz: float, y := 0.0) -> Dictionary:
	var cx := floori(wx / 64.0)
	var cz := floori(wz / 64.0)
	return {"chunk_x": cx, "chunk_z": cz, "offset": Vector3(wx - cx * 64, y, wz - cz * 64)}


func _submit(core: GigantWorldCore, kind: int, token: int, tier: int, wx: float, wz: float, yaw := 0.0, y := 0.0) -> bool:
	var at := _coordinate(wx, wz, y)
	return core.submit_contact(kind, token, tier, at.chunk_x, at.chunk_z, at.offset, yaw)


func _check_extended_tiers() -> void:
	var tier_400 := GigantGiantSimulation.get_profile(3)
	var tier_800 := GigantGiantSimulation.get_profile(4)
	_expect(tier_400.height_m == 400.0 and tier_800.height_m == 800.0 and
			tier_400.roaming_radius_m == 14000.0 and tier_800.stride_m == tier_400.stride_m * 2.0 and
			tier_400.camera_height_m == 376.0 and tier_800.s1_radius_m == 19200.0, "height, roam, stride and view extrapolate")
	var giant := GigantGiantSimulation.new()
	_expect(giant.setup(quality, height, city, SEED, 2, 0, 0, Vector3.ZERO), "initialize legacy 200 m tier")
	_expect(giant.request_tier_step(1, 0.5), "upgrade from 200 m")
	var early := giant.step_controlled(0.25, Vector2.ZERO)
	_expect(early.is_empty() and not giant.can_attack() and giant.get_state().height_m == 200.0, "old physics during transition")
	var upgrade := giant.step_controlled(0.25, Vector2.ZERO)
	_expect(upgrade.get("to_tier") == 3 and upgrade.collision_profile.height_m == 400.0, "400 m commits atomically")
	_expect(giant.request_tier_step(1, 0.5) and giant.step_controlled(0.5, Vector2.ZERO).get("to_tier") == 4, "800 m is reachable")

	var core := _authority()
	_expect(core.get_stats().dirty_chunks == 0, "L0 starts sparse")
	_expect(core.contact_hits_human(LEFT, 3, Transform3D.IDENTITY, Vector3(0, 0, 20), 0.27) and
			not core.contact_hits_human(LEFT, 3, Transform3D.IDENTITY, Vector3(14, 0, 0), 0.27), "400 m sole is narrow and elongated")
	var wx := -64000.0
	var wz := 64000.0
	_expect(_submit(core, LEFT, 1, 3, wx, wz, 0.63), "400 m rotated foot crosses a grid corner")
	var step: Dictionary = core.drain_impacts()[0]
	_expect(step.terrain_chunks.size() >= 4 and core.height_delta(wx, wz) < -12.0, "four-way negative-coordinate seam receives one stamp")
	_expect(not _submit(core, LEFT, 1, 3, wx, wz, 0.63) and core.drain_impacts().is_empty(), "repeated contact token is ignored")
	var before: int = core.get_stats().dirty_chunks
	_expect(_submit(core, LEFT, 2, 3, wx, wz, 0.63), "separate step at same coordinates")
	var retry: Dictionary = core.drain_impacts()[0]
	_expect(retry.terrain_chunks.is_empty() and retry.ruins.is_empty() and core.get_stats().dirty_chunks == before,
			"identical height/ID state does not grow the snapshot")
	_expect(_submit(core, SEAT, 3, 3, wx + 23.0, wz + 20.0, 0.70), "400 m rotated seat")
	var seat: Dictionary = core.drain_impacts()[0]
	_expect(seat.terrain_chunks.size() > 4 and seat.shock_radius_m == 200.0, "seat changes more than four tiles and uses separate shock scope")
	var fine_chunks: int = core.get_stats().dirty_chunks
	_expect(_submit(core, RIGHT, 4, 4, wx + 1056.0, wz + 1056.0, 0.78), "800 m rotated foot")
	var large_step: Dictionary = core.drain_impacts()[0]
	_expect(large_step.terrain_chunks.is_empty() and large_step.macro_radius_m > 0.0 and
			core.get_stats().macro_stamps == 1 and core.get_stats().dirty_chunks == fine_chunks,
			"800 m footprint uses one macro stamp without allocating fine chunks")
	print("[stage4] changed tiles 400m foot=", step.terrain_chunks.size(), " 400m seat=", seat.terrain_chunks.size(),
			" macro stamps=", core.get_stats().macro_stamps, " sparse=", core.get_stats().dirty_chunks)


func _center_depth(core: GigantWorldCore, kind: int, token: int, tier: int, wx: float) -> float:
	var at := _coordinate(wx, 0.0)
	core.submit_contact(kind, token, tier, at.chunk_x, at.chunk_z, at.offset, 0.0)
	core.drain_impacts()
	return core.height_delta(wx, 0.0)


func _check_depth_scaling() -> void:
	var core := _authority()
	var foot_depths := [1.55, 3.1, 6.2, 12.4, 24.8, 35.07, 49.6, 70.14, 99.2, 140.29, 198.4, 280.58]
	var seat_depths := [2.4, 4.8, 9.6, 19.2, 38.4, 54.31, 76.8, 108.61, 153.6, 217.22, 307.2, 434.45]
	var foot := 0.0
	var seat := 0.0
	for tier in range(GigantGiantSimulation.MAX_TIER + 1):
		var wx := 65536.0 * (tier + 1)
		foot = -_center_depth(core, LEFT, tier + 1, tier, -wx)
		seat = -_center_depth(core, SEAT, tier + 1, tier, wx)
		_expect(absf(foot - foot_depths[tier]) < 0.005 and absf(seat - seat_depths[tier]) < 0.005,
				"tier %d deepens the foot to %.2f m and the seat to %.2f m" % [tier, foot_depths[tier], seat_depths[tier]])
	print("[stage4] maximum foot depth=%.2f m seat depth=%.2f m" % [foot, seat])


func _root_gap(giant: GigantGiantSimulation, core: GigantWorldCore) -> float:
	var position: Dictionary = giant.get_state().position
	var offset: Vector3 = position.offset
	var wx := float(position.chunk_x) * 64.0 + offset.x
	var wz := float(position.chunk_z) * 64.0 + offset.z
	return offset.y - height.sample_world_base(wx, wz) - core.height_delta(wx, wz)


func _check_giant_grounding() -> void:
	# ADR-20：巨人高度与通行读取「基准高度 + L0 当前差分」，与地表和人类碰撞面同源。
	for tier: int in [0, 6]:
		var core := _authority()
		var giant := GigantGiantSimulation.new()
		var wx := 8192.0 + tier * 65536.0
		var wz := -4096.0
		var start := _coordinate(wx, wz)
		var metres := "%.0f m" % (50.0 * pow(2.0, tier))
		_expect(giant.setup(quality, height, city, SEED, tier, start.chunk_x, start.chunk_z, start.offset),
				"initialize %s grounding" % metres)
		giant.attach_world_core(core)
		_expect(_submit(core, SEAT, 1, tier, wx, wz), "seat lands under the standing %s giant" % metres)
		var base: float = height.sample_world_base(wx, wz)
		_expect(base + core.height_delta(wx, wz) < base - 0.5, "the seat lowers the ground beneath the %s root" % metres)
		giant.step_controlled(1.0 / 60.0, Vector2.ZERO)
		var still := _root_gap(giant, core)
		_expect(absf(still) < 0.01, "a motionless %s giant settles onto the seat crater (%.3f m)" % [metres, still])
		var worst := 0.0
		for _step in (240 if tier == 0 else 600):
			giant.step_controlled(1.0 / 60.0, Vector2.DOWN)
			worst = maxf(worst, absf(_root_gap(giant, core)))
		var end: Dictionary = giant.get_state().position
		var offset: Vector3 = end.offset
		var advanced := Vector2(float(end.chunk_x) * 64.0 + offset.x, float(end.chunk_z) * 64.0 + offset.z).distance_to(Vector2(wx, wz))
		_expect(advanced > 4.0 and worst < 0.01, "%s root keeps the current surface while walking out of the crater (worst %.3f m)" %
				[metres, worst])


func _check_sound() -> void:
	var core := _authority()
	var wx := -4200000.0
	var wz := -4200000.0
	var ear := _coordinate(wx, wz)
	core.set_listener(ear.chunk_x, ear.chunk_z, ear.offset)
	_expect(_submit(core, LEFT, 1, 0, wx + 340.0, wz), "1-second source")
	_expect(core.advance_sound(0.999).is_empty(), "no trigger before arrival")
	var arrived := core.advance_sound(0.001)
	_expect(arrived.size() == 1 and is_equal_approx(float(arrived[0].delay_s), 1.0), "340 m/s arrival")
	_submit(core, LEFT, 2, 0, wx + 8000.0, wz)
	_submit(core, LEFT, 3, 0, wx + 8001.0, wz)
	_expect(core.get_stats().sound_pending == 1 and core.get_stats().sound_range_drops == 1, "8 km queued, beyond 8 km discarded")
	_expect(core.advance_sound(23.529).is_empty(), "8 km retains its physical delay")
	arrived = core.advance_sound(0.001)
	_expect(arrived.size() == 1 and absf(arrived[0].delay_s - 8000.0 / 340.0) < 0.000001, "8 km lifecycle limit")
	_submit(core, LEFT, 4, 0, wx + 680.0, wz)
	var moved := _coordinate(wx - 100.0, wz)
	core.set_listener(moved.chunk_x, moved.chunk_z, moved.offset)
	_expect(core.advance_sound(2.0).size() == 1, "movement does not reschedule an in-flight event")
	_submit(core, LEFT, 5, 0, wx + 680.0, wz)
	moved = _coordinate(wx - 8000.0, wz)
	core.set_listener(moved.chunk_x, moved.chunk_z, moved.offset)
	_expect(core.advance_sound(3.0).is_empty() and core.get_stats().sound_range_drops == 2, "out of range at expiry")
	core.set_listener(ear.chunk_x, ear.chunk_z, ear.offset)
	for token in range(6, 263):
		_submit(core, LEFT, token, 0, wx + 3000.0, wz)
	_submit(core, LEFT, 263, 0, wx + 340.0, wz)
	_expect(core.get_stats().sound_pending == 256 and core.get_stats().sound_capacity_drops == 2, "bounded queue retains earliest arrivals")
	arrived = core.advance_sound(1.0)
	_expect(arrived.size() == 1 and arrived[0].delay_s == 1.0, "near trigger can displace a later trigger")
	var dirty_before: int = core.get_stats().dirty_chunks
	core.reset_listener()
	_expect(core.advance_sound(30.0).is_empty() and core.get_stats().dirty_chunks == dirty_before, "respawn clears audio only")
	print("[stage4] sound delay 340m=1 s 8km=%.6f s range drops=%d capacity drops=%d" %
			[8000.0 / 340.0, core.get_stats().sound_range_drops, core.get_stats().sound_capacity_drops])


func _find_buildings() -> Dictionary:
	var anchor := city.find_city_near(0, 0, 3)
	var residential := {}
	var tall := {}
	for z in range(int(anchor.chunk_z) - 16, int(anchor.chunk_z) + 17):
		for x in range(int(anchor.chunk_x) - 16, int(anchor.chunk_x) + 17):
			var payload := city.generate_chunk(x, z)
			for building: Dictionary in payload.buildings:
				if int(building.category) == 0:
					residential = building
				elif int(building.category) == 3:
					tall = building
			if not residential.is_empty() and not tall.is_empty():
				return {"home": residential, "tall": tall, "anchor": anchor}
	return {}


func _check_contact_shapes() -> void:
	var core := _authority()
	var profile := GigantGiantSimulation.get_profile(2)
	var left := GigantWorldCore.get_contact_outline(LEFT)
	var right := GigantWorldCore.get_contact_outline(RIGHT)
	_expect(left.size() == right.size() and left.size() > 8, "both soles use the detailed sole outline")
	for i in left.size():
		var other := right[right.size() - 1 - i]
		_expect(other.is_equal_approx(Vector2(-left[i].x, left[i].y)), "soles are mirrored with the same winding")
	var toe := Vector3(-0.31 * profile.foot_width_m, 0.0, -0.48 * profile.foot_length_m)
	var contact := Transform3D(Basis(Vector3.UP, 0.62), Vector3(4.0, 0.0, -11.0))
	_expect(core.contact_hits_human(LEFT, 2, contact, contact * toe, 0.0) and
			not core.contact_hits_human(RIGHT, 2, contact, contact * toe, 0.0), "the rotated toes strike on opposite sides")
	var hip := Vector3(0.35 * profile.seat_width_m, 0.0, -0.38 * profile.seat_length_m)
	var knee := Vector3(hip.x, 0.0, -hip.z)
	_expect(core.contact_hits_human(SEAT, 2, contact, contact * hip, 0.0) and
			not core.contact_hits_human(SEAT, 2, contact, contact * knee, 0.0), "the seat widens at the hips and narrows towards the knees")


func _check_contact_scope() -> void:
	var fixtures := _find_buildings()
	_expect(not fixtures.is_empty(), "building fixture for isolated contact scopes")
	if fixtures.is_empty():
		return
	var home: Dictionary = fixtures.home
	# The centre is inside audio range, while the building's nearest edge
	# is beyond the shoe and inside the much wider seating outline.
	for tier in [3, 4]:
		var profile := GigantGiantSimulation.get_profile(tier)
		var side_m := maxf(float(home.size_w), float(home.size_d)) * 0.5
		var wx := float(home.pos_wx) - side_m - float(profile.foot_width_m) * 0.5 - 4.0
		var wz := float(home.pos_wz)
		var core := _authority()
		var listener := _coordinate(home.pos_wx, home.pos_wz)
		core.set_listener(listener.chunk_x, listener.chunk_z, listener.offset)
		var terrain := GigantTerrain.new()
		root.add_child(terrain)
		terrain.setup(SEED, TERRAIN_SHADER, height, 2, 0, 0, Vector3(wx, 0, wz))
		terrain.set_world_core(core)
		_submit(core, LEFT if tier == 3 else RIGHT, 81 + tier, tier, wx, wz, 0.0)
		var step := core.drain_impacts()
		terrain.apply_crater_changes(step)
		terrain.flush_surface_control()
		var centre := Vector2i(roundi(wx), roundi(wz))
		var outside := centre + Vector2i(ceili(float(profile.foot_width_m) * 0.5) + 3, 0)
		var under_sole := terrain.read_surface_slot(0, GigantTerrain.slot_index(centre.x), GigantTerrain.slot_index(centre.y))
		var outside_sole := terrain.read_surface_slot(0, GigantTerrain.slot_index(outside.x), GigantTerrain.slot_index(outside.y))
		_expect(float(step[0].shock_strength) > 0.0 and not core.is_destroyed(home.chunk_x, home.chunk_z, home.id),
				"tier %d shock reaches the listener and leaves the out-of-step building intact" % tier)
		_expect(under_sole.a >= 0.55 and outside_sole.a == 0.0,
				"tier %d visible dirt stays inside its contact polygon" % tier)

		_submit(core, SEAT, 91 + tier, tier, wx, wz, 0.0)
		var seat := core.drain_impacts()
		terrain.apply_crater_changes(seat)
		terrain.flush_surface_control()
		var under_seat := terrain.read_surface_slot(0, GigantTerrain.slot_index(outside.x), GigantTerrain.slot_index(outside.y))
		_expect(under_seat.a > 0.0 and core.is_destroyed(home.chunk_x, home.chunk_z, home.id),
				"tier %d the same location is covered by the actual seat press" % tier)
		terrain.queue_free()
		await process_frame


func _renderer(core: GigantWorldCore) -> GigantCityRenderer:
	var renderer := GigantCityRenderer.new()
	root.add_child(renderer)
	renderer.set_height_authority(height)
	renderer.set_world_core(core)
	Catalog.load_and_register(renderer, "res://assets/external/absent", true, true)
	return renderer


func _check_streaming_and_destruction() -> void:
	var fixtures := _find_buildings()
	_expect(not fixtures.is_empty(), "deterministic residential and CBD fixtures")
	if fixtures.is_empty():
		return
	var core := _authority()
	var renderer := _renderer(core)
	var home: Dictionary = fixtures.home
	var tall: Dictionary = fixtures.tall
	renderer.on_s0_chunk_loaded(home.chunk_x, home.chunk_z, city.generate_chunk(home.chunk_x, home.chunk_z))
	_expect(renderer.lookup_building(home.id).get("exists", false), "residential visible before impact")
	_submit(core, LEFT, 1, 0, home.pos_wx, home.pos_wz, 1.14)
	var impacts := core.drain_impacts()
	var rubble := renderer.apply_destruction(impacts)
	_expect(core.is_destroyed(home.chunk_x, home.chunk_z, home.id) and not renderer.lookup_building(home.id).get("exists", false) and
			rubble.size() >= 1 and renderer.apply_destruction(impacts).is_empty() and renderer.verify_all_mappings().ok and renderer.get_stats().buffer_uploads == 0,
			"50 m crushes home and removes it via zero-upload dense swap")
	_submit(core, RIGHT, 2, 0, tall.pos_wx, tall.pos_wz, 0.23)
	var blocked: Dictionary = core.drain_impacts()[0]
	_expect(tall.id in blocked.blocked and not core.is_destroyed(tall.chunk_x, tall.chunk_z, tall.id), "50 m cannot crush a steel high-rise")
	renderer.queue_free()
	await process_frame

	core = _authority()
	var anchor: Dictionary = fixtures.anchor
	# Start the remote walk in a residential block so a sole crosses an actual lot.
	var start := _coordinate(home.pos_wx, home.pos_wz)
	var player := _coordinate(anchor.anchor_wx, anchor.anchor_wz - 10000.0)
	var linux := GigantQualityProfile.new()
	_expect(linux.load_from_file("res://data/profiles/gigant_profile_linux.json"), "Linux quality profile")
	var giant := GigantGiantSimulation.new()
	_expect(giant.setup(linux, height, city, SEED, 3, start.chunk_x, start.chunk_z, start.offset), "initialize 400 m S2 giant")
	giant.attach_world_core(core)
	core.set_listener(player.chunk_x, player.chunk_z, player.offset)
	var distant: Array = []
	for tick in 44:
		giant.step(0.125, player.chunk_x, player.chunk_z, player.offset)
		distant.append_array(core.drain_impacts())
	var state := giant.get_state()
	_expect(state.simulation == GigantGiantSimulation.S2 and state.simulation_ticks == 22 and not distant.is_empty(),
			"real 4 Hz S2 contact processing with no streamed tiles")
	var slots: Array = []
	for impact: Dictionary in distant:
		slots.append_array(impact.ruins)
	_expect(not slots.is_empty() and core.get_stats().sound_pending == 0 and core.get_stats().sound_range_drops > 0,
			"remote steps persist building destruction while their sounds degrade")
	if slots.is_empty():
		return

	var slot: Dictionary = slots[0]
	renderer = _renderer(core)
	var stream := GigantStreamScheduler.new()
	root.add_child(stream)
	var small := GigantQualityProfile.new()
	var profile_data: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://data/profiles/gigant_profile_android.json"))
	profile_data.rings.s0_fine_render_radius_m = 256.0
	_expect(small.load_from_dictionary(profile_data) and stream.setup(small, height), "stream setup")
	stream.set_city_generator(city)
	stream.set_world_core(core)
	stream.set_giant_scale(0.0)
	stream.set_max_commits_per_frame(64)
	var mounts := [0]
	var unloads := [0]
	stream.city_chunk_activated.connect(func(ring: int, cx: int, cz: int, payload: Dictionary) -> void:
		if ring == S0:
			renderer.on_s0_chunk_loaded(cx, cz, payload)
			if cx == slot.chunk_x and cz == slot.chunk_z:
				mounts[0] += 1
		elif ring == S1:
			renderer.on_s1_chunk_loaded(cx, cz, payload))
	stream.city_chunk_deactivated.connect(func(ring: int, cx: int, cz: int) -> void:
		if ring == S0:
			renderer.on_s0_chunk_unloaded(cx, cz)
			if cx == slot.chunk_x and cz == slot.chunk_z:
				unloads[0] += 1
		elif ring == S1:
			renderer.on_s1_chunk_unloaded(cx, cz))
	stream.set_center_global(slot.chunk_x, slot.chunk_z, slot.offset)
	await _wait_stream(stream, func() -> bool: return mounts[0] == 1 and not stream.get_stats().busy)
	var delta_before := core.get_chunk_delta(slot.chunk_x, slot.chunk_z)
	_expect(slot.building_id in delta_before.destroyed and not renderer.lookup_building(slot.building_id).get("exists", false),
			"first load applies permanent deletion from S2")
	stream.set_center_global(slot.chunk_x + 40, slot.chunk_z, slot.offset)
	await _wait_stream(stream, func() -> bool: return unloads[0] == 1 and not stream.get_stats().busy)
	stream.set_center_global(slot.chunk_x, slot.chunk_z, slot.offset)
	await _wait_stream(stream, func() -> bool: return mounts[0] == 2)
	_expect(delta_before == core.get_chunk_delta(slot.chunk_x, slot.chunk_z) and not renderer.lookup_building(slot.building_id).get("exists", false),
			"real unstream/reload keeps the same snapshot and does not resurrect building")
	_expect(renderer.get_stats().buffer_uploads == 0 and renderer.verify_all_mappings().ok, "all streamed pool mappings survive destruction")
	stream.queue_free()
	renderer.queue_free()
	await process_frame

	var stamp: Dictionary = distant[0]
	var offset: Vector3 = stamp.offset
	var x := roundi(stamp.chunk_x * 64 + offset.x)
	var z := roundi(stamp.chunk_z * 64 + offset.z)
	var terrain := GigantTerrain.new()
	root.add_child(terrain)
	terrain.setup(SEED, TERRAIN_SHADER, height, 3, 0, 0, Vector3.ZERO)
	terrain.set_world_core(core)
	terrain.set_camera_global(stamp.chunk_x, stamp.chunk_z, offset)
	var sx := GigantTerrain.slot_index(x)
	var sz := GigantTerrain.slot_index(z)
	var expected := float(height.sample_world_base(x, z)) + core.height_delta(x, z)
	var first := terrain.read_slot(0, sx, sz)
	terrain.set_camera_global(stamp.chunk_x + 40, stamp.chunk_z, offset)
	terrain.set_camera_global(stamp.chunk_x, stamp.chunk_z, offset)
	_expect(core.height_delta(x, z) < -1.0 and absf(first - expected) < 0.001 and terrain.read_slot(0, sx, sz) == first and
			terrain.get_layer3_control(0).y == 1.0 and terrain.read_surface_slot(0, sx, sz).a > 0.5,
			"Clipmap restores S2 crater height and CraterStamp mask when camera returns")
	terrain.queue_free()
	await process_frame

	# Keep the sound batching check on a deliberately dense seated footprint.
	# A walking footprint is now allowed to touch just one building at a time.
	var audible := _authority()
	var at := _coordinate(home.pos_wx, home.pos_wz)
	audible.set_listener(at.chunk_x, at.chunk_z, at.offset)
	_expect(audible.submit_contact(SEAT, 1, 3, at.chunk_x, at.chunk_z, at.offset, 0.0),
			"seated footprint in a residential block")
	var local_impact: Dictionary = audible.drain_impacts()[0]
	var groups := 0
	var counts := 0
	for trigger: Dictionary in audible.advance_sound(2.0):
		if trigger.kind >= 2:
			groups += 1
			counts += trigger.buildings
			_expect(trigger.weight > 0.0 and trigger.contact_id == local_impact.id, "positive weighted collapse tracks contact")
	_expect(counts == local_impact.ruins.size() and counts > 2 and groups >= 1 and groups <= 2,
			"all collapsed buildings account for one or two audio triggers")
	print("[stage4] local collapsed=", counts, " audio groups=", groups)
	var seat_event: Dictionary = {}
	for tick in 256:
		var previous: Dictionary = giant.get_state()
		giant.step(0.25, player.chunk_x, player.chunk_z, player.offset)
		for impact: Dictionary in core.drain_impacts():
			if impact.kind != SEAT:
				continue
			_expect(previous.simulation == GigantGiantSimulation.S2 and seat_event.is_empty(),
					"one logical contact during a remote sit")
			seat_event = impact
		if not seat_event.is_empty() and giant.get_state().action != GigantGiantSimulation.SITTING:
			break
	_expect(not seat_event.is_empty() and seat_event.get("terrain_chunks", []).size() > 4,
			"remote sit writes its complete terrain footprint")
	print("[stage4] S2 ticks=", state.simulation_ticks, " walking contacts=", distant.size(), " destroyed=", slots.size(),
			" mounts=", mounts[0], " unloads=", unloads[0], " crater_m=", core.height_delta(x, z),
			" remote seats=", int(not seat_event.is_empty()))


func _wait_stream(stream: GigantStreamScheduler, done: Callable) -> void:
	var deadline := Time.get_ticks_msec() + 12000
	while Time.get_ticks_msec() < deadline:
		await process_frame
		if done.call():
			return
		if DisplayServer.get_name() == "headless":
			OS.delay_usec(500)
	_expect(false, "stream mount/unmount timeout, %s" % stream.get_stats())


func _check_physics() -> void:
	var core := _authority()
	_expect(_submit(core, LEFT, 1, 0, 0, 0), "footprint centered on four physics tiles")
	core.drain_impacts()
	var stream := GigantStreamScheduler.new()
	root.add_child(stream)
	_expect(stream.setup(quality, height), "physics streamer setup")
	stream.set_world_core(core)
	stream.set_giant_scale(0.0)
	stream.set_center_global(0, 0, Vector3.ZERO)
	var physics_ready := func() -> bool:
		var ring := stream.get_ring_stats(PHYSICS)
		return ring.active_count == ring.wanted_count and ring.active_count >= 4
	await _wait_stream(stream, physics_ready)
	var baseline_writes: int = stream.get_stats().physics_map_writes
	var human := CharacterBody3D.new()
	human.collision_layer = 0
	human.collision_mask = 1
	human.floor_snap_length = 0.36
	human.floor_max_angle = 0.67
	var capsule := CapsuleShape3D.new()
	capsule.height = 1.8
	capsule.radius = 0.27
	var slot := CollisionShape3D.new()
	slot.shape = capsule
	slot.position.y = 0.90
	human.add_child(slot)
	root.add_child(human)
	human.position = Vector3(0, height.sample_world_base(0, -8) + 0.05, -8)
	var deepest := 0.0
	var on_pit_floor := false
	var hulls := 0
	for frame in 520:
		await physics_frame
		stream.update_footprint_proxy(human)
		var proxy: Node = stream.find_child("HumanFootprintProxy", true, false)
		if proxy != null and proxy.get_child(0).shape is ConvexPolygonShape3D:
			hulls = maxi(hulls, proxy.get_child_count())
		human.velocity.z = 3.0 if frame >= 15 else 0.0
		human.velocity.y = maxf(human.velocity.y - 16.0 / 60.0, -25.0)
		human.move_and_slide()
		var difference := human.position.y - height.sample_world_base(human.position.x, human.position.z)
		deepest = minf(deepest, difference)
		if human.is_on_floor() and difference < -0.85:
			on_pit_floor = true
	var stats := stream.get_stats()
	_expect(hulls > 0 and on_pit_floor and deepest < -1.0 and human.position.z > 8.0,
			"1.8 m capsule walks into and back out of the pit (deepest=%.3f, z=%.3f)" % [deepest, human.position.z])
	_expect(stats.footprint_proxy_shapes == 0 and stats.footprint_tile_exceptions == 0,
			"proxy and collision exceptions released on exit")
	_expect(stats.physics_map_writes == baseline_writes and stats.physics_map_overwrites == 0, "HeightMapShape3D stays static")
	print("[stage4] convex hulls=", hulls, " descent_m=", deepest, " patch builds=", stats.footprint_proxy_builds,
			" map_data overwrites=", stats.physics_map_overwrites)
	# Above the old signed 16-bit limit, the Clipmap and Jolt still use the same pit floor.
	var terrain := GigantTerrain.new()
	root.add_child(terrain)
	terrain.setup(SEED, TERRAIN_SHADER, height, 3, 0, 0, Vector3.ZERO)
	terrain.set_world_core(core)
	_expect(_submit(core, SEAT, 1, GigantGiantSimulation.MAX_TIER, 0, 0), "largest seat overlaps the small sole")
	_expect(terrain.apply_crater_changes(core.drain_impacts()) > 0, "the deep stamp updates loaded Clipmap tiles")
	terrain.flush_surface_control()
	var floor_height := height.sample_world_base(0, 0) - 434.45
	_expect(absf(terrain.surface_height(0, 0) - floor_height) < 0.001, "the Clipmap reaches the full seat depth")
	# Probe the interior of one terrain triangle rather than a shared hull vertex.
	var probe := Vector3(0.3, terrain.surface_height(0.3, 0.6), 0.6)
	terrain.update_horizon(10000.0, false)
	var level := terrain.get_node("TerrainL0") as MeshInstance3D
	_expect(terrain.get_base_level() > 0 and level.custom_aabb.position.y < floor_height,
			"terrain culling bounds contain the deep floor after switching levels")
	human.position = probe + Vector3.UP * 0.05
	stream.update_footprint_proxy(human)
	await physics_frame
	await physics_frame
	var ray := PhysicsRayQueryParameters3D.create(probe + Vector3.UP * 2, probe - Vector3.UP * 2, 4)
	var hit := human.get_world_3d().direct_space_state.intersect_ray(ray)
	_expect(not hit.is_empty() and absf(hit.position.y - probe.y) < 0.005, "Jolt finds the same deep pit floor (expected %s, got %s)" %
			[probe, hit.get("position", "no hit")])
	terrain.queue_free()
	human.queue_free()
	stream.queue_free()
	await process_frame


func _check_live_hooks() -> void:
	var main := MainScene.instantiate() as Main
	main.model_paths = ["res://assets/external/absent/giant.vrm"]
	root.add_child(main)
	_expect(main.choose_role(Main.Role.GIANT), "start live Main with whitebox giant")
	var resolved: Array = []
	main.world.impacts_resolved.connect(func(impacts: Array) -> void: resolved.append_array(impacts))
	for step in 3:
		main.hud.action_requested.emit(&"up")
		for frame in 48:
			await physics_frame
	_expect(main.giant.collision_height_m == 400.0, "Main reaches 400 m with ordinary input")
	main.hud.action_requested.emit(&"sit")
	for frame in 78:
		await physics_frame
	var seats := 0
	var tiles := 0
	for event: Dictionary in resolved:
		if event.kind == SEAT:
			seats += 1
			tiles = event.terrain_chunks.size()
	_expect(seats == 1 and tiles > 4 and main.world.authority.get_stats().events == 1 and
			main.world.terrain.get_stats().crater_texels > 0, "live 400 m seat hook settles once and updates visible CraterStamp")
	print("[stage4] live seat contacts=", seats, " tiles=", tiles,
			" updated texels=", main.world.terrain.get_stats().crater_texels)
	main.queue_free()
	await process_frame
