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
LOG_FILE="${LOGS_DIR}/prepare-macos-${TS}.log"

log_msg() {
    printf '%s\n' "$*"
    if [ -d "$LOGS_DIR" ] && [ -w "$LOGS_DIR" ]; then
        printf '%s\n' "$*" >> "$LOG_FILE" 2>/dev/null || true
    fi
}

run_logged() {
    if [ -d "$LOGS_DIR" ] && [ -w "$LOGS_DIR" ] && command -v tee >/dev/null 2>&1; then
        "$@" 2>&1 | tee -a "$LOG_FILE"
    else
        "$@"
    fi
}

log_msg "================================================================"
log_msg "  Step 1/3: J715 Automated macOS Builder -> AURORA1TR USB"
log_msg "================================================================"
log_msg "USB directory: $USB_DIR"
log_msg "Log file:      $LOG_FILE"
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

# 2. Extract source to a clean temp workspace.
BASE_TMP="${TMPDIR:-/tmp}"
BASE_TMP="${BASE_TMP%/}"
[ -n "$BASE_TMP" ] || BASE_TMP="/tmp"
WORK="$(mktemp -d "${BASE_TMP}/aurora-1tr-build.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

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
cp "$MAC/Recovery/.build/release/AuroraRecovery" "$BIN"
chmod 0755 "$BIN"

[ "$("$BIN" --build-mode)" = "recovery" ] || {
    echo "ERROR: built binary is not in recovery mode!" >&2
    exit 1
}

dependencies="$(xcrun otool -L "$BIN")"
case "$dependencies" in
    *"/SwiftUI.framework/"*|*"/Combine.framework/"*|*"/CryptoKit.framework/"*|*"/CryptoTokenKit.framework/"*)
        echo "ERROR: Recovery binary links a framework unavailable in older Recovery OS." >&2
        exit 1
        ;;
esac
while IFS= read -r lib; do
    [ -n "$lib" ] || continue
    case "$lib" in
        libswiftCore.dylib|libswiftDarwin.dylib|libswiftDispatch.dylib|libswiftObjectiveC.dylib|libswift_Concurrency.dylib) ;;
        *)
            echo "ERROR: Recovery binary requires $lib, which older Recovery OS lacks." >&2
            exit 1
            ;;
    esac
done < <(printf '%s\n' "$dependencies" | awk '/\/usr\/lib\/swift\// && !/, weak\)/ { sub(/^.*\/usr\/lib\/swift\//, ""); sub(/[[:space:]].*$/, ""); print }')

if grep -REn '^[[:space:]]*import[[:space:]]+(SwiftUI|Combine|CryptoKit|CryptoTokenKit)' "$MAC/Recovery/Sources"; then
    echo "ERROR: Recovery sources import a framework unavailable in older Recovery OS." >&2
    exit 1
fi

# Extract strings to a file before grepping so `grep -q` never triggers
# SIGPIPE (exit 141) on `strings` under `set -o pipefail`.
strings "$BIN" > "$WORK/bin.strings"
grep -Fq 'accept-recovery-lockout-risk' "$WORK/bin.strings" || {
    echo "ERROR: accept-recovery-lockout-risk flag missing from binary!" >&2
    exit 1
}
grep -Fq 'accept-missing-recovery-key' "$WORK/bin.strings" || {
    echo "ERROR: accept-missing-recovery-key flag missing from binary!" >&2
    exit 1
}
grep -Fq 'remove-macos' "$WORK/bin.strings" || {
    echo "ERROR: remove-macos command missing from binary!" >&2
    exit 1
}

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
run_logged codesign --force --sign - "$APP"
run_logged codesign --verify --deep --strict "$APP"

run_logged xcrun clang -fobjc-arc -Wall -Wextra -Werror -framework Foundation -framework AppKit \
    "$MAC/Recovery/Tests/BundleLookupCheck.m" -o "$WORK/bundle-lookup-check"
run_logged "$WORK/bundle-lookup-check" "$APP"

# 6. Copy finished app to USB drive (omit extended attributes / AppleDouble
#    files on FAT32 with macOS BSD `cp -X -R`).
log_msg "[5/5] Installing Aurora Installer.app onto USB ($USB_DIR)..."
rm -rf "$APP_DST"
cp -X -R "$APP" "$APP_DST"
chmod 0755 "$APP_DST/Contents/MacOS/OmarchyRecovery"
[ -f "$APP_DST/Contents/MacOS/OmarchyRecovery" ] || {
    echo "ERROR: failed to install Aurora Installer.app onto USB!" >&2
    exit 1
}
sync

log_msg ""
log_msg "================================================================"
log_msg "  CHECK: Find My Mac / Activation Lock"
log_msg "================================================================"
FMM_NVRAM="$(nvram -p 2>/dev/null || true)"
case "$FMM_NVRAM" in
    *fmm-mobileme-token-FMM*)
        log_msg "WARNING: Find My Mac token (fmm-mobileme-token-FMM) is PRESENT in NVRAM!"
        log_msg "Turn it off in System Settings -> [Your Name] -> iCloud -> Find My Mac"
        log_msg "before deleting macOS!"
        ;;
    *)
        log_msg "OK: fmm-mobileme-token-FMM not present in NVRAM."
        ;;
esac
if system_profiler SPHardwareDataType > "$WORK/hw.txt" 2>/dev/null; then
    AL_STATUS="$(awk -F': ' '/Activation Lock Status:/ { print $2; exit }' "$WORK/hw.txt" || true)"
    if [ -n "$AL_STATUS" ]; then
        log_msg "Activation Lock Status: $AL_STATUS"
        case "$AL_STATUS" in
            Disabled|disabled) ;;
            *)
                log_msg "WARNING: Activation Lock is not Disabled! Turn off Find My Mac first!"
                ;;
        esac
    fi
fi

log_msg ""
log_msg "================================================================"
log_msg "  STEP 1 COMPLETE — READY FOR STEP 2 (PAIRED 1TR RECOVERY)"
log_msg "================================================================"
log_msg "1. Shut down your Mac completely (keep this USB drive plugged in)."
log_msg "2. Hold the Power button until 'Loading startup options' appears."
log_msg "3. Select Options -> Continue -> Aurora stub volume -> Utilities -> Terminal."
log_msg "4. Run Step 2:"
log_msg ""
log_msg "     sh /Volumes/AURORA1TR/go"
log_msg "   (or: sh /Volumes/AURORA1TR/2-RUN-IN-1TR.sh)"
log_msg ""
log_msg "Build log saved to: $LOG_FILE"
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
