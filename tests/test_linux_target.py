# SPDX-License-Identifier: MIT
"""Exercise add-only GPT publication on a sparse regular file and simulated U-Boot handoffs."""
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "tests"), str(ROOT / "tools/linux-installer")]
try:
    import aurora_linux as cli
    import catalog
    import linux_target as target
    import live
    import media
    import secondary
    from test_linux_space import fixture, uid
finally:
    del sys.path[:2]

GIB, MIB = catalog.GIB, catalog.MIB
SIZES = (500 * MIB, GIB, 13 * GIB)
IDS = {"boot_uuid": uid(87), "root_uuid": uid(88), "esp_serial": "1234-ABCD"}
PAYLOAD, MANIFEST = "sha256:" + "1" * 64, "2" * 64


def plan(table, facts, size=32768, payload=PAYLOAD, pin=MANIFEST):
    return target.plan(table, facts, SIZES, IDS, payload, size, pin)


@contextlib.contextmanager
def disk_image(table):
    with tempfile.TemporaryFile() as file:
        ss = table["ss"]
        file.truncate((table["backup"]["my"] + 1) * ss)
        for name in ("primary", "backup"):
            copy = table[name]
            os.pwrite(file.fileno(), copy["raw"], copy["my"] * ss)
            os.pwrite(file.fileno(), copy["array"], copy["entries"] * ss)
        yield target.Disk(file.fileno(), ss)


class TargetTests(unittest.TestCase):
    def setUp(self):
        self.table, evidence = fixture(gap=49 * GIB)
        self.facts = evidence["identity"]["firmware"] | {"group": uid(43), "os_firmware": "13.5"}

    def test_add_resume_finalize_preserves_original_slots(self):
        with disk_image(self.table) as disk:
            original = disk.table()
            review = plan(original, self.facts)
            self.assertFalse(review["resume"])
            self.assertEqual([item["number"] for item in review["targets"]], [8, 9, 10])
            self.assertEqual(len(set(review["identity"].values())), 6)
            self.assertEqual(review["staged"][:7], original["entries"][:7])
            staged = disk.commit(original, review["staged"])
            resume = plan(staged, self.facts)
            self.assertTrue(resume["resume"])
            self.assertEqual(resume, review | {"resume": True})
            with self.assertRaisesRegex(catalog.Refusal, "changed since review"):
                disk.commit(original, resume["final"])
            final = disk.commit(staged, resume["final"])
            self.assertEqual(final["entries"][:7], original["entries"][:7])
            rows = target.row_map(final)
            self.assertEqual([row["number"] for row in rows], [1, 2, 3, 4, 5, 6, 8, 9, 10, 7])
            self.assertEqual([row["type"] for row in rows[-4:-1]], list(target.TYPES))
            self.assertEqual(rows[-2]["end"] - rows[-4]["start"], 32 * GIB)
            with self.assertRaises(catalog.Refusal):
                plan(final, self.facts)

    def test_recorded_installation_is_bound_to_review(self):
        review = plan(self.table, self.facts)
        staged = self.table | {"entries": review["staged"]}
        for args in ({"size": 48128}, {"payload": "sha256:" + "0" * 64}, {"pin": "3" * 64}):
            with self.subTest(args=args), self.assertRaisesRegex(catalog.Refusal, "incomplete installation"):
                plan(staged, self.facts, **args)
        with self.assertRaises(catalog.Refusal):
            plan(staged, self.facts | {"group": uid(44)})
        changed = review["staged"].copy()
        changed[7] = changed[7][:-1] + b"x"
        with self.assertRaises(catalog.Refusal):
            plan(staged | {"entries": changed}, self.facts)

    def test_no_gaps_or_invalid_boot_facts(self):
        with self.assertRaisesRegex(catalog.Refusal, "unallocated"):
            plan(fixture()[0], self.facts)
        for fields in ({"primary": uid(6)}, {"group": uid(68), "uboot": None}, {"trial": True},
                       {"policy": "enforce"}, {"policy": None}, {"board": "j715"}, {"chip": "t8112"}):
            with self.subTest(fields=fields), self.assertRaises(catalog.Refusal):
                plan(self.table, self.facts | fields)
        for size in (4096, True, 48.0, 4 * 1024 * 1024 + 1):
            with self.subTest(size=size), self.assertRaises(catalog.Refusal):
                plan(self.table, self.facts, size)

    def test_incomplete_gpt_or_changed_geometry_is_never_repaired(self):
        with disk_image(self.table) as disk:
            old = disk.table()
            os.pwrite(disk.fd, bytes(disk.ss), disk.size - disk.ss)
            with self.assertRaisesRegex(catalog.Refusal, "both"):
                disk.commit(old, old["entries"])
            self.assertEqual(os.pread(disk.fd, disk.ss, disk.ss), old["primary"]["raw"])
            for off in (0, 6 * disk.ss, disk.size - 6 * disk.ss):
                with self.assertRaises(catalog.Refusal):
                    disk.write(off, b"bad")
        entries = self.table["entries"].copy()
        entries[8] = entries[2]
        with self.assertRaisesRegex(catalog.Refusal, "overlapping"):
            target.partitions(entries, self.table["primary"])

    def test_new_storage_id_cannot_already_exist(self):
        review = plan(self.table, self.facts)
        rows = target.row_map(self.table)
        nodes = {p["number"]: Path("/dev/example" + str(p["number"])) for p in rows}
        devices = [{"name": str(nodes[p["number"]]), "partuuid": p["uuid"]} for p in rows]
        with patch.object(media, "run", return_value=json.dumps({"blockdevices": devices}).encode()):
            target.check_unique(nodes, rows, review)
        for entry in (devices[0], {"uuid": IDS["root_uuid"]}, {"uuid": review["identity"]["bootfs"]},
                      {"uuid": review["identity"]["serial"].lower()},
                      {"name": "/dev/duplicate", "partuuid": review["identity"]["efi"]}):
            data = json.dumps({"blockdevices": [*devices, entry]}).encode()
            with self.subTest(entry=entry), patch.object(media, "run", return_value=data):
                with self.assertRaises(catalog.Refusal):
                    target.check_unique(nodes, rows, review)

    def test_exact_partition_readback_only(self):
        payload = b"synthetic" * 93
        with tempfile.TemporaryFile() as file, patch.object(media, "CHUNK", 29):
            target.transfer(io.BytesIO(payload), file.fileno(), len(payload))
            self.assertEqual(os.pread(file.fileno(), len(payload), 0), payload)
            for blob in (payload[:-1], payload + b"Z"):
                with self.assertRaises(catalog.Refusal):
                    target.transfer(io.BytesIO(blob), file.fileno(), len(payload))
            with patch.object(os, "pread", side_effect=lambda fd, n, off: bytes(n)):
                with self.assertRaisesRegex(catalog.Refusal, "readback"):
                    target.transfer(io.BytesIO(payload), file.fileno(), len(payload))

    def test_efi_entries_are_bound_and_separate(self):
        review = plan(self.table, self.facts)
        ids = review["identity"]
        limine = secondary.limine_entry(ids["efi"])
        self.assertIn(f"guid({ids['efi']}):/EFI/fedora/grubaa64.efi".encode(), limine)
        grub = secondary.menu_entry(8, ids["serial"])
        self.assertIn(b",gpt8", grub)
        self.assertIn(ids["serial"].encode(), grub)
        self.assertNotIn(b"set default", grub)
        self.assertNotIn(self.facts["primary"].encode(), limine + grub)
        early = secondary.early(review)
        self.assertEqual(early[secondary.BINDING + "/primary"], self.facts["primary"].encode())
        for bad in ("", "a/b", ids["efi"] + "\n", "0" * 8 + "-0000-0000-0000-" + "0" * 12):
            with self.assertRaises(catalog.Refusal):
                secondary.limine_entry(bad)
        for n, serial in ((0, ids["serial"]), (129, ids["serial"]), (True, ids["serial"]),
                          (8, "ABCD-1234\n"), (8, "ABCD1234")):
            with self.assertRaises(catalog.Refusal):
                secondary.menu_entry(n, serial)

    def test_prevent_overlapping_kernel_options_and_unsafe_paths(self):
        protected = secondary.protect("root=LABEL=fedora quiet")
        self.assertIn("module_blacklist=apple_sep", protected)
        for line in ("module-blacklist=a", "rd.driver.blacklist=x", "modprobe.blacklist=foo",
                     "apple_sep.os_uuid_hi=0", "apple-sep.os_uuid_lo=1", "aurora.vendorfw=old",
                     protected, "one\ntwo"):
            with self.assertRaises(catalog.Refusal):
                secondary.protect(line)
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "unsafe").symlink_to(root)
            for relative in ("unsafe/file", "a/../file", "/outside", "a//file"):
                with self.assertRaises(catalog.Refusal):
                    secondary.child(root, relative, parents=True)

    def test_detect_and_refuse_disagreeing_handoffs(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            chosen = base / "chosen"
            (chosen / "aurora,boot-security").mkdir(parents=True)
            (base / "compatible").write_bytes(b"apple,j313\0apple,t8103\0")
            for name, value in (("aurora,boot-security/policy", "off"),
                                ("u-boot,version", "fixture"),
                                ("asahi,efi-system-partition", uid(4)),
                                ("apfs-preboot-uuid", uid(43))):
                (chosen / name).write_bytes(value.encode() + b"\0")
            target.admit(target.detect(base))
            (chosen / "aurora,efi-system-partition").write_text(uid(5))
            with self.assertRaises(catalog.Refusal):
                target.admit(target.detect(base))


class LinuxMenuTests(unittest.TestCase):
    def test_export_kernel_choices_are_exclusive(self):
        parser = cli.arguments()
        command = ["export-runtime", "--output", "runtime.zip", "--kernel-dir", "kit/7.4.0-aurora27"]
        args = parser.parse_args(command)
        with patch.object(live, "export_runtime", return_value=MANIFEST) as export:
            self.assertEqual(cli.execute(args), {"runtime_sha256": MANIFEST})
            export.assert_called_once_with(Path("runtime.zip"), None, Path("kit/7.4.0-aurora27"))
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            parser.parse_args(command + ["--kernel-release", "7.4.0-aurora28"])

    def menu(self, board, inputs):
        with patch.object(cli, "host_board", return_value=board), patch("builtins.input", side_effect=inputs):
            with contextlib.redirect_stdout(io.StringIO()):
                return cli.menu()

    def test_only_creator_on_pc(self):
        self.assertIsNone(self.menu(None, [""]))
        args = self.menu(None, ["2", "1", "1", "1", "1"])
        self.assertEqual(args, ["preview", "--model", "j313", "--profile", "fedora-kde"])
        self.assertEqual(self.menu("j715", ["1", "2", "2", "1"]),
                         ["preview", "--model", "j715", "--profile", "fedora-gnome"])
        self.assertEqual(self.menu("j313", ["2", "/media", MANIFEST]),
                         ["plan", "--source", "/media", "--manifest-sha256", MANIFEST])

    def test_no_implicit_build_or_direct_flash(self):
        answers = ["1", "1", "1", "2", "installer.img", "runtime.zip", MANIFEST]
        self.assertIsNone(self.menu(None, answers + ["no"]))
        args = cli.arguments().parse_args(self.menu(None, answers + ["BUILD"]))
        self.assertEqual((args.action, args.profile, args.model), ("build", "fedora-kde", "j313"))
        self.assertEqual(args.runtime_sha256, MANIFEST)
        self.assertIsNone(self.menu(None, ["1", "1", "1", "2", ""]))

    def test_picker_is_explicit_and_j313_kde_only(self):
        choices = ["1", "1", "1", "3", "reset.img", "runtime.zip", MANIFEST]
        for board in (None, "j715", "j313"):
            self.assertIsNone(self.menu(board, choices + [""]))
            args = cli.arguments().parse_args(self.menu(board, choices + ["BUILD"]))
            self.assertEqual((args.action, str(args.output), str(args.runtime), args.runtime_sha256),
                             ("picker-build", "reset.img", "runtime.zip", MANIFEST))
        self.assertIsNone(self.menu(None, ["1", "2", "1", "3", ""]))
        self.assertIsNone(self.menu(None, ["1", "1", "2", "3", ""]))

    def test_apple_linux_creator_can_use_a_trusted_runtime(self):
        answers = ["1", "1", "1", "2", "installer.img"]
        self.assertIsNone(self.menu("j313", answers + [""]))
        self.assertIsNone(self.menu("j313", answers + ["1", "runtime.zip", ""]))
        archive = self.menu("j313", answers + ["1", "runtime.zip", MANIFEST, "BUILD"])
        self.assertEqual(archive, self.menu(None, answers + ["runtime.zip", MANIFEST, "BUILD"]))
        native = cli.arguments().parse_args(self.menu("j715", answers + ["2", "BUILD"]))
        self.assertEqual((native.action, native.runtime, native.runtime_sha256), ("build", None, None))

    @patch.object(os, "geteuid", return_value=1000)
    def test_invalid_runtime_stops_before_os_download(self, _uid):
        with tempfile.TemporaryDirectory() as tmp, patch.object(cli, "prepare") as prepare:
            folder = Path(tmp)
            runtime = folder / "arm64.zip"
            build = ["build", "--model", "j313", "--output", str(folder / "disk.img")]
            archive = ["--runtime", str(runtime), "--runtime-sha256"]
            with zipfile.ZipFile(runtime, "x") as kit:
                kit.writestr("unrelated", b"x")
            pin = hashlib.sha256(runtime.read_bytes()).hexdigest()
            for opts, reason in ((archive + [MANIFEST], "digest mismatch"),
                                 (archive + [pin], "runtime inventory"),
                                 (archive + [pin, "--kernel-release", "custom"], "pins its kernel")):
                with self.subTest(reason), self.assertRaisesRegex(ValueError, reason):
                    cli.execute(cli.arguments().parse_args(build + opts))
                prepare.assert_not_called()
            self.assertEqual(list(folder.iterdir()), [runtime])

    def test_local_runtime_requires_fedora_builder(self):
        host = SimpleNamespace(machine="aarch64", release="6.19.0-arch")
        with patch.object(os, "uname", return_value=host):
            with self.assertRaisesRegex(ValueError, "Fedora Aurora"):
                live.check_runtime(None, None, None)
            release = "6.19.0.aurora.aarch64"
            with patch.object(Path, "is_file", return_value=True):
                live.check_runtime(None, None, release)
            with patch.object(Path, "is_file", return_value=False):
                with self.assertRaisesRegex(ValueError, "incomplete local"):
                    live.check_runtime(None, None, release)
        with patch.object(os, "uname", return_value=SimpleNamespace(machine="x86_64")):
            with self.assertRaisesRegex(ValueError, "trusted ARM64"):
                live.check_runtime(None, None, release)

    @patch.object(os, "geteuid", return_value=1000)
    def test_runtime_is_checked_again_when_imported(self, _uid):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            runtime = folder / "arm64.zip"
            manifest = {"kernel": "6.19.0.aurora.aarch64", "version": 2, "modules": ["vfat"]}
            with zipfile.ZipFile(runtime, "x") as kit:
                kit.writestr("runtime.json", json.dumps(manifest))
                for name in ("vmlinuz", "linuxaa64.efi.stub", "runtime.zst"):
                    kit.writestr(name, b"fixture")
            pin = hashlib.sha256(runtime.read_bytes()).hexdigest()
            args = cli.arguments().parse_args(["build", "--model", "j313", "--output", str(folder / "disk.img"),
                                               "--runtime", str(runtime), "--runtime-sha256", pin])
            with patch.object(cli, "prepare", return_value={"manifest_sha256": MANIFEST}), \
                    patch.object(cli, "image", return_value={"image": "built"}):
                self.assertEqual(cli.execute(args)["image"], "built")
            self.assertEqual(list(folder.iterdir()), [runtime])
            runtime.write_bytes(b"different after preflight")
            with self.assertRaisesRegex(ValueError, "digest mismatch"):
                live._import_runtime(folder, runtime, pin)
            self.assertFalse((folder / "vmlinuz").exists())

    def test_non_apple_cannot_request_local_install(self):
        with patch.object(cli, "host_board", return_value=None):
            for name in ("plan", "install"):
                with self.assertRaisesRegex(ValueError, "only USB creation"):
                    cli.execute(type("Options", (), {"action": name})())
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "compatible"
            path.write_bytes(b"apple,j313\0apple,t8103\0")
            self.assertIsNone(cli.host_board(path, "x86_64"))
            self.assertEqual(cli.host_board(path, "aarch64"), "j313")
            path.write_bytes(b"apple,j313\0invalid\0")
            self.assertIsNone(cli.host_board(path, "aarch64"))
        self.assertEqual(cli.model("MacBookAir10,1"), "j313")
        self.assertEqual(cli.model("apple,j715"), "j715")


if __name__ == "__main__":
    unittest.main()
