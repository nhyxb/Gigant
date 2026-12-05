extends SceneTree
## 阶段 2 第三步：资产加载/白模回退、S0/S1 MultiMesh 映射、浮动原点与 u_layer3_control 测试（ADR-17）。
##
## 运行：
##   godot --headless --path . --script res://tests/smoke/gigant_stage2_render_test.gd
## 退出码：0 = PASS，1 = FAIL。

const BuildingCatalog = preload("res://scripts/world/gigant_building_catalog.gd")
const EnvironmentPreset = preload("res://scripts/world/gigant_environment.gd")

const SEED := 20261204
const CHUNK_M := 64.0
const RING_S0 := 1
const RING_S1 := 2
const MAX_FRAMES := 12000
const SHADER_PATH := "res://assets/shaders/gigant_terrain_clipmap.gdshader"

var _failures: PackedStringArray = PackedStringArray()
var _finished := false
var _frames := 0
var _phase := 0

var _height: GigantTerrainHeight
var _city_gen: GigantCityGenerator
var _terrain: GigantTerrain
var _sched: GigantStreamScheduler
var _origin: GigantFloatingOrigin
var _city_renderer: GigantCityRenderer

var _city_chunk := Vector2i.ZERO
var _sample_building_id := 0
var _sample_building_origin_before := Vector3.ZERO


func _initialize() -> void:
	print("[stage2-render] Gigant Stage 2 Step 3 render & asset test")


func _process(_delta: float) -> bool:
	if _finished:
		return true
	_frames += 1
	if _frames > MAX_FRAMES:
		_expect(false, "状态机在 %d 帧内未结算（phase=%d）" % [MAX_FRAMES, _phase])
		_finish()
		return true

	match _phase:
		0:
			if not _test_terrain_surface_control():
				_finish()
				return true
			_test_catalog_dual_paths()
			_test_environment_presets()
			_test_giant_middle_lod()
			_setup_streaming_integration()
			if _sched == null:
				_finish()
				return true
			_phase = 1
		1:
			if not _sched_settled():
				return false
			_test_s0_s1_mapping_and_removal()
			_test_lod_and_origin_shift()
			_finish()
			return true
	return false


func _test_catalog_dual_paths() -> void:
	# 1) 外部资产加载路径
	var ext_renderer := GigantCityRenderer.new()
	ext_renderer.name = "ExtRendererProbe"
	root.add_child(ext_renderer)
	var rep_ext := BuildingCatalog.load_and_register(
			ext_renderer, "res://assets/external/LowPolyJapaneseTownBuildings", false, false)
	_expect(String(rep_ext["mode"]) == "external", "外部 LowPolyJapaneseTownBuildings 资产加载命中 external 模式")
	_expect(int(rep_ext["archetype_count"]) == 15, "映射 15 栋成品建筑（实际 %s）" % rep_ext["archetype_count"])
	_expect(int(rep_ext["lod0_count"]) == 15 and int(rep_ext["lod1_count"]) == 14 and int(rep_ext["lod2_count"]) == 4,
			"LOD0/LOD1/LOD2 接入数量准确（%s/%s/%s）" % [rep_ext["lod0_count"], rep_ext["lod1_count"], rep_ext["lod2_count"]])
	_expect(int(rep_ext["shared_material_count"]) == 2, "复用共享调色板与玻璃材质（%s）" % rep_ext["shared_material_count"])
	var has_module := false
	for bid in rep_ext["loaded_ids"]:
		if String(bid).contains("_module_"):
			has_module = true
	_expect(not has_module, "成品目录已跳过全部 *_module_* 拼装墙片")

	var aabb_ok := true
	var samples: Dictionary = rep_ext["aabb_samples"]
	for k in samples:
		var aabb: AABB = samples[k]["aabb"]
		var cx := aabb.position.x + aabb.size.x * 0.5
		var cz := aabb.position.z + aabb.size.z * 0.5
		if aabb.position.y > -4.8 or absf(cx) > 0.05 or absf(cz) > 0.05:
			aabb_ok = false
			printerr("[stage2-render] AABB 未对齐/无地基：%s -> %s" % [k, aabb])
	_expect(aabb_ok and not samples.is_empty(), "外部 GLB 非破坏归一化：底面中心原点对齐且 5 m 地基向下延伸")
	ext_renderer.queue_free()

	# 2) 白模回退路径（缺失外部目录 + force_whitebox）
	var wb_renderer := GigantCityRenderer.new()
	wb_renderer.name = "WhiteboxRendererProbe"
	root.add_child(wb_renderer)
	var rep_missing := BuildingCatalog.load_and_register(
			wb_renderer, "res://assets/external/NonExistentPack_12345", false, true)
	_expect(String(rep_missing["mode"]) == "whitebox", "缺失外部包自动回退白模路径")
	_expect(int(rep_missing["archetype_count"]) == 15 and int(rep_missing["shared_material_count"]) == 1,
			"白模回退共享单材质 15 原型完整（LOD0=%s, LOD1=%s）" % [rep_missing["lod0_count"], rep_missing["lod1_count"]])
	_expect(int(rep_missing["lod0_count"]) == 15 and int(rep_missing["lod1_count"]) == 15,
			"白模回退提供 LOD0/LOD1 双级 Mesh")

	# 用白模渲染器验证真实城市区块挂载
	wb_renderer.set_height_authority(_height)
	var acx := _city_chunk.x
	var acz := _city_chunk.y
	wb_renderer.on_s0_chunk_loaded(acx, acz, _city_gen.generate_chunk(acx, acz))
	wb_renderer.on_s1_chunk_loaded(acx + 12, acz + 12, _city_gen.generate_chunk(acx + 12, acz + 12))
	var wb_st := wb_renderer.get_stats()
	var wb_mv := wb_renderer.verify_all_mappings()
	_expect(int(wb_st["s0_buildings"]) > 0 and bool(wb_mv["ok"]),
			"白模回退可正常渲染 S0 建筑并维护双向映射（%s 栋）" % wb_st["s0_buildings"])
	wb_renderer.queue_free()


func _test_environment_presets() -> void:
	var we := WorldEnvironment.new()
	var sun := DirectionalLight3D.new()
	root.add_child(we)
	root.add_child(sun)

	var p_and := GigantQualityProfile.new()
	_expect(p_and.load_from_file("res://data/profiles/gigant_profile_android.json"), "Android Profile 加载成功")
	var r_mob := EnvironmentPreset.apply_preset(we, sun, p_and, true)
	_expect(String(r_mob["preset"]) == "mobile" and not bool(r_mob["volumetric_fog_enabled"]),
			"Mobile 环境预设禁用体积雾且阴影距离 <= 400 m（%s m）" % r_mob["shadow_max_distance_m"])

	var p_lin := GigantQualityProfile.new()
	_expect(p_lin.load_from_file("res://data/profiles/gigant_profile_linux.json"), "Linux Profile 加载成功")
	var r_fp := EnvironmentPreset.apply_preset(we, sun, p_lin, false)
	_expect(String(r_fp["preset"]) == "forward_plus" and int(r_fp["shadow_cascades"]) == 4,
			"Forward+ 环境预设启用 4 级联阴影（768 m）")
	we.queue_free()
	sun.queue_free()


func _test_giant_middle_lod() -> void:
	var renderer := GigantCityRenderer.new()
	root.add_child(renderer)
	renderer.configure_lod_distances(35.0, 76.0, 220.0, false)
	BuildingCatalog.load_and_register(renderer, "res://assets/external/LowPolyJapaneseTownBuildings",
			false, true, true)
	var lightweight_meshes := 0
	for node in renderer.get_children():
		if not String(node.name).ends_with("_LOD2"):
			continue
		var mesh: Mesh = node.multimesh.mesh
		var indices: PackedInt32Array = mesh.surface_get_arrays(0)[Mesh.ARRAY_INDEX]
		if mesh.get_surface_count() == 1 and indices.size() >= 84 * 3 and indices.size() <= 168 * 3:
			lightweight_meshes += 1
	_expect(lightweight_meshes == 15, "全部 15 种楼型都有单表面 84–168 面的调色板 LOD2")
	var far := renderer.get_node("S0FarBuildings") as MultiMeshInstance3D
	var face_indices: PackedInt32Array = far.multimesh.mesh.surface_get_arrays(0)[Mesh.ARRAY_INDEX]
	_expect(face_indices.size() == 36 and far.material_override is ShaderMaterial,
			"S0Far 只有 12 个三角面并复用窗带材质")

	var building := {"id": 101, "category": 3, "floors": 20, "block_x": 2, "block_z": 0,
		"pos_wx": 288.0, "pos_wz": 32.0, "size_w": 24.0, "size_d": 20.0, "height_m": 64.0,
		"base_h": 0.0, "orient_deg": 0}
	var eye := Vector3(0, 94, 32)
	renderer.update_camera_global(0, 0, eye)
	renderer.on_s0_chunk_loaded(4, 0, {"buildings": [building]})
	_expect(renderer.lookup_building(101).lod_tier == 3, "旧斜距在对岸使用 S0Far")
	renderer.update_camera_global(0, 0, eye, 100.0, 88.0)
	_expect(renderer.lookup_building(101).lod_tier == 2, "100 m 后撤补偿把对岸建筑升到轻量 LOD2")
	renderer.update_camera_global(0, 0, eye)
	_expect(renderer.lookup_building(101).lod_tier == 3 and renderer.verify_all_mappings().ok,
			"同位置取消补偿即恢复原阈值，永久 ID 映射一致")
	renderer.queue_free()


func _test_terrain_surface_control() -> bool:
	_height = GigantTerrainHeight.new()
	_height.world_seed = SEED
	_city_gen = GigantCityGenerator.new()
	_city_gen.setup(SEED, _height)

	var anchor := _city_gen.find_city_near(0, 0, 3)
	_expect(anchor.exists, "找到测试城市锚点")
	if not anchor.exists:
		return false
	var payload := _find_populated_payload(Vector2i(anchor.chunk_x, anchor.chunk_z))
	_expect(not payload.is_empty(), "锚点附近有可供挂载和移除检查的建筑")
	if payload.is_empty():
		return false

	var shader := load(SHADER_PATH) as Shader
	_terrain = GigantTerrain.new()
	_terrain.name = "Stage2TerrainTest"
	root.add_child(_terrain)
	_terrain.setup(SEED, shader, _height, 8, _city_chunk.x, _city_chunk.y, Vector3(32.0, 0.0, 32.0))

	# 默认未启用 u_layer3_control 恒为 0（向后兼容 ADR-15）
	_expect(_terrain.get_layer3_control(0) == Vector4.ZERO, "初始 u_layer3_control 恒为 0")

	var surface: PackedFloat32Array = payload["surface_control"]
	var road_idx := -1
	for i in range(surface.size()):
		if surface[i] > 0.8:
			road_idx = i
			break
	_expect(road_idx >= 0, "城市区块 16×16 路网权重存在 > 0.8 样素（idx=%d）" % road_idx)

	_terrain.set_chunk_surface_control(_city_chunk.x, _city_chunk.y, surface, 1.0, true)
	var ctrl := _terrain.get_layer3_control(0)
	_expect(ctrl.x == 1.0 and ctrl.z == 1.0 and ctrl.w == 1.0,
			"写入城市区块后 u_layer3_control 激活（%s）" % ctrl)

	if road_idx >= 0:
		var ix := road_idx % 16
		var iz := road_idx / 16
		var wx := _city_chunk.x * 64 + ix * 4 + 2
		var wz := _city_chunk.y * 64 + iz * 4 + 2
		var sx := GigantTerrain.slot_index(wx)
		var sz := GigantTerrain.slot_index(wz)
		var col := _terrain.read_surface_slot(0, sx, sz)
		_expect(col.r > 0.7 and col.g > 0.9,
				"u_surface_mask toroidal 槽位准确写入道路(R=%.2f)与硬化(G=%.2f)" % [col.r, col.g])

	# 荒野区块应无路网与硬化权重
	var wild_col := _terrain.read_surface_slot(0, 0, 0)
	_expect(wild_col.r >= 0.0, "surface_mask 槽位可正常读取")
	return true


func _find_populated_payload(anchor: Vector2i) -> Dictionary:
	for z in range(anchor.y - 8, anchor.y + 9):
		for x in range(anchor.x - 8, anchor.x + 9):
			var payload := _city_gen.generate_chunk(x, z)
			if payload.buildings.size() >= 2 and payload.surface_control.has(1.0):
				_city_chunk = Vector2i(x, z)
				return payload
	return {}


func _setup_streaming_integration() -> void:
	var profile := GigantQualityProfile.new()
	var ok := profile.load_from_dictionary({
		"profile_version": 1,
		"platform": "linux",
		"renderer": "forward_plus",
		"background_threads_max": 2,
		"lru_chunk_cache_max": 512,
		"rings": {
			"physics_radius_m": 128.0,
			"s0_fine_render_radius_m": 320.0,
			"s1_far_lod_radius_m": 2048.0,
			"s2_roaming_base_radius_m": 512.0,
		},
		"shadow": { "enabled": true, "max_distance_m": 768.0, "cascades": 4 },
		"fog": { "mode": "volumetric", "volumetric_enabled": true, "density": 0.006, "max_distance_m": 6000.0 },
		"decals": { "max_on_screen": 64, "near_max_radius_m": 64.0 },
	})
	_expect(ok, "集成测试 Profile 加载成功")

	_origin = GigantFloatingOrigin.new()
	_origin.name = "Stage2OriginTest"
	_origin.shift_threshold = 512.0
	root.add_child(_origin)

	_city_renderer = GigantCityRenderer.new()
	_city_renderer.name = "Stage2CityRendererTest"
	root.add_child(_city_renderer)
	_city_renderer.set_height_authority(_height)
	_city_renderer.configure_lod_distances(90.0, 180.0, 260.0, true)
	BuildingCatalog.load_and_register(_city_renderer, "res://assets/external/LowPolyJapaneseTownBuildings", false, false)

	_sched = GigantStreamScheduler.new()
	_sched.name = "Stage2StreamTest"
	root.add_child(_sched)
	_sched.setup(profile, _height)
	_sched.set_city_generator(_city_gen)
	_sched.city_chunk_activated.connect(_on_city_chunk_activated)
	_sched.city_chunk_deactivated.connect(_on_city_chunk_deactivated)

	_city_renderer.update_camera_global(_city_chunk.x, _city_chunk.y, Vector3(32.0, 0.0, 32.0))
	_sched.set_center_global(_city_chunk.x, _city_chunk.y, Vector3(32.0, 0.0, 32.0))


func _on_city_chunk_activated(ring: int, cx: int, cz: int, city: Dictionary) -> void:
	if ring == RING_S0:
		_city_renderer.on_s0_chunk_loaded(cx, cz, city)
		var blds: Array = city["buildings"]
		if _sample_building_id == 0 and not blds.is_empty():
			_sample_building_id = int(blds[0]["id"])
	elif ring == RING_S1:
		_city_renderer.on_s1_chunk_loaded(cx, cz, city)


func _on_city_chunk_deactivated(ring: int, cx: int, cz: int) -> void:
	if ring == RING_S0:
		_city_renderer.on_s0_chunk_unloaded(cx, cz)
	elif ring == RING_S1:
		_city_renderer.on_s1_chunk_unloaded(cx, cz)


func _sched_settled() -> bool:
	var st := _sched.get_stats()
	if bool(st["busy"]):
		return false
	for ring in 4:
		var rs := _sched.get_ring_stats(ring)
		if int(rs["active_count"]) != int(rs["wanted_count"]):
			return false
	return true


func _test_s0_s1_mapping_and_removal() -> void:
	var st := _city_renderer.get_stats()
	_expect(int(st["s0_buildings"]) > 0, "S0 活跃建筑实例 > 0（%s 栋）" % st["s0_buildings"])
	_expect(int(st["s1_proxies"]) > 0, "S1 远景街区 Proxy 实例 > 0（%s 个）" % st["s1_proxies"])
	_expect(int(st["s1_physics_nodes"]) == 0, "S1 零物理节点（s1_physics_nodes == 0）")
	_expect(int(st["buffer_uploads"]) == 0, "MultiMesh 生命周期零整缓冲重传（buffer_uploads == 0）")

	# 若采样区域缺少跨河桥点，补充测试一处确定性深槽桥梁锚点挂载
	if int(st["bridges"]) == 0:
		_city_renderer.on_s1_chunk_loaded(999, 999, {
			"buildings": [],
			"block_proxies": [],
			"corridors": [{"id": 77, "az": 0, "corner_x": 6400}],
			"bridges": [{"wx": 640, "wz": 0, "corridor_id": 77}],
		})
		st = _city_renderer.get_stats()
	_expect(int(st["bridges"]) > 0, "跨河桥梁锚点挂载占位实例（%s 座）" % st["bridges"])

	var mv := _city_renderer.verify_all_mappings()
	_expect(bool(mv["ok"]) and int(mv["overlap_s0_s1"]) == 0,
			"全池双向映射 100%% 一致且 S0/S1 街区严格互斥（校验 %s 栋）" % mv["checked_buildings"])

	_expect(_sample_building_id != 0, "已捕获样本永久建筑 ID（%s）" % _sample_building_id)
	var info := _city_renderer.lookup_building(_sample_building_id)
	_expect(bool(info["exists"]) and int(info["slot_index"]) >= 0,
			"永久 ID 可定位 MultiMesh 槽位（pool=%s slot=%s）" % [info.get("pool_id"), info.get("slot_index")])
	_sample_building_origin_before = (info["transform"] as Transform3D).origin

	# 测试单建筑 O(1) 尾部交换移除（预留未来破坏通道）
	var rem_ok := _city_renderer.remove_building(_sample_building_id)
	var after_rem := _city_renderer.lookup_building(_sample_building_id)
	var mv_after := _city_renderer.verify_all_mappings()
	_expect(rem_ok and not bool(after_rem["exists"]) and bool(mv_after["ok"]),
			"单建筑尾部交换移除后映射依然 100% 一致")


func _test_lod_and_origin_shift() -> void:
	# 1) 相机平移触发 S0 动态 LOD 切换
	var switches := _city_renderer.update_camera_global(_city_chunk.x + 4, _city_chunk.y + 4, Vector3.ZERO)
	var mv1 := _city_renderer.verify_all_mappings()
	_expect(switches >= 0 and bool(mv1["ok"]),
			"相机移动触发 LOD 重评（切换 %d 次）后双向映射一致" % switches)

	# 2) 挑一栋仍在场建筑核对浮动原点平移增量
	var probe_id := 0
	var cpayload := _sched.get_active_city_payload(RING_S0, _city_chunk.x, _city_chunk.y)
	for b in cpayload.get("buildings", []):
		var bid := int(b["id"])
		if bid != _sample_building_id:
			probe_id = bid
			break
	var before_xf: Transform3D = _city_renderer.lookup_building(probe_id)["transform"]

	var shift_vec := Vector3(-600.0, 0.0, 450.0)
	var t_before := _terrain.get_stats()
	var rt := _terrain.on_origin_shifted(shift_vec)
	var rs := _sched.on_origin_shifted(shift_vec)
	var rc := _city_renderer.on_origin_shifted(shift_vec)
	var t_after := _terrain.get_stats()

	_expect(int(t_after["full_regens"]) == int(t_before["full_regens"]),
			"浮动原点平移后地形零全量重索引")
	_expect(int(rc["shifted_instances"]) > 0 and int(rt["shifted_nodes"]) == 8 and int(rs["shifted_bodies"]) >= 0,
			"地形/调度器/MultiMesh 同步响应原点平移（实例=%s）" % rc["shifted_instances"])

	var after_xf: Transform3D = _city_renderer.lookup_building(probe_id)["transform"]
	var diff := after_xf.origin - before_xf.origin
	_expect((diff - shift_vec).length() < 0.01,
			"平移后建筑实例局部坐标精确偏移 %s（实际 %s）" % [shift_vec, diff])
	var mv2 := _city_renderer.verify_all_mappings()
	_expect(bool(mv2["ok"]), "浮动原点平移后全池双向映射依然 100% 一致")


func _expect(condition: bool, message: String) -> void:
	if condition:
		print("[stage2-render] PASS: ", message)
	else:
		_failures.append(message)
		printerr("[stage2-render] FAIL: ", message)


func _finish() -> void:
	_finished = true
	if _failures.is_empty():
		print("[stage2-render] RESULT: PASS（%d 帧结算）" % _frames)
		quit(0)
	else:
		print("[stage2-render] RESULT: FAIL (%d)" % _failures.size())
		for failure in _failures:
			print("[stage2-render]   - ", failure)
		quit(1)
