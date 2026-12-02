extends SceneTree
## Render Main with --fixed-fps 30 --script <this script> -- <capture-directory>.

const Main = preload("res://scripts/main/main.gd")
const Scene = preload("res://scenes/main/main.tscn")
var _main: Main
var _output: String
var _peak_calls := 0
var _peak_tris := 0
var _mobile := false
var _failures := 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1 or DisplayServer.get_name() == "headless":
		printerr("A display and one capture directory argument are required.")
		quit(2)
		return
	_output = args[0]
	if DirAccess.make_dir_recursive_absolute(_output) != OK:
		quit(2)
		return
	_mobile = RenderingServer.get_current_rendering_method() == "mobile"
	_main = Scene.instantiate() as Main
	root.add_child(_main)
	_main._capture_mouse = false
	await _settle()
	await _capture("01-role")
	_main.choose_role(Main.Role.HUMAN)
	await _frames(8)
	if not _check_asset():
		quit(2)
		return
	await _capture("02-human-first")
	_main.hud.action_requested.emit(&"camera")
	await _frames(5)
	await _capture("03-human-third")
	_main.queue_free()
	await process_frame

	_main = Scene.instantiate() as Main
	root.add_child(_main)
	_main._capture_mouse = false
	_main.choose_role(Main.Role.GIANT)
	await _settle()
	await _capture("04-giant-50")
	for step in 2:
		_main.hud.action_requested.emit(&"up")
		await _frames(20, true)
		await _capture("05-transition-%d" % step)
		await _frames(28, true)
		await _settle()
		await _capture("06-giant-%d" % int(_main.giant.collision_height_m))
	_main.hud.action_requested.emit(&"down")
	await _frames(47, true)
	_main.hud.action_requested.emit(&"down")
	await _frames(48, true)
	_main.input.get_state().key_action(KEY_W, true)
	await _frames(23, true)
	var observer := Camera3D.new()
	_main.add_child(observer)
	observer.make_current()
	observer.fov = 56.0
	var start := _main.giant.global_position
	observer.look_at_from_position(start + Vector3(4, 16, 55), start + Vector3(0, 24, 0))
	await _capture("07-front-walk")
	_main.input.get_state().key_action(KEY_W, false)
	_main.hud.action_requested.emit(&"sit")
	await _frames(58, true)
	start = _main.giant.global_position
	observer.look_at_from_position(start + Vector3(5, 12, 47), start + Vector3(0, 11, 5))
	await _capture("08-front-sit")
	_main.hud.action_requested.emit(&"sit")
	await _frames(21, true)
	await _capture("09-front-rise")
	observer.look_at_from_position(start + Vector3(5, 44, 15), start + Vector3(0, 44, 0))
	await _frames(30, true)
	await _capture("10-face-material")
	if not _within_budget(Vector2i(_peak_calls, _peak_tris)):
		_failures += 1
	print("[stage3-capture] peak draw_calls=%d tris=%d failures=%d" % [_peak_calls, _peak_tris, _failures])
	quit(0 if _failures == 0 else 1)


func _check_asset() -> bool:
	var rig := _main.giant.rig
	print("[stage3-capture] model=%s format=%s normalized=%s city=%s spawn=%s" % [
			rig.source, rig.format_version, rig.normalized_bounds, _main.world.catalog_report.get("mode"), _main.world.spawn])
	return rig.format_version.begins_with("VRM")


func _settle() -> void:
	# Converge streaming without spending draw frames on unloaded scenery.
	RenderingServer.render_loop_enabled = false
	var prior_cap := Engine.max_fps
	Engine.max_fps = 120
	var deadline := Time.get_ticks_msec() + 75000
	while Time.get_ticks_msec() < deadline:
		await process_frame
		var stats := _main.world.stream.get_stats()
		var fine := _main.world.stream.get_ring_stats(1)
		var far := _main.world.stream.get_ring_stats(2)
		if not stats["busy"] and fine["active_count"] == fine["wanted_count"] and far["active_count"] == far["wanted_count"]:
			break
	if Time.get_ticks_msec() >= deadline:
		_failures += 1
		push_warning("Streaming was still busy after 75 seconds")
	Engine.max_fps = prior_cap
	RenderingServer.render_loop_enabled = true
	await _frames(6)


func _frames(count: int, sample := false) -> void:
	for index in count:
		await physics_frame
		if sample:
			_sample()


func _sample() -> Vector2i:
	var calls := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)
	var tris := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
	_peak_calls = maxi(_peak_calls, calls)
	_peak_tris = maxi(_peak_tris, tris)
	return Vector2i(calls, tris)


func _capture(name: String) -> void:
	await RenderingServer.frame_post_draw
	var counts := _sample()
	var location := _output.path_join(name + ".png")
	if root.get_texture().get_image().save_png(location) != OK:
		_failures += 1
	if not _within_budget(counts):
		_failures += 1
	print("[stage3-capture] %s draw_calls=%d tris=%d" % [name, counts.x, counts.y])
	await process_frame


func _within_budget(counts: Vector2i) -> bool:
	var limits := Vector2i(180, 450000) if _mobile else Vector2i(600, 1500000)
	return counts.x > 0 and counts.y > 0 and counts.x < limits.x and counts.y < limits.y
