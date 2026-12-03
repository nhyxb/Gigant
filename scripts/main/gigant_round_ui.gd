extends CanvasLayer

signal role_selected(role: int)
signal action_requested(action: StringName)

var touch_controls := false
var _choice: Control
var _hud: Control
var _readout: Label
var _hint: Label
var _notice: Label
var _action_row: HBoxContainer
var _touch_buttons: Dictionary = {}
var _role_buttons: Array[Button] = []
var _notice_left := 0.0
var _joystick: Control
var _knob: Panel


func _ready() -> void:
	touch_controls = OS.has_feature("mobile") or DisplayServer.is_touchscreen_available()
	if touch_controls:
		get_window().content_scale_size = Vector2i(960, 540)
		get_window().content_scale_mode = Window.CONTENT_SCALE_MODE_CANVAS_ITEMS
		get_window().content_scale_aspect = Window.CONTENT_SCALE_ASPECT_EXPAND
	_choice = Control.new()
	add_child(_choice)
	_choice.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var shade := ColorRect.new()
	shade.color = Color(0.052, 0.09, 0.105, 0.62)
	_choice.add_child(shade)
	shade.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var center := CenterContainer.new()
	_choice.add_child(center)
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var panel := PanelContainer.new()
	panel.add_theme_stylebox_override("panel", _panel_style(Color("142329"), 26, Color("41555a")))
	center.add_child(panel)
	var content := VBoxContainer.new()
	content.add_theme_constant_override("separation", 14)
	panel.add_child(content)
	content.add_child(_label("巨临", 48, Color("ffdf94")))
	content.add_child(_label("选择本局身份", 25))
	var options := HBoxContainer.new()
	options.add_theme_constant_override("separation", 12)
	content.add_child(options)
	_add_choice(options, "人类  ·  1.8 m", "步行逃生｜第一 / 第三人称", 1)
	_add_choice(options, "巨人  ·  50 m 起", "漫步城市｜坐下与逐档变大", 2)
	content.add_child(_label("身份在本局锁定", 16, Color("b4c7c7")))
	if not touch_controls:
		_role_buttons[0].grab_focus()

	_hud = Control.new()
	add_child(_hud)
	_hud.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_hud.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var badge := PanelContainer.new()
	badge.mouse_filter = Control.MOUSE_FILTER_IGNORE
	badge.position = Vector2(18, 16)
	badge.add_theme_stylebox_override("panel", _panel_style(Color(0.04, 0.09, 0.11, 0.85), 12))
	_hud.add_child(badge)
	var readouts := VBoxContainer.new()
	readouts.mouse_filter = Control.MOUSE_FILTER_IGNORE
	badge.add_child(readouts)
	_readout = _label("", 20, Color("ffdf94"))
	readouts.add_child(_readout)
	_hint = _label("", 15, Color("e0edeb"))
	readouts.add_child(_hint)
	_notice = _label("", 24, Color("ffdf94"))
	_notice.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_hud.add_child(_notice)
	_notice.set_anchors_and_offsets_preset(Control.PRESET_CENTER_BOTTOM)
	_notice.offset_left = -230
	_notice.offset_right = 230
	_notice.offset_top = -142
	_notice.offset_bottom = -108
	_action_row = HBoxContainer.new()
	_action_row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(_action_row)
	_action_row.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_RIGHT, Control.PRESET_MODE_KEEP_SIZE, 20)
	_action_row.grow_horizontal = Control.GROW_DIRECTION_BEGIN
	_action_row.grow_vertical = Control.GROW_DIRECTION_BEGIN
	_action_row.add_theme_constant_override("separation", 10)
	_add_action("切换视角", &"camera", 108)
	_add_action("缩小", &"down", 72)
	_add_action("坐下", &"sit", 86)
	_add_action("变大", &"up", 72)

	_joystick = Panel.new()
	_joystick.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_joystick.size = Vector2(88, 88)
	_joystick.add_theme_stylebox_override("panel", _disc(Color(0.03, 0.08, 0.11, 0.58), 44))
	_hud.add_child(_joystick)
	_knob = Panel.new()
	_knob.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_knob.size = Vector2(34, 34)
	_knob.add_theme_stylebox_override("panel", _disc(Color(0.98, 0.87, 0.56, 0.8), 17))
	_joystick.add_child(_knob)
	_joystick.hide()
	_hud.hide()


func _add_choice(parent: Control, heading: String, detail: String, role: int) -> void:
	var button := _button(heading + "\n" + detail, Vector2(234, 86), 18)
	button.name = "HumanChoice" if role == 1 else "GiantChoice"
	parent.add_child(button)
	button.pressed.connect(role_selected.emit.bind(role))
	_role_buttons.append(button)


func _add_action(title: String, action: StringName, width: int) -> void:
	var button := _button(title, Vector2(width, 55), 17)
	button.name = String(action).capitalize() + "Action"
	button.focus_mode = Control.FOCUS_NONE
	button.pressed.connect(action_requested.emit.bind(action))
	_action_row.add_child(button)
	_touch_buttons[action] = button


func _button(title: String, size: Vector2, font_size: int) -> Button:
	var button := Button.new()
	button.text = title
	button.custom_minimum_size = size
	button.add_theme_font_size_override("font_size", font_size)
	button.add_theme_color_override("font_color", Color("eff9f5"))
	button.add_theme_stylebox_override("normal", _panel_style(Color("2a4149"), 9, Color("4b6970")))
	button.add_theme_stylebox_override("hover", _panel_style(Color("3c5960"), 9, Color("ffdf94")))
	button.add_theme_stylebox_override("pressed", _panel_style(Color("233439"), 9, Color("ffdf94")))
	button.add_theme_stylebox_override("disabled", _panel_style(Color("17292e"), 9))
	return button


func _label(title: String, font_size: int, color := Color("eff9f5")) -> Label:
	var label := Label.new()
	label.text = title
	label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	label.add_theme_font_size_override("font_size", font_size)
	label.add_theme_color_override("font_color", color)
	return label


func _panel_style(color: Color, margin: int, border := Color.TRANSPARENT) -> StyleBoxFlat:
	var box := StyleBoxFlat.new()
	box.bg_color = color
	box.set_corner_radius_all(8)
	box.set_border_width_all(1)
	box.border_color = border
	for side in [SIDE_LEFT, SIDE_TOP, SIDE_RIGHT, SIDE_BOTTOM]:
		box.set_content_margin(side, margin)
	return box


func _disc(color: Color, radius: int) -> StyleBoxFlat:
	var style := _panel_style(color, 0, Color(0.92, 0.96, 0.93, 0.38))
	style.set_corner_radius_all(radius)
	return style


func enter_round(role: int) -> void:
	_choice.hide()
	_hud.show()
	_action_row.visible = touch_controls
	_touch_buttons[&"camera"].visible = true
	# ADR-22: 人类观察者也逐档调节巨人身高；坐下 / 起身仍只属于巨人身份。
	_touch_buttons[&"down"].visible = true
	_touch_buttons[&"up"].visible = true
	_touch_buttons[&"sit"].visible = role == 2
	if role == 1:
		_hint.text = "左侧移动 · 右侧拖动 · 右下角调节巨人身高" if touch_controls else "WASD 移动 · V 切换视角 · Q / E 调节巨人身高 · Esc 释放鼠标"
	else:
		_hint.text = "左侧移动 · 右侧拖动" if touch_controls else "WASD 移动 · V 切换视角 · Q / E 切档 · 空格 坐下 / 起身 · Esc 释放鼠标"


func consume_touch_press(point: Vector2) -> bool:
	if _choice.visible:
		for index in _role_buttons.size():
			if _role_buttons[index].get_global_rect().has_point(point):
				role_selected.emit(index + 1)
				return true
	else:
		for action: StringName in _touch_buttons:
			var button: Button = _touch_buttons[action]
			if button.is_visible_in_tree() and button.get_global_rect().has_point(point):
				if not button.disabled:
					action_requested.emit(action)
				return true
	return false


func show_joystick(active: bool, anchor: Vector2, direction: Vector2) -> void:
	_joystick.visible = touch_controls and active
	if _joystick.visible:
		_joystick.position = anchor - _joystick.size * 0.5
		_knob.position = (_joystick.size - _knob.size) * 0.5 + Vector2(direction.x, -direction.y) * 26.0


func update_human(state: Dictionary, third_person: bool) -> void:
	var tier := int(state["tier"])
	var changing := bool(state["attack_locked"])
	_readout.text = "人类  ·  1.8 m  /  %s  ·  巨人 %d m" % [
			"第三人称" if third_person else "第一人称", int(state["height_m"])]
	if changing:
		_readout.text += "  →  %d m" % int(state["target_height_m"])
	_touch_buttons[&"down"].disabled = changing or tier == 0
	_touch_buttons[&"up"].disabled = changing or not bool(state["can_increase_tier"])


func update_giant(state: Dictionary, third_person: bool) -> void:
	var tier := int(state["tier"])
	var changing := bool(state["attack_locked"])
	var walking: bool = state["action"] == GigantGiantSimulation.WALKING
	_readout.text = "巨人  ·  %d m  /  %s" % [int(state["height_m"]), "第三人称" if third_person else "第一人称"]
	if changing:
		_readout.text += "  →  %d m" % int(state["target_height_m"])
	_touch_buttons[&"down"].disabled = changing or tier == 0
	_touch_buttons[&"up"].disabled = changing or not bool(state["can_increase_tier"])
	_touch_buttons[&"sit"].disabled = changing or state["action"] == GigantGiantSimulation.RISING or (
			state["action"] == GigantGiantSimulation.SITTING and float(state["action_progress"]) < 1.0)
	_touch_buttons[&"sit"].text = "坐下" if walking else "起身"


func show_rebirth() -> void:
	_notice.text = "已重生"
	_notice_left = 1.6


func _process(delta: float) -> void:
	if _notice_left > 0.0:
		_notice_left -= delta
		if _notice_left <= 0.0:
			_notice.text = ""
