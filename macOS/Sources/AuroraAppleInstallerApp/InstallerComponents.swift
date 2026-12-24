import AppKit
import AuroraInstallerUXCore
import SwiftUI

// MARK: - Building blocks

struct NativeSpinner: NSViewRepresentable {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.controlSize) private var controlSize

  func makeNSView(context: Context) -> NSProgressIndicator {
    let view = NSProgressIndicator()
    view.style = .spinning
    view.isIndeterminate = true
    view.usesThreadedAnimation = true
    return view
  }

  func updateNSView(_ view: NSProgressIndicator, context: Context) {
    view.controlSize = isSmall ? .small : .regular
    view.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
    view.startAnimation(nil)
  }

  func sizeThatFits(
    _ proposal: ProposedViewSize, nsView: NSProgressIndicator, context: Context
  ) -> CGSize? {
    let side = isSmall ? 16.0 : 32.0
    return CGSize(width: side, height: side)
  }

  static func dismantleNSView(_ view: NSProgressIndicator, coordinator: ()) {
    view.stopAnimation(nil)
  }

  private var isSmall: Bool { controlSize == .small || controlSize == .mini }
}

struct DiskBar: View {
  let macOSBytes: UInt64
  let auroraBytes: UInt64
  var unallocatedBytes: UInt64 = 0
  var otherAllocatedBytes: UInt64 = 0
  var macOSSpaceCaution: String?
  /// When set, the divider between the segments is draggable and reports the
  /// Aurora share of the disk (0...1) as it moves.
  var onAdjustAuroraFraction: ((Double) -> Void)?
  /// Called once when the drag ends, with the final Aurora share.
  var onCommitAuroraFraction: ((Double) -> Void)?
  /// While set, the divider is drawn but drags are ignored (a re-plan is in
  /// flight). Keeping the handle on screen avoids it flashing off and on.
  var isFrozen = false

  var body: some View {
    GeometryReader { geometry in
      let total = max(
        1,
        Double(macOSBytes) + Double(auroraBytes) + Double(unallocatedBytes)
          + Double(otherAllocatedBytes))
      let width = geometry.size.width
      let auroraWidth = width * Double(auroraBytes) / total
      ZStack(alignment: .leading) {
        HStack(spacing: 0) {
          segment(
            name: "macOS", bytes: macOSBytes,
            width: width * Double(macOSBytes) / total,
            background: macOSSpaceCaution == nil
              ? InstallerTheme.track : InstallerTheme.caution.opacity(0.2),
            foreground: InstallerTheme.secondaryText)
          if otherAllocatedBytes > 0 {
            segment(
              name: "Other", bytes: otherAllocatedBytes,
              width: width * Double(otherAllocatedBytes) / total,
              background: InstallerTheme.secondaryText.opacity(0.25),
              foreground: InstallerTheme.secondaryText)
          }
          if unallocatedBytes > 0 {
            segment(
              name: "Free", bytes: unallocatedBytes,
              width: width * Double(unallocatedBytes) / total,
              background: InstallerTheme.track.opacity(0.4),
              foreground: InstallerTheme.secondaryText)
          }
          segment(
            name: "Aurora", bytes: auroraBytes, width: auroraWidth,
            background: InstallerTheme.accent, foreground: InstallerTheme.accentText)
        }
        .clipShape(RoundedRectangle(cornerRadius: InstallerTheme.cardRadius))
        if onAdjustAuroraFraction != nil {
          Image(systemName: "arrow.left.and.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.primary.opacity(0.7))
            .accessibilityHidden(true)
            .frame(width: 26, height: 34)
            .background(
              .regularMaterial, in: RoundedRectangle(cornerRadius: InstallerTheme.controlRadius)
            )
            .overlay(
              RoundedRectangle(cornerRadius: InstallerTheme.controlRadius).strokeBorder(
                .white.opacity(0.35), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
            .offset(x: min(max(0, width - auroraWidth - 13), width - 26))
        }
      }
      .contentShape(Rectangle())
      .gesture(
        DragGesture(minimumDistance: 0)
          .onChanged { value in
            guard !isFrozen else { return }
            let x = min(max(0, value.location.x), width)
            onAdjustAuroraFraction?(1 - Double(x / max(1, width)))
          }
          .onEnded { value in
            guard !isFrozen else { return }
            let x = min(max(0, value.location.x), width)
            onCommitAuroraFraction?(1 - Double(x / max(1, width)))
          },
        including: onAdjustAuroraFraction == nil ? .none : .all
      )
    }
    .frame(height: 54)
    .accessibilityElement(children: .combine)
    .accessibilityLabel("Disk space")
    .accessibilityValue(
      "macOS \(PlainLanguage.bytes(macOSBytes)), Aurora \(PlainLanguage.bytes(auroraBytes)), free \(PlainLanguage.bytes(unallocatedBytes))"
        + (otherAllocatedBytes > 0
          ? ", other storage \(PlainLanguage.bytes(otherAllocatedBytes))" : "")
        + (macOSSpaceCaution.map { ". " + $0 } ?? "")
    )
    .accessibilityAdjustableAction { direction in
      guard !isFrozen else { return }
      let total = max(
        1,
        Double(macOSBytes) + Double(auroraBytes) + Double(unallocatedBytes)
          + Double(otherAllocatedBytes))
      let change: Double
      switch direction {
      case .increment: change = 1_000_000_000
      case .decrement: change = -1_000_000_000
      @unknown default: return
      }
      onCommitAuroraFraction?(min(1, max(0, (Double(auroraBytes) + change) / total)))
    }
  }

  private func segment(
    name: String,
    bytes: UInt64,
    width: CGFloat,
    background: Color,
    foreground: Color
  ) -> some View {
    ZStack {
      background
      if width >= 68 {
        Text(name)
          .font(InstallerTheme.detail.weight(.medium))
          .foregroundStyle(foreground)
          .lineLimit(1)
          .padding(.horizontal, Space.s)
      }
    }
    .frame(width: max(0, width))
  }
}

struct ProgressTrack: View {
  let fraction: Double?
  var height: CGFloat = 6
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.installerArtworkSettled) private var settled
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    GeometryReader { proxy in
      let width = max(1, proxy.size.width)
      ZStack(alignment: .leading) {
        Capsule().fill(flavour.palette.raised.color)
        if let fraction {
          let clamped = min(1, max(0, fraction))
          Capsule()
            .fill(
              LinearGradient(
                colors: flavour.palette.gradient.map(\.color), startPoint: .leading,
                endPoint: .trailing)
            )
            .frame(width: clamped > 0 ? max(height, width * clamped) : 0)
            .animation(
              reduceMotion ? nil : .easeOut(duration: InstallerMotion.standard), value: clamped)
        } else {
          indeterminateBar(width: width)
        }
      }
      .clipShape(Capsule())
      .overlay {
        if contrast == .increased {
          Capsule().strokeBorder(flavour.palette.strongBorder.color, lineWidth: 1)
        }
      }
    }
    .frame(height: height)
    .accessibilityElement()
    .accessibilityLabel("Progress")
    .accessibilityValue(
      fraction.map { "\(Int((min(1, max(0, $0)) * 100).rounded())) percent" } ?? "In progress")
  }

  @ViewBuilder
  private func indeterminateBar(width: CGFloat) -> some View {
    let animated = !reduceMotion && !settled
    TimelineView(.animation(minimumInterval: 1 / 60, paused: !animated)) { context in
      let segmentWidth = max(height * 3, width * 0.34)
      let phase: Double =
        animated
        ? context.date.timeIntervalSinceReferenceDate
          .truncatingRemainder(dividingBy: 1.5) / 1.5
        : 0.45
      let travel = width + segmentWidth
      let offset = CGFloat(phase) * travel - segmentWidth
      let accent = flavour.palette.accent.color
      Capsule()
        .fill(
          LinearGradient(
            colors: [accent.opacity(0.2), accent, accent.opacity(0.2)],
            startPoint: .leading, endPoint: .trailing)
        )
        .frame(width: segmentWidth)
        .offset(x: offset)
    }
  }
}

struct RecoveryStepRow: View {
  let step: RecoveryStep

  var body: some View {
    HStack(alignment: .center, spacing: Space.m) {
      Text("\(step.number)")
        .font(InstallerTheme.numeral)
        .foregroundStyle(InstallerTheme.accentText)
        .frame(width: 24, height: 24)
        .background(Circle().fill(InstallerTheme.accent))
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: Space.xxs) {
        Text(step.title)
          .font(InstallerTheme.heading)
        if let detail = step.detail {
          Text(detail)
            .auroraHelpText()
        }
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, Space.m)
    .padding(.vertical, Space.s + Space.xxs)
    .background(
      RoundedRectangle(cornerRadius: InstallerTheme.cardRadius)
        .fill(InstallerTheme.card)
    )
    .overlay(
      RoundedRectangle(cornerRadius: InstallerTheme.cardRadius)
        .strokeBorder(InstallerTheme.separator, lineWidth: 1)
    )
    .accessibilityElement(children: .combine)
    .accessibilityLabel(Text("Step \(step.number). \(step.title)"))
  }
}

/// A warning the user must read: an icon, primary-colour text and a tinted
/// background. Orange text alone fails contrast in the light appearance.
struct CautionCallout: View {
  let text: String
  var systemImage = "exclamationmark.triangle.fill"

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
      Image(systemName: systemImage)
        .foregroundStyle(InstallerTheme.caution)
        .accessibilityHidden(true)
      Text(text)
        .font(InstallerTheme.detail)
        .foregroundStyle(InstallerTheme.text)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, Space.m)
    .padding(.vertical, Space.s)
    .background(
      RoundedRectangle(cornerRadius: InstallerTheme.controlRadius)
        .fill(InstallerTheme.caution.opacity(0.10))
    )
    .accessibilityElement(children: .combine)
    .accessibilityLabel(Text("Warning: \(text)"))
  }
}

private struct InstallerDrawsBorderedButtonsKey: EnvironmentKey {
  static let defaultValue = false
}

extension EnvironmentValues {
  /// Kept for the screenshot harness, which sets it: the installer's own
  /// button style draws the same in an offscreen render and in the window.
  var installerDrawsBorderedButtons: Bool {
    get { self[InstallerDrawsBorderedButtonsKey.self] }
    set { self[InstallerDrawsBorderedButtonsKey.self] = newValue }
  }
}

/// Unified installer buttons shared visually with Stage 2's RecoveryStyledButton:
/// solid accent fill for primary actions (always coloured, even when inactive),
/// clean elevated neutral for secondary actions, and red-tinted neutral for
/// destructive actions.
struct AuroraButtonChrome: ViewModifier {
  var prominent = false

  @ViewBuilder func body(content: Content) -> some View {
    content.buttonStyle(InstallerButtonStyle(role: prominent ? .primary : .secondary))
  }
}

extension View {
  func auroraPrimaryButton(size: ControlSize = .large) -> some View {
    controlSize(size).modifier(AuroraButtonChrome(prominent: true))
  }
  func auroraSecondaryButton(size: ControlSize = .large) -> some View {
    controlSize(size).modifier(AuroraButtonChrome(prominent: false))
  }
  func auroraDangerButton(size: ControlSize = .large) -> some View {
    controlSize(size).buttonStyle(InstallerButtonStyle(role: .destructive))
  }
}

struct PreparationStatusPanel: View {
  @Environment(\.installerFlavour) private var flavour

  var body: some View {
    VStack(spacing: Space.l) {
      VStack(spacing: Space.xs) {
        Text(PlainLanguage.inspectingHeadline)
          .font(InstallerTheme.title)
          .foregroundStyle(flavour.palette.text.color)
          .accessibilityAddTraits(.isHeader)
        Text("Reading disk layout and system details…")
          .font(InstallerTheme.body)
          .foregroundStyle(flavour.palette.secondaryText.color)
      }
      ProgressTrack(fraction: nil)
        .frame(maxWidth: 280)
    }
    .frame(maxWidth: .infinity)
    .accessibilityElement(children: .combine)
  }
}
