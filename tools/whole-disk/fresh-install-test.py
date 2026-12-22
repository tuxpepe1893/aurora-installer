#!/usr/bin/env python3
"""Runs aurora-fresh-install (the Recovery disk stage, built with
-D FRESH_WHOLE_DISK_TEST) against disk images, with fresh_fake_diskutil.py
playing diskutil, newfs_msdos, nvram and bputil on the J473's factory table.

Checks: the dry run changes nothing; without the typed phrase nothing
changes; a full run lays out iSC/stub/EFI/Boot/Root/System Recovery with the
EFI formatted FAT32 and both images written and verified; the installation
stopped right after every command it runs resumes to the same layout with
its journal kept, and after a restart of recoveryOS (working journal gone,
volumes unmounted) from the copy on the startup container; with every copy
gone it refuses, and the documented clean-up works; a wrong image digest
stops it, and a corrected run after a restart finishes; macOS's own Recovery,
an unconfirmed Recovery, Find My on and unreadable NVRAM refuse before the
phrase; the image test's Apple-container checks hold throughout.

usage: fresh-install-test.py TOOL GPT WORKDIR   (GPT as for fresh-image-test.py)
"""

import hashlib
import importlib.util
import json
import os
import shutil
import stat
import subprocess
import sys
from pathlib import Path

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("fit", os.path.join(HERE, "fresh-image-test.py"))
fit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fit)
wd = fit.wd
SS = fit.SS


def fail(msg):
    print("FAIL:", msg)
    sys.exit(1)


def setup(workdir, name, lba):
    d = os.path.join(workdir, name)
    os.makedirs(d)
    disk = fit.Disk(os.path.join(d, "disk.img"), lba)
    state = {"kinds": {}}
    for _, x in disk.entries():
        if x["type"] == wd.ISC:
            state["kinds"][x["uuid"]] = "isc"
        elif x["type"] == wd.RECOVERY:
            state["kinds"][x["uuid"]] = "sfr"
        elif x["uuid"] == disk.macos_uuid:
            state["kinds"][x["uuid"]] = "macos"
    json.dump(state, open(os.path.join(d, "state.json"), "w"))
    tools = os.path.join(d, "tools")
    os.makedirs(tools, exist_ok=True)
    for prog in ("diskutil", "newfs_msdos", "nvram", "bputil", "mount", "system_profiler",
                 "curl"):
        p = os.path.join(tools, prog)
        with open(p, "w") as f:
            if prog == "curl":
                # Disk-image runs use local images; an https image must fail
                # before macOS is deleted rather than reaching the network.
                f.write("#!/bin/sh\nexit 7\n")
            else:
                f.write(f"#!/bin/sh\nexec python3 -I {HERE}/fresh_fake_diskutil.py "
                        f"{disk.path} {d}/state.json {prog} \"$@\"\n")
        os.chmod(p, stat.S_IRWXU)
    images = {}
    for role in ("boot", "root"):
        data, pin = fit.payload(role + ".img", 64 << 20)
        path = os.path.join(d, role + ".img")
        with open(path, "wb") as f:
            f.write(data)
        images[role] = {"source": path, "size": len(data), "sha256": pin}
    req = dict(fit.REQUEST, disk="disk0", espLabel="EFI - AUROR", espVolumeID="0x4f4d5801",
               boot=images["boot"], root=images["root"])
    with open(os.path.join(d, "request.json"), "w") as f:
        json.dump(req, f)
    return d, disk


def durable(d):
    """The journal's copy on the startup container's volume, if any."""
    vols = os.path.join(d, "vols")
    found = [os.path.join(vols, v, "Aurora/Recovery/State/fresh-whole-disk.json")
             for v in (os.listdir(vols) if os.path.isdir(vols) else [])]
    return [f for f in found if os.path.exists(f)]


def restart(d, keep_durable=True):
    """recoveryOS restarted: its own files (the working journal) are gone and
    nothing is mounted. The startup container's files stay unless told."""
    j = os.path.join(d, "journal.json")
    if os.path.exists(j):
        os.unlink(j)
    s = state(d)
    s["mounted"] = []
    json.dump(s, open(os.path.join(d, "state.json"), "w"))
    if not keep_durable:
        for f in durable(d):
            os.unlink(f)


def install(binary, d, disk, phrase="remove macos and all its data", dry=False, preflight=None):
    """Runs the disk stage. These cases carry no release, so the read-only
    check of the later stages' inputs is skipped unless `preflight` gives the
    arguments for it (fresh-payload-test.py covers that check)."""
    j = os.path.join(d, "journal.json")
    cmd = [binary, "--request", os.path.join(d, "request.json"), "--journal", j,
           "--test-tools", os.path.join(d, "tools"), "--test-image", disk.path]
    cmd.extend(["--test-skip-preflight"] if preflight is None else preflight)
    if dry:
        cmd.append("--dry-run")
    return subprocess.run(cmd, input=phrase + "\n", capture_output=True, text=True, timeout=600)


def state(d):
    return json.load(open(os.path.join(d, "state.json")))


def set_state(d, key, value):
    s = state(d)
    s[key] = value
    json.dump(s, open(os.path.join(d, "state.json"), "w"), indent=0)


def set_crash(d, word):
    set_state(d, "crash", word)


def cleanup_case(d):
    shutil.rmtree(d, ignore_errors=True)


def check_done(disk, label):
    ents = sorted((x for _, x in disk.entries()), key=lambda x: x["first"])
    types = [fit.TYPES[x["type"]] for x in ents]
    if types != ["Apple_APFS_ISC", "Apple_APFS", "EFI", "Linux Filesystem", "Linux Filesystem",
                 "Apple_APFS_Recovery"]:
        fail(f"{label}: layout {types}")
    for a, b in zip(ents, ents[1:]):
        if a["last"] + 1 != b["first"]:
            fail(f"{label}: gap at LBA {a['last']}")
    raw = disk.table()["entries"]
    for i, x in disk.entries():
        if x["uuid"] in disk.apple and bytes(raw[i]) != disk.apple[x["uuid"]]:
            fail(f"{label}: Apple entry changed")
    if disk.apple_hashes() != disk.apple_marks:
        fail(f"{label}: iSC or System Recovery data changed")
    esp = ents[2]
    boot = disk.pread(esp["first"] * SS, 512)
    if boot[82:90] != b"FAT32   " or boot[510:512] != b"\x55\xaa":
        fail(f"{label}: EFI partition isn't FAT32")
    if boot[67:71] != bytes.fromhex("01584d4f"):
        fail(f"{label}: EFI volume ID {boot[67:71].hex()}")
    for role, x in (("boot", ents[3]), ("root", ents[4])):
        data, pin = fit.payload(role + ".img", 64 << 20)
        if hashlib.sha256(disk.pread(x["first"] * SS, len(data))).hexdigest() != pin:
            fail(f"{label}: {role} contents")
    return [(t, x["first"], x["last"]) for t, x in zip(types, ents)]


def refuse_pin(binary, d, disk, request, role, label):
    """A completed role must match before any command, image or journal write."""
    def snapshot():
        journals = [Path(d, "journal.json"), *map(Path, durable(d))]
        return (state(d)["log"], os.stat(disk.path).st_mtime_ns,
                {path: path.read_bytes() for path in journals if path.exists()})

    Path(d, "request.json").write_text(json.dumps(request))
    before = snapshot()
    p = install(binary, d, disk, phrase="")
    if p.returncode != 2 or role + ".img" not in p.stderr or snapshot() != before:
        fail(f"{label}: {p.returncode} {p.stdout} {p.stderr}")


def check_image_pins(binary, d, disk, lines):
    request = Path(d, "request.json")
    req = json.loads(request.read_text())
    working = Path(d, "journal.json")
    saved = Path(durable(d)[0])
    original = saved.read_bytes()
    # The two fixtures have different data and valid pins for the same size.
    # Swap one at a time without changing the requested partition layout.
    restart(d)
    refuse_pin(binary, d, disk, dict(req, root=req["boot"]), "root", "different root image")
    lines.append("after restart: changed root.img of the same size refused before writes")
    wrong_size = dict(req["root"], size=req["root"]["size"] - SS)
    refuse_pin(binary, d, disk, dict(req, root=wrong_size), "root", "different root size")
    lines.append("unchanged digest with a different image size refused")
    saved.rename(working)
    refuse_pin(binary, d, disk, dict(req, boot=req["root"]), "boot", "different boot image")
    lines.append("working journal only: changed boot.img of the same size refused before writes")
    # A valid working copy cannot override an incomplete durable journal.
    journal = json.loads(original)
    del journal["imagePins"]["root"]
    saved.write_text(json.dumps(journal))
    refuse_pin(binary, d, disk, req, "root", "missing root pin")
    del journal["imagePins"]
    saved.write_text(json.dumps(journal))
    refuse_pin(binary, d, disk, req, "boot", "legacy journal")
    lines.append("missing root pin and older journal without pins both refused")
    saved.write_bytes(original)
    check_done(disk, "after refused releases")
    # The same image can come from a different location with upper-case hex.
    boot = dict(req["boot"], source="unavailable", sha256=req["boot"]["sha256"].upper())
    request.write_text(json.dumps(dict(req, boot=boot)))
    p = install(binary, d, disk, phrase="")
    if p.returncode or "Writing " in p.stdout:
        fail(f"same image at another source: {p.returncode} {p.stdout} {p.stderr}")
    request.write_text(json.dumps(req))
    lines.append("same size and digest at another source resumed without writing")


def main():
    binary, gpt_path, workdir = sys.argv[1:4]
    lba = fit.table_bytes(gpt_path)
    lines = []

    d, disk = setup(workdir, "full", lba)
    before = disk.pread(0, 8 * SS)
    p = install(binary, d, disk, dry=True)
    if p.returncode or "Dry run" not in p.stdout or disk.pread(0, 8 * SS) != before:
        fail(f"dry run: {p.returncode} {p.stdout} {p.stderr}")
    lines.append("dry run: plan printed, table unchanged")
    p = install(binary, d, disk, phrase="no")
    if p.returncode == 0 or disk.pread(0, 8 * SS) != before or state(d).get("log"):
        fail(f"wrong phrase went ahead: {p.stdout} {p.stderr}")
    lines.append(f"wrong phrase: exit {p.returncode}, no command run, table unchanged")
    p = install(binary, d, disk)
    if p.returncode:
        fail(f"full run exit {p.returncode}: {p.stdout}\n{p.stderr}")
    golden = check_done(disk, "full run")
    commands = state(d)["log"]
    lines.append("full run: " + " | ".join(commands))
    for t, a, b in golden:
        lines.append(f"  {t:22} LBA {a:>9} .. {b:>9}")
    p = install(binary, d, disk)
    if p.returncode or state(d)["log"] != commands:
        fail(f"second run changed something: {state(d)['log']}")
    lines.append("run again on the finished disk: nothing to do, no command run")
    if len(durable(d)) != 1:
        fail(f"journal not kept on the startup container: {durable(d)}")
    check_image_pins(binary, d, disk, lines)
    # A finished (or used) disk: nothing may be formatted or written, and no
    # phrase is asked. Mark root and check it survives.
    root = sorted((x for _, x in disk.entries()), key=lambda x: x["first"])[4]
    disk.pwrite(root["first"] * SS, b"USED ROOT".ljust(SS, b"\0"))
    restart(d)
    p = install(binary, d, disk, phrase="")
    if p.returncode or state(d)["log"] != commands or \
            disk.pread(root["first"] * SS, 9) != b"USED ROOT":
        fail(f"finished disk after a restart: {p.returncode} {p.stderr}")
    lines.append("finished, used disk after a restart: journal read from the startup container, "
                 "nothing to do, root untouched")
    # A journal on the startup container that names another container.
    j = json.load(open(durable(d)[0]))
    real = j["created"]["stub"]
    j["created"]["stub"] = "0F0F0F0F-0F0F-0F0F-0F0F-0F0F0F0F0F0F"
    json.dump(j, open(durable(d)[0], "w"))
    restart(d)
    p = install(binary, d, disk, phrase="")
    if p.returncode != 2 or state(d)["log"] != commands or \
            disk.pread(root["first"] * SS, 9) != b"USED ROOT":
        fail(f"foreign journal on the startup container: {p.returncode} {p.stderr}")
    lines.append("journal on the startup container naming another container: refused (exit 2), "
                 "no command run")
    j["created"]["stub"] = real
    json.dump(j, open(durable(d)[0], "w"))
    restart(d, keep_durable=False)
    p = install(binary, d, disk, phrase="")
    if p.returncode != 2 or state(d)["log"] != commands or \
            disk.pread(root["first"] * SS, 9) != b"USED ROOT":
        fail(f"finished disk without journal: {p.returncode} {p.stderr}")
    lines.append("finished, used disk with no journal anywhere: refused (exit 2), "
                 "nothing formatted or written")
    cleanup_case(d)

    # Stop right after each command, then resume: with the journal kept,
    # after a restart of recoveryOS, and with every copy of it gone.
    words = ["deleteContainer", "addPartition apfs", "addPartition %EFI%",
             "addPartition %Linux%", "newfs_msdos"]
    for word in words:
        for how in ("kept", "restart", "lost"):
            d, disk = setup(workdir, f"crash-{word.replace(' ', '-').replace('%', '')}-{how}", lba)
            set_crash(d, word)
            p = install(binary, d, disk)
            if p.returncode == 0:
                fail(f"crash at {word} not seen")
            before_log = list(state(d)["log"])
            if how != "kept":
                restart(d, keep_durable=how == "restart")
            p = install(binary, d, disk)
            # The stub's addPartition is the one command after which no copy
            # of the journal is on the disk yet.
            refused = word != "deleteContainer" and (how == "lost" or word == "addPartition apfs")
            if how == "kept" or not refused:
                if p.returncode:
                    fail(f"resume after {word} ({how}): {p.stdout}\n{p.stderr}")
                got = check_done(disk, f"resume after {word}")
                if got != golden:
                    fail(f"resume after {word}: layout differs")
                log = state(d)["log"]
                deletes = [c for c in log if c.startswith("deleteContainer")]
                if len(deletes) != 1:
                    fail(f"resume after {word}: macOS deleted {len(deletes)} times")
                what = {"kept": "with its journal", "restart": "after a restart",
                        "lost": "with every journal gone"}[how]
                lines.append(f"stopped right after {word}, resumed {what}: same layout, "
                             f"macOS deleted once ({len(log)} commands)")
                cleanup_case(d)
                continue
            # A partition on the disk that no journal says this installation
            # made is never written: refused, nothing run.
            if p.returncode != 2 or state(d)["log"] != before_log:
                fail(f"no journal after {word} ({how}): {p.returncode} {state(d)['log']} {p.stderr}")
            what = "restart" if how == "restart" else "every journal gone"
            if word != "addPartition apfs":
                lines.append(f"stopped right after {word}, {what}: refused (exit 2), no command run")
                cleanup_case(d)
                continue
            # The clean-up the refusal names, then a fresh run finishes.
            stub = next(x for _, x in disk.entries() if x["type"] == wd.APFS)
            hint = f"diskutil apfs deleteContainer {stub['uuid']}"
            if hint not in p.stderr:
                fail(f"refusal after the stub's addPartition doesn't name the clean-up: {p.stderr}")
            tools = os.path.join(d, "tools", "diskutil")
            c = subprocess.run([tools, "apfs", "deleteContainer", stub["uuid"]],
                               capture_output=True, text=True)
            if c.returncode:
                fail(f"clean-up: {c.stderr}")
            p = install(binary, d, disk)
            if p.returncode or check_done(disk, f"after clean-up ({how})") != golden:
                fail(f"run after the clean-up ({how}): {p.stdout}\n{p.stderr}")
            lines.append(f"stopped right after {word}, {what}: refused (exit 2), no command run, "
                         "names the clean-up; after it a new run finishes, same layout")
            cleanup_case(d)

    # Before the phrase, with nothing run: macOS's own Recovery (paired with
    # macOS), a Recovery bputil can't vouch for, Find My on, unreadable NVRAM.
    for key, value, label, needle in (
            ("recovery", "macos", "run from macOS's own Recovery", "macOS’s own Recovery"),
            ("recovery", "garbled", "bputil without a pairing answer", "didn’t confirm"),
            ("recovery", "fail", "bputil failing", "couldn’t report"),
            ("nvram", {"fmm-mobileme-token-FMM": "token"}, "Find My on", "Find My is on"),
            ("nvram", {"7C436110-AB2A-4BBB-A880-FE41995C9F82:fmm-mobileme-token-FMM": "token"},
             "Find My on (GUID-prefixed variable)", "Find My is on"),
            ("nvram", "fail", "NVRAM unreadable", "isn’t known whether Find My"),
            ("activationLock", "activation_lock_enabled", "Activation Lock on", "Find My is on"),
            ("activationLock", "fail", "hardware profile unreadable",
             "Activation Lock is off")):
        d, disk = setup(workdir, "refuse-" + "".join(c if c.isalnum() else "-" for c in label), lba)
        set_state(d, key, value)
        before = disk.pread(0, 8 * SS)
        p = install(binary, d, disk)
        if p.returncode != 2 or disk.pread(0, 8 * SS) != before or state(d).get("log") \
                or needle not in p.stderr or "to continue" in p.stdout:
            fail(f"{label}: {p.returncode} {p.stdout} {p.stderr}")
        lines.append(f"{label}: refused before the phrase (exit 2), no command run")
        cleanup_case(d)

    # A recoveryOS whose hardware profile has no Activation Lock entry, or that
    # has no system_profiler at all, is decided by its firmware variables.
    for label in ("Activation Lock status missing", "no system_profiler"):
        d, disk = setup(workdir, "nvram-only-" + label.replace(" ", "-"), lba)
        if label == "no system_profiler":
            os.unlink(os.path.join(d, "tools", "system_profiler"))
        else:
            set_state(d, "activationLock", "")
        p = install(binary, d, disk)
        if p.returncode:
            fail(f"{label}: {p.returncode} {p.stdout} {p.stderr}")
        lines.append(f"{label}: decided by NVRAM, installs")
        cleanup_case(d)

    # A wrong digest stops before the journal marks root as written.
    d, disk = setup(workdir, "bad-digest", lba)
    req = json.load(open(os.path.join(d, "request.json")))
    good = req["root"]["sha256"]
    req["root"]["sha256"] = "0" * 64
    json.dump(req, open(os.path.join(d, "request.json"), "w"))
    p = install(binary, d, disk)
    if p.returncode != 1 or "SHA-256" not in p.stderr:
        fail(f"bad digest: {p.returncode} {p.stderr}")
    for f in [os.path.join(d, "journal.json")] + durable(d):
        j = json.load(open(f))
        if "root" in j["written"] or "boot" not in j["written"]:
            fail(f"bad digest: journal {f} says written {j['written']}")
        if set(j["imagePins"]) != {"boot"}:
            fail(f"bad digest: journal {f} must pin only boot.img")
    # As if the download failed and the Mac restarted: the journal on the
    # startup container carries the run on.
    restart(d)
    req["root"]["sha256"] = good
    refuse_pin(binary, d, disk, dict(req, boot=req["root"]), "boot", "new boot before root retry")
    lines.append("changed boot.img refused before retrying the unfinished root.img")
    json.dump(req, open(os.path.join(d, "request.json"), "w"))
    p = install(binary, d, disk)
    if p.returncode or check_done(disk, "after bad digest") != golden:
        fail(f"retry after bad digest: {p.stderr}")
    if [c for c in state(d)["log"] if c.startswith("newfs_msdos")] != ["newfs_msdos disk0s3"]:
        fail(f"retry after bad digest formatted again: {state(d)['log']}")
    lines.append("wrong root.img digest: stopped (exit 1, root not marked written); after a "
                 "restart, a retry with the right pin finished from the journal on the startup "
                 "container, same layout, EFI not formatted again")
    cleanup_case(d)

    # A disk that already holds Aurora beside macOS refuses.
    d, disk = setup(workdir, "refuse", lba)
    t = disk.table()
    mac = next(x for _, x in disk.entries() if x["uuid"] == disk.macos_uuid)
    import struct

    def shrink(ents, _t):
        out = []
        for e in ents:
            if e[:16] != wd.ZERO_GUID and wd.entry_info(e)["uuid"] == disk.macos_uuid:
                e = bytearray(e)
                struct.pack_into("<Q", e, 40, mac["last"] - (8 << 30) // SS)
                e = bytes(e)
            out.append(e)
        return out
    disk.edit(shrink)
    disk.edit(lambda ents, _t: wd.gpt_apply(
        ents, SS, [("add", (mac["last"] - (8 << 30) // SS + 1) * SS, 8 << 30, wd.LINUX, "",
                    "36D0EBB8-8585-473E-8ACF-0E63AA658687")],
        t["primary"]["first"], t["primary"]["last"]))
    before = disk.pread(0, 8 * SS)
    p = install(binary, d, disk)
    if p.returncode != 2 or disk.pread(0, 8 * SS) != before or state(d).get("log"):
        fail(f"extra partition: {p.returncode} {p.stderr}")
    lines.append("Linux partition beside macOS: refused (exit 2), no command run")
    cleanup_case(d)
    print("\n".join(lines))
    print(f"fresh-install-test: PASS ({len(lines)} lines)")


if __name__ == "__main__":
    main()
