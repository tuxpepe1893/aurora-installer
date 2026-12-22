import Foundation

/// Every read and write in these tests is to an array private to the process.
private final class Image: RelocationIO {
  enum Fault: Error { case power, sync, outOfBounds }

  var bytes: Data
  var size: UInt64 { UInt64(bytes.count) }
  var cut: Int?
  var writtenPrefix = 0
  var failSync: Int?
  var shortRead = false
  var corrupt = false
  var writes = 0
  var syncs = 0
  var starts: [UInt64] = []

  init(_ contents: Data) { bytes = contents }

  func read(at: UInt64, count: Int) throws -> Data {
    guard at <= size, count >= 0, UInt64(count) <= size - at else { throw Fault.outOfBounds }
    let end = Int(at) + count - (shortRead ? 1 : 0)
    return bytes.subdata(in: Int(at)..<end)
  }

  func write(at: UInt64, data: Data) throws {
    guard at <= size, UInt64(data.count) <= size - at else { throw Fault.outOfBounds }
    writes += 1
    starts.append(at)
    let size = cut == writes ? min(writtenPrefix, data.count) : data.count
    bytes.replaceSubrange(Int(at)..<(Int(at) + size), with: data.prefix(size))
    if cut == writes { throw Fault.power }
    if corrupt { bytes[Int(at)] ^= 1 }
  }

  func sync() throws {
    syncs += 1
    if failSync == syncs { throw Fault.sync }
  }
}

@main
private enum CheckContents {
  typealias Contents = RelocationContents
  typealias Span = Contents.Range
  static let binding = RecoveryDigest.sha256(Data("reviewed synthetic plan".utf8))

  static func expectRefusal(_ body: () throws -> Void) {
    do {
      try body()
      fatalError("unexpected success")
    } catch {}
  }

  static func range(_ sector: Int, displacement: Int, pieces: Int) throws -> Span {
    try Span(
      source: UInt64(sector * (3 + displacement)), destination: UInt64(3 * sector),
      length: UInt64(17 * sector), diskBytes: UInt64(48 * sector), sector: sector,
      pieceBytes: pieces * sector)
  }

  static func initial(_ span: Span) -> Data {
    var data = Data(repeating: 0xAE, count: Int(span.diskBytes))
    for index in 0..<Int(span.length) {
      data[Int(span.source) + index] = UInt8((index / span.sector * 13 + index % 173) & 255)
    }
    return data
  }

  static func manifest(_ io: Image, _ span: Span) throws -> Contents {
    let bytes = try Contents.inventory(io: io, range: span, binding: binding)
    return try Contents(
      range: span, binding: binding, inventory: bytes, pinnedSHA256: RecoveryDigest.sha256(bytes))
  }

  static func checkCopies(_ span: Span, _ original: Data, _ image: Image, _ atStart: Bool) throws {
    let lo = Int(span.destination)
    let hi = Int(span.source + span.length)
    let source = Int(span.source)
    let target = atStart ? lo : source
    let length = Int(span.length)
    precondition(image.bytes.prefix(lo) == original.prefix(lo))
    precondition(image.bytes[hi...] == original[hi...])
    precondition(image.bytes[target..<(target + length)] == original[source..<hi])
    let expected = image.starts.sorted(by: atStart ? (<) : (>))
    precondition(image.starts == expected)
  }

  static func interruptions(_ span: Span) throws -> Int {
    var attempts = 0
    let original = initial(span)
    let image = Image(original)
    let payload = try manifest(image, span)
    let overlaps = span.source - span.destination < span.length
    if overlaps {
      try payload.verifyUnwrittenTail(io: image)
    } else {
      expectRefusal { try payload.verifyUnwrittenTail(io: image) }
    }
    try payload.relocate(io: image, direction: .towardStart)
    try checkCopies(span, original, image, true)
    let moved = image.bytes
    if overlaps {
      try payload.verifyUnwrittenTail(io: image)
      let begin = Int(span.destination + span.length)
      let end = Int(span.source + span.length)
      for byte in stride(from: begin, to: end, by: span.sector) {
        let dirty = Image(moved)
        dirty.bytes[byte] ^= 1
        try payload.verify(io: dirty, atOriginal: false)
        expectRefusal { try payload.verifyUnwrittenTail(io: dirty) }
        precondition(dirty.writes == 0)
      }
    }
    let writes = image.writes
    try payload.relocate(io: image, direction: .towardStart)
    precondition(image.writes == writes)
    for left in [true, false] {
      let direction: Contents.Direction = left ? .towardStart : .towardEnd
      let full = Image(left ? original : moved)
      try payload.relocate(io: full, direction: direction)
      try checkCopies(span, original, full, left)
      precondition(full.syncs == full.writes + 1)
      if full.writes == 0 {
        // With disjoint ranges, the original survives a complete forward copy.
        precondition(!left && span.source - span.destination >= span.length)
        try checkCopies(span, original, full, false)
        continue
      }
      func recover(_ damaged: Data) throws {
        for towardStart in [true, false] {
          let resumed = Image(damaged)
          if overlaps { try payload.verifyUnwrittenTail(io: resumed) }
          try payload.relocate(io: resumed, direction: towardStart ? .towardStart : .towardEnd)
          if overlaps { try payload.verifyUnwrittenTail(io: resumed) }
          try checkCopies(span, original, resumed, towardStart)
          attempts += 1
        }
      }
      for number in 1...full.writes {
        for prefix in [0, 1, span.sector, span.pieceBytes - 1, span.pieceBytes] {
          let broken = Image(left ? original : moved)
          broken.cut = number
          broken.writtenPrefix = prefix
          do {
            try payload.relocate(io: broken, direction: direction)
            fatalError("write fault missed")
          } catch Image.Fault.power {}
          try recover(broken.bytes)
        }
      }
      for number in 1...full.syncs {
        let broken = Image(left ? original : moved)
        broken.failSync = number
        do {
          try payload.relocate(io: broken, direction: direction)
          fatalError("flush fault missed")
        } catch Image.Fault.sync {}
        try recover(broken.bytes)
      }
    }
    return attempts
  }

  static func rejectDamage() throws {
    let span = try range(4096, displacement: 5, pieces: 3)
    let image = Image(initial(span))
    let inventory = try Contents.inventory(io: image, range: span, binding: binding)
    let pin = RecoveryDigest.sha256(inventory)
    func decode(_ data: Data, _ hash: String) throws -> Contents {
      try Contents(range: span, binding: binding, inventory: data, pinnedSHA256: hash)
    }
    let payload = try decode(inventory, pin)
    for size in [0, 1, inventory.count - 1] {
      let short = Data(inventory.prefix(size))
      expectRefusal { _ = try decode(short, RecoveryDigest.sha256(short)) }
    }
    for index in [0, inventory.count - 1] {
      var tampered = inventory
      tampered[index] = 255
      expectRefusal { _ = try decode(tampered, pin) }
      expectRefusal { _ = try decode(tampered, RecoveryDigest.sha256(tampered)) }
    }
    let longer = inventory + Data([0])
    expectRefusal { _ = try decode(longer, RecoveryDigest.sha256(longer)) }
    expectRefusal {
      _ = try Contents(
        range: span, binding: pin, inventory: inventory, pinnedSHA256: pin)
    }
    expectRefusal {
      _ = try Contents(
        range: range(4096, displacement: 6, pieces: 3), binding: binding,
        inventory: inventory, pinnedSHA256: pin)
    }
    let shortDisk = Image(Data(image.bytes.dropLast()))
    expectRefusal { try payload.relocate(io: shortDisk, direction: .towardStart) }
    image.shortRead = true
    expectRefusal { _ = try manifest(image, span) }
    expectRefusal { try payload.relocate(io: image, direction: .towardEnd) }
    image.shortRead = false
    image.bytes[Int(span.source + span.length - 1)] ^= 1
    expectRefusal { try payload.relocate(io: image, direction: .towardStart) }
    precondition(image.writes == 0 && shortDisk.writes == 0)
    image.bytes = initial(span)
    image.corrupt = true
    expectRefusal { try payload.relocate(io: image, direction: .towardStart) }
    precondition(image.writes == 1)
    image.corrupt = false
    try payload.relocate(io: image, direction: .towardEnd)
    try payload.verify(io: image, atOriginal: true)
    let repeated = Image(Data(repeating: 0, count: Int(span.diskBytes)))
    try manifest(repeated, span).relocate(io: repeated, direction: .towardStart)
    precondition(repeated.writes == 0)
  }

  static func geometry() throws {
    for (src, dst, length, capacity, sector, chunk) in [
      (UInt64.max, UInt64(4096), UInt64(4096), UInt64.max, 4096, 4096),
      (8192, 4096, 0, 65536, 4096, 4096), (8192, 8192, 512, 65536, 512, 512),
      (8192, 0, 4096, 65536, 4096, 4096), (8192, 512, 4096, 65536, 4096, 4096),
      (8192, 4096, 65536, 65536, 4096, 4096), (8192, 4096, 1, 65536, 4096, 4096),
      (8192, 4096, 4096, 65536, 0, 4096), (8192, 4096, 4096, 65536, 512, -1),
      (8192, 4096, 4096, 65536, 4096, 8192), (8192, 4096, 4096, 65536, 512, 0),
      (8192, 4096, 1 << 30, 2 << 30, 512, 512),
    ] {
      expectRefusal {
        _ = try Span(
          source: src, destination: dst, length: length, diskBytes: capacity, sector: sector,
          pieceBytes: chunk)
      }
    }
    // Scale the address arithmetic without allocating or opening a physical disk.
    let large = try Span(
      source: 156 << 30, destination: 8 << 30, length: 309 << 30,
      diskBytes: 471 << 30, sector: 4096)
    precondition(large.count == 309 * 128)
  }

  static func main() throws {
    precondition(
      RecoveryDigest.sha256(Data("abc".utf8))
        == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    var count = 0
    for sector in [512, 4096] {
      for gap in [3, 4, 7, 16, 17, 19] {
        count += try interruptions(range(sector, displacement: gap, pieces: 3))
      }
    }
    try rejectDamage()
    try geometry()
    print("PASS \(count) resume and rollback results, geometry, integrity and readback refusals")
  }
}
