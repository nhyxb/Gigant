extends SceneTree
## godot --headless --path . --fixed-fps 60 --script res://tests/stage4/gigant_multiscale_test.gd -- --whitebox

const Sandbox = preload("res://scripts/main/main.gd")
const Scene = preload("res://scenes/main/main.tscn")
const MobileEnv = preload("res://data/environments/gigant_env_mobile.tres")
const ForwardEnv = preload("res://data/environments/gigant_env_forward_plus.tres")
const PHYSICS := 0
const S0 := 1
const S1 := 2

var _failures := 0


func _initialize() -> void:
	_run.call_deferred()


func _expect(ok: bool, message: String) -> void:
	if not ok:
		_failures += 1
		printerr("[multiscale] FAIL ", message)


func _run() -> void:
	for env: Environment in [MobileEnv, ForwardEnv]:
		_expect(not env.fog_enabled and not env.volumetric_fog_enabled, "ADR-20 environment fog defaults")
	var sandbox := Scene.instantiate() as Sandbox
	sandbox.model_paths = []
	root.add_child(sandbox)
	_expect(sandbox.choose_role(Sandbox.Role.GIANT), "start a giant round")
	var world := sandbox.world
	_expect(not world.environment.environment.fog_enabled and
			not world.environment.environment.volumetric_fog_enabled, "loaded environment remains fog-free")
	var initial := world.terrain.get_stats()
	var building := _find_home(sandbox)
	_expect(not building.is_empty(), "generated home near the spawn")
	if building.is_empty():
		quit(1)
		return
	var previous := Vector3.ZERO
	for tier: int in range(1, GigantGiantSimulation.MAX_TIER + 1):
		if not await _change_tier(sandbox, 1, tier):
			quit(1)
			return
		if tier in [6, 8, 10]:
			var state := _check_view(sandbox, initial, tier, previous)
			previous = state
			if tier == 6:
				for frame in 120:
					if int(world.city_renderer.get_stats().s1_proxies) > 0:
						break
					OS.delay_msec(2)
					await process_frame
				_expect(int(world.city_renderer.get_stats().s1_proxies) > 0, "3,200 m view loads S1 block proxies")
	_check_macro_stamp(sandbox, building)
	_check_view_above_last_tier(sandbox, previous)
	for tier: int in range(GigantGiantSimulation.MAX_TIER - 1, -1, -1):
		if not await _change_tier(sandbox, -1, tier):
			quit(1)
			return
	for frame in 180:
		var near_ring: Dictionary = world.stream.get_ring_stats(S0)
		if near_ring.active_count == near_ring.wanted_count and world._prefetched_city.is_empty():
			break
		OS.delay_msec(2)
		await process_frame
	var core := world.authority
	var owner_delta := core.get_chunk_delta(building.chunk_x, building.chunk_z)
	_expect(building.id in owner_delta.destroyed and owner_delta.has_crater, "same 64 m owner and permanent ID restored after descending")
	var renderer := world.city_renderer.get_stats()
	_expect(int(renderer.s0_ruins) == 0 and not world.city_renderer.lookup_building(building.id).get("exists", false),
			"loaded S0 preserves the clearing inside the macro footprint")
	_expect(int(core.get_stats().dirty_chunks) == 0, "fine readback and ruin mounting do not allocate dirty chunks")
	_expect(world.city_renderer.verify_all_mappings().ok, "dense pools still map IDs after descent")
	_expect(world.terrain.verify_consistency(384).ok, "height tiles agree through successive changes of base level")
	_expect(int(world.terrain.get_stats().base_level) == 0 or world.mobile, "return to close detail after descent")
	print("[multiscale] restored s0_ruins=%d dirty_chunks=%d" % [renderer.s0_ruins, core.get_stats().dirty_chunks])
	_check_overlap_order(sandbox, building)
	_check_rivers(sandbox)
	sandbox.queue_free()
	await process_frame
	await _check_human()
	print("[multiscale] failures=", _failures)
	quit(0 if _failures == 0 else 1)


func _change_tier(sandbox: Sandbox, direction: int, target: int) -> bool:
	sandbox.hud.action_requested.emit(&"up" if direction > 0 else &"down")
	var committed := false
	for frame in 240:
		await process_frame
		if int(sandbox.simulation.get_state().tier) == target:
			committed = true
			break
		if frame > 60:
			OS.delay_msec(2)
	_expect(committed, "tier %d committed, including any near-ring preparation" % target)
	for frame in 10:
		await process_frame
	return committed


func _check_view(sandbox: Sandbox, initial: Dictionary, tier: int, previous: Vector3) -> Vector3:
	var world := sandbox.world
	var stats := world.terrain.get_stats()
	var camera := sandbox.camera
	var size := camera.get_viewport().get_visible_rect().size
	var h := tan(deg_to_rad(camera.fov * 0.5))
	var corner := sqrt(1.0 + h * h * (1.0 + pow(size.x / size.y, 2.0)))
	var height_m := float(GigantGiantSimulation.get_profile(tier).height_m)
	var eye_height := camera.global_position.y - world.ground_at(camera.global_position)
	_expect(stats.base_level > previous.x and camera.near > previous.y and camera.far > previous.z,
			"clipmap base and both camera planes grow at %.0f m" % height_m)
	_expect(camera.far * corner <= float(stats.coverage_radius_m) + 1.0 and camera.far > eye_height * 3.0,
			"all far-frustum corners fit within the terrain coverage at %.0f m" % height_m)
	for key in ["levels", "vertices", "triangles", "vram_bytes", "surface_vram_bytes"]:
		_expect(stats[key] == initial[key], "fixed GPU budget for %s" % key)
	_expect(world.terrain.get_level_stats(0).spacing == 1 << int(stats.base_level),
			"window statistics match the actual grid spacing")
	_expect(world.terrain.verify_consistency(256).ok, "toroidal heights and coordinates agree at %.0f m" % height_m)
	_expect(world.stream.get_ring_stats(S0).wanted_count == 0 and world.city_renderer.get_stats().s0_buildings == 0,
			"giant height %.0f m disables single buildings" % height_m)
	if tier >= 7:
		var render := world.city_renderer.get_stats()
		_expect(world.stream.get_ring_stats(S1).wanted_count == 0 and render.s1_proxies == 0 and render.bridges == 0,
				"giant height %.0f m uses zero 3D city proxies" % height_m)
		_expect(stats.regional_city_surface and stats.pending_surface_levels == 0, "regional controls have reached every level")
	print("[multiscale] %.0fm base=%d near=%.2f far=%.0f coverage=%.0f vertices=%d vram=%d" %
			[height_m, stats.base_level, camera.near, camera.far, stats.coverage_radius_m, stats.vertices,
			int(stats.vram_bytes) + int(stats.surface_vram_bytes)])
	return Vector3(stats.base_level, camera.near, camera.far)


func _find_home(sandbox: Sandbox) -> Dictionary:
	var world := sandbox.world
	var at := world.spawn
	for radius in 4:
		for z in range(-radius, radius + 1):
			for x in range(-radius, radius + 1):
				var homes: Array = world.city.generate_chunk(int(at.chunk_x) + x, int(at.chunk_z) + z).buildings
				if not homes.is_empty():
					return homes[0]
	return {}


func _check_view_above_last_tier(sandbox: Sandbox, previous: Vector3) -> void:
	var world := sandbox.world
	var original := sandbox.camera.global_position
	var before := world.terrain.get_stats()
	world.origin.update_reference_position(original)
	_expect(world.terrain.get_stats().origin_shifts == int(before.origin_shifts) + 1 and
			world.terrain.get_stats().base_level == before.base_level and world.terrain.verify_consistency(256).ok,
			"origin shift leaves high-scale window samples and logical base intact")
	original = sandbox.camera.global_position
	sandbox.camera.global_position = original + Vector3.UP * 40000.0
	for frame in 4:
		world.update_view(sandbox.giant, sandbox.camera, sandbox.camera.global_transform, 51200.0)
	_expect(sandbox.camera.near > previous.y and sandbox.camera.far > previous.z and
			world.terrain.get_stats().base_level > previous.x, "the horizon follows an eye above the tallest body")
	sandbox.camera.global_position = original
	for frame in 4:
		world.update_view(sandbox.giant, sandbox.camera, sandbox.camera.global_transform, 51200.0)


func _check_macro_stamp(sandbox: Sandbox, building: Dictionary) -> void:
	var world := sandbox.world
	var core := world.authority
	var wx: float = building.pos_wx
	var wz: float = building.pos_wz
	var offset := Vector3(wx - float(building.chunk_x) * 64.0, 0, wz - float(building.chunk_z) * 64.0)
	_expect(core.get_stats().dirty_chunks == 0, "no fine chunks before the test contact")
	_expect(core.submit_contact(2, 200, 10, building.chunk_x, building.chunk_z, offset, 0.61), "51,200 m macro seat contact")
	_expect(not core.submit_contact(2, 200, 10, building.chunk_x, building.chunk_z, offset, 0.61), "macro retry is idempotent")
	var impacts := core.drain_impacts()
	_expect(impacts.size() == 1 and Array(impacts[0].terrain_chunks).is_empty(), "macro impact carries no expanded tiles")
	world.present_impacts(impacts)
	world.terrain.flush_surface_control()
	var status := core.get_stats()
	var profile := GigantGiantSimulation.get_profile(10)
	var footprint_blocks := float(profile.seat_length_m) * float(profile.seat_width_m) / (64.0 * 64.0)
	_expect(status.dirty_chunks == 0 and status.macro_stamps == 1 and status.macro_index_entries <= 4 and
			footprint_blocks > 10000, "one indexed stamp for a contact spanning tens of thousands of chunks")
	_expect(is_equal_approx(core.height_delta(wx, wz), -307.2), "51,200 m seat reaches 307.2 m")
	_expect(core.is_destroyed(building.chunk_x, building.chunk_z, building.id), "seeded building dies under the same stamp")
	var colored := false
	var painted_city := false
	for l in world.terrain.get_level_count():
		var level := world.terrain.get_level_stats(l)
		var x := roundi(wx / float(level.spacing))
		var z := roundi(wz / float(level.spacing))
		if (x >= int(level.start_cell_x) and x <= int(level.start_cell_x) + 128 and
				z >= int(level.start_cell_z) and z <= int(level.start_cell_z) + 128):
			var mask := world.terrain.read_surface_slot(l, posmod(x, 129), posmod(z, 129))
			colored = colored or mask.a > 0.1
			painted_city = painted_city or mask.g > 0.1
	_expect(colored and painted_city, "the active terrain mask shows both the regional city and macro damage")
	var has_road := false
	var has_river := false
	# The camera-centred fine window can sit outside the spawn city at 51.2 km.
	# Test the road and water channels across the full set of visible windows.
	for level in world.terrain.get_level_count():
		for z in 129:
			for x in 129:
				var mask := world.terrain.read_surface_slot(level, x, z)
				has_road = has_road or mask.r > 0.1
				has_river = has_river or mask.b > 0.1
			if has_road and has_river:
				break
		if has_road and has_river:
			break
	_expect(has_road and has_river, "regional surface includes actual roads and river control")
	print("[multiscale] macro footprint envelope=%.0f blocks index_entries=%d dirty=%d" %
			[footprint_blocks, status.macro_index_entries, status.dirty_chunks])


func _check_overlap_order(sandbox: Sandbox, building: Dictionary) -> void:
	var world := sandbox.world
	var wx: float = building.pos_wx
	var wz: float = building.pos_wz
	var cx: int = building.chunk_x
	var cz: int = building.chunk_z
	var offset := Vector3(wx - cx * 64.0, 0.0, wz - cz * 64.0)
	var cores: Array[GigantWorldCore] = [GigantWorldCore.new(), GigantWorldCore.new()]
	for i in cores.size():
		var core := cores[i]
		_expect(core.setup(world.city, world.height, world.WORLD_SEED), "isolated authority for overlap checks")
		var tiers := [0, 4, 5] if i == 0 else [5, 4, 0]
		for tier: int in tiers:
			var displaced := offset + Vector3(tier * 3.0, 0, -tier * 2.0)
			_expect(core.submit_contact(0, int(tiers.find(tier)) + 1, tier, cx, cz, displaced, 0.37 * tier),
					"fine or macro contact accepted in either order")
		_expect(core.get_stats().macro_stamps == 2 and core.get_stats().macro_index_entries <= 8,
				"overlapping macro stamps keep bounded index fan-out")
	_expect(cores[0].get_chunk_delta(cx, cz) == cores[1].get_chunk_delta(cx, cz),
			"overlapping macro and fine damage produce the same permanent IDs in either order")
	for z in range(-48, 49, 4):
		for x in range(-48, 49, 4):
			_expect(cores[0].height_delta(wx + x, wz + z) == cores[1].height_delta(wx + x, wz + z),
					"overlapping depressions and raised rims combine in either order")


func _check_rivers(sandbox: Sandbox) -> void:
	const X := 45336.0
	const START := 3930.0
	const FAR_BANK := 4030.0
	var world := sandbox.world
	for tier in [0, 3, 6, 8, 10]:
		var giant := GigantGiantSimulation.new()
		_expect(giant.setup(world.profile, world.height, world.city, world.WORLD_SEED, tier, 0, 0, Vector3(X, 0.0, START)),
				"initialize river crossing")
		var pace := 0.5 / float(GigantGiantSimulation.get_profile(tier).speed_mps)
		var depth := 0.0
		var z := START
		for sample in 212:
			giant.step_controlled(pace, Vector2.DOWN)
			var at := giant.get_state().position as Dictionary
			z = float(at.chunk_z) * 64.0 + (at.offset as Vector3).z
			depth = maxf(depth, -world.height.sample_world_river(X, z))
		_expect(z > FAR_BANK and depth > 1.0, "tier %d enters the river and clears the dry bank" % tier)
		print("[multiscale] tier=%d crossing=%.2fm max_depth=%.2fm" % [tier, z - START, depth])


func _check_human() -> void:
	var sandbox := Scene.instantiate() as Sandbox
	sandbox.model_paths = []
	root.add_child(sandbox)
	_expect(sandbox.choose_role(Sandbox.Role.HUMAN), "start a human round")
	var world := sandbox.world
	var at := world.origin.global_from_local(sandbox.giant.global_position)
	sandbox.simulation = GigantGiantSimulation.new()
	_expect(sandbox.simulation.setup(world.profile, world.height, world.city, world.WORLD_SEED, 10,
			at.chunk_x, at.chunk_z, at.offset), "place a 51,200 m giant in a human round")
	sandbox.simulation.attach_world_core(world.authority)
	sandbox.giant.commit_collision(GigantGiantSimulation.get_profile(10), 5)
	for frame in 180:
		if int(world.city_renderer.get_stats().s0_buildings) > 0 and int(world.stream.get_ring_stats(PHYSICS).active_count) > 0:
			break
		OS.delay_msec(2)
		await process_frame
	_expect(world.terrain.get_stats().base_level == 0 and is_equal_approx(sandbox.camera.near, 0.06),
			"human terrain and depth settings stay at the ground scale")
	_expect(sandbox.simulation.get_state().height_m == 51200.0 and world.city_renderer.get_stats().s0_buildings > 0 and
			world.stream.get_ring_stats(PHYSICS).active_count > 0,
			"human near field keeps buildings and collision with a high-tier giant")
	sandbox.queue_free()
	await process_frame
