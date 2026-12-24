import AppKit
import CoreServices

// Explicit macOS previews simulate the flow; enrollment requires paired 1TR.
// Credentials stay in memory and never enter command arguments or logs.
final class InstallerModel {
  var onChange: (() -> Void)?
  private func changed() { onChange?() }
  let recoveryInterface =
    CommandLine.arguments.contains("--recovery-preview")
    || (!RecoveryActions.isPreview && RecoveryActions.recovering)
  var stage: Stage = .welcome { didSet { changed() } }
  /// A Stage 1 the macOS installer staged: Recovery enrolls only it.
  /// `--preview-update` simulates one in preview builds.
  var stage1Update: Stage1Reenrollment? =
    RecoveryActions.isPreview && CommandLine.arguments.contains("--preview-update")
    ? Stage1Reenrollment(mode: .macho, stage1SHA256: "", stage2Path: "m1n1/boot-ctxr.bin")
    : RecoveryActions.inRecovery ? RecoveryActions.pendingStage1Update() : nil
  {
    didSet { changed() }
  }
  /// The staged Stage 1 is enrolled; Restart skips setup's Stage 2 comparison.
  var stage1Updated = false { didSet { changed() } }
  /// Who signs Stage 2 on this Mac (Utilities on the setup screen). The
  /// installer's configuration sets the default, else Aurora-managed.
  var startupKeys: StartupKeyOwner = RecoveryActions.defaultStartupKeys() {
    didSet { changed() }
  }
  /// Whether this installation's files include startup software that can hold
  /// the owner's own key; the key choices other than Aurora-managed need it.
  lazy var canHoldOwnKeys = RecoveryActions.canHoldOwnKeys()
  var password = "" { didSet { changed() } }
  var authorizationOwner: RecoveryOwner? { didSet { changed() } }
  var authorizationUsesSourceOwner = false { didSet { changed() } }
  var progress = 0.0 { didSet { changed() } }
  var currentOperation = "Preparing installation" { didSet { changed() } }
  var operations: [String] = [] { didSet { changed() } }
  var failure: String? {
    didSet {
      if failure != nil { environmentVerified = false }
      changed()
    }
  }
  var environmentIssue: EnrollmentGateIssue? {
    didSet {
      if environmentIssue != nil { environmentVerified = false }
      changed()
    }
  }
  var checkingEnvironment = false { didSet { changed() } }
  /// The last environment check passed and found `authorizationOwner`, and
  /// nothing has failed since. Continue then asks for the password at once
  /// while the same check runs again in the background.
  var environmentVerified = false { didSet { changed() } }
  /// Reading the Aura flags and installing the `aura` command after launch.
  var preparingTools = false { didSet { changed() } }
  var debugEnabled = false { didSet { changed() } }
  var proxyEnabled = false { didSet { changed() } }
  var accountUsername = "" { didSet { changed() } }
  var accountPassword = "" { didSet { changed() } }
  var accountConfirmation = "" { didSet { changed() } }
  var accountAlreadyStarted = false { didSet { changed() } }
  var creatingAccount = false { didSet { changed() } }
  var restartingWithoutAccount = false { didSet { changed() } }
  var restartingCompletedSetup = false { didSet { changed() } }
  var removingMacOS = false { didSet { changed() } }
  var macOSRemovalIncomplete: Bool =
    RecoveryActions.inRecovery && !RecoveryActions.isPreview
    && RecoveryActions.hasJournalEntryOrLookupError()
  { didSet { changed() } }
  var accountNeedsAuthorization = false { didSet { changed() } }
  /// A separate recovery account can be created but nothing of it exists
  /// yet. It stays out of the way: Restart defers it, and holding Shift on
  /// Restart or Utilities → Create Recovery Account… opens its setup.
  var accountOptional = false { didSet { changed() } }
  var previewNotice: (title: String, message: String)? { didSet { changed() } }
  private(set) var checkingAccount = false
  private var awaitingStartupDiskReturn = false
  private var previewChecks = 0

  /// Why Create Account is unavailable, once the person has typed something.
  var accountFormProblem: String? {
    RecoveryAccountForm.problem(
      username: accountUsername, password: accountPassword, confirmation: accountConfirmation,
      validName: RecoveryAccountInstaller.validName,
      validPassword: { (try? RecoveryAccountInstaller.validatePassword(Data($0.utf8))) != nil })
  }

  var canCreateAccount: Bool {
    !creatingAccount && !restartingWithoutAccount && !removingMacOS
      && RecoveryAccountInstaller.validName(accountUsername)
      && !accountPassword.isEmpty && accountPassword == accountConfirmation
      && (try? RecoveryAccountInstaller.validatePassword(Data(accountPassword.utf8))) != nil
  }

  private func showAccountStep(_ record: RecoveryAccountRecord?, required: Bool = true) {
    accountUsername = record?.username ?? ""
    accountAlreadyStarted = record != nil
    accountPassword = ""
    accountConfirmation = ""
    // Not started yet: finish without it unless the person asks for it. An
    // account that was started resumes directly.
    accountOptional = required && record == nil
    accountNeedsAuthorization = required && record != nil && record?.phase != "finalized"
    stage = accountNeedsAuthorization ? .account : .complete
  }

  /// Account setup can be opened from the completion screen: either nothing
  /// exists yet, or a started account still needs its finalization pass.
  var canOpenRecoveryAccountSetup: Bool {
    (accountOptional || accountNeedsAuthorization) && stage == .complete
      && !restartingWithoutAccount && !restartingCompletedSetup && !creatingAccount
      && !checkingAccount && !removingMacOS
  }

  /// Opens recovery account setup from the completion screen.
  func showRecoveryAccountSetup() {
    guard canOpenRecoveryAccountSetup else { return }
    stage = .account
  }

  func resumeAccountSetup() {
    // A staged Stage 1 keeps its own screen; the account step would replace it.
    guard RecoveryActions.inRecovery, RecoveryActions.recovering, stage1Update == nil,
      !creatingAccount, !restartingWithoutAccount, !checkingAccount
    else { return }
    checkingAccount = true
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let required = try RecoveryActions.accountCreationRequired()
        let record = required ? try RecoveryActions.recoveryAccount() : nil
        DispatchQueue.main.async {
          self.checkingAccount = false
          if required { self.showAccountStep(record) }
        }
      } catch {
        DispatchQueue.main.async {
          self.checkingAccount = false
          self.failure = error.localizedDescription
        }
      }
    }
  }

  func returnedFromStartupDisk() {
    guard awaitingStartupDiskReturn else { return }
    awaitingStartupDiskReturn = false
    resumeAccountSetup()
  }

  func createRecoveryAccount() {
    guard canCreateAccount else { return }
    let name = accountUsername
    let secret = Data(accountPassword.utf8)
    accountPassword = ""
    accountConfirmation = ""
    creatingAccount = true
    if RecoveryActions.isPreview {
      creatingAccount = false
      accountAlreadyStarted = true
      accountOptional = false
      accountNeedsAuthorization = true
      stage = .complete
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let record = try RecoveryTiming.shared.measure("account_create") {
          try RecoveryActions.createRecoveryAccount(username: name, password: secret)
        }
        InstallerLog.shared.append(
          record.phase == "finalized"
            ? "Recovery account ownership and metadata verified."
            : "Recovery account prepared. Startup Disk authorization and the post-restart finalization pass are still required."
        )
        DispatchQueue.main.async {
          self.creatingAccount = false
          self.accountAlreadyStarted = true
          self.accountOptional = false
          self.accountNeedsAuthorization = record.phase != "finalized"
          self.stage = .complete
        }
      } catch {
        InstallerLog.shared.append(
          "Recovery account setup failed: " + error.localizedDescription, level: .error)
        DispatchQueue.main.async {
          self.creatingAccount = false
          self.failure = error.localizedDescription
        }
      }
    }
  }

  func skipRecoveryAccountAndRestart() {
    guard stage == .account || (stage == .complete && accountOptional), !creatingAccount,
      !restartingWithoutAccount, !checkingAccount, !removingMacOS, !macOSRemovalIncomplete
    else {
      return
    }
    accountPassword = ""
    accountConfirmation = ""
    if RecoveryActions.isPreview {
      previewNotice = (
        "Restart simulated",
        "Recovery account setup is deferred. This preview does not restart your Mac."
      )
      return
    }
    restartingWithoutAccount = true
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        try RecoveryActions.skipRecoveryAccountAndRestart()
      } catch {
        InstallerLog.shared.append("Restart failed: " + error.localizedDescription, level: .error)
        DispatchQueue.main.async {
          self.restartingWithoutAccount = false
          self.failure = error.localizedDescription
        }
      }
    }
  }

  func toggleBootFlag(_ name: String) {
    let enabled = !(name == "debug" ? debugEnabled : proxyEnabled)
    if !RecoveryActions.isPreview {
      do { try RecoveryActions.cli([name, enabled ? "on" : "off"]) } catch {
        failure = error.localizedDescription
        return
      }
    }
    if name == "debug" { debugEnabled = enabled } else { proxyEnabled = enabled }
  }

  /// Reads the firmware's Aura flags and installs the `aura` command off the
  /// main thread, so the window keeps responding while nvram and the volume
  /// remount run.
  func prepareRecoveryTools() {
    if RecoveryActions.isPreview, let outcome = PreviewSimulation.tools {
      preparingTools = true
      DispatchQueue.main.asyncAfter(deadline: .now() + PreviewSimulation.checkSeconds) {
        self.preparingTools = false
        if outcome == .fail {
          self.failure = "The aura command could not be installed (simulated)."
        }
      }
      return
    }
    guard RecoveryActions.inRecovery else { return }
    preparingTools = true
    DispatchQueue.global(qos: .userInitiated).async {
      let flags = Result { try RecoveryActions.readBootArguments() }
      let command = Result {
        try RecoveryTiming.shared.measure("launch_tools") { try RecoveryActions.installCommand() }
      }
      DispatchQueue.main.async {
        self.preparingTools = false
        switch flags {
        case .success(let value):
          let arguments = value.split(whereSeparator: { $0.isWhitespace })
          self.debugEnabled = arguments.contains("aura-debug")
          self.proxyEnabled = arguments.contains("aura-proxy")
        case .failure(let error): self.failure = error.localizedDescription
        }
        if case .failure(let error) = command { self.failure = error.localizedDescription }
      }
    }
  }

  /// Checks the environment at launch, then prepares the Recovery tools.
  func startLaunchCheck() {
    checkEnrollmentEnvironment { passed in
      if passed { self.prepareRecoveryTools() }
    }
  }

  /// Checks Recovery, root, the target volume and its paired boot policy,
  /// then resolves the owner who authorizes enrollment. `finished` gets
  /// whether the check passed, after any failure has been reported.
  func checkEnrollmentEnvironment(_ finished: @escaping (_ passed: Bool) -> Void = { _ in }) {
    guard !checkingEnvironment else { return }
    if RecoveryActions.isPreview {
      // Nothing to verify; each check ends as simulated.
      let outcome = previewChecks == 0 ? PreviewSimulation.firstCheck : PreviewSimulation.recheck
      previewChecks += 1
      let finish = {
        #if AURORA_STEP2_PREVIEW
          PreviewLog.check(passed: outcome != .fail)
        #endif
        switch outcome {
        case .pass, .ownerChanged:
          if outcome == .ownerChanged {
            self.authorizationOwner = PreviewSimulation.changedOwner
            self.authorizationUsesSourceOwner = false
          }
          self.environmentVerified = true
          finished(true)
        case .fail:
          self.password.removeAll(keepingCapacity: false)
          self.environmentIssue = .cannotVerify
          finished(false)
        }
      }
      guard PreviewSimulation.checkSeconds > 0 else { return finish() }
      checkingEnvironment = true
      DispatchQueue.main.asyncAfter(deadline: .now() + PreviewSimulation.checkSeconds) {
        self.checkingEnvironment = false
        finish()
      }
      return
    }
    checkingEnvironment = true
    InstallerLog.shared.beginAttempt()
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        try RecoveryTiming.shared.measure("launch_environment_check") {
          try RecoveryActions.requireEnrollmentEnvironment()
        }
        InstallerLog.shared.append(
          "Recovery environment verified. Resolving the installation owner.")
        let owner = try RecoveryTiming.shared.measure("launch_owner") {
          try RecoveryActions.resolveOwner()
        }
        let sourceOwner =
          (try RecoveryActions.configuration.get()).bootstrap?.ownerUUIDs.contains(
            owner.uuid.uuidString) == true
        DispatchQueue.main.async {
          self.checkingEnvironment = false
          self.authorizationOwner = owner
          self.authorizationUsesSourceOwner = sourceOwner
          self.environmentVerified = true
          RecoveryTiming.shared.begin("wait_for_install")
          finished(true)
        }
      } catch {
        InstallerLog.shared.append(
          "Recovery preflight failed: " + error.localizedDescription, level: .error)
        DispatchQueue.main.async {
          self.checkingEnvironment = false
          self.password.removeAll(keepingCapacity: false)
          if let issue = error as? EnrollmentGateIssue {
            self.environmentIssue = issue
          } else {
            self.failure = error.localizedDescription
          }
          finished(false)
        }
      }
    }
  }

  func repairRecoveryBoot(password: String? = nil, needsPassword: @escaping () -> Void) {
    guard !checkingEnvironment else { return }
    checkingEnvironment = true
    let previousOwner = authorizationOwner
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let complete = try RecoveryActions.repairRecoveryBoot(
          password: password, owner: previousOwner)
        let owner = complete ? nil : try RecoveryActions.resolveOwner()
        DispatchQueue.main.async {
          self.checkingEnvironment = false
          if !complete {
            self.authorizationOwner = owner
            needsPassword()
          }
        }
      } catch {
        DispatchQueue.main.async {
          self.checkingEnvironment = false
          self.failure = error.localizedDescription
        }
      }
    }
  }

  private var installationTask: Task<Void, Never>?
  var bootSelection: BootSelection {
    BootSelection(mode: RecoveryActions.configuredBootMode)
  }

  var steps: [String] {
    stage1Update != nil
      ? [
        "Verifying the new startup software", "Authorizing the boot environment",
        "Installing the startup software", "Finishing the update",
      ]
      : recoveryInterface
        ? [
          "Verifying the recovery files", "Checking the startup partition",
          "Restoring the startup software", "Verifying the restored files",
        ]
        : [
          "Verifying the installation files", "Checking the selected startup volume",
          "Authorizing the boot environment", "Installing the startup software",
          "Selecting the startup volume", "Finishing installation",
        ]
  }

  func restore() {
    if RecoveryActions.isPreview {
      startDemo()
      return
    }
    guard RecoveryActions.inRecovery else {
      environmentIssue = .notRecovery
      return
    }
    InstallerLog.shared.beginAttempt()
    stage = .installing
    currentOperation = "Restoring the startup software"
    progress = 0.2
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        try RecoveryActions.cli(["recover"])
        let required = try RecoveryActions.accountCreationRequired()
        let account = required ? try RecoveryActions.recoveryAccount() : nil
        DispatchQueue.main.async {
          self.progress = 1
          self.operations = ["Startup software restored and verified"]
          self.showAccountStep(account, required: required)
        }
      } catch {
        DispatchQueue.main.async {
          self.failure = error.localizedDescription
          self.stage = .welcome
        }
      }
    }
  }

  func startDemo() {
    guard RecoveryActions.isPreview || RecoveryActions.inRecovery else {
      password.removeAll(keepingCapacity: false)
      environmentIssue = .notRecovery
      return
    }
    if RecoveryActions.inRecovery {
      guard let owner = authorizationOwner else {
        password.removeAll(keepingCapacity: false)
        failure = RecoveryOwnerError.noOwner.localizedDescription
        return
      }
      let credential = password
      password.removeAll(keepingCapacity: false)
      RecoveryTiming.shared.end("wait_for_install")
      RecoveryTiming.shared.mark("install_requested")
      let selection = bootSelection
      let keys = startupKeys
      stage = .installing
      operations = []
      if stage1Update != nil {
        updateStage1(owner: owner, password: credential)
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          try RecoveryActions.install(
            selection: selection, keys: keys, owner: owner, password: credential
          ) {
            amount, operation in
            DispatchQueue.main.async {
              self.progress = amount
              self.currentOperation = operation
              self.operations.append(operation)
            }
          }
          let account = try RecoveryActions.recoveryAccount()
          RecoveryTiming.shared.begin("wait_for_restart")
          RecoveryActions.saveTiming()
          DispatchQueue.main.async { self.showAccountStep(account) }
        } catch {
          InstallerLog.shared.append("Setup failed: " + error.localizedDescription, level: .error)
          RecoveryTiming.shared.mark("install_failed")
          RecoveryActions.saveTiming(mountESP: false)
          DispatchQueue.main.async {
            if let issue = error as? EnrollmentGateIssue {
              self.environmentIssue = issue
            } else {
              self.failure = error.localizedDescription
            }
            self.stage = .welcome
          }
        }
      }
      return
    }
    password.removeAll(keepingCapacity: false)
    operations = [
      "Selected Aura Mach-O \(bootSelection.mode == .macho ? "padded" : "unpadded") boot mode — simulated",
      "Startup security keys: \(startupKeys.title.lowercased()) (\(startupKeys.rawValue)) — simulated",
    ]
    stage = .installing
    installationTask = Task { @MainActor [weak self] in
      guard let self else { return }
      for (index, step) in self.steps.enumerated() {
        if Task.isCancelled { return }
        self.currentOperation = step
        #if AURORA_STEP2_PREVIEW
          let command = PreviewLog.step(step)
        #endif
        for tick in 0..<12 {
          try? await Task.sleep(nanoseconds: 80_000_000)
          if Task.isCancelled {
            #if AURORA_STEP2_PREVIEW
              command?.finish(status: 15, reason: "Stopped when setup was reset")
            #endif
            return
          }
          self.progress = (Double(index) + Double(tick + 1) / 12) / Double(self.steps.count)
        }
        #if AURORA_STEP2_PREVIEW
          command?.finish(status: 0)
        #endif
        self.operations.append("\(step) — simulated")
      }
      if self.stage1Update != nil {
        self.stage1Updated = true
      } else if !self.recoveryInterface {
        self.accountOptional = true
      }
      self.stage = .complete
    }
  }

  /// Enrolls the staged Stage 1, then offers Restart.
  private func updateStage1(owner: RecoveryOwner, password credential: String) {
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        try RecoveryActions.reenrollStage1(owner: owner, password: credential) {
          amount, operation in
          DispatchQueue.main.async {
            self.progress = amount
            self.currentOperation = operation
            self.operations.append(operation)
          }
        }
        DispatchQueue.main.async {
          self.accountOptional = false
          self.accountNeedsAuthorization = false
          self.stage1Updated = true
          self.stage = .complete
        }
      } catch {
        InstallerLog.shared.append(
          "Startup software update failed: " + error.localizedDescription, level: .error)
        DispatchQueue.main.async {
          if let issue = error as? EnrollmentGateIssue {
            self.environmentIssue = issue
          } else {
            self.failure = error.localizedDescription
          }
          self.stage = .welcome
        }
      }
    }
  }

  func finishSetup() {
    guard !removingMacOS && !macOSRemovalIncomplete else { return }
    // Restart without the optional account defers it, as "Skip, Restart Now" does.
    if accountOptional {
      skipRecoveryAccountAndRestart()
      return
    }
    if !accountNeedsAuthorization {
      if RecoveryActions.isPreview {
        previewNotice = ("Restart simulated", "This preview does not restart your Mac.")
        return
      }
      guard !restartingCompletedSetup else { return }
      restartingCompletedSetup = true
      let updated = stage1Updated
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          // Another default volume is not an error: let the person choose
          // this installation in Startup Disk, which restarts from there.
          guard try RecoveryActions.targetIsDefaultBoot() else {
            InstallerLog.shared.append(
              "This installation is not the startup disk. Opening Startup Disk.")
            DispatchQueue.main.async {
              self.restartingCompletedSetup = false
              self.openStartupDisk()
            }
            return
          }
          if updated {
            try RecoveryActions.restartAfterStage1Update()
          } else {
            try RecoveryActions.restartCompletedSetup()
          }
        } catch {
          InstallerLog.shared.append("Restart failed: " + error.localizedDescription, level: .error)
          DispatchQueue.main.async {
            self.restartingCompletedSetup = false
            self.failure = error.localizedDescription
          }
        }
      }
      return
    }
    if RecoveryActions.isPreview {
      previewNotice = (
        "Choose your startup disk",
        "In Recovery, this opens Startup Disk. Select \(DestinationVolume.name), click Restart, and authorize your recovery account when asked."
      )
      return
    }
    openStartupDisk()
  }

  private func openStartupDisk() {
    guard RecoveryActions.inRecovery else {
      environmentIssue = .notRecovery
      return
    }
    do {
      let application = try RecoveryActions.prepareStartupDiskHandoff()
      awaitingStartupDiskReturn = true
      NSWorkspace.shared.openApplication(at: application, configuration: .init()) { _, error in
        if let error {
          DispatchQueue.main.async {
            self.awaitingStartupDiskReturn = false
            self.failure = error.localizedDescription
          }
        }
      }
    } catch { failure = error.localizedDescription }
  }

  func reset() {
    installationTask?.cancel()
    password.removeAll(keepingCapacity: false)
    accountPassword.removeAll(keepingCapacity: false)
    accountConfirmation.removeAll(keepingCapacity: false)
    progress = 0
    operations = []
    stage = .welcome
  }
}

enum RecoveryBrand {
  static let logo: NSImage = {
    guard let url = Bundle.main.url(forResource: "AuroraLogo", withExtension: "png"),
      let image = NSImage(contentsOf: url)
    else { preconditionFailure("The Aurora branding asset is missing.") }
    image.isTemplate = false
    return image
  }()
}

/// Preview builds only; Recovery builds ignore it. Simulates the environment
/// check and tool preparation so their waits and failures can be reviewed:
/// - `--preview-check-seconds=N` (0 to 30): how long each step takes.
/// - `--preview-recheck=owner-changed|fail`: how checks after the first end.
/// - `--preview-tools=pass|fail`: simulate preparing the Recovery tools.
enum PreviewSimulation {
  enum CheckOutcome: String {
    case pass
    case ownerChanged = "owner-changed"
    case fail
  }
  enum ToolsOutcome: String { case pass, fail }

  static let changedOwner = RecoveryOwner(
    username: "aurora-owner", uuid: UUID(uuidString: "3F2B9C1E-7A55-4E0B-9D2C-5B6A1F0E8D47")!)
  static var checkSeconds: Double = {
    guard let text = value("--preview-check-seconds="), let seconds = Double(text),
      seconds.isFinite
    else { return 0 }
    return min(max(seconds, 0), 30)
  }()
  /// How the first check ends; tests can make it fail.
  static var firstCheck = CheckOutcome.pass
  static var recheck = value("--preview-recheck=").flatMap(CheckOutcome.init) ?? .pass
  static var tools = value("--preview-tools=").flatMap(ToolsOutcome.init)

  private static func value(_ prefix: String) -> String? {
    guard RecoveryActions.isPreview,
      let argument = CommandLine.arguments.first(where: { $0.hasPrefix(prefix) })
    else { return nil }
    return String(argument.dropFirst(prefix.count))
  }
}

enum DestinationVolume {
  static let url = RecoveryActions.volume
  private static let previewDistribution: String? = {
    guard RecoveryActions.isPreview,
      let argument = CommandLine.arguments.first(where: { $0.hasPrefix("--preview-distro=") })
    else { return nil }
    let name = String(argument.dropFirst("--preview-distro=".count))
    return ["fedora", "arch", "nixos"].contains(name) ? name : nil
  }()
  static let name =
    previewDistribution.flatMap {
      ["fedora": "Aurora Fedora Remix", "arch": "Aurora Alarm", "nixos": "Aurora NixOS"][$0]
    } ?? RecoveryActions.volumeName
}

// AppKit owns the window and sheets, including their titlebar and background.
final class InstallerWindow: NSWindow {
  init() {
    super.init(
      contentRect: InstallerWindow.frame,
      styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    titleVisibility = .hidden
    titlebarAppearsTransparent = true
    titlebarSeparatorStyle = .none
    for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      standardWindowButton(button)?.isHidden = true
    }
    // Views are built in code, so let AppKit derive Tab order from layout.
    autorecalculatesKeyViewLoop = true
    isMovableByWindowBackground = true
    // Full-size content occupies the titlebar too. Preserve the original outer
    // dimensions instead of adding AppKit's titlebar height to the layout.
    setFrame(Self.frame, display: false)
  }

  /// Stage 1's window size, so both stages look the same.
  static let frame = NSRect(
    x: 0, y: 0, width: AuroraDesign.Size.windowWidth, height: AuroraDesign.Size.windowHeight)
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  private var window: NSWindow?
  private var controller: InstallerView?
  private lazy var model = InstallerModel()
  private lazy var macOSRemoval: MacOSRemovalFlow = {
    let flow = MacOSRemovalFlow()
    flow.onStateChange = { [weak self] running, incomplete in
      guard let model = self?.model else { return }
      model.removingMacOS = running
      model.macOSRemovalIncomplete = incomplete
    }
    flow.canOpenAccountSetup = { [weak self] in
      guard let model = self?.model else { return false }
      return model.canOpenRecoveryAccountSetup
    }
    flow.openAccountSetup = { [weak self] in self?.model.showRecoveryAccountSetup() }
    return flow
  }()

  private func refreshMacOSRemovalInterlock() {
    guard RecoveryActions.inRecovery, !RecoveryActions.isPreview else { return }
    let flow = macOSRemoval
    let generation = flow.stateGeneration
    DispatchQueue.global(qos: .userInitiated).async { [weak flow] in
      let incomplete = RecoveryActions.hasIncompleteMacOSRemoval()
      Task { @MainActor [weak flow] in
        flow?.applyLaunchRefresh(incomplete, ifGenerationMatches: generation)
      }
    }
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    model.returnedFromStartupDisk()
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    LaunchTrace.mark("delegate.didFinishLaunching")
    // The flavour and appearance Stage 1 passed in install-config, set once
    // for the app; views and sheets never force their own.
    RecoveryBranding.apply()
    #if AURORA_STEP2_PREVIEW
      if let argument = CommandLine.arguments.first(where: { $0.hasPrefix("--render-log=") }) {
        NSApp.setActivationPolicy(.accessory)
        RecoveryLogRenderer.run(
          directory: URL(fileURLWithPath: String(argument.dropFirst("--render-log=".count))))
        NSApp.terminate(nil)
        return
      }
    #endif
    // One fixed window: keep AppKit's tab items out of the View menu.
    NSWindow.allowsAutomaticWindowTabbing = false
    let window = InstallerWindow()
    window.title = RecoveryBranding.productName
    window.isOpaque = true
    window.backgroundColor = AuroraTheme.window
    window.hasShadow = true
    window.isMovableByWindowBackground = true
    NSApp.applicationIconImage = RecoveryBrand.logo
    LaunchTrace.mark("window.creatingContent")
    let controller = InstallerView(model: model)
    window.contentViewController = controller
    self.controller = controller
    window.setFrame(InstallerWindow.frame, display: false)
    LaunchTrace.mark("window.contentCreated")
    window.center()
    window.makeKeyAndOrderFront(nil)
    LaunchTrace.mark("window.orderedFront")
    self.window = window
    NSApp.activate(ignoringOtherApps: true)
    installMenus()
    LaunchTrace.mark("menus.installed")
    RecoveryTiming.shared.sink = { InstallerLog.shared.append($0, level: .debug, source: "timing") }
    RecoveryTiming.shared.mark("window_shown")
    if renderPreviewIfRequested(window) { return }
    if model.stage1Update != nil {
      // Updating Stage 1 changes boot policy, so it checks this Recovery first.
      refreshMacOSRemovalInterlock()
      model.startLaunchCheck()
    } else if model.recoveryInterface && RecoveryActions.inRecovery {
      // Restoring an already enrolled stage 2 does not change boot policy.
      refreshMacOSRemovalInterlock()
      model.prepareRecoveryTools()
      model.resumeAccountSetup()
    } else {
      // Start the check at once: Continue waits for it, with a spinner.
      refreshMacOSRemovalInterlock()
      model.startLaunchCheck()
    }
  }

  private func installMenus() {
    let menu = NSMenu()
    func submenu(_ title: String) -> NSMenu {
      let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      let result = NSMenu(title: title)
      item.submenu = result
      menu.addItem(item)
      return result
    }
    let application = submenu("Aurora Installer")
    application.addItem(
      withTitle: "About Aurora Installer",
      action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
    application.addItem(.separator())
    application.addItem(
      withTitle: "Hide Aurora Installer", action: #selector(NSApplication.hide(_:)),
      keyEquivalent: "h")
    let hideOthers = application.addItem(
      withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)),
      keyEquivalent: "h")
    hideOthers.keyEquivalentModifierMask = [.command, .option]
    application.addItem(
      withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)),
      keyEquivalent: "")
    application.addItem(.separator())
    let quit = application.addItem(
      withTitle: "Quit Aurora Installer", action: #selector(quitApplication(_:)),
      keyEquivalent: "q")
    quit.target = self

    let edit = submenu("Edit")
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
    redo.keyEquivalentModifierMask = [.command, .shift]
    edit.addItem(.separator())
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(
      withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

    let utilities = submenu("Utilities")
    let terminal = utilities.addItem(
      withTitle: "Terminal", action: #selector(openTerminal(_:)), keyEquivalent: "t")
    terminal.keyEquivalentModifierMask = [.command, .option]
    terminal.target = self
    let account = utilities.addItem(
      withTitle: "Create Recovery Account…", action: #selector(createRecoveryAccount(_:)),
      keyEquivalent: "")
    account.target = self
    // Only this installation's Recovery offers removing macOS.
    if model.recoveryInterface && (RecoveryActions.inRecovery || RecoveryActions.isPreview) {
      utilities.addItem(.separator())
      let removal = utilities.addItem(
        withTitle: "Remove macOS…", action: #selector(removeMacOS(_:)), keyEquivalent: "")
      removal.target = self
    }

    let windows = submenu("Window")
    windows.addItem(
      withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)),
      keyEquivalent: "")
    // Window → Installer Log opens and closes the log window, as in Apple's Installer.
    if let controller {
      RecoveryLogMenu.addItem(
        to: windows, target: controller, action: #selector(InstallerView.toggleInstallerLog(_:)))
    }
    NSApp.windowsMenu = windows
    let help = submenu("Help")
    let previewHelp = help.addItem(
      withTitle: "About Aurora Recovery", action: #selector(showPreviewHelp(_:)), keyEquivalent: ""
    )
    previewHelp.target = self
    NSApp.helpMenu = help
    NSApp.mainMenu = menu
  }

  /// This rendering path exists only in the non-mutating preview build.
  private func renderPreviewIfRequested(_ window: NSWindow) -> Bool {
    guard RecoveryActions.isPreview,
      let argument = CommandLine.arguments.first(where: { $0.hasPrefix("--snapshot=") })
    else { return false }
    // Shots follow the requested appearance (dark unless asked for light).
    let wantsDark = RecoveryBranding.appearance != .light
    precondition(AuroraStyle.isDark(NSApp.effectiveAppearance) == wantsDark)
    let screen =
      CommandLine.arguments.first(where: { $0.hasPrefix("--preview-stage=") })
      .map { String($0.dropFirst("--preview-stage=".count)) } ?? "welcome"
    switch screen {
    case "installing":
      model.stage = .installing
      model.progress = 0.58
      model.currentOperation = "Preparing startup software"
      model.operations = ["Checking the selected volume", "Preparing startup software"]
    case "account": model.stage = .account
    case "complete": model.stage = .complete
    case "error": model.stage = .welcome
    default: model.stage = .welcome
    }
    let output = URL(fileURLWithPath: String(argument.dropFirst("--snapshot=".count)))
    // AppKit alert loops may suspend main-queue callbacks. A run-loop timer
    // also observes the native alert surface without interacting with it.
    let capture = Timer(timeInterval: 1, repeats: false) { _ in
      let surface =
        screen == "error" ? (window.attachedSheet ?? NSApp.modalWindow ?? window) : window
      surface.contentView?.layoutSubtreeIfNeeded()
      if let view = surface.contentView,
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
      {
        view.cacheDisplay(in: view.bounds, to: bitmap)
        do {
          guard let bytes = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
          }
          try bytes.write(to: output)
        } catch {
          FileHandle.standardError.write(Data("Recovery preview capture failed: \(error)\n".utf8))
        }
      }
      if let sheet = window.attachedSheet { window.endSheet(sheet) }
      if let modal = NSApp.modalWindow {
        NSApp.abortModal()
        modal.orderOut(nil)
      }
      NSApp.terminate(nil)
    }
    RunLoop.main.add(capture, forMode: .common)
    RunLoop.main.add(capture, forMode: .modalPanel)
    if screen == "error" {
      Task { @MainActor [weak self] in self?.model.environmentIssue = .wrongPair }
    }
    return true
  }

  @objc private func quitApplication(_ sender: Any?) { NSApp.terminate(sender) }

  @objc private func createRecoveryAccount(_ sender: Any?) { model.showRecoveryAccountSetup() }

  @objc private func removeMacOS(_ sender: Any?) { macOSRemoval.start() }

  @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
    if item.action == #selector(quitApplication(_:)) {
      return !macOSRemoval.running
    }
    if item.action == #selector(removeMacOS(_:)) {
      return !macOSRemoval.running && model.stage1Update == nil && model.stage != .installing
        && !model.creatingAccount && !model.restartingCompletedSetup
        && !model.restartingWithoutAccount && !model.preparingTools && !model.checkingAccount
    }
    guard item.action == #selector(createRecoveryAccount(_:)) else { return true }
    item.title =
      model.accountNeedsAuthorization ? "Finish Recovery Account…" : "Create Recovery Account…"
    return model.canOpenRecoveryAccountSetup
  }

  @objc private func openTerminal(_ sender: Any?) {
    let paths = [
      "/System/Applications/Utilities/Terminal.app", "/Applications/Utilities/Terminal.app",
      "/Applications/Terminal.app",
    ]
    guard let path = paths.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
      let alert = NSAlert()
      alert.messageText = "Terminal is unavailable"
      alert.informativeText =
        "The Terminal application could not be found in this macOS environment."
      alert.runModal()
      return
    }
    NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: .init()) {
      _, error in
      if let error {
        DispatchQueue.main.async {
          let alert = NSAlert(error: error)
          alert.runModal()
        }
      }
    }
  }

  @objc private func showPreviewHelp(_ sender: Any?) {
    let alert = NSAlert()
    alert.messageText = "Aurora Installer"
    let skipAura = ProcessInfo.processInfo.environment["AURORA_SKIP_INSTALL_COMMAND"] == "1"
    alert.informativeText =
      RecoveryActions.inRecovery
      ? (skipAura
        ? "Install or restore Aurora startup software. This temporary evaluation session leaves the installed aura command untouched."
        : "Install or restore Aurora startup software. The aura command is available in Recovery Terminal after opening this app.")
      : "This preview demonstrates the Recovery installation flow. Enter any text in the preview password field. No startup software, boot policy, or disk content is changed. Restart previews the Startup Disk handoff and post-restart account finalization. Utilities → Terminal opens the real Terminal app."
    alert.runModal()
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    macOSRemoval.running ? .terminateCancel : .terminateNow
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    !macOSRemoval.running
  }
}

if CommandLine.arguments.dropFirst().first == "--build-mode" {
  #if AURORA_STEP2_RECOVERY
    print("recovery")
  #elseif AURORA_STEP2_PREVIEW
    print("preview")
  #else
    print("disabled")
  #endif
  exit(0)
}

if CommandLine.arguments.dropFirst().first == "--aura-command" {
  do {
    try RecoveryActions.cli(Array(CommandLine.arguments.dropFirst(2)))
    exit(0)
  } catch {
    fputs(error.localizedDescription + "\n", stderr)
    exit(1)
  }
}

RecoveryTiming.shared.launched()
MainActor.assumeIsolated {
  LaunchTrace.mark("entry.beforeNSApplication")
  let app = NSApplication.shared
  LaunchTrace.mark("entry.NSApplicationCreated")
  LaunchTrace.mark("entry.beforeDelegate")
  let delegate = AppDelegate()
  LaunchTrace.mark("entry.delegateCreated")
  app.delegate = delegate
  LaunchTrace.mark("entry.beforeActivationPolicy")
  app.setActivationPolicy(.regular)
  LaunchTrace.mark("entry.activationPolicySet")
  LaunchTrace.mark("entry.beforeRun")
  withExtendedLifetime(delegate) { app.run() }
}
