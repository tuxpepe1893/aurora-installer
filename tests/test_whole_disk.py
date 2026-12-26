# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""aurora-whole-disk on disk images: unprivileged (a GPT in a regular file
with synthetic APFS containers). The loop-device run with a real btrfs root
is tools/whole-disk/image-test.sh."""
import contextlib
import errno
import io
import json
import os
import plistlib
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import types
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "tools", "whole-disk"))
sys.path.insert(0, os.path.join(HERE, "..", "asahi_firmware"))
import apfs_ro  # noqa: E402
import aurora_whole_disk as wd  # noqa: E402
import whole_disk_fixtures as fx  # noqa: E402

MIB = 1 << 20


class Slice:
    """A partition of an image file, for apfs_ro.Device."""

    def __init__(self, path, start):
        self.path, self.start = path, start

    def pread(self, n, off):
        with open(self.path, "rb") as f:
            f.seek(self.start + off)
            return f.read(n)


class ProductName(unittest.TestCase):
    def test_product_name(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(wd.product_name(d), "Aurora")
            for text, name in [("Omarchy\n", "Omarchy"), ("", "Aurora"), ("a\nb", "Aurora"),
                               ("$(reboot)", "Aurora"), ("x" * 40, "Aurora")]:
                with open(os.path.join(d, "product"), "w", encoding="utf-8") as f:
                    f.write(text)
                with self.subTest(text=text):
                    self.assertEqual(wd.product_name(d), name)

    def test_messages_use_the_product_name(self):
        group = "326D29E1-E8AC-4D6E-BD52-753C93AE5386"
        source = os.path.join(HERE, "..", "tools", "whole-disk", "aurora_whole_disk.py")
        with tempfile.TemporaryDirectory() as d:
            shutil.copy(source, d)
            with open(os.path.join(d, "product"), "w", encoding="utf-8") as f:
                f.write("Omarchy\n")
            code = ("import aurora_whole_disk as wd, sys\n"
                    f"print(wd.owner_problem(False, None, {group!r})['problem'])\n"
                    f"print(wd.owner_problem(True, None, {group!r})['problem'])\n"
                    "print(wd.OWNER_PHASES['creating'])\n"
                    "print(wd.CLAIM_NAME)\n")
            env = dict(os.environ, PYTHONPATH=os.pathsep.join(
                [d, os.path.join(HERE, "..", "asahi_firmware")]))
            out = subprocess.run([sys.executable, "-c", code], env=env, check=True,
                                 capture_output=True, text=True).stdout
        self.assertIn("no Omarchy Recovery", out)
        self.assertIn("Omarchy Installer → Utilities → Create Recovery Account…", out)
        self.assertIn("Open Omarchy Installer", out)
        # The partition name on disk is not a message: it never changes.
        self.assertEqual(out.splitlines()[-1], "Aurora (from macOS)")
        self.assertEqual(out.replace("Aurora (from macOS)", "").count("Aurora"), 0)


class StartupMarkers(unittest.TestCase):
    def test_synthetic_apfs_marker_absent_present_and_unreadable(self):
        with tempfile.TemporaryDirectory() as directory:
            image = os.path.join(directory, "container.img")
            for marked in (False, True):
                with open(image, "wb") as f:
                    f.write(fx.container(fx.MAC_VOLUMES, startup_marker=marked))
                vols = wd.container_info(image)
                self.assertEqual(wd.looks_like_macos(vols), not marked)
                self.assertIsNone(wd.macos_problem(vols))
            # Damage the fs tree without touching the container or volume roles.
            with open(image, "r+b") as f:
                f.seek(-1, os.SEEK_END)
                f.write(b"\x01")
            with self.assertRaisesRegex(wd.apfs_ro.ApfsError, "bad checksum"):
                wd.container_info(image)


@unittest.skipUnless(shutil.which("sfdisk"), "needs sfdisk")
class WholeDiskImage(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.img = os.path.join(self.dir, "disk.img")
        with open(self.img, "wb") as f:
            f.truncate(15 << 30)
        subprocess.run(["sfdisk", "--quiet", self.img], input=fx.sfdisk_script(512),
                       text=True, check=True)
        self.gpt = wd.read_gpt(self.img)
        self.byname = {p["name"]: p for p in self.gpt["parts"]}
        with open(self.img, "r+b") as f:
            for name, vols in fx.CONTENTS.items():
                f.seek(self.byname[name]["start"])
                f.write(fx.container(vols))
        self.chosen = os.path.join(self.dir, "chosen")
        os.mkdir(self.chosen)
        for k, v in {"asahi,efi-system-partition": self.byname["esp"]["uuid"].lower(),
                     "apfs-preboot-uuid": fx.STUB_GROUP.upper(),
                     "asahi,system-fw-version": "26.6.2", "asahi,os-fw-version": "13.5",
                     "asahi,iboot1-version": "mBoot-18000.161.10"}.items():
            with open(os.path.join(self.chosen, k), "wb") as f:
                f.write(v.encode() + b"\0")

    def tearDown(self):
        shutil.rmtree(self.dir)

    def inspect(self, node):
        p = next(p for p in self.gpt["parts"] if p["node"] == node)
        c = apfs_ro.Container(Slice(self.img, p["start"]))
        return [{"name": v.name, "role": v.role, "group": v.group.upper(),
                 "encrypted": v.encrypted} for v in c.volumes()]

    def test_classify_finds_macos_and_own_container(self):
        layout = wd.classify(self.gpt, wd.read_chosen(self.chosen), self.inspect)
        self.assertEqual(layout["macos"]["uuid"], self.byname["macos"]["uuid"])
        self.assertEqual(layout["own"]["uuid"], self.byname["stub"]["uuid"])
        self.assertEqual(wd.system_name(layout["macos"]), "Macintosh HD")
        self.assertEqual(layout["others"], [])

    def test_plan_text_lists_deleted_and_kept(self):
        chosen = wd.read_chosen(self.chosen)
        layout = wd.classify(self.gpt, chosen, self.inspect)
        text = wd.plan_text(self.gpt, chosen, layout)
        self.assertIn("RECOVERY WOULD DELETE", text)
        self.assertIn("“Macintosh HD”", text)
        self.assertIn("every volume in it:", text)
        for vol in ("“Data” (Data)", "“Update” (Update)", "“VM” (VM)", "“Preboot” (Preboot)"):
            self.assertIn(vol, text)
        for kept in ("Apple system container", "Aurora startup container “Aurora”",
                     "Aurora EFI partition", "Apple System Recovery", "26.6.2"):
            self.assertIn(kept, text)

    def test_plan_refuses_without_owner(self):
        a = types.SimpleNamespace(chosen=self.chosen, disk=self.img)
        orig = wd.container_info
        wd.container_info = self.inspect
        try:
            out = io.StringIO()
            with contextlib.redirect_stdout(out), mock.patch.object(wd, "check_removal_space") as space:
                rc = wd.cmd_plan(a, owner=lambda node, group: {"recovery": True, "account": None,
                                                         "phase": None,
                                                         "problem": "no recovery account"})
            space.assert_not_called()
            self.assertEqual(rc, 3)
            self.assertIn("macOS can't be removed yet: no recovery account", out.getvalue())
            out = io.StringIO()
            with contextlib.redirect_stdout(out), mock.patch.object(wd, "check_removal_space") as space:
                rc = wd.cmd_plan(a, owner=lambda node, group: {"recovery": True, "account": "owner",
                                                         "phase": "finalized", "problem": None})
            space.assert_called_once()
            self.assertEqual(rc, 0)
            self.assertIn("'/Volumes/Aurora/aura' remove-macos --dry-run", out.getvalue())
            self.assertIn("Owner for future startup changes: owner", out.getvalue())
            self.assertIn("Utilities → Remove macOS…", out.getvalue())
            out = io.StringIO()
            with contextlib.redirect_stdout(out), mock.patch.object(
                    wd, "check_removal_space", side_effect=wd.Refusal("no copy space")):
                rc = wd.cmd_plan(a, owner=lambda node, group: {"recovery": True, "account": "owner",
                                                              "phase": "finalized", "problem": None})
            self.assertEqual(rc, 3)
            self.assertIn("Keep macOS", out.getvalue())
            self.assertIn("no copy space", out.getvalue())
            self.assertNotIn("remove-macos", out.getvalue())
            self.assertNotIn("Utilities →", out.getvalue())
        finally:
            wd.container_info = orig

    def test_real_owner_state_on_synthetic_stub_refuses(self):
        # The synthetic stub has no file tree: no Aurora Recovery, so no.
        state = wd.owner_state(Slice(self.img, self.byname["stub"]["start"]))
        self.assertFalse(state["recovery"])
        self.assertTrue(state["problem"])

    def remove_macos(self):
        """What Recovery's deleteContainer leaves: no macOS partition, the
        removal record Recovery writes (MacOSRemoval.claimRecord)."""
        m = self.byname["macos"]
        n = m["node"][len(self.img):]
        subprocess.run(["sfdisk", "--quiet", "--delete", self.img, n], check=True)
        isc = self.byname["isc"]
        record = {"schema": 1, "phase": "removed", "removedPartitionUUID": m["uuid"],
                  "removedContainerUUID": "22222222-2222-4222-8222-222222222222",
                  "removedOffset": m["start"], "removedSize": m["size"],
                  "freeOffset": isc["start"] + isc["size"],
                  "freeSize": self.byname["stub"]["start"] - isc["start"] - isc["size"],
                  "installationStoreUUID": self.byname["stub"]["uuid"],
                  "espUUID": self.byname["esp"]["uuid"], "removedAt": "2026-11-21T00:00:00Z"}
        return record

    def test_claim_plan_after_removal(self):
        record = self.remove_macos()
        gpt = wd.read_gpt(self.img)
        self.gpt = gpt
        layout, start, size, resume = wd.claim_plan(gpt, wd.read_chosen(self.chosen), record,
                                                    self.inspect)
        self.assertIsNone(resume)
        self.assertIsNone(layout["macos"])
        self.assertEqual(start, self.byname["macos"]["start"])
        self.assertEqual(size, self.byname["macos"]["size"])

    def test_claim_refusals(self):
        chosen = wd.read_chosen(self.chosen)
        record = self.remove_macos()
        gpt = wd.read_gpt(self.img)
        self.gpt = gpt
        for change, text in [({"phase": "removing"}, "not one this tool knows"),
                             ({"espUUID": self.byname["boot"]["uuid"]}, "another installation"),
                             ({"removedPartitionUUID": self.byname["root"]["uuid"]},
                              "still on the disk"),
                             ({"installationStoreUUID": self.byname["root"]["uuid"]},
                              "another startup container"),
                             ({"freeOffset": self.byname["stub"]["start"]}, "extents"),
                             ({"freeSize": record["freeSize"] - 4096,
                               "removedSize": record["removedSize"] - 4096}, "no longer free")]:
            with self.subTest(change=change):
                with self.assertRaisesRegex(wd.Refusal, text):
                    wd.claim_plan(gpt, chosen, dict(record, **change), self.inspect)

    def append_claim(self, start, size):
        sector = self.gpt["sector"]
        spec = (f"start={start // sector}, size={size // sector}, type={wd.LINUX}, "
                f"name=\"{wd.CLAIM_NAME}\"\n")
        subprocess.run(["sfdisk", "--quiet", "--append", self.img], input=spec, text=True,
                       check=True)
        self.gpt = wd.read_gpt(self.img)

    def test_claim_resumes_after_partition_added(self):
        """A claim that stopped after sfdisk --append finishes on the same
        partition; anything else over the range refuses."""
        chosen = wd.read_chosen(self.chosen)
        record = self.remove_macos()
        gpt = wd.read_gpt(self.img)
        self.gpt = gpt
        _, start, size, _ = wd.claim_plan(gpt, chosen, record, self.inspect)
        self.append_claim(start, size)
        _, _, _, resume = wd.claim_plan(self.gpt, chosen, record, self.inspect)
        self.assertEqual((resume["start"], resume["size"]), (start, size))
        other = json.loads(json.dumps(self.gpt))
        for p in other["parts"]:
            if p["start"] == start:
                p["name"] = "someone else's"
        with self.assertRaisesRegex(wd.Refusal, "no longer free"):
            wd.claim_plan(other, chosen, record, self.inspect)

    def test_interrupted_claim_must_match_the_whole_gap(self):
        chosen = wd.read_chosen(self.chosen)
        record = self.remove_macos()
        size = record["freeSize"] - MIB
        self.append_claim(record["freeOffset"], size)
        with self.assertRaisesRegex(wd.Refusal, "no longer free"):
            wd.claim_plan(self.gpt, chosen, record, self.inspect)
        # Even if the record agrees with the short partition, removing it
        # from the layout reveals a larger gap between the kept partitions.
        short = dict(record, freeSize=size, removedSize=size)
        with self.assertRaisesRegex(wd.Refusal, "no longer free"):
            wd.claim_plan(self.gpt, chosen, short, self.inspect)

    def test_malformed_records_refuse(self):
        chosen = wd.read_chosen(self.chosen)
        record = self.remove_macos()
        gpt = wd.read_gpt(self.img)
        self.gpt = gpt
        for key in ("espUUID", "freeOffset", "freeSize", "installationStoreUUID",
                    "removedPartitionUUID", "removedContainerUUID", "removedOffset", "removedSize"):
            with self.subTest(missing=key):
                broken = {k: v for k, v in record.items() if k != key}
                with self.assertRaisesRegex(wd.Refusal, "incomplete"):
                    wd.claim_plan(gpt, chosen, broken, self.inspect)
        for change in ({"schema": True}, {"freeSize": "lots"}, {"freeSize": str(record["freeSize"])},
                       {"freeSize": record["freeSize"] + 0.75}, {"freeSize": 1 << 80},
                       {"removedOffset": True}, {"removedOffset": record["freeOffset"] - 512},
                       {"removedSize": 0}, {"removedSize": record["freeSize"] - 1}):
            with self.subTest(change=change), self.assertRaises(wd.Refusal):
                wd.claim_plan(gpt, chosen, dict(record, **change), self.inspect)
        with self.assertRaisesRegex(wd.Refusal, "not one this tool knows"):
            wd.claim_plan(gpt, chosen, ["schema", 1], self.inspect)
        bad = os.path.join(self.dir, "removed.json")
        with open(bad, "w") as f:
            f.write("{not json")
        with self.assertRaisesRegex(wd.Refusal, "unreadable"):
            wd.read_record(bad)

    def test_macos_container_with_extra_volumes_refuses(self):
        chosen = wd.read_chosen(self.chosen)
        for extra, text in [([("Photos", "None", None, False)], "“Photos”.*isn't part of macOS"),
                            ([("Macintosh HD 2", "System", "99999999-9999-4999-8999-999999999999", False)],
                             "2 System volumes"),
                            ([("VM 2", "VM", None, False)], "more than one VM volume")]:
            with self.subTest(extra=extra[0][0]):
                with open(self.img, "r+b") as f:
                    f.seek(self.byname["macos"]["start"])
                    f.write(fx.container(fx.MAC_VOLUMES + extra))
                with self.assertRaisesRegex(wd.Refusal, "holds macOS together with something "
                                            "else: .*" + text):
                    wd.classify(self.gpt, chosen, self.inspect)

    def test_duplicate_apple_containers_refuse(self):
        chosen = wd.read_chosen(self.chosen)
        two = json.loads(json.dumps(self.gpt))
        for p in two["parts"]:
            if p["name"] == "boot":
                p["type"] = wd.RECOVERY
        with self.assertRaisesRegex(wd.Refusal, "more than one Apple system or Recovery"):
            wd.classify(two, chosen, self.inspect)
        dup = json.loads(json.dumps(self.gpt))
        dup["parts"][4]["uuid"] = dup["parts"][5]["uuid"]
        with self.assertRaisesRegex(wd.Refusal, "share a UUID"):
            wd.classify(dup, chosen, self.inspect)

    def test_owner_needs_finalized_account_of_this_group(self):
        group = wd.norm(fx.STUB_GROUP)

        def pointer(phase, grp=fx.STUB_GROUP):
            return json.dumps({"username": "owner", "phase": phase,
                               "target": {"groupUUID": grp}}).encode()
        self.assertIsNone(wd.owner_problem(True, pointer("finalized"), group)["problem"])
        for phase, text in [("allocating", "wasn't finished"), ("creating", "wasn't finished"),
                            ("prepared", "Startup Disk"), ("awaiting-ownership", "Startup Disk"),
                            ("odd", "unknown state")]:
            with self.subTest(phase=phase):
                problem = wd.owner_problem(True, pointer(phase), group)["problem"]
                self.assertIn(text, problem)
                if phase in ("allocating", "creating", "prepared", "awaiting-ownership"):
                    self.assertIn("finish-recovery-account", problem)
        other = pointer("finalized", "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")
        self.assertIn("another installation", wd.owner_problem(True, other, group)["problem"])
        self.assertIn("unreadable", wd.owner_problem(True, b"{oops", group)["problem"])
        self.assertIn("unreadable", wd.owner_problem(True, b"[1]", group)["problem"])
        self.assertIn("no recovery account", wd.owner_problem(True, None, group)["problem"])
        self.assertIn("no Aurora Recovery", wd.owner_problem(False, pointer("finalized"),
                                                             group)["problem"])
        self.assertIn("still marked as installing",
                      wd.owner_problem(True, pointer("finalized"), group,
                                       promoted=False)["problem"])
        self.assertIn("Preboot recovery metadata is incomplete",
                      wd.owner_problem(True, pointer("finalized"), group,
                                       promoted=True,
                                       preboot_missing=["CryptoUserInfo.plist"])["problem"])
        self.assertIsNone(
            wd.owner_problem(True, pointer("finalized"), group,
                             promoted=True, preboot_missing=[])["problem"])

    def test_aurora_stub_with_update_volume_not_misclassified_as_macos(self):
        chosen = wd.read_chosen(self.chosen)
        slot_group = "78A69912-55FA-4775-B4CF-8F1F27E04585"
        slot_vols = [
            {"name": "Aurora 27.2 - Data", "role": 0x40, "group": slot_group,
             "encrypted": True, "aurora_stub": False},
            {"name": "Aurora 27.2", "role": 0x1, "group": slot_group,
             "encrypted": False, "aurora_stub": True},
            {"name": "Preboot", "role": 0x10, "group": "0" * 32,
             "encrypted": False, "aurora_stub": False},
            {"name": "Recovery", "role": 0x4, "group": "0" * 32,
             "encrypted": False, "aurora_stub": False},
            {"name": "Update", "role": 0xC0, "group": "0" * 32,
             "encrypted": False, "aurora_stub": False},
        ]
        gpt = json.loads(json.dumps(self.gpt))
        for p in gpt["parts"]:
            if p["name"] == "boot":
                p["type"] = wd.APFS
        boot_node = next(p["node"] for p in gpt["parts"] if p["name"] == "boot")
        layout = wd.classify(
            gpt, chosen,
            lambda n: slot_vols if n == boot_node else self.inspect(n))
        self.assertEqual(layout["macos"]["uuid"], self.byname["macos"]["uuid"])
        self.assertEqual([o["node"] for o in layout["others"]], [boot_node])

    def test_only_an_absent_startup_marker_allows_macos_classification(self):
        chosen = wd.read_chosen(self.chosen)
        volumes = [types.SimpleNamespace(**v) for v in self.inspect(self.byname["macos"]["node"])]
        system = next(v for v in volumes if v.role == wd.apfs_ro.ROLE_SYSTEM)
        system.incompat = 0
        system.resolve = wd.apfs_ro.Volume.resolve.__get__(system)
        system.children = mock.Mock(return_value={})

        def inspect(node):
            if node != self.byname["macos"]["node"]:
                return self.inspect(node)
            with mock.patch.object(wd.apfs_ro, "Container") as reader:
                reader.return_value.volumes.return_value = volumes
                return wd.container_info(self.img)

        layout = wd.classify(self.gpt, chosen, inspect)
        self.assertEqual(layout["macos"]["uuid"], self.byname["macos"]["uuid"])
        system.children.return_value = {"Finish Installation.app": (44, 4)}
        self.assertIsNone(wd.classify(self.gpt, chosen, inspect)["macos"])
        system.children.return_value = {"Aurora": (42, 10)}  # link in a marker path
        with self.assertRaisesRegex(wd.Refusal, "not a directory"):
            wd.classify(self.gpt, chosen, inspect)
        for error in (OSError("I/O error"), wd.apfs_ro.ApfsError("bad tree"), KeyError("entry")):
            with self.subTest(error=error):
                system.children.side_effect = error
                with self.assertRaisesRegex(wd.Refusal, "couldn't be read"):
                    wd.classify(self.gpt, chosen, inspect)

    def test_owner_state_checks_promotion_and_preboot_plists(self):
        import plistlib
        from unittest import mock

        group = wd.norm(fx.STUB_GROUP)
        uid = "99999999-1111-4222-8333-444444444444"
        pointer = json.dumps({
            "username": "aurora-owner",
            "generatedUID": uid,
            "phase": "finalized",
            "target": {"groupUUID": group},
        }).encode()
        sys_files = {
            "/Aurora/Recovery/State/installation.json": b'{"status":"installed"}',
            "/Aurora/Recovery/account-target.json": pointer,
            "/aura": b"bin",
            "/System/Library/CoreServices/SystemVersion.plist": b"<plist/>",
        }
        preboot_files = {
            f"/{group}/var/db/AdminUserRecoveryInfo.plist": plistlib.dumps(
                {"aurora-owner": {"GeneratedUID": uid}}),
            f"/{group}/var/db/AllUsersInfo.plist": plistlib.dumps([{"GeneratedUID": uid}]),
            f"/{group}/var/db/CryptoUserInfo.plist": plistlib.dumps({uid: {"UserName": "aurora-owner"}}),
            f"/{group}/var/db/secureaccesstoken.plist": plistlib.dumps({"SecureAccessToken": b"tok"}),
        }

        class FakeVol:
            def __init__(self, files):
                self._files = files

            def resolve(self, path):
                if path not in self._files:
                    raise wd.apfs_ro.ApfsPathNotFound(path)
                return (path, 0)

            def read_file(self, ino):
                return self._files[ino]

        class FakeContainer:
            def __init__(self, s_files, p_files):
                self._s, self._p = FakeVol(s_files), FakeVol(p_files)

            def volume(self, role=None):
                if role == wd.apfs_ro.ROLE_SYSTEM:
                    return self._s
                if role == wd.ROLE_PREBOOT:
                    return self._p
                raise KeyError(role)

        with mock.patch.object(wd.apfs_ro, "Container",
                               return_value=FakeContainer(sys_files, preboot_files)):
            self.assertIsNone(wd.owner_state("/dev/null", group)["problem"])

        for marker in ("/.IAPhysicalMedia", "/System/Library/CoreServices/SystemVersion-disabled.plist"):
            with self.subTest(marker=marker):
                container = FakeContainer(sys_files, preboot_files)
                resolve = container._s.resolve

                def unreliable_lookup(path):
                    if path == marker:
                        raise OSError("I/O error")
                    return resolve(path)

                with mock.patch.object(wd.apfs_ro, "Container", return_value=container):
                    container._s.resolve = unreliable_lookup
                    self.assertIn("unreadable", wd.owner_state("/dev/null", group)["problem"])

        for key in ("generatedUID", "phase", "username", "target"):
            with self.subTest(key=key):
                invalid = json.loads(pointer)
                invalid[key] = ["unexpected"]
                files = dict(sys_files)
                files["/Aurora/Recovery/account-target.json"] = json.dumps(invalid).encode()
                with mock.patch.object(wd.apfs_ro, "Container",
                                       return_value=FakeContainer(files, preboot_files)):
                    self.assertIsNotNone(wd.owner_state("/dev/null", group)["problem"])

        installing = dict(sys_files)
        installing["/.IAPhysicalMedia"] = b"<plist/>"
        with mock.patch.object(wd.apfs_ro, "Container",
                               return_value=FakeContainer(installing, preboot_files)):
            self.assertIn("still marked as installing",
                          wd.owner_state("/dev/null", group)["problem"])

        missing_token = dict(preboot_files)
        del missing_token[f"/{group}/var/db/secureaccesstoken.plist"]
        with mock.patch.object(wd.apfs_ro, "Container",
                               return_value=FakeContainer(sys_files, missing_token)):
            prob = wd.owner_state("/dev/null", group)["problem"]
            self.assertIn("Preboot recovery metadata is incomplete", prob)
            self.assertIn("secureaccesstoken.plist", prob)

    def test_no_macos_and_two_macos(self):
        chosen = wd.read_chosen(self.chosen)
        two = json.loads(json.dumps(self.gpt))
        # A second full macOS in what was the boot partition: ambiguous, refused.
        with open(self.img, "r+b") as f:
            f.seek(self.byname["boot"]["start"])
            f.write(fx.container(fx.MAC_VOLUMES))
        for p in two["parts"]:
            if p["name"] == "boot":
                p["type"] = wd.APFS
        with self.assertRaisesRegex(wd.Refusal, "2 macOS installations"):
            wd.classify(two, chosen, self.inspect)
        self.remove_macos()
        self.gpt = wd.read_gpt(self.img)
        self.assertIsNone(wd.classify(self.gpt, chosen, self.inspect)["macos"])

    def test_layout_refusals(self):
        chosen = wd.read_chosen(self.chosen)
        bad_first = json.loads(json.dumps(self.gpt))
        bad_first["parts"][0]["type"] = wd.APFS
        with self.assertRaisesRegex(wd.Refusal, "iSC container first"):
            wd.classify(bad_first, chosen, self.inspect)
        no_last = json.loads(json.dumps(self.gpt))
        no_last["parts"].pop()
        with self.assertRaisesRegex(wd.Refusal, "System Recovery last"):
            wd.classify(no_last, chosen, self.inspect)
        other = dict(wd.read_chosen(self.chosen), group="AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")
        with self.assertRaisesRegex(wd.Refusal, "startup container isn't on this disk"):
            wd.classify(self.gpt, other, self.inspect)
        other = dict(wd.read_chosen(self.chosen), esp=self.byname["boot"]["uuid"])
        with self.assertRaisesRegex(wd.Refusal, "EFI partition isn't on this disk"):
            wd.classify(self.gpt, other, self.inspect)

    def test_chosen_aurora_names_first(self):
        # setUp writes the legacy asahi, names (LEGACY-ASAHI(2027-02-28)); aurora, ones win.
        legacy = wd.read_chosen(self.chosen)
        self.assertEqual((legacy["os_fw"], legacy["system_fw"], legacy["iboot1"]),
                         ("13.5", "26.6.2", "mBoot-18000.161.10"))
        for k, v in {"aurora,efi-system-partition": U["esp"], "aurora,os-fw-version": "27.2",
                     "aurora,system-fw-version": "27.2.1", "aurora,iboot1-version": "iBoot-2"}.items():
            with open(os.path.join(self.chosen, k), "wb") as f:
                f.write(v.encode() + b"\0")
        new = wd.read_chosen(self.chosen)
        self.assertEqual((new["esp"], new["os_fw"], new["system_fw"], new["iboot1"]),
                         (wd.norm(U["esp"]), "27.2", "27.2.1", "iBoot-2"))
        for k in ("efi-system-partition", "os-fw-version", "system-fw-version", "iboot1-version"):
            os.unlink(os.path.join(self.chosen, "asahi," + k))
        self.assertEqual(wd.read_chosen(self.chosen), new)

    def test_chosen_degenerate_aurora_falls_back_to_legacy(self):
        # Empty, leading-NUL, whitespace, non-ASCII, or malformed aurora,* must not mask valid asahi,*.
        for bad_esp in (b"", b"\0", b"  \n\0", b"\0" + U["esp"].encode(), b"not-a-uuid\0", b"\xff\xfe\0"):
            with open(os.path.join(self.chosen, "aurora,efi-system-partition"), "wb") as f:
                f.write(bad_esp)
            with open(os.path.join(self.chosen, "aurora,os-fw-version"), "wb") as f:
                f.write(b"\0ignored")
            got = wd.read_chosen(self.chosen)
            self.assertEqual(got["esp"], wd.norm(self.byname["esp"]["uuid"]))
            self.assertEqual(got["os_fw"], "13.5")

    def test_chosen_required(self):
        with self.assertRaisesRegex(wd.Refusal, "device tree"):
            wd.read_chosen(os.path.join(self.dir, "none"))


U = {"isc": "11111111-0000-4000-8000-000000000001", "macos": "11111111-0000-4000-8000-000000000002",
     "stub": "11111111-0000-4000-8000-000000000003", "esp": "11111111-0000-4000-8000-000000000004",
     "boot": "11111111-0000-4000-8000-000000000005", "root": "11111111-0000-4000-8000-000000000006",
     "recovery": "11111111-0000-4000-8000-000000000007", "new": "11111111-0000-4000-8000-000000000008",
     "swap": "11111111-0000-4000-8000-000000000009"}
NR = {"isc": 1, "macos": 2, "stub": 3, "esp": 4, "boot": 5, "root": 6, "recovery": 7, "new": 2,
      "swap": 8}
TYPE = dict((n, t) for n, t, _ in fx.LAYOUT)
TYPE.update(new=wd.LINUX, swap="0657FD6D-A4AB-43C4-84E5-0933C84B4F4F")


class V2Planner(unittest.TestCase):
    """The one-root-partition claim's decisions on partition tables as data:
    each stage a stopped claim can leave, and the refusals."""

    def setUp(self):
        # fx.LAYOUT after Recovery removed macOS, in MiB: name -> (start, size).
        self.rows, at = {}, 1
        for name, _, mib in fx.LAYOUT:
            if name != "macos":
                self.rows[name] = (at, mib)
            at += mib
        self.chosen = {"esp": wd.norm(U["esp"]), "group": wd.norm(fx.STUB_GROUP)}
        self.record = {"schema": 1, "phase": "removed", "removedPartitionUUID": U["macos"],
                       "removedContainerUUID": "22222222-2222-4222-8222-222222222222",
                       "removedOffset": 513 * MIB, "removedSize": 6144 * MIB,
                       "freeOffset": 513 * MIB, "freeSize": 6144 * MIB,
                       "installationStoreUUID": U["stub"], "espUUID": U["esp"]}

    def gpt(self, rows=None, unit=MIB):
        parts = []
        for name, (start, size) in (rows or self.rows).items():
            parts.append({"node": f"/dev/d{NR[name]}", "start": start * unit, "size": size * unit,
                          "type": TYPE[name].upper(), "uuid": wd.norm(U[name]),
                          "name": wd.CLAIM_NAME if name == "new" else name, "attrs": ""})
        parts.sort(key=lambda p: p["start"])
        last = max(15 << 30, parts[-1]["start"] + parts[-1]["size"])
        return {"disk": "/dev/d", "sector": 4096, "first": MIB, "last": last, "parts": parts}

    def inspect(self, node):
        vols = {"/dev/d1": fx.ISC_VOLUMES, "/dev/d3": fx.STUB_VOLUMES, "/dev/d7": fx.RECOVERY_VOLUMES}
        return [{"name": n, "role": fx.ROLE[r], "group": (g or "0" * 8 + "-0000-0000-0000-" + "0" * 12)
                 .upper(), "encrypted": e} for n, r, g, e in vols[node]]

    def stage(self, rows=None, v2=None, devs=("/dev/d6",), record=None):
        return wd.v2_stage(self.gpt(rows), self.chosen, record or self.record, v2, devs, self.inspect)

    def test_encrypted_capacity_before_removal(self):
        rows = dict(self.rows, macos=(513, 6144), root=(9217, 8192), recovery=(17409, 1024))
        gpt = self.gpt(rows)
        original = json.dumps(gpt)
        layout = {"macos": gpt["parts"][1], "own": gpt["parts"][2], "others": []}
        crypt = dict(node="/dev/dm-9", part="/dev/d6", offset=16 * MIB, length=(8192 - 16) * MIB)
        limit = (6144 - 16 - 1024) * MIB
        fs = dict(path=crypt["node"], size=crypt["length"], used=limit, devid="3")
        minimum = subprocess.CompletedProcess([], 0, "4294967296 bytes (4.00GiB)\n", "")
        with mock.patch.object(wd, "run", side_effect=AssertionError("unexpected command")), \
                mock.patch.object(wd.subprocess, "run", return_value=minimum) as inspect, \
                mock.patch.object(wd, "root_crypt", return_value=crypt), \
                mock.patch.object(wd, "root_devices", return_value=[crypt["part"]]), \
                mock.patch.object(wd, "stale_parts", return_value=[]) as stale, \
                mock.patch.object(wd, "btrfs_devs", return_value=[fs]), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            wd.check_removal_space(gpt, self.chosen, layout, "/fixture")
            self.assertEqual(inspect.call_args.args[0],
                             ["btrfs", "inspect-internal", "min-dev-size", "--id", "3", "/fixture"])
            self.assertIn("cannot be copied in full", out.getvalue())
            self.assertIn(f"shrink btrfs to {(6144 - 16) * MIB:,} bytes", out.getvalue())
            self.assertIn(f"{limit:,} bytes", out.getvalue())
            fs["used"] += 1
            inspect.reset_mock()
            with self.assertRaisesRegex(wd.Refusal, "Allocation exceeds this by 1 byte") as refused:
                wd.check_removal_space(gpt, self.chosen, layout, "/fixture")
            self.assertIn("occupied physical space could not be confirmed", str(refused.exception))
            self.assertIn("minimum device size is 4,294,967,296 bytes", str(refused.exception))
            self.assertEqual([c.args[0] for c in inspect.call_args_list], [
                ["btrfs", "--format", "json", "filesystem", "df", "--raw", "/fixture"],
                ["btrfs", "inspect-internal", "min-dev-size", "--id", "3", "/fixture"]])
            stale.return_value = ["/dev/d6"]
            with self.assertRaisesRegex(wd.Refusal, "kernel partition geometry"):
                wd.check_removal_space(gpt, self.chosen, layout, "/fixture")
            with self.assertRaisesRegex(wd.Refusal, "directly after"):
                wd.check_removal_space(gpt, self.chosen, dict(layout, macos=layout["own"]), "/fixture")

            # The original fixture fits in full and needs no shrink estimate.
            stale.return_value = []
            direct = self.gpt(dict(self.rows, macos=(513, 6144)))
            crypt["length"] = (4096 - 16) * MIB
            fs.update(size=crypt["length"], used=2 << 30)
            inspect.reset_mock()
            with contextlib.redirect_stdout(io.StringIO()) as summary:
                wd.check_removal_space(direct, self.chosen, layout, "/fixture")
            self.assertNotIn("cannot be copied", summary.getvalue())
            self.assertNotIn("shrink btrfs", summary.getvalue())
            inspect.assert_not_called()
        self.assertEqual(original, json.dumps(gpt))

    def test_plan_packs_partitions_after_isc(self):
        st = self.stage()
        self.assertEqual((st["stage"], st["next"]), ("initial", "stub"))
        plan = st["plan"]
        self.assertEqual({k: (m["from"] // MIB, m["to"] // MIB) for k, m in plan["moves"].items()},
                         {"stub": (6657, 513), "esp": (7681, 1537), "boot": (8193, 2049)})
        self.assertEqual(plan["newRoot"], {"start": 3073 * MIB, "size": 6144 * MIB})
        self.assertEqual(plan["root"], {"uuid": wd.norm(U["root"]), "name": "root",
                                        "start": 9217 * MIB, "end": 13313 * MIB})

    def walk(self, migrate=True):
        """Every state a claim passes through, with the stage it must give."""
        plan = self.stage()["plan"]
        v2 = dict(self.record, phase="moving-stub", v2=plan, migrate=migrate)
        rows = dict(self.rows)
        out = []
        for k in wd.MOVED:
            rows[k] = (plan["moves"][k]["to"] // MIB, rows[k][1])
            out.append((dict(rows), ("/dev/d6",)))
        rows["new"] = (3073, 6144)
        out.append((dict(rows), ("/dev/d6",)))
        out.append((dict(rows), ("/dev/d6", "/dev/d2")))
        if migrate:
            out.append((dict(rows), ("/dev/d2",)))
            del rows["root"]
            rows["new"] = (3073, 6144 + 4096)
            merged = dict(rows)
            out.append((merged, ("/dev/d2",)))
        return plan, v2, out

    def test_each_stopped_state_continues(self):
        plan, v2, states = self.walk()
        want = ["move", "move", "root-create", "root-add", "root-remove", "root-merge",
                "root-resize"]
        got = []
        for rows, devs in states:
            if "new" in rows and "root" not in rows:
                # The merged entry has the old root's GPT UUID and name.
                gpt = self.gpt(rows)
                for p in gpt["parts"]:
                    if p["node"] == "/dev/d2":
                        p["uuid"], p["name"] = wd.norm(U["root"]), "root"
                st = wd.v2_stage(gpt, self.chosen, self.record, v2, devs, self.inspect)
            else:
                st = self.stage(rows, v2, devs)
            got.append(st["stage"])
        self.assertEqual(got, want)
        self.assertEqual(self.stage(states[0][0], v2)["next"], "esp")
        self.assertEqual(self.stage(states[1][0], v2)["next"], "boot")

    def test_root_kept_on_two_devices_finishes_without_migrating(self):
        _, v2, states = self.walk(migrate=False)
        rows, devs = states[-1]
        self.assertEqual(self.stage(rows, v2, devs)["stage"], "finish")
        with self.assertRaisesRegex(wd.Refusal, "devices aren't the ones"):
            self.stage(rows, v2, ("/dev/d2",))

    def test_initial_with_record_of_a_stopped_copy(self):
        plan = self.stage()["plan"]
        v2 = dict(self.record, phase="moving-stub", v2=plan)
        self.assertEqual(self.stage(v2=v2)["stage"], "initial")
        other = json.loads(json.dumps(plan))
        other["moves"]["stub"]["to"] += MIB
        with self.assertRaisesRegex(wd.Refusal, "another plan"):
            self.stage(v2=dict(v2, v2=other))

    def test_moved_state_needs_matching_record(self):
        plan, v2, states = self.walk()
        rows = states[0][0]
        with self.assertRaisesRegex(wd.Refusal, "no claim record"):
            self.stage(rows)
        bad = json.loads(json.dumps(v2))
        bad["v2"]["moves"]["stub"]["from"] += MIB
        with self.assertRaisesRegex(wd.Refusal, "recorded free extent"):
            self.stage(rows, bad)
        bad = json.loads(json.dumps(v2))
        bad["v2"]["moves"]["esp"]["from"] += MIB
        with self.assertRaisesRegex(wd.Refusal, "EFI partition isn't where claimed.json says"):
            self.stage(rows, bad)
        out_of_order = dict(self.rows, esp=(1537, 512))
        with self.assertRaisesRegex(wd.Refusal, "aren't where a claim|isn't the first"):
            self.stage(out_of_order, v2)
        strange = dict(rows, root=(9217, 4000))
        with self.assertRaisesRegex(wd.Refusal, "root partition changed"):
            self.stage(strange, v2)

    def test_refusals_before_anything_moves(self):
        cases = [
            # The hole after the stub, not before it, with no claim that moved it.
            (dict(self.rows, stub=(513, 1024)), {"freeOffset": 1537 * MIB, "removedOffset": 1537 * MIB},
             ("/dev/d6",), "no claim record"),
            # Recovery's record names other space than the hole before the stub.
            (self.rows, {"freeOffset": 1025 * MIB, "removedOffset": 1025 * MIB}, ("/dev/d6",),
             "directly before the startup container"),
            (self.rows, {"freeSize": 6143 * MIB, "removedSize": 6143 * MIB}, ("/dev/d6",),
             "directly before the startup container"),
            # Another partition between /boot and root.
            (dict(self.rows, swap=(9217, 1024), root=(10241, 3072)), {}, ("/dev/d6",),
             "has 5 partitions|aren't Linux"),
            # A gap between ESP and /boot.
            (dict(self.rows, boot=(8200, 1017)), {}, ("/dev/d6",), "next to each other"),
            # The root on two devices already.
            (self.rows, {}, ("/dev/d6", "/dev/d9"), "exactly one partition"),
            # /boot is part of the root file system.
            (self.rows, {}, ("/dev/d6", "/dev/d5"), "separate /boot"),
        ]
        for rows, change, devs, text in cases:
            with self.subTest(text=text):
                with self.assertRaisesRegex(wd.Refusal, text):
                    self.stage(rows, None, devs, dict(self.record, **change))

    def test_stub_bigger_than_hole_refuses(self):
        rows = {"isc": (1, 512), "stub": (1537, 2048), "esp": (3585, 512), "boot": (4097, 1024),
                "root": (5121, 4096), "recovery": (9217, 1024)}
        record = dict(self.record, freeSize=1024 * MIB, removedSize=1024 * MIB)
        with self.assertRaisesRegex(wd.Refusal, "overlap"):
            self.stage(rows, None, ("/dev/d6",), record)

    def test_real_m2_offsets(self):
        """The lab M2's table (4096-byte sectors, iSC ending off a MiB
        boundary): targets are 1 MiB aligned and nothing overlaps."""
        s = 4096
        rows = {"isc": (6, 128000), "stub": (44100394, 610304), "esp": (44710698, 128000),
                "boot": (44838698, 262144), "root": (45100842, 14867712),
                "recovery": (59968630, 1310709)}
        record = dict(self.record, freeOffset=128006 * s, freeSize=(44100394 - 128006) * s,
                      removedOffset=128006 * s, removedSize=(44100394 - 128006) * s)
        gpt = self.gpt(rows, unit=s)
        st = wd.v2_stage(gpt, self.chosen, record, None, ("/dev/d6",), self.inspect)
        moves = st["plan"]["moves"]
        self.assertTrue(all(m["to"] % MIB == 0 for m in moves.values()))
        self.assertEqual(moves["stub"]["to"], 501 * MIB)  # 128006 sectors rounded up
        self.assertEqual(st["plan"]["root"]["end"], (45100842 + 14867712) * s)
        self.assertEqual(st["plan"]["newRoot"]["start"],
                         wd.align_up(moves["boot"]["to"] + 262144 * s))

    def test_root_references(self):
        part = {"uuid": wd.norm(U["root"]), "name": "root", "node": "/dev/nvme0n1p6"}
        fs = "UUID=45d65ea5-9879-4d4a-9724-32ad24eed778 / btrfs subvol=root 0 0\n"
        self.assertEqual(wd.root_references([("/etc/fstab", fs),
                                             ("/proc/cmdline", "root=UUID=45d6 ro rhgb")], part), [])
        for text in (f"root=PARTUUID={U['root']} rw", "PARTLABEL=root / btrfs defaults 0 0",
                     'PARTLABEL="root" / btrfs', "root=/dev/nvme0n1p6",
                     f"/dev/disk/by-partuuid/{U['root']} / btrfs"):
            with self.subTest(text=text):
                self.assertTrue(wd.root_references([("f", text)], part))
        self.assertEqual(wd.root_references([("f", "root=/dev/nvme0n1p60 PARTLABEL=rootfs")],
                                            part), [])

    def test_root_fits(self):
        self.assertTrue(wd.root_fits(4 << 30, 6 << 30))
        self.assertFalse(wd.root_fits(int(5.5 * (1 << 30)), 6 << 30))

    def test_move_gate(self):
        self.assertTrue(wd.move_gate(self.gpt(), self.chosen))
        plan, v2, states = self.walk()
        self.assertTrue(wd.move_gate(self.gpt(states[0][0]), self.chosen))
        self.assertTrue(wd.move_gate(self.gpt(states[1][0]), self.chosen))
        # All three moved, the space now before the root: an encrypted root
        # is moved by `move` as well.
        self.assertTrue(wd.move_gate(self.gpt(states[2][0]), self.chosen))
        moved = dict(states[2][0])
        moved["root"] = (states[2][0]["boot"][0] + states[2][0]["boot"][1],
                         sum(states[2][0]["root"]) - sum(states[2][0]["boot"]))
        self.assertFalse(wd.move_gate(self.gpt(moved), self.chosen))
        with_macos = dict(self.rows, macos=(513, 6144))
        self.assertFalse(wd.move_gate(self.gpt(with_macos), self.chosen))


ATTRS = {"isc": 0x1000000000000021, "stub": 0x20, "recovery": 0x8000000000000004,
         "esp": 0x0000400000000000, "root": 0x0001000000000008}


@unittest.skipUnless(shutil.which("sfdisk"), "needs sfdisk")
class Initramfs(unittest.TestCase):
    def setUp(self):
        fixture = V2Planner()
        fixture.setUp()
        self.fixture = fixture
        self.gpt = fixture.gpt()
        self.root = dict(self.gpt["parts"][-2])
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = os.path.join(self.temp.name, wd.RECORD)
        self.done = os.path.join(self.temp.name, wd.DONE)
        self.record = dict(fixture.record, boot_mode="single_boot", one_shot_initramfs=True)
        wd.write_atomic(self.path, self.record)
        self.argv = ["initramfs", "--yes", "--disk", "/dev/d", "--esp-part", "/dev/d4",
                     "--root-part", "/dev/d6"]
        self.edits = []
        self.copies = []

        @contextlib.contextmanager
        def esp_mount(node, *args, **kwargs):
            self.assertEqual(node, "/dev/d4")
            yield self.temp.name

        def edit(disk, gpt, ops, before_store=None):
            if before_store is not None:
                before_store()
            rows = {p["uuid"]: dict(p) for p in gpt["parts"]}
            for op, uid, offset in ops:
                if op == "move":
                    rows[uid]["start"] = offset
                elif op == "extend":
                    rows[uid]["size"] = offset - rows[uid]["start"]
            self.edits.append(ops)
            self.gpt = dict(gpt, parts=sorted(rows.values(), key=lambda p: p["start"]))
            return self.gpt

        def direct(node, write=False):
            def copy(src, dst, size, progress=False):
                self.assertEqual(node, "/dev/d")
                self.assertTrue(write)
                self.copies.append((src, dst, size))
                return "verified"

            return types.SimpleNamespace(copy=copy, sha256=lambda off, size: "verified",
                                         close=lambda: None)

        patches = mock.patch.multiple(
            wd, read_chosen=lambda path: fixture.chosen, read_gpt=lambda disk: self.gpt,
            RUN_DIR=os.path.join(self.temp.name, "run"),
            container_info=fixture.inspect, esp_mounted=esp_mount,
            disk_locked=lambda disk: contextlib.nullcontext(),
            exclusive=lambda *args: contextlib.nullcontext(), gpt_edit=edit, Direct=direct,
            kernel_parts=lambda disk: {wd.partnum(p["node"]): (p["start"], p["size"])
                                       for p in self.gpt["parts"]},
            kernel_sync=mock.DEFAULT, initramfs_filesystem=lambda node: "ext4",
            initramfs_grow=mock.DEFAULT, require_enabled=lambda: None)
        self.mocks = patches.start()
        self.addCleanup(patches.stop)

    def run_initramfs(self, *flags):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            rc = wd.main(self.argv + list(flags))
        return rc, out.getvalue()

    def test_boot_mode_and_boolean_gate(self):
        for record in (dict(self.record, boot_mode="dual_boot"),
                       dict(self.record, one_shot_initramfs=False),
                       dict(self.record, one_shot_initramfs=1), {}):
            with self.subTest(record=record):
                wd.write_atomic(self.path, record)
                rc, message = self.run_initramfs()
                self.assertEqual(rc, 0, message)
                self.assertIn("skipping", message)
                self.assertEqual(wd.read_record(self.path), record)
        self.assertFalse(os.path.exists(self.done))
        self.assertEqual(self.edits, [])

    def test_stale_geometry_is_only_fatal_with_pending_initramfs_migration(self):
        stale = wd.StaleGeometry("test stale ESP")
        with mock.patch.object(wd, "require_geometry", side_effect=stale) as geometry:
            for record in (None, dict(self.record, boot_mode="dual_boot"),
                           dict(self.record, migrationBackend="userland")):
                if record is None:
                    os.unlink(self.path)
                else:
                    wd.write_atomic(self.path, record)
                rc, message = self.run_initramfs()
                self.assertEqual(rc, 0, message)
            geometry.assert_not_called()
            wd.write_atomic(self.path, self.record)
            rc, message = self.run_initramfs()
            self.assertEqual(rc, 3, message)
            geometry.assert_called_once_with("/dev/d", self.gpt["parts"][0])
        self.assertEqual(self.edits, [])

    def test_userland_fallback_counts_distinct_boots_and_stays_selected(self):
        def fallback(done=None, dry_run=False):
            record = wd.read_record(self.path)
            return wd.single_boot_userland(record, done, self.path, self.temp.name, dry_run)

        attempted = os.path.join(self.temp.name, wd.INITRAMFS_ATTEMPTED)
        with open(attempted, "w"):
            pass
        self.assertFalse(fallback())
        os.unlink(attempted)
        self.assertFalse(fallback(dry_run=True))
        self.assertFalse(fallback({"layout": "initramfs"}))
        self.assertEqual(wd.read_record(self.path), self.record)
        self.assertFalse(fallback())
        self.assertFalse(fallback())
        record = wd.read_record(self.path)
        self.assertEqual(record["missedInitramfsBoots"], 1)
        wd.write_atomic(self.path, dict(record, lastMissedInitramfsBoot="previous-boot"))
        self.assertTrue(fallback())
        self.assertEqual(wd.read_record(self.path)["missedInitramfsBoots"], 2)
        with open(attempted, "w"):
            pass
        self.assertTrue(fallback())
        rc, message = self.run_initramfs()
        self.assertEqual(rc, 0, message)
        self.assertIn("handed off to userland", message)
        self.assertEqual(self.edits, [])

    def test_luks_growth_is_pending_until_mounted_root_is_grown(self):
        with mock.patch.object(wd, "initramfs_filesystem", return_value="crypto_LUKS"):
            with mock.patch.object(wd, "test_stop", side_effect=lambda point: (
                    self.fail_at(point, "initramfs-claimed"))):
                rc, message = self.run_initramfs()
                self.assertEqual(rc, 2, message)
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 0, message)
        pending = os.path.join(self.temp.name, wd.LUKS_GROW)
        self.assertFalse(os.path.exists(self.path))
        part = self.gpt["parts"][-2]
        self.assertEqual(wd.read_record(pending), {"rootUUID": part["uuid"]})
        argv = ["--disk", "/dev/d", "--esp", self.temp.name,
                "claim", "--grow-luks", "--yes"]
        offset = 16 * MIB
        room = part["size"] - offset
        crypt = dict(part=part["node"], node="/dev/dm-0", name="cryptroot",
                     offset=offset, length=room - MIB)
        run = mock.Mock(return_value="btrfs\n")
        with (mock.patch.object(wd, "run", run),
              mock.patch.object(wd, "root_crypt", return_value=dict(crypt, part="/dev/wrong")),
              contextlib.redirect_stderr(io.StringIO()) as err):
            self.assertEqual(wd.main(argv), 2, err.getvalue())
            self.assertIn("not on the migrated partition", err.getvalue())
        self.assertTrue(os.path.exists(pending))
        run.reset_mock()
        with (mock.patch.object(wd, "run", run),
              mock.patch.object(wd, "root_crypt", return_value=crypt),
              mock.patch.object(wd, "crypt_mapping", return_value=dict(crypt, length=room)),
              mock.patch.object(wd, "btrfs_devs", return_value=[{"size": room}]),
              mock.patch.object(wd.os, "sync"), contextlib.redirect_stdout(io.StringIO()) as out):
            self.assertEqual(wd.main(argv), 0, out.getvalue())
            self.assertFalse(os.path.exists(pending))
            self.assertEqual(wd.main(argv), 0, out.getvalue())
        self.assertEqual(run.call_args_list, [
            mock.call(["findmnt", "-n", "-o", "FSTYPE", "--mountpoint", "/"]),
            mock.call(["cryptsetup", "resize", "cryptroot"]),
            mock.call(["btrfs", "filesystem", "resize", "max", "/"]),
        ])

    def test_single_boot_moves_extends_and_clears_marker_once(self):
        rc, message = self.run_initramfs("--dry-run")
        self.assertEqual(rc, 0, message)
        self.assertEqual(self.edits, [])
        self.assertFalse(os.path.exists(self.done))
        rc, message = self.run_initramfs()
        self.assertEqual(rc, 0, message)
        self.assertEqual(self.copies, [(6657 * MIB, 513 * MIB, 1024 * MIB),
                                       (7681 * MIB, 1537 * MIB, 512 * MIB),
                                       (8193 * MIB, 2049 * MIB, 1024 * MIB),
                                       (9217 * MIB, 3073 * MIB, 4096 * MIB)])
        root = self.gpt["parts"][-2]
        end = self.root["start"] + self.root["size"]
        self.assertEqual(root, dict(self.root, start=3073 * MIB, size=end - 3073 * MIB))
        self.assertEqual(self.edits[-1], [("move", root["uuid"], 3073 * MIB),
                                          ("extend", root["uuid"], end)])
        self.assertEqual(self.mocks["kernel_sync"].call_count, 4)
        self.mocks["initramfs_grow"].assert_called_once_with(root["node"], "ext4", wd.RUN_DIR)
        self.assertEqual(wd.read_record(self.done)["claimedPartitionUUID"], root["uuid"])
        self.assertFalse(os.path.exists(self.path))
        rc, message = self.run_initramfs()
        self.assertEqual(rc, 0, message)
        self.assertIn("No removal record", message)
        self.assertEqual(len(self.edits), 4)

    def test_post_switch_root_checksum_mismatch_returns_four(self):
        direct = wd.Direct

        def mismatching_root(node, write=False):
            dev = direct(node, write)
            if node == self.root["node"]:
                dev.sha256 = lambda off, size: "mismatch"
            return dev

        geometry = wd.require_geometry
        calls = []

        def later_stale(disk, part):
            calls.append(part["node"])
            if len(calls) > 10:
                raise wd.StaleGeometry("late geometry must not mask the mismatch")
            return geometry(disk, part)

        with mock.patch.object(wd, "Direct", side_effect=mismatching_root), \
                mock.patch.object(wd, "require_geometry", side_effect=later_stale):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 4, message)
        self.assertIn(f"{self.root['node']} doesn't read as the copy after the switch", message)
        self.assertEqual(len(calls), 10)
        self.assertEqual(len(self.edits), 4)
        self.assertEqual(wd.read_record(self.path), self.record)
        faulted = wd.read_record(self.done)
        self.assertEqual(faulted["phase"], "moving")
        self.assertEqual(faulted["fault"], "post-switch-mismatch")
        self.mocks["initramfs_grow"].assert_not_called()
        edits = len(self.edits)
        rc, message = self.run_initramfs()
        self.assertEqual(rc, 4, message)
        self.assertIn("doesn't read as the copy after the switch", message)
        self.assertEqual(len(self.edits), edits)
        self.mocks["initramfs_grow"].assert_not_called()

    def test_resumes_after_copy_switch_or_growth_failure(self):
        with mock.patch.object(wd, "test_stop", side_effect=lambda point: (
                self.fail_at(point, "table-esp"))):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 4, message)
        self.assertEqual(len(self.edits), 2)
        self.assertTrue(os.path.exists(self.path))
        grow = self.mocks["initramfs_grow"]
        grow.side_effect = wd.Refusal("growth failed")
        rc, message = self.run_initramfs()
        self.assertEqual(rc, 2, message)
        self.assertIn("growth failed", message)
        self.assertEqual(len(self.edits), 4)
        self.assertEqual(wd.read_record(self.done)["phase"], "moving")
        grow.side_effect = None
        with mock.patch.object(wd, "test_stop", side_effect=lambda point: (
                self.fail_at(point, "initramfs-claimed"))):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 2, message)
        self.assertEqual(wd.read_record(self.done)["phase"], "claimed")
        rc, message = self.run_initramfs()
        self.assertEqual(rc, 0, message)
        self.assertFalse(os.path.exists(self.path))
        self.assertEqual(len(self.edits), 4)
        self.assertEqual(grow.call_count, 2)

    def test_interrupted_copies_resume_without_switching_table(self):
        initial = json.loads(json.dumps(self.gpt))
        for point, edits_before in (("copied-stub", 0), ("copied-esp", 1),
                                    ("copied-boot", 2), ("copied-root", 3)):
            with self.subTest(point=point):
                self.gpt = json.loads(json.dumps(initial))
                self.copies.clear()
                self.edits.clear()
                self.mocks["initramfs_grow"].reset_mock()
                wd.write_atomic(self.path, self.record)
                if os.path.exists(self.done):
                    os.unlink(self.done)
                with mock.patch.object(wd, "test_stop", side_effect=lambda p, want=point:
                                       self.fail_at(p, want)):
                    rc, message = self.run_initramfs()
                self.assertEqual(rc, 2, message)
                self.assertIn(f"Interrupted at {point}", message)
                self.assertEqual(len(self.edits), edits_before)
                self.assertEqual(len(self.copies), edits_before + 1)
                self.assertTrue(os.path.exists(self.done))
                self.assertEqual(wd.read_record(self.done)["phase"], "moving")
                self.mocks["initramfs_grow"].assert_not_called()
        rc, message = self.run_initramfs()
        self.assertEqual(rc, 0, message)
        self.assertFalse(os.path.exists(self.path))

    def test_esp_post_switch_mismatch_is_not_mounted_rw_and_stays_faulted(self):
        base_direct = wd.Direct

        def mismatching_esp(node, write=False):
            dev = base_direct(node, write)
            if node == "/dev/d4":
                dev.sha256 = lambda off, size: "mismatch"
            elif node == "/dev/d" and not write:
                dev.sha256 = lambda off, size: "old" if off == 7681 * MIB else "new"
            return dev

        original_mount = wd.esp_mounted
        rw_mounts = []

        @contextlib.contextmanager
        def observed_mount(node, run_dir, write=False):
            if write:
                rw_mounts.append(len(self.edits))
            with original_mount(node, run_dir, write=write) as where:
                yield where

        with mock.patch.object(wd, "Direct", side_effect=mismatching_esp), \
                mock.patch.object(wd, "esp_mounted", observed_mount):
            rc, message = self.run_initramfs()
            self.assertEqual(rc, 4, message)
            self.assertIn("doesn't read as the copy after the switch", message)
            self.assertEqual(len(self.edits), 2)
            self.assertEqual(len(self.copies), 2)
            self.assertNotIn(2, rw_mounts)
            faulted = wd.read_record(self.done)
            self.assertEqual(faulted["pendingESP"]["from"], 7681 * MIB)
            self.assertEqual(faulted["pendingESP"]["to"], 1537 * MIB)
            rw_count = len(rw_mounts)
            rc, message = self.run_initramfs()
            self.assertEqual(rc, 4, message)
            self.assertIn("doesn't read as the copy after the switch", message)
            self.assertEqual(len(self.edits), 2)
            self.assertEqual(len(self.copies), 2)
            self.assertEqual(len(rw_mounts), rw_count)

    def test_pending_esp_dry_run_and_decline_are_read_only(self):
        with mock.patch.object(wd, "test_stop", side_effect=lambda point: (
                self.fail_at(point, "table-esp"))):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 4, message)
        self.assertEqual(len(self.edits), 2)
        self.assertTrue(wd.read_record(self.done).get("pendingESP"))
        with open(self.path, "rb") as f:
            record_before = f.read()
        with open(self.done, "rb") as f:
            done_before = f.read()

        original_mount = wd.esp_mounted
        rw_mounts = []

        @contextlib.contextmanager
        def observed_mount(node, run_dir, write=False):
            if write:
                rw_mounts.append(len(self.edits))
            with original_mount(node, run_dir, write=write) as where:
                yield where

        with mock.patch.object(wd, "esp_mounted", observed_mount):
            rc, message = self.run_initramfs("--dry-run")
            self.assertEqual(rc, 0, message)
            self.assertIn("Dry run: nothing was changed.", message)
            self.assertEqual(rw_mounts, [])
            with open(self.path, "rb") as f:
                self.assertEqual(f.read(), record_before)
            with open(self.done, "rb") as f:
                self.assertEqual(f.read(), done_before)
            argv = [arg for arg in self.argv if arg != "--yes"]
            out = io.StringIO()
            with mock.patch("builtins.input", return_value="no"), \
                    contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
                rc = wd.main(argv)
            self.assertEqual(rc, 1, out.getvalue())
            self.assertIn("Nothing was changed.", out.getvalue())
            self.assertEqual(rw_mounts, [])
            with open(self.path, "rb") as f:
                self.assertEqual(f.read(), record_before)
            with open(self.done, "rb") as f:
                self.assertEqual(f.read(), done_before)

    def test_pending_esp_node_readback_mismatch_stays_faulted(self):
        with mock.patch.object(wd, "test_stop", side_effect=lambda point: (
                self.fail_at(point, "table-esp"))):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 4, message)
        base_direct = wd.Direct

        def mismatching_node(node, write=False):
            dev = base_direct(node, write)
            if node == "/dev/d4":
                dev.sha256 = lambda off, size: "node-mismatch"
            return dev

        original_mount = wd.esp_mounted
        rw_mounts = []

        @contextlib.contextmanager
        def observed_mount(node, run_dir, write=False):
            if write:
                rw_mounts.append(len(self.edits))
            with original_mount(node, run_dir, write=write) as where:
                yield where

        with mock.patch.object(wd, "Direct", side_effect=mismatching_node), \
                mock.patch.object(wd, "esp_mounted", observed_mount):
            for flags in ((), ("--dry-run",)):
                with self.subTest(flags=flags):
                    before_done = wd.read_record(self.done)
                    rc, message = self.run_initramfs(*flags)
                    self.assertEqual(rc, 4, message)
                    self.assertIn("doesn't read as the copy after the switch", message)
                    self.assertEqual(rw_mounts, [])
                    self.assertEqual(wd.read_record(self.done), before_done)
                    self.assertEqual(len(self.edits), 2)

    def test_pending_esp_readback_error_returns_four_and_keeps_pending(self):
        with mock.patch.object(wd, "test_stop", side_effect=lambda point: (
                self.fail_at(point, "table-esp"))):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 4, message)
        before = wd.read_record(self.done)
        base_direct = wd.Direct

        def failing_disk(node, write=False):
            if node == "/dev/d" and not write:
                raise OSError("simulated EIO")
            return base_direct(node, write)

        with mock.patch.object(wd, "Direct", side_effect=failing_disk):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 4, message)
        self.assertIn("couldn't be read back after the switch", message)
        self.assertEqual(wd.read_record(self.done), before)

    def test_pending_esp_clear_failure_returns_four_and_keeps_pending(self):
        with mock.patch.object(wd, "test_stop", side_effect=lambda point: (
                self.fail_at(point, "table-esp"))):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 4, message)
        before = wd.read_record(self.done)
        original_write = wd.write_atomic

        def fail_pending_clear(path, obj):
            if (path == self.done and isinstance(obj, dict) and "pendingESP" not in obj
                    and os.path.exists(self.done)
                    and isinstance(wd.read_record(self.done), dict)
                    and "pendingESP" in wd.read_record(self.done)):
                raise OSError("simulated clear failure")
            return original_write(path, obj)

        with mock.patch.object(wd, "write_atomic", side_effect=fail_pending_clear):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 4, message)
        self.assertIn("couldn't be marked verified after the switch", message)
        self.assertEqual(wd.read_record(self.done), before)

        rc, message = self.run_initramfs()
        self.assertEqual(rc, 0, message)
        self.assertFalse(os.path.exists(self.path))

    def test_root_clear_failure_returns_four_and_keeps_pending_verify(self):
        original_write = wd.write_atomic

        def fail_root_clear(path, obj):
            if path == self.done and isinstance(obj, dict) and "pendingVerify" not in obj:
                current = wd.read_record(self.done) if os.path.exists(self.done) else None
                if (isinstance(current, dict)
                        and current.get("pendingVerify", {}).get("key") == "root"):
                    raise OSError("simulated root clear failure")
            return original_write(path, obj)

        with mock.patch.object(wd, "write_atomic", side_effect=fail_root_clear):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 4, message)
        self.assertIn("couldn't be marked verified after the switch", message)
        pending = wd.read_record(self.done)
        self.assertNotIn("fault", pending)
        self.assertEqual(pending["pendingVerify"]["key"], "root")
        self.assertEqual(pending["pendingVerify"]["sha256"], "verified")

        rc, message = self.run_initramfs()
        self.assertEqual(rc, 0, message)
        self.assertFalse(os.path.exists(self.path))

    def test_failed_fault_write_keeps_boot_pending_verify(self):
        base_direct = wd.Direct

        def mismatching_boot(node, write=False):
            dev = base_direct(node, write)
            if node == "/dev/d5":
                dev.sha256 = lambda off, size: "mismatch"
            return dev

        original_mount = wd.esp_mounted

        @contextlib.contextmanager
        def fail_fault_write(node, run_dir, write=False):
            if write and len(self.edits) >= 3:
                raise OSError("simulated fault-write failure")
            with original_mount(node, run_dir, write=write) as where:
                yield where

        with mock.patch.object(wd, "Direct", side_effect=mismatching_boot), \
                mock.patch.object(wd, "esp_mounted", fail_fault_write):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 4, message)
        self.assertIn("doesn't read as the copy after the switch", message)
        self.assertIn("couldn't record the verification fault", message)
        self.assertEqual(len(self.edits), 3)
        self.assertEqual(len(self.copies), 3)
        self.mocks["initramfs_grow"].assert_not_called()
        pending = wd.read_record(self.done)
        self.assertNotIn("fault", pending)
        self.assertEqual(pending["pendingVerify"]["key"], "boot")
        expected = pending["pendingVerify"]

        with mock.patch.object(wd, "Direct", side_effect=mismatching_boot):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 4, message)
        self.assertIn("doesn't read as the copy after the switch", message)
        self.assertEqual(len(self.edits), 3)
        self.assertEqual(len(self.copies), 3)
        self.mocks["initramfs_grow"].assert_not_called()
        self.assertEqual(wd.read_record(self.done)["pendingVerify"], expected)

    def test_power_cut_during_root_verify_keeps_pending_and_dry_run_is_read_only(self):
        base_direct = wd.Direct

        def cut_root_read(node, write=False):
            if node == self.root["node"]:
                raise OSError("simulated power cut during post-switch read")
            return base_direct(node, write)

        with mock.patch.object(wd, "Direct", side_effect=cut_root_read):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 4, message)
        self.assertIn("simulated power cut", message)
        self.assertEqual(len(self.edits), 4)
        self.assertEqual(len(self.copies), 4)
        self.mocks["initramfs_grow"].assert_not_called()
        pending = wd.read_record(self.done)
        self.assertEqual(pending["pendingVerify"]["key"], "root")
        self.assertEqual(pending["pendingVerify"]["sha256"], "verified")

        with open(self.done, "rb") as f:
            done_before = f.read()
        original_mount = wd.esp_mounted
        rw_mounts = []

        @contextlib.contextmanager
        def observed_mount(node, run_dir, write=False):
            if write:
                rw_mounts.append(len(self.edits))
            with original_mount(node, run_dir, write=write) as where:
                yield where

        with mock.patch.object(wd, "esp_mounted", observed_mount):
            rc, message = self.run_initramfs("--dry-run")
            self.assertEqual(rc, 0, message)
            self.assertIn("Dry run: nothing was changed.", message)
        self.assertEqual(rw_mounts, [])
        with open(self.done, "rb") as f:
            self.assertEqual(f.read(), done_before)

        rc, message = self.run_initramfs()
        self.assertEqual(rc, 0, message)
        self.assertEqual(len(self.edits), 4)
        self.assertEqual(len(self.copies), 4)
        self.mocks["initramfs_grow"].assert_called_once()
        self.assertFalse(os.path.exists(self.path))

    def test_unsupported_root_falls_back_before_writing_claimed(self):
        with mock.patch.object(
                wd, "initramfs_filesystem",
                side_effect=wd.RootUnsupported("Single Boot requires a single-device btrfs root.")):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 0, message)
        self.assertIn("falls back to the userland move and claim", message)
        self.assertEqual(self.copies, [])
        self.assertEqual(self.edits, [])
        self.assertFalse(os.path.exists(self.done))
        record = wd.read_record(self.path)
        self.assertFalse(record["one_shot_initramfs"])
        self.assertEqual(record["initramfsFallback"], "root-unsupported")

    def test_finished_migration_skips_exclusive_checks(self):
        with mock.patch.object(wd, "test_stop", side_effect=lambda point: (
                self.fail_at(point, "initramfs-claimed"))):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 2, message)
        self.assertEqual(wd.read_record(self.done)["phase"], "claimed")
        with mock.patch.object(
                wd, "exclusive", side_effect=AssertionError("finished migration reopened a partition")):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 0, message)
        self.assertFalse(os.path.exists(self.path))

    def fail_at(self, point, fail):
        if point == fail:
            raise wd.Refusal(f"Interrupted at {point}")

    def test_large_root_falls_back_to_userland_claim(self):
        self.gpt["parts"][-2]["size"] = 7 * 1024 * MIB
        self.gpt["parts"][-1]["start"] = 16385 * MIB
        rc, message = self.run_initramfs()
        self.assertEqual(rc, 0, message)
        self.assertIn("falls back to the userland move and claim", message)
        self.assertEqual(self.copies, [])
        self.assertEqual(self.edits, [])
        self.assertFalse(os.path.exists(self.done))
        record = wd.read_record(self.path)
        self.assertEqual(record["boot_mode"], "single_boot")
        self.assertFalse(record["one_shot_initramfs"])
        self.assertEqual(record["initramfsFallback"], "root-too-large")

    def test_premove_layout_refusals_fall_back_to_userland(self):
        original = json.loads(json.dumps(self.gpt))

        extra = json.loads(json.dumps(original))
        recovery = extra["parts"].pop()
        added = {"node": "/dev/d8", "start": recovery["start"], "size": 512 * MIB,
                 "type": wd.LINUX, "uuid": wd.norm(U["swap"]), "name": "swap", "attrs": ""}
        recovery["start"] += added["size"]
        extra["parts"] += [added, recovery]
        extra["parts"].sort(key=lambda p: p["start"])

        gapped = json.loads(json.dumps(original))
        gapped["parts"][-3]["size"] -= 2 * MIB  # /boot, immediately before root

        rows = {"isc": (1, 16), "stub": (80, 16), "esp": (96, 8),
                "boot": (104, 16), "root": (120, 16), "recovery": (144, 16)}
        small = self.fixture.gpt(rows)
        small_record = dict(self.record, freeOffset=17 * MIB, freeSize=63 * MIB,
                            removedOffset=17 * MIB, removedSize=63 * MIB)

        for name, gpt, record in (("extra partition", extra, self.record),
                                  ("gap before root", gapped, self.record),
                                  ("less than 1 GiB growth", small, small_record)):
            with self.subTest(layout=name):
                self.gpt = gpt
                self.copies.clear()
                self.edits.clear()
                self.mocks["initramfs_grow"].reset_mock()
                wd.write_atomic(self.path, record)
                if os.path.exists(self.done):
                    os.unlink(self.done)
                rc, message = self.run_initramfs()
                self.assertEqual(rc, 0, message)
                self.assertIn("falls back to the userland move and claim", message)
                self.assertEqual(self.copies, [])
                self.assertEqual(self.edits, [])
                self.mocks["initramfs_grow"].assert_not_called()
                self.assertFalse(os.path.exists(self.done))
                written = wd.read_record(self.path)
                self.assertEqual(written["boot_mode"], "single_boot")
                self.assertFalse(written["one_shot_initramfs"])
                self.assertEqual(written["initramfsFallback"], "layout-not-supported")

    def test_corrupt_record_still_refuses_without_fallback(self):
        bad = dict(self.record, espUUID=wd.norm(U["boot"]))
        wd.write_atomic(self.path, bad)
        rc, message = self.run_initramfs()
        self.assertEqual(rc, 2, message)
        self.assertIn("another installation", message)
        self.assertEqual(wd.read_record(self.path), bad)
        self.assertFalse(os.path.exists(self.done))

    def test_started_migration_is_never_handed_back_to_userland(self):
        self.gpt["parts"][-2]["size"] = 7 * 1024 * MIB
        self.gpt["parts"][-1]["start"] = 16385 * MIB
        plan = wd.v2_stage(self.gpt, self.fixture.chosen, self.record, None,
                           [self.root["node"]], self.fixture.inspect)["plan"]
        done = dict(self.record, layout="initramfs", phase="moving", v2=plan, rootFormat="ext4")
        wd.write_atomic(self.done, done)
        rc, message = self.run_initramfs("--dry-run")
        self.assertEqual(rc, 0, message)
        self.assertNotIn("falls back", message)
        self.assertEqual(wd.read_record(self.path), self.record)


class DracutInitramfs(unittest.TestCase):
    def test_module_is_opt_in_except_for_host_with_pending_single_boot(self):
        module = os.path.join(HERE, "..", "tools", "whole-disk", "dracut",
                              "90aurora-whole-disk", "module-setup.sh")
        with open(module) as f, tempfile.TemporaryDirectory() as esp:
            script = f.read().replace("@PYTHON@", '"$PYTHON"').replace(
                "/boot/efi /boot /efi", '"$ESP"')
            env = dict(os.environ, PYTHON=sys.executable, ESP=esp,
                       AURORA_WHOLE_DISK_INCLUDE_INITRAMFS="", hostonly="")

            def check(**overrides):
                return subprocess.run(
                    ["bash", "-c", "require_binaries() { return 0; }\n" + script + "\ncheck"],
                    env=dict(env, **overrides), check=False).returncode

            marker = os.path.join(esp, wd.RECORD)
            self.assertEqual(check(), 255)
            self.assertEqual(check(AURORA_WHOLE_DISK_INCLUDE_INITRAMFS="1"), 0)
            record = dict(boot_mode="single_boot", one_shot_initramfs=True)
            wd.write_atomic(marker, record)
            self.assertEqual(check(), 255)
            self.assertEqual(check(hostonly="yes"), 0)
            for invalid in (dict(record, boot_mode="dual_boot"),
                            dict(record, one_shot_initramfs=1),
                            dict(record, migrationBackend="userland")):
                wd.write_atomic(marker, invalid)
                self.assertEqual(check(hostonly="yes"), 255)


    def test_install_walks_stdlib_and_distinct_platstdlib(self):
        module = os.path.join(HERE, "..", "tools", "whole-disk", "dracut",
                              "90aurora-whole-disk", "module-setup.sh")
        with tempfile.TemporaryDirectory() as d:
            python = os.path.join(d, "python")
            with open(python, "w") as f:
                f.write("""#!/bin/bash
if [[ $* == *platstdlib* ]]; then
  printf '%s\n' "$PLATSTDLIB"
else
  printf '%s\n' "$STDLIB"
fi
""")
            os.chmod(python, 0o755)
            stdlib = os.path.join(d, "stdlib")
            platstdlib = os.path.join(d, "platstdlib")
            libdir = os.path.join(d, "lib")
            prefix = os.path.join(d, "prefix")
            for path in (stdlib, platstdlib, libdir, prefix):
                os.makedirs(path)
            for name in ("site.py", "os.py"):
                with open(os.path.join(stdlib, name), "w") as f:
                    f.write("# stdlib\n")
            os.makedirs(os.path.join(stdlib, "tkinter"))
            with open(os.path.join(stdlib, "tkinter", "__init__.py"), "w") as f:
                f.write("# unused gui toolkit\n")
            for name in ("archive.so", "_tkinter-test.so"):
                with open(os.path.join(platstdlib, name), "w") as f:
                    f.write("native\n")
            for name in ("aurora_whole_disk.py", "apfs_ro.py"):
                with open(os.path.join(libdir, name), "w") as f:
                    f.write("# tool\n")
            with open(module) as f:
                script = f.read()
            script = script.replace("@PYTHON@", python)
            script = script.replace("@LIBDIR@", libdir).replace("@PREFIX@", prefix)
            script_path = os.path.join(d, "module-setup.sh")
            with open(script_path, "w") as f:
                f.write(script)
            installed = os.path.join(d, "installed.txt")
            bin_dir = os.path.join(d, "bin")
            os.makedirs(bin_dir)
            with open(os.path.join(bin_dir, "ldd"), "w") as f:
                f.write("#!/bin/bash\nexit 0\n")
            os.chmod(os.path.join(bin_dir, "ldd"), 0o755)

            def install(stdlib_path, platstdlib_path):
                with open(installed, "w"):
                    pass
                wrapper = """set -eu
inst_multiple() { return 0; }
inst_simple() { printf '%s\n' "$1" >> "$INSTALLED"; }
inst_hook() { return 0; }
source "$MODULE"
install
"""
                env = dict(
                    os.environ, STDLIB=stdlib_path, PLATSTDLIB=platstdlib_path,
                    INSTALLED=installed, MODULE=script_path, moddir=os.path.join(d, "modules"),
                    initdir=os.path.join(d, "initrd"),
                    PATH=bin_dir + os.pathsep + os.environ["PATH"])
                result = subprocess.run(
                    ["bash", "-c", wrapper], env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                with open(installed) as f:
                    return f.read().splitlines()

            separate = install(stdlib, platstdlib)
            self.assertIn(os.path.join(stdlib, "site.py"), separate)
            self.assertIn(os.path.join(stdlib, "os.py"), separate)
            self.assertIn(os.path.join(platstdlib, "archive.so"), separate)
            self.assertNotIn(os.path.join(stdlib, "tkinter", "__init__.py"), separate)
            self.assertNotIn(os.path.join(platstdlib, "_tkinter-test.so"), separate)
            same = install(stdlib, stdlib)
            self.assertEqual(same.count(os.path.join(stdlib, "site.py")), 1)
            self.assertEqual(same.count(os.path.join(stdlib, "os.py")), 1)

    def test_install_includes_experimental_flag_when_present_and_nls_ascii(self):
        module = os.path.join(HERE, "..", "tools", "whole-disk", "dracut",
                              "90aurora-whole-disk", "module-setup.sh")
        with open(module) as f:
            raw = f.read()
        self.assertIn("nls_ascii", raw)
        with tempfile.TemporaryDirectory() as d:
            python = os.path.join(d, "python")
            with open(python, "w") as f:
                f.write("#!/bin/bash\nprintf '%s\\n' \"$STDLIB\"\n")
            os.chmod(python, 0o755)
            stdlib = os.path.join(d, "stdlib")
            libdir = os.path.join(d, "lib")
            prefix = os.path.join(d, "prefix")
            os.makedirs(stdlib)
            os.makedirs(libdir)
            os.makedirs(prefix)
            for name in ("aurora_whole_disk.py", "apfs_ro.py"):
                with open(os.path.join(libdir, name), "w") as f:
                    f.write("# tool\n")
            script_path = os.path.join(d, "module-setup.sh")
            with open(script_path, "w") as f:
                f.write(raw.replace("@PYTHON@", python).replace("@LIBDIR@", libdir).replace("@PREFIX@", prefix))
            installed = os.path.join(d, "installed.txt")
            exp_file = os.path.join(d, "whole-disk-experimental")

            def run_install():
                with open(installed, "w"):
                    pass
                wrapper = """set -eu
inst_multiple() { return 0; }
inst_simple() { printf '%s -> %s\\n' "$1" "${2:-}" >> "$INSTALLED"; }
inst_hook() { return 0; }
source "$MODULE"
install
"""
                env = dict(os.environ, STDLIB=stdlib, INSTALLED=installed, MODULE=script_path,
                           moddir=os.path.join(d, "modules"), initdir=os.path.join(d, "initrd"),
                           AURORA_WHOLE_DISK_EXPERIMENTAL_FILE=exp_file)
                result = subprocess.run(["bash", "-c", wrapper], env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                with open(installed) as f:
                    return f.read().splitlines()

            without_flag = run_install()
            self.assertFalse(any("whole-disk-experimental" in line for line in without_flag))
            with open(exp_file, "w") as f:
                f.write("experimental\n")
            with_flag = run_install()
            self.assertIn(f"{exp_file} -> /etc/aurora/whole-disk-experimental", with_flag)

    def test_fedora_dracut_builds_systemd_cryptsetup_image(self):
        kver = os.uname().release
        if not (shutil.which("dracut") and shutil.which("lsinitrd")
                and os.path.exists("/usr/lib/dracut/dracut-install")
                and os.path.exists(f"/usr/lib/modules/{kver}/modules.dep")):
            self.skipTest("host lacks dracut or kernel modules")
        with tempfile.TemporaryDirectory() as d:
            prefix = os.path.join(d, "prefix")
            sysconf = os.path.join(d, "etc")
            subprocess.run(
                ["make", "-s", "-C", os.path.join(HERE, "..", "tools", "whole-disk"),
                 "install", f"PREFIX={prefix}", f"SYSCONFDIR={sysconf}",
                 f"PYTHON={sys.executable}"],
                check=True)
            dracut_dir = os.path.join(d, "dracut")
            os.makedirs(os.path.join(dracut_dir, "modules.d"))
            for name in os.listdir("/usr/lib/dracut"):
                src = os.path.join("/usr/lib/dracut", name)
                if name == "modules.d":
                    for mod in os.listdir(src):
                        # Use the fixture even on a host with this module installed.
                        if mod == "90aurora-whole-disk":
                            continue
                        os.symlink(os.path.join(src, mod), os.path.join(dracut_dir, "modules.d", mod))
                else:
                    os.symlink(src, os.path.join(dracut_dir, name))
            mod_dst = os.path.join(dracut_dir, "modules.d", "90aurora-whole-disk")
            shutil.copytree(os.path.join(prefix, "lib", "dracut", "modules.d", "90aurora-whole-disk"),
                            mod_dst)
            exp_file = os.path.join(d, "whole-disk-experimental")
            with open(exp_file, "w") as f:
                f.write("1\n")
            initrd = os.path.join(d, "initramfs.img")
            env = dict(os.environ, AURORA_WHOLE_DISK_INCLUDE_INITRAMFS="1",
                       AURORA_WHOLE_DISK_EXPERIMENTAL_FILE=exp_file, dracutbasedir=dracut_dir)
            mods = ("systemd systemd-initrd dracut-systemd base rootfs-block kernel-modules "
                    "dm crypt systemd-cryptsetup btrfs aurora-whole-disk")
            build = subprocess.run(
                ["dracut", "--force", "--nostrip", "--no-hostonly", "--no-kernel",
                 "--modules", mods, initrd, kver],
                env=env, capture_output=True, text=True)
            self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
            listed = subprocess.run(["lsinitrd", initrd], check=True, capture_output=True,
                                    text=True, errors="replace").stdout
            for expected in ("usr/bin/aurora-whole-disk",
                             "usr/lib/aurora-whole-disk/initramfs-runner",
                             "aurora_whole_disk.py", "apfs_ro.py",
                             "etc/aurora/whole-disk-experimental",
                             "usr/bin/btrfs", "usr/bin/systemd-cryptsetup"):
                self.assertIn(expected, listed)

    def hook_fixture(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = temp.name
        fake = os.path.join(root, "aurora-whole-disk")
        counter = os.path.join(root, "calls")
        run_dir = os.path.join(root, "run")
        with open(fake, "w") as f:
            f.write("""#!/bin/bash
count=0
[[ -f $COUNTER ]] && count=$(cat "$COUNTER")
count=$((count + 1))
printf '%s\n' "$count" > "$COUNTER"
echo 'hook line one'
if [[ ${FAKE_SLEEP:-0} == 1 ]]; then sleep 2; fi
echo 'hook line two' >&2
exit "${FAKE_RC:-0}"
""")
        os.chmod(fake, 0o755)
        module = os.path.join(HERE, "..", "tools", "whole-disk", "initramfs-runner.sh")
        with open(module) as f:
            script = f.read()
        script = script.replace("/usr/bin/aurora-whole-disk", fake)
        script = script.replace("/run/aurora-whole-disk", run_dir)
        script = script.replace("/proc/device-tree/chosen", os.path.join(root, "chosen"))
        script = script.replace("/dev/kmsg", "/dev/null")
        # Root, or a Mac's user, can write the real one: the output would go there.
        script = script.replace("/dev/console", os.path.join(root, "console"))
        hook = os.path.join(root, "hook.sh")
        with open(hook, "w") as f:
            f.write(script)
        os.chmod(hook, 0o755)
        env = dict(os.environ, COUNTER=counter, FAKE_RC="0")
        return hook, run_dir, counter, env, script

    def test_hook_streams_output_and_does_not_repeat_a_completed_attempt(self):
        hook, run_dir, counter, env, script = self.hook_fixture()
        self.assertNotIn("reboot -f", script)
        self.assertNotIn("output=$(", script)
        self.assertIn("PYTHONUNBUFFERED=1", script)
        env.update(FAKE_SLEEP="1", FAKE_RC="0")
        started = time.monotonic()
        proc = subprocess.Popen(
            ["bash", hook], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=env)
        first = proc.stdout.readline()
        elapsed = time.monotonic() - started
        rest = proc.stdout.read()
        proc.stdout.close()
        rc = proc.wait()
        self.assertEqual(rc, 0, first + rest)
        self.assertIn("hook line one", first)
        self.assertLess(elapsed, 1.2)
        self.assertIn("hook line two", rest)
        with open(counter) as f:
            self.assertEqual(f.read().strip(), "1")
        again = subprocess.run(["bash", hook], env=env, capture_output=True, text=True)
        self.assertEqual(again.returncode, 0, again.stderr)
        with open(counter) as f:
            self.assertEqual(f.read().strip(), "1")
        self.assertTrue(os.path.exists(os.path.join(run_dir, "initramfs-ran")))

    def test_vm_hook_probe_passes_not_ready_through(self):
        vmtest = os.path.join(HERE, "..", "tools", "whole-disk", "vm-test.sh")
        with open(vmtest) as f:
            text = f.read()
        self.assertIn('SYSCONFDIR="$work/sysconfig"', text)
        block = text.split("cat > \"$work/hook-probe.sh\" <<'SH'\n", 1)[1].split(
            "\nSH\n", 1)[0]
        with tempfile.TemporaryDirectory() as d:
            migrate = os.path.join(d, "migrate")
            with open(migrate, "w") as f:
                f.write("#!/bin/bash\nexit 5\n")
            os.chmod(migrate, 0o755)
            cmdline = os.path.join(d, "cmdline")
            with open(cmdline, "w") as f:
                f.write("console=ttyS0 aurora.vm.case=interrupt-cut\n")
            mounts = os.path.join(d, "mounts")
            with open(mounts, "w"):
                pass
            fragment = block.replace("/etc/aurora-vm-test/migrate", migrate)
            fragment = fragment.replace("/proc/cmdline", cmdline)
            fragment = fragment.replace("/proc/mounts", mounts)
            fragment = fragment.replace("/dev/mapper/aurora-vm-root", os.path.join(d, "root"))
            fragment = fragment.replace("/dev/console", "/dev/null")
            probe = os.path.join(d, "probe.sh")
            with open(probe, "w") as f:
                f.write("#!/bin/bash\n" + fragment + "\n")
            result = subprocess.run(
                ["bash", probe, "initramfs", "--yes"], capture_output=True, text=True)
        self.assertEqual(result.returncode, 5, result.stdout + result.stderr)

    def test_hook_does_not_repeat_a_real_failed_attempt_in_the_same_boot(self):
        hook, run_dir, counter, env, _ = self.hook_fixture()
        env["FAKE_RC"] = "2"
        for _ in range(2):
            result = subprocess.run(["bash", hook], env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(os.path.exists(os.path.join(run_dir, "initramfs-attempted")))
        self.assertTrue(os.path.exists(os.path.join(run_dir, "initramfs-hook-ran")))
        self.assertFalse(os.path.exists(os.path.join(run_dir, "initramfs-ran")))
        with open(counter) as f:
            self.assertEqual(f.read().strip(), "1")

    def test_hook_replays_fatal_statuses_without_repeating(self):
        for code in ("3", "4", "137"):
            with self.subTest(rc=code):
                hook, run_dir, counter, env, _ = self.hook_fixture()
                env["FAKE_RC"] = code
                for _ in range(2):
                    result = subprocess.run(["bash", hook], env=env, capture_output=True, text=True)
                    self.assertEqual(result.returncode, int(code), result.stdout + result.stderr)
                with open(counter) as f:
                    self.assertEqual(f.read().strip(), "1")
                with open(os.path.join(run_dir, "initramfs-fatal")) as f:
                    self.assertEqual(f.read().strip(), code)
                self.assertFalse(os.path.exists(os.path.join(run_dir, "initramfs-ran")))

    def test_hook_fails_closed_when_fatal_outcome_cannot_be_recorded(self):
        for code in ("3", "4", "137"):
            with self.subTest(rc=code):
                hook, run_dir, counter, env, _ = self.hook_fixture()
                os.makedirs(run_dir)
                os.symlink("missing/fatal", os.path.join(run_dir, "initramfs-fatal"))
                env["FAKE_RC"] = code
                first = subprocess.run(["bash", hook], env=env, capture_output=True, text=True)
                self.assertEqual(first.returncode, int(code), first.stdout + first.stderr)
                second = subprocess.run(["bash", hook], env=env, capture_output=True, text=True)
                self.assertEqual(second.returncode, 4, second.stdout + second.stderr)
                with open(counter) as f:
                    self.assertEqual(f.read().strip(), "1")
                self.assertTrue(os.path.exists(os.path.join(run_dir, "initramfs-attempted")))
                self.assertFalse(os.path.exists(os.path.join(run_dir, "initramfs-ran")))

    def test_hook_retries_not_ready_once_before_mount(self):
        hook, run_dir, counter, env, _ = self.hook_fixture()
        env["FAKE_RC"] = "5"
        first = subprocess.run(["bash", hook], env=env, capture_output=True, text=True)
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertFalse(os.path.exists(os.path.join(run_dir, "initramfs-attempted")))
        self.assertFalse(os.path.exists(os.path.join(run_dir, "initramfs-hook-ran")))
        env["FAKE_RC"] = "0"
        second = subprocess.run(["bash", hook], env=env, capture_output=True, text=True)
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertTrue(os.path.exists(os.path.join(run_dir, "initramfs-ran")))
        third = subprocess.run(["bash", hook], env=env, capture_output=True, text=True)
        self.assertEqual(third.returncode, 0, third.stderr)
        with open(counter) as f:
            self.assertEqual(f.read().strip(), "2")

    def test_runner_waits_for_the_firmware_esp_without_polling_when_systemd_asks(self):
        for chosen_name in ("aurora,efi-system-partition", "asahi,efi-system-partition"):
            with self.subTest(chosen=chosen_name):
                hook, run_dir, _, env, script = self.hook_fixture()
                root = os.path.dirname(run_dir)
                chosen = os.path.join(root, "chosen")
                os.mkdir(chosen)
                uuid = "11111111-0000-4000-8000-00000ABCDEF4"
                with open(os.path.join(chosen, chosen_name), "wb") as f:
                    f.write(uuid.encode() + b"\0")
                bin_dir = os.path.join(root, "bin")
                os.mkdir(bin_dir)
                udev_log = os.path.join(root, "udevadm.log")
                with open(os.path.join(bin_dir, "udevadm"), "w") as f:
                    f.write("#!/bin/bash\nprintf '%s\\n' \"$*\" >> \"$UDEV_LOG\"\n")
                with open(os.path.join(bin_dir, "tr"), "w") as f:
                    f.write("#!/bin/bash\nexec /usr/bin/tr \"$@\"\n")
                with open(os.path.join(bin_dir, "modprobe"), "w") as f:
                    f.write("#!/bin/bash\nexit 0\n")
                for name in ("udevadm", "tr", "modprobe"):
                    os.chmod(os.path.join(bin_dir, name), 0o755)
                env = dict(env, PATH=bin_dir + os.pathsep + env["PATH"],
                           AURORA_WHOLE_DISK_WAIT_FOR_ESP="1", UDEV_LOG=udev_log)
                result = subprocess.run(["bash", hook], env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("udevadm wait --initialized=yes --settle --timeout=90", script)
                with open(udev_log) as f:
                    wait = f.read()
                self.assertIn("--initialized=yes --settle --timeout=90", wait)
                self.assertIn("/dev/disk/by-partuuid/" + uuid.lower(), wait)

    def test_runner_fails_for_stale_geometry_or_post_switch_mismatch(self):
        for code in ("3", "4"):
            with self.subTest(rc=code):
                hook, _, counter, env, _ = self.hook_fixture()
                env["FAKE_RC"] = code
                result = subprocess.run(["bash", hook], env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, int(code), result.stdout + result.stderr)
                self.assertIn("hook line one", result.stdout + result.stderr)
                with open(counter) as f:
                    self.assertEqual(f.read().strip(), "1")

    def test_dracut_hook_delegates_to_the_shared_runner_and_dies_closed(self):
        source = os.path.join(HERE, "..", "tools", "whole-disk", "dracut",
                              "90aurora-whole-disk", "aurora-whole-disk-initramfs.sh")
        with open(source) as f:
            script = f.read()
        self.assertIn("/usr/lib/aurora-whole-disk/initramfs-runner", script)
        for code in ("3", "4"):
            with self.subTest(rc=code):
                runner, _, counter, env, _ = self.hook_fixture()
                env["FAKE_RC"] = code
                hook = script.replace("/usr/lib/aurora-whole-disk/initramfs-runner", '"$RUNNER"')
                env["RUNNER"] = runner
                result = subprocess.run(
                    ["bash", "-c", "die() { echo HOOK_DIED >&2; exit 1; }\n" + hook],
                    env=env, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("HOOK_DIED", result.stdout + result.stderr)
                self.assertIn("hook line one", result.stdout + result.stderr)
                with open(counter) as f:
                    self.assertEqual(f.read().strip(), "1")


class MkinitcpioInitramfs(unittest.TestCase):
    def mkinitcpio_path(self, *parts):
        return os.path.join(HERE, "..", "tools", "whole-disk", "mkinitcpio", *parts)

    def hooks_after_dropin(self, hooks):
        conf = self.mkinitcpio_path("96-aurora-whole-disk.conf")
        script = 'HOOKS=({}); source "$1"; printf "%s\\n" "${{HOOKS[@]}}"'.format(hooks)
        result = subprocess.run(["bash", "-c", script, "hooks", conf],
                                check=True, capture_output=True, text=True)
        return result.stdout.split()

    def test_dropin_inserts_before_encryption_or_filesystems_once(self):
        self.assertEqual(
            self.hooks_after_dropin("base systemd modconf block sd-encrypt aurora-root filesystems fsck"),
            ["base", "systemd", "modconf", "block", "aurora-whole-disk", "sd-encrypt",
             "aurora-root", "filesystems", "fsck"])
        self.assertEqual(
            self.hooks_after_dropin("base udev block encrypt filesystems fsck"),
            ["base", "udev", "block", "aurora-whole-disk", "encrypt", "filesystems", "fsck"])
        self.assertEqual(
            self.hooks_after_dropin("base systemd block filesystems fsck"),
            ["base", "systemd", "block", "aurora-whole-disk", "filesystems", "fsck"])
        self.assertEqual(
            self.hooks_after_dropin("base filesystems aurora-whole-disk fsck aurora-whole-disk"),
            ["base", "aurora-whole-disk", "filesystems", "fsck"])

    def test_systemd_unit_is_required_before_cryptsetup_and_sysroot(self):
        with open(self.mkinitcpio_path("aurora-whole-disk-initramfs.service")) as f:
            service = f.read()
        with open(self.mkinitcpio_path("aurora-whole-disk-sysroot.conf")) as f:
            sysroot = f.read()
        self.assertIn("Before=cryptsetup-pre.target sysroot.mount initrd-root-device.target", service)
        self.assertIn("Before=aurora-initrd-root.service", service)
        self.assertIn("After=systemd-udevd.service systemd-udev-trigger.service", service)
        self.assertIn(
            "After=aurora-vendor-firmware.service aurora-vendorfw-initrd.service "
            "omarchy-vendorfw-initrd.service", service)
        self.assertIn("Environment=AURORA_WHOLE_DISK_WAIT_FOR_ESP=1", service)
        self.assertIn("ExecStart=/usr/lib/aurora-whole-disk/initramfs-runner", service)
        self.assertIn("Requires=aurora-whole-disk-initramfs.service", sysroot)
        self.assertIn("After=aurora-whole-disk-initramfs.service", sysroot)

    def test_busybox_hook_retries_in_hook_passes_and_stops_closed_on_fatal_rc(self):
        with tempfile.TemporaryDirectory() as d:
            runner = os.path.join(d, "runner")
            with open(runner, "w") as f:
                f.write("#!/bin/bash\nexit \"${FAKE_RC:-0}\"\n")
            os.chmod(runner, 0o755)
            with open(self.mkinitcpio_path("aurora-whole-disk.hook")) as f:
                hook_text = f.read().replace(
                    "/usr/lib/aurora-whole-disk/initramfs-runner", runner)
            hook = os.path.join(d, "hook")
            with open(hook, "w") as f:
                f.write(hook_text)
            prefix = ("err() { printf '%s\\n' \"$*\" >&2; }\n"
                      "launch_interactive_shell() { echo HOOK_FATAL; }\n")
            for code, fatal in (("0", False), ("3", True), ("4", True)):
                with self.subTest(rc=code):
                    script = prefix + "source \"$1\"\nrun_earlyhook\n"
                    result = subprocess.run(["bash", "-c", script, "hook", hook],
                                            env=dict(os.environ, FAKE_RC=code),
                                            capture_output=True, text=True)
                    if fatal:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn("HOOK_FATAL", result.stdout)
                    else:
                        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                        self.assertNotIn("HOOK_FATAL", result.stdout)

    def test_install_hook_packs_python_systemd_units_and_runscript(self):
        source = self.mkinitcpio_path("aurora-whole-disk.install")
        with tempfile.TemporaryDirectory() as d:
            python = os.path.join(d, "python")
            with open(python, "w") as f:
                f.write("""#!/bin/bash
if [[ $* == *platstdlib* ]]; then
  printf '%s\n' "$PLATSTDLIB"
else
  printf '%s\n' "$STDLIB"
fi
""")
            os.chmod(python, 0o755)
            stdlib = os.path.join(d, "stdlib")
            platstdlib = os.path.join(d, "platstdlib")
            libdir = os.path.join(d, "lib")
            prefix = os.path.join(d, "prefix")
            for path in (stdlib, platstdlib, os.path.join(libdir, "initcpio"), prefix):
                os.makedirs(path)
            for name in ("site.py", "os.py"):
                with open(os.path.join(stdlib, name), "w") as f:
                    f.write("# stdlib\n")
            os.makedirs(os.path.join(stdlib, "tkinter"))
            with open(os.path.join(stdlib, "tkinter", "__init__.py"), "w") as f:
                f.write("# unused gui toolkit\n")
            for name in ("archive.so", "_tkinter-test.so"):
                with open(os.path.join(platstdlib, name), "w") as f:
                    f.write("native\n")
            for name in ("aurora_whole_disk.py", "apfs_ro.py", "initramfs-runner"):
                with open(os.path.join(libdir, name), "w") as f:
                    f.write("# tool\n")
            for name in ("aurora-whole-disk-initramfs.service", "aurora-whole-disk-sysroot.conf"):
                with open(os.path.join(libdir, "initcpio", name), "w") as f:
                    f.write("# initrd integration\n")
            with open(source) as f:
                script = f.read()
            script = script.replace("@PYTHON@", python)
            script = script.replace("@LIBDIR@", libdir).replace("@PREFIX@", prefix)
            install = os.path.join(d, "aurora-whole-disk.install")
            with open(install, "w") as f:
                f.write(script)
            log = os.path.join(d, "added.txt")
            wrapper = """set -eu
add_binary() { printf 'binary:%s\n' "$1" >> "$ADDED"; }
add_module() { printf 'module:%s\n' "$1" >> "$ADDED"; }
add_file() { printf 'file:%s>%s\n' "$1" "${2:-$1}" >> "$ADDED"; }
add_symlink() { printf 'symlink:%s>%s\n' "$1" "$2" >> "$ADDED"; }
add_runscript() { printf 'runscript\n' >> "$ADDED"; }
source "$INSTALL_HOOK"
build
"""
            env = dict(os.environ, STDLIB=stdlib, PLATSTDLIB=platstdlib,
                       ADDED=log, INSTALL_HOOK=install, BUILDROOT=os.path.join(d, "root"))
            result = subprocess.run(["bash", "-c", wrapper], env=env,
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            with open(log) as f:
                added = f.read().splitlines()
        self.assertIn("binary:bash", added)
        self.assertIn("binary:mkdir", added)
        self.assertIn("binary:rm", added)
        self.assertIn("binary:udevadm", added)
        self.assertIn("symlink:/usr/bin/sh>bash", added)
        self.assertIn("runscript", added)
        self.assertIn(f"file:{os.path.join(stdlib, 'site.py')}>{os.path.join(stdlib, 'site.py')}", added)
        self.assertIn(
            f"file:{os.path.join(platstdlib, 'archive.so')}>{os.path.join(platstdlib, 'archive.so')}", added)
        self.assertNotIn(
            f"file:{os.path.join(stdlib, 'tkinter', '__init__.py')}>"
            f"{os.path.join(stdlib, 'tkinter', '__init__.py')}", added)
        self.assertNotIn(
            f"file:{os.path.join(platstdlib, '_tkinter-test.so')}>"
            f"{os.path.join(platstdlib, '_tkinter-test.so')}", added)
        self.assertIn(
            f"file:{os.path.join(libdir, 'initcpio', 'aurora-whole-disk-initramfs.service')}>"
            "/usr/lib/systemd/system/aurora-whole-disk-initramfs.service", added)
        self.assertIn(
            f"file:{os.path.join(libdir, 'initcpio', 'aurora-whole-disk-sysroot.conf')}>"
            "/usr/lib/systemd/system/sysroot.mount.d/aurora-whole-disk.conf", added)
        self.assertIn(
            f"file:{os.path.join(libdir, 'initcpio', 'aurora-whole-disk-sysroot.conf')}>"
            "/usr/lib/systemd/system/systemd-cryptsetup@.service.d/aurora-whole-disk.conf", added)
        self.assertIn(
            "symlink:/usr/lib/systemd/system/initrd.target.wants/aurora-whole-disk-initramfs.service>"
            "../aurora-whole-disk-initramfs.service", added)

    @unittest.skipIf(sys.platform == "darwin" or not shutil.which("make"),
                     "needs make and the GNU install and sed")
    def test_make_install_wires_mkinitcpio_and_the_shared_runner(self):
        with tempfile.TemporaryDirectory() as d:
            result = subprocess.run(
                ["make", "install", f"DESTDIR={d}"],
                cwd=os.path.join(HERE, "..", "tools", "whole-disk"),
                capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            expected = [
                "usr/lib/aurora-whole-disk/initramfs-runner",
                "usr/lib/aurora-whole-disk/initcpio/aurora-whole-disk-initramfs.service",
                "usr/lib/aurora-whole-disk/initcpio/aurora-whole-disk-sysroot.conf",
                "usr/lib/initcpio/install/aurora-whole-disk",
                "usr/lib/initcpio/hooks/aurora-whole-disk",
                "etc/mkinitcpio.conf.d/96-aurora-whole-disk.conf",
                "usr/lib/dracut/modules.d/90aurora-whole-disk/aurora-whole-disk-initramfs.sh",
            ]
            for rel in expected:
                self.assertTrue(os.path.exists(os.path.join(d, rel)), rel)
            with open(os.path.join(d, "usr/lib/initcpio/install/aurora-whole-disk")) as f:
                install_hook = f.read()
            self.assertNotIn("@PYTHON@", install_hook)
            self.assertNotIn("@LIBDIR@", install_hook)
            self.assertNotIn("@PREFIX@", install_hook)
            self.assertIn("/usr/lib/aurora-whole-disk", install_hook)


class InitramfsHelpers(unittest.TestCase):
    def test_esp_lookup_found_immediately_does_not_sleep(self):
        esp_uuid = "11111111-0000-4000-8000-00000abcdef4"
        present = {"/sys/class/block/vda4/partition", "/dev/vda4"}
        for queried, reported in ((esp_uuid, esp_uuid.lower()),
                                  (esp_uuid.lower(), esp_uuid.upper())):
            with self.subTest(queried=queried, reported=reported):
                commands = []

                def fake_run(argv, input=None, check=True):
                    commands.append(argv)
                    return reported + "\n"

                with mock.patch.object(wd.os.path, "exists",
                                       side_effect=present.__contains__), \
                        mock.patch.object(wd.os, "listdir", return_value=["vda", "vda4"]), \
                        mock.patch.object(wd, "run", side_effect=fake_run), \
                        mock.patch.object(wd.time, "sleep") as sleep:
                    self.assertEqual(wd.initramfs_esp(queried), "/dev/vda4")
                    sleep.assert_not_called()
                self.assertEqual(commands, [[
                    "blkid", "-p", "-s", "PART_ENTRY_UUID", "-o", "value", "/dev/vda4"]])

    def test_esp_lookup_polls_until_apple_nvme_partition_appears(self):
        esp_uuid = "11111111-0000-4000-8000-00000abcdef4"
        scans = []
        now = [0.0]

        def listdir(path):
            scans.append(path)
            return ["vda", "vda4"] if len(scans) >= 3 else ["vda"]

        def exists(path):
            return "vda4" in path and len(scans) >= 3

        def fake_run(argv, input=None, check=True):
            return esp_uuid.lower() + "\n"

        def sleep(seconds):
            now[0] += seconds

        with mock.patch.object(wd.os.path, "exists", side_effect=exists), \
                mock.patch.object(wd.os, "listdir", side_effect=listdir), \
                mock.patch.object(wd, "run", side_effect=fake_run), \
                mock.patch.object(wd.time, "monotonic", side_effect=lambda: now[0]), \
                mock.patch.object(wd.time, "sleep", side_effect=sleep) as sleep_mock:
            self.assertEqual(wd.initramfs_esp(esp_uuid), "/dev/vda4")
        self.assertEqual(len(scans), 3)
        self.assertEqual(sleep_mock.call_count, 2)

    def test_unprobed_esp_times_out_and_returns_five_for_pre_mount_retry(self):
        now = [0.0]

        def sleep(seconds):
            now[0] += seconds

        with mock.patch.object(wd.os.path, "exists", return_value=False), \
                mock.patch.object(wd.os, "listdir", return_value=["vda"]), \
                mock.patch.object(wd.time, "monotonic", side_effect=lambda: now[0]), \
                mock.patch.object(wd.time, "sleep", side_effect=sleep) as sleep_mock:
            with self.assertRaisesRegex(wd.NotReady, "isn't visible yet"):
                wd.initramfs_esp(wd.norm(U["esp"]))
        self.assertGreaterEqual(now[0], wd.ESP_PROBE_SECONDS)
        self.assertLess(now[0], wd.ESP_PROBE_SECONDS + 2 * wd.ESP_PROBE_INTERVAL)
        self.assertLessEqual(sleep_mock.call_count, 81)
        err = io.StringIO()
        with mock.patch.object(wd, "REMOVE_MACOS_ENABLED", True), \
                mock.patch.object(wd, "cmd_initramfs", side_effect=wd.NotReady("not visible")), \
                tempfile.TemporaryDirectory() as run_dir, contextlib.redirect_stderr(err):
            self.assertEqual(wd.main(["--run-dir", run_dir, "initramfs"]), 5)
        self.assertIn("not visible", err.getvalue())

    def test_root_format_refusals_are_explicitly_fallback_eligible(self):
        with mock.patch.object(wd, "run", return_value="ext4\n"):
            self.assertEqual(wd.initramfs_filesystem("/dev/d6"), "ext4")
        with mock.patch.object(wd, "run", return_value="xfs\n"):
            with self.assertRaisesRegex(wd.RootUnsupported, "Unsupported root format"):
                wd.initramfs_filesystem("/dev/d6")

        def multi(argv, input=None, check=True):
            return "btrfs\n" if argv[0] == "blkid" else "num_devices 2\n"

        with mock.patch.object(wd, "run", side_effect=multi):
            with self.assertRaisesRegex(wd.RootUnsupported, "single-device btrfs"):
                wd.initramfs_filesystem("/dev/d6")

    def test_offline_growth_for_ext4_btrfs_and_deferred_luks(self):
        with mock.patch.object(wd, "run") as run, contextlib.redirect_stdout(io.StringIO()):
            wd.initramfs_grow("/dev/d6", "crypto_LUKS", "/unused")
            run.assert_not_called()
        result = types.SimpleNamespace(returncode=0, stdout="", stderr="")
        with mock.patch.object(wd.subprocess, "run", return_value=result) as check, \
                mock.patch.object(wd, "run") as run, contextlib.redirect_stdout(io.StringIO()):
            wd.initramfs_grow("/dev/d6", "ext4", "/unused")
            check.assert_called_once_with(
                ["e2fsck", "-fy", "/dev/d6"], capture_output=True, text=True)
            run.assert_called_once_with(["resize2fs", "/dev/d6"])
        with tempfile.TemporaryDirectory() as d, mock.patch.object(wd, "run") as run, \
                contextlib.redirect_stdout(io.StringIO()):
            wd.initramfs_grow("/dev/d6", "btrfs", d)
            where = os.path.join(d, "root")
            self.assertEqual(run.call_args_list, [
                mock.call(["mount", "-t", "btrfs", "-o", "subvolid=5,nodev,nosuid,noexec",
                           "/dev/d6", where]),
                mock.call(["btrfs", "filesystem", "resize", "max", where]),
                mock.call(["umount", where]),
            ])

    def test_grow_luks_ext4_after_unlock(self):
        with tempfile.TemporaryDirectory() as esp:
            uid = wd.norm(U["root"])
            part = {"uuid": uid, "node": "/dev/d6", "size": 200 * MIB}
            done = dict(
                schema=1, boot_mode="single_boot", one_shot_initramfs=True,
                layout="initramfs", phase="claimed", rootFormat="crypto_LUKS",
                claimedPartitionUUID=uid, claimedSize=part["size"])
            wd.write_atomic(os.path.join(esp, wd.DONE), done)
            wd.write_atomic(os.path.join(esp, wd.LUKS_GROW), {"rootUUID": uid})
            crypt = {"part": "/dev/d6", "node": "/dev/dm-0", "name": "root",
                     "offset": 16 * MIB, "length": 100 * MIB}
            room = part["size"] - crypt["offset"]
            a = types.SimpleNamespace(
                disk="/dev/d", root="/", grow_luks=True, dry_run=False, yes=True)
            calls = []

            def fake_run(argv, input=None, check=True):
                calls.append(argv)
                if argv[0] == "findmnt" and "FSTYPE" in argv:
                    return "ext4\n"
                if argv[0] == "findmnt" and "SOURCE" in argv:
                    return "cryptroot\n"
                return ""

            with mock.patch.object(wd, "disk_locked", lambda disk: contextlib.nullcontext()), \
                    mock.patch.object(wd, "read_gpt", return_value={"parts": [part]}), \
                    mock.patch.object(wd, "require_geometry"), \
                    mock.patch.object(wd, "run", side_effect=fake_run), \
                    mock.patch.object(wd, "crypt_mapping",
                                      side_effect=[crypt, dict(crypt, length=room)]), \
                    mock.patch.object(wd.os, "sync"), \
                    contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(wd.grow_luks_root(a, {"esp": U["esp"]}, esp), 0,
                                 out.getvalue())
            self.assertFalse(os.path.exists(os.path.join(esp, wd.LUKS_GROW)))
            self.assertEqual(calls, [
                ["findmnt", "-n", "-o", "FSTYPE", "--mountpoint", "/"],
                ["findmnt", "-n", "-o", "SOURCE", "--mountpoint", "/"],
                ["cryptsetup", "resize", "root"],
                ["resize2fs", "/dev/dm-0"],
            ])

    def test_pending_verify_readback_error_halts_as_mismatch(self):
        uid = wd.norm(U["root"])
        done = {"pendingVerify": {
            "key": "root", "uuid": uid, "from": 9217 * MIB, "to": 3073 * MIB,
            "size": 4096 * MIB, "sha256": "verified",
        }}
        parts = [{"uuid": uid, "node": "/dev/d6", "start": 3073 * MIB, "size": 7168 * MIB}]
        with mock.patch.object(wd, "exclusive", side_effect=wd.Refusal("device is in use")):
            with self.assertRaisesRegex(wd.PostSwitchMismatch, "couldn't be read back"):
                wd.initramfs_pending_verify(done, parts)

    def test_move_one_refuses_self_and_neighbor_overlap_before_copying(self):
        part = {"node": "/dev/d6", "uuid": "U", "start": 100 * MIB, "size": 50 * MIB}
        neighbor = {"node": "/dev/d5", "uuid": "V", "start": 20 * MIB, "size": 30 * MIB}
        for dst in (80 * MIB, 20 * MIB):
            with self.subTest(dst=dst), mock.patch.object(wd, "Direct") as direct, \
                    mock.patch.object(wd, "exclusive"):
                gpt = {"first": MIB, "last": 1000 * MIB, "parts": [neighbor, part]}
                with self.assertRaisesRegex(wd.Refusal, "isn't clear"):
                    wd._move_one("/dev/d", gpt, part, dst, "root", 150 * MIB)
                direct.assert_not_called()


def sfdisk_has_sector_size():
    """Ubuntu 24.04's sfdisk (2.39) has no --sector-size."""
    return "--sector-size" in subprocess.run(["sfdisk", "--help"], capture_output=True,
                                             text=True).stdout


@unittest.skipUnless(shutil.which("sfdisk"), "needs sfdisk")
class RawGpt(unittest.TestCase):
    """The tool's own GPT editor on an image file (both sector sizes): only
    the planned fields change, every other byte of every entry (attribute
    bits 3-47 too) stays, in both copies."""

    def make(self, sector):
        self.sfdisk = ["sfdisk"]
        if sector != 512:
            if not sfdisk_has_sector_size():
                self.skipTest("needs an sfdisk with --sector-size")
            self.sfdisk += ["--sector-size", str(sector)]
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir)
        self.img = os.path.join(self.dir, "disk.img")
        with open(self.img, "wb") as f:
            f.truncate(15 << 30)
        subprocess.run([*self.sfdisk, "--quiet", self.img],
                       input=fx.sfdisk_script(sector), text=True, check=True)
        self.ss = sector
        t = json.loads(subprocess.run([*self.sfdisk, "--json", self.img],
                                      capture_output=True, text=True, check=True).stdout)
        self.by = {p["name"]: {"uuid": p["uuid"].upper(), "start": p["start"] * sector,
                               "size": p["size"] * sector, "node": p["node"]}
                   for p in t["partitiontable"]["partitions"]}
        if sector == 512:
            self.gpt = wd.read_gpt(self.img)
        # Attribute bits sfdisk can't print, set raw.
        io = wd.FileIO(self.img)
        try:
            t = wd.gpt_load(io, sector, 15 << 30)
            ents = []
            for e in t["entries"]:
                e = bytearray(e)
                if e[0:16] != wd.ZERO_GUID:
                    name = wd.entry_info(e)["name"]
                    struct.pack_into("<Q", e, 48, ATTRS.get(name, 0))
                ents.append(bytes(e))
            wd.gpt_store(io, t, ents)
        finally:
            io.close()
        return wd.gpt_raw_entries(self.img, sector)

    def check_only(self, before, after, changed):
        """Every entry byte-equal in both copies except the fields named."""
        for uid, copies in before.items():
            if uid in changed:
                continue
            self.assertEqual(after.get(uid), copies, uid)
        for uid in after:
            self.assertEqual(after[uid]["primary"], after[uid]["backup"])

    def edit_raw(self, sector, ops):
        """gpt_edit's write path without its sfdisk read-back (sfdisk takes
        files as 512-byte-sector disks)."""
        io = wd.FileIO(self.img)
        try:
            t = wd.gpt_load(io, sector, 15 << 30)
            live = t["primary"] or t["backup"]
            ents = wd.gpt_apply(t["entries"], sector, [o for o in ops if o[0] != "delete"],
                                live["first"], live["last"])
            for o in ops:
                if o[0] == "delete":  # what Recovery's deleteContainer leaves
                    i = wd._slot(ents, o[1])
                    ents[i] = bytes(wd.ENTRY)
            wd.gpt_store(io, t, ents)
        finally:
            io.close()

    def test_move_keeps_every_other_byte(self):
        for sector in (512, 4096):
            with self.subTest(sector=sector):
                before = self.make(sector)
                stub = self.by["stub"]
                self.assertEqual(wd.entry_info(bytes.fromhex(before[stub["uuid"]]["primary"][1]))
                                 ["attrs"], 0x20)
                if sector == 512:
                    new = wd.gpt_edit(self.img, self.gpt, [("move", stub["uuid"], 513 * MIB)])
                    moved = next(p for p in new["parts"] if p["uuid"] == stub["uuid"])
                    self.assertEqual((moved["start"], moved["size"]), (513 * MIB, stub["size"]))
                else:
                    self.edit_raw(sector, [("move", stub["uuid"], 513 * MIB)])
                after = wd.gpt_raw_entries(self.img, sector)
                self.check_only(before, after, {stub["uuid"]})
                b = bytes.fromhex(before[stub["uuid"]]["primary"][1])
                a = bytes.fromhex(after[stub["uuid"]]["primary"][1])
                self.assertEqual(a[:32] + a[48:], b[:32] + b[48:])  # all but first/last LBA
                self.assertEqual(wd.entry_info(a)["first"] * sector, 513 * MIB)
                self.assertEqual(wd.entry_info(a)["last"] - wd.entry_info(a)["first"],
                                 wd.entry_info(b)["last"] - wd.entry_info(b)["first"])
                isc = self.by["isc"]["uuid"]
                self.assertEqual(wd.entry_info(bytes.fromhex(after[isc]["backup"][1]))["attrs"],
                                 0x1000000000000021)
                v = subprocess.run([*self.sfdisk, "--verify", self.img],
                                   capture_output=True, text=True)
                self.assertEqual(v.returncode, 0, v.stdout + v.stderr)

    def test_add_and_merge(self):
        self.make(512)
        root, macos = self.by["root"], self.by["macos"]
        # macOS gone (its entry emptied, raw), a new partition in its place,
        # then folded into root's entry.
        self.edit_raw(512, [("delete", macos["uuid"])])
        gpt = wd.read_gpt(self.img)
        self.assertNotIn(macos["uuid"], {p["uuid"] for p in gpt["parts"]})
        before = wd.gpt_raw_entries(self.img, 512)
        uid = "22222222-3333-4444-8555-666666666666"
        gpt = wd.gpt_edit(self.img, gpt, [("add", macos["start"], 1 << 30, wd.LINUX,
                                           wd.CLAIM_NAME, uid)])
        added = next(p for p in gpt["parts"] if p["uuid"] == wd.norm(uid))
        self.assertEqual((added["start"], added["size"], added["name"]),
                         (macos["start"], 1 << 30, wd.CLAIM_NAME))
        self.check_only(before, wd.gpt_raw_entries(self.img, 512), {wd.norm(uid)})
        new_slot = wd.gpt_raw_entries(self.img, 512)[wd.norm(uid)]["primary"][0]
        gpt = wd.gpt_edit(self.img, gpt, [("merge", uid, root["uuid"])])
        after = wd.gpt_raw_entries(self.img, 512)
        self.assertNotIn(wd.norm(uid), after)
        slot, raw = after[root["uuid"]]["primary"]
        self.assertEqual(slot, new_slot)
        b, a = bytes.fromhex(before[root["uuid"]]["primary"][1]), bytes.fromhex(raw)
        self.assertEqual(a[:32] + a[40:], b[:32] + b[40:])  # old entry, new first LBA
        self.assertEqual(wd.entry_info(a)["attrs"], ATTRS["root"])
        self.assertEqual(wd.entry_info(a)["first"] * 512, macos["start"])
        self.check_only(before, after, {root["uuid"], wd.norm(uid)})

    def test_move_and_extend_keeps_the_entry_and_its_end(self):
        """An encrypted root's entry: new first LBA, old last LBA, nothing
        else, in one table write."""
        self.make(512)
        root, macos = self.by["root"], self.by["macos"]
        self.edit_raw(512, [("delete", macos["uuid"])])
        gpt = wd.read_gpt(self.img)
        before = wd.gpt_raw_entries(self.img, 512)
        end = root["start"] + root["size"]
        gpt = wd.gpt_edit(self.img, gpt, [("move", root["uuid"], macos["start"]),
                                          ("extend", root["uuid"], end)])
        moved = next(p for p in gpt["parts"] if p["uuid"] == root["uuid"])
        self.assertEqual((moved["start"], moved["start"] + moved["size"]), (macos["start"], end))
        after = wd.gpt_raw_entries(self.img, 512)
        self.check_only(before, after, {root["uuid"]})
        b = bytes.fromhex(before[root["uuid"]]["primary"][1])
        a = bytes.fromhex(after[root["uuid"]]["primary"][1])
        self.assertEqual(after[root["uuid"]]["primary"][0], before[root["uuid"]]["primary"][0])
        self.assertEqual(a[:32] + a[40:], b[:32] + b[40:])  # all but the first LBA
        with self.assertRaisesRegex(wd.Refusal, "sector boundary"):
            wd.gpt_edit(self.img, gpt, [("extend", root["uuid"], macos["start"])])

    def test_torn_primary_falls_back_to_backup(self):
        self.make(512)
        with open(self.img, "r+b") as f:
            f.seek(512 + 60)
            f.write(b"\xff")  # inside the disk GUID: the header CRC is now wrong
        io = wd.FileIO(self.img)
        try:
            t = wd.gpt_load(io, 512, 15 << 30)
        finally:
            io.close()
        self.assertIsNone(t["primary"])
        self.assertIsNotNone(t["backup"])
        stub = self.by["stub"]
        self.edit_raw(512, [("move", stub["uuid"], 513 * MIB)])
        io = wd.FileIO(self.img)
        try:
            t = wd.gpt_load(io, 512, 15 << 30)
        finally:
            io.close()
        self.assertEqual(t["primary"]["array"], t["backup"]["array"])

    def primary_array(self, sector):
        """The primary as Linux reads it: header and entry CRCs must hold."""
        with open(self.img, "rb") as f:
            f.seek(sector)
            h = wd.gpt_header(f.read(sector))
            if h is None:
                return None
            f.seek(h["entries"] * sector)
            arr = f.read(h["n"] * wd.ENTRY)
        return arr if wd._crc(arr) == h["crc"] else None

    def test_store_cut_after_any_write_keeps_a_valid_primary(self):
        """A power cut or kill after any write of gpt_store: the primary is
        always valid, the old table or the new one (Linux uses no backup)."""
        self.make(4096)
        old = self.primary_array(4096)
        io = wd.FileIO(self.img)
        t = wd.gpt_load(io, 4096, 15 << 30)
        live = t["primary"]
        new = wd.gpt_apply(t["entries"], 4096, [("move", self.by["stub"]["uuid"], 513 * MIB)],
                           live["first"], live["last"])
        io.close()
        writes = []

        class Cut(Exception):
            pass

        class CutIO(wd.FileIO):
            def __init__(self, path, after):
                super().__init__(path)
                self.after = after

            def write(self, off, data):
                if len(writes) == self.after:
                    raise Cut
                writes.append((off, len(data)))
                super().write(off, data)

        n = None
        for after in range(0, 10):
            self.make(4096)  # the old table again, both copies
            old = self.primary_array(4096)
            writes.clear()
            io = CutIO(self.img, after)
            t = wd.gpt_load(io, 4096, 15 << 30)
            try:
                wd.gpt_store(io, t, new)
                n = len(writes)
            except Cut:
                pass
            finally:
                io.close()
            got = self.primary_array(4096)
            with self.subTest(after=after):
                self.assertIn(got, (old, b"".join(new)))
            if n is not None:
                break
        self.assertEqual(n, 2)  # one write per copy, header and entries together

    def test_store_holds_off_sigterm(self):
        self.make(512)
        got = []
        prev = signal.signal(signal.SIGTERM, lambda *_: got.append(self.primary_array(512)))
        try:
            class KillIO(wd.FileIO):
                def write(self, off, data):
                    os.kill(os.getpid(), signal.SIGTERM)
                    super().write(off, data)
            io = KillIO(self.img)
            t = wd.gpt_load(io, 512, 15 << 30)
            new = wd.gpt_apply(t["entries"], 512, [("move", self.by["stub"]["uuid"], 513 * MIB)],
                               t["primary"]["first"], t["primary"]["last"])
            wd.gpt_store(io, t, new)
            io.close()
        finally:
            signal.signal(signal.SIGTERM, prev)
        # The handler ran once, after both copies were written.
        self.assertEqual(got, [b"".join(new)])

    def test_apply_refusals(self):
        self.make(4096)
        io = wd.FileIO(self.img)
        try:
            t = wd.gpt_load(io, 4096, 15 << 30)
        finally:
            io.close()
        live = t["primary"]
        with self.assertRaisesRegex(wd.Refusal, "sector boundary"):
            wd.gpt_apply(t["entries"], 4096, [("move", self.by["stub"]["uuid"], 4097)],
                         live["first"], live["last"])
        with self.assertRaisesRegex(wd.Refusal, "usable range"):
            wd.gpt_apply(t["entries"], 4096, [("move", self.by["stub"]["uuid"], 0)],
                         live["first"], live["last"])
        with self.assertRaisesRegex(wd.Refusal, "0 entries"):
            wd.gpt_apply(t["entries"], 4096, [("move", U["new"], 4096)], live["first"],
                         live["last"])


class ProgressReports(unittest.TestCase):
    """The optional progress command (AURORA_WHOLE_DISK_PROGRESS)."""

    class Child:
        def __init__(self, running):
            self.running = running

        def poll(self):
            return None if self.running else 0

    def reporter(self, command="show --now", running=False):
        self.now, self.calls = 0.0, []

        def start(argv, **kw):
            self.calls.append(argv)
            self.assertTrue(kw["start_new_session"])
            return self.Child(running)

        old = os.environ.get(wd.PROGRESS_ENV)
        if command is None:
            os.environ.pop(wd.PROGRESS_ENV, None)
        else:
            os.environ[wd.PROGRESS_ENV] = command
        self.addCleanup(lambda: os.environ.pop(wd.PROGRESS_ENV, None) if old is None
                        else os.environ.__setitem__(wd.PROGRESS_ENV, old))
        def pause(seconds):
            self.now += seconds

        return wd.Progress(clock=lambda: self.now, start=start, pause=pause)

    def test_nothing_is_started_without_the_variable(self):
        p = self.reporter(command=None)
        p.measure(100, "Moving")
        p.add(50)
        p.say(100, "Restarting")
        self.assertEqual(self.calls, [])

    def test_bytes_become_a_percentage_between_the_bounds_with_the_time_left(self):
        p = self.reporter()
        p.measure(1000, "Moving", lo=10, hi=100)
        self.assertEqual(self.calls, [["show", "--now", "10", "Moving."]])
        self.now = 2
        p.add(100)
        self.assertEqual(self.calls[-1], ["show", "--now", "19", "Moving."])
        self.now = 10
        p.add(400)  # half done in 10 s: 10 s to go
        self.assertEqual(self.calls[-1], ["show", "--now", "55", "Moving, less than a minute left."])
        self.now = 200
        p.add(1)  # slower by more than a minute: the estimate may go up
        self.assertEqual(self.calls[-1][3], "Moving, about 4 minutes left.")
        self.now = 202
        p.add(1)
        self.assertEqual(self.calls[-1][3], "Moving, about 4 minutes left.")
        self.now = 1000
        p.add(10_000)
        self.assertEqual(self.calls[-1][2], "100")
        p.done()
        p.add(1)
        self.assertEqual(len(self.calls), 6)

    def test_the_estimate_does_not_waver_at_a_minute_boundary(self):
        p = self.reporter()
        p.measure(1000, "Moving")
        self.now = 100
        p.add(400)  # 150 s to go: 3 minutes
        self.now = 101
        p.add(110)  # 97 s: 2 minutes
        self.now = 130
        p.add(1)  # 124 s, which alone would say 3 again
        self.assertEqual([c[3] for c in self.calls[1:]],
                         ["Moving, about 3 minutes left.", "Moving, about 2 minutes left.",
                          "Moving, about 2 minutes left."])

    def test_the_last_report_before_a_restart_is_held(self):
        p = self.reporter()
        p.say(100, "Restarting", hold=3)
        self.assertEqual(self.calls, [["show", "--now", "100", "Restarting"]])
        self.assertEqual(self.now, 3)

    def test_a_held_report_gives_up_on_a_report_that_never_ends(self):
        p = self.reporter(running=True)
        p.say(1, "Moving")
        p.say(100, "Restarting", hold=3)
        self.assertEqual(len(self.calls), 1)
        self.assertLess(self.now, 4)

    def test_at_most_one_report_a_second_while_measuring(self):
        p = self.reporter()
        p.measure(1000, "Moving")
        for _ in range(5):
            self.now += 0.3
            p.add(1)
        self.assertEqual(len(self.calls), 2)

    def test_a_report_is_skipped_while_the_one_before_still_runs(self):
        p = self.reporter(running=True)
        p.say(None, "Growing")
        self.assertEqual(self.calls, [["show", "--now", "", "Growing"]])
        self.now = 60
        p.say(100, "Restarting")
        self.assertEqual(len(self.calls), 1)

    def test_a_missing_command_is_ignored(self):
        os.environ[wd.PROGRESS_ENV] = "/nonexistent/progress-command"
        self.addCleanup(os.environ.pop, wd.PROGRESS_ENV, None)
        p = wd.Progress()
        p.say(1, "Moving")
        self.assertIsNone(p.child)

    def test_time_left(self):
        self.assertEqual(wd.time_left(1), "less than a minute left")
        self.assertEqual(wd.time_left(2), "about 2 minutes left")
        self.assertEqual(wd.time_left(182), "about 3 h 2 min left")


class SmallChecks(unittest.TestCase):
    def test_read_gpt_needs_sector_size(self):
        orig = wd.run
        wd.run = lambda argv, input=None, check=True: json.dumps(
            {"partitiontable": {"label": "gpt", "firstlba": 6, "lastlba": 100, "partitions": []}})
        try:
            with self.assertRaisesRegex(wd.Refusal, "sector size"):
                wd.read_gpt(os.devnull)
        finally:
            wd.run = orig

    def test_swap_on_root(self):
        swaps = ("Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n"
                 "/dev/zram0                              partition\t8388604\t\t0\t\t100\n"
                 "/var/swap/swap\\040file                    file\t\t4194300\t\t0\t\t-2\n")
        seen = []

        def where(path):
            seen.append(path)
            return "/dev/nvme0n1p6"
        self.assertIn("swap on the root", wd.swap_problem(swaps, where, {"/dev/nvme0n1p6"}))
        self.assertEqual(seen, ["/var/swap/swap file"])
        self.assertIsNone(wd.swap_problem(swaps, lambda p: "/dev/sda1", {"/dev/nvme0n1p6"}))
        self.assertIsNone(wd.swap_problem(swaps.splitlines()[0], where, {"/dev/nvme0n1p6"}))

    def test_kernel_sync_keeps_partitions_systemd_needs(self):
        """After a merge that left the old root in the kernel (systemd still
        tied /home to it), a rerun in the same boot must not delete it."""
        gpt = {"parts": [{"node": "/dev/vda2", "start": 100, "size": 900}]}
        calls = []
        saved = {k: getattr(wd, k) for k in ("kernel_parts", "kernel_node", "bound_to", "run")}
        wd.kernel_parts = lambda disk: {"2": (100, 400), "6": (500, 500)}
        wd.kernel_node = lambda disk, nr: f"/dev/vda{nr}"
        wd.run = lambda argv, input=None, check=True: calls.append(argv) or ""
        try:
            for bound, deleted in (([u"home.mount", "var.mount"], False), ([], True)):
                with self.subTest(bound=bound):
                    calls.clear()
                    wd.bound_to = lambda node: bound if node == "/dev/vda6" else []
                    held = wd.kernel_sync("/dev/vda", gpt, locked=True)
                    self.assertEqual(any(c[:2] == ["partx", "--delete"] for c in calls), deleted)
                    self.assertEqual(held, {} if deleted else {"/dev/vda6": bound})
        finally:
            for k, v in saved.items():
                setattr(wd, k, v)

    def test_btrfs_rejects_unavailable_or_incomplete_geometry(self):
        # Even 'show --raw' can succeed with an inaccessible device and
        # advertise the mapped root as size 0, used 0 and MISSING.
        good = "devid 1 size 1024 used 512 path /dev/null\n"
        for report in (
                "devid 1 size 0 used 0 path /dev/null MISSING\n",
                "devid 1 size 0 used 0 path /dev/null\n",
                "devid 1 size 1024 used 0 path /dev/null\n",
                "devid 1 size 1024 used 1025 path /dev/null\n",
                good.rstrip() + " MISSING\n",
                good + "devid 2 size 1024 used 512 path missing\n",
                good + "devid 2 size unknown used 512 path /dev/zero\n",
                good + good,
                "Total devices 2 FS bytes used 512\n" + good,
                ""):
            with self.subTest(report=report), mock.patch.object(wd, "run", return_value=report):
                with self.assertRaisesRegex(wd.Refusal, "btrfs"):
                    wd.btrfs_devs("/")

    def test_root_devices_rejects_missing_second_device_before_claim(self):
        show = ("Total devices 2 FS bytes used 512\n"
                "devid 1 size 1024 used 512 path /dev/null\n"
                "devid 2 size 0 used 0 path /dev/zero MISSING\n")
        with mock.patch.object(wd, "run", side_effect=["btrfs\n", show]) as run:
            with self.assertRaisesRegex(wd.Refusal, "btrfs"):
                wd.root_devices("/")
            self.assertEqual(run.call_count, 2)

    def test_btrfs_allows_an_unallocated_new_device_beside_root(self):
        show = ("Total devices 2 FS bytes used 512\n"
                "devid 1 size 1024 used 512 path /dev/null\n"
                "devid 2 size 2048 used 0 path /dev/zero\n")
        with mock.patch.object(wd, "run", return_value=show):
            self.assertEqual(wd.btrfs_devs("/"), [
                {"devid": "1", "size": 1024, "used": 512, "path": "/dev/null"},
                {"devid": "2", "size": 2048, "used": 0, "path": "/dev/zero"}])

    def test_root_devices_resolves_links(self):
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d)
        link = os.path.join(d, "by-uuid-link")
        os.symlink("/dev/null", link)
        out = {"findmnt": "btrfs\n",
               "btrfs": f"Label: none  uuid: x\n\tdevid    1 size 1 used 1 path {link}\n",
               "lsblk": "part\n"}
        orig = wd.run
        wd.run = lambda argv, input=None, check=True: out[argv[0]]
        try:
            self.assertEqual(wd.root_devices("/"), ["/dev/null"])
        finally:
            wd.run = orig

    def test_remove_macos_disabled_by_default(self):
        self.assertFalse(wd.REMOVE_MACOS_ENABLED)
        env = {k: v for k, v in os.environ.items() if k != wd.EXPERIMENTAL_ENV_VAR}
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(wd, "EXPERIMENTAL_FLAG_FILE", "/nonexistent/whole-disk-experimental"):
            self.assertFalse(wd.is_experimental_enabled())
            with self.assertRaisesRegex(wd.Refusal, "temporarily disabled: see issue #423"):
                wd.require_enabled()
            for argv in (["plan"], ["move", "--dry-run"], ["claim", "--dry-run"], ["initramfs"],
                         ["thaw"]):
                err = io.StringIO()
                with self.subTest(argv=argv), contextlib.redirect_stderr(err):
                    rc = wd.main(argv)
                self.assertEqual(rc, 2)
                self.assertIn("temporarily disabled: see issue #423", err.getvalue())

    def test_experimental_opt_in_enables_commands(self):
        with tempfile.TemporaryDirectory() as d:
            flag = os.path.join(d, "whole-disk-experimental")
            env_clean = {k: v for k, v in os.environ.items() if k != wd.EXPERIMENTAL_ENV_VAR}
            with mock.patch.dict(os.environ, env_clean, clear=True), \
                    mock.patch.object(wd, "EXPERIMENTAL_FLAG_FILE", flag):
                os.environ[wd.EXPERIMENTAL_ENV_VAR] = "0"
                self.assertFalse(wd.is_experimental_enabled())
                with self.assertRaisesRegex(wd.Refusal, "temporarily disabled: see issue #423"):
                    wd.require_enabled()

                os.environ[wd.EXPERIMENTAL_ENV_VAR] = "1"
                self.assertTrue(wd.is_experimental_enabled())
                wd.require_enabled()
                for subcmd, handler in (("plan", "cmd_plan"), ("move", "cmd_move"),
                                        ("claim", "cmd_claim"), ("initramfs", "cmd_initramfs")):
                    err = io.StringIO()
                    with mock.patch.object(wd, handler, return_value=0) as m, \
                            mock.patch.object(wd, "reservation_locked",
                                              return_value=contextlib.nullcontext()), \
                            contextlib.redirect_stderr(err):
                        argv = [subcmd] if subcmd == "plan" else [subcmd, "--dry-run"]
                        self.assertEqual(wd.main(argv), 0)
                        m.assert_called_once()
                    self.assertIn("experimental whole-disk mode enabled (issue #423", err.getvalue())

                del os.environ[wd.EXPERIMENTAL_ENV_VAR]
                self.assertFalse(wd.is_experimental_enabled())
                os.mkdir(flag)
                self.assertFalse(wd.is_experimental_enabled())
                os.rmdir(flag)
                with open(flag, "w") as f:
                    f.write("1\n")
                self.assertTrue(wd.is_experimental_enabled())
                wd.require_enabled()
                for subcmd, handler in (("plan", "cmd_plan"), ("move", "cmd_move"),
                                        ("claim", "cmd_claim"), ("initramfs", "cmd_initramfs")):
                    err = io.StringIO()
                    with mock.patch.object(wd, handler, return_value=0) as m, \
                            mock.patch.object(wd, "reservation_locked",
                                              return_value=contextlib.nullcontext()), \
                            contextlib.redirect_stderr(err):
                        argv = [subcmd] if subcmd == "plan" else [subcmd, "--dry-run"]
                        self.assertEqual(wd.main(argv), 0)
                        m.assert_called_once()
                    self.assertIn("experimental whole-disk mode enabled (issue #423", err.getvalue())
                os.unlink(flag)
                self.assertFalse(wd.is_experimental_enabled())


class EncryptedRoot(unittest.TestCase):
    """An encrypted (dm-crypt) root: what is read of the mapping and what
    of the partition has to be copied. The move itself is in image-test.sh."""

    CRYPT = {"node": "/dev/dm-0", "name": "root", "part": "/dev/vda6", "offset": 16 * MIB,
             "length": 100 * 1024 * MIB}

    def test_copy_space_checks_mapping_and_allocation(self):
        crypt = self.CRYPT
        part = dict(node=crypt["part"], size=crypt["length"] + crypt["offset"])
        fs = dict(path=crypt["node"], size=crypt["length"], used=2 << 30)
        hole = crypt["offset"] + (3 << 30)
        self.assertEqual(wd.crypt_copy_space(crypt, part, hole + MIB - 1, [fs]), 3 << 30)
        for devices in ([], [fs, fs], [dict(fs, path="/dev/dm-8")], [dict(fs, size=fs["size"] + 1)],
                        [dict(fs, used=0)], [dict(fs, used=fs["size"] + 1)]):
            with self.subTest(devices=devices), self.assertRaises(wd.Refusal):
                wd.crypt_copy_space(crypt, part, hole, devices)
        for changed in (dict(part, size=part["size"] - 1), dict(part, node="/dev/vda7")):
            with self.assertRaises(wd.Refusal):
                wd.crypt_copy_space(crypt, changed, hole, [fs])
        with self.assertRaisesRegex(wd.Refusal, "1 GiB reserve"):
            wd.crypt_copy_space(crypt, part, wd.MIN_CLAIM, [fs])
        with self.assertRaisesRegex(wd.Refusal, "1,048,576 bytes"):
            wd.crypt_copy_space(crypt, part, hole - 4096, [fs])

    def test_physical_usage_excludes_reserve_and_counts_both_dup_copies(self):
        rows = [
            {"bg-type": "Data", "bg-profile": "single", "total": 32 * MIB, "used": 24 * MIB},
            {"bg-type": "Metadata", "bg-profile": "DUP", "total": 8 * MIB, "used": 5 * MIB},
            {"bg-type": "System", "bg-profile": "DUP", "total": 2 * MIB, "used": MIB},
            {"bg-type": "GlobalReserve", "bg-profile": "single", "total": MIB, "used": MIB},
        ]

        def usage(items, allocated=52 * MIB):
            return wd.btrfs_physical_used(json.dumps({"filesystem-df": items}), allocated)

        self.assertEqual(usage(rows), 36 * MIB)
        self.assertEqual(usage(rows[:3][::-1]), 36 * MIB)
        self.assertIsNone(usage(rows, 52 * MIB + 4096))
        self.assertIsNone(usage([dict(row, used=0) for row in rows]))
        for items in (None, {}, rows[1:], rows + [rows[0]], rows + [None], rows + [{}]):
            with self.subTest(items=items):
                self.assertIsNone(usage(items))
        for bad in ({"used": -1}, {"total": 0}, {"used": 33 * MIB}, {"used": True},
                    {"total": "0"}, {"bg-profile": "RAID1"}, {"bg-type": "Data+Metadata"}):
            with self.subTest(field=bad):
                self.assertIsNone(usage([dict(rows[0], **bad)] + rows[1:]))

    def test_occupied_and_shrink_limits_are_separate_and_diagnostic_only(self):
        target = 3 << 30
        fs = dict(size=6 << 30, used=4 << 30, devid="5")
        df = json.dumps({"filesystem-df": [
            {"bg-type": "Data", "bg-profile": "single", "total": 3 << 30, "used": 2 << 30},
            {"bg-type": "Metadata", "bg-profile": "DUP", "total": 504 * MIB, "used": 99 * MIB},
            {"bg-type": "System", "bg-profile": "DUP", "total": 8 * MIB, "used": MIB}]})
        minimum = subprocess.CompletedProcess([], 0, "4294967296 bytes (4.00GiB)\n", "")
        with mock.patch.object(wd.subprocess, "run") as read:
            read.side_effect = [subprocess.CompletedProcess([], 0, df, ""), minimum]
            note = wd.allocation_diagnostics("/fixture", fs, target)
            self.assertIn(f"exceed the allocation limit by {200 * MIB:,} bytes", note)
            self.assertIn("exceeds the temporary shrink target", note)
            self.assertIn("limits overlap", note)
            for reply in (subprocess.CompletedProcess([], 1, df, ""),
                          subprocess.CompletedProcess([], 0, df, "warning"),
                          FileNotFoundError(), subprocess.TimeoutExpired("btrfs", 15)):
                with self.subTest(reply=reply):
                    read.side_effect = [reply, subprocess.TimeoutExpired("btrfs", 15)]
                    note = wd.allocation_diagnostics("/fixture", fs, target)
                    self.assertIn("occupied physical space could not be confirmed", note)
                    self.assertIn("couldn't query the minimum", note)
            read.reset_mock()
            read.side_effect = [subprocess.CompletedProcess([], 0, df, "")]
            note = wd.allocation_diagnostics("/fixture", dict(fs, size=fs["used"]), fs["used"])
            self.assertIn("Unused space inside allocated chunks", note)
            self.assertEqual(read.call_count, 1)

    def test_minimum_shrink_bound_is_required_only_for_shrink(self):
        target = 2 << 30
        fs = dict(size=3 << 30, devid="4")
        result = subprocess.CompletedProcess([], 0, f"{target} bytes (2.00GiB)\n", "")
        with mock.patch.object(wd.subprocess, "run", return_value=result) as inspect:
            wd.check_btrfs_shrink("/fixture", fs, fs["size"])
            inspect.assert_not_called()
            wd.check_btrfs_shrink("/fixture", fs, target)
            self.assertEqual(inspect.call_args.kwargs["timeout"], 15)
            with self.assertRaisesRegex(wd.Refusal, "exceeds the temporary shrink target"):
                wd.check_btrfs_shrink("/fixture", fs, target - 4096)
            for code, text, error in ((1, result.stdout, ""), (0, result.stdout, "warning"),
                                      (0, "unknown", ""), (0, "0 bytes (0.00B)", ""),
                                      (0, "4294967296 bytes (4.00GiB)", ""),
                                      (0, result.stdout * 2, "")):
                inspect.return_value = subprocess.CompletedProcess([], code, text, error)
                with self.subTest(output=text), self.assertRaises(wd.Refusal):
                    wd.check_btrfs_shrink("/fixture", fs, target)
            for error in (FileNotFoundError(), subprocess.TimeoutExpired("btrfs", 15)):
                inspect.side_effect = error
                with self.assertRaises(wd.Refusal):
                    wd.check_btrfs_shrink("/fixture", fs, target)

    def test_shrink_confirms_fresh_device_before_and_after_resize(self):
        crypt = self.CRYPT
        part = dict(node=crypt["part"], size=crypt["length"] + crypt["offset"])
        fs = dict(path=crypt["node"], size=crypt["length"], used=1 << 30, devid="3")
        target = 3 << 30
        st = dict(old=part, size=target + crypt["offset"])
        a = types.SimpleNamespace(root="/fixture")
        note = mock.Mock()
        with mock.patch.object(wd, "crypt_problem", return_value=None), \
                mock.patch.object(wd, "btrfs_devs", return_value=[fs]) as devices, \
                mock.patch.object(wd, "check_btrfs_shrink") as minimum, \
                mock.patch.object(wd, "run") as run, mock.patch.object(wd, "PROGRESS"), \
                contextlib.redirect_stdout(io.StringIO()):
            minimum.side_effect = wd.Refusal("minimum unknown")
            with self.assertRaisesRegex(wd.Refusal, "minimum unknown"):
                wd.crypt_prepare(a, st, crypt, note)
            minimum.assert_called_once_with(a.root, fs, target)
            note.assert_not_called()
            run.assert_not_called()
            minimum.side_effect = None
            devices.side_effect = [[fs], [dict(fs, devid="4", size=target)]]
            with self.assertRaisesRegex(wd.Refusal, "after the resize"):
                wd.crypt_prepare(a, st, crypt, note)
            run.assert_called_once_with(["btrfs", "filesystem", "resize", f"3:{target}", a.root])
            note.assert_called_once_with("root-shrinking", shrinkTo=target)

    def test_allocation_growth_blocks_resize_and_frozen_copy(self):
        crypt = self.CRYPT
        part = dict(node=crypt["part"], size=crypt["length"] + crypt["offset"], start=MIB, uuid="U")
        fs = dict(path=crypt["node"], size=crypt["length"], used=(2 << 30) + 1)
        hole = crypt["offset"] + (3 << 30)
        a = types.SimpleNamespace(root="/fixture", reboot_on_stale=True, progress_from=0)
        plan = dict(root=dict(uuid="U", start=MIB, end=MIB + part["size"]), newRoot=dict(size=hole))
        note = mock.Mock()
        with mock.patch.object(wd, "crypt_problem", return_value=None), \
                mock.patch.object(wd, "btrfs_devs", return_value=[fs]), \
                mock.patch.object(wd, "run") as run, mock.patch.object(wd, "Direct") as direct, \
                mock.patch.object(wd, "require_geometry"), mock.patch.object(wd, "PROGRESS"), \
                mock.patch.object(wd, "frozen") as freeze:
            with self.assertRaisesRegex(wd.Refusal, "Allocation exceeds"):
                wd.crypt_prepare(a, dict(old=part, size=hole), crypt, note)
            note.assert_not_called()
            with self.assertRaisesRegex(wd.Refusal, "Allocation exceeds"):
                wd.crypt_move(a, "/dev/vda", dict(parts=[part]), plan, crypt, note)
            freeze.assert_called_once_with(a.root, None)
            run.assert_not_called()
            direct.assert_not_called()

    def test_move_exception_thaws_only_before_gpt_write(self):
        gib = 1 << 30
        crypt = dict(self.CRYPT, length=50 * gib - self.CRYPT["offset"])
        part = {"node": crypt["part"], "uuid": "U", "start": 100 * gib, "size": 50 * gib}
        gpt = {"parts": [part]}
        plan = {"root": {"uuid": "U", "start": 100 * gib, "end": 150 * gib},
                "newRoot": {"start": 20 * gib, "size": 80 * gib}}
        a = types.SimpleNamespace(root="/", reboot_on_stale=True, progress_from=0)
        for failure in ("before write", "readback", "record"):
            with self.subTest(failure=failure), contextlib.ExitStack() as stack:
                def edit(_disk, _gpt, _ops, before_store):
                    if failure == "before write":
                        raise wd.Refusal(failure)
                    before_store()
                    self.assertIn(signal.SIGTERM, signal.pthread_sigmask(signal.SIG_BLOCK, []))
                    if failure == "readback":
                        raise wd.Refusal(failure)
                    return {"parts": [dict(part, start=20 * gib, size=130 * gib)]}

                def note(phase, **kw):
                    if phase == "moved-root":
                        raise OSError(failure)

                mask = signal.pthread_sigmask(signal.SIG_BLOCK, [])
                stack.enter_context(mock.patch.dict(os.environ, {wd.TEST_NO_RESTART: ""}))
                stack.enter_context(mock.patch.object(wd, "require_geometry"))
                stack.enter_context(mock.patch.object(wd, "crypt_problem", return_value=None))
                fs = dict(size=MIB, used=MIB, path=crypt["node"])
                stack.enter_context(mock.patch.object(wd, "btrfs_devs", return_value=[fs]))
                stack.enter_context(mock.patch.object(wd, "disk_locked", contextlib.nullcontext))
                dev = stack.enter_context(mock.patch.object(wd, "Direct")).return_value
                dev.copy.return_value = dev.sha256.return_value = "hash"
                stack.enter_context(mock.patch.object(wd, "gpt_edit", side_effect=edit))
                stack.enter_context(mock.patch.object(wd, "PROGRESS"))
                stack.enter_context(mock.patch.object(wd, "test_stop"))
                stack.enter_context(mock.patch.object(wd, "root_has_async_discard",
                                                      return_value=False))
                stack.enter_context(mock.patch.object(wd.fcntl, "ioctl"))
                stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
                err = stack.enter_context(contextlib.redirect_stderr(io.StringIO()))
                thaw = stack.enter_context(mock.patch.object(wd, "thaw"))
                restart = stack.enter_context(mock.patch.object(wd, "restart_now"))
                if failure == "record":
                    self.assertEqual(wd.crypt_move(a, "/dev/vda", gpt, plan, crypt, note), 3)
                    self.assertIn("Couldn't record the root move", err.getvalue())
                else:
                    with self.assertRaisesRegex(wd.Refusal, failure):
                        wd.crypt_move(a, "/dev/vda", gpt, plan, crypt, note)
                self.assertEqual(thaw.call_count, int(failure == "before write"))
                self.assertEqual(restart.call_count, int(failure != "before write"))
                self.assertEqual(signal.pthread_sigmask(signal.SIG_BLOCK, []), mask)

    def test_thaw_requires_readable_geometry_of_encrypted_partition(self):
        a = types.SimpleNamespace(chosen="/unused", disk="/dev/vda", root="/")
        part = {"node": self.CRYPT["part"], "uuid": "U", "start": MIB, "size": MIB}
        with mock.patch.dict(os.environ, {wd.TEST_NO_RESTART: ""}), \
                mock.patch.object(wd, "read_chosen"), \
                mock.patch.object(wd, "read_gpt", return_value={"parts": [part]}) as read_gpt, \
                mock.patch.object(wd, "root_crypt", return_value=self.CRYPT) as root_crypt, \
                mock.patch.object(wd, "kernel_parts", return_value={"6": (0, MIB)}) as kernel, \
                mock.patch.object(wd, "thaw") as thaw, \
                mock.patch.object(wd, "restart_now") as restart, \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(wd.cmd_thaw(a), 3)
            restart.assert_called_once_with()
            read_gpt.return_value = {"parts": []}
            with self.assertRaisesRegex(wd.Refusal, "isn't in the partition table"):
                wd.cmd_thaw(a)
            read_gpt.return_value = {"parts": [part]}
            root_crypt.side_effect = wd.Refusal("unreadable mapping")
            with self.assertRaisesRegex(wd.Refusal, "unreadable mapping"):
                wd.cmd_thaw(a)
            root_crypt.side_effect = None
            kernel.side_effect = OSError("unreadable kernel geometry")
            with self.assertRaisesRegex(wd.Refusal, "unreadable kernel geometry"):
                wd.cmd_thaw(a)
            thaw.assert_not_called()
            kernel.side_effect = None
            kernel.return_value = {"6": (MIB, MIB)}
            self.assertEqual(wd.cmd_thaw(a), 0)
            thaw.assert_called_once()

    def test_root_has_async_discard_parses_mount_options(self):
        btrfs_async = ("rw,relatime,seclabel,compress=zstd:1,ssd,"
                       "discard=async,space_cache=v2,subvol=/root\n")
        btrfs_nodiscard = "rw,relatime,seclabel,compress=zstd:1,ssd,space_cache=v2,subvol=/root\n"
        btrfs_sync = "rw,relatime,ssd,discard,space_cache=v2\n"
        with mock.patch.object(wd, "run", return_value=btrfs_async) as run:
            self.assertTrue(wd.root_has_async_discard("/"))
            run.assert_called_once_with(["findmnt", "-rn", "-o", "OPTIONS", "--mountpoint", "/"])
        with mock.patch.object(wd, "run", return_value=btrfs_nodiscard):
            self.assertFalse(wd.root_has_async_discard("/"))
        with mock.patch.object(wd, "run", return_value=btrfs_sync):
            self.assertFalse(wd.root_has_async_discard("/"))
        with mock.patch.object(wd, "run", return_value=btrfs_nodiscard + btrfs_async):
            self.assertTrue(wd.root_has_async_discard("/"))
        with mock.patch.object(wd, "run", return_value="\n"):
            with self.assertRaisesRegex(wd.Refusal, "mount options"):
                wd.root_has_async_discard("/")

    def test_frozen_disables_and_restores_async_discard_around_freeze(self):
        with tempfile.TemporaryDirectory() as td:
            run_dir = os.path.join(td, "run")
            marker = os.path.join(run_dir, wd.RESTORE_DISCARD_ASYNC)
            events = []

            def fake_run(argv, **kw):
                events.append(argv)
                if argv[0] == "findmnt":
                    # Async discard is active initially, gone after remount,nodiscard.
                    if ["mount", "-o", "remount,nodiscard", td] in events:
                        return "rw,relatime,ssd,space_cache=v2\n"
                    return "rw,relatime,ssd,discard=async,space_cache=v2\n"
                return ""

            def fake_ioctl(_fd, req, _arg):
                events.append(("ioctl", req))

            with mock.patch.object(wd, "run", side_effect=fake_run), \
                    mock.patch.object(wd.fcntl, "ioctl", side_effect=fake_ioctl):
                with wd.frozen(td, run_dir):
                    self.assertTrue(os.path.isfile(marker))
            self.assertFalse(os.path.exists(marker))
            self.assertEqual(events, [
                ["findmnt", "-rn", "-o", "OPTIONS", "--mountpoint", td],
                ["mount", "-o", "remount,nodiscard", td],
                ["findmnt", "-rn", "-o", "OPTIONS", "--mountpoint", td],
                ("ioctl", wd.FIFREEZE),
                ("ioctl", wd.FITHAW),
                ["mount", "-o", "remount,discard=async", td],
            ])

            # Without discard=async, frozen() skips remounting and writes no marker.
            events.clear()
            with mock.patch.object(wd, "run", side_effect=lambda argv, **kw: (
                    events.append(argv) or "rw,relatime,ssd,space_cache=v2\n")), \
                    mock.patch.object(wd.fcntl, "ioctl", side_effect=fake_ioctl):
                with wd.frozen(td, run_dir):
                    self.assertFalse(os.path.exists(marker))
            self.assertEqual(events, [
                ["findmnt", "-rn", "-o", "OPTIONS", "--mountpoint", td],
                ("ioctl", wd.FIFREEZE),
                ("ioctl", wd.FITHAW),
            ])

    def test_frozen_skips_restore_after_switch_or_when_thaw_fails(self):
        with tempfile.TemporaryDirectory() as td:
            run_dir = os.path.join(td, "run")
            marker = os.path.join(run_dir, wd.RESTORE_DISCARD_ASYNC)
            remounts = []

            def fake_run(argv, **kw):
                if argv[0] == "findmnt":
                    return "rw,ssd\n" if remounts else "rw,ssd,discard=async\n"
                remounts.append(argv)
                return ""

            # After switching(), restart_now() runs without thawing or remounting.
            with mock.patch.object(wd, "run", side_effect=fake_run), \
                    mock.patch.object(wd.fcntl, "ioctl"), \
                    mock.patch.object(wd, "thaw") as thaw, \
                    mock.patch.object(wd, "restart_now") as restart:
                with wd.frozen(td, run_dir) as switching:
                    switching()
                restart.assert_called_once_with()
                thaw.assert_not_called()
            self.assertEqual(remounts, [["mount", "-o", "remount,nodiscard", td]])
            self.assertTrue(os.path.isfile(marker))

            # If FITHAW fails unexpectedly, do not remount a still-frozen fs.
            remounts.clear()
            with mock.patch.object(wd, "run", side_effect=fake_run), \
                    mock.patch.object(wd.fcntl, "ioctl"), \
                    mock.patch.object(wd, "thaw", return_value=None):
                with wd.frozen(td, run_dir):
                    pass
            self.assertEqual(remounts, [["mount", "-o", "remount,nodiscard", td]])
            self.assertTrue(os.path.isfile(marker))

    def test_frozen_failure_paths_and_restores_on_freeze_error(self):
        with tempfile.TemporaryDirectory() as td:
            run_dir = os.path.join(td, "run")
            marker = os.path.join(run_dir, wd.RESTORE_DISCARD_ASYNC)

            # Remount nodiscard fails -> refuse before FIFREEZE, clear marker.
            def fail_nodiscard(argv, **kw):
                if argv[0] == "findmnt":
                    return "rw,discard=async\n"
                raise wd.Refusal("mount failed")

            with mock.patch.object(wd, "run", side_effect=fail_nodiscard), \
                    mock.patch.object(wd.fcntl, "ioctl") as ioctl:
                with self.assertRaisesRegex(wd.Refusal, "disable async discard"):
                    with wd.frozen(td, run_dir):
                        pass
                ioctl.assert_not_called()
            self.assertFalse(os.path.exists(marker))

            # discard=async still active after remount -> refuse before FIFREEZE.
            with mock.patch.object(wd, "run", return_value="rw,discard=async\n"), \
                    mock.patch.object(wd.fcntl, "ioctl") as ioctl:
                with self.assertRaisesRegex(wd.Refusal, "still active"):
                    with wd.frozen(td, run_dir):
                        pass
                ioctl.assert_not_called()
            self.assertFalse(os.path.exists(marker))

            # FIFREEZE fails after remount,nodiscard -> restore discard=async and clear marker.
            calls = []

            def ok_remount(argv, **kw):
                calls.append(argv)
                if argv[0] == "findmnt":
                    if ["mount", "-o", "remount,nodiscard", td] in calls:
                        return "rw,ssd\n"
                    return "rw,ssd,discard=async\n"
                return ""

            with mock.patch.object(wd, "run", side_effect=ok_remount), \
                    mock.patch.object(wd.fcntl, "ioctl", side_effect=OSError(errno.EBUSY, "busy")):
                with self.assertRaisesRegex(wd.Refusal, "Couldn't freeze"):
                    with wd.frozen(td, run_dir):
                        pass
            self.assertFalse(os.path.exists(marker))
            self.assertEqual(calls[-1], ["mount", "-o", "remount,discard=async", td])

    def test_cmd_thaw_restores_async_discard_marker(self):
        with tempfile.TemporaryDirectory() as td:
            run_dir = os.path.join(td, "run")
            marker = os.path.join(run_dir, wd.RESTORE_DISCARD_ASYNC)
            part = {"node": self.CRYPT["part"], "uuid": "U", "start": MIB, "size": MIB}
            a = types.SimpleNamespace(chosen="/unused", disk="/dev/vda", root=td, run_dir=run_dir)
            for thaw_result, expect_restore in ((True, True), (False, True), (None, False)):
                with self.subTest(thaw_result=thaw_result):
                    wd._write_discard_marker(run_dir)
                    with mock.patch.dict(os.environ, {wd.TEST_NO_RESTART: ""}), \
                            mock.patch.object(wd, "read_chosen"), \
                            mock.patch.object(wd, "read_gpt", return_value={"parts": [part]}), \
                            mock.patch.object(wd, "root_crypt", return_value=self.CRYPT), \
                            mock.patch.object(wd, "kernel_parts", return_value={"6": (MIB, MIB)}), \
                            mock.patch.object(wd, "thaw", return_value=thaw_result), \
                            mock.patch.object(wd, "run") as run, \
                            contextlib.redirect_stdout(io.StringIO()):
                        self.assertEqual(wd.cmd_thaw(a), 0)
                    if expect_restore:
                        run.assert_called_once_with(["mount", "-o", "remount,discard=async", td])
                        self.assertFalse(os.path.exists(marker))
                    else:
                        run.assert_not_called()
                        self.assertTrue(os.path.isfile(marker))

        with mock.patch.object(wd.fcntl, "ioctl", return_value=0):
            self.assertIs(wd.thaw(0), True)
        with mock.patch.object(wd.fcntl, "ioctl", side_effect=OSError(errno.EINVAL, "not frozen")):
            self.assertIs(wd.thaw(0), False)
        with mock.patch.object(wd.fcntl, "ioctl", side_effect=OSError(errno.EPERM, "denied")):
            self.assertIsNone(wd.thaw(0))

    def test_crypt_table(self):
        line = "0 419397632 crypt aes-xts-plain64 :64:logon:cryptsetup:x-d0 0 259:6 32768 " \
            "1 allow_discards\n"
        self.assertEqual(wd.parse_crypt_table(line), (32768 * 512, 419397632 * 512))
        for bad in ("",
                    "0 100 linear 259:6 0\n",
                    "0 100 crypt aes-xts-plain64 0 0 259:6\n",                 # too short
                    "8 100 crypt aes-xts-plain64 0 0 259:6 32768\n",           # not from 0
                    "0 100 crypt aes-xts-plain64 0 8 259:6 32768\n",           # iv offset
                    "0 100 crypt aes-xts-plain64 0 x 259:6 32768\n",
                    line + "419397632 8 crypt aes-xts-plain64 0 0 259:6 9\n"):  # two segments
            with self.subTest(table=bad), self.assertRaises(wd.Refusal):
                wd.parse_crypt_table(bad)

    def test_what_is_copied(self):
        c, part = self.CRYPT, 16 * MIB + 100 * 1024 * MIB
        # The LUKS header and the file system, never more than the partition.
        self.assertEqual(wd.crypt_need(c, 40 * 1024 * MIB, part), 16 * MIB + 40 * 1024 * MIB)
        self.assertEqual(wd.crypt_need(c, 40 * 1024 * MIB + 1, part),
                         16 * MIB + 40 * 1024 * MIB + 4096)
        self.assertEqual(wd.crypt_need(c, 100 * 1024 * MIB, part), part)
        # The file system a hole can take is what crypt_need then fits into
        # it, also when the hole isn't a whole number of MiB.
        for hole in (50 * 1024 * MIB, 50 * 1024 * MIB + 4096, 16 * MIB + 5, 3 * MIB):
            room = wd.crypt_fs_room(c, hole)
            self.assertEqual(room % MIB, 0)
            if room:
                self.assertLessEqual(wd.crypt_need(c, room, part), hole)
            else:
                self.assertLess(hole, 17 * MIB)

    def with_tools(self, kind, show):
        saved = {k: getattr(wd, k) for k in ("run", "crypt_mapping")}
        wd.run = lambda argv, input=None, check=True: {
            "findmnt": "btrfs\n", "btrfs": show, "lsblk": kind}[argv[0]]
        wd.crypt_mapping = lambda node: dict(self.CRYPT, node=node)
        self.addCleanup(lambda: [setattr(wd, k, v) for k, v in saved.items()])

    def test_encrypted_root_counts_as_its_partition_only_when_asked(self):
        self.with_tools("crypt\n", "\tdevid 1 size 10 used 5 path /dev/null\n")
        crypt = wd.root_crypt("/")
        self.assertEqual(crypt["node"], "/dev/null")
        # Without it (the claim that adds a plain partition) it still refuses.
        with self.assertRaisesRegex(wd.Refusal, "unencrypted"):
            wd.root_devices("/")
        wd.run = lambda argv, input=None, check=True: {
            "findmnt": "btrfs\n", "btrfs": "\tdevid 1 size 10 used 5 path /dev/null\n",
            "lsblk": "part\n" if argv[-1] == "/dev/zero" else "crypt\n"}[argv[0]]
        self.assertEqual(wd.root_devices("/", None, dict(crypt, part="/dev/zero")), ["/dev/zero"])

    def test_plain_or_two_device_root_is_not_encrypted(self):
        self.with_tools("part\n", "\tdevid 1 size 10 used 5 path /dev/null\n")
        self.assertIsNone(wd.root_crypt("/"))
        self.with_tools("crypt\n", "\tdevid 1 size 10 used 5 path /dev/null\n"
                                   "\tdevid 2 size 10 used 5 path /dev/zero\n")
        self.assertIsNone(wd.root_crypt("/"))

    def test_plan_names_the_encrypted_copy(self):
        plan = {"moves": {}, "root": {"uuid": "U", "start": 900, "end": 1000},
                "newRoot": {"start": 100, "size": 800}}
        saved = wd.MOVED
        wd.MOVED = ()
        try:
            self.assertIn("copied as it is to byte 100", wd.plan_lines(plan, self.CRYPT)[-1])
            self.assertNotIn("copied as it is", wd.plan_lines(plan)[-1])
        finally:
            wd.MOVED = saved


class J715PreflightScript(unittest.TestCase):
    SCRIPT = os.path.join(HERE, "..", "tools", "whole-disk", "j715-1tr-preflight.sh")

    def test_bash_syntax_and_recovery_tool_constraints(self):
        subprocess.run(["bash", "-n", self.SCRIPT], check=True)
        with open(self.SCRIPT) as f:
            lines = [line for line in f if not line.lstrip().startswith("#")]
        code = "\n".join(lines)
        for forbidden in ("declare -A", "mapfile", "readarray", "${", "shasum", "dirname"):
            if forbidden == "${":
                self.assertIsNone(re.search(r"\$\{[A-Za-z_][A-Za-z0-9_]*[,^]{2}", code))
            else:
                self.assertNotIn(forbidden, code)
        for cmd in ("cat", "grep", "cmp", "mkdir", "tr"):
            self.assertIsNone(re.search(rf"(?<![A-Za-z0-9_.-]){cmd}\s+", code),
                              f"forbidden non-Recovery command {cmd!r}")

    def run_preflight(self, *, paired=True, has_owner=True, recovery_type="PersonalRecovery",
                      fmm_token=False, al_status="activation_lock_disabled",
                      have_system_profiler=True, system_profiler_nonexec_file=False,
                      have_awk=True, have_bless=False, include_raw_plists=False,
                      have_log=True, install_log_text="install line 1\ninstall line 2\n",
                      account_owner_uid="99999999-1111-4222-8333-444444444444",
                      account_phase="finalized", account_group_override=None,
                      user_uid="99999999-1111-4222-8333-444444444444",
                      include_account_target=True, include_target_data_uuid=True,
                      data_uuid_override=None, data_info_group_override=None,
                      data_info_container_override=None, apfs_list_extra_data=False,
                      sys_info_fail=False, data_role="Data", extra_users=None,
                      malformed_nvram=False):
        with tempfile.TemporaryDirectory() as d:
            bindir = os.path.join(d, "bin")
            os.makedirs(bindir)
            base_tools = ["sed", "tee", "date"]
            if have_awk:
                base_tools.append("awk")
            for tool in base_tools:
                real = shutil.which(tool)
                self.assertIsNotNone(real)
                os.symlink(real, os.path.join(bindir, tool))
            # Provide stub macOS Recovery tools using Python in the stub files.
            vol = os.path.join(d, "Volumes", "Aurora")
            os.makedirs(os.path.join(vol, "Aurora", "Recovery", "InstallData"))
            group_uuid = "0E3F2FC4-18DE-42ED-955F-2CF407EB27E2"
            data_uuid = data_uuid_override or "11112222-3333-4444-8555-666677778888"
            foreign_data_uuid = "AAAAAAAA-1111-4222-8333-BBBBBBBBBBBB"
            foreign_group_uuid = "CCCCCCCC-1111-4222-8333-DDDDDDDDDDDD"
            sys_uuid = "A4514508-89A3-43F3-8DF8-0F6950D2FA3E"
            esp_uuid = "9390BCEF-E228-4EA9-A63B-33C745DC0442"
            with open(os.path.join(vol, "Aurora", "Recovery", "InstallData", "install-config.json"),
                      "w") as f:
                json.dump({"groupUUID": group_uuid, "systemUUID": sys_uuid, "espUUID": esp_uuid}, f)
            if include_account_target:
                target_obj = {"groupUUID": account_group_override or group_uuid}
                if include_target_data_uuid:
                    target_obj["dataUUID"] = data_uuid
                acct_obj = {
                    "schema": 1,
                    "username": "aurora-owner",
                    "target": target_obj,
                }
                if account_phase is not None:
                    acct_obj["phase"] = account_phase
                if account_owner_uid is not None:
                    acct_obj["generatedUID"] = account_owner_uid
                with open(os.path.join(vol, "Aurora", "Recovery", "account-target.json"), "w") as f:
                    json.dump(acct_obj, f)

            info_sys_plist = os.path.join(d, "info_sys.plist")
            with open(info_sys_plist, "wb") as f:
                plistlib.dump({"APFSContainerReference": "disk4", "APFSVolumeGroupID": group_uuid}, f)

            info_data_plist = os.path.join(d, "info_data.plist")
            with open(info_data_plist, "wb") as f:
                plistlib.dump({
                    "APFSContainerReference": data_info_container_override or "disk4",
                    "APFSVolumeGroupID": data_info_group_override or group_uuid,
                }, f)

            info_foreign_plist = os.path.join(d, "info_foreign.plist")
            with open(info_foreign_plist, "wb") as f:
                plistlib.dump({
                    "APFSContainerReference": "disk4",
                    "APFSVolumeGroupID": foreign_group_uuid,
                }, f)

            # Real macOS `diskutil apfs list -plist` omits APFSVolumeGroupID on volume rows.
            apfs_vols = [
                {"APFSVolumeUUID": sys_uuid, "Roles": ["System"], "Name": "Aurora"},
                {"APFSVolumeUUID": data_uuid, "Roles": [data_role], "Name": "Aurora - Data"},
            ]
            if apfs_list_extra_data:
                apfs_vols.append(
                    {"APFSVolumeUUID": foreign_data_uuid, "Roles": ["Data"], "Name": "Other - Data"}
                )
            apfs_list_plist = os.path.join(d, "apfs_list.plist")
            with open(apfs_list_plist, "wb") as f:
                plistlib.dump({"Containers": [{"ContainerReference": "disk4", "Volumes": apfs_vols}]}, f)

            users = []
            users.append({
                "APFSCryptoUserUUID": user_uid,
                "APFSCryptoUserType": "LocalOpenDirectory",
                "VolumeOwner": has_owner,
            })
            if recovery_type is not None:
                users.append({
                    "APFSCryptoUserUUID": "EBC6C064-0000-11AA-AA11-00306543ECAC",
                    "APFSCryptoUserType": recovery_type,
                    "VolumeOwner": False,
                })
            if extra_users:
                users.extend(extra_users)
            users_plist = os.path.join(d, "users.plist")
            with open(users_plist, "wb") as f:
                plistlib.dump({"Users": users}, f)

            nvram_plist = os.path.join(d, "nvram.plist")
            if malformed_nvram:
                with open(nvram_plist, "wb") as f:
                    f.write(b"<not-a-valid-plist>garbage")
            else:
                nvram_data = {"boot-args": ""}
                if fmm_token:
                    nvram_data["fmm-mobileme-token-FMM"] = b"\x01"
                with open(nvram_plist, "wb") as f:
                    plistlib.dump(nvram_data, f)

            hw_plist = os.path.join(d, "hw.plist")
            hw_items = [{}] if al_status is None else [{"activation_lock_status": al_status}]
            with open(hw_plist, "wb") as f:
                plistlib.dump([{"_items": hw_items}], f)

            ilog = os.path.join(d, "install.log")
            with open(ilog, "w") as f:
                f.write(install_log_text)

            bputil_out = (
                f"Operating on Volume Group UUID {group_uuid}\n"
                f"Current OS environment: {'one true recoveryOS' if paired else 'macOS'}\n"
                f"Volume Group UUID (VUID): {group_uuid}\n"
                f"OS Pairing Status: {'Paired' if paired else 'Unpaired'}\n"
                "Kernel CTRR Status: Disabled\n"
            )

            def write_stub(name, body):
                path = os.path.join(bindir, name)
                with open(path, "w") as f:
                    f.write(body)
                os.chmod(path, 0o755)

            info_efi_plist = os.path.join(d, "info_efi.plist")
            with open(info_efi_plist, "wb") as f:
                plistlib.dump({
                    "DeviceIdentifier": "disk0s4",
                    "DiskUUID": esp_uuid,
                    "Content": "EFI",
                }, f)

            phys_list_plist = os.path.join(d, "phys_list.plist")
            with open(phys_list_plist, "wb") as f:
                plistlib.dump({
                    "AllDisksAndPartitions": [{
                        "DeviceIdentifier": "disk0",
                        "Content": "GUID_partition_scheme",
                        "Partitions": [{"DeviceIdentifier": "disk0s4"}],
                    }]
                }, f)

            vg_list_plist = os.path.join(d, "vg_list.plist")
            with open(vg_list_plist, "wb") as f:
                plistlib.dump({
                    "Containers": [{
                        "ContainerReference": "disk4",
                        "VolumeGroups": [{"APFSVolumeGroupUUID": group_uuid}],
                    }]
                }, f)

            write_stub("bputil", f"#!/bin/bash\ncat <<'EOF'\n{bputil_out}EOF\n")
            write_stub("diskutil", f"""#!{sys.executable}
import sys
args = sys.argv[1:]
if args[:2] == ["info", "-plist"] and len(args) >= 3:
    target = args[2]
    if target == {vol!r}:
        if {bool(sys_info_fail)!r}:
            sys.exit(1)
        src = {info_sys_plist!r}
    elif target.upper() == {data_uuid!r}.upper():
        src = {info_data_plist!r}
    elif target.upper() == {foreign_data_uuid!r}.upper():
        src = {info_foreign_plist!r}
    elif {bool(include_raw_plists)!r} and target.upper() in ({esp_uuid!r}.upper(), "DISK0S4"):
        src = {info_efi_plist!r}
    else:
        sys.exit(1)
    with open(src, "rb") as f:
        sys.stdout.buffer.write(f.read())
elif args[:3] == ["apfs", "list", "-plist"]:
    with open({apfs_list_plist!r}, "rb") as f:
        sys.stdout.buffer.write(f.read())
elif args[:3] == ["apfs", "listVolumeGroups", "-plist"] and {bool(include_raw_plists)!r}:
    with open({vg_list_plist!r}, "rb") as f:
        sys.stdout.buffer.write(f.read())
elif args == ["list", "-plist", "internal", "physical"] and {bool(include_raw_plists)!r}:
    with open({phys_list_plist!r}, "rb") as f:
        sys.stdout.buffer.write(f.read())
elif args[:3] == ["apfs", "listUsers", "-plist"]:
    if args[3].upper() != {data_uuid!r}.upper():
        sys.exit(1)
    with open({users_plist!r}, "rb") as f:
        sys.stdout.buffer.write(f.read())
else:
    sys.exit(1)
""")
            write_stub("nvram", f"""#!{sys.executable}
import sys
with open({nvram_plist!r}, "rb") as f:
    sys.stdout.buffer.write(f.read())
""")
            if have_system_profiler:
                write_stub("system_profiler", f"""#!{sys.executable}
import sys
with open({hw_plist!r}, "rb") as f:
    sys.stdout.buffer.write(f.read())
""")
            if have_bless:
                write_stub("bless", f"""#!{sys.executable}
import plistlib, sys
sys.stdout.buffer.write(plistlib.dumps({{"Boot Volume": {vol!r}}}))
""")
            write_stub("md5", f"""#!{sys.executable}
import hashlib, sys
path = sys.argv[-1]
with open(path, "rb") as f:
    print(hashlib.md5(f.read()).hexdigest())
""")
            write_stub("plutil", f"""#!{sys.executable}
import json, plistlib, sys
args = sys.argv[1:]
if args and args[0] == "-lint":
    src = args[-1]
    with open(src, "rb") as f:
        raw = f.read()
    try:
        plistlib.loads(raw)
        sys.exit(0)
    except Exception:
        sys.exit(1)
if args and args[0] == "-convert" and len(args) >= 4 and args[1] == "xml1" and args[2] == "-o":
    dst, src = args[3], args[4]
    with open(src, "rb") as f:
        obj = plistlib.loads(f.read())
    with open(dst, "wb") as f:
        f.write(plistlib.dumps(obj, fmt=plistlib.FMT_XML))
    sys.exit(0)
if not args or args[0] != "-extract":
    sys.exit(1)
keypath = args[1]
src = args[-1]
with open(src, "rb") as f:
    raw = f.read()
try:
    obj = plistlib.loads(raw)
except Exception:
    obj = json.loads(raw.decode())
cur = obj
for part in keypath.split("."):
    if isinstance(cur, list):
        cur = cur[int(part)]
    elif isinstance(cur, dict):
        cur = cur[part]
    else:
        sys.exit(1)
if isinstance(cur, list):
    print(len(cur))
elif isinstance(cur, bool):
    print("true" if cur else "false")
else:
    print(cur)
""")
            if have_log:
                write_stub("log", "#!/bin/bash\necho '2026-12-23 KeyRecoveryAssistant: sample line'\necho '2026-12-23 storagekitd: sample line'\n")

            out_log = os.path.join(d, "preflight.log")
            run_env = {"PATH": bindir, "TMPDIR": d, "HOME": d}
            if system_profiler_nonexec_file:
                nonexec_sp = os.path.join(d, "nonexec_system_profiler")
                with open(nonexec_sp, "w") as f:
                    f.write("#!/bin/sh\n")
                os.chmod(nonexec_sp, 0o644)
                run_env["AURORA_TEST_SYSTEM_PROFILER_PATH"] = nonexec_sp
            result = subprocess.run(
                ["/bin/bash", self.SCRIPT, "--volume", vol, "--log", out_log,
                 "--install-log", ilog],
                env=run_env,
                capture_output=True, text=True)
            with open(out_log) as f:
                log_text = f.read()
            return result.returncode, result.stdout + result.stderr, log_text

    def test_preflight_mock_fixtures(self):
        rc, out, log_text = self.run_preflight()
        self.assertEqual(rc, 0, out)
        self.assertIn("RESULT: READY", out)
        self.assertIn("Paired 1TR (bputil -d -v):             PASS", log_text)
        self.assertIn("Local APFS VolumeOwner:                PASS", log_text)
        self.assertIn("FileVault PRK / iCloudRecovery:        PASS", log_text)
        self.assertIn("Find My / Activation Lock off:         PASS", log_text)
        self.assertIn("KeyRecoveryAssistant: sample line", log_text)
        self.assertIn("install line 1", log_text)

        rc, out, _ = self.run_preflight(recovery_type="iCloudRecovery")
        self.assertEqual(rc, 0, out)

        # Missing PRK ONLY (#423) exits with dedicated code 10 (not 1).
        rc, out, _ = self.run_preflight(recovery_type=None)
        self.assertEqual(rc, 10)
        self.assertIn("Local APFS VolumeOwner:                PASS", out)
        self.assertIn("FileVault PRK / iCloudRecovery:        FAIL", out)

        # Mandatory failure combined with missing PRK MUST still exit 1 (not 10).
        rc, out, _ = self.run_preflight(recovery_type=None, fmm_token=True)
        self.assertEqual(rc, 1)
        self.assertIn("Find My / Activation Lock off:         FAIL", out)

        rc, out, _ = self.run_preflight(paired=False)
        self.assertEqual(rc, 1)
        self.assertIn("Paired 1TR (bputil -d -v):             FAIL", out)

        rc, out, _ = self.run_preflight(has_owner=False)
        self.assertEqual(rc, 1)
        self.assertIn("Local APFS VolumeOwner:                FAIL", out)

        for kw in ({"fmm_token": True}, {"al_status": "activation_lock_enabled"}, {"al_status": None}):
            rc, out, _ = self.run_preflight(**kw)
            self.assertEqual(rc, 1)
            self.assertIn("Find My / Activation Lock off:         FAIL", out)

        rc, out, _ = self.run_preflight(have_log=False)
        self.assertEqual(rc, 0, out)
        self.assertIn("'log' tool unavailable", out)

        # Wrong LocalOpenDirectory VolumeOwner (doesn't match account-target.json generatedUID) MUST fail.
        rc, out, _ = self.run_preflight(
            account_owner_uid="99999999-1111-4222-8333-444444444444",
            user_uid="AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE")
        self.assertEqual(rc, 1)
        self.assertIn("Local APFS VolumeOwner:                FAIL", out)
        self.assertIn("NOT a LocalOpenDirectory VolumeOwner", out)

        # Non-finalized or missing/empty recovery account phase MUST fail (F09).
        for bad_phase in ("awaiting-ownership", "", None):
            rc, out, _ = self.run_preflight(account_phase=bad_phase)
            self.assertEqual(rc, 1)
            self.assertIn("Local APFS VolumeOwner:                FAIL", out)
            self.assertIn("must be 'finalized'", out)

        # Missing account-target.json when SYS volume is set MUST fail (F09: no unbound fallback).
        rc, out, _ = self.run_preflight(include_account_target=False)
        self.assertEqual(rc, 1)
        self.assertIn("Local APFS VolumeOwner:                FAIL", out)
        self.assertIn("missing recovery account record", out)

        # Mismatched groupUUID between system volume and account-target.json MUST fail.
        rc, out, _ = self.run_preflight(
            account_group_override="11111111-2222-4333-8444-555555555555")
        self.assertEqual(rc, 1)
        self.assertIn("Local APFS VolumeOwner:                FAIL", out)
        self.assertIn("groupUUID", out)

        # F10: APFS list fallback resolves per-Data candidate via `diskutil info -plist`
        # even when `apfs list -plist` omits APFSVolumeGroupID and another group's Data volume exists.
        rc, out, _ = self.run_preflight(
            include_target_data_uuid=False, apfs_list_extra_data=True)
        self.assertEqual(rc, 0, out)
        self.assertIn("RESULT: READY", out)

        # F10: Configured target.dataUUID belonging to wrong group or container MUST fail binding.
        rc, out, _ = self.run_preflight(
            data_info_group_override="EEEEEEEE-1111-4222-8333-FFFFFFFFFFFF")
        self.assertEqual(rc, 1)
        self.assertIn("failed container/group binding", out)
        rc, out, _ = self.run_preflight(data_info_container_override="disk9")
        self.assertEqual(rc, 1)
        self.assertIn("failed container/group binding", out)

        # R3-16: System diskutil info failure MUST NOT pass via metadata-only group; non-Data role fails.
        rc, out, _ = self.run_preflight(sys_info_fail=True)
        self.assertEqual(rc, 1)
        self.assertIn("could not read live APFSContainerReference", out)
        rc, out, _ = self.run_preflight(data_role="Preboot")
        self.assertEqual(rc, 1)
        self.assertIn("failed container/group binding", out)

        # R3-17: Malformed/duplicate APFS user inventory MUST exit 1 (never 0 or 10).
        rc, out, _ = self.run_preflight(
            recovery_type=None,
            extra_users=[{"APFSCryptoUserUUID": "77777777-1111-4222-8333-444444444444", "VolumeOwner": False}])
        self.assertEqual(rc, 1)
        self.assertIn("incomplete, malformed, or contains duplicate", out)
        rc, out, _ = self.run_preflight(
            recovery_type=None,
            extra_users=[{
                "APFSCryptoUserUUID": "99999999-1111-4222-8333-444444444444",
                "APFSCryptoUserType": "PersonalRecovery",
                "VolumeOwner": False,
            }])
        self.assertEqual(rc, 1)
        self.assertIn("incomplete, malformed, or contains duplicate", out)

        # R3-18: Malformed NVRAM output MUST fail closed (never fmm_ok=1).
        rc, out, _ = self.run_preflight(malformed_nvram=True)
        self.assertEqual(rc, 1)
        self.assertIn("Find My / Activation Lock off:         FAIL", out)

        # P0-01 + P3-03: Genuine absence of /usr/sbin/system_profiler in 1TR with clean NVRAM
        # reports WARN + exit 10 (whether PRK is present or missing), NEVER blames awk,
        # and still hard-fails (exit 1) if NVRAM is dirty or system_profiler exists non-executable!
        rc, out, log_text = self.run_preflight(have_system_profiler=False)
        self.assertEqual(rc, 10, out)
        self.assertIn("Find My / Activation Lock off:         WARN (NVRAM clean; system_profiler absent in 1TR)", log_text)
        self.assertNotIn("system_profiler or awk", out)

        rc, out, log_text = self.run_preflight(have_system_profiler=False, recovery_type=None)
        self.assertEqual(rc, 10, out)
        self.assertIn("FileVault PRK / iCloudRecovery:        FAIL", log_text)
        self.assertIn("Find My / Activation Lock off:         WARN (NVRAM clean; system_profiler absent in 1TR)", log_text)

        rc, out, _ = self.run_preflight(have_system_profiler=False, fmm_token=True)
        self.assertEqual(rc, 1, out)
        self.assertIn("Find My / Activation Lock off:         FAIL", out)

        rc, out, _ = self.run_preflight(have_system_profiler=False, system_profiler_nonexec_file=True)
        self.assertEqual(rc, 1, out)
        self.assertIn("exists but is not executable", out)
        self.assertIn("Find My / Activation Lock off:         FAIL", out)

        # P2-04: Raw diskutil/APFS/EFI/bless plist fixtures captured inside --- begin / --- end blocks.
        rc, out, log_text = self.run_preflight(include_raw_plists=True, have_bless=True)
        self.assertEqual(rc, 0, out)
        self.assertIn("--- begin diskutil list -plist internal physical ---", log_text)
        self.assertIn("--- begin diskutil apfs listVolumeGroups -plist ---", log_text)
        self.assertIn("--- begin diskutil info -plist EFI (", log_text)
        self.assertIn("--- begin diskutil info -plist stub (", log_text)
        self.assertIn("--- begin bless --getBoot --plist ---", log_text)
        self.assertIn("<string>EFI</string>", log_text)
        self.assertIn("Boot Volume", log_text)

        # Round 2 P2-01: When system_profiler is absent and diagnostic commands fail,
        # stale canonical NVRAM XML must NEVER leak into diagnostic capture blocks!
        rc, out, log_text = self.run_preflight(have_system_profiler=False, include_raw_plists=False)
        self.assertEqual(rc, 10, out)
        diag_part = log_text.split("== 4. #423 Diagnostic capture")[1]
        self.assertNotIn("boot-args", diag_part)

    def test_preflight_preserves_lowercase_bsd_data_device(self):
        with tempfile.TemporaryDirectory() as d:
            bindir = os.path.join(d, "bin")
            os.makedirs(bindir)
            for tool in ("sed", "tee", "date", "awk"):
                os.symlink(shutil.which(tool), os.path.join(bindir, tool))
            seen_arg = os.path.join(d, "seen-data-arg.txt")
            diskutil_path = os.path.join(bindir, "diskutil")
            with open(diskutil_path, "w") as f:
                f.write(f"""#!{sys.executable}
import sys
args = sys.argv[1:]
if args[:3] == ["apfs", "listUsers", "-plist"]:
    with open({seen_arg!r}, "w") as out:
        out.write(args[3])
sys.exit(1)
""")
            os.chmod(diskutil_path, 0o755)
            plutil_path = os.path.join(bindir, "plutil")
            with open(plutil_path, "w") as f:
                f.write("#!/bin/sh\nexit 1\n")
            os.chmod(plutil_path, 0o755)
            out_log = os.path.join(d, "preflight.log")
            subprocess.run(
                ["/bin/bash", self.SCRIPT, "--data", "disk4s5", "--log", out_log],
                env={"PATH": bindir, "TMPDIR": d, "HOME": d},
                capture_output=True, text=True)
            with open(seen_arg) as f:
                self.assertEqual(f.read(), "disk4s5")


class J715UsbGoLauncher(unittest.TestCase):
    SCRIPT = os.path.join(HERE, "..", "tools", "whole-disk", "j715-1tr-usb-go.sh")
    PREFLIGHT = os.path.join(HERE, "..", "tools", "whole-disk", "j715-1tr-preflight.sh")

    def test_posix_sh_syntax_and_no_bashisms(self):
        subprocess.run(["sh", "-n", self.SCRIPT], check=True)
        subprocess.run(["bash", "--posix", "-n", self.SCRIPT], check=True)
        with open(self.SCRIPT) as f:
            code = "\n".join(line for line in f if not line.lstrip().startswith("#"))
        self.assertNotIn("PIPESTATUS", code)
        self.assertNotIn("1-BUILD-ON-MACOS.command", code)
        self.assertIsNone(re.search(r"(?<![A-Za-z0-9_])local\s+", code))

    def setup_mock_env(self, d, *, dry_run_mode="pass", gui_clobber_aura=False,
                       gui_delete_aura=False, include_app=True, preflight_rc=0,
                       preflight_hard_fail=None, preflight_truncate=False,
                       preflight_prk_missing=None, preflight_al_absent=False,
                       preflight_noisy_os_log=False):
        usb = os.path.join(d, "Volumes", "AURORA1TR")
        vols = os.path.join(d, "Volumes")
        os.makedirs(os.path.join(usb, "logs"))
        shutil.copy2(self.SCRIPT, os.path.join(usb, "go"))
        if preflight_prk_missing is None:
            prk_missing = (preflight_rc != 0 and preflight_hard_fail is None and not preflight_al_absent)
        else:
            prk_missing = bool(preflight_prk_missing)
        # Stub preflight so go tests focus on launcher orchestration.
        pf_lines = []
        if preflight_noisy_os_log:
            pf_lines.extend([
                "--- begin log show (last 2h: KeyRecoveryAssistant, storagekitd, diskarbitrationd) ---",
                "2026-12-24 19:56:48 CACHE_DELETE_ERROR: Bad volume /Volumes/AURORA1TR",
                "2026-12-24 19:56:49 RawCamera ERROR: synthetic embedded noise",
                "  Find My / Activation Lock off:         FAIL",
                "  Diagnostic log saved at (partial — synthetic noise inside log block)",
                "--- end log show (rc=0) ---",
            ])
        pf_lines.extend([
            f"  Paired 1TR (bputil -d -v):             {'FAIL' if preflight_hard_fail == '1tr' else 'PASS'}",
            f"  Local APFS VolumeOwner:                {'FAIL' if preflight_hard_fail == 'owner' else 'PASS'}",
            f"  FileVault PRK / iCloudRecovery:        {'FAIL' if prk_missing else 'PASS'}",
        ])
        if not preflight_truncate:
            if preflight_hard_fail == "fmm":
                fmm_line = "  Find My / Activation Lock off:         FAIL"
            elif preflight_al_absent:
                fmm_line = "  Find My / Activation Lock off:         WARN (NVRAM clean; system_profiler absent in 1TR)"
            else:
                fmm_line = "  Find My / Activation Lock off:         PASS"
            pf_lines.append(fmm_line)
            pf_lines.append(
                "  RESULT: READY (mock)" if preflight_rc == 0 else "  RESULT: BLOCKED (mock)"
            )
            pf_lines.append("== PREFLIGHT LOG COMPLETE")
        pf = os.path.join(usb, "j715-1tr-preflight.sh")
        pf_body = "\n".join(pf_lines)
        with open(pf, "w") as f:
            f.write(f"""#!/bin/bash
log=""
while [ $# -gt 0 ]; do
  case "$1" in --log) log="$2"; shift ;; esac
  shift
done
cat_out=$(cat <<'PFEOF'
{pf_body}
PFEOF
)
printf '%s\\n' "$cat_out"
[ -n "$log" ] && printf '%s\\n' "$cat_out" > "$log"
exit {preflight_rc}
""")
        os.chmod(pf, 0o755)

        # Full macOS volume (MUST be skipped).
        macos = os.path.join(vols, "Macintosh HD")
        os.makedirs(os.path.join(macos, "System", "Library", "CoreServices", "Finder.app"))
        os.makedirs(os.path.join(macos, "usr", "bin"))
        with open(os.path.join(macos, "System", "Library", "CoreServices",
                               "SystemVersion.plist"), "w") as f:
            f.write("<plist/>")
        with open(os.path.join(macos, "usr", "bin", "sw_vers"), "w") as f:
            f.write("#!/bin/sh\n")

        # Finalized Aurora stub volume (HAS SystemVersion.plist AND install-config.json!).
        stub = os.path.join(vols, "Aurora Fedora Remix")
        os.makedirs(os.path.join(stub, "System", "Library", "CoreServices"))
        with open(os.path.join(stub, "System", "Library", "CoreServices",
                               "SystemVersion.plist"), "w") as f:
            f.write("<plist/>")
        os.makedirs(os.path.join(stub, "Aurora", "Recovery", "InstallData"))
        with open(os.path.join(stub, "Aurora", "Recovery", "InstallData",
                               "install-config.json"), "w") as f:
            f.write("{}")
        orig_aura = os.path.join(stub, "aura")
        with open(orig_aura, "w") as f:
            f.write("#!/bin/sh\nexec '/Volumes/Aurora Fedora Remix/Aurora Installer.app/Contents/MacOS/OmarchyRecovery' \"$@\"\n")
        os.chmod(orig_aura, 0o755)

        calls_log = os.path.join(d, "calls.log")
        argv_log = os.path.join(d, "argv_tokens.log")
        if include_app:
            bin_path = os.path.join(usb, "Aurora Installer.app", "Contents", "MacOS",
                                    "OmarchyRecovery")
            os.makedirs(os.path.dirname(bin_path))
            with open(bin_path, "w") as f:
                f.write(f"""#!/bin/sh
echo "ARGV:$*" >> {calls_log!r}
_tok_out=""
for _a in "$@"; do
  _tok_out="${{_tok_out}}[<${{_a}}>]"
done
echo "$_tok_out" >> {argv_log!r}
if [ "$#" -eq 0 ]; then
  if [ "{1 if gui_delete_aura else 0}" = "1" ]; then
    rm -f {orig_aura!r}
  elif [ "{1 if gui_clobber_aura else 0}" = "1" ]; then
    echo "#!/bin/sh" > {orig_aura!r}
    echo "exec '{stub}/Aurora-WholeDisk-Eval.app/Contents/MacOS/OmarchyRecovery'" >> {orig_aura!r}
  fi
  echo "MOCK GUI LAUNCHED"
  exit 0
fi
_has_prk=0
_has_al=0
_is_dry=0
for _a in "$@"; do
  case "$_a" in
    --dry-run) _is_dry=1 ;;
    --accept-missing-recovery-key) _has_prk=1 ;;
    --accept-unverified-activation-lock) _has_al=1 ;;
  esac
done
if [ "$_is_dry" -eq 1 ]; then
  if [ "{dry_run_mode}" = "missing_prk" ]; then
    if [ "$_has_prk" -eq 1 ]; then
      echo "Dry run: waived missing recovery record."
      exit 0
    fi
    echo "This installation's Data volume has no recognized personal or iCloud FileVault recovery record. Removing macOS could leave only Erase Mac in Recovery Assistant and prevent future startup security changes. macOS was not removed." >&2
    exit 1
  elif [ "{dry_run_mode}" = "absent_profiler" ]; then
    if [ "$_has_al" -eq 1 ]; then
      echo "Dry run: waived unverified Activation Lock."
      exit 0
    fi
    echo "/usr/sbin/system_profiler is absent in this Recovery environment (NVRAM fmm-mobileme-token-FMM is absent). Re-run with --accept-unverified-activation-lock. macOS was not removed." >&2
    exit 1
  elif [ "{dry_run_mode}" = "both_waivers" ]; then
    if [ "$_has_prk" -ne 1 ]; then
      echo "This installation's Data volume has no recognized personal or iCloud FileVault recovery record. macOS was not removed." >&2
      exit 1
    fi
    if [ "$_has_al" -ne 1 ]; then
      echo "/usr/sbin/system_profiler is absent in this Recovery environment (NVRAM fmm-mobileme-token-FMM is absent). Re-run with --accept-unverified-activation-lock. macOS was not removed." >&2
      exit 1
    fi
    echo "Dry run: waived both missing recovery record and unverified Activation Lock."
    exit 0
  elif [ "{dry_run_mode}" = "fmm_error" ]; then
    echo "Find My is on for this Mac. macOS was not removed." >&2
    exit 1
  else
    echo "Dry run: nothing was changed."
    exit 0
  fi
fi
echo "MOCK EXECUTE: $*"
exit 0
""")
            # Deliberately leave non-executable on "FAT32" USB to test chmod after staging.
            os.chmod(bin_path, 0o644)

        return usb, vols, stub, orig_aura, calls_log

    def test_detects_finalized_stub_and_handles_missing_recovery_record(self):
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, orig_aura, calls_log = self.setup_mock_env(
                d, dry_run_mode="missing_prk", preflight_rc=10)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go")],
                input="y\ny\n",
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn(f"Selected volume: {stub}", res.stdout)
            self.assertIn("Retry dry-run WITH --accept-missing-recovery-key?", res.stdout)
            self.assertIn("Dry-run PASSED cleanly.", res.stdout)
            self.assertFalse(os.path.exists(os.path.join(stub, "Aurora-WholeDisk-Eval.app")))
            with open(calls_log) as f:
                calls = f.read().splitlines()
            self.assertEqual(calls, [
                "ARGV:--aura-command remove-macos --dry-run --accept-recovery-lockout-risk",
                "ARGV:--aura-command remove-macos --dry-run --accept-recovery-lockout-risk --accept-missing-recovery-key",
                "ARGV:--aura-command remove-macos --accept-recovery-lockout-risk --accept-missing-recovery-key",
            ])

        # R3-19: Conflicting diagnostics (preflight exit 0 vs Swift missing PRK) MUST NOT offer waiver!
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, _, calls_log = self.setup_mock_env(
                d, dry_run_mode="missing_prk", preflight_rc=0)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go")],
                input="y\ny\n",
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 1)
            self.assertIn("conflicting diagnostics", res.stderr)
            self.assertNotIn("Retry dry-run WITH --accept-missing-recovery-key?", res.stdout)

    def test_gui_restores_original_aura_wrapper_on_exit(self):
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, orig_aura, _ = self.setup_mock_env(d, gui_clobber_aura=True)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go"), "--gui"],
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertFalse(os.path.exists(os.path.join(stub, "Aurora-WholeDisk-Eval.app")))
            with open(orig_aura) as f:
                content = f.read()
            self.assertIn("Aurora Installer.app", content)
            self.assertNotIn("Aurora-WholeDisk-Eval.app", content)

    def test_non_prk_dryrun_failure_does_not_offer_waiver_and_missing_app_names_prepare(self):
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, _, _ = self.setup_mock_env(d, dry_run_mode="fmm_error")
            res = subprocess.run(
                ["sh", os.path.join(usb, "go")],
                input="y\ny\n",
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 1)
            self.assertNotIn("accept-missing-recovery-key", res.stdout)
            self.assertFalse(os.path.exists(os.path.join(stub, "Aurora-WholeDisk-Eval.app")))

        with tempfile.TemporaryDirectory() as d:
            usb, vols, _, _, _ = self.setup_mock_env(d, include_app=False)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go")],
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 1)
            self.assertIn("1-PREPARE-IN-MACOS.command", res.stderr)

    def test_partial_staging_copy_cleaned_on_cp_failure(self):
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, _, _ = self.setup_mock_env(d)
            fake_bin = os.path.join(d, "fakebin")
            os.makedirs(fake_bin)
            cp_stub = os.path.join(fake_bin, "cp")
            with open(cp_stub, "w") as f:
                f.write("""#!/bin/sh
# Simulate partial copy into destination before failing.
for last in "$@"; do :; done
mkdir -p "$last/Contents"
echo partial > "$last/Contents/partial.tmp"
exit 1
""")
            os.chmod(cp_stub, 0o755)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go")],
                env={**os.environ, "PATH": fake_bin + ":" + os.environ.get("PATH", ""),
                     "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 1)
            self.assertIn("failed to stage", res.stderr)
            self.assertFalse(os.path.exists(os.path.join(stub, "Aurora-WholeDisk-Eval.app")))

    def test_wrapper_2_run_in_1tr_forwards_args_and_no_reboot_flag(self):
        wrapper = os.path.join(HERE, "..", "tools", "whole-disk", "j715-1tr-usb-2-wrapper.sh")
        subprocess.run(["sh", "-n", wrapper], check=True)
        subprocess.run(["bash", "--posix", "-n", wrapper], check=True)
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, _, calls_log = self.setup_mock_env(d, dry_run_mode="pass")
            shutil.copy2(wrapper, os.path.join(usb, "2-RUN-IN-1TR.sh"))
            reboot_marker = os.path.join(d, "rebooted")
            reboot_stub = os.path.join(d, "fake-reboot")
            with open(reboot_stub, "w") as f:
                f.write(f"#!/bin/sh\necho REBOOTED > {reboot_marker!r}\n")
            os.chmod(reboot_stub, 0o755)

            # With --no-reboot via 2-RUN-IN-1TR.sh, live execution succeeds without rebooting.
            res = subprocess.run(
                ["sh", os.path.join(usb, "2-RUN-IN-1TR.sh"), "--no-reboot"],
                input="y\n",
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d,
                     "AURORA_USB_TEST_REBOOT_CMD": reboot_stub},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("STEP 2 COMPLETE", res.stdout)
            self.assertFalse(os.path.exists(reboot_marker))
            self.assertFalse(os.path.exists(os.path.join(stub, "Aurora-WholeDisk-Eval.app")))
            with open(calls_log) as f:
                calls = f.read().splitlines()
            self.assertEqual(calls, [
                "ARGV:--aura-command remove-macos --dry-run --accept-recovery-lockout-risk",
                "ARGV:--aura-command remove-macos --accept-recovery-lockout-risk",
            ])

    def test_go_tty_reboot_prompt_triggers_reboot_on_r(self):
        import pty
        import select
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, _, _ = self.setup_mock_env(d, dry_run_mode="pass")
            reboot_marker = os.path.join(d, "rebooted")
            reboot_stub = os.path.join(d, "fake-reboot")
            with open(reboot_stub, "w") as f:
                f.write(f"#!/bin/sh\necho REBOOTED > {reboot_marker!r}\nexit 0\n")
            os.chmod(reboot_stub, 0o755)

            master_fd, slave_fd = pty.openpty()
            try:
                proc = subprocess.Popen(
                    ["sh", os.path.join(usb, "go")],
                    stdin=slave_fd, stdout=slave_fd, stderr=slave_fd,
                    env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d,
                         "AURORA_USB_TEST_REBOOT_CMD": reboot_stub},
                    close_fds=True)
                os.close(slave_fd)
                slave_fd = -1
                buf = bytearray()
                sent_confirm = False
                sent_reboot = False
                deadline = time.monotonic() + 15.0
                while time.monotonic() < deadline:
                    r, _, _ = select.select([master_fd], [], [], 0.2)
                    if r:
                        try:
                            chunk = os.read(master_fd, 4096)
                        except OSError:
                            break
                        if not chunk:
                            break
                        buf.extend(chunk)
                        text = buf.decode("utf-8", "replace")
                        if not sent_confirm and "Proceed to remove macOS now?" in text:
                            os.write(master_fd, b"y\n")
                            sent_confirm = True
                        if not sent_reboot and "Press 'r' + Enter to reboot into Fedora now" in text:
                            os.write(master_fd, b"r\n")
                            sent_reboot = True
                    elif proc.poll() is not None:
                        break
                rc = proc.wait(timeout=5)
            finally:
                if slave_fd >= 0:
                    os.close(slave_fd)
                os.close(master_fd)
            out = buf.decode("utf-8", "replace")
            self.assertEqual(rc, 0, out)
            self.assertTrue(sent_reboot, out)
            self.assertTrue(os.path.exists(reboot_marker), out)
            self.assertFalse(os.path.exists(os.path.join(stub, "Aurora-WholeDisk-Eval.app")))

    def test_go_hard_preflight_stop_volume_validation_modes_and_gui_backup(self):
        # 1. Hard non-#423 preflight failure (Find My ON) stops BEFORE staging app.
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, _, calls_log = self.setup_mock_env(
                d, preflight_rc=1, preflight_hard_fail="fmm")
            res = subprocess.run(
                ["sh", os.path.join(usb, "go")],
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 1)
            self.assertIn("mandatory safety gate", res.stderr)
            self.assertFalse(os.path.exists(calls_log))
            self.assertFalse(os.path.exists(os.path.join(stub, "Aurora-WholeDisk-Eval.app")))

        # 2. Missing PRK only (#423, exit 10) still proceeds to interactive waiver prompt.
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, _, calls_log = self.setup_mock_env(
                d, dry_run_mode="missing_prk", preflight_rc=10, preflight_hard_fail=None)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go")],
                input="y\ny\n",
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("Only FileVault PRK/iCloudRecovery is absent (#423)", res.stdout)

        # 2b. F11: Truncated preflight log (missing Find My PASS line) MUST fail closed even with rc=10!
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, _, calls_log = self.setup_mock_env(
                d, dry_run_mode="missing_prk", preflight_rc=10, preflight_truncate=True)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go")],
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 10)
            self.assertIn("incomplete/truncated", res.stderr)
            self.assertFalse(os.path.exists(calls_log))

        # 2c. F22: `go --gui` with PRK missing MUST NOT launch GUI or promise GUI waiver.
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, _, calls_log = self.setup_mock_env(
                d, preflight_rc=10, preflight_hard_fail=None)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go"), "--gui"],
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 10)
            self.assertIn("GUI mode (--gui) cannot waive", res.stderr)
            self.assertFalse(os.path.exists(calls_log))

        # 2d. F12: Unwritable USB logs/ still captures dry-run to temp log for #423 waiver,
        #          and --preflight preserves temp preflight log after exit!
        if os.geteuid() != 0:
            with tempfile.TemporaryDirectory() as d:
                usb, vols, stub, _, calls_log = self.setup_mock_env(
                    d, dry_run_mode="missing_prk", preflight_rc=10, preflight_hard_fail=None)
                logs_dir = os.path.join(usb, "logs")
                os.chmod(logs_dir, 0o555)
                try:
                    r_pf = subprocess.run(
                        ["sh", os.path.join(usb, "go"), "--preflight"],
                        env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                        capture_output=True, text=True)
                    self.assertEqual(r_pf.returncode, 10)
                    m = re.search(r"Full log:\s*(\S+)", r_pf.stdout)
                    self.assertIsNotNone(m, r_pf.stdout)
                    self.assertTrue(os.path.isfile(m.group(1)), "advertised temp preflight log was deleted!")

                    r_go = subprocess.run(
                        ["sh", os.path.join(usb, "go")],
                        input="y\ny\n",
                        env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                        capture_output=True, text=True)
                    self.assertEqual(r_go.returncode, 0, r_go.stdout + r_go.stderr)
                    self.assertIn("Retry dry-run WITH --accept-missing-recovery-key?", r_go.stdout)
                finally:
                    os.chmod(logs_dir, 0o755)

        # 2e. F14: Concurrent per-stub lock refuses without deleting staged app.
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, _, _ = self.setup_mock_env(d)
            lock_dir = os.path.join(stub, ".aurora-whole-disk-eval.lock")
            os.makedirs(lock_dir)
            existing_app = os.path.join(stub, "Aurora-WholeDisk-Eval.app")
            os.makedirs(existing_app)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go")],
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 1)
            self.assertIn("staging lock", res.stderr)
            self.assertTrue(os.path.isdir(existing_app))

        # 3. Mutually exclusive --preflight and --gui rejected with exit 2.
        with tempfile.TemporaryDirectory() as d:
            usb, vols, _, _, _ = self.setup_mock_env(d)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go"), "--preflight", "--gui"],
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 2)
            self.assertIn("mutually exclusive", res.stderr)

        # 4. --volume pointing to non-stub dir, account-only stub (F13), or legacy stub is refused
        #    BEFORE deleting any existing directory inside it.
        with tempfile.TemporaryDirectory() as d:
            usb, vols, _, _, _ = self.setup_mock_env(d)
            bogus = os.path.join(vols, "RandomDisk")
            precious = os.path.join(bogus, "Aurora-WholeDisk-Eval.app")
            os.makedirs(precious)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go"), "--volume", "RandomDisk"],
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 1)
            self.assertIn("not a valid Aurora stub volume", res.stderr)
            self.assertTrue(os.path.isdir(precious))

            acct_only = os.path.join(vols, "AcctOnlyStub")
            os.makedirs(os.path.join(acct_only, "Aurora", "Recovery"))
            with open(os.path.join(acct_only, "Aurora", "Recovery", "account-target.json"), "w") as f:
                f.write("{}")
            res_acct = subprocess.run(
                ["sh", os.path.join(usb, "go"), "--volume", "AcctOnlyStub"],
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res_acct.returncode, 1)
            self.assertIn("missing Aurora/Recovery/InstallData/install-config.json", res_acct.stderr)

            legacy = os.path.join(vols, "LegacyStub")
            os.makedirs(os.path.join(legacy, "Aurora Installer.app", "Contents", "Resources"))
            with open(os.path.join(legacy, "Aurora Installer.app", "Contents", "Resources",
                                   "install-config.json"), "w") as f:
                f.write("{}")
            res2 = subprocess.run(
                ["sh", os.path.join(usb, "go"), "--volume", "LegacyStub"],
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res2.returncode, 1)
            self.assertIn("legacy embedded install-config.json", res2.stderr)

        # 5. --gui fails closed if backing up original <stub>/aura fails (never deletes original).
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, orig_aura, _ = self.setup_mock_env(d, gui_clobber_aura=True)
            fake_bin = os.path.join(d, "fakebin")
            os.makedirs(fake_bin)
            real_cp = shutil.which("cp")
            cp_stub = os.path.join(fake_bin, "cp")
            with open(cp_stub, "w") as f:
                f.write(f"""#!/bin/sh
case "$*" in
  *aurora-go-orig-aura*) exit 1 ;;
esac
exec {real_cp!r} "$@"
""")
            os.chmod(cp_stub, 0o755)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go"), "--gui"],
                env={**os.environ, "PATH": fake_bin + ":" + os.environ.get("PATH", ""),
                     "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 1)
            self.assertIn("failed to back up original", res.stderr)
            self.assertTrue(os.path.isfile(orig_aura))
            # R6-08: Pre-launch backup failure must cleanly remove staged app (GUI never ran).
            self.assertFalse(os.path.exists(os.path.join(stub, "Aurora-WholeDisk-Eval.app")))
            with open(orig_aura) as f:
                self.assertIn("Aurora Installer.app", f.read())

        # 6. F15: --gui cleanup keeps backup + staged app and exits non-zero when aura restore fails,
        #         and preserves backup when <stub>/aura disappears!
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, orig_aura, _ = self.setup_mock_env(d, gui_clobber_aura=True)
            fake_bin = os.path.join(d, "fakebin")
            os.makedirs(fake_bin)
            real_cp = shutil.which("cp")
            cp_stub = os.path.join(fake_bin, "cp")
            with open(cp_stub, "w") as f:
                f.write(f"""#!/bin/sh
# Allow backup (src=/.../aura dst=...orig-aura...), fail restore (src=...orig-aura... dst=/.../aura).
case "$1" in
  *aurora-go-orig-aura*) exit 1 ;;
esac
exec {real_cp!r} "$@"
""")
            os.chmod(cp_stub, 0o755)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go"), "--gui"],
                env={**os.environ, "PATH": fake_bin + ":" + os.environ.get("PATH", ""),
                     "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 1)
            self.assertIn("failed to restore original", res.stderr)
            # Staged app must be kept so clobbered <stub>/aura isn't dangling, and durable sibling backup preserved on stub (R4-09).
            self.assertTrue(os.path.isdir(os.path.join(stub, "Aurora-WholeDisk-Eval.app")))
            backups = [n for n in os.listdir(stub) if n.startswith(".aurora-go-orig-aura.")]
            self.assertEqual(len(backups), 1)

            # R3-20: Subsequent CLI run MUST refuse staging while <stub>/aura still references
            #        the preserved Aurora-WholeDisk-Eval.app!
            res_sub = subprocess.run(
                ["sh", os.path.join(usb, "go")],
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res_sub.returncode, 1)
            self.assertIn("still references Aurora-WholeDisk-Eval.app", res_sub.stderr)
            self.assertTrue(os.path.isdir(os.path.join(stub, "Aurora-WholeDisk-Eval.app")))

        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, orig_aura, _ = self.setup_mock_env(d, gui_delete_aura=True)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go"), "--gui"],
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("preserving backup", res.stderr)
            self.assertTrue(os.path.isfile(orig_aura))
            backups = [n for n in os.listdir(stub) if n.startswith(".aurora-go-orig-aura.")]
            self.assertEqual(len(backups), 1)

        # 7. P0-01 + P2-05 + P3-01 + P3-02: Both PRK missing AND system_profiler absent in 1TR:
        #    - Summary skips CACHE_DELETE_ERROR / RawCamera embedded log noise (P3-01)
        #    - Distinct dry-run logs preserved without overwriting initial evidence (P3-02)
        #    - Both CLI waiver flags passed as SEPARATE argv tokens via POSIX `set --` (P2-05)
        with tempfile.TemporaryDirectory() as d:
            usb, vols, stub, _, calls_log = self.setup_mock_env(
                d, dry_run_mode="both_waivers", preflight_rc=10,
                preflight_prk_missing=True, preflight_al_absent=True,
                preflight_noisy_os_log=True)
            res = subprocess.run(
                ["sh", os.path.join(usb, "go")],
                input="y\ny\ny\n",
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            # P3-01: embedded OS error lines between --- begin / --- end must NOT spam summary!
            summary_block = res.stdout.split("=== Preflight Summary")[1].split("==================================")[0]
            self.assertNotIn("CACHE_DELETE_ERROR", summary_block)
            self.assertNotIn("RawCamera", summary_block)
            self.assertIn("WARN (NVRAM clean; system_profiler absent in 1TR)", summary_block)
            # P3-02: 3 distinct dry-run logs (initial, waived-1, waived-2) preserved on USB!
            usb_logs = sorted(os.listdir(os.path.join(usb, "logs")))
            init_logs = [n for n in usb_logs if n.startswith("dry-run-initial-")]
            w1_logs = [n for n in usb_logs if n.startswith("dry-run-waived-1-")]
            w2_logs = [n for n in usb_logs if n.startswith("dry-run-waived-2-")]
            self.assertEqual(len(init_logs), 1, usb_logs)
            self.assertEqual(len(w1_logs), 1, usb_logs)
            self.assertEqual(len(w2_logs), 1, usb_logs)
            with open(os.path.join(usb, "logs", init_logs[0])) as f:
                self.assertIn("FileVault recovery record", f.read())
            with open(os.path.join(usb, "logs", w1_logs[0])) as f:
                self.assertIn("system_profiler is absent", f.read())
            with open(os.path.join(usb, "logs", w2_logs[0])) as f:
                self.assertIn("waived both", f.read())
            # P2-05: Each waiver flag MUST be a separate argv token (never combined)!
            with open(os.path.join(d, "argv_tokens.log")) as f:
                tok_lines = f.read().splitlines()
            self.assertEqual(len(tok_lines), 4, tok_lines)
            live_tokens = tok_lines[-1]
            self.assertIn("[<--accept-recovery-lockout-risk>]", live_tokens)
            self.assertIn("[<--accept-missing-recovery-key>]", live_tokens)
            self.assertIn("[<--accept-unverified-activation-lock>]", live_tokens)

        # 8. P0-01: Absent system_profiler ONLY (PRK present): --gui refuses, CLI succeeds,
        #    and conflicting preflight (FMM=PASS) refuses Activation Lock waiver!
        with tempfile.TemporaryDirectory() as d:
            usb, vols, _, _, calls_log = self.setup_mock_env(
                d, dry_run_mode="absent_profiler", preflight_rc=10,
                preflight_prk_missing=False, preflight_al_absent=True)
            r_gui = subprocess.run(
                ["sh", os.path.join(usb, "go"), "--gui"],
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(r_gui.returncode, 10)
            self.assertIn("GUI mode (--gui) cannot waive", r_gui.stderr)
            self.assertFalse(os.path.exists(calls_log))

            r_cli = subprocess.run(
                ["sh", os.path.join(usb, "go")],
                input="y\ny\n",
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(r_cli.returncode, 0, r_cli.stdout + r_cli.stderr)
            with open(os.path.join(d, "argv_tokens.log")) as f:
                live_tokens = f.read().splitlines()[-1]
            self.assertIn("[<--accept-unverified-activation-lock>]", live_tokens)
            self.assertNotIn("[<--accept-missing-recovery-key>]", live_tokens)

        with tempfile.TemporaryDirectory() as d:
            usb, vols, _, _, _ = self.setup_mock_env(
                d, dry_run_mode="absent_profiler", preflight_rc=0,
                preflight_prk_missing=False, preflight_al_absent=False)
            r_conf = subprocess.run(
                ["sh", os.path.join(usb, "go")],
                input="y\ny\n",
                env={**os.environ, "AURORA_USB_TEST_VOLUMES": vols, "TMPDIR": d},
                capture_output=True, text=True)
            self.assertEqual(r_conf.returncode, 1)
            self.assertIn("conflicting diagnostics", r_conf.stderr)


class J715PrepareMacOSScript(unittest.TestCase):
    SCRIPT = os.path.join(HERE, "..", "tools", "whole-disk", "j715-prepare-macos.sh")
    WORKFLOW = os.path.join(HERE, "..", ".github", "workflows",
                            "build-experimental-whole-disk-recovery.yml")
    RECOVERY_DIR = os.path.join(HERE, "..", "macOS", "Recovery")

    def test_syntax_help_and_no_shutdown_flag(self):
        subprocess.run(["bash", "-n", self.SCRIPT], check=True)
        with tempfile.TemporaryDirectory() as d:
            copy = os.path.join(d, "1-PREPARE-IN-MACOS.command")
            shutil.copy2(self.SCRIPT, copy)
            res = subprocess.run(["bash", copy, "--help"], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("--no-shutdown", res.stdout)
            # On Linux, script cleanly refuses with non-Darwin error before creating logs/.
            res2 = subprocess.run(["bash", copy, "--no-shutdown"], capture_output=True, text=True)
            self.assertEqual(res2.returncode, 1)
            self.assertIn("macOS", res2.stderr)
            self.assertFalse(os.path.exists(os.path.join(d, "logs")))
            # Unknown flag returns exit 2.
            res3 = subprocess.run(["bash", copy, "--bogus"], capture_output=True, text=True)
            self.assertEqual(res3.returncode, 2)

    def test_recovery_installer_log_levels_and_build_config(self):
        # Parse InstallerLogLevel cases directly from InstallerLog.swift so any
        # invalid enum member (like .warning) is caught before reaching macOS.
        log_swift = os.path.join(self.RECOVERY_DIR, "Sources", "InstallerLog.swift")
        with open(log_swift, encoding="utf-8") as f:
            log_src = f.read()
        m = re.search(r"enum\s+InstallerLogLevel\b[^{]*\{(.*?)\n\}", log_src, re.S)
        self.assertIsNotNone(m, "InstallerLogLevel enum not found")
        valid_levels = set(re.findall(r"^\s*case\s+([A-Za-z_][A-Za-z0-9_]*)\b", m.group(1), re.M))
        self.assertEqual(valid_levels, {"error", "progress", "debug"})

        sources_dir = os.path.join(self.RECOVERY_DIR, "Sources")
        for root, _, files in os.walk(sources_dir):
            for fn in sorted(files):
                if not fn.endswith(".swift"):
                    continue
                path = os.path.join(root, fn)
                with open(path, encoding="utf-8") as f:
                    src = f.read()
                for match in re.finditer(r"\blevel\s*:\s*\.([A-Za-z_][A-Za-z0-9_]*)\b", src):
                    case_name = match.group(1)
                    self.assertIn(
                        case_name, valid_levels,
                        f"{os.path.relpath(path, sources_dir)} uses invalid InstallerLogLevel .{case_name}",
                    )

        # Both the USB builder script and the GitHub workflow must use --show-bin-path
        # (macOS 26/27 swiftbuild outputs to .build/out/Products/Release, not .build/release)
        # and strip xattrs before codesign.
        for path in (self.SCRIPT, self.WORKFLOW):
            with open(path, encoding="utf-8") as f:
                txt = f.read()
            self.assertIn("--show-bin-path", txt, path)
            self.assertIn(".build/out/Products/Release/AuroraRecovery", txt, path)
            self.assertIn("xattr -cr", txt, path)

        # Embedded Info.plist must parse as valid Apple XML plist.
        with open(self.SCRIPT, encoding="utf-8") as f:
            script_txt = f.read()
        pm = re.search(r"cat > \"\$APP/Contents/Info\.plist\" <<'PLIST'\n(.*?)\nPLIST", script_txt, re.S)
        self.assertIsNotNone(pm, "embedded Info.plist not found")
        plist = plistlib.loads(pm.group(1).encode("utf-8"))
        self.assertEqual(plist["CFBundleExecutable"], "OmarchyRecovery")
        self.assertEqual(plist["CFBundleIconFile"], "AuroraInstaller.icns")
        self.assertEqual(plist["OmarchyRecoveryBuildMode"], "recovery")

    def _run_mock_macos_prepare(self, d, *, build_layout="swiftbuild", show_bin_path=True,
                                extra_otool_lib=None, nvram_fail=False,
                                fail_usb_codesign=False, precreate_usb_app=False,
                                fail_activate_mv=False, precreate_stranded_old=False,
                                unwritable_logs=False):
        import tarfile

        usb = os.path.join(d, "AURORA1TR")
        fakebin = os.path.join(d, "fakebin")
        src_root = os.path.join(d, "src_stage", "aurora-installer")
        os.makedirs(usb)
        os.makedirs(fakebin)
        if precreate_usb_app:
            prev_marker = os.path.join(usb, "Aurora Installer.app", "Contents", "PREVIOUS_WORKING")
            os.makedirs(os.path.dirname(prev_marker), exist_ok=True)
            with open(prev_marker, "w") as f:
                f.write("GOOD\n")
        if precreate_stranded_old:
            os.makedirs(os.path.join(usb, ".aurora-app-old.99999"), exist_ok=True)
        if unwritable_logs:
            os.makedirs(os.path.join(usb, "logs"), exist_ok=True)
            os.chmod(os.path.join(usb, "logs"), 0o555)

        # Populate minimal source tree matching j715-prepare-macos.sh expectations.
        for rel, content in [
            ("macOS/Recovery/Resources/AuroraLogo.png", b"PNG"),
            ("macOS/Recovery/Resources/en.lproj/InfoPlist.strings", b'"CFBundleDisplayName" = "Aurora Installer";\n'),
            ("macOS/Resources/DistributionLogos/omarchy.png", b"PNG"),
            ("macOS/Resources/DistributionLogos/fedora.png", b"PNG"),
            ("macOS/Packaging/AuroraInstaller.icns", b"ICNS"),
            ("macOS/Recovery/Sources/MacOSRemoval.swift", b"import Foundation\n"),
            ("macOS/Recovery/Sources/InstallBootMode.swift", b"enum BootMode {}\n"),
            ("macOS/Recovery/Sources/MacOSRemovalFeature.swift", b"enum MacOSRemovalFeature {}\n"),
            ("macOS/Recovery/Tests/MacOSRemovalCheck.swift", b"import Foundation\n"),
            ("macOS/Recovery/Tests/BundleLookupCheck.m", b"int main(void){return 0;}\n"),
            ("macOS/Recovery/test-all.sh", b"#!/bin/bash\nmkdir -p \"$1\"\necho 'PASS mock test-all'\n"),
        ]:
            full = os.path.join(src_root, rel)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "wb") as f:
                f.write(content)
        os.chmod(os.path.join(src_root, "macOS/Recovery/test-all.sh"), 0o755)

        tar_path = os.path.join(usb, "aurora-installer-src.tar.gz")
        with tarfile.open(tar_path, "w:gz") as tf:
            tf.add(src_root, arcname="aurora-installer")

        script_copy = os.path.join(usb, "1-PREPARE-IN-MACOS.command")
        shutil.copy2(self.SCRIPT, script_copy)
        os.chmod(script_copy, 0o755)

        trace_log = os.path.join(d, "trace.log")

        def write_stub(name, body):
            p = os.path.join(fakebin, name)
            with open(p, "w", encoding="utf-8") as f:
                f.write(body)
            os.chmod(p, 0o755)

        write_stub("uname", """#!/bin/sh
case "$1" in
  -s) echo Darwin ;;
  -m) echo arm64 ;;
  *) echo Darwin ;;
esac
""")
        write_stub("sw_vers", """#!/bin/sh
case "$1" in
  -productVersion) echo 27.3.1 ;;
  -buildVersion) echo 26C57 ;;
  *) echo macOS ;;
esac
""")
        write_stub("xcode-select", "#!/bin/sh\necho /Library/Developer/CommandLineTools\n")
        write_stub("xattr", f"#!/bin/sh\necho \"xattr $*\" >> {trace_log!r}\nexit 0\n")
        write_stub("dot_clean", f"#!/bin/sh\necho \"dot_clean $*\" >> {trace_log!r}\nexit 0\n")
        write_stub("codesign", f"""#!/bin/sh
echo "codesign $*" >> {trace_log!r}
for last in "$@"; do :; done
case "$*" in
  *--force*)
    mkdir -p "$last/Contents/_CodeSignature"
    echo '<plist/>' > "$last/Contents/_CodeSignature/CodeResources"
    ;;
  *--verify*)
    if [ "{1 if fail_usb_codesign else 0}" = "1" ]; then
      case "$last" in
        *.aurora-app-new.*/Aurora\\ Installer.app) echo "mock usb verify failed" >&2; exit 1 ;;
      esac
    fi
    [ -f "$last/Contents/_CodeSignature/CodeResources" ] || exit 1
    ;;
esac
exit 0
""")
        if fail_activate_mv:
            real_mv = shutil.which("mv")
            write_stub("mv", f"""#!/bin/sh
case "$1" in
  *.aurora-app-new.*) echo "mock activation mv failed" >&2; exit 1 ;;
esac
exec {real_mv!r} "$@"
""")
        real_cp = shutil.which("cp")
        write_stub("cp", f"""#!{sys.executable}
import os, subprocess, sys
args = sys.argv[1:]
with open({trace_log!r}, "a") as t:
    t.write("cp COPYFILE_DISABLE=" + os.environ.get("COPYFILE_DISABLE", "") + " " + " ".join(args) + "\\n")
filtered = [a for a in args if a != "-X"]
sys.exit(subprocess.call([{real_cp!r}] + filtered))
""")
        if nvram_fail:
            write_stub("nvram", "#!/bin/sh\nexit 1\n")
        else:
            write_stub("nvram", "#!/bin/sh\necho 'boot-args\t'\n")
        write_stub("system_profiler", "#!/bin/sh\necho '      Activation Lock Status: Disabled'\n")

        otool_lines = [
            "/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1351.0.0)",
            "/usr/lib/swift/libswiftCore.dylib (compatibility version 1.0.0, current version 6.3.0)",
            "/usr/lib/swift/libswiftDarwin.dylib (compatibility version 1.0.0, current version 6.3.0)",
            "/usr/lib/swift/libswift_Concurrency.dylib (compatibility version 1.0.0, current version 6.3.0)",
            "/usr/lib/swift/libswiftObservation.dylib (compatibility version 1.0.0, current version 6.3.0, weak)",
        ]
        if extra_otool_lib:
            otool_lines.append(
                f"/usr/lib/swift/{extra_otool_lib} (compatibility version 1.0.0, current version 6.3.0)"
            )
        otool_text = "\n".join(otool_lines)

        rel_bin_dir = (
            ".build/out/Products/Release"
            if build_layout == "swiftbuild"
            else ".build/release"
        )
        write_stub("xcrun", f"""#!{sys.executable}
import os, sys
args = sys.argv[1:]
with open({trace_log!r}, "a") as t:
    t.write("xcrun " + " ".join(args) + "\\n")
if not args:
    sys.exit(1)
tool = args[0]
rest = args[1:]
if tool == "swift":
    if rest == ["--version"]:
        print("swift-driver version: 1.127.14.1 Apple Swift version 6.3 (swiftlang-6.3.0)")
        print("Target: arm64-apple-macosx27.3")
        sys.exit(0)
    if rest and rest[0] == "build":
        pkg = rest[rest.index("--package-path") + 1]
        out_dir = os.path.join(pkg, {rel_bin_dir!r})
        if "--show-bin-path" in rest:
            if {bool(show_bin_path)!r}:
                print(out_dir)
                sys.exit(0)
            sys.exit(1)
        os.makedirs(out_dir, exist_ok=True)
        bin_path = os.path.join(out_dir, "AuroraRecovery")
        with open(bin_path, "w") as f:
            f.write("#!/bin/sh\\n")
            f.write("# accept-recovery-lockout-risk accept-missing-recovery-key accept-unverified-activation-lock remove-macos\\n")
            f.write('if [ "$1" = "--build-mode" ]; then echo recovery; exit 0; fi\\n')
            f.write("exit 0\\n")
        os.chmod(bin_path, 0o755)
        sys.exit(0)
elif tool == "swiftc":
    out = rest[rest.index("-o") + 1]
    with open(out, "w") as f:
        f.write("#!/bin/sh\\necho 'PASS mock swiftc check'\\n")
    os.chmod(out, 0o755)
    sys.exit(0)
elif tool == "otool":
    print({otool_text!r})
    sys.exit(0)
elif tool == "strings":
    with open(rest[-1], "r", encoding="utf-8", errors="ignore") as f:
        sys.stdout.write(f.read())
    sys.exit(0)
elif tool == "clang":
    out = rest[rest.index("-o") + 1]
    with open(out, "w") as f:
        f.write("#!/bin/sh\\necho 'PASS mock bundle-lookup-check'\\n")
    os.chmod(out, 0o755)
    sys.exit(0)
sys.exit(1)
""")

        env = {
            **os.environ,
            "PATH": fakebin + ":" + os.environ.get("PATH", ""),
            "TMPDIR": d,
        }
        res = subprocess.run(
            ["bash", script_copy, "--no-shutdown"],
            env=env, capture_output=True, text=True,
        )
        logs = sorted(os.listdir(os.path.join(usb, "logs")))
        log_text = ""
        if logs:
            with open(os.path.join(usb, "logs", logs[-1]), encoding="utf-8") as f:
                log_text = f.read()
        with open(trace_log, encoding="utf-8") as f:
            trace = f.read()
        return res, usb, log_text, trace

    def test_macos27_swiftbuild_end_to_end_and_usb_install(self):
        with tempfile.TemporaryDirectory() as d:
            res, usb, log_text, trace = self._run_mock_macos_prepare(
                d, build_layout="swiftbuild", show_bin_path=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            app_dst = os.path.join(usb, "Aurora Installer.app")
            self.assertTrue(os.path.isfile(os.path.join(app_dst, "Contents", "MacOS", "OmarchyRecovery")))
            self.assertTrue(os.path.isfile(os.path.join(app_dst, "Contents", "Info.plist")))
            self.assertTrue(os.path.isfile(os.path.join(app_dst, "Contents", "_CodeSignature", "CodeResources")))
            # xattr -cr must precede codesign --force, and cp -X -R must run with COPYFILE_DISABLE=1.
            self.assertIn("xattr -cr", trace)
            self.assertLess(trace.index("xattr -cr"), trace.index("codesign --force"))
            self.assertIn("cp COPYFILE_DISABLE=1 -X -R", trace)
            # Log must record macOS 27.3.1 toolchain, swiftbuild binary path, and otool -L.
            self.assertIn("macOS version: 27.3.1 (26C57) arm64", log_text)
            self.assertIn("Swift version: swift-driver version:", log_text)
            self.assertIn(".build/out/Products/Release/AuroraRecovery", log_text)
            self.assertIn("--- otool -L OmarchyRecovery ---", log_text)
            self.assertIn("DEFAULT Startup Disk", log_text)
            self.assertIn("READY FOR STEP 2", log_text)
            # codesign --verify must run on the USB temp sibling keeping exact `.app` name,
            # AFTER xattr -cr & dot_clean -m strip FAT32 AppleDouble metadata!
            m_usb_xattr = re.search(r"xattr -cr .*\.aurora-app-new\.[A-Za-z0-9]+/Aurora Installer\.app", trace)
            m_usb_dot = re.search(r"dot_clean -m .*\.aurora-app-new\.[A-Za-z0-9]+/Aurora Installer\.app", trace)
            m_usb_verify = re.search(
                r"codesign --verify --deep --strict .*\.aurora-app-new\.[A-Za-z0-9]+/Aurora Installer\.app",
                trace)
            self.assertIsNotNone(m_usb_xattr, trace)
            self.assertIsNotNone(m_usb_dot, trace)
            self.assertIsNotNone(m_usb_verify, trace)
            self.assertLess(m_usb_xattr.start(), m_usb_verify.start())
            self.assertLess(m_usb_dot.start(), m_usb_verify.start())
            leftovers = [n for n in os.listdir(usb) if ".aurora-app-" in n]
            self.assertEqual(leftovers, [])

    def test_macos_builder_fallback_path_and_failure_diagnostics(self):
        # Fallback to .build/release/AuroraRecovery when --show-bin-path fails.
        with tempfile.TemporaryDirectory() as d:
            res, usb, log_text, _ = self._run_mock_macos_prepare(
                d, build_layout="native", show_bin_path=False, nvram_fail=True,
                precreate_stranded_old=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn(".build/release/AuroraRecovery", log_text)
            self.assertIn("Find My Mac status is UNKNOWN", log_text)
            # P3-04: Must NOT claim READY FOR STEP 2 when NVRAM check failed!
            self.assertIn("ACTION REQUIRED BEFORE STEP 2", log_text)
            self.assertNotIn("READY FOR STEP 2", log_text)
            self.assertIn("stranded previous app backup", log_text)
            # R3-21: Pre-existing stranded backup MUST NOT be deleted by new unique mktemp staging!
            self.assertTrue(os.path.isdir(os.path.join(usb, ".aurora-app-old.99999")))
            self.assertNotIn("OK: fmm-mobileme-token-FMM not present", log_text)
            self.assertTrue(os.path.isfile(
                os.path.join(usb, "Aurora Installer.app", "Contents", "MacOS", "OmarchyRecovery")))

        # Failed USB codesign verify on temp sibling preserves prior working Aurora Installer.app!
        with tempfile.TemporaryDirectory() as d:
            res, usb, log_text, _ = self._run_mock_macos_prepare(
                d, build_layout="swiftbuild", show_bin_path=True,
                fail_usb_codesign=True, precreate_usb_app=True)
            self.assertNotEqual(res.returncode, 0)
            self.assertTrue(os.path.isfile(
                os.path.join(usb, "Aurora Installer.app", "Contents", "PREVIOUS_WORKING")))
            # Temp sibling stage dir must be cleaned up on failure.
            leftovers = [n for n in os.listdir(usb) if ".aurora-app-new." in n]
            self.assertEqual(leftovers, [])

        # F07: Activation mv failure after backing up previous app MUST restore prior Aurora Installer.app!
        with tempfile.TemporaryDirectory() as d:
            res, usb, log_text, _ = self._run_mock_macos_prepare(
                d, build_layout="swiftbuild", show_bin_path=True,
                fail_activate_mv=True, precreate_usb_app=True)
            self.assertNotEqual(res.returncode, 0)
            self.assertTrue(os.path.isfile(
                os.path.join(usb, "Aurora Installer.app", "Contents", "PREVIOUS_WORKING")))
            self.assertIn("Restored previous Aurora Installer.app", log_text)
            leftovers = [n for n in os.listdir(usb) if ".aurora-app-" in n]
            self.assertEqual(leftovers, [])

        # Forbidden non-weak Swift dylib must fail and persist full diagnostics into USB log.
        with tempfile.TemporaryDirectory() as d:
            res, usb, log_text, _ = self._run_mock_macos_prepare(
                d, build_layout="swiftbuild", show_bin_path=True,
                extra_otool_lib="libswiftAppKit.dylib")
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("libswiftAppKit.dylib", res.stderr)
            self.assertIn("libswiftAppKit.dylib", log_text)
            self.assertIn("ERROR: Step 1 failed", log_text)
            self.assertFalse(os.path.exists(os.path.join(usb, "Aurora Installer.app")))

        # R3-30: Unwritable logs/ directory reports unavailable log instead of claiming a saved path.
        if os.geteuid() != 0:
            with tempfile.TemporaryDirectory() as d:
                try:
                    res, usb, _, _ = self._run_mock_macos_prepare(
                        d, build_layout="swiftbuild", show_bin_path=True, unwritable_logs=True)
                    self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                    self.assertIn("Log could not be written", res.stdout)
                    self.assertNotIn("Saved log:", res.stdout)
                finally:
                    logs_dir = os.path.join(d, "AURORA1TR", "logs")
                    if os.path.isdir(logs_dir):
                        os.chmod(logs_dir, 0o755)


class J715FedoraFinishAndAutoFinalizer(unittest.TestCase):
    SCRIPT = os.path.join(HERE, "..", "tools", "whole-disk", "j715-fedora-finish.sh")
    TEST_ESP_UUID = "9390BCEF-E228-4EA9-A63B-33C745DC0442"
    TEST_REMOVED_UUID = "BC0BE725-522A-482A-A65E-2920C3DCF8D8"
    TEST_CONTAINER_UUID = "22222222-2222-4222-8222-222222222222"
    TEST_STORE_UUID = "19894DF2-B017-431A-90EB-F9D177CF75AC"
    TEST_ROOT_UUID = "36D0EBB8-8585-473E-8ACF-0E63AA658687"

    @classmethod
    def _removed_record(cls, **overrides):
        rec = {
            "schema": 1,
            "phase": "removed",
            "espUUID": cls.TEST_ESP_UUID,
            "removedPartitionUUID": cls.TEST_REMOVED_UUID,
            "removedContainerUUID": cls.TEST_CONTAINER_UUID,
            "installationStoreUUID": cls.TEST_STORE_UUID,
            "removedOffset": 524312576,
            "removedSize": 155384393728,
            "freeOffset": 524312576,
            "freeSize": 155384393728,
        }
        rec.update(overrides)
        return rec

    @classmethod
    def _claimed_record(cls, phase="claimed", **overrides):
        rec = {
            "schema": 1,
            "phase": phase,
            "espUUID": cls.TEST_ESP_UUID,
            "removedPartitionUUID": cls.TEST_REMOVED_UUID,
        }
        if phase == "claimed":
            rec.update({
                "claimedPartitionUUID": cls.TEST_ROOT_UUID,
                "claimedNode": "/dev/nvme0n1p6",
                "claimedSize": 486785789952,
                "layout": "one-root",
            })
        rec.update(overrides)
        return rec

    @staticmethod
    def _write_valid_swap_file(path, total_bytes=None):
        import struct
        ps = os.sysconf("SC_PAGE_SIZE")
        size = total_bytes if total_bytes is not None else (64 * 1024 * 1024)
        last_page = max(1, (size // ps) - 1)
        hdr = bytearray(ps)
        hdr[1024:1032] = struct.pack("<II", 1, last_page)
        hdr[ps - 10:ps] = b"SWAPSPACE2"
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(hdr)
            f.truncate(size)

    def make_sandbox(self, d, *, with_removed=True, with_claimed_phase=None,
                     preflight_rc=0, record_check_rc=None, plan_rc=0,
                     with_swap=True, swap_bytes=64 * 1024 * 1024,
                     move_state="inactive", move_result="success",
                     claim_states=None, claim_result="success",
                     grow_state="inactive", grow_result="success",
                     fail_enable=False, fail_disable=False, fail_reboot=False,
                     reboot_signal=None, fail_sysctl=False, fail_mkswapfile=False,
                     btrfs_leaves_partial=False, btrfs_undersized_bytes=None,
                     fail_swapon=False, systemctl_bus_fail=False,
                     move_initially_enabled=False, extra_swaps_line="",
                     fstab_indent=""):
        root = os.path.join(d, "root")
        esp = os.path.join(d, "esp")
        usb = os.path.join(d, "usb")
        state_dir = os.path.join(d, "state")
        etc_dir = os.path.join(d, "etc_aurora")
        systemd_dir = os.path.join(d, "systemd")
        sysctl_dir = os.path.join(d, "sysctl_d")
        system_conf_dir = os.path.join(d, "system_conf_d")
        sbin_dir = os.path.join(d, "sbin")
        fakebin = os.path.join(d, "fakebin")
        for p in (root, os.path.join(esp, "aurora", "whole-disk"),
                  os.path.join(usb, "logs"), state_dir, etc_dir, systemd_dir,
                  sysctl_dir, system_conf_dir, sbin_dir, fakebin):
            os.makedirs(p, exist_ok=True)

        fstab = os.path.join(d, "fstab")
        swaps = os.path.join(d, "swaps")
        swapfile = os.path.join(d, "swapfile")
        log_file = os.path.join(d, "auto.log")
        actions_log = os.path.join(d, "actions.log")

        if with_swap:
            with open(fstab, "w") as f:
                f.write("UUID=1111 / btrfs defaults 0 1\n")
                f.write(f"{fstab_indent}{swapfile} none swap defaults 0 0\n")
            with open(swaps, "w") as f:
                f.write("Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n")
                if extra_swaps_line:
                    f.write(extra_swaps_line + "\n")
                f.write(f"{swapfile} file 25165820 0 -1\n")
            self._write_valid_swap_file(swapfile, total_bytes=swap_bytes)
        else:
            with open(fstab, "w") as f:
                f.write("UUID=1111 / btrfs defaults 0 1\n")
            with open(swaps, "w") as f:
                f.write("Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n")
                if extra_swaps_line:
                    f.write(extra_swaps_line + "\n")

        if with_removed:
            with open(os.path.join(esp, "aurora", "whole-disk", "removed.json"), "w") as f:
                json.dump(self._removed_record(), f)
        if with_claimed_phase is not None:
            with open(os.path.join(esp, "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase=with_claimed_phase), f)

        def write_stub(name, body):
            p = os.path.join(fakebin, name)
            with open(p, "w") as f:
                f.write(body)
            os.chmod(p, 0o755)
            return p

        # Fake aurora-whole-disk binary
        wd_bin = write_stub("aurora-whole-disk", f"""#!/bin/sh
echo "aurora-whole-disk $*" >> {actions_log!r}
if [ "{plan_rc}" -ne 0 ]; then
  echo "mock plan refusal" >&2
  exit {plan_rc}
fi
echo "Dry run: nothing was changed."
exit 0
""")
        # Fake aurora_whole_disk.py file (existence check)
        wd_py = os.path.join(d, "aurora_whole_disk.py")
        with open(wd_py, "w") as f:
            f.write("# stub\n")

        # Fake preflight hook
        preflight_cmd = write_stub("preflight-cmd", f"""#!/bin/sh
echo "preflight $*" >> {actions_log!r}
if [ "{preflight_rc}" -ne 0 ]; then
  echo "PREFLIGHT REFUSED (crypt_problem): mock refusal" >&2
  exit {preflight_rc}
fi
echo "Preflight PASSED (mock)"
exit 0
""")

        record_check_cmd = None
        if record_check_rc is not None:
            record_check_cmd = write_stub("record-check-cmd", f"""#!/bin/sh
echo "record-check $*" >> {actions_log!r}
if [ "{record_check_rc}" -ne 0 ]; then
  echo "PRE-SWAP RECORD REFUSED" >&2
  exit {record_check_rc}
fi
echo "Pre-swap validation PASSED (mock)"
exit 0
""")

        # Fake swapoff / swapon (mutate fake swaps file)
        write_stub("swapoff", f"""#!{sys.executable}
import sys
with open({actions_log!r}, "a") as a:
    a.write("swapoff " + " ".join(sys.argv[1:]) + "\\n")
target = sys.argv[1]
with open({swaps!r}) as f:
    lines = [l for l in f if not l.startswith(target + " ")]
with open({swaps!r}, "w") as f:
    f.writelines(lines)
""")
        write_stub("swapon", f"""#!{sys.executable}
import sys
with open({actions_log!r}, "a") as a:
    a.write("swapon " + " ".join(sys.argv[1:]) + "\\n")
if "--show" in sys.argv[1:]:
    with open({swaps!r}) as f:
        print(f.read())
    sys.exit(0)
if {bool(fail_swapon)!r}:
    print("mock swapon failure", file=sys.stderr)
    sys.exit(1)
target = sys.argv[1]
with open({swaps!r}, "a") as f:
    f.write(f"{{target}} file 25165820 0 -1\\n")
""")
        write_stub("btrfs", f"""#!{sys.executable}
import os, struct, sys
args = sys.argv[1:]
with open({actions_log!r}, "a") as a:
    a.write("btrfs " + " ".join(args) + "\\n")
if args[:2] == ["filesystem", "mkswapfile"]:
    target = args[-1]
    if {bool(btrfs_leaves_partial)!r}:
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "wb") as f:
            f.write(b"PARTIAL_GARBAGE")
        sys.exit(0)
    if {bool(fail_mkswapfile)!r}:
        print("mock mkswapfile failure", file=sys.stderr)
        sys.exit(1)
    size_spec = args[args.index("--size") + 1] if "--size" in args else "64m"
    mult = 1
    if size_spec.endswith("g"):
        mult, num = 1073741824, int(size_spec[:-1])
    elif size_spec.endswith("m"):
        mult, num = 1048576, int(size_spec[:-1])
    elif size_spec.endswith("k"):
        mult, num = 1024, int(size_spec[:-1])
    else:
        num = int(size_spec)
    total = {btrfs_undersized_bytes!r} if {btrfs_undersized_bytes is not None!r} else (num * mult)
    ps = os.sysconf("SC_PAGE_SIZE")
    last_page = max(1, (total // ps) - 1)
    hdr = bytearray(ps)
    hdr[1024:1032] = struct.pack("<II", 1, last_page)
    hdr[ps - 10:ps] = b"SWAPSPACE2"
    os.makedirs(os.path.dirname(target), exist_ok=True)
    with open(target, "wb") as f:
        f.write(hdr)
        f.truncate(total)
sys.exit(0)
""")
        sysctl_state = os.path.join(d, "sysctl_hung_panic")
        with open(sysctl_state, "w") as f:
            f.write("1\n")
        write_stub("sysctl", f"""#!{sys.executable}
import sys
args = sys.argv[1:]
with open({actions_log!r}, "a") as a:
    a.write("sysctl " + " ".join(args) + "\\n")
state_path = {sysctl_state!r}
if args == ["-n", "kernel.hung_task_panic"]:
    with open(state_path) as f:
        print(f.read().strip())
    sys.exit(0)
if len(args) == 2 and args[0] == "-w" and args[1].startswith("kernel.hung_task_panic="):
    val = args[1].split("=", 1)[1]
    with open(state_path, "w") as f:
        f.write(val + "\\n")
    sys.exit(0)
if args == ["--system"]:
    if {bool(fail_sysctl)!r}:
        print("mock sysctl --system failure", file=sys.stderr)
        sys.exit(1)
    with open(state_path, "w") as f:
        f.write("1\\n")
    sys.exit(0)
sys.exit(0)
""")
        write_stub("restorecon", f"""#!/bin/sh
echo "restorecon $*" >> {actions_log!r}
exit 0
""")
        write_stub("journalctl", f"""#!/bin/sh
echo "journalctl $*" >> {actions_log!r}
echo "MOCK JOURNAL OUTPUT"
exit 0
""")

        # State sequence file for systemctl show (tests Type=exec waiting!)
        seq_file = os.path.join(d, "claim_states.json")
        with open(seq_file, "w") as f:
            json.dump(list(claim_states or ["inactive"]), f)

        write_stub("systemctl", f"""#!{sys.executable}
import json, os, sys
args = sys.argv[1:]
exp_flag = {os.path.join(etc_dir, "whole-disk-experimental")!r}
with open({actions_log!r}, "a") as a:
    suffix = ""
    if args and args[0] == "disable":
        suffix = f" [exp_exists={{int(os.path.exists(exp_flag))}}]"
    a.write("systemctl " + " ".join(args) + suffix + "\\n")
if args and args[0] == "enable" and {bool(fail_enable)!r}:
    print("mock partial enable failure", file=sys.stderr)
    sys.exit(1)
if args and args[0] == "disable" and {bool(fail_disable)!r}:
    print("mock disable failure", file=sys.stderr)
    sys.exit(1)
if args and args[0] == "reboot":
    if {bool(fail_reboot)!r}:
        print("mock reboot rejected", file=sys.stderr)
        sys.exit(1)
    if {reboot_signal!r} is not None:
        import signal as _sig
        os.kill(os.getppid(), getattr(_sig, {reboot_signal!r}))
    sys.exit(0)
if args and args[0] == "show":
    if {bool(systemctl_bus_fail)!r}:
        print("Failed to connect to bus", file=sys.stderr)
        sys.exit(1)
    unit = args[-1]
    prop = args[2] if len(args) >= 3 else ""
    if unit == "aurora-whole-disk-move.service":
        if prop == "ActiveState":
            print({move_state!r})
        elif prop == "Result":
            print({move_result!r})
        else:
            print("dead")
    elif unit == "aurora-whole-disk-claim.service":
        if prop == "ActiveState":
            with open({seq_file!r}) as f:
                seq = json.load(f)
            val = seq.pop(0) if len(seq) > 1 else seq[0]
            with open({seq_file!r}, "w") as f:
                json.dump(seq, f)
            print(val)
        elif prop == "Result":
            print({claim_result!r})
        else:
            print("dead")
    elif unit == "aurora-whole-disk-grow-luks.service":
        if prop == "ActiveState":
            print({grow_state!r})
        elif prop == "Result":
            print({grow_result!r})
        else:
            print("dead")
    else:
        print("inactive")
    sys.exit(0)
if args and args[0] == "is-enabled":
    if {bool(systemctl_bus_fail)!r}:
        print("System has not been booted with systemd as init system (PID 1).", file=sys.stderr)
        sys.exit(1)
    unit = args[-1] if len(args) >= 2 else ""
    if {bool(move_initially_enabled)!r} and unit == "aurora-whole-disk-move.service":
        print("enabled")
        sys.exit(0)
    print("disabled")
    sys.exit(1)
sys.exit(0)
""")

        finish_copy = os.path.join(usb, "3-FINISH-IN-FEDORA.sh")
        shutil.copy2(self.SCRIPT, finish_copy)
        os.chmod(finish_copy, 0o755)

        env = {
            **os.environ,
            "PATH": fakebin + ":" + os.environ.get("PATH", ""),
            "AURORA_AUTO_SKIP_SUDO": "1",
            "AURORA_AUTO_ROOT": root,
            "AURORA_AUTO_ESP": esp,
            "AURORA_AUTO_FSTAB": fstab,
            "AURORA_AUTO_SWAPS": swaps,
            "AURORA_AUTO_SWAPFILE": swapfile,
            "AURORA_AUTO_STATE_DIR": state_dir,
            "AURORA_AUTO_LOG_FILE": log_file,
            "AURORA_AUTO_ETC_DIR": etc_dir,
            "AURORA_AUTO_SYSTEMD_DIR": systemd_dir,
            "AURORA_AUTO_SYSCTL_DIR": sysctl_dir,
            "AURORA_AUTO_SYSTEM_CONF_DIR": system_conf_dir,
            "AURORA_AUTO_SBIN_DIR": sbin_dir,
            "AURORA_AUTO_WHOLE_DISK_BIN": wd_bin,
            "AURORA_AUTO_WHOLE_DISK_PY": wd_py,
            "AURORA_AUTO_SKIP_USB_MIRROR": os.environ.get("AURORA_AUTO_SKIP_USB_MIRROR", "1"),
            "AURORA_AUTO_PREFLIGHT_CMD": preflight_cmd,
            "AURORA_AUTO_POLL_SEC": "0",
            "AURORA_AUTO_REBOOT_DELAY": "0",
        }
        if record_check_cmd is not None:
            env["AURORA_AUTO_RECORD_CHECK_CMD"] = record_check_cmd
        return {
            "script": finish_copy, "env": env, "esp": esp, "fstab": fstab,
            "swaps": swaps, "swapfile": swapfile, "state_dir": state_dir,
            "etc_dir": etc_dir, "systemd_dir": systemd_dir, "sysctl_dir": sysctl_dir,
            "system_conf_dir": system_conf_dir, "sbin_dir": sbin_dir,
            "log_file": log_file, "actions_log": actions_log, "usb": usb,
        }

    def test_syntax_and_embedded_finalizer_syntax(self):
        subprocess.run(["bash", "-n", self.SCRIPT], check=True)
        res = subprocess.run(["bash", self.SCRIPT, "--print-finalizer"],
                             capture_output=True, text=True, check=True)
        with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False) as tf:
            tf.write(res.stdout)
            tf_path = tf.name
        try:
            subprocess.run(["bash", "-n", tf_path], check=True)
        finally:
            os.unlink(tf_path)

    def test_fail_closed_when_removed_json_missing_and_readonly_modes(self):
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=False)
            with open(sb["fstab"]) as f:
                orig_fstab = f.read()

            # --status and --dry-run both exit 0 with zero mutations.
            r_status = subprocess.run(["bash", sb["script"], "--status"],
                                      env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_status.returncode, 0, r_status.stderr)
            self.assertIn("removed.json:    absent", r_status.stdout)

            r_dry = subprocess.run(["bash", sb["script"], "--dry-run"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_dry.returncode, 0, r_dry.stderr)
            self.assertIn("would safely REFUSE", r_dry.stdout)

            # Live execute MUST fail closed with zero mutations!
            r_exec = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                    env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_exec.returncode, 1)
            self.assertIn("does not exist", r_exec.stdout + r_exec.stderr)
            with open(sb["fstab"]) as f:
                self.assertEqual(f.read(), orig_fstab)
            self.assertTrue(os.path.exists(sb["swapfile"]))
            self.assertFalse(os.path.exists(sb["log_file"]))
            self.assertFalse(os.path.exists(os.path.join(sb["etc_dir"], "whole-disk-experimental")))
            self.assertFalse(os.path.exists(os.path.join(sb["systemd_dir"],
                                                         "aurora-j715-whole-disk-auto.service")))

    def test_preflight_refusal_rolls_back_swapfile_and_fstab(self):
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=2)
            with open(sb["fstab"]) as f:
                orig_fstab = f.read()
            res = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                 env=sb["env"], capture_output=True, text=True)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("Rollback complete", res.stdout + res.stderr)
            # Swapfile recreated, fstab restored, swapon called, no experimental flag or unit left!
            self.assertTrue(os.path.exists(sb["swapfile"]))
            with open(sb["fstab"]) as f:
                self.assertEqual(f.read(), orig_fstab)
            with open(sb["swaps"]) as f:
                self.assertIn(sb["swapfile"], f.read())
            self.assertFalse(os.path.exists(os.path.join(sb["etc_dir"], "whole-disk-experimental")))
            self.assertFalse(os.path.exists(os.path.join(sb["systemd_dir"],
                                                         "aurora-j715-whole-disk-auto.service")))
            self.assertFalse(os.path.exists(os.path.join(sb["state_dir"], "state.env")))
            self.assertFalse(os.path.exists(os.path.join(sb["state_dir"], "fstab.pre-reclaim")))

    def test_partial_systemctl_enable_failure_rolls_back_in_order(self):
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0, fail_enable=True)
            with open(sb["fstab"]) as f:
                orig_fstab = f.read()
            res = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                 env=sb["env"], capture_output=True, text=True)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("Rollback complete", res.stdout + res.stderr)
            with open(sb["actions_log"]) as f:
                acts = f.read()
            # Reclaim units MUST be disabled while whole-disk-experimental still exists!
            self.assertIn("systemctl disable aurora-whole-disk-move.service [exp_exists=1]", acts)
            self.assertIn("systemctl disable aurora-whole-disk-claim.service [exp_exists=1]", acts)
            self.assertIn("systemctl disable aurora-j715-whole-disk-auto.service [exp_exists=1]", acts)
            # Afterwards, experimental flag, auto unit, script, drop-ins, state.env, and fstab.pre-reclaim are gone.
            self.assertFalse(os.path.exists(os.path.join(sb["etc_dir"], "whole-disk-experimental")))
            self.assertFalse(os.path.exists(os.path.join(sb["systemd_dir"],
                                                         "aurora-j715-whole-disk-auto.service")))
            self.assertFalse(os.path.exists(os.path.join(
                sb["systemd_dir"], "systemd-growfs-root.service.d", "99-aurora-whole-disk-defer.conf")))
            self.assertFalse(os.path.exists(os.path.join(
                sb["systemd_dir"], "systemd-growfs@.service.d", "99-aurora-whole-disk-defer.conf")))
            self.assertFalse(os.path.exists(os.path.join(
                sb["systemd_dir"], "aurora-whole-disk-move.service.d", "99-zz-aurora-whole-disk-nodiscard.conf")))
            self.assertFalse(os.path.exists(os.path.join(
                sb["sysctl_dir"], "99-zz-aurora-whole-disk-no-hung-panic.conf")))
            self.assertFalse(os.path.exists(os.path.join(
                sb["system_conf_dir"], "99-zz-aurora-whole-disk-watchdog.conf")))
            self.assertIn("sysctl --system", acts)
            self.assertFalse(os.path.exists(os.path.join(sb["sbin_dir"],
                                                         "aurora-j715-whole-disk-auto.sh")))
            self.assertFalse(os.path.exists(os.path.join(sb["state_dir"], "state.env")))
            self.assertFalse(os.path.exists(os.path.join(sb["state_dir"], "fstab.pre-reclaim")))
            # Swapfile & fstab cleanly restored and re-enabled.
            self.assertTrue(os.path.exists(sb["swapfile"]))
            with open(sb["fstab"]) as f:
                self.assertEqual(f.read(), orig_fstab)
            with open(sb["swaps"]) as f:
                self.assertIn(sb["swapfile"], f.read())

    def test_full_autonomous_3_boot_lifecycle_and_antiloop(self):
        with tempfile.TemporaryDirectory() as d:
            # Start with Boot 1 active->activating->inactive sequence to prove Type=exec waiting!
            sb = self.make_sandbox(
                d, with_removed=True, preflight_rc=0,
                claim_states=["activating", "active", "inactive"],
                claim_result="success")

            # Step 3 initial arming (--no-reboot so we drive Boot 1 & Boot 3 directly).
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            self.assertFalse(os.path.exists(sb["swapfile"]))
            with open(sb["fstab"]) as f:
                self.assertIn(f"# aurora-whole-disk-disabled: {sb['swapfile']} ", f.read())
            self.assertTrue(os.path.exists(os.path.join(sb["etc_dir"], "whole-disk-experimental")))
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            unit_file = os.path.join(sb["systemd_dir"], "aurora-j715-whole-disk-auto.service")
            growfs_root = os.path.join(
                sb["systemd_dir"], "systemd-growfs-root.service.d", "99-aurora-whole-disk-defer.conf")
            growfs_at = os.path.join(
                sb["systemd_dir"], "systemd-growfs@.service.d", "99-aurora-whole-disk-defer.conf")
            nodiscard_dropin = os.path.join(
                sb["systemd_dir"], "aurora-whole-disk-move.service.d", "99-zz-aurora-whole-disk-nodiscard.conf")
            sysctl_dropin = os.path.join(
                sb["sysctl_dir"], "99-zz-aurora-whole-disk-no-hung-panic.conf")
            watchdog_dropin = os.path.join(
                sb["system_conf_dir"], "99-zz-aurora-whole-disk-watchdog.conf")
            self.assertTrue(os.path.exists(finalizer))
            self.assertTrue(os.path.exists(unit_file))
            # P0 #1 & P0 #2: temporary growfs, nodiscard, hung_task_panic, and watchdog overrides MUST be installed!
            self.assertTrue(os.path.isfile(growfs_root))
            self.assertTrue(os.path.isfile(growfs_at))
            self.assertTrue(os.path.isfile(nodiscard_dropin))
            self.assertTrue(os.path.isfile(sysctl_dropin))
            self.assertTrue(os.path.isfile(watchdog_dropin))
            with open(growfs_root) as f:
                self.assertIn(f"ConditionPathExists=!{sb['state_dir']}/state.env", f.read())
            with open(growfs_at) as f:
                self.assertIn(f"ConditionPathExists=!{sb['state_dir']}/state.env", f.read())
            with open(nodiscard_dropin) as f:
                nd_text = f.read()
                self.assertIn("ExecStartPre=/usr/bin/mount -o remount,nodiscard /", nd_text)
                self.assertIn("ExecStopPost=-/usr/bin/mount -o remount,discard=async /", nd_text)
            with open(sysctl_dropin) as f:
                self.assertIn("kernel.hung_task_panic = 0", f.read())
            with open(watchdog_dropin) as f:
                self.assertIn("RuntimeWatchdogSec=0", f.read())
            with open(sb["actions_log"]) as f:
                self.assertIn("sysctl -w kernel.hung_task_panic=0", f.read())

            # --- BOOT 1: claim finishes with phase=root-shrunk -> triggers ONE reboot ---
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="root-shrunk"), f)
            r_b1 = subprocess.run(["bash", finalizer], env=sb["env"],
                                  capture_output=True, text=True)
            self.assertEqual(r_b1.returncode, 0, r_b1.stdout + r_b1.stderr)
            with open(sb["actions_log"]) as f:
                acts = f.read()
            self.assertIn("systemctl --no-block reboot", acts)
            with open(os.path.join(sb["state_dir"], "shrunk-reboot-count")) as f:
                self.assertEqual(f.read().strip(), "1")

            # --- ANTI-LOOP CHECK: running again at phase=root-shrunk MUST refuse reboot ---
            before_reboots = acts.count("systemctl --no-block reboot")
            r_loop = subprocess.run(["bash", finalizer], env=sb["env"],
                                    capture_output=True, text=True)
            self.assertEqual(r_loop.returncode, 1)
            self.assertIn("Anti-loop protection", r_loop.stdout + r_loop.stderr)
            with open(sb["actions_log"]) as f:
                self.assertEqual(f.read().count("systemctl --no-block reboot"), before_reboots)

            # --- BOOT 3: phase=claimed and removed.json unlinked -> restore swap & self-clean ---
            os.unlink(os.path.join(sb["esp"], "aurora", "whole-disk", "removed.json"))
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="claimed"), f)
            r_b3 = subprocess.run(["bash", finalizer], env=sb["env"],
                                  capture_output=True, text=True)
            self.assertEqual(r_b3.returncode, 0, r_b3.stdout + r_b3.stderr)
            self.assertTrue(os.path.exists(sb["swapfile"]))
            with open(sb["fstab"]) as f:
                fstab_text = f.read()
            self.assertIn(f"{sb['swapfile']} none swap", fstab_text)
            self.assertNotIn(f"# aurora-whole-disk-disabled: {sb['swapfile']} ", fstab_text)
            with open(sb["swaps"]) as f:
                self.assertIn(sb["swapfile"], f.read())
            self.assertTrue(os.path.exists(os.path.join(sb["state_dir"], "completed.json")))
            self.assertFalse(os.path.exists(os.path.join(sb["state_dir"], "state.env")))
            self.assertFalse(os.path.exists(os.path.join(sb["state_dir"], "fstab.pre-reclaim")))
            self.assertFalse(os.path.exists(finalizer))
            self.assertFalse(os.path.exists(unit_file))
            self.assertFalse(os.path.exists(growfs_root))
            self.assertFalse(os.path.exists(growfs_at))
            self.assertFalse(os.path.exists(nodiscard_dropin))
            self.assertFalse(os.path.exists(sysctl_dropin))
            self.assertFalse(os.path.exists(watchdog_dropin))
            self.assertFalse(os.path.exists(os.path.join(sb["etc_dir"], "whole-disk-experimental")))
            with open(sb["actions_log"]) as f:
                final_acts = f.read()
            self.assertIn("restorecon -v " + sb["swapfile"], final_acts)
            self.assertIn("sysctl --system", final_acts)
            self.assertIn("systemctl disable aurora-j715-whole-disk-auto.service", final_acts)

    def test_failed_claim_service_never_reboots_and_dumps_diagnostics(self):
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(
                d, with_removed=True, preflight_rc=0,
                claim_states=["failed"], claim_result="exit-code")
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="root-shrunk"), f)
            r_fail = subprocess.run(["bash", finalizer], env=sb["env"],
                                    capture_output=True, text=True)
            self.assertEqual(r_fail.returncode, 1)
            with open(sb["actions_log"]) as f:
                acts = f.read()
            self.assertNotIn("systemctl --no-block reboot", acts)
            self.assertNotIn("systemctl reboot", acts)
            self.assertIn("journalctl -u aurora-whole-disk-move.service", acts)

    def test_already_claimed_and_restore_swap_only_escape_hatch(self):
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=False, with_claimed_phase="claimed")
            # Simulate swapfile removed & commented in fstab, plus stale fstab.pre-reclaim.
            os.unlink(sb["swapfile"])
            with open(sb["fstab"], "w") as f:
                f.write("UUID=1111 / btrfs defaults 0 1\n")
                f.write(f"# aurora-whole-disk-disabled: {sb['swapfile']} none swap defaults 0 0\n")
            with open(sb["swaps"], "w") as f:
                f.write("Filename\tType\tSize\tUsed\tPriority\n")
            with open(os.path.join(sb["state_dir"], "state.env"), "w") as f:
                f.write(
                    "SWAP_SIZE_SPEC='64m'\nSWAP_HAD_FSTAB_ENTRY='1'\n"
                    "SWAP_WAS_ACTIVE_ORIG='1'\nSWAP_WAS_REMOVED='1'\n"
                )
            with open(os.path.join(sb["state_dir"], "fstab.pre-reclaim"), "w") as f:
                f.write("stale\n")

            # Live execute on already-claimed disk jumps straight to swap restore & cleanup (no reboot).
            r_done = subprocess.run(["bash", sb["script"], "--yes"],
                                    env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_done.returncode, 0, r_done.stdout + r_done.stderr)
            self.assertIn("ALREADY complete", r_done.stdout)
            self.assertTrue(os.path.exists(sb["swapfile"]))
            self.assertFalse(os.path.exists(os.path.join(sb["state_dir"], "fstab.pre-reclaim")))
            with open(sb["fstab"]) as f:
                self.assertIn(f"{sb['swapfile']} none swap", f.read())
            with open(sb["swaps"]) as f:
                self.assertIn(sb["swapfile"], f.read())
            with open(sb["actions_log"]) as f:
                self.assertNotIn("systemctl reboot", f.read())

            # Also verify --restore-swap-only standalone escape hatch.
            os.unlink(sb["swapfile"])
            with open(sb["fstab"], "w") as f:
                f.write("UUID=1111 / btrfs defaults 0 1\n")
                f.write(f"# aurora-whole-disk-disabled: {sb['swapfile']} none swap defaults 0 0\n")
            with open(sb["swaps"], "w") as f:
                f.write("Filename\tType\tSize\tUsed\tPriority\n")
            r_esc = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_esc.returncode, 0, r_esc.stdout + r_esc.stderr)
            self.assertTrue(os.path.exists(sb["swapfile"]))
            with open(sb["fstab"]) as f:
                self.assertIn(f"{sb['swapfile']} none swap", f.read())
            with open(sb["swaps"]) as f:
                self.assertIn(sb["swapfile"], f.read())

    def test_failed_move_service_blocks_boot1_reboot_and_boot3_completion(self):
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(
                d, with_removed=True, preflight_rc=0,
                move_state="failed", move_result="exit-code",
                claim_states=["inactive"], claim_result="success")
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            # Boot 1: claim succeeded with root-shrunk, but move failed -> MUST NOT reboot!
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="root-shrunk"), f)
            r_b1 = subprocess.run(["bash", finalizer], env=sb["env"],
                                  capture_output=True, text=True)
            self.assertEqual(r_b1.returncode, 1)
            with open(sb["actions_log"]) as f:
                acts = f.read()
            self.assertNotIn("systemctl --no-block reboot", acts)
            # Boot 3: claimed + removed absent, but move failed -> MUST NOT self-clean!
            os.unlink(os.path.join(sb["esp"], "aurora", "whole-disk", "removed.json"))
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="claimed"), f)
            r_b3 = subprocess.run(["bash", finalizer], env=sb["env"],
                                  capture_output=True, text=True)
            self.assertEqual(r_b3.returncode, 1)
            self.assertTrue(os.path.exists(os.path.join(sb["state_dir"], "state.env")))

    def test_pre_swap_validation_fail_closed_and_privileged_dry_run_exit_code(self):
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, record_check_rc=2, preflight_rc=0)
            with open(sb["fstab"]) as f:
                orig_fstab = f.read()
            # Execute mode must abort BEFORE swapoff/fstab/log/state creation!
            r_exec = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                    env=sb["env"], capture_output=True, text=True)
            self.assertNotEqual(r_exec.returncode, 0)
            self.assertTrue(os.path.exists(sb["swapfile"]))
            self.assertFalse(os.path.exists(sb["log_file"]))
            self.assertFalse(os.path.exists(os.path.join(sb["state_dir"], "state.env")))
            with open(sb["fstab"]) as f:
                self.assertEqual(f.read(), orig_fstab)
            # Privileged --dry-run must also return non-zero on real preflight refusal!
            r_dry = subprocess.run(["bash", sb["script"], "--dry-run"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertNotEqual(r_dry.returncode, 0)
            self.assertIn("Dry-run FAILED", r_dry.stderr)

        # Privileged --dry-run when removed.json is absent propagates aurora-whole-disk plan failure.
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=False, plan_rc=3)
            r_dry = subprocess.run(["bash", sb["script"], "--dry-run"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_dry.returncode, 3)

    def test_rollback_fails_loud_and_preserves_state_on_mkswapfile_failure(self):
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(
                d, with_removed=True, preflight_rc=2, fail_mkswapfile=True)
            res = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                 env=sb["env"], capture_output=True, text=True)
            self.assertNotEqual(res.returncode, 0)
            combined = res.stdout + res.stderr
            self.assertIn("Rollback INCOMPLETE", combined)
            self.assertNotIn("Rollback complete.", combined)
            # Must NOT re-enable broken fstab entry when swapfile is missing, and MUST keep state.env!
            self.assertFalse(os.path.exists(sb["swapfile"]))
            with open(sb["fstab"]) as f:
                self.assertIn(f"# aurora-whole-disk-disabled: {sb['swapfile']} ", f.read())
            self.assertTrue(os.path.exists(os.path.join(sb["state_dir"], "state.env")))
            self.assertTrue(os.path.exists(os.path.join(sb["state_dir"], "fstab.pre-reclaim")))

    def test_boot3_restore_failure_preserves_state_and_does_not_claim_success(self):
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(
                d, with_removed=True, preflight_rc=0, fail_swapon=True)
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            os.unlink(os.path.join(sb["esp"], "aurora", "whole-disk", "removed.json"))
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="claimed"), f)
            r_b3 = subprocess.run(["bash", finalizer], env=sb["env"],
                                  capture_output=True, text=True)
            self.assertEqual(r_b3.returncode, 1)
            self.assertNotIn("SUCCEEDED", r_b3.stdout)
            self.assertTrue(os.path.exists(os.path.join(sb["state_dir"], "state.env")))
            self.assertFalse(os.path.exists(os.path.join(sb["state_dir"], "completed.json")))

    def test_restore_swap_only_refuses_mid_migration_and_disarms_unstarted(self):
        # 1. Refuses mid-migration (claimed.json phase=root-shrunk or moving-boot).
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, with_claimed_phase="root-shrunk")
            os.unlink(sb["swapfile"])
            r_mid = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_mid.returncode, 1)
            self.assertIn("in progress", r_mid.stderr)
            self.assertFalse(os.path.exists(sb["swapfile"]))

        # 2. Disarms armed-but-unstarted migration (--no-reboot) cleanly including drop-ins!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0)
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            self.assertTrue(os.path.exists(os.path.join(sb["etc_dir"], "whole-disk-experimental")))
            r_cancel = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                      env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_cancel.returncode, 0, r_cancel.stdout + r_cancel.stderr)
            self.assertTrue(os.path.exists(sb["swapfile"]))
            self.assertFalse(os.path.exists(os.path.join(sb["etc_dir"], "whole-disk-experimental")))
            self.assertFalse(os.path.exists(os.path.join(sb["systemd_dir"],
                                                         "aurora-j715-whole-disk-auto.service")))
            self.assertFalse(os.path.exists(os.path.join(
                sb["systemd_dir"], "systemd-growfs-root.service.d", "99-aurora-whole-disk-defer.conf")))
            self.assertFalse(os.path.exists(os.path.join(
                sb["sysctl_dir"], "99-zz-aurora-whole-disk-no-hung-panic.conf")))
            self.assertFalse(os.path.exists(os.path.join(
                sb["system_conf_dir"], "99-zz-aurora-whole-disk-watchdog.conf")))
            self.assertFalse(os.path.exists(os.path.join(sb["state_dir"], "state.env")))

    def test_status_unreadable_state_dir_and_anchored_swap_prefix(self):
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(
                d, with_removed=False, with_swap=False,
                extra_swaps_line=f"{os.path.join(d, 'swapfile')}.old file 1024 0 -1")
            # Anchored swap matching must NOT mistake swapfile.old for swapfile!
            with open(sb["fstab"], "w") as f:
                f.write("UUID=1111 / btrfs defaults 0 1\n")
                f.write(f"# aurora-whole-disk-disabled: {sb['swapfile']} none swap defaults 0 0\n")
            r_esc = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_esc.returncode, 0, r_esc.stdout + r_esc.stderr)
            with open(sb["actions_log"]) as f:
                self.assertIn(f"swapon {sb['swapfile']}", f.read())

            # Unreadable 0000 state_dir reported honestly by --status (non-root only, F24).
            if os.geteuid() != 0:
                os.chmod(sb["state_dir"], 0o000)
                try:
                    r_st = subprocess.run(["bash", sb["script"], "--status"],
                                          env=sb["env"], capture_output=True, text=True)
                    self.assertEqual(r_st.returncode, 0, r_st.stderr)
                    self.assertIn("Auto state dir:  unreadable without root", r_st.stdout)
                finally:
                    os.chmod(sb["state_dir"], 0o700)

    def test_round2_hardening_restore_reexec_partial_swap_cleanup_dryrun_reboot(self):
        # 1. F02: --restore-swap-only fails closed on malformed claimed.json & unmounted ESP.
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True)
            os.unlink(sb["swapfile"])
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                f.write("{not valid json")
            r_bad = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_bad.returncode, 1)
            self.assertIn("INVALID_CLAIMED", r_bad.stderr)
            self.assertFalse(os.path.exists(sb["swapfile"]))

            # Unmounted ESP check (AURORA_AUTO_REQUIRE_ESP_MOUNT=1 on tmpdir non-mountpoint).
            env_req_mnt = {**sb["env"], "AURORA_AUTO_REQUIRE_ESP_MOUNT": "1"}
            r_unmnt = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                     env=env_req_mnt, capture_output=True, text=True)
            self.assertEqual(r_unmnt.returncode, 1)
            self.assertIn("Could not verify mounted EFI System Partition", r_unmnt.stderr)

        # 2. F03: Re-executing Step 3 while already armed (--no-reboot) MUST refuse without
        #         removing Boot 2 safety overrides or clobbering armed state!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0)
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            r_re = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                  env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_re.returncode, 1)
            self.assertIn("already armed", r_re.stderr)
            self.assertTrue(os.path.isfile(os.path.join(
                sb["systemd_dir"], "systemd-growfs-root.service.d", "99-aurora-whole-disk-defer.conf")))
            self.assertTrue(os.path.isfile(os.path.join(
                sb["sysctl_dir"], "99-zz-aurora-whole-disk-no-hung-panic.conf")))
            self.assertTrue(os.path.isfile(os.path.join(
                sb["system_conf_dir"], "99-zz-aurora-whole-disk-watchdog.conf")))

        # 3. F04 + F05: Partial/corrupt inactive swapfile is removed & recreated; swapon failure
        #               leaves /etc/fstab commented; unrelated /etc/fstab lines are preserved!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=False, with_claimed_phase="claimed")
            # Replace swapfile with partial garbage, comment fstab, and add an unrelated mount line.
            with open(sb["swapfile"], "wb") as f:
                f.write(b"TRUNCATED_PARTIAL")
            with open(sb["fstab"], "w") as f:
                f.write("UUID=1111 / btrfs defaults 0 1\n")
                f.write(f"# aurora-whole-disk-disabled: {sb['swapfile']} none swap defaults 0 0\n")
                f.write("UUID=2222 /data ext4 defaults 0 2\n")
            with open(sb["swaps"], "w") as f:
                f.write("Filename\tType\tSize\tUsed\tPriority\n")
            r_ok = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                  env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            with open(sb["actions_log"]) as f:
                acts = f.read()
            self.assertIn("btrfs filesystem mkswapfile", acts)
            self.assertIn(f"swapon {sb['swapfile']}", acts)
            with open(sb["fstab"]) as f:
                ft = f.read()
            self.assertIn(f"{sb['swapfile']} none swap", ft)
            self.assertIn("UUID=2222 /data ext4 defaults 0 2", ft)

        # F04: When btrfs-progs leaves a partial/unformatted file and exits 0, or swapon fails,
        #      /etc/fstab MUST remain commented!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(
                d, with_removed=False, with_claimed_phase="claimed",
                btrfs_leaves_partial=True)
            os.unlink(sb["swapfile"])
            with open(sb["fstab"], "w") as f:
                f.write("UUID=1111 / btrfs defaults 0 1\n")
                f.write(f"# aurora-whole-disk-disabled: {sb['swapfile']} none swap defaults 0 0\n")
            with open(sb["swaps"], "w") as f:
                f.write("Filename\tType\tSize\tUsed\tPriority\n")
            r_part = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                    env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_part.returncode, 1)
            self.assertIn("failed size/signature verification", r_part.stdout + r_part.stderr)
            with open(sb["fstab"]) as f:
                self.assertIn(f"# aurora-whole-disk-disabled: {sb['swapfile']} ", f.read())

        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(
                d, with_removed=False, with_claimed_phase="claimed",
                fail_swapon=True)
            os.unlink(sb["swapfile"])
            with open(sb["fstab"], "w") as f:
                f.write("UUID=1111 / btrfs defaults 0 1\n")
                f.write(f"# aurora-whole-disk-disabled: {sb['swapfile']} none swap defaults 0 0\n")
            with open(sb["swaps"], "w") as f:
                f.write("Filename\tType\tSize\tUsed\tPriority\n")
            r_sw = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                  env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_sw.returncode, 1)
            with open(sb["fstab"]) as f:
                self.assertIn(f"# aurora-whole-disk-disabled: {sb['swapfile']} ", f.read())

        # 4. F06 + R3-11 + R4-13: Boot 3 self_cleanup MUST preserve state.env, NOT write completed.json,
        #                 AND retain numeric sysctl-restore-pending so retry re-runs sysctl --system
        #                 and verifies live kernel.hung_task_panic == original value!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0, fail_sysctl=True)
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            os.unlink(os.path.join(sb["esp"], "aurora", "whole-disk", "removed.json"))
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="claimed"), f)
            r_b3 = subprocess.run(["bash", finalizer], env=sb["env"],
                                  capture_output=True, text=True)
            self.assertEqual(r_b3.returncode, 1)
            self.assertIn("Self-cleanup INCOMPLETE", r_b3.stdout + r_b3.stderr)
            self.assertTrue(os.path.exists(os.path.join(sb["state_dir"], "state.env")))
            self.assertTrue(os.path.exists(os.path.join(sb["state_dir"], "sysctl-restore-pending")))
            self.assertFalse(os.path.exists(os.path.join(sb["state_dir"], "completed.json")))

            # Now fix sysctl and retry --restore-swap-only -> sysctl --system MUST re-run and verify live value!
            sysctl_stub = os.path.join(os.path.dirname(sb["env"]["PATH"].split(":")[0]), "fakebin", "sysctl")
            sysctl_state = os.path.join(d, "sysctl_hung_panic")
            with open(sysctl_stub, "w") as f:
                f.write(
                    f"#!{sys.executable}\nimport sys\nargs=sys.argv[1:]\n"
                    f"open({sb['actions_log']!r},'a').write('sysctl '+' '.join(args)+'\\n')\n"
                    f"if args==['-n','kernel.hung_task_panic']: print(open({sysctl_state!r}).read().strip()); sys.exit(0)\n"
                    f"if args==['--system']: open({sysctl_state!r},'w').write('1\\n'); sys.exit(0)\n"
                    f"sys.exit(0)\n"
                )
            os.chmod(sysctl_stub, 0o755)
            with open(sb["actions_log"]) as f:
                before_sysctl = f.read().count("sysctl --system")
            r_retry = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                     env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_retry.returncode, 0, r_retry.stdout + r_retry.stderr)
            with open(sb["actions_log"]) as f:
                self.assertGreater(f.read().count("sysctl --system"), before_sysctl)
            self.assertFalse(os.path.exists(os.path.join(sb["state_dir"], "sysctl-restore-pending")))
            # R4-14: Manual CLAIMED --restore-swap-only MUST publish completed.json!
            self.assertTrue(os.path.isfile(os.path.join(sb["state_dir"], "completed.json")))

        # 5. F17: Boot 3 MUST refuse when grow-luks / claim status is unknown (D-Bus failure).
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(
                d, with_removed=True, preflight_rc=0, grow_state="unknown")
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            os.unlink(os.path.join(sb["esp"], "aurora", "whole-disk", "removed.json"))
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="claimed"), f)
            r_b3 = subprocess.run(["bash", finalizer], env=sb["env"],
                                  capture_output=True, text=True)
            self.assertEqual(r_b3.returncode, 1)
            self.assertTrue(os.path.exists(os.path.join(sb["state_dir"], "state.env")))
            self.assertFalse(os.path.exists(os.path.join(sb["state_dir"], "completed.json")))

        # 6. F18: Privileged --dry-run MUST fail if unmanaged extra root swapfile exists or
        #         grow-luks.json is present!
        with tempfile.TemporaryDirectory() as d:
            other_swap = os.path.join(d, "root", "other.swap")
            sb = self.make_sandbox(
                d, with_removed=True, preflight_rc=0,
                extra_swaps_line=f"{other_swap} file 1024 0 -1")
            with open(other_swap, "wb") as f:
                f.write(b"0" * 4096)
            r_dry = subprocess.run(["bash", sb["script"], "--dry-run"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_dry.returncode, 2)
            self.assertIn("unmanaged active swap", r_dry.stderr)

            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "grow-luks.json"), "w") as f:
                json.dump({"rootUUID": "1111"}, f)
            r_gl = subprocess.run(["bash", sb["script"], "--dry-run"],
                                  env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_gl.returncode, 1)
            self.assertIn("LUKS growth is pending", r_gl.stderr)

        # 7. F19: Rejected `systemctl reboot` MUST trigger rollback so machine is NOT left armed!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0, fail_reboot=True)
            with open(sb["fstab"]) as f:
                orig_fstab = f.read()
            r_rb = subprocess.run(["bash", sb["script"], "--yes"],
                                  env=sb["env"], capture_output=True, text=True)
            self.assertNotEqual(r_rb.returncode, 0)
            self.assertIn("systemctl reboot was rejected", r_rb.stdout + r_rb.stderr)
            self.assertIn("Rollback complete", r_rb.stdout + r_rb.stderr)
            self.assertTrue(os.path.exists(sb["swapfile"]))
            with open(sb["fstab"]) as f:
                self.assertEqual(f.read(), orig_fstab)
            self.assertFalse(os.path.exists(os.path.join(sb["etc_dir"], "whole-disk-experimental")))
            self.assertFalse(os.path.exists(os.path.join(
                sb["systemd_dir"], "systemd-growfs-root.service.d", "99-aurora-whole-disk-defer.conf")))

        # 8. F23: --status reports `unknown (systemd unavailable)` when bus is down for installed unit.
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=False, systemctl_bus_fail=True)
            with open(os.path.join(sb["systemd_dir"], "aurora-j715-whole-disk-auto.service"), "w") as f:
                f.write("[Unit]\n")
            r_st = subprocess.run(["bash", sb["script"], "--status"],
                                  env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_st.returncode, 0, r_st.stderr)
            self.assertIn("unknown (systemd unavailable)", r_st.stdout)

    def test_round3_hardening_reboot_signals_mutex_receipts_fstab_ownership_undersized(self):
        import fcntl

        # 1. R3-15 / #212: Shutdown SIGTERM and SIGHUP delivered during `systemctl reboot`
        #    MUST NOT invoke rollback_on_exit or delete Boot 2 safety drop-ins!
        for sig_name in ("SIGTERM", "SIGHUP"):
            with tempfile.TemporaryDirectory() as d:
                sb = self.make_sandbox(
                    d, with_removed=True, preflight_rc=0, reboot_signal=sig_name)
                r = subprocess.run(["bash", sb["script"], "--yes"],
                                   env=sb["env"], capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, f"{sig_name}: {r.stdout + r.stderr}")
                self.assertNotIn("rolling back", r.stdout + r.stderr)
                self.assertFalse(os.path.exists(sb["swapfile"]))
                self.assertTrue(os.path.isfile(os.path.join(sb["state_dir"], "state.env")))
                self.assertTrue(os.path.isfile(os.path.join(
                    sb["systemd_dir"], "systemd-growfs-root.service.d", "99-aurora-whole-disk-defer.conf")))
                self.assertTrue(os.path.isfile(os.path.join(
                    sb["sysctl_dir"], "99-zz-aurora-whole-disk-no-hung-panic.conf")))
                self.assertTrue(os.path.isfile(os.path.join(
                    sb["system_conf_dir"], "99-zz-aurora-whole-disk-watchdog.conf")))

        # 2. R3-02: --restore-swap-only MUST fail closed when systemctl bus query returns unknown.
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=False, systemctl_bus_fail=True)
            os.unlink(sb["swapfile"])
            r_bus = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_bus.returncode, 1)
            self.assertIn("Could not query systemd ActiveState", r_bus.stderr)
            self.assertFalse(os.path.exists(sb["swapfile"]))

        # 3. R3-03: Embedded finalizer MUST acquire the same flock mutex and refuse when held.
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0)
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            lock_path = sb["state_dir"] + ".lock"
            with open(lock_path, "w") as lf:
                fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                try:
                    r_lk = subprocess.run(["bash", finalizer], env=sb["env"],
                                          capture_output=True, text=True)
                    self.assertEqual(r_lk.returncode, 1)
                    self.assertIn("holds lock", r_lk.stdout + r_lk.stderr)
                finally:
                    fcntl.flock(lf.fileno(), fcntl.LOCK_UN)

        # 4. R3-05 + R3-13: Malformed/sentinel/newline/wrong-UUID/contradictory claimed.json
        #    MUST fail closed uniformly across --dry-run, execute, and --restore-swap-only!
        bad_claims = [
            self._claimed_record(phase="ABSENT"),
            self._claimed_record(phase="claimed\n"),
            {"schema": 1, "phase": "claimed"},  # missing espUUID & removedPartitionUUID
            self._claimed_record(phase="claimed", espUUID="11111111-1111-4111-8111-111111111111"),
            self._claimed_record(phase="root-shrunk"),  # INCOMPLETE_CLAIMED without removed.json
        ]
        for bad_obj in bad_claims:
            with tempfile.TemporaryDirectory() as d:
                sb = self.make_sandbox(d, with_removed=False)
                env_exp = {**sb["env"], "AURORA_AUTO_EXPECTED_ESP_UUID": self.TEST_ESP_UUID}
                with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                    json.dump(bad_obj, f)
                for flag in (["--dry-run"], ["--restore-swap-only"], ["--yes", "--no-reboot"]):
                    r = subprocess.run(["bash", sb["script"], *flag],
                                       env=env_exp, capture_output=True, text=True)
                    self.assertEqual(r.returncode, 1, f"{bad_obj} {flag}: {r.stdout + r.stderr}")

        # 5. R3-06 + R4-11: Leading-whitespace active swap entry alongside a historical comment
        #    tags ONLY Step 3's entry and restores strictly 1 active entry!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0, fstab_indent="   ")
            with open(sb["fstab"], "a") as f:
                f.write(f"# {sb['swapfile']} none swap defaults 0 0\n")
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            with open(sb["fstab"]) as f:
                ft_armed = f.read()
            self.assertIn(f"   # aurora-whole-disk-disabled: {sb['swapfile']} ", ft_armed)
            r_cancel = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                      env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_cancel.returncode, 0, r_cancel.stdout + r_cancel.stderr)
            with open(sb["fstab"]) as f:
                ft_restored = f.read()
            self.assertIn(f"   {sb['swapfile']} none swap", ft_restored)
            # Historical comment MUST remain commented, giving strictly 1 active line!
            self.assertIn(f"# {sb['swapfile']} none swap defaults 0 0", ft_restored)
            active_lines = [
                ln for ln in ft_restored.splitlines()
                if re.match(rf"^\s*{re.escape(sb['swapfile'])}\s", ln)
            ]
            self.assertEqual(len(active_lines), 1, ft_restored)

        # 6. R3-08: Missing /etc/fstab when had_fstab=1 MUST fail restore and keep state.env!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0)
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            os.unlink(sb["fstab"])
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            os.unlink(os.path.join(sb["esp"], "aurora", "whole-disk", "removed.json"))
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="claimed"), f)
            r_b3 = subprocess.run(["bash", finalizer], env=sb["env"],
                                  capture_output=True, text=True)
            self.assertEqual(r_b3.returncode, 1)
            self.assertTrue(os.path.exists(os.path.join(sb["state_dir"], "state.env")))

        # 7. R3-10: --restore-swap-only honors persisted MOVE_WAS_ENABLED=1 & CREATED_EXP_FLAG=0!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(
                d, with_removed=True, preflight_rc=0, move_initially_enabled=True)
            exp_flag = os.path.join(sb["etc_dir"], "whole-disk-experimental")
            with open(exp_flag, "w") as f:
                f.write("")
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            r_cancel = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                      env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_cancel.returncode, 0, r_cancel.stdout + r_cancel.stderr)
            # Pre-existing experimental flag and move.service MUST be preserved!
            self.assertTrue(os.path.exists(exp_flag))
            with open(sb["actions_log"]) as f:
                acts = f.read()
            self.assertNotIn("systemctl disable aurora-whole-disk-move.service", acts)
            self.assertIn("systemctl disable aurora-whole-disk-claim.service", acts)

        # 8. R3-12: Unmanaged-swap Boot 3 writes managedSwap:false and idempotent re-run is a no-op!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0, with_swap=False)
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            os.unlink(os.path.join(sb["esp"], "aurora", "whole-disk", "removed.json"))
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="claimed"), f)
            r_b3 = subprocess.run(["bash", finalizer], env=sb["env"],
                                  capture_output=True, text=True)
            self.assertEqual(r_b3.returncode, 0, r_b3.stdout + r_b3.stderr)
            with open(os.path.join(sb["state_dir"], "completed.json")) as f:
                comp = json.load(f)
            self.assertFalse(comp["managedSwap"])
            self.assertFalse(os.path.exists(sb["swapfile"]))
            # Re-running Step 3 must be a clean no-op without creating a 24g swapfile!
            r_idem = subprocess.run(["bash", sb["script"], "--yes"],
                                    env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_idem.returncode, 0, r_idem.stdout + r_idem.stderr)
            self.assertFalse(os.path.exists(sb["swapfile"]))

        # 9. R3-14: Boot 1 Branch A refuses if grow-luks.json exists or grow_result != success!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(
                d, with_removed=True, preflight_rc=0, grow_result="exit-code")
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="root-shrunk"), f)
            r_b1 = subprocess.run(["bash", finalizer], env=sb["env"],
                                  capture_output=True, text=True)
            self.assertEqual(r_b1.returncode, 1)
            with open(sb["actions_log"]) as f:
                self.assertNotIn("systemctl --no-block reboot", f.read())

        # 10. R3-31: Valid SWAPSPACE2-signed but UNDERSIZED swapfile is rejected by
        #     verify_swapfile_valid and leaves /etc/fstab commented!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(
                d, with_removed=True, preflight_rc=2,
                swap_bytes=64 * 1024 * 1024, btrfs_undersized_bytes=4 * 1024 * 1024)
            r_under = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                     env=sb["env"], capture_output=True, text=True)
            self.assertNotEqual(r_under.returncode, 0)
            self.assertIn("failed size/signature verification", r_under.stdout + r_under.stderr)
            self.assertIn("Rollback INCOMPLETE", r_under.stdout + r_under.stderr)
            with open(sb["fstab"]) as f:
                self.assertIn(f"# aurora-whole-disk-disabled: {sb['swapfile']} ", f.read())

        # 11. R3-07: self_cleanup catches completed.json write/mv failure even under `if ! self_cleanup`
        #     and preserves state.env instead of silently reporting success!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0, with_swap=False)
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            os.unlink(os.path.join(sb["esp"], "aurora", "whole-disk", "removed.json"))
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="claimed"), f)
            # Block completed.json atomic rename by placing a non-empty directory there.
            os.makedirs(os.path.join(sb["state_dir"], "completed.json", "blocker"))
            r_b3 = subprocess.run(["bash", finalizer], env=sb["env"],
                                  capture_output=True, text=True)
            self.assertEqual(r_b3.returncode, 1)
            self.assertTrue(os.path.exists(os.path.join(sb["state_dir"], "state.env")))
            self.assertIn("Failed to publish", r_b3.stdout + r_b3.stderr)

        # 12. R4-03: --restore-swap-only refuses PRE_REMOVAL when state.env/overrides show armed state,
        #     AND classify_esp_state fails closed on non-ENOENT lookup errors (e.g. unwritable/unsearchable dir)!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0)
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            os.unlink(os.path.join(sb["esp"], "aurora", "whole-disk", "removed.json"))
            r_pre = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_pre.returncode, 1)
            self.assertIn("PRE_REMOVAL while armed", r_pre.stderr)
            self.assertTrue(os.path.exists(os.path.join(sb["state_dir"], "state.env")))

        # 13. R4-04: Execute mode refuses unrecognized non-swap regular file or symlink at $SWAPFILE
        #     and NEVER deletes it!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0, with_swap=False)
            with open(sb["swapfile"], "wb") as f:
                f.write(b"IMPORTANT_NON_SWAP_DATA")
            r_nonswap = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                       env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_nonswap.returncode, 1)
            self.assertIn("not a valid swapfile", r_nonswap.stdout + r_nonswap.stderr)
            with open(sb["swapfile"], "rb") as f:
                self.assertEqual(f.read(), b"IMPORTANT_NON_SWAP_DATA")

        # 14. R4-15 + R4-24 + R4-25 + R4-28: Privileged --dry-run enforces persisted expected UUIDs;
        #     moved-stub classifies as IN_PROGRESS; counter without newline blocks reboot;
        #     AURORA_AUTO_SKIP_USB_MIRROR=1 prevents writing to USB logs!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0)
            env_nomirror = {**sb["env"], "AURORA_AUTO_SKIP_USB_MIRROR": "1"}
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=env_nomirror, capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            self.assertEqual(os.listdir(os.path.join(sb["usb"], "logs")), [])
            # R4-25: anti-loop counter "1" without trailing newline MUST block Boot 1 reboot!
            with open(os.path.join(sb["state_dir"], "shrunk-reboot-count"), "w") as f:
                f.write("1")
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="root-shrunk"), f)
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            r_cnt = subprocess.run(["bash", finalizer], env=env_nomirror,
                                   capture_output=True, text=True)
            self.assertEqual(r_cnt.returncode, 1)
            self.assertIn("Anti-loop protection triggered", r_cnt.stdout + r_cnt.stderr)
            # R4-24: moved-stub with removed.json classifies as IN_PROGRESS (refused by dry-run).
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="moved-stub"), f)
            r_ms = subprocess.run(["bash", sb["script"], "--dry-run"],
                                  env=env_nomirror, capture_output=True, text=True)
            self.assertEqual(r_ms.returncode, 1)
            self.assertIn("IN_PROGRESS", r_ms.stderr)
            # R4-15: terminal claimed.json for a DIFFERENT removedPartitionUUID fails dry-run!
            os.unlink(os.path.join(sb["esp"], "aurora", "whole-disk", "removed.json"))
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(
                    self._claimed_record(
                        phase="claimed",
                        removedPartitionUUID="AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"),
                    f)
            r_mismatch = subprocess.run(["bash", sb["script"], "--dry-run"],
                                        env=env_nomirror, capture_output=True, text=True)
            self.assertEqual(r_mismatch.returncode, 1)
            self.assertIn("INVALID_CLAIMED", r_mismatch.stderr)

        # 15. R4-16: systemctl is-enabled failure MUST refuse arming before mutating swapfile!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(
                d, with_removed=True, preflight_rc=0, systemctl_bus_fail=True)
            r_bus = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_bus.returncode, 1)
            self.assertIn("Could not determine prior enabled state", r_bus.stdout + r_bus.stderr)
            self.assertTrue(os.path.isfile(sb["swapfile"]))

        # 16. R5-09: Unarmed --restore-swap-only with NO Step-3 state/marker/artifacts MUST be a
        #     clean no-op without creating a 24g swapfile or deleting an unowned experimental flag!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=False, with_swap=False)
            exp_flag = os.path.join(sb["etc_dir"], "whole-disk-experimental")
            with open(exp_flag, "w") as f:
                f.write("")
            r_noop = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                    env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_noop.returncode, 0, r_noop.stdout + r_noop.stderr)
            self.assertFalse(os.path.exists(sb["swapfile"]))
            self.assertTrue(os.path.exists(exp_flag))

        # 17. R5-10: Originally inactive valid swapfile (e.g. noauto in fstab) stays inactive
        #     after Boot 3 restore_swapfile!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0, with_swap=True)
            # Keep valid swapfile and fstab entry, but make it inactive in /proc/swaps.
            with open(sb["swaps"], "w") as f:
                f.write("Filename\tType\tSize\tUsed\tPriority\n")
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            os.unlink(os.path.join(sb["esp"], "aurora", "whole-disk", "removed.json"))
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="claimed"), f)
            r_b3 = subprocess.run(["bash", finalizer], env=sb["env"],
                                  capture_output=True, text=True)
            self.assertEqual(r_b3.returncode, 0, r_b3.stdout + r_b3.stderr)
            self.assertTrue(os.path.isfile(sb["swapfile"]))
            with open(sb["swaps"]) as f:
                self.assertNotIn(sb["swapfile"], f.read())

        # 18. R5-11 + R5-24: Backup fallback onto unterminated fstab line preserves newline
        #     boundary; malformed/overflowing shrunk-reboot-count counters fail closed!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0)
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            # R5-24 + R6-09: malformed "0 0", embedded NUL "0\0", and 64-bit overflow fail closed!
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="root-shrunk"), f)
            for bad_cnt in (b"0 0", b"0\n0", b"0\x00", b"18446744073709551616"):
                with open(os.path.join(sb["state_dir"], "shrunk-reboot-count"), "wb") as f:
                    f.write(bad_cnt)
                r_bad = subprocess.run(["bash", finalizer], env=sb["env"],
                                       capture_output=True, text=True)
                self.assertEqual(r_bad.returncode, 1, bad_cnt)
                self.assertIn("malformed", r_bad.stdout + r_bad.stderr)
            os.unlink(os.path.join(sb["state_dir"], "shrunk-reboot-count"))
            # R5-11: remove tagged swap line and leave fstab WITHOUT trailing newline, then Boot 3!
            with open(sb["fstab"], "wb") as f:
                f.write(b"UUID=1111 / btrfs defaults 0 1")
            os.unlink(os.path.join(sb["esp"], "aurora", "whole-disk", "removed.json"))
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="claimed"), f)
            r_b3 = subprocess.run(["bash", finalizer], env=sb["env"],
                                  capture_output=True, text=True)
            self.assertEqual(r_b3.returncode, 0, r_b3.stdout + r_b3.stderr)
            with open(sb["fstab"]) as f:
                ft = f.read()
            lines = ft.splitlines()
            self.assertEqual(lines[0], "UUID=1111 / btrfs defaults 0 1")
            self.assertTrue(lines[1].startswith(sb["swapfile"] + " "))

        # 19. R6-04 + R7-01: --restore-swap-only during REMOVED with missing state.env MUST
        #     fail closed BEFORE stripping protective overrides OR returning no-op whenever:
        #     (a) surviving drop-in + enabled worker/flag,
        #     (b) zero Step-3 drop-ins but worker/flag armed, OR
        #     (c) systemctl is-enabled query returns failure/unknown!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(
                d, with_removed=True, preflight_rc=0, move_initially_enabled=True)
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            os.unlink(os.path.join(sb["state_dir"], "state.env"))
            r_refuse = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                      env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_refuse.returncode, 1)
            self.assertIn("refusing to strip protective boot overrides", r_refuse.stderr)
            self.assertTrue(os.path.isfile(os.path.join(
                sb["sysctl_dir"], "99-zz-aurora-whole-disk-no-hung-panic.conf")))
            self.assertTrue(os.path.isfile(os.path.join(
                sb["system_conf_dir"], "99-zz-aurora-whole-disk-watchdog.conf")))

        # (b) R7-01: REMOVED + missing state.env + NO Step-3 drop-ins, but move enabled / exp flag present!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(
                d, with_removed=True, preflight_rc=0, move_initially_enabled=True)
            with open(os.path.join(sb["etc_dir"], "whole-disk-experimental"), "w") as f:
                f.write("")
            r_armed_noart = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                           env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_armed_noart.returncode, 1)
            self.assertIn("remain armed or unverifiable", r_armed_noart.stderr)

        # (c) R7-01: REMOVED + missing state.env + surviving drop-in + is-enabled query failure MUST fail closed!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0)
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            os.unlink(os.path.join(sb["state_dir"], "state.env"))
            os.unlink(os.path.join(sb["etc_dir"], "whole-disk-experimental"))
            # Replace systemctl stub so `show` returns inactive, while `is-enabled` fails with bus error!
            sc_path = os.path.join(os.path.dirname(sb["env"]["PATH"].split(":")[0]), "fakebin", "systemctl")
            with open(sc_path, "w") as f:
                f.write("#!/bin/sh\nif [ \"$1\" = show ]; then echo inactive; exit 0; fi\n"
                        "if [ \"$1\" = is-enabled ]; then exit 1; fi\nexit 0\n")
            os.chmod(sc_path, 0o755)
            r_isen = subprocess.run(["bash", sb["script"], "--restore-swap-only"],
                                    env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_isen.returncode, 1)
            self.assertIn("remain armed or unverifiable", r_isen.stderr)
            self.assertTrue(os.path.isfile(os.path.join(
                sb["sysctl_dir"], "99-zz-aurora-whole-disk-no-hung-panic.conf")))

        # 20. R6-05: Retry after transient swapoff failure on originally inactive swapfile
        #     MUST still deactivate the already-active swapfile before clearing state.env!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0, with_swap=True)
            with open(sb["swaps"], "w") as f:
                f.write("Filename\tType\tSize\tUsed\tPriority\n")
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            os.unlink(os.path.join(sb["esp"], "aurora", "whole-disk", "removed.json"))
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="claimed"), f)
            # Simulate attempt 1 having recreated & activated swapfile, then swapoff failed.
            self._write_valid_swap_file(sb["swapfile"], 64 * 1024 * 1024)
            with open(sb["swaps"], "a") as f:
                f.write(f"{sb['swapfile']} file 65536 0 -1\n")
            r_retry = subprocess.run(["bash", finalizer], env=sb["env"],
                                     capture_output=True, text=True)
            self.assertEqual(r_retry.returncode, 0, r_retry.stdout + r_retry.stderr)
            with open(sb["swaps"]) as f:
                self.assertNotIn(sb["swapfile"], f.read())
            self.assertTrue(os.path.isfile(os.path.join(sb["state_dir"], "completed.json")))

        # 21. P2-01 + Round 2 P2-02: Incomplete/malformed terminal claimed.json (missing
        #     claimedPartitionUUID/claimedNode/claimedSize, non-/dev/ node, list/dict layout
        #     that would raise TypeError if unguarded, or colliding UUID) MUST classify cleanly
        #     as INVALID_CLAIMED in both main script and embedded finalizer!
        incomplete_claims = [
            {"schema": 1, "phase": "claimed", "espUUID": self.TEST_ESP_UUID,
             "removedPartitionUUID": self.TEST_REMOVED_UUID},
            self._claimed_record(phase="claimed", claimedSize=0),
            self._claimed_record(phase="claimed", claimedSize=True),
            self._claimed_record(phase="claimed", claimedNode="nvme0n1p6"),
            self._claimed_record(phase="claimed", claimedNode="/."),
            self._claimed_record(phase="claimed", claimedNode="/tmp/x"),
            self._claimed_record(phase="claimed", layout="bogus-layout"),
            self._claimed_record(phase="claimed", layout=[]),
            self._claimed_record(phase="claimed", layout={}),
            self._claimed_record(phase="claimed", claimedPartitionUUID=self.TEST_ESP_UUID),
        ]
        for bad_term in incomplete_claims:
            with tempfile.TemporaryDirectory() as d:
                sb = self.make_sandbox(d, with_removed=False)
                with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                    json.dump(bad_term, f)
                r_dry = subprocess.run(["bash", sb["script"], "--dry-run"],
                                       env=sb["env"], capture_output=True, text=True)
                self.assertEqual(r_dry.returncode, 1, bad_term)
                self.assertIn("INVALID_CLAIMED", r_dry.stderr)
                self.assertNotIn("TypeError", r_dry.stderr)

        # 22. P2-02 + Round 2 P2-03: Unreadable /proc/swaps (0000 OR directory EISDIR) MUST
        #     fail closed in --dry-run, execute, and --restore-swap-only (and report unknown in --status)!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0)
            os.unlink(sb["swaps"])
            os.makedirs(sb["swaps"])
            r_dry_dir = subprocess.run(["bash", sb["script"], "--dry-run"],
                                       env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_dry_dir.returncode, 1)
            self.assertIn("could not inspect active swaps", r_dry_dir.stderr)
            r_exec_dir = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                        env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_exec_dir.returncode, 1)
            self.assertIn("Cannot read", r_exec_dir.stdout + r_exec_dir.stderr)
            self.assertTrue(os.path.isfile(sb["swapfile"]))

        if os.geteuid() != 0:
            with tempfile.TemporaryDirectory() as d:
                sb = self.make_sandbox(d, with_removed=True, preflight_rc=0)
                os.chmod(sb["swaps"], 0o000)
                try:
                    r_st = subprocess.run(["bash", sb["script"], "--status"],
                                          env=sb["env"], capture_output=True, text=True)
                    self.assertEqual(r_st.returncode, 0, r_st.stderr)
                    self.assertIn("unknown (", r_st.stdout)

                    r_dry = subprocess.run(["bash", sb["script"], "--dry-run"],
                                           env=sb["env"], capture_output=True, text=True)
                    self.assertEqual(r_dry.returncode, 1)
                    self.assertIn("could not inspect active swaps", r_dry.stderr)

                    r_exec = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                            env=sb["env"], capture_output=True, text=True)
                    self.assertEqual(r_exec.returncode, 1)
                    self.assertIn("Cannot read", r_exec.stdout + r_exec.stderr)
                    self.assertTrue(os.path.isfile(sb["swapfile"]))
                finally:
                    os.chmod(sb["swaps"], 0o644)

        # 23. P2-03 + Round 2 P2-04 + P3-05:
        #     (a) Failing `sysctl -w kernel.hung_task_panic=0` refuses arming & rolls back!
        #     (b) Boot 1 finalizer refuses reboot into Boot 2 if ANY protective drop-in is
        #         missing, commented out (#ConditionPathExists), or overridden (RuntimeWatchdogSec=30s)!
        #     (c) Dangling symlink at shrunk-reboot-count fails closed in Boot 1 finalizer!
        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0)
            sysctl_stub = os.path.join(os.path.dirname(sb["env"]["PATH"].split(":")[0]), "fakebin", "sysctl")
            with open(sysctl_stub, "w") as f:
                f.write(
                    f"#!{sys.executable}\nimport sys\nargs=sys.argv[1:]\n"
                    "if args==['-n','kernel.hung_task_panic']: print('1'); sys.exit(0)\n"
                    "if len(args)==2 and args[0]=='-w': sys.exit(1)\n"
                    "sys.exit(0)\n"
                )
            os.chmod(sysctl_stub, 0o755)
            r_sc = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                  env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_sc.returncode, 1)
            self.assertIn("Failed to apply live sysctl -w kernel.hung_task_panic=0", r_sc.stdout + r_sc.stderr)
            self.assertTrue(os.path.isfile(sb["swapfile"]))

        with tempfile.TemporaryDirectory() as d:
            sb = self.make_sandbox(d, with_removed=True, preflight_rc=0)
            r_arm = subprocess.run(["bash", sb["script"], "--yes", "--no-reboot"],
                                   env=sb["env"], capture_output=True, text=True)
            self.assertEqual(r_arm.returncode, 0, r_arm.stdout + r_arm.stderr)
            finalizer = os.path.join(sb["sbin_dir"], "aurora-j715-whole-disk-auto.sh")
            with open(os.path.join(sb["esp"], "aurora", "whole-disk", "claimed.json"), "w") as f:
                json.dump(self._claimed_record(phase="root-shrunk"), f)
            # Round 2 P2-04: Overridden watchdog drop-in (trailing RuntimeWatchdogSec=30s) MUST refuse!
            wd_dropin = os.path.join(sb["system_conf_dir"], "99-zz-aurora-whole-disk-watchdog.conf")
            with open(wd_dropin, "w") as f:
                f.write("[Manager]\nRuntimeWatchdogSec=0\nRuntimeWatchdogSec=30s\n")
            r_ovr = subprocess.run(["bash", finalizer], env=sb["env"],
                                   capture_output=True, text=True)
            self.assertEqual(r_ovr.returncode, 1)
            self.assertIn("Protective Boot 2 drop-in", r_ovr.stdout + r_ovr.stderr)
            # Round 2 P2-04: Commented-out growfs drop-in MUST refuse!
            with open(wd_dropin, "w") as f:
                f.write("[Manager]\nRuntimeWatchdogSec=0\n")
            growfs_root = os.path.join(
                sb["systemd_dir"], "systemd-growfs-root.service.d", "99-aurora-whole-disk-defer.conf")
            with open(growfs_root, "w") as f:
                f.write(f"[Unit]\n#ConditionPathExists=!{sb['state_dir']}/state.env\n")
            r_cmt = subprocess.run(["bash", finalizer], env=sb["env"],
                                   capture_output=True, text=True)
            self.assertEqual(r_cmt.returncode, 1)
            self.assertIn("Protective Boot 2 drop-in", r_cmt.stdout + r_cmt.stderr)
            # Restore growfs drop-in, remove watchdog drop-in -> MUST refuse!
            with open(growfs_root, "w") as f:
                f.write(f"[Unit]\nConditionPathExists=!{sb['state_dir']}/state.env\n")
            os.unlink(wd_dropin)
            r_nodrop = subprocess.run(["bash", finalizer], env=sb["env"],
                                      capture_output=True, text=True)
            self.assertEqual(r_nodrop.returncode, 1)
            self.assertIn("Protective Boot 2 drop-in", r_nodrop.stdout + r_nodrop.stderr)
            with open(sb["actions_log"]) as f:
                self.assertNotIn("systemctl --no-block reboot", f.read())

            # Restore watchdog drop-in, remove nodiscard drop-in -> MUST refuse!
            with open(wd_dropin, "w") as f:
                f.write("[Manager]\nRuntimeWatchdogSec=0\n")
            nd_dropin = os.path.join(
                sb["systemd_dir"], "aurora-whole-disk-move.service.d", "99-zz-aurora-whole-disk-nodiscard.conf")
            os.unlink(nd_dropin)
            r_nond = subprocess.run(["bash", finalizer], env=sb["env"],
                                    capture_output=True, text=True)
            self.assertEqual(r_nond.returncode, 1)
            self.assertIn("Protective Boot 2 drop-in", r_nond.stdout + r_nond.stderr)
            with open(nd_dropin, "w") as f:
                f.write(
                    "[Service]\n"
                    "ExecStartPre=/usr/bin/mount -o remount,nodiscard /\n"
                    "ExecStartPre=/usr/bin/sync\n"
                    "ExecStopPost=-/usr/bin/mount -o remount,discard=async /\n"
                )
            # Place dangling symlink at shrunk-reboot-count -> MUST refuse!
            os.symlink("/nonexistent/target", os.path.join(sb["state_dir"], "shrunk-reboot-count"))
            r_sym = subprocess.run(["bash", finalizer], env=sb["env"],
                                   capture_output=True, text=True)
            self.assertEqual(r_sym.returncode, 1)
            self.assertIn("not a regular file", r_sym.stdout + r_sym.stderr)
            with open(sb["actions_log"]) as f:
                self.assertNotIn("systemctl --no-block reboot", f.read())


if __name__ == "__main__":
    unittest.main()
