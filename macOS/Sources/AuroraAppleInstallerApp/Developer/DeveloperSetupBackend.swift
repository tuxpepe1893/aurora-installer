import AuroraAppleInstallerTrustCore
import AuroraInstallerUXCore
import Foundation
import RecoveryAccountCore

/// How a Developer mode stub boots, as the Developer setup screen offers it.
enum DeveloperBootMode: String, CaseIterable, Identifiable, Sendable {
  /// Aura Stage 1 and Stage 2: drops into the Aura proxy or chainloads your
  /// own build from the host.
  case chainload
  /// A regular distribution install, plus aura's `aura-proxy` marker so the
  /// developer can drop into the proxy at any boot.
  case install

  var id: String { rawValue }

  var title: String {
    switch self {
    case .chainload: "Chainload (+ Stage 2)"
    case .install: "Install"
    }
  }

  var help: String {
    switch self {
    case .chainload:
      "Stage 1 + Stage 2. Drops into the Aura proxy or chainloads your own build from the host."
    case .install:
      "A regular install, plus the aura-proxy marker so you can drop into the proxy any time."
    }
  }

  /// The engine's `DeveloperInstallMode` value for this boot mode.
  var installMode: DeveloperInstallMode {
    switch self {
    case .chainload: .chainload
    case .install: .installWithProxyMarker
    }
  }

  /// The page's primary action. Single-target flavours (Omarchy) never offer
  /// "Choose a Distribution".
  var primaryAction: String {
    primaryAction(allowsDistributionPicker: true)
  }

  func primaryAction(allowsDistributionPicker: Bool) -> String {
    switch self {
    case .chainload: "Set Up Chainload Stub"
    case .install: allowsDistributionPicker ? "Choose a Distribution" : "Continue to Omarchy"
    }
  }

  /// The real `aurora-installer` arguments parsed by `DeveloperMode`.
  var commandLineFlags: String {
    switch self {
    case .chainload: "--chainload"
    case .install: "--proxy-marker"
    }
  }

  /// Whether the task goes on to the distribution chooser (when the flavour
  /// permits one).
  var choosesDistribution: Bool { self == .install }

  /// The step bar for this task.
  var stepBar: [StepBarItem] {
    switch self {
    case .chainload:
      [
        StepBarItem(title: PlainLanguage.developerStepSetUp, steps: [.choose]),
        StepBarItem(title: PlainLanguage.developerStepInstall, steps: [.review, .install]),
        StepBarItem(title: PlainLanguage.developerStepFinish, steps: [.restart, .done]),
      ]
    case .install:
      [
        StepBarItem(title: PlainLanguage.developerStepSetUp, steps: [.choose]),
        StepBarItem(title: "Space", steps: [.space]),
        StepBarItem(title: PlainLanguage.developerStepInstall, steps: [.review, .install]),
        StepBarItem(title: PlainLanguage.developerStepFinish, steps: [.restart, .done]),
      ]
    }
  }
}

/// One row of the stub selector: a channel's qualified default, or Custom.
struct DeveloperStubOption: Identifiable, Hashable, Sendable {
  /// The version or build asked for; empty for Custom, which takes the free
  /// field's text.
  let request: String
  /// What the row says after the version: "Qualified Default", "Edge".
  let note: String
  /// Whether this is the Mac's default stub (no override at all).
  let isDefault: Bool

  var id: String { isCustom ? "custom" : request + " " + note }
  var isCustom: Bool { request.isEmpty }
  var title: String {
    if isCustom { return PlainLanguage.developerStubCustom }
    return note.isEmpty ? request : "\(request) (\(note))"
  }

  static let custom = DeveloperStubOption(request: "", note: "", isDefault: false)
}

/// What Developer setup asks for.
struct DeveloperSetupRequest: Equatable, Sendable {
  var stub: DeveloperStubOption
  /// The free field's text, used when `stub` is Custom.
  var customStub: String
  var mode: DeveloperBootMode
  var stubName: String
  var stubSize: String
  /// Optional path to a custom Aura Stage 1 Mach-O boot object, or empty to
  /// use the release's bundled Stage 1.
  var customStage1Path: String = ""
  /// Optional path to a custom Aura Stage 2 boot binary, or empty to use the
  /// release's bundled Stage 2.
  var customStage2Path: String = ""

  /// The version or build the engine is asked for, or nil for the default.
  var requestedStub: String? {
    if stub.isCustom {
      let typed = customStub.trimmingCharacters(in: .whitespaces)
      return typed.isEmpty ? nil : typed
    }
    return stub.isDefault ? nil : stub.request
  }

  /// Trimmed custom Aura Stage 1 path, or nil for the bundled Stage 1.
  var requestedStage1Path: String? {
    let trimmed = customStage1Path.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  /// Trimmed custom Aura Stage 2 path, or nil for the bundled Stage 2.
  var requestedStage2Path: String? {
    let trimmed = customStage2Path.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  /// The real `aurora-installer` arguments that ask for the same setup, unquoted.
  var commandArguments: [String] {
    var arguments = [String]()
    if let requestedStub { arguments += ["--stub-version", requestedStub] }
    arguments.append(mode.commandLineFlags)
    if let stage1 = requestedStage1Path { arguments += ["--stage1", stage1] }
    if let stage2 = requestedStage2Path { arguments += ["--stage2", stage2] }
    if let cleaned = DeveloperStubLayout.sanitizedStubName(stubName),
      cleaned != DeveloperStubLayout.defaultStubName
    {
      arguments += ["--stub-name", cleaned]
    }
    return arguments
  }

  /// "aurora-installer …" after the program name: the arguments as one POSIX
  /// shell line. The screen shows it and Copy puts it on the clipboard, so
  /// both always carry the same arguments.
  var commandLine: String {
    commandArguments.map(Self.shellQuoted).joined(separator: " ")
  }

  /// POSIX single-quote escaping, preserving quotes, spaces and shell
  /// metacharacters in custom stub names, versions and Stage 1 paths.
  static func shellQuoted(_ argument: String) -> String {
    let isSafe =
      !argument.isEmpty
      && argument.allSatisfy { char in
        char.isASCII && (char.isLetter || char.isNumber || "-./:@_".contains(char))
      }
    if isSafe { return argument }
    return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  /// The stub and optional custom Stage 1 / Stage 2 this request picks.
  var stubPick: DeveloperStubPick {
    DeveloperStubPick(
      option: stub.id, requested: requestedStub, stage1: requestedStage1Path,
      stage2: requestedStage2Path)
  }
}

/// A stub and Stage 1 / Stage 2 pick. A check and the "at my own risk" tick belong to one.
struct DeveloperStubPick: Hashable, Sendable {
  var option: String
  var requested: String?
  var stage1: String? = nil
  var stage2: String? = nil
}

/// What the backend says about a stub pick, in the screen's words.
struct DeveloperStubCheck: Equatable, Sendable {
  /// Why this Mac can't start the stub; the primary stays disabled.
  var refusal: String?
  /// Why the stub may not start; shown, but it doesn't block.
  var caution: String?
  /// Whether the pick needs the "at my own risk" tick: every pick but the
  /// qualified default.
  var needsConfirm: Bool

  /// What the screen assumes until the backend answers.
  static func provisional(for request: DeveloperSetupRequest) -> DeveloperStubCheck {
    DeveloperStubCheck(refusal: nil, caution: nil, needsConfirm: request.requestedStub != nil)
  }
}

/// Whether the stub pick lets the primary action run: the backend's last
/// check and the tick, each kept with the pick it was given for, so a new
/// pick starts unticked and is never judged by an older pick's check.
struct DeveloperStubGate: Equatable, Sendable {
  private var checkedPick: DeveloperStubPick?
  private var lastCheck: DeveloperStubCheck?
  private var confirmedPick: DeveloperStubPick?

  /// Whether any check has come back yet.
  var hasChecked: Bool { checkedPick != nil }

  /// The backend's answer for this pick, or the provisional one while it is
  /// pending.
  func check(for request: DeveloperSetupRequest) -> DeveloperStubCheck {
    if checkedPick == request.stubPick, let lastCheck { return lastCheck }
    return .provisional(for: request)
  }

  func isConfirmed(for request: DeveloperSetupRequest) -> Bool {
    confirmedPick == request.stubPick
  }

  mutating func record(_ check: DeveloperStubCheck, for request: DeveloperSetupRequest) {
    checkedPick = request.stubPick
    lastCheck = check
  }

  mutating func confirm(_ confirmed: Bool, for request: DeveloperSetupRequest) {
    confirmedPick = confirmed ? request.stubPick : nil
  }

  /// A new pick drops the tick, even when it comes back to the ticked one.
  mutating func clearConfirmation() {
    confirmedPick = nil
  }

  /// Why the stub stops the primary action, one line; nil when it doesn't.
  func blockedReason(for request: DeveloperSetupRequest) -> String? {
    let check = check(for: request)
    if check.refusal != nil { return PlainLanguage.developerStubRefusedReason }
    guard check.needsConfirm else { return nil }
    if !isConfirmed(for: request) { return PlainLanguage.developerStubConfirmReason }
    if checkedPick != request.stubPick { return PlainLanguage.developerStubChecking }
    return nil
  }
}

/// The seam between the Developer setup screen and the stub backend.
@MainActor
protocol DeveloperSetupBackend {
  /// The selector's rows: this Mac's qualified default per channel, then
  /// Custom (derived from the board's sealed policy).
  var stubOptions: [DeveloperStubOption] { get }
  /// Default stub partition size label for this Mac's qualified default.
  var defaultStubSize: String { get }
  func supports(_ mode: DeveloperBootMode) -> Bool
  /// Whether the stub's Startup Options name and size can be set.
  var setsStubLayout: Bool { get }
  /// Checks the stub pick for this Mac: whether it can start, may not
  /// start, or needs the "at my own risk" tick.
  func check(_ request: DeveloperSetupRequest) async -> DeveloperStubCheck
  /// Records the request for the next plan.
  func apply(_ request: DeveloperSetupRequest)
}

extension DeveloperSetupBackend {
  var defaultStubSize: String { "2.5 GB" }
}

/// Builds Developer setup's stub rows directly from `NativeStubOverride.boardPolicy`.
enum DeveloperStubOptions {
  static func rows(
    for deviceIdentifier: String?, respectingHostFloors: Bool = false
  ) -> (options: [DeveloperStubOption], defaultStubSize: String) {
    guard let deviceIdentifier,
      let policy = NativeStubOverride.boardPolicy(
        for: deviceIdentifier, respectingHostFloors: respectingHostFloors),
      let defaultVersion = policy.defaultChoice?.version
    else {
      return (
        [
          DeveloperStubOption(
            request: PlainLanguage.developerStubAutomatic, note: "", isDefault: true),
          .custom,
        ], PlainLanguage.developerStubAutomatic
      )
    }
    var rows = [DeveloperStubOption]()
    rows.append(
      DeveloperStubOption(
        request: defaultVersion, note: PlainLanguage.developerStubQualifiedNote, isDefault: true))
    if let edge = policy.edgeChoice, edge.version != defaultVersion {
      rows.append(DeveloperStubOption(request: edge.version, note: "Edge", isDefault: false))
    }
    rows.append(.custom)
    return (rows, policy.defaultStubSizeLabel)
  }
}

/// The playground and previews: every mode and field, driven by the simulated
/// board's real sealed policy (default: MacBook Neo, `apple,j700`).
struct SimulatedDeveloperSetup: DeveloperSetupBackend {
  let deviceIdentifier: String

  init(deviceIdentifier: String = MacHeaderDisplay.simulationDeviceIdentifier) {
    self.deviceIdentifier = deviceIdentifier
  }

  var stubOptions: [DeveloperStubOption] {
    DeveloperStubOptions.rows(for: deviceIdentifier, respectingHostFloors: false).options
  }

  var defaultStubSize: String {
    DeveloperStubOptions.rows(for: deviceIdentifier, respectingHostFloors: false).defaultStubSize
  }

  func supports(_ mode: DeveloperBootMode) -> Bool { true }
  var setsStubLayout: Bool { true }

  func check(_ request: DeveloperSetupRequest) async -> DeveloperStubCheck {
    guard let requested = request.requestedStub else {
      return DeveloperStubCheck(refusal: nil, caution: nil, needsConfirm: false)
    }
    var check = DeveloperStubCheck(refusal: nil, caution: nil, needsConfirm: true)
    if NativeStubOverride.isVersionBelowMinimum(requested, deviceIdentifier: deviceIdentifier) {
      check.refusal = PlainLanguage.developerStubRefusal(requested)
    } else if let policy = NativeStubOverride.boardPolicy(for: deviceIdentifier),
      let defaultVersion = policy.defaultChoice?.version,
      NativeStubOverride.isVersionBelow(requested, reference: defaultVersion)
    {
      check.caution = PlainLanguage.developerStubCaution
    }
    return check
  }
  func apply(_ request: DeveloperSetupRequest) {}
}

/// The live app backend, wired directly onto `NativeStubOverride` (#278/#285)
/// and `DeveloperMode`.
struct LiveDeveloperSetup: DeveloperSetupBackend {
  let deviceIdentifier: String?

  init(deviceIdentifier: String? = nil) {
    self.deviceIdentifier = deviceIdentifier
  }

  private var resolvedDeviceIdentifier: String? {
    deviceIdentifier ?? (try? AppleSiliconHostInspector().inspectIdentity().deviceIdentifier)
  }

  var stubOptions: [DeveloperStubOption] {
    DeveloperStubOptions.rows(for: resolvedDeviceIdentifier, respectingHostFloors: true).options
  }

  var defaultStubSize: String {
    DeveloperStubOptions.rows(for: resolvedDeviceIdentifier, respectingHostFloors: true)
      .defaultStubSize
  }

  func supports(_ mode: DeveloperBootMode) -> Bool { mode == .install }
  var setsStubLayout: Bool { true }

  /// Resolves `request` against the sealed policy first and then Apple's
  /// restore images and live Software Update catalog
  /// (`NativeStubOverride.customChoice`), matching
  /// `#285`'s warn-before-block contract.
  func check(_ request: DeveloperSetupRequest) async -> DeveloperStubCheck {
    if let stage1 = request.requestedStage1Path {
      do {
        _ = try MachOBootObject.loadCustomStage1(at: URL(fileURLWithPath: stage1))
      } catch {
        return DeveloperStubCheck(
          refusal: (error as? LocalizedError)?.errorDescription ?? "\(error)",
          caution: nil, needsConfirm: false)
      }
    }
    if let stage2 = request.requestedStage2Path {
      do {
        _ = try MachOBootObject.loadCustomStage2(at: URL(fileURLWithPath: stage2))
      } catch {
        return DeveloperStubCheck(
          refusal: (error as? LocalizedError)?.errorDescription ?? "\(error)",
          caution: nil, needsConfirm: false)
      }
    }
    guard let requested = request.requestedStub else {
      return DeveloperStubCheck(refusal: nil, caution: nil, needsConfirm: false)
    }
    guard let device = resolvedDeviceIdentifier else {
      return .provisional(for: request)
    }
    if NativeStubOverride.isVersionBelowMinimum(requested, deviceIdentifier: device) {
      return DeveloperStubCheck(
        refusal: PlainLanguage.developerStubRefusal(requested), caution: nil, needsConfirm: false)
    }
    let choice: StubOverrideChoice
    do {
      choice = try NativeStubOverride.resolve(requested, deviceIdentifier: device)
    } catch NativeStubOverrideError.unknown {
      do {
        choice = try await NativeStubOverride.customChoice(requested, deviceIdentifier: device)
      } catch {
        return DeveloperStubCheck(
          refusal: (error as? LocalizedError)?.errorDescription ?? "\(error)",
          caution: nil, needsConfirm: false)
      }
    } catch {
      return DeveloperStubCheck(
        refusal: (error as? NativeStubOverrideError)?.message ?? "\(error)",
        caution: nil, needsConfirm: false)
    }
    if NativeStubOverride.isVersionBelowMinimum(choice.version, deviceIdentifier: device) {
      return DeveloperStubCheck(
        refusal: PlainLanguage.developerStubRefusal(requested), caution: nil, needsConfirm: false)
    }
    let qualified = NativeStubOverride.isListedForThisBoard(choice, deviceIdentifier: device)
    let caution =
      qualified
      ? nil
      : "\(choice.title) is not qualified for this Mac; floors may be unchecked."
    return DeveloperStubCheck(refusal: nil, caution: caution, needsConfirm: true)
  }

  func apply(_ request: DeveloperSetupRequest) {
    DeveloperMode.shared.stubOverride = request.requestedStub.map {
      StubOverrideChoice(version: $0, build: "")
    }
    if request.requestedStub != nil {
      StubPrefetchOrchestrator.shared.cancelAndDiscard()
    }
    DeveloperMode.shared.installMode = request.mode.installMode
    DeveloperMode.shared.stubName =
      DeveloperStubLayout.sanitizedStubName(request.stubName)
      ?? DeveloperStubLayout.defaultStubName
    DeveloperMode.shared.customStage1Path = request.requestedStage1Path
    DeveloperMode.shared.customStage2Path = request.requestedStage2Path
  }
}
