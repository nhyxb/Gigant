# Gigant（巨临）

无限单巨人 3D 沙盒。目标平台：Linux PC（Forward+ 渲染器）与 Android ARM64（Mobile 渲染基线），物理统一采用 Jolt Physics。

- 长期工程规范：[AGENTS.md](AGENTS.md)
- 架构决策基线：[巨人架构评审.md](巨人架构评审.md)
- 设计基线：[Godot 4 无限单巨人游戏设计文档（v3.2）](<Godot 4 无限单巨人游戏设计文档（v3.2）.md>)
- 构建管线决策：[docs/adr/ADR-07-gdextension-build-pipeline.md](docs/adr/ADR-07-gdextension-build-pipeline.md)

## 当前进度

阶段 1 第一步（GDExtension 构建管线 + 双端交叉编译 + 最小冒烟节点）与第二步
（大世界坐标 / 格点哈希噪声 / 浮动原点 / 统一输入）已完成；
第三步已按正式排期执行 **PoC-01 / PoC-02 / PoC-03**（决策与红线见
[ADR-12](docs/adr/ADR-12-poc010203-scheduling.md)，Linux 实测数据与真机运行方式见
[tests/pocs/README.md](tests/pocs/README.md)；ADR-05 待 Android 真机数据回填后裁定）。
第四步已完成 **ADR-06 技术刺探**（Terrain3D 兼容性评估，结论与 PoC-04 最小验证范围见
[ADR-06](docs/adr/ADR-06-2.5d-terrain-route.md)：推荐自研 2.5D Clipmap，Terrain3D 存在
浮动原点/无限世界硬阻塞，不引入主工程）。
**未实现任何游戏玩法，未执行 PoC-04**（对齐 AGENTS.md §4 阶段纪律）。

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
├── src/                            # C++ GDExtension 源码（阶段 1 仅冒烟节点）
│   ├── register_types.{h,cpp}      #   模块初始化与入口符号
│   └── gigant_test_node.{h,cpp}    #   最小测试节点：调用、属性、信号、SceneTree 读取
├── scripts/main/main.gd            # 主场景胶水：仅调用 C++ 冒烟节点，无玩法逻辑
├── scenes/main/main.tscn           # 主场景：Main(Node3D) + CppProbe(GigantTestNode)
├── tests/smoke/gigant_smoke_test.gd# headless 冒烟断言（退出码 0/1）
├── tests/pocs/                     # 阶段 1 PoC-01/02/03（入口 UI / 基准 / 可视模式，见 tests/pocs/README.md）
├── docs/adr/                       # 决策记录（ADR-07 起；不改动已冻结的评审文档）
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
