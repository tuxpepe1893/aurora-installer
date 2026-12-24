#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import RecoveryAccountCore
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  final class ClosedEngineHandoffProcessTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_788_000_000)

    func testApprovedInvocationProducesPrivateBoundPackageAndCleansIt() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let submitter = RecordingHandoffSubmitter(
        transcript: fixture.executionTranscript
      )
      let process = ClosedEngineHandoffProcess(
        assets: fixture.assets,
        handoffDirectory: fixture.handoffDirectory,
        submitter: submitter,
        authorization: try machineOwnerAuthorization(),
        restoreImage: fixture.restoreImage,
        recoveryTemplate: nil
      )

      let result = try await ClosedEngineProcessAdapter().execute(
        fixture.request,
        approval: fixture.approval,
        authorization: GrantedEngineAuthorization(),
        process: process
      )

      XCTAssertEqual(result.completion, .awaitingRecovery)
      let recordedSnapshot = await submitter.snapshot
      let snapshot = try XCTUnwrap(recordedSnapshot)
      XCTAssertEqual(snapshot.packageMode, 0o700)
      XCTAssertTrue(snapshot.fileModes.allSatisfy { $0 == 0o400 })
      XCTAssertEqual(snapshot.metadata, fixture.metadata)
      XCTAssertEqual(snapshot.payload, fixture.payload)
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: snapshot.packageURL.path)
      )

      let request = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: snapshot.request)
          as? [String: Any]
      )
      XCTAssertEqual(request["operation"] as? String, "install")
      XCTAssertEqual(request["plan_digest"] as? String, fixture.planDigest)
      let identity = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: snapshot.identity)
          as? [String: Any]
      )
      XCTAssertEqual(
        identity["binding_digest"] as? String,
        fixture.approval.identity.bindingDigest
      )
      let manifest = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: snapshot.manifest)
          as? [String: Any]
      )
      // The helper runs its built-in native engine: the package names no archive.
      XCTAssertEqual(manifest["format"] as? Int, 2)
      XCTAssertNil(manifest["engine"])
      XCTAssertNil(manifest["repair_manifest"])
      XCTAssertEqual(
        snapshot.packageFileNames,
        [
          "aurora.img.zst", "identity.json", "installer-data.json", "manifest.json",
          RestoreImageHelper.fileName, "request.json",
        ])
      XCTAssertEqual(identity["engine_digest"] as? String, NativeExecutionIdentity.digest)
      XCTAssertEqual(request["engine_version"] as? String, NativeExecutionIdentity.version)
      // The app's own decoder travels with the package, executable by its owner only.
      XCTAssertEqual(snapshot.restoreImage, fixture.restoreImageBytes)
      XCTAssertEqual(snapshot.restoreImageMode, 0o500)
      XCTAssertEqual(
        manifest["restore_image"] as? [String: AnyHashable],
        [
          "file_name": RestoreImageHelper.fileName,
          "digest": SHA256Digest.prefixedHex(SHA256.hash(data: fixture.restoreImageBytes)),
          "size_bytes": fixture.restoreImageBytes.count,
        ])
    }

    func testADeveloperStage1TravelsAsAPrivateArtifactNamedInTheManifest() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let object = NativeMachOStage1Tests.object(wrapping: NativeMachOStage1Tests.customRaw())
      let source = fixture.root.appendingPathComponent("my-stage1.macho")
      try object.write(to: source)
      let submitter = RecordingHandoffSubmitter(transcript: fixture.executionTranscript)
      _ = try await ClosedEngineProcessAdapter().execute(
        fixture.request,
        approval: fixture.approval,
        authorization: GrantedEngineAuthorization(),
        process: ClosedEngineHandoffProcess(
          assets: fixture.assets,
          handoffDirectory: fixture.handoffDirectory,
          submitter: submitter,
          authorization: try machineOwnerAuthorization(),
          restoreImage: fixture.restoreImage,
          recoveryTemplate: nil,
          developerStage1URL: source
        )
      )
      let recordedSnapshot = await submitter.snapshot
      let snapshot = try XCTUnwrap(recordedSnapshot)
      XCTAssertTrue(snapshot.packageFileNames.contains(MachOBootObject.customStage1FileName))
      XCTAssertEqual(snapshot.customStage1, object)
      XCTAssertEqual(snapshot.customStage1Mode, 0o400)
      let manifest = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: snapshot.manifest) as? [String: Any])
      XCTAssertEqual(
        manifest["custom_stage1"] as? [String: AnyHashable],
        [
          "file_name": MachOBootObject.customStage1FileName,
          "digest": SHA256Digest.prefixedHex(SHA256.hash(data: object)),
          "size_bytes": object.count,
        ])
    }

    func testADeveloperStage1ThatIsNotAStage1ObjectStopsBeforeSubmission() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let raw = fixture.root.appendingPathComponent("boot.bin")
      try NativeMachOStage1Tests.customRaw().write(to: raw)
      for stage1 in [raw, fixture.root.appendingPathComponent("missing.macho")] {
        let submitter = RecordingHandoffSubmitter(transcript: fixture.executionTranscript)
        await assertThrows(
          try await ClosedEngineProcessAdapter().execute(
            fixture.request,
            approval: fixture.approval,
            authorization: GrantedEngineAuthorization(),
            process: ClosedEngineHandoffProcess(
              assets: fixture.assets,
              handoffDirectory: fixture.handoffDirectory,
              submitter: submitter,
              authorization: try machineOwnerAuthorization(),
              restoreImage: fixture.restoreImage,
              recoveryTemplate: nil,
              developerStage1URL: stage1
            )
          )
        ) { _ in }
        let submissionCount = await submitter.submissionCount
        XCTAssertEqual(submissionCount, 0)
        XCTAssertTrue(
          try FileManager.default.contentsOfDirectory(atPath: fixture.handoffDirectory.path).isEmpty
        )
      }
    }

    func testAMissingOrLinkedDecoderStopsBeforeSubmission() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let link = fixture.root.appendingPathComponent("linked-decoder")
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.restoreImage)
      for decoder in [fixture.root.appendingPathComponent("missing"), link] {
        let submitter = RecordingHandoffSubmitter(transcript: fixture.executionTranscript)
        await assertThrows(
          try await ClosedEngineProcessAdapter().execute(
            fixture.request,
            approval: fixture.approval,
            authorization: GrantedEngineAuthorization(),
            process: ClosedEngineHandoffProcess(
              assets: fixture.assets,
              handoffDirectory: fixture.handoffDirectory,
              submitter: submitter,
              authorization: try machineOwnerAuthorization(),
              restoreImage: decoder,
              recoveryTemplate: nil
            )
          )
        ) {
          XCTAssertEqual(
            ($0 as? InstallerPreSubmissionFailure)?.underlying as? ClosedEngineHandoffError,
            .restoreImageUnavailable
          )
        }
        let submissionCount = await submitter.submissionCount
        XCTAssertEqual(submissionCount, 0)
        XCTAssertTrue(
          try FileManager.default.contentsOfDirectory(atPath: fixture.handoffDirectory.path).isEmpty
        )
      }
    }

    func testChangedPayloadBytesStopBeforeSubmission() async throws {
      let fixture = try makeFixture(corruptPayload: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let submitter = RecordingHandoffSubmitter(
        transcript: fixture.executionTranscript
      )

      await assertThrows(
        try await ClosedEngineProcessAdapter().execute(
          fixture.request,
          approval: fixture.approval,
          authorization: GrantedEngineAuthorization(),
          process: ClosedEngineHandoffProcess(
            assets: fixture.assets,
            handoffDirectory: fixture.handoffDirectory,
            submitter: submitter,
            authorization: try machineOwnerAuthorization(),
            restoreImage: fixture.restoreImage,
            recoveryTemplate: nil
          )
        )
      ) {
        XCTAssertEqual(
          ($0 as? InstallerPreSubmissionFailure)?.underlying as? ClosedEngineHandoffError,
          .artifactDigestMismatch("payload")
        )
      }
      let submissionCount = await submitter.submissionCount
      XCTAssertEqual(submissionCount, 0)
    }

    func testReplaceInvocationRunsUnderInstallOperationWithoutManifest()
      async throws
    {
      let fixture = try makeFixture(replace: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let submitter = RecordingHandoffSubmitter(
        transcript: fixture.executionTranscript
      )

      let result = try await ClosedEngineProcessAdapter().execute(
        fixture.request,
        approval: fixture.approval,
        authorization: GrantedEngineAuthorization(),
        process: ClosedEngineHandoffProcess(
          assets: fixture.assets,
          handoffDirectory: fixture.handoffDirectory,
          submitter: submitter,
          authorization: try machineOwnerAuthorization(),
          restoreImage: fixture.restoreImage,
          recoveryTemplate: nil
        )
      )

      XCTAssertEqual(result.completion, .awaitingRecovery)
      let recordedSnapshot = await submitter.snapshot
      let snapshot = try XCTUnwrap(recordedSnapshot)
      let request = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: snapshot.request)
          as? [String: Any]
      )
      XCTAssertEqual(request["operation"] as? String, "install")
      XCTAssertEqual(request["candidate_kind"] as? String, "replace")
      let identity = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: snapshot.identity)
          as? [String: Any]
      )
      XCTAssertNil(identity["repair_manifest_digest"])
      let manifest = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: snapshot.manifest)
          as? [String: Any]
      )
      XCTAssertNil(manifest["repair_manifest"])
    }

    func testPreservedReinstallUsesAnExplicitRequestWithoutRecoveryEnrollment() async throws {
      let fixture = try makeFixture(reinstall: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let submitter = RecordingHandoffSubmitter(transcript: fixture.executionTranscript)
      let result = try await ClosedEngineProcessAdapter().execute(
        fixture.request, approval: fixture.approval,
        authorization: GrantedEngineAuthorization(),
        process: ClosedEngineHandoffProcess(
          assets: fixture.assets, handoffDirectory: fixture.handoffDirectory,
          submitter: submitter, authorization: try machineOwnerAuthorization(),
          restoreImage: fixture.restoreImage, recoveryTemplate: nil))
      XCTAssertEqual(result.completion, .installed)
      let recordedSnapshot = await submitter.snapshot
      let snapshot = try XCTUnwrap(recordedSnapshot)
      let request = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: snapshot.request) as? [String: Any])
      XCTAssertEqual(request["operation"] as? String, ImportedInstallationIntent.reinstallOperation)
      XCTAssertEqual(request["candidate_kind"] as? String, "reinstall")
      XCTAssertEqual(request["required_human_steps"] as? [String], ["authenticateMachineOwner"])
    }

    func testRecoveryRetryPreservesInstallRequestAndSelectsRetryOperation()
      async throws
    {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let submitter = RecordingHandoffSubmitter(
        transcript: fixture.executionTranscript
      )
      let process = ClosedEngineHandoffProcess(
        assets: fixture.assets,
        handoffDirectory: fixture.handoffDirectory,
        submitter: submitter,
        authorization: try machineOwnerAuthorization(),
        operation: .retryRecoveryAuthorization,
        restoreImage: fixture.restoreImage,
        recoveryTemplate: nil
      )

      _ = try await ClosedEngineProcessAdapter().execute(
        fixture.request,
        approval: fixture.approval,
        authorization: GrantedEngineAuthorization(),
        process: process
      )

      let operation = await submitter.operation
      let recordedSnapshot = await submitter.snapshot
      let snapshot = try XCTUnwrap(recordedSnapshot)
      let request = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: snapshot.request)
          as? [String: Any]
      )
      XCTAssertEqual(operation, .retryRecoveryAuthorization)
      XCTAssertEqual(request["operation"] as? String, "install")
    }

    func testSymlinkedPayloadStopsBeforeSubmission() async throws {
      let fixture = try makeFixture(symlinkPayload: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let submitter = RecordingHandoffSubmitter(
        transcript: fixture.executionTranscript
      )

      await assertThrows(
        try await ClosedEngineProcessAdapter().execute(
          fixture.request,
          approval: fixture.approval,
          authorization: GrantedEngineAuthorization(),
          process: ClosedEngineHandoffProcess(
            assets: fixture.assets,
            handoffDirectory: fixture.handoffDirectory,
            submitter: submitter,
            authorization: try machineOwnerAuthorization(),
            restoreImage: fixture.restoreImage,
            recoveryTemplate: nil
          )
        )
      ) {
        XCTAssertEqual(
          ($0 as? InstallerPreSubmissionFailure)?.underlying as? ClosedEngineHandoffError,
          .unsafeArtifact("payload")
        )
      }
      let submissionCount = await submitter.submissionCount
      XCTAssertEqual(submissionCount, 0)
    }

    private func makeFixture(
      corruptPayload: Bool = false,
      symlinkPayload: Bool = false,
      replace: Bool = false,
      reinstall: Bool = false
    ) throws -> HandoffFixture {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "aurora-handoff-tests-\(UUID().uuidString.lowercased())",
        isDirectory: true
      )
      try FileManager.default.createDirectory(
        at: root,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
      )
      let handoffDirectory = root.appendingPathComponent(
        "handoffs",
        isDirectory: true
      )
      try FileManager.default.createDirectory(
        at: handoffDirectory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
      )

      let metadata = Data("metadata".utf8)
      let payload = Data("payload".utf8)
      let restoreImageBytes = Data("signed decoder".utf8)
      let restoreImage = root.appendingPathComponent("Helpers/\(RestoreImageHelper.fileName)")
      try FileManager.default.createDirectory(
        at: restoreImage.deletingLastPathComponent(), withIntermediateDirectories: false)
      try restoreImageBytes.write(to: restoreImage)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: restoreImage.path)
      let metadataArtifact = try artifact(
        role: "metadata",
        name: "installer-data.json",
        data: metadata
      )
      let payloadArtifact = try artifact(
        role: "payload",
        name: "aurora.img.zst",
        data: payload
      )
      let metadataURL = root.appendingPathComponent(metadataArtifact.fileName)
      let payloadURL = root.appendingPathComponent(payloadArtifact.fileName)
      try writePrivate(metadata, to: metadataURL)
      if symlinkPayload {
        let target = root.appendingPathComponent("payload-target")
        try writePrivate(payload, to: target)
        try FileManager.default.createSymbolicLink(
          at: payloadURL,
          withDestinationURL: target
        )
      } else {
        try writePrivate(corruptPayload ? Data("payloab".utf8) : payload, to: payloadURL)
      }

      let delivery = PinnedInstallerDelivery(
        metadata: metadataArtifact,
        payload: payloadArtifact
      )
      let record = PinnedInstallerRecord(
        deviceIdentifier: "apple,j314s",
        asahiInstallerTag: "v0.9.0",
        asahiInstallerRevision: String(repeating: "a", count: 40),
        asahiInstallerDataRevision: String(repeating: "b", count: 40),
        downstreamRevision: String(repeating: "c", count: 40),
        engineVersion: NativeExecutionIdentity.version,
        engineDigest: NativeExecutionIdentity.digest,
        metadataDigest: metadataArtifact.expectedDigest,
        payloadDigest: payloadArtifact.expectedDigest,
        evidenceRevision: "evidence-handoff",
        delivery: delivery
      )
      let catalog = catalogPayload(
        record: record,
        metadata: metadataArtifact,
        payload: payloadArtifact
      )
      let privateKey = Curve25519.Signing.PrivateKey()
      let signature = try privateKey.signature(for: catalog)
      let publicKey = privateKey.publicKey.rawRepresentation
      let trustRoot = try AppOwnedTrustRoot(
        rawRepresentation: publicKey,
        expectedFingerprint: digest(publicKey)
      )
      let catalogIdentity = try AcceptedCatalogIdentity(
        sequence: 40,
        payloadDigest: digest(catalog)
      )
      let transcript = transcript(
        candidateKind: reinstall ? "reinstall" : replace ? "replace" : "free",
        metadataDigest: record.metadataDigest,
        payloadDigest: record.payloadDigest
      )
      let request = ClosedEngineCandidateRequest(
        planningTranscript: transcript.planning,
        catalogPayload: catalog,
        catalogSignature: signature,
        trustRoot: trustRoot,
        validationTime: now
      )
      let identity = try ClosedEngineProcessAdapter().candidateIdentity(
        for: request
      )
      let assets = PreparedInstallerAssets(
        catalogIdentity: catalogIdentity,
        installer: record,
        metadata: StagedInstallerArtifact(
          artifact: metadataArtifact,
          fileURL: metadataURL,
          reusedExistingFile: false
        ),
        payload: StagedInstallerArtifact(
          artifact: payloadArtifact,
          fileURL: payloadURL,
          reusedExistingFile: false
        )
      )
      return HandoffFixture(
        root: root,
        handoffDirectory: handoffDirectory,
        request: request,
        approval: CandidateBoundPlanApproval(
          identity: identity,
          approvedBindingDigest: identity.bindingDigest
        ),
        assets: assets,
        executionTranscript: transcript.execution,
        planDigest: transcript.planDigest,
        metadata: metadata,
        payload: payload,
        restoreImage: restoreImage,
        restoreImageBytes: restoreImageBytes
      )
    }

    private func artifact(
      role: String,
      name: String,
      data: Data
    ) throws -> PinnedInstallerArtifact {
      try PinnedInstallerArtifact(
        role: role,
        sourceURL: URL(
          string: "https://downloads.example.com/\(name)"
        )!,
        fileName: name,
        expectedDigest: digest(data),
        expectedSizeBytes: UInt64(data.count)
      )
    }

    private func catalogPayload(
      record: PinnedInstallerRecord,
      metadata: PinnedInstallerArtifact,
      payload: PinnedInstallerArtifact
    ) -> Data {
      let issued = ISO8601DateFormatter().string(
        from: now.addingTimeInterval(-3_600)
      )
      let expires = ISO8601DateFormatter().string(
        from: now.addingTimeInterval(86_400)
      )
      return Data(
        """
        {"schemaVersion":5,"sequence":40,"issuedAt":"\(issued)","expiresAt":"\(expires)","models":[{"deviceIdentifier":"\(record.deviceIdentifier)","status":"enabled","asahiInstallerTag":"\(record.asahiInstallerTag)","asahiInstallerRevision":"\(record.asahiInstallerRevision)","asahiInstallerDataRevision":"\(record.asahiInstallerDataRevision)","downstreamRevision":"\(record.downstreamRevision)","metadataDigest":"\(record.metadataDigest)","payloadDigest":"\(record.payloadDigest)","evidenceRevision":"\(record.evidenceRevision)","metadataArtifact":{"sourceURL":"\(metadata.sourceURL.absoluteString)","fileName":"\(metadata.fileName)","sizeBytes":\(metadata.expectedSizeBytes)},"payloadArtifact":{"sourceURL":"\(payload.sourceURL.absoluteString)","fileName":"\(payload.fileName)","sizeBytes":\(payload.expectedSizeBytes)}}]}
        """.utf8
      )
    }

    func testOnlyAFullyInstalledSystemLetsTheHelperRetireAfterItsJob() throws {
      func snapshot(_ kind: String, phase: InstallerJobPhase = .succeeded) -> InstallerJobSnapshot {
        let built = transcript(
          candidateKind: kind, metadataDigest: digest(Data("metadata".utf8)),
          payloadDigest: digest(Data("payload".utf8)))
        return InstallerJobSnapshot(
          identifier: UUID(), bindingDigest: String(repeating: "a", count: 64),
          selection: AuroraInstallationSelection(), phase: phase, plan: nil,
          transcript: built.execution, installConf: nil, failure: nil, journal: Data(),
          journalOffset: 0, recoveryAttempt: nil, recoveryRetryAvailable: false,
          startOverAvailable: nil)
      }
      let handoff = snapshot("free")
      XCTAssertEqual(
        try AppleInstallerTrustCore().validateEngineTranscript(XCTUnwrap(handoff.transcript))
          .completion, .awaitingRecovery)
      XCTAssertFalse(handoff.endsHelperWork, "The Recovery handoff still needs the helper.")
      let installed = snapshot("reinstall")
      XCTAssertEqual(
        try AppleInstallerTrustCore().validateEngineTranscript(XCTUnwrap(installed.transcript))
          .completion, .installed)
      XCTAssertTrue(installed.endsHelperWork)
      XCTAssertFalse(snapshot("reinstall", phase: .failed).endsHelperWork)
    }

    func testOnlyAnUnfinishedFreshInstallationNamesItsSpaceForRemoval() throws {
      func space(
        _ kind: String, phase: InstallerJobPhase = .interrupted, started: Bool = true,
        finished: Bool = false, readFrom: UInt64 = 0
      ) -> Range<UInt64>? {
        let built = transcript(
          candidateKind: kind, metadataDigest: digest(Data("metadata".utf8)),
          payloadDigest: digest(Data("payload".utf8)))
        let event =
          #"{"schema_version":1,"sequence":4,"type":"event","payload":{"plan_digest":"\#(built.planDigest)","name":"apfs_preparation_started"}}"#
          + "\n"
        let journal =
          finished ? built.execution : started ? built.planning + Data(event.utf8) : built.planning
        return InstallerJobSnapshot(
          identifier: UUID(), bindingDigest: String(repeating: "a", count: 64),
          selection: AuroraInstallationSelection(), phase: phase, plan: nil, transcript: nil,
          installConf: nil, failure: nil, journal: journal,
          journalOffset: readFrom + UInt64(journal.count),
          recoveryAttempt: nil, recoveryRetryAvailable: false, startOverAvailable: true
        ).unfinishedInstallationSpace
      }
      XCTAssertEqual(space("free"), 2000..<3000)
      XCTAssertEqual(space("resize"), 2000..<3000)
      XCTAssertEqual(space("free", phase: .failed), 2000..<3000)
      for phase in [InstallerJobPhase.preparing, .running, .succeeded] {
        XCTAssertNil(space("free", phase: phase))
      }
      XCTAssertNil(space("free", started: false), "Nothing was created yet.")
      XCTAssertNil(space("free", finished: true))
      XCTAssertNil(space("free", readFrom: 1), "Only a journal read from its start counts.")
      // A Reset's space holds the person's own Linux.
      XCTAssertNil(space("reinstall"))
      XCTAssertNil(space("replace"))
    }

    /// The helper and the app together, with a journal on disk: after a restart
    /// the app must learn which space the cut installation had.
    func testAfterARestartTheHelpersAnswerNamesTheSpaceOfACutInstallation() throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      defer { try? FileManager.default.removeItem(at: root) }
      let request = InstallerJobStartRequest(
        ticket: try InstallerJobTicket(
          bindingDigest: "sha256:" + String(repeating: "a", count: 64),
          selection: AuroraInstallationSelection(distribution: .fedora, desktop: .gnome)),
        operation: "install",
        installConf: try InstallConf(encrypt: true, lane: "stable", bootMode: .dualBoot)
          .serializedData)
      let built = transcript(
        candidateKind: "resize", metadataDigest: digest(Data("metadata".utf8)),
        payloadDigest: digest(Data("payload".utf8)))
      let packageURL = root.appendingPathComponent(
        "imported-handoff-" + UUID().uuidString.lowercased())
      try FileManager.default.createDirectory(
        at: packageURL, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      let first = InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
      XCTAssertTrue(try first.begin(request, initiatingUID: 501))
      try first.admitted(
        request.ticket.identifier,
        package: ImportedEngineHandoffPackage(
          packageURL: packageURL, manifestURL: packageURL, requestURL: packageURL,
          identityURL: packageURL, metadataURL: packageURL, payloadURL: packageURL,
          bindingDigest: request.ticket.bindingDigest, planDigest: built.planDigest,
          deviceIdentifier: "apple,j413", storeIdentifier: "disk0"))
      let event =
        #"{"schema_version":1,"sequence":4,"type":"event","payload":{"plan_digest":"\#(built.planDigest)","name":"apfs_preparation_started"}}"#
        + "\n"
      let journalURL = try XCTUnwrap(
        EngineJournalLocator.journalURL(
          workingDirectory: root, bindingDigest: request.ticket.bindingDigest))
      try FileManager.default.createDirectory(
        at: journalURL.deletingLastPathComponent(), withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      XCTAssertTrue(
        FileManager.default.createFile(
          atPath: journalURL.path, contents: built.planning + Data(event.utf8),
          attributes: [.posixPermissions: 0o600]))
      let restarted = InstallerJobRegistry(workingDirectory: root, work: HelperWorkState())
      let whole = try restarted.status(
        InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0), initiatingUID: 501)
      XCTAssertEqual(whole.phase, .interrupted)
      XCTAssertEqual(whole.unfinishedInstallationSpace, 2000..<3000)
      let rest = try restarted.status(
        InstallerJobStatusRequest(ticket: request.ticket, journalOffset: whole.journalOffset),
        initiatingUID: 501)
      XCTAssertNil(rest.unfinishedInstallationSpace)
    }

    private func transcript(
      candidateKind: String,
      metadataDigest: String,
      payloadDigest: String
    ) -> HandoffTranscript {
      let identityDigest = "sha256:" + String(repeating: "9", count: 64)
      let identityBoundKind = ["replace", "reinstall"].contains(candidateKind)
      // A resize takes its space from the end of a larger container.
      let resize = candidateKind == "resize"
      let (offset, length, minimumContainerBytes) = resize ? (1000, 2000, 500) : (2000, 1000, 0)
      var layoutFields = ["disk0", candidateKind, "disk0s3", String(offset), String(length)]
      if identityBoundKind {
        layoutFields.append(identityDigest)
      }
      let layoutDigest = lengthPrefixedDigest(layoutFields, prefix: "sha256:")
      let humanSteps =
        candidateKind == "reinstall"
        ? ["authenticateMachineOwner"]
        : ["enterOneTrueRecovery", "authenticateMachineOwner"]
      var planFields = [
        "apple,j314s", "disk0", layoutDigest, candidateKind, "disk0s3",
        "2000", "1000", NativeExecutionIdentity.version, NativeExecutionIdentity.digest,
        metadataDigest, payloadDigest,
      ]
      planFields.append(humanSteps.joined(separator: ","))
      let planDigest = lengthPrefixedDigest(
        planFields,
        prefix: ""
      )
      let identityInventoryField =
        identityBoundKind
        ? ",\"identity_digest\":\"\(identityDigest)\""
        : ""
      let minimumInstallBytes =
        candidateKind == "reinstall"
        ? 1000 : candidateKind == "replace" ? 800 : 100
      let humanStepsJSON =
        candidateKind == "reinstall"
        ? "[\"authenticateMachineOwner\"]"
        : "[\"enterOneTrueRecovery\",\"authenticateMachineOwner\"]"
      let records = [
        #"{"schema_version":1,"sequence":1,"type":"inspection","payload":{"device_identifier":"apple,j314s","support":"supported"}}"#,
        #"{"schema_version":1,"sequence":2,"type":"inventory","payload":{"layout_digest":"\#(layoutDigest)","system_store_identifier":"disk0","candidates":[{"kind":"\#(candidateKind)","source_identifier":"disk0s3","offset_bytes":\#(offset),"length_bytes":\#(length),"minimum_install_bytes":\#(minimumInstallBytes),"minimum_container_bytes":\#(minimumContainerBytes)\#(identityInventoryField)}]}}"#,
        #"{"schema_version":1,"sequence":3,"type":"plan","payload":{"plan_digest":"\#(planDigest)","device_identifier":"apple,j314s","store_identifier":"disk0","layout_digest":"\#(layoutDigest)","candidate_kind":"\#(candidateKind)","source_identifier":"disk0s3","offset_bytes":2000,"length_bytes":1000,"engine_version":"\#(NativeExecutionIdentity.version)","engine_digest":"\#(NativeExecutionIdentity.digest)","metadata_digest":"\#(metadataDigest)","payload_digest":"\#(payloadDigest)","required_human_steps":\#(humanStepsJSON)}}"#,
      ]
      let planning = Data((records.joined(separator: "\n") + "\n").utf8)
      let outcome = candidateKind == "reinstall" ? "installed" : "awaiting_recovery"
      let completion =
        #"{"schema_version":1,"sequence":4,"type":"completion","payload":{"plan_digest":"\#(planDigest)","outcome":"\#(outcome)"}}"#
      let execution = Data(
        (records.joined(separator: "\n") + "\n" + completion + "\n").utf8
      )
      return HandoffTranscript(
        planning: planning,
        execution: execution,
        planDigest: planDigest
      )
    }

    private func writePrivate(_ data: Data, to url: URL) throws {
      try data.write(to: url, options: .withoutOverwriting)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o400],
        ofItemAtPath: url.path
      )
    }

    private func digest(_ data: Data) -> String {
      "sha256:"
        + SHA256.hash(data: data)
        .map { String(format: "%02x", $0) }
        .joined()
    }

    private func lengthPrefixedDigest(
      _ fields: [String],
      prefix: String
    ) -> String {
      let canonical =
        fields
        .map { "\($0.utf8.count):\($0)" }
        .joined(separator: "|")
      return prefix
        + SHA256.hash(data: Data(canonical.utf8))
        .map { String(format: "%02x", $0) }
        .joined()
    }

    private func machineOwnerAuthorization() throws
      -> MachineOwnerAuthorization
    {
      try MachineOwnerAuthorization(
        username: "mina",
        password: Data("owner-password".utf8)
      )
    }
  }

  private struct GrantedEngineAuthorization: EngineExecutionAuthorizing {
    func decision(
      for invocation: ClosedEngineInvocation
    ) async -> EngineAuthorizationDecision {
      .granted
    }
  }

  private actor RecordingHandoffSubmitter: EngineHandoffSubmitting {
    private let transcript: Data
    private(set) var submissionCount = 0
    private(set) var snapshot: HandoffSnapshot?
    private(set) var operation: EngineHandoffOperation?

    init(transcript: Data) {
      self.transcript = transcript
    }

    func submit(
      _ handoff: PreparedEngineHandoff,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation
    ) async throws -> Data {
      submissionCount += 1
      self.operation = operation
      snapshot = try HandoffSnapshot(handoff: handoff)
      return transcript
    }
  }

  private struct HandoffSnapshot: Sendable {
    let packageURL: URL
    let packageMode: mode_t
    let fileModes: [mode_t]
    let manifest: Data
    let request: Data
    let identity: Data
    let metadata: Data
    let payload: Data
    let packageFileNames: [String]
    let restoreImage: Data
    let restoreImageMode: mode_t
    let customStage1: Data?
    let customStage1Mode: mode_t?

    init(handoff: PreparedEngineHandoff) throws {
      packageURL = handoff.packageURL
      packageMode = try Self.mode(handoff.packageURL)
      let files = [
        handoff.manifestURL,
        handoff.requestURL,
        handoff.identityURL,
        handoff.metadataURL,
        handoff.payloadURL,
      ]
      fileModes = try files.map(Self.mode)
      manifest = try Data(contentsOf: handoff.manifestURL)
      request = try Data(contentsOf: handoff.requestURL)
      identity = try Data(contentsOf: handoff.identityURL)
      metadata = try Data(contentsOf: handoff.metadataURL)
      payload = try Data(contentsOf: handoff.payloadURL)
      packageFileNames = try FileManager.default.contentsOfDirectory(
        atPath: handoff.packageURL.path
      ).sorted()
      restoreImage = try Data(contentsOf: handoff.restoreImageURL)
      restoreImageMode = try Self.mode(handoff.restoreImageURL)
      let custom = handoff.packageURL.appendingPathComponent(
        MachOBootObject.customStage1FileName)
      customStage1 = try? Data(contentsOf: custom)
      customStage1Mode = customStage1 == nil ? nil : try Self.mode(custom)
    }

    private static func mode(_ url: URL) throws -> mode_t {
      var status = stat()
      guard lstat(url.path, &status) == 0 else {
        throw CocoaError(.fileReadUnknown)
      }
      return status.st_mode & 0o777
    }
  }

  private struct HandoffFixture {
    let root: URL
    let handoffDirectory: URL
    let request: ClosedEngineCandidateRequest
    let approval: CandidateBoundPlanApproval
    let assets: PreparedInstallerAssets
    let executionTranscript: Data
    let planDigest: String
    let metadata: Data
    let payload: Data
    let restoreImage: URL
    let restoreImageBytes: Data
  }

  private struct HandoffTranscript {
    let planning: Data
    let execution: Data
    let planDigest: String
  }

  private func assertThrows<T>(
    _ expression: @autoclosure () async throws -> T,
    handler: (any Error) -> Void
  ) async {
    do {
      _ = try await expression()
      XCTFail("Expected expression to throw")
    } catch {
      handler(error)
    }
  }
#endif
