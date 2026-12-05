#ifndef GIGANT_STREAM_H
#define GIGANT_STREAM_H

#include <godot_cpp/classes/node.hpp>
#include <godot_cpp/classes/character_body3d.hpp>
#include <godot_cpp/core/object.hpp>
#include <godot_cpp/classes/static_body3d.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/vector3.hpp>

#include "gigant_city.h"
#include "gigant_profile.h"
#include "gigant_terrain_height.h"
#include "gigant_world_core.h"

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <list>
#include <mutex>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace godot {

class GigantGiantSimulation;

/// 四套独立加载半径调度骨架 + LRU 区块缓存（ADR-15 §3；设计文档 §三.1）：
///
///   * RING_PHYSICS（极小物理圈 128–256 m）：区块负载 = 65×65 @1 m 静态高度场 →
///     主线程挂载 StaticBody3D + HeightMapShape3D（map_data 载入时一次写入，
///     运行时零覆写——ADR-05 方案 B）；
///   * RING_S0（精细渲染圈）：确定性轻量清单负载（宏高度抽样），阶段 2 第二步
///     替换为分组 MultiMesh 城市负载；
///   * RING_S1（远景 LOD 圈 2–8 km）：同 S0 清单负载，无物理节点；
///   * RING_S2（动态漫游圈）：同步 ADR-18 已提交档位，也支持独立的 base × giant_scale。
///
/// ISS-06 工程化承载（ADR-15 §3.4，设计文档 §三.1 原文纪律）：
///   * 后台线程池（std::thread，线程数 = Profile background_threads_max）只做纯数据计算，
///     任务不持有任何 Node/SceneTree 引用（结构性保证），并记录 ran_off_main 供断言；
///   * 计算产物经互斥队列由主线程 _process 单帧批量提交（挂载/卸载受
///     max_commits_per_frame 预算约束），提交路径断言 Thread::is_main_thread()。
///
/// 区块进出合同：期望集判定 = 区块 AABB 到圈中心（精确全局位置）的最近距离 ≤ 半径；
/// 中心移动 ≥ recenter_threshold_m（默认 8 m）或半径变化时重算差分。
class GigantStreamScheduler : public Node {
	GDCLASS(GigantStreamScheduler, Node)

public:
	static constexpr int64_t RING_PHYSICS = 0;
	static constexpr int64_t RING_S0 = 1;
	static constexpr int64_t RING_S1 = 2;
	static constexpr int64_t RING_S2 = 3;
	static constexpr int64_t RING_COUNT = 4;
	static constexpr int64_t PHYS_CELLS_PER_SIDE = 64; ///< 65×65 @1 m（与 PoC-01/Jolt 压测口径一致）
	static constexpr int64_t MANIFEST_CELLS_PER_SIDE = 2; ///< S0/S1/S2 清单：3×3 @32 m 抽样

	GigantStreamScheduler();
	~GigantStreamScheduler() override;

	/// 以质量 Profile + 共享高度权威源初始化（线程池启动；只可调用一次）。
	bool setup(const Ref<GigantQualityProfile> &p_profile, const Ref<GigantTerrainHeight> &p_height);

	/// 接入 L1 五层城市生成（ADR-16 §10.3）：设置后 S0/S1 圈区块后台任务在烘焙
	/// 高度清单的同时生成城市区块负载（纯数据，随 ready→主线程批量提交通路流转，
	/// 进 LRU 缓存）。应在 setup 后、首个 set_center_global 前调用（已入队任务不追溯）。
	void set_city_generator(const Ref<GigantCityGenerator> &p_gen);

	void set_world_core(const Ref<GigantWorldCore> &p_core);
	void update_footprint_proxy(CharacterBody3D *p_human);
	// 0 = detailed buildings, 1 = proxies, 2 = terrain surface.
	void set_city_detail(int64_t p_detail, int64_t p_prefetch_detail);
	bool city_prefetch_ready() const;
	/// The 400 m tier keeps a ring of single LOD2 buildings around the giant while
	/// block proxies cover the rest. 0 disables the ring (ADR-20 表现层附录 §2).
	void set_palette_ring(double p_radius_m);

	/// 每帧传入参考点（主角/相机）全局位置（ADR-08 标准形）。
	void set_center_global(int64_t p_chunk_x, int64_t p_chunk_z, const Vector3 &p_offset);

	/// S2 独立调度模式（base × scale）。
	void set_giant_scale(double p_scale);
	/// 主线程从 L1 同步玩家中心和当前物理档位的绝对 S2 半径。
	void sync_giant(const Ref<GigantGiantSimulation> &p_giant);

	/// 主线程单帧批量提交的节点操作预算（挂载 + 释放；默认 16）。
	void set_max_commits_per_frame(int64_t p_max);
	/// 主线程单帧 S1 远景城市负载提交上限（0 = 不限；交互巡检可设 512 防大半径单帧尖峰）。
	void set_max_city_commits_per_frame(int64_t p_max);
	void set_max_near_city_commits_per_frame(int64_t p_max);

	/// 中心移动多少米以上才重算期望集差分（默认 8 m；更小移动为稳态 no-op）。
	void set_recenter_threshold_m(double p_meters);

	/// GigantFloatingOrigin.origin_shifted(offset) 联动：origin 全局 −= offset，
	/// 全部已挂载物理区块节点位置 += offset（主线程批量）。
	Dictionary on_origin_shifted(const Vector3 &p_offset);

	/// 单圈统计：{ ring, name, radius_m, on_demand, active_count, wanted_count, loaded_total,
	/// unloaded_total, cache_hits, cache_misses, cache_evictions, mounted_nodes }。
	Dictionary get_ring_stats(int64_t p_ring) const;
	/// 空间资格查询，用于按需 S2；与区块数据是否已经加载无关。
	bool is_chunk_in_ring(int64_t p_ring, int64_t p_cx, int64_t p_cz) const;

	/// 单区块状态：{ ring, active, wanted, cached, data_size, compute_usec, from_cache,
	/// has_body, body_position, has_city, city_buildings, city_blocks, city_gen_usec }。
	Dictionary get_chunk_info(int64_t p_ring, int64_t p_chunk_x, int64_t p_chunk_z) const;
	/// 读取已激活区块的城市负载字典（未激活或无城市负载返回空字典）。
	Dictionary get_active_city_payload(int64_t p_ring, int64_t p_chunk_x, int64_t p_chunk_z) const;

	/// 全局统计（ISS-06 证据与 LRU 断言）：{ threads, lru_cache_max, lru_cache_size,
	/// lru_hits, lru_misses, lru_evictions, tasks_total, tasks_off_main,
	/// commits_total, commits_on_main, batches, last_commit_mounted,
	/// last_commit_unmounted, last_commit_usec, physics_map_writes,
	/// physics_map_overwrites, pending_jobs, ready_backlog, pending_unloads, busy,
	/// city_gen_enabled, city_chunks_total, city_buildings_total, city_blocks_total,
	/// city_gen_usec_total, city_gen_usec_max }。
	Dictionary get_stats() const;

	// 虚函数覆写公开声明：godot-cpp 的 register_virtuals 需可访问（见 gigant_input.h 同例）。
	void _process(double p_delta) override;

	static void _bind_methods();

private:
	struct ChunkKey {
		int64_t x = 0;
		int64_t z = 0;
		int32_t ring = 0;
		bool operator==(const ChunkKey &o) const { return x == o.x && z == o.z && ring == o.ring; }
	};
	struct ChunkKeyHash {
		size_t operator()(const ChunkKey &k) const {
			// 2 的幂混合：确定性、无碰撞放大（测试比对逐块精确性）。
			const uint64_t h = (uint64_t)(uint32_t)k.ring * 0x9E3779B97F4A7C15ULL
					^ ((uint64_t)k.x * 0xBF58476D1CE4E5B9ULL)
					^ ((uint64_t)k.z * 0x94D049BB133111EBULL);
			return (size_t)(h * 0x165667B19E3779F9ULL >> 32);
		}
	};

	// A circle intersects a contiguous interval of chunks on each Z row.
	struct ChunkSpan {
		int64_t begin = 0;
		int64_t end = 0; // Exclusive.
	};
	struct RingCoverage {
		int64_t first_z = 0;
		int64_t chunk_count = 0;
		std::vector<ChunkSpan> rows;

		ChunkSpan row_at(int64_t p_z) const;
		bool contains(const ChunkKey &p_key) const;
	};

	struct ActiveChunk {
		PackedFloat32Array data;
		double compute_usec = 0.0;
		bool from_cache = false;
		bool ran_off_main = false; ///< 负载烘焙的线程证据（进缓存保留，ISS-06 断言链）
		StaticBody3D *body = nullptr; // 仅 RING_PHYSICS
		Dictionary city; ///< 城市区块负载（S0/S1；无则无效）
		bool has_city = false;
		double city_usec = 0.0;
	};

	struct CacheEntry {
		PackedFloat32Array data;
		double compute_usec = 0.0;
		bool ran_off_main = false;
		Dictionary city;
		bool has_city = false;
		double city_usec = 0.0;
		std::list<ChunkKey>::iterator lru_it;
	};

	struct JobResult {
		ChunkKey key;
		PackedFloat32Array data;
		double compute_usec = 0.0;
		bool ran_off_main = false;
		bool from_cache = false;
		bool cancelled = false;
		Dictionary city;
		bool has_city = false;
		double city_usec = 0.0;
	};

	// ---- 线程池（纯数据计算；无 SceneTree 引用）----
	std::vector<std::thread> workers;
	std::deque<std::function<void()>> job_queue;
	std::mutex job_mutex;
	std::condition_variable job_cv;
	std::atomic<bool> pool_stop{ false };
	std::atomic<int64_t> pending_jobs{ 0 };

	mutable std::mutex result_mutex;
	std::deque<JobResult> ready_results; ///< 后台产物队列（主线程单帧批量消费）
	std::deque<JobResult> mount_backlog; ///< 超出单帧预算的待挂载产物（主线程侧）

	void _worker_loop();
	void _enqueue_chunk_job(const ChunkKey &p_key);
	void _stop_pool();

	// ---- 圈状态 ----
	double ring_radius_m[4] = { 0.0, 0.0, 0.0, 0.0 };
	int64_t city_detail = 0;
	int64_t city_prefetch_detail = 0;
	double palette_ring_m = 0.0;
	void _update_city_ring_mask(int64_t p_detail);
	std::atomic<uint32_t> city_ring_mask{ (1 << RING_S0) | (1 << RING_S1) };
	double giant_scale = 1.0;
	double synced_roaming_radius_m = -1.0;
	double synced_roaming_center_x = 0.0;
	double synced_roaming_center_z = 0.0;
	double _effective_radius(int64_t p_ring) const;
	std::unordered_map<ChunkKey, ActiveChunk, ChunkKeyHash> active[4];
	RingCoverage wanted[4];
	std::unordered_set<ChunkKey, ChunkKeyHash> inflight; ///< 已入队（后台任务或待提交缓存命中）防重复
	std::deque<StaticBody3D *> pending_unloads;

	// ---- LRU 缓存 ----
	int64_t lru_cap = 0;
	std::list<ChunkKey> lru_order; ///< front = 最近使用
	std::unordered_map<ChunkKey, CacheEntry, ChunkKeyHash> lru_map;
	int64_t lru_hits = 0;
	int64_t lru_misses = 0;
	int64_t lru_evictions = 0;
	void _cache_put(const ChunkKey &p_key, const ActiveChunk &p_chunk);
	bool _cache_touch(const ChunkKey &p_key, JobResult &r_out);
	void _cache_evict_to_cap();

	// ---- 中心与原点 ----
	double center_gx = 0.0;
	double center_gz = 0.0;
	bool center_set = false;
	double recenter_threshold_m = 8.0;
	int64_t origin_chunk_x = 0;
	int64_t origin_chunk_z = 0;
	double origin_off_x = 0.0;
	double origin_off_z = 0.0;
	bool dirty = true; ///< 首帧或半径/缩放变化后强制重算期望集

	// ---- 主线程批量提交 ----
	int64_t max_commits_per_frame = 16;
	int64_t max_city_commits_per_frame = 0; ///< 0 = 不限（测试兼容）
	int64_t max_near_city_commits_per_frame = 0;
	Node *ring_root = nullptr; ///< 物理圈容器（本节点子级）
	int64_t commits_total = 0;
	int64_t commits_on_main = 0;
	int64_t batches = 0;
	int64_t last_commit_mounted = 0;
	int64_t last_commit_unmounted = 0;
	int64_t last_commit_physics_mounted = 0;
	int64_t last_commit_usec = 0;
	int64_t tasks_total = 0;
	int64_t tasks_off_main = 0;
	int64_t physics_map_writes = 0; ///< 载入时一次性写入计数（每区块恰 1 次）
	int64_t physics_map_overwrites = 0; ///< 运行时覆写计数（必须恒 0，ADR-05）

	// ADR-05: a single human-local patch, with exceptions scoped to that body.
	static constexpr int PROXY_SIDE = 8;
	static constexpr int PROXY_POINTS = (PROXY_SIDE + 1) * (PROXY_SIDE + 1);
	Ref<GigantWorldCore> world_core;
	StaticBody3D *footprint_proxy = nullptr;
	ObjectID proxy_human;
	RID proxy_human_rid;
	int64_t proxy_x = 0, proxy_z = 0;
	std::array<int32_t, PROXY_POINTS> proxy_heights{};
	std::vector<RID> proxy_exceptions;
	int64_t proxy_builds = 0;
	int64_t proxy_shapes = 0;
	double origin_off_y = 0.0;
	void _release_footprint_proxy();
	void _remove_footprint_exception(const RID &p_tile);

	// ---- 内部 ----
	bool initialized = false;
	Ref<GigantTerrainHeight> height; ///< 共享高度权威源（后台线程只读采样）
	Ref<GigantCityGenerator> city_gen; ///< L1 城市生成（后台线程 const 只读；ADR-16 §10）
	int64_t loaded_total[4] = { 0, 0, 0, 0 };
	int64_t unloaded_total[4] = { 0, 0, 0, 0 };
	int64_t ring_cache_hits[4] = { 0, 0, 0, 0 };
	int64_t ring_cache_misses[4] = { 0, 0, 0, 0 };
	int64_t discarded_results = 0;
	// 城市负载统计（ADR-16 §10.4；主线程提交路径累计）。
	int64_t city_chunks_total = 0;
	int64_t city_buildings_total = 0;
	int64_t city_blocks_total = 0;
	double city_gen_usec_total = 0.0;
	double city_gen_usec_max = 0.0;

	void _recompute_wanted_sets();
	RingCoverage _build_ring_coverage(double p_radius) const;
	void _update_ring_coverage(int32_t p_ring, RingCoverage p_next);
	void _request_chunk(const ChunkKey &p_key);
	void _activate_chunk(const JobResult &p_result);
	void _deactivate_chunk(const ChunkKey &p_key);
	void _process_commit_batch();
	PackedFloat32Array _bake_payload(const ChunkKey &p_key, bool p_off_main, double &r_usec) const;
};

} // namespace godot

#endif // GIGANT_STREAM_H
