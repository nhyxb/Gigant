# Gigant 阶段 1 PoC（tests/pocs/）

阶段 1 排期执行的 **PoC-01 / PoC-02 / PoC-03**（决策记录见
[ADR-12](../../docs/adr/ADR-12-poc010203-scheduling.md) 与
[ADR-13](../../docs/adr/ADR-13-poc03-multimesh-pool.md)）与 **PoC-04**（2.5D Clipmap + VTF，
验证 H2；决策记录见 [ADR-14](../../docs/adr/ADR-14-poc04-clipmap-vtf-scheduling.md)，
范围与红线承接 [ADR-06](../../docs/adr/ADR-06-2.5d-terrain-route.md) §5）。
全部代码只在 `tests/pocs/`（PoC-03 核心热路径模块在 `src/gigant_multimesh.{h,cpp}`，
PoC-04 核心热路径模块在 `src/gigant_clipmap.{h,cpp}`），
不触碰正式主场景与 `project.godot` 基线，不实现任何正式玩法。

| PoC | 验证目标 | 红线（Android 真机为准） |
| :-- | :-- | :-- |
| PoC-01 | 跨 4 区块高度场同步形变（H1 / 裁定 ADR-05 的数据准备） | 提交 < 1.5 ms；物理帧 < 8.0 ms；50 刚体无穿模爆飞 |
| PoC-02 | 浮动原点 1000 m 瞬时平移（ADR-01） | Δv ≤ 0.01 m/s；节点偏移误差 ≤ 1e-3 m；reset 与信号链路正确 |
| PoC-03 | MultiMesh 密集数组尾部交换（ADR-03） | 单批 60 移除 < 0.2 ms；零全量重传；映射 100% 正确 |
| PoC-04 | 自研 2.5D Clipmap + R32F 高度图 VTF 顶点位移（H2，ADR-06 方案 A） | ① 稳定 60 FPS；② 无 mediump 阶梯伪影；③ 地形绘制 < 3.5 ms；④ 单次 CraterStamp < 1.5 ms；⑤ 512 m 平移采样按位一致、画面无跳变 |

## Android 真机验收结论（阶段 1 关门归档，2026-12-02）

四项 PoC 已在 **Android 真机（Debug APK，Mobile 渲染器，Jolt Physics）** 完成验收，
逐项数据回填于下文各表（logcat 原始记录见本机 `poc_android.log`，按仓库纪律不入库）：

| PoC | 真机判定 | 结论去向 |
| :-- | :-- | :-- |
| PoC-01 | **FAIL**（提交 3.469 / 3.498 / 3.523 ms 全部超 1.5 ms 红线 2.3×；物理帧监视器峰值 15.318 ms 超 8.0 ms 红线） | H1 **证伪** → [ADR-05](../../docs/adr/ADR-05-footprint-physics-route.md) 终裁并冻结**方案 B** |
| PoC-02 | **PASS**（0.233 ms 平移、Δv/Δω = 0、偏移误差 0.00000 m、插值重置 15/15、真机目检无抖动拉伸） | ADR-01 验证关闭 |
| PoC-03 | **PASS**（20 批排空 1200 实例，C++ 0.071–0.186 ms、buffer_uploads 恒 0、映射 20/20 批 100% 一致） | ADR-03 验证关闭 |
| PoC-04 | **PASS**（①–⑤ 全过：稳定 60 FPS、无 mediump 伪影、绘制差 < 3.5 ms、CraterStamp 0.394 ms、±513 m 平移按位一致） | H2 **验证通过**关闭 → [ADR-06](../../docs/adr/ADR-06-2.5d-terrain-route.md) 方案 A 进入正式地形系统立项；跨 64 m 全量重索引 24.825 ms 为阶段 2 toroidal 增量更新输入依据 |

阶段 1 关门与架构决策冻结的正式记录：[ADR-05](../../docs/adr/ADR-05-footprint-physics-route.md)
（方案 B 终裁）与 [ADR-06 §7](../../docs/adr/ADR-06-2.5d-terrain-route.md)（PoC-04 验收更新）。

## 目录

```
tests/pocs/
├── README.md                      # 本文件（Linux 中间数据 + Android 真机验收数据回填 + 运行说明）
├── poc_common.gd                   # HUD 构件 / 统计与格式化工具
├── poc_menu.tscn / .gd             # PoC 入口（触屏大按钮 + 键盘焦点/快捷键）
├── export_android_debug.sh         # Android debug APK 导出（临时主场景交换 + 自动恢复）
├── poc01/
│   ├── poc01_world.gd              # 世界搭建 + 踩踏 + 异常检测 + 基准
│   ├── poc01_visual.gd / .tscn     # 可视模式（地形网格 + HUD + 对照按钮）
│   └── poc01_bench.gd              # headless 基准入口（SceneTree 脚本）
├── poc02/
│   ├── poc02_world.gd              # 浮动原点平移 + 断言 + 基准
│   ├── poc02_visual.gd / .tscn     # 可视模式（刚体 + 骨骼链 + 对照组按钮）
│   └── poc02_bench.gd
├── poc03/
│   ├── poc03_world.gd              # 1200 实例填充 / 批量移除 / 映射断言 + 基准
│   ├── poc03_visual.gd / .tscn     # 可视模式（MultiMesh 阵列 + HUD）
│   └── poc03_bench.gd
└── poc04/
    ├── poc04_world.gd              # 世界搭建 + 踩踏/平移/步进断言 + 四阶段基准
    ├── poc04_visual.gd / .tscn     # 可视模式（相机/灯光/HUD + 真机验收操作台）
    ├── poc04_clipmap.gdshader      # VTF 顶点位移着色器（Mobile 基线，mediump 显式规避）
    └── poc04_bench.gd              # headless 基准入口（SceneTree 脚本）
```

## Linux headless 基准（实测数据）

命令（`-- --quick` 为快速冒烟，不出正式数据）：

```bash
godot --headless --path . --script res://tests/pocs/poc01/poc01_bench.gd
godot --headless --path . --script res://tests/pocs/poc02/poc02_bench.gd
godot --headless --path . --script res://tests/pocs/poc03/poc03_bench.gd
godot --headless --path . --script res://tests/pocs/poc04/poc04_bench.gd
```

环境：Godot 4.7.2.stable（官方 openSUSE 构建包）、Jolt Physics、headless（dummy 渲染后端）、
物理 60 Hz 节拍。**以下均为 Linux x86_64 中间数据，不等于 Android 验收结论**
（ADR-12 §4：Android 真机数据才是验收与 ADR-05 裁定依据）。

### PoC-01（20 次迭代 + 1 次不计入统计的预热）

两次完整运行（同机先后执行，机器负载不同，数据同时列出以示波动）：

| 指标 | Run A | Run B | 红线（Android） |
| :-- | :-- | :-- | :-- |
| 单次 4 块 map_data 提交（中位 / 最大） | 1.463 / 1.893 ms | 1.125 / 1.659 ms | < 1.5 ms |
| 踩踏窗口物理帧，监视器 TIME_PHYSICS_PROCESS（中位 / 最大） | 3.481 / 13.398 ms | 0.722 / 2.246 ms | < 8.0 ms |
| 踩踏窗口物理帧间隔扣除 16.667 ms 节拍（中位 / 最大） | 4.070 / 5.480 ms | 4.047 / 4.108 ms | < 8.0 ms |
| 刚体爆飞（\|v\| > 20 m/s） | 无（实测最大 ~9.3 m/s，为落入 5 m 陨坑的自由落体末速） | 无 | 0 例 |
| 刚体穿模（低于双线性地形面 > 0.5 m） | 无（实测最大穿深 ~0.01 m） | 无 | 0 例 |
| 数值异常 / 出界 / 区外扰动（位移 > 0.05 m 或 \|v\| > 0.3 m/s） | 无（区外位移 ≤ 0.0008 m） | 无 | 0 例 |

- **Linux 参考判定：FAIL**（两次运行的单次提交最大值 1.893 / 1.659 ms 均超 1.5 ms 红线；
  物理帧按 wall 扣节拍口径 < 8 ms 为 OK；稳定性 0 异常）。
- **测量口径说明**：
  - "提交耗时" = 4 次 `HeightMapShape3D.map_data` 赋值的墙钟时间（引擎内同步重建 Jolt 高度场，
    即 H1 关注的重建成本主体）；
  - `TIME_PHYSICS_PROCESS` 由引擎按**渲染帧**更新，headless 下渲染帧与物理帧交错会把相邻物理帧
    的计算量合并计入同一值（Run A 的 13.398 ms 最大值与同帧 wall 数据 +4.0 ms 矛盾，判为聚合伪影），
    故物理帧红线的 Linux 参考判定采用"监视器中位数 + wall 扣节拍最大值"双口径；
  - "wall 扣节拍" = 相邻物理帧回调时间戳之差减去 60 Hz 节拍（16667 µs），为单帧实际计算量
    （含物理步进与全部回调），是本环境下最接近"物理帧耗时"的诚实单帧度量。
- 退出码：Run B 为 1（Linux 参考判定 FAIL）；输出经检查 **无 ERROR / WARNING**。

### PoC-02（10 组 ±1000 m 平移，共 20 次）

| 指标 | 实测 | 红线 |
| :-- | :-- | :-- |
| 平移执行耗时（C++ 遍历 14 受管节点 + 插值重置，中位 / 最大） | 0.038 / 0.065 ms | — |
| 速度瞬变 Δv / Δω（跨平移调用前后） | 0.00000 m/s / 0.00000 rad/s | ≤ 0.01 / 0.01 |
| 平移后 30 物理帧最大刚体速度 | 0.000 m/s | ≤ 0.5 |
| 受管节点同步偏移误差（含刚体/地板/骨骼节点） | 0.000000 m | ≤ 1e-3 |
| reset_physics_interpolation 调用 / origin_shifted 信号 | 每次 14/14 节点、信号恰 1 次、offset 精确 | 必须一致 |

- **Linux 参考判定：PASS**（20/20 次平移全部断言通过）；退出码 0；无 ERROR / WARNING。
- "画面与骨骼无肉眼可见抖动拉伸"一项 **headless 无法验证**，以 Android 真机可视模式为唯一
  验收源（入口 → PoC-02 → 「平移 1000m（带插值重置）」应完全无感；「对照组」按钮执行
  无重置的同幅度平移，应能观察到一帧拖影/闪跳——对照组即重置作用的直接证据）。

### PoC-03（3 轮排空，共 60 批 × 60 实例移除）

| 指标 | 实测（中位 / 最大） | 红线 |
| :-- | :-- | :-- |
| 单批移除 60 实例（C++ steady_clock，含 RS 应用调用） | 0.006 / 0.009 ms | < 0.2 ms |
| 单批移除 60 实例（GDScript wall 交叉核对） | 0.011 / 0.017 ms | — |
| 全量重传（MultiMesh.set_buffer 调用数） | 0（生命周期恒 0） | = 0 |
| 每批 transform 写入增量 | ≤ 60（只写被交换的尾部实例） | ≤ 移除数 |
| 映射双向一致性（每批移除前后全量校验） | 60/60 批全部 consistent=true | 100% |

- **Linux 参考判定：PASS**；退出码 0；无 ERROR / WARNING。
- 生命周期计数（3 轮）：adds=4800、removals=3600、transform_updates=8377、
  visible_count_updates=8404、buffer_uploads=0。
- 口径说明：headless（dummy RenderingServer）下 `get_instance_transform` 不回读，
  映射一致性断言基于 C++ 侧自持权威数据（ADR-13 §2）；真实 GPU 路径以真机可视模式确认为准。

### PoC-04（1 预热 + 20 次踩踏；10 组 ±513 m 平移往返 = 20 次平移；8 步相机步进）

场景：5 级嵌套 clipmap（每级 128 格、间距 1/2/4/8/16 m、共享区块对齐中心 C = snap(cam, 64)；
L0 全方形 + L1~L4 环形 + 双缘裙边），顶点 70,913 / 三角 138,240 / draw calls 5 /
R32F 高度纹理 5 × 129×129（合计 ~333 KB VRAM）。核心在 C++ `GigantClipmapTerrain`
（`src/gigant_clipmap.{h,cpp}`），着色器 `poc04_clipmap.gdshader`（VTF 顶点位移，
Mobile 基线，mediump 显式规避设计见 ADR-14 §3.3）。

两次完整运行（同机先后执行，数据同时列出以示波动）：

| 指标 | Run A | Run B | 红线（Android） |
| :-- | :-- | :-- | :-- |
| 单次 CraterStamp 提交（C++ steady_clock：数据修改 + 5 级纹理更新，中位 / 最大） | 0.057 / 0.120 ms | 0.085 / 0.152 ms | **< 1.5 ms** |
| CraterStamp 局部写（AABB 外纹素按位不动断言 × 20 次） | 20/20 OK | 20/20 OK | 100% |
| 陨坑中心深度剖面（raised-cosine 满深，20 次） | 20/20 OK | 20/20 OK | 100% |
| 512 m+ 平移一致性（采样/纹素/uniform 按位一致 + 节点位移精确 + 零重索引，20 次） | 20/20 OK | 20/20 OK | 100% 按位一致 |
| origin_shifted 信号次数 / 管理器 shift_count | 20/20 | 20/20 | 一致 |
| 平移联动耗时（C++ 5 节点重定位，中位 / 最大） | 0.001 / 0.005 ms | 0.001 / 0.001 ms | —（无线） |
| 走动重居中（相机跨瓦片移动，与平移正交，中位 / 最大） | 14.911 / 18.525 ms | 14.823 / 18.605 ms | —（信息项） |
| 相机步进重索引（5 级瓦片全量重算 + 纹理更新，中位 / 最大） | 15.047 / 15.428 ms | 15.126 / 15.828 ms | —（信息项） |

- **Linux 参考判定：PASS**（④ 计时两轮中位/最大均远低于 1.5 ms；⑤ 按位断言 20/20；
  网格结构校验 + GigantLatticeNoise 交叉核对 80 点全对）；退出码 0；无 ERROR / WARNING。
- **headless 不可测项**（以 Android 真机为唯一验收源）：① 帧率、② mediump 阶梯伪影目检、
  ③ 地形绘制耗时（GPU 侧；headless 为 dummy RenderingServer）。
- 口径说明：
  - "提交耗时" = 陨坑入列 → 各级受影响纹素 AABB 重算（局部写）→ 5 级 `ImageTexture.update`
    的墙钟全程（对齐 PoC-01 物理口径的渲染层对称项；Godot 4.7 无局部区域上传 API，
    每级全量上传 66 KB R32F 即 PoC 口径，ADR-14 §3.4）；
  - "重索引耗时" = 相机跨 64 m 网格时 5 级瓦片全量重算（~83K 纹素 × 2 倍频噪声 + 陨坑列表），
    随陨坑数增长（21 个陨坑时 ~15 ms）——正式阶段以 toroidal 增量更新优化，
    PoC 不做（ADR-14 §6）；该项**不在任何红线内**，仅作正式设计参考数据；
  - 平移一致性断言用 `==` 精确比较（平移量取整数 513 m → origin_global 恒整数，
    fp32 无舍入，等值即按位一致，ADR-14 §3.5）。

## Android 真机运行（验收数据源）

**APK 位置**：`builds/android/gigant-poc-debug.apk`（约 28.9 MB，含 PoC-01~04；`builds/` 已在 .gitignore，
不入库）。**注意：本机导出模板只有 `android_debug.apk`，没有 `android_release.apk`，
只能导出 debug APK——本包不是 release 构建，不代表 release 性能特征。**

安装与日志：

```bash
adb install -r builds/android/gigant-poc-debug.apk
# 启动并看日志（Godot 的 print() 走 logcat，tag 为 godot）
adb logcat -c && adb logcat | grep -E "godot|poc0|poc-menu"
# 或只看错误：
adb logcat -c && adb logcat *:E | grep -i godot
```

真机逐项操作（APK 入口即 PoC 菜单，触屏点击或键盘 1/2/3/4）：

1. **PoC-01**：进入后点「踩踏（跨 4 区块形变）」。每次点击执行一次跨 4 区块的
   `map_data` 同步提交，屏幕显示单次提交耗时 / 物理帧 / 刚体异常与 PASS/FAIL；
   形变区内 20 个橙色方块应落入陨坑，区外 30 个蓝色方块应纹丝不动。重复点击多次采样。
2. **PoC-02**：点「平移 1000m（带插值重置，ADR-01）」——画面应完全无抖动/拉伸/闪跳
   （刚体与骨骼摆动如常）；再点「对照组：平移无重置」——应能观察到一帧拖影/闪跳，
   此对比即 `reset_physics_interpolation()` 作用的肉眼证据。
3. **PoC-03**：点「移除 60（单帧尾部交换）」——方块阵列应瞬时减少 60 个且无整阵列
   闪烁/重建；屏幕显示单批耗时与 RS 写入计数（transform 增量 ≤ 60、buffer_uploads 恒 0）。
4. **PoC-04**：进入后地形应立即出现（5 级 clipmap：近处细、远处粗的环形嵌套 + 远缘裙边）。
   - 点「踩踏 CraterStamp」多次：区块共享角附近出现 7.2 × 2.9 m 椭圆陨坑（跨区块边界），
     屏幕显示单次提交耗时（红线 ④ < 1.5 ms）与触及纹素数；
   - 点「平移 513 m」：**画面应纹丝不动**（相机与地形层级节点同向同量平移；红线 ⑤ 目检），
     屏幕显示按位一致断言 OK / 联动耗时 / 零重索引；再点一次平移回去；
   - 连续点「相机步进 +100 m」：地表连续滑动（触发跨瓦片重索引，显示重索引耗时）——
     **红线 ② 目检**：不得出现 ~1 m / 0.5 m / 0.125 m 量级的跳变台阶、高度量化平台、
     或 LOD 接缝处顶点周期性错位闪烁；静止时（10 s）亦不得有任何顶点位置抖动；
   - 点「隐藏地形」再点「显示地形」：对照 HUD 的 TIME_PROCESS min/max（30 帧窗口）
     差值即地形绘制成本（红线 ③ < 3.5 ms）；HUD 顶部 FPS 应稳定 60（红线 ①）。
5. 每项的量化结果同时上屏与输出 logcat；把 logcat 中的数值回填到下表即可完成验收记录
   ——本轮（2026-12-02）已按此流程完成采集并回填下文四张回填表（PoC-01 / 02 / 03 / 04）。

### PoC-01 Android 真机数据回填表（ADR-05 裁定依据，已回填并裁定）

> 真机验收环境：**Debug APK（非 release 构建）+ Mobile 渲染器 + Jolt Physics**。
> 裁定条件原文（《巨人架构评审.md》§四 ADR-05）：**"若 PoC-01 在 Android 实机上
> 单次 4 块更新耗时 ≤ 1.5 ms 且物理帧无 Spike 则采纳方案 A；若产生严重卡顿或破坏稳定性
> 则立即切换至方案 B。"** 真机数据已于 2026-12-02 回填，ADR-05 终裁**方案 B**
> （决策记录见 [ADR-05](../../docs/adr/ADR-05-footprint-physics-route.md)）：

| 指标（Android 真机） | 实测值（回填） | 红线 | 判定（回填） |
| :-- | :-- | :-- | :-- |
| 单次 4 块 map_data 提交（本轮 3 次采样） | 3.469 / 3.498 / 3.523 ms（中位 3.498 / 最大 3.523） | < 1.5 ms | **FAIL**（3/3 全部超红线 2.3× 以上） |
| 踩踏当帧物理帧（监视器） | 峰值 15.318 ms | < 8.0 ms | **FAIL**（Spike 成立，超红线 ~1.9×） |
| 踩踏窗口物理帧间隔（wall，佐证口径） | 25.797–33.703 ms | —（信息项） | 超两倍 60 Hz 节拍，佐证踩踏帧卡顿 |
| 50 刚体爆飞 / 穿模 / 出界 / 区外扰动 | 0 例（最大速度 9.19 m/s < 20；最大穿深 0.002 m < 0.5 m；区外位移 ≤ 0.0011 m < 0.05 m；无 NaN / 出界） | 0 例 | PASS（稳定性未破坏） |
| 真机型号 / SoC / 帧率模式 | 未随本轮实测数据记录（不影响上述判定） | — | — |
| **ADR-05 裁定结论** | **方案 B**：提交耗时与物理帧两项红线双双突破，命中"产生严重卡顿"分支；稳定性分支不成立 | | |

- 采样说明：本轮真机采样 3 次（原验收口径建议 ≥ 10 次采样）；3 次提交耗时全部落在
  3.469–3.523 ms 窄带内且超红线 2.3× 以上，样本量不改变 FAIL 判定与裁定结论。
- **ADR-05 裁定已执行**（2026-12-02 阶段 1 关门）：终裁方案 B 并冻结于
  [ADR-05](../../docs/adr/ADR-05-footprint-physics-route.md)；`tests/pocs/poc01/` 代码保留为
  方案 A 路线的证伪存档，不移植进正式系统。

### PoC-02 Android 真机数据回填表（ADR-01 验收，已回填）

| 指标（Android 真机） | 实测值（回填） | 红线 | 判定（回填） |
| :-- | :-- | :-- | :-- |
| ±1000 m 平移执行耗时 | 0.233 ms（C++ 遍历受管节点 + 插值重置） | —（信息项） | — |
| 速度瞬变 Δv / Δω（跨平移前后） | 0.0000 m/s / 0.0000 rad/s | ≤ 0.01 / 0.01 | **PASS** |
| 平移后 30 物理帧最大刚体速度 | 0.000 m/s | ≤ 0.5 m/s | **PASS** |
| 受管节点同步偏移误差 | 0.00000 m | ≤ 1e-3 m | **PASS** |
| reset_physics_interpolation / origin_shifted 信号 | 15/15 节点全部重置；信号恰 1 次、offset 精确 | 必须一致 | **PASS** |
| 画面与骨骼目检（带重置平移） | 无抖动 / 拉伸 / 闪跳；对照组（无重置）可见一帧拖影，反证重置作用 | 无肉眼可见异常 | **PASS** |

**PoC-02 真机判定：PASS**——ADR-01 验证关闭：浮动原点 + 插值重置链路在真机 Mobile
渲染器下成立，headless 不可测的目检项已按唯一验收源完成。

### PoC-03 Android 真机数据回填表（ADR-03 验收，已回填）

| 指标（Android 真机） | 实测值（回填） | 红线 | 判定（回填） |
| :-- | :-- | :-- | :-- |
| 单批移除 60 实例（C++ steady_clock，20 批 = 1200 实例排空至 0） | 0.071–0.186 ms（中位 ~0.092 / 最大 0.186，距红线余量 7%） | < 0.200 ms | **PASS**（20/20 批） |
| 单批移除 60 实例（GDScript wall 交叉核对） | 0.096–0.222 ms | —（交叉核对项） | 口径一致（红线按 ADR-12 §3 以 C++ steady_clock 计时为准，GD wall 含调用开销） |
| 全量重传（buffer_uploads） | 恒 0（20/20 批） | = 0 | **PASS** |
| 每批 transform 写入增量 | ≤ 60（仅被交换的尾部实例，实测 56–60） | ≤ 移除数 | **PASS** |
| 映射双向一致性（每批移除前后全量校验） | 20/20 批全部 consistent=true（含排空至 0 后） | 100% | **PASS** |

**PoC-03 真机判定：PASS**——ADR-03 验证关闭：真实 GPU 路径下尾部交换零全量重传、
映射 100% 一致，补齐 Linux headless（dummy RenderingServer）侧的佐证缺口（ADR-12 §3）。

### PoC-04 Android 真机数据回填表（H2 / ADR-06 方案 A 验收，裁定 ADR-14 §4 口径，已回填）

> PoC-04 结果的两个出口（ADR-06 §6 / ADR-14 §6）：②/③ FAIL ⇒ 回退方向是 shader 内降级
> （降低 VTF 采样频率 / 放粗 L0 / 近场 CPU 位移混合），**不是**回退 Terrain3D；
> 全部 PASS ⇒ H2 关闭，方案 A 进入正式地形系统立项。

| 指标（Android 真机，Mobile 渲染器） | 实测值（回填） | 红线 | 判定（回填） |
| :-- | :-- | :-- | :-- |
| ① 稳定帧率（HUD 秒刷新，≥ 30 s 观察） | 稳定 60 FPS（全部按钮操作各 ≥ 3 次，无掉帧尖峰） | 60 FPS | **PASS** |
| ② mediump 阶梯伪影目检（静止 10 s + 连续步进；方法见上文第 4 条） | 无跳变台阶、无高度量化平台、LOD 接缝无周期性顶点错位闪烁 | 无台阶/抖动/闪烁 | **PASS** |
| ③ 地形绘制耗时（隐藏/显示对照 TIME_PROCESS 差，30 帧窗口） | < 3.5 ms（隐藏地形前后绘制耗时差） | < 3.5 ms | **PASS** |
| ④ 单次 CraterStamp 提交（C++ steady_clock：数据修改 + 5 级纹理更新全程） | 0.394 ms（触及纹素 36 / 5 级；GDScript wall 交叉核对 0.418 ms） | < 1.5 ms | **PASS**（余量 ~3.8×） |
| ⑤ 平移一致性（画面无跳变目检 + 屏显按位断言 OK） | ±513 m 平移联动 0.005 ms（5 节点重定位）、采样/纹素/常量按位一致断言 OK、画面纹丝不动 | 按位一致 / 无跳变 | **PASS** |
| 真机型号 / SoC / Android 版本 | 未随本轮实测数据记录（不影响上述判定） | — | — |

**PoC-04 真机判定：PASS（①–⑤ 全过）**。命中"全部 PASS"出口：**H2 验证通过并关闭**，
ADR-06 方案 A（自研 2.5D Clipmap + R32F VTF）进入正式地形系统立项；红线 ④ 在 ADR-05
终裁方案 B 后为踩踏当帧**渲染层正式预算**（真机 0.394 ms 满足，余量 ~3.8×）。

**信息项（不在任何红线内，阶段 2 工程输入）**：相机跨 64 m 网格触发 5 级瓦片**全量重索引**
实测 **24.825 ms**（陨坑清空后的全量重生成 24.134 ms 同量级）——正式地形系统必须改为
**toroidal 环形增量更新**（只重算暴露的 L 形区域），该真机数据为 ADR-06 §7 承接的
阶段 2 设计输入依据（ADR-14 §3.2 / §6）。

## Mobile 基线兼容确认

- 静态约束（已满足）：入口与 PoC-01~03 场景无自定义 Shader、无 Forward+ 专属特性
  （无体积雾/计算着色器/贴花），材质仅 `StandardMaterial3D`，环境仅背景色 +
  `DirectionalLight3D` + 环境光，UI 仅默认主题 Control。**PoC-04 是预期内的例外**：
  其自定义 VTF 着色器是验证对象本身（H2），经 ADR-14 §2 排期裁定引入——只用 Vulkan core
  能力（顶点纹理采样 + 片元 dFdx/dFdy），无 Forward+ 专属特性、无 discard 循环、
  地形不投影不收影（`shadows_disabled` + `SHADOW_CASTING_SETTING_OFF`），
  并按 AGENTS.md §2 铁律以 Android Mobile 真机为最终验证。
- Linux 侧引擎级验证（Xvfb + lavapipe 软件 Vulkan，`--rendering-method mobile` 启动入口冒烟）：
  **本轮在 AI 代理沙盒中执行被工具策略拒绝（禁止启动带显示的引擎进程），未能执行**。
  有显示环境的本机可补跑：
  ```bash
  Xvfb :77 -screen 0 1280x720x24 & sleep 2
  DISPLAY=:77 VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/lvp_icd.x86_64.json \
      godot --path . --rendering-method mobile --quit-after 90 res://tests/pocs/poc_menu.tscn
  ```
  （llvmpipe 软渲染较慢，跑通无渲染 ERROR 即可。PoC-04 建议再进可视模式看一眼地形与陨坑。）
- 最终确认：Android 真机（Mobile 渲染器）安装上述 APK 逐项运行，以真机结果为准——
  **已执行（2026-12-02）**：四项 PoC 真机验收完成（PoC-01 FAIL / PoC-02 / 03 / 04 PASS，
  数据见上文回填表），PoC-04 的自定义 VTF 着色器（H2 验证对象）在真机 Mobile 基线验证通过。

## Android APK 导出方式（ADR-12 §6）

```bash
# 前置：四目标 .so 已构建（bin/libgigant.android.template_debug.arm64.so 必须存在）
ANDROID_HOME="$HOME/Android/Sdk" .venv/bin/scons -j$(nproc) platform=android arch=arm64 \
    target=template_debug ndk_version=29.0.14206865

# 导出（入口为 PoC 入口场景；脚本会临时改 main_scene 并在结束时恢复 project.godot）
tests/pocs/export_android_debug.sh
```

导出脚本逻辑：备份 `project.godot` → 把 `run/main_scene` 临时指向
`res://tests/pocs/poc_menu.tscn` → `godot --headless --export-debug "Android" ...` →
恢复原文件（`EXIT trap` 保证失败也恢复）。仓库内 `project.godot` 最终保持原样
（`git status` 验证）。已验证产物：`lib/arm64-v8a/libgigant.android.template_debug.arm64.so`
与 `assets/gigant.gdextension` 均在包内，`project.binary` 的
`application/run/main_scene = res://tests/pocs/poc_menu.tscn`。
