extends SceneTree
## Gigant 阶段 1 第二步：统一输入抽象断言测试（ADR-11）
##
## 运行：
##   godot --headless --path . --script res://tests/smoke/gigant_input_test.gd
## 退出码：0 = PASS，1 = FAIL。
## 覆盖：键盘→移动向量映射、鼠标→视角增量、触屏虚拟摇杆（死区/重映射）、
## 触屏视角拖拽、GigantInputNode 事件转发。不绑定角色/相机（对齐 AGENTS.md §4）。

var _failures: PackedStringArray = PackedStringArray()
var _finished: bool = false
var _cleanup: Array = []


func _initialize() -> void:
	print("[input] Gigant unified input test")


func _process(_delta: float) -> bool:
	if _finished:
		return true
	_finished = true

	_check_registration_and_defaults()
	_check_keyboard_mapping()
	_check_mouse_look()
	_check_touch_joystick()
	_check_touch_look()
	_check_combined_sources()
	_check_input_node_events()
	_finish()
	return true


func _check_registration_and_defaults() -> void:
	_expect(ClassDB.class_exists("GigantInputState"), "ClassDB 已注册 GigantInputState")
	_expect(ClassDB.class_exists("GigantInputNode"), "ClassDB 已注册 GigantInputNode")

	var state := GigantInputState.new()
	_expect(absf(state.move_deadzone - 0.15) < 1e-6, "默认死区 0.15")
	_expect(absf(state.mouse_look_sensitivity - 0.002) < 1e-9, "默认鼠标灵敏度 0.002 rad/px")
	_expect(absf(state.touch_look_sensitivity - 0.004) < 1e-9, "默认触屏灵敏度 0.004 rad/px")
	_expect(absf(state.joystick_radius - 120.0) < 1e-6, "默认摇杆半径 120 px")
	_expect(absf(state.joystick_region_ratio - 0.4) < 1e-6, "默认摇杆区比例 0.4")
	_expect(state.get_move_vector() == Vector2.ZERO, "初始移动向量为零")
	_expect(state.consume_look_delta() == Vector2.ZERO, "初始视角增量为零")


func _check_keyboard_mapping() -> void:
	var state := GigantInputState.new()

	state.key_action(KEY_W, true)
	_expect(_vec2_eq(state.get_move_vector(), Vector2(0.0, 1.0), 1e-6), "W → 前进 (0,1)")

	state.key_action(KEY_A, true)
	var diag: Vector2 = state.get_move_vector()
	_expect(absf(diag.length() - 1.0) < 1e-6, "W+A 归一化到长度 1")
	_expect(absf(absf(diag.x) - absf(diag.y)) < 1e-6 and diag.x < 0.0 and diag.y > 0.0,
			"W+A 方向为左前对角")

	state.key_action(KEY_W, false)
	_expect(_vec2_eq(state.get_move_vector(), Vector2(-1.0, 0.0), 1e-6), "松开 W 后仅剩 A → (-1,0)")

	state.clear()
	_expect(state.get_move_vector() == Vector2.ZERO, "clear 后移动向量为零")

	state.key_action(KEY_UP, true)
	_expect(_vec2_eq(state.get_move_vector(), Vector2(0.0, 1.0), 1e-6), "方向键上 → 前进")
	state.key_action(KEY_DOWN, true)
	state.key_action(KEY_LEFT, true)
	state.key_action(KEY_RIGHT, true)
	# 前后/左右同时按下互相抵消
	_expect(state.get_move_vector() == Vector2.ZERO, "对冲按键组输出零向量")

	state.release_all_keys()
	_expect(state.get_move_vector() == Vector2.ZERO, "release_all_keys 清空键盘状态")

	# 非移动键忽略
	state.key_action(KEY_F, true)
	_expect(state.get_move_vector() == Vector2.ZERO, "非移动键被忽略")


func _check_mouse_look() -> void:
	var state := GigantInputState.new()

	state.mouse_motion(Vector2(100.0, 50.0))
	_expect(_vec2_eq(state.consume_look_delta(), Vector2(0.2, 0.1), 1e-6),
			"鼠标 relative × 0.002 → (0.2, 0.1)")
	_expect(state.consume_look_delta() == Vector2.ZERO, "视角增量读取即清零")

	state.mouse_motion(Vector2(100.0, 50.0))
	state.mouse_motion(Vector2(10.0, 20.0))
	_expect(_vec2_eq(state.consume_look_delta(), Vector2(0.22, 0.14), 1e-6),
			"连续鼠标移动累积视角增量")

	state.mouse_look_sensitivity = 0.01
	state.mouse_motion(Vector2(10.0, 0.0))
	_expect(_vec2_eq(state.consume_look_delta(), Vector2(0.1, 0.0), 1e-6), "鼠标灵敏度可配置")


func _check_touch_joystick() -> void:
	var state := GigantInputState.new()
	state.set_screen_size(Vector2(1920.0, 1080.0))

	# 起点 x=200 < 0.4×1920=768 → 摇杆指
	state.touch_press(0, Vector2(200.0, 400.0))
	_expect(state.is_joystick_active(), "左侧触点成为虚拟摇杆")
	_expect(state.get_joystick_touch_index() == 0, "摇杆触点 index == 0")
	_expect(state.get_move_vector() == Vector2.ZERO, "摇杆按下未拖动 → 死区内零向量")

	# 拖满 120 px → 满偏 (0,1)
	state.touch_move(0, Vector2(200.0, 280.0), Vector2(0.0, -120.0))
	_expect(_vec2_eq(state.get_move_vector(), Vector2(0.0, 1.0), 1e-6),
			"摇杆满偏向上 → 前进 (0,1)（屏幕 Y 翻转）")

	# 拖 60 px → mag 0.5 → 线性重映射 (0.5-0.15)/0.85 ≈ 0.41176
	state.touch_move(0, Vector2(200.0, 340.0), Vector2(0.0, 60.0))
	_expect(absf(state.get_move_vector().y - 0.41176470588) < 1e-4,
			"死区线性重映射 (mag-0.15)/0.85")

	# 拖 10 px → mag 0.083 < 0.15 → 死区
	state.touch_move(0, Vector2(200.0, 390.0), Vector2(0.0, 10.0))
	_expect(state.get_move_vector() == Vector2.ZERO, "死区内输出零向量")

	# 满偏右向
	state.touch_move(0, Vector2(320.0, 400.0), Vector2(120.0, 0.0))
	_expect(_vec2_eq(state.get_move_vector(), Vector2(1.0, 0.0), 1e-6), "摇杆满偏向右 → (1,0)")

	# 超半径斜向 → 单位化
	state.touch_move(0, Vector2(500.0, 100.0), Vector2(300.0, -300.0))
	var clamped: Vector2 = state.get_move_vector()
	_expect(absf(clamped.length() - 1.0) < 1e-6, "超半径输出被限制到单位长度")
	_expect(absf(clamped.x - clamped.y) < 1e-4, "斜向 45° 方向保持")

	state.touch_release(0)
	_expect(state.is_joystick_active() == false, "触点释放后摇杆结束")
	_expect(state.get_move_vector() == Vector2.ZERO, "释放后移动向量为零")

	state.touch_release(0)  # 重复释放不报错
	_expect(true, "重复 touch_release 安全")


func _check_touch_look() -> void:
	var state := GigantInputState.new()
	state.set_screen_size(Vector2(1920.0, 1080.0))

	# 起点 x=1000 > 768 → 视角拖拽指
	state.touch_press(5, Vector2(1000.0, 400.0))
	_expect(state.is_joystick_active() == false, "右侧触点成为视角拖拽指")
	state.touch_move(5, Vector2(1030.0, 410.0), Vector2(30.0, 10.0))
	_expect(_vec2_eq(state.consume_look_delta(), Vector2(0.12, 0.04), 1e-6),
			"视角指 relative × 0.004 → (0.12, 0.04)")
	state.touch_release(5)

	# 摇杆指占用时，落在摇杆区的新触点降级为视角指
	state.touch_press(0, Vector2(200.0, 400.0))
	state.touch_press(1, Vector2(300.0, 500.0))
	_expect(state.get_joystick_touch_index() == 0, "先按下的触点保持摇杆角色")
	state.touch_move(1, Vector2(310.0, 500.0), Vector2(10.0, 0.0))
	_expect(_vec2_eq(state.consume_look_delta(), Vector2(0.04, 0.0), 1e-6),
			"摇杆区第二触点降级为视角指")

	state.touch_release(0)
	state.touch_release(1)
	state.clear()
	_expect(state.get_move_vector() == Vector2.ZERO and state.consume_look_delta() == Vector2.ZERO,
			"clear 全状态复位")


func _check_combined_sources() -> void:
	var state := GigantInputState.new()
	state.set_screen_size(Vector2(1920.0, 1080.0))

	state.key_action(KEY_W, true)
	state.touch_press(2, Vector2(200.0, 400.0))
	state.touch_move(2, Vector2(200.0, 280.0), Vector2(0.0, -120.0))
	# 键盘 (0,1) + 摇杆 (0,1) 求和后归一化到 1
	_expect(_vec2_eq(state.get_move_vector(), Vector2(0.0, 1.0), 1e-6),
			"键盘 + 摇杆求和后限制到单位长度")

	state.clear()
	_expect(state.get_move_vector() == Vector2.ZERO, "组合后 clear 复位")


func _check_input_node_events() -> void:
	var node := GigantInputNode.new()
	root.add_child(node)  # 触发 _ready → refresh_screen_size
	_cleanup.append(node)
	var state: GigantInputState = node.get_state()
	state.set_screen_size(Vector2(1920.0, 1080.0))

	# InputEventKey → 键盘通路
	var key := InputEventKey.new()
	key.physical_keycode = KEY_W
	key.pressed = true
	node.feed_event(key)
	_expect(_vec2_eq(node.get_move_vector(), Vector2(0.0, 1.0), 1e-6), "InputEventKey W → 前进")

	var key_release := InputEventKey.new()
	key_release.physical_keycode = KEY_W
	key_release.pressed = false
	node.feed_event(key_release)
	_expect(node.get_move_vector() == Vector2.ZERO, "InputEventKey 释放生效")

	# echo 重复事件忽略
	var echo := InputEventKey.new()
	echo.physical_keycode = KEY_W
	echo.pressed = true
	echo.echo = true
	node.feed_event(echo)
	_expect(node.get_move_vector() == Vector2.ZERO, "echo 事件被忽略")

	# InputEventMouseMotion → 视角通路
	var motion := InputEventMouseMotion.new()
	motion.relative = Vector2(50.0, 25.0)
	node.feed_event(motion)
	_expect(_vec2_eq(node.consume_look_delta(), Vector2(0.1, 0.05), 1e-6),
			"InputEventMouseMotion → 视角增量")

	# InputEventScreenTouch / InputEventScreenDrag → 触屏通路
	var touch := InputEventScreenTouch.new()
	touch.index = 0
	touch.position = Vector2(200.0, 400.0)
	touch.pressed = true
	node.feed_event(touch)
	_expect(state.is_joystick_active(), "InputEventScreenTouch 左侧 → 摇杆")

	var drag := InputEventScreenDrag.new()
	drag.index = 0
	drag.position = Vector2(200.0, 280.0)
	drag.relative = Vector2(0.0, -120.0)
	node.feed_event(drag)
	_expect(_vec2_eq(node.get_move_vector(), Vector2(0.0, 1.0), 1e-6), "InputEventScreenDrag → 摇杆满偏")

	var release := InputEventScreenTouch.new()
	release.index = 0
	release.position = Vector2(200.0, 280.0)
	release.pressed = false
	node.feed_event(release)
	_expect(state.is_joystick_active() == false, "InputEventScreenTouch 释放 → 摇杆结束")

	# canceled 触点一律按释放处理
	state.touch_press(1, Vector2(1000.0, 400.0))
	var canceled := InputEventScreenTouch.new()
	canceled.index = 1
	canceled.position = Vector2(1000.0, 400.0)
	canceled.pressed = false
	canceled.canceled = true
	node.feed_event(canceled)
	_expect(state.get_joystick_touch_index() != 1 and state.get_move_vector() == Vector2.ZERO,
			"canceled 事件按释放处理")


func _vec2_eq(a: Vector2, b: Vector2, tol: float) -> bool:
	return absf(a.x - b.x) <= tol and absf(a.y - b.y) <= tol


func _expect(condition: bool, message: String) -> void:
	if condition:
		print("[input] PASS: ", message)
	else:
		_failures.append(message)
		printerr("[input] FAIL: ", message)


func _finish() -> void:
	for node in _cleanup:
		if is_instance_valid(node) and node.get_parent() == root:
			root.remove_child(node)
		if is_instance_valid(node):
			node.free()

	if _failures.is_empty():
		print("[input] RESULT: PASS")
		quit(0)
	else:
		print("[input] RESULT: FAIL (%d)" % _failures.size())
		for failure in _failures:
			print("[input]   - ", failure)
		quit(1)
