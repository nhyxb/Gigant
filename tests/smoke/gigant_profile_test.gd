extends SceneTree
## 阶段 2 第一步：双端质量 Profile 加载断言测试（ADR-15 §2 / §7 ①）
##
## 运行：
##   godot --headless --path . --script res://tests/smoke/gigant_profile_test.gd
## 退出码：0 = PASS，1 = FAIL。
## 覆盖：Linux/Android 两份 JSON 全字段加载、值域校验（物理圈 [128,256]、S1 [2,8] km）、
## 双端渲染器标识、to_dictionary 回读、坏值/缺字段/坏文件拒绝。不涉及任何玩法（AGENTS.md §4）。

const LINUX_PATH := "res://data/profiles/gigant_profile_linux.json"
const ANDROID_PATH := "res://data/profiles/gigant_profile_android.json"

var _failures: PackedStringArray = PackedStringArray()
var _finished: bool = false


func _initialize() -> void:
	print("[profile] Gigant quality profile test")


func _process(_delta: float) -> bool:
	if _finished:
		return true
	_finished = true
	_check_registration()
	_check_linux_profile()
	_check_android_profile()
	_check_rejections()
	_finish()
	return true


func _check_registration() -> void:
	_expect(ClassDB.class_exists("GigantQualityProfile"), "ClassDB 已注册 GigantQualityProfile")
	_expect(ClassDB.can_instantiate("GigantQualityProfile"), "GigantQualityProfile 可实例化")


func _load(path: String) -> GigantQualityProfile:
	var profile := GigantQualityProfile.new()
	var ok := profile.load_from_file(path)
	_expect(ok, "加载 %s（errors=%s）" % [path, profile.get_last_errors()])
	return profile


func _check_linux_profile() -> void:
	var p := _load(LINUX_PATH)
	if not p.is_loaded():
		return
	_expect(p.get_platform() == "linux", "Linux Profile 平台标识为 linux")
	_expect(p.get_renderer() == "forward_plus", "Linux Profile 渲染器为 forward_plus")
	_expect(p.get_profile_version() == 1, "profile_version == 1")
	_expect(p.get_background_threads_max() >= 1 and p.get_background_threads_max() <= 8,
			"Linux 后台线程数上限 ∈ [1,8]（实际 %d）" % p.get_background_threads_max())
	_expect(p.get_lru_chunk_cache_max() >= 16, "Linux LRU 缓存上限 ≥ 16（实际 %d）" % p.get_lru_chunk_cache_max())
	_expect(p.get_physics_radius_m() >= 128.0 and p.get_physics_radius_m() <= 256.0,
			"Linux 极小物理圈半径 ∈ [128,256] m（实际 %s）" % p.get_physics_radius_m())
	_expect(p.get_s1_far_lod_radius_m() >= 2048.0 and p.get_s1_far_lod_radius_m() <= 8192.0,
			"Linux S1 远景圈 ∈ [2048,8192] m（实际 %s）" % p.get_s1_far_lod_radius_m())
	_expect(p.get_s0_fine_render_radius_m() >= 256.0, "Linux S0 ≥ 256 m")
	_expect(p.get_s2_roaming_base_radius_m() >= 512.0, "Linux S2 基础半径 ≥ 512 m")
	_expect(p.is_shadow_enabled() and p.get_shadow_max_distance_m() > 0.0,
			"Linux 阴影预算字段有效（%s m / %d 级）" % [p.get_shadow_max_distance_m(), p.get_shadow_cascades()])
	_expect(p.is_fog_volumetric_enabled(), "Linux 雾效预算为体积雾（Forward+ 专属项）")
	_expect(p.get_decal_max_on_screen() > 0, "Linux 贴花预算字段有效（%d）" % p.get_decal_max_on_screen())
	_check_roundtrip(p)


func _check_android_profile() -> void:
	var p := _load(ANDROID_PATH)
	if not p.is_loaded():
		return
	_expect(p.get_platform() == "android", "Android Profile 平台标识为 android")
	_expect(p.get_renderer() == "mobile", "Android Profile 渲染器为 mobile")
	_expect(p.get_background_threads_max() >= 1 and p.get_background_threads_max() <= 8,
			"Android 后台线程数上限 ∈ [1,8]（实际 %d）" % p.get_background_threads_max())
	_expect(p.get_physics_radius_m() >= 128.0 and p.get_physics_radius_m() <= 256.0,
			"Android 极小物理圈半径 ∈ [128,256] m（实际 %s）" % p.get_physics_radius_m())
	_expect(p.get_s1_far_lod_radius_m() >= 2048.0 and p.get_s1_far_lod_radius_m() <= 8192.0,
			"Android S1 远景圈 ∈ [2048,8192] m（实际 %s）" % p.get_s1_far_lod_radius_m())
	# Mobile 基线（设计文档 §二.2）：短距阴影 + 普通距离雾 + 严控同屏 Decal。
	_expect(p.get_shadow_max_distance_m() >= 250.0 and p.get_shadow_max_distance_m() <= 400.0,
			"Android 阴影距离取 250–400 m 短距档（实际 %s）" % p.get_shadow_max_distance_m())
	_expect(not p.is_fog_volumetric_enabled(), "Android 雾效降级为普通距离雾（体积雾关闭）")
	_expect(p.get_fog_mode() == "distance", "Android 雾效 mode == distance")
	_expect(p.get_decal_max_on_screen() <= 64, "Android 贴花预算严控（≤64，实际 %d）" % p.get_decal_max_on_screen())
	_expect(p.get_background_threads_max() < 4, "Android 后台线程数低于桌面档（TBDR/温控纪律）")
	_check_roundtrip(p)


func _check_roundtrip(p: GigantQualityProfile) -> void:
	var d := p.to_dictionary()
	_expect(d.has("rings") and d["rings"].has("physics_radius_m"), "to_dictionary 含 rings.physics_radius_m")
	_expect(abs(float(d["rings"]["physics_radius_m"]) - p.get_physics_radius_m()) < 0.0001,
			"to_dictionary 回读物理圈半径一致")
	_expect(d.has("shadow") and d["shadow"]["enabled"] == p.is_shadow_enabled(),
			"to_dictionary 回读阴影开关一致")
	_expect(d.has("fog") and d["fog"]["mode"] == p.get_fog_mode(), "to_dictionary 回读雾效模式一致")
	_expect(d.has("decals") and int(d["decals"]["max_on_screen"]) == p.get_decal_max_on_screen(),
			"to_dictionary 回读贴花预算一致")


func _check_rejections() -> void:
	# 坏文件路径。
	var bad_path := GigantQualityProfile.new()
	_expect(not bad_path.load_from_file("res://data/profiles/nonexistent.json"), "不存在的文件被拒")
	_expect(bad_path.get_last_errors().size() > 0, "坏路径给出错误明细")

	# 缺字段。
	var missing := GigantQualityProfile.new()
	var d_missing := _base_dict()
	d_missing.erase("rings")
	_expect(not missing.load_from_dictionary(d_missing), "缺 rings 字段被拒")

	# 值域违规：物理圈 64 m（< 128）。
	var bad_phys := GigantQualityProfile.new()
	var d_phys := _base_dict()
	d_phys["rings"]["physics_radius_m"] = 64.0
	_expect(not bad_phys.load_from_dictionary(d_phys), "物理圈 64 m 超出 [128,256] 被拒")

	# 值域违规：S1 = 1024 m（< 2 km）。
	var bad_s1 := GigantQualityProfile.new()
	var d_s1 := _base_dict()
	d_s1["rings"]["s1_far_lod_radius_m"] = 1024.0
	_expect(not bad_s1.load_from_dictionary(d_s1), "S1 = 1024 m 超出 [2048,8192] 被拒")

	# 值域违规：线程数 0。
	var bad_threads := GigantQualityProfile.new()
	var d_threads := _base_dict()
	d_threads["background_threads_max"] = 0
	_expect(not bad_threads.load_from_dictionary(d_threads), "线程数 0 被拒")

	# 完整最小合法 Profile 可经字典加载。
	var good := GigantQualityProfile.new()
	_expect(good.load_from_dictionary(_base_dict()), "最小合法字典 Profile 加载通过")
	_expect(good.get_platform() == "linux", "字典 Profile 平台字段生效")


func _base_dict() -> Dictionary:
	return {
		"profile_version": 1,
		"platform": "linux",
		"renderer": "forward_plus",
		"background_threads_max": 2,
		"lru_chunk_cache_max": 32,
		"rings": {
			"physics_radius_m": 128.0,
			"s0_fine_render_radius_m": 256.0,
			"s1_far_lod_radius_m": 2048.0,
			"s2_roaming_base_radius_m": 512.0,
		},
		"shadow": { "enabled": true, "max_distance_m": 300.0, "cascades": 2 },
		"fog": { "mode": "distance", "volumetric_enabled": false, "density": 0.01, "max_distance_m": 2000.0 },
		"decals": { "max_on_screen": 16, "near_max_radius_m": 32.0 },
	}


func _expect(condition: bool, message: String) -> void:
	if condition:
		print("[profile] PASS: ", message)
	else:
		_failures.append(message)
		printerr("[profile] FAIL: ", message)


func _finish() -> void:
	if _failures.is_empty():
		print("[profile] RESULT: PASS")
		quit(0)
	else:
		print("[profile] RESULT: FAIL (%d)" % _failures.size())
		for failure in _failures:
			print("[profile]   - ", failure)
		quit(1)
