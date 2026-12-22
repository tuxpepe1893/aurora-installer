# SPDX-License-Identifier: MIT
"""Signed synthetic Fedora catalogs and offline installer media. No network or device access."""
import base64
import copy
from email.message import Message
import hashlib
import http.client
import io
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import unittest
from unittest.mock import Mock, call, patch
import urllib.error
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


class Response(io.BytesIO):
    """A complete HTTPS reply or a transport failure after the first few bytes."""
    def __init__(self, body, failure=None, status=200, lengths=()):
        super().__init__(body)
        self.failure = failure
        self.status = status
        self.headers = Message()
        for value in lengths:
            self.headers["Content-Length"] = value

    def read(self, size=-1):
        if self.failure and self.tell():
            raise self.failure
        return super().read(min(size, 5) if self.failure else size)


def ranged(body, start, width, failure=None):
    end = min(start + width, len(body))
    reply = Response(body[start:end], failure, 206, (str(end - start),))
    reply.headers["Content-Range"] = f"bytes {start}-{end-1}/{len(body)}"
    return reply


class RangeTests(unittest.TestCase):
    body = b"0123456789abcdefABC"
    url = BASE + "/" + NAME

    def setUp(self):
        self.enterContext(patch.object(catalog, "RANGE_BYTES", 8))
        self.opener = self.enterContext(patch.object(catalog.urllib.request, "build_opener"))
        self.wait = self.enterContext(patch.object(catalog.time, "sleep"))
        self.request = self.opener.return_value.open
        self.sink = io.BytesIO()

    def transfer(self, *replies):
        self.request.side_effect = replies
        catalog.download(self.url, self.sink, len(self.body), catalog.digest(self.body))

    def test_retry_only_failed_range_with_one_budget_for_the_file(self):
        # Partial stale data and the corresponding digest must both be discarded.
        self.transfer(ranged(self.body, 0, 8), ranged(b"X" * len(self.body), 8, 8, TimeoutError()),
                      ranged(self.body, 8, 8), ConnectionResetError(), ranged(self.body, 16, 8))
        self.assertEqual(self.sink.getvalue(), self.body)
        self.assertEqual(self.wait.call_args_list, [call(1), call(2)])
        spans = ["0-7", "8-15", "8-15", "16-18", "16-18"]
        for request, span in zip(self.request.call_args_list, spans, strict=True):
            req, = request.args
            self.assertEqual(request.kwargs, {"timeout": 90})
            self.assertEqual(req.full_url, self.url)
            self.assertEqual(req.get_header("Range"), "bytes=" + span)
            self.assertEqual(req.get_header("Accept-encoding"), "identity")
        self.opener.assert_called_with(catalog.ReleaseRedirect)
        redirect = catalog.ReleaseRedirect()
        trusted = redirect.redirect_request(req, None, 302, "redirect", {},
                                            "https://release-assets.githubusercontent.com/fixture")
        self.assertEqual(trusted.get_header("Range"), "bytes=16-18")
        with self.assertRaises(catalog.Refusal):
            redirect.redirect_request(req, None, 302, "redirect", {}, "https://example.org/fixture")

    def test_multiple_ranges_do_not_reset_retry_budget(self):
        with self.assertRaises(ConnectionAbortedError):
            self.transfer(TimeoutError(), ranged(self.body, 0, 8), ConnectionResetError(),
                          ranged(self.body, 8, 8), ConnectionAbortedError())
        self.assertEqual(self.wait.call_args_list, [call(1), call(2)])
        self.assertEqual(self.request.call_count, 5)
        self.assertEqual(self.sink.getvalue(), b"")

    def test_only_first_range_can_accept_a_complete_body(self):
        self.transfer(Response(self.body, lengths=(str(len(self.body)),)))
        self.assertEqual(self.request.call_count, 1)
        self.assertEqual(self.sink.getvalue(), self.body)
        self.wait.assert_not_called()

    def test_invalid_range_is_final(self):
        for field, values in (("Content-Range", []), ("Content-Range", ["bytes 0-7/19"]),
                              ("Content-Range", ["bytes 8-14/19"]), ("Content-Range", ["bytes 8-15/20"]),
                              ("Content-Range", ["bytes 8-15/19"] * 2), ("Content-Length", []),
                              ("Content-Length", ["9"]), ("Content-Length", ["8", "8"]),
                              ("Content-Encoding", ["gzip"]), ("Transfer-Encoding", ["chunked"])):
            with self.subTest(field=field, values=values):
                self.request.reset_mock()
                bad = ranged(self.body, 8, 8)
                del bad.headers[field]
                for value in values:
                    bad.headers[field] = value
                with self.assertRaises(catalog.Refusal):
                    self.transfer(ranged(self.body, 0, 8), bad)
                self.assertEqual(self.request.call_count, 2)
                self.assertEqual(self.sink.getvalue(), b"")
                self.wait.assert_not_called()

    def test_partial_or_mixed_file_is_never_published(self):
        for data in (None, b"AB", b"ABCD", b"XYZ"):
            self.request.reset_mock()
            if data is None:
                tail = Response(self.body)  # whole-file fallback at a non-zero offset
            else:
                tail = Response(data, status=206, lengths=("3",))
                tail.headers["Content-Range"] = "bytes 16-18/19"
            with self.assertRaises(catalog.Refusal):
                self.transfer(ranged(self.body, 0, 8), ranged(self.body, 8, 8), tail)
            self.assertEqual(self.request.call_count, 3)
            self.assertEqual(self.sink.getvalue(), b"")
            self.wait.assert_not_called()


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

    def test_restart_only_interrupted_signed_part(self):
        dest = self.source / "downloaded"
        visits, attempts = [], []
        parts = [p["fileName"] for p in catalog.components(self.row)]

        def request(url, timeout):
            self.assertEqual(timeout, 90)
            name = url.rsplit("/", 1)[1]
            visits.append(name)
            data = (self.source / name).read_bytes()
            if name == parts[1]:
                stage, = [p for p in dest.iterdir() if p.is_dir()]
                self.assertEqual(stat.S_IMODE(stage.stat().st_mode), 0o700)
                attempts.append(stage)
                if len(attempts) == 1:
                    return Response(b"stale", TimeoutError())
                self.assertFalse(attempts[0].exists())
            return Response(data, lengths=(str(len(data)),))

        with patch.object(catalog.urllib.request, "build_opener") as opener, patch.object(catalog.time, "sleep") as wait:
            opener.return_value.open.side_effect = request
            catalog.fetch(dest, BOARD, PROFILE, CHANNEL, progress=lambda _: None)
        self.assertEqual(visits, [catalog.CATALOG, META, parts[0], parts[1], parts[1], parts[2]])
        wait.assert_called_once_with(1)
        self.assertEqual(set(p.name for p in dest.iterdir()), set(visits))
        with catalog.verified(dest, BOARD, PROFILE, CHANNEL) as (_, _, ids, _):
            self.assertEqual(ids, IDS)

    def test_ranged_fetch_never_publishes_unverified_bytes_or_reuses_them(self):
        width = 128 * 1024
        large = NAME + ".part01"
        body = (self.source / large).read_bytes()
        self.assertGreater(len(body), width)

        def request(req, timeout):
            if isinstance(req, str):
                return Response((self.source / req.rsplit("/", 1)[1]).read_bytes())
            self.assertEqual(req.full_url, BASE + "/" + large)
            self.assertFalse((dest / large).exists())
            start = len(starts) * width
            starts.append(start)
            if corrupt and not start:
                return ranged(b"X" + body[1:], start, width)
            return ranged(body, start, width)

        with patch.object(catalog, "RANGE_BYTES", width), patch.object(catalog.urllib.request, "build_opener") as op:
            op.return_value.open.side_effect = request
            dest, starts, corrupt = self.source / "bad", [], True
            with self.assertRaisesRegex(catalog.Refusal, "digest"):
                catalog.fetch(dest, BOARD, PROFILE, CHANNEL, progress=lambda _: None)
            self.assertEqual(starts, list(range(0, len(body), width)))
            self.assertEqual({p.name for p in dest.iterdir()}, {catalog.CATALOG, META, NAME + ".part00"})
            with self.assertRaises(FileExistsError):
                catalog.fetch(dest, BOARD, PROFILE, CHANNEL, progress=lambda _: None)
            dest, starts, corrupt = self.source / "good", [], False
            catalog.fetch(dest, BOARD, PROFILE, CHANNEL, progress=lambda _: None)
            self.assertEqual(starts, list(range(0, len(body), width)))
            with catalog.verified(dest, BOARD, PROFILE, CHANNEL) as (_, _, ids, _):
                self.assertEqual(ids, IDS)

    def test_network_retry_limit_and_write_only_output(self):
        body = b"verified input"
        url = BASE + "/" + NAME
        for succeeds in (False, True):
            sink = Mock(spec=["write"])
            sink.write.side_effect = len
            with patch.object(catalog.urllib.request, "build_opener") as opener, \
                    patch.object(catalog.time, "sleep") as wait:
                request = opener.return_value.open
                request.side_effect = [urllib.error.URLError(TimeoutError()),
                                       Response(b"stale", ConnectionResetError()),
                                       Response(body) if succeeds else ConnectionAbortedError()]
                if succeeds:
                    catalog.download(url, sink, len(body), catalog.digest(body))
                    sink.write.assert_called_once_with(body)
                else:
                    with self.assertRaises(ConnectionAbortedError):
                        catalog.download(url, sink, len(body), catalog.digest(body))
                    sink.write.assert_not_called()
                self.assertEqual(request.call_args_list, [call(url, timeout=90)] * 3)
                self.assertEqual(wait.call_args_list, [call(1), call(2)])

    def test_invalid_response_or_policy_failure_is_final(self):
        body = b"verified input"
        url = BASE + "/" + NAME
        for response in (Response(body[:-1]), Response(body + b"!"), Response(b"X" * len(body)),
                         Response(body, status=206), Response(body, lengths=("1",)),
                         Response(body, lengths=("xyz",)), Response(body, lengths=("14", "14")),
                         Response(body, http.client.RemoteDisconnected("malformed")),
                         Response(body, http.client.IncompleteRead(b"x")), urllib.error.URLError("bad URL"),
                         urllib.error.HTTPError(url, 403, "denied", {}, None), catalog.Refusal("bad redirect")):
            with self.subTest(response=type(response)), patch.object(catalog.urllib.request, "build_opener") as opener, \
                    patch.object(catalog.time, "sleep") as wait:
                sink = io.BytesIO()
                opener.return_value.open.side_effect = [response]
                with self.assertRaises((catalog.Refusal, OSError, http.client.HTTPException)):
                    catalog.download(url, sink, len(body), catalog.digest(body))
                self.assertEqual(sink.getvalue(), b"")
                self.assertEqual(opener.return_value.open.call_count, 1)
                wait.assert_not_called()

    def test_local_timeout_is_not_a_network_retry(self):
        sink = Mock(spec=["write"])
        sink.write.side_effect = TimeoutError("local output")
        with patch.object(catalog.urllib.request, "build_opener") as opener, patch.object(catalog.time, "sleep") as wait:
            opener.return_value.open.side_effect = [Response(b"data")]
            with self.assertRaisesRegex(TimeoutError, "local output"):
                catalog.download(BASE + "/" + NAME, sink, 4, catalog.digest(b"data"))
            self.assertEqual(opener.return_value.open.call_count, 1)
            wait.assert_not_called()

    def test_failed_sync_or_bad_retry_discards_only_unpublished_artifact(self):
        names = [catalog.CATALOG, META, NAME + ".part00", NAME + ".part01"]
        inputs = [(self.source / name).read_bytes() for name in names]
        for sync_error in (False, True):
            with self.subTest(sync_error=sync_error), patch.object(catalog.urllib.request, "build_opener") as opener, \
                    patch.object(catalog.time, "sleep") as wait, patch.object(catalog.os, "fsync") as sync:
                dest = self.source / ("sync" if sync_error else "bad-retry")
                replies = [Response(data) for data in inputs[:-1]]
                if sync_error:
                    replies.append(Response(inputs[-1]))
                    sync.side_effect = [None, None, TimeoutError("storage")]
                else:
                    replies.extend([TimeoutError(), Response(b"X" * len(inputs[-1]))])
                opener.return_value.open.side_effect = replies
                with self.assertRaises(TimeoutError if sync_error else catalog.Refusal):
                    catalog.fetch(dest, BOARD, PROFILE, CHANNEL, progress=lambda _: None)
                self.assertEqual(wait.call_args_list, [] if sync_error else [call(1)])
                self.assertEqual(opener.return_value.open.call_count, len(replies))
                self.assertEqual({p.name for p in dest.iterdir()}, set(names[:-1]))
                for name, value in zip(names[:-1], inputs[:-1], strict=True):
                    self.assertEqual((dest / name).read_bytes(), value)

    def test_unsigned_catalog_timeout_and_failed_signature_are_final(self):
        for index, reply in enumerate((TimeoutError(), Response(b'{"schema_version":1}'))):
            with patch.object(catalog.urllib.request, "build_opener") as opener, \
                    patch.object(catalog.time, "sleep") as wait:
                opener.return_value.open.side_effect = [reply]
                with self.assertRaises((TimeoutError, catalog.Refusal)):
                    catalog.fetch(self.source / f"attempt{index}", BOARD, PROFILE, CHANNEL)
                self.assertEqual(opener.return_value.open.call_count, 1)
                wait.assert_not_called()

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
