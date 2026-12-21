#!/bin/bash
# SPDX-License-Identifier: MIT
# Build a diskless, networkless test guest as an ordinary user. Only the
# guest creates loop devices, always from files on its own tmpfs.
set -euo pipefail
export PATH=/usr/bin:/usr/sbin:/bin:/sbin LC_ALL=C
if (( EUID == 0 || $# != 0 )); then
  echo "Run this as an ordinary user without arguments." >&2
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
for tool in "$qemu" cpio depmod python3 timeout; do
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
for name in mkfs.hfsplus fsck.hfsplus; do
  path=${HFSPLUS_BIN:-/usr/bin}/$name
  [[ -x $path ]] || { echo "Set HFSPLUS_BIN to the directory containing $name." >&2; exit 1; }
  "$installer" -D "$root" -l "$(realpath "$path")" "/usr/bin/$name"
done
"$installer" -D "$root" -m loop hfsplus btrfs dm_crypt vfat nls_cp437 nls_ascii nls_iso8859-1 nls_utf8
cp "$modules"/modules.{order,builtin,builtin.modinfo} "$root/usr/lib/modules/$kver/"
depmod -b "$root" "$kver"
for f in tests/{test_installer_media,whole_disk_fixtures,whole_disk_guest}.py tests/whole_disk_guest.sfdisk \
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
for name in loop hfsplus btrfs dm_crypt vfat; do
  modprobe "$name"
done
cd /src/tests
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
timeout 600 "$qemu" -machine "$machine" -cpu max -accel tcg -smp 2 -m 2304 \
  -no-user-config -nodefaults -no-reboot -display none -nic none -serial stdio -monitor none \
  -kernel "$kernel" -initrd "$work/initramfs.cpio" \
  -append "console=$console panic=1 quiet aurora_guest_test=1" | tee "$work/serial.log"
# QEMU also exits normally after a guest panic with -no-reboot.
if grep -q 'Kernel panic' "$work/serial.log"; then
  exit 1
fi
for check in loop-media dual-boot "interrupted ESP switch" "LUKS2 after unlock" "all scenarios"; do
  grep -q "^PASS guest: $check" "$work/serial.log" || { echo "Missing result for $check." >&2; exit 1; }
done
