# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Configure only the three newly imaged filesystems in an isolated mount namespace."""
import hashlib
import os
from pathlib import Path
import re
import stat
import tempfile

import catalog
import media
import recovery
import security
from catalog import MIB, require

BASE = Path(__file__).resolve().parent
BINDING = "/etc/aurora/secondary"
SERVICE = "/etc/systemd/system/aurora-initrd-root.service.d/20-secondary.conf"
BLOCK = " ".join(security.KERNEL_ARGS)


def install_ids(plan):
    ids = plan["identity"]
    original = plan["source_ids"]
    return ("format=1\n"
            f"image_esp_serial={original['esp_serial']}\nesp_serial={ids['serial']}\n"
            f"image_boot_uuid={original['boot_uuid']}\nimage_root_uuid={original['root_uuid']}\n"
            f"boot_partuuid={ids['boot']}\nroot_partuuid={ids['root']}\n"
            f"boot_uuid={ids['bootfs']}\nroot_uuid={ids['rootfs']}\n").encode("ascii")


def early(plan):
    """Bind Fedora's initrd to its own partitions, retaining the true firmware handoff."""
    ids = plan["identity"]
    files = {f"{BINDING}/{name}": value.encode("ascii") for name, value in (
        ("primary", plan["primary"]), ("esp", ids["efi"]), ("boot", ids["boot"]),
        ("root", ids["root"]), ("serial", ids["serial"]))}
    files[f"{BINDING}/install-ids"] = install_ids(plan)
    files[f"{BINDING}/secondary.sh"] = catalog.read(BASE / "secondary.sh", 64 * 1024)
    files[SERVICE] = (f"[Unit]\nBefore=dracut-initqueue.service\n"
                      f"[Service]\nEnvironment=AURORA_ESP_PROPERTY={BINDING}/esp\n"
                      f"ExecStartPre=/usr/bin/bash {BINDING}/secondary.sh\n").encode("ascii")
    return files


def entries(archive, plan, doc, status):
    """Keep distribution boot files. Never put a replacement Stage 1/2 on the new ESP."""
    files = {}
    for item in archive.infolist():
        if item.filename.startswith("esp/EFI/"):
            require(item.file_size < 64 * MIB, "oversize EFI file")
            files[item.filename[4:]] = archive.read(item)
    native = recovery.template(archive)
    files["aurora/check-recovery.sh"] = recovery.verifier(native)
    for name, data in native.items():
        files["aurora/recovery/" + name] = data
    files["aurora/install-ids"] = install_ids(plan)
    files["aurora/secondary-recovery.txt"] = recovery.instructions(status)
    require("EFI/fedora/grubaa64.efi" in files, "the distribution lacks an ARM64 Fedora bootloader")
    files["aurora/secondary-grub.cfg"] = menu_entry(plan["targets"][0]["number"], plan["identity"]["serial"])
    files["aurora/secondary-limine.conf"] = limine_entry(plan["identity"]["efi"])
    files["omarchy/install.conf"] = f"format=1\nencrypt=1\nlane={doc['channel']}\n".encode("ascii")
    require(sum(map(len, files.values())) <= 128 * MIB, "unexpected Fedora EFI content size")
    return files


def child(base, relative, *, parents=False, fat=False):
    """Refuse to follow links out of an offline tree, including through an ancestor."""
    require(isinstance(relative, str) and all(p not in ("", ".", "..") for p in relative.split("/")),
            "expected a safe relative filename")
    node = base
    for part in Path(relative).parts[:-1]:
        node /= part
        if parents and not os.path.lexists(node):
            node.mkdir(mode=0o755)
            if not fat:
                node.chmod(0o755)
        require(stat.S_ISDIR(node.lstat().st_mode), "unexpected link or non-directory in a new OS")
    node /= Path(relative).name
    if os.path.lexists(node):
        info = node.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "unexpected special or shared file")
    return node


def publish(path, data, *, mode=None, change=False):
    require(change == os.path.lexists(path), f"unexpected destination state for {path.name}")
    with path.open("wb" if change else "xb") as f:
        require(f.write(data) == len(data), "short configuration write")
        if mode is not None:
            os.fchmod(f.fileno(), mode)
        f.flush()
        os.fsync(f.fileno())
    require(path.stat().st_size == len(data) and path.read_bytes() == data, "configuration readback failed")


def supplemental(files):
    """Build a newc member with parents, appended after the distribution's initial initramfs."""
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        for name, data in files.items():
            require(name == SERVICE or name.startswith(BINDING + "/"), "unexpected initrd file")
            publish(child(root, name.lstrip("/"), parents=True), data, mode=0o644)
        names = [str(p.relative_to(root)) for p in sorted(root.rglob("*"))]
        blob = media.run("cpio", "--quiet", "-o", "-H", "newc", "--owner=0:0",
                         cwd=root, input=("\n".join(names) + "\n").encode("ascii"))
        require(media.run("cpio", "--quiet", "-it", input=blob).decode().splitlines() == names,
                "initramfs file inventory mismatch")
    return blob


def protect(options):
    require(options and "\n" not in options and "\0" not in options
            and not any(t.split("=", 1)[0].replace("-", "_") in ("module_blacklist", "modprobe.blacklist",
                                               "rd.driver.blacklist", "apple_sep.os_uuid_hi",
                                               "apple_sep.os_uuid_lo", "aurora.vendorfw") for t in options.split()),
            "unexpected existing SEP or module policy")
    return options + " " + BLOCK


def boot_config(boot, root, plan, init_files):
    ids = plan["source_ids"]
    layout = catalog.read(child(root, "etc/aurora/image-layout"), 4096).decode("ascii").splitlines()
    require(f"boot_uuid={ids['boot_uuid']}" in layout and f"root_uuid={ids['root_uuid']}" in layout
            and "root_subvolume=root" in layout, "new root reports a different installation layout")
    marker = child(boot, f"grub2/aurora-boot-{ids['boot_uuid']}")
    require(marker.is_file(), "stock loader marker missing")
    cfgdir = child(boot, "loader/entries/.check").parent
    configs = list(cfgdir.glob("*.conf"))
    require(len(configs) == 1, "expected one pristine Fedora boot entry")
    entry = child(boot, str(configs[0].relative_to(boot)))
    lines = catalog.read(entry, 64 * 1024).decode("utf-8").splitlines()

    def field(name):
        values = [line[len(name) + 1:] for line in lines if line.startswith(name + " ")]
        require(len(values) == 1, f"ambiguous boot entry {name}")
        return values[0]

    release = field("version")
    shared = catalog.SHARED_KERNEL.fullmatch(release)
    require((shared or re.fullmatch(r"[a-zA-Z0-9_.+-]{1,100}\.aarch64", release))
            and field("linux") == f"/vmlinuz-{release}"
            and field("initrd") in (f"/initramfs-{release}.img", f"/initramfs-{release}.img $tuned_initrd"),
            "unexpected Fedora kernel or initramfs")
    mod = f"usr/lib/modules/{release}"
    builtin = catalog.read(child(root, mod + "/modules.builtin"), 8 * MIB).decode()
    drivers = child(root, mod + "/kernel/drivers/soc/apple/.check").parent
    require("apple-sep.ko" not in builtin and "apple_sep.ko" not in builtin and
            any(re.fullmatch(r"apple[-_]sep\.ko(?:\.xz|\.zst|\.gz)?", p.name)
                and p.is_file() and not p.is_symlink() for p in drivers.iterdir()),
            "this kernel cannot isolate the original system's SEP identity")
    kernel = child(boot, f"vmlinuz-{release}")
    require(kernel.stat().st_size > MIB, "missing Fedora kernel")
    if shared:
        catalog.check_kernel_image(kernel, release)
    options = field("options")
    require([o for o in options.split() if o.startswith("root=")] == ["root=UUID=" + ids["root_uuid"]]
            and "rootflags=subvol=root" in options.split(), "unexpected boot entry root")
    require(re.fullmatch("[0-9a-f]{64}", plan["vendor"]), "invalid local firmware pin")
    protected = protect(options) + " aurora.vendorfw=sha256:" + plan["vendor"]
    lines[lines.index("options " + options)] = "options " + protected
    initrd = child(boot, f"initramfs-{release}.img")
    prior = catalog.read(initrd, 256 * MIB)
    padding = b"\0" * (-len(prior) % 4)
    extra = supplemental(init_files)
    with initrd.open("ab") as f:
        require(f.write(padding + extra) == len(padding + extra), "short initramfs write")
        os.fsync(f.fileno())
    require(media.file_hash(initrd) == hashlib.sha256(prior + padding + extra).hexdigest(),
            "initial initramfs verification failed")
    publish(entry, ("\n".join(lines) + "\n").encode(), change=True)
    return protected


def write_root(root, early_files, plan, facts, status, options):
    """Keep the primary system as the only writer of the shared early boot chain."""
    context = {"schema": 1, "board": facts["board"], "chip": facts["chip"],
               "primary_esp": plan["primary"], "fedora_esp": plan["identity"]["efi"],
               "root_partuuid": plan["identity"]["root"]}
    settings = early_files | security.files() | {
        "/etc/aurora/installer-security.json": media.encoded(context),
        "/usr/libexec/aurora/installer-security": catalog.read(BASE / "security.py", MIB),
        "/etc/aurora/secondary/RECOVERY.txt": recovery.instructions(status),
        "/etc/dracut.conf.d/90-aurora-secondary-root.conf":
            ('install_items+=" ' + " ".join(sorted(early_files)) + ' "\n').encode("ascii"),
        "/etc/systemd/system/aurora-stage2-commit.service": b"",
        "/etc/systemd/system/aurora-stage2-guard.timer": b"",
        "/etc/systemd/system/aurora-stage2-guard.service": b"",
    }
    pending = child(root, "var/lib/aurora/firstboot/pending")
    marker_info = pending.stat()
    require(marker_info.st_uid == marker_info.st_gid == marker_info.st_size == 0
            and stat.S_IMODE(marker_info.st_mode) == 0o644 and list(pending.parent.iterdir()) == [pending],
            "expected only the empty first-boot pending marker")
    sysconfig = child(root, "etc/sysconfig/update-aura")
    old = catalog.read(sysconfig, 64 * 1024) if sysconfig.exists() else b""
    require(not re.search(rb"(?m)^\s*AURA_UPDATE_DISABLED=", old),
            "unexpected prior Stage 2 setting")
    publish(sysconfig, old + b"\n# The original OS owns the shared Stage 2.\nAURA_UPDATE_DISABLED=1\n",
            mode=0o644, change=sysconfig.exists())
    cmdline = child(root, "etc/kernel/cmdline", parents=True)
    if cmdline.exists():
        current = catalog.read(cmdline, 64 * 1024).decode("ascii").strip()
        options = protect(current) + " aurora.vendorfw=sha256:" + plan["vendor"]
    publish(cmdline, (options + "\n").encode("ascii"), mode=0o644, change=cmdline.exists())
    for name, data in settings.items():
        target = child(root, name.lstrip("/"), parents=True)
        publish(target, data, mode=0o755 if name == security.HELPER else 0o644)
    contexts = child(root, "etc/selinux/targeted/contexts/files/file_contexts")
    require(contexts.is_file(), "Fedora SELinux policy missing")
    # Restore file types from the new system's policy, including newly created directories.
    changed = {sysconfig, cmdline}
    for name in settings:
        path = root / name.lstrip("/")
        if name.startswith(BINDING + "/") or name in (SERVICE, security.HELPER):
            path = path.parent
        changed.add(path)
    media.run("setfiles", "-r", root, contexts, *sorted(changed))


def configure(esp, boot, root, archive, plan, doc, facts, status):
    """Finalize only after both OS images and the new FAT serial were read back."""
    init_files = early(plan)
    options = boot_config(boot, root, plan, init_files)
    write_root(root, init_files, plan, facts, status, options)
    objects = entries(archive, plan, doc, status)
    for name, data in objects.items():
        publish(child(esp, name, parents=True, fat=True), data)
    return {name: hashlib.sha256(value).hexdigest() for name, value in objects.items()}


def limine_entry(efi_uuid):
    """An optional menu item bound to the new ESP's GPT partition GUID."""
    require(catalog.canonical_uuid(efi_uuid), "invalid Fedora EFI partition identity")
    return ("/Aurora Fedora Remix\n"
            "    protocol: efi\n"
            f"    path: guid({efi_uuid}):/EFI/fedora/grubaa64.efi\n").encode("ascii")


def menu_entry(number, serial):
    """Offer only the Fedora loader on the disk from which GRUB is running."""
    require(type(number) is int and 1 <= number <= 128 and
            re.fullmatch("[A-F0-9]{4}-[A-F0-9]{4}", serial), "invalid boot selector")
    return ("""menuentry 'Aurora Fedora Remix' --id aurora-fedora-secondary {
  set aurora_disk=
  set aurora_volume=
  if regexp --set=1:aurora_disk '^[(]?([^,()]+),gpt[0-9]+[)]?$' "$root"; then
    set aurora_fedora="$aurora_disk,gpt@PART@"
    if probe --fs-uuid --set=aurora_volume "($aurora_fedora)"; then
      if [ "$aurora_volume" = "@SERIAL@" -a -f "($aurora_fedora)/aurora/install-ids" ]; then
        if chainloader "($aurora_fedora)/EFI/fedora/grubaa64.efi"; then
          boot
        fi
      fi
    fi
  fi
  echo "Fedora is unavailable on the expected disk. Select the original system."
}
""".replace("@PART@", str(number)).replace("@SERIAL@", serial)).encode("ascii")
