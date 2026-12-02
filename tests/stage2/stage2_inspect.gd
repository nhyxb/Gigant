extends Node3D
## 阶段 2 第三步巡检场景（ADR-17 §5；不污染正式 Main 场景与 project.godot）。
##
## 功能：
##   * 接入双端 QualityProfile（Linux Forward+ / Android Mobile）、Toroidal 2.5D Clipmap 地形、
##     L1 五层城市生成、GigantStreamScheduler、GigantCityRenderer 分组 MultiMesh 与浮动原点；
##   * 通过 GigantInputNode 驱动跨端自由飞行（WASD + 鼠标右键拖拽 / M 捕获鼠标 / Q,E 升降 /
##     Shift 加速；Android 触屏左摇杆 + 右拖拽 + 屏幕按钮），支持 1-4 预设巡检视角；
##   * 实时屏幕 HUD 与 logcat/stdout 打印 DrawCall、可见三角面、活跃实例数与 RSS 内存，
##     对照 PC (<600 DrawCall / <1.5M 面) 与 Android (<180 DrawCall / <450K 面) 红线；
##   * 支持命令行参数（置于 `--` 后）：--profile=android|linux、--whitebox、--capture=<目录>。

const BuildingCatalog = preload("res://scripts/world/gigant_building_catalog.gd")
const EnvironmentPreset = preload("res://scripts/world/gigant_environment.gd")

const WORLD_SEED := 20261204
const CHUNK_M := 64.0
const RING_S0 := 1
const RING_S1 := 2
const TERRAIN_SHADER_PATH := "res://assets/shaders/gigant_terrain_clipmap.gdshader"
const PROFILE_LINUX_PATH := "res://data/profiles/gigant_profile_linux.json"
const PROFILE_ANDROID_PATH := "res://data/profiles/gigant_profile_android.json"

const PC_DRAWCALL_REDLINE := 600
const PC_TRIS_REDLINE := 1500000
const ANDROID_DRAWCALL_REDLINE := 180
const ANDROID_TRIS_REDLINE := 450000

var _height: GigantTerrainHeight
var _city_gen: GigantCityGenerator
var _profile: GigantQualityProfile
var _terrain: GigantTerrain
var _sched: GigantStreamScheduler
var _origin: GigantFloatingOrigin
var _city_renderer: GigantCityRenderer
var _input_node: GigantInputNode

var _world_env: WorldEnvironment
var _sun: DirectionalLight3D
var _cam: Camera3D
var _hud_label: Label
var _touch_bar: HBoxContainer

var _is_mobile_profile := false
var _force_whitebox := false
var _capture_dir := ""
var _catalog_report := {}
var _env_report := {}

var _yaw := 0.0
var _pitch := -0.35
var _fly_speed := 85.0
var _vertical_btn := 0.0
var _fast_btn := false

var _viewpoints: Array = []
var _current_vp := 0
var _frame_count := 0
var _capture_state := 0 # 0=等待流式收敛, 1=逐视角拍图
var _capture_vp_idx := 0
var _capture_wait_frames := 0
var _surface_dirty_flush := false
var _surface_chunks_registered := {} # Vector2i -> true

var _anchor_wx := 0.0
var _anchor_wz := 0.0
var _city_radius := 1500.0


func _ready() -> void:
	_parse_args()
	_setup_world()
	_setup_hud()
	_discover_viewpoints()
	_jump_to_viewpoint(0)
	_print_metrics_log("init")


func _parse_args() -> void:
	_is_mobile_profile = EnvironmentPreset.is_mobile_active(false)
	for arg in OS.get_cmdline_user_args():
		if arg == "--profile=android":
			_is_mobile_profile = true
		elif arg == "--profile=linux":
			_is_mobile_profile = false
		elif arg == "--whitebox":
			_force_whitebox = true
		elif arg.begins_with("--capture="):
			_capture_dir = arg.substr("--capture=".length())


func _setup_world() -> void:
	var profile_path := PROFILE_ANDROID_PATH if _is_mobile_profile else PROFILE_LINUX_PATH
	_profile = GigantQualityProfile.new()
	var ok_prof := _profile.load_from_file(profile_path)
	if not ok_prof:
		push_error("[stage2-inspect] failed to load profile %s: %s" % [profile_path, _profile.get_last_errors()])
		return

	_height = GigantTerrainHeight.new()
	_height.world_seed = WORLD_SEED

	_city_gen = GigantCityGenerator.new()
	_city_gen.setup(WORLD_SEED, _height)

	var city := _city_gen.find_city_near(0, 0, 3)
	if bool(city.get("exists", false)):
		_anchor_wx = float(city["anchor_wx"])
		_anchor_wz = float(city["anchor_wz"])
		_city_radius = float(city["radius_m"])

	# 环境与太阳光（先按 Mobile 基线兼容设置，再按 Profile 配 Forward+ 体积雾/阴影）
	_world_env = WorldEnvironment.new()
	_world_env.name = "WorldEnvironment"
	add_child(_world_env)

	_sun = DirectionalLight3D.new()
	_sun.name = "SunLight"
	add_child(_sun)

	_env_report = EnvironmentPreset.apply_preset(_world_env, _sun, _profile, _is_mobile_profile)

	# 相机与浮动原点
	_origin = GigantFloatingOrigin.new()
	_origin.name = "FloatingOrigin"
	_origin.shift_threshold = 512.0
	add_child(_origin)

	_cam = Camera3D.new()
	_cam.name = "InspectCamera"
	_cam.near = 0.5
	_cam.far = 14000.0
	_cam.fov = 65.0
	_cam.current = true
	add_child(_cam)
	_origin.register_node(_cam)
	_origin.origin_shifted.connect(_on_origin_shifted)

	# 正式 Toroidal Clipmap 地形 + u_layer3_control 路网/城市/浅滩接入
	var shader := ResourceLoader.load(TERRAIN_SHADER_PATH) as Shader
	_terrain = GigantTerrain.new()
	_terrain.name = "FormalTerrain"
	add_child(_terrain)
	var terrain_levels := 6 if _is_mobile_profile else 8
	_terrain.setup(WORLD_SEED, shader, _height, terrain_levels, 0, 0, Vector3.ZERO)
	_terrain.enable_surface_control(true)

	# 分组 MultiMesh 城市渲染器
	_city_renderer = GigantCityRenderer.new()
	_city_renderer.name = "CityRenderer"
	add_child(_city_renderer)
	_city_renderer.set_height_authority(_height)
	if _is_mobile_profile:
		_city_renderer.configure_lod_distances(45.0, 95.0, 320.0, false)
	else:
		_city_renderer.configure_lod_distances(48.0, 140.0, 360.0, false)

	_catalog_report = BuildingCatalog.load_and_register(
			_city_renderer,
			"res://assets/external/LowPolyJapaneseTownBuildings",
			_force_whitebox,
			_is_mobile_profile)

	# 四套加载半径调度器
	_sched = GigantStreamScheduler.new()
	_sched.name = "StreamScheduler"
	add_child(_sched)
	_sched.setup(_profile, _height)
	_sched.set_city_generator(_city_gen)
	_sched.set_max_commits_per_frame(24)
	_sched.set_max_city_commits_per_frame(512)
	_sched.city_chunk_activated.connect(_on_city_chunk_activated)
	_sched.city_chunk_deactivated.connect(_on_city_chunk_deactivated)

	# 统一输入抽象（WASD/方向键 + 鼠标 + 触屏虚拟摇杆/视角拖拽）
	_input_node = GigantInputNode.new()
	_input_node.name = "InputNode"
	add_child(_input_node)

	print("[stage2-inspect] setup complete: renderer=%s profile=%s asset_mode=%s archetypes=%s env=%s" % [
		String(RenderingServer.get_current_rendering_method()),
		_profile.get_platform(),
		_catalog_report.get("mode", "unknown"),
		_catalog_report.get("archetype_count", 0),
		_env_report.get("preset", "unknown"),
	])


func _setup_hud() -> void:
	var canvas := CanvasLayer.new()
	canvas.name = "InspectHUD"
	add_child(canvas)

	var bg := PanelContainer.new()
	bg.position = Vector2(14, 14)
	bg.custom_minimum_size = Vector2(560, 0)
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.05, 0.07, 0.10, 0.72)
	style.corner_radius_top_left = 8
	style.corner_radius_top_right = 8
	style.corner_radius_bottom_left = 8
	style.corner_radius_bottom_right = 8
	style.content_margin_left = 12
	style.content_margin_right = 12
	style.content_margin_top = 8
	style.content_margin_bottom = 8
	bg.add_theme_stylebox_override("panel", style)
	canvas.add_child(bg)

	_hud_label = Label.new()
	_hud_label.add_theme_font_size_override("font_size", 16)
	_hud_label.add_theme_color_override("font_color", Color(0.92, 0.96, 1.0))
	bg.add_child(_hud_label)

	# 底部快捷巡检视角 & 触屏升降按钮（桌面/Android 共用，不遮挡左摇杆与右视角）
	_touch_bar = HBoxContainer.new()
	_touch_bar.anchor_left = 0.5
	_touch_bar.anchor_right = 0.5
	_touch_bar.anchor_top = 1.0
	_touch_bar.anchor_bottom = 1.0
	_touch_bar.offset_left = -360
	_touch_bar.offset_right = 360
	_touch_bar.offset_top = -68
	_touch_bar.offset_bottom = -12
	_touch_bar.alignment = BoxContainer.ALIGNMENT_CENTER
	_touch_bar.add_theme_constant_override("separation", 8)
	canvas.add_child(_touch_bar)

	var vp_names := ["1:街景近距", "2:斜坡基座", "3:高空全景", "4:河谷桥梁"]
	for i in range(4):
		var btn := Button.new()
		btn.text = vp_names[i]
		btn.custom_minimum_size = Vector2(110, 48)
		btn.pressed.connect(_jump_to_viewpoint.bind(i))
		_touch_bar.add_child(btn)

	var btn_up := Button.new()
	btn_up.text = "上升"
	btn_up.custom_minimum_size = Vector2(76, 48)
	btn_up.button_down.connect(func(): _vertical_btn = 1.0)
	btn_up.button_up.connect(func(): _vertical_btn = 0.0)
	_touch_bar.add_child(btn_up)

	var btn_down := Button.new()
	btn_down.text = "下降"
	btn_down.custom_minimum_size = Vector2(76, 48)
	btn_down.button_down.connect(func(): _vertical_btn = -1.0)
	btn_down.button_up.connect(func(): _vertical_btn = 0.0)
	_touch_bar.add_child(btn_down)

	var btn_fast := Button.new()
	btn_fast.text = "加速"
	btn_fast.toggle_mode = true
	btn_fast.custom_minimum_size = Vector2(76, 48)
	btn_fast.toggled.connect(func(on: bool): _fast_btn = on)
	_touch_bar.add_child(btn_fast)


func _discover_viewpoints() -> void:
	var acx := int(floor(_anchor_wx / CHUNK_M))
	var acz := int(floor(_anchor_wz / CHUNK_M))

	# 1) 街景近距：寻找商业/住宅带（0.25R..0.55R）内最平坦的含楼区块并站在路口中心沿街俯瞰
	var abx := int(floor(_anchor_wx / 128.0))
	var abz := int(floor(_anchor_wz / 128.0))
	var street_wx := float((abx + 3) * 128)
	var street_wz := float((abz + 1) * 128)
	var best_flat_score := INF
	for dz in range(-12, 13, 2):
		for dx in range(-12, 13, 2):
			var dist := Vector2(float(dx) * 64.0, float(dz) * 64.0).length()
			if dist < _city_radius * 0.22 or dist > _city_radius * 0.55:
				continue
			var p := _city_gen.generate_chunk(acx + dx, acz + dz)
			var blds: Array = p["buildings"]
			if blds.size() < 2:
				continue
			var b0: Dictionary = blds[0]
			var bx_i := int(b0["block_x"])
			var bz_i := int(b0["block_z"])
			var ix_wx := float(bx_i * 128)
			var ix_wz := float(bz_i * 128)
			var hc := _height.sample_world_base(ix_wx, ix_wz)
			var h1 := _height.sample_world_base(ix_wx + 48.0, ix_wz)
			var h2 := _height.sample_world_base(ix_wx, ix_wz + 48.0)
			var flat := absf(h1 - hc) + absf(h2 - hc)
			if flat < best_flat_score:
				best_flat_score = flat
				street_wx = ix_wx
				street_wz = ix_wz
	var h_street := _height.sample_world_base(street_wx, street_wz)

	# 2) 缓坡/台地基座：在城市外缘丘陵带寻坡差最大的含楼区块
	var slope_wx := _anchor_wx + _city_radius * 0.45
	var slope_wz := _anchor_wz
	var best_slope_diff := -1.0
	var scan_r := int(ceil(_city_radius / CHUNK_M))
	for dz in range(-scan_r, scan_r + 1, 2):
		for dx in range(-scan_r, scan_r + 1, 2):
			var p := _city_gen.generate_chunk(acx + dx, acz + dz)
			var blds: Array = p["buildings"]
			if blds.is_empty():
				continue
			var b: Dictionary = blds[0]
			var bx := float(b["pos_wx"])
			var bz := float(b["pos_wz"])
			var h0 := _height.sample_world_base(bx - 12.0, bz - 12.0)
			var h1 := _height.sample_world_base(bx + 12.0, bz + 12.0)
			var diff := absf(h1 - h0)
			if diff > best_slope_diff:
				best_slope_diff = diff
				slope_wx = float(int(b["block_x"]) * 128)
				slope_wz = float(int(b["block_z"]) * 128)
	var h_slope := _height.sample_world_base(slope_wx, slope_wz)

	# 3) 高空分区全景：展示五类分区、路网与远景天际线
	var overview_wx := _anchor_wx - 220.0
	var overview_wz := _anchor_wz + 380.0
	var h_over := _height.sample_world_base(overview_wx, overview_wz)

	# 4) 浅滩河谷 / 跨河桥梁与远景山脊：收集城周走廊按 64 m 步进搜索真实跨河桥梁锚点
	var corridors_seen := {}
	for dz in range(-48, 49, 8):
		for dx in range(-48, 49, 8):
			var p := _city_gen.generate_chunk(acx + dx, acz + dz)
			for c in p.get("corridors", []):
				corridors_seen[int(c["id"])] = c

	var river_wx := _anchor_wx + 900.0
	var river_wz := _anchor_wz + 900.0
	var found_bridge := false
	var best_bridge_d2 := INF
	for cid in corridors_seen:
		var c: Dictionary = corridors_seen[cid]
		var cax := int(c["ax"])
		var caz := int(c["az"])
		var cbx := int(c["bx"])
		var cbz := int(c["bz"])
		var ccx := int(c["corner_x"])
		var n1 := absi(cbx - cax) / 64
		var dirx := 1 if cbx >= cax else -1
		for i in range(1, n1):
			var px := cax + dirx * 64 * i
			if _height.sample_world_river(float(px), float(caz)) <= -2.0:
				var d2 := Vector2(float(px) - _anchor_wx, float(caz) - _anchor_wz).length_squared()
				if d2 < best_bridge_d2:
					best_bridge_d2 = d2
					river_wx = float(px)
					river_wz = float(caz)
					found_bridge = true
		var n2 := absi(cbz - caz) / 64
		var dirz := 1 if cbz >= caz else -1
		for i in range(1, n2):
			var pz := caz + dirz * 64 * i
			if _height.sample_world_river(float(ccx), float(pz)) <= -2.0:
				var d2 := Vector2(float(ccx) - _anchor_wx, float(pz) - _anchor_wz).length_squared()
				if d2 < best_bridge_d2:
					best_bridge_d2 = d2
					river_wx = float(ccx)
					river_wz = float(pz)
					found_bridge = true

	if not found_bridge:
		var best_river := 0.0
		for dz in range(-20, 21):
			for dx in range(-20, 21):
				var wx := _anchor_wx + float(dx) * 64.0
				var wz := _anchor_wz + float(dz) * 64.0
				var rv := _height.sample_world_river(wx, wz)
				if rv < best_river:
					best_river = rv
					river_wx = wx
					river_wz = wz
	var h_river := _height.sample_world_base(river_wx, river_wz)

	_viewpoints = [
		{
			"name": "Street Close-up (Palette/Roads/Shadows)",
			"gx": street_wx,
			"gy": h_street + 12.0,
			"gz": street_wz,
			"yaw": -2.75,
			"pitch": -0.14,
		},
		{
			"name": "Slope Terrace Plinths (Zero Floating)",
			"gx": slope_wx - 24.0,
			"gy": h_slope + 24.0,
			"gz": slope_wz - 24.0,
			"yaw": -2.35,
			"pitch": -0.26,
		},
		{
			"name": "Aerial City Overview (Zones/S1/Horizon)",
			"gx": overview_wx,
			"gy": h_over + 270.0,
			"gz": overview_wz,
			"yaw": -0.45,
			"pitch": -0.56,
		},
		{
			"name": "River Valley / Bridge & Ridges" if found_bridge else "Shallow River Valley & Ridges",
			"gx": river_wx + 48.0,
			"gy": h_river + 38.0,
			"gz": river_wz + 64.0,
			"yaw": 0.62,
			"pitch": -0.34,
		},
	]


func _jump_to_viewpoint(idx: int) -> void:
	if idx < 0 or idx >= _viewpoints.size():
		return
	_current_vp = idx
	var vp: Dictionary = _viewpoints[idx]
	var gx := float(vp["gx"])
	var gy := float(vp["gy"])
	var gz := float(vp["gz"])
	var cx := int(floor(gx / CHUNK_M))
	var cz := int(floor(gz / CHUNK_M))
	var off := Vector3(gx - float(cx) * CHUNK_M, gy, gz - float(cz) * CHUNK_M)

	_cam.global_position = _origin.local_from_global(cx, cz, off)
	_yaw = float(vp["yaw"])
	_pitch = float(vp["pitch"])
	_cam.rotation = Vector3(_pitch, _yaw, 0.0)
	_origin.update_reference_position(_cam.global_position)
	_sync_camera_systems()


func _unhandled_key_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		match event.physical_keycode:
			KEY_1:
				_jump_to_viewpoint(0)
			KEY_2:
				_jump_to_viewpoint(1)
			KEY_3:
				_jump_to_viewpoint(2)
			KEY_4:
				_jump_to_viewpoint(3)
			KEY_M, KEY_TAB:
				var captured := Input.get_mouse_mode() == Input.MOUSE_MODE_CAPTURED
				Input.set_mouse_mode(Input.MOUSE_MODE_VISIBLE if captured else Input.MOUSE_MODE_CAPTURED)
			KEY_ESCAPE:
				if Input.get_mouse_mode() == Input.MOUSE_MODE_CAPTURED:
					Input.set_mouse_mode(Input.MOUSE_MODE_VISIBLE)
				else:
					get_tree().quit(0)


func _process(delta: float) -> void:
	_frame_count += 1

	# 1) 自由飞行控制（消费 GigantInputNode）
	if _capture_dir.is_empty():
		var look: Vector2 = _input_node.consume_look_delta()
		var allow_look := (
				Input.get_mouse_mode() == Input.MOUSE_MODE_CAPTURED
				or Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT)
				or OS.get_name() == "Android")
		if allow_look and look.length_squared() > 0.0:
			_yaw -= look.x
			_pitch = clampf(_pitch - look.y, -1.45, 1.45)
			_cam.rotation = Vector3(_pitch, _yaw, 0.0)

		var mv: Vector2 = _input_node.get_move_vector()
		var vert := _vertical_btn
		if Input.is_physical_key_pressed(KEY_E) or Input.is_physical_key_pressed(KEY_SPACE):
			vert += 1.0
		if Input.is_physical_key_pressed(KEY_Q) or Input.is_physical_key_pressed(KEY_CTRL):
			vert -= 1.0
		var speed := _fly_speed * (4.0 if (_fast_btn or Input.is_physical_key_pressed(KEY_SHIFT)) else 1.0)
		if mv.length_squared() > 0.0 or absf(vert) > 0.0:
			var forward := -_cam.global_transform.basis.z
			var right := _cam.global_transform.basis.x
			var vel := (right * mv.x + forward * mv.y + Vector3.UP * vert) * speed
			_cam.global_position += vel * delta
			_origin.update_reference_position(_cam.global_position)
	else:
		_input_node.consume_look_delta()

	# 2) 同步地形 Toroidal 窗口、流式中心与 MultiMesh LOD
	_sync_camera_systems()

	# 3) 批量提交地表控制纹理（u_layer3_control）
	if _surface_dirty_flush:
		_terrain.flush_surface_control()
		_surface_dirty_flush = false

	# 4) HUD 与周期 logcat 打印
	_update_hud()
	if _capture_dir.is_empty() and (_frame_count % 90 == 0):
		_print_metrics_log("tick")

	# 5) 自动多视角截图验收模式
	if not _capture_dir.is_empty():
		_step_capture()


func _sync_camera_systems() -> void:
	var g: Dictionary = _origin.global_from_local(_cam.global_position)
	var cx: int = int(g["chunk_x"])
	var cz: int = int(g["chunk_z"])
	var off: Vector3 = g["offset"]
	_terrain.set_camera_global(cx, cz, off)
	_sched.set_center_global(cx, cz, off)
	_city_renderer.update_camera_global(cx, cz, off)


func _on_origin_shifted(offset: Vector3) -> void:
	_terrain.on_origin_shifted(offset)
	_sched.on_origin_shifted(offset)
	_city_renderer.on_origin_shifted(offset)


func _on_city_chunk_activated(ring: int, chunk_x: int, chunk_z: int, city: Dictionary) -> void:
	if ring == RING_S0:
		_city_renderer.on_s0_chunk_loaded(chunk_x, chunk_z, city)
	elif ring == RING_S1:
		_city_renderer.on_s1_chunk_loaded(chunk_x, chunk_z, city)

	# 写入 16×16 @4 m 地表路网与城市水泥权重（跳过纯荒野零值区块以节省内存与纹理带宽）
	var counts: Dictionary = city.get("counts", {})
	var bcnt := int(counts.get("buildings", 0))
	var kcnt := int(counts.get("blocks", 0))
	var ccnt := int(counts.get("corridors", 0))
	var surface: PackedFloat32Array = city["surface_control"]
	var has_road_edge := false
	if surface.size() == 256:
		has_road_edge = (surface[0] > 0.0 or surface[15] > 0.0 or surface[240] > 0.0 or surface[255] > 0.0)
	if bcnt > 0 or kcnt > 0 or ccnt > 0 or has_road_edge:
		var urban_w := 1.0 if (bcnt > 0 or kcnt > 0 or (ccnt == 0 and has_road_edge)) else 0.0
		_terrain.set_chunk_surface_control(chunk_x, chunk_z, surface, urban_w, false)
		_surface_chunks_registered[Vector2i(chunk_x, chunk_z)] = true
		_surface_dirty_flush = true


func _on_city_chunk_deactivated(ring: int, chunk_x: int, chunk_z: int) -> void:
	if ring == RING_S0:
		_city_renderer.on_s0_chunk_unloaded(chunk_x, chunk_z)
	elif ring == RING_S1:
		_city_renderer.on_s1_chunk_unloaded(chunk_x, chunk_z)
		var key := Vector2i(chunk_x, chunk_z)
		if _surface_chunks_registered.has(key):
			_terrain.clear_chunk_surface_control(chunk_x, chunk_z, false)
			_surface_chunks_registered.erase(key)
			_surface_dirty_flush = true


func _step_capture() -> void:
	if _capture_state == 0:
		var st := _sched.get_stats()
		var s0 := _sched.get_ring_stats(RING_S0)
		var s1 := _sched.get_ring_stats(RING_S1)
		var settled := (not bool(st["busy"])) \
				and int(s0["active_count"]) == int(s0["wanted_count"]) \
				and int(s1["active_count"]) == int(s1["wanted_count"])
		if settled or _frame_count > 1200:
			_capture_state = 1
			_capture_vp_idx = 0
			_capture_wait_frames = 0
			_jump_to_viewpoint(0)
	elif _capture_state == 1:
		var st := _sched.get_stats()
		var s0 := _sched.get_ring_stats(RING_S0)
		var s1 := _sched.get_ring_stats(RING_S1)
		var settled := (not bool(st["busy"])) \
				and int(s0["active_count"]) == int(s0["wanted_count"]) \
				and int(s1["active_count"]) == int(s1["wanted_count"])
		if settled:
			_capture_wait_frames += 1
		if (_capture_wait_frames >= 10) or (_frame_count > 1800):
			DirAccess.make_dir_recursive_absolute(_capture_dir)
			var out_png := _capture_dir.path_join("view_%02d.png" % (_capture_vp_idx + 1))
			var img := get_viewport().get_texture().get_image()
			if img != null:
				img.save_png(out_png)
			_print_metrics_log("capture_vp%d" % (_capture_vp_idx + 1))
			_capture_vp_idx += 1
			if _capture_vp_idx >= _viewpoints.size():
				print("[stage2-inspect] capture finished -> %s" % _capture_dir)
				get_tree().quit(0)
			else:
				_jump_to_viewpoint(_capture_vp_idx)
				_capture_wait_frames = 0


func _read_rss_mb() -> float:
	if FileAccess.file_exists("/proc/self/status"):
		var f := FileAccess.open("/proc/self/status", FileAccess.READ)
		if f != null:
			while not f.eof_reached():
				var line := f.get_line()
				if line.begins_with("VmRSS:"):
					var parts := line.split(" ", false)
					if parts.size() >= 2:
						return float(parts[1]) / 1024.0
	return float(OS.get_static_memory_usage()) / (1024.0 * 1024.0)


func _collect_metrics() -> Dictionary:
	var dc := int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME))
	var tris := int(Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME))
	var fps := Engine.get_frames_per_second()
	var cr := _city_renderer.get_stats()
	var st := _sched.get_stats()
	var active_total := int(cr["s0_buildings"]) + int(cr["s1_proxies"]) + int(cr["bridges"])
	return {
		"renderer": String(RenderingServer.get_current_rendering_method()),
		"profile": _profile.get_platform(),
		"asset_mode": String(_catalog_report.get("mode", "unknown")),
		"fps": fps,
		"draw_calls": dc,
		"visible_tris": tris,
		"active_instances": active_total,
		"s0_buildings": int(cr["s0_buildings"]),
		"s0_lod0": int(cr["s0_lod0"]),
		"s0_lod1": int(cr["s0_lod1"]),
		"s0_lod2": int(cr["s0_lod2"]),
		"s0_far": int(cr["s0_far"]),
		"s1_proxies": int(cr["s1_proxies"]),
		"bridges": int(cr["bridges"]),
		"rss_mb": _read_rss_mb(),
		"origin_shifts": _origin.get_shift_count(),
		"busy": bool(st["busy"]),
	}


func _update_hud() -> void:
	if _hud_label == null:
		return
	var m := _collect_metrics()
	var dc_limit := ANDROID_DRAWCALL_REDLINE if _is_mobile_profile else PC_DRAWCALL_REDLINE
	var tri_limit := ANDROID_TRIS_REDLINE if _is_mobile_profile else PC_TRIS_REDLINE
	var g: Dictionary = _origin.global_from_local(_cam.global_position)
	var vp_name := String(_viewpoints[_current_vp]["name"]) if _current_vp < _viewpoints.size() else "-"
	_hud_label.text = (
		"Gigant Stage 2 Inspect [%s | %s | %s]\n"
		+ "View %d/4: %s\n"
		+ "FPS: %.1f | DrawCalls: %d / <%d | Tris: %d / <%d\n"
		+ "Instances: %d (S0:%d [L0:%d L1:%d L2:%d Far:%d] | S1:%d | Bridge:%d)\n"
		+ "RSS: %.1f MB | Chunk: (%s,%s) | OriginShifts: %d | StreamBusy: %s"
	) % [
		m["renderer"], m["profile"], m["asset_mode"],
		_current_vp + 1, vp_name,
		m["fps"], m["draw_calls"], dc_limit, m["visible_tris"], tri_limit,
		m["active_instances"], m["s0_buildings"], m["s0_lod0"], m["s0_lod1"], m["s0_lod2"], m["s0_far"],
		m["s1_proxies"], m["bridges"],
		m["rss_mb"], g["chunk_x"], g["chunk_z"], m["origin_shifts"], str(m["busy"]),
	]


func _print_metrics_log(tag: String) -> void:
	var m := _collect_metrics()
	var dc_limit := ANDROID_DRAWCALL_REDLINE if _is_mobile_profile else PC_DRAWCALL_REDLINE
	var tri_limit := ANDROID_TRIS_REDLINE if _is_mobile_profile else PC_TRIS_REDLINE
	print("[stage2-inspect] tag=%s renderer=%s profile=%s mode=%s fps=%.1f draw_calls=%d(<%d) visible_tris=%d(<%d) instances=%d(S0=%d[L0=%d,L1=%d,L2=%d,Far=%d],S1=%d,Bridge=%d) rss_mb=%.1f" % [
		tag, m["renderer"], m["profile"], m["asset_mode"], m["fps"],
		m["draw_calls"], dc_limit, m["visible_tris"], tri_limit,
		m["active_instances"], m["s0_buildings"], m["s0_lod0"], m["s0_lod1"], m["s0_lod2"], m["s0_far"],
		m["s1_proxies"], m["bridges"], m["rss_mb"],
	])
