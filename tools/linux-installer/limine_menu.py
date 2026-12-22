#!/usr/bin/python3 -I
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Optional primary desktop step after installing Fedora. See LIMINE.md."""
import argparse
import base64
import contextlib
from dataclasses import dataclass
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import zipfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import catalog  # noqa: E402
import linux_target as target  # noqa: E402
import media  # noqa: E402
import secondary  # noqa: E402
from catalog import MIB, Refusal, require  # noqa: E402

BACKUPS = Path("/var/lib/aurora-limine")
LOCK = Path("/run/lock/boot-partition.lock")
UKI = "EFI/Linux/omarchy_linux-aurora.efi"
LOADER = "EFI/fedora/grubaa64.efi"
MAX_MENU = MIB


def sha(data):
    return hashlib.sha256(data).hexdigest()


def plain(path, limit):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.geteuid()
            and not info.st_mode & 0o022 and path.resolve(strict=True) == path,
            "expected a protected regular file without links")
    return catalog.read(path, limit)


def check_menu(data):
    """Accept the expanded Omarchy menu whose index 2 is the default UKI."""
    require(0 < len(data) < MAX_MENU and data.endswith(b"\n") and b"${" not in data
            and not re.search(rb"[\x00-\x08\x0b-\x1f\x7f]", data), "unsupported Limine menu encoding")
    globals_ = {}
    entries = []
    current = globals_
    for line in data.decode("utf-8").split("\n"):
        line = line.strip(" \t")
        require(len(line.encode()) < 4096, "oversized menu line")
        if not line or line.startswith("#"):
            continue
        if line.startswith("/"):
            depth = len(line) - len(line.lstrip("/"))
            require(depth <= (entries[-1][0] if entries else 0) + 1, "orphan submenu")
            current = {}
            entries.append((depth, line[depth:], current))
            continue
        key, sep, value = line.partition(":")
        key = key.lower()
        require(sep and re.fullmatch("[a-z0-9_]+", key), "unsupported menu option or macro")
        current.setdefault(key, []).append(value.strip(" \t"))
    require(globals_.get("default_entry") == ["2"] and globals_.get("timeout") == ["1"]
            and globals_.get("quiet") == ["yes"] and globals_.get("hash_mismatch_panic") == ["no"]
            and globals_.get("remember_last_entry", ["no"]) == ["no"],
            "unexpected Limine defaults or remembered selection")
    require(len(entries) >= 2 and entries[0][:2] == (1, "+Omarchy")
            and entries[1][:2] == (2, "linux-aurora") and all(n > 1 for n, _, _ in entries[1:]),
            "expected one expanded Omarchy group with its usual first kernel")
    first = entries[1][2]
    require(first.get("protocol") in (["efi"], ["efi_chainload"], ["uefi"])
            and len(first.get("path", [])) == 1 and "image_path" not in first
            and len(first.get("cmdline", [])) == 1 and first["cmdline"][0]
            and (len(entries) == 2 or entries[2][0] == 2), "ambiguous primary loader")
    match = re.fullmatch(re.escape(f"boot():/{UKI}#") + "([0-9a-fA-F]{128})", first["path"][0])
    require(match, "expected the hashed Omarchy UKI")
    return match[1].lower()


def primary(esp, system):
    """Do not source shell settings, invoke boot tools or re-enroll config hashes."""
    marker = system / "var/lib/omarchy/limine.enabled"
    require(marker.is_file() and marker.resolve(strict=True) == marker, "Omarchy Limine is not active")
    settings = plain(system / "etc/default/limine", 64 * 1024).decode("utf-8")
    for key, value in (("ESP_PATH", "/boot/efi"), ("ENABLE_UKI", "yes"), ("FIND_BOOTLOADERS", "no")):
        options = re.findall(rf"(?m)^[ \t]*{key}=(.*)$", settings)
        require(options in ([value], [f'"{value}"'], [f"'{value}'"]), "unexpected Omarchy settings")
    require(not re.search(r"(?m)^\s*ENABLE_ENROLL_LIMINE_CONFIG=(?!no$)", settings),
            "Limine config enrollment needs separate management")
    require(not any((system / "sys/firmware/efi/efivars").glob("Loader*OneShot-*")),
            "finish the one-shot boot first")
    for name in ("EFI/BOOT/limine.conf", "boot/limine/limine.conf", "boot/limine.conf", "limine/limine.conf"):
        with contextlib.suppress(FileNotFoundError):
            require(not os.path.lexists(secondary.child(esp, name)), "another menu could shadow limine.conf")
    require(secondary.child(esp, "m1n1/boot.bin").stat().st_size > 0
            and not any((esp / "m1n1").glob("boot*.next*")), "missing Stage 2 or pending trial")
    loader = plain(secondary.child(esp, "EFI/BOOT/BOOTAA64.EFI"), 4 * MIB)
    require(loader == plain(system / "usr/share/limine/BOOTAA64.EFI", 4 * MIB)
            and b"Limine 12.11.3 (aarch64, UEFI)" in loader
            and loader.count(b"++CONFIG_B2SUM_SIGNATURE++") == 1
            and b"++CONFIG_B2SUM_SIGNATURE++" + b"0" * 128 in loader,
            "expected the packaged ARM64 Limine without an enrolled menu")
    return sha(loader)


def release(source, pin, board):
    """Detach immutable expected bytes from the authenticated archive before any edit."""
    require(source.resolve(strict=True) == source and source.is_dir()
            and re.fullmatch("[a-f0-9]{64}", pin), "supply the original media directory and manifest SHA-256")
    with media.opened(source, pin, board=board) as (doc, (_, sizes, ids, archive)):
        name = "esp/" + LOADER
        require(0 < archive.getinfo(name).file_size < 64 * MIB, "invalid Fedora loader size")
        return {"manifest": pin, "payload": doc["payload"], "sizes": sizes, "ids": ids,
                "loader": sha(archive.read(name))}


def completed(table, facts, signed):
    """Reconstruct the installer plan in memory. Verify every published GPT entry."""
    rows = target.row_map(table)
    triple = rows[-4:-1]
    require(len(rows) >= 9 and [p["name"] for p in triple] == ["Fedora EFI", "Fedora Boot", "Fedora Root"]
            and not any(p["type"] == target.STAGING for p in rows), "no complete secondary installation")
    size = sum(p["end"] - p["start"] for p in triple)
    original = list(table["entries"])
    for part in triple:
        original[part["number"] - 1] = bytes(target.wd.ENTRY)
    expected = target.plan(dict(table, entries=original), facts, signed["sizes"], signed["ids"],
                           signed["payload"], size // MIB, signed["manifest"])
    require(expected["final"] == table["entries"], "media, firmware handoff or deployment layout changed")
    return expected


def verify_fedora(esp, review, signed, serial):
    ids = review["identity"]
    expected = secondary.limine_entry(ids["efi"])
    require(serial == ids["serial"] and catalog.read(secondary.child(esp, "aurora/install-ids"), 1024)
            == secondary.install_ids(review), "secondary install-ids or FAT serial changed")
    require(catalog.read(secondary.child(esp, "aurora/secondary-limine.conf"), 1024) == expected,
            "secondary menu does not identify this EFI partition")
    require(media.file_hash(secondary.child(esp, LOADER), 64 * MIB) == signed["loader"],
            "Fedora loader does not match the signed installation media")


def secondary_evidence(table, facts, nodes, signed):
    review = completed(table, facts, signed)
    target.check_unique(nodes, target.row_map(table), review)
    node = nodes[review["targets"][0]["number"]]
    props = target.attributes(node)
    require(props.get("TYPE") == "vfat", "expected the Fedora FAT partition")
    target.available(node)
    with target.mounted(node, "vfat", "ro,umask=0077") as root:
        verify_fedora(root, review, signed, props.get("UUID"))
    # Limine searches filesystem and partition UUIDs in a single namespace.
    key = review["identity"]["efi"]
    devices = catalog.document(media.run("lsblk", "--properties-by", "blkid", "-Jpl",
                                          "-o", "NAME,PARTUUID,UUID"))["blockdevices"]
    matches = [dev["name"] for dev in devices for field in ("partuuid", "uuid")
               if (dev.get(field) or "").lower() == key]
    require(matches == [str(node)], "ambiguous Limine GUID")
    return key, review["digest"]


@dataclass(frozen=True)
class Change:
    action: str
    before: bytes
    after: bytes
    backup: bytes
    filename: str
    digest: str


def check_directory(directory):
    require(directory.resolve(strict=True) == directory and directory.is_dir()
            and directory.stat().st_uid == os.geteuid() and not directory.stat().st_mode & 0o077,
            "unsafe backup directory")


def backup_record(directory, name):
    check_directory(directory)
    path = directory / name
    require(not path.lstat().st_mode & 0o077, "unsafe backup permissions")
    return plain(path, 2 * MAX_MENU)


def plan(esp, system, facts, evidence, backups):
    """Validate the complete preimage. Restore needs no secondary partition or media."""
    if os.path.lexists(backups):
        check_directory(backups)
    loader = primary(esp, system)
    current = plain(esp / "limine.conf", MAX_MENU)
    if evidence:
        key, deployment = evidence
        original = current
        saved = None
    else:
        saved = backup_record(backups, sha(current) + ".json")
        record = catalog.document(saved)
        key, deployment = record["efi"], record["deployment"]
        original = base64.b64decode(record["original"], validate=True)
    expected = check_menu(original)
    with catalog.regular(secondary.child(esp, UKI), 512 * MIB) as src:
        require(hashlib.file_digest(src, "blake2b").hexdigest() == expected, "original UKI digest mismatch")
    require(key != facts["primary"] and key.encode() not in original.lower()
            and b"/efi/fedora/grubaa64.efi" not in original.lower()
            and b"aurora fedora remix" not in original.lower(), "duplicate Fedora target")
    amended = original + b"\n" + secondary.limine_entry(key)
    require(len(amended) < MAX_MENU, "new menu is too large")
    name = sha(amended) + ".json"
    backup = media.encoded({"format": 1, "primary": facts["primary"], "group": facts["group"],
                            "efi": key, "loader": loader, "deployment": deployment,
                            "original": base64.b64encode(original).decode("ascii")})
    action = "add" if evidence else "restore"
    if saved is not None:
        require(saved == backup and current == amended, "menu or primary no longer matches the backup")
    elif os.path.lexists(backups / name):
        require(backup_record(backups, name) == backup, "conflicting existing backup")
    return Change(action, current, amended if evidence else original, backup, name,
                  target.marker([action, facts, name, sha(backup)]))


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


@contextlib.contextmanager
def staged(directory, data):
    with tempfile.NamedTemporaryFile(dir=directory, prefix=".aurora-", delete=False) as out:
        path = Path(out.name)
        try:
            require(out.write(data) == len(data), "short menu write")
            out.flush()
            os.fsync(out.fileno())
            out.close()
            require(plain(path, len(data)) == data, "temporary menu readback failed")
            yield path
        finally:
            path.unlink(missing_ok=True)


def publish(change, esp, backups, recheck):
    """Called only after terminal confirmation, with the boot-partition lock held."""
    if change.action == "add":
        if not os.path.lexists(backups):
            backups.mkdir(mode=0o700)
            sync_directory(backups.parent)
        check_directory(backups)
        if not os.path.lexists(backups / change.filename):
            with staged(backups, change.backup) as tmp:
                os.link(tmp, backups / change.filename)
            sync_directory(backups)
    require(backup_record(backups, change.filename) == change.backup, "backup was altered")
    path = esp / "limine.conf"
    with staged(esp, change.after) as tmp:
        require(recheck() == change and plain(path, MAX_MENU) == change.before,
                "approved boot configuration changed")
        os.replace(tmp, path)
        sync_directory(esp)
    require(plain(path, MAX_MENU) == change.after, "new menu readback failed, inspect before restart")


@contextlib.contextmanager
def boot_lock(path):
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.geteuid()
                and not info.st_mode & 0o022, "unexpected boot lock")
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        require(os.path.samestat(info, path.lstat()), "boot lock replaced")
        yield info
    finally:
        os.close(fd)


def inspect(signed, approved=None, lock=None):
    facts = target.detect()
    target.admit(facts)
    require(catalog.canonical_uuid(facts.get("group")), "missing APFS volume group")
    path = target.physical(facts)
    with target.opened(path, False) as disk:
        table = disk.table()
        rows = target.row_map(table)
        nodes = target.geometry(path, rows)
        primary_nodes = [nodes[r["number"]] for r in rows
                         if r["uuid"] == facts["primary"] and r["type"] == target.wd.EFI]
        require(len(primary_nodes) == 1, "missing primary EFI partition")
        primary_node = primary_nodes[0]
        esp = Path("/boot/efi")
        dev = target.devnum(primary_node)

        def review():
            require(esp.resolve(strict=True) == esp and esp.is_mount()
                    and esp.stat().st_dev == primary_node.lstat().st_rdev
                    and target.attributes(primary_node).get("TYPE") == "vfat",
                    "the primary ESP must already be mounted at /boot/efi")
            mounts = [line.split() for line in Path("/proc/self/mountinfo").read_text().splitlines()]
            selected = [fields for fields in mounts if fields[2] == dev
                        or fields[4] == str(esp) or fields[4].startswith(str(esp) + "/")]
            require(len(selected) == 1 and selected[0][3:5] == ["/", str(esp)],
                    "ambiguous primary EFI mount")
            require(target.detect() == facts and disk.table() == table
                    and target.geometry(path, rows) == nodes, "disk or firmware changed")
            evidence = secondary_evidence(table, facts, nodes, signed) if signed else None
            result = plan(esp, Path("/"), facts, evidence, BACKUPS)
            if approved is not None:
                require(lock and os.path.samestat(lock, LOCK.lstat()), "boot lock changed")
            return result

        change = review()
        if approved is not None:
            require(approved == change, "plan changed since confirmation")
            publish(change, esp, BACKUPS, review)
        return change


def command(args):
    require(os.geteuid() == 0, "run on the primary desktop as root")
    facts = target.detect()
    target.admit(facts)
    os.unshare(os.CLONE_NEWNS)
    media.run("mount", "--make-rprivate", "/")
    signed = release(args.source, args.manifest_sha256, facts["board"]) if args.action in ("plan", "add") else None
    change = inspect(signed)
    print(json.dumps({"operation": change.action, "plan_sha256": change.digest,
                      "primary_default": "Omarchy", "menu_sha256": sha(change.after)}, indent=2))
    if args.action in ("plan", "plan-restore"):
        return
    require(change.digest == args.plan_sha256 and change.action == args.action, "review a fresh plan first")
    require(sys.stdin.isatty() and sys.stdout.isatty(), "confirmation requires a local terminal")
    token = f"{args.action.upper()} LIMINE {change.digest[:12]}"
    require(input(f"Type {token} to replace only the primary Limine menu. ") == token, "cancelled")
    with boot_lock(LOCK) as lock:
        target.power_guard()
        inspect(signed, change, lock)
    print("Menu written and verified. No reboot requested.")


def arguments():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    tasks = parser.add_subparsers(dest="action", required=True)
    for name in ("plan", "add", "plan-restore", "restore"):
        task = tasks.add_parser(name, allow_abbrev=False)
        if name in ("plan", "add"):
            task.add_argument("--source", type=Path, required=True)
            task.add_argument("--manifest-sha256", required=True)
        if name in ("add", "restore"):
            task.add_argument("--plan-sha256", required=True)
    return parser


if __name__ == "__main__":
    os.umask(0o077)
    try:
        command(arguments().parse_args())
    except (OSError, KeyError, ValueError, TypeError, RuntimeError, target.wd.Refusal, subprocess.SubprocessError,
            zipfile.BadZipFile, EOFError, KeyboardInterrupt) as exc:
        reason = str(exc) if isinstance(exc, Refusal) else type(exc).__name__
        if isinstance(exc, FileNotFoundError):
            reason = "a required file or exact matching menu backup is missing"
        elif isinstance(exc, BlockingIOError):
            reason = "a boot or disk update is already running"
        print(f"Stopped ({reason}). Check the menu and its backup before rebooting.", file=sys.stderr)
        sys.exit(1)
