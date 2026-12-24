import AppKit

/// Utilities → Remove macOS…: the app's front for `aura remove-macos`. It
/// runs the same preparation and deletion; this only shows the plan, takes the
/// phrase and the owner's password, and reports the outcome. When the
/// installation has no owner of its own yet, it offers the account step.
@MainActor
final class MacOSRemovalFlow {
  private(set) var running = false
  private(set) var incomplete = false
  private(set) var stateGeneration: UInt64 = 0
  /// Notifies the installer model whenever removal starts, finishes, or stops
  /// in an incomplete state so Restart/Quit stay interlocked.
  var onStateChange: ((_ running: Bool, _ incomplete: Bool) -> Void)?
  /// Whether Create Recovery Account… can open right now, and opening it.
  var canOpenAccountSetup: () -> Bool = { false }
  var openAccountSetup: () -> Void = {}

  /// Applies the asynchronous launch-time interlock refresh ONLY if no removal
  /// has started or updated state since `generation` was captured (R5-05).
  func applyLaunchRefresh(_ incomplete: Bool, ifGenerationMatches generation: UInt64) {
    guard !running, stateGeneration == generation else { return }
    updateState(running: false, incomplete: incomplete)
  }

  private func updateState(running: Bool, incomplete: Bool) {
    self.running = running
    self.incomplete = incomplete
    self.stateGeneration &+= 1
    onStateChange?(running, incomplete)
  }

  func start() {
    guard !running else { return }
    guard MacOSRemoval.isEnabled else {
      InstallerLog.shared.append("Remove macOS refused: " + MacOSRemoval.disabledMessage)
      inform("Remove macOS is temporarily disabled", MacOSRemoval.disabledMessage)
      return
    }
    if RecoveryActions.isPreview {
      inform(
        "Remove macOS (preview)",
        "This preview doesn’t read or change disks. In Recovery, this checks that the recovery account owns this installation, shows exactly what would be deleted and kept, then asks for “\(MacOSRemoval.phrase)” and the account’s password."
      )
      return
    }
    updateState(running: true, incomplete: incomplete)
    InstallerLog.shared.append("Remove macOS: checking this Mac.")
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let prepared = Result { try RecoveryActions.prepareMacOSRemoval() }
      Task { @MainActor [weak self] in
        self?.review(prepared)
      }
    }
  }

  private func review(_ prepared: Result<RecoveryActions.MacOSRemovalPreparation, Error>) {
    switch prepared {
    case .failure(let gate as MacOSRemovalNeedsOwner):
      updateState(running: false, incomplete: false)
      InstallerLog.shared.append("Remove macOS: owner step first. " + gate.message)
      let alert = NSAlert()
      alert.alertStyle = .warning
      alert.messageText = "This installation needs its own owner first"
      alert.informativeText = gate.message
      guard gate.canCreate || gate.canResume, canOpenAccountSetup() else {
        alert.runModal()
        return
      }
      alert.addButton(
        withTitle: gate.canCreate ? "Create Recovery Account…" : "Finish Recovery Account…")
      alert.addButton(withTitle: "Cancel")
      if alert.runModal() == .alertFirstButtonReturn { openAccountSetup() }
    case .failure(let error as MacOSRemovalIncompleteFailure):
      updateState(running: false, incomplete: true)
      InstallerLog.shared.append(
        "Remove macOS incomplete: " + error.localizedDescription, level: .error)
      inform("macOS removal incomplete — do not restart", error.localizedDescription)
    case .failure(let error):
      let hasJournal = RecoveryActions.hasJournalEntryOrLookupError()
      updateState(running: false, incomplete: hasJournal)
      InstallerLog.shared.append(
        "Remove macOS refused: " + error.localizedDescription, level: .error)
      inform(
        hasJournal ? "macOS removal incomplete — do not restart" : "macOS can’t be removed",
        error.localizedDescription)
    case .success(.resumed(let message)):
      updateState(running: false, incomplete: false)
      InstallerLog.shared.append("Remove macOS: " + message)
      inform("Removing macOS", message)
    case .success(.review(let review)):
      confirm(review)
    }
  }

  private func confirm(_ review: RecoveryActions.MacOSRemovalReview) {
    let owner = review.owner.username
    let alert = NSAlert()
    alert.alertStyle = .critical
    alert.messageText = "Remove macOS and give Aurora the whole disk?"
    var details = review.text + "\n\n" + MacOSRemoval.consequences(owner: owner)
    if MacOSRemoval.isEnabled {
      details += "\n\n" + MacOSRemoval.experimentalWarning
    }
    alert.informativeText = details
    let width: CGFloat = 380
    let box = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 96))
    let label = NSTextField(
      wrappingLabelWithString: "To continue, type “\(MacOSRemoval.phrase)” and \(owner)’s password."
    )
    label.frame = NSRect(x: 0, y: 64, width: width, height: 32)
    let phrase = NSTextField(frame: NSRect(x: 0, y: 34, width: width, height: 24))
    phrase.placeholderString = MacOSRemoval.phrase
    let secret = NSSecureTextField(frame: NSRect(x: 0, y: 4, width: width, height: 24))
    secret.placeholderString = "Password for \(owner)"
    for view in [label, phrase, secret] { box.addSubview(view) }
    alert.accessoryView = box
    // Cancel is the default button: Return never deletes anything.
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Remove macOS")
    alert.window.initialFirstResponder = phrase
    let response = alert.runModal()
    let typed = phrase.stringValue
    let secretText = secret.stringValue
    phrase.stringValue = ""
    secret.stringValue = ""
    guard response == .alertSecondButtonReturn else {
      let hasJournal = RecoveryActions.hasJournalEntryOrLookupError()
      updateState(running: false, incomplete: hasJournal)
      InstallerLog.shared.append("Remove macOS: cancelled. Nothing was changed.")
      return
    }
    let passwordData = Data(secretText.utf8)
    InstallerLog.shared.append("Remove macOS: confirmed; deleting.")
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      var workerPassword = passwordData
      let outcome = Result {
        try RecoveryActions.performMacOSRemoval(review, phrase: typed, password: workerPassword)
      }
      workerPassword.resetBytes(in: 0..<workerPassword.count)
      Task { @MainActor [weak self] in
        guard let self else { return }
        switch outcome {
        case .success(let message):
          self.updateState(running: false, incomplete: false)
          self.inform("macOS was removed", message)
        case .failure(let error as MacOSRemovalIncompleteFailure):
          self.updateState(running: false, incomplete: true)
          InstallerLog.shared.append(
            "Remove macOS incomplete: " + error.localizedDescription, level: .error)
          self.inform("macOS removal incomplete — do not restart", error.localizedDescription)
        case .failure(let error):
          let hasJournal = RecoveryActions.hasJournalEntryOrLookupError()
          self.updateState(running: false, incomplete: hasJournal)
          let title =
            hasJournal
            ? "macOS removal incomplete — do not restart"
            : "macOS wasn’t removed"
          InstallerLog.shared.append(
            "Remove macOS failed: " + error.localizedDescription, level: .error)
          self.inform(title, error.localizedDescription)
        }
      }
    }
  }

  private func inform(_ title: String, _ message: String) {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.runModal()
  }
}
