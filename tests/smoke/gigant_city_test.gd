extends SceneTree
## 阶段 2 第二步：L1 五层确定性城市生成与永久建筑 ID 断言测试（ADR-16 §12）
##
## 运行：
##   godot --headless --path . --script res://tests/smoke/gigant_city_test.gd
## 退出码：0 = PASS，1 = FAIL。
## 覆盖（ADR-16 §12 ①–⑦）：
##   ① 确定性：同 seed 双实例、乱序/重复/跨实例批量乱序 → var_to_bytes 按位一致；
##   ② 跨 int32 大坐标确定性（±2^31+ 区块，含含城区块）；
##   ③ 河道/陡坡零违规建楼（逐建筑按权威高度函数独立复核 river > −0.8、街区坡度 ≤ 0.25）；
##   ④ 五类分区与路网覆盖率合理性（CBD/商业/住宅/工业/郊野齐备、荒野零建筑、
##      城内路网覆盖率 ∈ (0.02, 0.5)、走廊/桥梁数据存在且桥点在深槽）；
##   ⑤ 永久 ID：全生成集零重复、与加载顺序无关、非顺增序列、版本号合同；
##   ⑥ 单区块平均与批量生成耗时统计（信息项 + 宽松上限）；
##   ⑦ 调度接入：S0/S1 后台生成城市负载、off-main 计数一致（ISS-06）、LRU 复用携带城市数据。
## 多帧状态机等待调度器后台结算（超时即 FAIL）。

const SEED := 20261204
const CHUNK_M := 64
const BLOCK_M := 128
const MAX_FRAMES := 20000 # S1 圈（2048 m ≈ 3300 区块）含城市负载的后台结算余量
const S0_RING := 1
const AVG_USEC_LIMIT := 20000.0 # 宽松上限（信息项为主；实测预期 ≪ 该值）

var _failures: PackedStringArray = PackedStringArray()
var _finished := false
var _frames := 0
var _phase := 0

var _height: GigantTerrainHeight
var _gen_a: GigantCityGenerator
var _gen_b: GigantCityGenerator
var _city: Dictionary = {}
var _far_city: Dictionary = {}
var _all_ids := {} # id -> "block_x_block_z_lot"（真冲突 = 同 ID 异槽位）
var _real_dup_id := 0
var _buildings_total := 0
var _zone_hits := {} # zone_name -> count
var _road_fractions: Array = []
var _wilderness_chunks := 0
var _bridge_count := 0
var _corridor_chunks := 0
var _avg_single_usec := 0.0
var _avg_batch_usec := 0.0
var _sched: GigantStreamScheduler
var _sched_city_chunk := Vector2i.ZERO


func _initialize() -> void:
	print("[city] Gigant five-layer city generator test")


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
			_run_direct_tests()
			if _sched == null:
				# 直测段已有失败（调度器未建）→ 直接结算，防止空引用。
				_finish()
				_finished = true
				return true
			_phase = 1
		1:
			if not _sched_settled():
				return false
			_check_sched_initial()
			_phase = 2
			# 远离城市锚点（+512 m > S0 半径 256 m）→ 卸载进 LRU
			_sched.set_center_global(_sched_city_chunk.x + 8, _sched_city_chunk.y + 8, Vector3.ZERO)
		2:
			if not _sched_settled():
				return false
			_phase = 3
			# 返回锚点 → LRU 命中重挂（城市负载随缓存复用）
			_sched.set_center_global(_sched_city_chunk.x, _sched_city_chunk.y, Vector3.ZERO)
		3:
			if not _sched_settled():
				return false
			_check_sched_lru_reuse()
			_finish()
			_finished = true
			return true
	return false


# ---- 直测段（同步 C++ 调用，单帧完成）----

func _run_direct_tests() -> void:
	_expect(ClassDB.class_exists("GigantCityGenerator"), "ClassDB 已注册 GigantCityGenerator")
	_height = GigantTerrainHeight.new()
	_height.world_seed = SEED
	_gen_a = GigantCityGenerator.new()
	_gen_b = GigantCityGenerator.new()
	if not _gen_a.setup(SEED, _height) or not _gen_b.setup(SEED, _height):
		_expect(false, "双实例 setup 成功")
		return
	_expect(true, "双实例 setup 成功")

	_check_version_contract()
	_check_regional_city_coverage()
	_check_connected_city_regions()

	# 定位测试城市（最多扫描 3 圈 L1 格）。
	_city = _gen_a.find_city_near(0, 0, 3)
	_expect(bool(_city.get("exists", false)), "原点周边 3 圈 L1 格内存在城市锚点")
	if not bool(_city.get("exists", false)):
		return
	print("[city] 城市锚点：wx=%s wz=%s R=%s m（chunk %s,%s）" % [
			_city["anchor_wx"], _city["anchor_wz"], _city["radius_m"], _city["chunk_x"], _city["chunk_z"]])

	var populated_chunk = _find_populated_chunk(Vector2i(_city["chunk_x"], _city["chunk_z"]))
	_expect(populated_chunk != null, "锚点附近有建筑可供 ID 和缓存检查")
	if populated_chunk == null:
		return
	_sched_city_chunk = populated_chunk
	_check_determinism_bitwise()
	_check_far_coordinates()
	_check_zones_and_roads()
	_check_building_violations()
	_check_ids_and_timing()
	_setup_scheduler() # 即使直测段有失败也尝试接入（独立信号；失败时由空引用守卫兜底）


func _check_version_contract() -> void:
	_expect(GigantCityGenerator.get_city_algorithm_version() == 4, "最新 CITY_ALGORITHM_VERSION == 4（ADR-23）")
	_expect(GigantCityGenerator.get_building_id_version() == 2, "最新 BUILDING_ID_VERSION == 2（ADR-23）")
	_expect(GigantCityGenerator.get_l1_cell_m() == 12288, "L1 格 12288 m ∈10–50 km（ADR-16）")
	_expect(GigantCityGenerator.get_block_size_m() == 128, "街区 128 m ∈64–256 m（ADR-16 §2）")
	_expect(GigantCityGenerator.get_surface_cells_per_side() == 16, "地表控制 16×16 @4 m（ADR-16 §9）")
	var stats := _gen_a.get_stats()
	_expect(stats.city_algorithm_version == 3 and stats.building_id_version == 1, "旧布局固定在版本 3 与 ID 域 1")
	_expect(abs(float(stats["anchor_max_grade"]) - 0.15) < 1e-9
			and abs(float(stats["block_max_grade"]) - 0.25) < 1e-9
			and abs(float(stats["block_river_reject_m"]) + 0.8) < 1e-9,
		"禁建阈值与 ADR-16 §4/§7 一致（锚点坡 0.15 / 街区坡 0.25 / 河道 −0.8 m）")


func _check_regional_city_coverage() -> void:
	# Same 393.216 km square as version 1: 104 cities, 9.807 km² mean nominal area.
	var cell_m := GigantCityGenerator.get_l1_cell_m()
	@warning_ignore("integer_division")
	var chunks_per_cell := cell_m / CHUNK_M
	@warning_ignore("integer_division")
	var half_cells := 196608 / cell_m
	var count := 0
	var total_area_km2 := 0.0
	var radii_in_range := true
	for z in range(-half_cells, half_cells):
		for x in range(-half_cells, half_cells):
			var anchor := _gen_a.find_city_near(x * chunks_per_cell, z * chunks_per_cell, 0)
			if not anchor.exists:
				continue
			var radius: float = anchor.radius_m
			radii_in_range = radii_in_range and radius >= 2048.0 and radius <= 3840.0
			total_area_km2 += PI * radius * radius / 1e6
			count += 1
	var mean_area_km2 := total_area_km2 / maxi(count, 1)
	_expect(count > 208 and count < 4 * half_cells * half_cells, "同区域城市数量至少翻倍并保有荒野（%d 座）" % count)
	_expect(radii_in_range and mean_area_km2 > 19.614, "半径符合新版范围，平均名义面积至少翻倍（%.3f km²）" % mean_area_km2)


func _check_connected_city_regions() -> void:
	var cell := float(GigantCityGenerator.get_l1_cell_m())
	var extent := Vector2(50000, 50000)
	for seed in [SEED, SEED + 1, 93241]:
		var terrain := GigantTerrainHeight.new()
		terrain.world_seed = seed
		var generator := GigantCityGenerator.new()
		_expect(generator.setup(seed, terrain), "初始化城市群样本")
		for centre in [Vector2.ZERO, Vector2(100000, -100000), Vector2(-100000, 100000)]:
			var window := Rect2(centre - extent, extent * 2.0)
			var first := (window.position / cell).floor()
			var last := (window.end / cell).floor()
			var links := {}
			var corridors := {}
			for z in range(int(first.y), int(last.y) + 1):
				for x in range(int(first.x), int(last.x) + 1):
					var a := generator.find_city_near(floori(x * cell / CHUNK_M), floori(z * cell / CHUNK_M), 0)
					if not a.exists or not window.has_point(Vector2(a.anchor_wx, a.anchor_wz)):
						continue
					links[Vector2i(a.anchor_wx, a.anchor_wz)] = []
					for road: Dictionary in generator.generate_chunk(a.chunk_x, a.chunk_z).corridors:
						corridors[road.id] = road
			var inside_edges := 0
			for road: Dictionary in corridors.values():
				var a := Vector2i(road.ax, road.az)
				var b := Vector2i(road.bx, road.bz)
				if a in links and b in links:
					links[a].append(b)
					links[b].append(a)
					inside_edges += 1
			var largest := _largest_city_group(links)
			_expect(links.size() >= 30 and largest >= 20 and inside_edges >= 40,
					"100 km 城市群 seed=%d center=%s 城市=%d 最大连通群=%d 走廊=%d" %
					[seed, centre, links.size(), largest, inside_edges])


func _largest_city_group(links: Dictionary) -> int:
	var visited := {}
	var largest := 0
	for start: Vector2i in links:
		if start in visited:
			continue
		var pending: Array[Vector2i] = [start]
		visited[start] = true
		var size := 0
		while not pending.is_empty():
			var point: Vector2i = pending.pop_back()
			size += 1
			for next: Vector2i in links[point]:
				if next not in visited:
					visited[next] = true
					pending.append(next)
		largest = maxi(largest, size)
	return largest


func _find_populated_chunk(anchor: Vector2i) -> Variant:
	for z in range(anchor.y - 4, anchor.y + 5):
		for x in range(anchor.x - 4, anchor.x + 5):
			if not _gen_a.generate_chunk(x, z).buildings.is_empty():
				return Vector2i(x, z)
	return null


func _check_determinism_bitwise() -> void:
	# ① 乱序/重复/跨实例：A 正序、B 逆序+重复插空 → 逐区块 var_to_bytes 按位一致。
	var acx := int(_city["chunk_x"])
	var acz := int(_city["chunk_z"])
	var chunk_list: Array = []
	for dz in range(-2, 3):
		for dx in range(-2, 3):
			chunk_list.append(Vector2i(acx + dx, acz + dz))
	chunk_list.append(Vector2i(acx + 37, acz - 91))
	chunk_list.append(Vector2i(acx - 123, acz + 45))

	var bytes_a := {}
	var t0 := Time.get_ticks_usec()
	for c in chunk_list:
		bytes_a[c] = var_to_bytes(_gen_a.generate_chunk(c.x, c.y))
	# B：逆序生成 + 中途重复插空 + 先生成无关区块。
	var bytes_b := {}
	_gen_b.generate_chunk(acx + 512, acz - 512) # 无关区块在前（加载顺序无关性）
	for i in range(chunk_list.size() - 1, -1, -1):
		var c: Vector2i = chunk_list[i]
		bytes_b[c] = var_to_bytes(_gen_b.generate_chunk(c.x, c.y))
		if i % 3 == 0:
			# 重复加载同一区块（插空）→ 结果必须一致。
			var dup := var_to_bytes(_gen_b.generate_chunk(c.x, c.y))
			if dup != bytes_b[c]:
				_expect(false, "重复加载同区块按位一致（%s,%s）" % [c.x, c.y])
				return
	var all_equal := true
	for c in chunk_list:
		if bytes_a[c] != bytes_b[c]:
			all_equal = false
			printerr("[city] 按位不一致区块：(%s,%s)" % [c.x, c.y])
			break
	_expect(all_equal, "乱序/重复/跨实例批量生成同区块负载 var_to_bytes 100%% 按位一致（%d 区块）" % chunk_list.size())
	# 单区块重复（同实例）。
	var p1 := var_to_bytes(_gen_a.generate_chunk(acx, acz))
	var p2 := var_to_bytes(_gen_a.generate_chunk(acx, acz))
	_expect(p1 == p2 and p1 == bytes_a[Vector2i(acx, acz)], "同实例重复生成同区块按位一致")
	# 统计与 ID 收集。
	_collect_ids_from_bytes(chunk_list, bytes_a, false)
	var usec := Time.get_ticks_usec() - t0
	print("[city] ①确定性 %d 区块耗时 %d usec" % [chunk_list.size() * 2, usec])


func _check_far_coordinates() -> void:
	# ② 跨 int32 大坐标（区块坐标 |2^31|+；世界坐标 ~1.37e11 m，double 精确表示域内）。
	var fx := 2147483651 # > 2^31
	var fz := -2147483641 # < -2^31
	var pa := var_to_bytes(_gen_a.generate_chunk(fx, fz))
	var pb := var_to_bytes(_gen_b.generate_chunk(fx, fz))
	_expect(pa == pb, "跨 int32 区块坐标负载按位一致（%d,%d）" % [fx, fz])
	# 远域含城区块（全五层管线在大坐标下运行）。
	_far_city = _gen_a.find_city_near(fx, fz, 2)
	if bool(_far_city.get("exists", false)):
		var fa := var_to_bytes(_gen_a.generate_chunk(int(_far_city["chunk_x"]), int(_far_city["chunk_z"])))
		var fb := var_to_bytes(_gen_b.generate_chunk(int(_far_city["chunk_x"]), int(_far_city["chunk_z"])))
		_expect(fa == fb, "跨 int32 大坐标含城区块负载按位一致（城市锚点 wx=%s）" % _far_city["anchor_wx"])
		_collect_ids_from_bytes([Vector2i(int(_far_city["chunk_x"]), int(_far_city["chunk_z"]))],
				{Vector2i(int(_far_city["chunk_x"]), int(_far_city["chunk_z"])): fa}, true)
	else:
		_expect(false, "远域 2 环内存在城市（确定性失败时才为假）")


func _check_zones_and_roads() -> void:
	# ④ 五类分区：扫描城市所在 L1 格 ±1 内全部城市，8 方向 × 半径步进采样
	#（扇区扰动 ±18% 与工业区 2/8 扇区都要求全方向覆盖）。
	var base_l1_x := int(_city["l1_x"])
	var base_l1_z := int(_city["l1_z"])
	@warning_ignore("integer_division")
	var chunks_per_cell := GigantCityGenerator.get_l1_cell_m() / CHUNK_M
	var cities: Array = []
	for l1z in range(base_l1_z - 1, base_l1_z + 2):
		for l1x in range(base_l1_x - 1, base_l1_x + 2):
			var probe := _gen_a.find_city_near(l1x * chunks_per_cell, l1z * chunks_per_cell, 0)
			if bool(probe.get("exists", false)):
				cities.append(probe)
	_expect(cities.size() >= 2, "城市 3×3 L1 格内至少 2 座城市（聚落密度节奏成立，实际 %d）" % cities.size())
	var dirs := [[1, 0], [-1, 0], [0, 1], [0, -1], [1, 1], [1, -1], [-1, 1], [-1, -1]]
	var zone_chunks: Array = []
	for city in cities:
		var ccx := int(city["chunk_x"])
		var ccz := int(city["chunk_z"])
		var r_m := float(city["radius_m"])
		for d in dirs:
			for k in range(1, 24): # 0.05R 步进：k ≤ 20 城内，21–23 超半径荒野候选
				var dist := 0.05 * r_m * float(k)
				var off: int = int(dist / 64.0)
				zone_chunks.append(Vector2i(ccx + off * int(d[0]), ccz + off * int(d[1])))
	# 生成并聚合分区/路网/桥/走廊。
	var payloads: Array = []
	for c in zone_chunks:
		payloads.append(_gen_a.generate_chunk(c.x, c.y))
	for p in payloads:
		_register_payload(p, true)
	_check_bridge_consistency(payloads)
	# 分区齐备性（CBD 高楼、商业、住宅、工业、郊野五类）。
	for zone in ["cbd", "commercial", "residential", "industrial", "suburb"]:
		_expect(int(_zone_hits.get(zone, 0)) > 0,
			"分区覆盖：%s 存在（命中 %s）" % [zone, _zone_hits.get(zone, 0)])
	_expect(int(_zone_hits.get("cbd", 0)) < int(_zone_hits.get("residential", 0)),
		"节奏合理：住宅命中多于 CBD（都市核心—郊区节奏）")
	# 荒野区块（无建筑/无走廊/地表全零）。
	_expect(_wilderness_chunks > 0, "采样集中存在纯荒野区块（城市不铺满地图，实际 %d）" % _wilderness_chunks)
	# 城内路网覆盖率（口径：不含走廊的城内区块 = 纯街道权重；ADR-16 §7.4 约束）。
	var frac_sum := 0.0
	var frac_n := 0
	var frac_min := 1.0
	var frac_max := 0.0
	for f in _road_fractions:
		frac_sum += f
		frac_n += 1
		frac_min = min(frac_min, f)
		frac_max = max(frac_max, f)
	var frac_avg: float = frac_sum / float(max(1, frac_n))
	_expect(frac_n > 0 and frac_avg > 0.05 and frac_avg < 0.45,
		"城内纯街道区块路网覆盖率均值 ∈ (0.05, 0.45)（实际 %.3f，n=%d，min=%.3f max=%.3f）" % [
			frac_avg, frac_n, frac_min, frac_max])
	# 走廊与桥梁（阶段 3 巨人漫游引导预留数据）。
	_expect(_corridor_chunks > 0, "存在走廊描述数据区块（主干道走廊，n=%d）" % _corridor_chunks)
	print("[city] ④分区命中=%s 纯街道路网均值=%.3f 荒野区块=%d 走廊区块=%d 桥点=%d" % [
			_zone_hits, frac_avg, _wilderness_chunks, _corridor_chunks, _bridge_count])


func _check_bridge_consistency(payloads: Array) -> void:
	# 走廊桥梁对账（ADR-16 §5.3）：GDScript 独立按 64 m 步进复算折线深槽点，
	# 逐点验证所在区块恰好发出该桥梁锚点（wx/wz/走廊 ID 逐位一致）。
	var corridors := {}
	for p in payloads:
		for c in p["corridors"]:
			corridors[int(c["id"])] = c
	var deep_points: Array = [] # [wx, wz, corridor_id]（int64 → 不可用 Vector3i，分量 int32 会截断）
	for id_key in corridors:
		var c: Dictionary = corridors[id_key]
		var ax: int = int(c["ax"])
		var az: int = int(c["az"])
		var bx: int = int(c["bx"])
		var bz: int = int(c["bz"])
		var cx: int = int(c["corner_x"])
		# 段 1：沿 x（z = az），i = 1..n1−1；段 2：沿 z（x = corner_x）。
		var n1: int = abs(bx - ax) / 64
		var dirx := 1 if bx >= ax else -1
		for i in range(1, n1):
			var px: int = ax + dirx * 64 * i
			if _river_at(px, az) <= -2.0:
				deep_points.append([px, az, id_key])
		var n2: int = abs(bz - az) / 64
		var dirz := 1 if bz >= az else -1
		for i in range(1, n2):
			var pz: int = az + dirz * 64 * i
			if _river_at(cx, pz) <= -2.0:
				deep_points.append([cx, pz, id_key])
	if deep_points.is_empty():
		print("[city] 采样走廊无深槽交叉（本 seed 该区域无跨河桥；对账逻辑仍覆盖 0 点合同）")
		return
	var matched := 0
	for dp in deep_points: # [wx, wz, corridor_id]
		var chunk_x := _chunk_of_i64(int(dp[0]))
		var chunk_z := _chunk_of_i64(int(dp[1]))
		var p := _gen_a.generate_chunk(chunk_x, chunk_z)
		_register_payload(p, false)
		var found := false
		for br in p["bridges"]:
			if int(br["wx"]) == int(dp[0]) and int(br["wz"]) == int(dp[1]) and int(br["corridor_id"]) == int(dp[2]):
				found = true
				matched += 1
				break
		if not found:
			printerr("[city] 桥梁缺失：走廊 %s 深槽点 (%d,%d) 未在区块 (%d,%d) 发出" % [
					dp[2], dp[0], dp[1], chunk_x, chunk_z])
	_expect(matched == deep_points.size() and not deep_points.is_empty(),
		"跨河桥梁锚点逐点对账一致（期望 %d，发出 %d）" % [deep_points.size(), matched])


func _chunk_of_i64(v: int) -> int:
	# floor 语义（负坐标向下取整；与 C++ floor_div_i64 一致）。
	var q := v / 64
	if v % 64 != 0 and v < 0:
		q -= 1
	return q


func _river_at(wx: int, wz: int) -> float:
	# 与 C++ _layer_at 同口径（int64 分解 + Vector3 float32 偏移）。
	var chunk_x := _chunk_of_i64(wx)
	var chunk_z := _chunk_of_i64(wz)
	var layers := _height.sample_layers_global(chunk_x, chunk_z, Vector3(wx - chunk_x * 64, 0.0, wz - chunk_z * 64))
	return float(layers["river"])


func _check_building_violations() -> void:
	# ③ 河道/陡坡零违规建楼：对采样集内每建筑按权威高度函数独立复核。
	var checked := 0
	var bad := 0
	for p in _payload_cache:
		for b in p["buildings"]:
			checked += 1
			var wx := float(b["pos_wx"])
			var wz := float(b["pos_wz"])
			# river 复核（与 C++ _layer_at 同口径：int64 分解 + Vector3 float32 偏移）。
			var cx := int(floor(wx / 64.0))
			var cz := int(floor(wz / 64.0))
			var off := Vector3(wx - float(cx * 64), 0.0, wz - float(cz * 64))
			var layers := _height.sample_layers_global(cx, cz, off)
			if float(layers["river"]) <= -0.8:
				bad += 1
				printerr("[city] 违规建筑（深河道）：id=%s river=%s" % [b["id"], layers["river"]])
				continue
			# 街区坡度复核（中心 vs 四边中点 ±56 m）。
			var bcx := float(int(b["block_x"]) * 128 + 64)
			var bcz := float(int(b["block_z"]) * 128 + 64)
			var hc := float(_height.sample_world_base(bcx, bcz))
			var mids := [Vector2(-56.0, 0.0), Vector2(56.0, 0.0), Vector2(0.0, -56.0), Vector2(0.0, 56.0)]
			var grade := 0.0
			for m in mids:
				var hn := float(_height.sample_world_base(bcx + m.x, bcz + m.y))
				grade = max(grade, abs(hn - hc) / 56.0)
			if grade > 0.25:
				bad += 1
				printerr("[city] 违规建筑（陡坡）：id=%s grade=%.4f" % [b["id"], grade])
				continue
			# 属性合同：台地 2 m 量化、朝向四向、层高范围。
			var base_h := float(b["base_h"])
			if abs(base_h - floor(base_h / 2.0) * 2.0) != 0.0:
				bad += 1
				printerr("[city] 违规建筑（台地非 2 m 量化）：id=%s base_h=%s" % [b["id"], base_h])
			var orient := int(b["orient_deg"])
			if not [0, 90, 180, 270].has(orient):
				bad += 1
				printerr("[city] 违规建筑（朝向非四向轴对齐）：%s" % orient)
	_expect(checked > 0 and bad == 0,
		"河道/陡坡/属性零违规建楼（复核 %d 栋，违规 %d）" % [checked, bad])
	# 桥点复核：深槽（river ≤ −2.0 m）处才允许桥梁锚点。
	var bridges_checked := 0
	var bridges_bad := 0
	for p in _payload_cache:
		for br in p["bridges"]:
			bridges_checked += 1
			var wx := float(br["wx"])
			var wz := float(br["wz"])
			var cx := int(floor(wx / 64.0))
			var cz := int(floor(wz / 64.0))
			var off := Vector3(wx - float(cx * 64), 0.0, wz - float(cz * 64))
			var layers := _height.sample_layers_global(cx, cz, off)
			if float(layers["river"]) > -2.0:
				bridges_bad += 1
				printerr("[city] 违规桥点（非深槽）：river=%s" % layers["river"])
	if bridges_checked > 0:
		_expect(bridges_bad == 0, "桥梁锚点全部位于深槽（复核 %d 个，违规 %d）" % [bridges_checked, bridges_bad])
	else:
		print("[city] 本采样集无桥点（跨河桥为稀疏事件，非断言项）")


var _payload_cache: Array = [] # _check_building_violations 复核用


func _check_ids_and_timing() -> void:
	# ⑤ 永久 ID：全生成集零真冲突（同 ID 必同 (block, lot)）。
	_expect(_buildings_total > 0 and _real_dup_id == 0 and _all_ids.size() > 0,
		"永久建筑 ID 全生成集零冲突（%d 栋，唯一 ID %d，冲突 %d）" % [
			_buildings_total, _all_ids.size(), _real_dup_id])
	# ID 非顺增序列（哈希雪崩；严禁加载顺序自增的旁证）。
	var acx := int(_city["chunk_x"])
	var acz := int(_city["chunk_z"])
	var center := _gen_a.generate_chunk(_sched_city_chunk.x, _sched_city_chunk.y)
	var ids: Array = []
	for b in center["buildings"]:
		ids.append(int(b["id"]))
	if ids.size() >= 8:
		var sorted_ids := ids.duplicate()
		sorted_ids.sort()
		_expect(ids != sorted_ids, "区块内 ID 非顺增序列（哈希派生，%d 栋）" % ids.size())
	# 属性随 seed 变化（非常量）。
	var gen_c := GigantCityGenerator.new()
	gen_c.setup(SEED + 1, _height)
	var other := gen_c.generate_chunk(_sched_city_chunk.x, _sched_city_chunk.y)
	var ids_other: Array = []
	for b in other["buildings"]:
		ids_other.append(int(b["id"]))
	_expect(ids_other != ids, "异 seed 同区块 ID 集不同（ID 由 seed 派生）")
	# ⑥ 耗时统计（信息项 + 宽松上限）。
	var sample_chunks: Array = []
	for i in range(30):
		sample_chunks.append(Vector2i(acx + (i % 7) - 3, acz + (i % 5) - 2))
	var t0 := Time.get_ticks_usec()
	var acc := 0
	for c in sample_chunks:
		acc += 1
		_gen_a.generate_chunk(c.x, c.y)
	_avg_single_usec = float(Time.get_ticks_usec() - t0) / float(acc)
	var t1 := Time.get_ticks_usec()
	var batch := 240
	for i in range(batch):
		_gen_a.generate_chunk(acx + (i % 24) - 12, acz + ((i / 24) % 24) - 12)
	_avg_batch_usec = float(Time.get_ticks_usec() - t1) / float(batch)
	_expect(_avg_single_usec < AVG_USEC_LIMIT and _avg_batch_usec < AVG_USEC_LIMIT,
		"单区块/批量生成耗时低于宽松上限（单区块均值 %.1f usec、批量均值 %.1f usec < %d）" % [
			_avg_single_usec, _avg_batch_usec, int(AVG_USEC_LIMIT)])
	print("[city] ⑥耗时：单区块均值 %.1f usec（30 区块）、批量均值 %.1f usec（240 区块）" % [
		_avg_single_usec, _avg_batch_usec])


# ---- 负载聚合辅助 ----

func _collect_ids_from_bytes(chunk_list: Array, bytes_map: Dictionary, unpack: bool) -> void:
	for c in chunk_list:
		var payload: Dictionary
		if unpack:
			payload = bytes_to_var(bytes_map[c])
		else:
			payload = _gen_a.generate_chunk(c.x, c.y)
		_register_payload(payload, false)


func _register_payload(p: Dictionary, full: bool) -> void:
	_payload_cache.append(p)
	var counts: Dictionary = p["counts"]
	_buildings_total += int(counts["buildings"])
	for b in p["buildings"]:
		# 永久 ID 记账：同 (block, lot) 键重复登记为良性（测试对同一区块多次生成）；
		# 同 ID 异 (block, lot) = 真冲突 → _real_dup_id 计数。
		var id_key := int(b["id"])
		var slot_key := "%d_%d_%d" % [int(b["block_x"]), int(b["block_z"]), int(b["lot"])]
		var prev = _all_ids.get(id_key, null)
		if prev == null:
			_all_ids[id_key] = slot_key
		elif String(prev) != slot_key:
			_real_dup_id += 1
			printerr("[city] 永久 ID 冲突：id=%s 同时属于 %s 与 %s" % [id_key, prev, slot_key])
	if full:
		for proxy in p["block_proxies"]:
			var zone := String(proxy["zone_name"])
			_zone_hits[zone] = int(_zone_hits.get(zone, 0)) + 1
		var surface: PackedFloat32Array = p["surface_control"]
		var has_city_data := int(counts["buildings"]) > 0 or int(p["block_proxies"].size()) > 0
		if has_city_data and int(counts["corridors"]) == 0:
			# 纯街道区块（无走廊权重混入）→ 路网覆盖率口径样本。
			var s := 0.0
			for v in surface:
				s += v
			_road_fractions.append(s / 256.0)
		elif not has_city_data and int(counts["corridors"]) == 0:
			var all_zero := true
			for v in surface:
				if v > 0.0:
					all_zero = false
					break
			if all_zero:
				_wilderness_chunks += 1
		_bridge_count += int(counts["bridges"])
		if int(counts["corridors"]) > 0:
			_corridor_chunks += 1


# ---- 调度接入段（⑦ 多帧状态机）----

func _setup_scheduler() -> void:
	var profile := GigantQualityProfile.new()
	var ok := profile.load_from_dictionary({
		"profile_version": 1,
		"platform": "linux",
		"renderer": "forward_plus",
		"background_threads_max": 2,
		"lru_chunk_cache_max": 4096, # > 移动 512 m 时 S1 圈卸载量（锚点区块须在缓存中等折返）
		"rings": {
			"physics_radius_m": 128.0,
			"s0_fine_render_radius_m": 256.0,
			"s1_far_lod_radius_m": 2048.0,
			"s2_roaming_base_radius_m": 512.0,
		},
		"shadow": { "enabled": true, "max_distance_m": 300.0, "cascades": 2 },
		"fog": { "mode": "distance", "volumetric_enabled": false, "density": 0.01, "max_distance_m": 2000.0 },
		"decals": { "max_on_screen": 16, "near_max_radius_m": 32.0 },
	})
	if not ok:
		_expect(false, "测试 Profile 构建失败：%s" % profile.get_last_errors())
		return
	_sched = GigantStreamScheduler.new()
	_sched.name = "CityStreamSchedulerTest"
	root.add_child(_sched)
	if not _sched.setup(profile, _height):
		_expect(false, "GigantStreamScheduler.setup 成功")
		return
	_expect(true, "GigantStreamScheduler.setup 成功")
	_sched.set_city_generator(_gen_a)
	_sched.set_center_global(_sched_city_chunk.x, _sched_city_chunk.y, Vector3.ZERO)


func _sched_settled() -> bool:
	if _sched == null:
		return true
	var st := _sched.get_stats()
	if bool(st["busy"]):
		return false
	for ring in 4:
		var rs := _sched.get_ring_stats(ring)
		if int(rs["active_count"]) != int(rs["wanted_count"]):
			return false
	return true


func _check_sched_initial() -> void:
	var st := _sched.get_stats()
	_expect(bool(st["city_gen_enabled"]), "调度器已接入城市生成器")
	_expect(int(st["city_chunks_total"]) > 0, "S0/S1 后台生成城市区块负载（%s 个）" % st["city_chunks_total"])
	_expect(int(st["city_buildings_total"]) > 0, "后台城市负载含建筑（%s 栋）" % st["city_buildings_total"])
	_expect(float(st["city_gen_usec_total"]) > 0.0, "后台城市生成计时已累计（%s usec，峰值 %s）" % [
			st["city_gen_usec_total"], st["city_gen_usec_max"]])
	# ISS-06：后台任务全部 off-main，提交全部 on-main（含城市负载任务）。
	_expect(int(st["tasks_total"]) > 0 and int(st["tasks_off_main"]) == int(st["tasks_total"]),
		"后台任务（含城市生成）全部 off-main（%s/%s）" % [st["tasks_off_main"], st["tasks_total"]])
	_expect(int(st["commits_on_main"]) == int(st["commits_total"]),
		"全部提交 on-main（%s/%s）" % [st["commits_on_main"], st["commits_total"]])
	# S0 圈逐块核对城市负载可达。
	var with_city := 0
	var with_buildings := 0
	for dz in range(-4, 5):
		for dx in range(-4, 5):
			var info := _sched.get_chunk_info(S0_RING, _sched_city_chunk.x + dx, _sched_city_chunk.y + dz)
			if bool(info.get("active", false)):
				if bool(info["has_city"]):
					with_city += 1
					if int(info["city_buildings"]) > 0:
						with_buildings += 1
	_expect(with_city > 0 and with_buildings > 0,
		"S0 活跃区块经查询面暴露城市数据（含建筑区块 %d/%d）" % [with_buildings, with_city])
	# S2 与物理圈不生成城市数据。
	var phys_info := _sched.get_chunk_info(0, _sched_city_chunk.x, _sched_city_chunk.y)
	var s2_info := _sched.get_chunk_info(3, _sched_city_chunk.x, _sched_city_chunk.y)
	_expect(not bool(phys_info.get("has_city", false)) and not bool(s2_info.get("has_city", false)),
		"物理圈/S2 圈不生成城市数据（合同：仅 S0/S1）")


func _check_sched_lru_reuse() -> void:
	var st := _sched.get_stats()
	_expect(int(st["lru_hits"]) > 0, "折返后出现 LRU 命中（%s）" % st["lru_hits"])
	var info := _sched.get_chunk_info(S0_RING, _sched_city_chunk.x, _sched_city_chunk.y)
	_expect(bool(info.get("active", false)) and bool(info["from_cache"]),
			"有建筑的城区块经 LRU 缓存重挂（from_cache=true）")
	_expect(bool(info["has_city"]) and int(info["city_buildings"]) > 0,
		"LRU 重挂后城市负载随缓存复用（%s 栋）" % info["city_buildings"])


func _expect(condition: bool, message: String) -> void:
	if condition:
		print("[city] PASS: ", message)
	else:
		_failures.append(message)
		printerr("[city] FAIL: ", message)


func _finish() -> void:
	_finished = true
	if _failures.is_empty():
		print("[city] RESULT: PASS（%d 帧结算；单区块 %.1f usec / 批量 %.1f usec；建筑 %d 栋）" % [
				_frames, _avg_single_usec, _avg_batch_usec, _buildings_total])
		quit(0)
	else:
		print("[city] RESULT: FAIL (%d)" % _failures.size())
		for failure in _failures:
			print("[city]   - ", failure)
		quit(1)
