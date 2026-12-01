extends Node3D
## 阶段 1 主场景冒烟胶水脚本。
## 仅验证 C++ GDExtension 节点在真实 SceneTree 中的注册与数据交互，
## 不包含任何游戏玩法逻辑（对齐 AGENTS.md §4）。

@onready var _probe: Variant = get_node("CppProbe")


func _ready() -> void:
	_probe.self_check_finished.connect(_on_probe_self_check_finished)
	var counted: int = _probe.run_self_check()
	print("[gigant] main scene C++ probe: node_count=%d ping(1)=%d" % [counted, _probe.ping(1)])
	var report: Dictionary = _probe.describe_scene_tree()
	for key in report:
		print("[gigant]   %s = %s" % [key, report[key]])


func _on_probe_self_check_finished(node_count: int, report: Dictionary) -> void:
	print("[gigant] signal self_check_finished: node_count=%d engine=%s"
			% [node_count, report.get("engine_version", "unknown")])
