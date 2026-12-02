# ADR-12: 阶段 1 PoC-01 / PoC-02 / PoC-03 正式排期与执行框架

- **状态**：已采纳（Accepted）——本次排期执行；阶段 1 关门归档更新（2026-12-02）：PoC-01 / 02 / 03 已完成 Android 真机验收（01 FAIL / 02 PASS / 03 PASS，数据回填见 `tests/pocs/README.md`）；ADR-05 已依 §4 裁定条件与真机数据终裁**方案 B**并冻结（见 [ADR-05](ADR-05-footprint-physics-route.md)）
- **决策日期**：阶段 1 第三步（PoC 排期）实施时
- **上游基线**：AGENTS.md §4 / §5；《Godot 4 无限单巨人游戏设计文档（v3.2）》第六章（阶段 1）、第七章（H1–H4 与 PoC 验收标准）、第八章（ADR-05 / ISS-06）；《巨人架构评审.md》ADR-01 / ADR-03 / ADR-05；ADR-07 ~ ADR-11
- **范围**：仅 PoC-01 / PoC-02 / PoC-03 的排期、红线、数据分工与交付方式。**不执行 PoC-04（Clipmap VTF / 验证 H2）**，不实现任何正式游戏玩法。

## 1. 启动条件（全部满足，方可动工）

1. **阶段 1 第二步已完成**：大世界坐标（ADR-08）、格点哈希噪声（ADR-09）、浮动原点管理器
   `GigantFloatingOrigin`（ADR-10，含 `reset_physics_interpolation()` 调用链路与 `origin_shifted` 信号）、
   统一输入抽象（ADR-11）均已落地并通过 `tests/smoke/` 断言（commit `67541f4`）。
2. **双端构建管线已通**（ADR-07）：`linux/x86_64` 与 `android/arm64` 的 `template_debug` + `template_release`
   四目标全部编译通过，产物由根目录 `gigant.gdextension` 引用。
3. **GigantFloatingOrigin 已落地**：PoC-02 直接复用该类，不另起炉灶。
4. 引擎基线不变：官方 Godot 4.7.x 标准发行版、`precision=single`、Jolt Physics、Linux Forward+ /
   Android Mobile 双端覆盖（AGENTS.md §2）。

## 2. 工程边界（硬约束）

- 全部 PoC 代码只放 **`tests/pocs/`**；PoC-03 的核心热路径模块按任务要求新增于 `src/gigant_multimesh.{h,cpp}`
  （选型见 ADR-13）。
- **不修改**正式主场景（`scenes/main/main.tscn`、`scripts/main/main.gd`）与 `project.godot`
  的主场景、双端渲染器基线配置；不实现巨人/人类角色、城市生成、正式踩踏/坐下事件、存档等任何玩法。
- GDScript 仅用于 PoC 场景胶水、调试与测试驱动；核心热路径（MultiMesh 尾部交换与映射维护）在
  C++ GDExtension（AGENTS.md §3）。
- PoC-02 需要物理插值：**运行时**由 PoC 场景调用 `SceneTree.set_physics_interpolation_enabled(true)`
  开启（4.7 原生支持按 SceneTree 开关），**不修改 project.godot**。

## 3. 各项 PoC 验收红线（量化，超阈值即 FAIL）

### PoC-01（验证 H1 / 裁定 ADR-05 的数据准备）

场景：4 块相邻 65×65 `HeightMapShape3D`（65 顶点 × 1 m 间距 = 64 m 区块，按 64 m 网格对齐；
实测 Godot 4.7.2 中该形状以**中心**对齐锚定，StaticBody 位于区块中心）、50 个活动刚体
（`RigidBody3D`，`can_sleep = false` 保持常驻求解，20 个落在形变区内、30 个在区外）。
单次跨 4 区块同步形变 = 同一帧内依次赋值 4 块 `map_data`（模拟一次踩踏的环形陨坑，中心在 4 块共享角点）。

| 指标 | 阈值（Android 真机验收） | 说明 |
| :-- | :-- | :-- |
| 单次提交耗时 | **< 1.5 ms** | 4 块 `map_data` 赋值总耗时（含引擎内高度场重建） |
| 踩踏当帧物理帧耗时 | **< 8.0 ms** | 引擎监视器 `Performance.TIME_PHYSICS_PROCESS`，取踩踏帧及其后 2 帧窗口的最大值 |
| 刚体爆飞 | 任意采样点 `abs(linear_velocity) > 20 m/s` → FAIL | 踩踏后全程采样 |
| 刚体穿模 | 沉降检查（踩踏后 90 物理帧）时刚体中心低于双线性插值地形面 **0.5 m** 以上 → FAIL | 表面高度由 PoC 自持的高度数据解析计算 |
| 数值异常/出界 | 位置含 NaN/Inf，或 `\|y\| > 100 m`、`\|x\| > 256 m`、`\|z\| > 256 m` → FAIL | 穿出物理世界判定 |
| 未扰动区完整性 | 区外 30 刚体位移 **> 0.05 m** 或 `\|v\| > 0.3 m/s` → FAIL | 踩踏不得影响形变区外刚体 |

补充约束（实测发现，写入实现）：HeightMapShape3D 高度数据必须存在实际变化（全零高度场实测出现
表面偏移异常）；刚体放置须离区块接缝 ≥ 1 m（实测刚体恰好压在高度场角点顶点上时可能滑落——这是
Jolt 高度场边缘顶点的已知行为，属测试设计约束，不计入穿模 FAIL）。

### PoC-02（验证 ADR-01）

场景：`GigantFloatingOrigin` + 静态地板 + 12 个刚体 + 1 个带骨骼测试节点（`Skeleton3D` 6 骨链 +
`BoneAttachment3D` 挂方块网格，代码驱动正弦摆动；不做正式角色/动画）；相机与全部受管节点一起注册平移。
开启物理插值（运行时 `set_physics_interpolation_enabled(true)`）后执行 1000 m 瞬时平移
（参考点 `(1000, 0, 0)`，`shift_threshold` 默认 512 m，节点平移量 `(-1000, 0, 0)`）。

| 指标 | 阈值 | 说明 |
| :-- | :-- | :-- |
| 速度瞬变 | 跨平移调用前后 `Δv > 0.01 m/s`（向量范数）或 `Δω > 0.01 rad/s` → FAIL | 纯位置平移不得注入冲量 |
| 平移后扰动 | 后续 30 物理帧内任意刚体 `\|v\| > 0.5 m/s` → FAIL | 地板与刚体同步平移，相对关系不变 |
| 受管节点同步偏移 | 每个受管节点位置变化 ≠ 平移量（容差 1e-3 m）→ FAIL | 含刚体、静态地板、骨骼节点、相机 |
| 插值重置链路 | `get_last_reset_calls() != 受管节点数` 或 `!= shifted_nodes` → FAIL | ADR-10 §4 断言 |
| 信号 | `origin_shifted` 恰好发射一次且 `offset == (-1000, 0, 0)`（容差 1e-6）→ 否则 FAIL | |
| 画面核查 | 真机可视模式肉眼核查无抖动/拉伸/闪跳 | 提供"带插值重置"与"无重置对照组"两种平移按钮对照 |

Linux headless 无法肉眼核查画面，"无肉眼可见抖动"一项以 Android 真机可视模式为唯一验收源；
headless 端只断言上表可量化项。

### PoC-03（验证 ADR-03）

场景：1 个 MultiMesh（容量 1200，`TRANSFORM_3D`）填满 1200 实例，单帧（单次 `remove_batch` 调用）
移除 60 个逻辑实例。核心算法在 C++（ADR-13）。

| 指标 | 阈值 | 说明 |
| :-- | :-- | :-- |
| 单批移除耗时 | **< 0.2 ms** | C++ `std::chrono::steady_clock` 测量，仅计尾部交换 + 映射维护 + RS 应用调用 |
| 零全量重传 | 生命周期内 `buffer_uploads != 0`（调用过 `MultiMesh.set_buffer`）→ FAIL；每批 `transform_updates` 增量 **> 移除数** → FAIL（全量重传特征是每批 ≈ 活跃实例数级写入） | 可观测计数器证明：每次移除只写 1 个被交换的尾部实例 + 递减 `visible_instance_count` |
| 映射一致性 | `verify_mapping()` 双向校验非 100%（`逻辑 ID → 索引` 与 `索引 → 逻辑 ID` 逐项互查、计数一致、可见数一致）→ FAIL | 每批移除前后全量校验 |

headless 佐证：dummy RenderingServer 不回读实例数据（实测 `get_instance_transform` 不往返），故映射
一致性断言基于 C++ 侧自持权威数据；真实 GPU 路径（`multimesh_instance_set_transform` 部分更新、
无全量 Stall）由 Android 真机可视模式确认。

## 4. Linux 数据与 Android 真机数据的分工

- **Linux（headless 自动化基准）= 中间数据，不等于 Android 验收结论**：
  - 命令：`godot --headless --path . --script res://tests/pocs/poc0X/poc0X_bench.gd`，退出码 0 = PASS。
  - 每项输出多次采样的**中位数与最大值**（PoC-01：20 次踩踏迭代；PoC-02：20 次平移（10 组 ±1000 m）；
    PoC-03：60 批移除采样），并检查输出中的 ERROR / WARNING（退出码 0 不代表无错）。
  - 数据与 PASS/FAIL 判定记录于 `tests/pocs/README.md`。
- **Android（真机）= 验收数据源**：通过 PoC 入口场景逐项运行，量化结果上屏并 `print()` 输出
  （logcat 可见）；采集方式与过滤命令见 `tests/pocs/README.md`。
- **ADR-05 保持"暂缓决定"**：本轮只记录 Linux 数据并留出真机数据回填位置
  （`tests/pocs/README.md` 的 PoC-01 真机数据表）。**ADR-05 裁定条件原文**
  （《巨人架构评审.md》§四 ADR-05 / 设计文档 v3.2 §八，一字不改）：
  > 若 **PoC-01** 在 Android 实机上单次 4 块更新耗时 ≤ 1.5 ms 且物理帧无 Spike，则采纳方案 A；
  > 若产生严重卡顿或破坏稳定性，则立即切换至方案 B。
  （方案 A：踩踏时直接覆写受影响区块 `HeightMapShape3D.map_data`；方案 B：主地形物理保持静态，
  凹陷仅渲染层呈现，物理层在活动实体足底动态生成微型凸包代理。）
  本 ADR 与本轮工程**不提前替 ADR-05 下结论**，裁定待 Android 真机数据回填后按上述条件执行。

## 5. PoC 入口与 Mobile 基线兼容确认

- `tests/pocs/poc_menu.tscn` 为轻量入口：可逐项选择并运行三项 PoC 的可视模式，运行后量化结果
  上屏 + `print()` 日志输出。
- 输入：按钮尺寸按触屏优化（≥ 80 px 高），鼠标/触屏原生可点；键盘以 Control 焦点系统
  （方向键移动焦点、Enter/Space 激活）+ 物理键位快捷键（1/2/3 选择、Q 退出）支持。这与 ADR-11
  "双端输入收敛"思路一致，但**不绑定**正式玩法 move/look 抽象（PoC 入口只做菜单导航）。
- **Mobile 兼容确认方式**（分级）：
  1. 静态约束：入口与 PoC 场景只用 Mobile 基线功能——无自定义 Shader、无 Forward+ 专属特性
     （无体积雾/计算着色器/贴花），材质仅 `StandardMaterial3D`，环境仅背景色 + `DirectionalLight3D`
     + 环境光，UI 仅默认主题 Control；
  2. Linux 侧引擎级验证（Xvfb 虚拟显示 + lavapipe 软件 Vulkan，`--rendering-method mobile` 启动
     入口场景冒烟）：**本轮执行环境（AI 代理沙盒）拒绝启动带显示的引擎进程，未能执行**；
     本机有显示环境时可按 `tests/pocs/README.md` 中的命令补跑；
  3. 最终确认：Android 真机（Mobile 渲染器）安装 APK 逐项运行（README 附步骤），以真机结果为准。

## 6. Android 测试 APK 交付方式

- 本机导出模板仅有 `~/.local/share/godot/export_templates/4.7.2.stable/android_debug.apk`
  （**无 `android_release.apk`**），因此只能导出 **debug APK**，不伪造 release 数据。
- APK 入口须为 PoC 入口场景，而 `project.godot` 主场景配置不可修改：导出脚本
  `tests/pocs/export_android_debug.sh` 在导出前**临时备份** `project.godot` 并把 `run/main_scene`
  指到 `res://tests/pocs/poc_menu.tscn`，导出完成后（含失败中断）自动恢复原文件——仓库内
  `project.godot` 最终保持原样（`git status` 可验证）。
- 导出预设确认项：`export_presets.cfg` Android 预设 `architectures/arm64=true` 单架构、
  `armeabi-v7a/x86/x86_64=false`；横屏锁定由 `project.godot` `display/window/handheld/orientation=0`
  （Landscape）与预设 `screen/immersive_mode` 承接（ADR-04）。
- 产物：`builds/android/gigant-poc-debug.apk`（`builds/` 在 `.gitignore` 内，不提交）。

## 7. 交付物清单（本轮）

| 交付物 | 位置 |
| :-- | :-- |
| 排期与框架决策 | 本文件（ADR-12） |
| PoC-03 核心模块选型 | ADR-13 |
| MultiMesh 尾部交换 C++ 模块 | `src/gigant_multimesh.{h,cpp}`（注册于 `register_types.cpp`） |
| PoC-01 场景/基准 | `tests/pocs/poc01/` |
| PoC-02 场景/基准 | `tests/pocs/poc02/` |
| PoC-03 场景/基准 | `tests/pocs/poc03/` |
| PoC 入口 UI | `tests/pocs/poc_menu.tscn`、`poc_menu.gd` |
| Android 导出脚本 | `tests/pocs/export_android_debug.sh` |
| Linux 实测数据 + 真机运行说明 + ADR-05 回填位 | `tests/pocs/README.md` |

## 后果与边界

- PoC 结论（尤其 PoC-01）在 Android 真机数据回填前不得用于裁定 ADR-05；Linux 数据只作趋势参考
  （桌面 CPU 与移动端大小核、内存带宽差异显著）。
- PoC 代码不入正式场景树、不注册进任何正式系统；阶段 2+ 若复用 PoC-03 的 `GigantMultiMeshPool`，
  届时按正式模块标准评审（本 ADR 不预支该决策）。
- PoC-04（H2 / ADR-06 相关）仍处暂缓，待 1 周技术刺探排期（设计文档 §八），不在本轮。
