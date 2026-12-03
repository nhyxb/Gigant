extends Node3D
## 巨人走路停止动作（后脚靠前脚）独立预览舞台（未接入正式玩法）。
## 启动预览：
##   godot --path . res://tests/previews/walk_stop/walk_stop_preview.tscn
## 截图自检（Forward+ / Mobile 均可）：
##   godot --path . --fixed-fps 60 res://tests/previews/walk_stop/walk_stop_preview.tscn -- --shots=<目录>

const Controller = preload("res://tests/previews/walk_stop/walk_stop_controller.gd")
const EnvironmentPreset = preload("res://scripts/world/gigant_environment.gd")

const FIXED_DT := 1.0 / 60.0
const VRM_CANDIDATE := "res://assets/external/characters/giant.vrm"
const GBA_HALF_TRAVEL := {50: 13.97335, 100: 27.77518, 200: 55.66714}
const HEIGHT_TIERS: Array[float] = [50.0, 100.0, 200.0]

const SCENARIOS := [
	{"id": "left_lead", "name": "1 左脚前→右脚靠拢", "pre_roll": 0.72, "stop_phase": 0.0265, "post_hold": 0.65},
	{"id": "right_lead", "name": "2 右脚前→左脚靠拢", "pre_roll": 0.72, "stop_phase": 0.5274, "post_hold": 0.65},
	{"id": "swing_right", "name": "3 迈右步急停→左脚靠拢", "pre_roll": 0.55, "stop_phase": 0.28, "post_hold": 0.65},
	{"id": "swing_left", "name": "4 迈左步急停→右脚靠拢", "pre_roll": 0.55, "stop_phase": 0.78, "post_hold": 0.65},
	{"id": "free", "name": "5 自由走停 [WASD]", "pre_roll": 0.0, "stop_phase": 0.0, "post_hold": 0.0},
]

const CAMERA_PRESETS := [
	{"name": "前侧 3/4", "yaw": 0.72, "pitch": -0.14, "dist_ratio": 1.88, "target_y_ratio": 0.54, "pan_x": 0.22},
	{"name": "正侧面", "yaw": 1.57, "pitch": -0.09, "dist_ratio": 1.84, "target_y_ratio": 0.53, "pan_x": 0.22},
	{"name": "足底特写", "yaw": 1.28, "pitch": -0.14, "dist_ratio": 0.68, "target_y_ratio": 0.12, "pan_x": 0.04},
	{"name": "高角俯视", "yaw": 1.25, "pitch": -0.68, "dist_ratio": 1.92, "target_y_ratio": 0.24, "pan_x": 0.16},
	{"name": "背面 3/4", "yaw": 2.48, "pitch": -0.15, "dist_ratio": 1.88, "target_y_ratio": 0.54, "pan_x": 0.22},
]

const STATE_NAMES := {
	Controller.State.IDLE: "站定待机 (IDLE)",
	Controller.State.WALK: "稳态行走 (WALK)",
	Controller.State.STOP_SWING: "悬空脚落地收尾 (STOP_SWING)",
	Controller.State.STOP_SETTLE: "重心前移·后脚靠前脚 (STOP_SETTLE)",
}

var _ctrl: Controller
var _has_vrm := false
var _use_vrm := true
var _tier_idx := 0
var _use_gba_stride := false
var _scenario_idx := 0
var _playing := true
var _looping := true
var _speed_scale := 1.0
var _show_gizmos := true

# Deterministic timeline for preset scenarios 0..3
var _total_dur := 2.3
var _timeline_t := 0.0
var _stop_trigger_t := 0.72
var _start_phase := 0.0
var _sim_accum := 0.0

# Camera
var _camera: Camera3D
var _orbit_yaw := 0.72
var _orbit_pitch := -0.14
var _orbit_dist_ratio := 1.88
var _orbit_target_y_ratio := 0.54
var _orbit_pan_x := 0.22
var _dragging := false
var _cam_follow_pos := Vector3.ZERO
var _hud_layer: CanvasLayer

# Ground & Gizmos
var _floor_mesh: MeshInstance3D
var _grid_root: Node3D
var _gizmo_root: Node3D
var _front_lock_ring: MeshInstance3D
var _back_start_ring: MeshInstance3D
var _back_target_ring: MeshInstance3D
var _com_dot: MeshInstance3D
var _land_ring: MeshInstance3D
var _land_ring_life := -1.0
var _land_ring_pos := Vector3.ZERO
var _tracked_front_anchor := Vector3.INF
var _max_front_slip := 0.0

# HUD
var _title_label: Label
var _status_label: Label
var _metrics_label: Label
var _slider: HSlider
var _updating_slider := false
var _play_button: Button
var _loop_button: Button
var _speed_button: Button
var _model_button: Button
var _tier_button: Button
var _stride_button: Button
var _gizmo_button: Button
var _scenario_buttons: Array[Button] = []


func _ready() -> void:
	_has_vrm = FileAccess.file_exists(VRM_CANDIDATE)
	_use_vrm = _has_vrm
	_build_environment()
	_build_ground()
	_build_gizmos()
	_build_camera()
	_build_ui()
	_rebuild_giant()
	_select_scenario(0)
	var shot_dir := _arg_value("--shots=")
	if not shot_dir.is_empty():
		_capture_shots.call_deferred(shot_dir)


func _arg_value(prefix: String) -> String:
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with(prefix):
			return arg.substr(prefix.length())
	return ""


func _build_environment() -> void:
	var env := WorldEnvironment.new()
	env.name = "WorldEnvironment"
	add_child(env)
	var sun := DirectionalLight3D.new()
	sun.name = "SunLight"
	add_child(sun)
	EnvironmentPreset.apply_preset(env, sun, null, EnvironmentPreset.is_mobile_active(false))
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 520.0

	var fill := DirectionalLight3D.new()
	fill.name = "FillLight"
	fill.rotation_degrees = Vector3(-22.0, -145.0, 0.0)
	fill.light_color = Color(0.76, 0.84, 0.96)
	fill.light_energy = 0.30
	add_child(fill)


func _build_ground() -> void:
	var body := StaticBody3D.new()
	body.name = "Ground"
	body.collision_layer = 1
	body.collision_mask = 0
	add_child(body)
	var col := CollisionShape3D.new()
	col.shape = WorldBoundaryShape3D.new()
	body.add_child(col)

	_floor_mesh = MeshInstance3D.new()
	var plane := PlaneMesh.new()
	plane.size = Vector2(1400.0, 1400.0)
	_floor_mesh.mesh = plane
	var gmat := StandardMaterial3D.new()
	gmat.albedo_color = Color(0.24, 0.27, 0.31)
	gmat.roughness = 0.94
	_floor_mesh.material_override = gmat
	add_child(_floor_mesh)

	_grid_root = Node3D.new()
	_grid_root.name = "ScaleGrid"
	add_child(_grid_root)
	_rebuild_grid()


func _rebuild_grid() -> void:
	for child in _grid_root.get_children():
		child.queue_free()
	var h := HEIGHT_TIERS[_tier_idx]
	var step := 5.0 * (h / 50.0)
	var half_span := step * 14.0
	var thickness := 0.14 * (h / 50.0)
	var line_mat := StandardMaterial3D.new()
	line_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	line_mat.albedo_color = Color(0.72, 0.76, 0.82, 0.26)
	line_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	var axis_mat := StandardMaterial3D.new()
	axis_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	axis_mat.albedo_color = Color(0.95, 0.76, 0.42, 0.42)
	axis_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA

	for i in range(-14, 15):
		var offset := float(i) * step
		var mat := axis_mat if i == 0 else line_mat
		var lx := MeshInstance3D.new()
		var bx := BoxMesh.new()
		bx.size = Vector3(half_span * 2.0, 0.02, thickness)
		lx.mesh = bx
		lx.position = Vector3(0.0, 0.015, offset)
		lx.material_override = mat
		lx.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		_grid_root.add_child(lx)

		var lz := MeshInstance3D.new()
		var bz := BoxMesh.new()
		bz.size = Vector3(thickness, 0.02, half_span * 2.0)
		lz.mesh = bz
		lz.position = Vector3(offset, 0.015, 0.0)
		lz.material_override = mat
		lz.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		_grid_root.add_child(lz)


func _build_gizmos() -> void:
	_gizmo_root = Node3D.new()
	_gizmo_root.name = "GroundGizmos"
	add_child(_gizmo_root)

	_front_lock_ring = _make_ring(Color(0.24, 0.92, 0.62, 0.88), 3.4, 3.85)
	_back_start_ring = _make_ring(Color(0.55, 0.72, 0.95, 0.55), 2.5, 2.85)
	_back_target_ring = _make_ring(Color(1.0, 0.74, 0.28, 0.88), 3.4, 3.85)
	_land_ring = _make_ring(Color(1.0, 0.88, 0.45, 0.95), 3.6, 4.15)

	_com_dot = MeshInstance3D.new()
	var cyl := CylinderMesh.new()
	cyl.top_radius = 1.2
	cyl.bottom_radius = 1.2
	cyl.height = 0.06
	_com_dot.mesh = cyl
	var cmat := StandardMaterial3D.new()
	cmat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	cmat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	cmat.albedo_color = Color(0.95, 0.35, 0.48, 0.85)
	_com_dot.material_override = cmat
	_com_dot.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_gizmo_root.add_child(_com_dot)


func _make_ring(color: Color, inner_r: float, outer_r: float) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var torus := TorusMesh.new()
	torus.inner_radius = inner_r
	torus.outer_radius = outer_r
	torus.rings = 48
	torus.ring_segments = 6
	mi.mesh = torus
	mi.scale = Vector3(1.0, 0.15, 1.0)
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.albedo_color = color
	mi.material_override = mat
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	mi.visible = false
	_gizmo_root.add_child(mi)
	return mi


func _build_camera() -> void:
	_camera = Camera3D.new()
	_camera.fov = 44.0
	_camera.near = 0.25
	_camera.far = 2400.0
	add_child(_camera)
	_camera.current = true


func _build_ui() -> void:
	_hud_layer = CanvasLayer.new()
	_hud_layer.name = "PreviewHUD"
	add_child(_hud_layer)

	var panel := PanelContainer.new()
	panel.position = Vector2(12, 12)
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.08, 0.10, 0.13, 0.86)
	style.border_color = Color(0.32, 0.78, 0.68, 0.72)
	style.set_border_width_all(1)
	style.set_corner_radius_all(8)
	style.set_content_margin_all(10)
	panel.add_theme_stylebox_override("panel", style)
	_hud_layer.add_child(panel)

	var vbox := VBoxContainer.new()
	vbox.custom_minimum_size = Vector2(360, 0)
	vbox.add_theme_constant_override("separation", 4)
	panel.add_child(vbox)

	_title_label = Label.new()
	_title_label.text = "巨人走路停止动作预览 · 后脚靠前脚（未接入正式玩法）"
	_title_label.add_theme_color_override("font_color", Color("#f6ede0"))
	_title_label.add_theme_font_size_override("font_size", 13)
	vbox.add_child(_title_label)

	_status_label = Label.new()
	_status_label.add_theme_color_override("font_color", Color("#7be3c8"))
	_status_label.add_theme_font_size_override("font_size", 12)
	vbox.add_child(_status_label)

	_metrics_label = Label.new()
	_metrics_label.add_theme_color_override("font_color", Color("#d2dce6"))
	_metrics_label.add_theme_font_size_override("font_size", 12)
	vbox.add_child(_metrics_label)

	_slider = HSlider.new()
	_slider.min_value = 0.0
	_slider.max_value = 1.0
	_slider.step = 0.001
	_slider.value_changed.connect(_on_slider_changed)
	vbox.add_child(_slider)

	var scenario_row1 := HBoxContainer.new()
	scenario_row1.add_theme_constant_override("separation", 4)
	vbox.add_child(scenario_row1)
	var scenario_row2 := HBoxContainer.new()
	scenario_row2.add_theme_constant_override("separation", 4)
	vbox.add_child(scenario_row2)
	for i in SCENARIOS.size():
		var b := Button.new()
		b.text = SCENARIOS[i]["name"]
		b.add_theme_font_size_override("font_size", 12)
		var idx := i
		b.pressed.connect(func() -> void: _select_scenario(idx))
		(scenario_row1 if i < 2 else scenario_row2).add_child(b)
		_scenario_buttons.append(b)

	var play_row := HBoxContainer.new()
	play_row.add_theme_constant_override("separation", 4)
	vbox.add_child(play_row)

	_play_button = Button.new()
	_play_button.text = "暂停 [Space]"
	_play_button.add_theme_font_size_override("font_size", 12)
	_play_button.pressed.connect(toggle_play)
	play_row.add_child(_play_button)

	var replay_btn := Button.new()
	replay_btn.text = "重播 [R]"
	replay_btn.add_theme_font_size_override("font_size", 12)
	replay_btn.pressed.connect(func() -> void: _reset_scenario())
	play_row.add_child(replay_btn)

	_loop_button = Button.new()
	_loop_button.text = "循环:开 [L]"
	_loop_button.add_theme_font_size_override("font_size", 12)
	_loop_button.pressed.connect(toggle_loop)
	play_row.add_child(_loop_button)

	_speed_button = Button.new()
	_speed_button.text = "1.0x [T]"
	_speed_button.add_theme_font_size_override("font_size", 12)
	_speed_button.pressed.connect(cycle_speed)
	play_row.add_child(_speed_button)

	var cfg_row := HBoxContainer.new()
	cfg_row.add_theme_constant_override("separation", 4)
	vbox.add_child(cfg_row)

	_model_button = Button.new()
	_model_button.add_theme_font_size_override("font_size", 12)
	_model_button.pressed.connect(_toggle_model)
	cfg_row.add_child(_model_button)

	_tier_button = Button.new()
	_tier_button.add_theme_font_size_override("font_size", 12)
	_tier_button.pressed.connect(_cycle_tier)
	cfg_row.add_child(_tier_button)

	_stride_button = Button.new()
	_stride_button.add_theme_font_size_override("font_size", 12)
	_stride_button.pressed.connect(_toggle_stride_mode)
	cfg_row.add_child(_stride_button)

	_gizmo_button = Button.new()
	_gizmo_button.add_theme_font_size_override("font_size", 12)
	_gizmo_button.pressed.connect(_toggle_gizmos)
	cfg_row.add_child(_gizmo_button)

	var cam_row := HBoxContainer.new()
	cam_row.add_theme_constant_override("separation", 4)
	vbox.add_child(cam_row)
	for i in CAMERA_PRESETS.size():
		var b := Button.new()
		b.text = "%s [F%d]" % [CAMERA_PRESETS[i]["name"], i + 1]
		b.add_theme_font_size_override("font_size", 12)
		var idx := i
		b.pressed.connect(func() -> void: set_camera_preset(idx))
		cam_row.add_child(b)

	var hint := Label.new()
	hint.text = "绿圈=前脚锁地(0滑步) · 橙圈=后脚目标 · 红点=重心 · 左键拖视角/滚轮缩放/←→逐帧/U隐HUD"
	hint.add_theme_color_override("font_color", Color("#9aa6b2"))
	hint.add_theme_font_size_override("font_size", 11)
	vbox.add_child(hint)
	_refresh_button_labels()


func _rebuild_giant() -> void:
	if _ctrl != null:
		_ctrl.dispose()
	var h := HEIGHT_TIERS[_tier_idx]
	_ctrl = Controller.new(self, _use_vrm, h, true)
	_apply_stride_setting()
	# Enable crisp preview shadow on the single preview rig.
	for mesh: MeshInstance3D in _ctrl.rig.root.find_children("*", "MeshInstance3D", true, false):
		mesh.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	_refresh_button_labels()


func _apply_stride_setting() -> void:
	if _ctrl == null:
		return
	var h := HEIGHT_TIERS[_tier_idx]
	_ctrl.set_height_tier(h)
	if _use_gba_stride:
		_ctrl.stride_m = float(GBA_HALF_TRAVEL[int(h)])
		var size := h / 25.2
		var swing_time := 0.98 + 1.18 * (sqrt(size) - 1.0) / (sqrt(30.0) - 1.0)
		_ctrl.walk_speed_mps = 7.0 * size * 0.98 / swing_time


func _refresh_button_labels() -> void:
	if _model_button != null:
		if _has_vrm:
			_model_button.text = "模型: %s [M]" % ("giant.vrm" if _use_vrm else "白模")
			_model_button.disabled = false
		else:
			_model_button.text = "模型: 白模(无VRM)"
			_model_button.disabled = true
	if _tier_button != null:
		_tier_button.text = "身高: %.0fm [H]" % HEIGHT_TIERS[_tier_idx]
	if _stride_button != null:
		_stride_button.text = "步幅: %s [S]" % ("GBA原步幅" if _use_gba_stride else "Gigant标准")
	if _gizmo_button != null:
		_gizmo_button.text = "地面标线:%s [G]" % ("开" if _show_gizmos else "关")
	if _play_button != null:
		_play_button.text = "暂停 [Space]" if _playing else "播放 [Space]"
	if _loop_button != null:
		_loop_button.text = "循环:%s [L]" % ("开" if _looping else "关")
	if _speed_button != null:
		_speed_button.text = "%sx [T]" % str(_speed_scale)


func _select_scenario(idx: int) -> void:
	_scenario_idx = clampi(idx, 0, SCENARIOS.size() - 1)
	for i in _scenario_buttons.size():
		_scenario_buttons[i].modulate = Color(1.0, 0.88, 0.62) if i == _scenario_idx else Color.WHITE
	_reset_scenario()


func _reset_scenario(autoplay := true) -> void:
	var sc: Dictionary = SCENARIOS[_scenario_idx]
	_timeline_t = 0.0
	_sim_accum = 0.0
	_tracked_front_anchor = Vector3.INF
	_max_front_slip = 0.0
	_land_ring_life = -1.0
	_land_ring.visible = false
	_playing = autoplay

	if sc["id"] == "free":
		_slider.editable = false
		_slider.value = 0.0
		_ctrl.reset_idle(Vector3.ZERO, 0.0)
	else:
		_slider.editable = true
		_stop_trigger_t = float(sc["pre_roll"])
		var target_stop_phase := float(sc["stop_phase"])
		var cycle_rate := _ctrl.walk_speed_mps / maxf(2.0 * _ctrl.stride_m, 0.001)
		_start_phase = fposmod(target_stop_phase - cycle_rate * _stop_trigger_t, 1.0)
		var est_stop := _estimate_stop_duration(_stop_trigger_t, _start_phase)
		_total_dur = _stop_trigger_t + est_stop + float(sc["post_hold"])
		_seek_timeline(0.0)

	_cam_follow_pos = _ctrl.world_pos
	_update_camera()
	_update_gizmos(0.0)
	_update_hud()
	_refresh_button_labels()


func _estimate_stop_duration(pre_roll: float, start_p: float) -> float:
	_ctrl.start_walk(Vector3.ZERO, 0.0, start_p)
	var steps := int(round(pre_roll / FIXED_DT))
	for _i in steps:
		_ctrl.step(FIXED_DT, Vector2(0.0, 1.0), 0.0, false)
	_ctrl.trigger_stop(false)
	var elapsed := 0.0
	while _ctrl.state != Controller.State.IDLE and elapsed < 4.0:
		_ctrl.step(FIXED_DT, Vector2.ZERO, 0.0, false)
		elapsed += FIXED_DT
	return elapsed


func _seek_timeline(target_t: float) -> void:
	if SCENARIOS[_scenario_idx]["id"] == "free":
		return
	_timeline_t = clampf(target_t, 0.0, _total_dur)
	_tracked_front_anchor = Vector3.INF
	_max_front_slip = 0.0
	var start_z := -_ctrl.walk_speed_mps * _stop_trigger_t
	_ctrl.start_walk(Vector3(0.0, 0.0, start_z), 0.0, _start_phase)
	var target_frames := int(round(_timeline_t / FIXED_DT))
	var stop_frame := int(round(_stop_trigger_t / FIXED_DT))
	if target_frames == 0:
		_ctrl.step(0.0, Vector2(0.0, 1.0), 0.0, true)
		return
	for f in target_frames:
		var is_last := (f == target_frames - 1)
		if f < stop_frame:
			_ctrl.step(FIXED_DT, Vector2(0.0, 1.0), 0.0, is_last)
		else:
			if f == stop_frame:
				_ctrl.trigger_stop(is_last)
			_ctrl.step(FIXED_DT, Vector2.ZERO, 0.0, is_last)


func _physics_process(delta: float) -> void:
	var sc: Dictionary = SCENARIOS[_scenario_idx]
	if sc["id"] == "free":
		var move := _read_wasd_world()
		_ctrl.step(delta, move, 2.2, true)
		_track_front_slip_and_ring(delta)
	else:
		if _playing:
			_sim_accum += delta * _speed_scale
			while _sim_accum >= FIXED_DT:
				_sim_accum -= FIXED_DT
				var prev_frame := int(round(_timeline_t / FIXED_DT))
				_timeline_t += FIXED_DT
				var next_frame := int(round(_timeline_t / FIXED_DT))
				var stop_frame := int(round(_stop_trigger_t / FIXED_DT))
				if next_frame > prev_frame:
					if prev_frame < stop_frame:
						_ctrl.step(FIXED_DT, Vector2(0.0, 1.0), 0.0, true)
					else:
						if prev_frame == stop_frame:
							_ctrl.trigger_stop(true)
						_ctrl.step(FIXED_DT, Vector2.ZERO, 0.0, true)
					_track_front_slip_and_ring(FIXED_DT)
				if _timeline_t >= _total_dur:
					if _looping:
						_reset_scenario(true)
						break
					else:
						_playing = false
						_refresh_button_labels()
						break
		else:
			# Refresh pose without triggering walk-to-stop transition while paused.
			_ctrl.refresh_pose()

	_cam_follow_pos = _cam_follow_pos.lerp(_ctrl.world_pos, minf(delta * 8.0, 1.0))
	_update_gizmos(delta)
	_update_camera()
	_update_hud()


func _read_wasd_world() -> Vector2:
	var input_vec := Vector2.ZERO
	if Input.is_key_pressed(KEY_W) or Input.is_key_pressed(KEY_UP):
		input_vec.y -= 1.0
	if Input.is_key_pressed(KEY_S) or Input.is_key_pressed(KEY_DOWN):
		input_vec.y += 1.0
	if Input.is_key_pressed(KEY_A) or Input.is_key_pressed(KEY_LEFT):
		input_vec.x -= 1.0
	if Input.is_key_pressed(KEY_D) or Input.is_key_pressed(KEY_RIGHT):
		input_vec.x += 1.0
	if input_vec.length_squared() < 0.01:
		return Vector2.ZERO
	input_vec = input_vec.normalized()
	# Move relative to camera horizontal direction.
	var cam_fwd := (-_camera.global_basis.z)
	cam_fwd.y = 0.0
	cam_fwd = cam_fwd.normalized() if cam_fwd.length_squared() > 0.001 else Vector3.FORWARD
	var cam_right := Vector3(-cam_fwd.z, 0.0, cam_fwd.x)
	var world_dir := cam_fwd * (-input_vec.y) + cam_right * input_vec.x
	return Vector2(world_dir.x, world_dir.z).normalized()


func _track_front_slip_and_ring(dt: float) -> void:
	var tel := _ctrl.get_telemetry()
	var st := int(tel["state"])
	if st == Controller.State.STOP_SETTLE:
		var lf := int(tel["lead_foot"])
		var front_sole: Vector3 = tel["left_solved_sole"] if lf == 0 else tel["right_solved_sole"]
		if not _tracked_front_anchor.is_finite():
			_tracked_front_anchor = front_sole
		var slip := Vector2(front_sole.x - _tracked_front_anchor.x, front_sole.z - _tracked_front_anchor.z).length()
		_max_front_slip = maxf(_max_front_slip, slip)
	else:
		_tracked_front_anchor = Vector3.INF
	var pulse := int(tel["foot_landed_pulse"])
	if pulse >= 0:
		_land_ring_pos = tel["left_goal"] if pulse == 0 else tel["right_goal"]
		_land_ring_pos.y = 0.03
		_land_ring_life = 0.0
	elif _land_ring_life >= 0.0:
		_land_ring_life += dt


func _update_gizmos(dt: float) -> void:
	_gizmo_root.visible = _show_gizmos
	if not _show_gizmos:
		return
	var tel := _ctrl.get_telemetry()
	var s := float(tel["height_m"]) / 50.0
	var st := int(tel["state"])

	_com_dot.position = Vector3(tel["world_pos"].x, 0.04, tel["world_pos"].z)
	_com_dot.scale = Vector3(s, 1.0, s)

	if st == Controller.State.STOP_SETTLE:
		_front_lock_ring.visible = true
		_front_lock_ring.position = Vector3(tel["lead_world"].x, 0.025, tel["lead_world"].z)
		_front_lock_ring.scale = Vector3(s, 0.15, s)
		_back_start_ring.visible = true
		_back_start_ring.position = Vector3(tel["trail_start_world"].x, 0.02, tel["trail_start_world"].z)
		_back_start_ring.scale = Vector3(s, 0.15, s)
		_back_target_ring.visible = true
		_back_target_ring.position = Vector3(tel["trail_target_world"].x, 0.025, tel["trail_target_world"].z)
		_back_target_ring.scale = Vector3(s, 0.15, s)
	elif st == Controller.State.STOP_SWING:
		_front_lock_ring.visible = true
		_front_lock_ring.position = Vector3(tel["swing_support_world"].x, 0.025, tel["swing_support_world"].z)
		_front_lock_ring.scale = Vector3(s, 0.15, s)
		_back_start_ring.visible = false
		_back_target_ring.visible = false
	else:
		_front_lock_ring.visible = false
		_back_start_ring.visible = false
		_back_target_ring.visible = false

	if _land_ring_life >= 0.0:
		_land_ring_life += dt
		var u := clampf(_land_ring_life / 0.35, 0.0, 1.0)
		_land_ring.visible = u < 1.0
		_land_ring.position = _land_ring_pos
		var rs := s * (1.0 + 1.4 * u)
		_land_ring.scale = Vector3(rs, 0.15, rs)
		(_land_ring.material_override as StandardMaterial3D).albedo_color.a = (1.0 - u) * 0.9
		if u >= 1.0:
			_land_ring_life = -1.0
	else:
		_land_ring.visible = false


func _update_camera() -> void:
	if _camera == null:
		return
	var h := HEIGHT_TIERS[_tier_idx]
	var dist := h * _orbit_dist_ratio
	var offset := Vector3(
		sin(_orbit_yaw) * cos(_orbit_pitch),
		-sin(_orbit_pitch),
		cos(_orbit_yaw) * cos(_orbit_pitch)
	) * dist
	var fwd_flat := Vector3(-offset.x, 0.0, -offset.z).normalized()
	var cam_right := fwd_flat.cross(Vector3.UP).normalized()
	var target := _cam_follow_pos + Vector3(0.0, h * _orbit_target_y_ratio, 0.0) - cam_right * (h * _orbit_pan_x)
	var cam_pos := target + offset
	cam_pos.y = maxf(cam_pos.y, 1.2)
	_camera.look_at_from_position(cam_pos, target, Vector3.UP)


func _update_hud() -> void:
	if _status_label == null:
		return
	var tel := _ctrl.get_telemetry()
	var st := int(tel["state"])
	var lead_str := "左脚前/右脚靠拢" if int(tel["lead_foot"]) == 0 else "右脚前/左脚靠拢"
	var sc: Dictionary = SCENARIOS[_scenario_idx]
	if sc["id"] == "free":
		_status_label.text = "状态：%s  |  %s" % [STATE_NAMES.get(st, ""), lead_str if st == Controller.State.STOP_SETTLE else "WASD移动·松手触发停步"]
	else:
		_status_label.text = "状态：%s  |  %.2fs / %.2fs" % [STATE_NAMES.get(st, ""), _timeline_t, _total_dur]
		_updating_slider = true
		_slider.value = clampf(_timeline_t / maxf(_total_dur, 0.001), 0.0, 1.0)
		_updating_slider = false

	var l_sole: Vector3 = tel["left_solved_sole"]
	var r_sole: Vector3 = tel["right_solved_sole"]
	var heading := Vector3(sin(float(tel["yaw"])), 0.0, cos(float(tel["yaw"])))
	var feet_z_gap := (l_sole - r_sole).dot(heading)
	_metrics_label.text = "前脚滑移 %.4fm | 双脚前后差 %.2fm | 身体前移 %.2fm | 靠拢 %.0f%% | IK可达 L:%s R:%s" % [
		_max_front_slip, feet_z_gap, float(tel["carry_dist"]),
		float(tel["settle_u"]) * 100.0,
		"是" if tel["left_reachable"] else "否",
		"是" if tel["right_reachable"] else "否",
	]


func toggle_play() -> void:
	_playing = not _playing
	_refresh_button_labels()


func toggle_loop() -> void:
	_looping = not _looping
	_refresh_button_labels()


func cycle_speed() -> void:
	var speeds := [0.25, 0.5, 1.0]
	_speed_scale = speeds[(speeds.find(_speed_scale) + 1) % speeds.size()]
	_refresh_button_labels()


func _toggle_model() -> void:
	if not _has_vrm:
		return
	_use_vrm = not _use_vrm
	_rebuild_giant()
	_reset_scenario(_playing)


func _cycle_tier() -> void:
	_tier_idx = (_tier_idx + 1) % HEIGHT_TIERS.size()
	_rebuild_grid()
	_apply_stride_setting()
	_reset_scenario(_playing)


func _toggle_stride_mode() -> void:
	_use_gba_stride = not _use_gba_stride
	_apply_stride_setting()
	_reset_scenario(_playing)


func _toggle_gizmos() -> void:
	_show_gizmos = not _show_gizmos
	_refresh_button_labels()


func set_camera_preset(index: int) -> void:
	var p: Dictionary = CAMERA_PRESETS[clampi(index, 0, CAMERA_PRESETS.size() - 1)]
	_orbit_yaw = float(p["yaw"])
	_orbit_pitch = float(p["pitch"])
	_orbit_dist_ratio = float(p["dist_ratio"])
	_orbit_target_y_ratio = float(p["target_y_ratio"])
	_orbit_pan_x = float(p["pan_x"])
	_update_camera()


func _on_slider_changed(val: float) -> void:
	if _updating_slider or SCENARIOS[_scenario_idx]["id"] == "free":
		return
	_playing = false
	_refresh_button_labels()
	_seek_timeline(val * _total_dur)
	_cam_follow_pos = _ctrl.world_pos


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_LEFT:
			_dragging = mb.pressed
		elif mb.button_index == MOUSE_BUTTON_WHEEL_UP and mb.pressed:
			_orbit_dist_ratio = maxf(0.35, _orbit_dist_ratio - 0.08)
		elif mb.button_index == MOUSE_BUTTON_WHEEL_DOWN and mb.pressed:
			_orbit_dist_ratio = minf(3.2, _orbit_dist_ratio + 0.08)
	elif event is InputEventMouseMotion and _dragging:
		var mm := event as InputEventMouseMotion
		_orbit_yaw -= mm.relative.x * 0.007
		_orbit_pitch = clampf(_orbit_pitch - mm.relative.y * 0.005, -1.25, 0.25)
	elif event is InputEventKey and event.pressed and not event.echo:
		var k := (event as InputEventKey).physical_keycode
		match k:
			KEY_SPACE:
				toggle_play()
			KEY_R:
				_reset_scenario(true)
			KEY_L:
				toggle_loop()
			KEY_T:
				cycle_speed()
			KEY_M:
				_toggle_model()
			KEY_H:
				_cycle_tier()
			KEY_S:
				if SCENARIOS[_scenario_idx]["id"] != "free":
					_toggle_stride_mode()
			KEY_G:
				_toggle_gizmos()
			KEY_U:
				if _hud_layer != null:
					_hud_layer.visible = not _hud_layer.visible
			KEY_1, KEY_2, KEY_3, KEY_4, KEY_5:
				_select_scenario(int(k - KEY_1))
			KEY_LEFT:
				if SCENARIOS[_scenario_idx]["id"] != "free":
					_playing = false
					_refresh_button_labels()
					_seek_timeline(_timeline_t - FIXED_DT)
					_cam_follow_pos = _ctrl.world_pos
			KEY_RIGHT:
				if SCENARIOS[_scenario_idx]["id"] != "free":
					_playing = false
					_refresh_button_labels()
					_seek_timeline(_timeline_t + FIXED_DT)
					_cam_follow_pos = _ctrl.world_pos
			KEY_F1, KEY_F2, KEY_F3, KEY_F4, KEY_F5:
				set_camera_preset(int(k - KEY_F1))


func _capture_shots(out_dir: String) -> void:
	DirAccess.make_dir_recursive_absolute(out_dir)
	var renderer := RenderingServer.get_current_rendering_method()
	var plan := [
		{"name": "00_side_walking", "scenario": 0, "t_frac": 0.25, "cam": 1},
		{"name": "01_side_walk_end", "scenario": 0, "t_frac": 0.34, "cam": 1},
		{"name": "02_side_back_foot_lifting", "scenario": 0, "t_frac": 0.48, "cam": 1},
		{"name": "03_side_back_foot_closing", "scenario": 0, "t_frac": 0.63, "cam": 1},
		{"name": "04_side_settled_together", "scenario": 0, "t_frac": 0.86, "cam": 1},
		{"name": "05_front34_closing", "scenario": 1, "t_frac": 0.56, "cam": 0},
		{"name": "06_foot_closeup_closing", "scenario": 0, "t_frac": 0.54, "cam": 2},
		{"name": "07_swing_stop_mid", "scenario": 2, "t_frac": 0.52, "cam": 0},
	]
	for item: Dictionary in plan:
		_select_scenario(int(item["scenario"]))
		set_camera_preset(int(item["cam"]))
		_playing = false
		_seek_timeline(float(item["t_frac"]) * _total_dur)
		_cam_follow_pos = _ctrl.world_pos
		_update_camera()
		for _f in 3:
			await get_tree().physics_frame
		_update_gizmos(0.0)
		_update_hud()
		await RenderingServer.frame_post_draw
		var path := out_dir.path_join("%s_%s.png" % [renderer, item["name"]])
		get_viewport().get_texture().get_image().save_png(path)
		print("[walk-stop-preview] saved ", path)
	if _has_vrm:
		_use_vrm = false
		_rebuild_giant()
		_select_scenario(0)
		set_camera_preset(0)
		_playing = false
		_seek_timeline(0.54 * _total_dur)
		_cam_follow_pos = _ctrl.world_pos
		_update_camera()
		for _f in 3:
			await get_tree().physics_frame
		_update_gizmos(0.0)
		_update_hud()
		await RenderingServer.frame_post_draw
		var wb_path := out_dir.path_join("%s_08_whitebox_closing.png" % renderer)
		get_viewport().get_texture().get_image().save_png(wb_path)
		print("[walk-stop-preview] saved ", wb_path)
	get_tree().quit(0)
