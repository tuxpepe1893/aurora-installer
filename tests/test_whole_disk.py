# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""aurora-whole-disk on disk images: unprivileged (a GPT in a regular file
with synthetic APFS containers). The loop-device run with a real btrfs root
is tools/whole-disk/image-test.sh."""
import contextlib
import io
import json
import os
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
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
                self.assertEqual(wd.holds_macos(wd.container_info(image)), not marked)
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
            with self.assertRaisesRegex(wd.Refusal, "Allocation exceeds this by 1 byte"):
                wd.check_removal_space(gpt, self.chosen, layout, "/fixture")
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

        def edit(disk, gpt, ops):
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
            def copy(src, dst, size):
                self.assertEqual(node, "/dev/d")
                self.assertTrue(write)
                self.copies.append((src, dst, size))
                return "verified"

            return types.SimpleNamespace(copy=copy, sha256=lambda off, size: "verified",
                                         close=lambda: None)

        patches = mock.patch.multiple(
            wd, read_chosen=lambda path: fixture.chosen, read_gpt=lambda disk: self.gpt,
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
            geometry.assert_called_once_with("/dev/d", self.gpt["parts"][2])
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
        with mock.patch.object(wd, "cmd_initramfs", side_effect=wd.NotReady("not visible")), \
                contextlib.redirect_stderr(err):
            self.assertEqual(wd.main(["initramfs"]), 5)
        self.assertIn("not visible", err.getvalue())

    def hook_script(self, root, fake):
        counter = os.path.join(root, "calls")
        run_dir = os.path.join(root, "run")
        module = os.path.join(HERE, "..", "tools", "whole-disk", "dracut",
                              "90aurora-whole-disk", "aurora-whole-disk-initramfs.sh")
        with open(module) as f:
            script = f.read()
        script = script.replace("/usr/bin/aurora-whole-disk", fake)
        script = script.replace("/run/aurora-whole-disk", run_dir)
        script = script.replace("/proc/device-tree/chosen", os.path.join(root, "chosen"))
        script = script.replace("/dev/kmsg", "/dev/null")
        hook = os.path.join(root, "hook.sh")
        with open(hook, "w") as f:
            f.write('die() { echo HOOK_DIED >&2; exit 1; }\n' + script)
        return hook, counter, run_dir, dict(os.environ, COUNTER=counter)

    def run_hook(self, hook, env):
        result = subprocess.run(["bash", hook], env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_hook_failed_attempt_clears_stamp_and_does_not_repeat(self):
        with tempfile.TemporaryDirectory() as root:
            fake = os.path.join(root, "aurora-whole-disk")
            with open(fake, "w") as f:
                f.write("""#!/bin/bash
count=0
[[ -f $COUNTER ]] && count=$(cat "$COUNTER")
count=$((count + 1))
printf '%s\n' "$count" > "$COUNTER"
exit 2
""")
            os.chmod(fake, 0o755)
            hook, counter, run_dir, env = self.hook_script(root, fake)
            for _ in range(2):
                self.run_hook(hook, env)
            with open(counter) as f:
                self.assertEqual(f.read().strip(), "1")
            self.assertFalse(os.path.exists(os.path.join(run_dir, "initramfs-attempted")))
            self.assertTrue(os.path.exists(os.path.join(run_dir, "initramfs-hook-ran")))
            self.assertFalse(os.path.exists(os.path.join(run_dir, "initramfs-ran")))

    def test_hook_retries_at_pre_mount_until_the_esp_is_found(self):
        with tempfile.TemporaryDirectory() as root:
            fake = os.path.join(root, "aurora-whole-disk")
            with open(fake, "w") as f:
                f.write("""#!/bin/bash
count=0
[[ -f $COUNTER ]] && count=$(cat "$COUNTER")
count=$((count + 1))
printf '%s\n' "$count" > "$COUNTER"
if (( count == 1 )); then
  exit 5
fi
exit 2
""")
            os.chmod(fake, 0o755)
            hook, counter, run_dir, env = self.hook_script(root, fake)
            for _ in range(3):
                self.run_hook(hook, env)
            with open(counter) as f:
                self.assertEqual(f.read().strip(), "2")
            self.assertFalse(os.path.exists(os.path.join(run_dir, "initramfs-attempted")))
            self.assertTrue(os.path.exists(os.path.join(run_dir, "initramfs-hook-ran")))
            self.assertFalse(os.path.exists(os.path.join(run_dir, "initramfs-ran")))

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

        with mock.patch.object(wd, "Direct", side_effect=mismatching_root):
            rc, message = self.run_initramfs()
        self.assertEqual(rc, 4, message)
        self.assertIn(f"{self.root['node']} doesn't read as the copy after the switch", message)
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
        self.assertEqual(rc, 2, message)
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


class RawGpt(unittest.TestCase):
    """The tool's own GPT editor on an image file (both sector sizes): only
    the planned fields change, every other byte of every entry (attribute
    bits 3-47 too) stays, in both copies."""

    def make(self, sector):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir)
        self.img = os.path.join(self.dir, "disk.img")
        with open(self.img, "wb") as f:
            f.truncate(15 << 30)
        subprocess.run(["sfdisk", "--quiet", "--sector-size", str(sector), self.img],
                       input=fx.sfdisk_script(sector), text=True, check=True)
        self.ss = sector
        t = json.loads(subprocess.run(["sfdisk", "--json", "--sector-size", str(sector), self.img],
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
                v = subprocess.run(["sfdisk", "--verify", "--sector-size", str(sector),
                                    self.img], capture_output=True, text=True)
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
        with self.assertRaisesRegex(wd.Refusal, "temporarily disabled: see issue #423"):
            wd.require_enabled()
        for argv in (["plan"], ["move", "--dry-run"], ["claim", "--dry-run"], ["initramfs"],
                     ["thaw"]):
            err = io.StringIO()
            with self.subTest(argv=argv), contextlib.redirect_stderr(err):
                rc = wd.main(argv)
            self.assertEqual(rc, 2)
            self.assertIn("temporarily disabled: see issue #423", err.getvalue())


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
            freeze.assert_called_once_with(a.root)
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


if __name__ == "__main__":
    unittest.main()
