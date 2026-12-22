import Foundation

/// A 1TR rehearsal of Aurora's single encrypted root layout. Both the initial
/// snapshot and all rollback states are AFTER a hypothetical macOS removal.
/// There is deliberately no path here to delete a container, open a device,
/// enable the feature, unlock a volume or accept a receipt as authorization.
struct RelocationSession {
  enum Failure: Error {
    case invalidRecord, stale, conflict, alreadyReleased
  }

  enum Goal {
    case expanded, original
  }

  struct Identity: Equatable {
    let operation: UUID
    let bindingSHA256: String
    let manifestSHA256: String
  }

  struct Record {
    let bytes: Data
    let identity: Identity
  }

  /// A live integration would have to recover this from independent durable
  /// storage. Replaying an old manifest after release must never reopen a move.
  enum Custody {
    case exclusive(Identity)
    case released
  }

  let identity: Identity
  let table: RelocationTable
  private let prefix: [RelocationContents]
  private let root: RelocationContents
  private static let maximumBytes = 96 << 20

  private static func header(_ operation: UUID) throws -> Data {
    guard operation.uuidString != "00000000-0000-0000-0000-000000000000" else {
      throw Failure.invalidRecord
    }
    return Data("Aurora-1TR-simulation-v1\n\(operation.uuidString.lowercased())\n".utf8)
  }

  private static func append(_ bytes: Data, to output: inout Data) throws {
    guard !bytes.isEmpty, bytes.count <= maximumBytes - 4 - output.count else {
      throw Failure.invalidRecord
    }
    var length = UInt32(bytes.count).bigEndian
    withUnsafeBytes(of: &length) { output.append(contentsOf: $0) }
    output.append(bytes)
  }

  private static func ranges(_ table: RelocationTable) throws -> [RelocationContents.Range] {
    // This rehearsal only covers an overlapping root. A gap beyond the old
    // source would leave uninventoried bytes in the expanded partition.
    guard table.regions.count == 4, let root = table.regions.last,
      root.source > root.destination, root.source - root.destination < root.length
    else { throw Failure.invalidRecord }
    return try table.regions.map { region in
      guard region.destination < region.source else { throw Failure.conflict }
      let gap = region.source - region.destination
      return try RelocationContents.Range(
        source: region.source, destination: region.destination, length: region.length,
        diskBytes: table.diskBytes, sector: table.sectorSize, pieceBytes: Int(min(8 << 20, gap)))
    }
  }

  /// Create exactly once in an uninterrupted original state. The test harness
  /// retains the returned identity independently of the serialized record.
  static func prepare(io: any RelocationIO, table: RelocationTable, operation: UUID) throws
    -> Record
  {
    try io.sync()
    guard try table.state(io: io) == "original" else { throw Failure.stale }
    var bytes = try header(operation)
    try append(table.snapshot, to: &bytes)
    let binding = RecoveryDigest.sha256(bytes)
    for range in try ranges(table) {
      let part = try RelocationContents.inventory(io: io, range: range, binding: binding)
      try append(part, to: &bytes)
    }
    guard try table.state(io: io) == "original" else { throw Failure.stale }
    return Record(
      bytes: bytes,
      identity: Identity(
        operation: operation, bindingSHA256: binding, manifestSHA256: RecoveryDigest.sha256(bytes)))
  }

  init(record: Data, expected: Identity) throws {
    let header = try Self.header(expected.operation)
    guard record.count <= Self.maximumBytes, record.starts(with: header),
      RecoveryDigest.sha256(record) == expected.manifestSHA256
    else { throw Failure.invalidRecord }
    var position = record.startIndex + header.count
    func frame() throws -> Data {
      guard record.endIndex - position >= 4 else { throw Failure.invalidRecord }
      let end = position + 4
      let count = record[position..<end].reduce(0) { $0 * 256 + Int($1) }
      guard count > 0, count <= record.endIndex - end else { throw Failure.invalidRecord }
      position = end + count
      return record.subdata(in: end..<position)
    }
    let snapshot = try frame()
    guard snapshot.count <= 64 << 10,
      RecoveryDigest.sha256(record.prefix(position - record.startIndex)) == expected.bindingSHA256
    else { throw Failure.invalidRecord }
    let checked = try RelocationTable(snapshot: snapshot)
    var parts: [RelocationContents] = []
    for range in try Self.ranges(checked) {
      let part = try frame()
      // The external digest above covers the entire ordered record. A hash
      // stored alongside a piece would not authenticate the inventory.
      let contents = try RelocationContents(
        range: range, binding: expected.bindingSHA256, inventory: part,
        pinnedSHA256: RecoveryDigest.sha256(part))
      parts.append(contents)
    }
    guard position == record.endIndex, parts.count == 4 else { throw Failure.invalidRecord }
    identity = expected
    table = checked
    root = parts.removeLast()
    prefix = parts
  }

  private func verifyPrefix(_ io: any RelocationIO, original: Bool) throws {
    for volume in prefix { try volume.verify(io: io, atOriginal: original) }
  }

  private func verifyStable(_ io: any RelocationIO, original: Bool) throws {
    let required = original ? "original" : "expanded"
    guard try table.state(io: io) == required else { throw Failure.stale }
    try verifyPrefix(io, original: original)
    try root.verify(io: io, atOriginal: original)
    if !original { try root.verifyUnwrittenTail(io: io) }
    guard try table.state(io: io) == required else { throw Failure.stale }
  }

  /// The caller has to retain exclusive ownership from the initial inventory
  /// until release. A second failure during a reversal can be resumed in either
  /// direction. The GPT tells us which payloads must already be authoritative.
  func run(io: any RelocationIO, goal: Goal, custody: Custody) throws {
    guard case .exclusive(let held) = custody else { throw Failure.alreadyReleased }
    guard held == identity else { throw Failure.stale }
    try io.sync()
    let forward = goal == .expanded
    let current = try table.state(io: io)
    switch current {
    case "original":
      try verifyStable(io, original: true)
      if !forward { return }
      for volume in prefix { try volume.relocate(io: io, direction: .towardStart) }
      try verifyPrefix(io, original: false)
      try verifyStable(io, original: true)
      try table.switchTo("prefix", io: io)

    case "prefix-partial":
      // Both sets of prefix bytes must be intact across this table write.
      try verifyPrefix(io, original: true)
      try verifyPrefix(io, original: false)
      try root.verify(io: io, atOriginal: true)
      try table.switchTo(forward ? "prefix" : "original", io: io)
      if !forward { return try verifyStable(io, original: true) }

    case "prefix":
      // This GPT can point at a partially overwritten root. It is never
      // a signal that the disk can be released for ordinary boot.
      try root.verifyUnwrittenTail(io: io)

    case "expanded", "expanded-partial":
      // Never roll an already modified (for example mounted) destination back
      // over its old bytes. The old header alone cannot prove the move safe.
      if current == "expanded" && forward { return try verifyStable(io, original: false) }
      try verifyPrefix(io, original: false)
      try root.verify(io: io, atOriginal: false)
      try root.verifyUnwrittenTail(io: io)
      try table.switchTo(forward ? "expanded" : "prefix", io: io)
      if forward { return try verifyStable(io, original: false) }

    default:
      throw Failure.conflict
    }

    guard try table.state(io: io) == "prefix" else { throw Failure.stale }
    try verifyPrefix(io, original: false)
    try root.relocate(io: io, direction: forward ? .towardStart : .towardEnd)
    if !forward {
      // The shifted encrypted bytes can overlap the old stub, ESP and /boot.
      // Restore those ranges only after restoring the entire original root.
      for volume in prefix.reversed() { try volume.relocate(io: io, direction: .towardEnd) }
      try verifyPrefix(io, original: true)
    }
    try verifyPrefix(io, original: false)
    try root.verify(io: io, atOriginal: !forward)
    if forward { try root.verifyUnwrittenTail(io: io) }
    guard try table.state(io: io) == "prefix" else { throw Failure.stale }
    try table.switchTo(forward ? "expanded" : "original", io: io)
    try verifyStable(io, original: !forward)
  }
}
