import Foundation

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

private func freshPOSIXWrite(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
  #if canImport(Darwin)
    return Darwin.write(fd, bytes, count)
  #else
    return Glibc.write(fd, bytes, count)
  #endif
}

struct FreshPayloadTools {
  var disk = FreshWholeDiskTools()
  var codesign = "/usr/bin/codesign"
}

/// A mounted set of the startup container's volumes and the EFI partition.
struct FreshPayloadMounts {
  let system: URL
  let data: URL
  let preboot: URL
  let recovery: URL
  let esp: URL
  let systemUUID: String
  let dataUUID: String
  let prebootUUID: String
  let recoveryUUID: String
  let espUUID: String
  let groupUUID: String
  let espIdentifier: String
}

struct FreshPayloadJournal: Codable, Equatable {
  var schema = 1
  let disk: String
  let label: String
  let planDigest: String
  var complete = false
}

struct FreshPayloadOutcome: Equatable {
  let planDigest: String
  let espFiles: Int
  let recoveryAppFiles: Int
  let vendorFiles: Int
}

enum FreshPayloadInstall {
  static let journalPath = "Aurora/Recovery/State/fresh-payload.json"

  static func failure(_ message: String) -> FreshWholeDiskInstallFailure {
    FreshWholeDiskInstallFailure(message: message)
  }

  static func refuse(_ message: String) -> FreshPayloadRefusal {
    FreshPayloadRefusal(message: message)
  }

  final class FileReader {
    let path: String
    let size: Int
    let fd: Int32

    init(_ path: String, expectedSize: UInt64) throws {
      self.path = path
      let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard descriptor >= 0 else {
        throw refuse("The release file \(path) can’t be opened.")
      }
      var info = stat()
      guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_size > 0, UInt64(info.st_size) == expectedSize
      else {
        close(descriptor)
        throw refuse("The release file \(path) has the wrong size.")
      }
      fd = descriptor
      size = Int(info.st_size)
    }

    deinit { close(fd) }

    func sha256() throws -> String {
      var digest = FreshWholeDiskSHA256()
      var offset = 0
      let chunk = 4 << 20
      let scratch = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 4096)
      defer { scratch.deallocate() }
      while offset < size {
        let count = min(chunk, size - offset)
        let got = pread(fd, scratch, count, off_t(offset))
        guard got > 0 else { throw refuse("The release file \(path) changed while reading.") }
        digest.update(Data(bytes: scratch, count: got))
        offset += got
      }
      return digest.finish()
    }

    func read(offset: Int, count: Int) throws -> Data {
      guard offset >= 0, count >= 0, offset <= size - count else {
        throw RestoreImageMember.Failure.shortRead
      }
      if count == 0 { return Data() }
      var data = Data(count: count)
      try data.withUnsafeMutableBytes { raw in
        var done = 0
        while done < count {
          let got = pread(
            fd, raw.baseAddress!.advanced(by: done), count - done, off_t(offset + done))
          if got < 0, errno == EINTR { continue }
          guard got > 0 else { throw RestoreImageMember.Failure.shortRead }
          done += got
        }
      }
      return data
    }

    var reader: RestoreImageDirectory.Read {
      { offset, count in try self.read(offset: offset, count: count) }
    }
  }

  final class Writer {
    let root: URL
    let owner: uid_t
    /// FAT keeps no owner, mode or link count: a mounted EFI partition
    /// reports whatever the mount chose (often 0777), so an existing file
    /// there is judged by its type and bytes alone.
    let keepsOwnership: Bool

    init(root: URL, owner: uid_t, keepsOwnership: Bool = true) throws {
      self.root = root
      self.owner = owner
      self.keepsOwnership = keepsOwnership
      var info = stat()
      guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
        throw refuse("The target volume \(root.path) isn’t a directory.")
      }
    }

    private func components(_ path: String) throws -> [String] {
      guard RestoreImageDirectory.safeRelative(Array(path.utf8)) else {
        throw refuse("The payload destination \(path) isn’t a safe path.")
      }
      return path.split(separator: "/").map(String.init)
    }

    func makeDirectory(_ path: String) throws {
      var current = root
      for part in try components(path) {
        current.appendPathComponent(part, isDirectory: true)
        var info = stat()
        if lstat(current.path, &info) == 0 {
          guard info.st_mode & S_IFMT == S_IFDIR else {
            throw refuse("The destination \(current.path) isn’t a directory.")
          }
        } else {
          guard errno == ENOENT, mkdir(current.path, 0o755) == 0 else {
            throw refuse("The destination directory \(current.path) can’t be created.")
          }
        }
      }
    }

    private static let temporaryPrefix = ".aurora-fresh-"

    private func removeStaleTemporaries(in directory: URL, excluding leaf: String) throws {
      let names: [String]
      do {
        names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      } catch {
        throw refuse("The destination directory \(directory.path) can’t be inspected.")
      }
      for name in names where name.hasPrefix(Self.temporaryPrefix) {
        // Only the lowercase, random UUIDs created by write. A shared prefix
        // alone does not identify an interrupted write, even on the ESP.
        let suffix = String(name.dropFirst(Self.temporaryPrefix.count))
        guard name.caseInsensitiveCompare(leaf) != .orderedSame,
          let id = UUID(uuidString: suffix), id.uuidString.lowercased() == suffix,
          id.uuid.6 & 0xf0 == 0x40, id.uuid.8 & 0xc0 == 0x80
        else { continue }
        let stale = directory.appendingPathComponent(name)
        var info = stat()
        // A stop can leave the initial private mode or a finalized payload mode.
        guard lstat(stale.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          !keepsOwnership
            || (info.st_uid == owner && info.st_nlink == 1
              && [0o600, 0o644, 0o755].contains(info.st_mode & 0o7777)),
          unlink(stale.path) == 0
        else {
          throw refuse("An interrupted write in \(directory.path) can’t be removed.")
        }
      }
    }

    func write(_ path: String, data: Data, mode: mode_t = 0o644) throws
      -> RestoreImageStubFiles.Identity
    {
      var parts = try components(path)
      let leaf = parts.removeLast()
      if !parts.isEmpty { try makeDirectory(parts.joined(separator: "/")) }
      let parent = root.appendingPathComponent(parts.joined(separator: "/"), isDirectory: true)
      let destination = parent.appendingPathComponent(leaf)
      var info = stat()
      if lstat(destination.path, &info) == 0 {
        guard info.st_mode & S_IFMT == S_IFREG,
          !keepsOwnership
            || (info.st_uid == owner && info.st_mode & 0o022 == 0 && info.st_nlink == 1),
          let existing = FileManager.default.contents(atPath: destination.path),
          existing == data
        else {
          throw refuse("The destination \(path) already holds other data.")
        }
        // A conflicting destination must leave the directory untouched.
        try removeStaleTemporaries(in: parent, excluding: leaf)
        if keepsOwnership, info.st_mode & 0o777 != mode {
          guard chmod(destination.path, mode) == 0 else {
            throw refuse("The destination \(path) couldn’t be finalized.")
          }
        }
        return RestoreImageStubFiles.Identity(
          bytes: data.count, sha256: RecoveryDigest.sha256(data))
      } else if errno != ENOENT {
        throw refuse("The destination \(path) can’t be inspected.")
      }
      try removeStaleTemporaries(in: parent, excluding: leaf)
      let temporary = parent.appendingPathComponent(
        Self.temporaryPrefix + UUID().uuidString.lowercased())
      let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { throw refuse("The destination \(path) can’t be written.") }
      var published = false
      defer {
        close(fd)
        if !published { unlink(temporary.path) }
      }
      var done = 0
      try data.withUnsafeBytes { raw in
        while done < raw.count {
          let count = freshPOSIXWrite(fd, raw.baseAddress!.advanced(by: done), raw.count - done)
          if count < 0, errno == EINTR { continue }
          guard count > 0 else { throw refuse("The destination \(path) couldn’t be written.") }
          done += count
        }
      }
      guard fchmod(fd, mode) == 0 || !keepsOwnership else {
        throw refuse("The destination \(path) couldn’t be finalized.")
      }
      guard fsync(fd) == 0 else {
        throw refuse("The destination \(path) couldn’t be flushed.")
      }
      guard rename(temporary.path, destination.path) == 0 else {
        throw refuse("The destination \(path) couldn’t be published.")
      }
      published = true
      guard fsyncDirectory(parent) else {
        throw refuse("The destination \(path) couldn’t be finalized.")
      }
      let identity = try verify(path)
      guard identity.bytes == data.count, identity.sha256 == RecoveryDigest.sha256(data) else {
        throw refuse("The destination \(path) didn’t read back as written.")
      }
      return identity
    }

    func verify(_ path: String) throws -> RestoreImageStubFiles.Identity {
      let url = root.appendingPathComponent(path)
      var info = stat()
      guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
        throw refuse("The destination \(path) is missing or isn’t a regular file.")
      }
      guard let data = FileManager.default.contents(atPath: url.path) else {
        throw refuse("The destination \(path) can’t be read back.")
      }
      return RestoreImageStubFiles.Identity(bytes: data.count, sha256: RecoveryDigest.sha256(data))
    }

    @discardableResult
    func fsyncDirectory(_ url: URL) -> Bool {
      let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
      guard fd >= 0 else { return false }
      defer { close(fd) }
      return fsync(fd) == 0
    }
  }

  // MARK: Volume mounting

  private static func info(_ identifier: String, tools: FreshPayloadTools) throws
    -> [String: Any]
  {
    try FreshWholeDiskInstall.plist(
      FreshWholeDiskInstall.run(tools.disk.diskutil, ["info", "-plist", identifier]))
  }

  /// Mounts a volume of the startup container. A `writable` volume that is
  /// already mounted read-only (paired recoveryOS mounts its own System and
  /// Recovery that way) is remounted with `mount -u -w`; one that isn't
  /// written is mounted read-only and left however it is already mounted.
  private static func mount(
    _ uuid: String, expectedName: String?, expectedGroup: String?, writable: Bool,
    tools: FreshPayloadTools
  ) throws -> URL {
    var value = try info(uuid, tools: tools)
    if (value["MountPoint"] as? String)?.isEmpty != false {
      _ = try FreshWholeDiskInstall.run(
        tools.disk.diskutil, writable ? ["mount", uuid] : ["mount", "readOnly", uuid])
      value = try info(uuid, tools: tools)
    }
    guard
      (value["VolumeUUID"] as? String)?.uppercased() == uuid.uppercased()
        || (value["DiskUUID"] as? String)?.uppercased() == uuid.uppercased(),
      let mount = value["MountPoint"] as? String, mount.hasPrefix("/"),
      FileManager.default.fileExists(atPath: mount)
    else {
      throw refuse("The volume \(uuid) couldn’t be mounted.")
    }
    if writable {
      _ = try? FreshWholeDiskInstall.run(tools.disk.mount, ["-u", "-w", mount])
      value = try info(uuid, tools: tools)
      guard value["MountPoint"] as? String == mount,
        value["ReadOnlyVolume"] as? Bool != true, value["WritableVolume"] as? Bool != false
      else {
        throw refuse("The volume \(uuid) couldn’t be mounted read-write.")
      }
    }
    if let expectedName, value["VolumeName"] as? String != expectedName {
      throw refuse("The volume \(uuid) isn’t named “\(expectedName)”.")
    }
    if let expectedGroup,
      (value["APFSVolumeGroupID"] as? String)?.uppercased() != expectedGroup.uppercased()
    {
      throw refuse("The volume \(uuid) isn’t in the planned APFS volume group.")
    }
    return URL(fileURLWithPath: mount, isDirectory: true)
  }

  private static func mountESP(
    _ partition: WholeDiskPartition, tools: FreshPayloadTools
  ) throws -> URL {
    var value = try info(partition.identifier, tools: tools)
    guard (value["DiskUUID"] as? String)?.uppercased() == partition.uuid.uppercased(),
      (value["Size"] as? NSNumber)?.uint64Value == partition.size
    else { throw refuse("The EFI partition changed identity after the disk stage.") }
    if (value["MountPoint"] as? String)?.isEmpty != false {
      _ = try FreshWholeDiskInstall.run(tools.disk.diskutil, ["mount", partition.identifier])
      value = try info(partition.identifier, tools: tools)
    }
    guard let mount = value["MountPoint"] as? String, mount.hasPrefix("/"),
      FileManager.default.fileExists(atPath: mount)
    else { throw refuse("The EFI partition couldn’t be mounted read-write.") }
    if value["ReadOnlyVolume"] as? Bool == true || value["WritableVolume"] as? Bool == false {
      _ = try? FreshWholeDiskInstall.run(tools.disk.mount, ["-u", "-w", mount])
      value = try info(partition.identifier, tools: tools)
      guard value["MountPoint"] as? String == mount,
        value["ReadOnlyVolume"] as? Bool != true, value["WritableVolume"] as? Bool != false
      else { throw refuse("The EFI partition couldn’t be mounted read-write.") }
    }
    return URL(fileURLWithPath: mount, isDirectory: true)
  }

  /// The finished startup container's volumes and the EFI partition, read
  /// from the disk without mounting or changing anything.
  struct Identified {
    let state: FreshStartupContainerState
    let container: FreshStartupContainerPlan
    let whole: FreshWholeDiskPlan
    let esp: WholeDiskPartition
    let systemUUID: String
    let dataUUID: String
    let prebootUUID: String
    let recoveryUUID: String
    let groupUUID: String
  }

  static func identify(
    disk: String, wholeDisk: FreshWholeDiskRequest, tools: FreshPayloadTools
  ) throws -> Identified {
    let layout = try FreshWholeDiskInstall.read(disk, tools: tools.disk)
    let whole = try FreshWholeDisk.plan(layout, request: wholeDisk, stubCheckedByJournal: true)
    guard
      try FreshWholeDisk.next(whole, now: layout, stubCheckedByJournal: true)
        == .laidOut
    else {
      throw refuse(
        "The disk stage isn’t finished; run aurora-fresh-install first. Nothing was changed.")
    }
    let container = try FreshStartupContainer.plan(whole, layout: layout, request: wholeDisk)
    let state = try FreshStartupContainer.classify(container, layout: layout)
    guard state.phase == 5, let group = state.groupUUID,
      let systemUUID = state.volumes["System"], let dataUUID = state.volumes["Data"],
      let prebootUUID = state.volumes["Preboot"], let recoveryUUID = state.volumes["Recovery"]
    else {
      throw refuse(
        "The startup container isn’t filled yet; run aurora-fresh-startup first. Nothing was changed."
      )
    }
    let parts = try FreshWholeDisk.verifyLaidOut(
      whole, after: layout, stubCheckedByJournal: true)
    guard let esp = parts[.esp] else {
      throw refuse("The disk stage didn’t make an EFI partition.")
    }
    return Identified(
      state: state, container: container, whole: whole, esp: esp, systemUUID: systemUUID,
      dataUUID: dataUUID, prebootUUID: prebootUUID, recoveryUUID: recoveryUUID,
      groupUUID: group)
  }

  /// Mounts System, Data, Preboot and the EFI partition read-write. The
  /// Recovery volume is written only by the payload stage (`writesRecovery`);
  /// the owner stages read it, and the paired recoveryOS they may run from
  /// keeps its own Recovery volume read-only.
  static func mountAll(
    disk: String, wholeDisk: FreshWholeDiskRequest, tools: FreshPayloadTools,
    writesRecovery: Bool = false
  ) throws
    -> (
      FreshPayloadMounts, FreshStartupContainerState, FreshStartupContainerPlan,
      FreshWholeDiskPlan
    )
  {
    let found = try identify(disk: disk, wholeDisk: wholeDisk, tools: tools)
    let group = found.groupUUID
    let system = try mount(
      found.systemUUID, expectedName: wholeDisk.label, expectedGroup: group, writable: true,
      tools: tools)
    let data = try mount(
      found.dataUUID, expectedName: wholeDisk.label + " - Data", expectedGroup: group,
      writable: true, tools: tools)
    let preboot = try mount(
      found.prebootUUID, expectedName: "Preboot", expectedGroup: nil, writable: true,
      tools: tools)
    let recovery = try mount(
      found.recoveryUUID, expectedName: "Recovery", expectedGroup: nil,
      writable: writesRecovery, tools: tools)
    let espRoot = try mountESP(found.esp, tools: tools)
    let mounts = FreshPayloadMounts(
      system: system, data: data, preboot: preboot, recovery: recovery, esp: espRoot,
      systemUUID: found.systemUUID, dataUUID: found.dataUUID, prebootUUID: found.prebootUUID,
      recoveryUUID: found.recoveryUUID, espUUID: found.esp.uuid, groupUUID: group,
      espIdentifier: found.esp.identifier)
    return (mounts, found.state, found.container, found.whole)
  }

  static func verifyStages(
    whole: FreshWholeDiskPlan, container: FreshStartupContainerPlan,
    state: FreshStartupContainerState, mounts: FreshPayloadMounts,
    request: FreshWholeDiskRequest, owner: uid_t,
    expectedPins: (boot: FreshPayloadImagePin, root: FreshPayloadImagePin)? = nil
  ) throws {
    let diskJournalURL = mounts.data.appendingPathComponent(
      FreshWholeDiskInstall.durableJournalPath)
    guard let diskBytes = FileManager.default.contents(atPath: diskJournalURL.path),
      let diskJournal = try? JSONDecoder().decode(
        FreshWholeDiskInstall.Journal.self, from: diskBytes),
      diskJournal.schema == 1, diskJournal.disk == whole.disk,
      diskJournal.rows == FreshWholeDiskInstall.rows(whole),
      diskJournal.created["stub"] == container.partition.uuid,
      ["esp", "boot", "root"].allSatisfy(diskJournal.written.contains),
      let bootPin = diskJournal.imagePins?["boot"],
      let rootPin = diskJournal.imagePins?["root"]
    else {
      throw refuse(
        "The disk stage’s journal on the startup container is missing or changed. Nothing was changed."
      )
    }
    if let expected = expectedPins {
      guard bootPin.size == expected.boot.size,
        bootPin.sha256 == expected.boot.sha256.lowercased(),
        rootPin.size == expected.root.size,
        rootPin.sha256 == expected.root.sha256.lowercased()
      else {
        throw refuse(
          "The payload’s boot or root image pins don’t match the disk stage’s journal. Nothing was changed."
        )
      }
    }
    let startupURL = mounts.data.appendingPathComponent(
      "Aurora/Recovery/State/fresh-startup.json")
    guard let startupBytes = FileManager.default.contents(atPath: startupURL.path),
      let startup = try? JSONDecoder().decode(FreshStartupJournal.self, from: startupBytes),
      startup.complete, startup.disk == whole.disk,
      startup.stubPartitionUUID == container.partition.uuid,
      startup.containerUUID == container.containerUUID, startup.label == request.label,
      startup.groupUUID == state.groupUUID, startup.volumes == state.volumes,
      let files = startup.files, let systemFiles = startup.systemFiles
    else {
      throw refuse(
        "The startup-container journal on the Data volume is missing or incomplete. Run aurora-fresh-startup first. Nothing was changed."
      )
    }
    let roots = ["System": mounts.system, "Preboot": mounts.preboot, "Recovery": mounts.recovery]
    do {
      try FreshStartupReceipts.verify(files, roots: roots, owner: owner, group: mounts.groupUUID)
      try FreshStartupReceipts.verify(
        systemFiles, roots: roots, owner: owner, group: mounts.groupUUID)
    } catch {
      throw refuse("The startup-container files no longer match their readback receipts.")
    }
  }

  // MARK: Journal

  private static func saveJournal(_ journal: FreshPayloadJournal, to url: URL) throws {
    try FreshWholeDiskInstall.writeDurable(
      JSONEncoder().encode(journal), to: url, label: "The payload journal")
  }

  private static func loadJournal(_ url: URL) throws -> FreshPayloadJournal? {
    guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
    guard let journal = try? JSONDecoder().decode(FreshPayloadJournal.self, from: data),
      journal.schema == 1
    else { throw refuse("The payload journal at \(url.path) is unreadable.") }
    return journal
  }

  // MARK: Install

  static func install(
    disk: String, request: FreshPayloadRequest, tools: FreshPayloadTools = FreshPayloadTools(),
    owner: uid_t = geteuid(), log: (String) -> Void = { _ in }
  ) throws -> FreshPayloadOutcome {
    let checked = try preflight(request)
    let (reader, read, directory, plan) = (
      checked.reader, checked.reader.reader, checked.directory, checked.plan
    )

    let (mounts, state, container, whole) = try mountAll(
      disk: disk, wholeDisk: request.wholeDisk, tools: tools, writesRecovery: true)
    return try install(
      disk: disk, request: request, tools: tools, owner: owner, log: log, reader: reader,
      read: read, directory: directory, plan: plan, mounts: mounts, state: state,
      container: container, whole: whole)
  }

  struct Preflight {
    let reader: FileReader
    let directory: RestoreImageDirectory
    let plan: FreshPayloadPlan
  }

  /// Checks the release payload and metadata against their pins, this Mac's
  /// board and firmware against the release's qualification, and every
  /// selected member, without mounting or writing anything.
  static func preflight(_ request: FreshPayloadRequest) throws -> Preflight {
    let metadataURL = request.metadata.source
    guard let metadataData = FileManager.default.contents(atPath: metadataURL) else {
      throw refuse("The release metadata at \(metadataURL) can’t be read.")
    }
    guard UInt64(metadataData.count) == request.metadata.size,
      RecoveryDigest.sha256(metadataData) == request.metadata.sha256.lowercased()
    else {
      throw refuse("The release metadata doesn’t match its pinned size and SHA-256.")
    }
    let reader = try FileReader(request.payload.source, expectedSize: request.payload.size)
    guard try reader.sha256() == request.payload.sha256.lowercased() else {
      throw refuse("The release payload doesn’t match its pinned SHA-256.")
    }
    let read = reader.reader
    let directory: RestoreImageDirectory
    do {
      directory = try RestoreImageDirectory.read(archiveSize: reader.size, read: read)
    } catch {
      throw refuse("The release payload isn’t a valid ZIP archive.")
    }
    let plan = try FreshPayloadPlan.make(
      request: request, payloadArchiveSize: reader.size, metadata: metadataData,
      directory: directory, read: read)
    try FreshPayloadPlan.verifyImages(request, directory: directory, read: read)
    return Preflight(reader: reader, directory: directory, plan: plan)
  }

  private static func install(
    disk: String, request: FreshPayloadRequest, tools: FreshPayloadTools, owner: uid_t,
    log: (String) -> Void, reader: FileReader, read: @escaping RestoreImageDirectory.Read,
    directory: RestoreImageDirectory, plan: FreshPayloadPlan, mounts: FreshPayloadMounts,
    state: FreshStartupContainerState, container: FreshStartupContainerPlan,
    whole: FreshWholeDiskPlan
  ) throws -> FreshPayloadOutcome {
    try verifyStages(
      whole: whole, container: container, state: state, mounts: mounts,
      request: request.wholeDisk, owner: owner,
      expectedPins: (boot: request.boot, root: request.root))
    let journalURL = mounts.data.appendingPathComponent(journalPath)
    if let saved = try loadJournal(journalURL) {
      guard saved.disk == disk, saved.label == request.wholeDisk.label,
        saved.planDigest == plan.planDigest
      else {
        throw refuse("The payload journal belongs to another installation or release.")
      }
    }
    try saveJournal(
      FreshPayloadJournal(
        disk: disk, label: request.wholeDisk.label, planDigest: plan.planDigest),
      to: journalURL)
    let systemWriter = try Writer(root: mounts.system, owner: owner)
    let espWriter = try Writer(root: mounts.esp, owner: owner, keepsOwnership: false)
    let entries = Dictionary(uniqueKeysWithValues: directory.entries.map { ($0.name, $0) })
    func bytes(_ member: String, maximum: Int = 64 << 20) throws -> Data {
      guard let entry = entries[member] else {
        throw refuse("The payload is missing \(member).")
      }
      return try FreshPayloadPlan.readMember(
        entry, directory: directory, read: read, maximum: maximum)
    }

    log("Writing \(plan.espFiles.count) ESP payload files.")
    var writtenESP = [String: Data]()
    for file in plan.espFiles {
      // Vendor firmware archives may exceed the default member limit.
      let data =
        file.path.hasPrefix("vendorfw/")
        ? try bytes(file.member, maximum: FreshPayloadPlan.vendorLimit(for: file.path))
        : try bytes(file.member)
      writtenESP[file.path] = data
      _ = try espWriter.write(file.path, data: data, mode: 0o644)
    }
    guard let stage2Data = writtenESP[plan.stage2Path] else {
      throw refuse("The payload is missing its Stage 2 boot software.")
    }
    let stage1Raw = try bytes(plan.stage1Member)
    let stage1Object = try bytes(plan.stage1MachOMember)
    let stage1Filled = try FreshStage1.fill(
      stage1Raw, uuid: mounts.espUUID.lowercased(), path: plan.stage2Path,
      windowMilliseconds: 0)
    let objectFilled: Data
    do {
      objectFilled = try MachOBootObject.fill(stage1Object, raw: stage1Raw, filled: stage1Filled)
    } catch {
      throw refuse("The payload’s Mach-O Stage 1 object doesn’t carry its Stage 1.")
    }
    let iconData = try bytes(plan.icon)
    _ = try systemWriter.write(".VolumeIcon.icns", data: iconData, mode: 0o644)
    log("Writing the signed Recovery app (\(plan.appFiles.count) files).")
    for file in plan.appFiles {
      let data = try bytes(file.member)
      let mode: mode_t = file.path == FreshPayloadPlan.recoveryExecutablePath ? 0o755 : 0o644
      _ = try systemWriter.write(
        FreshPayloadPlan.appBundleName + "/" + file.path, data: data, mode: mode)
    }
    let appURL = mounts.system.appendingPathComponent(
      FreshPayloadPlan.appBundleName, isDirectory: true)
    do {
      _ = try FreshWholeDiskInstall.run(
        tools.codesign, ["--verify", "--deep", "--strict", appURL.path])
    } catch {
      throw refuse("The payload’s Recovery app signature doesn’t verify.")
    }
    _ = try systemWriter.write(
      "Finish Installation.app/Contents/Resources/boot.bin", data: stage1Filled, mode: 0o644)
    _ = try systemWriter.write(
      "Finish Installation.app/Contents/Resources/boot.macho", data: objectFilled, mode: 0o644)
    let launcher = try systemWriter.verify(
      "Finish Installation.app/Contents/Resources/step2.sh")
    guard launcher.bytes > 0,
      let launcherData = FileManager.default.contents(
        atPath: mounts.system.appendingPathComponent(
          "Finish Installation.app/Contents/Resources/step2.sh"
        ).path),
      String(decoding: launcherData, as: UTF8.self).contains(
        FreshPayloadPlan.appBundleName + "/" + FreshPayloadPlan.recoveryExecutablePath),
      try systemWriter.verify(".IAPhysicalMedia").bytes > 0
    else {
      throw refuse("The startup container’s Recovery launcher or media marker is missing.")
    }

    var payloadFiles = [String: Data]()
    payloadFiles["raw/aura-raw.bin"] = stage1Filled
    payloadFiles["raw/boot.bin"] = stage2Data
    payloadFiles["macho/aura-boot.macho"] = objectFilled
    if let secure = plan.secureStage1Member {
      payloadFiles["macho/aura-secure-boot.macho"] = try bytes(secure)
    }
    for vendor in plan.vendorFiles {
      let data: Data
      if let vendorDir = request.vendorFirmwareDirectory {
        let relative = String(vendor.path.dropFirst("vendorfw/".count))
        guard
          let loaded = try FreshPayloadPlan.readVendorFile(
            relative: relative, in: vendorDir,
            maximum: FreshPayloadPlan.vendorLimit(for: vendor.path), required: true),
          loaded.data.count == vendor.size,
          RecoveryDigest.sha256(loaded.data) == vendor.sha256
        else {
          throw refuse("The vendor firmware file \(vendor.path) changed during installation.")
        }
        data = loaded.data
        _ = try espWriter.write(vendor.path, data: data, mode: 0o644)
      } else if let member = vendor.member {
        data = try bytes(member, maximum: FreshPayloadPlan.vendorLimit(for: vendor.path))
      } else {
        throw refuse("The vendor firmware source for \(vendor.path) is missing.")
      }
      payloadFiles[vendor.path] = data
    }
    let installDataPrefix = "Aurora/Recovery/InstallData/"
    log("Writing Recovery InstallData (\(payloadFiles.count) payload files).")
    for name in payloadFiles.keys.sorted() {
      _ = try systemWriter.write(
        installDataPrefix + "AuraPayloads/" + name, data: payloadFiles[name]!, mode: 0o600)
    }
    var manifestFiles = [String: [String: Any]]()
    for name in payloadFiles.keys.sorted() {
      let identity = try systemWriter.verify(installDataPrefix + "AuraPayloads/" + name)
      manifestFiles[name] = ["bytes": identity.bytes, "sha256": identity.sha256]
    }
    var manifest: [String: Any] = [
      "schema": 2, "defaultMode": plan.bootMode,
      "modes": [plan.bootMode: ["espPath": plan.stage2Path]],
      "vendorFirmware": payloadFiles.keys.filter { $0.hasPrefix("vendorfw/") }.sorted(),
      "files": manifestFiles,
    ]
    if !plan.template.executeWindow { manifest["nestedVirtualization"] = false }
    try writeJSON(
      manifest, to: installDataPrefix + "AuraPayloads/manifest.json", writer: systemWriter)
    let config: [String: Any] = [
      "schema": 2, "volumeName": request.wholeDisk.label,
      "systemUUID": mounts.systemUUID.uppercased(),
      "groupUUID": mounts.groupUUID.uppercased(),
      "prebootUUID": mounts.prebootUUID.uppercased(),
      "espUUID": mounts.espUUID.uppercased(), "bootMode": plan.bootMode,
      "stage2Path": plan.stage2Path, "bootstrap": NSNull(),
      "allowCustomBootArguments": request.allowCustomBootArguments,
    ]
    try writeJSON(config, to: installDataPrefix + "install-config.json", writer: systemWriter)
    try saveJournal(
      FreshPayloadJournal(
        disk: disk, label: request.wholeDisk.label, planDigest: plan.planDigest, complete: true),
      to: journalURL)
    log("Payload installed: \(plan.espFiles.count) ESP files, \(plan.appFiles.count) app files.")
    return FreshPayloadOutcome(
      planDigest: plan.planDigest, espFiles: plan.espFiles.count,
      recoveryAppFiles: plan.appFiles.count, vendorFiles: plan.vendorFiles.count)
  }

  private static func writeJSON(
    _ object: [String: Any], to path: String, writer: Writer
  ) throws {
    guard JSONSerialization.isValidJSONObject(object) else {
      throw refuse("The Recovery configuration isn’t valid JSON.")
    }
    let data: Data
    do {
      data = try JSONSerialization.data(
        withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    } catch {
      throw refuse("The Recovery configuration couldn’t be encoded.")
    }
    _ = try writer.write(path, data: data, mode: 0o600)
  }
}
