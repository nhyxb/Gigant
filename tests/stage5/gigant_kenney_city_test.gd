extends SceneTree
## Run after Godot imports the project: --headless --script res://tests/stage5/gigant_kenney_city_test.gd

const Catalog = preload("res://scripts/world/gigant_building_catalog.gd")
var failures := 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	for mobile in [true, false]:
		var renderer := GigantCityRenderer.new()
		root.add_child(renderer)
		var report := Catalog.load_and_register(renderer, "res://assets/external/absent",
				false, mobile, true, true)
		_check(report.mode == "kenney" and report.kenney_ids.size() == 15, "all 15 overrides")
		_check(renderer.get_stats().archetypes == 15, "archetype IDs and registration count")
		var total_lod0 := 0
		var total_lod1 := 0
		var materials := {}
		for index in Catalog.BUILDING_SPECS.size():
			var spec: Dictionary = Catalog.BUILDING_SPECS[index]
			var sample: Dictionary = report.aabb_samples.get(spec.id, {})
			if sample.is_empty() or not sample.has("lod0_tris"):
				_check(false, "missing normalized mesh: " + spec.id)
				continue
			var aabb: AABB = sample.aabb
			var size: Vector3 = spec.size
			_check(aabb.position.is_equal_approx(Vector3(-size.x * 0.5, -5.0, -size.z * 0.5))
					and aabb.size.is_equal_approx(size + Vector3.UP * 5.0), "footprint, height and foundation: " + spec.id)
			_check(sample.surfaces == 1 and sample.lod1_tris == sample.lod0_tris and sample.lod0_tris < 4000,
					"single surface and intact low-poly facade at both near tiers: " + spec.id)
			var near_pool := renderer.get_node("Arch_%d_LOD0" % index) as MultiMeshInstance3D
			var middle_pool := renderer.get_node("Arch_%d_LOD1" % index) as MultiMeshInstance3D
			var kit: String = Catalog.KENNEY_BUILDINGS[spec.id].get_slice("/", 0)
			var mat := near_pool.multimesh.mesh.surface_get_material(0)
			_check(mat != null and mat == materials.get_or_add(kit, mat), "one shared material per kit: " + kit)
			_check(near_pool.multimesh.mesh == middle_pool.multimesh.mesh and
					near_pool.cast_shadow == GeometryInstance3D.SHADOW_CASTING_SETTING_ON and
					middle_pool.cast_shadow == GeometryInstance3D.SHADOW_CASTING_SETTING_OFF and
					not renderer.has_node("Arch_%d_LOD2" % index), "shared mesh, separate shadow settings and no striped tier")
			total_lod0 += int(sample.lod0_tris)
			total_lod1 += int(sample.lod1_tris)
		print("[kenney-city] mobile=%s archetypes=%d triangles=%d/%d" % [
			mobile, report.kenney_ids.size(), total_lod0, total_lod1])
		_check_focus_and_budget(renderer, mobile, int(report.aabb_samples[Catalog.BUILDING_SPECS[0].id].lod0_tris))
		renderer.free()

	var fallback := GigantCityRenderer.new()
	root.add_child(fallback)
	var report := Catalog.load_and_register(fallback, "res://assets/external/absent",
			true, true, true, true)
	_check(report.mode == "whitebox" and report.kenney_ids.is_empty(), "--whitebox bypasses Kenney")
	fallback.free()
	print("[kenney-city] failures=%d" % failures)
	quit(0 if failures == 0 else 1)


func _check_focus_and_budget(renderer: GigantCityRenderer, mobile: bool, triangles: int) -> void:
	var model_m := 360.0 if mobile else 750.0
	var shadow_passes := 2 if mobile else 4
	var eye := Vector3(-352, 376, 32)
	var focus := Vector2(352, 0)
	var distances := [18.0, 120.0, 320.0 if mobile else 650.0, model_m + 110.0]
	for index in distances.size():
		var x: float = distances[index]
		var building := {"id": 100 + index * 2, "category": 3, "floors": 30,
			"pos_wx": x, "pos_wz": 32.0, "block_x": floori(x / 128.0), "block_z": 0,
			"size_w": 24.0, "size_d": 24.0, "height_m": 64.0, "base_h": 0.0, "orient_deg": 0}
		renderer.on_s0_chunk_loaded(floori(x / 64.0), 0, {"buildings": [building]})
	renderer.set_palette_only(true)
	renderer.update_camera_global(0, 0, eye, 0.0, 352.0, focus)
	_check(renderer.lookup_building(100).lod_tier == 0 and renderer.lookup_building(102).lod_tier == 1 and
			renderer.lookup_building(104).lod_tier == 1 and renderer.lookup_building(106).lod_tier == 3,
			"400 m camera uses the feet for LOD and transitions directly to S0Far")
	renderer.configure_kenney_lod(36.0, model_m, triangles * (shadow_passes + 2), shadow_passes)
	renderer.update_camera_global(0, 0, eye, 0.0, 352.0, focus)
	_check(renderer.lookup_building(100).lod_tier == 0 and renderer.lookup_building(102).lod_tier == 1 and
			renderer.lookup_building(104).lod_tier == 3, "budget keeps nearer buildings first")
	renderer.on_s0_chunk_unloaded(0, 0)
	renderer.update_camera_global(0, 0, eye, 0.0, 352.0, focus)
	_check(renderer.lookup_building(104).lod_tier == 1 and renderer.verify_all_mappings().ok,
			"unload frees budget even at a fixed viewpoint")


func _check(ok: bool, label: String) -> void:
	if not ok:
		failures += 1
		printerr("[kenney-city] FAIL: " + label)
