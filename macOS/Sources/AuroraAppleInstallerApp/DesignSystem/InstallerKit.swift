import AppKit
import AuroraAppleInstallerTrustCore
import SwiftUI

// The shared pieces every screen is made of. A flavour changes their
// colours through `\.installerFlavour`, never their shape.

/// Motion timings: quick feedback, step changes, and the slow loops.
enum InstallerMotion {
  static let fast = 0.12
  static let standard = 0.24
  /// The page change: a short crossfade with a small slide.
  static func page(reduceMotion: Bool) -> Animation? {
    reduceMotion ? .easeInOut(duration: 0.15) : .easeInOut(duration: standard)
  }
  static func pageTransition(reduceMotion: Bool) -> AnyTransition {
    reduceMotion
      ? .opacity
      : .asymmetric(
        insertion: .opacity.combined(with: .offset(x: 16)),
        removal: .opacity.combined(with: .offset(x: -16)))
  }
}

/// A rounded panel on the window: the summary, the disk card, a hero.
struct InstallerCard<Content: View>: View {
  var padding: CGFloat = Space.l + Space.xs
  var radius: CGFloat = 14
  @ViewBuilder var content: () -> Content
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    content()
      .padding(padding)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: radius, style: .continuous)
          .fill(flavour.palette.surface.color)
      )
      .overlay(
        RoundedRectangle(cornerRadius: radius, style: .continuous)
          .strokeBorder(
            contrast == .increased
              ? flavour.palette.strongBorder.color : flavour.palette.border.color,
            lineWidth: contrast == .increased ? 1.5 : 1)
      )
  }
}

/// A small upper-case label: "macOS keeps", "Customise your install".
struct SectionLabel: View {
  let text: String
  var accent = false
  @Environment(\.installerFlavour) private var flavour

  var body: some View {
    Text(text.uppercased())
      .font(Font.caption.weight(.bold))
      .tracking(0.6)
      .foregroundStyle(
        accent ? flavour.palette.accent.color : flavour.palette.secondaryText.color
      )
      .accessibilityLabel(text)
  }
}

/// One of a few mutually exclusive presets: Light, Balanced, Half.
struct PresetChip: View {
  let title: String
  let selected: Bool
  let action: () -> Void
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorSchemeContrast) private var contrast
  @State private var hovered = false

  var body: some View {
    Button(action: action) {
      Text(title)
        .font(Font.caption.weight(.semibold))
        .padding(.horizontal, 11).padding(.vertical, 5)
        .foregroundStyle(
          selected ? flavour.palette.accent.color : flavour.palette.secondaryText.color
        )
        .background(
          Capsule(style: .continuous).fill(
            selected
              ? flavour.palette.accent.color.opacity(0.14)
              : (hovered && isEnabled ? flavour.palette.raised.color : .clear))
        )
        .overlay(
          Capsule(style: .continuous).strokeBorder(
            selected ? flavour.palette.accent.color : flavour.palette.strongBorder.color,
            lineWidth: selected || contrast == .increased ? 1.5 : 1)
        )
        .contentShape(Capsule(style: .continuous))
    }
    .buttonStyle(.plain)
    .contentShape(.focusEffect, Capsule(style: .continuous))
    .onHover { hovered = $0 }
    .animation(reduceMotion ? nil : .easeOut(duration: InstallerMotion.fast), value: hovered)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

/// One install option: a title, optional detail line, and a native switch.
struct OptionToggleRow: View {
  let title: String
  var detail: String? = nil
  @Binding var isOn: Bool
  @Environment(\.installerFlavour) private var flavour

  var body: some View {
    Toggle(isOn: $isOn) {
      VStack(alignment: .leading, spacing: Space.xxs) {
        Text(title).font(Font.body.weight(.semibold))
          .foregroundStyle(flavour.palette.text.color)
        if let detail, !detail.isEmpty {
          Text(detail).font(InstallerTheme.caption)
            .foregroundStyle(flavour.palette.secondaryText.color)
            .lineLimit(1)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .toggleStyle(.switch)
    .tint(flavour.palette.accent.color)
  }
}

/// Consistent two-line callout card for both neutral info notes (e.g.
/// "Password needed") and caution banners (e.g. "Experimental on this Mac").
struct InstallerNoticeCard<BodyContent: View>: View {
  enum Tone {
    case neutral
    case caution
  }

  let tone: Tone
  let systemImage: String
  let title: String
  @ViewBuilder var content: () -> BodyContent
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.colorSchemeContrast) private var contrast

  private var surface: Color {
    switch tone {
    case .neutral: flavour.palette.surface.color
    case .caution: flavour.palette.noticeSurface.color
    }
  }

  private var border: Color {
    switch tone {
    case .neutral:
      contrast == .increased ? flavour.palette.strongBorder.color : flavour.palette.border.color
    case .caution:
      flavour.palette.noticeBorder.color
    }
  }

  private var iconTint: Color {
    switch tone {
    case .neutral: flavour.palette.secondaryText.color
    case .caution: InstallerTheme.caution
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: Space.xs) {
      HStack(spacing: Space.s) {
        Image(systemName: systemImage)
          .imageScale(.small)
          .foregroundStyle(iconTint)
          .accessibilityHidden(true)
        Text(title)
          .font(InstallerTheme.detail.weight(.semibold))
          .foregroundStyle(flavour.palette.text.color)
      }
      content()
        .font(InstallerTheme.caption)
        .foregroundStyle(flavour.palette.secondaryText.color)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, Space.l)
    .padding(.vertical, Space.m)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: InstallerTheme.cardRadius, style: .continuous)
        .fill(surface)
    )
    .overlay(
      RoundedRectangle(cornerRadius: InstallerTheme.cardRadius, style: .continuous)
        .strokeBorder(border, lineWidth: contrast == .increased ? 1.5 : 1)
    )
    .accessibilityElement(children: .contain)
  }
}

/// A distribution's (or any target's) mark: its logo where its terms allow
/// one, else a neutral monogram. Every place that shows a target draws this:
/// the chooser's tiles and Also available chips, the hero card, Ready to
/// install and Done. In the dark appearance a `<logo>-dark` PNG, when the
/// logo has one, replaces the logo; a `@2x` PNG beside either is its Retina
/// rendition.
struct TargetLogo: View {
  let target: any InstallTarget
  var size: CGFloat = 34
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.colorScheme) private var colorScheme

  static let subdirectory = "DistributionLogos"

  var body: some View {
    Group {
      if let name = target.logoResource,
        let image = Self.image(name, dark: colorScheme == .dark)
      {
        Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
      } else {
        Text(target.monogram)
          .font(.system(size: size * 0.42, weight: .bold, design: .rounded))
          .foregroundStyle(flavour.palette.secondaryText.color)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
              .fill(flavour.palette.raised.color)
          )
      }
    }
    .frame(width: size, height: size)
    .accessibilityHidden(true)
  }

  /// The logo's image for the appearance, with its `@2x` rendition when
  /// there is one; nil when the resource is missing.
  static func image(_ name: String, dark: Bool) -> NSImage? {
    let resolved =
      dark && InstallerResources.png(name + "-dark", in: subdirectory) != nil
      ? name + "-dark" : name
    guard let url = InstallerResources.png(resolved, in: subdirectory),
      let image = NSImage(contentsOf: url)
    else { return nil }
    if let retinaURL = InstallerResources.png(resolved + "@2x", in: subdirectory),
      let retina = NSImageRep(contentsOf: retinaURL)
    {
      retina.size = image.size
      image.addRepresentation(retina)
    }
    return image
  }
}

/// A short confirmation at the bottom of the window ("Encryption on"),
/// announced to VoiceOver. It covers nothing the person needs and leaves on
/// its own.
struct InstallerToast: View {
  let text: String
  @Environment(\.installerFlavour) private var flavour

  var body: some View {
    Text(text)
      .font(Font.callout.weight(.semibold))
      .foregroundStyle(flavour.palette.onPrimary.color)
      .padding(.horizontal, Space.l).padding(.vertical, Space.s + Space.xxs)
      .background(Capsule().fill(flavour.palette.primary.color))
      .shadow(color: flavour.palette.primary.color.opacity(0.4), radius: 14, y: 6)
      .accessibilityAddTraits(.isStaticText)
  }
}

/// Soft ambient brand glow at the top of the window that fades seamlessly into
/// pure white/black with no visible edge. Breathes gently once on screen
/// transitions (still at rest, with Reduce Motion, or in settled renders).
struct InstallerBackdrop: View {
  var strength: Double = 1
  var transitionID: String? = nil
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.installerArtworkSettled) private var settled
  @Environment(\.colorScheme) private var colorScheme
  @State private var breath: Double = 0
  @State private var breathTask: Task<Void, Never>?

  var body: some View {
    GeometryReader { proxy in
      if !reduceTransparency {
        let baseColor = flavour.palette.glow.first?.color ?? flavour.palette.accent.color
        let peak =
          flavour.palette.glowOpacity * strength * (colorScheme == .dark ? 1.0 : 0.72)
          * (1.0 + 0.45 * breath)
        let height = min(max(proxy.size.height * 0.50, 260), 380)
        Rectangle()
          .fill(
            EllipticalGradient(
              stops: [
                .init(color: baseColor.opacity(peak), location: 0.0),
                .init(color: baseColor.opacity(peak * 0.58), location: 0.24),
                .init(color: baseColor.opacity(peak * 0.22), location: 0.52),
                .init(color: baseColor.opacity(peak * 0.06), location: 0.76),
                .init(color: .clear, location: 1.0),
              ],
              center: UnitPoint(x: 0.5, y: -0.06),
              startRadiusFraction: 0.0,
              endRadiusFraction: 0.94 + 0.08 * breath
            )
          )
          .frame(width: proxy.size.width, height: height)
          .position(x: proxy.size.width / 2, y: height / 2)
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
    .onAppear { breatheOnce() }
    .onChange(of: transitionID) { _, _ in breatheOnce() }
    .onDisappear { breathTask?.cancel() }
  }

  private func breatheOnce() {
    guard !reduceMotion, !settled else { return }
    breathTask?.cancel()
    withAnimation(.easeInOut(duration: 0.55)) { breath = 1 }
    breathTask = Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(550))
      guard !Task.isCancelled else { return }
      withAnimation(.easeInOut(duration: 0.75)) { breath = 0 }
    }
  }
}

#Preview("Kit") {
  VStack(alignment: .leading, spacing: 20) {
    InstallerCard {
      VStack(alignment: .leading, spacing: 12) {
        SectionLabel(text: "macOS keeps")
        HStack {
          PresetChip(title: "Light", selected: false) {}
          PresetChip(title: "Balanced", selected: true) {}
          PresetChip(title: "Half", selected: false) {}
        }
        OptionToggleRow(title: "Encrypt Linux", isOn: .constant(false))
      }
    }
    HStack {
      TargetLogo(target: DistributionDescriptor.fedora)
      TargetLogo(target: DistributionDescriptor.omarchy)
    }
    InstallerToast(text: "Encryption on")
  }
  .padding(40)
  .frame(width: 600)
  .background(InstallerBackdrop())
  .background(InstallerTheme.window)
}
