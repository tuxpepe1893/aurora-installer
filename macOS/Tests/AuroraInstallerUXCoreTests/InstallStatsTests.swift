#if os(macOS)
  import AuroraAppleInstallerTrustCore
  import XCTest

  @testable import AuroraInstallerUXCore

  @MainActor
  final class InstallStatsTests: XCTestCase {
    private static let facts = InstallStatsFacts(
      installer: "0.2.0", channel: "rc", release: 1_797_819_938, profile: "fedora-gnome",
      model: "Mac16,7", chip: "Apple M4 Pro", macOS: "27.2")

    private func ready(
      _ environment: MockInstallerEnvironment, sharing: Bool
    ) async -> InstallerSession {
      environment.statsFacts = Self.facts
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)
      if sharing { session.setSharesInstallStats(true) }
      session.approve()
      session.presentInstallCredentials()
      return session
    }

    private func install(_ session: InstallerSession) async throws {
      await session.submit(
        try MachineOwnerAuthorization(username: "owner", password: Data("secret".utf8)))
      await session.installStatsDelivery?.value
    }

    private func fields(_ body: Data) throws -> [String: Any] {
      try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    func testNothingIsSentUnlessThePersonTurnsItOn() async throws {
      let environment = MockInstallerEnvironment()
      let session = await ready(environment, sharing: false)
      XCTAssertFalse(session.sharesInstallStats)
      try await install(session)
      guard case .awaitingRecovery = session.phase else { return XCTFail("\(session.phase)") }
      XCTAssertTrue(environment.sentStats.isEmpty)
      // Linux is told no, so it doesn't ask again.
      XCTAssertEqual(environment.statsChoices, [false])
    }

    func testAResetNeverPutsTheChoiceInItsInstallConf() async throws {
      let environment = MockInstallerEnvironment()
      environment.plan = MockInstallerEnvironment.samplePreservedPlan
      let session = await ready(environment, sharing: true)
      try await install(session)
      XCTAssertFalse(environment.statsChoices.isEmpty)
      XCTAssertTrue(environment.statsChoices.allSatisfy { $0 == nil })
    }

    func testOneReportWithOnlyTheDocumentedFields() async throws {
      let environment = MockInstallerEnvironment()
      let session = await ready(environment, sharing: true)
      try await install(session)
      XCTAssertEqual(environment.sentStats.count, 1)
      let report = try fields(XCTUnwrap(environment.sentStats.first))
      XCTAssertEqual(
        Set(report.keys),
        [
          "type", "schema", "report_id", "outcome", "mode", "encrypted", "installer", "channel",
          "release", "distro", "desktop", "model", "chip", "macos", "disk_gb", "seconds",
          "phase_seconds",
        ])
      XCTAssertEqual(report["type"] as? String, "install")
      XCTAssertEqual(report["distro"] as? String, "fedora")
      XCTAssertEqual(report["desktop"] as? String, "gnome")
      XCTAssertEqual(report["encrypted"] as? Bool, session.encryptLinuxDisk)
      XCTAssertEqual(report["outcome"] as? String, "completed")
      XCTAssertEqual(report["chip"] as? String, "M4 Pro")
      // 137.4 GB in the plan.
      XCTAssertEqual(report["disk_gb"] as? Int, 140)
    }

    func testAFailureReportsTheStepAndNoMessage() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [
        .failure(InstallerPreSubmissionFailure(ClosedEngineHandoffError.restoreImageUnavailable))
      ]
      let session = await ready(environment, sharing: true)
      try await install(session)
      guard case .failed = session.phase else { return XCTFail("\(session.phase)") }
      let report = try fields(XCTUnwrap(environment.sentStats.first))
      XCTAssertEqual(environment.sentStats.count, 1)
      XCTAssertEqual(report["outcome"] as? String, "failed")
      XCTAssertNotNil(InstallStatsPhase(rawValue: report["failed_phase"] as? String ?? ""))
      XCTAssertFalse(report.keys.contains { $0.contains("error") || $0.contains("message") })
    }

    func testARejectedPasswordOrALostHelperReportsNothing() async throws {
      for error in [
        EngineXPCSubmissionError.machineOwnerCredentialsRejected, .connectionFailed,
        .helperUnresponsive,
      ] {
        let environment = MockInstallerEnvironment()
        environment.executeResults = [.failure(error)]
        let session = await ready(environment, sharing: true)
        try await install(session)
        XCTAssertTrue(environment.sentStats.isEmpty, "\(error)")
      }
    }

    func testOnlyThePublishedReleaseOffersAReport() async throws {
      let environment = MockInstallerEnvironment()
      let session = await ready(environment, sharing: false)
      let plan = MockInstallerEnvironment.samplePlan
      XCTAssertNotNil(session.installStatsPreview(for: plan))
      let reset = MockInstallerEnvironment.samplePreservedPlan
      for (plan, mode) in [(reset, "reinstall"), (reset.forBootLoaderUpdate(), "boot_update")] {
        let report = try fields(
          Data(XCTUnwrap(session.installStatsPreview(for: plan)).utf8))
        XCTAssertEqual(report["mode"] as? String, mode)
        XCTAssertEqual(report["encrypted"] == nil, mode == "boot_update")
      }
      var custom = plan
      custom.stubOverrideNote = "custom"
      XCTAssertNil(session.installStatsPreview(for: custom))
      environment.statsFacts = nil
      XCTAssertNil(session.installStatsPreview(for: plan))
    }

    func testThePreviewShowsEveryFieldTheReportSends() throws {
      let facts = try XCTUnwrap(Self.facts)
      let preview = try fields(
        Data(
          InstallStatsReport.preview(
            facts: facts, mode: .alongside, encrypted: true, linuxBytes: 137_438_953_472
          ).utf8))
      let start = Date()
      let sent = try fields(
        InstallStatsReport(
          facts: facts, mode: .alongside, encrypted: true, linuxBytes: 137_438_953_472,
          failedPhase: .copying,
          clock: InstallStatsClock(startedAt: start), endedAt: start
        ).body())
      XCTAssertEqual(Set(preview.keys), Set(sent.keys))
      for key in [
        "installer", "channel", "distro", "desktop", "mode", "encrypted", "model", "chip", "macos",
        "disk_gb",
      ] {
        XCTAssertEqual("\(preview[key]!)", "\(sent[key]!)")
      }
    }

    func testTimesAreRoundedAndStepsOnlyMoveForward() {
      let start = Date(timeIntervalSinceReferenceDate: 0)
      var clock = InstallStatsClock(startedAt: start)
      clock.entered(step: 1, at: start + 33)
      clock.entered(step: 3, at: start + 97)
      clock.entered(step: 2, at: start + 120)
      XCTAssertEqual(clock.current, .copying)
      XCTAssertEqual(clock.totalSeconds(until: start + 204), 200)
      XCTAssertEqual(
        clock.phaseSeconds(until: start + 204),
        ["getting_ready": 30, "checking_mac": 60, "copying": 110])
      XCTAssertEqual(clock.totalSeconds(until: start - 50), 0)
    }

    func testEveryListedStepHasAName() {
      XCTAssertEqual(InstallStatsPhase.allCases.count, PlainLanguage.installSteps.count)
    }

    func testUnexpectedValuesOfferNoReport() {
      func facts(model: String = "Mac16,7", chip: String = "Apple M4 Pro", macOS: String = "27.2")
        -> InstallStatsFacts?
      {
        InstallStatsFacts(
          installer: "0.2.0", channel: "rc", release: 1, profile: "fedora-gnome", model: model,
          chip: chip, macOS: macOS)
      }
      XCTAssertNotNil(facts())
      XCTAssertNil(facts(model: "Sam’s Mac"))
      XCTAssertNil(facts(model: "Mac16,7\n"))
      XCTAssertNil(facts(chip: "Apple M4 Pro (Sam)"))
      XCTAssertNil(facts(macOS: "27.2 (26B123)"))
    }
  }
#endif
