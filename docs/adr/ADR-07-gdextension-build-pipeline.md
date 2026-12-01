# ADR-07: GDExtension 构建管线（godot-cpp + SCons，Linux/Android 双目标）

- **状态**：已采纳（Accepted）——阶段 1 第一步落地
- **决策日期**：阶段 1 第一步实施时
- **上游基线**：AGENTS.md §2 / §3；《Godot 4 无限单巨人游戏设计文档（v3.2）》阶段 1
- **范围**：仅构建管线与最小冒烟节点，**不实现任何游戏系统，不执行 PoC-01/02/03/04**

## 背景

阶段 1 要求"在 Linux 搭好 godot-cpp 构建脚本并配置双端平台覆盖（同步跑通 Android NDK ARM64 交叉编译）"。
在动代码前需要先固定依赖来源、API 版本与构建输出约定，避免后续因版本漂移造成 ABI 不匹配。

## 决策

1. **依赖引入方式**：godot-cpp 以 **git submodule** 引入到 `thirdparty/godot-cpp`，固定提交
   `327ba4aadfd28837d46d7524e8e69283b9af0c62`（上游 master，已同步 4.8-rc1 接口集，含 4.3–4.8 多版本 API JSON）。
   - 使用 `git submodule update --init --recursive` 获取，不修改 godot-cpp 源码。
2. **API 对齐**：构建时显式传入 `api_version="4.7"`（`thirdparty/godot-cpp/gdextension/extension_api-4-7.json`），
   与引擎基线 Godot 4.7.x 一致；`.gdextension` 中 `compatibility_minimum = "4.7"`。
3. **精度**：强制 `precision="single"`，与 AGENTS.md §2 一致，**不启用全局 double，不维护引擎分支源码**。
4. **构建系统**：SCons（godot-cpp 官方支持路径），入口为仓库根 `SConstruct`；不引入 CMake 双轨。
   SCons 通过仓库内 `.venv` 提供（PEP 668 环境下不污染系统 Python），`.venv/` 已加入 `.gitignore`。
5. **目标平台白名单**：`SConstruct` 只允许 `linux/x86_64` 与 `android/arm64`，其他平台直接 `scons` 失败，
   防止产出未经验证的二进制。
6. **产物命名与清单**：遵循 godot-cpp 约定 `bin/libgigant.<platform>.<target>.<arch>.so`，
   由根目录 `gigant.gdextension` 引用；入口符号 `gigant_library_init`。
7. **Android 导出（ADR-04 落地方式）**：仅在项目/导出预设层锁定屏幕方向
   （`project.godot` 的 `display/window/handheld/orientation=0` 即 Landscape，`export_presets.cfg` 的 Android 预设
   锁定 arm64 单架构 + `screen/immersive_mode`），**不编写任何 Vulkan Pre-rotation 适配代码**，
   由官方 Android 导出模板在驱动层透明处理。
8. **工具链环境变量**（不硬编码本机路径）：
   - Android SDK：`ANDROID_HOME`（godot-cpp 通过 `ANDROID_HOME/ndk/<ndk_version>` 定位 NDK）；
   - 或直接 `ANDROID_NDK_ROOT`；
   - NDK 版本通过 `ndk_version=<版本>` 传入 SCons（godot-cpp 默认值可能与本机安装版本不同）；
   - 导出模板目录：`~/.local/share/godot/export_templates/<引擎版本>/`（官方导出模板）。

## 后果与边界

- 引擎升级到新的 4.x 时，需要同步推进 godot-cpp 子模块提交与 `SConstruct` 中的 `GODOT_API_VERSION`，
  并重跑双端冒烟验证；该推进属于显式排期工作，不得顺手升级。
- 首次克隆后需执行一次 `godot --headless --import`（或打开一次编辑器），
  由引擎生成 `.godot/extension_list.cfg`，否则运行时不会加载 GDExtension。
- `bin/`、`builds/`、`.venv/` 均为本地产物，不进入版本库。
- 目前 Android 只验证到 **debug APK 导出 + 交叉编译**；release APK 依赖官方 `android_release.apk` 导出模板，
  若缺失需安装完整导出模板包（见 README"Android 环境要求"）。
