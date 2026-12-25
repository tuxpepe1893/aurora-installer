#if os(macOS)
  import Foundation
  import AuroraAppleInstallerTrustCore
  import RecoveryAccountCore

  /// Everything a screen renders, derived once by the environment from the
  /// retained trust objects. Display models are render-only: no approval,
  /// confirmation, or execution value is ever rebuilt from them.
  public struct HostDisplay: Equatable, Sendable {
    /// The header line: chip and free space, e.g. "Apple M1 Pro · 464 GB free".
    public let chipAndSpace: String
    /// The header's chip and free space alone, without what Aurora could
    /// take, so the page can name the size the owner chose instead.
    public let chipAndFreeSpace: String
    public let supported: Bool
    public let powerButtonGuide: MacPowerButtonGuide
    /// Why this Mac cannot install right now, when `supported` is false.
    public let blockingReason: String?
    /// Aurora installs the inspection found on the disk. Known before any
    /// download, from the bundled validation engine's inventory; the session
    /// refuses to go further when this is not empty.
    public let existingInstalls: [ExistingInstallDisplay]
    /// Why the bundled engine's inventory cannot hold Aurora. Known before
    /// any download; the session stops here instead of fetching a release
    /// that could not be installed.
    public let spaceShortfall: InstallerAllocationRecommendationError?
    /// Set when the Mac model itself is what blocks installation: its device
    /// identifier (`apple,j504`), its model identifier (`Mac15,3`), and the
    /// device identifiers the signed catalog admits when it could be read.
    public let unsupportedModel: UnsupportedModelDisplay?
    /// Every installation and free space on the disk. When it is complex the
    /// session shows the Partitions screen instead of today's single-macOS
    /// flow. Nil when the disk could not be described.
    public let diskLayout: DiskLayoutDisplay?

    public init(
      chipAndSpace: String,
      chipAndFreeSpace: String? = nil,
      supported: Bool,
      blockingReason: String? = nil,
      existingInstalls: [ExistingInstallDisplay] = [],
      spaceShortfall: InstallerAllocationRecommendationError? = nil,
      unsupportedModel: UnsupportedModelDisplay? = nil,
      powerButtonGuide: MacPowerButtonGuide = .generic,
      diskLayout: DiskLayoutDisplay? = nil
    ) {
      self.diskLayout = diskLayout
      self.chipAndSpace = chipAndSpace
      self.chipAndFreeSpace = chipAndFreeSpace ?? chipAndSpace
      self.supported = supported
      self.powerButtonGuide = powerButtonGuide
      self.blockingReason = blockingReason
      self.existingInstalls = existingInstalls
      self.spaceShortfall = spaceShortfall
      self.unsupportedModel = unsupportedModel
    }

    /// The header line. Before the owner chooses a size it says the most
    /// Aurora could take; afterwards it names the size they chose.
    public func header(chosenAuroraBytes: UInt64?) -> String {
      guard let chosenAuroraBytes else { return chipAndSpace }
      return "\(chipAndFreeSpace) · \(PlainLanguage.bytes(chosenAuroraBytes)) for Aurora"
    }
  }

  public struct UnsupportedModelDisplay: Equatable, Sendable {
    public let deviceIdentifier: String
    public let modelIdentifier: String?
    /// Nil when the signed catalog could not be fetched or verified.
    public let supportedDeviceIdentifiers: [String]?

    public init(
      deviceIdentifier: String,
      modelIdentifier: String?,
      supportedDeviceIdentifiers: [String]?
    ) {
      self.deviceIdentifier = deviceIdentifier
      self.modelIdentifier = modelIdentifier
      self.supportedDeviceIdentifiers = supportedDeviceIdentifiers
    }
  }

  public struct PlanFactRow: Equatable, Sendable, Identifiable {
    public let label: String
    public let value: String
    public let isMonospaced: Bool

    public var id: String { label }

    public init(label: String, value: String, isMonospaced: Bool = false) {
      self.label = label
      self.value = value
      self.isMonospaced = isMonospaced
    }
  }

  /// One existing Aurora install the pinned engine found on this Mac.
  public struct ExistingInstallDisplay: Equatable, Sendable, Identifiable {
    public let sourceIdentifier: String
    public let sizeDescription: String
    /// Only the startup container an unfinished installation left; it can be
    /// erased but not reset.
    public let partial: Bool

    public var id: String { sourceIdentifier }

    public init(sourceIdentifier: String, sizeDescription: String, partial: Bool = false) {
      self.sourceIdentifier = sourceIdentifier
      self.sizeDescription = sizeDescription
      self.partial = partial
    }
  }

  /// Plan preparation either yields a reviewable plan or reports the
  /// existing installs it found, which the session refuses. Nothing is
  /// approved or executed from either value.
  public enum PlanPreparationDisplay: Equatable, Sendable {
    case plan(PlanDisplay)
    case existingInstallChoice([ExistingInstallDisplay])
  }

  public enum PlanAllocationSource: Equatable, Sendable {
    case macOSResize
    case otherContainerResize
    case freeExtent
    case preservedInstall
  }

  public struct PlanDisplay: Equatable, Sendable {
    public let diskTotalBytes: UInt64
    public let auroraBytes: UInt64
    public let bindingDigest: String
    public let minimumBytes: UInt64
    public let maximumBytes: UInt64
    public let releaseDescription: String
    public let targetDescription: String
    public let fixedMacOSBytes: UInt64?
    public let allocationSource: PlanAllocationSource
    public let baselineMacOSBytes: UInt64
    public let baselineOtherAllocatedBytes: UInt64
    /// Fresh APFS free space after reserving remaining staging and handoff copies.
    public let macOSFreeBeforeAllocationBytes: UInt64?
    public let recommendedAuroraBytes: UInt64?
    public static let recommendedMacOSFreeBytes: UInt64 = 38_000_000_000
    /// Whether the user may choose Aurora's size. Only a resize has a size to
    /// choose: a free extent, a replacement and a preserved reinstall each
    /// use one exact extent, so there is nothing to drag or edit.
    public let isResizable: Bool
    public var preservesStage1: Bool { allocationSource == .preservedInstall }
    /// This plan's installation gets only a new boot loader; nothing is reinstalled.
    public private(set) var updatesBootLoader = false
    /// One line while a developer's macOS stub override is in effect.
    public var stubOverrideNote: String?
    /// True when this plan writes the Developer-mode `aura-proxy` marker and
    /// permits a USB host proxy window at Stage 1.
    public var permitsHostProxy = false

    /// The same reset plan, used to update only the installation's boot loader.
    public func forBootLoaderUpdate() -> PlanDisplay {
      var plan = self
      plan.updatesBootLoader = preservesStage1
      return plan
    }

    public init(
      diskTotalBytes: UInt64,
      auroraBytes: UInt64,
      bindingDigest: String,
      isResizable: Bool = true,
      minimumBytes: UInt64? = nil,
      maximumBytes: UInt64? = nil,
      releaseDescription: String = "Verified release",
      targetDescription: String = "Internal storage",
      fixedMacOSBytes: UInt64? = nil,
      macOSFreeBeforeAllocationBytes: UInt64? = nil,
      recommendedAuroraBytes: UInt64? = nil,
      allocationSource: PlanAllocationSource? = nil,
      baselineMacOSBytes: UInt64? = nil,
      otherAllocatedBytes: UInt64 = 0
    ) {
      self.diskTotalBytes = diskTotalBytes
      self.auroraBytes = auroraBytes
      self.bindingDigest = bindingDigest
      self.minimumBytes = minimumBytes ?? auroraBytes
      self.maximumBytes = maximumBytes ?? auroraBytes
      self.releaseDescription = releaseDescription
      self.targetDescription = targetDescription
      self.fixedMacOSBytes = fixedMacOSBytes
      self.allocationSource =
        allocationSource ?? (fixedMacOSBytes == nil ? .macOSResize : .freeExtent)
      self.baselineOtherAllocatedBytes = min(otherAllocatedBytes, diskTotalBytes)
      self.baselineMacOSBytes = min(
        baselineMacOSBytes ?? fixedMacOSBytes
          ?? (diskTotalBytes - self.baselineOtherAllocatedBytes),
        diskTotalBytes - self.baselineOtherAllocatedBytes)
      self.macOSFreeBeforeAllocationBytes = macOSFreeBeforeAllocationBytes
      self.recommendedAuroraBytes = recommendedAuroraBytes
      self.isResizable = isResizable && self.minimumBytes < self.maximumBytes
    }
  }

  extension PlanDisplay {
    /// A chosen free extent's plan, read-only: what goes where. Nil when the
    /// person chooses a size.
    public var fixedExtentSummary: String? {
      guard allocationSource == .freeExtent, !isResizable else { return nil }
      return
        "Aurora uses all \(PlainLanguage.bytes(auroraBytes)) of this free space. macOS stays \(PlainLanguage.bytes(baselineMacOSBytes)) and isn’t changed."
    }

    /// Shared by the bar, its accessibility value, and the visible warning.
    public func macOSSpaceCaution(for allocation: UInt64) -> String? {
      guard allocationSource == .macOSResize, let free = macOSFreeBeforeAllocationBytes else {
        return nil
      }
      let remaining = free - min(free, allocation)
      guard remaining < Self.recommendedMacOSFreeBytes else { return nil }
      return
        "macOS will have about \(remaining / 1_000_000_000) GB free, less than the recommended 38 GB. You may need to free up space in macOS before an update will install."
    }

    public func spaceCautions(for allocation: UInt64) -> [String] {
      var cautions = macOSSpaceCaution(for: allocation).map { [$0] } ?? []
      if let recommended = recommendedAuroraBytes, allocation < recommended {
        if allocation <= minimumBytes {
          cautions.append(
            "Aurora will use its minimum size, \(PlainLanguage.bytes(allocation)), leaving little room for updates and snapshots."
          )
        } else {
          cautions.append(
            "Aurora will use \(PlainLanguage.bytes(allocation)), less than the recommended \(PlainLanguage.bytes(recommended)), leaving limited room for updates and snapshots."
          )
        }
      }
      return cautions
    }

    public func macOSBytes(for allocation: UInt64) -> UInt64 {
      allocationSource == .macOSResize
        ? baselineMacOSBytes - min(baselineMacOSBytes, allocation) : baselineMacOSBytes
    }
    public func otherAllocatedBytes(for allocation: UInt64) -> UInt64 {
      allocationSource == .otherContainerResize
        ? baselineOtherAllocatedBytes - min(baselineOtherAllocatedBytes, allocation)
        : baselineOtherAllocatedBytes
    }
    public func unallocatedBytes(for allocation: UInt64) -> UInt64 {
      let remaining = diskTotalBytes - min(diskTotalBytes, macOSBytes(for: allocation))
      let afterOther = remaining - min(remaining, otherAllocatedBytes(for: allocation))
      return afterOther - min(afterOther, allocation)
    }
  }

  public struct HelperDisplay: Equatable, Sendable {
    public let status: InstallerHelperStatus
    /// This build can install the helper itself when the person authorizes.
    /// Builds without it rely on the installer package having done so.
    public let canInstall: Bool

    /// The privileged helper is in place.
    public var isCurrent: Bool { status == .current }

    /// Installation may be authorized: the helper is in place, or it will be
    /// installed with the credentials the person types.
    public var isReady: Bool { isCurrent || canInstall }

    /// The person switched the helper off in Login Items, and this build can
    /// turn it back on if they choose to.
    public var canTurnBackOn: Bool { canInstall && status == .disabled }

    public init(status: InstallerHelperStatus, canInstall: Bool = false) {
      self.status = status
      self.canInstall = canInstall
    }
  }

  /// Why the helper could not be made ready for the action the person
  /// authorized. Nothing touched the disk.
  public enum InstallerHelperSetupError: Error, Equatable, Sendable {
    /// The person cancelled macOS's administrator dialog, or macOS refused.
    case cancelled
    /// The helper is switched off in Login Items.
    case switchedOff
    /// The helper is busy with another job, for example another user's.
    case busy
    /// The account is not an administrator, and the helper needs installing.
    case notAdministrator
    /// This build cannot install the helper, and none is in place.
    case unavailable
    /// The message is for diagnostics only.
    case failed(String)
  }

  /// One artifact row on the preparing screen, fed by
  /// `ArtifactStagingProgress` events keyed by role.
  public struct AssetProgressRow: Equatable, Sendable, Identifiable {
    public let role: String
    public let fileName: String
    public let bytesCompleted: UInt64
    public let totalBytes: UInt64
    public let phase: ArtifactStagingProgress.Phase
    public let partIndex: Int?
    public let partCount: Int?

    public var id: String { role }

    public init(
      role: String,
      fileName: String,
      bytesCompleted: UInt64,
      totalBytes: UInt64,
      phase: ArtifactStagingProgress.Phase,
      partIndex: Int? = nil,
      partCount: Int? = nil
    ) {
      self.role = role
      self.fileName = fileName
      self.bytesCompleted = bytesCompleted
      self.totalBytes = totalBytes
      self.phase = phase
      self.partIndex = partIndex
      self.partCount = partCount
    }

    public init(_ progress: ArtifactStagingProgress) {
      self.init(
        role: progress.role,
        fileName: progress.fileName,
        bytesCompleted: progress.bytesCompleted,
        totalBytes: progress.totalBytes,
        phase: progress.phase,
        partIndex: progress.partIndex,
        partCount: progress.partCount
      )
    }

    /// The rows for a set of staging events keyed by role, in role order.
    public static func rows(
      from progress: [String: ArtifactStagingProgress]
    ) -> [AssetProgressRow] {
      progress.values
        .sorted { $0.role < $1.role }
        .map(AssetProgressRow.init)
    }
  }

  public struct AssetProgressUpdate: Equatable, Sendable {
    public enum Stage: String, Equatable, Sendable {
      case fetchingCatalog
      case downloading
      case inspectingEngine
      case planning
    }

    public let stage: Stage
    public let rows: [AssetProgressRow]

    public init(stage: Stage, rows: [AssetProgressRow] = []) {
      self.stage = stage
      self.rows = rows
    }
  }

  public struct JournalFeedLine: Equatable, Sendable, Identifiable {
    public enum Kind: String, Equatable, Sendable {
      case event
      case checkpoint
      case completion
    }

    public let id: Int
    public let kind: Kind
    public let text: String

    public init(id: Int, kind: Kind, text: String) {
      self.id = id
      self.kind = kind
      self.text = text
    }
  }

  public struct InstallProgressDisplay: Equatable, Sendable {
    public let phaseTitle: String
    /// Every step of the run, from the first check to the last stage. The
    /// list is fixed for the whole run.
    public let stepLabels: [String]
    /// The step under way; every step before it is done.
    public let stepIndex: Int
    /// 1 for each step that is done, otherwise 0.
    public let stepFractions: [Double]
    public let feed: [JournalFeedLine]
    public let degraded: Bool
    public let startedAt: Date
    /// Short live status detail under the active step, when reported by the
    /// helper (such as APFS container resize progress).
    public let statusDetail: String?
    /// When the active APFS preparation step ("Making room on the disk") began.
    public let makingRoomStartedAt: Date?

    public init(
      phaseTitle: String,
      stepIndex: Int,
      stepFractions: [Double],
      stepLabels: [String],
      feed: [JournalFeedLine],
      degraded: Bool,
      startedAt: Date,
      statusDetail: String? = nil,
      makingRoomStartedAt: Date? = nil
    ) {
      self.phaseTitle = phaseTitle
      self.stepIndex = stepIndex
      self.stepFractions = stepFractions
      self.stepLabels = stepLabels
      self.feed = feed
      self.degraded = degraded
      self.startedAt = startedAt
      self.statusDetail = statusDetail
      self.makingRoomStartedAt = makingRoomStartedAt
    }

    /// Whether the active step is making room on the disk (APFS preparation).
    public var isMakingRoomOnDisk: Bool {
      guard stepLabels.indices.contains(stepIndex) else { return false }
      let completed = stepFractions.indices.contains(stepIndex) && stepFractions[stepIndex] >= 1
      return !completed && stepLabels[stepIndex] == PlainLanguage.installMakingRoomStep
    }

    /// Whether to show a calm reassurance note while macOS shrinks its APFS
    /// container after more than a minute has elapsed on that step.
    public func showsResizeSlowReassurance(at date: Date) -> Bool {
      guard isMakingRoomOnDisk, let makingRoomStartedAt else { return false }
      return date.timeIntervalSince(makingRoomStartedAt)
        > PlainLanguage.installResizeReassuranceThresholdSeconds
    }

    /// The note under the steps while macOS makes room on the disk, from the
    /// moment the step starts; nil during every other step.
    public func resizeNote(at date: Date) -> String? {
      guard isMakingRoomOnDisk else { return nil }
      return showsResizeSlowReassurance(at: date)
        ? PlainLanguage.installResizeSlowReassurance : PlainLanguage.installResizePauseNote
    }
  }

  public struct RecoveryStep: Equatable, Sendable, Identifiable {
    public let number: Int
    public let title: String
    /// How to do the step, drawn as help text under the short title.
    public let detail: String?

    public var id: Int { number }

    public init(number: Int, title: String, detail: String? = nil) {
      self.number = number
      self.title = title
      self.detail = detail
    }
  }

  public struct HandoffDisplay: Equatable, Sendable {
    public let headline: String
    public let steps: [RecoveryStep]
    public let warning: String?

    public init(headline: String, steps: [RecoveryStep], warning: String? = nil) {
      self.headline = headline
      self.steps = steps
      self.warning = warning
    }
  }

  public struct CompletionDisplay: Equatable, Sendable {
    public let nextAction: InstallerNextAction
    public let headline: String
    public let subheadline: String
    public let verified: [PlanFactRow]
    public let handoff: HandoffDisplay?

    public init(
      nextAction: InstallerNextAction,
      headline: String,
      subheadline: String,
      verified: [PlanFactRow],
      handoff: HandoffDisplay?
    ) {
      self.nextAction = nextAction
      self.headline = headline
      self.subheadline = subheadline
      self.verified = verified
      self.handoff = handoff
    }
  }

  public struct FailureDisplay: Equatable, Sendable {
    public let headline: String
    public let plainDetail: String
    public let technicalDetail: String?
    public let remedy: String?
    public let retryRecoveryAvailable: Bool
    public let isBlockedModel: Bool
    public let device: HostDisplay?
    /// A supported guidance page or installer download for resolving this failure.
    public let actionURL: URL?
    public let actionTitle: String?
    /// The engine refused the approved plan before changing the disk because
    /// the available space or layout moved. The page offers to prepare a new
    /// plan through the normal size check.
    public let replanAvailable: Bool

    public init(
      headline: String,
      plainDetail: String,
      technicalDetail: String? = nil,
      remedy: String? = nil,
      retryRecoveryAvailable: Bool = false,
      isBlockedModel: Bool = false,
      device: HostDisplay? = nil,
      actionURL: URL? = nil,
      actionTitle: String? = nil,
      replanAvailable: Bool = false
    ) {
      self.headline = headline
      self.plainDetail = plainDetail
      self.technicalDetail = technicalDetail
      self.remedy = remedy
      self.retryRecoveryAvailable = retryRecoveryAvailable
      self.isBlockedModel = isBlockedModel
      self.device = device
      self.actionURL = actionURL
      self.actionTitle = actionTitle
      self.replanAvailable = replanAvailable
    }

    /// The same failure, shown under the header of the Mac it concerns.
    public func on(_ device: HostDisplay) -> FailureDisplay {
      FailureDisplay(
        headline: headline, plainDetail: plainDetail, technicalDetail: technicalDetail,
        remedy: remedy, retryRecoveryAvailable: retryRecoveryAvailable,
        isBlockedModel: isBlockedModel, device: device, actionURL: actionURL,
        actionTitle: actionTitle, replanAvailable: replanAvailable)
    }
  }

  public enum InstallOperationKind: String, Equatable, Sendable {
    case install
    case retryRecoveryAuthorization
    /// Stages this release's Stage 1 for an existing installation, which
    /// Recovery then enrolls. Linux and its partitions stay as they are.
    case updateBootLoader
    /// Starts the in-memory session helper after a reboot so a saved
    /// installation can be loaded and resumed.
    case startHelperToResume
  }

  public enum CredentialSheetError: String, Equatable, Sendable {
    case credentialsRejected
    case helperSetupCancelled
    case helperSwitchedOff
    case helperSetupFailed
    case helperBusy
    case notAdministrator
  }

  public struct CredentialSheetContext: Equatable, Sendable {
    public let kind: InstallOperationKind
    public let bindingDigest: String
    public let error: CredentialSheetError?
    /// True while the helper is checking the submitted credentials. The sheet
    /// stays up (fields locked) so a rejection appears in place instead of the
    /// sheet closing, the screen flipping, and the sheet coming back.
    public let isVerifying: Bool
    /// The helper is switched off in Login Items. The sheet says so, and
    /// authorizing from it turns the helper back on with the typed password;
    /// the person can open Login Items instead.
    public let helperSwitchedOff: Bool

    public init(
      kind: InstallOperationKind,
      bindingDigest: String,
      error: CredentialSheetError? = nil,
      isVerifying: Bool = false,
      helperSwitchedOff: Bool = false
    ) {
      self.kind = kind
      self.bindingDigest = bindingDigest
      self.error = error
      self.isVerifying = isVerifying
      self.helperSwitchedOff = helperSwitchedOff
    }

    public func verifying() -> CredentialSheetContext {
      CredentialSheetContext(
        kind: kind, bindingDigest: bindingDigest, error: nil, isVerifying: true,
        helperSwitchedOff: helperSwitchedOff)
    }

    /// The same sheet, reopened with an error.
    public func failed(_ error: CredentialSheetError) -> CredentialSheetContext {
      CredentialSheetContext(
        kind: kind, bindingDigest: bindingDigest, error: error, isVerifying: false,
        helperSwitchedOff: helperSwitchedOff || error == .helperSwitchedOff)
    }

    /// The same sheet, now knowing the helper is switched off.
    public func withHelperSwitchedOff() -> CredentialSheetContext {
      CredentialSheetContext(
        kind: kind, bindingDigest: bindingDigest, error: error, isVerifying: isVerifying,
        helperSwitchedOff: true)
    }
  }

  public enum CredentialSheetState: Equatable, Sendable {
    case hidden
    case presented(CredentialSheetContext)

    public var context: CredentialSheetContext? {
      guard case .presented(let context) = self else {
        return nil
      }
      return context
    }
  }

  /// The single seam between the SwiftUI screens and the trust chain. The live
  /// implementation retains the trust objects (host inspection, prepared plan,
  /// review, approval, release configuration); the preview implementation
  /// replays a recorded journal. Neither ever hands a credential back.
  public struct InstallerPendingOptions: Equatable, Sendable {
    public let retry: Bool
    public let startOver: Bool
    /// Where an unfinished fresh installation may have left partitions.
    public let unfinishedSpace: Range<UInt64>?
    public init(
      retry: Bool = false, startOver: Bool = false, unfinishedSpace: Range<UInt64>? = nil
    ) {
      self.unfinishedSpace = unfinishedSpace
      self.retry = retry
      self.startOver = startOver
    }
  }

  public enum InstallerRestorationResult: Sendable {
    case completed(CompletionDisplay)
    case requiresRecoveryAuthorization
    case requiresRecoveryRetry(EngineXPCSubmissionError)
    case failedBeforeDiskChanges(EngineXPCSubmissionError)
  }

  /// Every channel's verified catalog read once for this Mac, with Edge's
  /// per-device proof from that same read, so the menu and the default
  /// channel never come from different answers.
  public struct ReleaseChannelReport: Equatable, Sendable {
    public let availability: [ReleaseChannel: ReleaseChannelAvailability]
    public let edge: EdgeCatalogCheck?

    public init(
      availability: [ReleaseChannel: ReleaseChannelAvailability], edgeQualifiesThisMac: Bool = false
    ) {
      self.availability = availability
      edge = availability[.edge].map {
        EdgeCatalogCheck(availability: $0, qualifiesThisMac: edgeQualifiesThisMac)
      }
    }
  }

  public protocol InstallerEnvironment: Sendable {
    var isSimulation: Bool { get }
    func inspectRecoveryAccount() async throws -> RecoveryAccountReply?
    /// With an account, the new system is chosen as the startup disk first.
    func prepareRecoveryHandoff(ticket: String, choosingStartupDisk: MachineOwnerAuthorization?)
      async throws -> RecoveryAccountReply
    func prepareRecoveryAccount(ticket: String, username: String, password: Data) async throws
      -> RecoveryAccountReply
    func finalizeRecoveryAccount(ticket: String, password: Data) async throws
      -> RecoveryAccountReply
    func openStartupDisk() -> Bool
    func inspect() async throws -> HostDisplay
    /// A private lookup hint blocks fresh admission until the helper's job is
    /// observed. Neither method creates an execution approval or needs a password.
    func hasPendingInstallation() throws -> Bool
    func resumeInstallation(journal: @escaping @Sendable (Data) -> Void) async throws
      -> InstallerRestorationResult
    /// `resumeInstallation`, also reporting the helper's preparation steps and
    /// when the job originally started so a reattached window keeps its elapsed
    /// timer and preparation progress.
    func resumeInstallation(
      journal: @escaping @Sendable (Data) -> Void,
      preparation: @escaping @Sendable (String) -> Void,
      startedAt: @escaping @Sendable (Date) -> Void
    ) async throws -> InstallerRestorationResult
    /// `resumeInstallation`, also reporting live status detail updates for the
    /// active step (such as APFS resize progress).
    func resumeInstallation(
      journal: @escaping @Sendable (Data) -> Void,
      preparation: @escaping @Sendable (String) -> Void,
      startedAt: @escaping @Sendable (Date) -> Void,
      statusDetail: @escaping @Sendable (String?) -> Void
    ) async throws -> InstallerRestorationResult
    /// What the helper allows for the saved, failed installation: continuing
    /// it from its last verified step, or setting it aside. Read only; it
    /// never needs a password.
    func pendingInstallationOptions() async -> InstallerPendingOptions
    /// Sets the saved installation aside after the person chose Start over,
    /// then forgets its lookup hint. The helper keeps the journal and evidence.
    func startOverPendingInstallation() async throws
    /// `auroraBytes` asks the planner for that much space for Aurora; nil
    /// keeps the balanced default. The engine still clamps the request to the
    /// candidate's real minimum and maximum.
    func preparePlan(
      auroraBytes: UInt64?,
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay
    func preparePreservedReinstallPlan(
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay
    /// A plan for the space chosen on the Partitions screen, next to any
    /// installations already there. Only the matching candidate is planned.
    func preparePlan(
      auroraBytes: UInt64?, target: InstallerPlanTarget,
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay
    /// The preserved reinstall of the installation whose startup container
    /// has this partition identifier.
    func preparePreservedReinstallPlan(
      sourceIdentifier: String,
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay
    /// Invalidates in-flight read-only preparation and its retained approval authority.
    /// It never cancels helper-owned installation work.
    func cancelPlanPreparation()
    func approve() throws
    func discardApproval()
    /// Re-reads whether the helper is registered and whether this build can
    /// install it.
    func refreshHelperStatus() -> HelperDisplay
    /// Asks the helper itself, so a helper switched off in Login Items shows
    /// as `.disabled`. Quick: a switched-off helper is not registered, so the
    /// connection fails at once.
    func probeHelperStatus() async -> HelperDisplay
    /// Makes the privileged helper ready for the action just authorized,
    /// installing or replacing it with these credentials when needed, and
    /// turning a switched-off helper back on only when the person chose to.
    /// Called before `execute`; it keeps no credential. Throws
    /// `EngineXPCSubmissionError.machineOwnerCredentialsRejected` when the
    /// credentials are wrong, and `InstallerHelperSetupError` otherwise.
    func ensureHelper(
      _ authorization: MachineOwnerAuthorization, reenablingSwitchedOff: Bool
    ) async throws
    func execute(
      operation: InstallOperationKind,
      authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      journal: @escaping @Sendable (Data) -> Void
    ) async throws -> CompletionDisplay
    /// `execute`, also reporting each step the helper starts, such as
    /// `source_owner`, so the Install screen can show the preparation before
    /// the first journal record.
    func execute(
      operation: InstallOperationKind,
      authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      journal: @escaping @Sendable (Data) -> Void,
      preparation: @escaping @Sendable (String) -> Void
    ) async throws -> CompletionDisplay
    /// `execute`, also reporting live status detail updates for the active
    /// step (such as APFS resize progress).
    func execute(
      operation: InstallOperationKind,
      authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      journal: @escaping @Sendable (Data) -> Void,
      preparation: @escaping @Sendable (String) -> Void,
      statusDetail: @escaping @Sendable (String?) -> Void
    ) async throws -> CompletionDisplay

    func execute(
      operation: InstallOperationKind,
      authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      bootMode: BootMode,
      journal: @escaping @Sendable (Data) -> Void,
      preparation: @escaping @Sendable (String) -> Void,
      statusDetail: @escaping @Sendable (String?) -> Void
    ) async throws -> CompletionDisplay

    /// Fail-closed gates preserved verbatim from the previous view model.
    var installationBlocked: Bool { get }
    var engineSupported: Bool { get }
    var hasApprovedPlan: Bool { get }
    var helperStatus: HelperDisplay { get }
    var payloadPrefetchRequired: Bool { get }
    var payloadPrefetchState: PayloadPrefetchState { get }
    /// Whether fresh installs can hand an in-progress OS payload download to
    /// the privileged helper so it runs in parallel with APFS resize and stub
    /// firmware preparation.
    var supportsParallelPayloadDownload: Bool { get }

    /// Asks macOS for a graceful shutdown (the Apple menu's Shut Down).
    /// Returns true when the machine is actually going down; the preview
    /// environment and tests return false so nothing powers off.
    func requestShutdown() -> Bool
    /// Requests a graceful restart after the helper completed and verified
    /// startup selection for an installed system.
    func requestRestart() -> Bool
    func setEncryptLinuxDisk(_ encrypt: Bool)
    func prefetchPayload(
      progress: @escaping @Sendable (PayloadPrefetchState) -> Void
    ) async throws
    func waitUntilPayloadVerified() async throws
    func cancelPayloadPrefetch()
    func cancelPayloadPrefetchOnQuit()
    /// Starts the planned payload's download again after it failed.
    func restartPayloadPrefetch()
    /// Confirms downloading the planned payload over a hotspot or metered path.
    func approveMeteredPayloadPrefetch()
    /// What each release channel's verified catalog offers this Mac. Read
    /// only: it never records a catalog or starts a download.
    func channelAvailability() async -> [ReleaseChannel: ReleaseChannelAvailability]
    /// The same read, with Edge's proof for this Mac.
    func channelReport() async -> ReleaseChannelReport
    /// The channel a Reset or boot loader update of this installation reads
    /// (`nil` source: the only one there is); `nil` when unknown here.
    func existingInstallationChannel(sourceIdentifier: String?) -> ReleaseChannel?
    /// What an install report would say about this Mac and the planned
    /// release; `nil` offers no report. Reading it sends nothing.
    func installStatsFacts() -> InstallStatsFacts?
    /// The answer the installed system finds, so it doesn't ask again: `nil`
    /// leaves the question to it.
    func handOverInstallStatsChoice(_ shares: Bool?)
    /// The shared report's facts, kept with the saved installation until its
    /// result is known. Saving `nil` deletes them.
    func savedInstallStats() -> Data?
    func saveInstallStats(_ record: Data?)
    /// Sends one report the person chose to share. Failure is silent.
    func sendInstallStats(_ body: Data) async
  }

  extension InstallerEnvironment {
    /// Environments without helper steps report none.
    public func execute(
      operation: InstallOperationKind,
      authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      journal: @escaping @Sendable (Data) -> Void,
      preparation: @escaping @Sendable (String) -> Void
    ) async throws -> CompletionDisplay {
      try await execute(
        operation: operation, authorization: authorization, encryptLinuxDisk: encryptLinuxDisk,
        journal: journal)
    }
    public func execute(
      operation: InstallOperationKind,
      authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      journal: @escaping @Sendable (Data) -> Void,
      preparation: @escaping @Sendable (String) -> Void,
      statusDetail _: @escaping @Sendable (String?) -> Void
    ) async throws -> CompletionDisplay {
      try await execute(
        operation: operation, authorization: authorization, encryptLinuxDisk: encryptLinuxDisk,
        journal: journal, preparation: preparation)
    }
    public func execute(
      operation: InstallOperationKind,
      authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      bootMode _: BootMode,
      journal: @escaping @Sendable (Data) -> Void,
      preparation: @escaping @Sendable (String) -> Void,
      statusDetail: @escaping @Sendable (String?) -> Void
    ) async throws -> CompletionDisplay {
      try await execute(
        operation: operation, authorization: authorization, encryptLinuxDisk: encryptLinuxDisk,
        journal: journal, preparation: preparation, statusDetail: statusDetail)
    }

    /// Environments without live status detail report none.
    public func resumeInstallation(
      journal: @escaping @Sendable (Data) -> Void,
      preparation: @escaping @Sendable (String) -> Void,
      startedAt: @escaping @Sendable (Date) -> Void,
      statusDetail _: @escaping @Sendable (String?) -> Void
    ) async throws -> InstallerRestorationResult {
      try await resumeInstallation(journal: journal, preparation: preparation, startedAt: startedAt)
    }
    public func cancelPayloadPrefetchOnQuit() { cancelPayloadPrefetch() }
    public func preparePreservedReinstallPlan(
      progress _: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay {
      throw InstallerJobError.unavailable
    }
    /// Environments that cannot target a space refuse rather than plan
    /// somewhere the person did not choose.
    public func preparePlan(
      auroraBytes: UInt64?, target: InstallerPlanTarget,
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay {
      throw InstallerJobError.unavailable
    }
    public func preparePreservedReinstallPlan(
      sourceIdentifier: String,
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay {
      throw InstallerJobError.unavailable
    }
    public func cancelPlanPreparation() { discardApproval() }
    public func hasPendingInstallation() throws -> Bool { false }
    public func resumeInstallation(journal: @escaping @Sendable (Data) -> Void) async throws
      -> InstallerRestorationResult
    {
      throw InstallerJobError.unavailable
    }
    public func resumeInstallation(
      journal: @escaping @Sendable (Data) -> Void,
      preparation _: @escaping @Sendable (String) -> Void,
      startedAt _: @escaping @Sendable (Date) -> Void
    ) async throws -> InstallerRestorationResult {
      try await resumeInstallation(journal: journal)
    }
    public func pendingInstallationOptions() async -> InstallerPendingOptions {
      InstallerPendingOptions()
    }
    public func startOverPendingInstallation() async throws {
      throw InstallerJobError.unavailable
    }
    public func inspectRecoveryAccount() async throws -> RecoveryAccountReply? { nil }
    public func prepareRecoveryHandoff(
      ticket: String, choosingStartupDisk: MachineOwnerAuthorization?
    ) async throws -> RecoveryAccountReply {
      throw AccountSetupFailure("Recovery handoff is unavailable in this environment.")
    }
    public func prepareRecoveryAccount(ticket: String, username: String, password: Data)
      async throws -> RecoveryAccountReply
    {
      throw AccountSetupFailure("Recovery account setup is unavailable in this environment.")
    }
    public func finalizeRecoveryAccount(ticket: String, password: Data) async throws
      -> RecoveryAccountReply
    {
      throw AccountSetupFailure("Recovery account setup is unavailable in this environment.")
    }
    public func openStartupDisk() -> Bool { false }
    public var isSimulation: Bool { false }
    public func requestShutdown() -> Bool { false }
    public func requestRestart() -> Bool { false }
    public var payloadPrefetchRequired: Bool { false }
    public var payloadPrefetchState: PayloadPrefetchState { .verified }
    public var supportsParallelPayloadDownload: Bool { false }
    public func setEncryptLinuxDisk(_ encrypt: Bool) {}
    public func prefetchPayload(
      progress: @escaping @Sendable (PayloadPrefetchState) -> Void
    ) async throws {
      progress(.verified)
    }
    public func waitUntilPayloadVerified() async throws {}
    public func cancelPayloadPrefetch() {}
    public func restartPayloadPrefetch() {}
    public func approveMeteredPayloadPrefetch() {}
    public func channelAvailability() async -> [ReleaseChannel: ReleaseChannelAvailability] {
      [:]
    }
    public func channelReport() async -> ReleaseChannelReport {
      ReleaseChannelReport(availability: await channelAvailability())
    }
    public func existingInstallationChannel(sourceIdentifier: String?) -> ReleaseChannel? { nil }
    public func installStatsFacts() -> InstallStatsFacts? { nil }
    public func handOverInstallStatsChoice(_ shares: Bool?) {}
    public func savedInstallStats() -> Data? { nil }
    public func saveInstallStats(_ record: Data?) {}
    public func sendInstallStats(_ body: Data) async {}
  }
#endif
