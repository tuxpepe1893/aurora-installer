#if os(macOS)
  import Foundation
  import Darwin
  import IOKit.pwr_mgt
  import RecoveryAccountCore

  public enum EngineHandoffOperation: String, Equatable, Sendable {
    case install
    case retryRecoveryAuthorization = "retry-recovery-authorization"
    /// A Reset package used only to stage its Stage 1 for Recovery.
    case updateStage1 = "update-stage1"
  }

  public protocol ImportedEngineHandoffExecuting: Sendable {
    func execute(
      _ package: ImportedEngineHandoffPackage,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation
    ) async throws -> Data

    func execute(
      _ package: ImportedEngineHandoffPackage,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation,
      installConf: InstallConf?
    ) async throws -> Data
  }

  extension ImportedEngineHandoffExecuting {
    public func execute(
      _ package: ImportedEngineHandoffPackage,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation,
      installConf _: InstallConf?
    ) async throws -> Data {
      guard package.installationIntent != .reinstall else {
        throw ClosedEngineHelperError.invalidOperation
      }
      return try await execute(package, authorization: authorization, operation: operation)
    }
  }

  public enum ClosedEngineHelperError: Error, Equatable, Sendable {
    case busy
    case invalidOperation
    case invalidMachineOwnerCredentials
    case invalidClientRequirement
    case unsupportedDevice(String)
    case transcriptDeviceMismatch
    case transcriptIncomplete
    case transcriptPlanMismatch
    case installConfPlanIncomplete
    case installConfTargetMismatch
    case installConfReplay
    /// A removal completed and the helper is uninstalling itself; it takes
    /// no more work. The app sets up a fresh helper for the next action.
    /// Last, so the bridged error codes of the earlier cases never change.
    case retiring
    /// An app from another build is replacing this helper; it takes no new
    /// work meanwhile, so replacing it can never cut a job short.
    case beingReplaced
  }

  /// The bridged domain crosses XPC, and an app recognises a busy, retiring
  /// or replaced helper by it, including an app and helper from different
  /// builds. Swift would derive it from the module name, which has changed
  /// since earlier builds, so it keeps the domain those builds use.
  extension ClosedEngineHelperError: CustomNSError {
    public static var errorDomain: String {
      "OmarchyAppleInstallerTrustCore.ClosedEngineHelperError"
    }
  }

  /// Whether the helper is idle, working on a job, or held for replacement by
  /// one app. One lock decides it, so "may it be replaced?" and "may this job
  /// start?" never both say yes, and only one app at a time holds it.
  final class HelperWorkState: @unchecked Sendable {
    private enum Phase {
      case idle
      case working
      case replacing(token: String, since: ContinuousClock.Instant)
    }

    private let lock = NSLock()
    private var phase = Phase.idle
    /// A hold that is neither renewed nor released (a crashed app) stops
    /// blocking work after this long. The holder renews it immediately before
    /// it replaces the helper, so a lapse never lets it replace a working one.
    private let replacementLapse: TimeInterval

    init(replacementLapse: TimeInterval = 120) {
      self.replacementLapse = replacementLapse
    }

    /// Measured on a monotonic clock, so a change to the system time never
    /// shortens or stretches a hold.
    private func lapsed(_ since: ContinuousClock.Instant) -> Bool {
      ContinuousClock.now - since > .seconds(replacementLapse)
    }

    func beginJob() throws {
      try lock.withLock {
        switch phase {
        case .idle:
          phase = .working
        case .working:
          throw ClosedEngineHelperError.busy
        case .replacing(_, let since):
          guard lapsed(since) else { throw ClosedEngineHelperError.beingReplaced }
          phase = .working
        }
      }
    }

    func endJob() {
      lock.withLock {
        if case .working = phase { phase = .idle }
      }
    }

    /// True when no job runs and no other app holds the replacement. The
    /// same token renews its hold; from then on no job starts until it is
    /// released or lapses.
    func beginReplacement(token: String) -> Bool {
      lock.withLock {
        switch phase {
        case .working:
          return false
        case .replacing(let holder, let since) where holder != token && !lapsed(since):
          return false
        case .idle, .replacing:
          phase = .replacing(token: token, since: ContinuousClock.now)
          return true
        }
      }
    }

    /// Releases the hold, only for the app that holds it.
    func cancelReplacement(token: String) {
      lock.withLock {
        if case .replacing(let holder, _) = phase, holder == token { phase = .idle }
      }
    }

    var isIdle: Bool {
      lock.withLock {
        if case .idle = phase { return true }
        return false
      }
    }
  }

  /// Whether the helper has started retiring; read without the server's actor.
  final class HelperRetirementFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
  }

  public actor ClosedEngineHelperServer {

    private let workingDirectory: URL
    private let credentialValidator: any MachineOwnerCredentialValidating
    private let executor: any ImportedEngineHandoffExecuting
    private let importer: EngineHandoffPackageImporter
    private let removalDisks: any RemovalDiskOperating
    /// Erase to free space reads the disk with container facts, as inspection does.
    private let removalCollect: @Sendable () throws -> NativeCollectedDisk
    private let removalAdminValidator: @Sendable (MachineOwnerAuthorization) throws -> Void
    private let espDisks: any InstallConfESPDiskOperating
    private let selfUninstaller: any HelperSelfUninstalling
    private let retirementCollect:
      @Sendable () throws -> NativeAPFSStartJournalRetirement.LiveDiskFacts
    /// Jobs and replacement share this state; see `HelperWorkState`.
    nonisolated let work: HelperWorkState
    nonisolated let jobs: InstallerJobRegistry
    /// Set once a completed operation starts retiring the helper. A retiring
    /// helper answers pings with no, so the app treats it as gone, and the
    /// replacement gate already refuses new work.
    public nonisolated var isRetiring: Bool { retirement.isSet }
    private nonisolated let retirement = HelperRetirementFlag()
    private var completedInstallPlan: CompletedEngineInstallPlan?
    private var installConfConsumed = false
    private var recoveryAccountTargets: [String: (CompletedRecoveryInstallation, Date)] = [:]
    private var removalPlan: (ticket: AuroraRemovalTicket, plan: AuroraRemovalPlan, expires: Date)?

    public init(
      workingDirectory: URL,
      executor: any ImportedEngineHandoffExecuting,
      credentialValidator: any MachineOwnerCredentialValidating =
        OpenDirectoryMachineOwnerCredentialValidator(),
      selfUninstaller: any HelperSelfUninstalling = NoHelperSelfUninstall()
    ) {
      self.workingDirectory = workingDirectory
      self.executor = executor
      self.credentialValidator = credentialValidator
      self.selfUninstaller = selfUninstaller
      let workState = HelperWorkState()
      work = workState
      jobs = InstallerJobRegistry(workingDirectory: workingDirectory, work: workState)
      importer = EngineHandoffPackageImporter()
      removalDisks = MacRemovalDiskOperator()
      removalCollect = {
        try NativeDiskCollector().collect(host: AppleSiliconHostInspector().inspect())
      }
      removalAdminValidator = requireRemovalAdministrator
      espDisks = DiskutilInstallConfESPOperator()
      retirementCollect = { try NativeAPFSStartJournalRetirement.LiveDiskFacts.live() }
    }

    init(
      workingDirectory: URL, executor: any ImportedEngineHandoffExecuting,
      credentialValidator: any MachineOwnerCredentialValidating,
      removalDisks: any RemovalDiskOperating,
      removalCollect: @escaping @Sendable () throws -> NativeCollectedDisk = {
        throw RemovalFailure(message: RemovalText.eraseUnreadable)
      },
      removalAdminValidator: @escaping @Sendable (MachineOwnerAuthorization) throws -> Void,
      espDisks: any InstallConfESPDiskOperating = DiskutilInstallConfESPOperator(),
      selfUninstaller: any HelperSelfUninstalling = NoHelperSelfUninstall(),
      work: HelperWorkState = HelperWorkState(),
      retryEligibility: (@Sendable (InstallerJobPlanIdentity) -> Bool)? = nil,
      currentBootSessionUUID: (@Sendable () -> String?)? = nil,
      currentBootTime: (@Sendable () -> Date?)? = nil,
      retirementCollect:
        @escaping @Sendable () throws -> NativeAPFSStartJournalRetirement.LiveDiskFacts = {
          try NativeAPFSStartJournalRetirement.LiveDiskFacts.live()
        }
    ) {
      self.workingDirectory = workingDirectory
      self.executor = executor
      self.credentialValidator = credentialValidator
      self.selfUninstaller = selfUninstaller
      self.work = work
      jobs = InstallerJobRegistry(
        workingDirectory: workingDirectory, work: work, retryEligibility: retryEligibility,
        currentBootSessionUUID: currentBootSessionUUID, currentBootTime: currentBootTime)
      importer = EngineHandoffPackageImporter()
      self.removalDisks = removalDisks
      self.removalCollect = removalCollect
      self.removalAdminValidator = removalAdminValidator
      self.espDisks = espDisks
      self.retirementCollect = retirementCollect
    }

    /// Run once when the helper starts, before it accepts a connection:
    /// imported packages that no job can retry, and those no job names, are
    /// removed. Each holds a full payload.
    public nonisolated func removeUnusedImports() {
      jobs.removeUnusedPackages()
    }

    nonisolated func retireUnmutatedAPFSStartJournal(
      for identity: InstallerJobPlanIdentity, retirement: UUID
    ) {
      _ = NativeAPFSStartJournalRetirement.retireAfterAbandonIfUnmutated(
        identity: identity, in: workingDirectory, retirement: retirement,
        collect: retirementCollect)
    }

    /// Run once when the helper starts, before it accepts a connection:
    /// orphaned `native-recovery-*` staging directories are removed only when
    /// no active or same-boot interrupted job holds the helper's work state.
    public nonisolated func removeOrphanedRecoveryStaging() {
      guard work.isIdle else { return }
      NativeRecoveryTemplate.removeOrphanedStagingDirectories(in: workingDirectory)
    }

    /// Called only after a successful completion reply has been sent. A
    /// replacement hold refuses new work until the helper unregisters.
    func retireAfterCompletion() {
      guard selfUninstaller.shouldRetire else { return }
      guard work.beginReplacement(token: UUID().uuidString) else { return }
      retirement.set()
      selfUninstaller.uninstallAfterRemoval()
    }

    public func recoveryAccount(
      action: String, ticket: String, username: String, password: Data,
      recoveryTemplate: Data
    )
      async throws -> RecoveryAccountReply
    {
      guard !isRetiring else { throw ClosedEngineHelperError.retiring }
      guard ["inspect", "handoff", "prepare", "finalize"].contains(action) else {
        throw ClosedEngineHelperError.invalidOperation
      }
      let updatesTemplate = action == "handoff" || action == "prepare"
      guard updatesTemplate == !recoveryTemplate.isEmpty,
        UInt64(recoveryTemplate.count) <= NativeRecoveryTemplate.maximumArchiveBytes
      else { throw NativeRecoveryTemplateError.unsafeTemplate }
      try work.beginJob()
      defer { work.endJob() }
      let directory = workingDirectory
      if action == "inspect" {
        guard
          let completed = try await Task.detached(operation: {
            try RecoveryAccountHandoff.discover(in: directory)
          }).value
        else { return RecoveryAccountReply() }
        let id = UUID().uuidString
        recoveryAccountTargets = recoveryAccountTargets.filter { $0.value.1 > Date() }
        recoveryAccountTargets[id] = (completed, Date().addingTimeInterval(1800))
        let record = try await Task.detached {
          try RecoveryAccountInstaller.inspect(completed.target)
        }.value
        return RecoveryAccountReply(ticket: id, target: completed.target, record: record)
      }
      guard let (approved, expiry) = recoveryAccountTargets[ticket], expiry > Date(),
        let observed = try await Task.detached(operation: {
          try RecoveryAccountHandoff.discover(in: directory, binding: approved.binding)
        }).value,
        observed == approved
      else {
        throw AccountSetupFailure(
          "The account target changed or expired. Reopen this installer to inspect it again.")
      }
      // Only a repair of the startup disk sends a password with the hand-off.
      let startup =
        action == "handoff" && !password.isEmpty
        ? try MachineOwnerAuthorization(username: username, password: password) : nil
      let validator = credentialValidator
      let record: RecoveryAccountRecord? = try await Task.detached {
        if action == "handoff" {
          if let startup {
            try RecoveryAccountHandoff.selectStartup(
              observed.target, authorization: startup,
              accepts: {
                (try? validator.validate($0)) != nil
                  && OpenDirectoryAdministratorMembership().isAdministrator($0.username)
              })
          }
          try RecoveryAccountHandoff.requireStartupSelection(for: observed.target)
          try NativeRecoveryTemplate.refresh(data: recoveryTemplate, in: directory)
          try RecoveryAccountHandoff.updateRecoveryApp(for: observed.target, resumeAccount: true)
          try RecoveryAccountHandoff.requireStartupSelection(for: observed.target)
          return try RecoveryAccountInstaller.inspect(observed.target)
        }
        if action == "prepare" {
          try NativeRecoveryTemplate.refresh(data: recoveryTemplate, in: directory)
          try RecoveryAccountHandoff.updateRecoveryApp(for: observed.target)
          return try RecoveryAccountInstaller.prepare(
            observed.target, username: username, password: password)
        }
        return try RecoveryAccountInstaller.finalize(observed.target, password: password)
      }.value
      recoveryAccountTargets[ticket] = (observed, Date().addingTimeInterval(1800))
      return RecoveryAccountReply(ticket: ticket, target: observed.target, record: record)
    }

    /// - Parameter erasing: Erase on the Partitions screen: the chosen row's
    ///   first partition. Its partitions are deleted and their extent stays
    ///   unallocated. Nil for removal, which returns the space to macOS.
    public func removal(
      ticketID: UUID?, confirmation: String, authorization: MachineOwnerAuthorization?,
      erasing: String? = nil
    ) async throws -> AuroraRemovalReply {
      guard !isRetiring else { throw ClosedEngineHelperError.retiring }
      try work.beginJob()
      defer { work.endJob() }
      try requireNoInterruptedRemoval()
      let disks = removalDisks
      let collect = removalCollect
      let validateAdministrator = removalAdminValidator
      // A partial fresh install is removed only on its own journal's proof.
      let journals = NativeRemovalInstallJournals(
        workingDirectory: workingDirectory, owner: geteuid())
      if ticketID == nil {
        removalPlan = nil
        let plan = try await Task.detached {
          if let erasing {
            return try AuroraRemovalPlan(erasing: erasing, disks: disks, collect: collect)
          }
          return try AuroraRemovalPlan(disks: disks, journals: journals)
        }.value
        let ticket = plan.ticket(id: UUID())
        removalPlan = (ticket, plan, Date().addingTimeInterval(300))
        return AuroraRemovalReply(ticket: ticket, message: plan.summary)
      }
      // A ticket is used only by the request that asked for its kind: an
      // erase ticket never runs as removal, nor removal as an erase.
      guard let authorization, let approved = removalPlan,
        approved.ticket.id == ticketID, approved.expires > Date(),
        confirmation == approved.ticket.confirmation,
        approved.plan.erased?.anchor == erasing?.uppercased()
      else {
        throw RemovalFailure(
          message:
            "The confirmation is incorrect or has expired. Close this window and review removal again. Nothing was changed."
        )
      }
      // One use only, including failures. A fresh review must obtain a new plan.
      removalPlan = nil
      let validator = credentialValidator
      let workingDirectory = self.workingDirectory
      let journalURL = workingDirectory.appendingPathComponent(
        "removal-\(approved.ticket.id.uuidString).json")
      let reply = await Task.detached {
        var phase = "checking"
        do {
          do { try validator.validate(authorization) } catch {
            throw RemovalFailure(message: "The macOS account or password was not accepted.")
          }
          try validateAdministrator(authorization)
          let executor = AuroraRemovalExecutor(disks: disks, journals: journals, collect: collect)
          try executor.execute(approved.plan, authorization: authorization) { next in
            // The private journal is durable before each mutation, without credentials.
            let journal = RemovalJournal(plan: approved.plan, phase: next)
            try JSONEncoder().encode(journal).write(to: journalURL, options: .atomic)
            let file = try FileHandle(forWritingTo: journalURL)
            try file.synchronize()
            try file.close()
            let directory = open(workingDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard directory >= 0 else {
              throw RemovalFailure(message: "The removal record couldn’t be saved.")
            }
            defer { Darwin.close(directory) }
            guard fsync(directory) == 0 else {
              throw RemovalFailure(message: "The removal record couldn’t be saved.")
            }
            phase = next
          }
          let name = approved.plan.installation?.name ?? approved.plan.partial?.name
          var message: String
          if let erased = approved.plan.erased {
            message =
              "“\(erased.name)” was erased. Its space is now \(RemovalText.size(erased.freedBytes)) of unallocated free space that you can install into."
          } else {
            message =
              name.map {
                "“\($0)” and its data have been removed. The freed space is now part of macOS."
              } ?? "The free space is now part of macOS."
          }
          do {
            if let erased = approved.plan.erased {
              try retireExecutionJournals(
                in: workingDirectory, removal: approved.ticket.id,
                overlapping: erased.extent(of: approved.plan.members))
            } else {
              try retireExecutionJournals(in: workingDirectory, removal: approved.ticket.id)
            }
          } catch {
            message +=
              " The installer couldn’t clear its record of the earlier installation, so installing again at the same size may not work."
          }
          return AuroraRemovalReply(completed: true, message: message)
        } catch let stopped as RemovalStopped {
          // The disk is the reviewed layout minus what went; nothing to review.
          let plan = approved.plan
          var message: String
          if let erased = plan.erased {
            message =
              stopped.removed.isEmpty
              ? "Erase stopped: \(stopped.detail) Nothing was erased, and the disk is as it was."
              : "Erase stopped after \(stopped.removed.count) of its \(stopped.total) partitions of “\(erased.name)” were erased: \(stopped.detail) The rest is as it was; check the disk again to erase it."
          } else {
            message = "\(stopped.detail) No disk changes were made."
          }
          if plan.startup != nil {
            message += " Your Mac now starts up from macOS “\(plan.macOSName)”."
          }
          return AuroraRemovalReply(message: message)
        } catch {
          let detail = (error as? RemovalFailure)?.message ?? "macOS could not complete removal."
          let message: String
          if phase == "checking" {
            message =
              (error as? RemovalFailure)?.complete == true
              ? detail : "\(detail) No disk changes were made."
          } else if let erased = approved.plan.erased {
            message =
              "Erase stopped, and some partitions of “\(erased.name)” may already be erased. Their space stays unallocated. \(detail) Don’t start again; the removal record was kept for recovery."
          } else if approved.plan.kind == .freeSpace {
            message =
              "macOS couldn’t confirm it took the free space. The space may still be unallocated. \(detail) Don’t start again; the removal record was kept for recovery."
          } else if phase == "returning-space-to-macos" || phase == "complete" {
            message =
              "“\(approved.plan.installation?.name ?? approved.plan.partial?.name ?? "Aurora")” was removed, but the installer couldn’t confirm its space went back to macOS. The space may still be unallocated. \(detail) Don’t start removal again; the removal record was kept for recovery."
          } else {
            message =
              "Removal stopped, and some data in “\(approved.plan.installation?.name ?? approved.plan.partial?.name ?? "Aurora")” may already be deleted. \(detail) Don’t start removal again; the removal record was kept for recovery."
          }
          return AuroraRemovalReply(requiresReview: phase != "checking", message: message)
        }
      }.value
      // The installer stays usable after erasing Linux. Keep its administrator
      // process and completed journal so the same app can install again.
      return reply
    }

    private func requireNoInterruptedRemoval() throws {
      let entries = try FileManager.default.contentsOfDirectory(
        at: workingDirectory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      for entry in entries
      where entry.lastPathComponent.hasPrefix("removal-") && entry.pathExtension == "json" {
        let properties = try entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
          let journal = try? JSONDecoder().decode(
            RemovalJournalPhase.self, from: Data(contentsOf: entry)),
          ["complete", "stopped"].contains(journal.phase)
        else {
          throw RemovalFailure(
            message:
              "An earlier removal didn’t finish. Check the saved removal record and disk layout before changing any disks."
          )
        }
      }
    }

    /// `progress` is optional and advisory: when a connected app exports the
    /// journal callback, the helper tails the run's journal and forwards whole
    /// lines. Passing nil reproduces the previous behavior exactly.
    public func submit(
      packageDirectory: FileHandle,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation = .install,
      progress: (any EngineJournalProgressSink)? = nil
    ) async throws -> Data {
      guard !isRetiring else { throw ClosedEngineHelperError.retiring }
      try work.beginJob()
      defer { work.endJob() }
      return try await InstallerTimingRecorder.attempt(operation.rawValue) {
        try await executeSubmittedPackage(
          packageDirectory: packageDirectory, authorization: authorization, operation: operation,
          progress: progress, jobIdentifier: nil, installConf: nil)
      }.0
    }

    func executeRegisteredJob(
      packageDirectory: FileHandle,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation,
      identifier: UUID,
      installConf: InstallConf
    ) async throws -> (Data, InstallConfHandoff) {
      let keepAwake = HelperIdleSleepAssertion(reason: "Aurora installer running installation")
      defer { keepAwake.release() }
      let registry = jobs
      let observe: @Sendable (String) -> Void = { registry.note(identifier, step: $0) }
      let observeDetail: @Sendable (String?) -> Void = {
        registry.noteDetail(identifier, detail: $0)
      }
      // The job's log takes every line logged while it runs, without the
      // password even where a tool or library repeats it.
      return try await InstallerLog.logging(
        into: registry.log(for: identifier), secrets: [authorization.password]
      ) {
        try await InstallerTimingRecorder.attempt(
          operation.rawValue, observe: observe, observeDetail: observeDetail
        ) {
          try await executeSubmittedPackage(
            packageDirectory: packageDirectory, authorization: authorization,
            operation: operation, progress: nil, jobIdentifier: identifier,
            installConf: installConf)
        }
      }
    }

    private func executeSubmittedPackage(
      packageDirectory: FileHandle,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation,
      progress: (any EngineJournalProgressSink)?,
      jobIdentifier: UUID?,
      installConf: InstallConf?
    ) async throws -> (Data, InstallConfHandoff) {
      try requireNoInterruptedRemoval()

      do {
        try InstallerPerformance.measure("credential_validation") {
          try credentialValidator.validate(authorization)
        }
      } catch {
        throw ClosedEngineHelperError.invalidMachineOwnerCredentials
      }

      let package = try InstallerPerformance.measure("helper_import") {
        try importer.prepare(from: packageDirectory, in: workingDirectory)
      }
      var registeredPackage = false
      defer {
        if !registeredPackage { try? FileManager.default.removeItem(at: package.packageURL) }
      }

      if let jobIdentifier {
        try jobs.admitted(jobIdentifier, package: package)
        registeredPackage = true
      }

      return try await executeImportedPackage(
        package, authorization: authorization, operation: operation, progress: progress,
        installConf: installConf)
    }

    func retryRegisteredJob(identifier: UUID, authorization: MachineOwnerAuthorization) async throws
      -> (Data, InstallConfHandoff)
    {
      let keepAwake = HelperIdleSleepAssertion(reason: "Aurora installer retrying installation")
      defer { keepAwake.release() }
      let registry = jobs
      let observe: @Sendable (String) -> Void = { registry.note(identifier, step: $0) }
      let observeDetail: @Sendable (String?) -> Void = {
        registry.noteDetail(identifier, detail: $0)
      }
      return try await InstallerLog.logging(
        into: registry.log(for: identifier), secrets: [authorization.password]
      ) {
        try await InstallerTimingRecorder.attempt(
          EngineHandoffOperation.retryRecoveryAuthorization.rawValue, observe: observe,
          observeDetail: observeDetail
        ) {
          try await retryRegisteredJobAttempt(identifier: identifier, authorization: authorization)
        }
      }
    }

    private func retryRegisteredJobAttempt(
      identifier: UUID, authorization: MachineOwnerAuthorization
    ) async throws -> (Data, InstallConfHandoff) {
      try requireNoInterruptedRemoval()
      do { try credentialValidator.validate(authorization) } catch {
        throw ClosedEngineHelperError.invalidMachineOwnerCredentials
      }
      let context = try jobs.recoveryContext(identifier)
      let package = try importer.reopenRetained(named: context.packageName, in: workingDirectory)
      guard InstallerJobPlanIdentity(package: package) == context.identity,
        jobs.canRetryNow(context.identity)
      else { throw InstallerJobError.identityMismatch }
      let conf = try InstallConf.parse(context.installConf)
      try jobs.admitted(identifier, package: package)
      // A failure keeps this canonical snapshot as retry input or evidence.
      return try await executeImportedPackage(
        package, authorization: authorization, operation: .retryRecoveryAuthorization,
        progress: nil, installConf: conf)
    }

    nonisolated func finishRegisteredJob(
      _ identifier: UUID, result: Result<(Data, InstallConfHandoff), any Error>
    ) {
      if let cleanup = jobs.finish(identifier, result: result) {
        try? FileManager.default.removeItem(at: cleanup)
      }
    }

    /// Every attempt reports where its time went in the Installer Log, and
    /// writes the detailed timing file once it reached its execution journal.
    private func writeTiming(_ timing: InstallerTimingRecorder?, outcome: String) {
      guard let timing else { return }
      if let line = timing.phaseSummaryLine(end: InstallerTimingRecorder.now()) {
        InstallerLog.record(.progress, source: "timing", line)
      }
      guard timing.persisted else { return }
      EngineFailureDiagnosticsStore.writeTiming(timing, outcome: outcome, in: workingDirectory)
    }

    private func executeImportedPackage(
      _ package: ImportedEngineHandoffPackage, authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation, progress: (any EngineJournalProgressSink)?,
      installConf: InstallConf?
    ) async throws -> (Data, InstallConfHandoff) {
      // A Stage 1 update runs only on a Reset package, which writes no install.conf.
      if operation == .updateStage1 {
        guard package.installationIntent == .reinstall, installConf == nil else {
          throw ClosedEngineHelperError.invalidOperation
        }
      } else {
        guard package.installationIntent != .reinstall || installConf != nil else {
          throw ClosedEngineHelperError.invalidOperation
        }
      }
      let journalURL = EngineJournalLocator.journalURL(
        workingDirectory: workingDirectory,
        bindingDigest: package.bindingDigest
      )
      let timing = InstallerTimingRecorder.current
      if let journalURL { timing?.attach(journal: journalURL) }
      var tailer: EngineJournalTailer?
      if let progress, let journalURL {
        let started = EngineJournalTailer(
          journalURL: journalURL,
          expectedOwner: geteuid(),
          sink: progress
        )
        await started.start()
        tailer = started
      }

      let result: Data
      do {
        result = try await executor.execute(
          package,
          authorization: authorization,
          operation: operation,
          installConf: installConf
        )
      } catch {
        await tailer?.stop()
        if case .engineFailed(let report) = error as? NativeInstallerExecutionError {
          // The redacted stderr tail stays here, root-only; only the notice
          // travels back to the app, and only the notice reaches the log.
          EngineFailureDiagnosticsStore.write(
            report,
            operation: operation.rawValue,
            in: workingDirectory
          )
        }
        writeTiming(timing, outcome: "stopped")
        throw error
      }
      await tailer?.stop()
      writeTiming(timing, outcome: "finished")

      let transcript = try AppleInstallerTrustCore()
        .validateEngineTranscript(result)
      guard transcript.support == .supported else {
        throw ClosedEngineHelperError.unsupportedDevice(
          package.deviceIdentifier
        )
      }
      guard transcript.deviceIdentifier == package.deviceIdentifier,
        transcript.plan?.deviceIdentifier == package.deviceIdentifier
      else {
        throw ClosedEngineHelperError.transcriptDeviceMismatch
      }
      guard transcript.plan?.planDigest == package.planDigest else {
        throw ClosedEngineHelperError.transcriptPlanMismatch
      }
      guard transcript.completion != nil else {
        throw ClosedEngineHelperError.transcriptIncomplete
      }
      // A Stage 1 update never authorizes writing install.conf to the ESP.
      if let plan = transcript.plan, operation != .updateStage1 {
        let completed = CompletedEngineInstallPlan(
          storeIdentifier: plan.storeIdentifier,
          offsetBytes: plan.offsetBytes,
          lengthBytes: plan.lengthBytes
        )
        if completedInstallPlan != completed {
          installConfConsumed = false
        }
        completedInstallPlan = completed
      }
      var handoff: InstallConfHandoff = .recorded
      if let installConf, transcript.completion == .awaitingRecovery,
        let completed = completedInstallPlan
      {
        do {
          try await recordInstallConf(
            document: installConf.serializedData, storeIdentifier: completed.storeIdentifier,
            offsetBytes: completed.offsetBytes, lengthBytes: completed.lengthBytes)
        } catch let error as InstallConfESPError where error.followedConfirmedWrite {
          handoff = .unconfirmed(encrypt: installConf.encrypt)
        } catch {
          handoff = .notRecorded
        }
      }
      return (result, handoff)
    }

    public func writeInstallConf(
      document: Data,
      storeIdentifier: String,
      offsetBytes: UInt64,
      lengthBytes: UInt64,
      authorization: MachineOwnerAuthorization
    ) async throws {
      guard !isRetiring else { throw ClosedEngineHelperError.retiring }
      try work.beginJob()
      defer { work.endJob() }
      do {
        try credentialValidator.validate(authorization)
      } catch {
        throw ClosedEngineHelperError.invalidMachineOwnerCredentials
      }
      try await recordInstallConf(
        document: document, storeIdentifier: storeIdentifier, offsetBytes: offsetBytes,
        lengthBytes: lengthBytes)
    }

    private func recordInstallConf(
      document: Data, storeIdentifier: String, offsetBytes: UInt64, lengthBytes: UInt64
    ) async throws {
      guard let completed = completedInstallPlan else {
        throw ClosedEngineHelperError.installConfPlanIncomplete
      }
      guard !installConfConsumed else {
        throw ClosedEngineHelperError.installConfReplay
      }
      guard completed.storeIdentifier == storeIdentifier,
        completed.offsetBytes == offsetBytes,
        completed.lengthBytes == lengthBytes
      else {
        throw ClosedEngineHelperError.installConfTargetMismatch
      }
      let conf = try InstallConf.parse(document)
      let disks = espDisks
      let workingDirectory = self.workingDirectory
      let store = completed.storeIdentifier
      let offset = completed.offsetBytes
      let length = completed.lengthBytes
      do {
        try await Task.detached {
          try InstallConfESPMountWriter(
            disks: disks,
            workingDirectory: workingDirectory
          ).write(
            conf,
            storeIdentifier: store,
            offsetBytes: offset,
            lengthBytes: length
          )
        }.value
        installConfConsumed = true
      } catch let error as InstallConfESPError where error.followedConfirmedWrite {
        installConfConsumed = true
        throw error
      }
    }
  }

  private struct CompletedEngineInstallPlan: Equatable, Sendable {
    let storeIdentifier: String
    let offsetBytes: UInt64
    let lengthBytes: UInt64
  }

  private struct RemovalJournal: Codable {
    let plan: AuroraRemovalPlan
    let phase: String
  }

  /// The gate reads only the phase, so journals written by earlier versions,
  /// whose plan had fewer fields, still count as complete.
  private struct RemovalJournalPhase: Decodable {
    let phase: String
  }

  public final class ClosedEngineXPCServiceEndpoint:
    NSObject, ClosedEngineXPCService
  {
    private let server: ClosedEngineHelperServer
    private let version: String
    private let retirement: PackageInstalledAppRetirement
    private let mayRetirePackageApps: Bool
    private let initiatingUID: UInt32?

    /// - Parameter version: the helper's build version, or empty when it
    ///   carries none.
    /// - Parameter mayRetirePackageApps: only a helper the app started under
    ///   its embedded launchd job removes the package's app, which that
    ///   install makes redundant. A package installs the same helper at the
    ///   same path, but its app in /Applications is the one that drives that
    ///   helper, so a package's helper leaves it alone. The install kind
    ///   comes from the helper's launchd job, not from where the helper runs.
    public init(
      server: ClosedEngineHelperServer, version: String = "",
      retirement: PackageInstalledAppRetirement = PackageInstalledAppRetirement(),
      mayRetirePackageApps: Bool = ClosedEngineXPCServiceEndpoint.installedBySMJobBless(),
      initiatingUID: UInt32? = nil
    ) {
      self.server = server
      self.version = version
      self.retirement = retirement
      self.mayRetirePackageApps = mayRetirePackageApps
      self.initiatingUID = initiatingUID
    }

    public static func runsFromPrivilegedHelperTools(
      executablePath: String = CommandLine.arguments[0]
    ) -> Bool {
      let executable = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath()
      return executable.path.hasPrefix("/Library/PrivilegedHelperTools/")
    }

    /// True only for a helper running from PrivilegedHelperTools under the
    /// launchd job SMJobBless registered from the helper itself. That job
    /// is the only one carrying the install-kind marker; a package's job,
    /// root-owned in /Library/LaunchDaemons, never does.
    public static func installedBySMJobBless(
      environment: [String: String] = ProcessInfo.processInfo.environment,
      executablePath: String = CommandLine.arguments[0]
    ) -> Bool {
      environment[InstallerProductIdentity.helperInstallKindEnvironmentVariable]
        == InstallerProductIdentity.smJobBlessInstallKind
        && runsFromPrivilegedHelperTools(executablePath: executablePath)
    }

    /// A retiring helper answers no, so the app treats it as gone and sets up
    /// a fresh one rather than sending it work.
    /// Answers at once, never waiting on the server's actor, so a helper
    /// busy with a long job still answers and is not mistaken for broken.
    public func ping(reply: @escaping @Sendable (Bool) -> Void) {
      reply(!server.isRetiring)
    }

    public func helperVersion(reply: @escaping @Sendable (String) -> Void) {
      reply(server.isRetiring ? "" : version)
    }

    public func recoveryAccount(
      action: String, ticket: String, username: String, password: Data,
      recoveryTemplate: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      let server = server
      Task {
        do {
          let result = try await server.recoveryAccount(
            action: action, ticket: ticket, username: username, password: password,
            recoveryTemplate: recoveryTemplate)
          reply(try JSONEncoder().encode(result), nil)
        } catch let error as ClosedEngineHelperError {
          // A busy, retiring or replaced helper says so, so the app can tell
          // it from a failed account step and never reports the installation
          // as failed because of it.
          reply(nil, EngineXPCErrorBridge.serviceError(for: error))
        } catch {
          let message =
            (error as? AccountSetupFailure)?.message
            ?? "The helper could not finish the recovery account setup. Your installation has been preserved."
          reply(try? JSONEncoder().encode(RecoveryAccountReply(message: message)), nil)
        }
      }
    }

    /// Answers at once: yes if no job runs and no other app holds the
    /// replacement; from then on no job starts, so the caller can replace
    /// this helper without cutting a job short.
    public func prepareForReplacement(
      token: String, reply: @escaping @Sendable (Bool) -> Void
    ) {
      reply(!token.isEmpty && server.work.beginReplacement(token: token))
    }

    public func cancelReplacement(token: String, reply: @escaping @Sendable () -> Void) {
      server.work.cancelReplacement(token: token)
      reply()
    }

    public func retirePackageInstalledApps(reply: @escaping @Sendable (String) -> Void) {
      let server = server
      let retirement = retirement
      guard mayRetirePackageApps else {
        return reply("not started by the app; nothing changed")
      }
      Task.detached {
        guard !server.isRetiring else {
          return reply("helper is retiring; nothing changed")
        }
        reply(PackageInstalledAppRetirement.summary(retirement.run()))
      }
    }

    public func removal(
      ticket: String, confirmation: String, machineOwner: String, password: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      removal(
        erasing: nil, ticket: ticket, confirmation: confirmation, machineOwner: machineOwner,
        password: password, reply: reply)
    }

    public func erase(
      partition: String, ticket: String, confirmation: String, machineOwner: String,
      password: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      guard let uuid = UUID(uuidString: partition) else {
        let message = RemovalText.eraseTargetGone
        reply(try? JSONEncoder().encode(AuroraRemovalReply(message: message)), nil)
        return
      }
      removal(
        erasing: uuid.uuidString, ticket: ticket, confirmation: confirmation,
        machineOwner: machineOwner, password: password, reply: reply)
    }

    private func removal(
      erasing: String?, ticket: String, confirmation: String, machineOwner: String,
      password: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      let server = server
      Task {
        do {
          guard ticket.isEmpty || UUID(uuidString: ticket) != nil,
            confirmation.utf8.count <= 256
          else { throw ClosedEngineHelperError.invalidOperation }
          let authorization =
            ticket.isEmpty
            ? nil : try MachineOwnerAuthorization(username: machineOwner, password: password)
          let result = try await server.removal(
            ticketID: UUID(uuidString: ticket), confirmation: confirmation,
            authorization: authorization, erasing: erasing)
          reply(try JSONEncoder().encode(result), nil)
          if result.completed { await server.retireAfterCompletion() }
        } catch {
          let message =
            (error as? RemovalFailure)?.message
            ?? "The helper could not prepare removal. Make sure this version of the app and its helper are installed and no installation is running."
          reply(try? JSONEncoder().encode(AuroraRemovalReply(message: message)), nil)
        }
      }
    }

    public func submit(
      packageDirectory: FileHandle,
      operation: String,
      machineOwner: String,
      password: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      // NSXPCConnection.current() is only valid synchronously inside the
      // exported method, so the client proxy is captured before the Task.
      let client =
        NSXPCConnection.current()?
        .remoteObjectProxyWithErrorHandler { _ in
          // The peer exports no progress client: streaming stays off and the
          // authoritative reply path is untouched.
        } as? ClosedEngineProgressClient
      let sink = client.map(XPCJournalProgressSink.init(client:))
      let server = server
      Task {
        do {
          guard let operation = EngineHandoffOperation(rawValue: operation)
          else {
            throw ClosedEngineHelperError.invalidOperation
          }
          let authorization = try MachineOwnerAuthorization(
            username: machineOwner,
            password: password
          )
          let response = try await server.submit(
            packageDirectory: packageDirectory,
            authorization: authorization,
            operation: operation,
            progress: sink
          )
          reply(response, nil)
        } catch {
          reply(nil, EngineXPCErrorBridge.serviceError(for: error))
        }
      }
    }

    public func startJob(
      request: Data, packageDirectory: FileHandle, machineOwner: String, password: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      var registered = false
      do {
        guard let initiatingUID, request.count <= 65_536, !server.isRetiring else {
          throw InstallerJobError.invalidRequest
        }
        let request = try JSONDecoder().decode(InstallerJobStartRequest.self, from: request)
        // A Stage 1 update is never a resumable job: it is submitted directly.
        guard let operation = EngineHandoffOperation(rawValue: request.operation),
          operation != .updateStage1
        else {
          throw InstallerJobError.invalidRequest
        }
        let conf = try request.configuration()
        let server = server
        let jobs = server.jobs
        let isNew = try jobs.begin(request, initiatingUID: initiatingUID)
        registered = true
        if isNew {
          // Unstructured helper-owned work deliberately outlives this connection.
          Task.detached {
            do {
              let authorization: MachineOwnerAuthorization
              do {
                authorization = try MachineOwnerAuthorization(
                  username: machineOwner, password: password)
              } catch { throw ClosedEngineHelperError.invalidMachineOwnerCredentials }
              let result = try await server.executeRegisteredJob(
                packageDirectory: packageDirectory, authorization: authorization,
                operation: operation, identifier: request.ticket.identifier, installConf: conf)
              server.finishRegisteredJob(request.ticket.identifier, result: .success(result))
            } catch {
              server.finishRegisteredJob(request.ticket.identifier, result: .failure(error))
            }
          }
        }
        let snapshot = try jobs.status(
          InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0),
          initiatingUID: initiatingUID)
        reply(try JSONEncoder().encode(snapshot), nil)
      } catch {
        reply(
          nil, InstallerJobXPCCodec.serviceError(registered ? error : InstallerJobError.notAdmitted)
        )
      }
    }

    public func jobStatus(request: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void) {
      do {
        guard let initiatingUID, request.count <= 65_536 else {
          throw InstallerJobError.invalidRequest
        }
        let request = try JSONDecoder().decode(InstallerJobStatusRequest.self, from: request)
        let snapshot = try server.jobs.status(request, initiatingUID: initiatingUID)
        reply(try JSONEncoder().encode(snapshot), nil)
        if snapshot.endsHelperWork {
          let server = server
          Task { await server.retireAfterCompletion() }
        }
      } catch {
        reply(nil, InstallerJobXPCCodec.serviceError(error))
      }
    }

    public func abandonJob(request: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void) {
      do {
        guard let initiatingUID, request.count <= 65_536 else {
          throw InstallerJobError.invalidRequest
        }
        let request = try JSONDecoder().decode(InstallerJobAbandonRequest.self, from: request)
        let jobs = server.jobs
        let snapshot = try jobs.status(
          InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0),
          initiatingUID: initiatingUID)
        if let cleanup = try jobs.abandon(request, initiatingUID: initiatingUID) {
          try? FileManager.default.removeItem(at: cleanup)
        }
        let encoded = try JSONEncoder().encode(snapshot)
        if snapshot.phase == .failed, let identity = snapshot.plan,
          !server.isRetiring, (try? server.work.beginJob()) != nil
        {
          let server = server
          let retirement = request.ticket.identifier
          Task.detached {
            do {
              defer { server.work.endJob() }
              server.retireUnmutatedAPFSStartJournal(for: identity, retirement: retirement)
            }
            reply(encoded, nil)
          }
        } else {
          reply(encoded, nil)
        }
      } catch {
        reply(nil, InstallerJobXPCCodec.serviceError(error))
      }
    }

    public func retryRecoveryJob(
      request: Data, machineOwner: String, password: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      var registered = false
      do {
        guard let initiatingUID, request.count <= 65_536, !server.isRetiring else {
          throw InstallerJobError.invalidRequest
        }
        let request = try JSONDecoder().decode(InstallerJobRecoveryRequest.self, from: request)
        let server = server
        let jobs = server.jobs
        let isNew = try jobs.beginRecoveryRetry(request, initiatingUID: initiatingUID)
        registered = true
        if isNew {
          Task.detached {
            do {
              let authorization: MachineOwnerAuthorization
              do {
                authorization = try MachineOwnerAuthorization(
                  username: machineOwner, password: password)
              } catch { throw ClosedEngineHelperError.invalidMachineOwnerCredentials }
              let result = try await server.retryRegisteredJob(
                identifier: request.ticket.identifier, authorization: authorization)
              server.finishRegisteredJob(request.ticket.identifier, result: .success(result))
            } catch {
              server.finishRegisteredJob(request.ticket.identifier, result: .failure(error))
            }
          }
        }
        let snapshot = try jobs.status(
          InstallerJobStatusRequest(ticket: request.ticket, journalOffset: 0),
          initiatingUID: initiatingUID)
        reply(try JSONEncoder().encode(snapshot), nil)
      } catch {
        reply(
          nil, InstallerJobXPCCodec.serviceError(registered ? error : InstallerJobError.notAdmitted)
        )
      }
    }

    public func writeInstallConf(
      document: Data,
      storeIdentifier: String,
      offsetBytes: UInt64,
      lengthBytes: UInt64,
      machineOwner: String,
      password: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      let server = server
      Task {
        do {
          let authorization = try MachineOwnerAuthorization(
            username: machineOwner,
            password: password
          )
          try await server.writeInstallConf(
            document: document,
            storeIdentifier: storeIdentifier,
            offsetBytes: offsetBytes,
            lengthBytes: lengthBytes,
            authorization: authorization
          )
          let (data, error) = InstallConfXPCCodec.encodeReply(error: nil, encrypt: true)
          reply(data, error)
        } catch {
          let encrypt = (try? InstallConf.parse(document))?.encrypt ?? true
          let (data, nsError) = InstallConfXPCCodec.encodeReply(
            error: error,
            encrypt: encrypt
          )
          reply(data, nsError)
        }
      }
    }
  }

  /// Moves aside the journals whose planned extent overlaps `erased`, with
  /// their evidence. Other installations keep theirs.
  func retireExecutionJournals(
    in workingDirectory: URL, removal: UUID, overlapping erased: Range<UInt64>
  ) throws {
    let journals = workingDirectory.appendingPathComponent(
      "execution-journals", isDirectory: true)
    guard FileManager.default.fileExists(atPath: journals.path) else { return }
    let names = try FileManager.default.contentsOfDirectory(atPath: journals.path)
    let stale = names.filter { name in
      guard name.hasSuffix(".jsonl"),
        let extent = plannedExtent(journals.appendingPathComponent(name))
      else { return false }
      return extent.overlaps(erased)
    }
    guard !stale.isEmpty else { return }
    let retired = workingDirectory.appendingPathComponent(
      "retired-execution-journals/\(removal.uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: retired, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    for journal in stale {
      for name in names where name == journal || name.hasPrefix(journal + ".") {
        try FileManager.default.moveItem(
          at: journals.appendingPathComponent(name), to: retired.appendingPathComponent(name))
      }
    }
  }

  /// A journal's planned extent, from its plan record; nil when it has none.
  private func plannedExtent(_ journal: URL) -> Range<UInt64>? {
    guard let data = try? Data(contentsOf: journal), data.count <= 8 << 20 else { return nil }
    for line in data.split(separator: 10) {
      guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
        object["type"] as? String == "plan", let payload = object["payload"] as? [String: Any],
        let offset = (payload["offset_bytes"] as? NSNumber)?.uint64Value,
        let length = (payload["length_bytes"] as? NSNumber)?.uint64Value, length > 0,
        !offset.addingReportingOverflow(length).overflow
      else { continue }
      return offset..<(offset + length)
    }
    return nil
  }

  /// Install journals are named by the plan's binding digest, and removal
  /// returns the disk to the layout that plan was made from. Left in place,
  /// a reinstall at the same size finds its earlier journal complete and
  /// reports success without writing anything. They are kept for diagnosis
  /// under `retired-execution-journals/<removal ticket>`.
  func retireExecutionJournals(in workingDirectory: URL, removal: UUID) throws {
    let journals = workingDirectory.appendingPathComponent(
      "execution-journals", isDirectory: true)
    guard FileManager.default.fileExists(atPath: journals.path) else { return }
    let retired = workingDirectory.appendingPathComponent(
      "retired-execution-journals", isDirectory: true)
    if !FileManager.default.fileExists(atPath: retired.path) {
      try FileManager.default.createDirectory(
        at: retired, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    }
    try FileManager.default.moveItem(
      at: journals,
      to: retired.appendingPathComponent(removal.uuidString, isDirectory: true))
  }

  public final class AuthenticatedEngineXPCListenerDelegate:
    NSObject, NSXPCListenerDelegate
  {
    private let clientCodeSigningRequirement: String
    private let server: ClosedEngineHelperServer
    private let helperVersion: String

    /// - Parameter helperVersion: the build version the helper reports; by
    ///   default the `CFBundleVersion` of its embedded Info.plist, or empty.
    public init(
      clientCodeSigningRequirement: String,
      server: ClosedEngineHelperServer,
      helperVersion: String = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
    ) throws {
      guard
        EngineCodeSigningRequirement.isValid(
          clientCodeSigningRequirement
        )
      else {
        throw ClosedEngineHelperError.invalidClientRequirement
      }
      self.clientCodeSigningRequirement = clientCodeSigningRequirement
      self.server = server
      self.helperVersion = helperVersion
    }

    public func listener(
      _ listener: NSXPCListener,
      shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
      connection.setCodeSigningRequirement(clientCodeSigningRequirement)
      connection.remoteObjectInterface = NSXPCInterface(
        with: ClosedEngineProgressClient.self
      )
      connection.exportedInterface = NSXPCInterface(
        with: ClosedEngineXPCService.self
      )
      connection.exportedObject = ClosedEngineXPCServiceEndpoint(
        server: server, version: helperVersion, initiatingUID: connection.effectiveUserIdentifier)
      connection.activate()
      return true
    }
  }

  /// Holds an IOKit no-idle-sleep assertion while the helper runs a long
  /// installation job, so idle sleep cannot suspend disk operations even when
  /// the GUI is not open.
  private final class HelperIdleSleepAssertion: @unchecked Sendable {
    private let lock = NSLock()
    private var assertionID = IOPMAssertionID(0)
    private var held = false

    init(reason: String) {
      var identifier = IOPMAssertionID(0)
      let created = IOPMAssertionCreateWithName(
        kIOPMAssertionTypeNoIdleSleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        reason as CFString,
        &identifier
      )
      guard created == kIOReturnSuccess else { return }
      assertionID = identifier
      held = true
    }

    deinit {
      release()
    }

    func release() {
      lock.lock()
      defer { lock.unlock() }
      guard held else { return }
      IOPMAssertionRelease(assertionID)
      held = false
      assertionID = IOPMAssertionID(0)
    }
  }
#endif
