#!/bin/bash
# SPDX-License-Identifier: MIT
# Pack the aurora-whole-disk mkinitcpio hook with the real mkinitcpio inside an
# Arch Linux container:
#   docker run --rm -v "$PWD:/src:ro" archlinux:latest bash /src/tools/whole-disk/mkinitcpio-test.sh
set -euo pipefail

src=${SRC:-/src}
[[ -r $src/tools/whole-disk/Makefile ]] || { echo "no aurora-installer checkout at $src" >&2; exit 2; }

pacman -Sy --noconfirm --needed mkinitcpio linux python util-linux btrfs-progs e2fsprogs gawk make >/dev/null
stage=/tmp/aurora-whole-disk-root
rm -rf "$stage"
make -C "$src/tools/whole-disk" install DESTDIR="$stage" >/dev/null
cp -a "$stage/." /
systemd-analyze verify "$src/tools/whole-disk/mkinitcpio/aurora-whole-disk-initramfs.service" \
  >/tmp/aurora-whole-disk.verify 2>&1 || {
  cat /tmp/aurora-whole-disk.verify >&2
  exit 1
}
echo 'PASS systemd initrd unit verifies'

kver=$(ls /usr/lib/modules | head -1)
[[ -n $kver ]] || { echo 'no kernel module tree' >&2; exit 2; }

build_image() {
  local hooks=$1 image=$2 list=$3 log=$4
  cat > /etc/mkinitcpio.conf <<EOF
MODULES=()
BINARIES=()
FILES=()
HOOKS=($hooks)
COMPRESSION=cat
EOF

  rm -f "$image"
  mkinitcpio -k "$kver" -g "$image" >"$log" 2>&1 || {
    cat "$log" >&2
    exit 1
  }
  lsinitcpio "$image" > "$list"
  if grep -q 'ERROR' "$log"; then
    echo "FAIL mkinitcpio reported errors for $hooks" >&2
    cat "$log" >&2
    exit 1
  fi
}

fail=0
need() {
  local pattern=$1 message=$2 list=$3
  if grep -q "$pattern" "$list"; then
    echo "PASS $message"
  else
    echo "FAIL $message" >&2
    fail=1
  fi
}

build_image 'base systemd modconf block sd-encrypt filesystems fsck' \
  /tmp/aurora-whole-disk.img /tmp/aurora-whole-disk.list /tmp/aurora-whole-disk.log
list=/tmp/aurora-whole-disk.list
need '^usr/bin/python3' 'Python interpreter is packed' "$list"
need '^usr/lib/python.*/encodings/__init__\.py' 'Python stdlib is packed' "$list"
need '^usr/bin/aurora-whole-disk' 'command wrapper is packed' "$list"
need '^usr/bin/tr' 'device-tree UUID reader is packed' "$list"
need '^usr/lib/aurora-whole-disk/initramfs-runner' 'shared runner is packed' "$list"
need '^usr/lib/aurora-whole-disk/aurora_whole_disk\.py' 'Python tool is packed' "$list"
need '^usr/lib/aurora-whole-disk/apfs_ro\.py' 'APFS reader is packed' "$list"
need '^usr/lib/systemd/system/aurora-whole-disk-initramfs\.service' 'systemd initrd service is packed' "$list"
need '^usr/lib/systemd/system/sysroot\.mount\.d/aurora-whole-disk\.conf' 'sysroot ordering drop-in is packed' "$list"
need '^usr/lib/systemd/system/systemd-cryptsetup@\.service\.d/aurora-whole-disk\.conf' \
  'cryptsetup ordering drop-in is packed' "$list"
need '^usr/lib/systemd/system/initrd\.target\.wants/aurora-whole-disk-initramfs\.service' 'initrd service link is packed' "$list"
need '^hooks/aurora-whole-disk' 'busybox runtime hook is packed' "$list"

build_image 'systemd modconf block sd-encrypt filesystems fsck' \
  /tmp/aurora-whole-disk-pure.img /tmp/aurora-whole-disk-pure.list /tmp/aurora-whole-disk-pure.log
pure=/tmp/aurora-whole-disk-pure.list
need '^usr/bin/sh' 'pure systemd image has shell for the wrapper' "$pure"
need '^usr/bin/mkdir' 'pure systemd image has mkdir for the runner' "$pure"
need '^usr/bin/rm' 'pure systemd image has rm for runner retries' "$pure"
need '^usr/lib/systemd/system/systemd-cryptsetup@\.service\.d/aurora-whole-disk\.conf' \
  'pure systemd image has cryptsetup ordering drop-in' "$pure"

echo 'PASS mkinitcpio built without errors'
exit "$fail"
