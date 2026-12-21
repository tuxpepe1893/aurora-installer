#!/bin/bash
# SPDX-License-Identifier: MIT
# Only the guest ever partitions or mounts a disk. It gets either no disk
# or one new raw image created in the runner's private scratch directory.
set -euo pipefail
export PATH=/usr/bin:/usr/sbin:/bin:/sbin LC_ALL=C
if (( EUID == 0 )); then
  echo "Run this as an ordinary user." >&2
  exit 1
fi
encrypted=0
shrink=0
cuts=0
memory=2304
if (( $# == 0 )); then
  restart=0
elif (( $# == 1 )) && [[ $1 == --restart ]]; then
  restart=1
elif (( $# == 1 )) && [[ $1 == --restart-luks ]]; then
  restart=1
  encrypted=1
elif (( $# == 1 )) && [[ $1 == --restart-shrink || $1 == --restart-shrink-cuts ]]; then
  if [[ $1 == --restart-shrink-cuts ]]; then
    cuts=1
  fi
  restart=1
  encrypted=1
  shrink=1
  memory=1024
else
  echo "Usage: guest-test.sh [--restart|--restart-luks|--restart-shrink|--restart-shrink-cuts]" >&2
  exit 1
fi
case $(uname -m) in
  aarch64) qemu="qemu-system-aarch64"; machine=virt,gic-version=3; console=ttyAMA0 ;;
  x86_64) qemu="qemu-system-x86_64"; machine=q35; console=ttyS0 ;;
  *) echo "Need AArch64 or x86-64 Linux." >&2; exit 1 ;;
esac
repo=$(realpath "$(dirname "$0")/../..")
kver=$(uname -r)
modules=/usr/lib/modules/$kver
kernel=$modules/vmlinuz
[[ -r $kernel ]] || kernel=/boot/vmlinuz-$kver
installer=/usr/lib/dracut/dracut-install
if [[ ! -x $installer || ! -r $kernel ]]; then
  echo "Need dracut-install and a readable image of the running kernel." >&2
  exit 1
fi
for tool in "$qemu" cpio depmod python3 sed timeout; do
  command -v "$tool" >/dev/null || { echo "Missing dependency: $tool" >&2; exit 1; }
done
scratch=$(realpath "${TMPDIR:-/tmp}")
work=$(mktemp -d "$scratch/aurora-guest.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
root=$work/root
mkdir -p "$root"/{dev,proc,sys,run,etc,tmp,usr/{lib,lib64,bin,sbin},src/{tests,tools/{restore,whole-disk},asahi_firmware}}
for name in bin sbin lib lib64; do
  ln -s "usr/$name" "$root/$name"
done
ln -s /proc/self/mounts "$root/etc/mtab"
stdlib=$(python3 -I -c 'import sysconfig; print(sysconfig.get_path("stdlib"))')
mkdir -p "$root/$stdlib"
(
  cd "$stdlib"
  find . \( -name site-packages -o -name __pycache__ -o -name test -o -name lib-dynload \) -prune -o -name '*.py' -type f -print0 |
    cpio --quiet --null -pdm "$root/$stdlib"
)
"$installer" -D "$root" -l -a bash sh mount umount lsblk blockdev losetup modprobe sfdisk partx \
  findmnt blkid udevadm wipefs sleep sync mkfs.vfat mkfs.btrfs btrfs python3 cat mkdir \
  grep uname systemctl cryptsetup dmsetup /usr/lib/systemd/systemd-udevd \
  /usr/lib/udev/rules.d/{10-dm,13-dm-disk,60-persistent-storage,95-dm-notify}.rules \
  "$stdlib"/lib-dynload/*.so
if (( restart )); then
  "$installer" -D "$root" -m virtio_pci virtio_blk
  if (( encrypted )); then
    "$installer" -D "$root" -m dm_crypt
  fi
else
  for name in mkfs.hfsplus fsck.hfsplus; do
    path=${HFSPLUS_BIN:-/usr/bin}/$name
    [[ -x $path ]] || { echo "Set HFSPLUS_BIN to the directory containing $name." >&2; exit 1; }
    "$installer" -D "$root" -l "$(realpath "$path")" "/usr/bin/$name"
  done
  "$installer" -D "$root" -m loop hfsplus dm_crypt
fi
"$installer" -D "$root" -m btrfs vfat nls_cp437 nls_ascii nls_iso8859-1 nls_utf8
cp "$modules"/modules.{order,builtin,builtin.modinfo} "$root/usr/lib/modules/$kver/"
depmod -b "$root" "$kver"
for f in tests/{test_installer_media,whole_disk_fixtures,whole_disk_guest}.py tests/whole_disk_guest{,_shrink}.sfdisk \
  tools/restore/{installer_media,apple_remote,aurora_restore}.py \
  tools/whole-disk/aurora_whole_disk.py asahi_firmware/apfs_ro.py; do
  cp "$repo/$f" "$root/src/$f"
done
cat > "$root/init" <<'INIT'
#!/bin/bash
[[ $$ == 1 ]] || exit 1
export PATH=/usr/bin:/usr/sbin:/bin:/sbin LC_ALL=C PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 NO_COLOR=1
set -eu
mount -t devtmpfs devtmpfs /dev
mount -t proc proc /proc
grep -qw aurora_guest_test=1 /proc/cmdline || exit 1
mount -t sysfs sys /sys
mount -t tmpfs tmpfs /tmp
mount -t tmpfs tmpfs /run
exec </dev/console >/dev/console 2>&1
uname -a
/usr/lib/systemd/systemd-udevd --daemon --resolve-names=never
modprobe btrfs
modprobe vfat
cd /src/tests
if ! grep -qw aurora_guest_phase=loop /proc/cmdline; then
  modprobe virtio_pci
  modprobe virtio_blk
  if grep -qw aurora_guest_luks=1 /proc/cmdline; then
    modprobe dm_crypt
  fi
  udevadm settle
  PYTHONPATH=/src/tools/whole-disk python3 whole_disk_guest.py
  if grep -qw aurora_guest_phase=finish /proc/cmdline; then
    systemctl --force --force poweroff
    exit 1
  fi
  systemctl --force --force reboot
  exit 1
fi
for name in loop hfsplus dm_crypt; do
  modprobe "$name"
done
python3 - <<'PY'
import unittest
suite = unittest.defaultTestLoader.loadTestsFromName("test_installer_media.LoopWrite")
result = unittest.TextTestRunner(verbosity=2).run(suite)
if not result.wasSuccessful() or result.skipped or result.testsRun != 1:
    raise SystemExit(1)
print("PASS guest: loop-media")
PY
PYTHONPATH=/src/tools/whole-disk python3 whole_disk_guest.py
echo 'PASS guest: all scenarios'
systemctl --force --force poweroff
INIT
chmod +x "$root/init"
(cd "$root"; find . -print0 | cpio --quiet --null -o -H newc --owner=0:0) > "$work/initramfs.cpio"
devices=()
fixture=
run_guest() {
  local phase=$1 check log="$work/$1.log"
  shift
  if (( restart )) && [[ ! -f $work/fixture.raw || -L $work/fixture.raw ]]; then
    echo "Missing private guest image." >&2
    exit 1
  fi
  (
    cd "$work"
    timeout 600 "$qemu" -machine "$machine" -cpu max -accel tcg -smp 2 -m "$memory" \
      -no-user-config -nodefaults -no-reboot -display none -nic none -serial stdio -monitor none \
      -kernel "$kernel" -initrd initramfs.cpio "${devices[@]}" \
      -append "console=$console panic=1 quiet aurora_guest_test=1 aurora_guest_phase=$phase aurora_guest_luks=$encrypted aurora_guest_shrink=$shrink aurora_guest_cuts=$cuts $fixture"
  ) | tee "$log"
  # QEMU can exit normally even if the guest panics.
  if grep -q 'Kernel panic' "$log"; then
    exit 1
  fi
  if [[ $phase == esp || $phase == root ]]; then
    grep -Fq "test stop at table-$phase" "$log" || { echo "Missing migration stop." >&2; exit 1; }
  fi
  if (( restart )) && [[ $phase != finish ]]; then
    grep -Fq 'reboot: Restarting system' "$log" || { echo "Missing guest restart." >&2; exit 1; }
  elif [[ $phase == finish ]]; then
    grep -Fq 'reboot: Power down' "$log" || { echo "Missing guest shutdown." >&2; exit 1; }
  fi
  for check in "$@"; do
    grep -q "^PASS guest: $check" "$log" || { echo "Missing result for $check." >&2; exit 1; }
  done
}

if (( ! restart )); then
  run_guest loop loop-media dual-boot "interrupted ESP switch" "LUKS2 after unlock" "encrypted copy space" "all scenarios"
  exit 0
fi

# No device paths or existing images are accepted from callers. QEMU opens
# the same regular file on each launch, with no host filesystem sharing.
python3 -I - "$work/fixture.raw" "$shrink" <<'PYDISK'
import sys
with open(sys.argv[1], "xb") as f:
    f.write(b"aurora-guest-fixture")
    f.truncate((4096 if sys.argv[2] == "1" else 1800) << 20)
PYDISK
devices=(
  -blockdev "driver=file,filename=fixture.raw,node-name=backing"
  -blockdev "driver=raw,file=backing,node-name=fixture"
  -device "virtio-blk-pci,drive=fixture,serial=aurora-fixture,logical_block_size=4096,physical_block_size=4096"
)
# -no-reboot makes QEMU exit on the guest's reset. Recreate the machine
# from scratch on each boot, including its kernel, RAM and initial filesystem.
run_cut() {
  local phase=$1 point=$2
  run_guest "$phase" "interrupted at $point"
  grep -Fq "aurora-whole-disk: test stop at $point" "$work/$phase.log" || {
    echo "Missing migration stop at $point." >&2
    exit 1
  }
}
if (( cuts )); then
  first=prepare
  run_cut "$first" before-root-shrunk
elif (( shrink )); then
  first=prepare
  run_guest "$first" "oversized root handed off and shrunk"
else
  first=esp
  run_guest "$first" "stopped after ESP switch"
fi
baseline=$(sed -nE 's/^FIXTURE ([0-9a-f]{64})\r?$/\1/p' "$work/$first.log")
[[ $baseline =~ ^[0-9a-f]{64}$ ]] || { echo "Missing original GPT digest." >&2; exit 1; }
fixture="aurora_fixture=$baseline"
if (( shrink )); then
  if (( cuts )); then
    run_cut copy copied-root
    run_cut switch table-root
  else
    run_guest copy "reopened shrunken LUKS2 root"
    grep -q '^Moved the encrypted root to byte ' "$work/copy.log" || exit 1
  fi
  run_guest finish "frozen encrypted copy verified after restart"
  exit 0
fi
run_guest root "resumed ESP and stopped after root switch"
if (( encrypted )); then
  run_guest defer "closed LUKS2 root has a pending grow request"
  run_guest grow "grew LUKS2 root after restart and unlock"
  run_guest finish "LUKS2 growth survived restart, repeat claim was a no-op"
else
  run_guest finish "root resumed after second restart"
fi
