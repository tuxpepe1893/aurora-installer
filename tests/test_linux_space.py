# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Desktop gap tests. Only opt-in guests use disposable block devices."""
from contextlib import redirect_stdout
import copy
import io
import os
from pathlib import Path
import selectors
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch
import uuid

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools/linux-installer"))
try:
    import live
    import space
finally:
    sys.path.pop(0)

wd, target = space.wd, space.target
GIB, MIB = space.GIB, space.MIB
FRONT, TAIL = 101064310784, 138871308288
# The real layout is sector aligned, not MiB aligned. The test identifiers are synthetic.
ALIGNED = (TAIL - 483328) // 65536 * 65536
AFTER = ALIGNED - 48 * GIB


def uid(n):
    return f"dec01222-abcd-4fff-beef-{n:012x}"


def fixture(*, dual=True, luks=False, gap=0, tail=TAIL):
    sector = 4096
    sizes = [500 * MIB, FRONT, 2499805184, 500 * MIB, 2 * GIB, tail, 5368664064]
    types = [wd.ISC, wd.LINUX if dual else wd.APFS, wd.APFS, wd.EFI,
             wd.LINUX, wd.LINUX, wd.RECOVERY]
    at = 6 * sector
    add = []
    for n, (kind, length) in enumerate(zip(types, sizes), 1):
        at += gap if n == 7 else 0
        add.append(("add", at, length, kind, f"fixture{n}", uid(n)))
        at += length
    last = at // sector + 4
    entries = wd.gpt_apply([bytes(wd.ENTRY)] * 128, sector, add, 6, last - 5)
    array = b"".join(entries)
    table = {"ss": 4096, "entries": entries}
    for k, lb, other, pos in (("primary", 1, last, 2), ("backup", last, 1, last - 4)):
        raw = bytearray(sector)
        struct.pack_into("<8sIIIIQQQQ16sQIII", raw, 0, b"EFI PART", 65536, 92, 0, 0, lb,
                         other, 6, last - 5, uuid.UUID(uid(90)).bytes_le, pos, 128, 128, wd._crc(array))
        struct.pack_into("<I", raw, 16, wd._crc(raw[:92]))
        table[k] = dict(wd.gpt_header(raw), array=array)
    facts = {"board": "j313", "chip": "t8103", "policy": "off", "trial": False,
             "primary": uid(4), "uboot": "fixture"}
    offset = 16 * MIB if luks else 0
    members = [{"number": 6, "devid": "1", "offset": offset, "luks": uid(41) if luks else None}]
    if dual:
        members.insert(0, {"number": 2, "devid": "2", "offset": 0, "luks": None})
    identity = {"firmware": facts, "fsid": uid(42), "group": uid(43), "boot": uid(44),
                "members": members}
    evidence = {"identity": identity, "sizes": [FRONT, tail] if dual else [tail - offset],
                "allocated": 60 * GIB, "available": 72 * GIB, "minimum": 56 * GIB}
    return table, evidence


class SpaceTests(unittest.TestCase):
    def test_constrained_primary(self):
        table, seen = fixture()
        seen["available"] = 121 * GIB // 10
        for gib, deficit in ((32, 29.9), (48, 45.9)):
            rows = target.partitions(table["entries"], table["primary"])
            self.assertEqual(table["backup"]["my"] * 4096 + 4096, 251000193024)
            self.assertEqual([r["start"] // 512 for r in rows], [48, 1024048, 198415280, 203297712,
                                                                204321712, 208516016, 479749040])
            review = space.plan(table, seen, gib * 1024)
            self.assertEqual(review["state"], "blocked")
            self.assertAlmostEqual(-review["headroom"] / GIB, deficit, places=2)
            out = io.StringIO()
            with redirect_stdout(out):
                space.report(review)
            self.assertNotIn(uid(4), out.getvalue())
            self.assertNotIn(review["digest"], out.getvalue())
            with patch.object(wd, "run") as run, self.assertRaises(space.Refusal):
                space._shrink(Mock(), table, review, Mock(), "/")
            run.assert_not_called()

    def test_file_space_is_distinct_from_allocated_chunks(self):
        table, seen = fixture()
        seen.update(available=12 * GIB, minimum=TAIL, allocated=TAIL - MIB)
        review = space.plan(table, seen, 32 * 1024)
        self.assertEqual(review["state"], "blocked")
        self.assertAlmostEqual(-review["margins"]["available"] / GIB, 30.0, places=2)
        self.assertAlmostEqual(-review["margins"]["minimum"] / GIB, 42.0, places=2)
        self.assertEqual(review["margins"]["allocated"] - review["margins"]["minimum"], MIB)
        out = io.StringIO()
        with redirect_stdout(out):
            space.report(review)
        self.assertIn("filesystem 30.00 GiB", out.getvalue())
        self.assertIn("minimum size 42.00 GiB", out.getvalue())
        self.assertIn("Do not add", out.getvalue())
        seen.update(available=64 * GIB)
        self.assertEqual(space.plan(table, seen, 32 * 1024)["state"], "blocked")

    def test_only_last_member_with_enough_headroom(self):
        for dual, luks in ((True, False), (False, True), (False, False)):
            table, seen = fixture(dual=dual, luks=luks, gap=123 * MIB + 4096)
            review = space.plan(table, seen)
            self.assertEqual(review["state"], "shrink")
            p = review["intent"]
            entries = space._entries(table, p)
            self.assertEqual(entries[:5] + entries[6:], table["entries"][:5] + table["entries"][6:])
            self.assertEqual(entries[5][:40] + entries[5][48:],
                             table["entries"][5][:40] + table["entries"][5][48:])
            self.assertEqual(p["devid"], "1")
            self.assertEqual(p["fs_size"], AFTER + 123 * MIB - (16 * MIB if luks else 0))
            self.assertEqual(p["end"] % MIB, 0)
            self.assertEqual(space.plan(dict(table, entries=entries),
                                        dict(seen, sizes=[*seen["sizes"][:-1], p["fs_size"]]))["state"],
                             "enough")

    def test_external_checkpoint(self):
        import json

        table, seen = fixture()
        review = space.plan(table, seen)
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            source = "/dev/sdx1"
            src = Mock(st_mode=0o60600, st_rdev=directory.stat().st_dev)
            orig = os.stat
            def stat(path, *args, **kwargs):
                return src if path == source else orig(path, *args, **kwargs)
            with patch.object(wd, "run", side_effect=[source, "sdx", "usb"] * 2), \
                    patch("os.lstat", side_effect=stat), patch("os.stat", side_effect=stat):
                space._checkpoint(directory, table, review)
                with self.assertRaises(FileExistsError):
                    space._checkpoint(directory, table, review)
            record = json.loads(next(directory.iterdir()).read_text())
            self.assertEqual(record["plan_sha256"], review["digest"])
            for k in ("primary", "backup"):
                for field in ("array", "raw"):
                    self.assertEqual(bytes.fromhex(record["copies"][k][field]), table[k][field])
            with patch.object(wd, "run", return_value="/dev/nvme0n1p6"), self.assertRaises(space.Refusal):
                space._checkpoint(directory, table, review)

    def test_noop_or_unsafe_layout(self):
        self.assertEqual(space.plan(*fixture(gap=48 * GIB + MIB))["state"], "enough")
        table, seen = fixture()
        for size in (0, 32767, True, 32768.0):
            with self.assertRaises(space.Refusal):
                space.plan(table, seen, size)
        for k in ("allocated", "minimum"):
            self.assertEqual(space.plan(table, dict(seen, **{k: 72 * GIB}))["state"], "blocked")
        with self.assertRaises(space.Refusal):
            space.plan(*fixture(luks=True))
        for wrong in (dict(policy="enforce"), dict(policy=None), dict(trial=True),
                      dict(primary=uid(3)), dict(board="j715"), dict(chip="t8132"), dict(uboot=None)):
            bad = copy.deepcopy(seen)
            bad["identity"]["firmware"].update(wrong)
            with self.assertRaises(space.Refusal):
                space.plan(table, bad)
        for change in (dict(number=3), dict(devid="1")):
            bad = copy.deepcopy(seen)
            bad["identity"]["members"][0].update(change)
            with self.assertRaises(space.Refusal):
                space.plan(table, bad)
        with self.assertRaises(space.Refusal):
            space._primary(seen["identity"]["firmware"], uid(7))
        for kind in (wd.EFI, wd.RECOVERY, target.STAGING):
            bad = copy.deepcopy(table)
            bad["entries"][1] = uuid.UUID(kind).bytes_le + bad["entries"][1][16:]
            with self.assertRaises(space.Refusal):
                space.plan(bad, seen)

    def test_recheck_before_and_after_btrfs(self):
        table, first = fixture()
        expected = space.plan(table, first)
        current = dict(first, sizes=[FRONT, AFTER])
        for bad in (dict(first, available=12 * GIB), dict(first, minimum=79 * GIB),
                    dict(first, identity=dict(first["identity"], boot=uid(101)))):
            disk = Mock()
            with patch.object(wd, "run") as run, self.assertRaises(space.Refusal):
                space._shrink(disk, table, expected, lambda: (table, bad), "/")
            run.assert_not_called()
            disk.commit.assert_not_called()
        for after in (first, dict(current, available=GIB), dict(current, sizes=[1, AFTER]),
                      dict(current, identity=dict(first["identity"], fsid=uid(98)))):
            disk = Mock()
            with patch.object(wd, "run"), self.assertRaises(space.Refusal):
                space._shrink(disk, table, expected, Mock(side_effect=[(table, first), (table, after)]), "/")
            disk.commit.assert_not_called()
        disk = Mock()
        disk.commit.return_value = space._expected_table(table, space._entries(table, expected["intent"]))
        with patch.object(wd, "run") as run:
            space._shrink(disk, table, expected, Mock(side_effect=[(table, first), (table, current)]), "/")
        self.assertEqual(run.call_args_list[0].args[0],
                         ["btrfs", "filesystem", "resize", f"1:{AFTER}", "/"])
        disk.commit.assert_called_once_with(table, space._entries(table, expected["intent"]))

    def test_checkpoint_or_authorization_failure_precedes_resize(self):
        table, evidence = fixture()
        review = space.plan(table, evidence)
        args = Mock(plan_sha256="0" * 64, size_mib=49152, primary_esp=uid(4))
        with patch.object(space, "_shrink") as resize, self.assertRaises(space.Refusal):
            space._apply(args, "dummy", review)
        resize.assert_not_called()
        args.plan_sha256 = review["digest"]
        with patch("sys.stdin.isatty", return_value=True), patch("sys.stdout.isatty", return_value=True), \
                patch.object(space, "_power"), patch("builtins.input", return_value="yes"), \
                patch.object(space, "_open") as open_disk, self.assertRaises(space.Refusal):
            space._apply(args, "dummy", review)
        open_disk.assert_not_called()
        with patch("sys.stdin.isatty", return_value=True), patch("sys.stdout.isatty", return_value=True), \
                patch.object(space, "_power"), patch("builtins.input", side_effect=lambda s: s[5:].split(" to ")[0]), \
                patch.object(space, "_desktop", return_value="dummy"), patch.object(space, "_open"), \
                patch.object(wd, "disk_locked"), patch.object(space, "_sample", return_value=(table, evidence)), \
                patch.object(space, "_checkpoint", side_effect=OSError("checkpoint failed")), \
                patch.object(space, "_shrink") as resize, self.assertRaisesRegex(OSError, "checkpoint"):
            space._apply(args, "dummy", review)
        resize.assert_not_called()


# This is a dedicated test initramfs. No USB image, secondary boot action or
# desktop command is launched. The host only exposes its own fresh sparse file.
GUEST = r'''#!/usr/bin/python3 -I
import json, os, sys, subprocess, time, traceback
from pathlib import Path
if os.getpid() != 1 or not __debug__:
    raise SystemExit("guest only")
os.environ.update(PATH="/usr/bin:/usr/sbin", LC_ALL="C", CRYPTOGRAPHY_OPENSSL_NO_LEGACY="1")
def run(*args):
    subprocess.run(args, check=True, stdin=subprocess.DEVNULL)
def main():
    for fs, path in (("devtmpfs", "/dev"), ("proc", "/proc"), ("sysfs", "/sys"), ("tmpfs", "/run")):
        run("mount", "-t", fs, fs, path)
    mode, = [x.split("=")[1] for x in Path("/proc/cmdline").read_text().split()
             if x.startswith("aurora_space_guest=")]
    assert mode in ("resize", "verify") and Path("/sys/firmware/devicetree/base").exists()
    for name in ("virtio_pci", "btrfs"):
        run("modprobe", name)
    for _ in range(40):
        if Path("/dev/vda7").exists():
            break
        time.sleep(.1)
    disks = {x.name for x in Path("/sys/block").iterdir() if not x.name.startswith(("ram", "loop"))}
    assert disks == {"vda"} and Path("/sys/block/vda/serial").read_text().strip() == "AURORASPACETEST"
    assert not any(x.name != "lo" for x in Path("/sys/class/net").iterdir())
    sys.path.insert(0, "/src/tools/linux-installer")
    import space
    wd = space.wd
    assert not wd.REMOVE_MACOS_ENABLED
    expected = json.loads(Path("/case.json").read_bytes())
    with space._open("/dev/vda", write=(mode == "resize")) as disk:
        table = disk.table()
        rows = space._layout(table, expected["identity"]["firmware"]["primary"])
        assert len(rows) == 7
        assert wd.kernel_parts("/dev/vda") == {
            str(x["number"]): (x["start"], x["end"] - x["start"]) for x in rows}
        assert space._mirror_pin(table) == expected[mode]
        encrypted = expected["encrypted"]
        nodes = ["/dev/vda6", "/dev/vda2"]
        if encrypted:
            run("modprobe", "dm_crypt")
            Path("/dev/mapper").mkdir(exist_ok=True)
            # Public test bytes, only for this freshly created synthetic partition.
            def crypt(*args):
                subprocess.run(["cryptsetup", *args], check=True, input=b"aurora-synthetic-test-only")
            if mode == "resize":
                crypt("luksFormat", "--type", "luks2", "--batch-mode", "--pbkdf-memory", "32768",
                      "--key-file", "-", "/dev/vda6")
            crypt("open", *(["--readonly"] if mode == "verify" else []),
                  "--key-file", "-", "/dev/vda6", "aurora-fixture")
            nodes = ["/dev/mapper/aurora-fixture"]
        if mode == "resize":
            run("mkfs.btrfs", "-q", "-K", "-f", "-d", "single", "-m", "dup", *nodes)
        run("btrfs", "device", "scan", *nodes)
        options = "rw" if mode == "resize" else "ro,rescue=nologreplay"
        run("mount", "-o", options, "-t", "btrfs", nodes[0], "/mnt")
        data = bytes(range(256)) * 4096
        if mode == "resize":
            with Path("/mnt/test").open("xb") as f:
                f.write(data)
                f.flush()
                os.fsync(f.fileno())
        def observe():
            devs = sorted(wd.btrfs_devs("/mnt"), key=lambda d: d["path"])
            assert [d["path"] for d in devs] == sorted(os.path.realpath(n) for n in nodes)
            free = os.statvfs("/mnt")
            mapping = wd.root_crypt("/mnt")
            if encrypted:
                assert mapping["part"] == "/dev/vda6"
                uid = space._luks(mapping, rows[-2])
                members = [{"number": 6, "devid": devs[0]["devid"],
                            "offset": mapping["offset"], "luks": uid}]
            else:
                assert mapping is None
                members = [{"number": int(d["path"][-1]), "devid": d["devid"], "offset": 0, "luks": None}
                           for d in devs]
            assert sorted(wd.root_devices("/mnt", "/dev/vda", mapping)) == (
                ["/dev/vda6"] if encrypted else ["/dev/vda2", "/dev/vda6"])
            identity = dict(expected["identity"], fsid=wd.root_fsid("/mnt"), members=members)
            assert identity["fsid"]
            return disk.table(), dict(identity=identity, sizes=[d["size"] for d in devs],
                                      allocated=devs[-1]["used"], available=free.f_bavail * free.f_frsize,
                                      minimum=space.restore.btrfs_min_size(nodes[0], "/mnt"))
        listed = wd.run(["lsblk", "-rno", "PARTUUID", "--properties-by", "blkid"]).lower().split()
        assert all(listed.count(r["uuid"]) == 1 for r in rows)
        before, seen = observe()
        space._health(seen["identity"]["fsid"], {"/dev/vda2", "/dev/vda6"}, "/mnt")
        review = space.plan(before, seen)
        if mode == "resize":
            assert review["state"] == "shrink"
            space._shrink(disk, before, review, observe, "/mnt")
        else:
            assert review["state"] == "enough" and review["gap"] == 48 * space.GIB
        after, fresh = observe()
        assert fresh["sizes"] == expected["sizes"]
        assert space._mirror_pin(after) == expected["verify"]
        assert Path("/mnt/test").read_bytes() == data
        run("btrfs", "device", "stats", "-c", "/mnt")
        run("umount", "/mnt")
        if encrypted:
            run("cryptsetup", "close", "aurora-fixture")
    os.sync()
    print("PASS synthetic Btrfs " + mode, flush=True)
try:
    main()
except BaseException:
    traceback.print_exc()
    print("FAIL synthetic", flush=True)
time.sleep(120)
'''


def guest(work, mode):
    release = os.uname().release
    cmd = ["qemu-system-aarch64", "-machine", "virt,gic-version=3", "-cpu", "max",
           "-accel", "tcg", "-smp", "2", "-m", "1024", "-no-user-config", "-nodefaults",
           "-no-reboot", "-display", "none", "-nic", "none", "-serial", "stdio", "-monitor", "none",
           "-kernel", f"/usr/lib/modules/{release}/vmlinuz", "-initrd", "test.zst",
           "-append", f"rdinit=/init console=ttyAMA0,115200 quiet loglevel=3 aurora_space_guest={mode}",
           "-drive", "file=fixture.img,format=raw,if=none,id=synthetic" + (",readonly=on" if mode == "verify" else ""),
           "-device",
           "virtio-blk-pci,drive=synthetic,serial=AURORASPACETEST,logical_block_size=4096,physical_block_size=4096",
           "-device", "virtio-rng-pci"]
    end = time.monotonic() + 120
    log = b""
    with subprocess.Popen(cmd, cwd=work, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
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
                if any(x in log for x in (b"PASS synthetic Btrfs " + mode.encode(),
                                          b"FAIL synthetic", b"Kernel panic")):
                    break
        finally:
            proc.terminate()
            try:
                proc.wait(5)
            except subprocess.TimeoutExpired:
                proc.kill()
    return log.decode(errors="replace")


@unittest.skipUnless(os.environ.get("AURORA_SPACE_QEMU") == "1", "opt-in dual Btrfs guest")
class SpaceGuestTests(unittest.TestCase):
    def test_dual_boots(self):
        self.exercise(False)

    def test_encrypted_boots(self):
        self.exercise(True)

    def exercise(self, encrypted):
        import json

        self.assertNotEqual(os.geteuid(), 0)
        self.assertFalse(Path("/sys/block").exists() or Path("/dev/kvm").exists())
        self.assertEqual(subprocess.check_output(["stat", "-fc", "%T", "/tmp"]).strip(), b"tmpfs")
        with tempfile.TemporaryDirectory(dir="/tmp") as folder:
            work = Path(folder)
            ram = work / "ram"
            live._base(ram, os.uname().release)
            for name in ("tools/linux-installer/space.py", "tools/linux-installer/linux_target.py",
                         "tools/linux-installer/catalog.py", "tools/linux-installer/media.py",
                         "tools/whole-disk/aurora_whole_disk.py", "tools/restore/aurora_restore.py",
                         "asahi_firmware/apfs_ro.py"):
                live._copy(ROOT / name, ram / "src" / name)
            (ram / "init").write_text(GUEST)
            (ram / "init").chmod(0o755)
            table, seen = fixture(dual=not encrypted, luks=encrypted)
            before = space._mirror_pin(table)
            review = space.plan(table, seen)
            entries = space._entries(table, review["intent"])
            with (work / "fixture.img").open("x+b") as f:
                f.truncate((table["backup"]["my"] + 1) * 4096)
                # A synthetic protective MBR. The kernel will expose both Btrfs members.
                f.seek(450)
                f.write(b"\xee\xff\xff\xff" + struct.pack("<II", 1, table["backup"]["my"]))
                f.seek(510)
                f.write(b"\x55\xaa")
                f.flush()
                disk = target.Disk(f.fileno(), 4096)
                wd.gpt_store(disk, table, entries)
                after = space._mirror_pin(disk.table())
                wd.gpt_store(disk, table, table["entries"])
                self.assertEqual(space._mirror_pin(disk.table()), before)
            case = {"resize": before, "verify": after, "identity": seen["identity"],
                    "encrypted": encrypted, "sizes": [AFTER - 16 * MIB] if encrypted else [FRONT, AFTER]}
            (ram / "case.json").write_text(json.dumps(case))
            live._archive(ram, work / "test.zst")
            for mode in ("resize", "verify"):
                self.assertIn("PASS synthetic Btrfs " + mode, guest(work, mode))
            self.assertLess((work / "fixture.img").stat().st_blocks * 512, 320 * MIB)


if __name__ == "__main__":
    unittest.main()
