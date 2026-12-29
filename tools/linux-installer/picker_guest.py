#!/usr/bin/python3 -I
# SPDX-License-Identifier: MIT
"""Prepare two fresh filesystem images in a diskless, offline ARM64 VM on the Linux builder."""
import ctypes
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import traceback


def run(*args):
    subprocess.run(args, check=True, stdin=subprocess.DEVNULL)


def prepare():
    os.environ.clear()
    os.environ.update(PATH="/usr/bin:/usr/sbin", HOME="/root", LC_ALL="C.UTF-8",
                      CRYPTOGRAPHY_OPENSSL_NO_LEGACY="1")
    os.umask(0o077)
    for fs, path in (("devtmpfs", "/dev"), ("proc", "/proc"), ("sysfs", "/sys"),
                     ("tmpfs", "/run"), ("tmpfs", "/tmp")):
        run("mount", "-t", fs, fs, path)
    if (b"linux,dummy-virt" not in Path("/sys/firmware/devicetree/base/compatible").read_bytes()
            or "aurora_picker_build=1" not in Path("/proc/cmdline").read_text().split()):
        raise RuntimeError("not the offline composer")
    for name, dst in (("fd", "/proc/self/fd"), ("stdin", "fd/0"), ("stdout", "fd/1"), ("stderr", "fd/2")):
        (Path("/dev") / name).symlink_to(dst)
    sys.path.insert(0, "/opt/aurora/tools/linux-installer")
    import linux_target
    import secondary
    from catalog import require
    config = json.loads(Path("/build.json").read_bytes())
    for driver in config["drivers"]:
        subprocess.run(["modprobe", "-q", driver], timeout=20)
    disks = {p.name for p in Path("/sys/block").iterdir() if not p.name.startswith(("ram", "loop"))}
    require(disks == {"vda", "vdb"} and all(p.name == "lo" for p in Path("/sys/class/net").iterdir()),
            "unexpected build devices")
    plan = config["plan"]
    for index, (node, kind, key) in enumerate((("vda", "ext4", "boot_uuid"), ("vdb", "btrfs", "root_uuid"))):
        path = Path("/sys/block") / node
        info = linux_target.attributes(Path("/dev") / node)
        require((path / "serial").read_text().strip() == f"AURORA-COMPOSE-{index}"
                and int((path / "ro").read_text()) == (1 - index)
                and int((path / "size").read_text()) * 512 == config["sizes"][index]
                and info["TYPE"] == kind and info["UUID"] == plan["source_ids"][key],
                "wrong Fedora build input")
    with (linux_target.mounted(Path("/dev/vda"), "ext4", "ro,noload") as boot,
          linux_target.mounted(Path("/dev/vdb"), "btrfs", "rw,subvol=root,compress=no") as root):
        require(any((boot / "loader/entries").glob("*.conf")), "missing Fedora boot entries")
        setup(root, secondary, boot, plan["stage2"])
        os.sync()
    print("AURORA_PICKER_IMAGES_READY", flush=True)


def setup(root, secondary, boot, stage):
    """Make additions only. Leave Plasma Setup, PAM, dracut, SEP policy and the OS identity intact."""
    from catalog import read, require
    child = secondary.child
    pending = child(root, "var/lib/aurora/firstboot/pending")
    require(pending.is_file() and not pending.stat().st_size and list(pending.parent.iterdir()) == [pending],
            "expected fresh Fedora first boot")
    for name in ("python3", "kdialog", "zenity", "pkexec", "fprintd-enroll", "fprintd-list",
                 "aurora-secboot", "aurora-sep-fde", "loginctl", "findmnt",
                 "sbsign", "sbverify", "ukify", "openssl"):
        path = root / "usr/bin" / name
        require(path.is_symlink() or (path.is_file() and path.stat().st_mode & 0o111), "missing setup dependency")
    for name in ("plasma-setup.service", "aurora-touchid-setup.service", "aurora-sep.service"):
        require(child(root, "usr/lib/systemd/system/" + name).is_file(), "missing Fedora service")
    for name in ("stage1/aura-secure-raw.bin", "stage1/aura-raw.bin", "tools/secboot_sign.py",
                 "tools/fill_stage1_config.py", "tools/macho_boot_object.py", "tools/enroll-stage1.sh"):
        require(child(root, "usr/share/aura/" + name).is_file(), "missing audit support")
    require(child(root, "usr/lib/systemd/boot/efi/linuxaa64.efi.stub").is_file(), "missing ARM64 UKI support")
    require(not (root / "etc/aurora/secondary").exists()
            and not (root / "etc/modprobe.d/90-aurora-secondary.conf").exists(),
            "cannot use a secondary installation")
    targets = {
        "usr/libexec/aurora/security-setup": ("setup.py", 0o755),
        "usr/libexec/aurora/check-protection": ("protection.py", 0o755),
        "etc/xdg/autostart/aurora-security.desktop": ("aurora-security.desktop", 0o644),
        "usr/share/applications/aurora-security.desktop": ("aurora-security.desktop", 0o644),
        "usr/share/polkit-1/actions/org.aurorasilicon.setup.policy": ("org.aurorasilicon.setup.policy", 0o644),
    }
    changed = []
    for target, (name, mode) in targets.items():
        path = child(root, target, parents=True)
        data = read(Path("/companion") / name, 64 * 1024)
        if target.startswith("etc/xdg/autostart/"):
            data = data.replace(b"/security-setup\n", b"/security-setup --automatic\n")
            require(data.count(b" --automatic\n") == 1, "invalid first-login launch entry")
        if name.endswith(".py"):
            compile(data, name, "exec")
        secondary.publish(path, data, mode=mode)
        changed.append(path)
    kernels = {}
    for file in boot.glob("vmlinuz-*"):
        kernel = child(boot, file.name)
        kernels[file.name.removeprefix("vmlinuz-")] = hashlib.sha256(read(kernel, 256 << 20)).hexdigest()
    require(kernels and len(stage) == 64, "missing owner audit inputs")
    inputs = child(root, "usr/libexec/aurora/security-inputs.json")
    secondary.publish(inputs, json.dumps(dict(kernels=kernels, stage2=stage)).encode("ascii"), mode=0o644)
    changed.append(inputs)
    contexts = child(root, "etc/selinux/targeted/contexts/files/file_contexts")
    run("setfiles", "-r", root, contexts, *changed)
    for path in changed:
        require(path.stat().st_uid == 0 and not path.stat().st_mode & 0o022
                and os.getxattr(path, "security.selinux"), "unverified installed setup file")


if __name__ == "__main__":
    if os.getpid() != 1 or os.geteuid() != 0:
        raise SystemExit("only for the Linux builder's disposable virt machine")
    try:
        prepare()
    except Exception as error:
        frames = traceback.extract_tb(error.__traceback__)
        last = next((f for f in reversed(frames) if f.name != "require"), frames[-1])
        print("AURORA_PICKER_FAILURE", type(error).__name__, Path(last.filename).name, last.lineno, flush=True)
    os.sync()
    ctypes.CDLL(None).reboot(0x4321FEDC)
