#if os(macOS)
  import Foundation
  import AuroraAppleInstallerTrustCore
  import RecoveryAccountCore
  import XCTest

  @testable import AuroraInstallerUXCore

  @MainActor
  final class InstallerSessionTests: XCTestCase {
    func testMissingBundledHelperStopsBeforeSubmissionAndDropsTheOldApproval() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [
        .failure(InstallerPreSubmissionFailure(ClosedEngineHandoffError.restoreImageUnavailable))
      ]
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()
      await session.submit(try authorization())
      XCTAssertFalse(session.hasExecutionStarted)
      XCTAssertFalse(environment.hasApprovedPlan)
      XCTAssertFalse(session.canRetryRecoveryAuthorization)
      XCTAssertTrue(session.canInspect)
      guard case .failed(let failure) = session.phase else {
        return XCTFail("Expected pre-submission failure")
      }
      XCTAssertTrue(failure.plainDetail.contains("the disk wasn’t changed"))
    }

    func testPendingJobResumesBeforeFreshInspectionAndNeverExecutesAgain() async throws {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      environment.inspectError = InstallerJobError.unsafeState
      let session = InstallerSession(environment: environment)
      await session.inspect()
      XCTAssertEqual(environment.resumeCount, 1)
      XCTAssertEqual(environment.executeCount, 0)
      XCTAssertEqual(environment.prepareCount, 0)
      XCTAssertEqual(environment.prefetchStartCount, 0)
      XCTAssertTrue(session.hasExecutionStarted)
      XCTAssertFalse(session.canChangeChannel)
      guard case .done = session.phase else { return XCTFail("Expected restored completion") }
    }

    func testReattachPreservesStartedAtAndPreparationStep() async throws {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      let originalStart = Date(timeIntervalSinceNow: -420)
      environment.resumeStartedAt = originalStart
      environment.resumePreparationSteps = ["credential_validation", "owner_snapshot"]
      let gate = OperationGate()
      environment.resumeGate = gate
      let session = InstallerSession(environment: environment)

      let operation = Task { await session.inspect() }
      await gate.waitUntilEntered()
      await waitUntil {
        guard case .installing(let progress) = session.phase else { return false }
        return progress.startedAt == originalStart && session.journal.preparationStep == 2
      }

      XCTAssertTrue(session.isExecuting)
      guard case .installing(let progress) = session.phase else {
        return XCTFail("Expected installing phase while reattached, got \(session.phase)")
      }
      XCTAssertEqual(progress.startedAt, originalStart)
      XCTAssertEqual(session.journal.preparationStep, 2)

      await gate.release()
      await operation.value
      XCTAssertFalse(session.isExecuting)
      guard case .done = session.phase else { return XCTFail("Expected restored completion") }
    }

    func testReattachWithoutStartedAtFallsBackToCurrentTime() async throws {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      environment.resumeStartedAt = nil
      let gate = OperationGate()
      environment.resumeGate = gate
      let session = InstallerSession(environment: environment)

      let before = Date()
      let operation = Task { await session.inspect() }
      await gate.waitUntilEntered()
      let after = Date()

      guard case .installing(let progress) = session.phase else {
        return XCTFail("Expected installing phase while reattached, got \(session.phase)")
      }
      XCTAssertGreaterThanOrEqual(
        progress.startedAt.timeIntervalSince1970, before.timeIntervalSince1970 - 1)
      XCTAssertLessThanOrEqual(
        progress.startedAt.timeIntervalSince1970, after.timeIntervalSince1970 + 1)

      await gate.release()
      await operation.value
      XCTAssertFalse(session.isExecuting)
    }

    func testRestoredCredentialRejectionReleasesOnlyTheNoWorkLatch() async throws {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      environment.resumeError = EngineXPCSubmissionError.machineOwnerCredentialsRejected
      let session = InstallerSession(environment: environment)
      await session.inspect()
      XCTAssertFalse(session.hasExecutionStarted)
      XCTAssertTrue(session.canInspect)
      XCTAssertEqual(environment.executeCount, 0)
    }

    func testRestoredPreparationFailureAllowsFreshInspectionWithoutReplayingTheJob() async throws {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      environment.pendingInitialFailure = .engineFailed(
        EngineFailureNotice(
          reason: .firmwarePreparation, exitStatus: 1, diskUnchanged: true,
          summary: "Preparation failed"))
      let session = InstallerSession(environment: environment)
      await session.inspect()
      XCTAssertFalse(session.hasExecutionStarted)
      XCTAssertTrue(session.canInspect)
      XCTAssertFalse(session.canStartInstallation)
      XCTAssertEqual(environment.executeCount, 0)
      XCTAssertEqual(environment.prepareCount, 0)
      guard case .failed = session.phase else { return XCTFail("Expected preparation error") }
    }

    func testRestoredRecoveryRetryUsesASeparateCapabilityWithoutCreatingAFreshApproval()
      async throws
    {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      environment.pendingRecoveryRetry = true
      environment.payloadPrefetchRequired = true
      environment.engineSupported = false
      let session = InstallerSession(environment: environment)
      await session.inspect()
      XCTAssertFalse(environment.hasApprovedPlan)
      XCTAssertTrue(session.canRetryRecoveryAuthorization)
      XCTAssertFalse(session.canStartInstallation)
      XCTAssertTrue(session.hasExecutionStarted)
      XCTAssertEqual(environment.prepareCount, 0)
      session.presentRecoveryRetryCredentials()
      XCTAssertEqual(session.credentialSheet.context?.kind, .retryRecoveryAuthorization)
      await session.submit(try authorization())
      XCTAssertEqual(environment.lastOperation, .retryRecoveryAuthorization)
      XCTAssertEqual(environment.prefetchWaitCount, 0)
      XCTAssertEqual(environment.prefetchStartCount, 0)
      XCTAssertEqual(environment.prepareCount, 0)
    }

    func testBlockedHostCannotRetryARestoredInstallation() async throws {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      environment.pendingRecoveryRetry = true
      environment.installationBlocked = true
      let session = InstallerSession(environment: environment)
      await session.inspect()
      XCTAssertFalse(session.canRetryRecoveryAuthorization)
      session.presentRecoveryRetryCredentials()
      await session.submit(try authorization())
      XCTAssertEqual(environment.executeCount, 0)
    }

    func testFailedResetIsSetAsideOnlyWhenThePersonStartsOver() async throws {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      environment.resumeError = EngineXPCSubmissionError.engineFailed(
        EngineFailureNotice(
          reason: .unclassified, exitStatus: 1, diskUnchanged: false,
          summary: "The preserved installation did not complete."))
      environment.startOverAvailable = true
      let session = InstallerSession(environment: environment)
      await session.inspect()
      // Reopening the app never sets the job aside on its own.
      XCTAssertEqual(environment.startOverCount, 0)
      XCTAssertTrue(session.hasExecutionStarted)
      XCTAssertFalse(session.canInspect)
      XCTAssertTrue(session.canStartOver)
      guard case .failed = session.phase else { return XCTFail("Expected the failed reset") }
      let started = await session.startOver()
      XCTAssertTrue(started)
      XCTAssertEqual(environment.startOverCount, 1)
      XCTAssertFalse(session.hasExecutionStarted)
      XCTAssertFalse(session.canStartOver)
      XCTAssertTrue(session.canInspect)
      XCTAssertTrue(session.canChangeChannel)
      environment.resumeError = nil
      await session.inspect()
      XCTAssertEqual(environment.resumeCount, 1)
      XCTAssertEqual(environment.executeCount, 0)
      guard case .welcome = session.phase else { return XCTFail("Expected a fresh choice") }
    }

    func testResumableResetKeepsItsRetryAndStartsOverOnlyWhenChosen() async throws {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      environment.pendingRecoveryRetry = true
      environment.startOverAvailable = true
      let session = InstallerSession(environment: environment)
      await session.inspect()
      XCTAssertTrue(session.canRetryRecoveryAuthorization)
      XCTAssertTrue(session.canStartOver)
      XCTAssertEqual(environment.startOverCount, 0)
      session.presentRecoveryRetryCredentials()
      XCTAssertFalse(session.canStartOver)
      let started = await session.startOver()
      XCTAssertFalse(started)
      XCTAssertEqual(environment.startOverCount, 0)
      session.dismissCredentials()
      XCTAssertTrue(session.canStartOver)
    }

    func testUnconfirmedOrRefusedJobIsNeverSetAside() async throws {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      environment.resumeError = InstallerJobError.interrupted
      let session = InstallerSession(environment: environment)
      await session.inspect()
      XCTAssertFalse(session.canStartOver)
      let ignored = await session.startOver()
      XCTAssertFalse(ignored)
      XCTAssertEqual(environment.startOverCount, 0)
      XCTAssertTrue(session.hasExecutionStarted)

      // The helper refuses when the job no longer qualifies; nothing changes.
      let refusing = MockInstallerEnvironment()
      refusing.pendingInstallation = true
      refusing.resumeError = EngineXPCSubmissionError.engineFailed(
        EngineFailureNotice(
          reason: .unclassified, exitStatus: 1, diskUnchanged: false, summary: "Stopped"))
      refusing.startOverAvailable = true
      refusing.startOverError = InstallerJobError.invalidRequest
      let other = InstallerSession(environment: refusing)
      await other.inspect()
      refusing.startOverAvailable = false
      let refused = await other.startOver()
      XCTAssertFalse(refused)
      XCTAssertEqual(refusing.startOverCount, 1)
      XCTAssertTrue(other.hasExecutionStarted)
      XCTAssertFalse(other.canStartOver)
      XCTAssertNotNil(other.startOverMessage)
      guard case .failed = other.phase else { return XCTFail("Expected the failure to remain") }
    }

    func testPriorBootInterruptedJobOffersStartOverAndRecoversCleanly() async throws {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      environment.resumeError = InstallerJobError.interrupted
      environment.startOverAvailable = true
      let session = InstallerSession(environment: environment)
      await session.inspect()
      XCTAssertTrue(session.hasExecutionStarted)
      XCTAssertTrue(session.canStartOver)
      guard case .failed = session.phase else {
        return XCTFail("Expected failed interrupted job")
      }
      let started = await session.startOver()
      XCTAssertTrue(started)
      XCTAssertEqual(environment.startOverCount, 1)
      XCTAssertFalse(session.hasExecutionStarted)
      XCTAssertFalse(session.canStartOver)
      XCTAssertTrue(session.canInspect)
      environment.resumeError = nil
      await session.inspect()
      guard case .welcome = session.phase else {
        return XCTFail("Expected clean inspection after abandoning interrupted job")
      }
    }

    func testInterruptedDownloadOffersTryAgainWhenTheHelperCanContinue() async throws {
      let environment = MockInstallerEnvironment()
      environment.retryAfterFailure = true
      environment.startOverAvailable = true
      environment.executeResults = [
        .failure(
          EngineXPCSubmissionError.engineFailed(
            EngineFailureNotice(
              reason: .networkUnavailable, exitStatus: 1, diskUnchanged: false,
              summary: "The connection to Apple's servers was lost.")))
      ]
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()
      await session.submit(try authorization())
      guard case .failed(let failure) = session.phase else {
        return XCTFail("Expected the interrupted download")
      }
      XCTAssertEqual(failure.headline, "The download was interrupted")
      XCTAssertTrue(failure.retryRecoveryAvailable)
      XCTAssertTrue(session.canRetryRecoveryAuthorization)
      XCTAssertTrue(session.canStartOver)
      XCTAssertEqual(environment.executeCount, 1)
      // Try again continues the same job from its last verified step.
      session.presentRecoveryRetryCredentials()
      await session.submit(try authorization())
      XCTAssertEqual(environment.executeCount, 2)
      XCTAssertEqual(environment.lastOperation, .retryRecoveryAuthorization)
      XCTAssertEqual(environment.prepareCount, 1)
    }

    func testLiveResetFailureOffersStartOverWhenTheHelperAllows() async throws {
      let environment = MockInstallerEnvironment()
      environment.startOverAvailable = true
      environment.executeResults = [
        .failure(
          EngineXPCSubmissionError.engineFailed(
            EngineFailureNotice(
              reason: .unclassified, exitStatus: 1, diskUnchanged: false,
              summary: "The preserved installation did not complete.")))
      ]
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()
      await session.submit(try authorization())
      XCTAssertTrue(session.hasExecutionStarted)
      XCTAssertTrue(session.canStartOver)
      XCTAssertEqual(environment.startOverCount, 0)
    }

    func testUnknownPendingJobOutcomeKeepsFreshExecutionBlocked() async throws {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      environment.resumeError = InstallerJobError.interrupted
      let session = InstallerSession(environment: environment)
      await session.inspect()
      XCTAssertTrue(session.hasExecutionStarted)
      XCTAssertFalse(session.canInspect)
      XCTAssertFalse(session.canStartInstallation)
      XCTAssertEqual(environment.executeCount, 0)
      guard case .failed = session.phase else { return XCTFail("Expected interrupted job failure") }
    }
    func testCompletedInstallResumesWhenFreshInventoryHasNoSpaceOrRecognizedStub() async throws {
      let environment = MockInstallerEnvironment()
      environment.hasCompletedInstallation = true
      environment.host = HostDisplay(
        chipAndSpace: "Apple A18 Pro · 13 GB free", supported: true,
        spaceShortfall: .insufficientSpace(requiredBytes: 68_000_000_000, availableBytes: 0))
      let session = InstallerSession(environment: environment)
      await session.inspect()
      XCTAssertEqual(session.recoveryAccount?.target, environment.accountReply?.target)
      XCTAssertNotNil(session.recoveryAccount?.ticket)
      guard case .existingInstallRefused = session.phase else {
        return XCTFail("A completed handoff must resume before fresh-install allocation checks")
      }
      XCTAssertFalse(session.canStartInstallation)
      XCTAssertEqual(environment.executeCount, 0)
      XCTAssertEqual(environment.prepareCount, 0)
      XCTAssertEqual(environment.prefetchStartCount, 0)
      XCTAssertEqual(environment.requestShutdownCount, 0)
    }

    func testRecoveryHandoffCanShutDownBeforeCreatingAccount() async throws {
      let environment = MockInstallerEnvironment()
      environment.shutdownAccepted = true
      environment.host = HostDisplay(
        chipAndSpace: "Apple A18 Pro", supported: true,
        existingInstalls: [
          ExistingInstallDisplay(sourceIdentifier: "disk0s3", sizeDescription: "89 GB")
        ])
      let target = RecoveryAccountTarget(
        volumeName: "Aurora", systemUUID: "11111111-1111-4111-8111-111111111111",
        dataUUID: "22222222-2222-4222-8222-222222222222",
        groupUUID: "33333333-3333-4333-8333-333333333333",
        prebootUUID: "44444444-4444-4444-8444-444444444444")
      for phase in [nil, "allocating", "creating", "prepared", "awaiting-ownership", "finalized"]
        as [String?]
      {
        environment.accountReply = RecoveryAccountReply(
          ticket: "bound-ticket", target: target,
          record: phase.map {
            RecoveryAccountRecord(
              target: target, username: "owner", generatedUID: UUID().uuidString, phase: $0)
          })
        let session = InstallerSession(environment: environment)
        await session.inspect()
        let before = environment.requestShutdownCount
        let accepted = try await session.prepareRecoveryHandoffAndShutdown()
        XCTAssertTrue(accepted)
        XCTAssertEqual(environment.requestShutdownCount, before + 1)
        XCTAssertTrue(environment.startupDiskOwners.isEmpty)
        // With an account the same step chooses the startup disk first.
        let owner = try MachineOwnerAuthorization(username: "owner", password: Data("pw".utf8))
        let repaired = try await session.prepareRecoveryHandoffAndShutdown(
          choosingStartupDisk: owner)
        XCTAssertTrue(repaired)
        XCTAssertEqual(environment.startupDiskOwners, [owner])
        environment.startupDiskOwners = []
      }
    }
    func testRecoveryHandoffFailureDoesNotShutDown() async throws {
      let environment = MockInstallerEnvironment()
      environment.host = HostDisplay(
        chipAndSpace: "Apple A18 Pro", supported: true,
        existingInstalls: [
          ExistingInstallDisplay(sourceIdentifier: "disk0s3", sizeDescription: "89 GB")
        ])
      let target = RecoveryAccountTarget(
        volumeName: "Aurora", systemUUID: "11111111-1111-4111-8111-111111111111",
        dataUUID: "22222222-2222-4222-8222-222222222222",
        groupUUID: "33333333-3333-4333-8333-333333333333",
        prebootUUID: "44444444-4444-4444-8444-444444444444")
      environment.accountReply = RecoveryAccountReply(ticket: "bound-ticket", target: target)
      for changedTarget in [false, true] {
        environment.handoffFails = !changedTarget
        environment.handoffOverride = changedTarget ? RecoveryAccountReply() : nil
        let session = InstallerSession(environment: environment)
        await session.inspect()
        do {
          _ = try await session.prepareRecoveryHandoffAndShutdown()
          XCTFail("Incomplete or changed Recovery handoff must fail")
        } catch {}
        XCTAssertEqual(environment.requestShutdownCount, 0)
        XCTAssertFalse(session.isBusy)
      }
    }

    func testCompletedInstallResumesOnlyAccountSetupWithoutExecutingAgain() async throws {
      let environment = MockInstallerEnvironment()
      environment.host = HostDisplay(
        chipAndSpace: "Apple A18 Pro", supported: true,
        existingInstalls: [
          ExistingInstallDisplay(sourceIdentifier: "disk0s3", sizeDescription: "89 GB")
        ])
      let target = RecoveryAccountTarget(
        volumeName: "Aurora",
        systemUUID: "11111111-1111-4111-8111-111111111111",
        dataUUID: "22222222-2222-4222-8222-222222222222",
        groupUUID: "33333333-3333-4333-8333-333333333333",
        prebootUUID: "44444444-4444-4444-8444-444444444444")
      environment.accountReply = RecoveryAccountReply(ticket: "bound-ticket", target: target)
      let session = InstallerSession(environment: environment)
      await session.inspect()
      XCTAssertEqual(session.recoveryAccount?.target, target)
      XCTAssertFalse(session.canChangeChannel)
      try await session.prepareRecoveryAccount(username: "owner", password: Data("short".utf8))
      XCTAssertEqual(environment.accountCalls, ["inspect", "prepare:bound-ticket:owner"])
      XCTAssertEqual(environment.executeCount, 0)
      XCTAssertEqual(environment.prepareCount, 0)
      XCTAssertEqual(environment.prefetchStartCount, 0)
    }
    func testChannelAvailabilityKeepsTheLatestCheck() async {
      let environment = MockInstallerEnvironment()
      let slow = OperationGate()
      environment.availabilityGates = [slow, nil]
      let unreachable = ReleaseChannelAvailability.checkFailed(.network)
      let current: [ReleaseChannel: ReleaseChannelAvailability] = [
        .stable: .noRelease, .rc: .noRelease, .testing: .available, .edge: .notPublished,
      ]
      environment.availabilityAnswers = [
        [.stable: unreachable, .rc: unreachable, .testing: unreachable],
        current,
      ]
      let session = InstallerSession(environment: environment)
      XCTAssertEqual(session.channelAvailability, [:])

      let first = Task { await session.refreshChannelAvailability() }
      await slow.waitUntilEntered()
      await session.refreshChannelAvailability()
      XCTAssertEqual(session.channelAvailability[.testing], .available)

      await slow.release()
      await first.value
      // The slow, older check finished last but does not overwrite the newer one.
      XCTAssertEqual(session.channelAvailability, current)
    }

    func testPrivateLimineProfileSubmitsExplicitEncryptionChoice() async throws {
      for encrypt in [false, true] {
        let environment = MockInstallerEnvironment()
        let profile = InstallerBuildProfile.resolve(infoDictionary: [
          "AuroraPrivateLimineTest": true
        ])
        let session = InstallerSession(
          environment: environment, allowsEncryption: profile.allowsEncryption)
        XCTAssertTrue(session.encryptLinuxDisk)
        await session.inspect()
        await session.continueToPlan()
        session.continueToPlanReview()
        session.setEncryptLinuxDisk(encrypt)
        XCTAssertEqual(environment.storedEncryptLinuxDisk, encrypt)
        session.setAcknowledged(true)
        session.approve()
        session.presentInstallCredentials()
        await session.submit(try authorization())
        XCTAssertEqual(environment.lastEncryptLinuxDisk, encrypt)
      }
    }

    func testPlainOnlyProfileCannotEnableEncryptionOrResetIntoIt() async throws {
      let environment = MockInstallerEnvironment()
      let session = InstallerSession(environment: environment, allowsEncryption: false)
      XCTAssertFalse(session.encryptLinuxDisk)
      XCTAssertFalse(environment.storedEncryptLinuxDisk)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setEncryptLinuxDisk(true)
      XCTAssertFalse(session.encryptLinuxDisk)
      XCTAssertFalse(environment.storedEncryptLinuxDisk)
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()
      await session.submit(try authorization())
      XCTAssertEqual(environment.lastEncryptLinuxDisk, false)
    }

    func testPlainOnlyProfileReinspectKeepsPlainState() async {
      let environment = MockInstallerEnvironment()
      let session = InstallerSession(environment: environment, allowsEncryption: false)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setEncryptLinuxDisk(true)
      await session.inspect()
      XCTAssertFalse(session.encryptLinuxDisk)
      XCTAssertFalse(environment.storedEncryptLinuxDisk)
    }

    func testMissingLiveInstallationCannotReachShutdownAfterCompletion() async throws {
      let environment = MockInstallerEnvironment()
      environment.accountReply = nil
      let session = await ready(environment)
      session.presentInstallCredentials()
      await session.submit(try authorization())
      guard case .failed(let failure) = session.phase else {
        return XCTFail("A historical completion must not show the Recovery handoff")
      }
      XCTAssertEqual(failure.headline, "Couldn’t verify the installation")
      XCTAssertFalse(session.shutDown())
      XCTAssertEqual(environment.requestShutdownCount, 0)
    }

    func testAHelperThatIsAwayAfterACompletedInstallationNeverFailsIt() async throws {
      let retiring = ClosedEngineHelperError.retiring as NSError
      let replaced = ClosedEngineHelperError.beingReplaced as NSError
      let unavailable: [any Error] = [
        EngineXPCSubmissionError.helperRejected(domain: retiring.domain, code: retiring.code),
        EngineXPCSubmissionError.helperRejected(domain: replaced.domain, code: replaced.code),
        EngineXPCSubmissionError.connectionFailed, ClosedEngineHelperError.retiring,
      ]
      for error in unavailable {
        let environment = MockInstallerEnvironment()
        environment.completedAccountError = error
        let session = await ready(environment)
        session.presentInstallCredentials()
        await session.submit(try authorization())
        guard case .awaitingRecovery = session.phase else {
          return XCTFail("\(error) failed the installation: \(session.phase)")
        }
        XCTAssertNil(session.recoveryAccount)
        XCTAssertEqual(environment.executeCount, 1)
      }

      // A helper that isn't there to look, as when it unregistered, doesn't
      // fail it either.
      let gone = MockInstallerEnvironment()
      gone.accountReply = nil
      gone.probedHelper = HelperDisplay(status: .missing)
      let session = await ready(gone)
      session.presentInstallCredentials()
      await session.submit(try authorization())
      guard case .awaitingRecovery = session.phase else {
        return XCTFail("A missing helper failed the installation: \(session.phase)")
      }

      // A failed account step still fails, as before.
      let failing = MockInstallerEnvironment()
      failing.completedAccountError = AccountSetupFailure("The target changed.")
      let other = await ready(failing)
      other.presentInstallCredentials()
      await other.submit(try authorization())
      guard case .failed(let failure) = other.phase else {
        return XCTFail("Expected the account failure, got \(other.phase)")
      }
      XCTAssertEqual(failure.headline, "Couldn’t verify the installation")
    }

    func testHappyPathFollowsTheTransitionTable() async throws {
      let environment = MockInstallerEnvironment()
      let session = InstallerSession(environment: environment)

      await session.inspect()
      guard case .welcome = session.phase else {
        return XCTFail("Expected welcome, got \(session.phase)")
      }

      await session.continueToPlan()
      session.continueToPlanReview()
      guard case .planReview(_, let acknowledged) = session.phase else {
        return XCTFail("Expected planReview, got \(session.phase)")
      }
      XCTAssertFalse(acknowledged)

      session.setAcknowledged(true)
      session.approve()
      guard case .awaitingInstall = session.phase else {
        return XCTFail("Expected awaitingInstall, got \(session.phase)")
      }
      XCTAssertEqual(environment.approveCount, 1)
      XCTAssertTrue(session.canStartInstallation)

      session.presentInstallCredentials()
      XCTAssertNotNil(session.credentialSheet.context)

      await session.submit(try authorization())
      guard case .awaitingRecovery = session.phase else {
        return XCTFail("Expected awaitingRecovery, got \(session.phase)")
      }
      XCTAssertTrue(session.hasExecutionStarted)
      XCTAssertEqual(environment.executeCount, 1)
      XCTAssertEqual(environment.lastOperation, .install)
      XCTAssertNil(session.credentialSheet.context)

      session.shutDown()
      XCTAssertEqual(environment.requestShutdownCount, 1)
      guard case .awaitingRecovery = session.phase else {
        return XCTFail("Expected awaitingRecovery, got \(session.phase)")
      }
    }

    func testBlockedHostLocksToUnsupported() async {
      let environment = MockInstallerEnvironment()
      environment.installationBlocked = true
      environment.host = MockInstallerEnvironment.blockedHost
      let session = InstallerSession(environment: environment)

      await session.inspect()

      guard case .unsupported(let failure) = session.phase else {
        return XCTFail("Expected unsupported, got \(session.phase)")
      }
      XCTAssertTrue(failure.isBlockedModel)
      XCTAssertTrue(session.installationBlocked)
      XCTAssertFalse(session.canStartInstallation)

      // Locked: nothing but re-inspection moves the phase.
      await session.continueToPlan()
      session.continueToPlanReview()
      guard case .unsupported = session.phase else {
        return XCTFail("Blocked host must stay locked")
      }
    }

    func testUnsupportedEngineExplainsItselfWithoutClaimingABlockedModel() async {
      let environment = MockInstallerEnvironment()
      environment.host = HostDisplay(
        chipAndSpace: "Apple M1 Pro · 464 GB free",
        supported: false,
        blockingReason: PlainLanguage.engineUnavailable
      )
      let session = InstallerSession(environment: environment)

      await session.inspect()

      guard case .unsupported(let failure) = session.phase else {
        return XCTFail("Expected unsupported, got \(session.phase)")
      }
      XCTAssertFalse(failure.isBlockedModel)
      XCTAssertEqual(failure.headline, PlainLanguage.notReadyHeadline)
      XCTAssertEqual(failure.plainDetail, PlainLanguage.engineUnavailable)
    }

    func testExternalStorageBlockShowsReasonWithoutClaimingUnsupportedModel() async {
      let reason = "Start this installer from macOS on your Mac’s internal storage."
      let environment = MockInstallerEnvironment()
      environment.installationBlocked = true
      environment.host = HostDisplay(
        chipAndSpace: "Apple M4 · 464 GB free",
        supported: false,
        blockingReason: reason
      )
      let session = InstallerSession(environment: environment)

      await session.inspect()

      guard case .unsupported(let failure) = session.phase else {
        return XCTFail("Expected unsupported, got \(session.phase)")
      }
      XCTAssertFalse(failure.isBlockedModel)
      XCTAssertNil(session.modelSupported)
      XCTAssertEqual(failure.headline, PlainLanguage.notReadyHeadline)
      XCTAssertEqual(failure.plainDetail, reason)
      XCTAssertNil(failure.remedy)
      XCTAssertTrue(session.installationBlocked)
      XCTAssertFalse(session.canStartInstallation)

      await session.continueToPlan()
      guard case .unsupported = session.phase else {
        return XCTFail("Externally booted host must stay locked")
      }
    }

    func testSpaceShortfallStopsBeforeAnythingIsDownloaded() async {
      let environment = MockInstallerEnvironment()
      environment.host = HostDisplay(
        chipAndSpace: "Apple M1 · 117 GB free",
        supported: true,
        spaceShortfall: .insufficientSpace(
          requiredBytes: 76_562_825_216, availableBytes: 73_528_246_272)
      )
      let session = InstallerSession(environment: environment)

      await session.inspect()

      guard case .unsupported(let failure) = session.phase else {
        return XCTFail("Expected unsupported, got \(session.phase)")
      }
      XCTAssertFalse(failure.isBlockedModel)
      XCTAssertEqual(failure.device, environment.host)
      XCTAssertEqual(
        failure.headline, "Free up at least 4 GB to install Aurora")
      XCTAssertEqual(
        failure.remedy,
        "Delete files you don’t need in macOS and empty the Trash, then choose Check again. If an old Linux installation is on this Mac, Erase Linux gives its space back."
      )

      await session.continueToPlan()
      XCTAssertEqual(environment.prepareCount, 0)
    }

    func testPreparationHoldsUntilContinue() async {
      let environment = MockInstallerEnvironment()
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()

      guard case .planPrepared(_, let update) = session.phase else {
        return XCTFail("Expected planPrepared, got \(session.phase)")
      }
      XCTAssertTrue(update.rows.allSatisfy { $0.phase == .verified })
      session.approve()
      XCTAssertEqual(environment.approveCount, 0)

      session.continueToPlanReview()
      guard case .planReview(_, let acknowledged) = session.phase else {
        return XCTFail("Expected planReview, got \(session.phase)")
      }
      XCTAssertFalse(acknowledged)
    }

    func testReplanCarriesTheChosenSizeAndSkipsTheHold() async {
      let environment = MockInstallerEnvironment()
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()

      await session.replan(auroraBytes: 200_000_000_000)

      XCTAssertEqual(environment.lastAuroraBytes, 200_000_000_000)
      XCTAssertEqual(environment.prepareCount, 2)
      guard case .planReview(_, let acknowledged) = session.phase else {
        return XCTFail("Expected planReview after replan, got \(session.phase)")
      }
      XCTAssertFalse(acknowledged)
    }

    func testReplanRequiresFreshAcknowledgementEvenWhenAllocationIsUnchanged() async {
      let environment = MockInstallerEnvironment()
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)

      await session.replan(auroraBytes: 200_000_000_000)

      guard case .planReview(_, let acknowledged) = session.phase else {
        return XCTFail("Expected planReview after replan, got \(session.phase)")
      }
      XCTAssertFalse(acknowledged)
      XCTAssertEqual(session.planRevision, 2)
      XCTAssertNotNil(session.allocationNotice)
      session.approve()
      XCTAssertEqual(environment.approveCount, 0)
    }

    func testReplanKeepsTheRunningDownload() async throws {
      let environment = MockInstallerEnvironment()
      environment.payloadPrefetchRequired = true
      let gate = OperationGate()
      environment.prefetchGate = gate
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      await gate.waitUntilEntered()
      session.continueToPlanReview()
      let cancelsBefore = environment.prefetchCancelCount

      await session.replan(auroraBytes: 200_000_000_000)

      XCTAssertEqual(environment.prefetchCancelCount, cancelsBefore)
      // Starting the second prefetch precedes parking it on the gate.
      // Releasing between those steps would strand the new waiter.
      await waitUntil { await gate.waiterCount == 2 }
      XCTAssertEqual(environment.prefetchStartCount, 2)
      XCTAssertNotEqual(session.prefetchState, .verified)
      session.setAcknowledged(true)
      session.approve()
      XCTAssertFalse(session.canStartInstallation)

      await gate.release()
      await waitUntil { session.prefetchState == .verified }
      XCTAssertTrue(session.canStartInstallation)
    }

    func testAFirstPreparationThatFailsStopsTheDownloadItStarted() async {
      let environment = MockInstallerEnvironment()
      environment.payloadPrefetchRequired = true
      environment.prepareError = InstallerReleaseConfigurationError.releaseResourcesUnavailable
      let session = InstallerSession(environment: environment)
      await session.inspect()

      await session.continueToPlan()

      guard case .failed = session.phase else {
        return XCTFail("Expected failed, got \(session.phase)")
      }
      XCTAssertGreaterThan(environment.prefetchCancelCount, environment.cancelsBeforePrepare)
      XCTAssertEqual(environment.prefetchStartCount, 0)
    }

    func testAnExistingInstallFoundWhilePlanningStopsTheDownload() async {
      let environment = MockInstallerEnvironment()
      environment.payloadPrefetchRequired = true
      environment.existingInstalls = [
        ExistingInstallDisplay(sourceIdentifier: "disk0s3", sizeDescription: "128 GB")
      ]
      let session = InstallerSession(environment: environment)
      await session.inspect()

      await session.continueToPlan()

      guard case .existingInstallRefused = session.phase else {
        return XCTFail("Expected existingInstallRefused, got \(session.phase)")
      }
      XCTAssertGreaterThan(environment.prefetchCancelCount, environment.cancelsBeforePrepare)
    }

    func testAFailedSizeChangeStopsTheDownload() async {
      let environment = MockInstallerEnvironment()
      environment.payloadPrefetchRequired = true
      let gate = OperationGate()
      environment.prefetchGate = gate
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      await gate.waitUntilEntered()
      session.continueToPlanReview()
      let cancelsBefore = environment.prefetchCancelCount
      environment.prepareError = InstallerReleaseConfigurationError.releaseResourcesUnavailable

      await session.replan(auroraBytes: 200_000_000_000)

      guard case .failed = session.phase else {
        return XCTFail("Expected failed, got \(session.phase)")
      }
      XCTAssertGreaterThan(environment.prefetchCancelCount, cancelsBefore)
      await gate.release()
    }

    func testReplanWaitsForAPayloadTheCatalogReplaced() async throws {
      let environment = MockInstallerEnvironment()
      environment.payloadPrefetchRequired = true
      let first = OperationGate()
      environment.prefetchGate = first
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      await first.waitUntilEntered()
      await first.release()
      await waitUntil { session.prefetchState == .verified }

      session.continueToPlanReview()
      let second = OperationGate()
      environment.prefetchGate = second
      environment.payloadPrefetchState = .idle
      await session.replan(auroraBytes: 200_000_000_000)

      await second.waitUntilEntered()
      XCTAssertNotEqual(session.prefetchState, .verified)
      XCTAssertEqual(environment.prefetchStartCount, 2)
      session.setAcknowledged(true)
      session.approve()
      XCTAssertFalse(session.canStartInstallation)

      await second.release()
      await waitUntil { session.prefetchState == .verified }
      XCTAssertTrue(session.canStartInstallation)
    }

    func testTheOldDownloadCannotVerifyAPayloadTheCatalogReplaced() async throws {
      let environment = MockInstallerEnvironment()
      environment.payloadPrefetchRequired = true
      let first = OperationGate()
      environment.prefetchGate = first
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      await first.waitUntilEntered()
      session.continueToPlanReview()

      let second = OperationGate()
      environment.prefetchGate = second
      environment.payloadPrefetchState = .idle
      await session.replan(auroraBytes: 200_000_000_000)
      await second.waitUntilEntered()

      await first.release()
      try await Task.sleep(for: .milliseconds(50))
      XCTAssertNotEqual(session.prefetchState, .verified)
      session.setAcknowledged(true)
      session.approve()
      XCTAssertFalse(session.canStartInstallation)

      await second.release()
      await waitUntil { session.prefetchState == .verified }
      XCTAssertTrue(session.canStartInstallation)
    }

    func testAFailureDeliveredAfterAReplanCannotBlockTheRetry() async throws {
      let environment = MockInstallerEnvironment()
      environment.payloadPrefetchRequired = true
      let first = OperationGate()
      environment.prefetchGate = first
      environment.prefetchFailure = true
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      await first.waitUntilEntered()
      session.continueToPlanReview()

      let second = OperationGate()
      environment.prefetchGate = second
      environment.prefetchFailure = false
      await session.replan(auroraBytes: 200_000_000_000)
      await second.waitUntilEntered()

      await first.release()
      try await Task.sleep(for: .milliseconds(50))
      if case .failed = session.prefetchState {
        XCTFail("A stale failure reached the session: \(session.prefetchState)")
      }

      await second.release()
      await waitUntil { session.prefetchState == .verified }
      session.setAcknowledged(true)
      session.approve()
      XCTAssertTrue(session.canStartInstallation)
    }

    func testAFailedDownloadShowsItsReasonAndCanBeRetried() async throws {
      let environment = MockInstallerEnvironment()
      environment.payloadPrefetchRequired = true
      environment.prefetchFailure = true
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      await waitUntil {
        if case .failed = session.prefetchState { return true }
        return false
      }
      XCTAssertEqual(session.prefetchState, .failed("retry"))
      XCTAssertTrue(session.canRetryPrefetch)

      environment.prefetchFailure = false
      session.retryPrefetch()
      XCTAssertEqual(environment.prefetchRestartCount, 1)
      await waitUntil { session.prefetchState == .verified }
      XCTAssertFalse(session.canRetryPrefetch)
      session.setAcknowledged(true)
      session.approve()
      XCTAssertTrue(session.canStartInstallation)
    }

    func testApproveRequiresAcknowledgement() async {
      let environment = MockInstallerEnvironment()
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()

      session.approve()

      XCTAssertEqual(environment.approveCount, 0)
      guard case .planReview = session.phase else {
        return XCTFail("Expected to stay in planReview")
      }
    }

    func testIllegalTransitionsAreNoOps() async {
      let environment = MockInstallerEnvironment()
      let session = InstallerSession(environment: environment)

      // Before inspection completes nothing may advance.
      session.approve()
      session.setAcknowledged(true)
      session.presentInstallCredentials()
      session.refreshHelperStatus()
      await session.continueToPlan()
      session.continueToPlanReview()

      XCTAssertEqual(environment.approveCount, 0)
      XCTAssertEqual(environment.prepareCount, 0)
      guard case .inspecting = session.phase else {
        return XCTFail("Expected inspecting, got \(session.phase)")
      }
    }

    func testTheHelpersPreparationShowsOnTheInstallScreenNotTheSheet() async throws {
      let environment = MockInstallerEnvironment()
      let session = await ready(environment)
      let gate = OperationGate()
      environment.executeGate = gate
      session.presentInstallCredentials()
      let authorization = try authorization()
      let operation = Task { await session.submit(authorization) }
      await gate.waitUntilEntered()
      // The app has checked the account; the helper is still preparing and
      // no journal record has arrived.
      XCTAssertNil(session.credentialSheet.context)
      guard case .installing(let progress) = session.phase else {
        return XCTFail("Expected the install screen, got \(session.phase)")
      }
      XCTAssertEqual(progress.phaseTitle, PlainLanguage.installPreparing)
      XCTAssertEqual(environment.calls.count, 2)
      XCTAssertTrue(environment.calls.first?.hasPrefix("ensureHelper") == true)
      XCTAssertEqual(environment.calls.last, "execute")
      await gate.release()
      await operation.value
    }

    func testTheInstallScreenListsThePreparationAndTheStepTheHelperIsOn() async throws {
      let environment = MockInstallerEnvironment()
      let session = await ready(environment)
      let gate = OperationGate()
      environment.executeGate = gate
      environment.preparationSteps = ["credential_validation", "owner_snapshot", "a_newer_step"]
      session.presentInstallCredentials()
      let authorization = try authorization()
      let operation = Task { await session.submit(authorization) }
      await gate.waitUntilEntered()
      await waitUntil {
        guard case .installing(let progress) = session.phase else { return false }
        return session.journal.preparationStep == 2 && progress.stepIndex == 0
      }
      guard case .installing(let progress) = session.phase else {
        return XCTFail("Expected the preparation on the install screen, got \(session.phase)")
      }
      XCTAssertEqual(progress.phaseTitle, PlainLanguage.installPreparing)
      XCTAssertEqual(progress.stepLabels, PlainLanguage.installSteps)
      XCTAssertEqual(progress.stepIndex, 0, "The account check is part of getting ready.")
      await gate.release()
      await operation.value
    }

    func testStatusDetailPropagatesToInstallScreenWithoutChangingJournalState() async throws {
      let environment = MockInstallerEnvironment()
      let session = await ready(environment)
      let gate = OperationGate()
      environment.executeGate = gate
      environment.statusDetails = [
        "Checking macOS container…",
        "Shrinking macOS container (40%)…",
      ]
      session.presentInstallCredentials()
      let authorization = try authorization()
      let operation = Task { await session.submit(authorization) }
      await gate.waitUntilEntered()
      await waitUntil {
        guard case .installing(let progress) = session.phase else { return false }
        return progress.statusDetail == "Shrinking macOS container (40%)…"
      }
      guard case .installing(let progress) = session.phase else {
        return XCTFail("Expected installing state, got \(session.phase)")
      }
      XCTAssertEqual(progress.statusDetail, "Shrinking macOS container (40%)…")
      XCTAssertTrue(session.journal.checkpoints.isEmpty)
      XCTAssertNil(session.journal.completion)
      XCTAssertFalse(session.journal.degraded)
      XCTAssertTrue(session.journal.feed.isEmpty)
      await gate.release()
      await operation.value
    }

    func testOutOfOrderStatusDetailDropsStaleUpdateAfterNilClear() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [
        .failure(EngineXPCSubmissionError.machineOwnerCredentialsRejected),
        .success(MockInstallerEnvironment.recoveryCompletion),
      ]
      let session = await ready(environment)
      let gate = OperationGate()
      environment.executeGate = gate
      session.presentInstallCredentials()
      let firstAuth = try authorization()
      let operation = Task { await session.submit(firstAuth) }
      await gate.waitUntilEntered()

      let activeOperation = session.operationID
      let sequencer = SessionStatusDetailSequencer()
      let initialSeq = sequencer.next()
      let staleShrinkSeq = sequencer.next()
      let clearSeq = sequencer.next()

      session.applyStatusDetail(
        "Shrinking macOS container (20%)…", sequence: initialSeq, operation: activeOperation)
      guard case .installing(let first) = session.phase else {
        return XCTFail("Expected installing state, got \(session.phase)")
      }
      XCTAssertEqual(first.statusDetail, "Shrinking macOS container (20%)…")

      // Deliver the later nil clear before the earlier 40% update.
      session.applyStatusDetail(nil, sequence: clearSeq, operation: activeOperation)
      session.applyStatusDetail(
        "Shrinking macOS container (40%)…", sequence: staleShrinkSeq, operation: activeOperation)
      guard case .installing(let afterStale) = session.phase else {
        return XCTFail("Expected installing state, got \(session.phase)")
      }
      XCTAssertNil(afterStale.statusDetail)

      // A mismatched operation ID is also dropped even with a higher sequence.
      session.applyStatusDetail(
        "Shrinking macOS container (90%)…", sequence: clearSeq + 10, operation: UUID())
      guard case .installing(let afterForeign) = session.phase else {
        return XCTFail("Expected installing state, got \(session.phase)")
      }
      XCTAssertNil(afterForeign.statusDetail)

      await gate.release()
      await operation.value
      XCTAssertFalse(session.hasExecutionStarted)

      // Starting another execution on the same session resets latestStatusDetailSequence.
      let secondGate = OperationGate()
      environment.executeGate = secondGate
      environment.statusDetails = []
      let secondAuth = try authorization()
      let secondOp = Task { await session.submit(secondAuth) }
      await secondGate.waitUntilEntered()
      XCTAssertEqual(session.latestStatusDetailSequence, 0)
      session.applyStatusDetail(
        "Checking macOS container…", sequence: 1, operation: session.operationID)
      guard case .installing(let restarted) = session.phase else {
        return XCTFail("Expected installing state, got \(session.phase)")
      }
      XCTAssertEqual(restarted.statusDetail, "Checking macOS container…")
      await secondGate.release()
      await secondOp.value

      // Resume path uses the same per-operation sequencing and drops stale updates.
      let resumeEnv = MockInstallerEnvironment()
      resumeEnv.pendingInstallation = true
      let resumeGate = OperationGate()
      resumeEnv.resumeGate = resumeGate
      resumeEnv.resumeStatusDetails = ["Shrinking macOS container (40%)…", nil]
      let resumedSession = InstallerSession(environment: resumeEnv)
      let resumeTask = Task { await resumedSession.inspect() }
      await resumeGate.waitUntilEntered()
      await waitUntil { resumedSession.latestStatusDetailSequence == 2 }
      let resumedOperation = resumedSession.operationID
      // Both callbacks used sequences 1 and 2, so replaying sequence 1 is ignored.
      resumedSession.applyStatusDetail(
        "Shrinking macOS container (40%)…", sequence: 1, operation: resumedOperation)
      guard case .installing(let resumedProgress) = resumedSession.phase else {
        return XCTFail("Expected installing state, got \(resumedSession.phase)")
      }
      XCTAssertNil(resumedProgress.statusDetail)
      await resumeGate.release()
      await resumeTask.value
    }

    func testCredentialRejectionReopensTheSheet() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [
        .failure(EngineXPCSubmissionError.machineOwnerCredentialsRejected),
        .success(MockInstallerEnvironment.recoveryCompletion),
      ]
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()

      await session.submit(try authorization())

      guard case .awaitingInstall(_, _, let sheet) = session.phase else {
        return XCTFail("Expected awaitingInstall, got \(session.phase)")
      }
      XCTAssertEqual(sheet.context?.error, .credentialsRejected)
      // The helper rejects credentials before any work starts, so the one-shot
      // latch is released for a second attempt.
      XCTAssertFalse(session.hasExecutionStarted)
      XCTAssertTrue(session.canStartInstallation)

      await session.submit(try authorization())
      guard case .awaitingRecovery = session.phase else {
        return XCTFail("Expected awaitingRecovery, got \(session.phase)")
      }
      XCTAssertEqual(environment.executeCount, 2)
    }

    func testNonCredentialFailureKeepsTheOneShotLatch() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [
        .failure(EngineXPCSubmissionError.connectionFailed)
      ]
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()

      await session.submit(try authorization())

      guard case .failed(let failure) = session.phase else {
        return XCTFail("Expected failed, got \(session.phase)")
      }
      XCTAssertFalse(failure.retryRecoveryAvailable)
      XCTAssertTrue(session.hasExecutionStarted)
      XCTAssertNotNil(failure.technicalDetail)
    }

    func testRecoveryRetryIsOnlyReachableWhenEligible() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [
        .failure(EngineXPCSubmissionError.recoveryAuthorizationFailed),
        .success(MockInstallerEnvironment.recoveryCompletion),
      ]
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()
      await session.submit(try authorization())

      guard case .failed(let failure) = session.phase else {
        return XCTFail("Expected failed, got \(session.phase)")
      }
      XCTAssertTrue(failure.retryRecoveryAvailable)
      XCTAssertTrue(session.canRetryRecoveryAuthorization)

      session.presentRecoveryRetryCredentials()
      XCTAssertEqual(
        session.credentialSheet.context?.kind,
        .retryRecoveryAuthorization
      )

      await session.submit(try authorization())
      XCTAssertEqual(environment.lastOperation, .retryRecoveryAuthorization)
      guard case .awaitingRecovery = session.phase else {
        return XCTFail("Expected awaitingRecovery, got \(session.phase)")
      }
    }

    func testRetrySheetStaysClosedWithoutEligibility() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [
        .failure(EngineXPCSubmissionError.connectionFailed)
      ]
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()
      await session.submit(try authorization())

      session.presentRecoveryRetryCredentials()

      XCTAssertNil(session.credentialSheet.context)
      XCTAssertFalse(session.canRetryRecoveryAuthorization)
    }

    func testHelperMustBeReachableBeforeInstallationCanStart() async {
      let environment = MockInstallerEnvironment()
      environment.helper = HelperDisplay(status: .missing)
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)
      session.approve()

      XCTAssertFalse(session.canStartInstallation)
      session.presentInstallCredentials()
      XCTAssertNil(session.credentialSheet.context)

      // The installer package installs the system daemon; refreshing picks it
      // up. There is no registration or Login Items approval step.
      environment.helper = HelperDisplay(status: .current)
      session.refreshHelperStatus()
      XCTAssertTrue(session.canStartInstallation)
    }

    func testAMissingHelperTheBuildCanInstallDoesNotBlockInstallation() async throws {
      let environment = MockInstallerEnvironment()
      environment.helper = HelperDisplay(status: .missing, canInstall: true)
      let session = try await approvedSession(environment)

      XCTAssertTrue(session.canStartInstallation)
      session.presentInstallCredentials()
      XCTAssertNotNil(session.credentialSheet.context)

      await session.submit(try authorization())
      XCTAssertEqual(environment.calls, ["ensureHelper:owner", "execute"])
    }

    func testACurrentHelperIsStillCheckedBeforeInstalling() async throws {
      let environment = MockInstallerEnvironment()
      environment.helper = HelperDisplay(status: .current, canInstall: true)
      let session = try await approvedSession(environment)

      session.presentInstallCredentials()
      await session.submit(try authorization())
      // Setup still runs: it confirms the helper answers and is current.
      XCTAssertEqual(environment.calls, ["ensureHelper:owner", "execute"])
    }

    func testPostRebootPendingInstallationPromptsToStartStoppedHelperAndResumesSavedJob()
      async throws
    {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      environment.helper = HelperDisplay(status: .missing, canInstall: true)
      environment.startOverAvailable = true
      let startupNotice = EngineFailureNotice(
        reason: .recoveryPreparation, exitStatus: 1, diskUnchanged: false,
        summary: "macOS couldn't set Aurora as the startup disk: BYErrorDomain Code=410")
      environment.pendingRecoveryFailure = .engineFailed(startupNotice)

      let session = InstallerSession(environment: environment)
      await session.inspect()

      // Did not hang in resumeInstallation or enable Start over when helper is gone after reboot.
      XCTAssertEqual(environment.resumeCount, 0)
      XCTAssertTrue(session.helperResumeAvailable)
      XCTAssertTrue(session.canStartHelperToResume)
      XCTAssertFalse(session.canStartOver)
      guard case .failed(let stoppedFailure) = session.phase else {
        return XCTFail("Expected stopped helper failure, got \(session.phase)")
      }
      XCTAssertEqual(stoppedFailure.headline, "The installer helper stopped")

      // Presenting credentials opens startHelperToResume; wrong password reopens in place.
      session.presentResumeHelperCredentials()
      XCTAssertEqual(session.credentialSheet.context?.kind, .startHelperToResume)
      environment.ensureHelperError = EngineXPCSubmissionError.machineOwnerCredentialsRejected
      await session.submit(try authorization())
      XCTAssertEqual(session.credentialSheet.context?.error, .credentialsRejected)
      XCTAssertTrue(session.helperResumeAvailable)
      XCTAssertEqual(environment.resumeCount, 0)

      // Valid password starts the helper and loads the saved job with its non-password failure.
      await session.submit(try authorization())
      XCTAssertEqual(environment.calls, ["ensureHelper:owner", "ensureHelper:owner"])
      XCTAssertEqual(environment.resumeCount, 1)
      XCTAssertFalse(session.helperResumeAvailable)
      XCTAssertNil(session.credentialSheet.context)
      XCTAssertTrue(session.canRetryRecoveryAuthorization)
      guard case .failed(let resumedFailure) = session.phase else {
        return XCTFail("Expected resumed failure, got \(session.phase)")
      }
      XCTAssertTrue(resumedFailure.retryRecoveryAvailable)
      XCTAssertEqual(
        resumedFailure.headline, "macOS couldn’t select Aurora as the startup disk")
      XCTAssertFalse(resumedFailure.remedy?.contains("password you used before") == true)
    }

    func testPostRebootHelperCanStartBeforeThisMacIsInspected() async throws {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      environment.helper = HelperDisplay(status: .missing, canInstall: true)
      environment.pendingRecoveryRetry = true
      // The live environment reports blocked until something inspects the Mac.
      environment.installationBlocked = true

      let session = InstallerSession(environment: environment)
      await session.inspect()

      XCTAssertTrue(session.canStartHelperToResume)
      session.presentResumeHelperCredentials()
      XCTAssertEqual(session.credentialSheet.context?.kind, .startHelperToResume)
      await session.submit(try authorization())
      XCTAssertEqual(environment.calls, ["ensureHelper:owner"])
      XCTAssertEqual(environment.resumeCount, 1)
    }

    func testPostRebootPendingInstallationOffersReenableWhenHelperIsSwitchedOff() async throws {
      let environment = MockInstallerEnvironment()
      environment.pendingInstallation = true
      environment.helper = HelperDisplay(status: .disabled, canInstall: true)
      environment.pendingRecoveryRetry = true

      let session = InstallerSession(environment: environment)
      await session.inspect()

      XCTAssertEqual(environment.resumeCount, 0)
      XCTAssertTrue(session.helperResumeAvailable)
      session.presentResumeHelperCredentials()
      XCTAssertEqual(session.credentialSheet.context?.kind, .startHelperToResume)
      XCTAssertEqual(session.credentialSheet.context?.helperSwitchedOff, true)

      await session.submit(try authorization())
      XCTAssertEqual(
        environment.calls, ["ensureHelper:owner:reenable", "ensureHelper:owner", "execute"])
      XCTAssertEqual(environment.resumeCount, 1)
      XCTAssertEqual(environment.lastOperation, .retryRecoveryAuthorization)
    }

    /// A restarted Mac whose saved job waits only for the macOS password.
    private func pausedSession(_ environment: MockInstallerEnvironment) async -> InstallerSession {
      environment.pendingInstallation = true
      environment.helper = HelperDisplay(status: .missing, canInstall: true)
      environment.pendingRecoveryRetry = true
      let session = InstallerSession(environment: environment)
      await session.inspect()
      session.presentResumeHelperCredentials()
      return session
    }

    func testThePasswordThatStartsTheHelperAlsoFinishesTheSavedJob() async throws {
      let environment = MockInstallerEnvironment()
      let session = await pausedSession(environment)
      await session.submit(try authorization())
      XCTAssertEqual(environment.calls, ["ensureHelper:owner", "ensureHelper:owner", "execute"])
      XCTAssertEqual(environment.lastOperation, .retryRecoveryAuthorization)
      XCTAssertEqual(environment.resumeCount, 1)
      XCTAssertNil(session.credentialSheet.context)
      XCTAssertFalse(session.isBusy)
      XCTAssertFalse(session.canRetryRecoveryAuthorization)
      if case .failed = session.phase { XCTFail("The saved job stopped: \(session.phase)") }
    }

    func testARefusedPasswordIsAskedForAgainAfterTheHelperStarted() async throws {
      let environment = MockInstallerEnvironment()
      let session = await pausedSession(environment)
      environment.executeResults = [
        .failure(EngineXPCSubmissionError.machineOwnerCredentialsRejected)
      ]
      await session.submit(try authorization())
      XCTAssertEqual(environment.executeCount, 1)
      XCTAssertEqual(session.credentialSheet.context?.kind, .retryRecoveryAuthorization)
      XCTAssertEqual(session.credentialSheet.context?.error, .credentialsRejected)
      XCTAssertTrue(session.canRetryRecoveryAuthorization)
      session.dismissCredentials()
      guard case .failed(let failure) = session.phase else {
        return XCTFail("Expected the paused job, got \(session.phase)")
      }
      XCTAssertTrue(failure.retryRecoveryAvailable)
    }

    func testATypoDuringHelperSetupShowsTheUsualRejection() async throws {
      let environment = MockInstallerEnvironment()
      environment.helper = HelperDisplay(status: .missing, canInstall: true)
      environment.ensureHelperError = EngineXPCSubmissionError.machineOwnerCredentialsRejected
      let session = try await approvedSession(environment)
      session.presentInstallCredentials()

      await session.submit(try authorization())

      XCTAssertEqual(session.credentialSheet.context?.error, .credentialsRejected)
      XCTAssertEqual(environment.executeCount, 0)
      XCTAssertTrue(session.canStartInstallation)
    }

    func testHelperSetupFailuresReopenTheSheetWithoutRunning() async throws {
      let cases: [(InstallerHelperSetupError, CredentialSheetError)] = [
        (.cancelled, .helperSetupCancelled),
        (.switchedOff, .helperSwitchedOff),
        (.busy, .helperBusy),
        (.notAdministrator, .notAdministrator),
        (.failed("launchd"), .helperSetupFailed),
        (.unavailable, .helperSetupFailed),
      ]
      for (setupError, sheetError) in cases {
        let environment = MockInstallerEnvironment()
        environment.helper = HelperDisplay(status: .missing, canInstall: true)
        environment.ensureHelperError = setupError
        let session = try await approvedSession(environment)
        session.presentInstallCredentials()

        await session.submit(try authorization())

        XCTAssertEqual(session.credentialSheet.context?.error, sheetError, "\(setupError)")
        XCTAssertEqual(environment.executeCount, 0, "\(setupError)")
        // Nothing ran, so the person can simply try again.
        XCTAssertTrue(session.canStartInstallation, "\(setupError)")
        await session.submit(try authorization())
        XCTAssertEqual(environment.executeCount, 1, "\(setupError)")
      }
    }

    func testRecoveryRetrySetsUpTheHelperOnceForItsOwnPassword() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [
        .failure(EngineXPCSubmissionError.recoveryAuthorizationFailed),
        .success(MockInstallerEnvironment.recoveryCompletion),
      ]
      let session = try await approvedSession(environment)
      session.presentInstallCredentials()
      await session.submit(try authorization())
      session.presentRecoveryRetryCredentials()
      await session.submit(try authorization())

      XCTAssertEqual(
        environment.calls, ["ensureHelper:owner", "execute", "ensureHelper:owner", "execute"])
    }

    func testASwitchedOffHelperIsOfferedBackBeforeThePasswordIsTyped() async throws {
      let environment = MockInstallerEnvironment()
      environment.helper = HelperDisplay(status: .current, canInstall: true)
      environment.probedHelper = HelperDisplay(status: .disabled, canInstall: true)
      let session = try await approvedSession(environment)
      session.presentInstallCredentials()
      XCTAssertEqual(session.credentialSheet.context?.helperSwitchedOff, false)

      await session.checkWhetherHelperIsSwitchedOff()

      XCTAssertEqual(session.credentialSheet.context?.helperSwitchedOff, true)
      await session.submit(try authorization())
      XCTAssertEqual(environment.calls, ["ensureHelper:owner:reenable", "execute"])
    }

    func testAnAnsweringHelperLeavesTheSheetAlone() async throws {
      let environment = MockInstallerEnvironment()
      environment.helper = HelperDisplay(status: .current, canInstall: true)
      let session = try await approvedSession(environment)
      session.presentInstallCredentials()

      await session.checkWhetherHelperIsSwitchedOff()

      XCTAssertEqual(session.credentialSheet.context?.helperSwitchedOff, false)
      await session.submit(try authorization())
      XCTAssertEqual(environment.calls, ["ensureHelper:owner", "execute"])
    }

    func testABuildThatCannotInstallTheHelperDoesNotOfferToTurnItOn() async throws {
      let environment = MockInstallerEnvironment()
      environment.probedHelper = HelperDisplay(status: .disabled, canInstall: false)
      let session = try await approvedSession(environment)
      session.presentInstallCredentials()

      await session.checkWhetherHelperIsSwitchedOff()

      XCTAssertEqual(session.credentialSheet.context?.helperSwitchedOff, false)
    }

    func testSwitchedOffFoundAtSubmitReopensTheSheetOfferingToTurnItOn() async throws {
      let environment = MockInstallerEnvironment()
      environment.helper = HelperDisplay(status: .current, canInstall: true)
      environment.ensureHelperError = InstallerHelperSetupError.switchedOff
      let session = try await approvedSession(environment)
      session.presentInstallCredentials()

      await session.submit(try authorization())

      XCTAssertEqual(session.credentialSheet.context?.error, .helperSwitchedOff)
      XCTAssertEqual(session.credentialSheet.context?.helperSwitchedOff, true)
      await session.submit(try authorization())
      XCTAssertEqual(
        environment.calls, ["ensureHelper:owner", "ensureHelper:owner:reenable", "execute"])
    }

    func testTheRecoveryRetrySheetIsOfferedTheSameChoice() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [
        .failure(EngineXPCSubmissionError.recoveryAuthorizationFailed),
        .success(MockInstallerEnvironment.recoveryCompletion),
      ]
      let session = try await approvedSession(environment)
      session.presentInstallCredentials()
      await session.submit(try authorization())
      environment.helper = HelperDisplay(status: .current, canInstall: true)
      environment.probedHelper = HelperDisplay(status: .disabled, canInstall: true)
      session.presentRecoveryRetryCredentials()

      await session.checkWhetherHelperIsSwitchedOff()

      XCTAssertEqual(session.credentialSheet.context?.kind, .retryRecoveryAuthorization)
      XCTAssertEqual(session.credentialSheet.context?.helperSwitchedOff, true)
    }

    func testAnUnsupportedMacNeverReachesHelperSetup() async throws {
      let environment = MockInstallerEnvironment()
      environment.helper = HelperDisplay(status: .missing, canInstall: true)
      let session = try await approvedSession(environment)
      environment.installationBlocked = true

      XCTAssertFalse(session.canStartInstallation)
      session.presentInstallCredentials()
      XCTAssertNil(session.credentialSheet.context)
      await session.submit(try authorization())
      XCTAssertEqual(environment.calls, [])
    }

    func testABuildThatCannotInstallTheHelperStillNeedsItInPlace() async throws {
      let environment = MockInstallerEnvironment()
      environment.helper = HelperDisplay(status: .missing, canInstall: false)
      let session = try await approvedSession(environment)

      XCTAssertFalse(session.canStartInstallation)
      XCTAssertFalse(environment.helper.isReady)
    }

    private func approvedSession(
      _ environment: MockInstallerEnvironment
    ) async throws -> InstallerSession {
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)
      session.approve()
      return session
    }

    func testJournalChunksDriveTheInstallingDisplay() async throws {
      let environment = MockInstallerEnvironment()
      environment.journalChunks = try JournalFixture.lines()
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()

      await session.submit(try authorization())

      XCTAssertEqual(
        session.journal.checkpoints.map(\.identifier),
        [
          "apfs-target-prepared", "stub-and-esp-installed",
          "recovery-handoff-prepared",
        ]
      )
      XCTAssertFalse(session.journal.degraded)
    }

    func testDownloadProgressIsKeyedByRole() async {
      let environment = MockInstallerEnvironment()
      environment.progressUpdates = [
        AssetProgressUpdate(
          stage: .downloading,
          rows: [
            AssetProgressRow(
              role: "payload",
              fileName: "payload.zip",
              bytesCompleted: 10,
              totalBytes: 100,
              phase: .downloading
            )
          ]
        ),
        AssetProgressUpdate(
          stage: .downloading,
          rows: [
            AssetProgressRow(
              role: "payload",
              fileName: "payload.zip",
              bytesCompleted: 100,
              totalBytes: 100,
              phase: .verified
            ),
            AssetProgressRow(
              role: "engine",
              fileName: "engine.tar.gz",
              bytesCompleted: 5,
              totalBytes: 20,
              phase: .downloading
            ),
          ]
        ),
      ]
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()

      XCTAssertEqual(session.stagingProgress["payload"]?.phase, .verified)
      XCTAssertEqual(session.stagingProgress["payload"]?.bytesCompleted, 100)
      XCTAssertEqual(session.stagingProgress["engine"]?.bytesCompleted, 5)
    }

    func testReInspectionCannotClearAnExecutionLatch() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [.failure(EngineXPCSubmissionError.recoveryAuthorizationFailed)]
      let session = await ready(environment)
      session.presentInstallCredentials()
      await session.submit(try authorization())
      let phase = session.phase
      let discards = environment.discardCount
      await session.inspect()
      XCTAssertEqual(session.phase, phase)
      XCTAssertEqual(environment.discardCount, discards)
      XCTAssertTrue(session.hasExecutionStarted)
      XCTAssertTrue(session.recoveryRetryAvailable)
      XCTAssertFalse(session.canChangeChannel)
    }

    /// Cancelling the password goes back to the review, where the size can
    /// change, and revokes the approval; Install approves again.
    func testCancellingThePasswordReturnsToTheReviewAndRevokesApproval() async {
      let environment = MockInstallerEnvironment()
      let session = await ready(environment)
      session.presentInstallCredentials()
      session.dismissCredentials()
      XCTAssertFalse(environment.hasApprovedPlan)
      guard case .planReview(_, let acknowledged) = session.phase else {
        return XCTFail("Expected review")
      }
      XCTAssertTrue(acknowledged)
      XCTAssertFalse(session.canStartInstallation)
      session.approve()
      XCTAssertTrue(environment.hasApprovedPlan)
    }

    func testInspectionCannotOverlapInspection() async {
      let environment = MockInstallerEnvironment()
      let gate = OperationGate()
      environment.inspectGate = gate
      let session = InstallerSession(environment: environment)
      let operation = Task { await session.inspect() }
      await gate.waitUntilEntered()
      let discards = environment.discardCount
      await session.inspect()
      XCTAssertEqual(environment.discardCount, discards)
      XCTAssertFalse(session.canChangeChannel)
      await gate.release()
      await operation.value
      guard case .welcome = session.phase else { return XCTFail("Expected welcome") }
    }

    func testPreparationBlocksResetAndRejectsDelayedProgress() async {
      let environment = MockInstallerEnvironment()
      let session = InstallerSession(environment: environment)
      await session.inspect()
      let gate = OperationGate()
      environment.prepareGate = gate
      let operation = Task { await session.continueToPlan() }
      await gate.waitUntilEntered()
      let discards = environment.discardCount
      await session.inspect()
      XCTAssertEqual(environment.discardCount, discards)
      XCTAssertFalse(session.canChangeChannel)
      await gate.release()
      await operation.value
      session.continueToPlanReview()
      let phase = session.phase
      environment.savedProgress?(AssetProgressUpdate(stage: .downloading))
      await Task.yield()
      XCTAssertEqual(session.phase, phase)
    }

    func testExecutionBlocksResetBackAndDuplicateSubmission() async throws {
      let environment = MockInstallerEnvironment()
      let session = await ready(environment)
      let gate = OperationGate()
      environment.executeGate = gate
      session.presentInstallCredentials()
      let authorization = try authorization()
      let operation = Task { await session.submit(authorization) }
      await gate.waitUntilEntered()
      let phase = session.phase
      let discards = environment.discardCount
      await session.inspect()
      session.editPlan()
      session.dismissCredentials()
      await session.submit(authorization)
      XCTAssertEqual(session.phase, phase)
      XCTAssertEqual(environment.discardCount, discards)
      XCTAssertEqual(environment.executeCount, 1)
      XCTAssertTrue(session.hasExecutionStarted)
      XCTAssertFalse(session.canChangeChannel)
      await gate.release()
      await operation.value
      let terminal = session.phase
      environment.savedJournal?(try JournalFixture.data())
      await Task.yield()
      XCTAssertEqual(session.phase, terminal)
    }

    func testUnknownOutcomesStayLockedWithAndWithoutCheckpointEvidence() async throws {
      let errors: [any Error] = [
        EngineXPCSubmissionError.connectionFailed,
        EngineXPCSubmissionError.emptyResponse,
        EngineXPCSubmissionError.helperRejected(domain: "Executor", code: 1),
      ]
      for error in errors {
        for hasCheckpoint in [false, true] {
          let environment = MockInstallerEnvironment()
          environment.executeResults = [.failure(error)]
          if hasCheckpoint {
            environment.journalChunks = Array(try JournalFixture.lines().prefix(5))
          }
          let session = await ready(environment)
          session.presentInstallCredentials()
          await session.submit(try authorization())
          guard case .failed(let failure) = session.phase else {
            return XCTFail("Expected failure")
          }
          XCTAssertFalse(failure.plainDetail.contains("Nothing was changed"))
          XCTAssertFalse(session.canInspect)
          XCTAssertFalse(session.canRetryRecoveryAuthorization)
          XCTAssertEqual(session.journal.checkpoints.isEmpty, !hasCheckpoint)
        }
      }
    }

    func testEngineRefusalReleasesTheLatchOnlyWithJournalProof() async throws {
      for unchanged in [false, true] {
        let environment = MockInstallerEnvironment()
        environment.executeResults = [
          .failure(
            EngineXPCSubmissionError.engineFailed(
              EngineFailureNotice(
                reason: .approvedSpaceChanged, exitStatus: 1, diskUnchanged: unchanged,
                summary: "aurora_execution.ExecutionAdmissionError: approved extent changed")))
        ]
        let session = await ready(environment)
        let approvedBytes = environment.plan.auroraBytes
        session.presentInstallCredentials()
        await session.submit(try authorization())
        guard case .failed(let failure) = session.phase else {
          return XCTFail("Expected failure")
        }
        XCTAssertEqual(failure.replanAvailable, unchanged)
        XCTAssertEqual(session.hasExecutionStarted, !unchanged)
        XCTAssertEqual(session.canInspect, unchanged)
        let prepared = environment.prepareCount

        await session.replanAfterEngineRefusal()
        if unchanged {
          XCTAssertEqual(environment.prepareCount, prepared + 1)
          XCTAssertEqual(environment.lastAuroraBytes, approvedBytes)
          guard case .planReview(_, let acknowledged) = session.phase else {
            return XCTFail("Expected planReview, got \(session.phase)")
          }
          XCTAssertFalse(acknowledged)
          XCTAssertFalse(session.canStartInstallation)
        } else {
          XCTAssertEqual(environment.prepareCount, prepared)
          guard case .failed = session.phase else { return XCTFail("Expected failure") }
        }
      }
    }

    func testUnsupportedModelHostNamesTheMac() async throws {
      let environment = MockInstallerEnvironment()
      environment.engineSupported = false
      environment.host = HostDisplay(
        chipAndSpace: "Apple M3 · 400 GB free", supported: false,
        unsupportedModel: UnsupportedModelDisplay(
          deviceIdentifier: "apple,j504", modelIdentifier: "Mac15,3",
          supportedDeviceIdentifiers: ["apple,j314s"]))
      let session = InstallerSession(environment: environment)
      await session.inspect()
      guard case .unsupported(let failure) = session.phase else {
        return XCTFail("Expected unsupported, got \(session.phase)")
      }
      XCTAssertTrue(failure.isBlockedModel)
      XCTAssertTrue(failure.plainDetail.contains("Mac15,3"))
      XCTAssertTrue(try XCTUnwrap(failure.remedy).contains("M1: MacBook Pro"))
      XCTAssertNotNil(failure.device)
    }

    func testShutdownRetainsInstructionsForAcceptedAndFailedRequests() async throws {
      for accepted in [false, true] {
        let environment = MockInstallerEnvironment()
        environment.shutdownAccepted = accepted
        let session = await ready(environment)
        XCTAssertFalse(session.shutDown())
        XCTAssertEqual(environment.requestShutdownCount, 0)
        session.presentInstallCredentials()
        await session.submit(try authorization())
        let phase = session.phase
        XCTAssertEqual(session.shutDown(), accepted)
        XCTAssertEqual(session.phase, phase)
        XCTAssertNotNil(session.shutdownMessage)
        XCTAssertEqual(environment.requestShutdownCount, 1)
      }
    }

    func testRestartOnlyAfterVerifiedInstalledCompletion() async throws {
      let environment = MockInstallerEnvironment()
      environment.restartAccepted = true
      environment.executeResults = [
        .success(
          CompletionDisplay(
            nextAction: .verifyInstalledSystem, headline: "Aurora is installed",
            subheadline: "Restart to start Aurora.", verified: [], handoff: nil))
      ]
      let session = await ready(environment)
      XCTAssertFalse(session.restartInstalledSystem())
      XCTAssertEqual(environment.requestRestartCount, 0)
      session.presentInstallCredentials()
      await session.submit(try authorization())
      guard case .done = session.phase else { return XCTFail("Expected completed installation") }
      XCTAssertTrue(session.restartInstalledSystem())
      XCTAssertEqual(environment.requestRestartCount, 1)
      XCTAssertNotNil(session.restartMessage)

      let recoveryEnvironment = MockInstallerEnvironment()
      let recoverySession = await ready(recoveryEnvironment)
      recoverySession.presentInstallCredentials()
      await recoverySession.submit(try authorization())
      XCTAssertFalse(recoverySession.restartInstalledSystem())
      XCTAssertEqual(recoveryEnvironment.requestRestartCount, 0)
    }

    private func ready(_ environment: MockInstallerEnvironment) async -> InstallerSession {
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)
      session.approve()
      return session
    }

    func testPreparationFailureSurfacesTechnicalDetail() async {
      let environment = MockInstallerEnvironment()
      environment.prepareError =
        InstallerReleaseConfigurationError
        .releaseResourcesUnavailable
      let session = InstallerSession(environment: environment)
      await session.inspect()

      await session.continueToPlan()
      session.continueToPlanReview()

      guard case .failed(let failure) = session.phase else {
        return XCTFail("Expected failed, got \(session.phase)")
      }
      XCTAssertEqual(failure.plainDetail, PlainLanguage.releaseResourcesUnavailable)
      XCTAssertNotNil(failure.technicalDetail)
    }

    func testSpaceShortfallRoundsUpAndRequiresAFreshPlanAfterRechecking() async {
      let environment = MockInstallerEnvironment()
      let session = InstallerSession(environment: environment)
      // A fractional GB must not be rounded down, including just above a whole GB.
      for (available, expectedGB): (UInt64, Int) in [
        (34_500_000_000, 6), (34_000_000_000, 6), (33_999_999_999, 7),
      ] {
        environment.prepareError = InstallerAllocationRecommendationError.insufficientSpace(
          requiredBytes: 40_000_000_000, availableBytes: available)
        await session.inspect()
        await session.continueToPlan()

        guard case .failed(let failure) = session.phase else {
          return XCTFail("Expected a space shortfall during planning.")
        }
        XCTAssertEqual(failure.headline, "Free up at least \(expectedGB) GB to install Aurora")
        XCTAssertTrue(session.canInspect)
        XCTAssertFalse(session.canStartInstallation)
        session.approve()
        session.presentInstallCredentials()
        XCTAssertNil(session.credentialSheet.context)
        XCTAssertFalse(environment.hasApprovedPlan)
        XCTAssertFalse(session.hasExecutionStarted)
      }

      environment.prepareError = nil
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      guard case .planReview(_, let acknowledged) = session.phase else {
        return XCTFail("A successful recheck should allow a fresh plan review.")
      }
      XCTAssertFalse(acknowledged)
      XCTAssertFalse(session.canStartInstallation)
    }

    func testSnapshotFailureAllowsRecheckingWithoutAuthorizingInstallation() async {
      let environment = MockInstallerEnvironment()
      environment.prepareError =
        InstallerAllocationRecommendationError.snapshotConstrained(.timeMachine)
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()

      guard case .failed(let failure) = session.phase else {
        return XCTFail("Expected a snapshot preparation failure.")
      }
      XCTAssertEqual(
        failure.actionURL,
        URL(string: "https://support.apple.com/en-us/102154")
      )
      XCTAssertTrue(session.canInspect)
      XCTAssertFalse(session.canStartInstallation)
      session.approve()
      session.presentInstallCredentials()
      XCTAssertNil(session.credentialSheet.context)
      XCTAssertFalse(environment.hasApprovedPlan)
      XCTAssertFalse(session.hasExecutionStarted)

      environment.prepareError = nil
      await session.inspect()
      guard case .welcome = session.phase else {
        return XCTFail("Rechecking should return to the welcome step.")
      }
      await session.continueToPlan()
      session.continueToPlanReview()
      guard case .planReview(_, let acknowledged) = session.phase else {
        return XCTFail("A successful recheck should allow a fresh plan review.")
      }
      XCTAssertFalse(acknowledged)
      XCTAssertFalse(session.canStartInstallation)
    }

    private func authorization() throws -> MachineOwnerAuthorization {
      try MachineOwnerAuthorization(
        username: "owner",
        password: Data("secret".utf8)
      )
    }

    /// Polls `predicate` until it holds, for up to ten seconds of wall time.
    /// A fixed count of short sleeps gave up after about two seconds, which a
    /// loaded CI runner can spend before the session's task is scheduled.
    private func waitUntil(
      file: StaticString = #filePath,
      line: UInt = #line,
      _ predicate: @escaping @MainActor () async -> Bool
    ) async {
      let deadline = ContinuousClock.now.advanced(by: .seconds(10))
      while ContinuousClock.now < deadline {
        if await predicate() { return }
        try? await Task.sleep(for: .milliseconds(10))
      }
      if await predicate() { return }
      XCTFail("The condition did not hold within ten seconds.", file: file, line: line)
    }

    // MARK: Existing install

    func testAnExistingInstallIsRefusedBeforeAnythingIsFetched() async {
      let environment = MockInstallerEnvironment()
      let install = ExistingInstallDisplay(
        sourceIdentifier: "disk0s3",
        sizeDescription: "128 GB"
      )
      environment.host = HostDisplay(
        chipAndSpace: MockInstallerEnvironment.supportedHost.chipAndSpace,
        supported: true,
        existingInstalls: [install]
      )
      let session = InstallerSession(environment: environment)
      await session.inspect()

      guard case .existingInstallRefused(let host) = session.phase else {
        return XCTFail("Expected existingInstallRefused, got \(session.phase)")
      }
      XCTAssertEqual(host.existingInstalls, [install])
      // Nothing was planned, so nothing was fetched.
      XCTAssertEqual(environment.prepareCount, 0)

      await session.continueToPlan()
      session.setAcknowledged(true)
      session.approve()
      guard case .existingInstallRefused = session.phase else {
        return XCTFail("Expected the refusal to stay, got \(session.phase)")
      }
      XCTAssertEqual(environment.prepareCount, 0)
      XCTAssertFalse(session.canStartInstallation)
    }

    func testAnUnfinishedInstallationCanOnlyBeErased() async throws {
      let environment = MockInstallerEnvironment()
      environment.host = HostDisplay(
        chipAndSpace: MockInstallerEnvironment.supportedHost.chipAndSpace,
        supported: true,
        existingInstalls: [
          ExistingInstallDisplay(
            sourceIdentifier: "disk0s3", sizeDescription: "6 GB", partial: true)
        ])
      environment.accountReply = nil
      let session = InstallerSession(environment: environment)
      await session.inspect()
      guard case .existingInstallRefused = session.phase else {
        return XCTFail("Expected the unfinished installation to stop a fresh install")
      }
      XCTAssertFalse(session.canPreparePreservedReinstall)
      await session.reinstallPreservingStage1()
      XCTAssertEqual(environment.preservedPrepareCount, 0)
      XCTAssertEqual(environment.prepareCount, 0)
    }

    func testExistingInstallCanReviewAnExplicitPreservedReinstall() async throws {
      let environment = MockInstallerEnvironment()
      environment.host = HostDisplay(
        chipAndSpace: MockInstallerEnvironment.supportedHost.chipAndSpace,
        supported: true,
        existingInstalls: [
          ExistingInstallDisplay(sourceIdentifier: "disk0s3", sizeDescription: "128 GB")
        ])
      let session = InstallerSession(environment: environment)
      await session.inspect()
      XCTAssertNotNil(session.recoveryAccount?.target)
      session.showExistingInstallOptions()
      XCTAssertNil(session.recoveryAccount)
      await session.reinstallPreservingStage1()
      XCTAssertEqual(environment.preservedPrepareCount, 1)
      XCTAssertEqual(environment.prepareCount, 0)
      session.continueToPlanReview()
      guard case .planReview(let plan, _) = session.phase else {
        return XCTFail("Expected preserved reinstall review")
      }
      XCTAssertTrue(plan.preservesStage1)
      XCTAssertFalse(plan.isResizable)
      session.setEncryptLinuxDisk(false)
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()
      await session.submit(try authorization())
      XCTAssertEqual(environment.lastEncryptLinuxDisk, false)
    }

    func testAnExistingInstallFoundWhilePlanningIsRefusedToo() async {
      let environment = MockInstallerEnvironment()
      let install = ExistingInstallDisplay(
        sourceIdentifier: "disk0s3",
        sizeDescription: "128 GB"
      )
      environment.existingInstalls = [install]
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()

      guard case .existingInstallRefused = session.phase else {
        return XCTFail("Expected existingInstallRefused, got \(session.phase)")
      }
      XCTAssertEqual(environment.prepareCount, 1)
    }

    /// On the M2 Max (apple,j414c, enabled in the signed catalog) the header
    /// said NOT SUPPORTED because an older install was still on the disk. Only
    /// a refused model says that; a stop for any other reason says Supported
    /// when the Mac is, and nothing when the installer couldn't tell.
    func testHeaderSaysNotSupportedOnlyForARefusedModel() async {
      let supported = MockInstallerEnvironment.supportedHost
      let install = ExistingInstallDisplay(sourceIdentifier: "disk0s3", sizeDescription: "256 GB")
      let cases: [(String, HostDisplay, Bool, Bool?)] = [
        ("ready", supported, false, true),
        (
          "existing install on a supported Mac",
          HostDisplay(
            chipAndSpace: supported.chipAndSpace, supported: true, existingInstalls: [install]),
          false, true
        ),
        (
          "existing install, engine couldn't tell",
          HostDisplay(
            chipAndSpace: supported.chipAndSpace, supported: false, existingInstalls: [install]),
          false, nil
        ),
        (
          "too little space",
          HostDisplay(
            chipAndSpace: supported.chipAndSpace, supported: true,
            spaceShortfall: .insufficientSpace(
              requiredBytes: 76_562_825_216, availableBytes: 73_528_246_272)),
          false, true
        ),
        (
          "not ready",
          HostDisplay(
            chipAndSpace: supported.chipAndSpace, supported: false,
            blockingReason: "The installer engine is unavailable."),
          false, nil
        ),
        (
          "model not in the catalog",
          HostDisplay(
            chipAndSpace: "Apple M3 · 400 GB free", supported: false,
            unsupportedModel: UnsupportedModelDisplay(
              deviceIdentifier: "apple,j504", modelIdentifier: "Mac15,3",
              supportedDeviceIdentifiers: ["apple,j314s"])),
          false, false
        ),
        ("blocked model", HostDisplay(chipAndSpace: "Apple M4 Pro", supported: false), true, false),
      ]
      for (name, host, blocked, expected) in cases {
        let environment = MockInstallerEnvironment()
        environment.host = host
        environment.installationBlocked = blocked
        let session = InstallerSession(environment: environment)
        await session.inspect()
        XCTAssertEqual(session.modelSupported, expected, name)
      }
    }

    func testReinspectResetsDisplayedAndStoredEncryptionChoice() async {
      let environment = MockInstallerEnvironment()
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setEncryptLinuxDisk(false)
      XCTAssertFalse(session.encryptLinuxDisk)
      XCTAssertFalse(environment.storedEncryptLinuxDisk)

      await session.inspect()

      XCTAssertTrue(session.encryptLinuxDisk)
      XCTAssertTrue(environment.storedEncryptLinuxDisk)
    }

    func testInstallReadsEncryptionChoiceFromTheSession() async throws {
      let environment = MockInstallerEnvironment()
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setEncryptLinuxDisk(false)
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()
      await session.submit(try authorization())
      XCTAssertEqual(environment.lastEncryptLinuxDisk, false)
    }

    func testAwaitingRecoveryRendersTheHandoffWarning() async throws {
      let environment = MockInstallerEnvironment()
      var completion = MockInstallerEnvironment.recoveryCompletion
      completion = CompletionDisplay(
        nextAction: completion.nextAction,
        headline: completion.headline,
        subheadline: PlainLanguage.nextActionMessage(
          .enterRecovery, installConf: .notRecorded),
        verified: completion.verified,
        handoff: HandoffDisplay(
          headline: completion.handoff!.headline,
          steps: completion.handoff!.steps,
          warning: PlainLanguage.encryptionChoiceNotRecorded
        )
      )
      environment.executeResults = [.success(completion)]
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()
      await session.submit(try authorization())
      guard case .awaitingRecovery(let handoff) = session.phase else {
        return XCTFail("Expected awaitingRecovery, got \(session.phase)")
      }
      XCTAssertEqual(handoff.warning, PlainLanguage.encryptionChoiceNotRecorded)
    }

    func testRecoveryRetrySubmitStillUsesTheSessionEncryptionChoice() async throws {
      let environment = MockInstallerEnvironment()
      environment.executeResults = [
        .failure(EngineXPCSubmissionError.recoveryAuthorizationFailed),
        .success(MockInstallerEnvironment.recoveryCompletion),
      ]
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setEncryptLinuxDisk(false)
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()
      await session.submit(try authorization())
      session.presentRecoveryRetryCredentials()
      await session.submit(try authorization())
      XCTAssertEqual(environment.lastOperation, .retryRecoveryAuthorization)
      XCTAssertEqual(environment.lastEncryptLinuxDisk, false)
    }

    func testParallelPayloadDownloadAllowsFreshInstallWhileDownloadingWithoutWaiting()
      async throws
    {
      let environment = MockInstallerEnvironment()
      environment.payloadPrefetchRequired = true
      environment.supportsParallelPayloadDownload = true
      let gate = OperationGate()
      environment.prefetchGate = gate
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      await gate.waitUntilEntered()
      XCTAssertNotEqual(session.prefetchState, .verified)
      XCTAssertTrue(session.canStartWithCurrentPrefetch(for: environment.plan))

      session.setAcknowledged(true)
      session.approve()
      XCTAssertTrue(session.canStartInstallation)
      session.presentInstallCredentials()
      await session.submit(try authorization())

      XCTAssertEqual(environment.prefetchWaitCount, 0)
      XCTAssertEqual(environment.executeCount, 1)
      await gate.release()
    }

    func testParallelPayloadDownloadStillBlocksFailedPrefetchAndPreservedReinstall() async throws {
      let environment = MockInstallerEnvironment()
      environment.payloadPrefetchRequired = true
      environment.supportsParallelPayloadDownload = true
      environment.prefetchFailure = true
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      for _ in 0..<20 {
        if case .failed = session.prefetchState { break }
        await Task.yield()
      }
      XCTAssertFalse(session.canStartWithCurrentPrefetch(for: environment.plan))
      XCTAssertFalse(session.canStartWithCurrentPrefetch(for: environment.preservedPlan))
      session.setAcknowledged(true)
      session.approve()
      XCTAssertFalse(session.canStartInstallation)

      let downloadingEnv = MockInstallerEnvironment()
      downloadingEnv.payloadPrefetchRequired = true
      downloadingEnv.supportsParallelPayloadDownload = true
      let gate = OperationGate()
      downloadingEnv.prefetchGate = gate
      let preservedSession = InstallerSession(environment: downloadingEnv)
      await preservedSession.inspect()
      await preservedSession.continueToPlan()
      preservedSession.continueToPlanReview()
      await gate.waitUntilEntered()
      XCTAssertFalse(
        preservedSession.canStartWithCurrentPrefetch(for: downloadingEnv.preservedPlan))
      await gate.release()

      for blockedState in [
        PayloadPrefetchState.waitingForNetwork,
        PayloadPrefetchState.paused(completed: 1024, total: 4096),
      ] {
        let offlineEnv = MockInstallerEnvironment()
        offlineEnv.payloadPrefetchRequired = true
        offlineEnv.supportsParallelPayloadDownload = true
        offlineEnv.initialPrefetchState = blockedState
        let offlineGate = OperationGate()
        offlineEnv.prefetchGate = offlineGate
        let offlineSession = InstallerSession(environment: offlineEnv)
        await offlineSession.inspect()
        await offlineSession.continueToPlan()
        offlineSession.continueToPlanReview()
        await offlineGate.waitUntilEntered()
        XCTAssertEqual(offlineSession.prefetchState, blockedState)
        XCTAssertFalse(offlineSession.canStartWithCurrentPrefetch(for: offlineEnv.plan))
        await offlineGate.release()
      }

      let hotspotEnv = MockInstallerEnvironment()
      hotspotEnv.payloadPrefetchRequired = true
      hotspotEnv.supportsParallelPayloadDownload = true
      hotspotEnv.initialPrefetchState = .downloading(
        completed: 1024, total: 4096, metered: true)
      let hotspotGate = OperationGate()
      hotspotEnv.prefetchGate = hotspotGate
      let hotspotSession = InstallerSession(environment: hotspotEnv)
      await hotspotSession.inspect()
      await hotspotSession.continueToPlan()
      hotspotSession.continueToPlanReview()
      await hotspotGate.waitUntilEntered()
      XCTAssertEqual(
        hotspotSession.prefetchState,
        .downloading(completed: 1024, total: 4096, metered: true))
      XCTAssertFalse(hotspotSession.canApproveMeteredPrefetch)
      XCTAssertTrue(hotspotSession.canStartWithCurrentPrefetch(for: hotspotEnv.plan))
      hotspotSession.setAcknowledged(true)
      hotspotSession.approve()
      XCTAssertTrue(hotspotSession.canStartInstallation)
      await hotspotGate.release()

      let confirmEnv = MockInstallerEnvironment()
      confirmEnv.payloadPrefetchRequired = true
      confirmEnv.supportsParallelPayloadDownload = true
      confirmEnv.initialPrefetchState = .awaitingMeteredConfirmation(total: 4096)
      let confirmGate = OperationGate()
      confirmEnv.prefetchGate = confirmGate
      let confirmSession = InstallerSession(environment: confirmEnv)
      await confirmSession.inspect()
      await confirmSession.continueToPlan()
      confirmSession.continueToPlanReview()
      await confirmGate.waitUntilEntered()
      XCTAssertEqual(confirmSession.prefetchState, .awaitingMeteredConfirmation(total: 4096))
      XCTAssertTrue(confirmSession.canApproveMeteredPrefetch)
      XCTAssertTrue(confirmSession.canStartWithCurrentPrefetch(for: confirmEnv.plan))
      XCTAssertFalse(confirmSession.canStartWithCurrentPrefetch(for: confirmEnv.preservedPlan))
      confirmSession.approveMeteredPrefetch()
      XCTAssertEqual(confirmEnv.prefetchApproveMeteredCount, 1)
      confirmSession.setAcknowledged(true)
      confirmSession.approve()
      XCTAssertTrue(confirmSession.canStartInstallation)
      await confirmGate.release()

      // If a hotspot drops during helper setup, submit() falls back to
      // waitUntilPayloadVerified() after Download now is no longer shown.
      // Submitting the install must approve metered downloads before waiting so
      // the transfer does not stall when the hotspot returns.
      let submitEnv = MockInstallerEnvironment()
      submitEnv.payloadPrefetchRequired = true
      submitEnv.supportsParallelPayloadDownload = true
      submitEnv.initialPrefetchState = .awaitingMeteredConfirmation(total: 4096)
      submitEnv.waitUntilVerifiedBlocksOnGate = false
      let submitGate = OperationGate()
      submitEnv.prefetchGate = submitGate
      let submitSession = InstallerSession(environment: submitEnv)
      await submitSession.inspect()
      await submitSession.continueToPlan()
      submitSession.continueToPlanReview()
      await submitGate.waitUntilEntered()
      submitSession.setAcknowledged(true)
      submitSession.approve()
      XCTAssertTrue(submitSession.canStartInstallation)
      submitSession.presentInstallCredentials()
      submitEnv.onEnsureHelper = {
        submitEnv.emitPrefetchState(.waitingForNetwork)
        try? await Task.sleep(for: .milliseconds(20))
      }
      await submitSession.submit(try authorization())
      XCTAssertEqual(submitEnv.prefetchApproveMeteredCount, 1)
      XCTAssertEqual(submitEnv.prefetchWaitCount, 1)
      XCTAssertTrue(submitEnv.approvedBeforeWait)
      XCTAssertEqual(submitEnv.executeCount, 1)
      await submitGate.release()
    }
  }

  actor OperationGate {
    private var entered = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    var waiterCount: Int { continuations.count }
    func wait() async {
      entered = true
      await withCheckedContinuation { continuations.append($0) }
    }
    func waitUntilEntered() async {
      while !entered { await Task.yield() }
    }
    func release() {
      for continuation in continuations { continuation.resume() }
      continuations.removeAll()
    }
  }

  final class MockInstallerEnvironment: InstallerEnvironment, @unchecked Sendable {
    var statsFacts: InstallStatsFacts?
    private(set) var sentStats = [Data]()
    private(set) var statsChoices = [Bool?]()
    func installStatsFacts() -> InstallStatsFacts? { statsFacts }
    func handOverInstallStatsChoice(_ shares: Bool?) { statsChoices.append(shares) }
    func sendInstallStats(_ body: Data) async { sentStats.append(body) }
    var statsRecord: Data?
    func savedInstallStats() -> Data? { statsRecord }
    func saveInstallStats(_ record: Data?) { statsRecord = record }
    var accountReply: RecoveryAccountReply? = RecoveryAccountReply(
      ticket: "completed-install",
      target: RecoveryAccountTarget(
        volumeName: "Aurora", systemUUID: "11111111-1111-4111-8111-111111111111",
        dataUUID: "22222222-2222-4222-8222-222222222222",
        groupUUID: "33333333-3333-4333-8333-333333333333",
        prebootUUID: "44444444-4444-4444-8444-444444444444"))
    var accountCalls = [String]()
    var hasCompletedInstallation = false
    var handoffFails = false
    var handoffOverride: RecoveryAccountReply?
    var startupDiskOwners = [MachineOwnerAuthorization]()
    func prepareRecoveryHandoff(ticket: String, choosingStartupDisk: MachineOwnerAuthorization?)
      async throws -> RecoveryAccountReply
    {
      accountCalls.append("handoff:\(ticket)")
      if let choosingStartupDisk { startupDiskOwners.append(choosingStartupDisk) }
      if handoffFails { throw AccountSetupFailure("fixture failure") }
      return handoffOverride ?? accountReply!
    }
    /// Thrown by inspection once an installation has run.
    var completedAccountError: (any Error)?
    func inspectRecoveryAccount() async throws -> RecoveryAccountReply? {
      accountCalls.append("inspect")
      if executeCount > 0, let completedAccountError { throw completedAccountError }
      // A fresh mock has no completed target until execution, just like the
      // helper's on-disk discovery. Existing-install fixtures remain resumable.
      guard hasCompletedInstallation || executeCount > 0 || !host.existingInstalls.isEmpty else {
        return nil
      }
      return accountReply
    }
    func prepareRecoveryAccount(ticket: String, username: String, password: Data) async throws
      -> RecoveryAccountReply
    {
      accountCalls.append("prepare:\(ticket):\(username)")
      return accountReply!
    }
    var host = MockInstallerEnvironment.supportedHost
    var plan = MockInstallerEnvironment.samplePlan
    var preservedPlan = MockInstallerEnvironment.samplePreservedPlan
    var helper = HelperDisplay(status: .current)
    var installationBlocked = false
    var engineSupported = true
    var requestShutdownCount = 0
    var shutdownAccepted = false
    var requestRestartCount = 0
    var restartAccepted = false
    var inspectGate: OperationGate?
    var prepareGate: OperationGate?
    var executeGate: OperationGate?
    var savedProgress: (@Sendable (AssetProgressUpdate) -> Void)?
    var savedJournal: (@Sendable (Data) -> Void)?
    var inspectError: (any Error)?
    var prepareError: (any Error)?
    var prepareHandler:
      (
        @Sendable (UInt64?, @escaping @Sendable (AssetProgressUpdate) -> Void) async throws ->
          PlanPreparationDisplay
      )?
    var approveError: (any Error)?
    var executeResults = [Result<CompletionDisplay, any Error>]()
    var journalChunks = [Data]()
    var progressUpdates = [AssetProgressUpdate]()
    var existingInstalls = [ExistingInstallDisplay]()

    private(set) var approveCount = 0
    private(set) var discardCount = 0
    private(set) var executeCount = 0
    /// Each helper setup, as the order of calls relative to execute.
    private(set) var calls = [String]()
    var ensureHelperError: (any Error)?
    private(set) var prepareCount = 0
    private(set) var preservedPrepareCount = 0
    private(set) var lastOperation: InstallOperationKind?
    private(set) var lastEncryptLinuxDisk: Bool?
    private(set) var storedEncryptLinuxDisk = true
    private var approved = false

    var hasApprovedPlan: Bool { approved }
    var helperStatus: HelperDisplay { helper }

    /// One answer per channel check, in order; a gate holds that check open.
    var availabilityAnswers = [[ReleaseChannel: ReleaseChannelAvailability]]()
    var availabilityGates = [OperationGate?]()
    private var availabilityChecks = 0

    func channelAvailability() async -> [ReleaseChannel: ReleaseChannelAvailability] {
      let check = availabilityChecks
      availabilityChecks += 1
      if check < availabilityGates.count { await availabilityGates[check]?.wait() }
      return check < availabilityAnswers.count ? availabilityAnswers[check] : [:]
    }

    var pendingInstallation = false
    var pendingRecoveryRetry = false
    var pendingRecoveryFailure: EngineXPCSubmissionError?
    var pendingInitialFailure: EngineXPCSubmissionError?
    var resumeError: (any Error)?
    var resumeGate: OperationGate?
    var resumeStartedAt: Date?
    var resumePreparationSteps: [String] = []
    var resumeStatusDetails: [String?] = []
    private(set) var resumeCount = 0
    var startOverAvailable = false
    var startOverError: (any Error)?
    private(set) var startOverCount = 0

    var retryAfterFailure = false
    var unfinishedSpace: Range<UInt64>?
    func pendingInstallationOptions() async -> InstallerPendingOptions {
      InstallerPendingOptions(
        retry: retryAfterFailure, startOver: startOverAvailable, unfinishedSpace: unfinishedSpace)
    }
    func startOverPendingInstallation() async throws {
      startOverCount += 1
      if let startOverError { throw startOverError }
      pendingInstallation = false
    }

    func hasPendingInstallation() throws -> Bool { pendingInstallation }
    func resumeInstallation(journal: @escaping @Sendable (Data) -> Void) async throws
      -> InstallerRestorationResult
    {
      try await resumeInstallation(journal: journal, preparation: { _ in }, startedAt: { _ in })
    }
    func resumeInstallation(
      journal: @escaping @Sendable (Data) -> Void,
      preparation: @escaping @Sendable (String) -> Void,
      startedAt: @escaping @Sendable (Date) -> Void,
      statusDetail: @escaping @Sendable (String?) -> Void
    ) async throws -> InstallerRestorationResult {
      for detail in resumeStatusDetails { statusDetail(detail) }
      return try await resumeInstallation(
        journal: journal, preparation: preparation, startedAt: startedAt)
    }
    func resumeInstallation(
      journal: @escaping @Sendable (Data) -> Void,
      preparation: @escaping @Sendable (String) -> Void,
      startedAt: @escaping @Sendable (Date) -> Void
    ) async throws -> InstallerRestorationResult {
      resumeCount += 1
      if let resumeStartedAt { startedAt(resumeStartedAt) }
      for step in resumePreparationSteps { preparation(step) }
      await resumeGate?.wait()
      if let resumeError { throw resumeError }
      if let pendingInitialFailure { return .failedBeforeDiskChanges(pendingInitialFailure) }
      if let pendingRecoveryFailure { return .requiresRecoveryRetry(pendingRecoveryFailure) }
      if pendingRecoveryRetry { return .requiresRecoveryAuthorization }
      return .completed(
        CompletionDisplay(
          nextAction: .verifyInstalledSystem, headline: "Done", subheadline: "Restored",
          verified: [],
          handoff: nil))
    }

    func inspect() async throws -> HostDisplay {
      await inspectGate?.wait()
      approved = false
      if let inspectError {
        throw inspectError
      }
      return host
    }

    var lastAuroraBytes: UInt64?
    var payloadPrefetchRequired = false
    var supportsParallelPayloadDownload = false
    var prefetchGate: OperationGate?
    private(set) var prefetchStartCount = 0
    private(set) var prefetchCancelCount = 0
    /// The live environment begins the download inside preparation, so a
    /// cancel after this count stops a download the preparation started.
    private(set) var cancelsBeforePrepare = 0
    var prefetchFailure = false
    var initialPrefetchState: PayloadPrefetchState = .idle
    var payloadPrefetchState: PayloadPrefetchState = .idle

    func preparePlan(
      auroraBytes: UInt64?,
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay {
      savedProgress = progress
      if let prepareHandler {
        prepareCount += 1
        lastAuroraBytes = auroraBytes
        approved = false
        return try await prepareHandler(auroraBytes, progress)
      }
      await prepareGate?.wait()
      prepareCount += 1
      cancelsBeforePrepare = prefetchCancelCount
      lastAuroraBytes = auroraBytes
      approved = false
      for update in progressUpdates {
        progress(update)
        await Task.yield()
      }
      if let prepareError {
        throw prepareError
      }
      if !existingInstalls.isEmpty {
        return .existingInstallChoice(existingInstalls)
      }
      return .plan(plan)
    }

    func preparePreservedReinstallPlan(
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay {
      savedProgress = progress
      preservedPrepareCount += 1
      approved = false
      return .plan(preservedPlan)
    }

    /// Each targeted request, in order.
    private(set) var targets = [InstallerPlanTarget]()
    private(set) var preservedSources = [String]()

    func preparePlan(
      auroraBytes: UInt64?, target: InstallerPlanTarget,
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay {
      targets.append(target)
      return try await preparePlan(auroraBytes: auroraBytes, progress: progress)
    }

    func preparePreservedReinstallPlan(
      sourceIdentifier: String,
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay {
      preservedSources.append(sourceIdentifier)
      return try await preparePreservedReinstallPlan(progress: progress)
    }

    func approve() throws {
      if let approveError {
        throw approveError
      }
      approveCount += 1
      approved = true
    }

    func discardApproval() {
      discardCount += 1
      approved = false
    }

    func refreshHelperStatus() -> HelperDisplay { helper }

    /// What the helper itself reports; nil reports the registration status.
    var probedHelper: HelperDisplay?

    func probeHelperStatus() async -> HelperDisplay { probedHelper ?? helper }

    var onEnsureHelper: (@Sendable () async -> Void)?

    func ensureHelper(
      _ authorization: MachineOwnerAuthorization, reenablingSwitchedOff: Bool
    ) async throws {
      calls.append(
        "ensureHelper:\(authorization.username)" + (reenablingSwitchedOff ? ":reenable" : ""))
      if let ensureHelperError {
        self.ensureHelperError = nil
        throw ensureHelperError
      }
      await onEnsureHelper?()
    }

    func requestShutdown() -> Bool {
      requestShutdownCount += 1
      return shutdownAccepted
    }

    func requestRestart() -> Bool {
      requestRestartCount += 1
      return restartAccepted
    }

    func setEncryptLinuxDisk(_ encrypt: Bool) {
      storedEncryptLinuxDisk = encrypt
    }

    private var prefetchProgress: (@Sendable (PayloadPrefetchState) -> Void)?

    func emitPrefetchState(_ state: PayloadPrefetchState) {
      payloadPrefetchState = state
      prefetchProgress?(state)
    }

    func prefetchPayload(
      progress: @escaping @Sendable (PayloadPrefetchState) -> Void
    ) async throws {
      prefetchStartCount += 1
      prefetchProgress = progress
      progress(initialPrefetchState)
      let fails = prefetchFailure
      await prefetchGate?.wait()
      if fails { throw PayloadPrefetchError.failed("retry") }
      payloadPrefetchState = .verified
      progress(.verified)
    }

    var waitUntilVerifiedBlocksOnGate = true
    private(set) var prefetchWaitCount = 0
    private(set) var approvedBeforeWait = false
    func waitUntilPayloadVerified() async throws {
      prefetchWaitCount += 1
      approvedBeforeWait = prefetchApproveMeteredCount > 0
      if waitUntilVerifiedBlocksOnGate {
        await prefetchGate?.wait()
      }
    }

    func cancelPayloadPrefetch() {
      prefetchCancelCount += 1
    }

    private(set) var prefetchRestartCount = 0
    func restartPayloadPrefetch() {
      prefetchRestartCount += 1
    }

    private(set) var prefetchApproveMeteredCount = 0
    func approveMeteredPayloadPrefetch() {
      prefetchApproveMeteredCount += 1
    }

    var preparationSteps: [String] = []
    var statusDetails: [String?] = []
    func execute(
      operation: InstallOperationKind,
      authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      journal: @escaping @Sendable (Data) -> Void,
      preparation: @escaping @Sendable (String) -> Void,
      statusDetail: @escaping @Sendable (String?) -> Void
    ) async throws -> CompletionDisplay {
      for step in preparationSteps { preparation(step) }
      for detail in statusDetails { statusDetail(detail) }
      return try await execute(
        operation: operation, authorization: authorization, encryptLinuxDisk: encryptLinuxDisk,
        journal: journal)
    }

    func execute(
      operation: InstallOperationKind,
      authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      journal: @escaping @Sendable (Data) -> Void,
      preparation: @escaping @Sendable (String) -> Void
    ) async throws -> CompletionDisplay {
      try await execute(
        operation: operation, authorization: authorization, encryptLinuxDisk: encryptLinuxDisk,
        journal: journal, preparation: preparation, statusDetail: { _ in })
    }

    func execute(
      operation: InstallOperationKind,
      authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      journal: @escaping @Sendable (Data) -> Void
    ) async throws -> CompletionDisplay {
      executeCount += 1
      calls.append("execute")
      lastEncryptLinuxDisk = encryptLinuxDisk
      savedJournal = journal
      await executeGate?.wait()
      lastOperation = operation
      for chunk in journalChunks {
        journal(chunk)
        await Task.yield()
      }
      // Give the session's main-actor hops a chance to land.
      try? await Task.sleep(for: .milliseconds(20))
      if executeResults.isEmpty {
        return Self.recoveryCompletion
      }
      return try executeResults.removeFirst().get()
    }

    static let supportedHost = HostDisplay(
      chipAndSpace: "Apple M1 Pro · 464 GB free",
      supported: true
    )

    static let blockedHost = HostDisplay(
      chipAndSpace: "Apple M4 · apple,j614s",
      supported: false
    )

    static let samplePlan = PlanDisplay(
      diskTotalBytes: 994_662_584_320,
      auroraBytes: 137_438_953_472,
      bindingDigest: "sha256:" + String(repeating: "b", count: 64)
    )

    static let samplePreservedPlan = PlanDisplay(
      diskTotalBytes: 994_662_584_320,
      auroraBytes: 137_438_953_472,
      bindingDigest: "sha256:" + String(repeating: "c", count: 64),
      isResizable: false,
      allocationSource: .preservedInstall
    )

    static let recoveryCompletion = CompletionDisplay(
      nextAction: .enterRecovery,
      headline: PlainLanguage.recoveryHeadline,
      subheadline: PlainLanguage.nextActionMessage(.enterRecovery),
      verified: PlainLanguage.doneVerifiedRows,
      handoff: HandoffDisplay(
        headline: PlainLanguage.recoveryHeadline,
        steps: PlainLanguage.recoverySteps(for: [
          "enterOneTrueRecovery", "authenticateMachineOwner",
        ])
      )
    )
  }
#endif
