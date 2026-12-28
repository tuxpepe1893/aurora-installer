# SPDX-License-Identifier: MIT
"""Unit and adversarial security tests for Stage 1 owner discovery and 1TR enrol runner."""
from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import pty
import select
import shutil
import stat
import subprocess
import sys
import tempfile
import termios
import threading
import time
import unittest
from unittest.mock import patch

REPO = Path(__file__).resolve().parents[1]
TOOLS_UPGRADE = REPO / "tools" / "upgrade"
if str(TOOLS_UPGRADE) not in sys.path:
    sys.path.insert(0, str(TOOLS_UPGRADE))

import aurora_owner as AO  # noqa: E402

ENROL_SCRIPT = TOOLS_UPGRADE / "aurora-stage1-enrol.sh"
PTY_HELPER = TOOLS_UPGRADE / "aurora-auth-pty.sh"
UPGRADE_SCRIPT = TOOLS_UPGRADE / "aurora-upgrade"

VGID_J413 = "48333F92-92CD-4FE5-8457-E175EF9E15CB"
VGID_J413_MACOS = "C072B6F1-DD11-4F6E-B7FB-979D285A1FD6"
UID_J413 = "E19C3DD5-373D-462D-BBFA-135DD8022F37"

VGID_J473 = "BD6981F6-D60D-4787-9E1A-69C84A35A2C4"
VGID_J473_MACOS = "C5C64740-B8CC-4B62-BE49-D043D2CF86F5"
UID_J473 = "A0303FE0-4DDB-4EB7-BC84-73831A8342FC"

UID_ALICE = "11111111-2222-3333-4444-555555555555"
UID_BOB = "66666666-7777-8888-9999-AAAAAAAAAAAA"
UID_STALE = "DEADBEEF-0000-4000-8000-000000000001"
UID_MBSETUP = "FFFFEEEE-DDDD-CCCC-BBBB-AAAA000000F8"


def _plist_bytes(obj: dict, fmt=plistlib.FMT_XML) -> bytes:
    return plistlib.dumps(obj, fmt=fmt)


def _apfuse_info_block(volumes: list[dict]) -> str:
    lines = ["container", "  block size   4096"]
    for v in volumes:
        lines.append(f"volume slot {v['slot']}: {v['name']}")
        lines.append(f"  uuid         {v.get('uuid', '11111111-1111-1111-1111-111111111111')}")
        if v.get("group"):
            lines.append(f"  group uuid   {v['group'].lower()}")
        lines.append(f"  role         {v['role']}")
        lines.append(f"  sealed       {'true' if v.get('sealed') else 'false'}")
        lines.append(f"  encrypted    {'true' if v.get('encrypted') else 'false'}")
    return "\n".join(lines) + "\n"


class FakeApfuse:
    """In-memory mock of `apfuse` (`info`, `walk`, `cat`) across multiple APFS containers."""

    def __init__(self):
        self.infos: dict[str, str] = {}
        self.walks: dict[tuple[str, int], list[str]] = {}
        self.files: dict[tuple[str, int, str], bytes] = {}
        self.calls: list[list[str]] = []

    def add_container(self, dev: str, volumes: list[dict]):
        self.infos[dev] = _apfuse_info_block(volumes)

    def add_file(self, dev: str, slot: int, path: str, content: bytes):
        self.files[(dev, slot, path)] = content
        self.walks.setdefault((dev, slot), []).append(path)

    def run(self, cmd: list[str]) -> tuple[int, bytes, bytes]:
        self.calls.append(list(cmd))
        sub = cmd[1]
        if sub == "info":
            dev = cmd[2]
            if dev not in self.infos:
                return 1, b"", b"no such device"
            return 0, self.infos[dev].encode(), b""
        if sub == "walk":
            slot = int([a.split("=", 1)[1] for a in cmd if a.startswith("--volume=")][0])
            dev = cmd[-1]
            entries = self.walks.get((dev, slot), [])
            return 0, ("\n".join(entries) + "\n").encode(), b""
        if sub == "cat":
            slot = int([a.split("=", 1)[1] for a in cmd if a.startswith("--volume=")][0])
            path = cmd[-2]
            dev = cmd[-1]
            data = self.files.get((dev, slot, path))
            if data is None:
                return 1, b"", b"not found"
            return 0, data, b""
        return 2, b"", b"unsupported"


def _add_isc(fake: FakeApfuse, isc_dev: str, vgid: str, *, active=True, retired=False):
    fake.add_container(isc_dev, [
        {"slot": 0, "name": "iSCPreboot", "role": "preboot(0x0010)"},
        {"slot": 1, "name": "xART", "role": "xart(0x0100)"},
        {"slot": 2, "name": "Hardware", "role": "hardware(0x0140)"},
    ])
    if active:
        fake.add_file(isc_dev, 0, f"/{vgid}/LocalPolicy/{'AA' * 48}.img4", b"img4")
    if retired:
        fake.add_file(isc_dev, 0, f"/{vgid}/LocalPolicy.before-upgrade/{'BB' * 48}.img4", b"img4")


def _add_macos_container(
    fake: FakeApfuse,
    dev: str,
    macos_vgid: str,
    *,
    encrypted_data: bool,
    admin_plist: dict | None,
    crypto_plist: dict | None,
    all_plist: dict | None = None,
    dslocal: dict[str, dict] | None = None,
    fmt=plistlib.FMT_XML,
):
    fake.add_container(dev, [
        {"slot": 0, "name": "Macintosh HD", "role": "system(0x0001)", "group": macos_vgid, "sealed": True, "encrypted": False},
        {"slot": 1, "name": "Preboot", "role": "preboot(0x0010)", "sealed": False, "encrypted": False},
        {"slot": 2, "name": "Recovery", "role": "recovery(0x0004)", "sealed": False, "encrypted": False},
        {"slot": 4, "name": "Data", "role": "data(0x0040)", "group": macos_vgid, "sealed": False, "encrypted": encrypted_data},
    ])
    if admin_plist is not None:
        fake.add_file(dev, 1, f"/{macos_vgid}/var/db/AdminUserRecoveryInfo.plist", _plist_bytes(admin_plist, fmt))
    if crypto_plist is not None:
        fake.add_file(dev, 1, f"/{macos_vgid}/var/db/CryptoUserInfo.plist", _plist_bytes(crypto_plist, fmt))
    if all_plist is not None:
        fake.add_file(dev, 1, f"/{macos_vgid}/var/db/AllUsersInfo.plist", _plist_bytes(all_plist, fmt))
    if dslocal is not None:
        for fname, pl in dslocal.items():
            fake.add_file(dev, 4, f"/private/var/db/dslocal/nodes/Default/users/{fname}", _plist_bytes(pl, fmt))


def _add_stub_container(
    fake: FakeApfuse,
    dev: str,
    vgid: str,
    *,
    admin_plist: dict | None,
    crypto_plist: dict | None = None,
    all_plist: dict | None = None,
    marker="/IAPhysicalMedia-disabled.plist",
    encrypted_data=True,
    fmt=plistlib.FMT_XML,
):
    fake.add_container(dev, [
        {"slot": 0, "name": "Aurora - Data", "role": "data(0x0040)", "group": vgid, "sealed": False, "encrypted": encrypted_data},
        {"slot": 1, "name": "Aurora Fedora Remix", "role": "system(0x0001)", "group": vgid, "sealed": False, "encrypted": False},
        {"slot": 2, "name": "Preboot", "role": "preboot(0x0010)", "sealed": False, "encrypted": False},
        {"slot": 3, "name": "Recovery", "role": "recovery(0x0004)", "sealed": False, "encrypted": False},
    ])
    fake.add_file(dev, 1, marker, b"<plist/>")
    if admin_plist is not None:
        fake.add_file(dev, 2, f"/{vgid}/var/db/AdminUserRecoveryInfo.plist", _plist_bytes(admin_plist, fmt))
    if crypto_plist is not None:
        fake.add_file(dev, 2, f"/{vgid}/var/db/CryptoUserInfo.plist", _plist_bytes(crypto_plist, fmt))
    if all_plist is not None:
        fake.add_file(dev, 2, f"/{vgid}/var/db/AllUsersInfo.plist", _plist_bytes(all_plist, fmt))


class OwnerDiscoveryTests(unittest.TestCase):
    def test_sibling_stub_is_excluded_before_preboot_or_data_scan(self):
        for marker in (
            "/IAPhysicalMedia-disabled.plist",
            "/.IAPhysicalMedia-disabled",
            "/.IAPhysicalMedia",
            "/Finish Installation.app/Contents/Info.plist",
            "/Aurora Installer.app/Contents/Info.plist",
            "/Omarchy Installer.app/Contents/Info.plist",
        ):
            with self.subTest(marker=marker):
                fake = FakeApfuse()
                admin = {"alice": {"GeneratedUID": UID_ALICE}}
                _add_stub_container(fake, "target", VGID_J413, admin_plist=admin)
                _add_stub_container(
                    fake, "sibling", VGID_J473, admin_plist=None, marker=marker, encrypted_data=False,
                )
                _add_macos_container(
                    fake, "system", VGID_J413_MACOS, encrypted_data=True,
                    admin_plist=admin, crypto_plist={UID_ALICE: {"ShortName": "alice"}},
                )
                # A sealed System must still be considered even with a matching path.
                fake.add_file("system", 0, marker, b"<plist/>")
                result = AO.discover_volume_group_owners(
                    "target", VGID_J413, other_apfs_devices=["sibling", "system"], run=fake.run,
                )
                self.assertEqual(result.macos_devices, ("system",))
                self.assertTrue(result.encrypted_data_volume)
                calls = [c for c in fake.calls if c[-1] == "sibling" and c[1] != "info"]
                self.assertTrue(calls)
                for call in calls:
                    self.assertIn("--volume=1", call)

    def test_j413_filevault_on_layout(self):
        """Real J413 layout (FileVault ON): encrypted Data, stub AdminUserRecoveryInfo only."""
        fake = FakeApfuse()
        _add_isc(fake, "/dev/nvme0n1p1", VGID_J413, active=True)
        _add_macos_container(
            fake,
            "/dev/nvme0n1p2",
            VGID_J413_MACOS,
            encrypted_data=True,
            admin_plist={
                "user": {
                    "GeneratedUID": UID_J413,
                    "RealName": "Lab User",
                    "AuthenticationAuthority": [";ShadowHash;SECRET_MUST_NEVER_BE_EXPORTED"],
                }
            },
            crypto_plist={
                UID_J413: {
                    "ShortName": "user",
                    "FullName": "Lab User",
                    "UserType": "OpenDirectory",
                    "PictureData": b"SECRET_PICTURE_BYTES",
                }
            },
            all_plist={
                "_mbsetupuser": {"GeneratedUID": UID_MBSETUP, "RealName": "Setup User"},
                "user": {"GeneratedUID": UID_J413, "RealName": "Lab User"},
            },
        )
        _add_stub_container(
            fake,
            "/dev/nvme0n1p3",
            VGID_J413,
            admin_plist={
                "user": {
                    "GeneratedUID": UID_J413,
                    "RealName": "Lab User",
                    "AuthenticationAuthority": [";ShadowHash;NEVER_TOUCH"],
                }
            },
        )
        res = AO.discover_volume_group_owners(
            "/dev/nvme0n1p3",
            VGID_J413,
            isc_device="/dev/nvme0n1p1",
            other_apfs_devices=["/dev/nvme0n1p2", "/dev/nvme0n1p3"],
            run=fake.run,
            require_local_policy=True,
        )
        self.assertTrue(res.local_policy_present)
        self.assertTrue(res.encrypted_data_volume)
        self.assertEqual([o.username for o in res.owners], ["user"])
        self.assertEqual(res.owners[0].uuid, UID_J413)
        self.assertIn("macos-preboot:CryptoUserInfo", res.owners[0].sources)
        # Ensure secrets are never serialized or read from xART/Data.
        serialized = json.dumps(res.to_dict())
        self.assertNotIn("SECRET", serialized)
        self.assertNotIn("ShadowHash", serialized)
        self.assertNotIn("_mbsetupuser", serialized)
        for cmd in fake.calls:
            self.assertNotIn("--volume=1", cmd if cmd[-1] == "/dev/nvme0n1p1" else [])
            self.assertNotIn("--volume=4", cmd)  # Never touched encrypted Data slot

    def test_j473_filevault_off_and_binary_plists(self):
        """Real J473 layout (FileVault OFF, Apple Silicon hardware-encrypted Data, binary plists)."""
        fake = FakeApfuse()
        _add_isc(fake, "/dev/nvme0n1p1", VGID_J473, active=True)
        _add_macos_container(
            fake,
            "/dev/nvme0n1p2",
            VGID_J473_MACOS,
            encrypted_data=True,
            admin_plist={"user": {"GeneratedUID": UID_J473, "RealName": "Mini Owner"}},
            crypto_plist={UID_J473: {"ShortName": "user", "FullName": "Mini Owner"}},
            fmt=plistlib.FMT_BINARY,
        )
        _add_stub_container(
            fake,
            "/dev/nvme0n1p4",
            VGID_J473,
            admin_plist={"user": {"GeneratedUID": UID_J473}},
            fmt=plistlib.FMT_BINARY,
        )
        res = AO.discover_volume_group_owners(
            "/dev/nvme0n1p4",
            VGID_J473,
            isc_device="/dev/nvme0n1p1",
            other_apfs_devices=["/dev/nvme0n1p2", "/dev/nvme0n1p4"],
            run=fake.run,
        )
        owner = AO.choose_owner(res)
        self.assertEqual(owner.username, "user")
        self.assertEqual(owner.uuid, UID_J473)
        self.assertEqual(owner.real_name, "Mini Owner")

    def test_unencrypted_data_dslocal_cross_verification(self):
        """Unencrypted Data volume: reads ONLY name/generateduid/realname from dslocal."""
        fake = FakeApfuse()
        _add_isc(fake, "/dev/nvme0n1p1", VGID_J473, active=True)
        _add_macos_container(
            fake,
            "/dev/nvme0n1p2",
            VGID_J473_MACOS,
            encrypted_data=False,
            admin_plist={"alice": {"GeneratedUID": UID_ALICE}},
            crypto_plist={UID_ALICE: {"UserType": "OpenDirectory"}},  # No ShortName in CryptoUserInfo
            dslocal={
                "alice.plist": {
                    "name": ["alice"],
                    "generateduid": [UID_ALICE],
                    "realname": ["Alice Admin"],
                    "ShadowHashData": [b"TOP_SECRET_HASH"],
                    "KerberosKeys": [b"TOP_SECRET_KRB"],
                },
                "_mbsetupuser.plist": {
                    "name": ["_mbsetupuser"],
                    "generateduid": [UID_MBSETUP],
                },
            },
        )
        _add_stub_container(
            fake,
            "/dev/nvme0n1p4",
            VGID_J473,
            admin_plist={"alice": {"GeneratedUID": UID_ALICE}},
        )
        res = AO.discover_volume_group_owners(
            "/dev/nvme0n1p4",
            VGID_J473,
            isc_device="/dev/nvme0n1p1",
            other_apfs_devices=["/dev/nvme0n1p2", "/dev/nvme0n1p4"],
            run=fake.run,
        )
        self.assertFalse(res.encrypted_data_volume)
        self.assertEqual([o.username for o in res.owners], ["alice"])
        self.assertIn("macos-data:dslocal", res.owners[0].sources)
        self.assertNotIn("TOP_SECRET", json.dumps(res.to_dict()))

    def test_multiple_owners_requires_explicit_choice_or_interactive_prompt(self):
        fake = FakeApfuse()
        _add_isc(fake, "/dev/nvme0n1p1", VGID_J413, active=True)
        _add_macos_container(
            fake,
            "/dev/nvme0n1p2",
            VGID_J413_MACOS,
            encrypted_data=True,
            admin_plist={
                "alice": {"GeneratedUID": UID_ALICE, "RealName": "Alice"},
                "bob": {"GeneratedUID": UID_BOB, "RealName": "Bob"},
            },
            crypto_plist={
                UID_ALICE: {"ShortName": "alice", "FullName": "Alice"},
                UID_BOB: {"ShortName": "bob", "FullName": "Bob"},
            },
        )
        _add_stub_container(
            fake,
            "/dev/nvme0n1p3",
            VGID_J413,
            admin_plist={
                "alice": {"GeneratedUID": UID_ALICE},
                "bob": {"GeneratedUID": UID_BOB},
            },
            crypto_plist={
                UID_ALICE: {"ShortName": "alice"},
                UID_BOB: {"ShortName": "bob"},
            },
        )
        res = AO.discover_volume_group_owners(
            "/dev/nvme0n1p3",
            VGID_J413,
            isc_device="/dev/nvme0n1p1",
            other_apfs_devices=["/dev/nvme0n1p2", "/dev/nvme0n1p3"],
            run=fake.run,
        )
        self.assertEqual([o.username for o in res.owners], ["alice", "bob"])

        # Non-interactive without --owner refuses and lists both.
        with self.assertRaises(AO.OwnerError) as ctx:
            AO.choose_owner(res, interactive=False)
        self.assertIn("alice", str(ctx.exception))
        self.assertIn("bob", str(ctx.exception))

        # Explicit valid owner succeeds.
        self.assertEqual(AO.choose_owner(res, requested_username="bob").uuid, UID_BOB)

        # Non-owner refused.
        with self.assertRaises(AO.OwnerError):
            AO.choose_owner(res, requested_username="eve")

        # Interactive selection by number succeeds.
        lines: list[str] = []
        picked = AO.choose_owner(res, interactive=True, input_fn=lambda _p: "2", out_fn=lines.append)
        self.assertEqual(picked.username, "bob")

    def test_rejects_stale_or_forged_stub_owner_not_in_macos_crypto(self):
        fake = FakeApfuse()
        _add_isc(fake, "/dev/nvme0n1p1", VGID_J413, active=True)
        _add_macos_container(
            fake,
            "/dev/nvme0n1p2",
            VGID_J413_MACOS,
            encrypted_data=True,
            admin_plist={"alice": {"GeneratedUID": UID_ALICE}},
            crypto_plist={UID_ALICE: {"ShortName": "alice"}},
        )
        _add_stub_container(
            fake,
            "/dev/nvme0n1p3",
            VGID_J413,
            admin_plist={"forged": {"GeneratedUID": UID_STALE}},
        )
        with self.assertRaises(AO.OwnerError):
            AO.discover_volume_group_owners(
                "/dev/nvme0n1p3",
                VGID_J413,
                isc_device="/dev/nvme0n1p1",
                other_apfs_devices=["/dev/nvme0n1p2", "/dev/nvme0n1p3"],
                run=fake.run,
            )

    def test_rejects_unsynced_stub_missing_admin_plist(self):
        fake = FakeApfuse()
        _add_isc(fake, "/dev/nvme0n1p1", VGID_J413, active=True)
        _add_stub_container(fake, "/dev/nvme0n1p3", VGID_J413, admin_plist=None)
        with self.assertRaises(AO.OwnerError) as ctx:
            AO.discover_volume_group_owners("/dev/nvme0n1p3", VGID_J413, isc_device="/dev/nvme0n1p1", run=fake.run)
        self.assertIn("owner-sync", str(ctx.exception))

    def test_rejects_conflicting_short_names_and_shell_injection_names(self):
        fake = FakeApfuse()
        _add_macos_container(
            fake,
            "/dev/nvme0n1p2",
            VGID_J413_MACOS,
            encrypted_data=True,
            admin_plist={"alice": {"GeneratedUID": UID_ALICE}},
            crypto_plist={UID_ALICE: {"ShortName": "alice"}},
        )
        _add_stub_container(
            fake,
            "/dev/nvme0n1p3",
            VGID_J413,
            admin_plist={"bob": {"GeneratedUID": UID_ALICE}},
        )
        with self.assertRaises(AO.OwnerError) as ctx:
            AO.discover_volume_group_owners(
                "/dev/nvme0n1p3", VGID_J413, other_apfs_devices=["/dev/nvme0n1p2"], run=fake.run,
            )
        self.assertIn("conflicting short names", str(ctx.exception))

        for bad in ("user;id", "-flag", "_mbsetupuser", "root", "a b", "a\nb", "../etc", ""):
            with self.assertRaises(AO.OwnerError, msg=f"should reject {bad!r}"):
                AO.validate_username(bad)

    def test_esp_job_staging_allows_only_username_and_refuses_secrets(self):
        with tempfile.TemporaryDirectory() as tmp:
            owner = AO.OwnerAccount(username="alice", uuid=UID_ALICE)
            job_path = AO.write_stage1_job(
                tmp,
                volume_group=VGID_J413,
                volume_name="Aurora Fedora Remix",
                owner=owner,
                stage1_object="stage1.macho",
                stage1_sha256="a" * 64,
                bputil_flags="-nc",
                compress=True,
            )
            loaded = AO.read_stage1_job(job_path)
            self.assertEqual(loaded["owner_username"], "alice")
            self.assertEqual(loaded["volume_group_uuid"], VGID_J413)
            self.assertEqual(set(loaded.keys()) - AO.ALLOWED_JOB_KEYS, set())

            # Tampering with any secret key must be refused on read & validation.
            tampered = dict(loaded)
            tampered["password"] = "hunter2"
            with self.assertRaises(AO.OwnerError):
                AO.validate_stage1_job(tampered)
            job_path.write_text(json.dumps(tampered))
            with self.assertRaises(AO.OwnerError):
                AO.read_stage1_job(job_path)


class JobPersistenceTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        self.path = self.directory / "stage1-job.json"
        self.path.write_bytes(b"prior job")

    def publish(self):
        with AO.stage1_job_writer_lock(self.directory) as dfd:
            return AO._publish_stage1_job(self.directory, b"new job", dfd)

    @unittest.skipUnless(sys.platform == "linux", "Linux syncfs")
    def test_filesystem_flush_precedes_directory_flush(self):
        events = []
        real_fsync = os.fsync

        def sync(fd):
            real_fsync(fd)
            events.append("directory" if stat.S_ISDIR(os.fstat(fd).st_mode) else "file")

        def syncfs(fd):
            self.assertTrue(os.path.samestat(os.fstat(fd), self.directory.stat()))
            self.assertEqual(self.path.read_bytes(), b"new job")
            events.append("volume")
            return 0

        with patch("ctypes.CDLL") as libc, patch.object(os, "fsync", side_effect=sync):
            libc.return_value.syncfs.side_effect = syncfs
            self.assertEqual(self.publish(), self.path)
        self.assertEqual(events, ["file"] + ["volume", "directory"] * 2)

    @unittest.skipUnless(sys.platform == "linux", "Linux syncfs")
    def test_old_job_keeps_its_clusters_until_the_new_entry_is_flushed(self):
        # FAT frees them at the last close, in a write that can land first.
        old = self.path.stat()
        real_fsync = os.fsync
        held = []

        def holds_old():
            for fd in os.listdir("/proc/self/fd"):
                try:
                    if os.path.samestat(os.fstat(int(fd)), old):
                        return True
                except OSError:
                    pass  # The descriptor of the listing itself.
            return False

        def sync(fd):
            real_fsync(fd)
            if stat.S_ISDIR(os.fstat(fd).st_mode):
                held.append(holds_old())

        with patch.object(os, "fsync", side_effect=sync):
            self.publish()
        self.assertEqual(held, [True, False])
        self.assertFalse(holds_old())

    def test_file_sync_failure_keeps_original(self):
        with patch.object(os, "fsync", side_effect=OSError("storage full")):
            with self.assertRaisesRegex(AO.OwnerError, "Cannot save"):
                self.publish()
        self.assertEqual(self.path.read_bytes(), b"prior job")
        self.assertEqual(list(self.directory.iterdir()), [self.path])

    def test_cleanup_failure_preserves_write_error(self):
        with (
            patch.object(os, "fsync", side_effect=OSError("storage full")),
            patch.object(os, "unlink", side_effect=OSError("cleanup failed")),
        ):
            with self.assertRaisesRegex(AO.OwnerError, "Cannot save.*storage full"):
                self.publish()
        self.assertEqual(self.path.read_bytes(), b"prior job")

    def test_directory_sync_failure_stops_after_rename(self):
        def sync(fd):
            if stat.S_ISDIR(os.fstat(fd).st_mode):
                self.assertEqual(self.path.read_bytes(), b"new job")
                raise OSError("directory flush failed")
            self.assertEqual(self.path.read_bytes(), b"prior job")

        with patch.object(os, "fsync", side_effect=sync) as flush:
            with self.assertRaisesRegex(AO.OwnerError, "Stay in Linux"):
                self.publish()
            self.assertEqual(flush.call_count, 2)
        self.assertEqual(self.path.read_bytes(), b"new job")

    @unittest.skipUnless(sys.platform == "linux", "Linux syncfs")
    def test_syncfs_required_before_publication(self):
        with patch("ctypes.CDLL", side_effect=OSError("unavailable")):
            with self.assertRaisesRegex(AO.OwnerError, "No job was written"):
                self.publish()
        self.assertEqual(self.path.read_bytes(), b"prior job")

    @unittest.skipUnless(sys.platform == "linux", "Linux syncfs")
    def test_volume_flush_failure_stops_handoff(self):
        with patch("ctypes.CDLL") as libc:
            libc.return_value.syncfs.return_value = -1
            with self.assertRaisesRegex(AO.OwnerError, "Stay in Linux"):
                self.publish()
            libc.return_value.syncfs.assert_called_once()
        self.assertEqual(self.path.read_bytes(), b"new job")

    @unittest.skipUnless(sys.platform == "linux", "Linux syncfs")
    def test_compare_all_bytes_after_volume_flush(self):
        self.path.unlink()  # A first job is flushed once.

        def changed(fd):
            self.assertTrue(os.path.samestat(os.fstat(fd), self.directory.stat()))
            self.assertEqual(self.path.read_bytes(), b"new job")
            self.path.write_bytes(b"new job ")
            return 0

        with patch("ctypes.CDLL") as libc:
            libc.return_value.syncfs.side_effect = changed
            with self.assertRaisesRegex(AO.OwnerError, "saved job differs"):
                self.publish()
        self.assertEqual(self.path.read_bytes(), b"new job ")


class RecoveryEnrolSecurityTests(unittest.TestCase):
    """End-to-end tests of aurora-stage1-enrol.sh + aurora-auth-pty.sh over real Linux PTYs."""

    def _make_harness(self, tmp: Path, *, expected_pass: str, expected_user: str = "alice", bputil_mode: str = "ok"):
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        vol_dir = tmp / "Volumes" / "Aurora Fedora Remix"
        vol_dir.mkdir(parents=True)
        stage1 = tmp / "stage1.macho"
        stage1.write_bytes(b"STAGE1_TEST_PAYLOAD")
        import hashlib
        stage1_sha = hashlib.sha256(stage1.read_bytes()).hexdigest()

        # Portable Python PTY runner mimicking BSD script -q -t 0 <ts> <cmd...>
        pty_runner = bin_dir / "pty-runner.py"
        pty_runner.write_text(
            "#!/usr/bin/env python3\n"
            "import os, pty, select, subprocess, sys, termios\n"
            "ts_path, pid_path = sys.argv[1], sys.argv[2]\n"
            "cmd = sys.argv[3:]\n"
            "master, slave = pty.openpty()\n"
            "proc = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=slave, close_fds=True, start_new_session=True)\n"
            "os.close(slave)\n"
            "with open(pid_path, 'w') as f: f.write(f'{proc.pid}\\n')\n"
            "stdin_open = True\n"
            "with open(ts_path, 'wb', buffering=0) as ts:\n"
            "  while True:\n"
            "    rfds = [master] + ([0] if stdin_open else [])\n"
            "    r, _, _ = select.select(rfds, [], [], 0.1)\n"
            "    if master in r:\n"
            "      try:\n"
            "        data = os.read(master, 4096)\n"
            "      except OSError:\n"
            "        data = b''\n"
            "      if not data: break\n"
            "      ts.write(data)\n"
            "    if stdin_open and 0 in r:\n"
            "      inp = os.read(0, 4096)\n"
            "      if not inp:\n"
            "        stdin_open = False\n"
            "      else:\n"
            "        os.write(master, inp)\n"
            "    if proc.poll() is not None:\n"
            "      # drain remaining\n"
            "      while True:\n"
            "        r2, _, _ = select.select([master], [], [], 0.05)\n"
            "        if not r2: break\n"
            "        try:\n"
            "          d = os.read(master, 4096)\n"
            "          if not d: break\n"
            "          ts.write(d)\n"
            "        except OSError:\n"
            "          break\n"
            "      break\n"
            "os.close(master)\n"
            "sys.exit(proc.wait())\n"
        )
        pty_runner.chmod(0o755)

        audit_dir = tmp / "audit"
        audit_dir.mkdir()

        # Fake diskutil
        diskutil = bin_dir / "diskutil"
        diskutil.write_text(
            "#!/bin/sh\n"
            f"echo '   APFS Volume Group:         {VGID_J413}'\n"
        )
        diskutil.chmod(0o755)

        # Fake bputil: records argv + env, turns off PTY echo, prompts Password:, checks password.
        bputil = bin_dir / "bputil"
        bputil.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, sys, termios\n"
            f"audit = {str(audit_dir)!r}\n"
            f"exp_user = {expected_user!r}\n"
            f"exp_pass = {expected_pass!r}\n"
            f"mode = {bputil_mode!r}\n"
            "if sys.argv[1:3] == ['-d', '-v']:\n"
            f"  assert sys.argv[3:] == [{VGID_J413!r}]\n"
            "  print('OS Type: one true recoveryOS')\n"
            "  print(os.environ.get('TEST_PAIRING', 'OS Pairing Status: Paired'))\n"
            "  sys.exit(0)\n"
            "cnt_file = os.path.join(audit, 'bputil.count')\n"
            "n = int(open(cnt_file).read()) + 1 if os.path.exists(cnt_file) else 1\n"
            "open(cnt_file, 'w').write(str(n))\n"
            "with open(os.path.join(audit, f'bputil-{n}.json'), 'w') as f:\n"
            "  json.dump({'argv': sys.argv, 'env': dict(os.environ)}, f)\n"
            "user = sys.argv[sys.argv.index('-u') + 1] if '-u' in sys.argv else ''\n"
            "sys.stdout.write('Enter password for ' + user + ': ')\n"
            "sys.stdout.flush()\n"
            "fd = sys.stdin.fileno()\n"
            "old = termios.tcgetattr(fd)\n"
            "noecho = list(old); noecho[3] &= ~termios.ECHO\n"
            "termios.tcsetattr(fd, termios.TCSANOW, noecho)\n"
            "try:\n"
            "  pw = sys.stdin.readline().rstrip('\\r\\n')\n"
            "finally:\n"
            "  termios.tcsetattr(fd, termios.TCSANOW, old)\n"
            "sys.stdout.write('\\n')\n"
            "if mode == 'unknown_user':\n"
            "  sys.stdout.write('Error: Unknown user\\n'); sys.exit(1)\n"
            "if user != exp_user:\n"
            "  sys.stdout.write('Error: Unknown user\\n'); sys.exit(1)\n"
            "if pw != exp_pass:\n"
            "  sys.stdout.write('Authentication failed: Incorrect password\\n'); sys.exit(1)\n"
            "sys.stdout.write('bputil ok\\n')\n"
        )
        bputil.chmod(0o755)

        # Fake kmutil: asks [y/n], Username:, Password: (echo off)
        kmutil = bin_dir / "kmutil"
        kmutil.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, sys, termios\n"
            f"audit = {str(audit_dir)!r}\n"
            f"exp_user = {expected_user!r}\n"
            f"exp_pass = {expected_pass!r}\n"
            "cnt_file = os.path.join(audit, 'kmutil.count')\n"
            "n = int(open(cnt_file).read()) + 1 if os.path.exists(cnt_file) else 1\n"
            "open(cnt_file, 'w').write(str(n))\n"
            "with open(os.path.join(audit, f'kmutil-{n}.json'), 'w') as f:\n"
            "  json.dump({'argv': sys.argv, 'env': dict(os.environ)}, f)\n"
            "sys.stdout.write('Are you sure? (enter y or n): '); sys.stdout.flush()\n"
            "ans = sys.stdin.readline().strip().lower()\n"
            "if ans != 'y': sys.exit(2)\n"
            "sys.stdout.write('Username: '); sys.stdout.flush()\n"
            "u = sys.stdin.readline().strip()\n"
            "sys.stdout.write('Password: '); sys.stdout.flush()\n"
            "fd = sys.stdin.fileno()\n"
            "old = termios.tcgetattr(fd)\n"
            "noecho = list(old); noecho[3] &= ~termios.ECHO\n"
            "termios.tcsetattr(fd, termios.TCSANOW, noecho)\n"
            "try:\n"
            "  pw = sys.stdin.readline().rstrip('\\r\\n')\n"
            "finally:\n"
            "  termios.tcsetattr(fd, termios.TCSANOW, old)\n"
            "sys.stdout.write('\\n')\n"
            "if u != exp_user or pw != exp_pass:\n"
            "  sys.stdout.write('Error: Incorrect password\\n'); sys.exit(1)\n"
            "sys.stdout.write('kmutil configure-boot ok\\n')\n"
        )
        kmutil.chmod(0o755)

        # Fake bless
        bless = bin_dir / "bless"
        bless.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, sys\n"
            f"audit = {str(audit_dir)!r}\n"
            f"exp_pass = {expected_pass!r}\n"
            "with open(os.path.join(audit, 'bless.json'), 'w') as f:\n"
            "  json.dump({'argv': sys.argv, 'env': dict(os.environ)}, f)\n"
            "pw = sys.stdin.readline().rstrip('\\r\\n')\n"
            "sys.exit(0 if pw == exp_pass else 1)\n"
        )
        bless.chmod(0o755)

        esp_dir = tmp / "esp"
        job_path = AO.write_stage1_job(
            esp_dir,
            volume_group=VGID_J413,
            volume_name="Aurora Fedora Remix",
            owner=AO.OwnerAccount(username=expected_user, uuid=UID_ALICE),
            stage1_object=stage1.name,
            stage1_sha256=stage1_sha,
            bputil_flags="-nc",
            compress=True,
        )
        log_file = tmp / "enrol.log"
        env = dict(os.environ)
        env.update({
            "AURORA_PTY_RUNNER": str(pty_runner),
            "DISKUTIL_BIN": str(diskutil),
            "BPUTIL_BIN": str(bputil),
            "KMUTIL_BIN": str(kmutil),
            "BLESS_BIN": str(bless),
            "TMPDIR": str(tmp / "worktmp"),
        })
        (tmp / "worktmp").mkdir()
        return {
            "vol": vol_dir,
            "stage1": stage1,
            "job": job_path,
            "log": log_file,
            "audit": audit_dir,
            "env": env,
        }

    def _run_with_tty(self, cmd: list[str], env: dict, responses: list[bytes | None]):
        """Run `cmd` with a real PTY passed to `--tty`, verifying ECHO is disabled at each prompt."""
        master, slave = pty.openpty()
        slave_path = os.ttyname(slave)
        full_cmd = list(cmd) + ["--tty", slave_path]
        proc = subprocess.Popen(
            full_cmd,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        tty_output = bytearray()
        echo_states_at_prompt: list[bool] = []
        resp_idx = 0

        def feeder():
            nonlocal resp_idx
            deadline = time.monotonic() + 30
            prompt_needle = b"to authorise the Aurora update: "
            seen_prompts = 0
            while time.monotonic() < deadline and proc.poll() is None:
                r, _, _ = select.select([master], [], [], 0.05)
                if r:
                    try:
                        chunk = os.read(master, 4096)
                    except OSError:
                        break
                    if not chunk:
                        break
                    tty_output.extend(chunk)
                    count = tty_output.count(prompt_needle)
                    while seen_prompts < count and resp_idx < len(responses):
                        seen_prompts += 1
                        # Wait briefly for stty -echo to apply on the slave PTY.
                        for _ in range(30):
                            attrs = termios.tcgetattr(slave)
                            if not (attrs[3] & termios.ECHO):
                                break
                            time.sleep(0.02)
                        echo_states_at_prompt.append(bool(termios.tcgetattr(slave)[3] & termios.ECHO))
                        resp = responses[resp_idx]
                        resp_idx += 1
                        if resp is None:
                            # Send EOF (Ctrl-D)
                            os.write(master, b"\x04")
                        else:
                            os.write(master, resp + b"\n")
            # Drain any trailing TTY output
            for _ in range(10):
                r, _, _ = select.select([master], [], [], 0.05)
                if not r:
                    break
                try:
                    d = os.read(master, 4096)
                    if not d:
                        break
                    tty_output.extend(d)
                except OSError:
                    break

        t = threading.Thread(target=feeder, daemon=True)
        t.start()
        stdout, stderr = proc.communicate(timeout=35)
        t.join(timeout=5)
        final_echo = bool(termios.tcgetattr(slave)[3] & termios.ECHO)
        os.close(master)
        os.close(slave)
        return proc.returncode, stdout, stderr, tty_output.decode(errors="replace"), echo_states_at_prompt, final_echo

    def _assert_zero_password_leak(self, root: Path, secret: str, tty_out: str, stdout: str, stderr: str):
        self.assertNotIn(secret, tty_out, "password echoed to TTY!")
        self.assertNotIn(secret, stdout, "password leaked to stdout!")
        self.assertNotIn(secret, stderr, "password leaked to stderr!")
        for path in root.rglob("*"):
            if not path.is_file():
                continue
            # Skip mock test scripts in bin/ (which contain expected_pass for verification).
            if "bin" in path.parts:
                continue
            data = path.read_bytes()
            self.assertNotIn(secret.encode(), data, f"password leaked into file {path}!")

    def test_stage1_format_help_matches_dry_run(self):
        help_result = subprocess.run(
            ["sh", str(ENROL_SCRIPT), "--help"], check=True, capture_output=True, text=True,
        )
        self.assertIn("--raw", help_result.stdout)
        self.assertIn("Mach-O", help_result.stdout)
        with tempfile.TemporaryDirectory() as td:
            h = self._make_harness(Path(td), expected_pass="unused")
            # The job requests compression, so it plans a compressed Mach-O.
            # A raw object comes without that job and gets raw entry arguments
            # without passing compression to kmutil.
            for raw in (False, True):
                with self.subTest(raw=raw):
                    command = [
                        "sh", str(ENROL_SCRIPT), "--dry-run",
                        "--volume", str(h["vol"]), "--object", str(h["stage1"]),
                    ]
                    if raw:
                        command += ["--owner", "alice", "--compress", "--raw"]
                    else:
                        command += ["--esp-job", str(h["job"])]
                    result = subprocess.run(
                        command, env=h["env"], check=True, capture_output=True, text=True,
                        stdin=subprocess.DEVNULL, timeout=10,
                    )
                    line = next(s for s in result.stdout.splitlines() if "configure-boot" in s)
                    mode = " --raw --entry-point 2048 --lowest-virtual-address 0" if raw else ""
                    compression = "" if raw else " --compress"
                    expected = f'configure-boot -c {h["stage1"]}{mode} -v {h["vol"]}{compression}'
                    self.assertEqual(line[line.index("configure-boot"):], expected)

    def test_compressed_job_refuses_a_raw_plan(self):
        import hashlib
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            h = self._make_harness(tmp, expected_pass="unused")
            fixtures = [("first object", h["stage1"], h["job"])]
            second = tmp / "stage1-second.macho"
            second.write_bytes(b"SECOND_STAGE1_TEST_PAYLOAD")
            second_job = tmp / "esp-second" / "stage1-job.json"
            second_job.parent.mkdir()
            second_job.write_text(json.dumps(AO.validate_stage1_job({
                "schema_version": AO.JOB_SCHEMA_VERSION,
                "volume_group_uuid": VGID_J413,
                "volume_name": "Aurora Fedora Remix",
                "owner_username": "alice",
                "owner_uuid": UID_ALICE,
                "stage1_object": second.name,
                "stage1_sha256": hashlib.sha256(second.read_bytes()).hexdigest(),
                "compress": True,
            }), indent=2, sort_keys=True) + "\n")
            fixtures.append(("second object", second, second_job))
            for name, stage1, job in fixtures:
                for flags in (["--raw"], ["--raw", "--compress"]):
                    with self.subTest(fixture=name, flags=flags):
                        before = job.read_bytes()
                        result = subprocess.run(
                            ["sh", str(ENROL_SCRIPT), "--dry-run", "--esp-job", str(job),
                             "--volume", str(h["vol"]), "--object", str(stage1), *flags],
                            env=h["env"], capture_output=True, text=True,
                            stdin=subprocess.DEVNULL, timeout=10,
                        )
                        self.assertNotEqual(result.returncode, 0, result.stdout)
                        self.assertIn("--raw conflicts", result.stdout + result.stderr)
                        self.assertNotIn("configure-boot", result.stdout + result.stderr)
                        self.assertEqual(job.read_bytes(), before)

    def test_unpaired_recovery_opens_startup_disk_without_an_enrolment_prompt(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            h = self._make_harness(tmp, expected_pass="unused")
            # Point a disposable script copy at a fake app, never the host GUI.
            app = "/System/Applications/Utilities/Startup Disk.app/Contents/MacOS/Startup Disk"
            opener = tmp / "Startup Disk"
            opener.write_text('#!/bin/sh\nprintf "%s" "$#" > "$OPEN_RESULT"\nexit "$OPEN_RC"\n')
            opener.chmod(0o755)
            runner = tmp / "runner"
            script = ENROL_SCRIPT.read_text()
            self.assertEqual(script.count(app), 1)
            runner.write_text(script.replace(app, str(opener)))
            result = tmp / "opened"
            env = dict(h["env"], OPEN_RESULT=str(result),
                       AURORA_PTY_HELPER=str(ENROL_SCRIPT.with_name("aurora-auth-pty.sh")))
            cmd = ["sh", str(runner), "--esp-job", str(h["job"]),
                   "--volume", str(h["vol"]), "--object", str(h["stage1"]),
                   "--tty", str(tmp / "no-tty")]
            for status, open_rc, expected in [
                ("OS Pairing Status: Not Paired", 0, 75),
                ("Current OS environment: ordinary recoveryOS\nOS Pairing Status: Not Paired", 0, 75),
                ("OS Pairing Status: Unpaired", 1, 1),
                ("Current OS environment: macOS\nOS Pairing Status: Paired", 0, 1),
                ("OS Pairing Status: Paired\nOS Pairing Status: Not Paired", 0, 1),
                ("Warning: Not Paired", 0, 1),
            ]:
                with self.subTest(status=status):
                    result.unlink(missing_ok=True)
                    r = subprocess.run(
                        cmd, env=dict(env, TEST_PAIRING=status, OPEN_RC=str(open_rc)),
                        stdin=subprocess.DEVNULL, text=True, capture_output=True, timeout=10,
                    )
                    self.assertEqual(r.returncode, expected, r.stdout + r.stderr)
                    if expected == 75 or open_rc:
                        self.assertEqual(result.read_text(), "0")
                        self.assertIn("Enrollment is pending", r.stdout)
                        if open_rc:
                            self.assertIn("Apple menu", r.stderr)
                    else:
                        self.assertFalse(result.exists())
                    self.assertNotIn("Password for", r.stdout + r.stderr)
                    self.assertFalse(list(h["audit"].iterdir()))

    def test_interactive_single_prompt_no_echo_and_zero_leak(self):
        secret = "S3cr3t!Pass#2026"
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            h = self._make_harness(tmp, expected_pass=secret, expected_user="alice")
            # Even if legacy ambient env vars exist, default mode ignores them.
            h["env"]["ENROL_CRED_LAB"] = "1"
            h["env"]["ENROL_CRED"] = str(tmp / "nonexistent")
            rc, out, err, tty_out, echo_states, final_echo = self._run_with_tty(
                [
                    "sh", str(ENROL_SCRIPT),
                    "--esp-job", str(h["job"]),
                    "--volume", str(h["vol"]),
                    "--object", str(h["stage1"]),
                    "--restore-boot", str(h["vol"]),
                    "--log", str(h["log"]),
                ],
                h["env"],
                [secret.encode()],
            )
            self.assertEqual(rc, 0, f"stdout={out}\nstderr={err}\ntty={tty_out}")
            # Exactly ONE prompt for bputil + kmutil + bless combined!
            self.assertEqual(tty_out.count("Password for alice to authorise the Aurora update: "), 1)
            self.assertEqual(echo_states, [False], "ECHO must be disabled while reading password")
            self.assertTrue(final_echo, "ECHO must be restored after password read")
            self.assertEqual((h["audit"] / "bputil.count").read_text(), "1")
            self.assertEqual((h["audit"] / "kmutil.count").read_text(), "1")
            km_rec = json.loads((h["audit"] / "kmutil-1.json").read_text())
            self.assertIn("--compress", km_rec["argv"], "compress: true from ESP job must pass --compress to kmutil")
            self.assertTrue((h["audit"] / "bless.json").exists())
            self._assert_zero_password_leak(tmp, secret, tty_out, out, err)

    def test_retries_on_wrong_password_and_succeeds(self):
        secret = "RightPass-99"
        wrong = "WrongPass-00"
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            h = self._make_harness(tmp, expected_pass=secret, expected_user="alice")
            rc, out, err, tty_out, echo_states, final_echo = self._run_with_tty(
                [
                    "sh", str(ENROL_SCRIPT),
                    "--esp-job", str(h["job"]),
                    "--volume", str(h["vol"]),
                    "--object", str(h["stage1"]),
                    "--log", str(h["log"]),
                ],
                h["env"],
                [wrong.encode(), secret.encode()],
            )
            self.assertEqual(rc, 0, f"stdout={out}\nstderr={err}\ntty={tty_out}")
            self.assertEqual(tty_out.count("Password for alice to authorise the Aurora update: "), 2)
            self.assertIn("Incorrect password for alice", tty_out)
            self.assertEqual(echo_states, [False, False])
            self.assertTrue(final_echo)
            self.assertEqual((h["audit"] / "bputil.count").read_text(), "2")
            self.assertEqual((h["audit"] / "kmutil.count").read_text(), "1")
            self._assert_zero_password_leak(tmp, secret, tty_out, out, err)
            self._assert_zero_password_leak(tmp, wrong, tty_out, out, err)

    def test_aborts_cleanly_after_max_wrong_attempts_and_on_eof(self):
        secret = "RealSecret-77"
        wrong_attempts = ("WrongPass-11", "WrongPass-22")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            h = self._make_harness(tmp, expected_pass=secret, expected_user="alice")
            rc, out, err, tty_out, echo_states, final_echo = self._run_with_tty(
                [
                    "sh", str(ENROL_SCRIPT),
                    "--esp-job", str(h["job"]),
                    "--volume", str(h["vol"]),
                    "--object", str(h["stage1"]),
                    "--max-attempts", "2",
                    "--log", str(h["log"]),
                ],
                h["env"],
                [attempt.encode() for attempt in wrong_attempts],
            )
            self.assertNotEqual(rc, 0)
            self.assertEqual(tty_out.count("Password for alice to authorise the Aurora update: "), 2)
            self.assertFalse((h["audit"] / "kmutil.count").exists())
            self.assertTrue(final_echo)
            for attempt in wrong_attempts:
                self._assert_zero_password_leak(tmp, attempt, tty_out, out, err)

        # EOF abort
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            h = self._make_harness(tmp, expected_pass=secret, expected_user="alice")
            rc, out, err, tty_out, echo_states, final_echo = self._run_with_tty(
                [
                    "sh", str(ENROL_SCRIPT),
                    "--esp-job", str(h["job"]),
                    "--volume", str(h["vol"]),
                    "--object", str(h["stage1"]),
                ],
                h["env"],
                [None],
            )
            self.assertNotEqual(rc, 0)
            self.assertFalse((h["audit"] / "bputil.count").exists())
            self.assertTrue(final_echo)

    def test_does_not_retry_non_auth_unknown_user_error(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            h = self._make_harness(tmp, expected_pass="ok", expected_user="alice", bputil_mode="unknown_user")
            rc, out, err, tty_out, _, final_echo = self._run_with_tty(
                [
                    "sh", str(ENROL_SCRIPT),
                    "--esp-job", str(h["job"]),
                    "--volume", str(h["vol"]),
                    "--object", str(h["stage1"]),
                ],
                h["env"],
                [b"ok"],
            )
            self.assertNotEqual(rc, 0)
            self.assertEqual((h["audit"] / "bputil.count").read_text(), "1")
            self.assertTrue(final_echo)

    def test_lab_autofill_gated_behind_explicit_flag_and_mode_600(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            h = self._make_harness(tmp, expected_pass="1111", expected_user="user")
            cred = tmp / "lab-cred"
            cred.write_text("user\n1111\n")
            cred.chmod(0o600)

            # Without --lab-autofill, --cred MUST be refused.
            r1 = subprocess.run(
                [
                    "sh", str(ENROL_SCRIPT),
                    "--esp-job", str(h["job"]),
                    "--volume", str(h["vol"]),
                    "--object", str(h["stage1"]),
                    "--cred", str(cred),
                ],
                env=h["env"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r1.returncode, 0)
            self.assertIn("--lab-autofill", r1.stderr)

            # With --lab-autofill and mode 644, MUST be refused.
            cred.chmod(0o644)
            r2 = subprocess.run(
                [
                    "sh", str(ENROL_SCRIPT),
                    "--esp-job", str(h["job"]),
                    "--volume", str(h["vol"]),
                    "--object", str(h["stage1"]),
                    "--lab-autofill", "--cred", str(cred),
                ],
                env=h["env"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r2.returncode, 0)

            # With --lab-autofill and mode 600, succeeds non-interactively.
            cred.chmod(0o600)
            r3 = subprocess.run(
                [
                    "sh", str(ENROL_SCRIPT),
                    "--esp-job", str(h["job"]),
                    "--volume", str(h["vol"]),
                    "--object", str(h["stage1"]),
                    "--lab-autofill", "--cred", str(cred),
                    "--log", str(h["log"]),
                ],
                env=h["env"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r3.returncode, 0, f"stdout={r3.stdout}\nstderr={r3.stderr}")
            self.assertEqual((h["audit"] / "bputil.count").read_text(), "1")
            self.assertEqual((h["audit"] / "kmutil.count").read_text(), "1")
            self.assertNotIn("1111", h["log"].read_text())

    def test_refuses_secret_bearing_esp_job_and_bad_flags(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            h = self._make_harness(tmp, expected_pass="1111", expected_user="alice")
            # Minified single-line JSON with password key must be refused!
            bad_job = tmp / "bad-job.json"
            bad_job.write_text(json.dumps({
                "schema_version": 1,
                "volume_group_uuid": VGID_J413,
                "owner_username": "alice",
                "password": "leaked",
            }))
            r = subprocess.run(
                [
                    "sh", str(ENROL_SCRIPT),
                    "--esp-job", str(bad_job),
                    "--volume", str(h["vol"]),
                    "--object", str(h["stage1"]),
                ],
                env=h["env"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("disallowed secret", r.stderr)

            # Bad bputil flags refused
            r2 = subprocess.run(
                [
                    "sh", str(ENROL_SCRIPT),
                    "--owner", "alice",
                    "--bputil", "-nc;id",
                    "--volume", str(h["vol"]),
                    "--object", str(h["stage1"]),
                ],
                env=h["env"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r2.returncode, 0)
            self.assertIn("invalid --bputil", r2.stderr)

            # NIL UUID refused even when diskutil outputs it
            r_nil = subprocess.run(
                [
                    "sh", str(ENROL_SCRIPT),
                    "--owner", "alice",
                    "--group", "00000000-0000-0000-0000-000000000000",
                    "--volume", str(h["vol"]),
                    "--object", str(h["stage1"]),
                    "--dry-run",
                ],
                env=h["env"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r_nil.returncode, 0)
            self.assertIn("invalid volume group UUID", r_nil.stderr)

            # On GNU sed (Linux), wrap with `--posix` to match macOS BSD sed;
            # on Darwin/BSD sed, use the native BSD sed directly.
            sed_bin = shutil.which("sed") or "/usr/bin/sed"
            posix_env = dict(h["env"])
            supports_posix = (
                subprocess.run(
                    [sed_bin, "--posix", ""],
                    input="",
                    text=True,
                    capture_output=True,
                ).returncode
                == 0
            )
            if supports_posix:
                posix_bin = tmp / "posix-bin"
                posix_bin.mkdir()
                sed_wrap = posix_bin / "sed"
                sed_wrap.write_text(f"#!/bin/sh\nexec {sed_bin} --posix \"$@\"\n")
                sed_wrap.chmod(0o755)
                posix_env["PATH"] = f"{posix_bin}:{posix_env['PATH']}"

            r_dry = subprocess.run(
                [
                    "sh", str(ENROL_SCRIPT),
                    "--esp-job", str(h["job"]),
                    "--volume", str(h["vol"]),
                    "--object", str(h["stage1"]),
                    "--dry-run",
                ],
                env=posix_env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(r_dry.returncode, 0, r_dry.stderr)
            self.assertIn("--compress", r_dry.stdout)

            for bad_key in ("password", "auth_blob"):
                pretty_bad = tmp / f"bad-{bad_key}.json"
                pretty_bad.write_text(json.dumps({
                    "schema_version": 1,
                    "volume_group_uuid": VGID_J413,
                    "owner_username": "alice",
                    bad_key: "secret-value",
                }, indent=2) + "\n")
                r_bad = subprocess.run(
                    [
                        "sh", str(ENROL_SCRIPT),
                        "--esp-job", str(pretty_bad),
                        "--volume", str(h["vol"]),
                        "--object", str(h["stage1"]),
                        "--dry-run",
                    ],
                    env=posix_env,
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(r_bad.returncode, 0, f"should reject {bad_key} under sed --posix")
                self.assertIn("disallowed secret", r_bad.stderr)

    def test_metacharacter_password_passes_literally_with_zero_expansion_or_leak(self):
        # Exercises leading/trailing spaces, backslash, shell metachars, glob chars, printf specs.
        secret = r"  -n %s *?[a] \$HOME;id  "
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            h = self._make_harness(tmp, expected_pass=secret, expected_user="alice")
            rc, out, err, tty_out, echo_states, final_echo = self._run_with_tty(
                [
                    "sh", str(ENROL_SCRIPT),
                    "--esp-job", str(h["job"]),
                    "--volume", str(h["vol"]),
                    "--object", str(h["stage1"]),
                    "--log", str(h["log"]),
                ],
                h["env"],
                [secret.encode()],
            )
            self.assertEqual(rc, 0, f"stdout={out}\nstderr={err}\ntty={tty_out}")
            self.assertEqual(echo_states, [False])
            self.assertTrue(final_echo)
            self._assert_zero_password_leak(tmp, secret, tty_out, out, err)

    def test_aurora_upgrade_owners_and_stage_owner_job_integration(self):
        loader = importlib.machinery.SourceFileLoader("aurora_upgrade_mod", str(UPGRADE_SCRIPT))
        spec = importlib.util.spec_from_loader("aurora_upgrade_mod", loader)
        ug = importlib.util.module_from_spec(spec)
        loader.exec_module(ug)

        fake = FakeApfuse()
        _add_isc(fake, "/dev/nvme0n1p1", VGID_J413, active=True)
        _add_macos_container(
            fake,
            "/dev/nvme0n1p2",
            VGID_J413_MACOS,
            encrypted_data=True,
            admin_plist={"alice": {"GeneratedUID": UID_ALICE, "RealName": "Alice"}},
            crypto_plist={UID_ALICE: {"ShortName": "alice", "FullName": "Alice"}},
        )
        _add_stub_container(
            fake,
            "/dev/nvme0n1p3",
            VGID_J413,
            admin_plist={"alice": {"GeneratedUID": UID_ALICE}},
        )

        with tempfile.TemporaryDirectory() as td:
            esp = Path(td) / "esp"
            u = object.__new__(ug.Upgrade)
            u.stub = "/dev/nvme0n1p3"
            u.isc = "/dev/nvme0n1p1"
            u.group = VGID_J413
            u.name = "Aurora Fedora Remix"
            u.apfuse = "apfuse"
            u.requested_owner = "alice"
            u.esp_dir = str(esp)

            orig_parts = ug.partitions
            orig_run = AO._default_run
            try:
                ug.partitions = lambda: [
                    ("/dev/nvme0n1p1", ug.ISC_TYPE),
                    ("/dev/nvme0n1p2", ug.APFS_TYPE),
                    ("/dev/nvme0n1p3", ug.APFS_TYPE),
                ]
                orig_discover = AO.discover_volume_group_owners
                AO.discover_volume_group_owners = lambda *args, **kwargs: orig_discover(
                    *args, run=fake.run, **kwargs
                )
                try:
                    dest = u.stage_owner_job(
                        stage1_object="stage1.macho",
                        stage1_sha256="b" * 64,
                        bputil_flags="-nc",
                        compress=True,
                    )
                    if sys.platform == "linux":
                        with patch("ctypes.CDLL") as libc, patch("builtins.print") as output:
                            libc.return_value.syncfs.return_value = -1
                            with self.assertRaisesRegex(ug.Stop, "Stay in Linux"):
                                u.stage_owner_job(
                                    stage1_object="stage1.macho",
                                    stage1_sha256="b" * 64,
                                    bputil_flags="-nc",
                                    compress=True,
                                )
                            output.assert_not_called()
                finally:
                    AO.discover_volume_group_owners = orig_discover
            finally:
                ug.partitions = orig_parts
                AO._default_run = orig_run

            job = AO.read_stage1_job(dest)
            self.assertEqual(job["owner_username"], "alice")
            self.assertEqual(job["volume_group_uuid"], VGID_J413)
            self.assertEqual(job["stage1_sha256"], "b" * 64)
            self.assertNotIn("password", json.dumps(job).lower())



class Stage1JobCompressionTests(unittest.TestCase):
    """A later publication must not silently drop compression from the same object's job."""

    FIXTURES = (
        ("padded object A", "stage1-a.macho", "c" * 64),
        ("padded object B", "stage1-b.macho", "d" * 64),
    )

    def setUp(self):
        loader = importlib.machinery.SourceFileLoader("aurora_upgrade_mod", str(UPGRADE_SCRIPT))
        spec = importlib.util.spec_from_loader("aurora_upgrade_mod", loader)
        self.ug = importlib.util.module_from_spec(spec)
        loader.exec_module(self.ug)
        fake = FakeApfuse()
        _add_isc(fake, "/dev/nvme0n1p1", VGID_J413, active=True)
        _add_macos_container(
            fake,
            "/dev/nvme0n1p2",
            VGID_J413_MACOS,
            encrypted_data=True,
            admin_plist={"alice": {"GeneratedUID": UID_ALICE, "RealName": "Alice"}},
            crypto_plist={UID_ALICE: {"ShortName": "alice", "FullName": "Alice"}},
        )
        _add_stub_container(
            fake,
            "/dev/nvme0n1p3",
            VGID_J413,
            admin_plist={"alice": {"GeneratedUID": UID_ALICE}},
        )
        self.fake = fake
        orig_discover = AO.discover_volume_group_owners
        patches = {
            "_default_run": fake.run,
            "discover_volume_group_owners": lambda *a, **kw: orig_discover(*a, run=fake.run, **kw),
            "discover_live_partitions": lambda *a, **kw: ("/dev/nvme0n1p1", ["/dev/nvme0n1p2", "/dev/nvme0n1p3"]),
            "find_stub_device": lambda *a, **kw: "/dev/nvme0n1p3",
        }
        for name, value in patches.items():
            original = getattr(AO, name)
            setattr(AO, name, value)
            self.addCleanup(setattr, AO, name, original)
        orig_parts = self.ug.partitions
        self.ug.partitions = lambda: [
            ("/dev/nvme0n1p1", self.ug.ISC_TYPE),
            ("/dev/nvme0n1p2", self.ug.APFS_TYPE),
            ("/dev/nvme0n1p3", self.ug.APFS_TYPE),
        ]
        self.addCleanup(setattr, self.ug, "partitions", orig_parts)

    def _stage(self, obj: str, sha: str) -> None:
        """Present the object in the stub System volume for writers that read it back."""
        self.fake.walks[("/dev/nvme0n1p3", 1)] = [
            f"/Finish Installation.app/Contents/Resources/{obj}"
            f"\tf\t0644\t0\t80\t1\t123\t0\t0\t0\t8\t{sha.lower()}"
        ]

    def _owner_cli(self, esp: Path, obj: str, sha: str, compress: bool) -> Path:
        self._stage(obj, sha)
        argv = [
            "--volume-group", VGID_J413, "stage-job", "--esp-dir", str(esp),
            "--volume-name", "Aurora Fedora Remix", "--owner", "alice",
            "--stage1-object", obj, "--stage1-sha256", sha,
        ]
        if compress:
            argv.append("--compress")
        with open(os.devnull, "w") as quiet:
            old = sys.stdout
            sys.stdout = quiet
            try:
                self.assertEqual(AO.main(argv), 0)
            finally:
                sys.stdout = old
        return esp / "stage1-job.json"

    def _upgrade(self, esp: Path, obj: str, sha: str, compress: bool) -> Path:
        self._stage(obj, sha)
        u = object.__new__(self.ug.Upgrade)
        u.stub = "/dev/nvme0n1p3"
        u.isc = "/dev/nvme0n1p1"
        u.group = VGID_J413
        u.name = "Aurora Fedora Remix"
        u.apfuse = "apfuse"
        u.requested_owner = "alice"
        u.esp_dir = str(esp)
        with open(os.devnull, "w") as quiet:
            old = sys.stdout
            sys.stdout = quiet
            try:
                return Path(u.stage_owner_job(stage1_object=obj, stage1_sha256=sha, compress=compress))
            finally:
                sys.stdout = old

    def _writers(self):
        return (
            ("aurora-owner stage-job", self._owner_cli, AO.OwnerError),
            ("aurora-upgrade stage_owner_job", self._upgrade, self.ug.Stop),
        )

    def test_uncompressed_republication_keeps_the_compressed_job(self):
        for writer, publish, refusal in self._writers():
            for fixture, obj, sha in self.FIXTURES:
                with self.subTest(writer=writer, fixture=fixture), tempfile.TemporaryDirectory() as td:
                    esp = Path(td) / "esp"
                    job = publish(esp, obj, sha, True)
                    before = job.read_bytes()
                    with self.assertRaises(refusal) as ctx:
                        publish(esp, obj, sha, False)
                    self.assertIn("--compress", str(ctx.exception))
                    self.assertEqual(job.read_bytes(), before)
                    self.assertEqual(sorted(p.name for p in esp.iterdir()), ["stage1-job.json"])
                    self.assertIs(AO.read_stage1_job(job)["compress"], True)

                    # Publishing the same object with compression again still works.
                    publish(esp, obj, sha.upper(), True)
                    self.assertIs(AO.read_stage1_job(job)["compress"], True)

    def test_temporary_empty_directory_during_prior_read_cannot_drop_compression(self):
        for writer, publish, refusal in self._writers():
            for fixture, obj, digest in self.FIXTURES:
                with self.subTest(writer=writer, fixture=fixture), tempfile.TemporaryDirectory() as td:
                    esp = Path(td) / "esp"
                    saved = Path(td) / "saved"
                    job = publish(esp, obj, digest, True)
                    before = job.read_bytes()
                    inode = job.stat().st_ino
                    read = AO.read_stage1_job

                    def during_swap(path, **kwargs):
                        esp.rename(saved)
                        esp.mkdir()
                        try:
                            return read(path, **kwargs)
                        finally:
                            esp.rmdir()
                            saved.rename(esp)

                    with patch.object(AO, "read_stage1_job", during_swap):
                        with self.assertRaisesRegex(refusal, "--compress"):
                            publish(esp, obj, digest, False)
                    self.assertEqual(job.read_bytes(), before)
                    self.assertEqual(job.stat().st_ino, inode)
                    publish(esp, obj, digest, True)

    def test_prior_read_refuses_a_symlink_or_pipe(self):
        for writer, publish, refusal in self._writers():
            with self.subTest(writer=writer), tempfile.TemporaryDirectory() as td:
                esp = Path(td) / "esp"
                esp.mkdir()
                job = esp / "stage1-job.json"
                _, obj, digest = self.FIXTURES[0]
                job.symlink_to("missing")
                with self.assertRaisesRegex(refusal, "Cannot read the existing"):
                    publish(esp, obj, digest, False)
                self.assertTrue(job.is_symlink())
                job.unlink()
                os.mkfifo(job)
                with self.assertRaisesRegex(refusal, "Cannot read the existing"):
                    publish(esp, obj, digest, False)
                self.assertTrue(job.is_fifo())

    def test_transient_read_error_keeps_previous_job(self):
        import errno
        from unittest.mock import patch
        for writer, publish, refusal in self._writers():
            for fixture, obj, digest in self.FIXTURES:
                with self.subTest(writer=writer, fixture=fixture), tempfile.TemporaryDirectory() as td:
                    esp = Path(td) / "esp"
                    job = publish(esp, obj, digest, True)
                    before = job.read_bytes()
                    inode = job.stat().st_ino
                    original = os.open
                    failed = []

                    def one_error(path, flags, *args, **kwargs):
                        if path == job.name and not failed:
                            self.assertTrue(os.path.samestat(os.fstat(kwargs["dir_fd"]), esp.stat()))
                            failed.append(path)
                            raise OSError(errno.EIO, "simulated read failure")
                        return original(path, flags, *args, **kwargs)

                    with patch.object(os, "open", one_error):
                        with self.assertRaisesRegex(refusal, "simulated read failure"):
                            publish(esp, obj, digest, False)
                    self.assertEqual(failed, [job.name])
                    self.assertEqual(job.read_bytes(), before)
                    self.assertEqual(job.stat().st_ino, inode)
                    self.assertEqual(list(esp.iterdir()), [job])
                    with self.assertRaisesRegex(refusal, "--compress"):
                        publish(esp, obj, digest, False)
                    publish(esp, obj, digest, True)
                    self.assertTrue(AO.read_stage1_job(job)["compress"])

    def test_other_objects_and_added_compression_still_publish(self):
        for writer, publish, _ in self._writers():
            with self.subTest(writer=writer), tempfile.TemporaryDirectory() as td:
                esp = Path(td) / "esp"
                (obj, sha), (other, other_sha) = ((f[1], f[2]) for f in self.FIXTURES)
                job = publish(esp, obj, sha, False)
                self.assertIs(AO.read_stage1_job(job)["compress"], False)
                # A legacy uncompressed job can gain compression.
                publish(esp, obj, sha, True)
                self.assertIs(AO.read_stage1_job(job)["compress"], True)
                # A different object (or digest) keeps its own mode.
                publish(esp, other, other_sha, False)
                self.assertEqual(AO.read_stage1_job(job)["stage1_object"], other)
                publish(esp, other, sha, True)
                publish(esp, other, other_sha, False)
                self.assertIs(AO.read_stage1_job(job)["compress"], False)
                # An unreadable previous job has no mode to keep.
                job.write_text("not json")
                publish(esp, obj, sha, False)
                self.assertIs(AO.read_stage1_job(job)["compress"], False)


    def test_directory_creation_failure_is_a_writer_error(self):
        for writer, publish, refusal in self._writers():
            with self.subTest(writer=writer), tempfile.TemporaryDirectory() as td:
                esp = Path(td) / "esp"
                esp.write_bytes(b"occupied")
                _, obj, sha = self.FIXTURES[0]
                with self.assertRaisesRegex(refusal, "Cannot save the job at"):
                    publish(esp, obj, sha, True)
                self.assertEqual(esp.read_bytes(), b"occupied")
                self.assertEqual(list(Path(td).iterdir()), [esp])

    def test_identical_bytes_on_replacement_volume_do_not_verify(self):
        for writer, publish, refusal in self._writers():
            with self.subTest(writer=writer), tempfile.TemporaryDirectory() as td:
                esp = Path(td) / "esp"
                saved = Path(td) / "saved"
                _, obj, sha = self.FIXTURES[0]
                original_open = Path.open

                def swap(path, *args, **kwargs):
                    if path == esp / "stage1-job.json" and not saved.exists():
                        esp.rename(saved)
                        esp.mkdir()
                        shutil.copyfile(saved / path.name, path)
                    return original_open(path, *args, **kwargs)

                with patch.object(Path, "open", swap):
                    with self.assertRaisesRegex(refusal, "Stay in Linux"):
                        publish(esp, obj, sha, True)
                self.assertEqual((esp / "stage1-job.json").read_bytes(),
                                 (saved / "stage1-job.json").read_bytes())

    def test_directory_replaced_after_check_never_receives_the_job(self):
        for writer, publish, refusal in self._writers():
            with self.subTest(writer=writer), tempfile.TemporaryDirectory() as td:
                esp = Path(td) / "esp"
                saved = Path(td) / "saved"
                _, obj, sha = self.FIXTURES[0]
                check = AO.refuse_dropped_compression

                def swap(dest, payload, dfd):
                    check(dest, payload, dfd)
                    esp.rename(saved)
                    esp.mkdir()
                    dest.write_bytes(b"other volume")

                with patch.object(AO, "refuse_dropped_compression", swap):
                    with self.assertRaisesRegex(refusal, "Cannot save the job at"):
                        publish(esp, obj, sha, True)
                self.assertEqual((esp / "stage1-job.json").read_bytes(), b"other volume")
                self.assertEqual(list(saved.iterdir()), [])

    def test_overlapping_writer_is_busy_and_retries_cleanly(self):
        # Issue #565: a writer paused after its previous-job check must not let
        # another writer publish underneath it. Cover both writer orders.
        from unittest.mock import patch
        writers = self._writers()
        for first_name, first, first_refusal in writers:
            for second_name, second, second_refusal in writers:
                for fixture, obj, sha in self.FIXTURES:
                    with self.subTest(first=first_name, second=second_name, fixture=fixture), \
                            tempfile.TemporaryDirectory() as td:
                        esp = Path(td) / "esp"
                        job = first(esp, obj, sha, False)
                        original = AO.refuse_dropped_compression
                        overlapped = []

                        def check_then_overlap(dest, payload, dfd):
                            original(dest, payload, dfd)
                            if overlapped:
                                return
                            with self.assertRaises(second_refusal) as ctx:
                                second(esp, obj, sha, True)
                            overlapped.append(str(ctx.exception))

                        with patch.object(AO, "refuse_dropped_compression", check_then_overlap):
                            first(esp, obj, sha, False)
                        self.assertEqual(len(overlapped), 1)
                        self.assertIn("Another Stage 1 job writer", overlapped[0])
                        self.assertIn("not changed", overlapped[0])
                        # The busy writer reported no success; the job is the first writer's.
                        self.assertIs(AO.read_stage1_job(job)["compress"], False)
                        self.assertEqual(sorted(p.name for p in esp.iterdir()), ["stage1-job.json"])

                        # A fresh retry succeeds, and later omission is refused.
                        second(esp, obj, sha, True)
                        self.assertIs(AO.read_stage1_job(job)["compress"], True)
                        before = job.read_bytes()
                        with self.assertRaisesRegex(first_refusal, "--compress"):
                            first(esp, obj, sha, False)
                        self.assertEqual(job.read_bytes(), before)

    @unittest.skipUnless(sys.platform == "linux", "Linux syncfs")
    def test_writer_lock_covers_volume_flush_and_readback(self):
        for writer, publish, _ in self._writers():
            with self.subTest(writer=writer), tempfile.TemporaryDirectory() as td:
                esp = Path(td) / "esp"
                _, obj, sha = self.FIXTURES[0]
                events = []
                original_open = Path.open

                def check_busy(phase):
                    with self.assertRaisesRegex(AO.OwnerError, "Another Stage 1 job writer"):
                        with AO.stage1_job_writer_lock(esp):
                            self.fail("writer lock released before " + phase)
                    events.append(phase)

                def flush(fd):
                    check_busy("flush")
                    return 0

                def observe(path, *args, **kwargs):
                    if events and path == esp / "stage1-job.json":
                        check_busy("readback")
                    return original_open(path, *args, **kwargs)

                with patch("ctypes.CDLL") as libc, patch.object(Path, "open", observe):
                    libc.return_value.syncfs.side_effect = flush
                    job = publish(esp, obj, sha, True)
                self.assertEqual(events, ["flush", "readback"])
                with AO.stage1_job_writer_lock(esp):
                    self.assertTrue(AO.read_stage1_job(job)["compress"])

    def test_rename_error_leaves_publication_uncertain(self):
        import errno

        replace = os.replace
        _, obj, sha = self.FIXTURES[0]
        for writer, publish, refusal in self._writers():
            for prior in (False, True):
                for applied in (False, True):
                    with (
                        self.subTest(writer=writer, prior=prior, applied=applied),
                        tempfile.TemporaryDirectory() as td,
                    ):
                        esp = Path(td) / "esp"
                        job = esp / "stage1-job.json"
                        if prior:
                            publish(esp, obj, sha, False)
                            before = job.read_bytes()

                        def fail_rename(*args, **kwargs):
                            if applied:
                                replace(*args, **kwargs)
                            raise OSError(errno.EIO, "rename I/O error")

                        with patch.object(os, "replace", fail_rename):
                            with self.assertRaises(refusal) as ctx:
                                publish(esp, obj, sha, True)
                        self.assertIn("rename I/O error", str(ctx.exception))
                        self.assertIn("Stay in Linux and check the EFI partition", str(ctx.exception))
                        self.assertEqual(list(esp.iterdir()), [job] if prior or applied else [])
                        if applied:
                            self.assertTrue(AO.read_stage1_job(job)["compress"])
                        elif prior:
                            self.assertEqual(job.read_bytes(), before)
                        with AO.stage1_job_writer_lock(esp):
                            pass

    def test_lock_is_released_after_a_failed_publication(self):
        import errno
        from unittest.mock import patch
        for writer, publish, refusal in self._writers():
            for fixture, obj, sha in self.FIXTURES:
                with self.subTest(writer=writer, fixture=fixture), tempfile.TemporaryDirectory() as td:
                    esp = Path(td) / "esp"
                    job = publish(esp, obj, sha, False)
                    before = job.read_bytes()

                    def failing_replace(*args, **kwargs):
                        raise OSError(errno.EIO, "simulated replace failure")

                    with patch.object(AO.os, "replace", failing_replace):
                        with self.assertRaises(Exception) as ctx:
                            publish(esp, obj, sha, True)
                    self.assertIn("simulated replace failure", str(ctx.exception))
                    self.assertEqual(job.read_bytes(), before)
                    self.assertEqual(sorted(p.name for p in esp.iterdir()), ["stage1-job.json"])
                    # The failed writer released the lock: the next one is not busy.
                    publish(esp, obj, sha, True)
                    self.assertIs(AO.read_stage1_job(job)["compress"], True)

    def test_writer_in_another_process_holds_the_lock(self):
        holder = (
            "import fcntl, os, sys\n"
            "fd = os.open(sys.argv[1], os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))\n"
            "fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
            "print('held', flush=True)\n"
            "sys.stdin.read()\n"
        )
        for writer, publish, refusal in self._writers():
            with self.subTest(writer=writer), tempfile.TemporaryDirectory() as td:
                esp = Path(td) / "esp"
                obj, sha = self.FIXTURES[0][1], self.FIXTURES[0][2]
                job = publish(esp, obj, sha, False)
                before = job.read_bytes()
                proc = subprocess.Popen(
                    [sys.executable, "-c", holder, str(esp)],
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
                )
                try:
                    self.assertEqual(proc.stdout.readline().strip(), "held")
                    with self.assertRaisesRegex(refusal, "Another Stage 1 job writer"):
                        publish(esp, obj, sha, True)
                    self.assertEqual(job.read_bytes(), before)
                finally:
                    proc.stdin.close()
                    proc.wait(timeout=30)
                    proc.stdout.close()
                publish(esp, obj, sha, True)
                self.assertIs(AO.read_stage1_job(job)["compress"], True)


if __name__ == "__main__":
    unittest.main()
