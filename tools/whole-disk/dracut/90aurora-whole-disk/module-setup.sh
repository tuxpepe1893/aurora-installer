#!/bin/bash
# SPDX-License-Identifier: MIT

check() {
  require_binaries @PYTHON@ sfdisk blockdev partx lsblk blkid mount umount \
    udevadm modprobe btrfs e2fsck resize2fs || return 1
  [[ ${AURORA_WHOLE_DISK_INCLUDE_INITRAMFS:-} == 1 ]] && return 0
  if [[ ${hostonly:-} ]]; then
    local esp
    for esp in /boot/efi /boot /efi; do
      [[ -f $esp/aurora/whole-disk/removed.json ]] || continue
      if @PYTHON@ -I -c 'import json, sys
try:
    with open(sys.argv[1]) as f:
        record = json.load(f)
except (OSError, ValueError):
    sys.exit(1)
sys.exit(not (isinstance(record, dict) and record.get("boot_mode") == "single_boot"
              and record.get("one_shot_initramfs") is True
              and record.get("migrationBackend") != "userland"))' "$esp/aurora/whole-disk/removed.json"; then
        return 0
      fi
    done
  fi
  return 255
}

depends() {
  echo base
}

installkernel() {
  hostonly='' instmods vfat nls_cp437 nls_ascii nls_iso8859-1 btrfs ext4 nvme-apple
}

install() {
  local python=@PYTHON@ libdir=@LIBDIR@ stdlib platstdlib path dep tree
  local -a trees=() extensions=()
  stdlib=$("$python" -I -c 'import sysconfig; print(sysconfig.get_path("stdlib"))') || return 1
  platstdlib=$("$python" -I -c 'import sysconfig; print(sysconfig.get_path("platstdlib"))') || return 1
  trees=("$stdlib")
  [[ $platstdlib == "$stdlib" ]] || trees+=("$platstdlib")

  inst_multiple "$python" /bin/bash sfdisk blockdev partx lsblk blkid mount umount \
    udevadm modprobe btrfs e2fsck resize2fs || return 1
  for tree in "${trees[@]}"; do
    [[ -d $tree ]] || continue
    # tkinter is unused here, and its native libraries are optional on the host.
    while IFS= read -r -d '' path; do
      inst_simple "$path" || return 1
      if [[ $path == *.so ]]; then
        extensions+=("$path")
      elif [[ $path == *.py && -f $path && ! -L $path && -x $path ]]; then
        chmod a-x "$initdir$path" || return 1
      fi
    done < <(find "$tree" \( -name __pycache__ -o -name site-packages -o -name dist-packages \
      -o -name test -o -name tests -o -name tkinter -o -name '_tkinter*' \) -prune \
      -o \( -type f -o -type l \) -print0)
  done
  if (( ${#extensions[@]} )); then
    while IFS= read -r dep; do
      inst_simple "$dep" || return 1
    done < <(LC_ALL=C ldd "${extensions[@]}" |
      awk '$2 == "=>" && $3 ~ /^\// { print $3 }' | sort -u)
  fi
  inst_simple @PREFIX@/bin/aurora-whole-disk /usr/bin/aurora-whole-disk || return 1
  inst_simple "$libdir/initramfs-runner" /usr/lib/aurora-whole-disk/initramfs-runner || return 1
  inst_simple "$libdir/aurora_whole_disk.py" || return 1
  inst_simple "$libdir/apfs_ro.py" || return 1
  if [[ -f $libdir/product ]]; then
    inst_simple "$libdir/product" || return 1
  fi
  local experimental=${AURORA_WHOLE_DISK_EXPERIMENTAL_FILE:-/etc/aurora/whole-disk-experimental}
  if [[ -f $experimental ]]; then
    inst_simple "$experimental" /etc/aurora/whole-disk-experimental || return 1
  fi
  inst_hook pre-udev 20 "$moddir/aurora-whole-disk-initramfs.sh"
  inst_hook pre-mount 20 "$moddir/aurora-whole-disk-initramfs.sh"
}
