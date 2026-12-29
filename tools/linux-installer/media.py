# SPDX-License-Identifier: MIT
"""Build a private Linux installer disk image. Writing a USB is a separate command."""
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import uuid

import catalog
from catalog import MIB, Refusal, require

MANIFEST = "aurora-media.json"
VENDOR = ("vendorfw/firmware.cpio", "vendorfw/firmware.tar", "vendorfw/manifest.txt",
          "vendorfw/u-boot/asmedia/asm2214a-apple.bin")
ESP = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
LINUX = "0fc63daf-8483-4772-8e79-3d69d8477de4"
PICKER_TYPE = "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7"
PICKER_NAME = "Install Aurora Fedora"
PICKER_LABEL = "AURORA_KDE"
CHUNK = 4 * MIB
ENV = {"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LANG": "C", "LC_ALL": "C",
       "MTOOLSRC": "/dev/null", "HOME": "/nonexistent"}


def run(*args, **kwargs):
    result = subprocess.run(args, env=ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            check=False, **kwargs)
    if result.returncode:
        error = result.stderr.decode(errors="replace").strip()[:400]
        raise Refusal(f"{args[0]} failed ({result.returncode}) {error}")
    return result.stdout


def hash_stream(f):
    return hashlib.file_digest(f, "sha256").hexdigest()


def file_hash(path, limit=24 * catalog.GIB):
    with catalog.regular(path, limit) as source:
        return hash_stream(source)


def encoded(doc):
    return (json.dumps(doc, sort_keys=True, separators=(",", ":")) + "\n").encode()


def bind(source, board, profile, channel, fw, receipt):
    """Seal the offline selection. The UKI carries a digest of this exact document."""
    import firmware
    firmware.validate_selection(fw)
    require(fw.board == board, "cross-machine firmware")
    hashes = {p: file_hash(source / p, 512 * MIB) for p in VENDOR}
    require(isinstance(receipt, dict) and receipt.get("board") == board
            and receipt.get("version") == fw.version and receipt.get("build") == fw.build
            and receipt.get("source") == "apple-ipsw"
            and receipt.get("sha256") == {p.removeprefix("vendorfw/"): h for p, h in hashes.items()}
            and receipt.get("cpio_sha256") == hashes["vendorfw/firmware.cpio"],
            "IPSW extraction receipt does not match this model and bundle")
    with catalog.verified(source, board, profile, channel) as (row, _, _, _):
        data = {
            "format": 1, "board": board, "profile": profile, "channel": channel,
            "catalog": row["catalogDigest"], "payload": row["payloadDigest"],
            "version": fw.version, "build": fw.build, "manifest": fw.manifest_sha256,
            "vendor": hashes, "qualified_for": list(fw.distributions),
        }
        with (source / MANIFEST).open("xb") as out:
            out.write(encoded(data))
            out.flush()
            os.fsync(out.fileno())
    return hashlib.sha256(encoded(data)).hexdigest()


def selection(source, expected):
    raw = catalog.read(source / MANIFEST, 16384)
    require(hashlib.sha256(raw).hexdigest() == expected, "offline manifest has changed")
    doc = catalog.document(raw)
    require(type(doc.get("format")) is int and doc["format"] == 1
            and re.fullmatch(r"j[0-9]{3,4}[a-z]?", str(doc.get("board")))
            and doc.get("profile") in catalog.FLOORS
            and doc.get("channel") in catalog.FLOORS[doc["profile"]]
            and re.fullmatch(r"[0-9]{1,2}\.[0-9]{1,2}(?:\.[0-9]{1,2})?", str(doc.get("version")))
            and re.fullmatch("[0-9]{2}[A-Z][0-9]{1,5}", str(doc.get("build")))
            and re.fullmatch("[0-9a-f]{64}", str(doc.get("manifest")))
            and isinstance(doc.get("vendor"), dict) and set(doc["vendor"]) == set(VENDOR),
            "malformed offline manifest")
    for p in VENDOR:
        require(file_hash(source / p, 512 * MIB) == doc["vendor"][p],
                "model firmware differs from the prepared bundle")
    return doc


@contextlib.contextmanager
def opened(source, expected, *, board=None):
    doc = selection(source, expected)
    require(board is None or doc["board"] == board, "different Apple board from the installer")
    with catalog.verified(source, doc["board"], doc["profile"], doc["channel"]) as payload:
        row = payload[0]
        require(row["catalogDigest"] == doc.get("catalog") and row["payloadDigest"] == doc.get("payload"),
                "catalog or image replaced since preparation")
        yield doc, payload


def checked_copy(src, dst, size=None):
    remaining = size
    while remaining is None or remaining:
        chunk = src.read(CHUNK if remaining is None else min(remaining, CHUNK))
        if not chunk:
            require(remaining is None, "short read during copy")
            break
        require(dst.write(chunk) == len(chunk), "short write during copy")
        if remaining is not None:
            remaining -= len(chunk)


def _tree(source, stage, row, expected):
    # Make a private staging tree. Never package logs, keys, donor state or unrelated files.
    names = [MANIFEST, catalog.CATALOG, row["metadataArtifact"]["fileName"], *VENDOR]
    names += [part["fileName"] for part in catalog.components(row)]
    for name in names:
        target = stage / name
        target.parent.mkdir(mode=0o700, exist_ok=True, parents=True)
        with catalog.regular(source / name, 16 * catalog.GIB) as src, target.open("xb") as out:
            try:
                fcntl.ioctl(out.fileno(), 0x40049409, src.fileno())  # FICLONE
            except OSError:
                checked_copy(src, out)
    with opened(stage, expected):
        pass
    return sum((stage / name).stat().st_size for name in names)


def layout(fat, data, partuuid):
    require(catalog.canonical_uuid(partuuid), "invalid USB data identity")
    require(fat % MIB == data % MIB == 0 and 128 * MIB <= fat <= 2 * catalog.GIB
            and MIB <= data <= 24 * catalog.GIB, "unexpected media geometry")
    return (f"label: gpt\nunit: sectors\n\n"
            f'start=2048, size={fat // 512}, type={ESP}, name="AURORA_EFI"\n'
            f'start={(fat + MIB) // 512}, size={data // 512}, type={LINUX}, '
            f'uuid={partuuid}, name="AURORA_MEDIA"\n').encode()


def boot_notes(doc):
    """Plain text for the FAT partition. No host paths, identifiers or credentials."""
    lines = [
        f"Aurora Linux installer   {doc['board'].upper()} / {doc['profile']} / {doc['channel']}",
        "",
        "Use an existing Apple-authorized Linux startup with compatible U-Boot.",
        "This unsigned installer cannot start directly from Apple Startup Options.",
        "Keep your current boot security settings and both Apple Recovery paths.",
        "Verify backups and independent Recovery access before changing storage.",
        "",
        "1. Connect AC power. Disconnect other USB drives. Use a direct USB adapter.",
        "2. Start your normal Linux startup volume and interrupt U-Boot with a key.",
        "3. At a compatible Aurora U-Boot prompt, enter: run aurora_usb",
        "   The removable EFI loader is /EFI/BOOT/BOOTAA64.EFI.",
        "4. Wait for offline verification. The installer checks the Mac and disk.",
    ]
    if doc["board"] == "j313":
        lines.extend([
            "",
            "M1 MacBook Air only. This adds Fedora alongside Linux.",
            "It requires an existing primary ESP, Boot, Root and at least 32 GiB",
            "of unallocated space immediately before System Recovery.",
            "Free space inside a filesystem does not count. No automatic shrink.",
            "Enter a size in GiB to review. Enter alone cancels. Check the plan.",
            "Only a matching typed INSTALL confirmation permits disk writes.",
            "",
            "After success, power off and disconnect the USB. The original OS",
            "stays the default. Use your boot manager to select the new Fedora",
            "ESP's /EFI/fedora/grubaa64.efi. The new ESP includes the entry in",
            "aurora/secondary-limine.conf for Limine or secondary-grub.cfg for GRUB.",
            "Complete first boot and save the disk recovery key privately.",
        ])
    else:
        lines.append("This target supports media verification only. No install is offered.")
    return ("\r\n".join(lines) + "\r\n").encode("ascii")


def create_image(output, source, expected, kernel_release=None, runtime=None, runtime_sha256=None):
    import live
    import recovery
    require(os.geteuid() != 0, "build the image as an ordinary user")
    require(not os.path.lexists(output), "choose a new regular file for the disk image")
    with tempfile.TemporaryDirectory(dir=output.parent, prefix=".aurora-") as folder:
        work = Path(folder)
        tree = work / "contents"
        tree.mkdir(mode=0o700)
        with opened(source, expected) as (doc, payload):
            verifier = recovery.verifier(recovery.template(payload[3]))
            content_size = _tree(source, tree, payload[0], expected)
        data_uuid = str(uuid.uuid4())
        uki = work / "BOOTAA64.EFI"
        result = live.build_uki(uki, data_uuid, manifest_sha256=expected, kernel_release=kernel_release,
                                runtime=runtime, runtime_sha256=runtime_sha256)
        fat = work / "esp"
        data = work / "data"
        fat_size = max(256 * MIB, (uki.stat().st_size // MIB + 64) * MIB)
        data_size = (content_size // MIB + 384 + content_size // (10 * MIB)) * MIB
        table = layout(fat_size, data_size, data_uuid)
        for name, size in ((fat, fat_size), (data, data_size)):
            with name.open("xb") as f:
                f.truncate(size)
        run("mkfs.fat", "-F", "32", "-n", "AURORA_EFI", fat)
        run("mmd", "-i", fat, "::/EFI", "::/EFI/BOOT")
        run("mcopy", "-i", fat, uki, "::/EFI/BOOT/BOOTAA64.EFI")
        notes = work / "README.TXT"
        notes.write_bytes(boot_notes(doc))
        run("mcopy", "-i", fat, notes, "::/README.TXT")
        require(run("mcopy", "-i", fat, "::/README.TXT", "-") == notes.read_bytes(),
                "USB startup instructions did not verify")
        verifier_file = work / "check-recovery.sh"
        verifier_file.write_bytes(verifier)
        run("mcopy", "-i", fat, verifier_file, "::/check-recovery.sh")
        run("fsck.fat", "-n", fat)
        verifier_copy = work / "readback"
        run("mcopy", "-i", fat, "::/check-recovery.sh", verifier_copy)
        require(catalog.read(verifier_copy, 64 * 1024) == verifier, "Recovery checker copy did not verify")
        check = work / "loader"
        run("mcopy", "-i", fat, "::/EFI/BOOT/BOOTAA64.EFI", check)
        require(file_hash(check) == file_hash(uki), "EFI image copy did not verify")
        run("mkfs.ext4", "-q", "-m", "0", "-b", "4096", "-O", "^has_journal",
            "-L", "AURORA_MEDIA", "-d", tree, data)
        run("e2fsck", "-f", "-n", data)
        image = work / "installer.img"
        with image.open("xb") as out:
            out.truncate(2 * MIB + fat_size + data_size)
        run("sfdisk", "--quiet", "--wipe", "never", "--wipe-partitions", "never", image, input=table)
        with image.open("r+b") as out:
            out.seek(MIB)
            for path in (fat, data):
                with path.open("rb") as f:
                    checked_copy(f, out)
            out.flush()
            os.fsync(out.fileno())
        inspect_image(image)
        result.update({"image_sha256": file_hash(image, 28 * catalog.GIB),
                       "image_bytes": image.stat().st_size, "target": doc["board"],
                       "profile": doc["profile"], "data_partuuid": data_uuid,
                       "firmware": doc["version"],
                       "recovery_check_sha256": hashlib.sha256(verifier).hexdigest()})
        # Atomic no-clobber publication on the destination filesystem.
        os.link(image, output)
        return result


def inspect_image(image):
    require(stat.S_ISREG(image.lstat().st_mode), "a regular installer image is required")
    table = json.loads(run("sfdisk", "--json", image))["partitiontable"]
    require(table.get("label") == "gpt" and table.get("sectorsize") == 512
            and len(table["partitions"]) == 2, "unexpected USB partition table")
    a, b = table["partitions"]
    require(a["name"] == "AURORA_EFI" and b["name"] == "AURORA_MEDIA"
            and a["type"].lower() == ESP and b["type"].lower() == LINUX and a["start"] == 2048
            and a["start"] + a["size"] == b["start"]
            and image.stat().st_size == MIB + (b["start"] + b["size"]) * 512,
            "unexpected USB disk layout")
    run("sfdisk", "--verify", image)
    return layout(a["size"] * 512, b["size"] * 512, b["uuid"].lower())
