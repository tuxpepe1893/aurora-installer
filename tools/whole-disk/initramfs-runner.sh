#!/bin/bash
# SPDX-License-Identifier: MIT

aurora_whole_disk_initramfs() {
  local rc line
  if [[ -e /run/aurora-whole-disk/initramfs-fatal ]]; then
    IFS= read -r rc < /run/aurora-whole-disk/initramfs-fatal || rc=4
    [[ $rc =~ ^[0-9]+$ ]] || rc=4
    return "$rc"
  fi
  [[ ! -e /run/aurora-whole-disk/initramfs-ran ]] || return 0
  # A real attempt is not repeated at pre-mount. A controlled refusal (rc 2)
  # clears the active attempt marker so the booted fallback can count it; rc 5
  # means the ESP was not visible yet, so pre-mount gets one retry. Any other
  # failure is fatal and its status is replayed if a later hook pass runs.
  # An attempt marker without one of those outcomes is incomplete; do not boot
  # past a migration whose outcome could not be recorded.
  if [[ -e /run/aurora-whole-disk/initramfs-attempted ]]; then
    return 4
  fi
  [[ ! -e /run/aurora-whole-disk/initramfs-hook-ran ]] || return 0
  # The pre-mount hook is too late for LUKS: cryptsetup can start at coldplug.
  if [[ -e /proc/device-tree/chosen/aurora,efi-system-partition ||
        -e /proc/device-tree/chosen/asahi,efi-system-partition ]]; then
    modprobe nvme-apple 2>/dev/null || :
    if [[ ${AURORA_WHOLE_DISK_WAIT_FOR_ESP:-} == 1 ]] && command -v udevadm >/dev/null 2>&1 &&
       command -v tr >/dev/null 2>&1; then
      local chosen uuid
      for chosen in /proc/device-tree/chosen/aurora,efi-system-partition \
        /proc/device-tree/chosen/asahi,efi-system-partition; do
        if [[ -e $chosen ]]; then
          uuid=$(tr -d '\0' < "$chosen" 2>/dev/null) || :
          [[ -z ${uuid:-} ]] || break
        fi
      done
      if [[ ${uuid:-} =~ ^[0-9A-Fa-f-]+$ ]]; then
        # Match systemd's usual device timeout without sleeping or polling;
        # udevadm waits for the device event and its queued processing.
        udevadm wait --initialized=yes --settle --timeout=90 \
          "/dev/disk/by-partuuid/${uuid,,}" 2>/dev/null || :
      fi
    fi
  fi
  mkdir -p /run/aurora-whole-disk || return 4
  : > /run/aurora-whole-disk/initramfs-attempted || return 4
  : > /run/aurora-whole-disk/initramfs-hook-ran || return 4
  LC_ALL=C PYTHONUNBUFFERED=1 /usr/bin/aurora-whole-disk initramfs --yes 2>&1 |
    while IFS= read -r line || [[ -n $line ]]; do
      if [[ -w /dev/console ]]; then
        printf '%s\n' "$line" >/dev/console
      else
        printf '%s\n' "$line"
      fi
      if [[ -w /dev/kmsg ]]; then
        printf '<6>aurora-whole-disk: %s\n' "$line" 2>/dev/null >/dev/kmsg || :
      fi
    done
  rc=${PIPESTATUS[0]}
  if (( rc == 5 )); then
    rm -f /run/aurora-whole-disk/initramfs-attempted \
      /run/aurora-whole-disk/initramfs-hook-ran
    return 0
  elif (( rc == 0 )); then
    : > /run/aurora-whole-disk/initramfs-ran
  elif (( rc == 2 )); then
    rm -f /run/aurora-whole-disk/initramfs-attempted
  else
    printf '%s\n' "$rc" > /run/aurora-whole-disk/initramfs-fatal || :
    return "$rc"
  fi
  return 0
}

aurora_whole_disk_initramfs
