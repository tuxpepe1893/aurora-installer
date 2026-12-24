#if os(macOS)
  import Darwin
  import Foundation
  import XCTest
  @testable import AuroraAppleInstallerTrustCore

  final class NativeAPFSPreparationTests: XCTestCase, @unchecked Sendable {
    func testAPFSResizeProgressParserParsesRealOutputDeduplicatesAndHandlesCarriageReturns() {
      var parser = APFSResizeProgressParser()
      let lines = [
        "Started APFS operation",
        "Aligning shrink delta to 100,000,000,000 bytes and targeting a new physical store size of 394,384,795,648 bytes",
        "Determined the minimum size for the targeted physical store of this APFS Container to be 240,123,456,789 bytes",
        "Resizing APFS Container designated by APFS Container Reference disk3",
        "The specific APFS Physical Store being resized is disk0s2",
        "Verifying the startup volume...",
        "Verifying storage system",
        "Using live mode",
        "Performing fsck_apfs -n -x -l /dev/disk0s2",
        "Checking the container superblock",
        "Checking volume /dev/rdisk3s1",
        "Verifying allocated space",
        "Storage system check exit code is 0",
        "Shrinking APFS Physical Store disk0s2 from 494,384,795,648 to 394,384,795,648 bytes",
        "Shrinking APFS data structures",
        "[ - 0%................................................... ]",
        "[ / 0%..10%.............................................. ]",
        "[ | 0%..10%.............................................. ]",
        "[ + 0%..10%..20%..30%.. ]",
        "[ \\ 0%..10%..20%..30%..40%.. ]\r[ + 0%..10%..20%..30%..40%..50%.. ]",
        "[ + 0%..10%..20%.. ]",
        "Shrinking APFS Container",
        "Modifying partition map",
        "Finished APFS operation",
      ]
      let updates = lines.compactMap { parser.parse($0) }
      XCTAssertEqual(
        updates,
        [
          "Preparing to resize macOS container…",
          "Aligning container size…",
          "Checking macOS container…",
          "Shrinking macOS container…",
          "Shrinking macOS container (10%)…",
          "Shrinking macOS container (30%)…",
          "Shrinking macOS container (50%)…",
          "Updating partition map…",
          "Finished resizing macOS container",
        ])
    }

    func testAPFSResizeProgressParserHandlesStandaloneProgressBarAndIgnoresNoise() {
      var parser = APFSResizeProgressParser()
      XCTAssertNil(parser.parse(""))
      XCTAssertNil(parser.parse("   "))
      XCTAssertNil(parser.parse("The specific APFS Physical Store being resized is disk0s2"))
      XCTAssertEqual(
        parser.parse("[ + 0%..10%..20%..30%.. ]"), "Shrinking macOS container (30%)…")
      XCTAssertNil(parser.parse("[ - 0%..10%..20%..30%.. ]"))
    }

    func testAPFSResizeProgressParserKeepsCompletedPhasesMonotonic() {
      var parser = APFSResizeProgressParser()
      XCTAssertEqual(parser.parse("Modifying partition map"), "Updating partition map…")
      XCTAssertNil(parser.parse("[ + 40% ]"))
      XCTAssertNil(parser.parse("[ + 0%..10%..20%..80%.. ]"))
      XCTAssertNil(parser.parse("Shrinking APFS Container"))
      XCTAssertNil(parser.parse("Verifying storage system"))
      XCTAssertNil(parser.parse("Started APFS operation"))
      XCTAssertEqual(parser.parse("Finished APFS operation"), "Finished resizing macOS container")
      XCTAssertNil(parser.parse("[ + 40% ]"))
      XCTAssertNil(parser.parse("Modifying partition map"))

      var fresh = APFSResizeProgressParser()
      XCTAssertEqual(
        ["Modifying partition map", "Finished APFS operation", "[ + 40% ]"].compactMap {
          fresh.parse($0)
        },
        [
          "Updating partition map…",
          "Finished resizing macOS container",
        ])
    }

    func testAPFSResizeProgressParserRejectsMalformedPercentageTokens() {
      let malformed = [
        "[-5%]",
        "[ -5% ]",
        "[12.5%]",
        "[ 12.5% ]",
        "[.5%]",
        "[ .5% ]",
        "[+40%]",
        "[ +40% ]",
        "[12..5%]",
        "[ 0%..-5% ]",
        "[ 0%..12.5% ]",
        "[101%]",
        "[40%%]",
        "[40%.5]",
        "[40%x]",
        "[%]",
        "[abc40%]",
      ]
      for line in malformed {
        var parser = APFSResizeProgressParser()
        XCTAssertNil(parser.parse(line), "Expected malformed token \(line) to be rejected")
      }

      for (line, expected) in [
        ("[ + 40% ]", "Shrinking macOS container (40%)…"),
        ("[ 40% ]", "Shrinking macOS container (40%)…"),
        ("[40%]", "Shrinking macOS container (40%)…"),
        ("[ / 0%..10%..20%..100% ]", "Shrinking macOS container (100%)…"),
      ] {
        var parser = APFSResizeProgressParser()
        XCTAssertEqual(parser.parse(line), expected, "Expected valid token \(line) to parse")
      }
    }

    func testStreamingResizeClassifiesAPFSResizeVerificationFailure() throws {
      let fixture = try InputFixture(kind: "resize")
      defer { fixture.remove() }
      var streaming = fixture.platform
      streaming.streamingCommand = { _, onLine in
        onLine("Verifying storage system")
        throw RemovalFailure(
          message: "Error: -69716: Storage system verify or repair failed (-69716)")
      }
      let execution = NativeAPFSExecution(
        package: fixture.package, owner: geteuid(), approved: fixture.approved,
        metadata: fixture.metadata, firmware: fixture.firmware, platform: streaming)
      XCTAssertThrowsError(
        try execution.prepareTarget(
          journal: fixture.journal, authorization: fixture.authorization,
          sourceBootstrap: fixture.sourceBootstrap, onProgress: nil)
      ) {
        XCTAssertEqual(
          $0 as? APFSResizeVerificationFailure,
          APFSResizeVerificationFailure(layoutUnchanged: true))
      }
    }

    func testResizeStreamsParsedProgressToInstallerLogAndCallback() throws {
      let fixture = try InputFixture(kind: "resize")
      defer { fixture.remove() }
      let base = fixture.platform
      var streaming = base
      streaming.streamingCommand = { arguments, onLine in
        onLine("Started APFS operation")
        onLine("Verifying the startup volume...")
        onLine("Checking the container superblock")
        onLine("Shrinking APFS data structures")
        onLine("[ + 0%..10%..20%..30%.. ]")
        onLine("[ / 0%..10%..20%..30%.. ]")
        onLine("Finished APFS operation")
        try base.command(arguments)
      }
      let execution = NativeAPFSExecution(
        package: fixture.package, owner: geteuid(), approved: fixture.approved,
        metadata: fixture.metadata, firmware: fixture.firmware, platform: streaming)
      let updates = APFSProgressRecorder()
      let log = InstallerLogBuffer(capacity: 64)
      try InstallerLog.$taskBuffer.withValue(log) {
        try execution.prepareTarget(
          journal: fixture.journal, authorization: fixture.authorization,
          sourceBootstrap: fixture.sourceBootstrap,
          onProgress: { updates.append($0) })
      }
      let expected = [
        "Preparing to resize macOS container…",
        "Checking macOS container…",
        "Shrinking macOS container…",
        "Shrinking macOS container (30%)…",
        "Finished resizing macOS container",
      ]
      XCTAssertEqual(updates.values, expected)
      let logged = log.snapshot().filter { $0.source == "diskutil" && $0.level == .progress }
      XCTAssertEqual(logged.map(\.message), expected)
    }

    func testFreeAndResizePathsUseFreshIdentitiesAndCheckpointBeforeContinuation() throws {
      for kind in ["free", "resize"] {
        let fixture = try InputFixture(kind: kind)
        defer { fixture.remove() }
        try fixture.prepare()
        let expected = kind == "resize" ? ["apfs", "addPartition"] : ["addPartition"]
        XCTAssertEqual(Array(fixture.commands.prefix(expected.count)).map { $0[0] }, expected)
        if kind == "resize" {
          XCTAssertEqual(
            fixture.commands[0],
            [
              "apfs", "resizeContainer", "disk0s2",
              String(
                fixture.original.disk.snapshot.partitions[1].size - fixture.approved.lengthBytes),
            ])
        }
        XCTAssertEqual(
          fixture.commands[kind == "resize" ? 1 : 0],
          ["addPartition", "disk0s2", "apfs", "Omarchy", String(fixture.firmware.stubBytes)])
        let transcript = try Data(contentsOf: fixture.journal)
        let validated = try AppleInstallerTrustCore().validateEngineTranscript(transcript)
        XCTAssertEqual(validated.plan, fixture.approved)
        XCTAssertEqual(validated.checkpoints.map(\.identifier), ["apfs-target-prepared"])
        let evidence = try NativeAPFSTargetEvidence.read(Data(contentsOf: fixture.evidence))
        XCTAssertEqual(evidence.partitionIdentifier, "disk0s9")
        XCTAssertEqual(evidence.offsetBytes, fixture.approved.offsetBytes)
        XCTAssertEqual(evidence.sizeBytes, fixture.firmware.stubBytes)
        XCTAssertEqual(fixture.commands.count, fixture.intentChecks)
        let count = fixture.commands.count
        try fixture.prepare()
        XCTAssertEqual(
          fixture.commands.count, count,
          "A completed native APFS checkpoint must never replay commands")
      }
    }

    /// Installing next to an earlier installation: free space before it, or
    /// space taken from macOS, never touches the installation that stays.
    func testDeveloperStubNameOverridesAPFSStubLabel() throws {
      let fixture = try InputFixture(kind: "free", developerStubName: "Aurora Developer")
      defer { fixture.remove() }
      try fixture.prepare()
      XCTAssertEqual(
        fixture.commands[0],
        [
          "addPartition", "disk0s2", "apfs", "Aurora Developer",
          String(fixture.firmware.stubBytes),
        ])
    }

    func testFreeAndResizePlansNextToAnExistingInstallationNeverReachIt() throws {
      for kind in ["free", "resize"] {
        let fixture = try InputFixture(kind: kind, existingInstallation: true)
        defer { fixture.remove() }
        let known = try NativeKnownInstallations.recognize(fixture.original.disk)
        XCTAssertEqual(known.map(\.sourceIdentifier), ["disk0s4"])
        XCTAssertFalse(
          known[0].overlaps(
            offsetBytes: fixture.approved.offsetBytes, lengthBytes: fixture.approved.lengthBytes))
        let before = fixture.snapshot.partitions.filter {
          $0.uuid.hasPrefix("00000000-0000-0000-0000-0000000005")
        }
        XCTAssertEqual(before.count, 4)
        try fixture.prepare()
        let validated = try AppleInstallerTrustCore().validateEngineTranscript(
          Data(contentsOf: fixture.journal))
        XCTAssertEqual(validated.checkpoints.map(\.identifier), ["apfs-target-prepared"])
        // The kept installation's partitions are exactly as they were.
        for part in before {
          XCTAssertTrue(
            fixture.snapshot.partitions.contains { $0 == part && $0.identifier == part.identifier })
        }
      }
    }

    func testDuplicateStubLabelIsDisambiguatedBeforeCreatingAPFSContainer() throws {
      XCTAssertEqual(
        NativeAPFSExecution.uniqueStubLabel(
          base: "Aurora Fedora Remix", existingNames: ["Macintosh HD"]),
        "Aurora Fedora Remix")
      XCTAssertEqual(
        NativeAPFSExecution.uniqueStubLabel(
          base: "Aurora Fedora Remix", existingNames: ["aurora fedora remix"]),
        "Aurora Fedora Remix 2")
      XCTAssertEqual(
        NativeAPFSExecution.uniqueStubLabel(
          base: "Aurora Fedora Remix",
          existingNames: ["Aurora Fedora Remix", "Aurora Fedora Remix 2 - Data"]),
        "Aurora Fedora Remix 3")

      // The payload's full name becomes the startup name; a volume that
      // already has it gets " 2".
      let fixture = try InputFixture(
        kind: "free", label: AuroraDistribution.arch.title, existingInstallation: true,
        existingName: "Aurora Arch Linux ARM")
      defer { fixture.remove() }
      try fixture.prepare()
      XCTAssertTrue(
        fixture.commands.contains {
          $0.first == "addPartition" && $0.contains("Aurora Arch Linux ARM 2")
        },
        "Expected addPartition to disambiguate colliding stub name: \(fixture.commands)")
    }

    func testANewStartupVolumeIsNamedAuroraAndTheDistribution() throws {
      // The payload names the entry by its full name; the volume gets Aurora
      // and the distribution as the chooser names it, with no desktop.
      let fixture = try InputFixture(
        kind: "free", label: AuroraDistribution.debian.title, existingInstallation: true)
      defer { fixture.remove() }
      try fixture.prepare()
      XCTAssertTrue(
        fixture.commands.contains {
          $0.first == "addPartition" && $0.contains("Aurora Debian Testing")
        },
        "Expected the startup name: \(fixture.commands)")
      // An earlier or unknown payload name is kept as published.
      XCTAssertEqual(DistributionRegistry.startupVolumeName(forPayloadName: "Omarchy"), "Omarchy")
      XCTAssertEqual(DistributionRegistry.startupVolumeName(forPayloadName: "Fixture"), "Fixture")
    }

    func testAKnownInstallationOverlapsOnlyTheBytesItOccupies() {
      let known = NativeKnownInstallation(
        sourceIdentifier: "disk0s4", offsetBytes: 1_000, lengthBytes: 500)
      XCTAssertFalse(known.overlaps(offsetBytes: 0, lengthBytes: 1_000))
      XCTAssertFalse(known.overlaps(offsetBytes: 1_500, lengthBytes: 10))
      XCTAssertTrue(known.overlaps(offsetBytes: 0, lengthBytes: 1_001))
      XCTAssertTrue(known.overlaps(offsetBytes: 1_499, lengthBytes: 1))
      XCTAssertTrue(known.overlaps(offsetBytes: 1_200, lengthBytes: 10))
      XCTAssertTrue(known.overlaps(offsetBytes: 0, lengthBytes: 4_000))
      XCTAssertTrue(known.overlaps(offsetBytes: UInt64.max, lengthBytes: 2))
    }

    func testEveryJournalRecordIsTimedBesideTheJournal() throws {
      let fixture = try InputFixture(kind: "resize")
      defer { fixture.remove() }
      let timing = InstallerTimingRecorder(operation: "install")
      timing.attach(journal: fixture.journal)
      try InstallerTimingRecorder.$current.withValue(timing) { try fixture.prepare() }
      let records = timing.entries.compactMap { entry -> String? in
        guard case .record(let sequence, let type, let name, _) = entry else { return nil }
        return "\(sequence) \(type) \(name)"
      }
      XCTAssertEqual(
        records,
        [
          "1 inspection ", "2 inventory ", "3 plan ", "4 event apfs_preparation_started",
          "5 checkpoint apfs-target-prepared",
        ])
      let sidecar = try String(
        contentsOfFile: fixture.journal.path + InstallerTimingRecorder.fileSuffix, encoding: .utf8)
      let lines = sidecar.split(separator: "\n")
      XCTAssertTrue(lines[0].contains(#""type":"attempt""#))
      XCTAssertEqual(lines.filter { $0.contains(#""type":"record""#) }.count, 5)
      XCTAssertTrue(lines.contains { $0.contains(#""name":"apfs_collect""#) })
      // The journal itself keeps its exact contract.
      let validated = try AppleInstallerTrustCore().validateEngineTranscript(
        Data(contentsOf: fixture.journal))
      XCTAssertEqual(validated.checkpoints.map(\.identifier), ["apfs-target-prepared"])
    }

    func testChangedMinimumOrLayoutStopsBeforeIntentAndCommands() throws {
      for fault in ["minimum", "partition", "identity-check", "source-owner"] {
        let fixture = try InputFixture(kind: "resize")
        defer { fixture.remove() }
        fixture.fault = fault
        XCTAssertThrowsError(try fixture.prepare())
        XCTAssertTrue(fixture.commands.isEmpty)
        let bytes = try Data(contentsOf: fixture.journal)
        XCTAssertTrue(bytes.isEmpty || NativeInstallAdmission.provesNoMutation(bytes))
      }
    }

    func testRecoveryIncompatibleLabelsAreRejectedBeforeIntent() throws {
      for label in [
        String(repeating: "a", count: 81), "Aurora/Linux", "Aurora\nLinux", "Aurora\u{7f}",
      ] {
        let fixture = try InputFixture(kind: "free", label: label)
        defer { fixture.remove() }
        XCTAssertThrowsError(try fixture.prepare()) {
          XCTAssertEqual($0 as? NativeAPFSError, .invalidLabel)
        }
        XCTAssertTrue(fixture.commands.isEmpty)
        XCTAssertTrue(
          try NativeInstallAdmission.provesNoMutation(Data(contentsOf: fixture.journal)))
      }
    }

    func testCompletedTargetKeepsTheOriginalSourceOwnerProofAcrossAttempts() throws {
      let fixture = try InputFixture(kind: "free")
      defer { fixture.remove() }
      try fixture.prepare()
      let different = try NativeSourceBootstrap(
        systemUUID: fixture.sourceBootstrap.systemUUID,
        groupUUID: fixture.sourceBootstrap.groupUUID,
        ownerUUID: "00000000-0000-0000-0000-000000000104")
      XCTAssertThrowsError(
        try fixture.execution.prepareTarget(
          journal: fixture.journal,
          authorization: fixture.authorization, sourceBootstrap: different)
      ) {
        XCTAssertEqual($0 as? NativeHandoffValidationError, .invalidOwner)
      }
      XCTAssertEqual(fixture.commands.count, 6)
    }

    func testSafeFreshMinimumChangesPreserveTheApprovedHeaderAndUseTheNewBound() throws {
      let fixture = try InputFixture(kind: "resize")
      defer { fixture.remove() }
      try fixture.transcript.write(to: fixture.journal)
      fixture.fault = "minimum-safe"
      try fixture.prepare()
      XCTAssertEqual(
        try Data(contentsOf: fixture.journal).prefix(fixture.transcript.count), fixture.transcript)
      XCTAssertEqual(fixture.commands.count, 7)
    }

    func testOnResizeCompleteFiresOnlyAfterResizeContainerFinishes() throws {
      let fixture = try InputFixture(kind: "resize")
      defer { fixture.remove() }
      let recorded = APFSProgressRecorder()
      try fixture.execution.prepareTarget(
        journal: fixture.journal, authorization: fixture.authorization,
        sourceBootstrap: fixture.sourceBootstrap, onProgress: nil,
        onResizeComplete: {
          recorded.append(
            fixture.commands.map { $0.prefix(2).joined(separator: " ") }.joined(separator: ","))
        })
      XCTAssertEqual(recorded.values, ["apfs resizeContainer"])
      XCTAssertEqual(fixture.commands.count, 7)
      XCTAssertEqual(fixture.commands[1].first, "addPartition")
    }

    func testAMinimumThatNoLongerFitsTheApprovedSizeIsReportedWithTheSizes() throws {
      let fixture = try InputFixture(kind: "resize")
      defer { fixture.remove() }
      fixture.fault = "minimum-grown"
      XCTAssertThrowsError(try fixture.prepare()) { error in
        guard let shortfall = error as? ApprovedSpaceShortfall else {
          return XCTFail("expected ApprovedSpaceShortfall, got \(error)")
        }
        XCTAssertEqual(shortfall.approvedBytes, fixture.approved.lengthBytes)
        XCTAssertEqual(
          shortfall.availableBytes, fixture.approved.lengthBytes - NativeInspectionMath.unit)
        let (reason, summary) = NativeInstallerExecutor.executionFailure(error)
        XCTAssertEqual(reason, .approvedSpaceChanged)
        XCTAssertEqual(summary, shortfall.summary)
      }
      XCTAssertTrue(fixture.commands.isEmpty)
      let bytes = try Data(contentsOf: fixture.journal)
      XCTAssertTrue(bytes.isEmpty || NativeInstallAdmission.provesNoMutation(bytes))
    }

    func testSnapshotsAreNamedOnlyWhenThePreferredMinimumIsWellAboveTheUsedSpace() {
      func facts(preferred: UInt64) -> NativeContainerFacts {
        // 200 GB used: with the 38 GB reserve macOS keeps at least 238 GB.
        NativeContainerFacts(
          storeUUID: "S", capacity: 500_000_000_000, free: 300_000_000_000,
          preferredMinimum: preferred, systems: [])
      }
      XCTAssertEqual(NativeDiskInventory.preferredMinimumExcess(facts(preferred: 0)), 0)
      let excess = NativeDiskInventory.preferredMinimumExcess(facts(preferred: 280_000_000_000))
      XCTAssertGreaterThan(excess, ApprovedSpaceShortfall.snapshotThresholdBytes)
      XCTAssertLessThanOrEqual(excess, 42_000_000_000)

      let plain = ApprovedSpaceShortfall(
        approvedBytes: 180_000_000_000, availableBytes: 175_349_000_000,
        snapshotHeldBytes: ApprovedSpaceShortfall.snapshotThresholdBytes)
      XCTAssertEqual(
        plain.summary, "macOS can now give up 175.3 GB, less than the 180.0 GB you approved.")
      XCTAssertTrue(ApprovedSpaceShortfall.isSummary(plain.summary))
      XCTAssertFalse(ApprovedSpaceShortfall.namesSnapshots(plain.summary))

      let held = ApprovedSpaceShortfall(
        approvedBytes: 180_000_000_001, availableBytes: 139_999_999_999,
        snapshotHeldBytes: 41_250_000_000)
      XCTAssertEqual(
        held.summary,
        "macOS can now give up 139.9 GB, less than the 180.1 GB you approved. APFS snapshots, "
          + "such as local Time Machine snapshots, hold about 41.2 GB of what macOS keeps.")
      XCTAssertTrue(ApprovedSpaceShortfall.namesSnapshots(held.summary))
      XCTAssertLessThanOrEqual(held.summary.count, EngineFailureNotice.maximumSummaryCharacters)
      XCTAssertTrue(held.summary.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value < 127 })
    }

    func testChangedResizeResultTargetOrUnrelatedPartitionNeverGetsACheckpoint() throws {
      for fault in [
        "resize-rounding", "target-offset", "target-size", "target-label", "unrelated",
        "command-error",
      ] {
        let fixture = try InputFixture(kind: fault == "resize-rounding" ? "resize" : "free")
        defer { fixture.remove() }
        fixture.fault = fault
        XCTAssertThrowsError(try fixture.prepare(), fault)
        let bytes = try Data(contentsOf: fixture.journal)
        XCTAssertFalse(NativeInstallAdmission.provesNoMutation(bytes))
        XCTAssertTrue(
          try AppleInstallerTrustCore().validateEngineTranscript(bytes).checkpoints.isEmpty)
        let count = fixture.commands.count
        fixture.fault = nil
        XCTAssertThrowsError(try fixture.prepare()) {
          XCTAssertEqual($0 as? NativeAPFSError, .ambiguousMutation)
        }
        XCTAssertEqual(
          fixture.commands.count, count,
          "An incomplete intent is ambiguous even if a plausible target exists")
      }
    }

    func testAPFSResizeVerificationFailureReportsLayoutMatchSeparatelyFromJournal() throws {
      let unchangedFixture = try InputFixture(kind: "resize")
      defer { unchangedFixture.remove() }
      unchangedFixture.fault = "resize-verify-unchanged"
      XCTAssertThrowsError(try unchangedFixture.prepare()) {
        let expected = APFSResizeVerificationFailure(layoutUnchanged: true)
        XCTAssertEqual($0 as? APFSResizeVerificationFailure, expected)
        XCTAssertLessThanOrEqual(
          expected.summary.count, EngineFailureNotice.maximumSummaryCharacters)
        XCTAssertTrue(
          expected.summary.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value < 127 })
      }
      let unchangedJournal = try Data(contentsOf: unchangedFixture.journal)
      XCTAssertFalse(NativeInstallAdmission.provesNoMutation(unchangedJournal))

      let changedFixture = try InputFixture(kind: "resize")
      defer { changedFixture.remove() }
      changedFixture.fault = "resize-verify-changed"
      XCTAssertThrowsError(try changedFixture.prepare()) {
        let expected = APFSResizeVerificationFailure(layoutUnchanged: false)
        XCTAssertEqual($0 as? APFSResizeVerificationFailure, expected)
        XCTAssertFalse(expected.summary.contains("partition layout still matches"))
      }

      let otherFixture = try InputFixture(kind: "resize")
      defer { otherFixture.remove() }
      otherFixture.fault = "resize-other-removal-failure"
      XCTAssertThrowsError(try otherFixture.prepare()) {
        XCTAssertTrue($0 is RemovalFailure, "Unrelated diskutil failures must not match -69716")
      }
    }

    func testAPFSResizeContainerFailureClassifies69606AndPreservesRetryGuard() throws {
      let unchangedFixture = try InputFixture(kind: "resize")
      defer { unchangedFixture.remove() }
      unchangedFixture.fault = "resize-container-unchanged"
      XCTAssertThrowsError(try unchangedFixture.prepare()) {
        let expected = APFSResizeContainerFailure(layoutUnchanged: true)
        XCTAssertEqual($0 as? APFSResizeContainerFailure, expected)
        XCTAssertLessThanOrEqual(
          expected.summary.count, EngineFailureNotice.maximumSummaryCharacters)
        XCTAssertTrue(
          expected.summary.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value < 127 })
        XCTAssertTrue(expected.summary.contains("-69606"), expected.summary)
        XCTAssertTrue(
          expected.summary.contains("internal APFS structures could not be confirmed unchanged"),
          expected.summary)
      }
      XCTAssertEqual(unchangedFixture.commands.count, 1)
      let unchangedJournal = try Data(contentsOf: unchangedFixture.journal)
      XCTAssertFalse(NativeInstallAdmission.provesNoMutation(unchangedJournal))
      XCTAssertTrue(
        try AppleInstallerTrustCore().validateEngineTranscript(unchangedJournal).checkpoints
          .isEmpty)
      unchangedFixture.fault = nil
      XCTAssertThrowsError(try unchangedFixture.prepare()) {
        XCTAssertEqual($0 as? NativeAPFSError, .ambiguousMutation)
      }
      XCTAssertEqual(unchangedFixture.commands.count, 1)

      let changedFixture = try InputFixture(kind: "resize")
      defer { changedFixture.remove() }
      changedFixture.fault = "resize-container-changed"
      XCTAssertThrowsError(try changedFixture.prepare()) {
        let expected = APFSResizeContainerFailure(layoutUnchanged: false)
        XCTAssertEqual($0 as? APFSResizeContainerFailure, expected)
        XCTAssertFalse(expected.summary.contains("Partition sizes match"))
      }
      XCTAssertEqual(changedFixture.commands.count, 1)
      let changedJournal = try Data(contentsOf: changedFixture.journal)
      XCTAssertFalse(NativeInstallAdmission.provesNoMutation(changedJournal))
      changedFixture.fault = nil
      XCTAssertThrowsError(try changedFixture.prepare()) {
        XCTAssertEqual($0 as? NativeAPFSError, .ambiguousMutation)
      }
      XCTAssertEqual(changedFixture.commands.count, 1)

      let snapshotFailedFixture = try InputFixture(kind: "resize")
      defer { snapshotFailedFixture.remove() }
      snapshotFailedFixture.fault = "resize-container-snapshot-failed"
      XCTAssertThrowsError(try snapshotFailedFixture.prepare()) {
        XCTAssertEqual(
          $0 as? APFSResizeContainerFailure,
          APFSResizeContainerFailure(layoutUnchanged: false))
      }

      let messageOnlyFixture = try InputFixture(kind: "resize")
      defer { messageOnlyFixture.remove() }
      messageOnlyFixture.fault = "resize-container-message-only"
      XCTAssertThrowsError(try messageOnlyFixture.prepare()) {
        XCTAssertEqual(
          $0 as? APFSResizeContainerFailure,
          APFSResizeContainerFailure(layoutUnchanged: true))
      }

      let nearCodeFixture = try InputFixture(kind: "resize")
      defer { nearCodeFixture.remove() }
      nearCodeFixture.fault = "resize-near-69606"
      XCTAssertThrowsError(try nearCodeFixture.prepare()) {
        XCTAssertTrue($0 is RemovalFailure, "Codes like -696060 must not match -69606")
      }
    }

    func testInterruptedInitialHeaderCanResumeButForeignBytesCannot() throws {
      for length in [0, 1, 50, 200] {
        let fixture = try InputFixture(kind: "free")
        defer { fixture.remove() }
        try fixture.transcript.prefix(length).write(to: fixture.journal)
        try fixture.prepare()
        XCTAssertEqual(fixture.commands.count, 6)
      }
      let fixture = try InputFixture(kind: "free")
      defer { fixture.remove() }
      try Data("foreign header".utf8).write(to: fixture.journal)
      XCTAssertThrowsError(try fixture.prepare())
      XCTAssertTrue(fixture.commands.isEmpty)
    }

    func testEvidenceWithoutCheckpointIsAmbiguousAndChangedCompletedIdentityIsRefused() throws {
      let incomplete = try InputFixture(kind: "free")
      defer { incomplete.remove() }
      try incomplete.prepare()
      var records = try Data(contentsOf: incomplete.journal).split(separator: UInt8(10)).map {
        Data($0)
      }
      records.removeLast()
      try
        (records.reduce(into: Data()) {
          $0.append($1)
          $0.append(10)
        }).write(to: incomplete.journal)
      XCTAssertTrue(FileManager.default.fileExists(atPath: incomplete.evidence.path))
      XCTAssertThrowsError(try incomplete.prepare()) {
        XCTAssertEqual($0 as? NativeAPFSError, .ambiguousMutation)
      }
      XCTAssertEqual(incomplete.commands.count, 6)

      let completed = try InputFixture(kind: "free")
      defer { completed.remove() }
      try completed.prepare()
      let target = try XCTUnwrap(
        completed.snapshot.partitions.firstIndex { $0.identifier == "disk0s9" })
      completed.snapshot.partitions[target].size += 4096
      XCTAssertThrowsError(try completed.prepare()) {
        XCTAssertEqual($0 as? NativeAPFSError, .changedTarget)
      }
      XCTAssertEqual(completed.commands.count, 6)
    }

    func testSourceControlsAndRestoreArchiveMustBeAdmittedBeforeDiskWork() async throws {
      let fixture = try InputFixture(kind: "free")
      defer { fixture.remove() }
      let facts = NativeFirmwareSelection.Facts(
        deviceIdentifier: fixture.original.deviceIdentifier,
        hardware: fixture.original.hardware)
      let refused = NativeAPFSPreparer(
        owner: geteuid(), platform: fixture.platform,
        firmwareFacts: { facts }, admitRestore: { _ in throw NativeAPFSError.invalidPlan })
      do {
        _ = try await refused.preflight(fixture.package)
        XCTFail("Expected archive admission failure")
      } catch {}
      XCTAssertTrue(fixture.commands.isEmpty)
      XCTAssertTrue(try Data(contentsOf: fixture.journal).isEmpty)
      let accepted = NativeAPFSPreparer(
        owner: geteuid(), platform: fixture.platform,
        firmwareFacts: { facts }, admitRestore: { _ in })
      let preparedValue = try await accepted.preflight(fixture.package)
      let prepared = try XCTUnwrap(preparedValue)
      XCTAssertTrue(fixture.commands.isEmpty)
      try prepared.prepareTarget(
        journal: fixture.journal, authorization: fixture.authorization,
        sourceBootstrap: fixture.sourceBootstrap)
      XCTAssertEqual(fixture.commands.count, 6)
    }

    func testVolumePreparationIsCoveredByTheAPFSIntentAndCannotReplayAnInterruption() throws {
      for command in 2...6 {
        let fixture = try InputFixture(kind: "free")
        defer { fixture.remove() }
        fixture.stopAtCommand = command
        XCTAssertThrowsError(try fixture.prepare())
        XCTAssertEqual(fixture.commands.count, command)
        XCTAssertTrue(
          try AppleInstallerTrustCore().validateEngineTranscript(
            Data(contentsOf: fixture.journal)
          ).checkpoints.isEmpty)
        fixture.stopAtCommand = nil
        XCTAssertThrowsError(try fixture.prepare())
        XCTAssertEqual(fixture.commands.count, command)
      }
    }

    func testVolumePreparationPreservesAutomaticVolumesAndReconcilesAMountFailure() throws {
      for fault in ["automatic-volumes", "system-mount-error"] {
        let fixture = try InputFixture(kind: "free")
        defer { fixture.remove() }
        fixture.fault = fault
        try fixture.prepare()
        XCTAssertEqual(fixture.commands.count, fault == "automatic-volumes" ? 4 : 6)
        let receipt = try NativeStubVolumes.read(
          Data(
            contentsOf: URL(
              fileURLWithPath: fixture.journal.path + ".native-stub-volumes.evidence")))
        XCTAssertEqual(receipt.volumes.count, 4)
        try fixture.prepare()
        XCTAssertEqual(fixture.commands.count, fault == "automatic-volumes" ? 4 : 6)
      }
    }

    /// macOS 27.2 can give the new container an Update volume; it stays as it is.
    func testTheUpdateVolumeMacOS27AddsToTheNewContainerIsKept() throws {
      let fixture = try InputFixture(kind: "free")
      defer { fixture.remove() }
      fixture.fault = "update-volume"
      try fixture.prepare()
      XCTAssertEqual(fixture.commands.count, 6)
      let receipt = try NativeStubVolumes.read(
        Data(
          contentsOf: URL(
            fileURLWithPath: fixture.journal.path + ".native-stub-volumes.evidence")))
      XCTAssertEqual(receipt.volumes.count, 5)
      XCTAssertEqual(receipt.volumes.filter { $0.roles == ["Update"] }.map(\.group), [nil])
      try fixture.prepare()
      XCTAssertEqual(fixture.commands.count, 6)
    }

    func testALateUpdateVolumeInTheStartupContainerIsAcceptedOnResumeAndDuringPreparation() throws {
      let update = RemovalVolume(
        uuid: "00000000-0000-0000-0000-000000000470", name: "Update",
        roles: ["Update"], identifier: "disk8s5")
      let secondUpdate = RemovalVolume(
        uuid: "00000000-0000-0000-0000-000000000471", name: "Update",
        roles: ["Update"], identifier: "disk8s6")
      let groupedUpdate = RemovalVolume(
        uuid: "00000000-0000-0000-0000-000000000472", name: "Update",
        roles: ["Update"], group: "00000000-0000-0000-0000-000000000900", identifier: "disk8s5")
      let unrelated = RemovalVolume(
        uuid: "00000000-0000-0000-0000-000000000473", name: "VM",
        roles: ["VM"], identifier: "disk8s5")

      // Appears after APFS preparation recorded the container's volumes.
      let resumeFixture = try InputFixture(kind: "free")
      defer { resumeFixture.remove() }
      try resumeFixture.prepare()
      let index = try XCTUnwrap(
        resumeFixture.snapshot.containers.firstIndex { $0.storeUUID.hasSuffix("000009") })
      let base = resumeFixture.snapshot.containers[index]
      resumeFixture.snapshot.containers[index] = RemovalContainer(
        uuid: base.uuid, storeUUID: base.storeUUID, volumes: base.volumes + [update])
      try resumeFixture.prepare()
      XCTAssertEqual(resumeFixture.commands.count, 6)

      // Refusals: two Update volumes, a grouped Update volume, or an unrelated volume.
      for extra in [[update, secondUpdate], [groupedUpdate], [unrelated]] {
        resumeFixture.snapshot.containers[index] = RemovalContainer(
          uuid: base.uuid, storeUUID: base.storeUUID, volumes: base.volumes + extra)
        XCTAssertThrowsError(try resumeFixture.prepare())
        XCTAssertEqual(resumeFixture.commands.count, 6)
      }

      // Appears mid-preparation (between mutate calls, or during a mutate command).
      for fault in ["late-update-before-mutate", "late-update-during-mutate"] {
        let fixture = try InputFixture(kind: "free")
        defer { fixture.remove() }
        fixture.fault = fault
        try fixture.prepare()
        XCTAssertEqual(fixture.commands.count, 6)
        let receipt = try NativeStubVolumes.read(
          Data(
            contentsOf: URL(
              fileURLWithPath: fixture.journal.path + ".native-stub-volumes.evidence")))
        XCTAssertEqual(receipt.volumes.count, 5, fault)
        XCTAssertEqual(receipt.volumes.filter { $0.roles == ["Update"] }.map(\.group), [nil], fault)
      }

      // Refusals mid-preparation: grouped or duplicate Update volume.
      for fault in ["late-grouped-update-during-mutate", "late-duplicate-update-during-mutate"] {
        let fixture = try InputFixture(kind: "free")
        defer { fixture.remove() }
        fixture.fault = fault
        XCTAssertThrowsError(try fixture.prepare(), fault)
        XCTAssertTrue(
          try AppleInstallerTrustCore().validateEngineTranscript(
            Data(contentsOf: fixture.journal)
          ).checkpoints.isEmpty, fault)
      }
    }

    /// macOS can create its first Update volume in its own container at any
    /// moment, for example while the installer waits for the shrink.
    func testAnUpdateVolumeMacOSAddsToItsOwnContainerDoesNotStopPreparation() throws {
      let update = RemovalVolume(
        uuid: "00000000-0000-0000-0000-000000000480", name: "Update",
        roles: ["Update"], identifier: "disk3s9")
      let undisturbed = try InputFixture(kind: "resize")
      defer { undisturbed.remove() }
      undisturbed.addMacOSContainer()
      try undisturbed.prepare()
      XCTAssertGreaterThan(undisturbed.snapshotReads, 3)

      // Read 1 is before the shrink, 2 after it, 3 after the new partition.
      for read in 1...undisturbed.snapshotReads {
        let fixture = try InputFixture(kind: "resize")
        defer { fixture.remove() }
        fixture.addMacOSContainer()
        fixture.macOSVolumesBeforeRead = (read, [update])
        try fixture.prepare()
        XCTAssertEqual(fixture.commands, undisturbed.commands, "read \(read)")
        XCTAssertEqual(
          try AppleInstallerTrustCore().validateEngineTranscript(
            Data(contentsOf: fixture.journal)
          ).checkpoints.map(\.identifier), ["apfs-target-prepared"], "read \(read)")
      }

      let second = RemovalVolume(
        uuid: "00000000-0000-0000-0000-000000000481", name: "Update",
        roles: ["Update"], identifier: "disk3s10")
      let grouped = RemovalVolume(
        uuid: "00000000-0000-0000-0000-000000000482", name: "Update",
        roles: ["Update"], group: "00000000-0000-0000-0000-000000000900", identifier: "disk3s9")
      let other = RemovalVolume(
        uuid: "00000000-0000-0000-0000-000000000483", name: "Other",
        roles: [], identifier: "disk3s9")
      for volumes in [[update, second], [grouped], [other]] {
        for read in 1...3 {
          let fixture = try InputFixture(kind: "resize")
          defer { fixture.remove() }
          fixture.addMacOSContainer()
          fixture.macOSVolumesBeforeRead = (read, volumes)
          XCTAssertThrowsError(try fixture.prepare(), "read \(read)")
          XCTAssertEqual(fixture.commands.count, read - 1)
        }
      }
    }

    func testWrongVolumeGraphAndUnrelatedChangesCannotPublishAnAPFSCheckpoint() throws {
      for fault in [
        "duplicate-preboot", "wrong-group", "unrelated-volume", "renumber-before-command",
        "duplicate-update", "grouped-update",
      ] {
        let fixture = try InputFixture(kind: "free")
        defer { fixture.remove() }
        fixture.fault = fault
        XCTAssertThrowsError(try fixture.prepare(), fault)
        XCTAssertTrue(
          try AppleInstallerTrustCore().validateEngineTranscript(
            Data(contentsOf: fixture.journal)
          ).checkpoints.isEmpty)
      }
    }

    func testCompletedVolumeReceiptIsRequiredAndTheGroupIsRevalidatedOnResume() throws {
      for fault in ["missing", "group", "name", "duplicate"] {
        let fixture = try InputFixture(kind: "free")
        defer { fixture.remove() }
        try fixture.prepare()
        let file = URL(fileURLWithPath: fixture.journal.path + ".native-stub-volumes.evidence")
        if fault == "missing" {
          try FileManager.default.removeItem(at: file)
        } else {
          let index = try XCTUnwrap(
            fixture.snapshot.containers.firstIndex { $0.storeUUID.hasSuffix("000009") })
          let old = fixture.snapshot.containers[index]
          var volumes = old.volumes
          let data = volumes[0]
          volumes[0] = RemovalVolume(
            uuid: data.uuid,
            name: fault == "name" ? "Changed" : data.name, roles: data.roles,
            group: fault == "group" ? "00000000-0000-0000-0000-000000000901" : data.group,
            identifier: data.identifier)
          if fault == "duplicate" { volumes.append(data) }
          fixture.snapshot.containers[index] = RemovalContainer(
            uuid: old.uuid, storeUUID: old.storeUUID, volumes: volumes)
        }
        XCTAssertThrowsError(try fixture.prepare(), fault)
        XCTAssertEqual(fixture.commands.count, 6)
      }
    }

    func testCompletedJournalIsRetiredWhenRemovedPartitionsReturnDiskToFreshLayout() throws {
      for kind in ["free", "resize"] {
        let fixture = try InputFixture(kind: kind)
        defer { fixture.remove() }
        let priorTranscript = try fixture.writeCompletedPriorInstallJournal()
        let priorCommands = fixture.commands.count
        fixture.snapshot = fixture.original.disk.snapshot

        try fixture.prepare()

        XCTAssertGreaterThan(fixture.commands.count, priorCommands)
        let freshTranscript = try Data(contentsOf: fixture.journal)
        let validated = try AppleInstallerTrustCore().validateEngineTranscript(freshTranscript)
        XCTAssertNil(validated.completion)
        XCTAssertEqual(validated.checkpoints.map(\.identifier), ["apfs-target-prepared"])
        let retiredRoot = fixture.root.appendingPathComponent(
          "retired-execution-journals", isDirectory: true)
        let retiredDirs = try FileManager.default.contentsOfDirectory(atPath: retiredRoot.path)
        XCTAssertEqual(retiredDirs.count, 1)
        let retiredDir = retiredRoot.appendingPathComponent(retiredDirs[0], isDirectory: true)
        let retiredJournal = retiredDir.appendingPathComponent(fixture.journal.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: retiredJournal), priorTranscript)
        XCTAssertTrue(
          FileManager.default.fileExists(
            atPath: retiredJournal.path + ".stub-and-esp-installed.evidence"))
        XCTAssertFalse(
          FileManager.default.fileExists(
            atPath: fixture.journal.path + ".stub-and-esp-installed.evidence"))
      }
    }

    func testCompletedJournalIsNotRetiredWhenPartitionsRemainLayoutChangesOrIncomplete() throws {
      // Subcase A: stub still exists (modified) -> fail closed, do not retire.
      let stillPresent = try InputFixture(kind: "free")
      defer { stillPresent.remove() }
      _ = try stillPresent.writeCompletedPriorInstallJournal()
      let stubIndex = try XCTUnwrap(
        stillPresent.snapshot.partitions.firstIndex { $0.identifier == "disk0s9" })
      stillPresent.snapshot.partitions[stubIndex].size += 4096
      let presentCommands = stillPresent.commands.count
      XCTAssertThrowsError(try stillPresent.prepare()) {
        XCTAssertEqual($0 as? NativeAPFSError, .changedTarget)
      }
      XCTAssertEqual(stillPresent.commands.count, presentCommands)
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: stillPresent.root.appendingPathComponent("retired-execution-journals").path))

      // Subcase B: stub removed, but recorded EFI partition UUID still exists on disk.
      let lingeringEFI = try InputFixture(kind: "free")
      defer { lingeringEFI.remove() }
      _ = try lingeringEFI.writeCompletedPriorInstallJournal()
      lingeringEFI.snapshot = lingeringEFI.original.disk.snapshot
      let isc = lingeringEFI.snapshot.partitions[0]
      lingeringEFI.snapshot.partitions[0] = RemovalPartition(
        identifier: isc.identifier, uuid: "00000000-0000-0000-0000-000000000701", type: isc.type,
        offset: isc.offset, size: isc.size, name: isc.name)
      let efiCommands = lingeringEFI.commands.count
      XCTAssertThrowsError(try lingeringEFI.prepare()) {
        XCTAssertEqual($0 as? NativeAPFSError, .changedTarget)
      }
      XCTAssertEqual(lingeringEFI.commands.count, efiCommands)
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: lingeringEFI.root.appendingPathComponent("retired-execution-journals").path))

      // Subcase C: all partitions removed, but layout changed from the approved plan.
      let changedLayout = try InputFixture(kind: "free")
      defer { changedLayout.remove() }
      _ = try changedLayout.writeCompletedPriorInstallJournal()
      changedLayout.snapshot = changedLayout.original.disk.snapshot
      changedLayout.fault = "partition"
      let layoutCommands = changedLayout.commands.count
      XCTAssertThrowsError(try changedLayout.prepare()) {
        XCTAssertEqual($0 as? NativeAPFSError, .changedTarget)
      }
      XCTAssertEqual(changedLayout.commands.count, layoutCommands)
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: changedLayout.root.appendingPathComponent("retired-execution-journals").path))

      // Subcase D: incomplete journal (no completion) even if disk is back to original.
      let incomplete = try InputFixture(kind: "free")
      defer { incomplete.remove() }
      try incomplete.prepare()
      incomplete.snapshot = incomplete.original.disk.snapshot
      let incompleteCommands = incomplete.commands.count
      XCTAssertThrowsError(try incomplete.prepare()) {
        XCTAssertEqual($0 as? NativeAPFSError, .changedTarget)
      }
      XCTAssertEqual(incomplete.commands.count, incompleteCommands)
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: incomplete.root.appendingPathComponent("retired-execution-journals").path))

      // Subcase E: completed journal with tampered stub-and-esp-installed evidence.
      let tampered = try InputFixture(kind: "free")
      defer { tampered.remove() }
      _ = try tampered.writeCompletedPriorInstallJournal()
      tampered.snapshot = tampered.original.disk.snapshot
      let installedFile = URL(
        fileURLWithPath: tampered.journal.path + ".stub-and-esp-installed.evidence")
      try Data("tampered".utf8).write(to: installedFile)
      let tamperedCommands = tampered.commands.count
      XCTAssertThrowsError(try tampered.prepare()) {
        XCTAssertEqual($0 as? NativeAPFSError, .ambiguousMutation)
      }
      XCTAssertEqual(tampered.commands.count, tamperedCommands)
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: tampered.root.appendingPathComponent("retired-execution-journals").path))
    }

    func testPreparerRetiresRemovedCompletedJournalEarlyAndLeavesIncompleteAlone() throws {
      let fixture = try InputFixture(kind: "free")
      defer { fixture.remove() }
      _ = try fixture.writeCompletedPriorInstallJournal()
      let facts = NativeFirmwareSelection.Facts(
        deviceIdentifier: fixture.original.deviceIdentifier,
        hardware: fixture.original.hardware)
      let preparer = NativeAPFSPreparer(
        owner: geteuid(), platform: fixture.platform,
        firmwareFacts: { facts }, admitRestore: { _ in })

      // While old stub still exists on disk, preparer refuses to retire.
      XCTAssertFalse(
        preparer.retireCompletedJournalIfRemoved(fixture.package, journal: fixture.journal))
      XCTAssertFalse(
        try NativeInstallAdmission.provesNoMutation(Data(contentsOf: fixture.journal)))

      // Once old partitions are removed and layout matches fresh plan, preparer retires cleanly.
      fixture.snapshot = fixture.original.disk.snapshot
      XCTAssertTrue(
        preparer.retireCompletedJournalIfRemoved(fixture.package, journal: fixture.journal))
      XCTAssertTrue(try Data(contentsOf: fixture.journal).isEmpty)
      XCTAssertTrue(
        try NativeInstallAdmission.provesNoMutation(Data(contentsOf: fixture.journal)))
    }

    func testRetirementMovesSidecarsBeforeJournalAndRecoversFromInterruptedRetirement() throws {
      enum InterruptedRetirement: Error { case stoppedBeforeJournalMove }

      let fixture = try InputFixture(kind: "free")
      defer { fixture.remove() }
      let priorTranscript = try fixture.writeCompletedPriorInstallJournal()
      let sidecarIdentifiers = [
        "native-source-owner", NativeStubVolumes.evidenceIdentifier,
        "apfs-target-prepared", "stub-and-esp-installed", "recovery-handoff-prepared",
      ]
      for identifier in sidecarIdentifiers {
        XCTAssertTrue(
          FileManager.default.fileExists(
            atPath: fixture.journal.path + ".\(identifier).evidence"),
          identifier)
      }

      // Interrupt right after all sidecars have been moved and fsynced, before
      // the active .jsonl journal is moved or replaced.
      let firstReason = "interrupted-first"
      let firstRetiredDir = fixture.root.appendingPathComponent(
        "retired-execution-journals/\(firstReason)", isDirectory: true)
      var verifiedOrderInsideHook = false
      do {
        let journalFile = try NativeInstallJournalFile(
          url: fixture.journal, package: fixture.package, owner: geteuid())
        XCTAssertThrowsError(
          try journalFile.transaction {
            try journalFile.retire(reason: firstReason) {
              // Active .jsonl must still hold the full completed transcript (never empty).
              XCTAssertEqual(try Data(contentsOf: fixture.journal), priorTranscript)
              XCTAssertFalse(
                FileManager.default.fileExists(
                  atPath: firstRetiredDir.appendingPathComponent(
                    fixture.journal.lastPathComponent
                  ).path))
              // Every sidecar must already be out of execution-journals/ and in retired/.
              for identifier in sidecarIdentifiers {
                let suffix = ".\(identifier).evidence"
                XCTAssertFalse(
                  FileManager.default.fileExists(atPath: fixture.journal.path + suffix), identifier)
                XCTAssertTrue(
                  FileManager.default.fileExists(
                    atPath: firstRetiredDir.appendingPathComponent(
                      fixture.journal.lastPathComponent + suffix
                    ).path),
                  identifier)
              }
              verifiedOrderInsideHook = true
              throw InterruptedRetirement.stoppedBeforeJournalMove
            }
          }
        ) {
          XCTAssertTrue($0 is InterruptedRetirement)
        }
        XCTAssertTrue(verifiedOrderInsideHook)

        // After interruption, active .jsonl is still non-empty so fresh admission
        // cannot accept an empty journal and start mutating the disk.
        let remaining = try Data(contentsOf: fixture.journal)
        XCTAssertEqual(remaining, priorTranscript)
        XCTAssertFalse(NativeInstallAdmission.provesNoMutation(remaining))
        XCTAssertThrowsError(
          try NativeInstallAdmission.check(
            package: fixture.package, journal: remaining,
            collect: {
              NativeInstallAdmissionFacts(
                deviceIdentifier: fixture.original.deviceIdentifier,
                storeIdentifier: fixture.original.disk.snapshot.disk,
                knownInstallations: [])
            },
            readEvidence: { try journalFile.readEvidence($0) })
        ) {
          XCTAssertEqual($0 as? NativeInstallAdmissionError, .invalidJournal)
        }
      }

      // Retry with the old partitions removed and new volume UUIDs for the fresh
      // install: incomplete retirement recovers cleanly and publishes fresh
      // native-stub-volumes evidence without evidenceChanged.
      fixture.snapshot = fixture.original.disk.snapshot
      fixture.uuidGeneration = "1"
      try fixture.prepare()

      let freshTranscript = try Data(contentsOf: fixture.journal)
      let validated = try AppleInstallerTrustCore().validateEngineTranscript(freshTranscript)
      XCTAssertNil(validated.completion)
      XCTAssertEqual(validated.checkpoints.map(\.identifier), ["apfs-target-prepared"])
      do {
        let reopened = try NativeInstallJournalFile(
          url: fixture.journal, package: fixture.package, owner: geteuid())
        let freshVolumes = try reopened.transaction {
          try NativeStubVolumes.read(reopened.readEvidence(NativeStubVolumes.evidenceIdentifier))
        }
        XCTAssertEqual(freshVolumes.partitionUUID, "10000000-0000-0000-0000-000000000009")
      }

      // Partial sidecar move (some sidecars already retired, others still active)
      // also recovers cleanly on retry and clears every remaining sidecar.
      let partial = try InputFixture(kind: "free")
      defer { partial.remove() }
      _ = try partial.writeCompletedPriorInstallJournal()
      let partialRetiredRoot = partial.root.appendingPathComponent(
        "retired-execution-journals", isDirectory: true)
      let partialRetired = partialRetiredRoot.appendingPathComponent(
        "interrupted-partial", isDirectory: true)
      for dir in [partialRetiredRoot, partialRetired] {
        try FileManager.default.createDirectory(
          at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      }
      for identifier in [NativeStubVolumes.evidenceIdentifier, "apfs-target-prepared"] {
        let fileName = partial.journal.lastPathComponent + ".\(identifier).evidence"
        try FileManager.default.moveItem(
          at: partial.journal.deletingLastPathComponent().appendingPathComponent(fileName),
          to: partialRetired.appendingPathComponent(fileName))
      }
      partial.snapshot = partial.original.disk.snapshot
      partial.uuidGeneration = "2"
      try partial.prepare()
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: partial.journal.path + ".stub-and-esp-installed.evidence"))
      do {
        let partialFile = try NativeInstallJournalFile(
          url: partial.journal, package: partial.package, owner: geteuid())
        let partialVolumes = try partialFile.transaction {
          try NativeStubVolumes.read(partialFile.readEvidence(NativeStubVolumes.evidenceIdentifier))
        }
        XCTAssertEqual(partialVolumes.partitionUUID, "20000000-0000-0000-0000-000000000009")
      }

      // Evidence present only in a completed retired directory (one that already
      // contains the retired .jsonl) must never satisfy retirement recovery.
      let completedRetired = try InputFixture(kind: "free")
      defer { completedRetired.remove() }
      _ = try completedRetired.writeCompletedPriorInstallJournal()
      let completedRoot = completedRetired.root.appendingPathComponent(
        "retired-execution-journals", isDirectory: true)
      let completedDir = completedRoot.appendingPathComponent(
        "already-complete", isDirectory: true)
      for dir in [completedRoot, completedDir] {
        try FileManager.default.createDirectory(
          at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      }
      try Data("prior".utf8).write(
        to: completedDir.appendingPathComponent(completedRetired.journal.lastPathComponent))
      let installedName =
        completedRetired.journal.lastPathComponent + ".stub-and-esp-installed.evidence"
      try FileManager.default.moveItem(
        at: completedRetired.journal.deletingLastPathComponent().appendingPathComponent(
          installedName),
        to: completedDir.appendingPathComponent(installedName))
      completedRetired.snapshot = completedRetired.original.disk.snapshot
      XCTAssertThrowsError(try completedRetired.prepare()) {
        XCTAssertEqual($0 as? NativeAPFSError, .ambiguousMutation)
      }
    }

    private final class InputFixture: @unchecked Sendable {
      let root: URL, journal: URL, evidence: URL
      let package: ImportedEngineHandoffPackage
      let original: NativeAPFSFacts
      let metadata: NativeInstallationMetadata
      let metadataBytes: Data
      let firmware: NativeFirmwareSelection
      let approved: ValidatedEnginePlan
      let transcript: Data
      let authorization: MachineOwnerAuthorization
      let sourceBootstrap: NativeSourceBootstrap
      var snapshot: RemovalSnapshot
      var fault: String?
      var commands = [[String]]()
      var intentChecks = 0
      var stopAtCommand: Int?
      var targetReadbacks = 0
      var uuidGeneration = "0"
      var snapshotReads = 0
      /// Volumes macOS adds to its own container just before this layout read.
      var macOSVolumesBeforeRead: (read: Int, volumes: [RemovalVolume])?

      /// The inspection vector lists partitions only.
      func addMacOSContainer() {
        let group = "00000000-0000-0000-0000-000000000490"
        snapshot.containers.append(
          RemovalContainer(
            uuid: snapshot.macOSContainerUUID, storeUUID: snapshot.macOSStoreUUID,
            volumes: [
              RemovalVolume(
                uuid: "00000000-0000-0000-0000-000000000491", name: "Macintosh HD",
                roles: ["System"], group: group, identifier: "disk3s1"),
              RemovalVolume(
                uuid: "00000000-0000-0000-0000-000000000492", name: "Data",
                roles: ["Data"], group: group, identifier: "disk3s5"),
            ]))
      }

      init(
        kind: String, label: String = "Omarchy", existingInstallation: Bool = false,
        existingName: String = "Aurora Alarm", developerStubName: String? = nil
      ) throws {
        let file = try XCTUnwrap(
          Bundle.module.url(
            forResource: "native-inspection-vectors", withExtension: "json",
            subdirectory: "Fixtures"))
        let document =
          try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        let vector = (document["vectors"] as! [[String: Any]])[0]
        func decode<T: Decodable>(_ type: T.Type, _ object: Any) throws -> T {
          try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object))
        }
        var disk = NativeCollectedDisk(
          snapshot: try decode(RemovalSnapshot.self, vector["snapshot"]!),
          containers: try decode([NativeContainerFacts].self, vector["containers"]!))
        if existingInstallation {
          disk = Self.addingAuroraInstallation(to: disk, named: existingName)
        }
        original = NativeAPFSFacts(
          deviceIdentifier: vector["device"] as! String,
          hardware: try decode(NativeInspectionHardware.self, vector["hardware"]!), disk: disk)
        snapshot = disk.snapshot
        var metadataDocument = vector["metadata"] as! [String: Any]
        var templates = metadataDocument["os_list"] as! [[String: Any]]
        templates[0]["default_os_name"] = label
        metadataDocument["os_list"] = templates
        metadataBytes = try JSONSerialization.data(
          withJSONObject: metadataDocument, options: [.sortedKeys])
        metadata = try NativeInstallationMetadata(data: metadataBytes)
        firmware = try NativeFirmwareSelection.choose(
          deviceIdentifier: original.deviceIdentifier,
          facts: .init(deviceIdentifier: original.deviceIdentifier, hardware: original.hardware),
          metadata: metadata, policy: NativeInspectionPolicy.sealed())
        let inspection = try AppleInstallerTrustCore().validateEngineTranscript(
          NativeDiskInventory.transcript(
            device: original.deviceIdentifier, snapshot: disk.snapshot,
            containers: disk.containers, metadata: metadata, stubBytes: firmware.stubBytes))
        let inventory = try XCTUnwrap(inspection.inventory)
        let candidate = try XCTUnwrap(inventory.candidates.first { $0.kind == kind })
        let identity = try NativePlanIdentity(
          engineVersion: "native-test",
          engineDigest: SHA256Digest(hashing: Data("engine".utf8)).rawValue,
          metadataDigest: SHA256Digest(hashing: metadataBytes).rawValue,
          payloadDigest: SHA256Digest(hashing: Data("payload".utf8)).rawValue)
        transcript = try NativeInstallerPlanner.transcript(
          inspection: inspection,
          request: NativePlanRequest(
            inventory: inventory, candidate: candidate,
            requestedLengthBytes: UInt64(kind == "resize" ? 40 : 80) << 30), identity: identity)
        approved = try XCTUnwrap(
          AppleInstallerTrustCore().validateEngineTranscript(transcript).plan)
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let imported = root.appendingPathComponent("imported")
        let journals = root.appendingPathComponent("execution-journals")
        for path in [root, imported, journals] {
          try FileManager.default.createDirectory(
            at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let binding = "sha256:" + String(repeating: "b", count: 64)
        journal = journals.appendingPathComponent(String(binding.dropFirst(7)) + ".jsonl")
        evidence = URL(fileURLWithPath: journal.path + ".apfs-target-prepared.evidence")
        package = ImportedEngineHandoffPackage(
          packageURL: imported, manifestURL: imported.appendingPathComponent("manifest.json"),
          requestURL: imported.appendingPathComponent("request.json"),
          identityURL: imported.appendingPathComponent("identity.json"),
          metadataURL: imported.appendingPathComponent("metadata.json"),
          payloadURL: imported.appendingPathComponent("payload.zip"),
          restoreImageURL: imported.appendingPathComponent(RestoreImageHelper.fileName),
          bindingDigest: binding, planDigest: approved.planDigest,
          deviceIdentifier: approved.deviceIdentifier,
          storeIdentifier: approved.storeIdentifier,
          developerStubName: developerStubName)
        authorization = try MachineOwnerAuthorization(
          username: "mina", password: Data("synthetic-owner".utf8))
        sourceBootstrap = try NativeSourceBootstrap(
          systemUUID: "00000000-0000-0000-0000-000000000101",
          groupUUID: "00000000-0000-0000-0000-000000000102",
          ownerUUID: "00000000-0000-0000-0000-000000000103")
        try Data().write(to: journal)
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o600], ofItemAtPath: journal.path)
        try controls()
      }

      /// A complete Aurora installation at the end of the free space, right
      /// before Apple's Recovery partition, as an earlier install leaves it.
      static func addingAuroraInstallation(
        to disk: NativeCollectedDisk, named name: String = "Aurora Alarm"
      ) -> NativeCollectedDisk {
        var snapshot = disk.snapshot
        let recovery = snapshot.partitions.first { $0.type == "Apple_APFS_Recovery" }!
        let sizes: [UInt64] = [2_499_805_184, 524_288_000, 1 << 30, 4 << 30]
        var offset = recovery.offset - sizes.reduce(0, +)
        let types = ["Apple_APFS", "EFI", "Linux Filesystem", "Linux Filesystem"]
        let names = ["", "EFI - AUROR", "", ""]
        for index in sizes.indices {
          snapshot.partitions.append(
            RemovalPartition(
              identifier: "disk0s\(index + 4)",
              uuid: "00000000-0000-0000-0000-0000000005\(index)0", type: types[index],
              offset: offset, size: sizes[index], name: names[index]))
          offset += sizes[index]
        }
        snapshot.partitions.sort { $0.offset < $1.offset }
        let store = "00000000-0000-0000-0000-000000000500"
        let group = "00000000-0000-0000-0000-000000000590"
        snapshot.containers.append(
          RemovalContainer(
            uuid: "00000000-0000-0000-0000-000000000580", storeUUID: store,
            volumes: [
              RemovalVolume(
                uuid: "00000000-0000-0000-0000-000000000581", name: name,
                roles: ["System"], group: group, identifier: "disk5s1"),
              RemovalVolume(
                uuid: "00000000-0000-0000-0000-000000000582", name: name + " - Data",
                roles: ["Data"], group: group, identifier: "disk5s2"),
              RemovalVolume(
                uuid: "00000000-0000-0000-0000-000000000583", name: "Preboot",
                roles: ["Preboot"], identifier: "disk5s3"),
              RemovalVolume(
                uuid: "00000000-0000-0000-0000-000000000584", name: "Recovery",
                roles: ["Recovery"], identifier: "disk5s4"),
            ]))
        let facts = NativeContainerFacts(
          storeUUID: store, capacity: sizes[0], free: 500_000_000, preferredMinimum: 0,
          systems: [
            NativeSystemVolumeFacts(
              group: group, label: name, stub: true, version: "26.6.2")
          ])
        return NativeCollectedDisk(snapshot: snapshot, containers: disk.containers + [facts])
      }

      var platform: NativeAPFSPlatform {
        NativeAPFSPlatform(
          collect: {
            if ["minimum", "minimum-safe", "minimum-grown"].contains(self.fault) {
              let value = self.original.disk.containers[0]
              let changed = NativeContainerFacts(
                storeUUID: value.storeUUID, capacity: value.capacity,
                free: value.free,
                preferredMinimum: self.fault == "minimum"
                  ? value.capacity
                  : self.fault == "minimum-grown"
                    ? value.capacity - self.approved.lengthBytes + NativeInspectionMath.unit
                    : value.capacity - self.approved.lengthBytes - NativeInspectionMath.unit,
                systems: value.systems)
              return NativeAPFSFacts(
                deviceIdentifier: self.original.deviceIdentifier, hardware: self.original.hardware,
                disk: NativeCollectedDisk(snapshot: self.snapshot, containers: [changed]))
            }
            var snapshot = self.snapshot
            if self.fault == "partition" { snapshot.partitions[1].size += 4096 }
            return NativeAPFSFacts(
              deviceIdentifier: self.original.deviceIdentifier, hardware: self.original.hardware,
              disk: NativeCollectedDisk(
                snapshot: snapshot, containers: self.original.disk.containers))
          },
          snapshot: {
            self.snapshotReads += 1
            if let added = self.macOSVolumesBeforeRead, added.read == self.snapshotReads {
              let index = try XCTUnwrap(
                self.snapshot.containers.firstIndex {
                  $0.storeUUID == self.snapshot.macOSStoreUUID
                })
              let old = self.snapshot.containers[index]
              self.snapshot.containers[index] = RemovalContainer(
                uuid: old.uuid, storeUUID: old.storeUUID, volumes: old.volumes + added.volumes)
            }
            if self.commands.count == 1 && self.fault == "resize-container-snapshot-failed" {
              throw NativeAPFSError.changedLayout
            }
            if self.commands.count == 1
              && (self.fault == "renumber-before-command"
                || self.fault == "late-update-before-mutate")
            {
              self.targetReadbacks += 1
              if self.targetReadbacks > 1 {
                let index = try XCTUnwrap(
                  self.snapshot.containers.firstIndex { $0.storeUUID.hasSuffix("000009") })
                let old = self.snapshot.containers[index]
                if self.fault == "late-update-before-mutate" {
                  if !old.volumes.contains(where: { $0.roles == ["Update"] }) {
                    self.snapshot.containers[index] = RemovalContainer(
                      uuid: old.uuid, storeUUID: old.storeUUID,
                      volumes: old.volumes + [
                        RemovalVolume(
                          uuid: "00000000-0000-0000-0000-000000000470", name: "Update",
                          roles: ["Update"], identifier: "disk8s5")
                      ])
                  }
                } else {
                  self.snapshot.containers[index] = RemovalContainer(
                    uuid: old.uuid,
                    storeUUID: old.storeUUID,
                    volumes: old.volumes.map {
                      RemovalVolume(
                        uuid: $0.uuid, name: $0.name, roles: $0.roles,
                        group: $0.group, identifier: "disk99s1")
                    })
                }
              }
            }
            return self.snapshot
          },
          verifyPartition: { part, _ in
            if self.fault == "identity-check"
              || !self.snapshot.partitions.contains(where: {
                $0 == part && $0.identifier == part.identifier
              })
            {
              throw NativeAPFSError.changedLayout
            }
          },
          verifySourceOwner: { _, _, expected, _ in
            guard self.fault != "source-owner", expected == self.sourceBootstrap else {
              throw NativeHandoffValidationError.invalidOwner
            }
          },
          command: { arguments in
            XCTAssertTrue(
              String(decoding: try Data(contentsOf: self.journal), as: UTF8.self).contains(
                "apfs_preparation_started"))
            self.intentChecks += 1
            self.commands.append(arguments)
            if self.commands.count == self.stopAtCommand {
              throw NativeStubVolumeError.changedVolumes
            }
            if self.fault == "command-error" { throw NativeAPFSError.changedLayout }
            if self.fault == "resize-verify-unchanged" {
              throw RemovalFailure(
                message: "macOS could not complete the disk operation (code 1): "
                  + "Error: -69716: Storage system verify or repair failed")
            }
            if self.fault == "resize-verify-changed" {
              self.snapshot.partitions[1].size -= 4096
              throw RemovalFailure(
                message: "macOS could not complete the disk operation (code 1): "
                  + "Error: -69716: Storage system verify or repair failed")
            }
            if self.fault == "resize-container-unchanged" {
              throw RemovalFailure(
                message: "macOS could not complete the disk operation (code 1): "
                  + "Error: -69606: A problem occurred while resizing APFS Container structures")
            }
            if self.fault == "resize-container-changed" {
              self.snapshot.partitions[1].size -= 4096
              throw RemovalFailure(
                message: "macOS could not complete the disk operation (code 1): "
                  + "Error: -69606: A problem occurred while resizing APFS Container structures")
            }
            if self.fault == "resize-container-snapshot-failed" {
              throw RemovalFailure(
                message: "macOS could not complete the disk operation (code 1): "
                  + "Error: -69606: A problem occurred while resizing APFS Container structures")
            }
            if self.fault == "resize-container-message-only" {
              throw RemovalFailure(
                message: "macOS could not complete the disk operation (code 1): "
                  + "A problem occurred while resizing APFS Container structures")
            }
            if self.fault == "resize-near-69606" {
              throw RemovalFailure(
                message: "macOS could not complete the disk operation (code 1): "
                  + "Error: -696060: Other error")
            }
            if self.fault == "resize-other-removal-failure" {
              throw RemovalFailure(
                message: "macOS could not complete the disk operation (code 1): "
                  + "Error: -69700: Other error")
            }
            if arguments.prefix(2) == ["apfs", "resizeContainer"] {
              self.snapshot.partitions[1].size =
                UInt64(arguments[3])! + (self.fault == "resize-rounding" ? 4096 : 0)
            } else if arguments[0] == "addPartition" {
              let id = "\(self.uuidGeneration)0000000-0000-0000-0000-000000000009"
              let part = RemovalPartition(
                identifier: "disk0s9", uuid: id, type: "Apple_APFS",
                offset: self.approved.offsetBytes + (self.fault == "target-offset" ? 4096 : 0),
                size: self.firmware.stubBytes + (self.fault == "target-size" ? 4096 : 0), name: "")
              self.snapshot.partitions.append(part)
              self.snapshot.partitions.sort { $0.offset < $1.offset }
              self.snapshot.containers.append(
                RemovalContainer(
                  uuid: "\(self.uuidGeneration)0000000-0000-0000-0000-000000000123", storeUUID: id,
                  volumes: [
                    RemovalVolume(
                      uuid: "\(self.uuidGeneration)0000000-0000-0000-0000-000000000456",
                      name: self.fault == "target-label" ? "Other" : arguments[3], roles: [],
                      identifier: "disk8s1")
                  ]))
              if self.fault == "unrelated" { self.snapshot.partitions[0].size -= 4096 }
              // macOS 27.2 can give the new container an Update volume.
              if let updates = ["update-volume": 1, "grouped-update": 1, "duplicate-update": 2][
                self.fault ?? ""]
              {
                let created = self.snapshot.containers.removeLast()
                self.snapshot.containers.append(
                  RemovalContainer(
                    uuid: created.uuid, storeUUID: created.storeUUID,
                    volumes: created.volumes
                      + (0..<updates).map {
                        RemovalVolume(
                          uuid: "00000000-0000-0000-0000-00000000047" + String($0),
                          name: "Update", roles: ["Update"],
                          group: self.fault == "grouped-update"
                            ? "00000000-0000-0000-0000-000000000900" : nil,
                          identifier: "disk8s" + String(2 + $0))
                      }))
              }
              if self.fault == "automatic-volumes" || self.fault == "duplicate-preboot" {
                try self.mutateVolume([
                  "apfs", "addVolume", "disk8", "apfs", "Preboot", "-role", "B",
                ])
                try self.mutateVolume([
                  "apfs", "addVolume", "disk8", "apfs",
                  self.fault == "automatic-volumes" ? "Recovery" : "Preboot", "-role",
                  self.fault == "automatic-volumes" ? "R" : "B",
                ])
              }
            } else {
              try self.mutateVolume(arguments)
              if arguments.prefix(2) == ["apfs", "addVolume"], arguments[6] == "S" {
                if self.fault == "system-mount-error" { throw NativeStubVolumeError.changedVolumes }
                if self.fault == "unrelated-volume" { self.snapshot.partitions[0].size -= 4096 }
                if let updates = [
                  "late-update-during-mutate": 1,
                  "late-grouped-update-during-mutate": 1,
                  "late-duplicate-update-during-mutate": 2,
                ][self.fault ?? ""] {
                  let index = try XCTUnwrap(
                    self.snapshot.containers.firstIndex { $0.storeUUID.hasSuffix("000009") })
                  let old = self.snapshot.containers[index]
                  self.snapshot.containers[index] = RemovalContainer(
                    uuid: old.uuid, storeUUID: old.storeUUID,
                    volumes: old.volumes
                      + (0..<updates).map {
                        RemovalVolume(
                          uuid: "00000000-0000-0000-0000-00000000047" + String($0),
                          name: "Update", roles: ["Update"],
                          group: self.fault == "late-grouped-update-during-mutate"
                            ? "00000000-0000-0000-0000-000000000900" : nil,
                          identifier: "disk8s" + String(8 + $0))
                      })
                }
              }
            }
          }, containerReference: { _, _ in "disk8" })
      }

      private func mutateVolume(_ arguments: [String]) throws {
        let index = try XCTUnwrap(
          snapshot.containers.firstIndex { $0.storeUUID.hasSuffix("000009") })
        let container = snapshot.containers[index]
        var volumes = container.volumes
        let group = "\(uuidGeneration)0000000-0000-0000-0000-000000000900"
        if arguments.prefix(2) == ["apfs", "changeVolumeRole"] {
          volumes[0] = RemovalVolume(
            uuid: volumes[0].uuid, name: volumes[0].name,
            roles: ["Data"], identifier: volumes[0].identifier)
        } else if arguments[0] == "rename" {
          volumes[0] = RemovalVolume(
            uuid: volumes[0].uuid, name: arguments[2],
            roles: volumes[0].roles, identifier: volumes[0].identifier)
        } else {
          let role = ["S": "System", "B": "Preboot", "R": "Recovery"][arguments[6]]!
          if role == "System" {
            volumes[0] = RemovalVolume(
              uuid: volumes[0].uuid, name: volumes[0].name,
              roles: volumes[0].roles, group: group, identifier: volumes[0].identifier)
          }
          let number = volumes.count + 1
          volumes.append(
            RemovalVolume(
              uuid: "\(uuidGeneration)0000000-0000-0000-0000-000000000" + String(455 + number),
              name: arguments[4], roles: [role],
              group: role == "System"
                ? (fault == "wrong-group"
                  ? "\(uuidGeneration)0000000-0000-0000-0000-000000000901" : group)
                : nil,
              identifier: "disk8s" + String(number)))
        }
        snapshot.containers[index] = RemovalContainer(
          uuid: container.uuid, storeUUID: container.storeUUID,
          volumes: volumes.sorted { $0.uuid < $1.uuid })
      }

      var execution: NativeAPFSExecution {
        NativeAPFSExecution(
          package: package, owner: geteuid(), approved: approved,
          metadata: metadata, firmware: firmware, platform: platform)
      }

      private func controls() throws {
        func record(_ name: String, _ data: Data) -> [String: Any] {
          [
            "file_name": name, "digest": SHA256Digest(hashing: data).rawValue,
            "size_bytes": data.count,
          ]
        }
        let engine = Data("engine".utf8)
        let payload = Data("payload".utf8)
        let decoder = Data("decoder".utf8)
        let manifest: [String: Any] = [
          "format": 1, "binding_digest": package.bindingDigest,
          "request_file": "request.json", "identity_file": "identity.json",
          "engine": record("engine.tar.gz", engine),
          "metadata": record("metadata.json", metadataBytes),
          "payload": record("payload.zip", payload),
          "restore_image": record(RestoreImageHelper.fileName, decoder),
        ]
        let request: [String: Any] = [
          "format": 1, "operation": "install", "plan_digest": approved.planDigest,
          "device_identifier": approved.deviceIdentifier,
          "store_identifier": approved.storeIdentifier,
          "layout_digest": approved.layoutDigest, "candidate_kind": approved.candidateKind,
          "source_identifier": approved.sourceIdentifier, "offset_bytes": approved.offsetBytes,
          "length_bytes": approved.lengthBytes, "engine_version": approved.engineVersion,
          "required_human_steps": approved.requiredHumanSteps,
        ]
        let identity: [String: Any] = [
          "format": 1, "binding_digest": package.bindingDigest,
          "trust_root_fingerprint": "sha256:" + String(repeating: "a", count: 64),
          "catalog_sequence": 1,
          "catalog_payload_digest": "sha256:" + String(repeating: "a", count: 64),
          "plan_digest": approved.planDigest,
          "engine_digest": approved.engineDigest, "metadata_digest": approved.metadataDigest,
          "payload_digest": approved.payloadDigest,
        ]
        for (url, value) in [
          (package.manifestURL, manifest), (package.requestURL, request),
          (package.identityURL, identity),
        ] {
          try JSONSerialization.data(withJSONObject: value).write(to: url)
        }
        try metadataBytes.write(to: package.metadataURL)
      }
      func prepare() throws {
        try execution.prepareTarget(
          journal: journal, authorization: authorization, sourceBootstrap: sourceBootstrap)
      }
      func writeCompletedPriorInstallJournal() throws -> Data {
        try prepare()
        let file = try NativeInstallJournalFile(
          url: journal, package: package, owner: geteuid())
        return try file.transaction {
          let installedObject: [String: Any] = [
            "plan_digest": approved.planDigest,
            "apfs_vgid": "00000000-0000-0000-0000-000000000900",
            "efi_partition": "00000000-0000-0000-0000-000000000701",
            "populated_partitions": [
              ["name": "EFI", "partition_uuid": "00000000-0000-0000-0000-000000000701"],
              ["name": "Boot", "partition_uuid": "00000000-0000-0000-0000-000000000702"],
              ["name": "Root", "partition_uuid": "00000000-0000-0000-0000-000000000703"],
            ],
          ]
          let installedEvidence = try JSONSerialization.data(
            withJSONObject: installedObject, options: [.sortedKeys, .withoutEscapingSlashes])
          try file.append(
            type: "event",
            payload: ["plan_digest": approved.planDigest, "name": "stub_and_esp_started"],
            before: try file.readJournal())
          try file.publishEvidence(installedEvidence, identifier: "stub-and-esp-installed")
          try file.append(
            type: "checkpoint",
            payload: [
              "plan_digest": approved.planDigest, "identifier": "stub-and-esp-installed",
              "phase": "stub_and_esp",
              "evidence_digest": SHA256Digest(hashing: installedEvidence).rawValue,
            ], before: try file.readJournal())
          let handoffEvidence = try JSONSerialization.data(
            withJSONObject: ["plan_digest": approved.planDigest],
            options: [.sortedKeys, .withoutEscapingSlashes])
          try file.append(
            type: "event",
            payload: ["plan_digest": approved.planDigest, "name": "recovery_handoff_started"],
            before: try file.readJournal())
          try file.publishEvidence(handoffEvidence, identifier: "recovery-handoff-prepared")
          try file.append(
            type: "checkpoint",
            payload: [
              "plan_digest": approved.planDigest, "identifier": "recovery-handoff-prepared",
              "phase": "awaiting_recovery",
              "evidence_digest": SHA256Digest(hashing: handoffEvidence).rawValue,
            ], before: try file.readJournal())
          try file.append(
            type: "completion",
            payload: ["plan_digest": approved.planDigest, "outcome": "awaiting_recovery"],
            before: try file.readJournal())
          return try file.readJournal()
        }
      }
      func remove() { try? FileManager.default.removeItem(at: root) }
    }
  }

  private final class APFSProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var values: [String] { lock.withLock { items } }
    func append(_ item: String) { lock.withLock { items.append(item) } }
  }
#endif
