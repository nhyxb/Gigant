extends SceneTree
## Gigant 阶段 1 第二步：大世界坐标体系断言测试（ADR-08）
##
## 运行：
##   godot --headless --path . --script res://tests/smoke/gigant_coords_test.gd
## 退出码：0 = PASS，1 = FAIL。
## 覆盖：int64 区块规范化、global/local 双向换算（8 km+ 距离、跨 int32 边界、
## 负坐标、区块边界）、噪声格点换算。不做任何游戏玩法（对齐 AGENTS.md §4）。

var _failures: PackedStringArray = PackedStringArray()
var _finished: bool = false


func _initialize() -> void:
	print("[coords] Gigant world coordinates test")


func _process(_delta: float) -> bool:
	if _finished:
		return true
	_finished = true

	_check_registration()
	_check_normalize()
	_check_round_trip_near_origin()
	_check_round_trip_far()
	_check_cross_int32_boundary()
	_check_negative_and_chunk_boundary()
	_check_y_handling()
	_check_lattice_conversion()
	_finish()
	return true


func _check_registration() -> void:
	_expect(ClassDB.class_exists("GigantWorldGrid"), "ClassDB 已注册 GigantWorldGrid")
	_expect(GigantWorldGrid.get_chunk_size() == 64, "区块边长为 64 m")


func _check_normalize() -> void:
	var out: Dictionary = GigantWorldGrid.normalize_global(0, 0, Vector3(64.0, 1.0, 64.0))
	_expect(int(out["chunk_x"]) == 1 and int(out["chunk_z"]) == 1, "偏移 64 进位到下一区块")
	_expect(_vec3_eq(out["offset"], Vector3(0.0, 1.0, 0.0), 1e-6), "进位后偏移归零")

	out = GigantWorldGrid.normalize_global(0, 0, Vector3(-0.5, 2.0, -64.5))
	_expect(int(out["chunk_x"]) == -1 and int(out["chunk_z"]) == -2, "负偏移按 floor 向下进位")
	_expect(_vec3_eq(out["offset"], Vector3(63.5, 2.0, 63.5), 1e-6), "负偏移规范化到 [0,64)")

	# 规范化幂等
	var again: Dictionary = GigantWorldGrid.normalize_global(
			int(out["chunk_x"]), int(out["chunk_z"]), out["offset"])
	_expect(int(again["chunk_x"]) == int(out["chunk_x"]) and int(again["chunk_z"]) == int(out["chunk_z"]),
			"规范化幂等（区块不变）")
	_expect(_vec3_eq(again["offset"], out["offset"], 1e-6), "规范化幂等（偏移不变）")

	# 同一世界点的不同表示规范化后一致：(0, -0.5) == (-1, 63.5)
	var a: Dictionary = GigantWorldGrid.normalize_global(0, 0, Vector3(-0.5, 0.0, 0.0))
	var b: Dictionary = GigantWorldGrid.normalize_global(-1, 0, Vector3(63.5, 0.0, 0.0))
	_expect(int(a["chunk_x"]) == int(b["chunk_x"]) and int(a["chunk_z"]) == int(b["chunk_z"]),
			"跨表示等价（区块一致）")
	_expect(_vec3_eq(a["offset"], b["offset"], 1e-6), "跨表示等价（偏移一致）")


func _check_round_trip_near_origin() -> void:
	var origin := Vector3(0.0, 0.0, 0.0)
	var cases: Array = [
		[3, 5, Vector3(12.5, 7.0, 4.25)],
		[-5, -7, Vector3(0.25, -3.5, 0.5)],
		[0, 0, Vector3(0.0, 100.0, 63.999)],
	]
	for case in cases:
		var chunk_x: int = case[0]
		var chunk_z: int = case[1]
		var offset: Vector3 = case[2]
		var local: Vector3 = GigantWorldGrid.global_to_local(
				chunk_x, chunk_z, offset, 0, 0, origin)
		var back: Dictionary = GigantWorldGrid.local_to_global(local, 0, 0, origin)
		_expect(int(back["chunk_x"]) == chunk_x and int(back["chunk_z"]) == chunk_z,
				"原点邻域往返：区块严格一致 (%d,%d)" % [chunk_x, chunk_z])
		_expect(_vec3_eq(back["offset"], offset, 1e-6),
				"原点邻域往返：偏移按位一致 (%d,%d)" % [chunk_x, chunk_z])

	# 预期局部坐标抽查
	var local_expect: Vector3 = GigantWorldGrid.global_to_local(3, 5, Vector3(12.5, 0.0, 4.25), 0, 0, origin)
	_expect(_vec3_eq(local_expect, Vector3(204.5, 0.0, 324.25), 1e-6), "global→local 数值抽查")


func _check_round_trip_far() -> void:
	var origin := Vector3(0.0, 0.0, 0.0)
	# 8 km 以上距离：区块严格一致，偏移误差 ≤ 2 ulp(float)（8 km 处 ≈ 2 mm，见 ADR-08）。
	var cases: Array = [
		[128, 0, Vector3(0.0, 0.0, 0.0)],          # 8192 m
		[128, 0, Vector3(31.75, -12.5, 0.0)],      # 8223.75 m
		[192, -64, Vector3(57.678, 3.0, 33.25)],   # ≈12.3 km / -4.1 km
		[250, -250, Vector3(63.999, 5.0, 0.5)],    # 16 km 对角
	]
	for case in cases:
		var chunk_x: int = case[0]
		var chunk_z: int = case[1]
		var offset: Vector3 = case[2]
		var local: Vector3 = GigantWorldGrid.global_to_local(
				chunk_x, chunk_z, offset, 0, 0, origin)
		var back: Dictionary = GigantWorldGrid.local_to_global(local, 0, 0, origin)
		_expect(int(back["chunk_x"]) == chunk_x and int(back["chunk_z"]) == chunk_z,
				"8km+ 往返：区块严格一致 (%d,%d)" % [chunk_x, chunk_z])
		_expect(_vec3_eq(back["offset"], offset, 1e-2),
				"8km+ 往返：偏移误差 ≤ 2 ulp (%d,%d)" % [chunk_x, chunk_z])

	# local → global → local 往返（8 km+ 级别）
	var local_in := Vector3(8192.5, -4.0, -12345.25)
	var g: Dictionary = GigantWorldGrid.local_to_global(local_in, 0, 0, origin)
	var local_back: Vector3 = GigantWorldGrid.global_to_local(
			int(g["chunk_x"]), int(g["chunk_z"]), g["offset"], 0, 0, origin)
	_expect(_vec3_eq(local_back, local_in, 1e-2), "8km+ local 往返误差 ≤ 2 ulp")


func _check_cross_int32_boundary() -> void:
	# 区块索引超出 int32 可表示范围：绝对量级由 int64 承载，原点邻域换算仍精确。
	var big: int = 2147483648  # 2^31，超出 int32 上限
	var neg_big: int = -2147483649  # -(2^31 + 1)
	var origin := Vector3(1.5, 0.0, 2.5)

	var local: Vector3 = GigantWorldGrid.global_to_local(big + 5, neg_big, Vector3(10.0, 3.0, 20.0),
			big, neg_big, origin)
	_expect(_vec3_eq(local, Vector3(328.5, 3.0, 17.5), 1e-6), "跨 int32 边界：原点邻域 global→local 精确")

	var back: Dictionary = GigantWorldGrid.local_to_global(local, big, neg_big, origin)
	_expect(int(back["chunk_x"]) == big + 5 and int(back["chunk_z"]) == neg_big,
			"跨 int32 边界：区块往返严格一致")
	_expect(_vec3_eq(back["offset"], Vector3(10.0, 3.0, 20.0), 1e-6),
			"跨 int32 边界：偏移往返按位一致")

	# 大区块索引上的中距离点
	var g2: Dictionary = GigantWorldGrid.local_to_global(Vector3(300.0, 0.0, -300.0), neg_big, 0, Vector3.ZERO)
	_expect(int(g2["chunk_x"]) == neg_big + 4 and int(g2["chunk_z"]) == -5,
			"跨 int32 边界：局部距离正确进位到 int64 区块")
	var local2: Vector3 = GigantWorldGrid.global_to_local(
			int(g2["chunk_x"]), int(g2["chunk_z"]), g2["offset"], neg_big, 0, Vector3.ZERO)
	_expect(_vec3_eq(local2, Vector3(300.0, 0.0, -300.0), 1e-6), "跨 int32 边界：反向换算还原局部坐标")


func _check_negative_and_chunk_boundary() -> void:
	var origin := Vector3(0.0, 0.0, 0.0)

	# 恰好在区块边界上（local = -320 = -5 × 64）：floor 语义应落在 chunk -5 偏移 0，而非 -6 偏 63.999
	var on_boundary: Dictionary = GigantWorldGrid.local_to_global(Vector3(-320.0, 0.0, 0.0), 0, 0, origin)
	_expect(int(on_boundary["chunk_x"]) == -5, "区块边界：-320 m 落在 chunk -5（非 -6）")
	_expect(_vec3_eq(on_boundary["offset"], Vector3(0.0, 0.0, 0.0), 1e-6), "区块边界：偏移恰为 0")

	# 略越边界（-1e-6 m）：应落入下一区块的 63.999999
	var just_past: Dictionary = GigantWorldGrid.local_to_global(Vector3(-0.000001, 0.0, 0.0), 0, 0, origin)
	_expect(int(just_past["chunk_x"]) == -1, "越界 1e-6 m 落入 chunk -1")
	_expect(absf(float(just_past["offset"].x) - 63.999999) < 1e-4, "越界偏移回绕到 63.999999")

	# 偏移 0 与 63.999999 保持原区块
	var keep0: Dictionary = GigantWorldGrid.normalize_global(7, 9, Vector3(0.0, 0.0, 0.0))
	_expect(int(keep0["chunk_x"]) == 7 and int(keep0["chunk_z"]) == 9, "偏移 0 保持区块")
	var keep_max: Dictionary = GigantWorldGrid.normalize_global(7, 9, Vector3(63.999, 0.0, 0.0))
	_expect(int(keep_max["chunk_x"]) == 7, "偏移 63.999 保持区块")

	# 跨区块边界的 global→local：origin 偏移 63.999，目标在下一区块偏移 0 → 局部 0.001
	var across: Vector3 = GigantWorldGrid.global_to_local(1, 0, Vector3(0.0, 0.0, 0.0), 0, 0,
			Vector3(63.999, 0.0, 0.0))
	_expect(absf(across.x - 0.001) < 1e-5, "跨区块边界 global→local 局部差正确")

	# 纯负坐标往返
	var local_neg: Vector3 = GigantWorldGrid.global_to_local(-5, -7, Vector3(0.25, 0.0, 0.5), 0, 0, origin)
	_expect(_vec3_eq(local_neg, Vector3(-319.75, 0.0, -447.5), 1e-6), "负区块 global→local 数值正确")
	var back_neg: Dictionary = GigantWorldGrid.local_to_global(local_neg, 0, 0, origin)
	_expect(int(back_neg["chunk_x"]) == -5 and int(back_neg["chunk_z"]) == -7, "负区块往返一致")


func _check_y_handling() -> void:
	# Y 为世界高度（float 直接表示，不参与区块网格，见 ADR-08 §3）
	var local: Vector3 = GigantWorldGrid.global_to_local(0, 0, Vector3(0.0, 100.0, 0.0),
			0, 0, Vector3(0.0, 10.0, 0.0))
	_expect(_vec3_eq(local, Vector3(0.0, 90.0, 0.0), 1e-6), "Y 以高度差参与局部换算")

	var back: Dictionary = GigantWorldGrid.local_to_global(Vector3(0.0, 90.0, 0.0),
			0, 0, Vector3(0.0, 10.0, 0.0))
	_expect(absf(float(back["offset"].y) - 100.0) < 1e-6, "Y 往返还原世界高度")
	_expect(int(back["chunk_x"]) == 0 and int(back["chunk_z"]) == 0, "Y 不影响区块判定")


func _check_lattice_conversion() -> void:
	var out: Dictionary = GigantWorldGrid.global_to_lattice(0, 0, 63.5, 0.25, 8.0)
	_expect(int(out["cell_x"]) == 7 and int(out["cell_z"]) == 0, "格点换算：63.5m@8m 落在格点 7/0")
	_expect(absf(float(out["frac_x"]) - 0.9375) < 1e-6 and absf(float(out["frac_z"]) - 0.03125) < 1e-6,
			"格点换算：小数部分精确")

	# 同一世界点的跨区块表示 → 同一格点（跨距采样一致性的基础）
	var same: Dictionary = GigantWorldGrid.global_to_lattice(1, 0, -0.5, 0.25, 8.0)
	_expect(int(same["cell_x"]) == int(out["cell_x"]) and int(same["cell_z"]) == int(out["cell_z"]),
			"跨区块表示换算到同一格点")
	_expect(absf(float(same["frac_x"]) - float(out["frac_x"])) < 1e-6
			and absf(float(same["frac_z"]) - float(out["frac_z"])) < 1e-6,
			"跨区块表示换算到同一个小数")

	var combo: Dictionary = GigantWorldGrid.global_to_lattice(2, 3, 12.0, 34.0, 4.0)
	_expect(int(combo["cell_x"]) == 35 and int(combo["cell_z"]) == 56, "格点换算：区块×每区块格点数 + 格点")
	_expect(absf(float(combo["frac_x"])) < 1e-6 and absf(float(combo["frac_z"]) - 0.5) < 1e-6,
			"格点换算：组合小数正确")

	var neg: Dictionary = GigantWorldGrid.global_to_lattice(-1, 0, 0.5, 0.0, 8.0)
	_expect(int(neg["cell_x"]) == -8, "负区块格点换算正确")

	# 非法尺度（非 2 的幂 / 超出 [1,64]）返回空 Dictionary
	_expect(GigantWorldGrid.global_to_lattice(0, 0, 1.0, 1.0, 3.0).is_empty(), "非法格点尺度 3m 被拒绝")
	_expect(GigantWorldGrid.global_to_lattice(0, 0, 1.0, 1.0, 128.0).is_empty(), "非法格点尺度 128m 被拒绝")
	_expect(GigantWorldGrid.global_to_lattice(0, 0, 1.0, 1.0, 0.5).is_empty(), "非法格点尺度 0.5m 被拒绝")


func _vec3_eq(a: Vector3, b: Vector3, tol: float) -> bool:
	return absf(a.x - b.x) <= tol and absf(a.y - b.y) <= tol and absf(a.z - b.z) <= tol


func _expect(condition: bool, message: String) -> void:
	if condition:
		print("[coords] PASS: ", message)
	else:
		_failures.append(message)
		printerr("[coords] FAIL: ", message)


func _finish() -> void:
	if _failures.is_empty():
		print("[coords] RESULT: PASS")
		quit(0)
	else:
		print("[coords] RESULT: FAIL (%d)" % _failures.size())
		for failure in _failures:
			print("[coords]   - ", failure)
		quit(1)
