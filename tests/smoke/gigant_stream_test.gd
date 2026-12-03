extends SceneTree
## 阶段 2 第一步：四套加载半径调度骨架 + LRU + 物理圈流式断言测试（ADR-15 §3/§4 / §7 ②⑤）
##
## 运行：
##   godot --headless --path . --script res://tests/smoke/gigant_stream_test.gd
## 退出码：0 = PASS，1 = FAIL。
## 覆盖：四圈区块随中心进出（期望集合同逐块交叉核对）、S2 随 giant_scale 缩放、
## LRU 命中/淘汰与上限、ISS-06（后台任务全部 off-main、提交全部 on-main）、
## 极小物理圈静态 HeightMapShape3D 挂载/回收（map_data 一次写入零覆写，ADR-05 方案 B）、
## 浮动原点联动。多帧状态机等待后台结算（超时即 FAIL）。

const SEED := 20261203
const PHYS_RING := 0
const S0_RING := 1
const S1_RING := 2
const S2_RING := 3
const PHYS_RADIUS := 128.0
const S0_RADIUS := 256.0
const S1_RADIUS := 2048.0
const S2_BASE_RADIUS := 512.0
const LRU_CAP := 2048
const MAX_FRAMES := 600

var _failures: PackedStringArray = PackedStringArray()
var _finished: bool = false
var _frames := 0
var _phase := 0
var _max_physics_mount_per_frame := 0
var _max_commit_usec := 0
var _sched: GigantStreamScheduler
var _height: GigantTerrainHeight
var _s2_wanted_at_scale_1 := -1
var _origin_body_positions := {} # String -> Vector3


func _initialize() -> void:
	print("[stream] Gigant four-ring stream scheduler test")
	_height = GigantTerrainHeight.new()
	_height.world_seed = SEED
	var profile := GigantQualityProfile.new()
	var ok := profile.load_from_dictionary({
		"profile_version": 1,
		"platform": "linux",
		"renderer": "forward_plus",
		"background_threads_max": 2,
		"lru_chunk_cache_max": LRU_CAP,
		"rings": {
			"physics_radius_m": PHYS_RADIUS,
			"s0_fine_render_radius_m": S0_RADIUS,
			"s1_far_lod_radius_m": S1_RADIUS,
			"s2_roaming_base_radius_m": S2_BASE_RADIUS,
		},
		"shadow": { "enabled": true, "max_distance_m": 300.0, "cascades": 2 },
		"fog": { "mode": "distance", "volumetric_enabled": false, "density": 0.01, "max_distance_m": 2000.0 },
		"decals": { "max_on_screen": 16, "near_max_radius_m": 32.0 },
	})
	if not ok:
		_failures.append("测试 Profile 构建失败：%s" % profile.get_last_errors())
		return
	_sched = GigantStreamScheduler.new()
	_sched.name = "StreamSchedulerTest"
	root.add_child(_sched)
	if not _sched.setup(profile, _height):
		_failures.append("GigantStreamScheduler.setup 失败")
		return
	_sched.set_max_commits_per_frame(16)
	_sched.set_center_global(0, 0, Vector3.ZERO)


func _process(_delta: float) -> bool:
	if _finished:
		return true
	_frames += 1
	# 全程采集单帧提交观测（预算与耗时）。
	if _sched != null:
		var st := _sched.get_stats()
		_max_physics_mount_per_frame = max(_max_physics_mount_per_frame, int(st["last_commit_physics_mounted"]))
		_max_commit_usec = max(_max_commit_usec, int(st["last_commit_usec"]))
	if _frames > MAX_FRAMES:
		_expect(false, "状态机在 %d 帧内未结算（phase=%d）" % [MAX_FRAMES, _phase])
		_finish()
		return true
	if not _settled():
		return false # 等待后台结算
	match _phase:
		0:
			_check_initial_fill()
			_phase = 1
			_sched.set_center_global(4, 0, Vector3.ZERO) # +256 m
		1:
			_check_moved_ring()
			_phase = 2
			_sched.set_center_global(0, 0, Vector3.ZERO) # 返回原点 → LRU 命中
		2:
			_check_lru_hit()
			_phase = 3
			_sched.set_center_global(8, 0, Vector3.ZERO) # +512 m
		3:
			_check_cache_within_cap()
			_phase = 4
			_sched.set_center_global(16, 0, Vector3.ZERO) # 再 +512 m
		4:
			_check_cache_within_cap()
			_phase = 5
			_sched.set_center_global(24, 0, Vector3.ZERO) # 累计卸载超上限 → 淘汰
		5:
			_check_eviction()
			_phase = 6
			_sched.set_giant_scale(2.0) # S2 动态漫游圈 ×2（异步结算）
		6:
			_check_s2_scaled()
			_phase = 7
			_sched.set_giant_scale(1.0)
		7:
			_check_budget_jump_setup()
			_phase = 8
			_sched.set_center_global(40, 0, Vector3.ZERO) # +2560 m（预算 2/帧观察）
		8:
			_check_budget_and_origin_shift()
			_sched.set_max_commits_per_frame(16)
			_phase = 9
			# Retarget diagonally and return before the first loads can commit.
			_sched.set_center_global(0, 0, Vector3(-113.25, 0.0, -30.5))
			_sched.set_center_global(0, 0, Vector3(-105.5, 0.0, -57.75))
			_sched.set_center_global(0, 0, Vector3(-113.25, 0.0, -30.5))
		9:
			_membership_crosscheck(-113.25, -30.5)
			_check_physics_bodies()
			_phase = 10
		_:
			_check_final_stats()
			_finish()
			_finished = true
			return true
	return false


func _settled() -> bool:
	if _sched == null:
		return true
	var st := _sched.get_stats()
	if bool(st["busy"]):
		return false
	# 各圈 active == wanted（无在途/顺延产物即应收敛）。
	for ring in 4:
		var rs := _sched.get_ring_stats(ring)
		if int(rs["active_count"]) != int(rs["wanted_count"]):
			return false
	return true


func _check_initial_fill() -> void:
	_expect(ClassDB.class_exists("GigantStreamScheduler"), "ClassDB 已注册 GigantStreamScheduler")
	for ring in 4:
		var rs := _sched.get_ring_stats(ring)
		_expect(int(rs["active_count"]) == int(rs["wanted_count"]) and int(rs["wanted_count"]) > 0,
				"圈 %d 初始收敛（active=%s wanted=%s）" % [ring, rs["active_count"], rs["wanted_count"]])
	_expect(int(_sched.get_ring_stats(PHYS_RING)["active_count"]) >= 8,
			"物理圈 128 m 至少 8 个区块（实际 %s）" % _sched.get_ring_stats(PHYS_RING)["active_count"])
	# 期望集合同逐块交叉核对（_chunk_in_ring 为独立口径）。
	_membership_crosscheck(0.0, 0.0)
	# ISS-06 证据：后台任务全部 off-main，提交全部 on-main。
	var st := _sched.get_stats()
	_expect(int(st["tasks_total"]) > 0 and int(st["tasks_off_main"]) == int(st["tasks_total"]),
			"后台任务全部 off-main（%s/%s）" % [st["tasks_off_main"], st["tasks_total"]])
	_expect(int(st["commits_on_main"]) == int(st["commits_total"]) and int(st["commits_total"]) > 0,
			"全部提交 on-main（%s/%s）" % [st["commits_on_main"], st["commits_total"]])
	# 物理圈：节点挂载 + map_data 与权威高度场按位一致（ADR-05 方案 B）。
	_check_physics_bodies()
	_s2_wanted_at_scale_1 = int(_sched.get_ring_stats(S2_RING)["wanted_count"])


func _check_moved_ring() -> void:
	# +256 m 后：新圈收敛，原点区块出圈。
	var rs := _sched.get_ring_stats(PHYS_RING)
	_expect(int(rs["active_count"]) == int(rs["wanted_count"]), "移动后物理圈收敛")
	_expect(not bool(_sched.get_chunk_info(PHYS_RING, 0, 0)["active"]),
			"原点区块 (0,0) 出物理圈（256 m 外）")
	_expect(bool(_sched.get_chunk_info(PHYS_RING, 4, 0)["active"]),
			"新区块 (4,0) 入物理圈")
	_membership_crosscheck(256.0, 0.0)
	_check_physics_bodies()


func _check_lru_hit() -> void:
	# 返回原点：物理区块经缓存重挂（免后台重算）。
	var st := _sched.get_stats()
	_expect(int(st["lru_hits"]) > 0, "返回原点出现 LRU 命中（%s）" % st["lru_hits"])
	var info := _sched.get_chunk_info(PHYS_RING, 0, 0)
	_expect(bool(info["active"]) and bool(info["from_cache"]),
			"原点物理区块经缓存重挂（from_cache=true）")
	_expect(int(info["data_size"]) == 65 * 65, "物理缓存负载为 65×65 高度场")


func _check_cache_within_cap() -> void:
	var st := _sched.get_stats()
	_expect(int(st["lru_cache_size"]) <= LRU_CAP,
			"缓存不超上限（%s ≤ %d）" % [st["lru_cache_size"], LRU_CAP])


func _check_eviction() -> void:
	var st := _sched.get_stats()
	_expect(int(st["lru_evictions"]) > 0, "多次跳圈触发 LRU 淘汰（%s）" % st["lru_evictions"])
	_expect(int(st["lru_cache_size"]) <= LRU_CAP,
			"淘汰后缓存回到上限内（%s ≤ %d）" % [st["lru_cache_size"], LRU_CAP])


func _check_s2_scaled() -> void:
	# S2 动态漫游圈：giant_scale 2.0 → 半径与期望集放大（结算后断言）。
	var rs := _sched.get_ring_stats(S2_RING)
	_expect(abs(float(rs["radius_m"]) - S2_BASE_RADIUS * 2.0) < 0.0001,
			"S2 半径随 giant_scale ×2（%s）" % rs["radius_m"])
	_expect(int(rs["wanted_count"]) > _s2_wanted_at_scale_1,
			"S2 期望集随体型放大（%s > %s）" % [rs["wanted_count"], _s2_wanted_at_scale_1])
	_expect(int(rs["active_count"]) == int(rs["wanted_count"]), "S2 放大后收敛")


func _check_budget_jump_setup() -> void:
	# 单帧预算压到 2：观察物理圈填充的每帧挂载上限。
	_sched.set_max_commits_per_frame(2)
	_max_physics_mount_per_frame = 0 # 预算段观测清零（前段为预算 16 的填充期）
	_origin_body_positions.clear()
	for kv in _active_physics_bodies():
		_origin_body_positions[kv[0]] = kv[1].global_position


func _check_budget_and_origin_shift() -> void:
	_expect(_max_physics_mount_per_frame <= 2,
			"预算 2/帧下物理挂载从未超限（峰值 %d）" % _max_physics_mount_per_frame)
	_expect(_max_physics_mount_per_frame == 2, "预算内峰值可达 2（预算生效非摆设）")
	_check_physics_bodies()
	# 浮动原点：已挂载物理体同步平移，map_data 不动（零覆写）。
	var shape_before := _physics_shape_data(40, 0)
	var r := _sched.on_origin_shifted(Vector3(513.0, 0.0, 513.0))
	_expect(int(r["shifted_bodies"]) == int(_sched.get_ring_stats(PHYS_RING)["mounted_nodes"]),
			"全部已挂载物理体随原点平移（%s）" % r["shifted_bodies"])
	var all_ok := true
	for kv in _active_physics_bodies():
		var expect_pos = _origin_body_positions.get(kv[0])
		if expect_pos == null:
			continue # 预算段内新挂载的区块无平移前快照
		var got: Vector3 = kv[1].global_position
		if abs(got.x - (expect_pos.x + 513.0)) > 0.0001 or abs(got.z - (expect_pos.z + 513.0)) > 0.0001:
			all_ok = false
			printerr("[stream] 平移异常：%s %s -> %s" % [kv[0], expect_pos, got])
			break
	_expect(all_ok, "物理体平移量逐个正确（+513 m）")
	var shape_after := _physics_shape_data(40, 0)
	_expect(shape_after == shape_before, "平移后 map_data 按位不变（静态形状零重算）")
	_sched.on_origin_shifted(Vector3(-513.0, 0.0, -513.0))


func _check_final_stats() -> void:
	var st := _sched.get_stats()
	_expect(int(st["physics_map_overwrites"]) == 0,
			"运行时物理 map_data 覆写恒为 0（ADR-05 方案 B）")
	_expect(int(st["physics_map_writes"]) > 0,
			"物理 map_data 仅载入时一次写入（%s 次）" % st["physics_map_writes"])
	_expect(int(st["commits_on_main"]) == int(st["commits_total"]),
			"全程提交 on-main（ISS-06）")
	_expect(int(st["tasks_off_main"]) == int(st["tasks_total"]) and int(st["tasks_total"]) > 0,
			"全程后台任务 off-main（ISS-06）")
	print("[stream] 汇总：commits=%s batches=%s lru(hits=%s miss=%s evict=%s) 单帧提交峰值=%d us"
			% [st["commits_total"], st["batches_with_work"], st["lru_hits"], st["lru_misses"],
					st["lru_evictions"], _max_commit_usec])


func _membership_crosscheck(center_x: float, center_z: float) -> void:
	# Compare both stream states against the direct distance query.
	var radius := [PHYS_RADIUS, S0_RADIUS, S1_RADIUS, S2_BASE_RADIUS]
	for ring in 4:
		var r: float = radius[ring]
		var span := int(ceil((r + 128.0) / 64.0))
		var ccx := int(floor(center_x / 64.0))
		var ccz := int(floor(center_z / 64.0))
		var mismatch := 0
		for cz in range(ccz - span, ccz + span + 1):
			for cx in range(ccx - span, ccx + span + 1):
				var expect: bool = _sched._chunk_in_ring(ring, cx, cz)
				var info := _sched.get_chunk_info(ring, cx, cz)
				if bool(info["wanted"]) != expect or bool(info["active"]) != expect:
					mismatch += 1
		_expect(mismatch == 0,
				"圈 %d 期望集和活跃集与距离合同逐块一致（%d 块不一致）" % [ring, mismatch])


func _check_physics_bodies() -> void:
	var rs := _sched.get_ring_stats(PHYS_RING)
	var root_node := _sched.get_node_or_null("PhysicsRingRoot") as Node3D
	_expect(root_node != null, "物理圈容器 PhysicsRingRoot 存在")
	if root_node == null:
		return
	_expect(root_node.get_child_count() == int(rs["active_count"]),
			"物理体节点数 == 活跃区块数（%d == %s）" % [root_node.get_child_count(), rs["active_count"]])
	# 任取 3 个活跃区块：map_data 与权威烘焙按位一致 + 65×65 规格。
	var checked := 0
	for child in root_node.get_children():
		if checked >= 3:
			break
		var body := child as StaticBody3D
		if body == null:
			_expect(false, "物理圈子节点为 StaticBody3D（%s）" % child.get_class())
			return
		var parts := String(body.name).split("_")
		var cx := int(parts[1])
		var cz := int(parts[2])
		var cs := body.get_child(0) as CollisionShape3D
		var shape := cs.shape as HeightMapShape3D
		_expect(shape != null and shape.map_width == 65 and shape.map_depth == 65,
				"%s 形状为 65×65 HeightMapShape3D" % body.name)
		var expected: PackedFloat32Array = _height.bake_chunk_heightfield(cx, cz, 64)
		if shape.map_data != expected:
			_expect(false, "%s map_data 与权威高度场按位一致" % body.name)
			return
		checked += 1
	_expect(checked > 0, "物理区块 map_data 抽查 ≥ 1 例（实际 %d）" % checked)


func _physics_shape_data(chunk_x: int, chunk_z: int) -> PackedFloat32Array:
	var root_node := _sched.get_node_or_null("PhysicsRingRoot") as Node3D
	if root_node == null:
		return PackedFloat32Array()
	var body := root_node.get_node_or_null("PhysChunk_%d_%d" % [chunk_x, chunk_z]) as StaticBody3D
	if body == null:
		return PackedFloat32Array()
	var cs := body.get_child(0) as CollisionShape3D
	return (cs.shape as HeightMapShape3D).map_data


func _active_physics_bodies() -> Array:
	var out: Array = []
	var root_node := _sched.get_node_or_null("PhysicsRingRoot") as Node3D
	if root_node == null:
		return out
	for child in root_node.get_children():
		out.append([String(child.name), child])
	return out


func _expect(condition: bool, message: String) -> void:
	if condition:
		print("[stream] PASS: ", message)
	else:
		_failures.append(message)
		printerr("[stream] FAIL: ", message)


func _finish() -> void:
	_finished = true
	if _failures.is_empty():
		print("[stream] RESULT: PASS（%d 帧结算）" % _frames)
		quit(0)
	else:
		print("[stream] RESULT: FAIL (%d)" % _failures.size())
		for failure in _failures:
			print("[stream]   - ", failure)
		quit(1)
