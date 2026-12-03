extends Node3D

signal sound_triggers_ready(triggers: Array)

const World = preload("res://scripts/world/gigant_sandbox_world.gd")
const Actor = preload("res://scripts/characters/gigant_giant_actor.gd")
const RoundUI = preload("res://scripts/main/gigant_round_ui.gd")
const Loader = preload("res://scripts/characters/gigant_character_loader.gd")

enum Role { NONE, HUMAN, GIANT }

const HUMAN_HEIGHT := 1.8
const HUMAN_RADIUS := 0.27
const HUMAN_SPEED := 3.0
const GROUND_LAYER := 1

@onready var world: World = $World
@onready var giant: Actor = $Giant
@onready var human: CharacterBody3D = $Human
@onready var camera: Camera3D = $Camera
@onready var input: GigantInputNode = $Input
@onready var hud: RoundUI = $HUD

var simulation := GigantGiantSimulation.new()
var model_paths: Array[String] = Loader.CANDIDATES
var deaths := 0
var third_person := false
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


func _ready() -> void:
	_metrics_enabled = OS.is_debug_build() and (
			"--sandbox-metrics" in OS.get_cmdline_user_args() or
			(OS.has_feature("android") and FileAccess.file_exists("user://sandbox_metrics.flag")))
	_capture_mouse = DisplayServer.get_name() != "headless" and not hud.touch_controls
	input.set_process_input(false)
	get_viewport().size_changed.connect(_refresh_input_size)
	hud.role_selected.connect(choose_role)
	hud.action_requested.connect(_queue_action)
	_world_ready = world.setup("--whitebox" in OS.get_cmdline_user_args())
	if not _world_ready:
		return
	for node in [giant, human, camera]:
		world.origin.register_node(node)
	human.global_position = world.local_point(world.spawn)
	world.origin.update_reference_position(human.global_position)
	camera.global_position = human.global_position + Vector3(0.0, 37.0, -54.0)
	camera.rotation = Vector3(_pitch, _yaw, 0.0)
	human.hide()
	giant.hide()
	world.update_view(human.global_position, camera)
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
		hud.update_human(false)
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
	for action in _action_queue:
		_apply_action(action)
	_action_queue.clear()
	var look := input.consume_look_delta()
	_yaw = wrapf(_yaw - look.x, -PI, PI)
	_pitch = clampf(_pitch - look.y, -1.45, 1.45)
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
	giant.present(state, delta)
	var impacts := world.authority.drain_impacts()
	world.present_impacts(impacts)
	world.stream.sync_giant(simulation)
	if _role == Role.HUMAN:
		_rebirth_immunity = maxf(0.0, _rebirth_immunity - delta)
		if _rebirth_immunity == 0.0 and giant.touches_human(human.global_position, HUMAN_RADIUS):
			_respawn()
		else:
			audio.append_array(world.authority.advance_sound(0.0))
			if not audio.is_empty():
				sound_triggers_ready.emit(audio)
		hud.update_human(third_person)
	else:
		hud.update_giant(state)
	var controlled_origin := human.global_position if _role == Role.HUMAN else giant.global_position
	world.origin.update_reference_position(controlled_origin)
	_update_camera(state)


func _process(delta: float) -> void:
	if not _world_ready:
		return
	var giant_observer := _role == Role.GIANT
	world.update_view(giant.global_position if giant_observer else human.global_position, camera,
			giant.collision_height_m if giant_observer else 0.0)
	if _metrics_enabled:
		_sample_metrics(delta)
	if _role == Role.NONE:
		return
	var inputs := input.get_state()
	var touch_index := inputs.get_joystick_touch_index()
	hud.show_joystick(inputs.is_joystick_active(), _touch_starts.get(touch_index, Vector2.ZERO), inputs.get_joystick_vector())


func _sample_metrics(delta: float) -> void:
	var calls := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)
	var triangles := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
	_metrics_peak = Vector2i(maxi(_metrics_peak.x, calls), maxi(_metrics_peak.y, triangles))
	_metrics_elapsed += delta
	if _metrics_elapsed >= 2.0:
		print("[gigant-sandbox] renderer=%s role=%d height_m=%d fps=%.1f calls=%d tris=%d" % [
				RenderingServer.get_current_rendering_method(), _role, int(giant.collision_height_m),
				Engine.get_frames_per_second(), _metrics_peak.x, _metrics_peak.y])
		_metrics_elapsed = 0.0
		_metrics_peak = Vector2i.ZERO


func _apply_action(action: StringName) -> void:
	if _role == Role.HUMAN and action == &"camera":
		third_person = not third_person
	elif _role == Role.GIANT:
		match action:
			&"down":
				if simulation.request_tier_step(-1):
					world.prepare_tier_view(simulation.get_state()["target_height_m"])
			&"up":
				simulation.request_tier_step(1)
			&"sit":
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
	human.move_and_slide()
	if human.is_on_floor():
		return
	# Static tiles are streamed. A short hold at the authoritative surface covers
	# the first mount and the spawn frame after a far-away death.
	var ground := world.ground_at(human.global_position, true)
	if human.global_position.y < ground - 0.32:
		human.global_position.y = ground + 0.07
		human.velocity.y = 0.0


func _respawn() -> void:
	world.authority.reset_listener()
	deaths += 1
	_rebirth_immunity = 0.75
	human.global_position = world.local_point(world.spawn) + Vector3.UP * 0.07
	human.velocity = Vector3.ZERO
	human.reset_physics_interpolation()
	hud.show_rebirth()


func _update_camera(state: Dictionary) -> void:
	camera.rotation = Vector3(_pitch, _yaw, 0.0)
	var pullback := Vector3.ZERO
	var eye: Vector3
	if _role == Role.HUMAN:
		human.visible = third_person
		eye = human.global_position + Vector3.UP * (HUMAN_HEIGHT - 0.13)
		if third_person:
			pullback = camera.global_basis.z * 4.15 + camera.global_basis.x * 0.55 + Vector3.UP * 0.65
		camera.fov = 72.0
	else:
		var height_m := float(state["visual_scale"]) * 50.0
		var eye_y := float(state["camera_height_m"])
		eye = giant.global_position + Vector3.UP * lerpf(eye_y, eye_y * 0.55, giant.sitting_amount)
		pullback = Basis(Vector3.UP, _yaw).z * height_m * 0.88
		camera.fov = state["camera_fov_degrees"]
	var desired := eye + pullback
	if not pullback.is_zero_approx():
		desired = world.city_renderer.clip_camera_local(eye, desired, 0.45)
		var query := PhysicsRayQueryParameters3D.create(eye, desired, GROUND_LAYER, [human.get_rid()])
		var hit := get_world_3d().direct_space_state.intersect_ray(query)
		if not hit.is_empty():
			desired = hit["position"] - pullback.normalized() * 0.24
	camera.global_position = desired
