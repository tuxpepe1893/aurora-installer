# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Synthetic Recovery inventory and APFS tests. No disks or user records."""
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import stat
import struct
import sys
import unittest
from unittest import mock
import uuid
import zipfile
import zlib

_paths = sys.path[:]
try:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools/linux-installer"))
    import catalog
    import recovery as r
    from linux_target import wd
finally:
    sys.path[:] = _paths


def encode(value):
    return json.dumps(value).encode()


def record(data):
    return {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}


def application():
    # A structural Mach-O fixture only. No code is run and no Apple signature
    # check can be inferred from these synthetic bytes.
    executable = (struct.pack("<8I", 0xfeedfacf, 0x100000c, 0, 2, 1, 16, 0, 0)
                  + struct.pack("<4I", 0x1d, 16, 48, 12) + struct.pack(">3I", 0xfade0cc0, 12, 0))
    info = {"CFBundleExecutable": "OmarchyRecovery",
            "CFBundleIdentifier": "org.aurorasilicon.recovery.recovery",
            "CFBundleDisplayName": "Aurora Installer", "OmarchyRecoveryBuildMode": "recovery",
            "OmarchyRecoveryDataLayout": "external-install-data-v1"}
    lang = b'"CFBundleDisplayName" = "Aurora Installer";\n'
    files = {r.LANG.removeprefix("Contents/"): {"hash2": hashlib.sha256(lang).digest()}}
    return {r.INFO: plistlib.dumps(info), r.LANG: lang, r.EXEC: executable,
            r.SEAL: plistlib.dumps({"files2": files})}


class Template(unittest.TestCase):
    def setUp(self):
        self.files = application()

    def check(self, extras=(), modify=None, link=None):
        doc = {"schema": 1, "buildMode": "recovery",
               "files": {name: record(data) for name, data in self.files.items()}}
        if modify:
            modify(doc)
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as out:
            for path, data in [(r.INVENTORY, encode(doc)),
                               *((r.BUNDLE + name, data) for name, data in self.files.items()), *extras]:
                info = zipfile.ZipInfo(r.PREFIX + path)
                if path == link:
                    info.external_attr = (stat.S_IFLNK | 0o777) << 16
                out.writestr(info, data)
            out.writestr("unrelated", b"untouched")
        with zipfile.ZipFile(buf) as source:
            return r.template(source)

    def test_complete(self):
        result = self.check()
        self.assertEqual(set(result), {r.INVENTORY} | {r.BUNDLE + n for n in self.files})
        self.assertEqual(result[r.BUNDLE + r.EXEC], self.files[r.EXEC])

    def test_inventory(self):
        for change in (lambda d: d.update(schema=True), lambda d: d.update(buildMode="preview"),
                       lambda d: d["files"][r.INFO].update(bytes=True),
                       lambda d: d["files"][r.INFO].update(sha256="f" * 64),
                       lambda d: d["files"].pop(r.INFO)):
            with self.subTest(change=change), self.assertRaises(catalog.Refusal):
                self.check(modify=change)

    def test_member_safety(self):
        for extra in ("unexpected", r.INVENTORY.upper(), r.BUNDLE + r.INFO.lower(),
                      r.BUNDLE + "Contents", r.BUNDLE + "Contents/../a"):
            with self.subTest(extra=extra), self.assertRaises(catalog.Refusal):
                self.check([(extra, b"x")])
        for link in (r.INVENTORY, r.BUNDLE + r.INFO):
            with self.subTest(link=link), self.assertRaises(catalog.Refusal):
                self.check(link=link)

    def test_unsupported_builds_even_if_inventory_matches(self):
        for key, value in (("CFBundleIdentifier", "other"), ("OmarchyRecoveryBuildMode", "preview"),
                           ("OmarchyRecoveryDataLayout", "bundled"), ("CFBundleExecutable", "../bad")):
            with self.subTest(key=key), self.assertRaises(catalog.Refusal):
                props = plistlib.loads(application()[r.INFO])
                props[key] = value
                self.files[r.INFO] = plistlib.dumps(props)
                self.check()

    def test_missing_unsafe_or_modified_assets(self):
        for key, value in ((r.INFO, b"<?xml malformed"), (r.LANG, b"altered"),
                           (r.SEAL, plistlib.dumps({"files2": {"Resources/../../probe": {}}})),
                           ("Contents/Resources/install-config.json", b"{}"),
                           ("Contents/Resources/AuraPayloads/manifest.json", b"{}")):
            with self.subTest(name=key), self.assertRaises(catalog.Refusal):
                self.files = application()
                self.files[key] = value
                self.check()

    def test_invalid_macho(self):
        for at, value in ((4, 0), (12, 6), (16, 0), (20, 0xbfff), (32, 0), (36, 1), (40, 47), (44, 13), (48, 0)):
            with self.subTest(offset=at), self.assertRaises(catalog.Refusal):
                executable = bytearray(application()[r.EXEC])
                struct.pack_into("<I", executable, at, value)
                self.files[r.EXEC] = executable
                self.check()


def identity(n):
    return str(uuid.UUID(int=n)).upper()


GROUP = identity(0xad)
ESP = identity(0xef)
USER = identity(0xfa)
DMG = "/" + GROUP + "/usr/standalone/firmware/arm64eBaseSystem.dmg"
DB = "/" + GROUP + "/var/db/"
ROOT = "/" + r.BUNDLE


class Volume:
    def __init__(self, role, number):
        self.role, self.uuid, self.group = role, uuid.UUID(int=number).bytes, GROUP.lower()
        self.files, self.kinds, self.modes, self.sizes, self.attrs = {}, {}, {}, {}, {}
        self.reads = []

    def resolve(self, path):
        if path in self.files:
            return path, self.kinds.get(path, 8)
        if any(p.startswith(path + "/") for p in self.files):
            return path, 4
        raise wd.apfs_ro.ApfsPathNotFound("absent")

    def inode(self, path):
        return {"size": self.sizes.get(path, len(self.files[path])), "compressed": path in self.attrs,
                "mode": self.modes.get(path, stat.S_IFREG | 0o755)}

    def xattrs(self, path):
        return self.attrs[path]

    def read_file(self, path):
        self.reads.append(path)
        return self.files[path]


def stage1(esp=ESP):
    body = struct.pack("<II", 1, 0) + esp.lower().encode().ljust(40, b"\0") + b";m1n1/boot.bin".ljust(192, b"\0")
    return b"AURORA-S1-CFG01\0" + body + struct.pack("<I", zlib.crc32(body))


class Paired(unittest.TestCase):
    def setUp(self):
        self.system = Volume(wd.apfs_ro.ROLE_SYSTEM, 0xac)
        self.data = Volume(wd.apfs_ro.ROLE_DATA, 0xad)  # group UUID can equal Data UUID
        self.preboot = Volume(wd.ROLE_PREBOOT, 0xae)
        self.recovery = Volume(wd.ROLE_RECOVERY, 0xaf)
        self.vols = [self.system, self.data, self.preboot, self.recovery]
        self.container = mock.Mock()
        self.container.volumes.return_value = self.vols
        self.facts = {"group": GROUP.lower(), "primary": ESP.lower(), "os_firmware": "13.5"}
        self.recovery.files[DMG] = b"not read"
        self.recovery.sizes[DMG] = 1800 * r.MIB
        self.s = self.system.files
        self.s[r.CORE + "SystemVersion.plist"] = plistlib.dumps({
            "ProductName": "macOS", "ProductVersion": "13.5", "ProductBuildVersion": "22G74"})
        self.s.update({ROOT + name: data for name, data in application().items()})
        self.s["/aura"] = b"#!/bin/sh\nexec '/Volumes/Test" + (ROOT + r.EXEC).encode() + b"' --aura-command \"$@\"\n"
        target = {"systemUUID": identity(0xac), "groupUUID": GROUP, "prebootUUID": identity(0xae),
                  "volumeName": "Test"}
        self.config = dict(target, espUUID=ESP, schema=2, bootMode="macho-standard",
                           stage2Path=r.STAGE2, bootstrap=None)
        self.account = {"schema": 1, "username": "sample", "target": dict(target, dataUUID=identity(0xad)),
                        "phase": "finalized", "generatedUID": USER}
        materials = {r.RAW: stage1(), r.MACHO: b"Mach-O" + stage1(), r.BOOT: b"Stage 2",
                     **{name: name.encode() for name in r.VENDOR}}
        self.s.update({r.PAYLOADS + path: data for path, data in materials.items()})
        self.files = {path: record(data) for path, data in materials.items()}
        self.manifest = {"schema": 2, "defaultMode": "macho-standard", "vendorFirmware": sorted(r.VENDOR),
                         "files": self.files, "modes": {"macho-standard": {"espPath": r.STAGE2}}}
        self.receipt = {"schema": 1, "status": "installed", "mode": "macho-standard", "stage2Path": r.STAGE2,
                        "stage1SHA256": self.files[r.MACHO]["sha256"], "stage2SHA256": self.files[r.BOOT]["sha256"]}
        self.publish()
        for name, content in (("AdminUserRecoveryInfo.plist", {"sample": {"GeneratedUID": USER}}),
                              ("AllUsersInfo.plist", {USER: {}}), ("CryptoUserInfo.plist", [USER]),
                              ("secureaccesstoken.plist", {"SecureAccessToken": b"fixture"})):
            self.preboot.files[DB + name] = plistlib.dumps(content)

    def publish(self):
        self.s[r.POINTER] = encode(self.account)
        self.s[r.RECEIPT] = encode(self.receipt)
        self.s[r.DATA + "install-config.json"] = encode(self.config)
        self.s[r.PAYLOADS + "manifest.json"] = encode(self.manifest)

    def check(self):
        return r.paired_metadata(self.container, self.facts, wd)

    def test_current_recovery(self):
        self.assertEqual(self.check(), "owner-records-present")
        self.assertEqual(len(self.preboot.reads), 4)
        self.assertEqual(self.recovery.reads, [])
        self.assertEqual(self.data.reads, [])

    def test_instructions_distinguish_metadata_from_login(self):
        for status in ("owner-records-present", "owner-check-needed", "owner-needed", "legacy-startup"):
            with self.subTest(status=status):
                message = r.instructions({"native": status}).decode()
                self.assertIn("Data account record", message)
                self.assertIn("Data and Preboot tokens", message)
                self.assertIn("untested", message)
                self.assertIn("own passphrase", message)
                self.assertEqual("System account record" in message, status == "owner-records-present")
                self.assertEqual("template only" in message, status == "legacy-startup")

    def test_old_raw(self):
        self.config["bootMode"] = self.receipt["mode"] = self.manifest["defaultMode"] = "raw"
        self.manifest["modes"] = {"raw": {"espPath": r.STAGE2}}
        self.receipt["stage1SHA256"] = self.files[r.RAW]["sha256"]
        self.files.pop(r.MACHO)
        self.publish()
        self.assertEqual(self.check(), "owner-records-present")

    def test_owner_status(self):
        del self.s[r.POINTER]
        self.assertEqual(self.check(), "owner-needed")
        self.account["phase"] = "prepared"
        self.publish()
        self.assertEqual(self.check(), "owner-needed")
        self.account["phase"] = "finalized"
        self.receipt["recoveryAccountDeferred"] = True
        self.publish()
        self.assertEqual(self.check(), "owner-check-needed")
        self.assertEqual(self.preboot.reads, [])

    def test_preboot_record_absent_or_mismatched(self):
        for path in list(self.preboot.files):
            with self.subTest(name=path.rsplit("/", 1)[1]):
                value = self.preboot.files.pop(path)
                self.assertEqual(self.check(), "owner-check-needed")
                self.preboot.files[path] = plistlib.dumps({"different": identity(0xab)})
                self.assertEqual(self.check(), "owner-check-needed")
                self.preboot.files[path] = value

    def test_legacy_requires_the_complete_installation(self):
        self.system.files = {key: value for key, value in self.s.items() if key.startswith(r.CORE)}
        old = self.system.files
        root = "/Finish Installation.app/Contents/"
        old[root + "Info.plist"] = plistlib.dumps({"CFBundleExecutable": "Example"})
        for path in ("MacOS/Example", "Resources/step2.sh", "Resources/boot.bin"):
            old[root + path] = b"fixture"
        self.assertEqual(self.check(), "legacy-startup")
        self.system.modes[root + "MacOS/Example"] = stat.S_IFREG | 0o644
        with self.assertRaises(catalog.Refusal):
            self.check()
        self.system.modes.clear()
        old[r.RECEIPT] = b"{}"
        with self.assertRaises((catalog.Refusal, wd.apfs_ro.ApfsError)):
            self.check()
        del old[r.RECEIPT]
        old[root + "Info.plist"] = plistlib.dumps({"CFBundleExecutable": "../bad"})
        with self.assertRaises(catalog.Refusal):
            self.check()

    def test_pending_or_older_app(self):
        for path in ("/.IAPhysicalMedia", r.CORE + "SystemVersion-disabled.plist",
                     r.BASE + "State/installation.pending.json", r.BASE + "State/app-update.pending.json",
                     "/Omarchy Installer.app/Contents/Info.plist", ROOT + "Contents/Resources/install-config.json"):
            with self.subTest(path=path), mock.patch.dict(self.s, {path: b"still pending"}), \
                    self.assertRaises(catalog.Refusal):
                self.check()

    def test_bad_identity(self):
        for target, key in ((self.facts, "group"), (self.facts, "primary"), (self.facts, "os_firmware"),
                            (self.config, "groupUUID"), (self.config, "systemUUID"), (self.config, "prebootUUID"),
                            (self.config, "espUUID"), (self.account, "phase"),
                            (self.account, "generatedUID"), *[(self.account["target"], key)
                            for key in self.account["target"]]):
            with self.subTest(key=key), mock.patch.dict(target, {key: "other"}), self.assertRaises(catalog.Refusal):
                self.publish()
                self.check()

    def test_role_alias_or_absence(self):
        self.vols.append(self.recovery)
        with self.assertRaises(catalog.Refusal):
            self.check()
        self.vols.pop()
        self.preboot.uuid = self.recovery.uuid
        with self.assertRaises(catalog.Refusal):
            self.check()
        self.vols.pop()
        with self.assertRaises(catalog.Refusal):
            self.check()

    def test_payload_integrity(self):
        for name in self.files:
            with self.subTest(path=name), mock.patch.dict(self.s, {r.PAYLOADS + name: b"changed"}), \
                    self.assertRaises(catalog.Refusal):
                self.check()
        for bad in (stage1(identity(0xee)), stage1() + stage1(), stage1()[:-4] + bytes(4)):
            self.s[r.PAYLOADS + r.MACHO] = bad
            self.files[r.MACHO] = record(bad)
            self.receipt["stage1SHA256"] = record(bad)["sha256"]
            self.publish()
            with self.assertRaises(catalog.Refusal):
                self.check()

    def test_bad_manifest_receipt_and_account(self):
        for doc, key, bad in ((self.config, "schema", 2.0), (self.config, "bootMode", "macho"),
                              (self.config, "stage2Path", "m1n1/boot-ctxr.bin"),
                              (self.config, "bootstrap", {}), (self.config, "unchecked", False),
                              (self.manifest, "modes", {}), (self.manifest, "defaultMode", "other"),
                              (self.manifest, "vendorFirmware", []), (self.files, "../bad", {}),
                              (self.receipt, "schema", True), (self.receipt, "stage1CleanupPending", True),
                              (self.receipt, "executeWindowSize", 0), (self.receipt, "status", "prepared"),
                              (self.receipt, "stage2SHA256", "a" * 64), (self.receipt, "stage1SHA256", "a" * 64),
                              (self.receipt, "stage1SignaturePolicy", "enforce"),
                              (self.receipt, "secureBootEnforce", "on"), (self.account, "username", "root")):
            with self.subTest(key=key), mock.patch.dict(doc, {key: bad}), self.assertRaises(catalog.Refusal):
                self.publish()
                self.check()

    def test_invalid_mode_and_short_read(self):
        with mock.patch.dict(self.system.modes, {ROOT + r.EXEC: stat.S_IFREG | 0o644}), \
                self.assertRaises(catalog.Refusal):
            self.check()
        with mock.patch.dict(self.system.kinds, {r.RECEIPT: 10}), self.assertRaises(catalog.Refusal):
            self.check()
        with mock.patch.dict(self.system.sizes, {r.RECEIPT: len(self.s[r.RECEIPT]) + 1}), \
                self.assertRaises(catalog.Refusal):
            self.check()

    def test_per_file_read_limits(self):
        for vol, path in ((self.system, r.RECEIPT), (self.preboot, DB + "AllUsersInfo.plist"),
                          (self.system, r.PAYLOADS + "vendorfw/manifest.txt")):
            with self.subTest(name=path.rsplit("/", 1)[1]), mock.patch.dict(vol.sizes, {path: 6 * r.MIB}):
                vol.reads.clear()
                with self.assertRaises(catalog.Refusal):
                    self.check()
                self.assertNotIn(path, vol.reads)
        attrs = {"com.apple.decmpfs": (2, struct.pack("<IIQ", 0x636d7066, 1, 2 * r.MIB))}
        self.system.attrs[r.RECEIPT] = attrs
        self.system.reads.clear()
        with self.assertRaises(catalog.Refusal):
            self.check()
        self.assertNotIn(r.RECEIPT, self.system.reads)

    def test_paired_recovery_image_required_but_never_read(self):
        self.recovery.sizes[DMG] = 0
        with self.assertRaises(catalog.Refusal):
            self.check()
        self.assertEqual(self.recovery.reads, [])

    def test_inspection_has_no_identifiers_and_releases_descriptor(self):
        system_roles = [{"role": wd.ROLE_RECOVERY}]
        with mock.patch.object(wd, "container_info", return_value=system_roles), \
                mock.patch.object(wd.apfs_ro, "Container", return_value=self.container), \
                mock.patch.object(os, "open", return_value=64) as opened, mock.patch.object(os, "close") as closed:
            report = r.inspect("startup", "system", self.facts)
            opened.assert_called_once_with("startup", os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW)
            closed.assert_called_once_with(64)
            self.assertEqual(report, {"paired": "metadata-matched", "system": "volume-present",
                                      "native": "owner-records-present", "owner_login": "untested"})
            for private in (GROUP, ESP, USER, "sample"):
                self.assertNotIn(private, str(report) + r.instructions(report).decode())
            del self.s[r.RECEIPT]
            with self.assertRaises(catalog.Refusal):
                r.inspect("startup", "system", self.facts)
            self.assertEqual(closed.call_count, 2)

    def test_distinct_recovery_paths(self):
        with self.assertRaises(catalog.Refusal):
            r.inspect("startup", "startup", self.facts)
        with mock.patch.object(wd, "container_info", return_value=[]), self.assertRaises(catalog.Refusal):
            r.inspect("startup", "system", self.facts)


if __name__ == "__main__":
    unittest.main()
