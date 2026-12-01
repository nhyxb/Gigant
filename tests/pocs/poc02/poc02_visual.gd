extends "res://tests/pocs/poc02/poc02_world.gd"
## PoC-02 可视模式：相机/灯光/网格 + HUD 量化结果 + 对照组（无插值重置的平移）。
## 肉眼核查项（ADR-12 §3）：ADR-01 平移后画面与骨骼无抖动/拉伸/闪跳；
## 对照组则应能观察到一帧拖影/闪跳——以此对比证明 reset_physics_interpolation() 的作用。
## 渲染仅用 Mobile 基线兼容特性（无自定义 Shader / 无 Forward+ 专属特性）。

var _hud_results: Label
var _shift_button: Button
var _control_button: Button
var _camera: Camera3D


func _setup_visual() -> void:
	_build_environment()
	_build_meshes()
	_build_hud()
	# 相机注册为受管节点：ADR-01 平移路径下相机随世界一起平移，画面保持稳定。
	_camera.name = "PoC02Camera"
	managed_extra.append(_camera)
	assert(manager.register_node(_camera))


func _build_environment() -> void:
	_camera = Camera3D.new()
	_camera.position = Vector3(0.0, 11.0, 21.0)
	_camera.fov = 60.0
	add_child(_camera)
	_camera.make_current()

	var light := DirectionalLight3D.new()
	light.rotation_degrees = Vector3(-48.0, -28.0, 0.0)
	light.shadow_enabled = true
	add_child(light)

	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.2, 0.24, 0.3)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.5, 0.55, 0.62)
	env.ambient_light_energy = 1.0
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)


func _build_meshes() -> void:
	var floor_mesh := MeshInstance3D.new()
	var floor_box := BoxMesh.new()
	floor_box.size = Vector3(24.0, 1.0, 24.0)
	floor_mesh.mesh = floor_box
	var floor_mat := StandardMaterial3D.new()
	floor_mat.albedo_color = Color(0.32, 0.34, 0.38)
	floor_mesh.material_override = floor_mat
	floor_mesh.position = Vector3(0.0, -0.5, 0.0)
	floor_body.add_child(floor_mesh)

	var box := BoxMesh.new()
	box.size = Vector3(0.5, 0.5, 0.5)
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.4, 0.62, 0.85)
	for b in bodies:
		var mi := MeshInstance3D.new()
		mi.mesh = box
		mi.material_override = mat
		b.add_child(mi)

	# 骨骼可视：每骨 BoneAttachment3D 挂方块，跟随骨骼姿态实时摆动。
	var bone_box := BoxMesh.new()
	bone_box.size = Vector3(0.34, 0.34, 0.34)
	var bone_mat := StandardMaterial3D.new()
	bone_mat.albedo_color = Color(0.95, 0.6, 0.18)
	for i in N_BONES:
		var att := BoneAttachment3D.new()
		att.bone_name = "Bone%d" % i
		skeleton.add_child(att)
		var mi := MeshInstance3D.new()
		mi.mesh = bone_box
		mi.material_override = bone_mat
		att.add_child(mi)


func _build_hud() -> void:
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

	box.add_child(Common.make_label("PoC-02 浮动原点 1000m 瞬时平移（可视模式）", Common.FONT_TITLE))
	_hud_results = Common.make_label(
			"「平移」执行 ADR-01 路径：GigantFloatingOrigin 平移全部受管节点并调用\n"
			+ "reset_physics_interpolation()，画面应保持完全稳定。\n"
			+ "「对照组」手动平移但不重置插值：应能观察到一帧拖影/闪跳（相机不动）。")
	_hud_results.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	box.add_child(_hud_results)

	var grow := VBoxContainer.new()
	grow.size_flags_vertical = Control.SIZE_EXPAND_FILL
	box.add_child(grow)

	_shift_button = Common.make_button("平移 1000m（带插值重置，ADR-01）")
	box.add_child(_shift_button)
	_control_button = Common.make_button("对照组：平移无重置（观察拖影）")
	box.add_child(_control_button)
	var back_button := Common.make_button("返回入口")
	box.add_child(back_button)

	_shift_button.pressed.connect(_on_shift_pressed)
	_control_button.pressed.connect(_on_control_pressed)
	back_button.pressed.connect(_on_back_pressed)
	_shift_button.grab_focus()


func _unhandled_key_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		match event.physical_keycode:
			KEY_SPACE:
				_on_shift_pressed()
			KEY_C:
				_on_control_pressed()
			KEY_ESCAPE, KEY_BACKSPACE:
				_on_back_pressed()


func _on_shift_pressed() -> void:
	if _shift_button.disabled:
		return
	_shift_button.disabled = true
	_control_button.disabled = true
	var result: Dictionary = await shift_once(SHIFT_DISTANCE)
	var lines: Array[String] = []
	lines.append("上次平移 (-1000, 0, 0)：%s" % ("PASS" if result["passed"] else "FAIL"))
	lines.append("速度瞬变：dv=%.4f m/s dw=%.4f rad/s（红线 ≤ %.2f）"
			% [result["max_dv"], result["max_dw"], RED_DELTA_V])
	lines.append("平移后 30 帧最大速度：%.3f m/s（红线 ≤ %.1f）" % [result["max_post_v"], RED_POST_V])
	lines.append("受管节点同步偏移误差：%.5f m（容差 ≤ %.4f）" % [result["max_pos_err"], RED_POS_TOL])
	lines.append("插值重置调用：%d / %d 节点" % [result["reset_calls"], result["managed"]])
	if not result["violations"].is_empty():
		lines.append("异常项：" + str(result["violations"]))
	_hud_results.text = "\n".join(lines)
	print("[poc02-visual] " + "\n[poc02-visual] ".join(lines))
	_shift_button.disabled = false
	_control_button.disabled = false


func _on_control_pressed() -> void:
	if _control_button.disabled:
		return
	_shift_button.disabled = true
	_control_button.disabled = true
	_hud_results.text = "对照组执行中：观察方块与骨骼是否出现一帧拖影/闪跳（此为未重置插值的表现）……"
	manual_shift_no_reset(SHIFT_DISTANCE)
	await get_tree().create_timer(1.2).timeout
	manual_shift_no_reset(-SHIFT_DISTANCE)
	_hud_results.text = "对照组完成（已复原）。若刚才出现一帧拖影/闪跳，即为缺 reset_physics_interpolation()\n" \
			+ "的表现；对比「平移 1000m（带插值重置）」应完全无此现象。"
	print("[poc02-visual] control group done (shift without interpolation reset)")
	_shift_button.disabled = false
	_control_button.disabled = false


func _on_back_pressed() -> void:
	get_tree().change_scene_to_file("res://tests/pocs/poc_menu.tscn")
