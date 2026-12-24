#!/bin/bash
# SPDX-License-Identifier: MIT
# Read-only paired-1TR preflight and #423 diagnostic script for Recovery Terminal.
# Bash 3.2-safe; uses only Recovery-available tools and shell builtins.
# (No cat, grep, dirname, mkdir, tr, shasum, cmp, declare -A, or mapfile.)

set -u
export LC_ALL=C
PATH="${PATH:+${PATH}:}/usr/bin:/bin:/usr/sbin:/sbin"

usage() {
    echo "usage: bash j715-1tr-preflight.sh [options] [VOLUME]"
    echo
    echo "  VOLUME              target Aurora System volume (name under /Volumes, or path)"
    echo "  --volume VOLUME     same as positional VOLUME"
    echo "  --group UUID        override APFS Volume Group UUID"
    echo "  --data UUID_OR_DEV  override Aurora Data volume UUID or BSD device"
    echo "  --log FILE          diagnostic log path (default: \${TMPDIR:-/tmp}/j715-1tr-preflight.log)"
    echo "  --install-log FILE  path to install.log (default: /var/log/install.log)"
    echo "  --log-last DUR      duration for 'log show --last' (default: 2h)"
    echo "  -h, --help          show this help"
}

VOLUME=""
GROUP=""
DATA_TARGET=""
LOG=""
INSTALL_LOG="/var/log/install.log"
LOG_LAST="2h"

while [ $# -gt 0 ]; do
    case "$1" in
        --volume|--group|--data|--log|--install-log|--log-last)
            [ $# -ge 2 ] || { usage; exit 2; }
            case "$1" in
                --volume) VOLUME="$2" ;;
                --group) GROUP="$2" ;;
                --data) DATA_TARGET="$2" ;;
                --log) LOG="$2" ;;
                --install-log) INSTALL_LOG="$2" ;;
                --log-last) LOG_LAST="$2" ;;
            esac
            shift ;;
        -h|--help)
            usage
            exit 0 ;;
        --)
            shift
            break ;;
        -*)
            echo "unknown option: $1" >&2
            usage >&2
            exit 2 ;;
        *)
            if [ -n "$VOLUME" ]; then
                echo "unexpected argument: $1" >&2
                usage >&2
                exit 2
            fi
            VOLUME="$1" ;;
    esac
    shift
done

if [ $# -gt 0 ]; then
    if [ $# -gt 1 ] || [ -n "$VOLUME" ]; then
        echo "unexpected arguments: $*" >&2
        usage >&2
        exit 2
    fi
    VOLUME="$1"
fi

[ -n "$LOG" ] || LOG="${TMPDIR:-/tmp}/j715-1tr-preflight.log"

# Dynamically check Recovery-available tools before using them.
HAVE_BPUTIL=0
HAVE_DISKUTIL=0
HAVE_NVRAM=0
HAVE_SYSTEM_PROFILER=0
HAVE_LOG=0
HAVE_MD5=0
HAVE_SED=0
HAVE_TEE=0
HAVE_DATE=0
HAVE_AWK=0
HAVE_PLUTIL=0

for tool in bputil diskutil nvram system_profiler log md5 sed tee date awk plutil; do
    if command -v "$tool" >/dev/null 2>&1; then
        case "$tool" in
            bputil) HAVE_BPUTIL=1 ;;
            diskutil) HAVE_DISKUTIL=1 ;;
            nvram) HAVE_NVRAM=1 ;;
            system_profiler) HAVE_SYSTEM_PROFILER=1 ;;
            log) HAVE_LOG=1 ;;
            md5) HAVE_MD5=1 ;;
            sed) HAVE_SED=1 ;;
            tee) HAVE_TEE=1 ;;
            date) HAVE_DATE=1 ;;
            awk) HAVE_AWK=1 ;;
            plutil) HAVE_PLUTIL=1 ;;
        esac
    fi
done

now_stamp="unknown-date"
if [ "$HAVE_DATE" -eq 1 ]; then
    now_stamp=$(date 2>/dev/null || echo "unknown-date")
fi

if ! { echo ""; echo "=== j715-1tr-preflight.sh ($now_stamp) ==="; } >> "$LOG"; then
    echo "Cannot write diagnostic log: $LOG" >&2
    exit 2
fi

say() {
    if [ "$HAVE_TEE" -eq 1 ]; then
        printf '%s\n' "$*" | tee -a "$LOG"
    else
        printf '%s\n' "$*"
        printf '%s\n' "$*" >> "$LOG"
    fi
}

log_file_contents() {
    local src="$1"
    local line
    if [ "$HAVE_SED" -eq 1 ]; then
        sed -n 'p' "$src" >> "$LOG" 2>/dev/null || return 1
    else
        while IFS= read -r line || [ -n "$line" ]; do
            printf '%s\n' "$line" >> "$LOG"
        done < "$src"
    fi
}

upper_uuid() {
    if [ "$HAVE_AWK" -eq 1 ]; then
        printf '%s' "$1" | awk '{ print toupper($0) }'
    elif [ "$HAVE_SED" -eq 1 ]; then
        printf '%s' "$1" | sed 'y/abcdef/ABCDEF/'
    else
        printf '%s' "$1"
    fi
}

is_uuid() {
    [[ "$1" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]
}

plist_extract_stdin() {
    local xml_file="$1"
    local keypath="$2"
    local expect_type="${3:-string}"
    [ "$HAVE_PLUTIL" -eq 1 ] || return 1
    plutil -extract "$keypath" raw -expect "$expect_type" -o - "$xml_file" 2>/dev/null
}

TMP_BASE="${TMPDIR:-/tmp}/j715-preflight.$$"
TMP_INFO="${TMP_BASE}.info.plist"
TMP_DATA_INFO="${TMP_BASE}.datainfo.plist"
TMP_APFS="${TMP_BASE}.apfs.plist"
TMP_USERS="${TMP_BASE}.users.plist"
TMP_NVRAM="${TMP_BASE}.nvram.plist"
TMP_HW="${TMP_BASE}.hw.xml"
TMP_OUT="${TMP_BASE}.out.txt"
# shellcheck disable=SC2329  # invoked via trap
cleanup() {
    rm -f "$TMP_INFO" "$TMP_DATA_INFO" "$TMP_APFS" "$TMP_USERS" "$TMP_NVRAM" "$TMP_HW" "$TMP_OUT"
}
trap cleanup EXIT

say "== Environment & tool availability"
if [ -d /System/Installation/CDIS ]; then
    say "  env: recoveryOS (/System/Installation/CDIS present)"
else
    say "  env: not recoveryOS (/System/Installation/CDIS absent)"
fi
say "  euid: ${EUID:-unknown}"
for tool in bputil diskutil nvram system_profiler log md5 sed tee date awk plutil; do
    avail="missing"
    case "$tool" in
        bputil) [ "$HAVE_BPUTIL" -eq 1 ] && avail="ok" ;;
        diskutil) [ "$HAVE_DISKUTIL" -eq 1 ] && avail="ok" ;;
        nvram) [ "$HAVE_NVRAM" -eq 1 ] && avail="ok" ;;
        system_profiler) [ "$HAVE_SYSTEM_PROFILER" -eq 1 ] && avail="ok" ;;
        log) [ "$HAVE_LOG" -eq 1 ] && avail="ok" ;;
        md5) [ "$HAVE_MD5" -eq 1 ] && avail="ok" ;;
        sed) [ "$HAVE_SED" -eq 1 ] && avail="ok" ;;
        tee) [ "$HAVE_TEE" -eq 1 ] && avail="ok" ;;
        date) [ "$HAVE_DATE" -eq 1 ] && avail="ok" ;;
        awk) [ "$HAVE_AWK" -eq 1 ] && avail="ok" ;;
        plutil) [ "$HAVE_PLUTIL" -eq 1 ] && avail="ok" ;;
    esac
    say "  tool $tool: $avail"
done

SYS=""
if [ -n "$VOLUME" ]; then
    case "$VOLUME" in
        /*) SYS="$VOLUME" ;;
        *) SYS="/Volumes/$VOLUME" ;;
    esac
else
    for candidate in /Volumes/*; do
        [ -d "$candidate" ] || continue
        if [ -f "$candidate/Aurora/Recovery/InstallData/install-config.json" ] || \
           [ -f "$candidate/Aurora/Recovery/account-target.json" ]; then
            SYS="$candidate"
            break
        fi
    done
fi

CONTAINER=""
EXPECTED_OWNER_UID=""
ACCOUNT_PHASE=""
ACCOUNT_USER=""
ACCOUNT_GROUP=""
GROUP_MISMATCH=0
DATA_BINDING_FAILED=0
say ""
say "== Target installation discovery"
if [ -n "$SYS" ] && [ -d "$SYS" ]; then
    say "  system volume: $SYS"
    if [ "$HAVE_DISKUTIL" -eq 1 ]; then
        if diskutil info -plist "$SYS" > "$TMP_INFO" 2>/dev/null && [ -s "$TMP_INFO" ]; then
            CONTAINER=$(plist_extract_stdin "$TMP_INFO" "APFSContainerReference" string || true)
            if [ -z "$GROUP" ]; then
                GROUP=$(plist_extract_stdin "$TMP_INFO" "APFSVolumeGroupID" string || true)
            fi
        fi
        if [ -z "$GROUP" ] && [ "$HAVE_SED" -eq 1 ]; then
            GROUP=$(diskutil info "$SYS" 2>/dev/null | sed -n 's/^ *APFS Volume Group: *//p')
        fi
    fi
    if [ -z "$GROUP" ] && [ "$HAVE_PLUTIL" -eq 1 ] && [ -f "$SYS/Aurora/Recovery/InstallData/install-config.json" ]; then
        GROUP=$(plist_extract_stdin "$SYS/Aurora/Recovery/InstallData/install-config.json" "groupUUID" string || true)
    fi
    if [ "$HAVE_PLUTIL" -eq 1 ] && [ -f "$SYS/Aurora/Recovery/account-target.json" ]; then
        ACCOUNT_GROUP=$(plist_extract_stdin "$SYS/Aurora/Recovery/account-target.json" "target.groupUUID" string || true)
        EXPECTED_OWNER_UID=$(plist_extract_stdin "$SYS/Aurora/Recovery/account-target.json" "generatedUID" string || true)
        ACCOUNT_PHASE=$(plist_extract_stdin "$SYS/Aurora/Recovery/account-target.json" "phase" string || true)
        ACCOUNT_USER=$(plist_extract_stdin "$SYS/Aurora/Recovery/account-target.json" "username" string || true)
        if [ -z "$DATA_TARGET" ]; then
            DATA_TARGET=$(plist_extract_stdin "$SYS/Aurora/Recovery/account-target.json" "target.dataUUID" string || true)
        fi
        if [ -z "$GROUP" ] && [ -n "$ACCOUNT_GROUP" ]; then
            GROUP="$ACCOUNT_GROUP"
        fi
    fi
else
    say "  system volume: not found or not specified (pass VOLUME if mounted elsewhere)"
fi

if [ -n "$GROUP" ]; then
    GROUP=$(upper_uuid "$GROUP")
fi
if [ -n "$ACCOUNT_GROUP" ]; then
    ACCOUNT_GROUP=$(upper_uuid "$ACCOUNT_GROUP")
fi
if [ -n "$EXPECTED_OWNER_UID" ] && is_uuid "$EXPECTED_OWNER_UID"; then
    EXPECTED_OWNER_UID=$(upper_uuid "$EXPECTED_OWNER_UID")
fi
if [ -n "$GROUP" ] && [ -n "$ACCOUNT_GROUP" ] && [ "$GROUP" != "$ACCOUNT_GROUP" ]; then
    GROUP_MISMATCH=1
    say "  FAIL: volume group mismatch (system=$GROUP vs account-target.json=$ACCOUNT_GROUP)"
fi
if [ -n "$DATA_TARGET" ] && is_uuid "$DATA_TARGET"; then
    DATA_TARGET=$(upper_uuid "$DATA_TARGET")
fi
say "  container: ${CONTAINER:-unknown}"
say "  volume group: ${GROUP:-unknown}"
say "  configured recovery owner: ${ACCOUNT_USER:-unknown} (uid=${EXPECTED_OWNER_UID:-unbound}, phase=${ACCOUNT_PHASE:-unknown})"

# Verify any configured/provided DATA_TARGET against the installation's container
# and volume group via `diskutil info -plist` (matching RecoveryActions.swift).
if [ -n "$DATA_TARGET" ] && { [ -n "$CONTAINER" ] || [ -n "$GROUP" ]; } && \
   [ "$HAVE_DISKUTIL" -eq 1 ] && [ "$HAVE_PLUTIL" -eq 1 ]; then
    if diskutil info -plist "$DATA_TARGET" > "$TMP_DATA_INFO" 2>/dev/null && [ -s "$TMP_DATA_INFO" ]; then
        d_container=$(plist_extract_stdin "$TMP_DATA_INFO" "APFSContainerReference" string || true)
        d_group=$(plist_extract_stdin "$TMP_DATA_INFO" "APFSVolumeGroupID" string || true)
        if [ -n "$d_group" ]; then
            d_group=$(upper_uuid "$d_group")
        fi
        if { [ -n "$CONTAINER" ] && [ "$d_container" != "$CONTAINER" ]; } || \
           { [ -n "$GROUP" ] && [ "$d_group" != "$GROUP" ]; }; then
            DATA_BINDING_FAILED=1
            say "  FAIL: Data volume $DATA_TARGET failed container/group binding (got container=${d_container:-unknown}, group=${d_group:-unknown}; expected container=${CONTAINER:-any}, group=${GROUP:-any})"
            DATA_TARGET=""
        fi
    else
        DATA_BINDING_FAILED=1
        say "  FAIL: diskutil info -plist $DATA_TARGET failed; cannot verify Data volume container/group binding"
        DATA_TARGET=""
    fi
fi

# Fallback Data volume discovery via `diskutil apfs list -plist` + per-candidate
# `diskutil info -plist` (real macOS `apfs list -plist` omits APFSVolumeGroupID
# on volume rows, so each Data candidate is verified through `diskutil info`).
if [ -z "$DATA_TARGET" ] && [ "$DATA_BINDING_FAILED" -eq 0 ] && [ -n "$CONTAINER" ] && \
   [ "$HAVE_DISKUTIL" -eq 1 ] && [ "$HAVE_PLUTIL" -eq 1 ]; then
    if [ -z "$GROUP" ] || ! is_uuid "$GROUP"; then
        say "  FAIL: cannot bind Data volume in $CONTAINER without a valid volume group UUID"
    elif diskutil apfs list -plist "$CONTAINER" > "$TMP_APFS" 2>/dev/null && [ -s "$TMP_APFS" ]; then
        vol_count=$(plist_extract_stdin "$TMP_APFS" "Containers.0.Volumes" array || echo 0)
        case "$vol_count" in
            [0-9]|[0-9][0-9])
                data_match_count=0
                matched_data_uuid=""
                i=0
                while [ "$i" -lt "$vol_count" ]; do
                    role_count=$(plist_extract_stdin "$TMP_APFS" "Containers.0.Volumes.$i.Roles" array || echo 0)
                    is_data_role=0
                    case "$role_count" in
                        [0-9]|[0-9][0-9])
                            r=0
                            while [ "$r" -lt "$role_count" ]; do
                                r_val=$(plist_extract_stdin "$TMP_APFS" "Containers.0.Volumes.$i.Roles.$r" string || true)
                                if [ "$r_val" = "Data" ]; then
                                    is_data_role=1
                                    break
                                fi
                                r=$((r + 1))
                            done
                            ;;
                    esac
                    if [ "$is_data_role" -eq 1 ]; then
                        v_uuid=$(plist_extract_stdin "$TMP_APFS" "Containers.0.Volumes.$i.APFSVolumeUUID" string || true)
                        if [ -n "$v_uuid" ] && diskutil info -plist "$v_uuid" > "$TMP_DATA_INFO" 2>/dev/null && [ -s "$TMP_DATA_INFO" ]; then
                            d_container=$(plist_extract_stdin "$TMP_DATA_INFO" "APFSContainerReference" string || true)
                            d_group=$(plist_extract_stdin "$TMP_DATA_INFO" "APFSVolumeGroupID" string || true)
                            if [ -n "$d_group" ]; then
                                d_group=$(upper_uuid "$d_group")
                            fi
                            if [ "$d_container" = "$CONTAINER" ] && [ "$d_group" = "$GROUP" ]; then
                                matched_data_uuid=$(upper_uuid "$v_uuid")
                                data_match_count=$((data_match_count + 1))
                            fi
                        fi
                    fi
                    i=$((i + 1))
                done
                if [ "$data_match_count" -eq 1 ]; then
                    DATA_TARGET="$matched_data_uuid"
                elif [ "$data_match_count" -gt 1 ]; then
                    say "  FAIL: ambiguous Data volumes ($data_match_count matched in $CONTAINER for group $GROUP); pass --data"
                else
                    say "  FAIL: no Data volume in $CONTAINER matched volume group $GROUP"
                fi
                ;;
        esac
    fi
fi
say "  aurora data target: ${DATA_TARGET:-unknown}"

# Gate results: PASS | FAIL | WARN
STATUS_1TR="FAIL"
STATUS_OWNER="FAIL"
STATUS_PRK="FAIL"
STATUS_FMM="FAIL"
STATUS_DIAG="WARN"

say ""
say "== 1. Paired 1TR check (bputil -d -v)"
if [ "$HAVE_BPUTIL" -ne 1 ] || [ "$HAVE_AWK" -ne 1 ]; then
    say "  FAIL: bputil or awk unavailable"
elif [ -z "$GROUP" ] || ! is_uuid "$GROUP"; then
    say "  FAIL: missing or invalid APFS volume group UUID (pass --group UUID)"
else
    bputil -d -v "$GROUP" > "$TMP_OUT" 2>&1
    bp_rc=$?
    log_file_contents "$TMP_OUT"
    if [ "$bp_rc" -eq 0 ] && awk '
        index($0, ":") {
            key = substr($0, 1, index($0, ":") - 1)
            value = substr($0, index($0, ":") + 1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
            if (key == "Current OS environment") {
                current++
                if (tolower(value) != "one true recoveryos") badCurrent++
            } else if (key == "OS Type") {
                older++
                if (tolower(value) != "one true recoveryos") badOlder++
            }
            if (tolower(value) == "paired") paired++
            if (tolower(value) == "unpaired" || tolower(value) == "not paired") unpaired++
        }
        END { exit !((current ? !badCurrent : older && !badOlder) && paired && !unpaired) }
    ' "$TMP_OUT"; then
        STATUS_1TR="PASS"
        say "  PASS: 1TR is paired with volume group $GROUP"
    else
        say "  FAIL: not running in paired 1TR for volume group $GROUP (bputil rc=$bp_rc)"
    fi
fi

say ""
say "== 2. Aurora Data APFS users & recovery key check (diskutil apfs listUsers -plist)"
if [ "$HAVE_DISKUTIL" -ne 1 ] || [ "$HAVE_PLUTIL" -ne 1 ]; then
    say "  FAIL: diskutil or plutil unavailable"
elif [ -z "$DATA_TARGET" ]; then
    say "  FAIL: Aurora Data volume could not be identified (pass --data UUID_OR_DEV)"
else
    if diskutil apfs listUsers -plist "$DATA_TARGET" > "$TMP_USERS" 2>"$TMP_OUT" && [ -s "$TMP_USERS" ]; then
        user_count=$(plist_extract_stdin "$TMP_USERS" "Users" array || echo "")
        if [[ "$user_count" =~ ^[0-9]+$ ]] && [ "$user_count" -gt 0 ]; then
            local_owner_count=0
            matched_owner_count=0
            prk_count=0
            icloud_count=0
            inst_count=0
            i=0
            while [ "$i" -lt "$user_count" ]; do
                u_id=$(plist_extract_stdin "$TMP_USERS" "Users.$i.APFSCryptoUserUUID" string || echo "unknown")
                u_id_upper=$(upper_uuid "$u_id")
                u_type=$(plist_extract_stdin "$TMP_USERS" "Users.$i.APFSCryptoUserType" string || echo "unknown")
                u_owner=$(plist_extract_stdin "$TMP_USERS" "Users.$i.VolumeOwner" bool || echo "false")
                say "  user[$i]: uuid=$u_id type=$u_type VolumeOwner=$u_owner"
                case "$u_type" in
                    LocalOpenDirectory|"Local Open Directory User")
                        if [ "$u_owner" = "true" ]; then
                            local_owner_count=$((local_owner_count + 1))
                            if [ -n "$EXPECTED_OWNER_UID" ] && [ "$u_id_upper" = "$EXPECTED_OWNER_UID" ]; then
                                matched_owner_count=$((matched_owner_count + 1))
                            fi
                        fi
                        ;;
                    PersonalRecovery|"Personal Recovery Key")
                        prk_count=$((prk_count + 1))
                        ;;
                    iCloudRecovery|"iCloud Recovery")
                        icloud_count=$((icloud_count + 1))
                        ;;
                    InstitutionalRecovery|"Institutional Recovery")
                        inst_count=$((inst_count + 1))
                        ;;
                esac
                i=$((i + 1))
            done
            if [ "$GROUP_MISMATCH" -eq 1 ]; then
                say "  FAIL: account-target.json groupUUID ($ACCOUNT_GROUP) does not match system volume group ($GROUP)"
            elif [ -n "$SYS" ]; then
                if [ ! -d "$SYS" ]; then
                    say "  FAIL: system volume not found: $SYS"
                elif [ ! -f "$SYS/Aurora/Recovery/account-target.json" ]; then
                    say "  FAIL: missing recovery account record ($SYS/Aurora/Recovery/account-target.json)"
                elif [ -z "$ACCOUNT_GROUP" ] || ! is_uuid "$ACCOUNT_GROUP"; then
                    say "  FAIL: account-target.json at $SYS is missing a valid target.groupUUID"
                elif [ "$ACCOUNT_PHASE" != "finalized" ]; then
                    say "  FAIL: configured recovery account phase is '${ACCOUNT_PHASE:-missing}' (must be 'finalized')"
                elif [ -z "$EXPECTED_OWNER_UID" ] || ! is_uuid "$EXPECTED_OWNER_UID" || [ "$EXPECTED_OWNER_UID" = "00000000-0000-0000-0000-000000000000" ]; then
                    say "  FAIL: account-target.json at $SYS is missing a valid generatedUID"
                elif [ "$matched_owner_count" -eq 1 ]; then
                    STATUS_OWNER="PASS"
                    say "  PASS: configured recovery account ($EXPECTED_OWNER_UID) is LocalOpenDirectory VolumeOwner"
                elif [ "$matched_owner_count" -gt 1 ]; then
                    say "  FAIL: duplicate APFS user records for configured recovery account ($EXPECTED_OWNER_UID)"
                else
                    say "  FAIL: configured recovery account ($EXPECTED_OWNER_UID) is NOT a LocalOpenDirectory VolumeOwner on $DATA_TARGET (other local owners=$local_owner_count)"
                fi
            elif [ "$local_owner_count" -ge 1 ]; then
                STATUS_OWNER="PASS"
                say "  PASS: LocalOpenDirectory VolumeOwner present ($local_owner_count; unbound --data diagnostic mode)"
            else
                say "  FAIL: no LocalOpenDirectory user with VolumeOwner=true on $DATA_TARGET"
            fi
            if [ "$prk_count" -ge 1 ] || [ "$icloud_count" -ge 1 ]; then
                STATUS_PRK="PASS"
                say "  PASS: FileVault recovery key present (PersonalRecovery=$prk_count, iCloudRecovery=$icloud_count)"
            else
                say "  FAIL: no PersonalRecovery or iCloudRecovery record on $DATA_TARGET (InstitutionalRecovery=$inst_count)"
            fi
        else
            say "  FAIL: no APFS crypto users parsed on $DATA_TARGET"
        fi
    else
        log_file_contents "$TMP_OUT"
        say "  FAIL: diskutil apfs listUsers -plist $DATA_TARGET failed"
    fi
fi

say ""
say "== 3. Find My / Activation Lock check (nvram -x -p & system_profiler)"
fmm_ok=0
al_ok=0
if [ "$HAVE_NVRAM" -ne 1 ] || [ "$HAVE_AWK" -ne 1 ]; then
    say "  FAIL: nvram or awk unavailable"
else
    if nvram -x -p > "$TMP_NVRAM" 2>"$TMP_OUT" && [ -s "$TMP_NVRAM" ]; then
        if awk '
            /<key>([^<]*:)?fmm-mobileme-token-FMM<\/key>/ { found = 1 }
            END { exit(found ? 0 : 1) }
        ' "$TMP_NVRAM"; then
            say "  FAIL: nvram contains fmm-mobileme-token-FMM (Find My Mac token present)"
        else
            fmm_ok=1
            say "  ok: fmm-mobileme-token-FMM absent in nvram"
        fi
    else
        log_file_contents "$TMP_OUT"
        say "  FAIL: nvram -x -p unreadable or empty"
    fi
fi

if [ "$HAVE_SYSTEM_PROFILER" -ne 1 ] || [ "$HAVE_AWK" -ne 1 ]; then
    say "  FAIL: system_profiler or awk unavailable"
else
    if system_profiler SPHardwareDataType -xml > "$TMP_HW" 2>"$TMP_OUT" && [ -s "$TMP_HW" ]; then
        al_status=""
        if [ "$HAVE_PLUTIL" -eq 1 ]; then
            al_status=$(plist_extract_stdin "$TMP_HW" "0._items.0.activation_lock_status" string || true)
        fi
        if [ -z "$al_status" ]; then
            al_status=$(awk '
                /<key>activation_lock_status<\/key>/ { want = 1; next }
                want && /<string>/ {
                    sub(/^.*<string>/, "")
                    sub(/<\/string>.*$/, "")
                    print
                    exit
                }
                want { want = 0 }
            ' "$TMP_HW")
        fi
        if [ -n "$al_status" ]; then
            al_lower=$(printf '%s' "$al_status" | awk '{ print tolower($0) }')
            if [ "$al_lower" = "activation_lock_disabled" ]; then
                al_ok=1
                say "  ok: system_profiler reports activation_lock_disabled"
            else
                say "  FAIL: activation_lock_status is '$al_status' (expected activation_lock_disabled)"
            fi
        else
            say "  FAIL: activation_lock_status missing from SPHardwareDataType"
        fi
    else
        log_file_contents "$TMP_OUT"
        say "  FAIL: system_profiler SPHardwareDataType -xml failed"
    fi
fi

if [ "$fmm_ok" -eq 1 ] && [ "$al_ok" -eq 1 ]; then
    STATUS_FMM="PASS"
    say "  PASS: Find My token absent and Activation Lock disabled"
fi

say ""
say "== 4. #423 Diagnostic capture (install.log & unified log)"
diag_install_ok=0
diag_log_ok=0

if [ -r "$INSTALL_LOG" ]; then
    if [ "$HAVE_MD5" -eq 1 ]; then
        ilog_md5=$(md5 -q "$INSTALL_LOG" 2>/dev/null || md5 "$INSTALL_LOG" 2>/dev/null || echo "unknown")
        say "  install.log: $INSTALL_LOG (md5=$ilog_md5)"
    else
        say "  install.log: $INSTALL_LOG"
    fi
    { echo "--- begin $INSTALL_LOG ---"; } >> "$LOG"
    if log_file_contents "$INSTALL_LOG"; then
        diag_install_ok=1
    fi
    { echo "--- end $INSTALL_LOG ---"; } >> "$LOG"
else
    say "  warn: $INSTALL_LOG absent or unreadable"
fi

if [ "$HAVE_LOG" -eq 1 ]; then
    { echo "--- begin log show (last $LOG_LAST: KeyRecoveryAssistant, storagekitd, diskarbitrationd) ---"; } >> "$LOG"
    log show --style syslog --last "$LOG_LAST" \
        --predicate 'process == "KeyRecoveryAssistant" OR process == "storagekitd" OR process == "diskarbitrationd"' \
        > "$TMP_OUT" 2>&1
    log_rc=$?
    log_file_contents "$TMP_OUT"
    { echo "--- end log show (rc=$log_rc) ---"; } >> "$LOG"
    if [ "$log_rc" -eq 0 ]; then
        diag_log_ok=1
        say "  log show: captured KeyRecoveryAssistant, storagekitd, diskarbitrationd (last $LOG_LAST)"
    else
        say "  warn: log show exited $log_rc (output captured in $LOG)"
    fi
else
    say "  warn: 'log' tool unavailable; unified log capture skipped"
fi

if [ "$diag_install_ok" -eq 1 ] && [ "$diag_log_ok" -eq 1 ]; then
    STATUS_DIAG="PASS"
elif [ "$diag_install_ok" -eq 1 ] || [ "$diag_log_ok" -eq 1 ]; then
    STATUS_DIAG="PASS (partial)"
fi

say ""
say "== PREFLIGHT SUMMARY"
say "  Paired 1TR (bputil -d -v):             $STATUS_1TR"
say "  Local APFS VolumeOwner:                $STATUS_OWNER"
say "  FileVault PRK / iCloudRecovery:        $STATUS_PRK"
say "  Find My / Activation Lock off:         $STATUS_FMM"
say "  #423 Diagnostic log capture:           $STATUS_DIAG"
say "  Diagnostic log saved at:               $LOG"

if [ "$STATUS_1TR" = "PASS" ] && [ "$STATUS_OWNER" = "PASS" ] && \
   [ "$STATUS_PRK" = "PASS" ] && [ "$STATUS_FMM" = "PASS" ]; then
    say "  RESULT: READY (all preflight gates passed, including FileVault recovery key)"
    exit 0
fi

if [ "$STATUS_1TR" = "PASS" ] && [ "$STATUS_OWNER" = "PASS" ] && \
   [ "$STATUS_FMM" = "PASS" ] && [ "$STATUS_PRK" = "FAIL" ]; then
    say "  RESULT: BLOCKED (missing FileVault PRK / iCloudRecovery only; issue #423 applies)"
    exit 10
fi

say "  RESULT: BLOCKED (see FAIL items above; mandatory safety gate failed)"
exit 1
