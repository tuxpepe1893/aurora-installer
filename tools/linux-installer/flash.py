# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Explicit desktop-only transfer of a reviewed Linux installer image to a USB stick."""
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import struct
import subprocess
import sys

import catalog
import media
from catalog import GIB, MIB, Refusal, require

sys.path.insert(0, str(catalog.ROOT / "tools/restore"))
try:
    import installer_media as storage
finally:
    sys.path.pop(0)
wd = storage.wd
SECTOR = 512
BACKUP = 33 * SECTOR
CHUNK = 4 * MIB
BLKGETSIZE64, BLKSSZGET, BLKROGET = 0x80081272, 0x1268, 0x125E
BLKFLSBUF, BLKRRPART = 0x1261, 0x125F


def _digest(data):
    return hashlib.sha256(data).hexdigest()


def _read(fd, pos, size):
    data = os.pread(fd, size, pos)
    require(len(data) == size, "short read while verifying installer media")
    return data


def _table(fd, size):
    class Reader:
        def read(self, pos, length):
            require(0 <= pos < size and 0 < length <= size - pos, "invalid GPT metadata location")
            return _read(fd, pos, length)
    table = wd.gpt_load(Reader(), SECTOR, size)
    p, b = table["primary"], table["backup"]
    end = size // SECTOR - 1
    require(size % SECTOR == 0 and p and b and p["my"] == b["alt"] == 1
            and b["my"] == p["alt"] == end and p["entries"] == 2 and b["entries"] == end - 32
            and p["n"] == b["n"] == 128 and p["size"] == b["size"] == 92
            and p["guid"] == b["guid"] != bytes(16) and p["array"] == b["array"]
            and 34 <= p["first"] == b["first"] <= 2048 and p["last"] == b["last"] == end - 33,
            "both standard installer GPT copies must agree")
    mbr = _read(fd, 0, SECTOR)
    require(mbr[510:] == b"\x55\xaa" and mbr[450] == 0xee and not any(mbr[462:510])
            and struct.unpack_from("<II", mbr, 454) == (1, min(end, 0xffffffff)),
            "a single protective MBR entry is required")
    return mbr, table


def _image_layout(fd, size):
    mbr, table = _table(fd, size)
    a, b = map(wd.entry_info, table["entries"][:2])
    if a["name"] == media.PICKER_NAME:
        _picker_layout(fd, size, table, a)
        return mbr, table
    require(not any(table["primary"]["array"][256:]) and a["name"] == "AURORA_EFI"
            and a["type"].lower() == media.ESP and b["name"] == "AURORA_MEDIA"
            and b["type"].lower() == media.LINUX and a["first"] == 2048
            and a["last"] + 1 == b["first"] and (b["last"] + 1) * SECTOR + MIB == size
            and a["uuid"] != b["uuid"] and catalog.canonical_uuid(a["uuid"].lower()),
            "expected an Aurora two-partition installer image")
    offset = b["first"] * SECTOR
    media.layout(offset - MIB, size - offset - MIB, b["uuid"].lower())
    fat = _read(fd, MIB, SECTOR)
    ext = _read(fd, offset + 1024, 1024)
    require(fat[510:] == b"\x55\xaa" and fat[82:90] == b"FAT32   "
            and fat[71:82].rstrip() == b"AURORA_EFI" and ext[56:58] == b"\x53\xef"
            and ext[120:136].rstrip(b"\0") == b"AURORA_MEDIA", "unexpected installer filesystems")
    return mbr, table


def _picker_layout(fd, size, table, part):
    """Startup Options needs a normal, visible FAT32 volume, with no bootable EFI partition."""
    sectors = part["last"] - part["first"] + 1
    require(not any(table["primary"]["array"][128:]) and part["attrs"] == 0
            and part["type"].lower() == media.PICKER_TYPE and part["first"] == 2048
            and sectors * SECTOR + 2 * MIB == size and 128 * MIB <= sectors * SECTOR <= 24 * GIB
            and catalog.canonical_uuid(part["uuid"].lower()), "incorrect picker USB geometry")
    fat = _read(fd, MIB, SECTOR)
    require(fat[510:] == b"\x55\xaa" and fat[82:90] == b"FAT32   "
            and fat[71:82].rstrip() == media.PICKER_LABEL.encode("ascii")
            and struct.unpack_from("<H", fat, 11)[0] == SECTOR
            and struct.unpack_from("<II", fat, 28) == (2048, sectors)
            and fat[16] == 2 and fat[13] in (1, 2, 4, 8, 16, 32, 64, 128)
            and struct.unpack_from("<I", fat, 44)[0] == 2
            and struct.unpack_from("<H", fat, 50)[0] == 6
            and fat == _read(fd, MIB + 6 * SECTOR, SECTOR), "unexpected picker FAT32 volume")
    reserved = struct.unpack_from("<H", fat, 14)[0]
    table_size = struct.unpack_from("<I", fat, 36)[0]
    root = reserved + 2 * table_size
    require(reserved >= 8 and table_size > 0 and root + 8 <= sectors,
            "invalid picker directory location")
    records = _read(fd, MIB + root * SECTOR, 4096)
    require(b"IAPHYS~1   " in records and b"INSTAL~1APP" in records and b"IMAGES     " in records,
            "missing picker marker, application or payload directory")


@contextlib.contextmanager
def _source(path, expected):
    require(isinstance(expected, str) and re.fullmatch("[0-9a-f]{64}", expected),
            "supply the previously recorded image SHA-256")
    path = Path(path)
    require(stat.S_ISREG(path.lstat().st_mode), "expected a regular installer image")
    with catalog.regular(path, 28 * GIB) as source:
        fd = source.fileno()
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        initial = os.fstat(fd)
        size = initial.st_size
        require(130 * MIB <= size <= 28 * GIB and size % MIB == 0, "invalid installer image size")
        chunks = []
        digest = hashlib.sha256()
        for pos in range(0, size, CHUNK):
            data = _read(fd, pos, min(CHUNK, size - pos))
            digest.update(data)
            chunks.append(_digest(data))
        require(digest.hexdigest() == expected, "installer image SHA-256 does not match the build")
        mbr, table = _image_layout(fd, size)
        require(initial.st_ctime_ns == os.fstat(fd).st_ctime_ns and os.path.samestat(initial, path.stat()),
                "installer image changed during validation")
        yield {"fd": fd, "size": size, "chunks": chunks, "mbr": mbr, "table": table,
               "sha256": expected, "ctime": initial.st_ctime_ns}


def _metadata(source, capacity):
    """Relocate the backup GPT, extending only the usable range, never a filesystem."""
    table = source["table"]
    mbr = bytearray(source["mbr"])
    require(capacity >= source["size"] and capacity % SECTOR == 0, "USB size is unsuitable")
    end = capacity // SECTOR - 1
    struct.pack_into("<I", mbr, 458, min(end, 0xffffffff))

    def header(which, own, peer, entries):
        old = table[which]
        raw = bytearray(old["raw"])
        struct.pack_into("<Q", raw, 48, end - 33)
        return wd._header_bytes(dict(old, raw=raw), SECTOR, own, peer, entries, old["crc"])

    prefix = bytes(mbr) + header("primary", 1, end, 2)
    tail = table["backup"]["array"] + header("backup", end, 1, end - 32)
    return prefix, tail


def _transfer(source, fd, size, check, flush, progress=None):
    """Verify every source chunk again before writing and all adjusted bytes afterwards."""
    prefix, tail = _metadata(source, size)
    require(os.fstat(source["fd"]).st_ctime_ns == source["ctime"], "source changed before writing")
    expected = hashlib.sha256()
    stop = min(source["size"], size - BACKUP)
    total = stop + BACKUP
    for pos, want in zip(range(0, source["size"], CHUNK), source["chunks"], strict=True):
        data = _read(source["fd"], pos, min(CHUNK, source["size"] - pos))
        require(_digest(data) == want, "source image changed during transfer")
        if pos == 0:
            data = prefix + data[len(prefix):]
        if pos + len(data) == source["size"]:
            # The old backup is stale on a larger disk. Do not leave a third GPT.
            data = data[:-BACKUP] + bytes(min(BACKUP, size - source["size"]))
        check()
        require(os.pwrite(fd, data, pos) == len(data), "short USB write")
        expected.update(data)
        if progress:
            progress("Writing", pos + len(data), total)
    check()
    require(os.pwrite(fd, tail, size - BACKUP) == len(tail), "short backup GPT write")
    expected.update(tail)
    os.fsync(fd)
    flush()
    if progress:
        progress("Writing", total, total)
    digest = hashlib.sha256()
    for pos in range(0, stop, CHUNK):
        check()
        data = _read(fd, pos, min(CHUNK, stop - pos))
        digest.update(data)
        if progress:
            progress("Reading back", pos + len(data), total)
    digest.update(_read(fd, size - BACKUP, BACKUP))
    require(digest.digest() == expected.digest(), "full USB digest readback failed")
    mbr, table = _table(fd, size)
    require(mbr == prefix[:SECTOR] and table["primary"]["raw"] == prefix[SECTOR:]
            and table["entries"] == source["table"]["entries"]
            and table["backup"]["raw"] == tail[-SECTOR:], "relocated USB GPT did not verify")
    check()
    if progress:
        progress("Reading back", total, total)
    return digest.hexdigest()


def _guard(rows, path, minimum, busy):
    """No bootable disk, encrypted storage, active device, or recovery media."""
    require(rows and rows[0]["path"] == path and rows[0]["type"] == "disk"
            and rows[0]["tran"] == "usb" and rows[0]["rm"] is True
            and rows[0]["log-sec"] == SECTOR and rows[0]["size"] >= minimum
            and rows[0]["size"] % SECTOR == 0, "select a sufficiently large removable 512-byte USB disk")
    for n, row in enumerate(rows):
        require(not n or (row["type"] == "part" and row["pkname"] in (path, Path(path).name)
                          and re.fullmatch(re.escape(path) + "[1-9][0-9]*", row["path"])),
                "unexpected device under the USB disk")
        require(row["ro"] is False and not any(row["mountpoints"]) and row["maj:min"] not in busy,
                "mounted, protected, active or read-only storage")
        require(not any((row[key] or "").strip().upper() == "AURORA_SEC"
                        for key in ("label", "partlabel")), "AURORA_SEC recovery media is protected")
        require((row["parttype"] or "").lower() not in
                (media.ESP, wd.XBOOTLDR.lower(), "0xef", "0x82",
                 "0657fd6d-a4ab-43c4-84e5-0933c84b4f4f")
                and row["partflags"] in (None, "", "0x0", "0")
                and row["fstype"] in (None, "", "vfat", "ntfs", "exfat", "ext4"),
                "boot, swap, encrypted or unsupported storage is protected")


def _active():
    busy = {line.split()[2] for line in Path("/proc/self/mountinfo").read_text().splitlines()}
    swaps = Path("/proc/swaps").read_text().splitlines()
    for row in swaps[1:]:
        node = os.stat(row.split()[0].replace("\\040", " "))
        dev = node.st_rdev if stat.S_ISBLK(node.st_mode) else node.st_dev
        busy.add(f"{os.major(dev)}:{os.minor(dev)}")
    for device in Path("/sys/fs/btrfs").glob("*/devices/*/dev"):
        busy.add(device.read_text().strip())
    return busy


def _probe(path, minimum):
    require(re.fullmatch("/dev/sd[a-z]+", path) and stat.S_ISBLK(os.lstat(path).st_mode),
            "select the canonical /dev/sdX USB whole disk")
    dev, seq = storage.kernel_identity(path)
    parent = (Path("/sys/dev/block") / dev).resolve(strict=True)
    require(seq and seq.isdecimal() and int(seq) > 0 and parent.name == Path(path).name
            and any(re.fullmatch("usb[0-9]+", x) for x in parent.parts)
            and not (parent / "partition").exists(), "cannot confirm an attached USB disk")
    fields = ("PATH,TYPE,TRAN,SIZE,RO,RM,LOG-SEC,PARTTYPE,PARTLABEL,PARTFLAGS,LABEL,FSTYPE,"
              "PARTUUID,UUID,MOUNTPOINTS,MAJ:MIN,MODEL,SERIAL,WWN,PKNAME")
    rows = json.loads(media.run("lsblk", "--json", "--list", "--paths", "--bytes",
                               "--output", fields, path))["blockdevices"]
    names = {path, *("/dev/" + f.parent.name for f in parent.glob("*/partition"))}
    _guard(rows, path, minimum, _active())
    require(len(names) == len(rows) and names == {r["path"] for r in rows},
            "USB partition inventory mismatch")
    for row in rows:
        node = row["path"]
        number, _ = storage.kernel_identity(node)
        sysfs = (Path("/sys/dev/block") / number).resolve(strict=True)
        require(number == row["maj:min"] and (sysfs == parent or sysfs.parent == parent)
                and not any((sysfs / "holders").iterdir()), "USB device in use or identity changed")
        probe = subprocess.run(["blkid", "-p", "-o", "export", node], env=media.ENV,
                               stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
        require(probe.returncode in (0, 2) and not probe.stderr,
                "unrecognized or ambiguous device metadata")
        require(b"AURORA_SEC" not in probe.stdout.upper(), "AURORA_SEC recovery media is protected")
        # Compare the fresh kernel probe to the udev inventory. A missing or
        # stale filesystem or boot flag must not evade the refusal above.
        direct = dict(line.split("=", 1) for line in probe.stdout.decode().splitlines() if "=" in line)
        require(direct.get("TYPE") == row["fstype"]
                and (direct.get("PART_ENTRY_TYPE") or "").lower() == (row["parttype"] or "").lower()
                and direct.get("PART_ENTRY_FLAGS") in (None, "0", "0x0"),
                "stale USB metadata or bootable partition")
        row["probe_digest"] = _digest(probe.stdout)
    require(storage.kernel_identity(path) == (dev, seq), "USB attachment changed")
    return {"node": path, "size": rows[0]["size"], "ident": {"dev": dev, "diskseq": seq},
            "boot": Path("/proc/sys/kernel/random/boot_id").read_text().strip(), "rows": rows}


def _review(source, desc):
    point = {"device": desc["node"], "device_bytes": desc["size"],
             "image_bytes": source["size"], "image_sha256": source["sha256"],
             "partitions": len(desc["rows"]) - 1,
             "model": re.sub(r"[^A-Za-z0-9 ._:+/-]", "?", desc["rows"][0]["model"] or "")[:64]}
    point["plan_sha256"] = _digest(media.encoded(["aurora-usb-v1", point, desc]))
    return point


def _desktop():
    require(sys.platform == "linux" and os.geteuid() == 0 and not Path("/etc/aurora-live.json").exists(),
            "USB preparation requires a Linux desktop with administrative access")


def plan(image, device, image_sha256):
    """Read-only. Bind the reviewed image to one idle attachment on this boot."""
    _desktop()
    with _source(image, image_sha256) as source:
        return _review(source, _probe(os.fspath(device), source["size"]))


def write(image, device, image_sha256, plan_sha256):
    """The only entry point that opens a USB device for writing."""
    _desktop()
    require(sys.stdin.isatty() and sys.stdout.isatty(), "use an interactive terminal")
    with _source(image, image_sha256) as source:
        path = os.fspath(device)
        desc = _probe(path, source["size"])
        point = _review(source, desc)
        require(plan_sha256 == point["plan_sha256"], "USB or image changed. Make a new plan")
        print(f"Erase {path} ({point['model']}, {desc['size']} bytes, {point['partitions']} partitions).")
        print("All existing files will be lost. This is not a secure erase.")
        phrase = f"ERASE {path} {plan_sha256[:16]}"
        require(input(f"Type {phrase} to continue\n") == phrase, "cancelled")
        fd = os.open(path, os.O_RDWR | os.O_EXCL | os.O_CLOEXEC | os.O_NOFOLLOW)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            def check():
                storage.held_is_confirmed(fd, desc, "USB transfer")
            check()
            require(struct.unpack("=Q", fcntl.ioctl(fd, BLKGETSIZE64, bytes(8)))[0] == desc["size"]
                    and struct.unpack("=I", fcntl.ioctl(fd, BLKSSZGET, bytes(4)))[0] == SECTOR
                    and not any(fcntl.ioctl(fd, BLKROGET, bytes(4)))
                    and _probe(path, source["size"]) == desc,
                    "USB geometry or inventory changed while waiting for confirmation")
            last = None

            def progress(stage, done, total):
                nonlocal last
                value = (stage, done * 20 // total)
                if value != last:
                    print(f"{stage} USB image {value[1] * 5}%", file=sys.stderr, flush=True)
                    last = value

            try:
                measured = _transfer(source, fd, desc["size"], check,
                                     lambda: fcntl.ioctl(fd, BLKFLSBUF), progress)
                fcntl.ioctl(fd, BLKRRPART)
                check()
            except BaseException:
                print("STOP. The USB write is unconfirmed. Do not boot from this device.", file=sys.stderr)
                raise
        finally:
            os.close(fd)
    return dict(point, verified=True, written_sha256=measured)
