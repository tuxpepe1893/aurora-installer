# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Model firmware for a private Aurora installer, never a donor ESP copy.

The Apple feed is advisory. Select from the installer qualification pins,
verify the exact erase identity and use only its IPSW. Per-unit calibration,
startup personalization and signed-boot enrollment stay on the target.
"""
import contextlib
from dataclasses import dataclass, replace
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import struct
import sys
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "macOS/scripts"
RESOURCES = ROOT / "macOS/Sources/AuroraFirmware/Resources"
_paths = sys.path[:]
try:
    sys.path[:0] = [str(ROOT), str(ROOT / "tools/wifi-firmware")]
    from asahi_firmware import aea_ro, apfs_ro, display_cal, ipsw, isp, prores
    from asahi_firmware.core import FWFile, FWPackage
    from asahi_firmware.kernel import KernelFWCollection
    from asahi_firmware.multitouch import MultitouchFWCollection
    from asahi_firmware.wifi import WiFiFWCollection
    import aurora_wifi_firmware as radio
finally:
    sys.path[:] = _paths


MIB = 1 << 20
CONTROLLER = "asmedia/asm2214a-apple.bin"
PRODUCTS = {"macbookair10,1": "j313", "mac16,13": "j715"}
BOARD_IDS = {"j313": 0x26, "j715": 0x2e}
VERSION = re.compile(r"[0-9]{1,2}\.[0-9]{1,2}(?:\.[0-9]{1,2})?")
BUILD = re.compile(r"[0-9]{2}[A-Z][0-9]{1,5}")
APPLE = re.compile(r"https://updates\.cdn-apple\.com/[A-Za-z0-9_/-]+/UniversalMac_"
                   r"([0-9.]+)_([0-9A-Z]+)_Restore\.ipsw")


class FirmwareError(Exception):
    """No complete, verified per-model bundle can be staged."""


def _require(ok, reason):
    if not ok:
        raise FirmwareError(reason)


def _sha(data):
    return hashlib.sha256(data).hexdigest()


def _one(items, what):
    found = list(items)
    _require(len(found) == 1, f"expected exactly one {what}")
    return found[0]


def target_board(model=None):
    """Only use the primary DT compatible when the caller requests this host."""
    if model is None:
        model = radio.mac_board()
    _require(type(model) is str and model.isascii(), "select an Apple Silicon target board")
    name = PRODUCTS.get(model.lower(), model.lower())
    name = name.removeprefix("apple,").removesuffix("ap")
    _require(re.fullmatch(r"[jk][0-9]{3,4}[a-z]{0,2}", name), "invalid target board")
    return name


@dataclass(frozen=True)
class Selection:
    board: str
    chip: int
    version: str
    build: str
    url: str
    manifest_sha256: str
    source_bytes: int
    board_id: int | None
    experimental: bool
    distributions: tuple
    feed_status: str = "unavailable"
    latest_version: str | None = None
    latest_build: str | None = None
    warnings: tuple = ()


def _version(value):
    parts = tuple(map(int, value.split(".")))
    return parts + (0,) * (3 - len(parts))


def _apple(version, build, url):
    match = APPLE.fullmatch(url)
    return (VERSION.fullmatch(version) and BUILD.fullmatch(build) and match
            and match.groups() == (version, build) and "//" not in url[8:])


def _qualified(board):
    policy = json.loads((SCRIPTS / "firmware-qualification.json").read_bytes())
    inventory = json.loads((SCRIPTS / "restore-image-firmware.json").read_bytes())
    _require(policy["schema_version"] == inventory["schema"] == 1
             and inventory["kind"] == "aurora-restore-image-firmware", "unknown firmware inventory")
    rows = [(build, row) for build, row in policy["pins"].items()
            if board in row["boards"] or board in row.get("experimental_boards", {})]
    _require(rows, f"no pinned restore image for {board}")
    latest = max(_version(row["version"]) for _, row in rows)
    build, row = _one(((build, row) for build, row in rows if _version(row["version"]) == latest),
                      "newest pinned restore image")
    version, url, size = row["version"], row["source_url"], row["source_bytes"]
    digest = row["manifest_sha256"].removeprefix("sha256:")
    _require(_apple(version, build, url) and (version, build, url) in ipsw.catalog()
             and type(size) is int and 0 < size <= 64 << 30
             and re.fullmatch("[0-9a-f]{64}", digest), "unrecognized restore source")
    image = _one((i for i in inventory["images"] if i["build"] == build and i["url"] == url),
                 "matching restore inventory")
    _require(image["manifest_sha256"] == digest and board in image["identities"],
             "restore inventory and qualification disagree")
    chip = int(image["identities"][board]["chip_id"], 16)
    experimental = board in row.get("experimental_boards", {})
    board_id = BOARD_IDS.get(board)
    if experimental:
        identity = row["experimental_boards"][board]["manifest_identity"]
        _require(board not in row["boards"] and identity["device_class"] == board + "ap"
                 and int(identity["chip_id"], 16) == chip
                 and (board_id is None or int(identity["board_id"], 16) == board_id),
                 "experimental identity mismatch")
        board_id = int(identity["board_id"], 16)
    distributions = tuple(row["boards"].get(board, {}).get("distributions", ()))
    return Selection(board, chip, version, build, url, digest, size, board_id, experimental,
                     distributions)


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        raise FirmwareError("unexpected redirect from Apple")


def _advisory(selected, opener):
    warnings = []
    if selected.experimental:
        warnings.append(f"{selected.board} is experimental for {selected.build}.")
    elif "fedora" not in selected.distributions:
        warnings.append(f"No Fedora qualification recorded for {selected.board} on {selected.build}.")
    try:
        offered = {row for row in ipsw.feed(fetch=opener) if _apple(*row)}
    except (TypeError, ValueError, AttributeError):
        offered = set()
    status, version, build = "unavailable", None, None
    if not offered:
        warnings.append("Apple feed unavailable or unrecognized. Latest release unknown.")
    else:
        version, build, _ = max(offered, key=lambda row: (_version(row[0]), row[1]))
        if _version(version) > _version(selected.version):
            status = "newer-unqualified"
            warnings.append(f"Apple lists {version} ({build}). No matching Aurora pin for this board.")
        elif (selected.version, selected.build, selected.url) not in offered:
            status = "not-listed"
            warnings.append("Apple's current feed does not list this pinned image.")
        else:
            status = "listed"
    return replace(selected, feed_status=status, latest_version=version,
                   latest_build=build, warnings=tuple(warnings))


class _Stream:
    """Seekable bounded view for the standard library ZIP64 and AEA readers."""

    def __init__(self, ranges):
        self.ranges = ranges
        self.size = ranges.size
        self.pos = 0

    def seekable(self):
        return True

    def tell(self):
        return self.pos

    def seek(self, offset, whence=0):
        pos = (0, self.pos, self.size)[whence] + offset
        _require(0 <= pos <= self.size, "IPSW offset outside image")
        self.pos = pos
        return pos

    def get(self, offset, count):
        _require(0 < count <= 64 * MIB and self.ranges.fetched + count <= 256 * MIB,
                 "IPSW range budget exceeded")
        return self.ranges.get(offset, count)

    def read(self, size=-1):
        left = self.size - self.pos
        n = left if size < 0 else min(size, left)
        if not n:
            return b""
        data = self.get(self.pos, n)
        self.pos += len(data)
        return data


def _member(z, path):
    info = z.getinfo(path)
    _require(info.orig_filename == path and not info.flag_bits & 1
             and info.compress_type in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
             and 0 < max(info.file_size, info.compress_size) <= 64 * MIB,
             "unsupported IPSW member")
    with z.open(info) as src:
        data = src.read(info.file_size + 1)
    _require(len(data) == info.file_size, "truncated IPSW member")
    return data


def _identity(selected, raw):
    _require(_sha(raw) == selected.manifest_sha256, "BuildManifest SHA-256 mismatch")
    return _parts(selected, plistlib.loads(raw))


def _parts(selected, manifest):
    _require(manifest["ProductBuildVersion"] == selected.build
             and manifest["ProductVersion"] == selected.version, "IPSW version mismatch")
    identity = _one((i for i in manifest["BuildIdentities"]
                     if i["Info"].get("DeviceClass") == selected.board + "ap"
                     and i["Info"].get("Variant") == "macOS Customer"
                     and i["Info"].get("RestoreBehavior") == "Erase"), "target restore identity")
    _require(int(identity["ApChipID"], 16) == selected.chip
             and (selected.board_id is None or int(identity["ApBoardID"], 16) == selected.board_id),
             "IPSW chip or board mismatch")
    parts = identity["Manifest"]
    _require(parts["KernelCache"]["Info"]["Path"].startswith("kernelcache.")
             and ipsw.os_member(manifest, selected.board) == parts["OS"]["Info"]["Path"],
             "inconsistent restore components")
    return parts


@contextlib.contextmanager
def _zip(url, size):
    opener = urllib.request.build_opener(_NoRedirect()).open
    with aea_ro.Ranges(url, size=size, opener=opener) as ranges:
        stream = _Stream(ranges)
        with zipfile.ZipFile(stream) as z:
            _require(len(z.infolist()) == len(set(z.namelist())), "ambiguous IPSW member")
            yield z, stream


@contextlib.contextmanager
def _archive(selected):
    with _zip(selected.url, selected.source_bytes) as (z, stream):
        yield z, stream, _identity(selected, _member(z, "BuildManifest.plist"))


def resolve(model=None):
    """Resolve the latest admitted stable Apple IPSW and verify its target manifest."""
    try:
        selected = _qualified(target_board(model))
        with _archive(selected):
            pass
        return _advisory(selected, urllib.request.build_opener(_NoRedirect()).open)
    except FirmwareError:
        raise
    except Exception as exc:
        raise FirmwareError(f"cannot verify Apple restore metadata ({type(exc).__name__})") from None


@dataclass(frozen=True)
class Latest:
    """Advisory evidence only. Never pass this record to an installation."""

    board: str
    status: str
    reason: str
    version: str | None = None
    build: str | None = None
    url: str | None = None
    source_bytes: int | None = None
    manifest_sha256: str | None = None
    deployable: bool = False


def _product_record(board, opener):
    product = _one((name for name, code in PRODUCTS.items() if code == board), "Apple product")
    request = urllib.request.Request(ipsw.MESU, headers={"User-Agent": aea_ro.UA})
    with opener(request, timeout=30) as response:
        data = response.read(ipsw.MAX_FEED + 1)
    _require(len(data) <= ipsw.MAX_FEED, "oversized Apple feed")
    images = set()
    for group in plistlib.loads(data)["MobileDeviceSoftwareVersionsByVersion"].values():
        for name, builds in group["MobileDeviceSoftwareVersions"].items():
            if name.lower() != product:
                continue
            for build, row in builds.items():
                restore = row.get("Restore")
                if not restore or build == "Unknown":
                    continue
                url, version = restore["FirmwareURL"], restore["ProductVersion"]
                if (_apple(version, build, url) and restore.get("BuildVersion") == build
                        and re.fullmatch("[0-9A-Fa-f]{40}", restore.get("FirmwareSHA1", ""))):
                    images.add((version, build, url, restore["FirmwareSHA1"].lower()))
    _require(images, "no stable Apple product release")
    newest = max(_version(row[0]) for row in images)
    return _one((row for row in images if _version(row[0]) == newest), "latest Apple release")


def _product_release(board, opener):
    return _product_record(board, opener)[:3]


def inspect_latest(model=None):
    """Inspect Apple's product-specific offer without granting boot eligibility.

    MESU's whole-file checksum cannot authenticate a small subset of the IPSW.
    Report the observed manifest hash separately from independently pinned trust.
    """
    board = target_board(model)
    if board not in PRODUCTS.values():
        return Latest(board, "unsupported-target", "No independent Apple product mapping.")
    opener = urllib.request.build_opener(_NoRedirect()).open
    try:
        version, build, url = _product_release(board, opener)
    except Exception:
        return Latest(board, "feed-unavailable", "No unique stable Apple product offer.")
    result = Latest(board, "unavailable", "Cannot read Apple's restore metadata.", version, build, url)
    try:
        pinned = _qualified(board)
        with opener(urllib.request.Request(url, method="HEAD"), timeout=30) as response:
            size = int(response.headers["Content-Length"])
            _require(response.status == 200 and 0 < size <= 64 << 30, "invalid Apple restore size")
        with _zip(url, size) as (z, _):
            raw = _member(z, "BuildManifest.plist")
        result = replace(result, source_bytes=size, manifest_sha256=_sha(raw))
    except Exception:
        return result
    try:
        # This verifies only the offered identity. It does not admit a new pin.
        offered = replace(pinned, version=version, build=build, url=url, source_bytes=size)
        manifest = plistlib.loads(raw)
        _require(any(PRODUCTS.get(name.lower()) == board
                     for name in manifest["SupportedProductTypes"]), "missing Apple product")
        parts = _parts(offered, manifest)
        for key in ("OS", "KernelCache", "Multitouch"):
            if key in parts:
                _require(type(parts[key]["Digest"]) is bytes and len(parts[key]["Digest"]) == 48,
                         "missing component digest")
    except Exception:
        return replace(result, status="identity-mismatch",
                       reason="The release does not prove the requested production restore identity.")
    try:
        recipe = _recipe(offered, "radio-firmware")
        _require(recipe and recipe[1]["system_image"]["member"] == parts["OS"]["Info"]["Path"],
                 "no matching radio recipe")
    except Exception:
        return replace(result, status="recipe-unavailable",
                       reason="No matching Aurora radio recipe. A feed checksum alone cannot admit an IPSW.")
    if offered != pinned or result.manifest_sha256 != pinned.manifest_sha256:
        return replace(result, status="untrusted-manifest",
                       reason="No matching independent size and BuildManifest pins.")
    return replace(result, status="qualified", reason="Matches the approved input. Use resolve for staging.")


def _component(z, entry):
    path = entry["Info"]["Path"]
    data = _member(z, path)
    _require(entry["Digest"] == hashlib.sha384(data).digest(), "component digest mismatch")
    return data


def _recipe(selected, group):
    root = RESOURCES / group
    index = json.loads((root / "index.json").read_bytes())
    _require(index["schema"] == 1 and index["kind"] == f"aurora-{group}-restore-images",
             "unknown range inventory")
    matches = [i for i in index["images"] if i["build"] == selected.build
               and i["url"] == selected.url and i["size_bytes"] == selected.source_bytes]
    if not matches:
        return None
    image = _one(matches, "range recipe inventory")
    name = image["boards"].get(selected.board + "ap")
    if name is None:
        return None
    _require(re.fullmatch("[a-z][a-z0-9]{0,31}", name), "invalid recipe name")
    raw = (root / f"{selected.build}-{name}.json").read_bytes()
    _require(_sha(raw) == image["recipes"][name], "range recipe digest mismatch")
    recipe = json.loads(raw)
    _require(recipe["schema"] == 1 and recipe["source"] ==
             {key: image[key] for key in ("sha256", "url", "size_bytes")},
             "range recipe from a different image")
    return name, recipe


def _system(z, stream, parts, recipe):
    system = recipe["system_image"]
    name = system["member"]
    _require(name == parts["OS"]["Info"]["Path"] and name.endswith(".aea"),
             "wrong system member for the target")
    info = z.getinfo(name)
    header = recipe["zip_header"]
    offset = recipe["member_offset"]
    _require(info.compress_type == zipfile.ZIP_STORED and not info.flag_bits & 1
             and info.file_size == info.compress_size == system["size_bytes"]
             and info.header_offset == header["offset"] and 0 < header["size"] <= 65536
             and offset == header["offset"] + header["size"]
             and offset + info.file_size <= stream.size, "system image layout mismatch")
    _require(_sha(stream.get(header["offset"], header["size"])) == header["sha256"],
             "system ZIP header mismatch")
    source = aea_ro.Slice(stream, offset, info.file_size)
    prefix = recipe["prefix"]
    _require(prefix["offset"] == 0 and 0 < prefix["size"] <= MIB
             and _sha(source.get(0, prefix["size"])) == prefix["sha256"],
             "system image prefix mismatch")
    # The existing AEA reader authenticates the full chain of cluster headers,
    # each segment and each decoded digest. Never fetch the entire OS member.
    archive = aea_ro.Archive(source)
    _require(archive.size == system["decoded"]["size_bytes"], "wrong decoded image size")
    return archive


class _RecipeAttributes:
    """The APFS decoder gets only verified bytes. It cannot look up other inodes."""

    @staticmethod
    def _xattr_data(flags, data):
        _require(flags == apfs_ro.XATTR_DATA_EMBEDDED, "unexpected external attribute")
        return data


def _file(archive, entry):
    _require(entry["transform"] == "identity" and entry["source"] == entry["name"]
             and 0 < entry["size"] <= 32 * MIB and 1 <= len(entry["storage"]) <= 2,
             "unsupported firmware file recipe")
    blocks = []
    for part in entry["storage"]:
        _require(0 < part["size"] <= 32 * MIB and 1 <= len(part["spans"]) <= 1024,
                 "invalid firmware extent list")
        buf = bytearray()
        for span in part["spans"]:
            start, count = span["offset"], span["size"]
            _require(0 <= start and 0 < count <= part["size"] - len(buf)
                     and start + count <= archive.size, "firmware extent outside image")
            buf.extend(archive.pread(count, start))
        _require(len(buf) == part["size"] and _sha(buf) == part["sha256"],
                 "firmware storage digest mismatch")
        blocks.append(bytes(buf))
    if entry["compressed"]:
        _require(len(blocks[0]) >= 16 and struct.unpack_from("<Q", blocks[0], 8)[0] == entry["size"],
                 "invalid firmware compression header")
        attrs = dict(zip(("com.apple.decmpfs", "com.apple.ResourceFork"),
                         [(apfs_ro.XATTR_DATA_EMBEDDED, b) for b in blocks]))
        data = bytes(apfs_ro.Volume._decmpfs(_RecipeAttributes(), 0, attrs))
    else:
        data = _one(blocks, "uncompressed firmware body")
    _require(len(data) == entry["size"] and _sha(data) == entry["raw_sha256"] == entry["sha256"],
             "firmware file digest mismatch")
    return data


def _system_files(selected, z, stream, parts, scratch, recipes):
    wifi = recipes["radio-firmware"]
    _require(wifi, "target lacks a pinned Broadcom Wi-Fi recipe")
    board, recipe = wifi
    archive = _system(z, stream, parts, recipe)
    radio_dir = scratch / "wifi"
    for item in recipe["files"]:
        relative = item["name"].removeprefix(radio.WIFI + "/")
        _require(relative != item["name"] and re.fullmatch(r"[A-Za-z0-9_-]+/[A-Za-z0-9._-]+"
                 r"|[A-Za-z0-9._-]+", relative) and re.match(rf"(P-)?{board}[-_.]", Path(relative).name),
                 "unexpected Wi-Fi input for this board")
        path = radio_dir / relative
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with path.open("xb") as out:
            out.write(_file(archive, item))
    files = dict(WiFiFWCollection(str(radio_dir)).files())
    chips = radio.board_chips(files, board)
    _require(chips and not radio.missing_for_board(files, board, chips),
             "incomplete Wi-Fi firmware for this board")
    for key, value in files.items():
        _require(re.fullmatch(rf"brcm/brcmfmac[0-9]+[a-z][0-9]-pcie\.apple,{board}[-.][\w.-]+",
                              key, re.ASCII), "unexpected converted Wi-Fi name")
        yield key, value
    for group in ("isp-ane", "display-calibration"):
        extra = recipes.get(group)
        if not extra:
            continue
        model, other = extra
        _require(other["system_image"] == recipe["system_image"] and other["files"],
                 "firmware recipes disagree about the system image")
        for item in other["files"]:
            data = _file(archive, item)
            if group == "isp-ane":
                _require(item["name"] == f"System/Library/Isp/afpp/{model}/ispane.afpp",
                         "camera network for a different model")
                key = isp.isp_ane_firmware_name(selected.board)
            else:
                name = Path(item["name"]).name
                _require(item["name"] == f"System/Library/Display/{model.upper()}/{name}"
                         and display_cal.FILE_NAME_RE.fullmatch(name) and name.endswith(".bin")
                         and data.startswith(display_cal.LCDA_MAGIC), "invalid display table")
                key = display_cal.table_filename(selected.board, name)
            yield key, FWFile(key, data)


def _collect(selected, z, stream, parts, scratch, recipes):
    # Passing chip explicitly prevents a cross-target creator from collecting
    # rows for its own SoC. Never run collectors which inspect local FactoryData.
    kernel = scratch / "kernelcache"
    kernel.write_bytes(_component(z, parts["KernelCache"]))
    yield from KernelFWCollection(str(kernel), chip=selected.chip).files()
    if "Multitouch" in parts:
        info = parts["Multitouch"]["Info"]
        _require(info.get("IsFUDFirmware") is True and not info.get("IsLoadedByiBoot")
                 and not info.get("IsLoadedByiBootStage1"), "invalid multitouch component")
        root = scratch / "fud_firmware"
        machine = root / selected.board
        machine.mkdir(parents=True)
        (machine / "Multitouch.im4p").write_bytes(_component(z, parts["Multitouch"]))
        files = MultitouchFWCollection(str(root)).files()
        _require(files, "no multitouch firmware for this target")
        yield from files
    if "Ap,DisplayVendorCalibration" in parts:
        key = display_cal.dven_filename(selected.board)
        raw = _component(z, parts["Ap,DisplayVendorCalibration"])
        yield key, FWFile(key, display_cal.extract_dven(raw))
    yield from _system_files(selected, z, stream, parts, scratch, recipes)


def validate_selection(selected):
    """Require a matching repository pin, including at media-binding time."""
    _require(type(selected) is Selection, "missing firmware selection")
    pinned = _qualified(target_board(selected.board))
    _require(replace(selected, feed_status="unavailable", latest_version=None,
                     latest_build=None, warnings=()) == pinned, "firmware selection changed")
    return selected


def _verify(package, pin):
    radio.check_vendorfw(package, pin)
    entries = radio.parse_manifest((package / "manifest.txt").read_text("ascii"))
    controller = (package / "u-boot" / CONTROLLER).read_bytes()
    _require(len(controller) == 0x18000 and entries.get(CONTROLLER) == _sha(controller),
             "U-Boot controller image mismatch")
    return entries


def check_local(selected, vendorfw, pin):
    """Verify *in place* only. Never export any member or accept a donor's pin."""
    try:
        validate_selection(selected)
        _require(target_board() == selected.board and
                 _version(radio.os_fw_version() or "0.0") == _version(selected.version),
                 "current target or stub version does not match")
        path = Path(vendorfw)
        _require(re.fullmatch("sha256:[0-9a-f]{64}", pin or ""), "missing trusted local CPIO pin")
        for name in ("firmware.cpio", "firmware.tar", "manifest.txt", "u-boot/" + CONTROLLER):
            st = (path / name).lstat()
            _require(stat.S_ISREG(st.st_mode) and 0 < st.st_size <= 512 * MIB,
                     "missing or unsafe local firmware package")
        entries = _verify(path, pin)
        wifi = _recipe(selected, "radio-firmware")
        _require(wifi and radio.board_chips(entries, wifi[0]), "local Wi-Fi board mismatch")
        return {"board": selected.board, "in_place_only": True, "cpio_sha256": pin[7:]}
    except FirmwareError:
        raise
    except Exception:
        raise FirmwareError("cannot verify the local signed firmware package") from None


def _package(scratch, items):
    files = {}
    for key, value in items:
        _require(key not in files and value.data and value.sha == _sha(value.data),
                 "invalid or duplicate firmware output")
        files[key] = value
    _require(CONTROLLER in files and len(files[CONTROLLER].data) == 0x18000,
             "missing ASMedia controller firmware")
    package = scratch / "vendorfw"
    package.mkdir(mode=0o700)
    with FWPackage(package) as writer:
        writer.add_files(sorted(files.items()))
    digests = {name: _sha((package / name).read_bytes())
               for name in ("firmware.cpio", "firmware.tar", "manifest.txt", "u-boot/" + CONTROLLER)}
    entries = _verify(package, "sha256:" + digests["firmware.cpio"])
    _require(entries == {k: v.sha for k, v in files.items()}, "firmware inventory mismatch")
    return package, digests, entries


def extract(selected, dest):
    """Publish a new dest/vendorfw privately, only after the full package agrees."""
    try:
        validate_selection(selected)
        directory = Path(dest)
        directory.mkdir(mode=0o700, exist_ok=True)
        st = directory.lstat()
        _require(stat.S_ISDIR(st.st_mode) and st.st_uid == os.geteuid() and not st.st_mode & 0o022,
                 "use a private staging directory")
        final = directory / "vendorfw"
        _require(not os.path.lexists(final), "vendorfw already exists")
        with tempfile.TemporaryDirectory(dir=directory) as tmp, _archive(selected) as (z, stream, parts):
            scratch = Path(tmp)
            recipes = {group: _recipe(selected, group)
                       for group in ("radio-firmware", "isp-ane", "display-calibration")}
            _require(recipes["radio-firmware"], "target lacks a pinned Broadcom Wi-Fi recipe")
            items = _collect(selected, z, stream, parts, scratch, recipes)
            package, digests, entries = _package(scratch, items)
            _require(not os.path.lexists(final), "vendorfw already exists")
            package.rename(final)
        return {"board": selected.board, "version": selected.version, "build": selected.build,
                "source": "apple-ipsw", "files": len(entries), "sha256": digests,
                "cpio_sha256": digests["firmware.cpio"],
                "trackpad": f"apple/tpmtfw-{selected.board}.bin" in entries,
                "prores": prores.name_for(selected.chip) in entries,
                "isp_ane": isp.isp_ane_firmware_name(selected.board) in entries,
                "target_only": ["factory calibration", "speaker protection", "Bluetooth",
                                "camera setfiles", "startup policy and signed firmware enrollment"]}
    except FirmwareError:
        raise
    except Exception as exc:
        raise FirmwareError(f"cannot stage verified firmware ({type(exc).__name__})") from None
