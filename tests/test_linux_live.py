# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Offline UKI tests. AURORA_LIVE_QEMU=1 adds ARM64 EFI tests in an isolated tmpfs."""
import hashlib
import os
from pathlib import Path
import selectors
import shutil
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools/linux-installer"))
try:
    import catalog
    import live
    import live_init
finally:
    sys.path.pop(0)

PART = "1550a222-c56f-4a82-9503-f2857faba911"
PAYLOAD = b"synthetic manifest\n"
DIGEST = hashlib.sha256(PAYLOAD).hexdigest()


def fixture(folder):
    for name in (*live.SOURCES, live.TRUST):
        file = folder / name
        file.parent.mkdir(parents=True, exist_ok=True)
        if name == live.TRUST or name.parent != Path("tools/linux-installer"):
            shutil.copyfile(ROOT / name, file)
        else:
            file.write_text("marker = 'embedded'\n")
    return folder / "tools/linux-installer"


class LiveTests(unittest.TestCase):
    def test_only_aurora_kernel_releases(self):
        for release in ("7.4.0-aurora27", "7.5.0-rc1-aurora1", "7.3.0-10.fc45.aurora.aarch64"):
            self.assertEqual(live._release(release), release)
        for release in ("7.4.0-aurora", "7.4.0-aurora27.x86_64", "../7.4.0-aurora1",
                        "7.4.0-aurora27\n", "7.4.0-j715trial.fc45.aurora.sprr.aarch64", None):
            with self.subTest(release=release), self.assertRaises(ValueError):
                live._release(release)

    def test_extracted_modules_stay_in_the_release_tree(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder).resolve()
            source = base / "7.4.0-aurora27"
            (source / "kernel").mkdir(parents=True)
            for name in ("modules.order", "modules.builtin", "modules.builtin.modinfo"):
                (source / name).write_text("")
            driver = "kernel/xhci-pci.ko"
            dependency = "kernel/xhci-hcd.ko"
            (source / driver).write_bytes(b"driver")
            (source / dependency).write_bytes(b"dependency")
            (source / "modules.dep").write_text(f"{driver}: {dependency}\n{dependency}:\n")
            output = base / "ram"
            with patch.object(live, "DRIVERS", ["xhci_pci"]), patch.object(live, "DISPLAY", ()), \
                    patch.object(live, "_run") as depmod:
                self.assertEqual(live._modules(output, source.name, source), ["xhci_pci"])
                dest = output / "usr/lib/modules" / source.name
                self.assertEqual((dest / driver).read_bytes(), b"driver")
                self.assertEqual((dest / dependency).read_bytes(), b"dependency")
                (source / "kernel").rename(base / "outside")
                (source / "kernel").symlink_to(base / "outside")
                with self.assertRaisesRegex(ValueError, "module dependency"):
                    live._modules(output, source.name, source)
                depmod.assert_called_once()

    @patch.object(os, "geteuid", return_value=1000)
    def test_export_uses_the_extracted_arm64_kernel_and_modules_together(self, _uid):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            modules = base / "7.4.0-aurora27"
            modules.mkdir()
            image = modules / "vmlinuz"
            header = b"MZ" + bytes(54) + b"ARMd\x40\0\0\0PE\0\0"
            banner = b"Linux version 7.4.0-aurora27 (fixture)"
            image.write_bytes(header + b"\x64\xaa" + banner)
            stub = base / "stub"
            stub.write_bytes(b"fixture stub")
            output = base / "runtime.zip"

            def archive(root, dest):
                dest.write_bytes(b"test modules")

            with patch.object(os, "uname", return_value=SimpleNamespace(machine="aarch64")), \
                    patch.object(live, "STUB", stub), patch.object(live, "_archive", archive), \
                    patch.object(live, "_base", return_value=["vfat"]) as build:
                digest = live.export_runtime(output, kernel_dir=modules)
                self.assertEqual(build.call_args.args[1:], (modules.name, modules.resolve()))
                self.assertEqual(live._import_runtime(None, output, digest), (modules.name, ["vfat"]))
                with zipfile.ZipFile(output) as runtime:
                    self.assertEqual(runtime.read("vmlinuz"), image.read_bytes())
                with self.assertRaises(ValueError):
                    live.export_runtime(output, "7.4.0-aurora28", modules)
                with self.assertRaises(ValueError):
                    catalog.check_kernel_image(image, "7.4.0-aurora28")
                image.write_bytes(header + b"\x64\x86" + banner)
                with self.assertRaises(ValueError):
                    live.export_runtime(output, kernel_dir=modules)
                build.assert_called_once()

    def test_bindings(self):
        self.assertEqual(live._bindings(PART.upper(), DIGEST),
                         {"partuuid": PART, "manifest_sha256": DIGEST})
        for invalid in ("", PART + "\n", PART.replace("-", ""), "0" * 32,
                        "00000000-0000-0000-0000-000000000000"):
            with self.assertRaises(ValueError):
                live._bindings(invalid, DIGEST)
        for digest in (DIGEST.upper(), DIGEST + "\n", DIGEST[:63], "z" * 64):
            with self.assertRaises(ValueError):
                live._bindings(PART, digest)

    def test_live_overlay_includes_current_recovery_and_security_checks(self):
        with tempfile.TemporaryDirectory() as folder:
            live._embed(Path(folder), ROOT)
            for name in ("security.py", "recovery.py", "check-recovery.sh"):
                relative = Path("tools/linux-installer") / name
                embedded = Path(folder) / "opt/aurora" / relative
                self.assertEqual(embedded.read_bytes(), (ROOT / relative).read_bytes())

    def test_allowlisted_inputs(self):
        with tempfile.TemporaryDirectory() as folder:
            src, dst = Path(folder) / "src", Path(folder) / "ram"
            tools = fixture(src)
            (tools / "private.log").write_text("unrelated")
            (tools / "space.py").write_text("desktop_only = True")
            live._embed(dst, src)
            embedded = dst / "opt/aurora"
            expected = {Path("tools/linux-installer") / x for x in (
                "aurora_linux.py", "catalog.py", "media.py", "linux_target.py",
                "secondary.sh", "secondary.py", "security.py", "recovery.py", "check-recovery.sh")}
            expected.update({Path("asahi_firmware/apfs_ro.py"),
                             Path("tools/whole-disk/aurora_whole_disk.py"),
                             Path("macOS/Release/trust-root.ed25519.pub")})
            self.assertEqual({x.relative_to(embedded) for x in embedded.rglob("*") if x.is_file()},
                             expected)
            self.assertEqual((embedded / live.TRUST).read_bytes(), (ROOT / live.TRUST).read_bytes())
            (src / live.TRUST).write_bytes(b"short")
            with self.assertRaises(ValueError):
                live._embed(dst, src)
            shutil.copyfile(ROOT / live.TRUST, src / live.TRUST)
            (tools / "catalog.py").unlink()
            (tools / "catalog.py").symlink_to("private.log")
            with self.assertRaises(ValueError):
                live._embed(dst, src)

    def test_require_unique_source(self):
        with patch.object(live_init, "candidates", return_value=["a", "b"]):
            with self.assertRaisesRegex(RuntimeError, "Multiple"):
                live_init.source(PART)
        with patch.object(live_init, "candidates", return_value=[]), patch("time.sleep"):
            with self.assertRaisesRegex(RuntimeError, "not found"):
                live_init.source(PART)
        with patch.object(live_init, "candidates", side_effect=[[], ["single"]]), patch("time.sleep"):
            self.assertEqual(live_init.source(PART), "single")

    def test_init_is_not_a_host_command(self):
        with patch("os.getpid", return_value=2), patch("subprocess.run") as execute:
            for step in (live_init.main, live_init.finish):
                with self.assertRaises(SystemExit):
                    step()
            execute.assert_not_called()


GUEST = r'''
import ctypes, hashlib, json, os, shutil, subprocess, sys
from pathlib import Path
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

assert sys.flags.isolated and sys.dont_write_bytecode
assert b"PK".decode("cp437") == "PK"
assert not Path("/sys/module/apple_sep").exists()
assert Path('/sys/firmware/efi').is_dir()
assert sys.argv[1:5] == ['live', '--source', '/run/aurora-media', '--manifest-sha256']
source = Path(sys.argv[3])
assert hashlib.sha256((source / 'manifest.json').read_bytes()).hexdigest() == sys.argv[5]
flags = os.statvfs(source).f_flag
for flag in (os.ST_RDONLY, os.ST_NODEV, os.ST_NOSUID, os.ST_NOEXEC):
    assert flags & flag
sys.path.insert(0, str(Path(__file__).resolve().parent))
import catalog, linux_target, media, secondary
assert all(m.marker == "embedded" for m in (catalog, linux_target, media, secondary))
sys.path.insert(0, "/opt/aurora/tools/whole-disk")
import aurora_whole_disk, apfs_ro
ctypes.CDLL("liblzfse.so.1")
Ed25519PublicKey.from_public_bytes(Path('/opt/aurora/macOS/Release/trust-root.ed25519.pub').read_bytes())
for name in """grub2-script-check cpio debugfs btrfs cryptsetup blkid lsblk blockdev mkfs.ext4
               mkfs.btrfs mkfs.vfat udevadm wipefs partx tune2fs sha256sum mcopy sfdisk""".split():
    result = subprocess.run([name, "--version"], capture_output=True)
    assert result.returncode != 127 and b'cannot open shared' not in result.stderr, name
lsblk = ['lsblk', '--properties-by', 'blkid', '--json', '-o', 'NAME,PARTUUID,FSTYPE']
data = json.loads(subprocess.check_output(lsblk))['blockdevices'][0]['children'][1]
assert data['partuuid'] == json.loads(Path('/etc/aurora-live.json').read_bytes())['partuuid']
assert data['fstype'] == 'ext4'
print("PASS embedded EFI installer checks", flush=True)
'''


def boot(folder, duplicates=False):
    fw = Path("/usr/share/edk2/aarch64")
    variables = folder / "variables"
    shutil.copyfile(fw / "QEMU_VARS.fd", variables)
    with variables.open("r+b") as f:
        f.truncate(64 << 20)
    args = ["qemu-system-aarch64", "-machine", "virt,gic-version=3,acpi=off", "-cpu", "max",
            "-accel", "tcg", "-smp", "1", "-m", "1024", "-no-user-config", "-nodefaults",
            "-no-reboot", "-display", "none", "-nic", "none", "-serial", "stdio", "-monitor", "none",
            "-drive", f"if=pflash,format=raw,readonly=on,file={fw}/QEMU_EFI-silent-pflash.raw",
            "-drive", "if=pflash,format=raw,file=variables", "-device", "virtio-rng-pci"]
    for i in range(1, 3 if duplicates else 2):
        args += ["-drive", f"file=fixture.img,format=raw,if=none,id=d{i},readonly=on",
                 "-device", f"virtio-blk-pci,drive=d{i},serial=FIXTURE{i},bootindex={i}"]
    end = time.monotonic() + 120
    log = b""
    with subprocess.Popen(args, cwd=folder, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as proc, selectors.DefaultSelector() as selector:
        selector.register(proc.stdout, selectors.EVENT_READ)
        try:
            while time.monotonic() < end and proc.poll() is None:
                if not selector.select(1):
                    continue
                chunk = os.read(proc.stdout.fileno(), 4096)
                if not chunk:
                    break
                log = (log + chunk)[-8192:]
                if b"Type poweroff or reboot" in log or b"Kernel panic" in log:
                    break
        finally:
            proc.terminate()
            try:
                proc.wait(5)
            except subprocess.TimeoutExpired:
                proc.kill()
    return log.decode(errors="replace")


@unittest.skipUnless(os.environ.get("AURORA_LIVE_QEMU") == "1", "opt-in ARM64 EFI guest")
class LiveGuestTests(unittest.TestCase):
    def test_efi(self):
        # Run unprivileged in a private mount/network namespace with /usr read-only,
        # private /dev, empty /sys and tmpfs /tmp. No host disk, KVM or firmware.
        self.assertNotEqual(os.geteuid(), 0)
        self.assertFalse(Path("/dev/kvm").exists() or Path("/sys/block").exists())
        self.assertEqual(subprocess.check_output(["stat", "-fc", "%T", "/tmp"]).strip(), b"tmpfs")
        with tempfile.TemporaryDirectory(dir="/tmp") as folder:
            base = Path(folder)
            root, source = base / "src", base / "media"
            source.mkdir()
            (source / "manifest.json").write_bytes(PAYLOAD)
            (fixture(root) / "aurora_linux.py").write_text(GUEST)
            uki = base / "BOOTAA64.EFI"
            runtime = os.environ.get("AURORA_LIVE_RUNTIME")
            result = live.build_uki(uki, PART, source_root=root, manifest_sha256=DIGEST,
                                    runtime=Path(runtime) if runtime else None,
                                    runtime_sha256=os.environ.get("AURORA_LIVE_RUNTIME_SHA256"))
            self.assertEqual(result["sha256"], hashlib.sha256(uki.read_bytes()).hexdigest())
            disk = base / "fixture.img"
            with disk.open("xb") as out:
                out.truncate(224 << 20)
            table = ("label: gpt\nstart=2048,size=327680,type=U\n"
                     f"start=329728,size=114688,type=L,uuid={PART}\n")
            subprocess.run(["sfdisk", "--quiet", "--no-reread", "--no-tell-kernel", disk],
                           input=table.encode(), check=True)
            live._run("mkfs.fat", "--offset=2048", "-F", "32", disk, "163840")
            esp = str(disk) + "@@1048576"
            live._run("mmd", "-i", esp, "::/EFI", "::/EFI/BOOT")
            live._run("mcopy", "-i", esp, uki, "::/EFI/BOOT/BOOTAA64.EFI")
            live._run("mkfs.ext4", "-q", "-O", "^has_journal", "-b", "4096", "-d", source,
                      "-F", "-E", "offset=168820736", disk, "14336")
            log = boot(base)
            self.assertIn("PASS embedded EFI installer checks", log)
            self.assertIn("Type poweroff or reboot", log)
            self.assertNotIn("STOP:", log)
            log = boot(base, duplicates=True)
            self.assertIn("STOP: Multiple copies of the installer data partition", log)
            self.assertNotIn("Starting the embedded verifier", log)


if __name__ == "__main__":
    unittest.main()
