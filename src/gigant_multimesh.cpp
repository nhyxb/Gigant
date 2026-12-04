#include "gigant_multimesh.h"

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_string_array.hpp>
#include <godot_cpp/variant/string.hpp>

#include <algorithm>
#include <chrono>

using namespace godot;

bool GigantMultiMeshPool::attach(const Ref<MultiMesh> &p_multimesh, int64_t p_capacity) {
	return attach_with_colors(p_multimesh, p_capacity, false);
}

bool GigantMultiMeshPool::attach_with_colors(const Ref<MultiMesh> &p_multimesh, int64_t p_capacity,
		bool p_use_colors) {
	ERR_FAIL_COND_V_MSG(p_multimesh.is_null(), false, "GigantMultiMeshPool: multimesh must not be null.");
	ERR_FAIL_COND_V_MSG(p_capacity <= 0 || p_capacity > INT32_MAX, false,
			"GigantMultiMeshPool: capacity must be in (0, INT32_MAX].");

	// 重复 attach：先清空旧映射状态，再重分配缓冲。
	clear();

	multimesh = p_multimesh;
	capacity = static_cast<int32_t>(p_capacity);
	use_colors = p_use_colors;

	// 缓冲一次性分配：此后 instance_count 不再变化（ADR-13 §3），
	// 初始分配不计入 buffer_uploads（该计数只统计 set_buffer 整缓冲重传，恒为 0）。
	multimesh->set_transform_format(MultiMesh::TRANSFORM_3D);
	multimesh->set_use_colors(use_colors);
	multimesh->set_instance_count(capacity);
	multimesh->set_visible_instance_count(0);
	allocations++;
	return true;
}

int64_t GigantMultiMeshPool::get_capacity() const {
	return capacity;
}

int64_t GigantMultiMeshPool::get_active_count() const {
	return active;
}

bool GigantMultiMeshPool::add_instance(int64_t p_logical_id, const Transform3D &p_transform) {
	return add_instance_colored(p_logical_id, p_transform, Color(1.0f, 1.0f, 1.0f, 1.0f));
}

bool GigantMultiMeshPool::add_instance_colored(int64_t p_logical_id, const Transform3D &p_transform,
		const Color &p_color) {
	ERR_FAIL_COND_V_MSG(multimesh.is_null(), false, "GigantMultiMeshPool: not attached.");
	ERR_FAIL_COND_V_MSG(active >= capacity, false, "GigantMultiMeshPool: capacity exceeded.");
	ERR_FAIL_COND_V_MSG(index_of_id.has(p_logical_id), false,
			"GigantMultiMeshPool: duplicate logical id.");

	const int32_t index = active;
	index_of_id.insert(p_logical_id, index);
	id_at_index.push_back(p_logical_id);
	transform_at_index.push_back(p_transform);
	if (use_colors) {
		color_at_index.push_back(p_color);
		multimesh->set_instance_color(index, p_color);
	}
	active++;

	// 填充写入走单实例接口（与移除同一路径；从不调用 set_buffer）。
	multimesh->set_instance_transform(index, p_transform);
	transform_updates++;
	multimesh->set_visible_instance_count(active);
	visible_count_updates++;
	adds++;
	return true;
}

void GigantMultiMeshPool::_remove_mapped(int64_t p_logical_id, int32_t p_index) {
	const int32_t tail = active - 1;

	if (p_index < tail) {
		// 尾部交换：把末尾活跃实例写入被移除槽位——仅此一次 RS 写入（ADR-13 §3）。
		const int64_t tail_id = id_at_index[tail];
		const Transform3D tail_transform = transform_at_index[tail];

		multimesh->set_instance_transform(p_index, tail_transform);
		transform_updates++;
		if (use_colors) {
			const Color tail_color = color_at_index[tail];
			multimesh->set_instance_color(p_index, tail_color);
			color_at_index[p_index] = tail_color;
		}

		id_at_index[p_index] = tail_id;
		transform_at_index[p_index] = tail_transform;
		index_of_id.insert(tail_id, p_index);
	}
	// p_index == tail：移除的正是尾部实例，槽位随 pop 收缩，无变换写入。

	index_of_id.erase(p_logical_id);
	id_at_index.pop_back();
	transform_at_index.pop_back();
	if (use_colors) {
		color_at_index.pop_back();
	}
	active--;

	multimesh->set_visible_instance_count(active);
	visible_count_updates++;
	removals++;
}

bool GigantMultiMeshPool::remove_instance(int64_t p_logical_id) {
	ERR_FAIL_COND_V_MSG(multimesh.is_null(), false, "GigantMultiMeshPool: not attached.");
	const int32_t *index_ptr = index_of_id.getptr(p_logical_id);
	if (index_ptr == nullptr || *index_ptr >= active) {
		return false;
	}
	_remove_mapped(p_logical_id, *index_ptr);
	return true;
}

bool GigantMultiMeshPool::update_instance_transform(int64_t p_logical_id, const Transform3D &p_transform) {
	const int64_t index = get_instance_index(p_logical_id);
	if (index < 0 || multimesh.is_null()) {
		return false;
	}
	transform_at_index[index] = p_transform;
	multimesh->set_instance_transform(index, p_transform);
	++transform_updates;
	return true;
}

bool GigantMultiMeshPool::update_instance_color(int64_t p_logical_id, const Color &p_color) {
	const int64_t index = get_instance_index(p_logical_id);
	if (!use_colors || index < 0) {
		return false;
	}
	color_at_index[index] = p_color;
	multimesh->set_instance_color(index, p_color);
	return true;
}

Dictionary GigantMultiMeshPool::remove_batch(const PackedInt64Array &p_logical_ids) {
	Dictionary out;
	ERR_FAIL_COND_V_MSG(multimesh.is_null(), out, "GigantMultiMeshPool: not attached.");

	const int64_t before_updates = transform_updates;
	const int64_t before_visible_updates = visible_count_updates;

	int64_t removed = 0;
	const int64_t t0 = std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now().time_since_epoch()).count();
	for (int64_t id : p_logical_ids) {
		const int32_t *index_ptr = index_of_id.getptr(id);
		if (index_ptr == nullptr || *index_ptr >= active) {
			continue; // 不存在（或已被本批早前移除收缩出有效区）的 ID 跳过。
		}
		_remove_mapped(id, *index_ptr);
		removed++;
	}
	const int64_t elapsed = std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now().time_since_epoch()).count() - t0;

	out["removed"] = removed;
	out["elapsed_usec"] = elapsed;
	out["transform_updates"] = transform_updates - before_updates;
	out["visible_count_updates"] = visible_count_updates - before_visible_updates;
	out["buffer_uploads"] = buffer_uploads; // 恒 0：生命周期内从不调用 set_buffer。
	return out;
}

int64_t GigantMultiMeshPool::get_instance_index(int64_t p_logical_id) const {
	const int32_t *index_ptr = index_of_id.getptr(p_logical_id);
	if (index_ptr == nullptr || *index_ptr >= active) {
		return -1;
	}
	return *index_ptr;
}

int64_t GigantMultiMeshPool::get_logical_id_at(int64_t p_index) const {
	if (p_index < 0 || p_index >= active) {
		return -1;
	}
	return id_at_index[static_cast<size_t>(p_index)];
}

Transform3D GigantMultiMeshPool::get_transform_by_index(int64_t p_index) const {
	if (p_index < 0 || p_index >= active) {
		return Transform3D();
	}
	return transform_at_index[static_cast<size_t>(p_index)];
}

Dictionary GigantMultiMeshPool::verify_mapping() const {
	Dictionary out;
	PackedStringArray errors;

	const int32_t visible = multimesh.is_valid() ? multimesh->get_visible_instance_count() : -1;

	// 计数一致性与可见数一致性。
	if (static_cast<int64_t>(index_of_id.size()) != active) {
		errors.append(String("forward map size %d != active %d").format(
				Array::make(index_of_id.size(), active)));
	}
	if (static_cast<int64_t>(id_at_index.size()) != active) {
		errors.append("reverse map size != active");
	}
	if (multimesh.is_null()) {
		errors.append("not attached");
	} else if (visible != active) {
		errors.append(String("multimesh visible_instance_count %d != active %d").format(
				Array::make(visible, active)));
	}

	// 正向逐项：逻辑 ID → 索引落在 [0, active) 且反向互查一致。
	int64_t checked = 0;
	for (const KeyValue<int64_t, int32_t> &entry : index_of_id) {
		const int64_t id = entry.key;
		const int32_t index = entry.value;
		if (index < 0 || index >= active) {
			errors.append(String("logical id %d maps to out-of-range index %d").format(Array::make(id, index)));
			continue;
		}
		if (id_at_index[static_cast<size_t>(index)] != id) {
			errors.append(String("reverse lookup mismatch at index %d").format(Array::make(index)));
			continue;
		}
		checked++;
	}

	// 反向逐项：索引 → 逻辑 ID 在正向表中且互查一致（补全双向闭环）。
	if (static_cast<int64_t>(id_at_index.size()) == active) {
		for (int32_t index = 0; index < active; index++) {
			const int64_t id = id_at_index[static_cast<size_t>(index)];
			const int32_t *index_ptr = index_of_id.getptr(id);
			if (index_ptr == nullptr) {
				errors.append(String("logical id %d at index %d missing from forward map").format(
						Array::make(id, index)));
			} else if (*index_ptr != index) {
				errors.append(String("logical id %d forward index %d != %d").format(
						Array::make(id, *index_ptr, index)));
			}
		}
	}

	out["consistent"] = errors.is_empty() && checked == active
			&& static_cast<int64_t>(index_of_id.size()) == active;
	out["checked_pairs"] = checked;
	out["active_count"] = active;
	out["visible_count"] = visible;
	out["capacity"] = capacity;
	out["errors"] = errors;
	return out;
}

Dictionary GigantMultiMeshPool::get_metrics() const {
	Dictionary out;
	out["adds"] = adds;
	out["removals"] = removals;
	out["transform_updates"] = transform_updates;
	out["visible_count_updates"] = visible_count_updates;
	out["buffer_uploads"] = buffer_uploads;
	out["allocations"] = allocations;
	return out;
}

int64_t GigantMultiMeshPool::shift_all_transforms(const Vector3 &p_offset) {
	if (multimesh.is_null() || active == 0) {
		return 0;
	}
	for (int32_t i = 0; i < active; i++) {
		transform_at_index[(size_t)i].origin += p_offset;
		multimesh->set_instance_transform(i, transform_at_index[(size_t)i]);
	}
	transform_updates += active;
	return active;
}

void GigantMultiMeshPool::clear() {
	index_of_id.clear();
	id_at_index.clear();
	transform_at_index.clear();
	color_at_index.clear();
	use_colors = false;
	active = 0;
	capacity = 0;
	multimesh.unref();
}

void GigantMultiMeshPool::reset() {
	// 软复位：保留缓冲容量与 MultiMesh 附加，仅清空映射与活跃实例（ADR-13 §2）。
	ERR_FAIL_COND_MSG(multimesh.is_null(), "GigantMultiMeshPool: not attached.");
	index_of_id.clear();
	id_at_index.clear();
	transform_at_index.clear();
	color_at_index.clear();
	active = 0;
	multimesh->set_visible_instance_count(0);
	visible_count_updates++;
}

void GigantMultiMeshPool::_bind_methods() {
	ClassDB::bind_method(D_METHOD("attach", "multimesh", "capacity"), &GigantMultiMeshPool::attach);
	ClassDB::bind_method(D_METHOD("attach_with_colors", "multimesh", "capacity", "use_colors"),
			&GigantMultiMeshPool::attach_with_colors);
	ClassDB::bind_method(D_METHOD("get_capacity"), &GigantMultiMeshPool::get_capacity);
	ClassDB::bind_method(D_METHOD("get_active_count"), &GigantMultiMeshPool::get_active_count);
	ClassDB::bind_method(D_METHOD("add_instance", "logical_id", "transform"),
			&GigantMultiMeshPool::add_instance);
	ClassDB::bind_method(D_METHOD("add_instance_colored", "logical_id", "transform", "color"),
			&GigantMultiMeshPool::add_instance_colored);
	ClassDB::bind_method(D_METHOD("remove_instance", "logical_id"), &GigantMultiMeshPool::remove_instance);
	ClassDB::bind_method(D_METHOD("remove_batch", "logical_ids"), &GigantMultiMeshPool::remove_batch);
	ClassDB::bind_method(D_METHOD("shift_all_transforms", "offset"),
			&GigantMultiMeshPool::shift_all_transforms);
	ClassDB::bind_method(D_METHOD("get_instance_index", "logical_id"),
			&GigantMultiMeshPool::get_instance_index);
	ClassDB::bind_method(D_METHOD("get_logical_id_at", "index"), &GigantMultiMeshPool::get_logical_id_at);
	ClassDB::bind_method(D_METHOD("get_transform_by_index", "index"),
			&GigantMultiMeshPool::get_transform_by_index);
	ClassDB::bind_method(D_METHOD("verify_mapping"), &GigantMultiMeshPool::verify_mapping);
	ClassDB::bind_method(D_METHOD("get_metrics"), &GigantMultiMeshPool::get_metrics);
	ClassDB::bind_method(D_METHOD("reset"), &GigantMultiMeshPool::reset);
	ClassDB::bind_method(D_METHOD("clear"), &GigantMultiMeshPool::clear);
}
