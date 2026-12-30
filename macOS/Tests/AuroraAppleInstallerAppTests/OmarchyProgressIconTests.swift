#if os(macOS)
  import AuroraInstallerUXCore
  import XCTest
  @testable import AuroraAppleInstallerApp

  @MainActor
  final class OmarchyProgressIconTests: XCTestCase {
    func testReduceMotionStillShowsLongResizeGuidance() {
      let entry = Date(timeIntervalSince1970: 1_000)
      let progress = InstallProgressDisplay(
        phaseTitle: PlainLanguage.installMakingRoomStep, stepIndex: 0,
        stepFractions: [0], stepLabels: [PlainLanguage.installMakingRoomStep],
        feed: [], degraded: false, startedAt: entry.addingTimeInterval(-30),
        makingRoomStartedAt: entry)
      let view = OmarchyInstallingView(progress: progress, targetName: "Omarchy")
      XCTAssertEqual(
        view.guidance(at: entry, reduceMotion: true), PlainLanguage.installResizePauseNote)
      for reduced in [true, false] {
        XCTAssertEqual(
          view.guidance(at: entry.addingTimeInterval(61), reduceMotion: reduced),
          PlainLanguage.installResizeSlowReassurance)
      }
    }

    func testReduceMotionKeepsOrdinaryTipsStill() {
      let start = Date(timeIntervalSince1970: 100)
      let progress = InstallProgressDisplay(
        phaseTitle: "Installing", stepIndex: 0, stepFractions: [0], stepLabels: ["Installing"],
        feed: [], degraded: false, startedAt: start)
      let view = OmarchyInstallingView(progress: progress, targetName: "Omarchy")
      let later = start.addingTimeInterval(24)
      XCTAssertEqual(view.guidance(at: later, reduceMotion: true), view.strings.tipLine(at: 0))
      XCTAssertEqual(view.guidance(at: later, reduceMotion: false), view.strings.tipLine(at: 24))
    }

    func testUnitTraceMatchesUpstream15x15MaskExactly() {
      let trace = OmarchyProgressIconTrace.unit
      XCTAssertEqual(trace.resolution, 15)
      XCTAssertEqual(OmarchyProgressIconTrace.mask.count, 15)
      XCTAssertTrue(OmarchyProgressIconTrace.mask.allSatisfy { $0.count == 15 })
      // Every filled cell in ICON_MASK is visited exactly once by the 16 trace segments.
      XCTAssertEqual(trace.orderedPixels.count, trace.filledPixels.count)
      let orderedSet = Set(trace.orderedPixels.map { "\($0.x),\($0.y)" })
      let filledSet = Set(trace.filledPixels.map { "\($0.x),\($0.y)" })
      XCTAssertEqual(orderedSet, filledSet)
      // Bottom-middle start (7,14) and bottom-right gap end (9,14).
      XCTAssertEqual(trace.orderedPixels.first, OmarchyProgressIconTrace.Cell(x: 7, y: 14))
      XCTAssertEqual(trace.orderedPixels.last, OmarchyProgressIconTrace.Cell(x: 9, y: 14))
      // Bottom-centre gap (8,14) is intentionally empty.
      XCTAssertFalse(orderedSet.contains("8,14"))
    }

    func testEasingIsMonotonicAndFinishesWithinFiveFrames() {
      var easing = OmarchyProgressEasing()
      easing.setTarget(400)
      easing.setTarget(200)  // Never goes backwards.
      XCTAssertEqual(easing.targetPerMille, 400)

      var previous = easing.displayPerMille
      for _ in 0..<20 {
        easing.advanceFrame()
        XCTAssertGreaterThanOrEqual(easing.displayPerMille, previous)
        previous = easing.displayPerMille
      }
      XCTAssertEqual(easing.displayPerMille, 400)
      XCTAssertEqual(easing.percentage, 40)
      XCTAssertFalse(easing.isSolidComplete)

      easing.setTarget(1000)
      var frames = 0
      while !easing.isSolidComplete && frames < 10 {
        easing.advanceFrame()
        frames += 1
      }
      XCTAssertTrue(easing.isSolidComplete)
      XCTAssertLessThanOrEqual(frames, 5)
    }

    func testUpstreamOmarchyStringsAndLocalesResolveCleanly() {
      let en = OmarchyStrings(languageCode: "en")
      XCTAssertEqual(en.greeterTagline, "Beautiful, Fun & Agentic Linux by DHH")
      XCTAssertEqual(en.greeterHint, "Press Return to Start Install")
      XCTAssertEqual(en.summaryPrompt, "Does this look right?")
      XCTAssertEqual(en.installYes, "Yes, install")
      XCTAssertEqual(en.changeIt, "No, change it")
      XCTAssertEqual(en.finishReboot, "Reboot Now")
      XCTAssertTrue(en.tipLine(at: 0).hasPrefix("Tip: "))
      // x86-only Windows VM tip is excluded on Apple silicon.
      XCTAssertFalse(OmarchyStrings.tipKeys.contains("progress.tip.windows"))
      XCTAssertEqual(OmarchyStrings.tipKeys.count, 21)

      XCTAssertEqual(OmarchyStrings.preferredCatalogCode(for: ["de-DE"]), "de")
      XCTAssertEqual(OmarchyStrings.preferredCatalogCode(for: ["pt-BR"]), "pt-BR")
      XCTAssertEqual(OmarchyStrings.preferredCatalogCode(for: ["zh-Hans-CN"]), "zh-CN")
      XCTAssertEqual(OmarchyStrings.preferredCatalogCode(for: ["zh-Hant-TW"]), "zh-TW")
      XCTAssertEqual(OmarchyStrings.preferredCatalogCode(for: ["nb-NO"]), "no")
      XCTAssertEqual(OmarchyStrings.preferredCatalogCode(for: ["en-AU"]), "en")
    }

    func testMITNoticesForOmarchyAndOmarchyIsoAreInLegal() {
      let combined = TrademarkNotice.text.joined(separator: "\n")
      XCTAssertTrue(combined.contains("omacom/omarchy"))
      XCTAssertTrue(combined.contains("David Heinemeier Hansson"))
      XCTAssertTrue(combined.contains("omacom/omarchy-iso"))
      XCTAssertTrue(combined.contains("Anton Hvornum"))
    }
  }
#endif
