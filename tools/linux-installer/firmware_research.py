# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Inspect one complete local IPSW for private firmware research on Linux.

Use Aurora's native release recipe generators, but neither their sidecar
hashes nor their cache. The independent HTTPS range observation and Apple's
product feed provide provenance, not a release signature or hardware approval.
Results go outside the installer's vendorfw layout and are never a Selection.
"""
from concurrent.futures import ThreadPoolExecutor
import contextlib
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import sys
import tempfile
import urllib.request
import zipfile

import firmware as fw
from firmware import _require

_paths = sys.path[:]
try:
    sys.path[:0] = [str(fw.ROOT), str(fw.SCRIPTS)]
    from asahi_firmware import adt, img4, udif_ro
    from asahi_firmware.bluetooth import BluetoothFWCollection
    import display_calibration_recipes as display
    import isp_ane_recipes as isp
    import radio_firmware_recipes as radio
    import speaker_tuning_recipes as common
finally:
    sys.path[:] = _paths


CHUNK = 8 << 20


def _hash(get, size, other=None):
    _require(0 < size <= 64 << 30, "unsupported firmware image size")
    digest = hashlib.sha256()
    for offset in range(0, size, CHUNK):
        count = min(size - offset, CHUNK)
        data = get(offset, count)
        _require(len(data) == count, "short firmware image read")
        digest.update(data)
        if other is not None:
            other.update(data)
    return digest.hexdigest()


def _offer(board):
    observed = fw.inspect_latest(board)
    _require(observed.status in ("recipe-unavailable", "untrusted-manifest", "qualified"),
             observed.reason)
    opener = urllib.request.build_opener(fw._NoRedirect()).open
    version, build, url, checksum = fw._product_record(board, opener)
    _require((version, build, url) == (observed.version, observed.build, observed.url)
             and observed.board == board and 0 < observed.source_bytes <= 32 << 30,
             "latest Apple product changed or exceeds the research limit")
    # Only the board and chip come from the admitted catalog. This temporary
    # identity must never carry the qualified distributions or eligibility.
    pinned = fw._qualified(board)
    selection = fw.Selection(board, pinned.chip, version, build, url, observed.manifest_sha256,
                             observed.source_bytes, fw.BOARD_IDS[board], True, ())
    return selection, checksum


def _fingerprint(fd):
    st = os.fstat(fd)
    _require(stat.S_ISREG(st.st_mode), "provide a regular local IPSW")
    return st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns


def _product_identity(selected, raw):
    parts = fw._identity(selected, raw)
    manifest = plistlib.loads(raw)
    identity = fw._one((row for row in manifest["BuildIdentities"]
                        if row.get("Manifest") == parts), "production identity")
    info = identity["Info"]
    variants = info["VariantContents"]
    _require(any(fw.PRODUCTS.get(name.lower()) == selected.board
                 for name in manifest["SupportedProductTypes"])
             and int(identity["ApSecurityDomain"], 16) == 1
             and info["BuildNumber"] == selected.build
             and variants["OS"] == "Production"
             and (selected.build != "22G74" or variants["BaseSystem"] == "Production")
             and variants["Firmware"] == variants["InstalledKernelCache"] == "macOSProduction",
             "unexpected Apple production identity")
    return parts


def _wifi_module(z, parts, selected):
    _, raw = img4.img4p_extract(fw._component(z, parts["DeviceTree"]))
    module = fw._one((node.properties["module-instance"].split(b"\0", 1)[0].decode("ascii")
                      for node in adt.parse(raw).walk()
                      if node.name == "wlan" and "module-instance" in node.properties), "Wi-Fi module")
    reference = fw._recipe(fw._qualified(selected.board), "radio-firmware")
    _require(reference and module == reference[0], "unrecognized Wi-Fi board for this Mac")
    return module


def _verify_source(fd, selected, checksum):
    _require(os.fstat(fd).st_size == selected.source_bytes, "IPSW length differs from Apple")
    # This is the legacy whole-file checksum in MESU. Do not promote it to a
    # trust anchor. Compare the manifest separately with a fresh Apple range.
    feed = hashlib.sha1(usedforsecurity=False)
    digest = _hash(common.LocalSlice(fd, 0, selected.source_bytes).get, selected.source_bytes, feed)
    _require(feed.hexdigest() == checksum, "Apple product checksum mismatch")
    with zipfile.ZipFile(f"/proc/self/fd/{fd}") as z:
        _require(len(z.infolist()) == len(set(z.namelist())), "ambiguous IPSW member")
        parts = _product_identity(selected, fw._member(z, "BuildManifest.plist"))
        module = _wifi_module(z, parts, selected)
        os_part = parts["OS"]
        name = os_part["Info"]["Path"]
        info = z.getinfo(name)
        _require(name.endswith(".dmg.aea") and info.orig_filename == name
                 and not info.flag_bits & 1 and info.compress_type == zipfile.ZIP_STORED
                 and info.file_size == info.compress_size < selected.source_bytes,
                 "unexpected System member")
        _require(os_part["Info"]["HashMethod"] == "sha2-384"
                 and os_part["Trusted"] is True and len(os_part["Digest"]) == 48,
                 "unsupported System digest")
        with z.open(info) as src:
            member_digest = _hash(lambda offset, count: src.read(count), info.file_size)
    return parts, module, {"sha256": digest, "size_bytes": selected.source_bytes,
                           "member_sha256": member_digest}


@contextlib.contextmanager
def _open_image(fd, selected):
    # Anchor all readers to the same file even if the caller renames it.
    image = radio.RadioImage.__new__(radio.RadioImage)
    try:
        image.__init__(fw.apfs_ro, fw.aea_ro, f"/proc/self/fd/{fd}", selected.url, selected.build)
        yield image
    finally:
        if hasattr(image, "zip"):
            image.zip.close()
        if hasattr(image, "fd"):
            os.close(image.fd)


_BT_NAME = re.compile(r"BCM4378B1_[A-Za-z0-9_.-]+_PCIE_macOS_Shikoku_OS_"
                      r"(MUR|USI)_[A-Za-z0-9_.-]+\.(bin|ptb)")
_BT_FILES = {f"brcm/brcmbt4378b1-apple,shikoku-{v}.{ext}"
             for v in ("u", "m") for ext in ("bin", "ptb")}


def _bluetooth_inputs(vol):
    path = fw.radio.BLUETOOTH
    matches = {}
    for name, (ino, kind) in sorted(vol.children(vol.resolve(path)[0]).items()):
        hit = _BT_NAME.fullmatch(name)
        if not hit:
            continue
        _require(kind == 8 and hit.groups() not in matches, "ambiguous Broadcom Bluetooth input")
        matches[hit.groups()] = (name, ino)
    _require(len(matches) == 4, "missing Shikoku Bluetooth vendor pair")
    return list(matches.values())


def _bluetooth(items, scratch):
    folder = scratch / "bluetooth"
    folder.mkdir(mode=0o700)
    for name, value in items:
        _require(_BT_NAME.fullmatch(name) and 0 < len(value) <= 16 << 20,
                 "invalid Bluetooth input")
        with (folder / name).open("xb") as output:
            output.write(value)
    files = dict(BluetoothFWCollection(str(folder)).files())
    _require(files.keys() == _BT_FILES, "unexpected J313 Bluetooth output")
    yield from files.items()


def _bt_recipe(image, identity):
    files = []
    for name, ino in _bluetooth_inputs(image.vol):
        path = f"{fw.radio.BLUETOOTH}/{name}"
        files.append(image.file_record(path, path, ino)[0])
    image.recipe_files = lambda _: files
    return image.recipe("shikoku", identity)


def _decoded_hash(archive, expected):
    # In AEA restore images the Apple OS digest covers the decoded System
    # bytes. The independent recipe identity also covers the stored ZIP member.
    digest = hashlib.sha384()
    measured = _hash(lambda off, n: archive.pread(n, off), archive.size, digest)
    _require(digest.digest() == expected, "decoded System differs from BuildManifest")
    return measured


def _recipes(image, selected, module, identity, expected):
    path = "System/Library/CoreServices/SystemVersion.plist"
    version = plistlib.loads(image.vol.read_file(image.vol.resolve(path)[0]))
    _require(version["ProductVersion"] == selected.version
             and version["ProductBuildVersion"] == selected.build, "wrong decoded macOS version")
    identity["decoded_sha256"] = _decoded_hash(image.archive, expected)
    device = selected.board + "ap"
    docs = {"radio-firmware": (module, image.radio_recipe(module, identity))}
    if selected.board == "j313":
        _require(module == "shikoku", "unexpected M1 Air radio")
        docs["bluetooth"] = module, _bt_recipe(image, identity)
    camera = isp.isp_ane_boards(image).get(device)
    if camera:
        _require(camera == selected.board, "wrong camera model")
        docs["isp-ane"] = camera, isp.board_recipe(image, camera, identity)
    boards, names = display.display_boards(image)
    if device in boards:
        key = boards[device]
        docs["display-calibration"] = key, display.target_recipe(image, names[key], identity)
    for group in ("isp-ane", "display-calibration"):
        previous = fw._recipe(fw._qualified(selected.board), group)
        _require(not previous or group in docs, f"missing previously available {group} firmware")
    return docs


def _stage(fd, selected, checksum, scratch, output, downloaded_sha256):
    before = _fingerprint(fd)
    parts, module, identity = _verify_source(fd, selected, checksum)
    _require(downloaded_sha256 is None or downloaded_sha256 == identity["sha256"],
             "IPSW changed between download and readback")
    with _open_image(fd, selected) as image:
        _require(image.member == parts["OS"]["Info"]["Path"], "unexpected System image")
        recipes = _recipes(image, selected, module, identity, parts["OS"]["Digest"])
        source = common.LocalSlice(fd, 0, selected.source_bytes)
        items = list(fw._collect(selected, image.zip, source, parts, scratch, recipes))
        if "bluetooth" in recipes:
            record = recipes["bluetooth"][1]
            inputs = ((entry["name"].removeprefix(fw.radio.BLUETOOTH + "/"),
                       fw._file(image.archive, entry)) for entry in record["files"])
            items.extend(_bluetooth(inputs, scratch))
        package, digests, entries = fw._package(scratch, items)
    _require(_fingerprint(fd) == before, "local IPSW changed during inspection")
    output.mkdir(mode=0o700)
    indices = {}
    for group, (name, doc) in recipes.items():
        path = Path("recipes", group, f"{selected.build}-{name}.json")
        (output / path.parent).mkdir(mode=0o700, parents=True)
        encoded = common.encode(doc)
        (output / path).write_bytes(encoded)
        indices[str(path)] = fw._sha(encoded)
    package.rename(output / "model-only")
    result = {"schema": 1, "board": selected.board, "version": selected.version,
              "build": selected.build, "url": selected.url, "apple_sha1": checksum,
              "manifest_sha256": selected.manifest_sha256, "measurements": identity,
              "recipes": indices, "sha256": digests, "files": entries,
              "deployable": False, "status": "research-only",
              "reason": "Local measurements only. No release admission or live installation."}
    (output / "report.json").write_bytes(common.encode(result, pretty=True))
    return result


def _private(model, dest):
    _require(os.getuid() == os.geteuid() != 0 and model is not None,
             "use an unprivileged account and an explicit model")
    directory = Path(dest)
    st = directory.lstat()
    _require(stat.S_ISDIR(st.st_mode) and st.st_uid == os.getuid() and not st.st_mode & 0o077,
             "use an existing private destination directory")
    board = fw.target_board(model)
    _require(board in fw.BOARD_IDS, "unsupported Apple product")
    return board, directory


def _publish_measurement(fd, directory, selected, checksum, downloaded_sha256=None):
    final = directory / f"research-{selected.board}-{selected.build}"
    _require(not os.path.lexists(final), "research result already exists")
    with tempfile.TemporaryDirectory(dir=directory) as tmp:
        scratch = Path(tmp)
        output = scratch / "result"
        report = _stage(fd, selected, checksum, scratch, output, downloaded_sha256)
        _require(not os.path.lexists(final), "research result already exists")
        output.rename(final)
        return report


def stage_research(model, ipsw_path, dest):
    """Inspect the current Apple image. Return a private, non-deployable report."""
    try:
        board, directory = _private(model, dest)
        _require(stat.S_ISREG(Path(ipsw_path).lstat().st_mode), "provide a regular local IPSW")
        selected, checksum = _offer(board)
        fd = os.open(ipsw_path, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            return _publish_measurement(fd, directory, selected, checksum)
        finally:
            os.close(fd)
    except fw.FirmwareError:
        raise
    except Exception as exc:
        raise fw.FirmwareError(f"cannot inspect local IPSW ({type(exc).__name__})") from None


def _space(directory, remaining):
    disk = os.statvfs(directory)
    _require(disk.f_bavail * disk.f_frsize >= remaining + (2 << 30),
             "allow room for the Apple restore image plus two GiB of working space")


def _download(selected, checksum, stream, directory):
    """Bound RAM to one batch and compare both Apple's checksum and readback."""
    _require(fw._apple(selected.version, selected.build, selected.url)
             and 0 < selected.source_bytes <= 32 << 30, "unsupported Apple product")
    opener = urllib.request.build_opener(fw._NoRedirect()).open
    feed = hashlib.sha1(usedforsecurity=False)
    digest = hashlib.sha256()
    size = selected.source_bytes
    workers = fw.aea_ro.Ranges.MAX_WORKERS
    stride = 2 * CHUNK
    with fw.aea_ro.Ranges(selected.url, size=size, timeout=120, opener=opener) as ranges:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for base in range(0, size, stride * workers):
                _space(directory, size - base)
                batch = []
                for offset in range(base, min(size, base + stride * workers), stride):
                    count = min(stride, size - offset)
                    batch.append((count, pool.submit(ranges.get, offset, count)))
                for count, job in batch:
                    part = job.result()
                    _require(len(part) == count and stream.write(part) == count, "short IPSW transfer")
                    feed.update(part)
                    digest.update(part)
    stream.flush()
    os.fsync(stream.fileno())
    _require(os.fstat(stream.fileno()).st_size == size and feed.hexdigest() == checksum,
             "downloaded IPSW differs from Apple's product feed")
    return digest.hexdigest()


def latest_download(model, output):
    """Download the exact current IPSW temporarily for non-deploying research."""
    try:
        board, directory = _private(model, output)
        selected, checksum = _offer(board)
        _require(not os.path.lexists(directory / f"research-{board}-{selected.build}"),
                 "research result already exists")
        _space(directory, selected.source_bytes)
        # The unnamed file disappears on close, including a failed verification.
        with tempfile.TemporaryFile(dir=directory) as stream:
            digest = _download(selected, checksum, stream, directory)
            _require(_offer(board) == (selected, checksum),
                     "Apple's product or restore image changed during download")
            return _publish_measurement(stream.fileno(), directory, selected, checksum, digest)
    except fw.FirmwareError:
        raise
    except Exception as exc:
        raise fw.FirmwareError(f"cannot download Apple restore image ({type(exc).__name__})") from None


class _LegacyStream(fw._Stream):
    """The older, compressed BaseSystem needs a larger, still bounded budget."""

    def get(self, offset, count):
        _require(0 < count <= 16 << 20 and self.ranges.fetched + count <= 3 << 30,
                 "legacy restore image budget exceeded")
        return self.ranges.get(offset, count)


def _legacy_source(board):
    _require(board == "j313", "the legacy test covers only MacBookAir10,1")
    inventory = json.loads((fw.SCRIPTS / "restore-image-firmware.json").read_bytes())
    _require(inventory["schema"] == 1 and inventory["kind"] == "aurora-restore-image-firmware",
             "unexpected legacy inventory")
    row = fw._one((i for i in inventory["images"] if i["build"] == "22G74"
                   and board in i["identities"]), "legacy restore image")
    url, digest = row["url"], row["manifest_sha256"]
    chip = int(row["identities"][board]["chip_id"], 16)
    _require(fw._apple("13.5", "22G74", url) and ("13.5", "22G74", url) in fw.ipsw.catalog()
             and re.fullmatch("[0-9a-f]{64}", digest) and chip == 0x8103,
             "legacy Apple source or board mismatch")
    return fw.Selection(board, chip, "13.5", "22G74", url, digest, 12_893_195_726,
                        fw.BOARD_IDS[board], True, ())


def _component_to_file(z, entry, path, limit):
    info = z.getinfo(entry["Info"]["Path"])
    _require(info.orig_filename == entry["Info"]["Path"] and not info.flag_bits & 1
             and info.compress_type in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
             and 0 < info.file_size <= limit and 0 < info.compress_size <= limit,
             "unexpected legacy component")
    digest = hashlib.sha384()
    size = 0
    with z.open(info) as src, path.open("xb") as out:
        while data := src.read(CHUNK):
            size += len(data)
            _require(size <= info.file_size and out.write(data) == len(data), "component size mismatch")
            digest.update(data)
    _require(size == info.file_size and digest.digest() == entry["Digest"],
             "legacy component differs from pinned manifest")


def _legacy_components(selected, scratch):
    opener = urllib.request.build_opener(fw._NoRedirect()).open
    with fw.aea_ro.Ranges(selected.url, size=selected.source_bytes, timeout=120,
                          opener=opener) as ranges:
        with zipfile.ZipFile(_LegacyStream(ranges)) as z:
            _require(len(z.infolist()) == len(set(z.namelist())), "ambiguous IPSW member")
            parts = _product_identity(selected, fw._member(z, "BuildManifest.plist"))
            _require(_wifi_module(z, parts, selected) == "shikoku", "unexpected M1 Air radio")
            for key, limit in (("KernelCache", 64 << 20), ("BaseSystem", 2 << 30)):
                _component_to_file(z, parts[key], scratch / key, limit)
    return {key: parts[key]["Digest"].hex() for key in ("KernelCache", "DeviceTree", "BaseSystem")}


def _legacy_wifi(vol, root, leaf):
    for _ in range(8):
        _require(re.fullmatch("[A-Za-z0-9_.-]+", leaf) and leaf not in (".", ".."),
                 "unexpected legacy radio link")
        ino, kind = vol.resolve(root + "/" + leaf)
        if kind == 8:
            return vol.read_file(ino)
        _require(kind == 10, "not a regular radio file or link")
        leaf = vol.readlink(ino)
    raise fw.FirmwareError("too many legacy radio links")


def _legacy_files(vol, scratch):
    sv = vol.resolve("System/Library/CoreServices/SystemVersion.plist")
    version = plistlib.loads(vol.read_file(sv[0]))
    _require(sv[1] == 8 and version["ProductVersion"] == "13.5"
             and version["ProductBuildVersion"] == "22G74", "unexpected BaseSystem version")
    yield from fw.KernelFWCollection(str(scratch / "KernelCache"), chip=0x8103).files()
    chip = "C-4378__s-B1"
    source = f"{fw.radio.WIFI}/{chip}"
    dest = scratch / "wifi" / chip
    dest.mkdir(mode=0o700, parents=True)
    total = 0
    for name in sorted(vol.children(vol.resolve(source)[0])):
        if not re.fullmatch(r"(P-)?shikoku[._-][A-Za-z0-9_.-]+", name):
            continue
        data = _legacy_wifi(vol, source, name)
        total += len(data)
        _require(0 < len(data) <= 32 << 20 and total <= 128 << 20, "oversized Wi-Fi inputs")
        with (dest / name).open("xb") as out:
            out.write(data)
    files = dict(fw.WiFiFWCollection(str(dest.parent)).files())
    _require(fw.radio.board_chips(files, "shikoku") == {"4378b1"}
             and not fw.radio.missing_for_board(files, "shikoku", {"4378b1"})
             and all(re.fullmatch(r"brcm/brcmfmac4378b1-pcie\.apple,shikoku[-.][\w.-]+",
                                  key, re.ASCII) for key in files),
             "unexpected or incomplete legacy Wi-Fi firmware")
    yield from files.items()
    yield from _bluetooth(((name, vol.read_file(ino)) for name, ino in _bluetooth_inputs(vol)),
                          scratch)
    ino, kind = vol.resolve("System/Library/Isp/afpp/j313/ispane.afpp")
    payload = vol.read_file(ino)
    _require(kind == 8 and 0 < len(payload) <= fw.isp.ISP_ANE_MAX_BYTES, "invalid camera network")
    name = fw.isp.isp_ane_firmware_name("j313")
    yield name, fw.FWFile(name, payload)


def _legacy_package(scratch, hashes):
    with (scratch / "KernelCache").open("rb") as kernel, (scratch / "BaseSystem").open("rb") as base:
        _require(hashlib.file_digest(kernel, "sha384").hexdigest() == hashes["KernelCache"]
                 and hashlib.file_digest(base, "sha384").hexdigest() == hashes["BaseSystem"],
                 "legacy components changed after verification")
        view = common.LocalSlice(base.fileno(), 0, os.fstat(base.fileno()).st_size)

        class Source:
            @staticmethod
            def pread(n, off):
                return view.get(off, n)

        source = udif_ro.Partition(Source(), view.size)
        vol = fw._one((v for v in fw.apfs_ro.Container(source).volumes()
                       if v.role == fw.apfs_ro.ROLE_SYSTEM), "legacy System volume")
        return fw._package(scratch, _legacy_files(vol, scratch))


def stage_legacy(model, dest):
    """Measure exact J313 13.5 components. No 13.5 release pin is added."""
    try:
        board, directory = _private(model, dest)
        selected = _legacy_source(board)
        final = directory / f"research-{board}-{selected.build}"
        _require(not os.path.lexists(final), "research result already exists")
        disk = os.statvfs(directory)
        _require(disk.f_bavail * disk.f_frsize >= 3 << 30, "allow three GiB of working space")
        with tempfile.TemporaryDirectory(dir=directory) as tmp:
            scratch = Path(tmp)
            hashes = _legacy_components(selected, scratch)
            package, digests, entries = _legacy_package(scratch, hashes)
            report = {"schema": 1, "board": board, "version": selected.version,
                      "build": selected.build, "url": selected.url,
                      "manifest_sha256": selected.manifest_sha256, "verified_sha384": hashes,
                      "recipes": {}, "sha256": digests, "files": entries,
                      "status": "research-only", "deployable": False,
                      "reason": "Exact 13.5 component checks only. No release or hardware qualification."}
            output = scratch / "result"
            output.mkdir(mode=0o700)
            package.rename(output / "model-only")
            (output / "report.json").write_bytes(common.encode(report, pretty=True))
            _require(not os.path.lexists(final), "research result already exists")
            output.rename(final)
        return report
    except fw.FirmwareError:
        raise
    except Exception as exc:
        raise fw.FirmwareError(f"cannot inspect legacy components ({type(exc).__name__})") from None


def _checked_file(root, relative, limit):
    path = root
    for directory in relative.parts[:-1]:
        path /= directory
        _require(stat.S_ISDIR(path.lstat().st_mode), "invalid research subdirectory")
    path /= relative.name
    st = path.lstat()
    _require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and 0 < st.st_size <= limit,
             "unsafe research file")
    return path.read_bytes()


def verify_research(model, directory, report_sha256):
    """Recheck a private output against a separately saved report digest.

    A successful check proves consistency with that measurement. It cannot
    turn the source into a release, a boot eligibility record or a USB image.
    """
    try:
        board, root = _private(model, directory)
        _require(type(report_sha256) is str and re.fullmatch("[a-f0-9]{64}", report_sha256),
                 "supply a separately saved report SHA-256")
        raw = _checked_file(root, Path("report.json"), 1 << 20)
        _require(fw._sha(raw) == report_sha256, "research report changed")
        report = json.loads(raw)
        build = report["build"]
        _require(raw == common.encode(report, pretty=True)
                 and report["schema"] == 1 and report["board"] == board
                 and report["status"] == "research-only" and report["deployable"] is False
                 and fw._apple(report["version"], build, report["url"])
                 and re.fullmatch("[a-f0-9]{64}", report["manifest_sha256"]),
                 "unexpected research metadata")
        if build == "22G74":
            legacy = _legacy_source(board)
            component_hashes = report["verified_sha384"]
            _require(legacy.url == report["url"] and legacy.manifest_sha256 == report["manifest_sha256"]
                     and not report["recipes"] and component_hashes.keys() ==
                     {"KernelCache", "DeviceTree", "BaseSystem"}
                     and all(re.fullmatch("[a-f0-9]{96}", value) for value in component_hashes.values()),
                     "unrecognized 13.5 measurement")
        else:
            measured = report["measurements"]
            _require(report["recipes"] and re.fullmatch("[a-f0-9]{40}", report["apple_sha1"])
                     and all(re.fullmatch("[a-f0-9]{64}", measured[key])
                             for key in ("sha256", "member_sha256", "decoded_sha256")),
                     "missing IPSW measurements")
        expected = {Path("report.json")}
        for name, digest in report["recipes"].items():
            _require(re.fullmatch(r"recipes/(radio-firmware|isp-ane|display-calibration|bluetooth)/"
                                  + build + r"-[a-z][a-z0-9]{0,31}\.json", name),
                     "unexpected recipe name")
            path = Path(name)
            data = _checked_file(root, path, 16 << 20)
            _require(fw._sha(data) == digest, "research recipe changed")
            recipe = json.loads(data)
            image = recipe["system_image"]
            _require(recipe["source"] == {"url": report["url"], "size_bytes": measured["size_bytes"],
                                          "sha256": measured["sha256"]}
                     and image["sha256"] == measured["member_sha256"]
                     and image["decoded"]["sha256"] == measured["decoded_sha256"],
                     "inconsistent recipe source")
            expected.add(path)
        hashes = report["sha256"]
        _require(hashes.keys() == {"firmware.cpio", "firmware.tar", "manifest.txt",
                                   "u-boot/" + fw.CONTROLLER}, "unexpected output inventory")
        for name, digest in hashes.items():
            path = Path("model-only", name)
            _require(fw._sha(_checked_file(root, path, 512 << 20)) == digest, "research output changed")
            expected.add(path)
        allowed = expected | {parent for path in expected for parent in path.parents}
        _require(all(path.relative_to(root) in allowed for path in root.rglob("*")),
                 "unexpected entry in research output")
        entries = fw._verify(root / "model-only", "sha256:" + hashes["firmware.cpio"])
        _require(entries == report["files"], "research package inventory differs")
        if board == "j313":
            _require(_BT_FILES.issubset(entries)
                     and fw.radio.board_chips(entries, "shikoku") == {"4378b1"}
                     and not fw.radio.missing_for_board(entries, "shikoku", {"4378b1"})
                     and fw.isp.isp_ane_firmware_name(board) in entries,
                     "incomplete M1 Air model inputs")
        return report
    except fw.FirmwareError:
        raise
    except Exception as exc:
        raise fw.FirmwareError(f"cannot verify private research output ({type(exc).__name__})") from None
