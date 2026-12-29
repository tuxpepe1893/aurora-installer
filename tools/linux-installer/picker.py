# SPDX-License-Identifier: MIT
"""Create a J313 Recovery USB from the authenticated Aurora Fedora KDE release.

Reset retains the original Apple startup group, EFI partition and device-local
firmware. It retains the signed release's kernel, initramfs and native
Plasma owner setup. Only Root receives a KDE first-login companion.
"""
from collections import deque
import concurrent.futures
import hashlib
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import subprocess
import time
import tempfile
import uuid
import zlib

import catalog
from catalog import GIB, MIB, Refusal, require
import live
import media
import picker_app
import recovery

HERE = Path(__file__).resolve().parent
COMPANION = ("setup.py", "protection.py", "aurora-security.desktop", "org.aurorasilicon.setup.policy")
CHUNK = 8 * MIB
MAGIC = b"AURJ313\x02"
FILES = ("boot.img", "root.img")
EFI = ("BOOT/BOOTAA64.EFI", "BOOT/bootx64.efi", "BOOT/fbaa64.efi", "BOOT/grub.cfg",
       "BOOT/grubaa64.efi", "BOOT/mmaa64.efi", "fedora/BOOTAA64.CSV", "fedora/grub.cfg",
       "fedora/grubaa64.efi", "fedora/mmaa64.efi", "fedora/shim.efi", "fedora/shimaa64.efi")


def _guest(work, plan, runtime, digest):
    """Only a fresh Boot and Root copy are visible to the guest, never a host block device."""
    with tempfile.TemporaryDirectory(dir=work) as folder:
        tmp = Path(folder)
        release, drivers = live._import_runtime(tmp, runtime, digest)
        catalog.check_kernel_image(tmp / "vmlinuz", release)
        root = tmp / "more"
        live._embed(root, live.ROOT)
        live._copy(HERE / "picker_guest.py", root / "init")
        (root / "init").chmod(0o755)
        for name in COMPANION:
            live._copy(HERE / "firstlogin" / name, root / "companion" / name)
        sizes = [(work / name).stat().st_size for name in FILES]
        (root / "build.json").write_bytes(media.encoded(dict(plan=plan, drivers=drivers, sizes=sizes)))
        live._archive(root, tmp / "extra.zst", devices=False)
        with (tmp / "initrd").open("xb") as out:
            for name in ("runtime.zst", "extra.zst"):
                with (tmp / name).open("rb") as part:
                    shutil.copyfileobj(part, out)
                out.write(bytes(-out.tell() % 4))
        command = ["/usr/bin/bwrap", "--die-with-parent", "--unshare-all", "--new-session",
                   "--cap-drop", "ALL", "--ro-bind", "/usr", "/usr", "--dev", "/dev",
                   "--proc", "/proc", "--tmpfs", "/tmp", "--tmpfs", "/etc", "--clearenv",
                   "--setenv", "PATH", "/usr/bin:/usr/sbin", "--setenv", "HOME", "/tmp"]
        for name in ("lib", "lib64", "sbin", "bin"):
            command.extend(["--symlink", "usr/" + name, "/" + name])
        kvm = os.uname().machine == "aarch64" and os.access("/dev/kvm", os.R_OK | os.W_OK)
        if kvm:
            command.extend(["--dev-bind", "/dev/kvm", "/dev/kvm"])
        command.extend(["--ro-bind", tmp / "initrd", "/initrd", "--ro-bind", tmp / "vmlinuz", "/kernel"])
        machine = ["/usr/bin/qemu-system-aarch64", "-machine", "virt,gic-version=3,acpi=off",
                   "-accel", "kvm" if kvm else "tcg", "-cpu", "host" if kvm else "max",
                   "-m", "1536", "-smp", "2", "-no-user-config", "-nodefaults", "-no-reboot",
                   "-display", "none", "-nic", "none", "-serial", "stdio", "-monitor", "none",
                   "-device", "virtio-rng-pci", "-kernel", "/kernel", "-initrd", "/initrd",
                   "-append", live.CMDLINE + " aurora_picker_build=1"]
        for index, name in enumerate(FILES):
            info = (work / name).lstat()
            require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "expected fresh disk images")
            command.extend(["--ro-bind" if index == 0 else "--bind", work / name, "/" + name])
            readonly = ",readonly=on" if index == 0 else ""
            machine.extend(["-drive", f"file=/{name},format=raw,if=none,id=disk{index}{readonly}",
                            "-device", f"virtio-blk-pci,drive=disk{index},serial=AURORA-COMPOSE-{index},"
                            "logical_block_size=4096,physical_block_size=4096"])
        for attempt in range(6):
            result = subprocess.run(command + machine, capture_output=True, stdin=subprocess.DEVNULL,
                                    env=media.ENV, timeout=900)
            if result.returncode == 0 and b"AURORA_PICKER_IMAGES_READY" in result.stdout:
                return
            if b"KVM_CREATE_VM" not in result.stderr or result.stdout:
                problem = re.search(rb"AURORA_PICKER_FAILURE [A-Za-z0-9_. ]{1,100}", result.stdout)
                raise Refusal(problem[0].decode() if problem else "isolated image preparation failed")
            time.sleep(attempt + 1)
        raise Refusal("cannot create the ARM64 build guest")


def _files(archive, doc):
    """Only public release assets. No host keys, owner state, device identifiers or firmware."""
    native = recovery.template(archive)
    team = recovery._developer_team(native[recovery.BUNDLE + recovery.EXEC])
    assets = {name: data for name, data in native.items() if name.startswith(recovery.BUNDLE)}
    expected = {"esp/EFI/" + name for name in EFI}
    require({item.filename for item in archive.infolist()
             if item.filename.lower().startswith("esp/efi/") and not item.is_dir()} == expected,
            "unexpected Fedora EFI file inventory")
    for path in sorted(expected | {"esp/m1n1/boot-j313.bin"}):
        require(0 < archive.getinfo(path).file_size <= 16 * MIB, "invalid J313 startup file")
        target = path[4:] if path.startswith("esp/EFI/") else "m1n1/boot.bin"
        assets[target] = archive.read(path)
    assets["omarchy/install.conf"] = f"format=1\nencrypt=1\nlane={doc['channel']}\n".encode("ascii")
    require(all(0 < len(content) <= 16 * MIB for content in assets.values())
            and sum(map(len, assets.values())) < 96 * MIB, "invalid Recovery bundle size")
    return team, assets


def _pack(volume, manifest, archive, doc, sizes, ids, prepared):
    """Index each byte of the two prepared images. Keep individual FAT files below 4 GiB."""
    require(doc["board"] == "j313" and doc["profile"] == "fedora-kde"
            and ids["kind"] == "install-ids-v1"
            and sizes[:2] == (500 * MIB, GIB) and 4 * GIB <= sizes[2] <= 22 * GIB
            and all(size % 4096 == 0 for size in sizes), "unsupported M1 Air Fedora KDE image")
    team, assets = _files(archive, doc)
    index = bytearray(MAGIC + bytes.fromhex(manifest) + struct.pack("<QQ", *sizes[1:]))
    index.extend((ids["esp_serial"] + ids["boot_uuid"] + ids["root_uuid"]).encode("ascii"))
    index.extend(team + struct.pack("<H", len(assets)))
    folder = volume / "Images"
    folder.mkdir(mode=0o700)
    for i, (name, data) in enumerate(sorted(assets.items())):
        path = name.encode("ascii")
        require(0 < len(path) <= 240, "oversized resource path")
        index.extend(bytes([len(path)]) + path + struct.pack("<I", len(data)) + hashlib.sha256(data).digest())
        (folder / f"f{i}.dat").write_bytes(data)
    workers = max(1, min(16, int(os.getenv("AURORA_BUILD_JOBS", "10"))))

    def store(n, raw):
        data = zlib.compress(raw, 1)
        (folder / f"p{n}.z").write_bytes(data)
        return struct.pack("<I", len(data)) + hashlib.sha256(data).digest() + hashlib.sha256(raw).digest()

    n = 0
    pending = deque()
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        for file, size in zip(FILES, sizes[1:], strict=True):
            print(f"Packing the primary Fedora {file}", flush=True)
            with (prepared / file).open("rb") as src:
                for at in range(0, size, CHUNK):
                    chunk = src.read(min(size - at, CHUNK))
                    require(len(chunk) == min(size - at, CHUNK), "short Fedora image")
                    pending.append(pool.submit(store, n, chunk))
                    n += 1
                    if len(pending) >= workers:
                        index.extend(pending.popleft().result())
                require(not src.read(1), "oversized Fedora image")
        for task in pending:
            index.extend(task.result())
    (folder / "index.bin").write_bytes(index)
    return hashlib.sha256(index).hexdigest()


def _inventory(volume):
    files = {}
    for path in volume.rglob("*"):
        st = path.lstat()
        if stat.S_ISDIR(st.st_mode):
            continue
        require(stat.S_ISREG(st.st_mode) and st.st_size < 1 << 32, "expected a FAT32-safe file")
        with path.open("rb") as source:
            files[str(path.relative_to(volume))] = (st.st_size, media.hash_stream(source))
    return files


def _layout(length, guid):
    require(128 * MIB <= length <= 24 * GIB and length % MIB == 0 and catalog.canonical_uuid(guid),
            "unsupported picker volume size or identifier")
    return (f"label: gpt\nunit: sectors\n\nstart=2048, size={length // 512}, "
            f'type={media.PICKER_TYPE}, uuid={guid}, name="{media.PICKER_NAME}"\n').encode("ascii")


def _volume(work, root, index):
    """No EFI fallback or Linux boot files on the USB. Verify every file from the final GPT image."""
    import flash
    inventory = _inventory(root)
    total = sum(length for length, _ in inventory.values())
    length = max(6144, (total + total // 5) // MIB + 128) * MIB
    guid = str(uuid.uuid4())
    layout = _layout(length, guid)
    volume = work / "picker.fat"
    with volume.open("xb") as file:
        file.truncate(length)
    # The default 63-sector track silently shortens a MiB-aligned volume.
    media.run("mkfs.fat", "-F", "32", "-S", "512", "-g", "64/32", "-h", "2048",
              "-n", media.PICKER_LABEL, volume)
    media.run("mcopy", "-s", "-i", volume, *sorted(root.iterdir()), "::/")
    media.run("fsck.fat", "-n", volume)
    image = work / "picker.img"
    with image.open("xb") as out:
        out.truncate(length + 2 * MIB)
    media.run("sfdisk", "--quiet", "--wipe", "never", "--wipe-partitions", "never", image, input=layout)
    with image.open("r+b") as out, volume.open("rb") as src:
        out.seek(MIB)
        media.checked_copy(src, out, length)
        out.flush()
        os.fsync(out.fileno())
        _, table = flash._image_layout(out.fileno(), length + 2 * MIB)
        require(flash.wd.entry_info(table["entries"][0])["uuid"].lower() == guid,
                "picker partition identity changed")
    media.run("sfdisk", "--verify", image)
    readback = work / "readback"
    readback.mkdir(mode=0o700)
    media.run("mcopy", "-s", "-i", f"{image}@@{MIB}", "::/*", readback)
    require(_inventory(readback) == inventory
            and media.file_hash(readback / "Images/index.bin", 2 * MIB) == index,
            "picker media readback mismatch")
    executable = picker_app.inspect(readback, index)
    return image, {"volume_partuuid": guid, "files_checked": len(inventory),
                   "executable_sha256": executable, "image_index_sha256": index}


def assemble(work, root, index, output):
    print("Building the arm64 application for Apple Recovery", flush=True)
    executable = picker_app.build(work, root, index)
    (root / "README.TXT").write_bytes((
        "Install Aurora Fedora - KDE Plasma for M1 Air (J313)\r\n"
        "Experimental in-place reset. This destroys the previous Linux system and its data.\r\n"
        "Requires working paired Apple Recovery 13+, a finalized owner and the existing\r\n"
        "Aurora Linux startup, EFI with this Mac's firmware, Boot and Root partitions.\r\n"
        "The partition map, Apple volumes and the enrolled Apple boot object are retained.\r\n\r\n"
        "1. Verify off-device backups, your recovery account and independent recovery media.\r\n"
        "2. Shut down, connect AC and this USB directly. Remove other storage devices.\r\n"
        "3. Hold power until startup options appear. Select Install Aurora Fedora.\r\n"
        "4. Run Check Only first. Keep startup security unchanged. Review Erase is destructive\r\n"
        "   only after confirmation. Leave power and USB attached until verification finishes.\r\n"
        "5. The Mac restarts after verification. Let it start the existing Linux entry.\r\n"
        "   Finish Plasma Setup, set your password and save the recovery key offline.\r\n"
        "6. At first sign-in Aurora Security Setup offers fingerprint enrollment and checks\r\n"
        "   for Secure Enclave disk tokens. Reopen it from the application menu as needed.\r\n"
        "7. You can authorize preparation of signed startup files on the encrypted disk.\r\n"
        "   They are inactive. Enforcement needs a tested fallback, a verified audit boot\r\n"
        "   and separate owner approval in Recovery. Keep your signing keys backed up.\r\n"
        "If interrupted, keep the USB. Preserve the original startup and Recovery volumes.\r\n"
        "Use only media you built and verified. This USB application is locally ad hoc signed.\r\n"
    ).encode("ascii"))
    print("Creating the picker USB image and reading every file back", flush=True)
    image, results = _volume(work, root, index)
    require(executable == results["executable_sha256"], "incorrect Recovery executable in final image")
    results.update({"image_sha256": media.file_hash(image, 28 * GIB), "image_bytes": image.stat().st_size,
                    "target": "j313", "profile": "fedora-kde", "launch": "Apple Startup Options",
                    "mode": "replace-linux", "signature": "ad-hoc", "physical_boot": "unverified"})
    os.link(image, output)
    return results


def _prepare(work, archive, doc, sizes, ids, runtime, runtime_pin):
    require(doc["profile"] == "fedora-kde" and doc["board"] == "j313"
            and ids["kind"] == "install-ids-v1" and sizes[:2] == (500 * MIB, GIB)
            and 4 * GIB <= sizes[2] <= 22 * GIB, "expected J313 Fedora KDE with native first boot")
    for name, length in zip(FILES, sizes[1:], strict=True):
        with archive.open(name) as src, (work / name).open("xb") as dst:
            media.checked_copy(src, dst, length)
            require(not src.read(1), "incorrect Fedora partition image size")
            dst.flush()
            os.fsync(dst.fileno())
    print("Adding the KDE first-login companion in the offline ARM64 build guest", flush=True)
    stage = archive.getinfo("esp/m1n1/boot-j313.bin")
    require(0 < stage.file_size <= 16 * MIB, "invalid J313 Stage 2")
    _guest(work, {"source_ids": ids, "stage2": hashlib.sha256(archive.read(stage)).hexdigest()},
           runtime, runtime_pin)
    media.run("e2fsck", "-fn", work / "boot.img")
    media.run("btrfs", "check", "--readonly", "--check-data-csum", work / "root.img")


def check_builder(output, runtime, runtime_pin):
    require(os.geteuid() != 0 and not os.path.lexists(output),
            "choose a new image file and run as an ordinary user")
    require(runtime is not None and re.fullmatch("[0-9a-f]{64}", runtime_pin or ""),
            "a pinned ARM64 runtime archive is required")
    live.check_runtime(runtime, runtime_pin, None)
    for tool in ("swiftc", "ld64.lld", "rcodesign"):
        picker_app._tool(tool)
    for tool in ("bwrap", "qemu-system-aarch64"):
        require(os.access("/usr/bin/" + tool, os.X_OK), f"install {tool} for the ARM64 build guest")


def create_image(output, source, manifest, runtime, runtime_pin):
    require(re.fullmatch("[0-9a-f]{64}", manifest or ""), "a pinned offline manifest is required")
    check_builder(output, runtime, runtime_pin)
    print("Checking the pinned J313 Fedora KDE release and Recovery inventory", flush=True)
    with tempfile.TemporaryDirectory(dir=output.absolute().parent, prefix=".aurora-picker-") as tmp:
        work = Path(tmp)
        root = work / "volume"
        root.mkdir(mode=0o700)
        with media.opened(source, manifest, board="j313") as (doc, (_, sizes, ids, archive)):
            _prepare(work, archive, doc, sizes, ids, runtime, runtime_pin)
            index = _pack(root, manifest, archive, doc, sizes, ids, work)
        return assemble(work, root, index, output)
