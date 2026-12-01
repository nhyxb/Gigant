extends "res://tests/pocs/poc01/poc01_world.gd"
## PoC-01 可视模式：地形网格 + 刚体方块 + HUD 量化结果上屏（真机肉眼核查用）。
## 渲染仅用 Mobile 基线兼容特性：StandardMaterial3D、DirectionalLight3D、背景色环境，
## 无自定义 Shader、无 Forward+ 专属特性（ADR-12 §5）。
## Common 常量与红线常量继承自 poc01_world.gd，不重复声明。

var _terrain_meshes: Array[MeshInstance3D] = []
var _terrain_material: StandardMaterial3D
var _hud_results: Label
var _hud_title: Label
var _stomp_button: Button
var _run_count := 0


func _setup_visual() -> void:
	_build_environment()
	_build_terrain_meshes()
	_build_body_meshes()
	_build_hud()


func _build_environment() -> void:
	var camera := Camera3D.new()
	add_child(camera)
	camera.position = Vector3(64.0, 78.0, 196.0)
	camera.look_at(Vector3(64.0, -4.0, 64.0), Vector3.UP)
	camera.make_current()

	var light := DirectionalLight3D.new()
	light.rotation_degrees = Vector3(-52.0, -32.0, 0.0)
	light.shadow_enabled = true
	add_child(light)

	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.22, 0.29, 0.38)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.55, 0.6, 0.68)
	env.ambient_light_energy = 1.0
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)


func _build_terrain_meshes() -> void:
	_terrain_material = StandardMaterial3D.new()
	_terrain_material.albedo_color = Color(0.34, 0.5, 0.28)
	for chunk in chunks:
		var mi := MeshInstance3D.new()
		mi.name = "TerrainMesh_%d_%d" % [chunk["cx"], chunk["cz"]]
		mi.material_override = _terrain_material
		add_child(mi)
		_terrain_meshes.append(mi)
	_notify_visual_terrain(false)


func _build_body_meshes() -> void:
	var box := BoxMesh.new()
	box.size = Vector3(BODY_HALF * 2.0, BODY_HALF * 2.0, BODY_HALF * 2.0)
	var inside_mat := StandardMaterial3D.new()
	inside_mat.albedo_color = Color(0.95, 0.55, 0.15)
	var outside_mat := StandardMaterial3D.new()
	outside_mat.albedo_color = Color(0.35, 0.55, 0.8)
	for i in bodies.size():
		var mi := MeshInstance3D.new()
		mi.mesh = box
		mi.material_override = inside_mat if body_is_inside[i] else outside_mat
		bodies[i].add_child(mi)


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

	_hud_title = Common.make_label("PoC-01 跨 4 区块高度场同步形变（可视模式）", Common.FONT_TITLE)
	box.add_child(_hud_title)
	_hud_results = Common.make_label(
			"点击「踩踏」执行一次跨 4 区块的 map_data 同步提交。\n量化结果（提交耗时/物理帧/刚体异常）将显示在此并输出到日志。")
	_hud_results.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	box.add_child(_hud_results)

	var grow := VBoxContainer.new()
	grow.size_flags_vertical = Control.SIZE_EXPAND_FILL
	box.add_child(grow)

	_stomp_button = Common.make_button("踩踏（跨 4 区块形变）")
	box.add_child(_stomp_button)
	var reset_button := Common.make_button("重置地形")
	box.add_child(reset_button)
	var back_button := Common.make_button("返回入口")
	box.add_child(back_button)

	_stomp_button.pressed.connect(_on_stomp_pressed)
	reset_button.pressed.connect(_on_reset_pressed)
	back_button.pressed.connect(_on_back_pressed)
	_stomp_button.grab_focus()


func _unhandled_key_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		match event.physical_keycode:
			KEY_SPACE:
				_on_stomp_pressed()
			KEY_R:
				_on_reset_pressed()
			KEY_ESCAPE, KEY_BACKSPACE:
				_on_back_pressed()


func _on_stomp_pressed() -> void:
	if _stomp_button.disabled:
		return
	_stomp_button.disabled = true
	_hud_results.text = "踩踏执行中……"
	var result: Dictionary = await stomp_once()
	_run_count += 1
	var lines: Array[String] = []
	lines.append("第 %d 次踩踏：%s" % [result["iteration"], "PASS" if result["passed"] else "FAIL"])
	lines.append("单次提交（4 块 map_data）：%s" % Common.fmt_us(result["submit_us"]))
	lines.append("踩踏窗口物理帧（监视器）：%s（红线 < %s）"
			% [Common.fmt_us(result["stomp_monitor_us"]), Common.fmt_us(RED_PHYSICS_US)])
	lines.append("踩踏窗口物理帧间隔（wall）：%s" % Common.fmt_us(result["stomp_wall_us"]))
	lines.append("刚体最大速度：%.2f m/s（红线 < %.0f）" % [result["max_velocity"], RED_MAX_VELOCITY])
	lines.append("最大穿深：%.3f m（红线 < %.2f）" % [result["max_penetration"], RED_PENETRATION])
	lines.append("区外刚体最大位移：%.4f m（红线 < %.2f）"
			% [result["max_outside_move"], RED_OUTSIDE_MOVE])
	if not result["violations"].is_empty():
		lines.append("异常项：" + str(result["violations"]))
	_hud_results.text = "\n".join(lines)
	print("[poc01-visual] " + "\n[poc01-visual] ".join(lines))
	_stomp_button.disabled = false


func _on_reset_pressed() -> void:
	_stomp_button.disabled = true
	await _reset_world()
	_hud_results.text = "地形已重置，刚体已复位。"
	_stomp_button.disabled = false


func _on_back_pressed() -> void:
	get_tree().change_scene_to_file("res://tests/pocs/poc_menu.tscn")


func _notify_visual_terrain(cratered: bool) -> void:
	## 按当前碰撞数据重建地形网格（仅可视模式；重建不计入任何计时）。
	if _terrain_meshes.is_empty():
		return
	for i in chunks.size():
		var chunk: Dictionary = chunks[i]
		var data: PackedFloat32Array = chunk["shape"].map_data
		var cx: int = chunk["cx"]
		var cz: int = chunk["cz"]
		var st := SurfaceTool.new()
		st.begin(Mesh.PRIMITIVE_TRIANGLES)
		for iz in MAP_N - 1:
			for ix in MAP_N - 1:
				var w00 := _vertex_world(cx, cz, ix, iz)
				var w10 := _vertex_world(cx, cz, ix + 1, iz)
				var w01 := _vertex_world(cx, cz, ix, iz + 1)
				var w11 := _vertex_world(cx, cz, ix + 1, iz + 1)
				var h00: float = data[iz * MAP_N + ix]
				var h10: float = data[iz * MAP_N + ix + 1]
				var h01: float = data[(iz + 1) * MAP_N + ix]
				var h11: float = data[(iz + 1) * MAP_N + ix + 1]
				var p00 := Vector3(w00.x, h00, w00.y)
				var p10 := Vector3(w10.x, h10, w10.y)
				var p01 := Vector3(w01.x, h01, w01.y)
				var p11 := Vector3(w11.x, h11, w11.y)
				st.add_vertex(p00)
				st.add_vertex(p01)
				st.add_vertex(p10)
				st.add_vertex(p10)
				st.add_vertex(p01)
				st.add_vertex(p11)
		st.generate_normals()
		_terrain_meshes[i].mesh = st.commit()
	if _hud_results != null and not cratered and _run_count == 0:
		pass  # 初始地形，无需提示
