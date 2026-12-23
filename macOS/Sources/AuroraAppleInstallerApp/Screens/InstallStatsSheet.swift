import AuroraInstallerUXCore
import SwiftUI

/// The choice to share, on Ready to install. Off until the person turns it on.
struct InstallStatsChoice {
  let isOn: Binding<Bool>
  let enabled: Bool
  let preview: String
  /// The chosen system's name; nil when it sends no first-boot report.
  let system: String?
}

struct InstallStatsRow: View {
  let choice: InstallStatsChoice
  @State private var showsReport = false

  var body: some View {
    HStack(spacing: Space.m) {
      Text(PlainLanguage.installStatsTitle)
        .font(Font.body.weight(.semibold))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityHidden(true)
      Button(PlainLanguage.installStatsShow) { showsReport = true }
        .buttonStyle(InstallerLinkButtonStyle())
      Spacer(minLength: 0)
      Toggle(PlainLanguage.installStatsTitle, isOn: choice.isOn)
        .labelsHidden()
        .toggleStyle(.switch)
        .disabled(!choice.enabled)
    }
    .sheet(isPresented: $showsReport) {
      InstallStatsSheet(
        preview: choice.preview, system: choice.system, onDone: { showsReport = false })
    }
  }
}

/// The exact report, before anything is installed or sent. The sheet fits the
/// smallest window: the report scrolls, and with larger text everything above
/// the buttons does.
struct InstallStatsSheet: View {
  /// Inside the window's 580 pt minimum height, with room above and below.
  static let size = CGSize(width: 560, height: 540)
  static let minimumReportHeight: CGFloat = 130

  let preview: String
  var message = PlainLanguage.installStatsSheetBody
  let system: String?
  let onDone: () -> Void
  var textFont = InstallerTheme.body
  /// The frames of the content and the buttons, for tests.
  var onFrame: ((String, CGRect) -> Void)?
  @Environment(\.installerFlavour) private var flavour

  var body: some View {
    VStack(spacing: 0) {
      ViewThatFits(in: .vertical) {
        content(scrollsReport: true)
        ScrollView(.vertical) { content(scrollsReport: false) }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .onGeometryChange(for: CGRect.self) {
        $0.frame(in: .named("sheet"))
      } action: {
        onFrame?("content", $0)
      }
      Divider()
      footer
        .onGeometryChange(for: CGRect.self) {
          $0.frame(in: .named("sheet"))
        } action: {
          onFrame?("footer", $0)
        }
        .padding(.horizontal, Space.xxl)
        .padding(.top, Space.l)
        .padding(.bottom, Space.xl)
    }
    .font(textFont)
    .frame(width: Self.size.width, height: Self.size.height)
    .coordinateSpace(.named("sheet"))
    .auroraTypography()
    .foregroundStyle(flavour.palette.text.color)
    .background(flavour.palette.background.color)
    .onExitCommand(perform: onDone)
  }

  private func content(scrollsReport: Bool) -> some View {
    VStack(alignment: .leading, spacing: Space.m) {
      Text(PlainLanguage.installStatsSheetTitle)
        .font(InstallerTheme.sheetTitle)
        .accessibilityAddTraits(.isHeader)
      explanation(message)
      Group {
        if scrollsReport {
          ScrollView(.vertical) { report }
            .frame(
              minHeight: Self.minimumReportHeight, idealHeight: Self.minimumReportHeight,
              maxHeight: .infinity)
        } else {
          report
        }
      }
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(flavour.palette.surface.color)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(flavour.palette.border.color))
      if let system {
        explanation(PlainLanguage.installStatsFirstBoot(system))
      }
      explanation(PlainLanguage.installStatsNever)
    }
    .padding(.horizontal, Space.xxl)
    .padding(.top, Space.xl)
    .padding(.bottom, Space.l)
  }

  private func explanation(_ text: String) -> some View {
    Text(text)
      .foregroundStyle(flavour.palette.secondaryText.color)
      .fixedSize(horizontal: false, vertical: true)
  }

  private var report: some View {
    Text(preview)
      .font(.system(.callout, design: .monospaced))
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(Space.m)
  }

  private var footer: some View {
    HStack {
      Link(
        PlainLanguage.installStatsPrivacyLink,
        destination: URL(string: PlainLanguage.installStatsPrivacyURL)!
      )
      .foregroundStyle(flavour.palette.link.color)
      Spacer()
      Button(PlainLanguage.installStatsDone, action: onDone)
        .auroraPrimaryButton(size: .large)
        .keyboardShortcut(.defaultAction)
    }
  }
}

/// Asks at the end whether to share, when the person didn't decide before.
/// Share and Don't Share look alike, and Return presses neither.
struct InstallStatsQuestionSheet: View {
  let question: InstallStatsQuestion
  let onAnswer: (_ shares: Bool) -> Void
  @Environment(\.installerFlavour) private var flavour
  @AccessibilityFocusState private var titleFocused: Bool
  @State private var showsReport = false

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(PlainLanguage.installStatsQuestionTitle)
        .font(InstallerTheme.sheetTitle)
        .accessibilityAddTraits(.isHeader)
        .accessibilityFocused($titleFocused)
        .padding(.bottom, Space.m)
      Text(PlainLanguage.installStatsQuestionBody)
        .font(InstallerTheme.body)
        .foregroundStyle(flavour.palette.secondaryText.color)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.bottom, Space.xxl)
      HStack(spacing: Space.l) {
        Button(PlainLanguage.installStatsQuestionShow) { showsReport = true }
          .buttonStyle(InstallerLinkButtonStyle())
        Spacer(minLength: 0)
        Button(PlainLanguage.installStatsQuestionDecline) { onAnswer(false) }
          .auroraSecondaryButton(size: .large)
          .keyboardShortcut(.cancelAction)
          .help("Esc")
        Button(PlainLanguage.installStatsQuestionShare) { onAnswer(true) }
          .auroraSecondaryButton(size: .large)
          .keyboardShortcut("s", modifiers: .command)
          .help("⌘S")
      }
    }
    .padding(Space.xxl)
    .frame(width: 520)
    .auroraTypography()
    .foregroundStyle(flavour.palette.text.color)
    .background(flavour.palette.background.color)
    .onAppear { titleFocused = true }
    .sheet(isPresented: $showsReport) { report }
  }

  /// Covers the installer's own report only: Linux was already told no.
  var report: InstallStatsSheet {
    InstallStatsSheet(
      preview: question.report,
      message: PlainLanguage.installStatsQuestionSheetBody(resultIsKnown: question.resultIsKnown),
      system: nil, onDone: { showsReport = false })
  }
}
