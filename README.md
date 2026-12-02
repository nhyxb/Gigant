# Gigant（巨临）

无限单巨人 3D 沙盒。目标平台：Linux PC（Forward+ 渲染器）与 Android ARM64（Mobile 渲染基线），物理统一采用 Jolt Physics。

- 长期工程规范：[AGENTS.md](AGENTS.md)
- 架构决策基线：[巨人架构评审.md](巨人架构评审.md)
- 设计基线：[Godot 4 无限单巨人游戏设计文档（v3.2）](<Godot 4 无限单巨人游戏设计文档（v3.2）.md>)
- 构建管线决策：[docs/adr/ADR-07-gdextension-build-pipeline.md](docs/adr/ADR-07-gdextension-build-pipeline.md)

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

**准入阶段 2**。阶段 2 立项必须承接的两项工程输入：

1. **Clipmap 须改为 toroidal 环形增量更新**：PoC-04 真机实测相机跨 64 m 瓦片全量重索引
   24.825 ms（信息项，从不在红线内），正式地形系统只重算暴露的 L 形区域
   （ADR-06 §7 / ADR-14 §6）；
2. **外部非开源美术素材一律走 `.gitignore` 隔离 + 白模回退**：此类素材不入库，仓库内
   保留白模（whitebox）回退资产，保证仓库自克隆即可双端构建运行。

仍未实现任何正式游戏玩法（对齐 AGENTS.md §4 阶段纪律）；阶段 2 功能代码另行立项排期
（先更新决策记录，再动代码）。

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
├── src/                            # C++ GDExtension 源码（冒烟节点 + 阶段 1 基础设施 + PoC 热路径）
│   ├── register_types.{h,cpp}      #   模块初始化与入口符号
│   ├── gigant_test_node.{h,cpp}    #   最小测试节点：调用、属性、信号、SceneTree 读取
│   ├── gigant_grid/noise/origin/input.{h,cpp}   # 阶段 1 基础设施（ADR-08 ~ ADR-11）
│   └── gigant_multimesh/clipmap.{h,cpp}         # PoC-03 / PoC-04 热路径模块（ADR-13 / ADR-14）
├── scripts/main/main.gd            # 主场景胶水：仅调用 C++ 冒烟节点，无玩法逻辑
├── scenes/main/main.tscn           # 主场景：Main(Node3D) + CppProbe(GigantTestNode)
├── tests/smoke/gigant_smoke_test.gd# headless 冒烟断言（退出码 0/1；共 5 项，见 tests/smoke/）
├── tests/pocs/                     # 阶段 1 PoC-01~04（入口 UI / 基准 / 可视模式 + 真机验收数据，见 tests/pocs/README.md）
├── docs/adr/                       # 决策记录（ADR-05 终裁 + ADR-06 ~ ADR-14；不改动已冻结的评审文档）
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

# 3) 主场景启动冒烟（C++ 节点在真实 SceneTree 中运行）
godot --headless --path . --quit-after 10

# 4) 脚本语法检查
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
