# ADR-14: PoC-04 自研 2.5D Clipmap + VTF 正式排期（验证 H2）

- **状态**：已采纳（Accepted）——本次排期执行（ADR-06 §6 预留的"动工前另立排期决策"即本文件）；执行完毕：PoC-04 已于 2026-12-02 通过 Android 真机验收（红线 ①–⑤ 全 PASS，H2 关闭；数据回填见 `tests/pocs/README.md`，路线关门记录见 ADR-06 §7；同日 ADR-05 终裁方案 B，见 [ADR-05](ADR-05-footprint-physics-route.md)）
- **决策日期**：2026-12-02（阶段 1 第五步：PoC-04 排期与实施）
- **上游基线**：AGENTS.md §2 / §3 / §4 / §5；ADR-06（方案 A 裁定 + §5 PoC-04 最小验证范围与红线 ①–⑤）；
  ADR-07（双端构建管线）、ADR-08（int64 区块坐标）、ADR-09（格点哈希噪声）、ADR-10（GigantFloatingOrigin
  与 `origin_shifted` 信号）、ADR-12（Linux 中间数据纪律与 PoC 排期模式）、ADR-13（PoC 热路径模块入 `src/` 的先例）
- **范围**：仅 PoC-04 的排期、几何/纹理/着色器设计裁定、验收口径与交付方式。**不实现正式地形系统**
  （不做纹理材质工作流、不做地形碰撞、不做存档与区块流式），不修改正式 Main 场景与 `project.godot` 基线。

## 1. 启动条件（全部满足，方可动工）

1. **ADR-06 已裁定方案 A（自研 C++ 2.5D Clipmap）**，Terrain3D 判定不契合且不引入主工程；其 §5 已定义
   PoC-04 最小验证范围，**正式执行排期即本 ADR**（对齐 ADR-06 §6"动工前按 ADR-12 模式另立排期决策"纪律）。
2. **PoC-01 / 02 / 03 已落地**（commit `830d413`）：PoC-01 提供方案 B 语义下 CraterStamp 红线的对称参照；
   PoC-02 已验证 `GigantFloatingOrigin` 机制（本 PoC 直接复用该类与 `origin_shifted` 信号）；ADR-13 已确立
   PoC 热路径 C++ 模块的工程模式。
3. **双端构建管线可用**（ADR-07）：`linux/x86_64` 与 `android/arm64` 的 `template_debug` 均可构建，
   `tests/pocs/export_android_debug.sh` 的临时主场景交换导出机制已验证。

## 2. 工程边界（硬约束）

- GDScript / 着色器 / 场景全部隔离于 **`tests/pocs/poc04/`**；入口挂入 `tests/pocs/poc_menu.tscn`
  （新增第 4 项，不改动既有 1/2/3 项行为）。
- **热路径模块位置裁定**（ADR-06 §5.1 预留的决策点）：Clipmap 网格生成、高度瓦片数据、CraterStamp 写入、
  瓦片重索引按 **ADR-13 先例** 落于 `src/gigant_clipmap.{h,cpp}`（C++ GDExtension，注册名
  `GigantClipmapTerrain`）。理由与 ADR-13 相同：高热路径按 AGENTS.md §3 必须走 C++；PoC-03 的
  `GigantMultiMeshPool` 已验证"PoC 核心模块入 `src/`、不触碰正式场景"的隔离模式可行。
- **不修改** `scenes/main/`、`scripts/main/`、`project.godot`（含主场景与双端渲染器配置）；
  `src/register_types.cpp` 仅新增一行 `GDREGISTER_CLASS(GigantClipmapTerrain)`（既有注册不动）。
- PoC-04 **引入自定义 Shader**（VTF 顶点位移是本 PoC 的验证对象），这打破 PoC-01~03 的"无自定义 Shader"
  约束是**预期内的**；约束改为：着色器只用 Mobile 基线功能（无 Forward+ 专属特性、无贴花/体积雾/计算着色器、
  无 `discard` 循环依赖），并按 AGENTS.md §2 铁律 **先在 Mobile 基线验证**（Android 真机为准）。
- 物理完全不参与（PoC-01 已覆盖物理路径；本 PoC 只验证渲染层），基准无 Jolt 交互。

## 3. 核心设计裁定（对 ADR-06 §5.1 的具体化）

### 3.1 几何：5 级嵌套 Clipmap，共享区块对齐中心

| 项 | 裁定 | 说明 |
| :-- | :-- | :-- |
| 级数 / 每级格数 | 5 级，每级 n = 128 格（129×129 顶点/纹素） | ADR-06 §5.1 "固定 4–5 级"取上限以便覆盖远处 |
| 间距 | s_L = 2^L：1 / 2 / 4 / 8 / 16 m/格 | 与 ADR-06 §5.1 示例一致 |
| 覆盖 | E_L = 128·s_L：128 / 256 / 512 / 1024 / 2048 m | L0 即"1 m/格数据窗" |
| L0 | 全方形网格 | 最细级无孔 |
| L1–L4 | 环形网格，孔 = 中央 64 格（半宽 64·s_L，恰为细级 E） | 孔缘与细级外缘**逐顶点精确重合**（见下） |
| 共享中心 | C = snap(cam_global, 64)（区块格，双轴独立取整） | 各 s_L 均整除 64 → 网格顶点与纹素中心精确对齐；各级同 C → 孔嵌套无 gap 无重叠 |
| LOD 切换 | 硬切换 + 裙边（外缘与孔缘各一圈，深度 4·s_L + 8 m） | ADR-06 §5.1 明示允许；裙边顶点在 shader 内与地表同场位移（自带负 y） |
| 三角/顶点量 | 顶点 70,913、三角 138,240（5 级合计） | 远低于 Android 红线"可见三角面 < 450K"，给 3.5 ms 绘制预算留余量 |

**与 ADR-06 §5.1 示例的偏差声明**：示例给"S0 窗口 4×4 区块 = 256 m"。本 PoC 取 **L0 数据窗 = 128×128 m
（2×2 区块）**：256 m 全方形 L0（257² 顶点）将把总三角量推到 ~229K，侵蚀 3.5 ms 绘制预算的验证余量；
足印陨坑 ~7.2×2.9 m 在 128 m 的 1 m/格窗内完全可表达。ADR-06 用"如"字给出的示例数值允许排期时按预算
定稿；正式系统的窗口规格在阶段 2 立项时另定，不由 PoC 预支。

### 3.2 高度数据：每级一张 R32F 纹理（LOD 金字塔），全局锚定

- 每级 `H_L`：129×129 **R32F** `ImageTexture`（66 KB/级，5 级合计 ~332 KB VRAM；对照 Terrain3D 的
  ~96 MB 级数据贴图，见 ADR-06 §2.4）。
- 纹素 ix ↔ **全局坐标** W_L + ix·s_L；瓦片原点 **W_L = C − 64·s_L**（恒为区块对齐整数，ADR-08 语义）。
- 高度值 = `base(gx, gz) + Σ craters`，其中 base = 5.0·`GigantLatticeNoise.sample_global_2d(…, 8.0)
  + 2.0·sample_global_2d(…, 32.0)`（两倍频；ADR-09 确定性，纹素位置为整数米 → 双端按位一致；
  GDScript 侧用同一公开 API 交叉核对，容差为 R32F 存储舍入级）。
- **瓦片重索引**：C 每 64 m 变化 → 5 级瓦片全量重生成（约 83K 纹素求值）。该成本**单独测量与汇报**，
  不在任何红线内；toroidal 增量更新（只算暴露的 L 形区域）记为正式阶段优化，PoC 不做（见 §6）。

### 3.3 着色器：VTF 顶点位移 + mediump 显式规避（H2 的结构化缓解）

```glsl
// 顶点（每级常量，不含任何相机/原点量）：
vec2 uv = VERTEX.xz * u_inv + u_half;      // u_inv = 1/(129·s)，u_half = 64.5/129
VERTEX.y += texture(u_height, uv).r;        // R32F VTF 位移
// 片元：NORMAL = normalize(cross(dFdx(v_world), dFdy(v_world)))（Vulkan core，Mobile 兼容）
```

mediump 截断（阶梯伪影）的显式规避设计，逐条：

1. **世界量永不着色器化**：着色器只消费网格局部属性（|attr| ≤ 64·s ≤ 1024）、每级常量（u_inv/u_half）
   与纹理字节；相机位置、原点状态、瓦片原点**零进入**着色器。大数减法/大数乘法从源头不存在。
2. **网格顶点属性是 s_L 的整数倍**（值域 ≤ 1024）：fp32 与 fp16 下均精确表示，顶点流本身无精度损失。
3. **纹素中心精确命中**：uv = attr·(1/(129s)) + 64.5/129，attr/s 为整数 ∈ [0,128] → uv = (i+0.5)/129
   恰为纹素中心；单次乘加、无中间量级放大。即使驱动以 fp16 执行 UV 路径，误差 < 0.01 纹素
   （fp16 在 [0,128] 整数精确、1/129 的 fp16 舍入相对误差 ~2⁻¹¹），**不产生跨纹素抖动**。
4. **位移只加在 Y**（值域 ±~9 m）：R32F 采样值 fp32 直通（Godot 4 Mobile/Vulkan 按 GLSL450 编译，
   不含 `RelaxedPrecision` 装饰，即 fp32 语义）；残余的"驱动激进降半"风险无法在源码层消除，
   由红线 ② 真机目检实证——这正是 H2 作为"路线无关外生风险"需要 PoC 本身回答的部分（ADR-06 §4）。
5. 片元法线用屏幕空间导数（dFdx/dFdy，Vulkan core），不在顶点做多次邻域采样；材质
   `shadows_disabled` + 节点不投影，保证 ③ 的测量口径干净。
6. 纹理 `filter_linear + repeat_disable` + 精确中心命中 = LINEAR 与 NEAREST 等价，双保险。

### 3.4 CraterStamp：渲染层局部写入（红线 ④ 的对象）

- 陨坑模型：椭圆 raised-cosine 凹陷，50 m 档足印默认 **半轴 3.6 × 1.45 m（约 7.2 × 2.9 m）、深 1.5 m**，
  中心置于区块角附近（跨区块边界，对齐 ADR-06 §5.1 第 4 项）；陨坑持久存于列表，重算公式
  `base + Σ craters` 使各级 LOD 数据自洽。
- 写入路径：对每级求受影响纹素 AABB → **仅重算 AABB 内纹素**（局部写，AABB 外纹素按位不动——基准以
  快照断言证明）→ `ImageTexture.update(image)` 上传。Godot 4.7 未公开局部区域上传 API，每级全量上传
  66 KB R32F 即 PoC 口径（若 ④ 超限，正式阶段再议 `RenderingServer` 层优化，见 §6）。
- 计时：C++ `std::chrono::steady_clock` 包住"数据修改 + 5 级纹理更新调用"全程，GDScript 侧 wall 交叉核对
  （与 PoC-01/03 同口径）。

### 3.5 浮动原点联动：全局锚定 ⇒ 平移零重索引（红线 ⑤ 的语义强于 ADR-06 原案）

ADR-06 §5.1 第 5 项原文为"`origin_shifted` 信号驱动 clipmap 中心重定位与**高度图窗口重索引**"。本设计把
瓦片锚定在**全局坐标**（ADR-08 语义）后，窗口重索引在平移时**结构上不存在**：

- `origin_shifted(offset)` 到来时：相机**全局**位置不变 → C 不变 → W_L 不变 → **纹理字节与着色器 uniform
  完全不变**（按位恒等，结构保证）；C++ 侧仅需把 5 个层级 `MeshInstance3D` 节点位置按 offset 平移
  （与受管节点同向同量，画面连续性等价于 PoC-02 已验证的机制）。
- 真正的重索引只发生在**相机跨瓦片**（走路 64 m 步进）时，与平移正交（见 §3.2）。
- 基准的平移量取**整数 513 m**：origin_global 恒为整数 → 局部坐标差全部为可精确表示的整数，
  fp32 无舍入 → 断言可用 `==` 按位判定（见 §4 口径表）。

### 3.6 数据分工（沿 ADR-12 §4 纪律）

- **Linux headless（中间数据，不等于 Android 验收结论）**：网格结构断言、噪声交叉核对、④ 计时、
  ⑤ 按位断言、重索引计时。GPU 绘制耗时（③）与目检（①②）headless 不可测，只报 CPU 侧提交成本与
  顶点/三角量。
- **Android 真机（中端机，Mobile 渲染器）**：①②③④⑤ 的唯一验收源；量化结果上屏 + `print()` 进 logcat
  （tag `godot`），逐项操作见 `tests/pocs/README.md` PoC-04 节。

## 4. 验收红线与测量口径（对齐 ADR-06 §5.2，逐项落地）

| # | 红线（Android 真机为准） | 测量口径 |
| :-- | :-- | :-- |
| ① | 中端真机稳定 60 FPS | HUD 秒刷新 FPS；跑全部按钮操作各 ≥ 3 次观察无掉帧尖峰 |
| ② | 无 mediump 阶梯伪影/顶点抖动 | 目检方法见下 |
| ③ | 地形绘制 < 3.5 ms | **隐藏/显示地形对照法**：HUD「显示/隐藏地形」按钮切换，`Performance.TIME_PROCESS` + 帧时间差即地形绘制成本（含 VTF 顶点着色器；不含阴影——地形不投影）；辅以 5 draw call / 70,913 顶点 / 138,240 三角的固定量 |
| ④ | 单次 CraterStamp 提交 < 1.5 ms | C++ steady_clock（数据修改 + 5 级纹理更新调用全程），≥ 20 次采样取中位/最大；上屏 + logcat |
| ⑤ | 512 m 平移后采样按位一致、画面无跳变/闪缝 | headless：固定全局点 `sample_height_global`、每级纹素 `read_texel` 快照、着色器常量、节点位移量全部按位断言 + 平移零重索引（regen 计数不变）；真机：目检平移当帧画面 |

**② 的目检方法（真机）**：进入 PoC-04 可视模式，相机对准 L0 窗内陨坑附近 →
(a) 静止观察 10 s：地表应无任何顶点位置闪烁/水波纹；(b) 缓慢步进相机（「相机步进」按钮连续点按）：
地表网格应连续滑动，不得出现 ~1 m / 0.5 m / 0.125 m 量级的**跳变台阶**（mediump 截断的典型 signatures：
高度量化成离散平台、LOD 接缝处顶点呈周期性错位闪烁）；(c) 对照法：Linux Forward+ 下同一画面应与
Mobile 完全一致（着色器无精度分支，两渲染器唯一差异应来自 MSAA/色调映射，不来自几何）。

## 5. 交付与回归

1. 入口挂载：`poc_menu` 新增第 4 项（触屏按钮 + 快捷键 4）；既有 1/2/3/Q 行为不变。
2. Linux headless 基准：`godot --headless --path . --script res://tests/pocs/poc04/poc04_bench.gd`
   （`-- --quick` 快速冒烟），退出码 0/1，输出经检查 **0 ERROR / 0 WARNING**。
3. 回归：`tests/smoke/` 5 项冒烟 + PoC-01/02/03 基准全部重跑，与 `tests/pocs/README.md` 既有 Linux 数据
   对照不回退（PoC-01 维持其既有的 Linux 参考判定 FAIL 退出码 1——那是 ADR-05 待真机裁定的既知结论，
   不是回归）。
4. Android：四目标 .so 重编（`linux/android × debug/release`，ADR-07 全目标纪律），用
   `tests/pocs/export_android_debug.sh` 重新导出 debug APK（入口 = PoC 菜单，含 PoC-01~04）。

## 6. 后果与边界

- **PoC 结果的两个出口**（ADR-06 §6 既定）：②/③ FAIL ⇒ 回退方向是 shader 内降级（降采样频率 / 放粗 L0 /
  近场 CPU 位移混合），**不是**回退 Terrain3D；②③④⑤ PASS ⇒ 方案 A 的 H2 关闭，正式地形系统可立项。
- 瓦片**全量重生成**（~83K 纹素/次，每 64 m 步进一次）是 PoC 简化：toroidal 增量更新、局部区域纹理上传、
  geomorphing 软化 LOD 切换均属正式阶段优化，PoC 不预支；重索引成本单独测量汇报供正式设计参考。
- 陨坑剖面用 `cos(π·e)`（与 PoC-01 同族）：**跨平台按位一致不在此承诺**（libm 舍入差异）——ADR-09 噪声基座
  仍为纯算术路径不受影响；若正式存档格式要求陨坑数据跨平台按位一致，届时换多项式剖面，另立决策。
- PoC-04 的类/方法命名、瓦片规格、陨坑参数**不构成正式地形系统 API 承诺**；`GigantClipmapTerrain` 的
  正式化（并入 `src/` 长期架构 vs 保持 PoC 专用）在阶段 2 立项时按实际验收结果裁定。
