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
STUB_LOCK_DIR=""
LOCK_HELD=0
RC_TMPFILE="${TMP_ROOT}/aurora-go-rc.$$"
PF_TMP_LOG=""
KEEP_PF_TMP_LOG=0
DRYRUN_TMP_0="${TMP_ROOT}/aurora-go-dryrun-initial.$$.log"
DRYRUN_TMP_1="${TMP_ROOT}/aurora-go-dryrun-waived-1.$$.log"
DRYRUN_TMP_2="${TMP_ROOT}/aurora-go-dryrun-waived-2.$$.log"
KEEP_DRYRUN_0=0
KEEP_DRYRUN_1=0
KEEP_DRYRUN_2=0
RUN_LOG_SAVED_PATH=""
DRYRUN_INIT_SAVED_LOG=""
DRYRUN_SAVED_LOG=""
AURA_BACKUP=""
AURA_BACKUP_OK=0
AURA_EXISTED_ORIG=0
AURA_ORIG_PATH=""
GUI_LAUNCHED=0
PRK_MISSING_BLOCK=0
AL_UNVERIFIED_BLOCK=0
CLEANUP_FAILED=0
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

# Like file_contains, but skips lines inside `--- begin `..`--- end `
# diagnostic blocks so embedded OS logs can never false-match preflight markers.
preflight_outside_blocks_contains() {
    _pob_file="$1"
    _pob_needle="$2"
    _pob_line=""
    _pob_in_block=0
    [ -r "$_pob_file" ] || return 1
    while IFS= read -r _pob_line || [ -n "$_pob_line" ]; do
        case "$_pob_line" in
            "--- begin "*)
                _pob_in_block=1
                continue
                ;;
            "--- end "*)
                _pob_in_block=0
                continue
                ;;
        esac
        [ "$_pob_in_block" -eq 0 ] || continue
        case "$_pob_line" in
            *"$_pob_needle"*) return 0 ;;
        esac
    done < "$_pob_file"
    return 1
}

# Verify the exact final line of a file equals the expected string (POSIX builtins).
file_last_line_equals() {
    _fll_file="$1"
    _fll_want="$2"
    _fll_line=""
    _fll_last=""
    _fll_seen=0
    [ -r "$_fll_file" ] || return 1
    while IFS= read -r _fll_line || [ -n "$_fll_line" ]; do
        _fll_last="$_fll_line"
        _fll_seen=1
    done < "$_fll_file"
    [ "$_fll_seen" -eq 1 ] && [ "$_fll_last" = "$_fll_want" ]
}

# Compare two small files for exact byte equality (binary/NUL-safe).
# Prefers `cmp -s`, then macOS `md5 -q`, then POSIX `cksum`; fails closed if
# no byte-safe comparator is available (never accepts NUL-blind line reads).
files_identical() {
    _fi_a="$1"
    _fi_b="$2"
    [ -r "$_fi_a" ] && [ -r "$_fi_b" ] || return 1
    if command -v cmp >/dev/null 2>&1; then
        cmp -s "$_fi_a" "$_fi_b"
        return $?
    fi
    if command -v md5 >/dev/null 2>&1; then
        _fi_ha="$(md5 -q "$_fi_a" 2>/dev/null || true)"
        _fi_hb="$(md5 -q "$_fi_b" 2>/dev/null || true)"
        [ -n "$_fi_ha" ] && [ "$_fi_ha" = "$_fi_hb" ]
        return $?
    fi
    if command -v cksum >/dev/null 2>&1; then
        _fi_ca="$(cksum < "$_fi_a" 2>/dev/null || true)"
        _fi_cb="$(cksum < "$_fi_b" 2>/dev/null || true)"
        [ -n "$_fi_ca" ] && [ "$_fi_ca" = "$_fi_cb" ]
        return $?
    fi
    return 1
}

# Atomically restore <stub>/aura from its durable sibling backup on $STUB_VOL
# via copy-to-sibling + chmod + atomic mv (never truncating $AURA_ORIG_PATH).
restore_aura_atomically() {
    _ra_src="$1"
    _ra_dst="$2"
    _ra_tmp="${_ra_dst}.restore.$$"
    rm -f "$_ra_tmp" 2>/dev/null || true
    if cp "$_ra_src" "$_ra_tmp" 2>/dev/null &&
       files_identical "$_ra_src" "$_ra_tmp" &&
       chmod 0755 "$_ra_tmp" 2>/dev/null &&
       mv -f "$_ra_tmp" "$_ra_dst" 2>/dev/null &&
       files_identical "$_ra_src" "$_ra_dst"; then
        return 0
    fi
    rm -f "$_ra_tmp" 2>/dev/null || true
    return 1
}

# shellcheck disable=SC2329  # invoked via trap
cleanup() {
    [ "$CLEANED_UP" -eq 0 ] || return 0
    CLEANED_UP=1
    rm -f "$RC_TMPFILE" 2>/dev/null || true
    if [ -n "$PF_TMP_LOG" ] && [ "$KEEP_PF_TMP_LOG" -eq 0 ]; then
        rm -f "$PF_TMP_LOG" 2>/dev/null || true
    fi
    if [ -n "$DRYRUN_TMP_0" ] && [ "$KEEP_DRYRUN_0" -eq 0 ]; then
        rm -f "$DRYRUN_TMP_0" 2>/dev/null || true
    fi
    if [ -n "$DRYRUN_TMP_1" ] && [ "$KEEP_DRYRUN_1" -eq 0 ]; then
        rm -f "$DRYRUN_TMP_1" 2>/dev/null || true
    fi
    if [ -n "$DRYRUN_TMP_2" ] && [ "$KEEP_DRYRUN_2" -eq 0 ]; then
        rm -f "$DRYRUN_TMP_2" 2>/dev/null || true
    fi
    # If GUI launch invoked RecoveryActions.installCommand(), it overwrote
    # <stub>/aura to point at Aurora-WholeDisk-Eval.app. Restore the original
    # aura wrapper before deleting the temporary staged app; fail closed on
    # missing backup, ambiguous/unrecognized wrapper, or failed restoration.
    _keep_staged_for_aura=0
    if [ "$GUI_LAUNCHED" -eq 1 ]; then
        if [ "$AURA_EXISTED_ORIG" -eq 1 ]; then
            if [ "$AURA_BACKUP_OK" -ne 1 ] || [ -z "$AURA_BACKUP" ] || [ ! -f "$AURA_BACKUP" ]; then
                echo "ERROR: backup of original $AURA_ORIG_PATH is missing; preserving $STAGED_APP to avoid leaving $AURA_ORIG_PATH broken." >&2
                _keep_staged_for_aura=1
                CLEANUP_FAILED=1
            elif [ -n "$AURA_ORIG_PATH" ] && [ -f "$AURA_ORIG_PATH" ] && [ -r "$AURA_ORIG_PATH" ]; then
                if file_contains "$AURA_ORIG_PATH" "Aurora-WholeDisk-Eval.app"; then
                    if restore_aura_atomically "$AURA_BACKUP" "$AURA_ORIG_PATH"; then
                        rm -f "$AURA_BACKUP" 2>/dev/null || true
                    else
                        echo "ERROR: failed to restore original $AURA_ORIG_PATH; backup preserved at $AURA_BACKUP and staged app kept at $STAGED_APP" >&2
                        _keep_staged_for_aura=1
                        CLEANUP_FAILED=1
                    fi
                elif files_identical "$AURA_BACKUP" "$AURA_ORIG_PATH"; then
                    rm -f "$AURA_BACKUP" 2>/dev/null || true
                else
                    echo "WARNING: $AURA_ORIG_PATH differs unexpectedly from its original backup; preserving backup at $AURA_BACKUP and staged app at $STAGED_APP." >&2
                    _keep_staged_for_aura=1
                    CLEANUP_FAILED=1
                fi
            else
                echo "WARNING: $AURA_ORIG_PATH is missing or unreadable during cleanup; preserving backup at $AURA_BACKUP" >&2
                if [ -n "$AURA_ORIG_PATH" ] && restore_aura_atomically "$AURA_BACKUP" "$AURA_ORIG_PATH"; then
                    echo "NOTE: Restored missing $AURA_ORIG_PATH from backup (backup also preserved at $AURA_BACKUP)." >&2
                else
                    echo "ERROR: could not restore missing/unreadable $AURA_ORIG_PATH; backup preserved at $AURA_BACKUP" >&2
                    _keep_staged_for_aura=1
                    CLEANUP_FAILED=1
                fi
            fi
        elif [ -n "$AURA_ORIG_PATH" ] && [ -f "$AURA_ORIG_PATH" ]; then
            if file_contains "$AURA_ORIG_PATH" "Aurora-WholeDisk-Eval.app"; then
                if ! rm -f "$AURA_ORIG_PATH" 2>/dev/null || [ -e "$AURA_ORIG_PATH" ]; then
                    echo "ERROR: failed to remove temporary $AURA_ORIG_PATH; keeping $STAGED_APP in place." >&2
                    _keep_staged_for_aura=1
                    CLEANUP_FAILED=1
                fi
            fi
        fi
    elif [ -n "$AURA_BACKUP" ] && [ -f "$AURA_BACKUP" ]; then
        rm -f "$AURA_BACKUP" 2>/dev/null || true
    fi
    if [ "$STAGED_BY_US" -eq 1 ] && [ -n "$STAGED_APP" ] && [ -e "$STAGED_APP" ]; then
        if [ "$_keep_staged_for_aura" -eq 1 ]; then
            echo "WARNING: Keeping $STAGED_APP in place because $AURA_ORIG_PATH could not be restored." >&2
        else
            echo
            echo "Cleaning up temporary staged app: $STAGED_APP"
            if ! rm -rf "$STAGED_APP" 2>/dev/null || [ -e "$STAGED_APP" ]; then
                echo "WARNING: failed to remove temporary staged app: $STAGED_APP" >&2
                CLEANUP_FAILED=1
            fi
        fi
    fi
    if [ "$LOCK_HELD" -eq 1 ] && [ -n "$STUB_LOCK_DIR" ] && [ -d "$STUB_LOCK_DIR" ]; then
        if ! rmdir "$STUB_LOCK_DIR" 2>/dev/null; then
            echo "WARNING: failed to remove staging lock directory: $STUB_LOCK_DIR" >&2
            CLEANUP_FAILED=1
        fi
        LOCK_HELD=0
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

# Run a command, streaming output live, always capturing to a per-invocation
# temp file ($1) for reliable parsing even when USB logs/ is unwritable, and
# mirroring to USB log ($2) when writable. Sets RUN_LOG_SAVED_PATH.
run_logged() {
    _rl_tmp="$1"
    _rl_usb="$2"
    shift 2
    _rl_rc=0
    RUN_LOG_SAVED_PATH=""
    rm -f "$_rl_tmp" 2>/dev/null || true
    if command -v tee >/dev/null 2>&1; then
        rm -f "$RC_TMPFILE" 2>/dev/null || true
        _rl_tee_rc=0
        (
            _rl_inner_rc=0
            "$@" 2>&1 || _rl_inner_rc=$?
            printf '%s\n' "$_rl_inner_rc" > "$RC_TMPFILE"
        ) | tee "$_rl_tmp" || _rl_tee_rc=$?
        if [ "$_rl_tee_rc" -ne 0 ]; then
            echo "WARNING: tee failed writing $_rl_tmp (exit $_rl_tee_rc)." >&2
        fi
        if [ -r "$RC_TMPFILE" ]; then
            IFS= read -r _rl_rc < "$RC_TMPFILE" || _rl_rc=1
            rm -f "$RC_TMPFILE" 2>/dev/null || true
        else
            _rl_rc=1
        fi
    else
        "$@" >"$_rl_tmp" 2>&1 || _rl_rc=$?
        if [ -r "$_rl_tmp" ]; then
            while IFS= read -r _rl_line || [ -n "$_rl_line" ]; do
                printf '%s\n' "$_rl_line"
            done < "$_rl_tmp" 2>/dev/null || true
        else
            echo "WARNING: failed to read temp log $_rl_tmp after command." >&2
        fi
    fi
    if [ -r "$_rl_tmp" ]; then
        RUN_LOG_SAVED_PATH="$_rl_tmp"
        if [ -d "$LOGS_DIR" ] && [ -w "$LOGS_DIR" ]; then
            if cp "$_rl_tmp" "$_rl_usb" 2>/dev/null; then
                RUN_LOG_SAVED_PATH="$_rl_usb"
            else
                echo "WARNING: could not mirror log to USB ($_rl_usb); temp copy retained at $_rl_tmp." >&2
            fi
        else
            echo "WARNING: USB logs directory ($LOGS_DIR) is not writable; captured to temp log $_rl_tmp." >&2
        fi
    fi
    return "$_rl_rc"
}

# Print a compact summary from the preflight log using shell builtins,
# skipping embedded diagnostic/OS log blocks between `--- begin ` and `--- end ` (P3-01).
print_preflight_summary() {
    _pps_log="$1"
    _pps_line=""
    _pps_in_block=0
    [ -r "$_pps_log" ] || { echo "(preflight log not readable: $_pps_log)"; return; }
    echo
    echo "=== Preflight Summary ($_pps_log) ==="
    while IFS= read -r _pps_line || [ -n "$_pps_line" ]; do
        case "$_pps_line" in
            "--- begin "*)
                _pps_in_block=1
                continue
                ;;
            "--- end "*)
                _pps_in_block=0
                continue
                ;;
        esac
        [ "$_pps_in_block" -eq 0 ] || continue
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
    # Require external install-data layout (InstallData/install-config.json)
    # because the staged Recovery app cannot load a stub without it.
    if [ -f "$_iasv_cand/Aurora/Recovery/InstallData/install-config.json" ]; then
        return 0
    fi
    return 1
}

is_account_only_stub_vol() {
    _iaosv_cand="$1"
    [ -d "$_iaosv_cand" ] || return 1
    [ "$_iaosv_cand" != "$USB_DIR" ] || return 1
    if [ -d "$_iaosv_cand/System/Library/CoreServices/Finder.app" ] ||
       [ -e "$_iaosv_cand/usr/bin/sw_vers" ]; then
        return 1
    fi
    if [ ! -f "$_iaosv_cand/Aurora/Recovery/InstallData/install-config.json" ] &&
       [ -f "$_iaosv_cand/Aurora/Recovery/account-target.json" ]; then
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
    _dsv_acct_only=""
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
        if is_account_only_stub_vol "$_dsv_cand"; then
            echo "ERROR: $_dsv_cand has account-target.json but is missing Aurora/Recovery/InstallData/install-config.json; the staged Recovery app cannot load it." >&2
            return 1
        fi
        if is_legacy_stub_vol "$_dsv_cand"; then
            echo "ERROR: $_dsv_cand uses a legacy embedded install-config.json layout that this Recovery app cannot load." >&2
            return 1
        fi
        echo "ERROR: $_dsv_cand is not a valid Aurora stub volume (missing Aurora/Recovery/InstallData/install-config.json, or is macOS/USB)." >&2
        return 1
    fi
    for _dsv_cand in "${VOLUMES_ROOT}"/*; do
        [ -d "$_dsv_cand" ] || continue
        if is_aurora_stub_vol "$_dsv_cand"; then
            _dsv_found="$_dsv_cand"
            _dsv_count=$((_dsv_count + 1))
            echo "  detected Aurora stub volume: $_dsv_cand"
        elif is_account_only_stub_vol "$_dsv_cand"; then
            _dsv_acct_only="$_dsv_cand"
        elif is_legacy_stub_vol "$_dsv_cand"; then
            _dsv_legacy="$_dsv_cand"
        fi
    done
    if [ "$_dsv_count" -eq 1 ]; then
        STUB_VOL="$_dsv_found"
        return 0
    elif [ "$_dsv_count" -eq 0 ]; then
        echo "ERROR: could not auto-detect an Aurora stub volume under $VOLUMES_ROOT." >&2
        if [ -n "$_dsv_acct_only" ]; then
            echo "       Found account-only stub at $_dsv_acct_only (missing Aurora/Recovery/InstallData/install-config.json)." >&2
        fi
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
PREFLIGHT_LOG="${LOGS_DIR}/preflight-${TS}-$$.log"
DRYRUN_LOG_INIT="${LOGS_DIR}/dry-run-initial-${TS}-$$.log"
DRYRUN_LOG_W1="${LOGS_DIR}/dry-run-waived-1-${TS}-$$.log"
DRYRUN_LOG_W2="${LOGS_DIR}/dry-run-waived-2-${TS}-$$.log"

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
PF_TMP_LOG="${TMP_ROOT}/aurora-go-preflight.$$.log"
PF_ACTIVE_LOG="$PF_TMP_LOG"
rm -f "$PF_TMP_LOG" 2>/dev/null || true
: > "$PF_TMP_LOG" 2>/dev/null || true
bash "$PREFLIGHT_SCRIPT" --volume "$STUB_VOL" --log "$PF_TMP_LOG" || PREFLIGHT_RC=$?
PF_LOG_PARTIAL=0
if [ -r "$PF_TMP_LOG" ]; then
    if preflight_outside_blocks_contains "$PF_TMP_LOG" "Diagnostic log saved at (partial" ||
       ! file_last_line_equals "$PF_TMP_LOG" "== PREFLIGHT LOG COMPLETE"; then
        PF_LOG_PARTIAL=1
    fi
    if [ -d "$LOGS_DIR" ] && [ -w "$LOGS_DIR" ] &&
       cp "$PF_TMP_LOG" "$PREFLIGHT_LOG" 2>/dev/null &&
       [ -s "$PREFLIGHT_LOG" ] &&
       files_identical "$PF_TMP_LOG" "$PREFLIGHT_LOG"; then
        PF_ACTIVE_LOG="$PREFLIGHT_LOG"
        sync 2>/dev/null || true
    else
        KEEP_PF_TMP_LOG=1
        echo "WARNING: Could not mirror preflight log to USB ($PREFLIGHT_LOG); retained temporary log at $PF_TMP_LOG." >&2
    fi
    print_preflight_summary "$PF_ACTIVE_LOG"
else
    PF_LOG_PARTIAL=1
    echo "WARNING: Preflight did not produce a readable log at $PF_TMP_LOG." >&2
fi
echo "Preflight exit code: $PREFLIGHT_RC"

if [ "$MODE" = "preflight" ]; then
    echo
    if [ "$PF_LOG_PARTIAL" -eq 0 ] && [ -s "$PF_ACTIVE_LOG" ]; then
        echo "Preflight-only mode complete. Full log: $PF_ACTIVE_LOG"
        exit "$PREFLIGHT_RC"
    else
        echo "ERROR: Preflight log was incomplete/truncated (missing completion trailer): $PF_ACTIVE_LOG" >&2
        if [ "$PREFLIGHT_RC" -ne 0 ]; then
            exit "$PREFLIGHT_RC"
        fi
        exit 1
    fi
fi

# Fail closed before staging or #423 waiver if preflight log capture was partial/truncated (R6-03).
if [ "$PF_LOG_PARTIAL" -ne 0 ]; then
    echo >&2
    echo "ERROR: Preflight log was incomplete/truncated (missing completion trailer; preflight exit $PREFLIGHT_RC)." >&2
    echo "       Aborting safely before staging or deleting macOS. Review: $PF_ACTIVE_LOG" >&2
    if [ "$PREFLIGHT_RC" -ne 0 ]; then
        exit "$PREFLIGHT_RC"
    fi
    exit 1
fi

# Stop early on hard preflight failures (wrong 1TR, missing local VolumeOwner
# for the configured account, Find My / Activation Lock ON or unreadable NVRAM,
# or a truncated/incomplete preflight log). Only exit 10 with all hard gates
# PASS and at least one explicit waivable condition (PRK missing and/or
# /usr/sbin/system_profiler absent in 1TR with clean NVRAM) may proceed to CLI
# waiver prompts.
PRK_MISSING_BLOCK=0
AL_UNVERIFIED_BLOCK=0
if [ "$PREFLIGHT_RC" -ne 0 ]; then
    _waivable_ok=0
    if [ "$PREFLIGHT_RC" -eq 10 ] && [ -r "$PF_ACTIVE_LOG" ] &&
       preflight_outside_blocks_contains "$PF_ACTIVE_LOG" "Paired 1TR (bputil -d -v):             PASS" &&
       preflight_outside_blocks_contains "$PF_ACTIVE_LOG" "Local APFS VolumeOwner:                PASS" &&
       ! preflight_outside_blocks_contains "$PF_ACTIVE_LOG" "Paired 1TR (bputil -d -v):             FAIL" &&
       ! preflight_outside_blocks_contains "$PF_ACTIVE_LOG" "Local APFS VolumeOwner:                FAIL" &&
       ! preflight_outside_blocks_contains "$PF_ACTIVE_LOG" "Find My / Activation Lock off:         FAIL"; then
        _prk_valid=0
        if preflight_outside_blocks_contains "$PF_ACTIVE_LOG" "FileVault PRK / iCloudRecovery:        FAIL" &&
           ! preflight_outside_blocks_contains "$PF_ACTIVE_LOG" "FileVault PRK / iCloudRecovery:        PASS"; then
            PRK_MISSING_BLOCK=1
            _prk_valid=1
        elif preflight_outside_blocks_contains "$PF_ACTIVE_LOG" "FileVault PRK / iCloudRecovery:        PASS" &&
             ! preflight_outside_blocks_contains "$PF_ACTIVE_LOG" "FileVault PRK / iCloudRecovery:        FAIL"; then
            PRK_MISSING_BLOCK=0
            _prk_valid=1
        fi
        _fmm_valid=0
        if preflight_outside_blocks_contains "$PF_ACTIVE_LOG" "Find My / Activation Lock off:         WARN (NVRAM clean; system_profiler absent in 1TR)" &&
           ! preflight_outside_blocks_contains "$PF_ACTIVE_LOG" "Find My / Activation Lock off:         PASS"; then
            AL_UNVERIFIED_BLOCK=1
            _fmm_valid=1
        elif preflight_outside_blocks_contains "$PF_ACTIVE_LOG" "Find My / Activation Lock off:         PASS" &&
             ! preflight_outside_blocks_contains "$PF_ACTIVE_LOG" "Find My / Activation Lock off:         WARN"; then
            AL_UNVERIFIED_BLOCK=0
            _fmm_valid=1
        fi
        if [ "$_prk_valid" -eq 1 ] && [ "$_fmm_valid" -eq 1 ] &&
           { [ "$PRK_MISSING_BLOCK" -eq 1 ] || [ "$AL_UNVERIFIED_BLOCK" -eq 1 ]; }; then
            _waivable_ok=1
        fi
    fi
    if [ "$_waivable_ok" -ne 1 ]; then
        echo >&2
        echo "ERROR: Preflight failed a mandatory safety gate (or preflight summary was incomplete/truncated; exit $PREFLIGHT_RC)." >&2
        echo "       Aborting safely before staging or deleting macOS. Review: $PF_ACTIVE_LOG" >&2
        exit "$PREFLIGHT_RC"
    fi
    if [ "$MODE" = "gui" ]; then
        echo >&2
        if [ "$PRK_MISSING_BLOCK" -eq 1 ] && [ "$AL_UNVERIFIED_BLOCK" -eq 1 ]; then
            echo "ERROR: Mandatory preflight gates PASSED, but FileVault PRK/iCloudRecovery is absent (#423) AND /usr/sbin/system_profiler is absent in 1TR." >&2
        elif [ "$PRK_MISSING_BLOCK" -eq 1 ]; then
            echo "ERROR: All mandatory preflight gates PASSED, but FileVault PRK/iCloudRecovery is absent (#423)." >&2
        else
            echo "ERROR: Mandatory preflight gates PASSED, but /usr/sbin/system_profiler is absent in 1TR (NVRAM clean)." >&2
        fi
        echo "       GUI mode (--gui) cannot waive missing recovery key or unverified Activation Lock checks." >&2
        echo "       To review warnings and opt in explicitly via CLI, run:" >&2
        echo "         sh /Volumes/AURORA1TR/go" >&2
        echo "         (or: sh /Volumes/AURORA1TR/2-RUN-IN-1TR.sh)" >&2
        echo "       Preflight log: $PF_ACTIVE_LOG" >&2
        exit "$PREFLIGHT_RC"
    fi
    echo
    if [ "$PRK_MISSING_BLOCK" -eq 1 ] && [ "$AL_UNVERIFIED_BLOCK" -eq 1 ]; then
        echo "NOTE: Mandatory preflight gates (Paired 1TR, Local VolumeOwner, NVRAM Find My check) PASSED."
        echo "      Two waivable 1TR conditions apply: FileVault PRK/iCloudRecovery absent (#423)"
        echo "      AND /usr/sbin/system_profiler absent in 1TR. Proceeding to dry-run + explicit CLI waiver prompts."
    elif [ "$PRK_MISSING_BLOCK" -eq 1 ]; then
        echo "NOTE: All mandatory preflight gates (Paired 1TR, Local VolumeOwner, Find My/Activation Lock) PASSED."
        echo "      Only FileVault PRK/iCloudRecovery is absent (#423); proceeding to dry-run + explicit waiver prompt."
    else
        echo "NOTE: Mandatory preflight gates (Paired 1TR, Local VolumeOwner, NVRAM Find My check) PASSED."
        echo "      /usr/sbin/system_profiler is absent in 1TR; proceeding to dry-run + explicit Activation Lock waiver prompt."
    fi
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

# Acquire an atomic per-stub staging lock so concurrent launcher invocations
# cannot overwrite or delete each other's staged Aurora-WholeDisk-Eval.app.
STUB_LOCK_DIR="${STUB_VOL}/.aurora-whole-disk-eval.lock"
_lock_err=""
if ! _lock_err="$(mkdir "$STUB_LOCK_DIR" 2>&1)"; then
    if [ -d "$STUB_LOCK_DIR" ]; then
        echo "ERROR: another launcher instance holds staging lock $STUB_LOCK_DIR." >&2
        echo "       Wait for it to finish (or remove the stale lock directory if no other launcher is running)." >&2
    else
        echo "ERROR: could not create staging lock $STUB_LOCK_DIR (${_lock_err:-check read-only volume, permissions, or free space})." >&2
    fi
    exit 1
fi
LOCK_HELD=1

# Never overwrite or delete a previously preserved Aurora-WholeDisk-Eval.app if
# <stub>/aura still references it from an interrupted/failed GUI cleanup (R3-20).
if [ -f "${STUB_VOL}/aura" ] && file_contains "${STUB_VOL}/aura" "Aurora-WholeDisk-Eval.app"; then
    echo "ERROR: ${STUB_VOL}/aura still references Aurora-WholeDisk-Eval.app from an earlier incomplete GUI cleanup." >&2
    echo "       Restore original ${STUB_VOL}/aura first before staging again; existing app left untouched." >&2
    exit 1
fi

STAGED_APP="${STUB_VOL}/Aurora-WholeDisk-Eval.app"
if [ -e "$STAGED_APP" ]; then
    if ! rm -rf "$STAGED_APP" || [ -e "$STAGED_APP" ]; then
        echo "ERROR: existing temporary app could not be removed before staging: $STAGED_APP" >&2
        exit 1
    fi
fi
STAGED_BY_US=1
_cp_stage_ok=0
if COPYFILE_DISABLE=1 cp -X -R "$APP_SRC" "$STAGED_APP" 2>/dev/null; then
    _cp_stage_ok=1
else
    rm -rf "$STAGED_APP" 2>/dev/null || true
    if [ ! -e "$STAGED_APP" ] && COPYFILE_DISABLE=1 cp -R "$APP_SRC" "$STAGED_APP"; then
        _cp_stage_ok=1
    fi
fi
if [ "$_cp_stage_ok" -ne 1 ]; then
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
    # Back up existing <stub>/aura wrapper as a uniquely reserved durable sibling
    # on $STUB_VOL BEFORE launching GUI (never colliding on PID reuse — R5-18;
    # defense in depth alongside AURORA_SKIP_INSTALL_COMMAND=1).
    AURA_ORIG_PATH="${STUB_VOL}/aura"
    if [ -f "$AURA_ORIG_PATH" ]; then
        AURA_EXISTED_ORIG=1
        if command -v mktemp >/dev/null 2>&1; then
            AURA_BACKUP="$(mktemp "${STUB_VOL}/.aurora-go-orig-aura.XXXXXX" 2>/dev/null || true)"
        else
            _ab_n=0
            AURA_BACKUP=""
            while [ "$_ab_n" -lt 100 ]; do
                _ab_cand="${STUB_VOL}/.aurora-go-orig-aura.$$.${_ab_n}"
                if (set -C; : > "$_ab_cand") 2>/dev/null; then
                    AURA_BACKUP="$_ab_cand"
                    break
                fi
                _ab_n=$((_ab_n + 1))
            done
        fi
        if [ -z "$AURA_BACKUP" ] || ! cp "$AURA_ORIG_PATH" "$AURA_BACKUP" || ! files_identical "$AURA_ORIG_PATH" "$AURA_BACKUP"; then
            [ -n "$AURA_BACKUP" ] && rm -f "$AURA_BACKUP" 2>/dev/null || true
            AURA_BACKUP=""
            echo "ERROR: failed to back up original $AURA_ORIG_PATH; refusing to launch GUI." >&2
            exit 1
        fi
        AURA_BACKUP_OK=1
    fi
    echo
    echo "[4/4] Launching staged experimental app GUI..."
    echo "      Use Utilities -> Remove macOS... inside the app."
    echo "      Temporary app will be removed when the GUI exits (unless <stub>/aura restore fails)."
    GUI_RC=0
    GUI_LAUNCHED=1
    AURORA_SKIP_INSTALL_COMMAND=1 "$STAGED_BIN" || GUI_RC=$?
    cleanup
    if [ "$GUI_RC" -eq 0 ] && [ "$CLEANUP_FAILED" -ne 0 ]; then
        exit 1
    fi
    exit "$GUI_RC"
fi

# 5. Run dry-run first (always captures each attempt to a distinct per-attempt
#    temp log and mirrors to a distinct USB log file so retries never overwrite
#    initial dry-run evidence — P3-02). Waiver flags are passed as distinct
#    POSIX argv tokens via `set --` (P2-05).
echo
echo "[4/4] Running remove-macos --dry-run..."
WAIVE_MISSING_PRK=0
WAIVE_UNVERIFIED_AL=0
DRYRUN_RC=0
_dr_attempt=0
_cur_dr_tmp="$DRYRUN_TMP_0"
_cur_dr_usb="$DRYRUN_LOG_INIT"

mark_keep_dryrun_tmp() {
    case "$1" in
        "$DRYRUN_TMP_0") KEEP_DRYRUN_0=1 ;;
        "$DRYRUN_TMP_1") KEEP_DRYRUN_1=1 ;;
        "$DRYRUN_TMP_2") KEEP_DRYRUN_2=1 ;;
    esac
}

run_dryrun_attempt() {
    _rda_tmp="$1"
    _rda_usb="$2"
    DRYRUN_RC=0
    set -- "$STAGED_BIN" --aura-command remove-macos --dry-run --accept-recovery-lockout-risk
    [ "$WAIVE_MISSING_PRK" -eq 1 ] && set -- "$@" --accept-missing-recovery-key
    [ "$WAIVE_UNVERIFIED_AL" -eq 1 ] && set -- "$@" --accept-unverified-activation-lock
    run_logged "$_rda_tmp" "$_rda_usb" "$@" || DRYRUN_RC=$?
    DRYRUN_SAVED_LOG="$RUN_LOG_SAVED_PATH"
    if [ -n "$DRYRUN_SAVED_LOG" ] && [ "$DRYRUN_SAVED_LOG" = "$_rda_tmp" ]; then
        mark_keep_dryrun_tmp "$_rda_tmp"
    fi
}

run_dryrun_attempt "$_cur_dr_tmp" "$_cur_dr_usb"
DRYRUN_INIT_SAVED_LOG="$DRYRUN_SAVED_LOG"

while [ "$DRYRUN_RC" -ne 0 ] && [ "$_dr_attempt" -lt 2 ]; do
    if [ "$WAIVE_MISSING_PRK" -eq 0 ] && [ -r "$_cur_dr_tmp" ] && {
       file_contains "$_cur_dr_tmp" "FileVault recovery record" ||
       file_contains "$_cur_dr_tmp" "recovery record" ||
       file_contains "$_cur_dr_tmp" "PersonalRecovery" ||
       file_contains "$_cur_dr_tmp" "iCloudRecovery" ||
       file_contains "$_cur_dr_tmp" "recovery key" ||
       file_contains "$_cur_dr_tmp" "accept-missing-recovery-key"; }; then
        if [ "$PRK_MISSING_BLOCK" -ne 1 ]; then
            echo >&2
            echo "ERROR: Dry-run reported a missing FileVault recovery record, but preflight did NOT report a waivable PRK-missing status (exit $PREFLIGHT_RC)." >&2
            echo "       Refusing waiver retry on conflicting diagnostics; inspect preflight ($PF_ACTIVE_LOG) and dry-run (${DRYRUN_SAVED_LOG:-<unavailable>})." >&2
            exit "$DRYRUN_RC"
        fi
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
            WAIVE_MISSING_PRK=1
        else
            echo "Aborted safely. This dry run made no changes. Log: ${DRYRUN_SAVED_LOG:-<unavailable>}"
            exit "$DRYRUN_RC"
        fi
    elif [ "$WAIVE_UNVERIFIED_AL" -eq 0 ] && [ -r "$_cur_dr_tmp" ] && {
         file_contains "$_cur_dr_tmp" "accept-unverified-activation-lock" ||
         file_contains "$_cur_dr_tmp" "system_profiler is absent"; }; then
        if [ "$AL_UNVERIFIED_BLOCK" -ne 1 ]; then
            echo >&2
            echo "ERROR: Dry-run reported absent /usr/sbin/system_profiler, but preflight did NOT confirm clean NVRAM + absent system_profiler (exit $PREFLIGHT_RC)." >&2
            echo "       Refusing waiver retry on conflicting diagnostics; inspect preflight ($PF_ACTIVE_LOG) and dry-run (${DRYRUN_SAVED_LOG:-<unavailable>})." >&2
            exit "$DRYRUN_RC"
        fi
        echo
        echo "================================================================"
        echo "  WARNING (Activation Lock Not Hardware-Verified in 1TR)"
        echo "================================================================"
        echo "/usr/sbin/system_profiler is absent in this 1TR Recovery image."
        echo "NVRAM confirmed fmm-mobileme-token-FMM is absent, but Apple"
        echo "silicon Activation Lock cannot always be detected from NVRAM alone."
        echo "Only proceed if you already confirmed Find My Mac / Activation"
        echo "Lock is OFF in macOS (System Settings -> iCloud -> Find My Mac)"
        echo "or at icloud.com/find."
        echo
        if ask_yes_no "Confirm Activation Lock is OFF and retry dry-run WITH --accept-unverified-activation-lock?"; then
            WAIVE_UNVERIFIED_AL=1
        else
            echo "Aborted safely. This dry run made no changes. Log: ${DRYRUN_SAVED_LOG:-<unavailable>}"
            exit "$DRYRUN_RC"
        fi
    else
        break
    fi

    _dr_attempt=$((_dr_attempt + 1))
    if [ "$_dr_attempt" -eq 1 ]; then
        _cur_dr_tmp="$DRYRUN_TMP_1"
        _cur_dr_usb="$DRYRUN_LOG_W1"
    else
        _cur_dr_tmp="$DRYRUN_TMP_2"
        _cur_dr_usb="$DRYRUN_LOG_W2"
    fi
    run_dryrun_attempt "$_cur_dr_tmp" "$_cur_dr_usb"
done

if [ "$DRYRUN_RC" -ne 0 ]; then
    echo >&2
    echo "ERROR: dry-run failed (exit $DRYRUN_RC). This dry run made no changes; follow any recovery instructions above." >&2
    echo "       Review: ${DRYRUN_SAVED_LOG:-<unavailable>}" >&2
    exit "$DRYRUN_RC"
fi

echo
echo "Dry-run PASSED cleanly. Review the plan above before continuing."
echo "Preflight log: $PF_ACTIVE_LOG"
echo "Dry-run log:   ${DRYRUN_SAVED_LOG:-<unavailable>}"
if [ -n "$DRYRUN_INIT_SAVED_LOG" ] && [ "$DRYRUN_INIT_SAVED_LOG" != "$DRYRUN_SAVED_LOG" ]; then
    echo "Initial dry-run log: $DRYRUN_INIT_SAVED_LOG"
fi
echo "Note: live remove-macos runs directly on this terminal (not captured to USB logs/) for interactive password entry."
echo
if ! ask_yes_no "Proceed to remove macOS now?"; then
    echo "Aborted safely by user. Nothing was modified."
    exit 0
fi

echo
echo "Launching remove-macos (Swift will prompt for confirmation phrase + owner password)..."
EXEC_RC=0
set -- "$STAGED_BIN" --aura-command remove-macos --accept-recovery-lockout-risk
[ "$WAIVE_MISSING_PRK" -eq 1 ] && set -- "$@" --accept-missing-recovery-key
[ "$WAIVE_UNVERIFIED_AL" -eq 1 ] && set -- "$@" --accept-unverified-activation-lock
"$@" || EXEC_RC=$?
echo "remove-macos exited with status: $EXEC_RC"
if [ "$EXEC_RC" -ne 0 ]; then
    exit "$EXEC_RC"
fi

# Clean up staged app and flush USB logs before offering reboot into Fedora.
cleanup
if [ "$CLEANUP_FAILED" -ne 0 ]; then
    echo "ERROR: post-execution cleanup was incomplete; see warnings above." >&2
    exit 1
fi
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
