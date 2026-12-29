// SPDX-License-Identifier: MIT
// Keep parsing separate from the live NSTask and AppKit calls. The fixture
// harness uses the same checks on diskutil reports captured by the project.
func lowerASCII(_ value: String) -> Bytes {
  value.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }
}

func containsBytes(_ bytes: Bytes, _ needle: String) -> Bool {
  let token = Bytes(needle.utf8)
  guard !token.isEmpty, token.count <= bytes.count else { return false }
  for i in 0...(bytes.count - token.count) where bytes[i] == token[0] {
    if bytes[i..<(i + token.count)].elementsEqual(token) { return true }
  }
  return false
}

func safePower(_ source: Bytes) -> Bool {
  guard containsBytes(source, "'AC Power'"), !containsBytes(source, "'Battery Power'"),
    !containsBytes(source, "discharging"), source.filter({ $0 == 37 }).count == 1,
    let end = source.firstIndex(of: 37)
  else { return false }
  var start = end
  while start > 0 && (48...57).contains(source[start - 1]) { start -= 1 }
  guard (1...3).contains(end - start) else { return false }
  let capacity = source[start..<end].reduce(0) { $0 * 10 + Int($1 - 48) }
  return (30...100).contains(capacity)
}

extension Report {
  func equals(_ key: String, _ value: String) -> Bool {
    guard let found = string(key) else { return false }
    return same(found, value)
  }

  func uuid(_ key: String) -> Bytes? {
    guard let value = string(key) else { return nil }
    let id = lowerASCII(value)
    return isID(id) ? id : nil
  }

  func isDevice(_ name: String, on disk: String, whole: Bool, mountedReadOnly: Bool = false) -> Bool
  {
    equals("DeviceIdentifier", name) && equals("DeviceNode", "/dev/" + name)
      && equals("ParentWholeDisk", disk) && integer("WholeDisk") == (whole ? 1 : 0)
      && integer("Internal") == 1 && integer("Removable") == 0
      && integer("SolidState") == 1 && integer("DeviceBlockSize") == 4096
      && integer("WritableMedia") == 1
      && (mountedReadOnly ? integer("WritableVolume") == 0 : integer("Writable") == 1)
      && equals("BusProtocol", "Apple Fabric")
  }

  func confirms(_ part: Partition, disk: String, mountedReadOnly: Bool = false) -> Bool {
    isDevice(part.name, on: disk, whole: false, mountedReadOnly: mountedReadOnly)
      && integer("PartitionMapPartition") == 1 && equals("Content", part.kind)
      && uuid("DiskUUID") == part.id && integer("Size") == part.bytes
      && integer("TotalSize") == part.bytes && integer("PartitionMapPartitionOffset") == part.start
  }

  func internalLayout(_ lookup: (String) -> Report?) -> Layout? {
    guard let disks = rows("AllDisksAndPartitions"), disks.count == 1,
      let name = disks[0].string("DeviceIdentifier"),
      name.utf8.starts(with: "disk".utf8), (5...7).contains(name.utf8.count),
      name.utf8.dropFirst(4).allSatisfy({ (48...57).contains($0) }),
      let size = disks[0].integer("Size"), disks[0].equals("Content", "GUID_partition_scheme"),
      let top = lookup(name), top.isDevice(name, on: name, whole: true),
      top.equals("Content", "GUID_partition_scheme"), top.integer("TotalSize") == size,
      top.integer("Size") == size,
      let children = disks[0].rows("Partitions"), (6...10).contains(children.count)
    else { return nil }
    var parts: [Partition] = []
    for item in children {
      guard let slot = item.string("DeviceIdentifier"), let id = item.uuid("DiskUUID"),
        let type = item.string("Content"), let size = item.integer("Size"),
        slot.utf8.starts(with: (name + "s").utf8),
        slot.utf8.dropFirst(name.utf8.count + 1).allSatisfy({ (48...57).contains($0) }),
        let report = lookup(slot), let offset = report.integer("PartitionMapPartitionOffset")
      else { return nil }
      let part = Partition(name: slot, id: id, kind: type, start: offset, bytes: size)
      guard report.confirms(part, disk: name) else { return nil }
      parts.append(part)
    }
    parts.sort { $0.start < $1.start }
    let layout = Layout(device: name, size: size, parts: parts)
    return layout.valid() ? layout : nil
  }
}

private func findContainer(_ plist: Report, _ partition: Partition, roles: [String]) -> String? {
  guard let containers = plist.rows("Containers") else { return nil }
  var found: String?
  for container in containers {
    guard let stores = container.rows("PhysicalStores"),
      stores.contains(where: { $0.equals("DeviceIdentifier", partition.name) })
    else { continue }
    guard found == nil, stores.count == 1,
      let ref = container.string("ContainerReference"), !ref.utf8.isEmpty,
      let volumes = container.rows("Volumes")
    else { return nil }
    for role in roles {
      let matches = volumes.filter { item in
        guard let list = item.strings("Roles") else { return false }
        return list.count == 1 && same(list[0], role)
      }
      if matches.count != 1 { return nil }
    }
    found = ref
  }
  return found
}

func pairedGroup(startup: Partition, recovery: Partition, apfs: Report, groups: Report) -> Bytes? {
  guard let ref = findContainer(apfs, startup, roles: ["System", "Data", "Preboot", "Recovery"]),
    let backup = findContainer(apfs, recovery, roles: ["Recovery"]), !same(ref, backup),
    let containers = groups.rows("Containers")
  else { return nil }
  let matched = containers.filter { $0.equals("ContainerReference", ref) }
  guard matched.count == 1, let rows = matched[0].rows("VolumeGroups"), rows.count == 1
  else { return nil }
  return rows[0].uuid("APFSVolumeGroupUUID")
}

func externalVolume(_ bundle: String) -> String? {
  let bytes = Bytes(bundle.utf8)
  let prefix = Bytes("/Volumes/".utf8)
  let suffix = Bytes("/Install Aurora Fedora.app".utf8)
  guard bytes.starts(with: prefix), bytes.count > prefix.count + suffix.count,
    bytes.suffix(suffix.count).elementsEqual(suffix)
  else { return nil }
  let root = bytes.dropLast(suffix.count)
  let volume = Bytes(root.dropFirst(prefix.count))
  guard volume != [46], volume != [46, 46], !volume.contains(47), !volume.contains(0) else {
    return nil
  }
  return String(decoding: root, as: UTF8.self)
}
