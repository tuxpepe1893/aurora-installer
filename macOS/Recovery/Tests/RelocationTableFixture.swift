import Foundation

/// Synthetic table bytes keyed by their offsets in the in-memory disk.
enum RelocationTableFixture {
  static let mib: UInt64 = 1 << 20
  static let bytes = 512 * mib
  static let smallBytes = 16 * mib
  typealias Blocks = [UInt64: Data]

  // Same synthetic 512 MiB geometry as tests/offline_expansion/test_layout.py.
  // Build the original table independently of the relocation code.
  static func fixture(
    _ ss: Int, _ compact: Bool, small: Bool = false, change: (inout Data) -> Void = { _ in }
  ) -> Blocks {
    precondition(ss == 512 || ss == 4096)
    let sector = UInt64(ss)
    let last = (small ? smallBytes : bytes) / sector - 1
    let tail = last - UInt64(16384 / ss)
    func le<T: FixedWidthInteger>(_ value: T) -> Data {
      withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
    func crc(_ input: Data) -> Data {
      var value = UInt32.max
      for byte in input {
        value ^= UInt32(byte)
        for _ in 0..<8 {
          value = value.isMultiple(of: 2) ? value >> 1 : (value >> 1) ^ 0xEDB8_8320
        }
      }
      return le(~value)
    }
    func hex(_ text: String) -> Data {
      let raw = Array(text.utf8)
      return Data(
        stride(from: 0, to: raw.count, by: 2).map {
          UInt8(String(decoding: raw[$0..<($0 + 2)], as: UTF8.self), radix: 16)!
        })
    }
    var mbr = Data(count: ss)
    mbr[446..<454] = hex("00000200eeffffff")
    mbr[454..<458] = le(UInt32(1))
    mbr[458..<462] = le(UInt32(last))
    mbr[510..<512] = hex("55aa")
    var array = Data(count: 16384)
    let roles: [(Int, String)] = [
      (1, "616964690067aa11aa1100306543ecac"),
      (3, "ef57347c0000aa11aa1100306543ecac"),
      (4, "28732ac11ff8d211ba4b00a0c93ec93b"),
      (5, "af3dc60f838472478e793d69d8477de4"),
      (6, "af3dc60f838472478e793d69d8477de4"),
      (7, "727663520079aa11aa1100306543ecac"),
    ]
    // The 16 MiB layout retains 0.5 MiB for Recovery. Its original
    // 7 MiB root moves left by 3 MiB, producing an overlapping copy.
    let edges: [UInt64] =
      small
      ? [1, 2, 5, 6, 7, 8, 15, 16]
      : [1, 17, 113, 145, 161, 193, 413, 511]
    for (slot, guid) in roles {
      let start = edges[slot - 1] * mib
      let end = edges[slot] * mib - (small && slot == 7 ? mib / 2 : 0)
      let offset = (slot - (compact && slot > 1 ? 2 : 1)) * 128
      var entry = hex(guid) + Data(count: 15) + Data([UInt8(slot)])
      entry += le(start / sector)
      entry += le(end / sector - 1)
      entry += le(UInt64(slot == 6 ? 0x810_0000_0023 : 0))
      entry += "part \(slot)".data(using: .utf16LittleEndian)!
      array[offset..<(offset + entry.count)] = entry
    }
    change(&array)
    let checksum = crc(array)
    func header(_ primary: Bool) -> Data {
      var data = Data("EFI PART".utf8)
      data += le(UInt32(65536)) + le(UInt32(92)) + Data(count: 8)
      data += le(primary ? 1 : last) + le(primary ? last : 1)
      data += le(mib / sector) + le(tail - 1)
      data += Data(count: 14) + Data([3, 231])
      data += le(primary ? 2 : tail)
      data += le(UInt32(128)) + le(UInt32(128)) + checksum
      precondition(data.count == 92)
      data[16..<20] = crc(data)
      return data + Data(count: ss - 92)
    }
    return [0: mbr, sector: header(true) + array, tail * sector: array + header(false)]
  }
}
