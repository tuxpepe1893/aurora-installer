import AppKit
import AuroraAppleInstallerTrustCore
import AuroraInstallerUXCore
import SwiftUI

/// The chooser's layout geometry. Tiles and desktop cards stretch dynamically
/// across the full page column width (at least 720 points at the 800-point
/// minimum window, 760 points at the 840-point default, up to
/// `InstallerPage.maxColumnWidth`) so rows never leave a dead gap on the right.
enum DistributionChooserLayout {
  static let columnWidth: CGFloat = 720
  static let tilesPerRow = 5
  static let tileSpacing: CGFloat = 10
  static let tileWidth =
    (columnWidth - tileSpacing * CGFloat(tilesPerRow - 1)) / CGFloat(tilesPerRow)
  /// Two rows of tiles and the desktops fit the default window unscrolled.
  static let tileHeight: CGFloat = 72
  static let monogramSize: CGFloat = 28
  /// The tile name's minimum room at the narrowest supported window.
  static let tileTextWidth = tileWidth - 2 * Space.s
  static let desktopColumns = 3
  static let desktopCardSpacing = Space.l
  static let coordinateSpace = "distribution-chooser"
  /// The hero card's height range: it grows into the room the window
  /// gives the first screen, up to this, and the card with its chip row is
  /// centred in any room left, so its text half never shows an empty band.
  static let heroMinHeight: CGFloat = 180
  static let heroMaxHeight: CGFloat = 260

  /// Splits `count` items into balanced rows of at most `maxPerRow` so every
  /// row fills the full column width evenly without orphan trailing items.
  static func rows(count: Int, maxPerRow: Int) -> [[Int]] {
    guard count > 0 else { return [] }
    let rowCount = (count + maxPerRow - 1) / maxPerRow
    let base = count / rowCount
    let remainder = count % rowCount
    var result: [[Int]] = []
    var start = 0
    for row in 0..<rowCount {
      let length = base + (row < remainder ? 1 : 0)
      result.append(Array(start..<(start + length)))
      start += length
    }
    return result
  }
}

struct AuroraWelcomeView: View {
  @Binding var selection: AuroraInstallationSelection
  var device: MacHeaderDisplay
  var channel: ReleaseChannel?
  /// The chooser report for this selection, including possible alternatives.
  var availability: [ReleaseChannel: ReleaseChannelAvailability]
  /// Developer mode may add distributions that aren't ready for everyone.
  var distributions: [DistributionDescriptor]
  var onContinue: () -> Void
  /// Reports laid-out frames by identifier, for layout tests.
  private var onLayoutFrame: ((String, CGRect) -> Void)?
  @FocusState private var focusedTile: Int?
  @FocusState private var focusedDesktop: AuroraDesktop?

  init(
    selection: Binding<AuroraInstallationSelection>, device: MacHeaderDisplay = .unknown,
    channel: ReleaseChannel? = nil,
    availability: [ReleaseChannel: ReleaseChannelAvailability] = [:],
    distributions: [DistributionDescriptor] = DistributionRegistry.installable,
    onContinue: @escaping () -> Void, onLayoutFrame: ((String, CGRect) -> Void)? = nil
  ) {
    self._selection = selection
    self.device = device
    self.channel = channel
    self.availability = availability
    self.distributions = distributions
    self.onContinue = onContinue
    self.onLayoutFrame = onLayoutFrame
  }

  private typealias Layout = DistributionChooserLayout

  /// The selected distribution's data: from the shown list, else the
  /// registry.
  private var selectedDistribution: DistributionDescriptor? {
    shown.first { $0.distribution == selection.distribution }
      ?? selection.distribution.descriptor
  }

  @Environment(\.installerFlavour) private var flavour
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.openURL) private var openURL

  /// What this flavour may show: a flavour with its own target list (the
  /// Omarchy flavour lists only Omarchy) shows exactly that list, its
  /// featured target included, whatever a caller hands it; a flavour
  /// without one shows the list as given.
  private var shown: [DistributionDescriptor] {
    Self.shown(distributions, in: flavour)
  }

  nonisolated static func shown(
    _ distributions: [DistributionDescriptor], in flavour: InstallerFlavour
  ) -> [DistributionDescriptor] {
    if !flavour.allowsDistributionPicker || flavour.targetOrder != nil {
      return flavour.offered(from: distributions)
    }
    return flavour.withoutExternalTargets(distributions)
  }

  /// Distributions shown on the "Other distributions" screen: omits the
  /// featured hero entry (already presented on the first screen and reachable
  /// via "Back to <featured>"), unless no other choices exist.
  nonisolated static func listDistributions(
    _ distributions: [DistributionDescriptor], in flavour: InstallerFlavour
  ) -> [DistributionDescriptor] {
    let all = shown(distributions, in: flavour)
    guard let featured = flavour.featured(in: all) else { return all }
    let others = all.filter { $0.targetID != featured.targetID }
    return others.isEmpty ? all : others
  }

  private var listedDistributions: [DistributionDescriptor] {
    Self.listDistributions(distributions, in: flavour)
  }

  /// The full list instead of the hero card.
  @State private var showsAll = false
  /// The Arch Linux ARM egg's toast and its click count.
  @State private var egg: String?
  @State private var archTaps = RepeatTapCounter(
    needed: InstallerEasterEgg.archClicks, window: InstallerEasterEgg.archWindow)

  /// The hero card's entry, when the flavour features one on offer here.
  private var featured: DistributionDescriptor? { flavour.featured(in: shown) }
  private var showsHero: Bool { featured != nil && !showsAll }

  /// A single-target flavour's welcome, in place of the chooser.
  private var welcome: (target: DistributionDescriptor, view: AnyView)? {
    guard flavour.isSingleTarget(shown), let target = shown.first,
      let view = flavour.artwork.welcome(target: target, onContinue: onContinue)
    else { return nil }
    return (target, view)
  }

  var body: some View {
    if let welcome {
      InstallerPage(
        header: InstallerPageHeader(device: device, channel: channel), step: .choose,
        centersContent: true, scrolls: true, grows: true
      ) {
        welcome.view
      } note: {
        Text(OmarchyStrings.current.greeterHint)
      } actions: {
        Button("Install \(welcome.target.shortTitle)") {
          select(welcome.target)
          onContinue()
        }
        .auroraPrimaryButton()
        .keyboardShortcut(.defaultAction)
      }
      .onAppear {
        // The one target is the choice, whatever came before.
        let clamped = flavour.clampSelection(selection)
        if selection != clamped { selection = clamped }
      }
    } else {
      chooser
    }
  }

  private var chooser: some View {
    InstallerPage(
      header: InstallerPageHeader(device: device, channel: channel), step: .choose,
      title: "What would you like to install?", scrolls: true, grows: showsHero
    ) {
      Group {
        if showsHero, let featured {
          hero(featured)
            .chooserFrame("hero", to: onLayoutFrame)
            .transition(.opacity)
        } else {
          VStack(alignment: .leading, spacing: Space.m) {
            choices
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, alignment: .leading)
              .chooserFrame("choices", to: onLayoutFrame)
            if let featured {
              Button {
                select(featured)
                showsAll = false
              } label: {
                Label("Back to \(featured.shortTitle)", systemImage: "arrow.left")
              }
              .buttonStyle(SubtleBackLinkStyle())
              .keyboardShortcut(.cancelAction)
              .padding(.top, Space.xs)
            }
          }
          .transition(.opacity)
        }
      }
      .animation(
        reduceMotion ? nil : .easeInOut(duration: InstallerMotion.standard),
        value: showsAll
      )
      .frame(maxHeight: .infinity, alignment: showsHero ? .center : .top)
    } note: {
      VStack(alignment: .leading, spacing: Space.xs) {
        if let channelNotice {
          Text(channelNotice)
            .foregroundStyle(flavour.palette.text.color)
        }
        Text(selectedDistribution.map { Self.notice(for: $0) } ?? AttributedString())
      }
      .chooserFrame("notice", to: onLayoutFrame)
    } actions: {
      Button("Continue", action: onContinue)
        .auroraPrimaryButton()
        .keyboardShortcut(.defaultAction)
        .chooserFrame("continue", to: onLayoutFrame)
    } onLayoutFrame: { id, frame in
      onLayoutFrame?(id, frame)
    }
    .installerEggToast($egg)
    .coordinateSpace(.named(Layout.coordinateSpace))
    .onAppear {
      // The hero is preselected by the app; coming back with another
      // choice opens the list on it.
      if let featured, selection.distribution != featured.distribution,
        shown.contains(where: { $0.distribution == selection.distribution })
      {
        showsAll = true
      }
      // A saved installation can bring back a system that is only a link now.
      if flavour.externalTargets.contains(where: { $0.id == selection.distribution.rawValue }),
        let first = listedDistributions.first
      {
        select(first)
      }
    }
  }

  /// Says when the channel in use has no build of the selection for this Mac.
  private var channelNotice: String? {
    guard let channel, let selectedDistribution else { return nil }
    let desktop = selectedDistribution.desktop(selection.desktop)?.title
    return PlainLanguage.channelHasNoBuild(
      channel, of: selectedDistribution.shortTitle, desktop: desktop, availability: availability)
  }

  /// Every pick goes through here.
  private func select(_ distribution: DistributionDescriptor) {
    selection.select(distribution)
  }

  /// A click on a tile. Selecting Arch Linux ARM shows nothing; three more
  /// clicks on it while it is selected show the hidden "I use Arch, btw."
  private func tapTile(_ distribution: DistributionDescriptor) {
    let wasSelected = selection.distribution == distribution.distribution
    select(distribution)
    guard wasSelected, distribution.targetID == InstallerEasterEgg.archTargetID else {
      archTaps.reset()
      return
    }
    if archTaps.tap() { egg = PlainLanguage.easterEggArch }
  }

  // MARK: Hero

  private func hero(_ featured: DistributionDescriptor) -> some View {
    VStack(alignment: .leading, spacing: Space.m) {
      FeaturedTargetCard(target: featured, note: flavour.featuredNote)
        .frame(
          minHeight: Layout.heroMinHeight, maxHeight: Layout.heroMaxHeight, alignment: .top
        )
        .chooserFrame("hero-card", to: onLayoutFrame)
      let others = shown.filter { $0.targetID != featured.targetID }
      if !others.isEmpty {
        // One row on one centre line: label, chips and button share the
        // button's height.
        // Every other distribution keeps its chip as long as it can: the
        // label goes first, then the last chips.
        HStack(alignment: .center, spacing: Space.s) {
          ViewThatFits(in: .horizontal) {
            alsoAvailable(others, labelled: true)
            alsoAvailable(others, labelled: false)
            alsoAvailable(Array(others.prefix(3)), labelled: true)
            alsoAvailable(Array(others.prefix(3)), labelled: false)
            alsoAvailable(Array(others.prefix(2)), labelled: false)
            EmptyView()
          }
          .accessibilityElement(children: .contain)
          .accessibilityLabel("Also available")
          Spacer(minLength: Space.m)
          Button {
            if let firstOther = listedDistributions.first,
              selection.distribution == featured.distribution
            {
              select(firstOther)
            }
            showsAll = true
          } label: {
            HStack(spacing: Space.xs) {
              Text("Other distributions")
              Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .accessibilityHidden(true)
            }
          }
          .buttonStyle(InstallerLinkButtonStyle())
          .fixedSize()
        }
      }
    }
  }

  private func alsoAvailable(_ entries: [DistributionDescriptor], labelled: Bool) -> some View {
    HStack(spacing: Space.s) {
      if labelled {
        Text("Also available:")
          .font(InstallerTheme.detail)
          .foregroundStyle(flavour.palette.secondaryText.color)
          .fixedSize()
      }
      ForEach(entries) { entry in
        Button {
          select(entry)
          showsAll = true
        } label: {
          HStack(spacing: Space.xs + Space.xxs) {
            TargetLogo(target: entry, size: 18)
            Text(entry.shortTitle).lineLimit(1).fixedSize()
          }
        }
        .buttonStyle(InstallerChipButtonStyle())
        .accessibilityLabel(entry.shortTitle)
      }
    }
  }

  private var choices: some View {
    VStack(alignment: .leading, spacing: Space.s) {
      SectionLabel(text: "Distribution")
      distributionGrid
      if selectedDistribution?.supportsDesktop == true {
        SectionLabel(text: "Desktop").padding(.top, Space.m)
        desktopChoice
      }
    }
  }

  /// Balanced rows of up to five distributions, each dynamically stretching
  /// evenly across the full column width so there is never trailing empty gap.
  private var distributionGrid: some View {
    let distributions = listedDistributions
    let links = flavour.externalTargets
    let tileCount = distributions.count + links.count
    let rows = Layout.rows(count: tileCount, maxPerRow: Layout.tilesPerRow)
    let columnsPerRow = rows.first?.count ?? 1
    return VStack(alignment: .leading, spacing: Layout.tileSpacing) {
      ForEach(rows, id: \.first) { row in
        HStack(spacing: Layout.tileSpacing) {
          ForEach(row, id: \.self) { index in
            if index < distributions.count {
              distributionTile(distributions[index], index: index)
            } else {
              externalTile(links[index - distributions.count], index: index)
            }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    // Arrow keys move the choice like a radio group, a row at a time for
    // up and down.
    .onMoveCommand { direction in
      let step =
        switch direction {
        case .left: -1
        case .right: 1
        case .up: -columnsPerRow
        case .down: columnsPerRow
        @unknown default: 0
        }
      let current =
        focusedTile
        ?? distributions.firstIndex(where: { $0.distribution == selection.distribution }) ?? 0
      let next = current + step
      guard step != 0, (0..<tileCount).contains(next) else { return }
      // Reaching a link only focuses it; opening it takes a click or Space.
      if next < distributions.count { select(distributions[next]) }
      focusedTile = next
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Distribution")
  }

  private func distributionTile(
    _ distribution: DistributionDescriptor, index: Int
  ) -> some View {
    SelectionCard(
      selected: selection.distribution == distribution.distribution,
      label: Self.tileAccessibilityLabel(for: distribution)
    ) {
      tapTile(distribution)
    } content: {
      VStack(spacing: Space.xs) {
        // The logo where its terms allow one, else the monogram.
        TargetLogo(target: distribution, size: Layout.monogramSize)
          .padding(.bottom, Space.xxs)
        // Never truncated or shrunk: the tile is sized for the longest name,
        // and the layout tests measure every name against it.
        Text(distribution.shortTitle).font(InstallerTheme.label)
          .lineLimit(1).fixedSize()
          .chooserFrame("tile-title-\(index)", to: onLayoutFrame)
      }
      .padding(.horizontal, Space.s)
      .frame(maxWidth: .infinity)
      .frame(height: Layout.tileHeight)
    }
    .accessibilityValue(Self.tileAccessibilityValue(for: distribution))
    .focused($focusedTile, equals: index)
    .chooserFrame("tile-\(index)", to: onLayoutFrame)
  }

  /// A system with its own installer: the tile opens its page and leaves the
  /// choice, the disk and the downloads alone.
  private func externalTile(_ link: ExternalTarget, index: Int) -> some View {
    let note = link.note(chip: device.chip)
    let explanation = link.explanation(chip: device.chip)
    return SelectionCard(selected: false, label: link.target.shortTitle) {
      openURL(link.page)
    } content: {
      VStack(spacing: Space.xxs) {
        TargetLogo(target: link.target, size: Layout.monogramSize)
          .padding(.bottom, Space.xxs)
        HStack(spacing: Space.xs) {
          Text(link.target.shortTitle).font(InstallerTheme.label)
          Image(systemName: "arrow.up.forward").font(InstallerTheme.caption)
            .foregroundStyle(.secondary)
        }
        .lineLimit(1).fixedSize()
        .chooserFrame("tile-title-\(index)", to: onLayoutFrame)
        Text(note).font(InstallerTheme.caption).foregroundStyle(.secondary)
          .lineLimit(1).minimumScaleFactor(0.8)
      }
      .padding(.horizontal, Space.s)
      .frame(maxWidth: .infinity)
      .frame(height: Layout.tileHeight)
    }
    .help(explanation)
    .accessibilityValue(explanation)
    .accessibilityHint("Opens \(link.site) in your browser")
    .accessibilityAddTraits(.isLink)
    .focused($focusedTile, equals: index)
    .chooserFrame("tile-\(index)", to: onLayoutFrame)
  }

  /// VoiceOver's label starts with the name the tile shows, so voice control
  /// matches what is on screen.
  nonisolated static func tileAccessibilityLabel(for distribution: DistributionDescriptor)
    -> String
  {
    distribution.shortTitle
  }

  /// The installation's full name, read after the tile's name.
  nonisolated static func tileAccessibilityValue(for distribution: DistributionDescriptor)
    -> String
  {
    distribution.title
  }

  @ViewBuilder private var desktopChoice: some View {
    let desktops = selectedDistribution?.desktops ?? []
    if desktops.count == 1, let desktop = desktops.first {
      // Nothing to choose: one row names the desktop instead of a lone card.
      HStack(spacing: Space.s) {
        Image(systemName: "macwindow").foregroundStyle(.secondary)
          .accessibilityHidden(true)
        Text(desktop.title).font(InstallerTheme.label)
        Text(desktop.blurb).font(InstallerTheme.caption)
          .foregroundStyle(.secondary)
      }
      .lineLimit(1)
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .combine)
      .chooserFrame("desktop-only", to: onLayoutFrame)
    } else {
      // Desktop cards stretch evenly across the full column width regardless
      // of whether a distribution offers 2, 3, or more desktops.
      let rows = Layout.rows(count: desktops.count, maxPerRow: Layout.desktopColumns)
      VStack(alignment: .leading, spacing: Space.m) {
        ForEach(rows, id: \.first) { row in
          HStack(alignment: .top, spacing: Layout.desktopCardSpacing) {
            ForEach(row, id: \.self) { index in
              let desktop = desktops[index]
              SelectionCard(
                selected: selection.desktop == desktop.desktop,
                label: desktop.title + ", " + desktop.blurb
              ) {
                selection.desktop = desktop.desktop
              } content: {
                VStack(alignment: .leading, spacing: Space.xs) {
                  DesktopPreview(desktop: desktop).clipShape(RoundedRectangle(cornerRadius: 9))
                  Text(desktop.title).font(InstallerTheme.label).lineLimit(1)
                  Text(desktop.blurb).font(InstallerTheme.caption)
                    .foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(Space.s)
                .frame(maxWidth: .infinity, alignment: .leading)
              }
              .focused($focusedDesktop, equals: desktop.desktop)
              .chooserFrame("desktop-\(desktop.desktop.rawValue)", to: onLayoutFrame)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .onMoveCommand { direction in
        let focused = focusedDesktop ?? selection.desktop
        guard let current = desktops.firstIndex(where: { $0.desktop == focused }) else { return }
        let next =
          switch direction {
          case .left: current - 1
          case .right: current + 1
          default: current
          }
        guard next != current, desktops.indices.contains(next) else { return }
        selection.desktop = desktops[next].desktop
        focusedDesktop = desktops[next].desktop
      }
      .accessibilityElement(children: .contain)
      .accessibilityLabel("Desktop")
    }
  }

  /// The distribution's trademark notice, with its markdown links live.
  static func notice(for distribution: DistributionDescriptor) -> AttributedString {
    let markdown = distribution.noticeMarkdown
    return (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown)
  }
}

/// One choice in a group of mutually exclusive cards: a button with the
/// selected trait, the accent border and checkmark when chosen, and a keyboard
/// focus ring that follows the card's rounded shape.
private struct SelectionCard<Content: View>: View {
  let selected: Bool
  let label: String
  let action: () -> Void
  @ViewBuilder var content: () -> Content

  var body: some View {
    Button(action: action) {
      SelectionCardChrome(selected: selected, content: content)
    }
    .buttonStyle(.plain)
    // The chrome draws a ring on the card's shape instead of the system's
    // rectangle around the button's bounds.
    .focusEffectDisabled()
    .accessibilityLabel(label).accessibilityAddTraits(selected ? .isSelected : [])
  }
}

private struct SelectionCardChrome<Content: View>: View {
  let selected: Bool
  @ViewBuilder var content: () -> Content
  @Environment(\.isFocused) private var focused
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var hovered = false
  private let shape = RoundedRectangle(cornerRadius: InstallerTheme.cardRadius)

  var body: some View {
    content()
      .background(flavour.palette.surface.color, in: shape)
      .overlay {
        shape.strokeBorder(
          selected
            ? flavour.palette.accent.color
            : (hovered
              ? Color.primary.opacity(0.25)
              : (contrast == .increased
                ? flavour.palette.strongBorder.color : flavour.palette.border.color)),
          lineWidth: selected ? 2 : (contrast == .increased ? 1.5 : 1))
      }
      .overlay {
        if focused {
          RoundedRectangle(cornerRadius: InstallerTheme.cardRadius + 3)
            .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3)
            .padding(-3)
            .accessibilityHidden(true)
        }
      }
      .contentShape(shape)
      .onHover { hovered = $0 }
      .animation(reduceMotion ? nil : .easeOut(duration: InstallerMotion.fast), value: hovered)
  }
}

extension View {
  fileprivate func chooserFrame(_ id: String, to report: ((String, CGRect) -> Void)?)
    -> some View
  {
    onGeometryChange(for: CGRect.self) {
      $0.frame(in: .named(DistributionChooserLayout.coordinateSpace))
    } action: {
      report?(id, $0)
    }
  }
}

struct BrandImage: View {
  let name: String
  var subdirectory: String?
  init(_ name: String, in subdirectory: String? = nil) {
    self.name = name
    self.subdirectory = subdirectory
  }
  var body: some View {
    if let url = InstallerResources.png(name, in: subdirectory),
      let image = NSImage(contentsOf: url)
    {
      Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
    }
  }
}

struct AuroraMark: View {
  var body: some View { BrandImage("AuroraLogo").accessibilityLabel("Aurora") }
}

/// Quiet muted-gray return link placed beneath the chooser's desktop cards.
private struct SubtleBackLinkStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    SubtleBackLinkBody(configuration: configuration)
  }
}

private struct SubtleBackLinkBody: View {
  let configuration: ButtonStyleConfiguration
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.isEnabled) private var isEnabled
  @State private var hovered = false

  var body: some View {
    configuration.label
      .font(Font.callout.weight(.medium))
      .foregroundStyle(
        hovered && isEnabled
          ? flavour.palette.text.color : flavour.palette.secondaryText.color
      )
      .opacity(configuration.isPressed ? 0.7 : 1)
      .contentShape(Rectangle())
      .contentShape(.focusEffect, RoundedRectangle(cornerRadius: 4, style: .continuous))
      .pointerStyle(isEnabled ? .link : .default)
      .onHover { hovered = $0 }
  }
}
