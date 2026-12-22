# SPDX-License-Identifier: MIT
"""Plan a second installation in an unused gap. Never select an existing filesystem."""
import contextlib
import fcntl
import hashlib
import os
from pathlib import Path
import re
import stat
import struct
import sys
import tempfile
import shutil
import subprocess
import uuid

import catalog
import media
from catalog import MIB, GIB, require, Refusal

sys.path.insert(0, str(catalog.ROOT / "tools/whole-disk"))
import aurora_whole_disk as wd  # noqa: E402

BASE = Path("/sys/firmware/devicetree/base")
# Only an incomplete installation carries this type. Never select by label alone.
STAGING = "F1DB5869-E495-4B22-9FBA-A81E05363B3C"
NAMES = ("EFI", "Boot", "Root")
TYPES = (wd.EFI, wd.LINUX, wd.LINUX)


def _dt(file):
    if not file.exists():
        return None
    value = file.read_bytes()
    require(len(value) <= 256 and b"\0" not in value.rstrip(b"\0"), "invalid device tree field")
    return value.rstrip(b"\0").decode("ascii")


def detect(base=BASE):
    """No disk opens. Hide serials, machine names, secrets and volume IDs in the CLI."""
    compatible = (base / "compatible").read_bytes().decode("ascii").rstrip("\0").split("\0")
    require(len(compatible) >= 2 and re.fullmatch("apple,j[0-9]{3,4}[a-z]{0,2}", compatible[0])
            and re.fullmatch("apple,t[0-9]{4}", compatible[1]), "unsupported Apple silicon device tree")
    chosen = base / "chosen"
    boot = _dt(chosen / "u-boot,version")
    values = {_dt(chosen / f"{name},efi-system-partition") for name in ("aurora", "asahi")}
    values.discard(None)
    values = {v.lower() for v in values}
    primary = next(iter(values)) if len(values) == 1 and boot else None
    group = (_dt(chosen / "apfs-preboot-uuid") or "").lower()
    return {
        "board": compatible[0][6:], "chip": compatible[1][6:],
        "group": group if catalog.canonical_uuid(group) else None,
        "primary": primary if catalog.canonical_uuid(primary) else None,
        "policy": _dt(chosen / "aurora,boot-security/policy"),
        "trial": any((chosen / f"{name},trial").exists() for name in ("aurora", "asahi")),
        "uboot": boot, "os_firmware": _dt(chosen / "aurora,os-fw-version")
        or _dt(chosen / "asahi,os-fw-version"),
    }


def admit(facts):
    require((facts["board"], facts["chip"]) == ("j313", "t8103"),
            "initial side-by-side deployment targets the M1 MacBook Air only")
    require(facts["primary"] and facts["uboot"] and facts["policy"] == "off"
            and facts["trial"] is False, "requires an existing, non-enforcing U-Boot installation "
            "with an unambiguous EFI handoff and no trial. Keep existing boot security unchanged")


class Disk:
    """One held descriptor, including when the kernel reuses a device name."""
    def __init__(self, fd, sector):
        self.fd = fd
        self.ss = sector
        self.size = os.lseek(fd, 0, os.SEEK_END)
        require(sector == 4096 and self.size % sector == 0, "expected native Apple 4 KiB sectors")

    def read(self, off, n):
        require(0 <= off < self.size and 0 < n <= self.size - off, "invalid GPT offset")
        data = os.pread(self.fd, n, off)
        require(len(data) == n, "short GPT read")
        return data

    def write(self, off, data):
        # Only the GPT writer has access to this interface.
        require((self.ss <= off and off + len(data) <= 6 * self.ss)
                or (self.size - 5 * self.ss <= off and off + len(data) <= self.size),
                "unexpected GPT metadata location")
        require(os.pwrite(self.fd, data, off) == len(data), "short GPT write")

    def sync(self):
        os.fsync(self.fd)

    def table(self):
        t = wd.gpt_load(self, self.ss, self.size)
        a, b = t["primary"], t["backup"]
        end = self.size // self.ss - 1
        require(a and b and a["my"] == b["alt"] == 1 and b["my"] == a["alt"] == end
                and a["entries"] == 2 and b["entries"] == end - 4
                and a["n"] == b["n"] == 128 and a["guid"] == b["guid"] != bytes(16)
                and a["array"] == b["array"]
                and 6 <= a["first"] == b["first"] <= a["last"] == b["last"] < end - 4,
                "both 128-entry Apple GPT copies must agree")
        return t

    def commit(self, old, entries):
        actual = self.table()
        require(old == actual, "partition map changed since review")
        partitions(entries, actual["primary"])
        wd.gpt_store(self, actual, entries)
        result = self.table()
        require(result["entries"] == entries and result["primary"]["guid"] == old["primary"]["guid"],
                "partition map readback failed")
        return result


def partitions(entries, header):
    """Represent both kernel and GPT coordinates in bytes for placement checks."""
    used = []
    for n, raw in enumerate(entries, 1):
        if not raw.strip(b"\0"):
            continue
        item = wd.entry_info(raw)
        require(raw[:16] != bytes(16) and raw[16:32] != bytes(16)
                and header["first"] <= item["first"] <= item["last"] <= header["last"],
                "malformed partition record")
        used.append({"number": n, "start": item["first"] * 4096, "end": (item["last"] + 1) * 4096,
                     "uuid": item["uuid"].lower(), "type": item["type"], "name": item["name"]})
    used.sort(key=lambda p: p["start"])
    require(len({p["uuid"] for p in used}) == len(used)
            and all(l["end"] <= r["start"] for l, r in zip(used, used[1:])),
            "duplicate identity or overlapping partitions")
    return used


def marker(raw):
    return hashlib.sha256(media.encoded(raw)).hexdigest()


def _uuid(seed, field):
    return str(uuid.UUID(bytes=hashlib.sha256(f"{seed}/{field}".encode()).digest()[:16], version=4))


def plan(t, facts, sizes, ids, payload_digest, total_mib, manifest):
    """Pin an add-only transaction to the original GPT, geometry, firmware and payload."""
    admit(facts)
    require(type(total_mib) is int and 32 * 1024 <= total_mib <= 4 * 1024 * 1024,
            "select at least 32 GiB for Fedora")
    total = total_mib * MIB
    require(total >= sum(sizes) + 8 * GIB, "insufficient expansion space for Fedora")
    header = t["primary"]
    rows = partitions(t["entries"], header)
    primary = facts["primary"]
    pending = [p for p in rows if p["type"] == STAGING]
    saved = [p for p in rows if p["type"] != STAGING]
    require(len(saved) >= 6 and saved[0]["type"] == wd.ISC and saved[-1]["type"] == wd.RECOVERY
            and sum(p["type"] == wd.ISC for p in saved) == 1
            and sum(p["type"] == wd.RECOVERY for p in saved) == 1,
            "Apple iSC and System Recovery must remain at the disk boundaries")
    index = next((n for n, p in enumerate(saved) if p["uuid"] == primary), -1)
    require(index >= 2 and [p["type"] for p in saved[index-1:]] ==
            [wd.APFS, wd.EFI, wd.LINUX, wd.LINUX, wd.RECOVERY],
            "unrecognized primary startup, ESP, Boot, Root and Recovery layout")
    start = (saved[-2]["end"] + MIB - 1) // MIB * MIB
    available = saved[-1]["start"] // MIB * MIB - start
    require(available >= total, f"only {max(available, 0) / GIB:.2f} GiB unallocated before "
            f"System Recovery. Need {total / GIB:.2f} GiB. No partition was resized")
    base = list(t["entries"])
    for p in pending:
        base[p["number"] - 1] = bytes(wd.ENTRY)
    seed = marker([header["guid"].hex(), hashlib.sha256(b"".join(base)).hexdigest(),
                   header["first"], header["last"], facts, total_mib, payload_digest, manifest])
    identity = {name: _uuid(seed, name) for name in ("efi", "boot", "root", "bootfs", "rootfs")}
    serial = seed[:8].upper()
    identity["serial"] = serial[:4] + "-" + serial[4:]
    require(identity["serial"] not in ("0000-0000", ids["esp_serial"])
            and identity["bootfs"] != ids["boot_uuid"] and identity["rootfs"] != ids["root_uuid"],
            "new filesystem identity collision")
    ops = []
    for name, length in zip(NAMES, (sizes[0], sizes[1], total - sizes[0] - sizes[1])):
        ops.append(("add", start, length, STAGING, f"Aurora staging {name}", identity[name.lower()]))
        start += length
    new = wd.gpt_apply(base, 4096, ops, header["first"], header["last"])
    if pending:
        require(t["entries"] == new, "incomplete installation differs from this plan. Preserve it for review")
    proposed = partitions(new, header)
    targets = [p for p in proposed if p["type"] == STAGING]
    require(len(targets) == 3 and all(p in proposed for p in saved), "an existing partition would change")
    final = list(new)
    for p, kind, name in zip(targets, TYPES, NAMES):
        pos = p["number"] - 1
        record = bytearray(new[pos])
        record[:16] = uuid.UUID(kind).bytes_le
        record[56:] = f"Fedora {name}".encode("utf-16-le").ljust(72, b"\0")
        final[pos] = bytes(record)
    return {"digest": seed, "resume": bool(pending), "staged": new, "final": final, "before": base,
            "targets": targets, "identity": identity, "primary": primary, "source_ids": ids}


SYS = Path("/sys/class/block")


def physical(facts):
    """Resolve using the running firmware handoff. Never take a raw target from the CLI."""
    admit(facts)
    matches = []
    for item in SYS.glob("*/partition"):
        part = item.parent
        if not re.fullmatch("nvme[0-9]+n[0-9]+p[0-9]+", part.name):
            continue
        node = Path("/dev") / part.name
        if attributes(node).get("PART_ENTRY_UUID", "").lower() == facts["primary"]:
            matches.append(part.resolve().parent)
    require(len(matches) == 1 and "platform" in matches[0].parts
            and re.fullmatch("nvme[0-9]+n[0-9]+", matches[0].name)
            and (matches[0] / "removable").read_text().strip() == "0",
            "the primary ESP must resolve to one internal Apple NVMe namespace")
    return Path("/dev") / matches[0].name


def power_guard():
    supplies = list(Path("/sys/class/power_supply").iterdir())
    require(any((p / "online").is_file() and (p / "online").read_text().strip() == "1"
                for p in supplies) and any((p / "type").read_text().strip() == "Battery"
                and int((p / "capacity").read_text()) >= 30
                and (p / "status").read_text().strip() != "Discharging" for p in supplies),
            "connect external power and charge the Mac to at least 30 percent")


def attributes(node):
    result = subprocess.run(["blkid", "-p", "-o", "export", node], env=media.ENV,
                            capture_output=True, check=False, timeout=20)
    require(result.returncode in (0, 2), "ambiguous filesystem signature or failed partition probe")
    entries = (line.split(b"=", 1) for line in result.stdout.splitlines() if b"=" in line)
    return {name.decode("ascii"): value.decode("ascii", errors="replace") for name, value in entries}


def devnum(node):
    st = node.lstat()
    require(stat.S_ISBLK(st.st_mode), "expected a kernel block device")
    return f"{os.major(st.st_rdev)}:{os.minor(st.st_rdev)}"


def geometry(path, rows):
    """Match the kernel's 512-byte units to the GPT's native logical sectors."""
    base = (SYS / path.name).resolve(strict=True)
    require((base / "dev").read_text().strip() == devnum(path), "kernel disk identity changed")
    nodes = {}
    for item in base.glob("*/partition"):
        sub = item.parent
        node = Path("/dev") / sub.name
        n = int(item.read_text())
        require(n not in nodes and (sub / "dev").read_text().strip() == devnum(node),
                "duplicate or stale partition device")
        nodes[n] = node
    require(set(nodes) == {p["number"] for p in rows}, "kernel and GPT partition counts differ")
    for p in rows:
        node = nodes[p["number"]]
        sub = SYS / node.name
        require(int((sub / "start").read_text()) * 512 == p["start"]
                and int((sub / "size").read_text()) * 512 == p["end"] - p["start"],
                "kernel and GPT partition boundaries differ")
        info = attributes(node)
        require(info.get("PART_ENTRY_SCHEME") == "gpt"
                and info.get("PART_ENTRY_UUID", "").lower() == p["uuid"],
                "partition identifier changed")
    return nodes


def check_unique(nodes, rows, plan):
    occupied = {r["uuid"]: str(nodes[r["number"]]) for r in rows}
    new_ids = plan["identity"]
    for name in ("efi", "boot", "root"):
        occupied.setdefault(new_ids[name], None)
    ids = plan["source_ids"]
    forbidden = {x.lower() for x in (ids["boot_uuid"], ids["root_uuid"], ids["esp_serial"],
                                      new_ids["bootfs"], new_ids["rootfs"], new_ids["serial"])}
    allowed = {p["uuid"] for p in plan["targets"]}
    found = set()
    listing = catalog.document(media.run("lsblk", "--properties-by", "blkid", "-Jpl",
                                         "-o", "NAME,TYPE,UUID,PARTUUID"))
    for device in listing["blockdevices"]:
        part = (device.get("partuuid") or "").lower()
        fs = (device.get("uuid") or "").lower()
        if part in occupied:
            require(part not in found and occupied[part] == device["name"], "duplicate disk identity")
            found.add(part)
        require(fs not in forbidden or part in allowed, "an existing filesystem would share a Fedora ID")
    require(found == {p["uuid"] for p in rows}, "incomplete kernel partition inventory")


def available(node):
    sys = SYS / node.name
    require((sys / "ro").read_text().strip() == "0" and not any((sys / "holders").iterdir()),
            "new partition is read-only or in use")
    require(all(line.split()[2] != devnum(node) for line in Path("/proc/self/mountinfo").read_text().splitlines()),
            "new partition was mounted by another process")


@contextlib.contextmanager
def mounted(node, kind, options):
    # Never recursively remove a directory at a mount point, including on failed unmount.
    dest = Path(tempfile.mkdtemp(prefix="aurora-target-", dir="/run"))
    try:
        media.run("mount", "-i", "-t", kind, "-o", "nodev,nosuid,noexec," + options, node, dest)
        try:
            require(dest.is_mount(), "mount verification failed")
            if kind != "btrfs":
                require(dest.stat().st_dev == node.lstat().st_rdev, "mounted a different partition")
            else:
                # Btrfs subvolumes use anonymous major numbers.
                table = Path("/proc/self/mountinfo").read_text().splitlines()
                mounts = [r.split(" - ", 1)[1].split() for r in table if r.split()[4] == str(dest)]
                require(len(mounts) == 1 and mounts[0][:2] == ["btrfs", str(node)],
                        "unexpected Fedora Btrfs mount source")
            yield dest
        finally:
            media.run("umount", "-i", dest)
    finally:
        if not dest.is_mount():
            dest.rmdir()


@contextlib.contextmanager
def primary_mount(node, *, mounted_at=None):
    """The desktop space review may only use its already mounted primary ESP."""
    mounts = [r.split() for r in Path("/proc/self/mountinfo").read_text().splitlines()
              if r.split()[2] == devnum(node)]
    if mounts:
        require(len(mounts) == 1 and mounts[0][3] == "/" and mounts[0][4] in ("/boot/efi", "/efi"),
                "primary EFI mount is ambiguous")
        path = Path(mounts[0][4])
        require((mounted_at is None or path == mounted_at)
                and path.stat().st_dev == node.lstat().st_rdev, "wrong EFI mount")
        yield path
    else:
        require(mounted_at is None, "the primary EFI partition is no longer mounted")
        with mounted(node, "vfat", "ro") as root:
            yield root


def primary_state(node, *, mounted_at=None):
    import secondary
    require(attributes(node).get("TYPE") == "vfat", "the primary EFI filesystem is unavailable")
    with primary_mount(node, mounted_at=mounted_at) as root:
        files = ("m1n1/boot.bin", "EFI/BOOT/BOOTAA64.EFI", "vendorfw/firmware.cpio")
        state = {name: media.file_hash(secondary.child(root, name), 512 * MIB) for name in files}
        require(not any((root / "m1n1").glob("boot*.next*")), "finish the primary boot trial first")
        return state


def startup_state(startup, system, primary, facts, *, mounted_at=None):
    """Check the same two Recovery paths and primary boot files before either disk operation."""
    import recovery
    status = recovery.inspect(startup, system, facts)
    return status, primary_state(primary, mounted_at=mounted_at)


@contextlib.contextmanager
def opened(path, write):
    fd = os.open(path, (os.O_RDWR if write else os.O_RDONLY) | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        devnum(path)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        sector = struct.unpack("I", fcntl.ioctl(fd, 0x1268, bytes(4)))[0]  # BLKSSZGET
        disk = Disk(fd, sector)
        require(os.fstat(fd).st_rdev == path.lstat().st_rdev
                and int((SYS / path.name / "size").read_text()) * 512 == disk.size
                and (SYS / path.name / "ro").read_text().strip() == "0",
                "disk identity, size or permissions changed")
        yield disk
    finally:
        os.close(fd)


def row_map(table):
    return partitions(table["entries"], table["primary"])


def snapshot(disk, path, facts, sizes, ids, doc, mib, pin):
    table = disk.table()
    rows = row_map(table)
    review = plan(table, facts, sizes, ids, doc["payload"], mib, pin)
    nodes = geometry(path, rows)
    check_unique(nodes, rows, review)
    before = [p for p in rows if p["type"] != STAGING]
    primary = nodes[before[-4]["number"]]
    startup = nodes[before[-5]["number"]]
    system = nodes[before[-1]["number"]]
    review["recovery"], evidence = startup_state(startup, system, primary, facts)
    review["vendor"] = evidence["vendorfw/firmware.cpio"]
    review["original"] = evidence
    review["primary_node"] = primary
    review["approval"] = marker([review["digest"], review["resume"], evidence, review["recovery"]])
    return table, review


def public(review, mib, doc):
    return {"plan_sha256": review["approval"], "installation": doc["profile"],
            "size_mib": mib, "resume": review["resume"], "board": doc["board"],
            "firmware": "current Mac's own System ESP, pinned in place",
            "recovery": review["recovery"], "disk_unlock": "manual LUKS first-boot setup",
            "sep": "shared primary identity protected, no enrollment",
            "boot": "existing U-Boot, no change to Apple policy or default boot",
            "partitions": [{"number": p["number"], "start": p["start"], "size": p["end"] - p["start"]}
                           for p in review["targets"]]}


def transfer(stream, fd, length):
    """Read the exact release extent back after flushing its device cache."""
    h = hashlib.sha256()
    offset = 0
    while offset < length:
        buf = stream.read(min(media.CHUNK, length - offset))
        require(buf and len(buf) <= length - offset, "incomplete release image")
        h.update(buf)
        require(os.pwrite(fd, buf, offset) == len(buf), "short partition write")
        offset += len(buf)
    require(not stream.read(1), "oversized release image")
    os.fsync(fd)
    if stat.S_ISBLK(os.fstat(fd).st_mode):
        fcntl.ioctl(fd, 0x1261)  # BLKFLSBUF
    back = hashlib.sha256()
    offset = 0
    while offset < length:
        buf = os.pread(fd, min(media.CHUNK, length - offset), offset)
        require(buf, "short partition readback")
        back.update(buf)
        offset += len(buf)
    require(back.digest() == h.digest(), "partition readback failed")


@contextlib.contextmanager
def exclusive(node, target):
    available(node)
    fd = os.open(node, os.O_RDWR | os.O_EXCL | os.O_CLOEXEC | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        require(os.fstat(fd).st_rdev == node.lstat().st_rdev
                and os.lseek(fd, 0, os.SEEK_END) == target["end"] - target["start"]
                and attributes(node).get("PART_ENTRY_UUID", "").lower() == target["uuid"],
                "staging partition identity changed")
        yield fd
    finally:
        os.close(fd)


def prepared_nodes(path, table, review):
    rows = row_map(table)
    nodes = geometry(path, rows)
    check_unique(nodes, rows, review)
    new = [nodes[p["number"]] for p in review["targets"]]
    for part, node, expected_type, expected_id in zip(
            review["targets"], new, ("vfat", "ext4", "btrfs"),
            (review["identity"]["serial"], review["source_ids"]["boot_uuid"],
             review["source_ids"]["root_uuid"]), strict=True):
        data = attributes(node)
        require(not data.get("TYPE") or (review["resume"] and
                data.get("TYPE") == expected_type and data.get("UUID") == expected_id),
                "existing filesystem found in the proposed space. Preserve it for inspection")
        with exclusive(node, part):
            pass
    return new


def populate(path, disk, table, review, facts, doc, payload):
    import secondary
    _, sizes, _, archive = payload
    if review["resume"]:
        staged = table
    else:
        print("Adding three staging entries in the approved gap.", flush=True)
        staged = disk.commit(table, review["staged"])
        for part in review["targets"]:
            media.run("partx", "--add", "--nr", str(part["number"]), path)
    new = prepared_nodes(path, staged, review)
    esp, boot, root = new
    for n, name in ((1, "boot.img"), (2, "root.img")):
        require(disk.table() == staged, "partition table changed during deployment")
        print(f"Writing and verifying {name} on new partition {review['targets'][n]['number']}.",
              flush=True)
        with archive.open(name) as source, exclusive(new[n], review["targets"][n]) as fd:
            transfer(source, fd, sizes[n])
        archive.fp.raw.check()
    # The preflight excluded existing IDs, even on another disk. Check the
    # identities again before letting a filesystem driver select its devices.
    expected = review["source_ids"]
    for node, kind, fsid in ((boot, "ext4", expected["boot_uuid"]),
                             (root, "btrfs", expected["root_uuid"])):
        info = attributes(node)
        require(info.get("TYPE") == kind and info.get("UUID") == fsid,
                "written filesystem identity differs")
    require(disk.table() == staged and geometry(path, row_map(staged))[review["targets"][0]["number"]] == esp,
            "EFI target changed before formatting")
    available(esp)
    serial = review["identity"]["serial"]
    media.run("mkfs.fat", "-F", "32", "-S", "4096", "-i", serial.replace("-", ""),
              "-n", "EFI-FEDORA", esp)
    require(attributes(esp).get("UUID") == serial, "Fedora EFI serial verification failed")
    check_unique(geometry(path, row_map(staged)), row_map(staged), review)
    print("Configuring the new Fedora root, initramfs and EFI files.", flush=True)
    with (mounted(esp, "vfat", "rw,umask=0077") as efidir,
          mounted(boot, "ext4", "rw") as bootdir,
          mounted(root, "btrfs", "rw,subvol=root") as rootdir):
        inventory = secondary.configure(efidir, bootdir, rootdir, archive, review, doc, facts,
                                        review["recovery"])
        os.sync()
    archive.fp.raw.check()
    media.run("fsck.fat", "-n", esp)
    with mounted(esp, "vfat", "ro") as efidir:
        for name, expected_hash in inventory.items():
            require(media.file_hash(secondary.child(efidir, name)) == expected_hash,
                    "Fedora EFI file did not verify after remount")
    with mounted(root, "btrfs", "ro,rescue=nologreplay,subvol=root") as rootdir:
        for name, body in secondary.early(review).items():
            require(catalog.read(secondary.child(rootdir, name[1:]), MIB) == body,
                    "Fedora boot binding did not verify after remount")
    for node, part in zip(new, review["targets"], strict=True):
        with exclusive(node, part):
            pass
    require(primary_state(review["primary_node"]) == review["original"] and detect() == facts,
            "the primary boot path changed during installation")
    check_unique(geometry(path, row_map(staged)), row_map(staged), review)
    final = disk.commit(staged, review["final"])
    for part in review["targets"]:
        media.run("partx", "--update", "--nr", str(part["number"]), path)
    geometry(path, row_map(final))
    require(primary_state(review["primary_node"]) == review["original"],
            "cannot confirm original boot files after publishing")
    return {"published": True, "primary_boot_files": "unchanged", "efi_files_checked": len(inventory),
            "first_boot": "pending", "automatic_reboot": False}


def tools_available():
    needed = ("mount", "umount", "partx", "blkid", "lsblk", "cpio", "mkfs.fat", "fsck.fat", "setfiles")
    missing = [name for name in needed if not shutil.which(name, path=media.ENV["PATH"])]
    require(not missing, "missing installation tools: " + ", ".join(missing))


def transaction(args, path, facts, mib, *, approval=None):
    import recovery
    write = approval is not None
    with media.opened(args.source, args.manifest_sha256, board=facts["board"]) as (doc, payload):
        _, sizes, ids, archive = payload
        verifier = recovery.verifier(recovery.template(archive))
        with opened(path, write) as disk:
            table, review = snapshot(disk, path, facts, sizes, ids, doc, mib, args.manifest_sha256)
            result = public(review, mib, doc)
            result["recovery_check_sha256"] = hashlib.sha256(verifier).hexdigest()
            if not write:
                return result
            require(approval == review["approval"], "the approved plan has changed. Review again")
            require(sys.stdin.isatty() and sys.stdout.isatty(), "confirm the installation on a terminal")
            tools_available()
            import json
            print(json.dumps(result, indent=2))
            token = "INSTALL " + approval[:12]
            print("The original Linux system and Apple Recovery partitions will be retained.")
            print("This uses the original system's non-enforcing boot path and manual disk unlock.")
            if review["resume"]:
                print("This will replace the three incomplete Fedora staging filesystems.")
            require(input(f"Type {token} to write the new Fedora partitions. ") == token,
                    "installation cancelled")
            power_guard()
            require(physical(detect()) == path and detect() == facts, "boot selection changed")
            again, revised = snapshot(disk, path, facts, sizes, ids, doc, mib, args.manifest_sha256)
            require(again == table and revised["approval"] == approval, "installation plan changed")
            archive.fp.raw.check()
            result.update(populate(path, disk, table, review, facts, doc, payload))
            return result


def command(args):
    """No write without a distinct review, the same fingerprint and a local confirmation."""
    require(os.geteuid() == 0, "run the local disk review in the USB installer or as root")
    facts = detect()
    admit(facts)
    require(catalog.canonical_uuid(facts.get("group")), "missing APFS startup volume group")
    path = physical(facts)
    os.unshare(os.CLONE_NEWNS)
    media.run("mount", "--make-rprivate", "/")
    if args.action == "live":
        print("Only an unused gap directly before System Recovery can be selected.")
        reply = input("Fedora size in GiB (minimum 32, Enter cancels) ").strip()
        if not reply:
            return {"published": False}
        require(re.fullmatch(r"[0-9]{2,4}", reply), "enter a whole GiB size")
        mib = int(reply) * 1024
        preview = transaction(args, path, facts, mib)
        return transaction(args, path, facts, mib, approval=preview["plan_sha256"])
    require(args.action in ("plan", "install"), "unknown target operation")
    if args.action == "install":
        require(re.fullmatch("[0-9a-f]{64}", args.plan_sha256 or ""), "a full review digest is required")
        return transaction(args, path, facts, args.size_gib * 1024, approval=args.plan_sha256)
    return transaction(args, path, facts, args.size_gib * 1024)
