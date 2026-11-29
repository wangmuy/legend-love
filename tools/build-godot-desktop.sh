#!/usr/bin/env bash
#
# build-godot-desktop.sh — 导出桌面版独立可执行文件（Windows / Linux / macOS）
#
# -----------------------------------------------------------------------
# 要不要编译？——**日常运行不需要**
# -----------------------------------------------------------------------
#
#   Godot 是解释执行的，日常开发/试玩直接跑：
#
#       ./tools/run-godot-desktop.sh              # 有窗口
#       ./tools/run-godot-desktop.sh --headless   # 无窗口
#
#   **只有发布**（给别人玩、不带编辑器、单文件分发）才需要「导出」。
#   导出会把 `game/` 灌进 Godot 的导出模板，产出 exe + pck。
#
# -----------------------------------------------------------------------
# 产物位置
# -----------------------------------------------------------------------
#
#   build/godot-desktop/windows/jygame.exe    ← 双击即可运行（与 .pck 同目录）
#   build/godot-desktop/windows/jygame.pck    ← 游戏数据（74 MB）
#   build/godot-desktop/windows/libluagdextension.windows.template_release.x86_64.dll
#                                             ← Lua 运行时（必须同目录）
#
#   build/godot-desktop/linux/jygame.x86_64 + jygame.pck
#   build/godot-desktop/macos/jygame.zip      ← 内含 .app（通用二进制）
#
#   **分发时整个平台目录一起拷**（exe + pck + dll 三者缺一不可）。
#
# -----------------------------------------------------------------------
# 用法
# -----------------------------------------------------------------------
#
#   ./tools/build-godot-desktop.sh                # 导出当前平台，release
#   ./tools/build-godot-desktop.sh --debug        # debug（带崩溃堆栈，包更大）
#   ./tools/build-godot-desktop.sh --windows      # 只导 Windows
#   ./tools/build-godot-desktop.sh --linux        # 只导 Linux
#   ./tools/build-godot-desktop.sh --macos        # 只导 macOS
#   ./tools/build-godot-desktop.sh --all          # 三个平台都导
#   ./tools/build-godot-desktop.sh --no-import    # 跳过资源导入（复用 .godot 缓存）
#
# -----------------------------------------------------------------------
# 前置条件（脚本会逐条检查，缺了直接报错并说怎么补）
# -----------------------------------------------------------------------
#
#   1. Godot 4.7.x **mono** 版（project.godot 的 features 要求 mono）
#      脚本会找 PATH 里的 godot/godot4，或 E:\Godot\Godot_v*-stable_mono_win64*.exe，
#      也可以用 GODOT=/path/to/godot 指定。
#
#   2. export templates（导出模板）已安装：
#        Windows: %APPDATA%\Godot\export_templates\<版本>\windows_*.exe
#        Linux:   .../linux_*
#        macOS:   .../macos.zip
#      从 https://godotengine.org/download 下的 .tpz，在编辑器
#      「编辑器 → 管理导出模板 → 从文件安装」里装。
#
#   3. `game/engine-godot/addons/lua-gdextension/` 已安装（**203 MB，未入库**）。
#      缺它游戏启动就报 "LuaState not found"。安装方法见 game/engine-godot/addons_install.md。
#
# -----------------------------------------------------------------------
# 与 export_presets.cfg 的关系
# -----------------------------------------------------------------------
#
#   桌面平台的 preset 已经**提交在仓库里**（`Desktop-Windows` / `Desktop-Linux`），
#   编号连续（preset.0=Android、1=Windows、2=Linux），这是 Godot 的硬要求：
#   **preset 编号必须从 0 连续**，跳号（比如 0 和 10）会让 Godot 只认第一段，
#   然后报 "Invalid export preset name: Desktop-Windows" 而实际原因是编号跳了。
#
#   所以本脚本不改 export_presets.cfg，只调用已提交的 preset。
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
GAME_DIR="$ROOT_DIR/game"
OUT_BASE="$ROOT_DIR/build/godot-desktop"

# ---------- 颜色（非 tty 时禁用） ----------
if [ -t 1 ]; then
    C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
    C_BLU=$'\033[34m'; C_BLD=$'\033[1m';  C_RST=$'\033[0m'
else
    C_RED=; C_GRN=; C_YEL=; C_BLU=; C_BLD=; C_RST=
fi

info() { printf '%s[godot-build]%s %s\n' "$C_BLU" "$C_RST" "$*"; }
ok()   { printf '%s[godot-build]%s %s\n' "$C_GRN" "$C_RST" "$*"; }
warn() { printf '%s[godot-build]%s %s\n' "$C_YEL" "$C_RST" "$*" >&2; }
die()  { printf '%s[godot-build] ERROR:%s %s\n' "$C_RED" "$C_RST" "$*" >&2; exit 1; }

# ---------- 参数 ----------
MODE="release"
TARGETS=""
DO_IMPORT=1

while [ $# -gt 0 ]; do
    case "$1" in
        --debug)     MODE="debug"; shift ;;
        --release)   MODE="release"; shift ;;
        --all)       TARGETS="windows linux macos"; shift ;;
        --windows)   TARGETS="${TARGETS-} windows"; shift ;;
        --linux)     TARGETS="${TARGETS-} linux"; shift ;;
        --macos)     TARGETS="${TARGETS-} macos"; shift ;;
        --no-import) DO_IMPORT=0; shift ;;
        -h|--help)
            sed -n '2,75p' "${BASH_SOURCE[0]}" | sed 's/^#\s\?//'
            exit 0
            ;;
        *) die "未知参数 $1（用 --help 看用法）" ;;
    esac
done

# 默认只导当前平台
if [ -z "$(echo "${TARGETS-}" | tr -d ' ')" ]; then
    case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*) TARGETS="windows" ;;
        Darwin)               TARGETS="macos" ;;
        *)                    TARGETS="linux" ;;
    esac
fi
# 去重保序
TARGETS="$(echo "$TARGETS" | tr ' ' '\n' | awk 'NF && !seen[$0]++' | tr '\n' ' ')"

# debug 产物单独放，免得覆盖 release
[ "$MODE" = "debug" ] && OUT_BASE="$ROOT_DIR/build/godot-desktop-debug"

# ---------- 找 Godot ----------
# 导出要读进度输出 → 优先 console 版（Windows 上不带 console 的看不到 stdout）
pick_godot() {
    local cand="${GODOT:-${GODOT_BIN:-}}"
    if [ -n "$cand" ]; then
        if [ -x "$cand" ] || command -v "$cand" >/dev/null 2>&1; then echo "$cand"; return 0; fi
        die "GODOT=$cand 不存在或不可执行"
    fi
    local name
    for name in godot godot4 Godot godot-mono; do
        if command -v "$name" >/dev/null 2>&1; then command -v "$name"; return 0; fi
    done
    local found
    found=$(ls -1 /e/Godot/Godot_v*-stable_mono_win64*_console.exe 2>/dev/null \
            | sort -V | tail -1 || true)
    [ -n "$found" ] && { echo "$found"; return 0; }
    found=$(ls -1 /e/Godot/Godot_v*-stable_mono_win64*.exe 2>/dev/null \
            | grep -v '_console\.exe$' | sort -V | tail -1 || true)
    [ -n "$found" ] && { echo "$found"; return 0; }
    return 1
}

GODOT_EXE="$(pick_godot || true)"
[ -n "$GODOT_EXE" ] || die "找不到 Godot。请把 godot 放进 PATH，或设 GODOT=/path/to/godot"

# ---------- 前置检查 ----------
[ -f "$GAME_DIR/project.godot" ] || die "$GAME_DIR/project.godot 不存在"
[ -f "$GAME_DIR/export_presets.cfg" ] || die "$GAME_DIR/export_presets.cfg 不存在"

# ① lua-gdextension
if [ ! -f "$GAME_DIR/engine-godot/addons/lua-gdextension/luagdextension.gdextension" ]; then
    die "缺少 game/engine-godot/addons/lua-gdextension/（Lua 运行时，203 MB，未入库）
  安装方法见 game/engine-godot/addons_install.md，摘要：
    1. 从 https://github.com/gilzoide/lua-gdextension/releases 下 0.8.2 的 zip
    2. 解压到 game/engine-godot/addons/lua-gdextension/
    3. 目录里应有 luagdextension.gdextension 与 bin/ 下各平台动态库"
fi

# ② export templates
TEMPLATE_DIR=""
for d in "${APPDATA:-}/Godot/export_templates"/* \
         "$HOME/AppData/Roaming/Godot/export_templates"/* \
         "$HOME/.local/share/godot/export_templates"/* \
         "$HOME/Library/Application Support/Godot/export_templates"/*; do
    [ -d "$d" ] && TEMPLATE_DIR="$d"
done
[ -n "$TEMPLATE_DIR" ] || die "找不到 export templates 目录。
  请在 Godot 编辑器里「编辑器 → 管理导出模板 → 从文件安装」一个对应版本的 .tpz"

have_template() {
    case "$1" in
        windows) ls "$TEMPLATE_DIR"/windows_*.exe >/dev/null 2>&1 ;;
        linux)   ls "$TEMPLATE_DIR"/linux_*       >/dev/null 2>&1 ;;
        macos)   ls "$TEMPLATE_DIR"/macos.zip     >/dev/null 2>&1 ;;
    esac
}

for t in $TARGETS; do
    have_template "$t" || die "export templates 里没有 $t 的模板（目录：$TEMPLATE_DIR）
  请安装包含 $t 的模板包，或改用其他平台（--windows / --linux / --macos）"
done

# ③ preset 是否存在（按名字查，避免名字写错时白跑一次导出）
have_preset() {
    grep -q "^name=\"$1\"\$" "$GAME_DIR/export_presets.cfg"
}

preset_for() {
    case "$1" in
        windows) echo "Desktop-Windows" ;;
        linux)   echo "Desktop-Linux" ;;
        macos)   echo "Desktop-macOS" ;;
    esac
}

for t in $TARGETS; do
    p="$(preset_for "$t")"
    have_preset "$p" || die "export_presets.cfg 里没有名为 \"$p\" 的 preset。
  可用的有：$(grep '^name=' "$GAME_DIR/export_presets.cfg" | tr '\n' ' ')"
done

# ---------- 预检汇总 ----------
echo
info "Godot        : $GODOT_EXE"
info "项目         : $GAME_DIR"
info "模式         : $MODE"
info "目标平台     : $TARGETS"
info "模板目录     : $TEMPLATE_DIR"
info "产物根       : $OUT_BASE"
echo

# ---------- 导入资源 ----------
# Godot 依赖 game/.godot（导入缓存）才能加载 png/ttf/wav；删掉它得重建。
if [ "$DO_IMPORT" = "1" ]; then
    info "导入资源（首次约 1–2 分钟，之后走增量很快）..."
    "$GODOT_EXE" --headless --path "$GAME_DIR" --import >/dev/null 2>&1 || \
        warn "导入有警告（继续导出）"
else
    info "跳过资源导入（--no-import）"
fi

[ -d "$GAME_DIR/.godot" ] || die "game/.godot 不存在（导入没成功）。去掉 --no-import 重试。"

# ---------- 逐平台导出 ----------
out_path_for() {
    case "$1" in
        windows) echo "$OUT_BASE/windows/jygame.exe" ;;
        linux)   echo "$OUT_BASE/linux/jygame.x86_64" ;;
        macos)   echo "$OUT_BASE/macos/jygame.zip" ;;
    esac
}

FAILED=""
for t in $TARGETS; do
    PRESET="$(preset_for "$t")"
    OUT="$(out_path_for "$t")"
    mkdir -p "$(dirname "$OUT")"

    if [ "$MODE" = "debug" ]; then FLAG="--export-debug"; else FLAG="--export-release"; fi

    info "导出 $t  （preset=$PRESET）"
    info "     → $OUT"

    # Godot 的导出日志很吵（每个资源一行 savepack），只留错误与最终结论
    if "$GODOT_EXE" --headless --path "$GAME_DIR" "$FLAG" "$PRESET" "$OUT" 2>&1 \
           | grep -E '^(ERROR|WARNING|SCRIPT ERROR)' | grep -v 'EditorSettings not instantiated' \
           | head -20; then
        :
    fi

    if [ -f "$OUT" ]; then
        SIZE=$(du -h "$OUT" | cut -f1)
        ok "  ✔ $t：$OUT（$SIZE）"
        case "$t" in
            windows|linux)
                PCK="${OUT%.*}.pck"
                [ -f "$PCK" ] && ok "    + $(basename "$PCK")（$(du -h "$PCK" | cut -f1)）"
                # lua-gdextension 的动态库（导出时自动拷过来，缺了就跑不起来）
                for lib in "$(dirname "$OUT")"/libluagdextension*; do
                    [ -f "$lib" ] && ok "    + $(basename "$lib")（$(du -h "$lib" | cut -f1)）"
                done
                ;;
            macos)
                info "    macOS 产物是 zip（内含 .app，Intel + Apple Silicon 通用）"
                ;;
        esac
    else
        FAILED="$FAILED $t"
        warn "  ✘ $t 导出失败（看上面的 Godot 错误输出）"
    fi
done

# ---------- 清理运行副产物 ----------
# 从构建目录里**运行过** exe 会留下 perf.txt（PerfLog）等运行时文件，
# 它们不该跟着成品一起分发（玩家机器上会重新生成）。
for t in $TARGETS; do
    d="$(dirname "$(out_path_for "$t")")"
    rm -f "$d/perf.txt" "$d/debug.txt" "$d/error.txt" "$d/settings.ini"           "$d/active_mod.txt" "$d/project.godot" 2>/dev/null || true
done

# ---------- 结论 ----------
echo
if [ -n "$FAILED" ]; then
    die "以下平台失败：$FAILED"
fi

ok "全部完成。产物在：$OUT_BASE"
echo
info "分发说明："
info "  · 拷**整个平台目录**（exe + pck + libluagdextension*.dll 三者缺一不可）"
info "  · Windows 双击 jygame.exe；Linux ./jygame.x86_64；macOS 解压后 open .app"
info "  · 玩家存档在 %APPDATA%\\wangmuy.godot.jygame\\（Linux: ~/.local/share/...）"
