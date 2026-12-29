// SPDX-License-Identifier: MIT
// Match the existing Stage 1 preserving Reset target, in physical order.
struct Partition {
  let name: String
  let id: Bytes
  let kind: String
  let start: Int
  let bytes: Int
  var end: Int { start + bytes }

  func matches(_ other: Partition) -> Bool {
    same(name, other.name) && id == other.id && same(kind, other.kind)
      && start == other.start && bytes == other.bytes
  }

  func number(on disk: String) -> Int? {
    let prefix = Bytes((disk + "s").utf8)
    let chars = Bytes(name.utf8)
    guard chars.starts(with: prefix), (1...3).contains(chars.count - prefix.count),
      chars[prefix.count] != 48
    else { return nil }
    var value = 0
    for c in chars.dropFirst(prefix.count) {
      guard c >= 48, c <= 57 else { return nil }
      value = value * 10 + Int(c - 48)
    }
    return value <= 128 ? value : nil
  }
}

struct Layout {
  let device: String
  let size: Int
  let parts: [Partition]

  func valid() -> Bool {
    let name = Bytes(device.utf8)
    guard name.starts(with: "disk".utf8), (5...7).contains(name.count),
      name.dropFirst(4).allSatisfy({ 48...57 ~= $0 }), (6...10).contains(parts.count),
      size >= 64 << 30, size <= 4 << 40, size % 4096 == 0
    else { return false }
    var end = 6 * 4096
    for i in parts.indices {
      let p = parts[i]
      guard p.number(on: device) != nil, isID(p.id), p.start >= end, p.bytes > 0,
        p.start % 4096 == 0, p.bytes % 4096 == 0, p.bytes <= size,
        p.start <= size - p.bytes, p.end <= size - 5 * 4096
      else { return false }
      for prior in parts.prefix(i) where same(prior.name, p.name) || prior.id == p.id {
        return false
      }
      end = p.end
    }
    return true
  }

  func matches(_ other: Layout) -> Bool {
    guard same(device, other.device), size == other.size, parts.count == other.parts.count
    else { return false }
    return parts.indices.allSatisfy { parts[$0].matches(other.parts[$0]) }
  }

}

func recoveryPaired(_ text: Bytes) -> Bool {
  var current: [Bytes] = []
  var fallback: [Bytes] = []
  var paired = false
  func trim(_ bytes: ArraySlice<UInt8>) -> Bytes {
    var part = bytes
    while let c = part.first, c == 32 || c == 9 { part = part.dropFirst() }
    while let c = part.last, c == 32 || c == 9 || c == 13 { part = part.dropLast() }
    return Bytes(part)
  }
  for line in text.split(separator: 10) {
    guard let colon = line.firstIndex(of: 58) else { continue }
    let key = trim(line[..<colon])
    let value = trim(line[(colon + 1)...])
    if value == Bytes("Unpaired".utf8) || value == Bytes("Not Paired".utf8) { return false }
    if value == Bytes("Paired".utf8) { paired = true }
    if key == Bytes("Current OS environment".utf8) { current.append(value) }
    if key == Bytes("OS Type".utf8) { fallback.append(value) }
  }
  let values = current.isEmpty ? fallback : current
  return paired && !values.isEmpty
    && values.allSatisfy { text in
      text.map { (65...90).contains($0) ? $0 + 32 : $0 } == Bytes("one true recoveryos".utf8)
    }
}

struct ResetPlan {
  let disk: Layout
  var startup: Partition { disk.parts[disk.parts.count - 5] }
  var esp: Partition { disk.parts[disk.parts.count - 4] }
  var boot: Partition { disk.parts[disk.parts.count - 3] }
  var root: Partition { disk.parts[disk.parts.count - 2] }
  var recovery: Partition { disk.parts[disk.parts.count - 1] }
  var targets: [Partition] { [boot, root] }

  init?(_ layout: Layout, sizes: [Int]) {
    let p = layout.parts
    guard layout.valid(), p.count == 6 || p.count == 7,
      same(p[0].kind, "Apple_APFS_ISC"), p.count == 6 || same(p[1].kind, "Apple_APFS"),
      same(p[p.count - 5].kind, "Apple_APFS"), same(p[p.count - 4].kind, "EFI"),
      same(p[p.count - 3].kind, "Linux Filesystem"), same(p[p.count - 2].kind, "Linux Filesystem"),
      same(p[p.count - 1].kind, "Apple_APFS_Recovery"),
      sizes.count == 2, sizes[0] == 1 << 30, (4 << 30...22 << 30).contains(sizes[1])
    else { return nil }
    disk = layout
    // The APFS group must be the small Linux startup stub. No separate
    // Linux data extent, extra installation or whole-disk destination.
    guard startup.bytes >= 1 << 30, startup.bytes <= 8 << 30, startup.end == esp.start,
      esp.bytes >= 500 << 20, esp.bytes <= 4 << 30, esp.end == boot.start,
      boot.bytes >= sizes[0], boot.bytes <= 8 << 30, boot.end == root.start,
      root.bytes >= sizes[1] + (8 << 30), recovery.bytes >= 2 << 30
    else { return nil }
  }
}

func serialNumber(_ serial: Bytes) -> Bool {
  guard serial.count == 9, serial[4] == 45, serial != Bytes("0000-0000".utf8) else { return false }
  for i in serial.indices where i != 4 {
    let c = serial[i]
    if !(48...57 ~= c || 65...70 ~= c) { return false }
  }
  return true
}

func utf8(_ data: Bytes) -> String { String(decoding: data, as: UTF8.self) }
