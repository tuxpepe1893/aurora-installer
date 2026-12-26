#if os(macOS)
  import Foundation
  import Observation
  import AuroraAppleInstallerTrustCore
  import RecoveryAccountCore

  public enum InstallerSessionPhase: Equatable, Sendable {
    case inspecting
    case unsupported(FailureDisplay)
    case welcome(HostDisplay)
    /// Aurora is already on this Mac. The person may erase it or prepare a
    /// separate, fixed-size reinstall that keeps the enrolled startup setup.
    case existingInstallRefused(host: HostDisplay)
    /// Partitions on this Mac: shown instead of the single-macOS flow when
    /// the disk holds Linux, usable free space or more than one macOS. The
    /// person erases or resets an installation, or chooses where another goes.
    case partitions(host: HostDisplay, layout: DiskLayoutDisplay)
    case preparingPlan(AssetProgressUpdate)
    /// Everything is downloaded and verified; the plan waits for the person to
    /// continue instead of replacing the download screen on its own.
    case planPrepared(PlanDisplay, AssetProgressUpdate)
    case planReview(PlanDisplay, acknowledged: Bool)
    case awaitingInstall(
      PlanDisplay,
      helper: HelperDisplay,
      sheet: CredentialSheetState
    )
    case installing(InstallProgressDisplay)
    case awaitingRecovery(HandoffDisplay)
    case done(CompletionDisplay)
    case failed(FailureDisplay)
  }

  /// The whole installer flow as one guarded state machine.
  ///
  /// It replaces the eleven independent `@State` booleans of the previous view
  /// with a single phase plus the small number of latches that must survive a
  /// phase change (`hasExecutionStarted`, `recoveryRetryAvailable`). Every
  /// action is a guarded no-op unless the current phase allows it, so the
  /// fail-closed gates cannot be reached by an unexpected view event.
  @MainActor
  @Observable
  public final class InstallerSession {
    public private(set) var phase: InstallerSessionPhase = .inspecting {
      didSet {
        phaseLog.entered(phase)
        if case .installing(let progress) = phase {
          statsClock?.entered(step: progress.stepIndex)
        }
      }
    }
    @ObservationIgnored private var phaseLog = InstallerSessionLog()
    /// The person's choice to share one report about this installation. Off
    /// until they turn it on or choose Share at the end.
    public private(set) var sharesInstallStats = false
    /// The person used the switch or answered the question, so it isn't asked.
    @ObservationIgnored private var choseInstallStats = false
    /// Asks whether to share, once the installation finished or failed. While
    /// it follows a finished installation, the last page waits behind it.
    public private(set) var installStatsQuestion: InstallStatsQuestion?
    /// The finished report the question is about; nil when the installation
    /// can still continue.
    @ObservationIgnored private var askedReport: InstallStatsReport?
    @ObservationIgnored private var heldFinish: Finish?
    @ObservationIgnored private(set) var installStatsAsking: Task<Void, Never>?
    /// Leaves the error on screen for a moment before asking.
    @ObservationIgnored var installStatsFailureDelay = Duration.seconds(2)
    /// Runs unless the person chose not to share.
    @ObservationIgnored private var statsClock: InstallStatsClock?
    @ObservationIgnored private var sharedStats: SavedInstallStats?
    @ObservationIgnored private(set) var installStatsDelivery: Task<Void, Never>?
    public private(set) var recoveryAccount: RecoveryAccountReply?

    /// Live per-artifact download progress keyed by role, published from the
    /// stager's handler after a main-actor hop.
    public private(set) var stagingProgress = [String: ArtifactStagingProgress]()
    public private(set) var journal = LiveInstallJournalModel()
    public private(set) var isBusy = false
    public private(set) var isExecuting = false
    private var preservingStage1 = false
    /// The space chosen on the Partitions screen; kept across size changes.
    private var planTarget: InstallerPlanTarget?
    /// The installation chosen for Reset on the Partitions screen.
    private var preservedSource: String?
    /// Reset's plan, used only to update that installation's boot loader.
    public private(set) var updatingBootLoader = false
    private(set) var operationID = UUID()
    private(set) var latestStatusDetailSequence: UInt64 = 0
    public private(set) var planRevision = 0
    public private(set) var isEditingSize = false
    public private(set) var planNeedsCheck = false
    public private(set) var draftAllocationBytes: UInt64?
    private var preparationTask: Task<PlanPreparationDisplay, any Error>?
    private var preparationDrain: Task<Void, Never>?
    private var pendingPreparation: PreparationRequest?

    private struct PreparationRequest: Sendable {
      let id: UUID
      let host: HostDisplay?
      let bytes: UInt64?
      let hold: Bool
      let replanning: Bool
      let preservingStage1: Bool
      let target: InstallerPlanTarget?
      let preservedSource: String?
      let updatingBootLoader: Bool
    }

    public func setSizeEditing(_ editing: Bool) {
      guard !isExecuting, case .planReview = phase else { return }
      if editing && isBusy { cancelPlanPreparation() }
      isEditingSize = editing
    }
    public private(set) var allocationNotice: String?
    public private(set) var shutdownMessage: String?
    public private(set) var restartMessage: String?
    public private(set) var encryptLinuxDisk = true
    public private(set) var bootMode: BootMode = .dualBoot
    public let allowsEncryption: Bool
    private let simulatesSharing: Bool
    public private(set) var prefetchState: PayloadPrefetchState = .verified

    /// What each channel offers this Mac, for the channel menu. Empty until
    /// the first check finishes; a channel missing here was not checked.
    public private(set) var channelAvailability = [ReleaseChannel: ReleaseChannelAvailability]()
    /// Edge's part of the same read, with its proof for this Mac, so Check
    /// Channels Again decides the default from what the menu shows.
    public private(set) var edgeCheck: EdgeCatalogCheck?
    private var channelAvailabilityRequest = 0

    /// Re-reads every channel's signed catalog. Separate from `inspect()` so
    /// a slow or offline channel never holds up the page. Only the latest
    /// request's answer is kept, so a slow earlier one cannot overwrite it.
    public func refreshChannelAvailability() async {
      channelAvailabilityRequest += 1
      let request = channelAvailabilityRequest
      let report = await environment.channelReport()
      guard request == channelAvailabilityRequest else { return }
      channelAvailability = report.availability
      edgeCheck = report.edge
    }

    /// The channel the plan on screen reads when it is a Reset or boot loader
    /// update of an existing installation: the one it came from, not this
    /// launch's default for new installations. `nil` otherwise.
    public private(set) var existingInstallationChannel: ReleaseChannel?

    public var isSimulation: Bool { environment.isSimulation }
    public var canInspect: Bool {
      !isBusy && preparationDrain == nil && !isExecuting && !hasExecutionStarted
    }
    public var canChangeChannel: Bool {
      recoveryAccount == nil && canInspect && !isEditingSize && credentialSheet.context == nil
    }
    public var canEditPlan: Bool {
      guard case .awaitingInstall = phase else { return false }
      return canInspect && credentialSheet.context == nil
    }

    public func editPlan() {
      guard canEditPlan, case .awaitingInstall(let plan, _, _) = phase else { return }
      environment.discardApproval()
      phase = .planReview(plan, acknowledged: false)
    }

    /// One-shot latch: an approved plan may be submitted for execution once.
    /// Cleared only by the re-inspect / re-prepare reset cascades, plus the
    /// provable no-work cases: the helper rejected the credentials before it
    /// imported the package or started the engine, or the engine failed and
    /// the helper proved from its root-owned journal that no mutation began.
    public private(set) var hasExecutionStarted = false
    public private(set) var recoveryRetryAvailable = false
    private var restoredRecoveryRetry = false
    /// The helper reported that the failed installation may be set aside.
    /// Only the person's confirmed Start over acts on it.
    public private(set) var startOverAvailable = false
    public private(set) var startOverMessage: String?
    /// Where the unfinished installation may have left partitions.
    private var unfinishedSpace: Range<UInt64>?
    /// True when a saved installation exists, the session helper is not
    /// running (for example after a reboot), and this build can start it.
    public private(set) var helperResumeAvailable = false
    private var helperResumeSwitchedOff = false

    private let environment: any InstallerEnvironment
    private var retrySheet = CredentialSheetState.hidden
    private var installStartedAt = Date()
    /// The last successfully inspected host, kept so a re-plan that surfaces
    /// an existing install can still name the Mac it refused.
    private var lastHost: HostDisplay?
    private var lastAuroraBytes: UInt64?
    private var lastPrepared: (plan: PlanDisplay, update: AssetProgressUpdate)?
    /// The approved plan the engine refused before changing the disk, kept so
    /// a re-plan can start from the size the person chose.
    private var refusedPlan: PlanDisplay?
    private var installedAuroraBytes: UInt64?

    /// The Startup Options volume name for Recovery instructions.
    public var recoveryTargetVolumeName: String { recoveryTargetVolumeName(for: recoveryAccount) }

    private func recoveryTargetVolumeName(for account: RecoveryAccountReply?) -> String {
      if updatingBootLoader,
        let name = preservedSource.flatMap({ lastHost?.diskLayout?.row($0)?.name }), !name.isEmpty
      {
        return name
      }
      if let name = account?.target?.volumeName, !name.isEmpty {
        return name
      }
      return "Aurora"
    }

    /// The target's size for "Pick …", plus its short volume group ID only
    /// when another startup disk on this Mac shows the same name and size.
    public var recoveryTargetDetail: String? { recoveryTargetDetail(for: recoveryAccount) }

    private func recoveryTargetDetail(for account: RecoveryAccountReply?) -> String? {
      let disks = (lastHost?.diskLayout?.rows ?? [])
        .filter { $0.hasStartupVolume && $0.id != preservedSource }
        .map { PlainLanguage.StartupDiskName(name: $0.name, bytes: $0.bytes) }
      return PlainLanguage.recoveryTargetDetail(
        volumeName: recoveryTargetVolumeName(for: account), bytes: installedAuroraBytes,
        groupUUID: account?.target?.groupUUID, startupDisks: disks,
        listsTarget: layoutListsRecoveryTarget && preservedSource == nil)
    }
    /// The inspected disk layout was read after the Recovery target was
    /// made (a reopened installer resuming the hand-off), so it lists it.
    private var layoutListsRecoveryTarget = false
    /// Identifies the running payload download watcher. A size change re-plans
    /// the same payload, so the download keeps going across it.
    private var prefetchID = UUID()
    private var isObservingPrefetch = false
    private var prefetchWatcher: Task<Void, Never>?

    /// With `simulatesSharing`, a simulation asks about sharing at the end as
    /// a real installation does. It never sends anything.
    public init(
      environment: any InstallerEnvironment, allowsEncryption: Bool = true,
      simulatesSharing: Bool = false
    ) {
      self.allowsEncryption = allowsEncryption
      self.simulatesSharing = simulatesSharing
      encryptLinuxDisk = allowsEncryption
      self.environment = environment
      prefetchState = environment.payloadPrefetchRequired ? .idle : .verified
      environment.setEncryptLinuxDisk(allowsEncryption)
    }

    // MARK: Derived state

    public var installationBlocked: Bool {
      if case .unsupported = phase {
        return true
      }
      return environment.installationBlocked
    }

    /// The header's word on this Mac model: false only for a refused model, so
    /// an existing install or too little space never reads as Not supported.
    /// Nil when the installer stopped before it could tell.
    public var modelSupported: Bool? {
      switch phase {
      case .inspecting:
        return nil
      case .existingInstallRefused(let host), .partitions(let host, _):
        return host.supported ? true : nil
      case .unsupported(let failure):
        if failure.isBlockedModel { return false }
        return failure.device?.supported == true ? true : nil
      default:
        return true
      }
    }

    public var credentialSheet: CredentialSheetState {
      if case .awaitingInstall(_, _, let sheet) = phase {
        return sheet
      }
      return retrySheet
    }

    /// Whether the current prefetch state allows starting `plan`. Fresh
    /// installs in environments that support parallel helper-side downloads
    /// can start while the OS image is still downloading so disk preparation
    /// and firmware staging overlap the download.
    public func canStartWithCurrentPrefetch(for plan: PlanDisplay) -> Bool {
      if prefetchState == .verified {
        return true
      }
      guard environment.supportsParallelPayloadDownload,
        !plan.preservesStage1,
        !plan.updatesBootLoader
      else {
        return false
      }
      switch prefetchState {
      case .failed, .cancelled, .waitingForNetwork, .paused:
        return false
      case .idle, .awaitingMeteredConfirmation, .downloading, .verifying, .verified:
        return true
      }
    }

    /// Preserved verbatim from `canStartInstallation`: every conjunct still has
    /// to hold, even though the phase machine already makes some of them
    /// structurally impossible to violate.
    public var canStartInstallation: Bool {
      guard case .awaitingInstall(let plan, let helper, _) = phase else {
        return false
      }
      return !environment.installationBlocked
        && !isExecuting
        && !hasExecutionStarted
        && environment.engineSupported
        && environment.hasApprovedPlan
        && helper.isReady
        && canStartWithCurrentPrefetch(for: plan)
    }

    /// Preserved verbatim from `canRetryRecoveryAuthorization`.
    public var canRetryRecoveryAuthorization: Bool {
      recoveryRetryAvailable
        && !environment.installationBlocked
        && !isExecuting
        && (restoredRecoveryRetry || (environment.engineSupported && environment.hasApprovedPlan))
        && environment.helperStatus.isReady
    }

    /// Doesn't ask whether this Mac may install: after a restart it hasn't been
    /// inspected yet, which counts as blocked. A saved job exists only on a Mac
    /// that passed that check, and resuming it checks the Mac again.
    public var canStartHelperToResume: Bool {
      guard case .failed = phase else { return false }
      return helperResumeAvailable && !isBusy && !isExecuting && credentialSheet.context == nil
    }

    public var canStartOver: Bool {
      guard case .failed = phase else { return false }
      return startOverAvailable && hasExecutionStarted && !isBusy && !isExecuting
        && credentialSheet.context == nil
    }

    /// The unfinished installation may have left partitions that the installer
    /// can find again. Offered beside Try again too: Start over alone would
    /// leave them on the disk without a word.
    public var canRemoveUnfinishedInstallation: Bool {
      canStartOver && unfinishedSpace != nil
    }

    /// Starts over, reads the disk again and returns what the unfinished
    /// installation left there, for the Erase review. The helper scans the
    /// disk itself and deletes nothing before the person approves its list.
    /// Nil when there is nothing to remove, or it can't be told apart: the
    /// Partitions screen then lists what is on the disk.
    public func removeUnfinishedInstallation() async -> DiskLayoutDisplay.EraseTarget? {
      guard canRemoveUnfinishedInstallation, let space = unfinishedSpace, await startOver()
      else { return nil }
      await inspect()
      // Another installation may still wait for its last step in Recovery. Its
      // page would hide the partitions this one left.
      if case .existingInstallRefused(let host) = phase, let partitions = partitionsPhase(for: host)
      {
        recoveryAccount = nil
        phase = partitions
      }
      guard case .partitions(_, let layout) = phase else { return nil }
      return layout.unfinishedInstallation(in: space)
    }

    /// Sets the failed installation aside after the person confirmed Start
    /// over. The helper refuses a job that is still running or could not be
    /// confirmed stopped, and keeps the journal and evidence. Returns true
    /// once another system may be chosen.
    public func startOver() async -> Bool {
      guard canStartOver else { return false }
      isBusy = true
      defer { isBusy = false }
      startOverMessage = nil
      do {
        try await environment.startOverPendingInstallation()
      } catch {
        startOverMessage = PlainLanguage.startOverFailed
        await refreshPendingOptions()
        return false
      }
      restoredRecoveryRetry = false
      cancelStatsQuestion()
      restoreStats()
      if sharedStats?.shares == true, let failure = sharedStats?.failure {
        shareStats(failure, endedAt: failure.endedAt)
      } else {
        forgetStats()
      }
      resetForInspection()
      phase = .inspecting
      return true
    }

    /// Asks the helper what the failed job allows. A job it can continue from
    /// its last verified step offers Try again, as it would after reopening.
    private func refreshPendingOptions(after error: (any Error)? = nil) async {
      startOverAvailable = false
      unfinishedSpace = nil
      guard case .failed = phase, hasExecutionStarted else { return }
      let options = await environment.pendingInstallationOptions()
      startOverAvailable = options.startOver
      unfinishedSpace = options.unfinishedSpace
      if options.retry, !recoveryRetryAvailable, let error {
        restoredRecoveryRetry = true
        recoveryRetryAvailable = true
        phase = .failed(PlainLanguage.failure(for: error, retryRecoveryAvailable: true))
      }
    }

    // MARK: Inspection

    public func inspect() async {
      guard canInspect else { return }
      operationID = UUID()
      resetForInspection()
      phase = .inspecting
      isBusy = true
      defer { isBusy = false }

      do {
        if try environment.hasPendingInstallation() {
          let helper = await environment.probeHelperStatus()
          if Self.helperCanBeStartedToResume(helper) {
            presentStoppedHelperForPendingInstallation(helper)
            return
          }
          await resumePendingInstallation()
          return
        }
        forgetStats()
        let host = try await environment.inspect()
        recoveryAccount = nil
        // Completed journal identities are authoritative even when the legacy
        // inventory does not recognize the distribution's stub volume name.
        // Resume before checking whether another fresh installation could fit.
        if host.supported, !environment.installationBlocked {
          recoveryAccount = try await environment.inspectRecoveryAccount()
        }
        if recoveryAccount?.target == nil, let partitions = partitionsPhase(for: host) {
          // Nothing is fetched until the person chooses what to do.
          lastHost = host
          layoutListsRecoveryTarget = false
          phase = partitions
        } else if recoveryAccount?.target != nil || !host.existingInstalls.isEmpty {
          // Refuse before anything is fetched: no catalog, no download.
          lastHost = host
          layoutListsRecoveryTarget = recoveryAccount?.target != nil
          phase = .existingInstallRefused(host: host)
        } else if host.supported, !environment.installationBlocked,
          let shortfall = host.spaceShortfall
        {
          // Refuse before anything is fetched: the release could not fit.
          phase = .unsupported(PlainLanguage.failure(for: shortfall).on(host))
        } else if host.supported, !environment.installationBlocked {
          lastHost = host
          layoutListsRecoveryTarget = false
          phase = .welcome(host)
        } else if let model = host.unsupportedModel {
          phase = .unsupported(PlainLanguage.unsupportedModel(model).on(host))
        } else {
          // A host-state block such as external storage supplies a specific
          // blockingReason; only a model-level block without a reason uses the
          // unsupported-model copy.
          let blockedModel = environment.installationBlocked && host.blockingReason == nil
          phase = .unsupported(
            FailureDisplay(
              headline: blockedModel
                ? PlainLanguage.blockedHeadline : PlainLanguage.notReadyHeadline,
              plainDetail: blockedModel
                ? PlainLanguage.blockedSubheadline
                : (host.blockingReason ?? PlainLanguage.notReadyDetail),
              technicalDetail: blockedModel ? nil : host.blockingReason,
              remedy: blockedModel ? PlainLanguage.blockedExplainer : nil,
              isBlockedModel: blockedModel,
              device: host
            )
          )
        }
      } catch {
        if error as? EngineXPCSubmissionError == .machineOwnerCredentialsRejected {
          hasExecutionStarted = false
        }
        if hasExecutionStarted {
          phase = .failed(PlainLanguage.failure(for: error))
          await refreshPendingOptions(after: error)
        } else {
          phase = .unsupported(PlainLanguage.failure(for: error))
        }
      }
    }

    private static func helperCanBeStartedToResume(_ helper: HelperDisplay) -> Bool {
      helper.canInstall && (helper.status == .missing || helper.status == .disabled)
    }

    private func presentStoppedHelperForPendingInstallation(_ helper: HelperDisplay) {
      hasExecutionStarted = true
      helperResumeAvailable = true
      helperResumeSwitchedOff = helper.canTurnBackOn
      startOverAvailable = false
      phase = .failed(
        PlainLanguage.savedInstallationHelperStopped(switchedOff: helper.canTurnBackOn))
    }

    /// Loads the saved job. With `continuing`, the person has just typed the
    /// password: a job that waits only for it is reported by returning true,
    /// without stopping on the paused screen.
    @discardableResult
    private func resumePendingInstallation(continuing: Bool = false) async -> Bool {
      operationID = UUID()
      let currentOperation = operationID
      hasExecutionStarted = true
      helperResumeAvailable = false
      helperResumeSwitchedOff = false
      isExecuting = true
      defer { isExecuting = false }
      journal.reset()
      latestStatusDetailSequence = 0
      installStartedAt = Date()
      restoreStats()
      phase = .installing(journal.display(startedAt: installStartedAt))
      let received = SessionJournalBuffer()
      let lastHelperStep = SessionHelperStep()
      do {
        let restoration = try await environment.resumeInstallation(
          journal: { [weak self] chunk in
            received.append(chunk)
            Task { @MainActor in
              guard let self, self.operationID == currentOperation else { return }
              self.drainJournal(received)
            }
          },
          preparation: { [weak self] step in
            lastHelperStep.set(step)
            Task { @MainActor in
              guard let self, self.operationID == currentOperation else { return }
              self.journal.prepare(helperStep: step)
              self.showPreparation()
            }
          },
          startedAt: { [weak self] started in
            Task { @MainActor in
              guard let self, self.operationID == currentOperation else { return }
              self.installStartedAt = started
              self.showPreparation()
            }
          },
          statusDetail: makeStatusDetailHandler(operation: currentOperation)
        )
        guard operationID == currentOperation else { return false }
        drainJournal(received)
        operationID = UUID()
        switch restoration {
        case .completed(let completion):
          await finish(completion)
        case .failedBeforeDiskChanges(let failure):
          hasExecutionStarted = false
          let reason = failureReason(failure, lastHelperStep)
          phase = .failed(PlainLanguage.failure(for: failure))
          reportFailure(failedStats(at: Date(), reason: reason))
        case .requiresRecoveryAuthorization:
          restoredRecoveryRetry = true
          recoveryRetryAvailable = true
          if continuing { return true }
          await pauseForRecoveryAuthorization()
        case .requiresRecoveryRetry(let failure):
          restoredRecoveryRetry = true
          recoveryRetryAvailable = true
          phase = .failed(
            PlainLanguage.failure(for: failure, retryRecoveryAvailable: true))
          await refreshPendingOptions()
        }
      } catch {
        drainJournal(received)
        operationID = UUID()
        if error as? InstallerJobError == .unavailable {
          let helper = await environment.probeHelperStatus()
          if Self.helperCanBeStartedToResume(helper) {
            presentStoppedHelperForPendingInstallation(helper)
            return false
          }
        }
        if error as? EngineXPCSubmissionError == .machineOwnerCredentialsRejected {
          hasExecutionStarted = false
          forgetStats()
        }
        if hasExecutionStarted {
          let reason = failureReason(error, lastHelperStep)
          phase = .failed(PlainLanguage.failure(for: error))
          let failure = failedStats(at: Date(), reason: reason)
          await refreshPendingOptions(after: error)
          // The helper offers a way on from an interrupted job only once it
          // knows that nothing is still running, so it can't finish any more.
          let stopped =
            error as? InstallerJobError == .interrupted
            && (startOverAvailable || recoveryRetryAvailable)
          if Self.engineFailed(error) || stopped { settleStats(failure) }
        } else {
          phase = .unsupported(PlainLanguage.failure(for: error))
        }
      }
      return false
    }

    /// The saved job needs the macOS password, and the person must type it.
    private func pauseForRecoveryAuthorization() async {
      phase = .failed(
        PlainLanguage.failure(
          for: EngineXPCSubmissionError.recoveryAuthorizationFailed,
          retryRecoveryAvailable: true))
      await refreshPendingOptions()
    }

    // MARK: Plan preparation

    public func continueToPlan() async {
      guard case .welcome(let host) = phase else {
        return
      }
      preservingStage1 = false
      planTarget = nil
      preservedSource = nil
      updatingBootLoader = false
      existingInstallationChannel = nil
      await preparePlan(host: host)
    }

    // MARK: Partitions

    /// The Partitions screen for this host, when its disk calls for one: a
    /// supported Mac whose layout is complex.
    private func partitionsPhase(for host: HostDisplay) -> InstallerSessionPhase? {
      guard host.supported, !environment.installationBlocked, let layout = host.diskLayout,
        layout.isComplex
      else { return nil }
      return .partitions(host: host, layout: layout)
    }

    public var canChoosePartitionAction: Bool {
      guard case .partitions(let host, _) = phase else { return false }
      return host.supported && !isBusy && !isExecuting && !hasExecutionStarted
        && preparationDrain == nil && !environment.installationBlocked
        && environment.engineSupported
    }

    /// Plans another installation in the chosen space, next to everything
    /// already on the disk, and continues to the usual size screen.
    public func install(into target: InstallerPlanTarget) async {
      guard canChoosePartitionAction, case .partitions(let host, let layout) = phase,
        layout.option(for: target) != nil
      else { return }
      preservingStage1 = false
      planTarget = target
      preservedSource = nil
      updatingBootLoader = false
      existingInstallationChannel = nil
      await preparePlan(host: host)
    }

    public func canReset(_ rowID: String) -> Bool {
      guard canChoosePartitionAction, case .partitions(_, let layout) = phase else { return false }
      return layout.row(rowID)?.reset?.isAvailable == true
    }

    /// Prepares the preserved Stage 1 reinstall of this one installation.
    public func reset(_ rowID: String) async {
      guard canReset(rowID), case .partitions(let host, _) = phase else { return }
      preservingStage1 = true
      planTarget = nil
      preservedSource = rowID
      updatingBootLoader = false
      existingInstallationChannel = environment.existingInstallationChannel(
        sourceIdentifier: rowID)
      await preparePlan(host: host)
    }

    /// The boot loader update is offered wherever Reset is: it needs the same
    /// fully recognized installation and the release's verified payload.
    public func canUpdateBootLoader(_ rowID: String) -> Bool { canReset(rowID) }

    /// Prepares Reset's plan for this installation, used only to stage this
    /// release's Stage 1 for Recovery. Nothing is reinstalled.
    public func updateBootLoader(_ rowID: String) async {
      guard canUpdateBootLoader(rowID), case .partitions(let host, _) = phase else { return }
      preservingStage1 = true
      planTarget = nil
      preservedSource = rowID
      updatingBootLoader = true
      existingInstallationChannel = environment.existingInstallationChannel(
        sourceIdentifier: rowID)
      await preparePlan(host: host)
    }

    /// Whether the plan on screen came from the Partitions screen and may go
    /// back to it. Nothing has been approved or run.
    public var canReturnToPartitions: Bool {
      guard planTarget != nil || preservedSource != nil, let host = lastHost,
        partitionsPhase(for: host) != nil, !isBusy, !isExecuting, !hasExecutionStarted,
        credentialSheet.context == nil
      else { return false }
      switch phase {
      case .planReview, .awaitingInstall: return true
      default: return false
      }
    }

    public func returnToPartitions() {
      guard canReturnToPartitions, let host = lastHost, let partitions = partitionsPhase(for: host)
      else { return }
      operationID = UUID()
      environment.cancelPlanPreparation()
      stopPrefetch()
      planNeedsCheck = false
      draftAllocationBytes = nil
      installedAuroraBytes = nil
      isEditingSize = false
      allocationNotice = nil
      stagingProgress = [:]
      planTarget = nil
      preservedSource = nil
      preservingStage1 = false
      updatingBootLoader = false
      existingInstallationChannel = nil
      phase = partitions
    }

    public var canPreparePreservedReinstall: Bool {
      guard case .existingInstallRefused(let host) = phase else { return false }
      return host.existingInstalls.count == 1 && !host.existingInstalls[0].partial
        && host.supported
        && !isBusy && !isExecuting && !hasExecutionStarted
        && !environment.installationBlocked && environment.engineSupported
    }

    public func reinstallPreservingStage1() async {
      guard canPreparePreservedReinstall,
        case .existingInstallRefused(let host) = phase
      else { return }
      preservingStage1 = true
      updatingBootLoader = false
      existingInstallationChannel = environment.existingInstallationChannel(
        sourceIdentifier: nil)
      recoveryAccount = nil
      await preparePlan(host: host)
    }

    /// An installation that waits for its restart must not be the only thing
    /// the app shows, however many installations are on the disk.
    public var canShowExistingInstallOptions: Bool {
      guard case .existingInstallRefused(let host) = phase else { return false }
      return !host.existingInstalls.isEmpty
    }

    public func showExistingInstallOptions() {
      guard canShowExistingInstallOptions, case .existingInstallRefused(let host) = phase
      else { return }
      recoveryAccount = nil
      if let partitions = partitionsPhase(for: host) { phase = partitions }
    }

    /// Every returned plan is reviewed anew, even when the engine clamps to
    /// the old allocation. A revision clears any tentative view value.
    public func replan(auroraBytes: UInt64) async {
      guard !isExecuting, !hasExecutionStarted, case .planReview = phase else { return }
      await preparePlan(host: lastHost, auroraBytes: auroraBytes, hold: false)
    }

    /// After the engine refused the approved plan because the available space
    /// or disk layout moved, and proved no disk change began, prepare a new
    /// plan from the refused size. The normal size check clamps it to what is
    /// available now, and the new plan needs a fresh review and approval.
    public func replanAfterEngineRefusal() async {
      guard !isBusy, !isExecuting, !hasExecutionStarted,
        case .failed(let failure) = phase, failure.replanAvailable,
        let plan = refusedPlan
      else { return }
      refusedPlan = nil
      phase = .planReview(plan, acknowledged: false)
      await replan(auroraBytes: plan.auroraBytes)
    }

    public var canCancelPlanPreparation: Bool {
      guard isBusy, !isExecuting, !hasExecutionStarted else { return false }
      switch phase {
      case .preparingPlan, .planReview: return true
      default: return false
      }
    }

    public func cancelPlanPreparation() {
      guard canCancelPlanPreparation else { return }
      operationID = UUID()
      pendingPreparation = nil
      preparationTask?.cancel()
      environment.cancelPlanPreparation()
      isBusy = false
      if case .preparingPlan = phase {
        stopPrefetch()
        if let host = lastHost {
          phase = preparationReturn(
            host: host, partitions: planTarget != nil || preservedSource != nil)
        }
      } else if case .planReview(let plan, _) = phase {
        planNeedsCheck = true
        phase = .planReview(plan, acknowledged: false)
      }
    }

    public func checkDraftAllocation() async {
      guard !isBusy, !isEditingSize, planNeedsCheck, case .planReview(let plan, _) = phase else {
        return
      }
      await replan(auroraBytes: draftAllocationBytes ?? plan.auroraBytes)
    }

    private func preparePlan(
      host: HostDisplay?,
      auroraBytes: UInt64? = nil,
      hold: Bool = true
    ) async {
      guard !isExecuting && !hasExecutionStarted else { return }
      let replanning: Bool
      if case .planReview = phase { replanning = true } else { replanning = false }
      guard !isBusy || replanning else { return }
      operationID = UUID()
      let request = PreparationRequest(
        id: operationID, host: host, bytes: auroraBytes, hold: hold, replanning: replanning,
        preservingStage1: preservingStage1, target: planTarget, preservedSource: preservedSource,
        updatingBootLoader: updatingBootLoader)
      // Invalidate before cancelling: even a worker that ignores cancellation
      // cannot publish authority or send a late result into this generation.
      environment.cancelPlanPreparation()
      preparationTask?.cancel()
      pendingPreparation = request
      resetForPlanPreparation(keepingPrefetch: replanning)
      planNeedsCheck = replanning
      draftAllocationBytes = auroraBytes
      lastAuroraBytes = auroraBytes
      if replanning, case .planReview(let plan, _) = phase {
        phase = .planReview(plan, acknowledged: false)
      } else {
        phase = .preparingPlan(AssetProgressUpdate(stage: .fetchingCatalog))
      }
      isBusy = true
      if preparationDrain == nil {
        preparationDrain = Task { [weak self] in
          guard let self else { return }
          await self.drainPreparations()
        }
      }
      await preparationDrain?.value
    }

    private func drainPreparations() async {
      defer {
        preparationDrain = nil
        if pendingPreparation == nil { isBusy = false }
      }
      while let request = pendingPreparation {
        pendingPreparation = nil
        let task = Task { [environment, session = self] in
          let progress: @Sendable (AssetProgressUpdate) -> Void = { update in
            Task { @MainActor in
              guard session.operationID == request.id else { return }
              session.applyPreparation(update)
            }
          }
          if request.preservingStage1, let source = request.preservedSource {
            return try await environment.preparePreservedReinstallPlan(
              sourceIdentifier: source, progress: progress)
          }
          if request.preservingStage1 {
            return try await environment.preparePreservedReinstallPlan(progress: progress)
          }
          if let target = request.target {
            return try await environment.preparePlan(
              auroraBytes: request.bytes, target: target, progress: progress)
          }
          return try await environment.preparePlan(
            auroraBytes: request.bytes, progress: progress)
        }
        preparationTask = task
        do {
          let outcome = try await task.value
          preparationTask = nil
          guard operationID == request.id else { continue }
          switch outcome {
          case .plan(let prepared):
            let plan = request.updatingBootLoader ? prepared.forBootLoaderUpdate() : prepared
            planNeedsCheck = false
            draftAllocationBytes = nil
            planRevision += 1
            allocationNotice = request.bytes.flatMap {
              PlainLanguage.allocationNotice(requestedBytes: $0, actualBytes: plan.auroraBytes)
            }
            let lastUpdate: AssetProgressUpdate =
              if case .preparingPlan(let update) = phase {
                update
              } else {
                lastPrepared?.update ?? AssetProgressUpdate(stage: .planning)
              }
            lastPrepared = (plan, lastUpdate)
            phase =
              request.hold
              ? .planPrepared(plan, lastUpdate) : .planReview(plan, acknowledged: false)
            if request.replanning {
              // The re-plan may have replaced or restarted the download. Watch it
              // afresh so no result from the old watcher counts for this plan.
              forgetPrefetchWatcher()
              if environment.payloadPrefetchRequired {
                prefetchState = environment.payloadPrefetchState
              }
            }
            startPrefetchIfNeeded()
          case .existingInstallChoice(let options):
            // Never replace, never install alongside: say what was found and
            // stop. The only way forward is to remove the existing copy first.
            stopPrefetch()
            guard let host = request.host, !options.isEmpty else {
              // A choice without the host context (or without options) has no
              // safe way forward; require a fresh inspection.
              phase = .failed(
                FailureDisplay(
                  headline: PlainLanguage.planChangedBeforeApproval,
                  plainDetail: PlainLanguage.inspectionRequired
                )
              )
              return
            }
            phase = partitionsPhase(for: host) ?? .existingInstallRefused(host: host)
          }
        } catch {
          preparationTask = nil
          guard operationID == request.id else { continue }
          if error is CancellationError {
            environment.cancelPlanPreparation()
            if request.replanning, case .planReview(let plan, _) = phase {
              planNeedsCheck = true
              phase = .planReview(plan, acknowledged: false)
            } else if let host = request.host {
              stopPrefetch()
              phase = preparationReturn(
                host: host, partitions: request.target != nil || request.preservedSource != nil)
            }
          } else {
            stopPrefetch()
            phase = .failed(PlainLanguage.failure(for: error))
          }
        }
        if operationID == request.id { isBusy = false }
      }
    }

    /// Where a cancelled first preparation goes back to: the screen it was
    /// started from.
    private func preparationReturn(host: HostDisplay, partitions: Bool) -> InstallerSessionPhase {
      if partitions, let screen = partitionsPhase(for: host) { return screen }
      return preservingStage1 ? .existingInstallRefused(host: host) : .welcome(host)
    }

    private func applyPreparation(_ update: AssetProgressUpdate) {
      guard case .preparingPlan = phase else {
        return
      }
      for row in update.rows {
        if let existing = stagingProgress[row.role],
          existing.phase == .verified,
          row.phase != .verified
        {
          continue
        }
        stagingProgress[row.role] = ArtifactStagingProgress(
          role: row.role,
          fileName: row.fileName,
          phase: row.phase,
          partIndex: row.partIndex,
          partCount: row.partCount,
          bytesCompleted: row.bytesCompleted,
          totalBytes: row.totalBytes
        )
      }
      phase = .preparingPlan(
        AssetProgressUpdate(
          stage: update.stage,
          rows: AssetProgressRow.rows(from: stagingProgress)
        )
      )
    }

    // MARK: Review and approval

    /// Leave the finished download screen for the plan review. Only valid once
    /// preparation has completed; a no-op in every other phase.
    public func continueToPlanReview() {
      guard case .planPrepared(let plan, _) = phase else {
        return
      }
      phase = .planReview(plan, acknowledged: false)
    }

    public func setAcknowledged(_ value: Bool) {
      guard !isBusy, !planNeedsCheck, case .planReview(let plan, _) = phase else {
        return
      }
      phase = .planReview(plan, acknowledged: value)
    }

    public func setEncryptLinuxDisk(_ value: Bool) {
      guard allowsEncryption || !value else { return }
      guard !isBusy && !isExecuting else { return }
      switch phase {
      case .planReview, .awaitingInstall:
        encryptLinuxDisk = value
        environment.setEncryptLinuxDisk(value)
      default:
        break
      }
    }

    public func setBootMode(_ value: BootMode) {
      guard !isBusy, !isExecuting, case .planReview(let plan, _) = phase,
        !plan.preservesStage1, !plan.updatesBootLoader
      else { return }
      bootMode = value
    }

    public func approve() {
      guard !isBusy && !isExecuting && !isEditingSize && !planNeedsCheck,
        case .planReview(let plan, let acknowledged) = phase,
        acknowledged
      else {
        return
      }
      do {
        try environment.approve()
        phase = .awaitingInstall(
          plan,
          helper: environment.refreshHelperStatus(),
          sheet: .hidden
        )
      } catch {
        phase = .failed(
          FailureDisplay(
            headline: PlainLanguage.planChangedBeforeApproval,
            plainDetail:
              "The plan needs a new disk check. Nothing was approved.",
            technicalDetail: String(describing: error)
          )
        )
      }
    }

    // MARK: Helper

    public func refreshHelperStatus() {
      guard case .awaitingInstall(let plan, _, let sheet) = phase else {
        return
      }
      phase = .awaitingInstall(
        plan,
        helper: environment.refreshHelperStatus(),
        sheet: sheet
      )
    }

    // MARK: Credential sheet

    /// Called only after the start-installation confirmation dialog.
    public func presentInstallCredentials() {
      guard case .awaitingInstall(let plan, let helper, _) = phase,
        canStartInstallation
      else {
        return
      }
      phase = .awaitingInstall(
        plan,
        helper: helper,
        sheet: .presented(
          CredentialSheetContext(
            kind: plan.updatesBootLoader ? .updateBootLoader : .install,
            bindingDigest: plan.bindingDigest
          )
        )
      )
    }

    /// Called only after the recovery-retry confirmation dialog.
    public func presentRecoveryRetryCredentials() {
      guard case .failed(let failure) = phase,
        failure.retryRecoveryAvailable,
        canRetryRecoveryAuthorization
      else {
        return
      }
      retrySheet = .presented(
        CredentialSheetContext(
          kind: .retryRecoveryAuthorization,
          bindingDigest: ""
        )
      )
    }

    /// Presents the administrator password sheet to start the session helper
    /// so a saved installation can be loaded after a reboot.
    public func presentResumeHelperCredentials() {
      guard canStartHelperToResume else {
        return
      }
      retrySheet = .presented(
        CredentialSheetContext(
          kind: .startHelperToResume,
          bindingDigest: "",
          helperSwitchedOff: helperResumeSwitchedOff
        )
      )
    }

    /// Run by the credential sheet as it appears: asks the helper itself and,
    /// when the person switched it off in Login Items, tells the sheet so it
    /// can offer to turn it back on before the password is typed.
    public func checkWhetherHelperIsSwitchedOff() async {
      guard let context = credentialSheet.context, !context.helperSwitchedOff else {
        return
      }
      let helper = await environment.probeHelperStatus()
      guard helper.canTurnBackOn, let current = credentialSheet.context, current == context,
        !current.isVerifying
      else {
        return
      }
      let marked = current.withHelperSwitchedOff()
      if case .awaitingInstall(let plan, let shown, .presented) = phase {
        phase = .awaitingInstall(plan, helper: shown, sheet: .presented(marked))
      } else if case .presented = retrySheet {
        retrySheet = .presented(marked)
      }
    }

    public func dismissCredentials() {
      guard !isExecuting else { return }
      retrySheet = .hidden
      guard case .awaitingInstall(let plan, _, _) = phase else {
        return
      }
      // Back to the review, where the size can still change; Install asks
      // for the password again.
      environment.discardApproval()
      phase = .planReview(plan, acknowledged: true)
    }

    // MARK: Install statistics

    public func setSharesInstallStats(_ shares: Bool) {
      guard !isExecuting, !hasExecutionStarted else { return }
      sharesInstallStats = shares
      choseInstallStats = true
    }

    /// The report this plan would send, for the person to read; `nil` when
    /// the plan has none to offer: a developer's build says nothing about the
    /// published release.
    public func installStatsPreview(for plan: PlanDisplay) -> String? {
      guard Self.countsInInstallStats(plan), let facts = environment.installStatsFacts() else {
        return nil
      }
      return InstallStatsReport.preview(
        facts: facts, mode: Self.installStatsMode(plan), encrypted: encryptLinuxDisk,
        linuxBytes: draftAllocationBytes ?? plan.auroraBytes)
    }

    private static func countsInInstallStats(_ plan: PlanDisplay) -> Bool {
      plan.stubOverrideNote == nil && !plan.permitsHostProxy
    }

    private static func installStatsMode(_ plan: PlanDisplay) -> InstallStatsMode {
      if plan.updatesBootLoader { return .bootUpdate }
      return switch plan.allocationSource {
      case .macOSResize, .otherContainerResize: .alongside
      case .freeExtent: .freeSpace
      case .preservedInstall: .reinstall
      }
    }

    /// Keeps what the report needs about an installation starting now, unless
    /// the person decided against it. Also hands the choice over to the
    /// installed system.
    private func beginStats(plan: PlanDisplay?) {
      forgetStats()
      guard !isSimulation || simulatesSharing, let plan, Self.countsInInstallStats(plan),
        let facts = environment.installStatsFacts()
      else {
        environment.handOverInstallStatsChoice(nil)
        return
      }
      // An interrupted Reset resumes only with the install.conf it began
      // with, and this choice must never stop it: that system asks instead.
      environment.handOverInstallStatsChoice(plan.preservesStage1 ? nil : sharesInstallStats)
      guard sharesInstallStats || !choseInstallStats else { return }
      keepStats(
        SavedInstallStats(
          reportID: UUID(), facts: facts, mode: Self.installStatsMode(plan),
          encrypted: encryptLinuxDisk, linuxBytes: plan.auroraBytes,
          startedAt: installStartedAt, shares: sharesInstallStats ? true : nil))
      statsClock = InstallStatsClock(startedAt: installStartedAt)
    }

    /// Takes up the report of the saved installation that now continues. There
    /// is none after a no, or when its result was already sent or asked about.
    private func restoreStats() {
      sharedStats = environment.savedInstallStats().flatMap {
        try? JSONDecoder().decode(SavedInstallStats.self, from: $0)
      }
      statsClock = sharedStats.map {
        InstallStatsClock(startedAt: $0.startedAt, timesSteps: false)
      }
    }

    private func keepStats(_ stats: SavedInstallStats) {
      sharedStats = stats
      environment.saveInstallStats(try? JSONEncoder().encode(stats))
    }

    private func forgetStats() {
      sharedStats = nil
      statsClock = nil
      environment.saveInstallStats(nil)
    }

    private var failedStatsPhase: InstallStatsPhase? {
      guard case .failed = phase else { return nil }
      return statsClock?.current
    }

    private func failedStats(
      at date: Date, reason: InstallStatsFailureReason
    ) -> SavedInstallStats.Failure? {
      failedStatsPhase.map {
        SavedInstallStats.Failure(phase: $0, reason: reason, endedAt: date)
      }
    }

    /// A failure is the result only when the installation can't continue from
    /// it; otherwise it waits for Try again or Start over.
    private func settleStats(_ failure: SavedInstallStats.Failure?, asks: Bool = true) {
      guard let failure, var stats = sharedStats else { return }
      if recoveryRetryAvailable {
        stats.failure = failure
        keepStats(stats)
        if asks, stats.shares == nil { askAfterFailure(nil) }
      } else {
        reportFailure(failure)
      }
    }

    /// The installation is over: shares the failure, or asks about it.
    private func reportFailure(_ failure: SavedInstallStats.Failure?) {
      guard let failure, let stats = sharedStats else { return }
      if stats.shares == true {
        shareStats(failure, endedAt: failure.endedAt)
      } else {
        askAfterFailure(statsReport(failure, endedAt: failure.endedAt))
      }
    }

    /// `failure` nil means the installer finished.
    private func statsReport(
      _ failure: SavedInstallStats.Failure?, endedAt: Date
    ) -> InstallStatsReport? {
      guard let stats = sharedStats, let clock = statsClock else { return nil }
      return InstallStatsReport(
        facts: stats.facts, mode: stats.mode, encrypted: stats.encrypted,
        linuxBytes: stats.linuxBytes, failedPhase: failure?.phase, failedReason: failure?.reason,
        clock: clock, endedAt: endedAt,
        id: stats.reportID)
    }

    private func shareStats(_ failure: SavedInstallStats.Failure?, endedAt: Date) {
      guard let report = statsReport(failure, endedAt: endedAt) else { return }
      forgetStats()
      send(report)
    }

    /// Sends the installation's one report without holding anything up.
    private func send(_ report: InstallStatsReport) {
      guard !isSimulation, let body = try? report.body() else { return }
      let environment = environment
      installStatsDelivery = Task { await environment.sendInstallStats(body) }
    }

    // MARK: Asking at the end

    /// The installation finished: shows its last page, or first asks whether
    /// to share, so that the question never covers the page's instructions.
    private func finish(_ completion: CompletionDisplay) async {
      let endedAt = Date()
      let finish = await finish(for: completion)
      if case .failed = finish.phase {
        show(finish)
        reportFailure(failedStats(at: endedAt, reason: .other))
      } else if sharedStats?.shares == nil,
        let report = statsReport(nil, endedAt: endedAt)
      {
        heldFinish = finish
        ask(report)
      } else {
        show(finish)
        shareStats(nil, endedAt: endedAt)
      }
    }

    private func show(_ finish: Finish) {
      recoveryAccount = finish.recoveryAccount
      phase = finish.phase
    }

    /// Asks once the error has been on screen for a moment. If the person has
    /// already moved on by then, the installation's next result asks instead.
    /// `report` is nil when the installation can still continue.
    private func askAfterFailure(_ report: InstallStatsReport?) {
      installStatsAsking?.cancel()
      let delay = installStatsFailureDelay
      installStatsAsking = Task { [weak self] in
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled, let self, case .failed = self.phase, !self.isExecuting,
          !self.isBusy, self.credentialSheet.context == nil
        else { return }
        self.ask(report)
      }
    }

    /// The saved record goes as the question appears: if the app closes before
    /// an answer, nothing is sent and nothing asks again.
    private func ask(_ report: InstallStatsReport?) {
      guard let stats = sharedStats else { return }
      environment.saveInstallStats(nil)
      askedReport = report
      installStatsQuestion = InstallStatsQuestion(
        report: report?.readable
          ?? InstallStatsReport.preview(
            facts: stats.facts, mode: stats.mode, encrypted: stats.encrypted,
            linuxBytes: stats.linuxBytes),
        resultIsKnown: report != nil)
    }

    /// The person's answer. Closing the question counts as no.
    public func answerInstallStatsQuestion(shares: Bool) {
      guard installStatsQuestion != nil else { return }
      let report = askedReport
      installStatsQuestion = nil
      askedReport = nil
      sharesInstallStats = shares
      choseInstallStats = true
      if shares, let report {
        forgetStats()
        send(report)
      } else if shares, var stats = sharedStats {
        stats.shares = true
        keepStats(stats)
      } else {
        forgetStats()
      }
      if let finish = heldFinish {
        heldFinish = nil
        show(finish)
      }
    }

    private func cancelStatsQuestion() {
      installStatsAsking?.cancel()
      installStatsAsking = nil
      if installStatsQuestion != nil, askedReport == nil, let stats = sharedStats {
        // Still open: the installation's next result asks again.
        keepStats(stats)
      }
      installStatsQuestion = nil
      askedReport = nil
      heldFinish = nil
    }

    private static func engineFailed(_ error: any Error) -> Bool {
      guard case .engineFailed = error as? EngineXPCSubmissionError else { return false }
      return true
    }

    /// The helper went quiet, so the installation may still finish: neither
    /// result is known, and none is reported.
    private static func leavesResultUnknown(_ error: any Error) -> Bool {
      switch error as? EngineXPCSubmissionError {
      case .connectionFailed, .helperUnresponsive, .emptyResponse: true
      default: error is CancellationError
      }
    }

    private static func stoppedDownload(_ error: any Error) -> Bool {
      let cause = (error as? InstallerPreSubmissionFailure)?.underlying ?? error
      if (cause as? URLError)?.code == .cancelled { return true }
      return cause as? PayloadPrefetchError == .cancelled
    }

    // MARK: Execution

    public func submit(_ authorization: MachineOwnerAuthorization) async {
      guard !isExecuting, let context = credentialSheet.context else {
        return
      }
      await run(context, authorization: authorization)
    }

    /// With `continuing`, the saved job goes on with the password that just
    /// started the helper, so there is no sheet to show as verifying.
    private func run(
      _ context: CredentialSheetContext, authorization: MachineOwnerAuthorization,
      continuing: Bool = false
    ) async {
      switch context.kind {
      case .install, .updateBootLoader:
        guard canStartInstallation else {
          dismissCredentials()
          phase = .failed(
            FailureDisplay(
              headline: PlainLanguage.approvalUnavailable,
              plainDetail:
                "Check again and review the plan. Nothing was approved."
            )
          )
          return
        }
        hasExecutionStarted = true
      case .retryRecoveryAuthorization:
        guard canRetryRecoveryAuthorization else {
          dismissCredentials()
          phase = .failed(
            FailureDisplay(
              headline: PlainLanguage.retryCheckpointUnavailable,
              plainDetail:
                "Not approved. The installation stays stopped."
            )
          )
          return
        }
      case .startHelperToResume:
        guard helperResumeAvailable, !isBusy else {
          dismissCredentials()
          return
        }
        retrySheet = .presented(context.verifying())
        isExecuting = true
        do {
          try await environment.ensureHelper(
            authorization, reenablingSwitchedOff: context.helperSwitchedOff)
        } catch {
          isExecuting = false
          if let submission = error as? EngineXPCSubmissionError,
            submission == .machineOwnerCredentialsRejected
          {
            retrySheet = .presented(context.failed(.credentialsRejected))
            return
          }
          if let setup = error as? InstallerHelperSetupError {
            let sheetError = Self.credentialSheetError(for: setup)
            if sheetError == .helperSwitchedOff {
              helperResumeSwitchedOff = true
            }
            retrySheet = .presented(context.failed(sheetError))
            return
          }
          retrySheet = .hidden
          phase = .failed(PlainLanguage.failure(for: error))
          return
        }
        retrySheet = .hidden
        helperResumeAvailable = false
        helperResumeSwitchedOff = false
        isExecuting = false
        isBusy = true
        let needsOnlyPassword = await resumePendingInstallation(continuing: true)
        isBusy = false
        guard needsOnlyPassword else { return }
        guard canRetryRecoveryAuthorization else {
          await pauseForRecoveryAuthorization()
          return
        }
        await run(
          CredentialSheetContext(kind: .retryRecoveryAuthorization, bindingDigest: ""),
          authorization: authorization, continuing: true)
        return
      }

      operationID = UUID()
      let currentOperation = operationID
      let receivedJournal = SessionJournalBuffer()
      let lastHelperStep = SessionHelperStep()
      let plan = approvedPlan
      if let plan {
        installedAuroraBytes = plan.auroraBytes
      }
      let helper = environment.helperStatus
      // The sheet stays up, locked, while the helper checks the credentials.
      // The Install screen only appears once execution really starts (first
      // journal chunk) or the run ends without one.
      if context.kind != .retryRecoveryAuthorization, let plan {
        phase = .awaitingInstall(plan, helper: helper, sheet: .presented(context.verifying()))
      } else if !continuing {
        retrySheet = .presented(context.verifying())
      }
      journal.reset()
      latestStatusDetailSequence = 0
      journal.preservesStage1 = plan?.preservesStage1 ?? preservingStage1
      journal.updatesBootLoader = context.kind == .updateBootLoader
      installStartedAt = Date()
      cancelStatsQuestion()
      if context.kind == .retryRecoveryAuthorization {
        restoreStats()
      } else {
        beginStats(plan: plan)
      }
      isExecuting = true
      defer { isExecuting = false }

      do {
        // Helper setup comes first: it checks the credentials in the app and
        // installs or replaces the helper, before anything is submitted.
        try await environment.ensureHelper(
          authorization, reenablingSwitchedOff: context.helperSwitchedOff)
        // The app has verified the account. The helper checks it again and
        // then prepares the disk and Apple's files, which can take a while:
        // show that on the install screen instead of a waiting sheet. A late
        // refusal of the credentials reopens the sheet.
        journal.prepare(step: PlainLanguage.installPreparationHandoffStep)
        beginInstallingIfNeeded()
        // Recovery retry revalidates the original helper-owned package. A
        // reopened app has no download to wait for and must not start one.
        // Fresh installs with parallel helper download hand off any verified
        // parts so disk preparation overlaps the remaining download.
        let defersPayloadToHelper =
          context.kind == .install
          && plan.map({ canStartWithCurrentPrefetch(for: $0) && prefetchState != .verified })
            == true
        if defersPayloadToHelper {
          // Stop watching before handing off to the helper, so pausing the
          // app-side prefetch does not mark the UI download state as failed.
          forgetPrefetchWatcher()
        } else if context.kind != .retryRecoveryAuthorization, prefetchState != .verified {
          // Submitting an install confirms downloading even if a hotspot
          // dropped during helper setup and returns before any byte arrived.
          environment.approveMeteredPayloadPrefetch()
          try await environment.waitUntilPayloadVerified()
          prefetchState = .verified
        }
        let completion = try await environment.execute(
          operation: context.kind,
          authorization: authorization,
          encryptLinuxDisk: encryptLinuxDisk,
          bootMode: plan.map { $0.preservesStage1 || $0.updatesBootLoader ? .dualBoot : bootMode }
            ?? .dualBoot,
          journal: { [weak self] chunk in
            receivedJournal.append(chunk)
            Task { @MainActor in
              guard let self, self.operationID == currentOperation else { return }
              self.drainJournal(receivedJournal)
            }
          },
          preparation: { [weak self] step in
            lastHelperStep.set(step)
            Task { @MainActor in
              guard let self, self.operationID == currentOperation else { return }
              self.journal.prepare(helperStep: step)
              self.showPreparation()
            }
          },
          statusDetail: makeStatusDetailHandler(operation: currentOperation)
        )
        guard operationID == currentOperation else { return }
        drainJournal(receivedJournal)
        operationID = UUID()
        recoveryRetryAvailable = false
        beginInstallingIfNeeded()
        await finish(completion)
      } catch {
        drainJournal(receivedJournal)
        operationID = UUID()
        let reason = failureReason(error, lastHelperStep)
        handleExecutionFailure(error, context: context, plan: plan, helper: helper)
        var failure: SavedInstallStats.Failure?
        if context.kind == .retryRecoveryAuthorization {
          // Anything else leaves the saved job as it was, to try again.
          if Self.engineFailed(error) { failure = failedStats(at: Date(), reason: reason) }
        } else if case .failed = phase {
          if Self.stoppedDownload(error) {
            // The person stopped it before anything ran: not a result.
            forgetStats()
          } else if !Self.leavesResultUnknown(error) {
            failure = failedStats(at: Date(), reason: reason)
          }
        } else {
          // The password sheet is open again: nothing ran.
          forgetStats()
        }
        await refreshPendingOptions(after: error)
        // Waiting for the password again is a pause, not a result to ask about.
        settleStats(
          failure,
          asks: error as? EngineXPCSubmissionError != .recoveryAuthorizationFailed)
      }
    }

    /// Builds a thread-safe `statusDetail` callback bound to `operation` that
    /// assigns a strictly increasing sequence number before hopping to the main actor.
    private func makeStatusDetailHandler(operation: UUID) -> @Sendable (String?) -> Void {
      latestStatusDetailSequence = 0
      let sequencer = SessionStatusDetailSequencer()
      return { [weak self] detail in
        let sequence = sequencer.next()
        Task { @MainActor in
          guard let self else { return }
          self.applyStatusDetail(detail, sequence: sequence, operation: operation)
        }
      }
    }

    /// Applies a sequenced `statusDetail` update when it belongs to the active
    /// operation and is newer than the last applied update.
    func applyStatusDetail(_ detail: String?, sequence: UInt64, operation: UUID) {
      guard operationID == operation, sequence > latestStatusDetailSequence else { return }
      latestStatusDetailSequence = sequence
      journal.updateStatusDetail(detail)
      showPreparation()
    }

    /// Why the run stopped. Also moves the Install screen on to the helper's
    /// last step, whose own update may still be waiting for the main actor.
    private func failureReason(
      _ error: any Error, _ lastStep: SessionHelperStep
    ) -> InstallStatsFailureReason {
      let step = lastStep.value
      if let step {
        journal.prepare(helperStep: step)
        showPreparation()
      }
      return InstallStatsFailureReason(error: error, helperStep: step)
    }

    /// Shows the preparation's current step on the Install screen.
    private func showPreparation() {
      guard case .installing = phase else { return }
      phase = .installing(journal.display(startedAt: installStartedAt))
    }

    /// Leaves the credential sheet behind and shows the Install screen. Safe
    /// to call more than once.
    private func beginInstallingIfNeeded() {
      retrySheet = .hidden
      if case .installing = phase {
        return
      }
      phase = .installing(journal.display(startedAt: installStartedAt))
    }

    private static func credentialSheetError(
      for setup: InstallerHelperSetupError
    ) -> CredentialSheetError {
      switch setup {
      case .cancelled: .helperSetupCancelled
      case .switchedOff: .helperSwitchedOff
      case .busy: .helperBusy
      case .notAdministrator: .notAdministrator
      case .unavailable, .failed: .helperSetupFailed
      }
    }

    private func handleExecutionFailure(
      _ error: any Error,
      context: CredentialSheetContext,
      plan: PlanDisplay?,
      helper: HelperDisplay
    ) {
      if error is InstallerPreSubmissionFailure {
        if context.kind != .retryRecoveryAuthorization {
          hasExecutionStarted = false
          environment.discardApproval()
          recoveryRetryAvailable = false
        }
        retrySheet = .hidden
        phase = .failed(
          PlainLanguage.failure(for: error, retryRecoveryAvailable: recoveryRetryAvailable))
        return
      }

      if let submission = error as? EngineXPCSubmissionError,
        submission == .machineOwnerCredentialsRejected
      {
        // The helper validates the machine-owner credentials before it imports
        // the package or starts the engine, so no execution began: this is the
        // only case that releases the one-shot latch, and it reopens the sheet
        // instead of failing the run.
        if context.kind != .retryRecoveryAuthorization {
          hasExecutionStarted = false
        }
        let rejected = context.failed(.credentialsRejected)
        if context.kind != .retryRecoveryAuthorization, let plan {
          phase = .awaitingInstall(
            plan,
            helper: helper,
            sheet: .presented(rejected)
          )
          if prefetchState != .verified {
            startPrefetchIfNeeded()
          }
        } else {
          retrySheet = .presented(rejected)
          phase = .failed(
            PlainLanguage.failure(
              for: error,
              retryRecoveryAvailable: recoveryRetryAvailable
            )
          )
        }
        return
      }

      if let setup = error as? InstallerHelperSetupError {
        // Helper setup runs before anything is submitted, so no execution
        // began. Like rejected credentials, this releases the latch and
        // reopens the sheet so the person can try again.
        if context.kind != .retryRecoveryAuthorization {
          hasExecutionStarted = false
        }
        let sheetError = Self.credentialSheetError(for: setup)
        let reopened = context.failed(sheetError)
        if context.kind != .retryRecoveryAuthorization, let plan {
          phase = .awaitingInstall(plan, helper: helper, sheet: .presented(reopened))
        } else {
          retrySheet = .presented(reopened)
          // A job that went on without a sheet already shows as installing.
          if case .installing = phase {
            phase = .failed(
              PlainLanguage.failure(
                for: EngineXPCSubmissionError.recoveryAuthorizationFailed,
                retryRecoveryAvailable: recoveryRetryAvailable))
          }
        }
        return
      }

      if context.kind != .retryRecoveryAuthorization,
        case .engineFailed(let notice) = error as? EngineXPCSubmissionError,
        notice.diskUnchanged
      {
        // The helper derived this from the run's root-owned journal, not from
        // engine output: no event, checkpoint or completion was recorded, so
        // no disk mutation began. The latch may be released, as for rejected
        // credentials; any new attempt still needs a new reviewed plan.
        hasExecutionStarted = false
        refusedPlan = plan
      }
      if restoredRecoveryRetry, error as? EngineXPCSubmissionError == .notSubmitted {
        recoveryRetryAvailable = true
        phase = .failed(
          PlainLanguage.failure(
            for: EngineXPCSubmissionError.recoveryAuthorizationFailed, retryRecoveryAvailable: true)
        )
        return
      }
      beginInstallingIfNeeded()
      recoveryRetryAvailable = RecoveryAuthorizationRetryPolicy.isEligible(
        after: error
      )
      phase = .failed(
        PlainLanguage.failure(
          for: error,
          retryRecoveryAvailable: recoveryRetryAvailable
        )
      )
    }

    /// Retain the handoff even when another app rejects shutdown. A successful
    /// Apple Event dispatch is not proof that macOS has shut down.
    @discardableResult
    public func shutDown() -> Bool {
      guard case .awaitingRecovery = phase else { return false }
      let accepted = environment.requestShutdown()
      shutdownMessage =
        isSimulation
        ? (accepted
          ? "Simulation complete: shutdown would begin now. Your Mac stays on."
          : "Simulated shutdown failed. You can still use the setup steps below.")
        : (accepted
          ? "Shutting down. If another app stops it, save your work and choose Apple menu → Shut Down."
          : "Your Mac couldn’t shut down. Save your work, then choose Apple menu → Shut Down. Keep the steps above handy.")
      return accepted
    }

    /// The native completion is emitted only after startup selection and its
    /// readback succeed. Do not offer a restart for a Recovery handoff.
    @discardableResult
    public func restartInstalledSystem() -> Bool {
      guard case .done(let completion) = phase,
        completion.nextAction == .verifyInstalledSystem
      else { return false }
      let accepted = environment.requestRestart()
      restartMessage =
        isSimulation
        ? "Simulation complete: restart would begin now. Your Mac stays on."
        : (accepted
          ? "Restarting. If another app stops it, save your work and choose Apple menu → Restart."
          : "Your Mac couldn’t restart. Save your work, then choose Apple menu → Restart.")
      return accepted
    }

    public func prepareRecoveryAccount(username: String, password: Data) async throws {
      guard !isBusy, let ticket = recoveryAccount?.ticket else { return }
      isBusy = true
      defer { isBusy = false }
      recoveryAccount = try await environment.prepareRecoveryAccount(
        ticket: ticket, username: username, password: password)
    }

    public func finalizeRecoveryAccount(password: Data) async throws {
      guard !isBusy, let ticket = recoveryAccount?.ticket else { return }
      isBusy = true
      defer { isBusy = false }
      recoveryAccount = try await environment.finalizeRecoveryAccount(
        ticket: ticket, password: password)
    }

    public func openStartupDisk() -> Bool { environment.openStartupDisk() }

    public var powerButtonGuide: MacPowerButtonGuide { lastHost?.powerButtonGuide ?? .generic }

    public func prepareRecoveryHandoffAndShutdown(
      choosingStartupDisk: MachineOwnerAuthorization? = nil
    ) async throws -> Bool {
      guard !isBusy else { return false }
      isBusy = true
      defer { isBusy = false }
      let originalTarget = recoveryAccount?.target
      guard let refreshed = try await environment.inspectRecoveryAccount(),
        let target = refreshed.target, let ticket = refreshed.ticket
      else {
        throw AccountSetupFailure(
          "No finished installation is on the disk. Install again before you shut down."
        )
      }
      if let originalTarget, originalTarget != target {
        throw AccountSetupFailure("The Recovery target changed. Check this Mac again.")
      }
      let reply = try await environment.prepareRecoveryHandoff(
        ticket: ticket, choosingStartupDisk: choosingStartupDisk)
      guard reply.target == target, reply.ticket == ticket else {
        throw AccountSetupFailure("The Recovery target changed. Check this Mac again.")
      }
      recoveryAccount = reply
      return environment.requestShutdown()
    }

    /// What the session shows once the installation is over.
    private struct Finish {
      var phase: InstallerSessionPhase
      var recoveryAccount: RecoveryAccountReply?
    }

    private func finish(for completion: CompletionDisplay) async -> Finish {
      var recoveryAccount = self.recoveryAccount
      let phase: InstallerSessionPhase
      switch completion.nextAction {
      case .enterRecovery where updatingBootLoader:
        // The helper already armed this installation's Recovery and chose it as
        // the startup disk; no account handoff applies to an existing install.
        recoveryAccount = nil
        if let handoff = completion.handoff {
          let name = preservedSource.flatMap { lastHost?.diskLayout?.row($0)?.name } ?? "Aurora"
          phase = .awaitingRecovery(
            HandoffDisplay(
              headline: handoff.headline,
              steps: PlainLanguage.bootLoaderUpdateRecoverySteps(volumeName: name),
              warning: handoff.warning))
        } else {
          phase = .done(completion)
        }
      case .enterRecovery, .attachInstallationMedia:
        if let handoff = completion.handoff {
          if isSimulation {
            return Finish(phase: .awaitingRecovery(handoff), recoveryAccount: recoveryAccount)
          }
          do {
            if let found = try await environment.inspectRecoveryAccount(),
              found.target != nil, found.ticket != nil
            {
              recoveryAccount = found
            } else if await environment.probeHelperStatus().isCurrent {
              throw AccountSetupFailure(
                "The completion record doesn’t match an installation on the disk. It may be from a removed installation. Install again."
              )
            } else {
              // No helper was there to look. Shutting down inspects again.
              recoveryAccount = nil
            }
            phase = .awaitingRecovery(
              resolvedHandoff(
                handoff, nextAction: completion.nextAction, account: recoveryAccount))
          } catch let error where Self.helperUnavailable(error) {
            // The installation finished. The helper that checks it is only
            // retiring, being replaced or busy, which is no failure of the
            // installation; shutting down inspects it again.
            recoveryAccount = nil
            phase = .awaitingRecovery(
              resolvedHandoff(
                handoff, nextAction: completion.nextAction, account: recoveryAccount))
          } catch {
            recoveryAccount = nil
            phase = .failed(
              FailureDisplay(
                headline: "Couldn’t verify the installation",
                plainDetail: error.localizedDescription,
                remedy: "Choose Check again before you continue."))
          }
        } else {
          phase = .done(completion)
        }
      case .verifyInstalledSystem, .continueInstallation:
        phase = .done(completion)
      case .manualRecovery:
        phase = .failed(
          FailureDisplay(
            headline: "Something went wrong",
            plainDetail: PlainLanguage.nextActionMessage(.manualRecovery),
            remedy: "Check Completed steps before you continue."
          )
        )
      }
      return Finish(phase: phase, recoveryAccount: recoveryAccount)
    }

    private func resolvedHandoff(
      _ handoff: HandoffDisplay, nextAction: InstallerNextAction, account: RecoveryAccountReply?
    ) -> HandoffDisplay {
      guard nextAction == .enterRecovery,
        account?.target != nil || installedAuroraBytes != nil
      else {
        return handoff
      }
      return HandoffDisplay(
        headline: handoff.headline,
        steps: PlainLanguage.recoverySteps(
          for: [], volumeName: recoveryTargetVolumeName(for: account),
          targetDetail: recoveryTargetDetail(for: account)),
        warning: handoff.warning)
    }

    /// The helper can't take a request right now: it is retiring after a
    /// completed operation, being replaced, busy, or can't be reached.
    static func helperUnavailable(_ error: any Error) -> Bool {
      let states: [ClosedEngineHelperError] = [.retiring, .beingReplaced, .busy]
      if let helper = error as? ClosedEngineHelperError { return states.contains(helper) }
      switch error as? EngineXPCSubmissionError {
      case .connectionFailed, .helperUnresponsive:
        return true
      case .helperRejected(let domain, let code):
        return states.contains { state in
          let known = state as NSError
          return known.domain == domain && known.code == code
        }
      default:
        return false
      }
    }

    private func drainJournal(_ buffer: SessionJournalBuffer) {
      for chunk in buffer.takeAll() { consumeJournal(chunk) }
    }

    private func consumeJournal(_ chunk: Data) {
      if credentialSheet.context?.isVerifying == true {
        // The helper accepted the credentials and the engine has started.
        beginInstallingIfNeeded()
      }
      guard case .installing = phase else {
        return
      }
      journal.consume(chunk)
      phase = .installing(journal.display(startedAt: installStartedAt))
    }

    private var approvedPlan: PlanDisplay? {
      guard case .awaitingInstall(let plan, _, _) = phase else {
        return nil
      }
      return plan
    }

    public func cancelPrefetchOnQuit() {
      if !hasExecutionStarted && !isExecuting {
        operationID = UUID()
        pendingPreparation = nil
        preparationTask?.cancel()
        environment.cancelPlanPreparation()
      }
      environment.cancelPayloadPrefetchOnQuit()
      if prefetchState != .verified {
        prefetchState = .cancelled
      }
    }

    private func startPrefetchIfNeeded() {
      guard environment.payloadPrefetchRequired else {
        prefetchState = .verified
        return
      }
      if case .verified = prefetchState {
        return
      }
      guard !isObservingPrefetch else { return }
      isObservingPrefetch = true
      let currentPrefetch = UUID()
      prefetchID = currentPrefetch
      prefetchWatcher = Task { @MainActor in
        defer {
          if self.prefetchID == currentPrefetch { self.isObservingPrefetch = false }
        }
        do {
          try await environment.prefetchPayload { [weak self] state in
            Task { @MainActor in
              // A progress hop queued behind completion must not undo it.
              guard let self, self.prefetchID == currentPrefetch, self.isObservingPrefetch
              else { return }
              self.prefetchState = state
            }
          }
          guard self.prefetchID == currentPrefetch else { return }
          prefetchState = .verified
        } catch {
          guard self.prefetchID == currentPrefetch else { return }
          prefetchState = .failed(PayloadPrefetchFailure.reason(for: error))
        }
      }
    }

    /// Whether the failed strip offers Try again: only on the plan screens,
    /// before anything has run.
    public var canRetryPrefetch: Bool {
      guard case .failed = prefetchState, !isBusy, !isExecuting, !hasExecutionStarted
      else { return false }
      switch phase {
      case .planReview, .awaitingInstall:
        return true
      default:
        return false
      }
    }

    /// Whether the metered-connection notice offers Download now: only on the
    /// plan screens, before anything has run.
    public var canApproveMeteredPrefetch: Bool {
      guard case .awaitingMeteredConfirmation = prefetchState,
        !isBusy, !isExecuting, !hasExecutionStarted
      else { return false }
      switch phase {
      case .planReview, .awaitingInstall:
        return true
      default:
        return false
      }
    }

    /// Confirms background payload download over a hotspot or metered path.
    public func approveMeteredPrefetch() {
      guard canApproveMeteredPrefetch else { return }
      environment.approveMeteredPayloadPrefetch()
    }

    /// Restarts a failed payload download for the same plan. The payload does
    /// not depend on the plan's size, so the approval stays valid.
    public func retryPrefetch() {
      guard canRetryPrefetch else { return }
      environment.restartPayloadPrefetch()
      forgetPrefetchWatcher()
      startPrefetchIfNeeded()
    }

    private func forgetPrefetchWatcher() {
      prefetchWatcher?.cancel()
      prefetchWatcher = nil
      prefetchID = UUID()
      isObservingPrefetch = false
      prefetchState = environment.payloadPrefetchRequired ? .idle : .verified
    }

    private func stopPrefetch() {
      forgetPrefetchWatcher()
      environment.cancelPayloadPrefetch()
    }

    // MARK: Reset cascades

    /// Mirrors the field resets of `inspectThisMac()`: no approval, plan,
    /// progress, latch, or credential state may survive a re-inspection.
    private func resetForInspection() {
      cancelStatsQuestion()
      environment.cancelPlanPreparation()
      planNeedsCheck = false
      draftAllocationBytes = nil
      installedAuroraBytes = nil
      isEditingSize = false
      shutdownMessage = nil
      restartMessage = nil
      allocationNotice = nil
      stagingProgress = [:]
      journal.reset()
      latestStatusDetailSequence = 0
      retrySheet = .hidden
      hasExecutionStarted = false
      recoveryRetryAvailable = false
      startOverAvailable = false
      startOverMessage = nil
      helperResumeAvailable = false
      helperResumeSwitchedOff = false
      isExecuting = false
      lastHost = nil
      layoutListsRecoveryTarget = false
      preservingStage1 = false
      planTarget = nil
      preservedSource = nil
      updatingBootLoader = false
      existingInstallationChannel = nil
      refusedPlan = nil
      encryptLinuxDisk = allowsEncryption
      environment.setEncryptLinuxDisk(allowsEncryption)
      bootMode = .dualBoot
      stopPrefetch()
    }

    /// Mirrors the field resets of `prepareSignedPlan()`. A size change keeps
    /// the payload download: the payload does not depend on the size, and the
    /// environment reuses an in-flight download of the same digest.
    private func resetForPlanPreparation(keepingPrefetch: Bool) {
      isEditingSize = false
      environment.discardApproval()
      stagingProgress = [:]
      journal.reset()
      latestStatusDetailSequence = 0
      retrySheet = .hidden
      hasExecutionStarted = false
      recoveryRetryAvailable = false
      startOverAvailable = false
      startOverMessage = nil
      helperResumeAvailable = false
      helperResumeSwitchedOff = false
      isExecuting = false
      refusedPlan = nil
      if !keepingPrefetch {
        stopPrefetch()
      }
    }
  }
  /// Receipt is synchronous even when UI delivery needs a main-actor hop.
  /// Draining at completion preserves the final checkpoint before the reply.
  private final class SessionJournalBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data] = []
    func append(_ chunk: Data) { lock.withLock { chunks.append(chunk) } }
    func takeAll() -> [Data] {
      lock.withLock {
        defer { chunks.removeAll(keepingCapacity: true) }
        return chunks
      }
    }
  }
  /// The last preparation step the helper reported, kept as it arrives. Smaller
  /// steps inside one don't replace it.
  private final class SessionHelperStep: @unchecked Sendable {
    private let lock = NSLock()
    private var step: String?
    func set(_ value: String) {
      guard PlainLanguage.installPreparationStep(forHelperStep: value) != nil else { return }
      lock.withLock { step = value }
    }
    var value: String? { lock.withLock { step } }
  }
  /// Assigns strictly increasing per-operation sequence numbers synchronously on
  /// callback threads so out-of-order main-actor tasks drop stale status details.
  final class SessionStatusDetailSequencer: @unchecked Sendable {
    private let lock = NSLock()
    private var sequence: UInt64 = 0

    func next() -> UInt64 {
      lock.withLock {
        sequence += 1
        return sequence
      }
    }
  }
#endif
