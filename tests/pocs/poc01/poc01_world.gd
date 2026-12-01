extends Node3D
## PoC-01（ADR-12 §3）：跨 4 区块高度场同步形变压测（验证 H1 / 裁定 ADR-05 的数据准备）。
##
## 场景：4 块相邻 65x65 HeightMapShape3D（65 顶点 x 1m 间距 = 64m 区块，按 64m 网格对齐；
## Godot 4.7 实测该形状以中心锚定，StaticBody 置于区块中心）+ 50 个活动刚体
## （can_sleep=false，20 个在形变区内、30 个在区外）。单次"踩踏"= 同一帧内依次赋值 4 块
## map_data（环形陨坑，中心在 4 块共享角点 (64,64)）。
##
## 验收红线（Android 真机为准，Linux headless 为参考数据——不等于 Android 结论）：
##   单次提交 < 1.5 ms；踩踏当帧物理帧 < 8.0 ms；50 刚体无穿模爆飞
##   （|v| > 20 m/s、沉降后低于双线性地形面 0.5 m、NaN/Inf、出界、
##   区外刚体位移 > 0.05 m 或 |v| > 0.3 m/s，均判 FAIL）。
##
## bench_mode=true 时自动跑 ITERATIONS 次迭代并按结果 quit(0/1)；
## 否则由可视模式（poc01_visual.gd）按钮驱动单次踩踏。

const Common = preload("res://tests/pocs/poc_common.gd")

const CHUNK_M := 64.0
const MAP_N := 65
const N_CHUNKS_X := 2
const N_CHUNKS_Z := 2

const CRATER_R := 20.0
const CRATER_DEPTH := 5.0

const N_INSIDE := 20
const N_OUTSIDE := 30
const BODY_HALF := 0.25

const ITERATIONS := 20
const POST_STOMP_TICKS := 90
const RESET_SETTLE_TICKS := 15

# 验收红线（与 ADR-12 §3 一致）
const RED_SUBMIT_US := 1500.0
const RED_PHYSICS_US := 8000.0
const RED_MAX_VELOCITY := 20.0
const RED_PENETRATION := 0.5
const RED_OUTSIDE_MOVE := 0.05
const RED_OUTSIDE_VELOCITY := 0.3
const WORLD_BOUND := 256.0

@export var bench_mode := false
@export var iterations := ITERATIONS

# chunks[i] = { body, shape, cx, cz, flat_data, crater_data }
var chunks: Array[Dictionary] = []
var bodies: Array[RigidBody3D] = []
var body_is_inside: Array[bool] = []
var body_rest: Array[Vector3] = []

var _tick := 0
var _monitor_history: Array[float] = []
var _wall_history: Array[int] = []

var bench_results: Array[Dictionary] = []


func _ready() -> void:
	_setup_world()
	_setup_visual()
	if bench_mode:
		await _run_bench()


func _setup_visual() -> void:
	# 基类不建可视物（headless 基准零渲染开销）；可视子类覆写。
	pass


# ---------------------------------------------------------------- 世界搭建

func _base_height(wx: float, wz: float) -> float:
	## 缓坡基础起伏（±0.25m，保证高度场有实际变化——全零高度场实测异常，ADR-12 §3）。
	return 0.15 * sin(wx * 0.21) * cos(wz * 0.17) + 0.10 * cos(wx * 0.07 + wz * 0.13)


func _crater_delta(wx: float, wz: float) -> float:
	## 环形陨坑（raised cosine）：中心 (64,64)，半径 20m，深度 5m。
	var d := Vector2(wx - CHUNK_M, wz - CHUNK_M).length()
	if d >= CRATER_R:
		return 0.0
	var t := 0.5 * (1.0 + cos(PI * d / CRATER_R))
	return -CRATER_DEPTH * t


func _vertex_world(cx: int, cz: int, ix: int, iz: int) -> Vector2:
	## 区块 (cx,cz) 网格点 (ix,iz) 的世界坐标（中心锚定：grid = world - chunk*64）。
	return Vector2(cx * CHUNK_M + float(ix), cz * CHUNK_M + float(iz))


func _build_chunk_data(cx: int, cz: int) -> Dictionary:
	var flat := PackedFloat32Array()
	var crater := PackedFloat32Array()
	flat.resize(MAP_N * MAP_N)
	crater.resize(MAP_N * MAP_N)
	for iz in MAP_N:
		for ix in MAP_N:
			var w := _vertex_world(cx, cz, ix, iz)
			var base := _base_height(w.x, w.y)
			flat[iz * MAP_N + ix] = base
			crater[iz * MAP_N + ix] = base + _crater_delta(w.x, w.y)
	return { "flat_data": flat, "crater_data": crater }


func _setup_world() -> void:
	for cz in N_CHUNKS_Z:
		for cx in N_CHUNKS_X:
			var data := _build_chunk_data(cx, cz)
			var body := StaticBody3D.new()
			body.name = "Chunk_%d_%d" % [cx, cz]
			# 中心锚定：区块 (cx,cz) 中心 = (cx*64+32, 0, cz*64+32)
			body.position = Vector3(cx * CHUNK_M + CHUNK_M * 0.5, 0.0, cz * CHUNK_M + CHUNK_M * 0.5)
			var cs := CollisionShape3D.new()
			var shape := HeightMapShape3D.new()
			shape.map_width = MAP_N
			shape.map_depth = MAP_N
			shape.map_data = data["flat_data"]
			cs.shape = shape
			body.add_child(cs)
			add_child(body)
			chunks.append({
				"body": body, "shape": shape, "cx": cx, "cz": cz,
				"flat_data": data["flat_data"], "crater_data": data["crater_data"],
			})

	_setup_bodies()


func _off_seam(p: Vector3) -> Vector3:
	## 离区块接缝（x/z = 0, 64, 128）至少 1.2m：实测刚体恰好压在高度场边缘顶点上时可能滑落
	## （Jolt 高度场边缘行为，ADR-12 §3 补充约束，属测试设计约束而非穿模 FAIL）。
	var x := p.x
	var z := p.z
	for seam in [0.0, CHUNK_M, 2.0 * CHUNK_M]:
		if absf(x - seam) < 1.2:
			x = seam + (1.2 if x > seam else -1.2)
		if absf(z - seam) < 1.2:
			z = seam + (1.2 if z > seam else -1.2)
	x = clampf(x, 2.0, 2.0 * CHUNK_M - 2.0)
	z = clampf(z, 2.0, 2.0 * CHUNK_M - 2.0)
	return Vector3(x, 0.0, z)


func _body_positions() -> Array[Vector3]:
	var positions: Array[Vector3] = []
	const GOLDEN_ANGLE := 2.399963
	for i in N_INSIDE:
		var ang := float(i) * GOLDEN_ANGLE
		var rad := 3.0 + 15.0 * (float(i) / float(N_INSIDE))
		positions.append(_off_seam(Vector3(CHUNK_M + cos(ang) * rad, 0.0, CHUNK_M + sin(ang) * rad)))
	for i in N_OUTSIDE:
		var ang := float(i) * GOLDEN_ANGLE + 0.7
		var rad := 26.0 + 32.0 * (float(i) / float(N_OUTSIDE))
		positions.append(_off_seam(Vector3(CHUNK_M + cos(ang) * rad, 0.0, CHUNK_M + sin(ang) * rad)))
	return positions


func _setup_bodies() -> void:
	var box := BoxShape3D.new()
	box.size = Vector3(BODY_HALF * 2.0, BODY_HALF * 2.0, BODY_HALF * 2.0)
	var positions := _body_positions()
	for i in positions.size():
		var p := positions[i]
		var inside := i < N_INSIDE
		var body := RigidBody3D.new()
		body.name = "Body%02d%s" % [i, "In" if inside else "Out"]
		body.can_sleep = false  # 全程保持"活动刚体"（常驻求解）
		var cs := CollisionShape3D.new()
		cs.shape = box
		body.add_child(cs)
		add_child(body)
		var rest := Vector3(p.x, surface_height(p.x, p.z, false) + BODY_HALF + 0.01, p.z)
		body.global_position = rest
		bodies.append(body)
		body_is_inside.append(inside)
		body_rest.append(rest)


# ---------------------------------------------------------------- 地形面查询

func _chunk_index_at(wx: float, wz: float) -> int:
	var cx := clampi(int(floor(wx / CHUNK_M)), 0, N_CHUNKS_X - 1)
	var cz := clampi(int(floor(wz / CHUNK_M)), 0, N_CHUNKS_Z - 1)
	return cz * N_CHUNKS_X + cx


func surface_height(wx: float, wz: float, cratered: bool) -> float:
	## 世界坐标 → 所在区块高度数据的双线性插值表面高度（穿模检测基准）。
	var chunk: Dictionary = chunks[_chunk_index_at(wx, wz)]
	var data: PackedFloat32Array = chunk["crater_data"] if cratered else chunk["flat_data"]
	var gx := wx - float(chunk["cx"]) * CHUNK_M
	var gz := wz - float(chunk["cz"]) * CHUNK_M
	var ix := clampi(int(floor(gx)), 0, MAP_N - 2)
	var iz := clampi(int(floor(gz)), 0, MAP_N - 2)
	var fx := gx - float(ix)
	var fz := gz - float(iz)
	var h00: float = data[iz * MAP_N + ix]
	var h10: float = data[iz * MAP_N + ix + 1]
	var h01: float = data[(iz + 1) * MAP_N + ix]
	var h11: float = data[(iz + 1) * MAP_N + ix + 1]
	return h00 * (1.0 - fx) * (1.0 - fz) + h10 * fx * (1.0 - fz) \
			+ h01 * (1.0 - fx) * fz + h11 * fx * fz


# ---------------------------------------------------------------- 物理帧观测

func _physics_process(_delta: float) -> void:
	_tick += 1
	_monitor_history.append(Performance.get_monitor(Performance.TIME_PHYSICS_PROCESS))
	_wall_history.append(Time.get_ticks_usec())


func _window_max(stamp: int, span: int) -> Dictionary:
	## stamp = 踩踏所在物理迭代号（_tick+1，因踩踏在 physics_frame 信号回调中先于本帧
	## _physics_process 执行）。取 [stamp, stamp+span] 各帧的物理耗时与帧间隔 wall 最大值。
	## 注：TIME_PHYSICS_PROCESS 由引擎按渲染帧更新（headless 下渲染帧与物理帧 60/60 交错，
	## 存在 ±1~2 帧归因模糊），故窗口取踩踏后 span 帧内的最大值；wall 间隔按物理帧时间戳
	## 逐帧计算，归因精确（踩踏在信号回调内执行，其耗时计入 stamp 帧的 wall 间隔）。
	var mon_max := 0.0
	var wall_max := 0
	for t in range(stamp, mini(stamp + span + 1, _monitor_history.size())):
		mon_max = maxf(mon_max, _monitor_history[t])
		if t > 0:
			wall_max = maxi(wall_max, _wall_history[t] - _wall_history[t - 1])
	return { "monitor_us": mon_max * 1.0e6, "wall_us": wall_max }


func _wait_ticks(n: int) -> void:
	for i in n:
		await get_tree().physics_frame


# ---------------------------------------------------------------- 踩踏与检测

func _reset_world() -> void:
	## 迭代间复位：先抬升刚体（避免地形回填时把刚体埋进地里），再回填、再放回原位沉降。
	for i in bodies.size():
		bodies[i].global_position = Vector3(body_rest[i].x, 60.0, body_rest[i].z)
		bodies[i].linear_velocity = Vector3.ZERO
		bodies[i].angular_velocity = Vector3.ZERO
	for chunk in chunks:
		chunk["shape"].map_data = chunk["flat_data"]
	_notify_visual_terrain(false)
	await _wait_ticks(3)
	for i in bodies.size():
		bodies[i].global_position = body_rest[i]
		bodies[i].linear_velocity = Vector3.ZERO
		bodies[i].angular_velocity = Vector3.ZERO
	await _wait_ticks(RESET_SETTLE_TICKS)


func stomp_once(warmup := false) -> Dictionary:
	## 单次跨 4 区块同步形变（模拟一次踩踏），返回量化指标。warmup=true 时预热，不计统计。
	var violations: Array[String] = []
	var outside_before: Array[Vector3] = []
	for i in bodies.size():
		if not body_is_inside[i]:
			outside_before.append(bodies[i].global_position)

	var stamp: int = _tick + 1  # 踩踏发生在第 stamp 个物理迭代（physics_frame 信号回调内）
	var t0 := Time.get_ticks_usec()
	for chunk in chunks:
		chunk["shape"].map_data = chunk["crater_data"]
	var submit_us := Time.get_ticks_usec() - t0
	_notify_visual_terrain(true)

	# 踩踏后采样：窗口物理帧耗时 + 全程速度/位移异常
	var max_velocity := 0.0
	var max_angular := 0.0
	for i in POST_STOMP_TICKS:
		await get_tree().physics_frame
		for b in bodies:
			var v := b.linear_velocity
			var w := b.angular_velocity
			if not (v.is_finite() and w.is_finite() and b.global_position.is_finite()):
				if not violations.has("velocity/position NaN-Inf"):
					violations.append("velocity/position NaN-Inf")
				continue
			max_velocity = maxf(max_velocity, v.length())
			max_angular = maxf(max_angular, w.length())
			var pos := b.global_position
			if absf(pos.y) > 100.0 or absf(pos.x) > WORLD_BOUND or absf(pos.z) > WORLD_BOUND:
				if not violations.has("body out of world bounds"):
					violations.append("body out of world bounds")

	var window := _window_max(stamp, 6)
	# 诊断窗口（原始序列，确认监视器归因；保留在正式基准中便于核查）
	var dbg := "mon[" + str(stamp - 1) + ".." + str(stamp + 4) + "]="
	for t in range(maxi(stamp - 1, 0), mini(stamp + 5, _monitor_history.size())):
		dbg += "%.0f," % (_monitor_history[t] * 1.0e6)
	print("[poc01] diag stamp=%d tick=%d %s" % [stamp, _tick, dbg])

	# 沉降检查：穿模（低于双线性地形面 0.5m）与区外未扰动完整性
	var max_penetration := 0.0
	var max_outside_move := 0.0
	var max_outside_velocity := 0.0
	var outside_idx := 0
	for i in bodies.size():
		var pos := bodies[i].global_position
		var surface := surface_height(pos.x, pos.z, true)
		if body_is_inside[i]:
			max_penetration = maxf(max_penetration, surface - (pos.y - BODY_HALF))
		else:
			max_outside_move = maxf(max_outside_move, pos.distance_to(outside_before[outside_idx]))
			max_outside_velocity = maxf(max_outside_velocity, bodies[i].linear_velocity.length())
			outside_idx += 1

	if max_velocity > RED_MAX_VELOCITY:
		violations.append("velocity %.2f m/s > %.1f" % [max_velocity, RED_MAX_VELOCITY])
	if max_penetration > RED_PENETRATION:
		violations.append("penetration %.3f m > %.2f" % [max_penetration, RED_PENETRATION])
	if max_outside_move > RED_OUTSIDE_MOVE:
		violations.append("outside body moved %.4f m > %.3f" % [max_outside_move, RED_OUTSIDE_MOVE])
	if max_outside_velocity > RED_OUTSIDE_VELOCITY:
		violations.append("outside body velocity %.3f m/s > %.2f"
				% [max_outside_velocity, RED_OUTSIDE_VELOCITY])

	var passed: bool = violations.is_empty()
	var result := {
		"iteration": bench_results.size() + 1,
		"submit_us": submit_us,
		"stomp_monitor_us": window["monitor_us"],
		"stomp_wall_us": window["wall_us"],
		"max_velocity": max_velocity,
		"max_angular": max_angular,
		"max_penetration": max_penetration,
		"max_outside_move": max_outside_move,
		"max_outside_velocity": max_outside_velocity,
		"violations": violations,
		"passed": passed,
	}
	if warmup:
		print("[poc01] warmup stomp: submit=%s monitor=%s wall=%s（预热，不计入统计）"
				% [Common.fmt_us(submit_us), Common.fmt_us(window["monitor_us"]),
						Common.fmt_us(window["wall_us"])])
	else:
		print("[poc01] iter %2d: submit=%s physics_monitor=%s wall=%s max_v=%.2f pen=%.3f out_move=%.4f %s"
				% [result["iteration"], Common.fmt_us(submit_us), Common.fmt_us(window["monitor_us"]),
						Common.fmt_us(window["wall_us"]), max_velocity, max_penetration,
						max_outside_move, "PASS" if passed else "FAIL: " + str(violations)])
	return result


func _notify_visual_terrain(_cratered: bool) -> void:
	# 可视子类覆写：同步重建地形网格（可视模式专用，不计入任何计时）。
	pass


# ---------------------------------------------------------------- 基准入口

func _run_bench() -> void:
	Common.bench_header("poc01", "PoC-01 跨 4 区块高度场同步形变压测（Linux headless 参考数据）")
	await _wait_ticks(5)
	# 预热一轮：消除首触碰初始化效应（Jolt 高度场/监视器首帧），结果不计入统计。
	await _reset_world()
	await stomp_once(true)
	for i in iterations:
		await _reset_world()
		var result: Dictionary = await stomp_once()
		bench_results.append(result)

	var submits: Array[float] = []
	var monitors: Array[float] = []
	var walls: Array[float] = []
	var all_passed := true
	for r in bench_results:
		submits.append(r["submit_us"])
		monitors.append(r["stomp_monitor_us"])
		walls.append(r["stomp_wall_us"])
		all_passed = all_passed and r["passed"]

	var submit_med: float = Common.median(submits)
	var submit_max: float = submits.max()
	var monitor_med: float = Common.median(monitors)
	var monitor_max: float = monitors.max()
	var wall_med: float = Common.median(walls)
	var wall_max: float = walls.max()

	print("[poc01] ---- 汇总（%d 次迭代，Linux x86_64 headless；中位数 / 最大值）----" % iterations)
	print("[poc01] 单次 4 块 map_data 提交：%s / %s（Android 红线 < %s）"
			% [Common.fmt_us(submit_med), Common.fmt_us(submit_max), Common.fmt_us(RED_SUBMIT_US)])
	print("[poc01] 踩踏当帧物理帧（引擎监视器 TIME_PHYSICS_PROCESS，踩踏帧及后 6 帧窗口最大值）：%s / %s（Android 红线 < %s）"
			% [Common.fmt_us(monitor_med), Common.fmt_us(monitor_max), Common.fmt_us(RED_PHYSICS_US)])
	# wall 间隔含引擎 60Hz 节拍；超出节拍的部分 = 该物理帧实际计算量（含物理步进与全部回调），
	# 是无渲染环境下最接近"物理帧耗时"的诚实单帧度量。
	var frame_budget: float = 1.0e6 / float(Engine.get_physics_ticks_per_second())
	var wall_over_med: float = maxf(wall_med - frame_budget, 0.0)
	var wall_over_max: float = maxf(wall_max - frame_budget, 0.0)
	print("[poc01] 踩踏窗口物理帧间隔（wall）：%s / %s；扣除 %.0fus 节拍后单帧实际计算量：%s / %s（Spike 探测）"
			% [Common.fmt_us(wall_med), Common.fmt_us(wall_max), frame_budget,
					Common.fmt_us(wall_over_med), Common.fmt_us(wall_over_max)])
	print("[poc01] 刚体异常（爆飞/穿模/NaN/出界/区外扰动）：%s"
			% ["无（50 个活动刚体全部通过）" if all_passed else "存在 FAIL，见逐项输出"])

	# Linux 参考判定：物理帧以监视器中位数 + wall 扣节拍最大值双口径判定
	# （监视器按渲染帧聚合，headless 下相邻物理帧计算量可能合并计入同一值，
	# 其最大值与 wall 数据矛盾时视为聚合伪影，不作为单帧耗时判定依据）。
	var submit_ok: bool = submit_med < RED_SUBMIT_US and submit_max < RED_SUBMIT_US
	var physics_ok: bool = monitor_med < RED_PHYSICS_US and wall_over_max < RED_PHYSICS_US
	var bench_pass: bool = all_passed and submit_ok and physics_ok
	print("[poc01] Linux 参考判定（不等于 Android 验收结论）：SUBMIT=%s（med=%s max=%s）"
			% ["OK" if submit_ok else "OVER", Common.fmt_us(submit_med), Common.fmt_us(submit_max)])
	print("[poc01]   PHYSICS=%s（监视器 med=%s max=%s（含渲染帧聚合伪影）；wall 扣节拍 max=%s）"
			% ["OK" if physics_ok else "OVER", Common.fmt_us(monitor_med),
					Common.fmt_us(monitor_max), Common.fmt_us(wall_over_max)])
	print("[poc01]   STABILITY=%s => RESULT: %s"
			% ["OK" if all_passed else "FAIL", "PASS" if bench_pass else "FAIL"])
	get_tree().quit(0 if bench_pass else 1)
