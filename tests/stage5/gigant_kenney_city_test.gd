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
		for spec in Catalog.BUILDING_SPECS:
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
			total_lod0 += int(sample.lod0_tris)
			total_lod1 += int(sample.lod1_tris)
		print("[kenney-city] mobile=%s archetypes=%d triangles=%d/%d" % [
			mobile, report.kenney_ids.size(), total_lod0, total_lod1])
		renderer.free()

	var fallback := GigantCityRenderer.new()
	root.add_child(fallback)
	var report := Catalog.load_and_register(fallback, "res://assets/external/absent",
			true, true, true, true)
	_check(report.mode == "whitebox" and report.kenney_ids.is_empty(), "--whitebox bypasses Kenney")
	fallback.free()
	print("[kenney-city] failures=%d" % failures)
	quit(0 if failures == 0 else 1)


func _check(ok: bool, label: String) -> void:
	if not ok:
		failures += 1
		printerr("[kenney-city] FAIL: " + label)
