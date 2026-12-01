extends Node3D
## PoC-02（ADR-12 §3）：浮动原点 1000m 瞬时平移与物理插值重置稳定性（验证 ADR-01）。
##
## 场景：GigantFloatingOrigin（ADR-10）+ 静态地板 + 12 个刚体 + 1 个带骨骼测试节点
## （Skeleton3D 6 骨链 + BoneAttachment3D 挂方块，代码驱动正弦摆动；不做正式角色/动画）。
## 本 PoC 运行时开启物理插值（SceneTree.set_physics_interpolation_enabled(true)，不改 project.godot），
## 执行 1000 m 瞬时平移（参考点 (1000,0,0)，节点平移量 (-1000,0,0)）并触发
## reset_physics_interpolation()（由 GigantFloatingOrigin 内部完成，ADR-10 §4）。
##
## 验收红线（Linux headless 可量化项；"画面无肉眼可见抖动拉伸"以 Android 真机可视模式为唯一验收源）：
##   平移前后刚体 Δv ≤ 0.01 m/s、Δω ≤ 0.01 rad/s；后续 30 物理帧 |v| ≤ 0.5 m/s；
##   受管节点位置变化 == 平移量（容差 1e-3 m）；reset_calls == shifted_nodes == 受管节点数；
##   origin_shifted 恰好一次且 offset == (-1000,0,0)（容差 1e-6）。

const Common = preload("res://tests/pocs/poc_common.gd")

const N_BODIES := 12
const N_BONES := 6
const SHIFT_DISTANCE := 1000.0
const POST_SHIFT_TICKS := 30

const RED_DELTA_V := 0.01
const RED_DELTA_OMEGA := 0.01
const RED_POST_V := 0.5
const RED_POS_TOL := 1e-3
const RED_SIGNAL_TOL := 1e-6
const RED_SETTLE_TICKS := 15

@export var bench_mode := false
@export var pairs := 10

var manager: GigantFloatingOrigin
var floor_body: StaticBody3D
var bodies: Array[RigidBody3D] = []
var skeleton: Skeleton3D
var managed_extra: Array[Node3D] = []

var _signal_offsets: Array[Vector3] = []
var bench_results: Array[Dictionary] = []


func _ready() -> void:
	# 运行时开启物理插值（PoC-02 专属；不修改 project.godot）。
	get_tree().set_physics_interpolation_enabled(true)
	print("[poc02] physics interpolation enabled = ", get_tree().is_physics_interpolation_enabled())
	_setup_world()
	_setup_visual()
	if bench_mode:
		await _run_bench()


func _setup_visual() -> void:
	# 基类不建可视物；可视子类覆写（相机/灯光/网格/HUD）。
	pass


func _setup_world() -> void:
	manager = GigantFloatingOrigin.new()
	manager.name = "FloatingOrigin"
	add_child(manager)
	manager.origin_shifted.connect(_on_origin_shifted)

	floor_body = StaticBody3D.new()
	floor_body.name = "Floor"
	floor_body.position = Vector3.ZERO
	var floor_cs := CollisionShape3D.new()
	var floor_shape := BoxShape3D.new()
	floor_shape.size = Vector3(24.0, 1.0, 24.0)
	floor_cs.shape = floor_shape
	floor_body.add_child(floor_cs)
	add_child(floor_body)
	manager.register_node(floor_body)

	# 12 个刚体：4x3 网格散布在地板上（can_sleep=false 保持常驻求解）。
	var box := BoxShape3D.new()
	box.size = Vector3(0.5, 0.5, 0.5)
	for i in N_BODIES:
		var body := RigidBody3D.new()
		body.name = "Body%02d" % i
		body.can_sleep = false
		var cs := CollisionShape3D.new()
		cs.shape = box
		body.add_child(cs)
		var px := -7.5 + 5.0 * float(i % 4)
		var pz := -5.0 + 5.0 * float(i / 4)
		body.position = Vector3(px, 0.76, pz)
		add_child(body)
		bodies.append(body)
		manager.register_node(body)

	# 带骨骼的测试节点：6 骨垂直链 + 每骨 BoneAttachment3D 挂方块（代码驱动正弦摆动）。
	skeleton = Skeleton3D.new()
	skeleton.name = "TestSkeleton"
	skeleton.position = Vector3(9.0, 0.5, -6.0)
	for i in N_BONES:
		skeleton.add_bone("Bone%d" % i)
		if i > 0:
			skeleton.set_bone_parent(i, i - 1)
		var rest := Transform3D(Basis(), Vector3(0.0, 0.0 if i == 0 else 0.55, 0.0))
		skeleton.set_bone_rest(i, rest)
		skeleton.set_bone_pose(i, rest)
	add_child(skeleton)
	manager.register_node(skeleton)


func _process(_delta: float) -> void:
	# 骨骼正弦摆动（可视模式肉眼核查插值链路；headless 下亦运行，保持行为一致）。
	var t := Time.get_ticks_msec() * 0.001
	for i in N_BONES:
		var rot := Quaternion.from_euler(Vector3(0.0, sin(t * 1.7 + float(i) * 0.9) * 0.22, 0.0))
		skeleton.set_bone_pose_rotation(i, rot)


func _on_origin_shifted(offset: Vector3) -> void:
	_signal_offsets.append(offset)


func _managed_nodes() -> Array[Node3D]:
	var nodes := _world_nodes()
	nodes.append_array(managed_extra)
	return nodes


func _world_nodes() -> Array[Node3D]:
	## 世界对象集（地板 + 刚体 + 骨骼节点）；对照组平移只作用于该集合（相机不动以便观察）。
	var nodes: Array[Node3D] = [floor_body]
	nodes.append_array(bodies)
	nodes.append(skeleton)
	return nodes


# ---------------------------------------------------------------- 平移与断言

func shift_once(direction_x: float) -> Dictionary:
	## 经 GigantFloatingOrigin 执行 1000m 瞬时平移并断言（direction_x = ±1000）。
	var ref := Vector3(direction_x, 0.0, 0.0)
	var expected_shift := Vector3(-direction_x, 0.0, 0.0)
	var managed := _managed_nodes()
	var violations: Array[String] = []

	var before_pos: Array[Vector3] = []
	for n in managed:
		before_pos.append(n.global_position)
	var before_v: Array[Vector3] = []
	var before_w: Array[Vector3] = []
	for b in bodies:
		before_v.append(b.linear_velocity)
		before_w.append(b.angular_velocity)

	var signals_before := _signal_offsets.size()
	var t0 := Time.get_ticks_usec()
	var shifted: bool = manager.update_reference_position(ref)
	var shift_us := int(Time.get_ticks_usec() - t0)

	if not shifted:
		violations.append("update_reference_position did not trigger a shift")

	# 速度瞬变断言：纯位置平移不得注入冲量（跨调用前后采样，中间无物理步进）。
	var max_dv := 0.0
	var max_dw := 0.0
	for i in bodies.size():
		var dv: Vector3 = bodies[i].linear_velocity - before_v[i]
		var dw: Vector3 = bodies[i].angular_velocity - before_w[i]
		if not (dv.is_finite() and dw.is_finite()):
			violations.append("velocity NaN/Inf after shift")
			continue
		max_dv = maxf(max_dv, dv.length())
		max_dw = maxf(max_dw, dw.length())
	if max_dv > RED_DELTA_V:
		violations.append("delta v %.4f m/s > %.2f" % [max_dv, RED_DELTA_V])
	if max_dw > RED_DELTA_OMEGA:
		violations.append("delta omega %.4f rad/s > %.2f" % [max_dw, RED_DELTA_OMEGA])

	# 受管节点同步偏移断言。
	var max_pos_err := 0.0
	for i in managed.size():
		var expected := before_pos[i] + expected_shift
		var err: float = managed[i].global_position.distance_to(expected)
		max_pos_err = maxf(max_pos_err, err)
	if max_pos_err > RED_POS_TOL:
		violations.append("node offset error %.5f m > %.4f" % [max_pos_err, RED_POS_TOL])

	# 插值重置链路断言（ADR-10 §4）。
	var reset_calls: int = manager.get_last_reset_calls()
	if reset_calls != managed.size():
		violations.append("reset_calls %d != managed %d" % [reset_calls, managed.size()])
	var report: Dictionary = manager.get_last_shift_report()
	if int(report.get("shifted_nodes", -1)) != managed.size():
		violations.append("report shifted_nodes != managed")

	# 信号断言：恰好一次，参数为节点平移量。
	if _signal_offsets.size() - signals_before != 1:
		violations.append("origin_shifted emitted %d times (expect 1)"
				% [_signal_offsets.size() - signals_before])
	else:
		var sig: Vector3 = _signal_offsets[_signal_offsets.size() - 1]
		if sig.distance_to(expected_shift) > RED_SIGNAL_TOL:
			violations.append("signal offset %s != %s" % [str(sig), str(expected_shift)])

	# 后续帧扰动采样。
	var max_post_v := 0.0
	for i in POST_SHIFT_TICKS:
		await get_tree().physics_frame
		for b in bodies:
			var v := b.linear_velocity
			if not v.is_finite():
				if not violations.has("velocity NaN/Inf during settle"):
					violations.append("velocity NaN/Inf during settle")
				continue
			max_post_v = maxf(max_post_v, v.length())
	if max_post_v > RED_POST_V:
		violations.append("post-shift velocity %.3f m/s > %.1f" % [max_post_v, RED_POST_V])

	var passed: bool = violations.is_empty()
	var result := {
		"shift": expected_shift,
		"shift_us": shift_us,
		"max_dv": max_dv,
		"max_dw": max_dw,
		"max_pos_err": max_pos_err,
		"reset_calls": reset_calls,
		"managed": managed.size(),
		"max_post_v": max_post_v,
		"violations": violations,
		"passed": passed,
	}
	print("[poc02] shift %+.0fm: %s shift_us=%d dv=%.4f dw=%.4f pos_err=%.5f post_v=%.3f resets=%d/%d %s"
			% [direction_x, "PASS" if passed else "FAIL", shift_us, max_dv, max_dw,
					max_pos_err, max_post_v, reset_calls, managed.size(),
					"" if passed else "violations: " + str(violations)])
	return result


func manual_shift_no_reset(direction_x: float) -> void:
	## 可视模式对照组：手动平移世界对象（地板+刚体+骨骼，不含相机）但**不调用
	## reset_physics_interpolation()**，用于肉眼对比插值重置的作用（相机不动，
	## 观察物体一帧拖影/闪跳）。不经 GigantFloatingOrigin，不影响原点状态记账。
	var shift := Vector3(-direction_x, 0.0, 0.0)
	for n in _world_nodes():
		n.global_position = n.global_position + shift


# ---------------------------------------------------------------- 基准入口

func _run_bench() -> void:
	Common.bench_header("poc02", "PoC-02 浮动原点 1000m 瞬时平移稳定性（Linux headless 参考数据）")
	await _settle()
	for i in pairs:
		var r1: Dictionary = await shift_once(SHIFT_DISTANCE)
		var r2: Dictionary = await shift_once(-SHIFT_DISTANCE)
		bench_results.append(r1)
		bench_results.append(r2)
		await _settle()

	var all_passed := true
	var max_dv := 0.0
	var max_dw := 0.0
	var max_pos_err := 0.0
	var shift_times: Array[float] = []
	for r in bench_results:
		all_passed = all_passed and r["passed"]
		max_dv = maxf(max_dv, r["max_dv"])
		max_dw = maxf(max_dw, r["max_dw"])
		max_pos_err = maxf(max_pos_err, r["max_pos_err"])
		shift_times.append(r["shift_us"])

	print("[poc02] ---- 汇总（%d 次平移，Linux x86_64 headless）----" % bench_results.size())
	print("[poc02] 平移执行耗时（C++ 遍历 %d 受管节点 + 插值重置）：%s / %s"
			% [_managed_nodes().size(), Common.fmt_us(Common.median(shift_times)),
					Common.fmt_us(shift_times.max())])
	print("[poc02] 最大速度瞬变：dv=%.5f m/s dw=%.5f rad/s（红线 ≤ %.2f / %.2f）"
			% [max_dv, max_dw, RED_DELTA_V, RED_DELTA_OMEGA])
	print("[poc02] 最大节点偏移误差：%.6f m（红线 ≤ %.4f）" % [max_pos_err, RED_POS_TOL])
	print("[poc02] 结果：%s" % ("PASS（全部 %d 次平移通过）" % bench_results.size()
			if all_passed else "FAIL（见逐项输出）"))
	print("[poc02] RESULT: %s" % ("PASS" if all_passed else "FAIL"))
	get_tree().quit(0 if all_passed else 1)


func _settle() -> void:
	for i in RED_SETTLE_TICKS:
		await get_tree().physics_frame
