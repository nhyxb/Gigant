extends SceneTree
## Gigant 阶段 1 第二步：浮动原点管理器断言测试（ADR-10 / ADR-01）
##
## 运行：
##   godot --headless --path . --script res://tests/smoke/gigant_origin_test.gd
## 退出码：0 = PASS，1 = FAIL。
## 覆盖：低于阈值不触发、超过阈值触发平移、受管节点同步偏移、
## reset_physics_interpolation() 调用计数、origin_shifted 信号参数、
## 注册/注销/失效节点清理、跨 int32 原点。不做 PoC-02 实机实验（对齐 AGENTS.md §4）。

var _failures: PackedStringArray = PackedStringArray()
var _finished: bool = false
var _signal_offsets: Array = []
var _cleanup: Array = []


func _initialize() -> void:
	print("[origin] Gigant floating origin test")


func _process(_delta: float) -> bool:
	if _finished:
		return true
	_finished = true

	_check_registration_and_defaults()
	_check_origin_normalization()
	_check_below_threshold()
	_check_shift_and_resets()
	_check_second_shift()
	_check_unregister()
	_check_freed_node_cleanup()
	_check_cross_int32_origin()
	_finish()
	return true


func _check_registration_and_defaults() -> void:
	_expect(ClassDB.class_exists("GigantFloatingOrigin"), "ClassDB 已注册 GigantFloatingOrigin")
	var manager := GigantFloatingOrigin.new()
	_expect(absf(manager.shift_threshold - 512.0) < 1e-6, "默认触发阈值为 512 m")
	root.add_child(manager)
	_cleanup.append(manager)


func _check_origin_normalization() -> void:
	# set_origin_global 会按 ADR-08 规范化偏移
	var manager := GigantFloatingOrigin.new()
	manager.set_origin_global(0, 0, Vector3(-1.5, 0.0, 0.0))
	_expect(manager.get_origin_chunk_x() == -1, "set_origin_global 负偏移进位到区块 -1")
	_expect(absf(manager.get_origin_offset().x - 62.5) < 1e-6, "set_origin_global 偏移规范化到 [0,64)")
	manager.free()


func _check_below_threshold() -> void:
	var manager: GigantFloatingOrigin = _cleanup[0]
	var node := Node3D.new()
	node.name = "BelowThresholdNode"
	node.position = Vector3(100.0, 2.0, 100.0)
	root.add_child(node)
	_cleanup.append(node)
	_expect(manager.register_node(node), "受管节点注册成功")

	var shifted: bool = manager.update_reference_position(Vector3(100.0, 2.0, 100.0))
	_expect(shifted == false, "141 m < 512 m 不触发平移")
	_expect(manager.get_shift_count() == 0, "低于阈值 shift_count 不变")
	_expect(node.position == Vector3(100.0, 2.0, 100.0), "低于阈值受管节点位置不变")

	var report: Dictionary = manager.get_last_shift_report()
	_expect(report["applied"] == false, "低于阈值报告 applied=false")
	_expect(absf(float(report["distance"]) - 141.4213562373095) < 1e-3, "报告 distance 为参考点水平距离")


func _check_shift_and_resets() -> void:
	var manager: GigantFloatingOrigin = _cleanup[0]
	manager.origin_shifted.connect(_on_origin_shifted)

	var shifted: bool = manager.update_reference_position(Vector3(600.0, 5.0, 0.0))
	_expect(shifted == true, "600 m > 512 m 触发平移")
	_expect(manager.get_shift_count() == 1, "触发后 shift_count == 1")

	# 受管节点同步反向平移：(-600, 0, 0)
	var node: Node3D = _cleanup[1]
	_expect(_vec3_eq(node.position, Vector3(-500.0, 2.0, 100.0), 1e-4), "受管节点按 -(600,0,0) 平移")

	# reset_physics_interpolation 调用链路可观测：1 个有效受管节点 → 1 次调用
	_expect(manager.get_last_reset_calls() == 1, "平移当帧调用 1 次 reset_physics_interpolation")
	_expect(manager.get_total_reset_calls() == 1, "累计插值重置调用 == 1")

	var report: Dictionary = manager.get_last_shift_report()
	_expect(report["applied"] == true, "报告 applied=true")
	_expect(_vec3_eq(report["offset"], Vector3(-600.0, 0.0, 0.0), 1e-6), "报告 offset 为节点平移量")
	_expect(int(report["shifted_nodes"]) == 1 and int(report["reset_calls"]) == 1,
			"报告 shifted_nodes / reset_calls 计数正确")

	# 原点前进到参考点：600 m → chunk 9（576 m）+ 偏移 24 m
	_expect(manager.get_origin_chunk_x() == 9, "原点前进到参考点区块（chunk_x == 9）")
	_expect(manager.get_origin_chunk_z() == 0, "原点 chunk_z 不变")
	_expect(absf(manager.get_origin_offset().x - 24.0) < 1e-6, "原点偏移 == 24 m")
	_expect(absf(manager.get_origin_offset().y) < 1e-6, "Y 不参与平移（原点高度不变）")

	# 信号参数：offset == 施加给节点的平移量，发射一次
	_expect(_signal_offsets.size() == 1, "origin_shifted 信号发射一次")
	if _signal_offsets.size() == 1:
		_expect(_vec3_eq(_signal_offsets[0], Vector3(-600.0, 0.0, 0.0), 1e-6), "信号 offset 参数正确")

	# 参考点全局位置在平移后应为局部零点
	var local: Vector3 = manager.local_from_global(9, 0, Vector3(24.0, 0.0, 0.0))
	_expect(_vec3_eq(local, Vector3(0.0, 0.0, 0.0), 1e-4), "参考点回到局部 (0,0,0)")
	var global: Dictionary = manager.global_from_local(Vector3(0.0, 0.0, 0.0))
	_expect(int(global["chunk_x"]) == 9 and absf(float(global["offset"].x) - 24.0) < 1e-4,
			"global_from_local 与原点状态一致")

	# 距离 0 不再触发
	_expect(manager.update_reference_position(Vector3(0.0, 0.0, 0.0)) == false, "回到零点后距离 0 不触发")


func _check_second_shift() -> void:
	var manager: GigantFloatingOrigin = _cleanup[0]
	var node1: Node3D = _cleanup[1]

	var node2 := Node3D.new()
	node2.name = "SecondNode"
	node2.position = Vector3(-30.0, 0.0, 700.0)
	root.add_child(node2)
	_cleanup.append(node2)
	_expect(manager.register_node(node2), "第二个受管节点注册成功")
	_expect(manager.get_managed_node_count() == 2, "受管节点计数 == 2")

	# 重复注册被拒绝
	_expect(manager.register_node(node1) == false, "重复注册被拒绝")

	var shifted: bool = manager.update_reference_position(Vector3(0.0, 0.0, 520.0))
	_expect(shifted == true, "520 m > 512 m 再次触发")
	_expect(manager.get_shift_count() == 2, "shift_count == 2")
	_expect(_vec3_eq(node1.position, Vector3(-500.0, 2.0, -420.0), 1e-4), "节点 1 累计平移正确")
	_expect(_vec3_eq(node2.position, Vector3(-30.0, 0.0, 180.0), 1e-4), "节点 2 同步平移正确")
	_expect(manager.get_last_reset_calls() == 2, "2 个受管节点 → 2 次插值重置")
	_expect(manager.get_total_reset_calls() == 3, "累计插值重置 == 3")
	_expect(manager.get_origin_chunk_z() == 8 and absf(manager.get_origin_offset().z - 8.0) < 1e-6,
			"原点 Z 前进 520 m → chunk 8 + 偏移 8")
	_expect(manager.get_origin_chunk_x() == 9, "原点 X 保持 chunk 9")
	_expect(_signal_offsets.size() == 2, "信号累计发射 2 次")
	if _signal_offsets.size() == 2:
		_expect(_vec3_eq(_signal_offsets[1], Vector3(0.0, 0.0, -520.0), 1e-6), "第二次信号 offset 正确")


func _check_unregister() -> void:
	var manager: GigantFloatingOrigin = _cleanup[0]
	var node1: Node3D = _cleanup[1]
	var node2: Node3D = _cleanup[2]

	_expect(manager.unregister_node(node2), "注销受管节点成功")
	_expect(manager.get_managed_node_count() == 1, "注销后计数 == 1")
	_expect(manager.unregister_node(node2) == false, "重复注销返回 false")

	var shifted: bool = manager.update_reference_position(Vector3(-520.0, 0.0, 0.0))
	_expect(shifted == true, "520 m 触发第三次平移")
	_expect(manager.get_last_reset_calls() == 1, "注销后仅 1 个节点 → 1 次插值重置")
	_expect(_vec3_eq(node1.position, Vector3(20.0, 2.0, -420.0), 1e-4), "剩余节点平移正确")
	_expect(manager.get_origin_chunk_x() == 1 and absf(manager.get_origin_offset().x - 16.0) < 1e-6,
			"原点 X 反向前进 520 m → chunk 1 + 偏移 16")

	var managed: Array = manager.get_managed_nodes()
	_expect(managed.size() == 1 and managed[0] == node1, "受管节点列表可查询且内容正确")


func _check_freed_node_cleanup() -> void:
	var manager: GigantFloatingOrigin = _cleanup[0]

	var doomed := Node3D.new()
	doomed.name = "DoomedNode"
	doomed.position = Vector3.ZERO
	root.add_child(doomed)
	_expect(manager.register_node(doomed), "临时节点注册成功")
	doomed.free()  # 直接释放，模拟失效受管节点

	var shifted: bool = manager.update_reference_position(Vector3(600.0, 0.0, 0.0))
	_expect(shifted == true, "600 m 触发第四次平移")
	_expect(int(manager.get_last_shift_report()["shifted_nodes"]) == 1,
			"失效节点被跳过（仅平移 1 个有效节点）")
	_expect(manager.get_managed_node_count() == 1, "失效节点自动从受管列表移除")


func _check_cross_int32_origin() -> void:
	# 原点位于超出 int32 的区块索引上，触发平移的 int64 运算仍正确
	var manager := GigantFloatingOrigin.new()
	root.add_child(manager)
	_cleanup.append(manager)

	var big: int = 2147483648  # 2^31
	manager.set_origin_global(big, -big - 1, Vector3(1.5, 0.0, 2.5))
	var node := Node3D.new()
	node.name = "BigOriginNode"
	root.add_child(node)
	_cleanup.append(node)
	_expect(manager.register_node(node), "跨 int32 原点场景注册成功")

	var shifted: bool = manager.update_reference_position(Vector3(600.0, 0.0, 0.0))
	_expect(shifted == true, "跨 int32 原点触发平移")
	_expect(manager.get_origin_chunk_x() == big + 9,
			"原点区块 int64 加法跨 int32 正确（2^31 + 9）")
	_expect(absf(manager.get_origin_offset().x - 25.5) < 1e-6,
			"跨 int32 原点偏移 == 25.5（初始 1.5 + 600 − 9×64）")
	_expect(_vec3_eq(node.position, Vector3(-600.0, 0.0, 0.0), 1e-4), "跨 int32 原点场景节点平移正确")
	_expect(manager.get_last_reset_calls() == 1, "跨 int32 原点插值重置调用 1 次")

	var local: Vector3 = manager.local_from_global(big + 9, -big - 1, Vector3(25.5, 0.0, 2.5))
	_expect(_vec3_eq(local, Vector3(0.0, 0.0, 0.0), 1e-4), "跨 int32 原点参考点回到局部零点")


func _on_origin_shifted(offset: Vector3) -> void:
	_signal_offsets.append(offset)


func _vec3_eq(a: Vector3, b: Vector3, tol: float) -> bool:
	return absf(a.x - b.x) <= tol and absf(a.y - b.y) <= tol and absf(a.z - b.z) <= tol


func _expect(condition: bool, message: String) -> void:
	if condition:
		print("[origin] PASS: ", message)
	else:
		_failures.append(message)
		printerr("[origin] FAIL: ", message)


func _finish() -> void:
	# 清理挂到 root 的节点，避免残留告警
	for node in _cleanup:
		if is_instance_valid(node) and node.get_parent() == root:
			root.remove_child(node)
		if is_instance_valid(node):
			node.free()

	if _failures.is_empty():
		print("[origin] RESULT: PASS")
		quit(0)
	else:
		print("[origin] RESULT: FAIL (%d)" % _failures.size())
		for failure in _failures:
			print("[origin]   - ", failure)
		quit(1)
