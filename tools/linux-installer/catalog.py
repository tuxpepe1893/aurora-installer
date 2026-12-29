# SPDX-License-Identifier: MIT
"""Authenticate Aurora Fedora catalogs and stream their split images on Linux."""
import base64
import contextlib
import datetime
import hashlib
import io
import json
import os
from pathlib import Path
import re
import stat
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import zipfile

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

MIB = 1 << 20
GIB = 1024 * MIB
RANGE_BYTES = 64 * MIB
ROOT = Path(__file__).resolve().parents[2]
KEY = ROOT / "macOS/Release/trust-root.ed25519.pub"
KEY_HASH = "5e510a663c3765a9a6ffe78085f330f9ba83a11cbd4621385791ec4e98aee5ed"
FEEDS = "https://aurorasilicon.org/aurora-distributions/installer/Profiles"
RELEASES = "https://github.com/aurora-silicon/fedora-aurora/releases/download"
# Initial floors from the published Fedora Beta and Nightly catalogs.
FLOORS = {
    "fedora-kde": {"rc": 1797923665, "testing": 1797922125},
    "fedora-gnome": {"rc": 1797921615, "testing": 1797919353},
    "fedora-minimal": {"rc": 1797923934, "testing": 1797918159},
}
CATALOG = "catalog.signed.json"
# The cross-distribution release no longer ends in a Fedora architecture suffix.
SHARED_KERNEL = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+(?:-rc[0-9]+)?-aurora[0-9]+")


class Refusal(ValueError):
    """An input failed validation. No fallback to unsigned content."""


def require(ok, why):
    if not ok:
        raise Refusal(why)


def _object(pairs):
    result = {}
    for k, v in pairs:
        require(k not in result, "duplicate JSON field")
        result[k] = v
    return result


def document(data):
    try:
        result = json.loads(data.decode("utf-8"), object_pairs_hook=_object,
                            parse_constant=lambda _: require(False, "non-finite JSON number"))
    except (UnicodeError, json.JSONDecodeError, RecursionError) as exc:
        raise Refusal("invalid JSON document") from exc
    require(isinstance(result, dict), "expected JSON object")
    return result


def regular(path, limit, exact=False):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    try:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and 0 < info.st_size <= limit and
                (not exact or info.st_size == limit), f"invalid file or size for {path.name}")
        return os.fdopen(fd, "rb")
    except BaseException:
        os.close(fd)
        raise


def read(path, limit):
    with regular(path, limit) as source:
        data = source.read(limit + 1)
    require(len(data) <= limit, f"oversized {path.name}")
    return data


def digest(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def check_hash(value):
    require(isinstance(value, str) and re.fullmatch("sha256:[0-9a-f]{64}", value),
            "expected a catalog SHA-256 digest")


def _time(value):
    try:
        parsed = datetime.datetime.fromisoformat(value)
    except (TypeError, ValueError) as exc:
        raise Refusal("invalid catalog date") from exc
    require(parsed.utcoffset() is not None, "catalog time lacks an offset")
    return parsed


def artifact(art, name, prefix, limit):
    require(isinstance(art, dict) and art.get("fileName") == name and
            art.get("sourceURL") == f"{prefix}/{name}" and
            type(art.get("sizeBytes")) is int and 0 < art["sizeBytes"] <= limit,
            f"unexpected Fedora release descriptor for {name}")


def release(envelope, board, profile, channel):
    """Bind the public key, channel, model, delivery and every part before any URL is used."""
    require(profile in FLOORS and channel in FLOORS[profile], "unsupported profile or channel")
    require(re.fullmatch(r"j[0-9]{3,4}[a-z]?", board), "invalid Apple board")
    key = read(KEY, 32)
    require(hashlib.sha256(key).hexdigest() == KEY_HASH, "installer trust root differs")
    wrapper = document(envelope)
    require(type(wrapper.get("schema_version")) is int and wrapper["schema_version"] == 1,
            "expected a signed catalog envelope")
    try:
        data = base64.b64decode(wrapper["catalog"], validate=True)
        signature = base64.b64decode(wrapper["signature"], validate=True)
        Ed25519PublicKey.from_public_bytes(key).verify(signature, data)
    except (ValueError, TypeError, KeyError, InvalidSignature) as exc:
        raise Refusal("catalog signature verification failed") from exc
    doc = document(data)
    require(type(doc.get("schemaVersion")) is int and doc["schemaVersion"] == 5
            and doc.get("channel") == channel and type(doc.get("sequence")) is int
            and FLOORS[profile][channel] <= doc["sequence"] < 1 << 64,
            "wrong schema, channel or catalog below the build floor")
    if doc.get("expiresAt") is not None:
        now = datetime.datetime.now(datetime.timezone.utc)
        require(_time(doc.get("issuedAt")) <= now < _time(doc["expiresAt"]),
                "catalog outside its validity interval")
    rows = doc.get("models")
    require(isinstance(rows, list) and all(isinstance(m, dict) for m in rows),
            "malformed model table")
    matches = [m for m in rows if m.get("deviceIdentifier") == f"apple,{board}"]
    require(len(matches) == 1 and matches[0].get("status") == "enabled"
            and matches[0].get("installationProfile") == profile,
            "this profile does not admit the target Mac exactly once")
    row = matches[0]
    for name in ("metadataDigest", "payloadDigest"):
        check_hash(row.get(name))
    payload = row.get("payloadArtifact")
    require(isinstance(payload, dict), "missing Fedora image descriptor")
    name = payload.get("fileName")
    match = isinstance(name, str) and re.fullmatch(rf"{profile}-build-([1-9][0-9]*)\.zip", name)
    require(match, "unexpected Fedora payload name")
    prefix = f"{RELEASES}/payload-{profile}-{match[1]}"
    artifact(row.get("metadataArtifact"), f"installer-data-{profile}.json", prefix, MIB)
    artifact(payload, name, prefix, 16 * GIB)
    if "parts" in payload:
        parts = payload["parts"]
        require(isinstance(parts, list) and 1 <= len(parts) <= 64, "invalid image part list")
        for n, part in enumerate(parts):
            artifact(part, f"{name}.part{n:02d}", prefix, 2 * GIB)
            check_hash(part.get("sha256"))
        require(sum(p["sizeBytes"] for p in parts) == payload["sizeBytes"],
                "image part sizes disagree")
    return row | {"sequence": doc["sequence"], "catalogDigest": digest(data)}


def components(row):
    image = row["payloadArtifact"]
    return image.get("parts", [image | {"sha256": row["payloadDigest"]}])


class ReleaseRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        parsed = urllib.parse.urlsplit(newurl)
        require(parsed.scheme == "https" and parsed.netloc in
                {"release-assets.githubusercontent.com", "objects.githubusercontent.com",
                 "github.com", "aurorasilicon.org"}, "untrusted distribution redirect")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


class _Interrupted(Exception):
    """A transient transport error, never a failure writing the local file."""


def _transfer(url, out, size, expected, start=0, previous=None):
    """Read one response. Commit its position and hash only after an exact read."""
    def network(method, *args, **kwargs):
        try:
            return method(*args, **kwargs)
        except OSError as exc:
            cause = exc.reason if type(exc) is urllib.error.URLError else exc
            # RemoteDisconnected is also a BadStatusLine and a ConnectionResetError.
            if expected and type(cause) in (TimeoutError, ConnectionResetError, ConnectionAbortedError):
                raise _Interrupted from exc
            raise

    end = size
    request = url
    if expected and size > RANGE_BYTES:
        end = min(start + RANGE_BYTES, size)
        request = urllib.request.Request(url, headers={
            "Range": f"bytes={start}-{end-1}", "Accept-Encoding": "identity"})
    h = previous.copy() if previous is not None else hashlib.sha256()
    opener = urllib.request.build_opener(ReleaseRedirect)
    with network(opener.open, request, timeout=90) as src:
        if expected:
            ranges = src.headers.get_all("Content-Range", [])
            lengths = src.headers.get_all("Content-Length", [])
            require(src.headers.get_all("Content-Encoding", []) in ([], ["identity"]),
                    "unexpected download encoding")
            if src.status == 206:
                require(size > RANGE_BYTES and ranges == [f"bytes {start}-{end-1}/{size}"]
                        and lengths == [str(end - start)], "incorrect download range")
            else:
                # A server can ignore Range. Only the first request can start over.
                require(src.status == 200 and not start and not ranges, "expected a complete download")
                require(not lengths or lengths == [str(size)], "incorrect download length")
                end = size
            require(not lengths or "Transfer-Encoding" not in src.headers, "ambiguous download length")
        remaining = end - start
        while remaining:
            buf = network(src.read, min(4 * MIB, remaining))
            if not buf:
                break
            require(len(buf) <= remaining, "oversized download")
            remaining -= len(buf)
            h.update(buf)
            written = out.write(buf)
            require(written is None or written == len(buf), "short download write")
        if expected:
            require(not remaining and (end < size or "sha256:" + h.hexdigest() == expected),
                    "download length or digest differs from the signed catalog")
        require(not network(src.read, 1), "oversized download")
    return end, h


@contextlib.contextmanager
def _signed_part(url, size, expected, directory=None):
    """Keep complete ranges only for this invocation. Share two retries across the file."""
    check_hash(expected)
    require(type(size) is int and 0 < size <= 16 * GIB, "invalid signed file size")
    start, state = 0, None
    with contextlib.ExitStack() as stage:
        for attempt in range(3):
            if start == 0:
                stage.close()
                folder = stage.enter_context(tempfile.TemporaryDirectory(dir=directory))
                path = Path(folder) / "part"
                out = stage.enter_context(path.open("xb"))
                os.fchmod(out.fileno(), 0o600)
            try:
                while start < size:
                    start, state = _transfer(url, out, size, expected, start, state)
            except _Interrupted as exc:
                if attempt == 2:
                    raise exc.__cause__ from None
                if start:
                    out.seek(start)
                    out.truncate()
                time.sleep(1 << attempt)
                continue
            if directory is not None:
                out.flush()
                os.fsync(out.fileno())
            out.close()
            yield path
            return


def download(url, out, size, expected=None):
    if expected is None:
        _transfer(url, out, size, None)
        return
    # Keep write-only callers free of partial output from a failed attempt.
    with _signed_part(url, size, expected) as path, path.open("rb") as src:
        while buf := src.read(4 * MIB):
            written = out.write(buf)
            require(written is None or written == len(buf), "short download write")


def fetch(directory, board, profile, channel, progress=print):
    """Populate a new private download directory. Existing partial trees are never trusted."""
    require(profile in FLOORS and channel in FLOORS[profile], "unknown Aurora channel")
    directory.mkdir(mode=0o700)
    url = f"{FEEDS}/{profile}/channels/{channel}/{CATALOG}"
    data = io.BytesIO()
    download(url, data, 4 * MIB)
    row = release(data.getvalue(), board, profile, channel)
    with (directory / CATALOG).open("xb") as out:
        out.write(data.getvalue())
    meta = row["metadataArtifact"] | {"sha256": row["metadataDigest"]}
    for item in [meta, *components(row)]:
        progress(f"Downloading {item['fileName']} ({item['sizeBytes'] / MIB:.1f} MiB)")
        with _signed_part(item["sourceURL"], item["sizeBytes"], item["sha256"], directory) as part:
            os.rename(part, directory / item["fileName"])
    return row


class Parts(io.RawIOBase):
    """Seek over already authenticated part descriptors, even across a ZIP record."""

    def __init__(self, files, row):
        super().__init__()
        self.parts = []
        self.length = self.pos = 0
        whole = hashlib.sha256()
        for f, part in zip(files, components(row), strict=True):
            h = hashlib.sha256()
            remaining = part["sizeBytes"]
            self.parts.append((self.length, remaining, f, os.fstat(f.fileno())))
            while remaining:
                chunk = f.read(min(4 * MIB, remaining))
                require(chunk, "truncated image part")
                remaining -= len(chunk)
                h.update(chunk)
                whole.update(chunk)
            require(not f.read(1) and "sha256:" + h.hexdigest() == part["sha256"],
                    "image part verification failed")
            self.length += part["sizeBytes"]
        require("sha256:" + whole.hexdigest() == row["payloadDigest"], "image verification failed")
        self.check()

    def check(self):
        for _, _, part, old in self.parts:
            info = os.fstat(part.fileno())
            require((info.st_mtime_ns, info.st_ctime_ns, info.st_size) ==
                    (old.st_mtime_ns, old.st_ctime_ns, old.st_size),
                    "a payload part changed during installation")

    def seekable(self):
        return True

    def readable(self):
        return True

    def tell(self):
        return self.pos

    def seek(self, offset, whence=0):
        where = (0, self.pos, self.length)[whence] + offset
        if where < 0:
            raise OSError("negative position")
        self.pos = where
        return self.pos

    def readinto(self, b):
        count = 0
        view = memoryview(b)
        for start, size, part, _ in self.parts:
            if not start <= self.pos < start + size:
                continue
            n = min(len(b) - count, start + size - self.pos)
            data = os.pread(part.fileno(), n, self.pos - start)
            require(len(data) == n, "short image part read")
            view[count:count+n] = data
            count += n
            self.pos += n
            if count == len(b):
                break
        return count


def canonical_uuid(value):
    try:
        parsed = uuid.UUID(str(value))
    except ValueError:
        return False
    return parsed.int != 0 and str(parsed) == value


def metadata(directory, row):
    art = row["metadataArtifact"]
    raw = read(directory / art["fileName"], art["sizeBytes"])
    require(len(raw) == art["sizeBytes"] and digest(raw) == row["metadataDigest"],
            "installer metadata verification failed")
    listing = document(raw).get("os_list")
    require(isinstance(listing, list) and len(listing) == 1 and isinstance(listing[0], dict),
            "expected one Fedora deployment")
    entry = listing[0]
    require(entry.get("omarchy_target") == "apple-silicon-full-os"
            and entry.get("layout_kind") == "fedora-btrfs-v1"
            and entry.get("recovery_gui") == "omarchy-native-v1"
            and entry.get("package") == row["payloadArtifact"]["fileName"]
            and entry.get("installation_profile") == row["installationProfile"],
            "unexpected target, layout or image")
    parts = entry.get("partitions")
    require(isinstance(parts, list) and len(parts) == 3 and all(isinstance(p, dict) for p in parts),
            "expected EFI, Boot and Root partitions")
    sizes = []
    for p, name in zip(parts, ("EFI", "Boot", "Root")):
        value = p.get("size")
        require(isinstance(value, str) and re.fullmatch(r"[1-9][0-9]{1,11}B", value)
                and p.get("name") == name and p.get("type") == ("EFI" if name == "EFI" else "Linux"),
                "invalid partition declaration")
        size = int(value[:-1])
        require(size % 4096 == 0 and 256 * MIB <= size <= (64 if name == "Root" else 4) * GIB,
                "unsupported image geometry")
        sizes.append(size)
    esp, boot, root = parts
    require(esp.get("source") == "esp" and esp.get("format") == "fat"
            and esp.get("copy_firmware") is True and esp.get("copy_installer_data") is True
            and boot.get("image") == "boot.img" and root.get("image") == "root.img"
            and root.get("expand") is True, "unsupported deployment flags")
    ids = entry.get("aurora_install_ids")
    require(isinstance(ids, dict) and ids.get("kind") == "install-ids-v1"
            and canonical_uuid(ids.get("boot_uuid")) and canonical_uuid(ids.get("root_uuid"))
            and ids["boot_uuid"] != ids["root_uuid"]
            and re.fullmatch("[0-9A-F]{4}-[0-9A-F]{4}", str(ids.get("esp_serial")))
            and esp.get("volume_id") == "0x" + ids["esp_serial"].replace("-", ""),
            "missing or inconsistent per-install filesystem IDs")
    return tuple(sizes), ids


def check_kernel_image(path, release):
    """Require the bootable ARM64 Image from this release, not a renamed host kernel."""
    if path.is_symlink() or not path.is_file() or not 0 < path.stat().st_size <= 160 << 20:
        raise ValueError("expected a regular ARM64 kernel image")
    data = path.read_bytes()
    pe = int.from_bytes(data[60:64], "little")
    if (data[:2] != b"MZ" or data[56:60] != b"ARMd" or pe < 64
            or data[pe:pe + 6] != b"PE\0\0\x64\xaa"
            or b"Linux version " + release.encode("ascii") + b" " not in data):
        raise ValueError("expected an ARM64 EFI kernel matching the module directory")


def check_member(info):
    path = info.filename
    mode = stat.S_IFMT(info.external_attr >> 16)
    require(path == info.orig_filename and path.isascii() and len(path) <= 250
            and re.fullmatch(r"[A-Za-z0-9_./ +@()~-]+", path)
            and all(x not in ("", ".", "..") and not x.endswith((" ", ".")) for x in path.split("/"))
            and mode in (0, stat.S_IFREG) and not info.is_dir() and not info.flag_bits & 1
            and info.compress_type in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED),
            "unsafe or unsupported ZIP record")


def check_files(archive, sizes, ids):
    entries = archive.infolist()
    require(1 <= len(entries) <= 4096, "unexpected ZIP inventory")
    seen = set()
    extra = 0
    for info in entries:
        check_member(info)
        name = info.filename
        require(name.lower() not in seen, "ambiguous ZIP name on FAT")
        seen.add(name.lower())
        if name not in ("boot.img", "root.img"):
            extra += info.file_size
            require(info.file_size <= 128 * MIB and extra <= 2 * GIB, "oversized ZIP assets")
        # zipfile.open checks local vs central names and overlapping members.
        with archive.open(info) as item:
            if name not in ("boot.img", "root.img"):
                continue
            header = item.read(0x11000)
            require(len(header) == 0x11000, "short filesystem header")
            if name == "boot.img":
                ok = (info.file_size == sizes[1] and header[1080:1082] == b"\x53\xef"
                      and header[1128:1144] == uuid.UUID(ids["boot_uuid"]).bytes)
            else:
                ok = (info.file_size == sizes[2] and header[0x10040:0x10048] == b"_BHRfS_M"
                      and header[0x10020:0x10030] == uuid.UUID(ids["root_uuid"]).bytes)
            require(ok, "filesystem identity, format or size differs from metadata")
    required = ("boot.img", "root.img", "esp/EFI/BOOT/BOOTAA64.EFI",
                "esp/EFI/fedora/grubaa64.efi", "esp/EFI/fedora/grub.cfg")
    require(all(name in archive.NameToInfo and archive.getinfo(name).file_size > 0
                for name in required), "incomplete Fedora boot files")


@contextlib.contextmanager
def verified(directory, board, profile, channel):
    row = release(read(directory / CATALOG, 4 * MIB), board, profile, channel)
    sizes, ids = metadata(directory, row)
    with contextlib.ExitStack() as context:
        files = [context.enter_context(regular(directory / p["fileName"], p["sizeBytes"], True))
                 for p in components(row)]
        parts = Parts(files, row)
        reader = context.enter_context(io.BufferedReader(parts, MIB))
        archive = context.enter_context(zipfile.ZipFile(reader))
        check_files(archive, sizes, ids)
        parts.check()
        yield row, sizes, ids, archive
        parts.check()
