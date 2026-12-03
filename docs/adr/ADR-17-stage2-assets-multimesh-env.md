# ADR-17: 阶段 2 第三步——外部 Low-Poly 建筑资产目录、分组 MultiMesh 渲染与双端基础环境

- **状态**：已采纳（Accepted）——本次执行即本 ADR 的实施（对齐 AGENTS.md §4"先更新决策记录，再动代码"）。
- **决策日期**：2026-12-03（阶段 2 第三步立项）
- **上游基线**：AGENTS.md §2（双渲染器基线：Mobile 最低兼容基线 + Forward+ Linux 默认）/ §3（C++ 热路径）/ §4（阶段纪律）/ §5（headless 与实机验证纪律）；
  《Godot 4 无限单巨人游戏设计文档（v3.2）》§二.2（双渲染器与低维护成本纪律）、§三.1（四套半径与 ISS-06）、§三.2（浮动原点）、§三.3（MultiMesh 密集数组尾部交换与双向映射）、§四（五层世界生成）、§五（Low-Poly 资产清单与双端性能红线）、§六（阶段 2 范围）；
  [ADR-10](ADR-10-floating-origin-manager.md)（浮动原点平移规范）、
  [ADR-13](ADR-13-poc03-multimesh-pool.md)（`GigantMultiMeshPool` 尾部交换）、
  [ADR-15](ADR-15-stage2-profiles-rings-terrain.md)（双端 Profile、四套半径调度与 Toroidal 2.5D Clipmap 地形 + `u_layer3_control` 预留通道）、
  [ADR-16](ADR-16-stage2-city-five-layers-ids.md)（L1 纯 C++ 五层确定性城市生成、`uint64` 永久建筑 ID、S1 街区 Proxy 与 16×16 @4 m 地表控制）。
- **范围**：阶段 2 第三步——外部低模日式建筑包约定与隔离、成品楼目录映射与零依赖白模回退、S0 分组 MultiMesh 渲染与 S1 远景 Proxy 块体、桥梁锚点占位、`u_layer3_control` 路网/城市/浅滩河谷着色接入、Mobile/Forward+ 双端轻量 `WorldEnvironment` 预设、以及阶段 2 巡检场景与双端验收。**不实现**阶段 3 角色玩法与巨人漫游 AI，**不污染**正式 `scenes/main/main.tscn` 与 `project.godot`。

## 补充决策：Kenney CC0 城市资源（阶段 5）

- `assets/models/kenney_city/` 仅存放经许可审查的 Kenney CC0 GLB、必要调色板和各包原许可证，可以纳入仓库；不改变 `assets/external/` 不跟踪、不静态 preload 的规则。
- 正式沙盒优先将 Kenney 成品楼映射到原有 15 个原型，保持原型顺序、楼层范围、分区、占地/高度标称尺寸和 5 m 防悬空地基。缺少单栋或其调色板时保留日式包 → 白模的逐栋回退；`--whitebox` 绕过两套模型。Kenney 的 LOD0 与 LOD1 共用完整单表面网格，两池分别负责近域投影与中景无投影。50–400 m 档按观察焦点的水平距离选择 Kenney 两级，密集街区按近到远分配真模型三角面预算，超过覆盖范围直接切到共享带窗 S0Far，S0 圈外继续使用 S1。400 m 仍使用既有缩小 S0 圈，缺失 Kenney 的楼继续沿用原 LOD2 策略。以上均不改变权威碰撞、楼栋 ID、城市地表或废墟。
- 路灯、交通标牌、桥梁组件及备用成品楼作为可编辑资源，不自动布置；坡地的 Clipmap 道路和跨河的程序化桥接保持现状。不要把平面路块叠到世界道路上。

## 1. 外部资产包审计与导入隔离约定

本地外部包位于 `assets/external/LowPolyJapaneseTownBuildings/`（已在 `.gitignore` 中被 `/assets/external/` 整目录忽略）。审计原始元数据（`manifest.json`、`PIVOTS.txt`、`SIZES.txt`、`LODs/LOD_LIST.txt`、`palette/palette32.json`、`palette/palette32_tone.png`、`README.md`）结论如下：

1. **规模与坐标系**：
   - 共 35 个基础模型（`total_tris = 176288`）：**15 栋成品独立建筑**（Apartments 6、Commercial 7、Houses 2）、14 个可堆叠模块（`*_module_*`）、6 个屋顶/街道小型道具（`Props`），另有 11 栋建筑的 `_b` / `_c` 变色版本（22 个文件）。
   - 真实米制（`1 unit = 1 m`）。Blender 原生：X 右 / Y 深 / Z 上，正面朝 `-Y`；glTF / Godot 导入后：X 右 / Y 上 / Z 前（`+Z` 朝前），底面原点在 **地块前左角 `y = 0`**，各成品建筑底部分别自带 `y ∈ [-0.3016, 0.0]` m 的 0.3 m 内置浅基座；几何沿 `+X`（宽度 W）与 `-Z`（深度 D）延伸。
   - **本步裁剪规则**：仅接入 **15 栋成品独立建筑**；显式跳过全部 14 个 `*_module_*` 拼装墙片，暂不挂载 6 个屋顶/街边小道具（留待后续街道装饰阶段）。
2. **LOD 覆蓋**：
   - `LODs/LOD_LIST.txt` 提供手工减面版本 `_LOD1.glb`（14 栋成品楼具备，仅 `tb_kanban_shop_2f_01` 原生 2208 面无需 LOD1）与 `_LOD2.glb`（`tb_danchi_5f_01`、`tb_mansion_10f_01`、`tb_tower_mansion_24f_01`、`tb_warehouse_workshop_01` 4 栋具备）。
   - 实测 GLB 头结构：LOD1/LOD2 将多材质合并为单表面 `palette32`，网格节点保持相同局部坐标基准（`bbox_min/max` 一致）。
3. **调色板与材质结构**：
   - `palette/palette32_tone.png` 为 `512×256`（8×4 格，每格纵向 3 段明暗调），共使用 28 色（索引 0–27，后 4 格洋红保留）。
   - 注意 Blender UV 原点在左下，glTF/Godot UV 原点在左上（`V_gltf = 1 - V_blender`）：例如索引 27 `slate`（`#5E5B57`）在 Godot UV 空间位于 `(0.4375, 0.875)`，索引 14 `stone`（`#A8A197`）位于 `(0.8125, 0.375)`。
   - 成品楼材质：`palette32`、`palette32_WindowGlow`、`Kobo_Emissive` 均采样同一张 `palette32_tone.png`（`doubleSided = true`，nearest 过滤）；`tb_tower_mansion_24f_01` LOD0 另含 `Kobo_Glass`（`alphaMode: BLEND` 玻璃阳台护栏）。
4. **Git 零跟踪与 Godot 导入隔离**：
   - `/assets/external/` 维持在 `.gitignore`，任何外部模型/贴图/示例均**严禁入库**。
   - 在 `assets/external/LowPolyJapaneseTownBuildings/Godot_Sample_Project/.gdignore` 与 `assets/external/LowPolyJapaneseTownBuildings/scene/.gdignore` 放置空白 `.gdignore` 文件，确保 `godot --import` 与 APK 打包完全跳过包内自带的嵌套示例工程与 12.5 MB 总装演示场景，避免污染主工程 `.godot/imported/` 与包体。
   - 运行时与代码严禁对 `assets/external/` 使用静态 `preload(...)`，一律采用运行时存在性探测与加载，保证公开仓库删去 `assets/external/` 后零报错运行。

## 2. 建筑资产目录、运行期归一化与白模回退

1. **五类分区映射**（对齐 `GigantCityGenerator` 五类分区 / 建筑类别）：

| GigantCity 分区 | 外部成品楼映射 | 备注 |
| :--- | :--- | :--- |
| **CBD（高层）** | `tb_tower_mansion_24f_01`、`tb_mansion_10f_01`、`tb_office_building_8f_01` | 高层塔楼与大型写字楼，LOD0/1/2 全配 |
| **Commercial（商业）** | `tb_office_building_8f_01`、`tb_tenant_building_7f_01`、`tb_pencil_building_6f_01`、`tb_shop_house_3f_01`、`tb_kanban_shop_2f_01` | 狭长商住楼、招牌店屋与中型写字楼 |
| **Residential（住宅）** | `tb_mansion_5f_01`、`tb_danchi_5f_01`、`tb_danchi_4f_01`、`tb_wooden_apartment_2f_01` | 团地住宅、公寓与木造集合住宅 |
| **Industrial（工业）** | `tb_warehouse_workshop_01`、`tb_parking_garage_3f_01` | 卷闸门仓库厂房与多层立体停车库 |
| **Suburb（郊野低密度）** | `tb_house_tile_2f_01`、`tb_house_modern_2f_01` | 瓦顶二层独栋与现代带太阳能板住宅（亦覆盖低层住宅 `floors <= 2`） |

2. **非破坏性运行期归一化与 5.0 m 共享材质地基基座**：
   - 不修改任何外部原始 `.glb` 文件。运行期加载场景后提取各 `MeshInstance3D` 网格，做三项归一化：
     1. **底面中心原点对齐**：将局部包围盒底面中心移至 `(0, 0, 0)`（保留原建筑 `-0.3 m` 浅基脚语义，仅当 `min.y` 偏离 `[-0.5, 0.05]` 时修正至 `y = 0`），消除“前左角原点”带来的旋转偏心与重叠风险；同时按 Godot `ArrayMesh` 顺时针正面绕序规则校正镜像/负缩放心法线与绕序。
     2. **材质合并压降 DrawCall**：将同一模型中同采样 `palette32_tone.png` 的 `palette32` / `palette32_WindowGlow` / `Kobo_Emissive` 表面合并为 **Surface 0**（复用唯一共享 `StandardMaterial3D`：`palette32_tone.png` + `TEXTURE_FILTER_NEAREST` + `CULL_DISABLED`）；`Kobo_Glass` 保留为 Surface 1（共享半透明玻璃材质）。由此每栋楼同屏通常仅需 **1 个材质 / DrawCall**。
     3. **5.0 m 地基基座防悬空**：直接在 Surface 0 附加高度 `5.0 m`（外部包 `y ∈ [-5.0, -0.05]`，白模 `y ∈ [-5.0, 0.0]`）的底座裙边盒体，UV 指向 `palette32_tone.png` 的 `slate` 深灰石材槽 `(0.4375, 0.875)`，复用同一共享调色板材质、零额外 DrawCall。
3. **缓坡/台地贴地高程公式**：
   - `GigantCityRenderer` 在安置建筑时向 `GigantTerrainHeight::sample_world_base` 采样建筑足印中心 `h_c` 及 4 角 `h_min .. h_max`，结合缩放后的基座有效深度 `eff_foundation = foundation_depth_m * scale_y`（默认 `5.0 m`），取：
     `y_place = min(h_c + 0.25 * (h_max - h_c), h_min + max(eff_foundation - 0.5, 0.0))`
   - 当 `eff_foundation >= 5.0` 时基座底端处于 `y_place - eff_foundation <= h_min - 0.5`，在 `GigantCityGenerator` 允许的街区坡度上限（`≤ 0.25`，常见 20 m 足印落差 `≤ 5 m`）及台地边缘处，四个角均可稳定扎入地表至少 `0.5 m` 而建筑本体首层又不被过度掩埋。
4. **公开仓库零外部依赖白模回退**：
   - 当 `assets/external/LowPolyJapaneseTownBuildings` 缺失（或传入 `force_whitebox = true`）时，自动回退至程序化低面数占位 Mesh（LOD0 含屋檐/女儿墙分阶 ~48 面 + LOD1 简化体 ~24 面 + 同款 5.0 m 深灰基座），全部 15 个原型共用 **1 个** `StandardMaterial3D`（`vertex_color_use_as_albedo = true`），保持相同真实米制尺寸与底面中心原点。

## 3. 分组 MultiMesh 渲染与 S0/S1/桥梁调度对接（`GigantCityRenderer`）

1. **C++ 热路径实现（`src/gigant_city_renderer.{h,cpp}`）**：
   - **S0 精细渲染圈**：按 `(原型 × LOD 级)` 划分 `MultiMeshInstance3D` + `GigantMultiMeshPool` 批组，并另设共享 `S0FarPool`（单材质盒体 + 逐实例颜色）承载 S0 远端建筑（`d > lod2_dist` 至 `s0_radius`），以极低三角面和 1 个 DrawCall 覆盖完整 S0 半径的同时，维持每栋建筑在 `building_map` 中的独立位置与永久 ID。
   - **LOD 切换策略**（带 12 m 滞后环防边界抖动，相机移动 `≥ 16 m` 增量重评）：
     - Linux Forward+ 巡检默认：`LOD0 ≤ 65 m`、`LOD1 ≤ 175 m`、`LOD2 ≤ 300 m`、`S0_FAR > 300 m`（仅 LOD0 开启 4 级联阴影投射，LOD1/LOD2/S0Far 关闭阴影，避免主视图 + 4 阴影 Pass 导致的 5× 三角面膨胀突破 1.5M 红线）。
     - Android Mobile 巡检默认：`LOD0 ≤ 40 m`、`LOD1 ≤ 90 m`、`LOD2 ≤ 145 m`、`S0_FAR > 145 m`（仅 LOD0 开启 2 级联阴影投射，LOD1/LOD2/S0Far 关闭阴影；同时高面数成品楼在 Mobile 端自动降阶以 `_LOD1`/`_LOD2` 作为 LOD0，Clipmap 地形使用 6 级覆盖 `±4 km` 大于 2.3 km 距离雾，严控 Mobile DrawCall 与三角面在 `< 180 / < 450K` 红线内）。
   - **永久建筑 ID ↔ MultiMesh 槽位映射**：通过 `GigantMultiMeshPool`（ADR-13）维护全局逻辑 `uint64 building_id ↔ (pool_id, slot_index)` 双向映射，支持 O(1) 单实例尾部交换移除（`remove_building`）且生命周期内 `buffer_uploads == 0`（从不调用 `set_buffer`）。
   - **S1 远景圈（2–8 km）**：接收 `GigantStreamScheduler` 的 S1 区块 `block_proxies`，按街区引用计数与 S0 互斥（凡 S0 任一子区块活跃的街区自动隐藏对应 S1 Proxy，杜绝重叠闪烁），统一提交至单个 `S1ProxyPool`（`use_colors = true` 按五类分区着色，零物理节点）。
   - **跨河桥梁占位**：汇总 S0/S1 区块 `bridges`（按 `(wx, wz)` 生成确定性 ID 并引用计数去重），从 `corridors` 自动判别沿 X 或 Z 方向朝向，提交至共享 `BridgePool`（含桥面、护栏与深水桥墩，零物理节点）。
   - **浮动原点联动**：`on_origin_shifted(offset)` 通过 `GigantMultiMeshPool::shift_all_transforms(offset)` 在 C++ 侧一次性平移全部活跃实例变换并调用 `MultiMeshInstance3D::reset_physics_interpolation()`，与 `GigantTerrain` / `GigantStreamScheduler` 保持米级同源同步。

## 4. 地形 `u_layer3_control` 路网接入与双端环境预设

1. **地形 Shader 与 `GigantTerrain` 扩充**：
   - 在 `assets/shaders/gigant_terrain_clipmap.gdshader` 中新增与 `u_height` 同规格同 toroidal 寻址的 `u_surface_mask`（`RGBA8 129×129`，`filter_nearest`），在顶点着色器完成采样（避免增加片元纹理采样压力，兼容 Mobile TBDR）：
     - `R` 通道：来自 `GigantCityGenerator` 的 `16×16 @4 m` 路网权重，经 `u_layer3_control.x` 控制混合深色沥青路面与路缘过渡；
     - `G` 通道：城市街区硬化水泥权重，经 `u_layer3_control.z` 控制呈现清晰的城市基底与荒野绿地分化；
     - `B` 通道：河谷浅滩权重（源自 `GigantTerrainHeight::sample_world_river`），经 `u_layer3_control.w` 控制呈现砂砾浅滩岸线与浅蓝河水；
     - `u_layer3_control.y` 继续保留给阶段 4 `CraterStamp` 染色通道。
   - 保持 `GigantTerrain::get_stats()["vram_bytes"]` 原口径（高度纹理字节数）不变以保障 ADR-15 测试向后兼容，新增 `surface_vram_bytes` 报告遮罩纹理预算；默认 `u_layer3_control` 初值为 `(0, 0, 0, 0)`，调用 `enable_surface_control(true)` 或写入区块数据时激活。
   - 移除 terrain shader 的 `shadows_disabled` 以接收建筑投射的太阳平行光阴影（地形自身仍保持 `SHADOW_CASTING_SETTING_OFF`）。
   - **地形几何与空间约定**：遵循 Godot `ArrayMesh` 顺时针（CW）正面绕序构建 Clipmap 格网，并设置合理 `custom_aabb`；Shader `fragment()` 按 Godot 规则将世界法线经 `VIEW_MATRIX` 转换至视图空间输出至 `NORMAL`（同时保留世界 `world_n.y` 用于缓坡/陡崖混合）；C++ 传入 `ShaderMaterial` 的无 `: source_color` `vec3` 反照率 uniform 采用 **线性 RGB** 空间以与 Godot PBR 光照对齐。
2. **双端 `WorldEnvironment` 预设**：
   - `data/environments/gigant_env_mobile.tres`（Mobile 基线优先验证）：`ProceduralSkyMaterial` + `TONE_MAPPER_FILMIC` + 深度距离雾（260–2300 m），`volumetric_fog_enabled = false`，禁用 SSAO/SSR/SDFGI/Glow；配合 2 级联 300 m 短距方向光阴影。
   - `data/environments/gigant_env_forward_plus.tres`（Linux Forward+）：同源日光天空 + 开启轻量体积雾（`density = 0.00045`、`length = 4200 m`）+ 远距深度雾（900–7800 m），配合 4 级联 768 m 方向光阴影。

## 5. 阶段 2 巡检场景与双端性能红线

- 新增独立巡检场景 `tests/stage2/stage2_inspect.tscn` 与脚本 `tests/stage2/stage2_inspect.gd`（不改动 `scenes/main/main.tscn`、`scripts/main/main.gd` 与 `project.godot`）：
  - 使用 `GigantInputNode` 实现跨端自由飞行（PC 键鼠 + Android 触屏虚拟摇杆/右半屏拖拽/升降按钮）与 4 个预设巡检机位（街景近距、台地斜坡接缝、高空分区全景、跨河桥梁与远山）。
  - 实时在屏幕 HUD 与控制台/`logcat` 输出 `FPS`、`DrawCall`、`可见三角面`、`S0/S1/桥梁活跃实例数`、`RSS 内存`，对照设计文档 §五.2 红线：**PC < 600 DrawCall / < 1.5M 面**，**Android < 180 DrawCall / < 450K 面**。
- 导出脚本 `tests/stage2/export_stage2_android_debug.sh` 采用与 PoC 相同的 `project.godot` 临时备份恢复机制导出 `builds/android/gigant-stage2-debug.apk`。

## 6. 阶段 2 终检视觉校准

针对终检实拍发现的三类视觉缺陷，在不突破双端红线且保持 `TERRAIN_HEIGHT_VERSION = 1` 及既有 ADR-15 / ADR-16 合同的前提下实施如下校准：

1. **抑制城区高频起伏并平滑河床水位（`GigantTerrainHeight`）**：
   - 将 `base` 双倍频噪声由 `8 m × 5 m + 32 m × 2 m` 调谐为低频缓起伏 **`64 m × 0.60 m + 128 m × 2.20 m`**，彻底消除城区与河岸"蛋托状"高频小土包；
   - 低地 `hills` 范围为 `-1.0 + 12.0 * terrace`（`[-1.0, +11.0] m`），使近域总高严守 `[-20, 40] m` 红线且城市台地高于浅滩水位；
   - 基于 L1 城市包络权重（`city_w`：与 `GigantCityGenerator` 对齐 `R ∈ [640, 2560] m`、`ANCHOR_RIDGE_REJECT_M = 180.0`、`ANCHOR_SHALLOW ∈ [-1.2, -0.15]`；内圈 `≤ 0.90 R` 满权、`0.90 R .. 1.25 R` 平滑退火）衰减城区残余高频起伏，并按 `128 m` 街区做中心平缓 + 跨街区 `±14 m` 光滑斜坡台地整地，保留 `1.5 km` 外 `0–250 m` 远景山脊与荒野丘陵起伏；
   - 将浅滩河道核心带宽（`|n512| ∈ [0.030, 0.044]`）相对 `ridge` 叠加压平至局部 `-3.0 m` 水平浅水床标高，两侧（`|n512| ∈ [0.044, 0.11]`）平滑抬升成堤岸缓坡（`bank_target_local = +1.5 m`），消除远域山脊深切突变；`sample_world_river` 与 `layers["river"]` 阈值合同保持不变。
2. **修复 Mobile 过度白盒化与 Far/S1 调色板化**：
   - `GigantBuildingCatalog` 为全部 15 个原型生成轻量化（~80–168 三角面）**调色板贴图化日式风格 LOD2**，直接复用共享 `palette32_tone.png` `StandardMaterial3D`（含门窗腰线、檐口/瓦顶/看板特征与 `5.0 m` `slate` 地基基座，零额外材质）；
   - Mobile / Forward+ 巡检 LOD 切换阈分别校准为 **`(45, 95, 320)` m** 与 **`(48, 140, 360)` m**（仅 LOD0 投射阴影，LOD2 覆盖至 `320–360 m` 中远景），在严格守住双端三角面与 DrawCall 红线的前提下，使 Mobile 近中景同步呈现成片 `L0`/`L1`/`L2` 日式建筑而非白盒；
   - 共享白模/远景材质开启 `vertex_color_is_srgb = true`，降低 `S0Far` / `S1Proxy` 顶面亮度，并由 `GigantCityRenderer` 为每栋 `S0Far` 与每个 `S1Proxy` 街区分配温和的日式建筑调色板色差。
3. **建筑首层防掩埋与桥梁引道衔接**：
   - `GigantCityRenderer::on_s0_chunk_loaded` 改用 `placed_y = min(h_max + 0.15, h_min + max(eff_foundation - 0.6, 0.0))`，确保整地台地内建筑首层显露、地基扎稳不悬空；
   - 桥梁网格两端增设斜坡引道翼墙，`_add_bridge_refs` 对齐河堤岸高程并保持 `≥ 3.6 m` 净空跨过水平水面，Clipmap 地形 Shader 收紧桥下道路掩码（`smoothstep(0.34, 0.56, river_raw)`）以杜绝沥青纹理溢入河面。

## 7. 巨人中远景建筑过渡

日式包及白模沿用 50–200 m 档的相机斜距与后撤补偿。补偿从 50 m 渐入，至 100 m 进入完整效果并设上限，LOD0 仍按实际相机斜距选取。S0Far 采用单个 12 面盒体与共享材质。S0Far 与 S1 按米制立面坐标绘制低对比窗格，用屏幕导数淡化远处窗格。材质复用实例色，零纹理采样，浮动原点平移时窗格相位稳定。

后备 LOD1 的补偿上限为 12 m，LOD2 为 190 m。100 m 巨人水平后撤 88 m 时，LOD2 阈值约从 220 m 延至 355 m（Mobile），从 360 m 延至 495 m（Forward+）。Kenney 使用下表的平面焦点半径，从近到远分配已计入阴影级联的三角面预算。已经处于相应层级的楼可多保留 12 m，减少边界反复切换。密集街区的有效覆盖可随预算收短。

| 渲染器 | LOD0 投影半径 | LOD1 真模型上限 | 真模型预算（含阴影） | 100 / 200 / 400 m 最大采样峰值 |
| --- | ---: | ---: | ---: | ---: |
| Mobile | 52 m | 400 m | 155,000 面 | 33 次绘制 / 418,966 面 |
| Forward+ | 52 m | 850 m | 1,000,000 面 | 128 次绘制 / 1,398,833 面 |

实拍采用 Linux Radeon Vulkan，三个身高档各采集四个第三人称方向及一个第一人称角度。最远 Kenney 实例距脚下分别为 399.75 m 和 849.32 m。短距和中距每个原型共用一个单表面网格，15 个原型复用三个套件图集材质。
