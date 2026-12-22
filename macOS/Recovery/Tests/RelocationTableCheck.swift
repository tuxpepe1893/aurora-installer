import Foundation

/// Only the protective MBR and two GPT copies exist in this byte store.
/// No command, device, file handle or filesystem is involved.
@main struct RelocationTableCheck {
  static let mib = RelocationTableFixture.mib
  static let bytes = RelocationTableFixture.bytes
  static let names = ["original", "prefix", "expanded"]
  typealias Blocks = [UInt64: Data]
  enum Fault: Error { case interrupted }

  final class Memory: RelocationIO {
    var size = bytes
    var blocks: Blocks
    var events: [UInt64] = []  // 0 is a durability barrier
    var failAt: Int?
    var cut: Int?
    var shortRead = false
    var dropWrite = false
    var drift = false

    init(_ blocks: Blocks) { self.blocks = blocks }

    func read(at: UInt64, count: Int) throws -> Data {
      guard let data = blocks[at], data.count == count else {
        preconditionFailure("Read outside the GPT fixture")
      }
      return shortRead ? data.dropLast() : data
    }

    func write(at: UInt64, data: Data) throws {
      precondition(at != 0 && blocks[at]?.count == data.count)
      events.append(at)
      if events.count == failAt {
        let n = cut ?? data.count
        let old = blocks[at]!
        blocks[at] = data.prefix(n) + old.dropFirst(n)
        throw Fault.interrupted
      }
      if !dropWrite { blocks[at] = data }
    }

    func sync() throws {
      events.append(0)
      if drift { blocks[0]![0] ^= 1 }
      if events.count == failAt { throw Fault.interrupted }
    }
  }

  static func require(_ check: @autoclosure () throws -> Bool) rethrows {
    let result = try check()
    precondition(result)
  }

  static func refuse(_ run: () throws -> Void) {
    do {
      try run()
      preconditionFailure("Unexpectedly accepted an invalid table or transition")
    } catch {}
  }

  static func interrupted(_ run: () throws -> Void) throws {
    do {
      try run()
      preconditionFailure("Fault injection did not interrupt the switch")
    } catch Fault.interrupted {}
  }

  static func checkRoundTrip(_ ss: Int, _ compact: Bool, _ expected: String) throws {
    let disk = Memory(RelocationTableFixture.fixture(ss, compact))
    let plan = try RelocationTable.prepare(io: disk, sectorSize: ss, diskBytes: bytes)
    precondition(disk.events.isEmpty && plan.sectorSize == ss && plan.diskBytes == bytes)
    let table = try RelocationTable(snapshot: plan.snapshot)
    let regions: [(UInt64, UInt64)] = [(113, 32), (145, 16), (161, 32), (193, 220)]
    precondition(table.regions.count == regions.count)
    for (region, pair) in zip(table.regions, regions) {
      precondition(region == (pair.0 * mib, (pair.0 - 96) * mib, pair.1 * mib))
    }
    let backup = bytes - UInt64(ss + 16384)
    var digestInput = plan.snapshot
    var stages = [disk.blocks]
    for stage in names.dropFirst() {
      try table.switchTo(stage, io: disk)
      try require(table.state(io: disk) == stage)
      precondition(disk.events == [backup, 0, UInt64(ss), 0])
      disk.events.removeAll()
      stages.append(disk.blocks)
      for offset in [0, UInt64(ss), backup] { digestInput += disk.blocks[offset]! }
    }
    precondition(RecoveryDigest.sha256(digestInput) == expected)
    for i in [1, 0] {
      try table.switchTo(names[i], io: disk)
      precondition(disk.blocks == stages[i])
    }
    for (a, b) in [(0, 1), (1, 2), (2, 1), (1, 0)] {
      let partial = names[max(a, b)] + "-partial"
      for stop in 1...4 {
        let cut = Memory(stages[a])
        cut.failAt = stop
        try interrupted { try table.switchTo(names[b], io: cut) }
        try require(table.state(io: cut) == (stop <= 2 ? partial : names[b]))
        for goal in [a, b] {
          let resume = Memory(cut.blocks)
          try table.switchTo(names[goal], io: resume)
          precondition(resume.blocks == stages[goal])
        }
      }
      // Every distinct torn image ends at one of the bytes that differ.
      // Include cuts through the CRCs as well as through the entry array.
      for offset in [backup, UInt64(ss)] {
        let old = stages[a][offset]!
        let new = stages[b][offset]!
        let changes = old.indices.filter { old[$0] != new[$0] }
        precondition(changes.count > 1)
        let interrupted = Memory(stages[a])
        if offset != backup { interrupted.blocks[backup] = stages[b][backup] }
        for index in changes.dropLast() {
          let cut = index + 1
          interrupted.blocks[offset] = new.prefix(cut) + old.dropFirst(cut)
          try require(table.state(io: interrupted) == partial)
        }
        if offset != backup {
          interrupted.blocks[backup] = stages[a][backup]
          refuse { try table.switchTo(names[b], io: interrupted) }
          precondition(interrupted.events.isEmpty)
        }
      }
      for stop in [1, 3] {
        let torn = Memory(stages[a])
        torn.failAt = stop
        torn.cut = stop == 1 ? 1024 : 100
        try interrupted { try table.switchTo(names[b], io: torn) }
        try require(table.state(io: torn) == partial)
        refuse { try table.switchTo(names[3 - a - b], io: torn) }
        let reverse = Memory(torn.blocks)
        try table.switchTo(names[a], io: reverse)
        precondition(reverse.blocks == stages[a])
        for (index, at) in reverse.events.enumerated() {
          let again = Memory(torn.blocks)
          again.failAt = index + 1
          again.cut = at == backup ? 1536 : 128
          try interrupted { try table.switchTo(names[a], io: again) }
          let resume = Memory(again.blocks)
          try table.switchTo(names[a], io: resume)
          precondition(resume.blocks == stages[a])
        }
      }
    }
    let split = Memory(stages[0])
    split.blocks[backup] = stages[2][backup]
    refuse { try table.switchTo("prefix", io: split) }
    precondition(split.events.isEmpty)
  }

  static func checkSmall() throws {
    for sector in [512, 4096] {
      for compact in [false, true] {
        let blocks = RelocationTableFixture.fixture(sector, compact, small: true)
        let disk = Memory(blocks)
        disk.size = RelocationTableFixture.smallBytes
        let plan = try RelocationTable.prepare(io: disk, sectorSize: sector, diskBytes: disk.size)
        let expected: [(UInt64, UInt64, UInt64)] = [(5, 2, 1), (6, 3, 1), (7, 4, 1), (8, 5, 7)]
        precondition(plan.regions.count == expected.count)
        for (region, triple) in zip(plan.regions, expected) {
          precondition(region == (triple.0 * mib, triple.1 * mib, triple.2 * mib))
        }
        for state in ["prefix", "expanded", "prefix", "original"] {
          try plan.switchTo(state, io: disk)
          try require(plan.state(io: disk) == state)
        }
        precondition(disk.blocks == blocks)
      }
    }
  }

  static func checkRefusals() throws {
    let ss = 4096
    let clean = RelocationTableFixture.fixture(ss, false)
    let table = try RelocationTable.prepare(io: Memory(clean), sectorSize: ss, diskBytes: bytes)
    for bad in [Data(), table.snapshot.dropLast(), table.snapshot + Data([0])] {
      refuse { _ = try RelocationTable(snapshot: bad) }
    }
    var damaged = table.snapshot
    damaged[20 + ss] ^= 1
    refuse { _ = try RelocationTable(snapshot: damaged) }
    // Mutations are before fixture CRC calculation. Even a consistent pair
    // must have exactly the expected identities, roles, order and geometry.
    let mutations: [(inout Data) -> Void] = [
      { $0[128] = 1 }, { $0[7 * 128 + 44] = 1 }, { $0[256] ^= 1 },
      { $0[5 * 128 + 31] = 5 }, { $0[5 * 128 + 32] ^= 1 },
      {
        $0[5 * 128 + 40] = 255
        $0[5 * 128 + 41] = 255
      },
    ]
    for change in mutations {
      let bad = Memory(RelocationTableFixture.fixture(ss, false, change: change))
      refuse { _ = try RelocationTable.prepare(io: bad, sectorSize: ss, diskBytes: bytes) }
      precondition(bad.events.isEmpty)
    }
    for at in clean.keys {
      let bad = Memory(clean)
      bad.blocks[at]![100] ^= 1
      refuse { try table.switchTo("prefix", io: bad) }
      precondition(bad.events.isEmpty)
    }
    let disk = Memory(clean)
    refuse { try table.switchTo("expanded", io: disk) }
    refuse { try table.switchTo("unknown", io: disk) }
    refuse { try table.switchTo("prefix", io: Memory(RelocationTableFixture.fixture(ss, true))) }
    disk.size -= 1
    refuse { _ = try table.state(io: disk) }
    disk.size = bytes
    disk.shortRead = true
    refuse { _ = try table.state(io: disk) }
    precondition(disk.events.isEmpty)
    for dropped in [true, false] {
      let faulty = Memory(clean)
      faulty.dropWrite = dropped
      faulty.drift = !dropped
      refuse { try table.switchTo("prefix", io: faulty) }
      precondition(faulty.blocks[UInt64(ss)] == clean[UInt64(ss)])
    }
  }

  static func main() throws {
    // SHA-256 of the Python snapshot followed by PMBR, primary and backup
    // bytes of each subsequent independent fixture, prefix then expanded.
    try checkRoundTrip(
      512, false, "cfdfe779eb0e17e81af9ce921404295bdf273e434e8cb555628e39c38df8e0fa")
    try checkRoundTrip(
      4096, false, "f0421807d2cb545579ce348d0d2f7c18c58b167165a19d3ce9317727069e31cc")
    try checkRoundTrip(
      512, true, "019f8b5b433201d3226b168ae1916e6f990bccb21b2e497facdc0520ab86cba8")
    try checkRoundTrip(
      4096, true, "dc08035620088c07882295a0ed2282033091a1c1a741373c3cc067c5fddc498b")
    try checkSmall()
    try checkRefusals()
    print("PASS synthetic GPT tables, Python parity, interruptions and rollback")
  }
}
