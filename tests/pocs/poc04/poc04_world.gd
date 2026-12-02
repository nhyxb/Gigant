extends Node3D
## PoC-04（ADR-06 §5 / ADR-14）：自研 2.5D Clipmap + R32F 高度图 VTF 顶点位移（验证 H2）。
##
## 核心热路径在 C++（src/gigant_clipmap.{h,cpp}，ADR-14 §2）：
##   5 级嵌套 clipmap（每级 129x129，间距 1/2/4/8/16 m，共享区块对齐中心）+ 每级一张
##   R32F 高度纹理（LOD 金字塔，全局锚定）+ VTF 位移 + CraterStamp 局部写入 + 瓦片重索引。
##
## 验收红线（Android 真机为准，Linux headless 为参考数据——不等于 Android 结论）：
##   ① 中端真机稳定 60 FPS；② 无 mediump 阶梯伪影（目检）；
##   ③ 地形绘制 < 3.5 ms（隐藏/显示对照法）；④ 单次 CraterStamp 提交 < 1.5 ms；
##   ⑤ 512 m 平移后高度采样按位一致、画面无跳变（headless 断言 + 真机目检）。
##
## bench_mode=true 时依次执行：A 网格/数据校验（含 GigantLatticeNoise 交叉核对）
##   → B CraterStamp 计时（1 预热 + 20 次）→ C 浮动原点平移联动（10 组往返，按位断言）
##   → D 相机步进瓦片重索引 → E 汇总判定 quit(0/1)。

const Common = preload("res://tests/pocs/poc_common.gd")
## 着色器由 GDScript preload 传入 C++：保证导出依赖扫描收录 .gdshader（ADR-14 §2）。
const CLIPMAP_SHADER: Shader = preload("res://tests/pocs/poc04/poc04_clipmap.gdshader")

const WORLD_SEED := 20261202
const RED_STAMP_US := 1500.0
const STAMP_ITERATIONS := 20
const SHIFT_PAIRS := 10
const SHIFT_REF_M := 513.0  # > 512 m 阈值；整数步长保证 origin_global 恒整数（fp32 全精确，ADR-14 §3.5）
const CAM_STEPS := 8
const CAM_STEP_X := 100.0
const CAM_STEP_Z := 40.0
const CROSS_TOL := 1e-5  # R32F 存储舍入级容差（交叉核对用；平移断言用精确 ==）

const CRATER_A := 3.6   # 50 m 档足印半轴（约 7.2 m 长，ADR-06 §5.1 / ADR-14 §3.4）
const CRATER_B := 1.45  # 约 2.9 m 宽
const CRATER_DEPTH := 1.5

@export var bench_mode := false
@export var stamps := STAMP_ITERATIONS
@export var shift_pairs := SHIFT_PAIRS
@export var cam_steps := CAM_STEPS

var terrain: GigantClipmapTerrain
var origin_mgr: GigantFloatingOrigin

# 相机全局位置（m；z 恒 20 保证 C_z = 0 稳定在踩踏区）
var cam_gx := 0.0
var cam_gz := 20.0

var _shift_signal_count := 0
var _last_shift_report: Dictionary = {}
var bench_violations: Array[String] = []


func _ready() -> void:
	_setup_world()
	_setup_visual()
	if bench_mode:
		_run_bench()


func _setup_visual() -> void:
	# 基类不建可视物（headless 基准零渲染开销）；可视子类覆写。
	pass


func _setup_world() -> void:
	origin_mgr = GigantFloatingOrigin.new()
	origin_mgr.name = "FloatingOrigin"
	add_child(origin_mgr)
	origin_mgr.set_shift_threshold(512.0)
	origin_mgr.origin_shifted.connect(_on_origin_shifted)

	terrain = GigantClipmapTerrain.new()
	terrain.name = "ClipmapTerrain"
	add_child(terrain)
	# 注意：clipmap 层级节点由 C++ 自管位置，不注册进 origin_mgr（避免双重平移，ADR-14 §3.5）。
	if not terrain.setup(WORLD_SEED, CLIPMAP_SHADER, 0, 0, Vector3(0.0, 0.0, cam_gz)):
		push_error("[poc04] clipmap setup failed")
		return
	cam_gx = 0.0


func _on_origin_shifted(offset: Vector3) -> void:
	## GigantFloatingOrigin.origin_shifted → clipmap 层级节点同向同量平移；
	## 瓦片全局锚定 ⇒ 纹理字节与 uniform 按位不变（ADR-14 §3.5 的核心语义）。
	_shift_signal_count += 1
	_last_shift_report = terrain.on_origin_shifted(offset)


# ---------------------------------------------------------------- 全局坐标工具

func _set_camera_global(gx: float, gz: float) -> Dictionary:
	cam_gx = gx
	cam_gz = gz
	var cx := floori(gx / 64.0)
	var cz := floori(gz / 64.0)
	return terrain.set_camera_global(cx, cz, Vector3(gx - float(cx) * 64.0, 0.0, gz - float(cz) * 64.0))


func _global_to_chunk_offset(gx: float, gz: float) -> Dictionary:
	var cx := floori(gx / 64.0)
	var cz := floori(gz / 64.0)
	return { "chunk_x": cx, "chunk_z": cz, "offset": Vector2(gx - float(cx) * 64.0, gz - float(cz) * 64.0) }


func _stamp_pos(k: int) -> Dictionary:
	## 踩踏位置：交替落位区块共享角 (0,0) 与瓦片外缘角 (-64,-64)，带确定性小抖动——
	## 每次都跨区块边界写入（对齐 ADR-06 §5.1 第 4 项），并覆盖瓦片边缘裁剪行为。
	var corner := Vector2(0.0, 0.0) if k % 2 == 0 else Vector2(-64.0, -64.0)
	var gx := corner.x + float((k * 7) % 5) * 0.37 - 0.8
	var gz := corner.y + float((k * 11) % 6) * 0.31 - 0.7
	var d := _global_to_chunk_offset(gx, gz)
	d["gx"] = gx
	d["gz"] = gz
	return d


## 16 个"安全采样点"（全局整数米，远离全部踩踏位置 ≥ 11 m）：
## 同时是所有级别 s_L (1/2/4/8/16) 的精确纹素位置（16 的倍数偏移）。
func _safe_sample_points() -> Array[Vector2]:
	var pts: Array[Vector2] = []
	for j in 16:
		var gx := 16.0 + float(j % 4) * 12.0
		var gz := 16.0 + float(j / 4) * 12.0
		pts.append(Vector2(gx, gz))
	return pts


func _texel_of_global(level: int, g: float, axis_z := false) -> int:
	## 全局米 → 该级纹素索引。z 轴必须用 z 向瓦片原点（C_x != C_z 时两者不同）。
	var stats: Dictionary = terrain.get_level_stats(level)
	var s: int = int(stats["spacing"])
	var key := "tile_origin_chunk_z" if axis_z else "tile_origin_chunk_x"
	var w: float = float(int(stats[key]) * 64)
	return int(round((g - w) / float(s)))


# ---------------------------------------------------------------- 基准


func _run_bench() -> void:
	Common.bench_header("poc04", "PoC-04 自研 2.5D Clipmap + R32F VTF 顶点位移（Linux headless 参考数据）")
	var stats: Dictionary = terrain.get_stats()
	print("[poc04] 构建：%d 级 x %d 格 | 顶点 %d | 三角 %d | draw calls %d | R32F 纹理 %d B"
			% [int(stats["levels"]), int(stats["cells_per_side"]), int(stats["vertices"]),
					int(stats["triangles"]), int(stats["draw_calls"]), int(stats["vram_bytes"])])
	print("[poc04] 高度基函数：%.1f x noise(格点 %dm) + %.1f x noise(格点 %dm)，seed=%d"
			% [float(stats["oct1_amp"]), int(stats["oct1_scale"]),
					float(stats["oct2_amp"]), int(stats["oct2_scale"]), int(stats["world_seed"])])

	await _bench_phase_a_grid()
	await _bench_phase_b_stamps()
	await _bench_phase_c_shift()
	await _bench_phase_d_camera_steps()
	_bench_phase_e_summary()


func _bench_phase_a_grid() -> void:
	print("[poc04] ---- A. 网格与数据校验 ----")
	var v: Dictionary = terrain.verify_grid()
	if not bool(v["ok"]):
		bench_violations.append("verify_grid: " + str(v["errors"]))
	print("[poc04] C++ 结构校验（计数公式/绕序/对齐/纹素重算/uniform 常量/节点位置）：%s（%d 项检查）"
			% ["OK" if bool(v["ok"]) else "FAIL: " + str(v["errors"]), int(v["checks"])])

	# GDScript 侧用 GigantLatticeNoise 公开 API 交叉核对基函数（ADR-09 确定性路径）。
	var noise := GigantLatticeNoise.new()
	noise.set_world_seed(WORLD_SEED)
	var checked := 0
	var mismatches: Array[String] = []
	for level in terrain.get_level_count():
		for k in 16:
			var ix := (k * 17 + 3) % 129
			var iz := (k * 29 + 11) % 129
			var gp: Dictionary = terrain.texel_global_pos(level, ix, iz)
			var cx: int = int(gp["chunk_x"])
			var cz: int = int(gp["chunk_z"])
			var off: Vector3 = gp["offset"]
			var expect := 5.0 * float(noise.sample_global_2d(cx, cz, off.x, off.z, 8.0)) \
					+ 2.0 * float(noise.sample_global_2d(cx, cz, off.x, off.z, 32.0))
			var got: float = terrain.read_texel(level, ix, iz)
			if absf(got - expect) > CROSS_TOL:
				mismatches.append("L%d(%d,%d) %f != %f" % [level, ix, iz, got, expect])
			checked += 1
	if not mismatches.is_empty():
		bench_violations.append("noise cross-check: " + str(mismatches))
	print("[poc04] 噪声交叉核对（GDScript GigantLatticeNoise vs C++ 瓦片数据，%d 点，容差 %s）：%s"
			% [checked, str(CROSS_TOL), "OK" if mismatches.is_empty() else "FAIL: " + str(mismatches.slice(0, 3))])
	await get_tree().process_frame


# ---------------------------------------------------------------- B. CraterStamp 计时


func stamp_once(k: int, warmup := false) -> Dictionary:
	## 单次踩踏：局部写断言（AABB 外纹素按位不动）+ 中心深度剖面 + 双侧计时。
	var violations: Array[String] = []
	var pos := _stamp_pos(k)
	var cx: int = int(pos["chunk_x"])
	var cz: int = int(pos["chunk_z"])
	var off: Vector2 = pos["offset"]

	# 安全点快照（远离踩踏域 ≥ 11 m：任何一级都不应被改写 → 按位相等）。
	var snap: Array = []
	for level in terrain.get_level_count():
		var row: Array[float] = []
		for p in _safe_sample_points():
			var ix := _texel_of_global(level, p.x)
			var iz := _texel_of_global(level, p.y, true)
			row.append(terrain.read_texel(level, ix, iz))
		snap.append(row)

	var h_center_before: float = terrain.sample_height_global(cx, cz, Vector3(off.x, 0.0, off.y))

	var t0 := Time.get_ticks_usec()
	var r: Dictionary = terrain.stamp_crater(cx, cz, off, CRATER_A, CRATER_B,
			30.0 + float(k) * 10.0, CRATER_DEPTH)
	var gd_us := int(Time.get_ticks_usec() - t0)
	var cpp_us: int = int(r["elapsed_usec"])

	# 中心点深度：e=0 → delta == -depth（raised cosine 中心满深）。
	var h_center_after: float = terrain.sample_height_global(cx, cz, Vector3(off.x, 0.0, off.y))
	if absf((h_center_after - h_center_before) + CRATER_DEPTH) > 1e-4:
		violations.append("center delta %.5f != -%.1f" % [h_center_after - h_center_before, CRATER_DEPTH])

	# 局部写：安全点按位不动（==，非容差）。
	for level in terrain.get_level_count():
		var row2: Array[float] = []
		for p in _safe_sample_points():
			var ix := _texel_of_global(level, p.x)
			var iz := _texel_of_global(level, p.y, true)
			row2.append(terrain.read_texel(level, ix, iz))
		for j in row2.size():
			if row2[j] != snap[level][j]:
				violations.append("L%d safe texel %d changed (%f -> %f) —— 非局部写入"
						% [level, j, snap[level][j], row2[j]])
				break

	if int(r["touched_texels"]) <= 0:
		violations.append("no texels touched")

	var timing_ok: bool = float(cpp_us) < RED_STAMP_US
	var record := {
		"index": k,
		"cpp_us": cpp_us,
		"gd_us": gd_us,
		"touched": int(r["touched_texels"]),
		"levels_updated": int(r["levels_updated"]),
		"violations": violations,
		"timing_ok": timing_ok,
		"passed": violations.is_empty(),
	}
	if warmup:
		print("[poc04] 预热踩踏：cpp=%s touched=%d（不计入统计）"
				% [Common.fmt_us(cpp_us), int(r["touched_texels"])])
	else:
		print("[poc04] 踩踏 %2d：cpp=%s（红线 < %s） gd=%s touched=%d levels=%d %s"
				% [k + 1, Common.fmt_us(cpp_us), Common.fmt_us(RED_STAMP_US), Common.fmt_us(gd_us),
						int(r["touched_texels"]), int(r["levels_updated"]),
						"PASS" if record["passed"] and timing_ok else "FAIL: " + str(violations)])
	return record


func _bench_phase_b_stamps() -> void:
	print("[poc04] ---- B. CraterStamp 单次渲染层写入（%d 次采样 + 1 预热，红线 < %s）----"
			% [stamps, Common.fmt_us(RED_STAMP_US)])
	stamp_once(0, true)
	var results: Array[Dictionary] = []
	for k in stamps:
		results.append(stamp_once(k + 1))
		await get_tree().process_frame

	var cpp_times: Array[float] = []
	var all_ok := true
	var all_timing := true
	for rec in results:
		cpp_times.append(rec["cpp_us"])
		all_ok = all_ok and rec["passed"]
		all_timing = all_timing and rec["timing_ok"]
	if not (all_ok and all_timing):
		bench_violations.append("stamp phase: ok=%s timing=%s" % [all_ok, all_timing])
	print("[poc04] 汇总：单次提交（C++ steady_clock，数据修改 + 5 级纹理更新）：%s / %s（中位/最大，红线 < %s）"
			% [Common.fmt_us(Common.median(cpp_times)), Common.fmt_us(cpp_times.max()), Common.fmt_us(RED_STAMP_US)])
	print("[poc04] 判定：TIMING=%s LOCAL_WRITE=%s => %s"
			% ["OK" if all_timing else "OVER", "OK" if all_ok else "FAIL",
					"OK" if all_ok and all_timing else "FAIL"])
	# 踩踏后复验（纹素应与 base + Σcraters 重算一致）。
	var v: Dictionary = terrain.verify_grid()
	if not bool(v["ok"]):
		bench_violations.append("verify_grid after stamps: " + str(v["errors"]))
	print("[poc04] 踩踏后结构复验：%s" % ("OK" if bool(v["ok"]) else "FAIL: " + str(v["errors"])))
	await get_tree().process_frame


# ---------------------------------------------------------------- C. 浮动原点平移联动


func _snapshot_state() -> Dictionary:
	## 平移一致性断言的快照（全部要求平移前后**按位相等**——瓦片全局锚定的结构保证）。
	var heights: Array[float] = []
	var pts := _origin_sample_points()
	for p in pts:
		var d := _global_to_chunk_offset(p.x, p.y)
		heights.append(terrain.sample_height_global(int(d["chunk_x"]), int(d["chunk_z"]),
				Vector3(d["offset"].x, 0.0, d["offset"].y)))
	var texels: Array = []
	var uniforms: Array = []
	var node_pos: Array = []
	for level in terrain.get_level_count():
		var row: Array[float] = []
		for p in pts:
			var ix := _texel_of_global(level, p.x)
			var iz := _texel_of_global(level, p.y, true)
			row.append(terrain.read_texel(level, ix, iz))
		texels.append(row)
		var stats: Dictionary = terrain.get_level_stats(level)
		uniforms.append({ "u_inv": stats["u_inv"], "u_half": stats["u_half"] })
		node_pos.append(stats["node_pos_local"])
	return {
		"points": pts, "heights": heights, "texels": texels,
		"uniforms": uniforms, "node_pos": node_pos,
		"regens": int(terrain.get_stats()["regens"]),
	}


func _origin_sample_points() -> Array[Vector2]:
	## 当前中心 C 附近 16 个全局点（C±16/48 m 的 4x4 网格）：
	## 16 m 的倍数偏移 → 在所有级别上都是精确纹素位置（s_L 均整除 16）。
	## C 由 L0 瓦片原点反推（chunk*64 + 64），避免为取中心跑整网格校验。
	var s0: Dictionary = terrain.get_level_stats(0)
	var cxx: int = int(s0["tile_origin_chunk_x"]) * 64 + 64
	var czz: int = int(s0["tile_origin_chunk_z"]) * 64 + 64
	var pts: Array[Vector2] = []
	for dx in [-48, -16, 16, 48]:
		for dz in [-48, -16, 16, 48]:
			pts.append(Vector2(float(cxx + dx), float(czz + dz)))
	return pts


func _assert_shift_invariance(before: Dictionary, offset: Vector3, tag: String) -> Array[String]:
	var violations: Array[String] = []
	var after := _snapshot_state()
	for j in before["heights"].size():
		if before["heights"][j] != after["heights"][j]:
			violations.append("%s: sample_height_global #%d != 按位一致" % [tag, j])
			break
	for level in (before["texels"] as Array).size():
		var row_before: Array = before["texels"][level]
		var row_after: Array = after["texels"][level]
		for j in row_before.size():
			if row_before[j] != row_after[j]:
				violations.append("%s: L%d texel #%d != 按位一致（非局部写入）" % [tag, level, j])
				break
	for level in (before["uniforms"] as Array).size():
		if before["uniforms"][level]["u_inv"] != after["uniforms"][level]["u_inv"] \
				or before["uniforms"][level]["u_half"] != after["uniforms"][level]["u_half"]:
			violations.append("%s: L%d 着色器常量变化" % [tag, level])
	for level in (before["node_pos"] as Array).size():
		var expect: Vector3 = before["node_pos"][level] + offset
		if after["node_pos"][level] != expect:
			violations.append("%s: L%d 节点位移 != 平移量（%s -> %s 期望 %s）"
					% [tag, level, before["node_pos"][level], after["node_pos"][level], expect])
	if int(after["regens"]) != int(before["regens"]):
		violations.append("%s: 平移触发重索引 regens %d -> %d（应为 0）"
				% [tag, int(before["regens"]), int(after["regens"])])
	return violations


func do_shift_cycle() -> Dictionary:
	## 一次完整往返：走 513 m（触发重居中）→ 平移 −513（零重索引断言）
	##   → 走回 0（重居中）→ 平移 +513（零重索引断言）。
	var violations: Array[String] = []
	var shift_us: Array[float] = []
	var regen_us: Array[float] = []
	var gx_home := cam_gx

	# 1) 走出去（相机全局 +513：跨瓦片 → 重居中，属相机移动成本，与平移正交）。
	var walk_out: Dictionary = _set_camera_global(cam_gx + SHIFT_REF_M, cam_gz)
	if bool(walk_out["recentred"]):
		regen_us.append(walk_out["regen_usec"])

	# 2) 平移 −513（ref 局部 = 513 > 512 阈值）。
	var sig_before := _shift_signal_count
	var snap1 := _snapshot_state()
	var mgr_shift_before: int = origin_mgr.get_shift_count()
	var applied: bool = origin_mgr.update_reference_position(Vector3(SHIFT_REF_M, 0.0, 0.0))
	var offset1 := Vector3(-SHIFT_REF_M, 0.0, 0.0)
	if not applied:
		violations.append("shift out not applied")
	if _shift_signal_count != sig_before + 1:
		violations.append("origin_shifted 信号次数 %d != 1" % (_shift_signal_count - sig_before))
	if origin_mgr.get_last_shift_report()["offset"] != offset1:
		violations.append("manager offset != (-513,0,0): " + str(origin_mgr.get_last_shift_report()["offset"]))
	if origin_mgr.get_shift_count() != mgr_shift_before + 1:
		violations.append("manager shift_count 未 +1")
	violations.append_array(_assert_shift_invariance(snap1, offset1, "shift-out"))
	shift_us.append(_last_shift_report["elapsed_usec"])
	# _set_camera_global 已把相机全局推进到 +513；平移后其局部坐标归 0（513 - 513）。

	# 3) 走回原处（相机全局 −513 → 重居中）。
	var walk_back: Dictionary = _set_camera_global(gx_home, cam_gz)
	if bool(walk_back["recentred"]):
		regen_us.append(walk_back["regen_usec"])

	# 4) 平移 +513（ref 局部 = -513）。
	var snap2 := _snapshot_state()
	var applied2: bool = origin_mgr.update_reference_position(Vector3(-SHIFT_REF_M, 0.0, 0.0))
	var offset2 := Vector3(SHIFT_REF_M, 0.0, 0.0)
	if not applied2:
		violations.append("shift back not applied")
	if origin_mgr.get_last_shift_report()["offset"] != offset2:
		violations.append("manager offset != (513,0,0)")
	violations.append_array(_assert_shift_invariance(snap2, offset2, "shift-back"))
	shift_us.append(_last_shift_report["elapsed_usec"])

	return {
		"violations": violations,
		"shift_us": shift_us,
		"regen_us": regen_us,
		"passed": violations.is_empty(),
	}


func _bench_phase_c_shift() -> void:
	print("[poc04] ---- C. 浮动原点平移联动（%d 组往返 = %d 次平移；512m 阈值，整数步长）----"
			% [shift_pairs, shift_pairs * 2])
	var all_shift_us: Array[float] = []
	var all_regen_us: Array[float] = []
	var all_ok := true
	for pair in shift_pairs:
		var r := do_shift_cycle()
		all_ok = all_ok and r["passed"]
		for us in r["shift_us"]:
			all_shift_us.append(us)
		for us in r["regen_us"]:
			all_regen_us.append(us)
		if not r["passed"]:
			print("[poc04] 第 %d 组：FAIL %s" % [pair + 1, str(r["violations"])])
	if not all_ok:
		bench_violations.append("shift phase: 平移一致性断言存在失败（见逐组输出）")
	var sig_total: int = _shift_signal_count
	var shifts_expected: int = shift_pairs * 2
	if sig_total != shifts_expected:
		bench_violations.append("signal count %d != %d" % [sig_total, shifts_expected])
	print("[poc04] 汇总：%d 次平移 | 采样/纹素/uniform 按位一致 + 节点位移精确 + 零重索引：%s | 信号 %d/%d"
			% [shifts_expected, "OK" if all_ok else "FAIL", sig_total, shifts_expected])
	if not all_shift_us.is_empty():
		print("[poc04] 平移联动耗时（C++ 节点重定位）：%s / %s（中位/最大，信息项，无线）"
				% [Common.fmt_us(Common.median(all_shift_us)), Common.fmt_us(all_shift_us.max())])
	if not all_regen_us.is_empty():
		print("[poc04] 走动重居中（相机移动成本，与平移正交）：%s / %s（中位/最大）"
				% [Common.fmt_us(Common.median(all_regen_us)), Common.fmt_us(all_regen_us.max())])
	await get_tree().process_frame


# ---------------------------------------------------------------- D. 相机步进（瓦片重索引）


func _bench_phase_d_camera_steps() -> void:
	print("[poc04] ---- D. 相机步进跨瓦片重索引（%d 步 x (%.0f m, %.0f m)，信息项，无线）----"
			% [cam_steps, CAM_STEP_X, CAM_STEP_Z])
	var regen_us: Array[float] = []
	var recenters := 0
	var grid_ok := true
	for k in cam_steps:
		var r := _set_camera_global(200.0 + CAM_STEP_X * float(k), 140.0 + CAM_STEP_Z * float(k))
		if bool(r["recentred"]):
			recenters += 1
			regen_us.append(r["regen_usec"])
		var v: Dictionary = terrain.verify_grid()
		if not bool(v["ok"]):
			grid_ok = false
			bench_violations.append("verify_grid after step %d: %s" % [k, str(v["errors"])])
			break
		await get_tree().process_frame
	print("[poc04] 步进 %d 次触发重居中 %d 次；重索引耗时：%s / %s（中位/最大，5 级瓦片全量重算 + 纹理更新）"
			% [cam_steps, recenters,
					Common.fmt_us(Common.median(regen_us)) if not regen_us.is_empty() else "n/a",
					Common.fmt_us(regen_us.max()) if not regen_us.is_empty() else "n/a"])
	if not grid_ok:
		print("[poc04] 重索引后结构校验：FAIL")
	# 复位相机/原点回起点，保证基准结束态确定。
	_set_camera_global(0.0, cam_gz)
	await get_tree().process_frame


# ---------------------------------------------------------------- E. 汇总


func _bench_phase_e_summary() -> void:
	var stats: Dictionary = terrain.get_stats()
	print("[poc04] ---- 汇总（Linux x86_64 headless；中端真机 Mobile 才是验收数据源）----")
	print("[poc04] 生命周期：stamps=%d regens=%d shifts=%d craters=%d | 累计 stamp=%s regen=%s"
			% [int(stats["stamps"]), int(stats["regens"]), int(stats["origin_shifts"]), int(stats["craters"]),
					Common.fmt_us(stats["total_stamp_usec"]), Common.fmt_us(stats["total_regen_usec"])])
	var bench_pass: bool = bench_violations.is_empty()
	if not bench_pass:
		for msg in bench_violations:
			print("[poc04] VIOLATION: " + msg)
	print("[poc04] Linux 参考判定（不等于 Android 验收结论）：GRID/CROSS/SHIFT=%s => RESULT: %s"
			% ["OK" if bench_pass else "FAIL", "PASS" if bench_pass else "FAIL"])
	print("[poc04] RESULT: %s" % ("PASS" if bench_pass else "FAIL"))
	get_tree().quit(0 if bench_pass else 1)
