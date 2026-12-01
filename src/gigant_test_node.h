#ifndef GIGANT_TEST_NODE_H
#define GIGANT_TEST_NODE_H

#include <godot_cpp/classes/node3d.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/string.hpp>

namespace godot {

/**
 * 阶段 1 最小冒烟节点：仅用于验证 GDExtension 的注册、调用与 SceneTree 数据交互。
 *
 * 刻意不包含任何游戏逻辑（无区块、无巨人、无物理写入），
 * 以免越过 AGENTS.md §4 的阶段纪律。
 */
class GigantTestNode : public Node3D {
	GDCLASS(GigantTestNode, Node3D)

	String probe_label = "gigant";
	int64_t ping_calls = 0;

protected:
	static void _bind_methods();

public:
	GigantTestNode();
	~GigantTestNode() override;

	void set_probe_label(const String &p_label);
	String get_probe_label() const;

	/// 最基本的 C++ 调用通路验证：返回 value + 1，并累计调用次数。
	int64_t ping(int64_t p_value);

	/// 读取引擎与 SceneTree 状态，验证 C++ 侧的数据交互通路。
	Dictionary describe_scene_tree() const;

	/// 结合 scene tree 数据做一次自检，并广播 self_check_finished 信号。
	int64_t run_self_check();
};

} // namespace godot

#endif // GIGANT_TEST_NODE_H
