extends SceneTree
## PoC-02 Linux headless 自动化基准入口（ADR-12 §4）：
##   godot --headless --path . --script res://tests/pocs/poc02/poc02_bench.gd
## 世界节点（bench_mode=true）执行 10 组 ±1000m 平移并断言，结束时按结果 quit(0/1)。

const World = preload("res://tests/pocs/poc02/poc02_world.gd")


func _initialize() -> void:
	var world: Node3D = World.new()
	world.name = "Poc02Bench"
	world.bench_mode = true
	# 调试用：`-- --quick` 将平移组数降为 2（快速冒烟，不出正式数据）。
	if OS.get_cmdline_user_args().has("--quick"):
		world.pairs = 2
	root.add_child(world)
