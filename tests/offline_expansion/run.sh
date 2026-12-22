#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
# Fedora Linux only. Exercise synthetic data without a device or disk argument.
set -euo pipefail
umask 077
ulimit -c 0
unset CDPATH

fail() {
  printf '%s\n' "$1" >&2
  exit 1
}

(( $# == 0 && BASH_VERSINFO[0] >= 5 && UID == EUID && EUID != 0 )) ||
  fail 'Run this test as a normal user with Bash 5 and no arguments.'
[[ $(uname -s) == Linux ]] || fail 'The portable relocation runner requires Linux.'
jobs=${AURORA_BUILD_JOBS:-10}
[[ $jobs =~ ^[1-9][0-9]*$ ]] || fail 'Set AURORA_BUILD_JOBS to a positive integer.'
compiler=$(type -P swiftc) || fail 'Add a Swift 6 Linux toolchain to PATH.'
compiler=$(realpath -e -- "$compiler")
swift=${compiler%/bin/*}
[[ -x $swift/bin/swiftc && -x $swift/bin/swift-format && -d $swift/lib/swift/linux ]] ||
  fail 'The Swift toolchain must include swift-format and the Linux runtime.'
for tool in bwrap cryptsetup python3 readelf; do
  [[ -x /usr/bin/$tool ]] || fail "Missing /usr/bin/$tool"
done

# Expose only the source directories used by the fixtures. Include the
# shared removal gate because Recovery references it through a symlink.
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
inputs=()
for file in macOS/Recovery macOS/Sources/AuroraAppleInstaller/MacOSRemovalFeature.swift \
  macOS/Tests/AuroraAppleInstallerTrustCoreTests/Fixtures/m1-pro-2026-09-28 \
  tests/offline_expansion tools/whole-disk asahi_firmware/apfs_ro.py; do
  [[ $(realpath -e -- "$root/$file") == "$root/$file" ]] || fail "Unexpected source path $file"
  inputs+=(--ro-bind "$root/$file" "/src/$file")
done

# Build output and caches vanish with this private namespace. The LUKS2
# fixture creates a second namespace with its own /dev and anonymous file.
exec /usr/bin/bwrap --unshare-all --die-with-parent --new-session --cap-drop ALL \
  --ro-bind /usr /usr --ro-bind "$swift" /swift "${inputs[@]}" \
  --symlink usr/bin /bin --symlink usr/sbin /sbin --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
  --dev /dev --proc /proc --tmpfs /tmp --tmpfs /sys --tmpfs /var --tmpfs /run --tmpfs /etc \
  --symlink ../usr/lib/os-release /etc/os-release --ro-bind-try /etc/alternatives/ld /etc/alternatives/ld \
  --ro-bind-try /etc/ld.so.cache /etc/ld.so.cache --chdir /src --clearenv \
  --setenv PATH /swift/bin:/usr/bin:/usr/sbin:/bin:/sbin --setenv HOME /tmp --setenv TMPDIR /tmp \
  --setenv LC_ALL C.UTF-8 --setenv SWIFT_BACKTRACE enable=no --setenv AURORA_BUILD_JOBS "$jobs" \
  /bin/bash -euo pipefail -s <<'CHECKS'
umask 077
(( UID == EUID && EUID != 0 ))
[[ $(stat -f -c %T /tmp) == tmpfs && ! -e /dev/mapper/control && ! -e /dev/loop-control ]]
for entry in /dev/*; do
  [[ ! -b $entry ]]
done

grep -Eq '^REMOVE_MACOS_ENABLED = False$' tools/whole-disk/aurora_whole_disk.py
grep -Eq 'static let isEnabled = false$' macOS/Recovery/Sources/MacOSRemovalFeature.swift
/usr/bin/python3 -ISB -X pycache_prefix=/tmp/bytecode -m py_compile tests/offline_expansion/*.py
cd macOS/Recovery || exit 1
swiftc --version
removal=(Sources/{InstallBootMode,MacOSRemovalFeature,MacOSRemoval}.swift)
readiness=(Sources/EnrollmentGate.swift Tools/RecoveryReadiness.swift)
common=(Tools/RelocationIO.swift Tests/RelocationDigestLinux.swift)
tables=("${common[@]}" Tools/RelocationTable.swift Tests/RelocationTableFixture.swift)
session=("${tables[@]}" Tools/Relocation{Contents,Session}.swift)
swift-format lint --strict "${removal[@]}" "${session[@]}" "${readiness[@]}" \
  Tests/{MacOSRemoval,RecoveryReadiness,RelocationContents,RelocationTable,RelocationSession}Check.swift \
  Tests/MacOSRemovalLayoutCheck.swift Tests/RelocationImageFixture.swift

compile() {
  local target=$1 segments
  shift
  swiftc -swift-version 6 -warnings-as-errors -j "$AURORA_BUILD_JOBS" "$mode" -module-cache-path /tmp/modules \
    -Xlinker -l:libcrypto.so.3 -Xlinker -z -Xlinker separate-code -Xlinker -z -Xlinker noexecstack \
    "$@" "Tests/$target.swift" -o "/tmp/$target"
  segments=$(readelf -lW "/tmp/$target")
  [[ $segments != *' RWE '* ]]
}

check() {
  compile "$@"
  "/tmp/$1"
}

for mode in -Onone -O; do
  printf 'Running synthetic Recovery and relocation fixtures with %s\n' "$mode"
  check MacOSRemovalCheck "${removal[@]}"
  check MacOSRemovalLayoutCheck "${removal[@]}"
  check RecoveryReadinessCheck "${removal[@]}" "${readiness[@]}"
  check RelocationContentsCheck "${common[@]}" Tools/RelocationContents.swift
  check RelocationTableCheck "${tables[@]}"
  check RelocationSessionCheck "${session[@]}"
  compile RelocationImageFixture "${session[@]}"
  AURORA_1TR_FIXTURE=/tmp/RelocationImageFixture /usr/bin/python3 -ISB - <<'PYTHON'
from pathlib import Path
import sys
import unittest

directory = Path("/src/tests/offline_expansion")
sys.path.insert(0, str(directory))
modules = {p.stem for p in directory.glob("test_*.py")}
if not {"test_bridge", "test_fedora_finish", "test_layout", "test_signed_completion"}.issubset(modules):
    raise SystemExit("Required offline expansion tests are missing")
suite = unittest.TestSuite()
for name in sorted(modules):
    tests = unittest.defaultTestLoader.loadTestsFromName(name)
    if not tests.countTestCases():
        raise SystemExit(f"No test cases in {name}")
    suite.addTests(tests)
count = suite.countTestCases()
result = unittest.TextTestRunner(verbosity=2).run(suite)
if (not result.wasSuccessful() or result.testsRun != count
        or result.skipped or result.expectedFailures):
    raise SystemExit("Every offline expansion test must run and pass")
PYTHON
done
printf '%s\n' 'Synthetic checks passed. Live Recovery and migration remain untested.'
CHECKS
