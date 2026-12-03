# Gigant（巨临）

无限单巨人 3D 沙盒。目标平台：Linux PC（Forward+ 渲染器）与 Android ARM64（Mobile 渲染基线），物理统一采用 Jolt Physics。

- 长期工程规范：[AGENTS.md](AGENTS.md)
- 架构决策基线：[巨人架构评审.md](巨人架构评审.md)
- 设计基线：[Godot 4 无限单巨人游戏设计文档（v3.3）](<Godot 4 无限单巨人游戏设计文档（v3.2）.md>)
- 跨尺度世界表达：[ADR-20](docs/adr/ADR-20-multiscale-world-representation.md)
- 巨人步态等价迁移：[ADR-21](docs/adr/ADR-21-gba-walk-equivalence.md)
- 构建管线决策：[docs/adr/ADR-07-gdextension-build-pipeline.md](docs/adr/ADR-07-gdextension-build-pipeline.md)
- 许可证：[MIT](LICENSE)

## 仓库内容与第三方资产

本仓库**只收录源码与设计/决策文档**，不包含任何第三方美术资产：

| 纳入 | 说明 |
| :-- | :-- |
| 源码 | C++ GDExtension（`src/`、`SConstruct`、`gigant.gdextension`）、GDScript 胶水与测试（`scripts/`、`scenes/`、`tests/`） |
| 配置与纯数据 | `project.godot`、`export_presets.cfg`、双端质量 Profile JSON、地形 shader、Environment 资源、仅含骨骼关键帧的步态/急停库 `data/animations/gba_walk.res` 与 `data/animations/gba_walk_stop.res`（**不含模型/贴图/音频**） |
| 文档 | `AGENTS.md`、架构评审、设计文档 v3.3、ADR-05 至 ADR-21 及阶段 4 第一步实施附录 |

| 排除 | 原因 |
| :-- | :-- |
| `assets/external/`（低模日式城镇建筑包、角色模型 `giant.vrm`） | 第三方非开源美术素材，`.gitignore` 整目录忽略，**严禁入库**（[ADR-17](docs/adr/ADR-17-stage2-assets-multimesh-env.md)） |
| `bin/`、`builds/`、`.godot/`、`.sconsign.dblite`、`.venv/`、`*.log` | GDExtension 编译产物、导出包、导入缓存、SCons 签名库、本地虚拟环境与运行日志 |

**没有外部美术包也能跑**：代码对 `assets/external/` 一律采用运行时存在性探测，**严禁静态 `preload`**
（[ADR-17](docs/adr/ADR-17-stage2-assets-multimesh-env.md)），缺失时自动回退程序化白模——城市建筑换成
程序化低面数占位体（LOD0/LOD1 + 统一材质），巨人换成程序化白模骨架并复用同一套 GBA 采样步态。
因此克隆后不装任何外部素材也能零报错启动主场景。

需要真实美术包时，放回下列路径即自动接管，无需改代码：

```text
assets/external/LowPolyJapaneseTownBuildings/   # 城市建筑包（ADR-17 §2）
assets/external/characters/giant.vrm            # 巨人角色模型（.glb 亦可）
user://custom_models/giant.vrm                  # 或用户目录，优先级更高
```

克隆时必须带上 `godot-cpp` submodule：

```bash
git clone --recurse-submodules https://github.com/nhyxb/Gigant.git
```

## 许可证

代码与文档以 [MIT](LICENSE) 发布。仓库内**不含**第三方美术资产；若你自行加入外部素材包，它们各自遵循
原始授权，MIT 不覆盖这些素材。

## 当前进度

**阶段 1 已正式关门（2026-12-02，架构决策冻结）**。五步全部完成：第一步
（GDExtension 构建管线 + 双端交叉编译 + 最小冒烟节点）与第二步（大世界坐标 /
格点哈希噪声 / 浮动原点 / 统一输入）；第三步按正式排期执行 **PoC-01 / PoC-02 / PoC-03**
（决策与红线见 [ADR-12](docs/adr/ADR-12-poc010203-scheduling.md)）；第四步完成
**ADR-06 技术刺探**（Terrain3D 兼容性评估，结论与 PoC-04 最小验证范围见
[ADR-06](docs/adr/ADR-06-2.5d-terrain-route.md)：裁定自研 2.5D Clipmap，Terrain3D 存在
浮动原点/无限世界硬阻塞，不引入主工程）；第五步执行 **PoC-04**（自研 2.5D Clipmap +
R32F VTF 顶点位移，验证 H2；排期与实施见 [ADR-14](docs/adr/ADR-14-poc04-clipmap-vtf-scheduling.md)）。
四项 PoC 已完成 **Android 真机验收**（Debug APK，Mobile 渲染器；数据回填见
[tests/pocs/README.md](tests/pocs/README.md)），阶段 1 验收结论：

- **PoC-01 FAIL**（单次 4 块提交 3.469–3.523 ms 超 1.5 ms 红线、物理帧峰值 15.318 ms 超
  8.0 ms 红线）→ H1 **证伪** → [ADR-05](docs/adr/ADR-05-footprint-physics-route.md) 终裁并
  冻结**方案 B**：主地形物理高度场保持静态，脚印凹陷仅由 Clipmap CraterStamp 在渲染层呈现，
  物理层在活动实体足底按需生成微型凸包代理（`ConvexPolygonShape3D`）；
- **PoC-02 / PoC-03 PASS** → ADR-01（浮动原点）/ ADR-03（MultiMesh 尾部交换）验证关闭；
- **PoC-04 PASS（①–⑤ 全过）** → H2 **验证通过**关闭，ADR-06 方案 A（自研 2.5D Clipmap）
  进入正式地形系统立项（验收更新见 [ADR-06 §7](docs/adr/ADR-06-2.5d-terrain-route.md)）。

**阶段 2 第一步已完成（2026-12-03，[ADR-15](docs/adr/ADR-15-stage2-profiles-rings-terrain.md)）**：
双端质量 Profile、四套加载半径调度骨架与正式 Toroidal 2.5D Clipmap 真起伏地形落地：

1. **双端质量 Profile**（`data/profiles/gigant_profile_{linux,android}.json` + C++
   `GigantQualityProfile`）：后台线程数上限 / LRU 区块缓存上限 / 四套加载半径 /
   阴影、雾效与贴花预算参数，含字段完整性与值域校验。阶段 2 按当时的环境预设配置雾效，v3.3 按 ADR-20 采用双端默认无雾。
2. **四套加载半径调度骨架**（C++ `GigantStreamScheduler`）：极小物理圈 128–256 m /
   S0 精细渲染圈 / S1 远景圈（初始 Profile 2–8 km）/ S2 动态漫游圈（`giant_scale` 缩放入口）+ 全局 LRU
   区块缓存；**ISS-06 工程化承载**——`std::thread` 线程池只做纯数据计算（零 SceneTree
   引用），产物经互斥队列由主线程 `_process` 单帧批量挂载/提交（`max_commits_per_frame` 预算）；
3. **正式 Toroidal 2.5D Clipmap 地形**（C++ `GigantTerrain` + `GigantTerrainHeight`
   权威高度函数 + [assets/shaders/gigant_terrain_clipmap.gdshader]）：toroidal 存储
   （槽位 = 世界格点 mod 129）增量滚动，相机跨 64 m 区块只重算暴露带（Linux headless 实测
   3.4 ms vs 全量重索引 26.6 ms，比值 ~0.13；PoC-04 真机 24.825 ms 信息项为设计输入）；
   多层真起伏宏观地貌（8/32 m 缓起伏 + 256 m 丘陵台地 + 512 m 河谷浅滩 + 2048 m 远景山脊
   0–250 m 距离门控），与 `GigantFloatingOrigin` 平移零重索引联动；shader 严格 Mobile 基线
   （mediump 安全整数 UV 路径 + filter_nearest），预留 4 层地表/路网/CraterStamp 着色扩展通道；
4. **极小物理圈静态高度场流式**（ADR-05 方案 B）：128–256 m 圈内逐 64 m 区块
   `HeightMapShape3D`（65×65 @1 m）加载期一次写入、运行时零覆写，卸载即释放、重进走 LRU；
5. 外部非开源美术目录 `assets/external/` 与临时日志纳入 `.gitignore`（白模回退保留）。

**阶段 2 已收尾，阶段 3 已闭环**。五层城市生成、渲染与双视角沙盒分别见
[ADR-16](docs/adr/ADR-16-stage2-city-five-layers-ids.md)、
[ADR-17](docs/adr/ADR-17-stage2-assets-multimesh-env.md) 和
[ADR-19](docs/adr/ADR-19-stage3-sandbox.md)。

**阶段 4 第一步**以 50–3,200 m 档位、内存脏块恢复、四层破坏结算和 ISS-11 声速调度为基线。[ADR-20 实施附录](docs/adr/ADR-20-stage4-world-destruction.md)

**ADR-20 跨尺度实现**开放 6,400–51,200 m，接入巨人涉水、双端无雾地平线、城市 LOD、宏观破坏印章与降档恢复。1.8 m 人类近域继续使用精细模拟和三维建筑。人口层级与 102,400 m+ 为扩展预留。[ADR-20 主决策](docs/adr/ADR-20-multiscale-world-representation.md)

**阶段 4 第二步**加入巨人第一人称、物理插值相机、400 m 调色板 LOD2、四套程序化废墟、全尺度矢量脚印及按尺度切换的冲击波和声景。双端实拍命令见[阶段 4 表现层附录](docs/adr/ADR-20-stage4-presentation.md#验证入口)。

**阶段 5 第一步**开放 102,400 m，加入归一化前景相机、专用正交剪影、区域城市图与宏观海陆云层。跨档道路、脚印与近域重建的验收入口见[阶段 5 实施附录](docs/adr/ADR-20-stage5-extreme-presentation.md#验证入口)。

阶段 4 的破坏与跨尺度验收入口如下。

```bash
godot --headless --path . --fixed-fps 60 --script res://tests/stage4/gigant_world_destruction_test.gd
godot --headless --path . --fixed-fps 60 --script res://tests/stage4/gigant_multiscale_test.gd -- --whitebox
godot --headless --path . --fixed-fps 60 --script res://tests/stage4/gigant_presentation_test.gd -- --whitebox
```

| 组件 | 版本基线 |
| :-- | :-- |
| 引擎 | 官方 Godot 4.7.x 标准发行版（验证环境 4.7.2.stable） |
| godot-cpp | submodule 固定提交 `327ba4a`，构建时 `api_version=4.7`，`precision=single` |
| 构建 | SCons（仓库内 `.venv`），入口 `SConstruct` |
| 目标 | `linux/x86_64`、`android/arm64`（其他平台显式拒绝） |

## 目录结构

```
Gigant/
├── SConstruct                      # GDExtension 构建入口（双端白名单、api_version=4.7、single 精度）
├── gigant.gdextension              # 扩展清单：entry_symbol=gigant_library_init, compatibility_minimum=4.7
├── export_presets.cfg              # 导出预设：Linux + Android（arm64 / 横屏锁定，ADR-04）
├── project.godot                   # 引擎工程配置（Forward+ / Mobile / Jolt / ETC2-ASTC / 横屏）
├── src/                            # C++ GDExtension 源码（冒烟节点 + 阶段 1 基础设施 + PoC 热路径 + 阶段 2 系统）
│   ├── register_types.{h,cpp}      #   模块初始化与入口符号
│   ├── gigant_test_node.{h,cpp}    #   最小测试节点：调用、属性、信号、SceneTree 读取
│   ├── gigant_grid/noise/origin/input.{h,cpp}   # 阶段 1 基础设施（ADR-08 ~ ADR-11）
│   ├── gigant_multimesh/clipmap.{h,cpp}         # PoC-03 / PoC-04 热路径模块（ADR-13 / ADR-14；PoC 存档并存）
│   ├── gigant_profile/terrain_height/terrain/stream.{h,cpp}  # 阶段 2 第一步（ADR-15：Profile / 权威高度 / toroidal 地形 / 四半径调度）
│   └── gigant_city.{h,cpp}                      # 阶段 2 第二步（ADR-16：L1 五层确定性城市生成 + 永久建筑 ID）
├── data/profiles/                  # 双端质量 Profile JSON（Linux Forward+ / Android Mobile，ADR-15 §2）
├── assets/shaders/                 # 正式地形 shader（Mobile 基线，ADR-15 §5.4）
├── scripts/main/main.gd            # 主场景胶水：仅调用 C++ 冒烟节点，无玩法逻辑
├── scenes/main/main.tscn           # 主场景：Main(Node3D) + CppProbe(GigantTestNode)
├── tests/smoke/                    # headless 冒烟断言（退出码 0/1；共 9 项：5 项阶段 1 + profile/terrain/stream 阶段 2 第一步 + city 阶段 2 第二步）
├── tests/pocs/                     # 阶段 1 PoC-01~04（入口 UI / 基准 / 可视模式 + 真机验收数据，见 tests/pocs/README.md）
├── docs/adr/                       # 决策记录（ADR-05 至 ADR-21，含阶段 4 第一步实施附录）
├── thirdparty/godot-cpp            # git submodule（固定提交）
└── bin/                            # 构建产物（gitignore）：libgigant.<platform>.<target>.<arch>.so
```

## 构建

首次克隆后先取子模块，并准备 SCons（下文命令中的 `godot` 指官方 Godot 4.7.x 可执行文件）：

```bash
git submodule update --init --recursive
python3 -m venv .venv && .venv/bin/pip install scons
```

Linux x86_64（Forward+ 开发验证环境）：

```bash
.venv/bin/scons -j$(nproc) platform=linux   arch=x86_64 target=template_debug
.venv/bin/scons -j$(nproc) platform=linux   arch=x86_64 target=template_release
```

Android ARM64（NDK 交叉编译，路径全部来自环境变量，脚本内不硬编码本机路径）：

```bash
# ANDROID_HOME 指向 Android SDK 根目录（内含 ndk/<版本>）；也可改用 ANDROID_NDK_ROOT。
# ndk_version 用 `ls "$ANDROID_HOME/ndk"` 查看已安装版本，必须显式传入。
ANDROID_HOME="$HOME/Android/Sdk" .venv/bin/scons -j$(nproc) \
    platform=android arch=arm64 target=template_debug ndk_version=<ANDROID_NDK_VERSION>
ANDROID_HOME="$HOME/Android/Sdk" .venv/bin/scons -j$(nproc) \
    platform=android arch=arm64 target=template_release ndk_version=<ANDROID_NDK_VERSION>
```

产物：`bin/libgigant.linux.{template_debug,template_release}.x86_64.so`、
`bin/libgigant.android.{template_debug,template_release}.arm64.so`。

## 验证（headless，禁止"看起来正确"）

```bash
# 1) 导入：首次构建后必须执行一次，引擎才会写出 .godot/extension_list.cfg
godot --headless --path . --import

# 2) GDExtension 加载 / 注册 / SceneTree 数据交互冒烟（退出码 0=PASS, 1=FAIL）
godot --headless --path . --script res://tests/smoke/gigant_smoke_test.gd

# 3) 全部 9 项冒烟（5 项阶段 1 + profile/terrain/stream/city；逐项退出码判定）
for t in gigant_coords_test gigant_noise_test gigant_origin_test gigant_input_test \
         gigant_profile_test gigant_terrain_test gigant_stream_test gigant_city_test; do
    godot --headless --path . --script res://tests/smoke/$t.gd || echo "FAIL: $t"
done

# 4) 主场景启动冒烟（C++ 节点在真实 SceneTree 中运行）
godot --headless --path . --quit-after 10

# 5) 脚本语法检查
godot --headless --path . --check-only --script res://scripts/main/main.gd
godot --headless --path . --check-only --script res://tests/smoke/gigant_smoke_test.gd
```

导出（`builds/` 已在 gitignore 内，目录需先存在）：

```bash
mkdir -p builds/linux builds/android
godot --headless --path . --export-debug "Linux"   builds/linux/gigant.x86_64
ANDROID_HOME="$HOME/Android/Sdk" godot --headless --path . --export-debug "Android" builds/android/gigant.apk
```

## Android 环境要求

| 项目 | 说明 |
| :-- | :-- |
| NDK | 需通过 `ANDROID_HOME/ndk/<版本>` 或 `ANDROID_NDK_ROOT` 提供；`ndk_version` 必须与已安装版本一致 |
| SDK | `build-tools`（apksigner / zipalign）与 `platforms`（目标 SDK） |
| JDK | `apksigner` 需要 Java（JDK 17+） |
| 导出模板 | `~/.local/share/godot/export_templates/<引擎版本>/` 需含 `android_debug.apk` 与 **`android_release.apk`** |

ADR-04 落地方式：屏幕方向仅在 `project.godot`（`display/window/handheld/orientation=0`，Landscape）与
`export_presets.cfg` 中锁定，**不编写任何 Vulkan Pre-rotation 底层适配代码**。
