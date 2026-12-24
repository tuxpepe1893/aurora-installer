#!/bin/sh
# SPDX-License-Identifier: MIT
# Single-command paired-1TR USB launcher for J715 (M4 MacBook Air)
# experimental whole-disk preflight and macOS removal.
#
# Usage in macOS paired 1TR Recovery Terminal:
#   sh /Volumes/AURORA1TR/go [--preflight | --gui | --volume <NAME> | --no-reboot]
#   (or: sh /Volumes/AURORA1TR/2-RUN-IN-1TR.sh ...)
#
# Strict POSIX sh & macOS Bash 3.2-safe; uses shell builtins for path/string
# work and checks Recovery tools dynamically before calling them.

set -u
export LC_ALL=C
PATH="${PATH:+${PATH}:}/usr/bin:/bin:/usr/sbin:/sbin"

# Resolve our own directory using shell builtins only (no dirname/readlink).
resolve_usb_dir() {
    _rud_self="$1"
    case "$_rud_self" in
        /*) ;;
        */*) _rud_self="${PWD}/${_rud_self}" ;;
        *) _rud_self="${PWD}/${_rud_self}" ;;
    esac
    case "$_rud_self" in
        */*) USB_DIR="${_rud_self%/*}" ;;
        *) USB_DIR="$PWD" ;;
    esac
    [ -n "$USB_DIR" ] || USB_DIR="/"
    if [ -d "$USB_DIR" ]; then
        USB_DIR="$(cd "$USB_DIR" && pwd)"
    fi
}

USB_DIR=""
resolve_usb_dir "$0"

TMP_ROOT="${TMPDIR:-/tmp}"
TMP_ROOT="${TMP_ROOT%/}"
[ -n "$TMP_ROOT" ] || TMP_ROOT="/tmp"

MODE="interactive"
MODE_SET=0
EXPLICIT_VOL=""
NO_REBOOT=0
VOLUMES_ROOT="${AURORA_USB_TEST_VOLUMES:-/Volumes}"
LOGS_DIR="${USB_DIR}/logs"
PREFLIGHT_SCRIPT="${USB_DIR}/j715-1tr-preflight.sh"
APP_SRC="${USB_DIR}/Aurora Installer.app"
STAGED_APP=""
STAGED_BY_US=0
RC_TMPFILE="${TMP_ROOT}/aurora-go-rc.$$"
PF_TMP_LOG=""
AURA_BACKUP=""
AURA_BACKUP_OK=0
AURA_EXISTED_ORIG=0
AURA_ORIG_PATH=""
CLEANED_UP=0
MOCK_MODE=0
[ -n "${AURORA_USB_TEST_VOLUMES:-}" ] && MOCK_MODE=1

usage() {
    echo "usage: sh /Volumes/AURORA1TR/go [options]"
    echo
    echo "  --preflight         Run read-only 1TR preflight diagnostics only"
    echo "  --gui               Stage and launch Aurora-WholeDisk-Eval.app GUI"
    echo "  --volume NAME       Override internal Aurora stub volume name/path"
    echo "  --no-reboot         Skip the post-removal reboot prompt into Fedora"
    echo "  -h, --help          Show this help"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --preflight)
            if [ "$MODE_SET" -eq 1 ] && [ "$MODE" != "preflight" ]; then
                echo "ERROR: --preflight and --gui are mutually exclusive." >&2
                usage >&2
                exit 2
            fi
            MODE="preflight"
            MODE_SET=1
            ;;
        --gui)
            if [ "$MODE_SET" -eq 1 ] && [ "$MODE" != "gui" ]; then
                echo "ERROR: --preflight and --gui are mutually exclusive." >&2
                usage >&2
                exit 2
            fi
            MODE="gui"
            MODE_SET=1
            ;;
        --no-reboot) NO_REBOOT=1 ;;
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

# Read file contents via shell builtin only (no cat/grep).
file_contains() {
    _fc_file="$1"
    _fc_needle="$2"
    _fc_line=""
    [ -r "$_fc_file" ] || return 1
    while IFS= read -r _fc_line || [ -n "$_fc_line" ]; do
        case "$_fc_line" in
            *"$_fc_needle"*) return 0 ;;
        esac
    done < "$_fc_file"
    return 1
}

# shellcheck disable=SC2329  # invoked via trap
cleanup() {
    [ "$CLEANED_UP" -eq 0 ] || return 0
    CLEANED_UP=1
    rm -f "$RC_TMPFILE" 2>/dev/null || true
    if [ -n "$PF_TMP_LOG" ]; then
        rm -f "$PF_TMP_LOG" 2>/dev/null || true
    fi
    # If GUI launch invoked RecoveryActions.installCommand(), it overwrote
    # <stub>/aura to point at Aurora-WholeDisk-Eval.app. Restore the original
    # aura wrapper before deleting the temporary staged app; NEVER delete an
    # originally-present <stub>/aura if backup/restore failed.
    if [ "$AURA_EXISTED_ORIG" -eq 1 ]; then
        if [ "$AURA_BACKUP_OK" -eq 1 ] && [ -n "$AURA_BACKUP" ] && [ -f "$AURA_BACKUP" ]; then
            if [ -n "$AURA_ORIG_PATH" ] && [ -f "$AURA_ORIG_PATH" ] && file_contains "$AURA_ORIG_PATH" "Aurora-WholeDisk-Eval.app"; then
                if cp "$AURA_BACKUP" "$AURA_ORIG_PATH" 2>/dev/null; then
                    chmod 0755 "$AURA_ORIG_PATH" 2>/dev/null || true
                    rm -f "$AURA_BACKUP" 2>/dev/null || true
                else
                    echo "ERROR: failed to restore original $AURA_ORIG_PATH; backup preserved at $AURA_BACKUP" >&2
                fi
            else
                rm -f "$AURA_BACKUP" 2>/dev/null || true
            fi
        fi
    elif [ -n "$AURA_ORIG_PATH" ] && [ -f "$AURA_ORIG_PATH" ]; then
        if file_contains "$AURA_ORIG_PATH" "Aurora-WholeDisk-Eval.app"; then
            rm -f "$AURA_ORIG_PATH" 2>/dev/null || true
        fi
    fi
    if [ "$STAGED_BY_US" -eq 1 ] && [ -n "$STAGED_APP" ] && [ -e "$STAGED_APP" ]; then
        echo
        echo "Cleaning up temporary staged app: $STAGED_APP"
        rm -rf "$STAGED_APP" 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'cleanup; exit 129' HUP
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# Timestamp helper (no dependency on GNU date flags).
ts_now() {
    if command -v date >/dev/null 2>&1; then
        date +%Y%m%d-%H%M%S 2>/dev/null || echo "unknown"
    else
        echo "unknown"
    fi
}

# Run a command, streaming output live and saving to a log without PIPESTATUS.
run_logged() {
    _rl_log="$1"
    shift
    _rl_rc=0
    if [ -d "$LOGS_DIR" ] && [ -w "$LOGS_DIR" ] && command -v tee >/dev/null 2>&1; then
        rm -f "$RC_TMPFILE" 2>/dev/null || true
        _rl_tee_rc=0
        (
            _rl_inner_rc=0
            "$@" 2>&1 || _rl_inner_rc=$?
            printf '%s\n' "$_rl_inner_rc" > "$RC_TMPFILE"
        ) | tee "$_rl_log" || _rl_tee_rc=$?
        if [ "$_rl_tee_rc" -ne 0 ]; then
            echo "WARNING: failed to write log $_rl_log (tee exit $_rl_tee_rc); output shown above only." >&2
        fi
        if [ -r "$RC_TMPFILE" ]; then
            IFS= read -r _rl_rc < "$RC_TMPFILE" || _rl_rc=1
            rm -f "$RC_TMPFILE" 2>/dev/null || true
        else
            _rl_rc=1
        fi
    elif [ -d "$LOGS_DIR" ] && [ -w "$LOGS_DIR" ]; then
        "$@" >"$_rl_log" 2>&1 || _rl_rc=$?
        if [ -r "$_rl_log" ]; then
            while IFS= read -r _rl_line || [ -n "$_rl_line" ]; do
                printf '%s\n' "$_rl_line"
            done < "$_rl_log" 2>/dev/null || true
        else
            echo "WARNING: failed to read log $_rl_log after command." >&2
        fi
    else
        echo "WARNING: USB logs directory ($LOGS_DIR) is not writable; running without saved log." >&2
        "$@" || _rl_rc=$?
    fi
    return "$_rl_rc"
}

# Print a compact summary from the preflight log using shell builtins.
print_preflight_summary() {
    _pps_log="$1"
    _pps_line=""
    [ -r "$_pps_log" ] || { echo "(preflight log not readable: $_pps_log)"; return; }
    echo
    echo "=== Preflight Summary ($_pps_log) ==="
    while IFS= read -r _pps_line || [ -n "$_pps_line" ]; do
        case "$_pps_line" in
            *"PASS"*|*"FAIL"*|*"WARN"*|*"ERROR"*|*"SKIP"*|*"SUMMARY"*|*"VolumeOwner"*|*"PersonalRecovery"*|*"iCloudRecovery"*|*"activation_lock"*|*"fmm-mobileme"*|*"RESULT:"*|*"STATUS:"*)
                echo "  $_pps_line"
                ;;
        esac
    done < "$_pps_log"
    echo "=================================="
}

# Auto-detect the internal Aurora stub System volume.
# NOTE: A finalized Aurora stub volume MUST have SystemVersion.plist present
# (MacOSRemoval requires it), so never exclude volumes based on SystemVersion.plist.
# Instead, exclude our USB drive and full macOS volumes (Finder.app / usr/bin/sw_vers)
# and require Aurora stub configuration/recovery markers.
STUB_VOL=""
is_aurora_stub_vol() {
    _iasv_cand="$1"
    [ -d "$_iasv_cand" ] || return 1
    if [ "$_iasv_cand" = "$USB_DIR" ]; then
        return 1
    fi
    # Reject full macOS System volumes.
    if [ -d "$_iasv_cand/System/Library/CoreServices/Finder.app" ] ||
       [ -e "$_iasv_cand/usr/bin/sw_vers" ]; then
        return 1
    fi
    # Require external install-data layout (what the staged Recovery app loads).
    if [ -f "$_iasv_cand/Aurora/Recovery/InstallData/install-config.json" ] ||
       [ -f "$_iasv_cand/Aurora/Recovery/account-target.json" ]; then
        return 0
    fi
    return 1
}

is_legacy_stub_vol() {
    _ilsv_cand="$1"
    [ -d "$_ilsv_cand" ] || return 1
    [ "$_ilsv_cand" != "$USB_DIR" ] || return 1
    if [ -d "$_ilsv_cand/System/Library/CoreServices/Finder.app" ] ||
       [ -e "$_ilsv_cand/usr/bin/sw_vers" ]; then
        return 1
    fi
    if [ -f "$_ilsv_cand/Aurora Installer.app/Contents/Resources/install-config.json" ] ||
       [ -f "$_ilsv_cand/Omarchy Installer.app/Contents/Resources/install-config.json" ]; then
        return 0
    fi
    return 1
}

detect_stub_volume() {
    _dsv_cand=""
    _dsv_found=""
    _dsv_legacy=""
    _dsv_count=0
    if [ -n "$EXPLICIT_VOL" ]; then
        case "$EXPLICIT_VOL" in
            /*) _dsv_cand="$EXPLICIT_VOL" ;;
            *) _dsv_cand="${VOLUMES_ROOT}/${EXPLICIT_VOL}" ;;
        esac
        if [ ! -d "$_dsv_cand" ]; then
            echo "ERROR: specified volume not found: $_dsv_cand" >&2
            return 1
        fi
        if is_aurora_stub_vol "$_dsv_cand"; then
            STUB_VOL="$_dsv_cand"
            return 0
        fi
        if is_legacy_stub_vol "$_dsv_cand"; then
            echo "ERROR: $_dsv_cand uses a legacy embedded install-config.json layout that this Recovery app cannot load." >&2
            return 1
        fi
        echo "ERROR: $_dsv_cand is not a valid Aurora stub volume (missing Aurora/Recovery/InstallData/install-config.json or account-target.json, or is macOS/USB)." >&2
        return 1
    fi
    for _dsv_cand in "${VOLUMES_ROOT}"/*; do
        [ -d "$_dsv_cand" ] || continue
        if is_aurora_stub_vol "$_dsv_cand"; then
            _dsv_found="$_dsv_cand"
            _dsv_count=$((_dsv_count + 1))
            echo "  detected Aurora stub volume: $_dsv_cand"
        elif is_legacy_stub_vol "$_dsv_cand"; then
            _dsv_legacy="$_dsv_cand"
        fi
    done
    if [ "$_dsv_count" -eq 1 ]; then
        STUB_VOL="$_dsv_found"
        return 0
    elif [ "$_dsv_count" -eq 0 ]; then
        echo "ERROR: could not auto-detect an Aurora stub volume under $VOLUMES_ROOT." >&2
        if [ -n "$_dsv_legacy" ]; then
            echo "       Found legacy embedded-config stub at $_dsv_legacy (unsupported by external-install-data-v1 Recovery app)." >&2
        fi
        echo "       Pass --volume <NAME> after checking: ls -la $VOLUMES_ROOT" >&2
        return 1
    else
        echo "ERROR: multiple Aurora stub volumes detected ($_dsv_count)." >&2
        echo "       Pass --volume <NAME> to select the right one." >&2
        return 1
    fi
}

ask_yes_no() {
    _ayn_prompt="$1"
    _ayn_ans=""
    printf '%s [y/N]: ' "$_ayn_prompt"
    IFS= read -r _ayn_ans || _ayn_ans=""
    case "$_ayn_ans" in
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
if [ -d "$LOGS_DIR" ] && [ -w "$LOGS_DIR" ]; then
    PF_ACTIVE_LOG="$PREFLIGHT_LOG"
else
    PF_TMP_LOG="${TMP_ROOT}/aurora-go-preflight.$$.log"
    PF_ACTIVE_LOG="$PF_TMP_LOG"
    echo "WARNING: USB logs directory ($LOGS_DIR) is not writable; using temporary preflight log $PF_ACTIVE_LOG." >&2
fi
bash "$PREFLIGHT_SCRIPT" --volume "$STUB_VOL" --log "$PF_ACTIVE_LOG" || PREFLIGHT_RC=$?
if [ -r "$PF_ACTIVE_LOG" ]; then
    print_preflight_summary "$PF_ACTIVE_LOG"
fi
echo "Preflight exit code: $PREFLIGHT_RC"

if [ "$MODE" = "preflight" ]; then
    echo
    echo "Preflight-only mode complete. Full log: $PF_ACTIVE_LOG"
    exit "$PREFLIGHT_RC"
fi

# Stop early on hard non-#423 preflight failures (wrong 1TR, missing local
# VolumeOwner for the configured account, or Find My / Activation Lock ON).
# Only a missing FileVault recovery key (#423) may proceed to the interactive
# waiver flow.
if [ "$PREFLIGHT_RC" -ne 0 ]; then
    _hard_fail=0
    if [ ! -r "$PF_ACTIVE_LOG" ]; then
        _hard_fail=1
    else
        if file_contains "$PF_ACTIVE_LOG" "Paired 1TR (bputil -d -v):             FAIL" ||
           file_contains "$PF_ACTIVE_LOG" "Local APFS VolumeOwner:                FAIL" ||
           file_contains "$PF_ACTIVE_LOG" "Find My / Activation Lock off:         FAIL"; then
            _hard_fail=1
        fi
        if ! file_contains "$PF_ACTIVE_LOG" "FileVault PRK / iCloudRecovery:        FAIL"; then
            _hard_fail=1
        fi
    fi
    if [ "$_hard_fail" -eq 1 ]; then
        echo >&2
        echo "ERROR: Preflight failed a mandatory safety gate (Paired 1TR, Local APFS VolumeOwner, or Find My / Activation Lock)." >&2
        echo "       Aborting safely before staging or deleting macOS. Review: $PF_ACTIVE_LOG" >&2
        exit "$PREFLIGHT_RC"
    fi
    echo
    echo "NOTE: All mandatory preflight gates (Paired 1TR, Local VolumeOwner, Find My/Activation Lock) PASSED."
    echo "      Only FileVault PRK/iCloudRecovery is absent (#423); proceeding to dry-run + explicit waiver prompt."
fi

# 4. Stage experimental Aurora Installer.app onto the Aurora stub volume
#    (NEVER overwriting the original Aurora Installer.app!).
echo
echo "[3/4] Staging experimental Recovery app (leaving original untouched)..."
if [ ! -d "$APP_SRC" ] || [ ! -f "$APP_SRC/Contents/MacOS/OmarchyRecovery" ]; then
    echo "ERROR: prebuilt experimental app not found:" >&2
    echo "       $APP_SRC/Contents/MacOS/OmarchyRecovery" >&2
    echo "       Double-click 1-PREPARE-IN-MACOS.command from macOS first." >&2
    exit 1
fi

if [ "$MOCK_MODE" -eq 0 ] && command -v mount >/dev/null 2>&1; then
    # Remount Aurora stub volume rw in Recovery; ignore if already rw.
    /sbin/mount -u -w "$STUB_VOL" 2>/dev/null || mount -u -w "$STUB_VOL" 2>/dev/null || true
fi

STAGED_APP="${STUB_VOL}/Aurora-WholeDisk-Eval.app"
if [ -e "$STAGED_APP" ]; then
    if ! rm -rf "$STAGED_APP" || [ -e "$STAGED_APP" ]; then
        echo "ERROR: existing temporary app could not be removed before staging: $STAGED_APP" >&2
        exit 1
    fi
fi
STAGED_BY_US=1
if ! cp -R "$APP_SRC" "$STAGED_APP"; then
    echo "ERROR: failed to stage $APP_SRC -> $STAGED_APP" >&2
    rm -rf "$STAGED_APP" 2>/dev/null || true
    STAGED_APP=""
    STAGED_BY_US=0
    exit 1
fi
STAGED_BIN="$STAGED_APP/Contents/MacOS/OmarchyRecovery"
chmod 0755 "$STAGED_BIN" 2>/dev/null || true
if [ ! -x "$STAGED_BIN" ]; then
    echo "ERROR: staged Recovery binary is not executable: $STAGED_BIN" >&2
    exit 1
fi
echo "Staged app:      $STAGED_APP"

if [ "$MODE" = "gui" ]; then
    # Back up existing <stub>/aura wrapper BEFORE launching GUI (fail closed if
    # backup fails so we never risk losing the original <stub>/aura).
    AURA_ORIG_PATH="${STUB_VOL}/aura"
    if [ -f "$AURA_ORIG_PATH" ]; then
        AURA_EXISTED_ORIG=1
        AURA_BACKUP="${TMP_ROOT}/aurora-go-orig-aura.$$"
        if ! cp "$AURA_ORIG_PATH" "$AURA_BACKUP" || [ ! -f "$AURA_BACKUP" ]; then
            echo "ERROR: failed to back up original $AURA_ORIG_PATH to $AURA_BACKUP; refusing to launch GUI." >&2
            exit 1
        fi
        AURA_BACKUP_OK=1
    fi
    echo
    echo "[4/4] Launching staged experimental app GUI..."
    echo "      Use Utilities -> Remove macOS... inside the app."
    echo "      Temporary app will be removed when the GUI exits."
    GUI_RC=0
    "$STAGED_BIN" || GUI_RC=$?
    exit "$GUI_RC"
fi

# 5. Run dry-run first (saves full output to USB logs/).
echo
echo "[4/4] Running remove-macos --dry-run..."
EXTRA_ARGS=""
DRYRUN_RC=0
run_logged "$DRYRUN_LOG" \
    "$STAGED_BIN" --aura-command remove-macos --dry-run --accept-recovery-lockout-risk || DRYRUN_RC=$?

if [ "$DRYRUN_RC" -ne 0 ]; then
    if file_contains "$DRYRUN_LOG" "FileVault recovery record" ||
       file_contains "$DRYRUN_LOG" "recovery record" ||
       file_contains "$DRYRUN_LOG" "PersonalRecovery" ||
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
            run_logged "$DRYRUN_LOG" \
                "$STAGED_BIN" --aura-command remove-macos --dry-run \
                --accept-recovery-lockout-risk --accept-missing-recovery-key || DRYRUN_RC=$?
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
EXEC_RC=0
if [ -n "$EXTRA_ARGS" ]; then
    "$STAGED_BIN" --aura-command remove-macos --accept-recovery-lockout-risk "$EXTRA_ARGS" || EXEC_RC=$?
else
    "$STAGED_BIN" --aura-command remove-macos --accept-recovery-lockout-risk || EXEC_RC=$?
fi
echo "remove-macos exited with status: $EXEC_RC"
if [ "$EXEC_RC" -ne 0 ]; then
    exit "$EXEC_RC"
fi

# Clean up staged app and flush USB logs before offering reboot into Fedora.
cleanup
if command -v sync >/dev/null 2>&1; then
    sync 2>/dev/null || true
fi

echo
echo "================================================================"
echo "  STEP 2 COMPLETE — READY FOR STEP 3 (FEDORA AURORA)"
echo "================================================================"
echo "After rebooting into Fedora, run Step 3 from this USB drive:"
echo "  bash /run/media/\$USER/AURORA1TR/3-FINISH-IN-FEDORA.sh"
echo

if [ "$NO_REBOOT" -eq 0 ] && [ -t 0 ]; then
    printf "macOS removed! Press 'r' + Enter to reboot into Fedora now, or press Enter to stay in 1TR Terminal: "
    _rb_ans=""
    IFS= read -r _rb_ans || _rb_ans=""
    case "$_rb_ans" in
        r|R)
            echo "Syncing USB and rebooting into Fedora..."
            if command -v sync >/dev/null 2>&1; then
                sync 2>/dev/null || true
            fi
            if [ "$MOCK_MODE" -eq 1 ] && [ -n "${AURORA_USB_TEST_REBOOT_CMD:-}" ]; then
                exec "$AURORA_USB_TEST_REBOOT_CMD"
            elif [ -x /sbin/reboot ]; then
                exec /sbin/reboot
            elif command -v reboot >/dev/null 2>&1; then
                exec reboot
            else
                echo "NOTE: reboot command not found. Please use Apple menu -> Restart." >&2
            fi
            ;;
        *)
            echo "Staying in 1TR Terminal. Restart into Fedora when ready for Step 3."
            ;;
    esac
fi

exit 0
