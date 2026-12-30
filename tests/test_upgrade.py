# SPDX-License-Identifier: MIT
"""Host unit tests for tools/upgrade/aurora-upgrade."""
import fcntl
import hashlib
import importlib.machinery
import importlib.util
import io
import itertools
import json
import os
import plistlib
import re
import shlex
import struct
import tempfile
import unittest
from contextlib import ExitStack, nullcontext, redirect_stdout
from pathlib import Path
from unittest import mock

REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / "tools" / "upgrade" / "aurora-upgrade"


def load_upgrade_module(path=SCRIPT):
    loader = importlib.machinery.SourceFileLoader(path.stem.replace("-", "_"), str(path))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


UG = load_upgrade_module()
progress = load_upgrade_module(REPO / "tests" / "fixtures" / "upgrade_progress.py")

VGID = "49CCA624-02AB-43EA-97CA-88353FCAAE43"
CONTAINER = "6A1FCE95-1875-4466-9400-8186A8D0075E"
ENROLLED = '  enrolled Stage 1: kernelcache.custom.0123456789ABCDEF…, 65536 bytes, "test", bound to its manifest: yes'
MAC_GROUP = "00000000-0000-4000-8000-000000000001"
OTHER_GROUP = "00000000-0000-4000-8000-000000000002"


def volume_info(name, group, *, role="system", sealed=False):
    return (f"volume slot 1: {name}\n  group uuid   {group.lower()}\n"
            f"  role         {role}(0x0001)\n  sealed       {str(sealed).lower()}\n")


def policy_files(group):
    return "".join(
        f"/{group}/LocalPolicy/{'A' * 96}{suffix}.img4\tf\t0644\t0\t0\t1\t2200\n"
        for suffix in ("", ".recovery")
    )


def sample_inspect(
    *,
    container_mb=3814,
    free_mb=2431,
    os_fw="26.6.2",
    state="installed",
    boot_bin_aligned="yes",
    enrolled_line=(
        "  enrolled Stage 1: kernelcache.custom.CD98FDEC1E4C487D…, "
        '702738 bytes (153190400 bytes uncompressed, 16 KiB aligned: yes), '
        '"KernelManagement_executables-487.100.11", bound to its manifest: yes'
    ),
    journal="journal /var/lib/aurora-stub/test.journal: no update in progress",
):
    return "\n".join([
        f"container {CONTAINER}: {container_mb} MB, {free_mb} MB free, checkpoint 1832",
        f"volume group {VGID}",
        '  System   slot 1 "Aurora" 55A10B28-A674-49C4-8197-2F57012A9E04: unsealed, unencrypted, case-insensitive; writable',
        f"state: {state}",
        "System:",
        f"  version:         {os_fw} (25G83)",
        "  app:             Finish Installation.app (present)",
        "  recovery marker: .IAPhysicalMedia (armed)" if state.startswith("armed") else "  recovery marker: disabled",
        f"  boot.bin: 3473408 bytes, sha256 855e0af4ba8ba081, m1n1 a7a2cc8b, 16 KiB aligned: {boot_bin_aligned}",
        "Preboot:",
        enrolled_line,
        "update-firmware capability: preserve-recovery-image",
        journal,
    ])


def policy_tree(group=VGID, *, retired=False, content="a"):
    root = f"/{group}/LocalPolicy" + (".before-upgrade" if retired else "")
    rows = [f"{root}\td\t0755\t0\t0\t3\t0\t1\t1\t1\t0\t-\n"]
    for part in (".img4", ".recovery.img4", ".fuos.im4m"):
        rows.append(f"{root}/{'1' * 96}{part}\tf\t0644\t0\t0\t1\t64\t1\t1\t1\t1\t{content * 64}\n")
    return "".join(rows)


def write_gpt(pt, fault=None):
    """Synthetic sparse disk with separately checksummed primary and backup maps."""
    import uuid
    import zlib

    ss = pt["sectorsize"]
    sectors = 16384 // ss
    end = pt["lastlba"] + sectors + 1
    mbr = bytearray(ss)
    mbr[510:512] = b"\x55\xaa"
    mbr[450] = 0xee
    struct.pack_into("<II", mbr, 454, 1, end)
    if fault == "hybrid":
        mbr[466] = 0x83
    if fault == "short mbr":
        mbr[454] = 2
    with open(pt["device"], "r+b") as f:
        f.truncate((end + 1) * ss)
        f.write(mbr)
        for name, here, other, table in (("primary", 1, end, 2), ("backup", end, 1, end - sectors)):
            entries = bytearray(16384)
            for part in pt["partitions"]:
                index = int(part["node"].split("p")[-1]) - 1
                start = part["start"]
                if fault == "split" and name == "backup" and index == 7:
                    start -= 1
                struct.pack_into("<16s16sQQ", entries, index * 128, uuid.UUID(part["type"]).bytes_le,
                                 uuid.UUID(part["uuid"]).bytes_le, start, start + part["size"] - 1)
            header = bytearray(ss)
            if fault == "mirror" and name == "backup":
                other = 2
            struct.pack_into("<8sIIIIQQQQ16sQIII", header, 0, b"EFI PART", 65536, 92, 0, 0, here, other,
                             pt["firstlba"], pt["lastlba"], uuid.UUID(pt["id"]).bytes_le, table,
                             128, 128, zlib.crc32(entries))
            if fault == "overlap" and name == "backup":
                struct.pack_into("<Q", header, 72, 2)
            if fault == "large count":
                struct.pack_into("<I", header, 80, 0xffffffff)
            if fault == "wrong disk" and name == "primary":
                header[56] ^= 1
            struct.pack_into("<I", header, 16, zlib.crc32(header[:92]))
            if fault == name + " header":
                header[16] ^= 1
            if fault == name + " array":
                entries[0] ^= 1
            f.seek(here * ss)
            f.write(header)
            f.seek(table * ss)
            f.write(entries)


class FakeEnv:
    def __init__(
        self,
        tmp,
        *,
        os_fw="26.6.2",
        sys_fw="27.2",
        inspect_text=None,
        default_vol="Aurora",
        volumes="1) Macintosh HD\n2) *Aurora\n",
        stub_rcs=None,
    ):
        self.tmp = Path(tmp)
        self.supplies = self.tmp / "power_supply"
        self.supplies.mkdir(exist_ok=True)
        self.chosen = self.tmp / "chosen"
        self.chosen.mkdir()
        self.compatible = self.tmp / "compatible"
        self.compatible.write_bytes(b"apple,j516s\0apple,t6030\0")
        self.chassis = self.tmp / "chassis-type"
        self.chassis.write_bytes(b"desktop\0")
        (self.chosen / "apfs-preboot-uuid").write_bytes(VGID.encode() + b"\0")
        (self.chosen / "aurora,os-fw-version").write_bytes(os_fw.encode() + b"\0")
        (self.chosen / "aurora,system-fw-version").write_bytes(sys_fw.encode() + b"\0")
        self.stub_img = self.tmp / "p3.img"
        self.isc_img = self.tmp / "p1.img"
        self.stub_img.write_bytes(b"STUB" * 1024)
        self.isc_img.write_bytes(b"ISCP" * 512)
        self.backup_dir = self.tmp / "backups"
        self.inspect_text = inspect_text if inspect_text is not None else sample_inspect(os_fw=os_fw)
        self.default_vol = default_vol
        self.volumes = volumes
        self.stub_rcs = dict(stub_rcs or {})
        self.stub_calls = []
        self.bless_calls = []
        self.events = []
        self.staged_journal = b"staged"
        self.rolled_back = False
        self.rollback_report = "\n".join([
            f"volume group {VGID}",
            "state: installed",
            ENROLLED,
            f"  version:         {os_fw} (25G83)",
            "Recovery:",
            "  boot/active:     0123456789ABCDEF (same as Preboot)",
            "LocalPolicy (test, read only):",
            "  boot policy 1111111111111111…",
            "    nsih is Preboot's boot/active: yes",
            "    nsih is the Restore bundle's ticket: yes",
            "    coih is SHA-384 of the fuOS manifest: yes",
            "    coih names the enrolled object: yes",
            "    the enrolled object carries that manifest: yes",
            "  recovery policy 1111111111111111…",
            "    nsih is Preboot's boot/active: yes",
            "    nsih is the Restore bundle's ticket: yes",
            "journal /var/lib/aurora-stub/test.journal: no update in progress",
        ])
        self.journal = self.tmp / f"{CONTAINER}.journal"
        self.policy_tree = policy_tree()
        self.interrupt = None
        self.get_boot_queue = []
        self.set_boot_fail_on = set()
        self.parent_disk = None
        self.extent = None
        self.sfdisk_json = None
        self.sfdisk_dump = None
        self.sfdisk_writes = []
        self.apfuse_calls = []
        self.post_grow_inspect_text = None
        self._grew = False
        self.info = {
            str(self.stub_img): volume_info("Aurora", VGID),
            "macos": volume_info("Macintosh HD", MAC_GROUP, sealed=True),
        }
        self.app_name = "Finish Installation.app"
        self.app_info = plistlib.dumps({"CFBundleExecutable": "launcher"}, fmt=plistlib.FMT_BINARY)
        self.app_files = {
            "Info.plist": ("0644", len(self.app_info)),
            "MacOS/launcher": ("0755", 200),
            "Resources/step2.sh": ("0755", 100),
            "Resources/boot.bin": ("0644", 32768),
        }
        self.other_files = self.app_files.copy()
        self.policies = policy_files(MAC_GROUP)
        self.inspections = {"macos": subprocess_result(1, "")}

    def sibling(self, name, *, enrolled):
        self.info["other"] = volume_info(name, OTHER_GROUP)
        report = sample_inspect().replace(VGID, OTHER_GROUP).replace('"Aurora"', f'"{name}"')
        if enrolled:
            self.policies += policy_files(OTHER_GROUP)
            report += ("\n  boot policy ABC…\n    nsih is Preboot's boot/active: yes\n"
                       "    coih is SHA-384 of the fuOS manifest: yes\n"
                       "    coih names the enrolled object: yes\n"
                       "    the enrolled object carries that manifest: yes\n  recovery policy ABC…\n")
        else:
            report = report.replace("state: installed", "state: armed")
            report = report.replace("recovery marker: disabled", "recovery marker: .IAPhysicalMedia (armed)")
            report += "\n  none (no LocalPolicy yet)\n"
        self.inspections["other"] = subprocess_result(0, report)

    def supply(self, name, kind, scope, online=None):
        folder = self.supplies / name
        folder.mkdir()
        for field, value in (("type", kind), ("scope", scope), ("online", online)):
            if value is not None:
                (folder / field).write_text(value + "\n")
        return folder / "online"

    def fake_out(self, *cmd):
        if cmd == ("apfuse", "info", str(self.isc_img)):
            return "volume slot 2: iSCPreboot\n"
        if cmd == ("apfuse", "walk", "--no-xattrs", "--volume=2", str(self.isc_img)):
            return self.policy_tree
        if cmd[0] == "lsblk":
            if "PKNAME" in cmd:
                if self.parent_disk:
                    return f"{self.parent_disk}\n"
                return "\n"
            return (
                f"{self.isc_img} {UG.ISC_TYPE}\n"
                + "".join(f"{dev} {UG.APFS_TYPE}\n" for dev in self.info)
            )
        if cmd[0] == "apfuse":
            if cmd[1:5] == ("walk", "--no-content", "--no-xattrs", "--volume=1"):
                files = self.other_files if cmd[-1] == "other" else self.app_files
                return "".join(f"/{self.app_name}/Contents/{name}\tf\t{mode}\t0\t0\t1\t{size}\n"
                               for name, (mode, size) in files.items())
            if cmd[1] == "info":
                if cmd[-1] == str(self.isc_img):
                    return "volume slot 2: iSCPreboot\n"
                return self.info[cmd[-1]]
            if cmd[1] == "walk" and "--volume=2" in cmd and cmd[-1] == str(self.isc_img):
                return self.policies
        if cmd[0] == "sfdisk":
            if "--json" in cmd:
                return json.dumps(self.sfdisk_json)
            if "-d" in cmd:
                return self.sfdisk_dump
        if cmd[0] == "blockdev":
            return str(Path(cmd[2]).stat().st_size) + "\n"
        if cmd[0] == "aurora-bless":
            self.bless_calls.append(list(cmd))
            if "--get-boot" in cmd:
                if self.get_boot_queue:
                    nxt = self.get_boot_queue.pop(0)
                    if isinstance(nxt, BaseException):
                        raise nxt
                    return nxt + "\n"
                return self.default_vol + "\n"
            if "--list-volumes" in cmd:
                return self.volumes
        raise AssertionError(f"unexpected out(): {cmd}")

    def fake_run(self, cmd, **kw):
        if cmd[0] == "aurora-stub":
            sub = cmd[1]
            self.stub_calls.append(list(cmd))
            if sub == "check-firmware":
                return subprocess_result(self.stub_rcs.get(sub, 0), "")
            if sub != "inspect":
                self.events.append(("stub", sub))
            if sub == "inspect":
                dev = cmd[cmd.index("--device") + 1]
                if dev in self.inspections:
                    return self.inspections[dev]
                text = self.post_grow_inspect_text if (self._grew and self.post_grow_inspect_text) else self.inspect_text
                if "--container-uuid" in cmd and (self.rolled_back or not self.journal.exists()):
                    return subprocess_result(self.stub_rcs.get("readback", 0), self.rollback_report)
                return subprocess_result(0, text)
            rc = self.stub_rcs.get(sub, 0)
            if sub == "rollback" and not rc:
                self.rolled_back = True
                self.journal.unlink(missing_ok=True)
            if sub == "update-firmware" and "--commit" in cmd and not rc:
                self.journal.write_bytes(self.staged_journal)
            if sub in ("policy-retire", "policy-restore") and not rc:
                if self.interrupt == (sub, "before"):
                    raise KeyboardInterrupt
                retire = sub == "policy-retire"
                if self.policy_tree != policy_tree(retired=not retire):
                    return subprocess_result(1, "")
                self.policy_tree = policy_tree(retired=retire)
                if self.interrupt == (sub, "after"):
                    raise KeyboardInterrupt
            return subprocess_result(rc, "")
        if cmd[0] == "aurora-bless":
            self.bless_calls.append(list(cmd))
            if "--set-boot" in cmd:
                idx = cmd.index("--set-boot") + 1
                target = cmd[idx]
                self.events.append(("bless-set", target))
                if target in self.set_boot_fail_on:
                    return subprocess_result(1, "")
                self.default_vol = target
            return subprocess_result(0, "")
        if cmd[0] == "sfdisk":
            self.sfdisk_writes.append(kw.get("input", ""))
            self.events.append(("sfdisk", cmd[-1]))
            start, size = re.search(r"start=(\d+), size=(\d+),", kw["input"]).groups()
            self.sfdisk_json["partitiontable"]["partitions"][0].update(start=int(start), size=int(size))
            write_gpt(self.sfdisk_json["partitiontable"])
            return subprocess_result(0, "")
        if cmd[0] == "partx":
            self.events.append(("partx", cmd[-1]))
            pt = self.sfdisk_json["partitiontable"]
            part = pt["partitions"][0]
            self.extent = tuple(part[key] * pt["sectorsize"] for key in ("start", "size"))
            return subprocess_result(0, "")
        if cmd[0] == "blockdev":
            return subprocess_result(0, "")
        if cmd[0] == "apfuse":
            if cmd[1:4] == ["cat", "--volume=1", f"/{self.app_name}/Contents/Info.plist"]:
                return subprocess_result(0, self.app_info)
            self.apfuse_calls.append(list(cmd))
            self.events.append(("apfuse", cmd[1]))
            if cmd[1] == "resize":
                self._grew = True
            return subprocess_result(0, "")
        if cmd[0] == "zstd":
            return real_subprocess_run(cmd, **kw)
        raise AssertionError(f"unexpected subprocess.run(): {cmd}")


real_subprocess_run = UG.subprocess.run


def subprocess_result(rc, stdout):
    return UG.subprocess.CompletedProcess(args=[], returncode=rc, stdout=stdout, stderr="")


class PureHelperTests(unittest.TestCase):
    def test_parse_bless_volumes_handles_numbered_and_plain(self):
        self.assertEqual(
            UG.parse_bless_volumes("1) Macintosh HD\n2) *Aurora\n"),
            [("Macintosh HD", False), ("Aurora", True)],
        )
        self.assertEqual(
            UG.parse_bless_volumes("*Aurora Linux\nMacintosh HD\n"),
            [("Aurora Linux", True), ("Macintosh HD", False)],
        )

    def test_select_fallback_single_stub_picks_macos(self):
        fb, switch = UG.select_fallback(
            "Aurora", "Aurora", [("Macintosh HD", False), ("Aurora", True)], eligible={"Macintosh HD"}
        )
        self.assertEqual((fb, switch), ("Macintosh HD", True))

    def test_select_fallback_multi_stub_keeps_other_default(self):
        fb, switch = UG.select_fallback(
            "Aurora",
            "Aurora Linux",
            [("Macintosh HD", False), ("Aurora", False), ("Aurora Linux", True)],
            eligible={"Aurora Linux"},
        )
        self.assertEqual((fb, switch), ("Aurora Linux", False))

    def test_select_fallback_refuses_sole_volume(self):
        with self.assertRaises(UG.Stop) as ctx:
            UG.select_fallback("Aurora", "Aurora", [("Aurora", True)], eligible=set())
        self.assertIn("only startup volume", str(ctx.exception))

    def test_check_stage1_alignment_refuses_unaligned_and_accepts_compressed(self):
        # J616s compressed Mach-O Stage 1 (uncompressed 153,190,400 B, aligned)
        UG.check_stage1_alignment(sample_inspect(), "27.2")

        # Unaligned raw Stage 1 (e.g. 1,163,400 B)
        bad_enrolled = sample_inspect(
            enrolled_line='  enrolled Stage 1: kernelcache.custom.AABB…, 1163400 bytes (16 KiB aligned: no), "m1n1", bound to its manifest: yes'
        )
        with self.assertRaises(UG.Stop) as ctx:
            UG.check_stage1_alignment(bad_enrolled, "27.2")
        self.assertIn("not 16 KiB aligned", str(ctx.exception))

        # Unaligned boot.bin (both lowercase and aurora-stub's uppercase NO)
        for marker in ("no", "NO"):
            bad_boot_bin = sample_inspect(boot_bin_aligned=marker)
            with self.assertRaises(UG.Stop) as ctx:
                UG.check_stage1_alignment(bad_boot_bin, "27.2")
            self.assertIn("not 16 KiB aligned", str(ctx.exception))

        # Pre-26 target ignores alignment requirement
        UG.check_stage1_alignment(bad_enrolled, "14.8.3")

    def test_parse_container_space(self):
        self.assertEqual(UG.parse_container_space(sample_inspect(container_mb=2384, free_mb=162)), (2384, 162))
        self.assertEqual(UG.parse_container_space("unrelated output"), (None, None))

    def test_plan_stub_growth_adjacent_relocate_and_none(self):
        # 4096-byte sectors (Apple NVMe); 8 GiB = 2,097,152 sectors
        # Case 1: adjacent free space immediately after p7
        adj = {
            "partitiontable": {
                "label": "gpt", "unit": "sectors",
                "device": "/dev/nvme0n1",
                "sectorsize": 4096,
                "firstlba": 6,
                "lastlba": 120_000_000,
                "partitions": [
                    {"node": "/dev/nvme0n1p7", "start": 89_577_478, "size": 610_304},
                    {"node": "/dev/nvme0n1p8", "start": 95_000_000, "size": 128_000},
                ],
            }
        }
        p1 = UG.plan_stub_growth(adj, "/dev/nvme0n1p7", 8192 << 20)
        self.assertEqual(p1["mode"], "grow-in-place")
        self.assertEqual(p1["new_start"], 89_577_478)
        self.assertEqual(p1["new_size"], 2_097_152)
        self.assertEqual(p1["part_index"], 7)

        # Case 2: p7 boxed between p6 and p8, 8 GiB free extent after p10 (Neo J700 layout)
        boxed = {
            "partitiontable": {
                "label": "gpt", "unit": "sectors",
                "device": "/dev/nvme0n1",
                "sectorsize": 4096,
                "firstlba": 6,
                "lastlba": 122_142_679,
                "partitions": [
                    {"node": "/dev/nvme0n1p1", "start": 6, "size": 140_794},
                    {"node": "/dev/nvme0n1p2", "start": 140_800, "size": 66_859_200},
                    {"node": "/dev/nvme0n1p6", "start": 67_000_000, "size": 22_577_478},
                    {"node": "/dev/nvme0n1p7", "start": 89_577_478, "size": 610_304},
                    {"node": "/dev/nvme0n1p8", "start": 90_187_782, "size": 128_000},
                    {"node": "/dev/nvme0n1p9", "start": 90_315_782, "size": 262_394},
                    {"node": "/dev/nvme0n1p10", "start": 90_578_176, "size": 28_152_064},
                    {"node": "/dev/nvme0n1p11", "start": 120_827_420, "size": 1_310_720},
                ],
            }
        }
        p2 = UG.plan_stub_growth(boxed, "/dev/nvme0n1p7", 8192 << 20)
        self.assertEqual(p2["mode"], "relocate-and-grow")
        self.assertEqual(p2["new_start"], 118_730_240)
        self.assertEqual(p2["new_size"], 2_097_152)
        self.assertEqual(p2["part_index"], 7)

        # Case 3: no 8 GiB free extent anywhere on disk
        tight = {
            "partitiontable": {
                "label": "gpt", "unit": "sectors",
                "device": "/dev/nvme0n1",
                "sectorsize": 4096,
                "firstlba": 6,
                "lastlba": 92_000_000,
                "partitions": [
                    {"node": "/dev/nvme0n1p1", "start": 6, "size": 89_577_472},
                    {"node": "/dev/nvme0n1p7", "start": 89_577_478, "size": 610_304},
                    {"node": "/dev/nvme0n1p8", "start": 90_187_782, "size": 1_800_000},
                ],
            }
        }
        p3 = UG.plan_stub_growth(tight, "/dev/nvme0n1p7", 8192 << 20)
        self.assertEqual(p3["mode"], "none")
        self.assertEqual(p3["reason"], "no-free-extent")


class BootCheckTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.chosen = Path(tmp.name)
        self.group = self.chosen / "apfs-preboot-uuid"
        self.fw = self.chosen / "asahi,os-fw-version"
        self.group.write_bytes(VGID.lower().encode() + b"\0")
        self.fw.write_bytes(b"27.2\0")

    def check_boot(self, expected=VGID, *args):
        return self.run_check(["--booted-from", expected, *args])

    def run_check(self, argv):
        output = io.StringIO()
        with (
            mock.patch.object(UG, "CHOSEN", str(self.chosen) + "/"),
            mock.patch.object(UG.os, "geteuid", return_value=1000),
            mock.patch.object(UG, "Upgrade", side_effect=AssertionError("disk discovery")),
            mock.patch.object(UG.subprocess, "run", side_effect=AssertionError("external command")),
            redirect_stdout(output),
        ):
            self.assertEqual(UG.main(argv), 0)
        return output.getvalue()

    def test_boot_check_reads_only_running_group_and_os(self):
        (self.chosen / "aurora,os-fw-version").write_bytes(b"27.2")
        self.assertIn("Boot source matches", self.check_boot())
        self.assertIn("Keep the backups", self.check_boot(VGID.lower()))
        self.assertIn("Boot source matches", self.run_check([f"--booted-from={VGID}"]))

    def test_boot_check_explains_radio_results_without_running_the_service(self):
        output = " ".join(self.check_boot().split())
        self.assertEqual(output.count("sudo journalctl -b -u aurora-wifi-firmware.service --no-pager"), 1)
        self.assertIn("what the Wi-Fi and Bluetooth drivers loaded", output)
        self.assertIn("Staged for the next boot", output)
        self.assertIn("verify the startup disk is safe to boot", output)
        self.assertIn("save your work, restart normally and check again", output)
        self.assertIn("Drivers and files current", output)
        self.assertIn("leave the files in place", output)
        self.assertIn("Failed, deferred or reverted", output)
        self.assertIn("keep the log and backups", output)
        self.assertIn("No service or log", output)
        self.assertIn("your distribution's firmware checks", output)

    def test_wrong_boot_source_does_not_offer_a_radio_restart(self):
        output = io.StringIO()
        with mock.patch.object(UG, "CHOSEN", str(self.chosen)), redirect_stdout(output):
            with self.assertRaisesRegex(UG.Stop, "different volume group"):
                UG.check_boot_source(OTHER_GROUP)
            self.fw.write_bytes(b"13.5\0")
            with self.assertRaisesRegex(UG.Stop, "firmware"):
                UG.check_boot_source(VGID)
        self.assertEqual(output.getvalue(), "")

    def test_boot_check_rejects_explicit_defaults_and_duplicate_targets(self):
        for args in [
            ["--grow-target-mb", str(UG.GROW_TARGET_MB)],
            ["--ipsw", UG.RESTORE_IMAGES["26B123"][0]],
            ["--backup-dir=/var/lib/aurora-upgrade"],
            ["--esp-dir=/boot/efi/aurora"],
            ["--basesystem", "disk.dmg"],
            ["--aurora-stub=aurora-stub"],
            ["--aurora-bless=aurora-bless"],
            ["--apfuse=apfuse"],
            ["--owner="],
            ["--booted-from", OTHER_GROUP],
        ]:
            for argv in (args + [f"--booted-from={VGID}"], ["--booted-from", VGID] + args):
                with self.subTest(argv=argv), self.assertRaisesRegex(UG.Stop, "separately"):
                    self.run_check(argv)

    def test_same_firmware_on_fallback_is_not_a_match(self):
        with self.assertRaisesRegex(UG.Stop, "different volume group"):
            self.check_boot(OTHER_GROUP)

    def test_old_missing_or_conflicting_firmware(self):
        self.fw.write_bytes(b"13.5\0")
        with self.assertRaisesRegex(UG.Stop, "firmware"):
            self.check_boot()
        (self.chosen / "aurora,os-fw-version").write_bytes(b"27.2\0")
        with self.assertRaisesRegex(UG.Stop, "conflicting"):
            self.check_boot()
        self.fw.unlink()
        (self.chosen / "aurora,os-fw-version").unlink()
        with self.assertRaisesRegex(UG.Stop, "missing"):
            self.check_boot()

    def test_incomplete_or_ambiguous_group(self):
        for value in (b"", b"unknown", b"\xff", VGID.encode() + b"\0unexpected"):
            self.group.write_bytes(value)
            with self.assertRaises(UG.Stop):
                self.check_boot()
        self.group.unlink()
        with self.assertRaisesRegex(UG.Stop, "missing"):
            self.check_boot()
        self.group.write_text(VGID)
        (self.chosen / "aurora,apfs-preboot-uuid").write_text(OTHER_GROUP)
        with self.assertRaisesRegex(UG.Stop, "conflicting"):
            self.check_boot()

    def test_bad_target_and_staging_options_stop_before_disk_discovery(self):
        for args in [
            ("",), ("bad",), ("00000000-0000-0000-0000-000000000000",),
            (VGID, "--grow-stub"), (VGID, "--stage-only"), (VGID, "--grow-target-mb", "4096"),
            (VGID, "--fallback", "Other"), (VGID, "--owner", "owner"),
        ]:
            with self.assertRaises(UG.Stop):
                self.check_boot(*args)

    def test_boot_check_excludes_other_modes(self):
        for flag in ("--check", "--cancel", "--owners"):
            with self.subTest(flag=flag), mock.patch("sys.stderr", io.StringIO()), self.assertRaises(SystemExit) as exc:
                self.check_boot(VGID, flag)
            self.assertEqual(exc.exception.code, 2)


class FlowTests(unittest.TestCase):
    def _run(self, env, argv, *, user_input="UPGRADE"):
        buf = io.StringIO()
        with (
            mock.patch.object(UG.os, "geteuid", return_value=0),
            mock.patch.object(UG, "WRITER_LOCK", env.tmp / "writer.lock"),
            mock.patch.object(UG, "JOURNAL_DIR", str(env.tmp)),
            mock.patch.object(UG, "COMPATIBLE", env.compatible),
            mock.patch.object(UG, "POWER_SUPPLIES", env.supplies),
            mock.patch.object(UG, "CHOSEN", str(env.chosen)),
            mock.patch.object(UG, "out", side_effect=env.fake_out),
            mock.patch.object(UG, "kernel_extent", side_effect=lambda _: env.extent),
            mock.patch.object(UG.subprocess, "run", side_effect=env.fake_run),
            mock.patch("builtins.input", return_value=user_input),
            redirect_stdout(buf),
        ):
            rc = UG.main(["--backup-dir", str(env.backup_dir), *argv])
        return rc, buf.getvalue()

    def test_incomplete_armed_sibling_stops_even_with_a_separate_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, volumes="1) Macintosh HD\n*2) Aurora\n3) Aurora 27.2")
            env.sibling("Aurora 27.2", enrolled=False)
            env.other_files = {"Resources/boot.bin": ("0644", 32768)}
            for args in (["--check"], ["--grow-stub"], ["--stage-only"]):
                with self.assertRaisesRegex(UG.Stop, "other.*Info.plist"):
                    self._run(env, args)
            self.assertEqual(env.events, [])
            self.assertFalse(env.backup_dir.exists())

    def test_new_helper_incomplete_app_status_blocks_both_images_and_devices(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            env.sibling("Other", enrolled=False)
            report = env.inspections["other"]
            report.stdout = report.stdout.replace("state: armed", "state: incomplete: armed with an invalid recovery app")
            report.stdout = report.stdout.replace("(present)", "(incomplete)")
            for rc in (0, 1):
                report.returncode = rc
                with self.assertRaisesRegex(UG.Stop, "incomplete Recovery app on other"):
                    self._run(env, ["--check"])
            self.assertEqual(env.events, [])

    def test_bad_target_recovery_payload_is_rejected_before_upgrade(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            for name in env.app_files.copy():
                row = env.app_files.pop(name)
                with self.assertRaisesRegex(UG.Stop, name):
                    self._run(env, ["--stage-only"])
                env.app_files[name] = row
            env.app_files["MacOS/launcher"] = ("0644", 19)
            with self.assertRaisesRegex(UG.Stop, "MacOS/launcher"):
                self._run(env, [])
            self.assertEqual(env.events, [])
            self.assertFalse(env.backup_dir.exists())

    def test_invalid_executable_or_malformed_bundle_plist_stops(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            for data in (plistlib.dumps({"CFBundleExecutable": "../other"}), b"bad", b"<plist>", b""):
                env.app_info = data
                env.app_files["Info.plist"] = ("0644", len(data))
                with self.assertRaises(UG.Stop):
                    self._run(env, [])
            self.assertEqual(env.events, [])

    def test_inspection_failure_is_not_a_pending_upgrade(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            partial = env.inspect_text.split("state:")[0]
            result = subprocess_result(1, partial)
            result.stderr = "refusing: multiple enrolled objects"
            env.inspections[str(env.stub_img)] = result
            for flags in (["--check"], [], ["--cancel"]):
                with self.assertRaisesRegex(UG.Stop, "multiple enrolled objects") as ctx:
                    self._run(env, flags)
                self.assertNotIn("--cancel", str(ctx.exception))
            self.assertFalse(env.backup_dir.exists())
            self.assertEqual(env.events, [])

    def test_only_firmware_journal_with_recovery_record_suggests_cancel(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            for journal in ("", "journal file:", "journal file:\n  stage1 on System (PENDING, 1 operations)"):
                env.inspect_text = sample_inspect(journal=journal)
                with self.assertRaises(UG.Stop) as ctx:
                    self._run(env, [])
                self.assertNotIn("--cancel", str(ctx.exception))
            env.inspect_text = sample_inspect(journal="journal file:\n  disarm on System (checkpoint 2, 2 operations)"
                                                       "\n  firmware-swap on Preboot (PENDING, 1 operations)")
            with self.assertRaisesRegex(UG.Stop, "original --backup-dir") as ctx:
                self._run(env, [])
            self.assertNotIn("--cancel", str(ctx.exception))
            self.assertEqual(env.events, [])
            pending = env.inspect_text
            env.inspect_text = sample_inspect()
            env.backup_dir = Path(tmp) / "after growth"
            self._run(env, ["--stage-only"])
            env.events.clear()
            env.inspect_text = pending
            with self.assertRaisesRegex(UG.Stop, "--cancel") as ctx:
                self._run(env, ["--check"])
            self.assertEqual(shlex.split(str(ctx.exception).split("`")[1]),
                             ["sudo", "aurora-upgrade", "--cancel", "--backup-dir", str(env.backup_dir)])
            self.assertEqual(env.events, [])

    def test_starred_ordinal_and_unenrolled_sibling(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, volumes=" 1) Macintosh HD\n*2) Aurora\n 3) Aurora 27.2\n")
            env.sibling("Aurora 27.2", enrolled=False)
            rc, text = self._run(env, ["--check"])
            self.assertEqual(rc, 0)
            self.assertIn('Fallback volume  "Macintosh HD"', text)
            for name in ("Aurora", "aurora", "2) Aurora", "Aurora 27.2"):
                with self.assertRaises(UG.Stop):
                    self._run(env, ["--fallback", name])
            self.assertFalse(env.backup_dir.exists())
            self.assertEqual(env.sfdisk_writes, [])

    def test_recovery_only_retired_or_mixed_policies_are_ineligible(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            main, recovery = env.policies.splitlines(keepends=True)
            for listing in ("", recovery, main, main + recovery.replace("A" * 96, "B" * 96),
                            env.policies.replace("LocalPolicy", "LocalPolicy.before-upgrade"),
                            env.policies.replace("2200", "0"), policy_files(VGID)):
                env.policies = listing
                with self.assertRaisesRegex(UG.Stop, "no eligible fallback"):
                    self._run(env, [])
            self.assertEqual(env.events, [])
            self.assertFalse(env.backup_dir.exists())

    def test_duplicate_name_data_alias_or_wrong_default_refuses(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            for volumes in ("1) Macintosh HD\n*2) Aurora\n3) aurora", "*1) Macintosh HD\n2) Aurora", ""):
                env.volumes = volumes
                with self.assertRaisesRegex(UG.Stop, "ambiguous"):
                    self._run(env, [])
            env.volumes = "1) Macintosh HD\n*2) Aurora"
            env.info[str(env.stub_img)] += volume_info("macintosh hd", VGID, role="data")
            with self.assertRaisesRegex(UG.Stop, "no eligible fallback"):
                self._run(env, [])
            self.assertFalse(env.backup_dir.exists())

    def test_invalid_other_default_cannot_be_overridden_or_ignored(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, volumes="1) Macintosh HD\n2) Aurora\n*3) Other", default_vol="Other")
            env.sibling("Other", enrolled=True)
            report = env.inspections["other"]
            report.stdout = report.stdout.replace("enrolled object: yes", "enrolled object: NO")
            for flags in ([], ["--fallback", "Macintosh HD"], ["--fallback", "Other"]):
                with self.assertRaises(UG.Stop):
                    self._run(env, flags)
            self.assertEqual(env.events, [])

    def test_duplicate_group_or_failed_stub_inspection_cannot_back_an_upgrade(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, volumes="1) Other\n*2) Aurora")
            env.sibling("Other", enrolled=True)
            env.inspections["other"].returncode = 1
            with self.assertRaisesRegex(UG.Stop, "no eligible fallback"):
                self._run(env, [])
            env.info["other"] = volume_info("Other", VGID, sealed=True)
            with self.assertRaisesRegex(UG.Stop, "share a volume group"):
                self._run(env, [])
            self.assertEqual(env.events, [])

    def test_stale_installer_and_missing_space_are_distinct(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, inspect_text=sample_inspect(boot_bin_aligned="NO"))
            with self.assertRaisesRegex(UG.Stop, "Finish Installation's boot.bin"):
                self._run(env, [])
            env.inspect_text = sample_inspect().replace("2431 MB free", "unknown")
            with self.assertRaisesRegex(UG.Stop, "container size"):
                self._run(env, [])
            self.assertEqual(env.events, [])

    def test_old_helper_stops_before_growth_or_disarm(self):
        for args in (["--check"], ["--stage-only"], ["--grow-stub"], []):
            with self.subTest(args=args), tempfile.TemporaryDirectory() as tmp:
                state = sample_inspect(free_mb=100, state="armed: awaiting 1TR")
                old = state.replace("update-firmware capability: preserve-recovery-image", "")
                env = FakeEnv(tmp, inspect_text=old)
                with self.assertRaisesRegex(UG.Stop, "Update aurora-stub"):
                    self._run(env, args)
                self.assertEqual(env.events, [])
                self.assertEqual(env.default_vol, "Aurora")

    def test_power_check_ignores_peripherals_and_requires_a_host_charger(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            env.supply("mouse", "Battery", "Device")
            self.assertEqual(self._run(env, ["--check"])[0], 0)
            env.events.clear()
            env.supply("battery", "Battery", "System")
            env.supply("accessory", "USB", "Device", "1")
            mains = env.supply("charger", "Mains", None, "0")
            for args in (["--check"], [], ["--stage-only"], ["--grow-stub"]):
                with self.subTest(args=args), self.assertRaisesRegex(UG.Stop, "power adapter"):
                    self._run(env, args)
                self.assertEqual(env.events, [])
                self.assertFalse(env.backup_dir.exists())
            mains.write_text("1\n")
            self.assertEqual(self._run(env, ["--check"])[0], 0)

    def test_missing_charger_status_and_unreadable_supply_stop_preflight(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            env.supply("battery", "Battery", "Unknown")
            online = env.supply("usb", "USB", "System")
            with self.assertRaisesRegex(UG.Stop, "power adapter"):
                self._run(env, ["--check"])
            online.mkdir()
            with self.assertRaisesRegex(UG.Stop, "Cannot check external power"):
                self._run(env, [])
            self.assertFalse(env.events)
            self.assertFalse(env.backup_dir.exists())

    def test_undecodable_power_supply_stops_before_backup(self):
        for field in ("type", "scope", "online"):
            with self.subTest(field=field), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                env.supply("battery", "Battery", "System")
                cable = env.supply("usb", "USB", "System", "1")
                (cable.parent / field).write_bytes(b"\xff\n")
                with self.assertRaisesRegex(UG.Stop, "Cannot check external power"):
                    self._run(env, [])
                self.assertFalse(env.events)
                self.assertFalse(env.backup_dir.exists())
                self.assertFalse(env.sfdisk_writes)
                self.assertFalse(any("--commit" in cmd for cmd in env.stub_calls))

    def test_malformed_readings_do_not_authorize_upgrade(self):
        cases = [
            ("online", b"1\x1c\n", False), ("online", "1\u00a0".encode(), False),
            ("present", b"1\x1f", False), ("capacity", b"51\x1c", True),
            ("capacity", b"+51", True), ("capacity", b"0051", True),
            ("status", b"Discharging\x00", True),
        ]
        for field, value, grow in cases:
            with self.subTest(field=field, value=value), tempfile.TemporaryDirectory() as tmp:
                env = self.cramped_stub(tmp)[0] if grow else FakeEnv(tmp)
                env.chassis.write_bytes(b"laptop\0")
                battery = env.supply("battery", "Battery", "System").parent
                (battery / "capacity").write_text("51\n")
                cable = env.supply("usb", "USB", "System", "1")
                (cable if field == "online" else battery / field).write_bytes(value)
                args = ["--grow-stub", "--grow-target-mb", "4096"] if grow else []
                with mock.patch.object(UG.Upgrade, "confirm") as confirm:
                    with self.assertRaises(UG.Stop):
                        self._run(env, args)
                    confirm.assert_not_called()
                self.assertFalse(env.events or env.sfdisk_writes or env.backup_dir.exists())

    def test_missing_laptop_battery_never_identifies_a_desktop(self):
        for chassis in (b"laptop\0", b"unknown\0", None):
            for args in (["--check"], [], ["--stage-only"], ["--grow-stub"]):
                with self.subTest(chassis=chassis, args=args), tempfile.TemporaryDirectory() as tmp:
                    env = FakeEnv(tmp)
                    if chassis is None:
                        env.chassis.unlink()
                    else:
                        env.chassis.write_bytes(chassis)
                    env.supply("mouse", "Battery", "Device")
                    env.supply("charger", "Mains", None, "1")
                    with self.assertRaisesRegex(UG.Stop, "host battery"):
                        self._run(env, args)
                    self.assertFalse(env.events)
                    self.assertFalse(env.backup_dir.exists())

    def test_battery_free_desktop_profiles(self):
        for chassis in ("desktop", "all-in-one", "server"):
            with self.subTest(chassis=chassis), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                env.chassis.write_bytes(chassis.encode() + b"\0")
                self.assertEqual(self._run(env, ["--check"])[0], 0)

    def test_absent_host_battery_with_stale_capacity(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            env.chassis.write_bytes(b"laptop\0")
            bat = env.supply("battery", "Battery", None).parent
            (bat / "capacity").write_text("51\n")
            (bat / "present").write_text("0\n")
            env.supply("charger", "USB", None, "1")
            with self.assertRaisesRegex(UG.Stop, "host battery"):
                self._run(env, [])
            self.assertFalse(env.events)
            self.assertFalse(env.backup_dir.exists())

    def test_grow_requires_valid_host_charge_above_half(self):
        for level in (None, "", "-1", "abc", "50", "51", "100", "101"):
            with self.subTest(level=level), tempfile.TemporaryDirectory() as tmp:
                env, _, _ = self.cramped_stub(tmp)
                env.chassis.write_bytes(b"laptop\0")
                bat = env.supply("battery", "Battery", None).parent
                (bat / "present").write_text("1\n")
                if level is not None:
                    (bat / "capacity").write_text(level + "\n")
                env.supply("mouse", "Battery", "Device")
                env.supply("charger", "USB", None, "1")
                args = ["--check", "--grow-stub", "--grow-target-mb", "4096"]
                if level in ("51", "100"):
                    self.assertEqual(self._run(env, args)[0], 0)
                else:
                    with self.assertRaisesRegex(UG.Stop, "above 50%"):
                        self._run(env, args)
                self.assertFalse(env.backup_dir.exists())
                self.assertFalse(env.sfdisk_writes)

    def test_growth_distinguishes_idle_usb_ports_from_desktop_mains(self):
        with tempfile.TemporaryDirectory() as tmp:
            env, _, _ = self.cramped_stub(tmp)
            env.supply("keyboard", "Battery", "Device")
            env.supply("mouse", "Battery", "Device")
            port = env.supply("port1", "USB", None, "0")
            env.supply("port2", "USB", None, "0")
            args = ["--grow-stub", "--grow-target-mb", "4096"]
            self.assertEqual(self._run(env, ["--check", *args])[0], 0)
            mains = env.supply("ac", "Mains", None, "0")
            for online in ("0", "1"):
                port.write_text(online)
                with self.assertRaisesRegex(UG.Stop, "mains"):
                    self._run(env, args)
                self.assertFalse(env.backup_dir.exists())
                self.assertFalse(env.sfdisk_writes)
            mains.write_text("1")
            self.assertEqual(self._run(env, ["--check", *args])[0], 0)

    def test_growth_checks_usb_charger_types_and_ignores_peripherals(self):
        for kind in ("USB_DCP", "USB_CDP", "USB_ACA", "USB_C", "USB_PD", "USB_PD_DRP"):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory() as tmp:
                env, _, _ = self.cramped_stub(tmp)
                env.chassis.write_bytes(b"laptop\0")
                bat = env.supply("battery", "Battery", "System").parent
                (bat / "capacity").write_text("51")
                env.supply("peripheral", kind, "Device", "1")
                port = env.supply("port", kind, None, "0")
                args = ["--check", "--grow-stub", "--grow-target-mb", "4096"]
                with self.assertRaisesRegex(UG.Stop, "power adapter"):
                    self._run(env, args)
                port.write_text("1")
                self.assertEqual(self._run(env, args)[0], 0)

    def test_growth_refuses_unrecognized_host_supply(self):
        for chassis in ("desktop", "laptop"):
            with self.subTest(chassis=chassis), tempfile.TemporaryDirectory() as tmp:
                env, _, _ = self.cramped_stub(tmp)
                env.chassis.write_bytes(chassis.encode() + b"\0")
                if chassis == "laptop":
                    bat = env.supply("battery", "Battery", "System").parent
                    (bat / "capacity").write_text("51")
                env.supply("ac", "Mains", None, "1")
                other = env.supply("unidentified", "Unknown", "System", "1").parent
                args = ["--grow-stub", "--grow-target-mb", "4096"]
                with self.assertRaisesRegex(UG.Stop, "unrecognized host power"):
                    self._run(env, args)
                self.assertFalse(env.backup_dir.exists())
                self.assertFalse(env.sfdisk_writes)
                (other / "scope").write_text("Device")
                self.assertEqual(self._run(env, ["--check", *args])[0], 0)

    def test_growth_refuses_a_discharging_host_even_with_external_power_online(self):
        for charger in ("Mains", "USB"):
            with self.subTest(charger=charger), tempfile.TemporaryDirectory() as tmp:
                env, _, _ = self.cramped_stub(tmp)
                env.chassis.write_bytes(b"laptop\0")
                env.supply("adapter", charger, None, "1")
                bat = env.supply("battery", "Battery", "System").parent
                (bat / "capacity").write_text("51\n")
                (bat / "status").write_text("Discharging\n")
                args = ["--grow-stub", "--grow-target-mb", "4096"]
                with self.assertRaisesRegex(UG.Stop, "discharging"):
                    self._run(env, args)
                self.assertFalse(env.events)
                self.assertFalse(env.backup_dir.exists())
                self.assertFalse(env.sfdisk_writes)
                (bat / "status").write_text("Not charging\n")
                mouse = env.supply("mouse", "Battery", "Device").parent
                (mouse / "status").write_text("Discharging\n")
                self.assertEqual(self._run(env, ["--check", *args])[0], 0)

    def test_battery_driver_disappears_after_backup(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            env.chassis.write_bytes(b"laptop\0")
            bat = env.supply("battery", "Battery", "System").parent
            env.supply("charger", "Mains", None, "1")
            original = UG.Upgrade.backup

            def lose_battery(upgrade):
                original(upgrade)
                bat.rename(env.tmp / "disconnected")

            with mock.patch.object(UG.Upgrade, "backup", lose_battery):
                with self.assertRaisesRegex(UG.Stop, "host battery"):
                    self._run(env, [])
            self.assertTrue(env.backup_dir.exists())
            self.assertFalse(env.events)
            self.assertFalse(env.journal.exists())

    def test_power_loss_during_media_check_stops_before_confirmation(self):
        for args in ([], ["--stage-only"], ["--grow-stub", "--grow-target-mb", "4096"]):
            with self.subTest(args=args), tempfile.TemporaryDirectory() as tmp:
                env = self.cramped_stub(tmp)[0] if "--grow-stub" in args else FakeEnv(tmp)
                battery = env.supply("battery", "Battery", "System").parent
                (battery / "capacity").write_text("51\n")
                cable = env.supply("charger", "Mains", "System", "1")
                real = env.fake_run

                def unplug(cmd, **kw):
                    reply = real(cmd, **kw)
                    if cmd[1] == "check-firmware":
                        cable.write_text("0\n")
                    return reply

                env.fake_run = unplug
                with mock.patch.object(UG, "input", create=True, return_value="UPGRADE") as prompt:
                    with self.assertRaisesRegex(UG.Stop, "power adapter"):
                        self._run(env, args)
                    prompt.assert_not_called()
                self.assertFalse(env.events or env.backup_dir.exists())

    def test_power_loss_after_record_or_disarm_preserves_cancellation(self):
        for args, step in itertools.product(([], ["--stage-only"]), ("save_state", "disarm")):
            with self.subTest(args=args, step=step), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp, inspect_text=sample_inspect(state="armed: awaiting 1TR"))
                env.supply("battery", "Battery", "System")
                cable = env.supply("charger", "Mains", "System", "1")
                real = env.fake_run
                save = UG.Upgrade.save_state

                def unplug_after_save(upgrade, state):
                    save(upgrade, state)
                    if step == "save_state":
                        cable.write_text("0\n")

                def unplug_after_disarm(cmd, **kw):
                    reply = real(cmd, **kw)
                    if cmd[1] == "disarm":
                        cable.write_text("0\n")
                    return reply

                env.fake_run = unplug_after_disarm
                with mock.patch.object(UG.Upgrade, "save_state", unplug_after_save):
                    with self.assertRaisesRegex(UG.Stop, "power adapter.*Do not restart.*--cancel") as ctx:
                        self._run(env, args)
                self.assertIn(str(env.backup_dir), str(ctx.exception))
                self.assertEqual(env.events, [("stub", "disarm")] if step == "disarm" else [])
                self.assertEqual(env.default_vol, "Aurora")
                self.assertFalse(env.journal.exists())
                record = env.backup_dir / f"{CONTAINER}-state.json"
                self.assertTrue(record.exists())
                backups = {p: p.read_bytes() for p in env.backup_dir.glob("*.zst")}
                self.assertEqual(len(backups), 2)
                self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                self.assertFalse(record.exists())
                for path, data in backups.items():
                    self.assertEqual(path.read_bytes(), data)

    def test_power_loss_before_growth_or_staging(self):
        steps = ("confirm", "backup", "grow_stub")
        for method, drop in itertools.product(steps, ("unplug", "charge")):
            with self.subTest(method=method, drop=drop), tempfile.TemporaryDirectory() as tmp:
                env, _, _ = self.cramped_stub(tmp)
                bat = env.supply("battery", "Battery", None).parent
                (bat / "capacity").write_text("51\n")
                cable = env.supply("usb", "USB", "System", "1")
                original = getattr(UG.Upgrade, method)

                def lose_power(upgrade):
                    original(upgrade)
                    if drop == "unplug":
                        cable.write_text("0\n")
                    else:
                        (bat / "capacity").write_text("50\n")

                with mock.patch.object(UG.Upgrade, method, lose_power):
                    with self.assertRaisesRegex(UG.Stop, "power adapter" if drop == "unplug" else "above 50%"):
                        self._run(env, ["--grow-stub", "--grow-target-mb", "4096"])
                self.assertEqual(env.backup_dir.exists(), method != "confirm")
                self.assertEqual(bool(env.sfdisk_writes), method == "grow_stub")
                self.assertFalse(any("--commit" in cmd for cmd in env.stub_calls))
                self.assertFalse(env.journal.exists())
                self.assertEqual(env.default_vol, "Aurora")

    def test_stage_only_stays_in_linux_and_can_cancel(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            rc, text = self._run(env, ["--stage-only"])
            self.assertEqual(rc, 0)
            self.assertIn("Do not enter Recovery", text)
            self.assertNotIn("two Recovery visits", text)
            self.assertNotIn("--booted-from", text)
            self.assertEqual(env.events, [("stub", "update-firmware")])
            env.events.clear()
            env.supply("battery", "Battery", "System")
            rc, _ = self._run(env, ["--cancel"])
            self.assertEqual(rc, 0)
            self.assertEqual(env.events, [("stub", "rollback")])

    def test_check_uses_only_the_named_recovery_app(self):
        for app in ("Omarchy Installer.app", "Aurora Installer.app"):
            with self.subTest(app=app), tempfile.TemporaryDirectory() as tmp:
                report = sample_inspect().replace("Finish Installation.app", app)
                env = FakeEnv(tmp, inspect_text=report)
                with self.assertRaisesRegex(UG.Stop, "incomplete Recovery app"):
                    self._run(env, ["--check"])
                env.app_name = app
                self.assertEqual(self._run(env, ["--check"])[0], 0)
                self.assertIn("--dry-run", env.stub_calls[-1])
                env.events.clear()
                del env.app_files["Resources/boot.bin"]
                with self.assertRaisesRegex(UG.Stop, "Resources/boot.bin"):
                    self._run(env, ["--check"])
                self.assertEqual(env.events, [])

    def test_check_refuses_unrecognized_recovery_app(self):
        with tempfile.TemporaryDirectory() as tmp:
            report = sample_inspect().replace("Finish Installation.app", "Other.app")
            env = FakeEnv(tmp, inspect_text=report)
            env.app_name = "Other.app"
            with self.assertRaisesRegex(UG.Stop, "cannot identify the Recovery app"):
                self._run(env, ["--check"])
            self.assertEqual(env.events, [])

    def test_check_installed_stub_runs_dry_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            rc, text = self._run(env, ["--check"])
            self.assertEqual(rc, 0)
            self.assertIn('Fallback volume  "Macintosh HD" (temporary default during Recovery)', text)
            self.assertTrue(any(c[1] == "update-firmware" and "--dry-run" in c for c in env.stub_calls))

    def test_check_armed_stub_passes_without_failing_dry_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, inspect_text=sample_inspect(state="armed: the next 1TR boot offers Finish Installation"))
            rc, text = self._run(env, ["--check"])
            self.assertEqual(rc, 0)
            self.assertIn("disarmed automatically", text)
            self.assertIn("verified the restore plan without personalizing or staging", text)
            self.assertFalse(any(c[1] == "update-firmware" for c in env.stub_calls))

    def test_media_failure_stops_before_confirmation_backup_growth_or_disarm(self):
        for flags in ([], ["--check"], ["--stage-only"], ["--grow-stub"], ["--check", "--grow-stub"]):
            with self.subTest(flags=flags), tempfile.TemporaryDirectory() as tmp:
                if "--grow-stub" in flags:
                    env, _, _ = self.cramped_stub(tmp)
                    flags = [*flags, "--grow-target-mb", "4096"]
                else:
                    env = FakeEnv(tmp, inspect_text=sample_inspect(state="armed: awaiting 1TR"))
                env.stub_rcs["check-firmware"] = 2
                with mock.patch.object(UG.Upgrade, "confirm") as confirm, self.assertRaisesRegex(
                    UG.Stop, "update aurora-stub"
                ):
                    self._run(env, flags)
                confirm.assert_not_called()
                self.assertFalse(env.events or env.sfdisk_writes or env.apfuse_calls)
                self.assertFalse(env.backup_dir.exists())
                self.assertFalse(env.journal.exists())
                self.assertEqual(env.stub_calls[-1][1], "check-firmware")

    def test_board_restore_manifest_coverage(self):
        data = REPO / "macOS/scripts"
        models = json.loads((data / "supported-models.json").read_text())["supported"]
        images = json.loads((data / "restore-image-firmware.json").read_text())["images"]
        expected = {}
        for image in images:
            if f"UniversalMac_{UG.TARGET}_" not in image["url"]:
                continue
            for board in image["identities"]:
                self.assertNotIn("apple," + board, expected)
                expected["apple," + board] = (image["build"], image["url"])
        self.assertCountEqual(models, expected.keys())
        self.assertCountEqual(models, ["apple," + b for _, boards in UG.RESTORE_IMAGES.values() for b in boards])
        for model in models:
            with self.subTest(model=model), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                env.compatible.write_bytes(model.encode() + b"\0apple,arm-platform\0")
                self.assertEqual(self._run(env, ["--stage-only"])[0], 0)
                calls = [c for c in env.stub_calls if c[1] in ("check-firmware", "update-firmware")]
                self.assertEqual([c[1] for c in calls], ["check-firmware", "update-firmware"])
                build, url = expected[model]
                for cmd in calls:
                    self.assertEqual(cmd[-6:], ["--firmware", UG.TARGET, "--build", build, "--ipsw", url])

    def test_board_build_applies_to_local_media_and_cancel_needs_no_board(self):
        for board, build in (("k114s", "26B8125"), ("j804", "26B7124")):
            with self.subTest(board=board), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                env.compatible.write_bytes(f"apple,{board}\0".encode())
                self.assertEqual(self._run(env, ["--ipsw", "local.ipsw"])[0], 0)
                for cmd in env.stub_calls:
                    if cmd[1] in ("check-firmware", "update-firmware"):
                        self.assertEqual(cmd[-4:], ["--build", build, "--ipsw", "local.ipsw"])
                env.compatible.unlink()
                self.assertEqual(self._run(env, ["--cancel"])[0], 0)

    def test_missing_or_unknown_board_stops_before_confirmation(self):
        for raw in (None, b"", b"apple,unknown\0apple,j516s\0", b"\xff"):
            with self.subTest(raw=raw), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                if raw is None:
                    env.compatible.unlink()
                else:
                    env.compatible.write_bytes(raw)
                with self.assertRaisesRegex(UG.Stop, "restore image"):
                    self._run(env, [])
                self.assertFalse(env.events)
                self.assertFalse(env.backup_dir.exists())

    def test_selected_release_and_inputs_follow_the_plan_through_staging(self):
        for flags in (["--check"], ["--stage-only"], []):
            with self.subTest(flags=flags), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                opts = ["--ipsw", "local restore.ipsw", "--basesystem", "local image.dmg"]
                self.assertEqual(self._run(env, [*flags, *opts])[0], 0)
                calls = [c for c in env.stub_calls if c[1] in ("check-firmware", "update-firmware")]
                expected = ["update-firmware"] if "--check" in flags else ["check-firmware", "update-firmware"]
                self.assertEqual([c[1] for c in calls], expected)
                for cmd in calls:
                    self.assertEqual(cmd[-8:], ["--firmware", "27.2", "--build", "26B123", *opts])
                    self.assertEqual("--personalize" in cmd, cmd[1] == "update-firmware")
                    self.assertEqual("--commit" in cmd, cmd[1] == "update-firmware" and "--check" not in flags)
                if "--check" not in flags:
                    env.stub_calls.clear()
                    self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                    self.assertFalse(any(c[1] == "check-firmware" for c in env.stub_calls))

    def test_check_refuses_below_system_fw_floor(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, sys_fw="26.6.2")
            with self.assertRaises(UG.Stop) as ctx:
                self._run(env, ["--check"])
            self.assertIn("needs at least 27.2", str(ctx.exception))

    def test_ambiguous_boot_facts_stop_before_disk_discovery(self):
        for name, value, reason in [
            ("aurora,apfs-preboot-uuid", OTHER_GROUP.encode(), "conflicting apfs-preboot-uuid"),
            ("asahi,system-fw-version", b"26.6.2", "conflicting system-fw-version"),
            ("os-fw-version", b"27.2", "conflicting os-fw-version"),
            ("asahi,system-fw-version", None, "cannot read system-fw-version"),
            ("aurora,os-fw-version", b"13.5\xff", "cannot read os-fw-version"),
            ("aurora,system-fw-version", b"27_0.1", "invalid system-fw-version"),
            ("aurora,system-fw-version", b"27.2\0", "invalid system-fw-version"),
            ("aurora,os-fw-version", b"unknown", "invalid os-fw-version"),
            ("apfs-preboot-uuid", b"bad", "invalid volume group UUID"),
        ]:
            with self.subTest(name=name, value=value), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                path = env.chosen / name
                if value is None:
                    path.mkdir()
                else:
                    path.write_bytes(value + b"\0")
                with mock.patch.object(UG, "partitions", side_effect=AssertionError("disk discovery")):
                    for argv in (["--check"], [], ["--grow-stub"], ["--cancel"]):
                        with self.subTest(argv=argv), self.assertRaisesRegex(UG.Stop, reason):
                            self._run(env, argv)

    def test_matching_aliases_and_legacy_only_boot_facts(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, os_fw="13.5")
            for name, value in [
                ("apfs-preboot-uuid", VGID.lower()), ("os-fw-version", "13.5"),
                ("system-fw-version", "27.2"),
            ]:
                (env.chosen / ("asahi," + name)).write_text(value)
            self.assertEqual(self._run(env, ["--check"])[0], 0)
            for path in env.chosen.iterdir():
                if not path.name.startswith("asahi,"):
                    path.unlink()
            self.assertEqual(self._run(env, ["--check"])[0], 0)

    def test_system_fw_version_beta_and_rc_floor(self):
        for sys_fw in ("27.2.0", "27.3", "27.2.1 beta", "27.3 beta", "27.4 beta", "27.4 beta 2",
                       "27.4 beta2", "27.4 RC", "27.4 RC 2"):
            with self.subTest(allowed=sys_fw), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp, sys_fw=sys_fw)
                rc, text = self._run(env, ["--check"])
                self.assertEqual(rc, 0)
                self.assertIn(f"System firmware  {sys_fw}", text)

        for sys_fw, displayed in (
            ("27.0", "27.0"),
            ("27.2 beta", "27.2 beta"),
            ("27.2.0 beta", "27.2.0 beta"),
            ("27.2 RC", "27.2 RC"),
            ("26.3 beta2", "26.3 beta2"),
            ("15.1 beta ", "15.1 beta"),
        ):
            with self.subTest(refused=sys_fw), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp, sys_fw=sys_fw)
                with self.assertRaises(UG.Stop) as ctx:
                    self._run(env, ["--check"])
                self.assertIn(f"the system firmware is {displayed}", str(ctx.exception))
                self.assertIn(f"needs at least {UG.TARGET}", str(ctx.exception))

        # Legacy asahi,system-fw-version beta string works on its own and when matching aurora,.
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, sys_fw="27.4 beta")
            (env.chosen / "asahi,system-fw-version").write_bytes(b"27.4 beta\0")
            self.assertEqual(self._run(env, ["--check"])[0], 0)
            (env.chosen / "aurora,system-fw-version").unlink()
            self.assertEqual(self._run(env, ["--check"])[0], 0)

    def test_system_fw_version_unknown_uses_iboot1_fallback_or_diagnostics(self):
        # Unknown system-fw-version with iBoot1 meeting the 27.2 floor proceeds.
        for prop, iboot in (
            ("aurora,iboot1-version", "mBoot-20457.41.3"),
            ("aurora,iboot1-version", "mBoot-20457.61.4"),
            ("aurora,iboot1-version", "mBoot-20457.80.49.0.1"),
            ("aurora,iboot1-version", "iBoot-20457.41.3"),
            ("asahi,iboot1-version", "mBoot-20457.61.4"),
        ):
            with self.subTest(allowed=iboot, prop=prop), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp, sys_fw="unknown")
                (env.chosen / prop).write_bytes(iboot.encode() + b"\0")
                rc, text = self._run(env, ["--check"])
                self.assertEqual(rc, 0)
                self.assertIn(f"System firmware  unknown (iboot1-version: {iboot})", text)

        # Unknown system-fw-version with older iBoot1 is refused cleanly.
        for iboot in ("mBoot-20457.41.2", "mBoot-20457.40.99", "mBoot-20457.1.29",
                      "mBoot-18000.161.10", "iBoot-13822.81.10"):
            with self.subTest(older=iboot), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp, sys_fw="unknown")
                (env.chosen / "aurora,iboot1-version").write_bytes(iboot.encode() + b"\0")
                with self.assertRaises(UG.Stop) as ctx:
                    self._run(env, ["--check"])
                msg = str(ctx.exception)
                self.assertIn('system-fw-version="unknown"', msg)
                self.assertIn(f'iboot1-version="{iboot}"', msg)
                self.assertIn(f"needs at least {UG.TARGET} ({UG.TARGET_IBOOT})", msg)

        # Missing, "unknown", or unrecognized iboot1-version produces an actionable diagnostic.
        for iboot, expected_iboot in (
            (None, "missing"),
            ("unknown", "unknown"),
            ("mBoot-20457.41", "mBoot-20457.41"),
            ("custom-1.2.3", "custom-1.2.3"),
        ):
            with self.subTest(unverifiable=iboot), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp, sys_fw="unknown")
                if iboot is not None:
                    (env.chosen / "aurora,iboot1-version").write_bytes(iboot.encode() + b"\0")
                with self.assertRaises(UG.Stop) as ctx:
                    self._run(env, ["--check"])
                msg = str(ctx.exception)
                self.assertIn('system-fw-version="unknown"', msg)
                self.assertIn(f'iboot1-version="{expected_iboot}"', msg)
                self.assertIn("Stage 1 and Stage 2 aura", msg)
                self.assertIn(UG.TARGET_IBOOT, msg)

        # Cancellation must still work when system-fw-version is "unknown" without iboot1-version.
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, sys_fw="unknown")
            (env.chosen / "aurora,iboot1-version").write_bytes(b"mBoot-20457.61.4\0")
            self.assertEqual(self._run(env, ["--stage-only"])[0], 0)
            (env.chosen / "aurora,iboot1-version").unlink()
            self.assertEqual(self._run(env, ["--cancel"])[0], 0)

    def test_malformed_and_conflicting_system_fw_and_iboot1_rejected_before_discovery(self):
        cases = [
            ("aurora,system-fw-version", b"", "invalid system-fw-version"),
            ("aurora,system-fw-version", b"27.2 ", "invalid system-fw-version"),
            ("aurora,system-fw-version", b" 27.2", "invalid system-fw-version"),
            ("aurora,system-fw-version", b"27.4 beta\n", "invalid system-fw-version"),
            ("aurora,system-fw-version", b"27.4 alpha", "invalid system-fw-version"),
            ("aurora,system-fw-version", b"unknown2", "invalid system-fw-version"),
            ("aurora,system-fw-version", b"beta", "invalid system-fw-version"),
            ("aurora,os-fw-version", b"27.4 beta", "invalid os-fw-version"),
            ("asahi,system-fw-version", b"27.4 beta", "conflicting system-fw-version"),
            ("asahi,system-fw-version", b"unknown", "conflicting system-fw-version"),
            ("aurora,iboot1-version", b"", "invalid iboot1-version"),
            ("aurora,iboot1-version", b"mBoot-20457.61.4\0", "invalid iboot1-version"),
            ("aurora,iboot1-version", b"mBoot-20457.61.4\xff", "cannot read iboot1-version"),
            ("asahi,iboot1-version", None, "cannot read iboot1-version"),
        ]
        for name, value, reason in cases:
            with self.subTest(name=name, value=value), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                path = env.chosen / name
                if value is None:
                    path.mkdir()
                else:
                    path.write_bytes(value + b"\0")
                with mock.patch.object(UG, "partitions", side_effect=AssertionError("disk discovery")):
                    for argv in (["--check"], [], ["--cancel"]):
                        with self.subTest(argv=argv), self.assertRaisesRegex(UG.Stop, reason):
                            self._run(env, argv)

        # Conflicting aurora, and asahi, iboot1-version stops before disk discovery.
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, sys_fw="unknown")
            (env.chosen / "aurora,iboot1-version").write_bytes(b"mBoot-20457.61.4\0")
            (env.chosen / "asahi,iboot1-version").write_bytes(b"mBoot-18000.161.10\0")
            with mock.patch.object(UG, "partitions", side_effect=AssertionError("disk discovery")):
                for argv in (["--check"], [], ["--cancel"]):
                    with self.assertRaisesRegex(UG.Stop, "conflicting iboot1-version"):
                        self._run(env, argv)

    def test_target_iboot_matches_policy_minimum_for_target(self):
        source = (REPO / "macOS/Sources/AuroraAppleInstaller/NativeInspectionPolicySource.swift").read_text()
        match = re.search(r'#"""\n(.*?)\n\s*"""#', source, re.DOTALL)
        self.assertIsNotNone(match)
        policy = json.loads(match.group(1))
        universal = [
            entry for entry in policy["firmware"]
            if entry.get("version") == UG.TARGET and entry.get("pin", {}).get("build") == "26B123"
        ]
        self.assertEqual(len(universal), 1)
        self.assertEqual(UG.TARGET_IBOOT, universal[0]["minimumBoot"])

    def test_check_refuses_already_upgraded(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, os_fw="27.2")
            with self.assertRaises(UG.Stop) as ctx:
                self._run(env, ["--check"])
            self.assertIn("nothing to upgrade", str(ctx.exception))

    def test_upgrade_single_stub_full_flow_and_cancel(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, inspect_text=sample_inspect(state="armed: awaiting 1TR"))
            rc, text = self._run(env, [])
            self.assertEqual(rc, 0)
            # Backups created for both stub and iSCPreboot
            self.assertTrue((env.backup_dir / f"{CONTAINER}-26.6.2.img.zst").exists())
            self.assertTrue((env.backup_dir / f"{CONTAINER}-isc-26.6.2.img.zst").exists())
            # Disarm, stage, default switch to Macintosh HD, policy-retire --from-this-stub
            subs = [c[1] for c in env.stub_calls if c[1] != "inspect"]
            self.assertEqual(subs, ["check-firmware", "disarm", "update-firmware", "policy-retire"])
            retire_cmd = [c for c in env.stub_calls if c[1] == "policy-retire"][0]
            self.assertIn("--from-this-stub", retire_cmd)
            self.assertIn("--commit", retire_cmd)
            self.assertEqual(env.default_vol, "Macintosh HD")
            self.assertIn("Next steps:", text)
            self.assertIn("two Recovery visits", text)
            self.assertIn(f"aurora-upgrade --booted-from {VGID}", text)
            self.assertNotIn("always start", text)
            state = json.loads((env.backup_dir / f"{CONTAINER}-state.json").read_text())
            self.assertTrue(state["switched_default"])
            self.assertTrue(state["retired_policy"])
            self.assertEqual(state["original_default"], "Aurora")

            # Now --cancel restores policy, rolls back firmware, then restores original default
            env.stub_calls.clear()
            env.events.clear()
            rc, _ = self._run(env, ["--cancel"])
            self.assertEqual(rc, 0)
            self.assertEqual(
                env.events,
                [("stub", "policy-restore"), ("stub", "rollback"), ("bless-set", "Aurora")],
            )
            self.assertEqual(env.default_vol, "Aurora")
            self.assertFalse((env.backup_dir / f"{CONTAINER}-state.json").exists())

    def test_upgrade_aborts_when_confirmation_not_exact(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            with self.assertRaises(UG.Stop) as ctx:
                self._run(env, [], user_input="yes")
            self.assertIn("Nothing was changed", str(ctx.exception))
            self.assertFalse(env.backup_dir.exists())

    def test_retry_after_growth_preserves_earlier_backups(self):
        with tempfile.TemporaryDirectory() as tmp:
            env, _, _ = self.cramped_stub(tmp)
            env.chassis.write_bytes(b"laptop\0")
            bat = env.supply("battery", "Battery", "System").parent
            (bat / "capacity").write_text("51\n")
            cable = env.supply("usb", "USB", "System", "1")
            grow = UG.Upgrade.grow_stub
            original = env.stub_img.read_bytes()

            def stop_after_growth(upgrade):
                grow(upgrade)
                # The fake helper updates the report only. Model the changed
                # container length that a real successful resize leaves behind.
                env.stub_img.write_bytes(original + bytes(4096))
                cable.write_text("0\n")

            args = ["--grow-stub", "--grow-target-mb", "4096"]
            with mock.patch.object(UG.Upgrade, "grow_stub", stop_after_growth):
                with self.assertRaisesRegex(UG.Stop, "power adapter"):
                    self._run(env, args)
            self.assertTrue(env._grew)
            self.assertEqual(len(env.sfdisk_writes), 1)
            self.assertFalse(env.journal.exists())
            old = env.backup_dir
            saved = {p.name: p.read_bytes() for p in old.iterdir()}
            self.assertEqual(len(saved), 3)
            first = old / f"{CONTAINER}-26.6.2.img.zst"
            self.assertEqual(real_subprocess_run(
                ["zstd", "-qdc", first], capture_output=True, check=True).stdout, original)
            cable.write_text("1\n")
            with self.assertRaisesRegex(UG.Stop, "failed verification") as stopped:
                self._run(env, args)
            self.assertNotIn("remove or move", str(stopped.exception))
            self.assertIn("--backup-dir", str(stopped.exception))
            self.assertFalse(env.journal.exists())
            self.assertEqual(len(env.sfdisk_writes), 1)
            env.backup_dir = Path(tmp) / "second attempt"
            self.assertEqual(self._run(env, args)[0], 0)
            self.assertEqual(self._run(env, ["--cancel"])[0], 0)
            self.assertEqual(env.default_vol, "Aurora")
            self.assertEqual(len(env.sfdisk_writes), 1)
            self.assertEqual({p.name: p.read_bytes() for p in old.iterdir()}, saved)

    def test_upgrade_refuses_truncated_or_mismatched_reused_backup(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            env.backup_dir.mkdir()
            stub_bak = env.backup_dir / f"{CONTAINER}-26.6.2.img.zst"
            # Truncated / corrupt zstd archive
            stub_bak.write_bytes(b"\x28\xb5\x2f\xfdtruncated")
            with self.assertRaises(UG.Stop) as ctx:
                self._run(env, [])
            self.assertIn("failed verification", str(ctx.exception))
            self.assertFalse(any(c[1] == "update-firmware" for c in env.stub_calls))
            self.assertFalse(any("--set-boot" in c for c in env.bless_calls))

            # Valid zstd archive whose content does not match the device
            real_subprocess_run(
                ["zstd", "-f", "-q", "-o", str(stub_bak)],
                input=b"WRONG-DATA" * 128,
                check=True,
            )
            env.stub_calls.clear()
            with self.assertRaises(UG.Stop) as ctx:
                self._run(env, [])
            self.assertIn("failed verification", str(ctx.exception))
            self.assertFalse(any(c[1] == "update-firmware" for c in env.stub_calls))

    def test_upgrade_accepts_verified_reused_backup(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            env.backup_dir.mkdir()
            for dev, name in [
                (env.stub_img, f"{CONTAINER}-26.6.2.img.zst"),
                (env.isc_img, f"{CONTAINER}-isc-26.6.2.img.zst"),
            ]:
                with open(dev, "rb") as src, open(env.backup_dir / name, "wb") as dst:
                    real_subprocess_run(["zstd", "-q", "-c"], stdin=src, stdout=dst, check=True)
            rc, text = self._run(env, [])
            self.assertEqual(rc, 0)
            self.assertIn("verified, kept from before", text)

    def test_upgrade_default_readback_failure_restores_default_and_rolls_back(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            # Fail the first read after the switch, regardless of the
            # number of read-only checks before the NVRAM write.
            run = env.fake_run

            def fail_readback(cmd, **kwargs):
                result = run(cmd, **kwargs)
                if "--set-boot" in cmd and env.default_vol == "Macintosh HD":
                    env.get_boot_queue.append(UG.subprocess.CalledProcessError(1, ["aurora-bless", "--get-boot"]))
                return result

            env.fake_run = fail_readback
            with self.assertRaises(UG.Stop) as ctx:
                self._run(env, [])
            self.assertIn("old firmware and startup volume are back", str(ctx.exception))
            self.assertEqual(env.default_vol, "Aurora")
            self.assertEqual(
                env.events,
                [
                    ("stub", "update-firmware"),
                    ("bless-set", "Macintosh HD"),
                    ("stub", "rollback"),
                    ("bless-set", "Aurora"),
                ],
            )
            self.assertFalse((env.backup_dir / f"{CONTAINER}-state.json").exists())

    def test_cancel_instructions_preserve_the_backup_directory(self):
        for path in ("full", "stage-only", "failed restore"):
            with self.subTest(path=path), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                env.backup_dir = Path(tmp) / "Owner's backup files"
                if path == "failed restore":
                    env.stub_rcs["policy-retire"] = 1
                    env.set_boot_fail_on.add("Aurora")
                    with self.assertRaises(UG.Stop) as exc:
                        self._run(env, [])
                    command = str(exc.exception).split("Run `")[1].split("`")[0]
                    env.set_boot_fail_on.clear()
                    env.stub_rcs.clear()
                else:
                    _, output = self._run(env, ["--stage-only"] if path == "stage-only" else [])
                    command = next(line for line in output.splitlines() if "sudo aurora-upgrade --cancel" in line)
                argv = shlex.split(command)
                self.assertEqual(argv, ["sudo", "aurora-upgrade", "--cancel", "--backup-dir", str(env.backup_dir)])
                # A fresh shell only knows the directory in the printed command.
                env.backup_dir = Path(tmp) / "other"
                self.assertEqual(self._run(env, argv[2:])[0], 0)
                self.assertEqual(env.default_vol, "Aurora")

    def test_cancel_command_keeps_custom_helpers_and_resolves_relative_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            with mock.patch.object(UG.Upgrade, "cancel", lambda u: u.cancel_command()):
                cmd, _ = self._run(env, ["--cancel", "--backup-dir", "saved state", "--aurora-bless",
                                         "./tools/my bless"])
            self.assertEqual(shlex.split(cmd), ["sudo", "aurora-upgrade", "--cancel",
                                                "--backup-dir", os.path.join(os.getcwd(), "saved state"),
                                                "--aurora-bless", os.path.join(os.getcwd(), "./tools/my bless")])

    def test_one_writer_across_directories_before_inspection(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            path = env.tmp / "writer.lock"
            with path.open("wb") as holder:
                fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)
                for mode in ([], ["--stage-only"], ["--grow-stub"], ["--cancel"]):
                    with self.subTest(mode=mode), self.assertRaisesRegex(UG.Stop, "already running"):
                        self._run(env, [*mode, "--backup-dir", str(env.tmp / "other")])
                self.assertEqual(env.stub_calls, [])
                self.assertEqual(env.events, [])
                self.assertFalse((env.tmp / "other").exists())
            inode = path.stat().st_ino
            self.assertEqual(self._run(env, ["--stage-only"])[0], 0)
            self.assertEqual(self._run(env, ["--cancel"])[0], 0)
            self.assertEqual(path.stat().st_ino, inode)

    def test_writer_lock_is_held_by_modifying_helpers(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            path = env.tmp / "writer.lock"
            run = env.fake_run
            protected = []

            def check(cmd, **kw):
                if "--commit" in cmd or "--set-boot" in cmd or cmd[0] == "zstd":
                    fd, = kw["pass_fds"]
                    self.assertEqual(os.fstat(fd).st_ino, path.stat().st_ino)
                    with path.open("rb") as contender, self.assertRaises(BlockingIOError):
                        fcntl.flock(contender, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    protected.append(cmd[1])
                return run(cmd, **kw)

            env.fake_run = check
            self.assertEqual(self._run(env, ["--check"])[0], 0)
            self.assertFalse(path.exists())
            self.assertEqual(self._run(env, [])[0], 0)
            self.assertEqual(self._run(env, ["--cancel"])[0], 0)
            self.assertEqual(protected, ["-q", "-q", "update-firmware", "--set-boot", "policy-retire",
                                         "policy-restore", "rollback", "--set-boot"])

    def test_writer_lock_failure_stops_before_inspection_and_releases_on_interrupt(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            path = env.tmp / "writer.lock"
            path.mkdir()
            with self.assertRaisesRegex(UG.Stop, "upgrade lock"):
                self._run(env, [])
            self.assertEqual(env.stub_calls, [])
            path.rmdir()
            with mock.patch.object(UG.Upgrade, "confirm", side_effect=KeyboardInterrupt):
                with self.assertRaises(KeyboardInterrupt):
                    self._run(env, [])
            self.assertFalse(env.backup_dir.exists())
            self.assertEqual(self._run(env, ["--stage-only"])[0], 0)

    def test_new_directory_cannot_hide_pending_startup_restore(self):
        for stop in ("automatic", "cancel", "rollback reply", "selection reply"):
            with self.subTest(stop=stop), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                if stop == "automatic":
                    env.stub_rcs["policy-retire"] = 1
                else:
                    self._run(env, [])
                if stop in ("automatic", "cancel"):
                    env.set_boot_fail_on.add("Aurora")
                run = env.fake_run

                def interrupt(cmd, **kw):
                    result = run(cmd, **kw)
                    if ((stop == "rollback reply" and cmd[1] == "rollback")
                            or (stop == "selection reply" and "--set-boot" in cmd)):
                        raise KeyboardInterrupt
                    return result

                error = KeyboardInterrupt if stop.endswith("reply") else UG.Stop
                with mock.patch.object(env, "fake_run", interrupt), self.assertRaises(error):
                    self._run(env, [] if stop == "automatic" else ["--cancel"])
                self.assertFalse(env.journal.exists())
                state = env.backup_dir / f"{CONTAINER}-state.json"
                before = state.read_bytes()
                env.stub_rcs.clear()
                env.set_boot_fail_on.clear()
                env.events.clear()
                if env.default_vol != "Aurora":
                    env.volumes = "1) *Macintosh HD\n2) Aurora\n"
                other = Path(tmp) / "second directory"
                for flags in (["--check"], ["--stage-only"], ["--grow-stub"], []):
                    with self.assertRaisesRegex(UG.Stop, "previous upgrade"):
                        self._run(env, [*flags, "--backup-dir", str(other)])
                    self.assertFalse(other.exists())
                    self.assertEqual(env.events, [])
                    self.assertEqual(state.read_bytes(), before)
                # A stale copy in a different directory cannot finish the original restore.
                other.mkdir()
                (other / state.name).write_bytes(before)
                with self.assertRaisesRegex(UG.Stop, "previous upgrade"):
                    self._run(env, ["--cancel", "--backup-dir", str(other)])
                self.assertEqual(env.events, [])
                self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                self.assertEqual(env.events, [] if stop == "selection reply" else [("bless-set", "Aurora")])
                self.assertFalse(state.exists())
                env.volumes = "1) Macintosh HD\n2) *Aurora\n"
                self.assertEqual(self._run(env, ["--check"])[0], 0)

    def test_restore_marker_survives_missing_backup_and_sync_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            self._run(env, [])
            marker = Path(tmp) / f"{CONTAINER}.startup-restore"
            state = env.backup_dir / f"{CONTAINER}-state.json"
            sync = UG.Upgrade.sync_directory

            def fail_marker(directory):
                if Path(directory) == Path(tmp):
                    raise OSError("directory sync failed")
                sync(directory)

            env.events.clear()
            with mock.patch.object(UG.Upgrade, "sync_directory", side_effect=fail_marker):
                with self.assertRaisesRegex(UG.Stop, "Cannot record pending"):
                    self._run(env, ["--cancel"])
            self.assertEqual(env.events, [("stub", "policy-restore")])
            self.assertTrue(env.journal.exists())
            self.assertEqual(marker.readlink(), state.resolve())
            env.events.clear()
            saved = env.backup_dir.rename(Path(tmp) / "off line")
            with self.assertRaisesRegex(UG.Stop, "previous upgrade"):
                self._run(env, ["--check"])
            self.assertEqual(env.events, [])
            saved.rename(env.backup_dir)
            alias = Path(tmp) / "same directory"
            alias.symlink_to(env.backup_dir)
            self.assertEqual(self._run(env, ["--cancel", "--backup-dir", str(alias)])[0], 0)
            self.assertFalse(marker.is_symlink())
            self.assertFalse(state.exists())

    def test_restore_marker_never_replaces_another_entry(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            self._run(env, [])
            marker = Path(tmp) / f"{CONTAINER}.startup-restore"
            marker.write_bytes(b"unknown")
            env.events.clear()
            with self.assertRaisesRegex(UG.Stop, "Cannot check for a previous upgrade"):
                self._run(env, ["--cancel"])
            self.assertEqual(env.events, [])
            self.assertEqual(marker.read_bytes(), b"unknown")
            self.assertTrue(env.journal.exists())

    def test_new_upgrade_preserves_unfinished_default_restore(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, stub_rcs={"policy-retire": 1})
            env.set_boot_fail_on.add("Aurora")
            with self.assertRaisesRegex(UG.Stop, "recovery state kept"):
                self._run(env, [])
            state = env.backup_dir / f"{CONTAINER}-state.json"
            before = state.read_bytes()
            env.stub_rcs.clear()
            env.events.clear()
            for args in (["--check"], ["--stage-only"], ["--grow-stub"], []):
                with self.subTest(args=args), self.assertRaisesRegex(UG.Stop, "previous upgrade"):
                    self._run(env, args)
                self.assertEqual(env.events, [])
                self.assertEqual(state.read_bytes(), before)
                self.assertEqual(env.default_vol, "Macintosh HD")

    def test_retry_after_verified_rollback_never_repeats_an_undo(self):
        for case in ("reply lost", "write failed", "another journal", "policy changed", "default changed"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                self._run(env, [])
                if case == "reply lost":
                    run = env.fake_run

                    def lose_reply(cmd, **kw):
                        result = run(cmd, **kw)
                        if "--set-boot" in cmd:
                            raise KeyboardInterrupt
                        return result

                    with mock.patch.object(env, "fake_run", lose_reply), self.assertRaises(KeyboardInterrupt):
                        self._run(env, ["--cancel"])
                    self.assertEqual(env.default_vol, "Aurora")
                else:
                    env.set_boot_fail_on.add("Aurora")
                    with self.assertRaises(UG.Stop):
                        self._run(env, ["--cancel"])
                state = env.backup_dir / f"{CONTAINER}-state.json"
                before = state.read_bytes()
                env.set_boot_fail_on.clear()
                env.events.clear()
                if case == "default changed":
                    env.get_boot_queue = ["Macintosh HD", "Third volume"]
                elif case == "another journal":
                    env.journal.write_bytes(b"later upgrade")
                    env.rollback_report = env.rollback_report.replace("no update in progress", "pending")
                elif case == "policy changed":
                    env.policy_tree = policy_tree(content="b")
                if case in ("another journal", "policy changed", "default changed"):
                    with self.assertRaises(UG.Stop):
                        self._run(env, ["--cancel"])
                    self.assertEqual(state.read_bytes(), before)
                    self.assertEqual(env.default_vol, "Macintosh HD")
                    if case == "another journal":
                        self.assertTrue(env.journal.exists())
                        self.assertEqual(env.journal.read_bytes(), b"later upgrade")
                else:
                    self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                    self.assertEqual(env.default_vol, "Aurora")
                    self.assertFalse(state.exists())
                self.assertEqual(env.events, [("bless-set", "Aurora")] if case == "write failed" else [])

    def test_upgrade_failed_default_restore_keeps_state_and_reports_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, stub_rcs={"policy-retire": 1})
            env.set_boot_fail_on.add("Aurora")
            with self.assertRaises(UG.Stop) as ctx:
                self._run(env, [])
            msg = str(ctx.exception)
            self.assertIn("cannot confirm that default startup volume", msg)
            self.assertIn("Do not restart", msg)
            self.assertIn("recovery state kept", msg)
            self.assertNotIn("startup volume are back", msg)
            self.assertEqual(env.default_vol, "Macintosh HD")
            state = json.loads((env.backup_dir / f"{CONTAINER}-state.json").read_text())
            self.assertTrue(state["switched_default"])
            self.assertFalse(state["retired_policy"])
            self.assertEqual(state["original_default"], "Aurora")

            # Retrying --cancel once aurora-bless works completes the restore
            env.set_boot_fail_on.clear()
            env.stub_rcs.clear()
            rc, _ = self._run(env, ["--cancel"])
            self.assertEqual(rc, 0)
            self.assertEqual(env.default_vol, "Aurora")
            self.assertFalse((env.backup_dir / f"{CONTAINER}-state.json").exists())

    def test_upgrade_prepare_rollback_failure_keeps_fallback_selected(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, stub_rcs={"policy-retire": 1, "rollback": 1})
            with self.assertRaises(UG.Stop) as ctx:
                self._run(env, [])
            msg = str(ctx.exception)
            self.assertIn("Cannot confirm whether the old firmware was restored", msg)
            self.assertIn("Do not restart", msg)
            self.assertIn("journal if present", msg)
            self.assertEqual(env.default_vol, "Macintosh HD")
            self.assertTrue((env.backup_dir / f"{CONTAINER}-state.json").exists())

    def test_cancel_recovers_on_each_side_of_both_policy_renames(self):
        for command in ("policy-retire", "policy-restore"):
            for when in ("before", "after"):
                with self.subTest(command=command, when=when), tempfile.TemporaryDirectory() as tmp:
                    env = FakeEnv(tmp)
                    if command == "policy-restore":
                        self._run(env, [])
                    env.interrupt = command, when
                    with self.assertRaises(KeyboardInterrupt):
                        self._run(env, [] if command == "policy-retire" else ["--cancel"])
                    self.assertEqual(env.default_vol, "Macintosh HD")
                    saved = env.policy_tree == policy_tree(retired=True)
                    env.interrupt = None
                    env.events.clear()
                    self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                    expected = [("stub", "policy-restore")] if saved else []
                    self.assertEqual(env.events, expected + [("stub", "rollback"), ("bless-set", "Aurora")])
                    self.assertEqual(env.policy_tree, policy_tree())
                    self.assertFalse((env.backup_dir / f"{CONTAINER}-state.json").exists())

    def test_cancel_keeps_fallback_when_retirement_is_uncertain(self):
        for change in ("both", "missing", "different", "unreadable", "journal", "default", "sibling"):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                env.interrupt = "policy-retire", "after"
                with self.assertRaises(KeyboardInterrupt):
                    self._run(env, [])
                env.interrupt = None
                env.events.clear()
                if change == "both":
                    env.policy_tree += policy_tree(content="b")
                elif change == "missing":
                    env.policy_tree = ""
                elif change == "different":
                    env.policy_tree = policy_tree(retired=True, content="b")
                elif change == "unreadable":
                    env.policy_tree = env.policy_tree.replace("a" * 64, "unreadable")
                elif change == "journal":
                    env.journal.write_bytes(b"later update")
                elif change == "default":
                    env.default_vol = "Third volume"
                else:
                    env.policy_tree += policy_tree("11111111-1111-1111-1111-111111111111")
                state = env.backup_dir / f"{CONTAINER}-state.json"
                previous = state.read_bytes()
                with self.assertRaises(UG.Stop):
                    self._run(env, ["--cancel"])
                self.assertEqual(env.events, [])
                self.assertEqual(state.read_bytes(), previous)

    def test_saved_target_policy_stops_before_growth_or_backup(self):
        for args in (["--check"], ["--stage-only"], ["--grow-stub"], []):
            for saved in (policy_tree(retired=True), policy_tree(retired=True).splitlines(True)[0]):
                with self.subTest(args=args, saved=saved), tempfile.TemporaryDirectory() as tmp:
                    env = FakeEnv(tmp)
                    env.policy_tree += saved
                    with self.assertRaisesRegex(UG.Stop, "saved startup policy"):
                        self._run(env, args)
                    self.assertEqual(env.events, [])
                    self.assertEqual(env.bless_calls, [])
                    self.assertFalse(env.backup_dir.exists())

    def test_external_retirement_between_check_and_prepare_is_not_ours_to_restore(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            run = env.fake_run

            def external_retire(cmd, **kw):
                result = run(cmd, **kw)
                if cmd[1] == "--set-boot":
                    env.policy_tree = policy_tree(retired=True)
                return result

            env.fake_run = external_retire
            with self.assertRaisesRegex(UG.Stop, "Another operation"):
                self._run(env, [])
            with self.assertRaisesRegex(UG.Stop, "Another operation"):
                self._run(env, ["--cancel"])
            self.assertEqual(env.events, [("stub", "update-firmware"), ("bless-set", "Macintosh HD")])
            self.assertEqual(env.default_vol, "Macintosh HD")

    def test_unidentified_startup_volume_preserves_journal_guidance(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            env.inspections[str(env.stub_img)] = subprocess_result(1, "")
            env.journal.write_bytes(b"\xff")
            for mode in (["--check"], ["--cancel"]):
                with self.assertRaisesRegex(UG.Stop, "Keep any upgrade record, journal and backups") as error:
                    self._run(env, mode)
                self.assertIn("aurora-stub inspect", str(error.exception))
                self.assertNotIn("--cancel", str(error.exception))
                self.assertEqual(env.journal.read_bytes(), b"\xff")
                self.assertEqual(env.events, [])

    def test_failed_status_does_not_send_user_back_to_incompatible_helper(self):
        for mode in (["--check"], [], ["--cancel"]):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                record = env.tmp / f"{CONTAINER}.upgrade-state.json"
                record.write_bytes(b'{"policy_mode":"newer"}')
                env.journal.write_bytes(b"pending step")
                original = env.fake_run

                def report(cmd, **kwargs):
                    if cmd[1] != "upgrade-stub":
                        return original(cmd, **kwargs)
                    self.assertEqual(cmd[2], "--status")
                    self.assertTrue(kwargs["capture_output"])
                    result = subprocess_result(
                        1, "journal: the last step was interrupted; a run with --commit settles it\n"
                    )
                    result.stderr = "unsupported policy mode"
                    return result

                env.fake_run = report
                with self.assertRaises(UG.Stop) as error:
                    self._run(env, mode)
                message = str(error.exception)
                self.assertIn(str(record), message)
                self.assertIn("journal reports an interrupted step", message)
                self.assertIn("helper that started", message)
                self.assertIn("compatible newer", message)
                self.assertIn("Do not restart or roll back", message)
                self.assertNotIn("sudo aurora-stub", message)
                self.assertNotIn("--commit", message)
                self.assertNotIn("--cancel", message)
                self.assertEqual(record.read_bytes(), b'{"policy_mode":"newer"}')
                self.assertEqual(env.journal.read_bytes(), b"pending step")
                self.assertFalse(env.backup_dir.exists())
                self.assertEqual(env.events, [])

    def test_unified_upgrade_owns_the_journal_until_finalized(self):
        for mode in ([], ["--check"], ["--stage-only"], ["--cancel"]):
            for case in ("preflight", "backed-up", "staged", "policy-reset", "policy-commit-ambiguous",
                         "ready-for-recovery", "closing", "unreadable", "unknown-helper",
                         "warning", "ambiguous", "missing-flags", "bad-flags", "duplicate", "wrong-path"):
                with self.subTest(mode=mode, case=case), tempfile.TemporaryDirectory() as tmp:
                    env = FakeEnv(tmp)
                    record = env.tmp / f"{CONTAINER}.upgrade-state.json"
                    record.write_text("record")
                    if case == "staged":
                        env.journal.write_bytes(b"staged")
                    original = env.fake_run
                    seen = []

                    def report(cmd, **kwargs):
                        if cmd[1] != "upgrade-stub":
                            return original(cmd, **kwargs)
                        self.assertEqual(cmd, ["aurora-stub", "upgrade-stub", "--status",
                                               "--device", str(env.stub_img), "--container-uuid",
                                               CONTAINER, "--isc", str(env.isc_img)])
                        seen.append(cmd)
                        if case == "unreadable":
                            raise OSError("unavailable")
                        path = "other" if case == "wrong-path" else record
                        phase = case if case in ("preflight", "backed-up", "staged", "policy-reset",
                                                 "policy-commit-ambiguous", "ready-for-recovery",
                                                 "closing") else "finalized"
                        text = f"  upgrade state:   {phase} ({path})\n"
                        if case == "duplicate":
                            text += f"  upgrade state:   closing ({path})\n"
                        if case == "warning":
                            text += "  ACTION REQUIRED: Check policy status.\n"
                        if case == "bad-flags":
                            text += "  saved flags:     unknown, ambiguous=NO\n"
                        elif case != "missing-flags":
                            ambiguous = "yes" if case == "ambiguous" else "NO"
                            text += ("  saved flags:     retired=yes, commit_sent=yes, "
                                     f"committed=yes, ambiguous={ambiguous}\n")
                        return subprocess_result(2 if case == "unknown-helper" else 0, text)

                    env.fake_run = report
                    with mock.patch.object(UG.Upgrade, "confirm") as confirm:
                        with self.assertRaisesRegex(UG.Stop, "upgrade-stub --status") as error:
                            self._run(env, mode)
                        if case in ("unknown-helper", "unreadable"):
                            self.assertNotIn("sudo aurora-stub", str(error.exception))
                            self.assertNotIn("interrupted step", str(error.exception))
                        elif case == "preflight":
                            self.assertIn("sudo aurora-stub upgrade-stub --status", str(error.exception))
                        confirm.assert_not_called()
                    self.assertEqual(len(seen), 1)
                    self.assertEqual(record.read_text(), "record")
                    self.assertEqual(env.events, [])
                    self.assertFalse(env.backup_dir.exists())
                    if case == "staged":
                        self.assertEqual(env.journal.read_bytes(), b"staged")

    def test_unified_record_appearing_during_prompt_or_backup(self):
        for hook in ("confirm", "backup"):
            with self.subTest(hook=hook), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                record = env.tmp / f"{CONTAINER}.upgrade-state.json"
                with mock.patch.object(UG.Upgrade, hook, side_effect=lambda: record.mkdir()):
                    with self.assertRaisesRegex(UG.Stop, "upgrade-stub --status"):
                        self._run(env, [])
                self.assertFalse(env.backup_dir.exists())
                self.assertEqual(env.events, [])

    def test_unified_record_appearing_during_growth_keeps_the_backups(self):
        with tempfile.TemporaryDirectory() as tmp:
            env, _, _ = self.cramped_stub(tmp)
            record = env.tmp / f"{CONTAINER}.upgrade-state.json"
            with mock.patch.object(UG.Upgrade, "grow_stub", side_effect=lambda: record.mkdir()):
                with self.assertRaisesRegex(UG.Stop, "upgrade-stub --status"):
                    self._run(env, ["--grow-stub", "--grow-target-mb", "4096"])
            self.assertTrue(env.backup_dir.exists())
            self.assertTrue(record.is_dir())
            self.assertFalse(env.journal.exists())
            self.assertEqual(env.events, [])

    def test_legacy_cancel_keeps_unified_history(self):
        for case in ("sibling", "done", "conflict"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                self._run(env, [])
                env.events.clear()
                container = OTHER_GROUP if case == "sibling" else CONTAINER
                record = env.tmp / f"{container}.upgrade-state.json"
                record.write_text("record")
                state = env.backup_dir / f"{CONTAINER}-state.json"
                before = state.read_bytes(), env.journal.read_bytes()
                original = env.fake_run

                def report(cmd, **kwargs):
                    if cmd[1] != "upgrade-stub":
                        return original(cmd, **kwargs)
                    self.assertNotEqual(case, "sibling")
                    phase = "closing" if case == "conflict" else "finalized"
                    return subprocess_result(0, f"  upgrade state:   {phase} ({record})\n"
                                             "  saved flags:     retired=yes, commit_sent=NO, "
                                             "committed=NO, ambiguous=NO\n")

                env.fake_run = report
                if case == "conflict":
                    with self.assertRaisesRegex(UG.Stop, "upgrade-stub --status"):
                        self._run(env, ["--cancel"])
                    self.assertEqual(before, (state.read_bytes(), env.journal.read_bytes()))
                    self.assertEqual(env.events, [])
                else:
                    self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                    self.assertFalse(state.exists())
                    self.assertIn(("stub", "rollback"), env.events)
                self.assertEqual(record.read_text(), "record")

    def test_cancel_requires_the_staging_directory_even_after_growth(self):
        for flags in ([], ["--stage-only"]):
            with self.subTest(flags=flags), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                old = env.backup_dir
                old.mkdir()
                saved = old / f"{CONTAINER}-gpt-before-grow.sfdisk"
                saved.write_bytes(b"before growth")
                env.backup_dir = Path(tmp) / "after growth"
                self._run(env, flags)
                state = env.backup_dir / f"{CONTAINER}-state.json"
                before = state.read_bytes(), env.journal.read_bytes(), env.default_vol, env.policy_tree
                env.events.clear()
                with self.assertRaisesRegex(UG.Stop, "original --backup-dir"):
                    self._run(env, ["--cancel", "--backup-dir", str(old)])
                self.assertEqual(env.events, [])
                self.assertEqual(before, (state.read_bytes(), env.journal.read_bytes(),
                                          env.default_vol, env.policy_tree))
                self.assertEqual(saved.read_bytes(), b"before growth")
                self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                self.assertEqual(env.default_vol, "Aurora")
                self.assertFalse(state.exists())

    def test_cancel_refuses_unusable_records_before_rollback(self):
        for text in ("", "{}", "null", "[]", "{", '{"container": "other"}',
                     json.dumps({"container": CONTAINER})):
            with self.subTest(text=text), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                self._run(env, ["--stage-only"])
                state = env.backup_dir / f"{CONTAINER}-state.json"
                state.write_text(text)
                env.events.clear()
                with self.assertRaisesRegex(UG.Stop, "recovery record"):
                    self._run(env, ["--cancel"])
                self.assertEqual(env.events, [])
                self.assertEqual(state.read_text(), text)
                self.assertEqual(env.journal.read_bytes(), env.staged_journal)

    def test_cancel_rejects_inconsistent_staging_records(self):
        for changes in ({"container": "other"}, {"name": "other"}, {"switched_default": "no"},
                        {"group": "other"}, {"source_firmware": "other"}, {"source_build": None},
                        {"source_build": ""}, {"source_build": "25G83 "}, {"stage_only": True},
                        {"original_default": None}, {"fallback": ""}, {"retired_policy": 1}):
            with self.subTest(changes=changes), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                self._run(env, [])
                path = env.backup_dir / f"{CONTAINER}-state.json"
                path.write_text(json.dumps(json.loads(path.read_text()) | changes))
                before = path.read_bytes(), env.journal.read_bytes(), env.default_vol, env.policy_tree
                env.events.clear()
                with self.assertRaisesRegex(UG.Stop, "recovery record"):
                    self._run(env, ["--cancel"])
                self.assertEqual(env.events, [])
                self.assertEqual(before, (path.read_bytes(), env.journal.read_bytes(),
                                          env.default_vol, env.policy_tree))

    def test_legacy_state_still_cancels_before_recovery(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            self._run(env, [])
            path = env.backup_dir / f"{CONTAINER}-state.json"
            state = json.loads(path.read_text())
            for key in ("policy_action", "policy_digest", "journal_digest", "group", "source_firmware", "source_build"):
                state.pop(key, None)
            path.write_text(json.dumps(state))
            env.events.clear()
            self.assertEqual(self._run(env, ["--cancel"])[0], 0)
            self.assertEqual(env.events, [("stub", "policy-restore"), ("stub", "rollback"),
                                         ("bless-set", "Aurora")])

    def test_sibling_saved_policy_does_not_block_target(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            env.policy_tree += policy_tree("11111111-1111-1111-1111-111111111111", retired=True)
            self.assertEqual(self._run(env, ["--check"])[0], 0)

    def test_prepare_failure_keeps_fallback_if_rollback_readback_is_incomplete(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, stub_rcs={"policy-retire": 1})
            env.rollback_report = env.rollback_report.split("Recovery:")[0]
            with self.assertRaisesRegex(UG.Stop, "Cannot verify the original firmware"):
                self._run(env, [])
            self.assertEqual(env.default_vol, "Macintosh HD")
            self.assertTrue((env.backup_dir / f"{CONTAINER}-state.json").exists())

    def test_cancel_after_interrupted_rollback_checks_the_restored_generation(self):
        for change in ("new firmware", "active", "ticket", "recovery", "unfinished", "inspect", "policy", "default"):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                self._run(env, [])
                env.stub_rcs["rollback"] = 1
                with self.assertRaises(UG.Stop):
                    self._run(env, ["--cancel"])
                self.assertEqual(env.policy_tree, policy_tree())
                state = env.backup_dir / f"{CONTAINER}-state.json"
                saved = state.read_bytes()
                env.stub_rcs.clear()
                env.journal.unlink()
                env.events.clear()
                # The helper returns success for an empty journal, even if the
                # original boot objects were never restored.
                bad = {
                    "new firmware": ("26.6.2", "27.2"),
                    "active": ("boot/active: yes", "boot/active: NO"),
                    "ticket": ("ticket: yes", "ticket: NO"),
                    "recovery": ("same as Preboot", "DIFFERS from Preboot"),
                    "unfinished": ("no update in progress", "pending"),
                }
                if change in bad:
                    env.rollback_report = env.rollback_report.replace(*bad[change], 1)
                elif change == "inspect":
                    env.stub_rcs["readback"] = 1
                elif change == "policy":
                    env.policy_tree = policy_tree(content="b")
                elif change == "default":
                    env.default_vol = "Third volume"
                before = env.default_vol
                with self.assertRaises(UG.Stop):
                    self._run(env, ["--cancel"])
                self.assertEqual(env.default_vol, before)
                self.assertEqual(state.read_bytes(), saved)
                self.assertFalse(any(e[0] == "bless-set" for e in env.events))

    def test_cancel_checks_each_generation_before_restoring_default(self):
        # Newer helpers report every generation. Counting two positive
        # answers across the entire listing can combine unrelated policies.
        for case in ("split", "wrong role", "wrong name", "mismatch", "both valid"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                self._run(env, [])
                env.events.clear()
                report = env.rollback_report
                start = report.index("  boot policy")
                end = report.index("journal ")
                pair = report[start:end]
                boot, recovery = pair.split("  recovery policy ")
                recovery = "  recovery policy " + recovery
                other = pair.replace("1111111111111111", "2222222222222222")
                if case == "wrong role":
                    policies = boot + boot
                elif case == "wrong name":
                    policies = boot + recovery.replace("1111111111111111", "2222222222222222")
                else:
                    first = "  generation 1111111111111111…:\n"
                    second = "  generation 2222222222222222…:\n"
                    if case == "split":
                        pair = boot + "  recovery: none\n"
                        other = "  boot: none\n" + other[other.index("  recovery policy "):]
                    if case == "mismatch":
                        other = other.replace(": yes", ": NO")
                    policies = first + pair + second + other
                env.rollback_report = report[:start] + policies + report[end:]
                if case == "both valid":
                    self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                    self.assertEqual(env.default_vol, "Aurora")
                else:
                    with self.assertRaisesRegex(UG.Stop, "Cannot verify the original firmware"):
                        self._run(env, ["--cancel"])
                    self.assertEqual(env.default_vol, "Macintosh HD")
                    self.assertTrue((env.backup_dir / f"{CONTAINER}-state.json").exists())

    def test_cancel_only_resumes_the_original_rollback(self):
        header = f"aurora-stub journal 1\ncontainer\t{CONTAINER}\n"
        first = (f"step\tbundle\tPreboot\t{VGID}\t11\n"
                 "op\tmkdir\tRestore.next\nop\twrite\tRestore.next/file\t5\t" + "a" * 64 + "\t644\n")
        last = f"step\tswap\tSystem\t{VGID}\t12\nop\trename\told\tnew\n"
        staged = header + first + last
        remaining = header + first
        undo = f"step\tundo bundle\tPreboot\t{VGID}\tpending\nop\tremove\tRestore.next\t2\n"
        swap = f"step\tundo swap\tSystem\t{VGID}\tpending\nop\trename\tnew\told\n"
        for label, journal, allowed in (
            ("full", staged, True),
            ("shorter", remaining, True),
            ("pending rename", staged + swap, True),
            ("pending removal", remaining + undo, True),
            ("later update", header + last, False),
            ("different checkpoint", remaining.replace("\t11\n", "\t21\n"), False),
            ("partial step", remaining.split("op\twrite")[0], False),
            ("changed operation", remaining.replace("file", "other"), False),
            ("wrong volume", remaining + undo.replace(VGID, CONTAINER), False),
            ("wrong inverse", staged + swap.replace("new\told", "old\tnew"), False),
            ("extra operation", remaining + undo + "op\tremove\tother\t1\n", False),
            ("empty", "", False),
        ):
            with self.subTest(label=label), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                env.staged_journal = staged.encode()
                self._run(env, [])
                env.stub_rcs["rollback"] = 1
                with self.assertRaises(UG.Stop):
                    self._run(env, ["--cancel"])
                state = env.backup_dir / f"{CONTAINER}-state.json"
                saved = state.read_bytes()
                self.assertNotIn(b"Restore.next", saved)
                env.stub_rcs.clear()
                env.events.clear()
                env.journal.write_bytes(journal.encode())
                if allowed:
                    self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                    self.assertEqual(env.events, [("stub", "rollback"), ("bless-set", "Aurora")])
                else:
                    with self.assertRaises(UG.Stop):
                        self._run(env, ["--cancel"])
                    self.assertEqual(env.events, [])
                    self.assertEqual(env.default_vol, "Macintosh HD")
                    self.assertEqual(state.read_bytes(), saved)
                    self.assertEqual(env.journal.read_bytes(), journal.encode())

    def test_cancel_requires_a_bootable_enrolled_stage1(self):
        for text, replacement in (
            ("state: installed", "state: NOT BOOTABLE: no enrolled Stage 1"),
            ("state: installed", "state: incomplete: missing Recovery app"),
            ("state: installed", "state: INCONSISTENT"),
            ("state: installed", ""),
            (ENROLLED, "  enrolled Stage 1: none"),
            ("bound to its manifest: yes", "bound to its manifest: NO"),
            ("coih names the enrolled object: yes", "coih names the enrolled object: NO"),
            ("the enrolled object carries that manifest: yes", ""),
        ):
            with self.subTest(text=text, replacement=replacement), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                self._run(env, [])
                env.rollback_report = env.rollback_report.replace(text, replacement)
                with self.assertRaisesRegex(UG.Stop, "Cannot verify"):
                    self._run(env, ["--cancel"])
                self.assertEqual(env.default_vol, "Macintosh HD")
                self.assertTrue((env.backup_dir / f"{CONTAINER}-state.json").exists())

    def test_cancel_after_lost_final_undo_reply_accepts_restored_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            self._run(env, [])
            env.stub_rcs["rollback"] = 1
            with self.assertRaises(UG.Stop):
                self._run(env, ["--cancel"])
            env.journal.unlink()
            env.stub_rcs.clear()
            env.events.clear()
            self.assertEqual(self._run(env, ["--cancel"])[0], 0)
            self.assertEqual(env.events, [("bless-set", "Aurora")])
            self.assertFalse((env.backup_dir / f"{CONTAINER}-state.json").exists())

    def test_cancel_rollback_failure_keeps_fallback_selected_and_state(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            rc, _ = self._run(env, [])
            self.assertEqual(rc, 0)
            self.assertEqual(env.default_vol, "Macintosh HD")

            env.stub_rcs["rollback"] = 1
            env.events.clear()
            with self.assertRaises(UG.Stop) as ctx:
                self._run(env, ["--cancel"])
            self.assertIn("keeping the current default startup volume", str(ctx.exception))
            self.assertEqual(env.default_vol, "Macintosh HD")
            self.assertEqual(env.events, [("stub", "policy-restore"), ("stub", "rollback")])
            state = json.loads((env.backup_dir / f"{CONTAINER}-state.json").read_text())
            self.assertTrue(state["switched_default"])
            self.assertFalse(state["retired_policy"])

    def test_upgrade_retire_failure_restores_default_and_rolls_back(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp, stub_rcs={"policy-retire": 1})
            with self.assertRaises(UG.Stop) as ctx:
                self._run(env, [])
            self.assertIn("old firmware and startup volume are back", str(ctx.exception))
            self.assertEqual(env.default_vol, "Aurora")
            self.assertEqual(
                env.events,
                [
                    ("stub", "update-firmware"),
                    ("bless-set", "Macintosh HD"),
                    ("stub", "policy-retire"),
                    ("stub", "rollback"),
                    ("bless-set", "Aurora"),
                ],
            )
            self.assertFalse((env.backup_dir / f"{CONTAINER}-state.json").exists())

    def test_failed_stage_without_journal_verifies_before_reporting_restoration(self):
        for args in ([], ["--stage-only"]):
            for change in ("none", "binding", "enrollment", "status", "version", "build", "duplicate"):
                with self.subTest(args=args, change=change), tempfile.TemporaryDirectory() as tmp:
                    env = FakeEnv(tmp, stub_rcs={"update-firmware": 1})
                    state = env.backup_dir / f"{CONTAINER}-state.json"
                    if change == "binding":
                        env.rollback_report = env.rollback_report.replace("boot/active: yes", "boot/active: NO")
                    elif change == "enrollment":
                        env.rollback_report = env.rollback_report.replace(ENROLLED, "  enrolled Stage 1: none")
                    elif change == "status":
                        env.stub_rcs["readback"] = 1
                    elif change == "build":
                        env.rollback_report = env.rollback_report.replace("25G83", "25G84")
                    elif change == "duplicate":
                        env.rollback_report += "\n  version:         26.6.2 (25G84)"
                    elif change == "version":
                        env.rollback_report = env.rollback_report.replace("26.6.2", "27.2")
                    with self.assertRaises(UG.Stop) as exc:
                        self._run(env, args)
                    self.assertEqual("old firmware is back" in str(exc.exception), change == "none")
                    self.assertEqual(state.exists(), change != "none")
                    self.assertEqual(env.events, [("stub", "update-firmware")])
                    self.assertEqual(env.stub_calls[-1][1], "inspect")
                    self.assertEqual(env.default_vol, "Aurora")
                    if args:
                        self.assertFalse(env.bless_calls)

    def test_bad_source_build_stops_before_backup(self):
        for version in ("", "26.6.2 ()", "13.5 (22G74)", "26.6.2 (25G83)\n  version: 26.6.2 (25G84)"):
            with self.subTest(version=version), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                env.inspect_text = env.inspect_text.replace("26.6.2 (25G83)", version)
                with self.assertRaisesRegex(UG.Stop, "source firmware"):
                    self._run(env, [])
                self.assertFalse(env.backup_dir.exists())
                self.assertEqual(env.events, [])

    def test_cancel_rechecks_saved_build_before_restoring_startup(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            self._run(env, [])
            state = env.backup_dir / f"{CONTAINER}-state.json"
            original = env.rollback_report
            env.inspect_text = env.inspect_text.replace("25G83", "25G84")
            env.rollback_report = original.replace("25G83", "25G84")
            with self.assertRaisesRegex(UG.Stop, "Cannot verify the original firmware"):
                self._run(env, ["--cancel"])
            self.assertEqual(env.default_vol, "Macintosh HD")
            self.assertTrue(state.exists())
            self.assertFalse(env.journal.exists())
            env.events.clear()
            with self.assertRaisesRegex(UG.Stop, "Cannot verify the original firmware"):
                self._run(env, ["--cancel"])
            self.assertEqual(env.events, [])
            env.rollback_report = original
            self.assertEqual(self._run(env, ["--cancel"])[0], 0)
            self.assertEqual(env.events, [("bless-set", "Aurora")])
            self.assertFalse(state.exists())

    def test_cancel_accepts_older_record_without_source_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            self._run(env, [])
            path = env.backup_dir / f"{CONTAINER}-state.json"
            state = json.loads(path.read_text())
            self.assertEqual(state.pop("source_build"), "25G83")
            path.write_text(json.dumps(state))
            self.assertEqual(self._run(env, ["--cancel"])[0], 0)
            self.assertEqual(env.default_vol, "Aurora")

    def test_failed_stage_with_journal_verifies_undo_and_keeps_retry_record(self):
        for args in ([], ["--stage-only"]):
            with self.subTest(args=args), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp, stub_rcs={"rollback": 1})
                state = env.backup_dir / f"{CONTAINER}-state.json"
                real = env.fake_run

                def fail_after_write(cmd, **kw):
                    reply = real(cmd, **kw)
                    if cmd[1] == "update-firmware":
                        return subprocess_result(1, "")
                    return reply

                env.fake_run = fail_after_write
                with self.assertRaises(UG.Stop):
                    self._run(env, args)
                self.assertEqual(env.events, [("stub", "update-firmware"), ("stub", "rollback")])
                self.assertTrue(state.exists())
                self.assertTrue(env.journal.exists())
                env.stub_rcs.clear()
                env.events.clear()
                self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                self.assertEqual(env.events, [("stub", "rollback")])
                self.assertEqual(env.stub_calls[-1][1], "inspect")
                self.assertFalse(state.exists())
                if args:
                    self.assertFalse(env.bless_calls)

    def test_interrupted_stage_never_adopts_a_later_journal(self):
        for args in ([], ["--stage-only"]):
            for step in ("disarm", "update-firmware"):
                with self.subTest(args=args, step=step), tempfile.TemporaryDirectory() as tmp:
                    text = sample_inspect(state="armed: test") if step == "disarm" else sample_inspect()
                    env = FakeEnv(tmp, inspect_text=text)
                    state = env.backup_dir / f"{CONTAINER}-state.json"
                    real = env.fake_run

                    def interrupt(cmd, **kw):
                        reply = real(cmd, **kw)
                        if cmd[1] == step:
                            raise KeyboardInterrupt
                        return reply

                    env.fake_run = interrupt
                    with self.assertRaises(KeyboardInterrupt):
                        self._run(env, args)
                    self.assertTrue(state.exists())
                    saved = state.read_bytes()
                    env.fake_run = real
                    env.events.clear()
                    env.journal.write_bytes(b"separate transaction")
                    with self.assertRaises(UG.Stop):
                        self._run(env, ["--cancel"])
                    self.assertFalse(env.events)
                    self.assertEqual(env.journal.read_bytes(), b"separate transaction")
                    self.assertEqual(state.read_bytes(), saved)

    def test_stage_only_cancel_checks_its_journal_without_startup_selection(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            self._run(env, ["--stage-only"])
            env.events.clear()
            env.journal.write_bytes(b"separate transaction")
            with self.assertRaises(UG.Stop):
                self._run(env, ["--cancel"])
            self.assertFalse(env.events)
            self.assertFalse(env.bless_calls)
            self.assertEqual(env.journal.read_bytes(), b"separate transaction")

    def test_startup_change_during_confirmation_stops_before_backup(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(tmp)
            confirm = UG.Upgrade.confirm

            def change_default(upgrade):
                confirm(upgrade)
                env.default_vol = "Other"

            with mock.patch.object(UG.Upgrade, "confirm", change_default):
                with self.assertRaisesRegex(UG.Stop, "startup volume"):
                    self._run(env, [])
            self.assertFalse(env.backup_dir.exists())
            self.assertFalse(env.events)

    def test_startup_change_during_backup_stops_before_growth(self):
        with tempfile.TemporaryDirectory() as tmp:
            env, _, _ = self.cramped_stub(tmp)
            backup = UG.Upgrade.backup

            def change_default(upgrade):
                backup(upgrade)
                env.default_vol = "Other"

            with mock.patch.object(UG.Upgrade, "backup", change_default):
                with self.assertRaisesRegex(UG.Stop, "startup volume"):
                    self._run(env, ["--grow-stub", "--grow-target-mb", "4096"])
            self.assertFalse(env.sfdisk_writes)
            self.assertFalse(env.events)
            self.assertFalse(env.journal.exists())
            self.assertEqual(env.default_vol, "Other")

    def test_startup_change_during_staging_keeps_selection_and_records(self):
        for active in (False, True):
            for choice in ("Other", "unreadable", "Aurora Linux" if active else "Aurora"):
                with self.subTest(active=active, choice=choice), tempfile.TemporaryDirectory() as tmp:
                    initial = "Aurora" if active else "Aurora Linux"
                    volumes = "1) *Aurora\n2) Aurora Linux" if active else "1) Aurora\n2) *Aurora Linux"
                    env = FakeEnv(tmp, default_vol=initial, volumes=volumes + "\n3) Other\n")
                    env.sibling("Aurora Linux", enrolled=True)
                    run = env.fake_run

                    def change_default(cmd, **kwargs):
                        result = run(cmd, **kwargs)
                        if cmd[1] == "update-firmware":
                            if choice == "unreadable":
                                env.get_boot_queue.append(UG.subprocess.CalledProcessError(1, ["aurora-bless"]))
                            else:
                                env.default_vol = choice
                        return result

                    with mock.patch.object(env, "fake_run", change_default):
                        with self.assertRaisesRegex(UG.Stop, "Do not restart"):
                            self._run(env, [])
                    self.assertEqual(env.default_vol, initial if choice == "unreadable" else choice)
                    self.assertEqual(env.events, [("stub", "update-firmware")])
                    self.assertEqual(env.journal.read_bytes(), env.staged_journal)
                    path = env.backup_dir / f"{CONTAINER}-state.json"
                    state = json.loads(path.read_text())
                    self.assertFalse(state["switched_default"])
                    self.assertFalse(state["retired_policy"])
                    # Return to the original selection before cancelling.
                    env.default_vol = initial
                    self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                    self.assertFalse(path.exists())
                    self.assertEqual(env.events[-1], ("stub", "rollback"))
                    self.assertFalse(any("--set-boot" in cmd for cmd in env.bless_calls))

    def test_startup_change_while_saving_intent_stops_the_next_step(self):
        for step in ("switch", "retire", "retired"):
            with self.subTest(step=step), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                save = UG.Upgrade.save_state

                def change_default(upgrade, state):
                    save(upgrade, state)
                    if state.get("switched_default") and state.get("policy_action", "switch") == step:
                        env.default_vol = "Other"

                with mock.patch.object(UG.Upgrade, "save_state", change_default):
                    with self.assertRaisesRegex(UG.Stop, "Do not restart"):
                        self._run(env, [])
                self.assertEqual(env.default_vol, "Other")
                self.assertTrue(env.journal.exists())
                state = json.loads((env.backup_dir / f"{CONTAINER}-state.json").read_text())
                self.assertEqual(state["switched_default"], step != "switch")
                self.assertEqual(state["retired_policy"], step == "retired")
                self.assertEqual(env.events.count(("stub", "policy-retire")), int(step == "retired"))
                self.assertNotIn(("stub", "rollback"), env.events)

                # If the user chose the planned fallback before the installer
                # wrote anything to NVRAM, cancellation must leave it alone.
                env.default_vol = "Macintosh HD"
                env.events.clear()
                self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                self.assertEqual(env.default_vol, "Macintosh HD" if step == "switch" else "Aurora")
                self.assertEqual(env.events.count(("stub", "rollback")), 1)

    def test_upgrade_multi_stub_does_not_switch_default(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = FakeEnv(
                tmp,
                default_vol="Aurora Linux",
                volumes="1) Macintosh HD\n2) Aurora\n3) *Aurora Linux\n",
            )
            env.sibling("Aurora Linux", enrolled=True)
            rc, text = self._run(env, [])
            self.assertEqual(rc, 0)
            self.assertEqual(env.default_vol, "Aurora Linux")
            self.assertFalse(any("--set-boot" in c for c in env.bless_calls))
            steps = text.split("Next steps:", 1)[1]
            self.assertIn('"Aurora Linux" stays', text)
            self.assertEqual(steps.count("Hold the power button"), 2)
            self.assertLess(steps.index("Hold the power button"), steps.index("Startup Disk"))
            self.assertLess(steps.index("Startup Disk"), steps.rindex("Hold the power button"))
            self.assertIn('Confirm that "Aurora" is the default', steps)
            self.assertIn("leave Recovery open", steps)
            self.assertIn(f"aurora-upgrade --booted-from {VGID}", steps)
            self.assertNotIn("Your Mac will restart into Linux", steps)

    def cramped_stub(self, tmp):
        env = FakeEnv(
            tmp,
            inspect_text=sample_inspect(container_mb=2384, free_mb=162),
        )
        disk_img = Path(tmp) / "nvme0n1"
        disk_img.touch()
        env.parent_disk = str(disk_img)
        stub_node = f"{disk_img}p3"
        env.info[stub_node] = env.info.pop(str(env.stub_img))
        env.stub_img = env.stub_img.rename(stub_node)
        env.sfdisk_json = {
            "partitiontable": {
                "label": "gpt", "unit": "sectors",
                "device": str(disk_img), "id": CONTAINER,
                "sectorsize": 4096,
                "firstlba": 6,
                "lastlba": 2_000_000,
                "partitions": [
                    {"node": stub_node, "start": 10, "size": 1, "type": UG.APFS_TYPE,
                     "uuid": "AA65F64B-C3C4-4496-82A1-381CEBC71DF5"},
                    {"node": f"{disk_img}p8", "start": 11, "size": 245,
                     "type": "C12A7328-F81F-11D2-BA4B-00A0C93EC93B", "uuid": OTHER_GROUP},
                ],
            }
        }
        write_gpt(env.sfdisk_json["partitiontable"])
        env.sfdisk_dump = (
            f"label: gpt\n"
            f"device: {disk_img}\n"
            f"{stub_node} : start=          10, size=           1, type=7C3457EF-0000-11AA-AA11-00306543ECAC, uuid=AA65F64B-C3C4-4496-82A1-381CEBC71DF5\n"
            f"{disk_img}p8 : start=          11, size=         245, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B\n"
        )
        env.post_grow_inspect_text = sample_inspect(container_mb=4096, free_mb=3500)

        return env, disk_img, stub_node

    def test_growth_needs_matching_gpt_copies_and_protective_mbr(self):
        faults = ("split", "primary header", "backup header", "primary array", "backup array",
                  "mirror", "hybrid", "short mbr", "overlap", "large count", "wrong disk", "stale listing")
        for ss in (512, 4096):
            with tempfile.TemporaryDirectory() as tmp:
                env, disk, _ = self.cramped_stub(tmp)
                pt = env.sfdisk_json["partitiontable"]
                end = 2048 + (4096 << 20) // ss
                pt.update(sectorsize=ss, firstlba=34, lastlba=end + 500)
                stub, neighbor = pt["partitions"]
                stub.update(start=2048, size=2048)
                neighbor.update(start=end, size=256)
                write_gpt(pt)
                target = 4096 << 20
                self.assertEqual(UG.plan_stub_growth(env.sfdisk_json, stub["node"], target)["mode"],
                                 "grow-in-place")
                self.assertEqual(self._run(env, ["--check", "--grow-stub", "--grow-target-mb", "4096"])[0], 0)
                for fault in faults:
                    with self.subTest(ss=ss, fault=fault):
                        write_gpt(pt, fault)
                        if fault == "stale listing":
                            neighbor["start"] += 1
                        before = disk.stat().st_mtime_ns
                        for flags in (["--check"], ["--check", "--grow-stub"], ["--grow-stub"]):
                            with self.assertRaisesRegex(UG.Stop, "GPT"):
                                self._run(env, [*flags, "--grow-target-mb", "4096"])
                        self.assertEqual(disk.stat().st_mtime_ns, before)
                        self.assertFalse(env.events or env.backup_dir.exists())

    def test_backup_gpt_damage_between_growth_steps_blocks_next_write(self):
        for step in ("backup", "copy", "publication"):
            with self.subTest(step=step), tempfile.TemporaryDirectory() as tmp:
                env, disk, _ = self.cramped_stub(tmp)
                method = {"backup": "backup", "copy": "_copy_and_verify_extent",
                          "publication": "verify_published_growth"}[step]
                original = getattr(UG.Upgrade, method)

                def damage():
                    with disk.open("r+b") as f:
                        f.seek(-4096, os.SEEK_END)
                        f.write(b"broken")

                def interrupt(*args):
                    if step == "publication":
                        damage()
                    original(*args)
                    if step != "publication":
                        damage()

                with mock.patch.object(UG.Upgrade, method, interrupt):
                    with self.assertRaisesRegex(UG.Stop, "GPT"):
                        self._run(env, ["--grow-stub", "--grow-target-mb", "4096"])
                with disk.open("rb") as f:
                    f.seek(256 * 4096)
                    self.assertEqual(f.read(4096), bytes(4096) if step == "backup" else env.stub_img.read_bytes())
                self.assertEqual(len(env.sfdisk_writes), int(step == "publication"))
                self.assertFalse(env.apfuse_calls)
                self.assertTrue(env.backup_dir.exists())

    def test_rejects_unknown_or_overlapping_partition_geometry(self):
        with tempfile.TemporaryDirectory() as tmp:
            env, _, _ = self.cramped_stub(tmp)
            for field, value in (("sectorsize", None), ("unit", "bytes"), ("label", "dos"),
                                 ("device", "/dev/other"), ("firstlba", 11), ("lastlba", 254)):
                with self.subTest(field=field), mock.patch.dict(env.sfdisk_json["partitiontable"], {field: value}):
                    with self.assertRaises(UG.Stop):
                        self._run(env, ["--grow-stub"])
            part = env.sfdisk_json["partitiontable"]["partitions"][1]
            for field, value in (("start", 10), ("size", 0), ("node", str(env.stub_img))):
                with self.subTest(field=field), mock.patch.dict(part, {field: value}):
                    with self.assertRaises(UG.Stop):
                        self._run(env, ["--grow-stub"])
            self.assertFalse(env.backup_dir.exists())
            self.assertEqual(env.events, [])

    def test_growth_requires_unallocated_sectors_or_larger_target(self):
        with tempfile.TemporaryDirectory() as tmp:
            env, _, _ = self.cramped_stub(tmp)
            pt = env.sfdisk_json["partitiontable"]
            pt["lastlba"] = 255
            write_gpt(pt)
            with self.assertRaisesRegex(UG.Stop, "immediately after.*aligned 8192 MiB.*filesystem"):
                self._run(env, ["--check", "--grow-stub"])
            pt["lastlba"] = 3_000_000
            pt["partitions"].pop()
            env.inspect_text = sample_inspect(container_mb=8192, free_mb=162)
            pt["partitions"][0]["size"] = 2_097_152
            write_gpt(pt)
            with self.assertRaisesRegex(UG.Stop, "already spans.*larger --grow-target-mb"):
                self._run(env, ["--check", "--grow-stub"])
            self.assertEqual(env.events, [])

    def test_kernel_extent_uses_512_byte_units_for_linux_sysfs(self):
        dev = mock.Mock(st_mode=UG.stat.S_IFBLK, st_rdev=os.makedev(8, 1))
        with mock.patch.object(UG.os, "stat", return_value=dev), \
                mock.patch.object(Path, "read_text", autospec=True, side_effect=["2048\n", "8192\n"]) as read:
            self.assertEqual(UG.kernel_extent("/dev/test1"), (1 << 20, 4 << 20))
        self.assertEqual([c.args[0] for c in read.call_args_list],
                         [Path("/sys/dev/block/8:1/start"), Path("/sys/dev/block/8:1/size")])

    def test_growth_rechecks_after_partition_publication(self):
        for event in ("refresh", "offset", "size", "table", "flush", "power", "pending", "default", "backup"):
            with self.subTest(event=event), tempfile.TemporaryDirectory() as tmp:
                env, _, _ = self.cramped_stub(tmp)
                battery = env.supply("bat", "Battery", "System").parent
                (battery / "capacity").write_text("51\n")
                adapter = env.supply("usb", "USB", "System", "1")
                backup = env.backup_dir / f"{CONTAINER}-gpt-before-grow.sfdisk"
                original = env.fake_run

                def interrupt(cmd, **kw):
                    result = original(cmd, **kw)
                    if cmd[0] == "partx":
                        start, size = env.extent
                        if event == "refresh":
                            return subprocess_result(1, "")
                        if event == "offset":
                            env.extent = (start - 4096, size)
                        elif event == "size":
                            env.extent = (start, size - 4096)
                        elif event == "table":
                            env.sfdisk_json["partitiontable"]["partitions"][1]["size"] += 1
                        elif event == "power":
                            adapter.write_text("0\n")
                        elif event == "pending":
                            env.journal.write_bytes(b"pending")
                        elif event == "default":
                            env.default_vol = "Other"
                        elif event == "backup":
                            backup.write_bytes(b"changed")
                    if cmd[:2] == ["blockdev", "--flushbufs"] and event == "flush":
                        return subprocess_result(1, "")
                    return result

                env.fake_run = interrupt
                with self.assertRaisesRegex(UG.Stop, "partition table changed but APFS resize has not started"):
                    self._run(env, ["--grow-stub", "--grow-target-mb", "4096"])
                self.assertTrue(backup.exists())
                self.assertEqual(len(env.sfdisk_writes), 1)
                self.assertFalse(env.apfuse_calls or any("--commit" in cmd for cmd in env.stub_calls))

    def test_growth_retry_when_only_the_partition_is_larger(self):
        with tempfile.TemporaryDirectory() as tmp:
            env, _, _ = self.cramped_stub(tmp)
            original = env.fake_run

            def stop(cmd, **kw):
                result = original(cmd, **kw)
                if cmd[0] == "sfdisk":
                    raise KeyboardInterrupt
                return result

            env.fake_run = stop
            with self.assertRaises(KeyboardInterrupt):
                self._run(env, ["--grow-stub", "--grow-target-mb", "4096"])
            env.fake_run = original
            saved = {p.name: p.read_bytes() for p in env.backup_dir.iterdir()}
            for target in ("4096", "6144"):
                with self.assertRaisesRegex(UG.Stop, "4096 MiB.*APFS reports 2384 MiB.*Keep all backups"):
                    self._run(env, ["--check", "--grow-stub", "--grow-target-mb", target])
            self.assertFalse(env.apfuse_calls)
            self.assertEqual(len(env.sfdisk_writes), 1)
            self.assertEqual({p.name: p.read_bytes() for p in env.backup_dir.iterdir()}, saved)

    def test_gpt_backup_retry_after_verified_copy(self):
        args = ["--grow-stub", "--grow-target-mb", "4096"]
        for change in ("same", "neighbor", "short"):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as tmp:
                env, disk, _ = self.cramped_stub(tmp)
                backup = env.backup_dir / f"{CONTAINER}-gpt-before-grow.sfdisk"
                copy = UG.Upgrade._copy_and_verify_extent

                def interrupted(*a):
                    copy(*a)
                    raise KeyboardInterrupt

                with mock.patch.object(UG.Upgrade, "_copy_and_verify_extent", interrupted):
                    with self.assertRaises(KeyboardInterrupt):
                        self._run(env, args)
                self.assertEqual(backup.read_text(), env.sfdisk_dump)
                self.assertEqual(backup.stat().st_mode & 0o777, 0o600)
                self.assertFalse(env.sfdisk_writes or env.apfuse_calls)
                if change == "neighbor":
                    env.sfdisk_json["partitiontable"]["partitions"][1]["size"] += 1
                    write_gpt(env.sfdisk_json["partitiontable"])
                    env.sfdisk_dump = env.sfdisk_dump.replace(" 245,", " 246,")
                elif change == "short":
                    backup.write_bytes(backup.read_bytes()[:20])
                before = backup.read_bytes(), backup.stat().st_ino, backup.stat().st_mtime_ns
                if change == "same":
                    self.assertEqual(self._run(env, args)[0], 0)
                    self.assertEqual(len(env.sfdisk_writes), 1)
                else:
                    with mock.patch.object(UG.Upgrade, "_copy_and_verify_extent") as second:
                        with self.assertRaisesRegex(UG.Stop, "backup .*does not match"):
                            self._run(env, args)
                        second.assert_not_called()
                    self.assertFalse(env.sfdisk_writes or env.apfuse_calls)
                self.assertEqual((backup.read_bytes(), backup.stat().st_ino, backup.stat().st_mtime_ns), before)

    def test_gpt_backup_sync_failure_stops_before_copy(self):
        for target in ("file", "directory"):
            with self.subTest(target=target), tempfile.TemporaryDirectory() as tmp:
                env, disk, _ = self.cramped_stub(tmp)
                before = disk.stat().st_mtime_ns
                sync = os.fsync
                seen = []

                expected = env.backup_dir
                if target == "file":
                    expected = expected / f"{CONTAINER}-gpt-before-grow.sfdisk"

                def fail(fd):
                    if expected.exists() and os.path.samestat(os.fstat(fd), expected.stat()):
                        seen.append(target)
                        raise OSError("sync failed")
                    return sync(fd)

                with mock.patch.object(UG.os, "fsync", fail):
                    with self.assertRaisesRegex(UG.Stop, "partition table backup"):
                        self._run(env, ["--grow-stub", "--grow-target-mb", "4096"])
                self.assertEqual(seen, [target])
                self.assertEqual(disk.stat().st_mtime_ns, before)
                with disk.open("rb") as f:
                    f.seek(256 * 4096)
                    self.assertEqual(f.read(4096), bytes(4096))
                self.assertFalse(env.sfdisk_writes or env.apfuse_calls)

    def test_changes_during_copy_stop_before_partition_update(self):
        for event in ("unplug", "charge", "default", "journal", "record", "state", "dump", "backup"):
            with self.subTest(event=event), tempfile.TemporaryDirectory() as tmp:
                env, _, _ = self.cramped_stub(tmp)
                env.chassis.write_bytes(b"laptop\0")
                charge = env.supply("bat", "Battery", "System").parent / "capacity"
                charge.write_text("51\n")
                cable = env.supply("adapter", "USB", "System", "1")
                backup = env.backup_dir / f"{CONTAINER}-gpt-before-grow.sfdisk"
                state = env.backup_dir / f"{CONTAINER}-state.json"
                copied = []
                copy = UG.Upgrade._copy_and_verify_extent

                def changed(*a):
                    copy(*a)
                    copied.append(event)
                    if event == "unplug":
                        cable.write_text("0\n")
                    elif event == "charge":
                        charge.write_text("50\n")
                    elif event == "default":
                        env.default_vol = "Other"
                    elif event == "journal":
                        env.journal.write_bytes(b"pending")
                    elif event == "record":
                        (Path(tmp) / f"{CONTAINER}.upgrade-state.json").write_text("pending")
                    elif event == "state":
                        state.write_text("pending")
                    elif event == "dump":
                        env.sfdisk_dump += "# changed\n"
                    else:
                        backup.write_text("changed")

                with mock.patch.object(UG.Upgrade, "_copy_and_verify_extent", changed):
                    with self.assertRaises(UG.Stop):
                        self._run(env, ["--grow-stub", "--grow-target-mb", "4096"])
                self.assertEqual(copied, [event])
                self.assertFalse(env.sfdisk_writes or env.apfuse_calls)
                self.assertFalse(any("--commit" in cmd for cmd in env.stub_calls))
                self.assertFalse(any(tag == "bless-set" for tag, _ in env.events))
                if event == "state":
                    self.assertEqual(state.read_text(), "pending")

    def test_layout_drift_before_and_after_copy_stops_gpt_write(self):
        for change_at in (2, 3):
            with self.subTest(change_at=change_at), tempfile.TemporaryDirectory() as tmp:
                env, disk, _ = self.cramped_stub(tmp)
                original = env.fake_out
                reads = 0

                def changed(*args):
                    nonlocal reads
                    if args[:2] == ("sfdisk", "--json"):
                        reads += 1
                        if reads == change_at:
                            env.sfdisk_json["partitiontable"]["partitions"][1]["size"] += 1
                    return original(*args)

                env.fake_out = changed
                with self.assertRaisesRegex(UG.Stop, "GPT layout changed"):
                    self._run(env, ["--grow-stub", "--grow-target-mb", "4096"])
                with disk.open("rb") as f:
                    f.seek(256 * 4096)
                    self.assertEqual(f.read(4096), bytes(4096) if change_at == 2 else env.stub_img.read_bytes())
                self.assertEqual(env.sfdisk_writes, [])
                self.assertEqual(env.apfuse_calls, [])

    def test_mismatched_dump_or_partition_size_stops_before_copy(self):
        for bad_dump in (True, False):
            with self.subTest(bad_dump=bad_dump), tempfile.TemporaryDirectory() as tmp:
                env, disk, _ = self.cramped_stub(tmp)
                before = disk.stat().st_mtime_ns
                if bad_dump:
                    env.sfdisk_dump = env.sfdisk_dump.replace(" 10,", " 12,")
                else:
                    env.stub_img.write_bytes(b"S" * 8192)
                with self.assertRaisesRegex(UG.Stop, "planned geometry|size differs"):
                    self._run(env, ["--grow-stub", "--grow-target-mb", "4096"])
                self.assertEqual(disk.stat().st_mtime_ns, before)
                with disk.open("rb") as f:
                    f.seek(256 * 4096)
                    self.assertEqual(f.read(4096), bytes(4096))
                self.assertEqual(env.sfdisk_writes, [])

    def test_changed_build_after_growth_stops_before_staging(self):
        with tempfile.TemporaryDirectory() as tmp:
            env, _, _ = self.cramped_stub(tmp)
            env.post_grow_inspect_text = env.post_grow_inspect_text.replace("25G83", "25G84")
            with self.assertRaisesRegex(UG.Stop, "source firmware build after growth"):
                self._run(env, ["--grow-stub", "--grow-target-mb", "4096"])
            self.assertEqual(len(env.sfdisk_writes), 1)
            self.assertTrue(env.backup_dir.exists())
            self.assertNotIn(("stub", "update-firmware"), env.events)
            self.assertEqual(env.default_vol, "Aurora")

    def test_failed_stage_after_growth_reports_retained_layout(self):
        with tempfile.TemporaryDirectory() as tmp:
            env, _, _ = self.cramped_stub(tmp)
            env.stub_rcs["update-firmware"] = 1
            with self.assertRaisesRegex(UG.Stop, "new partition layout remain in place"):
                self._run(env, ["--grow-stub", "--grow-target-mb", "4096"])
            self.assertEqual(len(env.sfdisk_writes), 1)
            self.assertTrue(env.backup_dir.exists())
            self.assertFalse(any(tag == "bless-set" for tag, _ in env.events))

    def test_cramped_stub_refuses_without_grow_flag_and_relocates_with_grow_flag(self):
        with tempfile.TemporaryDirectory() as tmp:
            env, disk_img, stub_node = self.cramped_stub(tmp)

            # Without --grow-stub: refuses cleanly and explains how to grow in place
            with self.assertRaises(UG.Stop) as ctx:
                self._run(env, ["--check", "--grow-target-mb", "4096"])
            self.assertIn("--grow-stub", str(ctx.exception))
            self.assertIn("only 162 MB free", str(ctx.exception))

            # With --grow-stub --check: prints plan, writes nothing
            rc, text = self._run(env, ["--check", "--grow-stub", "--grow-target-mb", "4096"])
            self.assertEqual(rc, 0)
            self.assertIn("Grow plan        relocate-and-grow", text)
            self.assertIn("verified the restore plan without personalizing or staging", text)
            self.assertIn("larger container and new partition layout stay in place", text)
            self.assertFalse(any(c[1] == "update-firmware" for c in env.stub_calls))
            self.assertEqual(env.sfdisk_writes, [])

            # Full upgrade with --grow-stub: copies verbatim + verifies SHA, updates only stub's start/size,
            # resizes APFS container, verifies identity, then stages and retires policy
            rc, text = self._run(env, ["--grow-stub", "--grow-target-mb", "4096"])
            self.assertEqual(rc, 0)
            with open(disk_img, "rb") as f:
                f.seek(256 * 4096)
                copied = f.read(4096)
            self.assertEqual(copied, env.stub_img.read_bytes())
            self.assertTrue((env.backup_dir / f"{CONTAINER}-gpt-before-grow.sfdisk").exists())
            self.assertEqual(len(env.sfdisk_writes), 1)
            self.assertIn("start=256", env.sfdisk_writes[0])
            self.assertIn("size=1048576", env.sfdisk_writes[0])
            self.assertIn("uuid=AA65F64B-C3C4-4496-82A1-381CEBC71DF5", env.sfdisk_writes[0])
            self.assertEqual(
                env.apfuse_calls,
                [
                    ["apfuse", "resize", "1048576", stub_node],
                    ["apfuse", "space", "--check-allocation", stub_node],
                ],
            )
            self.assertIn("Create the new macOS 27.2 LocalPolicy", text)
            self.assertIn("System Fallback Recovery", text)
            self.assertIn("checks the restore image again after growth", text)

    def test_cancel_unreadable_startup_preserves_recovery_guidance_and_retries_cleanly(self):
        faults = (
            ("missing", FileNotFoundError(2, "No such file or directory", "aurora-bless")),
            ("nonzero", UG.subprocess.CalledProcessError(1, ["aurora-bless", "--get-boot"])),
            ("utf8", UnicodeDecodeError("utf-8", b"\xff", 0, 1, "invalid start byte")),
        )
        for stage in ("retired_policy", "verified_rollback", "pre_restore_check"):
            for fault_name, exc in faults:
                with self.subTest(stage=stage, fault=fault_name), tempfile.TemporaryDirectory() as tmp:
                    env = FakeEnv(tmp)
                    env.backup_dir = Path(tmp) / "Owner's backups"
                    state_path = env.backup_dir / f"{CONTAINER}-state.json"
                    marker_path = env.journal.with_name(f"{CONTAINER}.startup-restore")

                    self.assertEqual(self._run(env, [])[0], 0)
                    if stage != "retired_policy":
                        # Complete policy restoration and verified firmware rollback,
                        # stopping before the final startup default restore.
                        env.set_boot_fail_on.add("Aurora")
                        with self.assertRaises(UG.Stop):
                            self._run(env, ["--cancel"])
                        env.set_boot_fail_on.clear()
                        self.assertTrue(os.path.lexists(marker_path))
                        self.assertFalse(env.journal.exists())
                    else:
                        self.assertTrue(env.journal.exists())

                    before_state = state_path.read_bytes()
                    before_journal = env.journal.read_bytes() if env.journal.exists() else None
                    before_marker = os.readlink(marker_path) if os.path.lexists(marker_path) else None
                    env.events.clear()

                    if stage == "pre_restore_check":
                        # First --get-boot inside verify_rollback succeeds; second
                        # --get-boot right before restoring default fails.
                        env.get_boot_queue.extend(["Macintosh HD", exc])
                    else:
                        env.get_boot_queue.append(exc)

                    with self.assertRaises(UG.Stop) as ctx:
                        self._run(env, ["--cancel"])
                    msg = str(ctx.exception)
                    self.assertIn("Do not restart", msg)
                    self.assertIn(str(state_path), msg)
                    command = msg.split("run `", 1)[1].split("`", 1)[0]
                    self.assertEqual(
                        shlex.split(command),
                        ["sudo", "aurora-upgrade", "--cancel", "--backup-dir", str(env.backup_dir)],
                    )

                    # No writes occurred; record, journal, and marker are untouched.
                    self.assertEqual(env.events, [])
                    self.assertEqual(state_path.read_bytes(), before_state)
                    if before_journal is not None:
                        self.assertEqual(env.journal.read_bytes(), before_journal)
                    if before_marker is not None:
                        self.assertEqual(os.readlink(marker_path), before_marker)

                    # Clean retry completes without repeating already-completed work.
                    self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                    self.assertEqual(env.default_vol, "Aurora")
                    self.assertFalse(state_path.exists())
                    self.assertFalse(os.path.lexists(marker_path))
                    if stage == "retired_policy":
                        self.assertEqual(
                            env.events,
                            [("stub", "policy-restore"), ("stub", "rollback"), ("bless-set", "Aurora")],
                        )
                    else:
                        self.assertEqual(env.events, [("bless-set", "Aurora")])

    def test_initial_fallback_switch_faults_preserve_recovery_guidance_and_cancel_cleanly(self):
        for fault in ("launch_error", "utf8_readback"):
            with self.subTest(fault=fault), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                env.backup_dir = Path(tmp) / "Owner's backups"
                state_path = env.backup_dir / f"{CONTAINER}-state.json"
                run = env.fake_run

                def inject_fault(cmd, **kwargs):
                    if cmd[0] == "aurora-bless" and "--set-boot" in cmd:
                        if fault == "launch_error":
                            raise FileNotFoundError(2, "No such file or directory", "aurora-bless")
                        result = run(cmd, **kwargs)
                        env.get_boot_queue.append(
                            UnicodeDecodeError("utf-8", b"\xff", 0, 1, "invalid start byte")
                        )
                        return result
                    return run(cmd, **kwargs)

                with mock.patch.object(env, "fake_run", inject_fault):
                    with self.assertRaises(UG.Stop) as ctx:
                        self._run(env, [])
                msg = str(ctx.exception)
                self.assertIn("Do not restart", msg)
                self.assertIn(str(state_path), msg)
                command = msg.split("run `", 1)[1].split("`", 1)[0]
                self.assertEqual(
                    shlex.split(command),
                    ["sudo", "aurora-upgrade", "--cancel", "--backup-dir", str(env.backup_dir)],
                )
                self.assertTrue(state_path.exists())
                self.assertTrue(env.journal.exists())
                state = json.loads(state_path.read_text())
                self.assertTrue(state["switched_default"])
                self.assertFalse(state["retired_policy"])
                self.assertNotIn("policy_action", state)
                self.assertNotIn(("stub", "policy-retire"), env.events)
                self.assertNotIn(("stub", "rollback"), env.events)
                self.assertEqual(
                    env.default_vol,
                    "Aurora" if fault == "launch_error" else "Macintosh HD",
                )

                # Clean --cancel rolls back firmware once, leaves policy untouched,
                # and restores the startup default only if the switch happened.
                env.events.clear()
                self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                self.assertEqual(env.default_vol, "Aurora")
                self.assertFalse(state_path.exists())
                self.assertFalse(env.journal.exists())
                expected = (
                    [("stub", "rollback")]
                    if fault == "launch_error"
                    else [("stub", "rollback"), ("bless-set", "Aurora")]
                )
                self.assertEqual(env.events, expected)

    def test_cancel_startup_restore_faults_preserve_guidance_and_retry_cleanly(self):
        for fault in ("missing_helper", "error_after_write", "utf8_readback"):
            with self.subTest(fault=fault), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                env.backup_dir = Path(tmp) / "Owner's backups"
                state_path = env.backup_dir / f"{CONTAINER}-state.json"
                marker_path = env.journal.with_name(f"{CONTAINER}.startup-restore")
                self.assertEqual(self._run(env, [])[0], 0)
                env.events.clear()

                run = env.fake_run

                def inject_fault(cmd, **kwargs):
                    if cmd[0] == "aurora-bless" and "--set-boot" in cmd:
                        if fault == "missing_helper":
                            raise FileNotFoundError(2, "No such file or directory", "aurora-bless")
                        result = run(cmd, **kwargs)
                        if fault == "error_after_write":
                            # Simulated write succeeded, then helper exited nonzero.
                            self.assertEqual(env.default_vol, "Aurora")
                            return subprocess_result(1, "")
                        if fault == "utf8_readback":
                            env.get_boot_queue.append(
                                UnicodeDecodeError("utf-8", b"\xff", 0, 1, "invalid start byte")
                            )
                        return result
                    return run(cmd, **kwargs)

                with mock.patch.object(env, "fake_run", inject_fault):
                    with self.assertRaises(UG.Stop) as ctx:
                        self._run(env, ["--cancel"])
                msg = str(ctx.exception)
                self.assertIn("cannot confirm that default startup volume", msg)
                self.assertNotIn("could not restore default startup volume", msg)
                self.assertIn("Do not restart", msg)
                self.assertIn(str(state_path), msg)
                command = msg.split("Run `", 1)[1].split("`", 1)[0]
                self.assertEqual(
                    shlex.split(command),
                    ["sudo", "aurora-upgrade", "--cancel", "--backup-dir", str(env.backup_dir)],
                )
                self.assertTrue(state_path.exists())
                self.assertTrue(os.path.lexists(marker_path))
                self.assertFalse(env.journal.exists())
                self.assertEqual(env.events.count(("stub", "rollback")), 1)

                # Clean retry reuses a completed write or restores once if launch failed.
                env.events.clear()
                self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                self.assertEqual(env.default_vol, "Aurora")
                self.assertFalse(state_path.exists())
                self.assertFalse(os.path.lexists(marker_path))
                expected = [("bless-set", "Aurora")] if fault == "missing_helper" else []
                self.assertEqual(env.events, expected)

    def test_lost_rollback_reply_reports_uncertainty_and_recovers_without_repeat(self):
        for path in ("prepare", "cancel"):
            with self.subTest(path=path), tempfile.TemporaryDirectory() as tmp:
                env = FakeEnv(tmp)
                state_path = env.backup_dir / f"{CONTAINER}-state.json"
                if path == "cancel":
                    self.assertEqual(self._run(env, [])[0], 0)
                    env.events.clear()
                else:
                    env.stub_rcs["policy-retire"] = 1

                run = env.fake_run
                lost_once = [True]

                def lose_rollback_reply(cmd, **kwargs):
                    result = run(cmd, **kwargs)
                    if cmd[0] == "aurora-stub" and cmd[1] == "rollback" and lost_once[0]:
                        lost_once[0] = False
                        # Rollback finished its writes and removed the journal,
                        # then the caller received a nonzero exit status.
                        self.assertFalse(env.journal.exists())
                        return subprocess_result(1, "")
                    return result

                with mock.patch.object(env, "fake_run", lose_rollback_reply):
                    with self.assertRaises(UG.Stop) as ctx:
                        self._run(env, ["--cancel"] if path == "cancel" else [])
                msg = str(ctx.exception)
                self.assertIn("Cannot confirm whether the old firmware was restored", msg)
                self.assertNotIn("could not put the old firmware back", msg)
                self.assertNotIn("could not be put back", msg)
                self.assertIn("Do not restart", msg)
                self.assertIn("journal if present", msg)
                self.assertIn(str(state_path), msg)
                self.assertFalse(env.journal.exists())
                self.assertTrue(state_path.exists())
                self.assertEqual(env.default_vol, "Macintosh HD")

                # A clean --cancel verifies the restored firmware and policies,
                # restores the original startup volume, and clears the record
                # without running rollback a second time.
                env.stub_rcs.clear()
                env.events.clear()
                self.assertEqual(self._run(env, ["--cancel"])[0], 0)
                self.assertEqual(env.events, [("bless-set", "Aurora")])
                self.assertEqual(env.default_vol, "Aurora")
                self.assertFalse(state_path.exists())


class ProgressRetryTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.upgrade = object.__new__(UG.Upgrade)
        self.upgrade.backups = tmp.name
        self.attempt = ExitStack()
        self.addCleanup(self.attempt.close)
        self.start_attempt()
        self.upgrade.container = CONTAINER
        self.record = Path(self.upgrade.state_path())
        self.progress = Path(tmp.name) / f"{CONTAINER}.installer-trial"
        self.upgrade.name = "Aurora"
        self.upgrade.group = VGID
        self.upgrade.old = "13.5"
        self.first = dict(image_attempt="1" * 64, container=CONTAINER, name="Aurora",
                          switched_default=False, retired_policy=False, group=VGID,
                          policy_digest="a" * 64, original_default="Rescue", fallback="Rescue")
        self.second = dict(self.first, image_attempt="2" * 64)

    def start_attempt(self):
        # A new invocation must not inherit checks on a removed record.
        self.attempt.close()
        storage = getattr(self.upgrade, "backup_storage", nullcontext)
        self.attempt.enter_context(storage())

    def test_failed_progress_sync_can_resume_saved_attempt(self):
        self.upgrade.save_state(self.first)
        saved = self.record.read_bytes()
        with mock.patch.object(progress.os, "fsync", side_effect=OSError("sync failed")):
            with self.assertRaisesRegex(OSError, "sync failed"):
                progress.begin(self.upgrade, self.progress, self.first)
        self.assertFalse(self.progress.exists())
        self.start_attempt()
        progress.begin(self.upgrade, self.progress, self.first)
        self.assertEqual(self.record.read_bytes(), saved)
        binding = hashlib.sha256(saved).hexdigest()
        self.assertEqual(self.progress.read_bytes(), f"test-v1 {binding} - -\n".encode())

    def test_retry_saved_before_progress(self):
        self.upgrade.save_state(self.first)
        original = self.record.stat().st_ino
        for _ in range(2):
            progress.begin(self.upgrade, self.progress, self.first)
        self.assertEqual(self.record.stat().st_ino, original)
        binding = hashlib.sha256(self.record.read_bytes()).hexdigest()
        self.assertEqual(self.progress.read_bytes(), f"test-v1 {binding} - -\n".encode())
        with self.assertRaisesRegex(ValueError, "different saved"):
            progress.begin(self.upgrade, self.progress, self.second)
        self.assertEqual(json.loads(self.record.read_bytes()), self.first)

    def test_stale_progress_cannot_strand_new_state(self):
        progress.begin(self.upgrade, self.progress, self.first)
        original = self.progress.read_bytes()
        self.upgrade.remove_state()  # Previous fixture left progress behind.
        with self.assertRaisesRegex(ValueError, "previous progress"):
            progress.begin(self.upgrade, self.progress, self.second)
        self.assertFalse(self.record.exists())
        self.assertEqual(self.progress.read_bytes(), original)

    def test_archive_needs_verified_rollback_and_unchanged_progress(self):
        progress.begin(self.upgrade, self.progress, self.first)
        digest = hashlib.sha256(self.progress.read_bytes()).hexdigest()
        with self.assertRaisesRegex(ValueError, "unverified"):
            progress.archive(self.upgrade, self.progress)
        self.upgrade.save_state(dict(self.first, rollback_verified=True, image_progress=digest))
        self.progress.write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "changed"):
            progress.archive(self.upgrade, self.progress)
        self.assertEqual(self.progress.read_bytes(), b"changed")

    def test_crash_during_archival_then_new_attempt(self):
        progress.begin(self.upgrade, self.progress, self.first)
        original = self.progress.read_bytes()
        digest = hashlib.sha256(original).hexdigest()
        verified = dict(self.first, rollback_verified=True, image_progress=digest)
        self.upgrade.save_state(verified)
        for active in (True, False):
            with self.subTest(active=active):
                # Lose the reply after linking, then again after unlinking.
                effects = [KeyboardInterrupt] if active else [None, KeyboardInterrupt]
                with mock.patch.object(self.upgrade, "sync_directory", side_effect=effects):
                    with self.assertRaises(KeyboardInterrupt):
                        progress.archive(self.upgrade, self.progress)
                self.assertEqual(self.progress.exists(), active)
                self.assertEqual(self.upgrade.load_state(), verified)
        archived = progress.archive(self.upgrade, self.progress)
        self.assertEqual(archived, progress.archive(self.upgrade, self.progress))
        self.upgrade.remove_state()
        self.start_attempt()
        progress.begin(self.upgrade, self.progress, self.second)
        self.assertNotEqual(self.progress.read_bytes(), original)
        self.assertEqual(archived.read_bytes(), original)
        self.assertEqual(list(archived.parent.glob("*.done")), [archived])

    def test_archive_collision_keeps_both_files(self):
        progress.begin(self.upgrade, self.progress, self.first)
        original = self.progress.read_bytes()
        digest = hashlib.sha256(original).hexdigest()
        self.upgrade.save_state(dict(self.first, rollback_verified=True, image_progress=digest))
        other = self.progress.with_name(f"{self.progress.name}.{digest}.done")
        for content in (b"unexpected", original):
            other.write_bytes(content)
            with self.assertRaises(ValueError):
                progress.archive(self.upgrade, self.progress)
            self.assertEqual(other.read_bytes(), content)
            self.assertEqual(self.progress.read_bytes(), original)


if __name__ == "__main__":
    unittest.main()
