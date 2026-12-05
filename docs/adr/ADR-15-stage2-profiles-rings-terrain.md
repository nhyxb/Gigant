# ADR-15: 阶段 2 第一步——双端质量 Profile、四套加载半径调度骨架与正式 Toroidal 2.5D Clipmap 地形

- **状态**：已采纳（Accepted）——本次执行即本 ADR 的实施（对齐 AGENTS.md §4"先更新决策记录，再动代码"）。
- **决策日期**：2026-12-03（阶段 2 第一步立项）
- **上游基线**：AGENTS.md §2（双渲染器基线）/ §3（C++ 热路径）/ §4（阶段纪律）/ §5（headless 验证纪律）；
  《Godot 4 无限单巨人游戏设计文档（v3.2）》§二（双渲染器 / L0–L3 权威边界）、§三.1（四套独立加载半径与 ISS-06）、
  §三.2（浮动原点）、§三.4（缓坡浅河床通行约束）、§五.2（双端预算）、§六（阶段 2 范围）；
  [ADR-05](ADR-05-footprint-physics-route.md)（足印物理终裁方案 B：主地形物理静态）、
  [ADR-06](ADR-06-2.5d-terrain-route.md) §7 / [ADR-14](ADR-14-poc04-clipmap-vtf-scheduling.md) §6
  （toroidal 增量更新为阶段 2 必做项；`GigantClipmapTerrain` 是否正式化在阶段 2 裁定）、
  [ADR-08](ADR-08-large-world-coordinates.md)（int64 区块坐标）、
  [ADR-09](ADR-09-deterministic-lattice-noise.md)（格点哈希噪声）、
  [ADR-10](ADR-10-floating-origin-manager.md)（浮动原点）、
  [ADR-13](ADR-13-poc03-multimesh-pool.md) / [ADR-12](ADR-12-poc010203-scheduling.md)（headless 断言与"实测数据为唯一裁定依据"纪律）。
- **范围**：仅阶段 2 第一步。**不实现**阶段 2 第二步的五层城市建筑生成，**不实现**阶段 3 的人类/巨人角色
  玩法与动态漫游 AI 决策逻辑（S2 只落调度骨架），**不实现**阶段 4 的踩踏事件闭环（CraterStamp 仅保留
  着色扩展通道与渲染层写入路径，不做动画对接）。

## 1. 背景与问题

阶段 1 关门后承接的三项硬输入（ADR-05 §5 / ADR-06 §7 / ADR-14 §6）：

1. **Clipmap 全量重索引尖峰**：PoC-04 真机实测相机跨 64 m 瓦片触发 5 级全量重索引 **24.825 ms**
   （`tests/pocs/README.md` PoC-04 回填表；陨坑清空后全量重生成 24.134 ms 同量级）。正式地形系统必须改为
   **toroidal 环形增量更新**。
2. **双端 Profile 缺位**：L2 缓存上限与线程数按 Linux / Android Profile 配置（设计文档 §二 L2 行）、
   阴影/雾效/贴花预算收敛在质量 Profile（设计文档 §二.2"低维护成本纪律"），均尚未落地。
3. **四套加载半径仅为文档**：设计文档 §三.1 的极小物理圈 / S0 / S1 / S2 尚无任何调度实现；
   ISS-06（后台线程严禁操作 SceneTree、主线程单帧批量挂载）需要工程化承载。

## 2. 决策一：双端平台质量 Profile（数据文件 + C++ 加载）

1. **载体**：两份 JSON 数据文件 `data/profiles/gigant_profile_linux.json`（Forward+）与
   `data/profiles/gigant_profile_android.json`（Mobile）。选 JSON 而非 `.tres`：扩展导出后由 C++ 以
   `FileAccess` + `JSON` 解析，不依赖编辑器序列化与资源 UID，双端行为一致且可在 headless 下断言。
2. **字段（schema v1）**：`profile_version`、`platform`、`renderer`、`background_threads_max`（后台线程
   数上限，Linux 4 / Android 2，对齐设计文档 §二 L2"线程数按 Profile 配置"）、`lru_chunk_cache_max`
   （LRU 区块缓存上限）、四套加载半径（`rings.physics_radius_m` ∈ **[128, 256]**——设计文档 §三.1 极小
   物理圈；`rings.s0_fine_render_radius_m`；`rings.s1_far_lod_radius_m` ∈ **[2048, 8192]**——2–8 km
   远景圈；`rings.s2_roaming_base_radius_m`——动态漫游圈基础半径，运行时随巨人体型档位缩放）、
   阴影预算（`shadow.enabled/max_distance_m/cascades`，Android 按设计文档 §二.2 取 250–400 m 短距档）、
   雾效预算（`fog.mode/volumetric_enabled/density/max_distance_m`，Android 降级普通距离雾）、
   贴花预算（`decals.max_on_screen/near_max_radius_m`，Android 严控 TBDR 过绘与同屏 Decal）。
3. **加载与校验**：C++ `GigantQualityProfile`（RefCounted）负责加载、字段完整性校验与值域校验
   （如物理圈半径必须落在 [128, 256] m、S1 必须落在 [2, 8] km），并提供 `to_dictionary()` 供 GDScript
   胶水与测试断言。Profile 是**数据**，不自动改写 `project.godot` 或 WorldEnvironment——渲染末端
   调参属阶段 5，本步只落配置与消费通路。
4. **美术素材隔离**（承接 ADR-05 §5 工程输入）：外部非开源美术目录 `assets/external/` 与临时日志
   （如 `poc_android.log`）纳入 `.gitignore`，仓库保留白模回退。

## 3. 决策二：四套加载半径调度骨架 + LRU 区块缓存（C++ `GigantStreamScheduler`）

1. **四套半径独立集合**（设计文档 §三.1 逐条对应）：
   - **RING_PHYSICS（极小物理圈）**：半径取 Profile `physics_radius_m`（128–256 m）。区块负载 =
     65×65 @1 m 静态高度场 → 主线程挂载 `StaticBody3D + CollisionShape3D + HeightMapShape3D`
     （见决策四）。
   - **RING_S0（精细渲染圈）**：半径 `s0_fine_render_radius_m`。骨架期负载为确定性轻量清单
     （宏高度抽样 + 校验和），阶段 2 第二步替换为分组 MultiMesh 城市负载。
   - **RING_S1（远景 LOD 圈）**：半径 `s1_far_lod_radius_m`（2–8 km），无物理节点。
   - **RING_S2（动态漫游圈）**：半径 = `s2_roaming_base_radius_m` × `giant_scale`（运行时可调，
     对应阶段 3 巨人体型档位放大；本步只落缩放入口与逻辑块进出，不做漫游 AI）。
2. **区块进出**：`set_center_global(chunk_x, chunk_z, offset)`（ADR-08 标准形）按各半径独立计算
   期望区块集（判定合同：区块 AABB 到圈中心的最近距离 ≤ 半径，保证圆域全覆盖）。每个 Z 区块行用一段
   连续的 X 区间表示，移动时只提交新旧区间的差集。Linux 的 8 km S1 圈内约有 5.2 万个区块，按行计算
   可避免每次移动 8 m 都在主线程重建整圈的区块索引。后台产物提交时仍校验区块是否属于最新范围。
3. **LRU 区块缓存**：全局单一 LRU（上限 = Profile `lru_chunk_cache_max`），键 = (ring, chunk_x,
   chunk_z)。区块卸载时负载进缓存（命中即免重算，统计 hit/miss/eviction）；超过上限按 LRU 淘汰。
   缓存只存数据，不存节点——节点生命周期只属于活跃集。
4. **ISS-06 工程化承载**：
   - 后台线程池（`std::thread`，线程数 = Profile `background_threads_max`）只做**纯数据计算**
     （高度场填充、清单校验和），任务不持有任何 Node/SceneTree 引用（结构性保证）；每个任务记录
     `ran_off_main` 供测试断言。
   - 计算产物经互斥锁队列回到**主线程 `_process` 单帧批量提交**：挂载/卸载全部节点操作在主线程
     一次批量完成（受 `max_commits_per_frame` 预算约束，防止单帧过载），提交路径断言
     `Thread::is_main_thread()`。
   - 对应设计文档 §三.1 ISS-06 原文纪律："跨线程产物一律经队列由主线程单帧批量挂载/提交"。

## 4. 决策三：极小物理圈静态高度场流式加载（ADR-05 方案 B 执行）

1. 主地形物理 = 逐 64 m 区块**静态** `HeightMapShape3D`（65×65 @1 m，`map_data` 在区块加载时一次性
   生成并写入），运行时**严禁**对已挂载形状做任何 `map_data` 覆写（ADR-05 §3.1）；踩踏凹陷后续
   阶段走 CraterStamp 渲染层 + 足底凸包代理，本步不实现。
2. 高度值一律来自权威高度函数 `GigantTerrainHeight`（决策五）——物理圈与渲染圈共享同一 L1 高度
   语义，杜绝两套地形。
3. 区块卸载即释放节点（`queue_free`，主线程批量）；重进半径走 LRU 缓存命中或后台重算后重建形状。
   全程统计 `physics_map_overwrites`（必须恒为 0，测试断言）。

## 5. 决策四：正式 Toroidal 2.5D Clipmap 地形（C++ `GigantTerrain` + 新 shader）

1. **PoC 类与正式类分离**：`GigantClipmapTerrain`（PoC-04）保留原样（`tests/pocs/poc04/` 基准继续
   可回归，对齐 ADR-14 §6"PoC 不构成正式 API 承诺"）；正式系统为新类 `GigantTerrain`，落
   `src/gigant_terrain.{h,cpp}`。网格/裙边/环形拓扑沿用 PoC-04 已验证方案（ADR-14 §3.1）。
2. **层级扩展**：级数可配置（默认 8 级：s = 2^l ∈ [1, 128] m/格，每级 128 格 129×129 R32F 纹理），
   最粗级覆盖 16 km ≥ S1 上限 8 km；每级一张 `ImageTexture`，VTF 顶点位移沿用（H2 已验证）。
3. **toroidal 存储**（消除 24.825 ms 尖峰的核心）：每级高度纹理的存储槽位定义为**世界格点 mod 129**
   （`slot = euclid_mod(world_cell, 129)`）。窗口起点 `S = floor(C/s) − 64`（C 为相机全局位置，不再
   64 m 吸附）。相机任意移动后只需重算"新窗口 ∖ 旧窗口"的 **L 形暴露带**（每米移动约 257 纹素/级，
   与窗口尺寸无关的比例增量），存储数据永不整体搬移；相机瞬移（|Δcell| ≥ 129）退化为全量重算并被
   计数观测。原点平移（ADR-10）不影响全局锚定的窗口与存储（结构零重索引，沿用 PoC-04 §3.5 语义）。
4. **Mobile 基线 shader（`assets/shaders/gigant_terrain_clipmap.gdshader`）**：
   - 顶点 UV 路径 mediump 安全（AGENTS.md §2 铁律 + ADR-14 §3.3 推导的延续）：
     `k = attr·(1/s) + 64`（整数，≤128，fp16 精确）→ `slot = mod(k + u_wrap, 129)`（整数 ≤256，
     fp16 精确）→ `uv = (slot + 0.5)·(1/129)`（<1，误差 ≤0.063 纹素）。
   - 高度纹理改 **filter_nearest**：toroidal 存储使相邻纹素可能对应不相邻的世界列，linear 跨槽
     混色在接缝处语义错误；每顶点精确命中纹素中心，nearest 无混色且对 mediump 漂移（<0.5 纹素）
     免疫。
   - 保留 PoC-04 的全部 Mobile 约束：无 Forward+ 专属特性、片元屏幕空间导数法线、
     shadows_disabled、世界量零进着色器。
   - **预留 4 层着色扩展通道**：`u_layer0..3_albedo` + `u_layer3_control`（路网/CraterStamp 强度）
     ——layer0–2 当前按高度/坡度程序化混合（河谷草甸 / 丘陵台地 / 山脊岩），layer3 为阶段 2 第二步
     路网与阶段 4 CraterStamp 着色的预留通道（当前恒 0 权重，不做任何贴花/贴图依赖）。
5. **geomorphing 不在本步范围**：沿用硬切换 + 裙边（ADR-14 §6 既定边界），软化属后续调优。

## 6. 决策五：多层宏观地貌权威高度函数（C++ `GigantTerrainHeight`）

1. **单一权威源**（对齐设计文档 §二 L1"唯一权威源"）：正式地形的渲染瓦片、物理圈高度场、后续
   城市放置全部消费 `GigantTerrainHeight::sample_*`，杜绝多套高度实现漂移。
2. **多层真起伏**（避免超平坦地图，满足"河谷浅滩、丘陵台地、外围 0–250 m 远景山脊"）：
   - `base`：8 m / 32 m 双倍频缓起伏（承接 PoC-04 量级，±7 m）；
   - `hills`：256 m 波长丘陵 + **floor 量化台地**（平滑阶地，幅值 ~14 m）；
   - `river`：512 m 波长 ridged 河谷网（`1−|n|` 脊线取谷线），谷底浅滩缓坡 ≤ 4 m 下切
     （设计文档 §三.4"河流设为可涉水浅滩"）；
   - `ridge`：1024 m 波长远景山脊，幅值随离原点距离 0 → **250 m** 渐升（smoothstep 于
     [1.5, 4.5] km），近域保持缓丘河谷、外围成山（宏观坡度受幅值/波长比约束，巨人可通行）。
   - 叠加 CraterStamp 陨坑差分（渲染层权威数据，承接 ADR-05 §3.2；本步仅数据通路）。
3. **确定性与跨端按位一致**：全程仅用 `+/−/×/÷`、`floor`、`clamp`、`abs`、IEEE `sqrt`（正确舍入）
   与 ADR-09 噪声（quintic fade 纯算术）；不使用 `cos/pow` 等跨平台舍入可疑函数（ADR-14 §6 陨坑
   cos 剖面的教训——正式陨坑剖面改用**纯算术四次碗形** `(1−e²)²`，跨端按位一致；cos 剖面仅存在于
   PoC-04 存档类，不进正式路径）；构建沿 SConstruct `-ffp-contract=off` 禁止 FMA 收缩。宏观波长
   > 64 m 的层不经过 `sample_global_2d` 的 [1,64] m 格点限制，改以 int64 世界格点 + double 小数
   分解直调 `sample_2d`（2 的幂波长 ≤ 2048 m，分解精确且不触碰 ADR-09 冻结契约，仅复用其哈希与
   fade）。
4. **版本号**：初版为 `TERRAIN_HEIGHT_VERSION = 1`，任何层参数/形态变更必须递增（对齐 ADR-09 §5 纪律）。当前地形随 [ADR-16 平原盆地与走廊城市群](ADR-16-stage2-city-five-layers-ids.md#平原盆地与走廊城市群2026-12-03版本-3) 升至版本 3。

## 7. 验收标准（本步 headless 自动化，Linux x86_64 为开发验证环境）

| # | 测试 | 断言要点 |
| :-- | :-- | :-- |
| ① | 双端 Profile 加载（`tests/smoke/gigant_profile_test.gd`） | 两份 JSON 全字段加载、值域校验（物理圈∈[128,256]、S1∈[2,8]km 等）、平台与渲染器标识正确、缺字段/坏值被拒 |
| ② | 四套半径 + LRU（`tests/smoke/gigant_stream_test.gd`） | 各圈区块随中心移动正确进出、S2 随 giant_scale 放大、LRU 命中/淘汰计数正确且不超上限、后台任务全部 off-main、提交全部 on-main（ISS-06 证据） |
| ③ | Toroidal 地形（`tests/smoke/gigant_terrain_test.gd`） | 滚动后 torus 数据与全量重算**按位一致**；64 m 跨块滚动耗时**显著低于**全量重索引（同机比值断言 <50%，并对照 PoC-04 真机 24.825 ms 信息项）；8 m 平滑步进单次耗时受控；浮动原点平移零重索引且采样按位一致 |
| ④ | 宏观起伏 + 确定性（`gigant_terrain_test.gd` 内） | 起伏范围断言（远域存在 ≥100 m 山脊、近域非超平坦，方差/极差达标）；同 seed 双实例采样按位一致（确定性）；起伏随 seed 变化（非常量） |
| ⑤ | 物理圈流式（`gigant_stream_test.gd` 内） | 128–256 m 圈内静态 HeightMapShape3D 正确挂载/回收、map_data 与权威高度函数一致、`physics_map_overwrites == 0`、卸载后节点计数归零、LRU 重进免重算 |
| ⑥ | 回归 | 既有 5 项冒烟 + PoC-02/03/04 headless 基准全部不回退；Linux x86_64 与 Android ARM64 四目标（debug/release × 双平台）编译通过 |

计时口径沿用 ADR-12 §4：Linux headless 为开发验证中间数据（`std::chrono::steady_clock`），
Android 真机数据属后续排期项；24.825 ms 为 PoC-04 真机信息项，作为设计输入对照而非红线。

## 8. 后果与边界

- `GigantClipmapTerrain`（PoC-04）与 `GigantTerrain`（正式）并存至阶段 2 结束：PoC 基准回归需要
  前者；阶段 5 前评估下线 PoC 类（届时 `tests/pocs/` 基准改挂正式类或归档）。
- S0/S1/S2 骨架负载是**占位数据通路**，不构成阶段 2 第二步城市生成 API 承诺；五层世界生成立项时
  按当时需求另行修订（负载接口 `payload` 抽象保持稳定）。
- 阴影/雾效/贴花预算参数在本步只做配置落地与断言，不改 WorldEnvironment（阶段 5 调优执行）；
  Profile schema 演进需递增 `profile_version` 并保持向后兼容读取。
- ISS-06 若后续压测仍见挂载卡顿（设计文档 §八），再按原案立项裁定；本步 `max_commits_per_frame`
  只是工程预算阀，不是该裁定的替代。
