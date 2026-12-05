extends SceneTree
## ADR-18 headless acceptance for roaming, scheduling and atomic tier changes.

const SEED := 20261204
const S0 := GigantGiantSimulation.S0
const S1 := GigantGiantSimulation.S1
const S2 := GigantGiantSimulation.S2
const STREAM_S2 := 3
const RADII := [1750.0, 3500.0, 7000.0]

var _failures := 0
var _height := GigantTerrainHeight.new()
var _city := GigantCityGenerator.new()
var _linux := GigantQualityProfile.new()
var _android := GigantQualityProfile.new()


func _initialize() -> void:
	_run.call_deferred()


func _expect(condition: bool, message: String) -> void:
	if not condition:
		_failures += 1
		printerr("[stage3-roaming] FAIL: ", message)


func _giant(tier: int, offset: Vector3, quality: GigantQualityProfile = null,
		cx: int = 0, cz: int = 0) -> GigantGiantSimulation:
	var giant := GigantGiantSimulation.new()
	_expect(giant.setup(_linux if quality == null else quality, _height, _city, SEED, tier, cx, cz, offset), "initialize tier %d" % tier)
	return giant


func _relative(position: Dictionary, cx: int = 0, cz: int = 0) -> Vector3:
	return GigantWorldGrid.global_to_local(position.chunk_x, position.chunk_z, position.offset, cx, cz, Vector3.ZERO)


func _test_boundary_and_lod() -> void:
	for tier in RADII.size():
		var radius: float = RADII[tier]
		var giant := _giant(tier, Vector3(0.0, 0.0, radius - 1.0))
		var safe := true
		var bounded_turn := true
		var steady_4hz := true
		var dist := radius - 1.0
		var last_yaw := 0.0
		for frame in 480:
			giant.step(1.0 / 60.0, 0, 0, Vector3.ZERO)
			var state := giant.get_state()
			var pos := _relative(state.position)
			dist = Vector2(pos.x, pos.z).length()
			safe = safe and dist <= radius and is_equal_approx(state.roaming_radius_m, radius)
			bounded_turn = bounded_turn and absf(angle_difference(last_yaw, state.yaw_radians)) <= 1.25 * 0.25 + 0.0001
			steady_4hz = steady_4hz and state.simulation == S2 and state.simulation_ticks == int((frame + 1) / 15.0)
			if frame < 14:
				steady_4hz = steady_4hz and is_equal_approx(dist, radius - 1.0)
			last_yaw = state.yaw_radians
		_expect(safe and bounded_turn and dist < radius - 10.0,
			"tier %d turns inward smoothly without leaving its %.0f m circle (end %.2f m)" % [tier, radius, dist])
		_expect(steady_4hz, "tier %d remains S2 and runs exactly 4 Hz" % tier)
		print("[stage3-roaming] tier %d circle %.0f m, inward return %.2f m" % [tier, radius, radius - dist])

		giant = _giant(tier, Vector3.ZERO)
		var profile := GigantGiantSimulation.get_profile(tier)
		for probe: Array in [[profile.s0_radius_m, S0], [profile.s0_radius_m + 1.0, S1],
				[profile.s1_radius_m, S1], [profile.s1_radius_m + 1.0, S2], [0, S0]]:
			giant.step(0.0, 0, 0, Vector3(probe[0], 0, 0))
			_expect(giant.get_state().simulation == probe[1], "tier %d S0/S1/S2 boundary at %s m" % [tier, probe[0]])
		giant.step(1.0 / 60.0, 0, 0, Vector3.ZERO)
		_expect(giant.get_state().simulation_ticks == 1, "near simulation resumes immediately")

	var mobile_giant := _giant(2, Vector3.ZERO, _android)
	mobile_giant.step(0.0, 0, 0, Vector3(2049.0, 0.0, 0.0))
	_expect(mobile_giant.get_state().simulation == S2, "Android quality caps the giant S1 distance")

	var recovery := _giant(0, Vector3.ZERO)
	recovery.step(0.0, 0, 0, Vector3(0, 0, -1800))
	_expect(_relative(recovery.get_state().position).z == 0.0, "moving the player center preserves giant position")
	for frame in 120:
		recovery.step(0.25, 0, 0, Vector3(0, 0, -1800))
	_expect(_relative(recovery.get_state().position).z < -55.0, "giant returns to the moved roaming circle")

	var huge := _giant(0, Vector3(63.75, 0, 63.5), _linux, 2147483648, -2147483649)
	huge.step(0.0, 2147483649, -2147483648, Vector3.ZERO)
	var large := huge.get_state()
	_expect(large.position.chunk_x == 2147483648 and large.position.chunk_z == -2147483649
		and large.position.offset.is_equal_approx(Vector3(63.75, large.position.offset.y, 63.5))
		and large.simulation == S0, "int64 chunk indices survive across the int32 edge")


func _test_routes_and_actions() -> void:
	var giant := _giant(1, Vector3.ZERO)
	var duplicate := _giant(1, Vector3.ZERO)
	var sat := false
	var rose := false
	var walked_again := false
	var valid_grade := true
	var repeatable := true
	var found_open_ground := false
	var previous := _relative(giant.get_state().position)
	for frame in 440:
		giant.step(0.25, 0, 0, Vector3.ZERO)
		duplicate.step(0.25, 0, 0, Vector3.ZERO)
		var state := giant.get_state()
		repeatable = repeatable and var_to_bytes(state) == var_to_bytes(duplicate.get_state())
		found_open_ground = found_open_ground or state.route == GigantGiantSimulation.OPEN_GROUND
		sat = sat or state.action == GigantGiantSimulation.SITTING
		rose = rose or (sat and state.action == GigantGiantSimulation.RISING)
		walked_again = walked_again or (rose and state.action == GigantGiantSimulation.WALKING)
		var pos := _relative(state.position)
		var run := Vector2(pos.x - previous.x, pos.z - previous.z).length()
		if run > 0.01:
			valid_grade = valid_grade and absf(pos.y - previous.y) <= 0.12 * float(state.height_m)
		previous = pos
	_expect(repeatable and found_open_ground and valid_grade and walked_again,
		"seeded open-country routes respect slope, repeat exactly and cycle walk/sit/rise/walk")

	var settlement := _city.find_city_near(0, 0, 4)
	_expect(settlement.exists, "world has a settlement anchor")
	if settlement.exists:
		var cx: int = settlement.chunk_x
		var cz: int = settlement.chunk_z
		var offset := Vector3(settlement.anchor_wx - cx * 64, 0, settlement.anchor_wz - cz * 64 - 200)
		giant = _giant(0, offset, _linux, cx, cz)
		giant.step(0.25, cx, cz, offset)
		var state := giant.get_state()
		_expect(state.route == GigantGiantSimulation.SETTLEMENT, "selects the authoritative settlement anchor")
		var waypoint := _relative(state.waypoint, cx, cz)
		_expect(Vector2(waypoint.x, waypoint.z).is_equal_approx(Vector2(offset.x, offset.z + 200)),
			"settlement waypoint matches city generator x/z")

	# Start off a long road between two settlements. Read the route from the
	# city generator so the test also catches transposed axes and corner errors.
	var linked_city := _city.generate_chunk(settlement.chunk_x, settlement.chunk_z)
	var followed_road := false
	for road: Dictionary in linked_city.corridors:
		var start := Vector2(road.ax, road.az)
		var corner := Vector2(road.corner_x, road.corner_z)
		if start.distance_to(corner) < 1500.0:
			continue
		var approach := start.lerp(corner, 0.3) + Vector2(72, -92)
		giant = _giant(0, Vector3(approach.x, 0, approach.y))
		giant.step(0.25, 0, 0, Vector3(approach.x, 0, approach.y))
		var state := giant.get_state()
		var waypoint := _relative(state.waypoint)
		if state.route == GigantGiantSimulation.CORRIDOR and is_equal_approx(waypoint.z, start.y):
			followed_road = waypoint.x >= minf(start.x, corner.x) and waypoint.x <= maxf(start.x, corner.x)
			if followed_road:
				break
	_expect(followed_road, "prefers a waypoint on the real road segment over nearby open ground")


func _test_river_crossing() -> void:
	# A generated river near the city with a 0.96 local grade on its bank.
	const X := 45336.0
	const START := 3930.0
	const FAR_BANK := 4030.0
	_expect(_height.sample_world_river(X, START) == 0.0 and _height.sample_world_river(X, FAR_BANK) == 0.0
		and _height.sample_world_river(X, 3950.0) < -0.12
		and absf(_height.sample_world_base(X, 3950.5) - _height.sample_world_base(X, 3950.0)) > 0.40 * 0.5,
		"river fixture crosses a bank that exceeds the old local grade limit")

	for tier in [0, 3]:
		var giant := _giant(tier, Vector3(X, 0.0, START))
		var profile := GigantGiantSimulation.get_profile(tier)
		var average_speed: float = profile.active_walk_speed_mps
		var deepest_river := 0.0
		for frame in ceili((FAR_BANK - START + 5.0) / average_speed * 60.0):
			giant.step_controlled(1.0 / 60.0, Vector2(0, 1))
			var pos := _relative(giant.get_state().position)
			deepest_river = minf(deepest_river, _height.sample_world_river(pos.x, pos.z))
		var end := _relative(giant.get_state().position)
		_expect(end.z > FAR_BANK and deepest_river < -1.0, "controlled tier %d fords the river (z=%.2f)" % [tier, end.z])
		print("[stage3-roaming] %.0f m controlled crossing %.2f m" % [GigantGiantSimulation.get_profile(tier).height_m, end.z - START])

	var ai := _giant(0, Vector3(X, 0.0, START))
	for tick in 64:
		ai.step(0.25, 0, 0, Vector3(X, 0.0, FAR_BANK + 1760.0))
	var ai_end := _relative(ai.get_state().position)
	_expect(ai.get_state().simulation == S2 and ai_end.z > FAR_BANK and absf(ai_end.x - X) < 1.0,
		"S2 AI can ford the same river on its direct return route (z=%.2f)" % ai_end.z)
	print("[stage3-roaming] S2 river crossing %.2f m, dry bank at %.2f m" % [ai_end.z - START, FAR_BANK - START])

	# A dry mountain slope with more than 6.4 m of relief across two strides.
	const RIDGE := Vector3(-32807.0, 0.0, 128112.0)
	var relief := absf(_height.sample_world_base(RIDGE.x, RIDGE.z + 8.0) - _height.sample_world_base(RIDGE.x, RIDGE.z - 8.0))
	_expect(relief > 6.4 and _height.sample_world_river(RIDGE.x, RIDGE.z) == 0.0,
			"dry ridge fixture exceeds the two-stride grade limit")
	var ridge := _giant(0, RIDGE)
	var start := _relative(ridge.get_state().position)
	for frame in 60:
		ridge.step_controlled(1.0 / 60.0, Vector2(0, 1))
	var end := _relative(ridge.get_state().position)
	_expect(start.distance_to(end) < 0.01, "dry macro slope still blocks the giant")


func _test_walk_clock() -> void:
	# ADR-21：gba 的 L1 在顶点不停世界也不停相位，单步位移与地速只由身高决定。
	# 逐档核对位移与相位，并检查 1,600 m 起不再延长步态周期。
	const DT := 0.005
	var previous_hold := 0.0
	var cadence := GigantGiantSimulation.get_profile(5)
	for tier in range(GigantGiantSimulation.MAX_TIER + 1):
		var giant := _giant(tier, Vector3.ZERO)
		var profile := GigantGiantSimulation.get_profile(tier)
		var seconds: float = profile.cycle_seconds
		var frames := ceili(seconds / DT)
		var prior := giant.get_state()
		var start := _relative(giant.get_state().position)
		var phase_total := 0.0
		var frozen := 0
		for frame in frames:
			giant.step_controlled(DT, Vector2.DOWN)
			var state := giant.get_state()
			if state.gait_holding:
				frozen += 1
			phase_total += fposmod(float(state.gait_phase) - float(prior.gait_phase), 1.0)
			prior = state
		var elapsed := frames * DT
		var moved := _relative(giant.get_state().position).distance_to(start)
		var expected_speed: float = profile.active_walk_speed_mps
		_expect(frozen == 0, "%.0f m never freezes the world at the apex" % profile.height_m)
		_expect(absf(moved - expected_speed * elapsed) <= expected_speed * elapsed * 0.01,
			"%.0f m walks at the gba speed law (%.2f m in %.3f s, expected %.2f m/s)" %
			[profile.height_m, moved, elapsed, expected_speed])
		_expect(absf(phase_total - elapsed / seconds) <= 0.02,
			"%.0f m gait clock follows the gba step law (%.3f cycles, expected %.3f)" %
			[profile.height_m, phase_total, elapsed / seconds])
		_expect(is_equal_approx(float(profile.step_seconds), float(profile.stride_m) / expected_speed),
			"%.0f m step clock agrees with stride and speed" % profile.height_m)
		if profile.height_m <= cadence.height_m:
			_expect(profile.apex_hold_s > previous_hold, "apex hold grows through 1,600 m")
		else:
			var scale := float(profile.height_m) / float(cadence.height_m)
			_expect(is_equal_approx(profile.cycle_seconds, cadence.cycle_seconds) and
					is_equal_approx(profile.apex_hold_s, cadence.apex_hold_s) and
					is_equal_approx(expected_speed, float(cadence.active_walk_speed_mps) * scale),
					"%.0f m keeps the 1,600 m cadence and scales speed with stride" % profile.height_m)
		previous_hold = profile.apex_hold_s
		if tier in [0, 3, 5, 6, GigantGiantSimulation.MAX_TIER]:
			print("[stage3-roaming] %.0f m stride=%.2f m step=%.3f s speed=%.2f m/s apex platform=%.3f s" %
				[profile.height_m, float(profile.stride_m), float(profile.step_seconds), expected_speed,
				float(profile.apex_hold_s)])


func _test_scaling_and_scheduler() -> void:
	var giant := _giant(0, Vector3.ZERO, _android)
	var scheduler := GigantStreamScheduler.new()
	_expect(scheduler.setup(_android, _height), "initialize scheduler")
	scheduler.set_giant_scale(0.0)
	scheduler.set_center_global(20, 25, Vector3.ZERO)
	giant.step(0.0, 0, 0, Vector3(42, 0, 0))
	scheduler.sync_giant(giant)
	_expect(scheduler.is_chunk_in_ring(STREAM_S2, 28, 0), "S2 eligibility includes a tangent chunk")
	giant.step(0.0, 0, 0, Vector3(41, 0, 0))
	scheduler.sync_giant(giant)
	_expect(not scheduler.is_chunk_in_ring(STREAM_S2, 28, 0)
		and scheduler.is_chunk_in_ring(0, 20, 25) and not scheduler.is_chunk_in_ring(0, 0, 0),
		"S2 follows sub-threshold player movement independently of the streaming center")
	giant.step(0.0, -2, 4, Vector3(8, 0, 12))
	scheduler.sync_giant(giant)
	_expect(scheduler.get_ring_stats(STREAM_S2).radius_m == 1750.0, "scheduler uses exact tier-1 radius and player center")
	_expect(not scheduler.is_chunk_in_ring(STREAM_S2, 30, 4), "far test chunk starts outside")
	_expect(not giant.request_tier_step(-1) and not giant.request_tier_step(2)
		and not giant.request_tier_step(4294967297) and not giant.request_tier_step(1, 0.49)
		and not giant.request_tier_step(1, 1.01), "invalid directions, range and durations are rejected")

	_expect(giant.request_tier_step(1), "request exactly one upward tier")
	_expect(not giant.request_tier_step(1) and not giant.request_tier_step(-1), "reject concurrent tier requests")
	_expect(not giant.can_attack(), "attack is locked on the request frame")
	var transition_valid := true
	for frame in 44:
		var pending := giant.step(1.0 / 60.0, -2, 4, Vector3(8, 0, 12))
		var mid := giant.get_state()
		scheduler.sync_giant(giant)
		transition_valid = transition_valid and pending.is_empty() and mid.tier == 0 and mid.collision_revision == 0
		transition_valid = transition_valid and mid.attack_locked and not giant.can_attack()
		transition_valid = transition_valid and mid.visual_scale > 1.0 and mid.visual_scale < 2.0
		transition_valid = transition_valid and mid.camera_height_m > 47.0 and mid.camera_fov_degrees > 75.0
		transition_valid = transition_valid and mid.visual_stride_m > 8.0 and mid.visual_speed_mps > 8.0
		transition_valid = transition_valid and scheduler.get_ring_stats(STREAM_S2).radius_m == 1750.0
	_expect(transition_valid, "44 interpolation frames affect presentation only and lock attacks")
	var event := giant.step(1.0 / 60.0, -2, 4, Vector3(8, 0, 12))
	_expect(event.get("from_tier", -1) == 0 and event.get("to_tier", -1) == 1
		and event.get("revision", -1) == 1 and event.get("collision_profile", {}).get("foot_length_m") == 14.3
		and giant.can_attack() and giant.get_state().visual_scale == 2.0, "the 45th frame emits one atomic replacement")
	scheduler.sync_giant(giant)
	var stream_ring := scheduler.get_ring_stats(STREAM_S2)
	_expect(stream_ring.radius_m == 3500.0 and stream_ring.on_demand and stream_ring.wanted_count == 0
		and scheduler.is_chunk_in_ring(STREAM_S2, 30, 4), "scheduler expands S2 eligibility without bulk manifests")
	_expect(giant.step(0.1, 0, 0, Vector3.ZERO).is_empty(), "later frame cannot replay the event")

	_expect(giant.request_tier_step(1, 0.5), "accept half-second upgrade")
	event = giant.step(0.5, 0, 0, Vector3.ZERO)
	scheduler.sync_giant(giant)
	_expect(event.get("revision") == 2 and event.get("to_tier") == 2 and giant.get_state()["can_increase_tier"]
		and scheduler.get_ring_stats(STREAM_S2).radius_m == 7000.0, "legacy 200 m tier remains extensible and keeps its scheduler radius")
	_expect(giant.request_tier_step(-1, 1.0) and giant.step(0.999, 0, 0, Vector3.ZERO).is_empty()
		and not giant.can_attack(), "one-second downgrade remains locked before the endpoint")
	event = giant.step(0.001, 0, 0, Vector3.ZERO)
	_expect(event.get("revision") == 3 and event.get("from_tier") == 2 and event.get("to_tier") == 1,
		"one-second downgrade commits one tier on the endpoint")
	_expect(giant.request_tier_step(-1, 0.5) and giant.step(0.5, 0, 0, Vector3.ZERO).get("to_tier") == 0,
		"second downgrade requires a separate input")
	scheduler.set_giant_scale(1.0)
	_expect(scheduler.get_ring_stats(STREAM_S2).radius_m == 2048.0, "standalone scheduler mode remains available")
	scheduler.free()


func _run() -> void:
	_height.set_world_seed(SEED)
	_expect(_city.setup(SEED, _height), "initialize the ADR-16 city generator")
	_expect(_linux.load_from_file("res://data/profiles/gigant_profile_linux.json"), "load Linux quality")
	_expect(_android.load_from_file("res://data/profiles/gigant_profile_android.json"), "load Android quality")
	_test_boundary_and_lod()
	_test_routes_and_actions()
	_test_river_crossing()
	_test_walk_clock()
	_test_scaling_and_scheduler()
	print("[stage3-roaming] ", "PASS" if _failures == 0 else "FAIL (%d)" % _failures)
	quit(1 if _failures else 0)
