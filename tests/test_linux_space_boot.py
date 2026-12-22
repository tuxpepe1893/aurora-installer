# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Compare pre-shrink and deployment checks with synthetic startup volumes and regular files."""
import contextlib
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
_paths = sys.path[:]
try:
    sys.path[:0] = [str(ROOT / "tests"), str(ROOT / "tools/linux-installer")]
    import secondary
    import space
    from test_linux_recovery import DMG, GROUP, Volume
    from test_linux_space import fixture, uid
finally:
    sys.path[:] = _paths

target, wd, recovery = space.target, space.wd, secondary.recovery


class StartupTests(unittest.TestCase):
    def setUp(self):
        self.tree = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.path = str(self.tree / "disk")
        self.esp = self.tree / "efi"
        self.startup = self.tree / "diskp3"
        self.startup.touch()
        self.primary, self.system = self.tree / "diskp4", self.tree / "diskp7"
        self.files = ("m1n1/boot.bin", "EFI/BOOT/BOOTAA64.EFI", "vendorfw/firmware.cpio")
        for name in self.files:
            file = self.esp / name
            file.parent.mkdir(parents=True)
            file.write_bytes(b"fixture")
        self.table, self.seen = fixture()
        self.rows = target.row_map(self.table)
        self.facts = self.seen["identity"]["firmware"] | {"group": GROUP.lower(), "os_firmware": "13.5"}
        self.chosen = {"esp": uid(4).upper(), "group": GROUP}
        parts = [dict(row, uuid=row["uuid"].upper(), node=self.path + "p" + str(row["number"]),
                      size=row["end"] - row["start"]) for row in self.rows]
        self.paired = Volume(wd.ROLE_RECOVERY, 11)
        self.paired.files[DMG] = b"metadata only"
        self.os = Volume(wd.apfs_ro.ROLE_SYSTEM, 12)
        launcher = "/Finish Installation.app/Contents/"
        self.os.files = {
            recovery.CORE + "SystemVersion.plist": plistlib.dumps(
                {"ProductName": "macOS", "ProductVersion": "13.5", "ProductBuildVersion": "22G74"}),
            launcher + "Info.plist": plistlib.dumps({"CFBundleExecutable": "Example"}),
            launcher + "MacOS/Example": b"example", launcher + "Resources/boot.bin": b"boot",
            launcher + "Resources/step2.sh": b"step",
        }
        volumes = [self.os, self.paired, Volume(wd.apfs_ro.ROLE_DATA, 13), Volume(wd.ROLE_PREBOOT, 14)]
        container = Mock()
        container.volumes.return_value = volumes
        self.roles = {str(self.startup): [{"role": v.role, "group": GROUP} for v in volumes],
                      str(self.system): [{"role": wd.ROLE_RECOVERY}]}
        self.enterContext(patch.object(wd.apfs_ro, "Container", return_value=container))
        self.enterContext(patch.object(wd, "container_info", side_effect=self.roles.__getitem__))
        self.enterContext(patch.object(wd, "read_chosen", return_value=self.chosen))
        self.enterContext(patch.object(wd, "read_gpt", return_value={"sector": 4096, "parts": parts}))
        replies = {"/boot/efi": "vfat", "/boot": "ext4", "blkid": "\n".join(r["uuid"] for r in self.rows)}
        self.run = self.enterContext(patch.object(wd, "run", side_effect=lambda cmd: replies[cmd[-1]]))
        mounts = {str(self.primary): ["/boot/efi"], self.path + "p5": ["/boot"]}
        self.enterContext(patch.object(space.restore, "mounts_of", side_effect=mounts.__getitem__))
        self.paths = {"/boot/efi": self.esp}
        self.enterContext(patch.object(space, "Path", side_effect=lambda p: self.paths.get(p, Path(p))))
        self.enterContext(patch.object(target, "attributes", return_value={"TYPE": "vfat"}))
        self.enterContext(patch.object(target, "mounted", side_effect=AssertionError("unexpected mount")))

    def check(self):
        with patch.object(target, "primary_mount", return_value=contextlib.nullcontext(self.esp)) as mount:
            state = space._boot_check(self.path, self.rows, self.facts)
            mount.assert_called_once_with(self.primary, mounted_at=self.esp)
        return state

    def test_same_evidence_as_deployment_without_mounting(self):
        state = self.check()
        self.assertEqual(state["recovery"], {"system": "volume-present", "paired": "metadata-matched",
                                            "native": "legacy-startup", "owner_login": "untested"})
        self.assertEqual(set(state["primary_files"]), set(self.files))
        self.assertEqual(self.paired.reads, [])
        with patch.object(Path, "read_text", return_value=""), \
                patch.object(target, "mounted", return_value=contextlib.nullcontext(self.esp)) as mount:
            status, files = target.startup_state(self.startup, self.system, self.primary, self.facts)
            mount.assert_called_once_with(self.primary, "vfat", "ro")
        self.assertEqual((status, files), (state["recovery"], state["primary_files"]))

    def test_change_after_review_prevents_resize(self):
        disk = Mock(fd=self.enterContext(open(self.path, "x+b")).fileno())
        disk.table.return_value = self.table
        self.paths["/proc/sys/kernel/random/boot_id"] = self.tree / "boot_id"
        (self.tree / "boot_id").write_text(uid(44))
        self.paths["/sys/class/block"] = self.tree
        nodes, members = [], []
        for member, size in zip(self.seen["identity"]["members"], self.seen["sizes"], strict=True):
            node = self.path + "p" + str(member["number"])
            (Path(node) / "holders").mkdir(parents=True)
            nodes.append(node)
            members.append(dict(member, path=node, size=size, used=self.seen["allocated"]))
        parts = {str(r["number"]): (r["start"], r["end"] - r["start"]) for r in self.rows}
        self.enterContext(patch.object(wd, "kernel_parts", return_value=parts))
        self.enterContext(patch.object(wd, "root_fsid", return_value=uid(42)))
        self.enterContext(patch.object(wd, "root_crypt", return_value=None))
        self.enterContext(patch.object(wd, "root_devices", return_value=nodes))
        self.enterContext(patch.object(wd, "btrfs_devs", return_value=members))
        self.enterContext(patch.object(space.restore, "btrfs_min_size", return_value=self.seen["minimum"]))
        self.enterContext(patch.object(space, "_health"))
        free = Mock(f_bavail=self.seen["available"], f_frsize=1)
        self.enterContext(patch.object(space.os, "statvfs", return_value=free))
        self.enterContext(patch.object(target, "detect", return_value=self.facts))
        self.enterContext(patch.object(target, "primary_mount",
                                       side_effect=lambda *a, **kw: contextlib.nullcontext(self.esp)))

        def observe():
            return space._sample(self.path, disk, None)

        review = space.plan(*observe())
        self.assertEqual(review["state"], "shrink")
        (self.esp / "m1n1/boot.bin").write_bytes(b"updated")
        with self.assertRaisesRegex(space.Refusal, "changed after review"):
            space._shrink(disk, self.table, review, observe, "/")
        disk.commit.assert_not_called()
        self.assertTrue(all(call.args[0][0] in ("lsblk", "findmnt") for call in self.run.call_args_list))

    def test_missing_recovery_and_pending_updates(self):
        self.roles[str(self.system)].clear()
        with self.assertRaisesRegex(space.Refusal, "System Recovery"):
            self.check()
        self.roles[str(self.system)].append({"role": wd.ROLE_RECOVERY})
        with patch.dict(self.os.files, {recovery.BASE + "State/installation.pending.json": b"pending"}):
            with self.assertRaisesRegex(space.Refusal, "finish the existing"):
                self.check()
        del self.paired.files[DMG]
        with self.assertRaisesRegex(space.Refusal, "Recovery metadata"):
            self.check()

    def test_block_missing_boot_files_and_trial(self):
        for name in self.files:
            path = self.esp / name
            path.unlink()
            with self.subTest(name=name), self.assertRaises(FileNotFoundError):
                self.check()
            path.write_bytes(b"fixture")
        (self.esp / "m1n1/boot.bin.next").touch()
        with self.assertRaisesRegex(space.Refusal, "trial"):
            self.check()

    def test_changed_startup_handoff(self):
        for group in (None, uid(7)):
            self.facts["group"] = group
            with self.subTest(group=group), self.assertRaisesRegex(space.Refusal, "handoff"):
                self.check()

    def test_outstanding_storage_or_boot_work(self):
        for name in (wd.RECORD, wd.LUKS_GROW, space.restore.REQUEST_DIR, "alternate/boot-ctxr.bin.next"):
            path = self.esp / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
            with self.subTest(name=name), self.assertRaisesRegex(space.Refusal, "pending primary"):
                self.check()
            path.unlink()

    def test_vanished_or_changed_efi_mount_never_mounts(self):
        for line in ("", "1 2 8:4 / /efi rw - vfat fixture rw"):
            with self.subTest(line=line), patch.object(Path, "read_text", return_value=line), \
                    patch.object(target, "devnum", return_value="8:4"), self.assertRaises(space.Refusal):
                target.primary_state(self.primary, mounted_at=self.esp)


if __name__ == "__main__":
    unittest.main()
