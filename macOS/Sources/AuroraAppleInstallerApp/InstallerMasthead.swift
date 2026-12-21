import AuroraAppleInstallerTrustCore
import AuroraDesignTokens
import AuroraInstallerUXCore
import SwiftUI

struct MacHeaderDisplay {
  let name: String
  let chip: String?
  let symbol: String
  let powerButtonGuide: MacPowerButtonGuide
  let deviceIdentifier: String?

  static let simulationDeviceIdentifier = "apple,j700"

  static let unknown = MacHeaderDisplay(
    name: "Mac", chip: nil, symbol: "desktopcomputer", powerButtonGuide: .generic,
    deviceIdentifier: nil)
  static let simulation = MacHeaderDisplay(
    name: "MacBook Neo", chip: "Apple A18 Pro", symbol: "laptopcomputer",
    powerButtonGuide: .notebook, deviceIdentifier: simulationDeviceIdentifier)

  /// The glyph for a Mac named by its family: the same SF Symbol, by the
  /// same rule, as Recovery's masthead (`AuroraDesign.MachineGlyph`).
  static func symbol(forMachine name: String) -> String {
    AuroraDesign.MachineGlyph.symbol(forMachine: name)
  }

  static func inspect(isSimulation: Bool) -> MacHeaderDisplay {
    if isSimulation { return .simulation }
    guard let identity = try? AppleSiliconHostInspector().inspectIdentity() else { return .unknown }
    let family = MacModelNames.entry(for: identity.deviceIdentifier)?.family
    let symbol = Self.symbol(forMachine: family ?? "Mac")
    return MacHeaderDisplay(
      name: family ?? "Mac", chip: identity.chip, symbol: symbol,
      powerButtonGuide: MacPowerButtonGuide(
        deviceIdentifier: identity.deviceIdentifier, modelIdentifier: identity.model),
      deviceIdentifier: identity.deviceIdentifier)
  }
}

/// Every page's header: the flavour's mark and name with the channel in a
/// pill, and this Mac at the right (its glyph, name and chip).
struct InstallerMasthead: View {
  /// The selection on screen. The masthead names the installer, not the
  /// distribution; VoiceOver hears the distribution from the page title.
  var distribution: AuroraDistribution? = nil
  let device: MacHeaderDisplay
  var channel: ReleaseChannel? = nil
  /// The plan on screen is a Reset or boot loader update, which names its
  /// channel whichever it is.
  var existingInstallation = false
  private static let markSpacing: CGFloat = 12
  private static let markSize: CGFloat = CGFloat(AuroraDesign.Size.mastheadMark)
  /// AuroraLogo.png's artwork starts 164 of 1024 pixels in; pulling the mark
  /// left by that margin puts the visible logo on the page column's edge.
  private static let markInset = markSize * 164 / 1024

  /// Set while Developer mode is on; see `developerModeTurnOff`.
  @Environment(\.developerModeTurnOff) private var developerModeTurnOff
  @Environment(\.installerFlavour) private var flavour
  /// The Developer mode badge's distance below the title row.
  static let badgeSpacing: CGFloat = Space.s
  /// The badge starts where the title's text does, under it.
  static let badgeIndent = markSize + markSpacing - markInset

  var body: some View {
    titleRow
  }

  private var channelLabel: String? {
    guard flavour.showsChannels else { return nil }
    return PlainLanguage.mastheadChannelLabel(channel, existingInstallation: existingInstallation)
  }

  private var titleRow: some View {
    HStack(spacing: Space.l) {
      HStack(spacing: Self.markSpacing) {
        // A flavour's own title carries its own mark; draw the logo once.
        let custom = flavour.artwork.mastheadTitle(flavour.productName)
        if custom == nil {
          // The name next to it already says it; VoiceOver reads it once.
          BrandImage(flavour.logo, in: flavour.logoSubdirectory)
            .frame(width: Self.markSize, height: Self.markSize)
            .accessibilityHidden(true)
        }
        Group {
          if let custom {
            custom
          } else {
            Text(flavour.productName)
              .font(
                .system(
                  size: CGFloat(AuroraDesign.Typography.mastheadTitle.size), weight: .semibold)
              )
          }
        }
        .lineLimit(1)
        .accessibilityAddTraits(.isHeader)
        if let channelLabel {
          // A long title truncates before the channel name does.
          Text(channelLabel)
            .font(.system(size: CGFloat(AuroraDesign.Typography.pill.size), weight: .medium))
            .foregroundStyle(flavour.palette.secondaryText.color)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .overlay(
              Capsule(style: .continuous).strokeBorder(flavour.palette.strongBorder.color)
            )
            .lineLimit(1)
            .fixedSize()
            .accessibilityLabel("Channel: \(channelLabel)")
        }
        if let developerModeTurnOff {
          DeveloperModeBadge(onTurnOff: developerModeTurnOff)
            .fixedSize()
        }
      }
      .padding(.leading, flavour.id == .aurora ? -Self.markInset : 0)
      Spacer(minLength: Space.l)
      MachineIdentity(device: device)
    }
    .foregroundStyle(flavour.palette.text.color)
  }
}

/// This Mac at the masthead's right: its family's glyph, its name over its
/// chip.
struct MachineIdentity: View {
  let device: MacHeaderDisplay
  @Environment(\.installerFlavour) private var flavour

  static let glyphBox = CGFloat(AuroraDesign.MachineGlyph.box)
  static let glyphPointSize = CGFloat(AuroraDesign.MachineGlyph.pointSize)
  static let glyphSpacing = CGFloat(AuroraDesign.MachineGlyph.spacing)

  /// `AuroraDesign.MachineGlyph.weight` as a SwiftUI weight.
  static var glyphWeight: Font.Weight {
    switch AuroraDesign.MachineGlyph.weight {
    case .light: .light
    case .regular: .regular
    case .medium: .medium
    case .semibold: .semibold
    case .bold: .bold
    }
  }

  var body: some View {
    HStack(spacing: Self.glyphSpacing) {
      // Recovery draws the same symbol at the same size and weight.
      Image(systemName: device.symbol)
        .font(
          .system(size: Self.glyphPointSize, weight: Self.glyphWeight)
        )
        .frame(width: Self.glyphBox, height: Self.glyphBox)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 1) {
        Text(device.name).font(Font.callout.weight(.semibold))
        if let chip = device.chip {
          Text(chip).font(InstallerTheme.caption)
            .foregroundStyle(flavour.palette.secondaryText.color)
        }
      }
    }
    .lineLimit(1)
    .fixedSize(horizontal: true, vertical: false)
    .accessibilityElement(children: .combine)
  }
}

private struct DeveloperModeTurnOffKey: EnvironmentKey {
  static var defaultValue: (() -> Void)? { nil }
}

extension EnvironmentValues {
  /// Turns Developer mode off. `nil` while Developer mode is off; while it is
  /// on, every masthead shows the Developer mode badge with this action.
  var developerModeTurnOff: (() -> Void)? {
    get { self[DeveloperModeTurnOffKey.self] }
    set { self[DeveloperModeTurnOffKey.self] = newValue }
  }
}
