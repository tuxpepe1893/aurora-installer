#if os(macOS)
  import Foundation
  import AuroraAppleInstallerTrustCore
  import XCTest

  @testable import AuroraInstallerUXCore

  final class LiveInstallJournalModelTests: XCTestCase {
    func testFixtureReplayProducesPhaseProgression() throws {
      let lines = try JournalFixture.lines()
      var model = LiveInstallJournalModel()
      var titles = [String]()

      for line in lines {
        model.consume(line)
        titles.append(model.phaseTitle)
      }

      XCTAssertFalse(model.degraded)
      XCTAssertEqual(
        model.checkpoints.map(\.identifier),
        [
          "apfs-target-prepared", "stub-and-esp-installed",
          "recovery-handoff-prepared",
        ]
      )
      XCTAssertEqual(model.completion, .awaitingRecovery)
      XCTAssertEqual(model.stageFractions, [1, 1, 1])
      XCTAssertEqual(model.stageIndex, 2)
      XCTAssertTrue(titles.contains("Preparing disk space…"))
      XCTAssertTrue(titles.contains("Writing boot files…"))
      XCTAssertTrue(titles.contains("Preparing final setup…"))
      XCTAssertEqual(model.feed.count, 7)
      XCTAssertEqual(model.feed.last?.kind, .completion)
    }

    func testOneFixedListRunsFromTheFirstCheckToTheLastStage() throws {
      var model = LiveInstallJournalModel()
      let steps = PlainLanguage.installSteps
      var display = model.display(startedAt: Date())
      XCTAssertEqual(display.stepLabels, steps)
      XCTAssertEqual(display.stepIndex, 0)
      XCTAssertEqual(display.stepFractions, steps.map { _ in 0 })
      // The helper, the download and the account are "Getting ready".
      model.prepare(step: PlainLanguage.installPreparationHandoffStep)
      model.prepare(helperStep: "credential_validation")
      model.prepare(helperStep: "payload_preflight")
      XCTAssertEqual(model.stepIndex, 0)
      // Firmware, the restore image and the disk plan are "Checking your Mac".
      model.prepare(helperStep: "stub_files_preflight")
      XCTAssertEqual(model.stepIndex, 1)
      XCTAssertEqual(model.stepFractions, [1, 0, 0, 0, 0])
      // A late report, a step after the preparation and an unknown step
      // change nothing.
      model.prepare(helperStep: "source_owner")
      model.prepare(helperStep: "apfs_preparation")
      model.prepare(helperStep: "a_step_from_a_newer_helper")
      model.prepare(step: 99)
      XCTAssertEqual(model.stepIndex, 1)

      // The first journal record moves on to the disk stages in the same list.
      model.consume(try XCTUnwrap(JournalFixture.lines().first))
      display = model.display(startedAt: Date())
      XCTAssertEqual(display.stepLabels, steps)
      XCTAssertEqual(display.stepIndex, 2)
      XCTAssertEqual(display.stepFractions, [1, 1, 0, 0, 0])
      for line in try JournalFixture.lines().dropFirst() { model.consume(line) }
      display = model.display(startedAt: Date())
      XCTAssertEqual(display.stepLabels, steps)
      XCTAssertEqual(display.stepFractions, steps.map { _ in 1 })
      model.reset()
      XCTAssertEqual(model.stepIndex, 0)
    }

    func testResetLinuxListsItsOneStageFromTheStart() {
      var model = LiveInstallJournalModel()
      model.preservesStage1 = true
      XCTAssertEqual(model.display(startedAt: Date()).stepLabels, PlainLanguage.resetSteps)
      model.reset()
      XCTAssertEqual(model.stepLabels, PlainLanguage.installSteps)
    }

    func testPartialReplayTracksTheStageInFlight() throws {
      let lines = try JournalFixture.lines()
      var model = LiveInstallJournalModel()

      // Through the first checkpoint and the second started event.
      for line in lines.prefix(6) {
        model.consume(line)
      }

      XCTAssertFalse(model.degraded)
      XCTAssertEqual(model.stageFractions, [1, 0, 0])
      XCTAssertEqual(model.stageIndex, 1)
      XCTAssertEqual(model.phaseTitle, "Writing boot files…")
      XCTAssertNil(model.completion)
    }

    func testCorruptLineDegradesWithoutThrowing() throws {
      let lines = try JournalFixture.lines()
      var model = LiveInstallJournalModel()
      for line in lines.prefix(4) {
        model.consume(line)
      }
      let goodCheckpoints = model.checkpoints

      model.consume(Data("{\"not\":\"an envelope\"}\n".utf8))

      XCTAssertTrue(model.degraded)
      XCTAssertEqual(model.checkpoints, goodCheckpoints)
      XCTAssertNil(model.completion)
    }

    func testSequenceRestartReplacesTheBuffer() throws {
      let lines = try JournalFixture.lines()
      var model = LiveInstallJournalModel()
      for line in lines {
        model.consume(line)
      }
      XCTAssertEqual(model.checkpoints.count, 3)

      // A reattach replays from offset zero on a fresh connection.
      let replay = lines.prefix(5).reduce(into: Data()) { $0.append($1) }
      model.consume(replay)

      XCTAssertFalse(model.degraded)
      XCTAssertEqual(model.checkpoints.map(\.identifier), ["apfs-target-prepared"])
      XCTAssertNil(model.completion)
      XCTAssertEqual(model.raw, replay)
    }

    func testWholeFileChunkIsAcceptedInOneGo() throws {
      let whole = try JournalFixture.data()
      var model = LiveInstallJournalModel()

      model.consume(whole)

      XCTAssertFalse(model.degraded)
      XCTAssertEqual(model.completion, .awaitingRecovery)
      XCTAssertEqual(model.stageIndex, 2)
    }

    func testResetClearsEverything() throws {
      var model = LiveInstallJournalModel()
      model.consume(try JournalFixture.data())

      model.reset()

      XCTAssertTrue(model.raw.isEmpty)
      XCTAssertFalse(model.degraded)
      XCTAssertTrue(model.checkpoints.isEmpty)
      XCTAssertTrue(model.feed.isEmpty)
      XCTAssertNil(model.completion)
      XCTAssertNil(model.statusDetail)
      XCTAssertNil(model.makingRoomStartedAt)
    }

    func testStatusDetailPropagatesWithoutChangingTrustValidatedJournalState() throws {
      let lines = try JournalFixture.lines()
      var model = LiveInstallJournalModel()
      for line in lines.prefix(4) {
        model.consume(line)
      }
      let checkpointsBefore = model.checkpoints
      let completionBefore = model.completion
      let feedBefore = model.feed
      let degradedBefore = model.degraded
      let rawBefore = model.raw

      model.updateStatusDetail("  Shrinking macOS container (40%)…  ")
      XCTAssertEqual(model.statusDetail, "Shrinking macOS container (40%)…")
      XCTAssertEqual(
        model.display(startedAt: Date()).statusDetail, "Shrinking macOS container (40%)…")
      XCTAssertEqual(model.checkpoints, checkpointsBefore)
      XCTAssertEqual(model.completion, completionBefore)
      XCTAssertEqual(model.feed, feedBefore)
      XCTAssertEqual(model.degraded, degradedBefore)
      XCTAssertEqual(model.raw, rawBefore)

      model.updateStatusDetail("   ")
      XCTAssertNil(model.statusDetail)
      XCTAssertNil(model.display(startedAt: Date()).statusDetail)

      model.updateStatusDetail("Shrinking macOS container (80%)…")
      for line in lines.dropFirst(4) {
        model.consume(line)
      }
      XCTAssertEqual(model.completion, .awaitingRecovery)
      XCTAssertNil(model.display(startedAt: Date()).statusDetail)

      model.reset()
      XCTAssertNil(model.statusDetail)
    }

    func testResizeSlowReassuranceOnlyShowsDuringMakingRoomAfterOneMinute() throws {
      let start = Date(timeIntervalSince1970: 1_000)
      let apfsEntry = start.addingTimeInterval(61)
      var model = LiveInstallJournalModel()
      model.prepare(helperStep: "stub_files_preflight")
      // During preparation / preflight, never shown even after 61 s or 120 s.
      XCTAssertNil(model.display(startedAt: start).resizeNote(at: start.addingTimeInterval(120)))
      XCTAssertFalse(model.display(startedAt: start).isMakingRoomOnDisk)
      XCTAssertNil(model.makingRoomStartedAt)
      XCTAssertFalse(
        model.display(startedAt: start).showsResizeSlowReassurance(at: apfsEntry))
      XCTAssertFalse(
        model.display(startedAt: start).showsResizeSlowReassurance(
          at: start.addingTimeInterval(120)))

      // Enter APFS preparation after a 61 s preflight: threshold counts from APFS step entry,
      // not from overall installation start.
      let lines = try JournalFixture.lines()
      for line in lines.prefix(4) { model.consume(line, at: apfsEntry) }
      let duringResize = model.display(startedAt: start)
      XCTAssertTrue(duringResize.isMakingRoomOnDisk)
      XCTAssertEqual(duringResize.makingRoomStartedAt, apfsEntry)
      // The pause note is there from the first moment, before macOS can stall.
      XCTAssertEqual(
        duringResize.resizeNote(at: apfsEntry), PlainLanguage.installResizePauseNote)
      XCTAssertEqual(
        duringResize.resizeNote(at: apfsEntry.addingTimeInterval(61)),
        PlainLanguage.installResizeSlowReassurance)
      XCTAssertFalse(duringResize.showsResizeSlowReassurance(at: apfsEntry))
      XCTAssertFalse(
        duringResize.showsResizeSlowReassurance(at: apfsEntry.addingTimeInterval(59)))
      XCTAssertFalse(
        duringResize.showsResizeSlowReassurance(at: apfsEntry.addingTimeInterval(60)))
      XCTAssertTrue(
        duringResize.showsResizeSlowReassurance(at: apfsEntry.addingTimeInterval(61)))

      // Replaying from sequence 1 while still in APFS preparation keeps the original entry time.
      let replay = lines.prefix(4).reduce(into: Data()) { $0.append($1) }
      model.consume(replay, at: apfsEntry.addingTimeInterval(40))
      XCTAssertEqual(model.makingRoomStartedAt, apfsEntry)

      // Once APFS checkpoint completes and moves to Copying Aurora, hidden and cleared again.
      model.consume(lines[4], at: apfsEntry.addingTimeInterval(120))
      let afterResize = model.display(startedAt: start)
      XCTAssertFalse(afterResize.isMakingRoomOnDisk)
      XCTAssertNil(afterResize.makingRoomStartedAt)
      XCTAssertNil(afterResize.resizeNote(at: apfsEntry.addingTimeInterval(180)))
      XCTAssertFalse(
        afterResize.showsResizeSlowReassurance(at: apfsEntry.addingTimeInterval(180)))

      // Reset Linux never shows the macOS shrink reassurance.
      var resetModel = LiveInstallJournalModel()
      resetModel.preservesStage1 = true
      resetModel.consume(lines[0], at: apfsEntry)
      XCTAssertNil(resetModel.makingRoomStartedAt)
      XCTAssertFalse(
        resetModel.display(startedAt: start).showsResizeSlowReassurance(
          at: apfsEntry.addingTimeInterval(120)))

      // Without a recorded step-entry timestamp, never fall back to overall install start.
      let withoutEntryTimestamp = InstallProgressDisplay(
        phaseTitle: "Preparing disk space…",
        stepIndex: 2,
        stepFractions: [1, 1, 0, 0, 0],
        stepLabels: PlainLanguage.installSteps,
        feed: [],
        degraded: false,
        startedAt: start
      )
      XCTAssertTrue(withoutEntryTimestamp.isMakingRoomOnDisk)
      XCTAssertEqual(
        withoutEntryTimestamp.resizeNote(at: start.addingTimeInterval(120)),
        PlainLanguage.installResizePauseNote)
      XCTAssertFalse(
        withoutEntryTimestamp.showsResizeSlowReassurance(at: start.addingTimeInterval(120)))
    }
  }

  /// The recorded 2026-08-29 M1 fresh install, decoded by the real trust core.
  enum JournalFixture {
    static func url() -> URL {
      var root = URL(fileURLWithPath: #filePath)
      for _ in 0..<3 {
        root = root.deletingLastPathComponent()
      }
      return
        root
        .appendingPathComponent("evidence/apple-silicon")
        .appendingPathComponent("2026-08-29-m1-fresh-install-v6")
        .appendingPathComponent("execution-journal.jsonl")
    }

    static func data() throws -> Data {
      try Data(contentsOf: url())
    }

    static func lines() throws -> [Data] {
      let data = try data()
      var result = [Data]()
      var start = data.startIndex
      while let newline = data[start...].firstIndex(of: 0x0A) {
        result.append(Data(data[start...newline]))
        start = data.index(after: newline)
      }
      return result
    }
  }
#endif
