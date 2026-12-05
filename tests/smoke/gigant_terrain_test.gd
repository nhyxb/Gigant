extends SceneTree
## 阶段 2 第一步：正式 Toroidal 2.5D Clipmap 地形断言测试（ADR-15 §5/§6 / §7 ③④）
##
## 运行：
##   godot --headless --path . --script res://tests/smoke/gigant_terrain_test.gd
## 退出码：0 = PASS，1 = FAIL。
## 覆盖：toroidal 滚动数据按位一致（对照权威重算）、64 m 跨块增量滚动耗时显著低于
## 全量重索引（同机比值 + PoC-04 真机 24.825 ms 信息项对照）、瞬移退化全量计数、
## 多层宏观地貌起伏范围（近域非超平坦 / 远域 0–250 m 山脊 / 距离门控）、确定性
##（同 seed 双实例按位一致）、CraterStamp 渲染层写入、浮动原点平移零重索引。
## 不做实机实验（AGENTS.md §4；Android 真机数据另行排期）。

const SEED := 20261203
const LEVELS := 8
const SHADER_PATH := "res://assets/shaders/gigant_terrain_clipmap.gdshader"
const POC04_DEVICE_FULL_REINDEX_USEC := 24825 ## PoC-04 真机信息项（tests/pocs/README.md，非红线）

var _failures: PackedStringArray = PackedStringArray()
var _finished: bool = false
var _terrain: GigantTerrain
var _height: GigantTerrainHeight
var _scroll64_usec: Array = []
var _scroll8_usec: Array = []


func _initialize() -> void:
	print("[terrain] Gigant toroidal clipmap terrain test")


func _process(_delta: float) -> bool:
	if _finished:
		return true
	_finished = true
	_check_registration()
	if _failures.is_empty():
		_check_setup_and_initial_consistency()
	if _failures.is_empty():
		_check_smooth_8m_scrolls()
	if _failures.is_empty():
		_check_64m_crossing_scroll_and_timing()
	if _failures.is_empty():
		_check_teleport_and_walk_back()
	if _failures.is_empty():
		_check_macro_relief()
	if _failures.is_empty():
		_check_determinism()
	if _failures.is_empty():
		_check_crater_stamp()
	if _failures.is_empty():
		_check_origin_shift()
	if _failures.is_empty():
		_check_stats()
	_finish()
	return true


func _check_registration() -> void:
	_expect(ClassDB.class_exists("GigantTerrainHeight"), "ClassDB 已注册 GigantTerrainHeight")
	_expect(ClassDB.class_exists("GigantTerrain"), "ClassDB 已注册 GigantTerrain")
	_expect(GigantTerrainHeight.get_version() == 4, "当前 TERRAIN_HEIGHT_VERSION == 4（ADR-23）")
	var shader := load(SHADER_PATH) as Shader
	_expect(shader != null, "正式地形 shader 可加载（%s）" % SHADER_PATH)
	if shader == null:
		return
	_height = GigantTerrainHeight.new()
	_height.world_seed = SEED
	_terrain = GigantTerrain.new()
	_terrain.name = "TerrainTest"
	root.add_child(_terrain)
	var ok := _terrain.setup(SEED, shader, _height, LEVELS, 0, 0, Vector3.ZERO)
	_expect(ok, "GigantTerrain.setup 成功（8 级）")


func _check_setup_and_initial_consistency() -> void:
	var v := _terrain.verify_consistency(40)
	_expect(bool(v["ok"]), "初始全量烘焙 torus 一致（errors=%s）" % v["errors"])
	_expect(int(v["checked"]) == LEVELS * 40 + LEVELS, "一致性校验覆盖数正确（%s）" % v["checked"])
	# GDScript 交叉核对：窗口纹素 == 权威采样（按位）。
	for level in [0, 3, 7]:
		var stats := _terrain.get_level_stats(level)
		var s: int = stats["spacing"]
		var sx: int = stats["start_cell_x"]
		var sz: int = stats["start_cell_z"]
		var ok_all := true
		for k in 12:
			var cx: int = sx + (k * 37) % 129
			var cz: int = sz + (k * 53) % 129
			var slot_x: int = GigantTerrain.slot_index(cx)
			var slot_z: int = GigantTerrain.slot_index(cz)
			var stored: float = _terrain.read_slot(level, slot_x, slot_z)
			var expect: float = _height.sample_world(float(cx * s), float(cz * s))
			if stored != expect:
				ok_all = false
				break
		_expect(ok_all, "L%d 窗口纹素与权威采样按位一致（slot = world mod 129）" % level)


func _expected_scroll_texels(c0: float, c1: float) -> int:
	## x 向移动的增量纹素合同：每级 exposed = |floor(C1/s) − floor(C0/s)| 列 × 129 纹素列高。
	var total := 0
	for level in LEVELS:
		var s: int = 1 << level
		var shift: int = int(floor(c1 / float(s))) - int(floor(c0 / float(s)))
		total += absi(shift) * 129
	return total


func _check_smooth_8m_scrolls() -> void:
	# 8 m 平滑步进（x 向）：仅移动跨过的格点层级重算暴露列（动态合同推导）。
	for i in range(4):
		var off := 8.0 * (i + 1)
		var prev := 8.0 * i
		var r := _terrain.set_camera_global(0, 0, Vector3(off, 0.0, 0.0))
		_scroll8_usec.append(int(r["scroll_usec"]))
		_expect(bool(r["shifted"]), "8 m 步进触发滚动（%d）" % (i + 1))
		_expect(int(r["texels_recomputed"]) == _expected_scroll_texels(prev, off),
				"8 m 步进增量纹素数 == 合同 %d（实际 %s）"
				% [_expected_scroll_texels(prev, off), r["texels_recomputed"]])
		_expect(int(r["full_levels_recomputed"]) == 0, "8 m 步进零全量级")
		var v := _terrain.verify_consistency(24)
		_expect(bool(v["ok"]), "8 m 步进后 torus 一致（errors=%s）" % v["errors"])


func _check_64m_crossing_scroll_and_timing() -> void:
	# 先跳到 C=128 m 建立跨块基点，之后每步恰跨 64 m 区块边界。
	var r0 := _terrain.set_camera_global(2, 0, Vector3.ZERO)
	_expect(int(r0["texels_recomputed"]) == _expected_scroll_texels(32.0, 128.0),
			"32→128 m 跳步增量纹素数 == 合同 %d（实际 %s）"
			% [_expected_scroll_texels(32.0, 128.0), r0["texels_recomputed"]])
	# 三次 64 m 跨块滚动：计时 + 一致性。
	for chunk_x in range(3, 6):
		var r := _terrain.set_camera_global(chunk_x, 0, Vector3.ZERO)
		_expect(int(r["texels_recomputed"]) == _expected_scroll_texels(float(chunk_x - 1) * 64.0, float(chunk_x) * 64.0),
				"64 m 跨块增量纹素数 == 合同 %d（实际 %s）"
				% [_expected_scroll_texels(float(chunk_x - 1) * 64.0, float(chunk_x) * 64.0), r["texels_recomputed"]])
		_expect(int(r["full_levels_recomputed"]) == 0, "64 m 跨块零全量级（toroidal 增量）")
		_scroll64_usec.append(int(r["scroll_usec"]))
		var v := _terrain.verify_consistency(24)
		_expect(bool(v["ok"]), "64 m 跨块后 torus 一致（errors=%s）" % v["errors"])
	# 全量重索引基准（同机同口径）。
	var full_usec: Array = []
	for i in range(3):
		var b := _terrain.full_reindex_benchmark()
		full_usec.append(int(b["elapsed_usec"]))
		_expect(int(b["texels"]) == LEVELS * 129 * 129, "基准口径为全量 %d 纹素" % int(b["texels"]))
	var scroll_min: int = _scroll64_usec.min()
	var full_min: int = full_usec.min()
	print("[terrain] 64m 跨块 toroidal 增量滚动（3 次取最小）：%d us" % scroll_min)
	print("[terrain] 同机全量重索引基准（3 次取最小）：%d us（比值 %.3f）" % [full_min, float(scroll_min) / float(full_min)])
	print("[terrain] PoC-04 真机全量重索引信息项：%d us（本机增量滚动为其 %.1f%%）"
			% [POC04_DEVICE_FULL_REINDEX_USEC, 100.0 * float(scroll_min) / float(POC04_DEVICE_FULL_REINDEX_USEC)])
	_expect(scroll_min * 2 < full_min,
			"64 m 跨块增量滚动耗时至多为全量重索引的 50%%（%d vs %d us）" % [scroll_min, full_min])
	_expect(scroll_min < POC04_DEVICE_FULL_REINDEX_USEC / 4,
			"64 m 跨块增量滚动 < PoC-04 真机 24.825 ms 的 1/4（本机 %d us）" % scroll_min)
	# 8 m 平滑步进耗时受控（ADR-15 §7 ③）：单次滚动约为全量的 1.5% 纹素量。
	var scroll8_min: int = _scroll8_usec.min()
	print("[terrain] 8m 平滑步进滚动（4 次取最小）：%d us（本机）" % scroll8_min)
	_expect(scroll8_min < full_min / 6,
			"8 m 平滑步进滚动 < 全量重索引的 1/6（%d vs %d us）" % [scroll8_min, full_min])


func _check_teleport_and_walk_back() -> void:
	# 瞬移 6.4 km：L0–L5 退化为全量（|Δcell| ≥ 129），L6/L7 仍为增量。
	var r := _terrain.set_camera_global(100, 0, Vector3.ZERO)
	_expect(int(r["full_levels_recomputed"]) == 6,
			"瞬移退化全量级数 == 6（实际 %s）" % r["full_levels_recomputed"])
	var v := _terrain.verify_consistency(24)
	_expect(bool(v["ok"]), "瞬移后 torus 一致（errors=%s）" % v["errors"])
	# 回程 4 次 64 m 负向跨块。
	for i in range(4):
		var chunk_x := 99 - i
		var rb := _terrain.set_camera_global(chunk_x, 0, Vector3.ZERO)
		var expect_texels := _expected_scroll_texels(float(chunk_x + 1) * 64.0, float(chunk_x) * 64.0)
		_expect(int(rb["texels_recomputed"]) == expect_texels,
				"负向 64 m 跨块增量纹素数 == 合同 %d（实际 %s）" % [expect_texels, rb["texels_recomputed"]])
		var vb := _terrain.verify_consistency(24)
		_expect(bool(vb["ok"]), "负向跨块后 torus 一致（errors=%s）" % vb["errors"])
	# 回到原点（大跨回程后 C=0）。
	var rc := _terrain.set_camera_global(0, 0, Vector3.ZERO)
	_expect(bool(rc["shifted"]), "回程到原点触发滚动")
	var vc := _terrain.verify_consistency(40)
	_expect(bool(vc["ok"]), "回到原点后 torus 一致（errors=%s）" % vc["errors"])


func _check_macro_relief() -> void:
	# 近域（< 1.5 km）：非超平坦（起伏 ≥ 8 m）且不越界（|h| ≤ 40 m：base/hills/river 量级）。
	var near_min := 1e9
	var near_max := -1e9
	for cz in range(9):
		for cx in range(9):
			var h: float = _height.sample_global(cx * 3, cz * 3, Vector3(17.0, 0.0, 23.0))
			near_min = min(near_min, h)
			near_max = max(near_max, h)
	print("[terrain] 近域起伏范围：[%s, %s] m（极差 %s）" % [near_min, near_max, near_max - near_min])
	_expect(near_max - near_min >= 8.0, "近域极差 ≥ 8 m（非超平坦，实际 %s）" % (near_max - near_min))
	_expect(near_min >= -20.0 and near_max <= 40.0,
			"近域高度在缓丘河谷量级 [-20, 40] m（实际 [%s, %s]）" % [near_min, near_max])
	# Sample whole basins and mountain belts outside the radial gate.
	var far_ridge_max := -1.0
	var plain := 0
	var mountain := 0
	var longest_plain_run := 0
	for cz in range(80, 1648, 16):
		var run := 0
		for cx in range(-784, 784, 16):
			var layers := _height.sample_layers_global(cx, cz, Vector3(31.0, 0.0, 37.0))
			var ridge: float = layers.ridge
			far_ridge_max = maxf(far_ridge_max, ridge)
			plain += int(ridge <= 45.0)
			mountain += int(ridge >= 180.0)
			run = run + 1 if ridge <= 45.0 else 0
			longest_plain_run = maxi(longest_plain_run, run)
	print("[terrain] 远域平原样本=%d 山脉样本=%d 最长连续平原=%d km 峰值=%.1f m" %
			[plain, mountain, longest_plain_run, far_ridge_max])
	_expect(plain > 1200 and mountain > 200 and longest_plain_run >= 8,
			"4.5 km 外有连续盆地和独立山脉带")
	_expect(far_ridge_max <= 250.0 + 0.0001, "ridge 层幅值上限 250 m（实际 %s）" % far_ridge_max)
	# 距离门控：1.5 km 内 ridge 恒为 0（近域缓丘河谷，外围成山）。
	var near_ridge_nonzero := false
	for cz in range(5):
		for k in range(5):
			# 采样点严格落在 1.5 km 内（最大 ~1.0 km）。
			var layers: Dictionary = _height.sample_layers_global(k * 3, cz * 4, Vector3(11.0, 0.0, 13.0))
			if abs(float(layers["ridge"])) > 0.0001:
				near_ridge_nonzero = true
	_expect(not near_ridge_nonzero, "1.5 km 内 ridge 门控关闭（近域不叠山）")
	# 河谷浅滩：river 层存在下切 ≤ 0 的样本（浅滩缓坡谷底）。
	var has_river := false
	for cz in range(12):
		for k in range(12):
			var layers: Dictionary = _height.sample_layers_global(k * 3, cz * 5, Vector3(5.0, 0.0, 7.0))
			if float(layers["river"]) < -0.5:
				has_river = true
				break
		if has_river:
			break
	_expect(has_river, "存在河谷浅滩下切样本（river 层 < -0.5 m）")


func _check_determinism() -> void:
	# 同 seed 双实例：按位一致；异 seed：采样有差异。
	var height2 := GigantTerrainHeight.new()
	height2.world_seed = SEED
	var height3 := GigantTerrainHeight.new()
	height3.world_seed = SEED + 1
	var identical := true
	var differs := false
	for cz in range(10):
		for k in range(10):
			var a: float = _height.sample_global(k * 7, cz * 3, Vector3(3.0, 0.0, 5.0))
			var b: float = height2.sample_global(k * 7, cz * 3, Vector3(3.0, 0.0, 5.0))
			var c: float = height3.sample_global(k * 7, cz * 3, Vector3(3.0, 0.0, 5.0))
			if a != b:
				identical = false
			if a != c:
				differs = true
	_expect(identical, "同 seed 双实例采样按位一致（确定性）")
	_expect(differs, "异 seed 采样存在差异（非常量地形）")
	# 表示无关一致性：同一世界点经不同 (chunk, offset) 表示采样按位一致。
	var rep_ok := true
	for i in range(8):
		var wx := 1000.0 + i * 13.0
		var wz := -640.0 + i * 7.0
		var cx := int(floor(wx / 64.0))
		var cz := int(floor(wz / 64.0))
		var ox := wx - cx * 64.0
		var oz := wz - cz * 64.0
		var direct: float = _height.sample_world(wx, wz)
		var via_global: float = _height.sample_global(cx, cz, Vector3(ox, 0.0, oz))
		if direct != via_global:
			rep_ok = false
	_expect(rep_ok, "同点不同 (chunk, offset) 表示采样按位一致（ADR-08 合同）")


func _check_crater_stamp() -> void:
	# 1) 窗内陨坑（距 C=0 约 45 m，全部 8 级窗口覆盖）。
	var off := Vector3(32.0, 0.0, 32.0)
	var before: float = _terrain.sample_height_global(0, 0, off)
	var r := _terrain.stamp_crater(0, 0, Vector2(off.x, off.z), 7.2, 2.9, 0.0, 3.0)
	_expect(int(r["levels_updated"]) == LEVELS, "窗内 CraterStamp 更新全部 8 级（实际 %s）" % r["levels_updated"])
	_expect(int(r["touched_texels"]) > 0, "CraterStamp 触及纹素 > 0")
	var after: float = _terrain.sample_height_global(0, 0, off)
	var delta: float = after - before
	print("[terrain] CraterStamp 中心深度差：%s m（提交 %s us，触及 %s 纹素）"
			% [delta, r["elapsed_usec"], r["touched_texels"]])
	_expect(delta <= -2.9 and delta >= -3.1,
			"陨坑中心下切 ≈ 3 m（实际 %s）" % delta)
	var v := _terrain.verify_consistency(24)
	_expect(bool(v["ok"]), "CraterStamp 后 torus 一致（渲染层写入路径）")
	# 2) 粗级窗外交叠陨坑（160 m 处：L0/L1 的 128/256 m 窗外，仅 L2+ 六级覆盖）。
	var r2 := _terrain.stamp_crater(2, 1, Vector2(32.0, 32.0), 7.2, 2.9, 0.0, 2.0)
	_expect(int(r2["levels_updated"]) == 6,
			"窗外陨坑仅覆盖其窗口的 6 级（L0/L1 不触及，实际 %s）" % r2["levels_updated"])
	var rs := _terrain.reset_heights()
	_expect(int(rs["craters_remaining"]) == 0, "reset 清空陨坑")
	var restored: float = _terrain.sample_height_global(0, 0, off)
	_expect(restored == before, "reset 后采样按位还原（陨坑差分纯叠加）")


func _check_origin_shift() -> void:
	# 平移前快照：存储纹素 + 计数器 + 节点位置。
	var slots := {}
	for level in LEVELS:
		var row := PackedFloat32Array()
		for k in range(16):
			row.append(_terrain.read_slot(level, (k * 37) % 129, (k * 53) % 129))
		slots[level] = row
	var stats_before: Dictionary = _terrain.get_stats()
	var node_before: Vector3 = _terrain.get_level_stats(0)["node_pos_local"]
	var r := _terrain.on_origin_shifted(Vector3(513.0, 0.0, 513.0))
	_expect(int(r["shifted_nodes"]) == LEVELS, "平移全部 8 个层级节点")
	var identical := true
	for level in LEVELS:
		for k in range(16):
			if _terrain.read_slot(level, (k * 37) % 129, (k * 53) % 129) != slots[level][k]:
				identical = false
	_expect(identical, "±513 m 平移后存储纹素按位不变（结构零重索引）")
	var stats_after: Dictionary = _terrain.get_stats()
	_expect(int(stats_after["scrolls"]) == int(stats_before["scrolls"]),
			"平移零滚动（scrolls 不变）")
	_expect(int(stats_after["full_regens"]) == int(stats_before["full_regens"]),
			"平移零全量重索引（full_regens 不变）")
	var node_after: Vector3 = _terrain.get_level_stats(0)["node_pos_local"]
	_expect(abs(node_after.x - (node_before.x + 513.0)) < 0.0001
			and abs(node_after.z - (node_before.z + 513.0)) < 0.0001,
			"层级节点位置随平移同步 +513 m")
	# 同一相机位置再 set → 稳态 no-op（窗口全局锚定）。
	var noop := _terrain.set_camera_global(0, 0, Vector3.ZERO)
	_expect(not bool(noop["shifted"]), "平移后同位置 set_camera 为 no-op")
	# 平移回零。
	_terrain.on_origin_shifted(Vector3(-513.0, 0.0, -513.0))
	var v := _terrain.verify_consistency(24)
	_expect(bool(v["ok"]), "往返平移后 torus 一致")


func _check_stats() -> void:
	var s: Dictionary = _terrain.get_stats()
	_expect(int(s["levels"]) == LEVELS, "级数 == 8")
	_expect(int(s["draw_calls"]) == LEVELS, "绘制调用 == 8（每级 1 个 MeshInstance）")
	_expect(int(s["vram_bytes"]) == LEVELS * 129 * 129 * 4, "VRAM 高度纹理预算 == 8×129²×4 B")
	_expect(int(s["world_seed"]) == SEED, "world_seed 透传")
	_expect(int(s["terrain_height_version"]) == GigantTerrainHeight.get_version(), "高度函数版本透传")
	_expect(int(s["origin_shifts"]) == 2, "平移计数 == 2")
	print("[terrain] 汇总：scrolls=%s full_regens=%s triangles=%s"
			% [s["scrolls"], s["full_regens"], s["triangles"]])


func _expect(condition: bool, message: String) -> void:
	if condition:
		print("[terrain] PASS: ", message)
	else:
		_failures.append(message)
		printerr("[terrain] FAIL: ", message)


func _finish() -> void:
	if _failures.is_empty():
		print("[terrain] RESULT: PASS")
		quit(0)
	else:
		print("[terrain] RESULT: FAIL (%d)" % _failures.size())
		for failure in _failures:
			print("[terrain]   - ", failure)
		quit(1)
