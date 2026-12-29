#if os(macOS)
  import CryptoKit
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  final class PayloadPrefetchTests: XCTestCase {
    func testBundledPayloadIgnoresUnavailableAndMeteredNetwork() async throws {
      let network = MockNetworkPath(
        InstallerNetworkPathSnapshot(isSatisfied: false, isExpensive: true, isConstrained: true))
      let downloader = MockPrefetchDownloader(delayNanoseconds: 100_000_000)
      let controller = PayloadPrefetchController(
        network: network, freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake(), requiresNetwork: false)
      await controller.start(requiredBytes: 100, downloader: downloader)
      network.publish(
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: true, isConstrained: true))
      try await controller.waitUntilVerified()
      let state = await controller.currentState()
      XCTAssertEqual(state, .verified)
      XCTAssertEqual(downloader.starts, 1)
    }

    func testDownloadsThenVerifiesOnUnmeteredPath() async throws {
      let network = MockNetworkPath(
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: false, isConstrained: false)
      )
      let keepAwake = MockKeepAwake()
      let downloader = MockPrefetchDownloader()
      let controller = PayloadPrefetchController(
        network: network,
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: keepAwake
      )
      await controller.start(requiredBytes: 100, downloader: downloader)
      try await controller.waitUntilVerified()
      let state = await controller.currentState()
      XCTAssertEqual(state, .verified)
      XCTAssertEqual(downloader.starts, 1)
      XCTAssertEqual(keepAwake.acquired, 1)
      XCTAssertEqual(keepAwake.released, 1)
    }

    func testWaitsForNetworkThenResumes() async throws {
      let network = MockNetworkPath(
        InstallerNetworkPathSnapshot(isSatisfied: false, isExpensive: false, isConstrained: false)
      )
      let controller = PayloadPrefetchController(
        network: network,
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake()
      )
      let downloader = MockPrefetchDownloader(delayNanoseconds: 200_000_000)
      await controller.start(requiredBytes: 100, downloader: downloader)
      try await Task.sleep(for: .milliseconds(50))
      var state = await controller.currentState()
      XCTAssertEqual(state, .waitingForNetwork)
      XCTAssertEqual(downloader.starts, 0)
      network.publish(
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: false, isConstrained: false)
      )
      try await controller.waitUntilVerified()
      state = await controller.currentState()
      XCTAssertEqual(state, .verified)
    }

    func testAwaitsConfirmationThenDownloadsWithMeteredWarningOnHotspot() async throws {
      let hotspotPaths = [
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: true, isConstrained: false),
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: true, isConstrained: true),
      ]
      for path in hotspotPaths {
        XCTAssertTrue(path.allowsPayloadDownload)
        XCTAssertTrue(path.isMetered)
        XCTAssertFalse(path.allowsPrefetch)

        let states = RecordingBox<PayloadPrefetchState>()
        let downloader = MockPrefetchDownloader()
        let controller = PayloadPrefetchController(
          network: MockNetworkPath(path),
          freeSpace: MockFreeSpace(bytes: 8_000_000_000),
          keepAwake: MockKeepAwake(),
          onState: { states.append($0) }
        )
        await controller.start(
          requiredBytes: 200,
          downloadBytes: 100,
          downloader: downloader
        )
        try await Task.sleep(for: .milliseconds(50))
        let waitingState = await controller.currentState()
        XCTAssertEqual(waitingState, .awaitingMeteredConfirmation(total: 100))
        XCTAssertEqual(downloader.starts, 0)

        await controller.approveMeteredDownload()
        try await controller.waitUntilVerified()
        let finalState = await controller.currentState()
        XCTAssertEqual(finalState, .verified)
        XCTAssertEqual(downloader.starts, 1)
        XCTAssertFalse(states.values.contains(.waitingForNetwork))
        XCTAssertTrue(states.values.contains(.awaitingMeteredConfirmation(total: 100)))
        XCTAssertTrue(
          states.values.contains(.downloading(completed: 0, total: 100, metered: true)),
          "Expected metered download state with exact downloadBytes, got \(states.values)"
        )
      }
    }

    func testStartsAutomaticallyWhenHotspotSwitchesToUnmeteredWhileAwaitingConfirmation()
      async throws
    {
      let network = MockNetworkPath(
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: true, isConstrained: false)
      )
      let states = RecordingBox<PayloadPrefetchState>()
      let downloader = MockPrefetchDownloader()
      let controller = PayloadPrefetchController(
        network: network,
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake(),
        onState: { states.append($0) }
      )
      await controller.start(requiredBytes: 200, downloadBytes: 100, downloader: downloader)
      try await Task.sleep(for: .milliseconds(50))
      let waitingState = await controller.currentState()
      XCTAssertEqual(waitingState, .awaitingMeteredConfirmation(total: 100))
      XCTAssertEqual(downloader.starts, 0)

      network.publish(
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: false, isConstrained: false)
      )
      try await controller.waitUntilVerified()
      let finalState = await controller.currentState()
      XCTAssertEqual(finalState, .verified)
      XCTAssertEqual(downloader.starts, 1)
      XCTAssertTrue(states.values.contains(.downloading(completed: 0, total: 100, metered: false)))
    }

    func testCancellingWhileAwaitingMeteredConfirmationStopsCleanly() async throws {
      let downloader = MockPrefetchDownloader()
      let controller = PayloadPrefetchController(
        network: MockNetworkPath(
          InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: true, isConstrained: false)
        ),
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake()
      )
      await controller.start(requiredBytes: 200, downloadBytes: 100, downloader: downloader)
      try await Task.sleep(for: .milliseconds(50))
      let waitingState = await controller.currentState()
      XCTAssertEqual(waitingState, .awaitingMeteredConfirmation(total: 100))
      await controller.cancel()
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected cancellation")
      } catch let error as PayloadPrefetchError {
        XCTAssertEqual(error, .cancelled)
      }
      let finalState = await controller.currentState()
      XCTAssertEqual(finalState, .cancelled)
      XCTAssertEqual(downloader.starts, 0)
    }

    func testContinuesAndMarksMeteredWhenPathBecomesExpensive() async throws {
      let network = MockNetworkPath(
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: false, isConstrained: false)
      )
      let states = RecordingBox<PayloadPrefetchState>()
      let downloader = MockPrefetchDownloader(delayNanoseconds: 800_000_000)
      let controller = PayloadPrefetchController(
        network: network,
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake(),
        onState: { states.append($0) }
      )
      await controller.start(requiredBytes: 100, downloader: downloader)
      try await Task.sleep(for: .milliseconds(40))
      network.publish(
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: true, isConstrained: false)
      )
      try await Task.sleep(for: .milliseconds(40))
      let midState = await controller.currentState()
      guard case .downloading(_, _, let metered) = midState else {
        return XCTFail("Expected downloading, got \(midState)")
      }
      XCTAssertTrue(metered)
      network.publish(
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: false, isConstrained: false)
      )
      try await controller.waitUntilVerified()
      let finalState = await controller.currentState()
      XCTAssertEqual(finalState, .verified)
      XCTAssertEqual(downloader.starts, 1)
      XCTAssertTrue(
        states.values.contains { state in
          if case .downloading(_, _, true) = state { return true }
          return false
        }
      )
    }

    func testPausesWhenNetworkDropsAndResumesOnHotspot() async throws {
      let network = MockNetworkPath(
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: false, isConstrained: false)
      )
      let downloader = MockPrefetchDownloader(delayNanoseconds: 800_000_000)
      let controller = PayloadPrefetchController(
        network: network,
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake()
      )
      await controller.start(requiredBytes: 100, downloader: downloader)
      try await Task.sleep(for: .milliseconds(40))
      network.publish(
        InstallerNetworkPathSnapshot(isSatisfied: false, isExpensive: false, isConstrained: false)
      )
      try await Task.sleep(for: .milliseconds(80))
      let state = await controller.currentState()
      guard case .paused = state else {
        return XCTFail("Expected paused, got \(state)")
      }
      network.publish(
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: true, isConstrained: false)
      )
      try await controller.waitUntilVerified()
      let resumedState = await controller.currentState()
      XCTAssertEqual(resumedState, .verified)
    }

    private static let unmetered = InstallerNetworkPathSnapshot(
      isSatisfied: true, isExpensive: false, isConstrained: false)

    private func flakyController(
      delays: [Duration] = [.zero, .zero]
    ) -> PayloadPrefetchController {
      PayloadPrefetchController(
        network: MockNetworkPath(Self.unmetered),
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake(),
        retryDelays: delays,
        sleep: { _ in }
      )
    }

    // Issue #257: one dropped connection during the 3.9 GB download ended the
    // prefetch for good, leaving Install disabled.
    func testRetriesADroppedConnectionThenVerifies() async throws {
      let attempts = RecordingBox<Int>()
      let controller = flakyController()
      await controller.start(requiredBytes: 100) {
        attempts.append(1)
        if attempts.values.count == 1 {
          throw URLError(.networkConnectionLost)
        }
      }
      try await controller.waitUntilVerified()
      let state = await controller.currentState()
      XCTAssertEqual(state, .verified)
      XCTAssertEqual(attempts.values.count, 2)
    }

    func testRetriesServerErrorsButNotForever() async throws {
      let attempts = RecordingBox<Int>()
      let controller = flakyController(delays: [.zero, .zero])
      await controller.start(requiredBytes: 100) {
        attempts.append(1)
        throw ArtifactStageError.unexpectedHTTPStatus(503)
      }
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected the retries to run out")
      } catch {}
      XCTAssertEqual(attempts.values.count, 3)
      let state = await controller.currentState()
      XCTAssertEqual(state, .failed("The download server answered HTTP 503."))
    }

    func testADigestMismatchFailsAtOnceAndSaysSo() async throws {
      let attempts = RecordingBox<Int>()
      let controller = flakyController()
      await controller.start(requiredBytes: 100) {
        attempts.append(1)
        throw ArtifactStageError.digestMismatch(expected: "sha256:aa", actual: "sha256:bb")
      }
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected a digest failure")
      } catch {}
      XCTAssertEqual(attempts.values.count, 1)
      let state = await controller.currentState()
      guard case .failed(let reason) = state else {
        return XCTFail("Expected failed, got \(state)")
      }
      XCTAssertTrue(reason.contains("does not match the signed release"), reason)
      XCTAssertTrue(reason.contains("sha256:bb"), reason)
    }

    func testARetryThatGetsFurtherEarnsAFreshBudget() async throws {
      let attempts = RecordingBox<Int>()
      let box = ControllerBox()
      let controller = flakyController(delays: [.zero])
      box.controller = controller
      await controller.start(requiredBytes: 100) {
        attempts.append(1)
        let attempt = attempts.values.count
        if attempt <= 2 {
          await box.controller?.reportDownload(completed: UInt64(attempt * 10), total: 100)
          throw URLError(.networkConnectionLost)
        }
      }
      try await controller.waitUntilVerified()
      XCTAssertEqual(attempts.values.count, 3)
    }

    func testCancellingDuringTheBackoffStopsTheDownload() async throws {
      let attempts = RecordingBox<Int>()
      let controller = PayloadPrefetchController(
        network: MockNetworkPath(Self.unmetered),
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake(),
        retryDelays: [.seconds(30)]
      )
      await controller.start(requiredBytes: 100) {
        attempts.append(1)
        throw URLError(.timedOut)
      }
      try await Task.sleep(for: .milliseconds(80))
      var state = await controller.currentState()
      guard case .paused = state else {
        return XCTFail("Expected paused during the backoff, got \(state)")
      }
      await controller.cancel()
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected cancellation")
      } catch let error as PayloadPrefetchError {
        XCTAssertEqual(error, .cancelled)
      }
      try await Task.sleep(for: .milliseconds(40))
      state = await controller.currentState()
      XCTAssertEqual(state, .cancelled)
      XCTAssertEqual(attempts.values.count, 1)
    }

    func testARetryCreditsOnlyBytesTheStagerKept() async throws {
      let freeSpace = MutableFreeSpace(bytes: 100)
      let box = ControllerBox()
      let controller = PayloadPrefetchController(
        network: MockNetworkPath(Self.unmetered),
        freeSpace: freeSpace,
        keepAwake: MockKeepAwake(),
        retryDelays: [.zero],
        sleep: { _ in },
        retainedBytes: { 0 }
      )
      box.controller = controller
      await controller.start(requiredBytes: 100) {
        await box.controller?.reportDownload(completed: 60, total: 100)
        freeSpace.bytes = 50
        throw URLError(.networkConnectionLost)
      }
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected the retry to need the full space again")
      } catch let error as PayloadPrefetchError {
        guard case .insufficientSpace(let required, _) = error else {
          return XCTFail("Expected insufficientSpace, got \(error)")
        }
        XCTAssertEqual(required, 100)
      }
    }

    func testTryAgainRestartsAFailedDownloadAndReclaimsItsDirectory() async throws {
      let data = Data("retry-payload".utf8)
      let artifact = try pinnedPayload(data)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-retry-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let canonical = root.appendingPathComponent(artifact.fileName)
      let attempts = RecordingBox<URL>()
      let orchestrator = PayloadPrefetchOrchestrator(
        makeNetwork: { MockNetworkPath(Self.unmetered) },
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { VerifiedArtifactStager().matches($0, at: $1) },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { artifact, directory, _ in
          attempts.append(directory)
          if attempts.values.count == 1 {
            try Data("left-behind part".utf8).write(
              to: directory.appendingPathComponent("part-1"))
            throw ArtifactStageError.digestMismatch(expected: "sha256:aa", actual: "sha256:bb")
          }
          let file = directory.appendingPathComponent(artifact.fileName)
          try data.write(to: file)
          return StagedInstallerArtifact(
            artifact: artifact, fileURL: file, reusedExistingFile: false)
        }
      )
      let payload = StagedInstallerArtifact(
        artifact: artifact, fileURL: canonical, reusedExistingFile: false)
      orchestrator.begin(payload: payload)
      do {
        try await orchestrator.waitUntilVerified { _ in }
        XCTFail("Expected the first attempt to fail")
      } catch {}
      guard case .failed(let reason) = orchestrator.currentState() else {
        return XCTFail("Expected failed, got \(orchestrator.currentState())")
      }
      XCTAssertTrue(reason.contains("does not match the signed release"), reason)
      let abandoned = try XCTUnwrap(attempts.values.first)
      XCTAssertTrue(FileManager.default.fileExists(atPath: abandoned.path))

      orchestrator.begin(payload: payload)
      try await orchestrator.waitForRetirement()
      // Planning awaits retirement instead of blocking the UI in begin. A file
      // that is no verified part is gone before the next attempt starts.
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: abandoned.appendingPathComponent("part-1").path))
      try await orchestrator.waitUntilVerified { _ in }
      XCTAssertEqual(orchestrator.currentState(), .verified)
      XCTAssertEqual(attempts.values.count, 2)
      XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
      XCTAssertEqual(try Data(contentsOf: canonical), data)
    }

    func testReopeningCreditsTheCompletePartButKeepsRoomForAssembly() async throws {
      let mib = 1 << 20
      let payloadData = Data(repeating: 0x25, count: 2 * mib)
      let (artifact, chunks) = try pinnedParts(payloadData)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-reopen-\(UUID().uuidString)", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let directory = root.appendingPathComponent(
        PayloadPrefetchOrchestrator.workDirectoryName(for: artifact.expectedDigest))
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try chunks[0].write(to: directory.appendingPathComponent(artifact.parts[0].fileName))
      let payload = StagedInstallerArtifact(
        artifact: artifact, fileURL: root.appendingPathComponent(artifact.fileName),
        reusedExistingFile: false)
      let freeSpace = MutableFreeSpace(bytes: UInt64(3 * mib - 1))
      let orchestrator = PayloadPrefetchOrchestrator(
        makeNetwork: { MockNetworkPath(Self.unmetered) },
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in freeSpace },
        matchesPinned: { VerifiedArtifactStager().matches($0, at: $1) },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { item, work, progress in
          // Supply the missing part locally. Run the real checks and assembly.
          let kept = work.appendingPathComponent(item.parts[0].fileName)
          guard try Data(contentsOf: kept) == chunks[0] else {
            throw ArtifactStageError.destinationConflict(kept.lastPathComponent)
          }
          try chunks[1].write(to: work.appendingPathComponent(item.parts[1].fileName))
          return try await VerifiedArtifactStager().stage(item, in: work, progress: progress)
        })
      orchestrator.begin(payload: payload)
      do {
        try await orchestrator.waitUntilVerified { _ in }
        XCTFail("A byte short of room for assembly")
      } catch let error as PayloadPrefetchError {
        let expected = PayloadPrefetchError.insufficientSpace(
          requiredBytes: UInt64(3 * mib), availableBytes: freeSpace.bytes)
        XCTAssertEqual(error, .failed(PayloadPrefetchFailure.reason(for: expected)))
      }
      freeSpace.bytes += 1
      orchestrator.begin(payload: payload)
      try await orchestrator.waitUntilVerified { _ in }
      XCTAssertEqual(try Data(contentsOf: payload.fileURL), payloadData)
    }

    func testSavedPartBytesIgnoreOtherFilesAndLinks() throws {
      let (artifact, chunks) = try pinnedParts(Data("abcdefgh".utf8))
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "saved-parts-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let first = root.appendingPathComponent(artifact.parts[0].fileName)
      let second = root.appendingPathComponent(artifact.parts[1].fileName)
      let unrelated = root.appendingPathComponent(".pending-old")
      try chunks[1].write(to: unrelated)
      try FileManager.default.createSymbolicLink(at: second, withDestinationURL: unrelated)
      try chunks[0].dropLast().write(to: first)
      XCTAssertEqual(PayloadPrefetchOrchestrator.savedPartBytes(for: artifact, in: root), 0)
      try chunks[0].write(to: first)
      XCTAssertEqual(PayloadPrefetchOrchestrator.savedPartBytes(for: artifact, in: root), 4)
    }

    func testVerifiedPartsOutliveQuittingAndTheNextLaunchContinues() async throws {
      let (artifact, chunks) = try pinnedParts(Data("two-part payload bytes".utf8))
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-parts-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let payload = StagedInstallerArtifact(
        artifact: artifact, fileURL: root.appendingPathComponent(artifact.fileName),
        reusedExistingFile: false)
      let other = root.appendingPathComponent("prefetch-" + String(repeating: "c", count: 64))
      try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
      try Data("an older payload's part".utf8).write(to: other.appendingPathComponent("old"))
      let directories = RecordingBox<URL>()
      let first = orchestrator { artifact, directory, _ in
        try chunks[0].write(to: directory.appendingPathComponent(artifact.parts[0].fileName))
        try Data("resume".utf8).write(
          to: directory.appendingPathComponent(artifact.parts[1].fileName + ".resume"))
        try Data("unverified".utf8).write(to: directory.appendingPathComponent(".pending-1"))
        directories.append(directory)
        try await Task.sleep(for: .seconds(30))
        throw CancellationError()
      }
      first.begin(payload: payload)
      for _ in 0..<200 where directories.values.isEmpty {
        try await Task.sleep(for: .milliseconds(10))
      }
      let work = try XCTUnwrap(directories.values.first)
      XCTAssertEqual(
        work.lastPathComponent,
        PayloadPrefetchOrchestrator.workDirectoryName(for: artifact.expectedDigest))
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: other.path), "Another payload's parts are removed")
      first.cancelAndDrainForQuit()
      let kept = try FileManager.default.contentsOfDirectory(atPath: work.path).sorted()
      XCTAssertEqual(
        kept,
        [".lock", artifact.parts[0].fileName, artifact.parts[1].fileName + ".resume"].sorted())

      let found = RecordingBox<[String]>()
      let next = orchestrator { artifact, directory, _ in
        directories.append(directory)
        found.append(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        let file = directory.appendingPathComponent(artifact.fileName)
        try (chunks[0] + chunks[1]).write(to: file)
        return StagedInstallerArtifact(artifact: artifact, fileURL: file, reusedExistingFile: false)
      }
      next.begin(payload: payload)
      try await next.waitUntilVerified { _ in }
      XCTAssertEqual(directories.values.last, work)
      XCTAssertTrue(try XCTUnwrap(found.values.first).contains(artifact.parts[0].fileName))
      XCTAssertFalse(FileManager.default.fileExists(atPath: work.path), "Success removes the parts")
    }

    func testAPartThatFailsItsDigestIsNotKept() async throws {
      let (artifact, chunks) = try pinnedParts(Data("two-part payload bytes".utf8))
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-discard-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let payload = StagedInstallerArtifact(
        artifact: artifact, fileURL: root.appendingPathComponent(artifact.fileName),
        reusedExistingFile: false)
      let found = RecordingBox<[String]>()
      let attempts = orchestrator { artifact, directory, _ in
        found.append(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        if found.values.count == 1 {
          try chunks[0].write(to: directory.appendingPathComponent(artifact.parts[0].fileName))
          throw ArtifactStageError.digestMismatch(expected: "sha256:aa", actual: "sha256:bb")
        }
        let file = directory.appendingPathComponent(artifact.fileName)
        try (chunks[0] + chunks[1]).write(to: file)
        return StagedInstallerArtifact(artifact: artifact, fileURL: file, reusedExistingFile: false)
      }
      attempts.begin(payload: payload)
      do {
        try await attempts.waitUntilVerified { _ in }
        XCTFail("Expected the first attempt to fail")
      } catch {}
      attempts.begin(payload: payload)
      try await attempts.waitUntilVerified { _ in }
      XCTAssertFalse(
        try XCTUnwrap(found.values.last).contains(artifact.parts[0].fileName),
        "A failed digest starts the next attempt from nothing")
    }

    func testANewWindowLeavesAnotherWindowsDownloadAlone() async throws {
      let data = Data("shared-payload".utf8)
      let artifact = try pinnedPayload(data)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-windows-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let canonical = root.appendingPathComponent(artifact.fileName)
      let firstDirectory = RecordingBox<URL>()
      func orchestrator(
        _ stage: @escaping PayloadPrefetchOrchestrator.StageHandler
      ) -> PayloadPrefetchOrchestrator {
        PayloadPrefetchOrchestrator(
          makeNetwork: { MockNetworkPath(Self.unmetered) },
          makeKeepAwake: { MockKeepAwake() },
          makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
          matchesPinned: { _, _ in false },
          requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
          stage: stage
        )
      }
      let windowA = orchestrator { _, directory, _ in
        try Data("part".utf8).write(to: directory.appendingPathComponent("part-1"))
        firstDirectory.append(directory)
        try await Task.sleep(for: .seconds(30))
        throw CancellationError()
      }
      let windowB = orchestrator { artifact, directory, _ in
        let file = directory.appendingPathComponent(artifact.fileName)
        try data.write(to: file)
        return StagedInstallerArtifact(
          artifact: artifact, fileURL: file, reusedExistingFile: false)
      }
      let payload = StagedInstallerArtifact(
        artifact: artifact, fileURL: canonical, reusedExistingFile: false)
      windowA.begin(payload: payload)
      for _ in 0..<200 where firstDirectory.values.isEmpty {
        try await Task.sleep(for: .milliseconds(10))
      }
      let busy = try XCTUnwrap(firstDirectory.values.first)
      windowB.begin(payload: payload)
      try await windowB.waitUntilVerified { _ in }
      XCTAssertTrue(
        FileManager.default.fileExists(atPath: busy.appendingPathComponent("part-1").path))
      windowA.cancel()
      try await windowA.waitForRetirement()
    }

    func testCancellingRemovesThePartialDownload() async throws {
      let artifact = try pinnedPayload(Data("backed-out-payload".utf8))
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-cancel-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let directories = RecordingBox<URL>()
      let orchestrator = PayloadPrefetchOrchestrator(
        makeNetwork: { MockNetworkPath(Self.unmetered) },
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { _, _ in false },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { _, directory, _ in
          try Data("part".utf8).write(to: directory.appendingPathComponent("part-1"))
          directories.append(directory)
          try await Task.sleep(for: .seconds(30))
          throw CancellationError()
        }
      )
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: artifact, fileURL: root.appendingPathComponent(artifact.fileName),
          reusedExistingFile: false))
      for _ in 0..<200 where directories.values.isEmpty {
        try await Task.sleep(for: .milliseconds(10))
      }
      let partial = try XCTUnwrap(directories.values.first)
      let payload = StagedInstallerArtifact(
        artifact: artifact, fileURL: root.appendingPathComponent(artifact.fileName),
        reusedExistingFile: false)
      XCTAssertEqual(orchestrator.bytesOnDisk(for: payload), 4)

      orchestrator.cancelAndDrainForQuit()

      // Synchronous, because quitting cancels and then exits.
      XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
      XCTAssertEqual(orchestrator.bytesOnDisk(for: payload), 0)
      XCTAssertEqual(orchestrator.currentState(), .idle)
    }

    func testAPromotedPayloadCountsAsFullyOnDisk() throws {
      let data = Data("promoted-payload".utf8)
      let artifact = try pinnedPayload(data)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-ondisk-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let canonical = root.appendingPathComponent(artifact.fileName)
      let payload = StagedInstallerArtifact(
        artifact: artifact, fileURL: canonical, reusedExistingFile: false)
      let orchestrator = PayloadPrefetchOrchestrator()
      XCTAssertEqual(orchestrator.bytesOnDisk(for: payload), 0)

      try Data("short".utf8).write(to: canonical)
      XCTAssertEqual(orchestrator.bytesOnDisk(for: payload), 0)

      try data.write(to: canonical)
      XCTAssertEqual(orchestrator.bytesOnDisk(for: payload), UInt64(data.count))
    }

    func testFailureReasonsNameTheCheck() {
      XCTAssertTrue(
        PayloadPrefetchFailure.reason(
          for: PayloadPrefetchError.insufficientSpace(
            requiredBytes: 7_750_765_576, availableBytes: 1_000_000_000)
        ).hasPrefix("Not enough free space"))
      XCTAssertTrue(
        PayloadPrefetchFailure.reason(for: URLError(.timedOut))
          .hasPrefix("The download was interrupted"))
      XCTAssertTrue(PayloadPrefetchFailure.isTransient(URLError(.timedOut)))
      XCTAssertTrue(
        PayloadPrefetchFailure.isTransient(ArtifactStageError.unexpectedHTTPStatus(0)))
      XCTAssertFalse(
        PayloadPrefetchFailure.isTransient(ArtifactStageError.unexpectedHTTPStatus(404)))
      XCTAssertFalse(
        PayloadPrefetchFailure.isTransient(
          ArtifactStageError.sizeMismatch(expected: 1, actual: 2)))
      XCTAssertFalse(PayloadPrefetchFailure.isTransient(URLError(.cancelled)))
    }

    func testFailsWhenTheVolumeIsTooSmall() async throws {
      let controller = PayloadPrefetchController(
        network: MockNetworkPath(
          InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: false, isConstrained: false)
        ),
        freeSpace: MockFreeSpace(bytes: 10),
        keepAwake: MockKeepAwake()
      )
      await controller.start(requiredBytes: 100, downloader: MockPrefetchDownloader())
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected insufficient space")
      } catch let error as PayloadPrefetchError {
        guard case .insufficientSpace = error else {
          return XCTFail("Expected insufficientSpace, got \(error)")
        }
      }
      let state = await controller.currentState()
      guard case .failed = state else {
        return XCTFail("Expected failed, got \(state)")
      }
    }

    func testResumeRequiresRemainingBytesPlusAssemblyHeadroom() async throws {
      let network = MockNetworkPath(
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: false, isConstrained: false)
      )
      let freeSpace = MutableFreeSpace(bytes: 8_000_000_000)
      let downloader = MockPrefetchDownloader(delayNanoseconds: 800_000_000)
      let controller = PayloadPrefetchController(
        network: network,
        freeSpace: freeSpace,
        keepAwake: MockKeepAwake()
      )
      let payloadSize: UInt64 = 100
      let required = VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: payloadSize)
      await controller.start(requiredBytes: required, downloader: downloader)
      try await Task.sleep(for: .milliseconds(40))
      network.publish(
        InstallerNetworkPathSnapshot(isSatisfied: false, isExpensive: false, isConstrained: false)
      )
      try await Task.sleep(for: .milliseconds(80))
      let paused = await controller.currentState()
      guard case .paused(let completed, _) = paused else {
        return XCTFail("Expected paused, got \(paused)")
      }
      XCTAssertGreaterThan(completed, 0)
      let remaining = VerifiedArtifactStager.requiredFreeBytes(
        forPayloadSize: payloadSize,
        alreadyOnDisk: completed
      )
      XCTAssertLessThan(remaining, required)
      freeSpace.bytes = remaining
      network.publish(
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: false, isConstrained: false)
      )
      try await controller.waitUntilVerified()
      let state = await controller.currentState()
      XCTAssertEqual(state, .verified)
    }

    func testCancelStopsWaiters() async throws {
      let network = MockNetworkPath(
        InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: false, isConstrained: false)
      )
      let controller = PayloadPrefetchController(
        network: network,
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake()
      )
      await controller.start(
        requiredBytes: 100,
        downloader: MockPrefetchDownloader(delayNanoseconds: 2_000_000_000)
      )
      await controller.cancel()
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected cancellation")
      } catch let error as PayloadPrefetchError {
        XCTAssertEqual(error, .cancelled)
      }
      let state = await controller.currentState()
      XCTAssertEqual(state, .cancelled)
    }

    func testOrchestratorReusesThePredecessorAndUsesUniqueWorkDirectories() async throws {
      let data = Data("payload-bytes".utf8)
      let artifact = try pinnedPayload(data)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-orch-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let canonical = root.appendingPathComponent(artifact.fileName)
      let payload = StagedInstallerArtifact(
        artifact: artifact, fileURL: canonical, reusedExistingFile: false)
      let stagedDirectories = RecordingBox<URL>()
      let required = RecordingBox<UInt64>()
      let states = RecordingBox<PayloadPrefetchState>()
      let orchestrator = PayloadPrefetchOrchestrator(
        makeNetwork: {
          MockNetworkPath(
            InstallerNetworkPathSnapshot(
              isSatisfied: true, isExpensive: false, isConstrained: false))
        },
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { _, _ in false },
        requiredFreeBytes: { size in
          let value = VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: size)
          required.append(value)
          return value
        },
        stage: { artifact, directory, progress in
          stagedDirectories.append(directory)
          try await Task.sleep(for: .milliseconds(80))
          progress?(
            ArtifactStagingProgress(
              role: artifact.role, fileName: artifact.fileName, phase: .downloading,
              bytesCompleted: UInt64(data.count), totalBytes: UInt64(data.count)))
          let file = directory.appendingPathComponent(artifact.fileName)
          try data.write(to: file)
          progress?(
            ArtifactStagingProgress(
              role: artifact.role, fileName: artifact.fileName, phase: .verified,
              bytesCompleted: UInt64(data.count), totalBytes: UInt64(data.count)))
          return StagedInstallerArtifact(
            artifact: artifact, fileURL: file, reusedExistingFile: false)
        }
      )
      orchestrator.begin(payload: payload)
      orchestrator.begin(payload: payload)
      try await orchestrator.waitUntilVerified { states.append($0) }
      XCTAssertEqual(stagedDirectories.values.count, 1)
      XCTAssertTrue(stagedDirectories.values[0].lastPathComponent.hasPrefix("prefetch-"))
      XCTAssertNotEqual(stagedDirectories.values[0], root)
      XCTAssertEqual(
        required.values,
        [VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: UInt64(data.count))]
      )
      XCTAssertTrue(states.values.contains { if case .downloading = $0 { true } else { false } })
      XCTAssertEqual(try Data(contentsOf: canonical), data)
    }

    func testOrchestratorHashesBeforePublishingVerified() async throws {
      let data = Data("cached-payload".utf8)
      let artifact = try pinnedPayload(data)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-hash-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let canonical = root.appendingPathComponent(artifact.fileName)
      try data.write(to: canonical)
      let staged = RecordingBox<Int>()
      let hashed = RecordingBox<Int>()
      let states = RecordingBox<PayloadPrefetchState>()
      let orchestrator = PayloadPrefetchOrchestrator(
        makeNetwork: {
          MockNetworkPath(
            InstallerNetworkPathSnapshot(
              isSatisfied: true, isExpensive: false, isConstrained: false))
        },
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { candidate, url in
          hashed.append(1)
          return VerifiedArtifactStager().matches(candidate, at: url)
        },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { _, _, _ in
          staged.append(1)
          throw PayloadPrefetchError.failed("must not download a hashed cache")
        }
      )
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: artifact, fileURL: canonical, reusedExistingFile: false))
      try await orchestrator.waitUntilVerified { states.append($0) }
      XCTAssertEqual(hashed.values.count, 1)
      XCTAssertEqual(staged.values.count, 0)
      XCTAssertTrue(states.values.contains(.verifying))
      XCTAssertEqual(orchestrator.currentState(), .verified)
    }

    func testOrchestratorCancelsThePredecessorOnANewArtifact() async throws {
      let first = try pinnedPayload(Data("first-payload".utf8), fileName: "first.bin")
      let second = try pinnedPayload(Data("second-payload".utf8), fileName: "second.bin")
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-cancel-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let stagedNames = RecordingBox<String>()
      let orchestrator = PayloadPrefetchOrchestrator(
        makeNetwork: {
          MockNetworkPath(
            InstallerNetworkPathSnapshot(
              isSatisfied: true, isExpensive: false, isConstrained: false))
        },
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { _, _ in false },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { artifact, directory, _ in
          stagedNames.append(artifact.fileName)
          if artifact.fileName == "first.bin" {
            try await Task.sleep(for: .seconds(2))
            try Task.checkCancellation()
          }
          let file = directory.appendingPathComponent(artifact.fileName)
          try Data(artifact.fileName.utf8).write(to: file)
          return StagedInstallerArtifact(
            artifact: artifact, fileURL: file, reusedExistingFile: false)
        }
      )
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: first, fileURL: root.appendingPathComponent(first.fileName),
          reusedExistingFile: false))
      try await Task.sleep(for: .milliseconds(40))
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: second, fileURL: root.appendingPathComponent(second.fileName),
          reusedExistingFile: false))
      try await orchestrator.waitUntilVerified { _ in }
      XCTAssertEqual(orchestrator.currentState(), .verified)
      XCTAssertEqual(
        try Data(contentsOf: root.appendingPathComponent("second.bin")), Data("second.bin".utf8))
    }

    func testLateProgressCannotReopenAFinishedDownload() async throws {
      let controller = PayloadPrefetchController(
        network: MockNetworkPath(
          InstallerNetworkPathSnapshot(isSatisfied: true, isExpensive: false, isConstrained: false)),
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake()
      )
      await controller.start(requiredBytes: 100, downloader: MockPrefetchDownloader())
      try await controller.waitUntilVerified()

      await controller.reportVerifying()
      await controller.reportDownload(completed: 1, total: 2)

      let state = await controller.currentState()
      XCTAssertEqual(state, .verified)
    }

    func testAWatcherThatStopsLeavesTheDownloadRunning() async throws {
      let payload = try pinnedPayload(Data("payload".utf8))
      let release = DispatchSemaphore(value: 0)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-watch-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let orchestrator = PayloadPrefetchOrchestrator(
        makeNetwork: {
          MockNetworkPath(
            InstallerNetworkPathSnapshot(
              isSatisfied: true, isExpensive: false, isConstrained: false))
        },
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { _, _ in false },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { artifact, directory, _ in
          await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
              release.wait()
              continuation.resume()
            }
          }
          let file = directory.appendingPathComponent(artifact.fileName)
          try Data("payload".utf8).write(to: file)
          return StagedInstallerArtifact(
            artifact: artifact, fileURL: file, reusedExistingFile: false)
        }
      )
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: payload, fileURL: root.appendingPathComponent(payload.fileName),
          reusedExistingFile: false))

      let watcher = Task { try await orchestrator.waitUntilVerified { _ in } }
      try await Task.sleep(for: .milliseconds(50))
      watcher.cancel()
      do {
        try await watcher.value
        XCTFail("A cancelled watcher must stop waiting")
      } catch is CancellationError {}

      release.signal()
      try await orchestrator.waitUntilVerified { _ in }
      XCTAssertEqual(orchestrator.currentState(), .verified)
    }

    func testACancelledHashCannotPublishVerified() async throws {
      let payload = try pinnedPayload(Data("payload".utf8))
      let entered = DispatchSemaphore(value: 0)
      let release = DispatchSemaphore(value: 0)
      let orchestrator = PayloadPrefetchOrchestrator(
        makeNetwork: {
          MockNetworkPath(
            InstallerNetworkPathSnapshot(
              isSatisfied: true, isExpensive: false, isConstrained: false))
        },
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { _, _ in
          entered.signal()
          release.wait()
          return true
        },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { _, _, _ in throw CancellationError() }
      )
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: payload,
          fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(
            "hash-race-\(UUID().uuidString).bin"),
          reusedExistingFile: false))
      await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
          entered.wait()
          continuation.resume()
        }
      }

      orchestrator.cancel()
      XCTAssertEqual(orchestrator.currentState(), .idle)
      release.signal()
      try await orchestrator.waitForRetirement()

      XCTAssertEqual(orchestrator.currentState(), .idle)
    }

    func testBackgroundCancellationJoinsWritersBeforeRetirementAndSuccessorSpaceChecks()
      async throws
    {
      let firstData = Data("retired-payload".utf8)
      let secondData = Data("current-payload".utf8)
      let first = try pinnedPayload(firstData, fileName: "first.bin")
      let second = try pinnedPayload(secondData, fileName: "second.bin")
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-retirement-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let directories = RecordingBox<URL>()
      let events = RecordingBox<String>()
      let gate = PrefetchRetirementGate()
      let orchestrator = PayloadPrefetchOrchestrator(
        makeNetwork: { MockNetworkPath(Self.unmetered) },
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { directory in
          RetirementFreeSpace {
            if let retired = directories.values.first, retired != directory {
              events.append(
                FileManager.default.fileExists(atPath: retired.path)
                  ? "space-before-retirement" : "space-after-retirement")
            }
            return 8_000_000_000
          }
        },
        matchesPinned: { _, _ in false },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { artifact, directory, _ in
          let file = directory.appendingPathComponent(artifact.fileName)
          if artifact.fileName == "first.bin" {
            try firstData.write(to: file)
            directories.append(directory)
            await gate.wait()
            // Ignore cancellation and finish a write: deletion must join us.
            try Data("late writer".utf8).write(to: directory.appendingPathComponent("late-part"))
            events.append("writer-finished")
          } else {
            try secondData.write(to: file)
            events.append("successor-staged")
          }
          return StagedInstallerArtifact(
            artifact: artifact, fileURL: file, reusedExistingFile: false)
        })
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: first, fileURL: root.appendingPathComponent(first.fileName),
          reusedExistingFile: false))
      await gate.waitUntilEntered()
      let retired = try XCTUnwrap(directories.values.first)
      orchestrator.cancel()
      // Cancellation has returned while the deliberately blocked writer owns
      // this directory. Its files must stay until that writer finishes.
      XCTAssertEqual(orchestrator.currentState(), .idle)
      XCTAssertTrue(FileManager.default.fileExists(atPath: retired.path))
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: second, fileURL: root.appendingPathComponent(second.fileName),
          reusedExistingFile: false))
      try await Task.sleep(for: .milliseconds(100))
      XCTAssertFalse(events.values.contains("successor-staged"))
      XCTAssertFalse(events.values.contains("space-before-retirement"))
      await gate.release()
      try await orchestrator.waitForRetirement()
      try await orchestrator.waitUntilVerified { _ in }
      XCTAssertFalse(FileManager.default.fileExists(atPath: retired.path))
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: root.appendingPathComponent(first.fileName).path))
      XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(second.fileName)), secondData)
      let order = events.values
      let finished = try XCTUnwrap(order.firstIndex(of: "writer-finished"))
      let space = try XCTUnwrap(order.firstIndex(of: "space-after-retirement"))
      XCTAssertLessThan(finished, space)
      XCTAssertFalse(order.contains("space-before-retirement"))
      orchestrator.cancel()
      try await orchestrator.waitForRetirement()
    }

    func testCancellationFromStartupProgressReturnsWithoutHashingOrDeadlocking() async throws {
      let artifact = try pinnedPayload(Data("callback-cancel".utf8))
      let registered = DispatchSemaphore(value: 0)
      let hashes = RecordingBox<Bool>()
      let orchestrator = PayloadPrefetchOrchestrator(
        makeNetwork: { MockNetworkPath(Self.unmetered) },
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { _, _ in
          hashes.append(true)
          return false
        },
        requiredFreeBytes: { $0 }, stage: { _, _, _ in throw CancellationError() })
      let watcher = Task {
        try await orchestrator.waitUntilVerified { state in
          if state == .idle { registered.signal() }
          if state == .verifying { orchestrator.cancel() }
        }
      }
      let observed = await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
          continuation.resume(returning: registered.wait(timeout: .now() + .seconds(3)))
        }
      }
      XCTAssertEqual(observed, .success)
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: artifact,
          fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(
            "callback-cancel-\(UUID().uuidString).bin"), reusedExistingFile: false))
      do {
        try await watcher.value
        XCTFail("The observer cancelled this generation")
      } catch { XCTAssertEqual(error as? PayloadPrefetchError, .cancelled) }
      try await orchestrator.waitForRetirement()
      XCTAssertTrue(hashes.values.isEmpty)
      XCTAssertEqual(orchestrator.currentState(), .idle)
    }

    private func orchestrator(
      _ stage: @escaping PayloadPrefetchOrchestrator.StageHandler
    ) -> PayloadPrefetchOrchestrator {
      PayloadPrefetchOrchestrator(
        makeNetwork: { MockNetworkPath(Self.unmetered) },
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { _, _ in false },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: stage)
    }

    private func pinnedParts(_ data: Data) throws -> (PinnedInstallerArtifact, [Data]) {
      func digest(_ bytes: Data) -> String {
        "sha256:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
      }
      let half = data.count / 2
      let chunks = [data.prefix(half), data.suffix(from: half)].map { Data($0) }
      let parts = try chunks.enumerated().map { index, chunk in
        try PinnedArtifactPart(
          sourceURL: URL(string: "https://example.com/os.bin.part0\(index)")!,
          fileName: "os.bin.part0\(index)", expectedDigest: digest(chunk),
          expectedSizeBytes: UInt64(chunk.count))
      }
      let artifact = try PinnedInstallerArtifact(
        role: "payload", sourceURL: URL(string: "https://example.com/os.bin")!,
        fileName: "os.bin", expectedDigest: digest(data), expectedSizeBytes: UInt64(data.count),
        parts: parts)
      return (artifact, chunks)
    }

    private func pinnedPayload(_ data: Data, fileName: String = "os.bin") throws
      -> PinnedInstallerArtifact
    {
      try PinnedInstallerArtifact(
        role: "payload",
        sourceURL: URL(string: "https://example.com/\(fileName)")!,
        fileName: fileName,
        expectedDigest: "sha256:"
          + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
        expectedSizeBytes: UInt64(data.count)
      )
    }
  }

  private final class RecordingBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []
    func append(_ value: Value) {
      lock.withLock { storage.append(value) }
    }
    var values: [Value] {
      lock.withLock { storage }
    }
  }

  private struct RetirementFreeSpace: InstallerFreeSpaceChecking {
    let read: @Sendable () throws -> UInt64
    init(_ read: @escaping @Sendable () throws -> UInt64) { self.read = read }
    func availableBytes() throws -> UInt64 { try read() }
  }

  private actor PrefetchRetirementGate {
    private var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
      entered = true
      await withCheckedContinuation { continuation = $0 }
    }
    func waitUntilEntered() async {
      while !entered { await Task.yield() }
    }
    func release() {
      continuation?.resume()
      continuation = nil
    }
  }

  private final class MockNetworkPath: InstallerNetworkPathObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: InstallerNetworkPathSnapshot
    private var continuations: [UUID: AsyncStream<InstallerNetworkPathSnapshot>.Continuation] = [:]

    init(_ snapshot: InstallerNetworkPathSnapshot) {
      self.snapshot = snapshot
    }

    func current() -> InstallerNetworkPathSnapshot {
      lock.withLock { snapshot }
    }

    func updates() -> AsyncStream<InstallerNetworkPathSnapshot> {
      AsyncStream { continuation in
        let id = UUID()
        lock.lock()
        continuations[id] = continuation
        let snapshot = snapshot
        lock.unlock()
        continuation.yield(snapshot)
        continuation.onTermination = { [weak self] _ in
          self?.lock.lock()
          self?.continuations[id] = nil
          self?.lock.unlock()
        }
      }
    }

    func publish(_ snapshot: InstallerNetworkPathSnapshot) {
      lock.lock()
      self.snapshot = snapshot
      let pending = Array(continuations.values)
      lock.unlock()
      for continuation in pending {
        continuation.yield(snapshot)
      }
    }
  }

  private struct MockFreeSpace: InstallerFreeSpaceChecking, Sendable {
    let bytes: UInt64
    func availableBytes() throws -> UInt64 { bytes }
  }

  private final class MutableFreeSpace: InstallerFreeSpaceChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: UInt64

    init(bytes: UInt64) {
      storage = bytes
    }

    var bytes: UInt64 {
      get { lock.withLock { storage } }
      set { lock.withLock { storage = newValue } }
    }

    func availableBytes() throws -> UInt64 { bytes }
  }

  private final class ControllerBox: @unchecked Sendable {
    var controller: PayloadPrefetchController?
  }

  private final class MockKeepAwake: InstallerKeepAwakeHolding, @unchecked Sendable {
    private(set) var acquired = 0
    private(set) var released = 0
    func acquire() { acquired += 1 }
    func release() { released += 1 }
  }

  private final class MockPrefetchDownloader: PayloadPrefetchDownloading, @unchecked Sendable {
    let delayNanoseconds: UInt64
    private(set) var starts = 0

    init(delayNanoseconds: UInt64 = 0) {
      self.delayNanoseconds = delayNanoseconds
    }

    func download(
      report: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws {
      starts += 1
      report(50, 100)
      if starts == 1, delayNanoseconds > 0 {
        try await Task.sleep(nanoseconds: delayNanoseconds)
      }
      try Task.checkCancellation()
      report(100, 100)
    }
  }
#endif
