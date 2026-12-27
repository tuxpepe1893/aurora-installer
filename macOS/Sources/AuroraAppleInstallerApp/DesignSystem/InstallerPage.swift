import AuroraAppleInstallerTrustCore
import AuroraDesignTokens
import SwiftUI

/// What every page's masthead shows.
struct InstallerPageHeader {
  var device: MacHeaderDisplay
  var channel: ReleaseChannel? = nil
  var existingInstallation = false
}

/// The one screen template: masthead, step bar, title, content, and a footer
/// with a note at the left and the page's buttons at the right (Back, then
/// the primary action).
///
/// Every part sits in one column, 40 points in from the window's edges and
/// at most `maxColumnWidth` wide, so the page reads the same from the
/// 800-point minimum to full screen. Nothing in the template changes size
/// when its content does: the content takes the room between the title and
/// the footer and scrolls only when the window is too short for it. The
/// footer is pinned: it never scrolls, its background is opaque, and a
/// scrolling page draws a separator above it, so no content sits under the
/// footer's note or buttons.
struct InstallerPage<Content: View, Note: View, Actions: View>: View {
  static var maxColumnWidth: CGFloat { 880 }
  static var margin: CGFloat { 40 }
  /// The masthead starts comfortably below the window's close, minimise and
  /// zoom traffic lights so they never feel crowded against the top edge.
  /// Reads directly from the shared `AuroraDesign.Space.mastheadTop` token.
  static var mastheadTop: CGFloat { CGFloat(AuroraDesign.Space.mastheadTop) }

  let header: InstallerPageHeader
  /// The step bar's step, or nil to leave the bar out.
  var step: InstallerFlowStep? = nil
  var title: String? = nil
  /// Centre the content between the title and the footer.
  var centersContent = false
  /// Let content taller than the window scroll.
  var scrolls = false
  /// With `scrolls`: when the content fits, lay it out in the whole room
  /// between the title and the footer, so flexible parts (the chooser's hero
  /// card) grow into it instead of leaving an empty band; when it doesn't
  /// fit, scroll as usual.
  var grows = false
  @ViewBuilder var content: () -> Content
  @ViewBuilder var note: () -> Note
  @ViewBuilder var actions: () -> Actions
  /// Reports the content area's and the footer's frames in the page's
  /// coordinate space (`InstallerPageLayoutSpace.name`), for layout tests.
  var onLayoutFrame: ((String, CGRect) -> Void)? = nil

  @Environment(\.installerFlavour) private var flavour

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      InstallerMasthead(
        device: header.device, channel: header.channel,
        existingInstallation: header.existingInstallation
      )
      .padding(.top, Self.mastheadTop)
      if let step {
        StepBar(step: step).padding(.top, Space.l)
      }
      if let title {
        Text(title)
          .font(Font.largeTitle.weight(.bold))
          .foregroundStyle(flavour.palette.text.color)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityAddTraits(.isHeader)
          .padding(.top, Space.l)
      }
      contentArea
        .pageFrame("page-content", to: onLayoutFrame)
      footer
        .pageFrame("page-footer", to: onLayoutFrame)
        .zIndex(1)
    }
    .frame(maxWidth: Self.maxColumnWidth)
    .padding(.horizontal, Self.margin)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .coordinateSpace(.named(InstallerPageLayoutSpace.name))
    .background(alignment: .top) {
      InstallerBackdrop(transitionID: "\(step?.rawValue ?? "none")|\(title ?? "")")
    }
    .background(flavour.palette.background.color)
  }

  @ViewBuilder private var contentArea: some View {
    if scrolls, grows {
      // The first layout that fits wins: the content at its own height,
      // stretched to the room; else the same content in a scroll view.
      ViewThatFits(in: .vertical) {
        content()
          .padding(.vertical, Space.l)
          .frame(
            maxWidth: .infinity, maxHeight: .infinity,
            alignment: centersContent ? .center : .topLeading)
        scrolling
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    } else if scrolls {
      scrolling
    } else {
      content()
        .padding(.top, Space.l + Space.xxs)
        .padding(.bottom, Space.m)
        .frame(
          maxWidth: .infinity, maxHeight: .infinity,
          alignment: centersContent ? .center : .topLeading)
    }
  }

  /// The scroll bar sits in the page's margin, and the content keeps the
  /// column's width with or without it. With the bar inside the column, a Mac
  /// that always shows scroll bars (one with a mouse) laid the chooser out
  /// forever at some window heights: beside the bar its pictures got smaller
  /// and everything fit, so the bar left, and then it didn't fit again.
  private var scrolling: some View {
    GeometryReader { column in
      ScrollView(.vertical) {
        content()
          .padding(.top, Space.m)
          .padding(.bottom, Space.l)
          .frame(width: column.size.width, alignment: .leading)
          // Without a permanent bar the scroll view is wider than the content.
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .scrollBounceBehavior(.basedOnSize)
      .scrollIndicators(.automatic)
      .frame(width: column.size.width + Self.scrollBarWidth, height: column.size.height)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  /// The widest scroll bar macOS draws beside content.
  private static var scrollBarWidth: CGFloat {
    NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
  }

  private var footer: some View {
    HStack(alignment: .center, spacing: Space.m) {
      VStack(alignment: .leading, spacing: Space.xs) {
        note()
          .font(InstallerTheme.caption)
          .foregroundStyle(flavour.palette.tertiaryText.color)
          .fixedSize(horizontal: false, vertical: true)
        if let mark = flavour.artwork.footerMark() { mark }
      }
      Spacer(minLength: Space.l)
      HStack(spacing: Space.m) { actions() }
    }
    .frame(minHeight: InstallerTheme.buttonHeight)
    .padding(.top, Space.m)
    .padding(.bottom, Space.xl + Space.xs)
    // Opaque, so content scrolled behind it never shows through the note.
    .background(flavour.palette.background.color)
    // A list that scrolls ends at a line, not under the note.
    .overlay(alignment: .top) {
      if scrolls, !grows {
        Rectangle().fill(flavour.palette.border.color).frame(height: 1)
          .accessibilityHidden(true)
      }
    }
  }
}

/// The coordinate space `InstallerPage` reports its frames in. It spans the
/// whole page, so it matches any space a caller names on the page itself.
enum InstallerPageLayoutSpace {
  static let name = "installer-page"
}

extension View {
  fileprivate func pageFrame(_ id: String, to report: ((String, CGRect) -> Void)?)
    -> some View
  {
    onGeometryChange(for: CGRect.self) {
      $0.frame(in: .named(InstallerPageLayoutSpace.name))
    } action: {
      report?(id, $0)
    }
  }
}

extension InstallerPage where Note == EmptyView {
  init(
    header: InstallerPageHeader, step: InstallerFlowStep? = nil, title: String? = nil,
    centersContent: Bool = false, scrolls: Bool = false, grows: Bool = false,
    @ViewBuilder content: @escaping () -> Content,
    @ViewBuilder actions: @escaping () -> Actions
  ) {
    self.init(
      header: header, step: step, title: title, centersContent: centersContent,
      scrolls: scrolls, grows: grows, content: content, note: { EmptyView() },
      actions: actions)
  }
}

#Preview("Page template") {
  InstallerPage(
    header: InstallerPageHeader(device: .simulation, channel: .testing), step: .space,
    title: "How much space for Fedora Remix?"
  ) {
    InstallerCard { Text("Content") }
  } note: {
    Text("A note")
  } actions: {
    Button("Back") {}.auroraSecondaryButton()
    Button("Continue") {}.auroraPrimaryButton()
  }
  .frame(width: 840, height: 680)
}
