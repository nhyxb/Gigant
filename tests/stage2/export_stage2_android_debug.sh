#!/usr/bin/env bash
# Gigant 阶段 2 第三步 Android debug APK 导出脚本（ADR-17 §5）。
#
# 用途：导出入口为阶段 2 巡检场景（res://tests/stage2/stage2_inspect.tscn）的可安装 APK
# （builds/android/gigant-stage2-debug.apk）。
# 约束：仓库内 project.godot 与正式 Main 场景严禁改动，导出前临时切换并在退出时自动恢复。

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PROJECT_GODOT="$REPO_ROOT/project.godot"
BACKUP="$REPO_ROOT/project.godot.stage2-backup"
OUTPUT="${1:-$REPO_ROOT/builds/android/gigant-stage2-debug.apk}"
STAGE2_MAIN_SCENE='res://tests/stage2/stage2_inspect.tscn'

cd "$REPO_ROOT"

if [ ! -f "$PROJECT_GODOT" ]; then
    echo "error: project.godot not found: $PROJECT_GODOT" >&2
    exit 1
fi
if [ ! -f "$REPO_ROOT/bin/libgigant.android.template_debug.arm64.so" ]; then
    echo "error: bin/libgigant.android.template_debug.arm64.so missing;" >&2
    echo "       build it first: ANDROID_HOME=\"\$HOME/Android/Sdk\" .venv/bin/scons -j\$(nproc) \\" >&2
    echo "           platform=android arch=arm64 target=template_debug ndk_version=29.0.14206865" >&2
    exit 1
fi

restore() {
    if [ -f "$BACKUP" ]; then
        mv "$BACKUP" "$PROJECT_GODOT"
        echo "[export-stage2] project.godot restored (main_scene back to original)"
    fi
}
trap restore EXIT

echo "[export-stage2] backing up project.godot and temporarily switching main_scene to $STAGE2_MAIN_SCENE"
cp "$PROJECT_GODOT" "$BACKUP"
sed -i "s|^run/main_scene=\"[^\"]*\"|run/main_scene=\"$STAGE2_MAIN_SCENE\"|" "$PROJECT_GODOT"
grep -n 'run/main_scene' "$PROJECT_GODOT"

mkdir -p "$(dirname "$OUTPUT")"
ANDROID_HOME="${ANDROID_HOME:-$HOME/Android/Sdk}" \
    godot --headless --path . --export-debug "Android" "$OUTPUT"

echo "[export-stage2] done: $OUTPUT"
echo "[export-stage2] note: debug APK only (android_debug.apk template)"
