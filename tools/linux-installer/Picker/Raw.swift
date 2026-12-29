// SPDX-License-Identifier: MIT
// Darwin arm64 only. Keep the same character-device and DKIOCGETBASE checks
// as macOS/Sources/AuroraAppleInstaller/NativeRawImageWriter.swift.
@_extern(c, "fstat") private func descriptorInfo(_ fd: Int32, _ data: UnsafeMutableRawPointer)
  -> Int32
@_extern(c, "lstat") private func pathInfo(
  _ path: UnsafePointer<CChar>, _ data: UnsafeMutableRawPointer
) -> Int32

// C varargs on Apple arm64 start on the stack. The six unused register
// positions after fd and request put the first vararg at [sp]. No other
// architecture is supported by this linker target.
@_extern(c, "ioctl") private func control(
  _ fd: Int32, _ request: UInt, _ x2: Int, _ x3: Int, _ x4: Int, _ x5: Int, _ x6: Int,
  _ x7: Int, _ argument: UnsafeMutableRawPointer
) -> Int32

private func info(_ fd: Int32, _ request: UInt) -> UInt64? {
  var value: UInt64 = 0
  guard control(fd, request, 0, 0, 0, 0, 0, 0, &value) == 0 else { return nil }
  return value
}

func flushFile(_ fd: Int32) -> Int32 {
  var request = [UInt64](repeating: 0, count: 3)
  return request.withUnsafeMutableBytes {
    control(fd, 0x8018_6416, 0, 0, 0, 0, 0, 0, $0.baseAddress!)
  }
}

private func characterDevice(_ fd: Int32, _ path: String) -> Bool {
  // The Darwin arm64 stat prefix contains dev, mode, nlink, inode, uid,
  // gid and rdev. Reserve a full, naturally aligned struct for each call.
  var opened = [UInt64](repeating: 0, count: 32)
  var named = opened
  guard opened.withUnsafeMutableBytes({ descriptorInfo(fd, $0.baseAddress!) }) == 0,
    path.withCString({ p in named.withUnsafeMutableBytes { pathInfo(p, $0.baseAddress!) } }) == 0
  else { return false }
  let type = (opened[0] >> 32) & 0xf000
  return type == 0x2000 && opened[0...3] == named[0...3]
}

func openPartition(_ part: Partition, plan: ResetPlan, write: Bool) -> Int32? {
  guard plan.disk.valid(), part.number(on: plan.disk.device) != nil,
    plan.targets.contains(where: { $0.matches(part) }) || (!write && plan.esp.matches(part))
  else { return nil }
  let path = "/dev/r" + part.name
  let fd = path.withCString { openFile($0, readFlags | (write ? 2 : 0)) }
  guard fd >= 0 else { return nil }
  guard characterDevice(fd, path), info(fd, 0x4004_6418) == 4096,
    info(fd, 0x4008_6419) == UInt64(part.bytes / 4096),
    info(fd, 0x4008_6449) == UInt64(part.start)
  else {
    _ = closeFile(fd)
    return nil
  }
  return fd
}

func nodeType(_ path: String) -> Int {
  var record = [UInt64](repeating: 0, count: 32)
  let result = path.withCString { p in
    record.withUnsafeMutableBytes { pathInfo(p, $0.baseAddress!) }
  }
  if result != 0 { return lastError().pointee == 2 ? 0 : -1 }
  let mode = (record[0] >> 32) & 0xf000
  if mode == 0x4000 { return 1 }
  if mode == 0x8000 && record[0] >> 48 == 1 { return 2 }
  return -1
}

// Darwin openat's last argument is variadic, like ioctl above.
@_extern(c, "openat") private func createAt(
  _ fd: Int32, _ path: UnsafePointer<CChar>, _ flags: Int32, _ x3: Int, _ x4: Int, _ x5: Int,
  _ x6: Int, _ x7: Int, _ mode: Int
) -> Int32

func createFile(_ path: String, executable: Bool) -> Int32 {
  path.withCString {
    createAt(-2, $0, 0x0100_0b01, 0, 0, 0, 0, 0, executable ? 0o755 : 0o644)
  }
}

@_extern(c, "renamex_np") private func renamePath(
  _ a: UnsafePointer<CChar>, _ b: UnsafePointer<CChar>, _ flags: UInt32
) -> Int32

func exchangeApps(_ source: String, _ destination: String, replacing: Bool) -> Bool {
  source.withCString { a in
    destination.withCString { b in renamePath(a, b, replacing ? 2 : 4) == 0 }
  }
}

@_extern(c, "CC_SHA256_Init") private func startHash(_ ctx: UnsafeMutableRawPointer) -> Int32
@_extern(c, "CC_SHA256_Update") private func extendHash(
  _ ctx: UnsafeMutableRawPointer, _ data: UnsafeRawPointer, _ size: UInt32
) -> Int32
@_extern(c, "CC_SHA256_Final") private func endHash(
  _ hash: UnsafeMutableRawPointer, _ ctx: UnsafeMutableRawPointer
) -> Int32

func fileDigest(_ path: String) -> Bytes? {
  let fd = path.withCString { openFile($0, readFlags) }
  guard fd >= 0 else { return nil }
  defer { _ = closeFile(fd) }
  let count = seekFile(fd, 0, 2)
  guard count > 0, count <= 512 << 20 else { return nil }
  var context = [UInt64](repeating: 0, count: 32)
  return context.withUnsafeMutableBytes { buffer -> Bytes? in
    let ctx = buffer.baseAddress!
    guard startHash(ctx) == 1 else { return nil }
    var offset = 0
    while offset < count {
      let length = min(4 << 20, Int(count) - offset)
      guard let data = readPiece(fd, offset, length),
        data.withUnsafeBytes({ extendHash(ctx, $0.baseAddress!, UInt32(length)) }) == 1
      else { return nil }
      offset += length
    }
    var digest = Bytes(repeating: 0, count: 32)
    guard digest.withUnsafeMutableBytes({ endHash($0.baseAddress!, ctx) }) == 1 else { return nil }
    return digest
  }
}
