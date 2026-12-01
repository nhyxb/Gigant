#include "gigant_test_node.h"

#include <godot_cpp/classes/engine.hpp>
#include <godot_cpp/classes/project_settings.hpp>
#include <godot_cpp/classes/scene_tree.hpp>
#include <godot_cpp/classes/window.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/variant/utility_functions.hpp>

using namespace godot;

GigantTestNode::GigantTestNode() = default;

GigantTestNode::~GigantTestNode() = default;

void GigantTestNode::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_probe_label", "label"), &GigantTestNode::set_probe_label);
	ClassDB::bind_method(D_METHOD("get_probe_label"), &GigantTestNode::get_probe_label);
	ClassDB::bind_method(D_METHOD("ping", "value"), &GigantTestNode::ping);
	ClassDB::bind_method(D_METHOD("describe_scene_tree"), &GigantTestNode::describe_scene_tree);
	ClassDB::bind_method(D_METHOD("run_self_check"), &GigantTestNode::run_self_check);

	ADD_PROPERTY(PropertyInfo(Variant::STRING, "probe_label"), "set_probe_label", "get_probe_label");

	ADD_SIGNAL(MethodInfo("self_check_finished",
			PropertyInfo(Variant::INT, "node_count"),
			PropertyInfo(Variant::DICTIONARY, "report")));
}

void GigantTestNode::set_probe_label(const String &p_label) {
	probe_label = p_label;
}

String GigantTestNode::get_probe_label() const {
	return probe_label;
}

int64_t GigantTestNode::ping(int64_t p_value) {
	ping_calls++;
	return p_value + 1;
}

Dictionary GigantTestNode::describe_scene_tree() const {
	Dictionary report;

	report["class"] = get_class();
	report["probe_label"] = probe_label;
	report["ping_calls"] = ping_calls;

	if (Engine::get_singleton() != nullptr) {
		const Dictionary version_info = Engine::get_singleton()->get_version_info();
		report["engine_version"] = version_info.get("string", "");
	}

	if (ProjectSettings::get_singleton() != nullptr) {
		const ProjectSettings *settings = ProjectSettings::get_singleton();
		report["project_name"] = settings->get_setting("application/config/name", "");
		report["physics_engine"] = settings->get_setting("physics/3d/physics_engine", "");
		report["rendering_method"] = settings->get_setting("rendering/renderer/rendering_method", "");
		report["rendering_method_mobile"] = settings->get_setting("rendering/renderer/rendering_method.mobile", "");
	}

	report["in_tree"] = is_inside_tree();
	report["child_count"] = static_cast<int64_t>(get_child_count());

	if (is_inside_tree()) {
		const SceneTree *tree = get_tree();
		if (tree != nullptr) {
			report["node_count"] = static_cast<int64_t>(tree->get_node_count());
			const Window *scene_root = tree->get_root();
			if (scene_root != nullptr) {
				report["scene_root_name"] = scene_root->get_name();
			}
		}
	}

	return report;
}

int64_t GigantTestNode::run_self_check() {
	const Dictionary report = describe_scene_tree();

	int64_t node_count = 0;
	if (report.has("node_count")) {
		node_count = static_cast<int64_t>(report["node_count"]);
	}

	UtilityFunctions::print("[gigant] C++ self-check: class=", get_class(),
			" label=", probe_label,
			" in_tree=", is_inside_tree(),
			" nodes=", node_count,
			" children=", get_child_count());

	emit_signal("self_check_finished", node_count, report);
	return node_count;
}
