#if os(macOS)
  import Darwin
  import Foundation
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  /// Erase on the Partitions screen: a row's partitions are deleted and their
  /// extent stays unallocated, ready to install into. macOS is never resized.
  final class PartitionEraseTests: XCTestCase {
    // MARK: Planning

    func testErasingAnInstallationLeavesItsExtentUnallocatedAndJoinedWithItsNeighbours()
      throws
    {
      let fixture = try Fixture.twoInstallations()
      let plan = try AuroraRemovalPlan(
        erasing: Fixture.auroraStub, disks: fixture.disk, collect: fixture.collect)
      XCTAssertEqual(plan.kind, .eraseToFreeSpace)
      // The container first, then the rest in disk order; macOS doesn't grow.
      XCTAssertEqual(plan.members.map(\.uuid), Fixture.auroraMembers)
      XCTAssertEqual(plan.targetMacOSBytes, plan.macOS.size)
      XCTAssertNil(plan.startup)
      let ticket = plan.ticket(id: UUID())
      XCTAssertEqual(ticket.kind, .eraseToFreeSpace)
      XCTAssertEqual(ticket.confirmation, "erase these partitions")
      XCTAssertEqual(ticket.reclaimBytes, 0)
      XCTAssertTrue(ticket.erases(exactly: Fixture.auroraMembers.reversed()))
      XCTAssertFalse(ticket.erases(exactly: Array(Fixture.auroraMembers.dropLast())))
      XCTAssertEqual(
        ticket.deletions.map(\.title),
        [
          "Startup container “Aurora Fedora Remix”", "EFI partition “EFI - AUROR”",
          "Linux partition", "Linux partition",
        ])
      XCTAssertEqual(
        ticket.deletions[0].detail,
        "disk0s4 · APFS · volumes “Aurora Fedora Remix”, “Aurora Fedora Remix - Data”, “Preboot”, “Recovery”"
      )
      // The free space before it, the installation and the gap before Fedora
      // become one unallocated extent, as inspection will find it.
      let macOS = try XCTUnwrap(fixture.disk.state.partitions.first { $0.type == "Apple_APFS" })
      let fedora = try XCTUnwrap(
        fixture.disk.state.partitions.first { $0.uuid == Fixture.fedoraStub })
      let freed = NativeInspectionMath.alignDown(fedora.offset - macOS.end)
      XCTAssertEqual(ticket.freedBytes, freed)
      XCTAssertGreaterThan(freed, plan.members.reduce(0) { $0 + $1.size })
      XCTAssertEqual(plan.erased?.freedOffset, macOS.end)
      XCTAssertTrue(plan.summary.contains("macOS isn’t resized"), plan.summary)
      XCTAssertTrue(ticket.kept.contains { $0.detail.hasSuffix("· not resized") })
    }

    func testTheErasedExtentIsOfferedAsAFixedInstallTarget() throws {
      let fixture = try Fixture.twoInstallations()
      let plan = try AuroraRemovalPlan(
        erasing: Fixture.auroraStub, disks: fixture.disk, collect: fixture.collect)
      var phases = [String]()
      try AuroraRemovalExecutor(disks: fixture.disk, collect: fixture.collect).execute(plan) {
        phases.append($0)
      }
      XCTAssertEqual(
        fixture.disk.operations,
        ["container:\(Fixture.auroraStub)"]
          + Fixture.auroraMembers.dropFirst().map { "erase:\($0)" }
      )
      XCTAssertEqual(phases, Fixture.auroraMembers.map { "removing-\($0)" } + ["complete"])
      XCTAssertFalse(fixture.disk.operations.contains { $0.hasPrefix("grow:") })
      // Inspection of the disk afterwards: one free region, which the
      // inventory offers as a free-space candidate of exactly that size.
      let after = try fixture.collect()
      let layout = try NativeDiskLayout(after)
      XCTAssertEqual(
        layout.regions.map(\.kind), [.appleSystem, .macOS, .free, .linux, .free, .appleSystem])
      let freedOffset = try XCTUnwrap(plan.erased?.freedOffset)
      XCTAssertEqual(layout.regions[2].offsetBytes, freedOffset)
      let transcript = try NativeDiskInventory.transcript(
        device: "apple,j414s", snapshot: after.snapshot, containers: after.containers,
        metadata: NativeInspectionPolicy.sealed().baselineMetadata, stubBytes: 2_499_805_184)
      let inventory = try XCTUnwrap(
        AppleInstallerTrustCore().validateEngineTranscript(transcript).inventory)
      let free = try XCTUnwrap(
        inventory.candidates.first { $0.kind == "free" && $0.offsetBytes == freedOffset })
      XCTAssertEqual(free.lengthBytes, plan.erased?.freedBytes)
      // Chosen as the target, it is fixed: Aurora takes all of it.
      let recommendation = try InstallerAllocationRecommendation(
        inventory: inventory, target: .freeSpace(offsetBytes: freedOffset))
      XCTAssertEqual(recommendation.minimumBytes, recommendation.maximumBytes)
      XCTAssertEqual(recommendation.requestedLengthBytes, recommendation.maximumBytes)
      XCTAssertLessThanOrEqual(recommendation.maximumBytes, free.lengthBytes)
      XCTAssertGreaterThan(
        recommendation.maximumBytes + NativePlanRequest.allocationUnitBytes, free.lengthBytes)
    }

    func testTwoMemberBtrfsRootPerRowEraseAndFreshInstallPath() throws {
      // Synthetic copy of a 251 GB internal GPT layout whose Btrfs root spans
      // two internal Linux partitions separated by the Fedora startup container:
      // ISC (576.7 MB), macOS (73.1 GB), Linux Btrfs member 2 (27.9 GB),
      // Fedora stub (6.0 GB), EFI (524.3 MB), /boot (1.1 GB),
      // Linux Btrfs member 1 (136.5 GB), Apple Recovery (5.4 GB).
      let diskSize: UInt64 = 251_000_193_024
      let iscUUID = Fixture.uuid(101)
      let macOSStoreUUID = Fixture.uuid(102)
      let macOSContainerUUID = Fixture.uuid(120)
      let member2UUID = Fixture.uuid(103)
      let stubUUID = Fixture.uuid(104)
      let stubContainerUUID = Fixture.uuid(140)
      let stubGroupUUID = Fixture.uuid(149)
      let espUUID = Fixture.uuid(105)
      let bootUUID = Fixture.uuid(106)
      let member1UUID = Fixture.uuid(107)
      let recoveryUUID = Fixture.uuid(108)
      let btrfsFSID = "2F2D58AC-1BCD-4CE0-A66C-DEF37F2F873A"

      let iscSize: UInt64 = 576_716_800
      let macOSSize: UInt64 = 73_100_001_280
      let member2Size: UInt64 = 27_900_002_304
      let stubSize: UInt64 = 5_999_951_872
      let espSize: UInt64 = 524_288_000
      let bootSize: UInt64 = 1_100_001_280
      let recoverySize: UInt64 = 5_368_709_120
      let recoveryOffset = diskSize - 24_576 - recoverySize

      var offset: UInt64 = 24_576
      func makePart(_ index: Int, _ type: String, _ uuid: String, _ size: UInt64, _ name: String)
        -> RemovalPartition
      {
        let part = RemovalPartition(
          identifier: "disk0s\(index)", uuid: uuid, type: type, offset: offset, size: size,
          name: name)
        offset += size
        return part
      }

      let isc = makePart(1, "Apple_APFS_ISC", iscUUID, iscSize, "iSCPreboot")
      let macOS = makePart(2, "Apple_APFS", macOSStoreUUID, macOSSize, "")
      let member2 = makePart(3, "Linux Filesystem", member2UUID, member2Size, "")
      let stub = makePart(4, "Apple_APFS", stubUUID, stubSize, "")
      let esp = makePart(5, "EFI", espUUID, espSize, "EFI - AUROR")
      let boot = makePart(6, "Linux Filesystem", bootUUID, bootSize, "")
      let member1 = makePart(7, "Linux Filesystem", member1UUID, recoveryOffset - offset, "")
      let recovery = RemovalPartition(
        identifier: "disk0s8", uuid: recoveryUUID, type: "Apple_APFS_Recovery",
        offset: recoveryOffset, size: recoverySize, name: "RecoveryOSContainer")

      let snapshot = RemovalSnapshot(
        disk: "disk0", devicePath: "/dev/disk0", diskSize: diskSize,
        macOSStoreUUID: macOSStoreUUID, macOSContainerUUID: macOSContainerUUID,
        partitions: [isc, macOS, member2, stub, esp, boot, member1, recovery],
        containers: [
          RemovalContainer(
            uuid: macOSContainerUUID, storeUUID: macOSStoreUUID,
            volumes: [
              RemovalVolume(
                uuid: Fixture.uuid(201), name: "Macintosh HD", roles: ["System"],
                group: Fixture.uuid(209), identifier: "disk4s1")
            ]),
          RemovalContainer(
            uuid: stubContainerUUID, storeUUID: stubUUID,
            volumes: Fixture.systemVolumes(
              "Aurora Fedora Remix", number: 2, group: stubGroupUUID)),
        ])
      let containerFacts: [NativeContainerFacts] = [
        NativeContainerFacts(
          storeUUID: macOSStoreUUID, capacity: macOSSize, free: 16 << 30,
          preferredMinimum: 58 << 30,
          systems: [
            NativeSystemVolumeFacts(
              group: Fixture.uuid(209), label: "Macintosh HD", stub: false, version: "26.7.3")
          ]),
        NativeContainerFacts(
          storeUUID: stubUUID, capacity: stubSize, free: 500_000_000, preferredMinimum: 0,
          systems: [
            NativeSystemVolumeFacts(
              group: stubGroupUUID, label: "Aurora Fedora Remix", stub: true, version: "26.7.3",
              bootPartitions: [espUUID])
          ]),
      ]

      let disk = FakeRemovalDisk(snapshot, install: nil)
      disk.btrfsSuperblocks[member1UUID] = NativeBtrfsSuperblock(fsid: btrfsFSID, numDevices: 2)
      disk.btrfsSuperblocks[member2UUID] = NativeBtrfsSuperblock(fsid: btrfsFSID, numDevices: 2)
      let collect: @Sendable () throws -> NativeCollectedDisk = {
        NativeCollectedDisk(
          snapshot: disk.state,
          containers: containerFacts.filter { fact in
            disk.state.partitions.contains { $0.uuid == fact.storeUUID }
          })
      }

      // 1. Combined Erase Linux refuses this non-standard 5-partition Linux layout.
      XCTAssertThrowsError(try RemovalLayout.recognize(disk.state))

      // 2. Partitions screen exposes both Linux rows as erasable while protecting
      // ISC, running macOS, and Apple Recovery.
      let initialLayout = try NativeDiskLayout(try collect())
      XCTAssertEqual(
        initialLayout.regions.map(\.kind),
        [.appleSystem, .macOS, .linux, .linux, .appleSystem])
      XCTAssertFalse(initialLayout.regions[0].isErasable)
      XCTAssertFalse(initialLayout.regions[1].isErasable)
      XCTAssertTrue(initialLayout.regions[2].isErasable)
      XCTAssertFalse(initialLayout.regions[2].recognized)
      XCTAssertFalse(initialLayout.regions[2].hasStartupVolume)
      XCTAssertFalse(initialLayout.regions[2].startsWithEFI)
      XCTAssertEqual(initialLayout.regions[2].memberUUIDs, [member2UUID])
      XCTAssertTrue(initialLayout.regions[3].isErasable)
      XCTAssertTrue(initialLayout.regions[3].recognized)
      XCTAssertEqual(
        initialLayout.regions[3].memberUUIDs, [stubUUID, espUUID, bootUUID, member1UUID])
      XCTAssertFalse(initialLayout.regions[4].isErasable)

      // 3. Multi-device Btrfs check identifies disk0s3 as peer of disk0s7.
      let peerCheck = try XCTUnwrap(
        NativeBtrfsSuperblock.multiDevicePeerPartitions(
          for: member1, in: disk.state, read: disk.btrfsSuperblock(of:)))
      XCTAssertEqual(peerCheck.deviceCount, 2)
      XCTAssertEqual(peerCheck.peers.map(\.identifier), ["disk0s3"])

      // 4. Per-row Erase of the Fedora row warns about disk0s3 and deletes s4..s7.
      let fedoraPlan = try AuroraRemovalPlan(erasing: stubUUID, disks: disk, collect: collect)
      let fedoraTicket = fedoraPlan.ticket(id: UUID())
      XCTAssertEqual(fedoraTicket.kind, .eraseToFreeSpace)
      XCTAssertTrue(fedoraTicket.erases(exactly: [stubUUID, espUUID, bootUUID, member1UUID]))
      XCTAssertTrue(
        fedoraTicket.notes.contains {
          $0.contains("disk0s7") && $0.contains("2-device Btrfs") && $0.contains("disk0s3")
        }, fedoraTicket.notes.joined(separator: "\n"))
      try AuroraRemovalExecutor(disks: disk, collect: collect).execute(fedoraPlan) { _ in }

      // 5. Per-row Erase of the 27.9 GB Linux member deletes disk0s3 and merges
      // both old Linux regions into one contiguous ~172 GB free extent after macOS.
      let member2Plan = try AuroraRemovalPlan(erasing: member2UUID, disks: disk, collect: collect)
      let member2Ticket = member2Plan.ticket(id: UUID())
      XCTAssertEqual(member2Ticket.kind, .eraseToFreeSpace)
      XCTAssertTrue(member2Ticket.erases(exactly: [member2UUID]))
      XCTAssertTrue(
        member2Ticket.notes.contains {
          $0.contains("disk0s3") && $0.contains("not among the remaining partitions on this disk")
        }, member2Ticket.notes.joined(separator: "\n"))
      let expectedMergedFree = NativeInspectionMath.alignDown(recovery.offset - macOS.end)
      XCTAssertEqual(member2Ticket.freedBytes, expectedMergedFree)
      try AuroraRemovalExecutor(disks: disk, collect: collect).execute(member2Plan) { _ in }

      // 6. Both Linux members are gone; macOS, ISC, and Recovery are untouched;
      // one contiguous free-space install target and Return Free Space are ready.
      let after = try collect()
      XCTAssertEqual(
        after.snapshot.partitions.map(\.uuid), [iscUUID, macOSStoreUUID, recoveryUUID])
      XCTAssertEqual(after.snapshot.partitions[1].size, macOSSize)
      let transcript = try NativeDiskInventory.transcript(
        device: "apple,j700", snapshot: after.snapshot, containers: after.containers,
        metadata: NativeInspectionPolicy.sealed().baselineMetadata, stubBytes: stubSize)
      let inventory = try XCTUnwrap(
        AppleInstallerTrustCore().validateEngineTranscript(transcript).inventory)
      let free = try XCTUnwrap(
        inventory.candidates.first { $0.kind == "free" && $0.offsetBytes == macOS.end })
      XCTAssertEqual(free.lengthBytes, expectedMergedFree)
      let removalAfter = try RemovalLayout.recognize(after.snapshot)
      guard case .freeSpace(let keptMacOS, let targetBytes) = removalAfter else {
        return XCTFail("Expected reclaimable freeSpace after erasing both Linux rows")
      }
      XCTAssertEqual(keptMacOS.uuid, macOSStoreUUID)
      XCTAssertEqual(targetBytes, recovery.offset - macOS.offset)
    }

    func testAStartupVolumeBehindItsLinuxIsErasedTogetherWithIt() throws {
      let fixture = try Fixture.base()
      let esp = fixture.add(
        "EFI", uuid: Fixture.uuid(700), size: 500 << 20, name: "EFI", after: 40 << 30)
      let boot = fixture.add("Linux Filesystem", uuid: Fixture.uuid(710), size: 1 << 30)
      let root = fixture.add("Linux Filesystem", uuid: Fixture.uuid(720), size: 4 << 30)
      let stub = fixture.addContainer(
        uuid: Fixture.uuid(740), size: 8 << 30, after: 0,
        volumes: Fixture.systemVolumes("Lab Linux", number: 75),
        systems: [
          NativeSystemVolumeFacts(
            group: Fixture.uuid(759), label: "Lab Linux", stub: true, version: "27.2",
            bootPartitions: [esp])
        ])
      let before = fixture.disk.state.partitions
      let plan = try AuroraRemovalPlan(
        erasing: stub, disks: fixture.disk, collect: fixture.collect)
      XCTAssertTrue(plan.ticket(id: UUID()).erases(exactly: [esp, boot, root, stub]))
      // The container still goes first.
      XCTAssertEqual(plan.members.map(\.uuid), [stub, esp, boot, root])
      try AuroraRemovalExecutor(disks: fixture.disk, collect: fixture.collect).execute(plan) {
        _ in
      }
      XCTAssertEqual(
        fixture.disk.operations,
        ["container:\(stub)", "erase:\(esp)", "erase:\(boot)", "erase:\(root)"])
      XCTAssertEqual(
        fixture.disk.state.partitions,
        before.filter { ![esp, boot, root, stub].contains($0.uuid) })
    }

    func testErasingLinuxKeepsTheNextSystemsEFIOnAMultibootMac() throws {
      // The J516c had an alignment gap before Windows data. Windows Setup
      // can also put a reserved or recovery partition after the EFI partition,
      // and macOS reports some Windows GPT types by raw GUID.
      let layouts: [(gap: UInt64, intermediates: [String])] = [
        (0, []), (8 << 30, []),
        (0, ["Microsoft Reserved"]), (8 << 30, ["Microsoft Reserved"]),
        (0, ["E3C9E316-0B5C-4DB8-817D-F92DF00215AE"]),
        (0, ["Windows Recovery"]), (8 << 30, ["Windows Recovery"]),
        (0, ["DE94BBA4-06D1-4D40-A16A-BFD50179D6AC"]),
        (0, ["Microsoft Reserved", "Windows Recovery"]),
        (8 << 30, ["Microsoft Reserved", "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC"]),
      ]
      for (gap, intermediates) in layouts {
        let fixture = try Fixture.base()
        let esp = fixture.add(
          "EFI", uuid: Fixture.uuid(801), size: 512 << 20, name: "EFI - AUROR", after: 1 << 30)
        let boot = fixture.add("Linux Filesystem", uuid: Fixture.uuid(802), size: 1 << 30)
        let winEFI = fixture.add(
          "EFI", uuid: Fixture.uuid(803), size: 512 << 20,
          name: gap == 0 ? "WINEFI" : "", after: gap)
        for (offset, intermediate) in intermediates.enumerated() {
          fixture.add(
            intermediate, uuid: Fixture.uuid(805 + offset),
            size: intermediate.lowercased().contains("reserved")
              || intermediate.hasPrefix("E3C9E316") ? 16 << 20 : 768 << 20)
        }
        fixture.add(
          "Microsoft Basic Data", uuid: Fixture.uuid(804), size: 20 << 30,
          name: "Windows11", after: intermediates.isEmpty ? 16 << 20 : 0)
        let before = fixture.disk.state.partitions
        let layout = try NativeDiskLayout(fixture.collect())
        let row = layout.regions.first { $0.uuid == winEFI }
        XCTAssertEqual(row?.kind, .other)
        XCTAssertTrue(row?.name.contains("EFI") == true)
        XCTAssertEqual(row?.isErasable, false)
        XCTAssertThrowsError(
          try AuroraRemovalPlan(erasing: winEFI, disks: fixture.disk, collect: fixture.collect))
        let plan = try AuroraRemovalPlan(
          erasing: esp, disks: fixture.disk, collect: fixture.collect)
        XCTAssertEqual(plan.members.map(\.uuid), [esp, boot])
        try AuroraRemovalExecutor(disks: fixture.disk, collect: fixture.collect).execute(plan) {
          _ in
        }
        XCTAssertEqual(
          fixture.disk.state.partitions, before.filter { $0.uuid != esp && $0.uuid != boot })
      }
    }

    func testErasingLinuxKeepsAnotherLinuxOrUnknownSystemsEFIAfterIt() throws {
      // Another Linux immediately after our Linux stays in its own row and is
      // never folded into our erase plan.
      do {
        let fixture = try Fixture.base()
        let esp1 = fixture.add(
          "EFI", uuid: Fixture.uuid(821), size: 512 << 20, name: "EFI - AUROR", after: 1 << 30)
        let root1 = fixture.add("Linux Filesystem", uuid: Fixture.uuid(822), size: 10 << 30)
        let esp2 = fixture.add(
          "EFI", uuid: Fixture.uuid(823), size: 512 << 20, name: "EFI - OTHER")
        let root2 = fixture.add("Linux Filesystem", uuid: Fixture.uuid(824), size: 10 << 30)
        let before = fixture.disk.state.partitions
        let layout = try NativeDiskLayout(fixture.collect())
        let first = try XCTUnwrap(layout.regions.first { $0.uuid == esp1 })
        let second = try XCTUnwrap(layout.regions.first { $0.uuid == esp2 })
        XCTAssertEqual(first.memberUUIDs, [esp1, root1])
        XCTAssertEqual(second.memberUUIDs, [esp2, root2])
        let plan = try AuroraRemovalPlan(
          erasing: esp1, disks: fixture.disk, collect: fixture.collect)
        XCTAssertEqual(plan.members.map(\.uuid), [esp1, root1])
        try AuroraRemovalExecutor(disks: fixture.disk, collect: fixture.collect).execute(plan) {
          _ in
        }
        XCTAssertEqual(
          fixture.disk.state.partitions, before.filter { $0.uuid != esp1 && $0.uuid != root1 })
      }

      // An unknown system's EFI (FreeBSD, unknown GUID, or lone EFI) is kept
      // out of our Linux row and is never erasable on its own.
      let unknownFollowers: [String?] = [
        "516E7CB6-6ECF-11D6-8FF8-00022D09712B",
        "11111111-2222-3333-4444-555555555555",
        nil,
      ]
      for follower in unknownFollowers {
        for gap: UInt64 in [0, 4 << 30] {
          let fixture = try Fixture.base()
          let esp = fixture.add(
            "EFI", uuid: Fixture.uuid(831), size: 512 << 20, name: "EFI - AUROR", after: 1 << 30)
          let boot = fixture.add("Linux Filesystem", uuid: Fixture.uuid(832), size: 1 << 30)
          let otherEFI = fixture.add(
            "EFI", uuid: Fixture.uuid(833), size: 512 << 20, name: "OTHER", after: gap)
          if let follower {
            fixture.add(follower, uuid: Fixture.uuid(834), size: 8 << 30)
          }
          let before = fixture.disk.state.partitions
          let layout = try NativeDiskLayout(fixture.collect())
          let row = try XCTUnwrap(layout.regions.first { $0.uuid == otherEFI })
          XCTAssertEqual(row.kind, .other)
          XCTAssertFalse(row.isErasable)
          XCTAssertThrowsError(
            try AuroraRemovalPlan(erasing: otherEFI, disks: fixture.disk, collect: fixture.collect))
          let plan = try AuroraRemovalPlan(
            erasing: esp, disks: fixture.disk, collect: fixture.collect)
          XCTAssertEqual(plan.members.map(\.uuid), [esp, boot])
          try AuroraRemovalExecutor(disks: fixture.disk, collect: fixture.collect).execute(plan) {
            _ in
          }
          XCTAssertEqual(
            fixture.disk.state.partitions, before.filter { $0.uuid != esp && $0.uuid != boot })
        }
      }
    }

    func testAPartitionWithAnotherFileSystemIsErasedAndAnAPFSDataContainerDeleted() throws {
      var fixture = try Fixture.base()
      let windows = fixture.add(
        "Microsoft Basic Data", uuid: Fixture.uuid(501), size: 40 << 30, name: "BOOTCAMP",
        after: 6 << 30)
      let data = fixture.addContainer(
        uuid: Fixture.uuid(601), size: 20 << 30, after: 1 << 30,
        volumes: [RemovalVolume(uuid: Fixture.uuid(611), name: "Archive", roles: [])])
      for (anchor, title, operation) in [
        (windows, "Partition “BOOTCAMP”", "erase:\(windows)"),
        (data, "APFS container “Archive”", "container:\(data)"),
      ] {
        let disk = FakeRemovalDisk(fixture.disk.state, install: nil)
        let collect = fixture.collector(disk)
        let plan = try AuroraRemovalPlan(erasing: anchor, disks: disk, collect: collect)
        XCTAssertEqual(plan.members.map(\.uuid), [anchor])
        XCTAssertEqual(plan.ticket(id: UUID()).deletions.map(\.title), [title])
        // Another file system can't be what the Mac starts up from.
        XCTAssertNil(plan.startup)
        try AuroraRemovalExecutor(disks: disk, collect: collect).execute(plan) { _ in }
        XCTAssertEqual(disk.operations, [operation])
      }
    }

    func testEraseProtectsTheRunningMacOSApplesPartitionsAndKeptBootChains() throws {
      var fixture = try Fixture.base()
      // A container with a full system (a Library) but no readable version.
      let full = fixture.addContainer(
        uuid: Fixture.uuid(701), size: 30 << 30, after: 1 << 30,
        volumes: Fixture.systemVolumes("Old macOS", number: 71),
        systems: [
          NativeSystemVolumeFacts(
            group: Fixture.uuid(719), label: "Old macOS", stub: false, version: nil)
        ])
      // A startup container with no EFI partition of its own, whose
      // bootloader names an EFI partition further along.
      let esp = Fixture.uuid(811)
      fixture.addContainer(
        uuid: Fixture.uuid(801), size: 2_499_805_184, after: 1 << 30,
        volumes: Fixture.systemVolumes("Asahi", number: 81),
        systems: [
          NativeSystemVolumeFacts(
            group: Fixture.uuid(819), label: "Asahi", stub: true, version: "13.5",
            bootPartitions: [esp])
        ])
      fixture.add("EFI", uuid: esp, size: 500 << 20, name: "EFI - ASAHI", after: 2 << 30)
      fixture.add("Linux Filesystem", uuid: Fixture.uuid(812), size: 4 << 30)
      let disk = FakeRemovalDisk(fixture.disk.state, install: nil)
      let collect = fixture.collector(disk)
      func refusal(_ anchor: String) -> String? {
        do {
          _ = try AuroraRemovalPlan(erasing: anchor, disks: disk, collect: collect)
          return nil
        } catch { return (error as? RemovalFailure)?.message }
      }
      let snapshot = disk.state
      let protected = [
        snapshot.macOSStoreUUID,
        snapshot.partitions.first { $0.type == "Apple_APFS_ISC" }!.uuid,
        snapshot.partitions.first { $0.type == "Apple_APFS_Recovery" }!.uuid,
      ]
      for anchor in protected {
        XCTAssertEqual(refusal(anchor), RemovalText.eraseTargetGone, anchor)
      }
      XCTAssertNil(refusal(full))
      XCTAssertEqual(
        refusal(esp),
        "“Asahi” starts Linux from the EFI partition disk0s6. Erase “Asahi” together with it. Nothing was changed."
      )
      // The screen offers none of them, for the same reasons.
      let layout = try NativeDiskLayout(collect())
      for region in layout.regions where region.uuid == esp {
        XCTAssertFalse(region.isErasable)
        XCTAssertNotNil(region.eraseRefusal)
      }
      XCTAssertFalse(layout.regions.contains { $0.kind == .macOS && $0.isErasable })
      XCTAssertFalse(layout.regions.contains { $0.kind == .appleSystem && $0.isErasable })
      // The startup container itself may go; its EFI partition is no longer
      // needed by anything that stays.
      XCTAssertNil(refusal(Fixture.uuid(801)))
      XCTAssertTrue(disk.operations.isEmpty)
    }

    func testErasingASecondaryMacOSDeletesOnlyItsContainerAndPreservesTheRunningMacOS()
      throws
    {
      let fixture = try Fixture.base()
      let secondary = fixture.addContainer(
        uuid: Fixture.uuid(701), size: 60 << 30, after: 1 << 30,
        volumes: Fixture.systemVolumes("Second macOS", number: 71),
        systems: [
          NativeSystemVolumeFacts(
            group: Fixture.uuid(719), label: "Second macOS", stub: false, version: "27.2")
        ])
      let before = fixture.disk.state
      let layout = try NativeDiskLayout(fixture.collect())
      let row = try XCTUnwrap(layout.regions.first { $0.uuid == secondary })
      XCTAssertEqual(row.kind, .macOS)
      XCTAssertTrue(row.isErasable)
      let plan = try AuroraRemovalPlan(
        erasing: secondary, disks: fixture.disk, collect: fixture.collect)
      XCTAssertEqual(plan.members.map(\.uuid), [secondary])
      XCTAssertEqual(plan.ticket(id: UUID()).deletions.count, 1)
      try AuroraRemovalExecutor(disks: fixture.disk, collect: fixture.collect).execute(plan) {
        _ in
      }
      XCTAssertEqual(fixture.disk.operations, ["container:\(secondary)"])
      XCTAssertEqual(
        fixture.disk.state.partitions,
        before.partitions.filter { $0.uuid != secondary })
      XCTAssertEqual(
        fixture.disk.state.containers,
        before.containers.filter { $0.storeUUID != secondary })
    }

    /// The review draws only each line's title, so it has to name everything
    /// a person could miss in the container.
    func testTheReviewNamesEverySystemAndDataVolumeOfAContainer() throws {
      let backup = RemovalVolume(uuid: Fixture.uuid(741), name: "Backups", roles: ["Backup"])
      let photos = RemovalVolume(uuid: Fixture.uuid(742), name: "Photo Archive", roles: [])
      let music = RemovalVolume(uuid: Fixture.uuid(743), name: "Music", roles: [])
      let leftData = RemovalVolume(
        uuid: Fixture.uuid(744), name: "Old Mac - Data", roles: ["Data"], group: Fixture.uuid(744))
      let systems =
        Fixture.systemVolumes("macOS Beta", number: 71)
        + Fixture.systemVolumes("macOS Work", number: 72)
      let cases: [([RemovalVolume], String)] = [
        (
          systems + [photos, backup],
          "Startup container “macOS Beta”, “macOS Work”, “Photo Archive”, “Backups”"
        ),
        ([photos, music], "APFS container “Photo Archive”, “Music”"),
        ([leftData], "APFS container “Old Mac - Data”"),
        (Fixture.systemVolumes("macOS Beta", number: 71), "Startup container “macOS Beta”"),
      ]
      for (volumes, title) in cases {
        let fixture = try Fixture.base()
        let store = fixture.addContainer(
          uuid: Fixture.uuid(701), size: 60 << 30, after: 1 << 30, volumes: volumes)
        let part = try XCTUnwrap(fixture.disk.state.partitions.first { $0.uuid == store })
        XCTAssertEqual(RemovalText.erasedItem(part, fixture.disk.state).title, title)
      }
    }

    func testTheRunningStoreIsProtectedEvenWhenItIsNotTheFirstMacOS() throws {
      let fixture = try Fixture.base()
      let secondary = fixture.addContainer(
        uuid: Fixture.uuid(701), size: 60 << 30, after: 1 << 30,
        volumes: Fixture.systemVolumes("Second macOS", number: 71),
        systems: [
          NativeSystemVolumeFacts(
            group: Fixture.uuid(719), label: "Second macOS", stub: false, version: "27.2")
        ])
      let before = fixture.disk.state
      let container = try XCTUnwrap(before.containers.first { $0.storeUUID == secondary })
      let snapshot = RemovalSnapshot(
        disk: before.disk, devicePath: before.devicePath, diskSize: before.diskSize,
        macOSStoreUUID: secondary, macOSContainerUUID: container.uuid,
        partitions: before.partitions, containers: before.containers)
      let disk = NativeCollectedDisk(snapshot: snapshot, containers: fixture.facts.value)
      let running = try XCTUnwrap(snapshot.partitions.first { $0.uuid == secondary })
      let previous = try XCTUnwrap(
        snapshot.partitions.first { $0.uuid == before.macOSStoreUUID })
      XCTAssertEqual(
        NativePartitionErase.refusal(members: [running], disk: disk),
        "The macOS you’re running is never erased.")
      XCTAssertNil(NativePartitionErase.refusal(members: [previous], disk: disk))
      let layout = try NativeDiskLayout(disk)
      XCTAssertFalse(try XCTUnwrap(layout.regions.first { $0.uuid == secondary }).isErasable)
      XCTAssertTrue(
        try XCTUnwrap(layout.regions.first { $0.uuid == before.macOSStoreUUID }).isErasable)
    }

    // MARK: Execution

    func testErasingWhatTheMacStartsUpFromSetsMacOSFirst() throws {
      let fixture = try Fixture.twoInstallations()
      fixture.disk.startupState = .other("Aurora Fedora Remix")
      fixture.disk.startupAfterSet = [.success(.macOS)]
      let plan = try AuroraRemovalPlan(
        erasing: Fixture.auroraStub, disks: fixture.disk, collect: fixture.collect)
      XCTAssertEqual(plan.startup, .other("Aurora Fedora Remix"))
      XCTAssertNotNil(plan.ticket(id: UUID()).startupDisk)
      try AuroraRemovalExecutor(disks: fixture.disk, collect: fixture.collect).execute(
        plan, authorization: try authorization()
      ) { _ in }
      XCTAssertEqual(fixture.disk.startupWrites.map(\.afterDeletion), [false])
      XCTAssertEqual(fixture.disk.operations.count, 4)
    }

    func testAStartupChangeSinceReviewStopsAnEraseOfAStartupContainer() throws {
      let fixture = try Fixture.twoInstallations()
      let plan = try AuroraRemovalPlan(
        erasing: Fixture.auroraStub, disks: fixture.disk, collect: fixture.collect)
      XCTAssertNil(plan.startup)
      // The Mac was set to start up from the installation after review.
      fixture.disk.startupState = .other("Aurora Fedora Remix")
      XCTAssertThrowsError(
        try AuroraRemovalExecutor(disks: fixture.disk, collect: fixture.collect).execute(
          plan, authorization: try authorization()
        ) { _ in XCTFail("nothing may be recorded") }
      ) { XCTAssertEqual(($0 as? RemovalFailure)?.message, RemovalText.startupChanged) }
      XCTAssertTrue(fixture.disk.operations.isEmpty)
      XCTAssertTrue(fixture.disk.startupWrites.isEmpty)
    }

    func testARowThatChangedSinceReviewStopsBeforeAnyChange() throws {
      let changes: [(Fixture) -> Void] = [
        // Another partition joined the row.
        { fixture in
          var state = fixture.disk.state
          let last = state.partitions.first { $0.uuid == Fixture.auroraMembers[3] }!
          state.partitions.append(
            RemovalPartition(
              identifier: "disk0s20", uuid: Fixture.uuid(990), type: "Linux Filesystem",
              offset: last.end, size: 1 << 20, name: ""))
          fixture.disk.state = state
        },
        // A container that stays now starts Linux from the row's EFI partition.
        { fixture in
          fixture.facts.value = fixture.facts.value.map { facts in
            guard facts.storeUUID == Fixture.fedoraStub else { return facts }
            return NativeContainerFacts(
              storeUUID: facts.storeUUID, capacity: facts.capacity, free: facts.free,
              preferredMinimum: facts.preferredMinimum,
              systems: facts.systems.map {
                NativeSystemVolumeFacts(
                  group: $0.group, label: $0.label, stub: true, version: $0.version,
                  bootPartitions: [Fixture.auroraMembers[1]])
              })
          }
        },
      ]
      for change in changes {
        let fixture = try Fixture.twoInstallations()
        let plan = try AuroraRemovalPlan(
          erasing: Fixture.auroraStub, disks: fixture.disk, collect: fixture.collect)
        change(fixture)
        XCTAssertThrowsError(
          try AuroraRemovalExecutor(disks: fixture.disk, collect: fixture.collect).execute(plan) {
            _ in XCTFail("nothing may be recorded")
          })
        XCTAssertTrue(fixture.disk.operations.isEmpty)
      }
    }

    // MARK: Review findings

    func testABusyVolumeIsRefusedBeforeAnythingIsRecorded() async throws {
      let fixture = try Fixture.twoInstallations()
      fixture.disk.busy = [Fixture.auroraMembers[2]]
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let service = server(root: root, fixture: fixture)
      let review = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil, erasing: Fixture.auroraStub)
      let ticket = try XCTUnwrap(review.ticket)
      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization(),
        erasing: Fixture.auroraStub)
      XCTAssertFalse(result.completed)
      XCTAssertFalse(result.requiresReview)
      XCTAssertTrue(result.message.contains("Eject it or quit the apps using it"), result.message)
      XCTAssertTrue(result.message.hasSuffix("The disk wasn’t changed."), result.message)
      XCTAssertTrue(fixture.disk.operations.isEmpty)
      let records = try FileManager.default.contentsOfDirectory(atPath: root.path)
        .filter { $0.hasPrefix("removal-") }
      XCTAssertEqual(records, [])
      // Nothing blocks a fresh review.
      _ = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil, erasing: Fixture.auroraStub)
    }

    func testAFailedFirstDeletionLeavesTheInstallerUsable() async throws {
      for failAt in [1, 2] {
        let fixture = try Fixture.twoInstallations(failAt: failAt)
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = server(root: root, fixture: fixture)
        let review = try await service.removal(
          ticketID: nil, confirmation: "", authorization: nil, erasing: Fixture.auroraStub)
        let ticket = try XCTUnwrap(review.ticket)
        let result = try await service.removal(
          ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization(),
          erasing: Fixture.auroraStub)
        XCTAssertFalse(result.completed)
        XCTAssertFalse(result.requiresReview, result.message)
        XCTAssertTrue(
          result.message.contains(failAt == 1 ? "Nothing was erased" : "1 of its 4 partitions"),
          result.message)
        // The disk is the reviewed layout minus what went: a fresh scan
        // plans what is left.
        let next = try await service.removal(
          ticketID: nil, confirmation: "", authorization: nil,
          erasing: failAt == 1 ? Fixture.auroraStub : Fixture.auroraMembers[1])
        XCTAssertNotNil(next.ticket, next.message)
      }
    }

    func testAFailedDeletionThatLeftTheDiskUnexpectedStaysForReview() async throws {
      let fixture = try Fixture.twoInstallations()
      fixture.disk.removesThenFails = Fixture.auroraMembers[1]
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let service = server(root: root, fixture: fixture)
      let review = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil, erasing: Fixture.auroraStub)
      let ticket = try XCTUnwrap(review.ticket)
      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization(),
        erasing: Fixture.auroraStub)
      XCTAssertTrue(result.requiresReview, result.message)
      do {
        _ = try await service.removal(
          ticketID: nil, confirmation: "", authorization: nil, erasing: Fixture.fedoraStub)
        XCTFail("an unexplained layout must block further changes")
      } catch {}
    }

    func testAnUnreadableBootloaderKeepsEveryEFIPartition() throws {
      var fixture = try Fixture.base()
      fixture.addContainer(
        uuid: Fixture.uuid(801), size: 2_499_805_184, after: 1 << 30,
        volumes: Fixture.systemVolumes("Asahi", number: 81),
        systems: [
          NativeSystemVolumeFacts(
            group: Fixture.uuid(819), label: "Asahi", stub: true, version: "13.5")
        ])
      let esp = fixture.add("EFI", uuid: Fixture.uuid(811), size: 500 << 20, after: 2 << 30)
      fixture.add("Linux Filesystem", uuid: Fixture.uuid(812), size: 4 << 30)
      XCTAssertThrowsError(
        try AuroraRemovalPlan(erasing: esp, disks: fixture.disk, collect: fixture.collect)
      ) {
        XCTAssertEqual(
          ($0 as? RemovalFailure)?.message,
          "The installer can’t tell which EFI partition “Asahi” starts from, so it won’t erase any while “Asahi” is there. Erase “Asahi” first. Nothing was changed."
        )
      }
      // The container itself may still go.
      XCTAssertNoThrow(
        try AuroraRemovalPlan(
          erasing: Fixture.uuid(801), disks: fixture.disk, collect: fixture.collect))
    }

    func testABootObjectThatCantBeReadIsUnknownNotAnInspectionFailure() {
      struct Refusing: RemovalFileReading {
        func read(_ components: [String], limit: Int) throws -> Data? {
          throw RemovalFailure(message: "too large")
        }
      }
      struct Missing: RemovalFileReading {
        func read(_ components: [String], limit: Int) throws -> Data? { nil }
      }
      struct Naming: RemovalFileReading {
        let value: String
        func read(_ components: [String], limit: Int) throws -> Data? {
          Data("STACKBOT\(value)\0".utf8)
        }
      }
      XCTAssertNil(NativeDiskCollector.bootPartitions(Refusing()))
      XCTAssertNil(NativeDiskCollector.bootPartitions(Missing()))
      XCTAssertTrue(NativeDiskCollector.bootPartitionProbe(Missing()).missing)
      XCTAssertFalse(NativeDiskCollector.bootPartitionProbe(Refusing()).missing)
      XCTAssertEqual(NativeDiskCollector.bootPartitions(Naming(value: "other=1")), [])
      XCTAssertEqual(
        NativeDiskCollector.bootPartitions(
          Naming(value: "chosen.asahi,efi-system-partition=\(Fixture.uuid(811).lowercased())")),
        [Fixture.uuid(811)])
    }

    func testBootPartitionProbeDistinguishesPermissionDeniedAndAcceptsPaddedBootObjects() throws {
      struct Denied: RemovalFileReading {
        func read(_ components: [String], limit: Int) throws -> Data? {
          throw RemovalFailure(message: "permission denied", permissionDenied: true)
        }
      }
      struct OtherFailure: RemovalFileReading {
        func read(_ components: [String], limit: Int) throws -> Data? {
          throw RemovalFailure(message: "too large")
        }
      }
      struct Padded: RemovalFileReading {
        let esp: String
        func read(_ components: [String], limit: Int) throws -> Data? {
          XCTAssertEqual(limit, RemovalEvidence.maximumStubBootObjectBytes)
          XCTAssertGreaterThanOrEqual(limit, 150 << 20)
          var image = AuroraRemovalTests.auroraStage1(esp: esp)
          image.append(Data(count: 70 << 20))
          return image
        }
      }
      let denied = NativeDiskCollector.bootPartitionProbe(Denied())
      XCTAssertNil(denied.partitions)
      XCTAssertTrue(denied.permissionDenied)
      let failed = NativeDiskCollector.bootPartitionProbe(OtherFailure())
      XCTAssertNil(failed.partitions)
      XCTAssertFalse(failed.permissionDenied)
      XCTAssertFalse(failed.missing)
      let padded = NativeDiskCollector.bootPartitionProbe(
        Padded(esp: Fixture.uuid(811).lowercased()))
      XCTAssertEqual(padded.partitions, [Fixture.uuid(811)])
      XCTAssertFalse(padded.permissionDenied)

      // RemovalFileTree marks EACCES as permissionDenied when running unprivileged.
      if geteuid() != 0 {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("boot.bin")
        try Data("stage1".utf8).write(to: file)
        XCTAssertEqual(chmod(file.path, 0o000), 0)
        defer { _ = chmod(file.path, 0o600) }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        let tree = try RemovalFileTree(descriptor: fd)
        XCTAssertThrowsError(try tree.read(["boot.bin"], limit: 1 << 20)) {
          let failure = $0 as? RemovalFailure
          XCTAssertEqual(failure?.permissionDenied, true)
        }
      }
    }

    /// J413: a system with the disk's only EFI partition, and the startup
    /// volume of an old test whose bootloader can't be read.
    func testALeftoverStartupVolumeDoesntKeepTheOnlyLinuxSystem() throws {
      func disk(
        names: Bool = true, unreadable: Bool? = nil, extra: String? = nil
      ) throws -> (NativeCollectedDisk, [RemovalPartition]) {
        let fixture = try Fixture.base()
        let esp = Fixture.uuid(811)
        let stub = fixture.addContainer(
          uuid: Fixture.uuid(801), size: 2_499_805_184, after: 1 << 30,
          volumes: Fixture.systemVolumes("Fedora", number: 81),
          systems: [
            NativeSystemVolumeFacts(
              group: Fixture.uuid(819), label: "Fedora", stub: true, version: "27.2",
              bootPartitions: names ? [esp] : unreadable == nil ? [Fixture.uuid(899)] : nil,
              bootPartitionsPermissionDenied: unreadable)
          ])
        fixture.add("EFI", uuid: esp, size: 500 << 20)
        fixture.add("Linux Filesystem", uuid: Fixture.uuid(812), size: 4 << 30)
        if let extra {
          fixture.add(extra, uuid: Fixture.uuid(813), size: 4 << 30, after: 1 << 30)
        }
        fixture.addContainer(
          uuid: Fixture.uuid(901), size: 6 << 30, after: 1 << 30,
          volumes: Fixture.systemVolumes("Aurora Linux", number: 91),
          systems: [
            NativeSystemVolumeFacts(
              group: Fixture.uuid(919), label: "Aurora Linux", stub: true, version: "27.2")
          ])
        let disk = try fixture.collect()
        let members = [stub, esp, Fixture.uuid(812)]
        return (disk, disk.snapshot.partitions.filter { members.contains($0.uuid) })
      }
      let (only, members) = try disk()
      XCTAssertEqual(members.count, 3)
      XCTAssertNil(NativePartitionErase.refusal(members: members, disk: only))
      // Without its own startup container the row could be the leftover's.
      XCTAssertNotNil(
        NativePartitionErase.refusal(
          members: members.filter { $0.type != "Apple_APFS" }, disk: only))
      // Something else on the disk may be what the unread bootloader starts.
      for extra in ["EFI", "Linux Filesystem", "Microsoft Basic Data"] {
        let (other, members) = try disk(extra: extra)
        XCTAssertNotNil(NativePartitionErase.refusal(members: members, disk: other), extra)
      }
      // The system's own startup container must name the EFI partition.
      let (elsewhere, same) = try disk(names: false)
      XCTAssertNotNil(NativePartitionErase.refusal(members: same, disk: elsewhere))
      // Only root can read it: the screen leaves the decision to the helper.
      let (denied, row) = try disk(names: false, unreadable: true)
      XCTAssertNil(
        NativePartitionErase.refusal(members: row, disk: denied, deferPermissionDenied: true))
      XCTAssertNotNil(NativePartitionErase.refusal(members: row, disk: denied))
    }

    /// J413, 24 December: a finished installation, one that stopped before it
    /// got a boot object, and an old startup volume without one. None of them
    /// may hold the others back, on the screen or in the helper.
    func testInstallationsWithoutABootObjectDontHoldEachOtherBack() throws {
      let fixture = try Fixture.base()
      func add(_ title: String, _ base: Int, linux: Bool, boot: [String]?) {
        fixture.addContainer(
          uuid: Fixture.uuid(base), size: 6 << 30, after: 1 << 30,
          volumes: Fixture.systemVolumes(title, number: base / 10),
          systems: [
            NativeSystemVolumeFacts(
              group: Fixture.uuid(base + 9), label: title, stub: true, version: "27.2",
              bootPartitions: boot, bootObjectMissing: boot == nil ? true : nil)
          ])
        guard linux else { return }
        fixture.add("EFI", uuid: Fixture.uuid(base + 11), size: 500 << 20)
        fixture.add("Linux Filesystem", uuid: Fixture.uuid(base + 12), size: 1 << 30)
        fixture.add("Linux Filesystem", uuid: Fixture.uuid(base + 13), size: 4 << 30)
      }
      add("Aurora Fedora Remix 2", 500, linux: true, boot: [Fixture.uuid(511)])
      add("Aurora Fedora Remix 3", 600, linux: true, boot: nil)
      add("Aurora Fedora Remix 4", 700, linux: true, boot: nil)
      add("Aurora Linux", 900, linux: false, boot: nil)
      let layout = try NativeDiskLayout(try fixture.collect())
      for base in [500, 600, 700, 900] {
        let region = try XCTUnwrap(layout.regions.first { $0.uuid == Fixture.uuid(base) })
        XCTAssertNil(region.eraseRefusal, region.name)
        XCTAssertNoThrow(
          try AuroraRemovalPlan(
            erasing: Fixture.uuid(base), disks: fixture.disk, collect: fixture.collect),
          region.name)
      }
      // An EFI partition without its startup volume may still be anyone's.
      let disk = try fixture.collect()
      let esp = disk.snapshot.partitions.filter { $0.uuid == Fixture.uuid(611) }
      XCTAssertNotNil(NativePartitionErase.refusal(members: esp, disk: disk))
      // A boot object that names another row's EFI partition keeps that row.
      let named = try Fixture.base()
      named.addInstallation("Aurora Fedora Remix", espName: "EFI", at: 1 << 30, base: 400)
      named.addContainer(
        uuid: Fixture.uuid(900), size: 6 << 30, after: 1 << 30,
        volumes: Fixture.systemVolumes("Other", number: 90),
        systems: [
          NativeSystemVolumeFacts(
            group: Fixture.uuid(909), label: "Other", stub: true, version: "27.2",
            bootPartitions: [Fixture.uuid(410)])
        ])
      XCTAssertThrowsError(
        try AuroraRemovalPlan(
          erasing: Fixture.auroraStub, disks: named.disk, collect: named.collect))
    }

    func testPermissionDeniedBootObjectDefersOnlyOnDisplayLayoutNotInHelper() throws {
      var fixture = try Fixture.base()
      fixture.addContainer(
        uuid: Fixture.uuid(801), size: 2_499_805_184, after: 1 << 30,
        volumes: Fixture.systemVolumes("NixOS Air", number: 81),
        systems: [
          NativeSystemVolumeFacts(
            group: Fixture.uuid(819), label: "NixOS Air", stub: true, version: "13.5",
            bootPartitions: nil, bootPartitionsPermissionDenied: true)
        ])
      let esp = fixture.add("EFI", uuid: Fixture.uuid(811), size: 500 << 20, after: 2 << 30)
      fixture.add("Linux Filesystem", uuid: Fixture.uuid(812), size: 4 << 30)
      let disk = try fixture.collect()

      // The Partitions screen defers EACCES to the privileged helper.
      let display = try NativeDiskLayout(disk, deferPermissionDenied: true)
      let row = try XCTUnwrap(display.regions.first { $0.uuid == esp })
      XCTAssertNil(row.eraseRefusal)
      XCTAssertTrue(row.isErasable)

      // The helper's strict check (default) still refuses unreadable boot objects.
      let strict = try NativeDiskLayout(disk)
      XCTAssertEqual(
        strict.regions.first { $0.uuid == esp }?.eraseRefusal,
        "The installer can’t tell which EFI partition “NixOS Air” starts from, so it won’t erase any while “NixOS Air” is there. Erase “NixOS Air” first."
      )
      XCTAssertThrowsError(
        try AuroraRemovalPlan(erasing: esp, disks: fixture.disk, collect: fixture.collect)
      ) {
        XCTAssertEqual(
          ($0 as? RemovalFailure)?.message,
          "The installer can’t tell which EFI partition “NixOS Air” starts from, so it won’t erase any while “NixOS Air” is there. Erase “NixOS Air” first. Nothing was changed."
        )
      }

      // A genuinely missing or corrupt boot object still refuses on the Partitions screen.
      var missingFixture = try Fixture.base()
      missingFixture.addContainer(
        uuid: Fixture.uuid(802), size: 2_499_805_184, after: 1 << 30,
        volumes: Fixture.systemVolumes("Broken", number: 82),
        systems: [
          NativeSystemVolumeFacts(
            group: Fixture.uuid(829), label: "Broken", stub: true, version: "13.5")
        ])
      let otherESP = missingFixture.add(
        "EFI", uuid: Fixture.uuid(813), size: 500 << 20, after: 2 << 30)
      let missingDisplay = try NativeDiskLayout(
        try missingFixture.collect(), deferPermissionDenied: true)
      XCTAssertEqual(
        missingDisplay.regions.first { $0.uuid == otherESP }?.eraseRefusal,
        "The installer can’t tell which EFI partition “Broken” starts from, so it won’t erase any while “Broken” is there. Erase “Broken” first."
      )
    }

    func testApplesPartitionsAreProtectedByPositionToo() throws {
      let base = try Fixture.base()
      var snapshot = base.disk.state
      // Retype Apple's first and last partitions; position still protects them.
      snapshot.partitions = snapshot.partitions.map {
        $0.type == "Apple_APFS_ISC" || $0.type == "Apple_APFS_Recovery"
          ? RemovalPartition(
            identifier: $0.identifier, uuid: $0.uuid, type: "Linux Filesystem",
            offset: $0.offset, size: $0.size, name: $0.name)
          : $0
      }
      // A partition in the gap before macOS.
      let iscEnd = snapshot.partitions.first { $0.type == "Linux Filesystem" }!.end
      snapshot.partitions.append(
        RemovalPartition(
          identifier: "disk0s9", uuid: Fixture.uuid(950), type: "Linux Filesystem",
          offset: iscEnd + 4096, size: 1 << 20, name: ""))
      let disk = NativeCollectedDisk(snapshot: snapshot, containers: base.facts.value)
      for part in snapshot.partitions where part.uuid != snapshot.macOSStoreUUID {
        XCTAssertEqual(
          NativePartitionErase.refusal(members: [part], disk: disk),
          part.uuid == Fixture.uuid(950)
            ? nil
            : "Apple’s system partitions are never erased.", part.identifier)
      }
    }

    func testAnUnlistedAPFSContainerIsKeptButASecondarySystemMayBeErased() throws {
      var fixture = try Fixture.base()
      let unlisted = fixture.add(
        "Apple_APFS", uuid: Fixture.uuid(901), size: 20 << 30, after: 1 << 30)
      var volumes = Fixture.systemVolumes("Looks Stubbed", number: 92)
      volumes.append(RemovalVolume(uuid: Fixture.uuid(928), name: "Update", roles: ["Update"]))
      let swap = fixture.addContainer(
        uuid: Fixture.uuid(902), size: 30 << 30, after: 1 << 30, volumes: volumes,
        systems: [
          NativeSystemVolumeFacts(
            group: Fixture.uuid(929), label: "Looks Stubbed", stub: true, version: "26.6",
            bootPartitions: [])
        ])
      let disk = try fixture.collect()
      XCTAssertEqual(
        NativePartitionErase.refusal(
          members: disk.snapshot.partitions.filter { $0.uuid == unlisted }, disk: disk),
        "disk0s4 couldn’t be listed as an APFS container, so its contents can’t be reviewed for erasure."
      )
      XCTAssertNil(
        NativePartitionErase.refusal(
          members: disk.snapshot.partitions.filter { $0.uuid == swap }, disk: disk)
      )
    }

    func testTheStartupDiskChangesOnlyWhenTheRowHoldsWhatTheMacStartsFrom() throws {
      let fixture = try Fixture.twoInstallations()
      fixture.disk.startupState = .other("Fedora Linux")
      fixture.disk.startupStoreUUIDs = [Fixture.fedoraStub]
      let aurora = try AuroraRemovalPlan(
        erasing: Fixture.auroraStub, disks: fixture.disk, collect: fixture.collect)
      XCTAssertNil(aurora.startup)
      XCTAssertNil(aurora.ticket(id: UUID()).startupDisk)
      try AuroraRemovalExecutor(disks: fixture.disk, collect: fixture.collect).execute(aurora) {
        _ in
      }
      XCTAssertTrue(fixture.disk.startupWrites.isEmpty)
      let fedora = try AuroraRemovalPlan(
        erasing: Fixture.fedoraStub, disks: fixture.disk, collect: fixture.collect)
      XCTAssertEqual(fedora.startup, .other("Fedora Linux"))
    }

    func testOnlyTheErasedRowsJournalsAreRetired() async throws {
      let fixture = try Fixture.twoInstallations()
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let journals = root.appendingPathComponent("execution-journals")
      try FileManager.default.createDirectory(at: journals, withIntermediateDirectories: false)
      let aurora = try XCTUnwrap(
        fixture.disk.state.partitions.first { $0.uuid == Fixture.auroraStub })
      let fedora = try XCTUnwrap(
        fixture.disk.state.partitions.first { $0.uuid == Fixture.fedoraStub })
      func journal(_ name: String, offset: UInt64, length: UInt64) throws {
        let line = try JSONSerialization.data(withJSONObject: [
          "type": "plan", "payload": ["offset_bytes": offset, "length_bytes": length],
        ])
        try (line + Data([10])).write(to: journals.appendingPathComponent(name + ".jsonl"))
        try Data("evidence".utf8).write(
          to: journals.appendingPathComponent(name + ".jsonl.apfs-target-prepared.evidence"))
      }
      try journal("a", offset: aurora.offset, length: 8 << 30)
      try journal("b", offset: fedora.offset, length: 8 << 30)
      try Data("not a journal".utf8).write(to: journals.appendingPathComponent("c.jsonl"))
      let service = server(root: root, fixture: fixture)
      let review = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil, erasing: Fixture.auroraStub)
      let ticket = try XCTUnwrap(review.ticket)
      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization(),
        erasing: Fixture.auroraStub)
      XCTAssertTrue(result.completed, result.message)
      XCTAssertEqual(
        Set(try FileManager.default.contentsOfDirectory(atPath: journals.path)),
        ["b.jsonl", "b.jsonl.apfs-target-prepared.evidence", "c.jsonl"])
      let retired = root.appendingPathComponent(
        "retired-execution-journals/\(ticket.id.uuidString)")
      XCTAssertEqual(
        Set(try FileManager.default.contentsOfDirectory(atPath: retired.path)),
        ["a.jsonl", "a.jsonl.apfs-target-prepared.evidence"])
    }

    func testARowWithoutAStartupContainerRetiresTheJournalItOverlaps() async throws {
      var fixture = try Fixture.base()
      let esp = fixture.add("EFI", uuid: Fixture.uuid(811), size: 500 << 20, after: 2 << 30)
      fixture.add("Linux Filesystem", uuid: Fixture.uuid(812), size: 4 << 30)
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let journals = root.appendingPathComponent("execution-journals")
      try FileManager.default.createDirectory(at: journals, withIntermediateDirectories: false)
      let start = try XCTUnwrap(fixture.disk.state.partitions.first { $0.uuid == esp }).offset
      let line = try JSONSerialization.data(withJSONObject: [
        "type": "plan", "payload": ["offset_bytes": start - (2 << 30), "length_bytes": 8 << 30],
      ])
      try (line + Data([10])).write(to: journals.appendingPathComponent("stale.jsonl"))
      let service = server(root: root, fixture: fixture)
      let review = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil, erasing: esp)
      let ticket = try XCTUnwrap(review.ticket, review.message)
      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization(),
        erasing: esp)
      XCTAssertTrue(result.completed, result.message)
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: journals.path), [])
    }

    func testAStartupContainerAndASecondaryMacOSWithVMVolumesAreBothErasable() throws {
      var fixture = try Fixture.base()
      var volumes = Fixture.systemVolumes("Aurora", number: 93)
      volumes.append(RemovalVolume(uuid: Fixture.uuid(938), name: "VM", roles: ["VM"]))
      let stub = fixture.addContainer(
        uuid: Fixture.uuid(903), size: 2_499_805_184, after: 1 << 30, volumes: volumes,
        systems: [
          NativeSystemVolumeFacts(
            group: Fixture.uuid(939), label: "Aurora", stub: true, version: "26.6",
            bootPartitions: [])
        ])
      var full = Fixture.systemVolumes("Second macOS", number: 94)
      full.append(RemovalVolume(uuid: Fixture.uuid(948), name: "VM", roles: ["VM"]))
      let macOS = fixture.addContainer(
        uuid: Fixture.uuid(904), size: 60 << 30, after: 1 << 30, volumes: full,
        systems: [
          NativeSystemVolumeFacts(
            group: Fixture.uuid(949), label: "Second macOS", stub: false, version: nil)
        ])
      let disk = try fixture.collect()
      func refusal(_ uuid: String) -> String? {
        NativePartitionErase.refusal(
          members: disk.snapshot.partitions.filter { $0.uuid == uuid }, disk: disk)
      }
      XCTAssertNil(refusal(stub))
      XCTAssertNil(refusal(macOS))
    }

    func testAnUnparseableEFINameMakesTheBootloaderUnknown() {
      struct Naming: RemovalFileReading {
        func read(_ components: [String], limit: Int) throws -> Data? {
          Data(
            "STACKBOTchosen.asahi,efi-system-partition=not-a-uuid\nchosen.asahi,efi-system-partition=\(Fixture.uuid(811))\0"
              .utf8)
        }
      }
      XCTAssertNil(NativeDiskCollector.bootPartitions(Naming()))
    }

    func testAKeptContainerThatIsntListedKeepsEveryEFIPartition() throws {
      var fixture = try Fixture.base()
      fixture.add("Apple_APFS", uuid: Fixture.uuid(905), size: 20 << 30, after: 1 << 30)
      let esp = fixture.add("EFI", uuid: Fixture.uuid(811), size: 500 << 20, after: 2 << 30)
      fixture.add("Linux Filesystem", uuid: Fixture.uuid(812), size: 4 << 30)
      let disk = try fixture.collect()
      XCTAssertEqual(
        NativePartitionErase.refusal(
          members: disk.snapshot.partitions.filter { [esp, Fixture.uuid(812)].contains($0.uuid) },
          disk: disk),
        "The installer can’t tell which EFI partition disk0s4 starts from, so it won’t erase any while disk0s4 is there. Erase disk0s4 first."
      )
    }

    func testAPartitionBeforeTheRunningMacOSMayBeErased() throws {
      let base = try Fixture.base()
      var snapshot = base.disk.state
      // The running macOS sits after a Linux partition.
      let isc = snapshot.partitions.first { $0.type == "Apple_APFS_ISC" }!
      let linux = RemovalPartition(
        identifier: "disk0s9", uuid: Fixture.uuid(951), type: "Linux Filesystem",
        offset: isc.end + 4096, size: 1 << 20, name: "")
      snapshot.partitions.append(linux)
      let disk = NativeCollectedDisk(snapshot: snapshot, containers: base.facts.value)
      XCTAssertNil(NativePartitionErase.refusal(members: [linux], disk: disk))
    }

    func testABusyVolumeLeavesEverythingMountedAgainOrSaysWhatIsnt() throws {
      for failing in [Set<String>(), [Fixture.auroraMembers[0]]] {
        let fixture = try Fixture.twoInstallations()
        fixture.disk.busy = [Fixture.auroraMembers[2]]
        fixture.disk.remountFailures = failing
        let plan = try AuroraRemovalPlan(
          erasing: Fixture.auroraStub, disks: fixture.disk, collect: fixture.collect)
        XCTAssertThrowsError(
          try AuroraRemovalExecutor(disks: fixture.disk, collect: fixture.collect).execute(plan) {
            _ in XCTFail("nothing may be recorded")
          }
        ) {
          let message = ($0 as? RemovalFailure)?.message ?? ""
          XCTAssertTrue(message.hasPrefix("“disk0s6” is in use"), message)
          if failing.isEmpty {
            XCTAssertTrue(message.hasSuffix("The disk wasn’t changed."), message)
          } else {
            XCTAssertFalse(message.contains("The disk wasn’t changed."), message)
            XCTAssertTrue(message.contains("still unmounted"), message)
          }
        }
        // The volumes unmounted before the busy one are mounted again.
        XCTAssertEqual(fixture.disk.remounted, Array(Fixture.auroraMembers.prefix(2)))
        XCTAssertTrue(fixture.disk.operations.isEmpty)
      }
    }

    func testARefusedStartupCheckMountsTheUnmountedVolumesAgain() throws {
      let fixture = try Fixture.twoInstallations()
      let plan = try AuroraRemovalPlan(
        erasing: Fixture.auroraStub, disks: fixture.disk, collect: fixture.collect)
      fixture.disk.startupState = .other("Aurora Fedora Remix")
      XCTAssertThrowsError(
        try AuroraRemovalExecutor(disks: fixture.disk, collect: fixture.collect).execute(
          plan, authorization: try authorization()
        ) { _ in }
      )
      XCTAssertEqual(fixture.disk.remounted, Fixture.auroraMembers)
    }

    func testAOneTimeStartupChoiceDoesntHideThePersistentOne() throws {
      let fixture = try Fixture.twoInstallations()
      // Persistent startup from Aurora, a one-time choice of Fedora.
      fixture.disk.startupState = .nextStartupOverride
      fixture.disk.startupStoreUUIDs = [Fixture.auroraStub, Fixture.fedoraStub]
      for stub in [Fixture.auroraStub, Fixture.fedoraStub] {
        let plan = try AuroraRemovalPlan(
          erasing: stub, disks: fixture.disk, collect: fixture.collect)
        XCTAssertEqual(plan.startup, .nextStartupOverride, stub)
      }
    }

    func testReturningFreeSpaceToMacOSRetiresTheJournalOfTheSpaceItTakes() async throws {
      let disk = FakeRemovalDisk(RemovalFixtures.freeSpaceOnly(), install: nil)
      let macOS = try XCTUnwrap(
        disk.state.partitions.first { $0.uuid == disk.state.macOSStoreUUID })
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let journals = root.appendingPathComponent("execution-journals")
      try FileManager.default.createDirectory(at: journals, withIntermediateDirectories: false)
      let line = try JSONSerialization.data(withJSONObject: [
        "type": "plan", "payload": ["offset_bytes": macOS.end, "length_bytes": 64 << 30],
      ])
      try (line + Data([10])).write(to: journals.appendingPathComponent("earlier.jsonl"))
      let service = ClosedEngineHelperServer(
        workingDirectory: root, executor: NoHandoff(),
        credentialValidator: AcceptingCredentials(), removalDisks: disk,
        removalAdminValidator: { _ in })
      let review = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(review.ticket, review.message)
      XCTAssertEqual(ticket.kind, .freeSpace)
      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
      XCTAssertTrue(result.completed, result.message)
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: journals.appendingPathComponent("earlier.jsonl").path))
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: root.appendingPathComponent(
            "retired-execution-journals/\(ticket.id.uuidString)/earlier.jsonl"
          ).path))
    }

    // MARK: The helper service

    func testAnEraseTicketRunsOnlyAsThatEraseAndLeavesTheHelperJournalsForOtherRows()
      async throws
    {
      let fixture = try Fixture.twoInstallations()
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let service = server(root: root, fixture: fixture)
      let review = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil, erasing: Fixture.auroraStub)
      let ticket = try XCTUnwrap(review.ticket)
      XCTAssertTrue(review.message.contains("unallocated free space"), review.message)
      // Neither plain removal nor another row may use it.
      for erasing in [nil, Fixture.fedoraStub] {
        do {
          _ = try await service.removal(
            ticketID: ticket.id, confirmation: ticket.confirmation,
            authorization: authorization(), erasing: erasing)
          XCTFail("the erase ticket ran as \(erasing ?? "removal")")
        } catch {
          XCTAssertTrue(
            (error as? RemovalFailure)?.message.hasPrefix("The confirmation is incorrect") == true)
        }
      }
      XCTAssertTrue(fixture.disk.operations.isEmpty)
      // A fresh review, approved for this row, erases it.
      let fresh = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil, erasing: Fixture.auroraStub)
      let approved = try XCTUnwrap(fresh.ticket)
      let result = try await service.removal(
        ticketID: approved.id, confirmation: approved.confirmation, authorization: authorization(),
        erasing: Fixture.auroraStub.lowercased())
      XCTAssertTrue(result.completed, result.message)
      XCTAssertEqual(
        result.message,
        "“Aurora Fedora Remix” was erased. Its space is now \(RemovalText.size(approved.freedBytes!)) of unallocated free space that you can install into."
      )
      XCTAssertEqual(fixture.disk.operations.count, 4)
    }

    // MARK: Helpers

    private func server(root: URL, fixture: Fixture) -> ClosedEngineHelperServer {
      ClosedEngineHelperServer(
        workingDirectory: root, executor: NoHandoff(),
        credentialValidator: AcceptingCredentials(), removalDisks: fixture.disk,
        removalCollect: fixture.collect, removalAdminValidator: { _ in })
    }

    private func authorization() throws -> MachineOwnerAuthorization {
      try MachineOwnerAuthorization(username: "test-admin", password: Data("test-password".utf8))
    }

    private func temporaryDirectory() throws -> URL {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "erase-tests-\(UUID())")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      return root
    }
  }

  /// The inspection vector's disk (Apple system container, a 160 GiB macOS
  /// with free space after it, then Recovery) with partitions added before
  /// Recovery, and container facts as the collector reports them.
  private final class Fixture: @unchecked Sendable {
    final class Facts: @unchecked Sendable {
      var value: [NativeContainerFacts]
      init(_ value: [NativeContainerFacts]) { self.value = value }
    }

    static func uuid(_ number: Int) -> String {
      String(format: "00000000-0000-0000-0000-%012d", number)
    }
    static let auroraStub = uuid(400)
    static let auroraMembers = [uuid(400), uuid(410), uuid(420), uuid(430)]
    static let fedoraStub = uuid(800)

    let disk: FakeRemovalDisk
    let facts: Facts
    private var cursor: UInt64
    private var number = 4

    private init(disk: FakeRemovalDisk, facts: [NativeContainerFacts], cursor: UInt64) {
      self.disk = disk
      self.facts = Facts(facts)
      self.cursor = cursor
    }

    var collect: @Sendable () throws -> NativeCollectedDisk { collector(disk) }

    /// A fresh scan of `disk` as it is now.
    func collector(_ disk: FakeRemovalDisk) -> @Sendable () throws -> NativeCollectedDisk {
      let facts = self.facts
      return {
        NativeCollectedDisk(
          snapshot: disk.state,
          containers: facts.value.filter { facts in
            disk.state.partitions.contains { $0.uuid == facts.storeUUID }
          })
      }
    }

    static func base(failAt: Int? = nil) throws -> Fixture {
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
      snapshot.containers.append(
        RemovalContainer(
          uuid: snapshot.macOSContainerUUID, storeUUID: snapshot.macOSStoreUUID,
          volumes: [
            RemovalVolume(
              uuid: "00000000-0000-0000-0000-0000000000C1", name: "Macintosh HD",
              roles: ["System"], group: "00000000-0000-0000-0000-0000000000CA",
              identifier: "disk3s1")
          ]))
      let macOS = snapshot.partitions.first { $0.uuid == snapshot.macOSStoreUUID }!
      return Fixture(
        disk: FakeRemovalDisk(snapshot, install: nil, failAt: failAt),
        facts: try decode([NativeContainerFacts].self, vector["containers"]!), cursor: macOS.end)
    }

    /// Aurora's installation, a gap, then another installer's Fedora right
    /// before Recovery. Each startup container starts from its own ESP.
    static func twoInstallations(failAt: Int? = nil) throws -> Fixture {
      let fixture = try base(failAt: failAt)
      fixture.addInstallation(
        "Aurora Fedora Remix", espName: "EFI - AUROR", at: 40 << 30, base: 400)
      fixture.addInstallation("Fedora Linux", espName: "EFI - FEDOR", at: 1 << 30, base: 800)
      return fixture
    }

    func addInstallation(_ title: String, espName: String, at gap: UInt64, base: Int) {
      let group = Self.uuid(base + 90)
      let sizes: [UInt64] = [2_499_805_184, 524_288_000, 1 << 30, 4 << 30]
      let types = ["Apple_APFS", "EFI", "Linux Filesystem", "Linux Filesystem"]
      cursor += gap
      for index in sizes.indices {
        appendPartition(
          type: types[index], uuid: Self.uuid(base + index * 10), size: sizes[index],
          name: index == 1 ? espName : "")
      }
      var state = disk.state
      state.containers.append(
        RemovalContainer(
          uuid: Self.uuid(base + 80), storeUUID: Self.uuid(base),
          volumes: Self.systemVolumes(title, number: base / 10, group: group)))
      disk.state = state
      facts.value.append(
        NativeContainerFacts(
          storeUUID: Self.uuid(base), capacity: sizes[0], free: 500_000_000, preferredMinimum: 0,
          systems: [
            NativeSystemVolumeFacts(
              group: group, label: title, stub: true, version: "26.6",
              bootPartitions: [Self.uuid(base + 10)])
          ]))
    }

    @discardableResult
    func add(
      _ type: String, uuid: String, size: UInt64, name: String = "", after gap: UInt64 = 0
    ) -> String {
      cursor += gap
      appendPartition(type: type, uuid: uuid, size: size, name: name)
      return uuid
    }

    @discardableResult
    func addContainer(
      uuid: String, size: UInt64, after gap: UInt64, volumes: [RemovalVolume],
      systems: [NativeSystemVolumeFacts] = []
    ) -> String {
      add("Apple_APFS", uuid: uuid, size: size, after: gap)
      var state = disk.state
      state.containers.append(
        RemovalContainer(
          uuid: Self.uuid(Int(uuid.suffix(4))! + 9000), storeUUID: uuid, volumes: volumes))
      disk.state = state
      facts.value.append(
        NativeContainerFacts(
          storeUUID: uuid, capacity: size, free: size / 2, preferredMinimum: 0, systems: systems))
      return uuid
    }

    static func systemVolumes(_ title: String, number: Int, group: String? = nil)
      -> [RemovalVolume]
    {
      let group = group ?? uuid(number * 10 + 9)
      return [
        RemovalVolume(
          uuid: uuid(number * 10 + 1), name: title, roles: ["System"], group: group,
          identifier: "disk\(number)s1"),
        RemovalVolume(
          uuid: group, name: title + " - Data", roles: ["Data"], group: group,
          identifier: "disk\(number)s2"),
        RemovalVolume(
          uuid: uuid(number * 10 + 3), name: "Preboot", roles: ["Preboot"],
          identifier: "disk\(number)s3"),
        RemovalVolume(
          uuid: uuid(number * 10 + 4), name: "Recovery", roles: ["Recovery"],
          identifier: "disk\(number)s4"),
      ]
    }

    private func appendPartition(type: String, uuid: String, size: UInt64, name: String) {
      var state = disk.state
      state.partitions.append(
        RemovalPartition(
          identifier: "disk0s\(number)", uuid: uuid, type: type, offset: cursor, size: size,
          name: name))
      state.partitions.sort { $0.offset < $1.offset }
      disk.state = state
      number += 1
      cursor += size
    }
  }

  private struct AcceptingCredentials: MachineOwnerCredentialValidating {
    func validate(_ authorization: MachineOwnerAuthorization) throws {}
  }

  private struct NoHandoff: ImportedEngineHandoffExecuting {
    func execute(
      _ package: ImportedEngineHandoffPackage, authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation
    ) async throws -> Data { Data() }
  }
#endif
