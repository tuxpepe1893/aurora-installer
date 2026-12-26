#!/usr/bin/python3 -I
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""aurora-whole-disk: let Aurora use the space macOS had.

The deletion of macOS itself happens in this installation's paired Recovery
(`aura remove-macos`), where the installation's own owner is checked first:
with macOS gone, that owner is the only one who can change this Mac's startup
security. This tool is the Linux half:

    aurora-whole-disk plan          what Recovery would delete and keep, and
                                    what Linux would do with the space (dry run)
    aurora-whole-disk move [--dry-run] [--yes]
                                    at start, before /boot and the EFI partition
                                    are mounted: move the startup container, the
                                    EFI partition and /boot into the space macOS
                                    had (aurora-whole-disk-move.service)
    aurora-whole-disk claim [--dry-run] [--yes]
                                    after Recovery removed macOS: give the freed
                                    space to the root file system (one root
                                    partition when `move` ran, else a second
                                    btrfs device)
    aurora-whole-disk initramfs [--dry-run] [--yes]
                                    move and grow a Single Boot root before mount

It decides from the disk itself and the device tree the boot firmware hands
over (chosen/aurora,efi-system-partition, chosen/apfs-preboot-uuid), never from
the Mac model. It never writes anything in `plan` or with --dry-run.
"""
import argparse
import contextlib
import errno
import fcntl
import glob
import hashlib
import json
import mmap
import os
import plistlib
import re
import shlex
import signal
import stat
import struct
import subprocess
import sys
import time
import uuid
import zlib

_here = os.path.dirname(os.path.abspath(__file__))
# Installed: apfs_ro.py sits beside this file. In the repository it is
# asahi_firmware/apfs_ro.py.
sys.path[:0] = [_here, os.path.join(_here, "..", "..", "asahi_firmware")]
import apfs_ro  # noqa: E402


def product_name(directory=_here):
    """The name the messages use for this system and its installer. A
    distribution that ships this tool under its own name puts that name in a
    one-line file `product` beside this file. On-disk names never change."""
    try:
        with open(os.path.join(directory, "product"), encoding="utf-8") as f:
            name = f.read().strip()
    except OSError:
        return "Aurora"
    return name if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 ._-]{0,31}", name) else "Aurora"


PRODUCT = product_name()

ISC = "69646961-6700-11AA-AA11-00306543ECAC"
APFS = "7C3457EF-0000-11AA-AA11-00306543ECAC"
RECOVERY = "52637672-7900-11AA-AA11-00306543ECAC"
EFI = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
LINUX = "0FC63DAF-8483-4772-8E79-3D69D8477DE4"
XBOOTLDR = "BC13C2FF-59E6-4262-A352-B275FD6F7172"
ROOT_ARM64 = "B921B045-1DF0-41C3-AF44-4C6F280D3FAE"
BOOT_TYPES = {LINUX, XBOOTLDR}
ROOT_TYPES = {LINUX, ROOT_ARM64}
MIB = 1 << 20
MIN_CLAIM = 1 << 30
RECORD = "aurora/whole-disk/removed.json"
DONE = "aurora/whole-disk/claimed.json"
LUKS_GROW = "aurora/whole-disk/grow-luks.json"
ROLE_RECOVERY, ROLE_VM, ROLE_PREBOOT, ROLE_UPDATE = 4, 8, 0x10, 0xC0
MACOS_ROLES = {apfs_ro.ROLE_SYSTEM: "System", apfs_ro.ROLE_DATA: "Data", ROLE_PREBOOT: "Preboot",
               ROLE_RECOVERY: "Recovery", ROLE_VM: "VM", ROLE_UPDATE: "Update"}
CLAIM_NAME = "Aurora (from macOS)"
MOVED = ("stub", "esp", "boot")
MOVE_NAMES = {"stub": "startup container", "esp": "EFI partition", "boot": "/boot partition"}
CHUNK = 4 * MIB
RUN_DIR = "/run/aurora-whole-disk"
INITRAMFS_ATTEMPTED = "initramfs-attempted"
RESTORE_DISCARD_ASYNC = "restore-discard-async"
FALLBACK_BOOTS = 2
ESP_PROBE_SECONDS = 8.0
ESP_PROBE_INTERVAL = 0.1
# Optional: a command `move` and `claim` start as `<command> PERCENT TEXT` to
# show how far they are (a boot splash, say). PERCENT is 0-100, or empty when
# the step has no measure. Unset, nothing is started.
PROGRESS_ENV = "AURORA_WHOLE_DISK_PROGRESS"
# Test-only fault injection (tools/whole-disk/image-test.sh): when this names a
# point, the tool kills itself there with SIGKILL; "fail-sync-<stub|esp|boot>"
# skips the kernel update after that partition's table write and
# "fail-remove" makes `btrfs device remove` fail. Unset (always, outside that
# test) it does nothing.
TEST_STOP = "AURORA_WHOLE_DISK_TEST_STOP"
# Test-only (image-test.sh, where the "root" is a loop device and the machine
# must stay up): when set, the move of an encrypted root thaws the file system
# and returns instead of restarting the machine.
TEST_NO_RESTART = "AURORA_WHOLE_DISK_TEST_NO_RESTART"
# linux/fs.h: _IOWR('X', 119, int) and _IOWR('X', 120, int).
FIFREEZE, FITHAW = 0xC0045877, 0xC0045878


class Refusal(Exception):
    pass


class StaleGeometry(Refusal):
    pass


class NotReady(Refusal):
    """Transient early-boot state: retry at the next dracut hook point."""


class RootUnsupported(Refusal):
    """A root format the initramfs path cannot migrate; hand off to userland."""


class PostSwitchMismatch(Refusal):
    """A post-switch failure; transient readback or cleanup errors stay re-verifiable."""

    def __init__(self, message, key=None, record=True):
        super().__init__(message)
        self.key = key
        self.record = record


class TooBig(Refusal):
    """An encrypted root whose file system doesn't fit the freed space yet."""


class AllocationExcess(Refusal):
    """A validated single-device mapping exceeds the encrypted allocation limit."""


def run(argv, input=None, check=True):
    p = subprocess.run(argv, input=input, capture_output=True, text=True)
    if check and p.returncode:
        raise Refusal(f"{' '.join(argv)} failed: {(p.stderr or p.stdout).strip()[-300:]}")
    return p.stdout


def norm(u):
    return str(uuid.UUID(u)).upper()


def read_chosen(path):
    def prop(name):
        try:
            with open(os.path.join(path, name), "rb") as f:
                s = f.read().split(b"\0", 1)[0].decode("ascii").strip()
                return s or None
        except (OSError, UnicodeDecodeError):
            return None

    def aurora(name):
        # LEGACY-ASAHI(2027-02-28): aura before the rename writes only the asahi, name.
        return prop("aurora," + name) or prop("asahi," + name)

    def aurora_uuid(name):
        # Validate preferred aurora,* UUID before suppressing LEGACY-ASAHI(2027-02-28) fallback.
        for prefix in ("aurora,", "asahi,"):
            v = prop(prefix + name)
            if v:
                try:
                    return norm(v)
                except ValueError:
                    continue
        return None

    esp, group = aurora_uuid("efi-system-partition"), prop("apfs-preboot-uuid")
    if not esp or not group:
        raise Refusal("The boot firmware didn't name this installation's EFI partition and startup "
                      "container (device tree /chosen). This only runs on an Apple silicon Mac "
                      f"started by {PRODUCT}.")
    return {"esp": esp, "group": norm(group),
            "system_fw": aurora("system-fw-version"), "os_fw": aurora("os-fw-version"),
            "iboot1": aurora("iboot1-version")}


def read_gpt(disk):
    t = json.loads(run(["sfdisk", "--json", disk]))["partitiontable"]
    if t.get("label") != "gpt":
        raise Refusal(f"{disk} has no GUID partition table.")
    ss = t.get("sectorsize")
    if not isinstance(ss, int) or ss not in (512, 4096):
        # Guessing 512 on a 4096-byte-sector disk would put every offset 8x off.
        raise Refusal(f"sfdisk didn't report {disk}'s sector size; nothing was changed.")
    if stat.S_ISBLK(os.stat(disk).st_mode):
        got = run(["blockdev", "--getss", disk]).strip()
        if got != str(ss):
            raise Refusal(f"{disk}'s logical sector size is {got}, sfdisk says {ss}; nothing "
                          "was changed.")
    parts = []
    for p in t.get("partitions", []):
        parts.append({"node": p["node"], "start": p["start"] * ss, "size": p["size"] * ss,
                      "type": p["type"].upper(), "uuid": p["uuid"].upper(),
                      "name": p.get("name", ""), "attrs": p.get("attrs", "")})
    parts.sort(key=lambda p: p["start"])
    return {"disk": disk, "sector": ss, "first": t["firstlba"] * ss,
            "last": (t["lastlba"] + 1) * ss, "parts": parts}


REQUIRED_PREBOOT_FILES = (
    "AdminUserRecoveryInfo.plist",
    "AllUsersInfo.plist",
    "CryptoUserInfo.plist",
    "secureaccesstoken.plist",
)
STUB_MARKERS = ("/Aurora/Recovery/State/installation.json", "/Finish Installation.app")


def _apfs_exists(vol, path):
    try:
        vol.resolve(path)
        return True
    # A failed lookup cannot prove this isn't another Aurora startup volume.
    except apfs_ro.ApfsPathNotFound:
        return False


def _apfs_read(vol, path):
    try:
        ino, _ = vol.resolve(path)
        return vol.read_file(ino)
    except (apfs_ro.ApfsError, OSError, KeyError):
        return None


def _plist_contains_uuid(value, expected):
    if isinstance(value, str):
        return value.upper() == expected
    if isinstance(value, (list, tuple)):
        return any(_plist_contains_uuid(item, expected) for item in value)
    if isinstance(value, dict):
        return any(
            (isinstance(k, str) and k.upper() == expected) or _plist_contains_uuid(v, expected)
            for k, v in value.items()
        )
    return False


def container_info(node):
    """Volumes of the APFS container on `node`: (name, role, group, encrypted,
    aurora_stub). The device is closed again before this returns: `move`
    re-points the partition afterwards, and the kernel won't while it is open."""
    fd = os.open(node, os.O_RDONLY | os.O_CLOEXEC)
    try:
        src = type("_Fd", (), {"pread": staticmethod(lambda n, off: os.pread(fd, n, off))})
        c = apfs_ro.Container(src)
        out = []
        volumes = c.volumes()
        has_update = any(v.role == ROLE_UPDATE for v in volumes)
        for v in volumes:
            stub = (has_update and v.role == apfs_ro.ROLE_SYSTEM
                    and any(_apfs_exists(v, marker) for marker in STUB_MARKERS))
            out.append({"name": v.name, "role": v.role, "group": v.group.upper(),
                        "encrypted": v.encrypted, "aurora_stub": stub})
        return out
    finally:
        os.close(fd)


def looks_like_macos(vols):
    """A System volume and an Update volume, excluding Aurora startup
    containers (which may also carry an Update volume after firmware updates)."""
    if any(v.get("aurora_stub") for v in vols):
        return False
    return (any(v["role"] == apfs_ro.ROLE_SYSTEM for v in vols)
            and any(v["role"] == ROLE_UPDATE for v in vols))


def macos_problem(vols):
    """Why this container is more than exactly one macOS, or None. The same
    rule as Recovery's WholeDiskContainer.macOSProblem: deleting the container
    deletes every volume in it."""
    systems = [v for v in vols if v["role"] == apfs_ro.ROLE_SYSTEM]
    if len(systems) != 1:
        return f"it holds {len(systems)} System volumes"
    data = [v for v in vols if v["role"] == apfs_ro.ROLE_DATA]
    if len(data) != 1 or data[0]["group"] != systems[0]["group"]:
        return "its System and Data volumes aren't one volume group"
    for v in vols:
        if v["role"] not in MACOS_ROLES:
            return f"volume “{v['name']}” (role {v['role']:#x}) isn't part of macOS"
    for role, name in sorted(MACOS_ROLES.items()):
        if sum(v["role"] == role for v in vols) > 1:
            return f"it holds more than one {name} volume"
    return None


def classify(gpt, chosen, inspect=None):
    """The same rule as Recovery's MacOSRemoval: Apple's iSC first, System
    Recovery last, this installation's container found by its volume group,
    exactly one other container with a full macOS."""
    inspect = inspect or container_info
    parts = gpt["parts"]
    if len(parts) < 4 or parts[0]["type"] != ISC or parts[-1]["type"] != RECOVERY:
        raise Refusal(f"This disk doesn't have the layout of an Apple silicon Mac with {PRODUCT} "
                      "(Apple's iSC container first, System Recovery last).")
    for a, b in zip(parts, parts[1:]):
        if a["start"] + a["size"] > b["start"]:
            raise Refusal(f"Partitions {a['node']} and {b['node']} overlap.")
    if sum(p["type"] == ISC for p in parts) != 1 or sum(p["type"] == RECOVERY for p in parts) != 1:
        raise Refusal("This disk has more than one Apple system or Recovery container.")
    if len({p["uuid"] for p in parts}) != len(parts):
        raise Refusal("Two partitions on this disk share a UUID.")
    if not any(p["uuid"] == chosen["esp"] and p["type"] == EFI for p in parts):
        raise Refusal("This installation's EFI partition isn't on this disk.")
    own, macos, others = None, [], []
    for p in parts[1:-1]:
        if p["type"] != APFS:
            continue
        try:
            vols = inspect(p["node"])
        except (apfs_ro.ApfsError, OSError, KeyError) as e:
            raise Refusal(f"{p['node']} couldn't be read as an APFS container ({e}); "
                          "its contents can't be reviewed.")
        p = dict(p, volumes=vols)
        if any(v["role"] == apfs_ro.ROLE_SYSTEM and v["group"] == chosen["group"] for v in vols):
            if own:
                raise Refusal("Two containers claim this installation's volume group.")
            own = p
        elif looks_like_macos(vols):
            problem = macos_problem(vols)
            if problem:
                names = ", ".join(f"“{v['name']}”" for v in vols)
                raise Refusal(f"{p['node']} holds macOS together with something else: {problem}. "
                              f"Deleting it would delete every volume in it ({names}); move or "
                              "delete the extra volumes in macOS first.")
            macos.append(p)
        elif any(v["role"] == apfs_ro.ROLE_SYSTEM for v in vols):
            others.append(p)
    if not own:
        raise Refusal("This installation's startup container isn't on this disk.")
    if len(macos) > 1:
        raise Refusal(f"This disk has {len(macos)} macOS installations; remove the extra ones "
                      f"with {PRODUCT} Installer's Erase first.")
    return {"own": own, "macos": macos[0] if macos else None, "others": others}


FINISH_ACCOUNT = "'/Volumes/<startup-volume>/aura' finish-recovery-account"

OWNER_PHASES = {
    "allocating": f"this installation's recovery account wasn't finished. Open {PRODUCT} "
                  "Installer in its Recovery and finish it (or run "
                  f"{FINISH_ACCOUNT} in Terminal), authorize it in Startup Disk, then run "
                  "that finish command once more after that restart",
    "creating": f"this installation's recovery account wasn't finished. Open {PRODUCT} "
                "Installer in its Recovery and finish it (or run "
                f"{FINISH_ACCOUNT} in Terminal), authorize it in Startup Disk, then run "
                "that finish command once more after that restart",
    "prepared": "this installation's recovery account still needs the finalization pass after "
                "Startup Disk authorization. If it is not authorized yet, choose this "
                "installation in Startup Disk and authorize the account there. Startup Disk "
                "restarts the Mac immediately; open this installation's Recovery again and run "
                f"{FINISH_ACCOUNT} before removing macOS",
    "awaiting-ownership": "this installation's recovery account still needs the finalization "
                          "pass after Startup Disk authorization. If it is not authorized yet, "
                          "choose this installation in Startup Disk and authorize the account "
                          "there. Startup Disk restarts the Mac immediately; open this "
                          "installation's Recovery again and run "
                          f"{FINISH_ACCOUNT} before removing macOS",
}


def _missing_preboot_files(container, group, username, generated_uid):
    """Verify the four Preboot recovery metadata plists for this owner."""
    if not all(isinstance(s, str) and s for s in (group, username, generated_uid)):
        return list(REQUIRED_PREBOOT_FILES)
    try:
        preboot = container.volume(role=ROLE_PREBOOT)
    except (apfs_ro.ApfsError, OSError, KeyError):
        return list(REQUIRED_PREBOOT_FILES)
    expected = generated_uid.upper()
    base = f"/{group.upper()}/var/db"
    missing = []
    for name in REQUIRED_PREBOOT_FILES:
        raw = _apfs_read(preboot, f"{base}/{name}")
        if raw is None:
            missing.append(name)
            continue
        try:
            data = plistlib.loads(raw)
        except Exception:
            missing.append(name)
            continue
        if name == "AdminUserRecoveryInfo.plist":
            entry = data.get(username) if isinstance(data, dict) else None
            guid = entry.get("GeneratedUID") if isinstance(entry, dict) else None
            if not isinstance(guid, str) or guid.upper() != expected:
                missing.append(name)
        elif name in ("AllUsersInfo.plist", "CryptoUserInfo.plist"):
            if not _plist_contains_uuid(data, expected):
                missing.append(name)
        elif name == "secureaccesstoken.plist":
            token = data.get("SecureAccessToken") if isinstance(data, dict) else None
            if not isinstance(token, (bytes, bytearray)) or not token:
                missing.append(name)
    return missing


def owner_state(node, group=None):
    """What this installation's startup container says about its own owner:
    Aurora Recovery's receipt, promoted SystemVersion metadata, Preboot
    recovery plists, and the recovery account record. Recovery verifies live
    APFS volume ownership, FileVault recovery key availability, Activation
    Lock, and the owner's password before removing anything."""
    try:
        c = apfs_ro.Container(node)
        vol = c.volume(role=apfs_ro.ROLE_SYSTEM)
        promoted = (
            not _apfs_exists(vol, "/.IAPhysicalMedia")
            and _apfs_exists(vol, "/System/Library/CoreServices/SystemVersion.plist")
            and not _apfs_exists(vol, "/System/Library/CoreServices/SystemVersion-disabled.plist")
        )
    except (apfs_ro.ApfsError, OSError, KeyError) as e:
        return {"recovery": False, "account": None, "phase": None, "problem": f"unreadable ({e})"}
    receipt = _apfs_read(vol, "/Aurora/Recovery/State/installation.json")
    pointer = _apfs_read(vol, "/Aurora/Recovery/account-target.json")
    recovery = receipt is not None and _apfs_read(vol, "/aura") is not None
    rec = None
    if pointer:
        try:
            parsed = json.loads(pointer)
            if isinstance(parsed, dict):
                rec = parsed
        except ValueError:
            pass
    preboot_missing = None
    if recovery and rec and rec.get("phase") == "finalized":
        target = rec.get("target")
        target_group = group or (target.get("groupUUID") if isinstance(target, dict) else None)
        preboot_missing = _missing_preboot_files(
            c, target_group, rec.get("username"), rec.get("generatedUID"))
    return owner_problem(recovery, pointer, group, promoted=promoted,
                         preboot_missing=preboot_missing)


def owner_problem(recovery, pointer, group=None, *, promoted=None, preboot_missing=None):
    state = {"recovery": recovery, "account": None, "phase": None, "problem": None}
    rec = None
    if pointer:
        try:
            rec = json.loads(pointer)
            if not isinstance(rec, dict):
                raise ValueError
            if any(key in rec and not isinstance(rec[key], str) for key in ("username", "phase")):
                raise ValueError
            state["account"], state["phase"] = rec.get("username"), rec.get("phase")
        except ValueError:
            rec = None
            state["problem"] = "the recovery account record is unreadable"
    if not recovery:
        state["problem"] = (f"this installation has no {PRODUCT} Recovery yet (it was installed "
                            f"by an older installer). Update it with {PRODUCT} Installer "
                            "(Partitions → ⋯ → Update Boot Loader, which installs "
                            f"{PRODUCT} Recovery) or reinstall")
    elif state["problem"]:
        pass
    elif not state["account"]:
        state["problem"] = ("this installation has no recovery account of its own yet. Create it "
                            f"in its Recovery ({PRODUCT} Installer → Utilities → Create Recovery "
                            "Account…), authorize it in Startup Disk, then finish it after "
                            f"that restart with {FINISH_ACCOUNT}")
    elif group and not _same_group(rec, group):
        state["problem"] = "the recovery account record names another installation"
    elif state["phase"] != "finalized":
        state["problem"] = OWNER_PHASES.get(
            state["phase"], f"the recovery account is in an unknown state ({state['phase']!r})")
    elif promoted is False:
        state["problem"] = ("this installation's startup container is still marked as installing "
                            "(.IAPhysicalMedia present or SystemVersion.plist hidden); finish "
                            "recovery account setup in Recovery first")
    elif preboot_missing:
        names = ", ".join(sorted(preboot_missing))
        state["problem"] = (f"this installation's Preboot recovery metadata is incomplete "
                            f"(missing or mismatched: {names}); finish recovery account setup "
                            "in Recovery first")
    return state


def _same_group(rec, group):
    try:
        return norm(rec["target"]["groupUUID"]) == group
    except (KeyError, TypeError, ValueError, AttributeError):
        return False


def system_name(c):
    return next((v["name"] for v in c["volumes"] if v["role"] == apfs_ro.ROLE_SYSTEM), "?")


def gb(n):
    return f"{n / 1e9:.1f} GB"


def free_extents(gpt):
    out, at = [], gpt["first"]
    for p in gpt["parts"]:
        if p["start"] > at:
            out.append((at, p["start"] - at))
        at = max(at, p["start"] + p["size"])
    if gpt["last"] > at:
        out.append((at, gpt["last"] - at))
    return out


def parse_crypt_table(text):
    """(offset, length) in bytes of the encrypted data on the device below,
    from `dmsetup table` of a mapping that is exactly one dm-crypt target
    starting at 0. Anything else (LVM, integrity, a re-encryption under way,
    which maps several segments) refuses."""
    lines = [line.split() for line in text.splitlines() if line.strip()]
    if len(lines) != 1 or len(lines[0]) < 8 or lines[0][2] != "crypt":
        raise Refusal("The encrypted root isn't one plain dm-crypt mapping; the freed space "
                      "stays free.")
    f = lines[0]
    try:
        start, length, iv_offset, offset = int(f[0]), int(f[1]), int(f[5]), int(f[7])
    except ValueError:
        raise Refusal("Couldn't read the encrypted root's mapping; the freed space stays free.")
    if start != 0 or iv_offset != 0 or length <= 0 or offset < 0:
        # With iv_offset 0 the ciphertext depends only on the place inside
        # the mapping, so it stays valid when the partition moves.
        raise Refusal("The encrypted root's mapping doesn't start at its first sector; the "
                      "freed space stays free.")
    return offset * 512, length * 512


def crypt_mapping(node):
    """The dm-crypt mapping `node` (/dev/dm-N): its name, the one partition
    below it, and where the encrypted data lies on that partition."""
    base = f"/sys/class/block/{os.path.basename(os.path.realpath(node))}"
    try:
        with open(os.path.join(base, "dm", "uuid")) as f:
            dm_uuid = f.read().strip()
        with open(os.path.join(base, "dm", "name")) as f:
            name = f.read().strip()
        below = sorted(os.listdir(os.path.join(base, "slaves")))
    except OSError as e:
        raise Refusal(f"Couldn't read the mapping of {node} ({e}).")
    if not dm_uuid.startswith("CRYPT-") or len(below) != 1:
        raise Refusal(f"{node} isn't an encrypted volume on one partition; the freed space "
                      "stays free.")
    # No --showkeys: the key field is printed blanked or as a keyring reference.
    offset, length = parse_crypt_table(run(["dmsetup", "table", name]))
    return {"node": os.path.realpath(node), "name": name, "part": "/dev/" + below[0],
            "offset": offset, "length": length}


def root_crypt(root):
    """The dm-crypt mapping when the btrfs at `root` is one device that is
    such a mapping (a LUKS root), else None."""
    devs = btrfs_devs(root)
    if len(devs) != 1:
        return None
    kind = run(["lsblk", "-dn", "-o", "TYPE", devs[0]["path"]]).strip()
    return crypt_mapping(devs[0]["path"]) if kind == "crypt" else None


def root_devices(root, disk=None, crypt=None):
    """The block devices of the btrfs file system mounted at `root`, each a
    plain partition of `disk` when given. With `crypt` (root_crypt), the
    encrypted volume counts as the partition below it: only callers that
    never put a plain partition into the file system pass it."""
    fstype = run(["findmnt", "-n", "-o", "FSTYPE", "--mountpoint", root]).strip()
    if fstype != "btrfs":
        raise Refusal(f"The root file system is {fstype or 'unknown'}, not btrfs: {PRODUCT} can only "
                      "add space to a btrfs root. The freed space stays free.")
    devs = [d["path"] for d in btrfs_devs(root)]
    if crypt and devs == [crypt["node"]]:
        devs = [os.path.realpath(crypt["part"])]
    for d in devs:
        kind = run(["lsblk", "-dn", "-o", "TYPE", d]).strip()
        if kind != "part":
            raise Refusal(f"The root file system sits on {d} ({kind}), e.g. an encrypted volume. "
                          "Adding a plain partition would store data unencrypted, so the freed "
                          "space stays free.")
        if disk:
            parent = run(["lsblk", "-dn", "-o", "PKNAME", d]).strip()
            if "/dev/" + parent != os.path.realpath(disk):
                raise Refusal(f"The root file system's device {d} isn't on {disk}; the space "
                              "macOS had is only added to a root on the same disk.")
    return devs


def plan_text(gpt, chosen, layout):
    m = layout["macos"]
    lines = [f"Disk {gpt['disk']} ({gb(gpt['last'])})."]
    if not m:
        lines.append("There is no macOS on this disk.")
    else:
        lines.append("RECOVERY WOULD DELETE (with all its data):")
        lines.append(f"  {m['node']}  {gb(m['size'])}  macOS container “{system_name(m)}” "
                     f"(partition {m['uuid']}), every volume in it:")
        for v in sorted(m["volumes"], key=lambda v: v["name"]):
            role = MACOS_ROLES.get(v["role"], f"{v['role']:#x}")
            lines.append(f"    volume “{v['name']}” ({role})")
    lines.append("KEPT, unchanged:")
    for p in gpt["parts"]:
        if m and p["uuid"] == m["uuid"]:
            continue
        what = {ISC: "Apple system container (iSC: LocalPolicy, xART, Hardware)",
                RECOVERY: "Apple System Recovery", EFI: "EFI partition"}.get(p["type"], p["name"]
                                                                              or p["type"])
        if p["uuid"] == layout["own"]["uuid"]:
            what = f"{PRODUCT} startup container “{system_name(layout['own'])}” and its Recovery"
        elif any(o["uuid"] == p["uuid"] for o in layout["others"]):
            what = "another startup container"
        elif p["uuid"] == chosen["esp"]:
            what = f"{PRODUCT} EFI partition"
        if p["type"] == LINUX:
            mounts = run(["findmnt", "-n", "-o", "TARGET", "--source", p["node"]],
                         check=False).split()
            what = "Linux " + (", ".join(sorted(set(mounts))) if mounts else "partition")
        lines.append(f"  {p['node']}  {gb(p['size'])}  {what}")
    lines.append(f"System firmware {chosen['system_fw']} ({chosen['iboot1']}) stays at that "
                 f"version once macOS is gone; {PRODUCT}'s startup firmware is {chosen['os_fw']}.")
    return "\n".join(lines)


def cmd_plan(a, owner=owner_state):
    chosen = read_chosen(a.chosen)
    disk = a.disk or disk_of(chosen["esp"])
    gpt = read_gpt(disk)
    layout = classify(gpt, chosen)
    print(plan_text(gpt, chosen, layout))
    state = owner(layout["own"]["node"], chosen["group"])
    if state["account"]:
        print(f"Owner for future startup changes: {state['account']} "
              f"(recorded {state['phase']}; Recovery verifies it and its password first).")
    if layout["macos"] and state["problem"]:
        print(f"\nmacOS can't be removed yet: {state['problem']}.\nDry run: nothing was changed.")
        return 3
    if layout["macos"]:
        try:
            check_removal_space(gpt, chosen, layout)
        except Refusal as error:
            print(f"\nKeep macOS. Can't confirm space for migration: {error}\n"
                  "Dry run: nothing was changed.")
            return 3
        print("\nTo remove macOS: shut down, press and hold the power button until "
              "“Loading startup options” appears, choose Options, open Terminal "
              "(Utilities → Terminal) and run:\n"
              f"    '/Volumes/{system_name(layout['own'])}/aura' remove-macos --dry-run\n"
              f"    '/Volumes/{system_name(layout['own'])}/aura' remove-macos\n"
              "Or open the app instead with "
              f"'/Volumes/{system_name(layout['own'])}/aura' and choose Utilities → Remove macOS…. "
              "It refuses unless this installation's recovery account is a working owner. "
              f"Then start {PRODUCT}; it adds the space to Linux "
              f"({gb(layout['macos']['size'])}).")
    print("\nDry run: nothing was changed.")
    return 0


def disk_of(esp):
    node = os.path.realpath(f"/dev/disk/by-partuuid/{esp.lower()}")
    parent = run(["lsblk", "-no", "PKNAME", node]).strip().splitlines()
    if not parent:
        raise Refusal("Couldn't find the disk of this installation's EFI partition.")
    return "/dev/" + parent[0]


def esp_mount(esp):
    node = os.path.realpath(f"/dev/disk/by-partuuid/{esp.lower()}")
    out = run(["findmnt", "-n", "-o", "TARGET", "--source", node], check=False).split()
    if not out:
        raise Refusal("This installation's EFI partition isn't mounted.")
    return out[0]


def write_atomic(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(obj, f, indent=2, sort_keys=True)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    fd = os.open(os.path.dirname(path), os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def check_record(gpt, chosen, record, inspect=None):
    """Checks Recovery's record against the disk: this installation's, macOS's
    partition gone. Returns (layout, freeOffset, freeSize)."""
    if (not isinstance(record, dict) or type(record.get("schema")) is not int
            or record["schema"] != 1 or record.get("phase") != "removed"):
        raise Refusal("The removal record on the EFI partition is not one this tool knows.")
    try:
        esp, removed = norm(record["espUUID"]), norm(record["removedPartitionUUID"])
        store = norm(record["installationStoreUUID"])
        norm(record["removedContainerUUID"])
        lo, n = record["freeOffset"], record["freeSize"]
        start, size = record["removedOffset"], record["removedSize"]
    except (KeyError, TypeError, ValueError, AttributeError):
        raise Refusal("The removal record on the EFI partition is incomplete; nothing was changed.")
    # Do not coerce JSON booleans, strings or floats to byte counts. The gap
    # includes the old partition plus any immediately adjacent free sectors.
    if (any(type(v) is not int or v % gpt["sector"] for v in (lo, n, start, size))
            or not gpt["first"] <= lo <= start < start + size <= lo + n <= gpt["last"]):
        raise Refusal("The removal record on the EFI partition is incomplete or its extents "
                      "don't match; nothing was changed.")
    if esp != chosen["esp"]:
        raise Refusal("The removal record belongs to another installation.")
    if removed in {p["uuid"] for p in gpt["parts"]}:
        raise Refusal("macOS's partition is still on the disk; nothing to claim.")
    layout = classify(gpt, chosen, inspect)
    if layout["macos"] is not None:
        raise Refusal("A macOS container is on the disk again; nothing was changed.")
    if layout["own"]["uuid"] != store:
        raise Refusal("The removal record names another startup container.")
    return layout, lo, n


def claim_plan(gpt, chosen, record, inspect=None):
    """Checks Recovery's record against the disk. Returns (layout, start,
    size, resume): resume is the partition a claim interrupted after
    `sfdisk --append` left exactly over the planned range, else None."""
    layout, lo, n = check_record(gpt, chosen, record, inspect)
    start = -(-lo // MIB) * MIB
    end = (lo + n) // MIB * MIB
    if end - start < MIN_CLAIM:
        raise Refusal("Less than 1 GiB was freed; nothing to claim.")
    if (lo, n) in free_extents(gpt):
        return layout, start, end - start, None
    # An earlier claim stopped after adding the partition: accept exactly one
    # partition of ours over exactly the planned range, nothing else in it.
    inside = [p for p in gpt["parts"] if p["start"] < lo + n and p["start"] + p["size"] > lo]
    if len(inside) == 1 and inside[0]["start"] == start and inside[0]["size"] == end - start \
            and inside[0]["type"] == LINUX and inside[0]["name"] == CLAIM_NAME:
        before = dict(gpt, parts=[p for p in gpt["parts"] if p is not inside[0]])
        if (lo, n) in free_extents(before):
            return layout, start, end - start, inside[0]
    raise Refusal("The space Recovery freed is no longer free; nothing was changed.")


# Claim v2: one root partition again. Recovery leaves
#   [iSC][freed][stub][ESP][/boot][root][System Recovery]
# and the end state is the normal layout
#   [iSC][stub][ESP][/boot][root][System Recovery]
# `move` (at start, /boot and the ESP not mounted) copies stub, ESP and /boot,
# in that order, byte for byte to the low end of the freed space and points
# their GPT entries there (same GPT UUID, type, name, attributes). `claim`
# then makes a partition from the end of /boot to the old root, moves the
# btrfs root onto it (device add, device remove), deletes the old root's
# entry and gives the new one the old root's GPT UUID, name and end. The GPT
# and the btrfs device list say where a claim stands; claimed.json carries
# the plan so a stopped claim is checked against it before it continues.


def align_up(x, a=MIB):
    return -(-x // a) * a


def v2_parts(gpt, layout, chosen, devs):
    """The partitions between Apple's iSC container and System Recovery, by
    role: stub, esp, boot, then one or two root partitions."""
    parts = gpt["parts"]
    mid = parts[1:-1]
    if len(mid) not in (4, 5) or layout["others"]:
        raise Refusal(f"Between Apple's containers this disk has {len(mid)} partitions; moving "
                      "needs exactly this installation's startup container, EFI partition, /boot "
                      "and root.")
    stub, esp, boot, roots = mid[0], mid[1], mid[2], mid[3:]
    if stub["uuid"] != layout["own"]["uuid"]:
        raise Refusal("This installation's startup container isn't the first partition after "
                      "Apple's iSC container.")
    if esp["uuid"] != chosen["esp"] or esp["type"] != EFI:
        raise Refusal("This installation's EFI partition doesn't follow its startup container.")
    if boot["type"] not in BOOT_TYPES or boot["node"] in devs:
        raise Refusal("The partition after the EFI partition isn't a separate /boot.")
    if any(r["type"] not in ROOT_TYPES for r in roots):
        raise Refusal("The partitions after /boot aren't Linux partitions.")
    return {"isc": parts[0], "stub": stub, "esp": esp, "boot": boot, "roots": roots,
            "rec": parts[-1]}


def move_targets(parts):
    """Where stub, ESP and /boot go: one after another from the end of the iSC
    container, each 1 MiB aligned. Also the new root's start. Depends only
    on the iSC end and the sizes, so every stage of a claim gets the same."""
    at, to = parts["isc"]["start"] + parts["isc"]["size"], {}
    for k in MOVED:
        to[k] = align_up(at)
        at = to[k] + parts[k]["size"]
    return to, align_up(at)


def v2_plan(parts, to, root_start):
    root = parts["roots"][0]
    return {"moves": {k: {"uuid": parts[k]["uuid"], "from": parts[k]["start"], "to": to[k],
                          "size": parts[k]["size"]} for k in MOVED},
            "root": {"uuid": root["uuid"], "name": root["name"], "start": root["start"],
                     "end": root["start"] + root["size"]},
            "newRoot": {"start": root_start, "size": root["start"] - root_start}}


def initial_move_plan(parts, devs, to, root_start):
    """Shared no-overlap checks before removal and on the first move."""
    order = [parts["stub"], parts["esp"], parts["boot"]] + parts["roots"]
    for a, b in zip(order, order[1:]):
        if b["start"] - (a["start"] + a["size"]) >= MIB:
            raise Refusal(f"{a['node']} and {b['node']} aren't next to each other.")
    if len(parts["roots"]) != 1 or parts["roots"][0]["node"] not in devs or len(devs) != 1:
        raise Refusal("The btrfs root isn't on exactly one partition after /boot.")
    for k in MOVED:
        if to[k] + parts[k]["size"] > parts[k]["start"]:
            raise Refusal(f"The {MOVE_NAMES[k]} is bigger than the space macOS had; its copy "
                          "would overlap it.")
    plan = v2_plan(parts, to, root_start)
    if plan["newRoot"]["size"] < MIN_CLAIM:
        raise Refusal("Less than 1 GiB would be left for the root; nothing to claim.")
    return plan


def v2_stage(gpt, chosen, record, v2, devs, inspect=None):
    """Where a one-root-partition claim stands, from the disk. `v2` is the
    claimed.json of an earlier v2 claim of the same removal (else None),
    `devs` the nodes of the btrfs root. Returns {"stage", "plan", ...}:
    initial (nothing moved; "next" is stub), move ("next" names the
    partition to move), root-create, root-add, root-remove, root-merge,
    root-resize, finish (a root kept on two devices). Anything else refuses."""
    layout, lo, n = check_record(gpt, chosen, record, inspect)
    devs = set(devs)
    parts = v2_parts(gpt, layout, chosen, devs)
    to, root_start = move_targets(parts)
    pending = [k for k in MOVED if parts[k]["start"] != to[k]]
    if pending != list(MOVED[len(MOVED) - len(pending):]):
        raise Refusal("The startup container, EFI partition and /boot aren't where a claim "
                      "would have left them; nothing was changed.")
    isc_end = parts["isc"]["start"] + parts["isc"]["size"]
    if len(pending) == len(MOVED):
        if isc_end != lo or lo + n != parts["stub"]["start"]:
            raise Refusal("The space Recovery freed isn't directly before the startup container.")
        plan = initial_move_plan(parts, devs, to, root_start)
        if v2 is not None and v2.get("v2") != plan:
            raise Refusal("claimed.json has another plan than this disk gives; nothing was changed.")
        return {"stage": "initial", "plan": plan, "next": "stub"}
    plan = (v2 or {}).get("v2")
    if not isinstance(plan, dict):
        raise Refusal("The startup container or EFI partition was moved, but the EFI partition "
                      "has no claim record for it; nothing was changed.")
    try:
        moves, old, new = plan["moves"], plan["root"], plan["newRoot"]
        if isc_end != lo or lo + n != moves["stub"]["from"]:
            raise Refusal("The recorded free extent no longer matches the original startup "
                          "container position; nothing was changed.")
        for k in MOVED:
            m, p = moves[k], parts[k]
            if (m["uuid"], m["size"], m["to"]) != (p["uuid"], p["size"], to[k]) or \
                    p["start"] != (m["from"] if k in pending else m["to"]):
                raise Refusal(f"The {MOVE_NAMES[k]} isn't where claimed.json says; nothing was "
                              "changed.")
        if (new["start"], new["size"]) != (root_start, old["start"] - root_start):
            raise Refusal("claimed.json's root plan doesn't fit this disk; nothing was changed.")
    except (KeyError, TypeError):
        raise Refusal("claimed.json on the EFI partition is incomplete; nothing was changed.")
    roots = parts["roots"]
    first = roots[0]
    as_old = first["uuid"] == old["uuid"]
    if pending:
        if len(roots) != 1 or not as_old or first["start"] != old["start"] \
                or first["start"] + first["size"] != old["end"]:
            raise Refusal("The root partition changed while partitions were being moved.")
        return {"stage": "move", "plan": plan, "next": pending[0]}
    if len(roots) == 1:
        if as_old and first["node"] in devs and first["start"] == old["start"] \
                and first["start"] + first["size"] == old["end"]:
            return {"stage": "root-create", "plan": plan, "old": first,
                    "start": new["start"], "size": new["size"]}
        if as_old and first["node"] in devs and first["start"] == root_start \
                and first["start"] + first["size"] == old["end"]:
            return {"stage": "root-resize", "plan": plan, "root": first}
        raise Refusal("The root partition isn't where a claim would have left it.")
    prev = roots[1]
    if first["start"] != new["start"] or first["size"] != new["size"] \
            or first["name"] != CLAIM_NAME or first["type"] != LINUX or prev["uuid"] != old["uuid"] \
            or prev["start"] != old["start"] or prev["start"] + prev["size"] != old["end"]:
        raise Refusal("The partitions after /boot aren't the ones this claim made.")
    stage = {(False, True): "root-add", (True, True): "root-remove",
             (True, False): "root-merge"}.get((first["node"] in devs, prev["node"] in devs))
    if stage == "root-remove" and v2.get("migrate") is False:
        stage = "finish"
    if stage is None or (stage == "root-merge" and v2.get("migrate") is not True):
        raise Refusal("The root file system's devices aren't the ones this claim expects.")
    return {"stage": stage, "plan": plan, "new": first, "old": prev}


# The GPT is edited here, raw, not through an sfdisk dump: a dump round trip
# rewrites every entry and drops the attribute bits it can't print (3-47).
# Only the planned fields of the planned entries change; everything else in
# the 128-byte entries and the headers is kept byte for byte, and both copies
# are read back and compared with what was meant.
GPT_SIG = b"EFI PART"
ENTRY = 128
ZERO_GUID = bytes(16)


def _crc(b):
    return zlib.crc32(b) & 0xFFFFFFFF


def gpt_header(blk):
    """A GPT header sector, parsed and CRC-checked, or None."""
    if blk[:8] != GPT_SIG:
        return None
    hsize, crc = struct.unpack_from("<II", blk, 12)
    if hsize < 92 or hsize > len(blk):
        return None
    h = bytearray(blk[:hsize])
    h[16:20] = bytes(4)
    if _crc(h) != crc:
        return None
    my, alt, first, last = struct.unpack_from("<QQQQ", blk, 24)
    ent_lba, n, esz, ent_crc = struct.unpack_from("<QIII", blk, 72)
    if esz != ENTRY or not 0 < n <= 1024:
        return None
    return {"raw": bytes(blk), "size": hsize, "my": my, "alt": alt, "first": first,
            "last": last, "guid": bytes(blk[56:72]), "entries": ent_lba, "n": n,
            "crc": ent_crc}


def gpt_load(io, ss, disk_bytes):
    """Both copies of the table: {"primary", "backup"} headers (None when
    invalid) and "entries", the live entry array (the primary's when valid,
    else the backup's) as a list of 128-byte bytes."""
    out = {"ss": ss}
    for which, lba in (("primary", 1), ("backup", None)):
        if lba is None:
            p = out["primary"]
            lba = p["alt"] if p else disk_bytes // ss - 1
        h = gpt_header(io.read(lba * ss, ss))
        if h:
            n = h["n"] * ENTRY
            raw = io.read(h["entries"] * ss, -(-n // ss) * ss)[:n]
            if _crc(raw) != h["crc"] or h["my"] != lba:
                h = None
            else:
                h["array"] = raw
        out[which] = h
    live = out["primary"] or out["backup"]
    if live is None:
        raise Refusal("This disk's GUID partition table is unreadable (both copies).")
    arr = live["array"]
    out["entries"] = [arr[i:i + ENTRY] for i in range(0, len(arr), ENTRY)]
    return out


def entry_info(e):
    first, last, attrs = struct.unpack_from("<QQQ", e, 32)
    return {"type": str(uuid.UUID(bytes_le=bytes(e[0:16]))).upper(),
            "uuid": str(uuid.UUID(bytes_le=bytes(e[16:32]))).upper(),
            "first": first, "last": last, "attrs": attrs,
            "name": bytes(e[56:128]).decode("utf-16-le", "replace").split("\0", 1)[0]}


def _slot(entries, uid):
    hits = [i for i, e in enumerate(entries)
            if e[0:16] != ZERO_GUID and entry_info(e)["uuid"] == norm(uid)]
    if len(hits) != 1:
        raise Refusal(f"The partition table has {len(hits)} entries with GPT UUID {uid}.")
    return hits[0]


def gpt_apply(entries, ss, ops, first_usable, last_usable):
    """The entry array after `ops`, each one of:
      ("move", uuid, start)   the entry's first and last LBA shifted to start
      ("add", start, size, type, name, uuid)   a new entry in the first free slot
      ("extend", uuid, end)   the entry's last LBA set so it ends at byte `end`
      ("merge", new, old)     new's slot gets old's whole entry with new's first
                              LBA (old's GPT UUID, type, name, attributes, end);
                              old's slot is emptied
    Byte offsets and sizes. Nothing else changes."""
    out = [bytearray(e) for e in entries]
    for op in ops:
        if op[0] == "move":
            i = _slot(out, op[1])
            info = entry_info(out[i])
            if op[2] % ss:
                raise Refusal("A partition boundary isn't on a sector boundary.")
            first = op[2] // ss
            struct.pack_into("<QQ", out[i], 32, first, first + info["last"] - info["first"])
        elif op[0] == "extend":
            i = _slot(out, op[1])
            if op[2] % ss or op[2] // ss <= entry_info(out[i])["first"]:
                raise Refusal("A partition boundary isn't on a sector boundary.")
            struct.pack_into("<Q", out[i], 40, op[2] // ss - 1)
        elif op[0] == "add":
            _, start, size, ptype, name, uid = op
            if start % ss or size % ss or size <= 0:
                raise Refusal("A partition boundary isn't on a sector boundary.")
            free = [i for i, e in enumerate(out) if e[0:16] == ZERO_GUID]
            if not free:
                raise Refusal("The partition table has no free entry.")
            e = bytearray(ENTRY)
            e[0:16] = uuid.UUID(ptype).bytes_le
            e[16:32] = uuid.UUID(uid).bytes_le
            struct.pack_into("<QQQ", e, 32, start // ss, (start + size) // ss - 1, 0)
            enc = name.encode("utf-16-le")[:72]
            e[56:56 + len(enc)] = enc
            out[free[0]] = e
        elif op[0] == "merge":
            i, j = _slot(out, op[1]), _slot(out, op[2])
            first = entry_info(out[i])["first"]
            e = bytearray(out[j])
            struct.pack_into("<Q", e, 32, first)
            out[i], out[j] = e, bytearray(ENTRY)
        else:
            raise ValueError(op)
    for e in out:
        if e[0:16] != ZERO_GUID:
            info = entry_info(e)
            if not first_usable <= info["first"] <= info["last"] <= last_usable:
                raise Refusal("A partition would lie outside the disk's usable range.")
    return [bytes(e) for e in out]


def _header_bytes(h, ss, my, alt, ent_lba, ent_crc):
    b = bytearray(h["raw"][:ss].ljust(ss, b"\0"))
    struct.pack_into("<QQ", b, 24, my, alt)
    struct.pack_into("<Q", b, 72, ent_lba)
    struct.pack_into("<I", b, 88, ent_crc)
    struct.pack_into("<I", b, 16, 0)
    struct.pack_into("<I", b, 16, _crc(bytes(b[:h["size"]])))
    return bytes(b)


def gpt_store(io, t, entries):
    """Writes `entries` into both copies: backup first, then primary, each
    synced. Each copy's header and entries go out in ONE write where they
    are contiguous (entries at LBA 2 after the primary header at LBA 1, the
    backup's entries just before its header; always so on Apple's and
    sfdisk's tables), with SIGTERM, SIGINT and SIGHUP held off, so the
    process can't stop between a copy's entries and its header. That
    matters: Linux reads only the primary (it uses the backup only with the
    `gpt` kernel parameter), and a primary whose entries don't match its
    header shows no partitions at all. A stop before the primary's write
    leaves the old primary, valid; after it, the new one. Header fields
    other than the entry CRC (and LBAs, when a copy was invalid) are kept."""
    ss = t["ss"]
    arr = b"".join(entries)
    crc = _crc(arr)
    p, b = t["primary"], t["backup"]
    live = p or b
    n_sectors = -(-len(arr) // ss)
    pad = arr.ljust(n_sectors * ss, b"\0")
    if b:
        b_my, b_ent = b["my"], b["entries"]
    else:
        b_my = p["alt"]
        b_ent = b_my - n_sectors
    p_ent = p["entries"] if p else 2
    b_hdr = _header_bytes(b or live, ss, b_my, 1, b_ent, crc)
    p_hdr = _header_bytes(p or live, ss, 1, b_my, p_ent, crc)
    held = (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)
    old = signal.pthread_sigmask(signal.SIG_BLOCK, held)
    try:
        if b_ent + n_sectors == b_my:
            io.write(b_ent * ss, pad + b_hdr)
        else:
            io.write(b_ent * ss, pad)
            io.write(b_my * ss, b_hdr)
        io.sync()
        if p_ent == 2:
            io.write(1 * ss, p_hdr + pad)
        else:
            io.write(p_ent * ss, pad)
            io.write(1 * ss, p_hdr)
        io.sync()
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, old)


class FileIO:
    """A disk image in a regular file (tests)."""

    def __init__(self, path):
        self.fd = os.open(path, os.O_RDWR | os.O_CLOEXEC)

    def read(self, off, n):
        return os.pread(self.fd, n, off)

    def write(self, off, data):
        if os.pwrite(self.fd, data, off) != len(data):
            raise Refusal(f"Short write at byte {off}.")

    def sync(self):
        os.fsync(self.fd)

    def close(self):
        os.close(self.fd)


def disk_io(disk):
    if stat.S_ISBLK(os.stat(disk).st_mode):
        return Direct(disk, write=True)
    return FileIO(disk)


def gpt_edit(disk, gpt, ops, before_store=None):
    """One edit of the table (gpt_apply), written to both copies, read back
    and compared: both copies must hold exactly the planned entry array and
    keep the header fields. Returns the new table as read_gpt sees it."""
    ss = gpt["sector"]
    io = disk_io(disk)
    try:
        size = os.lseek(io.fd, 0, os.SEEK_END)
        before = gpt_load(io, ss, size)
        live = before["primary"] or before["backup"]
        other = before["backup"] if before["primary"] else None
        if other and (other["guid"], other["first"], other["last"], other["n"]) != \
                (live["guid"], live["first"], live["last"], live["n"]):
            raise Refusal("The two copies of the partition table disagree about the disk; "
                          "nothing was changed.")
        want = gpt_apply(before["entries"], ss, ops, live["first"], live["last"])
        if before_store is not None:
            before_store()
        gpt_store(io, before, want)
        after = gpt_load(io, ss, size)
    finally:
        io.close()
    for which in ("primary", "backup"):
        h = after[which]
        if not h or h["array"] != b"".join(want):
            raise Refusal(f"The {which} partition table didn't come out as planned; stop and "
                          f"check `sfdisk -l {disk}`.")
        if (h["guid"], h["first"], h["last"], h["n"]) != \
                (live["guid"], live["first"], live["last"], live["n"]):
            raise Refusal(f"The {which} partition table header changed; stop and check.")
    if stat.S_ISBLK(os.stat(disk).st_mode):
        run(["blockdev", "--flushbufs", disk], check=False)
    new = read_gpt(disk)
    got = sorted((p["uuid"], p["start"], p["size"], p["type"]) for p in new["parts"])
    meant = sorted((i["uuid"], i["first"] * ss, (i["last"] - i["first"] + 1) * ss, i["type"])
                   for i in map(entry_info, want) if i["type"] != str(uuid.UUID(int=0)).upper())
    if got != meant:
        raise Refusal(f"sfdisk reads the new partition table differently; stop and check "
                      f"`sfdisk -l {disk}`.")
    return new


def gpt_raw_entries(disk, ss):
    """Every used entry of both copies, raw (hex), by GPT UUID: for tests and
    evidence."""
    io = disk_io(disk)
    try:
        t = gpt_load(io, ss, os.lseek(io.fd, 0, os.SEEK_END))
    finally:
        io.close()
    out = {}
    for which in ("primary", "backup"):
        h = t[which]
        arr = h["array"] if h else b""
        for i in range(0, len(arr), ENTRY):
            e = arr[i:i + ENTRY]
            if e[0:16] != ZERO_GUID:
                out.setdefault(entry_info(e)["uuid"], {})[which] = (i // ENTRY + 1, e.hex())
    return out


def root_references(texts, part):
    """Which texts name the root partition itself (its GPT UUID, its GPT
    name or its kernel name) rather than its file system. Those would point
    at a partition without the root while it moves."""
    hits = []
    uid, kname = part["uuid"].lower(), os.path.basename(part["node"])
    name = (part.get("name") or "").lower()
    for path, text in texts:
        low = text.lower()
        if uid in low:
            hits.append(f"{path} (PARTUUID {uid})")
        if name and re.search(r'(partlabel=|by-partlabel/)"?' + re.escape(name) + r'(?=["\s,]|$)',
                              low):
            hits.append(f"{path} (PARTLABEL {name})")
        if re.search(r"(?<![\w-])" + re.escape(kname) + r"(?![\w-])", text):
            hits.append(f"{path} ({kname})")
    return hits


def root_fits(used, size):
    """btrfs can move `used` bytes of allocated chunks onto a `size` device,
    with 1 GiB to spare for metadata."""
    return used + MIN_CLAIM <= size


def read_record(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError) as e:
        raise Refusal(f"The removal record {path} is unreadable ({e}); nothing was changed.")


def wait_for_partition(disk, node, number, partuuid):
    """The kernel's node for the new partition, checked by its GPT UUID."""
    for attempt in range(2):
        if not os.path.exists(node):
            run(["partx", "--add" if attempt == 0 else "--update", "--nr", number, disk],
                check=False)
            run(["udevadm", "settle", "--timeout=10"], check=False)
        if os.path.exists(node):
            got = run(["blkid", "-p", "-s", "PART_ENTRY_UUID", "-o", "value", node],
                      check=False).strip()
            if got and norm(got) == partuuid:
                return
            raise Refusal(f"{node} isn't the partition just added (GPT UUID {got or 'unknown'}); "
                          "nothing more was changed.")
    raise Refusal(f"The kernel didn't show the new partition {node}; restart and run "
                  "`sudo aurora-whole-disk claim` again.")


def test_stop(point):
    """Test-only (image-test.sh): die here, as a power cut would, when
    TEST_STOP names this point. Inert when it is unset."""
    if os.environ.get(TEST_STOP) == point:
        print(f"aurora-whole-disk: test stop at {point}", file=sys.stderr, flush=True)
        os.kill(os.getpid(), signal.SIGKILL)


def partnum(node):
    m = re.search(r"(\d+)$", node)
    if not m:
        raise Refusal(f"Couldn't tell the partition number of {node}.")
    return m.group(1)


def kernel_parts(disk):
    """The kernel's partitions of `disk`: number -> (start, size) in bytes."""
    base = f"/sys/class/block/{os.path.basename(os.path.realpath(disk))}"
    out = {}
    for e in os.listdir(base):
        d = os.path.join(base, e)
        if os.path.exists(os.path.join(d, "partition")):
            def val(name):
                with open(os.path.join(d, name)) as f:
                    return int(f.read())
            out[str(val("partition"))] = (val("start") * 512, val("size") * 512)
    return out


def kernel_sync(disk, gpt, locked=False):
    """Brings the kernel's partitions in line with the GPT where they differ
    (a stop between a table write and partx leaves them stale). Partitions
    in use can only change size; those that can't change are left as they
    are and checked by the caller. A partition the GPT no longer has stays
    while systemd units still need it (bound_to); returns those, by node. With the disk locked (disk_locked) udev
    leaves its partitions alone, so there is nothing to wait for."""
    want = {partnum(p["node"]): (p["start"], p["size"]) for p in gpt["parts"]}
    held = {}
    for _ in range(5):
        have = kernel_parts(disk)
        gone = [nr for nr in have if nr not in want]
        for nr in gone:
            node = kernel_node(disk, nr)
            units = bound_to(node) if node else []
            if units:
                # Taking it away would stop these units (unmount /home, /var).
                held[node] = units
        todo = [["--delete", nr] for nr in gone if kernel_node(disk, nr) not in held] + \
               [["--add" if nr not in have else "--update", nr]
                for nr, g in want.items() if have.get(nr) != g]
        if not todo:
            return held
        for op, nr in todo:
            run(["partx", op, "--nr", nr, disk], check=False)
        if not locked:
            run(["udevadm", "settle", "--timeout=30"], check=False)
    return held


def kernel_node(disk, nr):
    """/dev node of the kernel's partition number `nr` of `disk`, or None."""
    base = f"/sys/class/block/{os.path.basename(os.path.realpath(disk))}"
    for e in os.listdir(base):
        try:
            with open(os.path.join(base, e, "partition")) as f:
                if f.read().strip() == str(nr):
                    return f"/dev/{e}"
        except OSError:
            pass
    return None


@contextlib.contextmanager
def reservation_locked(run_dir):
    """Serialize consuming an EFI reservation with retiring it in aurora-restore.

    The GPT lock alone leaves a window between reading removed.json and the
    first edit. Keep this lock for the operation, including any confirmation.
    It stays on tmpfs when the EFI partition or root moves.
    """
    os.makedirs(run_dir, mode=0o700, exist_ok=True)
    fd = os.open(run_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC | os.O_NOFOLLOW)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Refusal("Another whole-disk operation is running. Wait for it to finish.") from None
        yield
    finally:
        os.close(fd)


@contextlib.contextmanager
def disk_locked(disk):
    """The whole disk locked the way systemd-udevd honours (BSD flock,
    systemd.io/BLOCK_DEVICE_LOCKING), so udev doesn't probe partitions
    while they are copied and re-pointed. Waits for pending events first."""
    run(["udevadm", "settle", "--timeout=30"], check=False)
    fd = os.open(disk, os.O_RDONLY | os.O_CLOEXEC)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)
    run(["udevadm", "settle", "--timeout=30"], check=False)


def require_geometry(disk, part):
    if kernel_parts(disk).get(partnum(part["node"])) != (part["start"], part["size"]):
        raise StaleGeometry(f"The kernel doesn't show {part['node']} where the partition table has "
                            "it; restart and the claim continues.")


@contextlib.contextmanager
def exclusive(node, what):
    """Holds `node` open exclusively: fails when it is mounted or in use,
    and keeps anyone from mounting it meanwhile."""
    try:
        fd = os.open(node, os.O_RDONLY | os.O_EXCL | os.O_CLOEXEC)
    except OSError as e:
        if e.errno == errno.EBUSY:
            raise Refusal(f"The {what} ({node}) is in use (mounted?); it can only move while "
                          "nothing uses it.")
        raise Refusal(f"Couldn't open {node} ({e}).")
    try:
        yield fd
    finally:
        os.close(fd)


class Progress:
    """Reports to the PROGRESS_ENV command. It is never waited for: while the
    root is frozen a child that writes to it would not end until the thaw,
    so a report is skipped while the one before it still runs."""

    def __init__(self, clock=time.monotonic, start=subprocess.Popen, pause=time.sleep):
        self.clock, self.start, self.pause = clock, start, pause
        self.shown = None
        self.child = None
        self.last = None
        self.meter = None

    def say(self, percent, text, force=True, hold=0):
        """With `hold`, the report is given that many seconds to be seen
        (the last one before a restart): it waits for the report before it,
        then for this one, and for the rest of the time."""
        argv = shlex.split(os.environ.get(PROGRESS_ENV, ""))
        if not argv:
            return
        now = self.clock()
        if not force and self.last is not None and now - self.last < 1:
            return
        until = now + hold
        while self.child is not None and self.child.poll() is None:
            if self.clock() >= until:
                return
            self.pause(0.1)
        self.last = now
        try:
            self.child = self.start(
                argv + ["" if percent is None else str(percent), text],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True)
        except OSError:
            self.child = None
        if hold:
            self.pause(max(until - self.clock(), 0))

    def measure(self, total, text, lo=0, hi=100):
        """Until `done`, every chunk read from the disk counts toward `total`
        bytes, shown between `lo` and `hi` percent with the time left."""
        self.meter = {"total": max(total, 1), "at": 0, "text": text, "lo": lo, "hi": hi,
                      "since": self.clock()}
        self.shown = None
        self.say(lo, text + ".")

    def add(self, n):
        m = self.meter
        if m is None:
            return
        m["at"] = min(m["at"] + n, m["total"])
        spent = self.clock() - m["since"]
        left = ""
        if spent >= 5 and m["at"]:
            # The estimate wavers around each minute: it only goes down, unless
            # the copy slowed by more than a minute.
            minutes = int((m["total"] - m["at"]) * spent / m["at"]) // 60 + 1
            if self.shown is None or minutes < self.shown or minutes > self.shown + 1:
                self.shown = minutes
            left = ", " + time_left(self.shown)
        self.say(m["lo"] + (m["hi"] - m["lo"]) * m["at"] // m["total"],
                 m["text"] + left + ".", force=False)

    def done(self):
        self.meter = None


def time_left(minutes):
    if minutes <= 1:
        return "less than a minute left"
    if minutes < 60:
        return f"about {minutes} minutes left"
    return f"about {minutes // 60} h {minutes % 60} min left"


PROGRESS = Progress()
KEEP_ON = "Don't turn off your Mac"


class Direct:
    """Unbuffered (O_DIRECT) access to a block device, so what is read is
    what is on the disk, not a cached page."""

    def __init__(self, path, write=False):
        self.fd = os.open(path, (os.O_RDWR if write else os.O_RDONLY) | os.O_DIRECT | os.O_CLOEXEC)
        self.buf = mmap.mmap(-1, CHUNK)

    def close(self):
        os.close(self.fd)
        self.buf.close()

    def chunks(self, off, n):
        done = 0
        while done < n:
            k = min(CHUNK, n - done)
            with memoryview(self.buf)[:k] as mv:
                if os.preadv(self.fd, [mv], off + done) != k:
                    raise Refusal(f"Short read at byte {off + done}.")
                yield done, mv
            done += k
            PROGRESS.add(k)

    def read(self, off, n):
        out = bytearray()
        for _, mv in self.chunks(off, n):
            out += mv
        return bytes(out)

    def write(self, off, data):
        if len(data) > CHUNK:
            raise ValueError("write too big")
        self.buf[:len(data)] = data
        with memoryview(self.buf)[:len(data)] as mv:
            if os.pwritev(self.fd, [mv], off) != len(data):
                raise Refusal(f"Short write at byte {off}.")

    def sync(self):
        os.fsync(self.fd)

    def sha256(self, off, n):
        h = hashlib.sha256()
        for _, mv in self.chunks(off, n):
            h.update(mv)
        return h.hexdigest()

    def copy(self, src, dst, n, progress=False):
        if dst < src + n and src < dst + n:
            raise Refusal("The copy would overlap the partition it copies; nothing was changed.")
        h = hashlib.sha256()
        for done, mv in self.chunks(src, n):
            h.update(mv)
            if os.pwritev(self.fd, [mv], dst + done) != len(mv):
                raise Refusal(f"Short write at byte {dst + done}.")
            if progress and done and done % (4 << 30) == 0:
                print(f"  copied {gb(done)} of {gb(n)}", flush=True)
        os.fsync(self.fd)
        return h.hexdigest()


@contextlib.contextmanager
def esp_mounted(node, run_dir, write=False):
    """The (otherwise unmounted) ESP mounted at a private directory."""
    where = os.path.join(run_dir, "esp")
    os.makedirs(where, mode=0o700, exist_ok=True)
    if os.path.ismount(where):
        raise Refusal(f"{where} is already mounted.")
    run(["mount", "-t", "vfat", "-o", ("rw" if write else "ro") + ",nodev,nosuid,noexec",
         node, where])
    try:
        yield where
    finally:
        run(["umount", where])


def root_fsid(root):
    m = re.search(r"uuid:\s*([0-9a-f-]{36})", run(["btrfs", "filesystem", "show", "--raw", root]))
    return m.group(1) if m else None


def udev_follow(root, nodes, want=None):
    """Has udev probe `nodes` again (a partition btrfs just took or let go of
    gets no event of its own) and, with `want`, checks that the file
    system's /dev/disk/by-uuid link names it. systemd binds every mount by
    UUID (/home, /var subvolumes) to the device behind that link: if it
    still named the old partition when that partition goes, systemd would
    unmount them."""
    run(["udevadm", "trigger", "--action=change"] + list(nodes), check=False)
    run(["udevadm", "settle", "--timeout=30"], check=False)
    if want is None:
        return
    fsid = root_fsid(root)
    link = f"/dev/disk/by-uuid/{fsid}"
    for _ in range(10):
        if os.path.realpath(link) == os.path.realpath(want):
            return
        time.sleep(1)
        run(["udevadm", "settle", "--timeout=30"], check=False)
    raise Refusal(f"{link} doesn't name {want} yet; the old partition stays until it does "
                  "(run the claim again, or restart).")


def bound_to(node):
    """systemd units that need (BindsTo or Requires) any device unit of
    partition `node` (its node, its /dev/disk/by-* aliases). Removing the
    partition from the kernel stops them: systemd ties a mount to the device
    /proc/self/mountinfo names, and btrfs keeps naming the device a file
    system was mounted from, so /home and /var would be unmounted."""
    sysfs = os.path.realpath(f"/sys/class/block/{os.path.basename(node)}")
    lines = run(["systemctl", "list-units", "--type=device", "--all", "--plain", "--no-legend",
                 "--no-pager"], check=False).splitlines()
    units = [line.split()[0] for line in lines if line.strip()]
    if not units:
        return []
    out, cur = [], {}
    shown = run(["systemctl", "show", "-p", "Id", "-p", "SysFSPath", "-p", "BoundBy",
                 "-p", "RequiredBy"] + units, check=False)
    for line in shown.splitlines() + [""]:
        if not line.strip():
            if cur.get("SysFSPath") and os.path.realpath(cur["SysFSPath"]) == sysfs:
                out += cur.get("BoundBy", "").split() + cur.get("RequiredBy", "").split()
            cur = {}
        elif "=" in line:
            k, v = line.split("=", 1)
            cur[k] = v
    return sorted(set(out))


def kick_mountinfo(run_dir):
    """A mount and unmount, so systemd re-reads /proc/self/mountinfo (btrfs
    names its new device there without a mount event of its own)."""
    d = os.path.join(run_dir, "kick")
    os.makedirs(d, mode=0o700, exist_ok=True)
    if run(["mount", "-t", "tmpfs", "-o", "size=4k,mode=0700", "aurora-whole-disk", d],
           check=False) is not None:
        run(["umount", d], check=False)


def btrfs_devs(root):
    """devid, size, used (allocated) and path of each device of the btrfs at `root`."""
    # An inaccessible device can still appear in a successful listing as
    # size 0 used 0 path /dev/... MISSING. Neither a shrink nor an encrypted
    # copy may use that geometry. Never ignore an unrecognised second row.
    out, expected = [], None
    error = "Couldn't verify all btrfs root devices and their allocation."
    for line in run(["btrfs", "filesystem", "show", "--raw", root]).splitlines():
        line = line.strip()
        if line.startswith("Total devices"):
            count = re.match(r"Total devices\s+(\d+)\b", line)
            if not count or expected is not None:
                raise Refusal(error)
            expected = int(count[1])
        if not line.startswith("devid"):
            continue
        m = re.fullmatch(r"devid\s+(\d+)\s+size\s+(\d+)\s+used\s+(\d+)\s+path\s+(/\S+)", line)
        if not m:
            raise Refusal(error)
        devid, size, used, path = m[1], int(m[2]), int(m[3]), os.path.realpath(m[4])
        if not path.startswith("/dev/") or not size or used > size:
            raise Refusal(error)
        if any(d["devid"] == devid or d["path"] == path for d in out):
            raise Refusal(error)
        out.append({"devid": devid, "size": size, "used": used, "path": path})
    if (expected is not None and expected != len(out)) or not any(d["used"] for d in out):
        raise Refusal(error)
    return out


def reference_texts(root, disk, gpt):
    """Where a root partition could be named: the running kernel's command
    line, fstab, crypttab, kernel command-line files, and boot entries on
    whichever of this disk's partitions are mounted."""
    paths = ["/proc/cmdline"] + [os.path.join(root, f) for f in
                                 ("etc/fstab", "etc/crypttab", "etc/kernel/cmdline",
                                  "etc/default/grub")]
    for p in gpt["parts"]:
        for m in run(["findmnt", "-n", "-o", "TARGET", "--source", p["node"]],
                     check=False).split():
            for pat in ("loader/entries/*.conf", "grub2/grub.cfg", "grub/grub.cfg",
                        "EFI/*/grub.cfg"):
                paths += sorted(glob.glob(os.path.join(m, pat)))
    texts = []
    for path in paths:
        try:
            with open(path, errors="replace") as f:
                texts.append((path, f.read()))
        except OSError:
            pass
    return texts


def swap_problem(swaps, where, devs):
    """A swap file or partition on the root's devices (btrfs can't move an
    active swap file off a device), from /proc/swaps; `where(path)` gives the
    block device a file lives on."""
    for line in swaps.splitlines()[1:]:
        f = line.split()
        if len(f) < 2:
            continue
        path = f[0].replace("\\040", " ")
        dev = os.path.realpath(path) if f[1] == "partition" else where(path)
        if dev and dev in devs:
            return f"{path} is swap on the root file system; turn it off (swapoff) first"
    return None


def file_device(path):
    src = run(["findmnt", "-n", "-o", "SOURCE", "--target", path], check=False).strip()
    return os.path.realpath(src.split("[", 1)[0]) if src.startswith("/dev/") else None


def migrate_problem(root, disk, gpt, old, new_size):
    """Why the root can't be moved onto the new partition, or None."""
    devs = btrfs_devs(root)
    if len(devs) != 1:
        return f"the btrfs root has {len(devs)} devices"
    try:
        with open("/proc/swaps") as f:
            swaps = f.read()
    except OSError:
        swaps = ""
    problem = swap_problem(swaps, file_device, {d["path"] for d in devs})
    if problem:
        return problem
    if not root_fits(devs[0]["used"], new_size):
        return (f"the root holds {gb(devs[0]['used'])} and the space macOS had is "
                f"{gb(new_size)}, too little to move it there")
    refs = root_references(reference_texts(root, disk, gpt), old)
    if refs:
        return "the root partition itself is named in " + "; ".join(refs)
    return None


def crypt_need(crypt, fs_size, part_size):
    """How much of the root partition, from its start, holds the LUKS header
    and the encrypted file system (to the next 4096 bytes, a whole number
    of sectors on every disk)."""
    return min(align_up(crypt["offset"] + fs_size, 4096), part_size)


def crypt_fs_room(crypt, hole):
    """The largest file system whose ciphertext, after the LUKS header, fits
    in `hole` bytes."""
    return max(0, (hole - crypt["offset"]) // MIB * MIB)


def crypt_copy_space(crypt, part, hole, devs):
    """Check copy geometry and the user's actual Btrfs allocation.

    Check again under freeze before copying or just before a resize. The
    amount to copy depends on the filesystem size, while the safe shrink
    limit depends on allocated chunks, including duplicated metadata.
    """
    if len(devs) != 1 or devs[0]["path"] != crypt["node"]:
        raise Refusal("the btrfs root isn't on exactly the one encrypted volume")
    if os.path.realpath(crypt["part"]) != os.path.realpath(part["node"]):
        raise Refusal(f"the encrypted volume is on {crypt['part']}, not on {part['node']}")
    fs = devs[0]
    if not (0 <= crypt["offset"] and 0 < fs["used"] <= fs["size"] <= crypt["length"]
            and crypt["offset"] + crypt["length"] <= part["size"]):
        raise Refusal("the encrypted volume and btrfs geometry disagree")
    room = crypt_fs_room(crypt, hole)
    if room <= MIN_CLAIM:
        raise Refusal("the aligned copy space cannot hold the encrypted root and 1 GiB reserve")
    if not root_fits(fs["used"], room):
        limit = room - MIN_CLAIM
        excess = fs["used"] - limit
        raise AllocationExcess(
            f"btrfs has {fs['used']:,} allocated bytes. The maximum after allowing "
            f"for the encrypted data offset, alignment and 1 GiB reserve is {limit:,}. "
            f"Allocation exceeds this by {excess:,} {'byte' if excess == 1 else 'bytes'}. "
            "Free space reported by df does not measure allocated chunks.")
    return room


def btrfs_physical_used(text, allocated):
    """Estimate occupied bytes only for a matching, single-device allocation.

    filesystem df reports logical block groups. Account for DUP on disk and
    never add GlobalReserve a second time since it is part of Metadata.
    """
    seen = set()
    total = used = 0
    try:
        rows = json.loads(text)["filesystem-df"]
        if not isinstance(rows, list):
            return None
        for row in rows:
            kind, profile = row["bg-type"], row["bg-profile"]
            size, occupied = row["total"], row["used"]
            if (kind in seen or type(size) is not int or type(occupied) is not int
                    or not 0 <= occupied <= size):
                return None
            seen.add(kind)
            if kind == "GlobalReserve" and profile == "single":
                continue
            if kind not in ("Data", "Metadata", "System") or not size:
                return None
            copies = {"single": 1, "DUP": 2}[profile]
            total += copies * size
            used += copies * occupied
    except (KeyError, TypeError, ValueError, RecursionError):
        return None
    if not {"Data", "Metadata", "System"} <= seen or total != allocated or not used:
        return None
    return used


def allocation_diagnostics(root, fs, target):
    """Explain an existing refusal. These observations can never authorize a move."""
    used = None
    try:
        result = subprocess.run(["btrfs", "--format", "json", "filesystem", "df", "--raw", root],
                                stdin=subprocess.DEVNULL, capture_output=True, text=True,
                                env=dict(os.environ, LC_ALL="C"), timeout=15)
        if not result.returncode and not result.stderr.strip():
            used = btrfs_physical_used(result.stdout, fs["used"])
    except (OSError, subprocess.TimeoutExpired, UnicodeError):
        pass
    limit = target - MIN_CLAIM
    if used is None:
        note = "The occupied physical space could not be confirmed."
    elif used > limit:
        note = (f"Even packed tightly with the same copy counts, the {used:,} occupied bytes "
                f"exceed the allocation limit by {used - limit:,} bytes.")
    else:
        note = (f"Occupied blocks use {used:,} physical bytes. Unused space inside allocated "
                "chunks may be spread across the device.")
    if fs["size"] > target:
        try:
            minimum = check_btrfs_shrink(root, fs, target)
        except Refusal as error:
            note += f" The shrink check reported “{error}”."
        else:
            note += f" The estimated minimum device size is {minimum:,} bytes."
    return note + " These limits overlap. File deletion may leave whole chunks allocated."


def check_btrfs_shrink(root, fs, target):
    """A second, independent lower bound before recommending a shrink.

    Allocation alone does not describe where the chunks are. Never issue
    a trial resize to find out whether they can be relocated.
    """
    if fs["size"] <= target:
        return
    argv = ["btrfs", "inspect-internal", "min-dev-size", "--id", fs["devid"], root]
    try:
        result = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                                env=dict(os.environ, LC_ALL="C"), timeout=15)
    except (OSError, subprocess.TimeoutExpired, UnicodeError) as error:
        raise Refusal("couldn't query the minimum btrfs device size") from error
    size = re.fullmatch(r"([1-9][0-9]{0,19}) bytes \([^()\n]+\)", result.stdout.strip())
    if result.returncode or result.stderr.strip() or not size or int(size[1]) > fs["size"]:
        raise Refusal("couldn't verify the minimum btrfs device size")
    minimum = int(size[1])
    if minimum > target:
        raise Refusal(f"the btrfs minimum device size of {minimum:,} bytes exceeds "
                      f"the temporary shrink target of {target:,} bytes")
    return minimum


def check_removal_space(gpt, chosen, layout, root="/"):
    """Model the gap without writing a removal record or moving any data."""
    crypt = root_crypt(root)
    devs = root_devices(root, gpt["disk"], crypt)
    if not crypt:
        # An unencrypted Btrfs root also supports the second-device path.
        return
    if gpt["parts"][1]["uuid"] != layout["macos"]["uuid"]:
        raise Refusal("the macOS container is not directly after the iSC container")
    if stale_parts(gpt["disk"], gpt, {p["uuid"] for p in gpt["parts"]}):
        raise Refusal("the kernel partition geometry differs from the GPT")
    # Project just the reviewed macOS extent out of the table in memory.
    kept = dict(gpt, parts=gpt["parts"][:1] + gpt["parts"][2:])
    parts = v2_parts(kept, layout, chosen, devs)
    plan = initial_move_plan(parts, devs, *move_targets(parts))
    part = parts["roots"][0]
    hole = plan["newRoot"]["size"]
    print(f"Encrypted root copy space: {hole:,} bytes after partition alignment.")
    if initramfs_needs_userland_fallback("initial", plan):
        print(f"The {part['size']:,}-byte partition cannot be copied in full. "
              f"The copy is {part['size'] - hole:,} bytes too large. "
              "The encrypted userland move must fit.")
    print(f"Encrypted data offset: {crypt['offset']:,} bytes. "
          f"Aligned filesystem capacity: {crypt_fs_room(crypt, hole):,} bytes.")
    devices = btrfs_devs(root)
    try:
        room = crypt_copy_space(crypt, part, hole, devices)
    except AllocationExcess as error:
        note = allocation_diagnostics(root, devices[0], crypt_fs_room(crypt, hole))
        raise Refusal(f"{error} {note}") from error
    fs = devices[0]
    print(f"Btrfs has {fs['used']:,} allocated bytes. The limit with 1 GiB reserved "
          f"is {room - MIN_CLAIM:,} bytes.")
    if crypt_need(crypt, fs["size"], part["size"]) > hole:
        check_btrfs_shrink(root, fs, room)
        print(f"The userland move would need to shrink btrfs to {room:,} bytes temporarily. "
              "Space alone does not guarantee a successful resize.")


def crypt_problem(root, crypt, part, hole):
    """Why an encrypted root can't be moved into the gap, or None."""
    try:
        devices = btrfs_devs(root)
        room = crypt_copy_space(crypt, part, hole, devices)
        if crypt_need(crypt, devices[0]["size"], part["size"]) > hole:
            check_btrfs_shrink(root, devices[0], room)
    except Refusal as error:
        return str(error)
    try:
        with open("/proc/swaps") as f:
            swaps = f.read()
    except OSError:
        swaps = ""
    # Swap is written below the file system, so a freeze doesn't stop it.
    problem = swap_problem(swaps, file_device, {crypt["node"]})
    if problem:
        return problem
    return None


def root_has_async_discard(root):
    """True when the file system mounted at `root` has Btrfs discard=async enabled."""
    out = run(["findmnt", "-rn", "-o", "OPTIONS", "--mountpoint", root]).strip()
    if not out:
        raise Refusal(f"Couldn't read mount options for {root}; nothing was changed.")
    return "discard=async" in out.splitlines()[-1].split(",")


def _discard_marker(run_dir):
    return os.path.join(run_dir, RESTORE_DISCARD_ASYNC) if run_dir else None


def _write_discard_marker(run_dir):
    marker = _discard_marker(run_dir)
    if not marker:
        return
    os.makedirs(run_dir, mode=0o700, exist_ok=True)
    fd = os.open(marker, os.O_CREAT | os.O_WRONLY | os.O_TRUNC | os.O_NOFOLLOW | os.O_CLOEXEC,
                 0o600)
    os.close(fd)


def _clear_discard_marker(run_dir):
    marker = _discard_marker(run_dir)
    if marker:
        with contextlib.suppress(OSError):
            os.unlink(marker)


def _has_discard_marker(run_dir):
    marker = _discard_marker(run_dir)
    if not marker:
        return False
    try:
        return stat.S_ISREG(os.lstat(marker).st_mode)
    except OSError:
        return False


def _restore_async_discard(root, run_dir=None):
    try:
        run(["mount", "-o", "remount,discard=async", root])
    except (Refusal, OSError) as e:
        print(f"Couldn't restore discard=async on {root}: {e}", file=sys.stderr)
    else:
        _clear_discard_marker(run_dir)


@contextlib.contextmanager
def frozen(root, run_dir=None):
    """The file system at `root` frozen (FIFREEZE): all of it is on the disk
    and nothing more is written until it is thawed. Disables Btrfs async
    discard (discard=async) first, because btrfs_freeze() does not stop
    btrfs_discard_workfn() and queued discards can still mutate the block
    device beneath a frozen encrypted root. Thaws and restores discard=async
    on the way out unless the caller is about to write the GPT, after which
    even a failed write or readback may have switched the root and requires a
    restart."""
    fd = os.open(root, os.O_RDONLY | os.O_CLOEXEC)
    mask = None
    paused_discard = False
    is_frozen = False

    def stop(signum, frame):
        raise SystemExit(1)

    def switching():
        nonlocal mask
        mask = signal.pthread_sigmask(signal.SIG_BLOCK,
                                      (signal.SIGTERM, signal.SIGINT, signal.SIGHUP))

    before = signal.signal(signal.SIGTERM, stop)
    try:
        try:
            if root_has_async_discard(root):
                _write_discard_marker(run_dir)
                try:
                    run(["mount", "-o", "remount,nodiscard", root])
                except (Refusal, OSError) as e:
                    _clear_discard_marker(run_dir)
                    raise Refusal(f"Couldn't disable async discard on {root} before freezing "
                                  f"({e}); nothing was changed.") from e
                paused_discard = True
                if root_has_async_discard(root):
                    paused_discard = False
                    _clear_discard_marker(run_dir)
                    raise Refusal(f"Async discard is still active on {root} after remounting "
                                  "nodiscard; nothing was changed.")
            try:
                fcntl.ioctl(fd, FIFREEZE, 0)
                is_frozen = True
            except OSError as e:
                raise Refusal(f"Couldn't freeze the root file system ({e}); nothing was changed.")
            yield switching
        finally:
            if mask is not None:
                restart_now()
            else:
                can_remount = True
                if is_frozen:
                    can_remount = bool(thaw(fd))
                if paused_discard and can_remount:
                    _restore_async_discard(root, run_dir)
    finally:
        signal.signal(signal.SIGTERM, before)
        os.close(fd)
        if mask is not None:
            signal.pthread_sigmask(signal.SIG_SETMASK, mask)


def thaw(fd):
    """Thaws `fd`. Returns True if thawed, False if it wasn't frozen (EINVAL),
    or None if FITHAW failed with another error (the file system may still be
    frozen)."""
    try:
        fcntl.ioctl(fd, FITHAW, 0)
        return True
    except OSError as e:
        return False if e.errno == errno.EINVAL else None


def restart_now():
    """Restarts the machine at once, with no sync and no shutdown: the root
    is frozen with all of it on the disk, and whatever would be written to
    it now would go to the place the partition table no longer names. Never
    returns, so the root is never thawed there; if the restart doesn't come,
    the start stops here and a power cycle starts from the new place."""
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    with contextlib.suppress(OSError):
        sys.stdout.flush()
    while True:
        with contextlib.suppress(OSError):
            run(["systemctl", "reboot", "--force", "--force"], check=False)
        time.sleep(30)
        try:
            with open("/proc/sysrq-trigger", "w") as f:
                f.write("b")
        except OSError:
            pass
        time.sleep(30)
        print("The restart didn't happen; turn the Mac off and on with the power button.",
              flush=True)


def crypt_move(a, disk, gpt, plan, crypt, note):
    """Moves an encrypted root to the start of the space macOS had, as it is
    on the disk: the root is frozen, the part of its partition that holds
    the LUKS header and the encrypted file system is copied and both copies
    are checked, then one table write points the partition's entry at the
    copy and lets it end where it ended before. No key is needed and none
    is touched. Until that write the old place is the live one. The kernel
    can't follow while the volume is open, so the machine restarts at once;
    the volume then opens over the whole partition and `claim` grows the
    file system. Raises TooBig when the file system doesn't fit yet."""
    old, new = plan["root"], plan["newRoot"]
    part = next((p for p in gpt["parts"] if p["uuid"] == old["uuid"]), None)
    if part is None or part["start"] != old["start"] \
            or part["start"] + part["size"] != old["end"]:
        raise Refusal("The root partition isn't where the plan has it; nothing was changed.")
    require_geometry(disk, part)
    problem = crypt_problem(a.root, crypt, part, new["size"])
    if problem:
        raise Refusal(f"The encrypted root can't be moved: {problem}. The space macOS had "
                      "stays free.")
    testing = bool(os.environ.get(TEST_NO_RESTART))
    if not a.reboot_on_stale and not testing:
        raise Refusal("An encrypted root is moved only at start "
                      "(aurora-whole-disk-move.service), because the Mac has to restart right "
                      "after; restart.")
    note("moving-root")
    PROGRESS.say(a.progress_from, f"Moving {PRODUCT} into the space macOS had. {KEEP_ON}.")
    with frozen(a.root, getattr(a, "run_dir", None)) as switching:
        devices = btrfs_devs(a.root)
        crypt_copy_space(crypt, part, new["size"], devices)
        need = crypt_need(crypt, devices[0]["size"], part["size"])
        if need > new["size"]:
            raise TooBig(f"The encrypted root ({gb(need)}) is bigger than the space macOS had "
                         f"({gb(new['size'])}).")
        print(f"Copying the encrypted root ({gb(need)}) to byte {new['start']}; the root file "
              "system is frozen meanwhile.", flush=True)
        with disk_locked(disk):
            dev = Direct(disk, write=True)
            # One copy and two reads to compare them: three passes over `need`.
            PROGRESS.measure(3 * need, f"Moving {PRODUCT} into the space macOS had. {KEEP_ON}",
                             lo=a.progress_from)
            try:
                src_sum = dev.copy(part["start"], new["start"], need, progress=True)
                test_stop("copied-root")
                dst_sum = dev.sha256(new["start"], need)
                again = dev.sha256(part["start"], need)
            finally:
                PROGRESS.done()
                dev.close()
            if not src_sum == dst_sum == again:
                raise Refusal(f"The copy of the encrypted root doesn't match it (sha256 {src_sum} "
                              f"/ {dst_sum} / {again}); nothing was switched.")
            after = gpt_edit(disk, gpt, [("move", old["uuid"], new["start"]),
                                         ("extend", old["uuid"], old["end"])],
                             before_store=None if testing else switching)
        test_stop("table-root")
        moved = next(p for p in after["parts"] if p["uuid"] == old["uuid"])
        if (moved["start"], moved["start"] + moved["size"]) != (new["start"], old["end"]):
            raise Refusal("The partition table didn't come out as planned; stop and check "
                          f"`sfdisk -l {disk}`.")
        try:
            note("moved-root", rootSha256=dst_sum, rootCopied=need)
        except (Refusal, OSError) as e:
            print(f"Couldn't record the root move: {e}", file=sys.stderr)
        print(f"Moved the encrypted root to byte {new['start']} (sha256 {dst_sum}). Restarting "
              "so it is opened from there; the file system grows after that.", flush=True)
        PROGRESS.say(100, "Restarting to finish.", hold=3)
    return 3


def crypt_prepare(a, st, crypt, note):
    """The claim service's part for an encrypted root that wasn't moved at
    start: makes the file system small enough for the move when it isn't."""
    part, hole = st["old"], st["size"]
    problem = crypt_problem(a.root, crypt, part, hole)
    if problem:
        raise Refusal(f"The encrypted root can't be moved: {problem}. The space macOS had "
                      "stays free.")
    devices = btrfs_devs(a.root)
    target = crypt_copy_space(crypt, part, hole, devices)
    fs = devices[0]
    if crypt_need(crypt, fs["size"], part["size"]) > hole:
        # Bind the shrink estimate to the fresh device ID used by resize.
        check_btrfs_shrink(a.root, fs, target)
        print(f"Makes the root file system smaller for now ({gb(fs['size'])} -> {gb(target)}) so "
              "its encrypted partition fits into the space macOS had; this can take a while.",
              flush=True)
        note("root-shrinking", shrinkTo=target)
        PROGRESS.say(None, f"Making room to move {PRODUCT}. {KEEP_ON}.")
        run(["btrfs", "filesystem", "resize", f"{fs['devid']}:{target}", a.root])
        resized = btrfs_devs(a.root)
        crypt_copy_space(crypt, part, hole, resized)
        got = resized[0]["size"]
        if resized[0]["devid"] != fs["devid"] or got > target:
            raise Refusal("the btrfs device or size changed unexpectedly after the resize")
        note("root-shrunk")
    print("Restart: the encrypted root moves into the space macOS had at the next start "
          "(aurora-whole-disk-move.service) and grows to the whole of it after that.")
    return 0


def plan_lines(plan, crypt=None):
    out = []
    for k in MOVED:
        m = plan["moves"][k]
        out.append(f"  {MOVE_NAMES[k]} {m['uuid']} ({gb(m['size'])}): byte {m['from']} -> "
                   f"{m['to']}")
    r, n = plan["root"], plan["newRoot"]
    if crypt:
        out.append(f"  root: the encrypted partition {r['uuid']} is copied as it is to byte "
                   f"{n['start']} and then reaches from there to byte {r['end']} (same GPT "
                   "UUID, no key needed)")
        return out
    out.append(f"  root: btrfs moves to a new partition at byte {n['start']}, which then takes "
               f"the old root's place up to byte {r['end']} and its GPT UUID {r['uuid']}")
    return out


def move_one(disk, gpt, part, dst, key):
    """Copies `part` to `dst`, checks both copies, then points its GPT entry
    there in one table write. Until that write the old place is the live
    one, so a stop anywhere leaves a valid partition."""
    with disk_locked(disk):
        return _move_one(disk, gpt, part, dst, key)


def _move_one(disk, gpt, part, dst, key, end=None, progress=False, before_switch=None):
    what = MOVE_NAMES.get(key, "root partition")
    copy_end = dst + part["size"]
    final_end = copy_end if end is None else end
    if (dst < gpt["first"] or not copy_end <= final_end <= gpt["last"]
            or any(dst < p["start"] + p["size"]
                   and p["start"] < (copy_end if p["uuid"] == part["uuid"] else final_end)
                   for p in gpt["parts"])):
        raise Refusal(f"The destination of the {what} isn't clear; nothing was copied.")
    with exclusive(part["node"], what):
        dev = Direct(disk, write=True)
        try:
            src_sum = dev.copy(part["start"], dst, part["size"], progress=progress)
            test_stop(f"copied-{key}")
            dst_sum = dev.sha256(dst, part["size"])
            again = dev.sha256(part["start"], part["size"])
        finally:
            dev.close()
    if not src_sum == dst_sum == again:
        raise Refusal(f"The copy of the {what} doesn't match it (sha256 {src_sum} / {dst_sum} / "
                      f"{again}); nothing was switched.")
    if before_switch is not None:
        before_switch(dst_sum)
    ops = [("move", part["uuid"], dst)]
    if end is not None:
        ops.append(("extend", part["uuid"], end))
    table_write_started = []

    def mark_table_write():
        table_write_started.append(True)

    try:
        after = gpt_edit(disk, gpt, ops, before_store=mark_table_write)
    except (Refusal, OSError) as e:
        if table_write_started:
            raise PostSwitchMismatch(
                f"The partition table write for the moved {what} couldn't be verified ({e}); "
                "stop and check.", key=key) from e
        raise
    try:
        test_stop(f"table-{key}")
        if os.environ.get(TEST_STOP) != f"fail-sync-{key}":
            kernel_sync(disk, after, locked=True)
        moved = next(p for p in after["parts"] if p["uuid"] == part["uuid"])
        require_geometry(disk, moved)
    except (Refusal, OSError) as e:
        raise PostSwitchMismatch(
            f"The moved {what} ({part['node']}) couldn't be verified after the switch ({e}); "
            "stop and check.", key=key, record=False) from e
    try:
        with exclusive(moved["node"], what):
            dev = Direct(moved["node"])
            try:
                node_sum = dev.sha256(0, part["size"])
            finally:
                dev.close()
    except (Refusal, OSError) as e:
        raise PostSwitchMismatch(
            f"The moved {what} ({part['node']}) couldn't be read back after the switch ({e}); "
            "stop and check.", key=key, record=False) from e
    if node_sum != dst_sum:
        raise PostSwitchMismatch(
            f"{moved['node']} doesn't read as the copy after the switch; stop and check.",
            key=key)
    print(f"Moved the {what} to byte {dst} (sha256 {dst_sum}).", flush=True)
    return after, dst_sum


def stale_parts(disk, gpt, uuids):
    """Those of `uuids` the kernel has somewhere else than the GPT."""
    have = kernel_parts(disk)
    return [p["node"] for p in gpt["parts"] if p["uuid"] in uuids
            and have.get(partnum(p["node"])) != (p["start"], p["size"])]


def move_gate(gpt, chosen):
    """True when a free extent of at least 1 GiB ends at a partition up to
    the second after the ESP (the root, once /boot is moved: an encrypted
    root moves here too): only then can a move be due, and only then is the
    ESP mounted to look for Recovery's record."""
    parts = gpt["parts"]
    i = next((i for i, p in enumerate(parts) if p["uuid"] == chosen["esp"]), None)
    if i is None:
        return False
    ends = {p["start"] for p in parts[:i + 3]}
    return any(s + n in ends and n >= MIN_CLAIM for s, n in free_extents(gpt))


def initramfs_requested(record):
    return (isinstance(record, dict) and record.get("boot_mode") == "single_boot"
            and record.get("one_shot_initramfs") is True)


def initramfs_fault(done):
    if isinstance(done, dict) and done.get("fault") == "post-switch-mismatch":
        return done.get("faultMessage") or "A moved partition failed post-switch verification."
    return None


def single_boot_userland(record, done, path, run_dir, dry_run):
    if not initramfs_requested(record):
        return True
    if isinstance(done, dict) and done.get("layout") == "initramfs":
        return False
    if record.get("migrationBackend") == "userland":
        return True
    if dry_run or os.path.exists(os.path.join(run_dir, INITRAMFS_ATTEMPTED)):
        return False
    with open("/proc/sys/kernel/random/boot_id") as f:
        boot = f.read().strip()
    boots = record.get("missedInitramfsBoots", 0)
    if type(boots) is not int or not 0 <= boots < FALLBACK_BOOTS:
        raise Refusal("Invalid Single Boot fallback count.")
    if record.get("lastMissedInitramfsBoot") != boot:
        updated = dict(record, lastMissedInitramfsBoot=boot, missedInitramfsBoots=boots + 1)
        if boots + 1 == FALLBACK_BOOTS:
            updated["migrationBackend"] = "userland"
        write_atomic(path, updated)
        record.update(updated)
    return record.get("migrationBackend") == "userland"


def initramfs_esp(uuid):
    link = f"/dev/disk/by-partuuid/{uuid.lower()}"
    if os.path.exists(link):
        return os.path.realpath(link)
    # The pre-udev hook runs before udev creates by-partuuid links. Apple NVMe
    # probing is asynchronous, so poll the kernel's block devices briefly here;
    # waiting for pre-mount is too late once coldplug has opened a LUKS root.
    deadline = time.monotonic() + ESP_PROBE_SECONDS
    list_error = None
    while True:
        try:
            names = os.listdir("/sys/class/block")
            list_error = None
        except OSError as e:
            names = []
            list_error = e
        for name in sorted(names):
            if not os.path.exists(f"/sys/class/block/{name}/partition"):
                continue
            node = f"/dev/{name}"
            if not os.path.exists(node):
                continue
            uid = run(["blkid", "-p", "-s", "PART_ENTRY_UUID", "-o", "value", node],
                      check=False).strip()
            if uid.upper() == uuid.upper():
                return node
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            detail = f" ({list_error})" if list_error else ""
            raise NotReady(f"The EFI partition isn't visible yet{detail}; retrying before mount.")
        time.sleep(min(ESP_PROBE_INTERVAL, remaining))


def initramfs_filesystem(node):
    kind = run(["blkid", "-p", "-s", "TYPE", "-o", "value", node]).strip()
    if kind not in ("btrfs", "ext4", "crypto_LUKS"):
        raise RootUnsupported(
            f"Unsupported root format {kind!r} on {node}; nothing more was changed.")
    if kind == "btrfs":
        sb = run(["btrfs", "inspect-internal", "dump-super", node])
        if not re.search(r"^num_devices\s+1\s*$", sb, re.MULTILINE):
            raise RootUnsupported("Single Boot requires a single-device btrfs root.")
    return kind


def initramfs_grow(node, kind, run_dir):
    if kind == "crypto_LUKS":
        print("The encrypted partition is extended; growing its inner file system is deferred.")
        return
    if kind == "ext4":
        argv = ["e2fsck", "-fy", node]
        result = subprocess.run(argv, capture_output=True, text=True)
        if result.returncode not in (0, 1):
            raise Refusal(f"{' '.join(argv)} failed: {(result.stderr or result.stdout).strip()[-300:]}")
        run(["resize2fs", node])
        return
    where = os.path.join(run_dir, "root")
    os.makedirs(where, mode=0o700, exist_ok=True)
    if os.path.ismount(where):
        raise Refusal(f"{where} is already mounted.")
    run(["mount", "-t", "btrfs", "-o", "subvolid=5,nodev,nosuid,noexec", node, where])
    try:
        run(["btrfs", "filesystem", "resize", "max", where])
    finally:
        run(["umount", where])


def initramfs_plan(gpt, chosen, record, done, root_node):
    st = v2_stage(gpt, chosen, record, done, [root_node])
    plan = st["plan"]
    lo = int(record["freeOffset"])
    hi = lo + int(record["freeSize"])
    if any(not lo <= m["to"] < m["to"] + m["size"] <= hi for m in plan["moves"].values()):
        raise Refusal("The startup container, EFI partition and /boot don't fit in the recorded "
                      "free extent.")
    return st["stage"], plan


def initramfs_needs_userland_fallback(stage, plan):
    root = plan["root"]
    return (stage != "root-resize"
            and root["end"] - root["start"] > plan["newRoot"]["size"])


def initramfs_pending_esp(done, disk, gpt, esp, esp_node):
    """Check a moved ESP whose pre-copy marker survived a reset against both
    the untouched old bytes on disk and the moved kernel device. Read-only."""
    pending = done.get("pendingESP") if isinstance(done, dict) else None
    if pending is None:
        return done
    if (not isinstance(pending, dict)
            or pending.get("uuid") != esp["uuid"]
            or type(pending.get("from")) is not int
            or type(pending.get("to")) is not int
            or type(pending.get("size")) is not int
            or pending["from"] < 0 or pending["to"] < 0
            or pending["size"] != esp["size"]):
        raise Refusal("claimed.json has an invalid pending EFI partition switch; nothing changed.")
    if esp["start"] == pending["from"]:
        return done  # queued on the old ESP; the next copy will carry the marker forward
    if esp["start"] != pending["to"]:
        raise Refusal("The EFI partition isn't where the pending switch says; nothing was changed.")
    if (pending["from"] + pending["size"] > gpt["last"]
            or pending["to"] + pending["size"] > gpt["last"]):
        raise Refusal("The pending EFI partition switch is outside the disk; nothing was changed.")
    try:
        dev = Direct(disk)
        try:
            old_sum = dev.sha256(pending["from"], pending["size"])
            new_sum = dev.sha256(pending["to"], pending["size"])
        finally:
            dev.close()
        with exclusive(esp_node, "EFI partition"):
            dev = Direct(esp_node)
            try:
                node_sum = dev.sha256(0, pending["size"])
            finally:
                dev.close()
    except (Refusal, OSError) as e:
        raise PostSwitchMismatch(
            f"The moved EFI partition ({esp_node}) couldn't be read back after the switch ({e}); "
            "stop and check.", key="esp", record=False) from e
    if not old_sum == new_sum == node_sum:
        raise PostSwitchMismatch(
            f"{esp['node']} doesn't read as the copy after the switch; stop and check.", key="esp")
    return done


def initramfs_pending_verify(done, parts):
    """Re-check a partition whose post-switch readback was interrupted. This
    only validates claimed.json and the moved node; it never writes."""
    pending = done.get("pendingVerify") if isinstance(done, dict) else None
    if pending is None:
        return
    if done.get("pendingESP") is not None:
        raise Refusal("claimed.json has conflicting pending checks; nothing was changed.")
    if (not isinstance(pending, dict)
            or pending.get("key") not in ("stub", "boot", "root")
            or not isinstance(pending.get("uuid"), str)
            or not isinstance(pending.get("sha256"), str)
            or not pending["sha256"]
            or type(pending.get("from")) is not int
            or type(pending.get("to")) is not int
            or type(pending.get("size")) is not int
            or pending["from"] < 0 or pending["to"] < 0 or pending["size"] <= 0):
        raise Refusal("claimed.json has an invalid pending partition verification; "
                      "nothing was changed.")
    part = next((p for p in parts if p["uuid"] == pending["uuid"]), None)
    if part is None or part["size"] < pending["size"]:
        raise Refusal("The pending partition verification doesn't match this disk; "
                      "nothing was changed.")
    if part["start"] == pending["from"]:
        return  # the table switch never committed; the next move re-copies and verifies
    if part["start"] != pending["to"]:
        raise Refusal("The pending partition isn't where its verification says; "
                      "nothing was changed.")
    what = MOVE_NAMES.get(pending["key"], "root partition")
    try:
        with exclusive(part["node"], what):
            dev = Direct(part["node"])
            try:
                node_sum = dev.sha256(0, pending["size"])
            finally:
                dev.close()
    except (Refusal, OSError) as e:
        raise PostSwitchMismatch(
            f"The moved {what} ({part['node']}) couldn't be read back after the switch ({e}); "
            "stop and check.", key=pending["key"], record=False)
    if node_sum != pending["sha256"]:
        raise PostSwitchMismatch(
            f"{part['node']} doesn't read as the copy after the switch; stop and check.",
            key=pending["key"])


def initramfs_pending_at_target(done, parts):
    """The pending move whose partition is already at its post-switch offset."""
    if not isinstance(done, dict):
        return None
    for marker, fallback in (("pendingESP", "esp"), ("pendingVerify", "root")):
        pending = done.get(marker)
        if not isinstance(pending, dict):
            continue
        part = next((p for p in parts if p["uuid"] == pending.get("uuid")), None)
        if part is not None and part["start"] == pending.get("to"):
            key = "esp" if marker == "pendingESP" else pending.get("key", fallback)
            if not isinstance(key, str):
                key = fallback
            return key, part["node"]
    return None


def initramfs_pending_matches_plan(done, plan):
    if not isinstance(done, dict):
        return
    pending_esp = done.get("pendingESP")
    pending_verify = done.get("pendingVerify")
    if pending_esp is not None and pending_verify is not None:
        raise Refusal("claimed.json has conflicting pending checks; nothing was changed.")
    if pending_esp is not None:
        move = plan["moves"]["esp"]
        if (not isinstance(pending_esp, dict)
                or (pending_esp.get("from"), pending_esp.get("to"), pending_esp.get("size"))
                != (move["from"], move["to"], move["size"])):
            raise Refusal(
                "claimed.json's pending EFI partition switch doesn't match this plan; "
                "nothing was changed.")
    if pending_verify is not None:
        if not isinstance(pending_verify, dict):
            raise Refusal("claimed.json has invalid pending verification; nothing was changed.")
        key = pending_verify.get("key")
        if key == "root":
            expected = {
                "uuid": plan["root"]["uuid"], "from": plan["root"]["start"],
                "to": plan["newRoot"]["start"],
                "size": plan["root"]["end"] - plan["root"]["start"],
            }
        elif key in ("stub", "boot"):
            expected = dict(plan["moves"][key])
            expected = {k: expected[k] for k in ("uuid", "from", "to", "size")}
        else:
            raise Refusal("claimed.json has invalid pending verification; nothing was changed.")
        if any(pending_verify.get(k) != v for k, v in expected.items()):
            raise Refusal(
                "claimed.json's pending partition verification doesn't match this plan; "
                "nothing was changed.")


def cmd_initramfs(a):
    if not a.esp_part and a.chosen == "/proc/device-tree/chosen" and not any(
            os.path.exists(os.path.join(a.chosen, name))
            for name in ("aurora,efi-system-partition", "asahi,efi-system-partition")):
        print("No Aurora EFI partition named by the firmware; skipping Single Boot migration.")
        return 0
    chosen = read_chosen(a.chosen)
    esp_node = os.path.realpath(a.esp_part) if a.esp_part else initramfs_esp(chosen["esp"])
    parents = [] if a.disk else run(["lsblk", "-no", "PKNAME", esp_node]).split()
    if not a.disk and not parents:
        raise NotReady("Couldn't find the disk of this installation's EFI partition yet.")
    if not a.disk and len(parents) != 1:
        raise Refusal("Couldn't find the disk of this installation's EFI partition.")
    disk = os.path.realpath(a.disk) if a.disk else "/dev/" + parents[0]
    gpt = read_gpt(disk)
    parts = gpt["parts"]
    esp = next((p for p in parts if p["uuid"] == chosen["esp"] and p["type"] == EFI), None)
    if not esp or os.path.realpath(esp["node"]) != esp_node:
        raise Refusal("The EFI partition does not match the one named by the firmware.")
    with esp_mounted(esp_node, a.run_dir) as where:
        path = os.path.join(where, RECORD)
        if not os.path.exists(path):
            print("No removal record; skipping Single Boot migration.")
            return 0
        record = read_record(path)
        if not initramfs_requested(record):
            print("No Single Boot migration requested; skipping.")
            return 0
        if record.get("migrationBackend") == "userland":
            print("Single Boot migration handed off to userland; skipping.")
            return 0
        done_path = os.path.join(where, DONE)
        done = read_record(done_path) if os.path.exists(done_path) else None
    if done is not None and (not isinstance(done, dict) or done.get("layout") != "initramfs"
                             or not initramfs_requested(done)
                             or done.get("removedPartitionUUID") != record.get("removedPartitionUUID")
                             or done.get("phase") not in ("moving", "claimed")):
        raise Refusal("claimed.json belongs to a different migration; nothing was changed.")
    fault = initramfs_fault(done)
    if fault:
        raise PostSwitchMismatch(fault)
    if done is None:
        # Validate Recovery's record before treating any later refusal as a
        # layout that should fall back. A corrupt record must keep halting.
        check_record(gpt, chosen, record)
    root = stage = plan = None
    layout_error = None
    if len(parts) != 6:
        layout_error = "Single Boot requires exactly one startup container, ESP, /boot and root."
        if done is not None:
            raise Refusal(layout_error)
    else:
        root = parts[-2]
        if a.root_part and os.path.realpath(a.root_part) != os.path.realpath(root["node"]):
            raise Refusal("The requested root is not the partition after /boot.")
        for part in parts:
            require_geometry(disk, part)
        if done is not None:
            initramfs_pending_esp(done, disk, gpt, esp, esp_node)
            initramfs_pending_verify(done, parts)
        if done is None:
            try:
                stage, plan = initramfs_plan(gpt, chosen, record, done, root["node"])
            except Refusal as e:
                layout_error = str(e)
        else:
            stage, plan = initramfs_plan(gpt, chosen, record, done, root["node"])
            initramfs_pending_matches_plan(done, plan)
    fallback_reason = None
    if layout_error is not None:
        fallback_reason = "layout-not-supported"
        print(f"{layout_error} Single Boot falls back to the userland move and claim.",
              flush=True)
    else:
        finished = done is not None and done["phase"] == "claimed"
        if finished and (stage != "root-resize" or done.get("claimedPartitionUUID") != root["uuid"]):
            raise Refusal("The completed migration record does not match the root partition.")
        if done is None and initramfs_needs_userland_fallback(stage, plan):
            fallback_reason = "root-too-large"
            print("The root partition is larger than the space before its old start; Single Boot "
                  "falls back to the userland move and claim.", flush=True)
        else:
            print(f"Single Boot root: {root['node']} -> byte {plan['newRoot']['start']}, "
                  f"ending at byte {plan['root']['end']}.", flush=True)
    if a.dry_run:
        print("Dry run: nothing was changed.")
        return 0
    if not a.yes and input("Type 'move' to continue: ").strip() != "move":
        print("Nothing was changed.")
        return 1

    with disk_locked(disk):
        if read_gpt(disk) != gpt:
            raise Refusal("The partition table changed during review; nothing was changed.")
        with esp_mounted(esp_node, a.run_dir) as where:
            current_path = os.path.join(where, RECORD)
            if not os.path.exists(current_path):
                print("No removal record; skipping Single Boot migration.")
                return 0
            done_path = os.path.join(where, DONE)
            current_done = read_record(done_path) if os.path.exists(done_path) else None
            if read_record(current_path) != record or current_done != done:
                raise Refusal("The migration record changed during review; nothing was changed.")
        if fallback_reason:
            with esp_mounted(esp_node, a.run_dir, write=True) as where:
                write_atomic(os.path.join(where, RECORD), dict(
                    record, one_shot_initramfs=False, initramfsFallback=fallback_reason))
            print("The removal record now uses the userland move and claim; continuing boot.",
                  flush=True)
            return 0
        pending = done.get("pendingESP") if isinstance(done, dict) else None
        if isinstance(pending, dict) and esp["start"] == pending.get("to"):
            try:
                initramfs_pending_esp(done, disk, gpt, esp, esp_node)
                with esp_mounted(esp_node, a.run_dir, write=True) as where:
                    updated = {k: v for k, v in done.items() if k != "pendingESP"}
                    write_atomic(os.path.join(where, DONE), updated)
                    done = updated
            except PostSwitchMismatch:
                raise
            except (Refusal, OSError) as e:
                raise PostSwitchMismatch(
                    f"The moved EFI partition ({esp_node}) couldn't be marked verified after the "
                    f"switch ({e}); stop and check.", key="esp", record=False) from e
        pending = done.get("pendingVerify") if isinstance(done, dict) else None
        if isinstance(pending, dict):
            checked = next((p for p in parts if p["uuid"] == pending.get("uuid")), None)
            if checked is not None and checked["start"] == pending.get("to"):
                key = pending.get("key", "root")
                what = MOVE_NAMES.get(key, "root partition")
                try:
                    initramfs_pending_verify(done, parts)
                    with esp_mounted(esp_node, a.run_dir, write=True) as where:
                        updated = {k: v for k, v in done.items() if k != "pendingVerify"}
                        write_atomic(os.path.join(where, DONE), updated)
                        done = updated
                except PostSwitchMismatch:
                    raise
                except (Refusal, OSError) as e:
                    raise PostSwitchMismatch(
                        f"The moved {what} ({checked['node']}) couldn't be marked verified after "
                        f"the switch ({e}); stop and check.", key=key, record=False) from e
        if not finished:
            try:
                kind = initramfs_filesystem(root["node"])
            except RootUnsupported as e:
                if done is not None:
                    raise
                with esp_mounted(esp_node, a.run_dir, write=True) as where:
                    write_atomic(os.path.join(where, RECORD), dict(
                        record, one_shot_initramfs=False, initramfsFallback="root-unsupported"))
                print(f"{e} Single Boot falls back to the userland move and claim.", flush=True)
                return 0
            for part in parts[1:-1]:
                with exclusive(part["node"], part["name"] or "partition"):
                    pass
            state = dict(record, layout="initramfs", phase="moving", v2=plan, rootFormat=kind)
            if done is None:
                with esp_mounted(esp_node, a.run_dir, write=True) as where:
                    write_atomic(os.path.join(where, DONE), state)
                done = state
                test_stop("initramfs-plan")
            elif done.get("rootFormat") != kind:
                raise Refusal("The root format changed during migration; nothing more was changed.")
            by_uuid = {p["uuid"]: p for p in parts}
            try:
                for key in MOVED:
                    move = plan["moves"][key]
                    part = by_uuid[move["uuid"]]
                    if part["start"] != move["to"]:
                        before_switch = None
                        if key == "esp":
                            if not isinstance(done.get("pendingESP"), dict):
                                with esp_mounted(esp_node, a.run_dir, write=True) as where:
                                    updated = dict(done, pendingESP={
                                        "uuid": part["uuid"], "from": part["start"],
                                        "to": move["to"], "size": part["size"]})
                                    write_atomic(os.path.join(where, DONE), updated)
                                    done = updated
                        else:
                            def before_switch(digest, key=key, part=part, move=move):
                                nonlocal done
                                updated = dict(done, pendingVerify={
                                    "key": key, "uuid": part["uuid"], "from": part["start"],
                                    "to": move["to"], "size": part["size"], "sha256": digest})
                                with esp_mounted(esp_node, a.run_dir, write=True) as where:
                                    write_atomic(os.path.join(where, DONE), updated)
                                    done = updated
                        print(f"Copying the {MOVE_NAMES[key]} ({gb(part['size'])})...", flush=True)
                        gpt, _ = _move_one(
                            disk, gpt, part, move["to"], key, progress=True,
                            before_switch=before_switch)
                        clear = "pendingESP" if key == "esp" else "pendingVerify"
                        try:
                            with esp_mounted(esp_node, a.run_dir, write=True) as where:
                                updated = {k: v for k, v in done.items() if k != clear}
                                write_atomic(os.path.join(where, DONE), updated)
                                done = updated
                        except (Refusal, OSError) as e:
                            raise PostSwitchMismatch(
                                f"The moved {MOVE_NAMES[key]} ({part['node']}) couldn't be marked "
                                f"verified after the switch ({e}); stop and check.", key=key,
                                record=False) from e
                if stage != "root-resize":
                    print(f"Copying the root partition ({gb(root['size'])})...", flush=True)

                    def before_root_switch(digest):
                        nonlocal done
                        updated = dict(done, pendingVerify={
                            "key": "root", "uuid": root["uuid"], "from": root["start"],
                            "to": plan["newRoot"]["start"], "size": root["size"],
                            "sha256": digest})
                        with esp_mounted(esp_node, a.run_dir, write=True) as where:
                            write_atomic(os.path.join(where, DONE), updated)
                            done = updated

                    gpt, _ = _move_one(
                        disk, gpt, root, plan["newRoot"]["start"], "root", plan["root"]["end"],
                        progress=True, before_switch=before_root_switch)
                    try:
                        with esp_mounted(esp_node, a.run_dir, write=True) as where:
                            updated = {k: v for k, v in done.items() if k != "pendingVerify"}
                            write_atomic(os.path.join(where, DONE), updated)
                            done = updated
                    except (Refusal, OSError) as e:
                        raise PostSwitchMismatch(
                            f"The moved root partition ({root['node']}) couldn't be marked "
                            f"verified after the switch ({e}); stop and check.", key="root",
                            record=False) from e
            except PostSwitchMismatch as e:
                if e.key != "esp" and e.record:
                    try:
                        with esp_mounted(esp_node, a.run_dir, write=True) as where:
                            write_atomic(os.path.join(where, DONE), dict(
                                state, fault="post-switch-mismatch", faultMessage=str(e)))
                    except (Refusal, OSError) as fault_error:
                        print(f"aurora-whole-disk: couldn't record the verification fault "
                              f"({fault_error})", file=sys.stderr)
                raise
            except (Refusal, OSError) as e:
                current_parts = read_gpt(disk)["parts"]
                switched = initramfs_pending_at_target(done, current_parts)
                if switched is not None:
                    key, node = switched
                    what = MOVE_NAMES.get(key, "root partition")
                    raise PostSwitchMismatch(
                        f"The moved {what} ({node}) couldn't be verified after the switch ({e}); "
                        "stop and check.", key=key, record=False) from e
                for part in current_parts:
                    require_geometry(disk, part)
                raise
            root = next(p for p in gpt["parts"] if p["uuid"] == root["uuid"])
            initramfs_grow(root["node"], kind, a.run_dir)
            test_stop("initramfs-grown")
            with esp_mounted(esp_node, a.run_dir, write=True) as where:
                updated = dict(
                    state, phase="claimed", claimedPartitionUUID=root["uuid"],
                    claimedNode=root["node"], claimedSize=root["size"])
                write_atomic(os.path.join(where, DONE), updated)
                done = updated
            test_stop("initramfs-claimed")
        with esp_mounted(esp_node, a.run_dir, write=True) as where:
            if done.get("rootFormat") == "crypto_LUKS":
                write_atomic(os.path.join(where, LUKS_GROW), {"rootUUID": root["uuid"]})
            path = os.path.join(where, RECORD)
            os.unlink(path)
            fd = os.open(os.path.dirname(path), os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
    print("Single Boot root migration complete; removal marker cleared.")
    return 0


def cmd_move(a):
    a.progress_from = 0
    chosen = read_chosen(a.chosen)
    run(["udevadm", "settle", "--timeout=30"], check=False)
    disk = a.disk or disk_of(chosen["esp"])
    gpt = read_gpt(disk)
    # A move that stopped between its table write and partx leaves the
    # kernel's view behind the GPT until it is synced (a restart does it too).
    kernel_sync(disk, gpt)
    if not move_gate(gpt, chosen):
        print("Nothing to move.")
        return 0
    stale = stale_parts(disk, gpt, {p["uuid"] for p in gpt["parts"]
                                    if p["type"] in (APFS, EFI) or p["type"] in BOOT_TYPES})
    if stale:
        raise Refusal(f"The kernel has {', '.join(stale)} elsewhere than the partition table; "
                      "nothing was changed.")
    esp_node = next(p["node"] for p in gpt["parts"] if p["uuid"] == chosen["esp"])
    try:
        with exclusive(esp_node, "EFI partition"):
            pass
    except Refusal as e:
        print(f"The partitions stay where they are: {e}")
        return 0
    with esp_mounted(esp_node, a.run_dir) as esp:
        record = read_record(os.path.join(esp, RECORD)) \
            if os.path.exists(os.path.join(esp, RECORD)) else None
        done = read_record(os.path.join(esp, DONE)) \
            if os.path.exists(os.path.join(esp, DONE)) else None
    if record is None:
        print("macOS hasn't been removed by Recovery; nothing to move.")
        return 0
    if initramfs_requested(record):
        with disk_locked(disk):
            with esp_mounted(esp_node, a.run_dir, write=not a.dry_run) as esp:
                path = os.path.join(esp, RECORD)
                if not os.path.exists(path) or read_record(path) != record:
                    raise Refusal("The removal record changed during review.")
                done_path = os.path.join(esp, DONE)
                done = read_record(done_path) if os.path.exists(done_path) else None
                if not single_boot_userland(record, done, path, a.run_dir, a.dry_run):
                    print("Single Boot migration is reserved for initramfs; nothing moved.")
                    return 0
    v2 = done if isinstance(done, dict) and isinstance(done.get("v2"), dict) \
        and done.get("removedPartitionUUID") == record.get("removedPartitionUUID") else None
    if v2 is not None and v2.get("phase") == "claimed":
        print("The space macOS had was already added.")
        return 0
    started = False
    crypt = None
    otherwise = "aurora-whole-disk-claim.service adds the space macOS had as a second device " \
        "of the root instead."
    rec = dict(record)
    rec.update(v2 or {})

    def note(phase, **kw):
        # The record lives on the ESP; it is written only while the ESP isn't
        # being copied, and the GPT, not the record, says which copy is live.
        rec.update(kw, phase=phase)
        node = next(p["node"] for p in gpt["parts"] if p["uuid"] == chosen["esp"])
        with esp_mounted(node, a.run_dir, write=True) as esp:
            write_atomic(os.path.join(esp, DONE), rec)

    def move_root():
        try:
            return crypt_move(a, disk, gpt, rec["v2"], crypt, note)
        except TooBig as e:
            print(f"{e} aurora-whole-disk-claim.service makes the file system smaller first; "
                  "the root moves at the start after that.")
            return 0

    try:
        crypt = root_crypt(a.root)
        if crypt:
            # Never a second, unencrypted device beside an encrypted root.
            otherwise = "The space macOS had stays free."
        devs = root_devices(a.root, disk, crypt)
        st = v2_stage(gpt, chosen, record, v2, devs)
        started = st["stage"] != "initial"
        if crypt and st["stage"] == "root-create":
            rec["v2"] = st["plan"]
            print("Moves this installation's encrypted root into the space macOS had:")
            print(plan_lines(st["plan"], crypt)[-1], flush=True)
            if a.dry_run:
                print("Dry run: nothing was changed.")
                return 0
            if not a.yes and input("Type 'move' to continue: ").strip() != "move":
                print("Nothing was changed.")
                return 1
            return move_root()
        if st["stage"] not in ("initial", "move"):
            print("The partitions were already moved; aurora-whole-disk-claim.service "
                  "finishes the claim.")
            return 0
        plan = st["plan"]
        if not started:
            root_part = next(p for p in gpt["parts"] if p["uuid"] == plan["root"]["uuid"])
            problem = crypt_problem(a.root, crypt, root_part, plan["newRoot"]["size"]) if crypt \
                else migrate_problem(a.root, disk, gpt, root_part, plan["newRoot"]["size"])
            if problem:
                raise Refusal(f"The root can't be moved onto one partition: {problem}.")
            for k in MOVED:
                with exclusive(next(p["node"] for p in gpt["parts"]
                                    if p["uuid"] == plan["moves"][k]["uuid"]), MOVE_NAMES[k]):
                    pass
    except Refusal as e:
        if started or (v2 is not None and v2.get("phase") != "moving-stub"):
            raise  # a claim under way: never fall back, fail where it shows
        print(f"The partitions stay where they are: {e} {otherwise}")
        return 0
    print("Moves this installation's partitions into the space macOS had, one after another "
          "(each is copied and checked before its partition table entry moves):")
    print("\n".join(plan_lines(plan, crypt)), flush=True)
    if a.dry_run:
        print("Dry run: nothing was changed.")
        return 0
    if not a.yes:
        if input("Type 'move' to continue: ").strip() != "move":
            print("Nothing was changed.")
            return 1
    rec["v2"] = plan

    todo = MOVED[MOVED.index(st["next"]):]
    # With an encrypted root next, the small partitions take the bar's first tenth.
    a.progress_from = 10 if crypt else 0
    PROGRESS.measure(3 * sum(plan["moves"][k]["size"] for k in todo),
                     f"Moving {PRODUCT}'s startup files. {KEEP_ON}",
                     hi=10 if crypt else 100)
    try:
        for k in todo:
            note(f"moving-{k}")
            started = True
            part = next(p for p in gpt["parts"] if p["uuid"] == plan["moves"][k]["uuid"])
            gpt, digest = move_one(disk, gpt, part, plan["moves"][k]["to"], k)
            rec.setdefault("sha256", {})[k] = digest
            note(f"moved-{k}")
            test_stop(f"moved-{k}")
        PROGRESS.done()
    except Exception as e:
        PROGRESS.done()
        now = read_gpt(disk)
        stale = stale_parts(disk, now, {m["uuid"] for m in plan["moves"].values()})
        if stale:
            # This run switched a table entry and the kernel didn't follow:
            # /boot or the ESP would be mounted from the old place, and what is
            # written there would be lost. A restart reads the table afresh
            # (and starting reboot.target cancels the pending mounts), so this
            # can happen at most once per moved partition.
            print(f"aurora-whole-disk: {e}\nThe kernel still has {', '.join(stale)} at the old "
                  "place; the partition table is already switched.", file=sys.stderr)
            if a.reboot_on_stale:
                print("Restarting so nothing is mounted from the old place.", flush=True)
                run(["systemctl", "--no-block", "reboot"], check=False)
            else:
                print("Restart now, before mounting /boot or the EFI partition.", flush=True)
            return 3
        if not isinstance(e, Refusal):
            raise
        if any(p["uuid"] == plan["moves"][k]["uuid"] and p["start"] == plan["moves"][k]["to"]
               for k in MOVED for p in now["parts"]):
            raise
        print(f"The partitions stay where they are: {e} {otherwise}")
        return 0
    if crypt:
        print("Moved the startup container, the EFI partition and /boot; the encrypted root "
              "is next.", flush=True)
        return move_root()
    print("Moved the startup container, the EFI partition and /boot; "
          "aurora-whole-disk-claim.service moves the root next.")
    PROGRESS.say(None, f"Moving {PRODUCT} into the space macOS had. {KEEP_ON}.")
    return 0


def claim_root(a, disk, chosen, record, v2, st, done_path, path):
    """The root half of a one-root claim, after `move`: new partition, btrfs
    onto it, old partition's entry folded into it, file system grown. Each
    step starts from what the disk shows (v2_stage)."""
    rec = dict(v2)

    def note(phase, **kw):
        rec.update(kw, phase=phase)
        write_atomic(done_path, rec)

    print("Finishes moving the root into the space macOS had:")
    print("\n".join(plan_lines(st["plan"], a.crypt)))
    if a.dry_run:
        print(f"Next step: {st['stage']}.\nDry run: nothing was changed.")
        return 0
    if not a.yes:
        if input("Type 'add' to continue: ").strip() != "add":
            print("Nothing was changed.")
            return 1
    gpt = read_gpt(disk)
    held = kernel_sync(disk, gpt)
    if held:
        # An earlier run this boot merged the table but left the old root in
        # the kernel because systemd still tied mounts to it.
        for node, units in held.items():
            print(f"systemd still ties {', '.join(units)} to {node}; the root file system "
                  "grows into the space at the next start.", flush=True)
        return 0
    for k in MOVED:
        # /boot or the ESP mounted from a place the GPT no longer has: the
        # root must not move over it. A restart mounts them from the GPT.
        part = next(p for p in gpt["parts"] if p["uuid"] == st["plan"]["moves"][k]["uuid"])
        require_geometry(disk, part)
    for _ in range(8):
        stage = st["stage"]
        if stage == "root-create" and a.crypt:
            return crypt_prepare(a, st, a.crypt, note)
        if stage == "root-create":
            problem = migrate_problem(a.root, disk, gpt, st["old"], st["size"])
            if problem:
                print(f"The root stays on two partitions: {problem}.", flush=True)
            note("root-adding", migrate=problem is None, migrateProblem=problem)
            with disk_locked(disk):
                after = gpt_edit(disk, gpt, [("add", st["start"], st["size"], LINUX, CLAIM_NAME,
                                              str(uuid.uuid4()))])
            added = [p for p in after["parts"] if p["uuid"] not in {q["uuid"] for q in gpt["parts"]}]
            kept = [(p["uuid"], p["start"], p["size"]) for p in after["parts"] if p not in added]
            if len(added) != 1 or (added[0]["start"], added[0]["size"]) != (st["start"], st["size"]) \
                    or kept != [(p["uuid"], p["start"], p["size"]) for p in gpt["parts"]]:
                raise Refusal("The partition table didn't come out as planned; stop and check "
                              f"`sfdisk -l {disk}`.")
            test_stop("root-appended")
        elif stage == "root-add":
            new = st["new"]
            wait_for_partition(disk, new["node"], partnum(new["node"]), new["uuid"])
            run(["wipefs", "--all", "--quiet", new["node"]])
            run(["btrfs", "device", "add", new["node"], a.root])
            udev_follow(a.root, [new["node"]])
            note("root-added")
            test_stop("root-added")
        elif stage == "root-remove":
            print(f"Moving the root file system from {st['old']['node']} to {st['new']['node']} "
                  "(btrfs device remove; this takes a while, and continues after a restart).",
                  flush=True)
            PROGRESS.say(None, f"Moving {PRODUCT} into the space macOS had. {KEEP_ON}.")
            argv = ["btrfs", "device", "remove", st["old"]["node"], a.root]
            if os.environ.get(TEST_STOP) == "fail-remove":
                argv = ["sh", "-c", "echo 'test: device remove fails' >&2; exit 1"]
            p = subprocess.run(argv, capture_output=True, text=True)
            if p.returncode:
                err = (p.stderr or p.stdout).strip()[-300:]
                n = int(rec.get("removeFailures", 0)) + 1
                if n < 2:
                    note("root-added", removeFailures=n, removeError=err)
                    raise Refusal(f"btrfs device remove failed ({err}). The root keeps working on "
                                  "both partitions; the next start tries once more, then keeps "
                                  "it on two devices.")
                print(f"btrfs device remove failed again ({err}); the root stays on two "
                      "partitions.", flush=True)
                note("root-added", removeFailures=n, removeError=err, migrate=False,
                     migrateProblem=f"btrfs device remove failed {n} times")
            else:
                udev_follow(a.root, [st["old"]["node"], st["new"]["node"]])
                note("root-removed")
                test_stop("root-removed")
        elif stage == "root-merge":
            old, new = st["old"], st["new"]
            fsid = root_fsid(a.root)
            sig = run(["blkid", "-p", "-o", "value", "-s", "UUID", old["node"]],
                      check=False).strip().lower()
            if not fsid or sig == fsid:
                raise Refusal(f"{old['node']} still carries the root file system; nothing more "
                              "was changed.")
            udev_follow(a.root, [old["node"], new["node"]], want=new["node"])
            bound = bound_to(old["node"])
            if bound:
                print(f"Waiting for systemd to tie {', '.join(bound)} to {new['node']} instead "
                      f"of {old['node']}.", flush=True)
            for _ in range(10):
                if not bound:
                    break
                kick_mountinfo(a.run_dir)
                time.sleep(1)
                bound = bound_to(old["node"])
            with disk_locked(disk):
                gpt = gpt_edit(disk, gpt, [("merge", new["uuid"], old["uuid"])])
                test_stop("root-merged")
                if not bound:
                    kernel_sync(disk, gpt, locked=True)
            note("grown")
            test_stop("grown")
            if bound:
                # The table is final; only the kernel still has the old
                # partition. Taking it away now would stop these units.
                print(f"systemd still ties {', '.join(bound)} to {old['node']}; the root file "
                      "system grows into the space at the next start.", flush=True)
                return 0
        elif stage == "root-resize":
            root = st["root"]
            require_geometry(disk, root)
            run(["udevadm", "trigger", "--action=change", root["node"]], check=False)
            run(["udevadm", "settle", "--timeout=30"], check=False)
            on, room = os.path.realpath(root["node"]), root["size"]
            if a.crypt:
                on, room = a.crypt["node"], root["size"] - a.crypt["offset"]
                if a.crypt["length"] < room - MIB:
                    raise Refusal("The encrypted volume doesn't reach the end of its partition "
                                  "(opened before the partition grew, or a fixed size in its "
                                  "header); after a restart the file system grows, or run "
                                  f"`cryptsetup resize {a.crypt['name']}`.")
            dev = next((d for d in btrfs_devs(a.root) if d["path"] == on), None)
            if dev is None:
                raise Refusal(f"btrfs doesn't list {on}.")
            PROGRESS.say(None, f"Growing {PRODUCT} to fill the disk.")
            run(["btrfs", "filesystem", "resize", f"{dev['devid']}:max", a.root])
            got = next(d for d in btrfs_devs(a.root) if d["devid"] == dev["devid"])["size"]
            if got < room - MIB:
                raise Refusal(f"btrfs grew to {got} bytes, not {room}.")
            return claim_done(rec, root, st["plan"]["newRoot"]["size"], "one-root", done_path, path)
        elif stage == "finish":
            new = st["new"]
            return claim_done(rec, new, new["size"], "two-devices", done_path, path)
        gpt = read_gpt(disk)
        kernel_sync(disk, gpt)
        st = v2_stage(gpt, chosen, record, rec, root_devices(a.root, disk, a.crypt))
    raise Refusal("The claim didn't finish; run `sudo aurora-whole-disk claim` again.")


def claim_done(rec, part, size, layout, done_path, path):
    write_atomic(done_path, dict(rec, phase="claimed", claimedPartitionUUID=part["uuid"],
                                 claimedNode=part["node"], claimedSize=size, layout=layout))
    os.unlink(path)
    if layout == "one-root":
        print(f"Added {gb(size)} to the root file system; it is one partition again "
              f"({part['node']}, {gb(part['size'])}).")
    else:
        print(f"Added {gb(size)} to the root file system as a second device ({part['node']}).")
    return 0


def grow_luks_root(a, chosen, esp):
    pending_path = os.path.join(esp, LUKS_GROW)
    if not os.path.exists(pending_path):
        print("No encrypted root growth pending.")
        return 0
    disk = a.disk or disk_of(chosen["esp"])
    with disk_locked(disk):
        if not os.path.exists(pending_path):
            return 0
        if os.path.exists(os.path.join(esp, RECORD)):
            raise Refusal("Single Boot migration must finish before growing the encrypted root.")
        pending = read_record(pending_path)
        done = read_record(os.path.join(esp, DONE))
        uid = done.get("claimedPartitionUUID") if isinstance(done, dict) else None
        if not (uid and pending == {"rootUUID": uid} and initramfs_requested(done)
                and done.get("layout") == "initramfs" and done.get("phase") == "claimed"
                and done.get("rootFormat") == "crypto_LUKS"):
            raise Refusal("The encrypted root growth marker doesn't match a completed migration.")
        gpt = read_gpt(disk)
        part = next((p for p in gpt["parts"] if p["uuid"] == uid), None)
        if not part or part["size"] != done.get("claimedSize"):
            raise Refusal("The encrypted root partition doesn't match the completed migration.")
        require_geometry(disk, part)
        fstype = run(["findmnt", "-n", "-o", "FSTYPE", "--mountpoint", a.root]).strip()
        if fstype == "btrfs":
            crypt = root_crypt(a.root)
        elif fstype == "ext4":
            source = run(["findmnt", "-n", "-o", "SOURCE", "--mountpoint", a.root]).strip()
            crypt = crypt_mapping(source)
        else:
            raise Refusal(f"Unsupported encrypted root file system {fstype!r}.")
        if not crypt or os.path.realpath(crypt["part"]) != os.path.realpath(part["node"]):
            raise Refusal("The mounted encrypted root is not on the migrated partition.")
        room = part["size"] - crypt["offset"]
        if not 0 < crypt["length"] <= room:
            raise Refusal("The encrypted root mapping has unexpected geometry.")
        if a.dry_run:
            print("Dry run: nothing was changed.")
            return 0
        if not a.yes and input("Type 'grow' to continue: ").strip() != "grow":
            print("Nothing was changed.")
            return 1
        if crypt["length"] < room:
            run(["cryptsetup", "resize", crypt["name"]])
            if crypt_mapping(crypt["node"])["length"] != room:
                raise Refusal("The encrypted root mapping didn't grow to fill its partition.")
        if fstype == "btrfs":
            run(["btrfs", "filesystem", "resize", "max", a.root])
            devs = btrfs_devs(a.root)
            if len(devs) != 1 or devs[0]["size"] < room - MIB:
                raise Refusal("The encrypted btrfs root didn't grow to fill its mapping.")
        else:
            run(["resize2fs", crypt["node"]])
        os.sync()
        os.unlink(pending_path)
    print("Grew the encrypted root file system after unlock.")
    return 0


def cmd_claim(a):
    chosen = read_chosen(a.chosen)
    esp = a.esp or esp_mount(chosen["esp"])
    if a.grow_luks:
        return grow_luks_root(a, chosen, esp)
    path, done_path = os.path.join(esp, RECORD), os.path.join(esp, DONE)
    record = read_record(path) if os.path.exists(path) else None
    done = read_record(done_path) if os.path.exists(done_path) else None
    if initramfs_requested(record):
        with disk_locked(a.disk or disk_of(chosen["esp"])):
            if not os.path.exists(path) or read_record(path) != record:
                raise Refusal("The removal record changed during review.")
            done = read_record(done_path) if os.path.exists(done_path) else None
            if not single_boot_userland(record, done, path, a.run_dir, a.dry_run):
                print("Single Boot migration is reserved for initramfs; nothing claimed.")
                return 0
    disk = a.disk or disk_of(chosen["esp"])
    a.crypt = root_crypt(a.root)
    unfinished = None
    if isinstance(done, dict) and done.get("phase", "claimed") != "claimed":
        unfinished, done = done, None  # a one-root claim under way: see below
    if done is not None and os.path.exists(path):
        same = isinstance(done, dict) and isinstance(record, dict) \
            and done.get("removedPartitionUUID") == record.get("removedPartitionUUID")
        if not same:
            done = None  # a later removal: claim it like the first
    if done is not None:
        if os.path.exists(path):
            # Stopped between writing claimed.json and removing removed.json.
            node = done.get("claimedNode") if isinstance(done, dict) else None
            if not node or node not in root_devices(a.root, disk, a.crypt):
                raise Refusal(f"{DONE} and {RECORD} are both on the EFI partition but the claimed "
                              "partition isn't in the root file system; nothing was changed.")
            if not a.dry_run:
                os.unlink(path)
        print("The space macOS had was already added.")
        return 0
    if not os.path.exists(path):
        print("macOS hasn't been removed by Recovery; nothing to claim.")
        return 0
    gpt = read_gpt(disk)
    devs = root_devices(a.root, disk, a.crypt)
    v2 = unfinished if isinstance(unfinished, dict) and isinstance(unfinished.get("v2"), dict) \
        and unfinished.get("removedPartitionUUID") == record.get("removedPartitionUUID") else None
    try:
        st, why = v2_stage(gpt, chosen, record, v2, devs), None
    except Refusal as e:
        st, why = None, e
    if st and st["stage"] == "move":
        raise Refusal("The partitions are being moved into the space macOS had; that continues "
                      "at the next start (aurora-whole-disk-move.service). Restart.")
    if st and st["stage"] != "initial":
        return claim_root(a, disk, chosen, record, v2, st, done_path, path)
    if a.crypt:
        # Adding the freed space as a partition of its own would put data
        # beside the encrypted volume, unencrypted.
        raise Refusal("The root is encrypted, so the space macOS had is only added by moving "
                      "the encrypted partition into it at start (aurora-whole-disk-move.service)"
                      + (f", and that isn't possible: {why}" if why else "; restart.")
                      + " The freed space stays free.")
    try:
        _, start, size, resume = claim_plan(gpt, chosen, record)
    except Refusal:
        if v2 is not None and why is not None:
            raise why
        raise
    if st:
        print("The partitions weren't moved at start (aurora-whole-disk-move.service), so the "
              "space macOS had becomes a second device of the root.")
    if resume:
        print(f"Finishes an earlier claim: {resume['node']} ({gb(size)}, the space macOS had) "
              f"goes into the btrfs root at {a.root} (now on {', '.join(devs)}).")
    else:
        print(f"Adds a new {gb(size)} Linux partition on {disk} at byte {start} "
              f"(the space macOS had) to the btrfs root at {a.root} (now on {', '.join(devs)}).")
    if a.dry_run:
        print("Dry run: nothing was changed.")
        return 0
    if not a.yes:
        if input("Type 'add' to continue: ").strip() != "add":
            print("Nothing was changed.")
            return 1
    if resume:
        new = resume
    else:
        with disk_locked(disk):
            after = gpt_edit(disk, gpt, [("add", start, size, LINUX, CLAIM_NAME,
                                          str(uuid.uuid4()))])
        added = [p for p in after["parts"] if p["uuid"] not in {q["uuid"] for q in gpt["parts"]}]
        kept = [(p["uuid"], p["start"], p["size"]) for p in after["parts"] if p not in added]
        if len(added) != 1 or added[0]["start"] != start or added[0]["size"] != size \
                or kept != [(p["uuid"], p["start"], p["size"]) for p in gpt["parts"]]:
            raise Refusal("The partition table didn't come out as planned; stop and check "
                          f"`sfdisk -l {disk}`.")
        new = added[0]
    node = new["node"]
    m = re.search(r"(\d+)$", node)
    if not m:
        raise Refusal(f"Couldn't tell the partition number of {node}; nothing more was changed.")
    wait_for_partition(disk, node, m.group(1), new["uuid"])
    if node not in devs:
        # The space held macOS's APFS container; clear its old signatures so
        # btrfs takes the partition. Only the new partition, verified above by
        # its place in the table and its GPT UUID, is touched.
        run(["wipefs", "--all", "--quiet", node])
        run(["btrfs", "device", "add", node, a.root])
        if node not in root_devices(a.root, disk):
            raise Refusal(f"btrfs didn't list {node} after adding it.")
    done = dict(record, phase="claimed", claimedPartitionUUID=new["uuid"],
                claimedNode=node, claimedSize=size)
    write_atomic(done_path, done)
    os.unlink(path)
    print(f"Added {gb(size)} to the root file system.")
    return 0


def cmd_thaw(a):
    """Thaws the root if a `move` that was killed left it frozen. When the
    kill came after the table switch, the kernel still has the root at the
    old place: then it restarts instead, as the move would have."""
    try:
        chosen = read_chosen(a.chosen)
        disk = a.disk or disk_of(chosen["esp"])
        gpt = read_gpt(disk)
        crypt = root_crypt(a.root)
        if crypt:
            node = os.path.realpath(crypt["part"])
            part = next((p for p in gpt["parts"] if p["node"] == node), None)
            if part is None:
                raise Refusal(f"{node} isn't in the partition table of {disk}.")
            stale = stale_parts(disk, gpt, {part["uuid"]})
        else:
            root_devices(a.root)
            stale = []
    except (Refusal, OSError, ValueError) as e:
        raise Refusal(f"Couldn't verify it is safe to thaw the root file system ({e}); restart.")
    if stale and not os.environ.get(TEST_NO_RESTART):
        try:
            print("The encrypted root was moved; restarting so it is opened from the new place.",
                  flush=True)
        finally:
            restart_now()
        return 3
    fd = os.open(a.root, os.O_RDONLY | os.O_CLOEXEC)
    try:
        thawed = thaw(fd)
        if thawed:
            print("Thawed the root file system.")
    finally:
        os.close(fd)
    run_dir = getattr(a, "run_dir", None)
    if thawed is not None and _has_discard_marker(run_dir):
        _restore_async_discard(a.root, run_dir)
    return 0


REMOVE_MACOS_ENABLED = False
DISABLED_ISSUE_URL = "https://github.com/aurora-silicon/aurora-installer/issues/423"
DISABLED_MESSAGE = (
    f"Remove macOS is temporarily disabled: see issue #423 ({DISABLED_ISSUE_URL})."
)
EXPERIMENTAL_WARNING = (
    f"WARNING: experimental whole-disk mode enabled (issue #423: {DISABLED_ISSUE_URL}). "
    "Paired 1TR lockout risk remains unproven on all hardware; DFU erase and restore may be required."
)
EXPERIMENTAL_FLAG_FILE = "/etc/aurora/whole-disk-experimental"
EXPERIMENTAL_ENV_VAR = "AURORA_WHOLE_DISK_EXPERIMENTAL"


def is_experimental_enabled():
    return (
        REMOVE_MACOS_ENABLED
        or os.environ.get(EXPERIMENTAL_ENV_VAR) == "1"
        or os.path.isfile(EXPERIMENTAL_FLAG_FILE)
    )


def require_enabled():
    if not is_experimental_enabled():
        raise Refusal(DISABLED_MESSAGE)


def main(argv=None):
    ap = argparse.ArgumentParser(prog="aurora-whole-disk", description=__doc__.split("\n")[0])
    ap.add_argument("--chosen", default="/proc/device-tree/chosen", help=argparse.SUPPRESS)
    ap.add_argument("--disk", help=argparse.SUPPRESS)
    ap.add_argument("--esp", help=argparse.SUPPRESS)
    ap.add_argument("--run-dir", default=RUN_DIR, help=argparse.SUPPRESS)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("plan", help="show what would be removed and kept (dry run)")
    m = sub.add_parser("move", help="at start, before /boot and the EFI partition are mounted: "
                       "move them and the startup container into the space macOS had")
    m.add_argument("--dry-run", action="store_true")
    m.add_argument("--yes", action="store_true", help="don't ask (the boot-time service)")
    m.add_argument("--root", default="/", help=argparse.SUPPRESS)
    m.add_argument("--reboot-on-stale", action="store_true",
                   help="restart when the kernel can't follow a moved partition (the boot unit)")
    c = sub.add_parser("claim", help="add the space Recovery freed to the root file system")
    c.add_argument("--dry-run", action="store_true")
    c.add_argument("--yes", action="store_true", help="don't ask (the boot-time service)")
    c.add_argument("--grow-luks", action="store_true",
                   help="only finish growing a Single Boot root after LUKS unlock")
    c.add_argument("--root", default="/", help=argparse.SUPPRESS)
    i = sub.add_parser("initramfs", help="move and grow a Single Boot root before mounting it")
    i.add_argument("--yes", action="store_true", help="don't ask (the initramfs hook)")
    i.add_argument("--dry-run", action="store_true")
    i.add_argument("--disk", default=argparse.SUPPRESS, help="override the whole disk device")
    i.add_argument("--esp-part", help="override the EFI partition device")
    i.add_argument("--root-part", help="verify the expected root partition device")
    t = sub.add_parser("thaw", help=argparse.SUPPRESS)  # the move unit's ExecStopPost
    t.add_argument("--root", default="/", help=argparse.SUPPRESS)
    a = ap.parse_args(argv)
    try:
        require_enabled()
        if not REMOVE_MACOS_ENABLED and a.cmd != "thaw":
            print(f"aurora-whole-disk: {EXPERIMENTAL_WARNING}", file=sys.stderr)
        if a.cmd in ("plan", "thaw"):
            return {"plan": cmd_plan, "thaw": cmd_thaw}[a.cmd](a)
        # Finishing a LUKS grow is already serialized under disk_locked and
        # requires the grow record, which always prevents retirement.
        lock = contextlib.nullcontext() if a.dry_run or (a.cmd == "claim" and a.grow_luks) \
            else reservation_locked(a.run_dir)
        with lock:
            return {"initramfs": cmd_initramfs, "move": cmd_move, "claim": cmd_claim}[a.cmd](a)
    except NotReady as e:
        print(f"aurora-whole-disk: {e}", file=sys.stderr)
        return 5 if a.cmd == "initramfs" else 2
    except StaleGeometry as e:
        print(f"aurora-whole-disk: {e}", file=sys.stderr)
        return 3 if a.cmd == "initramfs" else 2
    except PostSwitchMismatch as e:
        print(f"aurora-whole-disk: {e}", file=sys.stderr)
        return 4 if a.cmd == "initramfs" else 2
    except (Refusal, OSError) as e:
        print(f"aurora-whole-disk: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
