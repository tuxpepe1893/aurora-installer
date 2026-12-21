// Shared installer design tokens. Plain Swift with no imports, compiled by
// BOTH the macOS Stage 1 installer (SwiftUI) and the Recovery Stage 2 /
// Stub Upgrader app (AppKit) so every stage shares one exact visual language.

/// Colours, sizes, type, motion and shared words shared by Stage 1, Stage 2,
/// and the Stub/Aura Upgrader.
public enum AuroraDesign {
  /// Which front end the installer presents: all distributions, or Omarchy only.
  public enum Flavour: String, CaseIterable, Sendable {
    case aurora, omarchy
  }

  /// The appearance Stage 1 ran in, passed to Stage 2 through install-config.
  public enum Appearance: String, CaseIterable, Sendable {
    case dark, light
  }

  /// An sRGB colour: 0xRRGGBB and an opacity.
  public struct Colour: Equatable, Sendable {
    public let rgb: UInt32
    public let alpha: Double

    public init(_ rgb: UInt32, alpha: Double = 1) {
      self.rgb = rgb
      self.alpha = alpha
    }

    public var red: Double { Double((rgb >> 16) & 0xFF) / 255 }
    public var green: Double { Double((rgb >> 8) & 0xFF) / 255 }
    public var blue: Double { Double(rgb & 0xFF) / 255 }
  }

  /// One colour per appearance.
  public struct Pair: Equatable, Sendable {
    public let light: Colour
    public let dark: Colour

    public init(_ light: UInt32, _ dark: UInt32) {
      self.light = Colour(light)
      self.dark = Colour(dark)
    }

    public init(light: Colour, dark: Colour) {
      self.light = light
      self.dark = dark
    }

    public func colour(dark isDark: Bool) -> Colour { isDark ? dark : light }
  }

  /// Every colour a screen uses. Views never name a hex value.
  public struct Palette: Equatable, Sendable {
    /// Window background (pure white in light, pure black in dark).
    public var background: Pair
    /// Cards, sheets and info boxes.
    public var surface: Pair
    /// Card and window borders.
    public var border: Pair
    public var text: Pair
    /// Running secondary text.
    public var secondaryText: Pair
    /// Labels of steps that are not current, footnotes.
    public var tertiaryText: Pair
    /// Lede paragraphs on centred pages.
    public var ledeText: Pair
    /// Field labels.
    public var fieldLabel: Pair
    public var field: Pair
    public var fieldBorder: Pair
    /// Primary button fill and the focused field border.
    public var accent: Pair
    /// Label on an accent fill.
    public var onAccent: Pair
    /// Accent used as text: links, the Omarchy wordmark's "/mac".
    public var accentText: Pair
    /// The flow: done steps and progress fill (clean accent, no rainbow).
    public var flowStart: Pair
    public var flowMid: Pair
    public var flowEnd: Pair
    /// Step bar segments not reached yet.
    public var stepTrack: Pair
    /// Progress bar track.
    public var progressTrack: Pair
    public var secondaryFill: Pair
    public var secondaryBorder: Pair
    /// Ring of a checklist row not reached yet, channel pill border.
    public var pendingRing: Pair
    /// The "+" between the marks on the done page.
    public var joiner: Pair
    /// Error badge: symbol, fill and border.
    public var danger: Pair
    public var dangerFill: Pair
    public var dangerBorder: Pair
    /// Developer mode badge fill and label.
    public var developer: Pair
    public var onDeveloper: Pair
    /// Opacity of the soft glow at the top of the window (dark, light).
    public var glowStrength: Pair
  }

  public static func palette(_ flavour: Flavour) -> Palette {
    switch flavour {
    case .aurora: return aurora
    case .omarchy: return omarchy
    }
  }

  public static let aurora = Palette(
    background: Pair(0xFFFFFF, 0x000000),
    surface: Pair(0xF7F8FA, 0x111113),
    border: Pair(0xE2E5EB, 0x26262B),
    text: Pair(0x111114, 0xF5F5F7),
    secondaryText: Pair(0x5A606B, 0x98989F),
    tertiaryText: Pair(0x767D8A, 0x6E6E75),
    ledeText: Pair(0x424854, 0xB8BAC2),
    fieldLabel: Pair(0x2C3038, 0xD2D4DC),
    field: Pair(0xFFFFFF, 0x0A0A0C),
    fieldBorder: Pair(0xC8CDD6, 0x3A3A42),
    accent: Pair(0x007AFF, 0x0A84FF),
    onAccent: Pair(0xFFFFFF, 0xFFFFFF),
    accentText: Pair(0x0066D6, 0x409CFF),
    flowStart: Pair(0x007AFF, 0x0A84FF),
    flowMid: Pair(0x007AFF, 0x0A84FF),
    flowEnd: Pair(0x007AFF, 0x0A84FF),
    stepTrack: Pair(0xE2E5EB, 0x26262B),
    progressTrack: Pair(0xECEEF2, 0x1C1C20),
    secondaryFill: Pair(0xECEEF2, 0x1C1C20),
    secondaryBorder: Pair(0xC8CDD6, 0x3A3A42),
    pendingRing: Pair(0xC8CDD6, 0x3A3A42),
    joiner: Pair(0x98A1B0, 0x5B606B),
    danger: Pair(0xD93025, 0xFF453A),
    dangerFill: Pair(0xFDECEA, 0x241416),
    dangerBorder: Pair(0xF5C2C0, 0x4E2428),
    developer: Pair(0xFF9500, 0xFF9F0A),
    onDeveloper: Pair(0xFFFFFF, 0xFFFFFF),
    glowStrength: Pair(
      light: Colour(0xFFFFFF, alpha: 0.65), dark: Colour(0xFFFFFF, alpha: 1)))

  public static let omarchy = Palette(
    background: Pair(0xFFFFFF, 0x000000),
    surface: Pair(0xF7F8FA, 0x111113),
    border: Pair(0xE2E5EB, 0x26262B),
    text: Pair(0x111114, 0xF5F5F7),
    secondaryText: Pair(0x5A606B, 0x98989F),
    tertiaryText: Pair(0x767D8A, 0x6E6E75),
    ledeText: Pair(0x424854, 0xB8BAC2),
    fieldLabel: Pair(0x2C3038, 0xD2D4DC),
    field: Pair(0xFFFFFF, 0x0A0A0C),
    fieldBorder: Pair(0xC8CDD6, 0x3A3A42),
    accent: Pair(0x3E7F1C, 0x8BCF5A),
    onAccent: Pair(0xFFFFFF, 0x0B120C),
    accentText: Pair(0x3E7F1C, 0x8BCF5A),
    flowStart: Pair(0x3E7F1C, 0x6FB23F),
    flowMid: Pair(0x6FB23F, 0x8BCF5A),
    flowEnd: Pair(0x3E7F1C, 0x6FB23F),
    stepTrack: Pair(0xE2E5EB, 0x26262B),
    progressTrack: Pair(0xECEEF2, 0x1C1C20),
    secondaryFill: Pair(0xECEEF2, 0x1C1C20),
    secondaryBorder: Pair(0xC8CDD6, 0x3A3A42),
    pendingRing: Pair(0xC8CDD6, 0x3A3A42),
    joiner: Pair(0x98A1B0, 0x5B606B),
    danger: Pair(0xD93025, 0xFF453A),
    dangerFill: Pair(0xFCEBEE, 0x241417),
    dangerBorder: Pair(0xF5C2C0, 0x4E2428),
    developer: Pair(0xFF9500, 0xFF9F0A),
    onDeveloper: Pair(0xFFFFFF, 0xFFFFFF),
    glowStrength: Pair(
      light: Colour(0xFFFFFF, alpha: 0.65), dark: Colour(0xFFFFFF, alpha: 1)))

  /// Spacing scale (points).
  public enum Space {
    public static let xxs: Double = 2
    public static let xs: Double = 4
    public static let s: Double = 8
    public static let m: Double = 12
    public static let l: Double = 16
    public static let xl: Double = 24
    public static let xxl: Double = 32
    /// Window side margin; masthead, content and footer share it.
    public static let margin: Double = 40
    /// Window top to the masthead row (clears macOS traffic lights cleanly).
    public static let mastheadTop: Double = 44
    /// Masthead to the step bar.
    public static let stepBarTop: Double = 16
    /// Step bar segment to its label, and between segments.
    public static let stepGap: Double = 6
    /// Field label to field.
    public static let labelGap: Double = 6
  }

  /// Fixed sizes (points).
  public enum Size {
    public static let windowWidth: Double = 840
    public static let windowHeight: Double = 680
    public static let windowMinWidth: Double = 800
    public static let windowMinHeight: Double = 580
    /// Widest running text.
    public static let textWidth: Double = 540
    /// Widest field.
    public static let fieldWidth: Double = 420
    public static let fieldHeight: Double = 38
    public static let mastheadHeight: Double = 40
    public static let mastheadMark: Double = 36
    public static let omarchyMastheadMark: Double = 38
    public static let stepBarHeight: Double = 4
    public static let progressHeight: Double = 6
    public static let checklistDot: Double = 18
    public static let checklistRing: Double = 1.75
    public static let buttonHeight: Double = 36
    public static let buttonMinWidth: Double = 92
    public static let primaryPadding: Double = 22
    public static let secondaryPadding: Double = 18
    public static let doneMark: Double = 60
    public static let issueBadge: Double = 44
    public static let sheetWidth: Double = 440
    public static let wideSheetWidth: Double = 520
  }

  public enum Radius {
    public static let window: Double = 14
    public static let card: Double = 12
    public static let control: Double = 8
    public static let bar: Double = 3
    public static let omarchyBar: Double = 2
  }

  public enum Weight: Equatable, Sendable {
    case light, regular, medium, semibold, bold
  }

  /// This Mac's glyph at the masthead's right. Both stages draw the same SF
  /// Symbol at the same size and weight, in a square box, beside the Mac's
  /// name and chip.
  public enum MachineGlyph {
    /// The symbol's point size: the system's title 2 size.
    public static let pointSize: Double = 17
    public static let weight: Weight = .light
    /// The square the symbol is centred in.
    public static let box: Double = 30
    /// Between the glyph and the name and chip.
    public static let spacing: Double = Space.m

    /// The SF Symbol for a Mac named by its family or full product name
    /// ("MacBook Pro", "MacBook Pro (14-inch, M4 Pro, 2024)", "Mac mini").
    public static func symbol(forMachine name: String) -> String {
      if name.hasPrefix("MacBook") { return "laptopcomputer" }
      if name.hasPrefix("Mac mini") { return "macmini" }
      if name.hasPrefix("Mac Studio") { return "macstudio" }
      return "desktopcomputer"
    }
  }

  /// A text style: size, weight, whether it is monospaced, letter spacing.
  public struct TextStyle: Equatable, Sendable {
    public let size: Double
    public let weight: Weight
    public var monospaced = false
    /// Extra space between letters, in points.
    public var tracking: Double = 0

    public init(size: Double, weight: Weight, monospaced: Bool = false, tracking: Double = 0) {
      self.size = size
      self.weight = weight
      self.monospaced = monospaced
      self.tracking = tracking
    }
  }

  public enum Typography {
    public static let pageTitle = TextStyle(size: 26, weight: .bold, tracking: -0.45)
    public static let doneTitle = TextStyle(size: 32, weight: .bold, tracking: -0.60)
    public static let sheetTitle = TextStyle(size: 17, weight: .semibold)
    public static let mastheadTitle = TextStyle(size: 19, weight: .semibold)
    public static let omarchyWordmark = TextStyle(size: 18, weight: .bold, monospaced: true)
    public static let lede = TextStyle(size: 15, weight: .regular)
    public static let body = TextStyle(size: 14, weight: .regular)
    public static let emphasis = TextStyle(size: 14, weight: .semibold)
    public static let fieldLabel = TextStyle(size: 13, weight: .medium)
    public static let field = TextStyle(size: 14, weight: .regular)
    public static let checklist = TextStyle(size: 13, weight: .regular)
    public static let checklistCurrent = TextStyle(size: 13, weight: .semibold)
    public static let detail = TextStyle(size: 12, weight: .regular)
    public static let stepLabel = TextStyle(size: 12, weight: .medium)
    public static let omarchyStepLabel = TextStyle(size: 11, weight: .regular, monospaced: true)
    public static let pill = TextStyle(size: 14, weight: .medium)
    public static let machineName = TextStyle(size: 13, weight: .semibold)
    public static let machineChip = TextStyle(size: 12, weight: .regular)
    public static let cardValue = TextStyle(size: 15, weight: .semibold)
    public static let primaryButton = TextStyle(size: 14, weight: .semibold)
    public static let secondaryButton = TextStyle(size: 14, weight: .medium)
    public static let link = TextStyle(size: 13, weight: .medium)
    public static let joiner = TextStyle(size: 24, weight: .regular)
    public static let technical = TextStyle(size: 11, weight: .regular, monospaced: true)
  }

  /// Durations in seconds; one easing curve.
  public enum Motion {
    public static let fast = 0.12
    public static let standard = 0.24
    public static let pageFade = 0.22
    public static let celebrate = 0.6
    public static let shimmerPeriod = 2.4
    /// Cubic Bézier control points (0.2, 0, 0, 1).
    public static let easing: (Double, Double, Double, Double) = (0.2, 0, 0, 1)
    public static let hoverLighten = 0.06
    public static let pressDarken = 0.10
    public static let disabledOpacity = 0.45
    /// No neon glow halo under primary buttons.
    public static let primaryGlowOpacity = 0.0
    public static let primaryGlowRadius = 0.0
    public static let primaryGlowOffset = 0.0
  }

  /// Words both stages share.
  public enum Copy {
    /// The four steps, in order. Stage 2 is always on the last one.
    public static func steps(_ flavour: Flavour) -> [String] {
      switch flavour {
      case .aurora: return ["Choose", "Space", "Install", "Finish"]
      case .omarchy: return ["Welcome", "Space", "Install", "Finish"]
      }
    }

    /// How the step bar writes a step: Omarchy numbers them in lower case.
    public static func stepLabel(_ flavour: Flavour, index: Int) -> String {
      let name = steps(flavour)[index]
      switch flavour {
      case .aurora: return name
      case .omarchy:
        return (index < 9 ? "0" : "") + String(index + 1) + " " + name.lowercased()
      }
    }

    /// What VoiceOver reads for the step bar.
    public static func stepAccessibility(_ flavour: Flavour, index: Int) -> String {
      let all = steps(flavour)
      return "Step \(index + 1) of \(all.count), \(all[index])"
    }

    public static func productName(_ flavour: Flavour) -> String {
      switch flavour {
      case .aurora: return "Aurora Installer"
      case .omarchy: return "Omarchy Mac Installer"
      }
    }

    /// The Omarchy masthead wordmark: name, then the accent suffix.
    public static let omarchyWordmark = ("omarchy", "/mac")

    /// What gets installed when install-config doesn't name it.
    public static func defaultSystemName(_ flavour: Flavour) -> String {
      switch flavour {
      case .aurora: return "Aurora"
      case .omarchy: return "Omarchy"
      }
    }

    /// The channel pill's text, or nil for the stable channel.
    public static func channelLabel(_ channel: String?) -> String? {
      guard let channel, !channel.isEmpty, channel.lowercased() != "stable" else { return nil }
      return channel.prefix(1).uppercased() + channel.dropFirst().lowercased()
    }
  }
}
