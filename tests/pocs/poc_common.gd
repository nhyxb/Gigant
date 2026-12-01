extends RefCounted
## tests/pocs 公共工具（阶段 1 PoC，ADR-12）：HUD 构件、统计与格式化。
## 仅测试/调试用途（AGENTS.md §3：GDScript 只做场景胶水与测试驱动）。
## 全部静态方法，供各 PoC 与入口 UI preload 使用。

const FONT_TITLE := 34
const FONT_BODY := 24
const FONT_BUTTON := 30
const TOUCH_BUTTON_MIN_HEIGHT := 90.0


static func make_label(text: String, size: int = FONT_BODY, monospace: bool = false) -> Label:
	var label := Label.new()
	label.text = text
	label.add_theme_font_size_override("font_size", size)
	label.add_theme_color_override("font_color", Color(1, 1, 1))
	if monospace:
		label.add_theme_font_override("font", ThemeDB.fallback_font)
	return label


static func make_button(text: String, min_height: float = TOUCH_BUTTON_MIN_HEIGHT) -> Button:
	## 触屏优先的大按钮：同时天然支持鼠标点击与键盘焦点激活（Control 内建输入路径，
	## 与 ADR-11"双端输入收敛"思路一致，但不绑定正式玩法 move/look 抽象）。
	var button := Button.new()
	button.text = text
	button.custom_minimum_size = Vector2(0.0, min_height)
	button.add_theme_font_size_override("font_size", FONT_BUTTON)
	button.focus_mode = Control.FOCUS_ALL
	return button


static func make_hud() -> CanvasLayer:
	var layer := CanvasLayer.new()
	layer.layer = 10
	return layer


static func median(values: Array) -> float:
	## 中位数（输入为 int/float 数组；空数组返回 NaN）。
	if values.is_empty():
		return NAN
	var sorted := (values.duplicate() as Array)
	sorted.sort()
	var mid := sorted.size() / 2
	if sorted.size() % 2 == 1:
		return float(sorted[mid])
	return (float(sorted[mid - 1]) + float(sorted[mid])) * 0.5


static func fmt_us(us: float) -> String:
	## 微秒 → 毫秒字符串（3 位小数）。
	return "%.3f ms" % (us * 0.001)


static func fmt_vec(v: Vector3) -> String:
	return "(%.3f, %.3f, %.3f)" % [v.x, v.y, v.z]


static func bench_header(tag: String, title: String) -> void:
	print("[" + tag + "] " + title)
	print("[" + tag + "] engine=", Engine.get_version_info().string,
			" physics=", ProjectSettings.get_setting_with_override("physics/3d/physics_engine"),
			" renderer=", RenderingServer.get_current_rendering_method())
