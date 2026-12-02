extends "res://tests/pocs/poc04/poc04_world.gd"
## PoC-04 可视模式：相机/灯光/HUD + 按钮驱动的踩踏/平移/步进（真机验收操作台）。
## 肉眼核查项（ADR-14 §4）：
##   ② mediump 阶梯伪影：静止 10 s 无顶点闪烁；连续点「相机步进」观察地表连续滑动，
##      不得出现 ~1 m / 0.5 m / 0.125 m 量级的跳变台阶（高度量化平台/接缝错位闪烁）；
##   ⑤ 平移无跳变：点「平移 512 m」当帧画面应纹丝不动（相机与地形同向同量平移）；
##   ③ 绘制预算：「显示/隐藏地形」对照 TIME_PROCESS 帧耗时差即地形绘制成本（< 3.5 ms）。
## 渲染只用 Mobile 基线功能（自定义 VTF shader 为本 PoC 验证对象；无 Forward+ 专属特性）。

var _hud_stats: Label
var _hud_results: Label
var _shift_button: Button
var _toggle_button: Button
var _stamp_button: Button
var _camera: Camera3D
var _stamp_count := 0
var _shifted := false
var _frame_count := 0
var _frame_us_accum := 0
var _process_us_min := 0.0
var _process_us_max := 0.0


func _ready() -> void:
	super()  # 基类 _setup_world + _setup_visual（本类覆写）+ bench_mode 分支


func _setup_visual() -> void:
	_camera = Camera3D.new()
	add_child(_camera)
	# 初始 origin=(0,0)：局部即全局（10, 26, 20)，俯视区块共享角 (0,0) 附近的踩踏区。
	_camera.position = Vector3(10.0, 26.0, 20.0)
	_camera.look_at(Vector3(0.0, 1.0, 0.0), Vector3.UP)
	_camera.make_current()
	# 相机注册进浮动原点管理器：平移时与地形层级节点同向同量移动 → 画面不变（红线 ⑤ 目检原理）。
	origin_mgr.register_node(_camera)

	var light := DirectionalLight3D.new()
	light.rotation_degrees = Vector3(-52.0, -32.0, 0.0)
	light.shadow_enabled = true
	add_child(light)

	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.16, 0.20, 0.27)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.55, 0.58, 0.65)
	env.ambient_light_energy = 1.0
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)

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
	margin.add_theme_constant_override("margin_top", 14)
	margin.add_theme_constant_override("margin_bottom", 14)
	panel.add_child(margin)
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 10)
	margin.add_child(box)
	hud.add_child(panel)

	box.add_child(Common.make_label("PoC-04 自研 Clipmap + VTF 地形（可视模式）", Common.FONT_TITLE))
	_hud_stats = Common.make_label("...")
	_hud_stats.modulate = Color(0.8, 0.85, 0.95)
	box.add_child(_hud_stats)
	_hud_results = Common.make_label(
			"「踩踏」在区块共享角 (0,0) 附近写入 7.2×2.9 m 椭圆陨坑（跨区块边界）；\n"
			+ "「平移 512 m」验证画面零跳变 + 采样按位一致；「相机步进」触发跨瓦片重索引；\n"
			+ "「显示/隐藏地形」对照 TIME_PROCESS 差值 = 地形绘制成本（红线 ③ < 3.5 ms）。")
	_hud_results.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	box.add_child(_hud_results)

	var grow := VBoxContainer.new()
	grow.size_flags_vertical = Control.SIZE_EXPAND_FILL
	box.add_child(grow)

	_stamp_button = Common.make_button("踩踏 CraterStamp（单次渲染层写入）")
	_shift_button = Common.make_button("平移 513 m（512 m 阈值联动）")
	var step_button := Common.make_button("相机步进 +100 m（跨瓦片重索引）")
	_toggle_button = Common.make_button("隐藏地形（绘制预算对照）")
	var reset_button := Common.make_button("重置高度数据（清空陨坑）")
	var back_button := Common.make_button("返回入口")
	box.add_child(_stamp_button)
	box.add_child(_shift_button)
	box.add_child(step_button)
	box.add_child(_toggle_button)
	box.add_child(reset_button)
	box.add_child(back_button)

	_stamp_button.pressed.connect(_on_stamp_pressed)
	_shift_button.pressed.connect(_on_shift_pressed)
	step_button.pressed.connect(_on_step_pressed)
	_toggle_button.pressed.connect(_on_toggle_pressed)
	reset_button.pressed.connect(_on_reset_pressed)
	back_button.pressed.connect(_on_back_pressed)
	_stamp_button.grab_focus()


func _unhandled_key_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		match event.physical_keycode:
			KEY_SPACE:
				_on_stamp_pressed()
			KEY_S:
				_on_shift_pressed()
			KEY_C:
				_on_step_pressed()
			KEY_H:
				_on_toggle_pressed()
			KEY_R:
				_on_reset_pressed()
			KEY_ESCAPE, KEY_BACKSPACE:
				_on_back_pressed()


func _process(delta: float) -> void:
	# 每帧累计，每 30 帧刷新一次统计（FPS + CPU 帧耗时 min/max，红线 ①③ 的观察窗）。
	_frame_count += 1
	_frame_us_accum += int(delta * 1.0e6)
	var proc_us: float = Performance.get_monitor(Performance.TIME_PROCESS) * 1.0e6
	_process_us_min = proc_us if _process_us_min <= 0.0 else minf(_process_us_min, proc_us)
	_process_us_max = maxf(_process_us_max, proc_us)
	if _frame_count % 30 == 0:
		var fps := Engine.get_frames_per_second()
		var stats: Dictionary = terrain.get_stats()
		_hud_stats.text = "FPS %d | 帧间隔 %.2f ms | TIME_PROCESS %.2f/%.2f ms (min/max, 最近 30 帧)\n" \
				% [fps, float(_frame_us_accum) / 30.0 / 1000.0, _process_us_min, _process_us_max] \
				+ "顶点 %d | 三角 %d | draw calls %d | R32F %d B | 陨坑 %d | 重索引 %d" \
				% [int(stats["vertices"]), int(stats["triangles"]), int(stats["draw_calls"]),
						int(stats["vram_bytes"]), int(stats["craters"]), int(stats["regens"])]
		_frame_us_accum = 0
		_process_us_min = 0.0
		_process_us_max = 0.0


func _lines_to_hud(lines: Array) -> void:
	_hud_results.text = "\n".join(lines)
	print("[poc04-visual] " + "\n[poc04-visual] ".join(lines))


func _on_stamp_pressed() -> void:
	if _stamp_button.disabled:
		return
	_stamp_button.disabled = true
	_stamp_count += 1
	var record: Dictionary = stamp_once(_stamp_count)
	var lines: Array[String] = []
	lines.append("踩踏 #%d：%s（红线 ④ < %s）| GDScript wall 交叉核对 %s"
			% [_stamp_count, Common.fmt_us(record["cpp_us"]), Common.fmt_us(RED_STAMP_US),
					Common.fmt_us(record["gd_us"])])
	lines.append("局部写入：触及纹素 %d（5 级 LOD 金字塔）、更新纹理 %d 级；"
			% [int(record["touched"]), int(record["levels_updated"])]
			+ "AABB 外纹素按位不动断言：%s" % ("OK" if record["passed"] else "FAIL: " + str(record["violations"])))
	lines.append("陨坑：7.2 × 2.9 m 椭圆，深 1.5 m，中心在区块共享角附近（跨区块边界）。")
	_lines_to_hud(lines)
	_stamp_button.disabled = false


func _on_shift_pressed() -> void:
	if _shift_button.disabled:
		return
	_shift_button.disabled = true
	var ref_local := Vector3(SHIFT_REF_M, 0.0, 0.0) if not _shifted else Vector3(-SHIFT_REF_M, 0.0, 0.0)
	var snap := _snapshot_state()
	var applied: bool = origin_mgr.update_reference_position(ref_local)
	var violations: Array[String] = []
	if not applied:
		violations.append("未触发平移（距离 <= 512 m 阈值？）")
	var offset := Vector3(-ref_local.x, 0.0, -ref_local.z)
	violations.append_array(_assert_shift_invariance(snap, offset, "visual-shift"))
	_shifted = not _shifted
	var lines: Array[String] = []
	lines.append("平移 ±%d m（超过 512 m 阈值触发，origin_shifted → clipmap 层级节点联动）：%s"
			% [int(SHIFT_REF_M), "OK" if violations.is_empty() else "FAIL: " + str(violations)])
	lines.append("联动耗时 %s（5 节点重定位）| 平移零重索引（瓦片全局锚定）| "
			% Common.fmt_us(_last_shift_report["elapsed_usec"])
			+ "画面应纹丝不动（红线 ⑤ 目检）——采样/纹素/常量按位一致已断言。")
	lines.append("（再次点击平移回去；相机步进/踩踏后本按钮仍可用。）")
	_lines_to_hud(lines)
	_shift_button.disabled = false


func _on_step_pressed() -> void:
	var r := _set_camera_global(cam_gx + 100.0, cam_gz)
	_camera.position = Vector3(cam_gx - float(origin_mgr.get_origin_chunk_x()) * 64.0
			- origin_mgr.get_origin_offset().x, 26.0,
			cam_gz - float(origin_mgr.get_origin_chunk_z()) * 64.0 - origin_mgr.get_origin_offset().z)
	_camera.look_at(Vector3(_camera.position.x - 10.0, 1.0, _camera.position.z - 20.0), Vector3.UP)
	var lines: Array[String] = []
	if bool(r["recentred"]):
		lines.append("相机步进 +100 m：跨 64 m 网格 → 重居中 + 5 级瓦片全量重索引 %s（信息项，无线；"
				% Common.fmt_us(r["regen_usec"])
				+ "正式阶段以 toroidal 增量优化，PoC 不做）。")
	else:
		lines.append("相机步进 +100 m：未跨 64 m 网格（中心 C 未变，无重索引）。")
	lines.append("目检 ②：地表应连续滑动——不得出现 ~1 m / 0.5 m / 0.125 m 的跳变台阶或顶点闪烁。")
	_lines_to_hud(lines)


func _on_toggle_pressed() -> void:
	terrain.visible = not terrain.visible
	_toggle_button.text = "显示地形（绘制预算对照）" if terrain.visible else "隐藏地形（绘制预算对照）"
	var lines: Array[String] = []
	lines.append("地形 %s：对照上方 TIME_PROCESS 的 min/max 变化（30 帧窗口）即地形绘制成本；"
			% ("已显示" if terrain.visible else "已隐藏")
			+ "红线 ③ < 3.5 ms（Android 真机 Mobile 渲染器为准）。")
	_lines_to_hud(lines)


func _on_reset_pressed() -> void:
	var r: Dictionary = terrain.reset_heights()
	_lines_to_hud(["高度数据已重置（陨坑清空，5 级瓦片重生成 %s）。"
			% Common.fmt_us(r["elapsed_usec"])])


func _on_back_pressed() -> void:
	get_tree().change_scene_to_file("res://tests/pocs/poc_menu.tscn")
