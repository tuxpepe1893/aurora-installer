# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Exercise Limine's EFI chainloader inside the test_linux_limine_guest sandbox."""
import hashlib
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

sys.path.insert(0, "/src/tools/linux-installer")
import limine_menu as menu  # noqa: E402

PRIMARY = "bbc94cca-dd48-46dc-bf30-67f87625a138"
FEDORA = "5ad9a224-5518-4c77-a32c-733142d6fecb"
MISSING = "eddccf5c-adb4-4364-a06f-f719a0360cfb"
MENU = b"""timeout: 1
quiet: yes
default_entry: 2
hash_mismatch_panic: no
serial: yes

/+Omarchy
    comment: machine-id=0123456789abcdef0123456789abcdef
    //linux-aurora
        protocol: efi
        path: boot():/EFI/Linux/omarchy_linux-aurora.efi#@HASH@
        cmdline: root=UUID=fixture rw
    //Snapshots
        ///Previous root
            protocol: efi
            path: boot():/EFI/Linux/snapshot.efi

"""
# Room for FAT32 with at least 65525 clusters per ESP on a 4Kn disk.
SECTOR = 4096
START = (1 << 20) // SECTOR
SIZE = (320 << 20) // SECTOR
DISK = Path("scratch.img")


def run(*args, data=None):
    subprocess.run(args, input=data, stdout=subprocess.DEVNULL, check=True, timeout=20)


def disk():
    with DISK.open("xb") as image:
        image.truncate((2 * START + 2 * SIZE) * SECTOR)
    layout = (f"label: gpt\nstart={START},size={SIZE},type=U,uuid={PRIMARY}\n"
              f"start={START + SIZE},size={SIZE},type=U,uuid={FEDORA}\n")
    run("sfdisk", "--sector-size", str(SECTOR), "--no-reread", "--no-tell-kernel",
        DISK, data=layout.encode("ascii"))
    for offset in (START, START + SIZE):
        run("mformat", "-i", f"{DISK}@@{offset * SECTOR}", "-M", str(SECTOR), "-F", "-c", "1",
            "-H", str(offset), "-T", str(SIZE), "::")
    first, second = [f"{DISK}@@{sector * SECTOR}" for sector in (START, START + SIZE)]
    run("mmd", "-i", first, "::/EFI", "::/EFI/BOOT", "::/EFI/Linux", "::/EFI/fedora")
    run("mmd", "-i", second, "::/EFI", "::/EFI/fedora")
    Path("limine.efi").write_bytes(sys.stdin.buffer.read(1024 * 1024))
    run("mcopy", "-i", first, "limine.efi", "::/EFI/BOOT/BOOTAA64.EFI")
    # Use only local synthetic files for the menu writer's desktop input.
    system = Path.cwd()
    for name in ("boot/efi/EFI/BOOT/BOOTAA64.EFI", "usr/share/limine/BOOTAA64.EFI"):
        dest = system / name
        dest.parent.mkdir(parents=True)
        shutil.copyfile("limine.efi", dest)
    for name, value in (("etc/default/limine", 'ESP_PATH="/boot/efi"\nENABLE_UKI=yes\nFIND_BOOTLOADERS=no\n'),
                        ("var/lib/omarchy/limine.enabled", ""), ("boot/efi/m1n1/boot.bin", "fixture")):
        dest = system / name
        dest.parent.mkdir(parents=True)
        dest.write_text(value)
    # Distinct GRUB probes. The primary ESP also carries a same-path decoy.
    for route, volume, path in (("original", first, "Linux/omarchy_linux-aurora.efi"),
                                ("decoy", first, "fedora/grubaa64.efi"),
                                ("secondary", second, "fedora/grubaa64.efi")):
        Path("probe.cfg").write_text(f'echo "LIMINE-PROBE {route} $root"\nhalt\n')
        run("grub2-mkimage", "-O", "arm64-efi", "-p", "/EFI/BOOT", "-c", "probe.cfg",
            "-o", "probe.efi", "fat", "part_gpt", "normal", "echo", "halt")
        run("mcopy", "-i", volume, "probe.efi", f"::/EFI/{path}")
        if route == "original":
            dest = system / "boot/efi" / menu.UKI
            dest.parent.mkdir(parents=True)
            shutil.copyfile("probe.efi", dest)
        if route == "decoy":
            run("mcopy", "-i", volume, "probe.efi", "::/EFI/Linux/snapshot.efi")
    return first


def prepare(first, target):
    system = Path.cwd()
    esp = system / "boot/efi"
    config = esp / "limine.conf"
    pin = hashlib.blake2b((esp / menu.UKI).read_bytes()).hexdigest().encode("ascii")
    config.write_bytes(MENU.replace(b"@HASH@", pin))
    facts = {"primary": PRIMARY, "group": "86e4cee3-f064-44fe-81d4-115d11e05e13"}

    def review():
        return menu.plan(esp, system, facts, (target, "fixture"), system / "backups")

    menu.publish(review(), esp, system / "backups", review)
    run("mcopy", "-o", "-i", first, config, "::/limine.conf")


def boot(select=False, missing=False):
    args = ["qemu-system-aarch64", "-machine", "virt,gic-version=3,acpi=off",
            "-accel", "tcg,thread=single", "-cpu", "max", "-m", "512", "-no-user-config",
            "-nodefaults", "-no-reboot", "-nic", "none", "-display", "none",
            "-drive", "if=pflash,format=raw,readonly=on,file=/usr/share/edk2/aarch64/QEMU_EFI-pflash.raw",
            "-drive", "if=pflash,format=raw,file=test-vars.raw", "-monitor", "stdio",
            "-serial", "file:console.log", "-device", "qemu-xhci,id=xhci",
            "-device", "usb-kbd,bus=xhci.0", "-drive", f"file={DISK},if=none,id=ssd,format=raw,readonly=on",
            "-device", "virtio-blk-pci,drive=ssd,bootindex=1,"
                       f"logical_block_size={SECTOR},physical_block_size={SECTOR}"]
    console = Path("console.log")
    console.write_bytes(b"")
    with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL) as vm:
        try:
            deadline = time.monotonic() + 30
            revealed = selected = False
            while time.monotonic() < deadline:
                time.sleep(0.05)
                log = re.sub(rb"\x1b\[[0-?]*[ -/]*[@-~]", b"", console.read_bytes())
                if b"Press a key to return to menu" in log or vm.poll() is not None:
                    break
                if select and not revealed and b"BOOTAA64.EFI" in log:
                    # Interrupt the one-second quiet timeout with a harmless key.
                    time.sleep(0.2)
                    vm.stdin.write(b"sendkey spc\n")
                    vm.stdin.flush()
                    revealed = True
                if select and not selected and b"Aurora Fedora Remix" in log:
                    # The expanded first folder contains a UKI and a collapsed Snapshots.
                    for key in ("down", "down", "ret"):
                        time.sleep(0.2)
                        vm.stdin.write(f"sendkey {key}\n".encode("ascii"))
                        vm.stdin.flush()
                    selected = True
            else:
                raise RuntimeError(f"Limine boot timeout: {log[-480:]!r}")
        finally:
            if vm.poll() is None:
                vm.kill()
            vm.wait()
    routes = re.findall(rb"LIMINE-PROBE (\w+) (hd\d+,gpt\d+)", log)
    if select != selected or b"LIMINE-PROBE decoy" in log:
        raise RuntimeError("unexpected menu selection")
    if missing:
        if routes or b"Failed to open image" not in log or MISSING.encode("ascii") not in log:
            raise RuntimeError("stale GUID did not stop at Limine")
    elif routes != ([(b"secondary", b"hd0,gpt2")] if select else [(b"original", b"hd0,gpt1")]):
        raise RuntimeError(f"unexpected GRUB probes {routes!r}: {log[-480:]!r}")


if __name__ == "__main__":
    esp = disk()
    shutil.copyfile("/usr/share/edk2/aarch64/vars-template-pflash.raw", "test-vars.raw")
    prepare(esp, FEDORA)
    boot(select=True)
    # Keep the same emulated EFI variables after selecting the second system.
    boot()
    prepare(esp, MISSING)
    boot(select=True, missing=True)
