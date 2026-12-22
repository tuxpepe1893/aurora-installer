#!/usr/bin/env python3
"""Replays the fresh payload/ESP/Recovery finalize stage on a disk image.

Runs the disk stage and startup-container fill, then
aurora-fresh-payload with a synthetic release payload and metadata. Checks
the ESP files, signed app inventory, Stage 1 fill and Mach-O object, the
InstallData manifest/configuration, idempotence, and payload/metadata pin
refusals.

usage: fresh-payload-test.py PAYLOAD_TOOL STARTUP_TOOL DISK_STAGE_TOOL WORKDIR
"""

import errno
import hashlib
import importlib.util
import json
import os
import plistlib
import struct
import subprocess
import sys
import uuid
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("fit", os.path.join(HERE, "fresh-image-test.py"))
fit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fit)
spec = importlib.util.spec_from_file_location("fsi", os.path.join(HERE, "fresh-install-test.py"))
fsi = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fsi)
spec = importlib.util.spec_from_file_location("fst", os.path.join(HERE, "fresh-startup-test.py"))
fst = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fst)
wd = fit.wd
SS = fit.SS

BASE = 0xFFFFFE0007004000


def fail(msg):
    print("FAIL:", msg)
    sys.exit(1)


def le32(value):
    return struct.pack("<I", value)


def le64(value):
    return struct.pack("<Q", value)


def name16(name):
    return name.encode().ljust(16, b"\0")


def segment(name, offset, size):
    return (
        le32(0x19) + le32(72) + name16(name)
        + le64(BASE + offset) + le64(size) + le64(offset) + le64(size)
        + le32(1) + le32(1) + le32(0) + le32(0)
    )


def synthetic_stage1():
    raw = bytearray(b"stage1-head")
    raw += b"AURORA-S1-CFG01\0" + le32(1) + bytes(236) + bytes(4)
    raw += bytes(0x1000 - 8 - len(raw))
    raw += b"STACKBOT"
    assert len(raw) == 0x1000
    return bytes(raw)


def macho_object(raw):
    code = 0x10000
    info = code + len(raw)
    data = info + 0x4000
    linkedit = data + 0x4000
    registers = [0] * 34
    registers[16] = BASE + code
    registers[32] = BASE + 0x10800
    thread = (
        le32(5) + le32(16 + 34 * 8) + le32(6) + le32(0x44)
        + b"".join(le64(v) for v in registers)
    )
    commands = [
        segment("__TEXT", 0, 0x10000),
        segment("__TEXT_EXEC", code, len(raw)),
        segment("__PRELINK_INFO", data, 0x4000),
        segment("__LINKEDIT", linkedit, 0x4000),
        thread,
    ]
    payload = b"".join(commands)
    header = (
        le32(0xFEEDFACF) + le32(0x0100000C) + le32(0xC0000002) + le32(12)
        + le32(len(commands)) + le32(len(payload)) + le32(0) + le32(0)
    )
    body = bytearray(linkedit + 0x4000)
    body[:len(header) + len(payload)] = header + payload
    body[code:code + len(raw)] = raw
    return bytes(body)


def make_payload(d, boot_bytes, root_bytes):
    raw = synthetic_stage1()
    obj = macho_object(raw)
    app_info = plistlib.dumps({
        "CFBundleExecutable": "OmarchyRecovery",
        "CFBundleDisplayName": "Aurora Installer",
        "CFBundleIdentifier": "org.aurora.recovery",
        "CFBundlePackageType": "APPL",
        "OmarchyRecoveryBuildMode": "recovery",
        "OmarchyRecoveryDataLayout": "external-install-data-v1",
    })
    executable = b"#!/bin/sh\nexit 0\n"
    app_files = {
        "Contents/Info.plist": app_info,
        "Contents/MacOS/OmarchyRecovery": executable,
    }
    manifest = {
        "schema": 1,
        "buildMode": "recovery",
        "files": {
            name: {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}
            for name, data in app_files.items()
        },
    }
    members = {
        "boot.img": boot_bytes,
        "root.img": root_bytes,
        "aurora-volume.icns": b"ICNS-test-icon",
        "esp/aurora/stage1.bin": raw,
        "esp/aurora/stage1.macho": obj,
        "esp/m1n1/boot.bin": b"standard-stage2",
        "esp/m1n1/boot-j700.bin": b"j700-stage2",
        "esp/EFI/BOOT/BOOTAA64.EFI": b"MZ" + b"efi",
        "esp/aurora/recovery/omarchy-recovery-app.json": json.dumps(
            manifest, sort_keys=True, separators=(",", ":")).encode(),
    }
    for name, data in app_files.items():
        members["esp/aurora/recovery/Aurora Installer.app/" + name] = data
    meta = {
        "os_list": [{
            "omarchy_target": "apple-silicon-full-os",
            "name": "Aurora Test",
            "package": "payload.zip",
            "icon": "aurora-volume.icns",
            "layout_kind": "alarm-btrfs-v1",
            "installation_profile": "omarchy-hyprland",
            "recovery_gui": "omarchy-native-v1",
            "boot_object": "aura.bin",
            "next_object": "m1n1/boot.bin",
            "partitions": [
                {"name": "EFI", "type": "EFI", "size": "500M", "format": "fat",
                 "source": "esp", "copy_firmware": True, "copy_installer_data": True,
                 "volume_id": "0x4f4d5801"},
                {"name": "Boot", "type": "Linux", "size": "1G", "image": "boot.img"},
                {"name": "Root", "type": "Linux", "size": "30G", "image": "root.img",
                 "expand": True},
            ],
            "aurora_stage1": {
                "kind": "common-raw-v1", "qualified_machines": {"j700ap": ["27.2"]}},
            "aurora_stage2": {
                "kind": "board-file-v1",
                "board_members": {"j700ap": "esp/m1n1/boot-j700.bin"}},
            "aurora_macho_boot": {
                "kind": "padded-ctxr-v1",
                "stage1_member": "esp/aurora/stage1.macho",
                "confined_members": [],
            },
        }]
    }
    payload_path = os.path.join(d, "payload.zip")
    with zipfile.ZipFile(payload_path, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for name in sorted(members):
            archive.writestr(name, members[name])
    # Include the exact member bytes for the app manifest with no trailing newline.
    meta_path = os.path.join(d, "installer-data.json")
    with open(meta_path, "w") as f:
        json.dump(meta, f, sort_keys=True, separators=(",", ":"))
    return payload_path, meta_path, raw, obj


def pin(path):
    data = open(path, "rb").read()
    return {"source": path, "size": len(data), "sha256": hashlib.sha256(data).hexdigest()}


def run_payload(tool, d, request, vendorfw_dir=None, chip=0x8103):
    """Runs the payload stage on a Mac whose own chip is `chip`."""
    path = os.path.join(d, "payload-request.json")
    with open(path, "w") as f:
        json.dump(request, f)
    hardware = os.path.join(d, "payload-hardware.json")
    with open(hardware, "w") as f:
        json.dump({"chipID": chip, "boardID": 0, "compatible": ["J700AP", "apple,j700"]}, f)
    cmd = [tool, "--request", path, "--test-tools", os.path.join(d, "tools"),
           "--test-hardware", hardware]
    if vendorfw_dir is not None:
        cmd.extend(["--vendorfw-dir", vendorfw_dir])
    return subprocess.run(cmd, capture_output=True, text=True, timeout=600)


def check_preflight(disk_stage, d, disk, req, startup_req, payload_path, meta_path):
    """The disk stage checks every later stage's inputs and this Mac's
    identity, read-only, before it deletes macOS; then it runs."""
    tools = os.path.join(d, "tools")
    listing = plistlib.loads(subprocess.run(
        [os.path.join(tools, "diskutil"), "apfs", "list", "-plist"],
        capture_output=True, check=True).stdout)
    isc = next(v["APFSVolumeUUID"] for c in listing["Containers"] for v in c["Volumes"]
               if v["Name"] == "iSCPreboot")
    sfr = os.path.join(d, "vols", isc, "SFR/current")
    os.makedirs(sfr, exist_ok=True)

    def firmware(version):
        with open(os.path.join(sfr, "SystemVersion.plist"), "wb") as f:
            plistlib.dump({"ProductVersion": version}, f)

    hardware = {"chipID": startup_req["chipID"], "boardID": startup_req["boardID"],
                "compatible": [startup_req["deviceClass"].upper(), "J700AP", "AppleARM"]}
    payload_req = {**req, "disk": "disk0", "payload": pin(payload_path),
                   "metadata": pin(meta_path), "deviceIdentifier": "apple,j700",
                   "firmware": "27.2", "allowCustomBootArguments": True}

    def run(label, needle, startup=startup_req, payload=payload_req, hw=hardware,
            sfr_version="27.2", give=True, vendor=True):
        firmware(sfr_version)
        paths = {}
        for name, value in (("startup", startup), ("payload", payload), ("hardware", hw)):
            paths[name] = os.path.join(d, f"preflight-{name}.json")
            json.dump(value, open(paths[name], "w"))
        extra = ["--test-hardware", paths["hardware"]]
        if vendor:
            extra += ["--vendorfw-dir", vendorfw_dir]
        if give:
            extra += ["--startup-request", paths["startup"],
                      "--payload-request", paths["payload"]]
        before = disk.pread(0, 8 * fsi.SS)
        p = fsi.install(disk_stage, d, disk, phrase=fst.PHRASE, preflight=extra)
        if needle is None:
            if p.returncode or "Preflight passed" not in p.stdout:
                fail(f"{label}: {p.returncode}: {p.stdout}\n{p.stderr}")
            return
        if p.returncode != 2 or needle not in p.stderr or fst.state(d).get("log") \
                or disk.pread(0, 8 * fsi.SS) != before or "Nothing was changed" not in p.stderr:
            fail(f"{label}: {p.returncode}: {p.stdout}\n{p.stderr}")

    vendorfw_dir = os.path.join(d, "vendorfw")
    os.makedirs(vendorfw_dir, exist_ok=True)
    open(os.path.join(vendorfw_dir, "firmware.tar"), "wb").write(b"tar")
    open(os.path.join(vendorfw_dir, "firmware.cpio"), "wb").write(b"cpio")
    open(os.path.join(vendorfw_dir, "manifest.txt"), "wb").write(b"manifest\n")
    run("no later-stage requests", "weren’t given", give=False)
    run("no vendor firmware", "vendor firmware", vendor=False)
    run("payload with another digest", "pinned SHA-256",
        payload=dict(payload_req, payload=dict(payload_req["payload"], sha256="0" * 64)))
    run("metadata with another digest", "metadata",
        payload=dict(payload_req, metadata=dict(payload_req["metadata"], sha256="0" * 64)))
    run("payload pinning another root image", "another root image",
        payload=dict(payload_req, root=payload_req["boot"]))
    run("restore image that isn't there", "",
        startup=dict(startup_req, image=os.path.join(d, "missing.ipsw")))
    run("restore identity for another build", "",
        startup=dict(startup_req, manifestSHA256="0" * 64))
    run("another chip", "chip", hw=dict(hardware, chipID=hardware["chipID"] + 1))
    run("another board", "board", hw=dict(hardware, boardID=hardware["boardID"] + 1))
    run("another device", "apple,j700",
        hw=dict(hardware, compatible=[startup_req["deviceClass"].upper()]))
    run("another system firmware", "system firmware", sfr_version="26.0")
    run("unqualified release firmware", "", payload=dict(payload_req, firmware="26.0"),
        sfr_version="26.0")
    run("all inputs usable", None)


def main():
    payload_tool, startup, disk_stage, workdir = sys.argv[1:5]
    os.makedirs(workdir, exist_ok=True)
    d, disk = fsi.setup(workdir, "payload", fit.table_bytes("j473"))
    # Small deterministic boot/root images, with the exact pins in the request.
    boot_data, boot_sha = fit.payload("boot.img", 1 << 20)
    root_data, root_sha = fit.payload("root.img", 1 << 20)
    req_path = os.path.join(d, "request.json")
    req = json.load(open(req_path))
    for role, data, digest in (("boot", boot_data, boot_sha), ("root", root_data, root_sha)):
        path = os.path.join(d, role + ".img")
        open(path, "wb").write(data)
        req[role] = {"source": path, "size": len(data), "sha256": digest}
    json.dump(req, open(req_path, "w"))
    startup_req = fst.startup_request(d)
    payload_path, meta_path, raw, obj = make_payload(d, boot_data, root_data)
    check_preflight(disk_stage, d, disk, req, startup_req, payload_path, meta_path)
    p = fst.run_startup(startup, d, startup_req)
    if p.returncode:
        fail(f"startup fill: {p.returncode}: {p.stdout}\n{p.stderr}")
    tools = os.path.join(d, "tools")
    codesign = os.path.join(tools, "codesign")
    open(codesign, "w").write(
        "#!/bin/sh\n"
        "for arg in \"$@\"; do app=\"$arg\"; done\n"
        "if find \"$app\" -name '.aurora-fresh-*' -print -quit | grep -q .; then exit 1; fi\n"
        "exit 0\n")
    os.chmod(codesign, 0o700)
    payload_pin = pin(payload_path)
    meta_pin = pin(meta_path)
    request = {
        **req,
        "disk": "disk0",
        "payload": payload_pin,
        "metadata": meta_pin,
        "deviceIdentifier": "apple,j700",
        "firmware": "27.2",
        "executeWindow": False,
        "allowCustomBootArguments": True,
    }
    vendorfw_dir = os.path.join(d, "vendorfw")
    os.makedirs(os.path.join(vendorfw_dir, "u-boot/asmedia"), exist_ok=True)
    open(os.path.join(vendorfw_dir, "firmware.tar"), "wb").write(b"tar")
    open(os.path.join(vendorfw_dir, "firmware.cpio"), "wb").write(b"cpio")
    open(os.path.join(vendorfw_dir, "manifest.txt"), "wb").write(b"manifest\n")
    open(os.path.join(vendorfw_dir, "u-boot/asmedia/asm2214a-apple.bin"), "wb").write(b"uboot")
    p = run_payload(payload_tool, d, request)
    if p.returncode != 2 or "--vendorfw-dir" not in p.stderr:
        fail(f"missing vendorfw-dir refusal: {p.returncode} {p.stdout}\n{p.stderr}")
    # Firmware updates add an Update volume to a filled startup container,
    # which then has macOS's System-plus-Update shape. The stages after the
    # disk stage still plan the disk, on their journal's word.
    late = fst.state(d)
    stub = next(u for u, kind in late["kinds"].items() if kind == "stub")
    late["stubVolumes"][stub].append(
        {"uuid": "0D0C0B0A-0908-4706-8504-030201000F0E", "name": "Update", "roles": ["Update"],
         "group": None})
    json.dump(late, open(os.path.join(d, "state.json"), "w"))
    # The boot object is this Mac's chip's, whatever the request says.
    before = fst.state(d).get("log")
    for label, bad, chip in (
            ("a request for the other boot object", dict(request, executeWindow=True), 0x8103),
            ("a request naming another chip", dict(request, chipID=0x8132), 0x8103),
            ("a chip that needs the other boot object", request, 0x8132)):
        p = run_payload(payload_tool, d, bad, vendorfw_dir=vendorfw_dir, chip=chip)
        if p.returncode != 2 or "another chip or boot object" not in p.stderr \
                or fst.state(d).get("log") != before:
            fail(f"{label}: {p.returncode} {p.stdout}\n{p.stderr}")
    silent = {k: v for k, v in request.items() if k != "executeWindow"}
    p = run_payload(payload_tool, d, silent, vendorfw_dir=vendorfw_dir)
    if p.returncode:
        fail(f"payload stage: {p.returncode}\n{p.stdout}\n{p.stderr}")
    state = fst.state(d)
    stub = next(u for u, kind in state["kinds"].items() if kind == "stub")
    vols = {v["roles"][0]: v for v in state["stubVolumes"][stub]}
    # Locate the ESP volume uuid from the fake diskutil state through its entry.
    entries = disk.entries()
    esp_entry = sorted(entries, key=lambda e: e[1]["first"])[2][1]
    esp_root = os.path.join(d, "esp", esp_entry["uuid"])

    def read_esp(rel):
        return open(os.path.join(esp_root, rel), "rb").read()

    if read_esp("m1n1/boot.bin") != b"j700-stage2":
        fail("selected board Stage 2 wasn't written to ESP m1n1/boot.bin")
    if read_esp("EFI/BOOT/BOOTAA64.EFI") != b"MZefi":
        fail("EFI payload missing")
    if read_esp("vendorfw/firmware.tar") != b"tar" or read_esp("vendorfw/manifest.txt") != b"manifest\n":
        fail("ESP vendor firmware missing")
    system = os.path.join(d, "vols", vols["System"]["uuid"])

    def read_sys(rel):
        return open(os.path.join(system, rel), "rb").read()

    if read_sys(".VolumeIcon.icns") != b"ICNS-test-icon":
        fail("System icon differs")
    app = os.path.join(system, "Aurora Installer.app")
    if not os.path.isfile(os.path.join(app, "Contents/MacOS/OmarchyRecovery")):
        fail("Recovery executable missing")
    if os.stat(os.path.join(app, "Contents/MacOS/OmarchyRecovery")).st_mode & 0o111 == 0:
        fail("Recovery executable is not executable")
    filled_raw = read_sys("Finish Installation.app/Contents/Resources/boot.bin")
    if filled_raw == raw or b"m1n1/boot.bin" not in filled_raw:
        fail("Stage 1 was not filled with the ESP and Stage 2 path")
    filled_obj = read_sys("Finish Installation.app/Contents/Resources/boot.macho")
    if filled_obj == obj or len(filled_obj) != len(obj):
        fail("Mach-O Stage 1 object was not filled")
    install = os.path.join(system, "Aurora/Recovery/InstallData")
    config = json.load(open(os.path.join(install, "install-config.json")))
    if (config.get("schema") != 2 or config.get("bootMode") != "macho-standard"
            or config.get("stage2Path") != "m1n1/boot.bin"
            or config.get("bootstrap", "missing") is not None
            or config.get("allowCustomBootArguments") is not True):
        fail(f"install-config.json invalid: {config}")
    if config.get("groupUUID") != vols["Data"]["group"].upper():
        fail("install-config group differs")
    if config.get("systemUUID") != vols["System"]["uuid"].upper():
        fail("install-config System UUID differs")
    manifest = json.load(open(os.path.join(install, "AuraPayloads/manifest.json")))
    required = {"raw/aura-raw.bin", "raw/boot.bin", "macho/aura-boot.macho",
                "vendorfw/firmware.tar", "vendorfw/firmware.cpio",
                "vendorfw/manifest.txt"}
    if manifest.get("schema") != 2 or manifest.get("defaultMode") != "macho-standard" \
            or not required.issubset(manifest.get("files", {})) \
            or manifest.get("nestedVirtualization") is not False:
        fail(f"AuraPayloads manifest invalid: {manifest}")
    if open(os.path.join(install, "AuraPayloads/raw/boot.bin"), "rb").read() != b"j700-stage2":
        fail("raw/boot.bin differs")
    if open(os.path.join(install, "AuraPayloads/raw/aura-raw.bin"), "rb").read() != filled_raw:
        fail("raw/aura-raw.bin differs")
    journal = json.load(open(os.path.join(
        d, "vols", vols["Data"]["uuid"], "Aurora/Recovery/State/fresh-payload.json")))
    if journal.get("complete") is not True:
        fail("payload journal not complete")
    before = state["log"]
    p = run_payload(payload_tool, d, request, vendorfw_dir=vendorfw_dir)
    if p.returncode or state["log"] != before:
        fail(f"second payload run: {p.returncode} {p.stdout}\n{p.stderr}")
    executable = os.path.join(app, "Contents/MacOS/OmarchyRecovery")
    stale = os.path.join(app, "Contents/MacOS", f".aurora-fresh-{uuid.uuid4()}")
    # Killed before rename: a stray temporary in the Recovery app must not
    # break the strict signature check on retry.
    os.unlink(executable)
    open(stale, "wb").write(b"partial")
    os.chmod(stale, 0o600)
    p = run_payload(payload_tool, d, request, vendorfw_dir=vendorfw_dir)
    if p.returncode or os.path.exists(stale) \
            or os.stat(executable).st_mode & 0o777 != 0o755:
        fail(f"retry after interrupted write: {p.returncode} {p.stdout}\n{p.stderr}")
    # Killed after rename before the mode was set: a retry repairs the mode.
    os.chmod(executable, 0o600)
    p = run_payload(payload_tool, d, request, vendorfw_dir=vendorfw_dir)
    if p.returncode or os.stat(executable).st_mode & 0o777 != 0o755:
        fail(f"retry after mode loss: {p.returncode} {p.stdout}\n{p.stderr}")
    bad = dict(request, payload=dict(payload_pin, sha256="0" * 64))
    p = run_payload(payload_tool, d, bad, vendorfw_dir=vendorfw_dir)
    if p.returncode != 2 or "pinned SHA-256" not in p.stderr:
        fail(f"wrong payload pin: {p.returncode} {p.stderr}")
    bad = dict(request, metadata=dict(meta_pin, sha256="0" * 64))
    p = run_payload(payload_tool, d, bad, vendorfw_dir=vendorfw_dir)
    if p.returncode != 2 or "metadata" not in p.stderr:
        fail(f"wrong metadata pin: {p.returncode} {p.stderr}")
    print("fresh-payload-test: PASS")
    print("  ESP files, signed Recovery app, Stage 1/Mach-O fill, InstallData config/manifest,")
    print("  idempotent rerun and pin refusals verified.")


if __name__ == "__main__":
    main()
