import Foundation

#if canImport(CommonCrypto)
  import CommonCrypto
#endif

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// Carries out a `FreshWholeDisk` plan with diskutil, newfs_msdos and raw
/// writes, one step at a time, re-reading the disk after every step. It is
/// the disk half of a fresh whole-disk installation from recoveryOS: macOS
/// goes, then the startup container, the EFI partition (formatted) and the
/// Boot and Root partitions (their images written and checked) are made in
/// the space it leaves. Filling the startup container is the next stage.
///
/// What the disk says decides the next partition step (`FreshWholeDisk.next`),
/// so an installation that stopped anywhere resumes without repeating a
/// deletion. What the disk can't say, which new partitions this installation
/// made and whether their contents were written, the journal records; a
/// partition whose contents aren't recorded is written again, which is safe
/// because nothing uses it yet. From the moment the startup container exists
/// the journal is kept on its volume, so it survives a restart of recoveryOS.
///
/// Only Foundation, so the same code runs against a stand-in diskutil on
/// disk images (tools/whole-disk/fresh-install-test.py).
struct FreshWholeDiskTools {
  var diskutil = "/usr/sbin/diskutil"
  var newfsMSDOS = "/sbin/newfs_msdos"
  var curl = "/usr/bin/curl"
  var nvram = "/usr/sbin/nvram"
  var bputil = "/usr/bin/bputil"
  var systemProfiler = "/usr/sbin/system_profiler"
  var mount = "/sbin/mount"
  /// Where a partition's bytes are written: its raw device, from its start.
  var device: (WholeDiskPartition) -> (path: String, offset: UInt64) = {
    ("/dev/r" + $0.identifier, 0)
  }
}

/// Drains the objects Foundation autoreleases in one pass of a long loop.
/// recoveryOS has no swap: without this a multi-gigabyte stream keeps every
/// chunk alive until the loop ends.
func freshAutoreleasePool<T>(_ body: () throws -> T) rethrows -> T {
  #if canImport(Darwin)
    return try autoreleasepool(invoking: body)
  #else
    return try body()
  #endif
}

/// One of the OS package's images, pinned by the release: where it comes from
/// (a file, or an https URL streamed with curl), its exact size and SHA-256.
struct FreshWholeDiskImage: Equatable {
  let source: String
  let size: UInt64
  let sha256: String
}

struct FreshWholeDiskInstallFailure: Error, LocalizedError, Equatable {
  let message: String
  var errorDescription: String? { message }
}

/// SHA-256 over a stream. CommonCrypto where it exists (every macOS and
/// recoveryOS); elsewhere a plain implementation for the disk-image tests.
struct FreshWholeDiskSHA256 {
  #if canImport(CommonCrypto)
    private var context = CC_SHA256_CTX()
    init() { precondition(CC_SHA256_Init(&context) == 1) }
    mutating func update(_ data: Data) {
      data.withUnsafeBytes { raw in
        precondition(CC_SHA256_Update(&context, raw.baseAddress, CC_LONG(raw.count)) == 1)
      }
    }
    mutating func finish() -> String {
      var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
      precondition(CC_SHA256_Final(&digest, &context) == 1)
      return digest.map { String(format: "%02x", $0) }.joined()
    }
  #else
    private var h: [UInt32] = [
      0x6a09_e667, 0xbb67_ae85, 0x3c6e_f372, 0xa54f_f53a, 0x510e_527f, 0x9b05_688c, 0x1f83_d9ab,
      0x5be0_cd19,
    ]
    private var pending = [UInt8]()
    private var length: UInt64 = 0
    private static let k: [UInt32] = [
      0x428a_2f98, 0x7137_4491, 0xb5c0_fbcf, 0xe9b5_dba5, 0x3956_c25b, 0x59f1_11f1, 0x923f_82a4,
      0xab1c_5ed5, 0xd807_aa98, 0x1283_5b01, 0x2431_85be, 0x550c_7dc3, 0x72be_5d74, 0x80de_b1fe,
      0x9bdc_06a7, 0xc19b_f174, 0xe49b_69c1, 0xefbe_4786, 0x0fc1_9dc6, 0x240c_a1cc, 0x2de9_2c6f,
      0x4a74_84aa, 0x5cb0_a9dc, 0x76f9_88da, 0x983e_5152, 0xa831_c66d, 0xb003_27c8, 0xbf59_7fc7,
      0xc6e0_0bf3, 0xd5a7_9147, 0x06ca_6351, 0x1429_2967, 0x27b7_0a85, 0x2e1b_2138, 0x4d2c_6dfc,
      0x5338_0d13, 0x650a_7354, 0x766a_0abb, 0x81c2_c92e, 0x9272_2c85, 0xa2bf_e8a1, 0xa81a_664b,
      0xc24b_8b70, 0xc76c_51a3, 0xd192_e819, 0xd699_0624, 0xf40e_3585, 0x106a_a070, 0x19a4_c116,
      0x1e37_6c08, 0x2748_774c, 0x34b0_bcb5, 0x391c_0cb3, 0x4ed8_aa4a, 0x5b9c_ca4f, 0x682e_6ff3,
      0x748f_82ee, 0x78a5_636f, 0x84c8_7814, 0x8cc7_0208, 0x90be_fffa, 0xa450_6ceb, 0xbef9_a3f7,
      0xc671_78f2,
    ]
    init() {}
    private mutating func block(_ b: ArraySlice<UInt8>) {
      func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
      var w = [UInt32](repeating: 0, count: 64)
      let s = b.startIndex
      for i in 0..<16 {
        w[i] =
          UInt32(b[s + 4 * i]) << 24 | UInt32(b[s + 4 * i + 1]) << 16 | UInt32(b[s + 4 * i + 2])
          << 8
          | UInt32(b[s + 4 * i + 3])
      }
      for i in 16..<64 {
        let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
        let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
        w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
      }
      var (a, b2, c, d, e, f, g, hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
      for i in 0..<64 {
        let t1 =
          hh &+ (rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) &+ ((e & f) ^ (~e & g)) &+ Self.k[i]
          &+ w[i]
        let t2 = (rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) &+ ((a & b2) ^ (a & c) ^ (b2 & c))
        (hh, g, f, e, d, c, b2, a) = (g, f, e, d &+ t1, c, b2, a, t1 &+ t2)
      }
      h[0] &+= a
      h[1] &+= b2
      h[2] &+= c
      h[3] &+= d
      h[4] &+= e
      h[5] &+= f
      h[6] &+= g
      h[7] &+= hh
    }
    mutating func update(_ data: Data) {
      length += UInt64(data.count)
      pending.append(contentsOf: data)
      var i = 0
      while pending.count - i >= 64 {
        block(pending[i..<i + 64])
        i += 64
      }
      pending.removeFirst(i)
    }
    mutating func finish() -> String {
      let bits = length * 8
      var tail: [UInt8] = [0x80]
      while (pending.count + tail.count) % 64 != 56 { tail.append(0) }
      for i in (0..<8).reversed() {
        tail.append(UInt8(truncatingIfNeeded: bits >> (8 * UInt64(i))))
      }
      let saved = length
      update(Data(tail))
      length = saved
      return h.map { String(format: "%08x", $0) }.joined()
    }
  #endif
}

enum FreshWholeDiskInstall {
  static let chunk = 4 << 20

  static func failure(_ message: String) -> FreshWholeDiskInstallFailure {
    FreshWholeDiskInstallFailure(message: message)
  }

  private final class PipeData {
    private let lock = NSLock()
    private var bytes = Data()

    func store(_ data: Data) {
      lock.lock()
      bytes = data
      lock.unlock()
    }

    func load() -> Data {
      lock.lock()
      defer { lock.unlock() }
      return bytes
    }
  }

  private static func posixWrite(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
    #if canImport(Darwin)
      return Darwin.write(fd, bytes, count)
    #else
      return Glibc.write(fd, bytes, count)
    #endif
  }

  /// Writes small state that a recoveryOS restart must be able to trust: file
  /// contents flushed before the rename, then the directory holding the name.
  static func writeDurable(_ data: Data, to url: URL, label: String) throws {
    let parent = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(
      at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let temp = url.appendingPathExtension("new")
    let descriptor = open(
      temp.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else {
      throw failure("\(label) at \(url.path) can’t be written (errno \(errno)).")
    }
    var closed = false
    defer { if !closed { close(descriptor) } }
    var done = 0
    data.withUnsafeBytes { bytes in
      while done < bytes.count {
        let count = posixWrite(
          descriptor, bytes.baseAddress!.advanced(by: done), bytes.count - done)
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { break }
        done += count
      }
    }
    guard done == data.count else {
      close(descriptor)
      closed = true
      unlink(temp.path)
      throw failure("\(label) at \(url.path) can’t be written (errno \(errno)).")
    }
    guard fsync(descriptor) == 0 else {
      close(descriptor)
      closed = true
      unlink(temp.path)
      throw failure("\(label) at \(url.path) can’t be synced (errno \(errno)).")
    }
    close(descriptor)
    closed = true
    guard rename(temp.path, url.path) == 0 else {
      unlink(temp.path)
      throw failure("\(label) at \(url.path) can’t be saved (errno \(errno)).")
    }
    let directory = open(parent.path, O_RDONLY | O_CLOEXEC)
    guard directory >= 0 else {
      throw failure("\(label) at \(url.path) can’t be synced (errno \(errno)).")
    }
    defer { close(directory) }
    guard fsync(directory) == 0 else {
      throw failure("\(label) at \(url.path) can’t be synced (errno \(errno)).")
    }
  }

  /// Runs a command and returns its standard output; any other exit fails.
  static func run(_ path: String, _ arguments: [String], timeout: TimeInterval? = nil) throws
    -> Data
  {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let out = Pipe()
    let err = Pipe()
    process.standardOutput = out
    process.standardError = err
    process.standardInput = FileHandle.nullDevice
    try process.run()
    if let timeout {
      // A command that outlives its limit is ended, and fails by its status.
      DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
        if process.isRunning { process.terminate() }
      }
    }
    let outData = PipeData()
    let errData = PipeData()
    let draining = DispatchGroup()
    draining.enter()
    DispatchQueue.global().async {
      outData.store(out.fileHandleForReading.readDataToEndOfFile())
      draining.leave()
    }
    draining.enter()
    DispatchQueue.global().async {
      errData.store(err.fileHandleForReading.readDataToEndOfFile())
      draining.leave()
    }
    process.waitUntilExit()
    draining.wait()
    let data = outData.load()
    let message = errData.load()
    guard process.terminationStatus == 0 else {
      let text = String(decoding: message.isEmpty ? data : message, as: UTF8.self)
      throw failure(
        "\((path as NSString).lastPathComponent) \(arguments.joined(separator: " ")) failed (\(process.terminationStatus)): \(text.trimmingCharacters(in: .whitespacesAndNewlines))"
      )
    }
    return data
  }

  static func plist(_ data: Data) throws -> [String: Any] {
    guard
      let value = try PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any]
    else { throw failure("diskutil printed something other than a property list.") }
    return value
  }

  /// One reading of `disk`, from diskutil's own listings.
  static func read(_ disk: String, tools: FreshWholeDiskTools) throws -> WholeDiskLayout {
    let list = try plist(run(tools.diskutil, ["list", "-plist", disk]))
    let whole = try plist(run(tools.diskutil, ["info", "-plist", disk]))
    guard let size = (whole["Size"] as? NSNumber)?.uint64Value, size > 0 else {
      throw failure("diskutil didn’t report the size of \(disk).")
    }
    guard whole["Internal"] as? Bool == true else {
      throw FreshWholeDiskRefusal(
        message: "\(disk) isn’t this Mac’s internal disk. Nothing was changed.")
    }
    var infos = [String: [String: Any]]()
    let entries = (list["AllDisksAndPartitions"] as? [[String: Any]] ?? []).filter {
      $0["DeviceIdentifier"] as? String == disk
    }
    for p in entries.first?["Partitions"] as? [[String: Any]] ?? [] {
      guard let id = p["DeviceIdentifier"] as? String,
        id.hasPrefix(disk + "s"), id.dropFirst(disk.count + 1).allSatisfy(\.isNumber)
      else { throw failure("diskutil listed an unexpected partition of \(disk).") }
      infos[id] = try plist(run(tools.diskutil, ["info", "-plist", id]))
    }
    return try WholeDiskLayout.parse(
      disk: disk, diskSize: size, list: list, infos: infos,
      apfs: plist(run(tools.diskutil, ["apfs", "list", "-plist"])),
      groups: plist(run(tools.diskutil, ["apfs", "listVolumeGroups", "-plist"])))
  }

  // MARK: Journal

  /// The verified bytes identify an image even if its download URL changes.
  struct ImagePin: Codable, Equatable {
    let size: UInt64
    let sha256: String

    init(_ image: FreshWholeDiskImage) {
      size = image.size
      sha256 = image.sha256.lowercased()
    }
  }

  /// The disk, the macOS partition it removes, the planned rows, which
  /// partitions this installation made and which contents are written.
  /// 0600, written whole with a rename, synced with its directory.
  struct Journal: Codable, Equatable {
    var schema = 1
    var disk: String
    var macOSPartitionUUID: String?
    var rows: [[UInt64]]
    var written: [String] = []
    /// Older journals have no pins. They can resume only before either
    /// image is marked written. An unfinished image can still be retried.
    var imagePins: [String: ImagePin]?
    /// The GPT UUID of each partition this installation made, by role. Only
    /// these partitions are ever formatted or written.
    var created: [String: String] = [:]
    /// The role whose `addPartition` is about to run, and the partition
    /// UUIDs on the disk just before it: the one new partition in that row
    /// afterwards is this installation's, even if Recovery stopped before
    /// recording it.
    var intent: String?
    var before: [String] = []
  }

  /// Takes ownership of the partition the recorded `addPartition` made, then
  /// requires every planned partition on the disk to be this installation's
  /// own. A partition the journal doesn't name (another installation, a
  /// finished one, or a lost journal) refuses: nothing is ever formatted or
  /// written that this installation didn't create.
  static func adopt(
    _ journal: inout Journal, plan: FreshWholeDiskPlan, layout: WholeDiskLayout
  ) throws {
    let parts = layout.partitions.sorted { $0.offset < $1.offset }
    let middle = parts.filter {
      $0.uuid != plan.isc.uuid && $0.uuid != plan.systemRecovery.uuid
        && $0.uuid != plan.macOSPartition?.uuid
    }
    for (index, (made, row)) in zip(middle, plan.rows).enumerated()
    where FreshWholeDisk.inPlace(made, row: row, index: index) {
      let role = row.role.rawValue
      if journal.created[role] == made.uuid { continue }
      if journal.created[role] == nil, journal.intent == role, !journal.before.contains(made.uuid) {
        journal.created[role] = made.uuid
        journal.written.removeAll { $0 == role }
        journal.imagePins?.removeValue(forKey: role)
        continue
      }
      // The journal moves onto the startup container as soon as it is
      // made, so the one gap a restart can open is between that diskutil
      // command and the first save there.
      let cleanUp =
        row.role == .stub && middle.count == 1
        ? " If Recovery restarted just after an earlier run made this startup container, delete it with “diskutil apfs deleteContainer \(made.uuid)” and start again."
        : ""
      throw FreshWholeDiskRefusal(
        message:
          "\(made.identifier) is where this installation puts its \(role) partition, but this installation’s journal didn’t make it. Nothing was written to it."
          + cleanUp)
    }
  }

  static func rows(_ plan: FreshWholeDiskPlan) -> [[UInt64]] {
    plan.rows.map { [$0.offset, $0.size] }
  }

  /// Where the journal is kept on the startup container's volume. The rest
  /// of Recovery keeps its state under the same directory.
  static let durableJournalPath = "Aurora/Recovery/State/fresh-whole-disk.json"

  /// The journal's places: `working`, given by the caller, is all there is
  /// until the startup container exists (recoveryOS's own file system, which
  /// a restart empties); `durable`, on the startup container's volume, is
  /// written first from then on and is what a resumed run reads.
  struct JournalPlaces {
    let working: URL
    var durable: URL?
  }

  static func save(_ journal: Journal, to places: JournalPlaces) throws {
    if let durable = places.durable {
      try FileManager.default.createDirectory(
        at: durable.deletingLastPathComponent(), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      try save(journal, to: durable)
    }
    try save(journal, to: places.working)
  }

  static func save(_ journal: Journal, to url: URL) throws {
    let data = try JSONEncoder().encode(journal)
    let temp = url.appendingPathExtension("new")
    _ = FileManager.default.createFile(
      atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600])
    guard let handle = FileHandle(forWritingAtPath: temp.path) else {
      throw failure("The installation journal at \(url.path) can’t be written.")
    }
    handle.write(data)
    handle.synchronizeFile()
    handle.closeFile()
    guard rename(temp.path, url.path) == 0 else {
      throw failure("The installation journal at \(url.path) can’t be saved (errno \(errno)).")
    }
    // The rename itself reaches the disk only with its directory.
    let directory = open(url.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
    guard directory >= 0 else {
      throw failure("The installation journal at \(url.path) can’t be synced (errno \(errno)).")
    }
    defer { close(directory) }
    guard fsync(directory) == 0 else {
      throw failure("The installation journal at \(url.path) can’t be synced (errno \(errno)).")
    }
  }

  /// The mount point of the startup container's one volume, mounting it if
  /// needed (an ungrouped Update or VM volume macOS's tools add late doesn't
  /// count), or nil while the disk has no startup container in its planned
  /// place. Only read until this installation owns the container.
  static func startupVolume(
    _ plan: FreshWholeDiskPlan, layout: WholeDiskLayout, request: FreshWholeDiskRequest,
    tools: FreshWholeDiskTools
  ) throws -> URL? {
    let row = plan.rows[0]
    guard
      let part = layout.partitions.first(where: {
        FreshWholeDisk.inPlace($0, row: row, index: 0) && $0.uuid != plan.macOSPartition?.uuid
      })
    else { return nil }
    let containers = layout.containers.filter { $0.storeUUID == part.uuid }
    let own =
      containers.first?.volumes.filter {
        !($0.group == nil && ($0.roles == ["Update"] || $0.roles == ["VM"]))
      } ?? []
    let volumes = own.filter { $0.name == request.label }
    guard containers.count == 1, own.count == 1, volumes.count == 1 else {
      throw FreshWholeDiskRefusal(
        message:
          "\(part.identifier) isn’t a startup container holding only the volume “\(request.label)”. Nothing more was changed."
      )
    }
    let volume = volumes[0].uuid
    func mountPoint() throws -> String? {
      let info = try plist(run(tools.diskutil, ["info", "-plist", volume]))
      guard (info["VolumeUUID"] as? String)?.uppercased() == volume.uppercased() else {
        throw failure("diskutil didn’t report the startup container’s volume \(volume).")
      }
      guard let path = info["MountPoint"] as? String, path.hasPrefix("/") else { return nil }
      return path
    }
    if let path = try mountPoint() { return URL(fileURLWithPath: path, isDirectory: true) }
    _ = try run(tools.diskutil, ["mount", volume])
    guard let path = try mountPoint() else {
      throw failure("The startup container’s volume \(volume) can’t be mounted.")
    }
    return URL(fileURLWithPath: path, isDirectory: true)
  }

  static func load(_ url: URL) throws -> Journal? {
    guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
    guard let journal = try? JSONDecoder().decode(Journal.self, from: data), journal.schema == 1
    else {
      throw failure("The installation journal at \(url.path) is unreadable. Nothing was changed.")
    }
    return journal
  }

  // MARK: Contents

  /// Writes all of `bytes` at `offset` with pwrite, retrying interrupted
  /// and partial writes.
  static func pwriteAll(_ fd: Int32, _ bytes: Data, at offset: UInt64) throws {
    try bytes.withUnsafeBytes { raw in
      var written = 0
      while written < raw.count {
        let n = pwrite(
          fd, raw.baseAddress!.advanced(by: written), raw.count - written,
          off_t(offset) + off_t(written))
        if n < 0, errno == EINTR { continue }
        guard n > 0 else { throw failure("Writing the disk failed (errno \(errno)).") }
        written += n
      }
    }
  }

  static func preadAll(_ fd: Int32, count: Int, at offset: UInt64) throws -> Data {
    var data = Data(count: count)
    try data.withUnsafeMutableBytes { raw in
      var done = 0
      while done < count {
        let n = pread(
          fd, raw.baseAddress!.advanced(by: done), count - done,
          off_t(offset) + off_t(done))
        if n < 0, errno == EINTR { continue }
        guard n > 0 else { throw failure("Reading the disk back failed (errno \(errno)).") }
        done += n
      }
    }
    return data
  }

  /// Opens where `part`'s bytes go. A raw device must be exactly that
  /// partition: a character device whose block size times block count is the
  /// partition's size.
  static func openTarget(_ part: WholeDiskPartition, tools: FreshWholeDiskTools) throws -> (
    fd: Int32, base: UInt64
  ) {
    let (path, base) = tools.device(part)
    let fd = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw failure("\(path) can’t be opened for writing (errno \(errno)).") }
    var info = stat()
    guard fstat(fd, &info) == 0 else {
      close(fd)
      throw failure("\(path) can’t be examined.")
    }
    if info.st_mode & S_IFMT == S_IFCHR {
      #if canImport(Darwin)
        var blockSize: UInt32 = 0
        var blockCount: UInt64 = 0
        // DKIOCGETBLOCKSIZE, DKIOCGETBLOCKCOUNT
        guard ioctl(fd, 0x4004_6418, &blockSize) == 0, ioctl(fd, 0x4008_6419, &blockCount) == 0,
          blockSize > 0, base == 0
        else {
          close(fd)
          throw failure("\(path) can’t report its size. Nothing was written.")
        }
        let total = blockCount.multipliedReportingOverflow(by: UInt64(blockSize))
        guard !total.overflow, total.partialValue == part.size else {
          close(fd)
          throw failure("\(path) isn’t exactly \(part.identifier). Nothing was written.")
        }
      #else
        close(fd)
        throw failure("Raw devices are written only on macOS.")
      #endif
    } else if info.st_mode & S_IFMT != S_IFREG {
      close(fd)
      throw failure("\(path) is neither a raw device nor a disk image.")
    }
    return (fd, base)
  }

  /// Flushes the device's cache to the medium (DKIOCSYNCHRONIZE on a raw
  /// device), or fsyncs an image.
  static func flush(_ fd: Int32) throws {
    #if canImport(Darwin)
      var info = stat()
      if fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFCHR {
        var request = [UInt64](repeating: 0, count: 3)
        guard request.withUnsafeMutableBytes({ ioctl(fd, 0x8018_6416, $0.baseAddress!) }) == 0
        else { throw failure("The disk didn’t confirm the write (errno \(errno)).") }
        return
      }
    #endif
    guard fsync(fd) == 0 else { throw failure("The write didn’t reach the disk (errno \(errno)).") }
  }

  /// Validates an image's release metadata and local source before any
  /// destructive disk change runs.
  static func validateImage(
    _ image: FreshWholeDiskImage, partitionSize: UInt64, role: FreshWholeDiskRole
  ) throws {
    let block = FreshWholeDiskRequest.block
    guard image.size > 0, image.size % block == 0, image.size <= partitionSize,
      image.sha256.count == 64,
      image.sha256.utf8.allSatisfy({
        ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) || ($0 >= 0x41 && $0 <= 0x46)
      })
    else {
      throw failure(
        "The release’s \(role.rawValue) image (\(image.size) bytes) doesn’t fit the planned \(role.rawValue) partition (\(partitionSize) bytes) in whole 4 KiB blocks."
      )
    }
    if !image.source.hasPrefix("https://") {
      try openLocalImage(image).closeFile()
    }
  }

  /// A fresh install opens each local image several times. A pipe can't
  /// be replayed and may block forever, even before its first byte. Open
  /// nonblocking and check the actual descriptor each time, including
  /// when reopening an already verified source for the partition write.
  private static func openLocalImage(_ image: FreshWholeDiskImage) throws -> FileHandle {
    let fd = open(image.source, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { throw failure("\(image.source) can’t be read.") }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
      close(fd)
      throw failure("The local image at \(image.source) must be a regular file.")
    }
    guard info.st_size >= 0, UInt64(info.st_size) == image.size else {
      close(fd)
      throw failure(
        "The image at \(image.source) doesn’t match its release size (\(image.size) bytes).")
    }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  /// Opens the local file or https curl stream an image comes from.
  private static func openImageInput(
    _ image: FreshWholeDiskImage, tools: FreshWholeDiskTools
  ) throws -> (FileHandle, Process?) {
    if image.source.hasPrefix("https://") {
      let p = Process()
      p.executableURL = URL(fileURLWithPath: tools.curl)
      p.arguments = [
        "--fail", "--silent", "--show-error", "--location", "--proto", "=https", "--proto-redir",
        "=https", image.source,
      ]
      let pipe = Pipe()
      p.standardOutput = pipe
      p.standardInput = FileHandle.nullDevice
      try p.run()
      return (pipe.fileHandleForReading, p)
    }
    return (try openLocalImage(image), nil)
  }

  private static func closeImageInput(_ input: FileHandle, process: Process?) {
    if let process, process.isRunning {
      process.terminate()
      process.waitUntilExit()
    }
    if process == nil { input.closeFile() }
  }

  /// Streams a boot/root image from its local file or https source without
  /// writing, checking it is exactly the pinned size and SHA-256. Runs before
  /// macOS is deleted so a dead URL or wrong local bytes cannot cost the
  /// owner their macOS installation.
  static func verifyImageSource(
    _ image: FreshWholeDiskImage, role: FreshWholeDiskRole, tools: FreshWholeDiskTools
  ) throws {
    guard image.size > 0, image.sha256.count == 64 else {
      throw failure("The release’s \(role.rawValue) image metadata is incomplete.")
    }
    let (input, process) = try openImageInput(image, tools: tools)
    defer { closeImageInput(input, process: process) }
    var digest = FreshWholeDiskSHA256()
    var received: UInt64 = 0
    while true {
      let data = freshAutoreleasePool { input.readData(ofLength: chunk) }
      if data.isEmpty { break }
      received += UInt64(data.count)
      guard received <= image.size else {
        throw failure(
          "The \(role.rawValue) image is longer than the release says. Nothing was changed.")
      }
      digest.update(data)
    }
    if let process {
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        throw failure(
          "The download of the \(role.rawValue) image stopped (curl \(process.terminationStatus)). Nothing was changed."
        )
      }
    }
    guard received == image.size else {
      throw failure(
        "The \(role.rawValue) image ended after \(received) of \(image.size) bytes. Nothing was changed."
      )
    }
    guard digest.finish() == image.sha256.lowercased() else {
      throw failure(
        "The \(role.rawValue) image’s SHA-256 doesn’t match the release. Nothing was changed.")
    }
  }

  /// Streams `image` onto `part` in whole blocks, counting and hashing what
  /// it writes, flushes, then reads it back and hashes it again. Any
  /// difference fails; the journal isn't marked, so the next attempt writes
  /// it again.
  static func write(
    _ image: FreshWholeDiskImage, to part: WholeDiskPartition, tools: FreshWholeDiskTools,
    progress: (UInt64) -> Void
  ) throws {
    let block = FreshWholeDiskRequest.block
    guard image.size > 0, image.size % block == 0, image.size <= part.size,
      image.sha256.count == 64
    else {
      throw failure(
        "The release’s image (\(image.size) bytes) doesn’t fit \(part.identifier) (\(part.size) bytes) in whole 4 KiB blocks."
      )
    }
    let (fd, base) = try openTarget(part, tools: tools)
    defer { close(fd) }
    let (input, process) = try openImageInput(image, tools: tools)
    defer { closeImageInput(input, process: process) }
    var digest = FreshWholeDiskSHA256()
    var done: UInt64 = 0
    var pending = Data()
    // Pipes return what they have; the device takes whole chunks.
    func drain(final: Bool) throws {
      while pending.count >= chunk || (final && !pending.isEmpty) {
        let count = min(pending.count, chunk)
        let piece = pending.prefix(count)
        try pwriteAll(fd, Data(piece), at: base + done)
        done += UInt64(count)
        pending.removeFirst(count)
        progress(done)
      }
    }
    var received: UInt64 = 0
    var ended = false
    while !ended {
      try freshAutoreleasePool {
        let data = input.readData(ofLength: chunk)
        if data.isEmpty {
          ended = true
          return
        }
        received += UInt64(data.count)
        guard received <= image.size else {
          throw failure(
            "The image is longer than the release says. \(part.identifier) is unfinished.")
        }
        digest.update(data)
        pending.append(data)
        try drain(final: false)
      }
    }
    if let process {
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        throw failure(
          "The download of the image stopped (curl \(process.terminationStatus)). \(part.identifier) is unfinished."
        )
      }
    }
    guard received == image.size else {
      throw failure(
        "The image ended after \(received) of \(image.size) bytes. \(part.identifier) is unfinished."
      )
    }
    try drain(final: true)
    guard digest.finish() == image.sha256.lowercased() else {
      throw failure(
        "The image’s SHA-256 doesn’t match the release. \(part.identifier) is unfinished.")
    }
    try flush(fd)
    // Read back what the disk now holds.
    var check = FreshWholeDiskSHA256()
    var at: UInt64 = 0
    while at < image.size {
      let count = Int(min(UInt64(chunk), image.size - at))
      try freshAutoreleasePool { check.update(try preadAll(fd, count: count, at: base + at)) }
      at += UInt64(count)
    }
    guard check.finish() == image.sha256.lowercased() else {
      throw failure("\(part.identifier) doesn’t read back as the image. It is unfinished.")
    }
  }

  /// macOS's own Recovery lives in the container this installation deletes,
  /// and only another recoveryOS (System Recovery) can finish the job. bputil
  /// says whether the running recoveryOS is paired with macOS's boot policy:
  /// paired is macOS's own Recovery. Only a recoveryOS that reports itself
  /// as not paired with macOS goes on; anything else, including a bputil
  /// that fails or prints something unexpected, refuses.
  static func refuseFromMacOSRecovery(_ plan: FreshWholeDiskPlan, tools: FreshWholeDiskTools)
    throws
  {
    guard let macOS = plan.macOS else { return }
    let instead =
      "Start System Recovery instead: shut down, then press the power button twice and hold it. Nothing was changed."
    guard let group = macOS.volumes.first(where: { $0.roles.contains("System") })?.group else {
      throw FreshWholeDiskRefusal(
        message: "macOS’s volume group couldn’t be found, so this Recovery can’t be checked. "
          + instead)
    }
    let report: Data
    do { report = try run(tools.bputil, ["-d", "-v", group]) } catch {
      throw FreshWholeDiskRefusal(
        message: "bputil couldn’t report which Recovery this is (\(error.localizedDescription)). "
          + instead)
    }
    switch EnrollmentGate.issue(
      isRecovery: true, isRoot: true, policy: String(decoding: report, as: UTF8.self))
    {
    case .wrongPair:
      return
    case nil, .powerButtonRequired:
      throw FreshWholeDiskRefusal(
        message: "This is macOS’s own Recovery, which is in the container that would be deleted. "
          + instead)
    default:
      throw FreshWholeDiskRefusal(
        message: "bputil didn’t confirm that this Recovery is separate from macOS. " + instead)
    }
  }

  /// Find My keeps Activation Lock on the Mac after macOS is gone, and then
  /// only that Apple Account can restore it. As for Remove macOS
  /// (`MacOSRemovalActions.findMyEnabled`): refuse when the firmware
  /// variables can't be read, while NVRAM holds a Find My token, or when
  /// `system_profiler` reports Activation Lock as anything but disabled. A
  /// recoveryOS without `system_profiler`, or whose hardware profile has no
  /// Activation Lock entry, is decided by NVRAM alone; a `system_profiler`
  /// that is there but fails, hangs or prints something unreadable refuses.
  static func refuseWithFindMy(tools: FreshWholeDiskTools) throws {
    guard let data = try? run(tools.nvram, ["-x", "-p"]),
      let values = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any], !values.isEmpty
    else {
      throw FreshWholeDiskRefusal(
        message:
          "This Mac’s firmware variables couldn’t be read, so it isn’t known whether Find My is on. Nothing was changed."
      )
    }
    var hardwareProfile: [[String: Any]]?
    if FileManager.default.isExecutableFile(atPath: tools.systemProfiler) {
      guard
        let data = try? run(tools.systemProfiler, ["SPHardwareDataType", "-xml"], timeout: 30),
        let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil)
          as? [[String: Any]]
      else {
        throw FreshWholeDiskRefusal(
          message:
            "This Mac’s hardware profile couldn’t be read, so it isn’t known whether Activation Lock is off. Nothing was changed."
        )
      }
      hardwareProfile = parsed
    }
    if MacOSRemoval.activationLockBlocked(nvram: values, hardwareProfile: hardwareProfile) {
      throw FreshWholeDiskRefusal(
        message:
          "Find My is on for this Mac. Turn it off in macOS (System Settings → your name → iCloud → Find My Mac) or remove this Mac at icloud.com/find first: once macOS is gone, restoring this Mac would need that Apple Account. Nothing was changed."
      )
    }
  }

  /// The system firmware (SFR) version this Mac runs, from iSCPreboot in
  /// Apple's system container, mounted read-only when it isn't mounted.
  static func systemFirmwareVersion(
    _ plan: FreshWholeDiskPlan, layout: WholeDiskLayout, tools: FreshWholeDiskTools
  ) throws -> String {
    let unknown = FreshWholeDiskRefusal(
      message:
        "This Mac’s system firmware version couldn’t be read from iSCPreboot, so the release can’t be checked against it. Nothing was changed."
    )
    let volumes = layout.containers.filter { $0.storeUUID == plan.isc.uuid }.flatMap(\.volumes)
      .filter { $0.name == "iSCPreboot" }
    guard volumes.count == 1, let volume = volumes.first?.uuid else { throw unknown }
    func mountPoint() -> String? {
      guard let info = try? plist(run(tools.diskutil, ["info", "-plist", volume])),
        (info["VolumeUUID"] as? String)?.uppercased() == volume.uppercased(),
        let path = info["MountPoint"] as? String, path.hasPrefix("/")
      else { return nil }
      return path
    }
    var root = mountPoint()
    if root == nil {
      _ = try? run(tools.diskutil, ["mount", "readOnly", volume])
      root = mountPoint()
    }
    guard let root,
      let data = FileManager.default.contents(
        atPath: root + "/SFR/current/SystemVersion.plist"), data.count <= 65536,
      let values = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any],
      let version = values["ProductVersion"] as? String, !version.isEmpty
    else { throw unknown }
    return version
  }

  // MARK: The installation

  /// Refuses to delete macOS while the shared Remove macOS gate is off (#423).
  /// Disk-image tests build with FRESH_WHOLE_DISK_TEST to replay the
  /// destructive steps on stand-in disks; the normal build keeps the gate.
  static func removalRefusal(for plan: FreshWholeDiskPlan) -> FreshWholeDiskRefusal? {
    guard plan.macOS != nil else { return nil }
    #if FRESH_WHOLE_DISK_TEST
      return nil
    #else
      guard !MacOSRemovalFeature.isEnabled else { return nil }
      return FreshWholeDiskRefusal(message: MacOSRemoval.disabledMessage)
    #endif
  }

  /// Everything from the first reading to a laid-out disk. `confirmed` is
  /// whether the person typed the phrase for this plan; without it a disk
  /// that still holds macOS stops before anything changes. `preflight`
  /// checks, without changing anything, that the later stages' inputs and
  /// this Mac's hardware are usable; a disk that still holds macOS isn't
  /// touched without it. Returns the new partitions by role.
  @discardableResult
  static func install(
    disk: String, request: FreshWholeDiskRequest, boot: FreshWholeDiskImage,
    root: FreshWholeDiskImage, espLabel: String, espVolumeID: String?, journalURL: URL,
    confirmed: (FreshWholeDiskPlan) -> Bool, tools: FreshWholeDiskTools = FreshWholeDiskTools(),
    preflight: ((FreshWholeDiskPlan, WholeDiskLayout) throws -> Void)? = nil,
    log: (String) -> Void
  ) throws -> [FreshWholeDiskRole: WholeDiskPartition] {
    var layout = try read(disk, tools: tools)
    let plan = try FreshWholeDisk.plan(layout, request: request)
    if let refusal = removalRefusal(for: plan) { throw refusal }
    var places = JournalPlaces(working: journalURL, durable: nil)
    // Once the startup container exists its copy is the newest: it is
    // written first, and it is the one a restart leaves.
    let volume = try startupVolume(plan, layout: layout, request: request, tools: tools)
    places.durable = volume?.appendingPathComponent(durableJournalPath)
    let durable = try places.durable.flatMap(load)
    var journal: Journal
    if let saved = try durable ?? load(journalURL) {
      let place = durable == nil ? journalURL : places.durable!
      // Only this disk and these rows; a plan made after macOS went has no
      // macOS, so the macOS partition is compared only when both have one.
      // A copy on a startup container must name that container as its own.
      let stub = layout.partitions.first {
        FreshWholeDisk.inPlace($0, row: plan.rows[0], index: 0)
          && $0.uuid != plan.macOSPartition?.uuid
      }?.uuid
      guard saved.disk == disk, saved.rows == rows(plan),
        plan.macOSPartition == nil || saved.macOSPartitionUUID == plan.macOSPartition?.uuid,
        durable == nil || saved.created[FreshWholeDiskRole.stub.rawValue] == stub
      else {
        throw FreshWholeDiskRefusal(
          message:
            "The installation journal at \(place.path) is for another plan or disk. Nothing was changed."
        )
      }
      // Check both roles before saving a journal or changing the disk. A
      // completed partition may already be in use and must never be rewritten.
      for role in [FreshWholeDiskRole.boot, .root] {
        let image = role == .boot ? boot : root
        let expected = saved.written.contains(role.rawValue) ? ImagePin(image) : nil
        guard saved.imagePins?[role.rawValue] == expected else {
          throw FreshWholeDiskRefusal(
            message:
              "The installation journal doesn’t confirm the size and SHA-256 of this release’s \(role.rawValue).img. Nothing was changed."
          )
        }
      }
      journal = saved
      log("Resuming the installation from its journal at \(place.path).")
    } else {
      journal = Journal(
        disk: disk, macOSPartitionUUID: plan.macOSPartition?.uuid, rows: rows(plan))
    }
    log(FreshWholeDisk.describe(plan))
    try adopt(&journal, plan: plan, layout: layout)
    // The startup container is this installation's own now: keep the
    // journal on it before anything else changes.
    if places.durable != nil, journal != durable { try save(journal, to: places) }
    for role in [FreshWholeDiskRole.boot, .root] where !journal.written.contains(role.rawValue) {
      let image = role == .boot ? boot : root
      let index = plan.rows.firstIndex { $0.role == role }!
      // Root takes the space that is left, so it may come out smaller than
      // planned by the alignment slack of the rows before it.
      let slack = role == .root ? FreshWholeDisk.alignmentSlack * UInt64(index + 1) : 0
      let planned = plan.rows[index].size
      do {
        try validateImage(
          image, partitionSize: planned > slack ? planned - slack : 0, role: role)
      } catch let error as FreshWholeDiskInstallFailure where plan.macOS != nil {
        throw FreshWholeDiskRefusal(message: error.message + " Nothing was changed.")
      }
    }
    if plan.macOS != nil {
      try refuseFromMacOSRecovery(plan, tools: tools)
      try refuseWithFindMy(tools: tools)
      // Deleting macOS can't be undone here: every later stage's inputs and
      // this Mac's identity are checked first, read-only.
      guard let preflight else {
        throw FreshWholeDiskRefusal(
          message:
            "The startup-container and payload stages’ inputs weren’t given, so they can’t be checked before macOS is deleted. Nothing was changed."
        )
      }
      try preflight(plan, layout)
      log("Preflight passed: the later stages’ inputs and this Mac’s hardware were checked.")
    }
    var ownStub: String? { journal.created[FreshWholeDiskRole.stub.rawValue] }
    var guardSteps = 0
    while true {
      guardSteps += 1
      guard guardSteps <= 8 else { throw failure("The installation doesn’t converge. Stopped.") }
      let step = try FreshWholeDisk.next(plan, now: layout, ownStub: ownStub)
      switch step {
      case .removeMacOS:
        guard confirmed(plan) else {
          throw failure(
            "macOS was not removed: the confirmation wasn’t given. Nothing was changed.")
        }
        try save(journal, to: places)
        let again = try read(disk, tools: tools)
        try FreshWholeDisk.requireUnchanged(plan, now: again, request: request)
        // By the partition's GPT UUID, as Remove macOS does: a BSD name or
        // container number could name something else after a disk appears.
        log("Deleting \(plan.macOSPartition!.identifier) (partition \(plan.macOSPartition!.uuid)).")
        _ = try run(tools.diskutil, ["apfs", "deleteContainer", plan.macOSPartition!.uuid])
      case .create(let role, let predecessor):
        journal.intent = role.rawValue
        journal.before = layout.partitions.map(\.uuid)
        try save(journal, to: places)
        let arguments = FreshWholeDisk.createArguments(
          role, predecessor: predecessor, plan: plan, request: request)
        log("Creating the \(role.rawValue) partition: diskutil \(arguments.joined(separator: " "))")
        _ = try run(tools.diskutil, arguments)
      case .laidOut:
        let parts = try FreshWholeDisk.verifyLaidOut(plan, after: layout, ownStub: ownStub)
        // Contents not yet recorded as written are written now, in order.
        for role in [FreshWholeDiskRole.esp, .boot, .root]
        where !journal.written.contains(role.rawValue) {
          let part = parts[role]!
          guard journal.created[role.rawValue] == part.uuid else {
            throw FreshWholeDiskRefusal(
              message:
                "\(part.identifier) wasn’t made by this installation. Nothing was written to it.")
          }
          switch role {
          case .esp:
            var arguments = ["-F", "32", "-v", espLabel]
            if let id = espVolumeID { arguments += ["-I", id] }
            // The BSD name must still be this partition, as the raw writes
            // check for theirs.
            let info = try plist(run(tools.diskutil, ["info", "-plist", part.identifier]))
            guard (info["DiskUUID"] as? String)?.uppercased() == part.uuid.uppercased(),
              (info["Size"] as? NSNumber)?.uint64Value == part.size
            else {
              throw failure(
                "\(part.identifier) isn’t the EFI partition this installation made. Nothing was written."
              )
            }
            log("Formatting \(part.identifier) as the EFI partition.")
            _ = try run(tools.newfsMSDOS, arguments + ["/dev/r" + part.identifier])
          case .boot, .root:
            let image = role == .boot ? boot : root
            log("Writing \(role.rawValue).img to \(part.identifier).")
            try write(image, to: part, tools: tools) { _ in }
            var pins = journal.imagePins ?? [:]
            pins[role.rawValue] = ImagePin(image)
            journal.imagePins = pins
          case .stub:
            break
          }
          journal.written.append(role.rawValue)
          try save(journal, to: places)
        }
        // The table must still be exactly as laid out after the writes.
        let final = try read(disk, tools: tools)
        let check = try FreshWholeDisk.verifyLaidOut(plan, after: final, ownStub: ownStub)
        guard check.mapValues(\.uuid) == parts.mapValues(\.uuid) else {
          throw failure("The partitions changed while their contents were written.")
        }
        log(
          "Laid out: \(FreshWholeDiskRole.allCases.map { "\($0.rawValue) \(check[$0]!.identifier)" }.joined(separator: ", "))."
        )
        return check
      }
      layout = try read(disk, tools: tools)
      // Each step must have moved the disk forward exactly one step.
      let after = try FreshWholeDisk.next(plan, now: layout, ownStub: ownStub)
      guard after != step else {
        throw failure(
          "diskutil reported success but the disk didn’t change. Stopped; nothing more was changed."
        )
      }
      if case .create(let role, _) = step {
        try adopt(&journal, plan: plan, layout: layout)
        journal.intent = nil
        journal.before = []
        if role == .stub {
          places.durable = try startupVolume(
            plan, layout: layout, request: request, tools: tools
          )?.appendingPathComponent(durableJournalPath)
          guard places.durable != nil else {
            throw failure("The startup container this installation made can’t be found.")
          }
          log("The installation journal is now kept at \(places.durable!.path).")
        }
        try save(journal, to: places)
      }
    }
  }
}
