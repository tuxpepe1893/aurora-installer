#!/bin/bash
# SPDX-License-Identifier: MIT
# Double-clickable macOS helper (Step 1 of 3) to build the experimental J715
# whole-disk Aurora Installer.app directly onto this AURORA1TR USB drive.
# Zero manual typing required in macOS.
#
# Usage:
#   Double-click 1-PREPARE-IN-MACOS.command in Finder, or run:
#   bash /Volumes/AURORA1TR/1-PREPARE-IN-MACOS.command [--no-shutdown]

set -euo pipefail
export LC_ALL=C
export COPYFILE_DISABLE=1

NO_SHUTDOWN=0

usage() {
    echo "usage: bash 1-PREPARE-IN-MACOS.command [options]"
    echo
    echo "  --no-shutdown   Skip the interactive macOS clean-shutdown prompt at the end"
    echo "  -h, --help      Show this help"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --no-shutdown) NO_SHUTDOWN=1 ;;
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

# Resolve our own USB directory cleanly (Bash 3.2 safe).
SELF="$0"
case "$SELF" in
    /*) ;;
    */*) SELF="${PWD}/${SELF}" ;;
    *) SELF="${PWD}/${SELF}" ;;
esac
USB_DIR="${SELF%/*}"
[ -n "$USB_DIR" ] || USB_DIR="/"
USB_DIR="$(cd "$USB_DIR" && pwd)"

SRC_TAR="${USB_DIR}/aurora-installer-src.tar.gz"
APP_DST="${USB_DIR}/Aurora Installer.app"
USB_LOCK_DIR="${USB_DIR}/.aurora-prepare.lock"
USB_LOCK_HELD=0
APP_STAGE_DIR=""
APP_TMP=""
APP_OLD_PARENT=""
APP_OLD=""

if [ "$(uname -s)" != "Darwin" ]; then
    echo "ERROR: Please double-click this script from macOS (not Linux/Recovery)." >&2
    exit 1
fi

ARCH="$(uname -m)"
if [ "$ARCH" != "arm64" ]; then
    echo "ERROR: Expected Apple Silicon (arm64), got '$ARCH'." >&2
    if [ "$(sysctl -in hw.optional.arm64 2>/dev/null || echo 0)" = "1" ]; then
        echo "       Re-run natively without Rosetta: arch -arm64 bash \"$0\"" >&2
    fi
    exit 1
fi

if [ ! -f "$SRC_TAR" ]; then
    echo "ERROR: Missing source archive: $SRC_TAR" >&2
    exit 1
fi

LOGS_DIR="${USB_DIR}/logs"
mkdir -p "$LOGS_DIR" 2>/dev/null || true
TS="$(date +%Y%m%d-%H%M%S 2>/dev/null || echo unknown)"
LOG_FILE="${LOGS_DIR}/prepare-macos-${TS}-$$.log"
LOG_WRITTEN=0
LOG_WRITE_FAILED=0

log_msg() {
    printf '%s\n' "$*"
    if [ -d "$LOGS_DIR" ] && [ -w "$LOGS_DIR" ]; then
        if printf '%s\n' "$*" >> "$LOG_FILE" 2>/dev/null; then
            LOG_WRITTEN=1
        else
            LOG_WRITE_FAILED=1
        fi
    else
        LOG_WRITE_FAILED=1
    fi
}

log_err() {
    printf '%s\n' "$*" >&2
    if [ -d "$LOGS_DIR" ] && [ -w "$LOGS_DIR" ]; then
        if printf '%s\n' "$*" >> "$LOG_FILE" 2>/dev/null; then
            LOG_WRITTEN=1
        else
            LOG_WRITE_FAILED=1
        fi
    else
        LOG_WRITE_FAILED=1
    fi
}

die() {
    log_err "ERROR: $*"
    exit 1
}

report_log_status() {
    local prefix="$1"
    if [ "$LOG_WRITTEN" -eq 1 ] && [ "$LOG_WRITE_FAILED" -eq 0 ] && [ -s "$LOG_FILE" ]; then
        printf '%s: %s\n' "$prefix" "$LOG_FILE"
    elif [ -s "$LOG_FILE" ]; then
        printf '%s (partial — some writes failed): %s\n' "$prefix" "$LOG_FILE"
    else
        printf 'NOTE: Log could not be written to %s (USB logs directory unavailable or unwritable).\n' "$LOG_FILE"
    fi
}

run_logged() {
    if [ -d "$LOGS_DIR" ] && [ -w "$LOGS_DIR" ] && command -v tee >/dev/null 2>&1; then
        local -a ps=()
        local cmd_rc=0 tee_rc=0
        set +e
        "$@" 2>&1 | tee -a "$LOG_FILE"
        ps=("${PIPESTATUS[@]}")
        set -e
        cmd_rc=${ps[0]:-1}
        tee_rc=${ps[1]:-1}
        if [ "$tee_rc" -eq 0 ]; then
            LOG_WRITTEN=1
        else
            LOG_WRITE_FAILED=1
        fi
        return "$cmd_rc"
    else
        LOG_WRITE_FAILED=1
        "$@"
    fi
}

log_msg "================================================================"
log_msg "  Step 1/3: J715 Automated macOS Builder -> AURORA1TR USB"
log_msg "================================================================"
log_msg "USB directory: $USB_DIR"
if [ -d "$LOGS_DIR" ] && [ -w "$LOGS_DIR" ]; then
    log_msg "Log file:      $LOG_FILE"
else
    log_msg "Log file:      (unavailable — $LOGS_DIR not writable)"
fi
if command -v sw_vers >/dev/null 2>&1; then
    log_msg "macOS version: $(sw_vers -productVersion 2>/dev/null || echo unknown) ($(sw_vers -buildVersion 2>/dev/null || echo unknown)) $ARCH"
fi
log_msg ""

# 1. Ensure Xcode Command Line Tools and Swift are installed and usable.
if ! xcode-select -p >/dev/null 2>&1 || ! xcrun swift --version >/dev/null 2>&1; then
    log_msg "Xcode Command Line Tools / Swift not ready. Launching installer dialog..."
    xcode-select --install || true
    log_msg ""
    log_msg "Complete the Xcode Command Line Tools installation (and accept any Xcode"
    log_msg "license prompt if needed), then double-click 1-PREPARE-IN-MACOS.command again."
    exit 1
fi
log_msg "Developer dir: $(xcode-select -p 2>/dev/null || echo unknown)"
log_msg "Swift version: $(xcrun swift --version 2>/dev/null | awk 'NR == 1 { line = $0 } END { print (line != "" ? line : "unknown") }' || echo unknown)"
log_msg ""

# Detect any stranded backup left by a previously interrupted Step 1 swap.
shopt -s nullglob
STRANDED_OLDS=("${USB_DIR}"/.aurora-app-old.* "${USB_DIR}/Aurora Installer.app.old."*)
shopt -u nullglob
if [ "${#STRANDED_OLDS[@]}" -gt 0 ]; then
    log_msg "WARNING: Found stranded previous app backup(s) on USB: ${STRANDED_OLDS[*]}"
    if [ ! -e "$APP_DST" ]; then
        log_msg "         $APP_DST is currently absent; completing Step 1 will install a fresh verified bundle."
    fi
fi

# 2. Extract source to a clean temp workspace.
BASE_TMP="${TMPDIR:-/tmp}"
BASE_TMP="${BASE_TMP%/}"
[ -n "$BASE_TMP" ] || BASE_TMP="/tmp"
WORK="$(mktemp -d "${BASE_TMP}/aurora-1tr-build.XXXXXX")"
# shellcheck disable=SC2329  # invoked via trap
cleanup_on_exit() {
    local rc=$?
    rm -rf "${WORK:-}" 2>/dev/null || true
    if [ -n "${APP_OLD:-}" ] && [ -e "$APP_OLD" ] && [ ! -e "$APP_DST" ]; then
        if mv "$APP_OLD" "$APP_DST" 2>/dev/null; then
            log_err "NOTE: Restored previous Aurora Installer.app from backup ($APP_OLD)."
            APP_OLD=""
        else
            log_err "ERROR: Failed to restore previous Aurora Installer.app; backup preserved at: $APP_OLD"
        fi
    fi
    if [ -n "${APP_OLD_PARENT:-}" ] && [ -d "$APP_OLD_PARENT" ]; then
        rmdir "$APP_OLD_PARENT" 2>/dev/null || true
    fi
    if [ -n "${APP_STAGE_DIR:-}" ] && [ -e "$APP_STAGE_DIR" ]; then
        rm -rf "$APP_STAGE_DIR" 2>/dev/null || true
    fi
    if [ "${USB_LOCK_HELD:-0}" -eq 1 ] && [ -d "${USB_LOCK_DIR:-}" ]; then
        rmdir "$USB_LOCK_DIR" 2>/dev/null || true
    fi
    if [ "$rc" -ne 0 ]; then
        log_err ""
        log_err "ERROR: Step 1 failed (exit $rc)."
        report_log_status "Log file" >&2
        sync 2>/dev/null || true
    fi
}
trap cleanup_on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

log_msg "[1/5] Extracting source archive..."
run_logged tar -xzf "$SRC_TAR" -C "$WORK"
SRC="$WORK/aurora-installer"
MAC="$SRC/macOS"

# 3. Build AuroraRecovery with -DAURORA_EXPERIMENTAL_WHOLE_DISK.
log_msg "[2/5] Building AuroraRecovery (experimental whole-disk enabled)..."
export AURORA_RECOVERY_BUILD=recovery
run_logged xcrun swift build \
    --package-path "$MAC/Recovery" \
    --configuration release \
    -Xswiftc -DAURORA_EXPERIMENTAL_WHOLE_DISK

# 4. Run Recovery pure checks (both default-off and experimental-enabled gates).
log_msg "[3/5] Running Recovery pure checks..."
run_logged bash "$MAC/Recovery/test-all.sh" "$WORK/checks"
run_logged xcrun swiftc -DAURORA_EXPERIMENTAL_WHOLE_DISK \
    "$MAC/Recovery/Sources/InstallBootMode.swift" \
    "$MAC/Recovery/Sources/MacOSRemovalFeature.swift" \
    "$MAC/Recovery/Sources/MacOSRemoval.swift" \
    "$MAC/Recovery/Tests/MacOSRemovalCheck.swift" \
    -o "$WORK/checks/macos-removal-exp"
run_logged "$WORK/checks/macos-removal-exp"

# 5. Assemble, verify, and ad-hoc sign Aurora Installer.app.
log_msg "[4/5] Assembling and verifying Aurora Installer.app..."
OUT="$WORK/out"
APP="$OUT/Aurora Installer.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/DistributionLogos" "$APP/Contents/Resources/en.lproj"
cp "$MAC/Recovery/Resources/AuroraLogo.png" "$APP/Contents/Resources/AuroraLogo.png"
cp "$MAC/Resources/DistributionLogos/omarchy.png" "$APP/Contents/Resources/OmarchyLogo.png"
cp "$MAC/Resources/DistributionLogos/"*.png "$APP/Contents/Resources/DistributionLogos/"
cp "$MAC/Packaging/AuroraInstaller.icns" "$APP/Contents/Resources/AuroraInstaller.icns"
cp "$MAC/Recovery/Resources/en.lproj/InfoPlist.strings" "$APP/Contents/Resources/en.lproj/InfoPlist.strings"

BIN="$APP/Contents/MacOS/OmarchyRecovery"
# Resolve the built executable via --show-bin-path so both SwiftPM native
# (.build/release) and macOS 26/27 swiftbuild (.build/out/Products/Release) work.
BIN_DIR="$(xcrun swift build \
    --package-path "$MAC/Recovery" \
    --configuration release \
    -Xswiftc -DAURORA_EXPERIMENTAL_WHOLE_DISK \
    --show-bin-path 2>/dev/null | awk 'NF { line = $0 } END { print line }' || true)"
BUILT_BIN=""
if [ -n "$BIN_DIR" ] && [ -f "${BIN_DIR}/AuroraRecovery" ]; then
    BUILT_BIN="${BIN_DIR}/AuroraRecovery"
else
    for cand in \
        "$MAC/Recovery/.build/release/AuroraRecovery" \
        "$MAC/Recovery/.build/out/Products/Release/AuroraRecovery" \
        "$MAC/Recovery/.build/arm64-apple-macosx/release/AuroraRecovery"; do
        if [ -f "$cand" ]; then
            BUILT_BIN="$cand"
            break
        fi
    done
fi
[ -n "$BUILT_BIN" ] && [ -f "$BUILT_BIN" ] || \
    die "built AuroraRecovery binary not found (checked --show-bin-path '${BIN_DIR:-<empty>}' and .build fallback paths)"
log_msg "Built binary:  $BUILT_BIN"
cp "$BUILT_BIN" "$BIN"
chmod 0755 "$BIN"

[ "$("$BIN" --build-mode)" = "recovery" ] || \
    die "built binary is not in recovery mode!"

dependencies="$(xcrun otool -L "$BIN")"
if [ -d "$LOGS_DIR" ] && [ -w "$LOGS_DIR" ]; then
    if ! {
        printf '%s\n' "--- otool -L OmarchyRecovery ---" &&
        printf '%s\n' "$dependencies" &&
        printf '%s\n' "--- end otool -L ---"
    } >> "$LOG_FILE" 2>/dev/null; then
        LOG_WRITE_FAILED=1
    fi
else
    LOG_WRITE_FAILED=1
fi
case "$dependencies" in
    *"/SwiftUI.framework/"*|*"/Combine.framework/"*|*"/CryptoKit.framework/"*|*"/CryptoTokenKit.framework/"*)
        log_err "$dependencies"
        die "Recovery binary links a framework unavailable in older Recovery OS."
        ;;
esac
while IFS= read -r lib; do
    [ -n "$lib" ] || continue
    case "$lib" in
        libswiftCore.dylib|libswiftDarwin.dylib|libswiftDispatch.dylib|libswiftObjectiveC.dylib|libswift_Concurrency.dylib) ;;
        *)
            log_err "$dependencies"
            die "Recovery binary requires $lib, which older Recovery OS lacks."
            ;;
    esac
done < <(printf '%s\n' "$dependencies" | awk '/\/usr\/lib\/swift\// && !/, weak\)/ { sub(/^.*\/usr\/lib\/swift\//, ""); sub(/[[:space:]].*$/, ""); print }')

if grep -REn '^[[:space:]]*import[[:space:]]+(SwiftUI|Combine|CryptoKit|CryptoTokenKit)' "$MAC/Recovery/Sources"; then
    die "Recovery sources import a framework unavailable in older Recovery OS."
fi

# Extract strings to a file before grepping so `grep -q` never triggers
# SIGPIPE (exit 141) on `strings` under `set -o pipefail`.
if ! xcrun strings "$BIN" > "$WORK/bin.strings" 2>/dev/null; then
    strings "$BIN" > "$WORK/bin.strings"
fi
grep -Fq 'accept-recovery-lockout-risk' "$WORK/bin.strings" || \
    die "accept-recovery-lockout-risk flag missing from binary!"
grep -Fq 'accept-missing-recovery-key' "$WORK/bin.strings" || \
    die "accept-missing-recovery-key flag missing from binary!"
grep -Fq 'accept-unverified-activation-lock' "$WORK/bin.strings" || \
    die "accept-unverified-activation-lock flag missing from binary!"
grep -Fq 'remove-macos' "$WORK/bin.strings" || \
    die "remove-macos command missing from binary!"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>OmarchyRecovery</string>
<key>CFBundleIdentifier</key><string>org.aurorasilicon.recovery.recovery</string>
<key>OmarchyRecoveryBuildMode</key><string>recovery</string>
<key>OmarchyRecoveryDataLayout</key><string>external-install-data-v1</string>
<key>CFBundleName</key><string>Aurora Installer</string>
<key>CFBundleDisplayName</key><string>Aurora Installer</string>
<key>CFBundleIconFile</key><string>AuroraInstaller.icns</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2.0</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

chmod -R a+rX "$APP"
# Strip macOS provenance/FinderInfo/quarantine xattrs before codesign so
# codesign never fails with "resource fork, Finder information, or similar detritus".
if command -v xattr >/dev/null 2>&1; then
    xattr -cr "$APP" 2>/dev/null || true
fi
run_logged codesign --force --sign - "$APP"
run_logged codesign --verify --deep --strict "$APP"

run_logged xcrun clang -fobjc-arc -Wall -Wextra -Werror -framework Foundation -framework AppKit \
    "$MAC/Recovery/Tests/BundleLookupCheck.m" -o "$WORK/bundle-lookup-check"
run_logged "$WORK/bundle-lookup-check" "$APP"

# 6. Copy finished app into a sibling temp staging directory on USB (keeping
#    the exact `.app` bundle name), strip macOS FAT32 hidden AppleDouble/xattr
#    detritus before verifying the USB copy's signature, then swap into place
#    while preserving/restoring any prior working USB app on failure.
#    (Omit extended attributes / AppleDouble files on FAT32 with
#    COPYFILE_DISABLE=1 and macOS BSD `cp -X -R`.)
log_msg "[5/5] Installing Aurora Installer.app onto USB ($USB_DIR)..."
_usb_lock_err=""
if ! _usb_lock_err="$(mkdir "$USB_LOCK_DIR" 2>&1)"; then
    if [ -d "$USB_LOCK_DIR" ]; then
        die "another Step 1 builder holds USB lock $USB_LOCK_DIR (wait for it to finish or remove stale lock)."
    fi
    die "failed to acquire USB install lock $USB_LOCK_DIR (${_usb_lock_err:-check USB permissions or free space})!"
fi
USB_LOCK_HELD=1
APP_STAGE_DIR="$(mktemp -d "${USB_DIR}/.aurora-app-new.XXXXXX")" || \
    die "failed to create unique staging directory on USB ($USB_DIR)!"
APP_TMP="${APP_STAGE_DIR}/Aurora Installer.app"
COPYFILE_DISABLE=1 cp -X -R "$APP" "$APP_TMP"
if command -v xattr >/dev/null 2>&1; then
    xattr -cr "$APP_TMP" 2>/dev/null || true
fi
if command -v dot_clean >/dev/null 2>&1; then
    dot_clean -m "$APP_TMP" 2>/dev/null || true
fi
find "$APP_TMP" -name '._*' -delete 2>/dev/null || true
chmod 0755 "$APP_TMP/Contents/MacOS/OmarchyRecovery" 2>/dev/null || true
[ -f "$APP_TMP/Contents/MacOS/OmarchyRecovery" ] || \
    die "failed to install Aurora Installer.app binary onto USB!"
[ -f "$APP_TMP/Contents/Info.plist" ] || \
    die "failed to install Aurora Installer.app Info.plist onto USB!"
[ -f "$APP_TMP/Contents/_CodeSignature/CodeResources" ] || \
    die "failed to install Aurora Installer.app code signature onto USB!"
run_logged codesign --verify --deep --strict "$APP_TMP"
if [ -e "$APP_DST" ]; then
    APP_OLD_PARENT="$(mktemp -d "${USB_DIR}/.aurora-app-old.XXXXXX")" || \
        die "failed to create unique backup directory on USB ($USB_DIR)!"
    APP_OLD="${APP_OLD_PARENT}/Aurora Installer.app"
    mv "$APP_DST" "$APP_OLD" || \
        die "failed to back up previous Aurora Installer.app on USB!"
fi
if mv "$APP_TMP" "$APP_DST" && \
   [ ! -e "$APP_DST/Aurora Installer.app" ] && \
   [ -f "$APP_DST/Contents/MacOS/OmarchyRecovery" ] && \
   [ -f "$APP_DST/Contents/Info.plist" ] && \
   [ -f "$APP_DST/Contents/_CodeSignature/CodeResources" ]; then
    APP_TMP=""
    rmdir "$APP_STAGE_DIR" 2>/dev/null || rm -rf "$APP_STAGE_DIR" 2>/dev/null || true
    APP_STAGE_DIR=""
    if [ -n "$APP_OLD_PARENT" ] && [ -e "$APP_OLD_PARENT" ]; then
        rm -rf "$APP_OLD_PARENT" 2>/dev/null || log_err "WARNING: Could not remove previous app backup at $APP_OLD_PARENT"
    fi
    APP_OLD=""
    APP_OLD_PARENT=""
else
    if [ -n "$APP_OLD" ] && [ -e "$APP_OLD" ]; then
        _bad_parent=""
        if [ -e "$APP_DST" ]; then
            _bad_parent="$(mktemp -d "${USB_DIR}/.aurora-app-bad.XXXXXX" 2>/dev/null || true)"
            if [ -n "$_bad_parent" ]; then
                mv "$APP_DST" "${_bad_parent}/Aurora Installer.app" 2>/dev/null || true
            fi
        fi
        if [ ! -e "$APP_DST" ] && mv "$APP_OLD" "$APP_DST" 2>/dev/null; then
            APP_OLD=""
            rmdir "$APP_OLD_PARENT" 2>/dev/null || true
            APP_OLD_PARENT=""
            [ -n "$_bad_parent" ] && rm -rf "$_bad_parent" 2>/dev/null || true
            log_err "NOTE: Restored previous Aurora Installer.app after activation failure."
        else
            log_err "ERROR: Failed to restore previous Aurora Installer.app; backup preserved at: $APP_OLD"
        fi
    fi
    die "failed to activate verified Aurora Installer.app on USB!"
fi
rmdir "$USB_LOCK_DIR" 2>/dev/null || true
USB_LOCK_HELD=0
sync

log_msg ""
log_msg "================================================================"
log_msg "  CHECK: Find My Mac / Activation Lock"
log_msg "================================================================"
FMM_CLEAN=0
AL_DISABLED=0
FMM_RC=0
FMM_NVRAM="$(nvram -p 2>/dev/null)" || FMM_RC=$?
if [ "$FMM_RC" -ne 0 ] || [ -z "${FMM_NVRAM//[[:space:]]/}" ]; then
    log_msg "WARNING: Could not read NVRAM (nvram -p exit $FMM_RC); Find My Mac status is UNKNOWN."
    log_msg "Confirm Find My Mac is OFF in System Settings -> [Your Name] -> iCloud -> Find My Mac."
else
    case "$FMM_NVRAM" in
        *fmm-mobileme-token-FMM*)
            log_msg "WARNING: Find My Mac token (fmm-mobileme-token-FMM) is PRESENT in NVRAM!"
            log_msg "Turn it off in System Settings -> [Your Name] -> iCloud -> Find My Mac"
            log_msg "before deleting macOS!"
            ;;
        *)
            FMM_CLEAN=1
            log_msg "OK: fmm-mobileme-token-FMM not present in NVRAM."
            ;;
    esac
fi
AL_CHECKED=0
AL_CONFLICT=0
if system_profiler SPHardwareDataType > "$WORK/hw.txt" 2>/dev/null; then
    AL_LINES="$(awk -F': ' '/Activation Lock Status:/ { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2 }' "$WORK/hw.txt" || true)"
    if [ -n "$AL_LINES" ]; then
        AL_COUNT=0
        AL_DISABLED_COUNT=0
        while IFS= read -r _al_val; do
            [ -n "$_al_val" ] || continue
            AL_CHECKED=1
            AL_COUNT=$((AL_COUNT + 1))
            log_msg "Activation Lock Status: $_al_val"
            case "$_al_val" in
                Disabled|disabled)
                    AL_DISABLED_COUNT=$((AL_DISABLED_COUNT + 1))
                    ;;
                *)
                    AL_CONFLICT=1
                    ;;
            esac
        done <<< "$AL_LINES"
        if [ "$AL_COUNT" -ge 1 ] && [ "$AL_CONFLICT" -eq 0 ] && [ "$AL_DISABLED_COUNT" -eq "$AL_COUNT" ]; then
            AL_DISABLED=1
        elif [ "$AL_CHECKED" -eq 1 ]; then
            log_msg "WARNING: Activation Lock is not Disabled (or conflicting statuses reported)! Turn off Find My Mac first!"
        fi
    fi
fi
if [ "$AL_CHECKED" -eq 0 ]; then
    log_msg "WARNING: Could not read Activation Lock Status from system_profiler (status UNKNOWN)."
    log_msg "Confirm Find My Mac is OFF in System Settings -> [Your Name] -> iCloud -> Find My Mac."
fi

log_msg ""
if [ "$FMM_CLEAN" -eq 1 ] && [ "$AL_DISABLED" -eq 1 ]; then
    log_msg "================================================================"
    log_msg "  STEP 1 COMPLETE — READY FOR STEP 2 (PAIRED 1TR RECOVERY)"
    log_msg "================================================================"
else
    log_msg "================================================================"
    log_msg "  STEP 1 BUILD COMPLETE — ACTION REQUIRED BEFORE STEP 2"
    log_msg "================================================================"
    log_msg "WARNING: Aurora Installer.app built and installed to USB, but Find My Mac /"
    log_msg "         Activation Lock was NOT confirmed Disabled above!"
    log_msg "         Turn OFF Find My Mac in System Settings -> [Your Name] -> iCloud"
    log_msg "         -> Find My Mac (or at icloud.com/find) and confirm Activation Lock"
    log_msg "         Status is Disabled BEFORE running Step 2 in 1TR."
fi
log_msg "Before shutting down:"
log_msg "  - Confirm Find My Mac is OFF (System Settings -> iCloud -> Find My Mac)."
log_msg "  - Confirm Aurora is the DEFAULT Startup Disk (System Settings -> General"
log_msg "    -> Startup Disk). Holding Power enters the default OS's paired 1TR,"
log_msg "    and remove-macos requires Aurora to be the default startup disk."
log_msg "  - Keep AC power connected and a verified external backup ready."
log_msg ""
log_msg "Next steps:"
log_msg "1. Shut down your Mac completely (keep this USB drive plugged in)."
log_msg "2. Hold the Power button until 'Loading startup options' appears."
log_msg "3. Select Options -> Continue -> Aurora stub volume -> Utilities -> Terminal."
log_msg "4. Run Step 2:"
log_msg ""
log_msg "     sh /Volumes/AURORA1TR/go"
log_msg "   (or: sh /Volumes/AURORA1TR/2-RUN-IN-1TR.sh)"
log_msg ""
report_log_status "Build log saved to"
log_msg ""

sync

# Optional autonomous clean-shutdown handoff (never fails the build if declined).
if [ "$NO_SHUTDOWN" -eq 0 ] && [ -t 0 ]; then
    printf "Press 's' + Enter to shut down macOS now (keep USB plugged in, then hold Power for 1TR), or press Enter to stay in macOS: "
    SHUTDOWN_ANS=""
    IFS= read -r SHUTDOWN_ANS || SHUTDOWN_ANS=""
    case "$SHUTDOWN_ANS" in
        s|S)
            echo "Requesting clean macOS shutdown..."
            sync
            if osascript -e 'tell application "System Events" to shut down' >/dev/null 2>&1; then
                echo "Shutdown initiated. Once powered off, hold Power until 'Loading startup options' appears."
            else
                echo "NOTE: Automated shutdown was declined or macOS Automation permission is not granted."
                echo "Please use Apple menu -> Shut Down manually (keep USB plugged in), then hold Power for 1TR."
            fi
            ;;
        *)
            echo "Staying in macOS. Shut down via Apple menu -> Shut Down when ready for 1TR."
            ;;
    esac
fi
