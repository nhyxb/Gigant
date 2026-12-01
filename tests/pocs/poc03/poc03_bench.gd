extends SceneTree
## PoC-03 Linux headless 自动化基准入口（ADR-12 §4）：
##   godot --headless --path . --script res://tests/pocs/poc03/poc03_bench.gd
## 世界节点（bench_mode=true）执行 3 轮排空（60 批移除）并断言，结束时按结果 quit(0/1)。

const World = preload("res://tests/pocs/poc03/poc03_world.gd")


func _initialize() -> void:
	var world: Node3D = World.new()
	world.name = "Poc03Bench"
	world.bench_mode = true
	# 调试用：`-- --quick` 只跑 1 轮排空（快速冒烟，不出正式数据）。
	if OS.get_cmdline_user_args().has("--quick"):
		world.drains = 1
	root.add_child(world)
