#!/usr/bin/env bash
#
# run-godot-desktop.sh — 用 Godot 直接运行桌面版（**不需要编译**）
#
# Godot 是解释执行的：`godot --path game` 会直接把 `game/` 当项目跑起来，
# 不产生任何可执行文件。这一条就是日常开发/试玩的方式。
#
# 导出独立 exe（给别人玩、不带编辑器）请用 tools/build-godot-desktop.sh。
#
# -----------------------------------------------------------------------
# 用法
# -----------------------------------------------------------------------
#
#   ./tools/run-godot-desktop.sh                  # 正常运行（有窗口）
#   ./tools/run-godot-desktop.sh --headless       # 无窗口（CI / 只跑逻辑）
#   ./tools/run-godot-desktop.sh -- --test        # 跑完整框架测试套件
#   ./tools/run-godot-desktop.sh -- --quit-after 60
#                                                 # 60 帧后自动退出（冒烟测试）
#   ./tools/run-godot-desktop.sh --log            # 把输出同时写到 build/godot-run.log
#
#   第一个 `--` 之后的一切都原样传给 Godot（所以 `-- --test` 的 `--test`
#   是**游戏参数**，从 `OS.get_cmdline_user_args()` 读）。
#
# -----------------------------------------------------------------------
# 环境变量
# -----------------------------------------------------------------------
#
#   GODOT        Godot 可执行文件（优先；可带路径）
#                未设置时依次尝试 PATH 里的 godot / godot4 / Godot，
#                再退到 E:\Godot\ 下版本号最高的 Godot_v*-stable_mono_win64*.exe
#   GODOT_BIN    同 GODOT（兼容写法）
#   GODOT_HEADLESS_CONSOLE
#                设为 1 时，即使有窗口模式也优先挑 `*_console.exe`
#                （Godot 在 Windows 上有两组二进制：带 console 的会在终端里
#                 同步打印 print()，不带的是纯 GUI、终端看不到输出）
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
GAME_DIR="$ROOT_DIR/game"

# ---------- 颜色（非 tty 时禁用） ----------
if [ -t 1 ]; then
    C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
    C_BLU=$'\033[34m'; C_BLD=$'\033[1m';  C_RST=$'\033[0m'
else
    C_RED=; C_GRN=; C_YEL=; C_BLU=; C_BLD=; C_RST=
fi

info() { printf '%s[godot-run]%s %s\n' "$C_BLU" "$C_RST" "$*"; }
warn() { printf '%s[godot-run]%s %s\n' "$C_YEL" "$C_RST" "$*" >&2; }
die()  { printf '%s[godot-run] ERROR:%s %s\n' "$C_RED" "$C_RST" "$*" >&2; exit 1; }

# ---------- 解析自己的参数（`--` 之后原样传给 Godot） ----------
HEADLESS=0
WANT_LOG=0
GODOT_ARGS=()

while [ $# -gt 0 ]; do
    case "$1" in
        --headless) HEADLESS=1; shift ;;
        --log)      WANT_LOG=1; shift ;;
        --)
            shift
            GODOT_ARGS=("$@")
            break
            ;;
        -h|--help)
            sed -n '2,45p' "${BASH_SOURCE[0]}" | sed 's/^#\s\?//'
            exit 0
            ;;
        *)
            # 未识别的参数直接透传（比如 --path 之类的高级用法）
            GODOT_ARGS+=("$1")
            shift
            ;;
    esac
done

# ---------- 找 Godot ----------
# 优先级：GODOT / GODOT_BIN → PATH → E:\Godot 下最高版本
pick_godot() {
    local cand="${GODOT:-${GODOT_BIN:-}}"
    if [ -n "$cand" ]; then
        if [ -x "$cand" ] || command -v "$cand" >/dev/null 2>&1; then
            echo "$cand"
            return 0
        fi
        die "GODOT=$cand 不存在或不可执行"
    fi

    local name
    for name in godot godot4 Godot godot-mono; do
        if command -v "$name" >/dev/null 2>&1; then
            command -v "$name"
            return 0
        fi
    done

    # 本机常见安装位置（版本号排序取最高的）
    local found
    found=$(ls -1 /e/Godot/Godot_v*-stable_mono_win64*.exe 2>/dev/null \
            | grep -v '_console\.exe$' | sort -V | tail -1 || true)
    if [ -n "$found" ]; then
        echo "$found"
        return 0
    fi
    return 1
}

GODOT_EXE="$(pick_godot || true)"
[ -n "$GODOT_EXE" ] || die "找不到 Godot。请把 godot 放进 PATH，或设 GODOT=/path/to/godot"

# Windows 上有两组二进制：`*_console.exe` 会把 print() 同步到终端，
# 不带 console 的是纯 GUI（终端看不到任何输出）。
# 有窗口模式默认用 GUI 版（不会多一个黑框）；headless 必须用 console 版（否则没 stdout）。
if [ "$HEADLESS" = "1" ]; then
    case "$GODOT_EXE" in
        *_console.exe) : ;;
        *.exe)
            local_console="${GODOT_EXE%.exe}_console.exe"
            [ -f "$local_console" ] && GODOT_EXE="$local_console"
            ;;
    esac
else
    if [ "${GODOT_HEADLESS_CONSOLE:-0}" = "1" ]; then
        case "$GODOT_EXE" in
            *_console.exe) : ;;
            *.exe)
                local_console="${GODOT_EXE%.exe}_console.exe"
                [ -f "$local_console" ] && GODOT_EXE="$local_console"
                ;;
        esac
    fi
fi

[ -d "$GAME_DIR" ] || die "找不到 $GAME_DIR"
[ -f "$GAME_DIR/project.godot" ] || die "$GAME_DIR/project.godot 不存在"

# ---------- 首次运行需要导入资源 ----------
# Godot 依赖 `.godot/`（导入缓存）才能加载 png/ttf/wav。
# 没有的话第一帧会报 "Error opening file 'res://pic/title.png'"，所以先跑一次 --import。
if [ ! -d "$GAME_DIR/.godot" ]; then
    info "首次运行，先导入资源（生成 game/.godot/，约 10–60 秒）..."
    "$GODOT_EXE" --headless --path "$GAME_DIR" --import >/dev/null 2>&1 || {
        warn "资源导入失败（继续尝试运行；若报 'Error opening file' 请检查 addons/ 是否已安装）"
    }
fi

# ---------- 组装命令行 ----------
CMD=("$GODOT_EXE" --path "$GAME_DIR")
if [ "$HEADLESS" = "1" ]; then
    CMD+=(--headless)
fi
CMD+=("${GODOT_ARGS[@]+"${GODOT_ARGS[@]}"}")

echo
info "Godot   : $GODOT_EXE"
info "项目    : $GAME_DIR"
info "模式    : $([ "$HEADLESS" = "1" ] && echo headless || echo 窗口)"
if [ ${#GODOT_ARGS[@]} -gt 0 ]; then
    info "参数    : ${GODOT_ARGS[*]}"
fi
info "命令    : ${CMD[*]}"
echo

if [ "$WANT_LOG" = "1" ]; then
    mkdir -p "$ROOT_DIR/build"
    LOG="$ROOT_DIR/build/godot-run.log"
    info "输出同时写入 $LOG"
    echo
    # tee 到日志；pipefail 已在开头设好，Godot 的退出码会原样传递
    "${CMD[@]}" 2>&1 | tee "$LOG"
    exit "${PIPESTATUS[0]}"
else
    exec "${CMD[@]}"
fi
