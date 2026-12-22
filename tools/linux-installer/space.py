# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Make a gap for a second Linux install from the running primary J313 desktop.

This command stays out of the USB runtime. The planned change shortens one
Btrfs member, then only that member's GPT end. It never moves a partition,
changes a boot entry, replaces a volume or resizes an Apple container.
"""
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import struct
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import catalog  # noqa: E402
import linux_target as target  # noqa: E402
import media  # noqa: E402
from catalog import GIB, MIB, Refusal, require  # noqa: E402
sys.path.insert(0, str(HERE.parent / "restore"))
import aurora_restore as restore  # noqa: E402

wd = target.wd
RESERVE = restore.LINUX_MARGIN
MIN_MIB = 32 * 1024
DEFAULT_MIB = 48 * 1024


def _primary(facts, primary):
    target.admit(facts)
    if primary is not None:
        require(primary.lower() == facts["primary"], "primary ESP differs from the firmware selection")
    return facts["primary"]


def _layout(table, primary):
    rows = target.partitions(table["entries"], table["primary"])
    require(len(rows) in (6, 7) and rows[0]["type"] == wd.ISC
            and [r["number"] for r in rows] == list(range(1, len(rows) + 1))
            and (len(rows) == 6 or rows[1]["type"] in (wd.APFS, wd.LINUX))
            and [r["type"] for r in rows[-5:]] == [wd.APFS, wd.EFI, wd.LINUX, wd.LINUX, wd.RECOVERY]
            and rows[-4]["uuid"] == primary, "unrecognized primary or alternative boot layout")
    return rows


def _mirror_pin(table):
    return hashlib.sha256(b"".join(table[k]["raw"] + table[k]["array"]
                                   for k in ("primary", "backup"))).hexdigest()


def plan(table, evidence, size_mib=DEFAULT_MIB):
    """Review the fixed operation separately from changing free-space samples."""
    require(type(size_mib) is int and MIN_MIB <= size_mib <= 4 * 1024 * 1024,
            "select at least 32768 MiB in total")
    identity = evidence["identity"]
    rows = _layout(table, _primary(identity["firmware"], None))
    tail, recovery = rows[-2:]
    numbers = [tail["number"]]
    if len(rows) == 7 and rows[1]["type"] == wd.LINUX:
        numbers.insert(0, 2)
    members = identity["members"]
    require([m["number"] for m in members] == numbers
            and len({m["devid"] for m in members}) == len(members)
            and all(re.fullmatch("[1-9][0-9]*", m["devid"]) for m in members),
            "the running Btrfs members do not match the primary Linux partitions")
    for m, size in zip(members, evidence["sizes"], strict=True):
        row = rows[m["number"] - 1]
        require(0 < size <= row["end"] - row["start"] < size + m["offset"] + 65536
                and size + m["offset"] <= row["end"] - row["start"]
                and (not m["offset"] or (len(members) == 1 and m["luks"])),
                "Btrfs, mapping and GPT sizes disagree. Check for an interrupted resize")
    fs_size = evidence["sizes"][-1]
    minimum, allocated, available = (evidence[k] for k in ("minimum", "allocated", "available"))
    require(0 < minimum <= fs_size and 0 < allocated <= fs_size and available >= 0,
            "inconsistent Btrfs size or allocation")
    need = size_mib * MIB
    _, gap = restore.align_gap(tail["end"], recovery["start"] - tail["end"])
    end = min(tail["end"], recovery["start"] // MIB * MIB - need)
    # Whole MiB gap, conservative alignment for the filesystem on a 16K kernel.
    after = fs_size if gap >= need else (end - tail["start"] - members[-1]["offset"]) // 65536 * 65536
    shrink = fs_size - after
    # Space visible to files can be held in partially used chunks on either member.
    # Only the last member is shortened, so measure its two independent limits too.
    margins = {"available": available - shrink - RESERVE,
               "minimum": after - minimum - RESERVE,
               "allocated": after - allocated - RESERVE}
    headroom = min(margins.values())
    state = "enough" if gap >= need else "blocked" if after <= 0 or headroom < 0 else "shrink"
    intent = {"version": 1, "identity": identity, "mirrors": _mirror_pin(table),
              "before": evidence["sizes"], "size_mib": size_mib, "partuuid": tail["uuid"],
              "number": tail["number"], "end": end, "fs_size": after, "devid": members[-1]["devid"]}
    return {"state": state, "intent": intent, "digest": target.marker(intent),
            "available": available, "minimum": minimum, "allocated": allocated,
            "gap": gap, "shrink": shrink, "headroom": headroom, "margins": margins}


def report(result):
    p = result["intent"]
    def gib(n):
        return f"{n / GIB:.2f} GiB"
    print(f'Primary Btrfs has {len(p["before"])} member(s). Only p{p["number"]} is eligible.')
    print(f'Gap before System Recovery {gib(result["gap"])}. Requested {p["size_mib"]} MiB.')
    print(f'Filesystem available {gib(result["available"])}. Tail allocation {gib(result["allocated"])}.')
    print(f'Tail minimum {gib(result["minimum"])}. Keep at least {gib(RESERVE)} spare.')
    if result["state"] == "enough":
        print("There is already enough adjacent space. No shrink is needed.")
        return
    print(f'Required shrink {gib(result["shrink"])}. These allocation and free-space limits overlap.')
    if result["state"] == "blocked":
        short = {name: max(0, -value) for name, value in result["margins"].items()}
        print(f'Additional usable space needed across the filesystem {gib(short["available"])}.')
        print(f'Reduction needed in p{p["number"]} allocated chunks {gib(short["allocated"])} '
              f'and reported minimum size {gib(short["minimum"])}.')
        print("Do not add these figures. Snapshots can retain deleted files. "
              "Deleting files may leave allocated chunks in place.")
        print("Blocked. No resize or partition change was started.")
        return
    print(f'Tail Btrfs member {gib(p["before"][-1])} to {gib(p["fs_size"])}. '
          f'Headroom above reserve {gib(result["headroom"])}.')
    print("Btrfs may relocate data across members. Only the last Linux partition boundary changes.")
    print(f'Plan SHA-256 {result["digest"]}')


def _luks(mapping, tail):
    """Only the already-open, single, full-length dynamic LUKS2 root."""
    node = mapping["part"]
    meta = json.loads(wd.run(["cryptsetup", "luksDump", "--dump-json-metadata", node]))
    segments = meta.get("segments", {})
    seg = segments.get("0", {})
    uid = wd.run(["cryptsetup", "luksUUID", node]).strip().lower()
    dm = Path("/sys/class/block") / Path(mapping["node"]).name
    require(catalog.canonical_uuid(uid)
            and (dm / "dm/uuid").read_text().strip().startswith("CRYPT-LUKS2-" + uid.replace("-", "") + "-")
            and list(segments) == ["0"] and seg.get("type") == "crypt"
            and seg.get("size") == "dynamic" and seg.get("sector_size") in (512, 4096)
            and not seg.get("integrity") and not seg.get("flags")
            and not meta.get("config", {}).get("requirements", {}).get("mandatory")
            and seg.get("offset") == str(mapping["offset"]) and mapping["offset"] > 0
            and mapping["offset"] % 4096 == 0
            and mapping["offset"] + mapping["length"] == tail["end"] - tail["start"],
            "requires an unambiguous full-length dynamic LUKS2 root")
    return uid


def _health(fsid, devices, root="/"):
    require((Path("/sys/fs/btrfs") / fsid / "exclusive_operation").read_text().strip() == "none",
            "another Btrfs operation is in progress")
    wd.run(["btrfs", "device", "stats", "-c", root])
    swaps = Path("/proc/swaps").read_text()
    require(not wd.swap_problem(swaps, wd.file_device, devices)
            and all(re.match(r"^/dev/zram[0-9]+\s", row) for row in swaps.splitlines()[1:]),
            "active disk swap must be resolved first")


def _boot_check(path, rows, facts):
    # Bind a non-USB boot to its actual startup volume group and separate boot mounts.
    chosen = wd.read_chosen(target.BASE / "chosen")
    require(chosen["esp"].lower() == facts["primary"] and catalog.canonical_uuid(facts.get("group"))
            and chosen["group"].lower() == facts["group"], "conflicting startup volume handoff")
    raw = wd.read_gpt(path)
    require(raw["sector"] == 4096 and [(p["uuid"].lower(), p["type"], p["start"], p["size"])
            for p in raw["parts"]] == [(r["uuid"], r["type"], r["start"], r["end"] - r["start"])
            for r in rows], "GPT readers disagree")
    layout = wd.classify(raw, chosen)
    require(not layout["others"] and layout["own"]["uuid"].lower() == rows[-5]["uuid"]
            and sum(v["role"] == wd.ROLE_RECOVERY for v in layout["own"]["volumes"]) == 1,
            "could not bind the paired Recovery to the primary startup group")
    startup, esp, boot, _, system = (path + "p" + str(r["number"]) for r in rows[-5:])
    mounts = restore.mounts_of(esp)
    require(mounts in (["/boot/efi"], ["/efi"]) and restore.mounts_of(boot) == ["/boot"]
            and wd.run(["findmnt", "-nro", "FSTYPE", "-M", mounts[0]]).strip() == "vfat"
            and wd.run(["findmnt", "-nro", "FSTYPE", "-M", "/boot"]).strip() == "ext4",
            "the primary EFI partition and ext4 Boot must each be mounted once")
    root = Path(mounts[0])
    require(not any((root / name).exists() for name in
                    (wd.RECORD, wd.LUKS_GROW, restore.REQUEST_DIR))
            and not any(root.glob("**/boot-ctxr.bin.next")), "pending primary boot or storage change")
    status, files = target.startup_state(Path(startup), Path(system), Path(esp), facts, mounted_at=root)
    return {"group": chosen["group"], "recovery": status, "primary_files": files}


def _sample(path, disk, requested):
    facts = target.detect()
    primary = _primary(facts, requested)
    table = disk.table()
    rows = _layout(table, primary)
    require(os.fstat(disk.fd).st_rdev == os.stat(path).st_rdev
            and wd.kernel_parts(path) == {str(r["number"]): (r["start"], r["end"] - r["start"])
                                          for r in rows},
            "kernel and GPT disagree. Restart the primary and check again")
    listed = wd.run(["lsblk", "-rno", "PARTUUID", "--properties-by", "blkid"]).lower().split()
    require(all(listed.count(r["uuid"]) == 1 for r in rows), "missing or duplicate partition identity")
    startup = _boot_check(path, rows, facts)
    fsid = wd.root_fsid("/")
    require(catalog.canonical_uuid(fsid), "unrecognized primary Btrfs filesystem")
    crypt = wd.root_crypt("/")
    nodes = wd.root_devices("/", disk=path, crypt=crypt)
    fs = wd.btrfs_devs("/")
    require(len(fs) == len(nodes) in (1, 2) and (not crypt or len(nodes) == 1),
            "requires one plain or encrypted member, or two plain members")
    tail = rows[-2]
    expect = [path + "p" + str(tail["number"])]
    if len(nodes) == 2:
        expect.insert(0, path + "p2")
    require(sorted(nodes) == expect and sorted(x["path"] for x in fs) ==
            ([crypt["node"]] if crypt else expect), "Btrfs members do not belong to the primary")
    fs.sort(key=lambda x: x["path"])
    _health(fsid, set(nodes + [x["path"] for x in fs]))
    uid = _luks(crypt, tail) if crypt else None
    members = []
    for node, info in zip(expect, fs, strict=True):
        holders = (Path("/sys/class/block") / Path(node).name / "holders").iterdir()
        require([h.name for h in holders] == ([Path(crypt["node"]).name] if crypt else []),
                "unexpected partition holder")
        members.append({"number": int(wd.partnum(node)), "devid": info["devid"],
                        "offset": crypt["offset"] if crypt else 0, "luks": uid})
    identity = {"firmware": facts, **startup, "fsid": fsid, "members": members,
                "boot": Path("/proc/sys/kernel/random/boot_id").read_text().strip()}
    free = os.statvfs("/")
    return table, {"identity": identity, "sizes": [x["size"] for x in fs],
                   "allocated": fs[-1]["used"], "available": free.f_bavail * free.f_frsize,
                   "minimum": restore.btrfs_min_size(fs[-1]["path"], "/")}


def _desktop(requested):
    require(os.geteuid() == 0 and os.uname().machine == "aarch64"
            and not Path("/etc/aurora-live.json").exists() and not Path("/run/aurora-media").exists()
            and os.path.samefile("/proc/self/ns/mnt", "/proc/1/ns/mnt")
            and os.path.samefile("/", "/proc/1/root"), "run only from the primary ARM64 desktop")
    primary = _primary(target.detect(), requested)
    path = wd.disk_of(primary)
    require(re.fullmatch(r"/dev/nvme[0-9]+n[0-9]+", path)
            and stat.S_ISBLK(os.lstat(path).st_mode)
            and (Path("/sys/class/block") / Path(path).name / "removable").read_text().strip() == "0"
            and "platform" in (Path("/sys/class/block") / Path(path).name).resolve().parts,
            "the primary ESP must be on the internal Apple NVMe")
    return path


@contextlib.contextmanager
def _open(path, write=False):
    fd = os.open(path, (os.O_RDWR if write else os.O_RDONLY) | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        require(stat.S_ISBLK(os.fstat(fd).st_mode), "expected a block device")
        sector = struct.unpack("I", fcntl.ioctl(fd, 0x1268, bytes(4)))[0]  # BLKSSZGET
        yield target.Disk(fd, sector)
    finally:
        os.close(fd)


def _power():
    supplies = list(Path("/sys/class/power_supply").iterdir())
    require(any((p / "online").is_file() and (p / "online").read_text().strip() == "1"
                for p in supplies) and any((p / "type").read_text().strip() == "Battery"
                and int((p / "capacity").read_text()) >= 30
                and (p / "status").read_text().strip() != "Discharging" for p in supplies),
            "connect the charger and keep the battery above 30%")


def _checkpoint(folder, table, review):
    """Store only the two original GPT copies, no partition data or keys."""
    require(folder.is_absolute() and folder.resolve(strict=True) == folder,
            "provide the exact external USB mountpoint")
    src = wd.run(["findmnt", "-nro", "SOURCE", "-M", str(folder)]).strip()
    require(re.fullmatch(r"/dev/sd[a-z]+[1-9][0-9]*", src) and stat.S_ISBLK(os.lstat(src).st_mode),
            "checkpoint requires an independently mounted USB partition")
    parent = wd.run(["lsblk", "-dno", "PKNAME", src]).strip()
    require(re.fullmatch(r"sd[a-z]+", parent) and
            wd.run(["lsblk", "-dno", "TRAN", "/dev/" + parent]).strip() == "usb",
            "checkpoint must be on separate USB storage")
    record = {"format": "aurora-primary-space-v1", "intent": review["intent"],
              "plan_sha256": review["digest"], "sector": 4096,
              "copies": {k: {v: table[k][v].hex() for v in ("raw", "array")}
                         for k in ("primary", "backup")}}
    data = media.encoded(record)
    name = "aurora-primary-" + review["digest"] + ".json"
    directory = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        require(os.fstat(directory).st_dev == os.stat(src).st_rdev, "checkpoint mount changed")
        fd = os.open(name, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                     0o600, dir_fd=directory)
        with os.fdopen(fd, "w+b") as out:
            require(out.write(data) == len(data), "short checkpoint write")
            out.flush()
            os.fsync(out.fileno())
            os.fsync(directory)
            out.seek(0)
            require(out.read(len(data) + 1) == data, "checkpoint failed readback")
        print(f"Saved original GPT copies in {name}. Keep them private.", flush=True)
    finally:
        os.close(directory)


def _entries(table, intent):
    require(_mirror_pin(table) == intent["mirrors"], "GPT changed after review")
    header = table["primary"]
    updated = wd.gpt_apply(table["entries"], 4096, [("extend", intent["partuuid"], intent["end"])],
                           header["first"], header["last"])
    tail = target.partitions(updated, header)[-2]
    require(tail["number"] == intent["number"] and tail["end"] == intent["end"]
            and tail["uuid"] == intent["partuuid"], "unexpected tail member after edit")
    pos = intent["number"] - 1
    old = table["entries"][pos]
    expected = list(table["entries"])
    expected[pos] = old[:40] + struct.pack("<Q", intent["end"] // 4096 - 1) + old[48:]
    require(updated == expected and intent["end"] <= wd.entry_info(old)["last"] * 4096,
            "only a shorter tail partition is permitted")
    return updated


def _expected_table(table, entries):
    """Check header preservation independently of the changed partition array."""
    array = b"".join(entries)
    expected = dict(table, entries=entries)
    for key in ("primary", "backup"):
        h = table[key]
        raw = wd._header_bytes(h, 4096, h["my"], h["alt"], h["entries"], wd._crc(array))
        expected[key] = dict(wd.gpt_header(raw), array=array)
    return expected


def _shrink(disk, table, review, observe, root):
    """Only after checkpoint and recheck. The old GPT stays until Btrfs confirms."""
    require(review["state"] == "shrink", "a shrink was not approved")
    intent = review["intent"]
    entries = _entries(table, intent)
    current, evidence = observe()
    fresh = plan(current, evidence, intent["size_mib"])
    require(fresh["state"] == "shrink" and fresh["digest"] == review["digest"]
            and fresh["intent"] == intent and current == table, "space or identity changed after review")
    expected = [*intent["before"][:-1], intent["fs_size"]]
    print("Resizing Btrfs. Keep power connected until verification finishes.", flush=True)
    wd.run(["btrfs", "filesystem", "resize", f'{intent["devid"]}:{intent["fs_size"]}', root])
    wd.run(["btrfs", "filesystem", "sync", root])
    current, actual = observe()
    require(current == table and actual["identity"] == intent["identity"]
            and actual["sizes"] == expected and actual["available"] >= RESERVE
            and max(actual["allocated"], actual["minimum"]) <= intent["fs_size"] - RESERVE,
            "the smaller Btrfs member could not be verified. The GPT has not been edited")
    expected = _expected_table(table, entries)
    require(disk.commit(table, entries) == expected, "the two GPT copies did not match the plan")


def _apply(args, path, review):
    require(review["state"] == "shrink" and args.plan_sha256 == review["digest"],
            "a matching eligible plan SHA-256 is required")
    require(sys.stdin.isatty() and sys.stdout.isatty(), "use an interactive local terminal")
    _power()
    print("Confirm your independent backup and access to Apple Recovery. The GPT checkpoint "
          "cannot restore filesystem data. A power loss could prevent startup.")
    phrase = "BACKED UP AND RECOVERY TESTED SHRINK " + review["digest"][:16]
    require(input(f"Type {phrase} to continue\n") == phrase, "cancelled")
    with wd.disk_locked(path), _open(path, write=True) as disk:
        def observe():
            _power()
            require(_desktop(args.primary_esp) == path, "the primary disk changed")
            return _sample(path, disk, args.primary_esp)
        table, evidence = observe()
        current = plan(table, evidence, args.size_mib)
        require(current["digest"] == args.plan_sha256 and current["state"] == "shrink",
                "primary or space changed. Make a new plan")
        _checkpoint(args.checkpoint_dir, table, current)
        try:
            _shrink(disk, table, current, observe, "/")
        except BaseException:
            print("STOP. Do not use any free space. Check both GPT copies and the Btrfs sizes "
                  "before further changes. Keep the checkpoint.", file=sys.stderr)
            raise
    print("GPT and Btrfs verified. The running kernel still has the old geometry. "
          "Restart the primary desktop now. Verify it before booting the installer.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for action in ("plan", "apply"):
        command = commands.add_parser(action)
        command.add_argument("--primary-esp", help="optional full firmware-selected ESP PARTUUID")
        command.add_argument("--size-mib", type=int, default=DEFAULT_MIB)
        if action == "apply":
            command.add_argument("--plan-sha256", required=True)
            command.add_argument("--checkpoint-dir", type=Path, required=True)
    args = parser.parse_args()
    require(sys.flags.isolated and sys.dont_write_bytecode, "use /usr/bin/python3 -IB")
    os.environ.clear()
    os.environ.update(PATH="/usr/bin:/usr/sbin:/bin:/sbin", LC_ALL="C", HOME="/nonexistent")
    os.umask(0o077)
    path = _desktop(args.primary_esp)
    with _open(path) as disk:
        table, evidence = _sample(path, disk, args.primary_esp)
        review = plan(table, evidence, args.size_mib)
    report(review)
    if args.command == "apply":
        _apply(args, path, review)
    return 2 if review["state"] == "blocked" else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (Refusal, wd.Refusal, OSError, ValueError, KeyError, EOFError) as error:
        sys.exit("STOP " + str(error))
