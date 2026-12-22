# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Opt-in ARM64 Limine test with a generated GPT and no physical disks.

Set AURORA_LIMINE_EFI to the absolute path of BOOTAA64.EFI from the signed
Limine v12.11.3 binary archive. Run unprivileged on Linux with bubblewrap,
sfdisk, mtools, grub2-mkimage (arm64-efi), QEMU and edk2-aarch64.
The guest has no network, no storage passthrough and no host EFI variables.
"""
import hashlib
import os
from pathlib import Path
import stat
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
# https://github.com/Limine-Bootloader/Limine/releases/tag/v12.11.3
# limine-binary.tar.xz signed by 05D29860D0A0668AAEFB9D691F3C021BECA23821.
LIMINE_SHA256 = "daede28eb2d98b51855679860c75f87bcfce7b40374381900c0c30584619d591"


def public_efi(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or path.resolve(strict=True) != path:
        raise ValueError("expected an absolute regular file without symlinks")
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as src:
        if not os.path.samestat(info, os.fstat(fd)):
            raise ValueError("Limine input changed")
        image = src.read(1024 * 1024)
    if hashlib.sha256(image).hexdigest() != LIMINE_SHA256:
        raise ValueError("expected the official ARM64 Limine v12.11.3")
    return image


@unittest.skipUnless(os.environ.get("AURORA_LIMINE_EFI"), "opt-in ARM64 Limine test")
class LimineGuestTests(unittest.TestCase):
    def test_nested_menu(self):
        self.assertNotEqual(os.geteuid(), 0, "run unprivileged")
        image = public_efi(Path(os.environ["AURORA_LIMINE_EFI"]))
        command = ["/usr/bin/bwrap", "--die-with-parent", "--unshare-all", "--new-session",
                   "--cap-drop", "ALL", "--ro-bind", "/usr", "/usr", "--tmpfs", "/usr/lib/sysimage",
                   "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/sys", "--tmpfs", "/etc",
                   "--tmpfs", "/run", "--tmpfs", "/var", "--size", str(1 << 30), "--tmpfs", "/tmp",
                   "--clearenv", "--setenv", "PATH", "/usr/bin:/usr/sbin:/bin:/sbin",
                   "--setenv", "HOME", "/tmp", "--setenv", "LC_ALL", "C.UTF-8",
                   "--setenv", "TMPDIR", "/tmp"]
        for directory in ("bin", "sbin", "lib", "lib64"):
            command.extend(["--symlink", "usr/" + directory, "/" + directory])
        command.extend(["--ro-bind", ROOT / "tools/linux-installer", "/src/tools/linux-installer",
                        "--ro-bind", ROOT / "tools/whole-disk/aurora_whole_disk.py",
                        "/src/tools/whole-disk/aurora_whole_disk.py",
                        "--ro-bind", ROOT / "asahi_firmware/apfs_ro.py", "/src/asahi_firmware/apfs_ro.py",
                        "--ro-bind", ROOT / "tests/linux_installer_guest/limine.py", "/src/limine.py",
                        "--chdir", "/tmp", "/usr/bin/python3", "-IB", "/src/limine.py"])
        subprocess.run(command, input=image, timeout=180, check=True)


if __name__ == "__main__":
    unittest.main()
