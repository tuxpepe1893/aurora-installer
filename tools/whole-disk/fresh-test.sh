#!/bin/bash
# Fresh whole-disk installation, proven on disk images without a Mac:
# the Recovery planner's checks, then the planner and the disk stage
# (aurora-fresh-install built for tests) replayed on the J473's factory table.
#   fresh-test.sh OUT [GPT]   (GPT: j473, the default, or a file with LBA 1-5)
# Needs docker and enough disk for the sparse images (251 GB apparent each, a
# few MB used). The Python replay runs in a pinned Ubuntu image because the
# Swift binaries need a matching glibc and the tests need sfdisk --sector-size.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$here/../..
rec=$root/macOS/Recovery
out=$(mkdir -p "$1" && cd "$1" && pwd)
gpt=${2:-j473}
runner=aurora-fresh-test-runner:ubuntu-26.04-v2
if ! docker image inspect "$runner" >/dev/null 2>&1; then
  build=$(mktemp -d)
  trap 'rm -rf "$build"' EXIT
  cat > "$build/Dockerfile" <<'DOCKERFILE'
FROM ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3 fdisk dosfstools libcurl4 make && rm -rf /var/lib/apt/lists/*
DOCKERFILE
  docker build -t "$runner" "$build"
fi
gpt_mount=()
gpt_in_container=$gpt
if [[ -f $gpt ]]; then
  gpt_host=$(cd "$(dirname "$gpt")" && pwd)/$(basename "$gpt")
  gpt_mount=(-v "$gpt_host":/fresh-gpt:ro)
  gpt_in_container=/fresh-gpt
fi
fresh_python() {
  docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 \
    -v "$root":/src:ro -v "$out":/out "${gpt_mount[@]}" -w /src "$runner" python3 -I "$@"
}
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v "$rec":/src:ro -v "$root/macOS/Sources":/Sources:ro -v "$out":/out -w /src swift:6.2 bash -c '
set -e
s="Sources/InstallBootMode.swift Sources/MacOSRemovalFeature.swift Sources/MacOSRemoval.swift Sources/FreshWholeDisk.swift"
e=Sources/EnrollmentGate.swift
swiftc $s Tests/FreshWholeDiskCheck.swift -o /out/fresh-check
/out/fresh-check
swiftc $s $e Sources/FreshWholeDiskInstall.swift Tests/FreshWholeDiskGateCheck.swift -o /out/fresh-gate-check
/out/fresh-gate-check
swiftc $s Tests/MacOSRemovalCheck.swift -o /out/removal-check
/out/removal-check
swiftc -O -parse-as-library -static-stdlib $s Tools/FreshWholeDiskTool.swift -o /out/fresh-whole-disk-tool
clang -c -O1 -Wall -Wextra -Werror Tests/Linux/shim.c -o /out/startup-shim.o
stage2="Sources/Account/RecoveryDigest.swift Sources/RestoreImageKey.swift Tests/Linux/RestoreImageKeyAgreement.swift Sources/RestoreImageMember.swift Sources/RestoreImageDirectory.swift Sources/RestoreImageStream.swift Sources/RestoreImageArchive.swift Sources/RestoreImageResourceFork.swift Sources/RestoreImageStubPlan.swift Sources/RestoreImageStubFiles.swift"
fresh="$s $e Sources/FreshWholeDiskInstall.swift Sources/FreshStartupContainer.swift Sources/FreshStartupFiles.swift Sources/RestoreImageSource.swift Sources/FreshStartupInstall.swift Sources/FreshFirstOwner.swift"
swiftc -O -parse-as-library -static-stdlib -D FRESH_WHOLE_DISK_TEST -I Tests/Linux -I Compression/include $fresh $stage2 Tools/FreshStartupTool.swift /out/startup-shim.o -Xlinker -l:libcrypto.so.3 -o /out/aurora-fresh-startup-test
payload="$fresh $stage2 Sources/Account/AuraStage1.swift Sources/FreshPayload.swift Sources/FreshPayloadInstall.swift"
# Link the later stages so the disk stage can check their inputs before removal.
swiftc -O -parse-as-library -static-stdlib -D FRESH_WHOLE_DISK_TEST -I Tests/Linux -I Compression/include $payload Sources/FreshHardware.swift Sources/FreshPreflight.swift Tools/FreshWholeDiskInstallTool.swift /out/startup-shim.o -Xlinker -l:libcrypto.so.3 -o /out/aurora-fresh-install-test
swiftc -O -parse-as-library -static-stdlib -I Tests/Linux -I Compression/include $payload Tests/FreshPayloadCheck.swift /out/startup-shim.o -Xlinker -l:libcrypto.so.3 -o /out/fresh-payload-check
/out/fresh-payload-check
swiftc -O -parse-as-library -static-stdlib -D FRESH_WHOLE_DISK_TEST -I Tests/Linux -I Compression/include $payload Sources/FreshHardware.swift Tools/FreshPayloadTool.swift /out/startup-shim.o -Xlinker -l:libcrypto.so.3 -o /out/aurora-fresh-payload-test'
fresh_python -m unittest discover -s tests -p 'test_whole_disk.py'
fresh_python tools/whole-disk/fresh-image-test.py /out/fresh-whole-disk-tool "$gpt_in_container" /out/img
rm -rf "$out/img"
fresh_python tools/whole-disk/fresh-install-test.py /out/aurora-fresh-install-test "$gpt_in_container" /out/inst
rm -rf "$out/inst"
fresh_python tools/whole-disk/fresh-startup-test.py /out/aurora-fresh-startup-test /out/aurora-fresh-install-test /out/startup
rm -rf "$out/startup"
fresh_python tools/whole-disk/fresh-payload-test.py /out/aurora-fresh-payload-test /out/aurora-fresh-startup-test /out/aurora-fresh-install-test /out/payload
rm -rf "$out/payload"
