# SPDX-License-Identifier: MIT
"""Signed synthetic Fedora catalogs and offline installer media. No network or device access."""
import base64
import copy
import hashlib
import io
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid
import zipfile

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools/linux-installer"))
try:
    import catalog
    import media
finally:
    sys.path.pop(0)

BOARD, PROFILE, CHANNEL = "j313", "fedora-kde", "rc"
NAME = f"{PROFILE}-build-42.zip"
BASE = f"{catalog.RELEASES}/payload-{PROFILE}-42"
META = f"installer-data-{PROFILE}.json"
VOLUME = 256 * catalog.MIB
IDS = {"kind": "install-ids-v1", "esp_serial": "85FA-FD6C",
       "boot_uuid": "f243ce4d-909b-4c00-83d9-a0ff86cf048f",
       "root_uuid": "8bb5b62c-9570-4524-9d5b-b06782460ec6"}


def payload():
    # Valid superblock identity fields at the real offsets, with zero padding.
    stream = io.BytesIO()
    block = bytes(1 << 20)
    with zipfile.ZipFile(stream, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=1) as archive:
        for image in ("boot", "root"):
            data = bytearray(block)
            if image == "boot":
                data[1080:1082] = b"\x53\xef"
                data[1128:1144] = uuid.UUID(IDS["boot_uuid"]).bytes
            else:
                data[0x10040:0x10048] = b"_BHRfS_M"
                data[0x10020:0x10030] = uuid.UUID(IDS["root_uuid"]).bytes
            with archive.open(image + ".img", "w") as member:
                member.write(data)
                for _ in range(VOLUME // len(block) - 1):
                    member.write(block)
        for name in ("BOOT/BOOTAA64.EFI", "fedora/grubaa64.efi", "fedora/grub.cfg"):
            archive.writestr("esp/EFI/" + name, b"synthetic")
    return stream.getvalue()


def metadata():
    partitions = [
        {"name": "EFI", "type": "EFI", "source": "esp", "format": "fat",
         "copy_firmware": True, "copy_installer_data": True, "volume_id": "0x85FAFD6C"},
        {"name": "Boot", "type": "Linux", "image": "boot.img"},
        {"name": "Root", "type": "Linux", "image": "root.img", "expand": True},
    ]
    return {"os_list": [{"omarchy_target": "apple-silicon-full-os",
                         "layout_kind": "fedora-btrfs-v1", "recovery_gui": "omarchy-native-v1",
                         "package": NAME, "installation_profile": PROFILE, "aurora_install_ids": IDS.copy(),
                         "partitions": [p | {"size": f"{VOLUME}B"} for p in partitions]}]}


def descriptor(name, data):
    return {"fileName": name, "sizeBytes": len(data), "sourceURL": BASE + "/" + name,
            "sha256": catalog.digest(data)}


class CatalogTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.payload = payload()

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.source = Path(temp.name)
        self.signer = Ed25519PrivateKey.generate()
        public = self.signer.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
        key = self.source / "test.pub"
        key.write_bytes(public)
        self.enterContext(patch.multiple(catalog, KEY=key, KEY_HASH=hashlib.sha256(public).hexdigest()))
        meta = media.encoded(metadata())
        (self.source / META).write_bytes(meta)
        # Boundaries cross the first local header and the final end-of-ZIP record.
        parts = []
        for n, chunk in enumerate((self.payload[:11], self.payload[11:-15], self.payload[-15:])):
            name = f"{NAME}.part{n:02d}"
            (self.source / name).write_bytes(chunk)
            parts.append(descriptor(name, chunk))
        self.row = {"deviceIdentifier": "apple," + BOARD, "status": "enabled",
                    "installationProfile": PROFILE, "metadataArtifact": descriptor(META, meta),
                    "metadataDigest": catalog.digest(meta), "payloadDigest": catalog.digest(self.payload),
                    "payloadArtifact": descriptor(NAME, self.payload) | {"parts": parts}}
        self.data = {"schemaVersion": 5, "channel": CHANNEL,
                     "sequence": catalog.FLOORS[PROFILE][CHANNEL], "models": [self.row]}
        (self.source / catalog.CATALOG).write_bytes(self.wrap(self.data))

    def wrap(self, data):
        body = media.encoded(data)
        return media.encoded({"schema_version": 1, "catalog": base64.b64encode(body).decode(),
                              "signature": base64.b64encode(self.signer.sign(body)).decode()})

    def release(self, data):
        return catalog.release(self.wrap(data), BOARD, PROFILE, CHANNEL)

    def test_signed_split_archive_across_boundaries(self):
        with catalog.verified(self.source, BOARD, PROFILE, CHANNEL) as (row, sizes, ids, archive):
            self.assertEqual((sizes, ids), ((VOLUME,) * 3, IDS))
            self.assertEqual(row["catalogDigest"], catalog.digest(media.encoded(self.data)))
            self.assertEqual(archive.read("esp/EFI/fedora/grub.cfg"), b"synthetic")
            file = archive.fp
            file.seek(0)
            self.assertEqual(file.read(32), self.payload[:32])
            file.seek(-21, os.SEEK_END)
            self.assertEqual(file.read(32), self.payload[-21:])

    def test_signed_one_piece(self):
        del self.row["payloadArtifact"]["parts"]
        (self.source / NAME).write_bytes(self.payload)
        (self.source / catalog.CATALOG).write_bytes(self.wrap(self.data))
        with catalog.verified(self.source, BOARD, PROFILE, CHANNEL) as (row, *_):
            self.assertEqual(len(catalog.components(row)), 1)

    def test_wrong_key_or_changed_catalog(self):
        wrapper = json.loads(self.wrap(self.data))
        wrapper["catalog"] = base64.b64encode(b"{}").decode()
        with self.assertRaisesRegex(catalog.Refusal, "signature"):
            catalog.release(media.encoded(wrapper), BOARD, PROFILE, CHANNEL)
        catalog.KEY.write_bytes(bytes(32))
        with self.assertRaisesRegex(catalog.Refusal, "trust root"):
            self.release(self.data)

    def test_invalid_duplicate_and_nonfinite_json(self):
        for blob in (b'{"a":1,"a":1}', b'{"z":NaN}', b'{"x":{"a":1,"a":2}}', b"null", b"\x80"):
            with self.subTest(blob=blob), self.assertRaises(catalog.Refusal):
                catalog.document(blob)

    def test_signed_wrong_lane_model_or_time(self):
        for update in ({"sequence": self.data["sequence"] - 1}, {"channel": "testing"},
                       {"sequence": True}, {"schemaVersion": 4}, {"models": []},
                       {"models": [self.row, self.row]},
                       {"models": [self.row | {"status": "disabled"}]},
                       {"models": [self.row | {"installationProfile": "fedora-gnome"}]},
                       {"issuedAt": "2000-01-01T00:00:00Z", "expiresAt": "2000-02-01T00:00:00Z"},
                       {"issuedAt": "2098-01-01T00:00:00Z", "expiresAt": "2099-02-01T00:00:00Z"}):
            with self.subTest(update=list(update)), self.assertRaises(catalog.Refusal):
                self.release(self.data | update)
        with self.assertRaises(catalog.Refusal):
            catalog.release(self.wrap(self.data), "j715", PROFILE, CHANNEL)

    def test_signed_unexpected_release_destination(self):
        for field, value in (("fileName", "../image.zip"), ("sourceURL", "https://example.org/a"),
                             ("sizeBytes", True), ("sizeBytes", 1024), ("parts", [])):
            row = copy.deepcopy(self.row)
            row["payloadArtifact"][field] = value
            with self.subTest(field=field), self.assertRaises(catalog.Refusal):
                self.release(self.data | {"models": [row]})
        self.row["payloadArtifact"]["parts"].reverse()
        with self.assertRaises(catalog.Refusal):
            self.release(self.data)

    def test_payload_mutation_before_and_during_read(self):
        part = self.source / (NAME + ".part00")
        with self.assertRaisesRegex(catalog.Refusal, "changed during"):
            with catalog.verified(self.source, BOARD, PROFILE, CHANNEL):
                part.write_bytes(b"x" * 11)
        with self.assertRaisesRegex(catalog.Refusal, "part verification"):
            with catalog.verified(self.source, BOARD, PROFILE, CHANNEL):
                self.fail("a modified part reached deployment")

    def test_wrong_whole_image_digest(self):
        self.row["payloadDigest"] = catalog.digest(b"other data")
        (self.source / catalog.CATALOG).write_bytes(self.wrap(self.data))
        with self.assertRaisesRegex(catalog.Refusal, "image verification"):
            with catalog.verified(self.source, BOARD, PROFILE, CHANNEL):
                self.fail("different full digest reached deployment")

    def test_bad_partition_policy_or_id(self):
        for update in ({"layout_kind": "other"}, {"package": "../boot.img"}, {"partitions": []},
                       {"aurora_install_ids": IDS | {"boot_uuid": IDS["root_uuid"]}},
                       {"aurora_install_ids": IDS | {"esp_serial": "ABCD-0000"}}):
            raw = media.encoded({"os_list": [metadata()["os_list"][0] | update]})
            (self.source / META).write_bytes(raw)
            row = self.row | {"metadataArtifact": descriptor(META, raw),
                              "metadataDigest": catalog.digest(raw)}
            with self.subTest(field=next(iter(update))), self.assertRaises(catalog.Refusal):
                catalog.metadata(self.source, row)
        with self.assertRaises(catalog.Refusal):
            catalog.metadata(self.source, self.row)

    def test_names_links_and_cross_profile_headers(self):
        for label in ("/absolute", "../parent", "name/./alias", "trailing.", "dir//name", "file\0suffix"):
            with self.subTest(name=label), self.assertRaises(catalog.Refusal):
                catalog.check_member(zipfile.ZipInfo(label))
        info = zipfile.ZipInfo("esp/EFI/fedora/link")
        info.external_attr = (stat.S_IFLNK | 0o777) << 16
        with self.assertRaises(catalog.Refusal):
            catalog.check_member(info)
        with zipfile.ZipFile(io.BytesIO(self.payload)) as archive, self.assertRaises(catalog.Refusal):
            catalog.check_files(archive, (VOLUME,) * 3, IDS | {"root_uuid": str(uuid.uuid4())})
        stream = io.BytesIO()
        with zipfile.ZipFile(stream, "w") as archive:
            archive.writestr("a/b", b"1")
            archive.writestr("A/B", b"2")
        with zipfile.ZipFile(stream) as archive, self.assertRaisesRegex(catalog.Refusal, "ambiguous"):
            catalog.check_files(archive, (VOLUME,) * 3, IDS)

    def test_manifest_pin_and_board(self):
        names = {}
        for name in media.VENDOR:
            target = self.source / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(b"synthetic data " + name.encode())
            names[name] = media.file_hash(target)
        doc = {"format": 1, "board": BOARD, "profile": PROFILE, "channel": CHANNEL,
               "version": "27.2", "build": "26B123", "manifest": "a" * 64, "vendor": names,
               "catalog": self.release(self.data)["catalogDigest"], "payload": self.row["payloadDigest"]}
        raw = media.encoded(doc)
        (self.source / media.MANIFEST).write_bytes(raw)
        pin = hashlib.sha256(raw).hexdigest()
        with media.opened(self.source, pin, board=BOARD):
            pass
        for digest, board in ((pin, "j715"), ("0" * 64, BOARD)):
            with self.assertRaises(catalog.Refusal), media.opened(self.source, digest, board=board):
                self.fail("board or manifest mismatch")
        (self.source / media.VENDOR[0]).write_bytes(b"different")
        with self.assertRaisesRegex(catalog.Refusal, "model firmware"):
            media.selection(self.source, pin)


if __name__ == "__main__":
    unittest.main()
