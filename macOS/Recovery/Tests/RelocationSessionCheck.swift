import Foundation

/// Small enough to model the entire disk in memory. The iSC and the final
/// System Recovery boundary stay outside the permitted writes.
@main
private enum CheckSession {
  typealias Fixture = RelocationTableFixture
  typealias Session = RelocationSession
  static let operation = UUID(uuidString: "984D64BB-9C53-4BA1-8196-1C60C6C2FD2A")!
  static let unit = Int(Fixture.mib)

  enum Event: Equatable {
    case write(Int, Int)
    case barrier
  }

  enum Cut: Error { case stopped }

  final class Disk: RelocationIO {
    var data: Data
    let sector: Int
    var size: UInt64 { UInt64(data.count) }
    var events: [Event] = []
    var stop: Int?
    var written: Int?

    init(_ source: Data, sector: Int) {
      data = source
      self.sector = sector
    }

    func read(at: UInt64, count: Int) throws -> Data {
      precondition(at + UInt64(count) <= size)
      return data.subdata(in: Int(at)..<(Int(at) + count))
    }

    func write(at: UInt64, data block: Data) throws {
      let index = Int(at)
      let count = block.count
      // Permit only mirrored GPT copies or the union of movable partitions.
      let table = count == sector + 16384 && (index == sector || index == data.count - count)
      let body = index >= 2 * unit && index + count <= 15 * unit
      precondition(table || body)
      precondition(index % sector == 0 && count % sector == 0)
      events.append(.write(index, count))
      let n = stop == events.count ? min(count, written ?? count) : count
      data.replaceSubrange(index..<(index + n), with: block.prefix(n))
      if stop == events.count { throw Cut.stopped }
    }

    func sync() throws {
      events.append(.barrier)
      if stop == events.count { throw Cut.stopped }
    }
  }

  static func expectRefusal(_ f: () throws -> Void) {
    do {
      try f()
      fatalError("untrusted relocation accepted")
    } catch {}
  }

  static func contents(_ sector: Int, _ compact: Bool) -> Data {
    var data = Data()
    data.reserveCapacity(Int(Fixture.smallBytes))
    for index in 0..<256 {
      data.append(Data(repeating: UInt8(index), count: unit / 16))
    }
    for (start, block) in Fixture.fixture(sector, compact, small: true) {
      data.replaceSubrange(Int(start)..<(Int(start) + block.count), with: block)
    }
    return data
  }

  static func check(
    _ disk: Disk, _ table: RelocationTable, _ data: Data, _ forward: Bool
  ) throws {
    let end = data.count - disk.sector - 16384
    let state = try table.state(io: disk)
    precondition(state == (forward ? "expanded" : "original"))
    // The Apple system and fallback, all retained prefix bytes (including
    // paired Recovery), and every old root byte must be bit-for-bit identical.
    precondition(data.prefix(disk.sector) == disk.data.prefix(disk.sector))
    precondition(data[unit..<(2 * unit)] == disk.data[unit..<(2 * unit)])
    precondition(data[(15 * unit)..<end] == disk.data[(15 * unit)..<end])
    let start = (forward ? 2 : 5) * unit
    precondition(data[(5 * unit)..<(15 * unit)] == disk.data[start..<(start + 10 * unit)])
    if !forward {
      let copySize = disk.sector + 16384
      let last = disk.sector + copySize
      precondition(data.prefix(last) == disk.data.prefix(last))
      precondition(data.suffix(copySize) == disk.data.suffix(copySize))
    }
  }

  static func run(
    _ record: Session.Record, _ disk: Disk, _ forward: Bool
  ) throws {
    // Each attempt starts cold with the immutable record, not a saved cursor.
    let session = try Session(record: record.bytes, expected: record.identity)
    try session.run(
      io: disk, goal: forward ? .expanded : .original, custody: .exclusive(record.identity))
  }

  static func interrupt(
    _ record: Session.Record, _ disk: Disk, _ forward: Bool, _ at: Int, _ prefix: Int?
  ) throws {
    disk.stop = at
    disk.written = prefix
    do {
      try run(record, disk, forward)
      fatalError("missed interruption")
    } catch Cut.stopped {}
  }

  static func exercise(sector: Int, compact: Bool, exhaustive: Bool) throws -> Int {
    let data = contents(sector, compact)
    let disk = Disk(data, sector: sector)
    let table = try RelocationTable.prepare(io: disk, sectorSize: sector, diskBytes: disk.size)
    let record = try Session.prepare(io: disk, table: table, operation: operation)
    precondition(disk.events == [.barrier])
    let moved = Disk(data, sector: sector)
    try run(record, moved, true)
    try check(moved, table, data, true)
    let rolledBack = Disk(moved.data, sector: sector)
    try run(record, rolledBack, false)
    try check(rolledBack, table, data, false)
    for (result, forward) in [(moved, true), (rolledBack, false)] {
      let again = Disk(result.data, sector: sector)
      try run(record, again, forward)
      precondition(again.data == result.data && again.events == [.barrier])
    }
    let session = try Session(record: record.bytes, expected: record.identity)
    expectRefusal { try session.run(io: disk, goal: .expanded, custody: .released) }
    let stale = Session.Identity(
      operation: UUID(), bindingSHA256: record.identity.bindingSHA256,
      manifestSHA256: record.identity.manifestSHA256)
    expectRefusal { try session.run(io: disk, goal: .expanded, custody: .exclusive(stale)) }
    expectRefusal { _ = try Session(record: record.bytes, expected: stale) }
    let switched = Disk(moved.data, sector: sector)
    expectRefusal { _ = try Session.prepare(io: switched, table: table, operation: operation) }
    var changed = record.bytes
    changed[changed.count - 1] ^= 1
    for damaged in [changed, Data(record.bytes.dropLast()), record.bytes + Data([0])] {
      expectRefusal { _ = try Session(record: damaged, expected: record.identity) }
    }
    precondition(disk.data == data)
    // Treat writes to the newly addressable space as real writes, even
    // when every byte of the relocated payload still matches the inventory.
    for byte in [5 * unit + 123, 12 * unit, 13 * unit + 123, 15 * unit - 1] {
      for goal in [false, true] {
        let dirty = Disk(moved.data, sector: sector)
        dirty.data[byte] ^= 1
        expectRefusal { try run(record, dirty, goal) }
        precondition(dirty.events == [.barrier])
      }
    }

    if sector == 4096 && !compact {
      print("Synthetic inventory", record.identity.bindingSHA256, record.identity.manifestSHA256)
    }
    guard exhaustive else { return 0 }
    var count = 0
    for forward in [true, false] {
      let steps = forward ? moved.events : rolledBack.events
      let start = forward ? data : moved.data
      var gptWrites = 0
      for (index, event) in steps.enumerated() {
        var prefixes: [Int?] = [nil]
        var partial: (cut: Int, state: String)?
        if case .write(let offset, let size) = event {
          // Uncommitted, torn and fully persisted write followed by loss.
          if size == sector + 16384 {
            // The backup starts with entries, the primary with its header.
            let cut = offset == sector ? 48 : 1024
            let first = gptWrites < 2
            partial = (cut, first == forward ? "prefix-partial" : "expanded-partial")
            gptWrites += 1
          }
          prefixes = [0, partial?.cut ?? size / 2, size]
        }
        for prefix in prefixes {
          let damaged = Disk(start, sector: sector)
          try interrupt(record, damaged, forward, index + 1, prefix)
          if let partial, prefix == partial.cut {
            let actual = try table.state(io: damaged)
            precondition(actual == partial.state)
            if actual == "expanded-partial" {
              for goal in [false, true] {
                let dirty = Disk(damaged.data, sector: sector)
                dirty.data[12 * unit] ^= 1
                expectRefusal { try run(record, dirty, goal) }
                precondition(dirty.events == [.barrier])
              }
            }
          }
          for goal in [true, false] {
            let resumed = Disk(damaged.data, sector: sector)
            try run(record, resumed, goal)
            try check(resumed, table, data, goal)
            count += 1
          }
        }
      }
      precondition(gptWrites == 4)
    }
    // Cut after a write that has overwritten the old root, then cut once more
    // partway through restoring that old root. Either direction must still work.
    let first = moved.events.firstIndex(of: .write(8 * unit, 3 * unit))!
    let broken = Disk(data, sector: sector)
    try interrupt(record, broken, true, first + 1, nil)
    for goal in [false, true] {
      let dirty = Disk(broken.data, sector: sector)
      dirty.data[12 * unit] ^= 1
      expectRefusal { try run(record, dirty, goal) }
      precondition(dirty.events == [.barrier])
    }
    let undo = Disk(broken.data, sector: sector)
    try run(record, undo, false)
    let restore = undo.events.firstIndex(of: .write(8 * unit, 3 * unit))!
    let twice = Disk(broken.data, sector: sector)
    try interrupt(record, twice, false, restore + 1, unit / 2)
    for goal in [true, false] {
      let recovered = Disk(twice.data, sector: sector)
      try run(record, recovered, goal)
      try check(recovered, table, data, goal)
      count += 1
    }
    return count
  }

  static func main() throws {
    var count = 0
    for sector in [512, 4096] {
      for compact in [false, true] {
        count += try exercise(
          sector: sector, compact: compact, exhaustive: sector == 4096 && !compact)
      }
    }
    print("PASS 4 full layouts and \(count) interruption outcomes across data and GPT switches")
  }
}
