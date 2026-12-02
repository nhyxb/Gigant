extends Control
## 阶段 1 PoC 入口（ADR-12 §5 / ADR-14 §5）：可逐项选择并运行 PoC-01/02/03/04 可视模式。
## 触屏（按钮 ≥ 90px 高，天然支持手指/鼠标点击）+ 键盘（方向键移动焦点、Enter/Space 激活，
## 物理键位 1/2/3/4/Q 快捷选择）双输入路径；与 ADR-11"双端输入收敛"思路一致，
## 但不绑定正式玩法 move/look 抽象（本入口只做菜单导航）。
## Mobile 基线兼容：默认主题 Control；PoC-04 含自定义 VTF Shader（该 PoC 的验证对象，
## 经 ADR-14 排期裁定引入），其余场景无自定义 Shader / 无 Forward+ 专属特性。

const Common = preload("res://tests/pocs/poc_common.gd")

const POC_SCENES := {
	"poc01": "res://tests/pocs/poc01/poc01_visual.tscn",
	"poc02": "res://tests/pocs/poc02/poc02_visual.tscn",
	"poc03": "res://tests/pocs/poc03/poc03_visual.tscn",
	"poc04": "res://tests/pocs/poc04/poc04_visual.tscn",
}


func _ready() -> void:
	var hud := Common.make_hud()
	add_child(hud)
	var panel := PanelContainer.new()
	panel.anchor_left = 0.0
	panel.anchor_right = 1.0
	panel.anchor_top = 0.0
	panel.anchor_bottom = 1.0
	var margin := MarginContainer.new()
	margin.add_theme_constant_override("margin_left", 40)
	margin.add_theme_constant_override("margin_right", 40)
	margin.add_theme_constant_override("margin_top", 24)
	margin.add_theme_constant_override("margin_bottom", 24)
	panel.add_child(margin)
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 16)
	margin.add_child(box)
	hud.add_child(panel)

	box.add_child(Common.make_label("Gigant 阶段 1 PoC 入口", Common.FONT_TITLE))
	box.add_child(Common.make_label(
			"触屏/鼠标点击按钮，或用方向键移动焦点 + Enter 激活；快捷键 1/2/3/4 选择，Q 退出。"))
	var hint := Common.make_label(
			"PoC-01 跨 4 区块高度场同步形变（H1 / ADR-05 数据）\n"
			+ "PoC-02 浮动原点 1000m 瞬时平移（ADR-01）\n"
			+ "PoC-03 MultiMesh 尾部交换吞吐（ADR-03）\n"
			+ "PoC-04 自研 Clipmap + R32F VTF 地形（H2 / ADR-06 / ADR-14）")
	hint.modulate = Color(0.8, 0.85, 0.9)
	box.add_child(hint)

	var grow := VBoxContainer.new()
	grow.size_flags_vertical = Control.SIZE_EXPAND_FILL
	box.add_child(grow)

	var b1 := Common.make_button("1. PoC-01 高度场压测（可视模式）")
	var b2 := Common.make_button("2. PoC-02 浮动原点平移（可视模式）")
	var b3 := Common.make_button("3. PoC-03 MultiMesh 尾部交换（可视模式）")
	var b4 := Common.make_button("4. PoC-04 Clipmap 地形 VTF（可视模式）")
	var bquit := Common.make_button("Q. 退出")
	box.add_child(b1)
	box.add_child(b2)
	box.add_child(b3)
	box.add_child(b4)
	box.add_child(bquit)

	b1.pressed.connect(_launch.bind("poc01"))
	b2.pressed.connect(_launch.bind("poc02"))
	b3.pressed.connect(_launch.bind("poc03"))
	b4.pressed.connect(_launch.bind("poc04"))
	bquit.pressed.connect(_quit)
	b1.grab_focus()


func _unhandled_key_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		match event.physical_keycode:
			KEY_1:
				_launch("poc01")
			KEY_2:
				_launch("poc02")
			KEY_3:
				_launch("poc03")
			KEY_4:
				_launch("poc04")
			KEY_Q:
				_quit()


func _launch(poc: String) -> void:
	var path: String = POC_SCENES[poc]
	print("[poc-menu] launch %s -> %s" % [poc, path])
	get_tree().change_scene_to_file(path)


func _quit() -> void:
	print("[poc-menu] quit")
	get_tree().quit(0)
