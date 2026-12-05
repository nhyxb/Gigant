extends Node3D

const Layout = preload("res://tests/previews/tokyo_city_layout/city_layout.gd")
const Region = preload("res://tests/previews/tokyo_city_layout/city_region.gd")
const Models = preload("res://tests/previews/tokyo_city_layout/kenney_models.gd")

const VIEWS := [
	["九区俯视", Vector2.ZERO, 0.0, 90.0, Region.PERIOD.y],
	["空中斜视", Vector2.ZERO, 0.0, 68.0, Region.PERIOD.y * 0.94],
	["公园与住宅", Vector2(-587, -177.5), -13.0, 53.0, 196.0],
	["东侧铁路", Vector2(637, 256), -12.0, 53.0, 143.0],
	["东西拼接", Vector2(Region.PERIOD.x * 0.5, 16), 0.0, 89.0, 340.0],
	["南北拼接", Vector2(1945, Region.PERIOD.y * 0.5), 0.0, 89.0, 340.0],
	["四角拼接", Region.PERIOD * 0.5, 0.0, 89.0, 340.0],
]
const SHOT_NAMES := ["overview", "aerial", "park", "railway", "east_west", "north_south", "corner"]


var _camera: Camera3D
var _hud: CanvasLayer
var _sun: DirectionalLight3D
var _buttons: Array[Button] = []
var _target := Vector2.ZERO
var _yaw := 0.0
var _pitch := PI / 2.0
var _height := Region.PERIOD.y
var _view := 0
var _districts: Dictionary[Vector2i, Node3D] = {}
var _repeats: Node3D
var _visible_repeats: Dictionary[Vector2i, Node3D] = {}


func _ready() -> void:
	_build_light()
	var world := Node3D.new()
	world.name = "City"
	add_child(world)
	_build_region(world)
	_camera = Camera3D.new()
	_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	_camera.far = 11600.0
	add_child(_camera)
	_camera.make_current()
	_build_controls()
	get_viewport().size_changed.connect(_on_viewport_size_changed)
	_set_view(0)
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--shots="):
			_capture.call_deferred(argument.trim_prefix("--shots="))
			break


func _build_region(world: Node3D) -> void:
	var models := Models.new()
	models.load_kits()
	var counts := PackedInt32Array()
	for y in range(-1, 2):
		for x in range(-1, 2):
			var tile := Vector2i(x, y)
			var district := Node3D.new()
			district.position = Vector3(x * Region.TILE_SIZE.x, 0.0, y * Region.TILE_SIZE.y)
			district.name = "District_%d_%d" % [x + 1, y + 1]
			world.add_child(district)
			_districts[tile] = district
			var count := Layout.new().build(district, tile, models)
			counts.append(count)
			district.set_meta("building_count", count)
	_repeats = Node3D.new()
	_repeats.name = "AdjacentRepeats"
	world.add_child(_repeats)
	print("[tokyo-layout] 9 districts, building counts: %s, repeat period: %s m" % [counts, Region.PERIOD])


func _sync_repeats() -> void:
	# The orthographic screen rectangle projected onto the ground, expanded
	# to cover displaced blocks and roofs at the edge of the viewport.
	var aspect := get_viewport().get_visible_rect().size.aspect()
	var across := Vector2(cos(_yaw), -sin(_yaw)) * (_height * aspect * 0.5)
	var along := Vector2(sin(_yaw), cos(_yaw)) * (_height / (2.0 * sin(_pitch)))
	var bounds := Rect2(_target - across - along, Vector2.ZERO)
	bounds = bounds.expand(_target + across - along)
	bounds = bounds.expand(_target - across + along)
	bounds = bounds.expand(_target + across + along).grow(72.0)
	var first := Vector2i((bounds.position / Region.TILE_SIZE + Vector2(0.5, 0.5)).floor())
	var last := Vector2i((bounds.end / Region.TILE_SIZE + Vector2(0.5, 0.5)).floor())
	for key in _visible_repeats.keys():
		if key.x < first.x or key.x > last.x or key.y < first.y or key.y > last.y:
			_visible_repeats[key].hide()
			_visible_repeats[key].queue_free()
			_visible_repeats.erase(key)
	for y in range(first.y, last.y + 1):
		for x in range(first.x, last.x + 1):
			var key := Vector2i(x, y)
			if _districts.has(key) or _visible_repeats.has(key):
				continue
			var source := _districts[Region.canonical_tile(key)]
			var clone := source.duplicate(0) as Node3D
			clone.name = "Repeat_%d_%d" % [x, y]
			clone.position = Vector3(x * Region.TILE_SIZE.x, 0.0, y * Region.TILE_SIZE.y)
			_repeats.add_child(clone, true)
			_visible_repeats[key] = clone


func _build_light() -> void:
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color("#c4cbc3")
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color("#f5f3ed")
	environment.ambient_light_energy = 0.49
	var world_environment := WorldEnvironment.new()
	world_environment.environment = environment
	add_child(world_environment)
	_sun = DirectionalLight3D.new()
	_sun.rotation_degrees = Vector3(-56.0, -31.0, 0.0)
	_sun.light_color = Color("#fff6e3")
	_sun.light_energy = 0.82
	_sun.shadow_enabled = true
	_sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_2_SPLITS
	_sun.shadow_normal_bias = 0.8
	add_child(_sun)
	get_viewport().msaa_3d = Viewport.MSAA_2X


func _build_controls() -> void:
	_hud = CanvasLayer.new()
	add_child(_hud)
	var margin := MarginContainer.new()
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	margin.mouse_filter = Control.MOUSE_FILTER_IGNORE
	for side in ["top", "right", "bottom", "left"]:
		margin.add_theme_constant_override("margin_" + side, 20)
	_hud.add_child(margin)
	var column := VBoxContainer.new()
	column.mouse_filter = Control.MOUSE_FILTER_IGNORE
	margin.add_child(column)

	var group := VBoxContainer.new()
	group.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	group.mouse_filter = Control.MOUSE_FILTER_IGNORE
	column.add_child(group)
	var header := Label.new()
	header.text = "九区城市预览"
	header.add_theme_font_size_override("font_size", 22)
	header.add_theme_color_override("font_color", Color("#fff9e7"))
	header.add_theme_color_override("font_shadow_color", Color("#293e37"))
	header.add_theme_constant_override("outline_size", 4)
	header.add_theme_color_override("font_outline_color", Color("#293e37"))
	group.add_child(header)
	var buttons := HBoxContainer.new()
	buttons.add_theme_constant_override("separation", 5)
	buttons.mouse_filter = Control.MOUSE_FILTER_IGNORE
	group.add_child(buttons)
	var button_group := ButtonGroup.new()
	for i in VIEWS.size():
		var button := Button.new()
		button.text = "%d  %s" % [i + 1, VIEWS[i][0]]
		button.custom_minimum_size = Vector2(0, 32)
		button.add_theme_font_size_override("font_size", 14)
		button.toggle_mode = true
		button.button_group = button_group
		button.pressed.connect(_set_view.bind(i))
		for state in ["normal", "pressed", "hover"]:
			var style := StyleBoxFlat.new()
			style.bg_color = Color("#355149") if state == "pressed" else Color("#263932ed")
			style.set_corner_radius_all(5)
			style.content_margin_left = 10
			style.content_margin_right = 10
			button.add_theme_stylebox_override(state, style)
		buttons.add_child(button)
		_buttons.append(button)

	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	column.add_child(spacer)
	var help := Label.new()
	help.text = "左拖平移   右拖旋转   滚轮缩放   H 隐藏界面"
	help.add_theme_font_size_override("font_size", 14)
	help.add_theme_color_override("font_color", Color("#fff9e7"))
	help.add_theme_constant_override("outline_size", 4)
	help.add_theme_color_override("font_outline_color", Color("#293e37"))
	column.add_child(help)


func _set_view(index: int) -> void:
	_view = index
	var preset: Array = VIEWS[index]
	_target = preset[1]
	_yaw = deg_to_rad(preset[2])
	_pitch = deg_to_rad(preset[3])
	var aspect := get_viewport().get_visible_rect().size.aspect()
	_height = maxf(preset[4], Region.PERIOD.x / maxf(aspect, 0.7)) if index <= 1 else preset[4]
	_buttons[index].set_pressed_no_signal(true)
	_update_camera()


func _on_viewport_size_changed() -> void:
	_update_camera()


func _update_camera() -> void:
	var forward := Vector3(sin(_yaw), 0.0, cos(_yaw))
	var center := Vector3(_target.x, 0.0, _target.y)
	var eye := center + (forward * cos(_pitch) + Vector3.UP * sin(_pitch)) * maxf(_height * 0.67, 95.0)
	_camera.size = _height
	_camera.look_at_from_position(eye, center, -forward)
	_sun.shadow_enabled = _height < 1050.0
	_sun.directional_shadow_max_distance = minf(1050.0, 140.0 + _height * 1.15)
	_sync_repeats()


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseMotion:
		var scale := _height / get_viewport().get_visible_rect().size.y
		if event.button_mask & MOUSE_BUTTON_MASK_LEFT:
			var pan := Vector2(-event.relative.x, -event.relative.y / sin(_pitch)).rotated(-_yaw)
			_target += pan * scale
			_target.x = wrapf(_target.x, -Region.PERIOD.x * 0.5, Region.PERIOD.x * 0.5)
			_target.y = wrapf(_target.y, -Region.PERIOD.y * 0.5, Region.PERIOD.y * 0.5)
			_update_camera()
		elif event.button_mask & MOUSE_BUTTON_MASK_RIGHT:
			_yaw -= event.relative.x * 0.006
			_pitch = clampf(_pitch + event.relative.y * 0.006, deg_to_rad(23.0), PI / 2.0)
			_update_camera()
	elif event is InputEventMouseButton and event.pressed:
		if event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
			var factor := 0.87 if event.button_index == MOUSE_BUTTON_WHEEL_UP else 1.0 / 0.87
			_height = clampf(_height * factor, 42.0, 3200.0)
			_update_camera()
	elif event is InputEventKey and event.pressed and not event.echo:
		match event.physical_keycode:
			KEY_1, KEY_2, KEY_3, KEY_4, KEY_5, KEY_6, KEY_7:
				_set_view(event.physical_keycode - KEY_1)
			KEY_H:
				_hud.visible = not _hud.visible
			KEY_HOME:
				_set_view(_view)


func _capture(folder: String) -> void:
	var result := DirAccess.make_dir_recursive_absolute(folder)
	if result != OK:
		push_error("Cannot create screenshot folder: %s" % error_string(result))
		get_tree().quit(1)
		return
	_hud.hide()
	var renderer := RenderingServer.get_current_rendering_method()
	for i in VIEWS.size():
		_set_view(i)
		await get_tree().process_frame
		await RenderingServer.frame_post_draw
		var path := folder.path_join("%s_%s.png" % [renderer, SHOT_NAMES[i]])
		var image := get_viewport().get_texture().get_image()
		result = image.save_png(path)
		if result != OK:
			push_error("Cannot save %s: %s" % [path, error_string(result)])
			get_tree().quit(1)
			return
		print("[tokyo-layout] %s (%dx%d)" % [path, image.get_width(), image.get_height()])
	get_tree().quit()
