# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""No physical drives. Test transfer to newly created regular files and a simulated USB."""
import hashlib
import json
import os
from pathlib import Path
import re
import selectors
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools/linux-installer"))
try:
    import flash
    import live
    import media
finally:
    sys.path.pop(0)
MIB = media.MIB
SIZE = 146 * MIB
PART = "1550a222-c56f-4a82-9503-f2857faba911"
NAME = "/dev/sdx"


def rows():
    first = {"path": NAME, "type": "disk", "tran": "usb", "size": 256 * MIB,
             "ro": False, "rm": True, "log-sec": 512, "mountpoints": [None],
             "maj:min": "8:16", "label": None, "partlabel": None, "parttype": None,
             "partflags": None, "fstype": None, "model": "Synthetic"}
    return [first, dict(first, path=NAME + "1", type="part", pkname=NAME, fstype="vfat",
                        label="DEMO", **{"maj:min": "8:17"})]


def image(path):
    with path.open("xb") as f:
        f.truncate(SIZE)
    media.run("sfdisk", "--quiet", "--no-reread", "--no-tell-kernel", path,
              input=media.layout(128 * MIB, 16 * MIB, PART))
    media.run("mkfs.fat", "--offset=2048", "-F", "32", "-n", "AURORA_EFI", path, "131072")
    media.run("mkfs.ext4", "-q", "-m", "0", "-b", "4096", "-O", "^has_journal",
              "-L", "AURORA_MEDIA", "-F", "-E", f"offset={129 * MIB}", path, "4096")
    media.inspect_image(path)
    return media.file_hash(path)


class DeviceTests(unittest.TestCase):
    def test_boot_notes_match_install_scope(self):
        selection = {"board": "j313", "profile": "fedora-kde", "channel": "rc"}
        air = media.boot_notes(selection).decode("ascii")
        self.assertIn("J313 / fedora-kde / rc", air)
        self.assertIn("run aurora_usb", air)
        self.assertIn("32 GiB", air)
        self.assertIn("Enter alone cancels", air)
        self.assertNotIn("\n", air.replace("\r\n", ""))
        other = media.boot_notes(dict(selection, board="j715")).decode("ascii")
        self.assertIn("verification only", other)
        self.assertNotIn("INSTALL", other)
        self.assertNotIn("grubaa64.efi", other)

    def test_protected_targets(self):
        flash._guard(rows(), NAME, SIZE, set())
        for idx, change in ((0, {"path": "/dev/nvme0n1"}), (0, {"tran": "nvme"}), (0, {"rm": False}),
                            (0, {"type": "loop"}), (0, {"size": SIZE - 512}), (0, {"log-sec": 4096}),
                            (0, {"ro": True}), (1, {"type": "crypt"}), (1, {"pkname": "/dev/sdy"}),
                            (0, {"label": "AURORA_SEC"}), (1, {"partlabel": "aurora_sec "}),
                            (1, {"label": "AURORA_SEC"}), (1, {"fstype": "crypto_LUKS"}),
                            (1, {"parttype": media.ESP}), (1, {"partflags": "0x80"}),
                            (1, {"mountpoints": ["/boot"]}), (1, {"mountpoints": ["/mnt"]}),
                            (1, {"fstype": "swap"})):
            devices = rows()
            devices[idx].update(change)
            with self.subTest(change=change), self.assertRaises(flash.Refusal):
                flash._guard(devices, NAME, SIZE, set())
        for dev in ("8:16", "8:17"):
            with self.assertRaises(flash.Refusal):
                flash._guard(rows(), NAME, SIZE, {dev})

    def test_digest_binds_image_attachment_and_inventory(self):
        source = {"sha256": "f" * 64, "size": SIZE}
        state = {"node": NAME, "size": 256 * MIB, "rows": rows(),
                 "ident": {"dev": "8:16", "diskseq": "99"}, "boot": "first"}
        point = flash._review(source, state)
        self.assertNotIn("diskseq", point)
        for other in (dict(state, boot="second"), dict(state, ident={"dev": "8:16", "diskseq": "100"}),
                      dict(state, rows=[rows()[0]]), dict(state, size=512 * MIB)):
            self.assertNotEqual(flash._review(source, other)["plan_sha256"], point["plan_sha256"])
        self.assertNotEqual(flash._review(dict(source, sha256="e" * 64), state)["plan_sha256"],
                            point["plan_sha256"])
        with patch.object(flash, "_desktop"), patch.object(flash, "_source") as opened, \
                patch.object(flash, "_probe", return_value=state), patch("sys.stdin.isatty", return_value=True), \
                patch("sys.stdout.isatty", return_value=True), patch("os.open") as write:
            opened.return_value.__enter__.return_value = source
            with self.assertRaises(flash.Refusal):
                flash.write("dummy", NAME, source["sha256"], "0" * 64)
            with patch("builtins.input", return_value="yes"), self.assertRaises(flash.Refusal):
                flash.write("dummy", NAME, source["sha256"], point["plan_sha256"])
            write.assert_not_called()


AVAILABLE = all(shutil.which(name) for name in ("mkfs.ext4", "mkfs.fat", "sfdisk"))


@unittest.skipUnless(AVAILABLE, "requires dosfstools, e2fsprogs, util-linux")
class FileTests(unittest.TestCase):
    def test_transfer_exact_or_larger(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            src = base / "image"
            expected = image(src)
            with flash._source(src, expected) as source:
                for extra in (0, 512, 16 * MIB):
                    disk = base / f"disk-{extra}"
                    with disk.open("x+b") as out:
                        out.truncate(SIZE + extra)
                        progress = Mock()
                        actual = flash._transfer(source, out.fileno(), SIZE + extra, lambda: None,
                                                 lambda: None, progress)
                        total = SIZE + min(extra, flash.BACKUP)
                        events = [call.args for call in progress.call_args_list]
                        completions = [step for step, done, length in events if done == length]
                        self.assertEqual(completions, ["Writing", "Reading back"])
                        self.assertEqual(events[-1], ("Reading back", total, total))
                        self.assertTrue(all(0 < done <= length == total for _, done, length in events))
                        self.assertEqual(len(actual), 64)
                        if not extra:
                            self.assertEqual(actual, expected)
                            self.assertEqual(media.file_hash(disk), expected)
                        if extra >= flash.BACKUP:
                            out.seek(SIZE - flash.BACKUP)
                            self.assertEqual(out.read(flash.BACKUP), bytes(flash.BACKUP))
                            out.seek(-512, os.SEEK_END)
                            self.assertEqual(out.read(8), b"EFI PART")
                    media.run("sfdisk", "--verify", disk)
                    table = json.loads(media.run("sfdisk", "--json", disk))["partitiontable"]
                    self.assertEqual(table["partitions"][1]["uuid"].lower(), PART)
                    self.assertEqual(table["lastlba"], (SIZE + extra) // 512 - 34)
                    disk.unlink()

    def test_corruption_and_replacement_stop(self):
        with tempfile.TemporaryDirectory() as folder:
            src = Path(folder) / "image"
            expected = image(src)
            with self.assertRaises(flash.Refusal), flash._source(src, "0" * 64):
                self.fail()
            with flash._source(src, expected) as source, tempfile.TemporaryFile(dir=folder) as out:
                out.truncate(SIZE)
                fd = out.fileno()
                with self.assertRaisesRegex(flash.Refusal, "readback"):
                    flash._transfer(source, fd, SIZE, lambda: None, lambda: os.pwrite(fd, b"bad", 7 * MIB))
                check = Mock(side_effect=flash.Refusal("changed attachment"))
                with self.assertRaisesRegex(flash.Refusal, "attachment"), patch("os.pwrite") as write:
                    flash._transfer(source, fd, SIZE, check, lambda: None)
                write.assert_not_called()
                with src.open("r+b") as edited:
                    edited.write(b"changed")
                with self.assertRaisesRegex(flash.Refusal, "source changed"), patch("os.pwrite") as write:
                    flash._transfer(source, fd, SIZE, lambda: None, lambda: None)
                write.assert_not_called()
            with src.open("r+b") as edited:
                edited.seek(-512, os.SEEK_END)
                edited.write(bytes(512))
            with self.assertRaises(flash.Refusal), flash._source(src, media.file_hash(src)):
                self.fail()


GUEST = r'''#!/usr/bin/python3 -I
import os, sys, subprocess, time, traceback
from pathlib import Path
if os.getpid() != 1 or not __debug__:
    raise SystemExit("guest only")
os.environ.update(PATH="/usr/bin:/usr/sbin", LC_ALL="C", CRYPTOGRAPHY_OPENSSL_NO_LEGACY="1")
def run(*args):
    subprocess.run(args, check=True, stdin=subprocess.DEVNULL)
def main():
    for fs, path in (("devtmpfs", "/dev"), ("proc", "/proc"), ("sysfs", "/sys"), ("tmpfs", "/run")):
        run("mount", "-t", fs, fs, path)
    assert "aurora_flash_guest=1" in Path("/proc/cmdline").read_text().split()
    for mod in ("sd_mod", "usb_storage"):
        run("modprobe", mod)
    for _ in range(60):
        if Path("/dev/sda").exists():
            break
        time.sleep(.1)
    names = {p.name for p in Path("/sys/block").iterdir() if not p.name.startswith(("ram", "loop"))}
    assert names == {"sda"}, names
    assert any(p.read_text().strip()=="AURORAFLASH" for p in Path("/sys/bus/usb/devices").glob("*/serial"))
    assert not any(p.name != "lo" for p in Path("/sys/class/net").iterdir())
    assert int(Path("/sys/block/sda/size").read_text()) == 160 * 2048
    assert Path("/sys/block/sda/device/vendor").read_text().strip() == "QEMU"
    sys.path.insert(0, "/src/tools/linux-installer")
    import flash
    expected = Path("/expected").read_text()
    review = flash.plan("/fixture.img", "/dev/sda", expected)
    print("READY synthetic USB " + review["plan_sha256"][:16], flush=True)
    outcome = flash.write("/fixture.img", "/dev/sda", expected, review["plan_sha256"])
    assert outcome["verified"] and len(outcome["written_sha256"]) == 64
    assert Path("/dev/sda2").exists()
    print("PASS synthetic USB write", flush=True)
try:
    main()
except BaseException:
    traceback.print_exc()
    print("FAIL USB fixture", flush=True)
time.sleep(120)
'''


def emulate(work):
    args = ["qemu-system-aarch64", "-machine", "virt,gic-version=3", "-cpu", "max",
            "-accel", "tcg", "-smp", "2", "-m", "1024", "-no-user-config", "-nodefaults",
            "-no-reboot", "-display", "none", "-nic", "none", "-serial", "stdio", "-monitor", "none",
            "-kernel", f"/usr/lib/modules/{os.uname().release}/vmlinuz", "-initrd", "test.zst",
            "-append", "rdinit=/init console=ttyAMA0,115200 quiet loglevel=3 aurora_flash_guest=1",
            "-drive", "file=usb.img,format=raw,if=none,id=synthetic", "-device", "qemu-xhci,id=mock",
            "-device", "usb-storage,bus=mock.0,drive=synthetic,removable=on,serial=AURORAFLASH",
            "-device", "virtio-rng-pci"]
    log, sent = b"", False
    end = time.monotonic() + 120
    with subprocess.Popen(args, cwd=work, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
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
                ready = re.search(rb"READY synthetic USB ([0-9a-f]{16})", log)
                if ready and not sent and b"Type ERASE /dev/sda " + ready[1] + b" to continue" in log:
                    proc.stdin.write(b"ERASE /dev/sda " + ready[1] + b"\n")
                    proc.stdin.flush()
                    sent = True
                if any(x in log for x in (b"PASS synthetic USB write", b"FAIL USB fixture", b"Kernel panic")):
                    break
        finally:
            proc.terminate()
            try:
                proc.wait(5)
            except subprocess.TimeoutExpired:
                proc.kill()
    return log.decode(errors="replace")


@unittest.skipUnless(os.environ.get("AURORA_FLASH_QEMU") == "1", "opt-in simulated USB")
class FlashGuestTests(unittest.TestCase):
    def test_emulated_usb(self):
        self.assertNotEqual(os.geteuid(), 0)
        self.assertFalse(Path("/sys/block").exists() or Path("/dev/kvm").exists())
        self.assertEqual(subprocess.check_output(["stat", "-fc", "%T", "/tmp"]).strip(), b"tmpfs")
        with tempfile.TemporaryDirectory(dir="/tmp") as folder:
            work = Path(folder)
            ram = work / "ram"
            live._base(ram, os.uname().release)
            for name in ("tools/linux-installer/flash.py", "tools/linux-installer/media.py",
                         "tools/linux-installer/catalog.py", "tools/restore/installer_media.py",
                         "tools/restore/apple_remote.py", "tools/whole-disk/aurora_whole_disk.py",
                         "asahi_firmware/apfs_ro.py"):
                live._copy(ROOT / name, ram / "src" / name)
            (ram / "init").write_text(GUEST)
            (ram / "init").chmod(0o755)
            (ram / "expected").write_text(image(ram / "fixture.img"))
            target = work / "usb.img"
            with target.open("xb") as f:
                f.truncate(160 * MIB)
            live._archive(ram, work / "test.zst")
            self.assertIn("PASS synthetic USB write", emulate(work))
            media.run("sfdisk", "--verify", target)
            with target.open("rb") as f:
                _, table = flash._table(f.fileno(), 160 * MIB)
                self.assertEqual(flash.wd.entry_info(table["entries"][1])["uuid"].lower(), PART)


if __name__ == "__main__":
    unittest.main()
