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
HAVE_BLESS=0
HAVE_LOG=0
HAVE_MD5=0
HAVE_SED=0
HAVE_TEE=0
HAVE_DATE=0
HAVE_AWK=0
HAVE_PLUTIL=0

for tool in bputil diskutil nvram system_profiler bless log md5 sed tee date awk plutil; do
    if command -v "$tool" >/dev/null 2>&1; then
        case "$tool" in
            bputil) HAVE_BPUTIL=1 ;;
            diskutil) HAVE_DISKUTIL=1 ;;
            nvram) HAVE_NVRAM=1 ;;
            system_profiler) HAVE_SYSTEM_PROFILER=1 ;;
            bless) HAVE_BLESS=1 ;;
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

LOG_WRITE_FAILED=0

if ! { echo ""; echo "=== j715-1tr-preflight.sh ($now_stamp) ==="; } >> "$LOG"; then
    echo "Cannot write diagnostic log: $LOG" >&2
    exit 2
fi

say() {
    printf '%s\n' "$*"
    if ! printf '%s\n' "$*" >> "$LOG" 2>/dev/null; then
        LOG_WRITE_FAILED=1
    fi
}

log_file_contents() {
    local src="$1"
    local line
    if [ "$HAVE_SED" -eq 1 ]; then
        if ! sed -n 'p' "$src" >> "$LOG" 2>/dev/null; then
            LOG_WRITE_FAILED=1
            return 1
        fi
    else
        while IFS= read -r line || [ -n "$line" ]; do
            if ! printf '%s\n' "$line" >> "$LOG" 2>/dev/null; then
                LOG_WRITE_FAILED=1
                return 1
            fi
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
    [[ "$1" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]] &&
        [ "$1" != "00000000-0000-0000-0000-000000000000" ]
}

plist_extract_stdin() {
    local xml_file="$1"
    local keypath="$2"
    local expect_type="${3:-string}"
    [ "$HAVE_PLUTIL" -eq 1 ] || return 1
    plutil -extract "$keypath" raw -expect "$expect_type" -o - "$xml_file" 2>/dev/null
}

# Extract a raw plist string into a variable name while preserving any embedded
# or trailing newline characters in the plist value (stripping only plutil's
# single output terminator newline via a sentinel).
plist_extract_raw_var() {
    local out_var="$1"
    local xml_file="$2"
    local keypath="$3"
    local expect_type="${4:-string}"
    local raw rc=0
    [ "$HAVE_PLUTIL" -eq 1 ] || return 1
    raw=$(plutil -extract "$keypath" raw -expect "$expect_type" -o - "$xml_file" 2>/dev/null; rc=$?; printf 'X'; exit "$rc") || return 1
    raw="${raw%X}"
    raw="${raw%$'\n'}"
    printf -v "$out_var" '%s' "$raw"
}

TMP_BASE="${TMPDIR:-/tmp}/j715-preflight.$$"
TMP_INFO="${TMP_BASE}.info.plist"
TMP_DATA_INFO="${TMP_BASE}.datainfo.plist"
TMP_APFS="${TMP_BASE}.apfs.plist"
TMP_USERS="${TMP_BASE}.users.plist"
TMP_NVRAM="${TMP_BASE}.nvram.plist"
TMP_NVRAM_XML="${TMP_BASE}.nvram.xml"
TMP_HW="${TMP_BASE}.hw.xml"
TMP_HW_XML="${TMP_BASE}.hw.canon.xml"
TMP_LIST="${TMP_BASE}.list.plist"
TMP_OUT="${TMP_BASE}.out.txt"
# shellcheck disable=SC2329  # invoked via trap
cleanup() {
    rm -f "$TMP_INFO" "$TMP_DATA_INFO" "$TMP_APFS" "$TMP_USERS" "$TMP_NVRAM" "$TMP_NVRAM_XML" "$TMP_HW" "$TMP_HW_XML" "$TMP_LIST" "$TMP_OUT"
}
trap cleanup EXIT

say "== Environment & tool availability"
if [ -d /System/Installation/CDIS ]; then
    say "  env: recoveryOS (/System/Installation/CDIS present)"
else
    say "  env: not recoveryOS (/System/Installation/CDIS absent)"
fi
say "  euid: ${EUID:-unknown}"
for tool in bputil diskutil nvram system_profiler bless log md5 sed tee date awk plutil; do
    avail="missing"
    case "$tool" in
        bputil) [ "$HAVE_BPUTIL" -eq 1 ] && avail="ok" ;;
        diskutil) [ "$HAVE_DISKUTIL" -eq 1 ] && avail="ok" ;;
        nvram) [ "$HAVE_NVRAM" -eq 1 ] && avail="ok" ;;
        system_profiler) [ "$HAVE_SYSTEM_PROFILER" -eq 1 ] && avail="ok" ;;
        bless) [ "$HAVE_BLESS" -eq 1 ] && avail="ok" ;;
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
CLI_GROUP="$GROUP"
GROUP=""
CONFIGURED_DATA_TARGET=""
EXPECTED_OWNER_UID=""
ACCOUNT_PHASE=""
ACCOUNT_USER=""
ACCOUNT_GROUP=""
INSTALL_CONFIG_GROUP=""
INSTALL_CONFIG_ESP=""
GROUP_MISMATCH=0
SYS_INFO_OK=0
SYS_INFO_FAILED=0
DATA_BINDING_FAILED=0
say ""
say "== Target installation discovery"
if [ -n "$SYS" ] && [ -d "$SYS" ]; then
    say "  system volume: $SYS"
    if [ "$HAVE_DISKUTIL" -eq 1 ] && [ "$HAVE_PLUTIL" -eq 1 ]; then
        rm -f "$TMP_INFO" 2>/dev/null || true
        if diskutil info -plist "$SYS" > "$TMP_INFO" 2>/dev/null && [ -s "$TMP_INFO" ]; then
            SYS_INFO_OK=1
            CONTAINER=$(plist_extract_stdin "$TMP_INFO" "APFSContainerReference" string || true)
            GROUP=$(plist_extract_stdin "$TMP_INFO" "APFSVolumeGroupID" string || true)
        fi
    fi
    if [ -n "$GROUP" ]; then
        GROUP=$(upper_uuid "$GROUP")
    fi
    if [ -z "$CONTAINER" ] || [ -z "$GROUP" ] || ! is_uuid "$GROUP"; then
        SYS_INFO_FAILED=1
        say "  FAIL: could not read live APFSContainerReference and APFSVolumeGroupID for $SYS via diskutil info -plist"
    fi
    if [ -n "$CLI_GROUP" ]; then
        CLI_GROUP=$(upper_uuid "$CLI_GROUP")
        if [ -n "$GROUP" ] && [ "$CLI_GROUP" != "$GROUP" ]; then
            GROUP_MISMATCH=1
            say "  FAIL: --group ($CLI_GROUP) does not match live system volume group ($GROUP)"
        fi
    fi
    if [ "$HAVE_PLUTIL" -eq 1 ] && [ -f "$SYS/Aurora/Recovery/InstallData/install-config.json" ]; then
        INSTALL_CONFIG_GROUP=$(plist_extract_stdin "$SYS/Aurora/Recovery/InstallData/install-config.json" "groupUUID" string || true)
        INSTALL_CONFIG_ESP=$(plist_extract_stdin "$SYS/Aurora/Recovery/InstallData/install-config.json" "espUUID" string || true)
        if [ -n "$INSTALL_CONFIG_ESP" ] && is_uuid "$INSTALL_CONFIG_ESP"; then
            INSTALL_CONFIG_ESP=$(upper_uuid "$INSTALL_CONFIG_ESP")
        else
            INSTALL_CONFIG_ESP=""
        fi
        if [ -n "$INSTALL_CONFIG_GROUP" ]; then
            INSTALL_CONFIG_GROUP=$(upper_uuid "$INSTALL_CONFIG_GROUP")
            if [ -n "$GROUP" ] && [ "$INSTALL_CONFIG_GROUP" != "$GROUP" ]; then
                GROUP_MISMATCH=1
                say "  FAIL: install-config.json groupUUID ($INSTALL_CONFIG_GROUP) does not match live system volume group ($GROUP)"
            fi
        fi
    fi
    if [ "$HAVE_PLUTIL" -eq 1 ] && [ -f "$SYS/Aurora/Recovery/account-target.json" ]; then
        ACCOUNT_GROUP=$(plist_extract_stdin "$SYS/Aurora/Recovery/account-target.json" "target.groupUUID" string || true)
        EXPECTED_OWNER_UID=$(plist_extract_stdin "$SYS/Aurora/Recovery/account-target.json" "generatedUID" string || true)
        ACCOUNT_PHASE=$(plist_extract_stdin "$SYS/Aurora/Recovery/account-target.json" "phase" string || true)
        ACCOUNT_USER=$(plist_extract_stdin "$SYS/Aurora/Recovery/account-target.json" "username" string || true)
        CONFIGURED_DATA_TARGET=$(plist_extract_stdin "$SYS/Aurora/Recovery/account-target.json" "target.dataUUID" string || true)
    fi
else
    if [ -n "$CLI_GROUP" ]; then
        GROUP=$(upper_uuid "$CLI_GROUP")
    fi
    say "  system volume: not found or not specified (pass VOLUME if mounted elsewhere)"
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
if [ -n "$CONFIGURED_DATA_TARGET" ] && is_uuid "$CONFIGURED_DATA_TARGET"; then
    CONFIGURED_DATA_TARGET=$(upper_uuid "$CONFIGURED_DATA_TARGET")
fi
if [ -n "$DATA_TARGET" ] && is_uuid "$DATA_TARGET"; then
    DATA_TARGET=$(upper_uuid "$DATA_TARGET")
fi
say "  container: ${CONTAINER:-unknown}"
say "  volume group: ${GROUP:-unknown}"
say "  configured recovery owner: ${ACCOUNT_USER:-unknown} (uid=${EXPECTED_OWNER_UID:-unbound}, phase=${ACCOUNT_PHASE:-unknown})"

# When a System volume is targeted, require live container + group identifiers
# and resolve the unique Data volume of that group via `diskutil apfs list -plist`
# (verifying Data role) + per-candidate `diskutil info -plist` (verifying
# APFSContainerReference and APFSVolumeGroupID, matching RecoveryActions.swift).
if [ -n "$SYS" ]; then
    if [ "$SYS_INFO_FAILED" -eq 1 ]; then
        DATA_BINDING_FAILED=1
        DATA_TARGET=""
    elif [ "$HAVE_DISKUTIL" -eq 1 ] && [ "$HAVE_PLUTIL" -eq 1 ]; then
        matched_data_uuid=""
        data_match_count=0
        if diskutil apfs list -plist "$CONTAINER" > "$TMP_APFS" 2>/dev/null && [ -s "$TMP_APFS" ]; then
            vol_count=$(plist_extract_stdin "$TMP_APFS" "Containers.0.Volumes" array || echo 0)
            case "$vol_count" in
                [0-9]|[0-9][0-9])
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
                            v_uuid=""
                            if ! plist_extract_raw_var v_uuid "$TMP_APFS" "Containers.0.Volumes.$i.APFSVolumeUUID" string || \
                               [ "${#v_uuid}" -ne 36 ] || ! is_uuid "$v_uuid"; then
                                DATA_BINDING_FAILED=1
                                say "  FAIL: Data volume candidate #$i in $CONTAINER has missing or invalid APFSVolumeUUID"
                            elif ! diskutil info -plist "$v_uuid" > "$TMP_DATA_INFO" 2>/dev/null || [ ! -s "$TMP_DATA_INFO" ]; then
                                DATA_BINDING_FAILED=1
                                say "  FAIL: diskutil info -plist $v_uuid failed while verifying Data volume candidates in $CONTAINER"
                            else
                                d_container=""
                                d_group=""
                                if ! plist_extract_raw_var d_container "$TMP_DATA_INFO" "APFSContainerReference" string || ! [[ "$d_container" =~ ^disk[0-9]+$ ]]; then
                                    DATA_BINDING_FAILED=1
                                    say "  FAIL: Data volume candidate $v_uuid has unreadable or unexpected APFSContainerReference ('${d_container:-<empty>}')"
                                else
                                    has_group_key=0
                                    if [ "$HAVE_AWK" -ne 1 ]; then
                                        DATA_BINDING_FAILED=1
                                        say "  FAIL: awk unavailable; cannot verify APFSVolumeGroupID key presence on Data candidate $v_uuid"
                                    else
                                        gk_rc=0
                                        awk '/<key>APFSVolumeGroupID<\/key>/ { found = 1 } END { exit(found ? 10 : 0) }' "$TMP_DATA_INFO" || gk_rc=$?
                                        if [ "$gk_rc" -eq 10 ]; then
                                            has_group_key=1
                                        elif [ "$gk_rc" -ne 0 ]; then
                                            DATA_BINDING_FAILED=1
                                            say "  FAIL: failed to inspect APFSVolumeGroupID key on Data candidate $v_uuid (awk rc=$gk_rc)"
                                        fi
                                    fi
                                    if [ "$DATA_BINDING_FAILED" -eq 0 ]; then
                                        if plist_extract_raw_var d_group "$TMP_DATA_INFO" "APFSVolumeGroupID" string; then
                                            if [ -n "$d_group" ]; then
                                                if [ "${#d_group}" -ne 36 ] || ! is_uuid "$d_group"; then
                                                    DATA_BINDING_FAILED=1
                                                    say "  FAIL: Data volume candidate $v_uuid has malformed APFSVolumeGroupID"
                                                    d_group=""
                                                else
                                                    d_group=$(upper_uuid "$d_group")
                                                fi
                                            elif [ "$has_group_key" -eq 1 ]; then
                                                DATA_BINDING_FAILED=1
                                                say "  FAIL: Data volume candidate $v_uuid has empty APFSVolumeGroupID"
                                            fi
                                        elif [ "$has_group_key" -eq 1 ]; then
                                            DATA_BINDING_FAILED=1
                                            say "  FAIL: Data volume candidate $v_uuid has unreadable/non-string APFSVolumeGroupID"
                                        fi
                                    fi
                                    if [ "$DATA_BINDING_FAILED" -eq 0 ] && [ "$d_container" = "$CONTAINER" ] && [ "$d_group" = "$GROUP" ]; then
                                        matched_data_uuid=$(upper_uuid "$v_uuid")
                                        data_match_count=$((data_match_count + 1))
                                    fi
                                fi
                            fi
                        fi
                        i=$((i + 1))
                    done
                    ;;
                *)
                    DATA_BINDING_FAILED=1
                    say "  FAIL: could not parse volume count from diskutil apfs list -plist $CONTAINER"
                    ;;
            esac
        else
            DATA_BINDING_FAILED=1
            say "  FAIL: diskutil apfs list -plist $CONTAINER failed; cannot verify Data volume role and group membership"
        fi
        if [ "$DATA_BINDING_FAILED" -eq 0 ]; then
            if [ "$data_match_count" -ne 1 ]; then
                DATA_BINDING_FAILED=1
                if [ "$data_match_count" -gt 1 ]; then
                    say "  FAIL: ambiguous Data volumes ($data_match_count matched in $CONTAINER for group $GROUP)"
                else
                    say "  FAIL: no Data volume in $CONTAINER matched volume group $GROUP (failed container/group binding)"
                fi
                DATA_TARGET=""
            else
                # If account-target.json or --data specified a target, it MUST match
                # the unique role=Data, container=$CONTAINER, group=$GROUP volume.
                expected_cand="${DATA_TARGET:-$CONFIGURED_DATA_TARGET}"
                if [ -n "$expected_cand" ]; then
                    resolved_cand="$expected_cand"
                    if ! is_uuid "$resolved_cand"; then
                        if diskutil info -plist "$expected_cand" > "$TMP_DATA_INFO" 2>/dev/null && [ -s "$TMP_DATA_INFO" ]; then
                            resolved_cand=$(plist_extract_stdin "$TMP_DATA_INFO" "VolumeUUID" string || true)
                            [ -n "$resolved_cand" ] && resolved_cand=$(upper_uuid "$resolved_cand")
                        else
                            resolved_cand=""
                        fi
                    fi
                    if [ "$resolved_cand" != "$matched_data_uuid" ]; then
                        DATA_BINDING_FAILED=1
                        say "  FAIL: Data volume $expected_cand failed container/group binding (expected verified Data volume $matched_data_uuid in $CONTAINER for group $GROUP)"
                        DATA_TARGET=""
                    else
                        DATA_TARGET="$matched_data_uuid"
                    fi
                else
                    DATA_TARGET="$matched_data_uuid"
                fi
            fi
        else
            DATA_TARGET=""
        fi
    else
        DATA_BINDING_FAILED=1
        DATA_TARGET=""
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
    log_file_contents "$TMP_OUT" || true
    if [ "$bp_rc" -eq 0 ] && awk -v expected_group="$GROUP" '
        {
            row = $0
            gsub(/[[:space:]]+/, " ", row)
            sub(/^ /, "", row)
            sub(/ $/, "", row)
            urow = toupper(row)
            if (index(urow, "OPERATING ON VOLUME GROUP UUID") == 1) {
                if (urow == "OPERATING ON VOLUME GROUP UUID " expected_group) headings++
                else bad++
            } else if (index(urow, "VOLUME GROUP UUID") == 1) {
                c = index(urow, ":")
                if (c > 0) {
                    k = substr(urow, 1, c - 1); v = substr(urow, c + 1)
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
                    if (k == "VOLUME GROUP UUID (VUID)" && v == expected_group) targets++
                    else bad++
                } else {
                    bad++
                }
            } else if (index(urow, ":") > 0) {
                c = index(urow, ":")
                uk = substr(urow, 1, c - 1); uv = substr(urow, c + 1)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", uk)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", uv)
                if (uk == "OS PAIRING STATUS" || uk == "PAIRING") {
                    if (uv == "PAIRED") pairs++
                    else bad++
                }
            }
            if (index($0, ":") > 0) {
                key = substr($0, 1, index($0, ":") - 1)
                value = substr($0, index($0, ":") + 1)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
                lval = tolower(value)
                if (key == "Current OS environment") {
                    current++
                    if (lval != "one true recoveryos") badCurrent++
                } else if (key == "OS Type") {
                    older++
                    if (lval != "one true recoveryos") badOlder++
                }
                if (value == "Paired") gate_paired++
                if (value == "Unpaired" || value == "Not Paired") gate_unpaired++
            }
        }
        END {
            env_ok = (current ? !badCurrent : (older && !badOlder))
            exit !(env_ok && gate_paired > 0 && !gate_unpaired && headings == 1 && targets == 1 && pairs == 1 && !bad)
        }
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
            users_valid=1
            seen_uuids=" "
            i=0
            while [ "$i" -lt "$user_count" ]; do
                u_id=""
                u_type=""
                u_owner=""
                u_id_ok=0
                u_type_ok=0
                if plist_extract_raw_var u_id "$TMP_USERS" "Users.$i.APFSCryptoUserUUID" string; then
                    u_id_ok=1
                fi
                if plist_extract_raw_var u_type "$TMP_USERS" "Users.$i.APFSCryptoUserType" string; then
                    u_type_ok=1
                fi
                u_owner=$(plist_extract_stdin "$TMP_USERS" "Users.$i.VolumeOwner" bool || true)
                say "  user[$i]: uuid=${u_id:-<missing>} type=${u_type:-<missing>} VolumeOwner=${u_owner:-<missing>}"
                if [ "$u_id_ok" -ne 1 ] || [ "$u_type_ok" -ne 1 ] || [ -z "$u_id" ] || [ "${#u_id}" -ne 36 ] || ! is_uuid "$u_id" || [ -z "$u_type" ]; then
                    users_valid=0
                    i=$((i + 1))
                    continue
                fi
                u_id_upper=$(upper_uuid "$u_id")
                if [ "$u_id_upper" = "00000000-0000-0000-0000-000000000000" ]; then
                    users_valid=0
                    i=$((i + 1))
                    continue
                fi
                case "$seen_uuids" in
                    *" $u_id_upper "*)
                        users_valid=0
                        i=$((i + 1))
                        continue
                        ;;
                    *)
                        seen_uuids="${seen_uuids}${u_id_upper} "
                        ;;
                esac
                if [ -n "$EXPECTED_OWNER_UID" ] && [ "$u_id_upper" = "$EXPECTED_OWNER_UID" ]; then
                    case "$u_type" in
                        LocalOpenDirectory|"Local Open Directory User")
                            if [ "$u_owner" = "true" ]; then
                                local_owner_count=$((local_owner_count + 1))
                                matched_owner_count=$((matched_owner_count + 1))
                            elif [ "$u_owner" != "false" ]; then
                                users_valid=0
                            fi
                            ;;
                        *)
                            # Configured owner UUID reused as a recovery/other type is invalid.
                            users_valid=0
                            ;;
                    esac
                else
                    case "$u_type" in
                        LocalOpenDirectory|"Local Open Directory User")
                            if [ "$u_owner" = "true" ]; then
                                local_owner_count=$((local_owner_count + 1))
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
                fi
                i=$((i + 1))
            done
            if [ "$users_valid" -ne 1 ]; then
                say "  FAIL: APFS user inventory on $DATA_TARGET is incomplete, malformed, or contains duplicate/conflicting UUIDs"
            elif [ "$GROUP_MISMATCH" -eq 1 ]; then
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
            if [ "$users_valid" -ne 1 ]; then
                say "  FAIL: refusing FileVault recovery key check because APFS user inventory is ambiguous/malformed"
            elif [ "$prk_count" -ge 1 ] || [ "$icloud_count" -ge 1 ]; then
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
al_profiler_absent=0
SYSTEM_PROFILER_PATH="${AURORA_TEST_SYSTEM_PROFILER_PATH:-/usr/sbin/system_profiler}"
if [ "$HAVE_NVRAM" -ne 1 ]; then
    say "  FAIL: nvram unavailable"
elif [ "$HAVE_AWK" -ne 1 ]; then
    say "  FAIL: awk unavailable; cannot parse nvram -x -p output"
else
    if nvram -x -p > "$TMP_NVRAM" 2>"$TMP_OUT" && [ -s "$TMP_NVRAM" ]; then
        nvram_plist_ok=1
        nvram_src="$TMP_NVRAM"
        if [ "$HAVE_PLUTIL" -eq 1 ]; then
            if ! plutil -lint "$TMP_NVRAM" >/dev/null 2>&1; then
                nvram_plist_ok=0
            elif plutil -convert xml1 -o "$TMP_NVRAM_XML" "$TMP_NVRAM" >/dev/null 2>&1 && [ -s "$TMP_NVRAM_XML" ]; then
                # Canonical xml1 strips XML comments and normalizes character entities.
                nvram_src="$TMP_NVRAM_XML"
            fi
        fi
        if [ "$nvram_plist_ok" -ne 1 ]; then
            say "  FAIL: nvram -x -p did not return a valid property list (plutil -lint failed)"
        else
            nvram_awk_rc=0
            awk '
                BEGIN { root = ""; depth = 0; in_comment = 0; in_key = 0; key_buf = "" }
                {
                    line = $0
                    while (length(line) > 0) {
                        if (in_comment) {
                            cend = index(line, "-->")
                            if (cend == 0) { line = ""; continue }
                            line = substr(line, cend + 3)
                            in_comment = 0
                            continue
                        }
                        cstart = index(line, "<!--")
                        tstart = index(line, "<")
                        if (cstart > 0 && cstart == tstart) {
                            in_comment = 1
                            line = substr(line, cstart + 4)
                            continue
                        }
                        if (in_key) {
                            kend = index(line, "</key>")
                            if (kend == 0) {
                                key_buf = key_buf line
                                line = ""
                                continue
                            }
                            key_buf = key_buf substr(line, 1, kend - 1)
                            line = substr(line, kend + 6)
                            in_key = 0
                            if (depth == 1) {
                                seen_top_key = 1
                                if (key_buf == "fmm-mobileme-token-FMM" || key_buf ~ /:fmm-mobileme-token-FMM$/) {
                                    found = 1
                                }
                                if (index(key_buf, "&") > 0) {
                                    # Refuse unnormalized XML entities when plutil conversion was unavailable.
                                    bad_entity = 1
                                }
                            }
                            key_buf = ""
                            continue
                        }
                        if (tstart == 0) { line = ""; continue }
                        if (tstart > 1) { line = substr(line, tstart) }
                        tend = index(line, ">")
                        if (tend == 0) { bad_root = 1; line = ""; continue }
                        tag = substr(line, 1, tend)
                        line = substr(line, tend + 1)
                        if (tag ~ /^<\?/ || tag ~ /^<!/) continue
                        if (tag ~ /^<plist([[:space:]>]|$)/) { seen_plist = 1; continue }
                        if (tag ~ /^<\/plist>/) { seen_end_plist = 1; continue }
                        if (seen_plist && !seen_end_plist && root == "") {
                            if (tag ~ /^<dict[[:space:]]*>$/) {
                                root = "dict"
                                depth = 1
                                seen_dict = 1
                                continue
                            } else {
                                bad_root = 1
                            }
                        }
                        if (root == "dict") {
                            if (tag ~ /^<(dict|array)[[:space:]]*>$/) {
                                depth++
                            } else if (tag ~ /^<\/(dict|array)>$/) {
                                depth--
                                if (depth == 0) seen_end_dict = 1
                            } else if (depth == 1 && tag == "<key>") {
                                in_key = 1
                                key_buf = ""
                            }
                        }
                    }
                }
                END {
                    if (in_comment || in_key || bad_root || bad_entity || !seen_plist || !seen_dict || !seen_end_dict || !seen_end_plist || depth != 0 || !seen_top_key) exit 2
                    if (found) exit 10
                    exit 0
                }
            ' "$nvram_src" || nvram_awk_rc=$?
            if [ "$nvram_awk_rc" -eq 0 ]; then
                fmm_ok=1
                say "  ok: fmm-mobileme-token-FMM absent in nvram"
            elif [ "$nvram_awk_rc" -eq 10 ]; then
                say "  FAIL: nvram contains fmm-mobileme-token-FMM (Find My Mac token present)"
            else
                say "  FAIL: nvram -x -p output is malformed, empty, or not a dictionary (awk rc=$nvram_awk_rc)"
            fi
        fi
    else
        log_file_contents "$TMP_OUT" || true
        say "  FAIL: nvram -x -p unreadable or empty"
    fi
fi

if [ "$HAVE_SYSTEM_PROFILER" -ne 1 ]; then
    if [ -e "$SYSTEM_PROFILER_PATH" ] || [ -L "$SYSTEM_PROFILER_PATH" ]; then
        say "  FAIL: $SYSTEM_PROFILER_PATH exists but is not executable"
    else
        al_profiler_absent=1
        say "  warn: $SYSTEM_PROFILER_PATH is absent in this Recovery environment (cannot hardware-verify Activation Lock)"
    fi
elif [ "$HAVE_AWK" -ne 1 ]; then
    say "  FAIL: awk unavailable; cannot parse system_profiler SPHardwareDataType output"
else
    if system_profiler SPHardwareDataType -xml > "$TMP_HW" 2>"$TMP_OUT" && [ -s "$TMP_HW" ]; then
        if [ "$HAVE_PLUTIL" -eq 1 ]; then
            if ! plutil -lint "$TMP_HW" >/dev/null 2>&1; then
                say "  FAIL: system_profiler SPHardwareDataType -xml did not return a valid property list"
            else
                hw_xml="$TMP_HW"
                if plutil -convert xml1 -o "$TMP_HW_XML" "$TMP_HW" >/dev/null 2>&1 && [ -s "$TMP_HW_XML" ]; then
                    hw_xml="$TMP_HW_XML"
                fi
                # Determine exact top-level root <array> section count independently
                # so a failed lookup on section 1+ can never terminate the loop early (R5-08).
                hw_sec_count=$(awk '
                    BEGIN { root = ""; depth = 0; count = 0; bad = 0 }
                    {
                        line = $0
                        while (match(line, /<[^>]+>/)) {
                            tag = substr(line, RSTART, RLENGTH)
                            line = substr(line, RSTART + RLENGTH)
                            if (tag ~ /^<\?/ || tag ~ /^<!/) continue
                            if (tag ~ /^<plist([[:space:]>]|$)/) { seen_plist = 1; continue }
                            if (tag ~ /^<\/plist>/) { seen_end_plist = 1; continue }
                            if (seen_plist && !seen_end_plist && root == "") {
                                if (tag ~ /^<array[[:space:]]*>$/) { root = "array"; depth = 1; continue }
                                else { bad = 1 }
                            }
                            if (root == "array") {
                                if (depth == 1) {
                                    if (tag ~ /^<dict[[:space:]]*>$/) { count++; depth++ }
                                    else if (tag ~ /^<dict[[:space:]]*\/>$/) { count++ }
                                    else if (tag ~ /^<\/array>$/) { depth-- }
                                    else { bad = 1 }
                                } else {
                                    if (tag ~ /^<(dict|array)[[:space:]]*>$/) { depth++ }
                                    else if (tag ~ /^<\/(dict|array)>$/) { depth-- }
                                }
                            }
                        }
                    }
                    END { if (bad || !seen_plist || !seen_end_plist || root != "array" || depth != 0) print -1; else print count }
                ' "$hw_xml")
                hw_items_total=0
                hw_al_bad=0
                if ! [[ "$hw_sec_count" =~ ^[0-9]+$ ]] || [ "$hw_sec_count" -lt 1 ]; then
                    hw_al_bad=1
                    say "  FAIL: SPHardwareDataType root array missing or empty (sections=$hw_sec_count)"
                else
                    hw_sec=0
                    while [ "$hw_sec" -lt "$hw_sec_count" ]; do
                        item_count=$(plist_extract_stdin "$TMP_HW" "$hw_sec._items" array || echo "")
                        if [[ "$item_count" =~ ^[0-9]+$ ]] && [ "$item_count" -gt 0 ]; then
                            j=0
                            while [ "$j" -lt "$item_count" ]; do
                                hw_items_total=$((hw_items_total + 1))
                                al_status=""
                                if ! plist_extract_raw_var al_status "$TMP_HW" "$hw_sec._items.$j.activation_lock_status" string; then
                                    hw_al_bad=1
                                    say "  FAIL: activation_lock_status missing on SPHardwareDataType[$hw_sec]._items[$j]"
                                else
                                    case "$al_status" in
                                        *$'\n'*|*$'\r'*)
                                            hw_al_bad=1
                                            say "  FAIL: activation_lock_status on item [$hw_sec][$j] contains unexpected newline"
                                            ;;
                                        *)
                                            al_lower=$(printf '%s' "$al_status" | awk '{ print tolower($0) }')
                                            if [ "$al_lower" != "activation_lock_disabled" ]; then
                                                hw_al_bad=1
                                                say "  FAIL: activation_lock_status on item [$hw_sec][$j] is '$al_status' (expected activation_lock_disabled)"
                                            fi
                                            ;;
                                    esac
                                fi
                                j=$((j + 1))
                            done
                        else
                            hw_al_bad=1
                            say "  FAIL: SPHardwareDataType[$hw_sec]._items missing, empty, or not an array"
                        fi
                        hw_sec=$((hw_sec + 1))
                    done
                fi
                if [ "$hw_items_total" -gt 0 ] && [ "$hw_al_bad" -eq 0 ]; then
                    al_ok=1
                    say "  ok: system_profiler reports activation_lock_disabled across all $hw_items_total hardware item(s)"
                elif [ "$hw_items_total" -eq 0 ] && [ "$hw_al_bad" -eq 0 ]; then
                    say "  FAIL: SPHardwareDataType reported no hardware items"
                fi
            fi
        else
            say "  FAIL: plutil unavailable; cannot reliably parse SPHardwareDataType -xml for Activation Lock status"
        fi
    else
        log_file_contents "$TMP_OUT" || true
        say "  FAIL: system_profiler SPHardwareDataType -xml failed"
    fi
fi

FMM_WARN_STATUS="WARN (NVRAM clean; system_profiler absent in 1TR)"
if [ "$fmm_ok" -eq 1 ] && [ "$al_ok" -eq 1 ]; then
    STATUS_FMM="PASS"
    say "  PASS: Find My token absent and Activation Lock disabled"
elif [ "$fmm_ok" -eq 1 ] && [ "$al_profiler_absent" -eq 1 ]; then
    STATUS_FMM="$FMM_WARN_STATUS"
    say "  WARN: fmm-mobileme-token-FMM absent in nvram, but system_profiler is absent in 1TR (confirm Activation Lock is Disabled in macOS or at icloud.com/find)"
fi

say ""
say "== 4. #423 Diagnostic capture (install.log, unified log & raw disk/boot plists)"
diag_install_ok=0
diag_log_ok=0

capture_diag_cmd() {
    local label="$1"
    shift
    local cmd_rc=0
    { echo "--- begin $label ---"; } >> "$LOG" 2>/dev/null || LOG_WRITE_FAILED=1
    rm -f "$TMP_OUT" 2>/dev/null || true
    if [ -e "$TMP_OUT" ] || ! : > "$TMP_OUT" 2>/dev/null; then
        { echo "(diagnostic capture failed: could not prepare temp file $TMP_OUT)"; } >> "$LOG" 2>/dev/null || LOG_WRITE_FAILED=1
        { echo "--- end $label (rc=1) ---"; } >> "$LOG" 2>/dev/null || LOG_WRITE_FAILED=1
        return 1
    fi
    "$@" > "$TMP_OUT" 2>&1 || cmd_rc=$?
    log_file_contents "$TMP_OUT" || true
    rm -f "$TMP_OUT" 2>/dev/null || true
    { echo "--- end $label (rc=$cmd_rc) ---"; } >> "$LOG" 2>/dev/null || LOG_WRITE_FAILED=1
    return "$cmd_rc"
}

if [ "$HAVE_DISKUTIL" -eq 1 ]; then
    list_rc=0
    { echo "--- begin diskutil list -plist internal physical ---"; } >> "$LOG" 2>/dev/null || LOG_WRITE_FAILED=1
    rm -f "$TMP_LIST" 2>/dev/null || true
    if [ -e "$TMP_LIST" ] || ! : > "$TMP_LIST" 2>/dev/null; then
        list_rc=1
        { echo "(diagnostic capture failed: could not prepare temp file $TMP_LIST)"; } >> "$LOG" 2>/dev/null || LOG_WRITE_FAILED=1
    else
        diskutil list -plist internal physical > "$TMP_LIST" 2>&1 || list_rc=$?
        log_file_contents "$TMP_LIST" || true
    fi
    { echo "--- end diskutil list -plist internal physical (rc=$list_rc) ---"; } >> "$LOG" 2>/dev/null || LOG_WRITE_FAILED=1

    capture_diag_cmd "diskutil apfs list -plist" diskutil apfs list -plist || true
    capture_diag_cmd "diskutil apfs listVolumeGroups -plist" diskutil apfs listVolumeGroups -plist || true

    if [ -n "$SYS" ]; then
        if [ "$SYS_INFO_OK" -eq 1 ] && [ -s "$TMP_INFO" ]; then
            { echo "--- begin diskutil info -plist stub ($SYS) ---"; } >> "$LOG" 2>/dev/null || LOG_WRITE_FAILED=1
            log_file_contents "$TMP_INFO" || true
            { echo "--- end diskutil info -plist stub ($SYS) (rc=0) ---"; } >> "$LOG" 2>/dev/null || LOG_WRITE_FAILED=1
        else
            capture_diag_cmd "diskutil info -plist stub ($SYS)" diskutil info -plist "$SYS" || true
        fi
    fi
    if [ -n "$DATA_TARGET" ]; then
        capture_diag_cmd "diskutil info -plist data ($DATA_TARGET)" diskutil info -plist "$DATA_TARGET" || true
    fi
    efi_captured=0
    if [ -n "$INSTALL_CONFIG_ESP" ]; then
        capture_diag_cmd "diskutil info -plist EFI ($INSTALL_CONFIG_ESP)" diskutil info -plist "$INSTALL_CONFIG_ESP" || true
        efi_captured=1
    fi
    if [ "$list_rc" -eq 0 ] && [ -s "$TMP_LIST" ] && [ "$HAVE_PLUTIL" -eq 1 ]; then
        part_count=$(plist_extract_stdin "$TMP_LIST" "AllDisksAndPartitions.0.Partitions" array || echo 0)
        case "$part_count" in
            [0-9]|[0-9][0-9])
                pi=0
                while [ "$pi" -lt "$part_count" ] && [ "$pi" -lt 32 ]; do
                    p_id=""
                    if plist_extract_raw_var p_id "$TMP_LIST" "AllDisksAndPartitions.0.Partitions.$pi.DeviceIdentifier" string && [ -n "$p_id" ]; then
                        capture_diag_cmd "diskutil info -plist $p_id" diskutil info -plist "$p_id" || true
                        if [ "$p_id" = "disk0s4" ]; then
                            efi_captured=1
                        fi
                    fi
                    pi=$((pi + 1))
                done
                ;;
        esac
    fi
    if [ "$efi_captured" -eq 0 ]; then
        capture_diag_cmd "diskutil info -plist EFI (disk0s4)" diskutil info -plist disk0s4 || true
    fi
    say "  raw diskutil plists: captured inside diagnostic log"
else
    say "  warn: diskutil unavailable; raw disk/APFS plist capture skipped"
fi

if [ "$HAVE_BLESS" -eq 1 ]; then
    bless_rc=0
    capture_diag_cmd "bless --getBoot --plist" bless --getBoot --plist || bless_rc=$?
    say "  bless --getBoot --plist: captured (rc=$bless_rc)"
else
    say "  warn: bless unavailable; default boot plist capture skipped"
fi

if [ -r "$INSTALL_LOG" ]; then
    if [ "$HAVE_MD5" -eq 1 ]; then
        ilog_md5=$(md5 -q "$INSTALL_LOG" 2>/dev/null || md5 "$INSTALL_LOG" 2>/dev/null || echo "unknown")
        say "  install.log: $INSTALL_LOG (md5=$ilog_md5)"
    else
        say "  install.log: $INSTALL_LOG"
    fi
    { echo "--- begin $INSTALL_LOG ---"; } >> "$LOG" 2>/dev/null || LOG_WRITE_FAILED=1
    if log_file_contents "$INSTALL_LOG"; then
        diag_install_ok=1
    fi
    { echo "--- end $INSTALL_LOG ---"; } >> "$LOG" 2>/dev/null || LOG_WRITE_FAILED=1
else
    say "  warn: $INSTALL_LOG absent or unreadable"
fi

if [ "$HAVE_LOG" -eq 1 ]; then
    { echo "--- begin log show (last $LOG_LAST: KeyRecoveryAssistant, storagekitd, diskarbitrationd) ---"; } >> "$LOG" 2>/dev/null || LOG_WRITE_FAILED=1
    log show --style syslog --last "$LOG_LAST" \
        --predicate 'process == "KeyRecoveryAssistant" OR process == "storagekitd" OR process == "diskarbitrationd"' \
        > "$TMP_OUT" 2>&1
    log_rc=$?
    log_file_contents "$TMP_OUT" || true
    { echo "--- end log show (rc=$log_rc) ---"; } >> "$LOG" 2>/dev/null || LOG_WRITE_FAILED=1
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
if [ "$LOG_WRITE_FAILED" -eq 0 ]; then
    say "  Diagnostic log saved at:               $LOG"
else
    say "  Diagnostic log saved at (partial — some writes failed): $LOG"
fi

if [ "$STATUS_1TR" = "PASS" ] && [ "$STATUS_OWNER" = "PASS" ] && \
   [ "$STATUS_PRK" = "PASS" ] && [ "$STATUS_FMM" = "PASS" ]; then
    say "  RESULT: READY (all preflight gates passed, including FileVault recovery key)"
    pf_exit=0
elif [ "$STATUS_1TR" = "PASS" ] && [ "$STATUS_OWNER" = "PASS" ] && \
     [ "$STATUS_FMM" = "PASS" ] && [ "$STATUS_PRK" = "FAIL" ]; then
    say "  RESULT: BLOCKED (missing FileVault PRK / iCloudRecovery only; issue #423 applies)"
    pf_exit=10
elif [ "$STATUS_1TR" = "PASS" ] && [ "$STATUS_OWNER" = "PASS" ] && \
     [ "$STATUS_FMM" = "$FMM_WARN_STATUS" ] && [ "$STATUS_PRK" = "PASS" ]; then
    say "  RESULT: BLOCKED (system_profiler absent in 1TR; NVRAM clean; explicit CLI waiver required)"
    pf_exit=10
elif [ "$STATUS_1TR" = "PASS" ] && [ "$STATUS_OWNER" = "PASS" ] && \
     [ "$STATUS_FMM" = "$FMM_WARN_STATUS" ] && [ "$STATUS_PRK" = "FAIL" ]; then
    say "  RESULT: BLOCKED (missing FileVault PRK / iCloudRecovery [#423] and system_profiler absent in 1TR; explicit CLI waivers required)"
    pf_exit=10
else
    say "  RESULT: BLOCKED (see FAIL items above; mandatory safety gate failed)"
    pf_exit=1
fi
if [ "$LOG_WRITE_FAILED" -eq 0 ]; then
    printf '%s\n' "== PREFLIGHT LOG COMPLETE" >> "$LOG" 2>/dev/null || LOG_WRITE_FAILED=1
fi
exit "$pf_exit"
