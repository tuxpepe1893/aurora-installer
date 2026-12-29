#!/usr/bin/python3 -I
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""PID 1 for this test's disposable virt disks only. Never part of installer media."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import traceback

if not __debug__ or os.getpid() != 1 or os.geteuid() != 0:
    raise SystemExit("synthetic PID 1 only")
os.environ.clear()
os.environ.update(PATH="/usr/bin:/usr/sbin", HOME="/root", TERM="vt100", LC_ALL="C",
                  CRYPTOGRAPHY_OPENSSL_NO_LEGACY="1")
os.umask(0o077)
sys.path.insert(0, "/opt/aurora/tools/linux-installer")
import live_init
from live_init import run
import linux_target as target
import recovery
import secondary
import security


def ram():
    for fs, path, opts in (("devtmpfs", "/dev", "nosuid"), ("proc", "/proc", "nosuid,nodev,noexec"),
                           ("sysfs", "/sys", "nosuid,nodev,noexec"), ("tmpfs", "/run", "nosuid,nodev"),
                           ("tmpfs", "/tmp", "nosuid,nodev")):
        run("mount", "-t", fs, "-o", opts, fs, path)
    command = Path("/proc/cmdline").read_text().split()
    stage, = (arg.split("=")[1] for arg in command if arg.startswith("aurora_guest_deploy="))
    assert stage in ("direct", "interrupted", "resume", "evidence", "seed", "signing")
    assert not any(p.name != "lo" for p in Path("/sys/class/net").iterdir())
    assert b"linux,dummy-virt" in Path("/sys/firmware/devicetree/base/compatible").read_bytes()
    for name in ("pts", "mapper", "shm"):
        (Path("/dev") / name).mkdir(exist_ok=True)
    run("mount", "-t", "devpts", "-o", "nosuid,noexec", "devpts", "/dev/pts")
    run("mount", "-t", "tmpfs", "-o", "nosuid,nodev", "tmpfs", "/dev/shm")
    for name, link in (("fd", "/proc/self/fd"), ("stdin", "fd/0"), ("stdout", "fd/1"), ("stderr", "fd/2")):
        (Path("/dev") / name).symlink_to(link)
    case = json.loads(Path("/case.json").read_bytes())
    for name in case["drivers"]:
        subprocess.run(["modprobe", "-q", name], stdin=subprocess.DEVNULL, timeout=15)
    readonly = stage in ("evidence", "signing")
    single = readonly or stage == "seed"
    for _ in range(60):
        if Path("/dev/vda7").exists() and (single or Path("/dev/vdb2").exists()):
            break
        time.sleep(.1)
    disks = {p.name for p in Path("/sys/block").iterdir() if not p.name.startswith(("ram", "loop"))}
    assert disks == ({"vda"} if single else {"vda", "vdb"})
    assert Path("/sys/block/vda/serial").read_text().strip() == "AURORA-KDE-TEST-A"
    assert Path("/sys/block/vda/ro").read_text().strip() == str(int(readonly))
    assert Path("/sys/block/vda/queue/logical_block_size").read_text().strip() == "4096"
    if not single:
        assert Path("/sys/block/vdb/serial").read_text().strip() == "AURORA-KDE-TEST-B"
        assert Path("/sys/block/vdb/ro").read_text().strip() == "1"
    return case, stage


def geometry(case, state):
    with open("/dev/vda", "rb") as disk:
        table = target.Disk(disk.fileno(), 4096).table()
    rows = target.row_map(table)
    assert case["gpt"] == [hashlib.sha256(raw).hexdigest() for raw in table["entries"][:7]]
    assert target.wd.kernel_parts("/dev/vda") == {
        str(r["number"]): (r["start"], r["end"] - r["start"]) for r in rows}
    if state == "seed" or case["picker"]:
        assert rows == case["rows"] and len(rows) == 7
    else:
        assert len(rows) == 10 and [p["number"] for p in rows[-4:]] == [8, 9, 10, 7]
        types = [target.STAGING] * 3 if state == "resume" else list(target.TYPES)
        assert [p["type"] for p in rows[-4:-1]] == types
    return rows


def primary(seed):
    """Check the original EFI files and canaries on Boot and both Btrfs members."""
    if seed:
        for number in (2, 4, 5, 6):
            assert not target.attributes(Path(f"/dev/vda{number}")).get("TYPE")
        run("mkfs.vfat", "-F", "32", "-i", "517D3B44", "-n", "TESTEFI", "/dev/vda4")
        run("mkfs.ext4", "-q", "-m", "0", "-O", "^has_journal", "-L", "TESTBOOT",
            "-E", "nodiscard", "/dev/vda5")
        run("mkfs.btrfs", "-q", "-K", "-d", "single", "-m", "dup", "-L", "TESTROOT",
            "/dev/vda6", "/dev/vda2")
    run("btrfs", "device", "scan", "/dev/vda6", "/dev/vda2")
    for fs, device in (("vfat", "/dev/vda4"), ("ext4", "/dev/vda5"), ("btrfs", "/dev/vda6")):
        files = {"fixture": b"original linux\n"}
        if fs == "vfat":
            files.update({"m1n1/boot.bin": b"synthetic stage 2",
                          "EFI/BOOT/BOOTAA64.EFI": b"synthetic loader",
                          "vendorfw/firmware.cpio": Path("/marker.cpio").read_bytes()})
        with target.mounted(Path(device), fs, "rw" if seed else "ro") as mount:
            if seed:
                for name, content in files.items():
                    path = mount / name
                    path.parent.mkdir(exist_ok=True, parents=True)
                    with path.open("xb") as out:
                        out.write(content)
            for name, content in files.items():
                assert (mount / name).read_bytes() == content
            if fs == "vfat":
                assert {str(p.relative_to(mount)) for p in mount.rglob("*") if p.is_file()} == set(files)
    assert target.attributes(Path("/dev/vda6"))["UUID"] == target.attributes(Path("/dev/vda2"))["UUID"]


def paired(container, facts, wd):
    # The role fixtures contain no Apple applications or owner records.
    # Keep real APFS reads and System Recovery checks, simulate paired files.
    roles = {volume.role: volume for volume in container.volumes()}
    assert set(roles) == {wd.apfs_ro.ROLE_SYSTEM, wd.apfs_ro.ROLE_DATA, wd.ROLE_PREBOOT, wd.ROLE_RECOVERY}
    for role in (wd.apfs_ro.ROLE_SYSTEM, wd.apfs_ro.ROLE_DATA):
        assert roles[role].group.lower() == facts["group"]
    return "owner-records-present"


def boot_files(esp, rows):
    """Read back both menu bindings and the catalog-derived 1TR checker."""
    assert (esp / "EFI/BOOT/BOOTAA64.EFI").is_file()
    assert (esp / "EFI/fedora/grubaa64.efi").is_file()
    base = esp / "aurora"
    assert (base / "secondary-recovery.txt").is_file()
    serial = target.attributes(Path("/dev/vda8"))["UUID"]
    assert (base / "secondary-grub.cfg").read_bytes() == secondary.menu_entry(8, serial)
    assert (base / "secondary-limine.conf").read_bytes() == secondary.limine_entry(rows[-4]["uuid"])
    native = base / "recovery"
    files = {str(path.relative_to(native)): path.read_bytes() for path in native.rglob("*") if path.is_file()}
    # This parses the actual CodeDirectory and certificate bag inside the guest.
    # Apple's physical codesign and Recovery owner checks remain outside this test.
    checker = (base / "check-recovery.sh").read_bytes()
    assert checker == recovery.verifier(files) and b"@AURORA_SIGNING_TEAM@" not in checker
    assert b"/usr/bin/codesign --verify" in checker
    print("PASS GUEST MENUS AND X509", flush=True)


def install(case, stage):
    # Only these four missing hardware facts are replaced. The real installer
    # performs the review, confirmation, image verification and disk writes.
    target.detect = lambda: dict(case["facts"])
    target.power_guard = lambda: None
    target.physical = lambda facts: Path("/dev/vda")
    recovery.paired_metadata = paired
    live_init.mount_source(case["media"])
    args = argparse.Namespace(action="plan", size_gib=48, source=live_init.MEDIA, manifest_sha256=case["pin"])
    result = target.command(args)
    assert result["installation"] == "fedora-kde" and result["size_mib"] == 48 * 1024
    assert result["resume"] is (stage == "resume")
    assert [p["number"] for p in result["partitions"]] == [8, 9, 10]
    assert result["recovery"]["owner_login"] == "untested"
    args.action = "install"
    args.plan_sha256 = result["plan_sha256"]
    print("READY SYNTHETIC PLAN " + args.plan_sha256[:12], flush=True)
    applied = target.command(args)
    assert stage != "interrupted" and applied["published"] and not applied["automatic_reboot"]
    assert applied["primary_boot_files"] == "unchanged" and applied["first_boot"] == "pending"
    run("umount", live_init.MEDIA)
    rows = geometry(case, "published")
    with target.mounted(Path("/dev/vda8"), "vfat", "ro") as esp:
        boot_files(esp, rows)
    with target.mounted(Path("/dev/vda10"), "btrfs", "ro,rescue=nologreplay,subvol=root") as root:
        for name, body in security.files().items():
            assert (root / name[1:]).read_bytes() == body
        for unit in security.STAGE2_MASKS:
            assert (root / "etc/systemd/system" / unit).read_bytes() == b""
        assert b"AURA_UPDATE_DISABLED=1" in (root / "etc/sysconfig/update-aura").read_bytes().splitlines()
        assert (root / "var/lib/aurora/firstboot/pending").is_file()
    primary(False)


def evidence(case, rows):
    """Read-only post-boot cross-check. Do not open the encrypted root."""
    esp_node, boot_node, root_node = [Path(f"/dev/vda{row['number']}") for row in rows[-4:-1]]
    root = target.attributes(root_node)
    assert root["TYPE"] == "crypto_LUKS" and root["PART_ENTRY_UUID"].lower() == rows[-2]["uuid"]
    with target.mounted(esp_node, "vfat", "ro") as esp:
        if case["picker"]:
            assert (esp / "vendorfw/firmware.cpio").read_bytes() == Path("/marker.cpio").read_bytes()
            assert (esp / "EFI/BOOT/BOOTAA64.EFI").is_file() and (esp / "m1n1/boot.bin").is_file()
            assert (esp / "EFI/fedora/grubaa64.efi").is_file()
            assert not (esp / "aurora/secondary-grub.cfg").exists()
            assert b"encrypt=1" in (esp / "omarchy/install.conf").read_bytes().splitlines()
        else:
            boot_files(esp, rows)
        ids = dict(line.split("=", 1) for line in (esp / "aurora/install-ids").read_text().splitlines())
        assert ids["boot_partuuid"] == rows[-3]["uuid"] and ids["root_partuuid"] == rows[-2]["uuid"]
        assert ids["esp_serial"] == target.attributes(esp_node)["UUID"]
    with target.mounted(boot_node, "ext4", "ro,noload") as boot:
        state = (boot / "omarchy/encrypt.state").read_text()
        fields = dict(line.split("=", 1) for line in state.splitlines())
        phase = "finished" if case["rekey"] else "configured"
        assert fields == {"format": "1", "phase": phase, "partition": rows[-2]["uuid"],
                          "luks_uuid": root["UUID"]}
        if case["rekey"]:
            assert not os.path.lexists(boot / "omarchy/luks-key")
            # Only the replacement slots should remain. No raw header or keys
            # are ever sent to the host or exposed on the console.
            metadata = subprocess.check_output(["cryptsetup", "luksDump", "--dump-json-metadata", root_node])
            slots = json.loads(metadata)["keyslots"]
            assert len(slots) == 2 and "1" in slots and "0" not in slots
        assert ids["boot_uuid"] == target.attributes(boot_node)["UUID"]
        assert (boot / ("grub2/aurora-boot-" + ids["boot_uuid"])).is_file()
        entry, = (boot / "loader/entries").glob("*.conf")
        options, = (line.split()[1:] for line in entry.read_text().splitlines() if line.startswith("options "))
        assert options.count("root=UUID=" + ids["root_uuid"]) == 1
        if case["picker"]:
            assert not set(options) & set(security.KERNEL_ARGS)
            assert not any(a.startswith(("aurora.vendorfw=", "apple_sep.os_uuid_")) for a in options)
            print("PASS GUEST PRIMARY EFI", flush=True)
        else:
            for arg in (*security.KERNEL_ARGS, "aurora.vendorfw=sha256:" + case["vendor"]):
                assert options.count(arg) == 1


def signing(rows):
    """Run the shipping signer with test keys only in disposable RAM. Disk is read-only."""
    assert [r["number"] for r in rows[3:6]] == [4, 5, 6]
    assert Path("/sys/block/vda/ro").read_text().strip() == "1"
    root = Path("/tmp/fedora")
    root.mkdir()
    run("mount", "-i", "-t", "btrfs", "-o", "ro,rescue=nologreplay,subvol=root", "/dev/vda6", root)
    run("mount", "-t", "ext4", "-o", "ro,noload", "/dev/vda5", root / "boot")
    run("mount", "-t", "vfat", "-o", "ro", "/dev/vda4", root / "boot/efi")
    links = Path("/dev/disk/by-partuuid")
    links.mkdir(parents=True, exist_ok=True)
    (links / rows[3]["uuid"]).symlink_to("/dev/vda4")
    for name in ("proc", "dev"):
        run("mount", "--bind", "/" + name, root / name)
    for name in ("run", "sys", "tmp", "var/lib/aurora"):
        run("mount", "-t", "tmpfs", "-o", "size=3G,nosuid,nodev", "tmpfs", root / name)
    dt = root / "sys/firmware/devicetree/base"
    (dt / "chosen").mkdir(parents=True)
    (dt / "compatible").write_bytes(b"apple,j313\0apple,t8103\0")
    (dt / "chosen/aurora,efi-system-partition").write_bytes(rows[3]["uuid"].encode() + b"\0")
    (root / "var/lib/aurora/firstboot").mkdir()
    (root / "tmp/signing.py").write_bytes(Path("/picker_signing.py").read_bytes())
    pid = os.fork()
    if pid == 0:
        os.chroot(root)
        os.chdir("/")
        os.execv("/usr/bin/python3", ["python3", "-IB", "/tmp/signing.py"])
    assert os.waitpid(pid, 0) == (pid, 0)
    print("PASS GUEST INACTIVE SIGNED COPIES", flush=True)


def main():
    case, stage = ram()
    seed = stage in ("direct", "interrupted", "seed")
    rows = geometry(case, "seed" if seed else stage)
    if not case["picker"]:
        primary(seed)
    else:
        assert stage in ("evidence", "signing")
    if stage == "signing":
        assert case["picker"]
        signing(rows)
    elif stage == "evidence":
        evidence(case, rows)
    elif stage != "seed":
        if stage == "resume":
            assert target.attributes(Path("/dev/vda9"))["TYPE"] == "ext4"
        install(case, stage)
    os.sync()
    print("PASS GUEST " + stage, flush=True)


try:
    main()
except BaseException as error:
    stack = traceback.extract_tb(error.__traceback__)
    site = next((frame for frame in reversed(stack) if frame.filename == __file__), stack[-1])
    print(f"STOP GUEST {Path(site.filename).name}:{site.lineno}", flush=True)
time.sleep(180)
