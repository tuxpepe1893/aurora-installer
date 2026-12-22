#!/usr/bin/python3 -I
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""PID 1 in the installer UKI. Never execute code from the removable data partition."""
import ctypes
import json
import os
from pathlib import Path
import stat
import subprocess
import time

MEDIA = Path("/run/aurora-media")
INSTALLER = "/opt/aurora/tools/linux-installer/aurora_linux.py"


def run(*command):
    subprocess.run(command, check=True, stdin=subprocess.DEVNULL)


def candidates(partuuid):
    matches = []
    for part in Path("/sys/class/block").glob("*/partition"):
        device = Path("/dev") / part.parent.name
        if not device.exists() or not stat.S_ISBLK(device.stat().st_mode):
            continue
        result = subprocess.run(["blkid", "-p", "-o", "export", device],
                                capture_output=True, timeout=10)
        if result.returncode != 0:
            continue
        values = dict(line.split(b"=", 1) for line in result.stdout.splitlines() if b"=" in line)
        if values.get(b"PART_ENTRY_UUID", b"").lower() == partuuid.encode("ascii"):
            if values.get(b"PART_ENTRY_SCHEME") != b"gpt" or values.get(b"TYPE") != b"ext4":
                raise RuntimeError("The selected data partition is not GPT ext4.")
            matches.append(device)
    return matches


def source(partuuid):
    for _ in range(45):
        found = candidates(partuuid)
        if found:
            if len(found) != 1:
                raise RuntimeError("Multiple copies of the installer data partition are present.")
            return found[0]
        time.sleep(1)
    raise RuntimeError("The installer data partition was not found.")


def mount_source(partuuid):
    device = source(partuuid)
    MEDIA.mkdir()
    # noload suppresses ext4 journal replay even on an unclean volume.
    run("mount", "-t", "ext4", "-o", "ro,noload,nodev,nosuid,noexec", device, MEDIA)
    mounts = [line.split() for line in Path("/proc/self/mountinfo").read_text().splitlines()]
    rows = [row for row in mounts if row[4] == str(MEDIA)]
    if (len(rows) != 1 or not {"ro", "nodev", "nosuid", "noexec"} <= set(rows[0][5].split(","))
            or device.stat().st_rdev != MEDIA.stat().st_dev or candidates(partuuid) != [device]):
        raise RuntimeError("The installer data mount could not be verified.")


def main():
    if os.getpid() != 1 or os.geteuid() != 0:
        raise SystemExit("This program is only for the installer initramfs.")
    os.environ.clear()
    os.environ.update(PATH="/usr/bin:/usr/sbin", HOME="/root", TERM="linux", LC_ALL="C.UTF-8")
    # The catalog verifier needs modern Ed25519 only, no legacy provider.
    os.environ["CRYPTOGRAPHY_OPENSSL_NO_LEGACY"] = "1"
    os.umask(0o077)
    print("Aurora Linux installer | starting the offline RAM environment", flush=True)
    for fs, path, flags in (("devtmpfs", "/dev", "nosuid"), ("proc", "/proc", "nosuid,noexec,nodev"),
                            ("sysfs", "/sys", "nosuid,noexec,nodev"),
                            ("tmpfs", "/run", "nosuid,nodev"), ("tmpfs", "/tmp", "nosuid,nodev")):
        run("mount", "-t", fs, "-o", flags, fs, path)
    for path in ("pts", "shm", "mapper"):
        (Path("/dev") / path).mkdir(exist_ok=True)
    run("mount", "-t", "devpts", "-o", "nosuid,noexec", "devpts", "/dev/pts")
    run("mount", "-t", "tmpfs", "-o", "nosuid,nodev", "tmpfs", "/dev/shm")
    for name, target in (("fd", "/proc/self/fd"), ("stdin", "fd/0"), ("stdout", "fd/1"),
                         ("stderr", "fd/2")):
        (Path("/dev") / name).symlink_to(target)
    config = json.loads(Path("/etc/aurora-live.json").read_bytes())
    for module in config["modules"]:
        # A driver for a different Mac may report ENODEV.
        subprocess.run(["modprobe", "-q", module], stdin=subprocess.DEVNULL, timeout=20)
    print("Looking for the installer data partition.", flush=True)
    mount_source(config["partuuid"])
    print("Installer data mounted read-only. Starting the embedded verifier.", flush=True)
    result = subprocess.run(["/usr/bin/python3", "-I", "-B", INSTALLER, "live",
                             "--source", str(MEDIA), "--manifest-sha256", config["manifest_sha256"]])
    if result.returncode:
        raise RuntimeError(f"The installer stopped with status {result.returncode}.")


def finish():
    """No automatic retry, fallback shell, or restart after a failure."""
    if os.getpid() != 1 or os.geteuid() != 0:
        raise SystemExit("This program is only for the installer initramfs.")
    while True:
        try:
            answer = input("Type poweroff or reboot to leave the RAM environment. ").strip()
        except (EOFError, KeyboardInterrupt):
            time.sleep(30)
            continue
        if answer in ("poweroff", "reboot"):
            if MEDIA.is_mount():
                subprocess.run(["umount", MEDIA], stdin=subprocess.DEVNULL)
            os.sync()
            # Linux reboot(2) constants RB_POWER_OFF and RB_AUTOBOOT.
            command = 0x4321FEDC if answer == "poweroff" else 0x01234567
            ctypes.CDLL(None, use_errno=True).reboot(command)
            print("The system could not complete that request.", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (Exception, KeyboardInterrupt) as error:
        print("STOP:", error, flush=True)
    if os.getpid() == 1 and os.geteuid() == 0:
        finish()
