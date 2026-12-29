// SPDX-License-Identifier: MIT
// Keep the admission rules aligned with check-recovery.sh, recovery.py and
// NativePreservedInstallTarget. Never create an account or a receipt here.
struct Startup {
  let group: Bytes
  let system: Bytes
  let data: Bytes
  let preboot: Bytes
  let name: String
  let container: String
  let device: String
  let available: Int

  init?(_ plan: ResetPlan, apfs: Report, groups: Report, selected: String) {
    guard
      let g = pairedGroup(
        startup: plan.startup, recovery: plan.recovery, apfs: apfs, groups: groups),
      let containers = apfs.rows("Containers"),
      let target = containers.first(where: { c in
        guard let stores = c.rows("PhysicalStores"), stores.count == 1 else { return false }
        return stores[0].equals("DeviceIdentifier", plan.startup.name)
          && stores[0].uuid("DiskUUID") == plan.startup.id
          && stores[0].integer("Size") == plan.startup.bytes
      }),
      let ref = target.string("ContainerReference"),
      target.integer("CapacityCeiling") == plan.startup.bytes,
      let free = target.integer("CapacityFree"), free >= 0, free <= plan.startup.bytes,
      let volumes = target.rows("Volumes"), (4...6).contains(volumes.count),
      let rows = groups.rows("Containers")?.first(where: { $0.equals("ContainerReference", ref) }),
      rows.uuid("APFSContainerUUID") == target.uuid("APFSContainerUUID"),
      target.uuid("APFSContainerUUID") != nil,
      let members = rows.rows("VolumeGroups")?.first?.rows("Volumes"), members.count == 2
    else { return nil }
    var identities: [Bytes] = []
    var labels: [Bytes] = []
    var chosen = false
    var systemDevice = ""
    var title = ""
    for role in ["System", "Data", "Preboot", "Recovery", "VM", "Update"] {
      for volume in volumes {
        guard let roles = volume.strings("Roles"), roles.count == 1 else { return nil }
        if !same(roles[0], role) { continue }
        guard let id = volume.uuid("APFSVolumeUUID"), !identities.contains(id),
          let name = volume.string("DeviceIdentifier"), !labels.contains(Bytes(name.utf8)),
          name.utf8.starts(with: (ref + "s").utf8),
          volume.integer("CryptoMigrationOn") == 0
        else { return nil }
        identities.append(id)
        labels.append(Bytes(name.utf8))
        if same(role, "Data") || same(role, "System") {
          guard
            members.contains(where: {
              $0.equals("DeviceIdentifier", name) && $0.equals("Role", role)
                && $0.uuid("DiskUUID") == id
            })
          else { return nil }
          if same(selected, "/dev/" + name) { chosen = true }
          if same(role, "System") {
            guard let value = volume.string("Name"), !value.utf8.isEmpty, value.utf8.count <= 80,
              value.utf8.allSatisfy({ $0 >= 32 && $0 <= 126 && $0 != 47 }),
              volume.integer("Locked") == 0
            else { return nil }
            title = value
            systemDevice = name
          }
        }
      }
    }
    guard identities.count == volumes.count, chosen, !systemDevice.utf8.isEmpty else { return nil }
    group = g
    system = identities[0]
    data = identities[1]
    preboot = identities[2]
    device = systemDevice
    name = title
    container = ref
    available = free
  }

  var espLabel: String {
    utf8(("EFI - " + name).utf8.prefix(11).map { 97...122 ~= $0 ? $0 - 32 : $0 })
  }

  func matches(_ other: Startup) -> Bool {
    group == other.group && system == other.system && data == other.data && preboot == other.preboot
      && same(name, other.name) && same(container, other.container) && same(device, other.device)
  }

  func bound(_ item: Report) -> Bool {
    item.equals("VolumeName", name) && item.equals("DeviceIdentifier", device)
      && item.equals("APFSContainerReference", container) && item.equals("FilesystemType", "apfs")
      && item.uuid("VolumeUUID") == system && item.uuid("APFSVolumeGroupID") == group
      && item.integer("Internal") == 1
  }

  func identifies(_ target: Report) -> Bool {
    target.equals("volumeName", name) && target.uuid("groupUUID") == group
      && target.uuid("systemUUID") == system && target.uuid("prebootUUID") == preboot
  }

  func owner(_ account: Report, users: Report) -> Bool {
    guard account.integer("schema") == 1, account.equals("phase", "finalized"),
      let details = account.field("target"), identifies(details), details.uuid("dataUUID") == data,
      let name = account.string("username"), (1...31).contains(name.utf8.count),
      let first = name.utf8.first, 97...122 ~= first,
      name.utf8.allSatisfy({ 97...122 ~= $0 || 48...57 ~= $0 || $0 == 95 || $0 == 45 }),
      !same(name, "root"), !same(name, "daemon"), !same(name, "nobody"),
      let owner = account.uuid("generatedUID"),
      let rows = users.rows("Users"), (1...64).contains(rows.count)
    else { return false }
    var seen: [Bytes] = []
    var local = false
    for row in rows {
      guard let id = row.uuid("APFSCryptoUserUUID"), !seen.contains(id),
        let kind = row.string("APFSCryptoUserType"), !kind.utf8.isEmpty
      else { return false }
      seen.append(id)
      if id == owner {
        local =
          row.boolean("VolumeOwner") == true
          && (same(kind, "LocalOpenDirectory") || same(kind, "Local Open Directory User"))
      }
    }
    return local
  }
}

extension Report {
  func off(_ key: String) -> Bool { !has(key) || boolean(key) == false }
  func absentOr(_ key: String, _ value: String) -> Bool { !has(key) || equals(key, value) }
}

private func stage1Bound(_ image: Bytes, esp: Bytes) -> Bool {
  let marker = Bytes("AURORA-S1-CFG01\u{0}".utf8)
  guard image.count >= marker.count + 244 else { return false }
  var offset = 0
  for i in 0...(image.count - marker.count) where image[i] == 65 {
    if image[i..<(i + marker.count)].elementsEqual(marker) {
      if offset != 0 { return false }
      offset = i + marker.count
    }
  }
  guard offset > 0, image.count - offset >= 244 else { return false }
  let fields = Bytes(image[offset..<(offset + 240)])
  var crc = UInt32.max
  for c in fields {
    crc ^= UInt32(c)
    for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xEDB8_8320) }
  }
  var checksum = Cursor(data: image, pos: offset + 240)
  let path = Bytes(";m1n1/boot.bin".utf8)
  return checksum.number(4) == Int(~crc) && fields.prefix(4).elementsEqual([1, 0, 0, 0])
    && lowerASCII(utf8(Bytes(fields[8..<44]))) == esp && fields[44..<48].allSatisfy({ $0 == 0 })
    && fields[48...].starts(with: path) && fields[(48 + path.count)...].allSatisfy({ $0 == 0 })
}

func recoveryEvidence(_ volume: String, boot: Startup, esp: Partition, users: Report) -> [Bytes]? {
  let base = volume + "/Aurora/Recovery"
  let inputs = base + "/InstallData"
  let files = inputs + "/AuraPayloads"
  guard validParents(volume, "Aurora/Recovery/State/installation.json"),
    validParents(volume, "Aurora/Recovery/InstallData/AuraPayloads/raw/boot.bin"),
    nodeType(volume + "/aura") == 2,
    nodeType(volume + "/.IAPhysicalMedia") == 0,
    nodeType(volume + "/System/Library/CoreServices/SystemVersion-disabled.plist") == 0,
    nodeType(base + "/State/installation.pending.json") == 0,
    nodeType(base + "/State/app-update.pending.json") == 0,
    let cfg = fileBytes(inputs + "/install-config.json", limit: 65536),
    let config = jsonReport(cfg),
    config.integer("schema") == 2, boot.identifies(config), config.uuid("espUUID") == esp.id,
    let mode = config.string("bootMode"), same(mode, "raw") || same(mode, "macho-standard"),
    config.equals("stage2Path", "m1n1/boot.bin"), config.off("secureBootLabKey"),
    config.off("secureBootEnforce"), config.absentOr("secureBootKeys", "aurora"),
    let record = fileBytes(base + "/State/installation.json", limit: 65536),
    let receipt = jsonReport(record), receipt.integer("schema") == 1,
    receipt.equals("status", "installed"),
    receipt.equals("mode", mode), receipt.equals("stage2Path", "m1n1/boot.bin"),
    receipt.off("stage1CleanupPending"), receipt.off("recoveryAccountDeferred"),
    receipt.absentOr("secureBootEnforce", "off"),
    receipt.absentOr("stage1SignaturePolicy", "audit"),
    receipt.absentOr("startupKeys", "aurora"), !receipt.has("ownerStage2PublicKey"),
    let pointer = fileBytes(base + "/account-target.json", limit: 65536),
    let account = jsonReport(pointer), boot.owner(account, users: users),
    let manifest = fileBytes(files + "/manifest.json", limit: 1 << 20),
    let catalog = jsonReport(manifest), catalog.integer("schema") == 2,
    catalog.equals("defaultMode", mode),
    catalog.field("modes")?.field(mode)?.equals("espPath", "m1n1/boot.bin") == true,
    let inventory = catalog.field("files")
  else { return nil }
  let stage1 = same(mode, "raw") ? "raw/aura-raw.bin" : "macho/aura-boot.macho"
  guard validParents(files, stage1), let first = fileBytes(files + "/" + stage1, limit: 32 << 20),
    stage1Bound(first, esp: esp.id), let second = fileDigest(files + "/raw/boot.bin")
  else { return nil }
  let one = utf8(hexText(digest(first)))
  let two = utf8(hexText(second))
  guard receipt.equals("stage1SHA256", one), receipt.equals("stage2SHA256", two),
    inventory.field(stage1)?.equals("sha256", one) == true,
    inventory.field("raw/boot.bin")?.equals("sha256", two) == true
  else { return nil }
  var result = [digest(cfg), digest(record), digest(pointer), digest(manifest)]
  for item in ["vendorfw/firmware.cpio", "vendorfw/firmware.tar", "vendorfw/manifest.txt"] {
    guard validParents(files, item), let hash = fileDigest(files + "/" + item),
      inventory.field(item)?.equals("sha256", utf8(hexText(hash))) == true
    else { return nil }
    result.append(hash)
  }
  return result
}

func linuxHeader(_ data: Bytes, boot: Bool) -> Bool {
  guard data.count == 17 * 4096 else { return false }
  if boot { return data[0x438] == 0x53 && data[0x439] == 0xef }
  // LUKS2, or an unencrypted single-device Btrfs filesystem.
  if data.starts(with: [0x4c, 0x55, 0x4b, 0x53, 0xba, 0xbe, 0, 2]) { return true }
  return data[0x10040..<0x10048].elementsEqual("_BHRfS_M".utf8)
    && data[0x10088..<0x10090].elementsEqual([1, 0, 0, 0, 0, 0, 0, 0])
}

func linuxEvidence(_ plan: ResetPlan, part: Partition) -> Bytes? {
  guard plan.targets.contains(where: { $0.matches(part) }),
    let fd = openPartition(part, plan: plan, write: false)
  else { return nil }
  defer { _ = closeFile(fd) }
  guard let head = readPiece(fd, 0, 17 * 4096), linuxHeader(head, boot: part.matches(plan.boot))
  else { return nil }
  return digest(head)
}

// Read the FAT serial itself. diskutil's VolumeUUID is a synthesized UUID.
func fatSerial(_ fd: Int32, capacity: Int) -> Bytes? {
  guard let data = readPiece(fd, 0, 4096) else { return nil }
  func word(_ i: Int) -> Int { Int(data[i]) | Int(data[i + 1]) << 8 }
  func dword(_ i: Int) -> Int { word(i) | word(i + 2) << 16 }
  let backup = word(50)
  guard word(11) == 4096, data[0] == 0xeb || data[0] == 0xe9, word(510) == 0xaa55,
    (1...2).contains(data[16]), word(17) == 0, word(19) == 0, word(22) == 0,
    dword(36) > 0, dword(32) > 0, dword(32) <= capacity / 4096,
    data[66] == 0x29, data[82..<90].elementsEqual("FAT32   ".utf8),
    backup > 0, backup < word(14), backup != word(48), backup < dword(32),
    let mirror = readPiece(fd, backup * 4096, 4096)
  else { return nil }
  for i in data.indices where data[i] != mirror[i] {
    if i != 65 || data[i] ^ mirror[i] != 1 { return nil }
  }
  var serial = hexText(Bytes(data[67..<71].reversed())).map { 97...102 ~= $0 ? $0 - 32 : $0 }
  serial.insert(45, at: 4)
  return serialNumber(serial) ? serial : nil
}

func espSerial(_ plan: ResetPlan) -> Bytes? {
  guard let fd = openPartition(plan.esp, plan: plan, write: false) else { return nil }
  defer { _ = closeFile(fd) }
  return fatSerial(fd, capacity: plan.esp.bytes)
}

func primaryFiles(_ root: String) -> [Bytes]? {
  guard validParents(root, "m1n1/boot.bin"), let names = children(root + "/m1n1") else {
    return nil
  }
  for name in names {
    let key = lowerASCII(name)
    if key.starts(with: "boot".utf8) && containsBytes(key, ".next") { return nil }
  }
  for path in [
    "aurora/sep-os-identity", "aurora/secboot/stage2.key", "aurora/secboot/stage2.pub",
    "EFI/BOOT/BOOTAA64.EFI.aurora-shim", "aurora/stage1", "m1n1/boot.bin.trial",
  ] {
    if nodeType(root + "/" + path) != 0 { return nil }
  }
  var result: [Bytes] = []
  for path in [
    "m1n1/boot.bin", "EFI/BOOT/BOOTAA64.EFI", "vendorfw/firmware.cpio",
    "vendorfw/firmware.tar", "vendorfw/manifest.txt",
  ] {
    guard validParents(root, path), let hash = fileDigest(root + "/" + path) else { return nil }
    result.append(hash)
  }
  let base = root + "/aurora/secboot"
  if nodeType(base + "/owner") != 0 {
    guard validParents(root, "aurora/secboot/owner"),
      fileBytes(base + "/owner", limit: 64) == Bytes("KEY_OWNER=aurora\n".utf8)
    else { return nil }
  }
  if nodeType(base + "/policy") != 0 {
    guard validParents(root, "aurora/secboot/policy"),
      let policy = fileBytes(base + "/policy", limit: 128),
      policy == Bytes("ENFORCE=off\n".utf8)
        || policy == Bytes("MEASURED_BOOT=on\nENFORCE=off\n".utf8)
        || policy == Bytes("MEASURED_BOOT=off\nENFORCE=off\n".utf8)
    else { return nil }
    result.append(digest(policy))
  }
  return result
}
