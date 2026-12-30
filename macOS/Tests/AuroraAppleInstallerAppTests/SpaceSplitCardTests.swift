#if os(macOS)
  import AppKit
  import AuroraAppleInstallerTrustCore
  import AuroraInstallerUXCore
  import SwiftUI
  import XCTest
  @testable import AuroraAppleInstallerApp

  @MainActor
  final class SpaceSplitCardTests: XCTestCase {
    private static func makePlan(
      source: PlanAllocationSource = .macOSResize,
      diskTotalBytes: UInt64 = 994_662_584_320,
      auroraBytes: UInt64 = 137_438_953_472,
      isResizable: Bool = true,
      minimumBytes: UInt64 = 32_000_000_000,
      maximumBytes: UInt64 = 500_000_000_000,
      recommendedAuroraBytes: UInt64? = 137_438_953_472,
      fixedMacOSBytes: UInt64? = nil,
      baselineMacOSBytes: UInt64? = nil,
      otherAllocatedBytes: UInt64 = 0
    ) -> PlanDisplay {
      PlanDisplay(
        diskTotalBytes: diskTotalBytes,
        auroraBytes: auroraBytes,
        bindingDigest: "sha256:" + String(repeating: "a", count: 64),
        isResizable: isResizable,
        minimumBytes: minimumBytes,
        maximumBytes: maximumBytes,
        targetDescription: source == .otherContainerResize
          ? "Internal storage · Resize Work"
          : (source == .freeExtent
            ? "Internal storage · Use free space" : "Internal storage · Resize macOS"),
        fixedMacOSBytes: fixedMacOSBytes,
        recommendedAuroraBytes: recommendedAuroraBytes,
        allocationSource: source,
        baselineMacOSBytes: baselineMacOSBytes,
        otherAllocatedBytes: otherAllocatedBytes)
    }

    func testUsesSpaceScreenCoversAllFreshInstallsAndSkipsMaintenancePlans() {
      let macOSResize = Self.makePlan(source: .macOSResize)
      let otherResize = Self.makePlan(
        source: .otherContainerResize, diskTotalBytes: 512_000_000_000,
        auroraBytes: 128_000_000_000, minimumBytes: 32_000_000_000,
        maximumBytes: 160_000_000_000, fixedMacOSBytes: 256_000_000_000,
        baselineMacOSBytes: 256_000_000_000, otherAllocatedBytes: 208_000_000_000)
      let freeExtent = Self.makePlan(
        source: .freeExtent, diskTotalBytes: 512_000_000_000,
        auroraBytes: 192_000_000_000, isResizable: false,
        minimumBytes: 192_000_000_000, maximumBytes: 192_000_000_000,
        fixedMacOSBytes: 256_000_000_000, baselineMacOSBytes: 256_000_000_000,
        otherAllocatedBytes: 64_000_000_000)
      let preservedReset = Self.makePlan(
        source: .preservedInstall, isResizable: false,
        minimumBytes: 137_438_953_472, maximumBytes: 137_438_953_472)
      let bootLoaderUpdate = preservedReset.forBootLoaderUpdate()

      XCTAssertTrue(OnePageInstallerView.usesSpaceScreen(macOSResize))
      XCTAssertTrue(OnePageInstallerView.usesSpaceScreen(otherResize))
      XCTAssertTrue(OnePageInstallerView.usesSpaceScreen(freeExtent))
      XCTAssertFalse(OnePageInstallerView.usesSpaceScreen(preservedReset))
      XCTAssertFalse(OnePageInstallerView.usesSpaceScreen(bootLoaderUpdate))
    }

    func testSelectedPresetMatchesAlignedRecommendationAndNeverDoubleSelectsOnTightDisks() {
      let normal = Self.makePlan()
      XCTAssertEqual(normal.recommendedAuroraBytes, 137_438_953_472)
      XCTAssertEqual(SpaceSplitCard.bytes(for: .balanced, in: normal), 137_000_000_000)
      XCTAssertEqual(
        SpaceSplitCard.selectedPreset(for: 137_438_953_472, in: normal), .balanced)
      XCTAssertEqual(
        SpaceSplitCard.selectedPreset(for: 497_120_000_000, in: normal), .half)
      XCTAssertEqual(SpaceSplitCard.bytes(for: .max, in: normal), 500_000_000_000)
      XCTAssertEqual(
        SpaceSplitCard.selectedPreset(for: 500_000_000_000, in: normal), .max)
      XCTAssertEqual(
        SpaceSplitCard.selectedPreset(for: 32_000_000_000, in: normal), .light)
      XCTAssertNil(SpaceSplitCard.selectedPreset(for: 220_000_000_000, in: normal))

      // On a tight disk where Light and Balanced clamp to the same 40 GB,
      // only one preset chip may be active, and at maximumBytes Max wins over
      // a clamped Half.
      let tight = Self.makePlan(
        diskTotalBytes: 245_000_000_000, auroraBytes: 40_000_000_000,
        minimumBytes: 40_000_000_000, maximumBytes: 45_000_000_000,
        recommendedAuroraBytes: 40_000_000_000)
      XCTAssertEqual(
        SpaceSplitCard.bytes(for: .light, in: tight),
        SpaceSplitCard.bytes(for: .balanced, in: tight))
      let active = SpaceSplitCard.selectedPreset(for: 40_000_000_000, in: tight)
      XCTAssertEqual(active, .light)
      let selectedCount = SpaceSplitCard.Preset.allCases.filter { $0 == active }.count
      XCTAssertEqual(selectedCount, 1)
      XCTAssertEqual(SpaceSplitCard.selectedPreset(for: 45_000_000_000, in: tight), .max)
    }

    func testDraggedAllocationIsLinearAndClampedForMacOSAndOtherContainerResizes() {
      let macOSResize = Self.makePlan(
        diskTotalBytes: 1_000_000_000_000, auroraBytes: 200_000_000_000,
        minimumBytes: 40_000_000_000, maximumBytes: 600_000_000_000)
      XCTAssertEqual(
        SpaceSplitCard.draggedAllocationBytes(fraction: 0.5, in: macOSResize),
        500_000_000_000)
      XCTAssertEqual(
        SpaceSplitCard.draggedAllocationBytes(fraction: 0.0, in: macOSResize),
        600_000_000_000)
      XCTAssertEqual(
        SpaceSplitCard.draggedAllocationBytes(fraction: 1.0, in: macOSResize),
        40_000_000_000)

      // When resizing another container, macOS stays fixed at 256 GB and the
      // drag fraction maps linearly across the 512 GB physical disk.
      let otherResize = Self.makePlan(
        source: .otherContainerResize, diskTotalBytes: 512_000_000_000,
        auroraBytes: 128_000_000_000, minimumBytes: 32_000_000_000,
        maximumBytes: 160_000_000_000, fixedMacOSBytes: 256_000_000_000,
        baselineMacOSBytes: 256_000_000_000, otherAllocatedBytes: 208_000_000_000)
      XCTAssertEqual(
        SpaceSplitCard.draggedAllocationBytes(fraction: 0.75, in: otherResize),
        128_000_000_000)
      XCTAssertEqual(
        SpaceSplitCard.draggedAllocationBytes(fraction: 0.5, in: otherResize),
        160_000_000_000)
      XCTAssertEqual(
        SpaceSplitCard.draggedAllocationBytes(fraction: 0.99, in: otherResize),
        32_000_000_000)
    }

    func testFixedFreeSpaceNoteOnlyAppliesToFreeExtentPlans() {
      let freeExtent = Self.makePlan(
        source: .freeExtent, diskTotalBytes: 512_000_000_000,
        auroraBytes: 192_000_000_000, isResizable: false,
        minimumBytes: 192_000_000_000, maximumBytes: 192_000_000_000,
        fixedMacOSBytes: 256_000_000_000, baselineMacOSBytes: 256_000_000_000,
        otherAllocatedBytes: 64_000_000_000)
      XCTAssertEqual(
        SpaceSplitCard.fixedFreeSpaceNote(
          for: freeExtent, targetName: "Fedora Remix", shownBytes: 192_000_000_000,
          macOSBytes: 256_000_000_000),
        "Fedora Remix uses all 192 GB of this free space. macOS stays 256 GB and isn’t changed.")

      // A tight macOS resize where minimumBytes == maximumBytes sets
      // isResizable = false, yet still shrinks macOS: never show the
      // free-space reassurance.
      let tightMacOSResize = Self.makePlan(
        source: .macOSResize, diskTotalBytes: 245_000_000_000,
        auroraBytes: 40_000_000_000, isResizable: true,
        minimumBytes: 40_000_000_000, maximumBytes: 40_000_000_000)
      XCTAssertFalse(tightMacOSResize.isResizable)
      XCTAssertNil(
        SpaceSplitCard.fixedFreeSpaceNote(
          for: tightMacOSResize, targetName: "Omarchy", shownBytes: 40_000_000_000,
          macOSBytes: 205_000_000_000))

      let tightOtherResize = Self.makePlan(
        source: .otherContainerResize, diskTotalBytes: 512_000_000_000,
        auroraBytes: 64_000_000_000, isResizable: true,
        minimumBytes: 64_000_000_000, maximumBytes: 64_000_000_000,
        fixedMacOSBytes: 256_000_000_000, baselineMacOSBytes: 256_000_000_000,
        otherAllocatedBytes: 192_000_000_000)
      XCTAssertFalse(tightOtherResize.isResizable)
      XCTAssertNil(
        SpaceSplitCard.fixedFreeSpaceNote(
          for: tightOtherResize, targetName: "Fedora Remix", shownBytes: 64_000_000_000,
          macOSBytes: 256_000_000_000))
    }

    func testSizingGuidanceExplainsFinalSizeAndGamesRecommendation() {
      let roomy = Self.makePlan(
        source: .macOSResize, diskTotalBytes: 994_662_584_320,
        auroraBytes: 137_438_953_472, isResizable: true,
        minimumBytes: 32_000_000_000, maximumBytes: 500_000_000_000)
      XCTAssertEqual(
        SpaceSplitCard.sizingGuidance(for: roomy, targetName: "Fedora Remix"),
        "You can’t make Fedora Remix bigger later without reinstalling. "
          + "Choose at least 100 GB if you want room for games.")

      let exactGamesThreshold = Self.makePlan(
        source: .otherContainerResize, diskTotalBytes: 512_000_000_000,
        auroraBytes: 64_000_000_000, isResizable: true,
        minimumBytes: 32_000_000_000, maximumBytes: 100_000_000_000,
        fixedMacOSBytes: 256_000_000_000, baselineMacOSBytes: 256_000_000_000,
        otherAllocatedBytes: 192_000_000_000)
      XCTAssertEqual(
        SpaceSplitCard.sizingGuidance(for: exactGamesThreshold, targetName: "Debian"),
        "You can’t make Debian bigger later without reinstalling. "
          + "Choose at least 100 GB if you want room for games.")

      let tightResizable = Self.makePlan(
        source: .macOSResize, diskTotalBytes: 245_000_000_000,
        auroraBytes: 40_000_000_000, isResizable: true,
        minimumBytes: 32_000_000_000, maximumBytes: 85_000_000_000)
      XCTAssertEqual(
        SpaceSplitCard.sizingGuidance(for: tightResizable, targetName: "Arch"),
        "You can’t make Arch bigger later without reinstalling. "
          + "Games can take 100 GB or more, so give Arch as much room as you can spare.")

      let tightFixedResize = Self.makePlan(
        source: .macOSResize, diskTotalBytes: 245_000_000_000,
        auroraBytes: 40_000_000_000, isResizable: true,
        minimumBytes: 40_000_000_000, maximumBytes: 40_000_000_000)
      XCTAssertEqual(
        SpaceSplitCard.sizingGuidance(for: tightFixedResize, targetName: "Omarchy"),
        "You can’t make Omarchy bigger later without reinstalling.")

      let freeExtent = Self.makePlan(
        source: .freeExtent, diskTotalBytes: 512_000_000_000,
        auroraBytes: 192_000_000_000, isResizable: false,
        minimumBytes: 192_000_000_000, maximumBytes: 192_000_000_000,
        fixedMacOSBytes: 256_000_000_000, baselineMacOSBytes: 256_000_000_000,
        otherAllocatedBytes: 64_000_000_000)
      XCTAssertNil(SpaceSplitCard.sizingGuidance(for: freeExtent, targetName: "Fedora Remix"))
    }

    func testSpaceCardShowsSizingGuidanceTextInViewHierarchy() {
      let plan = Self.makePlan()
      let view = InstallerPage(
        header: InstallerPageHeader(device: .simulation, channel: .testing),
        step: .space, title: "How much space for Fedora Remix?"
      ) {
        SpaceSplitCard(plan: plan, targetName: "Fedora Remix", onSizeChosen: { _ in })
      } actions: {
        Button("Back", action: {}).auroraSecondaryButton()
        Button("Continue", action: {}).auroraPrimaryButton()
      }
      .environment(\.installerFlavour, .aurora)
      .frame(width: 840, height: 680)

      let (window, host) = Self.hostedWindow(view)
      defer {
        window.contentView = nil
        window.close()
      }
      func findIdentifier(_ identifier: String, in element: AnyObject) -> AnyObject? {
        if element.accessibilityIdentifier?() == identifier { return element }
        for child in element.accessibilityChildren?() ?? [] {
          if let found = findIdentifier(identifier, in: child as AnyObject) { return found }
        }
        return nil
      }
      let guidanceNode = findIdentifier("plan-sizing-guidance", in: host)
      XCTAssertNotNil(guidanceNode, "Expected sizing guidance note in the Space card")
    }

    // SwiftUI can expose a checkbox as an accessibility element without
    // putting an NSButton in the hosting view's subviews.
    private static func countCheckboxes(in element: AnyObject) -> Int {
      var count = element.accessibilityRole?() == .checkBox ? 1 : 0
      for child in element.accessibilityChildren?() ?? [] {
        count += countCheckboxes(in: child as AnyObject)
      }
      return count
    }

    private static func hostedWindow<V: View>(_ content: V) -> (NSWindow, NSView) {
      let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: 840, height: 680), styleMask: [.borderless],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      let host = NSHostingView(rootView: content.environment(\.accessibilityEnabled, true))
      host.sizingOptions = []
      host.frame = CGRect(x: 0, y: 0, width: 840, height: 680)
      window.contentView = host
      for _ in 0..<6 {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.015))
      }
      return (window, host)
    }

    private static func hostAndCountCheckboxes<V: View>(_ content: V) -> Int {
      let (window, host) = hostedWindow(content)
      defer {
        window.contentView = nil
        window.close()
      }
      return countCheckboxes(in: host)
    }

    func testSpacePageRendersNoConfirmationCheckboxesInEitherFlavour() {
      // Prove the accessibility walker actually detects SwiftUI checkboxes.
      let controlCount = Self.hostAndCountCheckboxes(
        Toggle("Confirm", isOn: .constant(false))
          .toggleStyle(.checkbox)
          .frame(width: 200, height: 40)
      )
      XCTAssertEqual(controlCount, 1, "Checkbox detector control must find a SwiftUI checkbox")

      let resizablePlan = Self.makePlan()
      let freePlan = Self.makePlan(
        source: .freeExtent, diskTotalBytes: 512_000_000_000,
        auroraBytes: 192_000_000_000, isResizable: false,
        minimumBytes: 192_000_000_000, maximumBytes: 192_000_000_000,
        fixedMacOSBytes: 256_000_000_000, baselineMacOSBytes: 256_000_000_000,
        otherAllocatedBytes: 64_000_000_000)

      for flavour in [InstallerFlavour.aurora, InstallerFlavour.omarchy] {
        for plan in [resizablePlan, freePlan] {
          let view = InstallerPage(
            header: InstallerPageHeader(device: .simulation, channel: .testing),
            step: .space, title: "How much space for Fedora Remix?"
          ) {
            SpaceSplitCard(
              plan: plan, targetName: "Fedora Remix", onSizeChosen: { _ in })
          } actions: {
            Button("Back", action: {}).auroraSecondaryButton()
            Button("Continue", action: {}).auroraPrimaryButton()
          }
          .environment(\.installerFlavour, flavour)
          .environment(\.installerDrawsBorderedButtons, true)
          .frame(width: 840, height: 680)

          let checkboxes = Self.hostAndCountCheckboxes(view)
          XCTAssertEqual(
            checkboxes, 0,
            "\(flavour.id.rawValue) Space must have no confirmation checkboxes")
        }
      }
    }

    // The simulation environment and OnePageInstallerView(renderingSession:)
    // exist only in debug builds; the release test run compiles without them.
    #if DEBUG
      private static func element(in root: AnyObject, named name: String) -> AnyObject? {
        if root.accessibilityLabel?() == name { return root }
        for child in root.accessibilityChildren?() ?? [] {
          if let match = element(in: child as AnyObject, named: name) { return match }
        }
        return nil
      }

      func testSpaceBarShowsCheckedSizeWhenMaxClampsBackToOriginalSize() async throws {
        let session = InstallerSession(
          environment: InstallerSimulationEnvironment(scenario: .allocationClamped, delay: .zero))
        await session.inspect()
        if case .welcome = session.phase { await session.continueToPlan() }
        if case .planPrepared = session.phase { session.continueToPlanReview() }
        guard case .planReview(let initial, _) = session.phase else {
          return XCTFail("Expected the Space page")
        }
        let revision = session.planRevision
        let selection = AuroraInstallationSelection(.fedora)
        let view = OnePageInstallerView(renderingSession: session, selection: selection)
          .frame(width: 840, height: 680)
        let (window, host) = Self.hostedWindow(view)
        defer {
          window.contentView = nil
          window.close()
        }
        let maxButton = try XCTUnwrap(Self.element(in: host, named: "Max"))
        XCTAssertEqual(maxButton.accessibilityPerformPress?(), true)
        let name = selection.distribution.descriptor?.shortTitle ?? selection.distribution.title
        let macOS = PlainLanguage.bytes(initial.macOSBytes(for: initial.auroraBytes))
        let expected = "macOS \(macOS), \(name) \(PlainLanguage.bytes(initial.auroraBytes))"
        // Wait for both the new plan and the SwiftUI update that consumes it.
        var displayed: String?
        for _ in 0..<100 {
          try await Task.sleep(for: .milliseconds(10))
          guard session.planRevision != revision else { continue }
          host.layoutSubtreeIfNeeded()
          displayed = Self.element(in: host, named: "Space for \(name)")?
            .accessibilityValueDescription?()
          if displayed == expected { break }
        }
        XCTAssertNotNil(session.allocationNotice)
        guard case .planReview(let checked, _) = session.phase else {
          return XCTFail("Expected the checked plan")
        }
        XCTAssertEqual(checked.auroraBytes, initial.auroraBytes)
        XCTAssertEqual(displayed, expected)
      }

      func testOnePageSpaceScreenHasNoConfirmationCheckboxesInEitherFlavour() async {
        for scenario: InstallerSimulationScenario in [.success, .freeSpace, .tightDisk] {
          let session = InstallerSession(
            environment: InstallerSimulationEnvironment(scenario: scenario, delay: .zero))
          await session.inspect()
          if case .welcome = session.phase { await session.continueToPlan() }
          if case .planPrepared = session.phase { session.continueToPlanReview() }
          guard case .planReview(let plan, _) = session.phase else {
            XCTFail("Expected planReview for \(scenario.rawValue), got \(session.phase)")
            continue
          }
          XCTAssertTrue(
            OnePageInstallerView.usesSpaceScreen(plan),
            "\(scenario.rawValue) must route through SpaceSplitCard")

          for flavour in [InstallerFlavour.aurora, InstallerFlavour.omarchy] {
            let selection = AuroraInstallationSelection(
              flavour.id == .omarchy ? DistributionDescriptor.omarchy : .fedora)
            let view = OnePageInstallerView(
              renderingSession: session, selection: selection, showsReview: false
            )
            .environment(\.installerFlavour, flavour)
            .environment(\.installerDrawsBorderedButtons, true)
            .frame(width: 840, height: 680)

            let checkboxes = Self.hostAndCountCheckboxes(view)
            XCTAssertEqual(
              checkboxes, 0,
              "\(flavour.id.rawValue) \(scenario.rawValue) Space must have no checkboxes")
          }
        }
      }
    #endif
  }
#endif
