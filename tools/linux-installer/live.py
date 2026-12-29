# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Assemble a self-contained, unsigned ARM64 installer UKI from a Fedora host.

No host initramfs, boot entries, signing material or host configuration are inputs.
The caller is responsible for authenticating the final UKI under its boot policy.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import uuid
import zipfile

import catalog

ROOT = Path(__file__).resolve().parents[2]
STUB = Path("/usr/lib/systemd/boot/efi/linuxaa64.efi.stub")
INSTALL = "/usr/lib/dracut/dracut-install"
TOOLS = ("aurora_linux.py", "catalog.py", "linux_target.py", "media.py", "secondary.py",
         "secondary.sh", "security.py", "recovery.py", "check-recovery.sh")
SOURCES = (*(Path("tools/linux-installer") / name for name in TOOLS),
           Path("tools/whole-disk/aurora_whole_disk.py"), Path("asahi_firmware/apfs_ro.py"))
TRUST = Path("macOS/Release/trust-root.ed25519.pub")
COMMANDS = """
python3 mount umount findmnt mountpoint lsblk blkid blockdev udevadm partx wipefs
sfdisk partprobe mkfs.vfat mkfs.fat fsck.fat mcopy mmd mdir mformat mattrib mlabel
mkfs.btrfs btrfs mke2fs mkfs.ext4 tune2fs resize2fs e2fsck debugfs cryptsetup dmsetup
grub2-script-check setfiles modprobe sha256sum sha512sum sync dd stat readlink mkdir
cp chmod chown rm mv ls cat head tail sleep grep awk cmp lsmod uname
tar xz gzip zstd unzip truncate env stty cpio
""".split()
# Dependencies are copied from the same kernel's modules.dep. No host modalias,
# firmware cache, installed initrd or host hardware inventory is consulted.
DRIVERS = """
virtio_pci virtio_mmio virtio_blk virtio_rng virtio_scsi
pinctrl_apple_gpio gpio_macsmc macsmc_reboot spi_apple i2c_pasemi_platform
tps6598x phy_apple_atc phy_apple_t6040_usb2 dwc3_apple xhci_plat_hcd xhci_pci
usb_storage uas usbhid hid_apple hid_magicmouse hid_multitouch
spi_hid_apple_of dockchannel_hid macsmc_input macsmc_power
nvme nvme_apple scsi_mod sd_mod loop dm_mod dm_crypt
ext4 btrfs vfat nls_cp437 nls_iso8859_1 nls_utf8
""".split()
# Leave the kernel's built-in simpledrm console intact during installation.
DISPLAY = ("appledrm", "apple_dptx_aux", "phy_apple_dptx", "pwm_apple", "apple_dwi_bl",
           "mux_apple_display_crossbar", "atc_t6050_dp", "apple_admac")
CMDLINE = ("rdinit=/init console=tty0 console=ttyAMA0,115200 quiet loglevel=3 "
           "module_blacklist=apple_sep modprobe.blacklist=apple_sep")
ENV = {"PATH": "/usr/bin:/usr/sbin", "LC_ALL": "C.UTF-8", "PYTHONNOUSERSITE": "1",
       "PYTHONDONTWRITEBYTECODE": "1", "SOURCE_DATE_EPOCH": "0"}


def _run(*args):
    subprocess.run(args, check=True, env=ENV, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)


def _copy(path, dest):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"expected a regular file at {path}")
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(path, dest)
    dest.chmod(0o644)


def _bindings(partuuid, manifest_sha256):
    part = uuid.UUID(str(partuuid))
    if not part.int or str(part) != str(partuuid).lower():
        raise ValueError("expected a nonzero canonical GPT partition UUID")
    if not re.fullmatch("[0-9a-f]{64}", manifest_sha256):
        raise ValueError("expected the lower-case SHA-256 of the offline manifest")
    return {"partuuid": str(part), "manifest_sha256": manifest_sha256}


def _embed(root, source_root):
    source_root = Path(source_root).resolve(strict=True)
    for relative in (TRUST, *SOURCES):
        path = source_root / relative
        if path.resolve(strict=True) != path:
            raise ValueError("installer files must not be symlinks")
        if relative == TRUST and path.stat().st_size != 32:
            raise ValueError("expected the 32-byte public catalog trust root")
        if relative != TRUST:
            if not stat.S_ISREG(path.stat().st_mode) or path.stat().st_size > 2 << 20:
                raise ValueError("invalid installer source")
            if relative.suffix == ".py":
                compile(path.read_bytes(), str(relative), "exec")
        _copy(path, root / "opt/aurora" / relative)


def _module_name(filename):
    return Path(filename).name.split(".ko", 1)[0].replace("-", "_")


def _modules(root, release, kernel_dir=None):
    source = kernel_dir or Path("/usr/lib/modules") / release
    dst = root / "usr/lib/modules" / release
    builtins = {_module_name(p) for p in (source / "modules.builtin").read_text().splitlines()}
    if "apple_sep" in builtins:
        raise ValueError("the USB kernel must not have built-in apple_sep")
    paths, dependencies = {}, {}
    for line in (source / "modules.dep").read_text().splitlines():
        name, deps = line.split(":", 1)
        if name.startswith("kernel/"):
            paths[_module_name(name)] = name
            dependencies[name] = deps.split()
    pending = []
    load = []
    for name in [*DRIVERS, *DISPLAY]:
        if name in builtins:
            continue
        if name not in paths:
            raise ValueError(f"{release} lacks {name}")
        pending.append(paths[name])
        if name in DRIVERS:
            load.append(name)
    copied = set()
    while pending:
        name = pending.pop()
        if name in copied:
            continue
        if _module_name(name) == "apple_sep":
            raise ValueError("the installer must not load SEP")
        if (name not in dependencies or ".." in Path(name).parts
                or (source / name).resolve(strict=True) != source / name):
            raise ValueError("unexpected non-kernel module dependency")
        _copy(source / name, dst / name)
        copied.add(name)
        pending.extend(dependencies[name])
    for name in ("modules.order", "modules.builtin", "modules.builtin.modinfo"):
        _copy(source / name, dst / name)
    _run("/usr/bin/depmod", "-b", root, release)
    return load


def _runtime(root):
    # Exclude unrelated system site modules, .pth startup hooks and caches.
    version = "python%d.%d" % sys.version_info[:2]
    base = Path("/usr/lib64") / version
    extensions = []
    for tree in [base, base / "site-packages/cryptography", base / "site-packages/cffi"]:
        if not tree.is_dir():
            raise ValueError(f"missing system Python tree {tree}")
        for directory, subdirs, names in os.walk(tree):
            subdirs[:] = [d for d in subdirs if d not in {
                "site-packages", "__pycache__", "idlelib", "ensurepip", "tkinter", "test", "tests",
                "turtledemo", "venv", "config-" + version}]
            for name in names:
                path = Path(directory) / name
                # Fedora may ship a standard library module only as adjacent .pyc
                # bytecode, including zipfile's default CP437 metadata decoder.
                if (name.endswith(".py") or (name.endswith(".pyc") and not path.with_suffix(".py").exists())
                        ) and path.stem not in ("sitecustomize", "usercustomize"):
                    _copy(path, root / path.relative_to("/"))
                elif name.endswith(".so"):
                    extensions.append(path)
    extensions.extend((base / "site-packages").glob("_cffi_backend.*.so"))
    typing = Path("/usr/lib") / version / "site-packages/typing_extensions.py"
    if typing.is_file():
        _copy(typing, root / typing.relative_to("/"))
    _run(INSTALL, "-D", root, "-l", "-a", *("/usr/bin/" + x for x in COMMANDS),
         "/usr/lib64/libgcc_s.so.1", "/usr/lib64/liblzfse.so.1", *sorted(extensions))
    for name in ("l/linux", "v/vt100"):
        path = Path("/usr/share/terminfo") / name
        if path.is_file():
            _copy(path, root / path.relative_to("/"))


def _archive(root, output, devices=True):
    # Emit newc as uid/gid 0 without creating devices or requiring privileges.
    with output.open("xb") as out, subprocess.Popen(
            ["/usr/bin/zstd", "-q", "-6", "-T2", "-c"], env=ENV,
            stdin=subprocess.PIPE, stdout=out) as proc:
        def entry(name, mode, data=b"", device=(0, 0)):
            raw = os.fsencode(name) + b"\0"
            fields = (1, mode, 0, 0, 1, 0, len(data), 0, 0, *device, len(raw), 0)
            header = b"070701" + b"".join(b"%08x" % n for n in fields) + raw
            proc.stdin.write(header + b"\0" * (-len(header) % 4))
            proc.stdin.write(data)
            proc.stdin.write(b"\0" * (-len(data) % 4))

        for path in sorted(root.rglob("*")):
            name = str(path.relative_to(root))
            mode = path.lstat().st_mode
            if stat.S_ISDIR(mode):
                entry(name, stat.S_IFDIR | (0o1777 if name == "tmp" else 0o755))
            elif stat.S_ISLNK(mode):
                entry(name, stat.S_IFLNK | 0o777, os.fsencode(os.readlink(path)))
            elif stat.S_ISREG(mode):
                entry(name, stat.S_IFREG | (0o755 if mode & 0o111 else 0o644), path.read_bytes())
            else:
                raise ValueError("unexpected special file in build tree")
        if devices:
            entry("dev/console", stat.S_IFCHR | 0o600, device=(5, 1))
            entry("dev/null", stat.S_IFCHR | 0o666, device=(1, 3))
        entry("TRAILER!!!", 0)
        proc.stdin.close()
        if proc.wait():
            raise RuntimeError("initramfs compression failed")


def _verify_uki(image, kernel, initrd, release):
    # ukify on Fedora uses python3-pefile. Check the embedded payload and
    # command line, independently of the builder's successful exit status.
    import pefile

    with pefile.PE(str(image), fast_load=True) as pe:
        if pe.FILE_HEADER.Machine != 0xAA64 or pe.OPTIONAL_HEADER.Subsystem != 10:
            raise ValueError("expected an ARM64 EFI application")
        for section, reference in ((b".linux", kernel), (b".initrd", initrd),
                                   (b".cmdline", CMDLINE), (b".uname", release)):
            matches = [x for x in pe.sections if x.Name.rstrip(b"\0") == section]
            if len(matches) != 1:
                raise ValueError("missing or duplicate UKI section")
            data = matches[0].get_data()[:matches[0].Misc_VirtualSize]
            if isinstance(reference, str):
                same = data.rstrip(b"\0") == reference.encode("ascii")
            else:
                same = data == reference.read_bytes()
            if not same:
                raise ValueError("unexpected UKI section contents")


def _release(value):
    # Shared Aurora kernels use the same uname -r across distributions.
    if not isinstance(value, str) or not (
            re.fullmatch(r"[0-9][\w.+-]{0,99}\.aurora\.aarch64", value, re.ASCII)
            or catalog.SHARED_KERNEL.fullmatch(value)):
        raise ValueError("expected a Fedora Aurora aarch64 kernel")
    return value


def _base(root, release, kernel_dir=None):
    for name in ("dev", "proc", "sys", "run", "etc", "tmp", "root", "var", "usr/bin",
                 "usr/lib", "usr/lib64", "mnt"):
        (root / name).mkdir(parents=True, exist_ok=True)
    for name, target in (("bin", "usr/bin"), ("sbin", "usr/bin"), ("lib", "usr/lib"),
                         ("lib64", "usr/lib64"), ("usr/sbin", "bin"),
                         ("etc/mtab", "/proc/self/mounts")):
        (root / name).symlink_to(target)
    _runtime(root)
    (root / "etc/passwd").write_text("root:x:0:0:root:/root:/sbin/nologin\n")
    (root / "etc/group").write_text("root:x:0:\n")
    return _modules(root, release, kernel_dir)


def export_runtime(output, kernel_release=None, kernel_dir=None):
    """Package only the generic ARM64 OS runtime. No target data, credentials or firmware."""
    if os.geteuid() == 0 or os.uname().machine != "aarch64":
        raise PermissionError("export the runtime as an ordinary user on Fedora Aurora arm64")
    if kernel_dir is None:
        release = _release(kernel_release or os.uname().release)
        kernel_dir = Path("/usr/lib/modules") / release
    else:
        if kernel_release is not None or kernel_dir.is_symlink() or not kernel_dir.is_dir():
            raise ValueError("choose one trusted kernel module directory")
        kernel_dir = kernel_dir.resolve(strict=True)
        release = _release(kernel_dir.name)
    image = kernel_dir / "vmlinuz"
    catalog.check_kernel_image(image, release)
    output = Path(output)
    with tempfile.TemporaryDirectory(dir=output.parent) as folder:
        work = Path(folder)
        modules = _base(work / "base", release, kernel_dir)
        _archive(work / "base", work / "runtime.zst")
        path = work / "arm64.zip"
        with zipfile.ZipFile(path, "x", compression=zipfile.ZIP_STORED) as kit:
            kit.writestr("runtime.json", json.dumps({"version": 2, "modules": modules,
                                                     "kernel": release}, sort_keys=True))
            kit.write(image, "vmlinuz")
            kit.write(STUB, "linuxaa64.efi.stub")
            kit.write(work / "runtime.zst", "runtime.zst")
        with path.open("rb") as inp:
            pin = hashlib.file_digest(inp, "sha256").hexdigest()
        os.link(path, output)
    return pin


def check_runtime(path, pin, kernel_release):
    """Check the creator's inputs before downloading or copying a distribution."""
    if path is not None:
        if kernel_release is not None:
            raise ValueError("the runtime pins its kernel release")
        _import_runtime(None, path, pin)
        return
    if pin is not None or os.uname().machine != "aarch64":
        raise ValueError("a trusted ARM64 runtime and its independent SHA-256 are required")
    release = _release(kernel_release or os.uname().release)
    modules = Path("/usr/lib/modules") / release
    if not all(p.is_file() for p in (modules / "vmlinuz", modules / "modules.dep", STUB, Path(INSTALL))):
        raise ValueError("incomplete local Fedora Aurora build inputs. Supply a trusted ARM64 runtime ZIP")


def _import_runtime(tmp, path, pin):
    """Check the archive in place for preflight, then recheck a private copy before extracting."""
    if not re.fullmatch("[0-9a-f]{64}", pin or ""):
        raise ValueError("supply the SHA-256 printed by a trusted runtime build")
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 512 << 20:
        raise ValueError("invalid runtime package file")
    if tmp is not None:
        copy = tmp / "runtime.zip"
        with path.open("rb") as src, copy.open("xb") as dst:
            shutil.copyfileobj(src, dst)
        path = copy
    with path.open("rb") as src:
        if hashlib.file_digest(src, "sha256").hexdigest() != pin:
            raise ValueError("ARM64 runtime package digest mismatch")
        src.seek(0)
        with zipfile.ZipFile(src) as kit:
            return _runtime_contents(kit, tmp)


def _runtime_contents(kit, tmp):
    names = ("runtime.json", "vmlinuz", "linuxaa64.efi.stub", "runtime.zst")
    if tuple(kit.namelist()) != names or any(
            entry.compress_type != zipfile.ZIP_STORED or not 0 < entry.file_size <= limit
            for entry, limit in zip(kit.infolist(), (65536, 160 << 20, 16 << 20, 320 << 20))):
        raise ValueError("unexpected ARM64 runtime inventory")
    manifest = json.loads(kit.read("runtime.json"))
    if not isinstance(manifest, dict) or manifest.get("version") != 2:
        raise ValueError("invalid runtime manifest")
    modules = manifest.get("modules")
    if not isinstance(modules, list) or not modules or any(name not in DRIVERS for name in modules):
        raise ValueError("invalid runtime driver inventory")
    release = _release(manifest.get("kernel"))
    if tmp is not None:
        for name in names[1:]:
            with kit.open(name) as src, (tmp / name).open("xb") as out:
                shutil.copyfileobj(src, out)
    return release, modules


def build_uki(output, data_partuuid, *, manifest_sha256, kernel_release=None, source_root=None,
              runtime=None, runtime_sha256=None):
    """Build an unsigned UKI into a new regular file. Never installs it."""
    if os.geteuid() == 0:
        raise PermissionError("build the installer as an ordinary user")
    config = _bindings(data_partuuid, manifest_sha256)
    output = Path(output)
    if output.exists() or output.is_symlink():
        raise FileExistsError(output)
    with tempfile.TemporaryDirectory(prefix="aurora-live-") as directory:
        tmp = Path(directory)
        root = tmp / "ram"
        (root / "etc").mkdir(parents=True)
        if runtime is None:
            if runtime_sha256 is not None:
                raise ValueError("missing ARM64 runtime")
            release = _release(kernel_release or os.uname().release)
            kernel = Path("/usr/lib/modules") / release / "vmlinuz"
            stub = STUB
            config["modules"] = _base(root, release)
        else:
            if kernel_release:
                raise ValueError("the runtime pins its kernel release")
            release, config["modules"] = _import_runtime(tmp, Path(runtime), runtime_sha256)
            kernel = tmp / "vmlinuz"
            stub = tmp / "linuxaa64.efi.stub"
        catalog.check_kernel_image(kernel, release)
        _embed(root, source_root or ROOT)
        (root / "etc/aurora-live.json").write_text(json.dumps(config, sort_keys=True))
        (root / "etc/os-release").write_text('ID=aurora-live\nPRETTY_NAME="Aurora Linux installer"\n')
        _copy(Path(__file__).with_name("live_init.py"), root / "init")
        (root / "init").chmod(0o755)
        initrd = tmp / "initrd.zst"
        if runtime is None:
            _archive(root, initrd)
        else:
            # Linux accepts a series of compressed newc archives. The second one
            # adds only this installer and its exact media binding to the base.
            _archive(root, tmp / "config.zst", devices=False)
            with initrd.open("xb") as out:
                for item in ("runtime.zst", "config.zst"):
                    with (tmp / item).open("rb") as src:
                        shutil.copyfileobj(src, out)
                    out.write(b"\0" * (-out.tell() % 4))
        empty = tmp / "uki.conf"
        empty.write_text("[UKI]\n")
        image = tmp / "installer.efi"
        _run("/usr/bin/ukify", "build", "--config", empty, "--stub", stub, "--hwids", "",
             "--efi-arch", "aa64", "--linux", kernel, "--uname", release, "--initrd", initrd,
             "--cmdline", CMDLINE, "--os-release", "@" + str(root / "etc/os-release"),
             "--output", image)
        _verify_uki(image, kernel, initrd, release)
        with image.open("rb") as source:
            digest = hashlib.file_digest(source, "sha256").hexdigest()
        with image.open("rb") as source, output.open("xb") as dest:
            shutil.copyfileobj(source, dest)
            dest.flush()
            os.fsync(dest.fileno())
        with output.open("rb") as result:
            if hashlib.file_digest(result, "sha256").hexdigest() != digest:
                raise RuntimeError("the output UKI copy did not verify")
        return {"sha256": digest, "size": image.stat().st_size, "kernel_release": release}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--data-partuuid", required=True)
    parser.add_argument("--manifest-sha256", required=True)
    parser.add_argument("--kernel-release")
    print(json.dumps(build_uki(**vars(parser.parse_args()))))
