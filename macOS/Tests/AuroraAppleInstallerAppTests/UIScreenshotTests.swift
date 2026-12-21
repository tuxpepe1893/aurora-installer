#if os(macOS) && DEBUG
  import AppKit
  import AuroraAppleInstallerTrustCore
  import AuroraInstallerUXCore
  import SwiftUI
  import XCTest
  @testable import AuroraAppleInstallerApp

  /// Renders every installer screen and state to PNG, so a UI change can be
  /// reviewed and compared before and after. Does nothing unless
  /// `AURORA_UI_SHOTS_DIR` names a directory:
  ///
  ///     cd macOS && AURORA_UI_SHOTS_DIR=$PWD/.build/ui-shots \
  ///       swift test --filter UIScreenshotTests
  ///
  /// It writes `<dir>/<appearance>-<W>x<H>/<flavour>-<screen>.png` for the light and
  /// dark appearances at the window's default and minimum sizes, and
  /// `<dir>/index.txt` with every file written and every screen that failed.
  /// Screens draw in an offscreen window; `AURORA_UI_SHOTS_RENDERER=imagerenderer`
  /// draws them with SwiftUI's `ImageRenderer` instead, and a window that
  /// can't be drawn falls back to it. `AURORA_UI_SHOTS_SETTLE` sets the
  /// seconds each window renders before it is captured (default 0.35).
  ///
  /// Simulation only: no helper, account, download or disk operation.
  /// To add a screen, add a row to `staticScreens` or call `shots.capture` from
  /// a flow.
  @MainActor
  final class UIScreenshotTests: XCTestCase {
    // MARK: Screens

    /// A screen that needs no session: its file name, notes for the index,
    /// how it is sized, and its view for one appearance and window size.
    struct Screen {
      let name: String
      var notes: [String] = []
      var framing = Shots.Framing.window
      let build: (Shots.Variant) -> AnyView
    }

    static let nativeSpinner = "NSViewRepresentable: NativeSpinner"
    static let textFields = "AppKit text fields"

    /// `InstallerVisualPreview`'s held component screens.
    static let visualPreviewScreens = [
      "chooser", "recovery", "existing", "prefetch", "allocation", "allocation-free",
      "allocation-other", "allocation-checking", "allocation-editing", "allocation-ready",
      "loading", "preparing", "download", "install", "install-resize",
    ]

    static var staticScreens: [Screen] {
      var screens = [Screen]()

      // The first screen as the app opens it: the flavour's offer with its
      // featured target selected (the hero card, or a single target's
      // welcome).
      let flavour = InstallerFlavour.current
      for developerMode in [false, true] {
        let offered = flavour.offered(from: DeveloperMode.distributions(isOn: developerMode))
        let selection =
          flavour.featured(in: offered).map { AuroraInstallationSelection($0) }
          ?? AuroraInstallationSelection()
        screens.append(
          Screen(name: "chooser-main-dev-\(developerMode ? "on" : "off")") { _ in
            AnyView(
              Self.window(developerMode: developerMode) {
                AuroraWelcomeView(
                  selection: .constant(selection), device: .simulation,
                  channel: InstallerSimulationEnvironment.launchChannel,
                  distributions: offered, onContinue: {})
              })
          })
      }

      // A flavour that offers one target (Omarchy) never shows a list of
      // distributions, in Developer mode too: its per-distribution chooser
      // shots and the preview chooser fixture are listed as skipped.
      let singleTarget = Self.isSingleTargetFlavour
      let singleTargetReason =
        "skipped: the \(flavour.id.rawValue) flavour offers one target and never shows a distribution list"

      // The chooser as the window composes it, Developer mode badge included:
      // another selection opens the full list.
      for distribution in AuroraDistribution.allCases {
        for developerMode in [false, true] {
          let name = "chooser-\(distribution.rawValue)-dev-\(developerMode ? "on" : "off")"
          guard !singleTarget else {
            screens.append(
              Screen(
                name: name, notes: [singleTargetReason], framing: .skipped,
                build: { _ in AnyView(EmptyView()) }))
            continue
          }
          var shown = flavour.offered(from: DeveloperMode.distributions(isOn: developerMode))
          var notes = [String]()
          if !shown.contains(where: { $0.distribution == distribution }) {
            guard developerMode else {
              screens.append(
                Screen(
                  name: name,
                  notes: ["skipped: the chooser never offers it with Developer mode off"],
                  framing: .skipped, build: { _ in AnyView(EmptyView()) }))
              continue
            }
            if let descriptor = DistributionRegistry.descriptor(for: distribution) {
              shown.append(descriptor)
            }
            notes.append("not in this build's chooser list; appended for the render")
          }
          let distributions = shown
          screens.append(
            Screen(name: name, notes: notes) { _ in
              AnyView(
                Self.window(developerMode: developerMode) {
                  AuroraWelcomeView(
                    selection: .constant(AuroraInstallationSelection(distribution: distribution)),
                    device: .simulation, channel: InstallerSimulationEnvironment.launchChannel,
                    distributions: distributions, onContinue: {})
                })
            })
        }
      }

      // Developer mode's own first screen: every mode, the Custom stub
      // field, and the live build, where only Install is available today.
      let developerBackends: [(String, any DeveloperSetupBackend)] = [
        ("", SimulatedDeveloperSetup()), ("live-", LiveDeveloperSetup()),
      ]
      for (prefix, backend) in developerBackends {
        for mode in DeveloperBootMode.allCases {
          screens.append(
            Screen(name: "developer-setup-\(prefix)\(mode.rawValue)", notes: [textFields]) { _ in
              AnyView(
                Self.window(developerMode: true) {
                  DeveloperSetupView(
                    device: .simulation, channel: InstallerSimulationEnvironment.launchChannel,
                    backend: backend, initialMode: mode, onContinue: { _ in },
                    onReplaceStage1: {}, onErase: {})
                })
            })
        }
      }
      screens.append(
        Screen(name: "developer-setup-custom-stub", notes: [textFields]) { _ in
          AnyView(
            Self.window(developerMode: true) {
              DeveloperSetupView(
                device: .simulation, channel: InstallerSimulationEnvironment.launchChannel,
                backend: SimulatedDeveloperSetup(), initialStub: .custom, initialCustomStub: "26.6",
                onContinue: { _ in }, onErase: {})
            })
        })

      // The stub check: a caution, a refusal, and Edge waiting for the tick.
      let simulatedStubs = SimulatedDeveloperSetup().stubOptions
      let stubChecks: [(String, DeveloperStubOption, String)] = [
        ("developer-setup-custom-caution", .custom, "26.6"),
        ("developer-setup-custom-refused", .custom, "15.0"),
        ("developer-setup-edge-confirm", simulatedStubs[1], ""),
      ]
      for (name, stub, custom) in stubChecks {
        screens.append(
          Screen(name: name, notes: [textFields]) { _ in
            AnyView(
              Self.window(developerMode: true) {
                DeveloperSetupView(
                  device: .simulation, channel: InstallerSimulationEnvironment.launchChannel,
                  backend: SimulatedDeveloperSetup(), initialStub: stub, initialCustomStub: custom,
                  onContinue: { _ in }, onErase: {})
              })
          })
      }

      // About and Legal and Trademarks, in both flavours whichever this
      // build is.
      for flavour in [InstallerFlavour.aurora, .omarchy] {
        screens.append(
          Screen(name: "about-\(flavour.id.rawValue)", framing: .fixed(InstallerAboutView.size)) {
            _ in
            AnyView(
              InstallerAboutView(shortVersion: "0.1", buildVersion: "2611301059")
                .environment(\.installerFlavour, flavour))
          })
        screens.append(
          Screen(name: "legal-\(flavour.id.rawValue)", framing: .fixed(LegalNoticesView.size)) {
            _ in
            AnyView(LegalNoticesView().environment(\.installerFlavour, flavour))
          })
      }

      for screen in visualPreviewScreens {
        if singleTarget, screen == "chooser" {
          screens.append(
            Screen(
              name: "preview-\(screen)", notes: [singleTargetReason], framing: .skipped,
              build: { _ in AnyView(EmptyView()) }))
          continue
        }
        var notes = [String]()
        if ["loading", "install", "install-resize", "recovery"].contains(screen) {
          notes.append(nativeSpinner)
        }
        screens.append(
          Screen(name: "preview-\(screen)", notes: notes) { _ in
            AnyView(Self.window(developerMode: false) { InstallerVisualPreview(screen: screen) })
          })
      }

      screens.append(
        Screen(name: "recovery-handoff", notes: [nativeSpinner]) { _ in
          AnyView(
            Self.window(developerMode: false) {
              RecoveryHandoffView(volumeName: "Aurora Fedora Remix", device: .simulation)
            })
        })
      screens.append(
        Screen(name: "recovery-handoff-other-options", notes: [nativeSpinner]) { _ in
          AnyView(
            Self.window(developerMode: false) {
              RecoveryHandoffView(
                volumeName: "Aurora Fedora Remix", device: .simulation, onReinstall: {})
            })
        })
      screens.append(
        Screen(name: "done-installed") { _ in
          let targetName =
            InstallerFlavour.current.id == .omarchy ? "Omarchy" : "Fedora Remix"
          return AnyView(
            Self.window(developerMode: false) {
              InstallerDoneView(
                headline: InstallerFlavour.current.id == .omarchy
                  ? OmarchyStrings.current.finishTitle : "You’re all set",
                detail: "Restart your Mac to start \(targetName).",
                targetName: targetName, restartMessage: nil
              ) {
                Button(
                  InstallerFlavour.current.id == .omarchy
                    ? OmarchyStrings.current.finishReboot : "Restart"
                ) {}
                .auroraPrimaryButton()
              }
            })
        })

      // Removal: the review, then the approval with the account fields a
      // live removal shows. Each is as tall as its content, up to the cap a
      // window of this size gives it.
      for scenario in RemovalPreviewScenario.allCases {
        for approval in [false, true] {
          screens.append(
            Screen(
              name: "removal-\(scenario)-\(approval ? "approval" : "review")",
              notes: [
                nativeSpinner, "NSViewRepresentable: RemovalSheetHeightCapReader", textFields,
              ],
              framing: .fitting
            ) { variant in
              let window = CGRect(origin: .zero, size: variant.size)
              return AnyView(
                AuroraRemovalSheet(
                  previewScenario: scenario,
                  heightCap: RemovalSheetLayout.heightCap(
                    parentFrame: window, titleBarHeight: 28, visibleFrame: window),
                  showsAccountFields: approval, showsApproval: approval))
            })
        }
      }
      return screens
    }

    /// Whether this build's flavour offers a single target, with Developer
    /// mode on or off: it then has a welcome instead of a chooser.
    static var isSingleTargetFlavour: Bool {
      let flavour = InstallerFlavour.current
      return [false, true].allSatisfy { developerMode in
        flavour.isSingleTarget(
          flavour.offered(from: DeveloperMode.distributions(isOn: developerMode)))
      }
    }

    /// The window's content as the app's `WindowGroup` composes it. Animated
    /// artwork draws its final frame: the capture comes a fraction of a
    /// second after layout, before the wordmark's cascade has finished.
    static func window<Content: View>(
      developerMode: Bool, @ViewBuilder _ content: () -> Content
    ) -> some View {
      InstallerWindowChrome(developerMode: developerMode, onTurnOffDeveloperMode: {}) {
        content()
      }
      .installerWindowStyle()
      .environment(\.installerArtworkSettled, true)
    }

    // MARK: Tests

    private func makeShots() throws -> Shots {
      guard let path = ProcessInfo.processInfo.environment["AURORA_UI_SHOTS_DIR"], !path.isEmpty
      else { throw XCTSkip("Set AURORA_UI_SHOTS_DIR to render the installer screens.") }
      Shots.prepareApplication()
      return try Shots(directory: URL(fileURLWithPath: path))
    }

    /// Runs first (tests run in name order): draws one line of text both ways
    /// and records which renderer works in this session.
    func testRendererProbe() throws {
      let shots = try makeShots()
      defer { shots.finish(section: "renderer probe") }
      let probe = Text("Aurora renderer probe").font(.largeTitle).padding(40)
      for renderer in Shots.Renderer.allCases {
        switch shots.render(probe, renderer: renderer, framing: .fitting, dark: false) {
        case .success(let image):
          let file = shots.write(image, folder: "probe", name: renderer.rawValue)
          let pixels = "\(image.pixelsWide)x\(image.pixelsHigh)"
          shots.log("probe \(renderer.rawValue): ok \(pixels) \(file)")
        case .failure(let failure):
          shots.log("probe \(renderer.rawValue): FAILED \(failure.reason)")
        }
      }
      shots.log("probe window: \(shots.lastWindowState)")
    }

    func testScreens() throws {
      let shots = try makeShots()
      defer { shots.finish(section: "screens") }
      for screen in Self.staticScreens {
        if screen.framing == .skipped {
          shots.log("SKIPPED \(screen.name): \(screen.notes.joined(separator: "; "))")
          continue
        }
        shots.capture(screen.name, notes: screen.notes, framing: screen.framing, screen.build)
      }
      captureSimulations(shots)
      captureStubRefusals(shots)
      captureInstallerLog(shots)
    }

    // MARK: Simulation flows

    /// The flavour's preselected target, as the app starts with it.
    private static let selection =
      InstallerFlavour.current.featured(
        in: InstallerFlavour.current.offered(from: DistributionRegistry.installable)
      )
      .map { AuroraInstallationSelection($0) } ?? AuroraInstallationSelection()

    private static func session(_ environment: any InstallerEnvironment) -> InstallerSession {
      InstallerSession(
        environment: environment,
        allowsEncryption: selection.distribution.supportsDesktop
          && InstallerBuildProfile.current.allowsEncryption)
    }

    private static func page(
      _ session: InstallerSession, developerMode: Bool = false, showsReview: Bool = false
    ) -> AnyView {
      AnyView(
        window(developerMode: developerMode) {
          OnePageInstallerView(
            renderingSession: session, selection: Self.selection, showsReview: showsReview)
        })
    }

    /// What the page shows natively in this phase.
    private static func notes(for session: InstallerSession) -> [String] {
      switch session.phase {
      case .inspecting, .installing, .awaitingRecovery: [nativeSpinner]
      default: []
      }
    }

    /// The app's first steps for a new session: inspect this Mac, read the
    /// channels, prepare the plan and show it.
    private static func openPlan(_ session: InstallerSession) async {
      await session.inspect()
      await session.refreshChannelAvailability()
      if case .welcome = session.phase { await session.continueToPlan() }
      if case .planPrepared = session.phase { session.continueToPlanReview() }
    }

    private static func submitTestAccount(_ session: InstallerSession) async {
      guard
        let authorization = try? MachineOwnerAuthorization(
          username: "owner", password: Data("simulation".utf8))
      else { return }
      await session.submit(authorization)
    }

    private func capturePage(
      _ shots: Shots, _ name: String, _ session: InstallerSession, developerMode: Bool = false,
      showsReview: Bool = false
    ) {
      shots.capture(name, notes: Self.notes(for: session)) { _ in
        Self.page(session, developerMode: developerMode, showsReview: showsReview)
      }
    }

    private func captureCredentialSheet(
      _ shots: Shots, _ name: String, _ session: InstallerSession
    ) {
      guard let context = session.credentialSheet.context else { return }
      shots.capture(name, notes: [Self.textFields, Self.nativeSpinner], framing: .fitting) { _ in
        AnyView(
          CredentialSheet(context: context, isSimulation: false, onCancel: {}, onSubmit: { _ in }))
      }
    }

    /// Every scenario where it settles, with and without the Developer mode
    /// badge; a scenario that reaches the plan also goes on through approval,
    /// the password and the installation.
    private func captureSimulations(_ shots: Shots) {
      for scenario in InstallerSimulationScenario.allCases {
        let name = "sim-\(scenario.rawValue)"
        let session = Self.session(
          InstallerSimulationEnvironment(scenario: scenario, delay: .milliseconds(60)))
        if !Shots.drive(session, limit: 5, { await Self.openPlan(session) }) {
          shots.log("NOTE \(name): still changing after 5 s (\(Shots.describe(session.phase)))")
        }
        capturePage(shots, name, session)
        capturePage(shots, name + "-devmode", session, developerMode: true)
        guard case .planReview(let plan, _) = session.phase else { continue }

        // A new installation's plan is two screens: Space, then Ready to
        // install (a flavour without the review approves from Space).
        if OnePageInstallerView.usesSpaceScreen(plan) {
          capturePage(shots, name + "-2a-space", session)
          if InstallerFlavour.current.has(.review) {
            capturePage(shots, name + "-2b-ready", session, showsReview: true)
          }
          // Developer mode's Startup security statement: on Ready to
          // install, or on Space in a flavour without it.
          if scenario == .success {
            if InstallerFlavour.current.has(.review) {
              capturePage(
                shots, name + "-2b-ready-devmode", session, developerMode: true, showsReview: true)
            } else {
              capturePage(shots, name + "-2a-space-devmode", session, developerMode: true)
            }
          }
        }
        session.setAcknowledged(true)
        session.approve()
        _ = Shots.drive(session, limit: 2, {})
        capturePage(shots, name + "-2c-approved", session)
        session.presentInstallCredentials()
        captureCredentialSheet(shots, name + "-3-password", session)
        guard session.credentialSheet.context != nil else { continue }
        if !Shots.drive(session, limit: 15, { await Self.submitTestAccount(session) }) {
          shots.log("NOTE \(name)-4-result: still changing after 15 s")
        }
        capturePage(shots, name + "-4-result", session)
        captureCredentialSheet(shots, name + "-5-password-again", session)
      }
      captureSuccessProgress(shots)
    }

    /// The Install screen part way through, from a slower session.
    private func captureSuccessProgress(_ shots: Shots) {
      let name = "sim-success-3b-progress"
      let session = Self.session(
        InstallerSimulationEnvironment(scenario: .success, delay: .milliseconds(500)))
      _ = Shots.drive(session, limit: 15, { await Self.openPlan(session) })
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()
      Task { await Self.submitTestAccount(session) }
      let reached = Shots.wait(limit: 20) {
        if case .installing(let progress) = session.phase { progress.stepIndex >= 3 } else { false }
      }
      guard reached else {
        shots.log("FAILED \(name): never reached step 4 (\(Shots.describe(session.phase)))")
        return
      }
      shots.capture(
        name, notes: [Self.nativeSpinner, "the session keeps running: variants may differ"]
      ) { _ in Self.page(session) }
    }

    /// "This macOS stub can’t be used on this Mac": the live environment
    /// refuses a Developer mode stub override when it prepares the plan.
    private func captureStubRefusals(_ shots: Shots) {
      let refusals: [(String, NativeStubOverrideError)] = [
        ("unknown", .unknown(requested: "15.0", known: ["macOS 26.6 (25G83)"])),
        ("not-in-release", .notInRelease("macOS 26.6 (25G83)")),
      ]
      for (suffix, refusal) in refusals {
        let name = "stub-refused-\(suffix)"
        let session = Self.session(
          StubRefusingEnvironment(
            base: InstallerSimulationEnvironment(scenario: .success, delay: .milliseconds(60)),
            reason: refusal.message))
        _ = Shots.drive(session, limit: 5, { await Self.openPlan(session) })
        guard case .failed(let failure) = session.phase,
          failure.headline == PlainLanguage.stubOverrideRefusedHeadline
        else {
          shots.log("FAILED \(name): reached \(Shots.describe(session.phase)) instead")
          continue
        }
        capturePage(shots, name, session)
        capturePage(shots, name + "-devmode", session, developerMode: true)
      }
    }

    // MARK: Installer Log

    private func captureInstallerLog(_ shots: Shots) {
      let store = InstallerLogStore()
      InstallerLog.setProcessBuffer(store.buffer)
      defer { InstallerLog.setProcessBuffer(InstallerLogStore.shared.buffer) }
      InstallerLog.progress("Aurora Installer started (simulation; nothing is saved to disk)")
      let session = Self.session(
        InstallerSimulationEnvironment(scenario: .recoveryRetry, delay: .milliseconds(30)))
      _ = Shots.drive(session, limit: 5, { await Self.openPlan(session) })
      session.setAcknowledged(true)
      session.approve()
      session.presentInstallCredentials()
      _ = Shots.drive(session, limit: 15, { await Self.submitTestAccount(session) })
      store.refresh()
      let notes = [
        "NSViewRepresentable: InstallerLogTextView, InstallerLogSearchField",
        "drawn at the log window's default size",
      ]
      let size = CGSize(width: 780, height: 480)
      let logs: [(String, InstallerLogFilter, String)] = [
        ("log-all", .all, ""),
        ("log-errors", .errorsOnly, ""),
        ("log-progress", .errorsAndProgress, ""),
        ("log-search", .all, "bless"),
      ]
      for (name, filter, search) in logs {
        shots.capture(name, notes: notes, framing: .fixed(size)) { _ in
          AnyView(InstallerLogView(store: store, filter: filter, search: search))
        }
      }
    }
  }

  // MARK: - Rendering

  /// Renders views to PNG files and keeps the index.
  @MainActor
  final class Shots {
    struct Variant {
      let dark: Bool
      let size: CGSize
      var folder: String {
        "\(dark ? "dark" : "light")-\(Int(size.width))x\(Int(size.height))"
      }
    }

    enum Renderer: String, CaseIterable {
      case window
      case imagerenderer
    }

    enum Framing: Equatable {
      /// The variant's window size.
      case window
      /// The view's own size, as a sheet takes.
      case fitting
      case fixed(CGSize)
      /// Not drawn; listed in the index.
      case skipped
    }

    struct Failure: Error {
      let reason: String
    }

    /// Light and dark, at the window's default and minimum size.
    static let variants: [Variant] = [false, true].flatMap { dark in
      [CGSize(width: 840, height: 680), CGSize(width: 800, height: 580)].map {
        Variant(dark: dark, size: $0)
      }
    }

    /// The first test in this process starts the index; later ones append.
    private static var indexStarted = false

    let directory: URL
    let preferred: Renderer
    let settle: TimeInterval
    /// How the last offscreen window stood when it was captured.
    private(set) var lastWindowState = "none drawn"
    private var lines = [String]()
    private var windowFailures = 0
    private var windowGivenUp = false

    init(directory: URL) throws {
      self.directory = directory
      let environment = ProcessInfo.processInfo.environment
      preferred =
        environment["AURORA_UI_SHOTS_RENDERER"].flatMap { Renderer(rawValue: $0) } ?? .window
      settle = environment["AURORA_UI_SHOTS_SETTLE"].flatMap { TimeInterval($0) } ?? 0.35
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func log(_ line: String) { lines.append(line) }

    /// Appends this test's lines to `index.txt`.
    func finish(section: String) {
      let url = directory.appendingPathComponent("index.txt")
      var text = ""
      if !Self.indexStarted {
        Self.indexStarted = true
        try? FileManager.default.removeItem(at: url)
        text += """
          Aurora installer UI shots. Renderer: \(preferred.rawValue); window settle \(settle) s.
          Buttons draw bordered: offscreen renders can't capture Liquid Glass. The default
          action keeps its prominent (accent-filled) bordered style.
          Window renders draw in a key, main window: a shot noted "window not key" may show
          the default action grey, as an inactive window does.
          ImageRenderer draws AppKit-backed controls (buttons, toggles, text fields, menus) and
          NSViewRepresentable views as placeholders; a screen's notes name the representables.

          """
      }
      text += "== \(section)\n" + lines.map { $0 + "\n" }.joined()
      lines.removeAll()
      if let handle = try? FileHandle(forWritingTo: url) {
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(text.utf8))
        try? handle.close()
      } else {
        try? Data(text.utf8).write(to: url)
      }
    }

    /// Draws a screen for every variant. A screen that fails is listed with
    /// its reason; the others go on.
    func capture<V: View>(
      _ name: String, notes: [String] = [], framing: Framing = .window,
      _ build: (Variant) -> V
    ) {
      for variant in Self.variants {
        let size: CGSize? =
          switch framing {
          case .window: variant.size
          case .fixed(let fixed): fixed
          case .fitting, .skipped: nil
          }
        let root = build(variant)
          .environment(\.installerDrawsBorderedButtons, true)
          .auroraTypography()
          .background(InstallerTheme.window)
          .environment(\.colorScheme, variant.dark ? .dark : .light)
          .preferredColorScheme(variant.dark ? .dark : .light)
        var renderer = windowGivenUp ? .imagerenderer : preferred
        var extra = [String]()
        var result = render(root, renderer: renderer, size: size, dark: variant.dark)
        if renderer == .window {
          if case .failure(let failure) = result {
            windowFailures += 1
            if windowFailures >= 3 && !windowGivenUp {
              windowGivenUp = true
              log("NOTE window rendering failed 3 times; ImageRenderer from here on")
            }
            extra.append("window failed (\(failure.reason)); fell back to ImageRenderer")
            renderer = .imagerenderer
            result = render(root, renderer: renderer, size: size, dark: variant.dark)
          } else {
            windowFailures = 0
          }
        } else if windowGivenUp && preferred == .window {
          extra.append("fallback: ImageRenderer")
        }
        if renderer == .window, !lastWindowState.hasPrefix("key") {
          extra.append("window not key (\(lastWindowState))")
        }
        switch result {
        case .success(let image):
          let file = write(image, folder: variant.folder, name: name)
          let all = notes + extra
          log(
            "\(file) [\(renderer.rawValue)]"
              + (all.isEmpty ? "" : " (\(all.joined(separator: "; ")))"))
        case .failure(let failure):
          log(
            "FAILED \(variant.folder)/\(name): \(failure.reason)"
              + (extra.isEmpty ? "" : " (\(extra.joined(separator: "; ")))"))
        }
      }
    }

    func render<V: View>(_ view: V, renderer: Renderer, framing: Framing, dark: Bool)
      -> Result<NSBitmapImageRep, Failure>
    {
      let size: CGSize? = if case .fixed(let fixed) = framing { fixed } else { nil }
      return render(view, renderer: renderer, size: size, dark: dark)
    }

    private func render<V: View>(_ view: V, renderer: Renderer, size: CGSize?, dark: Bool)
      -> Result<NSBitmapImageRep, Failure>
    {
      let result =
        switch renderer {
        case .window: renderInWindow(view, size: size, dark: dark)
        case .imagerenderer: renderWithImageRenderer(view, size: size, dark: dark)
        }
      if case .success(let image) = result, Self.isBlank(image) {
        return .failure(Failure(reason: "blank image"))
      }
      return result
    }

    /// A borderless window that can be key and main, so default buttons draw
    /// as the app's active window draws them rather than greyed out.
    private final class CaptureWindow: NSWindow {
      override var canBecomeKey: Bool { true }
      override var canBecomeMain: Bool { true }
    }

    /// Off every screen, so nothing shows on the display or at the login window.
    private static let offscreenOrigin = NSPoint(x: -30_000, y: -30_000)

    /// The app's bundled images come from the source tree (the test runner is
    /// the main bundle), and the process becomes an active app so its
    /// windows can be key.
    static func prepareApplication() {
      let macOS = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      InstallerResources.debugDirectories = [
        macOS.appendingPathComponent("Resources"),
        macOS.appendingPathComponent("Design/Assets"),
      ]
      let app = NSApplication.shared
      if app.activationPolicy() == .prohibited { _ = app.setActivationPolicy(.accessory) }
      app.activate()
    }

    /// The method `RemovalSheetLayoutTests` uses: an offscreen window, then
    /// the view's cached display. `size` nil: the view's fitting size.
    private func renderInWindow<V: View>(_ view: V, size: CGSize?, dark: Bool)
      -> Result<NSBitmapImageRep, Failure>
    {
      let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      let host = NSHostingView(rootView: view.frame(width: size?.width, height: size?.height))
      // The window keeps the installer's size instead of the page's ideal one.
      if size != nil { host.sizingOptions = [] }
      host.appearance = appearance
      let frame = NSRect(origin: Self.offscreenOrigin, size: size ?? host.fittingSize)
      let window = CaptureWindow(
        contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.appearance = appearance
      window.contentView = host
      host.frame = NSRect(origin: .zero, size: frame.size)
      window.setFrameOrigin(Self.offscreenOrigin)
      if !NSApp.isActive { NSApp.activate() }
      window.makeKeyAndOrderFront(nil)
      if !window.isKeyWindow {
        window.orderFrontRegardless()
        window.makeKey()
      }
      window.makeMain()
      defer {
        window.contentView = nil
        window.orderOut(nil)
      }
      if size == nil {
        var previous = CGSize.zero
        for _ in 0..<20 {
          host.layoutSubtreeIfNeeded()
          Self.pump(0.02)
          let fitting = host.fittingSize
          window.setContentSize(fitting)
          host.layoutSubtreeIfNeeded()
          if fitting == previous { break }
          previous = fitting
        }
      }
      Self.pump(settle)
      lastWindowState =
        (window.isKeyWindow ? "key" : "not key") + (window.isMainWindow ? ", main" : ", not main")
        + (NSApp.isActive ? ", app active" : ", app inactive")
        + " at \(Int(window.frame.minX)),\(Int(window.frame.minY))"
      host.layoutSubtreeIfNeeded()
      host.display()
      guard host.bounds.width > 0, host.bounds.height > 0 else {
        return .failure(Failure(reason: "empty window \(host.bounds.size)"))
      }
      guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
        return .failure(Failure(reason: "no bitmap for the window's view"))
      }
      host.cacheDisplay(in: host.bounds, to: image)
      return .success(image)
    }

    /// SwiftUI's own renderer at 2x: needs no window server session.
    private func renderWithImageRenderer<V: View>(_ view: V, size: CGSize?, dark: Bool)
      -> Result<NSBitmapImageRep, Failure>
    {
      let renderer = ImageRenderer(content: view.frame(width: size?.width, height: size?.height))
      renderer.scale = 2
      var image: CGImage?
      if let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) {
        // Dynamic AppKit colours resolve against the drawing appearance.
        appearance.performAsCurrentDrawingAppearance { image = renderer.cgImage }
      } else {
        image = renderer.cgImage
      }
      guard let image else { return .failure(Failure(reason: "ImageRenderer returned no image")) }
      return .success(NSBitmapImageRep(cgImage: image))
    }

    /// One colour everywhere: nothing but the background was drawn.
    static func isBlank(_ image: NSBitmapImageRep) -> Bool {
      guard image.pixelsWide > 0, image.pixelsHigh > 0 else { return true }
      let first = image.colorAt(x: 0, y: 0)
      for y in stride(from: 0, to: image.pixelsHigh, by: 8) {
        for x in stride(from: 0, to: image.pixelsWide, by: 8)
        where image.colorAt(x: x, y: y) != first {
          return false
        }
      }
      return true
    }

    @discardableResult
    func write(_ image: NSBitmapImageRep, folder: String, name: String) -> String {
      // The flavour is chosen at compile time (AURORA_FLAVOUR), so each run
      // names its shots with it and the two flavours' runs never collide.
      let relative = "\(folder)/\(InstallerFlavour.current.id.rawValue)-\(name).png"
      let url = directory.appendingPathComponent(relative)
      do {
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = image.representation(using: .png, properties: [:]) else {
          throw Failure(reason: "PNG encoding failed")
        }
        try data.write(to: url)
        return relative
      } catch {
        return "\(relative) NOT WRITTEN (\(error))"
      }
    }

    // MARK: Sessions

    static func pump(_ seconds: TimeInterval) {
      RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// Pumps the main run loop until `condition` holds, at most `limit` seconds.
    static func wait(limit: TimeInterval, _ condition: () -> Bool) -> Bool {
      let deadline = Date().addingTimeInterval(limit)
      while Date() < deadline {
        if condition() { return true }
        pump(0.05)
      }
      return condition()
    }

    @MainActor private final class Flag {
      var done = false
    }

    /// Runs `work`, then pumps the main run loop until it has ended and the
    /// session's phase has held still for a few polls, at most `limit`
    /// seconds. False if it was still changing.
    static func drive(
      _ session: InstallerSession, limit: TimeInterval,
      _ work: @escaping @MainActor @Sendable () async -> Void
    ) -> Bool {
      let flag = Flag()
      Task { @MainActor in
        await work()
        flag.done = true
      }
      var last = session.phase
      var still = 0
      return wait(limit: limit) {
        if session.phase == last { still += 1 } else { (last, still) = (session.phase, 0) }
        return flag.done && still >= 4 && !session.isBusy
      }
    }

    static func describe(_ phase: InstallerSessionPhase) -> String {
      String(String(describing: phase).prefix(80))
    }
  }

  /// The simulation, except that preparing a plan refuses the Developer mode
  /// macOS stub the way the live environment does.
  private struct StubRefusingEnvironment: InstallerEnvironment {
    let base: InstallerSimulationEnvironment
    let reason: String

    var isSimulation: Bool { base.isSimulation }
    var installationBlocked: Bool { base.installationBlocked }
    var engineSupported: Bool { base.engineSupported }
    var hasApprovedPlan: Bool { base.hasApprovedPlan }
    var helperStatus: HelperDisplay { base.helperStatus }

    func inspect() async throws -> HostDisplay { try await base.inspect() }

    func preparePlan(
      auroraBytes: UInt64?,
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay {
      throw InstallerPlanPreparationError.stubOverrideRefused(reason)
    }

    func approve() throws { try base.approve() }
    func discardApproval() { base.discardApproval() }
    func refreshHelperStatus() -> HelperDisplay { base.refreshHelperStatus() }
    func probeHelperStatus() async -> HelperDisplay { await base.probeHelperStatus() }
    func ensureHelper(
      _ authorization: MachineOwnerAuthorization, reenablingSwitchedOff: Bool
    ) async throws {}

    func execute(
      operation: InstallOperationKind,
      authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      journal: @escaping @Sendable (Data) -> Void
    ) async throws -> CompletionDisplay {
      throw InstallerPlanPreparationError.stubOverrideRefused(reason)
    }

    func channelAvailability() async -> [ReleaseChannel: ReleaseChannelAvailability] {
      await base.channelAvailability()
    }
    func channelReport() async -> ReleaseChannelReport { await base.channelReport() }
  }
#endif
