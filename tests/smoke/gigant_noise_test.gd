extends SceneTree
## Gigant 阶段 1 第二步：确定性整数格点哈希噪声断言测试（ADR-09）
##
## 运行：
##   godot --headless --path . --script res://tests/smoke/gigant_noise_test.gd
## 退出码：0 = PASS，1 = FAIL。
## 覆盖：同一输入重复采样一致、算法版本号隔离、跨区块/跨距采样一致、
## 输出范围、大坐标（跨 int32）确定性。不做 PoC 实验（对齐 AGENTS.md §4）。

var _failures: PackedStringArray = PackedStringArray()
var _finished: bool = false


func _initialize() -> void:
	print("[noise] Gigant lattice noise test")


func _process(_delta: float) -> bool:
	if _finished:
		return true
	_finished = true

	_check_registration()
	_check_determinism()
	_check_version_isolation()
	_check_sample_consistency()
	_check_cross_representation()
	_check_range()
	_check_big_coordinates()
	_check_seed_isolation()
	_finish()
	return true


func _check_registration() -> void:
	_expect(ClassDB.class_exists("GigantLatticeNoise"), "ClassDB 已注册 GigantLatticeNoise")
	var noise := GigantLatticeNoise.new()
	_expect(noise.get_algorithm_version() == 1, "默认算法版本号为 1")


func _check_determinism() -> void:
	var noise := GigantLatticeNoise.new()
	noise.world_seed = 12345

	var a: float = noise.sample_2d(5, 7, 0.3, 0.7)
	var b: float = noise.sample_2d(5, 7, 0.3, 0.7)
	_expect(a == b, "同一输入重复采样结果一致（sample_2d）")

	var c: float = noise.lattice_value_2d(1000000, -2000000)
	var d: float = noise.lattice_value_2d(1000000, -2000000)
	_expect(c == d, "同一输入重复采样结果一致（lattice_value_2d）")

	# 新实例 + 同一 seed + 同一版本 → 按位一致
	var other := GigantLatticeNoise.new()
	other.world_seed = 12345
	_expect(other.sample_2d(5, 7, 0.3, 0.7) == a, "跨实例同 seed/版本输出一致")
	_expect(other.lattice_value_2d(1000000, -2000000) == c, "跨实例格点哈希一致")


func _check_version_isolation() -> void:
	var noise := GigantLatticeNoise.new()
	noise.world_seed = 42

	var v1_samples: Array = []
	for i in range(-2, 3):
		for j in range(-2, 3):
			v1_samples.append(noise.lattice_value_2d(i, j))

	noise.algorithm_version = 2
	var all_differ: bool = true
	var index: int = 0
	for i in range(-2, 3):
		for j in range(-2, 3):
			if noise.lattice_value_2d(i, j) == v1_samples[index]:
				all_differ = false
			index += 1
	_expect(all_differ, "同一输入不同版本号输出全部不同（5×5 格点）")

	# 版本隔离对插值采样同样成立
	noise.algorithm_version = 1
	var s1: float = noise.sample_2d(11, -13, 0.25, 0.75)
	noise.algorithm_version = 2
	var s2: float = noise.sample_2d(11, -13, 0.25, 0.75)
	_expect(s1 != s2, "版本隔离对插值采样成立")


func _check_sample_consistency() -> void:
	var noise := GigantLatticeNoise.new()
	noise.world_seed = 777

	# frac = (0, 0) 的采样值应与该格点哈希值按位一致（插值退化为角点）
	for cell in [[0, 0], [-9, 14], [12345, -67890]]:
		var lattice: float = noise.lattice_value_2d(cell[0], cell[1])
		var sampled: float = noise.sample_2d(cell[0], cell[1], 0.0, 0.0)
		_expect(lattice == sampled, "frac=(0,0) 采样退化为格点值 %s" % str(cell))


func _check_cross_representation() -> void:
	var noise := GigantLatticeNoise.new()
	noise.world_seed = 2024

	# 同一世界点（x = 63.5 m）的三种 (chunk, offset) 表示 → 输出按位一致
	var a: float = noise.sample_global_2d(0, 0, 63.5, 0.25, 8.0)
	var b: float = noise.sample_global_2d(1, 0, -0.5, 0.25, 8.0)
	var c: float = noise.sample_global_2d(-1, 0, 127.5, 0.25, 8.0)
	_expect(a == b, "跨区块表示 (0,-0.5) 与 (1,63.5) 采样按位一致")
	_expect(a == c, "跨区块表示 (-1,127.5) 采样按位一致")
	_expect(noise.sample_global_2d(0, 0, 63.5, 0.25, 8.0) == a, "重复调用结果一致")

	# 与「格点换算 + 直接采样」组合路径一致（frac 均为 2 的幂，float 无损）
	var lattice: Dictionary = GigantWorldGrid.global_to_lattice(0, 0, 63.5, 0.25, 8.0)
	var composed: float = noise.sample_2d(int(lattice["cell_x"]), int(lattice["cell_z"]),
			float(lattice["frac_x"]), float(lattice["frac_z"]))
	_expect(composed == a, "global_to_lattice + sample_2d 组合路径与 sample_global_2d 一致")

	# 64 m 格点尺度
	var big_scale: float = noise.sample_global_2d(0, 0, 32.0, 32.0, 64.0)
	_expect(big_scale == noise.sample_2d(0, 0, 0.5, 0.5), "64m 格点尺度换算正确")


func _check_range() -> void:
	var noise := GigantLatticeNoise.new()
	noise.world_seed = -987654321

	var in_range: bool = true
	for i in range(-8, 9):
		for j in range(-8, 9):
			var v: float = noise.lattice_value_2d(i, j)
			if v < -1.0 or v >= 1.0:
				in_range = false
	_expect(in_range, "格点哈希值全部 ∈ [-1, 1)")

	var sampled_in_range: bool = true
	for fx in [0.0, 0.25, 0.5, 0.75]:
		for fz in [0.0, 0.25, 0.5, 0.75]:
			var s: float = noise.sample_2d(-3, 4, fx, fz)
			if s < -1.0 or s > 1.0:
				sampled_in_range = false
	_expect(sampled_in_range, "插值采样值全部 ∈ [-1, 1]")


func _check_big_coordinates() -> void:
	var noise := GigantLatticeNoise.new()
	noise.world_seed = 314159

	# 跨 int32 边界的区块索引上的确定性
	var big: int = 2147483648
	var v1: float = noise.sample_global_2d(big, -big - 1, 32.0, 32.0, 64.0)
	var v2: float = noise.sample_global_2d(big, -big - 1, 32.0, 32.0, 64.0)
	_expect(v1 == v2, "跨 int32 区块索引重复采样一致")

	var l1: float = noise.lattice_value_2d(big * 8, -big * 8)
	var l2: float = noise.lattice_value_2d(big * 8, -big * 8)
	_expect(l1 == l2, "跨 int32 大格点索引哈希重复一致")


func _check_seed_isolation() -> void:
	var noise_a := GigantLatticeNoise.new()
	noise_a.world_seed = 1
	var noise_b := GigantLatticeNoise.new()
	noise_b.world_seed = 999

	var any_differ: bool = false
	for i in range(-2, 3):
		for j in range(-2, 3):
			if noise_a.lattice_value_2d(i, j) != noise_b.lattice_value_2d(i, j):
				any_differ = true
	_expect(any_differ, "不同世界种子输出不同")


func _expect(condition: bool, message: String) -> void:
	if condition:
		print("[noise] PASS: ", message)
	else:
		_failures.append(message)
		printerr("[noise] FAIL: ", message)


func _finish() -> void:
	if _failures.is_empty():
		print("[noise] RESULT: PASS")
		quit(0)
	else:
		print("[noise] RESULT: FAIL (%d)" % _failures.size())
		for failure in _failures:
			print("[noise]   - ", failure)
		quit(1)
