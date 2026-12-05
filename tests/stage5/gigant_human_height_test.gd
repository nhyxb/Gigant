extends "res://tests/stage4/gigant_presentation_test.gd"
## ADR-22: the human identity steps the giant's tier and keeps its own near field.
## godot --headless --path . --fixed-fps 60 --script res://tests/stage5/gigant_human_height_test.gd -- --whitebox

const STREAM_S2 := 3
const HUMAN_NEAR := 0.06
const CITY_BUILDINGS := 0


func _run() -> void:
	var sandbox := Scene.instantiate() as Sandbox
	sandbox.model_paths = []
	root.add_child(sandbox)
	_expect(sandbox.choose_role(Sandbox.Role.HUMAN), "human round starts")
	var world := sandbox.world
	var camera := sandbox.camera
	var ui := sandbox.hud
	for frame in 6:
		await physics_frame

	_expect(sandbox.get_role() == Sandbox.Role.HUMAN and sandbox._giant_presentation == null,
			"the observer renders the giant in world space")
	_expect(ui._touch_buttons[&"up"].visible and ui._touch_buttons[&"down"].visible and
			not ui._touch_buttons[&"sit"].visible,
			"height buttons are shown to the human and sitting stays giant-only")
	_expect(int(sandbox.simulation.get_state().tier) == 0 and
			is_equal_approx(sandbox.giant.collision_height_m, 50.0), "the round starts at 50 m")
	_expect(_human_scale(world, camera), "the near field stays human scale at 50 m")
	_expect("巨人 50 m" in ui._readout.text, "the readout names the giant height: %s" % ui._readout.text)

	# E queues one upward tier through the same action queue as the touch button.
	var up := InputEventKey.new()
	up.physical_keycode = KEY_E
	up.pressed = true
	sandbox._unhandled_key_input(up)
	for frame in 3:
		await physics_frame
	var locked: Dictionary = sandbox.simulation.get_state()
	_expect(int(locked["target_tier"]) == 1 and bool(locked["attack_locked"]),
			"E starts the 100 m transition and locks it")
	sandbox._unhandled_key_input(up)
	await physics_frame
	_expect(int(sandbox.simulation.get_state()["target_tier"]) == 1,
			"a second step is rejected while the transition is locked")
	_expect(_human_scale(world, camera), "the transition leaves the human near field alone")
	await _wait(func() -> bool: return int(sandbox.simulation.get_state().tier) == 1, 240,
			"the 100 m tier commits")
	for frame in 4:
		await physics_frame
	_expect(is_equal_approx(sandbox.giant.collision_height_m, 100.0) and
			is_equal_approx(float(sandbox.simulation.get_state()["height_m"]), 100.0),
			"the committed tier drives the collision height")
	_expect(sandbox.giant._tier == 1, "the actor presents the committed tier")
	_expect("巨人 100 m" in ui._readout.text, "the readout follows the tier: %s" % ui._readout.text)
	_expect(not ui._touch_buttons[&"down"].disabled and not ui._touch_buttons[&"up"].disabled,
			"the buttons unlock after the commit")
	_expect(is_equal_approx(float(world.stream.get_ring_stats(STREAM_S2)["radius_m"]), 3500.0),
			"the roaming radius follows the new tier")

	# The touch button shares the request path. 400 m would switch the city to the
	# palette ring for the giant identity; the human observer must keep full S0.
	for target: int in [2, 3]:
		sandbox.hud.action_requested.emit(&"up")
		await _wait(func() -> bool: return int(sandbox.simulation.get_state().tier) == target, 240,
				"tier %d commits" % target)
		for frame in 4:
			await physics_frame
		_expect(_human_scale(world, camera) and not world._palette_ring,
				"the giant tier never re-declares the human city view at tier %d" % target)
		_expect(int(world._city_detail) == CITY_BUILDINGS,
				"the human keeps complete three-dimensional S0 at tier %d" % target)
	_expect(is_equal_approx(sandbox.giant.collision_height_m, 400.0),
			"the touch path commits the 400 m tier")

	# Q returns to the 50 m baseline.
	var down := InputEventKey.new()
	down.physical_keycode = KEY_Q
	down.pressed = true
	for step in 3:
		sandbox._unhandled_key_input(down)
		await _wait(func() -> bool: return int(sandbox.simulation.get_state().tier) == 2 - step, 240,
				"return to tier %d" % (2 - step))
		for frame in 4:
			await physics_frame
	_expect(int(sandbox.simulation.get_state().tier) == 0 and
			is_equal_approx(sandbox.giant.collision_height_m, 50.0), "Q walks back down to 50 m")
	_expect(ui._touch_buttons[&"down"].disabled, "the lowest tier disables the shrink button")
	_expect(_human_scale(world, camera), "the near field survives the whole round trip")

	# The human never drives the giant's legs: only the L1 AI walks and sits.
	_expect(not sandbox.simulation.request_sit_toggle(),
			"sitting remains outside the human observer's control")
	_expect(sandbox.simulation.step_controlled(1.0 / 60.0, Vector2.ZERO).is_empty(),
			"the human keeps the uncontrolled L1 step path")

	sandbox.queue_free()
	await process_frame
	print("[human-height] failures=", _failures)
	quit(0 if _failures == 0 else 1)


## ADR-20 §1: the observer scale, not the giant tier, selects the human near field.
func _human_scale(world: Node, camera: Camera3D) -> bool:
	return is_equal_approx(camera.near, HUMAN_NEAR) and int(world._city_detail) == CITY_BUILDINGS
