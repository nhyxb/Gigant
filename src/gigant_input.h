#ifndef GIGANT_INPUT_H
#define GIGANT_INPUT_H

#include <godot_cpp/classes/input_event.hpp>
#include <godot_cpp/classes/node.hpp>
#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/templates/hash_map.hpp>
#include <godot_cpp/variant/vector2.hpp>

#include <cstdint>

namespace godot {

/// 统一输入抽象核心（ADR-11）：纯状态机，事件全部可注入，headless 可测。
/// 输出结构：move_vector（x 右正 / y 前正，长度 ∈ [0,1]）与 look_delta
/// （x 右转正 / y 下转正，单位弧度，读取即清零）。不绑定任何角色/相机逻辑。
class GigantInputState : public RefCounted {
	GDCLASS(GigantInputState, RefCounted)

public:
	// ---- 配置（ADR-11 默认值）----
	void set_move_deadzone(double p_ratio);
	double get_move_deadzone() const;
	void set_mouse_look_sensitivity(double p_radians_per_pixel);
	double get_mouse_look_sensitivity() const;
	void set_touch_look_sensitivity(double p_radians_per_pixel);
	double get_touch_look_sensitivity() const;
	void set_joystick_radius(double p_pixels);
	double get_joystick_radius() const;
	void set_joystick_region_ratio(double p_ratio);
	double get_joystick_region_ratio() const;
	void set_screen_size(const Vector2 &p_size);
	Vector2 get_screen_size() const;

	// ---- 事件注入 ----
	/// 键盘动作（物理键位，布局无关；W/A/S/D 与方向键）。
	void key_action(int64_t p_physical_keycode, bool p_pressed);
	/// 释放全部按键（失焦/测试复位用）。
	void release_all_keys();
	/// 鼠标移动（引擎 relative 像素）。
	void mouse_motion(const Vector2 &p_relative);
	/// 触点按下：起点 x < region_ratio × screen_width 时成为虚拟摇杆指，否则为视角拖拽指。
	void touch_press(int64_t p_index, const Vector2 &p_position);
	/// 触点抬起或取消（canceled 一律按释放处理）。
	void touch_release(int64_t p_index);
	/// 触点拖动（引擎 position + relative）。
	void touch_move(int64_t p_index, const Vector2 &p_position, const Vector2 &p_relative);

	// ---- 统一输出 ----
	/// 移动向量：键盘向量 + 摇杆向量（死区后），求和长度 > 1 时归一化到 1。
	Vector2 get_move_vector() const;
	/// 视角增量（弧度），读取即清零。
	Vector2 consume_look_delta();
	/// 全状态复位。
	void clear();

	// ---- 观测面（调试/测试）----
	bool is_joystick_active() const;
	/// 当前摇杆原始输出（死区重映射后，未合成键盘）。
	Vector2 get_joystick_vector() const;
	int64_t get_joystick_touch_index() const;

	static void _bind_methods();

private:
	// 配置
	double move_deadzone = 0.15;
	double mouse_look_sensitivity = 0.002;
	double touch_look_sensitivity = 0.004;
	double joystick_radius = 120.0;
	double joystick_region_ratio = 0.4;
	Vector2 screen_size = Vector2(1920, 1080);

	// 键盘状态（bit0 前 bit1 后 bit2 左 bit3 右）
	uint32_t key_bits = 0;

	// 触屏角色（1 = 摇杆指，0 = 视角指）
	HashMap<int64_t, int32_t> touch_roles;
	int64_t joystick_index = -1;
	Vector2 joystick_anchor;
	Vector2 joystick_current;

	Vector2 look_accum;

	Vector2 _joystick_vector_internal() const;
};

/// 场景树胶水（ADR-11）：把引擎 InputEvent 转发进 GigantInputState。
/// feed_event() 公开供测试注入构造好的事件。
class GigantInputNode : public Node {
	GDCLASS(GigantInputNode, Node)

public:
	GigantInputNode();

	Ref<GigantInputState> get_state() const;

	/// 从 viewport 刷新屏幕尺寸（摇杆分区判定用）。
	void refresh_screen_size();

	/// 事件转发（_input 调用同一入口；测试可直接注入 InputEvent）。
	void feed_event(const Ref<InputEvent> &p_event);

	Vector2 get_move_vector() const;
	Vector2 consume_look_delta();

	// 虚函数覆写公开声明：godot-cpp 的 register_virtuals 需可访问（见 godot-cpp/test/src/my_test.h）。
	void _ready() override;
	void _input(const Ref<InputEvent> &p_event) override;

	static void _bind_methods();

private:
	Ref<GigantInputState> state;
};

} // namespace godot

#endif // GIGANT_INPUT_H
