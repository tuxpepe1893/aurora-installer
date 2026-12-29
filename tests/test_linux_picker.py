# SPDX-License-Identifier: MIT
"""Read-only checks and disposable files for the J313 Apple Startup Options builder."""
import hashlib
import json
import subprocess
import os
from pathlib import Path
import plistlib
import shutil
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools/linux-installer"))
try:
    import aurora_linux
    import flash
    import media
    import picker
    import picker_app
finally:
    sys.path.pop(0)

MIB = media.MIB
PART = "c39db4e0-4faa-410b-84e5-1bb24af8abcd"


class BuilderTests(unittest.TestCase):
    def test_new_command_requires_pins_and_refuses_root_or_clobber(self):
        parser = aurora_linux.arguments()
        args = parser.parse_args(["picker-image", "--source", "prepared", "--manifest-sha256", "a" * 64,
                                  "--runtime", "runtime.zip", "--runtime-sha256", "b" * 64,
                                  "--output", "out.img"])
        with patch("os.geteuid", return_value=0), self.assertRaises(picker.Refusal):
            aurora_linux.execute(args)
        with patch("os.geteuid", return_value=1000), self.assertRaises(picker.Refusal):
            args.output = Path(__file__)
            aurora_linux.execute(args)
        with self.assertRaises(picker.Refusal):
            picker._prepare(None, None, {"profile": "fedora-gnome"}, None, None, None, None)

    def test_no_efi_fallback_in_picker_layout(self):
        layout = picker._layout(6 << 30, PART)
        self.assertIn(b'name="Install Aurora Fedora"', layout)
        self.assertIn(media.PICKER_TYPE.encode(), layout)
        self.assertNotIn(media.ESP.encode(), layout)
        for length, part in ((127 * MIB, PART), (6 << 30, "bad"), (500 * MIB + 1, PART)):
            with self.assertRaises(picker.Refusal):
                picker._layout(length, part)

    def test_volume_inventory_refuses_links(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d)
            (path / "link").symlink_to("absent")
            with self.assertRaises(picker.Refusal):
                picker._inventory(path)

    def test_fat_marker_matches_aurora_contract(self):
        self.assertEqual(picker_app.MARKER, {"AppName": "Install Aurora Fedora.app",
                                             "ProductBuildVersion": "00A191", "ProductVersion": "12.1"})
        self.assertEqual(picker_app.MARKER["AppName"], picker_app.BUNDLE)


class BindingTests(unittest.TestCase):
    def test_only_the_primary_fedora_profile_is_accepted(self):
        doc = {"profile": "fedora-kde", "board": "j313"}
        sizes = (500 * MIB, 1024 * MIB, 14578352128)
        ids = {"kind": "install-ids-v1"}
        for profile, lengths, bindings in (
            (dict(doc, board="j314c"), sizes, ids), (dict(doc, profile="fedora-gnome"), sizes, ids),
            (doc, sizes, {"kind": "other"}), (doc, (*sizes[:2], 1 << 30), ids),
            (doc, (500 * MIB, 16 * MIB, sizes[-1]), ids)
        ):
            with self.assertRaises(picker.Refusal):
                picker._prepare(None, None, profile, lengths, bindings, None, None)

    def test_picker_reset_has_no_partition_or_boot_policy_operations(self):
        base = ROOT / "tools/linux-installer/Picker"
        sources = "\n".join(f.read_text() for f in base.glob("*.swift"))
        for name in ("addPartition", "partitionDisk", "eraseDisk", "eraseVolume", "resizeContainer",
                     "configure-boot", "setBoot", "/bin/sh", "/usr/bin/python", "openNewPartition"):
            self.assertNotIn(name, sources)
        self.assertIn('["-d", "-v", utf8(boot.group)]', sources)

    def test_guest_rejects_non_files_and_keeps_boot_read_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp)
            (stage / "boot.img").write_bytes(b"boot")
            (stage / "root.img").write_bytes(b"root")
            def runtime(folder, *_):
                (folder / "runtime.zst").touch()
                (folder / "more").mkdir()
                return "test", []
            def archive(root, out, **_):
                out.touch()
                self.assertEqual(set(picker.COMPANION), {p.name for p in (root / "companion").iterdir()})
                self.assertEqual(json.loads((root / "build.json").read_bytes())["sizes"], [4, 4])
            with (patch("picker.live._import_runtime", side_effect=runtime),
                  patch("picker.live._embed"), patch("picker.catalog.check_kernel_image"),
                  patch("picker.live._archive", side_effect=archive), patch("picker.subprocess.run") as run):
                run.return_value = subprocess.CompletedProcess([], 0, b"AURORA_PICKER_IMAGES_READY", b"")
                picker._guest(stage, {}, None, None)
                args = list(map(str, run.call_args.args[0]))
                self.assertIn("file=/boot.img,format=raw,if=none,id=disk0,readonly=on", args)
                self.assertEqual(args[args.index(str(stage / "boot.img")) - 1], "--ro-bind")
                self.assertEqual(args[args.index(str(stage / "root.img")) - 1], "--bind")
                self.assertEqual(args[args.index("-nic") + 1], "none")
                (stage / "root.img").unlink()
                (stage / "root.img").symlink_to(stage / "boot.img")
                with self.assertRaises(picker.Refusal):
                    picker._guest(stage, {}, None, None)
                run.assert_called_once()


TOOLS = ("sfdisk", "mkfs.fat", "mcopy", "mmd", "fsck.fat")


@unittest.skipUnless(all(shutil.which(t) for t in TOOLS), "requires Linux FAT and GPT tools")
class DiskTests(unittest.TestCase):
    def test_picker_geometry_and_relocated_backup(self):
        with tempfile.TemporaryDirectory() as folder:
            d = Path(folder)
            fat = d / "fat.img"
            with fat.open("xb") as f:
                f.truncate(128 * MIB)
            media.run("mkfs.fat", "-F", "32", "-S", "512", "-g", "64/32", "-h", "2048",
                      "-n", media.PICKER_LABEL, fat)
            marker = d / ".IAPhysicalMedia"
            marker.write_bytes(plistlib.dumps(picker_app.MARKER))
            media.run("mcopy", "-i", fat, marker, "::/")
            media.run("mmd", "-i", fat, "::/Images", "::/" + picker_app.BUNDLE)
            image = d / "fixture.img"
            with image.open("xb") as f:
                f.truncate(130 * MIB)
            media.run("sfdisk", "--quiet", "--wipe", "never", "--wipe-partitions", "never", image,
                      input=picker._layout(128 * MIB, PART))
            with image.open("r+b") as f, fat.open("rb") as src:
                f.seek(MIB)
                media.checked_copy(src, f)
            with flash._source(image, media.file_hash(image)) as source, tempfile.TemporaryFile(dir=d) as out:
                capacity = 153 * MIB
                out.truncate(capacity)
                flash._transfer(source, out.fileno(), capacity, lambda: None, lambda: None)
                _, table = flash._table(out.fileno(), capacity)
                self.assertEqual(flash.wd.entry_info(table["entries"][0])["uuid"].lower(), PART)
                self.assertFalse(any(table["entries"][1]))
            with image.open("r+b", buffering=0) as f:
                for pos in (MIB + 71, MIB + 28, MIB + 6 * 512 + 3):
                    original = os.pread(f.fileno(), 1, pos)
                    os.pwrite(f.fileno(), bytes([original[0] ^ 1]), pos)
                    with self.assertRaises(picker.Refusal):
                        flash._image_layout(f.fileno(), image.stat().st_size)
                    os.pwrite(f.fileno(), original, pos)
            media.run("mdel", "-i", f"{image}@@{MIB}", "::/.IAPhysicalMedia")
            with self.assertRaises(picker.Refusal), flash._source(image, media.file_hash(image)):
                self.fail("missing installer marker")

    def test_large_fat_exact_length_regression(self):
        with tempfile.TemporaryDirectory() as directory:
            volume = Path(directory) / "vol"
            with volume.open("xb") as f:
                f.truncate(6 << 30)
            media.run("mkfs.fat", "-F", "32", "-S", "512", "-g", "64/32", "-h", "2048",
                      "-n", media.PICKER_LABEL, volume)
            with volume.open("rb") as f:
                self.assertEqual(struct.unpack_from("<II", f.read(512), 28), (2048, 6 << 21))


@unittest.skipUnless(os.environ.get("AURORA_PICKER_BUILD_TEST") == "1", "opt-in Embedded Swift toolchain")
class BundleTests(unittest.TestCase):
    def test_signed_native_app_and_resource_mutations(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            volume = base / "root"
            volume.mkdir()
            pin = hashlib.sha256(b"index").hexdigest()
            picker_app.build(base, volume, pin)
            contents = volume / picker_app.BUNDLE / "Contents"
            self.assertEqual(len(picker_app.inspect(volume, pin)), 64)
            for path, offset in ((contents / "MacOS" / picker_app.EXECUTABLE, 4096),
                                 (contents / "Resources/AuroraInstaller.icns", 50)):
                before = path.read_bytes()
                data = bytearray(before)
                data[offset] ^= 1
                path.write_bytes(data)
                with self.assertRaises(picker.Refusal):
                    picker_app.inspect(volume, pin)
                path.write_bytes(before)
            with self.assertRaises(picker.Refusal):
                picker_app.inspect(volume, "f" * 64)


if __name__ == "__main__":
    unittest.main()
