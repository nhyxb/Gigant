extends "res://tests/pocs/poc03/poc03_world.gd"
## PoC-03 可视模式：相机/灯光/HUD + 按钮驱动的单批移除与重填。
## 肉眼核查项：每次移除 60 后方块阵列相应减少（尾部交换 + 可见计数递减），
## 无整阵列闪烁/重建；量化结果上屏并输出日志。
## 渲染仅用 Mobile 基线兼容特性（无自定义 Shader / 无 Forward+ 专属特性）。

var _hud_results: Label
var _remove_button: Button
var _batch_index := 0


func _setup_visual() -> void:
	var camera := Camera3D.new()
	add_child(camera)
	camera.position = Vector3(0.0, 26.0, 34.0)
	camera.look_at(Vector3(0.0, 0.0, 0.0), Vector3.UP)
	camera.make_current()

	var light := DirectionalLight3D.new()
	light.rotation_degrees = Vector3(-50.0, -30.0, 0.0)
	light.shadow_enabled = true
	add_child(light)

	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.18, 0.22, 0.28)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.5, 0.55, 0.62)
	env.ambient_light_energy = 1.0
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)

	# MultiMesh 本体已由基类挂载（mm_instance），渲染走其默认材质。
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.55, 0.72, 0.45)
	mm_instance.material_override = mat

	var hud := Common.make_hud()
	add_child(hud)
	var panel := PanelContainer.new()
	panel.anchor_left = 0.0
	panel.anchor_right = 1.0
	panel.anchor_top = 0.0
	panel.anchor_bottom = 1.0
	var margin := MarginContainer.new()
	margin.add_theme_constant_override("margin_left", 24)
	margin.add_theme_constant_override("margin_right", 24)
	margin.add_theme_constant_override("margin_top", 16)
	margin.add_theme_constant_override("margin_bottom", 16)
	panel.add_child(margin)
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 12)
	margin.add_child(box)
	hud.add_child(panel)

	box.add_child(Common.make_label("PoC-03 MultiMesh 尾部交换（可视模式）", Common.FONT_TITLE))
	_hud_results = Common.make_label(
			"同屏 %d 实例。点击「移除 60」执行一次尾部交换批量移除，\n"
			% CAPACITY
			+ "观察方块阵列瞬时减少（无整阵列重建闪烁）；量化结果将显示在此并输出到日志。")
	_hud_results.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	box.add_child(_hud_results)

	var grow := VBoxContainer.new()
	grow.size_flags_vertical = Control.SIZE_EXPAND_FILL
	box.add_child(grow)

	_remove_button = Common.make_button("移除 60（单帧尾部交换）")
	box.add_child(_remove_button)
	var refill_button := Common.make_button("重新填充 1200")
	box.add_child(refill_button)
	var back_button := Common.make_button("返回入口")
	box.add_child(back_button)

	_remove_button.pressed.connect(_on_remove_pressed)
	refill_button.pressed.connect(_on_refill_pressed)
	back_button.pressed.connect(_on_back_pressed)
	_remove_button.grab_focus()


func _unhandled_key_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		match event.physical_keycode:
			KEY_SPACE:
				_on_remove_pressed()
			KEY_R:
				_on_refill_pressed()
			KEY_ESCAPE, KEY_BACKSPACE:
				_on_back_pressed()


func _on_remove_pressed() -> void:
	if _remove_button.disabled or pool.get_active_count() < BATCH_SIZE:
		return
	_remove_button.disabled = true
	var result: Dictionary = remove_batch_once(_batch_index)
	_batch_index += 1
	var lines: Array[String] = []
	lines.append("第 %d 批（%s / 全部检查）：%s"
			% [int(result["batch"]), "PASS" if (result["passed"] and result["timing_ok"]) else "FAIL",
					"映射 100% 一致" if result["passed"] else str(result["violations"])])
	lines.append("单批移除耗时（C++）：%s（红线 < %s）"
			% [Common.fmt_us(result["cpp_us"]), Common.fmt_us(RED_BATCH_US)])
	lines.append("单批移除耗时（GDScript wall）：%s" % Common.fmt_us(result["gd_us"]))
	lines.append("RS 写入增量：transform=%d（仅被交换尾部实例）、visible_count=%d、buffer_uploads=%d（恒 0）"
			% [int(result["delta_transform_updates"]), int(result["delta_visible_updates"]),
					int(result["buffer_uploads"])])
	lines.append("当前活跃实例：%d / %d" % [int(result["active"]), CAPACITY])
	if not result["violations"].is_empty():
		lines.append("异常项：" + str(result["violations"]))
	_hud_results.text = "\n".join(lines)
	print("[poc03-visual] " + "\n[poc03-visual] ".join(lines))
	_remove_button.disabled = false


func _on_refill_pressed() -> void:
	fill()
	_hud_results.text = "已重新填充 %d 实例。" % CAPACITY
	print("[poc03-visual] refilled %d instances" % CAPACITY)


func _on_back_pressed() -> void:
	get_tree().change_scene_to_file("res://tests/pocs/poc_menu.tscn")
