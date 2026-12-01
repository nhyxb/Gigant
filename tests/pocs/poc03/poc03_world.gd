extends Node3D
## PoC-03（ADR-12 §3 / ADR-13）：MultiMesh 密集数组尾部交换吞吐（验证 ADR-03）。
##
## 场景：1 个 MultiMesh（容量 1200，TRANSFORM_3D）填满 1200 实例；
## 单帧（单次 GigantMultiMeshPool.remove_batch 调用）移除 60 个逻辑实例。
## 核心算法在 C++（src/gigant_multimesh.{h,cpp}，ADR-13）：
##   尾部交换 + 双向映射维护 + 可观测计数（transform_updates / visible_count_updates /
##   buffer_uploads）。
##
## 验收红线：
##   单批移除耗时 < 0.2 ms（C++ steady_clock + GDScript 侧交叉核对）；
##   零全量重传（生命周期 buffer_uploads == 0；每批 transform_updates 增量 ≤ 移除数，
##   远小于全量级写入）；映射 100% 正确（verify_mapping 每批前后全量双向校验）。

const Common = preload("res://tests/pocs/poc_common.gd")

const CAPACITY := 1200
const BATCH_SIZE := 60
const GRID_COLS := 40
const ID_BASE := 100000000
const RNG_SEED := 20260101

const RED_BATCH_US := 200.0

@export var bench_mode := false
@export var drains := 3

var pool: GigantMultiMeshPool
var multimesh: MultiMesh
var mm_instance: MultiMeshInstance3D
var _active_ids: Array[int] = []
var bench_results: Array[Dictionary] = []


func _ready() -> void:
	_setup_world()
	_setup_visual()
	if bench_mode:
		await _run_bench()


func _setup_visual() -> void:
	# 基类只建 MultiMesh 数据（dummy RS 下亦有效）；可视子类补相机/灯光/HUD。
	pass


func _setup_world() -> void:
	pool = GigantMultiMeshPool.new()
	multimesh = MultiMesh.new()
	var box := BoxMesh.new()
	box.size = Vector3(0.8, 0.8, 0.8)
	multimesh.mesh = box
	mm_instance = MultiMeshInstance3D.new()
	mm_instance.multimesh = multimesh
	add_child(mm_instance)
	if not pool.attach(multimesh, CAPACITY):
		push_error("[poc03] pool.attach failed")
		return
	fill()


func fill() -> void:
	## 填满 1200 实例（逻辑 ID = ID_BASE + i，40x30 网格布局）。
	## pool.reset() 软复位（保留缓冲容量，不重分配/不重传），再逐实例追加。
	pool.reset()
	_active_ids.clear()
	for i in CAPACITY:
		var id: int = ID_BASE + i
		var col := i % GRID_COLS
		var row := i / GRID_COLS
		var pos := Vector3((float(col) - 19.5) * 1.2, 0.4, (float(row) - 14.5) * 1.2)
		if not pool.add_instance(id, Transform3D(Basis(), pos)):
			push_error("[poc03] add_instance(%d) failed" % id)
			return
		_active_ids.append(id)


func remove_batch_once(index: int) -> Dictionary:
	## 单帧移除 60 个（确定性抽样，无重复），返回量化指标并断言映射一致性。
	var violations: Array[String] = []
	var rng := RandomNumberGenerator.new()
	rng.seed = RNG_SEED + index

	# 移除前全量校验 + 计数快照。
	var before_verify: Dictionary = pool.verify_mapping()
	if not before_verify["consistent"]:
		violations.append("verify before batch: " + str(before_verify["errors"]))
	var metrics_before: Dictionary = pool.get_metrics()
	if int(metrics_before["buffer_uploads"]) != 0:
		violations.append("buffer_uploads != 0 before batch")
	if _active_ids.size() != int(pool.get_active_count()):
		violations.append("gd mirror size %d != pool active %d"
				% [_active_ids.size(), int(pool.get_active_count())])

	# 确定性抽样 60 个（无重复）。
	var candidates := _active_ids.duplicate()
	var chosen: Array[int] = []
	for i in mini(BATCH_SIZE, candidates.size()):
		var pick := rng.randi_range(0, candidates.size() - 1)
		chosen.append(candidates[pick])
		candidates.remove_at(pick)

	# 单帧批量移除：C++ 侧计时 + GDScript 侧交叉核对。
	var t0 := Time.get_ticks_usec()
	var result: Dictionary = pool.remove_batch(chosen)
	var gd_elapsed_us := int(Time.get_ticks_usec() - t0)
	var cpp_elapsed_us := int(result["elapsed_usec"])
	var removed: int = result["removed"]

	if removed != chosen.size():
		violations.append("removed %d != %d" % [removed, chosen.size()])

	# 从 GDScript 镜像同步移除，并核对活跃数。
	for id in chosen:
		_active_ids.erase(id)
	if _active_ids.size() != int(pool.get_active_count()):
		violations.append("post-batch mirror size %d != pool active %d"
				% [_active_ids.size(), int(pool.get_active_count())])

	# 零全量重传断言：计数增量。
	var metrics_after: Dictionary = pool.get_metrics()
	var d_transform: int = int(metrics_after["transform_updates"]) - int(metrics_before["transform_updates"])
	var d_visible: int = int(metrics_after["visible_count_updates"]) - int(metrics_before["visible_count_updates"])
	if int(metrics_after["buffer_uploads"]) != 0:
		violations.append("buffer_uploads %d != 0 after batch"
				% [int(metrics_after["buffer_uploads"])])
	if d_transform > removed:
		violations.append("transform updates %d > removed %d (full re-upload signature)"
				% [d_transform, removed])
	if d_visible != removed:
		violations.append("visible count updates %d != removed %d" % [d_visible, removed])

	# 移除后全量校验 + 抽样双向查询闭环。
	var after_verify: Dictionary = pool.verify_mapping()
	if not after_verify["consistent"]:
		violations.append("verify after batch: " + str(after_verify["errors"]))
	elif int(after_verify["checked_pairs"]) != int(pool.get_active_count()):
		violations.append("checked pairs %d != active %d"
				% [int(after_verify["checked_pairs"]), int(pool.get_active_count())])
	if int(multimesh.get_visible_instance_count()) != int(pool.get_active_count()):
		violations.append("multimesh visible %d != pool active %d"
				% [multimesh.get_visible_instance_count(), int(pool.get_active_count())])
	var probe_count := mini(10, _active_ids.size())
	for i in probe_count:
		var id: int = _active_ids[i]
		var idx: int = pool.get_instance_index(id)
		if idx < 0 or pool.get_logical_id_at(idx) != id:
			violations.append("bidirectional probe failed for id %d" % id)
			break

	var passed: bool = violations.is_empty()
	var timing_ok: bool = cpp_elapsed_us < RED_BATCH_US and gd_elapsed_us < RED_BATCH_US * 2.0
	var record := {
		"batch": index,
		"removed": removed,
		"cpp_us": cpp_elapsed_us,
		"gd_us": gd_elapsed_us,
		"delta_transform_updates": d_transform,
		"delta_visible_updates": d_visible,
		"buffer_uploads": int(metrics_after["buffer_uploads"]),
		"active": int(pool.get_active_count()),
		"violations": violations,
		"timing_ok": timing_ok,
		"passed": passed,
	}
	print("[poc03] batch %2d: removed=%d cpp=%s gd=%s updates=%d/%d buffer_uploads=%d active=%d %s"
			% [index, removed, Common.fmt_us(cpp_elapsed_us), Common.fmt_us(gd_elapsed_us),
					d_transform, d_visible, int(metrics_after["buffer_uploads"]),
					int(pool.get_active_count()),
					"PASS" if (passed and timing_ok) else "FAIL: " + str(violations)])
	return record


func _run_bench() -> void:
	Common.bench_header("poc03", "PoC-03 MultiMesh 密集数组尾部交换吞吐（Linux headless 参考数据）")
	var batch_index := 0
	var all_passed := true
	var all_timing := true
	for d in drains:
		fill()
		while pool.get_active_count() > 0:
			var record: Dictionary = remove_batch_once(batch_index)
			bench_results.append(record)
			all_passed = all_passed and record["passed"]
			all_timing = all_timing and record["timing_ok"]
			batch_index += 1

	var cpp_times: Array[float] = []
	var gd_times: Array[float] = []
	for r in bench_results:
		cpp_times.append(r["cpp_us"])
		gd_times.append(r["gd_us"])

	print("[poc03] ---- 汇总（%d 批移除，Linux x86_64 headless；中位数 / 最大值）----"
			% bench_results.size())
	print("[poc03] 单批移除 60 实例（C++ steady_clock，含 RS 应用调用）：%s / %s（红线 < %s）"
			% [Common.fmt_us(Common.median(cpp_times)), Common.fmt_us(cpp_times.max()),
					Common.fmt_us(RED_BATCH_US)])
	print("[poc03] 单批移除 60 实例（GDScript 侧 wall 交叉核对）：%s / %s"
			% [Common.fmt_us(Common.median(gd_times)), Common.fmt_us(gd_times.max())])
	var metrics: Dictionary = pool.get_metrics()
	print("[poc03] 生命周期计数：adds=%d removals=%d transform_updates=%d visible_updates=%d buffer_uploads=%d（恒 0 = 零全量重传）"
			% [int(metrics["adds"]), int(metrics["removals"]), int(metrics["transform_updates"]),
					int(metrics["visible_count_updates"]), int(metrics["buffer_uploads"])])
	var final_verify: Dictionary = pool.verify_mapping()
	print("[poc03] 终态映射校验：consistent=%s pairs=%s active=%d"
			% [final_verify["consistent"], str(final_verify["checked_pairs"]),
					int(pool.get_active_count())])
	var bench_pass: bool = all_passed and all_timing and int(metrics["buffer_uploads"]) == 0 \
			and bool(final_verify["consistent"])
	print("[poc03] Linux 参考判定（不等于 Android 验收结论）：TIMING=%s MAPPING=%s REUPLOAD=%s => %s"
			% ["OK" if all_timing else "OVER",
					"OK" if all_passed else "FAIL",
					"ZERO" if int(metrics["buffer_uploads"]) == 0 else "NONZERO",
					"PASS" if bench_pass else "FAIL"])
	print("[poc03] RESULT: %s" % ("PASS" if bench_pass else "FAIL"))
	get_tree().quit(0 if bench_pass else 1)
