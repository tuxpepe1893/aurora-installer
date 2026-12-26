#!/bin/bash
# SPDX-License-Identifier: MIT
# Opt-in x86_64 Linux/KVM test. No root, network or host disks in the guest.
set -euo pipefail
umask 077
export LC_ALL=C
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
kernel=/usr/lib/modules/$(uname -r)/vmlinuz
[[ -r $kernel && -w /dev/kvm && $(uname -m) == x86_64 ]]
work=$(mktemp -d "${TMPDIR:-/tmp}/esp-job.XXXXXXXX")
trap 'rm -r -- "$work"' EXIT
cd "$work"
mkdir -p root/{dev,proc,mnt,sys,usr/bin,usr/lib}
make -s -C "$repo/tools/upgrade" install PREFIX=/usr DESTDIR="$work/root"
cp "$repo/tests/esp_job_guest.py" root/guest.py

# Use the installed kernel and matching modules on a merged-/usr host.
ln -s usr/bin root/bin
ln -s usr/lib root/lib
ln -s usr/lib root/lib64
cp -L /lib64/ld-linux-x86-64.so.2 root/usr/lib/
cp -L /usr/bin/{bash,mount,umount,insmod,python3} root/usr/bin/
stdlib=$(/usr/bin/python3 -I -c 'import sysconfig; print(sysconfig.get_path("stdlib"))')
tar -C /usr/lib --exclude=site-packages --exclude=__pycache__ -cf - "${stdlib#/usr/lib/}" |
  tar -C root/usr/lib -xf -
for file in root/usr/bin/{bash,mount,umount,insmod,python3} root/usr/lib/python*/lib-dynload/*.so; do
  ldd "$file"
done | awk '/=> \// {print $3}' | sort -u | while read -r lib; do
  cp -L "$lib" root/usr/lib/
done
for name in fat vfat nls_iso8859-1; do
  module=$(modinfo -n "$name")
  case "$module" in
    *.ko.zst) zstd -dc "$module" >"root/$name.ko" ;;
    *.ko) cp "$module" "root/$name.ko" ;;
    '(builtin)') ;;
    *) echo "Unsupported module $module" >&2; exit 1 ;;
  esac
done

cat >root/init <<'GUEST'
#!/bin/bash
set -eu
[[ $$ == 1 ]]
export PATH=/usr/bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
exec </dev/null >/dev/console 2>&1
for name in fat vfat nls_iso8859-1; do
  if [[ -f /$name.ko ]]; then insmod "/$name.ko"; fi
done
mode=${1:?}
opts=rw
if [[ $mode == cold ]]; then opts=ro; fi
mount -t vfat -o "$opts" /dev/vda /mnt
trap 'echo b >/proc/sysrq-trigger' EXIT
python3 -IBu /guest.py "$mode"
if [[ $mode == seed || $mode == cold ]]; then umount /mnt; fi
echo "DONE $mode"
python3 -IBc 'import termios; termios.tcdrain(1)'
# The EXIT trap resets only this guest. Writes deliberately skip unmount.
GUEST
chmod 755 root/init
(cd root && find . -print0 | cpio --quiet --owner=0:0 -0 -o -H newc >../guest.cpio)

boot_guest() {
  local mode=$1 image=$2 log=$3 ro=off
  if [[ $mode == cold ]]; then ro=on; fi
  timeout -k 5 30 qemu-system-x86_64 -nodefaults -machine q35,accel=kvm -cpu host \
    -m 512 -smp 2 -nographic -serial stdio -no-reboot -nic none \
    -kernel "$kernel" -initrd guest.cpio \
    -append "console=ttyS0 quiet panic=-1 rdinit=/init -- $mode" \
    -drive "file=$image,if=virtio,format=raw,readonly=$ro" </dev/null >"$log" 2>&1 ||
    { cat "$log"; exit 1; }
  grep -q "DONE $mode" "$log" || { cat "$log"; exit 1; }
  grep -o 'INVENTORY .*' "$log" >"$log.files"
}

# fsck.fat -n reports a dirty bit after an unclean reset. Reject allocation
# and free-space errors even if the bytes still match the expected job.
# A replacement cut before the old job is let go leaves that one cluster
# unused, and the free count off by the same one. Allow exactly that.
check_fat() {
  local rc=0 free really unused='^$'
  fsck.fat -n trial.img >fsck.log 2>&1 || rc=$?
  if [[ $1 == replace-first || $1 == replace-second ]] &&
    read -r free really < <(sed -n 's/^Free cluster summary wrong (\([0-9]*\) vs\. really \([0-9]*\))$/\1 \2/p' fsck.log) &&
    (( really == free + 1 )); then
    unused='^(Reclaimed 1 unused cluster |Free cluster summary wrong | +Auto-correcting\.$)'
  fi
  if (( rc == 0 )); then return 0; fi
  if (( rc != 1 )) || ! grep -q '^Dirty bit is set' fsck.log ||
    grep -Ev "$unused" fsck.log | grep -Ev '^(fsck\.fat |There are differences between boot sector and its backup\.|This is mostly harmless\.| +65:01/00$| +Not automatically fixing this\.|Dirty bit is set| +Automatically removing dirty bit\.|Leaving filesystem unchanged\.|trial\.img: |$)'; then
    cat fsck.log
    return 1
  fi
}

sectors=(1)
styles=(replace create)
cuts=(return)
if [[ $# == 1 && $1 == --matrix ]]; then
  sectors+=(2)
  styles+=(reserved)
  cuts=(file rename first second return)
elif (( $# )); then
  echo "usage: $0 [--matrix]" >&2
  exit 2
fi

failures=0
for size in "${sectors[@]}"; do
  truncate -s 0 seed.img
  truncate -s 128M seed.img
  mkfs.fat -F 32 -s "$size" seed.img
  boot_guest seed seed.img seed.log
  fsck.fat -n seed.img
  for trial in 1 2 3; do
    for style in "${styles[@]}"; do
      for cut in "${cuts[@]}"; do
        mode=$style-$cut
        cp --sparse=always seed.img trial.img
        boot_guest "$mode" trial.img write.log
        boot_guest cold trial.img cold.log
        if [[ $cut == file || $cut == rename ]]; then
          # The job is still pending. Check the control in the cold guest,
          # record the state and allow temporary files and orphan clusters.
          echo "OBSERVE $mode $trial sectors=$size"
          cat cold.log.files
          fsck.fat -n trial.img || [[ $? == 1 ]]
        elif check_fat "$mode" && diff -u write.log.files cold.log.files; then
          echo "PASS $mode $trial sectors=$size"
        else
          echo "FAIL $mode $trial sectors=$size"
          failures=$((failures + 1))
        fi
      done
    done
  done
done
(( failures == 0 ))
