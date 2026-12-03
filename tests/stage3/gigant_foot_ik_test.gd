extends SceneTree
## ADR-18 headless IK correctness and per-callback H3 budget.

const SEED := 20261204
const DROP := 0.75
const FOOT_LENGTH := 7.2
const FOOT_WIDTH := 2.9
const PROXY_LAYER := 1 << 8
const H3_LIMIT_MS := 0.05
const WARMUP := 48
const RUNS := 256
const CHUNK_X := 123
const CHUNK_Z := -81
const CORNERS := [Vector2(-1, -1), Vector2(1, -1), Vector2(-1, 1), Vector2(1, 1)]

var _failures := 0
var _height := GigantTerrainHeight.new()
var _skeleton := Skeleton3D.new()
var _ik := GigantFootIK.new()
var _capture_bones := true
var _actual: Array[Transform3D] = []
var _base: float
var _offset := Vector3(32, 0, 32)


func _initialize() -> void:
	_run.call_deferred()


func _expect(condition: bool, message: String) -> void:
	if not condition:
		_failures += 1
		printerr("[stage3-ik] FAIL: ", message)


func _capture() -> void:
	if _capture_bones:
		_actual.clear()
		for bone in 6:
			_actual.push_back(_skeleton.global_transform * _skeleton.get_bone_global_pose(bone))


func _make_rig() -> void:
	_skeleton.position = Vector3(_offset.x, _base + 7.2, _offset.z)
	_skeleton.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
	for leg in 2:
		var hip := _skeleton.add_bone("hip_%d" % leg)
		var knee := _skeleton.add_bone("knee_%d" % leg)
		var ankle := _skeleton.add_bone("ankle_%d" % leg)
		_skeleton.set_bone_parent(knee, hip)
		_skeleton.set_bone_parent(ankle, knee)
		_skeleton.set_bone_rest(hip, Transform3D(Basis.IDENTITY, Vector3(-6.0 if leg == 0 else 6.0, 0, 0)))
		_skeleton.set_bone_rest(knee, Transform3D(Basis.IDENTITY, Vector3(0, -4.0, -1.6)))
		_skeleton.set_bone_rest(ankle, Transform3D(Basis.IDENTITY, Vector3(0, -4.0, 1.6)))
		_expect(_ik.set_leg(leg, hip, knee, ankle), "configure leg %d" % leg)
	_skeleton.reset_bone_poses()
	_ik.set_terrain_height(_height)
	_ik.set_origin_global(CHUNK_X, CHUNK_Z, Vector3.ZERO)
	_expect(_ik.set_sole(FOOT_LENGTH, FOOT_WIDTH, DROP, 4), "configure four contacts per foot")
	_expect(not _ik.set_sole(FOOT_LENGTH, FOOT_WIDTH, DROP, 5), "reject an invalid number of probes")
	_expect(not _ik.set_leg(1, 0, 4, 5), "reject overlapping leg chains")
	_ik.modification_processed.connect(_capture)
	_ik.set_timing_enabled(true)
	root.add_child(_skeleton)
	_skeleton.add_child(_ik)


func _static_ground(local: Vector3) -> float:
	return _height.sample_world_base(CHUNK_X * 64.0 + local.x, CHUNK_Z * 64.0 + local.z)


func _add_static_heightfield() -> HeightMapShape3D:
	var data := _height.bake_chunk_heightfield(CHUNK_X, CHUNK_Z, 64)
	var field := HeightMapShape3D.new()
	field.map_width = 65
	field.map_depth = 65
	field.map_data = data
	var collision := CollisionShape3D.new()
	collision.shape = field
	var body := StaticBody3D.new()
	body.position = _offset
	body.collision_layer = 1
	body.add_child(collision)
	root.add_child(body)
	return field


func _proxy_height(x: float, z: float) -> float:
	return _base - 1.0 + 0.12 * (x - _offset.x) + 0.06 * (z - _offset.z)


func _add_slope_proxy(left_x: float, right_x: float) -> void:
	# ADR-05 style local convex support, on its own layer below the heightfield.
	var points := PackedVector3Array()
	for x: float in [left_x, right_x]:
		for z: float in [24.0, 40.0]:
			var top := _proxy_height(x, z)
			points.push_back(Vector3(x, top, z))
			points.push_back(Vector3(x, top - 2.0, z))
	var hull := ConvexPolygonShape3D.new()
	hull.points = points
	var collision := CollisionShape3D.new()
	collision.shape = hull
	var body := StaticBody3D.new()
	body.collision_layer = PROXY_LAYER
	body.add_child(collision)
	root.add_child(body)


func _next_manual() -> Dictionary:
	var previous: int = _ik.get_last_solve().solves
	_skeleton.advance(1.0 / 60.0)
	for frame in 5:
		await process_frame
		var result := _ik.get_last_solve()
		if result.solves > previous:
			return result
	_expect(false, "engine did not call the SkeletonModifier3D")
	return _ik.get_last_solve()


func _next_physics() -> Dictionary:
	await _ik.modification_processed
	return _ik.get_last_solve()


func _verify_rig(result: Dictionary, reachable: bool) -> void:
	_expect(_actual.size() == 6, "captured all engine bone poses during modification_processed")
	for leg in 2:
		var foot: Dictionary = result.feet[leg]
		_expect(foot.solved and foot.reachable == reachable, "leg %d pose and reach status" % leg)
		if not foot.solved or _actual.size() != 6:
			continue
		var j := leg * 3
		var segment_length := Vector2(1.6, 4.0).length() * _skeleton.transform.basis.x.length()
		_expect(absf(_actual[j].origin.distance_to(_actual[j + 1].origin) - segment_length) < 0.002
			and absf(_actual[j + 1].origin.distance_to(_actual[j + 2].origin) - segment_length) < 0.002,
			"leg %d retains both segment lengths" % leg)
		_expect(_actual[j + 2].basis.y.normalized().dot(foot.normal) > 0.99999
			and _actual[j + 2].origin.distance_to(foot.ankle.origin) < 0.002
			and _actual[j + 1].origin.distance_to(foot.knee.origin) < 0.002,
			"leg %d applies the solved poses and aligns foot up to the ground normal" % leg)


func _verify_terrain_fit(result: Dictionary, core: GigantWorldCore = null) -> void:
	for leg in 2:
		var x := _offset.x + (-6.0 if leg == 0 else 6.0)
		var ground: Array[float] = []
		for corner: Vector2 in CORNERS:
			var probe := Vector3(x + corner.x * FOOT_WIDTH * 0.5, 0, _offset.z + corner.y * FOOT_LENGTH * 0.5)
			# The current surface: base land plus the L0 depressions the authority holds.
			var depression: float = core.height_delta(CHUNK_X * 64.0 + probe.x, CHUNK_Z * 64.0 + probe.z) if core else 0.0
			ground.push_back(_static_ground(probe) + depression)
		var dx := (ground[1] + ground[3] - ground[0] - ground[2]) * 0.25
		var dz := (ground[2] + ground[3] - ground[0] - ground[1]) * 0.25
		var expected_normal := Vector3(-dx / (FOOT_WIDTH * 0.5), 1, -dz / (FOOT_LENGTH * 0.5)).normalized()
		var expected_support := -INF
		for i in CORNERS.size():
			expected_support = maxf(expected_support, ground[i] - dx * CORNERS[i].x - dz * CORNERS[i].y)
		var foot: Dictionary = result.feet[leg]
		_expect(expected_normal.dot(foot.normal) > 0.99999
			and absf(foot.sole.y - expected_support) < 0.002,
			"foot %d fits its static contact samples with an upward normal and no corner penetration" % leg)


func _benchmark(points_per_foot: int, use_proxy: bool) -> void:
	_expect(_ik.set_sole(FOOT_LENGTH, FOOT_WIDTH, DROP, points_per_foot), "configure benchmark sample count")
	var times := PackedFloat64Array()
	for i in WARMUP + RUNS:
		var result: Dictionary
		if use_proxy:
			result = await _next_physics()
		else:
			result = await _next_manual()
		if i >= WARMUP:
			times.push_back(result.msec)
	var sample_check := _ik.get_last_solve()
	_expect(sample_check.samples == 2 * points_per_foot
		and sample_check.proxy_hits == (2 * points_per_foot if use_proxy else 0), "benchmarked sample and proxy-hit count")
	times.sort()
	var middle := RUNS >> 1
	var median := 0.5 * (times[middle - 1] + times[middle])
	var maximum := times[RUNS - 1]
	print("[stage3-ik] %s, probes=%d, warmup=%d, samples=%d, median=%.6f ms, max=%.6f ms, budget=%.3f ms" %
		["Jolt convex proxies" if use_proxy else "authoritative height", 2 * points_per_foot,
		WARMUP, RUNS, median, maximum, H3_LIMIT_MS])
	_expect(median > 0.0 and maximum > 0.0, "positive native timing samples")
	_expect(maximum <= H3_LIMIT_MS, "H3 single-call budget with %d probes" % (2 * points_per_foot))


func _run() -> void:
	_height.set_world_seed(SEED)
	_base = _static_ground(_offset)
	var static_field := _add_static_heightfield()
	var before := static_field.map_data
	_make_rig()
	var initial := await _next_manual()
	_expect(initial.samples == 8 and initial.proxy_hits == 0, "four points per foot on the static height source")
	_verify_rig(initial, true)
	_verify_terrain_fit(initial)

	_height.add_crater(CHUNK_X * 64.0 + 26, CHUNK_Z * 64.0 + 32, 8, 8, 0, 2.0)
	var stamped := await _next_manual()
	_expect(static_field.map_data == before and _height.sample_world(CHUNK_X * 64.0 + 26, CHUNK_Z * 64.0 + 32)
		< _static_ground(Vector3(26, 0, 32)) - 1.9, "CraterStamp changes render data while Jolt heightfield remains static")
	_expect(stamped.feet[0].sole.is_equal_approx(initial.feet[0].sole), "ignores render-only crater without a local proxy")

	# Same global terrain query after a presentation-space origin shift.
	_skeleton.position -= Vector3(16, 3, -8)
	_ik.set_origin_global(CHUNK_X, CHUNK_Z, Vector3(16, 3, -8))
	var shifted := await _next_manual()
	_expect(shifted.feet[0].normal.is_equal_approx(initial.feet[0].normal)
		and Vector3(shifted.feet[0].sole + Vector3(16, 3, -8)).is_equal_approx(initial.feet[0].sole),
		"keeps world-space ground contact across an origin shift")
	_skeleton.position += Vector3(16, 3, -8)
	_ik.set_origin_global(CHUNK_X, CHUNK_Z, Vector3.ZERO)

	_skeleton.basis = Basis(Vector3.UP, 0.38).scaled(Vector3.ONE * 1.25)
	var transformed := await _next_manual()
	_verify_rig(transformed, true)
	_skeleton.basis = Basis.IDENTITY

	# ADR-20：权威高度源同样叠加 L0 当前差分，与地表和人类脚印凸包代理读取同一地表。
	var core := GigantWorldCore.new()
	var city := GigantCityGenerator.new()
	_expect(city.setup(SEED, _height) and core.setup(city, _height, SEED), "depression authority for the IK")
	_expect(core.submit_contact(2, 1, 0, CHUNK_X, CHUNK_Z, Vector3(26, 0, 32), 0.0), "seat contact under the left sole")
	core.drain_impacts()
	_skeleton.position.y -= 1.0
	_ik.set_world_core(core)
	var depressed := await _next_manual()
	_verify_rig(depressed, true)
	_verify_terrain_fit(depressed, core)
	_expect(depressed.feet[0].sole.y < initial.feet[0].sole.y - 1.0, "left sole settles into the L0 depression under it")
	_expect(absf(depressed.feet[1].sole.y - initial.feet[1].sole.y) < 0.002, "right sole keeps its height outside the depression")
	_ik.set_world_core(null)
	_skeleton.position.y += 1.0

	_skeleton.position.y += 12.0
	var unreachable := await _next_manual()
	_verify_rig(unreachable, false)
	_skeleton.position.y -= 12.0

	_capture_bones = false
	await _benchmark(4, false)
	await _benchmark(8, false)

	_add_slope_proxy(19.0, 31.0)
	_skeleton.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_PHYSICS
	_ik.set_proxy_mask(PROXY_LAYER)
	_capture_bones = true
	await _next_physics()
	var proxy := await _next_physics()
	_expect(proxy.samples == 16 and proxy.proxy_hits == 8, "Jolt raycasts hit the left-foot convex proxy only")
	_verify_rig(proxy, true)
	var left: Dictionary = proxy.feet[0]
	var expected := Vector3(-0.12, 1, -0.06).normalized()
	_expect(Vector3(left.normal).dot(expected) > 0.99999
		and absf(left.sole.y - _proxy_height(left.sole.x, left.sole.z)) < 0.002,
		"left foot follows the local depressed proxy normal and height")
	_expect(absf(proxy.feet[1].sole.y - initial.feet[1].sole.y) < 0.03,
		"right foot falls back to the static height source")
	_capture_bones = false
	_add_slope_proxy(33.0, 45.0)
	await _benchmark(8, true)
	print("[stage3-ik] ", "PASS" if _failures == 0 else "FAIL (%d)" % _failures)
	quit(1 if _failures else 0)
