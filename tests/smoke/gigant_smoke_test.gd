extends SceneTree
## Gigant 阶段 1 冒烟测试（GDExtension 加载 / 注册 / SceneTree 数据交互）
##
## 运行：
##   godot --headless --path . --script res://tests/smoke/gigant_smoke_test.gd
## 退出码：0 = 全部通过，1 = 存在失败项（便于 CI / shell 判定）。
## 本脚本只验证 C++ 扩展通路，不涉及任何游戏玩法（对齐 AGENTS.md §4）。

const PROBE_CLASS := "GigantTestNode"

var _failures: PackedStringArray = PackedStringArray()
var _signal_report: Dictionary = {}
var _signal_node_count: int = -1
var _probe: Variant = null
var _finished: bool = false


func _initialize() -> void:
	print("[smoke] Gigant GDExtension smoke test")


func _process(_delta: float) -> bool:
	# SceneTree 的 root 在首个迭代前尚未完全入树，因此断言统一放在首帧执行。
	if _finished:
		return true
	_finished = true

	_check_class_registered()
	if _failures.is_empty():
		_check_probe_instance()
	if _failures.is_empty():
		_check_batch_nodes()
	_finish()
	return true


func _check_class_registered() -> void:
	if not ClassDB.class_exists(PROBE_CLASS):
		_expect(false, "ClassDB 已注册 %s" % PROBE_CLASS)
		return
	_expect(true, "ClassDB 已注册 %s" % PROBE_CLASS)
	_expect(ClassDB.is_parent_class(PROBE_CLASS, "Node3D"), "%s 继承 Node3D" % PROBE_CLASS)
	_expect(ClassDB.can_instantiate(PROBE_CLASS), "%s 可实例化" % PROBE_CLASS)


func _check_probe_instance() -> void:
	_probe = ClassDB.instantiate(PROBE_CLASS)
	_expect(_probe != null, "实例化 %s 成功" % PROBE_CLASS)
	if _probe == null:
		return

	# 1) 纯 C++ 调用通路
	_expect(_probe.ping(41) == 42, "C++ 方法 ping(41) 返回 42")

	# 2) 属性读写通路
	_probe.probe_label = "smoke"
	_expect(_probe.probe_label == "smoke", "C++ 导出属性 probe_label 可读写")

	# 3) 挂进 SceneTree，验证 C++ 侧读取场景数据的通路
	root.add_child(_probe)
	_expect(_probe.is_inside_tree(), "C++ 节点挂入 SceneTree")
	_expect(_probe.get_parent() == root, "C++ 节点父级为 SceneTree.root")

	# 4) C++ 侧读取引擎与场景树数据
	var report: Dictionary = _probe.describe_scene_tree()
	print("[smoke] C++ report = ", report)
	for key in ["engine_version", "project_name", "physics_engine", "rendering_method",
			"rendering_method_mobile", "scene_root_name", "node_count", "in_tree"]:
		_expect(report.has(key), "C++ report 含字段 %s" % key)

	_expect(bool(report.get("in_tree", false)), "C++ 侧 in_tree 为 true")
	_expect(int(report.get("node_count", -1)) == get_node_count(),
			"C++ 侧 node_count 与 SceneTree 一致（%s == %s）" % [report.get("node_count", -1), get_node_count()])
	_expect(str(report.get("scene_root_name", "")) == String(root.name),
			"C++ 侧 scene_root_name 与 SceneTree.root 一致")
	_expect(str(report.get("physics_engine", "")) == "Jolt Physics", "C++ 侧读到 Jolt Physics")
	_expect(str(report.get("rendering_method", "")) == "forward_plus", "C++ 侧读到 forward_plus")
	_expect(str(report.get("rendering_method_mobile", "")) == "mobile", "C++ 侧读到 rendering_method.mobile")

	# 5) 信号通路
	_probe.self_check_finished.connect(_on_self_check_finished)
	var counted: int = _probe.run_self_check()
	_expect(counted == get_node_count(), "run_self_check 返回当前节点数")
	_expect(_signal_node_count == counted, "self_check_finished 信号携带正确 node_count")
	_expect(_signal_report.has("class"), "self_check_finished 信号携带 report")


func _check_batch_nodes() -> void:
	# 批量实例化并挂载，确认 C++ 节点可正常参与场景树生命周期与按名查找。
	var count: int = 8
	for i in count:
		var probe_cpp: Variant = ClassDB.instantiate(PROBE_CLASS)
		probe_cpp.name = "SmokeProbe%d" % i
		probe_cpp.probe_label = "batch-%d" % i
		root.add_child(probe_cpp)
	_expect(get_node_count() >= count, "批量挂载 %d 个 C++ 节点" % count)

	var probe_cpp: Variant = root.get_node_or_null("SmokeProbe0")
	_expect(probe_cpp != null, "按名取回 C++ 节点")
	if probe_cpp != null:
		_expect(str(probe_cpp.probe_label) == "batch-0", "C++ 节点属性在场景树中保持")
		_expect(int(probe_cpp.describe_scene_tree().get("child_count", -1)) == 0, "C++ 节点子节点数正确")

	for child in root.get_children():
		if String(child.name).begins_with("SmokeProbe"):
			root.remove_child(child)
			child.free()


func _on_self_check_finished(node_count: int, report: Dictionary) -> void:
	_signal_node_count = node_count
	_signal_report = report


func _expect(condition: bool, message: String) -> void:
	if condition:
		print("[smoke] PASS: ", message)
	else:
		_failures.append(message)
		printerr("[smoke] FAIL: ", message)


func _finish() -> void:
	if _failures.is_empty():
		print("[smoke] RESULT: PASS")
		quit(0)
	else:
		print("[smoke] RESULT: FAIL (%d)" % _failures.size())
		for failure in _failures:
			print("[smoke]   - ", failure)
		quit(1)
