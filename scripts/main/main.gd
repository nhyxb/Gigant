extends Node3D

signal sound_triggers_ready(triggers: Array)

const World = preload("res://scripts/world/gigant_sandbox_world.gd")
const Actor = preload("res://scripts/characters/gigant_giant_actor.gd")
const RoundUI = preload("res://scripts/main/gigant_round_ui.gd")
const Loader = preload("res://scripts/characters/gigant_character_loader.gd")
const GiantPresentation = preload("res://scripts/world/gigant_giant_presentation.gd")

enum Role { NONE, HUMAN, GIANT }

const HUMAN_HEIGHT := 1.8
const HUMAN_RADIUS := 0.27
const HUMAN_SPEED := 3.0
const GROUND_LAYER := 1
const CAMERA_HEIGHT_RESPONSE := 14.0
const CAMERA_RETRACT_RESPONSE := 26.0
const CAMERA_RECOVER_RESPONSE := 7.0
const CAMERA_RECOVER_DELAY := 0.06
const CAMERA_OCCLUSION_BUFFER := 0.30
# Low-frequency camera shake from impacts (ADR-20 表现层附录 §5).
const SHAKE_FREQUENCY := 3.2
const SHAKE_SEAT_FREQUENCY := 2.1
const SHAKE_DECAY := 4.5
const SHAKE_DURATION := 1.4

@onready var world: World = $World
@onready var giant: Actor = $Giant
@onready var human: CharacterBody3D = $Human
@onready var camera: Camera3D = $Camera
@onready var input: GigantInputNode = $Input
@onready var hud: RoundUI = $HUD

var simulation := GigantGiantSimulation.new()
var _giant_presentation: GiantPresentation
var model_paths: Array[String] = Loader.CANDIDATES
var deaths := 0
var third_person := false
var giant_third_person := true
var _role := Role.NONE
var _world_ready := false
var _yaw := PI
var _pitch := -0.36
var _rebirth_immunity := 0.0
var _action_queue: Array[StringName] = []
var _touch_blocks := {}
var _touch_starts := {}
var _capture_mouse := true
var _metrics_enabled := false
var _metrics_elapsed := 0.0
var _metrics_peak := Vector2i.ZERO
var _metrics_last_frame_usec := 0
var _metrics_peak_frame_usec := 0
var _metrics_physics_usec := 0
var _metrics_view_usec := 0
var _metrics_present_usec := 0
var _camera_eye_y := NAN
var _camera_pullback_fraction := 1.0
var _camera_recover_delay := 0.0
var _shakes: Array[Vector4] = [] # age, amplitude (m), frequency (Hz), phase


func _ready() -> void:
	_metrics_enabled = OS.is_debug_build() and (
			"--sandbox-metrics" in OS.get_cmdline_user_args() or
			(OS.has_feature("android") and FileAccess.file_exists("user://sandbox_metrics.flag")))
	_capture_mouse = DisplayServer.get_name() != "headless" and not hud.touch_controls
	input.set_process_input(false)
	get_viewport().size_changed.connect(_refresh_input_size)
	hud.role_selected.connect(choose_role)
	hud.action_requested.connect(_queue_action)
	sound_triggers_ready.connect(_play_sound_triggers)
	_world_ready = world.setup("--whitebox" in OS.get_cmdline_user_args())
	if not _world_ready:
		return
	for node in [giant, human, camera]:
		world.origin.register_node(node)
	human.global_position = world.local_point(world.spawn)
	world.origin.update_reference_position(human.global_position)
	camera.global_position = human.global_position + Vector3(0.0, 37.0, -54.0)
	camera.rotation = Vector3(_pitch, _yaw, 0.0)
	camera.reset_physics_interpolation()
	human.hide()
	giant.hide()
	world.update_view(human, camera, camera.global_transform)
	_refresh_input_size()


func get_role() -> int:
	return _role


func choose_role(next_role: int) -> bool:
	if not _world_ready or _role != Role.NONE or next_role not in [Role.HUMAN, Role.GIANT]:
		return false
	var start := world.local_point(world.spawn)
	if next_role == Role.HUMAN:
		# Leave enough room to see the full first giant before the encounter.
		start += Vector3(9.0, 0.0, 62.0)
	var where := world.origin.global_from_local(start)
	if not simulation.setup(world.profile, world.height, world.city, World.WORLD_SEED,
			GigantGiantSimulation.TIER_50_M, where["chunk_x"], where["chunk_z"], where["offset"]):
		return false
	simulation.attach_world_core(world.authority)
	giant.setup(world.height, world.origin, model_paths, world.authority)
	if next_role == Role.GIANT:
		giant.prepare_first_person()
		_giant_presentation = GiantPresentation.new()
		add_child(_giant_presentation)
		_giant_presentation.setup(world.sun, world.environment.environment)
	giant.foot_landed.connect(_on_foot_landed)
	giant.seated.connect(_on_seated)
	if _metrics_enabled:
		print("[gigant-sandbox] role=%d model=%s format=%s city=%s" % [
				next_role, giant.rig.source, giant.rig.format_version, world.catalog_report.get("mode")])
	giant.commit_collision(GigantGiantSimulation.get_profile(GigantGiantSimulation.TIER_50_M), 0)
	_role = next_role as Role
	giant.show()
	input.get_state().clear()
	hud.enter_round(_role)
	if _capture_mouse and get_window().has_focus():
		Input.set_mouse_mode(Input.MOUSE_MODE_CAPTURED)
	if _role == Role.HUMAN:
		_pitch = 0.28
		hud.update_human(simulation.get_state(), false)
	else:
		simulation.step_controlled(0.0, Vector2.ZERO)
	return true


func _refresh_input_size() -> void:
	input.refresh_screen_size()
	if hud.touch_controls:
		input.get_state().set_joystick_radius(76.0)


func _queue_action(action: StringName) -> void:
	if _role != Role.NONE:
		_action_queue.append(action)


func _input(event: InputEvent) -> void:
	# Touch is handled directly so action buttons also work with a held joystick.
	if event is InputEventMouse and event.device == InputEvent.DEVICE_ID_EMULATION:
		get_viewport().set_input_as_handled()
		return
	if event is InputEventScreenTouch:
		if event.pressed and hud.consume_touch_press(event.position):
			_touch_blocks[event.index] = true
			get_viewport().set_input_as_handled()
			return
		if _touch_blocks.has(event.index):
			if not event.pressed or event.canceled:
				_touch_blocks.erase(event.index)
			get_viewport().set_input_as_handled()
			return
		if event.pressed:
			_touch_starts[event.index] = event.position
		else:
			_touch_starts.erase(event.index)
	elif event is InputEventScreenDrag:
		if _touch_blocks.has(event.index):
			get_viewport().set_input_as_handled()
			return
	elif event is InputEventMouseMotion and Input.get_mouse_mode() != Input.MOUSE_MODE_CAPTURED and not Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT):
		return
	if _role != Role.NONE:
		input.feed_event(event)


func _unhandled_key_input(event: InputEvent) -> void:
	if not event is InputEventKey or not event.pressed or event.echo:
		return
	if _role == Role.NONE:
		if event.physical_keycode == KEY_1 or event.physical_keycode == KEY_2:
			choose_role(Role.HUMAN if event.physical_keycode == KEY_1 else Role.GIANT)
		return
	match event.physical_keycode:
		KEY_HOME:
			if _metrics_enabled and _role == Role.GIANT and simulation.request_tier(0):
				world.prepare_tier_view(50.0)
		KEY_V:
			_queue_action(&"camera")
		KEY_Q:
			_queue_action(&"down")
		KEY_E:
			_queue_action(&"up")
		KEY_SPACE:
			_queue_action(&"sit")
		KEY_ESCAPE, KEY_M:
			if _capture_mouse:
				var captured := Input.get_mouse_mode() == Input.MOUSE_MODE_CAPTURED
				Input.set_mouse_mode(Input.MOUSE_MODE_VISIBLE if captured else Input.MOUSE_MODE_CAPTURED)


func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_FOCUS_OUT and is_node_ready():
		input.get_state().clear()
		_touch_starts.clear()
		_touch_blocks.clear()


func _physics_process(delta: float) -> void:
	if _role == Role.NONE:
		return
	var physics_start := Time.get_ticks_usec() if _metrics_enabled else 0
	for action in _action_queue:
		_apply_action(action)
	_action_queue.clear()
	var look := input.consume_look_delta()
	_yaw = wrapf(_yaw - look.x, -PI, PI)
	# The giant can look down to its own feet in first person (ADR-20 §2).
	var down_limit := -1.52 if _role == Role.GIANT and not giant_third_person else -1.45
	_pitch = clampf(_pitch - look.y, down_limit, 1.45)
	var move := input.get_move_vector()
	var relative := Basis(Vector3.UP, _yaw) * Vector3(move.x, 0.0, -move.y)
	var event: Dictionary
	var audio: Array = []
	if _role == Role.HUMAN:
		world.stream.update_footprint_proxy(human)
		_move_human(relative, delta)
		var ear := world.origin.global_from_local(human.global_position + Vector3.UP * (HUMAN_HEIGHT - 0.13))
		world.authority.set_listener(ear["chunk_x"], ear["chunk_z"], ear["offset"])
		audio = world.authority.advance_sound(delta)
		var player := world.origin.global_from_local(human.global_position)
		event = simulation.step(delta, player["chunk_x"], player["chunk_z"], player["offset"])
	else:
		simulation.set_tier_transition_ready(world.stream.city_prefetch_ready())
		event = simulation.step_controlled(delta, Vector2(relative.x, relative.z))
	if not event.is_empty():
		giant.commit_collision(event["collision_profile"], event["revision"])
		if _role == Role.GIANT:
			world.set_city_view(giant.collision_height_m)
	var state := simulation.get_state()
	if _giant_presentation:
		var visual_height := float(state["visual_scale"]) * 50.0
		giant.set_render_spaces(
				_giant_presentation.foreground if visual_height >= GiantPresentation.FOREGROUND_HEIGHT_M else null,
				_giant_presentation.silhouette if visual_height >= GiantPresentation.SHADOW_HEIGHT_M else null)
	var observer_at := camera.global_position if _role == Role.HUMAN else Vector3.INF
	giant.present(state, delta, observer_at, camera.fov, get_viewport().get_visible_rect().size.y)
	var impacts := world.authority.drain_impacts()
	world.present_impacts(impacts)
	for impact: Dictionary in impacts:
		_start_shake(impact)
		if _role == Role.GIANT:
			world.soundscape.play_contact(impact)
	world.soundscape.set_observer_height(giant.collision_height_m, _role == Role.GIANT)
	world.stream.sync_giant(simulation)
	if _role == Role.HUMAN:
		_rebirth_immunity = maxf(0.0, _rebirth_immunity - delta)
		if _rebirth_immunity == 0.0 and giant.touches_human(human.global_position, HUMAN_RADIUS):
			_respawn()
		else:
			audio.append_array(world.authority.advance_sound(0.0))
			if not audio.is_empty():
				sound_triggers_ready.emit(audio)
		hud.update_human(state, third_person)
	else:
		hud.update_giant(state, giant_third_person)
	var controlled_origin := human.global_position if _role == Role.HUMAN else giant.global_position
	world.origin.update_reference_position(controlled_origin)
	_update_camera(state, delta)
	if _metrics_enabled:
		_metrics_physics_usec += Time.get_ticks_usec() - physics_start


func _process(delta: float) -> void:
	if not _world_ready:
		return
	var giant_observer := _role == Role.GIANT
	var view := camera.get_global_transform_interpolated()
	var view_start := Time.get_ticks_usec() if _metrics_enabled else 0
	var actor_far := 0.0
	if _role == Role.HUMAN:
		var size := get_viewport().get_visible_rect().size
		actor_far = giant.human_actor_far(view, camera.fov, size.x / maxf(size.y, 1.0))
	world.update_view(giant if giant_observer else human, camera, view,
			giant.collision_height_m if giant_observer else 0.0, delta,
			giant.interpolated_visual_height() if giant_observer else 0.0, _metrics_enabled, actor_far)
	var present_start := Time.get_ticks_usec() if _metrics_enabled else 0
	_update_shake(delta)
	if _giant_presentation:
		_giant_presentation.update_view(camera, view, giant, giant.interpolated_visual_height(), world.terrain, world.mobile)
	if _metrics_enabled:
		_metrics_view_usec = present_start - view_start
		_metrics_present_usec = Time.get_ticks_usec() - present_start
		_sample_metrics(delta)
	if _role == Role.NONE:
		return
	var inputs := input.get_state()
	var touch_index := inputs.get_joystick_touch_index()
	hud.show_joystick(inputs.is_joystick_active(), _touch_starts.get(touch_index, Vector2.ZERO), inputs.get_joystick_vector())


func _sample_metrics(delta: float) -> void:
	var now := Time.get_ticks_usec()
	if _metrics_last_frame_usec > 0:
		var frame_usec := now - _metrics_last_frame_usec
		_metrics_peak_frame_usec = maxi(_metrics_peak_frame_usec, frame_usec)
		if frame_usec >= 150000 and _role == Role.GIANT:
			print("[gigant-frames] height=%d frame_ms=%.1f physics_ms=%.1f view_ms=%.1f city_ms=%.1f scroll_ms=%.1f horizon_ms=%.1f surface_flush_ms=%.1f present_ms=%.1f" % [
					int(giant.collision_height_m), frame_usec * 0.001, _metrics_physics_usec * 0.001,
					_metrics_view_usec * 0.001, world.metrics_city_usec * 0.001, world.metrics_scroll_usec * 0.001,
					world.metrics_horizon_usec * 0.001, world.metrics_surface_flush_usec * 0.001, _metrics_present_usec * 0.001])
	_metrics_physics_usec = 0
	_metrics_last_frame_usec = now
	var calls := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)
	var triangles := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
	_metrics_peak = Vector2i(maxi(_metrics_peak.x, calls), maxi(_metrics_peak.y, triangles))
	_metrics_elapsed += delta
	if _metrics_elapsed >= 2.0:
		print("[gigant-sandbox] renderer=%s role=%d height_m=%d fps=%.1f calls=%d tris=%d peak_frame_ms=%.1f city_batch_peak=%d" % [
				RenderingServer.get_current_rendering_method(), _role, int(giant.collision_height_m),
				Engine.get_frames_per_second(), _metrics_peak.x, _metrics_peak.y,
				_metrics_peak_frame_usec / 1000.0, world._city_commit_peak])
		_metrics_elapsed = 0.0
		_metrics_peak = Vector2i.ZERO
		_metrics_peak_frame_usec = 0


func _apply_action(action: StringName) -> void:
	if _role == Role.NONE:
		return
	if action == &"camera":
		# Both identities share the V key; each keeps its own view state.
		if _role == Role.HUMAN:
			third_person = not third_person
		else:
			giant_third_person = not giant_third_person
			camera.set_cull_mask_value(Actor.FIRST_PERSON_HIDDEN_LAYER, giant_third_person)
			_giant_presentation.foreground_camera.set_cull_mask_value(
					Actor.FIRST_PERSON_HIDDEN_LAYER, giant_third_person)
			giant.set_first_person(not giant_third_person)
			_camera_eye_y = NAN
		return
	# ADR-22: 人类观察者同样按相邻档调节巨人身高，L1 的原子切档路径不变。
	match action:
		&"down":
			if simulation.request_tier_step(-1) and _role == Role.GIANT:
				# Only the giant identity re-declares the city view it is about to inhabit.
				world.prepare_tier_view(simulation.get_state()["target_height_m"])
		&"up":
			simulation.request_tier_step(1)
		&"sit":
			if _role == Role.GIANT:
				simulation.request_sit_toggle()


func _on_foot_landed(foot: int, contact: Transform3D, _length_m: float, _width_m: float) -> void:
	_report_contact(foot, contact)


func _on_seated(contact: Transform3D, _length_m: float, _width_m: float) -> void:
	_report_contact(2, contact)


func _report_contact(kind: int, contact: Transform3D) -> void:
	var coord := world.origin.global_from_local(contact.origin)
	simulation.report_contact(kind, coord["chunk_x"], coord["chunk_z"], coord["offset"],
			atan2(contact.basis.z.x, contact.basis.z.z))


func _move_human(direction: Vector3, delta: float) -> void:
	if direction.length_squared() > 0.001:
		human.rotation.y = atan2(direction.x, direction.z)
	human.velocity.x = direction.x * HUMAN_SPEED
	human.velocity.z = direction.z * HUMAN_SPEED
	human.velocity.y = maxf(human.velocity.y - 16.0 * delta, -25.0)
	if direction.length_squared() > 0.001 and delta > 0.0:
		var waist := human.global_position + Vector3.UP * 0.55
		var forward := waist + Vector3(human.velocity.x, 0.0, human.velocity.z) * delta
		var allowed := world.city_renderer.clip_camera_local(waist, forward, 0.30)
		human.velocity.x = (allowed.x - waist.x) / delta
		human.velocity.z = (allowed.z - waist.z) / delta
	human.move_and_slide()
	if human.is_on_floor():
		return
	# Static tiles are streamed. A short hold at the authoritative surface covers
	# the first mount and the spawn frame after a far-away death.
	var ground := world.ground_at(human.global_position, true)
	if human.global_position.y < ground - 0.32:
		human.global_position.y = ground + 0.07
		human.velocity.y = 0.0


func _play_sound_triggers(triggers: Array) -> void:
	# Only the human listener waits for the speed of sound (ISS-11).
	if _role != Role.HUMAN:
		return
	for trigger: Dictionary in triggers:
		world.soundscape.play_trigger(trigger, giant.collision_height_m)


func _start_shake(impact: Dictionary) -> void:
	var seated := int(impact["kind"]) == 2
	var frequency := SHAKE_SEAT_FREQUENCY if seated else SHAKE_FREQUENCY
	var amplitude := 0.0
	if _role == Role.GIANT:
		# The giant feels its own steps in proportion to its size.
		amplitude = float(impact["height_m"]) * (0.005 if seated else 0.0035)
	else:
		# The wave strength already falls off with the distance to the human.
		amplitude = 0.45 * float(impact["shock_strength"])
	if amplitude > 0.0:
		_shakes.append(Vector4(0.0, amplitude, frequency, randf() * TAU))


## The shake moves the projection through h_offset / v_offset, so it never feeds
## back into the interpolated camera transform.
func _update_shake(delta: float) -> void:
	var offset := Vector2.ZERO
	for index in range(_shakes.size() - 1, -1, -1):
		var shake: Vector4 = _shakes[index]
		shake.x += delta
		if shake.x >= SHAKE_DURATION:
			_shakes.remove_at(index)
			continue
		_shakes[index] = shake
		var envelope: float = shake.y * exp(-shake.x * SHAKE_DECAY)
		var angle: float = TAU * shake.z * shake.x + shake.w
		offset += Vector2(sin(angle), 0.6 * sin(angle * 0.8 + 1.3)) * envelope
	camera.h_offset = offset.x
	camera.v_offset = offset.y


func _respawn() -> void:
	world.authority.reset_listener()
	world.soundscape.reset()
	_shakes.clear()
	deaths += 1
	_rebirth_immunity = 0.75
	human.global_position = world.local_point(world.spawn) + Vector3.UP * 0.07
	human.velocity = Vector3.ZERO
	human.reset_physics_interpolation()
	_camera_eye_y = NAN
	hud.show_rebirth()


func _update_camera(state: Dictionary, delta: float) -> void:
	camera.rotation = Vector3(_pitch, _yaw, 0.0)
	var feet := human.global_position if _role == Role.HUMAN else giant.global_position
	var eye := feet
	var pullback := Vector3.ZERO
	if _role == Role.HUMAN:
		human.visible = third_person
		eye.y += HUMAN_HEIGHT - 0.13
		if third_person:
			pullback = camera.global_basis.z * 4.15 + camera.global_basis.x * 0.55 + Vector3.UP * 0.65
		camera.fov = 72.0
	else:
		var height_m := float(state["visual_scale"]) * 50.0
		if giant_third_person:
			var eye_y := float(state["camera_height_m"])
			eye.y += lerpf(eye_y, eye_y * 0.55, giant.sitting_amount)
			pullback = Basis(Vector3.UP, _yaw).z * height_m * 0.88
		else:
			eye = giant.to_global(giant.first_person_eye() * height_m)
		camera.fov = state["camera_fov_degrees"]
	var snap := is_nan(_camera_eye_y)
	if snap:
		_camera_eye_y = eye.y
		_camera_pullback_fraction = 1.0
		_camera_recover_delay = 0.0
	else:
		_camera_eye_y = lerpf(_camera_eye_y, eye.y, 1.0 - exp(-CAMERA_HEIGHT_RESPONSE * delta))
	_camera_eye_y = maxf(_camera_eye_y, feet.y + 0.35)
	eye.y = _camera_eye_y
	camera.global_position = eye + _smooth_camera_pullback(eye, pullback, delta, snap)
	if snap:
		camera.reset_physics_interpolation()


func _smooth_camera_pullback(eye: Vector3, pullback: Vector3, delta: float, snap: bool) -> Vector3:
	var length := pullback.length()
	if is_zero_approx(length):
		_camera_pullback_fraction = 1.0
		_camera_recover_delay = 0.0
		return Vector3.ZERO
	var direction := pullback / length
	var safe_end := world.city_renderer.clip_camera_local(eye, eye + pullback, 0.45)
	var safe_length := clampf((safe_end - eye).dot(direction), 0.0, length)
	if safe_length > 0.0:
		var query := PhysicsRayQueryParameters3D.create(eye, safe_end, GROUND_LAYER, [human.get_rid()])
		var hit := get_world_3d().direct_space_state.intersect_ray(query)
		if not hit.is_empty():
			var contact: Vector3 = hit["position"]
			safe_length = clampf((contact - eye).dot(direction) - 0.24, 0.0, safe_length)
	# Aim slightly inside the clearance so small edge movements can be eased
	# inward. The hard limit takes effect immediately for a new obstruction.
	var occluded := safe_length < length - 0.001
	var target := maxf(0.0, safe_length - CAMERA_OCCLUSION_BUFFER) / length if occluded else 1.0
	var retract := target < _camera_pullback_fraction
	# A momentary loss of the hit at a corner should not begin a rebound.
	var recovery_delta := delta if occluded else maxf(0.0, delta - _camera_recover_delay)
	_camera_recover_delay = CAMERA_RECOVER_DELAY if occluded else maxf(0.0, _camera_recover_delay - delta)
	var blend := 1.0 - exp(-CAMERA_RETRACT_RESPONSE * delta) if retract else 1.0 - exp(-CAMERA_RECOVER_RESPONSE * recovery_delta)
	var fraction := target if snap else lerpf(_camera_pullback_fraction, target, blend)
	_camera_pullback_fraction = minf(fraction, safe_length / length)
	return pullback * _camera_pullback_fraction
