#!/usr/bin/env python3
"""A stand-in for diskutil, newfs_msdos, nvram and bputil on one disk image,
for fresh-install-test.py. Only what aurora-fresh-install calls:

  diskutil list -plist disk0 | info -plist (ID | VOLUME-UUID | MOUNTPOINT) | apfs list -plist
           apfs listVolumeGroups -plist | apfs deleteContainer REF | mount [readOnly] VOLUME-UUID
           addPartition PREDECESSOR (apfs LABEL | %EFI% %noformat% | %Linux% %noformat%) BYTES
           apfs changeVolumeRole DEVICE D | rename DEVICE NAME
           apfs addVolume REF apfs NAME -role S|B|R [-groupWith DEVICE]
  newfs_msdos -F 32 -v LABEL [-I ID] /dev/rdisk0sN
  nvram -x -p
  mount -u -w MOUNTPOINT
  system_profiler SPHardwareDataType -xml
  bputil -d -v GROUP

Partition N is GPT entry N. The APFS view (which container holds which
volumes) lives in STATE beside the image. A startup container made by
addPartition holds one volume named LABEL, mounted at once, whose files are
the directory vols/VOLUME-UUID beside STATE; STATE["mounted"] lists the
mounted volumes (a restart of recoveryOS empties it, the files stay).
STATE["crash"], when set to a command word, makes that command do its work
and then exit 137, as if Recovery stopped right after the change; it is then
cleared. STATE["nvram"] is the firmware variables nvram prints ("fail": nvram
fails). STATE["activationLock"] is the Activation Lock status system_profiler
reports ("fail": it fails; default disabled). STATE["recovery"] is which recoveryOS bputil describes: "system"
(the default; not paired with macOS), "macos" (macOS's own, paired),
"garbled" (output without the fields) or "fail".

usage: fresh_fake_diskutil.py IMAGE STATE (diskutil|newfs_msdos|nvram|bputil|mount|system_profiler) ARGS...
"""

import json
import os
import plistlib
import subprocess
import sys
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import aurora_whole_disk as wd  # noqa: E402

SS = 4096
TYPES = {wd.ISC: "Apple_APFS_ISC", wd.APFS: "Apple_APFS", wd.RECOVERY: "Apple_APFS_Recovery",
         wd.EFI: "EFI", wd.LINUX: "Linux Filesystem"}
ADD = {"apfs": wd.APFS, "%EFI%": wd.EFI, "%Linux%": wd.LINUX}
VOLS = {"isc": [("iSCPreboot", "Preboot"), ("xART", "xART"), ("Hardware", "Hardware")],
        "sfr": [("Recovery", "Recovery")],
        "macos": [("Macintosh HD", "System"), ("Data", "Data"), ("Preboot", "Preboot"),
                  ("Recovery", "Recovery"), ("Update", "Update"), ("VM", "VM")]}


def die(msg, code=1):
    sys.stderr.write(msg + "\n")
    sys.exit(code)


def table(image):
    size = os.path.getsize(image)
    io = wd.FileIO(image)
    try:
        return wd.gpt_load(io, SS, size), size
    finally:
        io.close()


def entries(image):
    t, _ = table(image)
    return [(i, wd.entry_info(e)) for i, e in enumerate(t["entries"]) if e[:16] != wd.ZERO_GUID]


def store(image, fn):
    t, _ = table(image)
    ents = fn([bytes(e) for e in t["entries"]], t)
    io = wd.FileIO(image)
    try:
        wd.gpt_store(io, t, ents)
    finally:
        io.close()


def out(obj):
    sys.stdout.buffer.write(plistlib.dumps(obj))


def u5(*parts):
    return str(uuid.uuid5(uuid.NAMESPACE_OID, "/".join(parts))).upper()


def main():
    image, state_path, prog, *args = sys.argv[1:]
    state = json.load(open(state_path))
    parts = entries(image)
    by_id = {f"disk0s{i + 1}": x for i, x in parts}

    def crash(word):
        if state.get("crash") == word:
            state["crash"] = None
            json.dump(state, open(state_path, "w"))
            die("stand-in stopped right after " + word, 137)

    if prog == "newfs_msdos":
        dev = args[-1]
        ident = dev.removeprefix("/dev/r")
        x = by_id.get(ident)
        if not x or x["type"] != wd.EFI:
            die(f"newfs_msdos: {dev} is not an EFI partition here")
        label = args[args.index("-v") + 1]
        vid = args[args.index("-I") + 1] if "-I" in args else None
        size = (x["last"] + 1 - x["first"]) * SS
        tmp = image + ".fat"
        with open(tmp, "wb") as f:
            f.truncate(size)
        cmd = ["mkfs.vfat", "-F", "32", "-n", label, tmp]
        if vid:
            cmd[1:1] = ["-i", vid.removeprefix("0x")]
        subprocess.run(cmd, check=True, capture_output=True)
        fd = os.open(image, os.O_RDWR)
        try:
            with open(tmp, "rb") as f:
                data = f.read()
            done = 0
            while done < len(data):
                written = os.pwrite(fd, data[done:], x["first"] * SS + done)
                if written <= 0:
                    die("newfs_msdos: short write to the image")
                done += written
            os.fsync(fd)
        finally:
            os.close(fd)
        os.unlink(tmp)
        state.setdefault("log", []).append("newfs_msdos " + ident)
        json.dump(state, open(state_path, "w"))
        crash("newfs_msdos")
        return

    kinds = state["kinds"]
    if prog == "mount":
        # mount -u -w MOUNTPOINT: every stand-in volume is already writable.
        if args[:2] != ["-u", "-w"] or len(args) != 3 or not os.path.isdir(args[2]):
            die(f"mount: unsupported {args}")
        return
    if prog == "system_profiler":
        if args != ["SPHardwareDataType", "-xml"] or state.get("activationLock") == "fail":
            die("system_profiler: can't read the hardware data")
        status = state.get("activationLock", "activation_lock_disabled")
        out([{"_items": [{"activation_lock_status": status} if status else {}]}])
        return
    if prog == "nvram":
        if args != ["-x", "-p"] or state.get("nvram") == "fail":
            die("nvram: can't read the firmware variables")
        # Variables are strings in STATE; nvram prints most as data.
        out({k: v.encode() for k, v in (state.get("nvram") or {"boot-args": "-v"}).items()})
        return
    if prog == "bputil":
        mac = [x for x in by_id.values() if kinds.get(x["uuid"]) == "macos"]
        if args[:2] != ["-d", "-v"] or not mac or args[2] != u5("data", mac[0]["uuid"]):
            die(f"bputil: no policy for {args}")
        which = state.get("recovery", "system")
        if which == "fail":
            die("bputil: failed to communicate with the policy service")
        text = {"system": "Current OS environment: one true recoveryOS\n"
                          "OS Type                                       : macOS\n"
                          "OS Pairing Status                             : Not Paired\n",
                "macos": "Current OS environment: one true recoveryOS\n"
                         "OS Type                                       : macOS\n"
                         "OS Pairing Status                             : Paired\n",
                "garbled": "This build of bputil prints something else\n"}[which]
        sys.stdout.write(text)
        return
    labels = state.setdefault("labels", {})
    mounted = state.setdefault("mounted", [])
    esp_mounted = state.setdefault("espMounted", [])
    stub_vols = state.setdefault("stubVolumes", {})

    def part_number(ident):
        return int(ident.rsplit("s", 1)[1])

    def container_ref(ident):
        return "disk" + str(10 + part_number(ident))

    def stub_volume_list(ident, x):
        if x["uuid"] not in stub_vols:
            vid = u5(labels[x["uuid"]], x["uuid"])
            stub_vols[x["uuid"]] = [{
                "uuid": vid, "name": labels[x["uuid"]], "roles": [],
                "group": None, "device": container_ref(ident) + "s1"}]
        for i, v in enumerate(stub_vols[x["uuid"]]):
            v.setdefault("device", container_ref(ident) + "s" + str(i + 1))
            v.setdefault("encryption", False)
            v.setdefault("locked", False)
        return stub_vols[x["uuid"]]

    def volumes(ident, x):
        kind = kinds.get(x["uuid"])
        if kind == "stub":
            return [
                {"APFSVolumeUUID": v["uuid"], "Name": v["name"], "Roles": list(v["roles"]),
                 "DeviceIdentifier": v["device"],
                 "Encryption": bool(v.get("encryption", False)),
                 "Locked": bool(v.get("locked", False))}
                for v in stub_volume_list(ident, x)]
        return [{"APFSVolumeUUID": u5("data", x["uuid"]) if role == "Data" else u5(name, x["uuid"]),
                 "Name": name, "Roles": [role]} for name, role in VOLS[kind]]

    def files(vid):
        # STATE's mountPoints places a volume elsewhere, as a restart does.
        if vid in state.get("mountPoints", {}):
            return state["mountPoints"][vid]
        return os.path.join(os.path.dirname(os.path.abspath(state_path)), "vols", vid)

    def ensure_volume_root(vid):
        path = files(vid)
        os.makedirs(path, exist_ok=True)
        os.chmod(path, 0o755)
        return path

    def find_stub_volume(spec, by_device=False):
        for ident, x in by_id.items():
            if kinds.get(x["uuid"]) != "stub":
                continue
            for v in stub_volume_list(ident, x):
                if (by_device and v["device"] == spec) or (not by_device and v["uuid"] == spec):
                    return ident, x, v
        return None

    def find_container_ref(ref):
        for ident, x in by_id.items():
            if kinds.get(x["uuid"]) == "stub" and (
                    container_ref(ident) == ref or x["uuid"] == ref.upper()):
                return ident, x
        return None

    all_volumes = {v["APFSVolumeUUID"]: dict(v, APFSContainerReference=container_ref(ident))
                   for ident, x in by_id.items() if kinds.get(x["uuid"]) for v in volumes(ident, x)}
    if args[:2] == ["list", "-plist"] and args[2:] == ["disk0"]:
        out({"AllDisksAndPartitions": [{
            "DeviceIdentifier": "disk0", "Content": "GUID_partition_scheme",
            "Partitions": [{"DeviceIdentifier": k} for k in sorted(by_id, key=lambda k: by_id[k]["first"])]}]})
    elif args[:2] == ["info", "-plist"]:
        ident = args[2]
        if os.path.isabs(ident):
            matches = [vid for vid in mounted if vid in all_volumes and files(vid) == ident]
            if len(matches) != 1 or not os.path.isdir(ident):
                die(f"Could not identify a mounted volume at {ident}")
            ident = matches[0]
        if ident == "disk0":
            out({"DeviceIdentifier": "disk0", "Size": table(image)[1], "Internal": True})
        elif ident in all_volumes:
            v = all_volumes[ident]
            info = {"VolumeUUID": ident, "DiskUUID": ident, "VolumeName": v["Name"],
                    "APFSContainerReference": v["APFSContainerReference"],
                    "MountPoint": files(ident) if ident in mounted else "",
                    "DeviceIdentifier": v.get("DeviceIdentifier") or ""}
            for _, x in by_id.items():
                kind = kinds.get(x["uuid"])
                if kind == "stub":
                    for sv in stub_volume_list(_, x):
                        if sv["uuid"] == ident:
                            info["APFSVolumeGroupID"] = sv.get("group") or ""
                elif kind == "macos" and v["Name"] in ("Macintosh HD", "Data"):
                    if v["Name"] == "Data" or v["Name"] == "Macintosh HD":
                        info["APFSVolumeGroupID"] = u5("data", x["uuid"])
            out(info)
        elif ident in by_id:
            x = by_id[ident]
            info = {"DeviceIdentifier": ident, "ParentWholeDisk": "disk0",
                    "DiskUUID": x["uuid"], "Content": TYPES[x["type"]],
                    "PartitionMapPartitionOffset": x["first"] * SS,
                    "Size": (x["last"] + 1 - x["first"]) * SS}
            if x["type"] == wd.EFI and ident in esp_mounted:
                root = os.path.join(os.path.dirname(os.path.abspath(state_path)), "esp",
                                    x["uuid"])
                os.makedirs(root, exist_ok=True)
                info.update({"MountPoint": root, "ReadOnlyVolume": False,
                             "VolumeName": labels.get(x["uuid"], "EFI")})
            out(info)
        else:
            die(f"Could not find disk: {ident}")
    elif args[:3] == ["apfs", "list", "-plist"]:
        cs = []
        for ident, x in by_id.items():
            kind = kinds.get(x["uuid"])
            if not kind:
                continue
            vols = volumes(ident, x)
            cs.append({"APFSContainerUUID": u5("c", x["uuid"]), "ContainerReference":
                       container_ref(ident), "PhysicalStores": [{"DeviceIdentifier": ident}],
                        "Volumes": vols})
        out({"Containers": cs})
    elif args[:3] == ["apfs", "listVolumeGroups", "-plist"]:
        groups = []
        for ident, x in by_id.items():
            if kinds.get(x["uuid"]) == "macos":
                groups.append({"APFSVolumeGroupUUID": u5("data", x["uuid"]), "Volumes": [
                    {"DiskUUID": u5("Macintosh HD", x["uuid"])},
                    {"DiskUUID": u5("data", x["uuid"])}]})
            elif kinds.get(x["uuid"]) == "stub":
                by_group = {}
                for v in stub_volume_list(ident, x):
                    if v.get("group"):
                        by_group.setdefault(v["group"], []).append({"DiskUUID": v["uuid"]})
                for gid, members in by_group.items():
                    groups.append({"APFSVolumeGroupUUID": gid, "Volumes": members})
        out({"Containers": [{"VolumeGroups": groups}]})
    elif args[:2] == ["apfs", "updatePreboot"] and len(args) >= 3:
        state.setdefault("log", []).append("updatePreboot")
        json.dump(state, open(state_path, "w"))
    elif args[:2] == ["apfs", "unlockVolume"] and "-verify" in args \
            and "-stdinpassphrase" in args:
        # APFS itself checks the owner's password: STATE["passphrase"].
        given = sys.stdin.readline().rstrip("\n")
        if state.get("passphrase") is None or given != state["passphrase"]:
            die("Passphrase incorrect or user does not exist")
        print("Passphrase valid")
    elif args[:2] == ["apfs", "unlockVolume"] and "-stdinpassphrase" in args:
        if len(args) < 3 or args[2] not in all_volumes:
            die(f"unlockVolume: unknown volume {args[2] if len(args) > 2 else ''}")
        if "-user" not in args or args[args.index("-user") + 1] != "disk":
            die("unlockVolume: the stand-in only unlocks the Disk user")
        vol = args[2]
        given = sys.stdin.readline().rstrip("\n")
        hit = find_stub_volume(vol)
        if not hit or not hit[2].get("encryption", False):
            die("unlockVolume: the volume is not encrypted")
        if state.get("diskPassphrase") is None or given != state["diskPassphrase"]:
            die("Passphrase incorrect or user does not exist")
        hit[2]["locked"] = False
        if vol not in mounted:
            ensure_volume_root(vol)
            mounted.append(vol)
        print("Unlocked and mounted APFS Volume")
        state.setdefault("log", []).append("unlockVolume " + vol)
        json.dump(state, open(state_path, "w"))
        crash("unlockVolume")
        return
    elif args[:2] == ["apfs", "encryptVolume"]:
        if state.get("encryptVolumeFails"):
            die("encryptVolume: stand-in failed")
        if len(args) < 3:
            die("encryptVolume: missing volume")
        hit = find_stub_volume(args[2], by_device=True) or find_stub_volume(args[2])
        if not hit:
            die(f"encryptVolume: unknown volume {args[2]}")
        if "-user" not in args or args[args.index("-user") + 1] != "disk":
            die("encryptVolume: the stand-in only creates the Disk user")
        if "-stdinpassphrase" not in args:
            die("encryptVolume: a passphrase is required")
        if hit[2].get("encryption", False):
            die("encryptVolume: the volume is already encrypted")
        secret = sys.stdin.readline().rstrip("\n")
        if not secret:
            die("encryptVolume: an empty passphrase")
        hit[2]["encryption"] = True
        hit[2]["locked"] = False
        state["diskPassphrase"] = secret
        print("Background encryption is ongoing; the Disk user is available.")
        state.setdefault("log", []).append("encryptVolume " + args[2])
        json.dump(state, open(state_path, "w"))
        crash("encryptVolume")
        return
    elif args[:2] == ["apfs", "listUsers"] and len(args) == 4 and "-plist" in (args[2], args[3]):
        vol = args[3] if args[2] == "-plist" else args[2]
        if vol not in all_volumes:
            die(f"apfs listUsers: unknown volume {vol}")
        out({"Users": state.get("users", [])})
    elif args[:2] == ["apfs", "deleteContainer"]:
        ref = args[2]
        # A container reference (diskN) or the partition's GPT UUID.
        hit = [x for ident, x in by_id.items() if kinds.get(x["uuid"]) and (
            "disk" + str(10 + int(ident.rsplit("s", 1)[1])) == ref or x["uuid"] == ref.upper())]
        if len(hit) != 1 or kinds[hit[0]["uuid"]] not in ("macos", "stub"):
            die(f"deleteContainer: {ref} is not an APFS container here")
        target = hit[0]["uuid"]
        store(image, lambda ents, t: [bytes(wd.ENTRY) if e[:16] != wd.ZERO_GUID
                                      and wd.entry_info(e)["uuid"] == target else e for e in ents])
        del kinds[target]
        stub_vols.pop(target, None)
        state.setdefault("log", []).append("deleteContainer " + ref)
        json.dump(state, open(state_path, "w"))
        crash("deleteContainer")
    elif args[:1] == ["addPartition"]:
        pred, kind, size = args[1], args[2], int(args[-1])
        if pred not in by_id or kind not in ADD:
            die(f"addPartition: bad arguments {args}")
        start = (by_id[pred]["last"] + 1) * SS
        nxt = [x["first"] * SS for x in by_id.values() if x["first"] * SS >= start]
        if size == 0:
            # As diskutil does: size 0 takes all the free space that follows.
            if not nxt:
                die("addPartition: no partition bounds the free space after " + pred)
            size = min(nxt) - start
        if nxt and start + size > min(nxt):
            die("addPartition: not enough free space after " + pred)
        state["n"] = state.get("n", 0) + 1
        uid = u5("new", str(state["n"]))
        t, _ = table(image)
        store(image, lambda ents, _t: wd.gpt_apply(
            ents, SS, [("add", start, size, ADD[kind], args[3] if kind == "apfs" else "", uid)],
            t["primary"]["first"], t["primary"]["last"]))
        if kind == "apfs":
            kinds[uid] = "stub"
            labels[uid] = args[3]
            stub_vols.pop(uid, None)
            x = {"first": start // SS, "last": (start + size) // SS - 1, "uuid": uid,
                 "type": wd.APFS}
            # Create the initial volume lazily with the container's device name.
            part = next(pident for pident, px in by_id.items() if px["uuid"] == uid) \
                if any(px["uuid"] == uid for px in by_id.values()) else None
            if part is None:
                # addPartition just wrote the entry; derive its slot from layout.
                slot = next(i + 1 for i, px in entries(image) if px["uuid"] == uid)
                part = "disk0s" + str(slot)
                by_id[part] = x
            vid = u5(args[3], uid)
            stub_vols[uid] = [{
                "uuid": vid, "name": args[3], "roles": [], "group": None,
                "device": container_ref(part) + "s1"}]
            ensure_volume_root(vid)
            mounted.append(vid)
        state.setdefault("log", []).append("addPartition " + kind)
        json.dump(state, open(state_path, "w"))
        crash("addPartition " + kind)
    elif args[:2] == ["mount", "readOnly"] and len(args) == 3 and args[2] in all_volumes:
        if args[2] not in mounted:
            ensure_volume_root(args[2])
            mounted.append(args[2])
    elif args[:1] == ["mount"] and len(args) == 2:
        if args[1] in all_volumes:
            if any(v["uuid"] == args[1] and v.get("locked")
                   for vs in stub_vols.values() for v in vs):
                die(f"mount: {args[1]} is locked")
            if args[1] not in mounted:
                ensure_volume_root(args[1])
                mounted.append(args[1])
        elif args[1] in by_id and by_id[args[1]]["type"] == wd.EFI:
            x = by_id[args[1]]
            os.makedirs(os.path.join(os.path.dirname(os.path.abspath(state_path)), "esp",
                                     x["uuid"]), exist_ok=True)
            if args[1] not in esp_mounted:
                esp_mounted.append(args[1])
        else:
            die(f"Unable to find disk for {args[1]}")
    elif args[:1] == ["unmount"] and len(args) == 2 and args[1] in all_volumes:
        if args[1] not in mounted:
            die(f"unmount: {args[1]} is not mounted")
        mounted.remove(args[1])
        state.setdefault("log", []).append("unmount " + all_volumes[args[1]]["Name"])
    elif args[:2] == ["apfs", "changeVolumeRole"] and len(args) == 4 and args[3] == "D":
        hit = find_stub_volume(args[2], by_device=True)
        if not hit or hit[2]["roles"]:
            die(f"changeVolumeRole: {args[2]} is not an unroled volume")
        hit[2]["roles"] = ["Data"]
        state.setdefault("log", []).append("changeVolumeRole")
        json.dump(state, open(state_path, "w"))
        crash("changeVolumeRole")
        return
    elif args[:1] == ["rename"] and len(args) == 3:
        hit = find_stub_volume(args[1], by_device=True)
        if not hit:
            die(f"rename: unknown volume {args[1]}")
        hit[2]["name"] = args[2]
        state.setdefault("log", []).append("rename")
        json.dump(state, open(state_path, "w"))
        crash("rename")
        return
    elif args[:2] == ["apfs", "addVolume"] and len(args) >= 7 and args[2] != "":
        ident, x = find_container_ref(args[2])
        vols = stub_volume_list(ident, x)
        name = args[4]
        role = args[args.index("-role") + 1] if "-role" in args else ""
        group_with = args[args.index("-groupWith") + 1] if "-groupWith" in args else None
        roles = {"S": ["System"], "B": ["Preboot"], "R": ["Recovery"]}.get(role, [])
        new_uuid = u5("volume", x["uuid"], name, str(len(vols)))
        device = container_ref(ident) + "s" + str(len(vols) + 1)
        group = None
        if group_with:
            hit = find_stub_volume(group_with, by_device=True)
            if not hit:
                die(f"addVolume: no groupWith volume {group_with}")
            # As APFS does: the group is named after the volume grouped with.
            group = hit[2].get("group") or hit[2]["uuid"]
            hit[2]["group"] = group
        v = {"uuid": new_uuid, "name": name, "roles": roles, "group": group,
             "device": device}
        vols.append(v)
        ensure_volume_root(new_uuid)
        state.setdefault("log", []).append("addVolume " + name)
        json.dump(state, open(state_path, "w"))
        crash("addVolume " + name)
        return
    else:
        die(f"diskutil stand-in: unsupported {args}")
    json.dump(state, open(state_path, "w"))


if __name__ == "__main__":
    main()
