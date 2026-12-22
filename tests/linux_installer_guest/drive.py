# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Unprivileged QEMU driver. The only writable disk is a new, sparse file."""
import hashlib
import json
import os
from pathlib import Path
import re
import resource
import selectors
import shutil
import socket
import stat
import struct
import subprocess
import sys
import time

DISK = Path("/lab/fixture.img")
IMAGE = Path("/in/media.img")
TMP = Path("/tmp")
ROOT = Path("/src")
QMP = TMP / "power.sock"
MIB = 1 << 20


def prepare(manifest_pin, runtime_pin, rekey):
    """Start after space.py's separate resize test, with its exact promised gap."""
    table, sample = model.fixture()
    entries = space._entries(table, space.plan(table, sample)["intent"])
    expected = space._expected_table(table, entries)
    facts = dict(sample["identity"]["firmware"], group=sample["identity"]["group"],
                 os_firmware="13.5")
    apple = {}
    with DISK.open("x+b") as disk:
        disk.truncate((table["backup"]["my"] + 1) * 4096)
        disk.seek(450)
        disk.write(b"\xee\xff\xff\xff" + struct.pack("<II", 1, table["backup"]["my"]))
        disk.seek(510)
        disk.write(b"\x55\xaa")
        disk.flush()
        gpt = target.Disk(disk.fileno(), 4096)
        target.wd.gpt_store(gpt, table, entries)
        assert gpt.table() == expected
        rows = target.row_map(expected)
        assert len(rows) == 7 and rows[-1]["start"] // MIB * MIB - rows[-2]["end"] == 48 << 30
        stub = [(name, role, facts["group"] if group else None, encrypted)
                for name, role, group, encrypted in fx.STUB_VOLUMES]
        for index, layout in ((0, fx.ISC_VOLUMES), (2, stub), (6, fx.RECOVERY_VOLUMES)):
            data = fx.container(layout)
            offset = rows[index]["start"]
            disk.seek(offset)
            disk.write(data)
            apple[offset] = data
        disk.flush()
        os.fsync(disk.fileno())
    media.inspect_image(IMAGE)
    data = json.loads(media.run("sfdisk", "--json", IMAGE))["partitiontable"]["partitions"][1]
    root = TMP / "root"
    root.mkdir()
    _, drivers = live._import_runtime(TMP, Path("/in/runtime.zip"), runtime_pin)
    live._embed(root, ROOT)
    init = Path("tools/linux-installer/live_init.py")
    live._copy(ROOT / init, root / "opt/aurora" / init)
    live._copy(ROOT / "tests/linux_installer_guest/init.py", root / "init")
    (root / "init").chmod(0o755)
    # A valid newc archive containing just a marker. No firmware or executable.
    (TMP / "vendorfw").mkdir()
    (TMP / "vendorfw/marker").write_bytes(b"synthetic fixture\n")
    vendor = subprocess.run(["cpio", "--quiet", "-o", "-H", "newc", "--owner=0:0"], cwd=TMP,
                            input=b"vendorfw/marker\n", capture_output=True, check=True).stdout
    (root / "marker.cpio").write_bytes(vendor)
    case = {"rekey": rekey, "facts": facts, "rows": rows, "drivers": drivers, "pin": manifest_pin,
            "media": data["uuid"].lower(), "vendor": hashlib.sha256(vendor).hexdigest(),
            "gpt": [hashlib.sha256(raw).hexdigest() for raw in entries[:7]]}
    (root / "case.json").write_text(json.dumps(case))
    (root / "etc").mkdir()
    (root / "etc/os-release").write_text('ID=aurora-live\nPRETTY_NAME="Synthetic ARM64 test"\n')
    live._archive(root, TMP / "config.zst", devices=False)
    with (TMP / "test.zst").open("xb") as out:
        for name in ("runtime.zst", "config.zst"):
            with (TMP / name).open("rb") as src:
                shutil.copyfileobj(src, out)
            out.write(bytes(-out.tell() % 4))
    return case, apple


def verify(case, apple, staged=False):
    """Check both GPTs and all original entries, including simulated APFS data."""
    with DISK.open("rb") as disk:
        table = target.Disk(disk.fileno(), 4096).table()
        for offset, expected in apple.items():
            disk.seek(offset)
            assert disk.read(len(expected)) == expected
    assert case["gpt"] == [hashlib.sha256(raw).hexdigest() for raw in table["entries"][:7]]
    rows = target.row_map(table)
    assert [r["number"] for r in rows] == [1, 2, 3, 4, 5, 6, 8, 9, 10, 7]
    types = [target.STAGING] * 3 if staged else list(target.TYPES)
    assert [r["type"] for r in rows[-4:-1]] == types
    return rows


def qemu(stage):
    assert stat.S_ISREG(DISK.lstat().st_mode) and DISK.stat().st_nlink == 1
    accel, cpu = ("kvm", "host") if Path("/dev/kvm").exists() else ("tcg", "max")
    flags = ",readonly=on" if stage == "evidence" else ",cache=writeback,discard=unmap,detect-zeroes=unmap"
    args = ["qemu-system-aarch64", "-machine", "virt,gic-version=3,acpi=off", "-accel", accel,
            "-cpu", cpu, "-smp", "2", "-m", "2048", "-no-user-config", "-nodefaults", "-no-reboot",
            "-display", "none", "-nic", "none", "-serial", "stdio", "-monitor", "none",
            "-device", "virtio-rng-pci", "-drive", f"file={DISK},format=raw,if=none,id=target{flags}",
            "-device", "virtio-blk-pci,drive=target,serial=AURORA-KDE-TEST-A,"
                       "logical_block_size=4096,physical_block_size=4096"]
    if stage in ("firstboot", "secondboot", "thirdboot"):
        return args
    if stage != "evidence":
        args.extend(["-drive", f"file={IMAGE},format=raw,if=none,id=installer,readonly=on",
                     "-device", "virtio-blk-pci,drive=installer,serial=AURORA-KDE-TEST-B"])
    return args + ["-kernel", TMP / "vmlinuz", "-initrd", TMP / "test.zst",
                   "-append", live.CMDLINE + " aurora_guest_deploy=" + stage]


def debug(image, command):
    result = subprocess.run(["debugfs", "-R", command, image], capture_output=True, check=True)
    assert len(result.stderr.splitlines()) == 1 and result.stderr.startswith(b"debugfs ")
    return result.stdout.decode()


def read_bls(boot, vendor):
    """Read only the synthetic Boot partition. Extract only the BLS-selected pair."""
    length = boot["end"] - boot["start"]
    assert 512 * MIB <= length <= 2048 * MIB and length % MIB == 0
    image = TMP / "boot.img"
    with image.open("wb") as out, DISK.open("rb") as disk:
        out.truncate(length)
        disk.seek(boot["start"])
        empty = bytes(MIB)
        for start in range(0, length, MIB):
            data = disk.read(MIB)
            assert len(data) == MIB
            if data != empty:
                out.seek(start)
                out.write(data)
    listing = debug(image, "ls -p /loader/entries").splitlines()
    entry, = (line.split("/")[5] for line in listing if ".conf/" in line)
    assert re.fullmatch(r"[A-Za-z0-9_.+-]+\.conf", entry)
    lines = debug(image, "cat /loader/entries/" + entry).splitlines()

    def field(key):
        value, = (line[len(key) + 1:] for line in lines if line.startswith(key + " "))
        return value

    version = field("version")
    assert re.fullmatch(r"[A-Za-z0-9_.+-]{1,100}\.aarch64", version)
    kernel, initrd = field("linux"), field("initrd").removesuffix(" $tuned_initrd")
    assert kernel == "/vmlinuz-" + version and initrd == "/initramfs-" + version + ".img"
    options = field("options")
    args = options.split()
    assert len([arg for arg in args if arg.startswith("root=UUID=")]) == 1
    assert all(args.count(arg) == 1 for arg in (*security.KERNEL_ARGS, "rootflags=subvol=root",
                                              "aurora.vendorfw=sha256:" + vendor))
    assert not any(k.startswith(("init=", "rdinit=", "systemd.unit=")) for k in args)
    for item, dest in ((kernel, TMP / "kernel"), (initrd, TMP / "initrd")):
        dest.unlink(missing_ok=True)
        debug(image, f"dump {item} {dest}")
        assert MIB < dest.stat().st_size < 256 * MIB
    image.unlink()
    return options


def fedora(stage, case, rows):
    args = qemu(stage)
    options = read_bls(rows[-3], case["vendor"])
    if case["rekey"]:
        # The supported text wizard owns tty1 and never prints its recovery
        # display to the serial console. Keep every boot and security binding.
        args.extend(["-device", "virtio-gpu-pci,xres=1280,yres=800", "-device", "virtio-keyboard-pci"])
        options = " ".join(arg for arg in options.split() if arg not in ("quiet", "rhgb", "splash"))
        if "console=tty0" not in options.split():
            options += " console=tty0"
        if stage == "firstboot":
            options += " aurora.firstboot=text"
    if stage in ("secondboot", "thirdboot"):
        # The initramfs was rebuilt during encryption. Require the installed
        # bindings and the exact guard from this checkout to have survived it.
        def read(name):
            return subprocess.check_output(["lsinitrd", "-f", name, TMP / "initrd"])

        for index, name in ((3, "primary"), (-4, "esp"), (-3, "boot"), (-2, "root")):
            assert read("etc/aurora/secondary/" + name) == rows[index]["uuid"].encode()
        assert read("etc/aurora/secondary/secondary.sh") == (ROOT / "tools/linux-installer/secondary.sh").read_bytes()
        unit = read("etc/systemd/system/aurora-initrd-root.service.d/20-secondary.conf")
        assert b"ExecStartPre=/usr/bin/bash /etc/aurora/secondary/secondary.sh" in unit
    # Relay the original ESP and policy in a generic virt tree. Keep the real
    # machine type, root compatible list and installed kernel options intact.
    dtb = TMP / "virt.dtb"
    for _ in range(3):
        result = subprocess.run(args[:2] + [args[2] + ",dumpdtb=" + str(dtb)] + args[3:],
                                capture_output=True, timeout=30)
        if result.returncode == 0:
            break
        if b"KVM_CREATE_VM" not in result.stderr:
            raise RuntimeError("could not prepare the QEMU virt tree")
        time.sleep(2)
    else:
        raise RuntimeError("KVM could not allocate the QEMU virt tree")
    subprocess.run(["fdtput", "-t", "s", dtb, "/chosen", "aurora,efi-system-partition",
                    case["facts"]["primary"]], check=True)
    subprocess.run(["fdtput", "-c", dtb, "/chosen/aurora,boot-security"], check=True)
    subprocess.run(["fdtput", "-t", "s", dtb, "/chosen/aurora,boot-security", "policy", "off"], check=True)
    QMP.unlink(missing_ok=True)
    return args + ["-kernel", TMP / "kernel", "-initrd", TMP / "initrd", "-dtb", dtb,
                   "-append", options + " console=ttyAMA0,115200 systemd.show_status=1 "
                   "systemd.journald.forward_to_console=yes loglevel=5",
                   "-qmp", f"unix:{QMP},server=on,wait=off"]


def booted(output, first):
    conversion = (b"encrypting in place", b"conversion finished")
    if not first and any(marker in output for marker in conversion):
        raise RuntimeError("the second boot retried encryption")
    required = (b"Aurora secondary boot verified", b"Reached target graphical.target",
                b"Startup finished", b"login:")
    return all(marker in output for marker in required + (conversion if first else ()))


def powerdown(proc):
    """Request normal shutdown, draining serial output to avoid a blocked pipe."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as q:
        q.settimeout(10)
        q.connect(str(QMP))
        q.recv(4096)
        q.sendall(b'{"execute":"qmp_capabilities"}\n')
        q.recv(4096)
        q.sendall(b'{"execute":"system_powerdown"}\n')
        q.recv(4096)
    try:
        proc.communicate(timeout=60)
    except subprocess.TimeoutExpired:
        # Some virt machines have no power-key handler. The next test is
        # still required to start on the resulting abruptly stopped disk.
        print("No power-key shutdown, checking restart after power loss", flush=True)


def observe(stage, args, setup):
    """Never forward the guest console, account prompts, or identifiers."""
    print("Running isolated ARM64 guest", stage, flush=True)
    end = time.monotonic() + (1800 if "kvm" in args else 7200)
    marker = ("PASS GUEST " + stage).encode()
    boot = stage in ("firstboot", "secondboot", "thirdboot")
    sent = False
    log = b""
    with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as proc, selectors.DefaultSelector() as selector:
        selector.register(proc.stdout, selectors.EVENT_READ)
        try:
            while time.monotonic() < end:
                if setup and proc.poll() is None and setup.exercise(stage, log, proc):
                    if booted(log, stage == "firstboot"):
                        print("PASS owner setup or manual disk unlock, graphical target and login prompt", flush=True)
                        setup.shutdown(proc)
                        return
                if not selector.select(1):
                    continue
                chunk = os.read(proc.stdout.fileno(), 65536)
                if not chunk:
                    break
                log += chunk
                if len(log) > 4 * MIB:
                    raise RuntimeError("excessive guest console output")
                if b"STOP GUEST" in log:
                    reason = re.search(rb"STOP GUEST ([a-z_]+\.py:[0-9]+)", log)
                    raise RuntimeError("guest stopped " + (reason[1].decode() if reason else "early"))
                if any(token in log for token in (b"Kernel panic -", b"You are in emergency mode",
                                                  b"secondary boot refused", b"[FAILED]",
                                                  b"Press Enter for maintenance", b"Dracut Emergency Shell")):
                    raise RuntimeError("guest reported a startup failure")
                if boot:
                    if not setup and booted(log, stage == "firstboot"):
                        print("PASS secondary boot verification, graphical target and login prompt", flush=True)
                        powerdown(proc)
                        return
                    continue
                if not sent and stage != "evidence":
                    plan = re.search(rb"READY SYNTHETIC PLAN ([0-9a-f]{12})\r?\n", log)
                    if plan and b"Type INSTALL " + plan[1] + b" to write" in log[plan.end():]:
                        proc.stdin.write(b"INSTALL " + plan[1] + b"\n")
                        proc.stdin.flush()
                        sent = True
                if stage == "interrupted":
                    # Boot has already been written and read back. Stop QEMU
                    # before Root completes, with both staging GPTs durable.
                    if sent and b"Writing and verifying root.img on new partition 10." in log:
                        return
                elif marker in log and (sent or stage == "evidence"):
                    assert b"PASS GUEST MENUS AND X509" in log
                    print("PASS GRUB, Limine and certificate-bound Recovery checker readback", flush=True)
                    return
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(15)
                except subprocess.TimeoutExpired:
                    proc.kill()
    if b"KVM_CREATE_VM" in log and len(log) < 2048:
        return "retry-kvm"
    signals = (b"qemu-system-aarch64:", b"failed to initialize kvm", b"cannot allocate memory",
               b"Booting Linux", b"Aurora secondary boot verified", b"conversion finished",
               b"Reached target graphical.target", b"login:")
    progress = [signal.decode() for signal in signals if signal.lower() in log.lower()]
    raise RuntimeError(f"{stage} incomplete, QEMU status {proc.returncode}, observed {progress}")


def run(stage, args, setup=None):
    for _ in range(3):
        if observe(stage, args, setup) != "retry-kvm":
            return
        # Retry only a failed KVM_CREATE_VM before any guest code ran.
        time.sleep(2)
    raise RuntimeError("KVM could not allocate the guest")


def main(mode, manifest_pin, runtime_pin):
    assert mode in ("direct", "interrupted", "rekey")
    case, apple = prepare(manifest_pin, runtime_pin, mode == "rekey")
    attempt = "interrupted" if mode == "interrupted" else "direct"
    run(attempt, qemu(attempt))
    if mode == "interrupted":
        verify(case, apple, staged=True)
        print("PASS interrupted GPTs have three staged partitions and preserve the primary", flush=True)
        run("resume", qemu("resume"))
    rows = verify(case, apple)
    setup = wizard.Wizard(QMP, not Path("/dev/kvm").exists()) if case["rekey"] else None
    stages = ("firstboot", "secondboot", "thirdboot") if setup else ("firstboot", "secondboot")
    for stage in stages:
        run(stage, fedora(stage, case, rows), setup)
        assert verify(case, apple) == rows
        if setup and stage == "firstboot":
            run("evidence", qemu("evidence"))
            print("PASS finished rekey journal and temporary slot retirement", flush=True)
    run("evidence", qemu("evidence"))
    assert verify(case, apple) == rows
    if setup:
        print("PASS repeat unlock and stable third boot", flush=True)
        assert setup.clean_stops == len(stages), "some guest shutdowns were incomplete"
    print("PASS", mode, "deployment, encrypted first boot, repeat boot and primary preservation", flush=True)


if __name__ == "__main__":
    if not __debug__ or not os.geteuid() or Path.cwd() != Path("/lab") or Path("/sys/block").exists():
        raise SystemExit("use the isolated test launcher")
    os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    assert not list(Path("/lab").iterdir())
    assert not any(stat.S_ISBLK(p.stat().st_mode) for p in Path("/dev").iterdir())
    assert all(stat.S_ISREG(p.lstat().st_mode) for p in (IMAGE, Path("/in/runtime.zip")))
    sys.path[:0] = ["/src/tests", "/src/tools/linux-installer"]
    from linux_installer_guest import wizard
    import live
    import linux_target as target
    import media
    import security
    import space
    import test_linux_space as model
    import whole_disk_fixtures as fx

    main(*sys.argv[1:])
