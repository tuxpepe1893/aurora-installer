#!/bin/bash
# SPDX-License-Identifier: MIT
# Single-command paired-1TR USB launcher for J715 (M4 MacBook Air)
# experimental whole-disk preflight and macOS removal.
#
# Usage in macOS paired 1TR Recovery Terminal:
#   sh /Volumes/AURORA1TR/go [--preflight | --gui | --volume <NAME>]
#
# Bash 3.2-safe; uses shell builtins for path/string work and checks Recovery
# tools dynamically before calling them.

set -u
export LC_ALL=C
PATH="${PATH:+${PATH}:}/usr/bin:/bin:/usr/sbin:/sbin"

# Resolve our own directory using shell builtins only (no dirname/readlink).
resolve_usb_dir() {
    local self="$1"
    case "$self" in
        /*) ;;
        */*) self="${PWD}/${self}" ;;
        *) self="${PWD}/${self}" ;;
    esac
    case "$self" in
        */*) USB_DIR="${self%/*}" ;;
        *) USB_DIR="$PWD" ;;
    esac
    [ -n "$USB_DIR" ] || USB_DIR="/"
    if cd "$USB_DIR" 2>/dev/null; then
        USB_DIR="$(pwd)"
        cd - >/dev/null 2>&1 || true
    fi
}

USB_DIR=""
resolve_usb_dir "$0"

MODE="interactive"
EXPLICIT_VOL=""
VOLUMES_ROOT="${AURORA_USB_TEST_VOLUMES:-/Volumes}"
LOGS_DIR="${USB_DIR}/logs"
PREFLIGHT_SCRIPT="${USB_DIR}/j715-1tr-preflight.sh"
APP_SRC="${USB_DIR}/Aurora Installer.app"
STAGED_APP=""
MOCK_MODE=0
[ -n "${AURORA_USB_TEST_VOLUMES:-}" ] && MOCK_MODE=1

usage() {
    echo "usage: sh /Volumes/AURORA1TR/go [options]"
    echo
    echo "  --preflight         Run read-only 1TR preflight diagnostics only"
    echo "  --gui               Stage and launch Aurora-WholeDisk-Eval.app GUI"
    echo "  --volume NAME       Override internal Aurora stub volume name/path"
    echo "  -h, --help          Show this help"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --preflight) MODE="preflight" ;;
        --gui) MODE="gui" ;;
        --volume)
            [ $# -ge 2 ] || { usage >&2; exit 2; }
            EXPLICIT_VOL="$2"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

cleanup() {
    if [ -n "$STAGED_APP" ] && [ -e "$STAGED_APP" ]; then
        echo
        echo "Cleaning up temporary staged app: $STAGED_APP"
        rm -rf "$STAGED_APP" 2>/dev/null || true
    fi
}
trap cleanup EXIT HUP INT TERM

# Timestamp helper (no dependency on GNU date flags).
ts_now() {
    if command -v date >/dev/null 2>&1; then
        date +%Y%m%d-%H%M%S 2>/dev/null || echo "unknown"
    else
        echo "unknown"
    fi
}

# Read file contents via shell builtin only (no cat).
file_contains() {
    local f="$1" needle="$2" line=""
    [ -r "$f" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            *"$needle"*) return 0 ;;
        esac
    done < "$f"
    return 1
}

# Print a compact summary from the preflight log using shell builtins.
print_preflight_summary() {
    local logf="$1" line=""
    [ -r "$logf" ] || { echo "(preflight log not readable: $logf)"; return; }
    echo
    echo "=== Preflight Summary ($logf) ==="
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            *"PASS"*|*"FAIL"*|*"WARN"*|*"ERROR"*|*"SKIP"*|*"SUMMARY"*|*"VolumeOwner"*|*"PersonalRecovery"*|*"iCloudRecovery"*|*"activation_lock"*|*"fmm-mobileme"*|*"RESULT:"*|*"STATUS:"*)
                echo "  $line"
                ;;
        esac
    done < "$logf"
    echo "=================================="
}

# Auto-detect the internal Aurora stub System volume.
STUB_VOL=""
is_aurora_stub_vol() {
    local cand="$1"
    [ -d "$cand" ] || return 1
    # Never pick our own USB drive or a full macOS system volume.
    if [ "$cand" = "$USB_DIR" ]; then
        return 1
    fi
    if [ -e "$cand/System/Library/CoreServices/SystemVersion.plist" ]; then
        return 1
    fi
    if [ -f "$cand/Aurora/Recovery/InstallData/install-config.json" ]; then
        return 0
    fi
    if [ -f "$cand/Aurora Installer.app/Contents/Resources/install-config.json" ] ||
       [ -f "$cand/Omarchy Installer.app/Contents/Resources/install-config.json" ]; then
        return 0
    fi
    return 1
}

detect_stub_volume() {
    local cand="" found="" count=0
    if [ -n "$EXPLICIT_VOL" ]; then
        case "$EXPLICIT_VOL" in
            /*) cand="$EXPLICIT_VOL" ;;
            *) cand="${VOLUMES_ROOT}/${EXPLICIT_VOL}" ;;
        esac
        if [ -d "$cand" ]; then
            STUB_VOL="$cand"
            return 0
        fi
        echo "ERROR: specified volume not found: $cand" >&2
        return 1
    fi
    for cand in "${VOLUMES_ROOT}"/*; do
        [ -d "$cand" ] || continue
        if is_aurora_stub_vol "$cand"; then
            found="$cand"
            count=$((count + 1))
            echo "  detected Aurora stub volume: $cand"
        fi
    done
    if [ "$count" -eq 1 ]; then
        STUB_VOL="$found"
        return 0
    elif [ "$count" -eq 0 ]; then
        echo "ERROR: could not auto-detect an Aurora stub volume under $VOLUMES_ROOT." >&2
        echo "       Pass --volume <NAME> after checking: ls -la $VOLUMES_ROOT" >&2
        return 1
    else
        echo "ERROR: multiple Aurora stub volumes detected ($count)." >&2
        echo "       Pass --volume <NAME> to select the right one." >&2
        return 1
    fi
}

ask_yes_no() {
    local prompt="$1" ans=""
    printf '%s [y/N]: ' "$prompt"
    IFS= read -r ans || ans=""
    case "$ans" in
        y|Y|yes|YES|Yes) return 0 ;;
        *) return 1 ;;
    esac
}

echo "================================================================"
echo "  J715 (M4 MacBook Air) Automated Paired-1TR Whole-Disk Launcher"
echo "================================================================"
echo "USB directory:   $USB_DIR"
echo "Volumes root:    $VOLUMES_ROOT"
echo "Mode:            $MODE"
[ "$MOCK_MODE" -eq 1 ] && echo "Test mode:       MOCK (AURORA_USB_TEST_VOLUMES active)"
echo

# 1. Ensure logs directory exists on USB.
if [ ! -d "$LOGS_DIR" ]; then
    if command -v mkdir >/dev/null 2>&1; then
        mkdir -p "$LOGS_DIR" 2>/dev/null || true
    fi
fi
TS="$(ts_now)"
PREFLIGHT_LOG="${LOGS_DIR}/preflight-${TS}.log"
DRYRUN_LOG="${LOGS_DIR}/dry-run-${TS}.log"

# 2. Auto-detect Aurora stub volume.
echo "[1/4] Detecting internal Aurora stub volume..."
if ! detect_stub_volume; then
    exit 1
fi
echo "Selected volume: $STUB_VOL"
echo

# 3. Run read-only preflight diagnostics automatically.
echo "[2/4] Running read-only 1TR preflight diagnostics..."
PREFLIGHT_RC=0
if [ ! -f "$PREFLIGHT_SCRIPT" ]; then
    echo "ERROR: missing preflight script: $PREFLIGHT_SCRIPT" >&2
    exit 1
fi
if [ -d "$LOGS_DIR" ]; then
    bash "$PREFLIGHT_SCRIPT" --volume "$STUB_VOL" --log "$PREFLIGHT_LOG" || PREFLIGHT_RC=$?
else
    bash "$PREFLIGHT_SCRIPT" --volume "$STUB_VOL" || PREFLIGHT_RC=$?
fi
print_preflight_summary "$PREFLIGHT_LOG"
echo "Preflight exit code: $PREFLIGHT_RC"

if [ "$MODE" = "preflight" ]; then
    echo
    echo "Preflight-only mode complete. Full log: $PREFLIGHT_LOG"
    exit "$PREFLIGHT_RC"
fi

# 4. Stage experimental Aurora Installer.app onto the Aurora stub volume
#    (NEVER overwriting the original Aurora Installer.app!).
echo
echo "[3/4] Staging experimental Recovery app (leaving original untouched)..."
if [ ! -d "$APP_SRC" ] || [ ! -x "$APP_SRC/Contents/MacOS/OmarchyRecovery" ]; then
    echo "ERROR: prebuilt experimental app not found or not executable:" >&2
    echo "       $APP_SRC/Contents/MacOS/OmarchyRecovery" >&2
    echo "       If needed, run 1-BUILD-ON-MACOS.command from macOS first." >&2
    exit 1
fi

if [ "$MOCK_MODE" -eq 0 ] && command -v mount >/dev/null 2>&1; then
    # Remount Aurora stub volume rw in Recovery; ignore if already rw.
    /sbin/mount -u -w "$STUB_VOL" 2>/dev/null || mount -u -w "$STUB_VOL" 2>/dev/null || true
fi

STAGED_APP="${STUB_VOL}/Aurora-WholeDisk-Eval.app"
rm -rf "$STAGED_APP" 2>/dev/null || true
if ! cp -R "$APP_SRC" "$STAGED_APP"; then
    echo "ERROR: failed to stage $APP_SRC -> $STAGED_APP" >&2
    STAGED_APP=""
    exit 1
fi
chmod +x "$STAGED_APP/Contents/MacOS/OmarchyRecovery" 2>/dev/null || true
STAGED_BIN="$STAGED_APP/Contents/MacOS/OmarchyRecovery"
echo "Staged app:      $STAGED_APP"

if [ "$MODE" = "gui" ]; then
    echo
    echo "[4/4] Launching staged experimental app GUI..."
    echo "      Use Utilities -> Remove macOS... inside the app."
    echo "      Temporary app will be removed when the GUI exits."
    "$STAGED_BIN"
    exit $?
fi

# 5. Run dry-run first (saves full output to USB logs/).
echo
echo "[4/4] Running remove-macos --dry-run..."
EXTRA_ARGS=""
DRYRUN_RC=0
if [ -d "$LOGS_DIR" ] && command -v tee >/dev/null 2>&1; then
    "$STAGED_BIN" --aura-command remove-macos --dry-run --accept-recovery-lockout-risk 2>&1 | tee "$DRYRUN_LOG"
    DRYRUN_RC=${PIPESTATUS[0]}
else
    "$STAGED_BIN" --aura-command remove-macos --dry-run --accept-recovery-lockout-risk >"$DRYRUN_LOG" 2>&1
    DRYRUN_RC=$?
    while IFS= read -r _line || [ -n "$_line" ]; do echo "$_line"; done < "$DRYRUN_LOG" 2>/dev/null || true
fi

if [ "$DRYRUN_RC" -ne 0 ]; then
    if file_contains "$DRYRUN_LOG" "PersonalRecovery" ||
       file_contains "$DRYRUN_LOG" "iCloudRecovery" ||
       file_contains "$DRYRUN_LOG" "recovery key" ||
       file_contains "$DRYRUN_LOG" "accept-missing-recovery-key"; then
        echo
        echo "================================================================"
        echo "  WARNING (aurora-installer #423 / DFU Lockout Risk)"
        echo "================================================================"
        echo "The dry run reported a missing Personal/iCloud Recovery Key on"
        echo "the Aurora stub container. Removing macOS without one can lock"
        echo "out paired Recovery Assistant and require a DFU restore from a"
        echo "second Mac."
        echo
        if ask_yes_no "Retry dry-run WITH --accept-missing-recovery-key?"; then
            EXTRA_ARGS="--accept-missing-recovery-key"
            DRYRUN_RC=0
            if [ -d "$LOGS_DIR" ] && command -v tee >/dev/null 2>&1; then
                "$STAGED_BIN" --aura-command remove-macos --dry-run --accept-recovery-lockout-risk --accept-missing-recovery-key 2>&1 | tee "$DRYRUN_LOG"
                DRYRUN_RC=${PIPESTATUS[0]}
            else
                "$STAGED_BIN" --aura-command remove-macos --dry-run --accept-recovery-lockout-risk --accept-missing-recovery-key >"$DRYRUN_LOG" 2>&1
                DRYRUN_RC=$?
                while IFS= read -r _line || [ -n "$_line" ]; do echo "$_line"; done < "$DRYRUN_LOG" 2>/dev/null || true
            fi
        else
            echo "Aborted safely. Nothing was modified. Log: $DRYRUN_LOG"
            exit "$DRYRUN_RC"
        fi
    fi
fi

if [ "$DRYRUN_RC" -ne 0 ]; then
    echo
    echo "ERROR: dry-run failed (exit $DRYRUN_RC). Nothing was deleted." >&2
    echo "       Review: $DRYRUN_LOG" >&2
    exit "$DRYRUN_RC"
fi

echo
echo "Dry-run PASSED cleanly. Review the plan above before continuing."
echo "Preflight log: $PREFLIGHT_LOG"
echo "Dry-run log:   $DRYRUN_LOG"
echo
if ! ask_yes_no "Proceed to remove macOS now?"; then
    echo "Aborted safely by user. Nothing was modified."
    exit 0
fi

echo
echo "Launching remove-macos (Swift will prompt for confirmation phrase + owner password)..."
if [ -n "$EXTRA_ARGS" ]; then
    "$STAGED_BIN" --aura-command remove-macos --accept-recovery-lockout-risk "$EXTRA_ARGS"
else
    "$STAGED_BIN" --aura-command remove-macos --accept-recovery-lockout-risk
fi
EXEC_RC=$?
echo "remove-macos exited with status: $EXEC_RC"
exit "$EXEC_RC"
