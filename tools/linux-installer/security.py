#!/usr/bin/python3 -I
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Read-only Fedora first-login checks. No credentials or enrollment.

A secondary Fedora boot through another OS's Aurora startup volume can share
the very same SEP anti-replay state. A different Linux root or EFI partition
does not give it an independent identity. Never provision one here.
"""
import argparse
import json
import os
from pathlib import Path
import re
import stat
import uuid

CONTEXT = "/etc/aurora/installer-security.json"
HELPER = "/usr/libexec/aurora/installer-security"
DT = "/sys/firmware/devicetree/base"
KERNEL_ARGS = ("module_blacklist=apple_sep", "rd.driver.blacklist=apple_sep",
               "modprobe.blacklist=apple_sep")
# The package's ordinary modprobe alias blacklist does not stop the explicit
# loader. Block it in the kernel, omit the initrd driver and mask the consumers.
# The identity mirror would otherwise look up the *primary* system ESP.
UNITS = (
    "aurora-sep.service", "aurora-sep.timer", "aurora-sep-ready.service",
    "aurora-sep-identity-mirror.service", "aurora-sep-greeter-fingerprint.service",
    "aurora-sep-host-state-repair.service", "aurora-sep-initrd-check.service",
    "aurora-touchid-setup.service", "aurora-touchid-boot.service",
    "aurora-touchid-rearm.socket", "aurora-touchid-rearm@.service",
    "aurora-fido.service", "aurora-secboot-adopt.service",
)
# secondary.py owns Stage 2 configuration. A secondary system must neither
# publish its own trial nor commit or roll back a trial belonging to the primary.
STAGE2_MASKS = ("aurora-stage2-commit.service", "aurora-stage2-guard.service",
                "aurora-stage2-guard.timer")


def files():
    """Root-owned 0644 files for a *new secondary* root only. Empty units are masks.

    The installer also adds KERNEL_ARGS to every boot entry and excludes a
    built-in driver before permitting a boot. This function performs no writes.
    """
    return {
        **{f"/etc/systemd/system/{unit}": b"" for unit in UNITS},
        "/etc/modprobe.d/90-aurora-secondary.conf": b"blacklist apple_sep\n",
        "/etc/dracut.conf.d/99-aurora-secondary.conf":
            b'omit_dracutmodules+=" aurora-sep "\nomit_drivers+=" apple_sep apple-sep "\n',
    }


class Refusal(ValueError):
    """Only fixed messages can leave this module."""


def _need(condition, problem):
    if not condition:
        raise Refusal(problem)


def _unique(pairs):
    _need(len(dict(pairs)) == len(pairs), "ambiguous-context")
    return dict(pairs)


def _uuid(value):
    _need(type(value) is str and re.fullmatch(
        r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", value)
        and uuid.UUID(value).int, "invalid-partition-binding")
    return value


def _root_owned(info):
    return info.st_uid == 0 and not info.st_mode & 0o022


def _present(path):
    # A permissions error cannot prove the absence of a trial or an active SEP.
    try:
        path.lstat()
    except FileNotFoundError:
        return False
    return True


def _read(file, *, limit=4096):
    # Never follow a link in place of a receipt or wait on a FIFO.
    with os.fdopen(os.open(file, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        info = os.fstat(stream.fileno())
        _need(stat.S_ISREG(info.st_mode), "invalid-file")
        value = stream.read(limit + 1)
        _need(len(value) <= limit, "invalid-file")
        return value


def _receipt(root, path):
    relative = Path(path.lstrip("/"))
    directory = root
    for component in relative.parts[:-1]:
        directory /= component
        info = directory.lstat()
        _need(stat.S_ISDIR(info.st_mode) and _root_owned(info), "untrusted-installation-file")
    file = root / relative
    info = file.lstat()
    _need(stat.S_ISREG(info.st_mode) and _root_owned(info) and info.st_nlink == 1,
          "untrusted-installation-file")
    return _read(file)


def _fields(root, path):
    lines = _receipt(root, path).decode("ascii").splitlines()
    return _unique([line.split("=", 1) for line in lines])


def _property(file):
    value = _read(file).removesuffix(b"\0")
    _need(value and b"\0" not in value, "ambiguous-handoff")
    return value.decode("ascii")


def _context(root):
    # This installer can establish the original ESP and the new secondary
    # partitions. It has no proof of a separate, owner-authorized APFS group.
    data = json.loads(_receipt(root, CONTEXT), object_pairs_hook=_unique)
    fields = {"schema", "board", "chip", "primary_esp", "fedora_esp", "root_partuuid"}
    _need(type(data) is dict and set(data) == fields and type(data["schema"]) is int
          and data["schema"] == 1, "unsupported-context")
    _need((data["board"], data["chip"]) == ("j313", "t8103"), "unsupported-machine")
    ids = {key: _uuid(_receipt(root, "etc/aurora/secondary/" + key).decode("ascii").lower())
           for key in ("primary", "esp", "boot", "root")}
    _need(len(set(ids.values())) == len(ids) and ids["primary"] == _uuid(data["primary_esp"])
          and ids["esp"] == _uuid(data["fedora_esp"]) and ids["root"] == _uuid(data["root_partuuid"]),
          "stale-partition-binding")
    return ids


def _handoff(root, ids):
    base = root / DT[1:]
    names = _read(base / "compatible").removesuffix(b"\0").split(b"\0")
    _need(names[:2] == [b"apple,j313", b"apple,t8103"], "different-hardware")
    chosen = base / "chosen"
    _need(_property(chosen / "u-boot,version").strip(), "missing-bootloader")
    esps = set()
    firmware = set()
    for prefix in ("aurora", "asahi"):
        _need(not _present(chosen / f"{prefix},trial"), "pending-trial")
        for prop, values in (("efi-system-partition", esps), ("os-fw-version", firmware)):
            file = chosen / f"{prefix},{prop}"
            if _present(file):
                values.add(_property(file).lower())
    _need(esps == {ids["primary"]}, "different-primary-esp")
    _need(_property(chosen / "aurora,boot-security/policy") == "off", "unexpected-boot-policy")
    _need(len(firmware) <= 1, "ambiguous-firmware")
    # J313 27.2 is listed for Debian in firmware-qualification.json. That
    # alone does not establish Fedora support or allow SEP enrollment.
    return "27.2-fedora-unqualified" if firmware == {"27.2"} else "unsupported-or-unknown"


def _isolation(root):
    args = _read(root / "proc/cmdline", limit=32768).decode("ascii").split()
    for arg in KERNEL_ARGS:
        key = arg.partition("=")[0]
        _need([a for a in args if a.partition("=")[0].replace("-", "_") == key] == [arg],
              "missing-or-ambiguous-driver-block")
    _need(not any(a.replace("-", "_").startswith("apple_sep.os_uuid_") for a in args),
          "unexpected-identity-override")
    devices = root / "sys/bus/platform/devices"
    indicators = ("sys/module/apple_sep", "dev/sep-bio", "dev/sep-key", "dev/sep-bio-rearm")
    _need(not any(_present(root / name) for name in indicators)
          and not any(_present(path / "diag/keystore") for path in devices.iterdir()
                      if path.name.endswith(".sep")), "sep-active-on-secondary")
    for path, expected in files().items():
        _need(_receipt(root, path) == expected, "isolation-files-changed")
    for unit in STAGE2_MASKS:
        _need(_receipt(root, "etc/systemd/system/" + unit) == b"", "stage2-mask-changed")
    # Read the exact secondary setting, never evaluate a shell configuration.
    config = _receipt(root, "etc/sysconfig/update-aura")
    active = [line for line in config.splitlines() if line.strip() and not line.lstrip().startswith(b"#")]
    _need(active == [b"AURA_UPDATE_DISABLED=1"], "stage2-update-setting-changed")


def _filesystem_ids(root, ids, partitions, dm):
    # Fedora's first initrd assigns new filesystem IDs to avoid selecting
    # another image's boot or root. Its original intent is kept in the binding.
    record = _fields(root, "etc/aurora/secondary/install-ids")
    expected = {"format", "image_esp_serial", "esp_serial", "image_boot_uuid", "image_root_uuid",
                "boot_partuuid", "root_partuuid", "boot_uuid", "root_uuid"}
    _need(set(record) == expected and record["format"] == "1"
          and record["boot_partuuid"] == ids["boot"] and record["root_partuuid"] == ids["root"],
          "stale-installation-record")
    serial = _receipt(root, "etc/aurora/secondary/serial").decode("ascii")
    _need(re.fullmatch(r"[A-F0-9]{4}-[A-F0-9]{4}", serial) and serial == record["esp_serial"]
          and serial != "0000-0000", "wrong-efi-filesystem")
    links = root / "dev/disk/by-uuid"
    for name, filename in (("esp_serial", partitions["esp"][1]), ("boot_uuid", partitions["boot"][1]),
                           ("root_uuid", dm.name)):
        value = record[name] if name == "esp_serial" else _uuid(record[name])
        _need(value != record["image_" + name] and os.readlink(links / value) == "../../" + filename,
              "stale-filesystem-binding")


def _volumes(root, ids):
    """Compare the mounted sources with udev and sysfs, without opening a device."""
    partitions = {}
    for name, value in ids.items():
        link = os.readlink(root / "dev/disk/by-partuuid" / value)
        part = re.fullmatch(r"\.\./\.\./(nvme[0-9]+n[0-9]+)p[0-9]+", link)
        _need(part, "unexpected-device")
        partitions[name] = (part[1], Path(link).name)
    _need(len({p[0] for p in partitions.values()}) == 1 and len(set(partitions.values())) == 4,
          "ambiguous-disk")

    mounts = {}
    with (root / "proc/self/mountinfo").open("rb") as lines:
        for line in lines:
            row = line.split()
            if len(row) < 5 or row[4] not in (b"/", b"/boot", b"/boot/efi"):
                continue
            point = row[4].decode("ascii")
            _need(point not in mounts, "ambiguous-mount")
            pos = row.index(b"-")
            _need(len(row) >= pos + 4, "invalid-mount")
            _need(row[3] == (b"/root" if point == "/" else b"/"), "wrong-volume-root")
            mounts[point] = (row[2], row[pos + 1], row[pos + 2])
    _need(set(mounts) == {"/", "/boot", "/boot/efi"}, "missing-boot-mount")
    devices = root / "sys/class/block"
    for name, point, kind in (("esp", "/boot/efi", b"vfat"), ("boot", "/boot", b"ext4")):
        device = devices / partitions[name][1]
        _need(mounts[point][:2] == (_read(device / "dev").strip(), kind), "wrong-boot-mount")

    # Btrfs can expose a pseudo major:minor in mountinfo. Bind the source's
    # actual dm device to the single intended partition via its slave.
    _, kind, source = mounts["/"]
    _need(kind == b"btrfs", "unexpected-root")
    if source == b"/dev/mapper/root":
        source = os.readlink(root / "dev/mapper/root").encode("ascii")
        _need(re.fullmatch(rb"\.\./dm-[0-9]+", source), "unexpected-root")
    else:
        _need(re.fullmatch(rb"/dev/dm-[0-9]+", source), "encrypted-root-not-confirmed")
    dm = devices / Path(source.decode("ascii")).name
    _need([p.name for p in (dm / "slaves").iterdir()] == [partitions["root"][1]],
          "wrong-root-partition")
    _filesystem_ids(root, ids, partitions, dm)
    dm_id = _read(dm / "dm/uuid").decode("ascii").strip()
    _need(re.fullmatch(r"CRYPT-LUKS2-[a-f0-9]{32}-root", dm_id), "encrypted-root-not-confirmed")
    return _uuid(str(uuid.UUID(hex=dm_id.split("-")[2])))


def _firstboot(root, ids, luks_uuid):
    # Desktop users cannot normally inspect the firstboot state directory.
    # Neither a mapped volume nor an account login proves rekeying finished.
    state = root / "var/lib/aurora/firstboot"
    try:
        status = _fields(root, "boot/omarchy/encrypt.state")
        _need(status == {"format": "1", "phase": "finished", "partition": ids["root"],
                         "luks_uuid": luks_uuid}, "firstboot-incomplete-or-stale")
        _need(_receipt(root, "var/lib/aurora/firstboot/disk-rekeyed") == b"rekeyed\n",
              "firstboot-incomplete-or-stale")
        _need(not any(_present(path) for path in (
            state / "pending", state / "disk-sealed", state / "rekey-in-progress", state / "luks-key",
            root / "boot/omarchy/luks-key")), "unexpected-firstboot-state")
        _need(_receipt(root, "var/lib/aurora/firstboot/recovery-key-shown") == b"shown\n",
              "recovery-handoff-incomplete")
    except PermissionError:
        return "manual-confirmation-required"
    except FileNotFoundError:
        return "completion-not-observed"
    return "rekey-and-recovery-handoff-recorded"


def _assessment(root):
    ids = _context(root)
    firmware = _handoff(root, ids)
    _isolation(root)
    luks = _volumes(root, ids)
    firstboot = _firstboot(root, ids, luks)
    return {"status": "secondary", "reason": "shared-startup", "firmware": firmware,
            "firstboot": firstboot, "root": "luks2-mapped", "sep": "driver-blocked"}


def _report(root):
    try:
        result = _assessment(root)
    except Refusal as exc:
        result = {"status": "inconclusive", "reason": str(exc)}
    except (OSError, ValueError, RecursionError):
        result = {"status": "inconclusive", "reason": "evidence-unavailable"}
    # A measured primary, a signed UKI or a successful desktop login cannot
    # establish trust in a different installation booted under the same 1TR.
    return {**result, "verified_boot": "not-established", "touch_id": "blocked",
            "automatic_unlock": "blocked", "strict_sep": "blocked"}


def assess():
    """Observe only the current system. No user-selected root or evidence files."""
    return _report(Path("/"))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--json", action="store_true", help="print only coarse status fields")
    args = parser.parse_args(argv)
    report = assess()
    if args.json:
        print(json.dumps(report, sort_keys=True))
    elif report["status"] != "secondary":
        print("Could not confirm secondary isolation or disk setup.", report["reason"])
        print("Stop here. Keep the original installation intact. Do not enroll SEP or rely on automatic unlock.")
    else:
        print("Fedora shares the original startup volume. The SEP driver is blocked.")
        print("The root is mapped through LUKS2. Firmware support for SEP is unconfirmed.")
        print({
            "completion-not-observed": "The disk setup or recovery handoff is still unconfirmed.",
            "manual-confirmation-required": "The first-boot records are private. Verify the recovery handoff yourself.",
            "rekey-and-recovery-handoff-recorded": "Fedora recorded a disk password change and recovery key handoff.",
        }[report["firstboot"]])
        print("Finish Fedora account setup and save the recovery key offline when offered.")
        print("Verify independent manual disk unlock before relying on recovery.")
        print("The installer policy blocks Touch ID, automatic unlock and strict SEP. Verified boot is unproven.")
        print("They require a separately authorized native Aurora startup in Apple Recovery,")
        print("a supported firmware and signing stack, and tested recovery. Keep the primary intact.")
    return 0 if report["status"] == "secondary" else 1


if __name__ == "__main__":
    raise SystemExit(main())
