import Foundation

/// A content inventory for one closed source and a destination to its left.
/// The caller must pin the inventory outside both ranges before the first write.
/// There is no privileged adapter or implicit device selection here.
struct RelocationContents {
  enum Failure: Error {
    case geometry, binding, shortRead, missingPiece, readback, changed
  }

  enum Direction {
    case towardStart, towardEnd
  }

  struct Range {
    let source: UInt64
    let destination: UInt64
    let length: UInt64
    let diskBytes: UInt64
    let sector: Int
    let pieceBytes: Int

    init(
      source: UInt64, destination: UInt64, length: UInt64, diskBytes: UInt64, sector: Int,
      pieceBytes: Int = 8 << 20
    ) throws {
      guard sector == 512 || sector == 4096,
        diskBytes <= UInt64(Int64.max), source > destination, destination > 0, length > 0,
        source < diskBytes, length <= diskBytes - source,
        [diskBytes, length, source, destination].allSatisfy({ $0 % UInt64(sector) == 0 }),
        pieceBytes >= sector, pieceBytes <= 16 << 20, pieceBytes % sector == 0,
        UInt64(pieceBytes) <= source - destination,
        (length - 1) / UInt64(pieceBytes) < 1 << 20
      else { throw Failure.geometry }
      self.source = source
      self.destination = destination
      self.length = length
      self.diskBytes = diskBytes
      self.sector = sector
      self.pieceBytes = pieceBytes
    }

    var count: Int { Int((length - 1) / UInt64(pieceBytes)) + 1 }

    fileprivate func piece(_ index: Int) -> (offset: UInt64, count: Int) {
      let offset = UInt64(index) * UInt64(pieceBytes)
      return (offset, Int(min(length - offset, UInt64(pieceBytes))))
    }

    fileprivate func header(_ binding: String) throws -> Data {
      guard Self.digestText(binding.utf8) else { throw Failure.binding }
      let values = [source, destination, length, diskBytes, UInt64(sector), UInt64(pieceBytes)]
      return Data(
        (["Aurora-relocation-v1", binding] + values.map { String($0) })
          .joined(separator: "\n").appending("\n").utf8)
    }

    fileprivate static func digestText<C: Collection>(_ text: C) -> Bool where C.Element == UInt8 {
      text.count == 64 && text.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
  }

  let range: Range
  private let inventory: Data
  private let start: Int

  /// First pass only. Do not recreate this after any interrupted write.
  static func inventory(io: any RelocationIO, range: Range, binding: String) throws -> Data {
    guard io.size == range.diskBytes else { throw Failure.geometry }
    var output = try range.header(binding)
    output.reserveCapacity(output.count + 64 * range.count)
    for index in 0..<range.count {
      let part = range.piece(index)
      let block = try io.read(at: range.source + part.offset, count: part.count)
      guard block.count == part.count else { throw Failure.shortRead }
      output.append(contentsOf: RecoveryDigest.sha256(block).utf8)
    }
    return output
  }

  /// Bind to the separately retained original geometry, plan and inventory digest.
  /// All sizes come from the reviewed range, never from untrusted inventory bytes.
  init(range: Range, binding: String, inventory: Data, pinnedSHA256: String) throws {
    let header = try range.header(binding)
    guard inventory.count == header.count + 64 * range.count,
      inventory.starts(with: header), RecoveryDigest.sha256(inventory) == pinnedSHA256
    else { throw Failure.binding }
    let first = inventory.startIndex + header.count
    for index in 0..<range.count {
      let pos = first + index * 64
      guard Range.digestText(inventory[pos..<(pos + 64)]) else { throw Failure.binding }
    }
    self.range = range
    self.inventory = inventory
    self.start = first
  }

  private func verified(_ index: Int, from base: UInt64, io: any RelocationIO) throws -> Data? {
    guard io.size == range.diskBytes else { throw Failure.geometry }
    let part = range.piece(index)
    let data = try io.read(at: base + part.offset, count: part.count)
    guard data.count == part.count else { throw Failure.shortRead }
    let pos = start + index * 64
    let digest = RecoveryDigest.sha256(data)
    return digest.utf8.elementsEqual(inventory[pos..<(pos + 64)]) ? data : nil
  }

  func verify(io: any RelocationIO, atOriginal: Bool) throws {
    let base = atOriginal ? range.source : range.destination
    for index in 0..<range.count {
      guard try verified(index, from: base, io: io) != nil else { throw Failure.changed }
    }
  }

  /// The new end of the root is still the old partition end. Until release,
  /// the space beyond the copied payload must still hold the old root suffix.
  /// The boundary can split a piece. Its overwritten prefix is immaterial,
  /// but its remaining bytes must match the independently verified copy.
  func verifyUnwrittenTail(io: any RelocationIO) throws {
    let gap = range.source - range.destination
    guard gap < range.length else { throw Failure.geometry }
    let begin = range.length - gap
    for index in Int(begin / UInt64(range.pieceBytes))..<range.count {
      let part = range.piece(index)
      if try verified(index, from: range.source, io: io) != nil { continue }
      guard part.offset < begin,
        let copy = try verified(index, from: range.destination, io: io)
      else { throw Failure.changed }
      let count = part.count - Int(begin - part.offset)
      let bytes = try io.read(at: range.source + begin, count: count)
      guard bytes.count == count, bytes.elementsEqual(copy.suffix(count)) else {
        throw Failure.changed
      }
    }
  }

  /// Before trying either direction, prove that every piece still exists in full
  /// at one of its two approved locations. A stale progress counter is useless.
  func coverage(io: any RelocationIO) throws {
    for index in 0..<range.count {
      if try verified(index, from: range.source, io: io) != nil { continue }
      guard try verified(index, from: range.destination, io: io) != nil else {
        throw Failure.missingPiece
      }
    }
  }

  /// The displacement is at least one piece. A write can only touch sources
  /// already protected at their verified destination. Reverse the iteration
  /// when rolling back. No write depends on an in-memory-only copy surviving.
  func relocate(io: any RelocationIO, direction: Direction) throws {
    let left = direction == .towardStart
    let from = left ? range.source : range.destination
    let to = left ? range.destination : range.source
    try io.sync()
    try coverage(io: io)
    for step in 0..<range.count {
      let index = left ? step : range.count - 1 - step
      if try verified(index, from: to, io: io) != nil { continue }
      guard let block = try verified(index, from: from, io: io) else {
        throw Failure.missingPiece
      }
      try io.write(at: to + range.piece(index).offset, data: block)
      try io.sync()
      guard try verified(index, from: to, io: io) != nil else { throw Failure.readback }
    }
    try verify(io: io, atOriginal: !left)
  }
}
