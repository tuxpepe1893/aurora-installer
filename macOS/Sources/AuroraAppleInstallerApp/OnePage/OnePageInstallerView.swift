import AppKit
import AuroraAppleInstallerTrustCore
import AuroraInstallerUXCore
import SwiftUI

/// Version 2 of the installer: one page. The wordmark on top, this Mac in a
/// line, then whatever the moment needs — a download bar, the disk split, an
/// install bar, the Recovery steps — and one primary action underneath.
/// The trust chain and the session are untouched; only the presentation is
/// flattened.
struct OnePageInstallerView: View {
  @Environment(\.scenePhase) private var scenePhase
  @State private var session: InstallerSession
  @State private var showsShutdownConfirmation = false
  @State private var showsRecoveryRetryConfirmation = false
  @State private var showsStartOverConfirmation = false
  /// The option the person chose under Where to install. Until then the
  /// layout's own preselection applies.
  @State private var selectedPartitionOption: String?
  /// The row whose Erase or Reset sheet is open.
  @State private var erasingRow: DiskLayoutDisplay.Row?
  @State private var resettingRow: DiskLayoutDisplay.Row?
  /// Ready to install is on screen instead of Space. Both are the engine's
  /// plan review; this is presentation only.
  @State private var showsReview = false
  /// The distribution's encryption default is applied once per plan.
  @State private var appliedEncryptionDefault = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.installerFlavour) private var flavour
  /// Set while Developer mode is on (`InstallerWindowChrome`).
  @Environment(\.developerModeTurnOff) private var developerModeTurnOff
  private let device: MacHeaderDisplay
  /// Which channel this Mac reads. Owned by the scene so the banner always
  /// names the channel the next preparation will actually fetch; `nil` when
  /// the bundle has no release descriptor to fetch from.
  let selection: AuroraInstallationSelection
  let startAtPlan: Bool
  let channel: ReleaseChannel?
  let onChannelAvailability: (Bool) -> Void
  let onSessionAvailable: (InstallerSession) -> Void
  let onRemoveLinux: () -> Void
  /// Erase one installation: the removal service's review, which must find
  /// the startup container with this partition UUID.
  let onEraseInstallation: (DiskLayoutDisplay.EraseTarget) -> Void
  let onChooseSystem: (() -> Void)?
  /// Rendering an already driven session: no inspection on appear and no
  /// sheets, which the renderer draws on their own.
  private var rendersExistingSession = false

  init(
    environment: any InstallerEnvironment,
    channel: ReleaseChannel?,
    selection: AuroraInstallationSelection = AuroraInstallationSelection(),
    startAtPlan: Bool = false,
    onChannelAvailability: @escaping (Bool) -> Void = { _ in },
    onSessionAvailable: @escaping (InstallerSession) -> Void = { _ in },
    onRemoveLinux: @escaping () -> Void = {},
    onEraseInstallation: @escaping (DiskLayoutDisplay.EraseTarget) -> Void = { _ in },
    onChooseSystem: (() -> Void)? = nil
  ) {
    _session = State(
      initialValue: InstallerSession(
        environment: environment,
        allowsEncryption: selection.distribution.supportsDesktop
          && InstallerBuildProfile.current.allowsEncryption,
        simulatesSharing: true
      ))
    self.device = MacHeaderDisplay.inspect(isSimulation: environment.isSimulation)
    self.selection = selection
    self.startAtPlan = startAtPlan
    self.channel = channel
    self.onChannelAvailability = onChannelAvailability
    self.onSessionAvailable = onSessionAvailable
    self.onRemoveLinux = onRemoveLinux
    self.onEraseInstallation = onEraseInstallation
    self.onChooseSystem = onChooseSystem
  }

  #if DEBUG
    /// The flow renderer's page for a session it drives itself.
    /// `showsReview` opens a new installation's plan on Ready to install
    /// instead of Space, so the harness can draw each.
    init(
      renderingSession session: InstallerSession, selection: AuroraInstallationSelection,
      selectedPartitionOption: String? = nil, showsReview: Bool = false
    ) {
      _session = State(initialValue: session)
      _selectedPartitionOption = State(initialValue: selectedPartitionOption)
      _showsReview = State(initialValue: showsReview)
      device = .simulation
      self.selection = selection
      startAtPlan = false
      channel = .testing
      onChannelAvailability = { _ in }
      onSessionAvailable = { _ in }
      onRemoveLinux = {}
      onEraseInstallation = { _ in }
      onChooseSystem = {}
      rendersExistingSession = true
    }
  #endif

  var body: some View {
    Group {
      if let account = session.recoveryAccount, let target = account.target {
        RecoveryHandoffView(
          volumeName: target.volumeName, session: session, selection: selection, device: device,
          onReinstall: preservedReinstallAction)
      } else if case .awaitingRecovery = session.phase, !session.updatingBootLoader {
        RecoveryHandoffView(
          volumeName: "Aurora", session: session.isSimulation ? nil : session, selection: selection,
          device: device)
      } else if case .done(let completion) = session.phase {
        // All done (unified Finish screen for both flavours): its own full-window page.
        InstallerDoneView(
          headline: flavour.id == .omarchy && completion.nextAction == .verifyInstalledSystem
            ? OmarchyStrings.current.finishTitle : completion.headline,
          detail: completion.nextAction == .verifyInstalledSystem
            ? "Restart your Mac to start \(targetName)." : completion.subheadline,
          targetName: targetName, restartMessage: session.restartMessage
        ) {
          actions
        }
      } else {
        installerPage
      }
    }
    .foregroundStyle(InstallerTheme.text)
    .background(InstallerTheme.window)
    .onChange(of: session.canChangeChannel, initial: true) { _, available in
      onChannelAvailability(available)
    }
    .task {
      guard !rendersExistingSession else { return }
      onSessionAvailable(session)
      await recheck()
    }
    .onChange(of: channel) { previous, current in
      // Settling this launch's default fills in the channel a preparation
      // already waited for, so it restarts nothing.
      guard previous != nil, current != nil else { return }
      // Switching channel discards anything already planned: the new channel
      // may name a different release entirely.
      Task { await recheck() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        session.refreshHelperStatus()
      }
    }
    .onChange(of: session.phase, initial: true) { _, phase in
      if startAtPlan, case .welcome = phase {
        Task { await session.continueToPlan() }
      }
      // One page has no "everything is ready" stop: go straight to the plan.
      if case .planPrepared = phase {
        session.continueToPlanReview()
      }
    }
    .sheet(isPresented: credentialSheetBinding) {
      if let context = session.credentialSheet.context {
        CredentialSheet(
          context: context,
          isSimulation: session.isSimulation,
          onCancel: { session.dismissCredentials() },
          onSubmit: { authorization in
            Task { await session.submit(authorization) }
          },
          onCheckHelper: { await session.checkWhetherHelperIsSwitchedOff() }
        )
      }
    }
    .sheet(isPresented: installStatsQuestionBinding) {
      if let question = session.installStatsQuestion {
        InstallStatsQuestionSheet(
          question: question,
          onAnswer: { session.answerInstallStatsQuestion(shares: $0) })
      }
    }
    .sheet(isPresented: $showsShutdownConfirmation) {
      ConfirmationSheet.shutDown(
        volumeName: session.recoveryTargetVolumeName,
        targetDetail: session.recoveryTargetDetail,
        updatingBootLoader: session.updatingBootLoader,
        onConfirm: {
          showsShutdownConfirmation = false
          session.shutDown()
        },
        onCancel: { showsShutdownConfirmation = false }
      )
    }
    .sheet(isPresented: $showsRecoveryRetryConfirmation) {
      ConfirmationSheet(
        title: PlainLanguage.recoveryRetryConfirmationTitle,
        message: PlainLanguage.recoveryRetryConfirmationBody,
        action: PlainLanguage.recoveryRetryConfirmationAction,
        onConfirm: {
          showsRecoveryRetryConfirmation = false
          session.presentRecoveryRetryCredentials()
        },
        onCancel: { showsRecoveryRetryConfirmation = false }
      )
    }
    .sheet(item: $erasingRow) { row in
      if case .partitions(_, let layout) = session.phase {
        EraseInstallationSheet(
          layout: layout, row: row, onCancel: { erasingRow = nil },
          onErase: {
            erasingRow = nil
            if let target = row.eraseTarget { onEraseInstallation(target) }
          })
      }
    }
    .sheet(item: $resettingRow) { row in
      ResetInstallationSheet(
        row: row, selection: selection, onCancel: { resettingRow = nil },
        onReset: {
          resettingRow = nil
          Task { await session.reset(row.id) }
        })
    }
    .onChange(of: session.phase) { _, phase in
      switch phase {
      case .planReview, .awaitingInstall: break
      default:
        showsReview = false
        appliedEncryptionDefault = false
      }
      if case .partitions(_, let layout) = phase,
        let selected = selectedPartitionOption,
        !layout.options.contains(where: { $0.id == selected })
      {
        selectedPartitionOption = nil
      }
    }
    .sheet(isPresented: $showsStartOverConfirmation) {
      ConfirmationSheet.startOver(
        onConfirm: {
          showsStartOverConfirmation = false
          Task {
            guard await session.startOver() else { return }
            if let onChooseSystem { onChooseSystem() } else { await recheck() }
          }
        },
        onCancel: { showsStartOverConfirmation = false }
      )
    }
  }

  private var preservedReinstallAction: (() -> Void)? {
    guard session.canShowExistingInstallOptions else { return nil }
    return { session.showExistingInstallOptions() }
  }

  private var installerPage: some View {
    InstallerPage(
      header: InstallerPageHeader(
        device: device, channel: session.existingInstallationChannel ?? channel,
        existingInstallation: session.existingInstallationChannel != nil),
      step: flowStep, title: pageTitle,
      centersContent: pageContentAlignment == .center,
      scrolls: isPartitions || isReview || isInstalling,
      grows: isInstalling
    ) {
      VStack(alignment: .leading, spacing: Space.l) { stage }
        .id(pageKey)
        .transition(InstallerMotion.pageTransition(reduceMotion: reduceMotion))
    } note: {
      if case .planReview = session.phase, session.isBusy {
        HStack(spacing: Space.xs) {
          NativeSpinner().controlSize(.small)
          Text("Checking available space…")
        }
        .foregroundStyle(flavour.palette.secondaryText.color)
      } else if isReview, case .planReview(let plan, _) = session.phase {
        if flavour.id == .omarchy {
          Text(plan.releaseDescription)
        } else {
          Text("\(OmarchyStrings.current.summaryPrompt) · \(plan.releaseDescription)")
        }
      } else if isSpace, flavour.id == .omarchy {
        Text(OmarchyStrings.current.diskIntro)
      }
    } actions: {
      if session.phase != .inspecting && !showsActionsInline { actions }
    }
    .animation(InstallerMotion.page(reduceMotion: reduceMotion), value: pageKey)
    .modifier(
      HiddenEncryptionOption(
        key: hiddenEncryptionKey,
        isOn: Binding(
          get: { session.encryptLinuxDisk },
          set: { if canChangeHiddenEncryption { session.setEncryptLinuxDisk($0) } })))
  }

  /// The flavour's Command-key encryption toggle: nil when the flavour shows
  /// the option on screen instead. Fixed for the session, so the page keeps
  /// its identity; the key only changes the plan while it can change.
  private var hiddenEncryptionKey: Character? {
    guard session.allowsEncryption else { return nil }
    return flavour.hiddenOptions.first { $0.kind == .encryption }?.key
  }

  private var canChangeHiddenEncryption: Bool {
    guard case .planReview = session.phase else { return false }
    return !session.isBusy
  }

  /// Encryption starts as the distribution's data says (off for every
  /// distribution but Omarchy), once per plan.
  private func applyEncryptionDefault() {
    guard !appliedEncryptionDefault, session.allowsEncryption,
      let descriptor = selection.distribution.descriptor
    else { return }
    appliedEncryptionDefault = true
    session.setEncryptLinuxDisk(descriptor.encryptsByDefault)
  }

  /// Space's Continue: always advances to the review/overview confirmation
  /// screen (never auto-approving on Space, and with no extra checkboxes on
  /// Space).
  private func continueFromSpace() async {
    if session.planNeedsCheck { await session.checkDraftAllocation() }
    guard !session.planNeedsCheck else { return }
    showsReview = true
  }

  /// The engine's phase as the flavour's steps: Space covers the checks and
  /// the existing-installs list, Install covers Ready to install and the
  /// copy, Finish the restart and Done.
  private var flowStep: InstallerFlowStep? {
    switch session.phase {
    case .inspecting, .welcome, .partitions, .existingInstallRefused, .preparingPlan,
      .planPrepared:
      .space
    case .planReview: isReview ? .review : .space
    case .awaitingInstall: .review
    case .installing: .install
    case .awaitingRecovery: .restart
    case .done: .done
    case .unsupported, .failed: nil
    }
  }

  private func partitionOption(in layout: DiskLayoutDisplay) -> DiskLayoutDisplay.Option? {
    layout.options.first { $0.id == selectedPartitionOption } ?? layout.preselectedOption
  }

  private var targetName: String {
    selection.distribution.descriptor?.shortTitle ?? selection.distribution.title
  }

  private var pageTitle: String? {
    switch session.phase {
    case .partitions:
      return "Where should \(targetName) go?"
    case .planReview(let plan, _):
      if plan.updatesBootLoader {
        return PlainLanguage.bootLoaderUpdateReviewTitle
      }
      if plan.preservesStage1 {
        return "Review the reset"
      }
      if isReview || !Self.usesSpaceScreen(plan) {
        return flavour.id == .omarchy ? OmarchyStrings.current.summaryPrompt : "Ready to install"
      }
      return "How much space for \(targetName)?"
    case .awaitingInstall(let plan, _, _):
      if plan.updatesBootLoader {
        return PlainLanguage.bootLoaderUpdateReviewTitle
      }
      if plan.preservesStage1 {
        return "Review the reset"
      }
      return flavour.id == .omarchy ? OmarchyStrings.current.summaryPrompt : "Ready to install"
    default:
      return nil
    }
  }

  /// One id per screen, so a change of screen animates and a change inside
  /// one doesn't.
  private var pageKey: String {
    switch session.phase {
    case .planReview: isReview ? "review" : "space"
    case .awaitingInstall: "review"
    default: String(describing: flowStep) + String(describing: pageContentAlignment)
    }
  }

  /// Every fresh installation gets the Space screen (interactive for a resize,
  /// read-only for a fixed free-space extent); a reset or a boot loader update
  /// has nothing to size and goes straight to the review.
  static func usesSpaceScreen(_ plan: PlanDisplay) -> Bool {
    !plan.preservesStage1 && !plan.updatesBootLoader
  }

  /// Ready to install is on screen.
  private var isReview: Bool {
    switch session.phase {
    case .planReview(let plan, _): showsReview || !Self.usesSpaceScreen(plan)
    case .awaitingInstall: true
    default: false
    }
  }

  /// The Space screen (the bar and presets) is on screen.
  private var isSpace: Bool {
    if case .planReview(let plan, _) = session.phase {
      return !showsReview && Self.usesSpaceScreen(plan)
    }
    return false
  }

  private var isPartitions: Bool {
    if case .partitions = session.phase { true } else { false }
  }

  private var isInstalling: Bool {
    if case .installing = session.phase { true } else { false }
  }

  /// Label for the back-to-first-screen button: never names a distribution
  /// chooser in a single-target flavour (Omarchy).
  private var returnToStartLabel: String {
    flavour.allowsDistributionPicker ? PlainLanguage.chooseSystem : OmarchyStrings.current.back
  }

  /// Buttons end at the column's right edge; the install screen's warning
  /// reads from its left.
  private var footerAlignment: Alignment {
    if case .installing = session.phase { .leading } else { .trailing }
  }

  /// Short pages sit in the middle of the window as one group, so no empty
  /// band opens between their few lines and their buttons. Pages with a
  /// form, a disk layout or a list of steps read from the top.
  private var pageContentAlignment: Alignment {
    Self.contentAlignment(for: session.phase)
  }

  static func contentAlignment(for phase: InstallerSessionPhase) -> Alignment {
    switch phase {
    case .inspecting, .welcome, .preparingPlan, .planPrepared, .installing, .unsupported,
      .existingInstallRefused, .done, .failed:
      .center
    default: .top
    }
  }

  /// A short page draws its buttons right under its text, as an alert or an
  /// empty state does, instead of in the footer at the bottom of the window.
  private var showsActionsInline: Bool {
    Self.showsActionsInline(for: session.phase)
  }

  /// A flavour without Ready to install states Developer mode's startup
  /// policy on its Space screen instead.
  static func showsStartupSecurityLine(hasReview: Bool, developerMode: Bool) -> Bool {
    developerMode && !hasReview
  }

  static func showsActionsInline(for phase: InstallerSessionPhase) -> Bool {
    switch phase {
    case .welcome, .unsupported, .existingInstallRefused, .done, .failed: true
    default: false
    }
  }

  /// The page's buttons, centred under a short page's text.
  private var inlineActions: some View {
    HStack(spacing: Space.l) { actions }.frame(maxWidth: .infinity)
  }

  // MARK: Header — this Mac in one line

  /// Inspects the Mac, then re-reads what each channel offers it.
  private func recheck() async {
    await session.inspect()
    await session.refreshChannelAvailability()
  }

  private var header: some View {
    // A Reset or boot loader update shows the installation's own channel.
    InstallerMasthead(
      distribution: selection.distribution, device: device,
      channel: session.existingInstallationChannel ?? channel,
      existingInstallation: session.existingInstallationChannel != nil)
  }

  // MARK: The middle of the page

  @ViewBuilder
  private var stage: some View {
    switch session.phase {
    case .inspecting:
      PreparationStatusPanel()

    case .unsupported(let failure):
      messagePanel(
        headline: failure.headline,
        detail: failure.plainDetail,
        remedy: failure.remedy,
        technical: failure.technicalDetail,
        isError: false
      )

    case .welcome:
      Text(PlainLanguage.checkSubheadline)
        .font(InstallerTheme.body)
        .foregroundStyle(InstallerTheme.secondaryText)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.top, Space.xs)
      inlineActions.padding(.top, Space.l)

    case .existingInstallRefused:
      existingInstallRefusedPanel()
      inlineActions.padding(.top, Space.l)

    case .partitions(_, let layout):
      PartitionsPanel(
        layout: layout,
        selectedOption: Binding(
          get: { partitionOption(in: layout)?.id }, set: { selectedPartitionOption = $0 }),
        enabled: session.canChoosePartitionAction,
        onErase: { erasingRow = $0 },
        onReset: { resettingRow = $0 },
        onUpdateBootLoader: { row in Task { await session.updateBootLoader(row.id) } },
        onOpenStartupDisk: { _ = session.openStartupDisk() })

    case .preparingPlan(let update):
      DownloadPanel(update: update)

    case .planPrepared(_, let update):
      DownloadPanel(update: update)

    case .planReview(let plan, let acknowledged):
      if !Self.usesSpaceScreen(plan) {
        legacyReview(plan, acknowledged: acknowledged)
      } else if showsReview {
        readyToInstall(plan, acknowledged: acknowledged)
      } else {
        SpaceSplitCard(
          plan: plan, targetName: targetName,
          planRevision: session.planRevision,
          pendingAllocationBytes: session.draftAllocationBytes,
          onSizeChosen: { bytes in
            session.setAcknowledged(false)
            Task { await session.replan(auroraBytes: bytes) }
          },
          onEditingChange: { session.setSizeEditing($0) }
        )
        .onAppear(perform: applyEncryptionDefault)
        if MacOSRemovalFeature.isEnabled {
          Picker(
            "Boot mode",
            selection: Binding(get: { session.bootMode }, set: { session.setBootMode($0) })
          ) {
            Text("Dual Boot").tag(BootMode.dualBoot)
            Text("Single Boot").tag(BootMode.singleBoot)
          }
          .pickerStyle(.segmented)
          .disabled(session.isBusy)
          if session.bootMode == .singleBoot {
            Text("macOS stays in place until you finish Recovery setup and choose Remove macOS.")
              .foregroundStyle(InstallerTheme.secondaryText)
          }
        }
        if let notice = session.allocationNotice {
          CautionCallout(text: notice)
        }
        if !flavour.has(.review), session.prefetchState != .verified {
          PrefetchStrip(
            state: session.prefetchState,
            onRetry: session.canRetryPrefetch ? { session.retryPrefetch() } : nil,
            onApproveMetered: session.canApproveMeteredPrefetch
              ? { session.approveMeteredPrefetch() } : nil
          )
        } else if let meteredWarning = PlainLanguage.prefetchMeteredWarning(
          for: session.prefetchState)
        {
          CautionCallout(text: meteredWarning)
        }
        // No Ready to install here: Space says what Developer mode allows.
        if Self.showsStartupSecurityLine(
          hasReview: flavour.has(.review), developerMode: developerModeTurnOff != nil)
        {
          DeveloperStartupSecurityLine()
        }
      }

    case .awaitingInstall(let plan, let helper, _) where Self.usesSpaceScreen(plan):
      // Approved: the same Ready to install, no longer editable.
      readyToInstall(plan, acknowledged: true, locked: true)
      if !helper.isReady {
        helperNote
      }

    case .awaitingInstall(let plan, let helper, _):
      DiskSplitPanel(plan: plan, editable: false, onSizeChosen: { _ in })
      PrefetchStrip(
        state: session.prefetchState,
        onRetry: session.canRetryPrefetch ? { session.retryPrefetch() } : nil,
        onApproveMetered: session.canApproveMeteredPrefetch
          ? { session.approveMeteredPrefetch() } : nil
      )
      if plan.updatesBootLoader {
        EmptyView()
      } else if session.allowsEncryption {
        InstallerCard(padding: 0) {
          VStack(alignment: .leading, spacing: Space.xs) {
            OptionToggleRow(
              title: "Encrypt \(targetName)",
              isOn: .constant(session.encryptLinuxDisk)
            )
            .disabled(true)
            Text(
              PlainLanguage.encryptLinuxDiskPassword + " "
                + PlainLanguage.encryptLinuxDiskRecoveryKey
            )
            .font(InstallerTheme.caption)
            .foregroundStyle(flavour.palette.secondaryText.color)
            .fixedSize(horizontal: false, vertical: true)
          }
          .padding(.horizontal, Space.l)
          .padding(.vertical, Space.m)
        }
      } else if selection.distribution.supportsDesktop {
        CautionCallout(text: "The Aurora disk won’t be encrypted.")
      }
      if !helper.isReady {
        helperNote
      }

    case .installing(let progress):
      InstallPanel(progress: progress, targetName: targetName)

    case .awaitingRecovery(let handoff):
      recoveryPanel(handoff)

    case .done:
      // Drawn by InstallerDoneView instead of this page.
      EmptyView()

    case .failed(let failure):
      messagePanel(
        headline: failure.headline,
        detail: failure.plainDetail,
        remedy: failure.remedy,
        technical: failure.technicalDetail,
        isError: true,
        retryAvailable: failure.retryRecoveryAvailable
      )
    }
  }

  // MARK: The one row of buttons

  @ViewBuilder
  private var actions: some View {
    switch session.phase {
    case .inspecting, .planPrepared:
      EmptyView()

    case .preparingPlan:
      Button("Cancel", action: session.cancelPlanPreparation)
        .auroraSecondaryButton()
        .disabled(!session.canCancelPlanPreparation)

    case .unsupported(let failure):
      // A refusal is never a dead end: the person can always go back.
      // Check again shows only where it can help.
      if let onChooseSystem {
        Button(returnToStartLabel, action: onChooseSystem)
          .auroraSecondaryButton()
          .keyboardShortcut(.cancelAction)
          .disabled(session.isBusy)
      }
      if onChooseSystem == nil || PlainLanguage.checkAgainCanHelp(failure) {
        Button(PlainLanguage.checkAgain) { Task { await recheck() } }
          .auroraSecondaryButton()
          .disabled(session.isBusy)
      }

    case .welcome:
      Button(PlainLanguage.checkContinue) { Task { await session.continueToPlan() } }
        .auroraPrimaryButton()
        .disabled(session.isBusy)
        .keyboardShortcut(.defaultAction)

    case .existingInstallRefused(let host):
      // The erase sits first, away from the default button, and never takes Return.
      Button("Erase Linux…", role: .destructive, action: onRemoveLinux)
        .auroraDangerButton()
        .disabled(session.isBusy)
      if let onChooseSystem {
        Button(returnToStartLabel, action: onChooseSystem)
          .auroraSecondaryButton()
          .keyboardShortcut(.cancelAction)
          .disabled(session.isBusy)
      }
      if host.existingInstalls.count == 1, !host.existingInstalls[0].partial {
        // Reset opens a plan to review; nothing changes until it is approved.
        Button("Reset Linux…") {
          Task { await session.reinstallPreservingStage1() }
        }
        .auroraPrimaryButton()
        .disabled(!session.canPreparePreservedReinstall)
        .keyboardShortcut(.defaultAction)
      }

    case .partitions(_, let layout):
      if let onChooseSystem {
        Button(returnToStartLabel, action: onChooseSystem)
          .auroraSecondaryButton()
          .keyboardShortcut(.cancelAction)
          .disabled(session.isBusy)
      }
      Button(PlainLanguage.checkContinue) {
        guard let option = partitionOption(in: layout) else { return }
        Task { await session.install(into: option.target) }
      }
      .auroraPrimaryButton()
      .disabled(
        !session.canChoosePartitionAction || partitionOption(in: layout) == nil
      )
      .keyboardShortcut(.defaultAction)

    case .planReview(let plan, _) where Self.usesSpaceScreen(plan) && !showsReview:
      if session.canCancelPlanPreparation {
        Button("Stop checking", action: session.cancelPlanPreparation)
          .auroraSecondaryButton()
          .keyboardShortcut(.cancelAction)
      } else if session.canReturnToPartitions {
        Button(OmarchyStrings.current.back, action: session.returnToPartitions)
          .auroraSecondaryButton()
          .keyboardShortcut(.cancelAction)
      } else if let onChooseSystem {
        Button(OmarchyStrings.current.back, action: onChooseSystem)
          .auroraSecondaryButton()
          .keyboardShortcut(.cancelAction)
      }
      Button("Continue") {
        Task { await continueFromSpace() }
      }
      .auroraPrimaryButton()
      .disabled(session.isBusy || session.isEditingSize)
      .keyboardShortcut(.defaultAction)

    case .planReview(let plan, let acknowledged):
      if Self.usesSpaceScreen(plan) {
        Button(OmarchyStrings.current.changeIt) { showsReview = false }
          .auroraSecondaryButton()
          .keyboardShortcut(.cancelAction)
      } else if session.canReturnToPartitions {
        Button(OmarchyStrings.current.back, action: session.returnToPartitions)
          .auroraSecondaryButton()
          .keyboardShortcut(.cancelAction)
      }
      if session.canCancelPlanPreparation {
        Button("Stop checking", action: session.cancelPlanPreparation).auroraSecondaryButton()
      } else if session.planNeedsCheck {
        Button(plan.preservesStage1 ? "Check again" : "Check size") {
          Task { await session.checkDraftAllocation() }
        }
        .auroraSecondaryButton()
        .disabled(session.isEditingSize)
      }
      Button(planAction(plan)) {
        // Approve the exact plan and go straight to the password. If the
        // helper is not ready the page stays here and says so. On Ready to
        // install, pressing Install is the acknowledgement (no backup gate).
        if Self.usesSpaceScreen(plan) { session.setAcknowledged(true) }
        session.approve()
        if session.canStartInstallation {
          session.presentInstallCredentials()
        }
      }
      .auroraPrimaryButton()
      .disabled(
        (!acknowledged && !Self.usesSpaceScreen(plan)) || session.isBusy
          || session.isEditingSize || session.planNeedsCheck
          || !session.canStartWithCurrentPrefetch(for: plan)
      )
      .keyboardShortcut(.defaultAction)

    case .awaitingInstall(let plan, _, _):
      if session.canReturnToPartitions {
        Button(OmarchyStrings.current.back, action: session.returnToPartitions)
          .auroraSecondaryButton()
          .keyboardShortcut(.cancelAction)
      }
      Button(planAction(plan)) {
        session.presentInstallCredentials()
      }
      .auroraPrimaryButton()
      .disabled(!session.canStartInstallation)
      .keyboardShortcut(.defaultAction)

    case .installing:
      Text(PlainLanguage.installWarning)
        .font(InstallerTheme.detail.weight(.medium))
        .foregroundStyle(InstallerTheme.secondaryText)

    case .awaitingRecovery:
      if !session.isSimulation {
        Button(PlainLanguage.recoveryShutDown) { showsShutdownConfirmation = true }
          .auroraPrimaryButton()
          .keyboardShortcut(.defaultAction)
      }

    case .done(let completion):
      if completion.nextAction == .verifyInstalledSystem {
        Button(flavour.id == .omarchy ? OmarchyStrings.current.finishReboot : "Restart") {
          session.restartInstalledSystem()
        }
        .auroraPrimaryButton()
        .keyboardShortcut(.defaultAction)
      } else {
        Button("Quit") { NSApplication.shared.terminate(nil) }
          .auroraPrimaryButton()
          .keyboardShortcut(.defaultAction)
      }

    case .failed(let failure):
      // Until the disk changes, the person can go back; after that, Start over
      // is the way back.
      if let onChooseSystem, !session.hasExecutionStarted {
        Button(returnToStartLabel, action: onChooseSystem)
          .auroraSecondaryButton()
          .keyboardShortcut(.cancelAction)
          .disabled(!session.canInspect)
      }
      if session.canInspect, onChooseSystem == nil || PlainLanguage.checkAgainCanHelp(failure) {
        Button(PlainLanguage.checkAgain) { Task { await recheck() } }
          .auroraSecondaryButton()
      }
      if session.canRemoveUnfinishedInstallation, failure.retryRecoveryAvailable {
        removeUnfinishedButton.auroraSecondaryButton()
      } else if session.canStartOver, !session.canRemoveUnfinishedInstallation {
        Button(PlainLanguage.startOver) { showsStartOverConfirmation = true }
          .auroraSecondaryButton()
      }
      if session.canRemoveUnfinishedInstallation, !failure.retryRecoveryAvailable {
        removeUnfinishedButton
          .auroraPrimaryButton()
          .keyboardShortcut(.defaultAction)
      } else if session.helperResumeAvailable {
        Button(PlainLanguage.startHelperToResumeAction) {
          session.presentResumeHelperCredentials()
        }
        .auroraPrimaryButton()
        .disabled(!session.canStartHelperToResume)
        .keyboardShortcut(.defaultAction)
      } else if failure.retryRecoveryAvailable {
        Button(PlainLanguage.retry) { showsRecoveryRetryConfirmation = true }
          .auroraPrimaryButton()
          .disabled(!session.canRetryRecoveryAuthorization)
          .keyboardShortcut(.defaultAction)
      } else if failure.replanAvailable {
        Button(PlainLanguage.replanAction) {
          Task { await session.replanAfterEngineRefusal() }
        }
        .auroraPrimaryButton()
        .disabled(session.isBusy)
        .keyboardShortcut(.defaultAction)
      } else if let url = failure.actionURL, let title = failure.actionTitle {
        Button(title) {
          if !session.isSimulation { NSWorkspace.shared.open(url) }
        }
        .disabled(session.isSimulation)
        .auroraPrimaryButton()
        .keyboardShortcut(.defaultAction)
      }
    }
  }

  // MARK: Review

  /// A reset's or boot loader update's review, as before.
  @ViewBuilder
  private func legacyReview(_ plan: PlanDisplay, acknowledged: Bool) -> some View {
    DiskSplitPanel(
      plan: plan,
      targetName: targetName,
      editable: plan.isResizable,
      pendingAllocationBytes: session.draftAllocationBytes,
      onSizeChosen: { bytes in
        session.setAcknowledged(false)
        Task { await session.replan(auroraBytes: bytes) }
      },
      onEditingChange: { session.setSizeEditing($0) }
    )
    .id(session.planRevision)
    PrefetchStrip(
      state: session.prefetchState,
      onRetry: session.canRetryPrefetch ? { session.retryPrefetch() } : nil,
      onApproveMetered: session.canApproveMeteredPrefetch
        ? { session.approveMeteredPrefetch() } : nil
    )
    if plan.updatesBootLoader {
      EmptyView()
    } else if session.allowsEncryption {
      InstallerCard(padding: 0) {
        VStack(alignment: .leading, spacing: Space.xs) {
          OptionToggleRow(
            title: "Encrypt \(targetName)",
            isOn: Binding(
              get: { session.encryptLinuxDisk },
              set: { session.setEncryptLinuxDisk($0) }
            )
          )
          .disabled(session.isBusy || session.isEditingSize)
          Text(
            PlainLanguage.encryptLinuxDiskPassword + " "
              + PlainLanguage.encryptLinuxDiskRecoveryKey
          )
          .font(InstallerTheme.caption)
          .foregroundStyle(flavour.palette.secondaryText.color)
          .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
      }
    } else if selection.distribution.supportsDesktop {
      CautionCallout(text: "The Aurora disk won’t be encrypted.")
    }
    if let notice = session.allocationNotice {
      CautionCallout(text: notice)
    }
    if let stubNote = plan.stubOverrideNote {
      CautionCallout(text: stubNote)
    }
    if ExperimentalMac.thisMac, !plan.preservesStage1 {
      experimentalNote
    }
    acknowledgement(acknowledged, plan: plan)
  }

  /// Ready to install. `locked`: the plan is approved and nothing on it
  /// changes any more.
  private func readyToInstall(_ plan: PlanDisplay, acknowledged: Bool, locked: Bool = false)
    -> some View
  {
    VStack(alignment: .leading, spacing: Space.m) {
      if let descriptor = selection.distribution.descriptor {
        ReadyToInstallView(
          plan: plan, target: descriptor, selection: selection,
          allocationBytes: session.draftAllocationBytes ?? plan.auroraBytes,
          encryption: session.allowsEncryption
            ? Binding(
              get: { session.encryptLinuxDisk }, set: { session.setEncryptLinuxDisk($0) })
            : nil,
          encryptionEnabled: !locked && !session.isBusy && !session.isEditingSize,
          developerMode: developerModeTurnOff != nil || plan.permitsHostProxy,
          onChangeSystem: locked || !flavour.allowsDistributionPicker ? nil : onChooseSystem,
          onChangeSpace: locked ? nil : { showsReview = false },
          installStats: session.installStatsPreview(for: plan).map { preview in
            InstallStatsChoice(
              isOn: Binding(
                get: { session.sharesInstallStats }, set: { session.setSharesInstallStats($0) }),
              enabled: !locked && !session.isBusy, preview: preview,
              system: plan.preservesStage1 ? nil : descriptor.shortTitle)
          }
        ) {
          EmptyView()
        }
      }
      PrefetchStrip(
        state: session.prefetchState,
        onRetry: session.canRetryPrefetch ? { session.retryPrefetch() } : nil,
        onApproveMetered: session.canApproveMeteredPrefetch
          ? { session.approveMeteredPrefetch() } : nil
      )
      if let notice = session.allocationNotice {
        CautionCallout(text: notice)
      }
      if let stubNote = plan.stubOverrideNote {
        CautionCallout(text: stubNote)
      }
      if ExperimentalMac.thisMac {
        experimentalNote
      }
    }
    .onAppear { if !locked { applyEncryptionDefault() } }
  }

  // MARK: Pieces

  private func messagePanel(
    headline: String, detail: String, remedy: String?, technical: String?, isError: Bool,
    retryAvailable: Bool = false
  ) -> some View {
    // Red marks the symbol only; the words stay in the text colours.
    InstallerMessage(
      symbol: isError ? "xmark.octagon.fill" : "exclamationmark.triangle.fill",
      tint: isError ? InstallerTheme.danger : InstallerTheme.caution,
      headline: headline,
      lines: PlainLanguage.messageLines(detail),
      remedy: remedy.map(PlainLanguage.messageLines) ?? []
    ) {
      if let technical {
        InstallerDetailsButton(title: "Details", text: technical)
      }
      if session.hasExecutionStarted && !retryAvailable && !session.helperResumeAvailable {
        CautionCallout(
          text: session.canRemoveUnfinishedInstallation
            ? PlainLanguage.unfinishedCanBeRemoved
            : session.canStartOver
              ? PlainLanguage.unfinishedCanStartOver
              : "You can’t restart this installation yet. Keep this Mac plugged in, and check Completed steps."
        )
        .multilineTextAlignment(.leading)
        InstallerDetailsButton(
          title: "Completed steps",
          text: ([headline, detail, technical ?? ""]
            + (session.journal.feed.isEmpty
              ? ["No disk step was confirmed as finished. Disk changes may have started."]
              : session.journal.feed.map(\.text)))
            .joined(separator: "\n"))
      }
      if let message = session.startOverMessage {
        CautionCallout(text: message).multilineTextAlignment(.leading)
      }
    } actions: {
      actions
    }
  }

  private func existingInstallRefusedPanel() -> some View {
    guard case .existingInstallRefused(let host) = session.phase else {
      return ExistingInstallationContent(partial: false)
    }
    return ExistingInstallationContent(
      partial: !host.existingInstalls.isEmpty && host.existingInstalls.allSatisfy(\.partial))
  }

  /// Starts over and opens the Erase review for what this attempt left.
  private var removeUnfinishedButton: some View {
    Button(PlainLanguage.removeUnfinished) {
      Task {
        if let target = await session.removeUnfinishedInstallation() {
          onEraseInstallation(target)
        }
      }
    }
  }

  /// The review's primary button for this plan.
  private func planAction(_ plan: PlanDisplay) -> String {
    if plan.updatesBootLoader { return PlainLanguage.bootLoaderUpdateAction }
    if plan.preservesStage1 { return "Reset Linux" }
    return Self.usesSpaceScreen(plan)
      ? OmarchyStrings.current.installYes : PlainLanguage.planInstall
  }

  private func acknowledgement(_ acknowledged: Bool, plan: PlanDisplay) -> some View {
    let experimental =
      ExperimentalMac.thisMac && !plan.updatesBootLoader && !plan.preservesStage1
    return Toggle(
      isOn: Binding(get: { acknowledged }, set: { session.setAcknowledged($0) })
    ) {
      VStack(alignment: .leading, spacing: Space.xxs) {
        Text(
          plan.updatesBootLoader
            ? PlainLanguage.bootLoaderUpdateAcknowledgement
            : plan.preservesStage1
              ? PlainLanguage.planPreservedAcknowledgement
              : PlainLanguage.planAcknowledgement(
                resizesMacOS: plan.allocationSource != .freeExtent))
        if experimental {
          Text(PlainLanguage.planExperimentalAcknowledgement)
        }
      }
      .fixedSize(horizontal: false, vertical: true)
    }
    .toggleStyle(.checkbox)
    .controlSize(.regular)
    .font(InstallerTheme.body)
    .disabled(session.isBusy || session.isEditingSize || session.planNeedsCheck)
  }

  /// Experimental Mac notice styled identically to the Password needed card.
  private var experimentalNote: some View {
    InstallerNoticeCard(
      tone: .caution,
      systemImage: "exclamationmark.triangle.fill",
      title: PlainLanguage.experimentalTitle
    ) {
      let bodyText = PlainLanguage.experimentalNote.replacingOccurrences(
        of: " on \(PlainLanguage.experimentalIssuesLink).", with: "")
      VStack(alignment: .leading, spacing: Space.xs) {
        Text(bodyText)
        Link(
          "Report on \(PlainLanguage.experimentalIssuesLink) ↗",
          destination: PlainLanguage.experimentalIssuesURL
        )
        .font(InstallerTheme.caption.weight(.medium))
        .foregroundStyle(flavour.palette.link.color)
        .disabled(session.isSimulation)
      }
    }
  }

  private var helperNote: some View {
    HStack(spacing: Space.s) {
      Image(systemName: "lock.shield")
        .foregroundStyle(InstallerTheme.caution)
        .accessibilityHidden(true)
      Text(PlainLanguage.helperNotInstalled)
        .auroraHelpText()
      Spacer(minLength: 0)
    }
    .padding(.horizontal, Space.xs)
  }

  private func recoveryPanel(_ handoff: HandoffDisplay) -> some View {
    VStack(alignment: .leading, spacing: Space.s) {
      Text(handoff.headline)
        .font(InstallerTheme.heading)
        .padding(.bottom, Space.xs)
      if let warning = handoff.warning {
        CautionCallout(text: warning)
      }
      ForEach(handoff.steps) { step in
        RecoveryStepRow(step: step)
      }
      if let message = session.shutdownMessage {
        CautionCallout(text: message)
      }
    }
  }

  // MARK: Plumbing

  /// Waits for a confirmation the person already opened.
  private var installStatsQuestionBinding: Binding<Bool> {
    Binding(
      get: {
        !rendersExistingSession && session.installStatsQuestion != nil
          && !showsStartOverConfirmation && !showsRecoveryRetryConfirmation
      },
      set: { presented in
        if !presented { session.answerInstallStatsQuestion(shares: false) }
      }
    )
  }

  private var credentialSheetBinding: Binding<Bool> {
    Binding(
      get: { !rendersExistingSession && session.credentialSheet.context != nil },
      set: { presented in
        if !presented {
          session.dismissCredentials()
        }
      }
    )
  }

}

// MARK: - Prefetch strip and encryption

struct PrefetchStrip: View {
  let state: PayloadPrefetchState
  var onRetry: (() -> Void)?
  var onApproveMetered: (() -> Void)?
  @Environment(\.installerFlavour) private var flavour

  var body: some View {
    if showsStrip {
      VStack(alignment: .leading, spacing: Space.s) {
        VStack(alignment: .leading, spacing: Space.s) {
          HStack {
            Text(PlainLanguage.prefetchTitle(for: state))
              .font(InstallerTheme.heading)
              .foregroundStyle(flavour.palette.text.color)
            Spacer(minLength: 8)
            if let accessory {
              Text(accessory)
                .font(InstallerTheme.detail)
                .monospacedDigit()
                .foregroundStyle(flavour.palette.secondaryText.color)
            }
          }
          if case .failed(let reason) = state {
            Text(reason)
              .auroraHelpText()
              .textSelection(.enabled)
            if let onRetry {
              Button(PlainLanguage.prefetchRetry, action: onRetry)
                .auroraSecondaryButton(size: .regular)
            }
          } else if case .awaitingMeteredConfirmation = state {
            if let meteredWarning = PlainLanguage.prefetchMeteredWarning(for: state) {
              CautionCallout(text: meteredWarning)
            }
            if let onApproveMetered {
              Button(PlainLanguage.prefetchDownloadNow, action: onApproveMetered)
                .auroraSecondaryButton(size: .regular)
            }
          } else {
            ProgressTrack(fraction: fraction)
            if let meteredWarning = PlainLanguage.prefetchMeteredWarning(for: state) {
              CautionCallout(text: meteredWarning)
            }
          }
        }
      }
      .padding(.vertical, Space.s)
      .accessibilityElement(children: .contain)
    }
  }

  private var showsStrip: Bool {
    switch state {
    case .verified, .idle: false
    default: true
    }
  }

  private var fraction: Double? {
    switch state {
    case .downloading(let completed, let total, _), .paused(let completed, let total):
      total > 0 ? Double(completed) / Double(total) : nil
    case .verifying:
      1
    default:
      nil
    }
  }

  private var accessory: String? {
    switch state {
    case .downloading(let completed, let total, _), .paused(let completed, let total):
      total > 0 && completed < total
        ? PlainLanguage.progressBytes(completed: completed, total: total) : nil
    default:
      nil
    }
  }
}

struct ExistingInstallationContent: View {
  var partial = false

  var body: some View {
    InstallerMessage(
      headline: partial
        ? PlainLanguage.partialInstallHeadline : PlainLanguage.existingInstallHeadline,
      lines: PlainLanguage.messageLines(
        partial
          ? PlainLanguage.partialInstallDetail
          : "Reset Linux in place and keep Stage 1. Or erase Linux and give its space back to macOS."
      )
    ) {
      EmptyView()
    } actions: {
      EmptyView()
    }
  }
}

// MARK: - The download bar

/// One bar for the OS package download; later stages (engine checks,
/// planning) keep the last position instead of resetting.
struct DownloadPanel: View {
  let update: AssetProgressUpdate
  @Environment(\.installerFlavour) private var flavour

  private var package: AssetProgressRow? { update.rows.first { $0.role == "payload" } }

  var body: some View {
    VStack(spacing: Space.xl) {
      VStack(spacing: Space.s) {
        Text("Preparing to install")
          .font(InstallerTheme.title)
          .foregroundStyle(flavour.palette.text.color)
          .accessibilityAddTraits(.isHeader)
        Text(title)
          .font(InstallerTheme.body)
          .foregroundStyle(flavour.palette.secondaryText.color)
      }
      VStack(spacing: Space.s) {
        ProgressTrack(fraction: fraction)
        HStack {
          if let package, update.stage == .downloading, package.totalBytes > 0 {
            Text(
              PlainLanguage.progressBytes(
                completed: package.bytesCompleted, total: package.totalBytes)
            )
            .monospacedDigit()
          }
          Spacer()
          if let fraction { Text("\(Int(fraction * 100))%").monospacedDigit() }
        }
        .font(InstallerTheme.detail)
        .foregroundStyle(flavour.palette.secondaryText.color)
      }
    }
    .frame(maxWidth: 420)
    .frame(maxWidth: .infinity)
  }

  private var title: String {
    update.stage == .downloading
      ? PlainLanguage.downloadingPackagesTitle : PlainLanguage.preparingStageTitle(update.stage)
  }

  private var fraction: Double? {
    guard update.stage == .downloading, let package, package.totalBytes > 0 else { return nil }
    return min(1, Double(package.bytesCompleted) / Double(package.totalBytes))
  }
}

// MARK: - The disk split

/// The disk bar with the draggable divider. Letting go on a new whole-GB
/// size re-plans; the chosen size stays on screen until the new plan lands.
struct DiskSplitPanel: View {
  let plan: PlanDisplay
  var targetName = "Aurora"
  let editable: Bool
  var pendingAllocationBytes: UInt64? = nil
  let onSizeChosen: (UInt64) -> Void
  var onEditingChange: (Bool) -> Void = { _ in }
  #if DEBUG
    var opensSizePromptForPreview = false
  #endif

  @State private var exploredAuroraGB: Double?
  @State private var sizeInput = DiskSizeInput()
  @State private var showsSizePrompt = false

  var body: some View {
    VStack(alignment: .leading, spacing: Space.l) {
      if !plan.updatesBootLoader && !plan.preservesStage1 {
        Text("Choose space for \(targetName)")
          .font(InstallerTheme.title)
      }
      if plan.updatesBootLoader {
        Text(PlainLanguage.bootLoaderUpdateReviewDetail)
          .font(InstallerTheme.body)
          .foregroundStyle(InstallerTheme.secondaryText)
          .fixedSize(horizontal: false, vertical: true)
      } else if plan.preservesStage1 {
        Text(
          "Kept: Stage 1, the startup name and icon, and partition sizes. Replaced: the EFI boot files, Linux Boot and Root. All Linux accounts and files are erased."
        )
        .font(InstallerTheme.body)
        .foregroundStyle(InstallerTheme.secondaryText)
      } else if [.freeExtent, .otherContainerResize].contains(plan.allocationSource) {
        // Where the space comes from, when it isn't the running macOS.
        Text(plan.targetDescription)
          .font(InstallerTheme.body)
          .foregroundStyle(InstallerTheme.secondaryText)
        // A free extent is fixed: the breakdown, with nothing to adjust.
        if let summary = plan.fixedExtentSummary {
          Text(summary)
            .font(InstallerTheme.body)
            .foregroundStyle(InstallerTheme.secondaryText)
            .accessibilityIdentifier("plan-fixed-extent")
        }
      }
      InstallerCard {
        VStack(alignment: .leading, spacing: Space.l) {
          HStack(alignment: .top) {
            capacity(
              "macOS keeps", bytes: plan.macOSBytes(for: displayedAuroraBytes), highlighted: false)
            Spacer()
            capacity("\(targetName) gets", bytes: displayedAuroraBytes, highlighted: true)
          }
          DiskBar(
            macOSBytes: plan.macOSBytes(for: displayedAuroraBytes),
            auroraBytes: displayedAuroraBytes,
            unallocatedBytes: plan.unallocatedBytes(for: displayedAuroraBytes),
            otherAllocatedBytes: plan.otherAllocatedBytes(for: displayedAuroraBytes),
            macOSSpaceCaution: plan.macOSSpaceCaution(for: displayedAuroraBytes),
            onAdjustAuroraFraction: editable ? { adjust($0) } : nil,
            onCommitAuroraFraction: editable ? { commit($0) } : nil,
            isFrozen: sizeInput.isEditing
          )
          .transaction { $0.animation = nil }
        }
      }
      ForEach(plan.spaceCautions(for: displayedAuroraBytes), id: \.self) { caution in
        CautionCallout(text: caution)
      }
    }
    .sheet(
      isPresented: $showsSizePrompt,
      onDismiss: {
        if sizeInput.isEditing { cancelSize() }
      }
    ) {
      DiskSizePrompt(
        input: $sizeInput, minimumBytes: plan.minimumBytes, maximumBytes: plan.maximumBytes,
        onApply: applySize, onCancel: cancelSize)
    }
    .onChange(of: plan.auroraBytes) { _, _ in exploredAuroraGB = nil }
    .onAppear {
      #if DEBUG
        if opensSizePromptForPreview { beginSizeEdit() }
      #endif
    }
  }

  private func capacity(_ title: String, bytes: UInt64, highlighted: Bool) -> some View {
    VStack(alignment: highlighted ? .trailing : .leading, spacing: Space.xxs) {
      SectionLabel(text: title)
      HStack(alignment: .center, spacing: Space.s) {
        if highlighted && editable {
          Button(action: beginSizeEdit) {
            Image(systemName: "pencil").font(.system(size: 18, weight: .medium))
              .frame(width: 28, height: 28)
          }
          .buttonStyle(.plain).foregroundStyle(.secondary)
          .accessibilityLabel("Change \(targetName) size")
          .help("Change \(targetName) size")
        }
        Text(PlainLanguage.bytes(bytes))
          .font(.system(.largeTitle, design: .rounded).weight(.bold))
          .monospacedDigit().foregroundStyle(
            highlighted ? InstallerTheme.accent : InstallerTheme.text)
      }
    }
  }

  private var displayedAuroraBytes: UInt64 {
    guard let exploredAuroraGB else { return pendingAllocationBytes ?? plan.auroraBytes }
    return UInt64(exploredAuroraGB * 1_000_000_000)
  }

  private func beginSizeEdit() {
    guard editable else { return }
    sizeInput.begin(
      bytes: displayedAuroraBytes, minimum: plan.minimumBytes, maximum: plan.maximumBytes)
    onEditingChange(true)
    showsSizePrompt = true
  }

  private func applySize() {
    guard let chosen = sizeInput.apply() else { return }
    showsSizePrompt = false
    onEditingChange(false)
    if chosen != plan.auroraBytes || pendingAllocationBytes != nil { onSizeChosen(chosen) }
  }

  private func cancelSize() {
    sizeInput.cancel()
    showsSizePrompt = false
    onEditingChange(false)
  }

  private func adjust(_ fraction: Double) {
    onEditingChange(true)
    let requested = Double(plan.diskTotalBytes) * min(1, max(0, fraction))
    let chosen = min(Double(plan.maximumBytes), max(Double(plan.minimumBytes), requested))
    exploredAuroraGB = chosen / 1_000_000_000
  }

  private func commit(_ fraction: Double) {
    adjust(fraction)
    onEditingChange(false)
    let rounded = (Double(displayedAuroraBytes) / 1_000_000_000).rounded() * 1_000_000_000
    let chosen = min(plan.maximumBytes, max(plan.minimumBytes, UInt64(rounded)))
    if chosen != plan.auroraBytes || pendingAllocationBytes != nil {
      onSizeChosen(chosen)
    } else {
      exploredAuroraGB = nil
    }
  }
}

struct DiskSizePrompt: View {
  @Binding var input: DiskSizeInput
  var targetName = "Aurora"
  let minimumBytes: UInt64
  let maximumBytes: UInt64
  let onApply: () -> Void
  let onCancel: () -> Void
  @FocusState private var focused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: Space.l) {
      Text("Space for \(targetName)").font(InstallerTheme.sheetTitle)
      HStack(spacing: Space.s) {
        TextField("Size", text: $input.text)
          .textFieldStyle(.roundedBorder).font(InstallerTheme.control)
          .frame(width: 110).focused($focused).autocorrectionDisabled()
          .accessibilityLabel("\(targetName) size in gigabytes")
          .onSubmit { if input.requestedBytes != nil { onApply() } }
        Text("GB").font(InstallerTheme.body).foregroundStyle(.secondary)
      }
      Text(
        input.validationMessage
          ?? "Between \(PlainLanguage.bytes(minimumBytes)) and \(PlainLanguage.bytes(maximumBytes))"
      )
      .font(InstallerTheme.detail)
      .foregroundStyle(
        input.validationMessage == nil ? InstallerTheme.secondaryText : InstallerTheme.danger
      )
      .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: Space.m) {
        Spacer()
        Button("Cancel", action: onCancel).auroraSecondaryButton(size: .large).keyboardShortcut(
          .cancelAction)
        Button("Set size", action: onApply).auroraPrimaryButton(size: .large)
          .disabled(input.requestedBytes == nil).keyboardShortcut(.defaultAction)
      }
    }
    .padding(Space.xl).frame(width: 330)
    .foregroundStyle(InstallerTheme.text).background(InstallerTheme.window)
    .task { focused = true }
  }
}

// MARK: - The install bar

/// Stage count and verified activity describe progress without inventing a
/// percentage for operations whose duration is unknown.
/// Installing (mockups Progress and OmarchyInstalling): the flavour's
/// picture, "Installing <system>", a bar for the steps done, and the steps.
/// Named after the selected system in every flavour, never "Aurora".
struct InstallPanel: View {
  let progress: InstallProgressDisplay
  var targetName = "Linux"
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    if flavour.id == .omarchy {
      OmarchyInstallingView(progress: progress, targetName: targetName)
    } else {
      auroraBody
    }
  }

  private var auroraBody: some View {
    VStack(spacing: Space.xl) {
      VStack(spacing: Space.xs) {
        Text("Installing \(targetName)")
          .font(InstallerTheme.title)
          .foregroundStyle(flavour.palette.text.color)
          .accessibilityAddTraits(.isHeader)
        Text(Self.phaseLine(progress.phaseTitle))
          .font(InstallerTheme.body)
          .foregroundStyle(flavour.palette.secondaryText.color)
          .multilineTextAlignment(.center)
      }

      VStack(alignment: .leading, spacing: Space.xl) {
        VStack(alignment: .leading, spacing: Space.s) {
          bar
          HStack {
            let percent = Int((fraction * 100).rounded())
            Text("\(percent)% · \(stepCount)")
              .accessibilityLabel("\(percent) percent, \(stepCount)")
            Spacer(minLength: Space.m)
            TimelineView(.periodic(from: progress.startedAt, by: 1)) { context in
              Text("\(elapsed(at: context.date)) elapsed")
                .accessibilityAddTraits(.updatesFrequently)
            }
          }
          .monospacedDigit()
          .font(InstallerTheme.caption)
          .foregroundStyle(flavour.palette.secondaryText.color)
        }
        .padding(.horizontal, Space.l)

        InstallerCard(padding: 0) {
          VStack(spacing: 0) {
            ForEach(Array(progress.stepLabels.enumerated()), id: \.offset) { index, label in
              if index > 0 {
                Divider().padding(.leading, 44)
              }
              let isDone = done(index)
              let isActive = index == progress.stepIndex && !isDone
              HStack(alignment: .center, spacing: Space.m) {
                stepMark(index)
                  .frame(width: 18, height: 18)
                  .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.xxs) {
                  Text(Self.label(label, targetName: targetName, flavour: flavour.id))
                    .font(
                      InstallerTheme.detail.weight(isActive ? .semibold : .regular)
                    )
                    .foregroundStyle(
                      isActive || isDone
                        ? flavour.palette.text.color : flavour.palette.secondaryText.color
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)
                  if isActive, let detail = progress.statusDetail, !detail.isEmpty {
                    Text(detail)
                      .font(InstallerTheme.caption)
                      .foregroundStyle(flavour.palette.secondaryText.color)
                      .fixedSize(horizontal: false, vertical: true)
                  }
                }
                Spacer(minLength: 0)
              }
              .padding(.horizontal, Space.l)
              .padding(.vertical, 9)
              .accessibilityElement(children: .combine)
              .accessibilityValue(stepState(index))
            }
          }
        }

        TimelineView(.periodic(from: progress.startedAt, by: 1)) { context in
          if let note = progress.resizeNote(at: context.date) {
            Text(note)
              .auroraHelpText()
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        // The activity log is for when something is wrong.
        if progress.degraded {
          Text(PlainLanguage.installDegraded).auroraHelpText()
          InstallerDetailsButton(
            title: "Show activity",
            text: progress.feed.isEmpty
              ? "No activity yet." : progress.feed.map(\.text).joined(separator: "\n"))
        }
      }
      .frame(maxWidth: 480)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, Space.xs)
  }

  /// The engine's step names with the selected system's name, and the
  /// Omarchy flavour's own words for the boot step.
  nonisolated static func label(
    _ label: String, targetName: String, flavour: InstallerFlavour.Name
  ) -> String {
    if label == "Copying Aurora" { return "Copying \(targetName)" }
    if flavour == .omarchy, label == "Preparing first startup" {
      return "Setting up the Aurora boot layer"
    }
    return label
  }

  /// The engine's phase under the title; its old "Installing Aurora…"
  /// would repeat the title with the wrong name.
  nonisolated static func phaseLine(_ phaseTitle: String) -> String {
    phaseTitle == "Installing Aurora…" ? "Copying the system…" : phaseTitle
  }

  private var fraction: Double {
    let count = max(progress.stepLabels.count, 1)
    return Double(progress.stepFractions.filter { $0 >= 1 }.count) / Double(count)
  }

  private var bar: some View {
    GeometryReader { proxy in
      ZStack(alignment: .leading) {
        Capsule().fill(flavour.palette.raised.color)
        Capsule()
          .fill(
            LinearGradient(
              colors: flavour.palette.gradient.map(\.color), startPoint: .leading,
              endPoint: .trailing)
          )
          .frame(width: max(8, proxy.size.width * fraction))
      }
      .overlay {
        if contrast == .increased {
          Capsule().strokeBorder(flavour.palette.strongBorder.color, lineWidth: 1)
        }
      }
    }
    .frame(height: 8)
    .animation(reduceMotion ? nil : .easeOut(duration: InstallerMotion.standard), value: fraction)
    .accessibilityElement()
    .accessibilityLabel("Progress")
    .accessibilityValue("\(Int((fraction * 100).rounded())) percent")
    .accessibilityAddTraits(.updatesFrequently)
  }

  private var stepCount: String {
    let count = progress.stepLabels.count
    return "Step \(min(progress.stepIndex + 1, count)) of \(count)"
  }

  /// What VoiceOver says about a step, since the marks are only pictures.
  private func stepState(_ index: Int) -> String {
    if done(index) { return "Done" }
    return index == progress.stepIndex ? "In progress" : "Not started"
  }

  private func done(_ index: Int) -> Bool {
    progress.stepFractions.indices.contains(index) && progress.stepFractions[index] >= 1
  }

  /// Done (a check in the flavour's accent), under way, or still to come.
  @ViewBuilder private func stepMark(_ index: Int) -> some View {
    if done(index) {
      Image(systemName: "checkmark.circle.fill").imageScale(.large)
        .symbolRenderingMode(.palette)
        .foregroundStyle(flavour.palette.onAccent.color, flavour.palette.accent.color)
    } else if index == progress.stepIndex {
      NativeSpinner().controlSize(.small)
    } else {
      Image(systemName: "circle").imageScale(.large).foregroundStyle(.tertiary)
    }
  }

  private func elapsed(at date: Date) -> String {
    let seconds = max(0, Int(date.timeIntervalSince(progress.startedAt)))
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
  }
}

/// A flavour's off-screen encryption option: Command-<key> turns it over and
/// a toast confirms it. No key: the page as it is.
private struct HiddenEncryptionOption: ViewModifier {
  let key: Character?
  @Binding var isOn: Bool

  @ViewBuilder
  func body(content: Content) -> some View {
    if let key {
      content.omarchyEncryptionShortcut(isOn: $isOn, key: key)
    } else {
      content
    }
  }
}
