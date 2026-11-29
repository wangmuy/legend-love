#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GAME_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
ROOT_DIR="$(cd "$GAME_DIR/.." && pwd)"
OUT_DIR="$ROOT_DIR/build/godot-android"
OUT_APK="$OUT_DIR/jygame-debug.apk"
DO_IMPORT=1

info() { printf '[godot-android] %s\n' "$*"; }
die() { printf '[godot-android] ERROR: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --no-import) DO_IMPORT=0; shift ;;
        -h|--help)
            printf '%s\n' \
                '用法: bash game/engine-godot/tools/build-android.sh [--no-import]' \
                '产物: build/godot-android/jygame-debug.apk' \
                '环境: GODOT=/path/to/godot（默认从 PATH 或 E:\Godot 查找）'
            exit 0
            ;;
        *) die "未知参数 $1（用 --help 看用法）" ;;
    esac
done

pick_godot() {
    local candidate="${GODOT:-${GODOT_BIN:-}}"
    if [ -n "$candidate" ]; then
        command -v "$candidate" >/dev/null 2>&1 || [ -x "$candidate" ] || return 1
        command -v "$candidate" 2>/dev/null || printf '%s\n' "$candidate"
        return 0
    fi
    local name
    for name in godot godot4 Godot godot-mono; do
        command -v "$name" >/dev/null 2>&1 && { command -v "$name"; return 0; }
    done
    local found
    found="$(ls -1 /e/Godot/Godot_v*-stable_mono_win64*_console.exe 2>/dev/null | sort -V | tail -1 || true)"
    [ -n "$found" ] && { printf '%s\n' "$found"; return 0; }
    found="$(ls -1 /e/Godot/Godot_v*-stable_mono_win64*.exe 2>/dev/null | grep -v '_console\.exe$' | sort -V | tail -1 || true)"
    [ -n "$found" ] && printf '%s\n' "$found"
}

GODOT_EXE="$(pick_godot || true)"
[ -n "$GODOT_EXE" ] || die '找不到 Godot；请设置 GODOT=/path/to/godot'
GODOT_VERSION="$("$GODOT_EXE" --version | head -1)"
case "$GODOT_VERSION" in
    4.7.*) ;;
    *) die "需要 Godot 4.7.x，当前为 $GODOT_VERSION" ;;
esac
TEMPLATE_VERSION="${GODOT_VERSION%%.official.*}"

[ -f "$GAME_DIR/project.godot" ] || die "缺少 $GAME_DIR/project.godot"
[ -f "$GAME_DIR/export_presets.cfg" ] || die "缺少 $GAME_DIR/export_presets.cfg"
grep -q '^name="Android"$' "$GAME_DIR/export_presets.cfg" || die 'export_presets.cfg 缺少 Android preset'

EXTENSION_DIR="$GAME_DIR/engine-godot/addons/lua-gdextension"
[ -f "$EXTENSION_DIR/luagdextension.gdextension" ] || die "缺少 $EXTENSION_DIR"
[ -f "$EXTENSION_DIR/build/libluagdextension.android.template_debug.arm64.so" ] \
    || die '缺少 lua-gdextension Android arm64 debug 库'

TEMPLATE_DIR=''
for candidate in \
    "${APPDATA:-}/Godot/export_templates/$TEMPLATE_VERSION" \
    "$HOME/AppData/Roaming/Godot/export_templates/$TEMPLATE_VERSION" \
    "$HOME/.local/share/godot/export_templates/$TEMPLATE_VERSION" \
    "$HOME/Library/Application Support/Godot/export_templates/$TEMPLATE_VERSION"; do
    if [ -f "$candidate/android_debug.apk" ]; then
        TEMPLATE_DIR="$candidate"
        break
    fi
done
[ -n "$TEMPLATE_DIR" ] || die "找不到 $TEMPLATE_VERSION 的 Android debug 导出模板"

mkdir -p "$OUT_DIR"
LOG_FILE="$OUT_DIR/build.log"
trap 'rm -f "$LOG_FILE.tmp"' EXIT

info "Godot: $GODOT_EXE ($GODOT_VERSION)"
info "项目: $GAME_DIR"
info "模板: $TEMPLATE_DIR"
info "产物: $OUT_APK"

if [ "$DO_IMPORT" = "1" ]; then
    info '导入资源...'
    if ! "$GODOT_EXE" --headless --path "$GAME_DIR" --import >"$LOG_FILE.tmp" 2>&1; then
        cat "$LOG_FILE.tmp" >&2
        die '资源导入失败'
    fi
else
    info '跳过资源导入（--no-import）'
fi

info '导出 Android debug APK...'
if ! "$GODOT_EXE" --headless --path "$GAME_DIR" --export-debug Android "$OUT_APK" >"$LOG_FILE" 2>&1; then
    cat "$LOG_FILE" >&2
    die 'Godot 导出失败'
fi
if grep -Eq 'SCRIPT ERROR|Parse Error|Failed to export|Export failed' "$LOG_FILE"; then
    grep -E 'SCRIPT ERROR|Parse Error|Failed to export|Export failed' "$LOG_FILE" >&2
    die 'Godot 报告脚本或导出错误'
fi
[ -s "$OUT_APK" ] || die "导出后未找到 APK: $OUT_APK"
if command -v unzip >/dev/null 2>&1; then
    unzip -tq "$OUT_APK" >/dev/null || die 'APK ZIP 完整性检查失败'
fi

grep -E '^(ERROR|WARNING)' "$LOG_FILE" | head -20 || true
info "完成: $OUT_APK ($(wc -c <"$OUT_APK") bytes)"
[ ! -f "$OUT_APK.idsig" ] || info "签名: $OUT_APK.idsig"
