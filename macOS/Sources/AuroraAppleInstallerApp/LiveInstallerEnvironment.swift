import AppKit
import AuroraAppleInstallerTrustCore
import AuroraInstallerUXCore
import Foundation

/// The real installer environment.
///
/// It owns the trust objects the screens must never see — the host inspection,
/// the engine transcripts, the prepared plan, the review, the approval, and the
/// release configuration — and hands the UI only render-only display models.
/// Approval is always rebuilt from the retained review, never from a display
/// model, and no credential is ever stored here.
final class LiveInstallerEnvironment: InstallerEnvironment, @unchecked Sendable {
  private let lock = NSLock()
  private let selection: AuroraInstallationSelection
  private let injectedInspector: (any NativeInstallerInspecting)?
  private let inspectHost: @Sendable () throws -> AppleSiliconHostInspection
  private let helperProbe: @Sendable () async -> HelperDisplay
  private let recoveryAccountInspector: (@Sendable () async throws -> RecoveryAccountReply)?
  private let injectedStagingEstimate:
    (@Sendable (String, StagedInstallerArtifact) async throws -> UInt64)?
  private let injectedStartupCheck: (@Sendable (String, StagedInstallerArtifact) throws -> Void)?
  private let macOSFreeBytes: @Sendable () throws -> UInt64
  /// The stub stage's requirement depends only on this Mac and the release
  /// metadata, so a size change reuses it instead of reading the image again.
  private var stagingRequirements = [String: UInt64]()
  /// The developer's macOS stub override for this session, resolved against
  /// this Mac's policy entries when the session starts, or why it can't be.
  /// A request the policy doesn't know is looked up once in `customStub`
  /// (Apple's catalog) before the Mac is inspected.
  private var stubOverride: StubOverrideChoice?
  private var stubOverrideRefusal: String?
  private let customStub: CustomStubResolution?
  /// The override's warning is logged once per session, not per size change.
  private var loggedStubOverrideWarning: String?

  init(
    selection: AuroraInstallationSelection = AuroraInstallationSelection(),
    inspector: (any NativeInstallerInspecting)? = nil,
    inspectHost: @escaping @Sendable () throws -> AppleSiliconHostInspection = {
      try AppleSiliconHostInspector().inspect()
    },
    prefetch: PayloadPrefetchOrchestrator = PayloadPrefetchOrchestrator(),
    helperProbe: @escaping @Sendable () async -> HelperDisplay = {
      await InstallerHelperSetup.probeDisplay()
    },
    recoveryAccountInspector: (@Sendable () async throws -> RecoveryAccountReply)? = nil,
    stagingEstimate: (@Sendable (String, StagedInstallerArtifact) async throws -> UInt64)? = nil,
    startupCheck: (@Sendable (String, StagedInstallerArtifact) throws -> Void)? = nil,
    macOSFreeBytes: @escaping @Sendable () throws -> UInt64 = {
      try MacOSStagingVolume.freeBytes()
    },
    stubVersion: String? = DeveloperMode.shared.requestedStubVersion
  ) {
    let resolution = Self.resolveStubOverride(stubVersion)
    stubOverride = resolution.choice
    stubOverrideRefusal = resolution.refusal
    if stubVersion != nil {
      StubPrefetchOrchestrator.shared.cancelAndDiscard()
    }
    customStub = resolution.custom.map { request in
      CustomStubResolution(request: request) { request in
        let device = try AppleSiliconHostInspector().inspectIdentity().deviceIdentifier
        return try await NativeStubOverride.customChoice(request, deviceIdentifier: device)
      }
    }
    injectedStagingEstimate = stagingEstimate
    injectedStartupCheck = startupCheck
    self.macOSFreeBytes = macOSFreeBytes
    self.selection = selection
    injectedInspector = inspector
    self.inspectHost = inspectHost
    self.prefetch = prefetch
    self.helperProbe = helperProbe
    self.recoveryAccountInspector = recoveryAccountInspector
  }

  /// A requested stub becomes one of the policy's entries this Mac's chip
  /// can start (listed for this board or not), a Custom request for Apple's
  /// catalog when the policy doesn't know it, or a refusal the plan shows.
  static func resolveStubOverride(_ requested: String?) -> (
    choice: StubOverrideChoice?, refusal: String?, custom: String?
  ) {
    guard let requested else { return (nil, nil, nil) }
    do {
      let device = try AppleSiliconHostInspector().inspectIdentity().deviceIdentifier
      return (try NativeStubOverride.resolve(requested, deviceIdentifier: device), nil, nil)
    } catch NativeStubOverrideError.unknown {
      // Not a stub the policy knows: ask Apple's catalog before inspection.
      return (nil, nil, requested)
    } catch let refusal as NativeStubOverrideError {
      return (nil, refusal.message, nil)
    } catch {
      return (
        nil, "macOS stub \(requested) can’t be checked against this Mac’s policy (\(error)).", nil
      )
    }
  }

  /// Resolves a pending Custom request against Apple's catalog. The lookup
  /// runs once; every caller applies its one result, so a refusal or a stub
  /// is published once and never replaced by a different one.
  private func settleCustomStub() async {
    guard let customStub else { return }
    let result = await customStub.value()
    let first: Bool = lock.withLock {
      guard stubOverride == nil, stubOverrideRefusal == nil else { return false }
      switch result {
      case .success(let choice): stubOverride = choice
      case .failure(let error):
        stubOverrideRefusal =
          (error as? NativeStubOverrideError)?.message
          ?? (error as? LocalizedError)?.errorDescription ?? "\(error)"
      }
      return true
    }
    if first, case .success(let choice) = result {
      InstallerLog.progress(
        "Custom macOS stub: \(choice.title) from Apple's catalog, \(choice.sourceURL ?? "")")
    }
  }

  private var currentStubOverride: StubOverrideChoice? { lock.withLock { stubOverride } }

  private var inspector: any NativeInstallerInspecting {
    injectedInspector
      ?? NativeInstallerInspector(
        stubOverride: currentStubOverride,
        firstLookImageBytes: selection.distribution == .omarchy
          ? nil : NativeInstallerInspector.smallestImageBytes)
  }

  private func stagingEstimate(_ device: String, _ metadata: StagedInstallerArtifact) async throws
    -> UInt64
  {
    if let injectedStagingEstimate { return try await injectedStagingEstimate(device, metadata) }
    return try await NativeStubStagingEstimator(stubOverride: currentStubOverride)
      .requiredFreeBytes(deviceIdentifier: device, metadata: metadata)
  }

  private func startupCheck(_ device: String, _ metadata: StagedInstallerArtifact) throws {
    if let injectedStartupCheck { return try injectedStartupCheck(device, metadata) }
    try NativeStubStagingEstimator(stubOverride: currentStubOverride)
      .refuseUnstartableMachO(deviceIdentifier: device, metadata: metadata)
  }

  private func loadConfiguration() throws -> InstallerReleaseConfiguration {
    try Self.releaseConfiguration(for: selection)
  }

  /// How to reach the helper. Every profile names the same one, so a saved
  /// installation of a system this app no longer carries can still be looked
  /// up, finished or set aside. Never a source for a catalog or a download.
  static func helperConfiguration(
    for selection: AuroraInstallationSelection,
    resources: URL? = Bundle.main.resourceURL
  ) throws -> InstallerReleaseConfiguration {
    do {
      return try releaseConfiguration(for: selection, resources: resources)
    } catch AuroraProfileError.unavailable(let summary) {
      guard selection.distribution.descriptor?.availability == .hidden else {
        throw AuroraProfileError.unavailable(summary)
      }
      return try releaseConfiguration(for: AuroraInstallationSelection(), resources: resources)
    }
  }

  /// Every profile has its own descriptor, so its own signed catalog on each
  /// channel: `Release/Profiles/<profile>/`.
  static func releaseConfiguration(
    for selection: AuroraInstallationSelection,
    resources: URL? = Bundle.main.resourceURL
  ) throws -> InstallerReleaseConfiguration {
    guard let resources else {
      throw AuroraProfileError.unavailable(selection.summary)
    }
    let directory = resources.appendingPathComponent("Release/Profiles")
      .appendingPathComponent(selection.profileID)
    guard FileManager.default.fileExists(atPath: directory.path) else {
      throw AuroraProfileError.unavailable(selection.summary)
    }
    return try InstallerReleaseConfigurationLocator().load(from: directory)
  }

  /// Whether this app carries a verified release for every profile of
  /// `target`. Without one, preparing its installation fails before anything
  /// starts, so a live launch never offers it.
  static func carriesRelease(
    for target: DistributionDescriptor, resources: URL? = Bundle.main.resourceURL
  ) -> Bool {
    guard !target.desktops.isEmpty else { return false }
    return target.desktops.allSatisfy { desktop in
      let selection = AuroraInstallationSelection(target, desktop: desktop.desktop)
      return (try? releaseConfiguration(for: selection, resources: resources)) != nil
    }
  }

  /// The registry entries this app carries a verified release for, read
  /// once: the bundle doesn't change while the app runs.
  static let releasedTargetIDs = Set(
    DistributionRegistry.all.filter { carriesRelease(for: $0) }.map(\.targetID))

  /// The channel the window shows for this selection; `nil` when the bundle
  /// has no release descriptor for it. Every preparation resolves through the
  /// same shared decision, so the window and the download cannot disagree.
  static func releaseChannel(for selection: AuroraInstallationSelection) async -> ReleaseChannel? {
    guard let configuration = try? releaseConfiguration(for: selection) else { return nil }
    return await releaseChannel(configuration: configuration, selection: selection)
  }

  private func releaseChannel(configuration: InstallerReleaseConfiguration) async
    -> ReleaseChannel
  {
    await Self.releaseChannel(configuration: configuration, selection: selection)
  }

  /// The choice made in the Release channel menu, or this launch's default
  /// for a new installation: Beta where the profile's verified Beta catalog
  /// admits this Mac, else Edge where the profile's verified Edge catalog
  /// admits this Mac and lists it as family-qualified, else Nightly.
  private static func releaseChannel(
    configuration: InstallerReleaseConfiguration, selection: AuroraInstallationSelection
  ) async -> ReleaseChannel {
    await ReleaseChannelPreference().resolve(
      configuration: configuration, profileID: selection.profileID,
      checkEdge: edgeCheck(configuration: configuration, selection: selection),
      checkBeta: betaCheck(configuration: configuration, selection: selection))
  }

  /// The same read the channel menu's Beta entry makes, against the same
  /// rollback floor.
  private static func betaCheck(
    configuration: InstallerReleaseConfiguration, selection: AuroraInstallationSelection
  ) -> ReleaseChannelPreference.BetaCheck {
    { deviceIdentifier in
      let stateDirectory: URL
      do {
        stateDirectory = try installerWorkspace(
          buildProfile: InstallerBuildProfile.current, selection: selection
        ).state
      } catch {
        return ReleaseChannelAvailability(checkError: error)
      }
      return await availability(
        of: .rc, configuration: configuration, stateDirectory: stateDirectory,
        deviceIdentifier: deviceIdentifier)
    }
  }

  /// The same read the channel menu's Edge entry makes, against the same
  /// rollback floor.
  private static func edgeCheck(
    configuration: InstallerReleaseConfiguration, selection: AuroraInstallationSelection
  ) -> ReleaseChannelPreference.EdgeCheck {
    { deviceIdentifier in
      let stateDirectory: URL
      do {
        stateDirectory = try installerWorkspace(
          buildProfile: InstallerBuildProfile.current, selection: selection
        ).state
      } catch {
        return EdgeCatalogCheck(availability: ReleaseChannelAvailability(checkError: error))
      }
      return await edgeCatalogCheck(
        configuration: configuration, stateDirectory: stateDirectory,
        deviceIdentifier: deviceIdentifier)
    }
  }

  /// Edge's catalog read once: what it offers this Mac and whether this Mac is
  /// family-qualified.
  private static func edgeCatalogCheck(
    configuration: InstallerReleaseConfiguration, stateDirectory: URL, deviceIdentifier: String
  ) async -> EdgeCatalogCheck {
    let previouslyAccepted: AcceptedCatalogIdentity?
    do {
      previouslyAccepted = try AcceptedCatalogIdentityStore(
        directory: stateDirectory,
        channel: .edge
      ).load()
    } catch {
      return EdgeCatalogCheck(availability: ReleaseChannelAvailability(checkError: error))
    }
    return await InstallerReleaseAssetCoordinator().edgeCheck(
      configuration: configuration,
      deviceIdentifier: deviceIdentifier,
      validationTime: Date(),
      previouslyAcceptedCatalog: previouslyAccepted
    )
  }

  /// Reads one channel's signed catalog for this Mac. Rollback state that
  /// cannot be read counts as unverifiable rather than skipping the check.
  private static func availability(
    of channel: ReleaseChannel, configuration: InstallerReleaseConfiguration,
    stateDirectory: URL, deviceIdentifier: String
  ) async -> ReleaseChannelAvailability {
    let previouslyAccepted: AcceptedCatalogIdentity?
    do {
      previouslyAccepted = try AcceptedCatalogIdentityStore(
        directory: stateDirectory,
        channel: channel
      ).load()
    } catch {
      return ReleaseChannelAvailability(checkError: error)
    }
    return await InstallerReleaseAssetCoordinator().availability(
      configuration: configuration,
      channel: channel,
      deviceIdentifier: deviceIdentifier,
      validationTime: Date(),
      previouslyAcceptedCatalog: previouslyAccepted
    )
  }
  private var hostInspection: AppleSiliconHostInspection?
  private var knownInstallations = [NativeKnownInstallation]()
  private var engineInspection: ValidatedEngineTranscript?
  private var engineInspectionTranscript: Data?
  private var engineInspectionFailure: String?
  private var planReview: InstallerPlanReview?
  private var preparedPlan: PreparedInstallerPlanExecution?
  private var planApproval: CandidateBoundPlanApproval?
  private var reusableAssets: PreparedInstallerAssets?
  private var releaseConfiguration: InstallerReleaseConfiguration?
  private let buildProfile = InstallerBuildProfile.current
  private var encryptLinuxDisk = true
  private var installStatsChoice: Bool?
  private var selectedLane = ReleaseChannel.stable.rawValue
  private let prefetch: PayloadPrefetchOrchestrator
  private var plannedPayload: StagedInstallerArtifact?
  private var preparationGeneration = UUID()

  private func inspectCurrentHost() async throws -> AppleSiliconHostInspection {
    try Task.checkCancellation()
    let worker = Task.detached(priority: .userInitiated) {
      try Task.checkCancellation()
      let host = try self.inspectHost()
      try Task.checkCancellation()
      return host
    }
    let host = try await withTaskCancellationHandler(
      operation: { try await worker.value }, onCancel: { worker.cancel() })
    try Task.checkCancellation()
    return host
  }

  private func requirePreparation(_ generation: UUID) throws {
    try Task.checkCancellation()
    try lock.withLock {
      guard preparationGeneration == generation else { throw CancellationError() }
    }
  }

  func installStatsFacts() -> InstallStatsFacts? {
    let (host, release, channel) = lock.withLock {
      (hostInspection, reusableAssets?.catalogIdentity.sequence, selectedLane)
    }
    guard let host, let release, let installer = InstallerVersion.current() else { return nil }
    let system = ProcessInfo.processInfo.operatingSystemVersion
    let macOS =
      "\(system.majorVersion).\(system.minorVersion)"
      + (system.patchVersion > 0 ? ".\(system.patchVersion)" : "")
    return InstallStatsFacts(
      installer: installer.description, channel: channel, release: release,
      profile: selection.profileID, model: host.identity.model, chip: host.identity.chip,
      macOS: macOS)
  }

  func handOverInstallStatsChoice(_ shares: Bool?) {
    lock.withLock { installStatsChoice = shares }
    InstallerLog.progress(
      "Install statistics: \(shares.map { $0 ? "shared" : "not shared" } ?? "not asked here")")
  }

  func savedInstallStats() -> Data? {
    try? Self.pendingJobStore().loadInstallStats()
  }

  func saveInstallStats(_ record: Data?) {
    do {
      try Self.pendingJobStore().saveInstallStats(record)
    } catch {
      InstallerLog.progress("The install statistics record couldn’t be updated: \(error)")
    }
  }

  func sendInstallStats(_ body: Data) async {
    InstallerLog.progress("Sharing install statistics: \(String(decoding: body, as: UTF8.self))")
    let sent = await InstallStatsSender.send(body)
    InstallerLog.progress(sent ? "Install statistics sent" : "Install statistics weren’t sent")
  }

  func cancelPlanPreparation() {
    lock.withLock {
      preparationGeneration = UUID()
      planReview = nil
      preparedPlan = nil
      planApproval = nil
      releaseConfiguration = nil
    }
  }

  private func accountClient() throws -> AuthenticatedEngineXPCSubmitter {
    let configuration = try Self.helperConfiguration(for: selection)
    return try AuthenticatedEngineXPCSubmitter(
      machServiceName: configuration.helperMachServiceName,
      helperCodeSigningRequirement: configuration.helperCodeSigningRequirement)
  }

  func inspectRecoveryAccount() async throws -> RecoveryAccountReply? {
    // Registration alone does not authenticate the running service. An older
    // service may reject this app; upgrade it only after the owner authorizes.
    guard await helperProbe().isCurrent else { return nil }
    let reply: RecoveryAccountReply
    if let recoveryAccountInspector {
      reply = try await recoveryAccountInspector()
    } else {
      reply = try await accountClient().recoveryAccount(action: "inspect")
    }
    return reply.target == nil ? nil : reply
  }

  func prepareRecoveryAccount(ticket: String, username: String, password: Data) async throws
    -> RecoveryAccountReply
  {
    try await accountClient().recoveryAccount(
      action: "prepare", ticket: ticket, username: username, password: password)
  }

  func prepareRecoveryHandoff(ticket: String, choosingStartupDisk: MachineOwnerAuthorization?)
    async throws -> RecoveryAccountReply
  {
    let client = try accountClient()
    guard let choosingStartupDisk else {
      return try await client.recoveryAccount(action: "handoff", ticket: ticket)
    }
    return try await client.recoveryHandoff(
      ticket: ticket, choosingStartupDisk: choosingStartupDisk)
  }

  func finalizeRecoveryAccount(ticket: String, password: Data) async throws -> RecoveryAccountReply
  {
    try await accountClient().recoveryAccount(
      action: "finalize", ticket: ticket, password: password)
  }

  func openStartupDisk() -> Bool {
    NSWorkspace.shared.open(
      URL(fileURLWithPath: "/System/Library/PreferencePanes/StartupDisk.prefPane"))
  }

  var payloadPrefetchRequired: Bool { true }

  var payloadPrefetchState: PayloadPrefetchState {
    prefetch.currentState()
  }

  var supportsParallelPayloadDownload: Bool {
    guard let payload = lock.withLock({ plannedPayload }) else { return false }
    return VerifiedArtifactStager().requiresNetwork(for: payload.artifact)
  }
  // MARK: Fail-closed gates

  var installationBlocked: Bool {
    lock.withLock {
      guard let hostInspection else {
        return true
      }
      if case .blocked = hostInspection.eligibility {
        return true
      }
      return false
    }
  }

  var engineSupported: Bool {
    lock.withLock { engineInspection?.support == .supported }
  }

  var hasApprovedPlan: Bool {
    lock.withLock {
      preparedPlan != nil && planApproval != nil && releaseConfiguration != nil
    }
  }

  var helperStatus: HelperDisplay {
    InstallerHelperSetup.display
  }

  // MARK: Inspection

  func inspect() async throws -> HostDisplay {
    try await prefetch.waitForRetirement()
    let host = try await inspectCurrentHost()
    InstallerLog.progress(
      "This Mac: \(host.identity.model) (\(host.identity.deviceIdentifier)), "
        + "\(host.identity.chip), macOS \(host.macOSVersion); APFS container "
        + "\(host.storage.containerIdentifier) on \(host.storage.physicalStoreIdentifier), "
        + "\(InstallerLog.bytes(host.storage.containerFreeBytes)) free")
    InstallerLog.debug(
      "Power: \(host.powerSource); FileVault \(host.fileVaultEnabled ? "on" : "off"); "
        + "eligibility: \(host.eligibility)")

    var engine: ValidatedEngineTranscript?
    var transcript: Data?
    var engineFailure: String?
    var knownInstallations = [NativeKnownInstallation]()
    var diskLayout: NativeDiskLayout?
    await settleCustomStub()
    do {
      let inspection = try await inspector.inspect(host: host, metadata: nil)
      guard
        inspection.validated.deviceIdentifier == host.identity.deviceIdentifier
      else {
        engineFailure = PlainLanguage.engineIdentityMismatch
        throw InstallerAppError.hostChanged
      }
      engine = inspection.validated
      transcript = inspection.transcript
      knownInstallations = inspection.knownInstallations
      diskLayout = inspection.diskLayout
    } catch InstallerAppError.hostChanged {
      // engineFailure already set above.
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      engineFailure = PlainLanguage.diskCheckFailure(error)
    }
    if let engineFailure {
      InstallerLog.error(engineFailure)
    } else if let engine {
      InstallerLog.progress(
        "Disk check: \(engine.deviceIdentifier) is \(engine.support); "
          + "\(knownInstallations.count) known installation(s), "
          + "\(engine.inventory?.candidates.count ?? 0) place(s) Aurora could go")
    }

    lock.withLock {
      hostInspection = host
      self.knownInstallations = knownInstallations
      engineInspection = engine
      engineInspectionTranscript = transcript
      engineInspectionFailure = engineFailure
      planReview = nil
      preparedPlan = nil
      planApproval = nil
      releaseConfiguration = nil
    }
    cancelPayloadPrefetch()

    var unsupportedModel: UnsupportedModelDisplay?
    let modelRefused = engine?.support == .unsupported
    if modelRefused {
      unsupportedModel = UnsupportedModelDisplay(
        deviceIdentifier: host.identity.deviceIdentifier,
        modelIdentifier: host.identity.model,
        supportedDeviceIdentifiers: await supportedDeviceIdentifiers()
      )
    }

    let reservedBytes = knownPlanningReserveBytes()
    return display(
      host: host, engine: engine, engineFailure: engineFailure,
      unsupportedModel: unsupportedModel, knownInstallations: knownInstallations,
      diskLayout: diskLayout.flatMap {
        Self.layoutDisplay(
          $0, inventory: engine?.inventory,
          reservedBytes: reservedBytes ?? 0,
          includesDownloadReserve: reservedBytes != nil)
      },
      reservedBytes: reservedBytes ?? 0)
  }

  /// The download and temporary-file reserve from a release already read in
  /// this session, or nil before the signed catalog has been fetched.
  private func knownPlanningReserveBytes() -> UInt64? {
    guard let assets = lock.withLock({ reusableAssets }) else { return nil }
    return assets.planningReserveBytes(
      payloadBytesOnDisk: prefetch.bytesOnDisk(for: assets.payload))
  }

  /// The signed catalog's model list for the unsupported-Mac message. Any
  /// failure (offline, unsigned, rolled back) just leaves the list out.
  private func supportedDeviceIdentifiers() async -> [String]? {
    guard let configuration = try? loadConfiguration(),
      let workspace = try? installerWorkspace()
    else {
      return nil
    }
    let channel = await releaseChannel(configuration: configuration)
    // Unreadable or unsafe rollback state shows no list rather than skipping
    // the rollback check.
    let previouslyAccepted: AcceptedCatalogIdentity?
    do {
      previouslyAccepted = try AcceptedCatalogIdentityStore(
        directory: workspace.state,
        channel: channel
      ).load()
    } catch {
      return nil
    }
    return try? await InstallerReleaseAssetCoordinator().supportedDeviceIdentifiers(
      configuration: configuration,
      channel: channel,
      validationTime: Date(),
      previouslyAcceptedCatalog: previouslyAccepted
    )
  }

  func channelAvailability() async -> [ReleaseChannel: ReleaseChannelAvailability] {
    await channelReport().availability
  }

  /// Every channel's catalog, checked side by side for this Mac, each read
  /// once: Edge's read also says whether this Mac is family-qualified. A
  /// channel whose rollback state cannot be read counts as unverifiable rather
  /// than skipping the rollback check.
  func channelReport() async -> ReleaseChannelReport {
    guard let host = lock.withLock({ hostInspection }) else {
      return ReleaseChannelReport(availability: [:])
    }
    return await Self.channelReport(
      for: selection, deviceIdentifier: host.identity.deviceIdentifier, buildProfile: buildProfile)
  }

  /// The same report before any session exists, for the Release channel menu
  /// while the person is still choosing a distribution.
  static func channelReport(for selection: AuroraInstallationSelection) async
    -> ReleaseChannelReport
  {
    guard let identity = try? AppleSiliconHostInspector().inspectIdentity() else {
      return ReleaseChannelReport(availability: [:])
    }
    return await channelReport(
      for: selection, deviceIdentifier: identity.deviceIdentifier,
      buildProfile: InstallerBuildProfile.current)
  }

  private static func channelReport(
    for selection: AuroraInstallationSelection, deviceIdentifier: String,
    buildProfile: InstallerBuildProfile
  ) async -> ReleaseChannelReport {
    let everyChannelFailed = { (error: any Error) in
      ReleaseChannelReport(
        availability: Dictionary(
          uniqueKeysWithValues: ReleaseChannel.allCases.map {
            ($0, ReleaseChannelAvailability(checkError: error))
          }))
    }
    let configuration: InstallerReleaseConfiguration
    do {
      configuration = try releaseConfiguration(for: selection)
    } catch {
      return everyChannelFailed(error)
    }
    let stateDirectory: URL
    do {
      stateDirectory = try installerWorkspace(
        buildProfile: buildProfile, selection: selection
      ).state
    } catch {
      return everyChannelFailed(error)
    }
    return await withTaskGroup(
      of: (ReleaseChannel, EdgeCatalogCheck).self
    ) { group in
      for channel in ReleaseChannel.allCases {
        group.addTask {
          guard channel != .edge else {
            return (
              channel,
              await Self.edgeCatalogCheck(
                configuration: configuration, stateDirectory: stateDirectory,
                deviceIdentifier: deviceIdentifier)
            )
          }
          return (
            channel,
            EdgeCatalogCheck(
              availability: await Self.availability(
                of: channel, configuration: configuration, stateDirectory: stateDirectory,
                deviceIdentifier: deviceIdentifier))
          )
        }
      }
      var availability = [ReleaseChannel: ReleaseChannelAvailability]()
      var edgeQualifiesThisMac = false
      for await (channel, check) in group {
        availability[channel] = check.availability
        if channel == .edge { edgeQualifiesThisMac = check.qualifiesThisMac }
      }
      return ReleaseChannelReport(
        availability: availability, edgeQualifiesThisMac: edgeQualifiesThisMac)
    }
  }

  // MARK: Existing installations

  /// The installation a Reset or boot loader update acts on: the chosen one,
  /// or the only one there is.
  private func existingInstallation(sourceIdentifier: String?) -> NativeKnownInstallation? {
    let known = lock.withLock { knownInstallations }.filter { !$0.partial }
    if let sourceIdentifier { return known.first { $0.sourceIdentifier == sourceIdentifier } }
    return known.count == 1 ? known.first : nil
  }

  func existingInstallationChannel(sourceIdentifier: String?) -> ReleaseChannel? {
    guard let configuration = try? loadConfiguration() else { return nil }
    return existingInstallationChannel(
      configuration: configuration, sourceIdentifier: sourceIdentifier)
  }

  /// The channel recorded when this app installed it, else the descriptor
  /// default; a Release channel menu choice wins. Never this launch's Edge
  /// default, which is for new installations.
  private func existingInstallationChannel(
    configuration: InstallerReleaseConfiguration, sourceIdentifier: String?
  ) -> ReleaseChannel {
    var recorded: ReleaseChannel?
    if let installation = existingInstallation(sourceIdentifier: sourceIdentifier),
      let host = lock.withLock({ hostInspection })
    {
      do {
        recorded = try Self.installationChannelStore().channel(
          for: installation, storeIdentifier: host.storage.physicalStoreIdentifier)
      } catch {
        InstallerLog.error("The installation's recorded release channel couldn't be read: \(error)")
      }
    }
    return ReleaseChannelPreference().resolve(
      configuration: configuration, existingInstallationChannel: recorded)
  }

  static func installationChannelStore() throws -> InstallationChannelRecordStore {
    InstallationChannelRecordStore(directory: try pendingJobStoreDirectory())
  }

  // MARK: Plan preparation

  func preparePlan(
    auroraBytes: UInt64?,
    progress: @escaping @Sendable (AssetProgressUpdate) -> Void
  ) async throws -> PlanPreparationDisplay {
    try await preparePlan(
      auroraBytes: auroraBytes, preservingStage1: false, progress: progress)
  }

  func preparePlan(
    auroraBytes: UInt64?, target: InstallerPlanTarget,
    progress: @escaping @Sendable (AssetProgressUpdate) -> Void
  ) async throws -> PlanPreparationDisplay {
    try await preparePlan(
      auroraBytes: auroraBytes, preservingStage1: false, target: target, progress: progress)
  }

  func preparePreservedReinstallPlan(
    progress: @escaping @Sendable (AssetProgressUpdate) -> Void
  ) async throws -> PlanPreparationDisplay {
    try await preparePlan(
      auroraBytes: nil, preservingStage1: true, progress: progress)
  }

  func preparePreservedReinstallPlan(
    sourceIdentifier: String,
    progress: @escaping @Sendable (AssetProgressUpdate) -> Void
  ) async throws -> PlanPreparationDisplay {
    try await preparePlan(
      auroraBytes: nil, preservingStage1: true, preservedSource: sourceIdentifier,
      progress: progress)
  }

  private func preparePlan(
    auroraBytes: UInt64?, preservingStage1: Bool, target: InstallerPlanTarget? = nil,
    preservedSource: String? = nil,
    progress: @escaping @Sendable (AssetProgressUpdate) -> Void
  ) async throws -> PlanPreparationDisplay {
    try Task.checkCancellation()
    let (host, hasTranscript, generation) = lock.withLock {
      preparationGeneration = UUID()
      let retained = (hostInspection, engineInspectionTranscript != nil)
      planReview = nil
      preparedPlan = nil
      planApproval = nil
      releaseConfiguration = nil
      return (retained.0, retained.1, preparationGeneration)
    }

    guard let host, hasTranscript else {
      throw InstallerAppError.inspectionRequired
    }
    await settleCustomStub()
    if let stubOverrideRefusal = lock.withLock({ stubOverrideRefusal }), !preservingStage1 {
      InstallerLog.error(stubOverrideRefusal)
      throw InstallerPlanPreparationError.stubOverrideRefused(stubOverrideRefusal)
    }
    try await prefetch.waitForRetirement()
    try requirePreparation(generation)

    progress(AssetProgressUpdate(stage: .fetchingCatalog))

    let configuration = try loadConfiguration()
    let workspace = try installerWorkspace()
    // Reset and Update Boot Loader read the installation's own channel.
    let channel =
      preservingStage1
      ? existingInstallationChannel(configuration: configuration, sourceIdentifier: preservedSource)
      : await releaseChannel(configuration: configuration)
    try requirePreparation(generation)
    InstallerLog.progress(
      "Fetching the signed release catalog for \(selection.profileID) on the "
        + "\(channel.rawValue) channel")
    let catalogStore = AcceptedCatalogIdentityStore(
      directory: workspace.state,
      channel: channel
    )
    let previouslyAcceptedCatalog = try catalogStore.load()
    let validationTime = Date()

    let collector = StagingProgressCollector(publish: progress)
    let release = try await InstallerReleaseAssetCoordinator()
      .prepareRelease(
        InstallerReleasePreparationRequest(
          host: host,
          configuration: configuration,
          channel: channel,
          validationTime: validationTime,
          previouslyAcceptedCatalog: previouslyAcceptedCatalog,
          installerVersion: InstallerVersion.current(),
          stagingDirectory: workspace.staging
        ),
        progress: { event in
          collector.record(event)
        },
        previouslyPrepared: lock.withLock { reusableAssets },
        includePayload: false
      )
    try requirePreparation(generation)
    try selection.requireMatchingProfile(release.assets.installer.installationProfile)
    try lock.withLock {
      guard preparationGeneration == generation, !Task.isCancelled else {
        throw CancellationError()
      }
      reusableAssets = release.assets
      selectedLane = channel.rawValue
    }
    try catalogStore.store(release.assets.catalogIdentity)
    InstallerLog.progress(
      "Catalog verified: payload \(release.assets.payload.fileURL.lastPathComponent) "
        + "(\(InstallerLog.bytes(release.assets.payload.artifact.expectedSizeBytes)))")
    Self.discardStaleDownloads(
      in: workspace.staging, keeping: release.assets.metadata.fileURL.deletingLastPathComponent())
    // An M4-or-later Mac this release can't start is told so before anything
    // large downloads.
    try startupCheck(host.identity.deviceIdentifier, release.assets.metadata)
    // The payload is pinned by the verified catalog and does not depend on the
    // plan, so it downloads while the engine checks the Mac and the owner picks
    // a size. The session cancels it if this preparation fails.
    try beginPayloadPrefetch(release.assets.payload, generation: generation)
    try await prefetch.waitForRetirement()
    try requirePreparation(generation)

    progress(
      AssetProgressUpdate(stage: .inspectingEngine, rows: collector.rows())
    )

    // Sampled before native inspection reads free space, so a download that moves on
    // during inspection only makes the reserve more cautious.
    let payloadBytesOnDisk = prefetch.bytesOnDisk(for: release.assets.payload)
    let planningReserve = release.assets.planningReserveBytes(
      payloadBytesOnDisk: payloadBytesOnDisk)
    InstallerLog.progress("Checking this Mac with the release's installation engine")
    let freshHost = try await inspectCurrentHost()
    try requirePreparation(generation)
    guard freshHost.identity == host.identity else { throw InstallerAppError.hostChanged }
    let signedInspection = try await inspector.inspect(
      host: freshHost, metadata: release.assets.metadata)
    try requirePreparation(generation)
    guard
      signedInspection.validated.deviceIdentifier
        == host.identity.deviceIdentifier,
      signedInspection.validated.support == .supported,
      let inventory = signedInspection.validated.inventory,
      let geometry = signedInspection.displayGeometry
    else {
      throw InstallerPlanPreparationError.unsupportedDevice(
        host.identity.deviceIdentifier
      )
    }

    progress(AssetProgressUpdate(stage: .planning, rows: collector.rows()))

    let existing = Self.existingInstalls(
      in: signedInspection.validated,
      knownInstallations: signedInspection.knownInstallations)
    var recommendation: InstallerAllocationRecommendation
    if preservingStage1 {
      let sources = Set(existing.map(\.sourceIdentifier))
      // Reset acts on the one installation the person chose, never another.
      let candidates = inventory.candidates.filter {
        $0.kind == "reinstall" && sources.contains($0.sourceIdentifier)
          && (preservedSource == nil || $0.sourceIdentifier == preservedSource)
      }
      guard candidates.count == 1, let candidate = candidates.first else {
        throw InstallerPlanPreparationError.preservedReinstallUnavailable
      }
      recommendation = try InstallerAllocationRecommendation(preserved: candidate)
    } else if let target {
      // The person chose this space on the Partitions screen, next to the
      // installations already there. Only its own candidate is planned, and
      // only a macOS container may shrink.
      if case .shrink(let source) = target {
        guard
          signedInspection.diskLayout?.regions.contains(where: {
            $0.kind == .macOS && $0.identifier == source
          }) == true
        else { throw InstallerPlanPreparationError.targetUnavailable }
      }
      do {
        recommendation = try InstallerAllocationRecommendation(
          inventory: inventory,
          targetBytes: auroraBytes ?? InstallerAllocationRecommendation.balancedTargetBytes,
          reservedBytes: planningReserve, target: target,
          snapshotConstraint: { APFSSnapshotInspector().constraint(in: host.storage) })
      } catch InstallerAllocationRecommendationError.noEligibleCandidate {
        throw InstallerPlanPreparationError.targetUnavailable
      } catch let error as InstallerAllocationRecommendationError {
        let complete = await includingStaging(
          error, inventory: inventory, target: target, host: freshHost, assets: release.assets)
        try requirePreparation(generation)
        throw complete
      }
      let chosen = recommendation.candidate
      let offset =
        chosen.kind == "resize"
        ? chosen.offsetBytes + chosen.lengthBytes - recommendation.maximumBytes
        : chosen.offsetBytes
      let length = recommendation.maximumBytes
      // The widest extent the slider can reach must stay clear of every
      // installation that stays; the helper checks the approved one again.
      guard
        !signedInspection.knownInstallations.contains(where: {
          $0.overlaps(offsetBytes: offset, lengthBytes: length)
        })
      else { throw InstallerPlanPreparationError.targetUnavailable }
    } else {
      if !existing.isEmpty { return .existingInstallChoice(existing) }
      do {
        recommendation = try InstallerAllocationRecommendation(
          inventory: inventory,
          targetBytes: auroraBytes ?? InstallerAllocationRecommendation.balancedTargetBytes,
          reservedBytes: planningReserve,
          snapshotConstraint: {
            APFSSnapshotInspector().constraint(in: host.storage)
          }
        )
      } catch let error as InstallerAllocationRecommendationError {
        let complete = await includingStaging(
          error, inventory: inventory, target: nil, host: freshHost, assets: release.assets)
        try requirePreparation(generation)
        throw complete
      }
    }
    if !preservingStage1 {
      // A fresh installation caches and decodes restore files on macOS and
      // finishes its download there. Refuse now, with the numbers, a plan
      // macOS can't hold, instead of after the person approves it.
      let staging = try await stagingRequirement(
        deviceIdentifier: host.identity.deviceIdentifier, metadata: release.assets.metadata)
      try requirePreparation(generation)
      InstallerLog.debug("Staging on macOS needs \(InstallerLog.bytes(staging))")
      // Sampled just before the free space, so download progress between the
      // two can only overstate what is still to come.
      let payloadBytes = release.assets.payload.artifact.expectedSizeBytes
      let downloaded = prefetch.bytesOnDisk(for: release.assets.payload)
      recommendation = try MacOSStagingAdmission.admit(
        recommendation, macOSStoreIdentifier: freshHost.storage.physicalStoreIdentifier,
        macOSFreeBytes: macOSFreeBytes(),
        outstandingDownloadBytes: payloadBytes - min(payloadBytes, downloaded),
        stagingBytes: staging)
    }
    let candidate = recommendation.candidate
    let requestedLengthBytes = recommendation.requestedLengthBytes
    InstallerLog.progress(
      "Planning \(InstallerLog.bytes(requestedLengthBytes)) for Aurora: \(candidate.kind) of "
        + "\(candidate.sourceIdentifier) (allowed \(InstallerLog.bytes(recommendation.minimumBytes)) "
        + "to \(InstallerLog.bytes(recommendation.maximumBytes)))")
    // A snapshot that limits the shrink can grow before the resize and take
    // back part of the approved size; say so while the plan can still change.
    if candidate.kind == "resize",
      let constraint = APFSSnapshotInspector().constraint(in: host.storage)
    {
      InstallerLog.progress(
        "Planning: \(constraint == .timeMachine ? "a local Time Machine snapshot" : "an APFS snapshot") "
          + "limits how far macOS can shrink. It can grow before the resize, and removing it "
          + "makes more space available")
    }

    let developerInstallMode = preservingStage1 ? nil : DeveloperMode.shared.effectiveInstallMode
    let developerStubName = preservingStage1 ? nil : DeveloperMode.shared.effectiveStubName
    let developerStage1URL = DeveloperMode.shared.effectiveStage1Path.map {
      URL(fileURLWithPath: $0)
    }
    let developerStage2URL =
      preservingStage1
      ? nil : DeveloperMode.shared.effectiveStage2Path.map { URL(fileURLWithPath: $0) }
    let prepared = try await InstallerPlanPreparationCoordinator()
      .prepareExecution(
        InstallerPlanPreparationRequest(
          host: host,
          release: release,
          configuration: configuration,
          inspectionTranscript: signedInspection.transcript,
          candidate: candidate,
          requestedLengthBytes: requestedLengthBytes,
          validationTime: validationTime,
          previouslyAcceptedCatalog: previouslyAcceptedCatalog,
          stubOverride: preservingStage1 ? nil : currentStubOverride,
          developerInstallMode: developerInstallMode,
          developerStubName: developerStubName,
          developerStage1URL: developerStage1URL,
          developerStage2URL: developerStage2URL
        )
      )
    let stubWarning =
      preservingStage1
      ? nil
      : stubOverrideWarning(
        deviceIdentifier: host.identity.deviceIdentifier, metadata: release.assets.metadata)

    try lock.withLock {
      guard preparationGeneration == generation, !Task.isCancelled else {
        throw CancellationError()
      }
      preparedPlan = prepared
      planReview = prepared.review
      releaseConfiguration = configuration
    }

    var display = Self.planDisplay(
      review: prepared.review, host: freshHost, recommendation: recommendation,
      reservedBytes: planningReserve,
      geometry: geometry,
      sourceName: signedInspection.diskLayout?.regions.first {
        $0.identifier == prepared.review.plan.sourceIdentifier && $0.kind != .free
      }?.name,
      release:
        "\(PlainLanguage.badge(for: channel)) · \(release.assets.payload.fileURL.lastPathComponent)"
    )
    display.stubOverrideNote = stubWarning
    display.permitsHostProxy = developerInstallMode?.permitsHostProxy ?? false
    return .plan(display)
  }

  /// The override's one warning line, when it picks another entry than the
  /// default would; logged once per session. The default may not fit this
  /// Mac at all, which the line then says.
  private func stubOverrideWarning(deviceIdentifier: String, metadata: StagedInstallerArtifact)
    -> String?
  {
    guard let stubOverride = currentStubOverride else { return nil }
    let standard = NativeStubOverride.defaultChoice(
      deviceIdentifier: deviceIdentifier, metadata: metadata)
    guard standard != stubOverride else { return nil }
    let cautions = NativeStubOverride.cautions(
      for: stubOverride, deviceIdentifier: deviceIdentifier, metadata: metadata)
    let warning =
      NativeStubOverride.warning(
        chosen: stubOverride, default: standard,
        qualified: NativeStubOverride.isListedForThisBoard(
          stubOverride, deviceIdentifier: deviceIdentifier))
      + cautions.map { "; " + $0 }.joined()
    let first = lock.withLock {
      defer { loggedStubOverrideWarning = warning }
      return loggedStubOverrideWarning != warning
    }
    if first { InstallerLog.progress(warning) }
    return warning
  }

  /// A macOS too full to shrink is told everything to free at once. When the
  /// staging estimate isn't available, the refusal stays as it was.
  private func includingStaging(
    _ error: InstallerAllocationRecommendationError, inventory: ValidatedEngineInventory,
    target: InstallerPlanTarget?, host: AppleSiliconHostInspection, assets: PreparedInstallerAssets
  ) async -> InstallerAllocationRecommendationError {
    guard case .insufficientSpace = error,
      let staging = try? await stagingRequirement(
        deviceIdentifier: host.identity.deviceIdentifier, metadata: assets.metadata),
      let free = try? macOSFreeBytes()
    else { return error }
    let payloadBytes = assets.payload.artifact.expectedSizeBytes
    return MacOSStagingAdmission.includingStaging(
      error, inventory: inventory, target: target,
      macOSStoreIdentifier: host.storage.physicalStoreIdentifier, macOSFreeBytes: free,
      outstandingDownloadBytes: payloadBytes
        - min(payloadBytes, prefetch.bytesOnDisk(for: assets.payload)),
      stagingBytes: staging)
  }

  private func stagingRequirement(
    deviceIdentifier: String, metadata: StagedInstallerArtifact
  ) async throws -> UInt64 {
    let key = deviceIdentifier + "|" + metadata.artifact.expectedDigest
    if let known = lock.withLock({ stagingRequirements[key] }) { return known }
    let bytes = try await stagingEstimate(deviceIdentifier, metadata)
    lock.withLock { stagingRequirements[key] = bytes }
    return bytes
  }

  // MARK: Approval

  /// The confirmation is rebuilt field by field from the retained review — the
  /// same values the Exact plan panel rendered — and `approve(confirming:)`
  /// re-checks every one of them.
  func approve() throws {
    let review = lock.withLock { planReview }

    guard let review else {
      throw InstallerAppError.approvalUnavailable
    }
    let confirmation = InstallerOwnerPlanConfirmation(
      bindingDigest: review.identity.bindingDigest,
      planDigest: review.plan.planDigest,
      deviceIdentifier: review.plan.deviceIdentifier,
      storeIdentifier: review.plan.storeIdentifier,
      sourceIdentifier: review.plan.sourceIdentifier,
      offsetBytes: review.plan.offsetBytes,
      lengthBytes: review.plan.lengthBytes,
      requiredHumanSteps: review.plan.requiredHumanSteps
    )
    do {
      let approval = try review.approve(confirming: confirmation)
      lock.withLock { planApproval = approval }
    } catch {
      lock.withLock { planApproval = nil }
      throw error
    }
  }

  func discardApproval() {
    lock.withLock { planApproval = nil }
  }

  // MARK: Helper

  func refreshHelperStatus() -> HelperDisplay {
    helperStatus
  }

  func probeHelperStatus() async -> HelperDisplay {
    await helperProbe()
  }

  func ensureHelper(
    _ authorization: MachineOwnerAuthorization, reenablingSwitchedOff: Bool
  ) async throws {
    InstallerLog.progress(
      "Making the installation service ready (now \(helperStatus.status))"
        + (reenablingSwitchedOff ? "; turning it back on in Login Items" : ""))
    let failure: (any Error) -> String? = { "The installation service isn’t ready: \($0)" }
    try await InstallerLog.redacting(authorization, failure: failure) {
      try await InstallerHelperSetup.ensure(
        authorization, reenablingSwitchedOff: reenablingSwitchedOff)
    }
    InstallerLog.progress("The installation service is ready")
  }

  // MARK: Shutdown

  /// The graceful route: the same Apple Event the Apple menu sends. Apps with
  /// unsaved work can still object, and nothing here needs the privileged
  /// helper.
  func requestShutdown() -> Bool {
    let target = NSAppleEventDescriptor(
      bundleIdentifier: "com.apple.loginwindow"
    )
    let event = NSAppleEventDescriptor(
      eventClass: AEEventClass(kCoreEventClass),
      eventID: AEEventID(kAEShutDown),
      targetDescriptor: target,
      returnID: AEReturnID(kAutoGenerateReturnID),
      transactionID: AETransactionID(kAnyTransactionID)
    )
    do {
      _ = try event.sendEvent(options: [.noReply], timeout: 3)
      InstallerLog.progress("Asked macOS to shut down")
      return true
    } catch {
      InstallerLog.error("macOS didn’t accept the shutdown request: \(error)")
      return false
    }
  }

  func requestRestart() -> Bool {
    let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.loginwindow")
    let event = NSAppleEventDescriptor(
      eventClass: AEEventClass(kCoreEventClass),
      eventID: AEEventID(kAERestart),
      targetDescriptor: target,
      returnID: AEReturnID(kAutoGenerateReturnID),
      transactionID: AETransactionID(kAnyTransactionID)
    )
    do {
      _ = try event.sendEvent(options: [.noReply], timeout: 3)
      return true
    } catch {
      return false
    }
  }

  func setEncryptLinuxDisk(_ encrypt: Bool) {
    lock.withLock { encryptLinuxDisk = buildProfile.allowsEncryption ? encrypt : false }
  }

  func cancelPayloadPrefetch() {
    let payload = lock.withLock {
      defer { plannedPayload = nil }
      return plannedPayload
    }
    // A download still running is stopped because the choices it served
    // changed (a different release channel or distribution, or the Mac was
    // inspected again): say so once, as information, before the transfer
    // reports that it was cancelled.
    switch prefetch.currentState() {
    case .downloading, .paused, .waitingForNetwork, .verifying:
      if let payload {
        InstallerLog.progress(
          "Download of \(payload.artifact.fileName) cancelled: the installation choices changed",
          source: "download")
      }
    default: break
    }
    prefetch.cancel()
  }

  func cancelPayloadPrefetchOnQuit() {
    cancelPlanPreparation()
    lock.withLock { plannedPayload = nil }
    prefetch.cancelAndDrainForQuit()
  }

  func restartPayloadPrefetch() {
    guard let payload = lock.withLock({ plannedPayload }) else { return }
    // A failed or cancelled download of the same digest starts afresh; a
    // running one is left alone.
    prefetch.begin(payload: payload)
  }

  func approveMeteredPayloadPrefetch() {
    prefetch.approveMeteredDownload()
  }

  func prefetchPayload(
    progress: @escaping @Sendable (PayloadPrefetchState) -> Void
  ) async throws {
    try await prefetch.waitUntilVerified(progress: progress)
  }

  func waitUntilPayloadVerified() async throws {
    try await prefetch.waitUntilVerified(progress: { _ in })
  }

  private func beginPayloadPrefetch(_ payload: StagedInstallerArtifact, generation: UUID) throws {
    try lock.withLock {
      guard preparationGeneration == generation, !Task.isCancelled else {
        throw CancellationError()
      }
      plannedPayload = payload
      prefetch.begin(payload: payload)
    }
  }

  // MARK: Execution

  static func pendingJobStore() throws -> PendingInstallerJobStore {
    PendingInstallerJobStore(directory: try pendingJobStoreDirectory())
  }

  /// This build profile's private Application Support folder.
  private static func pendingJobStoreDirectory() throws -> URL {
    guard
      let support = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask
      ).first
    else { throw InstallerAppError.workspaceUnavailable }
    let base = support.appendingPathComponent(
      InstallerBuildProfile.current.workspaceName, isDirectory: true)
    if !FileManager.default.fileExists(atPath: base.path) {
      try FileManager.default.createDirectory(
        at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    return base
  }

  func hasPendingInstallation() throws -> Bool {
    try Self.pendingJobStore().load() != nil
  }

  func resumeInstallation(journal: @escaping @Sendable (Data) -> Void) async throws
    -> InstallerRestorationResult
  {
    try await resumeInstallation(journal: journal, preparation: { _ in }, startedAt: { _ in })
  }

  func resumeInstallation(
    journal: @escaping @Sendable (Data) -> Void,
    preparation: @escaping @Sendable (String) -> Void,
    startedAt: @escaping @Sendable (Date) -> Void
  ) async throws -> InstallerRestorationResult {
    try await resumeInstallation(
      journal: journal, preparation: preparation, startedAt: startedAt, statusDetail: { _ in })
  }

  func resumeInstallation(
    journal: @escaping @Sendable (Data) -> Void,
    preparation: @escaping @Sendable (String) -> Void,
    startedAt: @escaping @Sendable (Date) -> Void,
    statusDetail: @escaping @Sendable (String?) -> Void
  ) async throws -> InstallerRestorationResult {
    let activity = InstallerActivityToken(reason: "Installing Aurora")
    defer { activity.end() }
    let store = try Self.pendingJobStore()
    guard let hint = try store.load(), hint.ticket.selection == selection else {
      throw InstallerJobError.identityMismatch
    }
    let configuration = try Self.helperConfiguration(for: selection)
    let client = try AuthenticatedEngineXPCSubmitter(
      machServiceName: configuration.helperMachServiceName,
      helperCodeSigningRequirement: configuration.helperCodeSigningRequirement,
      journalProgress: journal)
    // A helper the installer package just replaced may still be starting.
    try await client.waitForHelper()
    // Observing is read-only, so a job an earlier build of this installer
    // started can be looked up as it is. Continuing it waits for the
    // machine-owner password; see retryPendingRecovery.
    let snapshot = try await InstallerJobObservation.observingStatusDetail(statusDetail) {
      try await client.observeJob(
        hint, otherBuild: true, preparation: preparation, startedAt: startedAt)
    }
    if snapshot.recoveryRetryAvailable {
      _ = try requireMatchingJobDevice(snapshot)
      if let failure = snapshot.recoveryRetryFailure {
        return .requiresRecoveryRetry(failure)
      }
      return .requiresRecoveryAuthorization
    }
    if let failure = snapshot.initialFailureWithoutDiskChanges {
      try store.clear(ifMatching: hint)
      return .failedBeforeDiskChanges(failure)
    }
    let bytes: Data
    let handoff: InstallConfHandoff
    do { (bytes, handoff) = try snapshot.requireResult() } catch let error
      as EngineXPCSubmissionError where error == .machineOwnerCredentialsRejected
    {
      guard snapshot.recoveryAttempt == nil else { throw InstallerJobError.interrupted }
      try store.clear()
      throw error
    }
    let completion = try completionFromJob(snapshot, bytes: bytes, handoff: handoff)
    try store.clear()
    return .completed(completion)
  }

  func pendingInstallationOptions() async -> InstallerPendingOptions {
    guard let store = try? Self.pendingJobStore(), let hint = try? store.load(),
      hint.ticket.selection == selection,
      let configuration = try? Self.helperConfiguration(for: selection),
      let client = try? AuthenticatedEngineXPCSubmitter(
        machServiceName: configuration.helperMachServiceName,
        helperCodeSigningRequirement: configuration.helperCodeSigningRequirement)
    else { return InstallerPendingOptions() }
    do {
      try await client.waitForHelper(attempts: 10)
    } catch {
      // The helper isn't running (for example after a reboot), so it hasn't
      // answered about the saved job; never treat that as a missing job.
      return InstallerPendingOptions()
    }
    do {
      let snapshot = try await client.jobStatus(hint, otherBuild: true)
      let retryAvailable =
        snapshot.recoveryRetryAvailable && (try? requireMatchingJobDevice(snapshot)) != nil
      return InstallerPendingOptions(
        retry: retryAvailable, startOver: snapshot.startOverAvailable == true,
        unfinishedSpace: snapshot.unfinishedInstallationSpace)
    } catch let error as InstallerJobError where error == .unavailable {
      // The helper answered and keeps no record of this job: only the hint is left.
      return InstallerPendingOptions(startOver: true)
    } catch {
      return InstallerPendingOptions()
    }
  }

  func startOverPendingInstallation() async throws {
    let store = try Self.pendingJobStore()
    guard let hint = try store.load(), hint.ticket.selection == selection else {
      throw InstallerJobError.identityMismatch
    }
    let configuration = try Self.helperConfiguration(for: selection)
    let client = try AuthenticatedEngineXPCSubmitter(
      machServiceName: configuration.helperMachServiceName,
      helperCodeSigningRequirement: configuration.helperCodeSigningRequirement)
    // The helper decides whether the job may be set aside, whichever build
    // of this installer started it, and the hint is then cleared.
    try await client.abandonJob(hint, store: store, otherBuild: true)
  }

  private func requireMatchingJobDevice(_ snapshot: InstallerJobSnapshot) throws
    -> InstallerJobPlanIdentity
  {
    let host = try AppleSiliconHostInspector().inspect()
    guard let identity = snapshot.plan,
      identity.deviceIdentifier == host.identity.deviceIdentifier
    else { throw InstallerJobError.identityMismatch }
    lock.withLock { hostInspection = host }
    return identity
  }

  private func completionFromJob(
    _ snapshot: InstallerJobSnapshot, bytes: Data, handoff: InstallConfHandoff
  ) throws -> CompletionDisplay {
    let identity = try requireMatchingJobDevice(snapshot)
    let transcript = try AppleInstallerTrustCore().validateEngineTranscript(bytes)
    let progress = try InstallerExecutionProgress(observing: identity, transcript: transcript)
    return Self.completionDisplay(
      progress, installConf: handoff, warnings: snapshot.warnings ?? [])
  }

  private func retryPendingRecovery(
    authorization: MachineOwnerAuthorization, journal: @escaping @Sendable (Data) -> Void
  ) async throws -> CompletionDisplay {
    let store = try Self.pendingJobStore()
    guard let hint = try store.load(), hint.ticket.selection == selection else {
      throw InstallerJobError.identityMismatch
    }
    let configuration = try Self.helperConfiguration(for: selection)
    let client = try AuthenticatedEngineXPCSubmitter(
      machServiceName: configuration.helperMachServiceName,
      helperCodeSigningRequirement: configuration.helperCodeSigningRequirement,
      journalProgress: journal)
    // The machine-owner password was checked before this point, and the
    // helper checks it again. A job an earlier build of this installer
    // started is then bound to this build's helper, which installing the
    // newer build put in place.
    let snapshot = try await InstallerLog.redacting(authorization) {
      try await client.retryRecoveryJob(
        hint, store: store, authorization: authorization, adoptingOtherBuild: true)
    }
    let (bytes, handoff) = try snapshot.requireResult()
    let completion = try completionFromJob(snapshot, bytes: bytes, handoff: handoff)
    try store.clear()
    discardDownloadsIfFinished(completion.nextAction)
    return completion
  }

  func execute(
    operation: InstallOperationKind,
    authorization: MachineOwnerAuthorization,
    encryptLinuxDisk: Bool,
    journal: @escaping @Sendable (Data) -> Void
  ) async throws -> CompletionDisplay {
    try await execute(
      operation: operation, authorization: authorization, encryptLinuxDisk: encryptLinuxDisk,
      journal: journal, preparation: { _ in }, statusDetail: { _ in })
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
    journal: @escaping @Sendable (Data) -> Void,
    preparation: @escaping @Sendable (String) -> Void,
    statusDetail: @escaping @Sendable (String?) -> Void
  ) async throws -> CompletionDisplay {
    try await execute(
      operation: operation, authorization: authorization, encryptLinuxDisk: encryptLinuxDisk,
      bootMode: .dualBoot, journal: journal, preparation: preparation, statusDetail: statusDetail)
  }

  func execute(
    operation: InstallOperationKind,
    authorization: MachineOwnerAuthorization,
    encryptLinuxDisk: Bool,
    bootMode: BootMode,
    journal: @escaping @Sendable (Data) -> Void,
    preparation: @escaping @Sendable (String) -> Void,
    statusDetail: @escaping @Sendable (String?) -> Void
  ) async throws -> CompletionDisplay {
    let activity = InstallerActivityToken(reason: "Installing Aurora")
    defer { activity.end() }
    if operation == .retryRecoveryAuthorization {
      return try await InstallerJobObservation.observingStatusDetail(statusDetail) {
        try await retryPendingRecovery(authorization: authorization, journal: journal)
      }
    }
    if operation == .updateBootLoader {
      return try await updateBootLoader(authorization: authorization)
    }
    if operation == .startHelperToResume {
      throw InstallerAppError.approvalUnavailable
    }
    guard buildProfile.allowsEncryption || !encryptLinuxDisk else {
      throw NSError(
        domain: "AuroraPrivateTest", code: 1,
        userInfo: [
          NSLocalizedDescriptionKey: "This private M3 test supports plain installation only."
        ]
      )
    }
    let executionStarted = ProcessInfo.processInfo.systemUptime
    let (prepared, approval, configuration, host) = lock.withLock {
      (preparedPlan, planApproval, releaseConfiguration, hostInspection)
    }

    guard let prepared, let approval, let configuration, let host else {
      throw InstallerAppError.approvalUnavailable
    }

    // Re-inspection identity match: the Mac that is about to be written to
    // must still be the Mac the plan was bound to.
    let currentHost = try AppleSiliconHostInspector().inspect()
    guard
      currentHost.identity.deviceIdentifier == host.identity.deviceIdentifier
    else {
      throw InstallerAppError.hostChanged
    }

    let workspace = try installerWorkspace()
    let (lane, sharesStats) = lock.withLock { (selectedLane, installStatsChoice) }
    let (keyboard, keymap) = await MainActor.run {
      (currentKeyboardLayout(), currentKeyboardKeymap())
    }
    let conf: InstallConf
    do {
      conf = try InstallConf(
        encrypt: encryptLinuxDisk, lane: lane, keyboard: keyboard, keymap: keymap,
        bootMode: bootMode, sharesStats: sharesStats)
    } catch InstallConfError.documentTooLarge {
      conf = try InstallConf(
        encrypt: encryptLinuxDisk, lane: lane, keyboard: keyboard,
        bootMode: bootMode, sharesStats: sharesStats)
    }
    let pendingStore = try Self.pendingJobStore()
    let jobContext = InstallerJobExecutionContext(
      bindingDigest: prepared.review.identity.bindingDigest, selection: selection,
      store: pendingStore, installConf: conf, preparation: preparation)
    let coordinator = InstallerExecutionCoordinator()
    let progress: InstallerExecutionProgress
    InstallerLog.progress(
      "Handing the approved plan \(prepared.review.identity.bindingDigest.prefix(12)) to the "
        + "installation service (\(operation))")
    // Nothing logged while the password is in hand can carry it, the
    // failure line included. An engine failure is logged by the helper.
    let failure: (any Error) -> String? = { error in
      if case .engineFailed = error as? EngineXPCSubmissionError { return nil }
      return "The installation service reported: \(error)"
    }
    let deferredStagingDirectory: URL?
    if operation == .install,
      ["free", "resize"].contains(prepared.review.plan.candidateKind),
      VerifiedArtifactStager().requiresNetwork(for: prepared.review.assets.payload.artifact)
    {
      deferredStagingDirectory = await prefetch.pauseForHelperHandoff(
        for: prepared.review.assets.payload)
    } else {
      deferredStagingDirectory = nil
    }
    do {
      progress = try await InstallerJobObservation.observingStatusDetail(statusDetail) {
        try await InstallerLog.redacting(authorization, failure: failure) {
          switch operation {
          case .install:
            let prefetchedRecovery =
              prepared.stubOverride == nil && prepared.review.plan.candidateKind != "reinstall"
              ? StubPrefetchOrchestrator.shared.readyRecoveryForHost(
                deviceIdentifier: host.identity.deviceIdentifier,
                metadata: prepared.review.assets.metadata)?.fileURL
              : nil
            if prefetchedRecovery == nil {
              await StubPrefetchOrchestrator.shared.pauseForInstall()
            }
            return try await coordinator.execute(
              prepared,
              approval: approval,
              configuration: configuration,
              handoffDirectory: workspace.handoff,
              machineOwnerAuthorization: authorization,
              journalProgress: journal,
              jobContext: jobContext,
              stubRecoveryPrefetchURL: prefetchedRecovery,
              deferredPayloadStagingDirectory: deferredStagingDirectory
            )
          case .updateBootLoader, .startHelperToResume:
            throw InstallerAppError.approvalUnavailable
          case .retryRecoveryAuthorization:
            return try await coordinator.retryRecoveryAuthorization(
              prepared,
              approval: approval,
              configuration: configuration,
              handoffDirectory: workspace.handoff,
              machineOwnerAuthorization: authorization,
              journalProgress: journal,
              jobContext: jobContext
            )
          }
        }
      }
    } catch let EngineXPCSubmissionError.engineFailed(notice) {
      EngineFailureUserLog.write(notice, operation: String(describing: operation))
      throw EngineXPCSubmissionError.engineFailed(notice)
    } catch EngineXPCSubmissionError.machineOwnerCredentialsRejected {
      if deferredStagingDirectory != nil {
        prefetch.begin(payload: prepared.review.assets.payload)
      }
      throw EngineXPCSubmissionError.machineOwnerCredentialsRejected
    }
    InstallerLog.progress("The installation service finished: next \(progress.nextAction)")
    if operation == .install, let installed = ReleaseChannel(rawValue: lane) {
      // A later Reset or boot loader update of it reads this channel.
      do {
        try Self.installationChannelStore().record(
          installed, storeIdentifier: host.storage.physicalStoreIdentifier,
          offsetBytes: prepared.review.plan.offsetBytes,
          lengthBytes: prepared.review.plan.lengthBytes)
      } catch {
        InstallerLog.error("The installation's release channel couldn't be recorded: \(error)")
      }
    }
    let installConf = jobContext.installConfHandoff ?? .notRecorded
    let handoffOperation: EngineHandoffOperation =
      operation == .retryRecoveryAuthorization ? .retryRecoveryAuthorization : .install
    if InstallConfRecordPolicy.shouldRecord(
      operation: handoffOperation, nextAction: progress.nextAction)
    {
      if operation == .install {
        InstallationTimingHistory.recordCompleted(
          seconds: ProcessInfo.processInfo.systemUptime - executionStarted)
      }
    }
    try pendingStore.clear()
    discardDownloadsIfFinished(progress.nextAction)
    return Self.completionDisplay(
      progress, installConf: installConf, warnings: jobContext.warnings)
  }

  /// Stages the approved Reset plan's Stage 1 for its installation. The helper
  /// checks everything again; Recovery enrolls it after the owner's password.
  private func updateBootLoader(authorization: MachineOwnerAuthorization) async throws
    -> CompletionDisplay
  {
    let (prepared, approval, configuration, host) = lock.withLock {
      (preparedPlan, planApproval, releaseConfiguration, hostInspection)
    }
    guard let prepared, let approval, let configuration, let host,
      prepared.review.plan.candidateKind == "reinstall"
    else { throw InstallerAppError.approvalUnavailable }
    let currentHost = try AppleSiliconHostInspector().inspect()
    guard currentHost.identity.deviceIdentifier == host.identity.deviceIdentifier else {
      throw InstallerAppError.hostChanged
    }
    let workspace = try installerWorkspace()
    InstallerLog.progress(
      "Handing the approved plan \(prepared.review.identity.bindingDigest.prefix(12)) to the "
        + "installation service to update the boot loader")
    let failure: (any Error) -> String? = { error in
      if case .engineFailed = error as? EngineXPCSubmissionError { return nil }
      return "The installation service reported: \(error)"
    }
    let progress: InstallerExecutionProgress
    do {
      progress = try await InstallerLog.redacting(authorization, failure: failure) {
        try await InstallerExecutionCoordinator().updateStage1(
          prepared, approval: approval, configuration: configuration,
          handoffDirectory: workspace.handoff, machineOwnerAuthorization: authorization)
      }
    } catch let EngineXPCSubmissionError.engineFailed(notice) {
      EngineFailureUserLog.write(notice, operation: "update-stage1")
      throw EngineXPCSubmissionError.engineFailed(notice)
    }
    // The download is kept: resetting the installation next can use it.
    InstallerLog.progress("The boot loader update finished: next \(progress.nextAction)")
    return Self.bootLoaderCompletionDisplay(progress)
  }

  static func bootLoaderCompletionDisplay(_ progress: InstallerExecutionProgress)
    -> CompletionDisplay
  {
    guard progress.nextAction == .enterRecovery else {
      // Nothing was staged: this installation already has this boot loader.
      return CompletionDisplay(
        nextAction: .continueInstallation, headline: PlainLanguage.bootLoaderUpToDateHeadline,
        subheadline: PlainLanguage.bootLoaderUpToDateMessage, verified: [], handoff: nil)
    }
    return CompletionDisplay(
      nextAction: .enterRecovery, headline: PlainLanguage.bootLoaderUpdateHeadline,
      subheadline: PlainLanguage.bootLoaderShutdownBody, verified: [],
      handoff: HandoffDisplay(
        headline: PlainLanguage.bootLoaderUpdateHeadline,
        steps: PlainLanguage.bootLoaderUpdateRecoverySteps()))
  }

  // MARK: Downloads

  /// Once the macOS part of an installation is done, Recovery reads its payload
  /// from the installation's own volume (AuraPayloads), so no downloaded image
  /// is needed. Keeping them took several GB from every later installation.
  private func discardDownloadsIfFinished(_ next: InstallerNextAction) {
    guard Self.finishedOnMac(next),
      let support = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask
      ).first
    else { return }
    lock.withLock { reusableAssets = nil }
    StubPrefetchOrchestrator.shared.cancelAndDiscard()
    Self.discardDownloads(
      productBase: support.appendingPathComponent(buildProfile.workspaceName, isDirectory: true))
  }

  static func finishedOnMac(_ next: InstallerNextAction) -> Bool {
    [.enterRecovery, .attachInstallationMedia, .verifyInstalledSystem].contains(next)
  }

  /// Removes every system's downloaded releases. A later installation downloads
  /// and verifies its image again.
  static func discardDownloads(productBase: URL) {
    let fm = FileManager.default
    guard
      let profiles = try? fm.contentsOfDirectory(at: productBase, includingPropertiesForKeys: nil)
    else { return }
    for profile in profiles {
      discardStaleDownloads(
        in: profile.appendingPathComponent("staging", isDirectory: true), keeping: nil)
    }
  }

  /// Removes a system's downloaded releases other than the one being prepared:
  /// an earlier build's or channel's image only takes space Linux could have.
  static func discardStaleDownloads(in staging: URL, keeping current: URL?) {
    let fm = FileManager.default
    let kept = current?.standardizedFileURL.path
    guard let entries = try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
    else { return }
    for entry in entries where entry.standardizedFileURL.path != kept {
      try? fm.removeItem(at: entry)
    }
  }

  // MARK: Display mapping

  private func display(
    host: AppleSiliconHostInspection,
    engine: ValidatedEngineTranscript?,
    engineFailure: String?,
    unsupportedModel: UnsupportedModelDisplay?,
    knownInstallations: [NativeKnownInstallation],
    diskLayout: DiskLayoutDisplay?,
    reservedBytes: UInt64 = 0
  ) -> HostDisplay {
    let blocked: Bool
    if case .blocked = host.eligibility {
      blocked = true
    } else {
      blocked = false
    }

    let existing = Self.existingInstalls(in: engine, knownInstallations: knownInstallations)
    let space =
      existing.isEmpty
      ? Self.spaceCheck(engine: engine, host: host, reservedBytes: reservedBytes) : nil
    let chipAndFreeSpace =
      "\(host.identity.chip) · \(PlainLanguage.bytes(host.storage.containerFreeBytes)) free"
    var chipAndSpace = chipAndFreeSpace
    if case .fits(let maximumBytes) = space {
      chipAndSpace += " · up to \(PlainLanguage.bytes(maximumBytes)) for Aurora"
    }

    return HostDisplay(
      chipAndSpace: chipAndSpace,
      chipAndFreeSpace: chipAndFreeSpace,
      supported: !blocked && engine?.support == .supported,
      blockingReason: blockingReason(host: host, engineFailure: engineFailure),
      existingInstalls: existing,
      spaceShortfall: space?.shortfall,
      unsupportedModel: unsupportedModel,
      powerButtonGuide: MacPowerButtonGuide(
        deviceIdentifier: host.identity.deviceIdentifier, modelIdentifier: host.identity.model),
      diskLayout: engine?.support == .supported ? diskLayout : nil
    )
  }

  /// The Partitions screen from the disk layout and the bundled engine's
  /// inventory: which free extents and containers it admits, and which
  /// installations it can reset in place.
  static func layoutDisplay(
    _ layout: NativeDiskLayout, inventory: ValidatedEngineInventory?,
    reservedBytes: UInt64 = 0,
    includesDownloadReserve: Bool = false
  ) -> DiskLayoutDisplay? {
    guard let inventory else { return nil }
    var shrinkable = [String: UInt64]()
    for candidate in inventory.candidates where candidate.kind == "resize" {
      if let recommendation = try? InstallerAllocationRecommendation(
        inventory: inventory,
        reservedBytes: reservedBytes,
        target: .shrink(sourceIdentifier: candidate.sourceIdentifier)
      ) {
        shrinkable[candidate.sourceIdentifier] = recommendation.maximumBytes
      }
    }
    return DiskLayoutDisplay(
      layout: layout,
      freeSpaceOffsets: Set(inventory.candidates.filter { $0.kind == "free" }.map(\.offsetBytes)),
      shrinkableBytes: shrinkable,
      resettableSources: Set(
        inventory.candidates.filter { $0.kind == "reinstall" }.map(\.sourceIdentifier)),
      includesDownloadReserve: includesDownloadReserve,
      icon: { region in
        region.systemVolumeUUID.flatMap(VolumeIconLocator.iconFile(forVolumeUUID:))
          .map { .volumeIcon($0) } ?? (region.kind == .linux ? .linuxDrive : .internalDrive)
      })
  }

  private enum SpaceCheck {
    case fits(maximumBytes: UInt64)
    case shortfall(InstallerAllocationRecommendationError)

    var shortfall: InstallerAllocationRecommendationError? {
      if case .shortfall(let error) = self { error } else { nil }
    }
  }

  /// Runs the allocation recommendation on the native inspection's inventory, so
  /// a disk that cannot hold Aurora is reported before the catalog is fetched
  /// or the release downloaded. The handoff reserve is not known yet, so this
  /// can only be more generous than the check after the download.
  private static func spaceCheck(
    engine: ValidatedEngineTranscript?,
    host: AppleSiliconHostInspection,
    reservedBytes: UInt64 = 0
  ) -> SpaceCheck? {
    guard engine?.support == .supported, let inventory = engine?.inventory else {
      return nil
    }
    do {
      let recommendation = try InstallerAllocationRecommendation(
        inventory: inventory,
        reservedBytes: reservedBytes,
        snapshotConstraint: { APFSSnapshotInspector().constraint(in: host.storage) }
      )
      return .fits(maximumBytes: recommendation.maximumBytes)
    } catch let error as InstallerAllocationRecommendationError {
      return .shortfall(error)
    } catch {
      return nil
    }
  }

  /// The native report is independent of the selected profile and minimum
  /// image size. Keep legacy candidates too, without changing their contract.
  static func existingInstalls(
    in engine: ValidatedEngineTranscript?,
    knownInstallations: [NativeKnownInstallation] = []
  ) -> [ExistingInstallDisplay] {
    var result = (engine?.inventory?.candidates ?? [])
      .filter { $0.kind == "replace" }
      .map { existing in
        ExistingInstallDisplay(
          sourceIdentifier: existing.sourceIdentifier,
          sizeDescription: PlainLanguage.bytes(existing.lengthBytes)
        )
      }
    var sources = Set(result.map(\.sourceIdentifier))
    for known in knownInstallations where sources.insert(known.sourceIdentifier).inserted {
      result.append(
        ExistingInstallDisplay(
          sourceIdentifier: known.sourceIdentifier,
          sizeDescription: PlainLanguage.bytes(known.lengthBytes), partial: known.partial))
    }
    return result
  }

  private func blockingReason(
    host: AppleSiliconHostInspection,
    engineFailure: String?
  ) -> String? {
    if case .blocked(let reason) = host.eligibility {
      return reason
    }
    return engineFailure
  }

  static func planDisplay(
    review: InstallerPlanReview,
    host: AppleSiliconHostInspection,
    recommendation: InstallerAllocationRecommendation,
    reservedBytes: UInt64 = 0,
    geometry: NativeDiskDisplayGeometry? = nil,
    sourceName explicitSourceName: String? = nil,
    release: String
  ) -> PlanDisplay {
    let length = review.plan.lengthBytes
    let total =
      geometry?.diskTotalBytes
      ?? (review.plan.candidateKind == "free"
        ? host.storage.containerSizeBytes + recommendation.candidate.lengthBytes
        : max(host.storage.containerSizeBytes, length))
    let source: PlanAllocationSource
    switch review.plan.candidateKind {
    case "reinstall": source = .preservedInstall
    case "free": source = .freeExtent
    default:
      let sourceStore = geometry?.macOSStoreIdentifier ?? host.storage.physicalStoreIdentifier
      if review.plan.sourceIdentifier == sourceStore {
        source = .macOSResize
      } else {
        source = .otherContainerResize
      }
    }
    let otherAllocated = geometry?.otherAllocatedBytes ?? 0
    let otherAfter: UInt64
    if source == .preservedInstall {
      otherAfter = otherAllocated - min(otherAllocated, length)
    } else {
      otherAfter = otherAllocated
    }
    let sourceName = (explicitSourceName ?? geometry?.partitionNames[review.plan.sourceIdentifier])
      .flatMap { $0.isEmpty ? nil : String($0.prefix(128)) }
    let targetDescription: String
    switch source {
    case .freeExtent: targetDescription = "Internal storage · Use free space"
    case .macOSResize: targetDescription = "Internal storage · Resize macOS"
    case .otherContainerResize:
      targetDescription = "Internal storage · Resize " + (sourceName ?? "another APFS container")
    case .preservedInstall:
      targetDescription = "Existing Aurora installation · Reset without resizing"
    }

    return PlanDisplay(
      diskTotalBytes: total,
      auroraBytes: length,
      bindingDigest: review.identity.bindingDigest,
      // Only a resize has a size to choose. A free extent, a replacement and
      // a preserved reinstall each use one fixed extent.
      isResizable: review.plan.candidateKind == "resize",
      minimumBytes: recommendation.minimumBytes,
      maximumBytes: recommendation.maximumBytes,
      releaseDescription: release,
      targetDescription: targetDescription,
      fixedMacOSBytes: source == .macOSResize ? nil : host.storage.containerSizeBytes,
      macOSFreeBeforeAllocationBytes:
        review.plan.candidateKind == "resize"
        && recommendation.candidate.sourceIdentifier == host.storage.physicalStoreIdentifier
        ? host.storage.containerFreeBytes - min(host.storage.containerFreeBytes, reservedBytes)
        : nil,
      recommendedAuroraBytes: source == .preservedInstall
        ? nil : recommendation.candidate.recommendedInstallBytes,
      allocationSource: source,
      baselineMacOSBytes: geometry?.macOSBytes,
      otherAllocatedBytes: otherAfter
    )
  }

  static func completionDisplay(
    _ progress: InstallerExecutionProgress,
    installConf: InstallConfHandoff = .recorded,
    warnings: [String] = []
  ) -> CompletionDisplay {
    let handoff: HandoffDisplay?
    let warning = PlainLanguage.completionWarning(installConf: installConf, warnings: warnings)
    switch progress.nextAction {
    case .enterRecovery:
      handoff = HandoffDisplay(
        headline: PlainLanguage.recoveryHeadline,
        steps: PlainLanguage.recoverySteps(for: progress.requiredHumanSteps),
        warning: warning
      )
    case .attachInstallationMedia:
      handoff = HandoffDisplay(
        headline: PlainLanguage.mediaHeadline,
        steps: PlainLanguage.recoverySteps(for: progress.requiredHumanSteps),
        warning: warning
      )
    default:
      handoff = nil
    }

    return CompletionDisplay(
      nextAction: progress.nextAction,
      headline: progress.nextAction == .verifyInstalledSystem
        ? PlainLanguage.doneHeadline : PlainLanguage.recoveryHeadline,
      subheadline: PlainLanguage.nextActionMessage(
        progress.nextAction, installConf: installConf, warnings: warnings),
      verified: PlainLanguage.doneVerifiedRows,
      handoff: handoff
    )
  }

  // MARK: Workspace

  private func installerWorkspace() throws
    -> (staging: URL, scratch: URL, state: URL, handoff: URL)
  {
    try Self.installerWorkspace(buildProfile: buildProfile, selection: selection)
  }

  private static func installerWorkspace(
    buildProfile: InstallerBuildProfile, selection: AuroraInstallationSelection
  ) throws -> (staging: URL, scratch: URL, state: URL, handoff: URL) {
    guard
      let applicationSupport = FileManager.default.urls(
        for: .applicationSupportDirectory,
        in: .userDomainMask
      ).first
    else {
      throw InstallerAppError.workspaceUnavailable
    }
    let productBase = applicationSupport.appendingPathComponent(
      buildProfile.workspaceName, isDirectory: true)
    try createPrivateDirectoryIfMissing(productBase)
    let base = productBase.appendingPathComponent(selection.profileID, isDirectory: true)
    let staging = base.appendingPathComponent("staging", isDirectory: true)
    let scratch = base.appendingPathComponent("scratch", isDirectory: true)
    let state = base.appendingPathComponent("state", isDirectory: true)
    let handoff = base.appendingPathComponent("handoff", isDirectory: true)
    try createPrivateDirectoryIfMissing(base)
    try createPrivateDirectoryIfMissing(staging)
    try createPrivateDirectoryIfMissing(scratch)
    try createPrivateDirectoryIfMissing(state)
    try createPrivateDirectoryIfMissing(handoff)
    return (staging, scratch, state, handoff)
  }

  private static func createPrivateDirectoryIfMissing(_ directory: URL) throws {
    guard !FileManager.default.fileExists(atPath: directory.path) else {
      return
    }
    try FileManager.default.createDirectory(
      at: directory,
      withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700]
    )
  }
}

/// Collects `ArtifactStagingProgress` events by role and republishes them as
/// preparing-screen rows.
private final class StagingProgressCollector: @unchecked Sendable {
  private let lock = NSLock()
  private var latest = [String: ArtifactStagingProgress]()
  private let publish: @Sendable (AssetProgressUpdate) -> Void

  init(publish: @escaping @Sendable (AssetProgressUpdate) -> Void) {
    self.publish = publish
  }

  func record(_ event: ArtifactStagingProgress) {
    let snapshot = lock.withLock { () -> [AssetProgressRow] in
      latest[event.role] = event
      return AssetProgressRow.rows(from: latest)
    }
    publish(AssetProgressUpdate(stage: .downloading, rows: snapshot))
  }

  func rows() -> [AssetProgressRow] {
    lock.withLock { AssetProgressRow.rows(from: latest) }
  }
}

/// Prevents App Nap, idle sleep, and silent termination while the app drives
/// or observes an active installation.
private final class InstallerActivityToken: @unchecked Sendable {
  private let lock = NSLock()
  private var token: (any NSObjectProtocol)?

  init(reason: String) {
    token = ProcessInfo.processInfo.beginActivity(
      options: [
        .userInitiated, .idleSystemSleepDisabled, .suddenTerminationDisabled,
        .automaticTerminationDisabled,
      ],
      reason: reason
    )
  }

  deinit {
    end()
  }

  func end() {
    let active = lock.withLock { () -> (any NSObjectProtocol)? in
      defer { token = nil }
      return token
    }
    if let active {
      ProcessInfo.processInfo.endActivity(active)
    }
  }
}
