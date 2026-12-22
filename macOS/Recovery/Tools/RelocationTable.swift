import Foundation

/// Table-only reference for the synthetic offline relocation tests. The
/// caller owns the store, authenticates its journal and verifies payloads
/// before a switch. Geometry cannot establish that macOS was removed.
struct RelocationTable {
  typealias Region = (source: UInt64, destination: UInt64, length: UInt64)
  let regions: [Region]
  let diskBytes: UInt64
  let sectorSize: Int
  let snapshot: Data

  private let mbr: Data
  private let tables: [Copies]
  private static let names = ["original", "prefix", "expanded"]
  private static let magic = Array("GPTsim01".utf8)
  private static let arrayBytes = 128 * 128
  private static let mib: UInt64 = 1 << 20

  private struct Copies: Equatable {
    var primary: Data
    var backup: Data
  }

  private struct Invalid: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
  }

  private static func geometry(_ sector: Int, _ size: UInt64) throws {
    guard sector == 512 || sector == 4096, size < 1 << 63,
      size > UInt64(3 * sector + 2 * arrayBytes), size % UInt64(sector) == 0
    else { throw Invalid("Invalid GPT geometry.") }
  }

  private static func read(_ io: any RelocationIO, _ sector: Int, _ size: UInt64) throws
    -> (Data, Copies)
  {
    guard io.size == size else { throw Invalid("The disk size changed.") }
    func exact(_ offset: UInt64, _ count: Int) throws -> Data {
      let bytes = try io.read(at: offset, count: count)
      guard bytes.count == count else { throw Invalid("Short GPT read.") }
      return bytes
    }
    let length = sector + arrayBytes
    return try (
      exact(0, sector),
      Copies(
        primary: exact(UInt64(sector), length), backup: exact(size - UInt64(length), length))
    )
  }

  private static func digest(_ bytes: Data) throws -> Data {
    let hex = Array(RecoveryDigest.sha256(bytes).utf8)
    guard hex.count == 64 else { throw Invalid("Invalid SHA-256 length.") }
    var result = Data()
    for i in stride(from: 0, to: hex.count, by: 2) {
      let pair = String(decoding: hex[i..<(i + 2)], as: UTF8.self)
      guard let byte = UInt8(pair, radix: 16) else { throw Invalid("Invalid SHA-256.") }
      result.append(byte)
    }
    return result
  }

  static func prepare(io: any RelocationIO, sectorSize: Int, diskBytes: UInt64) throws
    -> RelocationTable
  {
    try geometry(sectorSize, diskBytes)
    let (mbr, copies) = try read(io, sectorSize, diskBytes)
    var header = magic + [UInt8](repeating: 0, count: 12)
    put(UInt64(sectorSize), in: &header, at: 8, count: 4)
    put(diskBytes, in: &header, at: 12)
    var blob = Data(header) + mbr + copies.primary + copies.backup
    let seal = try digest(blob)
    blob.append(seal)
    return try RelocationTable(snapshot: blob)
  }

  /// The snapshot contains the original bytes only. Derive every target
  /// afresh, without trusting any offsets supplied by the journal.
  init(snapshot: Data) throws {
    guard snapshot.count >= 20, snapshot.count <= 52 + 3 * 4096 + 2 * Self.arrayBytes,
      snapshot.starts(with: Self.magic)
    else { throw Invalid("Invalid GPT snapshot.") }
    let bytes = Array(snapshot)
    let sector = Int(Self.word(bytes, 8, 4))
    let size = Self.word(bytes, 12)
    try Self.geometry(sector, size)
    let length = sector + Self.arrayBytes
    let start = 20 + sector
    guard bytes.count == start + 2 * length + 32,
      try Self.digest(snapshot.dropLast(32)) == snapshot.suffix(32)
    else { throw Invalid("Damaged GPT snapshot.") }
    let mbr = Data(bytes[20..<start])
    let primary = Data(bytes[start..<(start + length)])
    let backup = Data(bytes[(start + length)..<(start + 2 * length)])
    let original = Copies(primary: primary, backup: backup)
    (regions, tables) = try Self.derive(mbr, original, sector, size)
    self.snapshot = snapshot
    self.mbr = mbr
    sectorSize = sector
    diskBytes = size
  }

  // Fixed-width, little-endian GPT fields. The enclosing record length is
  // checked before any field read. No on-disk value indexes a byte array.
  private static func word(_ bytes: [UInt8], _ at: Int, _ count: Int = 8) -> UInt64 {
    var value: UInt64 = 0
    for i in 0..<count { value |= UInt64(bytes[at + i]) << (8 * i) }
    return value
  }

  private static func put(_ value: UInt64, in bytes: inout [UInt8], at: Int, count: Int = 8) {
    for i in 0..<count { bytes[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
  }

  private static func crc32(_ bytes: some Sequence<UInt8>) -> UInt64 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in bytes {
      crc ^= UInt32(byte)
      for _ in 0..<8 { crc = crc >> 1 ^ (crc & 1 == 0 ? 0 : 0xEDB8_8320) }
    }
    return UInt64(~crc)
  }

  private static func guid(_ name: String) -> [UInt8] {
    guard let id = UUID(uuidString: name) else { return [] }
    var bytes = withUnsafeBytes(of: id.uuid, Array.init)
    bytes[0..<4].reverse()
    bytes[4..<6].reverse()
    bytes[6..<8].reverse()
    return bytes
  }

  // Role order is independent of whether diskutil closed the macOS slot.
  private static let linux = guid("0FC63DAF-8483-4772-8E79-3D69D8477DE4")
  private static let roles = [
    [guid("69646961-6700-11AA-AA11-00306543ECAC")],
    [guid("7C3457EF-0000-11AA-AA11-00306543ECAC")],
    [guid("C12A7328-F81F-11D2-BA4B-00A0C93EC93B")],
    [linux, guid("BC13C2FF-59E6-4262-A352-B275FD6F7172")],
    [linux, guid("B921B045-1DF0-41C3-AF44-4C6F280D3FAE")],
    [guid("52637672-7900-11AA-AA11-00306543ECAC")],
  ]

  private struct Part {
    let offset: Int
    let start: UInt64
    let end: UInt64
  }

  private static func aligned(_ n: UInt64) -> UInt64 {
    ((n + mib - 1) / mib) * mib
  }

  private static func parts(
    _ entries: [UInt8], _ header: [UInt8], _ sector: UInt64,
    _ size: UInt64
  ) throws -> [Part] {
    let slots = (0..<128).filter { i in
      entries[(128 * i)..<(128 * i + 128)].contains { $0 != 0 }
    }
    guard slots == [0, 2, 3, 4, 5, 6] || slots == [0, 1, 2, 3, 4, 5] else {
      throw Invalid("Unexpected occupied GPT slots.")
    }
    var seen: Set<[UInt8]> = [Array(header[56..<72]), Array(repeating: 0, count: 16)]
    var result: [Part] = []
    for (slot, types) in zip(slots, roles) {
      let i = slot * 128
      let id = Array(entries[(i + 16)..<(i + 32)])
      let start = word(entries, i + 32)
      let last = word(entries, i + 40)
      guard types.contains(Array(entries[i..<(i + 16)])), seen.insert(id).inserted,
        start >= word(header, 40), start <= last, last <= word(header, 48)
      else { throw Invalid("Invalid GPT partition in slot \(slot + 1).") }
      let part = Part(offset: i, start: start * sector, end: (last + 1) * sector)
      guard part.start % 4096 == 0, part.end % 4096 == 0 else {
        throw Invalid("Unaligned GPT partition.")
      }
      result.append(part)
    }
    guard result[0].start <= mib, size - result[5].end <= mib else {
      throw Invalid("Unexpected gap near iSC or System Recovery.")
    }
    for i in 1...4 {
      let end = result[i].end
      guard result[i + 1].start == end || result[i + 1].start == aligned(end) else {
        throw Invalid("Partitions overlap or have an unexpected gap.")
      }
    }
    return result
  }

  private static func derive(_ protective: Data, _ original: Copies, _ ss: Int, _ size: UInt64)
    throws -> ([Region], [Copies])
  {
    let sector = UInt64(ss)
    let last = size / sector - 1
    let tail = last - UInt64(arrayBytes / ss)
    let mbr = Array(protective)
    guard mbr[446] == 0, mbr[450] == 0xEE, word(mbr, 454, 4) == 1,
      word(mbr, 458, 4) == min(last, 0xFFFF_FFFF), mbr[462..<510].allSatisfy({ $0 == 0 }),
      mbr[510] == 0x55, mbr[511] == 0xAA, mbr[512...].allSatisfy({ $0 == 0 })
    else { throw Invalid("Invalid protective MBR.") }
    let header = Array(original.primary.prefix(ss))
    let entries = Array(original.primary.suffix(arrayBytes))
    guard header.starts(with: "EFI PART".utf8), word(header, 8, 4) == 65536,
      word(header, 12, 4) == 92, word(header, 20, 4) == 0, word(header, 24) == 1,
      word(header, 32) == last, word(header, 40) >= 2 + UInt64(arrayBytes / ss),
      word(header, 40) <= word(header, 48), word(header, 48) < tail,
      header[56..<72].contains(where: { $0 != 0 }), word(header, 72) == 2,
      word(header, 80, 4) == 128, word(header, 84, 4) == 128,
      header[92...].allSatisfy({ $0 == 0 })
    else { throw Invalid("Invalid primary GPT header.") }

    func mirror(_ array: [UInt8]) -> Copies {
      let checksum = crc32(array)
      func makeHeader(_ here: UInt64, _ peer: UInt64, _ table: UInt64) -> Data {
        var raw = header
        put(0, in: &raw, at: 16, count: 4)
        put(here, in: &raw, at: 24)
        put(peer, in: &raw, at: 32)
        put(table, in: &raw, at: 72)
        put(checksum, in: &raw, at: 88, count: 4)
        let crc = crc32(raw.prefix(92))
        put(crc, in: &raw, at: 16, count: 4)
        return Data(raw)
      }
      return Copies(
        primary: makeHeader(1, last, 2) + Data(array),
        backup: Data(array) + makeHeader(last, 1, tail))
    }
    // Canonical reconstruction verifies both complete headers, both arrays
    // and all four CRCs before accepting a plan.
    guard mirror(entries) == original else { throw Invalid("GPT copies disagree.") }
    let roles = try parts(entries, header, sector, size)
    var regions: [Region] = []
    var shifted = entries
    var next = aligned(roles[0].end)
    // Stub, ESP and boot move together. Only the root keeps its old end.
    for part in roles[1...4] {
      let length = part.end - part.start
      guard next <= part.start else { throw Invalid("Invalid relocation order.") }
      regions.append((part.start, next, length))
      put(next / sector, in: &shifted, at: part.offset + 32)
      if regions.count < 4 {
        put((next + length) / sector - 1, in: &shifted, at: part.offset + 40)
        next = aligned(next + length)
      }
    }
    guard next <= roles[1].start else { throw Invalid("The prefix would overlap its source.") }
    var prefix = shifted
    let root = roles[4].offset
    prefix[root..<(root + 128)] = entries[root..<(root + 128)]
    return (regions, [original, mirror(prefix), mirror(shifted)])
  }

  private func copies(_ io: any RelocationIO) throws -> Copies {
    let (protective, pair) = try Self.read(io, sectorSize, diskBytes)
    guard protective == mbr else { throw Invalid("The protective MBR changed.") }
    return pair
  }

  private struct Write {
    let backup: Bool
    let index: Int
  }

  private struct Position {
    let lower: Int
    let upper: Int
    let repair: Write?
  }

  private func classify(_ current: Copies) throws -> Position {
    if let stable = tables.firstIndex(of: current) {
      return Position(lower: stable, upper: stable, repair: nil)
    }
    // A torn copy must match one incomplete prefix write, byte for byte.
    // Never repair arbitrary damage from the other copy's CRC alone.
    func torn(_ raw: Data, _ old: Data, _ new: Data) -> Bool {
      guard raw != old, raw != new else { return false }
      var cut = 0
      for (a, b) in zip(raw, new) {
        if a != b { break }
        cut += 1
      }
      return raw.dropFirst(cut) == old.dropFirst(cut)
    }
    var matches: [Position] = []
    for (i, j) in [(0, 1), (1, 0), (1, 2), (2, 1)] {
      let old = tables[i]
      let new = tables[j]
      func record(_ write: Write?) {
        matches.append(Position(lower: min(i, j), upper: max(i, j), repair: write))
      }
      if current.primary == old.primary && current.backup == new.backup {
        record(nil)
      }
      if current.primary == old.primary || current.primary == new.primary,
        torn(current.backup, old.backup, new.backup)
      {
        record(Write(backup: true, index: j))
      }
      if current.backup == new.backup, torn(current.primary, old.primary, new.primary) {
        record(Write(backup: false, index: j))
      }
    }
    guard matches.count == 1 else { throw Invalid("Unrecognized or ambiguous GPT transition.") }
    return matches[0]
  }

  func state(io: any RelocationIO) throws -> String {
    let at = try classify(copies(io))
    return Self.names[at.upper] + (at.lower == at.upper ? "" : "-partial")
  }

  func switchTo(_ state: String, io: any RelocationIO) throws {
    var current = try copies(io)
    let at = try classify(current)
    guard let target = Self.names.firstIndex(of: state),
      (at.lower...at.upper).contains(target)
        || (at.lower == at.upper && abs(target - at.lower) == 1)
    else { throw Invalid("Unknown or nonadjacent GPT switch.") }

    func write(_ step: Write) throws {
      let pair = tables[step.index]
      let data = step.backup ? pair.backup : pair.primary
      let offset = step.backup ? diskBytes - UInt64(data.count) : UInt64(sectorSize)
      guard try copies(io) == current else { throw Invalid("GPT changed before write.") }
      try io.write(at: offset, data: data)
      try io.sync()
      if step.backup {
        current.backup = data
      } else {
        current.primary = data
      }
      guard try copies(io) == current else { throw Invalid("GPT readback mismatch.") }
    }
    // Complete an interrupted write in its existing direction before
    // reversing. A second interruption still has at most one cut.
    if let repair = at.repair { try write(repair) }
    if current.backup != tables[target].backup {
      try write(Write(backup: true, index: target))
    } else {
      // A previous run may have stopped just before its durability barrier.
      try io.sync()
    }
    if current.primary != tables[target].primary {
      try write(Write(backup: false, index: target))
    }
    guard try copies(io) == tables[target] else { throw Invalid("Incomplete GPT switch.") }
  }
}
