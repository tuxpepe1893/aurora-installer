# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Exercise the actual Fedora finish helpers and a separate 1TR contract.

No filesystem, sysfs, commands or credentials are used by the simulated
migration. All effects are held in memory, including the ESP records. The
opaque byte samples model a preserved root. No real LUKS volume is involved.
"""
import contextlib
from dataclasses import asdict, replace
import hashlib
import io
import json
import os
from pathlib import Path
import stat
import sys
from types import SimpleNamespace
import unittest
from unittest import mock
import uuid

_here = Path(__file__).resolve().parent
_paths = sys.path[:]
try:
    sys.path[:0] = [str(_here), str(_here.parents[1] / "tools" / "whole-disk")]
    import aurora_whole_disk as wd
    import fedora_finish as finish
finally:
    sys.path[:] = _paths


MIB = 1 << 20
GIB = 1 << 30
DISK = "/dev/fixture0"
ROOT = DISK + "p6"
DM = "/dev/dm-41"
ESP = "/fixture/efi"
CHOSEN = "/fixture/chosen"
PENDING = ESP + "/" + wd.LUKS_GROW
CLAIMED = ESP + "/" + wd.DONE
REMOVED = ESP + "/" + wd.RECORD
NAME = "fixture-root"
HEADER = b"synthetic unchanged header sample"
MANIFEST = b"offline fixture manifest\n"
SEAL = b"independent fixture seal\n"


def uid(slot):
    return str(uuid.UUID(int=slot))


def digest(data):
    return hashlib.sha256(data).hexdigest()


def plan(sector=4096):
    # A 322 GiB root has moved left across a 144 GiB gap. Both ends are
    # byte 475 GiB, leaving the trailing Recovery partition undisturbed.
    return finish.RootPlan(
        operation=uid(9), disk_uuid=uid(10), esp_uuid=uid(4), root_uuid=uid(6),
        luks_uuid=uid(11), btrfs_uuid=uid(12), binding_sha256=digest(b"fixture plan"),
        manifest_sha256=digest(MANIFEST), header_sha256=digest(HEADER),
        sector=sector, disk_length=480 * GIB, source=153 * GIB, destination=9 * GIB,
        length=322 * GIB, expanded_length=466 * GIB, offset=16 * MIB)


def observed(p):
    old = p.length - p.offset
    return finish.HostEvidence(
        disk_uuid=p.disk_uuid, esp_uuid=p.esp_uuid, root_uuid=p.root_uuid, luks_uuid=p.luks_uuid,
        btrfs_uuid=p.btrfs_uuid, header_sha256=digest(HEADER), sector=p.sector,
        disk_length=p.disk_length, start=p.destination, length=p.expanded_length,
        kernel_start=p.destination, kernel_length=p.expanded_length, partition=(259, 6),
        mappings=(finish.Mapping((253, 41), (259, 6), p.offset, old),),
        filesystem_devices=((253, 41),), filesystem_length=old, legacy_markers=(),
        table_state="expanded", root_format="crypto_LUKS", filesystem="btrfs")


def receipt(p):
    return dict(kind=finish.KIND, phase=finish.PHASE, operation=p.operation,
                plan_sha256=p.digest(), manifest_sha256=p.manifest_sha256,
                seal_sha256=digest(SEAL))


def independent_result(p):
    # Stand-in for an external 1TR verifier. No receipt fields are consulted.
    return finish.VerifiedCompletion(p.operation, p.digest(), digest(MANIFEST), digest(SEAL))


class OfflineFinish(unittest.TestCase):
    def setUp(self):
        self.plan = plan()
        self.host = observed(self.plan)
        self.receipt = receipt(self.plan)
        self.proof = independent_result(self.plan)

    def step(self, **changes):
        args = dict(plan=self.plan, receipt=self.receipt, host=self.host,
                    verified=self.proof, authorized=True)
        args.update(changes)
        return finish.next_step(**args)

    def test_no_growth_authority_in_an_esp_receipt(self):
        self.assertEqual(self.step(verified=None), "verify")
        self.assertEqual(self.step(authorized=False), "request-authorization")
        for value in (self.receipt, asdict(self.proof), True):
            with self.subTest(value=type(value)), self.assertRaises(ValueError):
                self.step(verified=value)
        with self.assertRaises(ValueError):
            self.step(authorized=1)

    def test_restart_after_each_step_without_shrink(self):
        for sector in (512, 4096):
            p = plan(sector)
            h = observed(p)
            snapshot = asdict(h)
            full = p.expanded_length - p.offset
            dm = replace(h.mappings[0], length=full)
            mapped = replace(h, mappings=(dm,))
            complete = replace(mapped, filesystem_length=full)
            for host, action in ((h, "resize-mapping"), (mapped, "resize-filesystem"),
                                 (complete, "complete")):
                with self.subTest(sector=sector, action=action):
                    args = (p, receipt(p), host)
                    proof = independent_result(p)
                    for _ in range(2):
                        self.assertEqual(finish.next_step(*args, verified=proof, authorized=True), action)
                    pending = "complete" if action == "complete" else "request-authorization"
                    self.assertEqual(finish.next_step(*args, verified=proof), pending)
                    self.assertEqual(finish.next_step(*args, authorized=True), "verify")
            self.assertEqual(asdict(h), snapshot)

    def test_closed_receipt_and_stale_seal(self):
        for key in self.receipt:
            missing = {k: v for k, v in self.receipt.items() if k != key}
            for changed in (missing, dict(self.receipt, **{key: "stale"})):
                with self.subTest(key=key), self.assertRaises(ValueError):
                    self.step(receipt=changed)
        for changed in (None, dict(self.receipt, extra=True),
                        dict(self.receipt, manifest_sha256=digest(MANIFEST + b"\n")),
                        dict(self.receipt, operation=uid(51)),
                        dict(self.receipt, seal_sha256=digest(b"unverified replacement"))):
            with self.assertRaises(ValueError):
                self.step(receipt=changed)
        for field in asdict(self.proof):
            value = uid(51) if field == "operation" else digest(b"prior run")
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.step(verified=replace(self.proof, **{field: value}))
        for field in ("binding_sha256", "manifest_sha256", "header_sha256"):
            other = replace(self.plan, **{field: digest(b"different")})
            with self.assertRaises(ValueError):
                self.step(plan=other)
        with self.assertRaises(ValueError):
            self.step(receipt=dict(self.receipt, kind="initramfs"))

    def test_stale_proof_cannot_follow_a_reissued_receipt(self):
        for field, changed in (("operation", uid(88)), ("binding_sha256", digest(b"new binding")),
                               ("manifest_sha256", digest(MANIFEST + b"changed"))):
            other = replace(self.plan, **{field: changed})
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.step(plan=other, receipt=receipt(other))

    def test_reject_noncanonical_or_incompatible_plan(self):
        p = self.plan
        for field, value in (
                ("sector", 2048), ("sector", 4096.0), ("source", True), ("destination", 0),
                ("length", p.length - p.sector), ("destination", p.source),
                ("disk_length", 1 << 63), ("disk_length", p.source + p.length),
                ("offset", p.length), ("offset", 1), ("expanded_length", p.expanded_length + 4096),
                ("root_uuid", uid(0)), ("luks_uuid", p.btrfs_uuid), ("operation", "bogus"),
                ("manifest_sha256", "A" * 64), ("header_sha256", "0" * 63)):
            with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                replace(p, **{field: value})

    def test_require_the_native_overlapping_layout(self):
        # Correct endpoints alone do not prove this was a supported session.
        p = plan(sector=512)
        gap = p.source - p.destination
        for delta in (0, -MIB):
            with self.subTest(delta=delta), self.assertRaises(ValueError):
                replace(p, length=gap + delta, expanded_length=2 * gap + delta)
        for shift in (512, 4096):
            with self.subTest(shift=shift), self.assertRaises(ValueError):
                replace(p, destination=p.destination + shift, expanded_length=p.expanded_length - shift)
        with self.assertRaises(ValueError):
            replace(p, source=p.source + 512, length=p.length - 512)

    def test_stale_or_conflicting_observations(self):
        h = self.host
        p = self.plan
        for field in ("disk_uuid", "esp_uuid", "root_uuid", "luks_uuid", "btrfs_uuid"):
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.step(host=replace(h, **{field: uid(71)}))
        for marker in (wd.RECORD, wd.DONE, wd.LUKS_GROW, "unknown"):
            with self.subTest(marker=marker), self.assertRaises(ValueError):
                self.step(host=replace(h, legacy_markers=(marker,)))
        for field, value in (
                ("header_sha256", digest(b"other")), ("sector", 512), ("disk_length", p.disk_length + MIB),
                ("start", p.source), ("kernel_start", p.source), ("length", p.length),
                ("kernel_length", p.length), ("partition", (259, 7)), ("partition", (259, 6.0)),
                ("table_state", "expanded-partial"), ("root_format", "ext4"), ("filesystem", "xfs"),
                ("filesystem_devices", ()), ("filesystem_devices", ((253, 99),)),
                ("filesystem_devices", ((253, 41), (253, 42))), ("mappings", ()),
                ("mappings", h.mappings * 2), ("filesystem_length", h.filesystem_length - 4096),
                ("filesystem_length", p.expanded_length - p.offset)):
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.step(host=replace(h, **{field: value}))

    def test_wrong_mapping(self):
        dm = self.host.mappings[0]
        for field, value in (
                ("device", (259, 6)), ("backing", (259, 5)), ("kind", "linear"), ("start", 1),
                ("offset", dm.offset + 4096), ("iv_offset", 8), ("length", dm.length - 4096),
                ("length", dm.length + 4096), ("length", self.plan.expanded_length)):
            with self.subTest(field=field), self.assertRaises(ValueError):
                changed = replace(dm, **{field: value})
                self.step(host=replace(self.host, mappings=(changed,)))


class Fedora:
    """Serve only the expected commands, files, locks and device observations."""

    def __init__(self, sector=4096):
        p = self.plan = plan(sector)
        self.actions = []
        self.mount_size = self.mapping_size = p.length - p.offset
        self.room = p.expanded_length - p.offset
        self.backing = [os.path.basename(ROOT)]
        self.kernel_start = p.destination
        self.kernel_size = p.expanded_length
        self.done = dict(schema=1, boot_mode="single_boot", one_shot_initramfs=True,
                         layout="initramfs", phase="claimed", rootFormat="crypto_LUKS",
                         claimedPartitionUUID=p.root_uuid.upper(), claimedNode=ROOT,
                         claimedSize=p.expanded_length)
        self.pending = {"rootUUID": self.done["claimedPartitionUUID"]}
        self.removed = False
        self.locked = False
        self.crypt_kind = "crypt"
        self.fail = None
        self.root_uuid = p.root_uuid
        self.sys = "/sys/class/block/fixture0"
        self.dm = "/sys/class/block/dm-41"
        self.args = SimpleNamespace(disk=None, root="/fixture/root", chosen=CHOSEN,
                                    esp=None, grow_luks=True, dry_run=False, yes=True)

    def exists(self, path):
        return {PENDING: self.pending is not None, CLAIMED: self.done is not None,
                REMOVED: self.removed, self.sys + "/fixture0p6/partition": True}.get(path, False)

    def open(self, path, mode="r"):
        if mode == "rb" and path.startswith(CHOSEN + "/"):
            props = {"aurora,efi-system-partition": self.plan.esp_uuid, "apfs-preboot-uuid": uid(7)}
            text = props.get(os.path.basename(path))
            if text is None:
                raise FileNotFoundError(path)
            return io.BytesIO(text.encode() + b"\0")
        if mode != "r":
            raise AssertionError("unexpected write")
        files = {
            self.sys + "/fixture0p6/partition": "6",
            self.sys + "/fixture0p6/start": str(self.kernel_start // 512),
            self.sys + "/fixture0p6/size": str(self.kernel_size // 512),
            self.dm + "/dm/name": NAME,
            self.dm + "/dm/uuid": "CRYPT-LUKS2-" + uuid.UUID(self.plan.luks_uuid).hex + "-" + NAME,
        }
        for key, value in ((PENDING, self.pending), (CLAIMED, self.done)):
            if value is not None:
                files[key] = json.dumps(value)
        if path not in files:
            raise FileNotFoundError(path)
        return io.StringIO(files[path])

    @contextlib.contextmanager
    def lock(self, disk):
        if disk != DISK or self.locked:
            raise AssertionError("wrong disk lock")
        self.locked = True
        try:
            yield
        finally:
            self.locked = False

    def effect(self, action):
        if not self.locked:
            raise AssertionError("unlocked effect")
        self.actions.append(action)
        if action == self.fail:
            raise OSError("simulated interruption")

    def unlink(self, path):
        if path != PENDING or self.pending is None:
            raise AssertionError("unexpected marker removal")
        self.effect("remove-marker")
        self.pending = None

    def gpt(self):
        p = self.plan
        ss = p.sector
        data = [
            (1, wd.ISC, MIB, 512 * MIB),
            (3, wd.APFS, 512 * MIB, 6656 * MIB),
            (4, wd.EFI, 6656 * MIB, 7 * GIB),
            (5, wd.LINUX, 7 * GIB, p.destination),
            (6, wd.LINUX, p.destination, p.source + p.length),
            (7, wd.RECOVERY, 475 * GIB, p.disk_length - MIB),
        ]
        parts = [dict(node=f"{DISK}p{i}", start=start // ss, size=(end - start) // ss,
                      type=kind, uuid=self.root_uuid if i == 6 else uid(i))
                 for i, kind, start, end in data]
        table = dict(label="gpt", id=p.disk_uuid, sectorsize=ss, firstlba=MIB // ss,
                     lastlba=(p.disk_length - MIB) // ss - 1, partitions=parts)
        return json.dumps({"partitiontable": table})

    def run(self, argv, check=True):
        root = self.args.root
        readers = {
            ("lsblk", "-no", "PKNAME", DISK + "p4"): "fixture0",
            ("findmnt", "-n", "-o", "TARGET", "--source", DISK + "p4"): ESP,
            ("sfdisk", "--json", DISK): self.gpt(),
            ("blockdev", "--getss", DISK): str(self.plan.sector),
            ("findmnt", "-n", "-o", "FSTYPE", "--mountpoint", root): "btrfs",
            ("lsblk", "-dn", "-o", "TYPE", DM): self.crypt_kind,
            ("dmsetup", "table", NAME):
                f"0 {self.mapping_size // 512} crypt aes-xts-plain64 - 0 259:6 {self.plan.offset // 512}",
            ("btrfs", "filesystem", "show", "--raw", root):
                f"Total devices 1 FS bytes used {155 * GIB}\n"
                f"devid 1 size {self.mount_size} used {160 * GIB} path {DM}",
        }
        if tuple(argv) in readers:
            return readers[tuple(argv)] + "\n"
        if argv == ["cryptsetup", "resize", NAME]:
            self.effect("grow-mapping")
            if self.fail != "short-mapping":
                self.mapping_size = self.room
        elif argv == ["btrfs", "filesystem", "resize", "max", root]:
            self.effect("grow-btrfs")
            if self.fail != "short-btrfs":
                self.mount_size = self.mapping_size
        else:
            raise AssertionError(f"unexpected command {argv}")
        return ""

    def claim(self):
        by_uuid = "/dev/disk/by-partuuid/" + self.plan.esp_uuid
        paths = SimpleNamespace(
            exists=self.exists, basename=os.path.basename, join=os.path.join,
            realpath=lambda path: DISK + "p4" if path == by_uuid else path)
        dirs = {self.sys: ["fixture0p6"], self.dm + "/slaves": self.backing}
        stats = {DISK: SimpleNamespace(st_mode=stat.S_IFBLK)}
        fake_os = SimpleNamespace(path=paths, listdir=dirs.__getitem__, stat=stats.__getitem__,
                                  sync=lambda: self.effect("sync"), unlink=self.unlink)
        with mock.patch.object(wd, "os", fake_os), \
                mock.patch.object(wd, "open", self.open, create=True), \
                mock.patch.object(wd, "subprocess", SimpleNamespace()), \
                mock.patch.object(wd, "run", self.run), \
                mock.patch.object(wd, "disk_locked", self.lock), \
                contextlib.redirect_stdout(io.StringIO()):
            return wd.cmd_claim(self.args)


class FedoraCompatibility(unittest.TestCase):
    """The existing service understands only its own initramfs producer."""

    def test_real_service_remains_disabled(self):
        with mock.patch.object(wd, "cmd_claim", side_effect=AssertionError("gate opened")), \
                contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertEqual(wd.main(["claim", "--grow-luks", "--yes"]), 2)
        self.assertIn("#423", err.getvalue())

    def test_real_finish_and_repeat_with_original_filesystem(self):
        for sector in (512, 4096):
            for opened_full in (False, True):
                f = Fedora(sector)
                if opened_full:
                    f.mapping_size = f.room
                old_size = f.mount_size
                self.assertGreater(old_size, f.plan.source - f.plan.destination)
                before = f.done.copy()
                f.args.dry_run = True
                self.assertEqual(f.claim(), 0)
                self.assertEqual(f.actions, [])
                self.assertEqual(f.mount_size, old_size)
                self.assertIsNotNone(f.pending)
                f.args.dry_run = False
                self.assertEqual(f.claim(), 0)
                actions = [] if opened_full else ["grow-mapping"]
                actions += ["grow-btrfs", "sync", "remove-marker"]
                self.assertEqual(f.actions, actions)
                self.assertEqual((f.mapping_size, f.mount_size), (f.room, f.room))
                self.assertEqual(f.mount_size - old_size, f.plan.source - f.plan.destination)
                self.assertIsNone(f.pending)
                self.assertEqual(f.claim(), 0)
                self.assertEqual(f.actions, actions)
                self.assertEqual(f.done, before)

    def test_refuse_unfinished_or_stale_marker(self):
        for field, value in (
                ("boot_mode", "dual_boot"), ("one_shot_initramfs", 1), ("layout", "one-root"),
                ("layout", "1tr"), ("phase", "moving"), ("rootFormat", "btrfs"),
                ("claimedPartitionUUID", uid(15)), ("claimedSize", 322 * GIB)):
            f = Fedora()
            f.done[field] = value
            with self.subTest(field=field), self.assertRaises(wd.Refusal):
                f.claim()
            self.assertFalse(f.actions)
            self.assertIsNotNone(f.pending)
        for field, value in (
                ("pending", {"rootUUID": uid(17)}), ("pending", receipt(plan())), ("done", None),
                ("removed", True), ("root_uuid", uid(20)), ("kernel_start", plan().source),
                ("kernel_size", plan().length), ("crypt_kind", "part"), ("backing", ["fixture0p2"]),
                ("backing", ["fixture0p6", "fixture0p5"]), ("mapping_size", plan().expanded_length)):
            f = Fedora()
            setattr(f, field, value)
            with self.subTest(field=field), self.assertRaises(wd.Refusal):
                f.claim()
            self.assertFalse(f.actions)
            self.assertIsNotNone(f.pending)

    def test_legacy_grow_skips_an_unrelated_1tr_receipt(self):
        # The service has no native 1TR marker protocol. With no legacy
        # marker, it must do nothing even if the test observes sealed data.
        f = Fedora()
        f.pending = None
        f.done = receipt(f.plan)
        self.assertEqual(f.claim(), 0)
        self.assertFalse(f.actions)
        self.assertEqual(f.mount_size, f.plan.length - f.plan.offset)

    def test_readback_failure_keeps_marker_for_retry(self):
        for reason in ("short-mapping", "short-btrfs"):
            f = Fedora()
            f.fail = reason
            with self.assertRaises(wd.Refusal):
                f.claim()
            self.assertIsNotNone(f.pending)
            self.assertNotIn("remove-marker", f.actions)
            f.fail = None
            self.assertEqual(f.claim(), 0)
            self.assertEqual(f.mount_size, f.room)
            self.assertIsNone(f.pending)

    def test_restart_after_interruption(self):
        for cut in ("grow-mapping", "grow-btrfs", "sync", "remove-marker"):
            with self.subTest(cut=cut):
                f = Fedora()
                f.fail = cut
                with self.assertRaises(OSError):
                    f.claim()
                self.assertIsNotNone(f.pending)
                self.assertFalse(f.locked)
                f.fail = None
                self.assertEqual(f.claim(), 0)
                self.assertEqual((f.mapping_size, f.mount_size), (f.room, f.room))
                self.assertIsNone(f.pending)
                completed = f.actions.copy()
                self.assertEqual(f.claim(), 0)
                self.assertEqual(f.actions, completed)


if __name__ == "__main__":
    unittest.main()
