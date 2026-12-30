#if os(macOS)
  import Foundation
  import XCTest
  @testable import AuroraAppleInstallerTrustCore

  /// Verifies macOS `diskutil list -plist` reporting of Windows, Linux, and
  /// unknown GPT partition type GUIDs, both against a live read-only `hdiutil`
  /// GPT disk image and against the captured macOS 26 `diskutil list -plist`
  /// fixture, across all four Windows partition orders and unknown-OS layouts.
  final class WindowsGPTDiskutilTests: XCTestCase {
    private static let efiType = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
    private static let msrType = "E3C9E316-0B5C-4DB8-817D-F92DF00215AE"
    private static let winREType = "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC"
    private static let msDataType = "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"
    private static let linuxType = "0FC63DAF-8483-4772-8E79-3D69D8477DE4"
    private static let freeBSDType = "516E7CB6-6ECF-11D6-8FF8-00022D09712B"

    private static let entries: [(typeGUID: String, partGUID: String, name: String)] = [
      (efiType, "10000000-0000-4000-8000-000000000001", "WINEFI"),
      (msrType, "10000000-0000-4000-8000-000000000002", "MSR"),
      (winREType, "10000000-0000-4000-8000-000000000003", "WinRE"),
      (msDataType, "10000000-0000-4000-8000-000000000004", "Windows"),
      (linuxType, "10000000-0000-4000-8000-000000000005", "Linux"),
      (freeBSDType, "10000000-0000-4000-8000-000000000006", "FreeBSD"),
    ]

    func testStoredDiskutilListFixtureProtectsAllWindowsOrdersAndUnknownOS() throws {
      let fixtureURL = try XCTUnwrap(
        Bundle.module.url(
          forResource: "windows-gpt-diskutil-list", withExtension: "plist",
          subdirectory: "Fixtures/gpt"))
      let data = try Data(contentsOf: fixtureURL)
      let contentByGUID = try Self.parseDiskutilListContent(data)
      try Self.assertProtection(using: contentByGUID)
    }

    func testRealDiskutilWindowsGPTTypesProtectWindowsAndUnknownEFIAcrossAllOrders() throws {
      guard FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil"),
        FileManager.default.isExecutableFile(atPath: "/usr/sbin/diskutil")
      else {
        throw XCTSkip("hdiutil or diskutil is not available")
      }

      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "aurora-gpt-probe-\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: dir) }

      let imageURL = dir.appendingPathComponent("windows-gpt.dmg")
      try Self.makeGPTImage(entries: Self.entries).write(to: imageURL)

      let attachOut = try Self.run(
        "/usr/bin/hdiutil", ["attach", "-nomount", "-readonly", "-plist", imageURL.path])
      let attachPlist =
        try PropertyListSerialization.propertyList(from: attachOut, format: nil) as? [String: Any]
      let entities = attachPlist?["system-entities"] as? [[String: Any]] ?? []
      let wholeDev = try XCTUnwrap(
        entities.first(where: { ($0["content-hint"] as? String) == "GUID_partition_scheme" })?[
          "dev-entry"
        ] as? String
          ?? entities.first?["dev-entry"] as? String)
      defer { _ = try? Self.run("/usr/bin/hdiutil", ["detach", "-force", wholeDev]) }

      let listOut = try Self.run("/usr/sbin/diskutil", ["list", "-plist", wholeDev])
      let listPlist =
        try PropertyListSerialization.propertyList(from: listOut, format: nil) as? [String: Any]
      let disks = listPlist?["AllDisksAndPartitions"] as? [[String: Any]] ?? []
      let partitions = disks.first?["Partitions"] as? [[String: Any]] ?? []
      XCTAssertEqual(partitions.count, Self.entries.count)

      for part in partitions {
        let devID = try XCTUnwrap(part["DeviceIdentifier"] as? String)
        let listContent = try XCTUnwrap(part["Content"] as? String)
        let infoOut = try Self.run("/usr/sbin/diskutil", ["info", "-plist", devID])
        let infoPlist =
          try PropertyListSerialization.propertyList(from: infoOut, format: nil) as? [String: Any]
        let infoContent = try XCTUnwrap(infoPlist?["Content"] as? String)
        XCTAssertEqual(listContent, infoContent)
      }

      let contentByGUID = try Self.parseDiskutilListContent(listOut)
      try Self.assertProtection(using: contentByGUID)
    }

    private static func parseDiskutilListContent(_ plistData: Data) throws -> [String: String] {
      let listPlist =
        try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
      let disks = listPlist?["AllDisksAndPartitions"] as? [[String: Any]] ?? []
      let partitions = disks.first?["Partitions"] as? [[String: Any]] ?? []
      XCTAssertEqual(partitions.count, entries.count)
      var byGUID = [String: String]()
      for (idx, part) in partitions.enumerated() {
        byGUID[entries[idx].typeGUID] = try XCTUnwrap(part["Content"] as? String)
      }
      return byGUID
    }

    private static func assertProtection(using contentByGUID: [String: String]) throws {
      let efiContent = try XCTUnwrap(contentByGUID[efiType])
      let msrContent = try XCTUnwrap(contentByGUID[msrType])
      let winREContent = try XCTUnwrap(contentByGUID[winREType])
      let msDataContent = try XCTUnwrap(contentByGUID[msDataType])
      let linuxContent = try XCTUnwrap(contentByGUID[linuxType])
      let freeBSDContent = try XCTUnwrap(contentByGUID[freeBSDType])

      XCTAssertEqual(efiContent, "EFI")
      XCTAssertEqual(msrContent, "Microsoft Reserved")
      XCTAssertEqual(winREContent, "Windows Recovery")
      XCTAssertEqual(msDataContent, "Microsoft Basic Data")
      XCTAssertEqual(linuxContent, "Linux Filesystem")
      XCTAssertEqual(freeBSDContent, "FreeBSD UFS")
      XCTAssertTrue(NativePartitionErase.isWindowsPartitionType(msrContent))
      XCTAssertTrue(NativePartitionErase.isWindowsPartitionType(winREContent))
      XCTAssertTrue(NativePartitionErase.isWindowsPartitionType(msDataContent))

      let linuxESP = "00000000-0000-0000-0000-000000000801"
      let linuxRoot = "00000000-0000-0000-0000-000000000802"
      let foreignESP = "00000000-0000-0000-0000-000000000900"

      // All four Windows partition orders, contiguous and after an 8 GiB gap.
      let windowsOrders: [[String]] = [
        [efiContent, msDataContent],
        [efiContent, msrContent, msDataContent],
        [efiContent, winREContent, msDataContent],
        [efiContent, msrContent, winREContent, msDataContent],
      ]
      for order in windowsOrders {
        for gap: UInt64 in [0, 8 << 30] {
          let (collected, disk) = makeMultibootDisk(
            linuxType: linuxContent, efiType: efiContent, trailingTypes: order,
            gapBeforeTrailing: gap)
          let layout = try NativeDiskLayout(collected)
          let winRow = try XCTUnwrap(layout.regions.first { $0.uuid == foreignESP })
          XCTAssertEqual(winRow.kind, .other, "\(order)")
          XCTAssertFalse(winRow.isErasable, "\(order)")
          let collect: @Sendable () throws -> NativeCollectedDisk = {
            NativeCollectedDisk(snapshot: disk.state, containers: collected.containers)
          }
          XCTAssertThrowsError(
            try AuroraRemovalPlan(erasing: foreignESP, disks: disk, collect: collect))
          let plan = try AuroraRemovalPlan(erasing: linuxESP, disks: disk, collect: collect)
          XCTAssertEqual(plan.members.map(\.uuid), [linuxESP, linuxRoot], "\(order)")
          let before = disk.state.partitions
          try AuroraRemovalExecutor(disks: disk, collect: collect).execute(plan) { _ in }
          XCTAssertEqual(
            disk.state.partitions, before.filter { $0.uuid != linuxESP && $0.uuid != linuxRoot })
        }
      }

      // Unknown OS (FreeBSD UFS) EFI and lone EFI after our Linux are never erasable.
      for trailing in [[efiContent, freeBSDContent], [efiContent]] {
        let (collected, disk) = makeMultibootDisk(
          linuxType: linuxContent, efiType: efiContent, trailingTypes: trailing,
          gapBeforeTrailing: 0)
        let layout = try NativeDiskLayout(collected)
        let row = try XCTUnwrap(layout.regions.first { $0.uuid == foreignESP })
        XCTAssertEqual(row.kind, .other)
        XCTAssertFalse(row.isErasable)
        let collect: @Sendable () throws -> NativeCollectedDisk = {
          NativeCollectedDisk(snapshot: disk.state, containers: collected.containers)
        }
        XCTAssertThrowsError(
          try AuroraRemovalPlan(erasing: foreignESP, disks: disk, collect: collect))
        let plan = try AuroraRemovalPlan(erasing: linuxESP, disks: disk, collect: collect)
        XCTAssertEqual(plan.members.map(\.uuid), [linuxESP, linuxRoot])
      }
    }

    private static func makeMultibootDisk(
      linuxType: String, efiType: String, trailingTypes: [String], gapBeforeTrailing: UInt64
    ) -> (NativeCollectedDisk, FakeRemovalDisk) {
      let macStore = "00000000-0000-0000-0000-000000000002"
      let macContainer = "00000000-0000-0000-0000-0000000000C0"
      let iscOffset: UInt64 = 24_576
      let iscSize: UInt64 = 524_288_000
      var offset = iscOffset + iscSize
      var parts: [RemovalPartition] = [
        RemovalPartition(
          identifier: "disk0s1", uuid: "00000000-0000-0000-0000-000000000001",
          type: "Apple_APFS_ISC", offset: iscOffset, size: iscSize, name: ""),
        RemovalPartition(
          identifier: "disk0s2", uuid: macStore, type: "Apple_APFS", offset: offset,
          size: 120 << 30, name: ""),
      ]
      offset += (120 << 30) + (1 << 30)
      parts.append(
        RemovalPartition(
          identifier: "disk0s3", uuid: "00000000-0000-0000-0000-000000000801", type: efiType,
          offset: offset, size: 512 << 20, name: "EFI - AUROR"))
      offset += 512 << 20
      parts.append(
        RemovalPartition(
          identifier: "disk0s4", uuid: "00000000-0000-0000-0000-000000000802", type: linuxType,
          offset: offset, size: 10 << 30, name: ""))
      offset += (10 << 30) + gapBeforeTrailing
      for (idx, type) in trailingTypes.enumerated() {
        let size: UInt64 = idx == 0 ? 512 << 20 : 1 << 30
        parts.append(
          RemovalPartition(
            identifier: "disk0s\(5 + idx)",
            uuid: String(format: "00000000-0000-0000-0000-0000000009%02X", idx),
            type: type, offset: offset, size: size, name: ""))
        offset += size
      }
      let recoveryOffset = offset + (2 << 30)
      let recoverySize: UInt64 = 5_368_664_064
      parts.append(
        RemovalPartition(
          identifier: "disk0s\(5 + trailingTypes.count)",
          uuid: "00000000-0000-0000-0000-000000000003", type: "Apple_APFS_Recovery",
          offset: recoveryOffset, size: recoverySize, name: "RecoveryOSContainer"))
      let snapshot = RemovalSnapshot(
        disk: "disk0", devicePath: "/dev/disk0", diskSize: recoveryOffset + recoverySize + 24_576,
        macOSStoreUUID: macStore, macOSContainerUUID: macContainer, partitions: parts,
        containers: [
          RemovalContainer(
            uuid: macContainer, storeUUID: macStore,
            volumes: [
              RemovalVolume(
                uuid: "00000000-0000-0000-0000-0000000000C1", name: "Macintosh HD",
                roles: ["System"], group: "00000000-0000-0000-0000-0000000000C9",
                identifier: "disk3s1")
            ])
        ])
      let collected = NativeCollectedDisk(
        snapshot: snapshot,
        containers: [
          NativeContainerFacts(
            storeUUID: macStore, capacity: 120 << 30, free: 40 << 30, preferredMinimum: 50 << 30,
            systems: [
              NativeSystemVolumeFacts(
                group: "00000000-0000-0000-0000-0000000000C9", label: "Macintosh HD", stub: false,
                version: "27.2")
            ])
        ])
      return (collected, FakeRemovalDisk(snapshot, install: nil))
    }

    private static func run(_ executable: String, _ arguments: [String]) throws -> Data {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: executable)
      process.arguments = arguments
      let out = Pipe()
      let err = Pipe()
      process.standardOutput = out
      process.standardError = err
      try process.run()
      let data = out.fileHandleForReading.readDataToEndOfFile()
      let errData = err.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        let message = String(data: errData, encoding: .utf8) ?? ""
        throw NSError(
          domain: "WindowsGPTDiskutilTests", code: Int(process.terminationStatus),
          userInfo: [NSLocalizedDescriptionKey: "\(executable) \(arguments): \(message)"])
      }
      return data
    }

    private static func makeGPTImage(
      entries: [(typeGUID: String, partGUID: String, name: String)]
    ) throws -> Data {
      let sectorSize = 512
      let totalSectors: UInt64 = 65_536
      var image = Data(count: Int(totalSectors) * sectorSize)

      // Protective MBR at LBA 0.
      image[446 + 1] = 0x00
      image[446 + 2] = 0x02
      image[446 + 3] = 0x00
      image[446 + 4] = 0xEE
      image[446 + 5] = 0xFF
      image[446 + 6] = 0xFF
      image[446 + 7] = 0xFF
      writeLE32(&image, at: 446 + 8, 1)
      writeLE32(&image, at: 446 + 12, UInt32(totalSectors - 1))
      image[510] = 0x55
      image[511] = 0xAA

      // 128 GPT partition entries (128 bytes each = 16,384 bytes = 32 sectors).
      var entryArray = Data(count: 128 * 128)
      var nextLBA: UInt64 = 2048
      let partSectors: UInt64 = 4096
      for (index, item) in entries.enumerated() {
        let base = index * 128
        let typeBytes = try mixedEndianGUID(item.typeGUID)
        let partBytes = try mixedEndianGUID(item.partGUID)
        entryArray.replaceSubrange(base..<(base + 16), with: typeBytes)
        entryArray.replaceSubrange((base + 16)..<(base + 32), with: partBytes)
        writeLE64(&entryArray, at: base + 32, nextLBA)
        writeLE64(&entryArray, at: base + 40, nextLBA + partSectors - 1)
        writeLE64(&entryArray, at: base + 48, 0)
        for (i, unit) in item.name.utf16.prefix(36).enumerated() {
          writeLE16(&entryArray, at: base + 56 + i * 2, unit)
        }
        nextLBA += partSectors
      }

      let entriesCRC = crc32(entryArray)
      let diskGUID = try mixedEndianGUID("99999999-0000-4000-8000-000000000001")

      // Primary partition entries at LBA 2..33 and backup at LBA total-33..total-2.
      let primaryEntriesOffset = 2 * sectorSize
      let backupEntriesLBA = totalSectors - 33
      let backupEntriesOffset = Int(backupEntriesLBA) * sectorSize
      image.replaceSubrange(
        primaryEntriesOffset..<(primaryEntriesOffset + entryArray.count), with: entryArray)
      image.replaceSubrange(
        backupEntriesOffset..<(backupEntriesOffset + entryArray.count), with: entryArray)

      let primaryHeader = makeGPTHeader(
        myLBA: 1, alternateLBA: totalSectors - 1, firstUsableLBA: 34,
        lastUsableLBA: totalSectors - 34, diskGUID: diskGUID, entryLBA: 2,
        entriesCRC: entriesCRC)
      let backupHeader = makeGPTHeader(
        myLBA: totalSectors - 1, alternateLBA: 1, firstUsableLBA: 34,
        lastUsableLBA: totalSectors - 34, diskGUID: diskGUID, entryLBA: backupEntriesLBA,
        entriesCRC: entriesCRC)

      image.replaceSubrange(sectorSize..<(sectorSize + primaryHeader.count), with: primaryHeader)
      let backupHeaderOffset = Int(totalSectors - 1) * sectorSize
      image.replaceSubrange(
        backupHeaderOffset..<(backupHeaderOffset + backupHeader.count), with: backupHeader)
      return image
    }

    private static func makeGPTHeader(
      myLBA: UInt64, alternateLBA: UInt64, firstUsableLBA: UInt64, lastUsableLBA: UInt64,
      diskGUID: Data, entryLBA: UInt64, entriesCRC: UInt32
    ) -> Data {
      var header = Data(count: 92)
      header.replaceSubrange(0..<8, with: Data("EFI PART".utf8))
      writeLE32(&header, at: 8, 0x0001_0000)
      writeLE32(&header, at: 12, 92)
      writeLE32(&header, at: 16, 0)
      writeLE32(&header, at: 20, 0)
      writeLE64(&header, at: 24, myLBA)
      writeLE64(&header, at: 32, alternateLBA)
      writeLE64(&header, at: 40, firstUsableLBA)
      writeLE64(&header, at: 48, lastUsableLBA)
      header.replaceSubrange(56..<72, with: diskGUID)
      writeLE64(&header, at: 72, entryLBA)
      writeLE32(&header, at: 80, 128)
      writeLE32(&header, at: 84, 128)
      writeLE32(&header, at: 88, entriesCRC)
      writeLE32(&header, at: 16, crc32(header))
      return header
    }

    private static func mixedEndianGUID(_ string: String) throws -> Data {
      let parts = string.split(separator: "-")
      guard parts.count == 5 else {
        throw NSError(domain: "WindowsGPTDiskutilTests", code: 1)
      }
      func hexBytes(_ s: Substring) throws -> [UInt8] {
        var bytes = [UInt8]()
        var idx = s.startIndex
        while idx < s.endIndex {
          let next = s.index(idx, offsetBy: 2)
          guard let b = UInt8(s[idx..<next], radix: 16) else {
            throw NSError(domain: "WindowsGPTDiskutilTests", code: 2)
          }
          bytes.append(b)
          idx = next
        }
        return bytes
      }
      var result = [UInt8]()
      result.append(contentsOf: try hexBytes(parts[0]).reversed())
      result.append(contentsOf: try hexBytes(parts[1]).reversed())
      result.append(contentsOf: try hexBytes(parts[2]).reversed())
      result.append(contentsOf: try hexBytes(parts[3]))
      result.append(contentsOf: try hexBytes(parts[4]))
      guard result.count == 16 else {
        throw NSError(domain: "WindowsGPTDiskutilTests", code: 3)
      }
      return Data(result)
    }

    private static func writeLE16(_ data: inout Data, at offset: Int, _ value: UInt16) {
      data[offset] = UInt8(value & 0xFF)
      data[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    private static func writeLE32(_ data: inout Data, at offset: Int, _ value: UInt32) {
      for i in 0..<4 {
        data[offset + i] = UInt8((value >> (i * 8)) & 0xFF)
      }
    }

    private static func writeLE64(_ data: inout Data, at offset: Int, _ value: UInt64) {
      for i in 0..<8 {
        data[offset + i] = UInt8((value >> (i * 8)) & 0xFF)
      }
    }

    private static func crc32(_ data: Data) -> UInt32 {
      var crc: UInt32 = 0xFFFF_FFFF
      for byte in data {
        crc ^= UInt32(byte)
        for _ in 0..<8 {
          if (crc & 1) != 0 {
            crc = (crc >> 1) ^ 0xEDB8_8320
          } else {
            crc >>= 1
          }
        }
      }
      return crc ^ 0xFFFF_FFFF
    }
  }
#endif
