# Gigant 阶段 1 PoC（tests/pocs/）

阶段 1 排期执行的 **PoC-01 / PoC-02 / PoC-03**（决策记录见
[ADR-12](../docs/adr/ADR-12-poc010203-scheduling.md) 与
[ADR-13](../docs/adr/ADR-13-poc03-multimesh-pool.md)；**不执行 PoC-04**）。
全部代码只在 `tests/pocs/`（PoC-03 核心热路径模块在 `src/gigant_multimesh.{h,cpp}`），
不触碰正式主场景与 `project.godot` 基线，不实现任何正式玩法。

| PoC | 验证目标 | 红线（Android 真机为准） |
| :-- | :-- | :-- |
| PoC-01 | 跨 4 区块高度场同步形变（H1 / 裁定 ADR-05 的数据准备） | 提交 < 1.5 ms；物理帧 < 8.0 ms；50 刚体无穿模爆飞 |
| PoC-02 | 浮动原点 1000 m 瞬时平移（ADR-01） | Δv ≤ 0.01 m/s；节点偏移误差 ≤ 1e-3 m；reset 与信号链路正确 |
| PoC-03 | MultiMesh 密集数组尾部交换（ADR-03） | 单批 60 移除 < 0.2 ms；零全量重传；映射 100% 正确 |

## 目录

```
tests/pocs/
├── README.md                      # 本文件（Linux 实测数据 + 真机运行说明 + ADR-05 回填位）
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
└── poc03/
    ├── poc03_world.gd              # 1200 实例填充 / 批量移除 / 映射断言 + 基准
    ├── poc03_visual.gd / .tscn     # 可视模式（MultiMesh 阵列 + HUD）
    └── poc03_bench.gd
```

## Linux headless 基准（实测数据）

命令（`-- --quick` 为快速冒烟，不出正式数据）：

```bash
godot --headless --path . --script res://tests/pocs/poc01/poc01_bench.gd
godot --headless --path . --script res://tests/pocs/poc02/poc02_bench.gd
godot --headless --path . --script res://tests/pocs/poc03/poc03_bench.gd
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

## Android 真机运行（验收数据源）

**APK 位置**：`builds/android/gigant-poc-debug.apk`（约 28.8 MB；`builds/` 已在 .gitignore，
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

真机逐项操作（APK 入口即 PoC 菜单，触屏点击或键盘 1/2/3）：

1. **PoC-01**：进入后点「踩踏（跨 4 区块形变）」。每次点击执行一次跨 4 区块的
   `map_data` 同步提交，屏幕显示单次提交耗时 / 物理帧 / 刚体异常与 PASS/FAIL；
   形变区内 20 个橙色方块应落入陨坑，区外 30 个蓝色方块应纹丝不动。重复点击多次采样。
2. **PoC-02**：点「平移 1000m（带插值重置，ADR-01）」——画面应完全无抖动/拉伸/闪跳
   （刚体与骨骼摆动如常）；再点「对照组：平移无重置」——应能观察到一帧拖影/闪跳，
   此对比即 `reset_physics_interpolation()` 作用的肉眼证据。
3. **PoC-03**：点「移除 60（单帧尾部交换）」——方块阵列应瞬时减少 60 个且无整阵列
   闪烁/重建；屏幕显示单批耗时与 RS 写入计数（transform 增量 ≤ 60、buffer_uploads 恒 0）。
4. 每项的量化结果同时上屏与输出 logcat；把 logcat 中的数值回填到下表即可完成验收记录。

### PoC-01 Android 真机数据回填表（ADR-05 裁定依据）

> ADR-05 保持"暂缓决定"（ADR-12 §4）。裁定条件原文：**"若 PoC-01 在 Android 实机上
> 单次 4 块更新耗时 ≤ 1.5 ms 且物理帧无 Spike 则采纳方案 A；若产生严重卡顿或破坏稳定性
> 则立即切换至方案 B。"** 本轮不替 ADR-05 下结论，以下留空待真机数据回填：

| 指标（Android 真机） | 实测值（回填） | 红线 | 判定（回填） |
| :-- | :-- | :-- | :-- |
| 单次 4 块 map_data 提交（中位 / 最大，≥ 10 次采样） | ____________ | < 1.5 ms | ____________ |
| 踩踏当帧物理帧（中位 / 最大） | ____________ | < 8.0 ms | ____________ |
| 50 刚体爆飞 / 穿模 / 出界 / 区外扰动 | ____________ | 0 例 | ____________ |
| 真机型号 / SoC / 帧率模式 | ____________ | — | — |
| **ADR-05 裁定结论** | ____________（方案 A / 方案 B，依据上表） | | |

真机数据回填后，按 ADR-12 §4 的裁定条件执行 ADR-05，并把裁定结果记录进新的决策文档
（修订 AGENTS.md 或新增 ADR），不在本 README 内裁定。

## Mobile 基线兼容确认

- 静态约束（已满足）：入口与 PoC 场景无自定义 Shader、无 Forward+ 专属特性
  （无体积雾/计算着色器/贴花），材质仅 `StandardMaterial3D`，环境仅背景色 +
  `DirectionalLight3D` + 环境光，UI 仅默认主题 Control。
- Linux 侧引擎级验证（Xvfb + lavapipe 软件 Vulkan，`--rendering-method mobile` 启动入口冒烟）：
  **本轮在 AI 代理沙盒中执行被工具策略拒绝（禁止启动带显示的引擎进程），未能执行**。
  有显示环境的本机可补跑：
  ```bash
  Xvfb :77 -screen 0 1280x720x24 & sleep 2
  DISPLAY=:77 VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/lvp_icd.x86_64.json \
      godot --path . --rendering-method mobile --quit-after 90 res://tests/pocs/poc_menu.tscn
  ```
  （llvmpipe 软渲染较慢，跑通无渲染 ERROR 即可。）
- 最终确认：Android 真机（Mobile 渲染器）安装上述 APK 逐项运行，以真机结果为准。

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
