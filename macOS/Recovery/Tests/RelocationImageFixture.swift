import Foundation

#if os(Linux)
  import Glibc
#else
  import Darwin
#endif

/// Cross-check the native copy against the project’s GPT and Fedora fixtures.
/// There is no file name or device argument. Both descriptors must be private,
/// anonymous, regular scratch files. Only the canonical 512 MiB test disk fits.
@main
private enum RelocationImageFixture {
  enum Invalid: Error { case input, read, write, unrecognized }

  static let operation = UUID(uuidString: "984D64BB-9C53-4BA1-8196-1C60C6C2FD2A")!
  static let sector = 4096
  static let limit = 1 << 20

  struct Anonymous {
    let fd: Int32
    let info: stat

    init(_ text: String?) throws {
      guard let text, let n = Int32(text), n > 2, String(n) == text else { throw Invalid.input }
      var value = stat()
      let regular = mode_t(S_IFREG)
      let mask = mode_t(S_IFMT)
      let flags = fcntl(n, F_GETFL)
      guard fstat(n, &value) == 0, value.st_mode & mask == regular,
        value.st_nlink == 0, value.st_uid == geteuid(), value.st_mode & 0o777 == 0o600,
        flags >= 0, flags & O_ACCMODE == O_RDWR, flags & O_APPEND == 0
      else { throw Invalid.input }
      fd = n
      info = value
    }

    func read(at position: UInt64, count: Int) throws -> Data {
      var data = Data(count: count)
      let received = data.withUnsafeMutableBytes { buffer in
        pread(fd, buffer.baseAddress, count, off_t(position))
      }
      guard received == count else { throw Invalid.read }
      return data
    }

    func write(at position: UInt64, data: Data) throws {
      let written = data.withUnsafeBytes { buffer in
        pwrite(fd, buffer.baseAddress, buffer.count, off_t(position))
      }
      guard written == data.count else { throw Invalid.write }
    }

    func sync() throws {
      guard fsync(fd) == 0 else { throw Invalid.write }
    }
  }

  final class Disk: RelocationIO {
    let scratch: Anonymous
    let cut: UInt64?
    let size = RelocationTableFixture.bytes

    init(_ file: Anonymous, cutAt: String?) throws {
      guard file.info.st_size == off_t(size) else { throw Invalid.input }
      scratch = file
      if let cutAt {
        guard let pos = UInt64(cutAt), String(pos) == cutAt, pos < size else { throw Invalid.input }
        cut = pos
      } else {
        cut = nil
      }
    }

    func read(at offset: UInt64, count: Int) throws -> Data {
      guard offset <= size, count > 0, UInt64(count) <= size - offset else { throw Invalid.input }
      return try scratch.read(at: offset, count: count)
    }

    func write(at offset: UInt64, data: Data) throws {
      let n = UInt64(data.count)
      guard offset <= size, n > 0, n <= size - offset else { throw Invalid.input }
      let table = n == UInt64(sector + 16384) && (offset == UInt64(sector) || offset + n == size)
      let payload = offset >= 17 << 20 && offset + n <= 413 << 20
      guard table || payload else { throw Invalid.input }
      if offset == cut {
        try scratch.write(at: offset, data: data.prefix(data.count / 2))
        try scratch.sync()
        _exit(81)
      }
      try scratch.write(at: offset, data: data)
    }

    func sync() throws { try scratch.sync() }
  }

  static func exercise() throws {
    let env = ProcessInfo.processInfo.environment
    let arguments = CommandLine.arguments
    guard geteuid() != 0, getuid() == geteuid(), arguments.count == 2,
      ["prepare", "expand", "rollback"].contains(arguments[1])
    else { throw Invalid.input }
    let disk = try Disk(Anonymous(env["AURORA_IMAGE_FD"]), cutAt: env["AURORA_CUT_AT"])
    let journal = try Anonymous(env["AURORA_RECORD_FD"])
    guard
      disk.scratch.info.st_dev != journal.info.st_dev
        || disk.scratch.info.st_ino != journal.info.st_ino
    else { throw Invalid.input }

    // Compare the entire post-removal GPT with the independent test vector.
    let original = RelocationTableFixture.fixture(sector, false)
    func known(_ table: RelocationTable) throws {
      let offsets = [UInt64(0), UInt64(sector), disk.size - UInt64(sector + 16384)]
      let expected = offsets.reduce(Data()) { $0 + original[$1]! }
      guard table.sectorSize == sector, table.diskBytes == disk.size,
        table.snapshot.dropFirst(20).dropLast(32) == expected
      else { throw Invalid.unrecognized }
    }

    if arguments[1] == "prepare" {
      guard journal.info.st_size == 0, disk.cut == nil else { throw Invalid.input }
      let table = try RelocationTable.prepare(io: disk, sectorSize: sector, diskBytes: disk.size)
      try known(table)
      let record = try RelocationSession.prepare(io: disk, table: table, operation: operation)
      guard record.bytes.count <= limit else { throw Invalid.input }
      try journal.write(at: 0, data: record.bytes)
      try journal.sync()
      guard try journal.read(at: 0, count: record.bytes.count) == record.bytes else {
        throw Invalid.write
      }
      print(record.identity.bindingSHA256, record.identity.manifestSHA256)
      return
    }

    guard let binding = env["AURORA_BINDING"], let digest = env["AURORA_MANIFEST"],
      journal.info.st_size > 0, journal.info.st_size <= off_t(limit)
    else { throw Invalid.input }
    let identity = RelocationSession.Identity(
      operation: operation, bindingSHA256: binding, manifestSHA256: digest)
    let record = try journal.read(at: 0, count: Int(journal.info.st_size))
    let session = try RelocationSession(record: record, expected: identity)
    try known(session.table)
    let goal: RelocationSession.Goal = arguments[1] == "expand" ? .expanded : .original
    try session.run(io: disk, goal: goal, custody: .exclusive(identity))
  }

  static func main() {
    do {
      try exercise()
    } catch {
      FileHandle.standardError.write(Data("Synthetic relocation refused.\n".utf8))
      exit(2)
    }
  }
}
