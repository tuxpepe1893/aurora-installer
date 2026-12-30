#if os(macOS)
  import Foundation
  import XCTest
  @testable import AuroraAppleInstallerTrustCore

  final class NativeDiskLayoutTests: XCTestCase {
    private func vectorDisk() throws -> NativeCollectedDisk {
      let file = try XCTUnwrap(
        Bundle.module.url(
          forResource: "native-inspection-vectors", withExtension: "json",
          subdirectory: "Fixtures"))
      let document =
        try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
      let vector = (document["vectors"] as! [[String: Any]])[0]
      func decode<T: Decodable>(_ type: T.Type, _ object: Any) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object))
      }
      var snapshot = try decode(RemovalSnapshot.self, vector["snapshot"]!)
      // The vector names macOS's container only by UUID; removal recognition
      // also reads its volumes.
      snapshot.containers.append(
        RemovalContainer(
          uuid: snapshot.macOSContainerUUID, storeUUID: snapshot.macOSStoreUUID,
          volumes: [
            RemovalVolume(
              uuid: "00000000-0000-0000-0000-0000000000C1", name: "Macintosh HD",
              roles: ["System"], group: "00000000-0000-0000-0000-0000000000CA",
              identifier: "disk3s1")
          ]))
      return NativeCollectedDisk(
        snapshot: snapshot,
        containers: try decode([NativeContainerFacts].self, vector["containers"]!))
    }

    /// Adds a startup container, EFI and two Linux partitions ending at `end`.
    private func adding(
      _ title: String, espName: String, ending end: UInt64, number: Int,
      to disk: NativeCollectedDisk
    ) -> NativeCollectedDisk {
      var snapshot = disk.snapshot
      let sizes: [UInt64] = [2_499_805_184, 524_288_000, 1 << 30, 4 << 30]
      var offset = end - sizes.reduce(0, +)
      let types = ["Apple_APFS", "EFI", "Linux Filesystem", "Linux Filesystem"]
      let names = ["", espName, "", ""]
      for index in sizes.indices {
        snapshot.partitions.append(
          RemovalPartition(
            identifier: "disk0s\(number + index)",
            uuid: "00000000-0000-0000-0000-000000000\(number)\(index)0", type: types[index],
            offset: offset, size: sizes[index], name: names[index]))
        offset += sizes[index]
      }
      snapshot.partitions.sort { $0.offset < $1.offset }
      let store = "00000000-0000-0000-0000-000000000\(number)00"
      let group = "00000000-0000-0000-0000-000000000\(number)90"
      snapshot.containers.append(
        RemovalContainer(
          uuid: "00000000-0000-0000-0000-000000000\(number)80", storeUUID: store,
          volumes: [
            RemovalVolume(
              uuid: "00000000-0000-0000-0000-000000000\(number)81", name: title,
              roles: ["System"], group: group, identifier: "disk\(number)s1"),
            RemovalVolume(
              uuid: "00000000-0000-0000-0000-000000000\(number)82", name: title + " - Data",
              roles: ["Data"], group: group, identifier: "disk\(number)s2"),
            RemovalVolume(
              uuid: "00000000-0000-0000-0000-000000000\(number)83", name: "Preboot",
              roles: ["Preboot"], identifier: "disk\(number)s3"),
            RemovalVolume(
              uuid: "00000000-0000-0000-0000-000000000\(number)84", name: "Recovery",
              roles: ["Recovery"], identifier: "disk\(number)s4"),
          ]))
      let facts = NativeContainerFacts(
        storeUUID: store, capacity: sizes[0], free: 500_000_000, preferredMinimum: 0,
        systems: [NativeSystemVolumeFacts(group: group, label: title, stub: true, version: "26.6")])
      return NativeCollectedDisk(snapshot: snapshot, containers: disk.containers + [facts])
    }

    /// Adds an EFI partition and two Linux partitions ending at `end`, with
    /// no startup container in front of them: what a test or an older
    /// installer can leave behind (J616s: p7 "EFI - EDGE", p8, p9).
    private func addingOrphan(
      espName: String, ending end: UInt64, number: Int, to disk: NativeCollectedDisk
    ) -> NativeCollectedDisk {
      var snapshot = disk.snapshot
      let sizes: [UInt64] = [524_288_000, 1 << 30, 4 << 30]
      var offset = end - sizes.reduce(0, +)
      let types = ["EFI", "Linux Filesystem", "Linux Filesystem"]
      for index in sizes.indices {
        snapshot.partitions.append(
          RemovalPartition(
            identifier: "disk0s\(number + index)",
            uuid: "00000000-0000-0000-0000-000000000\(number)\(index)0", type: types[index],
            offset: offset, size: sizes[index], name: index == 0 ? espName : ""))
        offset += sizes[index]
      }
      snapshot.partitions.sort { $0.offset < $1.offset }
      return NativeCollectedDisk(snapshot: snapshot, containers: disk.containers)
    }

    func testAnOrphanEFIPartitionIsNeverAnInstallation() throws {
      let base = try vectorDisk()
      let recovery = try XCTUnwrap(
        base.snapshot.partitions.first { $0.type == "Apple_APFS_Recovery" })
      var disk = addingOrphan(
        espName: "EFI - EDGE", ending: recovery.offset, number: 8, to: base)
      disk = adding(
        "Aurora Fedora Remix", espName: "EFI - AUROR", ending: recovery.offset - 9_000_000_000,
        number: 4, to: disk)
      let layout = try NativeDiskLayout(disk)
      XCTAssertEqual(
        layout.regions.map(\.kind),
        [.appleSystem, .macOS, .free, .linux, .free, .linux, .appleSystem])
      let aurora = layout.regions[3]
      XCTAssertEqual(aurora.name, "Aurora Fedora Remix")
      XCTAssertTrue(aurora.recognized)
      XCTAssertTrue(aurora.hasStartupVolume)
      let orphan = layout.regions[5]
      XCTAssertFalse(orphan.hasStartupVolume)
      XCTAssertTrue(orphan.startsWithEFI)
      XCTAssertFalse(orphan.recognized)
      XCTAssertFalse(orphan.partial)
      XCTAssertNil(orphan.systemVolumeUUID)
      // All three partitions are one region, ending at Recovery.
      XCTAssertEqual(orphan.identifier, "disk0s8")
      XCTAssertEqual(orphan.endBytes, recovery.offset)
      XCTAssertEqual(orphan.memberUUIDs.count, 3)
      // Removal still targets only the Aurora installation.
      XCTAssertNotEqual(layout.removableStartupContainerUUID, orphan.uuid)
    }

    func testOneInstallationIsDescribedInDiskOrderAndIsWhatRemovalWouldErase() throws {
      let base = try vectorDisk()
      let recovery = try XCTUnwrap(
        base.snapshot.partitions.first { $0.type == "Apple_APFS_Recovery" })
      let disk = adding(
        "Aurora Alarm", espName: "EFI - AUROR", ending: recovery.offset, number: 4, to: base)
      let layout = try NativeDiskLayout(disk)
      XCTAssertEqual(
        layout.regions.map(\.kind), [.appleSystem, .macOS, .free, .linux, .appleSystem])
      let macOS = layout.regions[1]
      XCTAssertEqual(macOS.name, "Macintosh HD")
      XCTAssertTrue(macOS.isRunningMacOS)
      XCTAssertEqual(macOS.freeBytes, 107_374_182_400)
      XCTAssertEqual(macOS.systemVolumeUUID, "00000000-0000-0000-0000-0000000000C1")
      let linux = layout.regions[3]
      XCTAssertEqual(linux.name, "Aurora Alarm")
      XCTAssertTrue(linux.recognized)
      XCTAssertEqual(linux.identifier, "disk0s4")
      XCTAssertEqual(linux.endBytes, recovery.offset)
      XCTAssertEqual(linux.systemVolumeUUID, "00000000-0000-0000-0000-000000000481")
      // The removal service's own recognition targets exactly this row.
      XCTAssertEqual(layout.removableStartupContainerUUID, linux.uuid)
      XCTAssertEqual(layout.regions[2].offsetBytes, macOS.endBytes)
      XCTAssertEqual(layout.regions[2].endBytes, linux.offsetBytes)
    }

    func testAnotherInstallersLinuxIsUnrecognizedAndSeveralInstallationsAreNotErasable()
      throws
    {
      let base = try vectorDisk()
      let recovery = try XCTUnwrap(
        base.snapshot.partitions.first { $0.type == "Apple_APFS_Recovery" })
      var disk = adding(
        "Fedora Linux with KDE Plasma", espName: "EFI - FEDOR", ending: recovery.offset,
        number: 8, to: base)
      disk = adding(
        "Aurora Fedora Remix", espName: "EFI - AUROR", ending: recovery.offset - 9_000_000_000,
        number: 4, to: disk)
      let layout = try NativeDiskLayout(disk)
      XCTAssertEqual(
        layout.regions.map(\.kind),
        [.appleSystem, .macOS, .free, .linux, .free, .linux, .appleSystem])
      XCTAssertEqual(layout.regions[3].name, "Aurora Fedora Remix")
      XCTAssertTrue(layout.regions[3].recognized)
      XCTAssertEqual(layout.regions[5].name, "Fedora Linux with KDE Plasma")
      XCTAssertFalse(layout.regions[5].recognized)
      // Its EFI and Linux partitions belong to its row, not to "other".
      XCTAssertEqual(layout.regions[5].endBytes, recovery.offset)
      XCTAssertNil(layout.removableStartupContainerUUID)
    }

    /// The Neo after an upgrade grew its startup volume and moved it behind
    /// the Linux partitions: EFI, boot, root, startup container, Recovery.
    private func movedStartupVolume(
      boots: [String]?, denied: Bool? = nil, extraEFI: Bool = false,
      alsoStartedBy other: Bool = false
    ) throws -> NativeCollectedDisk {
      let base = try vectorDisk()
      var snapshot = base.snapshot
      let recovery = try XCTUnwrap(snapshot.partitions.first { $0.type == "Apple_APFS_Recovery" })
      var parts: [(type: String, uuid: String, size: UInt64)] = [
        ("EFI", Self.movedESP, 524_288_000),
        ("Linux Filesystem", "00000000-0000-0000-0000-000000000710", 1 << 30),
        ("Linux Filesystem", "00000000-0000-0000-0000-000000000720", 4 << 30),
        ("Apple_APFS", Self.movedStub, 8 << 30),
      ]
      if extraEFI {
        parts.insert(("EFI", "00000000-0000-0000-0000-000000000730", 524_288_000), at: 3)
      }
      var offset = recovery.offset - parts.reduce(0) { $0 + $1.size }
      for (index, part) in parts.enumerated() {
        snapshot.partitions.append(
          RemovalPartition(
            identifier: "disk0s\(20 + index)", uuid: part.uuid, type: part.type, offset: offset,
            size: part.size, name: ""))
        offset += part.size
      }
      func container(_ store: String, capacity: UInt64, boots: [String]?, denied: Bool?)
        -> NativeContainerFacts
      {
        NativeContainerFacts(
          storeUUID: store, capacity: capacity, free: 500_000_000, preferredMinimum: 0,
          systems: [
            NativeSystemVolumeFacts(
              group: "00000000-0000-0000-0000-000000000790", label: "Lab Linux", stub: true,
              version: "27.2", bootPartitions: boots, bootPartitionsPermissionDenied: denied)
          ])
      }
      var containers = base.containers
      containers.append(container(Self.movedStub, capacity: 8 << 30, boots: boots, denied: denied))
      if other {
        let store = "00000000-0000-0000-0000-000000000900"
        snapshot.partitions.append(
          RemovalPartition(
            identifier: "disk0s30", uuid: store, type: "Apple_APFS",
            offset: recovery.offset - (40 << 30), size: 6 << 30, name: ""))
        containers.append(
          container(store, capacity: 6 << 30, boots: [Self.movedESP], denied: nil))
      }
      snapshot.partitions.sort { $0.offset < $1.offset }
      for facts in containers
      where !snapshot.containers.contains(where: { $0.storeUUID == facts.storeUUID }) {
        snapshot.containers.append(
          RemovalContainer(
            uuid: facts.storeUUID.replacingOccurrences(of: "00000000-0000", with: "00000000-0001"),
            storeUUID: facts.storeUUID,
            volumes: [
              RemovalVolume(
                uuid: facts.storeUUID.replacingOccurrences(
                  of: "00000000-0000", with: "00000000-0002"),
                name: "Lab Linux", roles: ["System"],
                group: "00000000-0000-0000-0000-000000000790", identifier: "disk9s1")
            ]))
      }
      return NativeCollectedDisk(snapshot: snapshot, containers: containers)
    }
    private static let movedESP = "00000000-0000-0000-0000-000000000700"
    private static let movedStub = "00000000-0000-0000-0000-000000000740"

    func testAStartupVolumeWithoutLinuxIsALeftoverUnlessLinuxMayBeIts() throws {
      func leftovers(_ disk: NativeCollectedDisk) throws -> [Bool] {
        try NativeDiskLayout(disk).regions.filter { $0.kind == .linux }.map(\.isLeftover)
      }
      // A startup volume alone in front of a complete system.
      var disk = try movedStartupVolume(boots: [Self.movedESP], alsoStartedBy: true)
      // It names the system's EFI partition, so it isn't left over.
      XCTAssertFalse(try leftovers(disk).contains(true))
      let store = "00000000-0000-0000-0000-000000000900"
      disk = NativeCollectedDisk(
        snapshot: disk.snapshot,
        containers: disk.containers.map { facts in
          guard facts.storeUUID == store else { return facts }
          return NativeContainerFacts(
            storeUUID: store, capacity: facts.capacity, free: facts.free, preferredMinimum: 0,
            systems: facts.systems.map {
              NativeSystemVolumeFacts(
                group: $0.group, label: "Old test", stub: true, version: $0.version)
            })
        })
      XCTAssertEqual(try leftovers(disk), [true, false])
      // Linux on the disk that no startup volume claims may be its own.
      XCTAssertEqual(try leftovers(movedStartupVolume(boots: nil)), [false, false])
    }

    func testAStartupVolumeBehindTheLinuxItStartsIsOneSystem() throws {
      let layout = try NativeDiskLayout(movedStartupVolume(boots: [Self.movedESP]))
      XCTAssertEqual(
        layout.regions.map(\.kind), [.appleSystem, .macOS, .free, .linux, .appleSystem])
      let system = layout.regions[3]
      XCTAssertEqual(system.name, "Lab Linux")
      XCTAssertEqual(system.uuid, Self.movedStub)
      XCTAssertTrue(system.hasStartupVolume)
      XCTAssertFalse(system.recognized)
      XCTAssertEqual(system.memberUUIDs.count, 4)
      XCTAssertEqual(system.memberUUIDs.first, Self.movedESP)
      XCTAssertEqual(system.memberUUIDs.last, Self.movedStub)
      XCTAssertEqual(system.offsetBytes, layout.regions[2].endBytes)
      XCTAssertTrue(system.isErasable, system.eraseRefusal ?? "")
    }

    func testAStartupVolumeIsJoinedOnlyToLinuxThatIsItsAlone() throws {
      func linux(_ disk: NativeCollectedDisk, deferring: Bool = false) throws -> [Int] {
        try NativeDiskLayout(disk, deferPermissionDenied: deferring).regions
          .filter { $0.kind == .linux }.map(\.memberUUIDs.count)
      }
      let elsewhere = "00000000-0000-0000-0000-00000000FFFF"
      XCTAssertEqual(try linux(movedStartupVolume(boots: [elsewhere])), [3, 1])
      XCTAssertEqual(try linux(movedStartupVolume(boots: nil)), [3, 1])
      // Two EFI partitions may be two systems: the second is kept separate and
      // never folded into the first Linux row or offered as erasable.
      let extraLayout = try NativeDiskLayout(
        movedStartupVolume(boots: [Self.movedESP], extraEFI: true))
      XCTAssertEqual(
        extraLayout.regions.filter { $0.kind == .linux }.map(\.memberUUIDs.count), [3, 1])
      let extraRow = try XCTUnwrap(
        extraLayout.regions.first { $0.uuid == "00000000-0000-0000-0000-000000000730" })
      XCTAssertEqual(extraRow.kind, .other)
      XCTAssertFalse(extraRow.isErasable)
      // Another startup volume uses the same EFI partition.
      XCTAssertEqual(
        try linux(movedStartupVolume(boots: [Self.movedESP], alsoStartedBy: true)), [1, 3, 1])
      // Only root can read this bootloader: the screen joins, and the
      // helper's own scan decides.
      let denied = try movedStartupVolume(boots: nil, denied: true)
      XCTAssertEqual(try linux(denied, deferring: true), [4])
      XCTAssertEqual(try linux(denied), [3, 1])
    }
  }
#endif
