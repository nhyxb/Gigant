extends SceneTree
## godot --headless --path . --fixed-fps 60 --script res://tests/stage5/gigant_authored_city_test.gd

const Main = preload("res://scenes/main/main.tscn")
const Sandbox = preload("res://scripts/main/main.gd")
const SIDE := 64

var failures := 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var scene := Main.instantiate() as Sandbox
	root.add_child(scene)
	if not scene._world_ready:
		_check(false, "Main initialized with production layout")
		quit(1)
		return
	var world := scene.world
	var stats := world.city.get_stats()
	_check(stats.city_algorithm_version == 4 and stats.building_id_version == 2 and stats.layout_buildings == 111203,
			"Main selects the versioned 111,203-building city")
	_check(stats.layout_period_x_m == 4572 and stats.layout_period_z_m == 2442, "exact layout period")
	_check(world.catalog_report.authored_archetype_count == 39, "all authored model slots registered")
	var spawn := world.spawn
	var at := Vector2(spawn.chunk_x * SIDE + spawn.offset.x, spawn.chunk_z * SIDE + spawn.offset.z)
	var paint := world.city.sample_layout_surface(at.x, at.y)
	_check(paint.x >= 0.83 and paint.z < 0.12, "spawn is on a dry authored road")
	var anchor := world.city.find_city_near(0, 0, 3)
	var center := Vector2i(anchor.anchor_wx, anchor.anchor_wz)
	var half := Vector2i(2286, 1221)
	var first := Vector2i((Vector2(center - half) / SIDE).floor())
	var last := Vector2i((Vector2(center + half) / SIDE).floor())
	var ids := {}
	var count := 0
	var decks := 0
	var tilted: Dictionary = {}
	var trees: Array[Dictionary] = []
	var proxy_good := false
	for z in range(first.y, last.y + 1):
		for x in range(first.x, last.x + 1):
			var chunk := world.city.generate_chunk(x, z)
			for prop: Dictionary in chunk.decorations:
				if prop.archetype == 1051:
					decks += 1
				if prop.archetype in [1046, 1047] and Vector2(prop.pos_wx, prop.pos_wz).distance_to(at) < 360.0:
					trees.append(prop)
			for b: Dictionary in chunk.buildings:
				_check(floori(b.pos_wx / SIDE) == x and floori(b.pos_wz / SIDE) == z, "64 m owner")
				var offset := Vector2(b.pos_wx, b.pos_wz) - Vector2(center)
				if not Rect2(-Vector2(half), Vector2(half) * 2.0).has_point(offset):
					continue
				_check(not ids.has(b.id), "non-duplicate permanent building ID")
				ids[b.id] = true
				count += 1
				if tilted.is_empty() and Vector2(b.pos_wx, b.pos_wz).distance_to(at) < 100.0 and fmod(absf(b.orient_deg), 90.0) > 3.0:
					tilted = b
			if not proxy_good and not chunk.block_proxies.is_empty():
				var proxy: Dictionary = chunk.block_proxies[0]
				proxy_good = proxy.has("lot_ids") and proxy.lot_ids.size() == proxy.building_count and proxy.lot_ids.size() > 25
	_check(count == 111203, "one complete production module has exactly 111203 buildings")
	_check(proxy_good, "far silhouettes use actual building positions")
	_check(decks > 20, "the production layout includes canal crossings")
	_check_period(world.city, center, anchor.radius_m)
	_check(not tilted.is_empty(), "authored near buildings have rotated footprints")
	if not tilted.is_empty():
		var target := Vector3(fposmod(tilted.pos_wx, SIDE), tilted.base_h, fposmod(tilted.pos_wz, SIDE))
		var full_radius: float = world.city_renderer.get_stats().authored_full_model_radius_m
		world.city_renderer.update_camera_global(tilted.chunk_x, tilted.chunk_z, target + Vector3(full_radius + 126.0, 0.0, 0.0))
		var mount := world.city.generate_chunk(tilted.chunk_x, tilted.chunk_z)
		var proxy_chunk := Vector2i(tilted.block_x * 2 + 1, tilted.block_z * 2 + 1)
		var far_payload := world.city.generate_chunk(proxy_chunk.x, proxy_chunk.y)
		var far_lots: PackedInt64Array = far_payload.block_proxies[0].lot_ids
		world.city_renderer.on_s1_chunk_loaded(proxy_chunk.x, proxy_chunk.y, far_payload)
		var far_before: int = world.city_renderer.get_stats().s1_proxies
		_check(far_before == far_lots.size(), "the far field holds every lot in the block")
		world.city_renderer.on_s0_chunk_loaded(tilted.chunk_x, tilted.chunk_z, mount)
		var near_lots: int = mount.buildings.size()
		var far_after: int = world.city_renderer.get_stats().s1_proxies
		_check(far_after == far_before - near_lots and far_after > 0,
				"streaming one quarter of a block keeps the other three quarters visible")
		_check(world.city_renderer.verify_all_mappings().ok, "far and near lots hand off without duplicate instances")
		var near_shells := world.city_renderer.get_node("S0FarBuildings") as MultiMeshInstance3D
		var far_shells := world.city_renderer.get_node("S1FarBlockProxies") as MultiMeshInstance3D
		_check(near_shells.multimesh.mesh == far_shells.multimesh.mesh, "both sides of the streaming edge share the same lot mesh")
		var found := world.city_renderer.lookup_building(tilted.id)
		_check(found.exists and is_equal_approx(found.orient_deg, tilted.orient_deg)
				and found.roof_color == tilted.roof_color, "actual Main renderer consumes yaw and color")
		var duplicate := world.city.generate_chunk(tilted.chunk_x, tilted.chunk_z)
		_check(var_to_bytes(mount) == var_to_bytes(duplicate), "repeat generation is byte-identical")
		_check_lod_transition(world.city_renderer, tilted, target)
		world.authority.submit_contact(1, 301, 2, tilted.chunk_x, tilted.chunk_z, target, 0.0)
		var impacts := world.authority.drain_impacts()
		world.city_renderer.apply_destruction(impacts)
		_check(world.authority.is_destroyed(tilted.chunk_x, tilted.chunk_z, tilted.id), "rotated authored lot is destroyable")
		_check(world.city_renderer.verify_all_mappings().ok, "destruction removes both slots of a transitioning lot")
		world.city_renderer.on_s0_chunk_unloaded(tilted.chunk_x, tilted.chunk_z)
		var ruins_before: int = world.city_renderer.get_stats().s0_ruins
		world.city_renderer.on_s0_chunk_loaded(tilted.chunk_x, tilted.chunk_z, {"buildings": [tilted]})
		_check(not world.city_renderer.lookup_building(tilted.id).exists and world.city_renderer.get_stats().s0_ruins == ruins_before,
				"reloading a lot under the center of the sole adds neither a building nor rubble")
		world.city_renderer.on_s0_chunk_unloaded(tilted.chunk_x, tilted.chunk_z)
		_check(world.city_renderer.verify_all_mappings().ok, "MultiMesh mappings remain consistent")
	_check_footprint_clearance(world, trees)
	print("[authored-city] module=%d spawn=%s s1=%s failures=%d" % [count, at, proxy_good, failures])
	scene.queue_free()
	await process_frame
	quit(1 if failures else 0)


func _check_footprint_clearance(world: Node, trees: Array[Dictionary]) -> void:
	_check(trees.size() >= 2, "the production city has trees near spawn")
	if trees.size() < 2:
		return
	var tree := trees[0]
	var center := Vector2(tree.pos_wx, tree.pos_wz)
	var outside := {}
	for other in trees:
		var distance := center.distance_to(Vector2(other.pos_wx, other.pos_wz))
		if distance > 24.0 and distance < 62.0:
			outside = other
			break
	_check(not outside.is_empty(), "there is another tree outside the sole near the fixture")
	if outside.is_empty():
		return
	var renderer: GigantCityRenderer = world.city_renderer
	var payloads := {}
	for prop in [tree, outside]:
		var chunk := Vector2i(prop.chunk_x, prop.chunk_z)
		if not payloads.has(chunk):
			payloads[chunk] = {"buildings": [], "decorations": []}
		payloads[chunk].decorations.append(prop)
	for chunk: Vector2i in payloads:
		renderer.on_s0_chunk_loaded(chunk.x, chunk.y, payloads[chunk])
	_check(renderer.lookup_building(tree.id).exists and renderer.lookup_building(outside.id).exists,
			"both decorations are mounted before contact")
	var offset := Vector3(fposmod(center.x, SIDE), tree.base_h, fposmod(center.y, SIDE))
	var terrain: GigantTerrain = world.terrain
	terrain.set_camera_global(tree.chunk_x, tree.chunk_z, offset)
	_check(world.authority.submit_contact(0, 302, 2, tree.chunk_x, tree.chunk_z, offset, 0.37), "rotated 200 m step commits")
	world.present_impacts(world.authority.drain_impacts())
	var slot := Vector2i(center.round())
	var sole := terrain.read_surface_slot(0, GigantTerrain.slot_index(slot.x), GigantTerrain.slot_index(slot.y))
	var street := terrain.read_surface_slot(0, GigantTerrain.slot_index(slot.x + 32), GigantTerrain.slot_index(slot.y))
	_check(sole.a == 1.0 and street.a == 0.0, "ground coverage is opaque at the sole and clear beyond it")
	_check(not renderer.lookup_building(tree.id).exists and renderer.lookup_building(outside.id).exists,
			"the rotated step clears its tree and preserves the tree outside")
	for chunk: Vector2i in payloads:
		renderer.on_s0_chunk_unloaded(chunk.x, chunk.y)
		renderer.on_s0_chunk_loaded(chunk.x, chunk.y, payloads[chunk])
	_check(not renderer.lookup_building(tree.id).exists and renderer.lookup_building(outside.id).exists,
			"streaming the chunks back preserves both sides of the footprint")
	_check(renderer.verify_all_mappings().ok, "clearing decorations preserves the active slots")


func _check_lod_transition(renderer: GigantCityRenderer, building: Dictionary, target: Vector3) -> void:
	var id := int(building.id)
	var chunk_x := int(building.chunk_x)
	var chunk_z := int(building.chunk_z)
	renderer.update_camera_global(chunk_x, chunk_z, target, 0.0, 0.0, Vector2.ZERO, 1.0 / 60.0)
	var state := renderer.lookup_building(id)
	_check(state.lod_transition and state.lod_tier < 2, "approach fades into the detailed mesh")
	_check(renderer.verify_all_mappings().ok, "the approach has a valid source and target slot")
	var shift := Vector3(-64.0, 0.0, 64.0)
	renderer.on_origin_shifted(shift)
	var shifted := renderer.lookup_building(id)
	_check(shifted.transform.origin.is_equal_approx(state.transform.origin + shift), "a mid-fade rebase preserves the lot position")
	renderer.on_origin_shifted(-shift)
	renderer.update_camera_global(chunk_x, chunk_z, target, 0.0, 0.0, Vector2.ZERO, 0.23)
	_check(not renderer.lookup_building(id).lod_transition, "the preceding mesh is released after the fade")
	renderer.update_camera_global(chunk_x, chunk_z, target + Vector3(64.0, 0.0, 0.0), 50.0)
	_check(renderer.lookup_building(id).lod_tier == 0, "the caster stays resident beyond the visible shadow fade")
	var radius_at_50: float = renderer.get_stats().authored_full_model_radius_m
	var same_lot := target + Vector3(radius_at_50 + 126.0, 0.0, 0.0)
	renderer.update_camera_global(chunk_x, chunk_z, same_lot, 50.0)
	_check(renderer.lookup_building(id).lod_tier == 2, "this lot uses its middle mesh at 50 m")
	renderer.update_camera_global(chunk_x, chunk_z, same_lot, 1600.0)
	_check(renderer.get_stats().authored_full_model_radius_m > radius_at_50 and renderer.lookup_building(id).lod_tier == 1,
			"a bigger giant upgrades the same lot without taking a step")
	renderer.update_camera_global(chunk_x, chunk_z, same_lot + Vector3(0, 0, 72), 1600.0, 72.0, Vector2(0, -72))
	_check(renderer.lookup_building(id).lod_tier == 1, "moving the camera around the same giant preserves LOD")
	for frame in 16:
		renderer.update_camera_global(chunk_x, chunk_z, same_lot, 50.0, 0.0, Vector2.ZERO, 1.0 / 60.0)
		state = renderer.lookup_building(id)
		if state.lod_transition:
			break
	_check(state.lod_transition and state.lod_tier == 2, "leaving fades into the same Kenney building's middle mesh")
	_check(renderer.verify_all_mappings().ok, "the departure has a valid source and target slot")


func _check_period(city: GigantCityGenerator, center: Vector2i, radius: float) -> void:
	var compared := 0
	for step in range(-600, 601, 20):
		var north := Vector2(center) + Vector2(step, -1219)
		var south := north + Vector2(0, 2442)
		if Vector2(step, 1223).length() < radius:
			_check(city.sample_layout_surface(north.x, north.y).is_equal_approx(city.sample_layout_surface(south.x, south.y)),
					"north to south tile period")
			compared += 1
		var west := Vector2(center) + Vector2(-2284, step)
		var east := west + Vector2(4572, 0)
		if Vector2(2288, step).length() < radius:
			_check(city.sample_layout_surface(west.x, west.y).is_equal_approx(city.sample_layout_surface(east.x, east.y)),
					"west to east tile period")
			compared += 1
	_check(compared > 61, "actual spawn settlement covers both periodic QA strips")
	for axis: Vector2 in [Vector2(4572, 0), Vector2(0, 2442)]:
		var edge := Vector2(center) - axis * 0.5 + Vector2(4, 4)
		var source := _lots_in_box(city, Rect2(edge, Vector2(30, 34)))
		var copy := _lots_in_box(city, Rect2(edge + axis, Vector2(30, 34)))
		# The rectangles are deliberately smaller than and misaligned to a
		# 64 m chunk. The two periodic copies can belong to different buckets.
		_check(not source.is_empty() and source.keys().size() == copy.keys().size(), "both tile copies contain the same lots")
		for location in source:
			var a: Dictionary = source[location]
			var b: Dictionary = copy.get(location, {})
			_check(not b.is_empty() and a.id != b.id and a.archetype == b.archetype
					and a.orient_deg == b.orient_deg and a.roof_color == b.roof_color,
					"periodic lots keep geometry and palette with independent IDs")


func _lots_in_box(city: GigantCityGenerator, bounds: Rect2) -> Dictionary:
	var lots := {}
	var first := Vector2i((bounds.position / SIDE).floor())
	var last := Vector2i((bounds.end / SIDE).floor())
	for z in range(first.y, last.y + 1):
		for x in range(first.x, last.x + 1):
			for b: Dictionary in city.generate_chunk(x, z).buildings:
				var p := Vector2(b.pos_wx, b.pos_wz)
				if bounds.has_point(p):
					lots[Vector2i(((p - bounds.position) * 100).round())] = b
	return lots


func _check(ok: bool, label: String) -> void:
	if not ok:
		failures += 1
		if failures <= 20:
			printerr("[authored-city] FAIL: " + label)
