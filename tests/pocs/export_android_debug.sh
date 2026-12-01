#!/usr/bin/env bash
# Gigant 阶段 1 PoC Android debug APK 导出脚本（ADR-12 §6）。
#
# 用途：导出"入口为 PoC 入口场景"的可安装测试 APK（builds/android/gigant-poc-debug.apk）。
# 约束：project.godot 的主场景与双端基线配置不允许改动（任务硬约束），而 Godot 导出的
# APK 入口场景取自 project.godot 的 run/main_scene，因此本脚本在导出前【临时】把主场景
# 指到 res://tests/pocs/poc_menu.tscn，导出完成（或失败中断）后自动恢复原文件——
# 仓库内 project.godot 最终保持原样（git status 可验证）。
#
# 注意：本机导出模板只有 android_debug.apk（无 android_release.apk），
# 因此只能导出 debug APK；本脚本不伪造 release 模板数据。
#
# 用法：tests/pocs/export_android_debug.sh [输出路径]
#   依赖：godot 4.7.x 在 PATH；ANDROID_HOME（默认 $HOME/Android/Sdk）含 build-tools/JDK；
#   bin/libgigant.android.template_debug.arm64.so 已由 scons 构建。

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PROJECT_GODOT="$REPO_ROOT/project.godot"
BACKUP="$REPO_ROOT/project.godot.poc-backup"
OUTPUT="${1:-$REPO_ROOT/builds/android/gigant-poc-debug.apk}"
POC_MAIN_SCENE='res://tests/pocs/poc_menu.tscn'

cd "$REPO_ROOT"

if [ ! -f "$PROJECT_GODOT" ]; then
    echo "error: project.godot not found: $PROJECT_GODOT" >&2
    exit 1
fi
if [ ! -f "$REPO_ROOT/bin/libgigant.android.template_debug.arm64.so" ]; then
    echo "error: bin/libgigant.android.template_debug.arm64.so missing;" >&2
    echo "       build it first: ANDROID_HOME=\"\$HOME/Android/Sdk\" .venv/bin/scons -j\$(nproc) \\" >&2
    echo "           platform=android arch=arm64 target=template_debug ndk_version=<NDK_VERSION>" >&2
    exit 1
fi

restore() {
    if [ -f "$BACKUP" ]; then
        mv "$BACKUP" "$PROJECT_GODOT"
        echo "[export] project.godot restored (main_scene back to original)"
    fi
}
trap restore EXIT

echo "[export] backing up project.godot and temporarily switching main_scene to $POC_MAIN_SCENE"
cp "$PROJECT_GODOT" "$BACKUP"
sed -i "s|^run/main_scene=\"[^\"]*\"|run/main_scene=\"$POC_MAIN_SCENE\"|" "$PROJECT_GODOT"
grep -n 'run/main_scene' "$PROJECT_GODOT"

mkdir -p "$(dirname "$OUTPUT")"
ANDROID_HOME="${ANDROID_HOME:-$HOME/Android/Sdk}" \
    godot --headless --path . --export-debug "Android" "$OUTPUT"

echo "[export] done: $OUTPUT"
echo "[export] note: debug APK only (android_debug.apk template; no android_release.apk installed)"
