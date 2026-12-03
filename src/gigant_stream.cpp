#include "gigant_stream.h"

#include "gigant_giant.h"
#include "gigant_grid.h"

#include <godot_cpp/classes/collision_shape3d.hpp>
#include <godot_cpp/classes/height_map_shape3d.hpp>
#include <godot_cpp/classes/node3d.hpp>
#include <godot_cpp/classes/thread.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/core/memory.hpp>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <utility>

using namespace godot;

namespace {
constexpr int64_t CHUNK_M = gigant::grid::CHUNK_SIZE;

String _i(int64_t p_v) {
	return String::num_int64(p_v);
}

int64_t floor_div_i64(int64_t p_a, int64_t p_b) {
	int64_t q = p_a / p_b;
	int64_t r = p_a % p_b;
	if (r != 0 && ((r < 0) != (p_b < 0))) {
		q -= 1;
	}
	return q;
}

double distance_to_chunk_axis(double p_center, int64_t p_chunk) {
	const double start = double(p_chunk * CHUNK_M);
	return std::clamp(p_center, start, start + CHUNK_M) - p_center;
}
} // namespace

GigantStreamScheduler::GigantStreamScheduler() {
}

GigantStreamScheduler::~GigantStreamScheduler() {
	// 场景树拆除前先收线程池（join 后无任何在途任务引用本对象）。
	_stop_pool();
}

// ---- 线程池 ----

void GigantStreamScheduler::_worker_loop() {
	while (true) {
		std::function<void()> job;
		{
			std::unique_lock<std::mutex> lock(job_mutex);
			job_cv.wait(lock, [this]() { return pool_stop.load() || !job_queue.empty(); });
			if (pool_stop.load() && job_queue.empty()) {
				return;
			}
			job = std::move(job_queue.front());
			job_queue.pop_front();
		}
		job(); // 纯数据计算，无 SceneTree 引用（ISS-06 结构性保证）
	}
}

void GigantStreamScheduler::_enqueue_chunk_job(const ChunkKey &p_key) {
	// 捕获共享权威源（RefCounted 原子引用计数，跨线程安全）；不捕获任何 Node。
	const Ref<GigantTerrainHeight> height = this->height;
	// L1 城市生成器（const 纯数据，后台线程安全；ADR-16 §10）。S0/S1 圈才生成。
	const Ref<GigantCityGenerator> city = this->city_gen;
	const bool want_city = city.is_valid() && p_key.ring != RING_PHYSICS && p_key.ring != RING_S2;
	pending_jobs.fetch_add(1);
	{
		std::unique_lock<std::mutex> lock(job_mutex);
		auto job = [this, p_key, height, city, want_city]() {
			JobResult result;
			result.key = p_key;
			if (want_city && !(city_ring_mask.load() & (1 << p_key.ring))) {
				result.cancelled = true;
			} else {
				result.ran_off_main = !Thread::is_main_thread();
				result.data = _bake_payload(p_key, result.ran_off_main, result.compute_usec);
				if (want_city) {
					// 城市区块负载（纯数据；const 无共享可变态，并发安全）。
					const auto t0 = std::chrono::steady_clock::now();
					result.city = city->generate_chunk(p_key.x, p_key.z);
					result.has_city = true;
					result.city_usec = (double)std::chrono::duration_cast<std::chrono::microseconds>(
							std::chrono::steady_clock::now() - t0).count();
				}
			}
			{
				std::unique_lock<std::mutex> rlock(result_mutex);
				ready_results.push_back(std::move(result));
			}
			pending_jobs.fetch_sub(1);
		};
		if (p_key.ring == RING_PHYSICS || (want_city && city_prefetch_detail < city_detail && p_key.ring <= city_detail)) {
			job_queue.push_front(std::move(job));
		} else {
			job_queue.push_back(std::move(job));
		}
	}
	job_cv.notify_one();
}

void GigantStreamScheduler::_stop_pool() {
	{
		std::unique_lock<std::mutex> lock(job_mutex);
		pool_stop.store(true);
		job_queue.clear();
	}
	job_cv.notify_all();
	for (std::thread &t : workers) {
		if (t.joinable()) {
			t.join();
		}
	}
	workers.clear();
}

// ---- 生命周期 ----

bool GigantStreamScheduler::setup(const Ref<GigantQualityProfile> &p_profile,
		const Ref<GigantTerrainHeight> &p_height) {
	ERR_FAIL_COND_V_MSG(initialized, false, "GigantStreamScheduler.setup: already initialized");
	ERR_FAIL_COND_V_MSG(p_profile.is_null(), false,
			"GigantStreamScheduler.setup: profile must not be null");
	ERR_FAIL_COND_V_MSG(!p_profile->is_loaded(), false,
			"GigantStreamScheduler.setup: profile is not loaded");
	ERR_FAIL_COND_V_MSG(p_height.is_null(), false,
			"GigantStreamScheduler.setup: height authority must not be null");

	height = p_height;
	ring_radius_m[RING_PHYSICS] = p_profile->get_physics_radius_m();
	ring_radius_m[RING_S0] = p_profile->get_s0_fine_render_radius_m();
	ring_radius_m[RING_S1] = p_profile->get_s1_far_lod_radius_m();
	ring_radius_m[RING_S2] = p_profile->get_s2_roaming_base_radius_m();
	lru_cap = p_profile->get_lru_chunk_cache_max();

	// 线程池（后台纯数据计算；线程数 = Profile 上限，对齐设计文档 §二 L2）。
	const int64_t threads = p_profile->get_background_threads_max();
	for (int64_t i = 0; i < threads; i++) {
		workers.emplace_back([this]() { _worker_loop(); });
	}

	// 物理圈容器（主线程；区块体挂其下）。
	Node3D *root = memnew(Node3D);
	root->set_name("PhysicsRingRoot");
	ring_root = root;
	add_child(root);

	initialized = true;
	dirty = true;
	return true;
}

void GigantStreamScheduler::set_city_generator(const Ref<GigantCityGenerator> &p_gen) {
	ERR_FAIL_COND_MSG(!initialized,
			"GigantStreamScheduler.set_city_generator: call setup() first");
	ERR_FAIL_COND_MSG(p_gen.is_null(),
			"GigantStreamScheduler.set_city_generator: generator must not be null");
	// 后台 worker 经入队时捕获的 Ref 访问生成器（写侧加锁，读侧无竞争）。
	{
		std::unique_lock<std::mutex> lock(job_mutex);
		city_gen = p_gen;
	}
}

void GigantStreamScheduler::set_giant_scale(double p_scale) {
	ERR_FAIL_COND_MSG(!std::isfinite(p_scale) || p_scale < 0.0, "GigantStreamScheduler.set_giant_scale: scale must be finite and >= 0");
	if (p_scale != giant_scale || synced_roaming_radius_m >= 0.0) {
		giant_scale = p_scale;
		synced_roaming_radius_m = -1.0;
		if (center_set) {
			_recompute_wanted_sets();
		} else {
			dirty = true;
		}
	}
}

void GigantStreamScheduler::sync_giant(const Ref<GigantGiantSimulation> &p_giant) {
	if (!initialized || p_giant.is_null() || !p_giant->has_player()) {
		return;
	}
	const bool entering_on_demand = synced_roaming_radius_m < 0.0;
	synced_roaming_radius_m = p_giant->get_roaming_radius_m();
	const auto &center = p_giant->get_player_center();
	synced_roaming_center_x = double(center.chunk_x) * CHUNK_M + center.x;
	synced_roaming_center_z = double(center.chunk_z) * CHUNK_M + center.z;
	if (entering_on_demand) {
		_update_ring_coverage(RING_S2, {});
	}
}

void GigantStreamScheduler::set_city_detail(int64_t p_detail, int64_t p_prefetch_detail) {
	ERR_FAIL_COND(p_detail < 0 || p_detail > 2);
	p_prefetch_detail = p_prefetch_detail < 0 ? p_detail : std::clamp(p_prefetch_detail, int64_t(0), p_detail);
	if (city_detail == p_detail && city_prefetch_detail == p_prefetch_detail) {
		return;
	}
	city_detail = p_detail;
	city_prefetch_detail = p_prefetch_detail;
	_update_city_ring_mask(p_detail);
	if (center_set) {
		_recompute_wanted_sets();
	} else {
		dirty = true;
	}
}

void GigantStreamScheduler::set_palette_ring(double p_radius_m) {
	ERR_FAIL_COND_MSG(!std::isfinite(p_radius_m) || (p_radius_m != 0.0 && p_radius_m < 128.0),
			"GigantStreamScheduler.set_palette_ring: radius must be 0 or at least 128 m");
	if (p_radius_m == palette_ring_m) {
		return;
	}
	palette_ring_m = p_radius_m;
	_update_city_ring_mask(city_detail);
	if (center_set) {
		_recompute_wanted_sets();
	} else {
		dirty = true;
	}
}

void GigantStreamScheduler::_update_city_ring_mask(int64_t p_detail) {
	uint32_t mask = 0;
	for (int64_t ring : { RING_S0, RING_S1 }) {
		// Background jobs only bake city payloads for rings that will be shown.
		const bool shown = ring > city_prefetch_detail || (ring == RING_S0 && palette_ring_m > 0.0 && p_detail < 2);
		if (shown) {
			mask |= 1 << ring;
		}
	}
	city_ring_mask.store(mask);
}

bool GigantStreamScheduler::city_prefetch_ready() const {
	for (int64_t ring = city_prefetch_detail + 1; ring <= city_detail; ++ring) {
		if (wanted[ring].chunk_count == 0 || wanted[ring].chunk_count != int64_t(active[ring].size())) {
			return false;
		}
	}
	return true;
}

double GigantStreamScheduler::_effective_radius(int64_t p_ring) const {
	// Single buildings stay off once the city becomes a surface texture.
	if (p_ring == RING_S0 && palette_ring_m > 0.0 && city_detail < 2) {
		return std::min(ring_radius_m[RING_S0], palette_ring_m);
	}
	if (p_ring == RING_S0 || p_ring == RING_S1) {
		if (p_ring <= city_prefetch_detail) {
			return 0.0;
		}
		if (p_ring <= city_detail) {
			return std::min(ring_radius_m[p_ring], std::max(128.0, ring_radius_m[RING_PHYSICS]));
		}
	}
	if (p_ring != RING_S2) {
		return ring_radius_m[p_ring];
	}
	return synced_roaming_radius_m >= 0.0 ? synced_roaming_radius_m : ring_radius_m[RING_S2] * giant_scale;
}

void GigantStreamScheduler::set_max_commits_per_frame(int64_t p_max) {
	ERR_FAIL_COND_MSG(p_max < 1, "GigantStreamScheduler.set_max_commits_per_frame: must be >= 1");
	max_commits_per_frame = p_max;
}

void GigantStreamScheduler::set_max_city_commits_per_frame(int64_t p_max) {
	ERR_FAIL_COND_MSG(p_max < 0, "GigantStreamScheduler.set_max_city_commits_per_frame: must be >= 0");
	max_city_commits_per_frame = p_max;
}

void GigantStreamScheduler::set_max_near_city_commits_per_frame(int64_t p_max) {
	ERR_FAIL_COND(p_max < 0);
	max_near_city_commits_per_frame = p_max;
}

void GigantStreamScheduler::set_recenter_threshold_m(double p_meters) {
	ERR_FAIL_COND_MSG(p_meters <= 0.0, "GigantStreamScheduler.set_recenter_threshold_m: must be > 0");
	recenter_threshold_m = p_meters;
}

void GigantStreamScheduler::set_center_global(int64_t p_chunk_x, int64_t p_chunk_z,
		const Vector3 &p_offset) {
	if (!initialized) {
		return;
	}
	int64_t cx = p_chunk_x;
	int64_t cz = p_chunk_z;
	double ox = (double)p_offset.x;
	double oz = (double)p_offset.z;
	gigant::grid::normalize(cx, cz, ox, oz);
	const double gx = (double)cx * (double)CHUNK_M + ox;
	const double gz = (double)cz * (double)CHUNK_M + oz;

	if (!dirty && center_set) {
		const double dx = gx - center_gx;
		const double dz = gz - center_gz;
		if (std::sqrt(dx * dx + dz * dz) < recenter_threshold_m) {
			return; // 稳态 no-op（每帧调用的低成本路径）
		}
	}
	center_gx = gx;
	center_gz = gz;
	center_set = true;
	dirty = false;
	_recompute_wanted_sets();
}

GigantStreamScheduler::ChunkSpan GigantStreamScheduler::RingCoverage::row_at(int64_t p_z) const {
	const int64_t index = p_z - first_z;
	return index >= 0 && index < int64_t(rows.size()) ? rows[size_t(index)] : ChunkSpan{};
}

bool GigantStreamScheduler::RingCoverage::contains(const ChunkKey &p_key) const {
	const ChunkSpan row = row_at(p_key.z);
	return p_key.x >= row.begin && p_key.x < row.end;
}

void GigantStreamScheduler::_recompute_wanted_sets() {
	for (int32_t ring = 0; ring < RING_COUNT; ++ring) {
		// An attached giant queries S2 directly without loading manifests.
		const double radius = ring == RING_S2 && synced_roaming_radius_m >= 0.0 ? 0.0 : _effective_radius(ring);
		_update_ring_coverage(ring, _build_ring_coverage(radius));
	}
}

GigantStreamScheduler::RingCoverage GigantStreamScheduler::_build_ring_coverage(double p_radius) const {
	RingCoverage coverage;
	if (p_radius <= 0.0) {
		return coverage;
	}
	// Include chunks whose closed bounds touch the circle at a grid edge.
	const int64_t min_x = floor_div_i64(int64_t(std::floor(center_gx - p_radius)) - CHUNK_M + 1, CHUNK_M);
	const int64_t max_x = floor_div_i64(int64_t(std::floor(center_gx + p_radius)) + CHUNK_M - 1, CHUNK_M);
	const int64_t min_z = floor_div_i64(int64_t(std::floor(center_gz - p_radius)) - CHUNK_M + 1, CHUNK_M);
	const int64_t max_z = floor_div_i64(int64_t(std::floor(center_gz + p_radius)) + CHUNK_M - 1, CHUNK_M);
	const int64_t center_x = floor_div_i64(int64_t(std::floor(center_gx)), CHUNK_M);
	const double radius_squared = p_radius * p_radius;
	coverage.first_z = min_z;
	coverage.rows.resize(size_t(max_z - min_z + 1));
	for (int64_t z = min_z; z <= max_z; ++z) {
		const double dz = distance_to_chunk_axis(center_gz, z);
		const double dz_squared = dz * dz;
		if (dz_squared > radius_squared) {
			continue;
		}
		const auto intersects = [this, dz_squared, radius_squared](int64_t x) {
			const double dx = distance_to_chunk_axis(center_gx, x);
			return dx * dx + dz_squared <= radius_squared;
		};
		// The center column intersects this row. Find each edge with the
		// same inclusive distance test as is_chunk_in_ring().
		int64_t lo = min_x;
		int64_t hi = center_x;
		while (lo < hi) {
			const int64_t mid = lo + (hi - lo) / 2;
			if (intersects(mid)) {
				hi = mid;
			} else {
				lo = mid + 1;
			}
		}
		const int64_t begin = lo;
		lo = center_x;
		hi = max_x;
		while (lo < hi) {
			const int64_t mid = lo + (hi - lo + 1) / 2;
			if (intersects(mid)) {
				lo = mid;
			} else {
				hi = mid - 1;
			}
		}
		const int64_t end = lo + 1;
		coverage.rows[size_t(z - min_z)] = { begin, end };
		coverage.chunk_count += end - begin;
	}
	return coverage;
}

void GigantStreamScheduler::_update_ring_coverage(int32_t p_ring, RingCoverage p_next) {
	const RingCoverage previous = std::exchange(wanted[p_ring], std::move(p_next));
	const auto for_each_difference = [p_ring](const RingCoverage &from, const RingCoverage &exclude, auto apply) {
		for (size_t i = 0; i < from.rows.size(); ++i) {
			const int64_t z = from.first_z + int64_t(i);
			const ChunkSpan row = from.rows[i];
			const ChunkSpan other = exclude.row_at(z);
			for (int64_t x = row.begin; x < std::min(row.end, other.begin); ++x) {
				apply(ChunkKey{ x, z, p_ring });
			}
			for (int64_t x = std::max(row.begin, other.end); x < row.end; ++x) {
				apply(ChunkKey{ x, z, p_ring });
			}
		}
	};
	for_each_difference(previous, wanted[p_ring], [this](const ChunkKey &key) { _deactivate_chunk(key); });
	for_each_difference(wanted[p_ring], previous, [this](const ChunkKey &key) { _request_chunk(key); });
}

void GigantStreamScheduler::_request_chunk(const ChunkKey &p_key) {
	const int32_t ring = p_key.ring;
	if (active[ring].count(p_key) || !inflight.insert(p_key).second) {
		return;
	}
	JobResult hit;
	if (_cache_touch(p_key, hit)) {
		lru_hits += 1;
		ring_cache_hits[ring] += 1;
		hit.key = p_key;
		std::unique_lock<std::mutex> rlock(result_mutex);
		ready_results.push_back(std::move(hit));
	} else {
		lru_misses += 1;
		ring_cache_misses[ring] += 1;
		_enqueue_chunk_job(p_key);
	}
}

void GigantStreamScheduler::_deactivate_chunk(const ChunkKey &p_key) {
	const size_t ring = (size_t)p_key.ring;
	auto it = active[ring].find(p_key);
	if (it == active[ring].end()) {
		return;
	}
	ActiveChunk chunk = std::move(it->second);
	active[ring].erase(it);
	unloaded_total[ring] += 1;
	const bool had_city = chunk.has_city;
	// 负载进 LRU 缓存（数据保留，节点不保留——节点生命周期只属于活跃集；
	// 烘焙线程证据随负载保留，供缓存重挂后的 ISS-06 断言链）。
	_cache_put(p_key, chunk);
	if (chunk.body != nullptr) {
		_remove_footprint_exception(chunk.body->get_rid());
		// 节点释放统一走主线程批量提交（ISS-06）。
		pending_unloads.push_back(chunk.body);
	}
	if (had_city) {
		emit_signal("city_chunk_deactivated", (int64_t)p_key.ring, p_key.x, p_key.z);
	}
}

void GigantStreamScheduler::_activate_chunk(const JobResult &p_result) {
	const size_t ring = (size_t)p_result.key.ring;
	ActiveChunk chunk;
	chunk.data = p_result.data;
	chunk.compute_usec = p_result.compute_usec;
	chunk.from_cache = p_result.from_cache;
	chunk.ran_off_main = p_result.ran_off_main;
	chunk.city = p_result.city;
	chunk.has_city = p_result.has_city;
	chunk.city_usec = p_result.city_usec;
	tasks_total += 1;
	if (p_result.ran_off_main) {
		tasks_off_main += 1;
	}
	if (p_result.has_city) {
		// 城市负载统计（主线程提交路径累计；ADR-16 §10.4）。
		city_chunks_total += 1;
		city_gen_usec_total += p_result.city_usec;
		if (p_result.city_usec > city_gen_usec_max) {
			city_gen_usec_max = p_result.city_usec;
		}
		const Dictionary counts = p_result.city["counts"];
		city_buildings_total += (int64_t)counts["buildings"];
		city_blocks_total += (int64_t)counts["blocks"];
	}
	if (p_result.key.ring == RING_PHYSICS) {
		// ADR-05 方案 B：静态 HeightMapShape3D，map_data 载入时一次写入、运行时零覆写。
		StaticBody3D *body = memnew(StaticBody3D);
		body->set_name(String("PhysChunk_") + _i(p_result.key.x) + "_" + _i(p_result.key.z));
		CollisionShape3D *cs = memnew(CollisionShape3D);
		Ref<HeightMapShape3D> shape;
		shape.instantiate();
		shape->set_map_width((int32_t)(PHYS_CELLS_PER_SIDE + 1));
		shape->set_map_depth((int32_t)(PHYS_CELLS_PER_SIDE + 1));
		shape->set_map_data(p_result.data);
		physics_map_writes += 1; // 每区块恰一次；physics_map_overwrites 恒 0（结构保证）
		cs->set_shape(shape);
		body->add_child(cs);
		// 中心锚定（与 PoC-01 口径一致）：区块 (cx,cz) 中心 = (cx*64+32, 0, cz*64+32)。
		const double ogx = (double)origin_chunk_x * CHUNK_M + origin_off_x;
		const double ogz = (double)origin_chunk_z * CHUNK_M + origin_off_z;
		body->set_position(Vector3(
				(float)((double)(p_result.key.x * CHUNK_M + CHUNK_M / 2) - ogx),
				-origin_off_y,
				(float)((double)(p_result.key.z * CHUNK_M + CHUNK_M / 2) - ogz)));
		ring_root->add_child(body);
		chunk.body = body;
	}
	active[ring][p_result.key] = std::move(chunk);
	loaded_total[ring] += 1;
	if (p_result.has_city) {
		emit_signal("city_chunk_activated", (int64_t)p_result.key.ring,
				p_result.key.x, p_result.key.z, p_result.city);
	}
}

// ---- LRU ----

void GigantStreamScheduler::_cache_put(const ChunkKey &p_key, const ActiveChunk &p_chunk) {
	auto it = lru_map.find(p_key);
	if (it != lru_map.end()) {
		// 重复卸载：更新数据并触碰。
		it->second.data = p_chunk.data;
		it->second.compute_usec = p_chunk.compute_usec;
		it->second.city = p_chunk.city;
		it->second.has_city = p_chunk.has_city;
		it->second.city_usec = p_chunk.city_usec;
		lru_order.erase(it->second.lru_it);
		lru_order.push_front(p_key);
		it->second.lru_it = lru_order.begin();
		return;
	}
	lru_order.push_front(p_key);
	CacheEntry entry;
	entry.data = p_chunk.data;
	entry.compute_usec = p_chunk.compute_usec;
	entry.ran_off_main = p_chunk.ran_off_main;
	entry.city = p_chunk.city;
	entry.has_city = p_chunk.has_city;
	entry.city_usec = p_chunk.city_usec;
	entry.lru_it = lru_order.begin();
	lru_map.emplace(p_key, std::move(entry));
	_cache_evict_to_cap();
}

bool GigantStreamScheduler::_cache_touch(const ChunkKey &p_key, JobResult &r_out) {
	auto it = lru_map.find(p_key);
	if (it == lru_map.end()) {
		return false;
	}
	// 移至队首（最近使用）。
	lru_order.erase(it->second.lru_it);
	lru_order.push_front(p_key);
	it->second.lru_it = lru_order.begin();
	r_out.data = it->second.data;
	r_out.compute_usec = it->second.compute_usec;
	r_out.ran_off_main = it->second.ran_off_main;
	r_out.city = it->second.city;
	r_out.has_city = it->second.has_city;
	r_out.city_usec = it->second.city_usec;
	r_out.from_cache = true;
	// 命中即出缓存（负载回到活跃集；缓存只存非活跃数据）。
	lru_order.erase(it->second.lru_it);
	lru_map.erase(it);
	return true;
}

void GigantStreamScheduler::_cache_evict_to_cap() {
	while ((int64_t)lru_map.size() > lru_cap) {
		const ChunkKey victim = lru_order.back();
		lru_order.pop_back();
		lru_map.erase(victim);
		lru_evictions += 1;
	}
}

// ---- 数据负载（后台纯计算）----

PackedFloat32Array GigantStreamScheduler::_bake_payload(const ChunkKey &p_key,
		bool p_off_main, double &r_usec) const {
	const auto t0 = std::chrono::steady_clock::now();
	PackedFloat32Array out;
	if (p_key.ring == RING_PHYSICS) {
		// 65×65 @1 m 静态高度场（纯净宏观地貌；ADR-05 方案 B——物理不含陨坑差分）。
		const int64_t n = PHYS_CELLS_PER_SIDE + 1;
		const double ox = (double)(p_key.x * CHUNK_M);
		const double oz = (double)(p_key.z * CHUNK_M);
		out.resize(n * n);
		for (int64_t iz = 0; iz < n; iz++) {
			for (int64_t ix = 0; ix < n; ix++) {
				out.set(iz * n + ix, height->sample_world_base(ox + (double)ix, oz + (double)iz));
			}
		}
	} else {
		// S0/S1/S2 骨架清单：3×3 @32 m 宏高度抽样（阶段 2 第二步替换为城市负载）。
		const int64_t n = MANIFEST_CELLS_PER_SIDE + 1;
		const double step = (double)CHUNK_M / (double)MANIFEST_CELLS_PER_SIDE;
		const double ox = (double)(p_key.x * CHUNK_M);
		const double oz = (double)(p_key.z * CHUNK_M);
		out.resize(n * n);
		for (int64_t iz = 0; iz < n; iz++) {
			for (int64_t ix = 0; ix < n; ix++) {
				out.set(iz * n + ix,
						height->sample_world_base(ox + (double)ix * step, oz + (double)iz * step));
			}
		}
	}
	r_usec = (double)std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now() - t0).count();
	(void)p_off_main; // 上层以 Thread::is_main_thread() 记录证据，此参数仅作审计冗余
	return out;
}

// ---- 主线程单帧批量提交（ISS-06）----

void GigantStreamScheduler::_process(double p_delta) {
	if (!initialized) {
		return;
	}
	_process_commit_batch();
}

void GigantStreamScheduler::_process_commit_batch() {
	const auto t0 = std::chrono::steady_clock::now();
	const bool on_main = Thread::is_main_thread();

	// 1) 待释放节点（主线程批量；queue_free 低成本，不占挂载预算）。
	int64_t unmounted = 0;
	while (!pending_unloads.empty()) {
		StaticBody3D *body = pending_unloads.front();
		pending_unloads.pop_front();
		body->queue_free();
		unmounted += 1;
	}

	// 2) 挂载预算：单帧最多 max_commits_per_frame 个物理圈节点操作（建形状为重头）；
	//    若启用 max_city_commits_per_frame > 0，则 S1 远景城市提交亦受单帧预算平滑，S0 仍优先直通。
	int64_t physics_mounts = 0;
	int64_t s0_city_mounts = 0;
	int64_t s1_city_mounts = 0;
	int64_t mounted = 0;
	int64_t physics_mounted_total = 0;

	// 就绪产物一次性取出（互斥窗口最小化）。
	std::deque<JobResult> drained;
	{
		std::unique_lock<std::mutex> rlock(result_mutex);
		while (!mount_backlog.empty()) {
			drained.push_back(std::move(mount_backlog.front()));
			mount_backlog.pop_front();
		}
		while (!ready_results.empty()) {
			drained.push_back(std::move(ready_results.front()));
			ready_results.pop_front();
		}
	}

	std::deque<JobResult> deferred;
	for (JobResult &result : drained) {
		const size_t ring = (size_t)result.key.ring;
		if (result.cancelled) {
			inflight.erase(result.key);
			++discarded_results;
			if (wanted[ring].contains(result.key) && !active[ring].count(result.key)) {
				inflight.insert(result.key);
				_enqueue_chunk_job(result.key);
			}
			continue;
		}
		if (result.key.ring == RING_PHYSICS && physics_mounts >= max_commits_per_frame) {
			deferred.push_back(std::move(result));
			continue;
		}
		if (max_near_city_commits_per_frame > 0 && result.has_city && result.key.ring == RING_S0
				&& s0_city_mounts >= max_near_city_commits_per_frame) {
			deferred.push_back(std::move(result));
			continue;
		}
		if (max_city_commits_per_frame > 0 && result.key.ring == RING_S1
				&& s1_city_mounts >= max_city_commits_per_frame) {
			deferred.push_back(std::move(result));
			continue;
		}
		inflight.erase(result.key); // 在途标记随消费解除（激活或丢弃皆然）
		if (!wanted[ring].contains(result.key)
				|| active[ring].find(result.key) != active[ring].end()) {
			// 已出期望集或重复到达（瞬移折返等）→ 丢弃（非权威卸载路径，不入缓存）。
			discarded_results += 1;
			continue;
		}
		_activate_chunk(result);
		mounted += 1;
		if (result.key.ring == RING_PHYSICS) {
			physics_mounts += 1;
			physics_mounted_total += 1;
		} else if (result.key.ring == RING_S0 && result.has_city) {
			s0_city_mounts += 1;
		} else if (result.key.ring == RING_S1 && result.has_city) {
			s1_city_mounts += 1;
		}
	}
	if (!deferred.empty()) {
		std::unique_lock<std::mutex> rlock(result_mutex);
		for (JobResult &item : deferred) {
			mount_backlog.push_back(std::move(item));
		}
	}

	const int64_t us = std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now() - t0).count();
	commits_total += 1;
	if (on_main) {
		commits_on_main += 1;
	}
	if (mounted > 0 || unmounted > 0) {
		batches += 1;
	}
	last_commit_mounted = mounted;
	last_commit_unmounted = unmounted;
	last_commit_physics_mounted = physics_mounted_total;
	last_commit_usec = us;
}

Dictionary GigantStreamScheduler::on_origin_shifted(const Vector3 &p_offset) {
	Dictionary out;
	if (!initialized) {
		out["error"] = "not initialized";
		return out;
	}
	const auto t0 = std::chrono::steady_clock::now();
	const double ogx = (double)origin_chunk_x * CHUNK_M + origin_off_x - (double)p_offset.x;
	const double ogz = (double)origin_chunk_z * CHUNK_M + origin_off_z - (double)p_offset.z;
	origin_chunk_x = floor_div_i64((int64_t)std::floor(ogx), CHUNK_M);
	origin_chunk_z = floor_div_i64((int64_t)std::floor(ogz), CHUNK_M);
	origin_off_x = ogx - (double)(origin_chunk_x * CHUNK_M);
	origin_off_z = ogz - (double)(origin_chunk_z * CHUNK_M);
	origin_off_y -= p_offset.y;
	if (footprint_proxy) {
		footprint_proxy->set_position(footprint_proxy->get_position() + p_offset);
		footprint_proxy->reset_physics_interpolation();
	}
	// 已挂载物理区块节点同步平移（主线程；受管节点与 ADR-10 语义一致）。
	int64_t shifted = 0;
	for (size_t ring = 0; ring < (size_t)RING_COUNT; ring++) {
		for (auto &kv : active[ring]) {
			if (kv.second.body != nullptr) {
				const Vector3 pos = kv.second.body->get_position();
				kv.second.body->set_position(pos + p_offset);
				shifted += 1;
			}
		}
	}
	const int64_t us = std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now() - t0).count();
	out["elapsed_usec"] = us;
	out["shifted_bodies"] = shifted;
	out["origin_chunk_x"] = origin_chunk_x;
	out["origin_chunk_z"] = origin_chunk_z;
	out["origin_offset"] = Vector3((float)origin_off_x, 0.0f, (float)origin_off_z);
	return out;
}

// ---- 查询面 ----

Dictionary GigantStreamScheduler::get_ring_stats(int64_t p_ring) const {
	Dictionary out;
	ERR_FAIL_COND_V(p_ring < 0 || p_ring >= RING_COUNT, out);
	const size_t ring = (size_t)p_ring;
	const char *names[4] = { "physics", "s0_fine_render", "s1_far_lod", "s2_roaming" };
	out["ring"] = p_ring;
	out["name"] = String(names[ring]);
	out["radius_m"] = _effective_radius(p_ring);
	out["on_demand"] = p_ring == RING_S2 && synced_roaming_radius_m >= 0.0;
	out["giant_scale"] = giant_scale;
	out["active_count"] = (int64_t)active[ring].size();
	out["wanted_count"] = wanted[ring].chunk_count;
	out["loaded_total"] = loaded_total[ring];
	out["unloaded_total"] = unloaded_total[ring];
	out["cache_hits"] = ring_cache_hits[ring];
	out["cache_misses"] = ring_cache_misses[ring];
	int64_t mounted = 0;
	for (const auto &kv : active[ring]) {
		if (kv.second.body != nullptr) {
			mounted += 1;
		}
	}
	out["mounted_nodes"] = mounted;
	return out;
}

Dictionary GigantStreamScheduler::get_chunk_info(int64_t p_ring, int64_t p_chunk_x,
		int64_t p_chunk_z) const {
	Dictionary out;
	ERR_FAIL_COND_V(p_ring < 0 || p_ring >= RING_COUNT, out);
	ChunkKey key;
	key.x = p_chunk_x;
	key.z = p_chunk_z;
	key.ring = (int32_t)p_ring;
	const size_t ring = (size_t)p_ring;
	const auto a = active[ring].find(key);
	const bool is_active = a != active[ring].end();
	out["ring"] = p_ring;
	out["wanted"] = wanted[ring].contains(key);
	out["active"] = is_active;
	out["cached"] = lru_map.find(key) != lru_map.end();
	out["data_size"] = is_active ? (int64_t)a->second.data.size() : 0;
	out["compute_usec"] = is_active ? a->second.compute_usec : 0.0;
	out["from_cache"] = is_active ? a->second.from_cache : false;
	out["has_body"] = is_active && a->second.body != nullptr;
	out["body_position"] = (is_active && a->second.body != nullptr) ? a->second.body->get_position() : Vector3();
	out["has_city"] = is_active && a->second.has_city;
	if (is_active && a->second.has_city) {
		const Dictionary counts = a->second.city["counts"];
		out["city_buildings"] = (int64_t)counts["buildings"];
		out["city_blocks"] = (int64_t)counts["blocks"];
	} else {
		out["city_buildings"] = 0;
		out["city_blocks"] = 0;
	}
	out["city_gen_usec"] = is_active ? a->second.city_usec : 0.0;
	return out;
}

Dictionary GigantStreamScheduler::get_active_city_payload(int64_t p_ring, int64_t p_chunk_x,
		int64_t p_chunk_z) const {
	ERR_FAIL_COND_V(p_ring < 0 || p_ring >= RING_COUNT, Dictionary());
	ChunkKey key;
	key.x = p_chunk_x;
	key.z = p_chunk_z;
	key.ring = (int32_t)p_ring;
	const auto a = active[(size_t)p_ring].find(key);
	if (a == active[(size_t)p_ring].end() || !a->second.has_city) {
		return Dictionary();
	}
	return a->second.city;
}

Dictionary GigantStreamScheduler::get_stats() const {
	Dictionary out;
	out["threads"] = (int64_t)workers.size();
	out["lru_cache_max"] = lru_cap;
	out["lru_cache_size"] = (int64_t)lru_map.size();
	out["lru_hits"] = lru_hits;
	out["lru_misses"] = lru_misses;
	out["lru_evictions"] = lru_evictions;
	out["tasks_total"] = tasks_total;
	out["tasks_off_main"] = tasks_off_main;
	out["commits_total"] = commits_total;
	out["commits_on_main"] = commits_on_main;
	out["batches_with_work"] = batches;
	out["last_commit_mounted"] = last_commit_mounted;
	out["last_commit_unmounted"] = last_commit_unmounted;
	out["last_commit_physics_mounted"] = last_commit_physics_mounted;
	out["last_commit_usec"] = last_commit_usec;
	out["physics_map_writes"] = physics_map_writes;
	out["physics_map_overwrites"] = physics_map_overwrites;
	out["footprint_proxy_builds"] = proxy_builds;
	out["footprint_proxy_shapes"] = proxy_shapes;
	out["footprint_tile_exceptions"] = int64_t(proxy_exceptions.size());
	{
		std::unique_lock<std::mutex> rlock(result_mutex);
		out["ready_backlog"] = (int64_t)ready_results.size() + (int64_t)mount_backlog.size();
	}
	out["pending_unloads"] = (int64_t)pending_unloads.size();
	out["pending_jobs"] = pending_jobs.load();
	out["discarded_results"] = discarded_results;
	int64_t backlog = 0;
	{
		std::unique_lock<std::mutex> rlock(result_mutex);
		backlog = (int64_t)ready_results.size() + (int64_t)mount_backlog.size();
	}
	out["busy"] = pending_jobs.load() > 0 || backlog > 0 || !pending_unloads.empty();
	out["giant_scale"] = giant_scale;
	out["recenter_threshold_m"] = recenter_threshold_m;
	// L1 城市负载统计（ADR-16 §10.4）。
	out["city_gen_enabled"] = city_gen.is_valid();
	out["city_chunks_total"] = city_chunks_total;
	out["city_buildings_total"] = city_buildings_total;
	out["city_blocks_total"] = city_blocks_total;
	out["city_gen_usec_total"] = city_gen_usec_total;
	out["city_gen_usec_max"] = city_gen_usec_max;
	return out;
}

bool GigantStreamScheduler::is_chunk_in_ring(int64_t p_ring, int64_t p_cx, int64_t p_cz) const {
	// 区块 AABB 到中心的最近距离 ≤ 半径。
	const bool use_roaming_center = p_ring == RING_S2 && synced_roaming_radius_m >= 0.0;
	if ((!center_set && !use_roaming_center) || p_ring < 0 || p_ring >= RING_COUNT) {
		return false;
	}
	const double radius = _effective_radius(p_ring);
	if (radius <= 0.0) {
		return false;
	}
	const double gx = use_roaming_center ? synced_roaming_center_x : center_gx;
	const double gz = use_roaming_center ? synced_roaming_center_z : center_gz;
	const double dx = distance_to_chunk_axis(gx, p_cx);
	const double dz = distance_to_chunk_axis(gz, p_cz);
	return dx * dx + dz * dz <= radius * radius;
}

void GigantStreamScheduler::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_world_core", "core"), &GigantStreamScheduler::set_world_core);
	ClassDB::bind_method(D_METHOD("update_footprint_proxy", "human"), &GigantStreamScheduler::update_footprint_proxy);
	ClassDB::bind_method(D_METHOD("setup", "profile", "height"), &GigantStreamScheduler::setup);
	ClassDB::bind_method(D_METHOD("set_city_generator", "generator"),
			&GigantStreamScheduler::set_city_generator);
	ClassDB::bind_method(D_METHOD("set_center_global", "chunk_x", "chunk_z", "offset"),
			&GigantStreamScheduler::set_center_global);
	ClassDB::bind_method(D_METHOD("set_giant_scale", "scale"), &GigantStreamScheduler::set_giant_scale);
	ClassDB::bind_method(D_METHOD("set_city_detail", "detail", "prefetch_detail"),
			&GigantStreamScheduler::set_city_detail, DEFVAL(-1));
	ClassDB::bind_method(D_METHOD("city_prefetch_ready"), &GigantStreamScheduler::city_prefetch_ready);
	ClassDB::bind_method(D_METHOD("set_palette_ring", "radius_m"), &GigantStreamScheduler::set_palette_ring);
	ClassDB::bind_method(D_METHOD("sync_giant", "giant"), &GigantStreamScheduler::sync_giant);
	ClassDB::bind_method(D_METHOD("set_max_commits_per_frame", "max"), &GigantStreamScheduler::set_max_commits_per_frame);
	ClassDB::bind_method(D_METHOD("set_max_near_city_commits_per_frame", "max"),
			&GigantStreamScheduler::set_max_near_city_commits_per_frame);
	ClassDB::bind_method(D_METHOD("set_max_city_commits_per_frame", "max"),
			&GigantStreamScheduler::set_max_city_commits_per_frame);
	ClassDB::bind_method(D_METHOD("set_recenter_threshold_m", "meters"), &GigantStreamScheduler::set_recenter_threshold_m);
	ClassDB::bind_method(D_METHOD("on_origin_shifted", "offset"), &GigantStreamScheduler::on_origin_shifted);
	ClassDB::bind_method(D_METHOD("get_ring_stats", "ring"), &GigantStreamScheduler::get_ring_stats);
	ClassDB::bind_method(D_METHOD("is_chunk_in_ring", "ring", "chunk_x", "chunk_z"),
			&GigantStreamScheduler::is_chunk_in_ring);
	ClassDB::bind_method(D_METHOD("get_chunk_info", "ring", "chunk_x", "chunk_z"), &GigantStreamScheduler::get_chunk_info);
	ClassDB::bind_method(D_METHOD("get_active_city_payload", "ring", "chunk_x", "chunk_z"),
			&GigantStreamScheduler::get_active_city_payload);
	ClassDB::bind_method(D_METHOD("get_stats"), &GigantStreamScheduler::get_stats);
	ClassDB::bind_method(D_METHOD("_chunk_in_ring", "ring", "chunk_x", "chunk_z"),
			&GigantStreamScheduler::is_chunk_in_ring); // 兼容阶段 2 冒烟

	ADD_SIGNAL(MethodInfo("city_chunk_activated",
			PropertyInfo(Variant::INT, "ring"),
			PropertyInfo(Variant::INT, "chunk_x"),
			PropertyInfo(Variant::INT, "chunk_z"),
			PropertyInfo(Variant::DICTIONARY, "city")));
	ADD_SIGNAL(MethodInfo("city_chunk_deactivated",
			PropertyInfo(Variant::INT, "ring"),
			PropertyInfo(Variant::INT, "chunk_x"),
			PropertyInfo(Variant::INT, "chunk_z")));
}
