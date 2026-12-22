# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Exercise the optional primary menu with synthetic GPT entries and ordinary files only."""
import argparse
import contextlib
import hashlib
import io
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools/linux-installer"))
try:
    import limine_menu as menu
finally:
    sys.path.pop(0)

target = menu.target
wd = target.wd
MIB = menu.MIB
UKI = b"synthetic primary test kernel"
DIGEST = hashlib.blake2b(UKI).hexdigest().encode("ascii")
LIMINE = b"Limine 12.11.3 (aarch64, UEFI)\0++CONFIG_B2SUM_SIGNATURE++" + b"0" * 128
ORIGINAL = b"""timeout: 1
quiet: yes
default_entry: 2
interface_branding: Omarchy Bootloader
hash_mismatch_panic: no

/+Omarchy
    comment: machine-id=0123456789abcdef0123456789abcdef
    //linux-aurora
        protocol: efi
        path: boot():/EFI/Linux/omarchy_linux-aurora.efi#@HASH@
        cmdline: root=UUID=fixture rw
    //Snapshots
        ///Example snapshot
            protocol: efi
            path: boot():/EFI/Linux/snapshot.efi
""".replace(b"@HASH@", DIGEST)


def identifier(n):
    return str(uuid.UUID(int=n))


FACTS = {"board": "j313", "chip": "t8103", "policy": "off", "trial": False, "primary": identifier(3),
         "uboot": "fixture", "group": identifier(89), "os_firmware": "13.5"}
SIGNED = {"payload": "sha256:" + "b" * 64, "manifest": "a" * 64, "loader": menu.sha(b"fedora"),
          "sizes": [600 * MIB, 2048 * MIB, 8192 * MIB],
          "ids": {"boot_uuid": identifier(91), "root_uuid": identifier(92), "esp_serial": "ABCD-1234"}}


def installed():
    head = {"first": 6, "last": 40000000, "guid": uuid.UUID(int=17).bytes_le}
    ops = []
    for number, kind in enumerate((wd.ISC, wd.APFS, wd.EFI, wd.LINUX, wd.LINUX, wd.RECOVERY), 1):
        start = (101 if number == 6 else number) * 1024 * MIB
        ops.append(("add", start, 1024 * MIB, kind, "fixture", identifier(number)))
    entries = wd.gpt_apply([bytes(128)] * 128, 4096, ops, head["first"], head["last"])
    base = {"primary": head, "entries": entries}
    review = target.plan(base, FACTS, SIGNED["sizes"], SIGNED["ids"],
                         SIGNED["payload"], 48 * 1024, SIGNED["manifest"])
    return dict(base, entries=review["final"]), review


def put(root, path, content):
    file = root / path
    file.parent.mkdir(exist_ok=True, parents=True)
    file.write_bytes(content)
    file.chmod(0o600)
    return file


class LimineMenuTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.system = Path(temporary.name).resolve()
        self.esp = self.system / "boot/efi"
        self.fedora = self.system / "secondary"
        self.state = self.system / "state"
        self.table, self.review = installed()
        self.ids = self.review["identity"]
        self.evidence = (self.ids["efi"], self.review["digest"])
        self.extra = menu.secondary.limine_entry(self.ids["efi"])
        self.path = put(self.esp, "limine.conf", ORIGINAL)
        put(self.system, "var/lib/omarchy/limine.enabled", b"")
        put(self.system, "etc/default/limine", b'ESP_PATH="/boot/efi"\nENABLE_UKI=yes\nFIND_BOOTLOADERS=no\n')
        put(self.system, "usr/share/limine/BOOTAA64.EFI", LIMINE)
        put(self.esp, "EFI/BOOT/BOOTAA64.EFI", LIMINE)
        put(self.esp, menu.UKI, UKI)
        put(self.esp, "m1n1/boot.bin", b"synthetic Stage 2")
        put(self.fedora, menu.LOADER, b"fedora")
        put(self.fedora, "aurora/install-ids", menu.secondary.install_ids(self.review))
        put(self.fedora, "aurora/secondary-limine.conf", self.extra)

    def plan(self, restore=False):
        return menu.plan(self.esp, self.system, FACTS, None if restore else self.evidence, self.state)

    def apply(self, change):
        menu.publish(change, self.esp, self.state, lambda: self.plan(change.action == "restore"))

    def test_exact_signed_reconstruction(self):
        reviewed = menu.completed(self.table, FACTS, SIGNED)
        self.assertEqual(reviewed, self.review)
        menu.verify_fedora(self.fedora, reviewed, SIGNED, self.ids["serial"])
        for change in ({"group": identifier(93)}, {"uboot": "other"}, {"os_firmware": "27.2"},
                       {"policy": "enforce"}, {"trial": True}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                menu.completed(self.table, FACTS | change, SIGNED)
        with self.assertRaises(ValueError):
            menu.completed(self.table, FACTS, SIGNED | {"manifest": "f" * 64})

    def test_pending_or_different_gpt(self):
        for entries in (self.review["before"], self.review["staged"]):
            with self.assertRaises(ValueError):
                menu.completed(dict(self.table, entries=entries), FACTS, SIGNED)
        entries = list(self.table["entries"])
        i = self.review["targets"][0]["number"] - 1
        entries[i] = entries[i][:16] + uuid.UUID(int=12345).bytes_le + entries[i][32:]
        with self.assertRaises(ValueError):
            menu.completed(dict(self.table, entries=entries), FACTS, SIGNED)

    def test_signed_loader_read_once(self):
        data = io.BytesIO()
        with zipfile.ZipFile(data, "w") as archive:
            archive.writestr("esp/" + menu.LOADER, b"fedora")
        with zipfile.ZipFile(data) as archive, patch.object(menu.media, "opened") as opened:
            opened.return_value.__enter__.return_value = ({"payload": SIGNED["payload"]},
                                                          ({}, SIGNED["sizes"], SIGNED["ids"], archive))
            signed = menu.release(self.fedora, SIGNED["manifest"], FACTS["board"])
            opened.assert_called_once_with(self.fedora, SIGNED["manifest"], board="j313")
        self.assertEqual(signed, SIGNED)

    def test_loader_and_records_match_exactly(self):
        def verify():
            menu.verify_fedora(self.fedora, self.review, SIGNED, self.ids["serial"])
        for name in (menu.LOADER, "aurora/install-ids", "aurora/secondary-limine.conf"):
            with self.subTest(file=name):
                path = self.fedora / name
                saved = path.read_bytes()
                path.write_bytes(saved + b" ")
                with self.assertRaises(ValueError):
                    verify()
                path.write_bytes(saved)
        with self.assertRaises(ValueError):
            menu.verify_fedora(self.fedora, self.review, SIGNED, "FFFF-0000")

    def test_duplicate_filesystem_or_partition_guid(self):
        devices = {"blockdevices": [{"name": "/synthetic/fedora", "partuuid": self.ids["efi"]}]}
        node = Path("/synthetic/fedora")
        nodes = {self.review["targets"][0]["number"]: node}
        info = {"TYPE": "vfat", "UUID": self.ids["serial"]}
        with (patch.object(target, "check_unique"), patch.object(target, "available"),
              patch.object(target, "attributes", return_value=info),
              patch.object(target, "mounted", return_value=contextlib.nullcontext(self.fedora)),
              patch.object(menu.media, "run", side_effect=lambda *_: menu.media.encoded(devices))):
            self.assertEqual(menu.secondary_evidence(self.table, FACTS, nodes, SIGNED), self.evidence)
            for key in ("partuuid", "uuid"):
                devices["blockdevices"].append({"name": "other", key: self.ids["efi"].upper()})
                with self.subTest(key=key), self.assertRaises(ValueError):
                    menu.secondary_evidence(self.table, FACTS, nodes, SIGNED)
                devices["blockdevices"].pop()

    def test_refuse_ambiguous_default_and_duplicate_entries(self):
        for changed in (ORIGINAL.replace(b"default_entry: 2", b"default_entry: 1"),
                        ORIGINAL.replace(b"timeout: 1", b"timeout: 0"),
                        b"remember_last_entry: yes\n" + ORIGINAL, b"default_entry: 2\n" + ORIGINAL,
                        ORIGINAL.replace(b"/+Omarchy", b"/Omarchy"), ORIGINAL.replace(b"/+Omarchy", b"/+Other"),
                        ORIGINAL + self.extra, ORIGINAL + b"//Aurora Fedora Remix\n",
                        ORIGINAL + b"//other\n    path: uuid(" + self.ids["efi"].encode() + b"):/abc\n",
                        ORIGINAL.replace(DIGEST, b"1" * 128), ORIGINAL[:-1], ORIGINAL + b"\0\n"):
            with self.subTest(suffix=changed[-20:]), self.assertRaises(ValueError):
                self.path.write_bytes(changed)
                self.plan()

    def test_primary_loader_or_shadow(self):
        for name in ("EFI/BOOT/limine.conf", "limine/limine.conf", "boot/limine/limine.conf",
                     "boot/limine.conf", "m1n1/boot.bin.next"):
            other = put(self.esp, name, b"x")
            with self.subTest(name=name), self.assertRaises(ValueError):
                self.plan()
            other.unlink()
        put(self.esp, "EFI/BOOT/BOOTAA64.EFI", b"another")
        with self.assertRaises(ValueError):
            self.plan()
        enrolled = LIMINE[:-1] + b"1"
        put(self.system, "usr/share/limine/BOOTAA64.EFI", enrolled)
        put(self.esp, "EFI/BOOT/BOOTAA64.EFI", enrolled)
        with self.assertRaises(ValueError):
            self.plan()

    def test_links_refused(self):
        self.path.unlink()
        other = put(self.system, "protected", ORIGINAL)
        self.path.symlink_to(other)
        with self.assertRaises(ValueError):
            self.plan()
        self.path.unlink()
        os.link(other, self.path)
        with self.assertRaises(ValueError):
            self.plan()
        self.assertEqual(other.read_bytes(), ORIGINAL)

    def test_read_only_preview_add_and_restore(self):
        before = sorted(self.system.rglob("*"))
        add = self.plan()
        self.assertEqual(before, sorted(self.system.rglob("*")))
        self.assertEqual(self.path.read_bytes(), ORIGINAL)
        self.assertEqual(add.after, ORIGINAL + b"\n" + self.extra)
        self.apply(add)
        self.assertEqual(self.path.read_bytes(), add.after)
        self.assertEqual((self.state / add.filename).stat().st_mode & 0o777, 0o600)
        with self.assertRaises(ValueError):
            self.plan()
        (self.fedora / menu.LOADER).unlink()
        restore = self.plan(restore=True)
        self.assertNotEqual(restore.digest, add.digest)
        self.apply(restore)
        self.assertEqual(self.path.read_bytes(), ORIGINAL)
        self.assertEqual(self.plan(), add)
        with self.assertRaises(FileNotFoundError):
            self.plan(restore=True)

    def test_refuse_stale_restore_and_backup(self):
        add = self.plan()
        self.apply(add)
        restore = self.plan(restore=True)
        self.path.write_bytes(add.after + b"# new snapshot\n")
        with self.assertRaises(FileNotFoundError):
            self.apply(restore)
        self.assertEqual(self.path.read_bytes(), add.after + b"# new snapshot\n")
        self.path.write_bytes(add.after)
        (self.state / add.filename).write_bytes(b"{}")
        with self.assertRaises(ValueError):
            self.apply(restore)
        self.assertEqual(self.path.read_bytes(), add.after)

    def test_lock_contention_and_racing_writer(self):
        lock = self.system / "lock"
        with menu.boot_lock(lock), self.assertRaises(BlockingIOError), menu.boot_lock(lock):
            self.fail("concurrent boot tool acquired the lock")
        add = self.plan()
        self.path.write_bytes(ORIGINAL + b"# later\n")
        with self.assertRaises(ValueError):
            self.apply(add)
        self.assertEqual(self.path.read_bytes(), ORIGINAL + b"# later\n")

    def test_interrupted_publish(self):
        add = self.plan()
        with patch.object(menu.os, "replace", side_effect=OSError), self.assertRaises(OSError):
            self.apply(add)
        self.assertEqual(self.path.read_bytes(), ORIGINAL)
        self.assertEqual((self.state / add.filename).read_bytes(), add.backup)
        self.assertFalse(list(self.esp.glob(".aurora-*")))
        self.apply(self.plan())
        self.assertEqual(self.path.read_bytes(), add.after)

    def test_typed_confirmation(self):
        add = self.plan()
        args = argparse.Namespace(action="add", source=self.fedora, manifest_sha256=SIGNED["manifest"],
                                  plan_sha256=add.digest)
        with (patch.object(menu.os, "geteuid", return_value=0), patch.object(target, "detect", return_value=FACTS),
              patch.object(menu.os, "unshare", create=True), patch.object(menu.os, "CLONE_NEWNS", 0, create=True),
              patch.object(menu.media, "run"), patch.object(menu, "release", return_value=SIGNED),
              patch.object(target, "power_guard"),
              patch.object(menu, "inspect", return_value=add) as inspect, patch.object(menu, "boot_lock") as lock,
              contextlib.redirect_stdout(io.StringIO()), patch.object(sys.stdin, "isatty", return_value=True),
              patch.object(sys.stdout, "isatty", return_value=True), patch("builtins.input", return_value="yes") as read):
            with self.assertRaises(ValueError):
                menu.command(args)
            lock.assert_not_called()
            read.return_value = "ADD LIMINE " + add.digest[:12]
            menu.command(args)
            lock.assert_called_once()
            inspect.assert_called_with(SIGNED, add, lock.return_value.__enter__.return_value)


if __name__ == "__main__":
    unittest.main()
