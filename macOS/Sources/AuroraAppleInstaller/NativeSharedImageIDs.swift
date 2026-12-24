#if os(macOS)
  import AuroraFirmware
  import Darwin
  import Foundation

  /// The ID a filesystem gives itself, read from its first bytes as blkid
  /// reads it: a FAT volume serial, an ext2/3/4 UUID, or a Btrfs filesystem
  /// UUID together with this device's own UUID (blkid's UUID_SUB).
  enum NativeFilesystemIdentity: Equatable, Sendable {
    case fat(serial: UInt32)
    case ext(uuid: String)
    case btrfs(fsid: String, device: String)

    /// Enough of a partition or image for all three: the Btrfs primary
    /// superblock ends at 68 KiB.
    static let headBytes = 0x11000

    init?(head: Data) {
      let bytes = [UInt8](head)
      let superblock = Int(NativeBtrfsSuperblock.primaryOffset)
      let superblockEnd = superblock + NativeBtrfsSuperblock.superblockBytes
      if bytes.count >= superblockEnd,
        let btrfs = NativeBtrfsSuperblock(superblock: Data(bytes[superblock..<superblockEnd])),
        let device = btrfs.deviceUUID
      {
        self = .btrfs(fsid: btrfs.fsid, device: device)
      } else if bytes.count >= 0x478, bytes[0x438] == 0x53, bytes[0x439] == 0xEF {
        self = .ext(uuid: NativeBtrfsSuperblock.uuid(bytes, at: 0x468))
      } else if let serial = Self.fatSerial(bytes) {
        self = .fat(serial: serial)
      } else {
        return nil
      }
    }

    /// The 128-bit UUID that /dev/disk/by-uuid names, if the filesystem has one.
    var uuid: String? {
      switch self {
      case .fat: nil
      case .ext(let uuid): uuid
      case .btrfs(let fsid, _): fsid
      }
    }

    /// The IDs as blkid prints them.
    var shown: String {
      switch self {
      case .fat(let serial): String(format: "%04X-%04X", serial >> 16, serial & 0xFFFF)
      case .ext(let uuid): uuid.lowercased()
      case .btrfs(let fsid, let device): "\(fsid.lowercased()) (UUID_SUB \(device.lowercased()))"
      }
    }

    /// The serial of a FAT12, FAT16 or FAT32 boot sector with an extended
    /// boot signature.
    static func fatSerial(_ bytes: [UInt8]) -> UInt32? {
      guard bytes.count >= 512, [0xEB, 0xE9].contains(bytes[0]), bytes[510] == 0x55,
        bytes[511] == 0xAA
      else { return nil }
      func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
      let cluster = Int(bytes[0x0D])
      guard [512, 1024, 2048, 4096].contains(u16(0x0B)), cluster > 0,
        cluster & (cluster - 1) == 0, u16(0x0E) > 0, (1...2).contains(Int(bytes[0x10]))
      else { return nil }
      // FAT32 has no 16-bit FAT size, and its extended fields sit further on.
      let extended = u16(0x16) == 0 ? 0x42 : 0x26
      guard [0x28, 0x29].contains(bytes[extended]) else { return nil }
      return (0..<4).reduce(UInt32(0)) { value, index in
        value | UInt32(bytes[extended + 1 + index]) << (8 * index)
      }
    }
  }

  /// The disk still holds partitions of an earlier installation of the same
  /// payload build, with the IDs this installation would also get. Two copies
  /// make /dev/disk/by-uuid name either one, so first boot could read the
  /// other installation's Boot or encrypt its root. Nothing was changed.
  struct NativeSharedImageIDRefusal: Error, Equatable, Sendable, CustomStringConvertible {
    enum Role: String, Sendable {
      case efi = "EFI"
      case boot = "Boot"
      case root = "Root"
    }

    struct Match: Equatable, Sendable {
      let identifier: String
      let bytes: UInt64
      let role: Role
      let id: String
    }

    let matches: [Match]

    /// One printable ASCII line within a notice's 200 characters. Partitions
    /// that don't fit are counted instead of named.
    var summary: String {
      let lead = "This disk still holds an earlier install of this release: "
      let tail = ". Start that one once, or choose another version."
      let named = matches.map {
        "\($0.identifier) (\($0.role.rawValue) ID, \(RemovalText.size($0.bytes)))"
      }
      for count in stride(from: named.count, to: 0, by: -1) {
        let rest = named.count - count
        let text =
          lead + named.prefix(count).joined(separator: ", ")
          + (rest == 0 ? "" : " and \(rest) more") + tail
        if text.count <= EngineFailureNotice.maximumSummaryCharacters { return text }
      }
      return lead + "\(named.count) partitions" + tail
    }

    /// Every ID in full, for the technical details.
    var description: String {
      "Partitions outside the approved space carry this release's IDs: "
        + matches.map { "\($0.identifier) \($0.role.rawValue) ID \($0.id)" }
        .joined(separator: "; ")
    }
  }

  /// Refuses a fresh installation before its first disk change when a
  /// partition already carries this payload's IDs. Each payload build has
  /// fixed IDs: the ESP's FAT serial is the metadata's `volume_id`, and
  /// boot.img and root.img are written as they are. Unlike the initrd, a fresh
  /// install has no existing Btrfs members outside its approved space.
  enum NativeSharedImageIDs {
    struct Payload: Equatable, Sendable {
      var esp: UInt32?
      var boot: NativeFilesystemIdentity?
      var root: NativeFilesystemIdentity?
    }

    /// Live check for an approved fresh-installation package.
    static func check(
      _ package: ImportedEngineHandoffPackage, owner: uid_t = 0,
      disks: NativeAPFSPlatform = .live,
      identity: (RemovalPartition) -> NativeFilesystemIdentity? = NativeSharedImageIDs.liveIdentity
    ) async throws {
      guard package.installationIntent == .fresh else { return }
      let approved = try EngineHandoffPackageImporter().executionPlan(package, owner: owner)
      let tree = try NativeHandoffFileTree(package.packageURL, protected: true, owner: owner)
      let metadata = try tree.read(package.metadataURL.lastPathComponent, maximum: 65_536)
      guard SHA256Digest(hashing: metadata).rawValue == approved.metadataDigest else {
        throw NativeOSPartitionError.invalidMetadata
      }
      let archive = try await IPSWArchive.open(
        NativePayloadRangeReader(package.payloadURL, owner: owner))
      let payload = try await Self.payload(metadata: metadata, archive: archive)
      let snapshot = try disks.snapshot()
      guard snapshot.disk == approved.storeIdentifier else {
        throw NativeOSPartitionError.changedLayout
      }
      let end = try NativeInspectionMath.add(approved.offsetBytes, approved.lengthBytes)
      try refuse(
        payload, partitions: snapshot.partitions, skipping: approved.offsetBytes..<end,
        identity: identity)
    }

    /// Pre-disk-change check when the payload archive is still downloading:
    /// checks the ESP FAT serial from `metadata.json` against existing
    /// partitions outside the approved space. Once the payload is staged,
    /// `check(_:)` re-runs with the full Boot and Root image UUIDs as well.
    static func checkMetadataESP(
      _ package: ImportedEngineHandoffPackage, owner: uid_t = 0,
      disks: NativeAPFSPlatform = .live,
      identity: (RemovalPartition) -> NativeFilesystemIdentity? = NativeSharedImageIDs.liveIdentity
    ) throws {
      guard package.installationIntent == .fresh else { return }
      let approved = try EngineHandoffPackageImporter().executionPlan(package, owner: owner)
      let tree = try NativeHandoffFileTree(package.packageURL, protected: true, owner: owner)
      let metadata = try tree.read(package.metadataURL.lastPathComponent, maximum: 65_536)
      guard SHA256Digest(hashing: metadata).rawValue == approved.metadataDigest else {
        throw NativeOSPartitionError.invalidMetadata
      }
      guard let serial = try espSerial(from: metadata) else { return }
      let snapshot = try disks.snapshot()
      guard snapshot.disk == approved.storeIdentifier else {
        throw NativeOSPartitionError.changedLayout
      }
      let end = try NativeInspectionMath.add(approved.offsetBytes, approved.lengthBytes)
      try refuse(
        Payload(esp: serial, boot: nil, root: nil),
        partitions: snapshot.partitions, skipping: approved.offsetBytes..<end,
        identity: identity)
    }

    /// The full check before the first disk change, while the payload is still
    /// on the server: reads only its directory and the first bytes of Boot and
    /// Root. Those bytes aren't verified yet, so they can only refuse. When
    /// they can't be read, the installation goes on and `check(_:)` decides
    /// once the download is verified.
    static func checkRemote(
      _ package: ImportedEngineHandoffPackage, owner: uid_t = 0,
      disks: NativeAPFSPlatform = .live, timeout: Duration = .seconds(30),
      fetch: @escaping NativeRemotePayloadReader.Fetch = NativeRemotePayloadReader.live,
      identity: (RemovalPartition) -> NativeFilesystemIdentity? = NativeSharedImageIDs.liveIdentity
    ) async throws {
      guard package.installationIntent == .fresh, let artifact = package.deferredPayload else {
        return
      }
      let approved = try EngineHandoffPackageImporter().executionPlan(package, owner: owner)
      let tree = try NativeHandoffFileTree(package.packageURL, protected: true, owner: owner)
      let metadata = try tree.read(package.metadataURL.lastPathComponent, maximum: 65_536)
      guard SHA256Digest(hashing: metadata).rawValue == approved.metadataDigest else {
        throw NativeOSPartitionError.invalidMetadata
      }
      let payload: Payload
      do {
        payload = try await withThrowingTaskGroup(of: Payload.self) { group in
          group.addTask {
            let archive = try await IPSWArchive.open(
              NativeWindowedRangeReader(try NativeRemotePayloadReader(artifact, fetch: fetch)))
            return try await Self.payload(metadata: metadata, archive: archive)
          }
          group.addTask {
            try await Task.sleep(for: timeout)
            throw URLError(.timedOut)
          }
          defer { group.cancelAll() }
          return try await group.next()!
        }
      } catch {
        try Task.checkCancellation()
        InstallerLog.record(
          .progress,
          "Couldn’t compare this release’s IDs before the download (\(error)); they are compared after it"
        )
        return
      }
      let snapshot = try disks.snapshot()
      guard snapshot.disk == approved.storeIdentifier else {
        throw NativeOSPartitionError.changedLayout
      }
      let end = try NativeInspectionMath.add(approved.offsetBytes, approved.lengthBytes)
      try refuse(
        payload, partitions: snapshot.partitions, skipping: approved.offsetBytes..<end,
        identity: identity)
    }

    static func espSerial(from metadata: Data) throws -> UInt32? {
      let template = try NativePayloadPreflight.target(metadata)
      guard let partitions = template["partitions"] as? [[String: Any]], let esp = partitions.first
      else { throw NativeOSPartitionError.invalidMetadata }
      guard let value = esp["volume_id"] else { return nil }
      guard let text = value as? String,
        let parsed = NativeFATBootSectors.serial(volumeID: text)
      else { throw NativeOSPartitionError.invalidMetadata }
      return parsed
    }

    /// The IDs this payload's partitions get when installed.
    static func payload(metadata: Data, archive: IPSWArchive) async throws -> Payload {
      let serial = try espSerial(from: metadata)
      var images = [NativeFilesystemIdentity?]()
      for name in ["boot.img", "root.img"] {
        let found = archive.members.filter { $0.name == name && !$0.isDirectory }
        guard found.count == 1 else { throw NativeRawImageError.invalidImage }
        let head = try await archive.readPrefix(
          found[0], maximumBytes: NativeFilesystemIdentity.headBytes)
        images.append(NativeFilesystemIdentity(head: head))
      }
      return Payload(esp: serial, boot: images[0], root: images[1])
    }

    /// Throws when a partition outside `skipping` carries one of the
    /// payload's IDs:
    /// - a FAT filesystem with the ESP's serial;
    /// - any filesystem with Boot's or Root's UUID.
    /// Moving a Btrfs root with `aurora-whole-disk claim` changes its device
    /// UUID but keeps the filesystem UUID used by /dev/disk/by-uuid.
    /// Partitions inside `skipping` are this job's own, made by an earlier
    /// run that a retry continues. macOS containers are never read.
    static func refuse(
      _ payload: Payload, partitions: [RemovalPartition], skipping: Range<UInt64>,
      identity: (RemovalPartition) -> NativeFilesystemIdentity?
    ) throws {
      var matches = [NativeSharedImageIDRefusal.Match]()
      for partition in partitions.sorted(by: { $0.offset < $1.offset })
      where !partition.type.hasPrefix("Apple_")
        && (partition.end <= skipping.lowerBound || partition.offset >= skipping.upperBound)
      {
        guard let found = identity(partition) else { continue }
        let role: NativeSharedImageIDRefusal.Role
        if case .fat(let serial) = found, serial == payload.esp {
          role = .efi
        } else if let uuid = found.uuid, uuid == payload.boot?.uuid {
          role = .boot
        } else if let uuid = found.uuid, uuid == payload.root?.uuid {
          role = .root
        } else {
          continue
        }
        matches.append(
          .init(
            identifier: partition.identifier, bytes: partition.size, role: role, id: found.shown))
      }
      guard matches.isEmpty else { throw NativeSharedImageIDRefusal(matches: matches) }
    }

    /// Reads a partition's first bytes through its raw device, read-only. A
    /// partition that can't be read has no ID to compare.
    static func liveIdentity(_ partition: RemovalPartition) -> NativeFilesystemIdentity? {
      guard
        let opened = try? NativeRawImagePlatform.openPartition(partition, flags: O_RDONLY)
      else { return nil }
      defer { close(opened.descriptor) }
      let wanted = min(UInt64(NativeFilesystemIdentity.headBytes), partition.size)
      let count = Int(wanted - wanted % UInt64(opened.blockSize))
      guard count > 0 else { return nil }
      var bytes = [UInt8](repeating: 0, count: count)
      var done = 0
      while done < count {
        let got = bytes.withUnsafeMutableBytes {
          pread(opened.descriptor, $0.baseAddress! + done, count - done, off_t(done))
        }
        if got < 0, errno == EINTR { continue }
        guard got > 0 else { return nil }
        done += got
      }
      return NativeFilesystemIdentity(head: Data(bytes))
    }
  }
#endif
