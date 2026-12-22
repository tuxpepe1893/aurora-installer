# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Private research extraction with toy sources, no network or disk devices."""
import contextlib
from dataclasses import replace
import hashlib
import json
import os
from pathlib import Path
import plistlib
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock
import zipfile

_paths = sys.path[:]
try:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools/linux-installer"))
    import firmware_research as research
    from firmware_research import fw
finally:
    sys.path[:] = _paths


class TestResearch(unittest.TestCase):
    def setUp(self):
        self.dest = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.path = self.dest / "example.ipsw"
        self.pinned = fw._qualified("j313")
        self.enterContext(mock.patch.object(os, "getuid", return_value=self.dest.stat().st_uid or 1))
        self.enterContext(mock.patch.object(os, "geteuid", side_effect=os.getuid))
        if self.dest.stat().st_uid == 0:
            # Test the unprivileged code path without writing outside the fixture.
            self.enterContext(mock.patch.object(Path, "lstat", autospec=True, side_effect=self._stat))
        self.enterContext(mock.patch.object(fw.urllib.request, "build_opener",
                                            side_effect=AssertionError("network forbidden")))

    @staticmethod
    def _stat(path):
        st = os.stat(path, follow_symlinks=False)
        return SimpleNamespace(st_uid=1, st_mode=st.st_mode, st_nlink=st.st_nlink, st_size=st.st_size)

    def local(self, *, board="0x26", variant="Production", duplicate=False, bad_os=False):
        version, build = "27.3", "26C123"
        payload = b"synthetic-system"
        kernel = b"synthetic-kernel"
        name = "system.dmg.aea"
        parts = {"OS": {"Info": {"Path": name, "HashMethod": "sha2-384"}, "Trusted": not bad_os,
                        "Digest": hashlib.sha384(b"decoded").digest()},
                 "KernelCache": {"Info": {"Path": "kernelcache.fake"},
                                 "Digest": hashlib.sha384(kernel).digest()}}
        info = {"DeviceClass": "j313ap", "Variant": "macOS Customer",
                "RestoreBehavior": "Erase", "BuildNumber": build,
                "VariantContents": {"OS": variant, "Firmware": "macOSProduction",
                                    "InstalledKernelCache": "macOSProduction"}}
        identity = {"ApChipID": "0x8103", "ApBoardID": board, "ApSecurityDomain": "0x01",
                    "Manifest": parts, "Info": info}
        raw = plistlib.dumps({"ProductBuildVersion": build, "ProductVersion": version,
                               "SupportedProductTypes": ["MacBookAir10,1"],
                               "BuildIdentities": [identity] * (2 if duplicate else 1)})
        with zipfile.ZipFile(self.path, "w") as z:
            z.writestr("BuildManifest.plist", raw)
            z.writestr(name, b"damaged" if bad_os else payload)
            z.writestr("kernelcache.fake", kernel)
        data = self.path.read_bytes()
        url = f"https://updates.cdn-apple.com/synthetic/UniversalMac_{version}_{build}_Restore.ipsw"
        selected = replace(self.pinned, board_id=0x26, version=version, build=build, url=url,
                           manifest_sha256=fw._sha(raw), source_bytes=len(data),
                           experimental=True, distributions=())
        return selected, hashlib.sha1(data, usedforsecurity=False).hexdigest()

    def test_apple_digest_covers_decoded_system(self):
        data = b"decoded"
        archive = SimpleNamespace(size=len(data), pread=lambda n, off: data[off:off + n])
        self.assertEqual(research._decoded_hash(archive, hashlib.sha384(data).digest()), fw._sha(data))
        self.assertRaises(fw.FirmwareError, research._decoded_hash, archive,
                          hashlib.sha384(b"encrypted").digest())

    def test_short_overlong_or_empty(self):
        for data, size in ((b"123", 0), (b"123", 2), (b"1", 2), (b"", (64 << 30) + 1)):
            self.assertRaises(fw.FirmwareError, research._hash, lambda off, n: data, size)
        body = b"123456789"
        with mock.patch.object(research, "CHUNK", 4):
            got = research._hash(lambda off, n: body[off:off + n], len(body))
            self.assertEqual(got, fw._sha(body))

    def check(self, selected, checksum):
        with self.path.open("rb") as f, mock.patch.object(research, "_wifi_module", return_value="shikoku"):
            return research._verify_source(f.fileno(), selected, checksum)

    def test_source_measured_without_sidecar(self):
        selected, checksum = self.local()
        self.path.with_suffix(".ipsw.sha256").write_text("a" * 64)
        _, board, hashes = self.check(selected, checksum)
        self.assertEqual(board, "shikoku")
        self.assertEqual(hashes["sha256"], fw._sha(self.path.read_bytes()))
        self.assertEqual(hashes["member_sha256"], fw._sha(b"synthetic-system"))
        self.assertRaises(fw.FirmwareError, fw.validate_selection, selected)
        self.assertRaises(fw.FirmwareError, self.check, selected, "f" * 40)
        self.assertRaises(fw.FirmwareError, self.check, replace(selected, manifest_sha256="0" * 64),
                          checksum)
        self.assertRaises(fw.FirmwareError, self.check, replace(selected, source_bytes=1), checksum)

    def test_require_production_product_and_intact_member(self):
        for changes in ({"board": "0x2e"}, {"variant": "Development"},
                        {"duplicate": True}, {"bad_os": True}):
            with self.subTest(changes=changes):
                self.assertRaises(fw.FirmwareError, self.check, *self.local(**changes))

    def test_feed_and_range_must_agree(self):
        selected, checksum = self.local()
        offered = fw.Latest("j313", "recipe-unavailable", "unqualified", selected.version,
                            selected.build, selected.url, selected.source_bytes, selected.manifest_sha256)
        with mock.patch.object(fw, "inspect_latest", return_value=offered) as observed, \
                mock.patch.object(fw.urllib.request, "build_opener"), \
                mock.patch.object(fw, "_product_record",
                                  return_value=(selected.version, selected.build, selected.url,
                                                checksum)):
            self.assertEqual(research._offer("j313"), (selected, checksum))
            for change in ({"board": "j715"}, {"build": "27D123"}, {"status": "feed-unavailable"},
                           {"source_bytes": (32 << 30) + 1}):
                observed.return_value = replace(offered, **change)
                self.assertRaises(fw.FirmwareError, research._offer, "j313")

    def test_quarantine_and_refuse_replacement(self):
        selected, checksum = self.local()
        member = "system.dmg.aea"
        camera = {"files": [{"name": "camera"}]}
        recipes = {"isp-ane": ("j313", camera)}
        image = SimpleNamespace(member=member, zip=None)

        def collect(*args):
            return [(fw.CONTROLLER, fw.FWFile("synthetic", b"x" * 0x18000))]

        with mock.patch.object(research, "_offer", return_value=(selected, checksum)), \
                mock.patch.object(research, "_wifi_module", return_value="shikoku"), \
                mock.patch.object(research, "_open_image", return_value=contextlib.nullcontext(image)), \
                mock.patch.object(research, "_recipes", return_value=recipes), \
                mock.patch.object(fw, "_collect", side_effect=collect):
            result = research.stage_research("j313", self.path, self.dest)
            self.assertFalse(result["deployable"])
            self.assertFalse((self.dest / "vendorfw").exists())
            research_dir = self.dest / f"research-j313-{selected.build}"
            self.assertEqual(json.loads((research_dir / "report.json").read_bytes()), result)
            for name, expected in result["recipes"].items():
                self.assertEqual(fw._sha((research_dir / name).read_bytes()), expected)
            self.assertEqual(fw._verify(research_dir / "model-only",
                                        "sha256:" + result["sha256"]["firmware.cpio"]), result["files"])
            self.assertRaises(fw.FirmwareError, fw.extract, result, self.dest)
            self.assertRaises(fw.FirmwareError, research.stage_research, "j313", self.path, self.dest)

    def test_reject_link_missing_model_and_failed_package(self):
        selected, checksum = self.local()
        link = self.dest / "other.ipsw"
        link.symlink_to(self.path)
        for model, path in ((None, self.path), ("j999", self.path), ("j313", link)):
            self.assertRaises(fw.FirmwareError, research.stage_research, model, path, self.dest)
        with mock.patch.object(research, "_offer", return_value=(selected, "0" * 40)):
            self.assertRaisesRegex(fw.FirmwareError, "checksum", research.stage_research,
                                   "j313", self.path, self.dest)
        self.assertEqual(set(self.dest.iterdir()), {link, self.path})

    def test_temporary_download_rechecks_apple_and_releases_file(self):
        selected, checksum = self.local()
        body = self.path.read_bytes()

        class Source(contextlib.nullcontext):
            MAX_WORKERS = 3

            def __init__(self, url, size, **kwargs):
                self.url, self.size = url, size
                super().__init__(self)

            def get(self, offset, n):
                return body[offset:offset + n]

        def confirmed(fd, directory, source, expected, digest):
            self.assertEqual((directory, source, expected), (self.dest, selected, checksum))
            self.assertEqual(os.fstat(fd).st_nlink, 0)
            self.assertEqual(os.pread(fd, len(body), 0), body)
            self.assertEqual(digest, fw._sha(body))
            return {"deployable": False}

        with mock.patch.object(research, "CHUNK", 37), \
                mock.patch.object(fw.urllib.request, "build_opener"), \
                mock.patch.object(fw.aea_ro, "Ranges", Source), \
                mock.patch.object(research, "_publish_measurement", side_effect=confirmed) as publish, \
                mock.patch.object(research, "_offer", return_value=(selected, checksum)) as offer, \
                mock.patch.object(os, "statvfs", return_value=SimpleNamespace(f_bavail=4 << 30,
                                                                             f_frsize=1)) as space:
            result = research.latest_download("j313", self.dest)
            self.assertFalse(result["deployable"])
            self.assertEqual(offer.call_count, 2)
            self.assertEqual(list(self.dest.iterdir()), [self.path])
            with mock.patch.object(Source, "get", return_value=b"short"):
                self.assertRaisesRegex(fw.FirmwareError, "short", research.latest_download,
                                       "j313", self.dest)
            offer.return_value = selected, "a" * 40
            self.assertRaisesRegex(fw.FirmwareError, "feed", research.latest_download, "j313", self.dest)
            offer.side_effect = [(selected, checksum), (selected, "b" * 40)]
            self.assertRaisesRegex(fw.FirmwareError, "changed", research.latest_download,
                                   "j313", self.dest)
            self.assertEqual(publish.call_count, 1)
            self.assertEqual(list(self.dest.iterdir()), [self.path])
            offer.side_effect = None
            space.return_value = SimpleNamespace(f_bavail=1, f_frsize=1)
            self.assertRaisesRegex(fw.FirmwareError, "working space", research.latest_download,
                                   "j313", self.dest)

    def test_component_limit_and_manifest_digest(self):
        payload = b"compressed bytes" * 4
        member = {"Info": {"Path": "fixture.dmg"}, "Digest": hashlib.sha384(payload).digest()}
        with zipfile.ZipFile(self.path, "w", compression=zipfile.ZIP_DEFLATED) as z:
            z.writestr(member["Info"]["Path"], payload)
        with zipfile.ZipFile(self.path) as z:
            out = self.dest / "component"
            research._component_to_file(z, member, out, 512)
            self.assertEqual(out.read_bytes(), payload)
            self.assertRaises(fw.FirmwareError, research._component_to_file, z, member,
                              self.dest / "excess", 32)
            self.assertRaises(fw.FirmwareError, research._component_to_file, z,
                              member | {"Digest": b"bad"}, self.dest / "bad", 512)

    def test_legacy_scope_and_radio_link_resolution(self):
        selected = research._legacy_source("j313")
        self.assertEqual((selected.version, selected.chip, selected.board_id), ("13.5", 0x8103, 0x26))
        self.assertRaises(fw.FirmwareError, fw.validate_selection, selected)
        self.assertRaises(fw.FirmwareError, research.stage_legacy, "j715", self.dest)
        vol = mock.Mock()
        vol.resolve.side_effect = lambda name: (1, 10) if name.endswith("/alias") else (2, 8)
        vol.read_file.return_value = b"wifi"
        vol.readlink.return_value = "real"
        self.assertEqual(research._legacy_wifi(vol, "folder", "alias"), b"wifi")
        for target in ("..", "../other", "/file", "alias"):
            vol.readlink.return_value = target
            self.assertRaises(fw.FirmwareError, research._legacy_wifi, vol, "folder", "alias")

    def test_bluetooth_requires_both_matching_vendor_pairs(self):
        vol = mock.Mock()
        entries = {f"BCM4378B1_1_PCIE_macOS_Shikoku_OS_{v}_1.{ext}": (1, 8)
                   for v in ("MUR", "USI") for ext in ("ptb", "bin")}
        entries["BCM4378B1_1_PCIE_macOS_Capri_OS_MUR_1.bin"] = (1, 8)
        vol.children.return_value = entries
        vol.resolve.return_value = (0, 4)
        files = research._bluetooth_inputs(vol)
        actual = dict(research._bluetooth(((name, b"test") for name, _ in files), self.dest))
        self.assertEqual(actual.keys(), research._BT_FILES)
        entries["BCM4378B1_1_PCIE_macOS_Shikoku_OS_MUR_2.bin"] = (1, 8)
        self.assertRaises(fw.FirmwareError, research._bluetooth_inputs, vol)
        del entries["BCM4378B1_1_PCIE_macOS_Shikoku_OS_MUR_2.bin"]
        del entries["BCM4378B1_1_PCIE_macOS_Shikoku_OS_MUR_1.bin"]
        self.assertRaises(fw.FirmwareError, research._bluetooth_inputs, vol)

    def test_verify_legacy_completion_and_reject_changes(self):
        def package(scratch, _):
            names = research._BT_FILES | {"apple/ispane-j313.afpp"}
            names |= {"brcm/brcmfmac4378b1-pcie.apple,shikoku" + ext
                      for ext in (".bin", ".clm_blob", "-RASP-u.txt")}
            items = [(key, fw.FWFile(key, b"fake")) for key in names]
            items.append((fw.CONTROLLER, fw.FWFile("controller", b"u" * 0x18000)))
            return fw._package(scratch, items)

        hashes = {key: "2" * 96 for key in ("BaseSystem", "DeviceTree", "KernelCache")}
        disk = SimpleNamespace(f_bavail=5 << 30, f_frsize=1)
        with mock.patch.object(research, "_legacy_package", side_effect=package), \
                mock.patch.object(research, "_legacy_components", return_value=hashes), \
                mock.patch.object(os, "statvfs", return_value=disk):
            report = research.stage_legacy("j313", self.dest)
            self.assertRaises(fw.FirmwareError, research.stage_legacy, "j313", self.dest)
        output = self.dest / "research-j313-22G74"
        digest = fw._sha((output / "report.json").read_bytes())
        self.assertEqual(research.verify_research("j313", output, digest), report)
        self.assertFalse(report["deployable"])
        self.assertRaises(fw.FirmwareError, research.verify_research, "j715", output, digest)
        self.assertRaises(fw.FirmwareError, research.verify_research, "j313", output, "e" * 64)
        extra = output / "surprise"
        extra.write_bytes(b"unknown")
        self.assertRaises(fw.FirmwareError, research.verify_research, "j313", output, digest)
        extra.unlink()
        part = output / "model-only" / "firmware.tar"
        saved = self.dest / "relocated"
        part.rename(saved)
        part.symlink_to(saved)
        self.assertRaises(fw.FirmwareError, research.verify_research, "j313", output, digest)
        part.unlink()
        part.write_bytes(b"changed")
        self.assertRaises(fw.FirmwareError, research.verify_research, "j313", output, digest)


if __name__ == "__main__":
    unittest.main()
