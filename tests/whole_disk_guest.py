# SPDX-License-Identifier: MIT
"""Run the whole-disk migration on synthetic media inside guest-test.sh only."""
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
    return wd.cmd_initramfs(SimpleNamespace(
        chosen="/run/chosen", esp_part=disk + "p3", root_part=disk + "p5",
        disk=disk, run_dir="/run/guest-disk", dry_run=False, yes=True))


def parts(disk):
    return [{k: v for k, v in p.items() if k != "node"} for p in wd.read_gpt(disk)["parts"]]


def unlock(node):
    wd.run(["cryptsetup", "open", "--key-file", KEY, node, MAPPER])
    return CRYPT


def main():
    if (os.getppid() != 1 or not __debug__ or
            "aurora_guest_test=1" not in Path("/proc/cmdline").read_text().split() or
            any(not re.fullmatch("(loop|ram)[0-9]+", dev.name) for dev in Path("/sys/block").iterdir()) or
            wd.run(["findmnt", "-nro", "FSTYPE", "/tmp"]).strip() != "tmpfs"):
        raise SystemExit("Run inside the diskless test guest only")
    assert not wd.REMOVE_MACOS_ENABLED
    try:
        wd.require_enabled()
    except wd.Refusal:
        pass
    else:
        raise AssertionError("Remove macOS must be disabled")
    scenario(encrypted=False)
    scenario(encrypted=True)


def interrupt_at_esp(disk, image):
    child = os.fork()
    if child == 0:
        os.environ[wd.TEST_STOP] = "table-esp"
        migration(disk)
        os._exit(1)
    _, status = os.waitpid(child, 0)
    assert os.waitstatus_to_exitcode(status) == -signal.SIGKILL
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


def create_image(image, encrypted):
    with open(image, "xb") as f:
        f.truncate(1800 << 20)
    disk = attach(image)
    Path("/mnt").mkdir(exist_ok=True)
    wd.run(["sfdisk", "--quiet", disk], input=Path("whole_disk_guest.sfdisk").read_text())
    wd.run(["udevadm", "settle"])
    gpt = wd.read_gpt(disk)
    assert gpt["sector"] == 4096
    original = parts(disk)
    isc, stub, esp, boot, root, recovery = gpt["parts"]
    wd.run(["mkfs.vfat", "-F", "16", esp["node"]])
    dev = root["node"]
    if encrypted:
        # Public test material for a throwaway synthetic root.
        Path(KEY).write_bytes(b"aurora-guest-only")
        wd.run(["cryptsetup", "luksFormat", "--batch-mode", "--type", "luks2", "--pbkdf", "pbkdf2",
                "--pbkdf-force-iterations", "10000", "--key-file", KEY, dev])
        dev = unlock(dev)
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
    chosen = Path("/run/chosen")
    chosen.mkdir(exist_ok=True)
    for name, value in (("aurora,efi-system-partition", esp["uuid"]),
                        ("apfs-preboot-uuid", fx.STUB_GROUP)):
        (chosen / name).write_bytes(value.encode() + b"\0")
    lo = isc["start"] + isc["size"]
    record = dict(schema=1, phase="removed", removedPartitionUUID=str(uuid.uuid4()),
                  espUUID=esp["uuid"], installationStoreUUID=stub["uuid"],
                  removedContainerUUID=str(uuid.uuid4()), removedOffset=lo, removedSize=stub["start"] - lo,
                  freeOffset=lo, freeSize=stub["start"] - lo)
    return disk, original, record


def scenario(encrypted):
    image = "/tmp/synthetic.img"
    disk, original, record = create_image(image, encrypted)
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


def check_result(disk, original, final, encrypted):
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
        assert btrfs_size(dev) == original[4]["size"] - offset
    wd.run(["mount", "-t", "btrfs", dev, "/mnt"])
    assert Path("/mnt/sentinel").read_text() == "aurora-root-sentinel\n"
    if encrypted:
        with wd.esp_mounted(esp["node"], "/run/test", write=True) as where:
            pending = Path(where) / wd.LUKS_GROW
            assert pending.exists()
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
    case = "LUKS2 after unlock" if encrypted else "interrupted ESP switch and resume"
    print(f"PASS guest: {case}, Btrfs grew to {size} bytes, sentinels intact")


if __name__ == "__main__":
    main()
