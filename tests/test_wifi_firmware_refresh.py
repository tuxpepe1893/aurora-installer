# SPDX-License-Identifier: MIT
"""tools/wifi-firmware: the installed macOS's Wi-Fi firmware onto the ESP.

Synthetic trees only: a fake System volume with the apfs_ro reader's API, and
an ESP whose asahi/all_firmware.tar.gz and vendorfw/ come from this
repository's asahi_firmware, as an install writes them.
"""
import contextlib
import io
import json
import os
import pathlib
import sys
import tarfile
import shutil
import tempfile
import types
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "tools" / "wifi-firmware"))

import aurora_wifi_firmware as awf  # noqa: E402
from asahi_firmware.core import FWFile, FWPackage  # noqa: E402

BOARD = "hokkaido"
MAC_BOARD = "j616s"
KEY = (MAC_BOARD, "26.2")


def wifi_tree(tag, boards=("hokkaido", "maldives")):
    """A raw /usr/share/firmware/wifi tree: {rel: bytes | ('link', target)}."""
    t = {}
    for b in boards:
        d = "C-4387__s-C2"
        t[f"{d}/{b}.trx"] = f"{tag} {b} firmware".encode()
        t[f"{d}/{b}.clmb"] = f"{tag} {b} clm".encode()
        t[f"{d}/{b}.txcb"] = f"{tag} {b} txcap".encode()
        t[f"{d}/P-{b}_M-YSBC_V-u__m-7.5.txt"] = f"boardrev=0x{len(tag):x}\nname={tag}\n".encode()
        t[f"{d}/{b}-X0.trx"] = ("link", f"{b}.trx")
    # Asahi's collection skips these directories.
    t["C-4387__s-C2/perf/hokkaido.trx"] = b"perf build"
    return t


def own_digests(tree, board="hokkaido"):
    """What all_firmware holds of a raw tree: the board's files, links as copies."""
    out = {}
    for rel, v in tree.items():
        if board in rel:
            if isinstance(v, tuple):
                v = tree[f"{rel.rsplit('/', 1)[0]}/{v[1]}"]
            out[rel] = awf.sha256(v)
    return out


class FakeVol:
    """The parts of apfs_ro.Volume the tool uses, over an in-memory tree."""

    def __init__(self, tree, name="Macintosh HD", group="11111111-2222-3333-4444-555555555555",
                 build="25C56", version="26.2"):
        self.name, self.group, self.role, self.encrypted = name, group, 1, False
        self.nodes = {2: ("dir", {})}
        self.next = 3
        plist = (b'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
                 b"<key>ProductBuildVersion</key><string>" + build.encode() + b"</string>"
                 b"<key>ProductVersion</key><string>" + version.encode() + b"</string>"
                 b"</dict></plist>")
        self._add(awf.SYSTEM_VERSION, plist)
        self._dir(awf.WIFI)
        for rel, v in tree.items():
            self._add(f"{awf.WIFI}/{rel}", v)

    def _dir(self, path):
        ino = 2
        for part in path.split("/"):
            kids = self.nodes[ino][1]
            if part not in kids:
                kids[part] = self.next
                self.nodes[self.next] = ("dir", {})
                self.next += 1
            ino = kids[part]
        return ino

    def _add(self, path, v):
        parent, name = path.rsplit("/", 1)
        d = self._dir(parent)
        self.nodes[self.next] = ("link", v[1]) if isinstance(v, tuple) else ("file", v)
        self.nodes[d][1][name] = self.next
        self.next += 1

    def kind(self, ino):
        return {"dir": 4, "file": 8, "link": 10}[self.nodes[ino][0]]

    def resolve(self, path):
        ino = 2
        for part in [p for p in path.split("/") if p]:
            node = self.nodes[ino]
            if node[0] != "dir" or part not in node[1]:
                raise awf.apfs_ro.ApfsError(f"{path}: {part} not found")
            ino = node[1][part]
        return ino, self.kind(ino)

    def children(self, ino):
        return {n: (i, self.kind(i)) for n, i in self.nodes[ino][1].items()}

    def read_file(self, ino):
        return self.nodes[ino][1]

    def readlink(self, ino):
        return self.nodes[ino][1]


class FakeContainer:
    def __init__(self, vols):
        self.vols = vols

    def volumes(self):
        return self.vols


def raw_entries(tree):
    return awf.tar_entries(tree)


def make_esp(root, tree, extra_wifi=None):
    """An ESP as an install leaves it: all_firmware with firmware/wifi/ and
    bluetooth/, vendorfw built from it plus a non-Wi-Fi file and u-boot/."""
    esp = pathlib.Path(root) / "esp"
    (esp / "asahi").mkdir(parents=True)
    with tarfile.open(esp / "asahi" / "all_firmware.tar.gz", "w:gz") as tar:
        bt = tarfile.TarInfo("firmware/bluetooth/BCM4387C2_hokkaido.bin")
        bt.size = 9
        tar.addfile(bt, io.BytesIO(b"bluetooth"))
        for ti, fd in raw_entries(tree):
            tar.addfile(ti, fd)
        other = tarfile.TarInfo("fud_firmware/j413/mtfw.bin")
        other.size = 4
        tar.addfile(other, io.BytesIO(b"mtfw"))
    raw = pathlib.Path(root) / "raw"
    for rel, v in tree.items():
        p = raw / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(v, tuple):
            os.symlink(v[1], p)
        else:
            p.write_bytes(v)
    (esp / "vendorfw").mkdir()
    pkg = FWPackage(str(esp / "vendorfw"))
    pkg.add_files(sorted(awf.converted(raw).items()))
    pkg.add_files(sorted((extra_wifi or {}).items()))
    pkg.add_file("brcm/brcmbt4387c2-apple,hokkaido-u.bin", FWFile("bt", b"bluetooth"))
    pkg.add_file("asmedia/asm2214a-apple.bin", FWFile("asm", b"asmedia"))
    pkg.add_file("apple/same-as-bt.bin", FWFile("dup", b"bluetooth"))
    pkg.close()
    (esp / "asahi" / "stub_info.json").write_text(json.dumps({"vgid": "AAAAAAAA-0000-0000-0000-000000000000"}))
    return esp


class Disk:
    """os.statvfs for an ESP of `size` bytes whose used space is what its
    files hold now, so files written or removed during a run count."""

    def __init__(self, esp, size):
        self.esp, self.size = pathlib.Path(esp), size

    def free(self):
        return max(0, self.size - awf.tree_size(self.esp))

    def statvfs(self, path):
        return types.SimpleNamespace(f_bavail=self.free(), f_frsize=1)

    def patch(self):
        return mock.patch.object(awf.os, "statvfs", side_effect=self.statvfs)


def needs(fn):
    """Runs fn() and returns what each require_space asked for, in order."""
    asked, real = [], awf.require_space

    def record(esp, need):
        asked.append(need)
        return real(esp, need)
    with mock.patch.object(awf, "require_space", side_effect=record):
        fn()
    return asked


def leave_new_copies(esp, pad=2 << 20):
    """What an interrupted commit leaves: vendorfw.new and
    all_firmware.tar.gz.new beside the current files."""
    shutil.copytree(esp / "vendorfw", esp / "vendorfw.new")
    (esp / "vendorfw.new" / "firmware.tar").write_bytes(os.urandom(pad))
    shutil.copyfile(esp / "asahi" / "all_firmware.tar.gz",
                    esp / "asahi" / "all_firmware.tar.gz.new")


class Case(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)
        self.state = self.root / "state"
        self.backups = self.root / "backups"
        self.out = []
        # Never this host's aurora-secboot.
        patcher = mock.patch.object(awf, "SECBOOT", str(self.root / "no-aurora-secboot"))
        patcher.start()
        self.addCleanup(patcher.stop)

    def tearDown(self):
        self.tmp.cleanup()

    def macos(self, tree, **kw):
        return awf.MacOS("UniversalMac_26.2_25C56_Restore.ipsw", FakeVol(tree, **kw), kw.get("build", "25C56"),
                         kw.get("version", "26.2"), MAC_BOARD)

    def update(self, esp, macos, **kw):
        kw.setdefault("probe", lambda name, text: False)
        kw.setdefault("log_text", "")
        kw.setdefault("swap", lambda a, b: False)
        return awf.update(esp, macos, BOARD, backup_root=self.backups, state_dir=self.state,
                          out=self.out.append, **kw)

    def manifest(self, esp):
        return awf.parse_manifest((esp / "vendorfw" / "manifest.txt").read_text("ascii"))


class UpdateTest(Case):
    def test_identical_does_nothing(self):
        tree = wifi_tree("old")
        esp = make_esp(self.root, tree)
        before = awf.tree_hashes(esp)
        self.assertEqual(self.update(esp, self.macos(tree)), "identical")
        self.assertEqual(awf.tree_hashes(esp), before)
        self.assertFalse(self.backups.exists())

    def test_an_esp_with_only_this_board_is_not_a_change(self):
        # The installer writes this Mac's board, macOS ships every one. This
        # board's aliases can name another board's file.
        system = wifi_tree("old")
        system["C-4387__s-C2/maldives.trx"] = system["C-4387__s-C2/hokkaido.trx"]
        system["C-4387__s-C2/hokkaido.trx"] = ("link", "maldives.trx")
        esp = make_esp(self.root, wifi_tree("old", boards=(BOARD,)))
        before = awf.tree_hashes(esp)
        # No room for a second vendorfw, and none is needed.
        with Disk(esp, awf.tree_size(esp)).patch():
            self.assertEqual(self.update(esp, self.macos(system)), "identical")
        self.assertEqual(awf.tree_hashes(esp), before)

    def test_other_boards_files_go_with_the_next_change(self):
        # An earlier version of the tool put every board's files on the ESP.
        esp = make_esp(self.root, wifi_tree("old"))
        system = wifi_tree("old", boards=("hokkaido", "maldives", "hokkaidox"))
        self.assertEqual(self.update(esp, self.macos(system)), "identical")
        # A chain of links through other boards' files, and one to nothing.
        system = wifi_tree("new", boards=("hokkaido", "maldives", "hokkaidox"))
        d = "C-4387__s-C2"
        system[f"{d}/hokkaido.trx"] = ("link", "maldives-X0.trx")
        system[f"{d}/hokkaido.sig"] = ("link", "gone.sig")
        self.assertEqual(self.update(esp, self.macos(system)), "updated")
        wifi = {k: v for k, v in self.manifest(esp).items() if k.startswith(awf.PKG_PREFIX)}
        self.assertEqual({k.split(",")[1].split(".")[0].split("-")[0] for k in wifi}, {BOARD})
        self.assertEqual(wifi["brcm/brcmfmac4387c2-pcie.apple,hokkaido.bin"],
                         awf.sha256(b"new maldives firmware"))
        raw = awf.raw_wifi(esp / "asahi" / "all_firmware.tar.gz")
        self.assertEqual(raw[f"{d}/hokkaido.trx"], awf.sha256(b"new maldives firmware"))
        self.assertEqual({rel for rel in raw if "maldives" in rel or "hokkaidox" in rel
                          or rel.endswith(".sig")}, set())
        self.assertEqual(self.update(esp, self.macos(system)), "identical")

    def test_newer_macos_replaces_only_wifi(self):
        esp = make_esp(self.root, wifi_tree("old"))
        old = self.manifest(esp)
        old_extras = awf.package_extras(esp / "vendorfw")
        new_tree = wifi_tree("new")
        self.assertEqual(self.update(esp, self.macos(new_tree)), "updated")
        new = self.manifest(esp)
        for k, v in old.items():
            if not k.startswith(awf.PKG_PREFIX):
                self.assertEqual(new[k], v, k)
        self.assertEqual(awf.package_extras(esp / "vendorfw"), old_extras)
        name = "brcm/brcmfmac4387c2-pcie.apple,hokkaido.bin"
        self.assertEqual(new[name], awf.sha256(b"new hokkaido firmware"))
        self.assertNotEqual(new[name], old[name])
        # all_firmware now carries the macOS tree, so a later rebuild agrees.
        self.assertEqual(awf.raw_wifi(esp / "asahi" / "all_firmware.tar.gz"),
                         own_digests(new_tree))
        with tarfile.open(esp / "asahi" / "all_firmware.tar.gz") as tar:
            names = tar.getnames()
        self.assertIn("firmware/bluetooth/BCM4387C2_hokkaido.bin", names)
        self.assertIn("fud_firmware/j413/mtfw.bin", names)
        # The cpio the boot unpacks holds the new file too.
        cpio = (esp / "vendorfw" / "firmware.cpio").read_bytes()
        self.assertIn(b"new hokkaido firmware", cpio)
        self.assertNotIn(b"old hokkaido firmware", cpio)
        # Backed up, and the next boot has something to verify.
        backups = list(self.backups.iterdir())
        self.assertEqual(len(backups), 1)
        self.assertEqual(awf.parse_manifest((backups[0] / "vendorfw" / "manifest.txt")
                                            .read_text("ascii")), old)
        st = awf.read_state(self.state)
        self.assertEqual(st["build"], "25C56")
        self.assertEqual(st["pending"]["expect"], {name: new[name]})
        self.assertEqual(st["pending"]["probes"], ["brcmfmac"])
        # Running again changes nothing.
        self.assertEqual(self.update(esp, self.macos(new_tree)), "identical")

    def test_ignores_macos_appledouble_metadata_in_vendorfw(self):
        esp = make_esp(self.root, wifi_tree("old"))
        vfw = esp / "vendorfw"
        (vfw / "._firmware.tar").write_bytes(b"\x00\x05\x16\x07appledouble")
        (vfw / "._manifest.txt").write_bytes(b"\x00\x05\x16\x07appledouble")
        (vfw / ".DS_Store").write_bytes(b"dsstore")
        (vfw / "u-boot" / "._asmedia").write_bytes(b"\x00\x05\x16\x07appledouble")
        old_extras = awf.package_extras(vfw)
        self.assertNotIn("._firmware.tar", old_extras)
        self.assertNotIn(".DS_Store", old_extras)
        self.assertNotIn("u-boot/._asmedia", old_extras)
        self.assertEqual(self.update(esp, self.macos(wifi_tree("new"))), "updated")
        self.assertEqual(awf.package_extras(vfw), old_extras)

    def test_files_no_converter_reads_are_not_a_change(self):
        # The installer takes its raw trees from the Recovery image, which
        # lacks files the System volume has and no converter reads.
        tree = wifi_tree("old")
        esp = make_esp(self.root, tree)
        before = awf.tree_hashes(esp)
        system = dict(tree, **{"BCM4350-Updater.hex": b"uart updater",
                               "C-4387__s-C2/hokkaido.msf": b"unused"})
        self.assertEqual(self.update(esp, self.macos(system)), "identical")
        self.assertEqual(awf.tree_hashes(esp), before)
        self.assertFalse(self.backups.exists())

    def test_raw_tree_that_converts_differently_is_rebuilt(self):
        # vendorfw already holds the new set, but all_firmware's raw tree
        # would rebuild the old one on Linux: that is a change.
        new_tree = wifi_tree("new")
        esp = make_esp(self.root / "esp-new", new_tree)
        old = make_esp(self.root / "esp-old", wifi_tree("old"))
        shutil.copyfile(old / "asahi" / "all_firmware.tar.gz",
                        esp / "asahi" / "all_firmware.tar.gz")
        self.assertEqual(self.update(esp, self.macos(new_tree)), "updated")
        self.assertEqual(awf.raw_wifi(esp / "asahi" / "all_firmware.tar.gz"),
                         own_digests(new_tree))
        self.assertEqual(self.update(esp, self.macos(new_tree)), "identical")

    def test_too_little_space_refuses_before_building_anything(self):
        esp = make_esp(self.root, wifi_tree("old", boards=(BOARD,)))
        before = awf.tree_hashes(esp)
        full = types.SimpleNamespace(f_bavail=0, f_frsize=4096)
        built = AssertionError("staged a package the ESP cannot hold")
        with mock.patch.object(awf.os, "statvfs", return_value=full), \
                mock.patch.object(awf, "rebuild_vendorfw", side_effect=built), \
                mock.patch.object(awf, "rebuild_all_firmware", side_effect=built):
            with self.assertRaises(awf.NoSpace) as refused:
                self.update(esp, self.macos(wifi_tree("new")))
        # The estimate is the size of the current package at least.
        self.assertGreaterEqual(refused.exception.need, awf.tree_size(esp / "vendorfw"))
        self.assertIn(f"{refused.exception.need:,} bytes", str(refused.exception))
        self.assertEqual(awf.tree_hashes(esp), before)
        self.assertFalse(self.backups.exists())

    def test_early_floor_does_not_count_an_all_firmware_that_shrinks(self):
        # A newer macOS that ships fewer raw files gives a smaller
        # all_firmware. Free space that fits the exact need must do.
        big = dict(wifi_tree("old"), **{"C-4387__s-C2/hokkaido.msf": os.urandom(6 << 20)})
        ref = make_esp(self.root / "ref", big)
        asked = needs(lambda: awf.update(ref, self.macos(wifi_tree("new")), BOARD,
                                         backup_root=self.root / "ref-backups",
                                         state_dir=self.root / "ref-state", out=self.out.append,
                                         swap=lambda a, b: False, probe=lambda n, t: False,
                                         log_text=""))
        self.assertEqual(len(asked), 2)
        floor, exact = asked
        self.assertLessEqual(floor, exact)
        esp = make_esp(self.root / "esp", big)
        all_fw = (esp / "asahi" / "all_firmware.tar.gz").stat().st_size
        # The floor this PR first had: the current all_firmware on top.
        self.assertGreater(awf.tree_size(esp / "vendorfw") + all_fw, exact)
        disk = Disk(esp, awf.tree_size(esp) + exact)
        with disk.patch():
            self.assertEqual(self.update(esp, self.macos(wifi_tree("new"))), "updated")
        self.assertLess((esp / "asahi" / "all_firmware.tar.gz").stat().st_size, all_fw)

    def test_new_copies_left_by_an_earlier_run_are_removed_first(self):
        esp = make_esp(self.root, wifi_tree("old"))
        ref = make_esp(self.root / "ref", wifi_tree("old"))
        exact = max(needs(lambda: awf.update(
            ref, self.macos(wifi_tree("new")), BOARD, backup_root=self.root / "ref-backups",
            state_dir=self.root / "ref-state", out=self.out.append, swap=lambda a, b: False,
            probe=lambda n, t: False, log_text="")))
        disk = Disk(esp, awf.tree_size(esp) + exact)
        leave_new_copies(esp)
        # The copies take the space the change needs.
        self.assertLess(disk.free(), exact)
        with disk.patch():
            # A dry run counts them as free and leaves them.
            self.assertEqual(self.update(esp, self.macos(wifi_tree("new")), dry_run=True),
                             "dry-run")
            self.assertTrue((esp / "vendorfw.new").exists())
            self.assertEqual(self.update(esp, self.macos(wifi_tree("new"))), "updated")
        self.assertEqual(awf.leftovers(esp), [])
        self.assertEqual(self.manifest(esp), self.manifest(ref) | self.manifest(esp))
        self.assertEqual(awf.raw_wifi(esp / "asahi" / "all_firmware.tar.gz"),
                         own_digests(wifi_tree("new")))

    def test_raw_tree_with_a_member_twice_reads_as_tar_extracts_it(self):
        tree = wifi_tree("old")
        esp = make_esp(self.root, tree)
        all_fw = esp / "asahi" / "all_firmware.tar.gz"
        with tarfile.open(all_fw, "r:gz") as src:
            members = [(m, src.extractfile(m).read() if m.isfile() else None) for m in src]
        dup = tarfile.TarInfo("firmware/wifi/C-4387__s-C2/hokkaido.trx")
        dup.size = 5
        with tarfile.open(all_fw, "w:gz") as dst:
            for m, data in members:
                if m.name == dup.name:
                    stale = tarfile.TarInfo(m.name)
                    stale.size = 5
                    dst.addfile(stale, io.BytesIO(b"stale"))
                dst.addfile(m, io.BytesIO(data) if data is not None else None)
        before = awf.tree_hashes(esp)
        self.assertEqual(self.update(esp, self.macos(tree)), "identical")
        self.assertEqual(awf.tree_hashes(esp), before)

    def hard_link_esp(self, member, linkname, before=()):
        """An ESP whose all_firmware stores member as a hard link to
        linkname, as the installer stores the copies of a file; the macOS
        tree has hokkaido-X1.trx, a second copy of hokkaido.trx. before:
        (name, type, linkname) members put first in the archive."""
        tree = wifi_tree("old")
        tree["C-4387__s-C2/hokkaido-X1.trx"] = tree["C-4387__s-C2/hokkaido.trx"]
        esp = make_esp(self.root, tree)
        all_fw = esp / "asahi" / "all_firmware.tar.gz"
        with tarfile.open(all_fw, "r:gz") as src:
            members = [(m, src.extractfile(m).read() if m.isfile() else None) for m in src]
        with tarfile.open(all_fw, "w:gz") as dst:
            for name, kind, target in before:
                ti = tarfile.TarInfo(name)
                ti.type, ti.linkname = kind, target
                ti.mode = 0o755 if kind == tarfile.DIRTYPE else 0o644
                dst.addfile(ti)
            for m, data in members:
                if m.name == "firmware/wifi/C-4387__s-C2/" + member:
                    m.type, m.linkname, m.size, data = tarfile.LNKTYPE, linkname, 0, None
                dst.addfile(m, io.BytesIO(data) if data is not None else None)
        return esp, tree

    def test_raw_tree_with_a_hard_link_reads_as_tar_extracts_it(self):
        esp, tree = self.hard_link_esp("hokkaido.trx",
                                       "firmware/wifi/C-4387__s-C2/hokkaido-X1.trx")
        all_fw = esp / "asahi" / "all_firmware.tar.gz"
        self.assertEqual(awf.raw_wifi(all_fw), awf.tree_digest(tree))
        before = awf.tree_hashes(esp)
        self.assertEqual(self.update(esp, self.macos(tree)), "identical")
        self.assertEqual(awf.tree_hashes(esp), before)

    def test_raw_tree_with_a_hard_link_to_nothing_is_rebuilt_not_a_crash(self):
        esp, tree = self.hard_link_esp("hokkaido.clmb", "firmware/wifi/C-4387__s-C2/gone.clmb")
        self.assertNotIn("C-4387__s-C2/hokkaido.clmb",
                         awf.raw_wifi(esp / "asahi" / "all_firmware.tar.gz"))
        self.assertEqual(self.update(esp, self.macos(tree)), "updated")
        self.assertEqual(awf.raw_wifi(esp / "asahi" / "all_firmware.tar.gz"),
                         own_digests(tree))

    def assert_bad_hard_link_is_rebuilt(self, linkname, before=()):
        esp, tree = self.hard_link_esp("hokkaido.clmb", linkname, before)
        all_fw = esp / "asahi" / "all_firmware.tar.gz"
        self.assertNotIn("C-4387__s-C2/hokkaido.clmb", awf.raw_wifi(all_fw))
        self.assertEqual(self.update(esp, self.macos(tree)), "updated")
        self.assertEqual(awf.raw_wifi(all_fw), own_digests(tree))

    def test_hard_link_to_a_directory_is_rebuilt_not_a_crash(self):
        self.assert_bad_hard_link_is_rebuilt("firmware/wifi/C-4387__s-C2")

    def test_hard_link_to_a_device_is_rebuilt_not_a_crash(self):
        self.assert_bad_hard_link_is_rebuilt(
            "firmware/dev0", before=[("firmware/dev0", tarfile.CHRTYPE, "")])

    def test_hard_link_to_a_symlink_loop_is_rebuilt_not_a_crash(self):
        self.assert_bad_hard_link_is_rebuilt(
            "firmware/loop1", before=[("firmware/loop1", tarfile.SYMTYPE, "loop2"),
                                      ("firmware/loop2", tarfile.SYMTYPE, "loop1")])

    def test_hard_link_loop_is_rebuilt_not_a_crash(self):
        self.assert_bad_hard_link_is_rebuilt(
            "firmware/hl1", before=[("firmware/hl1", tarfile.LNKTYPE, "firmware/hl2"),
                                    ("firmware/hl2", tarfile.LNKTYPE, "firmware/hl1")])

    def test_hard_link_chain_to_a_file_reads_as_the_file(self):
        # hokkaido.trx -> hl1 -> hokkaido-X1.trx; hl1 goes in just before
        # hokkaido.trx, after its own target.
        esp, tree = self.hard_link_esp("hokkaido.trx", "firmware/hl1")
        all_fw = esp / "asahi" / "all_firmware.tar.gz"
        with tarfile.open(all_fw, "r:gz") as src:
            members = [(m, src.extractfile(m).read() if m.isfile() else None) for m in src]
        with tarfile.open(all_fw, "w:gz") as dst:
            for m, data in members:
                if m.name == "firmware/wifi/C-4387__s-C2/hokkaido.trx":
                    ti = tarfile.TarInfo("firmware/hl1")
                    ti.type, ti.linkname = tarfile.LNKTYPE, \
                        "firmware/wifi/C-4387__s-C2/hokkaido-X1.trx"
                    dst.addfile(ti)
                dst.addfile(m, io.BytesIO(data) if data is not None else None)
        self.assertEqual(awf.raw_wifi(all_fw), awf.tree_digest(tree))
        self.assertEqual(self.update(esp, self.macos(tree)), "identical")

    def test_aliases_are_read_once(self):
        tree = wifi_tree("old")
        raw = self.root / "raw"
        for rel, v in tree.items():
            path = raw / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            if isinstance(v, tuple):
                os.symlink(v[1], path)
            else:
                path.write_bytes(v)
        real_open, opened = open, []

        def counting_open(path, *a, **kw):
            opened.append(os.path.realpath(path))
            return real_open(path, *a, **kw)
        with mock.patch("builtins.open", side_effect=counting_open):
            files = awf.converted(raw)
        self.assertEqual(len(opened), len(set(opened)))
        # A file and its aliases share one data object.
        by_file = {}
        for f in files.values():
            by_file.setdefault(os.path.realpath(raw / f.name), set()).add(id(f.data))
        self.assertEqual([len(ids) for ids in by_file.values()], [1] * len(by_file))
        self.assertEqual({k: f.sha for k, f in files.items()},
                         {k: f.sha for k, f in awf.converted(raw).items()})

    def test_raw_tree_that_does_not_convert_is_rebuilt_not_a_crash(self):
        tree = wifi_tree("old")
        esp = make_esp(self.root, tree)
        real = awf.BroadcomWiFi.convert

        def convert(part, staged):
            if any("raw-" in pathlib.Path(p).name for p in staged.values()):
                raise ValueError("a converter bug the raw tree trips")
            return real(part, staged)
        with mock.patch.object(awf.BroadcomWiFi, "convert", convert):
            self.assertEqual(self.update(esp, self.macos(tree)), "updated")
        self.assertEqual(awf.raw_wifi(esp / "asahi" / "all_firmware.tar.gz"),
                         own_digests(tree))

    def test_raw_tree_that_does_not_read_is_not_a_crash(self):
        esp = make_esp(self.root, wifi_tree("old"))
        part = awf.radio_parts(self.manifest(esp), BOARD)[0]
        self.assertEqual(part.key, "wifi")
        all_fw = esp / "asahi" / "all_firmware.tar.gz"
        data = all_fw.read_bytes()
        for bad in (data[:len(data) // 2], data[:10] + bytes(len(data) - 10), b"not gzip"):
            all_fw.write_bytes(bad)
            out = self.root / f"x{len(bad)}"
            out.mkdir()
            self.assertFalse(awf.raw_converts_to(all_fw, part, {}, out), len(bad))
        # The update refuses (a rebuild could not carry the archive's other
        # members over) instead of failing with an internal error.
        with self.assertRaisesRegex(awf.Refused, "does not read"):
            self.update(esp, self.macos(wifi_tree("new")))
        self.assertFalse(self.backups.exists())

    def test_esp_digest_follows_the_wifi_set_only(self):
        esp = make_esp(self.root, wifi_tree("old"))
        before = awf.esp_wifi_digest(esp)
        self.assertIsNotNone(before)
        self.update(esp, self.macos(wifi_tree("new")))
        after = awf.esp_wifi_digest(esp)
        self.assertNotEqual(before, after)
        self.assertEqual(self.update(esp, self.macos(wifi_tree("new"))), "identical")
        self.assertEqual(awf.esp_wifi_digest(esp), after)

    def test_package_matches_a_full_rebuild(self):
        """vendorfw after the update equals what asahi_firmware builds from
        the updated tree (Wi-Fi first, then the rest)."""
        esp = make_esp(self.root, wifi_tree("old"))
        new_tree = wifi_tree("new")
        self.update(esp, self.macos(new_tree))
        ref = make_esp(self.root / "ref", wifi_tree("new", boards=(BOARD,)))
        self.assertEqual((esp / "vendorfw" / "manifest.txt").read_text(),
                         (ref / "vendorfw" / "manifest.txt").read_text())

    def test_dry_run_changes_nothing(self):
        esp = make_esp(self.root, wifi_tree("old"))
        before = awf.tree_hashes(esp)
        self.assertEqual(self.update(esp, self.macos(wifi_tree("new")), dry_run=True), "dry-run")
        self.assertEqual(awf.tree_hashes(esp), before)
        self.assertEqual(awf.read_state(self.state), {})

    def test_refuses_macos_without_this_board(self):
        esp = make_esp(self.root, wifi_tree("old"))
        before = awf.tree_hashes(esp)
        with self.assertRaisesRegex(awf.Refused, "lacks what this Mac loads"):
            self.update(esp, self.macos(wifi_tree("new", boards=("maldives",))))
        self.assertEqual(awf.tree_hashes(esp), before)

    def test_refuses_esp_without_board(self):
        esp = make_esp(self.root, wifi_tree("old", boards=("maldives",)))
        with self.assertRaisesRegex(awf.Refused, "no Wi-Fi firmware for this Mac's board"):
            self.update(esp, self.macos(wifi_tree("new")))

    def test_failed_swap_leaves_esp(self):
        esp = make_esp(self.root, wifi_tree("old"))
        before = awf.tree_hashes(esp)
        calls = []

        def bad_swap(a, b):
            calls.append(b)
            if str(b).endswith("vendorfw"):
                raise OSError("simulated failure")
            return False
        with self.assertRaisesRegex(awf.Refused, "undone"):
            awf.update(esp, self.macos(wifi_tree("new")), BOARD, backup_root=self.backups,
                       state_dir=self.state, out=self.out.append, swap=bad_swap)
        self.assertEqual(awf.tree_hashes(esp), before)
        self.assertFalse((esp / "vendorfw.new").exists())


class VerifyRevertTest(Case):
    def changed(self):
        esp = make_esp(self.root, wifi_tree("old"))
        old = awf.tree_hashes(esp)
        self.update(esp, self.macos(wifi_tree("new")))
        st = awf.read_state(self.state)
        st["pending"]["boot_id"] = "an earlier boot"
        awf.write_state(st, self.state)
        return esp, old, st

    UP_LINE = ("brcmfmac: brcmf_c_preinit_dcmds: Firmware: BCM4387/7 wl0: Sep 22 2025 22:41:34 "
               "version 20.131.4.0.8.7.215 FWID 01-45655c04\n")

    def test_verified_boot_clears_pending(self):
        esp, _, st = self.changed()
        r = awf.verify(st, esp, out=self.out.append, log_text=self.UP_LINE, wait=0,
                       unpacked_sha=lambda n: st["pending"]["expect"][n], state_dir=self.state,
                       swap=lambda a, b: False)
        self.assertEqual(r, "ok")
        st = awf.read_state(self.state)
        self.assertNotIn("pending", st)
        self.assertEqual(st["firmware"], "20.131.4.0.8.7.215")

    def test_dead_firmware_reverts(self):
        esp, old, st = self.changed()
        text = "brcmfmac 0000:01:00.0: brcmf_pcie_setup: Dongle setup failed\n"
        r = awf.verify(st, esp, out=self.out.append, log_text=text, wait=0,
                       unpacked_sha=lambda n: st["pending"]["expect"][n], state_dir=self.state,
                       swap=lambda a, b: False)
        self.assertEqual(r, "reverted")
        self.assertEqual(awf.tree_hashes(esp), old)
        self.assertEqual(awf.read_state(self.state)["refused_build"], "25C56")

    def test_no_report_reverts(self):
        esp, old, st = self.changed()
        r = awf.verify(st, esp, out=self.out.append, log_text="", wait=0,
                       unpacked_sha=lambda n: st["pending"]["expect"][n], state_dir=self.state,
                       swap=lambda a, b: False)
        self.assertEqual(r, "reverted")
        self.assertEqual(awf.tree_hashes(esp), old)

    def test_same_boot_waits(self):
        esp, _, st = self.changed()
        st["pending"]["boot_id"] = "boot-that-changed-it"
        with mock.patch.object(awf, "boot_id", return_value="boot-that-changed-it"):
            self.assertEqual(awf.verify(st, esp, log_text="", wait=0, state_dir=self.state),
                             "waiting")

    def test_revert_by_hand(self):
        esp, old, _ = self.changed()
        awf.revert(esp, out=self.out.append, swap=lambda a, b: False, backup_root=self.backups)
        self.assertEqual(awf.tree_hashes(esp), old)


KVER = "6.18.4-400.aurora.fc44.aarch64"
KVER2 = "6.18.5-400.aurora.fc44.aarch64"
FAKE_SECBOOT = """#!/bin/sh
d=$(dirname "$0")
case "$1" in
  status) cat "$d/status.json" ;;
  hook) echo "$*" >> "$d/hooks"
        if [ "$(cat "$d/hook-status")" != 0 ] || grep -qxF "$3" "$d/hook-fail" 2>/dev/null; then exit 1; fi ;;
  *) exit 2 ;;
esac
"""


class FakeSecboot:
    """aurora-secboot's status --json and hook add, set up for an ESP."""

    def __init__(self, case, esp):
        self.dir = case.root / "secboot"
        self.keys = self.dir / "keys"
        self.keys.mkdir(parents=True, mode=0o700)
        self.pin = self.keys / "vendorfw.sha256"
        self.pin.write_text(archive_pin(esp))
        cli = self.dir / "aurora-secboot"
        cli.write_text(FAKE_SECBOOT)
        cli.chmod(0o755)
        self.status(esp=str(esp))
        self.fail_hooks(False)
        patcher = mock.patch.object(awf, "SECBOOT", str(cli))
        patcher.start()
        case.addCleanup(patcher.stop)

    def status(self, esp, present=True, kernels=(KVER,)):
        (self.dir / "status.json").write_text(json.dumps({
            "config_present": present, "key_dir": str(self.keys), "esp": esp,
            "ukis": [{"kernel": k, "path": f"{k}.efi"} for k in kernels]
            + [{"kernel": None, "path": "other.efi"}]}))

    def fail_hook(self, kver):
        """Only kver's rebuild fails (None: none does)."""
        (self.dir / "hook-fail").write_text(f"{kver}\n" if kver else "")

    def fail_hooks(self, fail):
        (self.dir / "hook-status").write_text("1" if fail else "0")

    def hooks(self):
        log = self.dir / "hooks"
        return log.read_text().splitlines() if log.exists() else []

    def pinned(self):
        return self.pin.read_text()


def archive_pin(esp):
    return "sha256:" + awf.file_sha256(esp / "vendorfw" / "firmware.cpio") + "\n"


def edit_tar(path, name, data):
    """Rewrite one member of a tar in place, as someone with the ESP could."""
    with tarfile.open(path) as tar:
        members = [(m, tar.extractfile(m).read() if m.isfile() else None) for m in tar.getmembers()]
    with tarfile.open(path, "w") as tar:
        for m, body in members:
            if m.name == name:
                body, m.size = data, len(data)
            tar.addfile(m, io.BytesIO(body) if body is not None else None)


class SecureBootTest(Case):
    """A signed boot uses only the archive its UKI names; a change must follow there."""

    def setUp(self):
        super().setUp()
        self.esp = make_esp(self.root, wifi_tree("old"))
        self.old = archive_pin(self.esp)
        self.secboot = FakeSecboot(self, self.esp)

    def test_update_pins_the_new_archive_and_rebuilds_each_uki(self):
        self.assertEqual(self.update(self.esp, self.macos(wifi_tree("new"))), "updated")
        self.assertNotEqual(archive_pin(self.esp), self.old)
        self.assertEqual(self.secboot.pinned(), archive_pin(self.esp))
        self.assertEqual(self.secboot.pin.stat().st_mode & 0o777, 0o600)
        self.assertEqual(sorted(p.name for p in self.secboot.keys.iterdir()), ["vendorfw.sha256"])
        self.assertEqual(self.secboot.hooks(), [f"hook add {KVER}"])
        backups = list(self.backups.glob("*/vendorfw.sha256"))
        self.assertEqual([b.read_text() for b in backups], [self.old], "the backup keeps the pin it matched")

    def refused(self, why):
        before = awf.tree_hashes(self.esp)
        with self.assertRaisesRegex(awf.Refused, why):
            self.update(self.esp, self.macos(wifi_tree("new")))
        self.assertEqual(awf.tree_hashes(self.esp), before)
        self.assertEqual(self.secboot.hooks(), [])

    def test_an_edited_firmware_tar_is_not_built_on(self):
        # Boots use only firmware.cpio, so an edited firmware.tar goes unnoticed
        # until a rebuild keeps its files; then the pin would bless them.
        edit_tar(self.esp / "vendorfw" / "firmware.tar", "asmedia/asm2214a-apple.bin", b"planted")
        self.refused("firmware.tar does not hold what the pinned firmware.cpio holds")
        self.assertEqual(self.secboot.pinned(), self.old)

    def test_an_archive_signed_boots_refuse_is_not_built_on(self):
        with open(self.esp / "vendorfw" / "firmware.cpio", "ab") as f:
            f.write(bytes(4))
        self.refused("is not the archive aurora-secboot's pin names")
        self.assertEqual(self.secboot.pinned(), self.old)

    def test_an_edited_manifest_is_not_built_on(self):
        manifest = self.esp / "vendorfw" / "manifest.txt"
        manifest.write_text(manifest.read_text() + "FILE planted.bin SHA256 " + "0" * 64 + "\n")
        self.refused("is not the manifest in the pinned firmware.cpio")

    def test_a_pinned_none_is_not_replaced(self):
        # The owner pinned no archive; a new one needs them to remove the pin.
        self.secboot.pin.write_text("none\n")
        self.refused("not an archive digest")
        self.assertEqual(self.secboot.pinned(), "none\n")

    def test_an_esp_that_changes_after_the_commit_is_not_pinned(self):
        cpio = self.esp / "vendorfw" / "firmware.cpio"
        with mock.patch.object(awf, "prune_backups", side_effect=lambda *a, **k: cpio.write_bytes(b"swapped")), \
                self.assertRaisesRegex(awf.Unbound, "not the one this tool built or checked"):
            self.update(self.esp, self.macos(wifi_tree("new")))
        self.assertEqual(self.secboot.pinned(), self.old)
        self.assertEqual(self.secboot.hooks(), [])

    def changed(self):
        self.update(self.esp, self.macos(wifi_tree("new")))
        st = awf.read_state(self.state)
        st["pending"]["boot_id"] = "an earlier boot"
        return st, pathlib.Path(st["pending"]["backup"])

    def dead_boot(self, st):
        return awf.verify(st, self.esp, out=self.out.append, log_text="", wait=0,
                          unpacked_sha=lambda n: st["pending"]["expect"][n], state_dir=self.state,
                          swap=lambda a, b: False)

    def test_a_tampered_backup_is_not_restored(self):
        st, backup = self.changed()
        new, pinned = awf.tree_hashes(self.esp), self.secboot.pinned()
        edit_tar(backup / "vendorfw" / "firmware.tar", "asmedia/asm2214a-apple.bin", b"planted")
        with self.assertRaisesRegex(awf.Refused, "does not hold what the pinned firmware.cpio holds"):
            self.dead_boot(st)
        self.assertEqual(awf.tree_hashes(self.esp), new)
        self.assertEqual(self.secboot.pinned(), pinned)

    def test_a_backup_without_its_pin_is_restored_but_not_pinned(self):
        st, backup = self.changed()
        pinned = self.secboot.pinned()
        (backup / "vendorfw.sha256").unlink()
        with self.assertRaisesRegex(awf.Unbound, "backed up without a secure boot pin"):
            self.dead_boot(st)
        self.assertEqual(archive_pin(self.esp), self.old, "the files are back")
        self.assertEqual(self.secboot.pinned(), pinned, "but not pinned")
        self.assertEqual(awf.read_state(self.state)["result"], "reverted")

    def test_failed_rebuild_names_the_command_and_keeps_the_boot_check(self):
        self.secboot.fail_hooks(True)
        with self.assertRaisesRegex(awf.Unbound, f"'aurora-secboot hook add {KVER}' succeeds") as cm:
            self.update(self.esp, self.macos(wifi_tree("new")))
        self.assertFalse(awf.remembered(cm.exception))
        self.assertEqual(self.secboot.pinned(), archive_pin(self.esp))
        # The next boot still checks the change and can put it back.
        self.assertIn("pending", awf.read_state(self.state))

    def test_boot_check_revert_pins_the_previous_archive(self):
        self.update(self.esp, self.macos(wifi_tree("new")))
        st = awf.read_state(self.state)
        st["pending"]["boot_id"] = "an earlier boot"
        r = awf.verify(st, self.esp, out=self.out.append, log_text="", wait=0,
                       unpacked_sha=lambda n: st["pending"]["expect"][n], state_dir=self.state,
                       swap=lambda a, b: False)
        self.assertEqual(r, "reverted")
        self.assertEqual(archive_pin(self.esp), self.old)
        self.assertEqual(self.secboot.pinned(), self.old)
        self.assertEqual(self.secboot.hooks(), [f"hook add {KVER}"] * 2)

    def test_a_failed_second_uki_rebuild_is_finished_by_the_next_run(self):
        self.secboot.status(esp=str(self.esp), kernels=(KVER, KVER2))
        self.secboot.fail_hook(KVER2)
        with self.assertRaisesRegex(awf.Unbound, f"'aurora-secboot hook add {KVER2}' succeeds"):
            self.update(self.esp, self.macos(wifi_tree("new")))
        new = archive_pin(self.esp)
        st = awf.read_state(self.state)
        # Not complete: the entry names the archive the pin and UKIs must follow.
        self.assertEqual((st["rebind"]["digest"], st["rebind"]["previous"]),
                         (new.strip()[len("sha256:"):], self.old.strip()[len("sha256:"):]))
        self.assertEqual(st["result"], "updated")
        self.assertIn("pending", st)
        self.assertEqual(self.secboot.hooks(), [f"hook add {KVER}", f"hook add {KVER2}"])
        # Still failing: the entry stays.
        with self.assertRaises(awf.Unbound):
            awf.resume_rebind(self.esp, st, self.state, self.out.append)
        self.assertIn("rebind", awf.read_state(self.state))
        # Fixed: the next run finishes it, and the boot check starts at the next boot.
        self.secboot.fail_hook(None)
        with mock.patch.object(awf, "boot_id", return_value="the boot that finished it"):
            st = awf.resume_rebind(self.esp, awf.read_state(self.state), self.state, self.out.append)
        self.assertNotIn("rebind", st)
        self.assertNotIn("rebind", awf.read_state(self.state))
        self.assertEqual(st["pending"]["boot_id"], "the boot that finished it")
        self.assertEqual(self.secboot.pinned(), new)
        self.assertEqual(self.secboot.hooks()[-2:], [f"hook add {KVER}", f"hook add {KVER2}"])

    def test_finishing_a_rebind_commits_the_boot_check_with_it(self):
        self.secboot.status(esp=str(self.esp), kernels=(KVER, KVER2))
        self.secboot.fail_hook(KVER2)
        with self.assertRaises(awf.Unbound):
            self.update(self.esp, self.macos(wifi_tree("new")))
        st = awf.read_state(self.state)
        st["pending"]["boot_id"] = "an earlier boot"
        awf.write_state(st, self.state)
        self.secboot.fail_hook(None)
        writes = []
        real = awf.write_state
        def record(state, state_dir=None):
            writes.append(json.loads(json.dumps(state)))
            real(state, state_dir)
        with mock.patch.object(awf, "boot_id", return_value="the boot that finished it"), \
                mock.patch.object(awf, "write_state", side_effect=record):
            awf.resume_rebind(self.esp, awf.read_state(self.state), self.state, self.out.append)
        # No write leaves the record cleared with the earlier boot still named.
        for w in writes:
            if "rebind" not in w and w.get("pending"):
                self.assertEqual(w["pending"]["boot_id"], "the boot that finished it")
        self.assertEqual(len(writes), 1, "cleared and restarted in one durable write")

    def test_a_failed_rollback_rebind_is_retried_until_it_succeeds(self):
        self.secboot.status(esp=str(self.esp), kernels=(KVER, KVER2))
        st, backup = self.changed()
        self.assertNotIn("rebind", awf.read_state(self.state), "the update completed")
        self.secboot.fail_hook(KVER2)
        with self.assertRaisesRegex(awf.Unbound, f"hook add {KVER2}"):
            self.dead_boot(st)
        st = awf.read_state(self.state)
        self.assertEqual(archive_pin(self.esp), self.old, "the previous files are back")
        self.assertEqual(st["result"], "reverted")
        self.assertNotIn("pending", st)
        # The retry state survives: the pin and UKIs must follow the restored archive.
        self.assertEqual(st["rebind"]["digest"], self.old.strip()[len("sha256:"):])
        self.secboot.fail_hook(None)
        st = awf.resume_rebind(self.esp, st, self.state, self.out.append)
        self.assertNotIn("rebind", st)
        self.assertEqual(self.secboot.pinned(), self.old)
        self.assertEqual(self.secboot.hooks()[-2:], [f"hook add {KVER}", f"hook add {KVER2}"])

    def test_the_intent_is_recorded_before_the_esp_changes(self):
        seen = []
        swap = lambda a, b: seen.append(awf.read_state(self.state).get("rebind")) or False
        self.assertEqual(self.update(self.esp, self.macos(wifi_tree("new")), swap=swap), "updated")
        new = archive_pin(self.esp).strip()[len("sha256:"):]
        self.assertTrue(seen)
        self.assertTrue(all(r and r["digest"] == new and r["previous"] == self.old.strip()[7:] for r in seen))
        # The boot check's revert, too.
        st = awf.read_state(self.state)
        st["pending"]["boot_id"] = "an earlier boot"
        seen.clear()
        awf.verify(st, self.esp, out=self.out.append, log_text="", wait=0,
                   unpacked_sha=lambda n: st["pending"]["expect"][n], state_dir=self.state, swap=swap)
        self.assertTrue(seen)
        self.assertTrue(all(r and r["digest"] == self.old.strip()[7:] and r["previous"] == new for r in seen))

    def test_a_state_write_cut_off_after_the_swap_is_reconciled(self):
        # The ESP holds the new archive, but the state write that records the
        # change never happened: the intent written before the swap remains.
        real = awf.write_state
        calls = []

        def cut(state, state_dir=None):
            calls.append(1)
            if len(calls) == 2:     # 1: the intent; 2: the change's record
                raise OSError("power lost")
            real(state, state_dir)
        with mock.patch.object(awf, "write_state", cut), self.assertRaises(OSError):
            self.update(self.esp, self.macos(wifi_tree("new")))
        new = archive_pin(self.esp)
        self.assertNotEqual(new, self.old)
        self.assertEqual(self.secboot.pinned(), self.old, "nothing pinned yet")
        self.assertNotIn("pending", awf.read_state(self.state), "the change was never recorded")
        with mock.patch.object(awf, "boot_id", return_value="the boot that resumed"):
            st = awf.resume_rebind(self.esp, awf.read_state(self.state), self.state, self.out.append)
        self.assertNotIn("rebind", st)
        self.assertEqual(self.secboot.pinned(), new)
        self.assertEqual(self.secboot.hooks(), [f"hook add {KVER}"])
        # The change is recorded as if the write had happened: its boot check
        # runs at the next boot and can put the backup back.
        self.assertEqual(st["result"], "updated")
        pend = st["pending"]
        self.assertEqual(pend["boot_id"], "the boot that resumed")
        self.assertEqual(archive_pin(pathlib.Path(pend["backup"])), self.old)
        self.assertTrue(pend["expect"])
        self.assertEqual(st, awf.read_state(self.state))
        pend["boot_id"] = "an earlier boot"
        self.assertEqual(self.dead_boot(st), "reverted")
        self.assertEqual(archive_pin(self.esp), self.old)
        self.assertEqual(self.secboot.pinned(), self.old)

    def test_a_revert_whose_state_write_was_cut_off_is_recorded(self):
        st, backup = self.changed()
        real = awf.write_state
        calls = []

        def cut(state, state_dir=None):
            calls.append(1)
            if len(calls) == 2:     # 1: the intent; 2: the revert's record
                raise OSError("power lost")
            real(state, state_dir)
        with mock.patch.object(awf, "write_state", cut), self.assertRaises(OSError):
            self.dead_boot(st)
        self.assertEqual(archive_pin(self.esp), self.old, "the previous files are back")
        self.assertIn("pending", awf.read_state(self.state))
        st = awf.resume_rebind(self.esp, awf.read_state(self.state), self.state, self.out.append)
        self.assertNotIn("pending", st, "no boot check for files that are gone")
        self.assertEqual(st["result"], "reverted")
        self.assertEqual(st["refused_build"], "25C56")
        self.assertEqual(self.secboot.pinned(), self.old)
        self.assertEqual(self.secboot.hooks()[-1], f"hook add {KVER}")

    def test_the_state_file_is_synced(self):
        synced = []
        real = os.fsync
        with mock.patch.object(awf.os, "fsync", side_effect=lambda fd: synced.append(fd) or real(fd)):
            awf.write_state({"x": 1}, self.state)
        self.assertGreaterEqual(len(synced), 2, "the file and its directory")

    def test_a_swap_that_failed_binds_the_previous_archive(self):
        def boom(*a, **k):
            raise OSError("ESP write failed")
        with mock.patch.object(awf, "commit", boom), self.assertRaises(OSError):
            self.update(self.esp, self.macos(wifi_tree("new")))
        self.assertEqual(archive_pin(self.esp), self.old)
        self.assertIn("rebind", awf.read_state(self.state))
        st = awf.resume_rebind(self.esp, awf.read_state(self.state), self.state, self.out.append)
        self.assertNotIn("rebind", st)
        self.assertEqual(self.secboot.pinned(), self.old)

    def test_unconfigured_secure_boot_or_another_esp_is_left_alone(self):
        self.secboot.status(esp=str(self.esp), present=False)
        self.update(self.esp, self.macos(wifi_tree("new")))
        self.assertEqual(self.secboot.pinned(), self.old)
        other = self.root / "other-esp"
        other.mkdir()
        self.secboot.status(esp=str(other))
        awf.rebind_secure_boot(self.esp, None, self.out.append)
        self.assertEqual(self.secboot.pinned(), self.old)
        self.assertEqual(self.secboot.hooks(), [])
        self.assertIn(f"aurora-secboot uses another ESP ({other}); its vendor firmware pin is left alone",
                      self.out)


class BootNetworkTest(unittest.TestCase):
    def test_unit_starts_without_pulling_in_network_startup(self):
        unit = ROOT / "tools/wifi-firmware/aurora-wifi-firmware.service"
        lines = unit.read_text().splitlines()
        after = set()
        for line in lines:
            key, _, value = line.partition("=")
            if key == "After":
                after.update(value.split())
            if key in ("After", "Wants", "Requires", "BindsTo"):
                self.assertNotIn("network-online.target", value.split())
                self.assertNotIn("NetworkManager-wait-online.service", value.split())
        self.assertTrue({"multi-user.target", "local-fs.target", "network.target"} <= after)
        self.assertIn("WantedBy=multi-user.target", lines)
        self.assertIn("Type=exec", lines)
        self.assertIn("ExecStart=/usr/bin/aurora-wifi-firmware boot", lines)
        self.assertIn("SuccessExitStatus=1 2", lines)

    def test_uses_distribution_wait_and_tolerates_a_failed_job(self):
        with mock.patch.object(awf.subprocess, "run", return_value=types.SimpleNamespace(returncode=1)) as run:
            awf.wait_for_network()
        run.assert_called_once_with(["systemctl", "--no-ask-password", "--job-mode=fail",
                                     "start", "network-online.target"], check=False)

    def test_missing_systemctl_does_not_prevent_the_read(self):
        with mock.patch.object(awf.subprocess, "run", side_effect=FileNotFoundError()), \
                self.assertLogs(awf.log, level="WARNING"):
            awf.wait_for_network()


class MainTest(Case):
    """The commands as the boot unit and a person run them."""

    def setUp(self):
        super().setUp()
        self.esp = make_esp(self.root, wifi_tree("old"))
        self.mac = self.macos(wifi_tree("new"))
        wait = mock.patch.object(awf, "wait_for_network")
        self.wait = wait.start()
        self.addCleanup(wait.stop)
        self.saved = {k: getattr(awf, k) for k in ("STATE_DIR", "BACKUP_ROOT", "wifi_board",
                                                   "restore_image", "exchange", "verify",
                                                   "mac_board", "os_fw_version")}
        awf.STATE_DIR, awf.BACKUP_ROOT = self.state, self.backups
        awf.wifi_board = lambda dt=None: BOARD
        awf.restore_image = lambda **kw: [self.mac]
        awf.mac_board, awf.os_fw_version = (lambda dt=None: MAC_BOARD), (lambda dt=None: "26.2")
        awf.exchange = lambda a, b: False
        self.geteuid = awf.os.geteuid
        awf.os.geteuid = lambda: 0

    def tearDown(self):
        for k, v in self.saved.items():
            setattr(awf, k, v)
        awf.os.geteuid = self.geteuid
        super().tearDown()

    def run_main(self, *argv):
        with open(os.devnull, "w") as null:
            old = sys.stdout, sys.stderr
            sys.stdout = sys.stderr = null
            try:
                return awf.main(["--esp", str(self.esp), *argv])
            finally:
                sys.stdout, sys.stderr = old

    def test_boot_updates_then_skips_a_checked_build(self):
        self.assertEqual(self.run_main("boot"), 0)
        st = awf.read_state()
        self.assertEqual(st["result"], "updated")
        # The next boot: brcmfmac came up with the new file.
        awf.verify = lambda state, esp, **kw: self.saved["verify"](
            dict(state, pending=dict(state["pending"], boot_id="earlier")), esp,
            log_text=VerifyRevertTest.UP_LINE, wait=0,
            unpacked_sha=lambda n: state["pending"]["expect"][n], swap=lambda a, b: False)
        self.assertEqual(self.run_main("boot"), 0)
        awf.verify = self.saved["verify"]
        st = awf.read_state()
        self.assertEqual(st["result"], "verified")
        self.assertEqual(st["esp_wifi"], awf.esp_wifi_digest(self.esp))
        # Later boots do not read the macOS tree again.
        with mock.patch.object(awf, "stage_tree",
                               side_effect=AssertionError("the macOS tree was read again")):
            self.assertEqual(self.run_main("boot"), 0)
        self.assertEqual(awf.read_state()["result"], "verified")

    def checked(self):
        """A boot that changed the ESP, and the next boot that verified it."""
        self.assertEqual(self.run_main("boot"), 0)
        awf.verify = lambda state, esp, **kw: self.saved["verify"](
            dict(state, pending=dict(state["pending"], boot_id="earlier")), esp,
            log_text=VerifyRevertTest.UP_LINE, wait=0,
            unpacked_sha=lambda n: state["pending"]["expect"][n], swap=lambda a, b: False)
        try:
            self.assertEqual(self.run_main("boot"), 0)
        finally:
            awf.verify = self.saved["verify"]
        self.assertEqual(awf.read_state()["result"], "verified")

    def test_a_newer_tool_checks_a_checked_build_once(self):
        self.checked()
        reads = []
        stage = awf.stage_tree

        def counted(*a, **k):
            reads.append(a[1])
            return stage(*a, **k)
        with mock.patch.object(awf, "stage_tree", side_effect=counted), \
                mock.patch.object(awf, "tool_digest", return_value="newer"):
            self.assertEqual(self.run_main("boot"), 0)
            self.assertTrue(reads, "the newer tool did not read the macOS tree")
            st = awf.read_state()
            self.assertEqual(st["result"], "verified")
            self.assertEqual(st.get("tool"), "newer")
            # Checked by this tool now: the boot after does not read again.
            reads.clear()
            self.assertEqual(self.run_main("boot"), 0)
            self.assertEqual(reads, [])

    def test_a_checked_boot_needs_no_network(self):
        self.checked()
        self.wait.reset_mock()
        with mock.patch.object(awf, "restore_image", side_effect=AssertionError("network read")):
            self.assertEqual(self.run_main("boot"), 0)
        self.wait.assert_not_called()
        # A new stub firmware version is another restore image: read it once.
        calls = []
        with mock.patch.object(awf, "os_fw_version", return_value="26.3"), \
                mock.patch.object(awf, "restore_image", side_effect=lambda **kw: calls.append(1) or [self.mac]):
            self.run_main("boot")
        self.assertEqual(calls, [1])
        self.wait.assert_called_once_with()

    def test_pending_link_check_waits_before_verification_only_on_the_next_boot(self):
        self.assertEqual(self.run_main("update"), 0)
        st = awf.read_state()
        st["pending"].update(probes=["link:brcmfmac"], boot_id="current")
        awf.write_state(st)
        with mock.patch.object(awf, "boot_id", return_value="current"):
            self.assertEqual(self.run_main("boot"), 0)
        self.wait.assert_not_called()

        def verify(state, esp):
            self.wait.assert_called_once_with()
            return "waiting"

        with mock.patch.object(awf, "boot_id", return_value="next"), \
                mock.patch.object(awf, "verify", side_effect=verify) as check:
            self.assertEqual(self.run_main("boot"), 0)
        check.assert_called_once()

    def test_unreachable_at_boot_is_not_now(self):
        def offline():
            self.wait.assert_called_once_with()
            raise awf.NotNow("offline")

        with mock.patch.object(awf, "restore_image", side_effect=offline):
            self.assertEqual(self.run_main("boot"), 2)
        self.assertIsNone(awf.read_state().get("refused"))

    def test_an_incomplete_range_while_staging_is_retryable(self):
        before = awf.tree_hashes(self.esp)
        incomplete = awf.remotezip.RemoteZipUnavailable("short range response")
        with mock.patch.object(awf, "stage_tree", side_effect=incomplete) as stage:
            self.assertEqual(self.run_main("boot"), 2)
        stage.assert_called_once()
        self.assertIsNone(awf.read_state().get("refused"))
        self.assertEqual(awf.tree_hashes(self.esp), before)

    def test_a_change_made_by_an_earlier_version_is_checked_again(self):
        # The state an earlier version left: one Wi-Fi file, no tool digest.
        self.checked()
        st = awf.read_state()
        st.pop("tool", None)
        awf.write_state(st)
        reads = []
        stage = awf.stage_tree

        def counted(*a, **k):
            reads.append(a[1])
            return stage(*a, **k)
        with mock.patch.object(awf, "stage_tree", side_effect=counted):
            self.assertEqual(self.run_main("boot"), 0)
        self.assertTrue(reads, "a state without a tool digest skipped the check")
        self.assertEqual(awf.read_state().get("tool"), awf.tool_digest())

    def test_check_requires_the_same_staging_space_as_update(self):
        before = awf.tree_hashes(self.esp)
        used = awf.tree_size(self.esp)
        # The early vendorfw estimate fits. The rebuilt files and the
        # 4 MiB reserve together do not.
        with Disk(self.esp, used + (4 << 20)).patch():
            with self.assertRaises(awf.NoSpace) as refused:
                self.update(self.esp, self.mac)
        exact = refused.exception.need
        self.assertGreater(exact, 4 << 20)
        with Disk(self.esp, used + exact - 1).patch():
            self.assertEqual(self.run_main("check"), 1)
        with Disk(self.esp, used + exact).patch():
            self.assertEqual(self.run_main("check"), 0)
        self.assertEqual(awf.tree_hashes(self.esp), before)
        self.assertFalse(self.backups.exists())
        self.assertFalse(self.state.exists())

    def test_a_refusal_is_remembered_until_its_inputs_change(self):
        full = types.SimpleNamespace(f_bavail=0, f_frsize=4096)
        with mock.patch.object(awf.os, "statvfs", return_value=full):
            self.assertEqual(self.run_main("boot"), 1)
            refused = awf.read_state()["refused"]
            self.assertEqual(refused["build"], "25C56")
            self.assertEqual(refused["esp_wifi"], awf.esp_wifi_digest(self.esp))
            self.assertGreater(refused["need"], 0)
            # Nothing changed: the next boot does not read or stage again.
            with mock.patch.object(awf, "update", side_effect=AssertionError("ran again")):
                self.assertEqual(self.run_main("boot"), 1)
            # A person asking for it still gets a full try.
            self.assertEqual(self.run_main("update"), 1)
            self.wait.assert_called_once_with()
        # Space freed on the ESP: the boot tries again and the change goes in.
        self.assertEqual(self.run_main("boot"), 0)
        st = awf.read_state()
        self.assertEqual(st["result"], "updated")
        self.assertIsNone(st.get("refused"))

    def test_a_failed_swap_is_not_remembered(self):
        before = awf.tree_hashes(self.esp)
        with mock.patch.object(awf, "swap_in", side_effect=OSError(5, "Input/output error")):
            self.assertEqual(self.run_main("boot"), 1)
        self.assertEqual(awf.tree_hashes(self.esp), before)
        self.assertIsNone(awf.read_state().get("refused"))
        # The next boot tries again and the change goes in.
        self.assertEqual(self.run_main("boot"), 0)
        self.assertEqual(awf.read_state()["result"], "updated")

    def test_a_copy_that_reads_back_wrong_is_not_remembered(self):
        real = awf.copy_verified
        calls = []

        def flaky(src, dst):
            calls.append(dst)
            real(src, dst)
            if len(calls) == 1:
                raise awf.Transient(f"the copy at {dst} does not match {src}")
        with mock.patch.object(awf, "copy_verified", side_effect=flaky):
            self.assertEqual(self.run_main("boot"), 1)
        self.assertIsNone(awf.read_state().get("refused"))
        self.assertEqual(self.run_main("boot"), 0)
        self.assertEqual(awf.read_state()["result"], "updated")

    def test_a_stale_copy_does_not_latch_a_lack_of_space(self):
        ref = make_esp(self.root / "ref", wifi_tree("old"))
        exact = max(needs(lambda: awf.update(
            ref, self.macos(wifi_tree("new")), BOARD, backup_root=self.root / "ref-backups",
            state_dir=self.root / "ref-state", out=self.out.append, swap=lambda a, b: False,
            probe=lambda n, t: False, log_text="")))
        disk = Disk(self.esp, awf.tree_size(self.esp) + exact)
        leave_new_copies(self.esp)
        # A refusal an earlier version of the tool remembered for this space.
        awf.write_state({"refused": dict(awf.refusal(awf.NoSpace(exact), self.mac, self.esp))})
        with disk.patch():
            self.assertFalse(awf.refusal_stands(awf.read_state()["refused"], KEY, self.esp))
            self.assertEqual(self.run_main("boot"), 0)
        self.assertEqual(awf.read_state()["result"], "updated")
        self.assertEqual(awf.leftovers(self.esp), [])

    def test_a_refusal_for_another_tool_is_tried_again(self):
        old = awf.refusal(awf.Refused("an old converter's bug"), self.mac, self.esp)
        self.assertEqual(old["tool"], awf.tool_digest())
        self.assertTrue(awf.refusal_stands(old, KEY, self.esp))
        awf.write_state({"refused": dict(old, tool="0" * 64)})
        self.assertEqual(self.run_main("boot"), 0)
        self.assertEqual(awf.read_state()["result"], "updated")
        awf.write_state({"refused": {k: v for k, v in old.items() if k != "tool"}})
        self.assertFalse(awf.refusal_stands(awf.read_state()["refused"], KEY, self.esp))

    def test_tool_digest_covers_the_converters(self):
        mods = {n for n in sys.modules if n.startswith("asahi_firmware.")}
        self.assertTrue({"asahi_firmware.wifi", "asahi_firmware.bluetooth",
                         "asahi_firmware.mt7932", "asahi_firmware.core"} <= mods)
        digest = awf.tool_digest()
        real = awf.file_sha256
        with mock.patch.object(awf, "_TOOL", None), \
                mock.patch.object(awf, "file_sha256", side_effect=lambda p: real(p) if
                                  not str(p).endswith("mt7932.py") else "changed"):
            self.assertNotEqual(awf.tool_digest(), digest)

    def test_a_refusal_stands_only_for_the_same_source_esp_and_space(self):
        refused = awf.refusal(awf.Refused("no"), self.mac, self.esp)
        self.assertTrue(awf.refusal_stands(refused, KEY, self.esp))
        self.assertFalse(awf.refusal_stands(refused, (MAC_BOARD, "26.3"), self.esp))
        self.assertFalse(awf.refusal_stands(refused, ("j999", "26.2"), self.esp))
        self.assertFalse(awf.refusal_stands(refused, (None, None), self.esp))
        self.assertFalse(awf.refusal_stands(dict(refused, esp_wifi="other"), KEY, self.esp))
        self.assertFalse(awf.refusal_stands(dict(refused, esp_wifi=None), KEY, self.esp))
        space = awf.refusal(awf.NoSpace(1 << 20), self.mac, self.esp)
        self.assertFalse(awf.refusal_stands(space, KEY, self.esp), "1 MiB is free here")
        self.assertTrue(awf.refusal_stands(dict(space, need=1 << 62), KEY, self.esp))
        self.assertFalse(awf.refusal_stands(None, KEY, self.esp))

    def test_a_hand_revert_is_not_undone_at_boot(self):
        self.assertEqual(self.run_main("update"), 0)
        changed = awf.tree_hashes(self.esp)
        self.assertEqual(self.run_main("revert"), 0)
        reverted = awf.tree_hashes(self.esp)
        self.assertNotEqual(reverted, changed)
        self.assertEqual(self.run_main("boot"), 0)
        self.assertEqual(awf.tree_hashes(self.esp), reverted)
        self.wait.assert_not_called()
        # update brings it back, and the boot unit follows again.
        self.assertEqual(self.run_main("update"), 0)
        manifest = awf.radio_in(awf.parse_manifest(
            (self.esp / "vendorfw" / "manifest.txt").read_text("ascii")))
        self.assertEqual({k: v for k, v in manifest.items() if k.startswith(awf.PKG_PREFIX)}, {
            k: v.sha for k, v in awf.converted(self.staged_new()).items() if BOARD in k})
        self.assertEqual(awf.esp_wifi_digest(self.esp), awf.sha256("".join(
            f"{k} {v}\n" for k, v in sorted(manifest.items())).encode()))
        self.assertIsNone(awf.read_state().get("refused_build"))

    def test_secure_boot_follows_update_and_hand_revert(self):
        old = archive_pin(self.esp)
        secboot = FakeSecboot(self, self.esp)
        secboot.fail_hooks(True)
        # The firmware changed but signed boots would refuse it: say so.
        self.assertEqual(self.run_main("update"), 1)
        self.assertEqual(secboot.pinned(), archive_pin(self.esp))
        secboot.fail_hooks(False)
        self.assertEqual(self.run_main("revert"), 0)
        self.assertEqual(archive_pin(self.esp), old)
        self.assertEqual(secboot.pinned(), old)
        self.assertEqual(secboot.hooks(), [f"hook add {KVER}"] * 2)

    def test_boot_finishes_an_unfinished_rebind_first(self):
        secboot = FakeSecboot(self, self.esp)
        secboot.status(esp=str(self.esp), kernels=(KVER, KVER2))
        secboot.fail_hook(KVER2)
        self.assertEqual(self.run_main("update"), 1)
        self.assertIn("rebind", awf.read_state())
        # Still failing at boot: say so, and change nothing else.
        verify = awf.verify
        awf.verify = lambda *a, **k: self.fail("the boot check ran before the rebind finished")
        try:
            self.assertEqual(self.run_main("boot"), 1)
        finally:
            awf.verify = verify
        self.assertIn("rebind", awf.read_state())
        secboot.fail_hook(None)
        self.assertEqual(self.run_main("boot"), 0)
        st = awf.read_state()
        self.assertNotIn("rebind", st)
        self.assertEqual(st["pending"]["boot_id"], awf.boot_id(), "checked at the next boot")
        self.assertEqual(secboot.pinned(), archive_pin(self.esp))

    def staged_new(self):
        raw = self.root / "raw-new"
        if not raw.exists():
            for rel, v in wifi_tree("new").items():
                p = raw / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                if isinstance(v, tuple):
                    os.symlink(v[1], p)
                else:
                    p.write_bytes(v)
        return raw


class SelectionTest(Case):
    def test_board_from_device_tree(self):
        dt = self.root / "dt" / "soc" / "pcie@690000000" / "pci@0,0" / "wifi@0,0"
        dt.mkdir(parents=True)
        (dt / "brcm,board-type").write_bytes(b"apple,hokkaido\0")
        self.assertEqual(awf.wifi_board(self.root / "dt"), "hokkaido")
        self.assertIsNone(awf.wifi_board(self.root / "nothing"))

    def test_mac_board_and_stub_version_from_device_tree(self):
        dt = self.root / "dt"
        (dt / "chosen").mkdir(parents=True)
        (dt / "compatible").write_bytes(b"apple,j413\0apple,t8112\0apple,arm-platform\0")
        (dt / "chosen" / "asahi,os-fw-version").write_bytes(b"13.5\0")
        self.assertEqual(awf.mac_board(dt), "j413")
        self.assertEqual(awf.os_fw_version(dt), "13.5")
        (dt / "chosen" / "asahi,os-fw-version").write_bytes(b"iBoot-1\0")
        self.assertIsNone(awf.os_fw_version(dt))
        # aurora,os-fw-version wins; asahi, is the LEGACY-ASAHI(2027-02-28) fallback.
        (dt / "chosen" / "aurora,os-fw-version").write_bytes(b"27.2\0")
        self.assertEqual(awf.os_fw_version(dt), "27.2")
        (dt / "chosen" / "asahi,os-fw-version").unlink()
        self.assertEqual(awf.os_fw_version(dt), "27.2")
        # Malformed or degenerate aurora,os-fw-version falls back to valid asahi,os-fw-version.
        (dt / "chosen" / "asahi,os-fw-version").write_bytes(b"13.5\0")
        for bad in (b"", b"\0", b"  \0", b"\0ignored", b"not-a-ver\0"):
            (dt / "chosen" / "aurora,os-fw-version").write_bytes(bad)
            self.assertEqual(awf.os_fw_version(dt), "13.5")
        self.assertIsNone(awf.mac_board(self.root / "nothing"))

    def test_the_source_is_the_stub_versions_restore_image(self):
        vol = FakeVol(wifi_tree("new"), build="22G74", version="13.5")
        calls = []

        def open_system(board, images, version):
            calls.append((board, images, version))
            return vol, None, "22G74", "https://example.invalid/UniversalMac_13.5_22G74_Restore.ipsw"
        found = awf.restore_image("j413", "13.5", open_system=open_system,
                                  images=lambda v: [("22G74", "https://example.invalid/x.ipsw")])
        self.assertEqual(calls[0][0], "j413")
        self.assertEqual(calls[0][2], "13.5")
        self.assertEqual([(m.build, m.version, m.device) for m in found],
                         [("22G74", "13.5", "UniversalMac_13.5_22G74_Restore.ipsw")])

    def test_no_image_refuses_and_no_network_is_not_now(self):
        def none(board, images, version):
            raise awf.ipsw.IpswError("no restore image carries board j999")

        def offline(board, images, version):
            raise awf.ipsw.IpswUnavailable("offline")
        with self.assertRaises(awf.Refused):
            awf.restore_image("j999", "27.2", open_system=none, images=lambda v: [])
        with self.assertRaises(awf.NotNow):
            awf.restore_image("j413", "13.5", open_system=offline, images=lambda v: [])
        with mock.patch.object(awf, "os_fw_version", return_value=None), self.assertRaises(awf.Refused):
            awf.restore_image("j413", open_system=offline, images=lambda v: [])

    def test_no_installed_macos_reader_is_left(self):
        for name in ("installed_macos", "macos_at", "DirVolume", "apfs_partitions", "stub_groups", "build_key"):
            self.assertFalse(hasattr(awf, name), name)
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            awf.main(["check", "--macos", "/mnt"])

    def test_parse_manifest_accepts_optional_source_field(self):
        parsed = awf.parse_manifest(
            "FILE brcm/brcmfmac4387c2-pcie.apple,hokkaido.bin SHA256 " + ("a" * 64) + " SOURCE ipsw:26B123\n"
            "LINK brcm/brcmfmac4387c2-pcie.apple,hokkaido-X0.bin "
            "brcm/brcmfmac4387c2-pcie.apple,hokkaido.bin SOURCE ipsw:26B123\n"
            "FILE asmedia/asm2214a-apple.bin SHA256 " + ("b" * 64) + "\n"
        )
        self.assertEqual(parsed["brcm/brcmfmac4387c2-pcie.apple,hokkaido.bin"], "a" * 64)
        self.assertEqual(parsed["brcm/brcmfmac4387c2-pcie.apple,hokkaido-X0.bin"], "a" * 64)
        self.assertEqual(parsed["asmedia/asm2214a-apple.bin"], "b" * 64)
        for bad in (
            "FILE a.bin SHA256 " + ("a" * 64) + " FROM ipsw:26B123\n",
            "LINK b.bin a.bin FROM ipsw:26B123\n",
            "FILE a.bin SHA256 " + ("a" * 64) + " SOURCE\n",
        ):
            with self.assertRaises(awf.Refused):
                awf.parse_manifest(bad)

    def test_esp_all_firmware_prefers_aurora_with_asahi_fallback(self):
        esp = self.root / "esp-resolve"
        esp.mkdir()
        # Neither directory -> legacy default.
        self.assertEqual(awf.esp_all_firmware(esp), esp / "asahi" / "all_firmware.tar.gz")
        # aurora/ dir alone -> aurora path.
        (esp / "aurora").mkdir()
        self.assertEqual(awf.esp_all_firmware(esp), esp / "aurora" / "all_firmware.tar.gz")
        # aurora/ dir exists (e.g. aurora/boot.bin) while archive is still under asahi/ -> legacy archive.
        (esp / "asahi").mkdir()
        (esp / "asahi" / "all_firmware.tar.gz").write_bytes(b"old")
        self.assertEqual(awf.esp_all_firmware(esp), esp / "asahi" / "all_firmware.tar.gz")
        # Both archives present -> aurora/ wins.
        (esp / "aurora" / "all_firmware.tar.gz").write_bytes(b"new")
        self.assertEqual(awf.esp_all_firmware(esp), esp / "aurora" / "all_firmware.tar.gz")
        # Leftover detection covers both aurora/ and asahi/.
        (esp / "aurora" / "all_firmware.tar.gz.new").write_bytes(b"a")
        (esp / "asahi" / "all_firmware.tar.gz.new").write_bytes(b"b")
        self.assertEqual(
            set(awf.leftovers(esp)),
            {esp / "aurora" / "all_firmware.tar.gz.new", esp / "asahi" / "all_firmware.tar.gz.new"},
        )

    def test_aurora_all_firmware_update_dry_run_and_rollback(self):
        old_tree = wifi_tree("old")
        new_tree = wifi_tree("new")
        esp = make_esp(self.root / "aurora-esp", old_tree)
        (esp / "aurora").mkdir()
        shutil.move(str(esp / "asahi" / "all_firmware.tar.gz"),
                    str(esp / "aurora" / "all_firmware.tar.gz"))
        macos = self.macos(new_tree)
        res = self.update(esp, macos, dry_run=True)
        self.assertEqual(res, "dry-run")
        self.assertTrue(any("aurora/all_firmware.tar.gz" in line for line in self.out), self.out)

        before = awf.raw_wifi(esp / "aurora" / "all_firmware.tar.gz")
        res = self.update(esp, macos)
        self.assertEqual(res, "updated")
        self.assertEqual(awf.raw_wifi(esp / "aurora" / "all_firmware.tar.gz"),
                         own_digests(new_tree))
        self.assertFalse((esp / "asahi" / "all_firmware.tar.gz").exists())
        backups = list(self.backups.iterdir())
        self.assertEqual((backups[0] / awf.ALL_FIRMWARE_PATH_FILE).read_text().strip(),
                         "aurora/all_firmware.tar.gz")
        # Revert restores aurora/all_firmware.tar.gz.
        awf.revert(esp, backup_root=self.backups, out=lambda _: None, swap=lambda a, b: False)
        self.assertEqual(awf.raw_wifi(esp / "aurora" / "all_firmware.tar.gz"), before)
        self.assertFalse((esp / "asahi" / "all_firmware.tar.gz").exists())
        # Legacy backup without all_firmware.path restores to esp_all_firmware(esp).
        (backups[0] / awf.ALL_FIRMWARE_PATH_FILE).unlink()
        awf.revert(esp, backup_root=self.backups, out=lambda _: None, swap=lambda a, b: False)
        self.assertEqual(awf.raw_wifi(esp / "aurora" / "all_firmware.tar.gz"), before)

if __name__ == "__main__":
    unittest.main()
