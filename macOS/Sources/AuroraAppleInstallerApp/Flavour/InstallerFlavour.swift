import AuroraAppleInstallerTrustCore
import SwiftUI

// MARK: - Install targets

/// What kind of system a target is. Only Linux distributions install today;
/// the core types name a target, never a distribution, so another family
/// (a Windows target with its own image, boot and stub needs) can plug in.
enum InstallTargetFamily: String, Sendable {
  case linux
  case windows
}

/// One thing the installer can put on a Mac, as the screens show it.
protocol InstallTarget: Sendable {
  /// The stable id flavours list targets by.
  var targetID: String { get }
  var family: InstallTargetFamily { get }
  /// The name on the chooser, the Space title and the summary.
  var displayName: String { get }
  /// A few words under the name in a list.
  var summary: String? { get }
  /// One or two sentences on a featured card.
  var pitch: String? { get }
  /// A PNG under `Resources/DistributionLogos/`, or nil for the monogram.
  var logoResource: String? { get }
  var monogram: String { get }
  /// Whether the Encryption option starts on.
  var encryptsByDefault: Bool { get }
  var offersDesktopChoice: Bool { get }
}

extension DistributionDescriptor: InstallTarget {
  var targetID: String { id }
  var family: InstallTargetFamily { .linux }
  var displayName: String { shortTitle }
  var logoResource: String? { logo }
  var offersDesktopChoice: Bool { supportsDesktop }
}

// MARK: - Steps

/// The screens of the flow, in order. A flavour lists the ones it has.
enum InstallerFlowStep: String, Sendable, CaseIterable {
  /// The chooser, or a single-target flavour's welcome.
  case choose
  /// How much space the new system gets.
  case space
  /// Ready to install: the summary, its Change links and the install options.
  case review
  case install
  /// One restart to finish.
  case restart
  case done
}

/// One segment of the step bar and the screens it covers.
struct StepBarItem: Sendable, Equatable {
  let title: String
  let steps: [InstallerFlowStep]
}

enum StepBarStyle: Sendable {
  /// "Choose", in the text style.
  case plain
  /// "01 welcome", lower case in a monospaced face.
  case numberedMono
}

/// An option a flavour keeps off screen and toggles with a Command-key
/// shortcut, confirmed by a toast.
struct HiddenOption: Sendable, Equatable {
  enum Kind: Sendable, Equatable {
    case encryption
  }
  let kind: Kind
  /// Pressed with Command.
  let key: Character
}

// MARK: - Artwork

/// The pieces a flavour may draw itself. Every member has a default, so a
/// flavour overrides only what it brings.
protocol FlavourArtwork: Sendable {
  /// The masthead's product name, or nil to set it in the title style.
  @MainActor func mastheadTitle(_ productName: String) -> AnyView?
  /// A single-target flavour's first screen, or nil for the standard one.
  @MainActor func welcome(target: any InstallTarget, onContinue: @escaping () -> Void)
    -> AnyView?
  /// The picture over the Installing title.
  @MainActor func installing() -> AnyView
  /// The picture over the Finish / Done title, or nil for the standard marks.
  @MainActor func doneMark() -> AnyView?
  /// A mark in every footer ("Powered by Aurora"), or nil.
  @MainActor func footerMark() -> AnyView?
  /// A card above About's Legal button ("Built on Aurora"), or nil.
  @MainActor func aboutCard() -> AnyView?
}

extension FlavourArtwork {
  @MainActor func mastheadTitle(_ productName: String) -> AnyView? { nil }
  @MainActor func welcome(target: any InstallTarget, onContinue: @escaping () -> Void)
    -> AnyView?
  { nil }
  @MainActor func installing() -> AnyView { AnyView(InstallingCanary()) }
  @MainActor func doneMark() -> AnyView? { nil }
  @MainActor func footerMark() -> AnyView? { nil }
  @MainActor func aboutCard() -> AnyView? { nil }
}

/// Aurora's own artwork: the defaults.
struct StandardArtwork: FlavourArtwork {}

/// A link About shows under the version: Website, GitHub, Licences.
struct FlavourLink: Sendable, Equatable, Identifiable {
  let title: String
  let url: URL
  var id: String { title }
}

/// A system on the choose page that has its own installer elsewhere. Its tile
/// opens that page in the browser; this app never installs it.
struct ExternalTarget: Sendable, Identifiable {
  let target: DistributionDescriptor
  let page: URL
  /// The page's name as the tile shows it.
  let site: String
  /// Chip names the page is known to list, and the ones to leave out again.
  let listedChips: [String]
  let unlistedChips: [String]
  /// Chips that only the system's edge version supports.
  let edgeChips: [String]
  /// Chips the edge version is getting, but doesn't list yet.
  let comingChips: [String]
  /// Chips the page lists, but whose Macs can fail to start until the system
  /// has taken a fix.
  let waitingChips: [String]
  var id: String { target.targetID }

  /// Their list changes without this app, so an unknown Mac is only told that
  /// it may be missing.
  func note(chip: String?) -> String {
    if let chip, Self.names(waitingChips, chip) { return "Please wait on this Mac" }
    guard let chip, !Self.names(listedChips, chip) || unlistedChips.contains(chip) else {
      return "Opens \(site)"
    }
    if Self.names(edgeChips, chip) { return "Choose the edge version" }
    return Self.names(comingChips, chip) ? "Being added to edge" : "May not list this Mac yet"
  }

  /// The note as a full sentence, for the tooltip and VoiceOver.
  func explanation(chip: String?) -> String {
    if let chip, Self.names(waitingChips, chip) {
      return "\(target.shortTitle) from \(site) can stop at the logo on this Mac. "
        + "Please wait until it has the fix."
    }
    if let chip, Self.names(edgeChips, chip) {
      return "On this Mac, choose \(target.shortTitle)’s edge version"
    }
    if let chip, Self.names(comingChips, chip) {
      return "\(target.shortTitle) is adding this Mac to its edge version. "
        + "Look at \(site) for the current state."
    }
    return note(chip: chip)
  }

  /// "Apple M4" also names the M4 Pro and Max, but not an M40.
  private static func names(_ chips: [String], _ chip: String) -> Bool {
    chips.contains { chip == $0 || chip.hasPrefix($0 + " ") }
  }
}

// MARK: - The flavour

/// One front end of the installer: branding plus configuration. The flow,
/// the engine and every component are shared; a flavour is this value and
/// its assets (docs/making-a-flavour.md). The build picks one with
/// `AURORA_FLAVOUR` (see Package.swift); previews and the screenshot tests
/// set `\.installerFlavour` to draw either.
struct InstallerFlavour: Sendable, Identifiable {
  enum Name: String, Sendable, CaseIterable {
    case aurora
    case omarchy
  }

  let id: Name
  /// The window title, the masthead and About.
  let productName: String
  /// The masthead's and About's mark: a PNG in the app's resources.
  let logo: String
  let logoSubdirectory: String?
  let palette: InstallerPalette
  /// About's one line.
  let tagline: String
  let website: URL
  let sourceCode: URL
  /// About's credit line, or nil.
  let credit: String?
  /// About's links, in order.
  let aboutLinks: [FlavourLink]
  /// The targets on offer, by `targetID`, in the order shown. Nil: every
  /// installable registry entry in registry order. An id this build can't
  /// install is left out.
  let targetOrder: [String]?
  /// Alternate targets reachable besides `featuredTarget`. Nil means every
  /// other installable target is reachable; an empty array gates off the
  /// distribution picker everywhere (Welcome, Developer mode, menus, saved
  /// state).
  let alternates: [String]?
  /// The hero card's target, preselected. Nil, or a target this build
  /// can't install: no hero; the list is the first screen.
  let featuredTarget: String?
  /// The hero card's last line.
  let featuredNote: String?
  /// Systems shown as links after the targets, and never offered as targets.
  var externalTargets: [ExternalTarget] = []
  let steps: [InstallerFlowStep]
  let stepBar: [StepBarItem]
  let stepBarStyle: StepBarStyle
  /// The Release Channel menu and the masthead's channel pill.
  let showsChannels: Bool
  let allowsDeveloperMode: Bool
  let hiddenOptions: [HiddenOption]
  /// Where a later version will look for updates; nil: the release
  /// descriptor bundled with the app, as today.
  let updateFeed: URL?
  let artwork: any FlavourArtwork

  /// The flavour this build was compiled as.
  static var current: InstallerFlavour {
    #if AURORA_FLAVOUR_OMARCHY
      .omarchy
    #else
      .aurora
    #endif
  }

  static func named(_ name: Name) -> InstallerFlavour {
    switch name {
    case .aurora: .aurora
    case .omarchy: .omarchy
    }
  }

  /// This flavour as Developer mode draws it: the palette's developer
  /// colour in place of the accent, everything else unchanged.
  var inDeveloperMode: InstallerFlavour {
    InstallerFlavour(
      id: id, productName: productName, logo: logo, logoSubdirectory: logoSubdirectory,
      palette: palette.developerMode, tagline: tagline, website: website,
      sourceCode: sourceCode, credit: credit, aboutLinks: aboutLinks, targetOrder: targetOrder,
      alternates: alternates, featuredTarget: featuredTarget, featuredNote: featuredNote,
      externalTargets: externalTargets, steps: steps, stepBar: stepBar, stepBarStyle: stepBarStyle,
      showsChannels: showsChannels,
      allowsDeveloperMode: allowsDeveloperMode, hiddenOptions: hiddenOptions,
      updateFeed: updateFeed, artwork: artwork)
  }

  /// The same flavour with another step bar: Developer mode's tasks have
  /// their own steps.
  func withStepBar(_ items: [StepBarItem]) -> InstallerFlavour {
    InstallerFlavour(
      id: id, productName: productName, logo: logo, logoSubdirectory: logoSubdirectory,
      palette: palette, tagline: tagline, website: website, sourceCode: sourceCode,
      credit: credit, aboutLinks: aboutLinks, targetOrder: targetOrder, alternates: alternates,
      featuredTarget: featuredTarget, featuredNote: featuredNote,
      externalTargets: externalTargets, steps: steps, stepBar: items,
      stepBarStyle: stepBarStyle, showsChannels: showsChannels,
      allowsDeveloperMode: allowsDeveloperMode, hiddenOptions: hiddenOptions,
      updateFeed: updateFeed, artwork: artwork)
  }

  /// Whether this flavour allows picking among multiple distributions.
  /// False when `alternates` is empty (e.g. Omarchy Mac Installer).
  var allowsDistributionPicker: Bool {
    guard let alternates else { return true }
    return !alternates.isEmpty
  }

  /// Whether the review screen shows an on-screen encryption switch.
  /// False when encryption is a hidden keyboard shortcut (Omarchy: ⌘E).
  var showsVisibleEncryptionOption: Bool {
    !hiddenOptions.contains { $0.kind == .encryption }
  }

  /// Forces `selection` onto this flavour's sole target whenever the
  /// distribution picker is gated off, so saved state, menus, or Developer
  /// mode can never reach another distribution.
  func clampSelection(
    _ selection: AuroraInstallationSelection,
    registry: [DistributionDescriptor] = DistributionRegistry.all
  ) -> AuroraInstallationSelection {
    guard !allowsDistributionPicker else { return selection }
    let allowedID = featuredTarget ?? targetOrder?.first
    if let allowedID,
      let descriptor = registry.first(where: { $0.targetID == allowedID })
    {
      return AuroraInstallationSelection(descriptor)
    }
    return selection
  }

  func has(_ step: InstallerFlowStep) -> Bool { steps.contains(step) }

  /// The step bar segment a screen belongs to.
  func stepBarIndex(for step: InstallerFlowStep) -> Int? {
    stepBar.firstIndex { $0.steps.contains(step) }
  }

  /// The offered targets from what the build can install, in this flavour's
  /// order, the featured target first. A flavour with a distribution picker
  /// offers only what `installable` lists: a featured target this build
  /// can't install is left out, so it is never the hero card and never an
  /// install that is bound to fail. A single-target flavour offers its own
  /// target from its own say-so; the Omarchy flavour always builds with
  /// Omarchy enabled (Package.swift).
  func offered(
    from installable: [DistributionDescriptor],
    registry: [DistributionDescriptor] = DistributionRegistry.all
  ) -> [DistributionDescriptor] {
    var pool = withoutExternalTargets(installable)
    guard allowsDistributionPicker else {
      if let featuredTarget, !pool.contains(where: { $0.targetID == featuredTarget }),
        let entry = registry.first(where: { $0.targetID == featuredTarget })
      {
        pool.insert(entry, at: 0)
      }
      let soleID = featuredTarget ?? targetOrder?.first
      if let soleID, let sole = pool.first(where: { $0.targetID == soleID }) {
        return [sole]
      }
      return []
    }
    guard let targetOrder else {
      guard let featuredTarget,
        let index = pool.firstIndex(where: { $0.targetID == featuredTarget })
      else { return pool }
      let featured = pool.remove(at: index)
      return [featured] + pool
    }
    return targetOrder.compactMap { id in pool.first { $0.targetID == id } }
  }

  /// What is left once the systems this flavour only links to are gone.
  func withoutExternalTargets(_ targets: [DistributionDescriptor]) -> [DistributionDescriptor] {
    targets.filter { target in !externalTargets.contains { $0.id == target.targetID } }
  }

  /// The hero card's entry, when it is on offer.
  func featured(in offered: [DistributionDescriptor]) -> DistributionDescriptor? {
    guard let featuredTarget else { return nil }
    return offered.first { $0.targetID == featuredTarget }
  }

  /// Whether the flavour offers exactly one target and so shows a welcome
  /// instead of a chooser.
  func isSingleTarget(_ offered: [DistributionDescriptor]) -> Bool { offered.count == 1 }
}

extension InstallerFlavour {
  private static func url(_ string: String) -> URL { URL(string: string)! }

  /// Aurora Installer: every distribution Aurora publishes. Omarchy has its own
  /// installer for these Macs, so its tile opens Omarchy's download page.
  static let aurora = InstallerFlavour(
    id: .aurora,
    productName: "Aurora Installer",
    logo: "AuroraLogo", logoSubdirectory: nil,
    palette: .aurora,
    tagline: "Linux on your Apple silicon Mac, set up in a few clicks.",
    website: url("https://aurorasilicon.org"),
    sourceCode: url("https://github.com/aurora-silicon/aurora-installer"),
    credit: nil,
    aboutLinks: [
      FlavourLink(title: "Website", url: url("https://aurorasilicon.org")),
      FlavourLink(title: "GitHub", url: url("https://github.com/aurora-silicon/aurora-installer")),
      FlavourLink(
        title: "Licences",
        url: url("https://github.com/aurora-silicon/aurora-installer/blob/main/LICENSE")),
    ],
    targetOrder: nil,
    alternates: nil,
    featuredTarget: nil,
    featuredNote: nil,
    externalTargets: [
      ExternalTarget(
        target: .omarchy, page: url("https://omarchy.org/#install"), site: "omarchy.org",
        listedChips: ["Apple M1", "Apple M2", "Apple M3", "Apple A18 Pro"],
        unlistedChips: ["Apple M3 Ultra"],
        edgeChips: ["Apple M4"], comingChips: ["Apple M5", "Apple M6"],
        waitingChips: ["Apple A18 Pro"])
    ],
    steps: [.choose, .space, .review, .install, .restart, .done],
    stepBar: [
      StepBarItem(title: "Choose", steps: [.choose]),
      StepBarItem(title: "Space", steps: [.space]),
      StepBarItem(title: "Install", steps: [.review, .install]),
      StepBarItem(title: "Finish", steps: [.restart, .done]),
    ],
    stepBarStyle: .plain,
    showsChannels: true,
    allowsDeveloperMode: true,
    hiddenOptions: [],
    updateFeed: nil,
    artwork: StandardArtwork())

  /// Omarchy Mac Installer: Omarchy only (empty alternates: no distro picker
  /// anywhere), Omarchy's brand, compact Field/Value review table; Command-E
  /// turns encryption off or on (default on).
  static let omarchy = InstallerFlavour(
    id: .omarchy,
    productName: "Omarchy Mac Installer",
    logo: "omarchy", logoSubdirectory: "DistributionLogos",
    palette: .omarchy,
    tagline: "Beautiful, Fun & Agentic Linux by DHH",
    website: url("https://omarchy.org"),
    sourceCode: url("https://github.com/aurora-silicon/aurora-installer"),
    credit: "Made with ♥ by Omarchy Team M & The Community",
    aboutLinks: [
      FlavourLink(title: "GitHub", url: url("https://github.com/aurora-silicon/omarchy-mac")),
      FlavourLink(
        title: "Licences",
        url: url("https://github.com/aurora-silicon/omarchy-mac/blob/main/LICENSE")),
    ],
    targetOrder: ["omarchy"],
    alternates: [],
    featuredTarget: "omarchy",
    featuredNote: nil,
    steps: [.choose, .space, .review, .install, .restart, .done],
    stepBar: [
      StepBarItem(title: "Welcome", steps: [.choose]),
      StepBarItem(title: "Space", steps: [.space]),
      StepBarItem(title: "Install", steps: [.review, .install]),
      StepBarItem(title: "Finish", steps: [.restart, .done]),
    ],
    stepBarStyle: .numberedMono,
    showsChannels: false,
    allowsDeveloperMode: true,
    hiddenOptions: [HiddenOption(kind: .encryption, key: "e")],
    updateFeed: nil,
    artwork: OmarchyArtwork())
}

private struct InstallerFlavourKey: EnvironmentKey {
  static let defaultValue: InstallerFlavour = .current
}

extension EnvironmentValues {
  /// The flavour the screens draw. The app uses `InstallerFlavour.current`;
  /// previews and the screenshot tests set either.
  var installerFlavour: InstallerFlavour {
    get { self[InstallerFlavourKey.self] }
    set { self[InstallerFlavourKey.self] = newValue }
  }
}
