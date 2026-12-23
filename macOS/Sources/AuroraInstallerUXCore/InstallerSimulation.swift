#if (DEBUG || AURORA_PLAYGROUND) && os(macOS)
  import Foundation
  import AuroraAppleInstallerTrustCore

  public enum InstallerSimulationScenario: String, CaseIterable, Identifiable, Sendable {
    case success, freeSpace, unsupported, engineUnavailable, existingInstall, missingHelper
    case downloadFailure, invalidDownload, outdatedInstaller, planFailure, insufficientSpace,
      tightDisk, reserveColorPreview, lowReserve
    case noMacRelease, modelNotOnChannel, channelUnreachable
    case allocationClamped, allocationAligned, approvalChanged, credentialsRejected, connectionLost
    case emptyReply, helperFailure, degradedProgress, recoveryRetry, manualRecovery
    case shutdownFailure, completed, installationMedia, spaceChanged
    case partitions, partitionsFreeAfterMacOS, partitionsTwoMacOS, partitionsNoRoom
    case partitionsMovedStartupVolume

    public var id: String { rawValue }
    public var title: String {
      switch self {
      case .success: "Successful installation → Recovery"
      case .freeSpace: "Free space available · retain macOS"
      case .unsupported: "Unsupported Mac"
      case .engineUnavailable: "Engine unavailable"
      case .existingInstall: "Existing installation"
      case .missingHelper: "Installation service missing"
      case .downloadFailure: "Download interrupted"
      case .invalidDownload: "Download verification failed"
      case .outdatedInstaller: "Outdated installer"
      case .noMacRelease: "Channel has no Mac release yet"
      case .modelNotOnChannel: "Channel doesn’t include this Mac"
      case .channelUnreachable: "Channel release list missing (404)"
      case .planFailure: "No eligible disk allocation"
      case .insufficientSpace: "Not enough space · quantified shortfall"
      case .tightDisk: "Tight disk · live space cautions"
      case .reserveColorPreview: "UI preview · drag across macOS reserve"
      case .lowReserve: "Tight disk · macOS already below its reserve"
      case .allocationClamped: "Disk size adjusted during review"
      case .allocationAligned: "Disk alignment · whole GB unchanged"
      case .approvalChanged: "Plan changes before approval"
      case .credentialsRejected: "Credentials rejected on first attempt"
      case .connectionLost: "Connection lost after a disk change"
      case .emptyReply: "Installation result missing"
      case .helperFailure: "Installation service fails after a disk change"
      case .degradedProgress: "Live progress interrupted"
      case .recoveryRetry: "Recovery fails, then retry succeeds"
      case .manualRecovery: "Manual recovery required"
      case .shutdownFailure: "Shutdown request fails"
      case .completed: "Installation complete → first-boot check"
      case .installationMedia: "Installation media required"
      case .spaceChanged: "Space shrinks before install · engine refuses plan"
      case .partitions: "Partitions · two Aurora installs, other Linux and free space"
      case .partitionsFreeAfterMacOS: "Partitions · free space right after macOS"
      case .partitionsTwoMacOS: "Partitions · two macOS installs"
      case .partitionsNoRoom: "Partitions · no room for another installation"
      case .partitionsMovedStartupVolume:
        "Partitions · free space, then Linux set up outside this app"
      }
    }

    public var guidance: String {
      switch self {
      case .reserveColorPreview:
        "UI-only fixture with a wider slider range: choose 42 GB for exactly 38 GB free in macOS, then drag above and below it. The macOS segment and warning should change together. The real planner normally caps the slider at the reserve."
      case .lowReserve:
        "macOS already has only 35 GB free, below its 38 GB reserve, so the planner can take no space from it. The installer refuses with the full shortfall: Aurora's 40 GB minimum plus the 3 GB macOS needs to get back to its reserve."
      case .allocationClamped:
        "Choose a larger size, then apply it. The simulated limit returns to the original size. Confirm the displayed size resets and acknowledgement clears."
      case .missingHelper:
        "Approve the plan. Install must remain unavailable. Use Edit disk size to return to review."
      case .credentialsRejected:
        "Submit the test account. The first attempt is rejected; the next succeeds."
      case .connectionLost, .emptyReply, .helperFailure:
        "Check the last verified activity. Starting another installation must remain unavailable."
      case .recoveryRetry:
        "Retry Recovery using the test account. The simulation must not repeat disk preparation."
      case .shutdownFailure:
        "Request shutdown from Recovery. Confirm your Mac stays on and the steps remain visible."
      case .spaceChanged:
        "Install the 137 GB plan. The engine refuses it before changing the disk. Choose Check available space: the new plan offers 133 GB, the acknowledgement clears, and the next install succeeds."
      case .unsupported:
        "The simulated Mac is a MacBook Pro 14-inch (M4 Pro). The message must name it and list the A18 Pro, M1, M2 and M3 families from the simulated signed catalog."
      case .noMacRelease:
        "The test channel's signed catalog lists no Mac. Its channel label says No Mac release yet, and Continue explains the channel has nothing to install, not a network or verification problem."
      case .modelNotOnChannel:
        "The test channel's signed catalog lists other Macs only. Its channel label says Not available for this Mac, and Continue names this Mac and the models the channel supports."
      case .channelUnreachable:
        "The test channel's catalog address returns 404. Its channel label says Couldn’t load, and Continue reports a server problem, never a missing Mac release."
      case .partitions:
        "Two Aurora installations, another installer’s Linux and 36 GB of free space. Erase is unavailable with several installations; Reset is in each row's ⋯ menu. Choose Use free space or Shrink macOS, then Continue to the size screen."
      case .partitionsFreeAfterMacOS:
        "60 GB is free right after macOS, then one Aurora installation, which Erase can remove. Shrinking macOS can't add the free space after it; both are separate options."
      case .partitionsTwoMacOS:
        "Two macOS installations. Each with at least 50 GB free can shrink; it always keeps 38 GB free."
      case .partitionsNoRoom:
        "No free space, and macOS has less than 50 GB free: the screen explains there is no room. Reset still works in place."
      case .partitionsMovedStartupVolume:
        "102.5 GB is free right after macOS, then a Linux system whose startup volume comes after its Linux partitions. The list shows the free space and one row, with one Erase, for that system. The free space is the first choice and already selected."
      default:
        "Walk through the installer with test data. Check keyboard navigation, smaller windows, and activity details. Reset starts again."
      }
    }
  }

  /// An in-memory environment. It never constructs a live adapter, reads the
  /// host, opens a socket, invokes XPC, downloads files, or requests OS shutdown.
  /// Synthetic transcripts still pass through the real journal decoder.
  public final class InstallerSimulationEnvironment: InstallerEnvironment, @unchecked Sendable {
    public let scenario: InstallerSimulationScenario
    private let delay: Duration
    private let lock = NSLock()
    private var approved = false
    private var attempts = 0
    private var cancelled = false
    public let channel: ReleaseChannel
    /// What Edge's catalog offers the simulated Mac and whether it is
    /// family-qualified, which decides whether it opens on Edge or Nightly.
    public let edge: EdgeCatalogCheck
    /// The channel recorded for the simulated installation, if any.
    public let installedChannel: ReleaseChannel?
    /// Today's Edge as most Macs see it: no qualified release yet.
    public static let defaultEdge = EdgeCatalogCheck(availability: .notPublished)
    /// The simulator opens where a real Mac with today's Edge would: Nightly.
    public static var launchChannel: ReleaseChannel {
      ReleaseChannelPreference.launchDefault(descriptorDefault: .testing, edge: defaultEdge)
    }

    public init(
      scenario: InstallerSimulationScenario, channel: ReleaseChannel = .testing,
      edge: EdgeCatalogCheck = InstallerSimulationEnvironment.defaultEdge,
      installedChannel: ReleaseChannel? = nil,
      delay: Duration = .milliseconds(600)
    ) {
      self.scenario = scenario
      self.channel = channel
      self.edge = edge
      self.installedChannel = installedChannel
      self.delay = delay
    }

    public var isSimulation: Bool { true }
    /// Test data for the review's report. A simulation never sends one.
    public func installStatsFacts() -> InstallStatsFacts? {
      InstallStatsFacts(
        installer: "0.0.0", channel: channel.rawValue, release: 1, profile: "fedora-gnome",
        model: "Mac99,1", chip: "Apple M1", macOS: "27.2")
    }
    public var installationBlocked: Bool { scenario == .unsupported }
    public var engineSupported: Bool { scenario != .unsupported && scenario != .engineUnavailable }
    public var hasApprovedPlan: Bool { lock.withLock { approved } }
    public var helperStatus: HelperDisplay {
      HelperDisplay(status: scenario == .missingHelper ? .missing : .current)
    }
    public func refreshHelperStatus() -> HelperDisplay { helperStatus }
    public func probeHelperStatus() async -> HelperDisplay { helperStatus }
    public func ensureHelper(
      _ authorization: MachineOwnerAuthorization, reenablingSwitchedOff: Bool
    ) async throws {}
    public func cancel() { lock.withLock { cancelled = true } }

    private func tick() async throws {
      try Task.checkCancellation()
      guard !lock.withLock({ cancelled }) else { throw CancellationError() }
      if delay > .zero { try await Task.sleep(for: delay) }
      guard !lock.withLock({ cancelled }) else { throw CancellationError() }
    }

    public func inspect() async throws -> HostDisplay {
      try await tick()
      SimulatedLog.inspection(supported: engineSupported)
      if let layout = Self.partitionsLayout(scenario) {
        return HostDisplay(
          chipAndSpace: "Simulated Mac · \(PlainLanguage.bytes(layout.totalBytes)) disk",
          supported: true, diskLayout: layout)
      }
      return HostDisplay(
        chipAndSpace: "Simulated Mac · 464 GB free", supported: engineSupported,
        blockingReason: scenario == .engineUnavailable ? PlainLanguage.engineUnavailable : nil,
        existingInstalls: scenario == .existingInstall
          ? [ExistingInstallDisplay(sourceIdentifier: "Simulated disk", sizeDescription: "137 GB")]
          : [],
        unsupportedModel: scenario == .unsupported
          ? UnsupportedModelDisplay(
            deviceIdentifier: "apple,j999", modelIdentifier: "Mac99,1",
            supportedDeviceIdentifiers: Self.simulatedCatalogDevices)
          : nil)
    }

    /// Today's channels as a Mac sees them: only Testing has a release for every Mac,
    /// and Edge offers what `edge` says. The three channel scenarios change what the
    /// test channel offers.
    public func channelAvailability() async -> [ReleaseChannel: ReleaseChannelAvailability] {
      var availability: [ReleaseChannel: ReleaseChannelAvailability] = [
        .stable: .noRelease, .rc: .noRelease, .testing: .available, .edge: edge.availability,
      ]
      switch scenario {
      case .noMacRelease: availability[channel] = .noRelease
      case .modelNotOnChannel:
        availability[channel] = .modelUnavailable(
          supportedDeviceIdentifiers: Self.simulatedCatalogDevices)
      case .channelUnreachable: availability[channel] = .checkFailed(.network)
      default: availability[channel] = .available
      }
      return availability
    }

    public func channelReport() async -> ReleaseChannelReport {
      ReleaseChannelReport(
        availability: await channelAvailability(), edgeQualifiesThisMac: edge.qualifiesThisMac)
    }

    /// The simulated installation's recorded channel, else Nightly.
    public func existingInstallationChannel(sourceIdentifier: String?) -> ReleaseChannel? {
      installedChannel ?? .testing
    }

    /// The supported M1 to M6 Macs and the MacBook Neo every catalog
    /// enables (scripts/supported-models.json).
    public static let simulatedCatalogDevices = [
      "apple,j274", "apple,j293", "apple,j313", "apple,j456", "apple,j457", "apple,j314s",
      "apple,j314c", "apple,j316s", "apple,j316c", "apple,j375c", "apple,j375d", "apple,j413",
      "apple,j415", "apple,j473", "apple,j493", "apple,j414s", "apple,j414c", "apple,j416s",
      "apple,j416c", "apple,j474s", "apple,j475c", "apple,j475d", "apple,j180d", "apple,j433",
      "apple,j434", "apple,j504", "apple,j613", "apple,j615", "apple,j514s", "apple,j514c",
      "apple,j514m", "apple,j516s", "apple,j516c", "apple,j516m", "apple,j575d", "apple,j604",
      "apple,j623", "apple,j624", "apple,j713", "apple,j715", "apple,j773g", "apple,j614s",
      "apple,j614c", "apple,j616s", "apple,j616c", "apple,j773s", "apple,j575c", "apple,j813",
      "apple,j873g", "apple,j700", "apple,j704", "apple,j815", "apple,j804", "apple,j833ct",
      "apple,j714c", "apple,j714s", "apple,j716c", "apple,j716s", "apple,j775c", "apple,j775d",
      "apple,j873s",
      "apple,k114c", "apple,k114s", "apple,k116c", "apple,k116s",
    ]

    private var refusedOnce: Bool {
      scenario == .spaceChanged && lock.withLock { attempts > 0 }
    }

    public func preparePlan(
      auroraBytes: UInt64?,
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay {
      progress(AssetProgressUpdate(stage: .fetchingCatalog))
      SimulatedLog.catalog(channel: channel)
      try await tick()
      switch scenario {
      case .channelUnreachable:
        SimulatedLog.line(
          .error, "download", "catalog.json failed: The download server answered HTTP 404.")
        throw InstallerReleaseConfigurationError.unexpectedHTTPStatus(404)
      case .noMacRelease: throw InstallerAssetPreparationError.noMacRelease
      case .modelNotOnChannel:
        throw InstallerAssetPreparationError.notInCatalog(
          deviceIdentifier: "apple,j999", modelIdentifier: "Mac99,1",
          supportedDeviceIdentifiers: Self.simulatedCatalogDevices)
      case .outdatedInstaller:
        throw InstallerAssetPreparationError.installerOutdated(
          current: InstallerVersion(major: 1, minor: 0, patch: 0),
          minimum: InstallerVersion(major: 2, minor: 0, patch: 0),
          downloadURL: URL(string: "https://example.invalid/simulation")!)
      default: break
      }
      SimulatedLog.downloadStarted(total: 4_000_000_000)
      for step in 1...5 {
        progress(
          AssetProgressUpdate(
            stage: .downloading,
            rows: [
              AssetProgressRow(
                role: "payload", fileName: "Simulated Aurora release",
                bytesCompleted: UInt64(step) * 800_000_000,
                totalBytes: 4_000_000_000, phase: step == 5 ? .verified : .downloading)
            ]))
        if step < 5 { SimulatedLog.downloadProgress(step * 800_000_000, of: 4_000_000_000) }
        try await tick()
        if step == 2 && scenario == .downloadFailure {
          SimulatedLog.downloadInterrupted()
          throw URLError(.networkConnectionLost)
        }
      }
      if scenario == .invalidDownload {
        SimulatedLog.downloadMismatch()
        throw ArtifactStageError.digestMismatch(
          expected: "simulation-expected", actual: "simulation-corrupt")
      }
      SimulatedLog.downloadVerified()
      if scenario == .planFailure {
        throw InstallerAllocationRecommendationError.noEligibleCandidate
      }
      if scenario == .insufficientSpace {
        throw InstallerAllocationRecommendationError.insufficientSpace(
          requiredBytes: 40_000_000_000, availableBytes: 34_500_000_000)
      }
      // As the planner does: a macOS container already below its reserve
      // offers no space, and the shortfall adds the reserve deficit.
      if scenario == .lowReserve {
        throw InstallerAllocationRecommendationError.insufficientSpace(
          requiredBytes: 43_000_000_000, availableBytes: 0)
      }
      if [.tightDisk, .reserveColorPreview].contains(scenario) {
        let maximum: UInt64 =
          scenario == .reserveColorPreview ? 60_000_000_000 : 42_000_000_000
        let chosen = min(maximum, max(40_000_000_000, auroraBytes ?? 40_000_000_000))
        return .plan(
          PlanDisplay(
            diskTotalBytes: 245_000_000_000, auroraBytes: chosen,
            bindingDigest: "simulation-tight-\(chosen)", minimumBytes: 40_000_000_000,
            maximumBytes: maximum,
            macOSFreeBeforeAllocationBytes: 80_000_000_000,
            recommendedAuroraBytes: 77_000_000_000))
      }
      progress(AssetProgressUpdate(stage: .planning))
      SimulatedLog.line(
        .progress, "Installer", "Checking this Mac with the release's installation engine")
      try await tick()
      let initial: UInt64 = 137_438_953_472
      let maximum: UInt64 =
        scenario == .allocationClamped && auroraBytes != nil
        ? initial : (refusedOnce ? 133_000_000_000 : 700_000_000_000)
      let requested = min(maximum, max(80_000_000_000, auroraBytes ?? initial))
      let unit = NativePlanRequest.allocationUnitBytes
      let length = scenario == .allocationAligned ? requested - requested % unit : requested
      SimulatedLog.line(
        .progress, "Installer",
        "Planning \(InstallerLog.bytes(length)) for Aurora: resize of disk0s2 (allowed "
          + "\(InstallerLog.bytes(80_000_000_000)) to \(InstallerLog.bytes(maximum)))")
      return .plan(
        PlanDisplay(
          diskTotalBytes: scenario == .freeSpace ? 900_000_000_000 : 994_662_584_320,
          auroraBytes: length,
          bindingDigest: "simulation-\(length)", minimumBytes: 80_000_000_000,
          maximumBytes: maximum,
          releaseDescription:
            "SIMULATION · \(channel.rawValue.uppercased()) · Aurora test release",
          targetDescription:
            "Simulated internal disk · \(scenario == .freeSpace ? "Use free space" : "Resize macOS container")",
          fixedMacOSBytes: scenario == .freeSpace ? 100_000_000_000 : nil))
    }

    // MARK: Partitions

    private var resetRequested = false

    public func preparePlan(
      auroraBytes: UInt64?, target: InstallerPlanTarget,
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay {
      progress(AssetProgressUpdate(stage: .fetchingCatalog))
      try await tick()
      guard let layout = Self.partitionsLayout(scenario), let option = layout.option(for: target),
        let running = layout.segments.first(where: { $0.kind == .macOS })
      else { throw InstallerPlanPreparationError.targetUnavailable }
      for step in 1...3 {
        progress(
          AssetProgressUpdate(
            stage: .downloading,
            rows: [
              AssetProgressRow(
                role: "payload", fileName: "Simulated Aurora release",
                bytesCompleted: UInt64(step) * 1_000_000_000, totalBytes: 3_000_000_000,
                phase: step == 3 ? .verified : .downloading)
            ]))
        try await tick()
      }
      progress(AssetProgressUpdate(stage: .planning))
      lock.withLock { resetRequested = false }
      let unit: UInt64 = 1_000_000_000
      // As the planner does: a resize withholds a small drift margin, and a
      // free extent is fixed, so Aurora takes all of it.
      let maximum =
        option.kind == .shrink
        ? option.maximumBytes - option.maximumBytes / 20 : option.maximumBytes
      let minimum: UInt64 = option.kind == .shrink ? 30 * unit : maximum
      let chosen = min(
        maximum,
        max(minimum, auroraBytes ?? InstallerAllocationRecommendation.balancedTargetBytes))
      let source: PlanAllocationSource
      switch target {
      case .freeSpace: source = .freeExtent
      case .shrink(let identifier):
        source = identifier == running.id ? .macOSResize : .otherContainerResize
      }
      let name = layout.row(running.id)?.name ?? "macOS"
      let sourceName: String =
        if case .shrink(let identifier) = target { layout.row(identifier)?.name ?? "macOS" } else {
          name
        }
      return .plan(
        PlanDisplay(
          diskTotalBytes: layout.totalBytes, auroraBytes: chosen,
          bindingDigest: "simulation-partitions-\(option.id)-\(chosen)",
          isResizable: option.kind == .shrink, minimumBytes: minimum, maximumBytes: maximum,
          releaseDescription: "SIMULATION · \(channel.rawValue.uppercased()) · Aurora test release",
          targetDescription: source == .freeExtent
            ? "Simulated internal disk · Use free space"
            : "Simulated internal disk · Resize \(sourceName)",
          fixedMacOSBytes: source == .macOSResize ? nil : running.bytes,
          macOSFreeBeforeAllocationBytes: source == .macOSResize
            ? layout.freeBytes(of: running.id) : nil,
          recommendedAuroraBytes: 40 * unit, allocationSource: source,
          baselineMacOSBytes: running.bytes,
          otherAllocatedBytes: layout.totalBytes - running.bytes
            - (source == .freeExtent ? option.maximumBytes : 0)))
    }

    public func preparePreservedReinstallPlan(
      sourceIdentifier: String,
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay {
      progress(AssetProgressUpdate(stage: .fetchingCatalog))
      try await tick()
      guard let layout = Self.partitionsLayout(scenario),
        let row = layout.row(sourceIdentifier), row.reset?.isAvailable == true,
        let running = layout.segments.first(where: { $0.kind == .macOS })
      else { throw InstallerPlanPreparationError.preservedReinstallUnavailable }
      progress(AssetProgressUpdate(stage: .planning))
      lock.withLock { resetRequested = true }
      return .plan(
        PlanDisplay(
          diskTotalBytes: layout.totalBytes, auroraBytes: row.bytes,
          bindingDigest: "simulation-reset-\(sourceIdentifier)", isResizable: false,
          releaseDescription: "SIMULATION · \(channel.rawValue.uppercased()) · Aurora test release",
          targetDescription: "Existing Aurora installation · Reset without resizing",
          fixedMacOSBytes: running.bytes, allocationSource: .preservedInstall,
          baselineMacOSBytes: running.bytes,
          otherAllocatedBytes: layout.totalBytes - running.bytes - row.bytes))
    }

    /// Recorded-looking layouts for the Partitions screen, on a 500 GB Mac.
    public static func partitionsLayout(_ scenario: InstallerSimulationScenario)
      -> DiskLayoutDisplay?
    {
      let gb: UInt64 = 1_000_000_000
      typealias Region = NativeDiskLayout.Region
      var regions = [Region]()
      var offset: UInt64 = 24_576
      var number = 1
      func add(
        _ kind: NativeDiskLayout.Kind, _ name: String, _ bytes: UInt64, free: UInt64? = nil,
        recognized: Bool = false, running: Bool = false
      ) {
        let identifier = kind == .free ? nil : "disk0s\(number)"
        if kind != .free { number += 1 }
        let uuid = identifier.map { "00000000-0000-4000-8000-0000000000\($0.suffix(2))" }
        // As the erase rule decides: macOS and Apple's partitions never go.
        let refusal: String? =
          switch kind {
          case .macOS: "macOS is never erased here."
          case .appleSystem: "Apple’s system partitions are never erased."
          default: nil
          }
        regions.append(
          Region(
            kind: kind, identifier: identifier, uuid: uuid,
            offsetBytes: offset, lengthBytes: bytes, name: name, freeBytes: free,
            recognized: recognized, isRunningMacOS: running, memberUUIDs: uuid.map { [$0] } ?? [],
            eraseRefusal: refusal))
        offset += bytes
      }
      add(.appleSystem, "Apple system", 524_288_000)
      switch scenario {
      case .partitions:
        add(.macOS, "Macintosh HD", 260 * gb, free: 110 * gb, running: true)
        add(.linux, "Aurora Fedora Remix", 80 * gb, recognized: true)
        add(.free, "Free", 36 * gb)
        add(.linux, "Aurora Alarm", 48 * gb, recognized: true)
        add(.linux, "Fedora Linux with KDE Plasma", 64 * gb)
      case .partitionsFreeAfterMacOS:
        add(.macOS, "Macintosh HD", 300 * gb, free: 92 * gb, running: true)
        add(.free, "Free", 60 * gb)
        add(.linux, "Aurora Fedora Remix", 128 * gb, recognized: true)
      case .partitionsTwoMacOS:
        add(.macOS, "Macintosh HD", 300 * gb, free: 140 * gb, running: true)
        add(.macOS, "macOS Tahoe Beta", 188 * gb, free: 64 * gb)
      case .partitionsNoRoom:
        add(.macOS, "Macintosh HD", 300 * gb, free: 41 * gb, running: true)
        add(.linux, "Aurora Fedora Remix", 128 * gb, recognized: true)
        add(.linux, "Aurora Alarm", 60 * gb, recognized: true)
      case .partitionsMovedStartupVolume:
        add(.macOS, "Macintosh HD", 266 * gb, free: 110 * gb, running: true)
        add(.free, "Free", 102_500_000_000)
        add(.linux, "Aurora", 126 * gb)
      default:
        return nil
      }
      add(.appleSystem, "Recovery", 5_368_709_120)
      let linux = regions.filter { $0.kind == .linux && $0.recognized }
      // The removal service erases only a lone installation.
      let removable =
        linux.count == 1 && regions.filter { $0.kind == .linux }.count == 1
        ? linux[0].uuid : nil
      var shrinkable = [String: UInt64]()
      for region in regions where region.kind == .macOS {
        if let identifier = region.identifier, let free = region.freeBytes,
          free > PlanDisplay.recommendedMacOSFreeBytes
        {
          shrinkable[identifier] = free - PlanDisplay.recommendedMacOSFreeBytes
        }
      }
      return DiskLayoutDisplay(
        layout: NativeDiskLayout(
          diskBytes: offset + 20_480, regions: regions,
          removableStartupContainerUUID: removable),
        freeSpaceOffsets: Set(regions.filter { $0.kind == .free }.map(\.offsetBytes)),
        shrinkableBytes: shrinkable,
        resettableSources: Set(linux.compactMap(\.identifier)),
        icon: {
          $0.recognized ? .auroraVolume : ($0.kind == .linux ? .linuxDrive : .internalDrive)
        })
    }

    public func approve() throws {
      if scenario == .approvalChanged { throw SimulationError.planChanged }
      lock.withLock { approved = true }
    }
    public func discardApproval() { lock.withLock { approved = false } }

    /// The steps a real helper reports before the first journal record, so
    /// the simulated Install screen shows its preparation.
    static let preparationSteps = [
      "credential_validation", "helper_import", "source_owner", "payload_preflight",
      "firmware_preparation", "stub_files_preflight", "finishing_preflight",
    ]

    public func execute(
      operation: InstallOperationKind, authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      journal: @escaping @Sendable (Data) -> Void,
      preparation: @escaping @Sendable (String) -> Void
    ) async throws -> CompletionDisplay {
      // A first attempt whose credentials are refused never gets past them.
      let refused = scenario == .credentialsRejected && lock.withLock { attempts } == 0
      if hasApprovedPlan { SimulatedLog.jobAccepted(operation) }
      if refused { SimulatedLog.stepStopped("credential_validation", seconds: 0.81) }
      if operation == .install, hasApprovedPlan, !refused {
        for step in Self.preparationSteps {
          try await tick()
          preparation(step)
          SimulatedLog.step(step, seconds: 0.2 + Double(step.count % 7) / 10)
        }
      }
      return try await execute(
        operation: operation, authorization: authorization, encryptLinuxDisk: encryptLinuxDisk,
        journal: journal)
    }

    public func execute(
      operation: InstallOperationKind, authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      journal: @escaping @Sendable (Data) -> Void
    ) async throws -> CompletionDisplay {
      _ = encryptLinuxDisk
      // The dummy authorization is deliberately never inspected or retained.
      guard hasApprovedPlan else { throw SimulationError.planChanged }
      let attempt = lock.withLock {
        attempts += 1
        return attempts
      }
      try await tick()
      if scenario == .credentialsRejected && attempt == 1 {
        throw EngineXPCSubmissionError.machineOwnerCredentialsRejected
      }
      if scenario == .spaceChanged && attempt == 1 {
        SimulatedLog.spaceRefused()
        throw EngineXPCSubmissionError.engineFailed(
          EngineFailureNotice(
            reason: .approvedSpaceChanged, exitStatus: 1, diskUnchanged: true,
            summary: "aurora_execution.ExecutionAdmissionError: approved extent changed"))
      }
      if operation == .retryRecoveryAuthorization { return completion() }
      for (index, line) in Self.journalLines.enumerated() {
        SimulatedLog.beforeRecord(index, scenario: scenario)
        try await tick()
        journal(scenario == .degradedProgress && index == 5 ? Data("broken\n".utf8) : line)
        SimulatedLog.record(index, scenario: scenario, operation: operation)
        if index == 5 {
          if scenario == .connectionLost { throw EngineXPCSubmissionError.connectionFailed }
          if scenario == .helperFailure {
            throw EngineXPCSubmissionError.helperRejected(domain: "Simulation", code: 1)
          }
          if scenario == .emptyReply { throw EngineXPCSubmissionError.emptyResponse }
        }
        if index == 7 && scenario == .recoveryRetry && operation == .install {
          throw EngineXPCSubmissionError.recoveryAuthorizationFailed
        }
      }
      SimulatedLog.line(.progress, "helper", "Installation job 3f2a91c0 finished")
      return completion()
    }

    private func completion() -> CompletionDisplay {
      // A preserved reset keeps the enrolled startup volume: no Recovery step.
      let reset = lock.withLock { resetRequested }
      let next: InstallerNextAction =
        switch scenario {
        case _ where reset: .verifyInstalledSystem
        case .manualRecovery: .manualRecovery
        case .completed: .verifyInstalledSystem
        case .installationMedia: .attachInstallationMedia
        default: .enterRecovery
        }
      let handoff: HandoffDisplay? =
        next == .enterRecovery || next == .attachInstallationMedia
        ? HandoffDisplay(
          headline: next == .enterRecovery
            ? PlainLanguage.recoveryHeadline : PlainLanguage.mediaHeadline,
          steps: PlainLanguage.recoverySteps(for: [
            "enterOneTrueRecovery", "authenticateMachineOwner",
          ])) : nil
      return CompletionDisplay(
        nextAction: next, headline: PlainLanguage.doneHeadline,
        subheadline: PlainLanguage.nextActionMessage(next), verified: [], handoff: handoff)
    }

    public func requestShutdown() -> Bool { scenario != .shutdownFailure }
    public func requestRestart() -> Bool { scenario != .shutdownFailure }

    enum SimulationError: Error { case planChanged }

    public static var journalLines: [Data] {
      LiveInstallJournalModel.lines(in: Data(syntheticJournal.utf8)).map { $0 + [0x0A] }
    }
    // Synthetic protocol records; no hardware evidence or reusable approval.
    private static let syntheticJournal = #"""
      {"payload":{"device_identifier":"apple,j314s","support":"supported"},"schema_version":1,"sequence":1,"type":"inspection"}
      {"payload":{"candidates":[{"kind":"resize","length_bytes":994662584320,"minimum_container_bytes":201113731072,"minimum_install_bytes":76562825216,"offset_bytes":524312576,"source_identifier":"disk0s2"}],"layout_digest":"sha256:45772bb3571562eea859a31406a494f4e1dcfc85928097af5e78e880ce94f7f0","system_store_identifier":"disk0"},"schema_version":1,"sequence":2,"type":"inventory"}
      {"payload":{"candidate_kind":"resize","device_identifier":"apple,j314s","engine_digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"simulation","layout_digest":"sha256:45772bb3571562eea859a31406a494f4e1dcfc85928097af5e78e880ce94f7f0","length_bytes":137438953472,"metadata_digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","offset_bytes":857747943424,"payload_digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a","required_human_steps":["enterOneTrueRecovery","authenticateMachineOwner"],"source_identifier":"disk0s2","store_identifier":"disk0"},"schema_version":1,"sequence":3,"type":"plan"}
      {"payload":{"name":"apfs_preparation_started","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a"},"schema_version":1,"sequence":4,"type":"event"}
      {"payload":{"evidence_digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","identifier":"apfs-target-prepared","phase":"apfs_preparation","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a"},"schema_version":1,"sequence":5,"type":"checkpoint"}
      {"payload":{"name":"stub_and_esp_started","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a"},"schema_version":1,"sequence":6,"type":"event"}
      {"payload":{"evidence_digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","identifier":"stub-and-esp-installed","phase":"stub_and_esp","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a"},"schema_version":1,"sequence":7,"type":"checkpoint"}
      {"payload":{"name":"recovery_handoff_started","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a"},"schema_version":1,"sequence":8,"type":"event"}
      {"payload":{"evidence_digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","identifier":"recovery-handoff-prepared","phase":"awaiting_recovery","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a"},"schema_version":1,"sequence":9,"type":"checkpoint"}
      {"payload":{"outcome":"awaiting_recovery","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a"},"schema_version":1,"sequence":10,"type":"completion"}
      """#
  }
#endif
