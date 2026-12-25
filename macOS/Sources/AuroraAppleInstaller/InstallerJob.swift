#if os(macOS)
  import Darwin
  import Foundation
  import Security

  public enum InstallerJobError: Error, Equatable, Sendable, LocalizedError {
    case invalidRequest
    case identityMismatch
    case unavailable
    case unsafeState
    case interrupted
    case historyFull
    case notAdmitted

    public var errorDescription: String? {
      switch self {
      case .interrupted:
        "The helper stopped before it confirmed the result. Your installation is kept. Check its record before you continue."
      case .unavailable:
        "Couldn’t reach the saved installation. Open this version of Aurora Installer again."
      case .historyFull:
        "The installer’s saved records need cleanup before another installation can start."
      case .notAdmitted:
        "The helper didn’t start this installation. Try again in a moment."
      case .invalidRequest, .identityMismatch, .unsafeState:
        "Couldn’t verify the saved installation. Nothing new was started."
      }
    }
  }

  /// An observation capability, never an approval or authority to mutate disks.
  /// The helper also requires the original connection-derived UID and binding.
  public struct InstallerJobTicket: Codable, Equatable, Sendable {
    public let identifier: UUID
    public let observationToken: String
    public let bindingDigest: String
    public let selection: AuroraInstallationSelection

    public init(bindingDigest: String, selection: AuroraInstallationSelection) throws {
      var bytes = [UInt8](repeating: 0, count: 32)
      guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
        throw InstallerJobError.unavailable
      }
      identifier = UUID()
      observationToken = bytes.map { String(format: "%02x", $0) }.joined()
      self.bindingDigest = bindingDigest
      self.selection = selection
      try validate()
    }

    func validate() throws {
      guard SHA256Digest(rawValue: bindingDigest) != nil,
        observationToken.utf8.count == 64,
        observationToken.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
        AuroraInstallationSelection.knownProfileIDs.contains(selection.profileID)
      else { throw InstallerJobError.invalidRequest }
    }

    var tokenDigest: String { SHA256Digest(hashing: Data(observationToken.utf8)).rawValue }
  }

  public struct PendingInstallerJob: Codable, Equatable, Sendable {
    public let ticket: InstallerJobTicket
    public let helperMachServiceName: String
    public let helperCodeSigningRequirement: String
    public let recoveryAttempt: UUID?

    public init(
      ticket: InstallerJobTicket, helperMachServiceName: String,
      helperCodeSigningRequirement: String, recoveryAttempt: UUID? = nil
    ) {
      self.ticket = ticket
      self.helperMachServiceName = helperMachServiceName
      self.helperCodeSigningRequirement = helperCodeSigningRequirement
      self.recoveryAttempt = recoveryAttempt
    }

    /// The same job and service, looked up through the helper that meets
    /// `requirement`, for one recovery attempt.
    func rebound(toHelperCodeSigningRequirement requirement: String, recoveryAttempt: UUID?)
      -> PendingInstallerJob
    {
      PendingInstallerJob(
        ticket: ticket, helperMachServiceName: helperMachServiceName,
        helperCodeSigningRequirement: requirement, recoveryAttempt: recoveryAttempt)
    }
  }

  public final class InstallerJobExecutionContext: @unchecked Sendable {
    let bindingDigest: String
    let selection: AuroraInstallationSelection
    let store: PendingInstallerJobStore
    let installConf: InstallConf
    /// Told each step the helper starts while the job runs.
    let preparation: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var handoff: InstallConfHandoff?
    private var completionWarnings: [String] = []

    public init(
      bindingDigest: String, selection: AuroraInstallationSelection,
      store: PendingInstallerJobStore, installConf: InstallConf,
      preparation: (@Sendable (String) -> Void)? = nil
    ) {
      self.bindingDigest = bindingDigest
      self.selection = selection
      self.store = store
      self.installConf = installConf
      self.preparation = preparation
    }

    public var installConfHandoff: InstallConfHandoff? { lock.withLock { handoff } }
    public var warnings: [String] { lock.withLock { completionWarnings } }
    func completed(_ value: InstallConfHandoff, warnings: [String] = []) {
      lock.withLock {
        handoff = value
        completionWarnings = warnings
      }
    }
  }

  enum InstallerJobXPCCodec {
    private static let domain = InstallerProductIdentity.appIdentifier + ".installation-job"
    private static let errors: [InstallerJobError] = [
      .invalidRequest, .identityMismatch, .unavailable, .unsafeState, .interrupted, .historyFull,
      .notAdmitted,
    ]

    static func serviceError(_ error: any Error) -> NSError {
      if let job = error as? InstallerJobError, let index = errors.firstIndex(of: job) {
        return NSError(domain: domain, code: index + 1, userInfo: [:])
      }
      return EngineXPCErrorBridge.serviceError(for: error)
    }

    static func decodedError(_ error: NSError) -> any Error {
      if error.domain == domain, (1...errors.count).contains(error.code) {
        return errors[error.code - 1]
      }
      return EngineXPCErrorBridge.submissionError(error)
    }
  }

  /// Only a lookup hint is retained by the GUI. No credential or approval is stored.
  public struct PendingInstallerJobStore: Sendable {
    private let directory: URL

    public init(directory: URL) { self.directory = directory }

    public func load() throws -> PendingInstallerJob? {
      let files = try PrivateInstallerJobFiles(directory: directory)
      guard let data = try files.read("pending-installation.json", maximumBytes: 65_536) else {
        return nil
      }
      let hint = try JSONDecoder().decode(PendingInstallerJob.self, from: data)
      try hint.ticket.validate()
      guard hint.helperMachServiceName.utf8.count <= 255,
        hint.helperCodeSigningRequirement.utf8.count <= 4096,
        EngineCodeSigningRequirement.isValid(hint.helperCodeSigningRequirement)
      else { throw InstallerJobError.unsafeState }
      return hint
    }

    public func save(_ hint: PendingInstallerJob) throws {
      try hint.ticket.validate()
      let files = try PrivateInstallerJobFiles(directory: directory)
      try files.write(
        JSONEncoder().encode(hint), name: "pending-installation.json", maximumBytes: 65_536)
    }

    public func clear(ifMatching hint: PendingInstallerJob) throws {
      guard try load() == hint else { throw InstallerJobError.identityMismatch }
      try clear()
    }

    public func clear() throws {
      try PrivateInstallerJobFiles(directory: directory).remove("pending-installation.json")
    }

    /// The report a shared installation sends once its result is known. It
    /// decides nothing about the job.
    public func loadInstallStats() throws -> Data? {
      try PrivateInstallerJobFiles(directory: directory).read(
        "pending-install-stats.json", maximumBytes: 4096)
    }

    public func saveInstallStats(_ record: Data?) throws {
      let files = try PrivateInstallerJobFiles(directory: directory)
      if let record {
        try files.write(record, name: "pending-install-stats.json", maximumBytes: 4096)
      } else if try files.read("pending-install-stats.json", maximumBytes: 4096) != nil {
        try files.remove("pending-install-stats.json")
      }
    }
  }

  public struct InstallerJobPlanIdentity: Codable, Equatable, Sendable {
    public let bindingDigest: String
    public let planDigest: String
    public let deviceIdentifier: String
    public let storeIdentifier: String

    init(package: ImportedEngineHandoffPackage) {
      bindingDigest = package.bindingDigest
      planDigest = package.planDigest
      deviceIdentifier = package.deviceIdentifier
      storeIdentifier = package.storeIdentifier
    }

    init(
      bindingDigest: String, planDigest: String, deviceIdentifier: String, storeIdentifier: String
    ) {
      self.bindingDigest = bindingDigest
      self.planDigest = planDigest
      self.deviceIdentifier = deviceIdentifier
      self.storeIdentifier = storeIdentifier
    }
  }

  public enum InstallerJobPhase: String, Codable, Sendable {
    case preparing, running, succeeded, failed, interrupted
  }

  /// Only the existing fixed, redacted failure fields may enter persistent state.
  struct InstallerJobFailure: Codable, Sendable {
    let code: String
    let reason: Int?
    let exitStatus: Int32?
    let diskUnchanged: Bool
    let summary: String

    init(error: any Error) {
      let submission = EngineXPCErrorBridge.submissionError(
        EngineXPCErrorBridge.serviceError(for: error))
      switch submission {
      case .machineOwnerCredentialsRejected:
        code = "credentials"
        reason = nil
        exitStatus = nil
        diskUnchanged = true
        summary = ""
      case .recoveryAuthorizationFailed:
        code = "recovery"
        reason = nil
        exitStatus = nil
        diskUnchanged = false
        summary = ""
      case .engineFailed(let notice):
        code = "engine"
        reason = notice.reason.rawValue
        exitStatus = notice.exitStatus
        diskUnchanged = notice.diskUnchanged
        summary = EngineFailureNotice.sanitizedSummary(notice.summary)
      default:
        code = "helper"
        reason = nil
        exitStatus = nil
        diskUnchanged = false
        summary = ""
      }
    }

    func submissionError() -> EngineXPCSubmissionError {
      switch code {
      case "credentials": .machineOwnerCredentialsRejected
      case "recovery": .recoveryAuthorizationFailed
      case "engine":
        .engineFailed(
          EngineFailureNotice(
            reason: EngineFailureReason(rawValue: reason ?? 0) ?? .unclassified,
            exitStatus: exitStatus ?? -1, diskUnchanged: diskUnchanged, summary: summary))
      default: .helperRejected(domain: "AuroraInstallerJob", code: 1)
      }
    }
  }

  public struct InstallerJobSnapshot: Codable, Sendable {
    public let identifier: UUID
    public let bindingDigest: String
    public let selection: AuroraInstallationSelection
    public let phase: InstallerJobPhase
    public let plan: InstallerJobPlanIdentity?
    public let transcript: Data?
    public let installConf: InstallConfHandoff?
    let failure: InstallerJobFailure?
    public let journal: Data
    public let journalOffset: UInt64
    public let recoveryAttempt: UUID?
    public let recoveryRetryAvailable: Bool
    /// The helper may set this failed job aside if the person chooses Start
    /// over. Older helpers never report it.
    public let startOverAvailable: Bool?
    /// The step a preparing or running job is on, such as `source_owner`, or
    /// the one a failed job stopped in.
    /// Older helpers never report it.
    public var preparationStep: String? = nil
    /// Short live progress detail for the active step, such as APFS resize
    /// progress. Older helpers never report it.
    public var statusDetail: String? = nil
    /// The job's Installer Log lines after the cursor the app asked with.
    /// Older helpers, and requests without a cursor, never carry it.
    public var log: InstallerLogBatch? = nil
    /// When the helper accepted this job. Older helpers never report it.
    public var startedAt: Date? = nil
    /// Non-fatal warnings recorded during the job (such as skipped speaker
    /// tuning) for the installer summary. Older helpers never report it.
    public var warnings: [String]? = nil

    /// The typed failure recorded when a job paused at a retryable Recovery
    /// handoff checkpoint, so reopening the app preserves non-password startup
    /// selection failures instead of reporting them as wrong-password retries.
    public var recoveryRetryFailure: EngineXPCSubmissionError? {
      guard recoveryRetryAvailable, let failure else { return nil }
      return failure.submissionError()
    }

    public var initialFailureWithoutDiskChanges: EngineXPCSubmissionError? {
      guard phase == .failed, recoveryAttempt == nil, let failure, failure.diskUnchanged else {
        return nil
      }
      switch failure.submissionError() {
      case .machineOwnerCredentialsRejected: return .machineOwnerCredentialsRejected
      case .engineFailed(let notice) where notice.diskUnchanged: return .engineFailed(notice)
      default: return nil
      }
    }

    /// The approved space of a fresh installation that stopped after it may
    /// have created partitions there. Nil for a finished one and for a Reset
    /// or boot loader update, whose space holds the person's own Linux.
    public var unfinishedInstallationSpace: Range<UInt64>? {
      guard phase == .failed || phase == .interrupted, !journal.isEmpty,
        // The helper answers with the offset its reply ends at, so this is a
        // journal read from its start.
        journalOffset == UInt64(journal.count),
        !NativeInstallAdmission.provesNoMutation(journal),
        let validated = try? AppleInstallerTrustCore().validateEngineTranscript(journal),
        validated.completion == nil, let approved = validated.plan,
        ["free", "resize"].contains(approved.candidateKind), approved.lengthBytes > 0
      else { return nil }
      let (end, overflow) = approved.offsetBytes.addingReportingOverflow(approved.lengthBytes)
      return overflow ? nil : approved.offsetBytes..<end
    }

    /// Whether the helper has nothing left to do for this job. An
    /// installation that hands over to Recovery, or waits for installation
    /// media, still needs the helper: the app inspects the installed target
    /// and prepares the Recovery handoff before the Mac shuts down. Only a
    /// fully installed system lets the helper retire.
    public var endsHelperWork: Bool {
      guard phase == .succeeded, let transcript,
        let validated = try? AppleInstallerTrustCore().validateEngineTranscript(transcript)
      else { return false }
      return validated.completion == .installed
    }

    public func requireResult() throws -> (Data, InstallConfHandoff) {
      switch phase {
      case .succeeded:
        guard let transcript, let installConf else { throw InstallerJobError.unsafeState }
        return (transcript, installConf)
      case .failed:
        throw failure?.submissionError() ?? EngineXPCSubmissionError.emptyResponse
      case .interrupted:
        throw InstallerJobError.interrupted
      case .preparing, .running:
        throw InstallerJobError.unavailable
      }
    }
  }

  extension InstallerJobSnapshot {
    enum CodingKeys: String, CodingKey {
      case identifier, bindingDigest, selection, phase, plan, transcript, installConf, failure
      case journal, journalOffset, recoveryAttempt, recoveryRetryAvailable, startOverAvailable
      case preparationStep, statusDetail, log, startedAt, warnings
    }

    /// As synthesized, except that the log is display only: a log this build
    /// can't read, such as a newer helper's, is left out rather than failing
    /// the whole job.
    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      identifier = try container.decode(UUID.self, forKey: .identifier)
      bindingDigest = try container.decode(String.self, forKey: .bindingDigest)
      selection = try container.decode(AuroraInstallationSelection.self, forKey: .selection)
      phase = try container.decode(InstallerJobPhase.self, forKey: .phase)
      plan = try container.decodeIfPresent(InstallerJobPlanIdentity.self, forKey: .plan)
      transcript = try container.decodeIfPresent(Data.self, forKey: .transcript)
      installConf = try container.decodeIfPresent(InstallConfHandoff.self, forKey: .installConf)
      failure = try container.decodeIfPresent(InstallerJobFailure.self, forKey: .failure)
      journal = try container.decode(Data.self, forKey: .journal)
      journalOffset = try container.decode(UInt64.self, forKey: .journalOffset)
      recoveryAttempt = try container.decodeIfPresent(UUID.self, forKey: .recoveryAttempt)
      recoveryRetryAvailable = try container.decode(Bool.self, forKey: .recoveryRetryAvailable)
      startOverAvailable = try container.decodeIfPresent(Bool.self, forKey: .startOverAvailable)
      preparationStep = try container.decodeIfPresent(String.self, forKey: .preparationStep)
      statusDetail = try container.decodeIfPresent(String.self, forKey: .statusDetail)
      log = try? container.decodeIfPresent(InstallerLogBatch.self, forKey: .log)
      startedAt = try container.decodeIfPresent(Date.self, forKey: .startedAt)
      warnings = try container.decodeIfPresent([String].self, forKey: .warnings)
    }
  }

  struct InstallerJobStartRequest: Codable, Sendable {
    let ticket: InstallerJobTicket
    let operation: String
    let installConf: Data

    func configuration() throws -> InstallConf {
      try InstallConf.parse(installConf)
    }
  }

  struct InstallerJobStatusRequest: Codable, Sendable {
    let ticket: InstallerJobTicket
    let journalOffset: UInt64
    /// The last Installer Log line the app holds, and the buffer it came
    /// from. Older apps never send them, and older helpers ignore them.
    var logSequence: UInt64? = nil
    var logRing: UUID? = nil
  }

  struct InstallerJobRecoveryRequest: Codable, Sendable {
    let ticket: InstallerJobTicket
    let attempt: UUID
  }

  struct InstallerJobAbandonRequest: Codable, Sendable {
    let ticket: InstallerJobTicket
  }

  struct InstallerJobRecoveryContext: Sendable {
    let packageName: String
    let identity: InstallerJobPlanIdentity
    let installConf: Data
  }

  private struct InstallerJobRecord: Codable {
    let format: Int
    let identifier: UUID
    let initiatingUID: UInt32
    let tokenDigest: String
    let bindingDigest: String
    let selection: AuroraInstallationSelection
    let operation: String
    let installConfDocument: Data
    let createdAt: Date
    var lastAttemptAt: Date? = nil
    var bootSessionUUID: String?
    var phase: InstallerJobPhase
    var plan: InstallerJobPlanIdentity?
    var transcript: Data?
    var installConf: InstallConfHandoff?
    var failure: InstallerJobFailure?
    var retainedPackageName: String?
    var recoveryAttempt: UUID?
    var recoveryAttempts: [UUID]?
    var abandonedAt: Date?
    /// Live display-only detail while the job runs. Kept in memory and cleared
    /// before terminal persistence so older records decode cleanly without it.
    var statusDetail: String? = nil
    /// Non-fatal warnings recorded on completion (for example, skipped speaker
    /// tuning). Optional so older records decode cleanly without it.
    var warnings: [String]? = nil
  }

  /// Independent synchronization keeps observation responsive while the engine
  /// blocks the helper actor. Starting a job claims the same replacement gate
  /// as all existing privileged operations. Disconnecting a client changes none
  /// of this state and never cancels the worker.
  final class InstallerJobRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private let directory: URL
    private let workingDirectory: URL
    private let work: HelperWorkState
    private let retryEligibility: @Sendable (InstallerJobPlanIdentity) -> Bool
    private let interruptedRetryEligibility: @Sendable (InstallerJobPlanIdentity) -> Bool
    private let abandonEligibility: @Sendable (InstallerJobPlanIdentity) -> Bool
    private let currentBootSessionUUID: @Sendable () -> String?
    private let currentBootTime: @Sendable () -> Date?
    private var records = [UUID: InstallerJobRecord]()
    /// Identifiers of same-boot interrupted jobs that currently own `work`'s
    /// interrupted job hold.
    private var interruptedWorkHoldJobIDs = Set<UUID>()
    /// The step each running job is on. Kept in memory only: a restarted
    /// helper has no running job.
    private var steps = [UUID: String]()
    /// Each recent job's Installer Log, in memory only and bounded. The app
    /// reads it while it watches the job; nothing waits on the app.
    private var logs = [UUID: InstallerLogBuffer]()
    private var logOrder = [UUID]()
    static let maximumLogLines = 4_000
    static let retainedLogs = 4
    private var loaded = false
    private var loadError: (any Error)?
    private static let maximumRecordBytes = 12 * 1_048_576
    private static let maximumRecords = 32
    /// The largest status reply the app accepts.
    static let maximumReplyBytes = 12 * 1_048_576

    init(
      workingDirectory: URL, work: HelperWorkState,
      retryEligibility: (@Sendable (InstallerJobPlanIdentity) -> Bool)? = nil,
      interruptedRetryEligibility: (@Sendable (InstallerJobPlanIdentity) -> Bool)? = nil,
      abandonEligibility: (@Sendable (InstallerJobPlanIdentity) -> Bool)? = nil,
      currentBootSessionUUID: (@Sendable () -> String?)? = nil,
      currentBootTime: (@Sendable () -> Date?)? = nil
    ) {
      self.workingDirectory = workingDirectory
      directory = workingDirectory.appendingPathComponent("installation-jobs", isDirectory: true)
      self.work = work
      self.retryEligibility =
        retryEligibility ?? { identity in
          NativeInstallerExecutor().canRetryRecoveryAuthorization(identity, in: workingDirectory)
        }
      self.interruptedRetryEligibility =
        interruptedRetryEligibility ?? { identity in
          NativeInstallerExecutor().canResumeInterruptedRecoveryAuthorization(
            identity, in: workingDirectory)
        }
      self.abandonEligibility =
        abandonEligibility ?? { identity in
          NativeInstallerExecutor().canAbandonFailedJob(identity, in: workingDirectory)
        }
      self.currentBootSessionUUID = currentBootSessionUUID ?? { Self.systemBootSessionUUID() }
      self.currentBootTime = currentBootTime ?? { Self.systemBootTime() }
      do { try load() } catch {
        loadError = error
        // Unknown persistent state cannot make an old executor safe to replace.
        try? work.beginJob()
      }
    }

    static func systemBootSessionUUID() -> String? {
      var size = 0
      guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0,
        size > 0, size <= 256
      else { return nil }
      var buffer = [UInt8](repeating: 0, count: size)
      guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
      let value = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return value.isEmpty ? nil : value
    }

    static func systemBootTime() -> Date? {
      var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
      var boot = timeval()
      var size = MemoryLayout<timeval>.stride
      guard sysctl(&mib, UInt32(mib.count), &boot, &size, nil, 0) == 0,
        size == MemoryLayout<timeval>.stride,
        boot.tv_sec > 0
      else { return nil }
      return Date(timeIntervalSince1970: Double(boot.tv_sec) + Double(boot.tv_usec) / 1_000_000)
    }

    private func isFromPriorBoot(_ record: InstallerJobRecord) -> Bool {
      if let recorded = record.bootSessionUUID, !recorded.isEmpty,
        let current = currentBootSessionUUID(), !current.isEmpty
      {
        return recorded != current
      }
      if let bootTime = currentBootTime() {
        let latestActivity = record.lastAttemptAt ?? record.createdAt
        return latestActivity < bootTime
      }
      return false
    }

    /// Returns false for an exact duplicate; no password is needed to observe it.
    func begin(_ request: InstallerJobStartRequest, initiatingUID: UInt32) throws -> Bool {
      try request.ticket.validate()
      guard EngineHandoffOperation(rawValue: request.operation) != nil,
        request.installConf.count <= InstallConf.maximumBytes
      else { throw InstallerJobError.invalidRequest }
      _ = try request.configuration()
      return try lock.withLock {
        try load()
        if let old = records[request.ticket.identifier] {
          try authorize(old, ticket: request.ticket, uid: initiatingUID)
          guard old.operation == request.operation, old.installConfDocument == request.installConf
          else {
            throw InstallerJobError.identityMismatch
          }
          return false
        }
        // Saved jobs of a hidden distribution can be finished, not started.
        guard
          AuroraInstallationSelection.allProfileIDs.contains(request.ticket.selection.profileID)
        else { throw InstallerJobError.invalidRequest }
        guard !records.values.contains(where: { $0.phase == .interrupted }) else {
          throw InstallerJobError.interrupted
        }
        try retireNonMutatingFailures()
        guard records.count < Self.maximumRecords else { throw InstallerJobError.historyFull }
        try work.beginJob()
        let now = Date()
        let record = InstallerJobRecord(
          format: 1, identifier: request.ticket.identifier, initiatingUID: initiatingUID,
          tokenDigest: request.ticket.tokenDigest, bindingDigest: request.ticket.bindingDigest,
          selection: request.ticket.selection, operation: request.operation,
          installConfDocument: request.installConf, createdAt: now, lastAttemptAt: now,
          bootSessionUUID: currentBootSessionUUID(), phase: .preparing)
        do {
          try persist(record)
          records[record.identifier] = record
          openLog(record.identifier).append(
            .progress, source: "helper",
            "Accepted installation job \(Self.shortName(record.identifier)): "
              + "\(record.operation) for \(record.selection.profileID)")
          return true
        } catch {
          work.endJob()
          throw error
        }
      }
    }

    /// The log of a job this helper started, created on first use.
    func log(for identifier: UUID) -> InstallerLogBuffer {
      lock.withLock { openLog(identifier) }
    }

    private func openLog(_ identifier: UUID) -> InstallerLogBuffer {
      if let existing = logs[identifier] { return existing }
      let buffer = InstallerLogBuffer(capacity: Self.maximumLogLines)
      logs[identifier] = buffer
      logOrder.append(identifier)
      while logOrder.count > Self.retainedLogs {
        logs.removeValue(forKey: logOrder.removeFirst())
      }
      return buffer
    }

    static func shortName(_ identifier: UUID) -> String {
      String(identifier.uuidString.lowercased().prefix(8))
    }

    func admitted(_ identifier: UUID, package: ImportedEngineHandoffPackage) throws {
      try lock.withLock {
        guard var record = records[identifier], record.phase == .preparing,
          record.bindingDigest == package.bindingDigest
        else { throw InstallerJobError.identityMismatch }
        record.plan = InstallerJobPlanIdentity(package: package)
        record.retainedPackageName = package.packageURL.lastPathComponent
        record.phase = .running
        try persist(record)
        records[identifier] = record
        logs[identifier]?.append(
          .progress, source: "helper",
          "Imported plan \(package.planDigest.prefix(12)) for \(package.deviceIdentifier) "
            + "on \(package.storeIdentifier)")
      }
    }

    /// Cleanup is authorized only by a confirmed durable terminal record.
    @discardableResult
    func finish(_ identifier: UUID, result: Result<(Data, InstallConfHandoff), any Error>) -> URL? {
      var cleanup: URL?
      var holdForInspection = false
      defer { if !holdForInspection { work.endJob() } }
      lock.withLock {
        // A failed job keeps its last step, so the app learns where it stopped
        // even if the job failed between two status requests.
        defer { if records[identifier]?.phase != .failed { steps[identifier] = nil } }
        guard var record = records[identifier] else { return }
        record.statusDetail = nil
        let retainedPackageName = record.retainedPackageName
        switch result {
        case .success(let (transcript, conf)):
          if Int64(transcript.count) <= NativeInstallerExecutor.maximumTranscriptBytes {
            record.phase = .succeeded
            record.transcript = transcript
            record.installConf = conf
            let loadedWarnings = record.plan.map { vendorWarnings(for: $0) } ?? []
            record.warnings = loadedWarnings.isEmpty ? nil : loadedWarnings
            record.retainedPackageName = nil
          } else {
            record.phase = .interrupted
          }
        case .failure(let error):
          record.phase = .failed
          record.failure = InstallerJobFailure(error: error)
          if record.recoveryAttempt != nil && record.failure?.code == "helper" {
            record.phase = .interrupted
          } else if record.failure?.diskUnchanged == true && record.recoveryAttempt == nil {
            record.retainedPackageName = nil
          } else if !retryAvailable(record) {
            // Only a retry reads the imported package again.
            record.retainedPackageName = nil
          }
        }
        do {
          try persist(record)
          if record.retainedPackageName == nil, let retainedPackageName {
            cleanup = workingDirectory.appendingPathComponent(
              retainedPackageName, isDirectory: true)
          }
        } catch {
          record.retainedPackageName = retainedPackageName
          // The old durable record remains unfinished. Never infer success or
          // replay mutation when its final durable write could not be confirmed.
          record.phase = .interrupted
          record.transcript = nil
          record.installConf = nil
        }
        records[identifier] = record
        if record.phase == .interrupted {
          interruptedWorkHoldJobIDs.insert(identifier)
        } else {
          interruptedWorkHoldJobIDs.remove(identifier)
        }
        holdForInspection = !interruptedWorkHoldJobIDs.isEmpty
        logOutcome(record)
      }
      return cleanup
    }

    private func logOutcome(_ record: InstallerJobRecord) {
      guard let log = logs[record.identifier] else { return }
      let name = Self.shortName(record.identifier)
      switch record.phase {
      case .succeeded:
        log.append(.progress, source: "helper", "Installation job \(name) finished")
      case .failed:
        guard let failure = record.failure else { return }
        var detail = "\(failure.code)"
        if let reason = failure.reason {
          detail += ", reason \(EngineFailureReason(rawValue: reason) ?? .unclassified)"
        }
        if let status = failure.exitStatus { detail += ", exit \(status)" }
        detail += failure.diskUnchanged ? ", disk unchanged" : ", disk may have changed"
        log.append(
          .error, source: "helper",
          "Installation job \(name) failed (\(detail))"
            + (failure.summary.isEmpty ? "" : ": \(failure.summary)"))
      case .interrupted:
        log.append(
          .error, source: "helper",
          "Installation job \(name) stopped before its result was saved; it is kept for inspection"
        )
      case .preparing, .running:
        break
      }
    }

    /// The step a job is on, for status while it runs. Moving to a new step
    /// clears any previous step's live detail.
    func note(_ identifier: UUID, step: String) {
      lock.withLock {
        guard var record = records[identifier],
          record.phase == .preparing || record.phase == .running
        else { return }
        if steps[identifier] != step {
          steps[identifier] = step
          record.statusDetail = nil
          records[identifier] = record
        }
      }
    }

    /// Short live progress detail for the step a running job is on.
    func noteDetail(_ identifier: UUID, detail: String?) {
      lock.withLock {
        guard var record = records[identifier],
          record.phase == .preparing || record.phase == .running
        else { return }
        let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        record.statusDetail = trimmed?.isEmpty == false ? trimmed : nil
        records[identifier] = record
      }
    }

    func status(_ request: InstallerJobStatusRequest, initiatingUID: UInt32) throws
      -> InstallerJobSnapshot
    {
      try request.ticket.validate()
      let (record, step, detail) = try lock.withLock {
        try load()
        guard let record = records[request.ticket.identifier] else {
          throw InstallerJobError.unavailable
        }
        try authorize(record, ticket: request.ticket, uid: initiatingUID)
        let running = record.phase == .preparing || record.phase == .running
        return (
          record, running || record.phase == .failed ? steps[record.identifier] : nil,
          running ? record.statusDetail : nil
        )
      }
      let (journal, offset) = readJournal(record, offset: request.journalOffset)
      // The app refuses a reply over 12 MB. A transcript can take most of
      // that, as base64; the log gets what is left.
      let used = ((record.transcript?.count ?? 0) + journal.count) * 4 / 3 + 65_536
      let room = min(InstallerLogBatch.maximumBytes, max(0, Self.maximumReplyBytes - used))
      let log = request.logSequence.flatMap { cursor in
        lock.withLock { logs[record.identifier] }?.entries(
          after: cursor, ring: request.logRing, maximumBytes: room)
      }
      var snapshot = InstallerJobSnapshot(
        identifier: record.identifier, bindingDigest: record.bindingDigest,
        selection: record.selection, phase: record.phase, plan: record.plan,
        transcript: record.transcript, installConf: record.installConf, failure: record.failure,
        journal: journal, journalOffset: offset, recoveryAttempt: record.recoveryAttempt,
        recoveryRetryAvailable: retryAvailable(record),
        startOverAvailable: abandonAvailable(record), preparationStep: step,
        statusDetail: detail, startedAt: record.createdAt)
      snapshot.log = log
      snapshot.warnings = record.warnings
      return snapshot
    }

    /// Start over: sets a failed or provably dead interrupted job aside once
    /// the person chose to. A failed job qualifies when it never reached the
    /// disk or its journal verifies as this plan's and no process still holds
    /// the journal lease. An interrupted job qualifies when it came from a
    /// prior boot or its journal lease confirms no process still runs. A
    /// preparing, running or succeeded job is never set aside. The record
    /// moves to `abandoned-installation-jobs`; the journal and its evidence
    /// stay where they are, so removal can still undo a partial fresh install
    /// from them. Returns the retained package for cleanup.
    func abandon(_ request: InstallerJobAbandonRequest, initiatingUID: UInt32) throws -> URL? {
      try request.ticket.validate()
      return try lock.withLock {
        try load()
        guard var record = records[request.ticket.identifier] else {
          throw InstallerJobError.unavailable
        }
        try authorize(record, ticket: request.ticket, uid: initiatingUID)
        guard abandonAvailable(record) else { throw InstallerJobError.invalidRequest }
        let name = record.identifier.uuidString.lowercased() + ".json"
        record.abandonedAt = Date()
        try PrivateInstallerJobFiles(
          directory: workingDirectory.appendingPathComponent(
            "abandoned-installation-jobs", isDirectory: true)
        ).write(JSONEncoder().encode(record), name: name, maximumBytes: Self.maximumRecordBytes)
        try PrivateInstallerJobFiles(directory: directory).remove(name)
        records.removeValue(forKey: record.identifier)
        logs.removeValue(forKey: record.identifier)
        steps.removeValue(forKey: record.identifier)
        logOrder.removeAll { $0 == record.identifier }
        let hadInterruptedHold = !interruptedWorkHoldJobIDs.isEmpty
        interruptedWorkHoldJobIDs.remove(record.identifier)
        if hadInterruptedHold && interruptedWorkHoldJobIDs.isEmpty,
          !records.values.contains(where: { $0.phase == .preparing || $0.phase == .running })
        {
          work.endJob()
        }
        return record.retainedPackageName.map {
          workingDirectory.appendingPathComponent($0, isDirectory: true)
        }
      }
    }

    func beginRecoveryRetry(_ request: InstallerJobRecoveryRequest, initiatingUID: UInt32) throws
      -> Bool
    {
      try request.ticket.validate()
      return try lock.withLock {
        try load()
        guard var record = records[request.ticket.identifier] else {
          throw InstallerJobError.unavailable
        }
        try authorize(record, ticket: request.ticket, uid: initiatingUID)
        if record.recoveryAttempts?.contains(request.attempt) == true {
          guard record.recoveryAttempt == request.attempt else {
            throw InstallerJobError.identityMismatch
          }
          return false
        }
        guard retryAvailable(record) else { throw InstallerJobError.invalidRequest }
        guard (record.recoveryAttempts?.count ?? 0) < 256 else {
          throw InstallerJobError.historyFull
        }
        // Only consume the interrupted work hold if this record is its sole owner.
        // If any other same-boot interrupted record owns a hold, `work.beginJob()`
        // rejects this retry while preserving that other record's hold.
        let consumesInterruptedHold =
          record.phase == .interrupted && interruptedWorkHoldJobIDs == [record.identifier]
        if !consumesInterruptedHold { try work.beginJob() }
        record.lastAttemptAt = Date()
        record.bootSessionUUID = currentBootSessionUUID()
        record.recoveryAttempt = request.attempt
        record.recoveryAttempts = (record.recoveryAttempts ?? []) + [request.attempt]
        record.phase = .preparing
        record.failure = nil
        record.transcript = nil
        record.installConf = nil
        record.statusDetail = nil
        record.warnings = nil
        do {
          try persist(record)
          records[record.identifier] = record
          steps[record.identifier] = nil
          if consumesInterruptedHold { interruptedWorkHoldJobIDs.remove(record.identifier) }
          openLog(record.identifier).append(
            .progress, source: "helper",
            "Retrying Recovery authorization for job \(Self.shortName(record.identifier))")
          return true
        } catch {
          if !consumesInterruptedHold { work.endJob() }
          throw error
        }
      }
    }

    func recoveryContext(_ identifier: UUID) throws -> InstallerJobRecoveryContext {
      try lock.withLock {
        guard let record = records[identifier], record.recoveryAttempt != nil,
          record.phase == .preparing, let identity = record.plan,
          let name = record.retainedPackageName
        else { throw InstallerJobError.invalidRequest }
        return InstallerJobRecoveryContext(
          packageName: name, identity: identity, installConf: record.installConfDocument)
      }
    }

    func canRetryNow(_ identity: InstallerJobPlanIdentity) -> Bool { retryEligibility(identity) }

    /// Imported packages hold a full payload. Before any request, keep only
    /// those a job can still retry or inspect: a finished job that can no
    /// longer be retried gives up its package, and a package no job names is
    /// removed. Interrupted jobs keep theirs.
    func removeUnusedPackages() {
      // Unknown persistent state never authorizes removing anything.
      let referenced: Set<String>? = lock.withLock {
        guard (try? load()) != nil else { return nil }
        for (identifier, var record) in records {
          guard let name = record.retainedPackageName,
            record.phase == .succeeded || (record.phase == .failed && !retryAvailable(record))
          else { continue }
          record.retainedPackageName = nil
          guard (try? persist(record)) != nil else { continue }
          records[identifier] = record
          try? FileManager.default.removeItem(
            at: workingDirectory.appendingPathComponent(name, isDirectory: true))
        }
        return Set(records.values.compactMap(\.retainedPackageName))
      }
      guard let referenced,
        let names = try? FileManager.default.contentsOfDirectory(atPath: workingDirectory.path)
      else { return }
      for name in names
      where name.hasPrefix(EngineHandoffPackageImporter.importedPrefix)
        && !referenced.contains(name)
      {
        let url = workingDirectory.appendingPathComponent(name, isDirectory: true)
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
        try? FileManager.default.removeItem(at: url)
      }
    }

    private func vendorWarnings(for plan: InstallerJobPlanIdentity) -> [String] {
      guard
        let journalURL = EngineJournalLocator.journalURL(
          workingDirectory: workingDirectory, bindingDigest: plan.bindingDigest),
        let files = try? PrivateInstallerJobFiles(
          directory: journalURL.deletingLastPathComponent()),
        let bytes = try? files.read(
          journalURL.lastPathComponent + ".native-vendor-firmware.evidence",
          maximumBytes: 1 << 20),
        let receipt = try? JSONDecoder().decode(NativeVendorFirmware.Receipt.self, from: bytes),
        receipt.plan == plan.planDigest,
        let warning = receipt.audioTuningWarning, !warning.isEmpty
      else { return [] }
      return [warning]
    }

    private func retryAvailable(_ record: InstallerJobRecord) -> Bool {
      guard record.retainedPackageName != nil, let identity = record.plan else { return false }
      if record.phase == .interrupted { return interruptedRetryEligibility(identity) }
      guard record.phase == .failed,
        record.failure?.code == "recovery"
          || (record.failure?.code == "engine" && record.failure?.diskUnchanged == false)
          || (record.recoveryAttempt != nil && record.failure?.code == "credentials")
      else { return false }
      return retryEligibility(identity)
    }

    private func abandonAvailable(_ record: InstallerJobRecord) -> Bool {
      switch record.phase {
      case .failed:
        guard let identity = record.plan else { return true }
        return abandonEligibility(identity)
      case .interrupted:
        if isFromPriorBoot(record) { return true }
        guard let identity = record.plan else { return false }
        return abandonEligibility(identity)
      case .preparing, .running, .succeeded:
        return false
      }
    }

    private func authorize(_ record: InstallerJobRecord, ticket: InstallerJobTicket, uid: UInt32)
      throws
    {
      guard record.initiatingUID == uid, record.tokenDigest == ticket.tokenDigest,
        record.bindingDigest == ticket.bindingDigest, record.selection == ticket.selection
      else { throw InstallerJobError.identityMismatch }
    }

    private func load() throws {
      if let loadError { throw loadError }
      guard !loaded else { return }
      var status = stat()
      if lstat(directory.path, &status) != 0 {
        guard errno == ENOENT else { throw InstallerJobError.unsafeState }
        loaded = true
        return
      }
      let files = try PrivateInstallerJobFiles(directory: directory)
      let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        .filter { !$0.hasPrefix(".pending-") }
      guard names.count <= Self.maximumRecords else { throw InstallerJobError.historyFull }
      var restored = [UUID: InstallerJobRecord]()
      for name in names {
        guard let data = try files.read(name, maximumBytes: Self.maximumRecordBytes) else {
          throw InstallerJobError.unsafeState
        }
        var record = try JSONDecoder().decode(InstallerJobRecord.self, from: data)
        guard record.format == 1, name == record.identifier.uuidString.lowercased() + ".json",
          SHA256Digest(rawValue: record.bindingDigest) != nil,
          SHA256Digest(rawValue: record.tokenDigest) != nil
        else { throw InstallerJobError.unsafeState }
        if record.phase == .preparing || record.phase == .running {
          record.phase = .interrupted
          record.statusDetail = nil
          try persist(record)
        }
        restored[record.identifier] = record
      }
      records = restored
      loaded = true
      let sameBootInterrupted = Set(
        records.values
          .filter { $0.phase == .interrupted && !isFromPriorBoot($0) }
          .map(\.identifier)
      )
      if !sameBootInterrupted.isEmpty {
        // A child of the previous helper from this boot may still be alive. Keep
        // every existing privileged operation and helper replacement blocked
        // pending inspection.
        try work.beginJob()
        interruptedWorkHoldJobIDs = sameBootInterrupted
      }
    }

    private func retireNonMutatingFailures() throws {
      let failures = records.values.filter {
        $0.phase == .failed && $0.failure?.diskUnchanged == true && $0.retainedPackageName == nil
      }.sorted { $0.createdAt < $1.createdAt }
      guard failures.count >= 8 else { return }
      let files = try PrivateInstallerJobFiles(directory: directory)
      for old in failures.prefix(failures.count - 7) {
        try files.remove(old.identifier.uuidString.lowercased() + ".json")
        records.removeValue(forKey: old.identifier)
      }
    }

    private func persist(_ record: InstallerJobRecord) throws {
      try PrivateInstallerJobFiles(directory: directory).write(
        JSONEncoder().encode(record), name: record.identifier.uuidString.lowercased() + ".json",
        maximumBytes: Self.maximumRecordBytes)
    }

    private func readJournal(_ record: InstallerJobRecord, offset: UInt64) -> (Data, UInt64) {
      guard record.plan != nil,
        let url = EngineJournalLocator.journalURL(
          workingDirectory: workingDirectory, bindingDigest: record.bindingDigest)
      else { return (Data(), offset) }
      let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
      guard fd >= 0 else { return (Data(), offset) }
      defer { Darwin.close(fd) }
      var status = stat()
      guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
        status.st_mode & 0o077 == 0, status.st_uid == geteuid(), status.st_nlink == 1,
        status.st_size >= 0, status.st_size <= NativeInstallerExecutor.maximumTranscriptBytes
      else { return (Data(), offset) }
      let start = offset <= UInt64(status.st_size) ? offset : 0
      guard Darwin.lseek(fd, off_t(start), SEEK_SET) >= 0,
        let bytes = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(
          upToCount: 262_144),
        let newline = bytes.lastIndex(of: 0x0A)
      else { return (Data(), start) }
      let complete = Data(bytes[...newline])
      return (complete, start + UInt64(complete.count))
    }
  }

  /// Descriptor-relative, private atomic storage shared by root records and GUI hints.
  final class PrivateInstallerJobFiles {
    private let fd: Int32

    init(directory: URL) throws {
      if mkdir(directory.path, 0o700) != 0 && errno != EEXIST {
        throw InstallerJobError.unsafeState
      }
      let opened = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
      guard opened >= 0 else { throw InstallerJobError.unsafeState }
      var status = stat()
      guard fstat(opened, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
        status.st_mode & 0o077 == 0, status.st_uid == geteuid()
      else {
        Darwin.close(opened)
        throw InstallerJobError.unsafeState
      }
      fd = opened
    }

    deinit { Darwin.close(fd) }

    private func validateName(_ name: String) throws {
      guard !name.isEmpty, name.utf8.count <= 128,
        name.utf8.allSatisfy({
          (48...57).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46
        }),
        name != ".", name != ".."
      else { throw InstallerJobError.unsafeState }
    }

    func read(_ name: String, maximumBytes: Int) throws -> Data? {
      try validateName(name)
      let file = openat(fd, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
      guard file >= 0 else {
        if errno == ENOENT { return nil }
        throw InstallerJobError.unsafeState
      }
      defer { Darwin.close(file) }
      var status = stat()
      guard fstat(file, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
        status.st_mode & 0o077 == 0, status.st_uid == geteuid(), status.st_nlink == 1,
        status.st_size >= 0, status.st_size <= Int64(maximumBytes),
        let bytes = try FileHandle(fileDescriptor: file, closeOnDealloc: false).read(
          upToCount: maximumBytes + 1),
        bytes.count == Int(status.st_size)
      else { throw InstallerJobError.unsafeState }
      return bytes
    }

    func write(_ data: Data, name: String, maximumBytes: Int) throws {
      try validateName(name)
      guard data.count <= maximumBytes else { throw InstallerJobError.unsafeState }
      let temporary = ".pending-" + UUID().uuidString.lowercased()
      let file = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
      guard file >= 0 else { throw InstallerJobError.unsafeState }
      defer {
        Darwin.close(file)
        unlinkat(fd, temporary, 0)
      }
      try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: data)
      guard fsync(file) == 0, renameat(fd, temporary, fd, name) == 0, fsync(fd) == 0 else {
        throw InstallerJobError.unsafeState
      }
    }

    func remove(_ name: String) throws {
      try validateName(name)
      guard unlinkat(fd, name, 0) == 0 || errno == ENOENT, fsync(fd) == 0 else {
        throw InstallerJobError.unsafeState
      }
    }
  }
  public enum InstallerJobObservation {
    @TaskLocal static var statusDetailObserver: (@Sendable (String?) -> Void)?

    /// Runs `body` while delivering each live `statusDetail` change observed
    /// from the helper's job status snapshots.
    public static func observingStatusDetail<T>(
      _ observer: @escaping @Sendable (String?) -> Void,
      isolation: isolated (any Actor)? = #isolation,
      _ body: () async throws -> T
    ) async rethrows -> T {
      try await $statusDetailObserver.withValue(observer) {
        try await body()
      }
    }

    /// Waits until the helper answers a ping. Right after the installer
    /// package replaces the helper, a connection can fail at once, or go
    /// unanswered, until launchd starts the new helper, and a pending job
    /// looked up then seems lost. Any other error is thrown at once. After
    /// `attempts` unanswered pings, a second apart, the helper is reported
    /// unavailable.
    static func waitForHelper(
      attempts: Int = 20, ping: @escaping @Sendable () async throws -> Void,
      sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws {
      var failed = 0
      while true {
        do {
          try await ping()
          return
        } catch let error as EngineXPCSubmissionError
          where error == .connectionFailed || error == .helperUnresponsive
        {
          failed += 1
          guard failed < attempts else { throw InstallerJobError.unavailable }
          try await sleep(.seconds(1))
        }
      }
    }

    static func wait(
      fetch: @escaping @Sendable (UInt64) async throws -> InstallerJobSnapshot,
      journal: (@Sendable (Data) -> Void)? = nil,
      preparation: (@Sendable (String) -> Void)? = nil,
      statusDetail: (@Sendable (String?) -> Void)? = nil,
      startedAt: (@Sendable (Date) -> Void)? = nil,
      sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> InstallerJobSnapshot {
      let detailObserver = statusDetail ?? Self.statusDetailObserver
      var offset: UInt64 = 0
      var lostConnections = 0
      var running = false
      var step: String?
      var detail: String?
      var reportedStart = false
      while true {
        do {
          let snapshot = try await fetch(offset)
          lostConnections = 0
          running = true
          offset = snapshot.journalOffset
          if !reportedStart, let started = snapshot.startedAt {
            reportedStart = true
            startedAt?(started)
          }
          if let current = snapshot.preparationStep, current != step {
            step = current
            preparation?(current)
          }
          if snapshot.statusDetail != detail {
            detail = snapshot.statusDetail
            detailObserver?(detail)
          }
          if !snapshot.journal.isEmpty { journal?(snapshot.journal) }
          switch snapshot.phase {
          case .preparing, .running:
            // Come back soon while the journal or the log has more to give.
            let busy = !snapshot.journal.isEmpty || snapshot.log?.more == true
            try await sleep(busy ? .milliseconds(100) : .seconds(1))
          case .succeeded, .failed, .interrupted:
            if detail != nil {
              detail = nil
              detailObserver?(nil)
            }
            if let transcript = snapshot.transcript { journal?(transcript) }
            return snapshot
          }
        } catch let error as EngineXPCSubmissionError
          where error == .helperUnresponsive && running
        {
          // A helper that has exited fails fast and launchd restarts it, so
          // silence while the job runs means macOS is busy, as during the
          // fsck_apfs that stalls the Mac before an APFS resize. The job keeps
          // running whatever the app does; giving up would only advise a quit.
          try await sleep(.seconds(1))
        } catch let error as EngineXPCSubmissionError
          where error == .connectionFailed || error == .helperUnresponsive
        {
          lostConnections += 1
          guard lostConnections <= 8 else { throw InstallerJobError.unavailable }
          try await sleep(.seconds(1))
        } catch let error as InstallerJobError where error == .unavailable {
          lostConnections += 1
          guard lostConnections <= 8 else { throw error }
          try await sleep(.seconds(1))
        }
      }
    }
  }
#endif
