#!/bin/bash
# SPDX-License-Identifier: MIT
# This program runs only in the new Fedora initramfs, before aurora-initrd-root.
# The CPU's boot policy and firmware-selected System ESP remain the primary OS's.
set -euo pipefail
export LC_ALL=C
base=/etc/aurora/secondary
chosen=/sys/firmware/devicetree/base/chosen

stop_secondary_boot() {
  echo "Aurora secondary boot refused. $1" >&2
  exit 1
}

read_uuid() {
  local value
  value=$(tr -d '\000' < "$1")
  value=${value,,}
  [[ $value =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || return 1
  printf '%s' "$value"
}

blocked=0
drivers=0
aliases=0
read -r -a options < /proc/cmdline
for option in "${options[@]}"; do
  case $option in
    module_blacklist=apple_sep) (( ++blocked )) ;;
    rd.driver.blacklist=apple_sep) (( ++drivers )) ;;
    modprobe.blacklist=apple_sep) (( ++aliases )) ;;
    *)
      case ${option//-/_} in
        module_blacklist=*|rd.driver.blacklist=*|modprobe.blacklist=*|apple_sep.os_uuid_*=*)
          stop_secondary_boot 'Conflicting SEP option.'
          ;;
      esac
      ;;
  esac
done
[[ $blocked == 1 && $drivers == 1 && $aliases == 1 && ! -e /sys/module/apple_sep ]] || stop_secondary_boot 'SEP safety policy missing.'
policy=$(tr -d '\000' < "$chosen/aurora,boot-security/policy")
[[ $policy == off ]] || stop_secondary_boot 'The original system boot policy changed.'
primary=$(read_uuid "$base/primary")
esp=$(read_uuid "$base/esp")
boot=$(read_uuid "$base/boot")
root=$(read_uuid "$base/root")
[[ $primary != "$esp" && $primary != "$boot" && $primary != "$root" &&
   $esp != "$root" && $esp != "$boot" && $boot != "$root" ]] || stop_secondary_boot 'Overlapping identities.'
found=0
for file in "$chosen"/{aurora,asahi},efi-system-partition; do
  if [[ -e $file ]]; then
    current=$(read_uuid "$file")
    [[ $current == "$primary" ]] || stop_secondary_boot 'Different primary EFI partition.'
    found=1
  fi
done
(( found )) || stop_secondary_boot 'No firmware handoff.'
[[ ! -e $chosen/aurora,trial && ! -e $chosen/asahi,trial ]] || stop_secondary_boot 'Finish the primary boot trial first.'
for id in "$primary" "$esp" "$boot" "$root"; do
  udevadm wait --timeout=60 "/dev/disk/by-partuuid/$id"
done
udevadm settle --timeout=60
disk=
for id in "$primary" "$esp" "$boot" "$root"; do
  part=/dev/disk/by-partuuid/$id
  [[ -b $part ]] || stop_secondary_boot 'Partition missing.'
  paths=$(lsblk -rnpo NAME,PARTUUID | awk -v id="$id" 'tolower($2) == id {print $1}')
  [[ $paths == "$(readlink -f "$part")" ]] || stop_secondary_boot 'Duplicate or stale partition identity.'
  parent=$(lsblk -ndo PKNAME "$part")
  [[ -n $parent && ( -z $disk || $disk == "$parent" ) ]] || stop_secondary_boot 'More than one disk.'
  disk=$parent
done
secondary=/dev/disk/by-partuuid/$esp
serial=$(blkid -p -s UUID -o value "$secondary")
[[ ${serial^^} == "$(<"$base/serial")" ]] || stop_secondary_boot 'Wrong Fedora EFI filesystem.'
mountpoint=/run/aurora-secondary-check
mkdir -p "$mountpoint"
mount -o ro,nodev,nosuid,noexec -t vfat "$secondary" "$mountpoint"
trap 'umount "$mountpoint"' EXIT
record=$mountpoint/aurora/install-ids
[[ -f $record && ! -L $record && $(stat -c %s "$record") -lt 1024 ]] ||
  stop_secondary_boot 'Installation record missing.'
[[ $(<"$record") == "$(<"$base/install-ids")" ]] || stop_secondary_boot 'Installation IDs changed.'
echo 'Aurora secondary boot verified the primary and the three Fedora partition identities.'
