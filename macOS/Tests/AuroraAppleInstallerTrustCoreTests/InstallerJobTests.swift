#if os(macOS)
  import Darwin
  import Foundation
  import XCTest
  @testable import AuroraAppleInstallerTrustCore

  final class InstallerJobTests: XCTestCase {
    func testChangedOrUncertainDiskFailuresRetainInputsAndVerifiedHandoffCanRetryAfterRestart()
      throws
    {
      for unchanged in [false, true] {
        for eligible in [false, true] {
          let root = try workspace()
          let jobs = InstallerJobRegistry(
            workingDirectory: root, work: HelperWorkState(),
            retryEligibility: { _ in eligible })
          let request = try request()
          XCTAssertTrue(try jobs.begin(request, initiatingUID: 501))
          let packageURL = root.appendingPathComponent(
            "imported-handoff-" + UUID().uuidString.lowercased())
          try FileManager.default.createDirectory(
            at: packageURL, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
          let package = ImportedEngineHandoffPackage(
            packageURL: packageURL, manifestURL: packageURL,
            requestURL: packageURL, identityURL: packageURL,
            metadataURL: packageURL,
            payloadURL: packageURL, bindingDigest: request.ticket.bindingDigest,
            planDigest: String(repeating: "a", count: 64), deviceIdentifier: "apple,j314s",
            storeIdentifier: "disk0")
          try jobs.admitted(request.ticket.identifier, package: package)
          let failure = NativeInstallerExecutionError.engineFailed(
            EngineFailureReport(
              notice: EngineFailureNotice(
                reason: .recoveryPreparation, exitStatus: 1,
                diskUnchanged: unchanged, summary: "Handoff did not complete"),
              redactedStandardErrorTail: ""))
          let cleanup = jobs.finish(request.ticket.identifier, result: .failure(failure))
          // Only a job that can still be retried keeps its imported package.
          XCTAssertEqual(cleanup?.path, unchanged || !eligible ? packageURL.path : nil)
          let restarted = InstallerJobRegistry(
            workingDirectory: root, work: HelperWorkState(),
            retryEligibility: { _ in eligible })
          let snapshot = try restarted.status(
            InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0),
            initiatingUID: 501)
          XCTAssertEqual(snapshot.recoveryRetryAvailable, !unchanged && eligible)
          if !unchanged && eligible {
            XCTAssertTrue(
              try restarted.beginRecoveryRetry(
                InstallerJobRecoveryRequest(ticket: request.ticket, attempt: UUID()),
                initiatingUID: 501))
            XCTAssertEqual(
              try restarted.recoveryContext(request.ticket.identifier).packageName,
              packageURL.lastPathComponent)
          }
        }
      }
    }
    func testStartUpRemovesImportsThatNoJobCanUse() throws {
      final class Eligibility: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = true
        var value: Bool {
          get { lock.withLock { stored } }
          set { lock.withLock { stored = newValue } }
        }
      }
      let root = try workspace()
      let eligibility = Eligibility()
      let jobs = InstallerJobRegistry(
        workingDirectory: root, work: HelperWorkState(),
        retryEligibility: { _ in eligibility.value })
      func imported() throws -> URL {
        let url = root.appendingPathComponent(
          "imported-handoff-" + UUID().uuidString.lowercased())
        try FileManager.default.createDirectory(
          at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data("payload".utf8).write(to: url.appendingPathComponent("payload.zip"))
        return url
      }
      let request = try request()
      XCTAssertTrue(try jobs.begin(request, initiatingUID: 501))
      let retained = try imported()
      try jobs.admitted(
        request.ticket.identifier,
        package: ImportedEngineHandoffPackage(
          packageURL: retained, manifestURL: retained, requestURL: retained,
          identityURL: retained, metadataURL: retained,
          payloadURL: retained, bindingDigest: request.ticket.bindingDigest,
          planDigest: String(repeating: "a", count: 64), deviceIdentifier: "apple,j314s",
          storeIdentifier: "disk0"))
      let failure = NativeInstallerExecutionError.engineFailed(
        EngineFailureReport(
          notice: EngineFailureNotice(
            reason: .recoveryPreparation, exitStatus: 1, diskUnchanged: false,
            summary: "Handoff did not complete"),
          redactedStandardErrorTail: ""))
      XCTAssertNil(jobs.finish(request.ticket.identifier, result: .failure(failure)))
      let orphan = try imported()
      let unrelated = root.appendingPathComponent("native-stub-cache-plan")
      try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
      let status = InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0)

      jobs.removeUnusedPackages()
      XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path), "No job names it")
      XCTAssertTrue(FileManager.default.fileExists(atPath: retained.path), "A retry can use it")
      XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
      XCTAssertTrue(try jobs.status(status, initiatingUID: 501).recoveryRetryAvailable)

      // Once no retry can use it, for example after a later attempt changed
      // the disk, the next start removes it too.
      eligibility.value = false
      let restarted = InstallerJobRegistry(
        workingDirectory: root, work: HelperWorkState(),
        retryEligibility: { _ in eligibility.value })
      restarted.removeUnusedPackages()
      XCTAssertFalse(FileManager.default.fileExists(atPath: retained.path))
      XCTAssertFalse(try restarted.status(status, initiatingUID: 501).recoveryRetryAvailable)
      XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }

    func testOnlyAFinishedFailedResetCanBeSetAsideAndItsRecordIsKept() throws {
      for eligible in [false, true] {
        let root = try workspace()
        let jobs = InstallerJobRegistry(
          workingDirectory: root, work: HelperWorkState(), retryEligibility: { _ in true },
          abandonEligibility: { _ in eligible })
        let request = try request()
        let abandon = InstallerJobAbandonRequest(ticket: request.ticket)
        let status = InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0)
        XCTAssertTrue(try jobs.begin(request, initiatingUID: 501))
        XCTAssertThrowsError(try jobs.abandon(abandon, initiatingUID: 501)) {
          XCTAssertEqual($0 as? InstallerJobError, .invalidRequest)
        }
        let packageURL = root.appendingPathComponent(
          "imported-handoff-" + UUID().uuidString.lowercased())
        try FileManager.default.createDirectory(
          at: packageURL, withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700])
        let package = ImportedEngineHandoffPackage(
          packageURL: packageURL, manifestURL: packageURL,
          requestURL: packageURL, identityURL: packageURL,
          metadataURL: packageURL,
          payloadURL: packageURL, bindingDigest: request.ticket.bindingDigest,
          planDigest: String(repeating: "a", count: 64), deviceIdentifier: "apple,j700",
          storeIdentifier: "disk0", installationIntent: .reinstall)
        try jobs.admitted(request.ticket.identifier, package: package)
        // A running job is never set aside.
        XCTAssertThrowsError(try jobs.abandon(abandon, initiatingUID: 501)) {
          XCTAssertEqual($0 as? InstallerJobError, .invalidRequest)
        }
        XCTAssertEqual(try jobs.status(status, initiatingUID: 501).startOverAvailable, false)
        let failure = NativeInstallerExecutionError.engineFailed(
          EngineFailureReport(
            notice: EngineFailureNotice(
              reason: .unclassified, exitStatus: 1, diskUnchanged: false,
              summary: "The preserved installation did not complete."),
            redactedStandardErrorTail: ""))
        XCTAssertNil(jobs.finish(request.ticket.identifier, result: .failure(failure)))
        XCTAssertEqual(try jobs.status(status, initiatingUID: 501).startOverAvailable, eligible)
        XCTAssertThrowsError(try jobs.abandon(abandon, initiatingUID: 502)) {
          XCTAssertEqual($0 as? InstallerJobError, .identityMismatch)
        }
        let name = request.ticket.identifier.uuidString.lowercased() + ".json"
        let record = root.appendingPathComponent("installation-jobs").appendingPathComponent(name)
        guard eligible else {
          // A held or unverified reset stays exactly as it was, still resumable.
          XCTAssertThrowsError(try jobs.abandon(abandon, initiatingUID: 501)) {
            XCTAssertEqual($0 as? InstallerJobError, .invalidRequest)
          }
          XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))
          XCTAssertTrue(FileManager.default.fileExists(atPath: packageURL.path))
          XCTAssertTrue(try jobs.status(status, initiatingUID: 501).recoveryRetryAvailable)
          continue
        }
        XCTAssertEqual(try jobs.abandon(abandon, initiatingUID: 501)?.path, packageURL.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
        let kept = try XCTUnwrap(
          JSONSerialization.jsonObject(
            with: Data(
              contentsOf: root.appendingPathComponent("abandoned-installation-jobs")
                .appendingPathComponent(name))) as? [String: Any])
        XCTAssertEqual(kept["phase"] as? String, "failed")
        XCTAssertNotNil(kept["failure"])
        XCTAssertNotNil(kept["abandonedAt"])
        XCTAssertThrowsError(try jobs.status(status, initiatingUID: 501)) {
          XCTAssertEqual($0 as? InstallerJobError, .unavailable)
        }
        XCTAssertThrowsError(try jobs.abandon(abandon, initiatingUID: 501)) {
          XCTAssertEqual($0 as? InstallerJobError, .unavailable)
        }
        let restarted = InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
        XCTAssertThrowsError(try restarted.status(status, initiatingUID: 501))
        XCTAssertTrue(try restarted.begin(try self.request(), initiatingUID: 501))
      }
    }

    func testAnInterruptedJobIsNeverSetAsideButAnUnadmittedFailureIs() throws {
      let root = try workspace()
      let request = try request()
      let abandon = InstallerJobAbandonRequest(ticket: request.ticket)
      let first = InstallerJobRegistry(
        workingDirectory: root, work: HelperWorkState(), abandonEligibility: { _ in true })
      XCTAssertTrue(try first.begin(request, initiatingUID: 501))
      // The helper stopped before the job finished; a child may still run.
      let restarted = InstallerJobRegistry(
        workingDirectory: root, work: HelperWorkState(), abandonEligibility: { _ in true })
      let snapshot = try restarted.status(
        InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0), initiatingUID: 501)
      XCTAssertEqual(snapshot.phase, .interrupted)
      XCTAssertEqual(snapshot.startOverAvailable, false)
      XCTAssertThrowsError(try restarted.abandon(abandon, initiatingUID: 501)) {
        XCTAssertEqual($0 as? InstallerJobError, .invalidRequest)
      }

      // A job that failed before the helper admitted it never reached the disk.
      let jobs = InstallerJobRegistry(
        workingDirectory: try workspace(), work: HelperWorkState(),
        abandonEligibility: { _ in false })
      let unadmitted = try self.request()
      XCTAssertTrue(try jobs.begin(unadmitted, initiatingUID: 501))
      jobs.finish(unadmitted.ticket.identifier, result: .failure(InstallerJobError.unsafeState))
      XCTAssertNil(
        try jobs.abandon(InstallerJobAbandonRequest(ticket: unadmitted.ticket), initiatingUID: 501))
    }

    func testPriorBootInterruptedJobDoesNotDeadlockHelperWorkStateAndCanBeAbandoned() throws {
      let root = try workspace()
      let request = try request()
      let first = InstallerJobRegistry(
        workingDirectory: root, work: HelperWorkState(),
        currentBootSessionUUID: { "boot-session-1" })
      XCTAssertTrue(try first.begin(request, initiatingUID: 501))
      let packageURL = root.appendingPathComponent(
        "imported-handoff-" + UUID().uuidString.lowercased())
      try FileManager.default.createDirectory(
        at: packageURL, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      let package = ImportedEngineHandoffPackage(
        packageURL: packageURL, manifestURL: packageURL, requestURL: packageURL,
        identityURL: packageURL, metadataURL: packageURL, payloadURL: packageURL,
        bindingDigest: request.ticket.bindingDigest,
        planDigest: String(repeating: "a", count: 64),
        deviceIdentifier: "apple,j314s", storeIdentifier: "disk0")
      try first.admitted(request.ticket.identifier, package: package)

      // After a reboot, the interrupted record stays visible for audit but
      // never locks HelperWorkState.
      let work = HelperWorkState()
      let restarted = InstallerJobRegistry(
        workingDirectory: root, work: work, abandonEligibility: { _ in false },
        currentBootSessionUUID: { "boot-session-2" })
      XCTAssertTrue(work.isIdle)
      XCTAssertTrue(work.beginReplacement(token: "replacement"))
      work.cancelReplacement(token: "replacement")

      let status = InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0)
      let snapshot = try restarted.status(status, initiatingUID: 501)
      XCTAssertEqual(snapshot.phase, .interrupted)
      XCTAssertEqual(snapshot.startOverAvailable, true)

      // Abandoning a prior-boot interrupted record must not release an
      // unrelated HelperWorkState hold.
      try work.beginJob()
      XCTAssertEqual(
        try restarted.abandon(
          InstallerJobAbandonRequest(ticket: request.ticket), initiatingUID: 501)?.path,
        packageURL.path)
      XCTAssertFalse(work.isIdle, "unrelated work hold must stay intact")
      work.endJob()

      // Once abandoned, a new installation job starts cleanly.
      XCTAssertTrue(try restarted.begin(try self.request(), initiatingUID: 501))
    }

    func testLegacyInterruptedRecordFallsBackToBootTimeAndFailsClosedWithoutBootInfo() throws {
      let root = try workspace()
      let request = try request()
      let first = InstallerJobRegistry(
        workingDirectory: root, work: HelperWorkState(),
        currentBootSessionUUID: { nil })
      XCTAssertTrue(try first.begin(request, initiatingUID: 501))

      // Verify the saved record has no bootSessionUUID (legacy format: 1).
      let recordURL = root.appendingPathComponent("installation-jobs")
        .appendingPathComponent(request.ticket.identifier.uuidString.lowercased() + ".json")
      let saved = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: recordURL)) as? [String: Any])
      XCTAssertNil(saved["bootSessionUUID"])

      // Without boot session UUID or boot time, fail closed as same-boot.
      let unknownBootWork = HelperWorkState()
      let unknownBoot = InstallerJobRegistry(
        workingDirectory: root, work: unknownBootWork,
        currentBootSessionUUID: { nil }, currentBootTime: { nil })
      XCTAssertFalse(unknownBootWork.isIdle)
      XCTAssertEqual(
        try unknownBoot.status(
          InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0), initiatingUID: 501
        ).startOverAvailable, false)

      // Created after boot time -> same boot -> holds work.
      let sameBootWork = HelperWorkState()
      let sameBoot = InstallerJobRegistry(
        workingDirectory: root, work: sameBootWork,
        currentBootSessionUUID: { "boot-session-2" },
        currentBootTime: { Date().addingTimeInterval(-3600) })
      XCTAssertFalse(sameBootWork.isIdle)
      XCTAssertEqual(
        try sameBoot.status(
          InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0), initiatingUID: 501
        ).startOverAvailable, false)

      // Created before boot time -> prior boot -> idle work and abandonable.
      let priorBootWork = HelperWorkState()
      let priorBoot = InstallerJobRegistry(
        workingDirectory: root, work: priorBootWork,
        currentBootSessionUUID: { "boot-session-2" },
        currentBootTime: { Date().addingTimeInterval(60) })
      XCTAssertTrue(priorBootWork.isIdle)
      XCTAssertEqual(
        try priorBoot.status(
          InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0), initiatingUID: 501
        ).startOverAvailable, true)
      XCTAssertNil(
        try priorBoot.abandon(
          InstallerJobAbandonRequest(ticket: request.ticket), initiatingUID: 501))
    }

    func testSameBootInterruptedJobHoldsWorkUntilUnlockedAbandonReleasesIt() throws {
      let root = try workspace()
      let request = try request()
      let first = InstallerJobRegistry(
        workingDirectory: root, work: HelperWorkState(),
        currentBootSessionUUID: { "boot-session-1" })
      XCTAssertTrue(try first.begin(request, initiatingUID: 501))
      let packageURL = root.appendingPathComponent(
        "imported-handoff-" + UUID().uuidString.lowercased())
      try FileManager.default.createDirectory(
        at: packageURL, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      let package = ImportedEngineHandoffPackage(
        packageURL: packageURL, manifestURL: packageURL, requestURL: packageURL,
        identityURL: packageURL, metadataURL: packageURL, payloadURL: packageURL,
        bindingDigest: request.ticket.bindingDigest,
        planDigest: String(repeating: "a", count: 64),
        deviceIdentifier: "apple,j314s", storeIdentifier: "disk0")
      try first.admitted(request.ticket.identifier, package: package)

      final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false
        var value: Bool {
          get { lock.withLock { stored } }
          set { lock.withLock { stored = newValue } }
        }
      }
      let unlocked = Flag()
      let work = HelperWorkState()
      let restarted = InstallerJobRegistry(
        workingDirectory: root, work: work,
        abandonEligibility: { _ in unlocked.value },
        currentBootSessionUUID: { "boot-session-1" })
      let status = InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0)
      let abandon = InstallerJobAbandonRequest(ticket: request.ticket)

      // Same-boot interrupted job conservatively holds work while journal is locked.
      XCTAssertFalse(work.isIdle)
      XCTAssertFalse(work.beginReplacement(token: "replacement"))
      XCTAssertEqual(try restarted.status(status, initiatingUID: 501).startOverAvailable, false)
      XCTAssertThrowsError(try restarted.abandon(abandon, initiatingUID: 501)) {
        XCTAssertEqual($0 as? InstallerJobError, .invalidRequest)
      }
      XCTAssertFalse(work.isIdle)

      // Once flock confirms no live writer, abandon succeeds and releases work cleanly.
      unlocked.value = true
      XCTAssertEqual(try restarted.status(status, initiatingUID: 501).startOverAvailable, true)
      XCTAssertEqual(try restarted.abandon(abandon, initiatingUID: 501)?.path, packageURL.path)
      XCTAssertTrue(work.isIdle)
      XCTAssertTrue(work.beginReplacement(token: "replacement"))
      work.cancelReplacement(token: "replacement")
      XCTAssertTrue(try restarted.begin(try self.request(), initiatingUID: 501))
    }

    func testPriorBootInterruptedRecoveryRetryAcquiresAndReleasesHelperWorkState() throws {
      let root = try workspace()
      let request = try request()
      let first = InstallerJobRegistry(
        workingDirectory: root, work: HelperWorkState(),
        currentBootSessionUUID: { "boot-session-1" })
      XCTAssertTrue(try first.begin(request, initiatingUID: 501))
      let packageURL = root.appendingPathComponent(
        "imported-handoff-" + UUID().uuidString.lowercased())
      try FileManager.default.createDirectory(
        at: packageURL, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      let package = ImportedEngineHandoffPackage(
        packageURL: packageURL, manifestURL: packageURL, requestURL: packageURL,
        identityURL: packageURL, metadataURL: packageURL, payloadURL: packageURL,
        bindingDigest: request.ticket.bindingDigest,
        planDigest: String(repeating: "a", count: 64),
        deviceIdentifier: "apple,j314s", storeIdentifier: "disk0")
      try first.admitted(request.ticket.identifier, package: package)

      let work = HelperWorkState()
      let restarted = InstallerJobRegistry(
        workingDirectory: root, work: work, retryEligibility: { _ in true },
        interruptedRetryEligibility: { _ in true },
        currentBootSessionUUID: { "boot-session-2" })
      XCTAssertTrue(work.isIdle)
      let retry = InstallerJobRecoveryRequest(ticket: request.ticket, attempt: UUID())
      XCTAssertTrue(try restarted.beginRecoveryRetry(retry, initiatingUID: 501))
      XCTAssertFalse(work.isIdle, "active retry must acquire work")
      XCTAssertFalse(work.beginReplacement(token: "replacement"))
      _ = restarted.finish(
        request.ticket.identifier, result: .success((Data("done\n".utf8), .recorded)))
      XCTAssertTrue(work.isIdle)
    }

    private func workspace() throws -> URL {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      addTeardownBlock { try? FileManager.default.removeItem(at: url) }
      return url
    }

    private func request(bootMode: BootMode = .dualBoot) throws -> InstallerJobStartRequest {
      InstallerJobStartRequest(
        ticket: try InstallerJobTicket(
          bindingDigest: "sha256:" + String(repeating: "a", count: 64),
          selection: AuroraInstallationSelection(distribution: .fedora, desktop: .gnome)),
        operation: "install",
        installConf: try InstallConf(encrypt: true, lane: "stable", bootMode: bootMode)
          .serializedData)
    }

    func testOnlyAnInitialTerminalFailureWithNoDiskChangesCanReleaseItsHint() throws {
      let request = try request()
      for phase in [InstallerJobPhase.failed, .interrupted, .running] {
        for attempt in [nil, UUID()] as [UUID?] {
          for unchanged in [false, true] {
            let notice = EngineFailureNotice(
              reason: .firmwarePreparation, exitStatus: 1,
              diskUnchanged: unchanged, summary: "Preparation failed")
            let failure = InstallerJobFailure(
              error: NativeInstallerExecutionError.engineFailed(
                EngineFailureReport(notice: notice, redactedStandardErrorTail: "")))
            let snapshot = InstallerJobSnapshot(
              identifier: request.ticket.identifier,
              bindingDigest: request.ticket.bindingDigest, selection: request.ticket.selection,
              phase: phase, plan: nil, transcript: nil, installConf: nil, failure: failure,
              journal: Data(), journalOffset: 0, recoveryAttempt: attempt,
              recoveryRetryAvailable: false, startOverAvailable: nil)
            XCTAssertEqual(
              snapshot.initialFailureWithoutDiskChanges != nil,
              phase == .failed && attempt == nil && unchanged)
          }
        }
      }
    }

    func testClearingATerminalHintCannotClearAnotherJob() throws {
      let store = PendingInstallerJobStore(directory: try workspace())
      let first = PendingInstallerJob(
        ticket: try request().ticket,
        helperMachServiceName: InstallerProductIdentity.helperMachServiceName,
        helperCodeSigningRequirement: "identifier \"\(InstallerProductIdentity.helperIdentifier)\"")
      let other = PendingInstallerJob(
        ticket: try request().ticket,
        helperMachServiceName: first.helperMachServiceName,
        helperCodeSigningRequirement: first.helperCodeSigningRequirement)
      try store.save(first)
      XCTAssertThrowsError(try store.clear(ifMatching: other))
      XCTAssertEqual(try store.load(), first)
      try store.clear(ifMatching: first)
      XCTAssertNil(try store.load())
    }

    func testTheStatisticsRecordIsKeptBesideTheHintAndDeletedOnRequest() throws {
      let store = PendingInstallerJobStore(directory: try workspace())
      XCTAssertNil(try store.loadInstallStats())
      XCTAssertNoThrow(try store.saveInstallStats(nil))
      try store.saveInstallStats(Data("first".utf8))
      try store.saveInstallStats(Data("second".utf8))
      XCTAssertEqual(try store.loadInstallStats(), Data("second".utf8))
      XCTAssertNil(try store.load())
      try store.saveInstallStats(nil)
      XCTAssertNil(try store.loadInstallStats())
    }

    func testExactDuplicateObservesOnceWhileChangedOptionsAndOtherUIDAreRejected() throws {
      let root = try workspace()
      let work = HelperWorkState()
      let jobs = InstallerJobRegistry(workingDirectory: root, work: work)
      let request = try request()
      XCTAssertTrue(try jobs.begin(request, initiatingUID: 501))
      XCTAssertFalse(try jobs.begin(request, initiatingUID: 501))
      XCTAssertFalse(work.beginReplacement(token: "replacement"))
      XCTAssertThrowsError(try jobs.begin(request, initiatingUID: 502)) {
        XCTAssertEqual($0 as? InstallerJobError, .identityMismatch)
      }
      let changed = InstallerJobStartRequest(
        ticket: request.ticket, operation: request.operation,
        installConf: try InstallConf(encrypt: false, lane: "stable").serializedData)
      XCTAssertThrowsError(try jobs.begin(changed, initiatingUID: 501)) {
        XCTAssertEqual($0 as? InstallerJobError, .identityMismatch)
      }
      jobs.finish(request.ticket.identifier, result: .failure(InstallerJobError.interrupted))
      XCTAssertTrue(work.beginReplacement(token: "replacement"))
    }

    func testWrongObservationTokenCannotReadAnotherJobAndRootRecordNeverStoresTheToken() throws {
      let root = try workspace()
      let jobs = InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
      let request = try request()
      XCTAssertTrue(try jobs.begin(request, initiatingUID: 501))
      var fields = try XCTUnwrap(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(request.ticket)) as? [String: Any])
      fields["observationToken"] = String(repeating: "b", count: 64)
      let wrong = try JSONDecoder().decode(
        InstallerJobTicket.self, from: JSONSerialization.data(withJSONObject: fields))
      XCTAssertThrowsError(
        try jobs.status(
          InstallerJobStatusRequest(ticket: wrong, journalOffset: 0), initiatingUID: 501))
      let saved = root.appendingPathComponent("installation-jobs")
        .appendingPathComponent(request.ticket.identifier.uuidString.lowercased() + ".json")
      let text = try String(contentsOf: saved, encoding: .utf8)
      XCTAssertFalse(text.contains(request.ticket.observationToken))
      XCTAssertTrue(text.contains(request.ticket.tokenDigest))
    }

    func testHelperRestartReportsInterruptedAndNeverStartsTheOldJobAgain() throws {
      let root = try workspace()
      let first = InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
      let request = try request()
      XCTAssertTrue(try first.begin(request, initiatingUID: 501))
      let replacementGate = HelperWorkState()
      let restarted = InstallerJobRegistry(workingDirectory: root, work: replacementGate)
      let snapshot = try restarted.status(
        InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0), initiatingUID: 501)
      XCTAssertEqual(snapshot.phase, .interrupted)
      XCTAssertNil(snapshot.transcript)
      XCTAssertThrowsError(try snapshot.requireResult()) {
        XCTAssertEqual($0 as? InstallerJobError, .interrupted)
      }
      XCTAssertFalse(try restarted.begin(request, initiatingUID: 501))
      XCTAssertFalse(replacementGate.beginReplacement(token: "replacement"))
      XCTAssertThrowsError(try restarted.begin(try self.request(), initiatingUID: 501)) {
        XCTAssertEqual($0 as? InstallerJobError, .interrupted)
      }
    }

    /// An earlier version installed Omarchy; this one may only link to it.
    func testAHiddenDistributionsSavedJobIsObservedButNoneCanStart() throws {
      let omarchy = AuroraInstallationSelection(distribution: .omarchy)
      let offered = AuroraDistribution.installable.contains(.omarchy)
      let ticket = try InstallerJobTicket(
        bindingDigest: "sha256:" + String(repeating: "a", count: 64), selection: omarchy)
      let start = InstallerJobStartRequest(
        ticket: ticket, operation: "install",
        installConf: try InstallConf(encrypt: true, lane: "stable", bootMode: .dualBoot)
          .serializedData)
      let root = try workspace()
      if offered {
        let jobs = InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
        XCTAssertTrue(try jobs.begin(start, initiatingUID: 501))
        return
      }
      XCTAssertThrowsError(
        try InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
          .begin(start, initiatingUID: 501)
      ) { XCTAssertEqual($0 as? InstallerJobError, .invalidRequest) }

      // The record an earlier version left, with this selection.
      let saved = try request()
      XCTAssertTrue(
        try InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
          .begin(saved, initiatingUID: 501))
      func asOmarchy(_ data: Data) throws -> Data {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["selection"] = ["distribution": "omarchy", "desktop": "hyprland"]
        return try JSONSerialization.data(withJSONObject: object)
      }
      let file = root.appendingPathComponent("installation-jobs")
        .appendingPathComponent(saved.ticket.identifier.uuidString.lowercased() + ".json")
      let handle = try FileHandle(forUpdating: file)
      let record = try asOmarchy(XCTUnwrap(handle.readToEnd()))
      try handle.truncate(atOffset: 0)
      try handle.write(contentsOf: record)
      try handle.close()
      let old = try JSONDecoder().decode(
        InstallerJobTicket.self, from: asOmarchy(JSONEncoder().encode(saved.ticket)))
      let status = try InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
        .status(InstallerJobStatusRequest(ticket: old, journalOffset: 0), initiatingUID: 501)
      XCTAssertEqual(status.phase, .interrupted)
      XCTAssertEqual(status.selection, omarchy)
    }

    func testOnlyVerifiedInterruptedRecoveryCanReuseItsExistingWorkHold() throws {
      for eligible in [false, true] {
        let root = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
        let request = try self.request()
        XCTAssertTrue(try first.begin(request, initiatingUID: 501))
        let packageURL = root.appendingPathComponent(
          "imported-handoff-" + UUID().uuidString.lowercased())
        try FileManager.default.createDirectory(
          at: packageURL, withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700])
        let package = ImportedEngineHandoffPackage(
          packageURL: packageURL, manifestURL: packageURL,
          requestURL: packageURL, identityURL: packageURL,
          metadataURL: packageURL, payloadURL: packageURL,
          bindingDigest: request.ticket.bindingDigest,
          planDigest: String(repeating: "a", count: 64),
          deviceIdentifier: "apple,j314s", storeIdentifier: "disk0")
        try first.admitted(request.ticket.identifier, package: package)
        let work = HelperWorkState()
        let restored = InstallerJobRegistry(
          workingDirectory: root, work: work, retryEligibility: { _ in true },
          interruptedRetryEligibility: { _ in eligible })
        let status = try restored.status(
          InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0), initiatingUID: 501)
        XCTAssertEqual(status.phase, .interrupted)
        XCTAssertEqual(status.recoveryRetryAvailable, eligible)
        XCTAssertFalse(work.beginReplacement(token: "replacement"))
        let retry = InstallerJobRecoveryRequest(ticket: request.ticket, attempt: UUID())
        if eligible {
          XCTAssertTrue(try restored.beginRecoveryRetry(retry, initiatingUID: 501))
          XCTAssertEqual(
            try restored.recoveryContext(request.ticket.identifier).packageName,
            packageURL.lastPathComponent)
          XCTAssertFalse(work.beginReplacement(token: "replacement"))
          let failure = NativeInstallerExecutionError.engineFailed(
            EngineFailureReport(
              notice: EngineFailureNotice(
                reason: .recoveryPreparation, exitStatus: 1,
                diskUnchanged: false, summary: "Recovery stopped"),
              redactedStandardErrorTail: ""))
          _ = restored.finish(request.ticket.identifier, result: .failure(failure))
          XCTAssertTrue(work.beginReplacement(token: "replacement"))
        } else {
          XCTAssertThrowsError(try restored.beginRecoveryRetry(retry, initiatingUID: 501))
          XCTAssertFalse(work.beginReplacement(token: "replacement"))
        }
      }
    }

    func testRejectedCredentialsCannotExhaustTheJobHistory() throws {
      let root = try workspace()
      let jobs = InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
      for _ in 0..<40 {
        let request = try request()
        XCTAssertTrue(try jobs.begin(request, initiatingUID: 501))
        jobs.finish(
          request.ticket.identifier,
          result: .failure(ClosedEngineHelperError.invalidMachineOwnerCredentials))
      }
      let saved = try FileManager.default.contentsOfDirectory(
        atPath: root.appendingPathComponent("installation-jobs").path)
      XCTAssertLessThanOrEqual(saved.count, 8)
      XCTAssertTrue(try jobs.begin(try request(), initiatingUID: 501))
    }

    func testObservationWaitsForAdmissionAfterALostReplyWithoutSubmittingAgain() async throws {
      let request = try request()
      let terminal = InstallerJobSnapshot(
        identifier: request.ticket.identifier, bindingDigest: request.ticket.bindingDigest,
        selection: request.ticket.selection, phase: .succeeded, plan: nil,
        transcript: Data("result\n".utf8), installConf: .recorded, failure: nil,
        journal: Data(), journalOffset: 0, recoveryAttempt: nil, recoveryRetryAvailable: false,
        startOverAvailable: nil)
      let source = JobObservationFixture(responses: [
        .failure(InstallerJobError.unavailable),
        .failure(EngineXPCSubmissionError.connectionFailed),
        .success(terminal),
      ])
      let result = try await InstallerJobObservation.wait(
        fetch: { _ in try await source.next() }, sleep: { _ in })
      XCTAssertEqual(result.phase, .succeeded)
      let calls = await source.calls
      XCTAssertEqual(calls, 3)
    }

    func testARunningJobOutlastsAHelperThatStopsAnsweringButNotOneThatIsGone() async throws {
      let request = try request()
      func snapshot(_ phase: InstallerJobPhase) -> InstallerJobSnapshot {
        InstallerJobSnapshot(
          identifier: request.ticket.identifier, bindingDigest: request.ticket.bindingDigest,
          selection: request.ticket.selection, phase: phase, plan: nil,
          transcript: phase == .succeeded ? Data("result\n".utf8) : nil,
          installConf: phase == .succeeded ? .recorded : nil, failure: nil,
          journal: Data(), journalOffset: 0, recoveryAttempt: nil, recoveryRetryAvailable: false,
          startOverAvailable: nil)
      }
      typealias Answer = Result<InstallerJobSnapshot, any Error>
      let running: Answer = .success(snapshot(.running))
      let timeout: Answer = .failure(EngineXPCSubmissionError.helperUnresponsive)
      let refused: Answer = .failure(EngineXPCSubmissionError.connectionFailed)
      // macOS stalls the helper well past eight status timeouts, then it answers.
      var script: [Answer] = [running]
      script += Array(repeating: timeout, count: 20)
      script.append(.success(snapshot(.succeeded)))
      let stalled = JobObservationFixture(responses: script)
      let result = try await InstallerJobObservation.wait(
        fetch: { _ in try await stalled.next() }, sleep: { _ in })
      XCTAssertEqual(result.phase, .succeeded)
      let stalledCalls = await stalled.calls
      XCTAssertEqual(stalledCalls, 22)

      // Before any snapshot nothing says the job runs, and refused connections
      // stay bounded either way.
      let unanswered: [[Answer]] = [
        Array(repeating: timeout, count: 9), [running] + Array(repeating: refused, count: 9),
      ]
      for responses in unanswered {
        let source = JobObservationFixture(responses: responses)
        do {
          _ = try await InstallerJobObservation.wait(
            fetch: { _ in try await source.next() }, sleep: { _ in })
          XCTFail("Expected the helper to be reported unavailable")
        } catch { XCTAssertEqual(error as? InstallerJobError, .unavailable) }
      }
    }

    func testUnresolvedAdmissionIsBoundedAndNeverReportedAsNotAdmitted() async throws {
      let source = JobObservationFixture(
        responses: Array(
          repeating: .failure(InstallerJobError.unavailable), count: 9))
      do {
        _ = try await InstallerJobObservation.wait(
          fetch: { _ in try await source.next() }, sleep: { _ in })
        XCTFail("Expected an unresolved lookup")
      } catch { XCTAssertEqual(error as? InstallerJobError, .unavailable) }
      let calls = await source.calls
      XCTAssertEqual(calls, 9)
    }

    func testStatusReportsTheStepAJobIsOnAndKeepsTheOneItFailedIn() throws {
      let root = try workspace()
      let jobs = InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
      let request = try request()
      let status = InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0)
      // A job that was never begun keeps no step.
      jobs.note(request.ticket.identifier, step: "source_owner")
      XCTAssertTrue(try jobs.begin(request, initiatingUID: 501))
      XCTAssertNil(try jobs.status(status, initiatingUID: 501).preparationStep)
      jobs.note(request.ticket.identifier, step: "source_owner")
      XCTAssertEqual(try jobs.status(status, initiatingUID: 501).preparationStep, "source_owner")
      jobs.note(request.ticket.identifier, step: "stub_files_preflight")
      XCTAssertEqual(
        try jobs.status(status, initiatingUID: 501).preparationStep, "stub_files_preflight")
      jobs.finish(request.ticket.identifier, result: .failure(InstallerJobError.interrupted))
      jobs.note(request.ticket.identifier, step: "finishing_preflight")
      XCTAssertEqual(
        try jobs.status(status, initiatingUID: 501).preparationStep, "stub_files_preflight")
    }

    func testObservationReportsEachNewHelperStepOnce() async throws {
      let request = try request()
      func snapshot(_ phase: InstallerJobPhase, step: String?) -> InstallerJobSnapshot {
        InstallerJobSnapshot(
          identifier: request.ticket.identifier, bindingDigest: request.ticket.bindingDigest,
          selection: request.ticket.selection, phase: phase, plan: nil,
          transcript: phase == .succeeded ? Data("result\n".utf8) : nil,
          installConf: phase == .succeeded ? .recorded : nil, failure: nil,
          journal: Data(), journalOffset: 0, recoveryAttempt: nil, recoveryRetryAvailable: false,
          startOverAvailable: nil, preparationStep: step)
      }
      let source = JobObservationFixture(responses: [
        .success(snapshot(.preparing, step: nil)),
        .success(snapshot(.preparing, step: "credential_validation")),
        .success(snapshot(.preparing, step: "credential_validation")),
        .success(snapshot(.preparing, step: "source_owner")),
        .success(snapshot(.succeeded, step: nil)),
      ])
      let reported = StepLog()
      let result = try await InstallerJobObservation.wait(
        fetch: { _ in try await source.next() }, preparation: { reported.append($0) },
        sleep: { _ in })
      XCTAssertEqual(result.phase, .succeeded)
      XCTAssertEqual(reported.steps, ["credential_validation", "source_owner"])
    }

    func testSnapshotsFromHelpersThatReportNoStepStillDecode() throws {
      let request = try request()
      let snapshot = InstallerJobSnapshot(
        identifier: request.ticket.identifier, bindingDigest: request.ticket.bindingDigest,
        selection: request.ticket.selection, phase: .running, plan: nil, transcript: nil,
        installConf: nil, failure: nil, journal: Data(), journalOffset: 0, recoveryAttempt: nil,
        recoveryRetryAvailable: false, startOverAvailable: nil, preparationStep: "source_owner")
      var fields = try XCTUnwrap(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
      XCTAssertEqual(fields["preparationStep"] as? String, "source_owner")
      fields.removeValue(forKey: "preparationStep")
      let older = try JSONDecoder().decode(
        InstallerJobSnapshot.self, from: JSONSerialization.data(withJSONObject: fields))
      XCTAssertNil(older.preparationStep)
      XCTAssertEqual(older.phase, .running)
    }

    func testStatusDetailRoundTripsAndDecodesAsNilWhenAbsentFromOlderHelpers() throws {
      let request = try request()
      let snapshot = InstallerJobSnapshot(
        identifier: request.ticket.identifier, bindingDigest: request.ticket.bindingDigest,
        selection: request.ticket.selection, phase: .running, plan: nil, transcript: nil,
        installConf: nil, failure: nil, journal: Data(), journalOffset: 0, recoveryAttempt: nil,
        recoveryRetryAvailable: false, startOverAvailable: nil, preparationStep: "apfs_preparation",
        statusDetail: "Shrinking macOS container (40%)…")
      let encoded = try JSONEncoder().encode(snapshot)
      let decoded = try JSONDecoder().decode(InstallerJobSnapshot.self, from: encoded)
      XCTAssertEqual(decoded.statusDetail, "Shrinking macOS container (40%)…")

      var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
      XCTAssertEqual(fields["statusDetail"] as? String, "Shrinking macOS container (40%)…")
      fields.removeValue(forKey: "statusDetail")
      let older = try JSONDecoder().decode(
        InstallerJobSnapshot.self, from: JSONSerialization.data(withJSONObject: fields))
      XCTAssertNil(older.statusDetail)
      XCTAssertEqual(older.preparationStep, "apfs_preparation")
    }

    func testStatusDetailTracksLiveUpdatesClearsOnStepChangeAndForgetsWhenFinished() throws {
      let root = try workspace()
      let jobs = InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
      let request = try request()
      let status = InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0)
      jobs.noteDetail(request.ticket.identifier, detail: "Ignored before begin")
      XCTAssertTrue(try jobs.begin(request, initiatingUID: 501))
      XCTAssertNil(try jobs.status(status, initiatingUID: 501).statusDetail)

      jobs.note(request.ticket.identifier, step: "apfs_preparation")
      jobs.noteDetail(request.ticket.identifier, detail: "Shrinking macOS container (20%)…")
      XCTAssertEqual(
        try jobs.status(status, initiatingUID: 501).statusDetail,
        "Shrinking macOS container (20%)…")
      // Repeating the same step does not clear the active detail.
      jobs.note(request.ticket.identifier, step: "apfs_preparation")
      XCTAssertEqual(
        try jobs.status(status, initiatingUID: 501).statusDetail,
        "Shrinking macOS container (20%)…")
      // Moving to the next step clears the previous step's detail.
      jobs.note(request.ticket.identifier, step: "stub_files")
      XCTAssertNil(try jobs.status(status, initiatingUID: 501).statusDetail)

      jobs.noteDetail(request.ticket.identifier, detail: "Still running")
      XCTAssertEqual(try jobs.status(status, initiatingUID: 501).statusDetail, "Still running")
      jobs.finish(request.ticket.identifier, result: .failure(InstallerJobError.interrupted))
      jobs.noteDetail(request.ticket.identifier, detail: "After finish")
      XCTAssertNil(try jobs.status(status, initiatingUID: 501).statusDetail)
    }

    func testObservationReportsEachStatusDetailChangeAndClearsOnCompletion() async throws {
      let request = try request()
      func snapshot(_ phase: InstallerJobPhase, detail: String?) -> InstallerJobSnapshot {
        InstallerJobSnapshot(
          identifier: request.ticket.identifier, bindingDigest: request.ticket.bindingDigest,
          selection: request.ticket.selection, phase: phase, plan: nil,
          transcript: phase == .succeeded ? Data("result\n".utf8) : nil,
          installConf: phase == .succeeded ? .recorded : nil, failure: nil,
          journal: Data(), journalOffset: 0, recoveryAttempt: nil, recoveryRetryAvailable: false,
          startOverAvailable: nil, preparationStep: "apfs_preparation", statusDetail: detail)
      }
      let source = JobObservationFixture(responses: [
        .success(snapshot(.running, detail: nil)),
        .success(snapshot(.running, detail: "Checking macOS container…")),
        .success(snapshot(.running, detail: "Checking macOS container…")),
        .success(snapshot(.running, detail: "Shrinking macOS container (40%)…")),
        .success(snapshot(.succeeded, detail: nil)),
      ])
      let reported = DetailLog()
      let onDetail: @Sendable (String?) -> Void = { reported.append($0) }
      let result = try await InstallerJobObservation.observingStatusDetail(onDetail) {
        try await InstallerJobObservation.wait(
          fetch: { _ in try await source.next() }, sleep: { _ in })
      }
      XCTAssertEqual(result.phase, .succeeded)
      XCTAssertEqual(
        reported.values,
        ["Checking macOS container…", "Shrinking macOS container (40%)…", nil])
    }

    func testSnapshotRoundTripsStartedAtAndDecodesOlderSnapshotsWithoutIt() throws {
      let root = try workspace()
      let jobs = InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
      let request = try request()
      let beforeBegin = Date()
      XCTAssertTrue(try jobs.begin(request, initiatingUID: 501))
      let afterBegin = Date()
      let status = try jobs.status(
        InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0), initiatingUID: 501)
      let startedAt = try XCTUnwrap(status.startedAt)
      XCTAssertGreaterThanOrEqual(
        startedAt.timeIntervalSince1970, beforeBegin.timeIntervalSince1970 - 1)
      XCTAssertLessThanOrEqual(
        startedAt.timeIntervalSince1970, afterBegin.timeIntervalSince1970 + 1)

      let encoded = try JSONEncoder().encode(status)
      let roundTripped = try JSONDecoder().decode(InstallerJobSnapshot.self, from: encoded)
      XCTAssertEqual(
        try XCTUnwrap(roundTripped.startedAt).timeIntervalSinceReferenceDate,
        startedAt.timeIntervalSinceReferenceDate,
        accuracy: 0.001)

      var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
      XCTAssertNotNil(fields["startedAt"])
      fields.removeValue(forKey: "startedAt")
      let older = try JSONDecoder().decode(
        InstallerJobSnapshot.self, from: JSONSerialization.data(withJSONObject: fields))
      XCTAssertNil(older.startedAt)
      XCTAssertEqual(older.identifier, request.ticket.identifier)
    }

    func testObserveJobForwardsPreparationStepAndStartedAtOnReattach() async throws {
      let request = try request()
      let hint = PendingInstallerJob(
        ticket: request.ticket,
        helperMachServiceName: "invalid.aurora.installer.helper",
        helperCodeSigningRequirement: #"identifier "invalid.aurora.installer.helper""#)
      let submitter = try AuthenticatedEngineXPCSubmitter(
        machServiceName: hint.helperMachServiceName,
        helperCodeSigningRequirement: hint.helperCodeSigningRequirement)
      let originalStart = Date(timeIntervalSince1970: 1_760_000_000)

      func snapshot(_ phase: InstallerJobPhase, step: String?) -> InstallerJobSnapshot {
        InstallerJobSnapshot(
          identifier: request.ticket.identifier, bindingDigest: request.ticket.bindingDigest,
          selection: request.ticket.selection, phase: phase, plan: nil,
          transcript: phase == .succeeded ? Data("result\n".utf8) : nil,
          installConf: phase == .succeeded ? .recorded : nil, failure: nil,
          journal: Data(), journalOffset: 0, recoveryAttempt: nil, recoveryRetryAvailable: false,
          startOverAvailable: nil, preparationStep: step, startedAt: originalStart)
      }

      let source = JobObservationFixture(responses: [
        .success(snapshot(.preparing, step: "source_owner")),
        .success(snapshot(.preparing, step: "source_owner")),
        .success(snapshot(.running, step: "stub_files_preflight")),
        .success(snapshot(.succeeded, step: nil)),
      ])
      let reportedSteps = StepLog()
      let reportedStarts = DateLog()

      let terminal = try await submitter.observeJob(
        hint,
        otherBuild: true,
        preparation: { reportedSteps.append($0) },
        startedAt: { reportedStarts.append($0) },
        fetchStatus: { _, _, _ in try await source.next() },
        sleep: { _ in })

      XCTAssertEqual(terminal.phase, .succeeded)
      XCTAssertEqual(reportedSteps.steps, ["source_owner", "stub_files_preflight"])
      XCTAssertEqual(reportedStarts.dates, [originalStart])
    }

    func testTerminalResultSurvivesHelperRestartWithTheSameHandoffOutcome() throws {
      let root = try workspace()
      let first = InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
      let request = try request()
      XCTAssertTrue(try first.begin(request, initiatingUID: 501))
      let transcript = Data("bounded transcript fixture\n".utf8)
      first.finish(
        request.ticket.identifier, result: .success((transcript, .unconfirmed(encrypt: true))))
      let restarted = InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
      let snapshot = try restarted.status(
        InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0), initiatingUID: 501)
      let (result, handoff) = try snapshot.requireResult()
      XCTAssertEqual(result, transcript)
      XCTAssertEqual(handoff, .unconfirmed(encrypt: true))
    }

    func testRecoveryAttemptHistoryPreventsReplayAndKeepsTheOriginalOptionsAfterBadCredentials()
      throws
    {
      let root = try workspace()
      let jobs = InstallerJobRegistry(
        workingDirectory: root, work: HelperWorkState(), retryEligibility: { _ in true })
      let request = try request(bootMode: .singleBoot)
      let decoded = try JSONDecoder().decode(
        InstallerJobStartRequest.self, from: JSONEncoder().encode(request))
      XCTAssertEqual(try decoded.configuration().bootMode, .singleBoot)
      XCTAssertTrue(try jobs.begin(request, initiatingUID: 501))
      let recordURL = root.appendingPathComponent("installation-jobs")
        .appendingPathComponent(request.ticket.identifier.uuidString.lowercased() + ".json")
      let record = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: recordURL)) as? [String: Any])
      let document = try XCTUnwrap(record["installConfDocument"] as? String)
      let persisted = try XCTUnwrap(Data(base64Encoded: document))
      XCTAssertEqual(try InstallConf.parse(persisted).bootMode, .singleBoot)
      let packageURL = root.appendingPathComponent(
        "imported-handoff-" + UUID().uuidString.lowercased())
      let package = ImportedEngineHandoffPackage(
        packageURL: packageURL, manifestURL: packageURL, requestURL: packageURL,
        identityURL: packageURL,
        metadataURL: packageURL, payloadURL: packageURL,
        bindingDigest: request.ticket.bindingDigest, planDigest: String(repeating: "a", count: 64),
        deviceIdentifier: "apple,j314s", storeIdentifier: "disk0")
      try jobs.admitted(request.ticket.identifier, package: package)
      jobs.finish(
        request.ticket.identifier,
        result: .failure(NativeInstallerExecutionError.recoveryAuthorizationFailed))
      let first = InstallerJobRecoveryRequest(ticket: request.ticket, attempt: UUID())
      XCTAssertThrowsError(try jobs.beginRecoveryRetry(first, initiatingUID: 502))
      XCTAssertTrue(try jobs.beginRecoveryRetry(first, initiatingUID: 501))
      XCTAssertFalse(try jobs.beginRecoveryRetry(first, initiatingUID: 501))
      jobs.finish(
        request.ticket.identifier,
        result: .failure(ClosedEngineHelperError.invalidMachineOwnerCredentials))
      let status = try jobs.status(
        InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0), initiatingUID: 501)
      XCTAssertTrue(status.recoveryRetryAvailable)
      XCTAssertEqual(status.recoveryAttempt, first.attempt)
      let second = InstallerJobRecoveryRequest(ticket: request.ticket, attempt: UUID())
      XCTAssertTrue(try jobs.beginRecoveryRetry(second, initiatingUID: 501))
      XCTAssertEqual(
        try jobs.recoveryContext(request.ticket.identifier).installConf, request.installConf)
      let recovered = try jobs.recoveryContext(request.ticket.identifier)
      XCTAssertEqual(try InstallConf.parse(recovered.installConf).bootMode, .singleBoot)
      jobs.finish(
        request.ticket.identifier,
        result: .failure(NativeInstallerExecutionError.recoveryAuthorizationFailed))
      XCTAssertThrowsError(try jobs.beginRecoveryRetry(first, initiatingUID: 501))
      XCTAssertFalse(try jobs.beginRecoveryRetry(second, initiatingUID: 501))
    }

    func testUnconfirmableTerminalStateKeepsTheReplacementGateHeld() throws {
      let root = try workspace()
      let work = HelperWorkState()
      let jobs = InstallerJobRegistry(workingDirectory: root, work: work)
      let request = try request()
      XCTAssertTrue(try jobs.begin(request, initiatingUID: 501))
      jobs.finish(
        request.ticket.identifier,
        result: .success(
          (
            Data(repeating: 0, count: Int(NativeInstallerExecutor.maximumTranscriptBytes) + 1),
            .recorded
          )))
      XCTAssertFalse(work.beginReplacement(token: "replacement"))
      let status = try jobs.status(
        InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0), initiatingUID: 501)
      XCTAssertEqual(status.phase, .interrupted)
    }

    func testCleanupRequiresDurableTerminalPersistence() throws {
      for rejectPersistence in [false, true] {
        let root = try workspace()
        let work = HelperWorkState()
        let jobs = InstallerJobRegistry(workingDirectory: root, work: work)
        let request = try request()
        XCTAssertTrue(try jobs.begin(request, initiatingUID: 501))
        let packageURL = root.appendingPathComponent(
          "imported-handoff-" + UUID().uuidString.lowercased())
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: false)
        let package = ImportedEngineHandoffPackage(
          packageURL: packageURL, manifestURL: packageURL, requestURL: packageURL,
          identityURL: packageURL,
          metadataURL: packageURL, payloadURL: packageURL,
          bindingDigest: request.ticket.bindingDigest,
          planDigest: String(repeating: "a", count: 64),
          deviceIdentifier: "apple,j314s", storeIdentifier: "disk0")
        try jobs.admitted(request.ticket.identifier, package: package)
        let state = root.appendingPathComponent("installation-jobs")
        if rejectPersistence { XCTAssertEqual(chmod(state.path, 0o755), 0) }
        let cleanup = jobs.finish(
          request.ticket.identifier, result: .success((Data("done".utf8), .recorded)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: packageURL.path))
        if rejectPersistence {
          XCTAssertNil(cleanup)
          XCTAssertFalse(work.beginReplacement(token: "replacement"))
        } else {
          XCTAssertEqual(cleanup?.path, packageURL.path)
          XCTAssertTrue(work.beginReplacement(token: "replacement"))
        }
        XCTAssertEqual(chmod(state.path, 0o700), 0)
        let restored = InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
        let snapshot = try restored.status(
          InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0), initiatingUID: 501)
        XCTAssertEqual(snapshot.phase, rejectPersistence ? .interrupted : .succeeded)
      }
    }

    func testAHintFromAnotherBuildIsAdmittedOnlyWhenAskedAndOnlyForTheSameService() throws {
      let service = InstallerProductIdentity.helperMachServiceName
      let identifier = "identifier \"\(InstallerProductIdentity.helperIdentifier)\""
      let current = identifier + " and cdhash H\"" + String(repeating: "1", count: 40) + "\""
      let earlier = identifier + " and cdhash H\"" + String(repeating: "2", count: 40) + "\""
      let hint = PendingInstallerJob(
        ticket: try request().ticket, helperMachServiceName: service,
        helperCodeSigningRequirement: earlier)
      func admits(_ hint: PendingInstallerJob, otherBuild: Bool) -> Bool {
        AuthenticatedEngineXPCSubmitter.admits(
          hint, machServiceName: service, helperCodeSigningRequirement: current,
          otherBuild: otherBuild)
      }
      XCTAssertFalse(admits(hint, otherBuild: false))
      XCTAssertTrue(admits(hint, otherBuild: true))
      let elsewhere = PendingInstallerJob(
        ticket: hint.ticket, helperMachServiceName: service + ".other",
        helperCodeSigningRequirement: current)
      XCTAssertFalse(admits(elsewhere, otherBuild: false))
      XCTAssertFalse(admits(elsewhere, otherBuild: true))

      // Adopting keeps the job and service and names this build's helper.
      let attempt = UUID()
      let adopted = hint.rebound(toHelperCodeSigningRequirement: current, recoveryAttempt: attempt)
      XCTAssertEqual(adopted.ticket, hint.ticket)
      XCTAssertEqual(adopted.helperMachServiceName, service)
      XCTAssertEqual(adopted.helperCodeSigningRequirement, current)
      XCTAssertEqual(adopted.recoveryAttempt, attempt)
      XCTAssertTrue(admits(adopted, otherBuild: false))
      let store = PendingInstallerJobStore(directory: try workspace())
      try store.save(adopted)
      XCTAssertEqual(try store.load(), adopted)
    }

    func testTheHelperIsAwaitedOnlyWhileItIsStarting() async throws {
      let pings = PingScript([
        .connectionFailed, .helperUnresponsive, .connectionFailed, nil,
      ])
      let slept = Counter()
      try await InstallerJobObservation.waitForHelper(
        attempts: 5, ping: { try await pings.next() }, sleep: { _ in slept.add() })
      let answered = await pings.calls
      XCTAssertEqual(answered, 4)
      XCTAssertEqual(slept.value, 3)

      let refusing = PingScript([.helperRejected(domain: "Helper", code: 1)])
      do {
        try await InstallerJobObservation.waitForHelper(
          attempts: 5, ping: { try await refusing.next() }, sleep: { _ in })
        XCTFail("A refusing helper was waited for.")
      } catch let error as EngineXPCSubmissionError {
        XCTAssertEqual(error, .helperRejected(domain: "Helper", code: 1))
      }
      let refused = await refusing.calls
      XCTAssertEqual(refused, 1)

      let silent = PingScript(Array(repeating: .connectionFailed, count: 10))
      do {
        try await InstallerJobObservation.waitForHelper(
          attempts: 3, ping: { try await silent.next() }, sleep: { _ in })
        XCTFail("A helper that never answered was reported reachable.")
      } catch let error as InstallerJobError {
        XCTAssertEqual(error, .unavailable)
      }
      let unanswered = await silent.calls
      XCTAssertEqual(unanswered, 3)
    }

    func testPendingHintRejectsAFIFOWithoutWaitingForAWriter() throws {
      let root = try workspace()
      let fifo = root.appendingPathComponent("pending-installation.json")
      XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
      XCTAssertThrowsError(try PendingInstallerJobStore(directory: root).load())
    }

    func testPendingHintRejectsSymlinksHardlinksAndPubliclyReadableState() throws {
      let root = try workspace()
      let store = PendingInstallerJobStore(directory: root)
      let hint = PendingInstallerJob(
        ticket: try request().ticket, helperMachServiceName: "org.aurora.helper",
        helperCodeSigningRequirement: "identifier \"org.aurora.helper\"")
      try store.save(hint)
      XCTAssertEqual(try store.load(), hint)
      let file = root.appendingPathComponent("pending-installation.json")
      XCTAssertEqual(chmod(file.path, 0o644), 0)
      XCTAssertThrowsError(try store.load())
      XCTAssertEqual(chmod(file.path, 0o600), 0)
      let linkURL = root.appendingPathComponent("second-link")
      XCTAssertEqual(link(file.path, linkURL.path), 0)
      XCTAssertThrowsError(try store.load())
      XCTAssertEqual(unlink(linkURL.path), 0)
      try FileManager.default.moveItem(at: file, to: linkURL)
      try FileManager.default.createSymbolicLink(at: file, withDestinationURL: linkURL)
      XCTAssertThrowsError(try store.load())
    }

    func testPriorBootInterruptedRetryCannotConsumeDifferentSameBootInterruptedHold() throws {
      let root = try workspace()
      defer { try? FileManager.default.removeItem(at: root) }

      // 1. Create and admit a prior-boot job (boot-1) that becomes interrupted on reboot.
      let boot1 = InstallerJobRegistry(
        workingDirectory: root, work: HelperWorkState(),
        currentBootSessionUUID: { "boot-1" })
      let priorReq = try self.request()
      XCTAssertTrue(try boot1.begin(priorReq, initiatingUID: 501))
      let pkgURL = root.appendingPathComponent("imported-handoff-" + UUID().uuidString.lowercased())
      try FileManager.default.createDirectory(
        at: pkgURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let pkg = ImportedEngineHandoffPackage(
        packageURL: pkgURL, manifestURL: pkgURL, requestURL: pkgURL, identityURL: pkgURL,
        metadataURL: pkgURL, payloadURL: pkgURL, bindingDigest: priorReq.ticket.bindingDigest,
        planDigest: String(repeating: "a", count: 64),
        deviceIdentifier: "apple,j314s", storeIdentifier: "disk0")
      try boot1.admitted(priorReq.ticket.identifier, package: pkg)

      // 2. Helper starts on boot-2: priorReq is marked interrupted (prior-boot, holds no work).
      //    Start a second job on boot-2 (same-boot) by writing a second preparing record
      //    directly in the same directory to simulate two interrupted records present together.
      let boot2Init = InstallerJobRegistry(
        workingDirectory: root, work: HelperWorkState(),
        currentBootSessionUUID: { "boot-2" })
      let priorStatus = try boot2Init.status(
        InstallerJobStatusRequest(ticket: priorReq.ticket, journalOffset: 0), initiatingUID: 501)
      XCTAssertEqual(priorStatus.phase, .interrupted)

      // Persist a separate same-boot preparing record on boot-2 via a fresh workspace and copy it in.
      let scratch = try workspace()
      defer { try? FileManager.default.removeItem(at: scratch) }
      let sameBootReg = InstallerJobRegistry(
        workingDirectory: scratch, work: HelperWorkState(),
        currentBootSessionUUID: { "boot-2" })
      let sameBootReq = try self.request()
      XCTAssertTrue(try sameBootReg.begin(sameBootReq, initiatingUID: 501))
      let sameBootFile = sameBootReq.ticket.identifier.uuidString.lowercased() + ".json"
      let src = scratch.appendingPathComponent("installation-jobs")
        .appendingPathComponent(sameBootFile)
      let dst = root.appendingPathComponent("installation-jobs")
        .appendingPathComponent(sameBootFile)
      try FileManager.default.copyItem(at: src, to: dst)
      XCTAssertEqual(chmod(dst.path, 0o600), 0)

      // 3. Helper restarts on boot-2 with BOTH records present.
      //    Only sameBootReq owns the interrupted work hold; priorReq is retry-eligible.
      let work = HelperWorkState()
      let restarted = InstallerJobRegistry(
        workingDirectory: root, work: work,
        retryEligibility: { _ in true },
        interruptedRetryEligibility: { _ in true },
        abandonEligibility: { _ in true },
        currentBootSessionUUID: { "boot-2" })
      let retryReq = InstallerJobRecoveryRequest(ticket: priorReq.ticket, attempt: UUID())
      XCTAssertThrowsError(try restarted.beginRecoveryRetry(retryReq, initiatingUID: 501)) {
        XCTAssertEqual($0 as? ClosedEngineHelperError, .busy)
      }
      // Same-boot hold MUST remain intact after the rejected retry attempt.
      XCTAssertFalse(work.beginReplacement(token: "replacement"))
      let afterReject = try restarted.status(
        InstallerJobStatusRequest(ticket: priorReq.ticket, journalOffset: 0), initiatingUID: 501)
      XCTAssertEqual(afterReject.phase, .interrupted)

      // Abandoning priorReq does NOT release sameBootReq's hold either.
      _ = try restarted.abandon(
        InstallerJobAbandonRequest(ticket: priorReq.ticket), initiatingUID: 501)
      XCTAssertFalse(work.beginReplacement(token: "replacement"))
    }

    func testCurrentBootRetryWithoutBootSessionUUIDUsesLatestAttemptTimeForFallback() throws {
      let root = try workspace()
      defer { try? FileManager.default.removeItem(at: root) }

      let bootTime = Date().addingTimeInterval(-60)

      // 1. Create and admit a job on a prior boot (backdated createdAt < bootTime).
      let boot1 = InstallerJobRegistry(
        workingDirectory: root, work: HelperWorkState(),
        currentBootSessionUUID: { "boot-1" })
      let req = try self.request()
      XCTAssertTrue(try boot1.begin(req, initiatingUID: 501))
      let pkgURL = root.appendingPathComponent("imported-handoff-" + UUID().uuidString.lowercased())
      try FileManager.default.createDirectory(
        at: pkgURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let pkg = ImportedEngineHandoffPackage(
        packageURL: pkgURL, manifestURL: pkgURL, requestURL: pkgURL, identityURL: pkgURL,
        metadataURL: pkgURL, payloadURL: pkgURL, bindingDigest: req.ticket.bindingDigest,
        planDigest: String(repeating: "b", count: 64),
        deviceIdentifier: "apple,j314s", storeIdentifier: "disk0")
      try boot1.admitted(req.ticket.identifier, package: pkg)

      // Backdate createdAt to before bootTime and clear bootSessionUUID to simulate legacy record.
      let jobFile = root.appendingPathComponent("installation-jobs")
        .appendingPathComponent(req.ticket.identifier.uuidString.lowercased() + ".json")
      var json = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: jobFile)) as? [String: Any])
      json["createdAt"] = bootTime.addingTimeInterval(-3600).timeIntervalSinceReferenceDate
      json.removeValue(forKey: "lastAttemptAt")
      json.removeValue(forKey: "bootSessionUUID")
      try JSONSerialization.data(withJSONObject: json).write(to: jobFile, options: .atomic)
      XCTAssertEqual(chmod(jobFile.path, 0o600), 0)

      // 2. Helper boots on current boot where bootSessionUUID is unavailable, bootTime is known.
      //    Original job is prior-boot (createdAt < bootTime), so retry is admitted without prior hold.
      let workAfterBoot = HelperWorkState()
      let booted = InstallerJobRegistry(
        workingDirectory: root, work: workAfterBoot,
        retryEligibility: { _ in true },
        interruptedRetryEligibility: { _ in true },
        abandonEligibility: { _ in false },
        currentBootSessionUUID: { nil },
        currentBootTime: { bootTime })
      let retry = InstallerJobRecoveryRequest(ticket: req.ticket, attempt: UUID())
      XCTAssertTrue(try booted.beginRecoveryRetry(retry, initiatingUID: 501))

      // 3. Helper restarts while that current-boot retry is still .preparing.
      //    Must be classified as SAME-BOOT (via lastAttemptAt >= bootTime), holding work and
      //    denying Start over when abandonEligibility is false.
      let workAfterCrash = HelperWorkState()
      let restarted = InstallerJobRegistry(
        workingDirectory: root, work: workAfterCrash,
        retryEligibility: { _ in true },
        interruptedRetryEligibility: { _ in true },
        abandonEligibility: { _ in false },
        currentBootSessionUUID: { nil },
        currentBootTime: { bootTime })
      XCTAssertFalse(workAfterCrash.beginReplacement(token: "replacement"))
      let status = try restarted.status(
        InstallerJobStatusRequest(ticket: req.ticket, journalOffset: 0), initiatingUID: 501)
      XCTAssertEqual(status.phase, .interrupted)
      XCTAssertEqual(status.startOverAvailable, false)
    }
  }

  private actor JobObservationFixture {
    private var responses: [Result<InstallerJobSnapshot, any Error>]
    private(set) var calls = 0
    init(responses: [Result<InstallerJobSnapshot, any Error>]) { self.responses = responses }
    func next() throws -> InstallerJobSnapshot {
      calls += 1
      return try responses.removeFirst().get()
    }
  }
  /// Answers each ping with the next scripted error, or nil for an answer.
  private actor PingScript {
    private var answers: [EngineXPCSubmissionError?]
    private(set) var calls = 0
    init(_ answers: [EngineXPCSubmissionError?]) { self.answers = answers }
    func next() throws {
      calls += 1
      if let error = answers.removeFirst() { throw error }
    }
  }

  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
  }

  /// Steps an observation reported, in order.
  private final class StepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var steps: [String] { lock.withLock { recorded } }
    func append(_ step: String) { lock.withLock { recorded.append(step) } }
  }

  /// Status details an observation reported, in order.
  private final class DetailLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String?] = []
    var values: [String?] { lock.withLock { recorded } }
    func append(_ value: String?) { lock.withLock { recorded.append(value) } }
  }

  /// Start timestamps an observation reported, in order.
  private final class DateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Date] = []
    var dates: [Date] { lock.withLock { recorded } }
    func append(_ date: Date) { lock.withLock { recorded.append(date) } }
  }
#endif
