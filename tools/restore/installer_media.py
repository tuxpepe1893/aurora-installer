# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""aurora-restore media: a macOS installer USB disk, made from Linux.

Apple makes bootable macOS installer USB disks with ``createinstallmedia`` on a
Mac. This writes the same kind of disk on Linux, from Apple's
InstallAssistant.pkg, so the target Mac can boot into the macOS installer from
Startup Options:

  * GPT: an EFI system partition (FAT32, 200 MiB), then one HFS+ volume named
    after the installer app (Apple's installer media are HFS+, never APFS).
  * The installer app from the package's Payload (pbzx: xz chunks of an odc
    cpio archive), with ``Contents/SharedSupport/SharedSupport.dmg`` streamed
    from the package. Both are checked against the package's table of
    contents (SHA-1), whose own checksum is checked too.
  * ``/.IAPhysicalMedia`` (app name, version, build), the update's
    ``SystemVersion.plist`` and ``PlatformSupport.plist`` in
    ``/System/Library/CoreServices`` and with ``BuildManifest.plist`` in
    ``/restore``, the volume icon and ``.metadata_never_index``.
  * ``/System/Library/CoreServices`` blessed in the HFS+ volume header.

Only a removable USB disk with nothing mounted is accepted; it is erased.
"""
import fcntl
import hashlib
import lzma
import os
import plistlib
import re
import stat
import struct
import sys
import tempfile
import time
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
import zlib

_here = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [_here, os.path.join(_here, "..", "whole-disk")]
import apple_remote as R  # noqa: E402
import aurora_whole_disk as wd  # noqa: E402

Refusal = wd.Refusal
run = wd.run
MIB = 1 << 20
SECTOR = 512
ESP_SECTORS = 409600  # 200 MiB, as createinstallmedia lays it out
GAP_SECTORS = 262144  # 128 MiB between and after partitions, like diskutil
ESP_TYPE = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
HFS_TYPE = "48465300-0000-11AA-AA11-00306543ECAC"
SLACK = 256 * MIB  # HFS+ catalog, extents and the small files beside the app
BOOT_FILES = ("BuildManifest.plist", "PlatformSupport.plist", "SystemVersion.plist")
CHUNK = 8 * MIB


# ------------------------------------------------------------------ package


class LocalFile(R._Reader):
    """A local InstallAssistant.pkg, read like apple_remote.HTTPFile."""

    def __init__(self, path):
        super().__init__()
        self.url = path
        self.f = open(path, "rb")
        self.size = os.fstat(self.f.fileno()).st_size

    def pread(self, offset, n):
        return os.pread(self.f.fileno(), n, offset)

    def close(self):
        self.f.close()
        super().close()


def xar_toc(f):
    """The package's table of contents, checked against its stored SHA-1:
    {name: {offset, length, encoding, sha1}} for the top-level files, plus
    the TOC's own digest under None."""
    head = f.pread(0, 28)
    if len(head) < 28:
        raise Refusal("The installer package is too short to be a xar archive.")
    magic, hsize, _ver, toc_c, _toc_u, ck_alg = struct.unpack(">4sHHQQI", head)
    if magic != b"xar!":
        raise Refusal("The installer package isn't a xar archive.")
    packed = f.pread(hsize, toc_c)
    try:
        root = ET.fromstring(zlib.decompress(packed))
    except (zlib.error, ET.ParseError) as e:
        raise Refusal(f"The installer package's table of contents is damaged: {e}") from e
    toc = root.find("toc")
    heap = hsize + toc_c
    ck = toc.find("checksum")
    if ck_alg != 1 or ck is None or ck.get("style") != "sha1":
        raise Refusal("The installer package's table of contents has no SHA-1 checksum.")
    stored = f.pread(heap + int(ck.findtext("offset")), int(ck.findtext("size")))
    digest = hashlib.sha1(packed).digest()
    if stored != digest:
        raise Refusal("The installer package's table of contents doesn't match its checksum.")
    out = {None: digest.hex()}
    for node in toc.findall("file"):
        data = node.find("data")
        if data is None:
            continue
        sha = data.find("archived-checksum")
        if sha is None or sha.get("style") != "sha1":
            continue
        out[node.findtext("name")] = {
            "offset": heap + int(data.findtext("offset")),
            "length": int(data.findtext("length")),
            "encoding": data.find("encoding").get("style"),
            "sha1": sha.text.strip().lower(),
        }
    for name in ("Payload", "SharedSupport.dmg"):
        m = out.get(name)
        if m is None:
            raise Refusal(f"The installer package has no {name}.")
        if m["encoding"] != "application/octet-stream":
            raise Refusal(f"The installer package's {name} is stored as {m['encoding']}, "
                          "expected unencoded.")
    return out


def read_member(f, m, what):
    data = f.pread(m["offset"], m["length"])
    if len(data) != m["length"] or hashlib.sha1(data).hexdigest() != m["sha1"]:
        raise Refusal(f"The installer package's {what} doesn't match its checksum.")
    return data


def pbzx(data):
    """The bytes of a pbzx stream (Apple's Payload): a header, then chunks of
    (flags, length, data), each data an xz stream or stored as is."""
    if data[:4] != b"pbzx":
        raise Refusal("The installer's Payload isn't a pbzx stream.")
    out, at = bytearray(), 12
    while at < len(data):
        if at + 16 > len(data):
            raise Refusal("The installer's Payload ends inside a chunk header.")
        _flags, n = struct.unpack(">QQ", data[at:at + 16])
        chunk = data[at + 16:at + 16 + n]
        if len(chunk) != n:
            raise Refusal("The installer's Payload ends inside a chunk.")
        if chunk[:6] == b"\xfd7zXZ\x00":
            try:
                out += lzma.decompress(chunk, format=lzma.FORMAT_XZ)
            except lzma.LZMAError as e:
                raise Refusal(f"The installer's Payload has a damaged chunk: {e}") from e
        else:
            out += chunk
        at += 16 + n
    return bytes(out)


def cpio_odc(data):
    """(path, mode, uid, gid, mtime, data) for each entry of an odc cpio
    archive ("070707"), up to its TRAILER!!! entry."""
    at, out = 0, []
    while True:
        h = data[at:at + 76]
        if len(h) < 76 or h[:6] != b"070707":
            raise Refusal("The installer's Payload isn't an odc cpio archive.")
        try:
            mode, uid, gid = (int(h[i:i + 6], 8) for i in (18, 24, 30))
            mtime = int(h[48:59], 8)
            namesize, filesize = int(h[59:65], 8), int(h[65:76], 8)
        except ValueError as e:
            raise Refusal("The installer's Payload has a damaged cpio header.") from e
        name = data[at + 76:at + 76 + namesize].rstrip(b"\0").decode("utf-8", "surrogateescape")
        body = data[at + 76 + namesize:at + 76 + namesize + filesize]
        if len(body) != filesize:
            raise Refusal("The installer's Payload ends inside a file.")
        at += 76 + namesize + filesize
        if name == "TRAILER!!!":
            return out
        out.append((name, mode, uid, gid, mtime, body))


def safe_path(name):
    """A cpio path as parts relative to the volume, refusing anything that
    could leave it."""
    parts = [p for p in name.split("/") if p not in ("", ".")]
    if any(p == ".." for p in parts) or "\0" in name:
        raise Refusal(f"The installer's Payload has an unsafe path {name!r}.")
    return parts


def app_entries(entries):
    """The installer app's entries, re-rooted at the volume: Apple's Payload
    holds it under Applications/. Returns (app name, [(parts, ...)])."""
    apps = {safe_path(n)[1] for n, *_ in entries
            if len(safe_path(n)) >= 2 and safe_path(n)[0] == "Applications"
            and safe_path(n)[1].endswith(".app")}
    if len(apps) != 1:
        raise Refusal(f"The installer's Payload holds {len(apps)} apps under Applications, "
                      "expected one.")
    app = apps.pop()
    if not re.fullmatch(r"Install macOS [\w .-]+\.app", app):
        raise Refusal(f"The installer's Payload holds {app!r}, not an Install macOS app.")
    out = []
    for name, mode, uid, gid, mtime, body in entries:
        parts = safe_path(name)
        if len(parts) >= 2 and parts[0] == "Applications" and parts[1] == app:
            out.append((parts[1:], mode, uid, gid, mtime, body))
    return app, out


def extract(entries, dest):
    """Write cpio entries (parts relative to dest) with their modes, owners
    and times. Directories get their times after their contents."""
    dirs = []
    for parts, mode, uid, gid, mtime, body in entries:
        path = os.path.join(dest, *parts)
        kind = stat.S_IFMT(mode)
        if kind == stat.S_IFDIR:
            os.makedirs(path, exist_ok=True)
            dirs.append((path, mode, uid, gid, mtime))
            continue
        os.makedirs(os.path.dirname(path), exist_ok=True)
        if kind == stat.S_IFLNK:
            os.symlink(body.decode("utf-8", "surrogateescape"), path)
            os.lchown(path, uid, gid)
            continue
        if kind != stat.S_IFREG:
            raise Refusal(f"The installer's Payload has a special file {'/'.join(parts)!r}.")
        with open(path, "wb") as f:
            f.write(body)
        os.chown(path, uid, gid)
        os.chmod(path, stat.S_IMODE(mode))
        os.utime(path, (mtime, mtime))
    for path, mode, uid, gid, mtime in reversed(dirs):
        os.chown(path, uid, gid)
        os.chmod(path, stat.S_IMODE(mode))
        os.utime(path, (mtime, mtime))


def boot_files(f):
    """The update's AssetData/boot plists, from the update archive inside
    SharedSupport.dmg (range reads: about 10 MB)."""
    import zipfile

    try:
        m = xar_toc(f)["SharedSupport.dmg"]
        disk = R.UDIFDisk(R.Slice(f, m["offset"], m["length"]))
        part = next((p for p in R.gpt_partitions(disk) if p["type"] == R.HFS_TYPE), None)
        if part is None:
            raise Refusal("The installer's SharedSupport.dmg has no HFS+ partition.")
        vol = R.HFSVolume(R.Slice(disk, part["start"], part["size"]))
        folder = "/com_apple_MobileAsset_MacSoftwareUpdate"
        archives = [n for n, kind, _ in vol.listdir(folder)
                    if kind == "file" and n.endswith(".zip")]
        if len(archives) != 1:
            raise Refusal(f"The installer holds {len(archives)} update archives, expected one.")
        z = zipfile.ZipFile(vol.open(f"{folder}/{archives[0]}"))
        return {n: z.read(f"AssetData/boot/{n}") for n in BOOT_FILES}
    except Refusal:
        raise
    except (R.RemoteError, OSError, StopIteration, KeyError, ValueError, EOFError,
            zipfile.BadZipFile) as e:
        raise Refusal(f"Couldn't read the update's boot files from the installer: "
                      f"{type(e).__name__}: {e}") from e


def media_info(boot, board, build=None):
    """Version and build from the update's SystemVersion.plist, checked: the
    BuildManifest must carry `board`, the build must be the catalog's."""
    try:
        version = plistlib.loads(boot["SystemVersion.plist"])
        manifest = plistlib.loads(boot["BuildManifest.plist"])
    except (plistlib.InvalidFileException, ValueError) as e:
        raise Refusal(f"The update's boot files aren't property lists: {e}") from e
    v, b = version.get("ProductVersion"), version.get("ProductBuildVersion")
    if not (isinstance(v, str) and re.fullmatch(r"\d+(\.\d+){1,2}", v)
            and isinstance(b, str) and re.fullmatch(r"\d+[A-Z]\d+[a-z]?", b)):
        raise Refusal(f"The update's SystemVersion.plist has version {v!r} build {b!r}.")
    if build and b != build:
        raise Refusal(f"The installer holds build {b}, the catalog says {build}.")
    classes = {bi.get("Info", {}).get("DeviceClass", "").lower()
               for bi in manifest.get("BuildIdentities", [])}
    if board and board.lower() not in classes:
        raise Refusal(f"The installer's BuildManifest has no identity for {board}.")
    return {"version": v, "build": b, "boards": len(classes)}


# ------------------------------------------------------------------ device


def lsblk(dev, cols):
    out = run(["lsblk", "-dbnP", "-o", cols, dev])
    return dict(re.findall(r'([\w-]+)="(.*?)"', out))


def partition_node(dev, n):
    return f"{dev}p{n}" if dev[-1].isdigit() else f"{dev}{n}"


def kernel_identity(node):
    """(dev, diskseq) straight from the kernel (stat + sysfs, no udev db)."""
    st = os.stat(node)
    if not stat.S_ISBLK(st.st_mode):
        raise Refusal(f"{node} isn't a block device.")
    dev = f"{os.major(st.st_rdev)}:{os.minor(st.st_rdev)}"
    try:
        with open(f"/sys/dev/block/{dev}/diskseq") as f:
            seq = f.read().strip()
    except OSError:
        seq = None
    return dev, seq


def disk_identity(node):
    """What names this disk in the kernel right now: device number, the
    kernel's disk sequence number (new for every disk attached, even on the
    same node) and the disk's own serial/WWN/model. A different disk on the
    same /dev node never has the same identity."""
    dev, seq = kernel_identity(node)
    info = lsblk(node, "SERIAL,WWN,MODEL")
    return {"dev": dev, "diskseq": seq, "serial": (info.get("SERIAL") or "").strip(),
            "wwn": (info.get("WWN") or "").strip(), "model": (info.get("MODEL") or "").strip()}


BLKGETDISKSEQ = 0x80081280  # _IOR(0x12, 128, __u64)


def held_is_confirmed(fd, desc, what="the disk"):
    """Refuse unless the descriptor we hold is the confirmed attachment.

    While this descriptor is open the kernel can't give its device number
    (or the partition numbers under it) to another disk: a removed disk's
    number is only freed when its last opener closes it. So once the held
    descriptor is checked, every later open of the disk's node or its
    partitions reaches this same attachment, or fails if it is gone."""
    st = os.fstat(fd)
    if f"{os.major(st.st_rdev)}:{os.minor(st.st_rdev)}" != desc["ident"]["dev"]:
        raise Refusal(f"{desc['node']} is not the disk that was confirmed (before {what}); stopped.")
    buf = fcntl.ioctl(fd, BLKGETDISKSEQ, bytes(8))
    if str(struct.unpack("=Q", buf)[0]) != desc["ident"]["diskseq"]:
        raise Refusal(f"{desc['node']} is not the disk attachment that was confirmed (before "
                      f"{what}); stopped.")
    # Check the node against the kernel directly (dev + diskseq), not lsblk's
    # udev-backed SERIAL/WWN: systemd-udevd drops its db entry for a disk held
    # under flock(LOCK_EX) past its 180 s event timeout during a slow write.
    try:
        now = kernel_identity(desc["node"])
    except (OSError, Refusal) as e:
        raise Refusal(f"{desc['node']} went away before {what}: {e}") from None
    if now != (desc["ident"]["dev"], desc["ident"]["diskseq"]):
        raise Refusal(f"{desc['node']} is not the disk that was confirmed any more (before "
                      f"{what}); stopped. Run it again.")


def disk_path(desc):
    """The path to open for writing: /dev/disk/by-diskseq/<seq> when udev
    provides it (it can only ever name this disk attachment), else the node."""
    seq = desc["ident"]["diskseq"]
    if seq:
        p = f"/dev/disk/by-diskseq/{seq}"
        if os.path.exists(p) and os.path.realpath(p) == desc["node"]:
            return p
    return desc["node"]


def part_path(desc, n):
    """Partition n of the confirmed disk, refusing a node whose parent disk
    is not that disk."""
    seq = desc["ident"]["diskseq"]
    cands = ([f"/dev/disk/by-diskseq/{seq}-part{n}"] if seq else []) + \
        [partition_node(desc["node"], n)]
    for _ in range(20):
        for p in cands:
            if not os.path.exists(p):
                continue
            real = os.path.realpath(p)
            sysd = os.path.realpath(f"/sys/class/block/{os.path.basename(real)}")
            try:
                with open(os.path.join(sysd, "partition")) as f:
                    num = int(f.read())
                with open(os.path.join(os.path.dirname(sysd), "dev")) as f:
                    parent = f.read().strip()
                with open(os.path.join(os.path.dirname(sysd), "diskseq")) as f:
                    pseq = f.read().strip()
            except (OSError, ValueError):
                continue
            if num == n and parent == desc["ident"]["dev"] and pseq == desc["ident"]["diskseq"]:
                return p
            raise Refusal(f"{p} is not partition {n} of the confirmed disk; stopped.")
        time.sleep(0.5)
    raise Refusal(f"Partition {n} of {desc['node']} didn't appear after partitioning.")


def check_device(dev, need, system_disks=(), allow_loop=False):
    """Refuse anything but an unused USB whole disk of at least `need`
    bytes. allow_loop is the test seam (a loop device instead of the USB
    disk); the command line never sets it. Returns the description shown to
    the user, with the identity the confirmation is bound to."""
    if not dev.startswith("/dev/") or not os.path.exists(dev):
        raise Refusal(f"{dev} doesn't exist.")
    real = os.path.realpath(dev)
    if not stat.S_ISBLK(os.stat(real).st_mode):
        raise Refusal(f"{dev} isn't a block device.")
    info = lsblk(real, "NAME,TYPE,TRAN,RM,RO,SIZE,MODEL,LOG-SEC")
    typ = info.get("TYPE")
    if typ not in ("disk", "loop") or (typ == "loop" and not allow_loop):
        raise Refusal(f"{dev} is a {typ or 'device'}, not a whole disk; name the "
                      "disk (e.g. /dev/sda), not a partition.")
    if typ == "disk" and info.get("TRAN") != "usb":
        raise Refusal(f"{dev} isn't a USB disk (transport {info.get('TRAN') or 'none'}); "
                      "installer media go on a USB disk only.")
    if info.get("RO") == "1":
        raise Refusal(f"{dev} is read-only.")
    if info.get("LOG-SEC") != str(SECTOR):
        raise Refusal(f"{dev} has {info.get('LOG-SEC')}-byte sectors; installer media need a disk "
                      "with 512-byte sectors.")
    if real in {os.path.realpath(d) for d in system_disks if d}:
        raise Refusal(f"{dev} holds this installation.")
    names = run(["lsblk", "-lnpo", "NAME", real]).split()
    for node in names:
        if run(["findmnt", "-rn", "-S", node], check=False).strip():
            raise Refusal(f"{node} is mounted; unmount it first (nothing was changed).")
        holders = f"/sys/class/block/{os.path.basename(node)}/holders"
        if os.path.isdir(holders) and os.listdir(holders):
            raise Refusal(f"{node} is in use by {', '.join(os.listdir(holders))}.")
    try:
        with open("/proc/swaps") as f:
            swaps = {line.split()[0] for line in f.read().splitlines()[1:] if line.strip()}
    except OSError:
        swaps = set()
    if swaps & set(names):
        raise Refusal(f"{dev} has a swap area in use.")
    size = int(info.get("SIZE") or 0)
    if size < need:
        raise Refusal(f"{dev} has {wd.gb(size)}; the installer needs at least {wd.gb(need)}.")
    parts = run(["lsblk", "-lnpo", "NAME,SIZE,FSTYPE,LABEL", real]).splitlines()[1:]
    ident = disk_identity(real)
    if not ident["diskseq"]:
        raise Refusal(f"This kernel doesn't report a disk sequence number for {dev} (Linux 5.15 "
                      "or newer does); without it the erase can't be tied to this disk.")
    return {"node": real, "size": size, "model": (info.get("MODEL") or "").strip(),
            "parts": [p.strip() for p in parts], "ident": ident}


def layout(size):
    """(ESP start, sectors), (HFS+ start, sectors) in 512-byte sectors."""
    total = size // SECTOR
    hfs_start = 40 + ESP_SECTORS + GAP_SECTORS
    hfs_len = (total - 34 - GAP_SECTORS - hfs_start) // 8 * 8
    return (40, ESP_SECTORS), (hfs_start, hfs_len)


def bless(node, cnid, size):
    """Set finderInfo[0] (blessed system folder) and [5] (macOS folder) in the
    HFS+ volume header and its alternate, 1024 bytes before the end."""
    fd = os.open(node, os.O_RDWR | os.O_SYNC)
    try:
        for off in (1024, size - 1024):
            h = bytearray(os.pread(fd, 512, off))
            if h[:2] not in (b"H+", b"HX"):
                raise Refusal(f"No HFS+ volume header at {off} on {node}.")
            fi = list(struct.unpack(">8I", h[0x50:0x70]))
            fi[0] = fi[5] = cnid
            h[0x50:0x70] = struct.pack(">8I", *fi)
            os.pwrite(fd, bytes(h), off)
        os.fsync(fd)
    finally:
        os.close(fd)


# ------------------------------------------------------------------ writing


def stream(f, m, dest, progress=print, retries=20):
    """Copy the full InstallAssistant.pkg into `dest` in CHUNK pieces.

    Apple's InstallAssistant.pkg is a polyglot pkgdmg (xar pkg header/signature
    at the front, the inner SharedSupport.dmg member in the middle, and a
    trailing koly pkgdmg footer at the end). Apple's postinstall script copies
    the entire .pkg as Contents/SharedSupport/SharedSupport.dmg, and
    OSISVerifyBaseSystemOperation rejects the file if the xar prefix or pkgdmg
    footer is stripped.

    Hashes both the full file (returned for read-back verification) and the
    inner SharedSupport.dmg byte range (checked against the xar TOC SHA-1); a
    dropped connection resumes where it stopped."""
    h_pkg = hashlib.sha1()
    h_member = hashlib.sha1()
    m_start, m_end = m["offset"], m["offset"] + m["length"]
    done, last, total = 0, -1, f.size
    t0 = time.monotonic()
    with open(dest, "wb") as out:
        while done < total:
            n = min(CHUNK, total - done)
            for attempt in range(retries + 1):
                try:
                    data = f.pread(done, n)
                    if len(data) != n:
                        raise R.RemoteError(f"short read {len(data)} != {n}")
                    break
                except (R.RemoteError, OSError, urllib.error.URLError) as e:
                    if attempt == retries:
                        raise Refusal(f"The download stopped at {done} of {total} bytes: {e}. "
                                      "Run it again to start over.") from e
                    time.sleep(min(60, 2 ** attempt))
            h_pkg.update(data)
            lo = max(done, m_start)
            hi = min(done + n, m_end)
            if lo < hi:
                h_member.update(data[lo - done:hi - done])
            out.write(data)
            done += n
            pct = done * 100 // total
            if pct != last and pct % 5 == 0:
                rate = done / max(time.monotonic() - t0, 1e-6) / 1e6
                progress(f"  SharedSupport.dmg {pct:3d}%  ({done / 1e9:.1f} of {total / 1e9:.1f} GB, "
                         f"{rate:.0f} MB/s)")
                last = pct
        out.flush()
        os.fsync(out.fileno())
    if h_member.hexdigest() != m["sha1"]:
        raise Refusal("SharedSupport.dmg doesn't match the package's checksum; the disk is not "
                      "usable. Run it again.")
    return h_pkg.hexdigest()


def sha1_file(path):
    h = hashlib.sha1()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(CHUNK), b""):
            h.update(block)
    return h.hexdigest()


def plist_bytes(obj):
    return plistlib.dumps(obj, fmt=plistlib.FMT_XML)


def populate(root, app, entries, boot, info, shared, f, progress=print):
    """Fill the mounted HFS+ volume. Returns (CNID to bless, full pkg SHA-1)."""
    progress(f"Writing {app} ...")
    extract(entries, root)
    ss = os.path.join(root, app, "Contents", "SharedSupport")
    os.makedirs(ss, exist_ok=True)
    progress("Downloading SharedSupport.dmg into it (checked against the package's SHA-1) ...")
    pkg_sha1 = stream(f, shared, os.path.join(ss, "SharedSupport.dmg"), progress)
    cookie = {"AppName": app, "ProductBuildVersion": info["build"],
              "ProductVersion": info["version"]}
    files = {".IAPhysicalMedia": plist_bytes(cookie), ".metadata_never_index": b""}
    for n in ("SystemVersion.plist", "PlatformSupport.plist"):
        files[f"System/Library/CoreServices/{n}"] = boot[n]
    for n in BOOT_FILES:
        files[f"restore/{n}"] = boot[n]
    icon = os.path.join(root, app, "Contents", "Resources", "InstallAssistant.icns")
    if os.path.isfile(icon):
        with open(icon, "rb") as fi:
            files[".VolumeIcon.icns"] = fi.read()
    for rel, data in files.items():
        path = os.path.join(root, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as fo:
            fo.write(data)
    os.sync()
    return os.stat(os.path.join(root, "System", "Library", "CoreServices")).st_ino, pkg_sha1


def write_media(desc, f, toc, app, entries, boot, info, verify=True, progress=print,
                mkfs="mkfs.hfsplus"):
    """Erase the disk check_device described and write the installer disk.
    Every destructive step first checks it is still that same disk (kernel
    identity), and goes through its by-diskseq path when udev has one."""
    vol_name = app[:-len(".app")]
    (es, el), (hs, hl) = layout(desc["size"])
    table = (f"label: gpt\nfirst-lba: 34\n"
             f"start={es}, size={el}, type={ESP_TYPE}, name=\"EFI System Partition\"\n"
             f"start={hs}, size={hl}, type={HFS_TYPE}, name=\"{vol_name}\"\n")
    dev = disk_path(desc)
    # Hold the whole disk open and locked for the whole write. The open
    # descriptor pins this attachment's device numbers (see
    # held_is_confirmed), so the tools below, which open the disk and its
    # partitions by path, can only reach the confirmed disk; and udev doesn't
    # re-read the partition table of a flock()ed disk (as `udevadm lock`),
    # which would otherwise drop a partition node mid-write.
    lock = os.open(dev, os.O_RDONLY | os.O_CLOEXEC)
    try:
        held_is_confirmed(lock, desc, "locking it")
        fcntl.flock(lock, fcntl.LOCK_EX)
        return _write_locked(lock, desc, dev, f, toc, app, entries, boot, info, verify, progress,
                             mkfs, table, vol_name, el, hl)
    finally:
        os.close(lock)
        run(["udevadm", "settle", "--timeout=10"], check=False)


def _write_locked(lock, desc, dev, f, toc, app, entries, boot, info, verify, progress, mkfs, table,
                  vol_name, el, hl):
    progress(f"Erasing {desc['node']}: GPT, EFI (200 MiB), HFS+ \"{vol_name}\" "
             f"({wd.gb(hl * SECTOR)}) ...")
    held_is_confirmed(lock, desc, "erasing")
    run(["wipefs", "-a", dev])
    held_is_confirmed(lock, desc, "partitioning")
    run(["sfdisk", "--no-reread", "--no-tell-kernel", dev], input=table)
    held_is_confirmed(lock, desc, "re-reading the partitions")
    run(["partx", "-u", dev], check=False)
    # No udevadm settle here: udev postpones this disk's events while we
    # hold the lock; part_path waits for the kernel's partition nodes.
    p1, p2 = part_path(desc, 1), part_path(desc, 2)
    for p, want in ((p1, el), (p2, hl)):
        got = int(run(["blockdev", "--getsize64", p]).strip())
        if got != want * SECTOR:
            raise Refusal(f"{p} is {got} bytes after partitioning, planned {want * SECTOR}.")
    held_is_confirmed(lock, desc, "formatting")
    run(["mkfs.vfat", "-F", "32", "-n", "EFI", p1])
    held_is_confirmed(lock, desc, "formatting the HFS+ volume")
    run([mkfs, "-v", vol_name, p2])
    mnt = tempfile.mkdtemp(prefix="aurora-media-")
    try:
        run(["mount", "-t", "hfsplus", "-o", "rw", p2, mnt])
        try:
            cnid, pkg_sha1 = populate(mnt, app, entries, boot, info, toc["SharedSupport.dmg"], f,
                                      progress)
        finally:
            run(["umount", mnt])
        held_is_confirmed(lock, desc, "blessing")
        bless(part_path(desc, 2), cnid, hl * SECTOR)
        progress(f"Blessed /System/Library/CoreServices (CNID {cnid}).")
        if verify:
            progress("Reading SharedSupport.dmg back from the disk ...")
            run(["mount", "-t", "hfsplus", "-o", "ro", p2, mnt])
            try:
                got = sha1_file(os.path.join(mnt, app, "Contents", "SharedSupport",
                                             "SharedSupport.dmg"))
                with open(os.path.join(mnt, ".IAPhysicalMedia"), "rb") as fc:
                    cookie = plistlib.load(fc)
            finally:
                run(["umount", mnt])
            if got != pkg_sha1:
                raise Refusal(f"Read back SharedSupport.dmg sha1 {got}, expected "
                              f"{pkg_sha1}: the disk is not usable.")
            if cookie.get("ProductBuildVersion") != info["build"]:
                raise Refusal("The read-back .IAPhysicalMedia doesn't name the build.")
            progress(f"Read back: SharedSupport.dmg sha1 {got} matches.")
    finally:
        os.rmdir(mnt)
    run(["sync"])
    return {"esp": p1, "volume": p2, "name": vol_name, "cnid": cnid}


# ------------------------------------------------------------------ command


def needed(toc, payload_bytes, pkg_size=0):
    """Smallest disk: the layout's fixed parts, SharedSupport (full pkgdmg), the app."""
    fixed = (40 + ESP_SECTORS + 2 * GAP_SECTORS + 34) * SECTOR
    return fixed + max(pkg_size, toc["SharedSupport.dmg"]["length"]) + payload_bytes + SLACK


def find_tool(name, extra=()):
    for d in list(extra) + os.environ.get("PATH", "/usr/sbin:/usr/bin").split(":") + ["/usr/sbin", "/sbin"]:
        p = os.path.join(d, name)
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    return None


def system_disks():
    """The disks this system runs from: those under /, /boot and /boot/efi."""
    out = set()
    for mp in ("/", "/boot", "/boot/efi"):
        src = run(["findmnt", "-no", "SOURCE", mp], check=False).strip().split("[")[0]
        if not src.startswith("/dev/"):
            continue
        for line in run(["lsblk", "-lnspo", "NAME,TYPE", src], check=False).splitlines():
            name, _, kind = line.strip().rpartition(" ")
            if kind == "disk":
                out.add(name.strip())
    return out


def hfsplus_ready():
    """None when the kernel can mount HFS+ (loading the module if needed),
    else why not."""
    def listed():
        try:
            with open("/proc/filesystems") as f:
                return any(line.split()[-1] == "hfsplus" for line in f if line.strip())
        except OSError:
            return False
    if not listed():
        run(["modprobe", "hfsplus"], check=False)
    return None if listed() else "this kernel can't mount HFS+ (no hfsplus module)"
