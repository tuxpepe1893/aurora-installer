#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Step 3/3: Autonomous post-1TR Fedora whole-disk reclaim orchestrator for J715.
#
# Automates the entire Fedora half after Step 2 (1TR `remove-macos`) deletes
# macOS and writes `aurora/whole-disk/removed.json` to the ESP:
#   1. Fail-closed pre-checks (refuses with zero mutations if macOS is still present)
#   2. Safe swapfile teardown + temporary removal + Btrfs balance for ~27 GB margin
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
SBIN_DIR="${AURORA_AUTO_SBIN_DIR:-/usr/local/sbin}"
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

log() {
    local ts msg
    ts="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo unknown)"
    msg="[$ts] [aurora-j715-auto] $*"
    printf '%s\n' "$msg"
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    printf '%s\n' "$msg" >> "$LOG_FILE" 2>/dev/null || true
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

read_json_field() {
    local file="$1" key="$2"
    [[ -f "$file" ]] || return 1
    "$PYTHON_BIN" - "$file" "$key" <<'PY'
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

unit_prop() {
    local unit="$1" prop="$2"
    systemctl show -p "$prop" --value "$unit" 2>/dev/null || echo "unknown"
}

wait_for_unit_idle() {
    local unit="$1" elapsed=0 active="" sub=""
    while true; do
        active="$(unit_prop "$unit" ActiveState)"
        sub="$(unit_prop "$unit" SubState)"
        case "$active" in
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
                log "$unit finished (ActiveState=$active SubState=$sub Result=$(unit_prop "$unit" Result))"
                return 0
                ;;
        esac
    done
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
        local ts
        ts="$(date '+%Y%m%d-%H%M%S' 2>/dev/null || echo latest)"
        cp "$LOG_FILE" "$target_dir/fedora-auto-${ts}.log" 2>/dev/null || true
        sync 2>/dev/null || true
        log "Mirrored log to USB: $target_dir/fedora-auto-${ts}.log"
    fi
}

restore_swapfile() {
    local swapfile="${SWAPFILE_PATH:-/var/swap/swapfile}"
    local size_spec="${SWAP_SIZE_SPEC:-24g}"
    local was_removed="${SWAP_WAS_REMOVED:-0}"
    local had_fstab="${SWAP_HAD_FSTAB_ENTRY:-0}"

    if [[ "$was_removed" == "1" && ! -e "$swapfile" ]]; then
        log "Recreating Btrfs swapfile: $swapfile (size=$size_spec)"
        mkdir -p "$(dirname "$swapfile")"
        btrfs filesystem mkswapfile --size "$size_spec" "$swapfile"
        if command -v restorecon >/dev/null 2>&1; then
            restorecon -v "$swapfile" >> "$LOG_FILE" 2>&1 || true
        fi
    elif [[ -e "$swapfile" ]]; then
        log "Swapfile already exists at $swapfile"
        if command -v restorecon >/dev/null 2>&1; then
            restorecon -v "$swapfile" >> "$LOG_FILE" 2>&1 || true
        fi
    fi

    if [[ "$had_fstab" == "1" && -f "$FSTAB" ]]; then
        local swap_ere
        swap_ere="$(printf '%s' "$swapfile" | sed 's/[.[\\*^$+?(){}|]/\\&/g')"
        if grep -Eq "^#[[:space:]]*${swap_ere}[[:space:]]" "$FSTAB"; then
            log "Re-enabling $swapfile in $FSTAB"
            sed -i -E "s|^#[[:space:]]*${swap_ere}[[:space:]]|${swapfile} |" "$FSTAB"
            if command -v restorecon >/dev/null 2>&1; then
                restorecon -v "$FSTAB" >> "$LOG_FILE" 2>&1 || true
            fi
        fi
        systemctl daemon-reload
        if [[ -e "$swapfile" ]]; then
            if ! grep -Fq "$swapfile" "$SWAPS_FILE" 2>/dev/null; then
                log "Activating swapfile: swapon $swapfile"
                swapon "$swapfile"
            else
                log "Swapfile $swapfile is already active"
            fi
        fi
    fi
}

self_cleanup() {
    local esp="$1"
    local completed_json="$STATE_DIR/completed.json"
    local now_iso
    now_iso="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo unknown)"
    mkdir -p "$STATE_DIR"
    printf '{"status":"completed","completedAt":"%s"}\n' "$now_iso" > "${completed_json}.tmp"
    mv -f "${completed_json}.tmp" "$completed_json"
    rm -f "$STATE_DIR/state.env" "$STATE_DIR/shrunk-reboot-count" "$STATE_DIR/fstab.pre-reclaim"

    if [[ ! -f "$esp/aurora/whole-disk/grow-luks.json" && ! -f "$esp/aurora/whole-disk/removed.json" ]]; then
        log "Disabling aurora-whole-disk boot services and removing experimental opt-in flag"
        systemctl disable aurora-whole-disk-move.service aurora-whole-disk-claim.service >/dev/null 2>&1 || true
        rm -f "$ETC_DIR/whole-disk-experimental"
    fi

    log "Self-cleaning aurora-j715-whole-disk-auto.service and helper script"
    systemctl disable aurora-j715-whole-disk-auto.service >/dev/null 2>&1 || true
    rm -f "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service"
    rm -f "$SBIN_DIR/aurora-j715-whole-disk-auto.sh"
    systemctl daemon-reload >/dev/null 2>&1 || true
    sync 2>/dev/null || true
}

main() {
    local state_file="$STATE_DIR/state.env"
    if [[ ! -f "$state_file" ]]; then
        log "No active state file ($state_file); nothing to do."
        exit 0
    fi
    # shellcheck disable=SC1090
    source "$state_file"

    local esp
    if ! esp="$(find_esp)"; then
        log "ERROR: Could not locate EFI System Partition mountpoint."
        dump_diagnostics
        exit 1
    fi
    log "Started autonomous whole-disk handoff (ESP=$esp)"

    # aurora-whole-disk-claim.service is Type=exec, so systemd marks it active
    # before it finishes shrinking/growing. Wait until both claim and grow-luks settle.
    if ! wait_for_unit_idle "aurora-whole-disk-claim.service"; then
        dump_diagnostics
        exit 1
    fi
    if ! wait_for_unit_idle "aurora-whole-disk-grow-luks.service"; then
        dump_diagnostics
        exit 1
    fi

    local claim_active claim_result grow_active
    claim_active="$(unit_prop "aurora-whole-disk-claim.service" ActiveState)"
    claim_result="$(unit_prop "aurora-whole-disk-claim.service" Result)"
    grow_active="$(unit_prop "aurora-whole-disk-grow-luks.service" ActiveState)"

    local removed_json="$esp/aurora/whole-disk/removed.json"
    local claimed_json="$esp/aurora/whole-disk/claimed.json"
    local grow_json="$esp/aurora/whole-disk/grow-luks.json"
    local phase=""
    if [[ -f "$claimed_json" ]]; then
        phase="$(read_json_field "$claimed_json" phase || true)"
    fi
    log "Observed state: phase='${phase:-none}' removed.json=$([[ -f "$removed_json" ]] && echo present || echo absent) grow-luks.json=$([[ -f "$grow_json" ]] && echo present || echo absent) claim=${claim_active}/${claim_result} grow=${grow_active}"

    # Branch A: Boot 1 finished shrinking Btrfs -> reboot once into Boot 2 encrypted move.
    if [[ "$phase" == "root-shrunk" && -f "$removed_json" && "$claim_active" != "failed" && "$claim_result" == "success" ]]; then
        local counter_file="$STATE_DIR/shrunk-reboot-count"
        local count=0
        if [[ -f "$counter_file" ]]; then
            IFS= read -r count < "$counter_file" || count=0
        fi
        if ! [[ "$count" =~ ^[0-9]+$ ]]; then
            count=1
        fi
        if (( count >= 1 )); then
            log "ERROR: Anti-loop protection triggered: shrunk-reboot-count=$count (>= 1) while still at phase=root-shrunk. Refusing automatic reboot."
            dump_diagnostics
            mirror_log_to_usb
            exit 1
        fi
        printf '%d\n' "$(( count + 1 ))" > "${counter_file}.tmp"
        mv -f "${counter_file}.tmp" "$counter_file"
        sync 2>/dev/null || true
        log "Boot 1 Btrfs shrink complete (phase=root-shrunk); rebooting automatically into Boot 2 encrypted root move in ${REBOOT_DELAY}s..."
        mirror_log_to_usb
        if (( REBOOT_DELAY > 0 )); then
            sleep "$REBOOT_DELAY"
        fi
        sync 2>/dev/null || true
        exec systemctl --no-block reboot
    fi

    # Branch B: Boot 3 complete -> restore swapfile, log completion, self-clean.
    if [[ "$phase" == "claimed" && ! -f "$removed_json" && ! -f "$grow_json" && "$claim_active" != "failed" && "$grow_active" != "failed" ]]; then
        log "Boot 3 whole-disk claim complete (phase=claimed, removed.json cleared). Restoring swapfile and finishing..."
        restore_swapfile
        {
            echo "--- Completion Report ---"
            swapon --show 2>&1 || true
            lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINT 2>&1 || true
            btrfs filesystem usage -h "$ROOT_MNT" 2>&1 || true
        } >> "$LOG_FILE" 2>&1
        log "Whole-disk reclaim and swapfile restore SUCCEEDED."
        mirror_log_to_usb
        self_cleanup "$esp"
        exit 0
    fi

    # Branch C: Failure or unexpected state — NEVER reboot.
    log "ERROR: Reclaim did not reach an expected handoff/completion state (phase='${phase:-none}', claim=${claim_active}/${claim_result}, grow=${grow_active}). Refusing to reboot."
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
SBIN_DIR="${AURORA_AUTO_SBIN_DIR:-/usr/local/sbin}"
WHOLE_DISK_BIN="${AURORA_AUTO_WHOLE_DISK_BIN:-/usr/bin/aurora-whole-disk}"
WHOLE_DISK_PY="${AURORA_AUTO_WHOLE_DISK_PY:-/usr/lib/aurora-whole-disk/aurora_whole_disk.py}"
REBOOT_DELAY="${AURORA_AUTO_REBOOT_DELAY:-10}"
PYTHON_BIN="${AURORA_AUTO_PYTHON:-}"
if [[ -z "$PYTHON_BIN" ]]; then
    if [[ -x /usr/bin/python3 ]]; then
        PYTHON_BIN="/usr/bin/python3"
    else
        PYTHON_BIN="python3"
    fi
fi

log() {
    local ts msg
    ts="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo unknown)"
    msg="[$ts] $*"
    printf '%s\n' "$msg"
    if [[ "$MODE" != "status" && "$MODE" != "dry-run" ]]; then
        mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
        printf '%s\n' "$msg" >> "$LOG_FILE" 2>/dev/null || true
    fi
}

mirror_log_to_usb() {
    if [[ -d "$USB_LOGS_DIR" && -w "$USB_LOGS_DIR" && -f "$LOG_FILE" ]]; then
        local ts
        ts="$(date '+%Y%m%d-%H%M%S' 2>/dev/null || echo latest)"
        cp "$LOG_FILE" "$USB_LOGS_DIR/fedora-finish-${ts}.log" 2>/dev/null || true
        sync 2>/dev/null || true
    fi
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

read_json_field() {
    local file="$1" key="$2"
    [[ -r "$file" ]] || return 1
    "$PYTHON_BIN" - "$file" "$key" <<'PY'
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

validate_removed_json() {
    local file="$1"
    [[ -r "$file" ]] || return 1
    "$PYTHON_BIN" - "$file" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        obj = json.load(f)
except Exception as e:
    print(f"invalid JSON: {e}", file=sys.stderr)
    sys.exit(1)
if not isinstance(obj, dict) or obj.get("schema") != 1 or obj.get("phase") != "removed":
    print(f"unexpected removed.json schema={obj.get('schema') if isinstance(obj, dict) else None!r} phase={obj.get('phase') if isinstance(obj, dict) else None!r}", file=sys.stderr)
    sys.exit(1)
PY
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
    [[ -r "$SWAPS_FILE" ]] || return 0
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
    done < "$SWAPS_FILE"
}

escape_ere() {
    printf '%s' "$1" | sed 's/[.[\\*^$+?(){}|]/\\&/g'
}

show_status() {
    local esp=""
    esp="$(find_esp || true)"
    echo "================================================================"
    echo "  J715 Whole-Disk Step 3 Status (Read-Only)"
    echo "================================================================"
    echo "ESP path:        ${esp:-unknown}"
    if [[ -n "$esp" ]]; then
        if [[ -r "$esp/aurora/whole-disk/removed.json" ]]; then
            echo "removed.json:    PRESENT (phase=$(read_json_field "$esp/aurora/whole-disk/removed.json" phase || echo invalid))"
        elif [[ -d "$esp" && ! -r "$esp" ]]; then
            echo "removed.json:    unreadable without root (run with sudo for full ESP inspection)"
        else
            echo "removed.json:    absent (Step 2 in 1TR has not removed macOS yet, or claim already finished)"
        fi
        if [[ -r "$esp/aurora/whole-disk/claimed.json" ]]; then
            echo "claimed.json:    PRESENT (phase=$(read_json_field "$esp/aurora/whole-disk/claimed.json" phase || echo invalid))"
        elif [[ -d "$esp" && -r "$esp" ]]; then
            echo "claimed.json:    absent"
        fi
    fi
    echo "Experimental:    $([[ -f "$ETC_DIR/whole-disk-experimental" ]] && echo ENABLED || echo disabled)"
    echo "Swapfile:        $([[ -e "$SWAPFILE" ]] && stat -c 'present (%s bytes)' "$SWAPFILE" 2>/dev/null || echo absent)"
    if [[ -r "$FSTAB" ]]; then
        local swap_ere
        swap_ere="$(escape_ere "$SWAPFILE")"
        if grep -Eq "^${swap_ere}[[:space:]]" "$FSTAB"; then
            echo "fstab swap:      active entry"
        elif grep -Eq "^#[[:space:]]*${swap_ere}[[:space:]]" "$FSTAB"; then
            echo "fstab swap:      commented out"
        else
            echo "fstab swap:      not listed"
        fi
    fi
    local active_swaps
    active_swaps="$(root_swap_entries | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    echo "Active root swap: ${active_swaps:-none}"
    local auto_state="none"
    if [[ -f "$STATE_DIR/state.env" ]]; then
        auto_state="ACTIVE"
    elif [[ -f "$STATE_DIR/completed.json" ]]; then
        auto_state="COMPLETED"
    fi
    echo "Auto state dir:  $auto_state"
    if command -v systemctl >/dev/null 2>&1; then
        local u u_state
        for u in aurora-whole-disk-move.service aurora-whole-disk-claim.service aurora-j715-whole-disk-auto.service; do
            u_state="$(systemctl is-enabled "$u" 2>/dev/null || true)"
            [[ -n "$u_state" ]] || u_state="not-installed"
            printf 'Unit %-38s %s\n' "$u:" "$u_state"
        done
    fi
    if command -v btrfs >/dev/null 2>&1; then
        echo "--- Btrfs filesystem df ($ROOT_MNT) ---"
        btrfs filesystem df "$ROOT_MNT" 2>&1 || true
    fi
}

restore_swap_explicit() {
    local size_spec="24g"
    if [[ -r "$STATE_DIR/state.env" ]]; then
        # shellcheck source=/dev/null
        source "$STATE_DIR/state.env"
        size_spec="${SWAP_SIZE_SPEC:-24g}"
    fi
    log "Running manual swapfile restore ($SWAPFILE, size=$size_spec)..."
    if [[ ! -e "$SWAPFILE" ]]; then
        mkdir -p "$(dirname "$SWAPFILE")"
        btrfs filesystem mkswapfile --size "$size_spec" "$SWAPFILE"
    fi
    if command -v restorecon >/dev/null 2>&1; then
        restorecon -v "$SWAPFILE" || true
    fi
    local swap_ere
    swap_ere="$(escape_ere "$SWAPFILE")"
    if [[ -f "$FSTAB" ]] && grep -Eq "^#[[:space:]]*${swap_ere}[[:space:]]" "$FSTAB"; then
        sed -i -E "s|^#[[:space:]]*${swap_ere}[[:space:]]|${SWAPFILE} |" "$FSTAB"
        if command -v restorecon >/dev/null 2>&1; then
            restorecon -v "$FSTAB" || true
        fi
    fi
    systemctl daemon-reload
    if ! grep -Fq "$SWAPFILE" "$SWAPS_FILE" 2>/dev/null; then
        swapon "$SWAPFILE"
    fi
    swapon --show 2>&1 || true
    log "Swapfile restore complete."
}

run_upstream_preflight() {
    local esp="$1"
    if [[ -n "${AURORA_AUTO_PREFLIGHT_CMD:-}" ]]; then
        "$AURORA_AUTO_PREFLIGHT_CMD" "$esp"
        return $?
    fi
    # Exact read-only post-1TR preflight directly against aurora_whole_disk.py:
    # check_record -> v2_stage -> crypt_problem (or migrate_problem for plain Btrfs).
    "$PYTHON_BIN" - "$WHOLE_DISK_PY" "$ROOT_MNT" "$esp" <<'PY'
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
stage = st["stage"]
plan = st["plan"]
print(f"Preflight v2_stage: stage={stage} encrypted={bool(crypt)}")

if stage == "root-resize":
    print("Root is already moved and ready for final resize.")
    sys.exit(0)

root_part = next(p for p in gpt["parts"] if p["uuid"] == plan["root"]["uuid"])
hole = plan["newRoot"]["size"]
if crypt:
    problem = wd.crypt_problem(root, crypt, root_part, hole)
    if problem:
        print(f"PREFLIGHT REFUSED (crypt_problem): {problem}", file=sys.stderr)
        sys.exit(2)
    devs_info = wd.btrfs_devs(root)
    room = wd.crypt_fs_room(crypt, hole)
    print(
        f"Preflight PASSED: btrfs_allocated={devs_info[0]['used']:,} B, "
        f"limit={room - wd.MIN_CLAIM:,} B, shrink_target={room:,} B, hole={hole:,} B"
    )
else:
    problem = wd.migrate_problem(root, disk, gpt, root_part, hole)
    if problem:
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
    restore_swap_explicit
    exit 0
fi

if [[ "$MODE" == "dry-run" ]]; then
    show_status
    echo
    if [[ "${EUID:-$(id -u)}" -ne 0 && "${AURORA_AUTO_SKIP_SUDO:-0}" != "1" ]]; then
        echo "Dry-run note: run with sudo for full ESP/GPT/aurora-whole-disk preflight inspection."
        exit 0
    fi
    ESP="$(find_esp || true)"
    if [[ -n "$ESP" && -f "$ESP/aurora/whole-disk/claimed.json" && ! -f "$ESP/aurora/whole-disk/removed.json" ]]; then
        c_phase="$(read_json_field "$ESP/aurora/whole-disk/claimed.json" phase || true)"
        if [[ "$c_phase" == "claimed" ]]; then
            echo "Dry-run: whole-disk reclaim is ALREADY complete (phase=claimed). Running Step 3 would only ensure swapfile restore & cleanup."
            exit 0
        fi
    fi
    if [[ -z "$ESP" || ! -f "$ESP/aurora/whole-disk/removed.json" ]]; then
        echo "Dry-run: removed.json is NOT present on ESP ($ESP). Steps 1 & 2 (macOS + 1TR remove-macos) have not been completed yet."
        echo "Dry-run: Step 3 would safely REFUSE with zero mutations."
        if [[ -x "$WHOLE_DISK_BIN" ]]; then
            echo "--- aurora-whole-disk plan (read-only) ---"
            env AURORA_WHOLE_DISK_EXPERIMENTAL=1 "$WHOLE_DISK_BIN" plan || true
        fi
        exit 0
    fi
    validate_removed_json "$ESP/aurora/whole-disk/removed.json"
    echo "Dry-run: valid removed.json detected at $ESP/aurora/whole-disk/removed.json."
    echo "Dry-run: running live upstream preflight (note: active swapfile on / is expected to be flagged until Step 3 disables it)..."
    run_upstream_preflight "$ESP" || true
    if [[ -x "$WHOLE_DISK_BIN" ]]; then
        env AURORA_WHOLE_DISK_EXPERIMENTAL=1 "$WHOLE_DISK_BIN" plan || true
    fi
    echo "Dry-run complete: nothing was modified."
    exit 0
fi

# === EXECUTE MODE ===
log "================================================================"
log "  Step 3/3: Autonomous Fedora Whole-Disk Reclaim (J715)"
log "================================================================"

if [[ ! -x "$WHOLE_DISK_BIN" || ! -f "$WHOLE_DISK_PY" ]]; then
    log "ERROR: aurora-whole-disk is not installed ($WHOLE_DISK_BIN / $WHOLE_DISK_PY)."
    exit 1
fi

ESP="$(find_esp || true)"
if [[ -z "$ESP" || ! -d "$ESP" ]]; then
    log "ERROR: Could not find mounted EFI System Partition (/boot/efi, /boot, or /efi)."
    exit 1
fi
log "EFI System Partition: $ESP"

REMOVED_JSON="$ESP/aurora/whole-disk/removed.json"
CLAIMED_JSON="$ESP/aurora/whole-disk/claimed.json"

# Idempotent completion check: if already claimed and removed.json gone, just restore swap & clean up.
if [[ -f "$CLAIMED_JSON" && ! -f "$REMOVED_JSON" ]]; then
    claimed_phase="$(read_json_field "$CLAIMED_JSON" phase || true)"
    if [[ "$claimed_phase" == "claimed" ]]; then
        log "Whole-disk reclaim is ALREADY complete (phase=claimed, removed.json absent)."
        restore_swap_explicit
        systemctl disable aurora-whole-disk-move.service aurora-whole-disk-claim.service aurora-j715-whole-disk-auto.service >/dev/null 2>&1 || true
        rm -f "$ETC_DIR/whole-disk-experimental" "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" "$SBIN_DIR/aurora-j715-whole-disk-auto.sh" "$STATE_DIR/state.env" "$STATE_DIR/shrunk-reboot-count" "$STATE_DIR/fstab.pre-reclaim"
        systemctl daemon-reload >/dev/null 2>&1 || true
        mirror_log_to_usb
        log "Idempotent post-claim cleanup finished. No reboot needed."
        exit 0
    fi
fi

# Fail closed if Step 2 (1TR remove-macos) has not written a valid removed.json!
if [[ ! -f "$REMOVED_JSON" ]]; then
    log "ERROR: $REMOVED_JSON does not exist."
    log "       Complete Step 1 (1-PREPARE-IN-MACOS.command in macOS) and Step 2"
    log "       (sh /Volumes/AURORA1TR/go in paired 1TR) first. Nothing was modified."
    exit 1
fi
if ! validate_removed_json "$REMOVED_JSON"; then
    log "ERROR: $REMOVED_JSON is invalid or incomplete. Nothing was modified."
    exit 1
fi
log "Verified valid removal record: $REMOVED_JSON"

# Track rollback state so ANY error before full arming cleanly restores swapfile & fstab.
ROLLBACK_ARMED=0
SWAP_WAS_ACTIVE=0
SWAP_HAD_FSTAB=0
SWAP_WAS_REMOVED=0
SWAP_SIZE_BYTES=0
SWAP_SIZE_SPEC="24g"
CREATED_EXP_FLAG=0
INSTALLED_AUTO_UNIT=0
MOVE_WAS_ENABLED=0
CLAIM_WAS_ENABLED=0
TRIED_ENABLE_RECLAIM_UNITS=0

# shellcheck disable=SC2329  # invoked via trap
rollback_on_exit() {
    local rc=$?
    if (( ROLLBACK_ARMED == 1 )); then
        log "WARNING: Step 3 aborted (exit $rc) before completion — rolling back swapfile, fstab, and services..."
        # Disable any newly enabled reclaim services BEFORE removing whole-disk-experimental.
        if (( TRIED_ENABLE_RECLAIM_UNITS == 1 )); then
            if (( MOVE_WAS_ENABLED == 0 )); then
                systemctl disable aurora-whole-disk-move.service >/dev/null 2>&1 || true
            fi
            if (( CLAIM_WAS_ENABLED == 0 )); then
                systemctl disable aurora-whole-disk-claim.service >/dev/null 2>&1 || true
            fi
        fi
        if (( INSTALLED_AUTO_UNIT == 1 )); then
            systemctl disable aurora-j715-whole-disk-auto.service >/dev/null 2>&1 || true
            rm -f "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" "$SBIN_DIR/aurora-j715-whole-disk-auto.sh"
        fi
        if (( CREATED_EXP_FLAG == 1 )); then
            rm -f "$ETC_DIR/whole-disk-experimental"
        fi
        if (( SWAP_WAS_REMOVED == 1 )) && [[ ! -e "$SWAPFILE" ]]; then
            log "Rollback: recreating $SWAPFILE (size=$SWAP_SIZE_SPEC)..."
            mkdir -p "$(dirname "$SWAPFILE")" 2>/dev/null || true
            btrfs filesystem mkswapfile --size "$SWAP_SIZE_SPEC" "$SWAPFILE" >> "$LOG_FILE" 2>&1 || true
            if command -v restorecon >/dev/null 2>&1; then
                restorecon -v "$SWAPFILE" >> "$LOG_FILE" 2>&1 || true
            fi
        fi
        if [[ -f "$STATE_DIR/fstab.pre-reclaim" ]]; then
            if cp "$STATE_DIR/fstab.pre-reclaim" "$FSTAB" 2>/dev/null; then
                rm -f "$STATE_DIR/fstab.pre-reclaim"
            fi
            if command -v restorecon >/dev/null 2>&1; then
                restorecon -v "$FSTAB" >> "$LOG_FILE" 2>&1 || true
            fi
        elif (( SWAP_HAD_FSTAB == 1 )) && [[ -f "$FSTAB" ]]; then
            local rb_swap_ere
            rb_swap_ere="$(escape_ere "$SWAPFILE")"
            sed -i -E "s|^#[[:space:]]*${rb_swap_ere}[[:space:]]|${SWAPFILE} |" "$FSTAB" 2>/dev/null || true
        fi
        systemctl daemon-reload >/dev/null 2>&1 || true
        if (( SWAP_WAS_ACTIVE == 1 )) && [[ -e "$SWAPFILE" ]]; then
            swapon "$SWAPFILE" >> "$LOG_FILE" 2>&1 || true
        fi
        rm -f "$STATE_DIR/state.env"
        mirror_log_to_usb
        log "Rollback complete. System returned to pre-Step-3 state."
    fi
}
trap rollback_on_exit EXIT

# Inspect current swapfile & fstab state before making any change.
mkdir -p "$STATE_DIR"
chmod 0700 "$STATE_DIR"

if [[ -f "$FSTAB" && ! -f "$STATE_DIR/fstab.pre-reclaim" ]]; then
    cp "$FSTAB" "$STATE_DIR/fstab.pre-reclaim"
    chmod 0600 "$STATE_DIR/fstab.pre-reclaim"
fi

SWAPFILE_ERE="$(escape_ere "$SWAPFILE")"
if [[ -f "$FSTAB" ]] && grep -Eq "^#?[[:space:]]*${SWAPFILE_ERE}[[:space:]]" "$FSTAB"; then
    SWAP_HAD_FSTAB=1
fi
if [[ -r "$SWAPS_FILE" ]] && grep -Fq "$SWAPFILE" "$SWAPS_FILE"; then
    SWAP_WAS_ACTIVE=1
fi
if [[ -f "$SWAPFILE" ]]; then
    SWAP_SIZE_BYTES="$(stat -c %s "$SWAPFILE" 2>/dev/null || echo 0)"
    if (( SWAP_SIZE_BYTES > 0 )); then
        SWAP_SIZE_SPEC="$(compute_swap_size_spec "$SWAP_SIZE_BYTES")"
    fi
fi

# If re-running after a previous partial run already recorded SWAP_SIZE_SPEC, preserve it.
if [[ -r "$STATE_DIR/state.env" ]]; then
    # shellcheck source=/dev/null
    source "$STATE_DIR/state.env"
    SWAP_HAD_FSTAB="${SWAP_HAD_FSTAB_ENTRY:-$SWAP_HAD_FSTAB}"
    SWAP_WAS_REMOVED="${SWAP_WAS_REMOVED:-0}"
    SWAP_SIZE_BYTES="${SWAP_SIZE_BYTES:-0}"
    SWAP_SIZE_SPEC="${SWAP_SIZE_SPEC:-24g}"
fi

log "Swapfile state: path=$SWAPFILE active=$SWAP_WAS_ACTIVE fstab=$SWAP_HAD_FSTAB size=${SWAP_SIZE_BYTES}B (${SWAP_SIZE_SPEC})"

# Arm automatic rollback before first mutation.
ROLLBACK_ARMED=1

# 1. Disable swapfile cleanly (comment fstab + swapoff + daemon-reload, NEVER mask alone).
if (( SWAP_WAS_ACTIVE == 1 )); then
    log "[1/5] Turning off swapfile: swapoff $SWAPFILE"
    swapoff "$SWAPFILE"
fi
if [[ -f "$FSTAB" ]] && grep -Eq "^${SWAPFILE_ERE}[[:space:]]" "$FSTAB"; then
    log "[1/5] Commenting out $SWAPFILE in $FSTAB (preserving swap.target consistency)"
    sed -i -E "s|^${SWAPFILE_ERE}[[:space:]]|# ${SWAPFILE} |" "$FSTAB"
    if command -v restorecon >/dev/null 2>&1; then
        restorecon -v "$FSTAB" >> "$LOG_FILE" 2>&1 || true
    fi
fi
systemctl daemon-reload

# 2. Temporarily delete swapfile and balance Btrfs to maximize shrink headroom (~27 GB).
if [[ -f "$SWAPFILE" ]]; then
    log "[2/5] Temporarily removing $SWAPFILE (${SWAP_SIZE_SPEC}) and balancing Btrfs for shrink headroom..."
    rm -f "$SWAPFILE"
    SWAP_WAS_REMOVED=1
    btrfs balance start -dusage=50 "$ROOT_MNT" >> "$LOG_FILE" 2>&1 || true
else
    log "[2/5] Swapfile $SWAPFILE not present; checking Btrfs usage..."
fi

# Verify no swap remains active on the root filesystem.
REMAINING_ROOT_SWAP="$(root_swap_entries)"
if [[ -n "$REMAINING_ROOT_SWAP" ]]; then
    log "ERROR: Active swap still resides on root filesystem ($ROOT_MNT): $REMAINING_ROOT_SWAP"
    log "       Turn off all swap on / before running Step 3."
    exit 1
fi

# Persist state.env (atomic write with safe shell quoting).
{
    printf 'SWAPFILE_PATH=%q\n' "$SWAPFILE"
    printf 'SWAP_HAD_FSTAB_ENTRY=%q\n' "$SWAP_HAD_FSTAB"
    printf 'SWAP_WAS_REMOVED=%q\n' "$SWAP_WAS_REMOVED"
    printf 'SWAP_SIZE_BYTES=%q\n' "$SWAP_SIZE_BYTES"
    printf 'SWAP_SIZE_SPEC=%q\n' "$SWAP_SIZE_SPEC"
    printf 'USB_LOGS_DIR=%q\n' "$USB_LOGS_DIR"
} > "$STATE_DIR/state.env.tmp"
chmod 0600 "$STATE_DIR/state.env.tmp"
mv -f "$STATE_DIR/state.env.tmp" "$STATE_DIR/state.env"

# 3. Exact upstream read-only preflight verification (rolls back swapfile on failure!).
log "[3/5] Running exact aurora_whole_disk.py preflight (v2_stage + crypt_problem + plan)..."
run_upstream_preflight "$ESP" 2>&1 | while IFS= read -r _pf_line; do log "  $_pf_line"; done
if [[ -x "$WHOLE_DISK_BIN" ]]; then
    env AURORA_WHOLE_DISK_EXPERIMENTAL=1 "$WHOLE_DISK_BIN" plan >> "$LOG_FILE" 2>&1
fi
log "Preflight PASSED cleanly!"

# 4. Install self-cleaning multi-boot handoff worker & systemd service.
log "[4/5] Installing autonomous multi-boot handoff worker & service..."
mkdir -p "$SBIN_DIR" "$SYSTEMD_DIR" "$ETC_DIR"
emit_finalizer > "$SBIN_DIR/aurora-j715-whole-disk-auto.sh"
chmod 0755 "$SBIN_DIR/aurora-j715-whole-disk-auto.sh"

cat > "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" <<EOF
[Unit]
Description=Aurora J715 autonomous whole-disk multi-boot handoff & swapfile restore
ConditionPathExists=${STATE_DIR}/state.env
After=local-fs.target aurora-whole-disk-claim.service aurora-whole-disk-grow-luks.service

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
INSTALLED_AUTO_UNIT=1

if command -v restorecon >/dev/null 2>&1; then
    restorecon -v "$SBIN_DIR/aurora-j715-whole-disk-auto.sh" "$SYSTEMD_DIR/aurora-j715-whole-disk-auto.service" "$STATE_DIR" >> "$LOG_FILE" 2>&1 || true
fi

# 5. Arm whole-disk experimental opt-in & enable all three boot services.
log "[5/5] Arming /etc/aurora/whole-disk-experimental and enabling reclaim services..."
if [[ "$(systemctl is-enabled aurora-whole-disk-move.service 2>/dev/null || true)" == "enabled" ]]; then
    MOVE_WAS_ENABLED=1
fi
if [[ "$(systemctl is-enabled aurora-whole-disk-claim.service 2>/dev/null || true)" == "enabled" ]]; then
    CLAIM_WAS_ENABLED=1
fi
if [[ ! -f "$ETC_DIR/whole-disk-experimental" ]]; then
    : > "$ETC_DIR/whole-disk-experimental"
    CREATED_EXP_FLAG=1
fi
systemctl daemon-reload
TRIED_ENABLE_RECLAIM_UNITS=1
systemctl enable \
    aurora-whole-disk-move.service \
    aurora-whole-disk-claim.service \
    aurora-j715-whole-disk-auto.service >> "$LOG_FILE" 2>&1

# Everything is safely armed — disarm rollback before exit/reboot!
ROLLBACK_ARMED=0
sync 2>/dev/null || true
mirror_log_to_usb

log ""
log "================================================================"
log "  AUTONOMOUS 3-BOOT RECLAIM ARMED!"
log "================================================================"
log "What happens automatically across the next 3 boots"
log "(you ONLY enter your LUKS passphrase at each boot):"
log "  - Boot 1: Moves stub+ESP+/boot into gap, shrinks Btrfs online,"
log "            then auto-reboots into Boot 2."
log "  - Boot 2: Freezes /, copies encrypted root into gap (SHA-256"
log "            verified), updates GPT, and restarts immediately."
log "  - Boot 3: Expands Btrfs to full ~453 GiB, recreates & enables"
log "            your ${SWAP_SIZE_SPEC} swapfile, logs completion, and cleans up."
log ""
log "Logs: $LOG_FILE"

if (( NO_REBOOT == 1 )); then
    log "--no-reboot specified: everything is armed. Reboot whenever ready."
    exit 0
fi

if (( ASSUME_YES == 0 )) && [[ -t 0 ]]; then
    if (( REBOOT_DELAY > 0 )); then
        log "Rebooting into Boot 1 in ${REBOOT_DELAY} seconds (press Ctrl+C to cancel)..."
        sleep "$REBOOT_DELAY"
    fi
fi

log "Initiating reboot into Boot 1 now..."
sync 2>/dev/null || true
exec systemctl reboot
