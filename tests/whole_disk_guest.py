# SPDX-License-Identifier: MIT
"""Run the whole-disk migration on synthetic media inside guest-test.sh only."""
import hashlib
import json
import os
from pathlib import Path
import re
import signal
from types import SimpleNamespace
import uuid

import aurora_whole_disk as wd
import whole_disk_fixtures as fx

KEY = "/run/disposable.key"
MAPPER = "aurora-guest"
CRYPT = "/dev/mapper/" + MAPPER


def attach(image):
    disk = wd.run(["losetup", "--find", "--show", "--sector-size", "4096", "--partscan", image]).strip()
    assert re.fullmatch(r"/dev/loop\d+", disk)
    wd.run(["udevadm", "settle"])
    return disk


def migration(disk):
    # Exercise the firmware-selected ESP and root lookup on the fixture disk.
    return wd.cmd_initramfs(SimpleNamespace(
        chosen="/run/chosen", esp_part=None, root_part=None,
        disk=disk, run_dir="/run/guest-disk", dry_run=False, yes=True))


def parts(disk):
    return [{k: v for k, v in p.items() if k != "node"} for p in wd.read_gpt(disk)["parts"]]


def fixture_key():
    # Public test material for the synthetic root. Guest RAM is lost on reset.
    Path(KEY).write_bytes(b"aurora-guest-only")


def unlock(node):
    wd.run(["cryptsetup", "open", "--key-file", KEY, node, MAPPER])
    return CRYPT


def main():
    cmdline = Path("/proc/cmdline").read_text().split()
    if (os.getppid() != 1 or not __debug__ or "aurora_guest_test=1" not in cmdline or
            wd.run(["findmnt", "-nro", "FSTYPE", "/tmp"]).strip() != "tmpfs"):
        raise SystemExit("Run inside the isolated test guest only")
    phase, = [arg.split("=", 1)[1] for arg in cmdline if arg.startswith("aurora_guest_phase=")]
    disks = {dev.name for dev in Path("/sys/block").iterdir()
             if not re.fullmatch("(loop|ram)[0-9]+", dev.name)}
    if disks != (set() if phase == "loop" else {"vda"}):
        raise SystemExit("Unexpected devices in the guest")
    if any(link.name != "lo" for link in Path("/sys/class/net").iterdir()):
        raise SystemExit("Unexpected network device in the guest")
    assert not wd.REMOVE_MACOS_ENABLED
    try:
        wd.require_enabled()
    except wd.Refusal:
        pass
    else:
        raise AssertionError("Remove macOS must be disabled")
    Path("/mnt").mkdir(exist_ok=True)
    if phase == "loop":
        scenario(encrypted=False)
        scenario(encrypted=True)
        encrypted_copy_space()
    else:
        restart(phase, cmdline)


def interrupt(disk, point):
    child = os.fork()
    if child == 0:
        os.environ[wd.TEST_STOP] = point
        migration(disk)
        os._exit(1)
    _, status = os.waitpid(child, 0)
    assert os.waitstatus_to_exitcode(status) == -signal.SIGKILL


def interrupt_at_esp(disk, image):
    interrupt(disk, "table-esp")
    wd.run(["losetup", "-d", disk])
    wd.run(["udevadm", "settle"])
    disk = attach(image)
    now = wd.read_gpt(disk)["parts"]
    assert now[2]["start"] == 33 << 20 and now[3]["start"] != 97 << 20
    with wd.esp_mounted(now[2]["node"], "/run/test") as where:
        done = json.loads((Path(where) / wd.DONE).read_text())
        assert done["pendingESP"]["uuid"] == now[2]["uuid"]
    return disk


def btrfs_size(dev):
    sb = wd.run(["btrfs", "inspect-internal", "dump-super", dev])
    return int(re.search(r"^total_bytes\s+(\d+)$", sb, re.MULTILINE)[1])


def format_encrypted(dev):
    fixture_key()
    wd.run(["cryptsetup", "luksFormat", "--batch-mode", "--type", "luks2", "--pbkdf", "pbkdf2",
            "--pbkdf-force-iterations", "10000", "--key-file", KEY, dev])
    return unlock(dev)


def encrypted_copy_space():
    """Test the userland shrink on a disposable encrypted 4K loop partition."""
    image = "/tmp/shrink.img"
    with open(image, "xb") as f:
        f.truncate(4 << 30)
    disk = attach(image)
    wd.run(["sfdisk", "--quiet", disk], input="label: gpt\nstart=256, size=786432, type=linux\n")
    wd.run(["udevadm", "settle"])
    original = parts(disk)
    root, = wd.read_gpt(disk)["parts"]
    assert root["size"] == 3 << 30
    dev = format_encrypted(root["node"])
    wd.run(["mkfs.btrfs", "-q", "-K", dev])
    wd.run(["mount", "-t", "btrfs", dev, "/mnt"])
    Path("/mnt/sentinel").write_text("shrink test\n")
    crypt = wd.root_crypt("/mnt")
    devices = wd.btrfs_devs("/mnt")
    minimum = wd.align_up(crypt["offset"] + devices[0]["used"] + wd.MIN_CLAIM)
    wd.crypt_copy_space(crypt, root, minimum, devices)
    try:
        wd.crypt_copy_space(crypt, root, minimum - 4096, devices)
    except wd.Refusal as error:
        assert "Allocation exceeds" in str(error)
    else:
        raise AssertionError("accepted undersized copy space")
    hole = 2 << 30
    target = wd.crypt_fs_room(crypt, hole)
    assert devices[0]["size"] > target
    notes = []
    assert wd.crypt_prepare(SimpleNamespace(root="/mnt"), dict(old=root, size=hole), crypt,
                            lambda phase, **kw: notes.append((phase, kw))) == 0
    assert notes == [("root-shrinking", {"shrinkTo": target}), ("root-shrunk", {})]
    wd.run(["umount", "/mnt"])
    wd.run(["cryptsetup", "close", MAPPER])
    assert parts(disk) == original
    dev = unlock(root["node"])
    assert btrfs_size(dev) == target
    wd.run(["mount", "-t", "btrfs", "-o", "ro", dev, "/mnt"])
    assert Path("/mnt/sentinel").read_text() == "shrink test\n"
    wd.run(["umount", "/mnt"])
    wd.run(["cryptsetup", "close", MAPPER])
    wd.run(["losetup", "-d", disk])
    os.unlink(image)
    print("PASS guest: encrypted copy space, shrink and reopen with unchanged GPT")


def populate(disk, encrypted, shrink=False):
    fixture = "whole_disk_guest_shrink.sfdisk" if shrink else "whole_disk_guest.sfdisk"
    wd.run(["sfdisk", "--quiet", disk], input=Path(fixture).read_text())
    wd.run(["udevadm", "settle"])
    gpt = wd.read_gpt(disk)
    assert gpt["sector"] == 4096
    original = parts(disk)
    isc, stub, esp, boot, root, recovery = gpt["parts"]
    # One 4 KiB sector per cluster leaves room for FAT16 on the small test ESP.
    wd.run(["mkfs.vfat", "-F", "16", "-s", "1", esp["node"]])
    dev = root["node"]
    if encrypted:
        dev = format_encrypted(dev)
    wd.run(["mkfs.btrfs", "-q", "-K", dev])
    wd.run(["mount", "-t", "btrfs", dev, "/mnt"])
    Path("/mnt/sentinel").write_text("aurora-root-sentinel\n")
    wd.run(["umount", "/mnt"])
    if encrypted:
        wd.run(["cryptsetup", "close", MAPPER])
    with open(stub["node"], "wb") as f:
        f.write(fx.container(fx.STUB_VOLUMES))
    for part in (isc, boot, recovery):
        with open(part["node"], "wb") as f:
            f.write((part["name"] + "\n").encode())
    set_chosen(esp["uuid"])
    lo = isc["start"] + isc["size"]
    record = dict(schema=1, phase="removed", removedPartitionUUID=str(uuid.uuid4()),
                  espUUID=esp["uuid"], installationStoreUUID=stub["uuid"],
                  removedContainerUUID=str(uuid.uuid4()), removedOffset=lo, removedSize=stub["start"] - lo,
                  freeOffset=lo, freeSize=stub["start"] - lo)
    return original, record


def set_chosen(esp_uuid):
    chosen = Path("/run/chosen")
    chosen.mkdir(exist_ok=True)
    for name, value in (("aurora,efi-system-partition", esp_uuid),
                        ("apfs-preboot-uuid", fx.STUB_GROUP)):
        (chosen / name).write_bytes(value.encode() + b"\0")


def scenario(encrypted):
    image = "/tmp/synthetic.img"
    with open(image, "xb") as f:
        f.truncate(1800 << 20)
    disk = attach(image)
    original, record = populate(disk, encrypted)
    esp = disk + "p3"
    if not encrypted:
        with wd.esp_mounted(esp, "/run/test", write=True) as where:
            marker = Path(where) / wd.RECORD
            wd.write_atomic(str(marker), dict(record, boot_mode="dual_boot", one_shot_initramfs=False))
            dual = marker.read_bytes()
        assert migration(disk) == 0
        assert parts(disk) == original
        with wd.esp_mounted(esp, "/run/test") as where:
            assert (Path(where) / wd.RECORD).read_bytes() == dual and not (Path(where) / wd.DONE).exists()
        print("PASS guest: dual-boot marker and GPT unchanged")

    with wd.esp_mounted(esp, "/run/test", write=True) as where:
        wd.write_atomic(str(Path(where) / wd.RECORD), dict(
            record, boot_mode="single_boot", one_shot_initramfs=True))
    if not encrypted:
        # Stop between writing the ESP GPT entry and refreshing kernel geometry.
        # Reattaching the image reparses the table without changing the bytes.
        disk = interrupt_at_esp(disk, image)
    assert migration(disk) == 0
    final = parts(disk)
    assert migration(disk) == 0 and parts(disk) == final

    check_result(disk, original, final, encrypted)
    wd.run(["losetup", "-d", disk])
    wd.run(["udevadm", "settle"])
    os.unlink(image)


def restart(phase, cmdline):
    """Only the synthetic virtio disk persists across guest resets."""
    disk = "/dev/vda"
    encrypted = "aurora_guest_luks=1" in cmdline
    shrink = "aurora_guest_shrink=1" in cmdline
    cuts = "aurora_guest_cuts=1" in cmdline
    assert not cuts or shrink
    if shrink:
        assert encrypted and (phase in ("prepare", "copy", "finish") or (cuts and phase == "switch"))
        assert len(Path("/proc/swaps").read_text().splitlines()) == 1
        assert wd.TEST_NO_RESTART not in os.environ and wd.TEST_STOP not in os.environ
    else:
        assert phase in ("esp", "root", "finish") or (encrypted and phase in ("defer", "grow"))
    assert not Path(CRYPT).exists()
    assert Path("/sys/block/vda/serial").read_text().strip() == "aurora-fixture"
    image_size = (4096 if shrink else 1800) << 20
    assert wd.run(["blockdev", "--getsize64", disk]).strip() == str(image_size)
    for option in ("--getss", "--getpbsz"):
        assert wd.run(["blockdev", option, disk]).strip() == "4096"
    if phase in ("esp", "prepare"):
        # Require a new marked image before partitioning, never a pre-existing GPT.
        with open(disk, "rb") as source:
            assert source.read(8192) == b"aurora-guest-fixture".ljust(8192, b"\0")
        original, record = populate(disk, encrypted, shrink)
        with open(disk + "2", "rb") as source:
            stub = hashlib.sha256(source.read(original[1]["size"])).hexdigest()
        reference = {"parts": original, "stub": stub}
        if encrypted:
            reference["luks"] = wd.run(["cryptsetup", "luksUUID", disk + "5"]).strip()
            assert reference["luks"] and not Path(CRYPT).exists()
        baseline = json.dumps(reference, sort_keys=True).encode()
        with wd.esp_mounted(disk + "3", "/run/test", write=True) as where:
            (Path(where) / "fixture.json").write_bytes(baseline)
            wd.write_atomic(str(Path(where) / wd.RECORD), dict(
                record, boot_mode="single_boot", one_shot_initramfs=True))
        print("FIXTURE", hashlib.sha256(baseline).hexdigest())
        if shrink:
            assert migration(disk) == 0 and parts(disk) == original
            with wd.esp_mounted(disk + "3", "/run/test") as where:
                handoff = wd.read_record(str(Path(where) / wd.RECORD))
                assert handoff["initramfsFallback"] == "root-too-large"
                assert not handoff["one_shot_initramfs"] and not (Path(where) / wd.DONE).exists()
            shrink_restart(disk, phase, reference, cuts)
            return
        interrupt(disk, "table-esp")
        print("PASS guest: stopped after ESP switch")
        return

    current = wd.read_gpt(disk)["parts"]
    if shrink:
        with wd.esp_mounted(current[2]["node"], "/run/test") as where:
            baseline = (Path(where) / "fixture.json").read_bytes()
            assert "aurora_fixture=" + hashlib.sha256(baseline).hexdigest() in cmdline
        shrink_restart(disk, phase, json.loads(baseline), cuts)
        return
    with wd.esp_mounted(current[2]["node"], "/run/test") as where:
        baseline = (Path(where) / "fixture.json").read_bytes()
        assert "aurora_fixture=" + hashlib.sha256(baseline).hexdigest() in cmdline
        reference = json.loads(baseline)
        original = reference["parts"]
        done = json.loads((Path(where) / wd.DONE).read_text())
        assert done["rootFormat"] == ("crypto_LUKS" if encrypted else "btrfs")
        if encrypted and phase in ("grow", "finish"):
            assert not (Path(where) / wd.RECORD).exists() and done["phase"] == "claimed"
            assert done["claimedPartitionUUID"] == original[4]["uuid"]
        else:
            assert (Path(where) / wd.RECORD).is_file() and done["phase"] == "moving"
            assert not (Path(where) / wd.LUKS_GROW).exists()
    set_chosen(original[2]["uuid"])
    assert current[2]["uuid"] == original[2]["uuid"] and current[2]["start"] == 33 << 20
    for part in current:
        wd.require_geometry(disk, part)
    with open(current[1]["node"], "rb") as source:
        assert hashlib.sha256(source.read(current[1]["size"])).hexdigest() == reference["stub"]
    if encrypted:
        assert wd.run(["cryptsetup", "luksUUID", current[4]["node"]]).strip() == reference["luks"]
        if phase in ("grow", "finish"):
            # A fresh initramfs must leave the completed outer move alone.
            final = parts(disk)
            assert migration(disk) == 0 and parts(disk) == final
            assert not Path(CRYPT).exists()
            fixture_key()
            check_result(disk, original, final, encrypted=True, grown=(phase == "finish"))
            if phase == "grow":
                print("PASS guest: grew LUKS2 root after restart and unlock")
            else:
                print("PASS guest: LUKS2 growth survived restart, repeat claim was a no-op")
            return
    if phase == "root":
        assert done["pendingESP"]["uuid"] == original[2]["uuid"]
        assert current[4]["start"] == original[4]["start"]
        interrupt(disk, "table-root")
        print("PASS guest: resumed ESP and stopped after root switch")
        return

    assert "pendingESP" not in done and done["pendingVerify"]["key"] == "root"
    assert done["pendingVerify"]["uuid"] == original[4]["uuid"]
    assert current[4]["start"] == 113 << 20
    assert migration(disk) == 0
    final = parts(disk)
    assert migration(disk) == 0 and parts(disk) == final
    if encrypted:
        # Reboot before unlock to prove the deferred request survives without
        # an open mapping, a running service or any of this boot's RAM.
        assert phase == "defer" and not Path(CRYPT).exists()
        with wd.esp_mounted(current[2]["node"], "/run/test") as where:
            assert not (Path(where) / wd.RECORD).exists()
            pending = json.loads((Path(where) / wd.LUKS_GROW).read_text())
            assert pending == {"rootUUID": original[4]["uuid"]}
            done = json.loads((Path(where) / wd.DONE).read_text())
            assert done["phase"] == "claimed" and done["rootFormat"] == "crypto_LUKS"
        print("PASS guest: closed LUKS2 root has a pending grow request")
    else:
        check_result(disk, original, final, encrypted=False)
        print("PASS guest: root resumed after second restart")


def interrupt_shrink(args, point):
    """Kill only the guest migration process, then let guest init reboot."""
    child = os.fork()
    if child == 0:
        os.environ[wd.TEST_STOP] = point
        if point == "before-root-shrunk":
            # The resize and size checks must succeed. Stop just before the
            # completion record, leaving root-shrinking durable on the ESP.
            write = wd.write_atomic

            def stop_before_record(path, obj):
                if Path(path) == Path(args.esp) / wd.DONE and obj.get("phase") == "root-shrunk":
                    wd.test_stop("before-root-shrunk")
                write(path, obj)

            wd.write_atomic = stop_before_record
            wd.cmd_claim(args)
        else:
            wd.cmd_move(args)
        os._exit(1)
    _, status = os.waitpid(child, 0)
    assert os.waitstatus_to_exitcode(status) == -signal.SIGKILL
    print(f"PASS guest: interrupted at {point}", flush=True)


def shrink_restart(disk, phase, reference, cuts):
    """Start with a gap too small for the partition. Use the actual userland
    move, shrink, mandatory restart under freeze and final one-root claim."""
    original = reference["parts"]
    expected = [dict(p) for p in original]
    for part, start in zip(expected[1:4], (17, 33, 97)):
        part["start"] = start << 20
    target = 113 << 20
    gap = original[4]["start"] - target
    assert gap == 1280 << 20 and original[4]["size"] == 2 << 30
    if phase == "finish":
        expected[4].update(start=target, size=original[4]["size"] + gap)
    assert parts(disk) == (original if phase == "prepare" else expected)
    isc, stub, esp, boot, root, recovery = wd.read_gpt(disk)["parts"]
    for part in (isc, stub, esp, boot, root, recovery):
        wd.require_geometry(disk, part)
    for part in (isc, boot, recovery):
        with open(part["node"], "rb") as f:
            assert f.readline() == (part["name"] + "\n").encode()
    with open(stub["node"], "rb") as f:
        assert hashlib.sha256(f.read(stub["size"])).hexdigest() == reference["stub"]
    assert wd.run(["cryptsetup", "luksUUID", root["node"]]).strip() == reference["luks"]
    set_chosen(esp["uuid"])
    args = SimpleNamespace(chosen="/run/chosen", disk=disk, root="/mnt", run_dir="/run/test",
                           dry_run=False, reboot_on_stale=True, grow_luks=False, yes=True)
    if phase != "prepare":
        with wd.esp_mounted(esp["node"], args.run_dir) as where:
            done = wd.read_record(str(Path(where) / wd.DONE))
            assert (Path(where) / wd.RECORD).exists()
            assert not (Path(where) / wd.LUKS_GROW).exists()
        if phase == "copy":
            assert done["phase"] == ("root-shrinking" if cuts else "root-shrunk")
        elif cuts:
            # The GPT identifies the live copy even when both ciphertexts
            # match and the mover died before recording its digest.
            assert done["phase"] == "moving-root"
            assert "rootCopied" not in done and "rootSha256" not in done
            raw = wd.Direct(disk)
            try:
                assert raw.sha256(target, gap) == raw.sha256(original[4]["start"], gap)
            finally:
                raw.close()
        else:
            assert done["phase"] == "moved-root" and done["rootCopied"] == gap
            # Check the copied ciphertext before unlocking or writing to it.
            raw = wd.Direct(disk)
            try:
                assert raw.sha256(target, gap) == done["rootSha256"]
            finally:
                raw.close()
    fixture_key()
    dev = unlock(root["node"])
    wd.run(["mount", "-t", "btrfs", dev, "/mnt"])
    crypt = wd.root_crypt("/mnt")
    room = wd.crypt_fs_room(crypt, gap)
    sentinel = Path("/mnt/sentinel")
    assert sentinel.read_text() == "aurora-root-sentinel\n"
    if phase == "prepare":
        assert wd.btrfs_devs("/mnt")[0]["size"] > room
        assert wd.cmd_move(args) == 0 and parts(disk) == expected
        # The too-large copy must have thawed the original filesystem.
        Path("/mnt/after-thaw").write_text("userland-copy\n")
    else:
        assert wd.btrfs_devs("/mnt")[0]["size"] == room == done["shrinkTo"]
        assert Path("/mnt/after-thaw").read_text() == "userland-copy\n"
        if cuts:
            marker = Path("/mnt/after-copy-cut")
            if phase == "copy":
                return interrupt_shrink(args, "copied-root")
            if phase == "switch":
                # Make the old live root differ from the uncommitted copy.
                # The next move must copy it again before switching the GPT.
                assert not marker.exists()
                marker.write_text("recopy\n")
                return interrupt_shrink(args, "table-root")
            assert marker.read_text() == "recopy\n"
        if phase == "copy":
            print("PASS guest: reopened shrunken LUKS2 root", flush=True)
            wd.cmd_move(args)
            raise AssertionError("the frozen copy did not restart the guest")
    with wd.esp_mounted(esp["node"], args.run_dir, write=True) as where:
        args.esp = where
        if cuts and phase == "prepare":
            return interrupt_shrink(args, "before-root-shrunk")
        assert wd.cmd_claim(args) == 0
        done = wd.read_record(str(Path(where) / wd.DONE))
        if phase == "prepare":
            assert done["phase"] == "root-shrunk" and done["shrinkTo"] == room
        else:
            assert done["phase"] == "claimed" and done["layout"] == "one-root"
            assert done["claimedPartitionUUID"] == root["uuid"] and done["claimedSize"] == gap
            assert not (Path(where) / wd.RECORD).exists()
            assert wd.cmd_claim(args) == 0 and parts(disk) == expected
    assert sentinel.read_text() == "aurora-root-sentinel\n"
    wd.run(["umount", "/mnt"])
    assert btrfs_size(dev) == (room if phase == "prepare" else root["size"] - crypt["offset"])
    wd.run(["cryptsetup", "close", MAPPER])
    if phase == "prepare":
        print("PASS guest: oversized root handed off and shrunk")
    else:
        print("PASS guest: frozen encrypted copy verified after restart, grew one root")


def check_result(disk, original, final, encrypted, grown=False):
    root = original[4]
    expected = [dict(p) for p in original]
    for p, start in zip(expected[1:5], (17, 33, 97, 113)):
        p["start"] = start << 20
    expected[4]["size"] = root["start"] + root["size"] - expected[4]["start"]
    assert final == expected
    isc, _, esp, boot, root, recovery = wd.read_gpt(disk)["parts"]
    for p in (isc, boot, recovery):
        with open(p["node"], "rb") as f:
            assert f.readline() == (p["name"] + "\n").encode()
    dev = root["node"]
    room = root["size"]
    if encrypted:
        header = json.loads(wd.run(["cryptsetup", "luksDump", "--dump-json-metadata", dev]))
        offset = int(header["segments"]["0"]["offset"])
        room -= offset
        dev = unlock(dev)
        assert int(wd.run(["blockdev", "--getsize64", dev])) == room
        before = btrfs_size(dev)
        assert before == (room if grown else original[4]["size"] - offset)
        print(f"Unlocked LUKS2 Btrfs before claim: {before} of {room} bytes")
    wd.run(["mount", "-t", "btrfs", dev, "/mnt"])
    assert Path("/mnt/sentinel").read_text() == "aurora-root-sentinel\n"
    if encrypted:
        with wd.esp_mounted(esp["node"], "/run/test", write=True) as where:
            pending = Path(where) / wd.LUKS_GROW
            if grown:
                assert not pending.exists()
            else:
                assert json.loads(pending.read_text()) == {"rootUUID": root["uuid"]}
            args = SimpleNamespace(chosen="/run/chosen", disk=disk, esp=where, grow_luks=True,
                                   root="/mnt", dry_run=False, yes=True)
            assert wd.cmd_claim(args) == 0
            assert not pending.exists()
        assert Path("/mnt/sentinel").read_text() == "aurora-root-sentinel\n"
    wd.run(["umount", "/mnt"])
    size = btrfs_size(dev)
    assert size == room
    if encrypted:
        wd.run(["cryptsetup", "close", MAPPER])
    with wd.esp_mounted(esp["node"], "/run/test") as where:
        assert not (Path(where) / wd.RECORD).exists()
        done = json.loads((Path(where) / wd.DONE).read_text())
        assert (done["phase"], done["claimedPartitionUUID"]) == ("claimed", root["uuid"])
    if grown:
        print(f"PASS guest: previously grown LUKS2 Btrfs still has {size} bytes, sentinels intact")
        return
    case = "LUKS2 after unlock" if encrypted else "interrupted ESP switch and resume"
    print(f"PASS guest: {case}, Btrfs grew to {size} bytes, sentinels intact")


if __name__ == "__main__":
    main()
