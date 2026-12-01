#include "gigant_origin.h"

#include "gigant_grid.h"

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/core/object.hpp>

using namespace godot;

GigantFloatingOrigin::GigantFloatingOrigin() = default;

GigantFloatingOrigin::~GigantFloatingOrigin() = default;

void GigantFloatingOrigin::set_shift_threshold(double p_meters) {
	ERR_FAIL_COND_MSG(p_meters <= 0.0, "GigantFloatingOrigin: shift_threshold must be positive.");
	shift_threshold = p_meters;
}

double GigantFloatingOrigin::get_shift_threshold() const {
	return shift_threshold;
}

bool GigantFloatingOrigin::register_node(Node3D *p_node) {
	if (p_node == nullptr) {
		return false;
	}
	const uint64_t id = p_node->get_instance_id();
	for (uint64_t existing : managed) {
		if (existing == id) {
			return false; // 重复注册拒绝。
		}
	}
	managed.push_back(id);
	return true;
}

bool GigantFloatingOrigin::unregister_node(Node3D *p_node) {
	if (p_node == nullptr) {
		return false;
	}
	const uint64_t id = p_node->get_instance_id();
	for (size_t i = 0; i < managed.size(); i++) {
		if (managed[i] == id) {
			managed.erase(managed.begin() + static_cast<std::ptrdiff_t>(i));
			return true;
		}
	}
	return false;
}

TypedArray<Node3D> GigantFloatingOrigin::get_managed_nodes() const {
	TypedArray<Node3D> out;
	for (uint64_t id : managed) {
		Object *obj = ObjectDB::get_instance(id);
		Node3D *node = obj != nullptr ? Object::cast_to<Node3D>(obj) : nullptr;
		if (node != nullptr) {
			out.push_back(node);
		}
	}
	return out;
}

int64_t GigantFloatingOrigin::get_managed_node_count() const {
	int64_t count = 0;
	for (uint64_t id : managed) {
		Object *obj = ObjectDB::get_instance(id);
		if (obj != nullptr && Object::cast_to<Node3D>(obj) != nullptr) {
			count++;
		}
	}
	return count;
}

void GigantFloatingOrigin::set_origin_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset) {
	origin_chunk_x = p_chunk_x;
	origin_chunk_z = p_chunk_z;
	origin_off_x = static_cast<double>(p_offset.x);
	origin_off_y = static_cast<double>(p_offset.y);
	origin_off_z = static_cast<double>(p_offset.z);
	gigant::grid::normalize(origin_chunk_x, origin_chunk_z, origin_off_x, origin_off_z);
}

int64_t GigantFloatingOrigin::get_origin_chunk_x() const {
	return origin_chunk_x;
}

int64_t GigantFloatingOrigin::get_origin_chunk_z() const {
	return origin_chunk_z;
}

Vector3 GigantFloatingOrigin::get_origin_offset() const {
	return Vector3(static_cast<float>(origin_off_x), static_cast<float>(origin_off_y),
			static_cast<float>(origin_off_z));
}

Vector3 GigantFloatingOrigin::local_from_global(int64_t p_chunk_x, int64_t p_chunk_z,
		const Vector3 &p_offset) const {
	return gigant::grid::to_local(p_chunk_x, p_chunk_z,
			static_cast<double>(p_offset.x), static_cast<double>(p_offset.y),
			static_cast<double>(p_offset.z),
			origin_chunk_x, origin_chunk_z,
			origin_off_x, origin_off_y, origin_off_z);
}

Dictionary GigantFloatingOrigin::global_from_local(const Vector3 &p_local) const {
	Dictionary out;
	int64_t chunk_x = 0;
	int64_t chunk_z = 0;
	double off_x = 0.0;
	double off_y = 0.0;
	double off_z = 0.0;
	gigant::grid::to_global(p_local, origin_chunk_x, origin_chunk_z,
			origin_off_x, origin_off_y, origin_off_z,
			chunk_x, chunk_z, off_x, off_y, off_z);
	out["chunk_x"] = chunk_x;
	out["chunk_z"] = chunk_z;
	out["offset"] = Vector3(static_cast<float>(off_x), static_cast<float>(off_y), static_cast<float>(off_z));
	return out;
}

Dictionary GigantFloatingOrigin::_build_report(bool p_applied, const Vector3 &p_offset, double p_distance) const {
	Dictionary report;
	report["applied"] = p_applied;
	report["offset"] = p_offset;
	report["distance"] = p_distance;
	report["threshold"] = shift_threshold;
	report["shifted_nodes"] = static_cast<int64_t>(managed.size());
	report["reset_calls"] = last_reset_calls;
	report["shift_count"] = shift_count;
	report["origin_chunk_x"] = origin_chunk_x;
	report["origin_chunk_z"] = origin_chunk_z;
	report["origin_offset"] = Vector3(static_cast<float>(origin_off_x), static_cast<float>(origin_off_y),
			static_cast<float>(origin_off_z));
	return report;
}

bool GigantFloatingOrigin::update_reference_position(const Vector3 &p_local_position) {
	const double distance = Vector2(p_local_position.x, p_local_position.z).length();
	if (distance <= shift_threshold) {
		last_report = _build_report(false, Vector3(), distance);
		return false;
	}

	// 平移量与方向（ADR-10 §3）：受管节点世界位置 += −(ref.x, 0, ref.z)。
	const Vector3 node_shift = Vector3(-p_local_position.x, 0.0f, -p_local_position.z);

	const int64_t old_chunk_x = origin_chunk_x;
	const int64_t old_chunk_z = origin_chunk_z;
	const Vector3 old_offset(static_cast<float>(origin_off_x), static_cast<float>(origin_off_y),
			static_cast<float>(origin_off_z));

	// 原点前进到参考点全局位置（仅 XZ；Y 不平移）。
	int64_t new_chunk_x = 0;
	int64_t new_chunk_z = 0;
	double new_off_x = 0.0;
	double new_off_y = 0.0;
	double new_off_z = 0.0;
	gigant::grid::to_global(p_local_position, origin_chunk_x, origin_chunk_z,
			origin_off_x, origin_off_y, origin_off_z,
			new_chunk_x, new_chunk_z, new_off_x, new_off_y, new_off_z);

	// 同步平移受管节点，并在平移当帧显式重置物理插值（ADR-01）。
	int64_t shifted_nodes = 0;
	int64_t resets = 0;
	size_t write_index = 0;
	for (size_t read_index = 0; read_index < managed.size(); read_index++) {
		Object *obj = ObjectDB::get_instance(managed[read_index]);
		Node3D *node = obj != nullptr ? Object::cast_to<Node3D>(obj) : nullptr;
		if (node == nullptr) {
			continue; // 已释放的节点：跳过并从列表移除。
		}
		node->set_global_position(node->get_global_position() + node_shift);
		node->reset_physics_interpolation();
		shifted_nodes++;
		resets++;
		managed[write_index] = managed[read_index];
		write_index++;
	}
	managed.resize(write_index);

	origin_chunk_x = new_chunk_x;
	origin_chunk_z = new_chunk_z;
	origin_off_x = new_off_x;
	origin_off_z = new_off_z;

	shift_count++;
	last_reset_calls = resets;
	total_reset_calls += resets;

	Dictionary report;
	report["applied"] = true;
	report["offset"] = node_shift;
	report["distance"] = distance;
	report["threshold"] = shift_threshold;
	report["shifted_nodes"] = shifted_nodes;
	report["reset_calls"] = resets;
	report["shift_count"] = shift_count;
	report["old_chunk_x"] = old_chunk_x;
	report["old_chunk_z"] = old_chunk_z;
	report["old_offset"] = old_offset;
	report["origin_chunk_x"] = new_chunk_x;
	report["origin_chunk_z"] = new_chunk_z;
	report["origin_offset"] = Vector3(static_cast<float>(new_off_x), static_cast<float>(origin_off_y),
			static_cast<float>(new_off_z));
	last_report = report;

	// 信号在全部节点平移并完成插值重置后发射（ADR-10 §5）。
	emit_signal("origin_shifted", node_shift);
	return true;
}

Dictionary GigantFloatingOrigin::get_last_shift_report() const {
	return last_report;
}

int64_t GigantFloatingOrigin::get_shift_count() const {
	return shift_count;
}

int64_t GigantFloatingOrigin::get_last_reset_calls() const {
	return last_reset_calls;
}

int64_t GigantFloatingOrigin::get_total_reset_calls() const {
	return total_reset_calls;
}

void GigantFloatingOrigin::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_shift_threshold", "meters"), &GigantFloatingOrigin::set_shift_threshold);
	ClassDB::bind_method(D_METHOD("get_shift_threshold"), &GigantFloatingOrigin::get_shift_threshold);
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "shift_threshold"), "set_shift_threshold", "get_shift_threshold");

	ClassDB::bind_method(D_METHOD("register_node", "node"), &GigantFloatingOrigin::register_node);
	ClassDB::bind_method(D_METHOD("unregister_node", "node"), &GigantFloatingOrigin::unregister_node);
	ClassDB::bind_method(D_METHOD("get_managed_nodes"), &GigantFloatingOrigin::get_managed_nodes);
	ClassDB::bind_method(D_METHOD("get_managed_node_count"), &GigantFloatingOrigin::get_managed_node_count);

	ClassDB::bind_method(D_METHOD("set_origin_global", "chunk_x", "chunk_z", "offset"),
			&GigantFloatingOrigin::set_origin_global);
	ClassDB::bind_method(D_METHOD("get_origin_chunk_x"), &GigantFloatingOrigin::get_origin_chunk_x);
	ClassDB::bind_method(D_METHOD("get_origin_chunk_z"), &GigantFloatingOrigin::get_origin_chunk_z);
	ClassDB::bind_method(D_METHOD("get_origin_offset"), &GigantFloatingOrigin::get_origin_offset);

	ClassDB::bind_method(D_METHOD("local_from_global", "chunk_x", "chunk_z", "offset"),
			&GigantFloatingOrigin::local_from_global);
	ClassDB::bind_method(D_METHOD("global_from_local", "local"), &GigantFloatingOrigin::global_from_local);

	ClassDB::bind_method(D_METHOD("update_reference_position", "local_position"),
			&GigantFloatingOrigin::update_reference_position);
	ClassDB::bind_method(D_METHOD("get_last_shift_report"), &GigantFloatingOrigin::get_last_shift_report);
	ClassDB::bind_method(D_METHOD("get_shift_count"), &GigantFloatingOrigin::get_shift_count);
	ClassDB::bind_method(D_METHOD("get_last_reset_calls"), &GigantFloatingOrigin::get_last_reset_calls);
	ClassDB::bind_method(D_METHOD("get_total_reset_calls"), &GigantFloatingOrigin::get_total_reset_calls);

	// origin_shifted(offset: Vector3)：施加给受管节点的世界平移量（参考点位移的相反数，Y 恒 0）。
	ADD_SIGNAL(MethodInfo("origin_shifted", PropertyInfo(Variant::VECTOR3, "offset")));
}
