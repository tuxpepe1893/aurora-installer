import AppKit
import AuroraAppleInstallerTrustCore
import AuroraInstallerUXCore
import Darwin
import SwiftUI

enum ActiveInstallExitAction: Equatable, Sendable {
  case quit
  case closeWindow
}

@MainActor
final class InstallerApplicationDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
  static var removalInProgress = false
  static var installationInProgress = false {
    didSet {
      if !installationInProgress {
        confirmedExitDuringInstall = false
      }
    }
  }
  static var confirmedExitDuringInstall = false
  var confirmActiveInstallExit: @MainActor (ActiveInstallExitAction) -> Bool = {
    InstallerApplicationDelegate.presentActiveInstallExitConfirmation($0)
  }
  private var windowCloseGuards = [ObjectIdentifier: MainWindowCloseGuard]()

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if Self.removalInProgress {
      NSSound.beep()
      return .terminateCancel
    }
    if Self.installationInProgress {
      if Self.confirmedExitDuringInstall || confirmActiveInstallExit(.quit) {
        Self.confirmedExitDuringInstall = true
        return .terminateNow
      }
      return .terminateCancel
    }
    return .terminateNow
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    handleWindowShouldClose(sender, wrappedShouldClose: { true })
  }

  private func handleWindowShouldClose(
    _ sender: NSWindow,
    wrappedShouldClose: () -> Bool
  ) -> Bool {
    if Self.removalInProgress {
      NSSound.beep()
      return false
    }
    if Self.installationInProgress {
      guard Self.confirmedExitDuringInstall || confirmActiveInstallExit(.closeWindow) else {
        return false
      }
      guard wrappedShouldClose() else {
        return false
      }
      Self.confirmedExitDuringInstall = true
      return true
    }
    return wrappedShouldClose()
  }

  func updateMainWindowCloseGuards() {
    for window in NSApp.windows
    where window.sheetParent == nil && window.identifier?.rawValue != InstallerLogWindow.id
      && window.title != InstallerLogWindow.title
    {
      attachCloseGuard(to: window)
      window.standardWindowButton(.closeButton)?.isEnabled = !Self.removalInProgress
    }
  }

  private static func presentActiveInstallExitConfirmation(_ action: ActiveInstallExitAction)
    -> Bool
  {
    let alert = NSAlert()
    alert.alertStyle = .informational
    switch action {
    case .quit:
      alert.messageText = "Quit while installation is running?"
      alert.informativeText =
        "The installation will continue running in the background. You can reopen "
        + "\(InstallerProductIdentity.appName) at any time to check its progress."
      alert.addButton(withTitle: "Keep Open")
      alert.addButton(withTitle: "Quit Anyway")
    case .closeWindow:
      alert.messageText = "Close window while installation is running?"
      alert.informativeText =
        "The installation will continue running in the background. You can reopen "
        + "\(InstallerProductIdentity.appName) at any time to check its progress."
      alert.addButton(withTitle: "Keep Open")
      alert.addButton(withTitle: "Close Window")
    }
    return alert.runModal() == .alertSecondButtonReturn
  }

  func attachCloseGuard(to window: NSWindow) {
    if window.delegate is MainWindowCloseGuard || window.delegate === self {
      return
    }
    let guardDelegate = MainWindowCloseGuard(wrapping: window.delegate) {
      [weak self] sender, wrappedShouldClose in
      self?.handleWindowShouldClose(sender, wrappedShouldClose: wrappedShouldClose)
        ?? wrappedShouldClose()
    }
    windowCloseGuards[ObjectIdentifier(window)] = guardDelegate
    window.delegate = guardDelegate
  }

  static func activateExistingInstance() {
    let bundleIdentifier = Bundle.main.bundleIdentifier ?? InstallerProductIdentity.appIdentifier
    let currentPID = getpid()
    for application in NSRunningApplication.runningApplications(
      withBundleIdentifier: bundleIdentifier)
    where application.processIdentifier != currentPID {
      _ = application.unhide()
      _ = application.activate(options: .activateAllWindows)
      break
    }
  }

  private var instanceLease: InstallerAppInstanceLease?
  /// The running delegate, for the playground's relaunch.
  static weak var current: InstallerApplicationDelegate?

  /// Lets a new instance of the app start before this one has quit.
  func releaseInstanceLease() { instanceLease = nil }

  func applicationWillFinishLaunching(_ notification: Notification) {
    Self.current = self
    #if !DEBUG && !AURORA_PLAYGROUND
      if ProcessInfo.processInfo.arguments.contains("--simulate")
        || ProcessInfo.processInfo.arguments.contains(where: {
          $0.hasPrefix("--preview-screen=") || $0.hasPrefix("--render-flow=")
        })
      {
        fputs("Simulation requires a debug build. Refusing to launch the live installer.\n", stderr)
        NSApplication.shared.terminate(nil)
        return
      }
    #endif
    do {
      let lockFile = try InstallerAppInstanceLease.defaultLockFileURL()
      instanceLease = try InstallerAppInstanceLease.acquire(at: lockFile)
    } catch InstallerAppInstanceLeaseError.alreadyRunning {
      Self.activateExistingInstance()
      fputs(
        "\(InstallerProductIdentity.appName) is already running; activating the existing window.\n",
        stderr)
      NSApplication.shared.terminate(nil)
      return
    } catch {
      fputs(
        "\(InstallerProductIdentity.appName) refused a duplicate or unsafe launch: \(error)\n",
        stderr)
      NSApplication.shared.terminate(nil)
      return
    }
    startInstallerLog()
  }

  /// The one instance logs into the shared store, and the live installer
  /// also appends to the person's log file. Simulations stay in memory, so a
  /// rehearsal never reads as a real installation.
  private static var isSimulatedLaunch: Bool {
    let args = ProcessInfo.processInfo.arguments
    return args.contains("--simulate")
      || args.contains(where: {
        $0.hasPrefix("--preview-screen=") || $0.hasPrefix("--render-flow=")
          || $0.hasPrefix("--snapshot=")
      })
      || Bundle.main.object(forInfoDictionaryKey: "AuroraPreviewOnly") as? Bool == true
      || Playground.isSimulating
      || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
  }

  private func startInstallerLog() {
    let store = InstallerLogStore.shared
    InstallerLog.setProcessBuffer(store.buffer)
    let simulated = Self.isSimulatedLaunch
    if !simulated, let directory = InstallerLogFile.defaultDirectory() {
      store.persist(to: InstallerLogFile(directory: directory))
    }
    InstallerLog.progress(
      "\(InstallerProductIdentity.appName) \(InstallerVersion.current().map { "\($0)" } ?? "") "
        + "started" + (simulated ? " (simulation; nothing is saved to disk)" : ""))
  }

  func applicationWillTerminate(_ notification: Notification) {
    if !Self.isSimulatedLaunch {
      StubPrefetchOrchestrator.shared.cancelForQuit()
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    #if DEBUG
      // The flow renderer ends the app itself once every image is written.
      if CommandLine.arguments.contains(where: { $0.hasPrefix("--render-flow=") }) {
        return false
      }
    #endif
    if Self.removalInProgress {
      return false
    }
    if Self.installationInProgress {
      return Self.confirmedExitDuringInstall
    }
    return true
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    // The install ends with a shutdown the app itself requests. macOS would
    // otherwise treat it as an app open at shutdown and bring it back at the
    // next login, so someone rebooting from Aurora into macOS met the
    // installer again. Opt out for good.
    NSApp.disableRelaunchOnLogin()
    if !Self.isSimulatedLaunch {
      StubPrefetchOrchestrator.shared.beginForHost(
        hasDevOverride: DeveloperMode.shared.requestedStubVersion != nil)
    }
    #if DEBUG
      if let argument = CommandLine.arguments.first(where: { $0.hasPrefix("--render-flow=") }) {
        // Offscreen only: no installer window is shown while it renders.
        let directory = URL(fileURLWithPath: String(argument.dropFirst("--render-flow=".count)))
        NSApp.setActivationPolicy(.accessory)
        DispatchQueue.main.async {
          for window in NSApp.windows { window.orderOut(nil) }
        }
        Task { @MainActor in
          await FlowRenderer.run(directory: directory)
          NSApplication.shared.terminate(nil)
        }
        return
      }
      if let argument = CommandLine.arguments.first(where: { $0.hasPrefix("--snapshot=") }) {
        let path = String(argument.dropFirst("--snapshot=".count))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
          if let view = NSApp.keyWindow?.contentView,
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
          {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            if let data = bitmap.representation(using: .png, properties: [:]) {
              try? data.write(to: URL(fileURLWithPath: path))
            }
          }
          if CommandLine.arguments.contains("--quit-after-snapshot") {
            // An open preview sheet can defer application termination. End it
            // after capture so automated snapshots release their instance lease.
            for window in NSApp.windows {
              if let sheet = window.attachedSheet {
                window.endSheet(sheet)
                sheet.orderOut(nil)
              }
            }
            NSApplication.shared.terminate(nil)
          }
        }
      }
    #endif
    DispatchQueue.main.async {
      for window in NSApp.windows
      where window.sheetParent == nil && window.identifier?.rawValue != InstallerLogWindow.id
        && window.title != InstallerLogWindow.title
      {
        if Bundle.main.object(forInfoDictionaryKey: "AuroraPreviewOnly") as? Bool == true {
          let compact = CommandLine.arguments.contains("--preview-compact")
          window.setContentSize(NSSize(width: 840, height: compact ? 580 : 680))
          window.center()
        }
        self.attachCloseGuard(to: window)
      }
    }

    #if DEBUG
      // A bare SwiftPM executable has no Info.plist, so Launch Services
      // registers it background-only and the window never appears. Promote
      // unbundled debug runs to a regular, frontmost app; the packaged app
      // is already regular and never enters this branch.
      if Bundle.main.bundleURL.pathExtension != "app" {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
      }
    #endif
  }
}

/// Intercepts `windowShouldClose(_:)` on the main installer window while
/// forwarding every other `NSWindowDelegate` callback to SwiftUI's own window
/// delegate.
@MainActor
final class MainWindowCloseGuard: NSObject, NSWindowDelegate {
  private weak var wrappedDelegate: (any NSWindowDelegate)?
  private nonisolated(unsafe) weak var wrappedObject: NSObject?
  private let handleClose: @MainActor (NSWindow, () -> Bool) -> Bool

  init(
    wrapping wrappedDelegate: (any NSWindowDelegate)?,
    handleClose: @escaping @MainActor (NSWindow, () -> Bool) -> Bool
  ) {
    self.wrappedDelegate = wrappedDelegate
    wrappedObject = wrappedDelegate as? NSObject
    self.handleClose = handleClose
    super.init()
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    handleClose(sender) {
      wrappedDelegate?.windowShouldClose?(sender) ?? true
    }
  }

  nonisolated override func responds(to aSelector: Selector!) -> Bool {
    if super.responds(to: aSelector) { return true }
    guard let wrapped = wrappedObject else { return false }
    return wrapped.responds(to: aSelector)
  }

  nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
    if let wrapped = wrappedObject, wrapped.responds(to: aSelector) {
      return wrapped
    }
    return super.forwardingTarget(for: aSelector)
  }
}

@main
struct AuroraAppleInstallerApp: App {
  @NSApplicationDelegateAdaptor(InstallerApplicationDelegate.self)
  private var applicationDelegate

  /// Testers switch to a pre-release channel here. The choice only picks among
  /// the URLs already signed into this build; changing it restarts the check so
  /// nothing planned against one channel is installed from the other.
  @State private var liveSession: InstallerSession?
  @State private var selection: AuroraInstallationSelection

  init() {
    let flavour = InstallerFlavour.current
    let offered = flavour.offered(from: Self.installable(DistributionRegistry.installable))
    do {
      let launch = try InstallerLaunchSelection(
        arguments: Array(CommandLine.arguments.dropFirst()),
        allowsSelection: InstallerBuildProfile.current.showsReleaseChannels, offered: offered
      ) { selection in
        _ = try LiveInstallerEnvironment.releaseConfiguration(for: selection)
      }
      let initial =
        launch.profile ?? flavour.featured(in: offered).map { AuroraInstallationSelection($0) }
        ?? AuroraInstallationSelection()
      _selection = State(initialValue: initial)
      if let channel = launch.channel { ReleaseChannelPreference().select(channel) }
    } catch {
      FileHandle.standardError.write(Data("Aurora Installer: \(error)\n".utf8))
      exit(EX_USAGE)
    }
  }

  /// What this launch can install, before the flavour picks its offer. A
  /// live launch leaves out every target whose verified release the app
  /// doesn't carry: preparing it could only fail. The simulation reads no
  /// release.
  private static func installable(_ list: [DistributionDescriptor]) -> [DistributionDescriptor] {
    guard !launchIsSimulated else { return list }
    return list.filter { LiveInstallerEnvironment.releasedTargetIDs.contains($0.targetID) }
  }

  @State private var choosingSystem = true
  @State private var checkedPendingInstallation = false
  @State private var showsRemoval = false
  /// The startup container chosen with Erase on the Partitions screen.
  @State private var removalTarget: DiskLayoutDisplay.EraseTarget?
  @State private var removalNeedsReview = false
  @State private var removalBusy = false
  /// Command-D. Lives for this launch only; see `DeveloperMode`.
  @State private var developerMode = Self.previewsDeveloperMode
  /// Developer setup's Install task chose to go on to the distributions.
  @State private var developerChoosesDistribution = false

  /// Visual previews can show the Developer mode badge; live launches never
  /// start in Developer mode.
  private static var previewsDeveloperMode: Bool {
    #if DEBUG
      return CommandLine.arguments.contains("--preview-developer-mode")
        && CommandLine.arguments.contains("--simulate")
    #else
      return false
    #endif
  }
  /// Changed to read the profile's default channel again, after Developer
  /// mode is turned off while a developer-only channel was in use.
  @State private var channelCheck = UUID()
  #if DEBUG || AURORA_PLAYGROUND
    @State private var simulation = SimulationControls()
  #endif
  @State private var generation = UUID()

  private var isSimulation: Bool { Self.launchIsSimulated }

  private static var launchIsSimulated: Bool {
    #if AURORA_PLAYGROUND
      return Playground.isSimulating
    #elseif DEBUG
      return ProcessInfo.processInfo.arguments.contains("--simulate")
        || Bundle.main.object(forInfoDictionaryKey: "AuroraPreviewOnly") as? Bool == true
    #else
      return false
    #endif
  }

  @ViewBuilder
  private var installerContent: some View {
    #if DEBUG
      if !simulation.heldScreen.isEmpty {
        if isSimulation {
          InstallerVisualPreview(screen: simulation.heldScreen)
        } else {
          ContentUnavailableView("Visual previews require --simulate", systemImage: "lock.shield")
        }
      } else {
        selectedInstallerContent
      }
    #else
      selectedInstallerContent
    #endif
  }

  /// Developer mode's own first screen, until its Install task goes on to
  /// the chooser.
  private var showsDeveloperSetup: Bool {
    developerMode && InstallerFlavour.current.allowsDeveloperMode && !developerChoosesDistribution
  }

  /// What Developer setup can do in this run, driven by the active or
  /// simulated Mac's board policy.
  private var developerBackend: any DeveloperSetupBackend {
    let device = MacHeaderDisplay.inspect(isSimulation: isSimulation)
    return isSimulation
      ? SimulatedDeveloperSetup(
        deviceIdentifier: device.deviceIdentifier ?? MacHeaderDisplay.simulationDeviceIdentifier)
      : LiveDeveloperSetup(deviceIdentifier: device.deviceIdentifier)
  }

  /// The removal sheet, from Developer setup's tools, when the Installation
  /// menu's Erase Linux… could open it too.
  private var developerErase: (() -> Void)? {
    guard !removalNeedsReview, !showsRemoval, liveSession?.canChangeChannel == true else {
      return nil
    }
    return {
      removalTarget = nil
      showsRemoval = true
    }
  }

  @ViewBuilder
  private var selectedInstallerContent: some View {
    #if DEBUG || AURORA_PLAYGROUND
      let selectedChannel = isSimulation ? simulation.channel : channel
    #else
      let selectedChannel = channel
    #endif
    if choosingSystem, showsDeveloperSetup {
      DeveloperSetupView(
        device: .inspect(isSimulation: isSimulation), channel: selectedChannel,
        backend: developerBackend,
        onContinue: { request in
          stubOverride = DeveloperMode.shared.stubOverride
          if stubOverride != nil {
            StubPrefetchOrchestrator.shared.cancelAndDiscard()
          }
          if request.mode.choosesDistribution && InstallerFlavour.current.allowsDistributionPicker {
            developerChoosesDistribution = true
          } else {
            selection = InstallerFlavour.current.clampSelection(selection)
            choosingSystem = false
            generation = UUID()
          }
        },
        onReplaceStage1: {
          // Jump to the installer plan/existing-installations view so the
          // developer can update or replace an existing stub's Aura Stage 1.
          selection = InstallerFlavour.current.clampSelection(selection)
          choosingSystem = false
          generation = UUID()
        }, onErase: developerErase)
    } else if choosingSystem {
      AuroraWelcomeView(
        selection: $selection, device: .inspect(isSimulation: isSimulation),
        channel: selectedChannel,
        availability: isSimulation ? nil : selectedChannel.flatMap { menuAvailability[$0] },
        distributions: InstallerFlavour.current.offered(
          from: Self.installable(DeveloperMode.distributions(isOn: developerMode)))
      ) {
        choosingSystem = false
        generation = UUID()
      }
    } else {
      flowContent
    }
  }

  @ViewBuilder
  private var flowContent: some View {
    #if DEBUG || AURORA_PLAYGROUND
      if isSimulation {
        SimulationDashboard(
          controls: simulation, selection: selection, onSessionAvailable: { liveSession = $0 },
          onRemoveLinux: { showsRemoval = true },
          onEraseInstallation: {
            removalTarget = $0
            showsRemoval = true
          },
          onChooseSystem: {
            liveSession = nil
            developerChoosesDistribution = false
            choosingSystem = true
            generation = UUID()
          })
      } else {
        liveContent
      }
    #else
      if ProcessInfo.processInfo.arguments.contains("--simulate") {
        ContentUnavailableView(
          "Simulation needs a debug build.", systemImage: "lock.shield")
      } else {
        liveContent
      }
    #endif
  }

  private var liveContent: some View {
    OnePageInstallerView(
      environment: LiveInstallerEnvironment(selection: selection), channel: channel,
      selection: selection, startAtPlan: true,
      onSessionAvailable: { liveSession = $0 }, onRemoveLinux: { showsRemoval = true },
      onEraseInstallation: {
        removalTarget = $0
        showsRemoval = true
      },
      onChooseSystem: {
        liveSession?.cancelPrefetchOnQuit()
        liveSession = nil
        choosingSystem = true
        generation = UUID()
      })
  }

  /// The channel the selected profile reads: the Release channel menu's
  /// choice, or this launch's default from the profile's verified Edge
  /// catalog. `nil` while that catalog is read, or when the bundle has no
  /// release descriptor for the profile.
  @State private var channel: ReleaseChannel?
  /// What each channel offers the selected profile on this Mac while the
  /// person is still choosing; a session reads its own. `nil` while it is read.
  @State private var chooserReport: ReleaseChannelReport?

  var body: some Scene {
    WindowGroup(PlainLanguage.windowTitle) {
      InstallerWindowChrome(
        developerMode: developerMode, onTurnOffDeveloperMode: { setDeveloperMode(false) },
        showsMasthead: showsMasthead
      ) {
        Group {
          if removalNeedsReview {
            VStack {
              ContentUnavailableView(
                "Removal needs a check", systemImage: "externaldrive.badge.exclamationmark",
                description: Text(
                  "Check the removal record and the disk layout before you change any disk."))

            }
          } else {
            installerContent
          }
        }
        .id(generation)
      }
      .task(id: selection.profileID + channelCheck.uuidString) {
        guard !isSimulation else { return }
        // Another profile's channel says nothing about this one.
        channel = nil
        chooserReport = nil
        let decided = await LiveInstallerEnvironment.releaseChannel(for: selection)
        // A newer selection's check replaces this one.
        guard !Task.isCancelled else { return }
        channel = decided
        // Read even if the person has gone on, so Back finds it.
        let report = await LiveInstallerEnvironment.channelReport(for: selection)
        guard !Task.isCancelled else { return }
        chooserReport = report
      }
      .task {
        guard !isSimulation, !checkedPendingInstallation else { return }
        checkedPendingInstallation = true
        do {
          if let hint = try LiveInstallerEnvironment.pendingJobStore().load() {
            selection = InstallerFlavour.current.clampSelection(hint.ticket.selection)
            choosingSystem = false
          }
        } catch {
          // The live environment reports unsafe state before fresh admission.
          choosingSystem = false
        }
      }
      .onReceive(
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
      ) { _ in
        liveSession?.cancelPrefetchOnQuit()
      }
      .onChange(of: liveSession?.isExecuting == true, initial: true) { _, executing in
        InstallerApplicationDelegate.installationInProgress = executing
        applicationDelegate.updateMainWindowCloseGuards()
      }
      .disabled(showsRemoval)
      .sheet(
        isPresented: $showsRemoval,
        onDismiss: {
          removalTarget = nil
          generation = UUID()
        }
      ) {
        AuroraRemovalSheet(
          isSimulation: isSimulation,
          onBusyChanged: { busy in
            removalBusy = busy
            InstallerApplicationDelegate.removalInProgress = busy
            applicationDelegate.updateMainWindowCloseGuards()
          }, onClose: { showsRemoval = false }, onRequiresReview: { removalNeedsReview = true },
          simulationScenario: previewRemovalScenario,
          eraseTarget: removalTarget)
      }
      .preferredColorScheme(previewColorScheme)
      .playgroundBadge()
      .installerWindowStyle()
    }
    .defaultSize(width: 840, height: 680)
    .windowResizability(.contentMinSize)
    .windowStyle(.hiddenTitleBar)
    .commands {
      CommandGroup(before: .windowList) {
        InstallerLogMenuItem()
        Divider()
      }
      InstallerAboutCommands()
      #if DEBUG || AURORA_PLAYGROUND
        if isSimulation {
          CommandMenu("Simulation") {
            Picker("Hold Screen", selection: $simulation.heldScreen) {
              Text("Live simulation").tag("")
              Text("Checking this Mac").tag("loading")
              Text("Preparing to install").tag("preparing")
              Text("Disk allocation").tag("allocation")
            }
            Divider()
            Picker("Scenario", selection: $simulation.scenario) {
              ForEach(InstallerSimulationScenario.allCases) { item in
                Text(item.title).tag(item)
              }
            }
            Picker("Test Channel", selection: $simulation.channel) {
              ForEach(ReleaseChannel.allCases, id: \.self) { item in
                Text(PlainLanguage.badge(for: item)).tag(item)
              }
            }.disabled(!simulation.canChangeChannel)
            Toggle("Slow Playback", isOn: $simulation.slow)
            Picker("Appearance", selection: $simulation.appearance) {
              ForEach(SimulationControls.AppearanceOverride.allCases) { item in
                Text(item.rawValue).tag(item)
              }
            }
            Divider()
            Button("Preview Recovery Handoff…") { simulation.previewsRecoveryHandoff = true }
            Picker("Removal Scenario", selection: $simulation.removalScenario) {
              ForEach(RemovalPreviewScenario.allCases, id: \.self) { item in
                Text(item.rawValue).tag(item)
              }
            }.disabled(removalBusy)
            Divider()
            Button("Reset Simulation") {
              guard !removalBusy else { return }
              showsRemoval = false
              removalNeedsReview = false
              liveSession = nil
              developerChoosesDistribution = false
              choosingSystem = true
              simulation.reset()
              generation = UUID()
            }.disabled(removalBusy)
            Button("Scenario Guidance…") { simulation.showGuidance() }
          }
        }
      #endif
      CommandMenu("Installation") {
        Button(
          InstallerFlavour.current.allowsDistributionPicker
            ? "Choose a System" : "Back to Welcome"
        ) {
          liveSession?.cancelPrefetchOnQuit()
          liveSession = nil
          developerChoosesDistribution = false
          choosingSystem = true
          generation = UUID()
        }.disabled(
          !choosingSystem
            && (liveSession?.isExecuting == true
              || (!isSimulation && liveSession?.canChangeChannel != true))
        )
        Divider()
        Button("Erase Linux…") {
          removalTarget = nil
          showsRemoval = true
        }
        .disabled(removalNeedsReview || showsRemoval || liveSession?.canChangeChannel != true)
        Divider()
        Toggle(PlainLanguage.developerModeMenuItem, isOn: developerModeBinding)
          .keyboardShortcut("d", modifiers: .command)
          .disabled(!canToggleDeveloperMode)
      }
      if InstallerBuildProfile.current.showsReleaseChannels {
        CommandMenu(PlainLanguage.channelMenuTitle) {
          if let lockReason = channelMenuLockReason {
            Text(lockReason)
            Divider()
          }
          // One toggle per channel rather than an inline picker, so a channel
          // with nothing for this Mac can be shown with why it is unavailable.
          ForEach(
            DeveloperMode.menuChannels(isOn: developerMode, inUse: shownChannel), id: \.self
          ) { option in
            let availability = menuAvailability[option]
            Toggle(
              PlainLanguage.channelMenuItem(option, availability: availability),
              isOn: channelBinding(option)
            )
            .disabled(
              !PlainLanguage.channelMenuItemEnabled(
                option, selected: shownChannel, availability: availability))
          }
          .disabled(channelMenuLockReason != nil)
          Divider()
          Button(PlainLanguage.channelMenuCheckAgain) {
            if choosingSystem {
              checkChooserChannelsAgain()
              return
            }
            guard let session = liveSession else { return }
            let profileID = selection.profileID
            Task {
              // One read refreshes the menu and decides again a default that
              // came from a failed Edge check; an answer that arrives after
              // another distribution or session is on screen is dropped.
              let decided = await ReleaseChannelPreference().checkAgain(
                profileID: profileID,
                read: {
                  await session.refreshChannelAvailability()
                  return session.edgeCheck
                },
                beta: { session.channelAvailability[.rc] },
                isCurrent: { selection.profileID == profileID && liveSession === session })
              if let decided { channel = decided }
            }
          }
          .disabled(channelMenuLockReason != nil)
        }
      }
    }

    Window(InstallerLogWindow.title, id: InstallerLogWindow.id) {
      InstallerLogView(store: .shared)
        .preferredColorScheme(previewColorScheme)
    }
    .defaultSize(width: 780, height: 480)
    // The Window menu's own item, with ⌘L, opens it.
    .commandsRemoved()

    // About and Legal and Trademarks: fixed-size windows opened from the
    // app menu, the Help menu and About's button.
    Window("About \(InstallerFlavour.current.productName)", id: InstallerAboutView.windowID) {
      InstallerAboutView()
        .preferredColorScheme(previewColorScheme)
    }
    .windowResizability(.contentSize)
    .windowStyle(.hiddenTitleBar)
    .restorationBehavior(.disabled)
    .commandsRemoved()

    Window(PlainLanguage.legalWindowTitle, id: LegalNoticesView.windowID) {
      LegalNoticesView()
        .preferredColorScheme(previewColorScheme)
    }
    .windowResizability(.contentSize)
    .restorationBehavior(.disabled)
    .commandsRemoved()
  }

  private var previewColorScheme: ColorScheme? {
    #if DEBUG || AURORA_PLAYGROUND
      if CommandLine.arguments.contains(where: { $0.hasPrefix("--preview-screen=") }) {
        return CommandLine.arguments.contains("--preview-dark") ? .dark : .light
      }
      if isSimulation { return simulation.appearance.colorScheme }
    #endif
    return nil
  }

  private var previewRemovalScenario: String? {
    #if DEBUG || AURORA_PLAYGROUND
      if isSimulation { return simulation.removalScenario.rawValue }
    #endif
    return nil
  }

  /// The channel the plan on screen reads: an existing installation's own
  /// for Reset and Update Boot Loader, otherwise the selected profile's.
  private var shownChannel: ReleaseChannel? {
    liveSession?.existingInstallationChannel ?? channel
  }

  /// What the menu says each channel offers: the chooser's own read before a
  /// session exists, then the session's.
  private var menuAvailability: [ReleaseChannel: ReleaseChannelAvailability] {
    choosingSystem
      ? chooserReport?.availability ?? [:] : liveSession?.channelAvailability ?? [:]
  }

  /// Check Channels Again on the Choose page, where there is no session yet.
  private func checkChooserChannelsAgain() {
    let choice = selection
    Task {
      let decided = await ReleaseChannelPreference().checkAgain(
        profileID: choice.profileID,
        read: {
          let report = await LiveInstallerEnvironment.channelReport(for: choice)
          guard selection.profileID == choice.profileID else { return nil }
          chooserReport = report
          return report.edge
        },
        beta: { chooserReport?.availability[.rc] },
        isCurrent: { selection.profileID == choice.profileID && choosingSystem })
      if let decided { channel = decided }
    }
  }

  /// Plain-English explanation whenever the Release channel menu is locked,
  /// or `nil` when channels can be chosen.
  private var channelMenuLockReason: String? {
    PlainLanguage.channelMenuLockReason(
      choosingSystem: choosingSystem,
      removalNeedsReview: removalNeedsReview,
      showsRemoval: showsRemoval,
      isSimulation: isSimulation,
      channelResolved: channel != nil,
      sessionCanChangeChannel: liveSession?.canChangeChannel,
      installationStarted: liveSession?.hasExecutionStarted == true
        || liveSession?.isExecuting == true,
      recoveryActive: liveSession?.recoveryAccount != nil,
      editingOrPromptActive: liveSession?.isEditingSize == true
        || liveSession?.credentialSheet.context != nil)
  }

  /// Developer mode can be turned on or off while the user is choosing a
  /// system or reviewing a plan, never while an installation or removal runs.
  private var canToggleDeveloperMode: Bool {
    !removalNeedsReview && !showsRemoval && !removalBusy
      && (choosingSystem || liveSession?.canChangeChannel == true)
  }

  /// Whether the screen on show draws an `InstallerMasthead`, and with it
  /// the Developer mode badge.
  private var showsMasthead: Bool {
    if removalNeedsReview { return false }
    #if DEBUG
      if !simulation.heldScreen.isEmpty { return isSimulation }
      return true
    #else
      return choosingSystem || !ProcessInfo.processInfo.arguments.contains("--simulate")
    #endif
  }

  private var developerModeBinding: Binding<Bool> {
    Binding(get: { developerMode }, set: { setDeveloperMode($0) })
  }

  @State private var stubOverride: StubOverrideChoice?

  /// Turning Developer mode on opens Developer setup; turning it off drops any
  /// developer-only channel, distribution or stub, and the plan on screen
  /// starts again from the regular defaults.
  private func setDeveloperMode(_ on: Bool) {
    guard on != developerMode, canToggleDeveloperMode else { return }
    let usedDeveloperOverrides = !on && DeveloperMode.shared.hasActiveOverrides
    developerMode = on
    developerChoosesDistribution = false
    DeveloperMode.shared.isOn = on
    InstallerLog.progress(
      on ? PlainLanguage.developerModeOnLog : PlainLanguage.developerModeOffLog)
    guard !on else { return }
    let usedStubOverride = stubOverride != nil
    stubOverride = nil
    if usedStubOverride && !isSimulation {
      StubPrefetchOrchestrator.shared.beginForHost(hasDevOverride: false)
    }
    let preference = ReleaseChannelPreference()
    let usedDeveloperChannel = channel.map(DeveloperMode.isDeveloperChannel) ?? false
    preference.select(DeveloperMode.choiceAfterLeaving(preference.stored))
    let regular = DeveloperMode.selectionAfterLeaving(selection)
    let changedSelection = regular != selection
    selection = regular
    guard usedDeveloperChannel || changedSelection || usedStubOverride || usedDeveloperOverrides
    else { return }
    if usedDeveloperChannel { channelCheck = UUID() }
    if !choosingSystem {
      liveSession?.cancelPrefetchOnQuit()
      liveSession = nil
      generation = UUID()
    }
  }

  private func channelBinding(_ option: ReleaseChannel) -> Binding<Bool> {
    Binding(
      get: { shownChannel == option },
      set: { isOn in
        guard isOn, option != shownChannel,
          channelMenuLockReason == nil,
          PlainLanguage.channelMenuItemEnabled(
            option, selected: shownChannel, availability: menuAvailability[option])
        else {
          return
        }
        ReleaseChannelPreference().select(option)
        guard option == channel else {
          channel = option
          return
        }
        // The plan on screen read an existing installation's channel; start
        // again on the chosen one, as any other channel switch does.
        liveSession?.cancelPrefetchOnQuit()
        liveSession = nil
        generation = UUID()
      }
    )
  }
}

extension Playground {
  /// Gives up this instance's lease so the relaunched one can take it.
  @MainActor static func releaseInstanceLease() {
    InstallerApplicationDelegate.current?.releaseInstanceLease()
  }
}
