# ADR-13: PoC-03 MultiMesh 尾部交换模块选型（GigantMultiMeshPool）

- **状态**：已采纳（Accepted）——随阶段 1 PoC 排期落地
- **决策日期**：阶段 1 第三步（PoC 排期）实施时
- **上游基线**：《巨人架构评审.md》ADR-03；《Godot 4 无限单巨人游戏设计文档（v3.2）》§三.3
  （第 3 层作用域：建筑损伤区的密集实例数组与尾部交换）；ADR-12 §3（PoC-03 验收红线）
- **范围**：仅 PoC-03 所需的"密集数组尾部交换 + 双向映射 + 可观测计数"核心模块（`src/gigant_multimesh.{h,cpp}`）。
  不做废墟对象池、不做区块分组、不做建筑损毁事件链（阶段 4 范围）。

## 背景

ADR-03：建筑损毁时把损毁实例与末尾有效实例在 MultiMesh 缓冲区内对调并递减可见计数，单实例剔除为
O(1) 内存拷贝、无全量重传；代价是实例顺序被打乱，必须严格维护"建筑全局逻辑 ID ↔ 缓冲区索引"双向映射。
PoC-03 要求以可观测方式证明"只更新被交换的尾部实例、零全量重传、映射 100% 正确"。

## 决策

### 1. 类与职责

`GigantMultiMeshPool`（C++ GDExtension，`RefCounted`，注册名 `GigantMultiMeshPool`）：

- `attach(multimesh: MultiMesh, capacity: int) -> bool`：一次性分配缓冲（`instance_count = capacity`，
  `transform_format = TRANSFORM_3D`），此后 **`instance_count` 不再变化**——移除只递减
  `visible_instance_count`，绝不重新分配缓冲。
- `add_instance(logical_id: int64, transform: Transform3D) -> bool`：尾部追加（逻辑 ID 唯一性校验，
  重复拒绝）；`visible_instance_count` 同步递增。
- `remove_instance(logical_id: int64) -> bool` / `remove_batch(logical_ids: PackedInt64Array) -> Dictionary`：
  尾部交换剔除；`remove_batch` 返回 `{removed, elapsed_usec, transform_updates, visible_count_updates,
  buffer_uploads}`（计数为累计值，测试按批求增量）。
- 映射查询：`get_instance_index(logical_id) -> int`（-1 = 不存在）、`get_logical_id_at(index) -> int`、
  `get_active_count()`、`get_capacity()`、`get_transform_by_index(index)`（C++ 侧自持权威变换）。
- `verify_mapping() -> Dictionary`：全量双向一致性校验（见 §4）。
- `get_metrics() -> Dictionary`、`clear()`（释放缓冲与映射，供重新 `attach`）、
  `reset()`（**软复位**：清空映射与活跃实例但保留已分配缓冲容量与 MultiMesh 附加，
  `instance_count` 不变、`visible_instance_count` 归零，不发生缓冲重分配/整缓冲重传；
  供排空后重填复用，对应正式用法中区块对象池复用同一缓冲的场景）。

### 2. 双向映射选型

- **正向（逻辑 ID → 缓冲区索引）**：`godot::HashMap<int64_t, int32_t>`——键为全局逻辑 ID（稀疏、
  不可控），哈希表是正确选型（ADR-03 原文"哈希表"）。
- **反向（缓冲区索引 → 逻辑 ID）**：**密集数组 `std::vector<int64_t>`**（`id_at_index[i]`，长度恒等于
  活跃数）。理由：反向键空间是 `[0, active)` 的稠密整数，恒等函数即最优散列，数组直接索引为 O(1)
  且缓存友好；再包一层通用哈希表纯属开销。ADR-03 要求的"双向映射"性质（任一方向 O(1) 可查、
  互查一致）由本组合完整满足，一致性由 `verify_mapping()` 全量断言兜底。
- **权威变换副本**：`std::vector<Transform3D> transform_at_index`——C++ 侧自持每实例变换。
  原因：headless（dummy RenderingServer）实测 `MultiMesh.get_instance_transform` **不往返**（写入后
  读回恒等变换），映射/交换正确性断言必须独立于 RenderingServer；真实渲染端由 MultiMesh 自身缓冲
  承载，两侧一致性由"每次写都先写 C++ 副本再写 MultiMesh"的单一入口保证。

### 3. 尾部交换语义（单次 `remove_instance`）

设活跃数为 `n`，被移除实例缓冲区索引为 `i`：

1. `i` 有效（`id_to_index` 命中且 `< n`）；
2. 若 `i < n - 1`：取尾部实例（索引 `n-1`）的变换，写入索引 `i`（`MultiMesh.set_instance_transform(i,
   tail_transform)`——**仅此一次 RS 写入**），同时更新 C++ 副本与反向数组；若 `i == n - 1`
   （本身就是尾部）：不发生变换写入；
3. 正向哈希：移除 `id → i`，把尾部逻辑 ID 的映射改为 `i`；
4. 反向数组与变换数组 `pop_back`；`n -= 1`；`visible_instance_count -= 1`；
5. 计数器：`removals += 1`；`transform_updates` 仅在步骤 2 发生写入时 +1；`visible_count_updates += 1`；
   `buffer_uploads` 恒不递增（**生命周期内从不调用 `MultiMesh.set_buffer`**——初始分配用
   `set_instance_count`，逐实例填充用 `set_instance_transform`）。

一次移除的 RS 交互次数：≤ 1 次 `set_instance_transform` + 1 次 `set_visible_instance_count`，
与活跃总数无关——这就是"零全量重传"的结构性证明；全量重传的判定特征
（每批写入次数 ≈ 活跃实例数，或任何一次 `set_buffer`）由计数器直接排除。

### 4. 可观测面（PoC 断言依据）

- `get_metrics() -> {adds, removals, transform_updates, visible_count_updates, buffer_uploads,
  allocations}`：
  - `buffer_uploads == 0`（全程）⇒ 从未整缓冲重传；
  - 单批 60 移除的 `transform_updates` 增量 ≤ 60（实测通常 == 60，尾部自移除时少 1 次）⇒ 只写被交换
    的尾部实例，远小于全量（1200）级写入；
  - `visible_count_updates` 增量 == 60。
- `verify_mapping() -> {consistent, checked_pairs, active_count, visible_count, capacity, errors[]}`：
  逐项互查——正向表每个条目的索引落在 `[0, n)` 且 `id_at_index[index] == id`；反向数组每个索引的
  ID 在正向表中且 `id_to_index[id] == index`；两表尺寸 == n；`visible_instance_count == n`。
  任何不一致即 `consistent = false` 并列出错误项（PoC 断言 100% 一致）。
- `remove_batch` 返回本批耗时（`std::chrono::steady_clock`，C++ 侧测量，含 RS 应用调用），
  测试另在 GDScript 侧以 `Time.get_ticks_usec()` 交叉核对。

### 5. 物理插值与多线程边界

- MultiMesh 物理插值（`set_physics_interpolation_quality` / `reset_instance_physics_interpolation`）
  **不启用**：PoC 场景实例为静态建筑，不做实例级动画插值；正式阶段若启用，须在尾部交换时对被写入
  实例调用 `reset_instance_physics_interpolation(i)`（已预留说明，本轮不实现）。
- 全部操作发生在主线程（与 RenderingServer 的交互线程安全性遵循引擎约定）；PoC 不做跨线程提交
  （ISS-06 纪律：跨线程产物经队列主线程单帧批量提交，属阶段 4 事件链路范围）。

## 否决的备选

| 备选 | 否决原因 |
| :-- | :-- |
| `MultiMesh.set_buffer` 整缓冲重写 | 即被 ADR-03 否决的全量重传路径；仅计数器存在用于证明"从未发生" |
| 每实例隐藏标志位/缩到零 | MultiMesh 无单实例显隐位；坍缩到零仍占实例数且需写变换，无法递减可见计数 |
| 反向映射也用通用哈希表 | 键空间稠密整型，恒等散列优于通用哈希，徒增内存与缓存缺失 |
| GDScript 实现映射维护 | 高热路径按 AGENTS.md §3 必须走 C++ GDExtension；GDScript 只做测试驱动 |

## 后果与边界

- `instance_count` 固定为容量意味着缓冲按峰值容量分配——符合正式用法（区块内建筑数上限已知）；
  若未来需要收缩缓冲，属正式阶段 4 的扩展决策，不由 PoC 预支。
- 实例顺序在移除后不确定（尾部交换的本质），消费方不得依赖索引顺序语义，只能经逻辑 ID 寻址
  （ADR-03 已明示）。
- headless Linux 数据测得的是 CPU 侧（交换 + 映射 + RS 调用开销，dummy RS 下 RS 写入近似空操作）
  成本；真实 GPU 路径（部分缓冲更新、无 Stall）以 Android 真机可视模式确认为准（ADR-12 §4）。
