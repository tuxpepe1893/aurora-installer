# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""aurora-restore: catalog parsing, plans on disk images, and the generated
Recovery script run against stand-ins for diskutil, curl and installer."""
import contextlib
import io
import json
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "tools", "restore"))
sys.path.insert(0, os.path.join(HERE, "..", "tools", "whole-disk"))
sys.path.insert(0, os.path.join(HERE, "..", "asahi_firmware"))
import apfs_ro  # noqa: E402
import aurora_restore as ar  # noqa: E402
import aurora_whole_disk as wd  # noqa: E402
import whole_disk_fixtures as fx  # noqa: E402

GIB, MIB = 1 << 30, 1 << 20


def dist(version, build, devices, title="macOS Test"):
    ids = ", ".join(f"'{d}'" for d in devices)
    return textwrap.dedent(f"""\
        <?xml version="1.0" encoding="utf-8"?>
        <installer-gui-script minSpecVersion="2">
            <title>{title}</title>
            <auxinfo><dict>
                <key>BUILD</key>
                <string>{build}</string>
                <key>VERSION</key>
                <string>{version}</string>
            </dict></auxinfo>
            <script>
            var supportedDeviceIDs = [{ids}];
            </script>
        </installer-gui-script>
        """)


def catalog(products):
    """products: [(id, version, build, devices, size)] -> (catalog bytes, get)."""
    files, cat = {}, {"Products": {}}
    for pid, version, build, devices, size in products:
        base = f"https://swcdn.example/{pid}"
        cat["Products"][pid] = {
            "Packages": [{"URL": f"{base}/InstallInfo.plist", "Size": 1},
                         {"URL": f"{base}/InstallAssistant.pkg", "Size": size}],
            "Distributions": {"English": f"{base}/{pid}.English.dist"},
        }
        files[f"{base}/{pid}.English.dist"] = dist(version, build, devices).encode()
    cat["Products"]["update-only"] = {"Packages": [{"URL": "https://x/Update.pkg", "Size": 3}]}
    return plistlib.dumps(cat), files.__getitem__


PRODUCTS = [("p1", "15.8.2", "24H232", ["J314sAP", "J413AP"], 15 * 10**9),
            ("p2", "15.8.3", "24H241", ["J314sAP", "J413AP"], 15 * 10**9),
            ("p3", "26.7.3", "25G342", ["J314sAP", "J700AP"], 18 * 10**9),
            ("p4", "27.2.1", "26B131", ["J314sAP", "J700AP"], 17 * 10**9),
            ("p5", "27.2.1", "26B8132", ["J616cAP"], 17 * 10**9)]


class Catalog(unittest.TestCase):
    def setUp(self):
        data, get = catalog(PRODUCTS)
        self.installers = ar.parse_catalog(data, get)

    def test_parse(self):
        self.assertEqual([i["build"] for i in self.installers],
                         ["24H232", "24H241", "25G342", "26B131", "26B8132"])
        i = self.installers[3]
        self.assertEqual((i["version"], i["size"], i["devices"]),
                         ("27.2.1", 17 * 10**9, ["J314sAP", "J700AP"]))
        self.assertTrue(i["url"].endswith("/InstallAssistant.pkg"))

    def test_offered_newest_per_major_for_board(self):
        got = [i["build"] for i in ar.offered(self.installers, "J314sAP")]
        self.assertEqual(got, ["24H241", "25G342", "26B131"])
        self.assertEqual([i["build"] for i in ar.offered(self.installers, "j700ap")],
                         ["25G342", "26B131"])
        self.assertEqual(len(ar.offered(self.installers, "J314sAP", everything=True)), 4)
        self.assertEqual(ar.offered(self.installers, "J999AP"), [])

    def test_pick(self):
        self.assertEqual(ar.pick(self.installers, "J314sAP", "27.2.1")["build"], "26B131")
        self.assertEqual(ar.pick(self.installers, "J314sAP", "15")["build"], "24H241")
        self.assertEqual(ar.pick(self.installers, "J616cAP", "26B8132")["build"], "26B8132")
        self.assertFalse(ar.pick(self.installers, "J314sAP", "15.8.2")["current"])
        self.assertTrue(ar.pick(self.installers, "J314sAP", "26")["current"])
        with self.assertRaises(ar.Refusal):
            ar.pick(self.installers, "J700AP", "15.8.3")

    def test_needed_bytes(self):
        self.assertEqual(ar.needed_bytes({"size": 17 * 10**9}) % GIB, 0)
        self.assertGreaterEqual(ar.needed_bytes({"size": 17 * 10**9}), 69 * 10**9)


class Board(unittest.TestCase):
    def test_board_from_compatible(self):
        with tempfile.TemporaryDirectory() as d:
            for compat, want in ((b"apple,j314s\0apple,t6000\0apple,arm-platform\0", "J314sAP"),
                                 (b"apple,j700\0apple,t8140\0", "J700AP")):
                with open(os.path.join(d, "compatible"), "wb") as f:
                    f.write(compat)
                self.assertEqual(ar.read_board(d), want)
            with open(os.path.join(d, "compatible"), "wb") as f:
                f.write(b"qemu,virt\0")
            with self.assertRaises(ar.Refusal):
                ar.read_board(d)
            os.unlink(os.path.join(d, "compatible"))
            with self.assertRaises(ar.Refusal):
                ar.read_board(d)


class Slice:
    def __init__(self, path, start):
        self.path, self.start = path, start

    def pread(self, n, off):
        with open(self.path, "rb") as f:
            f.seek(self.start + off)
            return f.read(n)


SMALL = {"version": "27.2.1", "build": "26B131", "title": "macOS Test", "product": "p4",
         "url": "https://swcdn.example/p4/InstallAssistant.pkg", "size": 512 * MIB}


def sfdisk_script(layout):
    """Like fx.sfdisk_script, but an entry with type None is left free."""
    per = MIB // 512
    lines, at = ["label: gpt"], per
    for name, ptype, mib in layout:
        if ptype:
            lines.append(f"start={at}, size={mib * per}, type={ptype}, name=\"{name}\"")
        at += mib * per
    return "\n".join(lines) + "\n"


class DiskImage(unittest.TestCase):
    """A real GPT in an image file, with synthetic Apple containers."""

    def make(self, layout=fx.LAYOUT, contents=fx.CONTENTS):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir)
        self.img = os.path.join(self.dir, "disk.img")
        total = sum(m for _, _, m in layout) + 2
        with open(self.img, "wb") as f:
            f.truncate(total * MIB)
        subprocess.run(["sfdisk", "--quiet", self.img], input=sfdisk_script(layout),
                       text=True, check=True)
        self.gpt = wd.read_gpt(self.img)
        self.byname = {p["name"]: p for p in self.gpt["parts"]}
        with open(self.img, "r+b") as f:
            for name, vols in contents.items():
                f.seek(self.byname[name]["start"])
                f.write(fx.container(vols))
        self.chosen = {"esp": self.byname["esp"]["uuid"], "group": fx.STUB_GROUP.upper(),
                       "system_fw": "26.6.2", "os_fw": "13.5", "iboot1": "mBoot"}
        self.layout = wd.classify(self.gpt, self.chosen, self.inspect)

    def inspect(self, node):
        p = next(p for p in self.gpt["parts"] if p["node"] == node)
        c = apfs_ro.Container(Slice(self.img, p["start"]))
        return [{"name": v.name, "role": v.role, "group": v.group.upper(),
                 "encrypted": v.encrypted} for v in c.volumes()]

    def setUp(self):
        self.saved = ar.MACOS_ROOM, ar.LINUX_MARGIN
        ar.MACOS_ROOM, ar.LINUX_MARGIN = 1 * GIB, 256 * MIB
        self.addCleanup(lambda: setattr(ar, "MACOS_ROOM", self.saved[0]))
        self.addCleanup(lambda: setattr(ar, "LINUX_MARGIN", self.saved[1]))

    def mounts(self, node):
        return {self.byname["boot"]["node"]: ["/boot"],
                self.byname["esp"]["node"]: ["/boot/efi"],
                self.byname["root"]["node"]: ["/", "/home"]}.get(node, [])

    FSTAB = {"/", "/home", "/boot", "/boot/efi"}

    def plan(self, mode, owner={"account": "aurora"}, **kw):
        kw.setdefault("min_size", 1 * GIB)
        kw.setdefault("root_devs", [self.byname["root"]["node"]])
        kw.setdefault("mounts", self.mounts)
        kw.setdefault("fstab", self.FSTAB)
        return ar.make_plan(SMALL, "J314sAP", self.chosen, self.gpt, self.layout, mode, owner,
                            **kw)


@unittest.skipUnless(shutil.which("sfdisk"), "needs sfdisk")
class Plans(DiskImage):

    def test_alongside_shrinks_root_before_system_recovery(self):
        self.make()
        p = self.plan("alongside")
        need = ar.needed_bytes(SMALL)
        root = self.byname["root"]
        self.assertEqual(p["shrink"]["node"], root["node"])
        self.assertEqual(p["shrink"]["to"], root["size"] - need)
        self.assertEqual(p["gap"], {"start": root["start"] + root["size"] - need, "size": need})
        self.assertEqual(p["predecessor"]["uuid"], root["uuid"])
        self.assertEqual(p["predecessor"]["size"], root["size"] - need)
        after = {q["uuid"]: q["size"] for q in p["partitions"]}
        self.assertEqual(after[root["uuid"]], root["size"] - need)
        self.assertEqual(p["containerBytes"], need)
        self.assertEqual(p["label"], "macOS 27.2.1")
        text = ar.plan_text(p)
        self.assertIn("Shrink the btrfs root", text)
        self.assertIn("Apple System Recovery", text)
        self.assertNotIn("DELETE", text)
        self.assertEqual(ar.phrase(p), "install macOS 27.2.1 alongside Aurora")

    def test_alongside_uses_existing_free_space_without_shrinking(self):
        self.make(fx.LAYOUT[:-1] + [("gap", None, 3072), fx.LAYOUT[-1]])
        p = self.plan("alongside")
        self.assertIsNone(p["shrink"])
        self.assertEqual(p["gap"]["start"], self.byname["root"]["start"] + self.byname["root"]["size"])
        self.assertEqual(p["gap"]["size"], 3072 * MIB)
        self.assertIn("already has the free space", ar.plan_text(p))

    def test_apply_cannot_reserve_a_gap_already_due_to_the_root(self):
        layout = [("gap", None, 3072) if row[0] == "macos" else row for row in fx.LAYOUT]
        self.make(layout, {k: v for k, v in fx.CONTENTS.items() if k != "macos"})
        plan = self.plan("alongside")
        self.assertIsNone(plan["shrink"])
        self.assertEqual(plan["predecessor"]["uuid"], self.byname["isc"]["uuid"])
        record = {"schema": 1, "phase": "removed", "espUUID": self.chosen["esp"],
                  "installationStoreUUID": self.byname["stub"]["uuid"],
                  "removedPartitionUUID": "00000000-0000-4000-8000-000000000002",
                  "freeOffset": plan["gap"]["start"], "freeSize": plan["gap"]["size"]}
        wd.write_atomic(os.path.join(self.dir, wd.RECORD), record)
        with mock.patch.object(ar, "build", return_value=(self.chosen, plan)), \
                contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(ar.main(["--esp", self.dir, "apply", "27", "--yes"]), 2)
        self.assertFalse(os.path.exists(os.path.join(self.dir, ar.REQUEST_DIR)))
        self.assertEqual(wd.read_record(os.path.join(self.dir, wd.RECORD)), record)

    def test_alongside_refusals(self):
        self.make()
        with self.assertRaisesRegex(ar.Refusal, "Linux needs at least"):
            self.plan("alongside", min_size=3 * GIB)
        with self.assertRaisesRegex(ar.Refusal, "spans 2 partitions"):
            self.plan("alongside", root_devs=["/dev/a", "/dev/b"])
        with self.assertRaisesRegex(ar.Refusal, "less than"):
            self.plan("alongside", size=GIB)
        with self.assertRaisesRegex(ar.Refusal, "isn't followed by Apple's System Recovery"):
            self.plan("alongside", root_devs=[self.byname["boot"]["node"]])

    def test_no_owner_and_no_macos_refuses(self):
        layout = [x for x in fx.LAYOUT if x[0] != "macos"]
        contents = {k: v for k, v in fx.CONTENTS.items() if k != "macos"}
        self.make(layout, contents)
        with self.assertRaisesRegex(ar.Refusal, "dfu-help"):
            self.plan("alongside", owner={"account": None})
        p = self.plan("alongside", owner={"account": "aurora"})
        self.assertIsNone(p["macos"])
        self.assertEqual(p["owner"], "aurora")

    def test_replace_deletes_linux_partitions_in_recovery(self):
        self.make()
        p = self.plan("replace")
        names = {q["uuid"]: n for n, q in self.byname.items()}
        self.assertEqual([names[d["uuid"]] for d in p["delete"]], ["boot", "root", "esp"])
        stub = self.byname["stub"]
        self.assertEqual(p["predecessor"]["uuid"], stub["uuid"])
        self.assertEqual(p["gap"]["start"], stub["start"] + stub["size"])
        self.assertEqual(p["gap"]["size"], (512 + 1024 + 4096) * MIB)
        self.assertIsNone(p["shrink"])
        text = ar.plan_text(p)
        self.assertIn("DELETE Aurora's Linux partitions", text)
        self.assertEqual(ar.phrase(p), "replace Aurora with macOS 27.2.1")
        ar.MACOS_ROOM = 6 * GIB
        with self.assertRaisesRegex(ar.Refusal, "needs more"):
            self.plan("replace")

    def test_native_reinstall_route_named_when_the_major_matches(self):
        self.make()
        routes = ar.native_routes(self.chosen)
        self.assertEqual([(r["name"], r["major"]) for r in routes],
                         [("Aurora's Recovery", 13), ("System Recovery", 26)])
        self.assertNotIn("WITHOUT THE SCRIPT", ar.plan_text(self.plan("alongside")))
        tahoe = dict(SMALL, version="26.7.3", build="25G342")
        p = ar.make_plan(tahoe, "J314sAP", self.chosen, self.gpt, self.layout, "replace",
                         {"account": "aurora"}, root_devs=[self.byname["root"]["node"]],
                         mounts=self.mounts, fstab=self.FSTAB)
        text = ar.plan_text(p)
        self.assertIn("WITHOUT THE SCRIPT", text)
        self.assertIn("System Recovery (26.6.2)", text)
        self.assertNotIn("Aurora's Recovery (13.5): ", text)
        self.assertIn("UNPROVEN: macOS 26.7.3 is newer than Aurora's Recovery (13.5)", text)
        self.assertIn('/Volumes/macOS 26.7.3/.aurora-restore/restore.sh', text)
        self.assertEqual(ar.native_routes({"os_fw": None, "system_fw": "garbage"}), [])
        old = dict(self.chosen, os_fw="27.2")
        p = ar.make_plan(tahoe, "J314sAP", old, self.gpt, self.layout, "replace",
                         {"account": "aurora"}, root_devs=[self.byname["root"]["node"]],
                         mounts=self.mounts, fstab=self.FSTAB)
        self.assertIn("UNPROVEN: macOS 26.7.3 is older than Aurora's Recovery (27.2)",
                      ar.plan_text(p))

    def test_replace_never_takes_another_systems_partition(self):
        linux = fx.LAYOUT[4][1]
        # Another system's Linux partition between Aurora's /boot and root: refused.
        self.make(fx.LAYOUT[:5] + [("other", linux, 512)] + fx.LAYOUT[5:])
        with self.assertRaisesRegex(ar.Refusal, "isn't this installation's"):
            self.plan("replace")
        # The same partition after Aurora's root: kept, and not in the delete list.
        self.make(fx.LAYOUT[:6] + [("other", linux, 512)] + fx.LAYOUT[6:])
        p = self.plan("replace")
        other = self.byname["other"]["uuid"]
        self.assertNotIn(other, [d["uuid"] for d in p["delete"]])
        self.assertEqual(p["gap"]["start"] + p["gap"]["size"], self.byname["other"]["start"])

    def test_replace_refuses_a_linux_partition_mounted_outside_fstab(self):
        linux = fx.LAYOUT[4][1]
        self.make(fx.LAYOUT[:6] + [("other", linux, 512)] + fx.LAYOUT[6:])
        other = self.byname["other"]["node"]

        def at_mnt(node):
            return ["/mnt"] if node == other else self.mounts(node)

        with self.assertRaisesRegex(ar.Refusal, f"{other} .* mounted at /mnt but isn't in"):
            self.plan("replace", mounts=at_mnt)
        # Listed in this system's fstab (a /srv it mounts): it is this installation's.
        p = self.plan("replace", mounts=lambda n: ["/srv"] if n == other else self.mounts(n),
                      fstab=self.FSTAB | {"/srv"})
        self.assertIn(self.byname["other"]["uuid"], [d["uuid"] for d in p["delete"]])
        # Unmounted: kept, as before.
        p = self.plan("replace")
        self.assertNotIn(self.byname["other"]["uuid"], [d["uuid"] for d in p["delete"]])

    def test_alongside_ignores_free_space_after_system_recovery_or_a_foreign_partition(self):
        # Free space only after System Recovery: not used; the root is shrunk instead.
        self.make(fx.LAYOUT + [("tail", None, 4096)])
        p = self.plan("alongside")
        self.assertIsNotNone(p["shrink"])
        self.assertLess(p["gap"]["start"], self.byname["recovery"]["start"])
        # Free space after another system's (unmounted, not in fstab) partition: not used.
        linux = fx.LAYOUT[4][1]
        self.make(fx.LAYOUT[:6] + [("other", linux, 512), ("gap", None, 3072)] + fx.LAYOUT[6:])
        with self.assertRaisesRegex(ar.Refusal, "isn't followed by Apple's System Recovery"):
            self.plan("alongside")

    def test_replace_explains_the_startup_container_left_behind(self):
        self.make()
        text = ar.plan_text(self.plan("replace"))
        self.assertIn("Aurora's startup container (its boot stub and Aurora's Recovery): it stays",
                      text)
        self.assertIn("deleteContainer", text)
        text = ar.plan_text(self.plan("alongside"))
        self.assertIn("Aurora's startup container (its boot stub and Aurora's Recovery)\n", text)
        self.assertNotIn("deleteContainer", text)

    def test_owner_not_finalized_and_no_macos_refuses(self):
        layout = [x for x in fx.LAYOUT if x[0] != "macos"]
        contents = {k: v for k, v in fx.CONTENTS.items() if k != "macos"}
        self.make(layout, contents)
        with self.assertRaisesRegex(ar.Refusal, "can't approve .* not authorized"):
            self.plan("alongside", owner={"account": "aurora", "problem": "not authorized yet"})

    def test_a_volume_name_with_a_line_break_is_refused(self):
        # The System volume's name comes from the APFS superblock as is.
        name = 'Macintosh HD\nPLAN\ntouch /tmp/aurora-restore-injected\ncat <<\'PLAN\''
        contents = dict(fx.CONTENTS, macos=[(name,) + v[1:] if v[1] == "System" else v
                                            for v in fx.MAC_VOLUMES])
        self.make(contents=contents)
        self.assertEqual(self.layout["macos"] and wd.system_name(self.layout["macos"]), name)
        for mode in ("alongside", "replace"):
            with self.assertRaisesRegex(ar.Refusal, "control character"):
                self.plan(mode)

    def test_digest_tracks_the_disk(self):
        self.make()
        a, b = self.plan("alongside"), self.plan("alongside")
        self.assertEqual(a["digest"], b["digest"])
        self.gpt["parts"][3]["size"] -= MIB
        self.assertNotEqual(self.plan("alongside")["digest"], a["digest"])


class ScriptValues(unittest.TestCase):
    """Disk- and catalog-derived text in restore.sh: a control character is
    refused before the script is written, and anything else is only printed,
    never run (the plan is printed from single-quoted words, not a heredoc)."""

    SHELL_TEXT = ['$(touch "$OUT/pwned")', '`touch "$OUT/pwned"`', "x'; touch \"$OUT/pwned\"; '",
                  'x"; touch "$OUT/pwned"; "', "PLAN", "\\'PLAN\\'", "a\\\\", "--check"]
    LINE_BREAKS = ['Macintosh HD\nPLAN\necho INJECTED-AS-$(id -un) > "$OUT/pwned"\ncat <<\'PLAN\'',
                   "Mac\rintosh", "Mac\x00HD", "Mac\x1b[2JHD", "Mac\tHD", "Mac\x7fHD"]

    def test_without_macos_the_steps_name_system_recovery(self):
        self.assertIn("choose Options", ar.enter_recovery(self.plan()))
        steps = ar.enter_recovery(self.plan(macos=None))
        self.assertIn("System Recovery", steps)
        self.assertIn("Never choose Erase Mac", steps)
        self.assertNotIn("choose Options", steps)

    def test_no_variable_is_followed_by_a_non_ascii_character(self):
        """Recovery's bash 3.2 takes the first byte of “ or ” after $NAME as
        part of the name, and `set -u` then stops the script."""
        for mode in ("alongside", "replace"):
            script = ar.recovery_script(self.plan(mode))
            self.assertEqual(re.findall(r"\$[A-Za-z_][A-Za-z_0-9]*[^\x00-\x7f]", script), [])

    def plan(self, mode="alongside", **over):
        """The reproducer's plan: an empty partition list, so the stand-in
        diskutil passes every check and the script reaches the plan."""
        espu = "E5E5E5E5-0000-4000-8000-000000000001"
        plan = {"mode": mode, "board": "J473AP",
                "installer": {"title": "macOS", "version": "27.2", "build": "26B123",
                              "url": "https://swcdn.apple.com/x/InstallAssistant.pkg",
                              "size": 1, "product": "p"},
                "disk": "/dev/nvme0n1", "espUUID": espu, "label": "macOS 27.2",
                "owner": None,
                "predecessor": {"node": "n", "uuid": "0FFFFFFF-0000-4000-8000-000000000002",
                                "start": 0, "size": 1},
                "gap": {"start": 1, "size": 1}, "containerBytes": 1, "partitions": [],
                "delete": [], "macos": "Macintosh HD", "shrink": None, "routes": [],
                "own": None}
        if mode == "replace":  # already deleted by "an earlier run": diskutil info fails
            plan["delete"] = [{"node": "/dev/nvme0n1p5", "uuid": espu, "type": wd.EFI,
                               "start": 1, "size": 1, "mounts": ["/boot/efi"]}]
            plan["partitions"] = [{k: v for k, v in plan["delete"][0].items() if k != "mounts"}]
        for path, value in over.items():
            *keys, last = path.split(".")
            d = plan
            for k in keys:
                d = d[int(k)] if isinstance(d, list) else d[k]
            d[last] = value
        plan["digest"] = ar.digest(plan)
        return plan

    def run_check(self, plan):
        """`bash -n`, then `sh restore.sh --check` with stand-ins for diskutil
        and curl, as the reproducer does. Returns its output."""
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d)
        ram = f"/tmp/aurora-restore-{plan['digest']}.sh"  # the script's copy of itself
        self.addCleanup(lambda: os.path.exists(ram) and os.unlink(ram))
        bindir = os.path.join(d, "bin")
        os.mkdir(bindir)
        for name, rc in (("diskutil", 1), ("curl", 0)):
            with open(os.path.join(bindir, name), "w") as f:
                f.write(f"#!/bin/sh\nexit {rc}\n")
            os.chmod(os.path.join(bindir, name), 0o755)
        script = os.path.join(d, "restore.sh")
        with open(script, "w") as f:
            f.write(ar.recovery_script(plan))
        for sh in ("sh", "bash"):
            if shutil.which(sh):
                subprocess.run([sh, "-n", script], check=True)
        env = dict(os.environ, PATH=bindir + ":/usr/bin:/bin", OUT=d)
        p = subprocess.run(["sh", script, "--check"], capture_output=True, text=True, env=env,
                           timeout=30)
        self.assertFalse(os.path.exists(os.path.join(d, "pwned")), p.stdout + p.stderr)
        self.assertEqual((p.returncode, p.stderr), (0, ""), p.stdout)
        self.assertIn("check passed", p.stdout)
        return p.stdout

    def test_line_breaks_and_control_characters_are_refused(self):
        for value in self.LINE_BREAKS:
            for field in ("macos", "installer.title", "label", "owner", "disk",
                          "predecessor.node", "installer.product"):
                with self.subTest(field=field, value=value):
                    with self.assertRaisesRegex(ar.Refusal, "control character"):
                        ar.recovery_script(self.plan(**{field: value}))
            with self.subTest(field="delete.0.mounts", value=value):
                with self.assertRaisesRegex(ar.Refusal, "control character"):
                    ar.recovery_script(self.plan("replace", **{"delete.0.mounts": [value]}))

    def test_values_written_unquoted_must_match(self):
        for field, value in (("installer.version", "27.2; id"), ("installer.build", "26B$(id)"),
                             ("installer.url", "https://swcdn.apple.com/$(id)/InstallAssistant.pkg"),
                             ("installer.url", "http://swcdn.apple.com/x/InstallAssistant.pkg"),
                             ("installer.size", "1; id"), ("installer.size", True),
                             ("gap.start", -1), ("containerBytes", 1.5),
                             ("espUUID", "E; id"), ("board", "J473AP; id"),
                             ("mode", "alongside; id")):
            with self.subTest(field=field, value=value):
                with self.assertRaises(ar.Refusal):
                    ar.recovery_script(self.plan(**{field: value}))

    def test_shell_text_in_names_is_printed_not_run(self):
        for value in self.SHELL_TEXT:
            for field in ("macos", "installer.title", "owner"):
                with self.subTest(field=field, value=value):
                    self.assertIn(value, self.run_check(self.plan(**{field: value})))
            with self.subTest(field="delete.0.mounts", value=value):
                self.assertIn(value, self.run_check(
                    self.plan("replace", **{"delete.0.mounts": [value]})))

    def test_the_title_is_not_written_into_a_comment(self):
        script = ar.recovery_script(self.plan(**{"installer.title": "macOS `x` $(y)"}))
        self.assertFalse([x for x in script.splitlines()
                          if x.lstrip().startswith("#") and "$(y)" in x])

    def test_plan_lines_cannot_be_ended_by_data(self):
        # Even with the check bypassed, a line break in a value stays text.
        value = self.LINE_BREAKS[0]
        saved = ar.check_plan
        ar.check_plan = lambda plan: None
        self.addCleanup(setattr, ar, "check_plan", saved)
        for field in ("macos", "installer.title"):
            with self.subTest(field=field):
                self.assertIn(value, self.run_check(self.plan(**{field: value})))


FAKE_DISKUTIL = r'''#!/usr/bin/python3 -I
import json, os, plistlib, sys
S = os.environ["FAKE_STATE"]
st = json.load(open(S))
open(st["log"], "a").write(" ".join(sys.argv[1:]) + "\n")
parts = st["parts"]
def find(x):
    for p in parts:
        if x in (p["uuid"], p["id"], p.get("mount")):
            return p
def save():
    json.dump(st, open(S, "w"))
a = sys.argv[1:]
if a[:2] == ["info", "-plist"]:
    p = find(a[2])
    if not p:
        sys.exit(1)
    d = {"DeviceIdentifier": p["id"], "ParentWholeDisk": "disk0",
         "PartitionMapPartitionOffset": p["start"], "Size": p["size"], "TotalSize": 1,
         "Internal": not p.get("external"), "MountPoint": p.get("mount", "")}
    if a[2].startswith("/Volumes/"):  # asked by mount point: the APFS volume
        vol = st.get("volume", {})
        if vol.get("no_internal"):
            del d["Internal"]
        if "store" in vol:
            d["APFSPhysicalStores"] = [{"APFSPhysicalStore": vol["store"] or p["id"]}]
    sys.stdout.write(plistlib.dumps(d).decode())
elif a[:2] == ["list", "-plist"]:
    ids = ["disk0"] + [p["id"] for p in parts]
    sys.stdout.write(plistlib.dumps({"AllDisks": ids, "AllDisksAndPartitions": [
        {"DeviceIdentifier": "disk0", "Partitions": [{"DeviceIdentifier": p["id"]} for p in parts]}
    ]}).decode())
elif a[:3] == ["eraseVolume", "free", "none"]:
    st["erased"] = st.get("erased", 0) + 1
    if st["erased"] == st.get("fail_erase"):
        save(); sys.exit(1)
    parts.remove(find(a[3])); save()
elif a[0] == "addPartition":
    pred, fmt, label, size = a[1:5]
    if not size.endswith("B"):
        sys.exit(4)
    p = find(pred)
    parts.append({"uuid": "NEW", "id": "disk0s99",
                  "start": p["start"] + p["size"] + st.get("add_shift", 0),
                  "size": int(size[:-1]), "mount": "/Volumes/" + label})
    os.makedirs("/Volumes/" + label); save()
else:
    sys.exit(3)
'''

FAKE_CURL = r'''#!/bin/sh
echo "curl $*" >> "$FAKE_LOG"
case "$1" in -fsIL) exit 0 ;; esac
[ -e "$FAKE_LOG.fail" ] && exit 22
while [ $# -gt 0 ]; do [ "$1" = -o ] && out=$2; shift; done
truncate -s "$FAKE_PKG_SIZE" "$out"
'''

FAKE_STAT = r'''#!/bin/sh
[ "$1" = -f ] && [ "$2" = %z ] && exec /usr/bin/stat -c %s "$3"
exit 9
'''

FAKE_INSTALLER = r'''#!/bin/sh
echo "installer $*" >> "$FAKE_LOG"
app="$4/Applications/Install macOS Test.app/Contents/MacOS"
mkdir -p "$app"
printf '#!/bin/sh\necho "app-started $*" >> "$FAKE_LOG"\n' > "$app/InstallAssistant"
chmod +x "$app/InstallAssistant"
res="$4/Applications/Install macOS Test.app/Contents/Resources"
mkdir -p "$res"
printf '#!/bin/sh\necho "startosinstall $*" >> "$FAKE_LOG"\n[ "$1" = --license ] && echo LICENSE TEXT\nexit 0\n' > "$res/startosinstall"
chmod +x "$res/startosinstall"
if [ -e "$FAKE_LOG.noslash" ]; then
    # As Apple's 27.2.1 package does in Recovery: its script copies the package to
    # "<target>Applications/..." (no slash), outside the volume, and fails.
    mkdir -p "$4Applications/Install macOS Test.app/Contents/SharedSupport"
    echo partial > "$4Applications/Install macOS Test.app/Contents/SharedSupport/SharedSupport.dmg"
    exit 1
fi
# Apple's postinstall: link the package in as SharedSupport.dmg (same volume).
mkdir -p "$4/Applications/Install macOS Test.app/Contents/SharedSupport"
ln -f "$2" "$4/Applications/Install macOS Test.app/Contents/SharedSupport/SharedSupport.dmg"
'''


def private_volumes_ok():
    """Whether this host lets an unprivileged user mount a private /Volumes
    (user + mount namespaces). Package build sandboxes often don't."""
    if not (shutil.which("sfdisk") and shutil.which("unshare")):
        return False
    try:
        return subprocess.run(["unshare", "-rm", "sh", "-c", "mount -t tmpfs none /Volumes"],
                              capture_output=True, timeout=10).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


@unittest.skipUnless(private_volumes_ok(), "needs sfdisk and unprivileged user+mount namespaces")
class RecoveryScript(DiskImage):
    """Runs restore.sh in a user+mount namespace (a private /Volumes) against
    stand-ins that record every command."""

    def harness(self, plan, answer, args=(), mutate=None, twice=False, state_extra=None,
                rerun=None, pre=""):
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d)
        bindir = os.path.join(d, "bin")
        os.mkdir(bindir)
        for name, body in (("diskutil", FAKE_DISKUTIL), ("curl", FAKE_CURL),
                           ("stat", FAKE_STAT), ("installer", FAKE_INSTALLER),
                           ("sleep", "#!/bin/sh\nexit 0\n")):
            path = os.path.join(bindir, name)
            with open(path, "w") as f:
                f.write(body)
            os.chmod(path, 0o755)
        log = os.path.join(d, "log")
        parts = [{"uuid": p["uuid"], "id": f"disk0s{i + 1}", "start": p["start"],
                  "size": p["size"]} for i, p in enumerate(plan["partitions"])]
        if mutate:
            mutate(parts)
        state = os.path.join(d, "state.json")
        with open(state, "w") as f:
            json.dump({"log": log, "parts": parts, **(state_extra or {})}, f)
        script = os.path.join(d, "restore.sh")
        with open(script, "w") as f:
            f.write(ar.recovery_script(plan))
        env = dict(os.environ, PATH=bindir + ":/usr/bin:/bin", FAKE_STATE=state, FAKE_LOG=log,
                   FAKE_PKG_SIZE=str(plan["installer"]["size"]))
        run = 'mount -t tmpfs none /Volumes && ' + pre + 'exec sh "$0" "$@"'
        if twice:  # the first run fails; the second resumes in the same /Volumes
            fail = 'touch "$FAKE_LOG.fail" && ' if twice == "download" else ""
            again = rerun or '"$0"'
            run = ('mount -t tmpfs none /Volumes && ' + fail +
                   '{ sh "$0" "$@" < "$FAKE_LOG.answer"; echo "first-rc $?" >> "$FAKE_LOG"; } && '
                   'rm -f "$FAKE_LOG.fail" && ' + (
                       f'python3 -c "import json,sys; s=json.load(open(sys.argv[1])); '
                       f's.pop(\'fail_erase\', None); json.dump(s, open(sys.argv[1], \'w\'))" '
                       '"$FAKE_STATE" && ') + f'exec sh {again} "$@" < "$FAKE_LOG.answer"')
            with open(log + ".answer", "w") as f:
                f.write(answer + "\n")
        cmd = ["unshare", "-rm", "sh", "-c", run, script, *args]
        p = subprocess.run(cmd, input=answer + "\n", text=True, capture_output=True, env=env,
                           timeout=60)
        for name in os.listdir("/tmp"):
            if name == f"aurora-restore-{plan['digest']}.sh":
                os.unlink(os.path.join("/tmp", name))
        calls = []
        if os.path.exists(log):
            with open(log) as f:
                calls = f.read().splitlines()
        return p, calls

    def test_script_syntax(self):
        self.make()
        for mode in ("alongside", "replace"):
            with tempfile.NamedTemporaryFile("w", suffix=".sh") as f:
                f.write(ar.recovery_script(self.plan(mode)))
                f.flush()
                subprocess.run(["sh", "-n", f.name], check=True)

    def test_alongside_runs_exactly_the_planned_commands(self):
        self.make()
        plan = self.plan("alongside")
        p, calls = self.harness(plan, ar.phrase(plan))
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        changes = [c for c in calls if not c.startswith(("info ", "list "))]
        root = next(i for i, q in enumerate(plan["partitions"]) if q["uuid"] == plan["predecessor"]["uuid"])
        self.assertEqual(changes, [
            f"curl -fsIL --max-time 30 {plan['installer']['url']}",
            f"addPartition disk0s{root + 1} APFS macOS 27.2.1 {plan['containerBytes']}B",
            f"curl -fL --retry 5 --speed-limit 1024 --speed-time 120 -C - -o /Volumes/macOS 27.2.1/.aurora-restore/InstallAssistant.pkg "
            f"{plan['installer']['url']}",
            "installer -pkg /Volumes/macOS 27.2.1/.aurora-restore/InstallAssistant.pkg "
            "-target /Volumes/macOS 27.2.1",
            "app-started ",
        ])

    def test_a_package_that_copies_itself_beside_the_volume_is_finished_by_hand(self):
        self.make()
        plan = self.plan("alongside")
        p, calls = self.harness(
            plan, ar.phrase(plan),
            pre='touch "$FAKE_LOG.noslash" && ')
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("Apple's package didn't finish", p.stdout)
        self.assertEqual(calls[-1], "app-started ")

    def test_replace_deletes_exactly_the_listed_partitions(self):
        self.make()
        plan = self.plan("replace")
        p, calls = self.harness(plan, ar.phrase(plan))
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        ids = {q["uuid"]: f"disk0s{i + 1}" for i, q in enumerate(plan["partitions"])}
        erased = [c for c in calls if c.startswith("eraseVolume")]
        self.assertEqual(erased, [f"eraseVolume free none {ids[d['uuid']]}" for d in plan["delete"]])
        add = [c for c in calls if c.startswith("addPartition")]
        self.assertEqual(add, [f"addPartition {ids[plan['predecessor']['uuid']]} APFS macOS 27.2.1 "
                               f"{plan['containerBytes']}B"])
        # The EFI partition (where the script was) is deleted last.
        self.assertEqual(erased[-1], f"eraseVolume free none {ids[plan['espUUID']]}")

    def test_check_mode_and_wrong_answer_change_nothing(self):
        self.make()
        plan = self.plan("replace")
        for args, answer, rc in (((("--check",)), "", 0), ((), "yes", 1)):
            p, calls = self.harness(plan, answer, args)
            self.assertEqual(p.returncode, rc, p.stdout + p.stderr)
            self.assertFalse([c for c in calls if c.startswith(("eraseVolume", "addPartition",
                                                                "installer", "curl -fL"))])

    def test_rerun_after_a_failed_download_resumes(self):
        self.make()
        for mode in ("alongside", "replace"):
            plan = self.plan(mode)
            p, calls = self.harness(plan, ar.phrase(plan), twice="download",
                                    rerun='"/Volumes/macOS 27.2.1/.aurora-restore/restore.sh"')
            self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
            self.assertIn("first-rc 1", calls)
            self.assertEqual(len([c for c in calls if c.startswith("addPartition")]), 1)
            self.assertEqual(len([c for c in calls if c.startswith("eraseVolume")]),
                             len(plan["delete"]))
            self.assertIn("resuming", p.stdout)
            self.assertIn('download failed; run it again: sh "/Volumes/macOS 27.2.1/.aurora-restore/'
                          'restore.sh" to resume', p.stdout)
            self.assertEqual(calls[-1], "app-started ")

    def test_rerun_after_a_stop_between_deletes_carries_on(self):
        self.make()
        plan = self.plan("replace")
        ids = {q["uuid"]: f"disk0s{i + 1}" for i, q in enumerate(plan["partitions"])}
        p, calls = self.harness(plan, ar.phrase(plan), twice="erase",
                                state_extra={"fail_erase": 2})
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("first-rc 1", calls)
        first = calls.index("first-rc 1")
        # First run: deleted the first partition, failed on the second, created nothing.
        self.assertEqual([c for c in calls[:first] if c.startswith(("eraseVolume", "addPartition"))],
                         [f"eraseVolume free none {ids[d['uuid']]}" for d in plan["delete"][:2]])
        # Rerun: the first is "already deleted", the rest go, then the container.
        rest = [c for c in calls[first:] if c.startswith(("eraseVolume", "addPartition"))]
        self.assertEqual(rest, [f"eraseVolume free none {ids[d['uuid']]}" for d in plan["delete"][1:]]
                         + [f"addPartition {ids[plan['predecessor']['uuid']]} APFS macOS 27.2.1 "
                            f"{plan['containerBytes']}B"])
        self.assertIn("already deleted", p.stdout)
        self.assertEqual(calls[-1], "app-started ")

    def test_rerun_with_a_moved_doomed_partition_still_stops(self):
        self.make()
        plan = self.plan("replace")
        doomed = {d["uuid"] for d in plan["delete"]}

        def moved(parts):
            next(q for q in parts if q["uuid"] in doomed)["start"] += MIB

        p, calls = self.harness(plan, ar.phrase(plan), mutate=moved)
        self.assertEqual(p.returncode, 1)
        self.assertIn("moved", p.stdout)
        self.assertFalse([c for c in calls if not c.startswith(("info ", "list "))])

    def test_a_partition_in_a_deleted_range_stops(self):
        self.make()
        plan = self.plan("replace")
        boot = plan["delete"][0]

        def replaced(parts):
            q = next(q for q in parts if q["uuid"] == boot["uuid"])
            q["uuid"] = "SOMEONE-ELSES"

        p, calls = self.harness(plan, ar.phrase(plan), mutate=replaced)
        self.assertEqual(p.returncode, 1)
        self.assertIn("partitions; the plan has", p.stdout)
        self.assertFalse([c for c in calls if not c.startswith(("info ", "list "))])

    def test_container_outside_the_gap_stops_before_the_download(self):
        self.make()
        plan = self.plan("alongside")
        p, calls = self.harness(plan, ar.phrase(plan),
                                state_extra={"add_shift": plan["gap"]["size"]})
        self.assertEqual(p.returncode, 1)
        self.assertIn("isn't in the planned free space", p.stdout)
        self.assertFalse([c for c in calls if c.startswith(("curl -fL", "installer"))])

    def test_unattended_shows_the_license_and_needs_agree(self):
        self.make()
        plan = self.plan("alongside")
        p, calls = self.harness(plan, ar.phrase(plan) + "\nno", ("--unattended",))
        self.assertEqual(p.returncode, 1)
        self.assertIn("license not accepted", p.stdout)
        self.assertIn("startosinstall --license", calls)
        self.assertFalse([c for c in calls if "--agreetolicense" in c])
        p, calls = self.harness(plan, ar.phrase(plan) + "\nagree", ("--unattended",))
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertTrue([c for c in calls if c.startswith("startosinstall --agreetolicense")])

    def test_rerun_after_the_installer_app_is_in_does_not_download_again(self):
        self.make()
        plan = self.plan("alongside")
        # First run stops at the license question; the rerun finds the app.
        p, calls = self.harness(plan, ar.phrase(plan) + "\nno", ("--unattended",), twice=True)
        self.assertIn("first-rc 1", calls)
        self.assertEqual(len([c for c in calls if c.startswith("curl -fL")]), 1)
        self.assertEqual(len([c for c in calls if c.startswith("installer")]), 1)
        self.assertIn("is already installed (an earlier run)", p.stdout)
        self.assertEqual(calls.count("startosinstall --license"), 2)

    def test_a_volume_already_named_like_the_new_one_stops_before_any_change(self):
        self.make()
        for mode in ("alongside", "replace"):
            plan = self.plan(mode)
            p, calls = self.harness(plan, ar.phrase(plan),
                                    pre="mkdir '/Volumes/macOS 27.2.1' && ")
            self.assertEqual(p.returncode, 1)
            self.assertIn("already exists (another drive or volume", p.stdout)
            self.assertFalse([c for c in calls if c.startswith(
                ("eraseVolume", "addPartition", "curl -fL", "installer"))])

    def test_a_disk_that_is_not_internal_stops_before_any_change(self):
        self.make()
        plan = self.plan("replace")

        def external(parts):
            for x in parts:
                x["external"] = True
        p, calls = self.harness(plan, ar.phrase(plan), mutate=external)
        self.assertEqual(p.returncode, 1)
        self.assertIn("isn't this Mac's internal disk", p.stdout)
        self.assertFalse([c for c in calls if c.startswith(
            ("eraseVolume", "addPartition", "curl -fL", "installer"))])

    def test_the_new_volume_must_be_proven_internal(self):
        self.make()
        plan = self.plan("alongside")
        for volume, ok in (({"no_internal": True, "store": None}, True),  # by its partition
                           ({"no_internal": True}, False),  # no Internal key, no store
                           ({"store": "disk5s2"}, False)):  # container on another disk
            p, calls = self.harness(plan, ar.phrase(plan), state_extra={"volume": volume})
            if ok:
                self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
                continue
            self.assertEqual(p.returncode, 1, volume)
            self.assertIn("isn't mounted at", p.stdout)
            self.assertFalse([c for c in calls if c.startswith(("curl -fL", "installer"))])

    def test_no_answer_stops_with_a_message(self):
        self.make()
        plan = self.plan("alongside")
        p, calls = self.harness(plan, "", pre="exec </dev/null && ")
        self.assertEqual(p.returncode, 1)
        self.assertIn("no answer; nothing was changed", p.stdout)
        self.assertFalse([c for c in calls if c.startswith(("addPartition", "curl -fL"))])

    def test_unknown_argument_prints_usage(self):
        self.make()
        p, calls = self.harness(self.plan("alongside"), "", ("--bogus",))
        self.assertEqual(p.returncode, 2)
        self.assertEqual(p.stdout, "usage: restore.sh [--check | --unattended]\n")
        self.assertEqual(calls, [])

    def test_changed_disk_stops_before_any_change(self):
        self.make()
        plan = self.plan("replace")

        def moved(parts):
            parts[5]["size"] -= MIB

        def extra(parts):
            parts.append({"uuid": "X", "id": "disk0s42", "start": 1, "size": 1})

        for mutate, msg in ((moved, "changed size"), (extra, "partitions; the plan has")):
            p, calls = self.harness(plan, ar.phrase(plan), mutate=mutate)
            self.assertEqual(p.returncode, 1)
            self.assertIn(msg, p.stdout)
            self.assertFalse([c for c in calls if not c.startswith(("info ", "list "))])


class ProductName(unittest.TestCase):
    def test_messages_use_the_product_file(self):
        tools = os.path.join(HERE, "..", "tools")
        with tempfile.TemporaryDirectory() as d:
            for source in ("restore/aurora_restore.py", "restore/apple_remote.py",
                           "whole-disk/aurora_whole_disk.py", "../asahi_firmware/apfs_ro.py"):
                shutil.copy(os.path.join(tools, source), d)
            script = os.path.join(d, "aurora_restore.py")
            plain = subprocess.run([sys.executable, "-I", script, "dfu-help"], check=True,
                                   capture_output=True, text=True).stdout
            self.assertIn("Aurora included", plain)
            with open(os.path.join(d, "product"), "w", encoding="utf-8") as f:
                f.write("Omarchy\n")
            named = subprocess.run([sys.executable, "-I", script, "dfu-help"], check=True,
                                   capture_output=True, text=True).stdout
            self.assertIn("Omarchy included", named)
            self.assertNotIn("Aurora", named)
            code = ("import aurora_restore as ar\n"
                    "p = {'installer': {'version': '27.2.1'}, 'mode': 'replace'}\n"
                    "print(ar.phrase(p)); print(ar.OWN_RECOVERY)\n")
            out = subprocess.run([sys.executable, "-c", code], check=True, capture_output=True,
                                 text=True, env=dict(os.environ, PYTHONPATH=d)).stdout
            self.assertEqual(out, "replace Omarchy with macOS 27.2.1\nOmarchy's Recovery\n")


class Unaligned(unittest.TestCase):
    """GPT boundaries on 4 KiB, not MiB: the gap diskutil can use is smaller
    than the free extent, and the plan must still hold `need`."""
    K4 = 4096

    def setUp(self):
        saved = ar.LINUX_MARGIN
        ar.LINUX_MARGIN = 256 * MIB
        self.addCleanup(setattr, ar, "LINUX_MARGIN", saved)

    def gpt(self, root_end_pad, free_after_root):
        k = self.K4
        apfs = {"node": "/dev/x1", "uuid": "A", "type": wd.APFS, "start": MIB,
                "size": 100 * MIB, "name": "c"}
        root = {"node": "/dev/x2", "uuid": "R", "type": wd.LINUX, "start": 101 * MIB + k,
                "size": 4 * GIB + root_end_pad, "name": "root"}
        rec_start = root["start"] + root["size"] + free_after_root
        rec = {"node": "/dev/x3", "uuid": "S", "type": wd.RECOVERY, "start": rec_start,
               "size": 5 * MIB, "name": "rec"}
        return {"disk": "/dev/x", "first": 34 * 512, "last": rec_start + 6 * MIB,
                "sector": 512, "parts": [apfs, root, rec]}

    def plan(self, gpt, need):
        return ar.plan_alongside(gpt, {"esp": "E"}, None, need, min_size=0,
                                 root_devs=["/dev/x2"], mounts=lambda n: [], fstab=set())

    def test_existing_free_space_counts_only_after_alignment(self):
        need = 2 * GIB
        # Exactly `need` free, but starting 4 KiB past a MiB: aligned it is short.
        g = self.gpt(3 * self.K4, need)
        p = self.plan(g, need)
        self.assertIsNotNone(p["shrink"], "a short gap was taken as-is")
        self.assertGreaterEqual(p["gap"][1], need)
        self.assertEqual(p["gap"][0] % MIB, 0)
        # With an aligned gap of `need` to spare, nothing is shrunk.
        g = self.gpt(3 * self.K4, need + 2 * MIB)
        p = self.plan(g, need)
        self.assertIsNone(p["shrink"])
        self.assertGreaterEqual(p["gap"][1], need)

    CRYPT = {"node": "/dev/dm-0", "name": "root", "part": "/dev/x2", "offset": 16 * MIB,
             "length": 4 * GIB - 16 * MIB}

    def test_encrypted_root_shrinks_the_file_system_inside_the_volume(self):
        need = 2 * GIB
        g = self.gpt(0, 0)
        root = g["parts"][1]
        p = ar.plan_alongside(g, {"esp": "E"}, None, need, min_size=0, root_devs=["/dev/x2"],
                              mounts=lambda n: [], fstab=set(), crypt=self.CRYPT)
        s = p["shrink"]
        self.assertEqual(s["node"], "/dev/x2")
        self.assertEqual(s["crypt"]["node"], "/dev/dm-0")
        # The file system ends inside the smaller partition, after the header.
        self.assertLessEqual(s["crypt"]["offset"] + s["crypt"]["fs"], s["to"])
        self.assertGreater(s["crypt"]["offset"] + s["crypt"]["fs"], s["to"] - MIB)
        self.assertEqual(s["crypt"]["fs"] % 4096, 0)
        self.assertGreaterEqual(p["gap"][1], need)
        self.assertGreaterEqual(p["gap"][0], root["start"] + s["to"])

    def test_encrypted_root_counts_the_header_in_what_linux_needs(self):
        need = 2 * GIB
        g = self.gpt(0, 0)
        kw = dict(root_devs=["/dev/x2"], mounts=lambda n: [], fstab=set(), crypt=self.CRYPT)
        saved, ar.LINUX_MARGIN = ar.LINUX_MARGIN, 0
        self.addCleanup(setattr, ar, "LINUX_MARGIN", saved)
        size = ar.plan_alongside(g, {"esp": "E"}, None, need, min_size=0, **kw)["shrink"]["to"]
        ar.plan_alongside(g, {"esp": "E"}, None, need, min_size=size - 16 * MIB, **kw)
        with self.assertRaises(ar.Refusal):
            ar.plan_alongside(g, {"esp": "E"}, None, need, min_size=size - 16 * MIB + 4096, **kw)

    def test_encrypted_volume_on_another_partition_refuses(self):
        g = self.gpt(0, 0)
        with self.assertRaises(ar.Refusal):
            ar.plan_alongside(g, {"esp": "E"}, None, 2 * GIB, min_size=0, root_devs=["/dev/x2"],
                              mounts=lambda n: [], fstab=set(),
                              crypt=dict(self.CRYPT, part="/dev/x9"))

    def test_plain_root_plan_has_no_crypt_part(self):
        p = self.plan(self.gpt(0, 0), 2 * GIB)
        self.assertNotIn("crypt", p["shrink"])

    def test_encrypted_shrink_requires_dynamic_luks2_before_resizing(self):
        g = self.gpt(0, 0)
        plan = ar.plan_alongside(g, {"esp": "E"}, None, 2 * GIB, min_size=0,
                                 root_devs=["/dev/x2"], mounts=lambda n: [], fstab=set(),
                                 crypt=self.CRYPT)
        plan.update(g, partitions=g["parts"])
        dump = ["cryptsetup", "luksDump", "--dump-json-metadata", "/dev/x2"]
        for metadata in ("", "{}", '{"segments":{"0":{"type":"crypt","size":"1234"}}}'):
            with self.subTest(metadata=metadata), mock.patch.object(ar, "run",
                                                                   return_value=metadata) as run:
                with self.assertRaisesRegex(ar.Refusal, "Nothing was shrunk"):
                    ar.shrink(plan, "/")
                run.assert_called_once_with(dump)
        dynamic = '{"segments":{"0":{"type":"crypt","size":"dynamic"}}}'
        with mock.patch.object(ar, "run", side_effect=[dynamic, "", ""]) as run, \
                mock.patch.object(ar, "dev_id", return_value="1"):
            ar.shrink(plan, "/")
        self.assertEqual([c.args[0][0] for c in run.call_args_list],
                         ["cryptsetup", "btrfs", "sfdisk"])

    def test_regrown_volume_must_reach_its_partition_before_the_file_system_grows(self):
        self.assertTrue(ar.crypt_reaches(self.CRYPT, 4 * GIB))
        self.assertFalse(ar.crypt_reaches(self.CRYPT, 6 * GIB))

    def test_shrink_leaves_an_aligned_gap_of_need(self):
        for pad in (0, self.K4, 5 * self.K4):
            for after in (0, self.K4, 3 * MIB + self.K4):
                for need in (GIB, GIB + 3 * self.K4, 2 * GIB - self.K4):
                    g = self.gpt(pad, after)
                    p = self.plan(g, need)
                    self.assertIsNotNone(p["shrink"])
                    self.assertGreaterEqual(p["gap"][1], need, (pad, after, need))
                    self.assertEqual((p["shrink"]["from"] - p["shrink"]["to"]) % MIB, 0)
                    root = g["parts"][1]
                    self.assertGreaterEqual(p["gap"][0], root["start"] + p["shrink"]["to"])
                    self.assertLessEqual(p["gap"][0] + p["gap"][1], g["parts"][2]["start"])


class Cancel(unittest.TestCase):
    def setUp(self):
        self.esp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.esp)
        self.enterContext(mock.patch.object(wd, "RUN_DIR", os.path.join(self.esp, "test-run")))
        self.d = os.path.join(self.esp, ar.REQUEST_DIR)
        os.makedirs(self.d)
        for n in ("request.json", "restore.sh"):
            open(os.path.join(self.d, n), "w").close()
        gpt = {"disk": "/dev/x", "parts": [], "first": 0, "last": 0, "sector": 512}
        for name, fn in (("read_chosen", lambda _: {"esp": "E"}),
                         ("read_gpt", lambda _: gpt),
                         ("root_crypt", lambda _root: None),
                         ("root_devices", lambda _root, crypt=None: ["/dev/x2", "/dev/x3"])):
            orig = getattr(wd, name)
            setattr(wd, name, fn)
            self.addCleanup(setattr, wd, name, orig)

    def args(self, regrow):
        import argparse
        return argparse.Namespace(chosen=None, esp=self.esp, disk="/dev/x", root="/",
                                  dry_run=False, regrow=regrow)

    def test_cancel_on_a_multi_device_root_still_succeeds(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(ar.cmd_cancel(self.args(False)), 0)
        self.assertEqual(os.listdir(self.d), [])
        self.assertIn("Removed the request.", out.getvalue())

    def test_regrow_on_a_multi_device_root_refuses(self):
        with contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(ar.Refusal, "spans several partitions"):
                ar.cmd_cancel(self.args(True))


class WholeDiskReservations(unittest.TestCase):
    ESP = "00000000-0000-4000-8000-000000000004"
    CLAIM = {"schema": 1, "phase": "claimed", "espUUID": ESP,
             "removedPartitionUUID": "00000000-0000-4000-8000-000000000002",
             "removedContainerUUID": "00000000-0000-4000-8000-000000000022",
             "removedOffset": GIB, "removedSize": 79 * GIB,
             "installationStoreUUID": "00000000-0000-4000-8000-000000000003",
             "freeOffset": GIB, "freeSize": 80 * GIB,
             "claimedPartitionUUID": "00000000-0000-4000-8000-000000000006",
             "claimedNode": "test-disk6", "claimedSize": 80 * GIB}

    def setUp(self):
        self.esp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.esp)
        self.enterContext(mock.patch.object(wd, "RUN_DIR", os.path.join(self.esp, "test-run")))
        self.chosen = {"esp": self.ESP, "group": fx.STUB_GROUP.upper()}
        self.own = {"uuid": self.CLAIM["installationStoreUUID"], "node": os.path.join(self.esp, "stub"),
                    "start": GIB, "size": GIB}
        with open(self.own["node"], "wb") as f:
            f.write(fx.container(fx.STUB_VOLUMES, empty_system_tree=True))
        self.parts = [self.own, {"uuid": self.ESP, "start": 100 * GIB, "size": GIB}]
        self.plan = {"digest": "example", "disk": "test-disk", "partitions": self.parts, "sector": 4096,
                     "own": self.own["uuid"],
                     "shrink": {"node": "test-disk6"}, "installer": SMALL}
        self.enterContext(mock.patch.object(ar, "build", return_value=(self.chosen, self.plan)))
        self.enterContext(mock.patch.object(wd, "read_chosen", return_value=self.chosen))
        self.enterContext(mock.patch.object(wd, "read_gpt", return_value={"parts": self.parts, "sector": 4096}))
        self.classify = wd.classify
        self.regrow = ar.regrow_plan
        self.enterContext(mock.patch.object(wd, "classify", return_value={"own": self.own}))
        self.enterContext(mock.patch.object(ar, "root_crypt", return_value=None))
        root = {"node": "test-disk6", "start": GIB, "size": GIB}
        self.enterContext(mock.patch.object(ar, "regrow_plan", return_value=(root, GIB)))
        for name in ("plan_text", "phrase", "recovery_script", "enter_recovery", "recovery_line"):
            self.enterContext(mock.patch.object(ar, name, return_value="test"))
        for name in ("run", "grow_fs", "shrink"):
            self.enterContext(mock.patch.object(ar, name, side_effect=AssertionError(name)))
        self.out = self.enterContext(contextlib.redirect_stdout(io.StringIO()))
        self.err = self.enterContext(contextlib.redirect_stderr(io.StringIO()))

    def write(self, path, body):
        path = os.path.join(self.esp, path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(body)
        return path

    def cli(self, *args):
        for output in (self.out, self.err):
            output.seek(0)
            output.truncate()
        return ar.main(["--esp", self.esp, "--disk", "test-disk", *args])

    def test_reserved_space_blocks_apply_and_regrow_before_changes(self):
        requests = [self.write(os.path.join(ar.REQUEST_DIR, name), "keep")
                    for name in ("request.json", "restore.sh")]
        for marker in (wd.RECORD, wd.LUKS_GROW, wd.DONE):
            path = self.write(marker, '{"phase":"moving"}')
            for args in (("apply", "27", "--dry-run"), ("apply", "27", "--yes"),
                         ("apply", "27", "--replace", "--yes"), ("cancel", "--regrow"),
                         ("cancel", "--regrow", "--dry-run")):
                with self.subTest(marker=marker, args=args):
                    self.assertEqual(self.cli(*args), 2)
                    self.assertIn(marker, self.err.getvalue())
                    for file in [*requests, path]:
                        with open(file) as f:
                            expected = "keep" if file in requests else '{"phase":"moving"}'
                            self.assertEqual(f.read(), expected)
            os.unlink(path)

    def test_ambiguous_claims_refuse(self):
        data = json.dumps(self.CLAIM)
        for bad in ("{", "null", "[]", "{}", '{"phase":"claimed"}',
                    '{"phase":"moving",' + data[1:],
                    *(json.dumps(dict(self.CLAIM, **change)) for change in (
                        {"schema": True}, {"espUUID": self.CLAIM["claimedPartitionUUID"]},
                        {"installationStoreUUID": self.CLAIM["removedContainerUUID"]},
                        {"claimedSize": 0}, {"pendingVerify": {}}, {"pendingESP": {}},
                        {"claimedPartitionUUID": self.ESP}, {"layout": "unknown"},
                        {"removedPartitionUUID": None}, {"installationStoreUUID": self.ESP},
                        {"fault": "post-switch-mismatch"}))):
            with self.subTest(bad=bad):
                self.write(wd.DONE, bad)
                self.assertEqual(self.cli("apply", "27", "--dry-run"), 2)

    def test_finished_claim_is_history_until_another_marker_appears(self):
        for layout in (None, "one-root", "two-devices", "initramfs"):
            with self.subTest(layout=layout):
                claim = dict(self.CLAIM)
                if layout:
                    claim["layout"] = layout
                self.write(wd.DONE, json.dumps(claim))
                self.assertEqual(self.cli("apply", "27", "--dry-run"), 0)
                self.assertEqual(self.cli("cancel", "--regrow", "--dry-run"), 0)
        for marker in (wd.RECORD, wd.LUKS_GROW):
            path = self.write(marker, "")
            self.assertEqual(self.cli("apply", "27", "--dry-run"), 2)
            os.unlink(path)

    def test_marker_after_confirmation_stops_before_shrink(self):
        def confirm(_):
            self.write(wd.RECORD, "{}")
            return "test"

        with mock.patch("builtins.input", side_effect=confirm):
            self.assertEqual(self.cli("apply", "27"), 2)
        self.assertFalse(os.path.exists(os.path.join(self.esp, ar.REQUEST_DIR)))

    def test_claim_record_must_be_readable_and_regular(self):
        path = self.write(wd.DONE, json.dumps(self.CLAIM))
        os.rename(path, path + ".old")
        os.symlink(path + ".old", path)
        self.assertEqual(self.cli("apply", "27", "--dry-run"), 2)
        with mock.patch.object(os, "lstat", side_effect=PermissionError):
            self.assertEqual(self.cli("apply", "27", "--dry-run"), 2)

    def test_free_gap_request_rechecked_without_a_shrink(self):
        self.plan["shrink"] = None
        request = os.path.join(self.esp, ar.REQUEST_DIR, "request.json")

        def confirm(_):
            self.write(wd.LUKS_GROW, "{}")
            return "test"

        with mock.patch("builtins.input", side_effect=confirm):
            self.assertEqual(self.cli("apply", "27"), 2)
        self.assertFalse(os.path.exists(request))
        os.unlink(os.path.join(self.esp, wd.LUKS_GROW))
        self.write(wd.DONE, json.dumps(self.CLAIM))
        self.assertEqual(self.cli("apply", "27", "--yes"), 0)
        self.assertTrue(os.path.isfile(request))

    def test_regrow_rechecks_before_growing_an_unlocked_volume(self):
        def geometry(*args, **kwargs):
            self.write(wd.LUKS_GROW, "{}")
            return {"node": "test-disk6", "size": GIB}, 0

        with mock.patch.object(ar, "root_crypt", return_value={"node": "mapping"}), \
                mock.patch.object(ar, "regrow_plan", side_effect=geometry):
            self.assertEqual(self.cli("cancel", "--regrow"), 2)
        self.assertIn(wd.LUKS_GROW, self.err.getvalue())

    def test_plan_and_simple_cancel_remain_available(self):
        path = self.write(wd.RECORD, "{}")
        request = self.write(os.path.join(ar.REQUEST_DIR, "request.json"), "request")
        self.assertEqual(self.cli("plan", "27"), 0)
        self.assertEqual(self.cli("cancel"), 0)
        self.assertTrue(os.path.isfile(path))
        self.assertFalse(os.path.exists(request))
        self.assertNotIn("--regrow", self.out.getvalue())

    def test_interrupted_restore_can_be_withdrawn_before_retirement(self):
        done = self.retirement_fixture()
        other = self.write(ar.REQUEST_DIR + "/unrelated.tmp", "keep")
        with self.journal(json.dumps(done).encode()):
            for names in (("request.json.tmp",), ("request.json", "restore.sh.tmp"),
                          ("restore.sh", "request.json", "request.json.tmp", "restore.sh.tmp")):
                with self.subTest(names=names):
                    files = [self.write(os.path.join(ar.REQUEST_DIR, name), "unfinished") for name in names]
                    self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 2)
                    self.assertEqual(self.cli("cancel", "--regrow"), 2)
                    self.assertEqual(self.cli("cancel", "--dry-run"), 0)
                    for name, path in zip(names, files):
                        self.assertIn(name, self.out.getvalue())
                        self.assertTrue(os.path.isfile(path))
                    self.assertEqual(self.cli("cancel"), 0)
                    self.assertFalse(any(os.path.exists(p) for p in files))
                    self.assertTrue(os.path.isfile(other))
                    self.assertEqual(ar.read_small_record(self.path), self.raw.encode())
                    self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 0, self.err.getvalue())

    def test_cancel_cannot_take_a_request_while_it_is_being_published(self):
        self.plan["shrink"] = None
        path = self.write(ar.REQUEST_DIR + "/request.json.tmp", "pending")
        with wd.reservation_locked(wd.RUN_DIR):
            self.assertEqual(self.cli("cancel"), 2)
            self.assertEqual(self.cli("apply", "27", "--yes"), 2)
            self.assertEqual(self.cli("cancel", "--dry-run"), 0)
        self.assertEqual(ar.read_small_record(path), b"pending")

    def test_cancel_checks_all_request_files_before_removing_any(self):
        self.write(wd.RECORD, "{}")
        script = self.write(ar.REQUEST_DIR + "/restore.sh", "keep")
        temp = os.path.join(self.esp, ar.REQUEST_DIR, "request.json.tmp")
        os.symlink(script, temp)
        for args in (("cancel", "--dry-run"), ("cancel",)):
            self.assertEqual(self.cli(*args), 2)
            self.assertTrue(os.path.islink(temp))
            self.assertTrue(os.path.isfile(script))
        os.unlink(temp)
        with mock.patch.object(os, "unlink", side_effect=OSError("write failed")):
            self.assertEqual(self.cli("cancel"), 2)
            self.assertNotIn("Removed the request.", self.out.getvalue())
        self.assertEqual(ar.read_small_record(script), b"keep")

    @contextlib.contextmanager
    def journal(self, raw):
        info = {"mode": 0o100600, "size": len(raw)}
        with mock.patch.object(apfs_ro.Volume, "resolve", return_value=(42, 8)) as lookup, \
                mock.patch.object(apfs_ro.Volume, "inode", return_value=info), \
                mock.patch.object(apfs_ro.Volume, "read_file", return_value=raw) as read:
            yield read
            lookup.assert_called_with("/Aurora/Recovery/State/whole-disk-removal.json")

    def retirement_fixture(self):
        # MacOSRemoval.journal and linuxRecord as written by alpha.27. Start
        # with the entire contiguous gap between the iSC and startup container.
        record = {k: v for k, v in self.CLAIM.items() if k not in (
            "claimedPartitionUUID", "claimedNode", "claimedSize")}
        record.update(phase="removed", removedAt="2026-01-31T16:45:00Z")
        parts = []
        for i, kind, start, size in ((1, wd.ISC, 0, 1), (3, wd.APFS, 81, 6), (4, wd.EFI, 87, 1),
                                     (5, wd.LINUX, 88, 1), (6, wd.LINUX, 89, 100),
                                     (7, wd.RECOVERY, 189, 5)):
            parts.append({"node": "test-disk" + str(i), "uuid": self.ESP[:-1] + str(i),
                          "type": kind, "start": start * GIB, "size": size * GIB})
        parts[1]["node"] = self.own["node"]
        self.gpt = {"disk": "test-disk", "sector": 4096, "first": 0,
                    "last": 194 * GIB, "parts": parts}
        self.layout = {"own": parts[1], "macos": None}
        self.enterContext(mock.patch.object(wd, "classify", return_value=self.layout))
        self.enterContext(mock.patch.object(wd, "read_gpt", return_value=self.gpt))
        self.enterContext(mock.patch.object(wd, "disk_of", return_value="test-disk"))
        self.enterContext(mock.patch.object(wd, "disk_locked", side_effect=contextlib.nullcontext))
        self.enterContext(mock.patch.object(wd, "esp_mount", return_value=self.esp))
        self.enterContext(mock.patch.object(ar, "check_retirement_mount"))
        self.enterContext(mock.patch.object(wd, "run", side_effect=AssertionError("no tool calls")))
        self.saved = os.path.join(self.esp, os.path.dirname(wd.RECORD),
                                  f"retired-{record['removedPartitionUUID']}.json")
        self.raw = json.dumps(record)
        self.path = self.write(wd.RECORD, self.raw)
        self.confirm = "retire " + ar.hashlib.sha256(self.raw.encode()).hexdigest()[:12]
        kept = [{"uuid": p["uuid"], "type": ar.KEPT_TYPES[p["type"]],
                 "offset": p["start"], "size": p["size"]} for p in parts]
        return dict(record, phase="complete", kept=kept, disk="disk0")

    def test_retirement_is_separate_and_keeps_the_original_bytes(self):
        journal = self.retirement_fixture()
        with self.journal(json.dumps(journal).encode()):
            self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 0, self.err.getvalue())
            self.assertFalse(os.path.exists(self.saved))
            self.assertFalse(os.path.exists(wd.RUN_DIR))
            with mock.patch("builtins.input", return_value="yes"):
                self.assertEqual(ar.main(["retire-removal"]), 1)
            self.assertFalse(os.path.exists(self.saved))
            self.assertTrue(os.path.exists(self.path))
            with mock.patch("builtins.input", return_value=self.confirm):
                self.assertEqual(ar.main(["retire-removal"]), 0, self.err.getvalue())
        self.assertFalse(os.path.exists(self.path))
        self.assertEqual(ar.read_small_record(self.saved), self.raw.encode())
        self.assertIsNone(ar.whole_disk_reservation(self.esp, self.ESP))
        self.assertFalse(os.path.exists(os.path.join(self.esp, ar.REQUEST_DIR)))

    def test_retirement_requires_the_original_gap_and_retained_partitions(self):
        done = self.retirement_fixture()
        self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 2)  # no journal
        for change in ({"phase": "deleting"}, {"kept": []}, {"removedAt": "yesterday"},
                       {"disk": None}, {"disk": []}, {"disk": "disk0s2"}, {"disk": ""},
                       {"kept": [dict(p, type="EFI") for p in done["kept"]]},
                       {"kept": [dict(p, offset=float(p["offset"])) for p in done["kept"]]},
                       {"freeSize": 79 * GIB}, {"espUUID": done["removedPartitionUUID"]},
                       {"removedPartitionUUID": self.ESP}, {"unknownStep": True}):
            with self.subTest(change=change), self.journal(json.dumps(dict(done, **change)).encode()):
                self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 2)
        self.gpt["parts"][-2]["size"] -= GIB
        with self.journal(json.dumps(done).encode()):
            self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 2)
        self.gpt["parts"][-2]["size"] += GIB
        self.gpt["parts"][1]["start"] -= GIB
        done["kept"][1]["offset"] -= GIB  # both kept lists agree but the extent is smaller
        with self.journal(json.dumps(done).encode()):
            self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 2)
        self.assertEqual(ar.read_small_record(self.path), self.raw.encode())

    def test_retirement_with_other_retained_partition_types(self):
        done = self.retirement_fixture()
        boot = self.gpt["parts"][3]
        saved = done["kept"][3]
        swap = "0657FD6D-A4AB-43C4-84E5-0933C84B4F4F"
        extra = "AD23E231-5924-4D51-B48C-FC3F3C777316"
        for guid, label in ((wd.XBOOTLDR, "XBOOTLDR"), (wd.XBOOTLDR, wd.XBOOTLDR.lower()),
                            (swap, "Linux Swap"), (swap, swap), (extra, "Other data")):
            boot["type"] = guid
            saved["type"] = label
            with self.subTest(guid=guid, label=label), self.journal(json.dumps(done).encode()):
                self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 0, self.err.getvalue())
                self.assertEqual("manually" in self.out.getvalue(), guid == extra)
                self.out.seek(0)
                self.out.truncate()
            for change in ({"offset": 0}, {"size": 1}, {"uuid": self.ESP}, {"type": "EFI"},
                           {"type": wd.LINUX}, {"type": None}, {"type": " "}, {"extra": 1},
                           {"type": "Linux Swap" if guid != swap else "XBOOTLDR"}):
                with self.subTest(label=label, change=change), mock.patch.dict(saved, change), \
                        self.journal(json.dumps(done).encode()):
                    self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 2)
        self.assertEqual(ar.read_small_record(self.path), self.raw.encode())

    def test_retirement_checks_newer_boot_fields_and_rejects_ambiguous_records(self):
        done = self.retirement_fixture()
        old = json.loads(self.raw)
        missed = dict(boot_mode="single_boot", one_shot_initramfs=True,
                      lastMissedInitramfsBoot="bdbfc022-40bf-46ad-89cd-0fc987cb3c84")
        with self.journal(json.dumps(done).encode()):
            for flags in ({"boot_mode": "dual_boot"},
                          {"boot_mode": "single_boot", "one_shot_initramfs": True},
                          dict(missed, missedInitramfsBoots=1),
                          dict(missed, missedInitramfsBoots=1, one_shot_initramfs=False,
                               initramfsFallback="root-too-large"),
                          dict(missed, missedInitramfsBoots=2, migrationBackend="userland"),
                          {"boot_mode": "single_boot", "initramfsFallback": "root-too-large"},
                          {"boot_mode": "single_boot", "one_shot_initramfs": False,
                           "initramfsFallback": "root-unsupported"}):
                self.write(wd.RECORD, json.dumps(dict(old, **flags)))
                self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 0)
            for body in ("{", "[]", " " * 65537, '{"schema": 1,' + self.raw[1:],
                         *(json.dumps(dict(old, **change)) for change in (
                            {"schema": True}, {"phase": "claiming"}, {"one_shot_initramfs": 1},
                            {"removedPartitionUUID": self.ESP}, {"removedAt": "stale"},
                            {"freeSize": float(old["freeSize"])}, {"pendingVerify": {}},
                            {"boot_mode": "other"}, {"initramfsFallback": True},
                            {"boot_mode": "dual_boot", "one_shot_initramfs": True},
                            {"boot_mode": "single_boot", "one_shot_initramfs": True,
                             "initramfsFallback": "layout-not-supported"},
                            {"boot_mode": "single_boot", "one_shot_initramfs": None,
                             "initramfsFallback": "root-unsupported"},
                            {"migrationBackend": "userland"}, dict(missed, missedInitramfsBoots=True),
                            dict(missed, missedInitramfsBoots=2), dict(missed, missedInitramfsBoots=4),
                            dict(missed, missedInitramfsBoots=2, migrationBackend="other")))):
                with self.subTest(prefix=body[:40]):
                    self.write(wd.RECORD, body)
                    self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 2)
        self.assertFalse(os.path.exists(self.saved))

    def test_retirement_after_a_fresh_macos_keeps_it_and_allows_a_separate_regrow(self):
        done = self.retirement_fixture()
        gpt = self.gpt
        # Recovery's original gap is on the left. The Linux root already
        # had a different 2 GiB gap before System Recovery.
        gpt["parts"][-2]["size"] -= 2 * GIB
        done["kept"][-2]["size"] -= 2 * GIB
        node = os.path.join(self.esp, "new-macos")
        with open(node, "wb") as f:
            f.write(fx.container(fx.MAC_VOLUMES))
        new = {"node": node, "type": wd.APFS, "start": GIB + MIB, "size": 79 * GIB,
               "uuid": self.ESP[:-1] + "8"}
        gpt["parts"].insert(1, new)
        self.layout.update(self.classify(gpt, self.chosen))
        self.assertEqual(self.layout["macos"]["uuid"], new["uuid"])
        device = os.path.realpath(gpt["parts"][-2]["node"])
        # Use the actual regrow planner with the encrypted mapping's lower
        # partition as the root, without ever growing a device.
        with self.journal(json.dumps(done).encode()), \
                mock.patch.object(ar, "regrow_plan", self.regrow), \
                mock.patch.object(wd, "root_devices", return_value=[device]), \
                mock.patch.object(wd, "read_gpt", return_value=gpt), \
                mock.patch("builtins.input", return_value=self.confirm):
            self.assertEqual(self.cli("cancel", "--regrow", "--dry-run"), 2)
            before = json.dumps(gpt)
            self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 0, self.err.getvalue())
            self.assertIn("already in the old space", self.out.getvalue())
            self.assertEqual(ar.main(["retire-removal"]), 0, self.err.getvalue())
            self.assertEqual(self.cli("cancel", "--regrow", "--dry-run"), 0, self.err.getvalue())
            self.assertIn("Grow test-disk6", self.out.getvalue())
            self.assertEqual(json.dumps(gpt), before)
        self.assertEqual(ar.read_small_record(self.saved), self.raw.encode())

    def test_retirement_refuses_anything_else_in_the_gap_or_macos_elsewhere(self):
        done = self.retirement_fixture()
        part = {"node": "test-disk8", "type": wd.LINUX, "start": GIB, "size": 79 * GIB,
                "uuid": self.ESP[:-1] + "8"}
        self.gpt["parts"].insert(1, part)
        with self.journal(json.dumps(done).encode()):
            for kind in (wd.LINUX, wd.APFS, wd.EFI):
                part["type"] = kind
                # A generic APFS partition or even another Aurora is not macOS.
                self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 2)
            part["type"] = wd.APFS
            self.layout["macos"] = part
            for start, size in ((0, GIB), (80 * GIB, GIB), (81 * GIB, GIB), (GIB, 81 * GIB)):
                part.update(start=start, size=size)
                self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 2)
            part.update(start=GIB, size=79 * GIB, uuid=done["removedPartitionUUID"])
            self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 2)
        self.assertEqual(ar.read_small_record(self.path), self.raw.encode())

    def test_retirement_refuses_pending_claim_grow_request_or_partial_write(self):
        self.retirement_fixture()
        with mock.patch("builtins.input", side_effect=AssertionError("should refuse before confirmation")):
            for name in (wd.DONE, wd.LUKS_GROW, wd.DONE + ".tmp", wd.RECORD + ".tmp",
                         wd.LUKS_GROW + ".tmp", ar.REQUEST_DIR + "/request.json",
                         ar.REQUEST_DIR + "/restore.sh.tmp"):
                marker = self.write(name, "{}")
                self.assertEqual(ar.main(["retire-removal"]), 2)
                os.unlink(marker)
            self.layout["macos"] = {}
            self.assertEqual(ar.main(["retire-removal"]), 2)
        self.assertEqual(ar.read_small_record(self.path), self.raw.encode())

    def test_retirement_rechecks_under_lock_and_preserves_competing_records(self):
        done = self.retirement_fixture()

        def answer(prompt):
            self.write(wd.DONE, "started")
            return self.confirm

        with self.journal(json.dumps(done).encode()), mock.patch("builtins.input", side_effect=answer):
            self.assertEqual(ar.main(["retire-removal"]), 2)
        self.assertIn(wd.DONE, self.err.getvalue())
        self.assertFalse(os.path.exists(self.saved))
        self.assertEqual(ar.read_small_record(self.path), self.raw.encode())

    def test_retirement_never_overwrites_an_unrelated_backup(self):
        done = self.retirement_fixture()
        self.write(os.path.relpath(self.saved, self.esp), "other")
        with self.journal(json.dumps(done).encode()):
            self.assertEqual(ar.main(["retire-removal", "--dry-run"]), 2)
        self.assertEqual(ar.read_small_record(self.saved), b"other")
        self.assertEqual(ar.read_small_record(self.path), self.raw.encode())

    def test_retirement_retries_an_interruption_after_archiving(self):
        done = self.retirement_fixture()
        with self.journal(json.dumps(done).encode()), mock.patch("builtins.input", return_value=self.confirm):
            with mock.patch.object(os, "unlink", side_effect=OSError("interrupted")):
                self.assertEqual(ar.main(["retire-removal"]), 2)
            self.assertEqual(ar.read_small_record(self.saved), self.raw.encode())
            self.assertEqual(ar.read_small_record(self.path), self.raw.encode())
            with mock.patch.object(os, "fsync", side_effect=OSError("not durable")) as sync:
                self.assertEqual(ar.main(["retire-removal"]), 2)
                sync.assert_called_once()
            self.assertEqual(ar.read_small_record(self.path), self.raw.encode())
            self.assertEqual(ar.main(["retire-removal"]), 0)
        self.assertFalse(os.path.exists(self.path))
        self.assertEqual(ar.read_small_record(self.saved), self.raw.encode())

    def test_retirement_and_claim_never_share_the_reservation(self):
        done = self.retirement_fixture()
        with self.journal(json.dumps(done).encode()), mock.patch("builtins.input", return_value=self.confirm), \
                wd.reservation_locked(wd.RUN_DIR):
            self.assertEqual(ar.main(["retire-removal"]), 2)
            self.assertIn("Another whole-disk operation", self.err.getvalue())
            with mock.patch.object(wd, "require_enabled"), \
                    mock.patch.object(wd, "cmd_claim", side_effect=AssertionError("entered claim")):
                self.assertEqual(wd.main(["--run-dir", wd.RUN_DIR, "claim", "--yes"]), 2)
        self.assertFalse(os.path.exists(self.saved))
        self.assertEqual(ar.read_small_record(self.path), self.raw.encode())

    def test_retirement_no_confirmation_shortcut_or_disk_override(self):
        self.retirement_fixture()
        with mock.patch("builtins.input", side_effect=AssertionError("no prompt")):
            for option in ("--yes", "--replace"):
                with self.assertRaises(SystemExit) as stopped:
                    ar.main(["retire-removal", option])
                self.assertEqual(stopped.exception.code, 2)
            for override in ("--disk", "--chosen", "--esp", "--root"):
                self.assertEqual(ar.main([override, "/wrong", "retire-removal"]), 2)
        self.assertEqual(ar.read_small_record(self.path), self.raw.encode())

    def test_retirement_preserves_the_reservation_on_a_late_change(self):
        done = self.retirement_fixture()
        original = ar.read_small_record

        def change(path, sync=False):
            data = original(path, sync=sync)
            if sync and path == self.saved:
                self.write(wd.LUKS_GROW, "pending")
            return data

        with self.journal(json.dumps(done).encode()), mock.patch("builtins.input", return_value=self.confirm), \
                mock.patch.object(ar, "read_small_record", side_effect=change):
            self.assertEqual(ar.main(["retire-removal"]), 2)
        self.assertEqual(ar.read_small_record(self.path), self.raw.encode())
        self.assertEqual(ar.read_small_record(self.saved), self.raw.encode())

    def test_retirement_does_not_withdraw_if_saved_copy_disappears(self):
        done = self.retirement_fixture()
        original = ar.read_small_record

        def lose(path, sync=False):
            data = original(path, sync=sync)
            if sync and path == self.saved:
                os.unlink(path)
            return data

        with self.journal(json.dumps(done).encode()), mock.patch("builtins.input", return_value=self.confirm), \
                mock.patch.object(ar, "read_small_record", side_effect=lose):
            self.assertEqual(ar.main(["retire-removal"]), 2)
        self.assertEqual(ar.read_small_record(self.path), self.raw.encode())

    def test_recovery_can_be_pending_before_the_efi_record_exists(self):
        request = self.write(os.path.join(ar.REQUEST_DIR, "request.json"), "keep")
        with self.journal(json.dumps(dict(self.CLAIM, phase="deleting")).encode()):
            for args in (("apply", "27", "--yes"), ("apply", "27", "--dry-run"),
                         ("apply", "27", "--replace", "--yes"), ("cancel", "--regrow")):
                with self.subTest(args=args):
                    self.assertEqual(self.cli(*args), 2)
                    self.assertIn("unfinished macOS removal", self.err.getvalue())
                    self.assertTrue(os.path.exists(request))
            self.assertEqual(self.cli("cancel"), 0)
            self.assertFalse(os.path.exists(request))
            self.assertNotIn("--regrow", self.out.getvalue())

    def test_only_completed_local_journal_allows_a_restore(self):
        record = dict(self.CLAIM, phase="complete")
        with self.journal(json.dumps(record).encode()):
            self.assertEqual(self.cli("apply", "27", "--dry-run"), 0)
            self.assertEqual(self.cli("cancel", "--regrow", "--dry-run"), 0)
        for change in ({"espUUID": self.own["uuid"]}, {"installationStoreUUID": self.ESP},
                       {"phase": "unknown"}, {"schema": True}):
            with self.subTest(change=change), self.journal(json.dumps(dict(record, **change)).encode()):
                self.assertEqual(self.cli("apply", "27", "--dry-run"), 2)
        for raw in (b'{}', b'{"phase":"deleting",' + json.dumps(record).encode()[1:], b'\xff'):
            with self.journal(raw):
                self.assertEqual(self.cli("apply", "27", "--dry-run"), 2)
        with self.journal(b" " * 65537) as read:
            self.assertEqual(self.cli("apply", "27", "--dry-run"), 2)
            read.assert_not_called()

    def test_unreadable_checkpoint_cannot_establish_absence(self):
        # The block-zero tree has no journal. A later checkpoint may have one.
        image = fx.container(fx.STUB_VOLUMES, empty_system_tree=True)
        base = len(image) // fx.BS
        nx = bytearray(image[:fx.BS])
        struct.pack_into("<Q", nx, 40, base + 1)
        struct.pack_into("<I", nx, 104, 1)
        struct.pack_into("<Q", nx, 112, base)
        with open(self.own["node"], "wb") as f:
            f.write(fx._seal(nx) + image[fx.BS:] + bytes(fx.BS))
        self.assertEqual(self.cli("apply", "27", "--dry-run"), 0)
        pread = os.pread
        for short in (True, False):
            def read(fd, length, offset):
                if offset == base * fx.BS:
                    if short:
                        return b""
                    raise OSError("checkpoint read failed")
                return pread(fd, length, offset)

            with self.subTest(short=short), mock.patch.object(os, "pread", read):
                self.assertEqual(self.cli("apply", "27", "--dry-run"), 2)
                self.assertEqual(self.cli("cancel", "--regrow"), 2)
                self.assertEqual(self.cli("cancel"), 0)
                self.assertNotIn("--regrow", self.out.getvalue())

    def test_completed_removal_has_an_original_extent_and_the_partition_is_gone(self):
        done = dict(self.CLAIM, phase="complete")
        for change in ({"removedOffset": False}, {"removedSize": -4096},
                       {"removedSize": 1}, {"freeSize": 60 * GIB}, {"freeSize": 120 * GIB},
                       {"freeOffset": 2 * GIB}, {"removedContainerUUID": "invalid"}):
            with self.subTest(change=change), self.journal(json.dumps(dict(done, **change)).encode()):
                self.assertEqual(self.cli("apply", "27", "--dry-run"), 2)
                self.assertEqual(self.cli("cancel", "--regrow"), 2)
        self.parts.insert(1, {"uuid": done["removedPartitionUUID"], "start": GIB, "size": 79 * GIB})
        with self.journal(json.dumps(done).encode()):
            self.assertEqual(self.cli("apply", "27", "--dry-run"), 2)

    def test_only_missing_paths_mean_no_journal(self):
        self.assertEqual(self.cli("apply", "27", "--dry-run"), 0)
        with mock.patch.object(apfs_ro.Volume, "resolve", side_effect=apfs_ro.ApfsError("read failed")):
            self.assertEqual(self.cli("apply", "27", "--dry-run"), 2)
        with self.journal(b"{}") as read:
            read.side_effect = OSError
            self.assertEqual(self.cli("apply", "27", "--dry-run"), 2)
        self.chosen["group"] = self.ESP
        self.assertEqual(self.cli("apply", "27", "--dry-run"), 2)


class ServerErrors(unittest.TestCase):
    def test_bad_catalog_and_dist_are_refusals(self):
        with self.assertRaisesRegex(ar.Refusal, "isn't a property list"):
            ar.parse_catalog(b"<html>nope</html>", lambda u: b"")
        data, _ = catalog(PRODUCTS[:1])

        def down(url):
            raise OSError("connection reset")

        with self.assertRaisesRegex(ar.Refusal, "Couldn't read .*dist.*connection reset"):
            ar.parse_catalog(data, down)

    def test_manifest_errors_are_refusals(self):
        import apple_remote as R

        saved = R.HTTPFile

        class Broken:
            def __init__(self, url):
                raise R.RemoteError(f"{url}: server does not offer byte ranges")

        R.HTTPFile = Broken
        self.addCleanup(setattr, R, "HTTPFile", saved)
        with self.assertRaisesRegex(ar.Refusal, "Couldn't check the installer.*RemoteError"):
            ar.check_manifest(SMALL, "J314sAP")

    def test_cut_off_catalog_is_a_refusal(self):
        import http.client
        from unittest import mock

        reply = mock.MagicMock()
        reply.__enter__.return_value.read.side_effect = http.client.IncompleteRead(b"part", 10)
        with tempfile.TemporaryDirectory() as td, \
                mock.patch.object(ar.urllib.request, "urlopen", return_value=reply):
            with self.assertRaisesRegex(ar.Refusal, r"(?s)Couldn't read Apple's Software Update catalog.*IncompleteRead"):
                ar.load_catalog(refresh=True, cache=td)


class Cli(unittest.TestCase):
    def test_dfu_help_and_size(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(ar.main(["dfu-help"]), 0)
        self.assertIn("ERASES THE WHOLE DISK", out.getvalue())
        self.assertIn("REVIVE keeps your data", out.getvalue())
        self.assertEqual(ar.size_arg("80G"), 80 * GIB)
        self.assertEqual(ar.size_arg("1T"), 1 << 40)


if __name__ == "__main__":
    unittest.main()
