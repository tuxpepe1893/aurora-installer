#if os(macOS)
  import AuroraAppleInstallerTrustCore
  import XCTest

  @testable import AuroraInstallerUXCore

  /// A disk built region by region, as the inspector reports it.
  struct LayoutFixture {
    static let gb: UInt64 = 1_000_000_000
    var regions = [NativeDiskLayout.Region]()
    var offset: UInt64 = 24_576
    var number = 1
    var removable: String?

    init(startingWithAppleSystem: Bool = true) {
      if startingWithAppleSystem { add(.appleSystem, "Apple system", 524_288_000) }
    }

    @discardableResult
    mutating func add(
      _ kind: NativeDiskLayout.Kind, _ name: String, _ bytes: UInt64, free: UInt64? = nil,
      recognized: Bool = false, partial: Bool = false, members: Int = 1, refusal: String? = nil,
      hasStartupVolume: Bool = true, startsWithEFI: Bool = false, leftover: Bool = false
    ) -> String {
      let identifier = kind == .free ? nil : "disk0s\(number)"
      let uuids = identifier.map { first in
        ["uuid-\(first)"] + (1..<max(members, 1)).map { "uuid-\(first)-\($0)" }
      }
      if kind != .free { number += 1 }
      regions.append(
        NativeDiskLayout.Region(
          kind: kind, identifier: identifier, uuid: identifier.map { "uuid-\($0)" },
          offsetBytes: offset, lengthBytes: bytes, name: name, freeBytes: free,
          recognized: recognized, partial: partial, hasStartupVolume: hasStartupVolume,
          startsWithEFI: startsWithEFI,
          isRunningMacOS: kind == .macOS && number == 3,
          memberUUIDs: uuids ?? [],
          eraseRefusal: refusal
            ?? (kind == .macOS && number == 3 ? "The macOS you’re running is never erased." : nil),
          isLeftover: leftover))
      offset += bytes
      return identifier ?? "free@\(offset - bytes)"
    }

    func display(
      freeSpace: Set<UInt64>? = nil, shrinkable: [String: UInt64]? = nil,
      resettable: Set<String>? = nil, includesDownloadReserve: Bool = false
    ) -> DiskLayoutDisplay {
      var shrink = [String: UInt64]()
      for region in regions where region.kind == .macOS {
        if let id = region.identifier, let free = region.freeBytes,
          free > PlanDisplay.recommendedMacOSFreeBytes
        {
          shrink[id] = free - PlanDisplay.recommendedMacOSFreeBytes
        }
      }
      return DiskLayoutDisplay(
        layout: NativeDiskLayout(
          diskBytes: offset + 5_368_709_120, regions: regions + [recovery],
          removableStartupContainerUUID: removable),
        freeSpaceOffsets: freeSpace
          ?? Set(regions.filter { $0.kind == .free }.map(\.offsetBytes)),
        shrinkableBytes: shrinkable ?? shrink,
        resettableSources: resettable
          ?? Set(regions.filter { $0.recognized }.compactMap(\.identifier)),
        includesDownloadReserve: includesDownloadReserve,
        icon: { $0.recognized ? .auroraVolume : .internalDrive })
    }

    private var recovery: NativeDiskLayout.Region {
      NativeDiskLayout.Region(
        kind: .appleSystem, identifier: "disk0s99", offsetBytes: offset,
        lengthBytes: 5_368_709_120, name: "Recovery")
    }

    /// Two Aurora installations, free space between them, then Asahi.
    static func mixed() -> LayoutFixture {
      var disk = LayoutFixture()
      disk.add(.macOS, "Macintosh HD", 260 * gb, free: 110 * gb)
      disk.add(.linux, "Aurora Fedora Remix", 80 * gb, recognized: true)
      disk.add(.free, "Free", 36 * gb)
      disk.add(.linux, "Aurora Alarm", 48 * gb, recognized: true)
      disk.add(.linux, "Fedora Linux with KDE Plasma", 64 * gb)
      return disk
    }
  }

  final class DiskLayoutDisplayTests: XCTestCase {
    private let gb = LayoutFixture.gb

    func testASecondCopyIsntCalledSetUpOutsideThisApp() throws {
      var disk = LayoutFixture()
      disk.add(.macOS, "Macintosh HD", 260 * gb, free: 110 * gb)
      disk.add(.linux, "Aurora Fedora Remix 2", 19 * gb)
      disk.add(.linux, "Fedora Linux 2", 19 * gb)
      let rows = disk.display().rows
      XCTAssertEqual(rows[1].detail, "19 GB")
      XCTAssertEqual(rows[2].detail, "19 GB · set up outside this app")
    }

    func testEveryInstallationIsListedInDiskOrderWithItsActions() {
      let layout = LayoutFixture.mixed().display()
      XCTAssertEqual(
        layout.rows.map(\.name),
        ["Macintosh HD", "Aurora Fedora Remix", "Aurora Alarm", "Fedora Linux with KDE Plasma"])
      XCTAssertEqual(layout.rows.map(\.kind), [.macOS, .aurora, .aurora, .otherLinux])
      XCTAssertEqual(layout.rows[1].detail, "80 GB")
      XCTAssertEqual(layout.rows[1].icon, .auroraVolume)
      XCTAssertEqual(layout.rows[3].icon, .internalDrive)
      // Linux this installer didn't make can't be reset or shrunk, but Erase
      // can still make room from it.
      XCTAssertEqual(layout.rows[3].erase, .available)
      XCTAssertNil(layout.rows[3].reset)
      XCTAssertNil(layout.rows[3].shrink)
      // Every installation can be erased on its own, however many share the
      // disk; macOS never can.
      XCTAssertNil(layout.rows[0].erase)
      XCTAssertNil(layout.rows[0].eraseTarget)
      for row in layout.rows where row.kind == .aurora {
        XCTAssertEqual(row.reset, .available)
        XCTAssertEqual(row.erase, .available)
        XCTAssertEqual(row.eraseTarget?.anchorUUID, "uuid-\(row.id)")
      }
      XCTAssertEqual(
        layout.segments.map(\.kind),
        [.appleSystem, .macOS, .aurora, .free, .aurora, .otherLinux, .appleSystem])
      XCTAssertEqual(layout.segments[1].usedBytes, 150 * gb)
      XCTAssertTrue(layout.isComplex)
    }

    /// J413: an old test's startup volume was read as a second installation.
    func testALeftoverStartupVolumeIsListedLastAndNotAsASystem() throws {
      var disk = LayoutFixture()
      disk.add(.macOS, "Macintosh HD", 160 * gb, free: 30 * gb)
      let leftover = disk.add(.linux, "Aurora Linux", 7 * gb, leftover: true)
      let system = disk.add(.linux, "Aurora Fedora Remix", 73 * gb, recognized: true)
      let layout = disk.display()
      XCTAssertEqual(layout.entries.last?.id, leftover)
      XCTAssertEqual(layout.entries.dropLast().last?.id, system)
      XCTAssertEqual(layout.entries.count, 3)
      let row = try XCTUnwrap(layout.row(leftover))
      XCTAssertEqual(row.name, "Leftover startup volume")
      XCTAssertEqual(row.detail, "7 GB · “Aurora Linux” · no system attached")
      XCTAssertEqual(row.erase, .available)
      // Erase names the volume as Startup Disk does.
      XCTAssertEqual(row.eraseTarget?.name, "Aurora Linux")
      XCTAssertEqual(layout.segments.first { $0.id == leftover }?.kind, .other)
    }

    /// J616s: an EFI partition named "EFI - EDGE" and two Linux partitions
    /// with no startup container in front of them. They are unused space to
    /// reclaim, never listed by their EFI name as if they were a system.
    func testOrphanLinuxPartitionsAreUnusedSpaceNotAnInstallation() throws {
      var disk = LayoutFixture()
      disk.add(.macOS, "Macintosh HD", 260 * gb, free: 110 * gb)
      disk.add(.linux, "Aurora Fedora Remix", 80 * gb, recognized: true)
      let orphan = disk.add(
        .linux, "EFI - EDGE", 6 * gb, members: 3, hasStartupVolume: false, startsWithEFI: true)
      let layout = disk.display()
      XCTAssertEqual(
        layout.rows.map(\.name),
        ["Macintosh HD", "Aurora Fedora Remix", DiskLayoutDisplay.unusedLinuxName])
      XCTAssertFalse(layout.rows.map(\.name).contains("EFI - EDGE"))
      let row = try XCTUnwrap(layout.row(orphan))
      XCTAssertEqual(row.kind, .otherLinux)
      XCTAssertFalse(row.hasStartupVolume)
      XCTAssertTrue(row.canReclaimSpace)
      XCTAssertNil(row.startupContainerUUID)
      XCTAssertNil(row.reset)
      XCTAssertEqual(row.detail, "6 GB · no startup volume")
      // Reclaiming the space is the one action, and it deletes all three.
      XCTAssertEqual(row.erase, .available)
      XCTAssertEqual(row.eraseTarget?.name, row.name)
      XCTAssertEqual(row.eraseTarget?.memberUUIDs.count, 3)
      XCTAssertEqual(EraseSheetText.removes(row), "Removes its 3 partitions (6 GB).")
      XCTAssertFalse(layout.segments.map(\.name).contains("EFI - EDGE"))
      XCTAssertTrue(layout.rows[1].hasStartupVolume)
    }

    func testLinuxDataWithoutEFIIsNotPresentedAsUnused() throws {
      var disk = LayoutFixture()
      let id = disk.add(.linux, "EFI - EDGE", 28 * gb, hasStartupVolume: false)
      disk.add(.free, "Free", 20 * gb)
      let layout = disk.display()
      let row = try XCTUnwrap(layout.row(id))
      XCTAssertFalse(row.canReclaimSpace)
      XCTAssertEqual(row.name, "Linux partitions")
      XCTAssertEqual(row.detail, "28 GB")
      XCTAssertEqual(layout.segments.first { $0.id == id }?.name, row.name)
      XCTAssertEqual(layout.options.first?.detail, "After Linux partitions. macOS isn’t changed.")
      XCTAssertEqual(row.erase, .available)
      XCTAssertEqual(row.eraseTarget?.name, row.name)
      XCTAssertNil(row.startupContainerUUID)
      XCTAssertNil(row.reset)
    }

    func testProtectedLinuxPartitionsAreNotPresentedAsUnused() throws {
      var disk = LayoutFixture()
      let reason = "Another installation starts from this EFI partition."
      let id = disk.add(
        .linux, "EFI - EDGE", 6 * gb, members: 3, refusal: reason, hasStartupVolume: false,
        startsWithEFI: true)
      disk.add(.free, "Free", 20 * gb)
      let layout = disk.display()
      let row = try XCTUnwrap(layout.row(id))
      XCTAssertFalse(row.canReclaimSpace)
      XCTAssertEqual(row.name, "Linux partitions")
      XCTAssertEqual(row.detail, "6 GB")
      XCTAssertEqual(layout.segments.first { $0.id == id }?.name, row.name)
      XCTAssertEqual(layout.options.first?.detail, "After Linux partitions. macOS isn’t changed.")
      XCTAssertEqual(row.erase, .unavailable(reason))
      XCTAssertNil(row.eraseTarget)
      XCTAssertNil(row.startupContainerUUID)
      XCTAssertNil(row.reset)
      XCTAssertNil(layout.afterErasing(id))
    }

    func testASecondaryMacOSOffersEraseWhileTheRunningMacOSDoesNot() throws {
      var disk = LayoutFixture()
      let running = disk.add(.macOS, "Macintosh HD", 260 * gb, free: 110 * gb)
      disk.add(.free, "Free", 20 * gb)
      let secondary = disk.add(.macOS, "Second macOS", 80 * gb, free: 40 * gb)
      let layout = disk.display()
      let kept = try XCTUnwrap(layout.row(running))
      XCTAssertNil(kept.erase)
      XCTAssertNil(kept.eraseTarget)
      XCTAssertNil(layout.afterErasing(running))
      let erased = try XCTUnwrap(layout.row(secondary))
      XCTAssertEqual(erased.kind, .macOS)
      XCTAssertEqual(erased.erase, .available)
      XCTAssertEqual(erased.eraseTarget?.memberUUIDs, ["uuid-\(secondary)"])
      let after = try XCTUnwrap(layout.afterErasing(secondary))
      XCTAssertEqual(after.map(\.kind), [.appleSystem, .macOS, .free, .appleSystem])
      XCTAssertEqual(after[1].bytes, 260 * gb)
      XCTAssertEqual(after[2].bytes, 100 * gb)
    }

    func testShrinkIsOfferedFromFiftyGigabytesFreeAndAlwaysKeepsThirtyEight() {
      for (free, offered) in [(49_999_999_999, false), (50_000_000_000, true), (110 * gb, true)]
        as [(UInt64, Bool)]
      {
        var disk = LayoutFixture()
        let macOS = disk.add(.macOS, "Macintosh HD", 400 * gb, free: free)
        disk.add(.linux, "Aurora Alarm", 48 * gb, recognized: true)
        let layout = disk.display()
        let target = InstallerPlanTarget.shrink(sourceIdentifier: macOS)
        XCTAssertEqual(layout.rows[0].shrink, offered ? target : nil, "\(free)")
        XCTAssertEqual(layout.option(for: target) != nil, offered)
        if offered {
          XCTAssertEqual(layout.option(for: target)?.maximumBytes, free - 38 * gb)
          XCTAssertEqual(layout.option(for: target)?.title, "Shrink macOS")
        }
      }
      // The engine's own floor can only lower what is offered.
      var disk = LayoutFixture()
      let macOS = disk.add(.macOS, "Macintosh HD", 400 * gb, free: 110 * gb)
      disk.add(.linux, "Aurora Alarm", 48 * gb, recognized: true)
      let capped = disk.display(shrinkable: [macOS: 20 * gb])
      XCTAssertEqual(capped.options.first?.maximumBytes, 20 * gb)
      // A container the inventory won't resize offers nothing.
      XCTAssertNil(disk.display(shrinkable: [:]).rows[0].shrink)
    }

    func testFreeSpaceRightAfterMacOSIsSeparateFromShrinkingIt() {
      var disk = LayoutFixture()
      let macOS = disk.add(.macOS, "Macintosh HD", 300 * gb, free: 92 * gb)
      let gap = disk.offset
      disk.add(.free, "Free", 60 * gb)
      disk.add(.linux, "Aurora Fedora Remix", 128 * gb, recognized: true)
      let layout = disk.display()
      XCTAssertEqual(layout.options.map(\.kind), [.freeSpace, .shrink])
      let shrink = try! XCTUnwrap(layout.option(for: .shrink(sourceIdentifier: macOS)))
      // Planning can't add the adjacent free space to a shrink: the option
      // says so and offers only what shrinking gives.
      XCTAssertEqual(shrink.adjacentFreeBytes, 60 * gb)
      XCTAssertEqual(shrink.maximumBytes, 54 * gb)
      XCTAssertTrue(shrink.isEstimate)
      XCTAssertEqual(shrink.sizeText, "up to 54 GB (estimate)")
      XCTAssertTrue(
        shrink.detail.contains("Estimate before room for the download and temporary files"))
      XCTAssertTrue(shrink.detail.contains("60 GB free right after it can’t be added"))
      let exact = disk.display(includesDownloadReserve: true)
      let exactShrink = try! XCTUnwrap(exact.option(for: .shrink(sourceIdentifier: macOS)))
      XCTAssertFalse(exactShrink.isEstimate)
      XCTAssertEqual(exactShrink.sizeText, "up to 54 GB")
      XCTAssertTrue(exactShrink.detail.contains("plus room for the download and temporary files"))
      let free = try! XCTUnwrap(layout.option(for: .freeSpace(offsetBytes: gap)))
      XCTAssertEqual(free.title, "Use the free space after Macintosh HD")
      XCTAssertEqual(free.maximumBytes, 60 * gb)
      XCTAssertEqual(
        free.detail, "Between Macintosh HD and Aurora Fedora Remix. macOS isn’t changed.")
      XCTAssertEqual(disk.display().rows[1].erase, .available)
    }

    /// The Neo on 23 December: free space after macOS, then one system.
    func testFreeSpaceIsListedInDiskOrderAndIsTheFirstPreselectedChoice() throws {
      var disk = LayoutFixture()
      let macOS = disk.add(.macOS, "Macintosh HD", 266 * gb, free: 110 * gb)
      let gap = disk.add(.free, "Free", 102_500_000_000)
      let linux = disk.add(.linux, "Aurora", 126 * gb, members: 4, startsWithEFI: true)
      let layout = disk.display()
      XCTAssertEqual(layout.entries.map(\.id), [macOS, gap, linux])
      XCTAssertEqual(
        layout.entries[1], .free(id: gap, bytes: 102_500_000_000, installable: true))
      XCTAssertEqual(layout.options.map(\.id), [gap, "shrink:\(macOS)"])
      XCTAssertEqual(layout.preselectedOption?.id, gap)
      XCTAssertEqual(layout.subtitle, PlainLanguage.partitionsFreeSpaceSubtitle)
      let row = try XCTUnwrap(layout.row(linux))
      XCTAssertEqual(row.detail, "126 GB · set up outside this app")
      XCTAssertEqual(row.eraseTarget?.anchorUUID, "uuid-\(linux)")
      XCTAssertEqual(row.eraseTarget?.memberUUIDs.count, 4)
    }

    func testTheLargestFreeSpaceIsPreselectedAndShrinkingNeverIs() {
      var disk = LayoutFixture()
      disk.add(.macOS, "Macintosh HD", 260 * gb, free: 110 * gb)
      disk.add(.free, "Free", 45 * gb)
      disk.add(.linux, "Aurora Alarm", 48 * gb, recognized: true)
      let largest = disk.add(.free, "Free", 80 * gb)
      XCTAssertEqual(disk.display().preselectedOption?.id, largest)
      XCTAssertEqual(disk.display().options.map(\.kind), [.freeSpace, .freeSpace, .shrink])
      // Free space the inventory doesn't admit is listed, but isn't a choice.
      let none = disk.display(freeSpace: [])
      XCTAssertNil(none.preselectedOption)
      XCTAssertEqual(none.subtitle, PlainLanguage.partitionsSubtitle)
      XCTAssertEqual(
        none.entries.last, .free(id: largest, bytes: 80 * gb, installable: false))
      // Alignment gaps aren't worth a line.
      var gaps = LayoutFixture()
      gaps.add(.macOS, "Macintosh HD", 400 * gb, free: 200 * gb)
      gaps.add(.free, "Free", 20_000_000)
      XCTAssertEqual(gaps.display(freeSpace: []).entries.count, 1)
    }

    func testTheScreenIsShownOnlyForAComplexLayout() {
      var single = LayoutFixture()
      single.add(.macOS, "Macintosh HD", 400 * gb, free: 200 * gb)
      XCTAssertFalse(single.display().isComplex)
      // Free space too small to install into isn't in the inventory.
      var tiny = single
      tiny.add(.free, "Free", 2 * gb)
      XCTAssertFalse(tiny.display(freeSpace: []).isComplex)
      XCTAssertTrue(tiny.display().isComplex)
      var linux = single
      linux.add(.linux, "Fedora Linux with KDE Plasma", 64 * gb)
      XCTAssertTrue(linux.display().isComplex)
      var two = single
      two.add(.macOS, "macOS Tahoe Beta", 188 * gb, free: 64 * gb)
      let layout = two.display()
      XCTAssertTrue(layout.isComplex)
      XCTAssertEqual(
        layout.options.map(\.title), ["Shrink Macintosh HD", "Shrink macOS Tahoe Beta"])
      XCTAssertEqual(layout.options.map(\.maximumBytes), [162 * gb, 26 * gb])
    }

    func testNoRoomExplainsWhatWouldMakeRoom() {
      var disk = LayoutFixture()
      disk.add(.macOS, "Macintosh HD", 300 * gb, free: 41 * gb)
      disk.add(.linux, "Aurora Fedora Remix", 128 * gb, recognized: true)
      disk.add(.linux, "Aurora Alarm", 60 * gb, recognized: true)
      let layout = disk.display()
      XCTAssertTrue(layout.options.isEmpty)
      XCTAssertEqual(
        layout.noRoomReason,
        "No free space is big enough, and Macintosh HD has 41 GB free. Erase a partition above, or free up space in macOS until it has more than 50 GB free."
      )
      XCTAssertNil(LayoutFixture.mixed().display().noRoomReason)

      var tight = LayoutFixture()
      tight.add(.macOS, "Macintosh HD", 300 * gb, free: 52 * gb)
      tight.add(.linux, "Aurora Fedora Remix", 128 * gb, recognized: true)
      let blocked = tight.display(shrinkable: [:])
      XCTAssertTrue(blocked.options.isEmpty)
      XCTAssertEqual(
        blocked.noRoomReason,
        "No free space is big enough, and Macintosh HD can’t shrink enough after keeping room for updates, the download and temporary files. Erase a partition above, or free up more space in macOS."
      )
    }

    func testAnUnfinishedInstallationCanOnlyBeErased() {
      var disk = LayoutFixture()
      disk.add(.macOS, "Macintosh HD", 300 * gb, free: 41 * gb)
      disk.add(.linux, "Aurora Alarm", 6 * gb, recognized: true, partial: true)
      disk.removable = "uuid-disk0s3"
      let row = disk.display().rows[1]
      XCTAssertEqual(row.erase, .available)
      XCTAssertEqual(row.reset, .unavailable(DiskLayoutDisplay.partialResetReason))
      XCTAssertEqual(row.detail, "6 GB · unfinished installation")
    }

    func testErasingLeavesItsExtentFreeJoinedWithItsNeighboursAndMacOSUnchanged() {
      var disk = LayoutFixture()
      disk.add(.macOS, "Macintosh HD", 300 * gb, free: 92 * gb)
      disk.add(.free, "Free", 60 * gb)
      let aurora = disk.add(.linux, "Aurora Fedora Remix", 128 * gb, recognized: true, members: 4)
      disk.add(.free, "Free", 20 * gb)
      disk.add(.linux, "Fedora Linux with KDE Plasma", 64 * gb)
      let layout = disk.display()
      let after = try! XCTUnwrap(layout.afterErasing(aurora))
      // The free space on both sides joins the erased extent: one free row.
      XCTAssertEqual(after.map(\.kind), [.appleSystem, .macOS, .free, .otherLinux, .appleSystem])
      XCTAssertEqual(after[1].bytes, 300 * gb)
      XCTAssertEqual(after[1].usedBytes, 208 * gb)
      XCTAssertEqual(after[2].bytes, 208 * gb)
      XCTAssertEqual(layout.freeBytesAfterErasing(aurora), 208 * gb)
      // The row names exactly its partitions, and the space it leaves.
      let target = try! XCTUnwrap(layout.row(aurora)?.eraseTarget)
      XCTAssertEqual(target.memberUUIDs.count, 4)
      XCTAssertEqual(target.anchorUUID, "uuid-\(aurora)")
      XCTAssertEqual(target.freedBytes, 208 * gb)
      XCTAssertEqual(
        EraseSheetText.leaves(target.freedBytes),
        "Leaves 208 GB free to install into. The macOS you’re running isn’t resized, and its files stay as they are."
      )
      // macOS has no after view: Erase never applies to it.
      XCTAssertNil(layout.afterErasing("disk0s2"))
    }

    func testEraseIsOfferedForEveryPartitionTheRuleAdmitsAndExplainsTheRest() {
      var disk = LayoutFixture()
      disk.add(.macOS, "Macintosh HD", 300 * gb, free: 41 * gb)
      let data = disk.add(.other, "Windows Data", 100 * gb)
      let needed = disk.add(
        .linux, "Old ESP", 1 * gb,
        refusal:
          "“Asahi” starts Linux from the EFI partition disk0s4. Erase “Asahi” together with it."
      )
      let layout = disk.display()
      // A partition no installation explains gets a row of its own.
      let other = try! XCTUnwrap(layout.row(data))
      XCTAssertEqual(other.kind, .other)
      XCTAssertEqual(other.erase, .available)
      XCTAssertEqual(other.eraseTarget?.memberUUIDs, ["uuid-\(data)"])
      XCTAssertEqual(EraseSheetText.removes(other), "Removes this partition (100 GB).")
      // A partition the rule refuses says why, and offers nothing to erase.
      let refused = try! XCTUnwrap(layout.row(needed))
      XCTAssertEqual(refused.erase?.reason?.hasPrefix("“Asahi” starts Linux"), true)
      XCTAssertNil(refused.eraseTarget)
      XCTAssertNil(layout.afterErasing(needed))
    }
  }
#endif
