import AppKit
import AuroraAppleInstallerTrustCore
import AuroraInstallerUXCore
import SwiftUI

struct RecoveryHandoffView: View {
  let volumeName: String
  var session: InstallerSession? = nil
  var selection = AuroraInstallationSelection()
  var device: MacHeaderDisplay = .unknown
  var onReinstall: (() -> Void)? = nil
  /// Reports the art's, the steps', the dialog's and the footer note's frames
  /// in the window, for layout tests.
  var onLayoutFrame: ((String, CGRect) -> Void)? = nil
  @State private var busy = false
  @State private var failure: String?
  /// A declined shutdown is an instruction, not a failure: a caption.
  @State private var shutdownNote: String?
  /// The "Shut down this Mac now?" dialog, low in the window, under the art
  /// and the steps. Shut Down… in the footer opens it and Hide puts it away.
  @State var showingShutdownConfirmation = false
  @State private var showingShutdownPreview = false
  @State private var showingFailure = false
  @State private var showingDetails = false
  /// The password sheet that chooses the new system as the startup disk again.
  @State private var startupDiskSheet: CredentialSheetContext?
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorSchemeContrast) private var contrast
  @AccessibilityFocusState private var dialogFocused: Bool
  @FocusState private var shutDownButtonFocused: Bool

  private var guide: MacPowerButtonGuide {
    let restoredGuide = session?.powerButtonGuide ?? .generic
    return restoredGuide == .generic ? device.powerButtonGuide : restoredGuide
  }

  /// The Startup Options label for Recovery handoff.
  ///
  /// Uses the resolved target volume name whenever present (including an actual
  /// `"Aurora"` volume), reserving the distribution-title fallback for an
  /// unknown target.
  static func resolvedPickName(
    resolvedTargetVolumeName: String?,
    fallbackVolumeName: String,
    distributionName: String,
    targetDetail: String?
  ) -> String {
    let name: String
    if let resolved = resolvedTargetVolumeName, !resolved.isEmpty {
      name = resolved
    } else if !fallbackVolumeName.isEmpty, fallbackVolumeName != "Aurora" {
      name = fallbackVolumeName
    } else {
      name = distributionName
    }
    return PlainLanguage.recoveryTargetLabel(volumeName: name, targetDetail: targetDetail)
  }

  private var handoffWarning: String? {
    if case .awaitingRecovery(let handoff) = session?.phase {
      return handoff.warning
    }
    return nil
  }

  /// The name to pick in Startup Options: the volume's own name, or the
  /// selected system's when the volume name isn't known yet, followed by the
  /// target's size and short ID when known, so the right volume is clear.
  private var pickName: String {
    let distributionName =
      selection.distribution.descriptor?.startupName ?? selection.distribution.title
    return Self.resolvedPickName(
      resolvedTargetVolumeName: session?.recoveryAccount?.target?.volumeName,
      fallbackVolumeName: volumeName,
      distributionName: distributionName,
      targetDetail: session?.recoveryTargetDetail)
  }

  private static func startupDiskContext(
    error: CredentialSheetError? = nil, isVerifying: Bool = false
  ) -> CredentialSheetContext {
    CredentialSheetContext(
      kind: .retryRecoveryAuthorization, bindingDigest: "", error: error, isVerifying: isVerifying)
  }

  /// The volume's name without its size.
  private var startupDiskName: String {
    Self.resolvedPickName(
      resolvedTargetVolumeName: session?.recoveryAccount?.target?.volumeName,
      fallbackVolumeName: volumeName,
      distributionName: selection.distribution.descriptor?.startupName
        ?? selection.distribution.title,
      targetDetail: nil)
  }

  /// The mockups' words (Restart, OmarchyRestart).
  enum Copy {
    static let title = "One restart to finish"
    static let dialogTitle = "Shut down this Mac now?"
    static let notReady = "Not ready? Quit now. Next time you open the installer, it picks up here."
    static let reinstallNote =
      "If you see “macOS needs to be reinstalled”, don’t reinstall. Hold the power button until it’s off, then hold it again for Startup Options."
    static let guideURL = RecoveryGuideQRCode.guideURL
    static let qrPrompt = "Scan to keep these steps on your phone"
    static func steps(pick name: String) -> [String] {
      [
        "Shut down with the button below.",
        "Hold the power button, don’t just press it, until you see “Loading startup options”.",
        "Pick \(name), then Finish Installation, and sign in.",
      ]
    }
    /// Holding the power button, the step people miss: drawn stronger.
    static let powerButtonStep = 1
    static let enterPassword = "Enter Password…"
    static func needsStartupDisk(_ reason: String?) -> Bool {
      reason?.contains(RecoveryStartupDiskRefusal.summary) == true
    }
    static func failure(_ reason: String?, pick name: String) -> String {
      needsStartupDisk(reason)
        ? "Don’t shut down yet.\nYour Mac would start another system next. With your password, the installer chooses \(name) again."
        : "Don’t shut down yet.\nThe startup setup needs a fix first."
    }
    static func startupDisk(pick name: String) -> CredentialSheet.Copy {
      CredentialSheet.Copy(
        title: "Choose the startup disk",
        description:
          "Use a macOS administrator account. Your password lets the installer choose \(name) as the startup disk. Then your Mac shuts down.",
        action: "Shut Down")
    }
    /// The new system is already the startup disk, but can't start before its
    /// step in Recovery: a short press ends on Apple's reinstall screen.
    static func dialogBody(pick name: String) -> String {
      "Once it’s off, hold the power button, then pick \(name). A short press shows “macOS needs to be reinstalled”. Don’t reinstall."
    }
  }

  var body: some View {
    InstallerPage(
      header: InstallerPageHeader(device: device), step: .restart, centersContent: true
    ) {
      // The steps start level with the art, and the room under them is the
      // dialog's: on a short window the art gets smaller so neither it nor
      // step 3 meets the dialog. The room stays when the dialog goes away,
      // so the page doesn't jump. A page with a long warning takes the room
      // it needs from the dialog's, never from the steps.
      VStack(spacing: 0) {
        HStack(alignment: .top, spacing: Space.xxl) {
          art
            .reportingFrame("handoff-art", to: onLayoutFrame)
            // Outermost, or the row splits its width evenly.
            .layoutPriority(1)
          instructions
            .reportingFrame("handoff-steps", to: onLayoutFrame)
        }
        .frame(maxWidth: .infinity)
        Color.clear
          .frame(minHeight: Space.xl, maxHeight: Self.dialogRoom)
          .layoutPriority(1)
          .accessibilityHidden(true)
      }
    } note: {
      Text(shutdownNote ?? Copy.notReady)
        .reportingFrame("handoff-note", to: onLayoutFrame)
    } actions: {
      if let onReinstall {
        Button(PlainLanguage.otherSystems, action: onReinstall)
          .auroraSecondaryButton()
          .disabled(busy)
      }
      NativeSpinner().controlSize(.small)
        .frame(width: 16, height: 16).opacity(busy ? 1 : 0)
        .accessibilityHidden(!busy).accessibilityLabel("Preparing to shut down")
      if !showingShutdownConfirmation {
        // Return brings the dialog back; the dialog guards the shutdown.
        Button(PlainLanguage.recoveryShutDown) { presentDialog() }
          .auroraPrimaryButton().keyboardShortcut(.defaultAction).disabled(busy)
          .focused($shutDownButtonFocused)
      }
    }
    .overlay(alignment: .bottom) {
      // Low in the window: under the art and the steps, above the footer.
      if showingShutdownConfirmation {
        shutdownDialog
          .reportingFrame("handoff-dialog", to: onLayoutFrame)
          .padding(.bottom, Self.dialogBottom)
          .transition(
            reduceMotion
              ? AnyTransition.opacity
              : AnyTransition.opacity.combined(with: .move(edge: .bottom)))
      }
    }
    .animation(
      reduceMotion ? nil : .easeOut(duration: InstallerMotion.standard),
      value: showingShutdownConfirmation
    )
    .foregroundStyle(flavour.palette.text.color)
    .onAppear { dialogFocused = showingShutdownConfirmation }
    .alert("Shutdown skipped", isPresented: $showingShutdownPreview) {
      Button("OK", role: .cancel) {}
    } message: {
      Text("The installed app shuts down here.\nThis simulation keeps your Mac running.")
    }
    .alert("Couldn’t prepare to shut down", isPresented: $showingFailure) {
      if Copy.needsStartupDisk(failure) {
        Button(Copy.enterPassword) { startupDiskSheet = Self.startupDiskContext() }
      }
      Button("Show Details") { showingDetails = true }
      Button("Close", role: .cancel) {}
    } message: {
      Text(Copy.failure(failure, pick: startupDiskName))
    }
    .sheet(
      isPresented: Binding(
        get: { startupDiskSheet != nil }, set: { if !$0 { startupDiskSheet = nil } })
    ) {
      if let context = startupDiskSheet {
        CredentialSheet(
          context: context, isSimulation: session?.isSimulation ?? true,
          onCancel: { startupDiskSheet = nil },
          onSubmit: { shutDown(choosingStartupDisk: $0) },
          copy: Copy.startupDisk(pick: startupDiskName))
      }
    }
    .sheet(isPresented: $showingDetails) {
      InstallerDetailsSheet(title: "Details", text: failure ?? "") { showingDetails = false }
    }
  }

  // MARK: Pieces

  /// The Mac's power button and a Startup Options / Recovery schematic so
  /// people see both steps before shutting down.
  private var art: some View {
    VStack(spacing: 0) {
      PowerButtonArt(family: guide, glow: flavour.palette.accent.color)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, Space.s)
      Divider()
      RecoveryStepDiagram(targetName: startupDiskName)
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.xs)
    }
    // Capped inside the ratio, so a smaller picture leaves its room to
    // the steps instead of sitting in a wide empty frame.
    .frame(
      maxWidth: Self.artWidth, maxHeight: Self.artWidth / Self.artCardAspectRatio
    )
    .aspectRatio(Self.artCardAspectRatio, contentMode: .fit)
    .background(flavour.palette.surface.color)
    .clipShape(RoundedRectangle(cornerRadius: InstallerTheme.cardRadius, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: InstallerTheme.cardRadius, style: .continuous)
        .strokeBorder(
          contrast == .increased
            ? flavour.palette.strongBorder.color : flavour.palette.border.color,
          lineWidth: contrast == .increased ? 1.5 : 1)
    )
  }

  private var instructions: some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(Copy.title)
        .font(InstallerTheme.title)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader)
      if let warning = handoffWarning {
        CautionCallout(text: warning)
      }
      ForEach(Array(Copy.steps(pick: pickName).enumerated()), id: \.offset) { index, step in
        HStack(alignment: .top, spacing: Space.s) {
          Text("\(index + 1)")
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(flavour.palette.accent.color)
            .frame(width: 20, height: 20)
            .background(
              Circle().fill(flavour.palette.accent.color.opacity(0.16))
            )
            .accessibilityHidden(true)
          Text(step)
            .font(
              index == Copy.powerButtonStep
                ? InstallerTheme.detail.weight(.semibold) : InstallerTheme.detail
            )
            .foregroundStyle(
              index == Copy.powerButtonStep
                ? flavour.palette.text.color : flavour.palette.secondaryText.color
            )
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(index + 1): \(step)")
      }
      HStack(alignment: .center, spacing: Space.m) {
        VStack(alignment: .leading, spacing: Space.xxs) {
          Text(Copy.reinstallNote)
            .font(.footnote)
            .foregroundStyle(flavour.palette.secondaryText.color)
            .fixedSize(horizontal: false, vertical: true)
          Link(Copy.qrPrompt, destination: Copy.guideURL)
            .font(.caption)
            .accessibilityIdentifier("handoff-guide-link")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        RecoveryGuideQRCodeView(url: Copy.guideURL, size: 56)
          .reportingFrame("handoff-qr", to: onLayoutFrame)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// The art's width on a window with room for it.
  static let artWidth: CGFloat = 470
  /// Combined aspect ratio of the power-button art and the Startup Options
  /// schematic underneath, keeping the card >= 400 pt wide on 840x680 windows
  /// while leaving room for the steps on 800x580 windows.
  static let artCardAspectRatio: CGFloat = 1.44
  /// From the dialog's bottom edge to the window's: above the footer.
  static let dialogBottom = Space.xxl * 3
  /// The room the page keeps between its content and the footer: the dialog
  /// at its tallest (a name that takes two lines) and the gap above it.
  static let dialogRoom: CGFloat = 172
  /// The dialog's width: its text fits on two lines, also with the longest
  /// name. The window is never narrower than 800.
  static let dialogWidth: CGFloat = 700
  /// The room inside the dialog's edge, all round.
  static let dialogPadding = Space.xl

  /// The confirmation, drawn as the mockups' small dialog. Shutting down
  /// isn't destructive, so Shut Down takes Return and Escape cancels.
  private var shutdownDialog: some View {
    HStack(alignment: .top, spacing: Space.l) {
      BrandImage(flavour.logo, in: flavour.logoSubdirectory)
        .frame(width: 32, height: 32)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: Space.s) {
        Text(Copy.dialogTitle)
          .font(InstallerTheme.heading)
          .accessibilityAddTraits(.isHeader)
          .accessibilityFocused($dialogFocused)
        Text(Copy.dialogBody(pick: pickName))
          .font(InstallerTheme.detail)
          .foregroundStyle(flavour.palette.secondaryText.color)
          .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: Space.s) {
          Spacer(minLength: 0)
          Button(PlainLanguage.hide) {
            showingShutdownConfirmation = false
            shutDownButtonFocused = true
          }
          .auroraSecondaryButton(size: .regular)
          .keyboardShortcut(.cancelAction)
          // Not bound to Return: Return opens the dialog, so a second press
          // must never shut the Mac down.
          Button(PlainLanguage.prepareAndShutDownConfirmationAction) { confirmShutdown() }
            .auroraPrimaryButton(size: .regular)
            .disabled(busy)
        }
        .padding(.top, Space.m)
      }
    }
    .padding(Self.dialogPadding)
    .frame(width: Self.dialogWidth)
    .fixedSize(horizontal: false, vertical: true)
    .background {
      let shape = RoundedRectangle(cornerRadius: InstallerTheme.cardRadius, style: .continuous)
      if reduceTransparency {
        shape
          .fill(flavour.palette.surface.color)
          .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
      } else {
        shape
          .fill(.regularMaterial)
          .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
      }
    }
    .overlay(
      RoundedRectangle(cornerRadius: InstallerTheme.cardRadius, style: .continuous)
        .strokeBorder(
          flavour.palette.strongBorder.color, lineWidth: contrast == .increased ? 1.5 : 1)
    )
    .accessibilityElement(children: .contain)
    .accessibilityLabel(Copy.dialogTitle)
    .accessibilityAddTraits(.isModal)
  }

  private func presentDialog() {
    showingShutdownConfirmation = true
    dialogFocused = true
  }

  /// The same request as before: the dialog goes away, then the hand-off
  /// is prepared and the Mac asked to shut down.
  private func confirmShutdown() {
    showingShutdownConfirmation = false
    shutDown()
  }

  static let declinedShutdownNote =
    "Your Mac didn’t shut down.\nSave your work, then choose Apple menu → Shut Down."

  private func shutDown(choosingStartupDisk owner: MachineOwnerAuthorization? = nil) {
    guard let session else {
      showingShutdownPreview = true
      return
    }
    busy = true
    failure = nil
    shutdownNote = nil
    InstallerLog.progress(
      owner == nil
        ? "Shut Down… chosen: checking the startup setup"
        : "Choosing the new system as the startup disk again")
    if owner != nil { startupDiskSheet = Self.startupDiskContext(isVerifying: true) }
    Task { @MainActor in
      defer { busy = false }
      do {
        let accepted = try await session.prepareRecoveryHandoffAndShutdown(
          choosingStartupDisk: owner)
        startupDiskSheet = nil
        if !accepted {
          shutdownNote = Self.declinedShutdownNote
        }
      } catch {
        if error.localizedDescription.contains(RecoveryStartupDiskRefusal.notChanged) {
          startupDiskSheet = Self.startupDiskContext(error: .credentialsRejected)
          InstallerLog.error("macOS didn’t accept the account for the startup disk")
          return
        }
        startupDiskSheet = nil
        failure = error.localizedDescription
        InstallerLog.error("Didn’t ask macOS to shut down: \(error.localizedDescription)")
        showingFailure = true
      }
    }
  }
}

extension View {
  /// Reports this view's frame in the window to `report`, when given.
  fileprivate func reportingFrame(_ id: String, to report: ((String, CGRect) -> Void)?)
    -> some View
  {
    onGeometryChange(for: CGRect.self) {
      $0.frame(in: .global)
    } action: {
      report?(id, $0)
    }
  }
}
