# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Check the signed distribution's Recovery template and the actual APFS handoff.

Only Apple's paired Recovery can establish an owner and authorize the boot
object. Never manufacture an APFS receipt or retarget another installation.
"""
import hashlib
import os
from pathlib import Path
import plistlib
import re
import stat
import struct
import uuid
import warnings
from xml.parsers.expat import ExpatError
import zlib

import catalog
from catalog import MIB, require

PREFIX = "esp/aurora/recovery/"
BUNDLE = "Aurora Installer.app/"
INVENTORY = "omarchy-recovery-app.json"
EXEC = "Contents/MacOS/OmarchyRecovery"
INFO = "Contents/Info.plist"
SEAL = "Contents/_CodeSignature/CodeResources"
LANG = "Contents/Resources/en.lproj/InfoPlist.strings"
MUST = {EXEC, INFO, SEAL, LANG}
APP_ID = "org.aurorasilicon.recovery.recovery"
BASE = "/Aurora/Recovery/"
DATA = BASE + "InstallData/"
PAYLOADS = DATA + "AuraPayloads/"
RECEIPT = BASE + "State/installation.json"
POINTER = BASE + "account-target.json"
CORE = "/System/Library/CoreServices/"
RAW = "raw/aura-raw.bin"
MACHO = "macho/aura-boot.macho"
SECURE = "macho/aura-secure-boot.macho"
BOOT = "raw/boot.bin"
STAGE2 = "m1n1/boot.bin"
VENDOR = {"vendorfw/firmware.cpio", "vendorfw/firmware.tar", "vendorfw/manifest.txt"}
OPTIONAL_VENDOR = "vendorfw/u-boot/asmedia/asm2214a-apple.bin"


def _plist(raw):
    try:
        value = plistlib.loads(raw)
    except (ValueError, TypeError, plistlib.InvalidFileException, ExpatError,
            IndexError, OverflowError, RecursionError, struct.error):
        raise catalog.Refusal("invalid Recovery property list") from None
    require(isinstance(value, dict), "expected a Recovery property list dictionary")
    return value


def _schema(doc, version):
    return type(doc.get("schema")) is int and doc["schema"] == version


def check_info(raw):
    props = _plist(raw)
    require(props.get("CFBundleExecutable") == "OmarchyRecovery"
            and props.get("CFBundleIdentifier") == APP_ID
            and props.get("CFBundleDisplayName") == "Aurora Installer"
            and props.get("OmarchyRecoveryBuildMode") == "recovery"
            and props.get("OmarchyRecoveryDataLayout") == "external-install-data-v1",
            "unsupported Recovery app, expected a native build with external installation data")


def _check_executable(raw):
    # Check the ARM64 executable and the bounds of LC_CODE_SIGNATURE. Only
    # Apple's verifier can authenticate the installed code and its requirement.
    why = "expected an ARM64 Recovery executable with an embedded signature"
    require(len(raw) >= 32 and raw[:8] == bytes.fromhex("cffaedfe0c000001"), why)
    kind, count, size = struct.unpack_from("<III", raw, 12)
    end = 32 + size
    require(kind == 2 and 0 < count <= 4096 and end <= len(raw), why)
    offset, signatures = 32, 0
    for _ in range(count):
        require(offset + 8 <= end, why)
        code, length = struct.unpack_from("<II", raw, offset)
        require(length >= 8 and length % 8 == 0 and offset + length <= end, why)
        if code == 0x1d:
            require(length == 16, why)
            start, span = struct.unpack_from("<II", raw, offset + 8)
            require(start >= end and span >= 12 and start + span <= len(raw)
                    and raw[start:start + 4] == b"\xfa\xde\x0c\xc0", why)
            signatures += 1
        offset += length
    require(offset == end and signatures == 1, why)
    return memoryview(raw)[start:start + span]


def signature_slots(executable, why):
    """Bound the Mach-O signature blobs before applying the caller's own signing contract."""
    signature = _check_executable(executable)
    size, count = struct.unpack_from(">II", signature, 4)
    index_end = 12 + 8 * count
    require(2 <= count <= 64 and index_end <= size <= len(signature), why)
    slots, ranges = {}, []
    for i in range(count):
        slot, start = struct.unpack_from(">II", signature, 12 + 8 * i)
        require(slot not in slots and index_end <= start <= size - 8, why)
        magic, length = struct.unpack_from(">II", signature, start)
        end = start + length
        require(8 <= length and end <= size and
                all(end <= a or start >= b for a, b in ranges), why)
        ranges.append((start, end))
        slots[slot] = (magic, signature[start:end])
    return signature, slots


def _developer_team(executable):
    """Read the vendor pin from the catalog-authenticated template, never APFS.

    The CMS inventory and CodeDirectory must agree. Parsing either is *not*
    signature validation. In 1TR Apple's codesign applies the same Developer ID
    requirement as NativeRecoveryTemplate.swift to the installed app.
    """
    from cryptography import x509
    from cryptography.hazmat.primitives.serialization import pkcs7

    why = "cannot establish a Developer ID team from the signed Recovery template"
    _, slots = signature_slots(executable, why)
    require(0 in slots and 0x10000 in slots, why)
    cd_magic, cd = slots[0]
    cms_magic, cms = slots[0x10000]
    require(cd_magic == 0xfade0c02 and len(cd) >= 52
            and cms_magic == 0xfade0b01 and 8 < len(cms) <= MIB, why)
    version, flags, hashes, identifier = struct.unpack_from(">IIII", cd, 8)
    team_at, = struct.unpack_from(">I", cd, 48)
    require(version >= 0x20200 and not (flags & 2)
            and 52 <= identifier < team_at < hashes <= len(cd), why)
    name = APP_ID.encode() + b"\0"
    require(identifier + len(name) <= team_at and cd[identifier:identifier + len(name)] == name
            and team_at + 11 <= hashes, why)
    team = bytes(cd[team_at:team_at + 10])
    require(re.fullmatch(rb"[A-Z0-9]{10}", team) and team != b"UNSIGNED00" and cd[team_at + 10] == 0, why)
    try:
        # Apple emits BER signedData. The cryptography loader can announce
        # its BER fallback, which is expected for this public certificate bag.
        with warnings.catch_warnings():
            warnings.filterwarnings("ignore", message="PKCS#7 certificates could not be parsed as DER.*",
                                    category=UserWarning)
            certs = pkcs7.load_der_pkcs7_certificates(bytes(cms[8:]))
        leaves = [cert for cert in certs if any(ext.oid.dotted_string == "1.2.840.113635.100.6.1.13"
                                              for ext in cert.extensions)]
        require(len(leaves) == 1, why)
        units = leaves[0].subject.get_attributes_for_oid(x509.NameOID.ORGANIZATIONAL_UNIT_NAME)
        require(len(units) == 1 and units[0].value == team.decode("ascii")
                and sum(cert.subject == leaves[0].issuer and
                        any(ext.oid.dotted_string == "1.2.840.113635.100.6.2.6" for ext in cert.extensions)
                        for cert in certs) == 1, why)
    except (ValueError, TypeError, x509.DuplicateExtension):
        raise catalog.Refusal(why) from None
    return team


def verifier(verified_template):
    """Render a read-only 1TR checker from template() of an authenticated release."""
    why = "the 1TR check requires the verified distribution Recovery template"
    require(isinstance(verified_template, dict)
            and isinstance(verified_template.get(INVENTORY), bytes), why)
    inventory = catalog.document(verified_template[INVENTORY])
    records = inventory.get("files")
    require(_schema(inventory, 1) and inventory.get("buildMode") == "recovery"
            and isinstance(records, dict) and MUST <= records.keys()
            and set(verified_template) == {INVENTORY} | {BUNDLE + name for name in records}, why)
    for name, record in records.items():
        data = verified_template[BUNDLE + name]
        require(isinstance(data, bytes) and matches(data, record), why)
    check_info(verified_template[BUNDLE + INFO])
    team = _developer_team(verified_template[BUNDLE + EXEC])
    script = catalog.read(Path(__file__).with_name("check-recovery.sh"), 64 * 1024)
    marker = b"@AURORA_SIGNING_TEAM@"
    require(script.count(marker) == 1, "missing or ambiguous Recovery checker template")
    return script.replace(marker, team)


def _check_bundle(read):
    """Check only the published application layout. Never follow inventory paths outside Resources."""
    check_info(read(INFO, MIB))
    _check_executable(read(EXEC, 64 * MIB))
    resources = _plist(read(SEAL, MIB)).get("files2")
    require(isinstance(resources, dict) and 1 <= len(resources) <= 252
            and LANG.removeprefix("Contents/") in resources,
            "unsupported Recovery resource inventory")
    paths = {INFO, EXEC, SEAL}
    for name, record in resources.items():
        require(isinstance(name, str) and len(name) <= 200
                and re.fullmatch(r"Resources/(?:[A-Za-z0-9_-][A-Za-z0-9._-]*/)*[A-Za-z0-9_-][A-Za-z0-9._-]*", name)
                and name.lower().split("/")[1] not in ("install-config.json", "aurapayloads")
                and isinstance(record, dict) and isinstance(record.get("hash2"), bytes),
                "unsupported Recovery resource path or hash")
        path = "Contents/" + name
        require(hashlib.sha256(read(path, 64 * MIB)).digest() == record["hash2"],
                "Recovery resource differs from the embedded inventory")
        paths.add(path)
    return paths


def matches(data, record):
    return (isinstance(record, dict) and type(record.get("bytes")) is int
            and data and len(data) == record["bytes"]
            and hashlib.sha256(data).hexdigest() == record.get("sha256"))


def template(archive):
    """Check the complete Recovery inventory inside the already authenticated OS image."""
    names, folded = {}, set()
    for info in archive.infolist():
        if not info.filename.lower().startswith(PREFIX):
            continue
        catalog.check_member(info)
        name = info.filename[len(PREFIX):]
        require(info.filename.startswith(PREFIX) and info.file_size > 0 and name.lower() not in folded,
                "ambiguous or empty Recovery archive entry")
        folded.add(name.lower())
        names[name] = info
    require(INVENTORY in names and names[INVENTORY].file_size <= MIB
            and 5 <= len(names) <= 256 and sum(i.file_size for i in names.values()) <= 64 * MIB,
            "missing or oversized Recovery inventory")
    for name in folded:
        require(all(name[:i] not in folded for i, char in enumerate(name) if char == "/"),
                "Recovery archive file conflicts with a directory")
    raw = archive.read(names[INVENTORY])
    doc = catalog.document(raw)
    files = doc.get("files")
    require(_schema(doc, 1) and set(doc) == {"schema", "buildMode", "files"}
            and doc["buildMode"] == "recovery" and isinstance(files, dict) and MUST.issubset(files)
            and {BUNDLE + name for name in files} | {INVENTORY} == set(names),
            "unexpected Recovery application inventory")
    result = {INVENTORY: raw}
    for name, entry in files.items():
        data = archive.read(names[BUNDLE + name])
        require(matches(data, entry) and set(entry) == {"bytes", "sha256"},
                "Recovery application differs from its inventory")
        result[BUNDLE + name] = data

    def read(name, limit):
        data = result.get(BUNDLE + name)
        require(data and len(data) <= limit, "missing or oversized Recovery application file")
        return data

    require(set(files) == _check_bundle(read), "unexpected Recovery application resources")
    return result


def _file(vol, path, limit, executable=False):
    """Bound the logical size before asking the read-only APFS library to materialize anything."""
    ino, kind = vol.resolve(path)
    inode = vol.inode(ino)
    require(kind == 8 and stat.S_ISREG(inode["mode"])
            and (not executable or inode["mode"] & 0o111), "invalid Recovery file type or mode")
    size = inode["size"]
    if inode["compressed"]:
        attrs = vol.xattrs(ino)
        flags, header = attrs.get("com.apple.decmpfs", (0, b""))
        require(flags & 2 and len(header) >= 16, "unsupported Recovery compression metadata")
        magic, _, size = struct.unpack_from("<IIQ", header)
        require(magic == 0x636d7066, "invalid Recovery compression record")
        if "com.apple.ResourceFork" in attrs:
            flags, fork = attrs["com.apple.ResourceFork"]
            if not flags & 2:
                require(flags & 1 and len(fork) >= 16
                        and struct.unpack_from("<Q", fork, 8)[0] <= limit + MIB,
                        "oversized Recovery resource fork")
    require(type(size) is int and 0 < size <= limit, "missing or oversized Recovery file")
    return ino, size


def _read(vol, path, limit, executable=False):
    ino, size = _file(vol, path, limit, executable)
    data = vol.read_file(ino)
    require(len(data) == size, "short Recovery file read")
    return data


class _Preboot:
    """Expose only bounded reads to the installer's four existing Preboot checks."""

    def __init__(self, vol):
        self.vol = vol

    def volume(self, role):
        require(role == self.vol.role, "unexpected Preboot role")
        return self

    def resolve(self, path):
        return path, 8

    def read_file(self, path):
        return _read(self.vol, path, 4 * MIB)


def _legacy(system):
    # Same required launcher material as tools/upgrade/aurora-upgrade.
    root = "/Finish Installation.app/Contents/"
    name = _plist(_read(system, root + "Info.plist", MIB)).get("CFBundleExecutable")
    require(isinstance(name, str) and 0 < len(name) <= 255 and "/" not in name
            and name not in (".", "..") and name.isprintable(), "invalid legacy Recovery launcher")
    _file(system, root + "MacOS/" + name, 64 * MIB, executable=True)
    _file(system, root + "Resources/step2.sh", MIB)
    _file(system, root + "Resources/boot.bin", 256 * MIB)
    return "legacy-startup"


def _apfs_bundle(system, wd):
    root = "/" + BUNDLE
    require(not any(wd._apfs_exists(system, root + "Contents/Resources/" + name)
                    for name in ("install-config.json", "AuraPayloads")),
            "embedded Recovery data is unsupported, use the native installer")
    remaining = 64 * MIB

    def read(name, limit):
        nonlocal remaining
        data = _read(system, root + name, min(limit, remaining), executable=name == EXEC)
        remaining -= len(data)
        return data

    _check_bundle(read)
    launcher = _read(system, "/aura", 65536, executable=True)
    require(launcher.startswith(b"#!/bin/sh\n") and b"--aura-command" in launcher
            and (root + EXEC).encode() in launcher, "unsupported native Recovery launcher")


def _identifier(value):
    return isinstance(value, str) and value == value.upper() and catalog.canonical_uuid(value.lower())


def _configuration(system, expected):
    config = catalog.document(_read(system, DATA + "install-config.json", 65536))
    required = {"schema", "volumeName", "bootMode", "stage2Path", "bootstrap", *expected}
    flags = {"allowCustomBootArguments", "secureBootLabKey", "measuredBoot", "secureBootEnforce"}
    labels = {"appearance", "flavour", "distributionName", "channel"}
    name = config.get("volumeName")
    require(_schema(config, 2) and required <= set(config)
            and set(config) <= required | flags | labels | {"secureBootKeys", "installBootMode"}
            and all(type(config[key]) is bool for key in flags.intersection(config))
            and all(isinstance(config[key], str) for key in labels.intersection(config))
            and config.get("installBootMode", "dual-boot") in ("single-boot", "dual-boot")
            and config.get("secureBootKeys", "aurora") in ("owner", "both", "aurora")
            and isinstance(name, str) and 0 < len(name) <= 80 and name.isprintable() and "/" not in name
            and all(config[key] == value for key, value in expected.items())
            and config["bootMode"] in ("macho-standard", "raw") and config["stage2Path"] == STAGE2,
            "unsupported or mismatched native M1 Recovery configuration")
    grant = config["bootstrap"]
    if grant is not None:
        owners = grant.get("ownerUUIDs") if isinstance(grant, dict) else None
        require(isinstance(owners, list) and 1 <= len(owners) <= 32 and all(map(_identifier, owners))
                and len(set(owners)) == len(owners)
                and set(grant) == {"mode", "sourceSystemUUID", "sourceGroupUUID", "ownerUUIDs"}
                and grant["mode"] == "source-volume-owner" and _identifier(grant["sourceSystemUUID"])
                and _identifier(grant["sourceGroupUUID"]) and grant["sourceSystemUUID"] != config["systemUUID"]
                and grant["sourceGroupUUID"] != config["groupUUID"],
                "invalid native Recovery bootstrap binding")
    return config


def _stage1(data, esp):
    """Compare the Stage1Configuration block in each retained filled image."""
    magic = b"AURORA-S1-CFG01\0"
    start = data.find(magic) + len(magic)
    why = "Recovery Stage 1 does not point at the original EFI handoff"
    require(data.count(magic) == 1 and start + 244 <= len(data), why)
    body = data[start:start + 240]
    require(body[:4] == b"\x01\0\0\0" and body[8:48].upper() == esp.encode().ljust(40, b"\0")
            and body[48:] == (";" + STAGE2).encode().ljust(192, b"\0")
            and zlib.crc32(body) == struct.unpack_from("<I", data, start + 240)[0], why)


def _baseline(system, config):
    """Authenticate consistency of retained installation material, never the active ESP."""
    manifest = catalog.document(_read(system, PAYLOADS + "manifest.json", MIB))
    mode = config["bootMode"]
    files = manifest.get("files")
    vendors = manifest.get("vendorFirmware")
    require(_schema(manifest, 2) and mode == manifest.get("defaultMode")
            and manifest.get("modes") == {mode: {"espPath": STAGE2}}
            and isinstance(vendors, list) and all(isinstance(path, str) for path in vendors)
            and len(vendors) == len(set(vendors)) and VENDOR <= set(vendors) <= VENDOR | {OPTIONAL_VENDOR}
            and isinstance(files, dict), "incomplete native Recovery manifest")
    required = set(vendors) | {RAW, BOOT}
    if mode == "macho-standard":
        required.add(MACHO)
    require(required <= set(files) <= required | {MACHO, SECURE},
            "unsupported native Recovery payload inventory")
    limits = {RAW: 64 * MIB, MACHO: 64 * MIB, SECURE: 64 * MIB,
              "vendorfw/manifest.txt": MIB, OPTIONAL_VENDOR: 16 * MIB}
    for name, record in files.items():
        data = _read(system, PAYLOADS + name, limits.get(name, 256 * MIB))
        require(matches(data, record), "native Recovery baseline file changed")
        if name in (RAW, MACHO):
            _stage1(data, config["espUUID"])
        del data
    receipt = catalog.document(_read(system, RECEIPT, 65536))
    image = RAW if mode == "raw" else MACHO
    digest = files[BOOT]["sha256"]
    require(_schema(receipt, 1) and receipt.get("status") == "installed"
            and receipt.get("mode") == mode and receipt.get("stage2Path") == STAGE2
            and receipt.get("stage1SHA256") == files[image]["sha256"]
            and receipt.get("stage2SHA256") == digest and "executeWindowSize" not in receipt
            and receipt.get("stage1CleanupPending", False) is False,
            "installed Recovery receipt differs from its retained baseline")
    # Mirror Stage1Reenrollment.requireRestorableStage2. A distribution copy is
    # not automatically an eligible recovery image for an enforcing owner.
    policy = receipt.get("stage1SignaturePolicy", "audit")
    choice = receipt.get("secureBootEnforce", "off")
    require((choice == "off" or (choice == "on" and policy == "enforce"))
            and (policy == "audit" or (policy == "enforce" and receipt.get("startupKeys") == "owner"
                                      and receipt.get("installedStage2SHA256") == digest)),
            "retained Stage 2 is incompatible with the recorded startup policy")
    return receipt


def _owner(system, preboot, config, data_uuid, receipt, wd):
    if not wd._apfs_exists(system, POINTER):
        return "owner-needed"
    pointer = _read(system, POINTER, 65536)
    account = catalog.document(pointer)
    target = account.get("target")
    name, identifier = account.get("username"), account.get("generatedUID")
    phase = account.get("phase")
    require(_schema(account, 1) and isinstance(target, dict) and target.get("dataUUID") == data_uuid
            and all(target.get(k) == config[k] for k in ("volumeName", "systemUUID", "prebootUUID", "groupUUID"))
            and isinstance(name, str) and re.fullmatch(r"[a-z][a-z0-9_-]{0,30}", name)
            and name not in ("root", "daemon", "nobody") and _identifier(identifier)
            and phase in ("allocating", "creating", "prepared", "awaiting-ownership", "finalized"),
            "invalid or mismatched Recovery account record")
    if phase != "finalized":
        return "owner-needed"
    if receipt.get("recoveryAccountDeferred", False) is not False:
        return "owner-check-needed"
    group = config["groupUUID"]
    missing = wd._missing_preboot_files(_Preboot(preboot), group, name, identifier)
    decision = wd.owner_problem(True, pointer, group, promoted=True, preboot_missing=missing)
    return "owner-records-present" if not decision["problem"] else "owner-check-needed"


def paired_metadata(container, facts, wd):
    """Return coarse status only. Do not export APFS metadata or user records."""
    vols = container.volumes()
    selected, ids = {}, {}
    for role in (wd.apfs_ro.ROLE_SYSTEM, wd.apfs_ro.ROLE_DATA, wd.ROLE_PREBOOT, wd.ROLE_RECOVERY):
        candidates = [v for v in vols if v.role == role]
        require(len(candidates) == 1, "startup volume group has missing or ambiguous roles")
        selected[role] = candidates[0]
        ids[role] = str(uuid.UUID(bytes=bytes(candidates[0].uuid))).upper()
    require(len(set(ids.values())) == 4 and all(map(_identifier, ids.values())),
            "ambiguous startup volume identities")
    system, data = selected[wd.apfs_ro.ROLE_SYSTEM], selected[wd.apfs_ro.ROLE_DATA]
    group, primary = facts.get("group"), facts.get("primary")
    require(catalog.canonical_uuid(group) and catalog.canonical_uuid(primary)
            and system.group.lower() == group == data.group.lower(),
            "paired startup group does not match the booted Mac")
    # Check only the group-specific Recovery disk image's metadata. Never
    # materialize its multi-gigabyte contents or inspect the Data volume.
    _file(selected[wd.ROLE_RECOVERY], "/" + group.upper() + "/usr/standalone/firmware/arm64eBaseSystem.dmg",
          8 << 30)
    pending = ("/.IAPhysicalMedia", CORE + "SystemVersion-disabled.plist",
               BASE + "State/installation.pending.json", BASE + "State/app-update.pending.json")
    require(not any(wd._apfs_exists(system, path) for path in pending),
            "finish the existing Apple startup installation first")
    version = _plist(_read(system, CORE + "SystemVersion.plist", MIB))
    require(version.get("ProductName") == "macOS"
            and all(isinstance(version.get(k), str) and version[k] for k in ("ProductVersion", "ProductBuildVersion"))
            and (not facts.get("os_firmware") or facts["os_firmware"] == version["ProductVersion"]),
            "paired startup system version is missing or inconsistent")
    require(not wd._apfs_exists(system, "/Omarchy Installer.app"),
            "older Omarchy Recovery schema is unsupported, use the native installer")
    if not any(wd._apfs_exists(system, path) for path in
               (RECEIPT, "/" + BUNDLE.rstrip("/"), "/aura", DATA.rstrip("/"), POINTER)):
        return _legacy(system)
    _apfs_bundle(system, wd)
    config = _configuration(system, {"systemUUID": ids[wd.apfs_ro.ROLE_SYSTEM], "groupUUID": group.upper(),
                                     "prebootUUID": ids[wd.ROLE_PREBOOT], "espUUID": primary.upper()})
    receipt = _baseline(system, config)
    return _owner(system, selected[wd.ROLE_PREBOOT], config, ids[wd.apfs_ro.ROLE_DATA], receipt, wd)


def inspect(startup, system, facts):
    """Examine two distinct Apple Recovery paths without mounting either one."""
    from linux_target import wd
    require(startup != system, "two distinct Apple containers are required")
    try:
        roles = wd.container_info(str(system))
        require(sum(v["role"] == wd.ROLE_RECOVERY for v in roles) == 1,
                "System Recovery volume missing or ambiguous")
        fd = os.open(startup, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW)
        try:
            src = type("_Fd", (), {"pread": staticmethod(lambda n, off: os.pread(fd, n, off))})
            native = paired_metadata(wd.apfs_ro.Container(src), facts, wd)
        finally:
            os.close(fd)
    except catalog.Refusal:
        raise
    except (wd.apfs_ro.ApfsError, KeyError, OSError, TypeError, ValueError, RecursionError):
        raise catalog.Refusal("could not verify the existing Recovery metadata") from None
    return {"paired": "metadata-matched", "system": "volume-present", "native": native,
            "owner_login": "untested"}


def instructions(status):
    lines = ["Aurora Fedora secondary installation", "",
             "Keep the original startup installation and both Apple Recovery paths.",
             "The original startup installation owns the boot loader and Apple policy.",
             "Select the original entry to return to the original Linux system.",
             "For Apple Recovery, shut down and hold the power button for startup options.",
             "Use the paired Recovery of the original installation.",
             "Verify the owner login there before relying on it for recovery.",
             "Do not erase, re-enroll or change the original boot policy from this copy.", ""]
    if status["native"] == "owner-records-present":
        lines.append("Linux checked the System account record and required Preboot files.")
    elif status["native"] == "legacy-startup":
        lines.append("Legacy startup detected. Fedora stages a template only.")
        lines.append("Native Aurora Recovery still requires the supported Apple installer.")
    else:
        lines.append("Check the original Aurora Recovery account in paired Recovery.")
    lines += ["Owner login, the Data account record and agreement between Data and Preboot tokens are untested.",
              "The signed distribution supplied a Recovery template on Fedora's EFI partition.",
              "The template does not authorize another startup volume or a second SEP identity.",
              "Unlock the new encrypted Fedora system using its own passphrase.",
              "Keep its separate recovery key away from this computer."]
    return ("\n".join(lines) + "\n").encode()
