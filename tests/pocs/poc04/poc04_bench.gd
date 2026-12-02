extends SceneTree
## PoC-04 Linux headless 自动化基准入口（ADR-14 §4）：
##   godot --headless --path . --script res://tests/pocs/poc04/poc04_bench.gd
## 世界节点（bench_mode=true）执行四阶段基准（网格校验 / CraterStamp 计时 /
## 浮动原点平移一致性 / 相机步进重索引）并按结果 quit(0/1)。

const World = preload("res://tests/pocs/poc04/poc04_world.gd")


func _initialize() -> void:
	var world: Node3D = World.new()
	world.name = "Poc04Bench"
	world.bench_mode = true
	# 调试用：`-- --quick` 缩减采样数（快速冒烟，不出正式数据）。
	if OS.get_cmdline_user_args().has("--quick"):
		world.stamps = 3
		world.shift_pairs = 2
		world.cam_steps = 2
	root.add_child(world)
