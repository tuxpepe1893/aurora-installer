import AppKit

/// The complete Recovery interface uses only AppKit. The model owns installation
/// work; this controller renders its state and keeps credentials in native fields.
final class InstallerView: NSViewController, NSTextFieldDelegate, NSMenuItemValidation {
  private let model: InstallerModel
  private let log = InstallerLog.shared
  private let titleLabel = NSTextField(labelWithString: "")
  private var backdrop: RecoveryBackdrop?
  private var stepBar: NSView?
  /// The content's top: under the page title, under the step bar (installing),
  /// or under the masthead (done).
  private var contentTopConstraints: (NSLayoutConstraint, NSLayoutConstraint, NSLayoutConstraint)?
  private let content = NSView()
  private let footer = NSView()
  private var renderedStage: Stage?
  /// Continue or Restore, Create Account, or Restart, with its spinner slot.
  private var primaryAction: RecoveryBusyAction?
  private var shiftHeld = false
  private var modifierMonitor: Any?
  private var debugButton: NSButton?
  private var proxyButton: NSButton?
  private var progressBar: RecoveryProgressBar?
  private var operationLabel: NSTextField?
  private var accountUsernameField: NSTextField?
  private var accountPasswordField: NSSecureTextField?
  private var accountConfirmationField: NSSecureTextField?
  private var accountHint: NSTextField?
  private var skipButton: NSButton?
  private var issueShowing = false
  private var issueRepair = false
  private var authorizationRepair = false
  private let sheets = SheetPresenter()
  private var authorizationField: NSSecureTextField?
  private var authorizationProceed: NSButton?
  private var authorizationSpinner: RecoveryBusyIndicator?
  /// Install was pressed while this Mac was still being checked again; the
  /// password waits in its field and installation starts once the check passes.
  private var authorizationSubmitPending = false
  /// The choice in the open startup security keys sheet.
  private var startupKeyButtons: [StartupKeyOwner: NSButton] = [:]
  /// Window → Installer Log; made the first time it is opened.
  private(set) var logWindow: InstallerLogWindowController?

  init(model: InstallerModel) {
    self.model = model
    super.init(nibName: nil, bundle: nil)
    model.onChange = { [weak self] in self?.refresh() }
    log.onChange = { [weak self] in self?.refresh() }
    sheets.onDismiss = { [weak self] in
      self?.authorizationField = nil
      self?.authorizationProceed = nil
      self?.authorizationSpinner = nil
      self?.authorizationSubmitPending = false
      self?.refresh()
    }
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

  deinit {
    model.onChange = nil
    log.onChange = nil
    if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
  }

  override func loadView() {
    let size = NSSize(width: AuroraDesign.Size.windowWidth, height: AuroraDesign.Size.windowHeight)
    let root = RecoveryBackdrop(frame: NSRect(origin: .zero, size: size))
    root.autoresizingMask = [.width, .height]
    view = root
    backdrop = root
    let margin = CGFloat(AuroraDesign.Space.margin)

    let masthead = RecoveryMasthead(
      flavour: RecoveryBranding.flavour, product: RecoveryBranding.productName,
      mark: RecoveryBranding.mark, channel: RecoveryBranding.channel,
      machine: RecoveryBranding.machine)
    root.addSubview(masthead)

    // Stage 2 is always the last of Stage 1's four steps.
    let steps = RecoveryStepBar(
      flavour: RecoveryBranding.flavour,
      current: AuroraDesign.Copy.steps(RecoveryBranding.flavour).count - 1)
    root.addSubview(steps)
    stepBar = steps

    titleLabel.font = AuroraTheme.title
    titleLabel.textColor = AuroraTheme.text
    titleLabel.alignment = .left
    titleLabel.lineBreakMode = .byWordWrapping
    titleLabel.maximumNumberOfLines = 0
    titleLabel.preferredMaxLayoutWidth = CGFloat(AuroraDesign.Size.textWidth + 120)
    titleLabel.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(titleLabel)

    content.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(content)

    footer.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(footer)

    // The done page drops the step bar and title; installing centres under the
    // step bar; welcome/account sit under the page title.
    let contentBelowTitle = content.topAnchor.constraint(
      equalTo: titleLabel.bottomAnchor, constant: CGFloat(AuroraDesign.Space.m))
    let contentBelowSteps = content.topAnchor.constraint(
      equalTo: steps.bottomAnchor, constant: CGFloat(AuroraDesign.Space.l))
    let contentBelowMasthead = content.topAnchor.constraint(
      equalTo: masthead.bottomAnchor, constant: CGFloat(AuroraDesign.Space.xl))
    contentTopConstraints = (contentBelowTitle, contentBelowSteps, contentBelowMasthead)
    NSLayoutConstraint.activate([
      masthead.topAnchor.constraint(
        equalTo: root.topAnchor, constant: CGFloat(AuroraDesign.Space.mastheadTop)),
      masthead.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: margin),
      masthead.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -margin),
      steps.topAnchor.constraint(
        equalTo: masthead.bottomAnchor, constant: CGFloat(AuroraDesign.Space.stepBarTop)),
      steps.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: margin),
      steps.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -margin),
      titleLabel.topAnchor.constraint(
        equalTo: steps.bottomAnchor, constant: CGFloat(AuroraDesign.Space.xxl)),
      titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: margin),
      titleLabel.trailingAnchor.constraint(
        lessThanOrEqualTo: root.trailingAnchor, constant: -margin),
      contentBelowTitle,
      content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: margin),
      content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -margin),
      content.bottomAnchor.constraint(
        equalTo: footer.topAnchor, constant: -CGFloat(AuroraDesign.Space.l)),
      footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: margin),
      footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -margin),
      footer.bottomAnchor.constraint(
        equalTo: root.bottomAnchor, constant: -CGFloat(AuroraDesign.Space.xxl)),
      footer.heightAnchor.constraint(equalToConstant: 48),
    ])
    modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) {
      [weak self] event in
      let held = event.modifierFlags.contains(.shift)
      if let self, self.shiftHeld != held {
        self.shiftHeld = held
        self.refresh()
      }
      return event
    }
    refresh()
  }

  private func refresh() {
    if !Thread.isMainThread {
      DispatchQueue.main.async { [weak self] in self?.refresh() }
      return
    }
    guard isViewLoaded else { return }
    if renderedStage != model.stage {
      renderedStage = model.stage
      buildStage()
    }
    titleLabel.attributedStringValue = AuroraStyle.text(
      stageTitle, AuroraDesign.Typography.pageTitle, color: AuroraTheme.text)
    if let action = RecoveryPrimaryAction.resolve(primaryInputs) { primaryAction?.apply(action) }
    progressBar?.fraction = model.progress
    operationLabel?.stringValue = model.currentOperation + "…"
    debugButton?.title = model.debugEnabled ? "Disable Debug" : "Enable Debug"
    proxyButton?.title = model.proxyEnabled ? "Disable Proxy" : "Enable Proxy"
    // The toggles start from the firmware's current flags, read after launch.
    debugButton?.isEnabled = !model.preparingTools && !model.removingMacOS
    proxyButton?.isEnabled = !model.preparingTools && !model.removingMacOS
    skipButton?.title = model.restartingWithoutAccount ? "Restarting…" : "Skip, Restart Now"
    skipButton?.isEnabled =
      !model.creatingAccount && !model.restartingWithoutAccount && !model.removingMacOS
      && !model.macOSRemovalIncomplete
    if let field = accountUsernameField {
      field.isEnabled =
        !model.accountAlreadyStarted && !model.creatingAccount && !model.restartingWithoutAccount
      if field.currentEditor() == nil && field.stringValue != model.accountUsername {
        field.stringValue = model.accountUsername
      }
    }
    let problem = model.accountFormProblem
    accountHint?.stringValue = problem ?? ""
    accountHint?.isHidden = problem == nil
    accountPasswordField?.isEnabled = !model.creatingAccount && !model.restartingWithoutAccount
    accountConfirmationField?.isEnabled = !model.creatingAccount && !model.restartingWithoutAccount
    // The model drops typed passwords on Skip and failures; keep the native fields in step.
    for (field, value) in [
      (accountPasswordField, model.accountPassword),
      (accountConfirmationField, model.accountConfirmation),
    ] where value.isEmpty && field?.stringValue.isEmpty == false {
      field?.stringValue = ""
    }
    let holdingPassword = authorizationSubmitPending && model.checkingEnvironment
    authorizationSpinner?.show(holdingPassword ? .verifying : nil)
    authorizationProceed?.isEnabled = !holdingPassword
    authorizationField?.isEnabled = !holdingPassword
    if logWindow?.isShowing == true { logWindow?.reload() }
    if (model.environmentIssue != nil || model.failure != nil) && !issueShowing
      && sheets.active == nil
    {
      presentIssue()
    } else if let notice = model.previewNotice, sheets.active == nil {
      let done = RecoveryPrimaryButton(
        title: "Done", target: self, action: #selector(donePanelPressed))
      done.keyEquivalent = "\r"
      present(
        RecoverySheet(
          title: notice.title, message: notice.message,
          width: CGFloat(AuroraDesign.Size.sheetWidth), height: 210, body: NSView(),
          bodyHeight: 0, buttons: [done]))
    }
  }

  private var stageTitle: String {
    switch model.stage {
    case .welcome where updating: return "Update startup software"
    case .welcome: return model.recoveryInterface ? "Repair startup" : "Approve " + systemName
    case .installing where updating: return "Updating startup software"
    case .installing:
      return model.recoveryInterface ? "Restoring startup software" : "Finishing up"
    case .account:
      return model.accountAlreadyStarted ? "Resume recovery setup" : "Create a recovery account"
    case .complete: return doneTitle
    }
  }

  /// A staged Stage 1 replaces Restore: setup's checks, then only enrollment.
  private var updating: Bool { model.stage1Update != nil }

  private var primaryInputs: RecoveryPrimaryAction.Inputs {
    RecoveryPrimaryAction.Inputs(
      stage: model.stage, recoveryInterface: model.recoveryInterface && !updating,
      updatingStage1: updating,
      checkingEnvironment: model.checkingEnvironment, preparingTools: model.preparingTools,
      creatingAccount: model.creatingAccount,
      restartingWithoutAccount: model.restartingWithoutAccount,
      restartingCompletedSetup: model.restartingCompletedSetup,
      removingMacOS: model.removingMacOS,
      removalIncomplete: model.macOSRemovalIncomplete,
      accountAlreadyStarted: model.accountAlreadyStarted,
      accountFormValid: model.canCreateAccount, offersAccount: offersAccount)
  }

  private func buildStage() {
    for child in content.subviews { child.removeFromSuperview() }
    for child in footer.subviews { child.removeFromSuperview() }
    primaryAction = nil
    debugButton = nil
    proxyButton = nil
    progressBar = nil
    operationLabel = nil
    accountUsernameField = nil
    accountPasswordField = nil
    accountConfirmationField = nil
    accountHint = nil
    skipButton = nil

    // The done and installing pages centre their own headings under the
    // masthead/step bar, matching Stage 1's InstallPanel and DoneView.
    let done = model.stage == .complete
    let installing = model.stage == .installing
    stepBar?.isHidden = done
    titleLabel.isHidden = done || installing
    backdrop?.celebrating = done
    backdrop?.pulseTransition()
    if let constraints = contentTopConstraints {
      // Deactivate before activating so no two top constraints hold at once.
      constraints.0.isActive = false
      constraints.1.isActive = false
      constraints.2.isActive = false
      if done {
        constraints.2.isActive = true
      } else if installing {
        constraints.1.isActive = true
      } else {
        constraints.0.isActive = true
      }
    }

    switch model.stage {
    case .welcome: buildWelcome()
    case .installing: buildInstalling()
    case .account: buildAccount()
    case .complete: buildComplete()
    }
    buildFooter()
  }

  /// What is being installed, as Stage 1 named it.
  private var systemName: String { RecoveryBranding.systemName }

  /// The finishing steps listed under the title.
  private var checklistItems: [String] {
    if updating {
      return ["Approved by your Mac", "Updating the startup software", "Restart"]
    }
    if model.recoveryInterface {
      return ["Restoring the startup software", "Restart"]
    }
    return [
      "Approved by your Mac", "Setting up " + systemName + " to start",
      "Restart into " + systemName,
    ]
  }

  private func checklist(current: Int, active: Bool) -> NSView {
    RecoveryChecklistCard(items: checklistItems, current: current, active: active)
  }

  private func buildWelcome() {
    let stack = column(spacing: CGFloat(AuroraDesign.Space.l))
    let detail =
      updating
      ? "This installs the startup software the installer prepared. Linux and its files stay as they are."
      : model.recoveryInterface
        ? "Use the saved recovery files to repair the startup software for “"
          + DestinationVolume.name + "”."
        : "The last step installs the startup software for “" + DestinationVolume.name
          + "”. Your Mac then asks for a password to allow the new system to start."
    stack.addArrangedSubview(lede(detail))
    let stepsCard = checklist(current: 0, active: false)
    stack.addArrangedSubview(stepsCard)
    stepsCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    // Setup puts its advanced key choice under the steps card.
    if !updating && !model.recoveryInterface {
      let keys = RecoveryTextButton(
        title: "Startup Security Keys…", target: self, action: #selector(startupKeysPressed))
      keys.identifier = NSUserInterfaceItemIdentifier("startupKeys")
      stack.addArrangedSubview(keys)
    }
    place(stack)
    clearInitialButtonFocus()
  }

  override func viewDidAppear() {
    super.viewDidAppear()
    clearInitialButtonFocus()
  }

  /// When the window opens, AppKit focuses the first control in the key-view
  /// loop, which on this page is Startup Security Keys…, so a secondary
  /// choice opened looking selected. Nothing is focused until the person
  /// presses Tab, which still reaches every button with its focus ring. Text
  /// fields keep the focus the account page gives them.
  private func clearInitialButtonFocus() {
    DispatchQueue.main.async { [weak self] in
      guard let window = self?.view.window, window.firstResponder is NSButton else { return }
      window.makeFirstResponder(nil)
    }
  }

  private func buildInstalling() {
    let stack = column(spacing: CGFloat(AuroraDesign.Space.l))
    stack.alignment = .centerX

    let heading = AuroraStyle.label(
      stageTitle, AuroraDesign.Typography.pageTitle, color: AuroraTheme.text, alignment: .center)
    stack.addArrangedSubview(heading)
    stack.setCustomSpacing(CGFloat(AuroraDesign.Space.xs), after: heading)

    let operation = AuroraStyle.label(
      (updating ? "Updating " : model.recoveryInterface ? "Restoring " : "Setting up ")
        + DestinationVolume.name + "…",
      AuroraDesign.Typography.body, color: AuroraTheme.secondaryText, alignment: .center)
    operation.maximumNumberOfLines = 1
    operation.lineBreakMode = .byTruncatingTail
    stack.addArrangedSubview(operation)
    operationLabel = operation
    stack.setCustomSpacing(CGFloat(AuroraDesign.Space.xl), after: operation)

    let barAndSteps = column(spacing: CGFloat(AuroraDesign.Space.xl))
    barAndSteps.alignment = .centerX
    let progress = RecoveryProgressBar()
    progress.setAccessibilityLabel("Progress")
    barAndSteps.addArrangedSubview(progress)
    progress.widthAnchor.constraint(equalToConstant: 448).isActive = true
    progressBar = progress

    let stepsCard = checklist(current: model.recoveryInterface && !updating ? 0 : 1, active: true)
    barAndSteps.addArrangedSubview(stepsCard)
    stepsCard.widthAnchor.constraint(equalTo: barAndSteps.widthAnchor).isActive = true

    stack.addArrangedSubview(barAndSteps)
    barAndSteps.widthAnchor.constraint(equalToConstant: 480).isActive = true

    content.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
      stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
      stack.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor),
    ])
  }

  private func buildAccount() {
    let stack = column(spacing: CGFloat(AuroraDesign.Space.l))
    let message =
      model.accountAlreadyStarted
      ? "Verify your recovery account’s password to resume authorization. Your Linux login is separate."
      : "Create a separate recovery account for your Linux volume. Next, authorize it as a volume owner to manage Linux boot settings independently of your macOS account. Your Linux login is separate."
    let intro = lede(message)
    stack.addArrangedSubview(intro)
    stack.setCustomSpacing(CGFloat(AuroraDesign.Space.xl), after: intro)

    let username = NSTextField()
    username.stringValue = model.accountUsername
    username.placeholderString = "aurora-owner"
    username.delegate = self
    username.identifier = NSUserInterfaceItemIdentifier("accountUsername")
    stack.addArrangedSubview(fieldRow("Username", field: username))
    accountUsernameField = username

    let password = NSSecureTextField()
    password.placeholderString = "Password"
    password.delegate = self
    password.identifier = NSUserInterfaceItemIdentifier("accountPassword")
    stack.addArrangedSubview(fieldRow("Password", field: password))
    accountPasswordField = password

    let confirmation = NSSecureTextField()
    confirmation.placeholderString = "Retype password"
    confirmation.delegate = self
    confirmation.identifier = NSUserInterfaceItemIdentifier("accountConfirmation")
    stack.addArrangedSubview(fieldRow("Retype password", field: confirmation))
    accountConfirmationField = confirmation

    // Explains a disabled Create Account. It is last in a top-anchored
    // stack, so showing it moves nothing above it.
    let hint = AuroraStyle.label(
      "", AuroraDesign.Typography.detail, color: AuroraTheme.danger,
      width: AuroraDesign.Size.fieldWidth)
    hint.isHidden = true
    stack.addArrangedSubview(hint)
    accountHint = hint
    place(stack)
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.view.window?.makeFirstResponder(
        self.model.accountAlreadyStarted ? self.accountPasswordField : self.accountUsernameField)
    }
  }

  private var doneTitle: String {
    if model.accountNeedsAuthorization { return "Authorize recovery account" }
    if updating { return "Update complete" }
    return model.recoveryInterface ? "Recovery complete" : "You’re all set."
  }

  private func buildComplete() {
    let stack = column(spacing: CGFloat(AuroraDesign.Space.l))
    stack.alignment = .centerX

    let side = AuroraDesign.Size.doneMark
    let brand = RecoveryMark.view(
      RecoveryBranding.mark, monogram: RecoveryMark.monogram(RecoveryBranding.productName),
      side: side, label: RecoveryBranding.productName)
    var marks: [NSView] = [brand]
    // Aurora installs many systems: the mockup joins both marks. Omarchy's
    // mark already is the system.
    if RecoveryBranding.flavour == .aurora {
      let joiner = AuroraStyle.label("+", AuroraDesign.Typography.joiner, color: AuroraTheme.joiner)
      joiner.setAccessibilityElement(false)
      marks.append(joiner)
      let isDark = AuroraStyle.isDark(view.effectiveAppearance)
      marks.append(
        RecoveryMark.view(
          RecoveryBranding.distributionMark(dark: isDark),
          monogram: RecoveryMark.monogram(systemName), side: side, label: systemName))
    }
    let markRow = NSStackView(views: marks)
    markRow.orientation = .horizontal
    markRow.alignment = .centerY
    markRow.spacing = CGFloat(AuroraDesign.Space.l + 2)
    stack.addArrangedSubview(markRow)

    let heading = AuroraStyle.label(
      doneTitle, AuroraDesign.Typography.doneTitle, color: AuroraTheme.text, alignment: .center)
    heading.setAccessibilityRole(.staticText)
    stack.addArrangedSubview(heading)
    stack.setCustomSpacing(CGFloat(AuroraDesign.Space.m), after: heading)

    let message: String
    if model.accountNeedsAuthorization {
      let finish = MacOSRemoval.finishAccountCommand(volumeName: DestinationVolume.name)
      message =
        systemName + " is ready for authorization. Select “" + DestinationVolume.name
        + "”, click “Restart…”, then “Authorize Users…”. Enter the credentials for your macOS account and the recovery account you just created. Startup Disk restarts the Mac immediately; after that restart, open this installation’s Recovery again and finish the recovery account in Aurora Installer. If the installer does not open, open Terminal in Recovery and run `\(finish)`."
    } else if updating || model.recoveryInterface {
      message =
        "The startup software for “" + DestinationVolume.name
        + "” is ready. Restart to begin using it."
    } else {
      message =
        systemName
        + " is ready. Restart to begin using it. To switch systems later, hold the power button at startup and pick one."
    }
    stack.addArrangedSubview(
      AuroraStyle.label(
        message, AuroraDesign.Typography.lede, color: AuroraTheme.ledeText, alignment: .center,
        width: AuroraDesign.Size.textWidth))
    content.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
      stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
      stack.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor),
    ])
  }

  private func buildFooter() {
    let row = NSStackView()
    row.orientation = .horizontal
    row.spacing = CGFloat(AuroraDesign.Space.m)
    row.alignment = .centerY
    row.translatesAutoresizingMaskIntoConstraints = false
    // Actions sit at the trailing edge, as in Stage 1, with the primary last;
    // the done page centres its one action. Each primary button keeps a
    // spinner slot to its left; a centred one mirrors it on its right.
    let centred = model.stage == .complete

    switch model.stage {
    case .welcome:
      let restoring = model.recoveryInterface && !updating
      if restoring {
        let debug = RecoverySecondaryButton(
          title: "Enable Debug", target: self, action: #selector(debugPressed))
        let proxy = RecoverySecondaryButton(
          title: "Enable Proxy", target: self, action: #selector(proxyPressed))
        row.addArrangedSubview(debug)
        row.addArrangedSubview(proxy)
        debugButton = debug
        proxyButton = proxy
      }
      let start = RecoveryPrimaryButton(
        title: updating ? "Update" : restoring ? "Restore" : "Continue",
        target: self, action: #selector(startPressed))
      let action = RecoveryBusyAction(button: start, balanced: false)
      row.addArrangedSubview(action)
      primaryAction = action
    case .installing: break
    case .account:
      let skip = RecoveryTextButton(
        title: "Skip, Restart Now", target: self, action: #selector(skipPressed))
      row.addArrangedSubview(skip)
      skipButton = skip
      let account = RecoveryPrimaryButton(
        title: "Create Account", target: self, action: #selector(accountPressed))
      let action = RecoveryBusyAction(button: account, balanced: false)
      row.addArrangedSubview(action)
      primaryAction = action
    case .complete:
      let restart = RecoveryPrimaryButton(
        title: "Restart", target: self, action: #selector(restartPressed))
      let action = RecoveryBusyAction(button: restart)
      row.addArrangedSubview(action)
      primaryAction = action
    }
    footer.addSubview(row)
    NSLayoutConstraint.activate([
      row.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
      centred
        ? row.centerXAnchor.constraint(equalTo: footer.centerXAnchor)
        : row.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
    ])
  }

  private func fieldRow(_ title: String, field: NSTextField) -> NSStackView {
    let row = column(spacing: CGFloat(AuroraDesign.Space.labelGap))
    let caption = AuroraStyle.label(
      title, AuroraDesign.Typography.fieldLabel, color: AuroraTheme.fieldLabel)
    caption.setAccessibilityElement(false)
    field.setAccessibilityLabel(title)
    row.addArrangedSubview(caption)
    row.addArrangedSubview(RecoveryFieldBox(field))
    return row
  }

  /// A top-to-bottom, leading-aligned column.
  private func column(spacing: CGFloat) -> NSStackView {
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = spacing
    stack.translatesAutoresizingMaskIntoConstraints = false
    return stack
  }

  /// The paragraph under a page title.
  private func lede(_ text: String) -> NSTextField {
    AuroraStyle.label(
      text, AuroraDesign.Typography.body, color: AuroraTheme.secondaryText,
      width: AuroraDesign.Size.textWidth)
  }

  private func label(
    _ text: String, size: CGFloat, alignment: NSTextAlignment = .center
  ) -> NSTextField {
    AuroraStyle.label(
      text, AuroraDesign.TextStyle(size: Double(size), weight: .regular),
      color: AuroraTheme.secondaryText, alignment: alignment)
  }

  /// Pins a page's column under the title, across the content width.
  private func place(_ stack: NSStackView) {
    content.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: content.topAnchor),
      stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
    ])
  }

  func controlTextDidChange(_ notification: Notification) {
    guard let field = notification.object as? NSTextField else { return }
    switch field.identifier?.rawValue {
    case "accountUsername": model.accountUsername = field.stringValue
    case "accountPassword": model.accountPassword = field.stringValue
    case "accountConfirmation": model.accountConfirmation = field.stringValue
    default: break
    }
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    // Tab and Shift-Tab step through the account fields in order.
    let fields = [accountUsernameField, accountPasswordField, accountConfirmationField]
      .compactMap { $0 }.filter(\.isEnabled)
    if selector == #selector(NSResponder.insertTab(_:))
      || selector == #selector(NSResponder.insertBacktab(_:)),
      let index = fields.firstIndex(where: { $0 === control })
    {
      let step = selector == #selector(NSResponder.insertTab(_:)) ? 1 : fields.count - 1
      view.window?.makeFirstResponder(fields[(index + step) % fields.count])
      return true
    }
    // Return moves to the next account field and creates the account from the last.
    guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
    if control === accountUsernameField {
      view.window?.makeFirstResponder(accountPasswordField)
    } else if control === accountPasswordField {
      view.window?.makeFirstResponder(accountConfirmationField)
    } else if control === accountConfirmationField {
      if model.canCreateAccount { accountPressed() }
    } else {
      return false
    }
    return true
  }

  @objc private func startPressed() {
    LaunchTrace.mark("ui.continue.pressed")
    if model.recoveryInterface && !updating {
      model.restore()
      return
    }
    guard model.environmentVerified else {
      model.checkEnrollmentEnvironment { [weak self] passed in
        guard passed else { return }
        LaunchTrace.mark("ui.continue.ready")
        self?.showAuthorization(repair: false)
      }
      return
    }
    // The launch check already verified this Mac and found its owner, so ask
    // for the password now and repeat the same check while it is typed.
    // Install waits for that check, and installation checks again before any
    // write.
    let owner = model.authorizationOwner
    let sourceOwner = model.authorizationUsesSourceOwner
    showAuthorization(repair: false)
    LaunchTrace.mark("ui.continue.ready")
    model.checkEnrollmentEnvironment { [weak self] passed in
      if passed {
        self?.authorizationRecheckPassed(owner: owner, sourceOwner: sourceOwner)
      } else {
        self?.authorizationRecheckFailed()
      }
    }
  }

  private var authorizationOpen: Bool { authorizationField != nil && !authorizationRepair }

  private func authorizationRecheckPassed(owner: RecoveryOwner?, sourceOwner: Bool) {
    guard authorizationOpen else { return }
    guard model.authorizationOwner == owner, model.authorizationUsesSourceOwner == sourceOwner
    else {
      // The prompt named someone else: ask again for the owner just found.
      LaunchTrace.mark("ui.authorization.ownerChanged")
      authorizationField?.stringValue = ""
      closePanel()
      showAuthorization(repair: false)
      return
    }
    if authorizationSubmitPending { submitAuthorization() }
  }

  private func authorizationRecheckFailed() {
    guard authorizationOpen else { return }
    // Closing the prompt lets the failure that stopped it be shown.
    authorizationField?.stringValue = ""
    closePanel()
  }

  @objc private func debugPressed() { model.toggleBootFlag("debug") }
  @objc private func proxyPressed() { model.toggleBootFlag("proxy") }
  @objc private func accountPressed() {
    model.createRecoveryAccount()
    accountPasswordField?.stringValue = ""
    accountConfirmationField?.stringValue = ""
  }
  @objc private func skipPressed() {
    model.skipRecoveryAccountAndRestart()
    accountPasswordField?.stringValue = ""
    accountConfirmationField?.stringValue = ""
  }
  @objc private func restartPressed() {
    if offersAccount {
      model.showRecoveryAccountSetup()
    } else {
      model.finishSetup()
    }
  }

  /// Holding Shift on the completion screen offers the optional recovery account.
  private var offersAccount: Bool {
    shiftHeld && model.canOpenRecoveryAccountSetup
  }

  @discardableResult private func present(_ panel: RecoverySheet, focus: NSView? = nil) -> Bool {
    guard sheets.present(panel, on: view.window) else { return false }
    if let focus { panel.makeFirstResponder(focus) }
    return true
  }

  private func closePanel() { sheets.close() }

  private func showAuthorization(repair: Bool) {
    guard view.window != nil else {
      LaunchTrace.mark("ui.authorization.noWindow")
      return
    }
    LaunchTrace.mark("ui.authorization.open")
    authorizationRepair = repair
    let owner =
      model.authorizationOwner?.username
      ?? (RecoveryActions.inRecovery ? "the volume owner" : NSUserName())
    var explanation = "Enter password for " + owner + "."
    if !repair && updating {
      explanation +=
        " Use the owner’s password to install the new startup software. The security of your macOS installations is unaffected."
    } else if !repair {
      explanation +=
        model.authorizationUsesSourceOwner
        ? " Use your existing macOS owner’s password to set up Aurora. Your macOS security settings are unaffected."
        : " Use your Aurora installation’s credentials to adjust its security settings. The security of your macOS installations is unaffected."
    }
    let field = NSSecureTextField()
    field.placeholderString = "Password"
    field.setAccessibilityLabel("Password")
    // As wide as the message above it: the sheet's margins, no more.
    let width = AuroraDesign.Size.sheetWidth
    let box = RecoveryFieldBox(field, width: width - (AuroraDesign.Space.xxl - 4) * 2)
    authorizationField = field
    let cancel = RecoverySecondaryButton(
      title: "Cancel", target: self, action: #selector(cancelPanelPressed))
    cancel.keyEquivalent = "\u{1b}"
    let proceed = RecoveryPrimaryButton(
      title: repair ? "Shut Down" : updating ? "Update" : "Install", target: self,
      action: #selector(authorizePanelPressed))
    proceed.keyEquivalent = "\r"
    authorizationProceed = proceed
    // Turns left of the buttons while Install waits for this Mac's check.
    let spinner = RecoveryBusyIndicator()
    authorizationSpinner = spinner
    let panel = RecoverySheet(
      title: repair
        ? "Authorize startup disk" : updating ? "Authorize update" : "Authorize installation",
      message: explanation, width: CGFloat(width), height: 240, body: box,
      bodyHeight: CGFloat(AuroraDesign.Size.fieldHeight),
      buttons: [cancel, proceed], accessory: spinner)
    present(panel, focus: field)
  }

  @objc private func authorizePanelPressed() {
    let credential = authorizationField?.stringValue ?? ""
    // An empty password keeps the sheet open. Refocus the field instead of
    // beeping: NSSound.beep() needs the Swift AppKit overlay, which older
    // Recovery lacks.
    guard !credential.isEmpty else {
      authorizationField?.window?.makeFirstResponder(authorizationField)
      return
    }
    if !authorizationRepair && model.checkingEnvironment {
      // This Mac is still being checked again: keep the password in its
      // field and install as soon as the check passes. End editing first so
      // disabling the field keeps what was typed.
      authorizationField?.window?.makeFirstResponder(nil)
      authorizationSubmitPending = true
      refresh()
      return
    }
    submitAuthorization()
  }

  private func submitAuthorization() {
    let credential = authorizationField?.stringValue ?? ""
    authorizationSubmitPending = false
    guard !credential.isEmpty else { return }
    authorizationField?.stringValue = ""
    closePanel()
    if authorizationRepair {
      model.repairRecoveryBoot(password: credential) { [weak self] in
        self?.showAuthorization(repair: true)
      }
    } else {
      model.password = credential
      model.startDemo()
    }
  }

  @objc private func cancelPanelPressed() {
    authorizationField?.stringValue = ""
    authorizationSubmitPending = false
    model.password.removeAll(keepingCapacity: false)
    closePanel()
  }

  /// Window → Installer Log: opens the log beside the installer, or closes it.
  @objc func toggleInstallerLog(_ sender: Any?) {
    if logWindow?.isShowing == true {
      logWindow?.close()
    } else {
      showInstallerLog()
    }
  }

  func showInstallerLog() {
    let controller = logWindow ?? InstallerLogWindowController(log: log)
    logWindow = controller
    controller.show()
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    guard item.action == #selector(toggleInstallerLog(_:)) else { return true }
    return RecoveryLogMenu.validate(item, showing: logWindow?.isShowing == true)
  }

  /// The advanced choice of who signs this Mac's startup software.
  @objc private func startupKeysPressed() {
    guard sheets.active == nil, model.stage == .welcome else { return }
    let choices: [(StartupKeyOwner, String, String)] = [
      (
        .aurora, "Aurora-managed (recommended)",
        "Aurora signs the startup software it ships. No signing key is kept on this Mac."
      ),
      (
        .owner, "My own key",
        "Setup makes a signing key that Linux keeps, and you sign startup software updates yourself. Aurora can’t ship signed updates for this Mac’s startup chain."
      ),
      (.both, "Both", "This Mac accepts startup software signed by Aurora or by your own key."),
    ]
    let body = column(spacing: CGFloat(AuroraDesign.Space.m))
    startupKeyButtons = [:]
    let ownKeys = model.canHoldOwnKeys
    let current = ownKeys ? model.startupKeys : .aurora
    for (owner, title, detail) in choices {
      let row = column(spacing: CGFloat(AuroraDesign.Space.xxs))
      let button = NSButton(
        radioButtonWithTitle: title, target: self, action: #selector(startupKeyChosen(_:)))
      button.font = AuroraTheme.control
      // Without startup software that holds a key block, only Aurora-managed works.
      let available = owner == .aurora || ownKeys
      button.isEnabled = available
      button.state = owner == current ? .on : .off
      button.identifier = NSUserInterfaceItemIdentifier("startupKeys." + owner.rawValue)
      row.addArrangedSubview(button)
      let explanation = label(
        available
          ? detail
          : detail
            + " This installation’s files have no startup software that can hold your own key.",
        size: 12, alignment: .left)
      explanation.preferredMaxLayoutWidth = 440
      explanation.widthAnchor.constraint(equalToConstant: 440).isActive = true
      row.addArrangedSubview(explanation)
      body.addArrangedSubview(row)
      startupKeyButtons[owner] = button
    }
    let cancel = RecoverySecondaryButton(
      title: "Cancel", target: self, action: #selector(startupKeysCancelled))
    cancel.keyEquivalent = "\u{1b}"
    let done = RecoveryPrimaryButton(
      title: "Done", target: self, action: #selector(startupKeysDone))
    done.keyEquivalent = "\r"
    body.layoutSubtreeIfNeeded()
    present(
      RecoverySheet(
        title: "Startup security keys",
        message:
          "Choose which keys this Mac’s startup software accepts. Signatures are checked and recorded; nothing is refused yet.",
        width: CGFloat(AuroraDesign.Size.wideSheetWidth), height: 400, body: body,
        bodyHeight: body.fittingSize.height,
        buttons: [cancel, done]))
  }

  @objc private func startupKeyChosen(_ sender: NSButton) {
    for button in startupKeyButtons.values { button.state = button === sender ? .on : .off }
  }

  @objc private func startupKeysDone() {
    if let chosen = startupKeyButtons.first(where: { $0.value.state == .on })?.key {
      model.startupKeys = chosen
    }
    startupKeyButtons = [:]
    closePanel()
  }

  @objc private func startupKeysCancelled() {
    startupKeyButtons = [:]
    closePanel()
  }

  @objc private func donePanelPressed() {
    model.previewNotice = nil
    closePanel()
  }

  private func presentIssue() {
    let issue = model.environmentIssue
    issueRepair = issue?.canRepairStartupSelection == true
    let primary = RecoveryPrimaryButton(
      title: issueRepair ? "Set Startup Disk and Shut Down" : "Show Log",
      target: self, action: #selector(issuePrimaryPressed))
    let cancel = RecoverySecondaryButton(
      title: issueRepair ? "Cancel" : "OK", target: self,
      action: #selector(issueCancelPressed))
    cancel.keyEquivalent = "\u{1b}"
    let panel = RecoverySheet(
      title: issue?.title ?? "Setup could not finish",
      message: issue?.message ?? model.failure ?? "",
      width: CGFloat(AuroraDesign.Size.wideSheetWidth), height: 270, body: NSView(),
      bodyHeight: 0, buttons: [cancel, primary], issue: true)
    // A sheet that could not be shown must not block every later failure.
    issueShowing = present(panel)
  }

  @objc private func issuePrimaryPressed() {
    let repair = issueRepair
    issueShowing = false
    model.environmentIssue = nil
    model.failure = nil
    closePanel()
    if repair {
      model.repairRecoveryBoot { [weak self] in self?.showAuthorization(repair: true) }
    } else {
      showInstallerLog()
    }
  }

  @objc private func issueCancelPressed() {
    issueShowing = false
    model.environmentIssue = nil
    model.failure = nil
    closePanel()
  }

}
