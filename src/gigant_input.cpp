#include "gigant_input.h"

#include <godot_cpp/classes/global_constants.hpp>
#include <godot_cpp/classes/input_event_key.hpp>
#include <godot_cpp/classes/input_event_mouse_motion.hpp>
#include <godot_cpp/classes/input_event_screen_drag.hpp>
#include <godot_cpp/classes/input_event_screen_touch.hpp>
#include <godot_cpp/classes/viewport.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/core/object.hpp>

#include <cmath>

using namespace godot;

namespace {
constexpr uint32_t KEY_BIT_FORWARD = 1u << 0;
constexpr uint32_t KEY_BIT_BACKWARD = 1u << 1;
constexpr uint32_t KEY_BIT_LEFT = 1u << 2;
constexpr uint32_t KEY_BIT_RIGHT = 1u << 3;
} // namespace

void GigantInputState::set_move_deadzone(double p_ratio) {
	move_deadzone = p_ratio;
}

double GigantInputState::get_move_deadzone() const {
	return move_deadzone;
}

void GigantInputState::set_mouse_look_sensitivity(double p_radians_per_pixel) {
	mouse_look_sensitivity = p_radians_per_pixel;
}

double GigantInputState::get_mouse_look_sensitivity() const {
	return mouse_look_sensitivity;
}

void GigantInputState::set_touch_look_sensitivity(double p_radians_per_pixel) {
	touch_look_sensitivity = p_radians_per_pixel;
}

double GigantInputState::get_touch_look_sensitivity() const {
	return touch_look_sensitivity;
}

void GigantInputState::set_joystick_radius(double p_pixels) {
	joystick_radius = p_pixels;
}

double GigantInputState::get_joystick_radius() const {
	return joystick_radius;
}

void GigantInputState::set_joystick_region_ratio(double p_ratio) {
	joystick_region_ratio = p_ratio;
}

double GigantInputState::get_joystick_region_ratio() const {
	return joystick_region_ratio;
}

void GigantInputState::set_screen_size(const Vector2 &p_size) {
	screen_size = p_size;
}

Vector2 GigantInputState::get_screen_size() const {
	return screen_size;
}

void GigantInputState::key_action(int64_t p_physical_keycode, bool p_pressed) {
	uint32_t bit = 0;
	switch (static_cast<Key>(p_physical_keycode)) {
		case Key::KEY_W:
		case Key::KEY_UP:
			bit = KEY_BIT_FORWARD;
			break;
		case Key::KEY_S:
		case Key::KEY_DOWN:
			bit = KEY_BIT_BACKWARD;
			break;
		case Key::KEY_A:
		case Key::KEY_LEFT:
			bit = KEY_BIT_LEFT;
			break;
		case Key::KEY_D:
		case Key::KEY_RIGHT:
			bit = KEY_BIT_RIGHT;
			break;
		default:
			return;
	}
	if (p_pressed) {
		key_bits |= bit;
	} else {
		key_bits &= ~bit;
	}
}

void GigantInputState::release_all_keys() {
	key_bits = 0;
}

void GigantInputState::mouse_motion(const Vector2 &p_relative) {
	look_accum.x += static_cast<float>(static_cast<double>(p_relative.x) * mouse_look_sensitivity);
	look_accum.y += static_cast<float>(static_cast<double>(p_relative.y) * mouse_look_sensitivity);
}

void GigantInputState::touch_press(int64_t p_index, const Vector2 &p_position) {
	// 分区规则（ADR-11 §5）：起点落在摇杆区且尚无摇杆指时成为摇杆指，否则为视角指。
	if (joystick_index < 0 && static_cast<double>(p_position.x) < joystick_region_ratio * static_cast<double>(screen_size.x)) {
		joystick_index = p_index;
		joystick_anchor = p_position;
		joystick_current = p_position;
		touch_roles[p_index] = 1;
	} else {
		touch_roles[p_index] = 0;
	}
}

void GigantInputState::touch_release(int64_t p_index) {
	if (p_index == joystick_index) {
		joystick_index = -1;
		joystick_anchor = Vector2();
		joystick_current = Vector2();
	}
	touch_roles.erase(p_index);
}

void GigantInputState::touch_move(int64_t p_index, const Vector2 &p_position, const Vector2 &p_relative) {
	const int32_t *role = touch_roles.getptr(p_index);
	if (role == nullptr) {
		return;
	}
	if (*role == 1) {
		joystick_current = p_position;
	} else {
		look_accum.x += static_cast<float>(static_cast<double>(p_relative.x) * touch_look_sensitivity);
		look_accum.y += static_cast<float>(static_cast<double>(p_relative.y) * touch_look_sensitivity);
	}
}

Vector2 GigantInputState::_joystick_vector_internal() const {
	if (joystick_index < 0) {
		return Vector2();
	}
	// 屏幕 y 轴翻转：屏幕向下为正 → 输出向前为正（ADR-11 §5）。
	const double dx = static_cast<double>(joystick_current.x - joystick_anchor.x);
	const double dy = static_cast<double>(joystick_anchor.y - joystick_current.y);
	const double dist = std::sqrt(dx * dx + dy * dy);
	const double mag = dist / joystick_radius;
	if (dist == 0.0 || mag <= move_deadzone) {
		return Vector2();
	}
	// 死区线性重映射 (|v| − dz) / (1 − dz)，上限 1（ADR-11 §5）。
	double scaled = (mag - move_deadzone) / (1.0 - move_deadzone);
	if (scaled > 1.0) {
		scaled = 1.0;
	}
	return Vector2(static_cast<float>(dx / dist * scaled), static_cast<float>(dy / dist * scaled));
}

Vector2 GigantInputState::get_move_vector() const {
	Vector2 move = _joystick_vector_internal();
	if ((key_bits & KEY_BIT_FORWARD) != 0) {
		move.y += 1.0f;
	}
	if ((key_bits & KEY_BIT_BACKWARD) != 0) {
		move.y -= 1.0f;
	}
	if ((key_bits & KEY_BIT_LEFT) != 0) {
		move.x -= 1.0f;
	}
	if ((key_bits & KEY_BIT_RIGHT) != 0) {
		move.x += 1.0f;
	}
	const float length = move.length();
	if (length > 1.0f) {
		return move / length;
	}
	return move;
}

Vector2 GigantInputState::consume_look_delta() {
	const Vector2 out = look_accum;
	look_accum = Vector2();
	return out;
}

void GigantInputState::clear() {
	key_bits = 0;
	touch_roles.clear();
	joystick_index = -1;
	joystick_anchor = Vector2();
	joystick_current = Vector2();
	look_accum = Vector2();
}

bool GigantInputState::is_joystick_active() const {
	return joystick_index >= 0;
}

Vector2 GigantInputState::get_joystick_vector() const {
	return _joystick_vector_internal();
}

int64_t GigantInputState::get_joystick_touch_index() const {
	return joystick_index;
}

void GigantInputState::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_move_deadzone", "ratio"), &GigantInputState::set_move_deadzone);
	ClassDB::bind_method(D_METHOD("get_move_deadzone"), &GigantInputState::get_move_deadzone);
	ClassDB::bind_method(D_METHOD("set_mouse_look_sensitivity", "radians_per_pixel"),
			&GigantInputState::set_mouse_look_sensitivity);
	ClassDB::bind_method(D_METHOD("get_mouse_look_sensitivity"), &GigantInputState::get_mouse_look_sensitivity);
	ClassDB::bind_method(D_METHOD("set_touch_look_sensitivity", "radians_per_pixel"),
			&GigantInputState::set_touch_look_sensitivity);
	ClassDB::bind_method(D_METHOD("get_touch_look_sensitivity"), &GigantInputState::get_touch_look_sensitivity);
	ClassDB::bind_method(D_METHOD("set_joystick_radius", "pixels"), &GigantInputState::set_joystick_radius);
	ClassDB::bind_method(D_METHOD("get_joystick_radius"), &GigantInputState::get_joystick_radius);
	ClassDB::bind_method(D_METHOD("set_joystick_region_ratio", "ratio"), &GigantInputState::set_joystick_region_ratio);
	ClassDB::bind_method(D_METHOD("get_joystick_region_ratio"), &GigantInputState::get_joystick_region_ratio);
	ClassDB::bind_method(D_METHOD("set_screen_size", "size"), &GigantInputState::set_screen_size);
	ClassDB::bind_method(D_METHOD("get_screen_size"), &GigantInputState::get_screen_size);

	ClassDB::bind_method(D_METHOD("key_action", "physical_keycode", "pressed"), &GigantInputState::key_action);
	ClassDB::bind_method(D_METHOD("release_all_keys"), &GigantInputState::release_all_keys);
	ClassDB::bind_method(D_METHOD("mouse_motion", "relative"), &GigantInputState::mouse_motion);
	ClassDB::bind_method(D_METHOD("touch_press", "index", "position"), &GigantInputState::touch_press);
	ClassDB::bind_method(D_METHOD("touch_release", "index"), &GigantInputState::touch_release);
	ClassDB::bind_method(D_METHOD("touch_move", "index", "position", "relative"), &GigantInputState::touch_move);

	ClassDB::bind_method(D_METHOD("get_move_vector"), &GigantInputState::get_move_vector);
	ClassDB::bind_method(D_METHOD("consume_look_delta"), &GigantInputState::consume_look_delta);
	ClassDB::bind_method(D_METHOD("clear"), &GigantInputState::clear);

	ClassDB::bind_method(D_METHOD("is_joystick_active"), &GigantInputState::is_joystick_active);
	ClassDB::bind_method(D_METHOD("get_joystick_vector"), &GigantInputState::get_joystick_vector);
	ClassDB::bind_method(D_METHOD("get_joystick_touch_index"), &GigantInputState::get_joystick_touch_index);

	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "move_deadzone"), "set_move_deadzone", "get_move_deadzone");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "mouse_look_sensitivity"),
			"set_mouse_look_sensitivity", "get_mouse_look_sensitivity");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "touch_look_sensitivity"),
			"set_touch_look_sensitivity", "get_touch_look_sensitivity");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "joystick_radius"), "set_joystick_radius", "get_joystick_radius");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "joystick_region_ratio"),
			"set_joystick_region_ratio", "get_joystick_region_ratio");
	ADD_PROPERTY(PropertyInfo(Variant::VECTOR2, "screen_size"), "set_screen_size", "get_screen_size");
}

GigantInputNode::GigantInputNode() {
	state.instantiate();
	ERR_FAIL_COND_MSG(state.is_null(), "GigantInputNode: failed to create GigantInputState.");
}

Ref<GigantInputState> GigantInputNode::get_state() const {
	return state;
}

void GigantInputNode::refresh_screen_size() {
	Viewport *viewport = get_viewport();
	if (viewport == nullptr || state.is_null()) {
		return;
	}
	state->set_screen_size(viewport->get_visible_rect().size);
}

void GigantInputNode::feed_event(const Ref<InputEvent> &p_event) {
	if (p_event.is_null() || state.is_null()) {
		return;
	}

	InputEvent *event = p_event.ptr();
	if (InputEventKey *key = Object::cast_to<InputEventKey>(event)) {
		if (!key->is_echo()) {
			state->key_action(static_cast<int64_t>(key->get_physical_keycode()), key->is_pressed());
		}
	} else if (InputEventMouseMotion *motion = Object::cast_to<InputEventMouseMotion>(event)) {
		state->mouse_motion(motion->get_relative());
	} else if (InputEventScreenTouch *touch = Object::cast_to<InputEventScreenTouch>(event)) {
		if (touch->is_canceled() || !touch->is_pressed()) {
			state->touch_release(touch->get_index());
		} else {
			state->touch_press(touch->get_index(), touch->get_position());
		}
	} else if (InputEventScreenDrag *drag = Object::cast_to<InputEventScreenDrag>(event)) {
		state->touch_move(drag->get_index(), drag->get_position(), drag->get_relative());
	}
}

Vector2 GigantInputNode::get_move_vector() const {
	if (state.is_null()) {
		return Vector2();
	}
	return state->get_move_vector();
}

Vector2 GigantInputNode::consume_look_delta() {
	if (state.is_null()) {
		return Vector2();
	}
	return state->consume_look_delta();
}

void GigantInputNode::_ready() {
	refresh_screen_size();
}

void GigantInputNode::_input(const Ref<InputEvent> &p_event) {
	feed_event(p_event);
}

void GigantInputNode::_bind_methods() {
	ClassDB::bind_method(D_METHOD("get_state"), &GigantInputNode::get_state);
	ClassDB::bind_method(D_METHOD("refresh_screen_size"), &GigantInputNode::refresh_screen_size);
	ClassDB::bind_method(D_METHOD("feed_event", "event"), &GigantInputNode::feed_event);
	ClassDB::bind_method(D_METHOD("get_move_vector"), &GigantInputNode::get_move_vector);
	ClassDB::bind_method(D_METHOD("consume_look_delta"), &GigantInputNode::consume_look_delta);
}
