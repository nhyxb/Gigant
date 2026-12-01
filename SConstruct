#!/usr/bin/env python
"""Gigant（巨临）GDExtension 构建入口。

基线（见 AGENTS.md §2 / §3）：
  * 官方 Godot 4.7.x 标准发行版，不维护引擎分支、不启用全局双精度。
  * 核心代码走 C++ GDExtension（godot-cpp + SCons）。
  * 目标平台：Linux x86_64（Forward+ / 开发验证）与 Android ARM64（Mobile / 发布目标）。

构建示例（双端）：
  Linux   : scons platform=linux   arch=x86_64 target=template_debug
  Android : ANDROID_HOME="$HOME/Android/Sdk" \\
            scons platform=android arch=arm64  target=template_debug \\
                  ndk_version=<已安装的 NDK 版本>

Android 交叉编译所需的 SDK/NDK 路径一律从环境变量（ANDROID_HOME / ANDROID_NDK_ROOT）读取，
构建脚本内不硬编码任何本机路径。
"""

import sys

# 与引擎基线对齐的 GDExtension API 版本（godot-cpp/gdextension/extension_api-4-7.json）。
# 引擎升级到新的 4.x 时，只需同步修改此常量与 ADR-07 记录。
GODOT_API_VERSION = "4.7"

# 只允许官方单精度构建（AGENTS.md §2：不启用全局 double 精度）。
PRECISION = "single"

GODOT_CPP_DIR = "thirdparty/godot-cpp"

env = SConscript(
    GODOT_CPP_DIR + "/SConstruct",
    {"api_version": GODOT_API_VERSION, "precision": PRECISION},
)

# 阶段 1 只覆盖两个目标平台，其余平台在此显式拒绝，避免产出未经验证的二进制。
SUPPORTED_TARGETS = {
    ("linux", "x86_64"),
    ("android", "arm64"),
}
target_key = (env["platform"], env["arch"])
if target_key not in SUPPORTED_TARGETS:
    sys.stderr.write(
        "Gigant: unsupported build target '%s/%s'. Supported: %s\n"
        % (env["platform"], env["arch"], sorted(SUPPORTED_TARGETS))
    )
    env.Exit(1)

env.Append(CPPPATH=["src/"])

# 跨平台按位一致保障（ADR-09 §7）：禁止编译器 FMA 收缩差异（GCC 默认 fast、Clang 默认 on），
# 使噪声/坐标换算的 IEEE754 运算在 Linux x86_64 与 Android ARM64 输出完全一致。
env.Append(CCFLAGS=["-ffp-contract=off"])

sources = Glob("src/*.cpp")

# 输出命名遵循 godot-cpp 约定：libgigant.<platform>.<target>.<arch>.so
library = env.SharedLibrary(
    target="bin/libgigant" + env["suffix"] + env["SHLIBSUFFIX"],
    source=sources,
)

env.NoCache(library)
Default(library)
