#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Step 3/3: Autonomous post-1TR Fedora whole-disk reclaim orchestrator for J715.
#
# Automates the entire Fedora half after Step 2 (1TR `remove-macos`) deletes
# macOS and writes `aurora/whole-disk/removed.json` to the ESP:
#   1. Fail-closed pre-checks (refuses with zero mutations if macOS is still present)
#   2. Safe swapfile teardown + temporary removal + best-effort Btrfs balance for shrink headroom
#   3. Exact read-only `aurora_whole_disk.py` (`v2_stage` + `crypt_problem`) & `plan`
#      preflight verification (with automatic swapfile/fstab rollback on any failure!)
#   4. Installs self-cleaning multi-boot handoff service (`aurora-j715-whole-disk-auto.service`)
#      that waits for Boot 1 `claim` (`Type=exec`) shrink -> triggers Boot 1->2 reboot
#      (with anti-loop guard) -> after Boot 2 encrypted move & Boot 3 Btrfs expand,
#      recreates & restores `/var/swap/swapfile` (`restorecon` + `/etc/fstab` + `swapon`),
#      mirrors completion logs to USB, and disables/removes itself cleanly.
#
# Usage:
#   bash /run/media/$USER/AURORA1TR/3-FINISH-IN-FEDORA.sh [options]

set -euo pipefail
export LC_ALL=C

ORIG_ARGS=("$@")

# Ensure standard Fedora system sbin/bin utilities are first when running as root.
if [[ "${AURORA_AUTO_SKIP_SUDO:-0}" != "1" ]]; then
    PATH="/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
fi
export PATH

MODE="execute"
ASSUME_YES=0
NO_REBOOT=0

usage() {
    cat <<'EOF'
usage: bash 3-FINISH-IN-FEDORA.sh [options]

  (default)             Run autonomous Step 3: verify post-1TR state, prep swapfile
                        & Btrfs headroom, arm whole-disk + auto-handoff services,
                        and reboot into Boot 1 -> Boot 2 -> Boot 3 -> swap restore.
  --dry-run             Read-only preflight inspection (safe before or after 1TR)
  --status              Read-only status of ESP records, swapfile, Btrfs, and units
  --restore-swap-only   Escape hatch: recreate/restore /var/swap/swapfile & /etc/fstab
  --yes                 Skip confirmation/countdown prompt before rebooting
  --no-reboot           Arm everything cleanly without triggering immediate reboot
  --print-finalizer     Print the embedded multi-boot finalizer script and exit
  -h, --help            Show this help
EOF
}

emit_finalizer() {
    cat <<'FINALIZER_EOF'
#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Autonomous multi-boot handoff & swapfile restore worker for J715 whole-disk reclaim.
# Installed by 3-FINISH-IN-FEDORA.sh; self-disables and removes itself after Boot 3.

set -euo pipefail
export LC_ALL=C

if [[ "${AURORA_AUTO_SKIP_SUDO:-0}" != "1" ]]; then
    PATH="/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
fi
export PATH

ROOT_MNT="${AURORA_AUTO_ROOT:-/}"
STATE_DIR="${AURORA_AUTO_STATE_DIR:-/var/lib/aurora-whole-disk-auto}"
LOG_FILE="${AURORA_AUTO_LOG_FILE:-/var/log/aurora-whole-disk-auto.log}"
FSTAB="${AURORA_AUTO_FSTAB:-/etc/fstab}"
SWAPS_FILE="${AURORA_AUTO_SWAPS:-/proc/swaps}"
ETC_DIR="${AURORA_AUTO_ETC_DIR:-/etc/aurora}"
SYSTEMD_DIR="${AURORA_AUTO_SYSTEMD_DIR:-/etc/systemd/system}"
SYSCTL_DIR="${AURORA_AUTO_SYSCTL_DIR:-/etc/sysctl.d}"
SYSTEM_CONF_DIR="${AURORA_AUTO_SYSTEM_CONF_DIR:-/etc/systemd/system.conf.d}"
SBIN_DIR="${AURORA_AUTO_SBIN_DIR:-/usr/local/sbin}"
WHOLE_DISK_PY="${AURORA_AUTO_WHOLE_DISK_PY:-/usr/lib/aurora-whole-disk/aurora_whole_disk.py}"
LOCK_FILE="${AURORA_AUTO_LOCK_FILE:-}"
if [[ -z "$LOCK_FILE" ]]; then
    if [[ "${AURORA_AUTO_SKIP_SUDO:-0}" == "1" ]]; then
        LOCK_FILE="${STATE_DIR}.lock"
    else
        LOCK_FILE="/run/aurora-whole-disk-auto.lock"
    fi
fi
POLL_SEC="${AURORA_AUTO_POLL_SEC:-2}"
MAX_WAIT_SEC="${AURORA_AUTO_MAX_WAIT_SEC:-10800}"
REBOOT_DELAY="${AURORA_AUTO_REBOOT_DELAY:-10}"
PYTHON_BIN="${AURORA_AUTO_PYTHON:-}"
if [[ -z "$PYTHON_BIN" ]]; then
    if [[ -x /usr/bin/python3 ]]; then
        PYTHON_BIN="/usr/bin/python3"
    else
        PYTHON_BIN="python3"
    fi
fi

GROWFS_ROOT_DROPIN="${SYSTEMD_DIR}/systemd-growfs-root.service.d/99-aurora-whole-disk-defer.conf"
GROWFS_AT_DROPIN="${SYSTEMD_DIR}/systemd-growfs@.service.d/99-aurora-whole-disk-defer.conf"
MOVE_NODISCARD_DROPIN="${SYSTEMD_DIR}/aurora-whole-disk-move.service.d/99-zz-aurora-whole-disk-nodiscard.conf"
SYSCTL_DROPIN="${SYSCTL_DIR}/99-zz-aurora-whole-disk-no-hung-panic.conf"
SYSCTL_PENDING_FLAG="${STATE_DIR}/sysctl-restore-pending"
WATCHDOG_DROPIN="${SYSTEM_CONF_DIR}/99-zz-aurora-whole-disk-watchdog.conf"

log() {
    local ts msg
    ts="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo unknown)"
    msg="[$ts] [aurora-j715-auto] $*"
    printf '%s\n' "$msg"
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    printf '%s\n' "$msg" >> "$LOG_FILE" 2>/dev/null || true
}

acquire_lock() {
    if ! command -v flock >/dev/null 2>&1; then
        log "ERROR: flock is required for safe mutual exclusion; aborting."
        exit 1
    fi
    mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || true
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        log "ERROR: Another whole-disk orchestrator/finalizer holds lock $LOCK_FILE; aborting."
        exit 1
    fi
}

escape_ere() {
    printf '%s' "$1" | sed 's/[.[\\*^$+?(){}|]/\\&/g'
}

resolve_verified_esp() {
    if [[ -n "${AURORA_AUTO_ESP:-}" ]]; then
        [[ -d "$AURORA_AUTO_ESP" ]] || return 1
        if [[ "${AURORA_AUTO_REQUIRE_ESP_MOUNT:-0}" == "1" ]]; then
            command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$AURORA_AUTO_ESP" || return 1
        fi
        printf '%s\n' "$AURORA_AUTO_ESP"
        return 0
    fi
    if [[ -f "$WHOLE_DISK_PY" && -d /proc/device-tree/chosen ]] && grep -q "def esp_mount(" "$WHOLE_DISK_PY" 2>/dev/null; then
        local resolved=""
        resolved="$("$PYTHON_BIN" -I -B - "$WHOLE_DISK_PY" <<'PY' 2>/dev/null
import importlib.util, sys
spec = importlib.util.spec_from_file_location("aurora_whole_disk", sys.argv[1])
wd = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wd)
chosen = wd.read_chosen("/proc/device-tree/chosen")
print(wd.esp_mount(chosen["esp"]))
PY
)" || return 1
        [[ -n "$resolved" && -d "$resolved" ]] || return 1
        printf '%s\n' "$resolved"
        return 0
    fi
    return 1
}

classify_esp_state() {
    local esp="$1"
    local exp_esp="${2:-${AURORA_AUTO_EXPECTED_ESP_UUID:-}}"
    local exp_rem="${3:-}"
    local use_fw="1"
    [[ -n "${AURORA_AUTO_ESP:-}" ]] && use_fw="0"
    "$PYTHON_BIN" -I -B - "$esp" "$WHOLE_DISK_PY" "$use_fw" "$exp_esp" "$exp_rem" <<'PY'
import importlib.util, json, os, sys, uuid

esp, py_path, use_fw, exp_esp, exp_rem = sys.argv[1:6]
ZERO = "00000000-0000-0000-0000-000000000000"
VALID_INTERMEDIATE = {
    "moving", "moving-stub", "moved-stub", "moving-esp", "moved-esp",
    "moving-boot", "moved-boot", "moving-root", "moved-root",
    "root-shrinking", "root-shrunk", "root-adding", "root-added",
    "root-removed", "grown",
}

def lstat_exists(path):
    try:
        os.lstat(path)
        return True
    except FileNotFoundError:
        return False
    except OSError:
        print("INVALID_ESP_IO")
        sys.exit(0)

def canon_uuid(val):
    if not isinstance(val, str) or len(val.encode("utf-8")) != 36:
        return None
    try:
        u = str(uuid.UUID(val)).upper()
    except ValueError:
        return None
    if u != val.upper() or u == ZERO:
        return None
    return u

def pos_int(val, allow_zero=False):
    if type(val) is not int:
        return False
    return val >= 0 if allow_zero else val > 0

fw_esp = None
if use_fw == "1" and os.path.isfile(py_path) and os.path.isdir("/proc/device-tree/chosen"):
    try:
        spec = importlib.util.spec_from_file_location("aurora_whole_disk", py_path)
        wd = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(wd)
        fw_esp = canon_uuid(wd.read_chosen("/proc/device-tree/chosen")["esp"])
    except Exception:
        print("INVALID_ESP")
        sys.exit(0)

if exp_esp:
    exp_esp = canon_uuid(exp_esp)
    if not exp_esp or (fw_esp and exp_esp != fw_esp):
        print("INVALID_ESP")
        sys.exit(0)
else:
    exp_esp = fw_esp

if exp_rem:
    exp_rem = canon_uuid(exp_rem)
    if not exp_rem:
        print("INVALID_STATE")
        sys.exit(0)

base = os.path.join(esp, "aurora", "whole-disk")
grow_p = os.path.join(base, "grow-luks.json")
rem_p = os.path.join(base, "removed.json")
clm_p = os.path.join(base, "claimed.json")

if lstat_exists(grow_p):
    print("GROW_PENDING")
    sys.exit(0)

rem_exists = lstat_exists(rem_p)
clm_exists = lstat_exists(clm_p)

rem_obj = None
if rem_exists:
    try:
        with open(rem_p, "r", encoding="utf-8") as f:
            rem_obj = json.load(f)
    except Exception:
        print("INVALID_REMOVED")
        sys.exit(0)
    if not isinstance(rem_obj, dict) or type(rem_obj.get("schema")) is not int or rem_obj["schema"] != 1:
        print("INVALID_REMOVED")
        sys.exit(0)
    if rem_obj.get("phase") != "removed":
        print("INVALID_REMOVED")
        sys.exit(0)
    r_esp = canon_uuid(rem_obj.get("espUUID"))
    r_part = canon_uuid(rem_obj.get("removedPartitionUUID"))
    r_cont = canon_uuid(rem_obj.get("removedContainerUUID"))
    r_store = canon_uuid(rem_obj.get("installationStoreUUID"))
    if not (r_esp and r_part and r_cont and r_store):
        print("INVALID_REMOVED")
        sys.exit(0)
    if not (pos_int(rem_obj.get("removedOffset"), True) and pos_int(rem_obj.get("removedSize"))
            and pos_int(rem_obj.get("freeOffset"), True) and pos_int(rem_obj.get("freeSize"))):
        print("INVALID_REMOVED")
        sys.exit(0)
    if (exp_esp and r_esp != exp_esp) or (exp_rem and r_part != exp_rem):
        print("INVALID_REMOVED")
        sys.exit(0)

clm_obj = None
if clm_exists:
    try:
        with open(clm_p, "r", encoding="utf-8") as f:
            clm_obj = json.load(f)
    except Exception:
        print("INVALID_CLAIMED")
        sys.exit(0)
    if not isinstance(clm_obj, dict) or type(clm_obj.get("schema")) is not int or clm_obj["schema"] != 1:
        print("INVALID_CLAIMED")
        sys.exit(0)
    c_phase = clm_obj.get("phase")
    if not isinstance(c_phase, str) or (c_phase != "claimed" and c_phase not in VALID_INTERMEDIATE):
        print("INVALID_CLAIMED")
        sys.exit(0)
    c_esp = canon_uuid(clm_obj.get("espUUID"))
    c_part = canon_uuid(clm_obj.get("removedPartitionUUID"))
    if not (c_esp and c_part):
        print("INVALID_CLAIMED")
        sys.exit(0)
    if (exp_esp and c_esp != exp_esp) or (exp_rem and c_part != exp_rem):
        print("INVALID_CLAIMED")
        sys.exit(0)
    if c_phase == "claimed":
        c_claimed_uuid = canon_uuid(clm_obj.get("claimedPartitionUUID"))
        c_node = clm_obj.get("claimedNode")
        c_size = clm_obj.get("claimedSize")
        c_layout = clm_obj.get("layout")
        if (not c_claimed_uuid
                or c_claimed_uuid in (c_esp, c_part)
                or not isinstance(c_node, str) or not c_node.startswith("/dev/")
                or len(c_node) <= 5 or "\x00" in c_node or "\n" in c_node or "\r" in c_node
                or not pos_int(c_size)):
            print("INVALID_CLAIMED")
            sys.exit(0)
        if c_layout is not None and (not isinstance(c_layout, str) or c_layout not in {"one-root", "two-devices", "initramfs"}):
            print("INVALID_CLAIMED")
            sys.exit(0)

if not rem_exists and not clm_exists:
    print("PRE_REMOVAL")
elif rem_exists and not clm_exists:
    print("REMOVED")
elif not rem_exists and clm_exists:
    if clm_obj["phase"] == "claimed":
        print("CLAIMED")
    else:
        print("INCOMPLETE_CLAIMED")
else:
    if (clm_obj["phase"] == "claimed"
            or canon_uuid(clm_obj["espUUID"]) != canon_uuid(rem_obj["espUUID"])
            or canon_uuid(clm_obj["removedPartitionUUID"]) != canon_uuid(rem_obj["removedPartitionUUID"])):
        print("CONFLICTING")
    elif clm_obj["phase"] == "root-shrunk":
        print("ROOT_SHRUNK")
    else:
        print("IN_PROGRESS")
PY
}

unit_prop() {
    local unit="$1" prop="$2" out=""
    if ! out="$(systemctl show -p "$prop" --value "$unit" 2>/dev/null)" || [[ -z "$out" ]]; then
        echo "unknown"
        return 1
    fi
    printf '%s\n' "$out"
    return 0
}

wait_for_unit_idle() {
    local unit="$1" elapsed=0 active="" sub="" res=""
    while true; do
        active="$(unit_prop "$unit" ActiveState || true)"
        sub="$(unit_prop "$unit" SubState || true)"
        case "$active" in
            unknown)
                log "ERROR: Could not query systemd status for $unit (ActiveState=unknown)."
                return 1
                ;;
            activating|active|deactivating|reloading)
                if (( elapsed >= MAX_WAIT_SEC )); then
                    log "ERROR: timed out after ${elapsed}s waiting for $unit (ActiveState=$active SubState=$sub)"
                    return 1
                fi
                if (( elapsed == 0 || elapsed % 30 == 0 )); then
                    log "Waiting for $unit to finish (ActiveState=$active SubState=$sub, ${elapsed}s elapsed)..."
                fi
                sleep "$POLL_SEC"
                elapsed=$(( elapsed + POLL_SEC ))
                ;;
            *)
                res="$(unit_prop "$unit" Result || true)"
                if [[ "$res" == "unknown" ]]; then
                    log "ERROR: Could not query Result for $unit (ActiveState=$active SubState=$sub Result=unknown)."
                    return 1
                fi
                log "$unit finished (ActiveState=$active SubState=$sub Result=$res)"
                return 0
                ;;
        esac
    done
}

verify_swapfile_valid() {
    local swapfile="$1" expected_bytes="${2:-0}" actual_bytes=0 blkid_bin="" fs_type=""
    [[ -f "$swapfile" && ! -L "$swapfile" ]] || return 1
    actual_bytes="$(stat -c %s "$swapfile" 2>/dev/null || echo 0)"
    if ! [[ "$actual_bytes" =~ ^[0-9]+$ ]] || (( actual_bytes <= 0 )); then
        return 1
    fi
    if [[ "$expected_bytes" =~ ^[0-9]+$ ]] && (( expected_bytes > 0 && actual_bytes < expected_bytes )); then
        return 1
    fi
    if command -v blkid >/dev/null 2>&1; then
        blkid_bin="blkid"
    elif [[ -x /usr/sbin/blkid ]]; then
        blkid_bin="/usr/sbin/blkid"
    fi
    if [[ -n "$blkid_bin" ]]; then
        fs_type="$("$blkid_bin" -p -o value -s TYPE "$swapfile" 2>/dev/null || true)"
        [[ "$fs_type" == "swap" ]]
        return $?
    fi
    "$PYTHON_BIN" -B - "$swapfile" <<'PY'
import os, struct, sys
ps = os.sysconf("SC_PAGE_SIZE")
with open(sys.argv[1], "rb") as f:
    hdr = f.read(ps)
if len(hdr) < ps or hdr[ps - 10:ps] != b"SWAPSPACE2":
    sys.exit(1)
ver, last_page = struct.unpack("<II", hdr[1024:1032])
sys.exit(0 if ver == 1 and last_page >= 1 else 1)
PY
}

restore_fstab_swap_entry() {
    local swapfile="$1"
    local swap_ere active_cnt="" tag_cnt="" rc=0
    local tag="# aurora-whole-disk-disabled:"
    swap_ere="$(escape_ere "$swapfile")"
    if [[ ! -f "$FSTAB" || ! -r "$FSTAB" ]]; then
        log "ERROR: $FSTAB is missing or unreadable; cannot restore $swapfile entry."
        return 1
    fi
    active_cnt="$(grep -Ec "^[[:space:]]*${swap_ere}[[:space:]]" "$FSTAB" 2>/dev/null)" || rc=$?
    if (( rc > 1 )); then
        log "ERROR: Failed to read $FSTAB while checking $swapfile entries (grep rc=$rc)."
        return 1
    fi
    active_cnt="${active_cnt:-0}"
    if (( active_cnt == 1 )); then
        log "$swapfile entry is already active in $FSTAB"
        return 0
    elif (( active_cnt > 1 )); then
        log "ERROR: Multiple active $swapfile entries ($active_cnt) found in $FSTAB."
        return 1
    fi
    rc=0
    tag_cnt="$(grep -Ec "^[[:space:]]*${tag}[[:space:]]*${swap_ere}[[:space:]]" "$FSTAB" 2>/dev/null)" || rc=$?
    if (( rc > 1 )); then
        log "ERROR: Failed to read $FSTAB while searching tagged $swapfile entry (grep rc=$rc)."
        return 1
    fi
    tag_cnt="${tag_cnt:-0}"
    if (( tag_cnt > 1 )); then
        log "ERROR: Multiple tagged disabled $swapfile entries ($tag_cnt) found in $FSTAB."
        return 1
    elif (( tag_cnt == 1 )); then
        log "Re-enabling $swapfile in $FSTAB"
        if ! sed -i -E "s|^([[:space:]]*)${tag}[[:space:]]*(${swap_ere}[[:space:]])|\1\2|" "$FSTAB"; then
            log "ERROR: Failed to uncomment $swapfile in $FSTAB."
            return 1
        fi
        if command -v restorecon >/dev/null 2>&1; then
            restorecon -v "$FSTAB" >> "$LOG_FILE" 2>&1 || true
        fi
    elif [[ -s "$STATE_DIR/fstab.pre-reclaim" ]] && grep -Eq "^[[:space:]]*${swap_ere}[[:space:]]" "$STATE_DIR/fstab.pre-reclaim"; then
        if [[ -z "${FSTAB_BACKUP_SHA256:-}" ]] || ! command -v sha256sum >/dev/null 2>&1; then
            log "ERROR: Cannot verify $STATE_DIR/fstab.pre-reclaim digest (missing SHA-256); refusing unverified backup."
            return 1
        fi
        local got_sha=""
        got_sha="$(sha256sum "$STATE_DIR/fstab.pre-reclaim" | awk '{print $1}')"
        if [[ "$got_sha" != "$FSTAB_BACKUP_SHA256" ]]; then
            log "ERROR: $STATE_DIR/fstab.pre-reclaim checksum mismatch; refusing unverified backup."
            return 1
        fi
        local saved_line="" tmp_fstab=""
        saved_line="$(grep -Em1 "^[[:space:]]*${swap_ere}[[:space:]]" "$STATE_DIR/fstab.pre-reclaim")"
        log "Re-adding saved $swapfile entry to $FSTAB from verified backup"
        tmp_fstab="${FSTAB}.aurora-restore.$$"
        if ! cp -p "$FSTAB" "$tmp_fstab"; then
            rm -f "$tmp_fstab" 2>/dev/null || true
            log "ERROR: Failed to stage candidate fstab $tmp_fstab."
            return 1
        fi
        if ! "$PYTHON_BIN" -B - "$tmp_fstab" "$saved_line" <<'PY'
import sys
path, line = sys.argv[1], sys.argv[2]
with open(path, "rb") as f:
    data = f.read()
if data and not data.endswith(b"\n"):
    data += b"\n"
data += (line + "\n").encode("utf-8")
with open(path, "wb") as f:
    f.write(data)
PY
        then
            rm -f "$tmp_fstab" 2>/dev/null || true
            log "ERROR: Failed to build candidate fstab $tmp_fstab."
            return 1
        fi
        rc=0
        active_cnt="$(grep -Ec "^[[:space:]]*${swap_ere}[[:space:]]" "$tmp_fstab" 2>/dev/null)" || rc=$?
        if (( rc != 0 )) || [[ "$active_cnt" != "1" ]]; then
            rm -f "$tmp_fstab" 2>/dev/null || true
            log "ERROR: Candidate $tmp_fstab did not have strictly 1 active $swapfile entry (got ${active_cnt:-0}, rc=$rc)."
            return 1
        fi
        if ! mv -f "$tmp_fstab" "$FSTAB"; then
            rm -f "$tmp_fstab" 2>/dev/null || true
            log "ERROR: Failed to atomically replace $FSTAB."
            return 1
        fi
        if command -v restorecon >/dev/null 2>&1; then
            restorecon -v "$FSTAB" >> "$LOG_FILE" 2>&1 || true
        fi
    else
        log "ERROR: No Step-3 tagged disabled $swapfile entry in $FSTAB and no verified backup line available."
        return 1
    fi
    rc=0
    active_cnt="$(grep -Ec "^[[:space:]]*${swap_ere}[[:space:]]" "$FSTAB" 2>/dev/null)" || rc=$?
    if (( rc != 0 )) || [[ "$active_cnt" != "1" ]]; then
        log "ERROR: Expected exactly 1 active $swapfile entry in $FSTAB after restore (got ${active_cnt:-0}, rc=$rc)."
        return 1
    fi
    return 0
}

dump_diagnostics() {
    log "--- Dumping whole-disk service diagnostics ---"
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -u aurora-whole-disk-move.service \
            -u aurora-whole-disk-claim.service \
            -u aurora-whole-disk-grow-luks.service \
            --no-pager -n 100 >> "$LOG_FILE" 2>&1 || true
    fi
}

mirror_log_to_usb() {
    [[ "${AURORA_AUTO_SKIP_USB_MIRROR:-0}" == "1" ]] && return 0
    local target_dir=""
    if [[ -n "${USB_LOGS_DIR:-}" && -d "$USB_LOGS_DIR" && -w "$USB_LOGS_DIR" ]]; then
        target_dir="$USB_LOGS_DIR"
    else
        local cand
        for cand in /run/media/*/AURORA1TR/logs /media/*/AURORA1TR/logs; do
            if [[ -d "$cand" && -w "$cand" ]]; then
                target_dir="$cand"
                break
            fi
        done
    fi
    if [[ -n "$target_dir" && -f "$LOG_FILE" ]]; then
        local ts dst
        ts="$(date '+%Y%m%d-%H%M%S' 2>/dev/null || echo latest)"
        dst="$target_dir/fedora-auto-${ts}.log"
        if cp "$LOG_FILE" "$dst" 2>/dev/null; then
            sync 2>/dev/null || true
            log "Mirrored log to USB: $dst"
        else
            log "WARNING: Could not mirror log to USB ($dst); local log retained at $LOG_FILE"
        fi
    else
        log "NOTE: USB logs directory not mounted/writable during boot; local log retained at $LOG_FILE"
    fi
}

read_sysctl_int() {
    local key="$1" out=""
    out="$(sysctl -n "$key" 2>/dev/null)" || return 1
    out="${out%$'\n'}"
    [[ "$out" =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$out"
}

swap_is_absent_from_proc() {
    local swap_ere="$1" rc=0
    [[ -r "$SWAPS_FILE" ]] || return 1
    grep -Eq "^${swap_ere}[[:space:]]" "$SWAPS_FILE" 2>/dev/null || rc=$?
    (( rc == 1 ))
}

remove_temp_boot_overrides() {
    local rc=0 need_sysctl_reload=0
    if [[ -e "$GROWFS_ROOT_DROPIN" ]]; then
        rm -f "$GROWFS_ROOT_DROPIN" || rc=1
        [[ ! -e "$GROWFS_ROOT_DROPIN" ]] || rc=1
    fi
    if [[ -e "$GROWFS_AT_DROPIN" ]]; then
        rm -f "$GROWFS_AT_DROPIN" || rc=1
        [[ ! -e "$GROWFS_AT_DROPIN" ]] || rc=1
    fi
    rmdir "${SYSTEMD_DIR}/systemd-growfs-root.service.d" 2>/dev/null || true
    rmdir "${SYSTEMD_DIR}/systemd-growfs@.service.d" 2>/dev/null || true
    if [[ -e "$MOVE_NODISCARD_DROPIN" ]]; then
        rm -f "$MOVE_NODISCARD_DROPIN" || rc=1
        [[ ! -e "$MOVE_NODISCARD_DROPIN" ]] || rc=1
    fi
    rmdir "${SYSTEMD_DIR}/aurora-whole-disk-move.service.d" 2>/dev/null || true
    if [[ -e "$SYSCTL_DROPIN" ]]; then
        rm -f "$SYSCTL_DROPIN" || rc=1
        [[ ! -e "$SYSCTL_DROPIN" ]] || rc=1
        need_sysctl_reload=1
    fi
    if [[ -e "$SYSCTL_PENDING_FLAG" ]]; then
        need_sysctl_reload=1
    fi
    if [[ -e "$WATCHDOG_DROPIN" ]]; then
        rm -f "$WATCHDOG_DROPIN" || rc=1
        [[ ! -e "$WATCHDOG_DROPIN" ]] || rc=1
    fi
    if (( need_sysctl_reload == 1 )); then
        if ! command -v sysctl >/dev/null 2>&1; then
            log "ERROR: sysctl command unavailable; cannot restore kernel.hung_task_panic."
            rc=1
        elif ! sysctl --system >> "$LOG_FILE" 2>&1; then
            log "ERROR: sysctl --system failed while restoring defaults."
            rc=1
        else
            local expected_hung="" cur_hung=""
            if [[ -r "$SYSCTL_PENDING_FLAG" ]]; then
                expected_hung="$(tr -d '[:space:]' < "$SYSCTL_PENDING_FLAG" 2>/dev/null || true)"
            fi
            if ! [[ "$expected_hung" =~ ^[0-9]+$ ]]; then
                log "ERROR: $SYSCTL_PENDING_FLAG is missing a numeric original kernel.hung_task_panic value; cannot verify restore."
                rc=1
            else
                cur_hung="$(read_sysctl_int kernel.hung_task_panic || true)"
                if ! [[ "$cur_hung" =~ ^[0-9]+$ ]] || [[ "$cur_hung" != "$expected_hung" ]]; then
                    sysctl -w "kernel.hung_task_panic=$expected_hung" >> "$LOG_FILE" 2>&1 || true
                    cur_hung="$(read_sysctl_int kernel.hung_task_panic || true)"
                    if ! [[ "$cur_hung" =~ ^[0-9]+$ ]] || [[ "$cur_hung" != "$expected_hung" ]]; then
                        log "ERROR: Live kernel.hung_task_panic='${cur_hung:-unreadable}' does not match original $expected_hung after sysctl restore."
                        rc=1
                    fi
                fi
            fi
            if (( rc == 0 )); then
                rm -f "$SYSCTL_PENDING_FLAG" 2>/dev/null || true
            fi
        fi
    fi
    if command -v systemctl >/dev/null 2>&1; then
        if ! systemctl daemon-reload >/dev/null 2>&1; then
            log "ERROR: systemctl daemon-reload failed after removing temporary overrides."
            rc=1
        fi
    fi
    return "$rc"
}

restore_swapfile() {
    local swapfile="${SWAPFILE_PATH:-/var/swap/swapfile}"
    local size_spec="${SWAP_SIZE_SPEC:-24g}"
    local expected_bytes="${SWAP_SIZE_BYTES:-0}"
    local was_removed="${SWAP_WAS_REMOVED:-0}"
    local existed_orig="${SWAP_EXISTED_ORIG:-$was_removed}"
    local was_active_orig="${SWAP_WAS_ACTIVE_ORIG:-0}"
    local had_fstab="${SWAP_HAD_FSTAB_ENTRY:-0}"
    local swap_ere
    swap_ere="$(escape_ere "$swapfile")"

    if [[ "$was_removed" != "1" && "$existed_orig" != "1" && "$was_active_orig" != "1" && "$had_fstab" != "1" ]]; then
        log "No swapfile was managed by Step 3; nothing to restore."
        return 0
    fi

    # 1. Ensure a valid swapfile exists and activate it FIRST before committing /etc/fstab.
    if [[ -L "$swapfile" ]]; then
        log "ERROR: $swapfile is a symlink; refusing to modify or delete it."
        return 1
    fi
    if [[ ! -f "$SWAPS_FILE" || ! -r "$SWAPS_FILE" ]]; then
        log "ERROR: Cannot read $SWAPS_FILE while restoring $swapfile."
        return 1
    fi
    local init_swap_rc=0
    grep -Eq "^${swap_ere}[[:space:]]" "$SWAPS_FILE" 2>/dev/null || init_swap_rc=$?
    if (( init_swap_rc > 1 )); then
        log "ERROR: Failed to inspect $SWAPS_FILE while restoring $swapfile (grep rc=$init_swap_rc)."
        return 1
    fi
    if (( init_swap_rc == 1 )); then
        local created_by_us=0
        if [[ -e "$swapfile" ]]; then
            if ! verify_swapfile_valid "$swapfile" "$expected_bytes"; then
                if [[ "$was_removed" == "1" ]]; then
                    log "WARNING: Existing inactive swapfile $swapfile is incomplete or invalid; removing and recreating..."
                    rm -f "$swapfile" || return 1
                else
                    log "ERROR: Existing file $swapfile is not a valid swapfile and was not removed by Step 3; refusing to delete unrecognized file."
                    return 1
                fi
            else
                log "Valid swapfile already exists at $swapfile"
            fi
        fi
        if [[ ! -e "$swapfile" ]]; then
            log "Recreating Btrfs swapfile: $swapfile (size=$size_spec)"
            mkdir -p "$(dirname "$swapfile")" || return 1
            created_by_us=1
            if ! btrfs filesystem mkswapfile --size "$size_spec" "$swapfile"; then
                log "ERROR: Failed to recreate swapfile $swapfile"
                rm -f "$swapfile" 2>/dev/null || true
                return 1
            fi
        fi
        if ! verify_swapfile_valid "$swapfile" "$expected_bytes"; then
            log "ERROR: Swapfile $swapfile failed size/signature verification after creation."
            if (( created_by_us == 1 )); then
                rm -f "$swapfile" 2>/dev/null || true
            fi
            return 1
        fi
        if command -v restorecon >/dev/null 2>&1; then
            restorecon -v "$swapfile" >> "$LOG_FILE" 2>&1 || true
        fi
        if [[ "$had_fstab" == "1" || "$was_active_orig" == "1" ]]; then
            log "Activating swapfile: swapon $swapfile"
            if ! swapon "$swapfile"; then
                log "ERROR: swapon $swapfile failed; leaving $FSTAB swap entry disabled."
                return 1
            fi
            if ! grep -Eq "^${swap_ere}[[:space:]]" "$SWAPS_FILE" 2>/dev/null; then
                log "ERROR: $swapfile is not active in $SWAPS_FILE after swapon; leaving $FSTAB swap entry disabled."
                return 1
            fi
        fi
    else
        log "Swapfile $swapfile is already active"
    fi

    # R6-05 + R7-03: Always reconcile originally inactive swapfiles after both branches
    # converge, distinguishing grep read errors (>=2) from genuine absence (1).
    if [[ "$was_active_orig" != "1" ]]; then
        local swap_check_rc=0
        if [[ ! -r "$SWAPS_FILE" ]]; then
            log "ERROR: Cannot read $SWAPS_FILE to verify originally inactive swapfile $swapfile."
            return 1
        fi
        grep -Eq "^${swap_ere}[[:space:]]" "$SWAPS_FILE" 2>/dev/null || swap_check_rc=$?
        if (( swap_check_rc > 1 )); then
            log "ERROR: Failed to inspect $SWAPS_FILE (grep rc=$swap_check_rc)."
            return 1
        elif (( swap_check_rc == 0 )); then
            log "Deactivating originally inactive swapfile: swapoff $swapfile"
            if ! swapoff "$swapfile" || ! swap_is_absent_from_proc "$swap_ere"; then
                log "ERROR: Failed to return originally inactive $swapfile to inactive state."
                return 1
            fi
        fi
    fi

    # 2. ONLY AFTER swap activation is verified, restore /etc/fstab and reload systemd.
    if [[ "$had_fstab" == "1" ]]; then
        if ! restore_fstab_swap_entry "$swapfile"; then
            return 1
        fi
        if ! systemctl daemon-reload >> "$LOG_FILE" 2>&1; then
            log "ERROR: systemctl daemon-reload failed after restoring $FSTAB."
            return 1
        fi
    fi
    return 0
}

self_cleanup() {
    local esp="$1"
    local cleanup_rc=0

    log "Removing temporary growfs/sysctl/watchdog overrides"
    if ! remove_temp_boot_overrides; then
        log "ERROR: Failed to remove temporary growfs/sysctl/watchdog overrides."
        cleanup_rc=1
    fi

    if [[ ! -e "$esp/aurora/whole-disk/grow-luks.json" && ! -e "$esp/aurora/whole-disk/removed.json" ]]; then
        log "Disabling aurora-whole-disk boot services and removing experimental opt-in flag"
        if ! systemctl disable aurora-whole-disk-move.service aurora-whole-disk-claim.service >> "$LOG_FILE" 2>&1; then
            log "ERROR: Failed to disable aurora-whole-disk-move/claim services."
            cleanup_rc=1
        fi
        if [[ -e "$ETC_DIR/whole-disk-experimental" ]]; then
            if ! rm -f "$ETC_DIR/whole-disk-experimental" || [[ -e "$ETC_DIR/whole-disk-experimental" ]]; then
                log "ERROR: Failed to remove $ETC_DIR/whole-disk-experimental."
                cleanup_rc=1
            fi
        fi
    fi

    log "Self-cleaning aurora-j715-whole-disk-auto.service and helper script"
    if ! systemctl disable aurora-j715-whole-disk-auto.service >> "$LOG_FILE" 2>&1; then
        log "ERROR: Failed to disable aurora-j715-whole-disk-auto.service."
        cleanup_rc=1
    fi
    if [[ -e "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" ]]; then
        if ! rm -f "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" || [[ -e "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" ]]; then
            log "ERROR: Failed to remove $SYSTEMD_DIR/aurora-j715-whole-disk-auto.service."
            cleanup_rc=1
        fi
    fi
    if [[ -e "$SBIN_DIR/aurora-j715-whole-disk-auto.sh" ]]; then
        if ! rm -f "$SBIN_DIR/aurora-j715-whole-disk-auto.sh" || [[ -e "$SBIN_DIR/aurora-j715-whole-disk-auto.sh" ]]; then
            log "ERROR: Failed to remove $SBIN_DIR/aurora-j715-whole-disk-auto.sh."
            cleanup_rc=1
        fi
    fi
    if ! systemctl daemon-reload >> "$LOG_FILE" 2>&1; then
        log "ERROR: systemctl daemon-reload failed during self_cleanup."
        cleanup_rc=1
    fi

    if (( cleanup_rc != 0 )); then
        log "ERROR: Self-cleanup INCOMPLETE; preserving $STATE_DIR/state.env (not writing completed.json). Resolve errors above and re-run --restore-swap-only."
        mirror_log_to_usb
        return 1
    fi

    # Publish & verify completed.json explicitly (never relying on errexit under `if !`)
    # BEFORE deleting state.env and recovery files (R3-07, R3-12).
    local completed_json="$STATE_DIR/completed.json"
    local now_iso managed_swap_json="false"
    if [[ "${SWAP_WAS_REMOVED:-0}" == "1" || "${SWAP_EXISTED_ORIG:-0}" == "1" || "${SWAP_WAS_ACTIVE_ORIG:-0}" == "1" || "${SWAP_HAD_FSTAB_ENTRY:-0}" == "1" ]]; then
        managed_swap_json="true"
    fi
    now_iso="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo unknown)"
    if ! mkdir -p "$STATE_DIR"; then
        log "ERROR: Failed to create $STATE_DIR for completed.json."
        return 1
    fi
    if ! printf '{"status":"completed","completedAt":"%s","managedSwap":%s}\n' "$now_iso" "$managed_swap_json" > "${completed_json}.tmp"; then
        log "ERROR: Failed to write ${completed_json}.tmp; preserving $STATE_DIR/state.env."
        rm -f "${completed_json}.tmp" 2>/dev/null || true
        return 1
    fi
    if ! mv -f -T "${completed_json}.tmp" "$completed_json" || [[ ! -f "$completed_json" || -L "$completed_json" || ! -s "$completed_json" ]]; then
        log "ERROR: Failed to publish $completed_json; preserving $STATE_DIR/state.env."
        rm -f "${completed_json}.tmp" 2>/dev/null || true
        return 1
    fi
    if ! rm -f "$STATE_DIR/state.env" "$STATE_DIR/state.env.tmp" "$STATE_DIR/shrunk-reboot-count" "$STATE_DIR/fstab.pre-reclaim" "$STATE_DIR/fstab.pre-reclaim.tmp" "$SYSCTL_PENDING_FLAG" || [[ -e "$STATE_DIR/state.env" ]]; then
        log "ERROR: Failed to remove recovery state files after publishing $completed_json."
        return 1
    fi
    sync 2>/dev/null || true
    return 0
}

verify_boot2_protective_dropins() {
    if ! "$PYTHON_BIN" -I -B - "$STATE_DIR" "$GROWFS_ROOT_DROPIN" "$GROWFS_AT_DROPIN" "$MOVE_NODISCARD_DROPIN" "$SYSCTL_DROPIN" "$WATCHDOG_DROPIN" <<'PY'
import os, stat, sys

state_dir, growfs_root, growfs_at, move_nodiscard, sysctl_dropin, watchdog_dropin = sys.argv[1:7]
expected_growfs = f"[Unit]\nConditionPathExists=!{state_dir}/state.env\n".encode("utf-8")
expected_nodiscard = (
    "[Service]\n"
    "ExecStartPre=/usr/bin/mount -o remount,nodiscard /\n"
    "ExecStartPre=/usr/bin/sync\n"
    "ExecStopPost=-/usr/bin/mount -o remount,discard=async /\n"
).encode("utf-8")
expected_sysctl = (
    "# Temporary override while aurora-whole-disk Boot 2 FIFREEZE copies encrypted root.\n"
    "kernel.hung_task_panic = 0\n"
).encode("utf-8")
expected_watchdog = "[Manager]\nRuntimeWatchdogSec=0\n".encode("utf-8")

checks = [
    (growfs_root, expected_growfs),
    (growfs_at, expected_growfs),
    (move_nodiscard, expected_nodiscard),
    (sysctl_dropin, expected_sysctl),
    (watchdog_dropin, expected_watchdog),
]
for path, want in checks:
    fd = -1
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            print(f"not a regular file: {path}", file=sys.stderr)
            sys.exit(1)
        data = os.read(fd, len(want) + 64)
    except OSError as e:
        print(f"unreadable drop-in {path}: {e}", file=sys.stderr)
        sys.exit(1)
    finally:
        if fd >= 0:
            os.close(fd)
    if data != want:
        print(f"unexpected contents in drop-in: {path}", file=sys.stderr)
        sys.exit(1)
PY
    then
        log "ERROR: Protective Boot 2 drop-in verification failed (missing, symlink, or modified)."
        return 1
    fi
    local cur_hung=""
    cur_hung="$(read_sysctl_int kernel.hung_task_panic || true)"
    if [[ "$cur_hung" != "0" ]]; then
        log "ERROR: Live kernel.hung_task_panic='${cur_hung:-unreadable}' is not 0 before Boot 2 reboot (check $SYSCTL_DROPIN ordering)."
        return 1
    fi
    return 0
}

main() {
    acquire_lock

    local state_file="$STATE_DIR/state.env"
    if [[ ! -f "$state_file" ]]; then
        log "No active state file ($state_file); nothing to do."
        exit 0
    fi
    # shellcheck disable=SC1090
    source "$state_file"

    local esp
    if ! esp="$(resolve_verified_esp)"; then
        log "ERROR: Could not verify mounted EFI System Partition."
        dump_diagnostics
        exit 1
    fi
    log "Started autonomous whole-disk handoff (ESP=$esp)"

    # Wait for move, claim (Type=exec), and grow-luks to settle before deciding.
    if ! wait_for_unit_idle "aurora-whole-disk-move.service"; then
        dump_diagnostics
        exit 1
    fi
    if ! wait_for_unit_idle "aurora-whole-disk-claim.service"; then
        dump_diagnostics
        exit 1
    fi
    if ! wait_for_unit_idle "aurora-whole-disk-grow-luks.service"; then
        dump_diagnostics
        exit 1
    fi

    local move_active move_result claim_active claim_result grow_active grow_result
    move_active="$(unit_prop "aurora-whole-disk-move.service" ActiveState || true)"
    move_result="$(unit_prop "aurora-whole-disk-move.service" Result || true)"
    claim_active="$(unit_prop "aurora-whole-disk-claim.service" ActiveState || true)"
    claim_result="$(unit_prop "aurora-whole-disk-claim.service" Result || true)"
    grow_active="$(unit_prop "aurora-whole-disk-grow-luks.service" ActiveState || true)"
    grow_result="$(unit_prop "aurora-whole-disk-grow-luks.service" Result || true)"

    local esp_state
    esp_state="$(classify_esp_state "$esp" "${EXPECTED_ESP_UUID:-}" "${EXPECTED_REMOVED_UUID:-}")"
    log "Observed state: esp_state=${esp_state} move=${move_active}/${move_result} claim=${claim_active}/${claim_result} grow=${grow_active}/${grow_result}"

    # Branch A: Boot 1 finished moving & shrinking Btrfs -> reboot once into Boot 2 encrypted move.
    if [[ "$esp_state" == "ROOT_SHRUNK" && "$move_active" == "inactive" && "$move_result" == "success" && "$claim_active" == "inactive" && "$claim_result" == "success" && "$grow_active" == "inactive" && "$grow_result" == "success" ]]; then
        # P2-03: Verify protective Boot 2 drop-ins (growfs defer, hung_task_panic=0,
        # RuntimeWatchdogSec=0) are intact BEFORE rebooting into Boot 2's FIFREEZE copy.
        if ! verify_boot2_protective_dropins; then
            log "ERROR: Protective Boot 2 drop-ins are missing or invalid; refusing automatic reboot into Boot 2."
            dump_diagnostics
            mirror_log_to_usb
            exit 1
        fi
        local counter_file="$STATE_DIR/shrunk-reboot-count"
        local count=0
        if [[ -e "$counter_file" || -L "$counter_file" ]]; then
            if [[ ! -f "$counter_file" || -L "$counter_file" ]]; then
                log "ERROR: Anti-loop counter $counter_file is not a regular file; refusing automatic reboot."
                dump_diagnostics
                mirror_log_to_usb
                exit 1
            fi
            if ! count="$("$PYTHON_BIN" -I -B - "$counter_file" <<'PY'
import os, re, stat, sys
fd = -1
try:
    fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        sys.exit(1)
    raw = os.read(fd, 64)
except Exception:
    sys.exit(1)
finally:
    if fd >= 0:
        os.close(fd)
if raw.endswith(b"\n"):
    raw = raw[:-1]
if not re.fullmatch(rb"[0-9]{1,9}", raw):
    sys.exit(1)
print(int(raw.decode("ascii")))
PY
)"; then
                log "ERROR: Anti-loop counter $counter_file is unreadable or malformed; refusing automatic reboot."
                dump_diagnostics
                mirror_log_to_usb
                exit 1
            fi
        fi
        if (( count >= 1 )); then
            log "ERROR: Anti-loop protection triggered: shrunk-reboot-count=$count (>= 1) while still at ROOT_SHRUNK. Refusing automatic reboot."
            dump_diagnostics
            mirror_log_to_usb
            exit 1
        fi
        printf '%d\n' "$(( count + 1 ))" > "${counter_file}.tmp"
        mv -f "${counter_file}.tmp" "$counter_file"
        sync 2>/dev/null || true
        log "Boot 1 Btrfs shrink complete (ROOT_SHRUNK); rebooting automatically into Boot 2 encrypted root move in ${REBOOT_DELAY}s..."
        mirror_log_to_usb
        if (( REBOOT_DELAY > 0 )); then
            sleep "$REBOOT_DELAY"
        fi
        sync 2>/dev/null || true
        exec 9>&-
        exec systemctl --no-block reboot
    fi

    # Branch B: Boot 3 complete -> restore swapfile (verified!), verify teardown, log completion.
    if [[ "$esp_state" == "CLAIMED" && "$move_active" == "inactive" && "$move_result" == "success" && "$claim_active" == "inactive" && "$claim_result" == "success" && "$grow_active" == "inactive" && "$grow_result" == "success" ]]; then
        log "Boot 3 whole-disk claim complete (CLAIMED, removed.json cleared). Restoring swapfile and finishing..."
        if ! restore_swapfile; then
            log "ERROR: Swapfile restoration failed; preserving $STATE_DIR/state.env and temporary overrides for manual recovery (--restore-swap-only)."
            dump_diagnostics
            mirror_log_to_usb
            exit 1
        fi
        {
            echo "--- Completion Report ---"
            swapon --show 2>&1 || true
            lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINT 2>&1 || true
            btrfs filesystem usage -h "$ROOT_MNT" 2>&1 || true
        } >> "$LOG_FILE" 2>&1
        if ! self_cleanup "$esp"; then
            dump_diagnostics
            exit 1
        fi
        log "Whole-disk reclaim, swapfile restore, and cleanup SUCCEEDED."
        mirror_log_to_usb
        exit 0
    fi

    # Branch C: Failure or unexpected state — NEVER reboot.
    log "ERROR: Reclaim did not reach an expected handoff/completion state (esp_state=${esp_state}, move=${move_active}/${move_result}, claim=${claim_active}/${claim_result}, grow=${grow_active}/${grow_result}). Refusing to reboot."
    dump_diagnostics
    mirror_log_to_usb
    exit 1
}

main "$@"
FINALIZER_EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) MODE="dry-run" ;;
        --status) MODE="status" ;;
        --restore-swap-only) MODE="restore-swap-only" ;;
        --yes) ASSUME_YES=1 ;;
        --no-reboot) NO_REBOOT=1 ;;
        --print-finalizer)
            emit_finalizer
            exit 0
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

if [[ "$(uname -s)" != "Linux" ]]; then
    echo "ERROR: 3-FINISH-IN-FEDORA.sh must be run on Linux (Fedora Aurora)." >&2
    exit 1
fi

# Auto-elevate for mutating modes only; --status and --dry-run work cleanly non-root.
if [[ "$MODE" == "execute" || "$MODE" == "restore-swap-only" ]]; then
    if [[ "${EUID:-$(id -u)}" -ne 0 && "${AURORA_AUTO_SKIP_SUDO:-0}" != "1" ]]; then
        exec sudo bash "$0" "${ORIG_ARGS[@]}"
    fi
fi

# Resolve our own USB directory cleanly (no readlink dependency).
SELF="$0"
case "$SELF" in
    /*) ;;
    */*) SELF="${PWD}/${SELF}" ;;
    *) SELF="${PWD}/${SELF}" ;;
esac
USB_DIR="${SELF%/*}"
[[ -n "$USB_DIR" ]] || USB_DIR="/"
if [[ -d "$USB_DIR" ]]; then
    USB_DIR="$(cd "$USB_DIR" && pwd)"
fi
USB_LOGS_DIR="${USB_DIR}/logs"

ROOT_MNT="${AURORA_AUTO_ROOT:-/}"
FSTAB="${AURORA_AUTO_FSTAB:-/etc/fstab}"
SWAPS_FILE="${AURORA_AUTO_SWAPS:-/proc/swaps}"
SWAPFILE="${AURORA_AUTO_SWAPFILE:-/var/swap/swapfile}"
STATE_DIR="${AURORA_AUTO_STATE_DIR:-/var/lib/aurora-whole-disk-auto}"
LOG_FILE="${AURORA_AUTO_LOG_FILE:-/var/log/aurora-whole-disk-auto.log}"
ETC_DIR="${AURORA_AUTO_ETC_DIR:-/etc/aurora}"
SYSTEMD_DIR="${AURORA_AUTO_SYSTEMD_DIR:-/etc/systemd/system}"
SYSCTL_DIR="${AURORA_AUTO_SYSCTL_DIR:-/etc/sysctl.d}"
SYSTEM_CONF_DIR="${AURORA_AUTO_SYSTEM_CONF_DIR:-/etc/systemd/system.conf.d}"
SBIN_DIR="${AURORA_AUTO_SBIN_DIR:-/usr/local/sbin}"
WHOLE_DISK_BIN="${AURORA_AUTO_WHOLE_DISK_BIN:-/usr/bin/aurora-whole-disk}"
WHOLE_DISK_PY="${AURORA_AUTO_WHOLE_DISK_PY:-/usr/lib/aurora-whole-disk/aurora_whole_disk.py}"
REBOOT_DELAY="${AURORA_AUTO_REBOOT_DELAY:-10}"
LOCK_FILE="${AURORA_AUTO_LOCK_FILE:-}"
if [[ -z "$LOCK_FILE" ]]; then
    if [[ "${AURORA_AUTO_SKIP_SUDO:-0}" == "1" ]]; then
        LOCK_FILE="${STATE_DIR}.lock"
    else
        LOCK_FILE="/run/aurora-whole-disk-auto.lock"
    fi
fi
PYTHON_BIN="${AURORA_AUTO_PYTHON:-}"
if [[ -z "$PYTHON_BIN" ]]; then
    if [[ -x /usr/bin/python3 ]]; then
        PYTHON_BIN="/usr/bin/python3"
    else
        PYTHON_BIN="python3"
    fi
fi

GROWFS_ROOT_DROPIN="${SYSTEMD_DIR}/systemd-growfs-root.service.d/99-aurora-whole-disk-defer.conf"
GROWFS_AT_DROPIN="${SYSTEMD_DIR}/systemd-growfs@.service.d/99-aurora-whole-disk-defer.conf"
MOVE_NODISCARD_DROPIN="${SYSTEMD_DIR}/aurora-whole-disk-move.service.d/99-zz-aurora-whole-disk-nodiscard.conf"
SYSCTL_DROPIN="${SYSCTL_DIR}/99-zz-aurora-whole-disk-no-hung-panic.conf"
SYSCTL_PENDING_FLAG="${STATE_DIR}/sysctl-restore-pending"
WATCHDOG_DROPIN="${SYSTEM_CONF_DIR}/99-zz-aurora-whole-disk-watchdog.conf"

# Defer creating/appending to LOG_FILE until after fail-closed prechecks pass
# so refusing with missing/invalid removed.json truly makes zero mutations.
LOG_ENABLED=0

log() {
    local ts msg
    ts="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo unknown)"
    msg="[$ts] $*"
    printf '%s\n' "$msg"
    if (( LOG_ENABLED == 1 )) && [[ "$MODE" != "status" && "$MODE" != "dry-run" ]]; then
        mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
        printf '%s\n' "$msg" >> "$LOG_FILE" 2>/dev/null || true
    fi
}

acquire_lock() {
    if ! command -v flock >/dev/null 2>&1; then
        echo "ERROR: flock is required for safe mutual exclusion; aborting." >&2
        exit 1
    fi
    mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || true
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        echo "ERROR: Another instance of 3-FINISH-IN-FEDORA.sh (or auto-finalizer) is already running (lock: $LOCK_FILE)." >&2
        exit 1
    fi
}

mirror_log_to_usb() {
    [[ "${AURORA_AUTO_SKIP_USB_MIRROR:-0}" == "1" ]] && return 0
    if [[ -d "$USB_LOGS_DIR" && -w "$USB_LOGS_DIR" && -f "$LOG_FILE" ]]; then
        local ts dst
        ts="$(date '+%Y%m%d-%H%M%S' 2>/dev/null || echo latest)"
        dst="$USB_LOGS_DIR/fedora-finish-${ts}.log"
        if cp "$LOG_FILE" "$dst" 2>/dev/null; then
            sync 2>/dev/null || true
            log "Mirrored log to USB: $dst"
        else
            log "WARNING: Could not mirror log to USB ($dst); local log retained at $LOG_FILE"
        fi
    fi
}

read_sysctl_int() {
    local key="$1" out=""
    out="$(sysctl -n "$key" 2>/dev/null)" || return 1
    out="${out%$'\n'}"
    [[ "$out" =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$out"
}

swap_is_absent_from_proc() {
    local swap_ere="$1" rc=0
    [[ -r "$SWAPS_FILE" ]] || return 1
    grep -Eq "^${swap_ere}[[:space:]]" "$SWAPS_FILE" 2>/dev/null || rc=$?
    (( rc == 1 ))
}

remove_temp_boot_overrides() {
    local rc=0 need_sysctl_reload=0
    if [[ -e "$GROWFS_ROOT_DROPIN" ]]; then
        rm -f "$GROWFS_ROOT_DROPIN" || rc=1
        [[ ! -e "$GROWFS_ROOT_DROPIN" ]] || rc=1
    fi
    if [[ -e "$GROWFS_AT_DROPIN" ]]; then
        rm -f "$GROWFS_AT_DROPIN" || rc=1
        [[ ! -e "$GROWFS_AT_DROPIN" ]] || rc=1
    fi
    rmdir "${SYSTEMD_DIR}/systemd-growfs-root.service.d" 2>/dev/null || true
    rmdir "${SYSTEMD_DIR}/systemd-growfs@.service.d" 2>/dev/null || true
    if [[ -e "$MOVE_NODISCARD_DROPIN" ]]; then
        rm -f "$MOVE_NODISCARD_DROPIN" || rc=1
        [[ ! -e "$MOVE_NODISCARD_DROPIN" ]] || rc=1
    fi
    rmdir "${SYSTEMD_DIR}/aurora-whole-disk-move.service.d" 2>/dev/null || true
    if [[ -e "$SYSCTL_DROPIN" ]]; then
        rm -f "$SYSCTL_DROPIN" || rc=1
        [[ ! -e "$SYSCTL_DROPIN" ]] || rc=1
        need_sysctl_reload=1
    fi
    if [[ -e "$SYSCTL_PENDING_FLAG" ]]; then
        need_sysctl_reload=1
    fi
    if [[ -e "$WATCHDOG_DROPIN" ]]; then
        rm -f "$WATCHDOG_DROPIN" || rc=1
        [[ ! -e "$WATCHDOG_DROPIN" ]] || rc=1
    fi
    if (( need_sysctl_reload == 1 )); then
        if ! command -v sysctl >/dev/null 2>&1; then
            log "ERROR: sysctl command unavailable; cannot restore kernel.hung_task_panic."
            rc=1
        elif ! sysctl --system >> "$LOG_FILE" 2>&1; then
            log "ERROR: sysctl --system failed while restoring defaults."
            rc=1
        else
            local expected_hung="" cur_hung=""
            if [[ -r "$SYSCTL_PENDING_FLAG" ]]; then
                expected_hung="$(tr -d '[:space:]' < "$SYSCTL_PENDING_FLAG" 2>/dev/null || true)"
            fi
            if ! [[ "$expected_hung" =~ ^[0-9]+$ ]]; then
                log "ERROR: $SYSCTL_PENDING_FLAG is missing a numeric original kernel.hung_task_panic value; cannot verify restore."
                rc=1
            else
                cur_hung="$(read_sysctl_int kernel.hung_task_panic || true)"
                if ! [[ "$cur_hung" =~ ^[0-9]+$ ]] || [[ "$cur_hung" != "$expected_hung" ]]; then
                    sysctl -w "kernel.hung_task_panic=$expected_hung" >> "$LOG_FILE" 2>&1 || true
                    cur_hung="$(read_sysctl_int kernel.hung_task_panic || true)"
                    if ! [[ "$cur_hung" =~ ^[0-9]+$ ]] || [[ "$cur_hung" != "$expected_hung" ]]; then
                        log "ERROR: Live kernel.hung_task_panic='${cur_hung:-unreadable}' does not match original $expected_hung after sysctl restore."
                        rc=1
                    fi
                fi
            fi
            if (( rc == 0 )); then
                rm -f "$SYSCTL_PENDING_FLAG" 2>/dev/null || true
            fi
        fi
    fi
    if command -v systemctl >/dev/null 2>&1; then
        if ! systemctl daemon-reload >/dev/null 2>&1; then
            log "ERROR: systemctl daemon-reload failed after removing temporary overrides."
            rc=1
        fi
    fi
    return "$rc"
}

find_esp() {
    if [[ -n "${AURORA_AUTO_ESP:-}" ]]; then
        printf '%s\n' "$AURORA_AUTO_ESP"
        return 0
    fi
    local cand
    for cand in /boot/efi /boot /efi; do
        if [[ -f "$cand/aurora/whole-disk/removed.json" || -f "$cand/aurora/whole-disk/claimed.json" ]]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    for cand in /boot/efi /efi /boot; do
        if [[ -d "$cand" ]]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

resolve_verified_esp() {
    if [[ -n "${AURORA_AUTO_ESP:-}" ]]; then
        [[ -d "$AURORA_AUTO_ESP" ]] || return 1
        if [[ "${AURORA_AUTO_REQUIRE_ESP_MOUNT:-0}" == "1" ]]; then
            command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$AURORA_AUTO_ESP" || return 1
        fi
        printf '%s\n' "$AURORA_AUTO_ESP"
        return 0
    fi
    if [[ -f "$WHOLE_DISK_PY" && -d /proc/device-tree/chosen ]] && grep -q "def esp_mount(" "$WHOLE_DISK_PY" 2>/dev/null; then
        local resolved=""
        resolved="$("$PYTHON_BIN" -I -B - "$WHOLE_DISK_PY" <<'PY' 2>/dev/null
import importlib.util, sys
spec = importlib.util.spec_from_file_location("aurora_whole_disk", sys.argv[1])
wd = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wd)
chosen = wd.read_chosen("/proc/device-tree/chosen")
print(wd.esp_mount(chosen["esp"]))
PY
)" || return 1
        [[ -n "$resolved" && -d "$resolved" ]] || return 1
        printf '%s\n' "$resolved"
        return 0
    fi
    return 1
}

classify_esp_state() {
    local esp="$1"
    local exp_esp="${2:-${AURORA_AUTO_EXPECTED_ESP_UUID:-}}"
    local exp_rem="${3:-}"
    local use_fw="1"
    [[ -n "${AURORA_AUTO_ESP:-}" ]] && use_fw="0"
    "$PYTHON_BIN" -I -B - "$esp" "$WHOLE_DISK_PY" "$use_fw" "$exp_esp" "$exp_rem" <<'PY'
import importlib.util, json, os, sys, uuid

esp, py_path, use_fw, exp_esp, exp_rem = sys.argv[1:6]
ZERO = "00000000-0000-0000-0000-000000000000"
VALID_INTERMEDIATE = {
    "moving", "moving-stub", "moved-stub", "moving-esp", "moved-esp",
    "moving-boot", "moved-boot", "moving-root", "moved-root",
    "root-shrinking", "root-shrunk", "root-adding", "root-added",
    "root-removed", "grown",
}

def lstat_exists(path):
    try:
        os.lstat(path)
        return True
    except FileNotFoundError:
        return False
    except OSError:
        print("INVALID_ESP_IO")
        sys.exit(0)

def canon_uuid(val):
    if not isinstance(val, str) or len(val.encode("utf-8")) != 36:
        return None
    try:
        u = str(uuid.UUID(val)).upper()
    except ValueError:
        return None
    if u != val.upper() or u == ZERO:
        return None
    return u

def pos_int(val, allow_zero=False):
    if type(val) is not int:
        return False
    return val >= 0 if allow_zero else val > 0

fw_esp = None
if use_fw == "1" and os.path.isfile(py_path) and os.path.isdir("/proc/device-tree/chosen"):
    try:
        spec = importlib.util.spec_from_file_location("aurora_whole_disk", py_path)
        wd = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(wd)
        fw_esp = canon_uuid(wd.read_chosen("/proc/device-tree/chosen")["esp"])
    except Exception:
        print("INVALID_ESP")
        sys.exit(0)

if exp_esp:
    exp_esp = canon_uuid(exp_esp)
    if not exp_esp or (fw_esp and exp_esp != fw_esp):
        print("INVALID_ESP")
        sys.exit(0)
else:
    exp_esp = fw_esp

if exp_rem:
    exp_rem = canon_uuid(exp_rem)
    if not exp_rem:
        print("INVALID_STATE")
        sys.exit(0)

base = os.path.join(esp, "aurora", "whole-disk")
grow_p = os.path.join(base, "grow-luks.json")
rem_p = os.path.join(base, "removed.json")
clm_p = os.path.join(base, "claimed.json")

if lstat_exists(grow_p):
    print("GROW_PENDING")
    sys.exit(0)

rem_exists = lstat_exists(rem_p)
clm_exists = lstat_exists(clm_p)

rem_obj = None
if rem_exists:
    try:
        with open(rem_p, "r", encoding="utf-8") as f:
            rem_obj = json.load(f)
    except Exception:
        print("INVALID_REMOVED")
        sys.exit(0)
    if not isinstance(rem_obj, dict) or type(rem_obj.get("schema")) is not int or rem_obj["schema"] != 1:
        print("INVALID_REMOVED")
        sys.exit(0)
    if rem_obj.get("phase") != "removed":
        print("INVALID_REMOVED")
        sys.exit(0)
    r_esp = canon_uuid(rem_obj.get("espUUID"))
    r_part = canon_uuid(rem_obj.get("removedPartitionUUID"))
    r_cont = canon_uuid(rem_obj.get("removedContainerUUID"))
    r_store = canon_uuid(rem_obj.get("installationStoreUUID"))
    if not (r_esp and r_part and r_cont and r_store):
        print("INVALID_REMOVED")
        sys.exit(0)
    if not (pos_int(rem_obj.get("removedOffset"), True) and pos_int(rem_obj.get("removedSize"))
            and pos_int(rem_obj.get("freeOffset"), True) and pos_int(rem_obj.get("freeSize"))):
        print("INVALID_REMOVED")
        sys.exit(0)
    if (exp_esp and r_esp != exp_esp) or (exp_rem and r_part != exp_rem):
        print("INVALID_REMOVED")
        sys.exit(0)

clm_obj = None
if clm_exists:
    try:
        with open(clm_p, "r", encoding="utf-8") as f:
            clm_obj = json.load(f)
    except Exception:
        print("INVALID_CLAIMED")
        sys.exit(0)
    if not isinstance(clm_obj, dict) or type(clm_obj.get("schema")) is not int or clm_obj["schema"] != 1:
        print("INVALID_CLAIMED")
        sys.exit(0)
    c_phase = clm_obj.get("phase")
    if not isinstance(c_phase, str) or (c_phase != "claimed" and c_phase not in VALID_INTERMEDIATE):
        print("INVALID_CLAIMED")
        sys.exit(0)
    c_esp = canon_uuid(clm_obj.get("espUUID"))
    c_part = canon_uuid(clm_obj.get("removedPartitionUUID"))
    if not (c_esp and c_part):
        print("INVALID_CLAIMED")
        sys.exit(0)
    if (exp_esp and c_esp != exp_esp) or (exp_rem and c_part != exp_rem):
        print("INVALID_CLAIMED")
        sys.exit(0)
    if c_phase == "claimed":
        c_claimed_uuid = canon_uuid(clm_obj.get("claimedPartitionUUID"))
        c_node = clm_obj.get("claimedNode")
        c_size = clm_obj.get("claimedSize")
        c_layout = clm_obj.get("layout")
        if (not c_claimed_uuid
                or c_claimed_uuid in (c_esp, c_part)
                or not isinstance(c_node, str) or not c_node.startswith("/dev/")
                or len(c_node) <= 5 or "\x00" in c_node or "\n" in c_node or "\r" in c_node
                or not pos_int(c_size)):
            print("INVALID_CLAIMED")
            sys.exit(0)
        if c_layout is not None and (not isinstance(c_layout, str) or c_layout not in {"one-root", "two-devices", "initramfs"}):
            print("INVALID_CLAIMED")
            sys.exit(0)

if not rem_exists and not clm_exists:
    print("PRE_REMOVAL")
elif rem_exists and not clm_exists:
    print("REMOVED")
elif not rem_exists and clm_exists:
    if clm_obj["phase"] == "claimed":
        print("CLAIMED")
    else:
        print("INCOMPLETE_CLAIMED")
else:
    if (clm_obj["phase"] == "claimed"
            or canon_uuid(clm_obj["espUUID"]) != canon_uuid(rem_obj["espUUID"])
            or canon_uuid(clm_obj["removedPartitionUUID"]) != canon_uuid(rem_obj["removedPartitionUUID"])):
        print("CONFLICTING")
    elif clm_obj["phase"] == "root-shrunk":
        print("ROOT_SHRUNK")
    else:
        print("IN_PROGRESS")
PY
}

read_completed_managed_swap() {
    local file="$STATE_DIR/completed.json"
    [[ -r "$file" ]] || return 1
    "$PYTHON_BIN" -B - "$file" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        obj = json.load(f)
except Exception:
    sys.exit(1)
if not isinstance(obj, dict) or obj.get("status") != "completed":
    sys.exit(1)
ms = obj.get("managedSwap")
if ms is False:
    print("false")
elif ms is True:
    print("true")
else:
    print("unknown")
PY
}

read_json_field() {
    local file="$1" key="$2"
    [[ -r "$file" ]] || return 1
    "$PYTHON_BIN" -B - "$file" "$key" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        obj = json.load(f)
except Exception:
    sys.exit(1)
val = obj.get(sys.argv[2])
if val is None:
    sys.exit(1)
print(val)
PY
}

verify_swapfile_valid() {
    local swapfile="$1" expected_bytes="${2:-0}" actual_bytes=0 blkid_bin="" fs_type=""
    [[ -f "$swapfile" && ! -L "$swapfile" ]] || return 1
    actual_bytes="$(stat -c %s "$swapfile" 2>/dev/null || echo 0)"
    if ! [[ "$actual_bytes" =~ ^[0-9]+$ ]] || (( actual_bytes <= 0 )); then
        return 1
    fi
    if [[ "$expected_bytes" =~ ^[0-9]+$ ]] && (( expected_bytes > 0 && actual_bytes < expected_bytes )); then
        return 1
    fi
    if command -v blkid >/dev/null 2>&1; then
        blkid_bin="blkid"
    elif [[ -x /usr/sbin/blkid ]]; then
        blkid_bin="/usr/sbin/blkid"
    fi
    if [[ -n "$blkid_bin" ]]; then
        fs_type="$("$blkid_bin" -p -o value -s TYPE "$swapfile" 2>/dev/null || true)"
        [[ "$fs_type" == "swap" ]]
        return $?
    fi
    "$PYTHON_BIN" -B - "$swapfile" <<'PY'
import os, struct, sys
ps = os.sysconf("SC_PAGE_SIZE")
with open(sys.argv[1], "rb") as f:
    hdr = f.read(ps)
if len(hdr) < ps or hdr[ps - 10:ps] != b"SWAPSPACE2":
    sys.exit(1)
ver, last_page = struct.unpack("<II", hdr[1024:1032])
sys.exit(0 if ver == 1 and last_page >= 1 else 1)
PY
}

restore_fstab_swap_entry() {
    local swapfile="$1"
    local swap_ere active_cnt="" tag_cnt="" rc=0
    local tag="# aurora-whole-disk-disabled:"
    swap_ere="$(escape_ere "$swapfile")"
    if [[ ! -f "$FSTAB" || ! -r "$FSTAB" ]]; then
        log "ERROR: $FSTAB is missing or unreadable; cannot restore $swapfile entry."
        return 1
    fi
    active_cnt="$(grep -Ec "^[[:space:]]*${swap_ere}[[:space:]]" "$FSTAB" 2>/dev/null)" || rc=$?
    if (( rc > 1 )); then
        log "ERROR: Failed to read $FSTAB while checking $swapfile entries (grep rc=$rc)."
        return 1
    fi
    active_cnt="${active_cnt:-0}"
    if (( active_cnt == 1 )); then
        log "$swapfile entry is already active in $FSTAB"
        return 0
    elif (( active_cnt > 1 )); then
        log "ERROR: Multiple active $swapfile entries ($active_cnt) found in $FSTAB."
        return 1
    fi
    rc=0
    tag_cnt="$(grep -Ec "^[[:space:]]*${tag}[[:space:]]*${swap_ere}[[:space:]]" "$FSTAB" 2>/dev/null)" || rc=$?
    if (( rc > 1 )); then
        log "ERROR: Failed to read $FSTAB while searching tagged $swapfile entry (grep rc=$rc)."
        return 1
    fi
    tag_cnt="${tag_cnt:-0}"
    if (( tag_cnt > 1 )); then
        log "ERROR: Multiple tagged disabled $swapfile entries ($tag_cnt) found in $FSTAB."
        return 1
    elif (( tag_cnt == 1 )); then
        log "Re-enabling $swapfile in $FSTAB"
        if ! sed -i -E "s|^([[:space:]]*)${tag}[[:space:]]*(${swap_ere}[[:space:]])|\1\2|" "$FSTAB"; then
            log "ERROR: Failed to uncomment $swapfile in $FSTAB."
            return 1
        fi
        if command -v restorecon >/dev/null 2>&1; then
            restorecon -v "$FSTAB" >> "$LOG_FILE" 2>&1 || true
        fi
    elif [[ -s "$STATE_DIR/fstab.pre-reclaim" ]] && grep -Eq "^[[:space:]]*${swap_ere}[[:space:]]" "$STATE_DIR/fstab.pre-reclaim"; then
        if [[ -z "${FSTAB_BACKUP_SHA256:-}" ]] || ! command -v sha256sum >/dev/null 2>&1; then
            log "ERROR: Cannot verify $STATE_DIR/fstab.pre-reclaim digest (missing SHA-256); refusing unverified backup."
            return 1
        fi
        local got_sha=""
        got_sha="$(sha256sum "$STATE_DIR/fstab.pre-reclaim" | awk '{print $1}')"
        if [[ "$got_sha" != "$FSTAB_BACKUP_SHA256" ]]; then
            log "ERROR: $STATE_DIR/fstab.pre-reclaim checksum mismatch; refusing unverified backup."
            return 1
        fi
        local saved_line="" tmp_fstab=""
        saved_line="$(grep -Em1 "^[[:space:]]*${swap_ere}[[:space:]]" "$STATE_DIR/fstab.pre-reclaim")"
        log "Re-adding saved $swapfile entry to $FSTAB from verified backup"
        tmp_fstab="${FSTAB}.aurora-restore.$$"
        if ! cp -p "$FSTAB" "$tmp_fstab"; then
            rm -f "$tmp_fstab" 2>/dev/null || true
            log "ERROR: Failed to stage candidate fstab $tmp_fstab."
            return 1
        fi
        if ! "$PYTHON_BIN" -B - "$tmp_fstab" "$saved_line" <<'PY'
import sys
path, line = sys.argv[1], sys.argv[2]
with open(path, "rb") as f:
    data = f.read()
if data and not data.endswith(b"\n"):
    data += b"\n"
data += (line + "\n").encode("utf-8")
with open(path, "wb") as f:
    f.write(data)
PY
        then
            rm -f "$tmp_fstab" 2>/dev/null || true
            log "ERROR: Failed to build candidate fstab $tmp_fstab."
            return 1
        fi
        rc=0
        active_cnt="$(grep -Ec "^[[:space:]]*${swap_ere}[[:space:]]" "$tmp_fstab" 2>/dev/null)" || rc=$?
        if (( rc != 0 )) || [[ "$active_cnt" != "1" ]]; then
            rm -f "$tmp_fstab" 2>/dev/null || true
            log "ERROR: Candidate $tmp_fstab did not have strictly 1 active $swapfile entry (got ${active_cnt:-0}, rc=$rc)."
            return 1
        fi
        if ! mv -f "$tmp_fstab" "$FSTAB"; then
            rm -f "$tmp_fstab" 2>/dev/null || true
            log "ERROR: Failed to atomically replace $FSTAB."
            return 1
        fi
        if command -v restorecon >/dev/null 2>&1; then
            restorecon -v "$FSTAB" >> "$LOG_FILE" 2>&1 || true
        fi
    else
        log "ERROR: No Step-3 tagged disabled $swapfile entry in $FSTAB and no verified backup line available."
        return 1
    fi
    rc=0
    active_cnt="$(grep -Ec "^[[:space:]]*${swap_ere}[[:space:]]" "$FSTAB" 2>/dev/null)" || rc=$?
    if (( rc != 0 )) || [[ "$active_cnt" != "1" ]]; then
        log "ERROR: Expected exactly 1 active $swapfile entry in $FSTAB after restore (got ${active_cnt:-0}, rc=$rc)."
        return 1
    fi
    return 0
}

run_whole_disk_plan() {
    if [[ ! -x "$WHOLE_DISK_BIN" || ! -f "$WHOLE_DISK_PY" ]]; then
        echo "ERROR: aurora-whole-disk is not installed ($WHOLE_DISK_BIN / $WHOLE_DISK_PY)." >&2
        return 1
    fi
    # Invoke Python directly with -I -B so isolated mode (-I) does not ignore
    # PYTHONDONTWRITEBYTECODE and write .pyc files under /usr/lib/aurora-whole-disk/.
    if grep -q "def main(" "$WHOLE_DISK_PY" 2>/dev/null; then
        env AURORA_WHOLE_DISK_EXPERIMENTAL=1 "$PYTHON_BIN" -I -B "$WHOLE_DISK_PY" plan
    else
        env PYTHONDONTWRITEBYTECODE=1 AURORA_WHOLE_DISK_EXPERIMENTAL=1 "$WHOLE_DISK_BIN" plan
    fi
}

is_already_armed() {
    [[ -f "$STATE_DIR/state.env" || \
       -f "$SYSCTL_PENDING_FLAG" || \
       -f "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" || \
       -f "$GROWFS_ROOT_DROPIN" || \
       -f "$GROWFS_AT_DROPIN" || \
       -f "$MOVE_NODISCARD_DROPIN" || \
       -f "$SYSCTL_DROPIN" || \
       -f "$WATCHDOG_DROPIN" ]]
}

compute_swap_size_spec() {
    local bytes="$1"
    if (( bytes > 0 && bytes % 1073741824 == 0 )); then
        printf '%dg\n' "$(( bytes / 1073741824 ))"
    elif (( bytes > 0 && bytes % 1048576 == 0 )); then
        printf '%dm\n' "$(( bytes / 1048576 ))"
    elif (( bytes > 0 && bytes % 1024 == 0 )); then
        printf '%dk\n' "$(( bytes / 1024 ))"
    else
        printf '%d\n' "$bytes"
    fi
}

root_swap_entries() {
    local root_src="" line path kind dev
    if command -v findmnt >/dev/null 2>&1; then
        root_src="$(findmnt -n -o SOURCE --target "$ROOT_MNT" 2>/dev/null || true)"
        root_src="${root_src%%\[*}"
        if [[ -n "$root_src" && -e "$root_src" ]]; then
            root_src="$(realpath "$root_src" 2>/dev/null || printf '%s' "$root_src")"
        fi
    fi
    if [[ ! -f "$SWAPS_FILE" || ! -r "$SWAPS_FILE" ]]; then
        echo "ERROR: Cannot read swap inventory ($SWAPS_FILE)." >&2
        return 1
    fi
    local raw_swaps=""
    if ! raw_swaps="$(cat "$SWAPS_FILE" 2>/dev/null)"; then
        echo "ERROR: Failed reading swap inventory ($SWAPS_FILE)." >&2
        return 1
    fi
    while IFS= read -r line; do
        [[ "$line" == Filename* || -z "$line" ]] && continue
        path="${line%%[[:space:]]*}"
        kind="$(awk '{print $2}' <<< "$line")"
        if [[ "$path" == "$SWAPFILE" ]]; then
            printf '%s\n' "$path"
            continue
        fi
        if [[ "$kind" == "file" && -n "$root_src" && -e "$path" ]]; then
            dev="$(findmnt -n -o SOURCE --target "$path" 2>/dev/null || true)"
            dev="${dev%%\[*}"
            [[ -n "$dev" && -e "$dev" ]] && dev="$(realpath "$dev" 2>/dev/null || printf '%s' "$dev")"
            if [[ "$dev" == "$root_src" ]]; then
                printf '%s\n' "$path"
            fi
        fi
    done <<< "$raw_swaps"
}

escape_ere() {
    printf '%s' "$1" | sed 's/[.[\\*^$+?(){}|]/\\&/g'
}

show_status() {
    local esp="" esp_verified=0
    if esp="$(resolve_verified_esp 2>/dev/null)"; then
        esp_verified=1
    else
        esp="$(find_esp || true)"
    fi
    echo "================================================================"
    echo "  J715 Whole-Disk Step 3 Status (Read-Only)"
    echo "================================================================"
    if (( esp_verified == 1 )); then
        echo "ESP path:        $esp"
    elif [[ -n "$esp" ]]; then
        echo "ESP path:        $esp (UNVERIFIED fallback — run with sudo for firmware-verified ESP)"
    else
        echo "ESP path:        unknown"
    fi
    if [[ -n "$esp" ]]; then
        local esp_note=""
        (( esp_verified == 0 )) && esp_note=" [unverified fallback mount]"
        if [[ -r "$esp/aurora/whole-disk/removed.json" ]]; then
            echo "removed.json:    PRESENT (phase=$(read_json_field "$esp/aurora/whole-disk/removed.json" phase || echo invalid))${esp_note}"
        elif [[ -d "$esp" && ! -r "$esp" ]]; then
            echo "removed.json:    unreadable without root (run with sudo for full ESP inspection)"
        else
            echo "removed.json:    absent (Step 2 in 1TR has not removed macOS yet, or claim already finished)${esp_note}"
        fi
        if [[ -r "$esp/aurora/whole-disk/claimed.json" ]]; then
            echo "claimed.json:    PRESENT (phase=$(read_json_field "$esp/aurora/whole-disk/claimed.json" phase || echo invalid))${esp_note}"
        elif [[ -d "$esp" && -r "$esp" ]]; then
            echo "claimed.json:    absent${esp_note}"
        fi
    fi
    echo "Experimental:    $([[ -f "$ETC_DIR/whole-disk-experimental" ]] && echo ENABLED || echo disabled)"
    echo "Swapfile:        $([[ -e "$SWAPFILE" ]] && stat -c 'present (%s bytes)' "$SWAPFILE" 2>/dev/null || echo absent)"
    if [[ -r "$FSTAB" ]]; then
        local swap_ere
        swap_ere="$(escape_ere "$SWAPFILE")"
        if grep -Eq "^[[:space:]]*${swap_ere}[[:space:]]" "$FSTAB"; then
            echo "fstab swap:      active entry"
        elif grep -Eq "^[[:space:]]*# aurora-whole-disk-disabled:[[:space:]]*${swap_ere}[[:space:]]" "$FSTAB" || grep -Eq "^[[:space:]]*#[[:space:]]*${swap_ere}[[:space:]]" "$FSTAB"; then
            echo "fstab swap:      commented out"
        else
            echo "fstab swap:      not listed"
        fi
    fi
    local active_swaps=""
    if active_swaps="$(root_swap_entries 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$//')"; then
        echo "Active root swap: ${active_swaps:-none}"
    else
        echo "Active root swap: unknown ($SWAPS_FILE unreadable)"
    fi
    local auto_state="none"
    if [[ -d "$STATE_DIR" && ( ! -r "$STATE_DIR" || ! -x "$STATE_DIR" ) ]]; then
        auto_state="unreadable without root (run with sudo to inspect $STATE_DIR)"
    elif [[ -f "$STATE_DIR/state.env" ]]; then
        auto_state="ACTIVE"
    elif [[ -f "$STATE_DIR/completed.json" ]]; then
        auto_state="COMPLETED"
    fi
    echo "Auto state dir:  $auto_state"
    echo "Temp overrides:  growfs=$([[ -f "$GROWFS_ROOT_DROPIN" || -f "$GROWFS_AT_DROPIN" ]] && echo ACTIVE || echo absent) nodiscard=$([[ -f "$MOVE_NODISCARD_DROPIN" ]] && echo ACTIVE || echo absent) sysctl=$([[ -f "$SYSCTL_DROPIN" ]] && echo ACTIVE || echo absent) watchdog=$([[ -f "$WATCHDOG_DROPIN" ]] && echo ACTIVE || echo absent)"
    if command -v systemctl >/dev/null 2>&1; then
        local u u_state u_rc
        for u in aurora-whole-disk-move.service aurora-whole-disk-claim.service aurora-j715-whole-disk-auto.service; do
            u_rc=0
            u_state="$(systemctl is-enabled "$u" 2>&1)" || u_rc=$?
            u_state="${u_state%%$'\n'*}"
            case "$u_state" in
                enabled|enabled-runtime|linked|linked-runtime|alias|masked|masked-runtime|static|indirect|disabled|generated|transient)
                    ;;
                *"No such file or directory"*|*"not found"*|*"does not exist"*)
                    u_state="not-installed"
                    ;;
                *)
                    if [[ ! -e "$SYSTEMD_DIR/$u" && ! -e "/usr/lib/systemd/system/$u" && ! -e "/lib/systemd/system/$u" ]]; then
                        u_state="not-installed"
                    elif (( u_rc != 0 )); then
                        u_state="unknown (systemd unavailable)"
                    else
                        u_state="${u_state:-unknown}"
                    fi
                    ;;
            esac
            printf 'Unit %-38s %s\n' "$u:" "$u_state"
        done
    fi
    if command -v btrfs >/dev/null 2>&1; then
        echo "--- Btrfs filesystem df ($ROOT_MNT) ---"
        btrfs filesystem df "$ROOT_MNT" 2>&1 || true
    fi
}

query_unit_enabled() {
    local unit="$1" out="" rc=0
    out="$(systemctl is-enabled "$unit" 2>/dev/null)" || rc=$?
    out="${out%%$'\n'*}"
    case "$out" in
        enabled)
            echo "1"
            return 0
            ;;
        enabled-runtime)
            log "ERROR: Unit $unit is runtime-enabled (enabled-runtime); disable or enable it persistently before running Step 3." >&2
            return 1
            ;;
        disabled|static|indirect|linked|linked-runtime|masked|masked-runtime|generated|transient)
            echo "0"
            return 0
            ;;
        *)
            log "ERROR: Could not determine prior enabled state of $unit (output='${out:-empty}', rc=$rc); refusing to arm." >&2
            return 1
            ;;
    esac
}

restore_swap_explicit() {
    local esp="" esp_state=""
    if ! esp="$(resolve_verified_esp)"; then
        echo "ERROR: Could not verify mounted EFI System Partition; refusing to disarm services or restore swapfile." >&2
        return 1
    fi
    # Fail closed unless systemctl is available AND every migration worker
    # explicitly reports an idle state (`inactive` or `failed`) (R3-02).
    if ! command -v systemctl >/dev/null 2>&1; then
        echo "ERROR: systemctl is unavailable; cannot confirm whole-disk workers are idle. Refusing to disarm or restore swapfile." >&2
        return 1
    fi
    local u active=""
    for u in aurora-whole-disk-move.service aurora-whole-disk-claim.service aurora-whole-disk-grow-luks.service; do
        if ! active="$(systemctl show -p ActiveState --value "$u" 2>/dev/null)" || [[ -z "$active" ]]; then
            echo "ERROR: Could not query systemd ActiveState for $u (unknown/unavailable). Refusing to disarm or restore swapfile." >&2
            return 1
        fi
        case "$active" in
            inactive|failed) ;;
            *)
                echo "ERROR: Whole-disk worker $u is not idle (ActiveState='$active'). Do NOT restore swapfile or disarm while active/unknown." >&2
                return 1
                ;;
        esac
    done

    local has_state_env=0
    local size_spec="24g"
    local expected_bytes="0"
    local had_fstab="0"
    local state_was_removed="0"
    local state_was_active="0"
    local need_swap_restore=0
    local state_move_was_enabled=0
    local state_claim_was_enabled=0
    local state_created_exp=0
    local state_exp_esp=""
    local state_exp_rem=""
    local swap_ere_check
    swap_ere_check="$(escape_ere "$SWAPFILE")"
    local has_step3_fstab_tag=0 has_step3_artifacts=0
    if [[ -r "$FSTAB" ]] && grep -Eq "^[[:space:]]*# aurora-whole-disk-disabled:[[:space:]]*${swap_ere_check}[[:space:]]" "$FSTAB"; then
        has_step3_fstab_tag=1
    fi
    if is_already_armed || [[ -f "$SBIN_DIR/aurora-j715-whole-disk-auto.sh" ]]; then
        has_step3_artifacts=1
    fi
    if [[ -r "$STATE_DIR/state.env" ]]; then
        has_state_env=1
        # shellcheck source=/dev/null
        source "$STATE_DIR/state.env"
        size_spec="${SWAP_SIZE_SPEC:-24g}"
        expected_bytes="${SWAP_SIZE_BYTES:-0}"
        had_fstab="${SWAP_HAD_FSTAB_ENTRY:-0}"
        state_was_removed="${SWAP_WAS_REMOVED:-0}"
        state_was_active="${SWAP_WAS_ACTIVE_ORIG:-0}"
        state_move_was_enabled="${MOVE_WAS_ENABLED:-0}"
        state_claim_was_enabled="${CLAIM_WAS_ENABLED:-0}"
        state_created_exp="${CREATED_EXP_FLAG:-0}"
        state_exp_esp="${EXPECTED_ESP_UUID:-}"
        state_exp_rem="${EXPECTED_REMOVED_UUID:-}"
        if [[ "$state_was_removed" == "1" || "${SWAP_EXISTED_ORIG:-0}" == "1" || "$state_was_active" == "1" || "$had_fstab" == "1" ]]; then
            need_swap_restore=1
        fi
    elif (( has_step3_fstab_tag == 1 )); then
        need_swap_restore=1
        had_fstab="1"
        state_was_active="1"
    fi

    # Centralized fail-closed ESP receipt classification (R3-05, R3-13, R4-03).
    esp_state="$(classify_esp_state "$esp" "$state_exp_esp" "$state_exp_rem")"
    case "$esp_state" in
        PRE_REMOVAL)
            if is_already_armed; then
                echo "ERROR: ESP shows PRE_REMOVAL while armed migration state/overrides exist; refusing to disarm without valid removal/claim receipts." >&2
                return 1
            fi
            ;;
        CLAIMED)
            ;;
        REMOVED)
            # Confirm disk geometry is still strictly at stage=initial before disarming.
            if ! run_pre_swap_validation "$esp" >/dev/null; then
                echo "ERROR: Disk geometry is not confirmed at stage=initial; refusing to disarm or restore swapfile mid-migration." >&2
                return 1
            fi
            ;;
        ROOT_SHRUNK|IN_PROGRESS)
            echo "ERROR: Whole-disk migration is already in progress (esp_state=$esp_state). Do NOT restore swapfile mid-migration; inspect journalctl first." >&2
            return 1
            ;;
        GROW_PENDING)
            echo "ERROR: Whole-disk LUKS growth is pending ($esp/aurora/whole-disk/grow-luks.json). Do NOT restore swapfile mid-migration." >&2
            return 1
            ;;
        *)
            echo "ERROR: ESP whole-disk receipts are unreadable, malformed, or conflicting (esp_state=$esp_state). Refusing to disarm services or restore swapfile." >&2
            return 1
            ;;
    esac

    if (( has_state_env == 0 )) && [[ "$esp_state" == "CLAIMED" ]]; then
        local cm=""
        if cm="$(read_completed_managed_swap)"; then
            if [[ "$cm" == "false" ]]; then
                need_swap_restore=0
                had_fstab="0"
            fi
        fi
    fi

    # R6-04 + R7-01: Never strip protective boot overrides or return no-op during
    # REMOVED when state.env is missing if migration worker enablement is enabled,
    # runtime-enabled, or unverifiable (D-Bus/unknown error), or if
    # whole-disk-experimental exists.
    if [[ "$esp_state" == "REMOVED" ]] && (( has_state_env == 0 )); then
        local m_en="" c_en=""
        if ! m_en="$(query_unit_enabled aurora-whole-disk-move.service)" || \
           ! c_en="$(query_unit_enabled aurora-whole-disk-claim.service)" || \
           [[ "$m_en" != "0" || "$c_en" != "0" || -e "$ETC_DIR/whole-disk-experimental" ]]; then
            echo "ERROR: Whole-disk migration workers or experimental flag remain armed or unverifiable while $STATE_DIR/state.env is missing (ownership unknown); refusing to strip protective boot overrides." >&2
            return 1
        fi
    fi

    # R5-09: Require positive Step-3 recovery evidence before mutating swapfile,
    # services, or experimental flag; unarmed/completed cancel is a clean no-op.
    if (( has_state_env == 0 && has_step3_artifacts == 0 && has_step3_fstab_tag == 0 )); then
        echo "No Step 3 recovery state, Step-3 fstab marker, or Step-3 service artifacts found; nothing to restore or disarm."
        return 0
    fi

    LOG_ENABLED=1

    # Disarm unstarted or completed whole-disk services & temporary overrides,
    # honoring persisted ownership flags during pre-Boot-1 cancellation (R3-10, R3-11, R5-09).
    local disarm_rc=0
    if (( has_step3_artifacts == 1 )); then
        log "Disarming unstarted/completed whole-disk services and temporary overrides..."
        if [[ -e "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" ]]; then
            systemctl disable aurora-j715-whole-disk-auto.service >> "$LOG_FILE" 2>&1 || disarm_rc=1
        fi
        if [[ "$esp_state" == "CLAIMED" ]]; then
            systemctl disable aurora-whole-disk-move.service aurora-whole-disk-claim.service >> "$LOG_FILE" 2>&1 || disarm_rc=1
        elif (( has_state_env == 1 )); then
            if (( state_move_was_enabled == 0 )); then
                systemctl disable aurora-whole-disk-move.service >> "$LOG_FILE" 2>&1 || disarm_rc=1
            fi
            if (( state_claim_was_enabled == 0 )); then
                systemctl disable aurora-whole-disk-claim.service >> "$LOG_FILE" 2>&1 || disarm_rc=1
            fi
        fi
        if [[ "$esp_state" == "CLAIMED" ]] || (( has_state_env == 1 && state_created_exp == 1 )); then
            if [[ -e "$ETC_DIR/whole-disk-experimental" ]]; then
                rm -f "$ETC_DIR/whole-disk-experimental" || disarm_rc=1
                [[ ! -e "$ETC_DIR/whole-disk-experimental" ]] || disarm_rc=1
            fi
        fi
        for f in "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" "$SBIN_DIR/aurora-j715-whole-disk-auto.sh"; do
            if [[ -e "$f" ]]; then
                rm -f "$f" || disarm_rc=1
                [[ ! -e "$f" ]] || disarm_rc=1
            fi
        done
        if ! remove_temp_boot_overrides; then
            disarm_rc=1
        fi
    fi

    if (( need_swap_restore == 1 )); then
        local swap_ere created_by_us=0 swap_owned_by_step3=0
        swap_ere="$(escape_ere "$SWAPFILE")"
        if [[ "$state_was_removed" == "1" ]] || (( has_state_env == 0 && has_step3_fstab_tag == 1 )); then
            swap_owned_by_step3=1
        fi
        log "Running manual swapfile restore ($SWAPFILE, size=$size_spec)..."
        if [[ -L "$SWAPFILE" ]]; then
            log "ERROR: $SWAPFILE is a symlink; refusing to modify or delete it."
            return 1
        fi
        # 1. Verify/recreate swapfile and probe activation via swapon FIRST before editing /etc/fstab.
        if [[ ! -f "$SWAPS_FILE" || ! -r "$SWAPS_FILE" ]]; then
            log "ERROR: Cannot read $SWAPS_FILE while restoring $SWAPFILE."
            return 1
        fi
        local exp_swap_rc=0
        grep -Eq "^${swap_ere}[[:space:]]" "$SWAPS_FILE" 2>/dev/null || exp_swap_rc=$?
        if (( exp_swap_rc > 1 )); then
            log "ERROR: Failed to inspect $SWAPS_FILE while restoring $SWAPFILE (grep rc=$exp_swap_rc)."
            return 1
        fi
        if (( exp_swap_rc == 1 )); then
            if [[ -e "$SWAPFILE" ]] && ! verify_swapfile_valid "$SWAPFILE" "$expected_bytes"; then
                if (( swap_owned_by_step3 == 1 )); then
                    log "WARNING: Existing inactive swapfile $SWAPFILE is incomplete or invalid; removing and recreating..."
                    rm -f "$SWAPFILE" || return 1
                else
                    log "ERROR: Existing file $SWAPFILE is not a valid swapfile and was not removed by Step 3; refusing to delete unrecognized file."
                    return 1
                fi
            fi
            if [[ ! -e "$SWAPFILE" ]]; then
                mkdir -p "$(dirname "$SWAPFILE")" || return 1
                created_by_us=1
                if ! btrfs filesystem mkswapfile --size "$size_spec" "$SWAPFILE"; then
                    rm -f "$SWAPFILE" 2>/dev/null || true
                    log "ERROR: btrfs filesystem mkswapfile failed for $SWAPFILE."
                    return 1
                fi
            fi
            if ! verify_swapfile_valid "$SWAPFILE" "$expected_bytes"; then
                if (( created_by_us == 1 )); then
                    rm -f "$SWAPFILE" 2>/dev/null || true
                fi
                log "ERROR: Swapfile $SWAPFILE failed size/signature verification."
                return 1
            fi
            if command -v restorecon >/dev/null 2>&1; then
                restorecon -v "$SWAPFILE" || true
            fi
            if [[ "$had_fstab" == "1" || "$state_was_active" == "1" ]]; then
                if ! swapon "$SWAPFILE"; then
                    log "ERROR: swapon $SWAPFILE failed; leaving $FSTAB swap entry unchanged."
                    return 1
                fi
                if ! grep -Eq "^${swap_ere}[[:space:]]" "$SWAPS_FILE" 2>/dev/null; then
                    log "ERROR: $SWAPFILE is not active in $SWAPS_FILE after swapon."
                    return 1
                fi
            fi
        else
            log "Swapfile $SWAPFILE is already active"
        fi

        # R6-05 + R7-03: Always reconcile originally inactive swapfiles after both branches
        # converge, distinguishing grep read errors (>=2) from genuine absence (1).
        if (( has_state_env == 1 )) && [[ "$state_was_active" != "1" ]]; then
            local swap_check_rc=0
            if [[ ! -r "$SWAPS_FILE" ]]; then
                log "ERROR: Cannot read $SWAPS_FILE to verify originally inactive swapfile $SWAPFILE."
                return 1
            fi
            grep -Eq "^${swap_ere}[[:space:]]" "$SWAPS_FILE" 2>/dev/null || swap_check_rc=$?
            if (( swap_check_rc > 1 )); then
                log "ERROR: Failed to inspect $SWAPS_FILE (grep rc=$swap_check_rc)."
                return 1
            elif (( swap_check_rc == 0 )); then
                if ! swapoff "$SWAPFILE" || ! swap_is_absent_from_proc "$swap_ere"; then
                    log "ERROR: Failed to return originally inactive $SWAPFILE to inactive state."
                    return 1
                fi
            fi
        fi

        # 2. ONLY AFTER swap is verified active, commit /etc/fstab and daemon-reload (R3-08).
        if [[ "$had_fstab" == "1" ]]; then
            if ! restore_fstab_swap_entry "$SWAPFILE"; then
                return 1
            fi
            if ! systemctl daemon-reload >> "$LOG_FILE" 2>&1; then
                log "ERROR: systemctl daemon-reload failed after restoring $FSTAB."
                return 1
            fi
        fi
    else
        log "No swapfile was managed by Step 3; skipping swapfile creation."
    fi

    if (( disarm_rc != 0 )); then
        log "ERROR: Swapfile step finished, but disarming services/overrides was incomplete; preserving $STATE_DIR/state.env."
        return 1
    fi
    if [[ "$esp_state" == "CLAIMED" ]]; then
        local completed_json="$STATE_DIR/completed.json"
        local now_iso managed_swap_json="false"
        (( need_swap_restore == 1 )) && managed_swap_json="true"
        now_iso="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo unknown)"
        if ! mkdir -p "$STATE_DIR" || \
           ! printf '{"status":"completed","completedAt":"%s","managedSwap":%s}\n' "$now_iso" "$managed_swap_json" > "${completed_json}.tmp" || \
           ! mv -f -T "${completed_json}.tmp" "$completed_json" || \
           [[ ! -f "$completed_json" || -L "$completed_json" || ! -s "$completed_json" ]]; then
            rm -f "${completed_json}.tmp" 2>/dev/null || true
            log "ERROR: Failed to publish $completed_json during CLAIMED cleanup; preserving $STATE_DIR/state.env."
            return 1
        fi
    fi
    if ! rm -f "$STATE_DIR/state.env" "$STATE_DIR/state.env.tmp" "$STATE_DIR/shrunk-reboot-count" "$STATE_DIR/fstab.pre-reclaim" "$STATE_DIR/fstab.pre-reclaim.tmp" "$SYSCTL_PENDING_FLAG" || [[ -e "$STATE_DIR/state.env" ]]; then
        log "ERROR: Failed to remove recovery state files in $STATE_DIR."
        return 1
    fi
    sync 2>/dev/null || true
    swapon --show 2>&1 || true
    log "Swapfile restore complete (disarmed and verified)."
}

run_pre_swap_validation() {
    local esp="$1"
    if [[ -n "${AURORA_AUTO_RECORD_CHECK_CMD:-}" ]]; then
        "$AURORA_AUTO_RECORD_CHECK_CMD" "$esp"
        return $?
    fi
    if [[ -n "${AURORA_AUTO_PREFLIGHT_CMD:-}" ]]; then
        return 0
    fi
    # Read-only full record, ESP, GPT, and v2_stage verification BEFORE any
    # swapoff, fstab edit, swapfile deletion, or Btrfs balance.
    "$PYTHON_BIN" -I -B - "$WHOLE_DISK_PY" "$ROOT_MNT" "$esp" <<'PY'
import importlib.util, os, sys

py_path, root, esp = sys.argv[1], sys.argv[2], sys.argv[3]
spec = importlib.util.spec_from_file_location("aurora_whole_disk", py_path)
wd = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wd)

chosen = wd.read_chosen("/proc/device-tree/chosen")
disk = wd.disk_of(chosen["esp"])
gpt = wd.read_gpt(disk)
rec_path = os.path.join(esp, wd.RECORD)
done_path = os.path.join(esp, wd.DONE)
record = wd.read_record(rec_path)
done = wd.read_record(done_path) if os.path.exists(done_path) else None

wd.check_record(gpt, chosen, record)
crypt = wd.root_crypt(root)
devs = wd.root_devices(root, disk, crypt)
v2 = (
    done
    if isinstance(done, dict)
    and isinstance(done.get("v2"), dict)
    and done.get("removedPartitionUUID") == record.get("removedPartitionUUID")
    else None
)
st = wd.v2_stage(gpt, chosen, record, v2, devs)
if st["stage"] != "initial":
    print(
        f"ERROR: Whole-disk migration has already progressed beyond initial stage "
        f"(stage={st['stage']!r}). Refusing ordinary Step 3 execution; inspect --status / journalctl.",
        file=sys.stderr,
    )
    sys.exit(2)
print(f"Pre-swap validation PASSED: stage={st['stage']} encrypted={bool(crypt)}")
PY
}

run_upstream_preflight() {
    local esp="$1"
    local allow_active_swap="${2:-0}"
    if [[ -n "${AURORA_AUTO_PREFLIGHT_CMD:-}" ]]; then
        "$AURORA_AUTO_PREFLIGHT_CMD" "$esp" "$allow_active_swap"
        return $?
    fi
    # Exact read-only post-1TR preflight directly against aurora_whole_disk.py:
    # check_record -> v2_stage -> crypt_problem (or migrate_problem for plain Btrfs).
    "$PYTHON_BIN" -I -B - "$WHOLE_DISK_PY" "$ROOT_MNT" "$esp" "$allow_active_swap" "$SWAPFILE" "$SWAPS_FILE" <<'PY'
import importlib.util, os, sys

py_path, root, esp = sys.argv[1], sys.argv[2], sys.argv[3]
allow_swap, managed_swap, swaps_path = sys.argv[4] == "1", sys.argv[5], sys.argv[6]
spec = importlib.util.spec_from_file_location("aurora_whole_disk", py_path)
wd = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wd)

chosen = wd.read_chosen("/proc/device-tree/chosen")
disk = wd.disk_of(chosen["esp"])
gpt = wd.read_gpt(disk)
rec_path = os.path.join(esp, wd.RECORD)
done_path = os.path.join(esp, wd.DONE)
record = wd.read_record(rec_path)
done = wd.read_record(done_path) if os.path.exists(done_path) else None

wd.check_record(gpt, chosen, record)
crypt = wd.root_crypt(root)
devs = wd.root_devices(root, disk, crypt)
v2 = (
    done
    if isinstance(done, dict)
    and isinstance(done.get("v2"), dict)
    and done.get("removedPartitionUUID") == record.get("removedPartitionUUID")
    else None
)
st = wd.v2_stage(gpt, chosen, record, v2, devs)
stage = st["stage"]
plan = st["plan"]
print(f"Preflight v2_stage: stage={stage} encrypted={bool(crypt)}")

if stage == "root-resize":
    print("Root is already moved and ready for final resize.")
    sys.exit(0)

def managed_swap_only_problem(problem_text, target_nodes):
    if not allow_swap or "swap" not in problem_text.lower():
        return False
    try:
        with open(swaps_path, "r", encoding="utf-8") as f:
            raw_swaps = f.read()
    except OSError:
        return False
    managed_real = os.path.realpath(managed_swap)
    kept_lines = []
    for idx, line in enumerate(raw_swaps.splitlines()):
        if idx == 0 or not line.strip():
            kept_lines.append(line)
            continue
        entry_path = line.split()[0]
        if entry_path == managed_swap or (os.path.exists(entry_path) and os.path.realpath(entry_path) == managed_real):
            continue
        kept_lines.append(line)
    remaining = wd.swap_problem("\n".join(kept_lines) + "\n", wd.file_device, target_nodes)
    return remaining is None

root_part = next(p for p in gpt["parts"] if p["uuid"] == plan["root"]["uuid"])
hole = plan["newRoot"]["size"]
if crypt:
    # Check space/shrink feasibility first (always blocking, even in dry-run).
    try:
        devs_info = wd.btrfs_devs(root)
        room = wd.crypt_copy_space(crypt, root_part, hole, devs_info)
        if wd.crypt_need(crypt, devs_info[0]["size"], root_part["size"]) > hole:
            wd.check_btrfs_shrink(root, devs_info[0], room)
    except wd.Refusal as error:
        print(f"PREFLIGHT REFUSED (space/shrink): {error}", file=sys.stderr)
        sys.exit(2)
    problem = wd.crypt_problem(root, crypt, root_part, hole)
    if problem:
        if managed_swap_only_problem(problem, {crypt["node"]}):
            print(f"Dry-run note (expected managed swapfile before Step 3 executes): {problem}")
        else:
            print(f"PREFLIGHT REFUSED (crypt_problem): {problem}", file=sys.stderr)
            sys.exit(2)
    print(
        f"Preflight PASSED: btrfs_allocated={devs_info[0]['used']:,} B, "
        f"limit={room - wd.MIN_CLAIM:,} B, shrink_target={room:,} B, hole={hole:,} B"
    )
else:
    problem = wd.migrate_problem(root, disk, gpt, root_part, hole)
    if problem:
        if managed_swap_only_problem(problem, {root_part["node"]}):
            print(f"Dry-run note (expected managed swapfile before Step 3 executes): {problem}")
        else:
            print(f"PREFLIGHT REFUSED (migrate_problem): {problem}", file=sys.stderr)
            sys.exit(2)
    print(f"Preflight PASSED (unencrypted Btrfs): hole={hole:,} B")
PY
}

# Handle read-only & escape-hatch modes first.
if [[ "$MODE" == "status" ]]; then
    show_status
    exit 0
fi

if [[ "$MODE" == "restore-swap-only" ]]; then
    acquire_lock
    restore_swap_explicit
    exit 0
fi

if [[ "$MODE" == "dry-run" ]]; then
    show_status
    echo
    if [[ "${EUID:-$(id -u)}" -ne 0 && "${AURORA_AUTO_SKIP_SUDO:-0}" != "1" ]]; then
        echo "Dry-run note: incomplete without root (run with sudo for full ESP/GPT/aurora-whole-disk preflight inspection)."
        exit 0
    fi
    if [[ ! -x "$WHOLE_DISK_BIN" || ! -f "$WHOLE_DISK_PY" ]]; then
        echo "Dry-run FAILED: aurora-whole-disk is not installed ($WHOLE_DISK_BIN / $WHOLE_DISK_PY)." >&2
        exit 1
    fi
    if ! ESP="$(resolve_verified_esp)"; then
        echo "Dry-run FAILED: could not verify mounted EFI System Partition." >&2
        exit 1
    fi
    dry_exp_esp=""
    dry_exp_rem=""
    if [[ -r "$STATE_DIR/state.env" ]]; then
        dry_exp_esp="$(bash -c 'source "$1" 2>/dev/null; printf "%s" "${EXPECTED_ESP_UUID:-}"' _ "$STATE_DIR/state.env")"
        dry_exp_rem="$(bash -c 'source "$1" 2>/dev/null; printf "%s" "${EXPECTED_REMOVED_UUID:-}"' _ "$STATE_DIR/state.env")"
    fi
    ESP_STATE="$(classify_esp_state "$ESP" "$dry_exp_esp" "$dry_exp_rem")"
    case "$ESP_STATE" in
        CLAIMED)
            echo "Dry-run: whole-disk reclaim is ALREADY complete (CLAIMED). Running Step 3 would be a no-op or finish swapfile restore & cleanup."
            exit 0
            ;;
        PRE_REMOVAL)
            echo "Dry-run: removed.json is NOT present on ESP ($ESP). Steps 1 & 2 (macOS + 1TR remove-macos) have not been completed yet."
            echo "Dry-run: Step 3 would safely REFUSE with zero mutations."
            echo "--- aurora-whole-disk plan (read-only) ---"
            plan_rc=0
            run_whole_disk_plan || plan_rc=$?
            if (( plan_rc != 0 )); then
                echo "Dry-run: aurora-whole-disk plan reported a blocking pre-removal issue (exit $plan_rc)." >&2
                exit "$plan_rc"
            fi
            exit 0
            ;;
        REMOVED)
            ;;
        GROW_PENDING)
            echo "Dry-run FAILED: whole-disk LUKS growth is pending ($ESP/aurora/whole-disk/grow-luks.json)." >&2
            exit 1
            ;;
        *)
            echo "Dry-run FAILED: ESP whole-disk receipts are in an invalid, conflicting, or mid-migration state ($ESP_STATE)." >&2
            exit 1
            ;;
    esac
    echo "Dry-run: valid removed.json detected at $ESP/aurora/whole-disk/removed.json."
    # Only the managed SWAPFILE may be active on root during dry-run; any OTHER
    # active root swapfile is a genuine blocker that Step 3 would refuse!
    all_root_swaps=""
    if ! all_root_swaps="$(root_swap_entries)"; then
        echo "Dry-run FAILED: could not inspect active swaps ($SWAPS_FILE)." >&2
        exit 1
    fi
    other_root_swaps="$(awk -v managed="$SWAPFILE" '$0 != "" && $0 != managed' <<< "$all_root_swaps")"
    if [[ -n "$other_root_swaps" ]]; then
        echo "Dry-run FAILED: unmanaged active swap on root filesystem ($ROOT_MNT): $other_root_swaps" >&2
        exit 2
    fi
    echo "Dry-run: running live upstream record, GPT, and space preflight..."
    dry_rc=0
    run_pre_swap_validation "$ESP" || dry_rc=$?
    if (( dry_rc == 0 )); then
        run_upstream_preflight "$ESP" 1 || dry_rc=$?
    fi
    if (( dry_rc == 0 )); then
        run_whole_disk_plan || dry_rc=$?
    fi
    if (( dry_rc != 0 )); then
        echo "Dry-run FAILED: blocking preflight refusal detected (exit $dry_rc). Nothing was modified." >&2
        exit "$dry_rc"
    fi
    echo "Dry-run complete: all read-only checks passed; nothing was modified."
    exit 0
fi

# === EXECUTE MODE ===
acquire_lock

# Fail-closed validation BEFORE enabling LOG_FILE or touching STATE_DIR/swap/fstab.
if [[ ! -x "$WHOLE_DISK_BIN" || ! -f "$WHOLE_DISK_PY" ]]; then
    echo "ERROR: aurora-whole-disk is not installed ($WHOLE_DISK_BIN / $WHOLE_DISK_PY)." >&2
    exit 1
fi

if ! ESP="$(resolve_verified_esp)"; then
    echo "ERROR: Could not verify mounted EFI System Partition (/boot/efi, /boot, or /efi)." >&2
    exit 1
fi

REMOVED_JSON="$ESP/aurora/whole-disk/removed.json"
ESP_STATE="$(classify_esp_state "$ESP")"

case "$ESP_STATE" in
    CLAIMED)
        # Idempotent completion check: if already completed & cleaned up (R3-12), clean no-op!
        if ! is_already_armed && [[ -f "$STATE_DIR/completed.json" ]] && read_completed_managed_swap >/dev/null 2>&1; then
            echo "Whole-disk reclaim already completed and cleaned up ($STATE_DIR/completed.json). Nothing to do."
            exit 0
        fi
        LOG_ENABLED=1
        log "Whole-disk reclaim is ALREADY complete (CLAIMED, removed.json absent)."
        restore_swap_explicit
        mirror_log_to_usb
        log "Idempotent post-claim cleanup finished. No reboot needed."
        exit 0
        ;;
    PRE_REMOVAL)
        echo "ERROR: $REMOVED_JSON does not exist." >&2
        echo "       Complete Step 1 (1-PREPARE-IN-MACOS.command in macOS) and Step 2" >&2
        echo "       (sh /Volumes/AURORA1TR/go in paired 1TR) first. Nothing was modified." >&2
        exit 1
        ;;
    REMOVED)
        ;;
    GROW_PENDING)
        echo "ERROR: Whole-disk LUKS growth is pending ($ESP/aurora/whole-disk/grow-luks.json). Refusing ordinary Step 3 execution." >&2
        exit 1
        ;;
    *)
        echo "ERROR: ESP whole-disk receipts are invalid, conflicting, or mid-migration (esp_state=$ESP_STATE). Nothing was modified." >&2
        exit 1
        ;;
esac

# Refuse ordinary re-execution when Step 3 is already armed (e.g. after --no-reboot
# or after an incomplete rollback) so a second invocation cannot clobber ownership
# tracking or strip Boot 2 safety overrides.
if is_already_armed; then
    echo "ERROR: Step 3 is already armed (existing state or temporary overrides detected in $STATE_DIR / systemd / sysctl)." >&2
    echo "       Inspect status with:           bash \"$0\" --status" >&2
    echo "       If armed via --no-reboot, run: sudo systemctl reboot" >&2
    echo "       To cancel before Boot 1, run:  bash \"$0\" --restore-swap-only" >&2
    exit 1
fi

# Full upstream record, ESP identity, GPT extent, and stage==initial validation BEFORE any mutation!
if ! run_pre_swap_validation "$ESP"; then
    echo "ERROR: $REMOVED_JSON failed upstream record/GPT/v2_stage validation. Nothing was modified." >&2
    exit 1
fi

EXPECTED_ESP_UUID="$(read_json_field "$REMOVED_JSON" espUUID)"
EXPECTED_REMOVED_UUID="$(read_json_field "$REMOVED_JSON" removedPartitionUUID)"

LOG_ENABLED=1
log "================================================================"
log "  Step 3/3: Autonomous Fedora Whole-Disk Reclaim (J715)"
log "================================================================"
log "EFI System Partition: $ESP"
log "Verified valid removal record & GPT geometry: $REMOVED_JSON"

# Track rollback state so ANY error before final reboot cleanly restores swapfile,
# fstab, drop-ins, and services (and fails loud if restoration is incomplete).
ROLLBACK_ARMED=0
SWAP_EXISTED_ORIG=0
SWAP_WAS_ACTIVE=0
SWAP_HAD_FSTAB=0
SWAP_COMMENTED_BY_US=0
SWAP_WAS_REMOVED=0
SWAP_SIZE_BYTES=0
SWAP_SIZE_SPEC="24g"
FSTAB_BACKUP_SHA256=""
CREATED_EXP_FLAG=0
CREATED_GROWFS_DROPINS=0
CREATED_NODISCARD_DROPIN=0
CREATED_SYSCTL_DROPIN=0
CREATED_WATCHDOG_DROPIN=0
INSTALLED_AUTO_SCRIPT=0
INSTALLED_AUTO_UNIT=0
MOVE_WAS_ENABLED=0
CLAIM_WAS_ENABLED=0
TRIED_ENABLE_RECLAIM_UNITS=0

write_state_env() {
    {
        printf 'SWAPFILE_PATH=%q\n' "$SWAPFILE"
        printf 'SWAP_EXISTED_ORIG=%q\n' "$SWAP_EXISTED_ORIG"
        printf 'SWAP_WAS_ACTIVE_ORIG=%q\n' "$SWAP_WAS_ACTIVE"
        printf 'SWAP_HAD_FSTAB_ENTRY=%q\n' "$SWAP_HAD_FSTAB"
        printf 'SWAP_WAS_REMOVED=%q\n' "$SWAP_WAS_REMOVED"
        printf 'SWAP_SIZE_BYTES=%q\n' "$SWAP_SIZE_BYTES"
        printf 'SWAP_SIZE_SPEC=%q\n' "$SWAP_SIZE_SPEC"
        printf 'FSTAB_BACKUP_SHA256=%q\n' "$FSTAB_BACKUP_SHA256"
        printf 'MOVE_WAS_ENABLED=%q\n' "$MOVE_WAS_ENABLED"
        printf 'CLAIM_WAS_ENABLED=%q\n' "$CLAIM_WAS_ENABLED"
        printf 'CREATED_EXP_FLAG=%q\n' "$CREATED_EXP_FLAG"
        printf 'EXPECTED_ESP_UUID=%q\n' "$EXPECTED_ESP_UUID"
        printf 'EXPECTED_REMOVED_UUID=%q\n' "$EXPECTED_REMOVED_UUID"
        printf 'USB_LOGS_DIR=%q\n' "$USB_LOGS_DIR"
    } > "$STATE_DIR/state.env.tmp"
    chmod 0600 "$STATE_DIR/state.env.tmp"
    mv -f "$STATE_DIR/state.env.tmp" "$STATE_DIR/state.env"
    sync 2>/dev/null || true
}

# shellcheck disable=SC2329  # invoked via trap
rollback_on_exit() {
    local rc=$?
    if (( ROLLBACK_ARMED == 1 )); then
        set +e
        local rb_errors=0
        local rb_swap_ere
        rb_swap_ere="$(escape_ere "$SWAPFILE")"
        log "WARNING: Step 3 aborted (exit $rc) before completion — rolling back swapfile, fstab, drop-ins, and services..."
        # Disable any newly enabled reclaim services BEFORE removing whole-disk-experimental.
        if (( TRIED_ENABLE_RECLAIM_UNITS == 1 )); then
            if (( MOVE_WAS_ENABLED == 0 )); then
                systemctl disable aurora-whole-disk-move.service >> "$LOG_FILE" 2>&1 || rb_errors=1
            fi
            if (( CLAIM_WAS_ENABLED == 0 )); then
                systemctl disable aurora-whole-disk-claim.service >> "$LOG_FILE" 2>&1 || rb_errors=1
            fi
        fi
        if (( INSTALLED_AUTO_UNIT == 1 )); then
            if [[ -e "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" ]]; then
                systemctl disable aurora-j715-whole-disk-auto.service >> "$LOG_FILE" 2>&1 || rb_errors=1
                rm -f "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" || rb_errors=1
                [[ ! -e "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" ]] || rb_errors=1
            fi
        fi
        if (( INSTALLED_AUTO_SCRIPT == 1 )); then
            if [[ -e "$SBIN_DIR/aurora-j715-whole-disk-auto.sh" ]]; then
                rm -f "$SBIN_DIR/aurora-j715-whole-disk-auto.sh" || rb_errors=1
                [[ ! -e "$SBIN_DIR/aurora-j715-whole-disk-auto.sh" ]] || rb_errors=1
            fi
        fi
        if (( CREATED_GROWFS_DROPINS == 1 || CREATED_NODISCARD_DROPIN == 1 || CREATED_SYSCTL_DROPIN == 1 || CREATED_WATCHDOG_DROPIN == 1 )); then
            if ! remove_temp_boot_overrides; then
                rb_errors=1
            fi
        fi
        if (( CREATED_EXP_FLAG == 1 )); then
            if [[ -e "$ETC_DIR/whole-disk-experimental" ]]; then
                rm -f "$ETC_DIR/whole-disk-experimental" || rb_errors=1
                [[ ! -e "$ETC_DIR/whole-disk-experimental" ]] || rb_errors=1
            fi
        fi

        # 1. Restore/verify swapfile and activate via swapon FIRST before re-enabling /etc/fstab!
        local rb_swap_ready=1 rb_created_by_us=0 rb_sw_rc=0
        if (( SWAP_WAS_REMOVED == 1 || SWAP_EXISTED_ORIG == 1 || SWAP_WAS_ACTIVE == 1 || SWAP_HAD_FSTAB == 1 )); then
            if [[ -L "$SWAPFILE" ]]; then
                log "ERROR: Rollback refused because $SWAPFILE is a symlink!"
                rb_swap_ready=0
                rb_errors=1
            elif [[ ! -f "$SWAPS_FILE" || ! -r "$SWAPS_FILE" ]]; then
                log "ERROR: Rollback cannot read $SWAPS_FILE to inspect $SWAPFILE!"
                rb_swap_ready=0
                rb_errors=1
            else
                rb_sw_rc=0
                grep -Eq "^${rb_swap_ere}[[:space:]]" "$SWAPS_FILE" 2>/dev/null || rb_sw_rc=$?
                if (( rb_sw_rc > 1 )); then
                    log "ERROR: Rollback failed to inspect $SWAPS_FILE (grep rc=$rb_sw_rc)!"
                    rb_swap_ready=0
                    rb_errors=1
                elif (( rb_sw_rc == 1 )); then
                    if [[ -e "$SWAPFILE" ]] && ! verify_swapfile_valid "$SWAPFILE" "$SWAP_SIZE_BYTES"; then
                        if (( SWAP_WAS_REMOVED == 1 )); then
                            log "Rollback: removing incomplete/invalid swapfile $SWAPFILE before recreation..."
                            rm -f "$SWAPFILE" || rb_errors=1
                        else
                            log "ERROR: Rollback found unrecognized non-swap file at $SWAPFILE (not deleted by Step 3); refusing to delete it."
                            rb_swap_ready=0
                            rb_errors=1
                        fi
                    fi
                    if (( rb_swap_ready == 1 )) && [[ ! -e "$SWAPFILE" ]]; then
                        log "Rollback: recreating $SWAPFILE (size=$SWAP_SIZE_SPEC)..."
                        mkdir -p "$(dirname "$SWAPFILE")" 2>/dev/null || true
                        rb_created_by_us=1
                        if ! btrfs filesystem mkswapfile --size "$SWAP_SIZE_SPEC" "$SWAPFILE" >> "$LOG_FILE" 2>&1; then
                            log "ERROR: Rollback failed to recreate swapfile $SWAPFILE!"
                            rm -f "$SWAPFILE" 2>/dev/null || true
                            rb_swap_ready=0
                            rb_errors=1
                        fi
                    fi
                    if (( rb_swap_ready == 1 )) && ! verify_swapfile_valid "$SWAPFILE" "$SWAP_SIZE_BYTES"; then
                        log "ERROR: Rollback swapfile $SWAPFILE failed size/signature verification!"
                        if (( rb_created_by_us == 1 )); then
                            rm -f "$SWAPFILE" 2>/dev/null || true
                        fi
                        rb_swap_ready=0
                        rb_errors=1
                    fi
                    if (( rb_swap_ready == 1 )); then
                        if command -v restorecon >/dev/null 2>&1; then
                            restorecon -v "$SWAPFILE" >> "$LOG_FILE" 2>&1 || true
                        fi
                        if (( SWAP_WAS_ACTIVE == 1 || SWAP_HAD_FSTAB == 1 )); then
                            if ! swapon "$SWAPFILE" >> "$LOG_FILE" 2>&1; then
                                log "ERROR: Rollback failed to activate $SWAPFILE via swapon; leaving $FSTAB disabled."
                                rb_swap_ready=0
                                rb_errors=1
                            elif ! grep -Eq "^${rb_swap_ere}[[:space:]]" "$SWAPS_FILE" 2>/dev/null; then
                                log "ERROR: Rollback could not confirm $SWAPFILE active in $SWAPS_FILE!"
                                rb_swap_ready=0
                                rb_errors=1
                            elif (( SWAP_WAS_ACTIVE == 0 )); then
                                if ! swapoff "$SWAPFILE" >> "$LOG_FILE" 2>&1 || ! swap_is_absent_from_proc "$rb_swap_ere"; then
                                    log "ERROR: Rollback failed to deactivate originally inactive $SWAPFILE via swapoff!"
                                    rb_errors=1
                                fi
                            fi
                        fi
                    fi
                fi
            fi

            # 2. ONLY AFTER swap verification/activation succeeded, restore /etc/fstab (R3-08)!
            if (( rb_swap_ready == 1 && SWAP_HAD_FSTAB == 1 )); then
                if ! restore_fstab_swap_entry "$SWAPFILE"; then
                    rb_errors=1
                fi
            elif (( rb_swap_ready == 0 && SWAP_HAD_FSTAB == 1 )); then
                log "ERROR: Rollback swapfile not ready; NOT re-enabling broken $FSTAB entry."
            fi
        fi

        systemctl daemon-reload >/dev/null 2>&1 || rb_errors=1
        rm -f "$STATE_DIR/state.env.tmp" "$STATE_DIR/fstab.pre-reclaim.tmp" 2>/dev/null || true
        if (( rb_errors == 0 )); then
            rm -f "$STATE_DIR/state.env" "$STATE_DIR/fstab.pre-reclaim" "$SYSCTL_PENDING_FLAG" || rb_errors=1
        fi
        if (( rb_errors == 0 )); then
            mirror_log_to_usb
            log "Rollback complete. System returned to pre-Step-3 state."
        else
            mirror_log_to_usb
            log "ERROR: Rollback INCOMPLETE — preserving $STATE_DIR/state.env and backup fstab for recovery (resolve issue then run --restore-swap-only)."
        fi
    fi
}
trap rollback_on_exit EXIT

# Inspect current swapfile & fstab state before making any change.
mkdir -p "$STATE_DIR"
chmod 0700 "$STATE_DIR"

FSTAB_EXISTED_ORIG=0
# Always refresh fstab.pre-reclaim atomically from the live fstab (is_already_armed
# already rejected active state.env, so any leftover backup is orphaned — R3-09, R5-22).
if [[ -f "$FSTAB" ]]; then
    FSTAB_EXISTED_ORIG=1
    cp "$FSTAB" "$STATE_DIR/fstab.pre-reclaim.tmp"
    chmod 0600 "$STATE_DIR/fstab.pre-reclaim.tmp"
    if [[ -s "$STATE_DIR/fstab.pre-reclaim.tmp" ]] && cmp -s "$FSTAB" "$STATE_DIR/fstab.pre-reclaim.tmp"; then
        sync 2>/dev/null || true
        mv -f "$STATE_DIR/fstab.pre-reclaim.tmp" "$STATE_DIR/fstab.pre-reclaim"
        sync 2>/dev/null || true
    else
        rm -f "$STATE_DIR/fstab.pre-reclaim.tmp" 2>/dev/null || true
        log "ERROR: Failed to create verified backup of $FSTAB."
        exit 1
    fi
    if ! command -v sha256sum >/dev/null 2>&1; then
        log "ERROR: sha256sum is required to fingerprint $STATE_DIR/fstab.pre-reclaim."
        exit 1
    fi
    FSTAB_BACKUP_SHA256="$(sha256sum "$STATE_DIR/fstab.pre-reclaim" | awk '{print $1}')"
    if [[ -z "$FSTAB_BACKUP_SHA256" ]]; then
        log "ERROR: Failed to compute SHA-256 digest of $STATE_DIR/fstab.pre-reclaim."
        exit 1
    fi
fi

SWAPFILE_ERE="$(escape_ere "$SWAPFILE")"
FSTAB_COMMENT_TAG="# aurora-whole-disk-disabled:"
count_fstab_matches() {
    local pattern="$1" file="$2" count="" rc=0
    [[ -f "$file" && -r "$file" ]] || return 2
    count="$(grep -Ec "$pattern" "$file" 2>/dev/null)" || rc=$?
    if (( rc == 0 || rc == 1 )); then
        printf '%s\n' "${count:-0}"
        return 0
    fi
    return "$rc"
}

# Count ONLY active (uncommented) entries consistently with leading-whitespace support (R3-06, R4-12).
if [[ -e "$FSTAB" ]]; then
    FSTAB_EXISTED_ORIG=1
    if ! ACTIVE_FSTAB_COUNT="$(count_fstab_matches "^[[:space:]]*${SWAPFILE_ERE}[[:space:]]" "$FSTAB")"; then
        log "ERROR: Failed to read $FSTAB while checking $SWAPFILE entries; aborting before any mutation."
        exit 1
    fi
    if (( ACTIVE_FSTAB_COUNT > 1 )); then
        log "ERROR: Multiple active $SWAPFILE entries ($ACTIVE_FSTAB_COUNT) found in $FSTAB; resolve manually first."
        exit 1
    elif (( ACTIVE_FSTAB_COUNT == 1 )); then
        SWAP_HAD_FSTAB=1
    fi
fi
if [[ ! -f "$SWAPS_FILE" || ! -r "$SWAPS_FILE" ]]; then
    log "ERROR: Cannot read $SWAPS_FILE to inspect active swap state; aborting before any mutation."
    exit 1
fi
_init_sw_rc=0
grep -Eq "^${SWAPFILE_ERE}[[:space:]]" "$SWAPS_FILE" 2>/dev/null || _init_sw_rc=$?
if (( _init_sw_rc == 0 )); then
    SWAP_WAS_ACTIVE=1
elif (( _init_sw_rc > 1 )); then
    log "ERROR: Failed to inspect $SWAPS_FILE (grep rc=$_init_sw_rc); aborting before any mutation."
    exit 1
fi
# Validate swapfile identity & ownership BEFORE arming or deleting (R4-04).
if [[ -L "$SWAPFILE" ]]; then
    log "ERROR: $SWAPFILE is a symlink; refusing to manage or delete it."
    exit 1
elif [[ -e "$SWAPFILE" ]]; then
    if [[ ! -f "$SWAPFILE" ]] || ! verify_swapfile_valid "$SWAPFILE" 0; then
        log "ERROR: Existing path $SWAPFILE is not a valid swapfile; refusing to delete unrecognized file."
        exit 1
    fi
    if (( SWAP_WAS_ACTIVE == 0 && SWAP_HAD_FSTAB == 0 )); then
        log "ERROR: Existing inactive file $SWAPFILE is neither active in $SWAPS_FILE nor listed in $FSTAB; remove or manage it manually before running Step 3."
        exit 1
    fi
    SWAP_EXISTED_ORIG=1
    SWAP_SIZE_BYTES="$(stat -c %s "$SWAPFILE" 2>/dev/null || echo 0)"
    if (( SWAP_SIZE_BYTES > 0 )); then
        SWAP_SIZE_SPEC="$(compute_swap_size_spec "$SWAP_SIZE_BYTES")"
    fi
fi
if ! MOVE_WAS_ENABLED="$(query_unit_enabled aurora-whole-disk-move.service)"; then
    exit 1
fi
if ! CLAIM_WAS_ENABLED="$(query_unit_enabled aurora-whole-disk-claim.service)"; then
    exit 1
fi

log "Swapfile state: path=$SWAPFILE existed=$SWAP_EXISTED_ORIG active=$SWAP_WAS_ACTIVE fstab=$SWAP_HAD_FSTAB removed=$SWAP_WAS_REMOVED size=${SWAP_SIZE_BYTES}B (${SWAP_SIZE_SPEC})"

# Persist durable recovery state BEFORE the first mutation (and arm rollback).
write_state_env
ROLLBACK_ARMED=1

# 1. Disable swapfile cleanly (tag-comment fstab + swapoff + daemon-reload, NEVER mask alone).
if (( SWAP_WAS_ACTIVE == 1 )); then
    if [[ ! -f "$SWAPS_FILE" || ! -r "$SWAPS_FILE" ]]; then
        log "ERROR: $SWAPS_FILE became unreadable before swapoff; aborting."
        exit 1
    fi
    _pre_off_rc=0
    grep -Eq "^${SWAPFILE_ERE}[[:space:]]" "$SWAPS_FILE" 2>/dev/null || _pre_off_rc=$?
    if (( _pre_off_rc > 1 )); then
        log "ERROR: Failed to inspect $SWAPS_FILE before swapoff (grep rc=$_pre_off_rc); aborting."
        exit 1
    elif (( _pre_off_rc == 0 )); then
        log "[1/5] Turning off swapfile: swapoff $SWAPFILE"
        swapoff "$SWAPFILE"
    fi
fi
if (( SWAP_HAD_FSTAB == 1 )); then
    if [[ ! -f "$FSTAB" || ! -r "$FSTAB" ]]; then
        log "ERROR: $FSTAB disappeared or became unreadable before disabling $SWAPFILE."
        exit 1
    fi
    log "[1/5] Commenting out $SWAPFILE in $FSTAB with Step-3 marker (preserving swap.target consistency)"
    sed -i -E "s|^([[:space:]]*)(${SWAPFILE_ERE}[[:space:]])|\1${FSTAB_COMMENT_TAG} \2|" "$FSTAB"
    SWAP_COMMENTED_BY_US=1
    if command -v restorecon >/dev/null 2>&1; then
        restorecon -v "$FSTAB" >> "$LOG_FILE" 2>&1 || true
    fi
fi
if (( FSTAB_EXISTED_ORIG == 1 )) || [[ -e "$FSTAB" ]]; then
    if ! REMAINING_FSTAB_ACTIVE="$(count_fstab_matches "^[[:space:]]*${SWAPFILE_ERE}[[:space:]]" "$FSTAB")"; then
        log "ERROR: $FSTAB became unreadable or missing before deleting $SWAPFILE; refusing to delete swapfile!"
        exit 1
    fi
    if (( REMAINING_FSTAB_ACTIVE != 0 )); then
        log "ERROR: Active $SWAPFILE entry still remains in $FSTAB (count=$REMAINING_FSTAB_ACTIVE, commented_by_us=$SWAP_COMMENTED_BY_US); refusing to delete swapfile!"
        exit 1
    fi
fi
systemctl daemon-reload

# 2. Persist SWAP_WAS_REMOVED=1 durably BEFORE deleting swapfile & balancing Btrfs.
if (( SWAP_EXISTED_ORIG == 1 )) && [[ -f "$SWAPFILE" && ! -L "$SWAPFILE" ]]; then
    log "[2/5] Temporarily removing $SWAPFILE (${SWAP_SIZE_SPEC}) and running best-effort Btrfs balance for shrink headroom..."
    SWAP_WAS_REMOVED=1
    write_state_env
    rm -f "$SWAPFILE"
    bal_rc=0
    btrfs balance start -dusage=50 "$ROOT_MNT" >> "$LOG_FILE" 2>&1 || bal_rc=$?
    if (( bal_rc == 0 )); then
        log "Btrfs data balance (-dusage=50) completed."
    else
        log "WARNING: Btrfs data balance (-dusage=50) exited $bal_rc (partial/skipped); proceeding to measured allocation check."
    fi
else
    log "[2/5] Swapfile $SWAPFILE not present; checking Btrfs usage..."
fi
if command -v btrfs >/dev/null 2>&1; then
    {
        echo "--- Post-preparation Btrfs usage ($ROOT_MNT) ---"
        btrfs filesystem df "$ROOT_MNT" 2>&1 || true
    } >> "$LOG_FILE" 2>&1
fi

# Verify no swap remains active on the root filesystem.
if ! REMAINING_ROOT_SWAP="$(root_swap_entries)"; then
    log "ERROR: Cannot read $SWAPS_FILE to verify no active swap remains on $ROOT_MNT."
    exit 1
fi
if [[ -n "$REMAINING_ROOT_SWAP" ]]; then
    log "ERROR: Active swap still resides on root filesystem ($ROOT_MNT): $REMAINING_ROOT_SWAP"
    log "       Turn off all swap on / before running Step 3."
    exit 1
fi

# Refresh durable state.env after swap teardown.
write_state_env

# 3. Exact upstream read-only preflight verification (rolls back swapfile on failure!).
log "[3/5] Running exact aurora_whole_disk.py preflight (v2_stage + crypt_problem + plan)..."
run_upstream_preflight "$ESP" 0 2>&1 | while IFS= read -r _pf_line; do log "  $_pf_line"; done
run_whole_disk_plan >> "$LOG_FILE" 2>&1
log "Preflight PASSED cleanly!"

# 4. Install self-cleaning multi-boot handoff worker, systemd service, and
#    temporary Boot 1-3 safety overrides (setting each ownership flag BEFORE
#    writing so partial failures are always rolled back cleanly):
#    - Defer systemd-growfs-root.service & systemd-growfs@.service so Boot 2
#      cannot undo Boot 1's Btrfs shrink before aurora-whole-disk-move runs.
#    - Disable Btrfs async discard (`mount -o remount,nodiscard /`) around
#      aurora-whole-disk-move.service so `btrfs_discard_workfn` cannot issue
#      BLKDISCARD through dm-crypt (`flags: discards`) during Boot 2's FIFREEZE
#      copy and mutate the source partition's SHA-256 mid-readback.
#    - Temporarily set kernel.hung_task_panic = 0 and RuntimeWatchdogSec=0 so
#      Boot 2's multi-minute FIFREEZE encrypted copy cannot trigger a 60s
#      khungtaskd panic or 30s hardware watchdog reset.
log "[4/5] Installing autonomous multi-boot handoff worker, service, and Boot 2 safety overrides..."
mkdir -p "$SBIN_DIR" "$SYSTEMD_DIR" "$ETC_DIR" \
    "${SYSTEMD_DIR}/systemd-growfs-root.service.d" \
    "${SYSTEMD_DIR}/systemd-growfs@.service.d" \
    "${SYSTEMD_DIR}/aurora-whole-disk-move.service.d" \
    "$SYSCTL_DIR" "$SYSTEM_CONF_DIR"

INSTALLED_AUTO_SCRIPT=1
emit_finalizer > "$SBIN_DIR/aurora-j715-whole-disk-auto.sh"
chmod 0755 "$SBIN_DIR/aurora-j715-whole-disk-auto.sh"

INSTALLED_AUTO_UNIT=1
cat > "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" <<EOF
[Unit]
Description=Aurora J715 autonomous whole-disk multi-boot handoff & swapfile restore
ConditionPathExists=${STATE_DIR}/state.env
After=local-fs.target aurora-whole-disk-move.service aurora-whole-disk-claim.service aurora-whole-disk-grow-luks.service

[Service]
Type=oneshot
ExecStart=/usr/bin/bash ${SBIN_DIR}/aurora-j715-whole-disk-auto.sh
StandardOutput=journal+console
StandardError=journal+console
TimeoutStartSec=4h

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service"

CREATED_GROWFS_DROPINS=1
cat > "$GROWFS_ROOT_DROPIN" <<EOF
[Unit]
ConditionPathExists=!${STATE_DIR}/state.env
EOF
chmod 0644 "$GROWFS_ROOT_DROPIN"

cat > "$GROWFS_AT_DROPIN" <<EOF
[Unit]
ConditionPathExists=!${STATE_DIR}/state.env
EOF
chmod 0644 "$GROWFS_AT_DROPIN"

CREATED_NODISCARD_DROPIN=1
cat > "$MOVE_NODISCARD_DROPIN" <<'EOF'
[Service]
ExecStartPre=/usr/bin/mount -o remount,nodiscard /
ExecStartPre=/usr/bin/sync
ExecStopPost=-/usr/bin/mount -o remount,discard=async /
EOF
chmod 0644 "$MOVE_NODISCARD_DROPIN"

orig_hung_panic=""
if ! command -v sysctl >/dev/null 2>&1; then
    log "ERROR: sysctl command unavailable; cannot record or override kernel.hung_task_panic."
    exit 1
fi
if ! orig_hung_panic="$(read_sysctl_int kernel.hung_task_panic)"; then
    log "ERROR: Could not read numeric original kernel.hung_task_panic; refusing to override."
    exit 1
fi
CREATED_SYSCTL_DROPIN=1
printf '%s\n' "$orig_hung_panic" > "$SYSCTL_PENDING_FLAG"
cat > "$SYSCTL_DROPIN" <<'EOF'
# Temporary override while aurora-whole-disk Boot 2 FIFREEZE copies encrypted root.
kernel.hung_task_panic = 0
EOF
chmod 0644 "$SYSCTL_DROPIN"
if ! sysctl -w kernel.hung_task_panic=0 >> "$LOG_FILE" 2>&1; then
    log "ERROR: Failed to apply live sysctl -w kernel.hung_task_panic=0; refusing to arm migration."
    exit 1
fi
cur_hung_panic="$(read_sysctl_int kernel.hung_task_panic || true)"
if [[ "$cur_hung_panic" != "0" ]]; then
    log "ERROR: Live kernel.hung_task_panic='${cur_hung_panic:-unreadable}' is not 0 after override; refusing to arm migration."
    exit 1
fi

CREATED_WATCHDOG_DROPIN=1
cat > "$WATCHDOG_DROPIN" <<'EOF'
[Manager]
RuntimeWatchdogSec=0
EOF
chmod 0644 "$WATCHDOG_DROPIN"

if command -v restorecon >/dev/null 2>&1; then
    restorecon -v \
        "$SBIN_DIR/aurora-j715-whole-disk-auto.sh" \
        "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" \
        "${SYSTEMD_DIR}/systemd-growfs-root.service.d" \
        "$GROWFS_ROOT_DROPIN" \
        "${SYSTEMD_DIR}/systemd-growfs@.service.d" \
        "$GROWFS_AT_DROPIN" \
        "${SYSTEMD_DIR}/aurora-whole-disk-move.service.d" \
        "$MOVE_NODISCARD_DROPIN" \
        "$SYSCTL_DROPIN" \
        "$WATCHDOG_DROPIN" \
        "$STATE_DIR" >> "$LOG_FILE" 2>&1 || true
fi

# 5. Arm whole-disk experimental opt-in & enable all three boot services.
log "[5/5] Arming /etc/aurora/whole-disk-experimental and enabling reclaim services..."
if [[ ! -f "$ETC_DIR/whole-disk-experimental" ]]; then
    CREATED_EXP_FLAG=1
    write_state_env
    : > "$ETC_DIR/whole-disk-experimental"
else
    write_state_env
fi
systemctl daemon-reload
TRIED_ENABLE_RECLAIM_UNITS=1
systemctl enable \
    aurora-whole-disk-move.service \
    aurora-whole-disk-claim.service \
    aurora-j715-whole-disk-auto.service >> "$LOG_FILE" 2>&1

sync 2>/dev/null || true
mirror_log_to_usb

log ""
log "================================================================"
log "  AUTONOMOUS 3-BOOT RECLAIM ARMED!"
log "================================================================"
log "Keep AC power connected throughout all 3 boots (you ONLY enter"
log "your LUKS passphrase at each boot):"
log "  - Boot 1: Moves stub+ESP+/boot into gap, shrinks Btrfs online,"
log "            then auto-reboots into Boot 2."
log "  - Boot 2: Freezes /, copies encrypted root into gap (SHA-256"
log "            verified; growfs/hung_task_panic/watchdog safely"
log "            deferred), updates GPT, and restarts immediately."
log "  - Boot 3: Expands Btrfs to full ~453 GiB, recreates & verifies"
log "            your ${SWAP_SIZE_SPEC} swapfile, restores growfs/sysctl/"
log "            watchdog defaults, logs completion, and cleans up."
log ""
log "Logs: $LOG_FILE"

if (( NO_REBOOT == 1 )); then
    ROLLBACK_ARMED=0
    log "--no-reboot specified: everything is armed. Reboot whenever ready (or run --restore-swap-only to cancel before Boot 1)."
    exit 0
fi

# Keep ROLLBACK_ARMED=1 through the countdown so Ctrl+C cancels and rolls back.
if (( ASSUME_YES == 0 )) && [[ -t 0 ]]; then
    if (( REBOOT_DELAY > 0 )); then
        log "Rebooting into Boot 1 in ${REBOOT_DELAY} seconds (press Ctrl+C to cancel and roll back)..."
        sleep "$REBOOT_DELAY"
    fi
fi

# Mask TERM/HUP immediately before `systemctl reboot` so shutdown signals from
# session-*.scope / PTY teardown during Boot 1 reboot NEVER invoke rollback_on_exit
# with ROLLBACK_ARMED=1, while synchronous reboot rejection still restores traps
# and rolls back cleanly (R3-15 / #212).
log "Initiating reboot into Boot 1 now..."
sync 2>/dev/null || true
trap '' TERM HUP
if systemctl reboot; then
    ROLLBACK_ARMED=0
    exit 0
else
    trap - TERM HUP
    log "ERROR: systemctl reboot was rejected; rolling back so the machine is not left armed without swapfile!"
    exit 1
fi
