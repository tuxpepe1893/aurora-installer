// SPDX-License-Identifier: MIT
// Bind all writes to reviewed disks and mounts. Leave pre-existing mounts alone.
func info(_ identifier: String) -> Report? { diskReport(["info", "-plist", identifier]) }

func snapshot() -> Layout? {
  diskReport(["list", "-plist", "internal", "physical"])?.internalLayout(info)
}

func pairing(_ plan: ResetPlan) -> Startup? {
  guard let apfs = diskReport(["apfs", "list", "-plist"]),
    let groups = diskReport(["apfs", "listVolumeGroups", "-plist"]),
    let selected = defaultVolume(),
    let boot = Startup(plan, apfs: apfs, groups: groups, selected: selected),
    let data = info(utf8(boot.data)), data.integer("Internal") == 1,
    data.uuid("VolumeUUID") == boot.data, data.uuid("APFSVolumeGroupID") == boot.group,
    data.equals("APFSContainerReference", boot.container),
    let policy = commandBytes(
      "/usr/bin/bputil", ["-d", "-v", utf8(boot.group)], diagnostics: true),
    recoveryPaired(policy)
  else { return nil }
  return boot
}

func unmounted(_ part: Partition, plan: ResetPlan) -> Bool {
  guard let report = info(part.name) else { return false }
  return report.confirms(part, disk: plan.disk.device) && report.equals("MountPoint", "")
}

private func mountPath(_ report: Report) -> String? {
  guard let value = report.string("MountPoint"), validMountPath(value), nodeType(value) == 1 else {
    return nil
  }
  return value
}

#if !os(Linux)
  func validMountPath(_ path: String) -> Bool {
    let prefix = Bytes("/Volumes/".utf8)
    let bytes = Bytes(path.utf8)
    let name = Bytes(bytes.dropFirst(prefix.count))
    return bytes.starts(with: prefix) && !name.isEmpty && name != [46] && name != [46, 46]
      && name.allSatisfy({ $0 != 47 && $0 >= 32 && $0 != 127 })
  }
#endif

struct Mounted {
  let plan: ResetPlan
  let boot: Startup
  let system: String
  let esp: String
  let write: Bool

  func current() -> Bool {
    guard let volume = info(system), boot.bound(volume), volume.equals("MountPoint", system),
      !write || volume.integer("WritableVolume") == 1,
      let device = info(esp),
      device.confirms(plan.esp, disk: plan.disk.device, mountedReadOnly: !write),
      device.equals("MountPoint", esp), device.equals("FilesystemType", "msdos"),
      device.equals("VolumeName", boot.espLabel),
      device.integer("WritableVolume") == (write ? 1 : 0),
      nodeType(system) == 1, nodeType(esp) == 1
    else { return false }
    return true
  }

  func evidence(_ media: Images) -> [Bytes]? {
    let app = system + "/" + recoveryName
    guard current(), let users = diskReport(["apfs", "listUsers", "-plist", utf8(boot.data)]),
      let records = recoveryEvidence(system, boot: boot, esp: plan.esp, users: users),
      let files = primaryFiles(esp), files.count >= 5,
      records.suffix(3).elementsEqual(files[2...4]),
      nodeType(app) == 0 || (nodeType(app) == 1 && verifyApplication(app, team: media.team))
    else { return nil }
    var result = records + files
    if nodeType(app) == 1 {
      guard validParents(system, recoveryExecutable),
        let prior = fileDigest(system + "/" + recoveryExecutable)
      else { return nil }
      result.append(prior)
    }
    return result
  }

  func enoughSpace(_ media: Images) -> Bool {
    guard let free = info(esp)?.integer("FreeSpace") else { return false }
    var required = 8 << 20
    var recovery = 8 << 20
    for asset in media.assets {
      if asset.isRecovery { recovery += asset.length } else { required += asset.length }
    }
    // Include previous copies of each replaced EFI file and the ID record.
    var paths = ["aurora/install-ids", "aurora/grub-" + utf8(media.bootID) + ".env"]
    for asset in media.assets where !asset.isRecovery { paths.append(asset.path) }
    for name in paths {
      if nodeType(esp + "/" + name) == 0 { continue }
      guard validParents(esp, name), nodeType(esp + "/" + name) == 2,
        let existing = fileBytes(esp + "/" + name, limit: 32 << 20)
      else { return false }
      required += existing.count
    }
    return required <= free && recovery <= boot.available
  }
}

private func withESP(
  _ plan: ResetPlan, boot: Startup, system: String, write: Bool,
  body: (Mounted) -> Bool
) -> Bool {
  let id = plan.esp.name
  guard unmounted(plan.esp, plan: plan), let original = info(id),
    original.equals("FilesystemType", "msdos"), original.equals("VolumeName", boot.espLabel),
    diskCommand(write ? ["mount", "nobrowse", id] : ["mount", "readOnly", "nobrowse", id])
  else { return false }
  var ok = false
  if let report = info(id), let path = mountPath(report), !same(path, system) {
    let mounted = Mounted(plan: plan, boot: boot, system: system, esp: path, write: write)
    ok = mounted.current() && body(mounted) && mounted.current()
  }
  guard let latest = info(id), latest.uuid("DiskUUID") == plan.esp.id,
    diskCommand(["unmount", id]), unmounted(plan.esp, plan: plan)
  else { return false }
  return ok
}

func withVolumes(_ plan: ResetPlan, boot: Startup, write: Bool, body: (Mounted) -> Bool) -> Bool {
  let id = boot.device
  guard let original = info(id), boot.bound(original), let initial = original.string("MountPoint")
  else { return false }
  let ours = initial.utf8.isEmpty
  if ours && !diskCommand(["mount", "readOnly", "nobrowse", id]) { return false }
  var ok = false
  if let status = info(id), boot.bound(status), let path = mountPath(status),
    ours || same(initial, path), let mounted = info(path), boot.bound(mounted),
    let writable = mounted.integer("WritableVolume")
  {
    let remount = write && writable == 0
    if !remount || changeSystemMount(path, writable: true) {
      ok = withESP(plan, boot: boot, system: path, write: write, body: body)
      if remount && !ours {
        guard let verified = info(path), boot.bound(verified),
          changeSystemMount(path, writable: false), info(path)?.integer("WritableVolume") == 0
        else { return false }
      }
    }
  }
  if ours {
    guard let latest = info(id), boot.bound(latest), diskCommand(["unmount", id]),
      info(id)?.equals("MountPoint", "") == true
    else { return false }
  }
  return ok
}
