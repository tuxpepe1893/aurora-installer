#if os(macOS)
  import CryptoKit
  import Foundation
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  final class NativeInstallerExecutorTests: XCTestCase {
    private struct FixtureNativeHandoff: NativeRecoveryHandoffExecuting {
      func execute(
        package: ImportedEngineHandoffPackage, journal: URL,
        authorization: MachineOwnerAuthorization, requirement: String, fullReadback: Bool
      ) async throws -> Data {
        try Data(
          contentsOf: package.packageURL.deletingLastPathComponent()
            .appendingPathComponent("native-transcript.jsonl"))
      }
    }

    private struct RefusingPreservedReinstall: NativePreservedReinstallExecuting {
      func execute(
        _ package: ImportedEngineHandoffPackage, journal: URL,
        authorization: MachineOwnerAuthorization, installConf: InstallConf
      ) async throws -> Data {
        throw NativeInstallerExecutionError.nativeReinstallUnavailable
      }
    }

    private struct FirmwareTooOldPreservedReinstall: NativePreservedReinstallExecuting {
      func execute(
        _ package: ImportedEngineHandoffPackage, journal: URL,
        authorization: MachineOwnerAuthorization, installConf: InstallConf
      ) async throws -> Data {
        throw NativeFirmwareSelectionError.macOSUpdateRequired(version: "14.8.3")
      }
    }

    private struct MultiDeviceRootPreservedReinstall: NativePreservedReinstallExecuting {
      func execute(
        _ package: ImportedEngineHandoffPackage, journal: URL,
        authorization: MachineOwnerAuthorization, installConf: InstallConf
      ) async throws -> Data {
        throw NativePreservedInstallError.multiDeviceRoot(
          rootIdentifier: "disk0s7", deviceCount: 2, peerIdentifiers: ["disk0s3"])
      }
    }

    private struct MarkerPreservedReinstall: NativePreservedReinstallExecuting {
      let marker: URL
      func execute(
        _ package: ImportedEngineHandoffPackage, journal: URL,
        authorization: MachineOwnerAuthorization, installConf: InstallConf
      ) async throws -> Data {
        try installConf.serializedData.write(to: marker)
        return Data("native preserved transcript\n".utf8)
      }
    }

    func testPreservedReinstallCannotFallThroughToFreshDiskExecution()
      async throws
    {
      let fixture = try makeFixture(installationIntent: .reinstall)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let executor = fixtureExecutor(effectiveUserID: { 0 })
      await assertThrowsErrorAsync(
        try await executor.execute(
          fixture.package, authorization: try machineOwnerAuthorization())
      ) {
        XCTAssertEqual(
          $0 as? NativeInstallerExecutionError, .nativeReinstallUnavailable)
      }
    }

    func testPreservedReinstallUsesItsNativeCoordinator() async throws {
      let fixture = try makeFixture(installationIntent: .reinstall)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let marker = fixture.root.appendingPathComponent("preserved")
      let executor = fixtureExecutor(
        effectiveUserID: { 0 },
        preservedReinstall: MarkerPreservedReinstall(marker: marker))
      let configuration = try InstallConf(encrypt: true, lane: "stable")
      let result = try await executor.execute(
        fixture.package, authorization: try machineOwnerAuthorization(),
        operation: .install, installConf: configuration)
      XCTAssertEqual(result, Data("native preserved transcript\n".utf8))
      XCTAssertEqual(try Data(contentsOf: marker), configuration.serializedData)
    }

    func testPreservedReinstallOnOlderFirmwareNamesTheMacOSToInstall() async throws {
      let fixture = try makeFixture(installationIntent: .reinstall)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let executor = fixtureExecutor(
        effectiveUserID: { 0 }, preservedReinstall: FirmwareTooOldPreservedReinstall())
      await assertThrowsErrorAsync(
        try await executor.execute(
          fixture.package, authorization: try machineOwnerAuthorization(),
          operation: .install, installConf: try InstallConf(encrypt: true, lane: "stable"))
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          XCTFail("Expected typed firmware refusal")
          return
        }
        XCTAssertEqual(report.notice.reason, .macOSUpdateRequired)
        XCTAssertTrue(report.notice.diskUnchanged)
        XCTAssertEqual(report.notice.summary, "This Mac needs macOS 14.8.3 or later.")
      }
    }

    func testPreservedReinstallRefusesMultiDeviceBtrfsRootWithDiskUnchanged() async throws {
      let fixture = try makeFixture(installationIntent: .reinstall)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let executor = fixtureExecutor(
        effectiveUserID: { 0 }, preservedReinstall: MultiDeviceRootPreservedReinstall())
      await assertThrowsErrorAsync(
        try await executor.execute(
          fixture.package, authorization: try machineOwnerAuthorization(),
          operation: .install, installConf: try InstallConf(encrypt: true, lane: "stable"))
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          XCTFail("Expected typed multi-device Btrfs refusal")
          return
        }
        XCTAssertEqual(report.notice.reason, .unclassified)
        XCTAssertTrue(report.notice.diskUnchanged)
        XCTAssertTrue(report.notice.summary.contains("disk0s7"), report.notice.summary)
        XCTAssertTrue(report.notice.summary.contains("2-device Btrfs"), report.notice.summary)
        XCTAssertTrue(report.notice.summary.contains("disk0s3"), report.notice.summary)
        XCTAssertTrue(report.notice.summary.contains("Partitions"), report.notice.summary)
        XCTAssertLessThanOrEqual(
          report.notice.summary.count, EngineFailureNotice.maximumSummaryCharacters)
      }
    }

    private struct FirmwareMarker: NativeFirmwarePreparing {
      let url: URL
      func prepare(deviceIdentifier: String, in workingDirectory: URL) async throws -> URL? {
        try Data("prepared".utf8).write(to: url)
        return nil
      }
    }
    private struct RawFirmwareFixture: NativeFirmwarePreparing {
      let url: URL
      func prepare(deviceIdentifier: String, in workingDirectory: URL) async throws -> URL? {
        try FileManager.default.createDirectory(
          at: url, withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700])
        return url
      }
    }
    private struct ConvertedPeripheralFixture: NativePeripheralPreparing {
      let url: URL
      func prepare(package: ImportedEngineHandoffPackage, rawDirectory: URL) async throws
        -> PreparedNativePeripheralInputs
      {
        try FileManager.default.createDirectory(
          at: url, withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700])
        return try PreparedNativePeripheralInputs(
          directory: url, recipeSHA256: String(repeating: "a", count: 64), owner: geteuid())
      }
    }

    private struct NoNativeESPFixture: NativeESPFilesPreparing {
      func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
        any NativeESPFilesExecuting
      )? { nil }
    }

    private struct FailingNativePartitionsFixture: NativeOSPartitionsPreparing {
      func preflight(_ package: ImportedEngineHandoffPackage) throws
        -> any NativeOSPartitionsExecuting
      { throw NativeHandoffValidationError.invalidTarget }
    }

    private struct FailingNativeImagesFixture: NativePayloadImagesPreparing {
      func preflight(_ package: ImportedEngineHandoffPackage) async throws
        -> any NativePayloadImagesExecuting
      { throw NativeHandoffValidationError.invalidTarget }
    }

    private struct NativeESPFixture: NativeESPFilesPreparing, NativeESPFilesExecuting {
      let marker: URL
      let images: URL
      var requiresNativeFinishing = false
      var expandedStage1Bytes: UInt64? = nil
      func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
        any NativeESPFilesExecuting
      )? { self }
      func prepare(
        journal: URL, authorization: MachineOwnerAuthorization,
        sourceBootstrap: NativeSourceBootstrap
      ) async throws {
        guard FileManager.default.fileExists(atPath: images.path) else {
          throw NativeHandoffValidationError.invalidTarget
        }
        try Data("ESP prepared".utf8).write(to: marker)
      }
    }

    private struct NativeFinishingFixture: NativeInstallationFinishingPreparing,
      NativeInstallationFinishing
    {
      let esp: URL
      let marker: URL
      func preflight(
        package: ImportedEngineHandoffPackage, stub: NativeStubFilePlan?,
        peripherals: PreparedNativePeripheralInputs?
      ) throws -> (any NativeInstallationFinishing)? { self }
      func prepare(
        journal: URL, authorization: MachineOwnerAuthorization,
        sourceBootstrap: NativeSourceBootstrap, recovery: PreparedNativeRecoveryTemplate,
        bootMode _: BootMode,
        remotePrefetch _: NativeVendorFirmware.RemotePrefetch?
      ) async throws {
        guard FileManager.default.fileExists(atPath: esp.path) else {
          throw NativeHandoffValidationError.invalidTarget
        }
        try Data("native finishing".utf8).write(to: marker)
      }
    }

    func testCompleteNativeClosureRunsEveryStageAndTheNativeHandoff() async throws {
      let fixture = try makeFixture(
        transcript: NativeAdmissionTestData.journal(stages: 2))
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let apfs = fixture.root.appendingPathComponent("apfs")
      let files = fixture.root.appendingPathComponent("files")
      let partitions = fixture.root.appendingPathComponent("partitions")
      let images = fixture.root.appendingPathComponent("images")
      let esp = fixture.root.appendingPathComponent("esp")
      let finished = fixture.root.appendingPathComponent("finished")
      let legacyESP = NativeESPFixture(
        marker: esp, images: images, requiresNativeFinishing: true)
      let executor = fixtureExecutor(
        effectiveUserID: { 0 }, apfsPreparer: NativeAPFSFixture(marker: apfs),
        stubFilesPreparer: NativeFilesFixture(marker: files, apfs: apfs),
        osPartitionsPreparer: NativePartitionsFixture(marker: partitions, files: files),
        payloadImagesPreparer: NativeImagesFixture(marker: images, partitions: partitions),
        espFilesPreparer: legacyESP,
        installationFinisher: NativeFinishingFixture(esp: esp, marker: finished))
      let transcript = try await executor.execute(
        fixture.package, authorization: machineOwnerAuthorization())
      _ = try AppleInstallerTrustCore().validateEngineTranscript(transcript)
      XCTAssertTrue(FileManager.default.fileExists(atPath: finished.path))
    }

    func testEveryIncompleteNativeClosureRefusesBeforeDiskMutation()
      async throws
    {
      for missing in ["apfs", "stub", "partitions", "images", "esp", "finish"] {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let apfs = fixture.root.appendingPathComponent("apfs")
        let files = fixture.root.appendingPathComponent("files")
        let partitions = fixture.root.appendingPathComponent("partitions")
        let images = fixture.root.appendingPathComponent("images")
        let esp = fixture.root.appendingPathComponent("esp")
        let finished = fixture.root.appendingPathComponent("finished")
        let apfsPreparer: any NativeAPFSPreparing =
          missing == "apfs" ? NoNativeAPFSFixture() : NativeAPFSFixture(marker: apfs)
        let stubPreparer: any NativeStubFilesPreparing =
          missing == "stub"
          ? NoNativeStubFilesFixture()
          : NativeFilesFixture(marker: files, apfs: apfs)
        let partitionsPreparer: any NativeOSPartitionsPreparing =
          missing == "partitions"
          ? FailingNativePartitionsFixture()
          : NativePartitionsFixture(marker: partitions, files: files)
        let imagesPreparer: any NativePayloadImagesPreparing =
          missing == "images"
          ? FailingNativeImagesFixture()
          : NativeImagesFixture(marker: images, partitions: partitions)
        let espPreparer: any NativeESPFilesPreparing =
          missing == "esp"
          ? NoNativeESPFixture()
          : NativeESPFixture(marker: esp, images: images, requiresNativeFinishing: true)
        let finisher: any NativeInstallationFinishingPreparing =
          missing == "finish"
          ? NativeInstallationFinisher(enabled: false)
          : NativeFinishingFixture(esp: esp, marker: finished)
        let executor = fixtureExecutor(
          effectiveUserID: { 0 }, apfsPreparer: apfsPreparer,
          stubFilesPreparer: stubPreparer, osPartitionsPreparer: partitionsPreparer,
          payloadImagesPreparer: imagesPreparer, espFilesPreparer: espPreparer,
          installationFinisher: finisher)

        await assertThrowsErrorAsync(
          try await executor.execute(fixture.package, authorization: machineOwnerAuthorization())
        ) {
          guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError
          else { return XCTFail("Expected a native preflight failure for \(missing)") }
          XCTAssertEqual(report.notice.reason, .planIntegrity)
          XCTAssertTrue(report.notice.diskUnchanged)
          // Each refusal names its own stage instead of one shared sentence.
          let expected = [
            "apfs": "This installer has no disk preparation step for this plan.",
            "stub": "This installer has no macOS boot files step for this plan.",
            "partitions":
              "The Linux partition check refused the approved plan "
              + "(NativeHandoffValidationError.invalidTarget).",
            "images":
              "The Linux image check refused the approved plan "
              + "(NativeHandoffValidationError.invalidTarget).",
            "esp": "This installer has no EFI partition step for this plan.",
            "finish": "This installer has no firmware and Recovery step for this plan.",
          ][missing]
          XCTAssertEqual(report.notice.summary, expected, missing)
          XCTAssertFalse(report.notice.summary.contains("verified release"), missing)
        }
        for marker in [apfs, files, partitions, images, esp, finished] {
          XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        }
      }
    }

    func testLegacyESPWithoutNativeFinishingRefusesBeforeDiskChanges() async throws {
      let fixture = try makeFixture(
        transcript: NativeAdmissionTestData.journal())
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let apfs = fixture.root.appendingPathComponent("apfs")
      let files = fixture.root.appendingPathComponent("files")
      let partitions = fixture.root.appendingPathComponent("partitions")
      let images = fixture.root.appendingPathComponent("images")
      let esp = fixture.root.appendingPathComponent("esp")
      let legacyESP = NativeESPFixture(
        marker: esp, images: images, requiresNativeFinishing: true)
      let executor = fixtureExecutor(
        effectiveUserID: { 0 }, apfsPreparer: NativeAPFSFixture(marker: apfs),
        stubFilesPreparer: NativeFilesFixture(marker: files, apfs: apfs),
        osPartitionsPreparer: NativePartitionsFixture(marker: partitions, files: files),
        payloadImagesPreparer: NativeImagesFixture(marker: images, partitions: partitions),
        espFilesPreparer: legacyESP)
      do {
        _ = try await executor.execute(fixture.package, authorization: machineOwnerAuthorization())
        XCTFail("Legacy ESP reached disk execution")
      } catch let NativeInstallerExecutionError.engineFailed(report) {
        XCTAssertEqual(report.notice.reason, .planIntegrity)
        XCTAssertTrue(report.notice.diskUnchanged)
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: apfs.path))
    }

    func testRequiredNativeClosureRefusesMissingStageBeforeDisk() async throws {
      let fixture = try makeFixture(
        transcript: NativeAdmissionTestData.journal())
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let marker = fixture.root.appendingPathComponent("finished")
      let executor = fixtureExecutor(
        effectiveUserID: { 0 },
        installationFinisher: NativeFinishingFixture(esp: marker, marker: marker))
      do {
        _ = try await executor.execute(fixture.package, authorization: machineOwnerAuthorization())
        XCTFail("Missing native stages reached execution")
      } catch let NativeInstallerExecutionError.engineFailed(report) {
        XCTAssertEqual(report.notice.reason, .planIntegrity)
        XCTAssertTrue(report.notice.diskUnchanged)
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testDisabledNativeFinisherRefusesFreshInstallation() async throws {
      let fixture = try makeFixture(transcript: NativeAdmissionTestData.journal())
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let executor = fixtureExecutor(
        effectiveUserID: { 0 },
        installationFinisher: NativeInstallationFinisher(enabled: false))
      do {
        _ = try await executor.execute(fixture.package, authorization: machineOwnerAuthorization())
        XCTFail("Fresh installation ran without native finishing")
      } catch let NativeInstallerExecutionError.engineFailed(report) {
        XCTAssertEqual(report.notice.reason, .planIntegrity)
        XCTAssertTrue(report.notice.diskUnchanged)
      }
    }

    private struct NativeImagesFixture: NativePayloadImagesPreparing, NativePayloadImagesExecuting {
      var marker: URL? = nil
      var partitions: URL? = nil
      func preflight(_ package: ImportedEngineHandoffPackage) async throws
        -> any NativePayloadImagesExecuting
      { self }
      func prepare(
        journal: URL, authorization: MachineOwnerAuthorization,
        sourceBootstrap: NativeSourceBootstrap
      ) async throws {
        if let partitions {
          guard FileManager.default.fileExists(atPath: partitions.path) else {
            throw NativeRawImageError.invalidTarget
          }
        }
        if let marker { try Data("images prepared".utf8).write(to: marker) }
      }
    }

    private struct NativePartitionsFixture: NativeOSPartitionsPreparing, NativeOSPartitionsExecuting
    {
      var marker: URL? = nil
      var files: URL? = nil
      func preflight(_ package: ImportedEngineHandoffPackage) throws
        -> any NativeOSPartitionsExecuting
      { self }
      func prepare(
        journal: URL, authorization: MachineOwnerAuthorization,
        sourceBootstrap: NativeSourceBootstrap
      ) throws {
        if let files {
          guard FileManager.default.fileExists(atPath: files.path) else {
            throw NativeOSPartitionError.changedLayout
          }
        }
        if let marker { try Data("partitions prepared".utf8).write(to: marker) }
      }
    }

    private struct NoNativeStubFilesFixture: NativeStubFilesPreparing {
      func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
        any NativeStubFilesExecuting
      )? { nil }
    }

    private struct NoNativeAPFSFixture: NativeAPFSPreparing {
      func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
        any NativeAPFSExecuting
      )? { nil }
    }

    private struct NativeAPFSFixture: NativeAPFSPreparing, NativeAPFSExecuting {
      let marker: URL
      var recordMutation = false
      var retireCompleted = false
      func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
        any NativeAPFSExecuting
      )? { self }
      func retireCompletedJournalIfRemoved(_ package: ImportedEngineHandoffPackage, journal: URL)
        -> Bool
      {
        guard retireCompleted else { return false }
        do {
          let file = try NativeInstallJournalFile(
            url: journal, package: package, owner: geteuid())
          try file.transaction { try file.retire() }
          return true
        } catch {
          return false
        }
      }
      func prepareTarget(
        journal: URL, authorization: MachineOwnerAuthorization,
        sourceBootstrap: NativeSourceBootstrap
      ) throws {
        try Data("prepared".utf8).write(to: marker)
        if recordMutation {
          try NativeAdmissionTestData.journal(stages: 1).write(to: journal)
          let evidence = URL(fileURLWithPath: journal.path + ".apfs-target-prepared.evidence")
          try NativeAdmissionTestData.evidence.write(to: evidence)
          try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: evidence.path)
        }
      }
    }

    private struct NativeFilesFixture: NativeStubFilesPreparing, NativeStubFilesExecuting {
      let marker: URL
      let apfs: URL
      func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
        any NativeStubFilesExecuting
      )? { self }
      func prepare(
        journal: URL, authorization: MachineOwnerAuthorization,
        sourceBootstrap: NativeSourceBootstrap
      ) async throws {
        guard FileManager.default.fileExists(atPath: apfs.path) else {
          throw NativeStubFileError.invalidPlan
        }
        try Data("files prepared".utf8).write(to: marker)
      }
    }

    /// Every stage preflights, then the stub stage finds macOS short of the
    /// space it stages there.
    private struct ShortOfSpaceFilesFixture: NativeStubFilesPreparing, NativeStubFilesExecuting {
      var preflightError: (any Error & Sendable)? = nil
      var prepareError: (any Error & Sendable)? = nil
      var stagingError: (any Error & Sendable)? = nil
      var roomError: (any Error & Sendable)? = nil
      func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
        any NativeStubFilesExecuting
      )? {
        if let preflightError { throw preflightError }
        return self
      }
      func requireStagingSpace(journal: URL) throws {
        if let stagingError { throw stagingError }
      }
      func requireRoom(forExpandedStage1 bytes: UInt64) throws {
        if let roomError { throw roomError }
      }
      func prepare(
        journal: URL, authorization: MachineOwnerAuthorization,
        sourceBootstrap: NativeSourceBootstrap
      ) async throws {
        if let prepareError { throw prepareError }
      }
    }

    static let lowSpaceShortfall = MacOSFreeSpaceShortfall(
      requiredBytes: 11_474_183_473, availableBytes: 8_944_269_393)

    private func closureExecutor(
      _ fixture: PinnedExecutorFixture, files: ShortOfSpaceFilesFixture,
      recordMutation: Bool = false, expandedStage1: UInt64? = nil
    ) -> NativeInstallerExecutor {
      let apfs = fixture.root.appendingPathComponent("apfs")
      let partitions = fixture.root.appendingPathComponent("partitions")
      let images = fixture.root.appendingPathComponent("images")
      let esp = fixture.root.appendingPathComponent("esp")
      return fixtureExecutor(
        effectiveUserID: { 0 },
        apfsPreparer: NativeAPFSFixture(marker: apfs, recordMutation: recordMutation),
        stubFilesPreparer: files,
        osPartitionsPreparer: NativePartitionsFixture(marker: partitions, files: apfs),
        payloadImagesPreparer: NativeImagesFixture(marker: images, partitions: partitions),
        espFilesPreparer: NativeESPFixture(
          marker: esp, images: images, expandedStage1Bytes: expandedStage1),
        installationFinisher: NativeFinishingFixture(
          esp: esp, marker: fixture.root.appendingPathComponent("finished")))
    }

    func testAStubWithoutRoomForThePaddedStage1StopsBeforeAnyDiskChange() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let files = ShortOfSpaceFilesFixture(
        roomError: NativeStubFileError.noRoomForStage1(requiredBytes: 2, stubBytes: 1))
      await assertThrowsErrorAsync(
        try await closureExecutor(fixture, files: files, expandedStage1: 153_190_400).execute(
          fixture.package, authorization: try machineOwnerAuthorization())
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          return XCTFail("Expected a typed failure")
        }
        XCTAssertTrue(report.notice.diskUnchanged)
        XCTAssertTrue(report.notice.summary.contains("too small"), report.notice.summary)
      }
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("apfs").path))
    }

    func testAStagingShortfallIsReportedAsMacOSSpaceBeforeAnyDiskChange() async throws {
      for files in [
        // The check that runs once every stage has preflighted,
        ShortOfSpaceFilesFixture(stagingError: Self.lowSpaceShortfall),
        // and the cache's own floor while the stub plan is read.
        ShortOfSpaceFilesFixture(preflightError: Self.lowSpaceShortfall),
      ] {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await assertThrowsErrorAsync(
          try await closureExecutor(fixture, files: files).execute(
            fixture.package, authorization: try machineOwnerAuthorization())
        ) {
          guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
            return XCTFail("Expected a typed space failure")
          }
          XCTAssertEqual(report.notice.reason, .macOSSpaceRequired)
          XCTAssertTrue(report.notice.diskUnchanged)
          XCTAssertEqual(
            report.notice.summary,
            "macOS needs 11.5 GB free to prepare the installation and has 8.9 GB. "
              + "Free up 2.6 GB, then try again.")
          XCTAssertTrue(report.redactedStandardErrorTail.contains("11474183473"))
        }
        XCTAssertFalse(
          FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("apfs").path))
      }
    }

    func testUpdateArchiveFirmwareIsNamedInsteadOfAPlanMismatch() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let files = ShortOfSpaceFilesFixture(
        preflightError: NativeFirmwareSelectionError.updateArchiveOnly(version: "14.8.3"))
      await assertThrowsErrorAsync(
        try await closureExecutor(fixture, files: files).execute(
          fixture.package, authorization: try machineOwnerAuthorization())
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          return XCTFail("Expected a typed firmware refusal")
        }
        XCTAssertEqual(report.notice.reason, .deviceUnsupported)
        XCTAssertTrue(report.notice.diskUnchanged)
        XCTAssertEqual(
          report.notice.summary,
          "This Mac needs boot firmware from macOS 14.8.3, which Apple ships only as an update "
            + "archive. This installer can't prepare that archive yet.")
      }
    }

    func testStubStageFailuresAfterDiskChangesNameTheirCause() async throws {
      for (error, reason, summary): (any Error & Sendable, EngineFailureReason, String) in [
        (
          Self.lowSpaceShortfall, .macOSSpaceRequired,
          "macOS needs 11.5 GB free to prepare the installation and has 8.9 GB. "
            + "Free up 2.6 GB, then try again."
        ),
        (
          NativeStubFileError.writeFailed, .unclassified,
          "Aurora stub files could not be copied (NativeStubFileError.writeFailed)."
        ),
        (
          NativeOSPartitionError.commandFailed, .unclassified,
          "Disk preparation stopped: macOS didn't finish changing the partitions within five "
            + "minutes."
        ),
        (
          NativeToolFailure(
            action: "A new partition couldn't be created", tool: "diskutil", status: 1,
            detail: "Error: -69825: Wrapper unable to create partition"),
          .unclassified,
          "A new partition couldn't be created: diskutil stopped with code 1: "
            + "Error: -69825: Wrapper unable to create partition"
        ),
        (
          RemovalFailure(
            message: "macOS could not complete the disk operation (code 1): disk3s2 is busy"),
          .unclassified,
          "Disk preparation stopped: macOS could not complete the disk operation (code 1): "
            + "[disk] is busy"
        ),
        (
          NativeAPFSError.changedLayout, .diskLayoutChanged,
          "The current disk could not be admitted for a fresh installation."
        ),
      ] {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let executor = closureExecutor(
          fixture, files: ShortOfSpaceFilesFixture(prepareError: error), recordMutation: true)
        await assertThrowsErrorAsync(
          try await executor.execute(
            fixture.package, authorization: try machineOwnerAuthorization())
        ) {
          guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
            return XCTFail("Expected a typed stub stage failure")
          }
          XCTAssertEqual(report.notice.reason, reason, summary)
          XCTAssertFalse(report.notice.diskUnchanged, summary)
          XCTAssertEqual(report.notice.summary, summary)
        }
      }
    }

    func testAPFSResizeVerificationFailurePreservesJournalBackedDiskState() async throws {
      for layoutUnchanged in [true, false] {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let executor = closureExecutor(
          fixture,
          files: ShortOfSpaceFilesFixture(
            prepareError: APFSResizeVerificationFailure(layoutUnchanged: layoutUnchanged)),
          recordMutation: true)
        await assertThrowsErrorAsync(
          try await executor.execute(
            fixture.package, authorization: try machineOwnerAuthorization())
        ) {
          guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
            return XCTFail("Expected a typed APFS verification failure")
          }
          XCTAssertEqual(report.notice.reason, .apfsVerificationFailed)
          XCTAssertFalse(report.notice.diskUnchanged)
          XCTAssertTrue(report.notice.summary.contains("-69716"), report.notice.summary)
          XCTAssertEqual(
            report.notice.summary.contains("partition layout still matches"),
            layoutUnchanged)
        }
      }
    }

    func testAPFSResizeContainerFailurePreservesJournalBackedDiskState() async throws {
      for layoutUnchanged in [true, false] {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let executor = closureExecutor(
          fixture,
          files: ShortOfSpaceFilesFixture(
            prepareError: APFSResizeContainerFailure(layoutUnchanged: layoutUnchanged)),
          recordMutation: true)
        await assertThrowsErrorAsync(
          try await executor.execute(
            fixture.package, authorization: try machineOwnerAuthorization())
        ) {
          guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
            return XCTFail("Expected a typed APFS resize container failure")
          }
          XCTAssertEqual(report.notice.reason, .apfsResizeFailed)
          XCTAssertFalse(report.notice.diskUnchanged)
          XCTAssertTrue(report.notice.summary.contains("-69606"), report.notice.summary)
          XCTAssertEqual(
            report.notice.summary.contains("Partition sizes match the pre-resize layout"),
            layoutUnchanged)
          XCTAssertEqual(
            report.notice.summary.contains(
              "internal APFS structures could not be confirmed unchanged"),
            layoutUnchanged)
        }
      }
    }

    func testExecutorInvokesAbandonedAPFSStartRetirementOnlyOnFreshInstall() async throws {
      final class CallRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var calls: Int { lock.withLock { count } }
        func record() { lock.withLock { count += 1 } }
      }
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      try writeRetainedJournal(
        try NativeAdmissionTestData.journal(pendingDisk: true), evidence: [:],
        for: fixture.package)
      let journal = try XCTUnwrap(
        EngineJournalLocator.journalURL(
          workingDirectory: fixture.root, bindingDigest: fixture.package.bindingDigest))
      let recorder = CallRecorder()
      let apfs = fixture.root.appendingPathComponent("apfs")
      let partitions = fixture.root.appendingPathComponent("partitions")
      let images = fixture.root.appendingPathComponent("images")
      let esp = fixture.root.appendingPathComponent("esp")
      let executor = fixtureExecutor(
        effectiveUserID: { 0 },
        firmwarePreparer: FirmwareMarker(url: fixture.root.appendingPathComponent("fw")),
        apfsPreparer: NativeAPFSFixture(marker: apfs),
        stubFilesPreparer: ShortOfSpaceFilesFixture(stagingError: Self.lowSpaceShortfall),
        osPartitionsPreparer: NativePartitionsFixture(marker: partitions, files: apfs),
        payloadImagesPreparer: NativeImagesFixture(marker: images, partitions: partitions),
        espFilesPreparer: NativeESPFixture(marker: esp, images: images),
        installationFinisher: NativeFinishingFixture(
          esp: esp, marker: fixture.root.appendingPathComponent("finished")),
        retireAbandonedAPFSStartJournal: { _ in
          recorder.record()
          try? FileManager.default.removeItem(at: journal)
          return true
        })

      await assertThrowsErrorAsync(
        try await executor.execute(
          fixture.package, authorization: try machineOwnerAuthorization())
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          return XCTFail("Expected a typed staging space failure")
        }
        XCTAssertEqual(report.notice.reason, .macOSSpaceRequired)
        XCTAssertTrue(report.notice.diskUnchanged)
      }
      XCTAssertEqual(recorder.calls, 1)

      // Recovery retry never invokes abandoned APFS-start retirement.
      _ = try? await executor.execute(
        fixture.package, authorization: try machineOwnerAuthorization(),
        operation: .retryRecoveryAuthorization)
      XCTAssertEqual(recorder.calls, 1)
    }

    func testExecutorRetiresRemovedCompletedJournalBeforePreflightSoPreDiskFailureReportsUnchanged()
      async throws
    {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      try writeRetainedJournal(
        try NativeAdmissionTestData.journal(stages: 3, completion: true),
        evidence: [
          "apfs-target-prepared": NativeAdmissionTestData.evidence,
          "stub-and-esp-installed": NativeAdmissionTestData.evidence,
          "recovery-handoff-prepared": NativeAdmissionTestData.evidence,
        ],
        for: fixture.package)
      let apfs = fixture.root.appendingPathComponent("apfs")
      let partitions = fixture.root.appendingPathComponent("partitions")
      let images = fixture.root.appendingPathComponent("images")
      let esp = fixture.root.appendingPathComponent("esp")
      let executor = fixtureExecutor(
        effectiveUserID: { 0 },
        apfsPreparer: NativeAPFSFixture(marker: apfs, retireCompleted: true),
        stubFilesPreparer: ShortOfSpaceFilesFixture(stagingError: Self.lowSpaceShortfall),
        osPartitionsPreparer: NativePartitionsFixture(marker: partitions, files: apfs),
        payloadImagesPreparer: NativeImagesFixture(marker: images, partitions: partitions),
        espFilesPreparer: NativeESPFixture(marker: esp, images: images),
        installationFinisher: NativeFinishingFixture(
          esp: esp, marker: fixture.root.appendingPathComponent("finished")))
      await assertThrowsErrorAsync(
        try await executor.execute(
          fixture.package, authorization: try machineOwnerAuthorization())
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          return XCTFail("Expected a typed staging space failure")
        }
        XCTAssertEqual(report.notice.reason, .macOSSpaceRequired)
        XCTAssertTrue(report.notice.diskUnchanged)
      }
      let retired = fixture.root.appendingPathComponent("retired-execution-journals")
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: retired.path).count, 1)
    }

    func testAnEarlierCopyOfThisReleaseStopsBeforeTheDownloadAndAnyDiskChange() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let firmware = fixture.root.appendingPathComponent("fw")
      let apfs = fixture.root.appendingPathComponent("apfs")
      let refusal = NativeSharedImageIDRefusal(matches: [
        .init(identifier: "disk0s4", bytes: 524_288_000, role: .efi, id: "F4E4-C475")
      ])
      let executor = fixtureExecutor(
        effectiveUserID: { 0 }, firmwarePreparer: FirmwareMarker(url: firmware),
        apfsPreparer: NativeAPFSFixture(marker: apfs),
        refuseLeftovers: { _ in throw refusal })
      await assertThrowsErrorAsync(
        try await executor.execute(fixture.package, authorization: machineOwnerAuthorization())
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          return XCTFail("Expected the earlier installation to be refused")
        }
        XCTAssertEqual(report.notice.reason, .earlierInstallationPresent)
        XCTAssertEqual(report.notice.summary, refusal.summary)
        XCTAssertTrue(report.notice.diskUnchanged)
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: firmware.path))
      XCTAssertFalse(FileManager.default.fileExists(atPath: apfs.path))
    }

    /// J413: the payload was still downloading, so the refusal came after the
    /// partitions had been made.
    func testAnEarlierCopyStopsADeferredPayloadBeforeAnyDiskChange() async throws {
      let fixture = try makeFixture(deferredPayload: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let apfs = fixture.root.appendingPathComponent("apfs")
      let stager = CancellableDeferredPayloadStager()
      let refusal = NativeSharedImageIDRefusal(matches: [
        .init(identifier: "disk0s12", bytes: 1_073_741_824, role: .boot, id: "boot")
      ])
      let executor = fixtureExecutor(
        effectiveUserID: { 0 }, apfsPreparer: NativeAPFSFixture(marker: apfs),
        deferredPayloadStager: stager,
        validateMetadataOnly: { _ in
          NativeFirmwareSelection.Facts(
            deviceIdentifier: "apple,j314s",
            hardware: NativeInspectionHardware(
              chipID: 0x6000, bootVersion: "13822.1.1", macOSVersion: "27.2",
              recoveryVersion: "27.2"))
        },
        refuseMetadataLeftovers: { _ in throw refusal })
      await assertThrowsErrorAsync(
        try await executor.execute(fixture.package, authorization: machineOwnerAuthorization())
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          return XCTFail("Expected the earlier installation to be refused")
        }
        XCTAssertEqual(report.notice.reason, .earlierInstallationPresent)
        XCTAssertTrue(report.notice.diskUnchanged)
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: apfs.path))
      XCTAssertFalse(stager.wasCancelled)
    }

    func testPreflightSummaryNamesStageAndCaseWithoutAssociatedValues() {
      enum Probe: Error {
        case plain
        case carrying(String)
      }
      typealias Stage = NativeInstallerExecutor.NativePreflightStage
      func summary(_ stage: Stage, _ error: any Error) -> String {
        NativeInstallerExecutor.preflightFailure(stage: stage, error: error).1
      }
      XCTAssertEqual(
        summary(.stubFiles, Probe.plain), "The macOS boot files check stopped (Probe.plain).")
      XCTAssertEqual(
        summary(.apfs, Probe.carrying("/Users/secret")),
        "The disk preparation check stopped (Probe.carrying).")
      XCTAssertEqual(
        summary(.espFiles, NSError(domain: "x", code: 1)),
        "The EFI partition check stopped (NSError x 1).")
      XCTAssertEqual(
        summary(.osPartitions, NativeOSPartitionError.changedLayout),
        "The disk changed after you approved the plan (NativeOSPartitionError.changedLayout).")
      let unfinishedResize = NativeInspectionError.containerSmallerThanPartition(
        partition: "disk0s2", partitionBytes: 8192, containerBytes: 4096, freeBytes: 0)
      XCTAssertEqual(
        summary(.apfs, unfinishedResize),
        "The disk changed after you approved the plan "
          + "(NativeInspectionError.containerSmallerThanPartition).")
      XCTAssertEqual(
        summary(.stubFiles, NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))),
        "A volume ran out of space during the macOS boot files check (NSError NSPOSIXErrorDomain 28)."
      )
      XCTAssertEqual(
        NativeInstallerExecutor.preflightFailure(
          stage: .stubFiles, error: NativeStubFileError.invalidPlan
        ).0, .planIntegrity)
      XCTAssertEqual(
        NativeInstallerExecutor.preflightFailure(
          stage: .stubFiles,
          error: NativeFirmwareSelectionError.macOSUpdateRequired(version: "13.5")
        ).0, .macOSUpdateRequired)
      // No preflight cause is ever told as a release mismatch.
      for error: any Error in [
        Self.lowSpaceShortfall, NativeStubFileError.cacheFull,
        NativeStubFileError.freeSpaceUnavailable,
        NativeStubFileError.invalidPlan, NativePreflightRefusalProbe.any,
      ] {
        XCTAssertFalse(summary(.stubFiles, error).contains("verified release"))
      }
    }

    private enum NativePreflightRefusalProbe: Error { case any }

    func testMalformedRetainedJournalCannotBypassAdmissionOrClaimNoMutation() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let directory = fixture.root.appendingPathComponent("execution-journals")
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      let journal = directory.appendingPathComponent(String(repeating: "b", count: 64) + ".jsonl")
      try Data("{\"type\":\"plan\"}\n".utf8).write(to: journal)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
      let executor = fixtureExecutor(effectiveUserID: { 0 })
      await assertThrowsErrorAsync(
        try await executor.execute(
          fixture.package,
          authorization: try machineOwnerAuthorization())
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          return XCTFail("Expected journal rejection")
        }
        XCTAssertEqual(report.notice.reason, .planIntegrity)
        XCTAssertFalse(report.notice.diskUnchanged)
      }
      XCTAssertEqual(try Data(contentsOf: journal), Data("{\"type\":\"plan\"}\n".utf8))
    }

    func testARetiredEngineRepairJobAsksThePersonToStartOver() async throws {
      for operation in [EngineHandoffOperation.install, .retryRecoveryAuthorization] {
        let fixture = try makeFixture(installationIntent: .repair)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let apfs = fixture.root.appendingPathComponent("apfs")
        let firmware = fixture.root.appendingPathComponent("firmware")
        let executor = fixtureExecutor(
          effectiveUserID: { 0 }, firmwarePreparer: FirmwareMarker(url: firmware),
          apfsPreparer: NativeAPFSFixture(marker: apfs))
        await assertThrowsErrorAsync(
          try await executor.execute(
            fixture.package, authorization: try machineOwnerAuthorization(), operation: operation)
        ) {
          guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError
          else { return XCTFail("Expected a start-over refusal") }
          XCTAssertEqual(report.notice.reason, .startOverRequired)
          XCTAssertEqual(report.notice.diskUnchanged, operation == .install)
          XCTAssertFalse(report.redactedStandardErrorTail.contains("owner-password"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: apfs.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: firmware.path))
      }
    }

    func testAnExistingInstallationIsReplacedOnlyThroughANativeStage() async throws {
      let fixture = try makeFixture(installationIntent: .replace)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let executor = fixtureExecutor(effectiveUserID: { 0 })
      await assertThrowsErrorAsync(
        try await executor.execute(
          fixture.package, authorization: try machineOwnerAuthorization())
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError
        else { return XCTFail("Expected a native-only refusal") }
        XCTAssertEqual(report.notice.reason, .unclassified)
        XCTAssertTrue(report.notice.diskUnchanged)
        XCTAssertEqual(
          report.notice.summary,
          "This installer installs only into free space or a resized container, not over an "
            + "existing installation.")
      }
    }

    func testDecoderAdmissionFailureStopsBeforeExtractionAndAttestsOnlyInitialNoMutation()
      async throws
    {
      for operation in [EngineHandoffOperation.install] {
        for rejection in ["missing", "requirement", "signature"] {
          let fixture = try makeFixture(includeDecoder: rejection != "missing")
          defer { try? FileManager.default.removeItem(at: fixture.root) }
          let requirement =
            rejection == "requirement"
            ? nil : RestoreImageHelper.adHocRequirement(codeHash: String(repeating: "a", count: 40))
          let executor = fixtureExecutor(
            effectiveUserID: { 0 }, restoreImageRequirement: requirement,
            rejectDecoder: rejection == "signature")
          await assertThrowsErrorAsync(
            try await executor.execute(
              fixture.package,
              authorization: try machineOwnerAuthorization(), operation: operation)
          ) {
            guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
              return XCTFail("Expected typed decoder admission failure")
            }
            XCTAssertEqual(report.notice.reason, .recoveryPreparation)
            XCTAssertEqual(report.notice.diskUnchanged, operation == .install)
          }
        }
      }
    }

    func testNonRootExecutionIsRejectedBeforeAnyFileAccess() async throws {
      let fixture = try makeFixture()
      try FileManager.default.removeItem(at: fixture.root)
      let executor = fixtureExecutor(effectiveUserID: { 501 })

      await assertThrowsErrorAsync(
        try await executor.execute(
          fixture.package,
          authorization: try machineOwnerAuthorization()
        )
      ) {
        XCTAssertEqual(
          $0 as? NativeInstallerExecutionError,
          .privilegeRequired
        )
      }
    }

    func testAnOlderJobAwaitingRecoveryAuthorizationRequiresItsExactCheckpoints()
      async throws
    {
      // The journal an older installer left after its disk stages finished and
      // Recovery authorization did not. Retry continues it natively.
      let targetEvidence = checkpointFixture("target-readback")
      let installedEvidence = checkpointFixture("installed-readback")
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      try writeRetainedJournal(
        recoveryRetryTranscript(
          targetEvidence: targetEvidence, installedEvidence: installedEvidence),
        evidence: [
          "apfs-target-prepared": targetEvidence,
          "stub-and-esp-installed": installedEvidence,
        ],
        for: fixture.package)
      let executor = fixtureExecutor(effectiveUserID: { 0 })
      XCTAssertTrue(
        executor.canRetryRecoveryAuthorization(
          InstallerJobPlanIdentity(package: fixture.package),
          in: fixture.package.packageURL.deletingLastPathComponent()))
      let journal = try XCTUnwrap(
        EngineJournalLocator.journalURL(
          workingDirectory: fixture.package.packageURL.deletingLastPathComponent(),
          bindingDigest: fixture.package.bindingDigest))
      let identity = InstallerJobPlanIdentity(package: fixture.package)
      let workingDirectory = fixture.package.packageURL.deletingLastPathComponent()
      XCTAssertTrue(
        executor.canResumeInterruptedRecoveryAuthorization(identity, in: workingDirectory))
      // A failed fresh install may be set aside while nothing holds its journal.
      XCTAssertTrue(executor.canAbandonFailedJob(identity, in: workingDirectory))
      XCTAssertFalse(
        executor.canAbandonFailedJob(
          InstallerJobPlanIdentity(
            bindingDigest: identity.bindingDigest, planDigest: String(repeating: "b", count: 64),
            deviceIdentifier: identity.deviceIdentifier, storeIdentifier: identity.storeIdentifier),
          in: workingDirectory))
      let descriptor = open(journal.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      XCTAssertGreaterThanOrEqual(descriptor, 0)
      defer { close(descriptor) }
      XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
      XCTAssertFalse(
        executor.canResumeInterruptedRecoveryAuthorization(identity, in: workingDirectory))
      XCTAssertFalse(executor.canAbandonFailedJob(identity, in: workingDirectory))
      XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
      let evidence = URL(fileURLWithPath: journal.path + ".stub-and-esp-installed.evidence")
      XCTAssertEqual(chmod(evidence.path, 0o600), 0)
      try Data("changed evidence".utf8).write(to: evidence)
      XCTAssertFalse(
        executor.canRetryRecoveryAuthorization(
          InstallerJobPlanIdentity(package: fixture.package),
          in: fixture.package.packageURL.deletingLastPathComponent()))
      XCTAssertFalse(
        executor.canResumeInterruptedRecoveryAuthorization(
          identity, in: fixture.package.packageURL.deletingLastPathComponent()))
    }

    func testZeroByteAndPreMutationJournalsCanBeAbandonedOnlyWhenUnlocked() throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let workingDirectory = fixture.package.packageURL.deletingLastPathComponent()
      let identity = InstallerJobPlanIdentity(package: fixture.package)
      let executor = fixtureExecutor(effectiveUserID: { 0 })

      // 0-byte journal: provably unmutated once flock confirms no live writer.
      try writeRetainedJournal(Data(), evidence: [:], for: fixture.package)
      let journal = try XCTUnwrap(
        EngineJournalLocator.journalURL(
          workingDirectory: workingDirectory, bindingDigest: fixture.package.bindingDigest))
      XCTAssertTrue(executor.canAbandonFailedJob(identity, in: workingDirectory))

      let descriptor = open(journal.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      XCTAssertGreaterThanOrEqual(descriptor, 0)
      defer { close(descriptor) }
      XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
      XCTAssertFalse(
        executor.canAbandonFailedJob(identity, in: workingDirectory),
        "held journal lease must refuse abandon even when 0 bytes")
      XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
      XCTAssertTrue(executor.canAbandonFailedJob(identity, in: workingDirectory))

      // Pre-mutation journal (inspection/inventory/plan only) verifies identity and flock.
      let preMutation = try NativeAdmissionTestData.journal()
      try preMutation.write(to: journal)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
      XCTAssertTrue(executor.canAbandonFailedJob(identity, in: workingDirectory))
      XCTAssertFalse(
        executor.canAbandonFailedJob(
          InstallerJobPlanIdentity(
            bindingDigest: identity.bindingDigest,
            planDigest: String(repeating: "c", count: 64),
            deviceIdentifier: identity.deviceIdentifier,
            storeIdentifier: identity.storeIdentifier),
          in: workingDirectory))
    }

    func testUnsafeExistingJournalDirectoryIsRejected() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let journalDirectory = fixture.root.appendingPathComponent(
        "execution-journals",
        isDirectory: true
      )
      try FileManager.default.createDirectory(
        at: journalDirectory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o755]
      )
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: journalDirectory.path
      )
      let executor = fixtureExecutor(effectiveUserID: { 0 })

      await assertThrowsErrorAsync(
        try await executor.execute(
          fixture.package,
          authorization: try machineOwnerAuthorization()
        )
      ) {
        XCTAssertEqual(
          $0 as? NativeInstallerExecutionError,
          .unsafeTranscript
        )
      }
    }

    private struct FailedFirmware: NativeFirmwarePreparing {
      func prepare(deviceIdentifier: String, in workingDirectory: URL) async throws -> URL? {
        throw CocoaError(
          .fileReadUnknown,
          userInfo: [NSLocalizedDescriptionKey: "owner-password extraction failed"])
      }
    }

    func testNativeFirmwareFailureAttestsNoMutationAndRedactsTheOwnerPassword() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let executor = fixtureExecutor(effectiveUserID: { 0 }, firmwarePreparer: FailedFirmware())
      await assertThrowsErrorAsync(
        try await executor.execute(
          fixture.package, authorization: try machineOwnerAuthorization()
        )
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          XCTFail("Expected a typed firmware failure")
          return
        }
        XCTAssertEqual(report.notice.reason, .firmwarePreparation)
        XCTAssertTrue(report.notice.diskUnchanged)
        XCTAssertFalse(report.redactedStandardErrorTail.contains("owner-password"))
      }
    }

    private struct PreparedFirmware: NativeFirmwarePreparing {
      let raw: URL
      func prepare(deviceIdentifier: String, in workingDirectory: URL) async throws -> URL? { raw }
    }

    private struct FailedPeripherals: NativePeripheralPreparing {
      func prepare(package: ImportedEngineHandoffPackage, rawDirectory: URL) async throws
        -> PreparedNativePeripheralInputs
      {
        throw NativePeripheralInputError.localInput
      }
    }

    func testAPeripheralInputFailureIsNotReportedAsADownloadFailure() async throws {
      // Issue #170: the peripheral step reads this Mac's own data after the
      // downloads; its failure must not send the person to check the network.
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let executor = fixtureExecutor(
        effectiveUserID: { 0 }, firmwarePreparer: PreparedFirmware(raw: fixture.root),
        peripheralPreparer: FailedPeripherals())
      await assertThrowsErrorAsync(
        try await executor.execute(
          fixture.package, authorization: try machineOwnerAuthorization()
        )
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          return XCTFail("Expected a typed peripheral failure")
        }
        XCTAssertEqual(report.notice.reason, .peripheralInputs)
        XCTAssertEqual(report.notice.summary, NativeInstallerExecutor.peripheralSummary)
        XCTAssertTrue(report.notice.diskUnchanged)
      }
    }

    private struct LostConnectionFirmware: NativeFirmwarePreparing {
      func prepare(deviceIdentifier: String, in workingDirectory: URL) async throws -> URL? {
        throw URLError(.networkConnectionLost)
      }
    }

    func testALostDownloadIsReportedAsANetworkFailure() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let executor = fixtureExecutor(
        effectiveUserID: { 0 }, firmwarePreparer: LostConnectionFirmware())
      await assertThrowsErrorAsync(
        try await executor.execute(
          fixture.package, authorization: try machineOwnerAuthorization()
        )
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          return XCTFail("Expected a typed network failure")
        }
        XCTAssertEqual(report.notice.reason, .networkUnavailable)
        XCTAssertEqual(report.notice.summary, NativeInstallerExecutor.networkSummary)
        XCTAssertTrue(report.notice.diskUnchanged)
      }
    }

    func testRecoveryAuthorizationRetryDoesNotRepeatNativeFirmwareDownloads() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let executor = fixtureExecutor(
        effectiveUserID: { 0 }, firmwarePreparer: FailedFirmware(), rejectPayload: true,
        rejectSourceOwner: true)
      let result = try await executor.execute(
        fixture.package,
        authorization: try machineOwnerAuthorization(), operation: .retryRecoveryAuthorization)
      XCTAssertEqual(result, fixture.transcript)
    }

    func testPayloadPreflightFailureStopsBeforeFirmwareAndBackendExecution() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let executor = fixtureExecutor(
        effectiveUserID: { 0 }, firmwarePreparer: FailedFirmware(), rejectPayload: true)
      await assertThrowsErrorAsync(
        try await executor.execute(fixture.package, authorization: try machineOwnerAuthorization())
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          XCTFail("Expected typed payload preflight failure")
          return
        }
        XCTAssertEqual(report.notice.reason, .planIntegrity)
        XCTAssertTrue(report.notice.diskUnchanged)
        XCTAssertEqual(
          report.notice.summary,
          "The installation images could not be verified "
            + "(NativePayloadPreflightError.invalidFilesystem).")
      }
    }

    func testIncompatibleBootFirmwareHasAFirmwarePreparationFailureBeforeLaunch() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let executor = fixtureExecutor(
        effectiveUserID: { 0 }, firmwarePreparer: FailedFirmware(),
        rejectFirmwareSelection: .noCompatibleFirmware)
      await assertThrowsErrorAsync(
        try await executor.execute(fixture.package, authorization: try machineOwnerAuthorization())
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          XCTFail("Expected typed firmware preflight failure")
          return
        }
        XCTAssertEqual(report.notice.reason, .firmwarePreparation)
        XCTAssertTrue(report.notice.diskUnchanged)
        XCTAssertEqual(report.notice.summary, "Compatible boot firmware could not be selected.")
      }
    }

    func testFirmwareOlderThanTheReleaseNamesTheMacOSToInstallBeforeLaunch() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let executor = fixtureExecutor(
        effectiveUserID: { 0 }, firmwarePreparer: FailedFirmware(),
        rejectFirmwareSelection: .macOSUpdateRequired(version: "26.6.2"))
      await assertThrowsErrorAsync(
        try await executor.execute(fixture.package, authorization: try machineOwnerAuthorization())
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          XCTFail("Expected typed firmware refusal")
          return
        }
        XCTAssertEqual(report.notice.reason, .macOSUpdateRequired)
        XCTAssertTrue(report.notice.diskUnchanged)
        XCTAssertEqual(report.notice.summary, "This Mac needs macOS 26.6.2 or later.")
        XCTAssertEqual(
          EngineFailureReason.requiredMacOSVersion(inSummary: report.notice.summary), "26.6.2")
      }
    }

    func testSourceOwnerFailureStopsBeforePayloadFirmwareAndBackendExecution() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let executor = fixtureExecutor(
        effectiveUserID: { 0 }, firmwarePreparer: FailedFirmware(), rejectPayload: true,
        rejectSourceOwner: true)
      await assertThrowsErrorAsync(
        try await executor.execute(fixture.package, authorization: try machineOwnerAuthorization())
      ) {
        guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
          XCTFail("Expected typed source-owner preflight failure")
          return
        }
        XCTAssertEqual(report.notice.reason, .recoveryPreparation)
        XCTAssertTrue(report.notice.diskUnchanged)
        XCTAssertEqual(
          report.notice.summary, "The current macOS volume owner could not be verified.")
      }
    }

    func testSourceOwnerRefusalNamesTheFailedCheckInTheNoticeAndDiagnostics() async throws {
      let cases: [(any Error, String)] = [
        (
          NativeSourceOwnerRefusal.notVolumeOwner,
          "The current macOS volume owner could not be verified: APFS does not list this account "
            + "as a volume owner. Use the account that set up this Mac."
        ),
        (
          NativeSourceOwnerRefusal.adminListMissing,
          "The current macOS volume owner could not be verified: the Preboot volume has no list "
            + "of Recovery administrators."
        ),
        (
          NativeSourceOwnerRefusal.diskQuery(
            step: "APFS volume users", detail: "diskutil exited with status 1"),
          "The current macOS volume owner could not be verified: macOS did not answer the APFS "
            + "volume users query."
        ),
        (
          CancellationError(),
          "The current macOS volume owner could not be verified: the check was canceled."
        ),
      ]
      for (error, summary) in cases {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let executor = fixtureExecutor(
          effectiveUserID: { 0 }, firmwarePreparer: FailedFirmware(), rejectPayload: true,
          sourceOwnerError: error)
        await assertThrowsErrorAsync(
          try await executor.execute(
            fixture.package, authorization: try machineOwnerAuthorization())
        ) {
          guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
            XCTFail("Expected typed source-owner preflight failure")
            return
          }
          XCTAssertEqual(report.notice.reason, .recoveryPreparation)
          XCTAssertTrue(report.notice.diskUnchanged)
          XCTAssertEqual(report.notice.summary, summary)
          XCTAssertTrue(
            report.redactedStandardErrorTail.contains(String(describing: error)),
            report.redactedStandardErrorTail)
        }
      }
    }

    func testRecoveryPreparationFailureNeverClaimsAnInstalledRetryWasUnchanged() async throws {
      for operation in [EngineHandoffOperation.install, .retryRecoveryAuthorization] {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let executor = fixtureExecutor(effectiveUserID: { 0 }, rejectRecovery: true)
        await assertThrowsErrorAsync(
          try await executor.execute(
            fixture.package, authorization: try machineOwnerAuthorization(), operation: operation
          )
        ) {
          guard case .engineFailed(let report) = $0 as? NativeInstallerExecutionError else {
            XCTFail("Expected typed preparation failure")
            return
          }
          XCTAssertEqual(report.notice.reason, .recoveryPreparation)
          XCTAssertEqual(report.notice.diskUnchanged, operation == .install)
        }
      }
    }

    func testDeferredPayloadDownloadOverlapsDiskPreparationAndJoinsBeforePayloadWrites()
      async throws
    {
      let fixture = try makeFixture(deferredPayload: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let events = DeferredEventLog()
      let downloadStarted = DispatchSemaphore(value: 0)
      let diskStarted = DispatchSemaphore(value: 0)
      let allowDownloadFinish = DispatchSemaphore(value: 0)

      let stager = OverlapDeferredPayloadStager(
        events: events,
        onStart: {
          downloadStarted.signal()
          _ = diskStarted.wait(timeout: .now() + .seconds(5))
          _ = allowDownloadFinish.wait(timeout: .now() + .seconds(5))
        }
      )
      let apfs = OverlapAPFSFixture(events: events) {
        _ = downloadStarted.wait(timeout: .now() + .seconds(5))
        diskStarted.signal()
      }
      let stub = OverlapStubFixture(events: events) {
        allowDownloadFinish.signal()
      }
      let osParts = OverlapOSPartitionsFixture(events: events)
      let images = OverlapImagesFixture(events: events)
      let esp = OverlapESPFixture(events: events)
      let finishing = OverlapFinishingFixture(events: events)

      let executor = fixtureExecutor(
        effectiveUserID: { 0 },
        apfsPreparer: apfs,
        stubFilesPreparer: stub,
        osPartitionsPreparer: osParts,
        payloadImagesPreparer: images,
        espFilesPreparer: esp,
        installationFinisher: finishing,
        deferredPayloadStager: stager,
        validatePayload: { _ in events.record("validate_payload_full") },
        validateMetadataOnly: { _ in
          events.record("validate_metadata_only")
          return NativeFirmwareSelection.Facts(
            deviceIdentifier: "apple,j314s",
            hardware: NativeInspectionHardware(
              chipID: 0x6000, bootVersion: "13822.1.1", macOSVersion: "27.2",
              recoveryVersion: "27.2"))
        },
        refuseLeftovers: { _ in events.record("refuse_leftovers_full") },
        refuseMetadataLeftovers: { _ in events.record("refuse_metadata_leftovers") }
      )
      let result = try await executor.execute(
        fixture.package, authorization: try machineOwnerAuthorization())
      XCTAssertEqual(result, fixture.transcript)

      let log = events.snapshot()
      let metaIndex = try XCTUnwrap(log.firstIndex(of: "validate_metadata_only"))
      let apfsIndex = try XCTUnwrap(log.firstIndex(of: "apfs_preparation"))
      let downloadStartIndex = try XCTUnwrap(log.firstIndex(of: "payload_download_start"))
      let downloadDoneIndex = try XCTUnwrap(log.firstIndex(of: "payload_download_done"))
      let osPartsIndex = try XCTUnwrap(log.firstIndex(of: "os_partitions"))
      let fullValidateIndex = try XCTUnwrap(log.firstIndex(of: "validate_payload_full"))
      let fullLeftoversIndex = try XCTUnwrap(log.firstIndex(of: "refuse_leftovers_full"))
      let imagesPreflightIndex = try XCTUnwrap(log.firstIndex(of: "payload_images_preflight"))
      let espPreflightIndex = try XCTUnwrap(log.firstIndex(of: "esp_files_preflight"))
      let imagesPrepareIndex = try XCTUnwrap(log.firstIndex(of: "payload_images_prepare"))
      let espPrepareIndex = try XCTUnwrap(log.firstIndex(of: "esp_files_prepare"))

      // Metadata validation happens before any disk mutation.
      XCTAssertLessThan(metaIndex, apfsIndex)
      // Download started concurrently with disk preparation (before APFS finished).
      XCTAssertLessThan(downloadStartIndex, osPartsIndex)
      // Full payload validation & preflights happen AFTER download finishes and BEFORE writes.
      XCTAssertLessThan(downloadDoneIndex, fullValidateIndex)
      XCTAssertLessThan(fullValidateIndex, imagesPreflightIndex)
      XCTAssertLessThan(fullLeftoversIndex, imagesPreflightIndex)
      XCTAssertLessThan(imagesPreflightIndex, imagesPrepareIndex)
      XCTAssertLessThan(espPreflightIndex, espPrepareIndex)
    }

    func testDeferredPayloadDownloadIsCancelledAndDrainedWhenDiskPreparationFails() async throws {
      let fixture = try makeFixture(deferredPayload: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let events = DeferredEventLog()
      let stager = CancellableDeferredPayloadStager()
      let executor = fixtureExecutor(
        effectiveUserID: { 0 },
        apfsPreparer: FailingOverlapAPFSFixture(),
        stubFilesPreparer: OverlapStubFixture(events: events, onPrepare: {}),
        osPartitionsPreparer: OverlapOSPartitionsFixture(events: events),
        installationFinisher: OverlapFinishingFixture(events: events),
        deferredPayloadStager: stager,
        validateMetadataOnly: { _ in
          NativeFirmwareSelection.Facts(
            deviceIdentifier: "apple,j314s",
            hardware: NativeInspectionHardware(
              chipID: 0x6000, bootVersion: "13822.1.1", macOSVersion: "27.2",
              recoveryVersion: "27.2"))
        },
        refuseMetadataLeftovers: { _ in }
      )
      await assertThrowsErrorAsync(
        try await executor.execute(fixture.package, authorization: try machineOwnerAuthorization())
      ) { error in
        guard case .engineFailed = error as? NativeInstallerExecutionError else {
          XCTFail("Expected engineFailed, got \(error)")
          return
        }
      }
      XCTAssertTrue(stager.wasCancelled)
    }

    private func fixtureExecutor(
      effectiveUserID: @escaping @Sendable () -> uid_t,
      expectedFileOwnerID: @escaping @Sendable () -> uid_t = { geteuid() },
      firmwarePreparer: any NativeFirmwarePreparing = NativeFirmwarePreparer(),
      peripheralPreparer: any NativePeripheralPreparing = NativeNeoPeripheralPreparer(),
      apfsPreparer: any NativeAPFSPreparing = NoNativeAPFSFixture(),
      stubFilesPreparer: any NativeStubFilesPreparing = NoNativeStubFilesFixture(),
      osPartitionsPreparer: any NativeOSPartitionsPreparing = NativePartitionsFixture(),
      payloadImagesPreparer: any NativePayloadImagesPreparing = NativeImagesFixture(),
      espFilesPreparer: any NativeESPFilesPreparing = NoNativeESPFixture(),
      installationFinisher: any NativeInstallationFinishingPreparing = NativeInstallationFinisher(
        enabled: false),
      preservedReinstall: any NativePreservedReinstallExecuting = RefusingPreservedReinstall(),
      deferredPayloadStager: any NativeDeferredPayloadStaging = NativeDeferredPayloadStager(),
      rejectRecovery: Bool = false,
      restoreImageRequirement: String? = RestoreImageHelper.adHocRequirement(
        codeHash: String(repeating: "a", count: 40)),
      rejectDecoder: Bool = false,
      rejectPayload: Bool = false,
      rejectFirmwareSelection: NativeFirmwareSelectionError? = nil,
      rejectSourceOwner: Bool = false,
      sourceOwnerError: (any Error & Sendable)? = nil,
      validatePayload: (@Sendable (ImportedEngineHandoffPackage) async throws -> Void)? = nil,
      validateMetadataOnly:
        (@Sendable (ImportedEngineHandoffPackage) throws -> NativeFirmwareSelection.Facts)? = nil,
      refuseLeftovers: @escaping @Sendable (ImportedEngineHandoffPackage) async throws -> Void =
        {
          _ in
        },
      refuseMetadataLeftovers:
        @escaping @Sendable (ImportedEngineHandoffPackage) async throws -> Void =
        {
          _ in
        },
      retireAbandonedAPFSStartJournal:
        (@Sendable (ImportedEngineHandoffPackage) -> Bool)? = nil
    ) -> NativeInstallerExecutor {
      NativeInstallerExecutor(
        effectiveUserID: effectiveUserID, expectedFileOwnerID: expectedFileOwnerID,
        restoreImageRequirement: restoreImageRequirement,
        verifyRestoreImage: { _, _ in
          if rejectDecoder { throw RestoreImageHelperError.signatureRejected }
        },
        firmwarePreparer: firmwarePreparer,
        peripheralPreparer: peripheralPreparer,
        apfsPreparer: apfsPreparer, stubFilesPreparer: stubFilesPreparer,
        osPartitionsPreparer: osPartitionsPreparer, payloadImagesPreparer: payloadImagesPreparer,
        espFilesPreparer: espFilesPreparer, installationFinisher: installationFinisher,
        preservedReinstall: preservedReinstall,
        nativeHandoff: FixtureNativeHandoff(),
        deferredPayloadStager: deferredPayloadStager,
        validatePayload: validatePayload
          ?? { _ in
            if let rejectFirmwareSelection { throw rejectFirmwareSelection }
            if rejectPayload { throw NativePayloadPreflightError.invalidFilesystem }
          },
        validateMetadataOnly: validateMetadataOnly
          ?? { try NativePayloadPreflight.checkMetadataOnly($0) },
        refuseLeftovers: refuseLeftovers,
        refuseMetadataLeftovers: refuseMetadataLeftovers,
        validateSourceOwner: { _, _ in
          if rejectSourceOwner { throw NativeHandoffValidationError.invalidOwner }
          if let sourceOwnerError { throw sourceOwnerError }
          return try NativeSourceBootstrap(
            systemUUID: "00000000-0000-0000-0000-000000000101",
            groupUUID: "00000000-0000-0000-0000-000000000102",
            ownerUUID: "00000000-0000-0000-0000-000000000103")
        },
        prepareRecoveryTemplate: { package in
          if rejectRecovery { throw NativeRecoveryTemplateError.unavailable }
          let directory = package.packageURL.deletingLastPathComponent().appendingPathComponent(
            "fixture-recovery-\(UUID().uuidString)")
          try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
          let app = directory.appendingPathComponent("Recovery.app")
          let manifest = directory.appendingPathComponent("manifest.json")
          try Data("app".utf8).write(to: app)
          try Data("{}".utf8).write(to: manifest)
          return PreparedNativeRecoveryTemplate(
            directory: directory, app: app, manifest: manifest, requirement: "fixture")
        },
        retireAbandonedAPFSStartJournal: retireAbandonedAPFSStartJournal)
    }

    private func makeFixture(
      transcript: Data = Data("validated-transcript\n".utf8),
      includeDecoder: Bool = true,
      installationIntent: ImportedInstallationIntent = .fresh,
      planDigest: String = NativeAdmissionTestData.plan.planDigest,
      deferredPayload: Bool = false
    ) throws -> PinnedExecutorFixture {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "aurora-pinned-executor-\(UUID().uuidString.lowercased())",
        isDirectory: true
      )
      let packageURL = root.appendingPathComponent(
        "imported-handoff",
        isDirectory: true
      )
      try FileManager.default.createDirectory(
        at: packageURL,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      // What the fixture native handoff returns as its completed transcript.
      try writePrivate(transcript, to: root.appendingPathComponent("native-transcript.jsonl"))
      let decoderURL = packageURL.appendingPathComponent(RestoreImageHelper.fileName)
      try writePrivate(Data("decoder".utf8), to: decoderURL)
      let manifestURL = packageURL.appendingPathComponent("manifest.json")
      let requestURL = packageURL.appendingPathComponent("request.json")
      let identityURL = packageURL.appendingPathComponent("identity.json")
      let metadataURL = packageURL.appendingPathComponent(
        "installer-data.json"
      )
      let payloadURL = packageURL.appendingPathComponent("aurora.img.zst")
      for url in [manifestURL, requestURL, identityURL, metadataURL] {
        try writePrivate(Data("fixture".utf8), to: url)
      }
      let deferred: PinnedInstallerArtifact?
      if deferredPayload {
        deferred = try PinnedInstallerArtifact(
          role: "payload",
          sourceURL: URL(string: "https://downloads.aurorasilicon.org/releases/aurora.img.zst")!,
          fileName: "aurora.img.zst",
          expectedDigest: digest(Data("fixture".utf8)),
          expectedSizeBytes: 7
        )
      } else {
        try writePrivate(Data("fixture".utf8), to: payloadURL)
        deferred = nil
      }

      return PinnedExecutorFixture(
        root: root,
        package: ImportedEngineHandoffPackage(
          packageURL: packageURL,
          manifestURL: manifestURL,
          requestURL: requestURL,
          identityURL: identityURL,
          metadataURL: metadataURL,
          payloadURL: payloadURL,
          restoreImageURL: includeDecoder ? decoderURL : nil,
          deferredPayload: deferred,
          bindingDigest: "sha256:" + String(repeating: "b", count: 64),
          planDigest: planDigest,
          deviceIdentifier: "apple,j314s",
          storeIdentifier: "disk0",
          installationIntent: installationIntent
        ),
        transcript: transcript
      )
    }

    /// Writes the private journal and checkpoint evidence a run of an older
    /// installer kept for this package.
    private func writeRetainedJournal(
      _ transcript: Data, evidence: [String: Data],
      for package: ImportedEngineHandoffPackage
    ) throws {
      let directory = package.packageURL.deletingLastPathComponent()
        .appendingPathComponent("execution-journals", isDirectory: true)
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      let journal = try XCTUnwrap(
        EngineJournalLocator.journalURL(
          workingDirectory: package.packageURL.deletingLastPathComponent(),
          bindingDigest: package.bindingDigest))
      try transcript.write(to: journal)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: journal.path)
      for (identifier, bytes) in evidence {
        let url = URL(fileURLWithPath: journal.path + ".\(identifier).evidence")
        try bytes.write(to: url)
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o600], ofItemAtPath: url.path)
      }
    }

    private func checkpointFixture(_ marker: String) -> Data {
      try! JSONSerialization.data(
        withJSONObject: [
          "plan_digest": NativeAdmissionTestData.plan.planDigest,
          "fixture": marker,
        ], options: [.sortedKeys])
    }

    private func recoveryRetryTranscript(
      targetEvidence: Data,
      installedEvidence: Data
    ) -> Data {
      let planDigest = NativeAdmissionTestData.plan.planDigest
      let targetDigest = digest(targetEvidence)
      let installedDigest = digest(installedEvidence)
      let prefix = try! NativeAdmissionTestData.journal()
      let lines = [
        #"{"schema_version":1,"sequence":4,"type":"event","payload":{"plan_digest":"\#(planDigest)","name":"apfs_preparation_started"}}"#,
        #"{"schema_version":1,"sequence":5,"type":"checkpoint","payload":{"plan_digest":"\#(planDigest)","identifier":"apfs-target-prepared","phase":"apfs_preparation","evidence_digest":"\#(targetDigest)"}}"#,
        #"{"schema_version":1,"sequence":6,"type":"event","payload":{"plan_digest":"\#(planDigest)","name":"stub_and_esp_started"}}"#,
        #"{"schema_version":1,"sequence":7,"type":"checkpoint","payload":{"plan_digest":"\#(planDigest)","identifier":"stub-and-esp-installed","phase":"stub_and_esp","evidence_digest":"\#(installedDigest)"}}"#,
        #"{"schema_version":1,"sequence":8,"type":"event","payload":{"plan_digest":"\#(planDigest)","name":"recovery_handoff_started"}}"#,
      ]
      return prefix + Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    private func writePrivate(_ data: Data, to url: URL) throws {
      try data.write(to: url, options: .withoutOverwriting)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o400],
        ofItemAtPath: url.path
      )
    }

    private func digest(_ data: Data) -> String {
      return "sha256:"
        + SHA256.hash(data: data)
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

    func testOverlapPipelineWarmsStubCacheAfterResizeAndPrefetchesVendorFirmwareAcrossPartitions()
      async throws
    {
      final class EventRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        let warmStarted = DispatchSemaphore(value: 0)
        let vendorStarted = DispatchSemaphore(value: 0)

        func record(_ event: String) {
          lock.withLock { events.append(event) }
        }

        var snapshot: [String] { lock.withLock { events } }
      }

      struct OverlapAPFS: NativeAPFSPreparing, NativeAPFSExecuting {
        let log: EventRecorder
        func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
          any NativeAPFSExecuting
        )? { self }
        func prepareTarget(
          journal _: URL, authorization _: MachineOwnerAuthorization,
          sourceBootstrap _: NativeSourceBootstrap
        ) throws {}
        func prepareTarget(
          journal _: URL, authorization _: MachineOwnerAuthorization,
          sourceBootstrap _: NativeSourceBootstrap, onProgress _: (@Sendable (String) -> Void)?,
          onResizeComplete: (@Sendable () -> Void)?
        ) throws {
          log.record("apfs_resize")
          onResizeComplete?()
          XCTAssertEqual(log.warmStarted.wait(timeout: .now() + 5), .success)
          log.record("apfs_volumes_done")
        }
      }

      struct OverlapStubFiles: NativeStubFilesPreparing, NativeStubFilesExecuting {
        let log: EventRecorder
        func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
          any NativeStubFilesExecuting
        )? { self }
        func warmCache(journal _: URL) async {
          log.record("stub_warm_started")
          log.warmStarted.signal()
        }
        func prepare(
          journal _: URL, authorization _: MachineOwnerAuthorization,
          sourceBootstrap _: NativeSourceBootstrap
        ) async throws {
          log.record("stub_prepare")
        }
      }

      struct OverlapImages: NativePayloadImagesPreparing, NativePayloadImagesExecuting {
        let log: EventRecorder
        func preflight(_ package: ImportedEngineHandoffPackage) async throws
          -> any NativePayloadImagesExecuting
        { self }
        func prepare(
          journal _: URL, authorization _: MachineOwnerAuthorization,
          sourceBootstrap _: NativeSourceBootstrap
        ) async throws {
          XCTAssertEqual(log.vendorStarted.wait(timeout: .now() + 5), .success)
          log.record("payload_images_after_vendor_prefetch_started")
        }
      }

      struct OverlapFinishing: NativeInstallationFinishingPreparing, NativeInstallationFinishing {
        let log: EventRecorder
        func preflight(
          package _: ImportedEngineHandoffPackage, stub _: NativeStubFilePlan?,
          peripherals _: PreparedNativePeripheralInputs?
        ) throws -> (any NativeInstallationFinishing)? { self }
        func startRemotePrefetch(journal _: URL) -> NativeVendorFirmware.RemotePrefetch? {
          log.record("vendor_prefetch_started")
          log.vendorStarted.signal()
          return NativeVendorFirmware.RemotePrefetch(
            board: "fixture",
            stubWiFi: Task { nil },
            ispANE: Task { nil },
            displayCal: Task { nil },
            audioTuning: Task {
              (
                NativeAudioTuningInputs.CollectionResult(
                  package: [:], fallback: [:], skippedReason: nil),
                nil
              )
            })
        }
        func prepare(
          journal _: URL, authorization _: MachineOwnerAuthorization,
          sourceBootstrap _: NativeSourceBootstrap, recovery _: PreparedNativeRecoveryTemplate,
          bootMode _: BootMode,
          remotePrefetch: NativeVendorFirmware.RemotePrefetch?
        ) async throws {
          XCTAssertNotNil(remotePrefetch)
          _ = try await remotePrefetch?.stubWiFi.value
          _ = try await remotePrefetch?.ispANE.value
          _ = try await remotePrefetch?.displayCal.value
          _ = try await remotePrefetch?.audioTuning.value
          log.record("finishing_used_prefetch")
        }
      }

      let fixture = try makeFixture(transcript: NativeAdmissionTestData.journal(stages: 2))
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let log = EventRecorder()
      let apfs = fixture.root.appendingPathComponent("apfs")
      let partitions = fixture.root.appendingPathComponent("partitions")
      let esp = fixture.root.appendingPathComponent("esp")
      try Data("ready".utf8).write(to: apfs)
      let executor = fixtureExecutor(
        effectiveUserID: { 0 },
        apfsPreparer: OverlapAPFS(log: log),
        stubFilesPreparer: OverlapStubFiles(log: log),
        osPartitionsPreparer: NativePartitionsFixture(marker: partitions, files: apfs),
        payloadImagesPreparer: OverlapImages(log: log),
        espFilesPreparer: NativeESPFixture(marker: esp, images: partitions),
        installationFinisher: OverlapFinishing(log: log))
      _ = try await executor.execute(
        fixture.package, authorization: try machineOwnerAuthorization())
      let events = log.snapshot
      XCTAssertEqual(
        events,
        [
          "apfs_resize",
          "stub_warm_started",
          "apfs_volumes_done",
          "stub_prepare",
          "vendor_prefetch_started",
          "payload_images_after_vendor_prefetch_started",
          "finishing_used_prefetch",
        ])
    }

    func testOverlapPipelineCancelsAndDrainsBackgroundPrefetchesOnStageFailure() async throws {
      final class DrainState: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        let started = DispatchSemaphore(value: 0)
        func markCancelled() { lock.withLock { cancelled = true } }
        var wasCancelled: Bool { lock.withLock { cancelled } }
      }

      struct FailingAPFS: NativeAPFSPreparing, NativeAPFSExecuting {
        let state: DrainState
        func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
          any NativeAPFSExecuting
        )? { self }
        func prepareTarget(
          journal _: URL, authorization _: MachineOwnerAuthorization,
          sourceBootstrap _: NativeSourceBootstrap
        ) throws {}
        func prepareTarget(
          journal _: URL, authorization _: MachineOwnerAuthorization,
          sourceBootstrap _: NativeSourceBootstrap, onProgress _: (@Sendable (String) -> Void)?,
          onResizeComplete: (@Sendable () -> Void)?
        ) throws {
          onResizeComplete?()
          XCTAssertEqual(state.started.wait(timeout: .now() + 5), .success)
          throw NativeAPFSError.changedTarget
        }
      }

      struct BlockingStubWarm: NativeStubFilesPreparing, NativeStubFilesExecuting {
        let state: DrainState
        func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
          any NativeStubFilesExecuting
        )? { self }
        func warmCache(journal _: URL) async {
          state.started.signal()
          do {
            try await Task.sleep(for: .seconds(30))
          } catch {
            state.markCancelled()
          }
        }
        func prepare(
          journal _: URL, authorization _: MachineOwnerAuthorization,
          sourceBootstrap _: NativeSourceBootstrap
        ) async throws {}
      }

      struct FailingImages: NativePayloadImagesPreparing, NativePayloadImagesExecuting {
        let state: DrainState
        func preflight(_ package: ImportedEngineHandoffPackage) async throws
          -> any NativePayloadImagesExecuting
        { self }
        func prepare(
          journal _: URL, authorization _: MachineOwnerAuthorization,
          sourceBootstrap _: NativeSourceBootstrap
        ) async throws {
          XCTAssertEqual(state.started.wait(timeout: .now() + 5), .success)
          throw NativeRawImageError.writeFailed
        }
      }

      struct BlockingVendorPrefetch: NativeInstallationFinishingPreparing,
        NativeInstallationFinishing
      {
        let state: DrainState
        func preflight(
          package _: ImportedEngineHandoffPackage, stub _: NativeStubFilePlan?,
          peripherals _: PreparedNativePeripheralInputs?
        ) throws -> (any NativeInstallationFinishing)? { self }
        func startRemotePrefetch(journal _: URL) -> NativeVendorFirmware.RemotePrefetch? {
          let task = Task<NativeSystemWiFiFirmware.Extracted?, any Error> {
            state.started.signal()
            do {
              try await Task.sleep(for: .seconds(30))
            } catch {
              state.markCancelled()
              throw error
            }
            return nil
          }
          return NativeVendorFirmware.RemotePrefetch(
            board: "fixture", stubWiFi: task, ispANE: Task { nil }, displayCal: Task { nil },
            audioTuning: Task {
              (
                NativeAudioTuningInputs.CollectionResult(
                  package: [:], fallback: [:], skippedReason: nil),
                nil
              )
            })
        }
        func prepare(
          journal _: URL, authorization _: MachineOwnerAuthorization,
          sourceBootstrap _: NativeSourceBootstrap, recovery _: PreparedNativeRecoveryTemplate,
          bootMode _: BootMode,
          remotePrefetch _: NativeVendorFirmware.RemotePrefetch?
        ) async throws {}
      }

      // Case 1: APFS failure after onResizeComplete cancels and drains stub cache warming.
      let apfsFixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: apfsFixture.root) }
      let stubDrain = DrainState()
      let apfsExecutor = fixtureExecutor(
        effectiveUserID: { 0 },
        apfsPreparer: FailingAPFS(state: stubDrain),
        stubFilesPreparer: BlockingStubWarm(state: stubDrain),
        osPartitionsPreparer: NativePartitionsFixture(
          marker: apfsFixture.root.appendingPathComponent("p"),
          files: apfsFixture.root.appendingPathComponent("a")),
        payloadImagesPreparer: NativeImagesFixture(
          marker: apfsFixture.root.appendingPathComponent("i"),
          partitions: apfsFixture.root.appendingPathComponent("p")),
        espFilesPreparer: NativeESPFixture(
          marker: apfsFixture.root.appendingPathComponent("e"),
          images: apfsFixture.root.appendingPathComponent("i")),
        installationFinisher: NativeFinishingFixture(
          esp: apfsFixture.root.appendingPathComponent("e"),
          marker: apfsFixture.root.appendingPathComponent("f")))
      await assertThrowsErrorAsync(
        try await apfsExecutor.execute(
          apfsFixture.package, authorization: try machineOwnerAuthorization()))
      XCTAssertTrue(stubDrain.wasCancelled)

      // Case 2: payload_images failure cancels and drains vendor firmware remote prefetch.
      let vendorFixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: vendorFixture.root) }
      let vendorDrain = DrainState()
      let apfsMarker = vendorFixture.root.appendingPathComponent("apfs")
      let filesMarker = vendorFixture.root.appendingPathComponent("files")
      let partsMarker = vendorFixture.root.appendingPathComponent("parts")
      let vendorExecutor = fixtureExecutor(
        effectiveUserID: { 0 },
        apfsPreparer: NativeAPFSFixture(marker: apfsMarker),
        stubFilesPreparer: NativeFilesFixture(marker: filesMarker, apfs: apfsMarker),
        osPartitionsPreparer: NativePartitionsFixture(marker: partsMarker, files: filesMarker),
        payloadImagesPreparer: FailingImages(state: vendorDrain),
        espFilesPreparer: NativeESPFixture(
          marker: vendorFixture.root.appendingPathComponent("esp"), images: partsMarker),
        installationFinisher: BlockingVendorPrefetch(state: vendorDrain))
      await assertThrowsErrorAsync(
        try await vendorExecutor.execute(
          vendorFixture.package, authorization: try machineOwnerAuthorization()))
      XCTAssertTrue(vendorDrain.wasCancelled)
    }
  }

  private struct PinnedExecutorFixture {
    let root: URL
    let package: ImportedEngineHandoffPackage
    let transcript: Data
  }

  private final class DeferredEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func record(_ event: String) { lock.withLock { entries.append(event) } }
    func snapshot() -> [String] { lock.withLock { entries } }
  }

  private struct OverlapDeferredPayloadStager: NativeDeferredPayloadStaging {
    let events: DeferredEventLog
    let onStart: @Sendable () -> Void

    func stage(
      _ artifact: PinnedInstallerArtifact,
      in package: ImportedEngineHandoffPackage,
      owner _: uid_t,
      onProgress: (@Sendable (ArtifactStagingProgress) -> Void)?
    ) async throws {
      events.record("payload_download_start")
      onProgress?(
        ArtifactStagingProgress(
          role: artifact.role, fileName: artifact.fileName, phase: .downloading,
          bytesCompleted: 3, totalBytes: artifact.expectedSizeBytes))
      onStart()
      try Data("fixture".utf8).write(to: package.payloadURL, options: .withoutOverwriting)
      events.record("payload_download_done")
    }
  }

  private final class CancellableDeferredPayloadStager: NativeDeferredPayloadStaging,
    @unchecked Sendable
  {
    private let lock = NSLock()
    private var cancelled = false
    var wasCancelled: Bool { lock.withLock { cancelled } }

    func stage(
      _: PinnedInstallerArtifact,
      in _: ImportedEngineHandoffPackage,
      owner _: uid_t,
      onProgress _: (@Sendable (ArtifactStagingProgress) -> Void)?
    ) async throws {
      do {
        try await Task.sleep(for: .seconds(10))
      } catch is CancellationError {
        lock.withLock { cancelled = true }
        throw CancellationError()
      }
    }
  }

  private struct OverlapAPFSFixture: NativeAPFSPreparing, NativeAPFSExecuting {
    let events: DeferredEventLog
    let onRun: @Sendable () -> Void
    func preflight(_: ImportedEngineHandoffPackage) async throws -> (any NativeAPFSExecuting)? {
      self
    }
    func prepareTarget(
      journal _: URL, authorization _: MachineOwnerAuthorization,
      sourceBootstrap _: NativeSourceBootstrap
    ) throws {
      onRun()
      events.record("apfs_preparation")
    }
  }

  private struct FailingOverlapAPFSFixture: NativeAPFSPreparing, NativeAPFSExecuting {
    func preflight(_: ImportedEngineHandoffPackage) async throws -> (any NativeAPFSExecuting)? {
      self
    }
    func prepareTarget(
      journal _: URL, authorization _: MachineOwnerAuthorization,
      sourceBootstrap _: NativeSourceBootstrap
    ) throws {
      Thread.sleep(forTimeInterval: 0.05)
      throw NativeAPFSError.invalidPlan
    }
  }

  private struct OverlapStubFixture: NativeStubFilesPreparing, NativeStubFilesExecuting {
    let events: DeferredEventLog
    let onPrepare: @Sendable () -> Void
    func preflight(_: ImportedEngineHandoffPackage) async throws -> (
      any NativeStubFilesExecuting
    )? {
      self
    }
    func prepare(
      journal _: URL, authorization _: MachineOwnerAuthorization,
      sourceBootstrap _: NativeSourceBootstrap
    ) async throws {
      events.record("stub_files")
      onPrepare()
    }
  }

  private struct OverlapOSPartitionsFixture: NativeOSPartitionsPreparing,
    NativeOSPartitionsExecuting
  {
    let events: DeferredEventLog
    func preflight(_: ImportedEngineHandoffPackage) throws -> any NativeOSPartitionsExecuting {
      self
    }
    func prepare(
      journal _: URL, authorization _: MachineOwnerAuthorization,
      sourceBootstrap _: NativeSourceBootstrap
    ) throws {
      events.record("os_partitions")
    }
  }

  private struct OverlapImagesFixture: NativePayloadImagesPreparing, NativePayloadImagesExecuting {
    let events: DeferredEventLog
    func preflight(_: ImportedEngineHandoffPackage) async throws
      -> any NativePayloadImagesExecuting
    {
      events.record("payload_images_preflight")
      return self
    }
    func prepare(
      journal _: URL, authorization _: MachineOwnerAuthorization,
      sourceBootstrap _: NativeSourceBootstrap
    ) async throws {
      events.record("payload_images_prepare")
    }
  }

  private struct OverlapESPFixture: NativeESPFilesPreparing, NativeESPFilesExecuting {
    let events: DeferredEventLog
    func preflight(_: ImportedEngineHandoffPackage) async throws -> (any NativeESPFilesExecuting)? {
      events.record("esp_files_preflight")
      return self
    }
    func prepare(
      journal _: URL, authorization _: MachineOwnerAuthorization,
      sourceBootstrap _: NativeSourceBootstrap
    ) async throws {
      events.record("esp_files_prepare")
    }
  }

  private struct OverlapFinishingFixture: NativeInstallationFinishingPreparing,
    NativeInstallationFinishing
  {
    let events: DeferredEventLog
    func preflight(
      package _: ImportedEngineHandoffPackage, stub _: NativeStubFilePlan?,
      peripherals _: PreparedNativePeripheralInputs?
    ) throws -> (any NativeInstallationFinishing)? {
      self
    }
    func prepare(
      journal _: URL, authorization _: MachineOwnerAuthorization,
      sourceBootstrap _: NativeSourceBootstrap, recovery _: PreparedNativeRecoveryTemplate,
      bootMode _: BootMode,
      remotePrefetch _: NativeVendorFirmware.RemotePrefetch?
    ) async throws {
      events.record("finishing")
    }
  }

  private func assertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ errorHandler: (any Error) -> Void = { _ in }
  ) async {
    do {
      _ = try await expression()
      XCTFail("Expected expression to throw")
    } catch {
      errorHandler(error)
    }
  }
#endif
