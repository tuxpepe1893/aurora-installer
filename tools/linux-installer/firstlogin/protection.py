#!/usr/bin/python3 -I
# SPDX-License-Identifier: MIT
"""Narrow, local polkit actions for the first owner. Never handle passwords or enroll firmware."""
import fcntl
import grp
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import stat
import subprocess
import sys
import uuid

BOOT = Path("/boot")
ESP = BOOT / "efi"
STATE = Path("/var/lib/aurora/firstboot")
BASE = Path("/var/lib/aurora/secboot")
AUDIT = BASE / "setup-audit"
KEYS = BASE / "keys"
DT = Path("/sys/firmware/devicetree/base")
PINS = Path("/usr/libexec/aurora/security-inputs.json")
SECBOOT = "/usr/bin/aurora-secboot"


def require(value):
    if not value:
        raise ValueError("protection check incomplete")


def read(path, limit=65536):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022
            and info.st_nlink == 1 and 0 < info.st_size <= limit)
    data = path.read_bytes()
    require(len(data) == info.st_size)
    return data


def output(*args):
    return subprocess.run(args, capture_output=True, check=True, timeout=240,
                          stdin=subprocess.DEVNULL).stdout


def active_owner(uid):
    require(uid == "1000")
    user = pwd.getpwuid(int(uid))
    require(grp.getgrnam("wheel").gr_gid in os.getgrouplist(user.pw_name, user.pw_gid))
    session = output("/usr/bin/loginctl", "show-user", uid, "-p", "Display", "--value").strip()
    require(re.fullmatch(rb"[a-zA-Z0-9]{1,32}", session))
    values = output("/usr/bin/loginctl", "show-session", session.decode(), "-p", "User", "-p", "Remote",
                    "-p", "Active", "-p", "Seat", "-p", "Type").splitlines()
    require({b"User=1000", b"Remote=no", b"Active=yes", b"Seat=seat0"} <= set(values)
            and set(values) & {b"Type=wayland", b"Type=x11"})
    return user.pw_name


def mount(point, expected):
    result = json.loads(output("/usr/bin/findmnt", "--json", "--mountpoint", point,
                               "-o", "TARGET,SOURCE,FSTYPE,FSROOT"))["filesystems"]
    require(len(result) == 1 and result[0]["target"] == str(point) and result[0]["fstype"] == expected)
    require(result[0]["fsroot"] == ("/root" if expected == "btrfs" else "/"))
    return Path(result[0]["source"].split("[", 1)[0]).resolve(strict=True)


def fields(path):
    lines = read(path, 4096).decode("ascii").splitlines()
    pairs = dict(line.split("=", 1) for line in lines)
    require(len(pairs) == len(lines) and pairs["format"] == "1")
    return pairs


def partition(value):
    ident = uuid.UUID(value)
    require(ident.int and str(ident) == value)
    path = (Path("/dev/disk/by-partuuid") / value).resolve(strict=True)
    require(re.fullmatch(r"/dev/nvme0n1p[1-9][0-9]?", str(path)) and path.is_block_device())
    return path


def target():
    """Bind the live encrypted root, the first-boot journal and the ESP chosen by this Mac."""
    models = (DT / "compatible").read_bytes().split(b"\0")
    require(b"apple,j313" in models and b"apple,t8103" in models)
    require(not (ESP / "aurora/sep-os-identity").exists()
            and not Path("/etc/aurora/secondary").exists()
            and b"apple_sep.os_uuid_" not in Path("/proc/cmdline").read_bytes().replace(b"-", b"_"))
    chosen = [(DT / "chosen" / (prefix + ",efi-system-partition")) for prefix in ("aurora", "asahi")]
    esp = {p.read_bytes().rstrip(b"\0").decode("ascii").lower() for p in chosen if p.exists()}
    require(len(esp) == 1)
    esp_disk = partition(esp.pop())
    require(mount(ESP, "vfat") == esp_disk)
    binding = fields(ESP / "aurora/install-ids")
    root = partition(binding["root_partuuid"])
    boot = partition(binding["boot_partuuid"])
    require(boot == mount(BOOT, "ext4") and len({esp_disk, root, boot}) == 3)
    dm = mount("/", "btrfs")
    require(re.fullmatch(r"/dev/dm-[0-9]+", str(dm)))
    node = Path("/sys/class/block") / dm.name
    require([p.name for p in (node / "slaves").iterdir()] == [root.name])
    luks = re.fullmatch(r"CRYPT-LUKS2-([a-f0-9]{32})-root", (node / "dm/uuid").read_text().strip())
    require(luks and fields(BOOT / "omarchy/encrypt.state") == {
        "format": "1", "phase": "finished", "partition": binding["root_partuuid"],
        "luks_uuid": str(uuid.UUID(hex=luks[1]))})
    require(read(STATE / "disk-rekeyed") == b"rekeyed\n" and read(STATE / "recovery-key-shown") == b"shown\n")
    require(not any(os.path.lexists(path) for path in (
        STATE / "luks-key", STATE / "pending", STATE / "rekey-in-progress",
        STATE / "recovery-key", BOOT / "omarchy/luks-key")))
    return root


def tokens(metadata, user, sealed):
    """Return a coarse result. Do not print or persist any token or key material."""
    entries = list(metadata["tokens"].values())
    slots = metadata["keyslots"]
    require(len(slots) >= 2 and all(s.get("type") == "luks2" for s in slots.values()))
    bound = [t for t in entries if t.get("type") == "aurora-sep"]
    if not entries and not sealed:
        return "password"
    require(sealed and len(bound) == len(entries) == 2)
    roles = {}
    offline = None
    for entry in bound:
        role = entry["aurora_sep_role"]
        require(entry["aurora_sep_mode"] == "password" and role in ("user", "recovery") and role not in roles)
        if role == "user":
            require(entry["aurora_sep_user"] == user and entry["aurora_sep_owner"] is True)
        else:
            fallback = entry["aurora_sep_offline_keyslot"]
            require(type(fallback) is int and fallback >= 0)
            offline = str(fallback)
        references = entry["keyslots"]
        require(isinstance(references, list) and len(references) == 1 and references[0] in slots)
        roles[role] = references[0]
    require(len(set(roles.values())) == 2 and offline not in roles.values()
            and set(roles.values()) | {offline} == set(slots))
    return "sealed"


def fingerprint(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def isolated():
    require(not (ESP / "m1n1/boot.bin.next").exists()
            and not (ESP / "EFI/BOOT/BOOTAA64.EFI.aurora-shim").exists())
    status = json.loads(output(SECBOOT, "status", "--json"))
    cfg = status["config"]
    require(cfg["KEY_OWNER"] == "aurora" and cfg["ENFORCE"] == "off" and cfg["SECURE_PATH"] == "no"
            and status["esp"] == str(ESP) and (status.get("esp_policy") or {}).get("enforce", "off") == "off"
            and (status.get("stage1") or {}).get("policy", "audit") == "audit")
    for directory in (BASE, KEYS, AUDIT):
        if os.path.lexists(directory):
            info = directory.lstat()
            require(stat.S_ISDIR(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022
                    and info.st_dev == STATE.stat().st_dev)


def prepare():
    """Use the release's own signer with an isolated config and copies on encrypted Root."""
    pins = json.loads(read(PINS))
    release = os.uname().release
    require(re.fullmatch(r"[A-Za-z0-9._+-]{1,120}", release))
    image = BOOT / ("vmlinuz-" + release)
    stage = ESP / "m1n1/boot.bin"
    require(fingerprint(image) == pins["kernels"][release] and fingerprint(stage) == pins["stage2"])
    require(not os.path.lexists(AUDIT) and (not KEYS.exists() or not any(KEYS.iterdir())))
    BASE.mkdir(mode=0o700, exist_ok=True)
    require(BASE.stat().st_dev == STATE.stat().st_dev and shutil.disk_usage(BASE).free > 2 << 30)
    AUDIT.mkdir(mode=0o700)
    config = AUDIT / "secboot.conf"
    config.write_text("KEY_OWNER=owner\nSECURE_PATH=no\nENFORCE=off\n", encoding="ascii")
    copied = AUDIT / "boot.bin"
    shutil.copyfile(stage, copied)
    require(fingerprint(copied) == pins["stage2"])
    uki = AUDIT / "fedora.efi"

    def secure(*arguments):
        output(SECBOOT, "--config", config, *arguments)

    secure("keys", "create")
    secure("uki", "build", release, "--image", image, "--output", uki)
    secure("uki", "verify", uki)
    secure("stage2", "sign", "--path", copied)
    secure("stage2", "verify", "--path", copied)
    secure("stage1", "build", "--audit", "--output-dir", AUDIT)
    require(fingerprint(stage) == pins["stage2"])
    for name in ("stage1-audit.macho", "stage1-stock.macho"):
        require((AUDIT / name).stat().st_size > 4096)
    sealed = {name: fingerprint(AUDIT / name) for name in (
        "stage1-audit.macho", "stage1-stock.macho", "fedora.efi", "boot.bin")}
    (AUDIT / "prepared.json").write_text(json.dumps(sealed), encoding="ascii")
    os.sync()


def check(action, owner):
    root = target()
    sealed = STATE / "disk-sealed"
    result = tokens(json.loads(output("/usr/sbin/cryptsetup", "luksDump", "--dump-json-metadata", root)),
                    owner, sealed.exists() and read(sealed) == b"sealed\n")
    if result != "sealed":
        return result
    isolated()
    if action == "audit":
        prepare()
    if (AUDIT / "prepared.json").exists():
        entries = json.loads(read(AUDIT / "prepared.json"))
        require(set(entries) == {"stage1-audit.macho", "stage1-stock.macho", "fedora.efi", "boot.bin"}
                and all(fingerprint(AUDIT / name) == value for name, value in entries.items()))
        return "prepared"
    return result


def main():
    uid = os.environ.get("PKEXEC_UID")
    os.environ.clear()
    os.environ.update(PATH="/usr/bin:/usr/sbin", LC_ALL="C", HOME="/root")
    os.umask(0o077)
    os.chdir("/")
    require(os.getuid() == os.geteuid() == 0 and sys.argv[1:] in (["check"], ["audit"]))
    owner = active_owner(uid)
    with Path("/run/aurora-security-setup.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        print(check(sys.argv[1], owner))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, IndexError, AttributeError, TypeError, subprocess.SubprocessError):
        raise SystemExit(1) from None
