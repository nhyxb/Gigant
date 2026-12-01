extends SceneTree
## PoC-01 Linux headless 自动化基准入口（ADR-12 §4）：
##   godot --headless --path . --script res://tests/pocs/poc01/poc01_bench.gd
## 世界节点（bench_mode=true）在 _ready 中自动执行 ITERATIONS 次踩踏迭代，
## 结束时按结果 quit(0/1)。注意：Godot 退出码 0 不代表无错，须检查输出中的 ERROR/WARNING。

const World = preload("res://tests/pocs/poc01/poc01_world.gd")


func _initialize() -> void:
	var world: Node3D = World.new()
	world.name = "Poc01Bench"
	world.bench_mode = true
	# 调试用：`-- --quick` 将迭代数降为 3（快速冒烟，不出正式数据）。
	if OS.get_cmdline_user_args().has("--quick"):
		world.iterations = 3
	root.add_child(world)
