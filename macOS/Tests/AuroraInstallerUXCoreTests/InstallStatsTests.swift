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
      session.installStatsFailureDelay = .zero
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
      await session.installStatsAsking?.value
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
      XCTAssertTrue(environment.sentStats.isEmpty)
      session.answerInstallStatsQuestion(shares: false)
      guard case .awaitingRecovery = session.phase else { return XCTFail("\(session.phase)") }
      XCTAssertNil(session.installStatsDelivery)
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

    func testAFailureNamesItsReasonAndTheHelpersLastStep() async throws {
      func engineFailure(
        _ reason: EngineFailureReason, diskUnchanged: Bool = true
      ) -> EngineXPCSubmissionError {
        .engineFailed(
          EngineFailureNotice(
            reason: reason, exitStatus: 1, diskUnchanged: diskUnchanged,
            summary: "Sam’s disk stopped"))
      }
      let cases: [(any Error, [String], phase: String, reason: String)] = [
        (
          engineFailure(.earlierInstallationPresent), ["source_owner", "payload_preflight"],
          "getting_ready", "earlier_installation_present"
        ),
        (engineFailure(.unclassified), ["source_owner"], "getting_ready", "source_owner"),
        (
          engineFailure(.unclassified), ["source_owner", "stub_files_preflight"],
          "checking_mac", "stub_files_preflight"
        ),
        // A smaller step inside a check doesn't hide the check.
        (
          engineFailure(.unclassified), ["firmware_preparation", "vendor_mount"],
          "checking_mac", "firmware_preparation"
        ),
        (engineFailure(.unclassified), ["a_newer_step"], "getting_ready", "other"),
        (
          engineFailure(.unclassified, diskUnchanged: false), ["finishing_preflight"],
          "checking_mac", "other"
        ),
        (
          InstallerPreSubmissionFailure(ClosedEngineHandoffError.restoreImageUnavailable), [],
          "getting_ready", "handoff"
        ),
        (PayloadPrefetchError.failed("/Users/sam"), [], "getting_ready", "download"),
      ]
      for (error, steps, phase, reason) in cases {
        let environment = MockInstallerEnvironment()
        environment.preparationSteps = steps
        environment.executeResults = [.failure(error)]
        let session = await ready(environment, sharing: true)
        try await install(session)
        let body = try XCTUnwrap(environment.sentStats.first, reason)
        let report = try fields(body)
        XCTAssertEqual(report["failed_phase"] as? String, phase, reason)
        XCTAssertEqual(report["failed_reason"] as? String, reason)
        XCTAssertFalse(String(decoding: body, as: UTF8.self).lowercased().contains("sam"))
      }
    }

    func testEveryCheckTheScreenKnowsIsAReason() {
      for reason in InstallStatsFailureReason.allCases {
        XCTAssertNotNil(
          reason.rawValue.range(of: "\\A[a-z_]{1,40}\\z", options: .regularExpression))
      }
      for step in [
        "credential_validation", "helper_import", "recovery_template", "restore_helper_check",
        "source_owner", "owner_device", "owner_snapshot", "owner_resolve", "owner_recheck",
        "payload_preflight", "firmware_preparation", "peripheral_inputs", "apfs_preflight",
        "stub_files_preflight", "os_partitions_preflight", "payload_images_preflight",
        "esp_files_preflight", "finishing_preflight",
      ] {
        XCTAssertNotNil(PlainLanguage.installPreparationStep(forHelperStep: step), step)
        XCTAssertNotNil(InstallStatsFailureReason(rawValue: step), step)
      }
    }

    func testAFailureSavedByAnOlderAppStillLoads() throws {
      let saved = Data(#"{"phase":"copying","endedAt":0}"#.utf8)
      let failure = try JSONDecoder().decode(SavedInstallStats.Failure.self, from: saved)
      XCTAssertEqual(failure.phase, .copying)
      XCTAssertNil(failure.reason)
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

    func testADownloadThePersonStoppedReportsAndAsksNothing() async throws {
      let errors: [any Error] = [
        PayloadPrefetchError.cancelled, URLError(.cancelled),
        InstallerPreSubmissionFailure(PayloadPrefetchError.cancelled),
      ]
      for error in errors {
        for sharing in [true, false] {
          let environment = MockInstallerEnvironment()
          environment.executeResults = [.failure(error)]
          let session = await ready(environment, sharing: sharing)
          try await install(session)
          XCTAssertTrue(environment.sentStats.isEmpty, "\(error)")
          XCTAssertNil(session.installStatsQuestion, "\(error)")
          XCTAssertNil(environment.statsRecord, "\(error)")
        }
      }
    }

    /// The app opened again after a restart, with the installation still saved.
    private func reopened(_ environment: MockInstallerEnvironment) async -> InstallerSession {
      environment.pendingInstallation = true
      let session = InstallerSession(environment: environment)
      session.installStatsFailureDelay = .zero
      await session.inspect()
      await session.installStatsAsking?.value
      await session.installStatsDelivery?.value
      return session
    }

    func testAnInstallationResumedAfterARestartIsReportedOnce() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [.failure(EngineXPCSubmissionError.connectionFailed)]
      try await install(await ready(environment, sharing: true))
      XCTAssertTrue(environment.sentStats.isEmpty)
      XCTAssertNotNil(environment.statsRecord)

      let session = await reopened(environment)
      guard case .done = session.phase else { return XCTFail("\(session.phase)") }
      XCTAssertEqual(environment.sentStats.count, 1)
      let report = try fields(XCTUnwrap(environment.sentStats.first))
      XCTAssertEqual(report["outcome"] as? String, "completed")
      XCTAssertEqual(report["mode"] as? String, "alongside")
      XCTAssertEqual(report["model"] as? String, "Mac16,7")
      XCTAssertEqual(report["disk_gb"] as? Int, 140)
      // Its steps are replayed at once, so their times aren't known.
      XCTAssertEqual((report["phase_seconds"] as? [String: Int])?.isEmpty, true)
      XCTAssertNil(environment.statsRecord)

      _ = await reopened(environment)
      XCTAssertEqual(environment.sentStats.count, 1)
    }

    func testAnInstallationARestartCutShortIsAFailure() async throws {
      for (startOver, sharing) in [(true, true), (true, false), (false, true)] {
        let environment = MockInstallerEnvironment()
        environment.executeResults = [.failure(EngineXPCSubmissionError.connectionFailed)]
        try await install(await ready(environment, sharing: sharing))
        environment.resumeError = InstallerJobError.interrupted
        environment.startOverAvailable = startOver

        let session = await reopened(environment)
        guard case .failed = session.phase else { return XCTFail("\(session.phase)") }
        guard startOver else {
          // Something may still be running: the result isn't known yet.
          XCTAssertTrue(environment.sentStats.isEmpty)
          XCTAssertNotNil(environment.statsRecord)
          continue
        }
        if !sharing {
          XCTAssertEqual(session.installStatsQuestion?.resultIsKnown, true)
          XCTAssertTrue(environment.sentStats.isEmpty)
          session.answerInstallStatsQuestion(shares: true)
          await session.installStatsDelivery?.value
        }
        let report = try fields(XCTUnwrap(environment.sentStats.first))
        XCTAssertEqual(report["outcome"] as? String, "failed")
        XCTAssertEqual(report["failed_reason"] as? String, "interrupted")
        let done = await session.startOver()
        XCTAssertTrue(done)
        await session.installStatsDelivery?.value
        XCTAssertEqual(environment.sentStats.count, 1)
      }
    }

    func testOnePasswordAfterARestartReportsTheFinishedInstallation() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [.failure(EngineXPCSubmissionError.connectionFailed)]
      try await install(await ready(environment, sharing: true))
      environment.helper = HelperDisplay(status: .missing, canInstall: true)
      environment.pendingRecoveryRetry = true

      let session = await reopened(environment)
      session.presentResumeHelperCredentials()
      XCTAssertTrue(environment.sentStats.isEmpty)
      try await install(session)
      XCTAssertEqual(environment.lastOperation, .retryRecoveryAuthorization)
      XCTAssertEqual(environment.sentStats.count, 1)
      let report = try fields(XCTUnwrap(environment.sentStats.first))
      XCTAssertEqual(report["outcome"] as? String, "completed")
      XCTAssertNil(environment.statsRecord)
    }

    func testTheLastPageWaitsForTheAnswer() async throws {
      for shares in [true, false] {
        let environment = MockInstallerEnvironment()
        let session = await ready(environment, sharing: false)
        try await install(session)
        let question = try XCTUnwrap(session.installStatsQuestion)
        XCTAssertTrue(question.resultIsKnown)
        guard case .installing = session.phase else { return XCTFail("\(session.phase)") }
        XCTAssertNil(session.recoveryAccount)
        XCTAssertFalse(session.isExecuting)
        XCTAssertFalse(session.canInspect)
        XCTAssertNil(environment.statsRecord)
        XCTAssertTrue(environment.sentStats.isEmpty)

        session.answerInstallStatsQuestion(shares: shares)
        // The page is there at once; the report doesn't hold it up.
        guard case .awaitingRecovery = session.phase else { return XCTFail("\(session.phase)") }
        XCTAssertNil(session.installStatsQuestion)
        XCTAssertEqual(session.sharesInstallStats, shares)
        await session.installStatsDelivery?.value
        XCTAssertEqual(environment.sentStats.count, shares ? 1 : 0)
        if shares {
          let sent = try fields(XCTUnwrap(environment.sentStats.first))
          XCTAssertEqual(sent["outcome"] as? String, "completed")
          // What the person could read is what was sent.
          let shown = try fields(Data(question.report.utf8))
          XCTAssertEqual(shown as NSDictionary, sent as NSDictionary)
        }
        // A second answer changes nothing.
        session.answerInstallStatsQuestion(shares: true)
        XCTAssertEqual(session.sharesInstallStats, shares)
        XCTAssertNil(environment.statsRecord)
      }
    }

    func testNobodyIsAskedWhoAlreadyDecided() async throws {
      for sharing in [true, false] {
        let environment = MockInstallerEnvironment()
        environment.statsFacts = Self.facts
        let session = InstallerSession(environment: environment)
        await session.inspect()
        await session.continueToPlan()
        session.continueToPlanReview()
        session.setAcknowledged(true)
        session.setSharesInstallStats(true)
        // Turning it off again is a no.
        if !sharing { session.setSharesInstallStats(false) }
        session.approve()
        session.presentInstallCredentials()
        try await install(session)
        XCTAssertNil(session.installStatsQuestion)
        guard case .awaitingRecovery = session.phase else { return XCTFail("\(session.phase)") }
        XCTAssertEqual(environment.sentStats.count, sharing ? 1 : 0)
        XCTAssertNil(environment.statsRecord)
      }
    }

    #if DEBUG || AURORA_PLAYGROUND
      func testASimulationAsksOnlyWhenToldToAndSendsNothing() async throws {
        for simulatesSharing in [true, false] {
          let session = InstallerSession(
            environment: InstallerSimulationEnvironment(scenario: .success, delay: .zero),
            simulatesSharing: simulatesSharing)
          await session.inspect()
          await session.continueToPlan()
          session.continueToPlanReview()
          session.setAcknowledged(true)
          session.approve()
          session.presentInstallCredentials()
          try await install(session)
          XCTAssertEqual(session.installStatsQuestion != nil, simulatesSharing)
          session.answerInstallStatsQuestion(shares: true)
          guard case .awaitingRecovery = session.phase else { return XCTFail("\(session.phase)") }
          XCTAssertNil(session.installStatsDelivery)
        }
      }
    #endif

    func testABuildWithoutAReportAsksNothing() async throws {
      let environment = MockInstallerEnvironment()
      let session = await ready(environment, sharing: false)
      environment.statsFacts = nil
      try await install(session)
      XCTAssertNil(session.installStatsQuestion)
      guard case .awaitingRecovery = session.phase else { return XCTFail("\(session.phase)") }
    }

    func testAFailureAsksAfterItsErrorIsShown() async throws {
      for shares in [true, false] {
        let environment = MockInstallerEnvironment()
        environment.executeResults = [
          .failure(InstallerPreSubmissionFailure(ClosedEngineHandoffError.restoreImageUnavailable))
        ]
        let session = await ready(environment, sharing: false)
        try await install(session)
        guard case .failed = session.phase else { return XCTFail("\(session.phase)") }
        XCTAssertEqual(session.installStatsQuestion?.resultIsKnown, true)
        XCTAssertTrue(environment.sentStats.isEmpty)
        session.answerInstallStatsQuestion(shares: shares)
        await session.installStatsDelivery?.value
        guard case .failed = session.phase else { return XCTFail("\(session.phase)") }
        XCTAssertEqual(environment.sentStats.count, shares ? 1 : 0)
        if let sent = environment.sentStats.first {
          let report = try fields(sent)
          XCTAssertEqual(report["outcome"] as? String, "failed")
          XCTAssertNotNil(report["failed_phase"])
        }
        XCTAssertNil(environment.statsRecord)
      }
    }

    func testARejectedPasswordOrALostHelperAsksNothing() async throws {
      for error in [
        EngineXPCSubmissionError.machineOwnerCredentialsRejected, .connectionFailed,
        .helperUnresponsive,
      ] {
        let environment = MockInstallerEnvironment()
        environment.executeResults = [.failure(error)]
        let session = await ready(environment, sharing: false)
        try await install(session)
        XCTAssertNil(session.installStatsQuestion, "\(error)")
      }
    }

    /// A failure that Try again can continue from.
    private static let interrupted = EngineXPCSubmissionError.engineFailed(
      EngineFailureNotice(
        reason: .networkUnavailable, exitStatus: 1, diskUnchanged: false,
        summary: "The connection to Apple's servers was lost."))

    func testAPauseForThePasswordIsNotAskedAbout() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [.failure(EngineXPCSubmissionError.recoveryAuthorizationFailed)]
      let session = await ready(environment, sharing: false)
      try await install(session)
      guard case .failed = session.phase else { return XCTFail("\(session.phase)") }
      XCTAssertNil(session.installStatsQuestion)
      XCTAssertNotNil(environment.statsRecord)
      // The finished installation asks.
      session.presentRecoveryRetryCredentials()
      try await install(session)
      XCTAssertEqual(session.installStatsQuestion?.resultIsKnown, true)
      XCTAssertTrue(environment.sentStats.isEmpty)
    }

    func testAnAnswerAfterAFailureCoversTheFinalResultAndIsAskedOnce() async throws {
      for shares in [true, false] {
        for startsOver in [true, false] {
          let environment = MockInstallerEnvironment()
          environment.executeResults = [.failure(Self.interrupted)]
          environment.retryAfterFailure = true
          environment.startOverAvailable = true
          let session = await ready(environment, sharing: false)
          try await install(session)
          XCTAssertEqual(session.installStatsQuestion?.resultIsKnown, false)
          session.answerInstallStatsQuestion(shares: shares)
          XCTAssertEqual(environment.statsRecord != nil, shares)
          XCTAssertTrue(environment.sentStats.isEmpty)
          if startsOver {
            let done = await session.startOver()
            XCTAssertTrue(done)
          } else {
            session.presentRecoveryRetryCredentials()
            try await install(session)
            guard case .awaitingRecovery = session.phase else {
              return XCTFail("\(session.phase)")
            }
          }
          await session.installStatsDelivery?.value
          XCTAssertNil(session.installStatsQuestion)
          XCTAssertEqual(environment.sentStats.count, shares ? 1 : 0)
          if let sent = environment.sentStats.first {
            XCTAssertEqual(
              try fields(sent)["outcome"] as? String, startsOver ? "failed" : "completed")
          }
          XCTAssertNil(environment.statsRecord)
        }
      }
    }

    func testAResumedInstallationAsksOnlyIfNobodyWasAsked() async throws {
      // The app closed before there was a result, so nobody was asked yet.
      let environment = MockInstallerEnvironment()
      environment.executeResults = [.failure(EngineXPCSubmissionError.connectionFailed)]
      try await install(await ready(environment, sharing: false))
      XCTAssertNotNil(environment.statsRecord)
      let session = await reopened(environment)
      XCTAssertNotNil(session.installStatsQuestion)
      XCTAssertTrue(environment.sentStats.isEmpty)
      session.answerInstallStatsQuestion(shares: true)
      guard case .done = session.phase else { return XCTFail("\(session.phase)") }
      await session.installStatsDelivery?.value
      XCTAssertEqual(environment.sentStats.count, 1)

      // The app closed with the question open: that is a no.
      let closed = MockInstallerEnvironment()
      closed.executeResults = [.failure(Self.interrupted)]
      closed.retryAfterFailure = true
      let asked = await ready(closed, sharing: false)
      try await install(asked)
      XCTAssertNotNil(asked.installStatsQuestion)
      XCTAssertNil(closed.statsRecord)
      let again = await reopened(closed)
      XCTAssertNil(again.installStatsQuestion)
      XCTAssertTrue(closed.sentStats.isEmpty)
    }

    func testAFailureThatCanContinueReportsOnlyTheFinalResult() async throws {
      for startsOver in [false, true] {
        let environment = MockInstallerEnvironment()
        environment.executeResults = [
          .failure(EngineXPCSubmissionError.recoveryAuthorizationFailed)
        ]
        environment.startOverAvailable = true
        let session = await ready(environment, sharing: true)
        try await install(session)
        XCTAssertTrue(environment.sentStats.isEmpty)
        if startsOver {
          let done = await session.startOver()
          XCTAssertTrue(done)
          await session.installStatsDelivery?.value
        } else {
          session.presentRecoveryRetryCredentials()
          try await install(session)
        }
        XCTAssertEqual(environment.sentStats.count, 1)
        let report = try fields(XCTUnwrap(environment.sentStats.first))
        XCTAssertEqual(report["outcome"] as? String, startsOver ? "failed" : "completed")
        XCTAssertEqual(report["failed_phase"] != nil, startsOver)
        XCTAssertNil(environment.statsRecord)
      }
    }

    func testStartingOverAfterAnInterruptionDeletesTheUnsentReport() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [.failure(EngineXPCSubmissionError.connectionFailed)]
      try await install(await ready(environment, sharing: true))
      environment.pendingRecoveryRetry = true
      environment.startOverAvailable = true
      let session = await reopened(environment)
      XCTAssertNotNil(environment.statsRecord)
      let done = await session.startOver()
      XCTAssertTrue(done)
      XCTAssertNil(environment.statsRecord)
      XCTAssertTrue(environment.sentStats.isEmpty)
    }

    func testAnUnsentReportIsDeletedWhenNoInstallationIsSaved() async throws {
      let environment = MockInstallerEnvironment()
      environment.statsRecord = Data("{}".utf8)
      await InstallerSession(environment: environment).inspect()
      XCTAssertNil(environment.statsRecord)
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
          failedPhase: .copying, failedReason: .sourceOwner,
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
