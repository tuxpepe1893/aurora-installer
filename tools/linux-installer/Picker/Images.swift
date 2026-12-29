// SPDX-License-Identifier: MIT
// Offline reader shared by the Recovery executable and the regular-file replay.
typealias Bytes = [UInt8]

@_extern(c, "close") func closeFile(_ fd: Int32) -> Int32
@_extern(c, "open") func openFile(_ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32
@_extern(c, "lseek") func seekFile(_ fd: Int32, _ offset: Int64, _ whence: Int32) -> Int64
@_extern(c, "pread") func readFile(
  _ fd: Int32, _ data: UnsafeMutableRawPointer, _ count: Int, _ offset: Int64
) -> Int
@_extern(c, "pwrite") func writeFile(
  _ fd: Int32, _ data: UnsafeRawPointer, _ count: Int, _ offset: Int64
) -> Int
@_extern(c, "uncompress") func inflateBlock(
  _ output: UnsafeMutableRawPointer, _ length: UnsafeMutablePointer<Int>,
  _ source: UnsafeRawPointer, _ count: Int
) -> Int32

#if os(Linux)
  @_extern(c, "fsync") func flushFile(_ fd: Int32) -> Int32
  @_extern(c, "__errno_location") func lastError() -> UnsafePointer<Int32>
  @_extern(c, "SHA256") func systemDigest(
    _ bytes: UnsafeRawPointer, _ length: Int, _ result: UnsafeMutableRawPointer
  ) -> UnsafeMutableRawPointer?
  let readFlags: Int32 = 0xA0800  // O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
#else
  @_extern(c, "__error") func lastError() -> UnsafePointer<Int32>
  @_extern(c, "CC_SHA256") func systemDigest(
    _ bytes: UnsafeRawPointer, _ length: UInt32, _ result: UnsafeMutableRawPointer
  ) -> UnsafeMutableRawPointer?
  let readFlags: Int32 = 0x1000104  // O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
#endif

func digest(_ data: Bytes) -> Bytes {
  var result = Bytes(repeating: 0, count: 32)
  guard !data.isEmpty && data.count <= 32 << 20 else { return [] }
  let valid = result.withUnsafeMutableBytes { out in
    data.withUnsafeBytes { input in
      #if os(Linux)
        return systemDigest(input.baseAddress!, input.count, out.baseAddress!) != nil
      #else
        return systemDigest(input.baseAddress!, UInt32(input.count), out.baseAddress!) != nil
      #endif
    }
  }
  return valid ? result : []
}

func hexText(_ data: Bytes) -> Bytes {
  let chars = Bytes("0123456789abcdef".utf8)
  var out: Bytes = []
  for byte in data {
    out.append(chars[Int(byte >> 4)])
    out.append(chars[Int(byte & 15)])
  }
  return out
}

func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

func readPiece(_ fd: Int32, _ offset: Int, _ length: Int) -> Bytes? {
  guard fd >= 0, offset >= 0, length > 0, length <= 32 << 20, offset <= Int.max - length else {
    return nil
  }
  var data = Bytes(repeating: 0, count: length)
  let complete = data.withUnsafeMutableBytes { buffer in
    var done = 0
    while done < length {
      let n = readFile(
        fd, buffer.baseAddress!.advanced(by: done), length - done, Int64(offset + done))
      if n < 0 && lastError().pointee == 4 { continue }  // EINTR
      guard n > 0 && n <= length - done else { return false }
      done += n
    }
    return true
  }
  return complete ? data : nil
}

private func writePiece(_ fd: Int32, offset: Int, data: Bytes) -> Bool {
  guard fd >= 0, offset >= 0, offset % 4096 == 0, !data.isEmpty, data.count % 4096 == 0,
    offset <= Int.max - data.count
  else { return false }
  return data.withUnsafeBytes { buffer in
    var done = 0
    while done < buffer.count {
      let left = buffer.count - done
      let n = writeFile(fd, buffer.baseAddress!.advanced(by: done), left, Int64(offset + done))
      if n < 0 && lastError().pointee == 4 { continue }
      guard n > 0 && n <= left && n % 4096 == 0 else { return false }
      done += n
    }
    return true
  }
}

func fileBytes(_ path: String, limit: Int, exact: Bool = false) -> Bytes? {
  let fd = path.withCString { openFile($0, readFlags) }
  guard fd >= 0 else { return nil }
  defer { _ = closeFile(fd) }
  let n = seekFile(fd, 0, 2)
  guard n > 0 && n <= limit && (!exact || n == limit) else { return nil }
  return readPiece(fd, 0, Int(n))
}

func isID(_ id: Bytes) -> Bool {
  guard id.count == 36 else { return false }
  var nonzero = false
  for i in id.indices {
    let c = id[i]
    if i == 8 || i == 13 || i == 18 || i == 23 {
      if c != 45 { return false }
    } else {
      if !(48...57 ~= c || 97...102 ~= c) { return false }
      if c != 48 { nonzero = true }
    }
  }
  return nonzero
}

struct Cursor {
  let data: Bytes
  var pos = 0

  mutating func take(_ n: Int) -> Bytes? {
    guard n > 0, n <= data.count - pos else { return nil }
    defer { pos += n }
    return Bytes(data[pos..<(pos + n)])
  }

  mutating func number(_ width: Int) -> Int? {
    guard let bytes = take(width) else { return nil }
    var result = 0
    for i in bytes.indices.reversed() {
      if result > Int.max >> 8 { return nil }
      result = (result << 8) | Int(bytes[i])
    }
    return result
  }
}

private let blockBytes = 8 << 20

let recoveryName = "Aurora Installer.app"
let recoveryExecutable = "Aurora Installer.app/Contents/MacOS/OmarchyRecovery"

struct Asset {
  let number: Int
  let path: String
  let length: Int
  let hash: Bytes
  var isRecovery: Bool { path.utf8.starts(with: "Aurora Installer.app/Contents/".utf8) }

  func read(_ folder: String) -> Bytes? {
    guard let bytes = fileBytes(folder + "/f\(number).dat", limit: length, exact: true),
      digest(bytes) == hash
    else { return nil }
    return bytes
  }

  static func allowed(_ path: Bytes) -> Bool {
    let prefix = Bytes("Aurora Installer.app/Contents/".utf8)
    let name = path.starts(with: prefix) ? Bytes(path.dropFirst(prefix.count)) : path
    guard !name.isEmpty, name.first != 47, name.last != 47, !containsBytes(name, "//") else {
      return false
    }
    for part in name.split(separator: 47) {
      guard part.first != 46, part.last != 46,
        part.allSatisfy({ c in
          65...90 ~= c || 97...122 ~= c || 48...57 ~= c || c == 45 || c == 46 || c == 95
        })
      else { return false }
    }
    if path.starts(with: prefix) {
      return name.starts(with: "Resources/".utf8) || name == Bytes("Info.plist".utf8)
        || name == Bytes("_CodeSignature/CodeResources".utf8)
        || name == Bytes("MacOS/OmarchyRecovery".utf8)
    }
    return path == Bytes("m1n1/boot.bin".utf8) || path == Bytes("omarchy/install.conf".utf8)
      || path.starts(with: "EFI/BOOT/".utf8) || path.starts(with: "EFI/fedora/".utf8)
  }
}

struct Piece {
  let number: Int
  let disk: Int
  let offset: Int
  let length: Int
  let compressed: Int
  let storedDigest: Bytes
  let rawDigest: Bytes

  func expand(_ folder: String) -> Bytes? {
    guard let source = fileBytes(folder + "/p\(number).z", limit: compressed, exact: true),
      digest(source) == storedDigest
    else { return nil }
    var size = length
    var data = Bytes(repeating: 0, count: length)
    let status = data.withUnsafeMutableBytes { out in
      source.withUnsafeBytes { input in
        inflateBlock(out.baseAddress!, &size, input.baseAddress!, compressed)
      }
    }
    guard status == 0, size == length, digest(data) == rawDigest else { return nil }
    return data
  }
}

struct Images {
  let folder: String
  let sizes: [Int]
  let originalSerial: Bytes
  let bootID: Bytes
  let rootID: Bytes
  let team: String
  let assets: [Asset]
  let pieces: [Piece]

  init?(_ directory: String, expected: Bytes) {
    folder = directory
    guard let raw = fileBytes(directory + "/index.bin", limit: 2 << 20),
      expected.count == 32, digest(raw) == expected
    else { return nil }
    var input = Cursor(data: raw)
    guard input.take(8) == Bytes("AURJ313\u{2}".utf8), input.take(32) != nil,
      let boot = input.number(8), boot == 1 << 30,
      let root = input.number(8), root >= 4 << 30, root <= 22 << 30, root % 4096 == 0,
      let serial = input.take(9), serialNumber(serial),
      let a = input.take(36), isID(a), let b = input.take(36), isID(b), a != b,
      let publisher = input.take(10), publisher.allSatisfy({ 48...57 ~= $0 || 65...90 ~= $0 }),
      let count = input.number(2), (8...256).contains(count)
    else { return nil }
    sizes = [boot, root]
    originalSerial = serial
    bootID = a
    rootID = b
    team = utf8(publisher)
    var inventory: [Asset] = []
    var total = 0
    for i in 0..<count {
      guard let n = input.number(1), let name = input.take(n), Asset.allowed(name),
        !inventory.contains(where: { lowerASCII($0.path) == lowerASCII(utf8(name)) }),
        let length = input.number(4), (1...16 << 20).contains(length),
        let hash = input.take(32)
      else { return nil }
      total += length
      inventory.append(Asset(number: i, path: utf8(name), length: length, hash: hash))
    }
    guard total < 96 << 20 else { return nil }
    for required in [
      recoveryExecutable, recoveryName + "/Contents/Info.plist",
      recoveryName + "/Contents/_CodeSignature/CodeResources",
      recoveryName + "/Contents/Resources/en.lproj/InfoPlist.strings",
      "EFI/BOOT/BOOTAA64.EFI", "EFI/fedora/grubaa64.efi", "EFI/fedora/grub.cfg",
      "m1n1/boot.bin", "omarchy/install.conf",
    ] {
      if !inventory.contains(where: { same($0.path, required) }) { return nil }
    }
    assets = inventory
    var blocks: [Piece] = []
    for disk in sizes.indices {
      var offset = 0
      while offset < sizes[disk] {
        let length = min(blockBytes, sizes[disk] - offset)
        guard let stored = input.number(4), (1...(blockBytes + 65536)).contains(stored),
          let hash = input.take(32), let expanded = input.take(32)
        else { return nil }
        blocks.append(
          Piece(
            number: blocks.count, disk: disk, offset: offset, length: length,
            compressed: stored, storedDigest: hash, rawDigest: expanded))
        offset += length
      }
    }
    guard input.pos == raw.count else { return nil }
    pieces = blocks
  }

  func preflight(_ progress: (Int, Int) -> Void) -> Bool {
    for file in assets where file.read(folder) == nil { return false }
    for piece in pieces {
      guard piece.expand(folder) != nil else { return false }
      progress(piece.number + 1, pieces.count)
    }
    return true
  }

  func installIDs(_ plan: ResetPlan, serial: Bytes, boot: Bytes, root: Bytes) -> Bytes? {
    guard serialNumber(serial), serial != originalSerial, isID(boot), isID(root), boot != root,
      boot != bootID, boot != rootID, root != rootID, root != bootID
    else { return nil }
    let data =
      "format=1\nimage_esp_serial=\(utf8(originalSerial))\nesp_serial=\(utf8(serial))\n"
      + "image_boot_uuid=\(utf8(bootID))\nimage_root_uuid=\(utf8(rootID))\n"
      + "boot_partuuid=\(utf8(plan.boot.id))\nroot_partuuid=\(utf8(plan.root.id))\n"
      + "boot_uuid=\(utf8(boot))\nroot_uuid=\(utf8(root))\n"
    return Bytes(data.utf8)
  }

  // The only permitted output extents are the validated existing Linux Boot
  // and Root. Clear old filesystem tails too, including any stale mirrors.
  // This is a logical overwrite. SSD remapping precludes secure-erasure claims.
  func transfer(_ disk: Int, fd: Int32, capacity: Int, progress: (Int, Int) -> Void) -> Bool {
    guard sizes.indices.contains(disk), capacity >= sizes[disk], capacity <= 4 << 40,
      capacity % 4096 == 0
    else { return false }
    let zeros = Bytes(repeating: 0, count: blockBytes)
    let emptyHash = digest(zeros)
    for pass in 0...1 {
      for piece in pieces where piece.disk == disk {
        if pass == 0 {
          guard let data = piece.expand(folder), writePiece(fd, offset: piece.offset, data: data)
          else { return false }
        } else {
          guard let data = readPiece(fd, piece.offset, piece.length),
            digest(data) == piece.rawDigest
          else { return false }
        }
        progress(pass * capacity + piece.offset + piece.length, capacity * 2)
      }
      var offset = sizes[disk]
      while offset < capacity {
        let length = min(capacity - offset, blockBytes)
        if pass == 0 {
          guard
            writePiece(
              fd, offset: offset, data: length == blockBytes ? zeros : Bytes(zeros.prefix(length)))
          else { return false }
        } else {
          guard let back = readPiece(fd, offset, length),
            length == blockBytes ? digest(back) == emptyHash : back.allSatisfy({ $0 == 0 })
          else { return false }
        }
        offset += length
        progress(pass * capacity + offset, capacity * 2)
      }
      if pass == 0 && flushFile(fd) != 0 { return false }
    }
    return true
  }
}
