#if os(macOS)
  import AuroraFirmware
  import Foundation
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  /// A release installed twice on one disk gives two partitions each of its
  /// IDs. The installer refuses before its first disk change.
  final class NativeSharedImageIDTests: XCTestCase, @unchecked Sendable {
    // The Omarchy alpha.3 payload's ESP serial; the UUIDs are made up.
    static let espSerial: UInt32 = 0xF4E4_C475
    static let bootUUID = UUID(uuidString: "428E9864-0D1A-4B7C-9E2F-3A5B6C7D8E01")!
    static let rootFSID = UUID(uuidString: "DE2F9A97-5C3B-4A21-8F6E-1D2C3B4A5F02")!
    static let rootDevice = UUID(uuidString: "7A1B2C3D-4E5F-4061-8273-94A5B6C7D803")!
    static let otherUUID = UUID(uuidString: "11111111-2222-4333-8444-555555555504")!

    // MARK: Synthetic filesystem heads

    private static func bytes(of uuid: UUID) -> [UInt8] {
      withUnsafeBytes(of: uuid.uuid) { Array($0) }
    }

    private static func put(_ value: UInt64, _ count: Int, into bytes: inout [UInt8], at: Int) {
      for index in 0..<count {
        bytes[at + index] = UInt8(truncatingIfNeeded: value >> (8 * index))
      }
    }

    /// The first 68 KiB of a FAT32 volume, as `newfs_msdos -F 32 -I` lays it out.
    static func fat32(serial: UInt32) -> Data {
      var bytes = [UInt8](repeating: 0, count: NativeFilesystemIdentity.headBytes)
      bytes[0] = 0xEB
      bytes[1] = 0x58
      bytes[2] = 0x90
      put(512, 2, into: &bytes, at: 0x0B)
      bytes[0x0D] = 8
      put(32, 2, into: &bytes, at: 0x0E)
      bytes[0x10] = 2
      bytes[0x15] = 0xF8
      put(1_024_000, 4, into: &bytes, at: 0x20)
      put(1_000, 4, into: &bytes, at: 0x24)
      put(2, 4, into: &bytes, at: 0x2C)
      bytes[0x42] = 0x29
      put(UInt64(serial), 4, into: &bytes, at: 0x43)
      bytes.replaceSubrange(0x52..<0x5A, with: Array("FAT32   ".utf8))
      bytes[510] = 0x55
      bytes[511] = 0xAA
      return Data(bytes)
    }

    /// A FAT16 boot sector keeps its serial at 0x27.
    static func fat16(serial: UInt32) -> Data {
      var bytes = [UInt8](repeating: 0, count: 4096)
      bytes[0] = 0xEB
      put(512, 2, into: &bytes, at: 0x0B)
      bytes[0x0D] = 4
      put(4, 2, into: &bytes, at: 0x0E)
      bytes[0x10] = 2
      put(512, 2, into: &bytes, at: 0x11)
      put(200, 2, into: &bytes, at: 0x16)
      bytes[0x26] = 0x29
      put(UInt64(serial), 4, into: &bytes, at: 0x27)
      bytes[510] = 0x55
      bytes[511] = 0xAA
      return Data(bytes)
    }

    static func ext4(uuid: UUID) -> Data {
      var bytes = [UInt8](repeating: 0, count: NativeFilesystemIdentity.headBytes)
      bytes[0x438] = 0x53
      bytes[0x439] = 0xEF
      bytes.replaceSubrange(0x468..<0x478, with: Self.bytes(of: uuid))
      return Data(bytes)
    }

    /// Zeros, then a primary Btrfs superblock at 64 KiB with a valid CRC32C.
    static func btrfs(fsid: UUID, device: UUID, devices: UInt64 = 1) -> Data {
      var block = [UInt8](repeating: 0, count: NativeBtrfsSuperblock.superblockBytes)
      block.replaceSubrange(0x20..<0x30, with: bytes(of: fsid))
      put(NativeBtrfsSuperblock.primaryOffset, 8, into: &block, at: 0x30)
      block.replaceSubrange(0x40..<0x48, with: NativeBtrfsSuperblock.magicBytes)
      put(devices, 8, into: &block, at: 0x88)
      put(4096, 4, into: &block, at: 0x90)
      put(16_384, 4, into: &block, at: 0x94)
      put(1, 8, into: &block, at: 0xC9)
      block.replaceSubrange(0x10B..<0x11B, with: bytes(of: device))
      block.replaceSubrange(0x11B..<0x12B, with: bytes(of: fsid))
      put(UInt64(NativeBtrfsSuperblock.crc32c(block[0x20...])), 4, into: &block, at: 0)
      return Data(repeating: 0, count: Int(NativeBtrfsSuperblock.primaryOffset)) + Data(block)
    }

    // MARK: Disk

    static let payload = NativeSharedImageIDs.Payload(
      esp: espSerial, boot: .ext(uuid: bootUUID.uuidString),
      root: .btrfs(fsid: rootFSID.uuidString, device: rootDevice.uuidString))

    private static func part(_ index: Int, _ type: String, _ offset: UInt64, _ size: UInt64)
      -> RemovalPartition
    {
      RemovalPartition(
        identifier: "disk0s\(index)",
        uuid: String(format: "00000000-0000-4000-8000-%012d", index), type: type,
        offset: offset, size: size, name: "")
    }

    /// macOS, an earlier installation (stub, ESP, Boot, Root), the space
    /// approved for this one, and Apple's Recovery.
    static let disk = [
      part(1, "Apple_APFS_ISC", 24_576, 524_288_000),
      part(2, "Apple_APFS", 1_000_000_000, 300_000_000_000),
      part(3, "Apple_APFS", 301_000_000_000, 2_500_000_000),
      part(4, "EFI", 303_500_000_000, 524_288_000),
      part(5, "Linux Filesystem", 304_100_000_000, 2_147_483_648),
      part(6, "Linux Filesystem", 306_300_000_000, 120_000_000_000),
      part(7, "Apple_APFS_Recovery", 494_000_000_000, 5_400_000_000),
    ]
    static let approved: Range<UInt64> = 430_000_000_000..<490_000_000_000

    /// Runs the check with each partition's head; records what was read.
    private func refuse(
      _ heads: [String: Data], partitions: [RemovalPartition] = NativeSharedImageIDTests.disk
    ) throws -> [String] {
      var read = [String]()
      try NativeSharedImageIDs.refuse(
        Self.payload, partitions: partitions, skipping: Self.approved
      ) { partition in
        read.append(partition.identifier)
        return heads[partition.identifier].flatMap(NativeFilesystemIdentity.init(head:))
      }
      return read
    }

    private func refusal(
      _ heads: [String: Data], partitions: [RemovalPartition] = NativeSharedImageIDTests.disk
    ) throws -> NativeSharedImageIDRefusal {
      var caught: NativeSharedImageIDRefusal?
      do {
        _ = try refuse(heads, partitions: partitions)
      } catch let refusal as NativeSharedImageIDRefusal {
        caught = refusal
      }
      return try XCTUnwrap(caught, "Expected a refusal")
    }

    private func assertRefused(
      _ heads: [String: Data], _ expected: [NativeSharedImageIDRefusal.Match],
      file: StaticString = #filePath, line: UInt = #line
    ) {
      XCTAssertThrowsError(try refuse(heads), file: file, line: line) { error in
        XCTAssertEqual(
          error as? NativeSharedImageIDRefusal,
          NativeSharedImageIDRefusal(matches: expected), file: file, line: line)
      }
    }

    // MARK: Tests

    func testFilesystemHeadsGiveTheIDsBlkidReports() throws {
      XCTAssertEqual(
        NativeFilesystemIdentity(head: Self.fat32(serial: Self.espSerial)),
        .fat(serial: Self.espSerial))
      XCTAssertEqual(
        NativeFilesystemIdentity(head: Self.fat32(serial: Self.espSerial))?.shown,
        "F4E4-C475")
      XCTAssertEqual(
        NativeFilesystemIdentity(head: Self.fat16(serial: 0x1234_ABCD)), .fat(serial: 0x1234_ABCD))
      let ext = try XCTUnwrap(NativeFilesystemIdentity(head: Self.ext4(uuid: Self.bootUUID)))
      XCTAssertEqual(ext, .ext(uuid: Self.bootUUID.uuidString))
      XCTAssertEqual(ext.shown, "428e9864-0d1a-4b7c-9e2f-3a5b6c7d8e01")
      let btrfs = try XCTUnwrap(
        NativeFilesystemIdentity(head: Self.btrfs(fsid: Self.rootFSID, device: Self.rootDevice)))
      XCTAssertEqual(
        btrfs, .btrfs(fsid: Self.rootFSID.uuidString, device: Self.rootDevice.uuidString))
      XCTAssertEqual(btrfs.uuid, Self.rootFSID.uuidString)
      // Nothing recognisable, or a Btrfs superblock whose checksum fails.
      XCTAssertNil(NativeFilesystemIdentity(head: Data(count: NativeFilesystemIdentity.headBytes)))
      var corrupt = Self.btrfs(fsid: Self.rootFSID, device: Self.rootDevice)
      corrupt[0x10000 + 0x30B] ^= 0xFF
      XCTAssertNil(NativeFilesystemIdentity(head: corrupt))
    }

    func testADiskWithoutThisReleasesIDsProceedsAndMacOSIsNeverRead() throws {
      let read = try refuse([
        "disk0s4": Self.fat32(serial: 0x0BAD_F00D),
        "disk0s5": Self.ext4(uuid: Self.otherUUID),
        "disk0s6": Self.btrfs(fsid: Self.otherUUID, device: Self.rootDevice),
      ])
      XCTAssertEqual(read, ["disk0s4", "disk0s5", "disk0s6"])
    }

    func testAnEFIPartitionWithThePayloadsSerialIsRefused() {
      assertRefused(
        ["disk0s4": Self.fat32(serial: Self.espSerial)],
        [.init(identifier: "disk0s4", bytes: 524_288_000, role: .efi, id: "F4E4-C475")])
    }

    func testABootPartitionWithThePayloadsUUIDIsRefused() {
      assertRefused(
        ["disk0s5": Self.ext4(uuid: Self.bootUUID)],
        [
          .init(
            identifier: "disk0s5", bytes: 2_147_483_648, role: .boot,
            id: "428e9864-0d1a-4b7c-9e2f-3a5b6c7d8e01")
        ])
    }

    func testACopiedRootWithThePayloadsFSIDAndDeviceUUIDIsRefused() {
      assertRefused(
        ["disk0s6": Self.btrfs(fsid: Self.rootFSID, device: Self.rootDevice)],
        [
          .init(
            identifier: "disk0s6", bytes: 120_000_000_000, role: .root,
            id: "de2f9a97-5c3b-4a21-8f6e-1d2c3b4a5f02"
              + " (UUID_SUB 7a1b2c3d-4e5f-4061-8273-94a5b6c7d803)")
        ])
    }

    func testAMovedRootOrRemainingMemberIsRefusedEvenWithANewDeviceUUID() {
      // A claim can leave just the new device or both members of the root.
      for devices: UInt64 in [1, 2] {
        assertRefused(
          ["disk0s6": Self.btrfs(fsid: Self.rootFSID, device: Self.otherUUID, devices: devices)],
          [
            .init(
              identifier: "disk0s6", bytes: 120_000_000_000, role: .root,
              id: "de2f9a97-5c3b-4a21-8f6e-1d2c3b4a5f02"
                + " (UUID_SUB 11111111-2222-4333-8444-555555555504)")
          ])
      }
    }

    func testAnUnrelatedFATPartitionDoesNotMatchAMissingRootUUID() {
      var payload = Self.payload
      payload.root = nil
      XCTAssertNoThrow(
        try NativeSharedImageIDs.refuse(
          payload, partitions: Self.disk, skipping: Self.approved
        ) { $0.identifier == "disk0s4" ? .fat(serial: 0x0BAD_F00D) : nil })
    }

    func testAnExt4RootCopyIsRefused() {
      var payload = Self.payload
      payload.root = .ext(uuid: Self.rootFSID.uuidString)
      XCTAssertThrowsError(
        try NativeSharedImageIDs.refuse(
          payload, partitions: Self.disk, skipping: Self.approved
        ) { $0.identifier == "disk0s6" ? .ext(uuid: Self.rootFSID.uuidString) : nil }
      ) { error in
        XCTAssertEqual((error as? NativeSharedImageIDRefusal)?.matches.map(\.role), [.root])
      }
    }

    func testAWholeEarlierInstallationIsNamedInOneLine() throws {
      let refusal = try refusal([
        "disk0s4": Self.fat32(serial: Self.espSerial),
        "disk0s5": Self.ext4(uuid: Self.bootUUID),
        "disk0s6": Self.btrfs(fsid: Self.rootFSID, device: Self.rootDevice),
      ])
      XCTAssertEqual(refusal.matches.map(\.role), [.efi, .boot, .root])
      XCTAssertEqual(
        refusal.summary,
        "This disk still holds an earlier install of this release: disk0s4 (EFI ID, 524.3 MB), "
          + "disk0s5 (Boot ID, 2.1 GB), disk0s6 (Root ID, 120.0 GB). "
          + "Start that one once, or choose another version.")
      XCTAssertEqual(
        EngineFailureNotice(
          reason: .earlierInstallationPresent, exitStatus: 1, diskUnchanged: true,
          summary: refusal.summary
        ).summary, refusal.summary)
      // The details keep every ID in full.
      XCTAssertTrue(refusal.description.contains("disk0s4 EFI ID F4E4-C475"))
      XCTAssertTrue(
        refusal.description.contains("disk0s5 Boot ID 428e9864-0d1a-4b7c-9e2f-3a5b6c7d8e01"))
      XCTAssertTrue(
        refusal.description.contains(
          "disk0s6 Root ID de2f9a97-5c3b-4a21-8f6e-1d2c3b4a5f02 "
            + "(UUID_SUB 7a1b2c3d-4e5f-4061-8273-94a5b6c7d803)"))
    }

    func testThisJobsOwnPartitionsInTheApprovedSpaceAreNotCompared() throws {
      // A retry after the first run made its partitions: they carry the IDs.
      let own = [
        Self.part(8, "Apple_APFS", 430_000_000_000, 2_500_000_000),
        Self.part(9, "EFI", 432_500_000_000, 524_288_000),
        Self.part(10, "Linux Filesystem", 433_100_000_000, 2_147_483_648),
        Self.part(11, "Linux Filesystem", 435_300_000_000, 54_700_000_000),
      ]
      let read = try refuse(
        [
          "disk0s9": Self.fat32(serial: Self.espSerial),
          "disk0s10": Self.ext4(uuid: Self.bootUUID),
          "disk0s11": Self.btrfs(fsid: Self.rootFSID, device: Self.rootDevice),
        ], partitions: Self.disk + own)
      XCTAssertEqual(read, ["disk0s4", "disk0s5", "disk0s6"])
    }

    func testManyCopiesStayWithinTheNoticeLimit() throws {
      var partitions = [RemovalPartition]()
      var heads = [String: Data]()
      for index in 0..<8 {
        let part = Self.part(
          20 + index, "Linux Filesystem", 500_000_000_000 + UInt64(index) * 3_000_000_000,
          2_147_483_648)
        partitions.append(part)
        heads[part.identifier] = Self.ext4(uuid: Self.bootUUID)
      }
      let summary = try refusal(heads, partitions: partitions).summary
      XCTAssertLessThanOrEqual(summary.count, EngineFailureNotice.maximumSummaryCharacters)
      XCTAssertTrue(summary.hasPrefix("This disk still holds an earlier install"), summary)
      XCTAssertTrue(summary.contains("disk0s20 (Boot ID, 2.1 GB)"), summary)
      XCTAssertTrue(
        summary.contains(" more. Start that one once, or choose another version."), summary)
      XCTAssertTrue(summary.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value < 0x7F })
    }

    // MARK: Payload

    /// A stored ZIP, as a payload holds its images.
    static func storedZIP(_ members: [(name: String, data: Data)]) -> Data {
      func crc32(_ data: Data) -> UInt64 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
          crc ^= UInt32(byte)
          for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return UInt64(~crc)
      }
      func le(_ value: UInt64, _ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
      }
      var body = [UInt8]()
      var central = [UInt8]()
      for member in members {
        let name = Array(member.name.utf8)
        let crc = crc32(member.data)
        let size = UInt64(member.data.count)
        let offset = UInt64(body.count)
        body += [0x50, 0x4B, 0x03, 0x04] + le(20, 2) + le(0, 2) + le(0, 2) + le(0, 4)
        body += le(crc, 4) + le(size, 4) + le(size, 4) + le(UInt64(name.count), 2) + le(0, 2)
        body += name + [UInt8](member.data)
        central += [0x50, 0x4B, 0x01, 0x02] + le(20, 2) + le(20, 2) + le(0, 2) + le(0, 2)
        central += le(0, 4) + le(crc, 4) + le(size, 4) + le(size, 4)
        central += le(UInt64(name.count), 2) + le(0, 2) + le(0, 2) + le(0, 2) + le(0, 2)
        central += le(0, 4) + le(offset, 4) + name
      }
      let count = UInt64(members.count)
      var end: [UInt8] = [0x50, 0x4B, 0x05, 0x06] + le(0, 2) + le(0, 2) + le(count, 2)
      end += le(count, 2) + le(UInt64(central.count), 4) + le(UInt64(body.count), 4) + le(0, 2)
      return Data(body + central + end)
    }

    static func metadata(volumeID: Any?) throws -> Data {
      var esp: [String: Any] = ["name": "EFI", "type": "EFI", "size": "512MB", "format": "fat"]
      esp["volume_id"] = volumeID
      let template: [String: Any] = [
        PublishedContractNames.osTargetKey: PublishedContractNames.fullOSTarget,
        "partitions": [
          esp, ["name": "Boot", "type": "Linux", "size": "2GB", "image": "boot.img"],
          ["name": "Root", "type": "Linux", "size": "8GB", "image": "root.img", "expand": true],
        ],
      ]
      return try JSONSerialization.data(withJSONObject: ["os_list": [template]])
    }

    /// The IDs are known before the download: read by range, across the parts
    /// of a payload that is still on the server.
    func testThePayloadsIDsAreReadFromAPayloadStillOnTheServer() async throws {
      let zip = Self.storedZIP([
        ("boot.img", Self.ext4(uuid: Self.bootUUID) + Data(count: 4096)),
        ("root.img", Self.btrfs(fsid: Self.rootFSID, device: Self.rootDevice)),
      ])
      let cut = 70_001
      let pieces = ["a": Data(zip.prefix(cut)), "b": Data(zip.dropFirst(cut))]
      let digest = SHA256Digest(hashing: zip).rawValue
      let artifact = try PinnedInstallerArtifact(
        role: "os-payload", sourceURL: XCTUnwrap(URL(string: "https://example.invalid/a")),
        fileName: "payload.zip", expectedDigest: digest, expectedSizeBytes: UInt64(zip.count),
        parts: ["a", "b"].map { name in
          let data = try XCTUnwrap(pieces[name])
          return try PinnedArtifactPart(
            sourceURL: XCTUnwrap(URL(string: "https://example.invalid/\(name)")),
            fileName: "payload.zip.\(name)",
            expectedDigest: SHA256Digest(hashing: data).rawValue,
            expectedSizeBytes: UInt64(data.count))
        })
      let reader = try NativeRemotePayloadReader(artifact) { url, range, total in
        let data = try XCTUnwrap(pieces[url.lastPathComponent])
        XCTAssertEqual(total, data.count)
        return Data(data[range])
      }
      XCTAssertEqual(reader.sizeBytes, zip.count)
      let across = try await reader.read(offset: cut - 10, count: 20)
      XCTAssertEqual(across, Data(zip[(cut - 10)..<(cut + 10)]))
      let payload = try await NativeSharedImageIDs.payload(
        metadata: Self.metadata(volumeID: "0xF4E4C475"), archive: IPSWArchive.open(reader))
      XCTAssertEqual(payload, Self.payload)
      // A server that answers with something else is an error, not an ID.
      let short = try NativeRemotePayloadReader(artifact) { _, _, _ in Data([1]) }
      do {
        _ = try await short.read(offset: 0, count: 20)
        XCTFail("A short answer was accepted")
      } catch {
        XCTAssertEqual(error as? NativeRemotePayloadReader.Failure, .unexpectedResponse)
      }
    }

    func testThePayloadsIDsComeFromItsMetadataAndImages() async throws {
      let archive = try await IPSWArchive.open(
        NativeRawImageWriterTests.Source(
          bytes: Self.storedZIP([
            ("boot.img", Self.ext4(uuid: Self.bootUUID) + Data(count: 4096)),
            ("root.img", Self.btrfs(fsid: Self.rootFSID, device: Self.rootDevice)),
          ])))
      let payload = try await NativeSharedImageIDs.payload(
        metadata: Self.metadata(volumeID: "0xF4E4C475"), archive: archive)
      XCTAssertEqual(payload, Self.payload)
      let unset = try await NativeSharedImageIDs.payload(
        metadata: Self.metadata(volumeID: nil), archive: archive)
      XCTAssertNil(unset.esp)
      XCTAssertEqual(unset.root, Self.payload.root)
      let refused: [Any] = ["0xNOTHEX", 4_109_682_805]
      for bad in refused {
        do {
          _ = try await NativeSharedImageIDs.payload(
            metadata: Self.metadata(volumeID: bad), archive: archive)
          XCTFail("volume_id \(bad) was accepted")
        } catch {
          XCTAssertEqual(error as? NativeOSPartitionError, .invalidMetadata)
        }
      }
    }
  }
#endif
