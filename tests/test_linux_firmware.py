# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Offline model-firmware tests. No network, device or installed firmware."""
import contextlib
from dataclasses import replace
import hashlib
import io
import json
from pathlib import Path
import plistlib
import struct
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

_paths = sys.path[:]
try:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools/linux-installer"))
    import firmware as fw
finally:
    sys.path[:] = _paths


def tlv(tag, data):
    size = len(data)
    n = size.to_bytes((size.bit_length() + 7) // 8, "big")
    return bytes([tag]) + (bytes([128 + len(n)]) + n if size >= 128 else n) + data


def kernel():
    header = b"2214A_RCFG".ljust(0x2f, b"\0") + struct.pack("<I", 0x18000)
    return tlv(48, tlv(22, b"IM4P") + tlv(22, b"krnl") + tlv(22, b"v")
               + tlv(4, header + b"k" * 0x18000))


def identity():
    return {"Info": {"DeviceClass": "j313ap", "Variant": "macOS Customer",
                     "RestoreBehavior": "Erase"}, "ApChipID": "0x8103", "ApBoardID": "0x26",
            "Manifest": {"OS": {"Info": {"Path": "example.dmg.aea"}, "Digest": b"0" * 48},
                         "KernelCache": {"Info": {"Path": "kernelcache.release.demo"},
                                         "Digest": hashlib.sha384(kernel()).digest()}}}


def manifest(*items):
    return plistlib.dumps({"ProductVersion": "27.2", "ProductBuildVersion": "26B123",
                           "SupportedProductTypes": ["MacBookAir10,1"],
                           "BuildIdentities": list(items)})


class Ranges:
    def __init__(self, data):
        self.body = data
        self.size = len(data)
        self.fetched = 0

    def get(self, offset, n):
        if not 0 <= offset < offset + n <= self.size:
            raise AssertionError("range outside synthetic image")
        self.fetched += n
        return self.body[offset:offset + n]

    def pread(self, count, start):
        return self.get(start, count)


def record(name, data, offset):
    h = fw._sha(data)
    return {"name": name, "source": name, "transform": "identity", "compressed": False,
            "size": len(data), "raw_sha256": h, "sha256": h,
            "storage": [{"size": len(data), "sha256": h,
                         "spans": [{"offset": offset, "size": len(data)}]}]}


class Firmware(unittest.TestCase):
    def setUp(self):
        # An unmocked network call or unintended host probe fails the test.
        self.enterContext(mock.patch.object(fw.urllib.request, "build_opener",
                                            side_effect=AssertionError("unexpected network")))
        self.enterContext(mock.patch.object(fw.radio, "mac_board",
                                            side_effect=AssertionError("unexpected host query")))
        self.j313 = fw._qualified("j313")
        self.j715 = fw._qualified("j715")

    def test_target_normalization(self):
        for name in ("apple,j313", "J313AP", "j313", "MacBookAir10,1"):
            self.assertEqual(fw.target_board(name), "j313")
        self.assertEqual(fw.target_board("Mac16,13"), "j715")
        with mock.patch.object(fw.radio, "mac_board", return_value="j715"):
            self.assertEqual(fw.target_board(), "j715")
        with mock.patch.object(fw.radio, "mac_board", return_value=None):
            self.assertRaises(fw.FirmwareError, fw.target_board)
        for value in ("", "j715\n", "J313AP/../", "apple,t8103", "macbook", 313):
            self.assertRaises(fw.FirmwareError, fw.target_board, value)
        self.assertRaises(fw.FirmwareError, fw.resolve, "j9999")

    def test_qualification_and_resources(self):
        for selected, chip, radio in ((self.j313, 0x8103, "shikoku"), (self.j715, 0x8132, "kos")):
            self.assertEqual(selected.chip, chip)
            self.assertEqual(fw._recipe(selected, "radio-firmware")[0], radio)
            self.assertEqual(fw._recipe(selected, "isp-ane")[0], selected.board)
        self.assertEqual(self.j715.board_id, 0x2e)
        self.assertTrue(self.j715.experimental)
        self.assertNotIn("fedora", self.j313.distributions)

    def test_only_exact_apple_sources(self):
        s = self.j313
        self.assertTrue(fw._apple(s.version, s.build, s.url))
        for url in ("http://" + s.url[8:], s.url + "?token=other",
                    s.url.replace(".com/", ".com.evil/"), s.url.replace("26B123", "26B123a")):
            self.assertFalse(fw._apple(s.version, s.build, url))
        self.assertRaises(fw.FirmwareError, fw._NoRedirect().redirect_request)

    def test_pinned_customer_erase(self):
        item = identity()
        raw = manifest(item)
        s = replace(self.j313, manifest_sha256=fw._sha(raw))
        self.assertEqual(fw._identity(s, raw), item["Manifest"])
        self.assertRaises(fw.FirmwareError, fw._identity, s, raw + b"x")
        for change in ({"ApChipID": "0x8132"}, {"Info": item["Info"] | {"DeviceClass": "j715ap"}},
                       {"Info": item["Info"] | {"RestoreBehavior": "Update"}},
                       {"Info": item["Info"] | {"Variant": "Development"}}):
            other = manifest(item | change)
            self.assertRaises(fw.FirmwareError, fw._identity,
                              replace(s, manifest_sha256=fw._sha(other)), other)
        duplicate = manifest(item, item)
        self.assertRaises(fw.FirmwareError, fw._identity,
                          replace(s, manifest_sha256=fw._sha(duplicate)), duplicate)
        self.assertRaises(fw.FirmwareError, fw._identity, replace(s, board_id=0x2e), raw)
        self.assertRaises(fw.FirmwareError, fw._identity, replace(s, build="26C91"), raw)

    def test_small_bounded_reads(self):
        stream = fw._Stream(Ranges(b"123456"))
        stream.seek(-2, 2)
        self.assertEqual(stream.read(), b"56")
        self.assertEqual(stream.read(10), b"")
        self.assertRaises(fw.FirmwareError, stream.seek, -1)
        self.assertRaises(fw.FirmwareError, stream.get, 0, (64 << 20) + 1)
        stream.ranges.fetched = 256 << 20
        self.assertRaises(fw.FirmwareError, stream.get, 0, 1)

    def test_read_verified_compressed_attribute(self):
        payload = b"content"
        attr = struct.pack("<IIQ", fw.apfs_ro.DECMPFS_MAGIC, 9, len(payload)) + b"\xcc" + payload
        entry = record("file", payload, 0)
        entry.update(compressed=True, storage=record("file", attr, 0)["storage"])
        self.assertEqual(fw._file(Ranges(attr), entry), payload)
        for bad in (entry | {"size": 3}, entry | {"sha256": "0" * 64},
                    entry | {"source": "other"}):
            self.assertRaises(fw.FirmwareError, fw._file, Ranges(attr), bad)
        self.assertRaises(fw.FirmwareError, fw._file, Ranges(attr[:-1]), entry)
        self.assertRaises(fw.FirmwareError, fw._file, Ranges(attr[:-1] + b"!"), entry)

    def image(self, bad_kernel=False, bad_wifi=False):
        raw = manifest(identity())
        body = io.BytesIO()
        with zipfile.ZipFile(body, "w", zipfile.ZIP_DEFLATED) as z:
            z.writestr("BuildManifest.plist", raw)
            z.writestr("kernelcache.release.demo", b"not the kernel" if bad_kernel else kernel())
        data = body.getvalue()
        selected = replace(self.j313, manifest_sha256=fw._sha(raw), source_bytes=len(data))
        wifi = []
        system = bytearray()
        for name, value in (("shikoku.trx", b"radio"), ("shikoku.clmb", b"policy"),
                            ("P-shikoku_M-RASP.txt", b"key=value\n")):
            if bad_wifi and name.endswith("clmb"):
                continue
            wifi.append(record("usr/share/firmware/wifi/C-4378__s-B1/" + name, value, len(system)))
            system.extend(value)
        ane = record("System/Library/Isp/afpp/j313/ispane.afpp", b"ane", len(system))
        system.extend(b"ane")
        tables = {"radio-firmware": ("shikoku", {"files": wifi, "system_image": {}}),
                  "isp-ane": ("j313", {"files": [ane], "system_image": {}})}

        @contextlib.contextmanager
        def open_zip(url, size):
            self.assertEqual((url, size), (selected.url, selected.source_bytes))
            stream = fw._Stream(Ranges(data))
            with zipfile.ZipFile(stream) as z:
                yield z, stream

        self.enterContext(mock.patch.object(fw, "_zip", open_zip))
        self.enterContext(mock.patch.object(fw, "_recipe", side_effect=lambda s, g: tables.get(g)))
        self.enterContext(mock.patch.object(fw, "_system", return_value=Ranges(system)))
        self.enterContext(mock.patch.object(fw, "_qualified", return_value=selected))
        dest = Path(self.enterContext(tempfile.TemporaryDirectory()))
        return selected, dest

    def test_real_converters_and_package_interop(self):
        s, dest = self.image()
        result = fw.extract(s, dest)
        package = dest / "vendorfw"
        pin = "sha256:" + result["cpio_sha256"]
        self.assertTrue(result["isp_ane"])
        self.assertEqual(result["files"], 5)
        for name, digest in result["sha256"].items():
            self.assertEqual(fw._sha((package / name).read_bytes()), digest)
        self.assertRaises(fw.FirmwareError, fw.extract, s, dest)
        with mock.patch.object(fw.radio, "mac_board", return_value="j313"), \
                mock.patch.object(fw.radio, "os_fw_version", return_value=s.version):
            checked = fw.check_local(s, package, pin)
            self.assertEqual(set(checked), {"board", "in_place_only", "cpio_sha256"})
            self.assertRaises(fw.FirmwareError, fw.check_local, s, package, "sha256:" + "1" * 64)
            with mock.patch.object(fw.radio, "mac_board", return_value="j715"):
                self.assertRaises(fw.FirmwareError, fw.check_local, s, package, pin)
            (package / "firmware.tar").write_bytes(b"changed")
            self.assertRaises(fw.FirmwareError, fw.check_local, s, package, pin)

    def test_wrong_kernel_refused_before_publication(self):
        s, dest = self.image(bad_kernel=True)
        self.assertRaisesRegex(fw.FirmwareError, "component digest", fw.extract, s, dest)
        self.assertEqual(list(dest.iterdir()), [])

    def test_incomplete_radio_refused_before_publication(self):
        s, dest = self.image(bad_wifi=True)
        self.assertRaisesRegex(fw.FirmwareError, "incomplete Wi-Fi", fw.extract, s, dest)
        self.assertEqual(list(dest.iterdir()), [])

    def test_changed_pin_or_advisory_record_cannot_stage(self):
        s, dest = self.image()
        for other in (replace(s, board="j715"), replace(s, source_bytes=s.source_bytes + 1),
                      replace(s, url="https://example.invalid/"), replace(s, chip=0x8132),
                      fw.Latest("j313", "qualified", "advisory")):
            self.assertRaises(fw.FirmwareError, fw.extract, other, dest)
        self.assertEqual(list(dest.iterdir()), [])

    def test_advisory_no_feed(self):
        with mock.patch.object(fw.ipsw, "feed", return_value=[]):
            s = fw._advisory(self.j715, None)
        self.assertEqual(s.feed_status, "unavailable")
        self.assertTrue(s.warnings)
        self.assertEqual(s.build, self.j715.build)

    def test_product_feed_selection(self):
        s = self.j313
        record = {"Restore": {"ProductVersion": s.version, "BuildVersion": s.build,
                              "FirmwareURL": s.url, "FirmwareSHA1": "0" * 40}}
        for product in ("MacBookAir10,1", "Mac16,13"):
            doc = {"MobileDeviceSoftwareVersionsByVersion": {"1": {
                "MobileDeviceSoftwareVersions": {product: {s.build: record}}}}}
            read = mock.Mock(return_value=io.BytesIO(plistlib.dumps(doc)))
            if product == "MacBookAir10,1":
                self.assertEqual(fw._product_release(s.board, read), (s.version, s.build, s.url))
            else:
                self.assertRaises(fw.FirmwareError, fw._product_release, s.board, read)

    def test_inspection_never_stages_unpinned_image(self):
        s, dest = self.image()
        headers = {"Content-Length": str(s.source_bytes)}
        response = mock.MagicMock()
        response.__enter__.return_value = mock.Mock(status=200, headers=headers)
        opener = mock.Mock(open=mock.Mock(return_value=response))
        with mock.patch.object(fw.urllib.request, "build_opener", return_value=opener), \
                mock.patch.object(fw, "_product_release", return_value=(s.version, s.build, s.url)):
            result = fw.inspect_latest("j313")
            self.assertFalse(result.deployable)
            self.assertEqual(result.status, "recipe-unavailable")
            self.assertEqual(result.manifest_sha256, s.manifest_sha256)
            self.assertRaises(fw.FirmwareError, fw.extract, result, dest)


if __name__ == "__main__":
    unittest.main()
