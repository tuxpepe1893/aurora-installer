import AppKit

/// AppKit adapter for `AuroraDesign`: dynamic colours, fonts and layer helpers.
/// Uses only Objective-C AppKit API, which the Recovery stub provides without
/// a Swift AppKit overlay.
enum AuroraStyle {
  /// Set once at launch from install-config (or a preview flag), before any
  /// view is made. Colours read it each time they resolve.
  static var flavour: AuroraDesign.Flavour = .aurora

  static var palette: AuroraDesign.Palette { AuroraDesign.palette(flavour) }

  /// A colour that follows the view's appearance and the current flavour.
  static func color(_ token: KeyPath<AuroraDesign.Palette, AuroraDesign.Pair>) -> NSColor {
    NSColor(name: nil) { appearance in
      let pair = AuroraDesign.palette(flavour)[keyPath: token]
      return nsColor(pair.colour(dark: isDark(appearance)))
    }
  }

  static func isDark(_ appearance: NSAppearance) -> Bool {
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
  }

  static func nsColor(_ colour: AuroraDesign.Colour) -> NSColor {
    NSColor(
      srgbRed: CGFloat(colour.red), green: CGFloat(colour.green), blue: CGFloat(colour.blue),
      alpha: CGFloat(colour.alpha))
  }

  /// The token resolved for one appearance, for a layer.
  static func cgColor(
    _ token: KeyPath<AuroraDesign.Palette, AuroraDesign.Pair>, in appearance: NSAppearance,
    alpha: Double = 1
  ) -> CGColor {
    let colour = palette[keyPath: token].colour(dark: isDark(appearance))
    return nsColor(colour).withAlphaComponent(CGFloat(colour.alpha * alpha)).cgColor
  }

  /// Any colour (dynamic or not) resolved for a view's appearance. Never cache
  /// the result: resolve again when the appearance changes.
  static func resolve(_ color: NSColor, in appearance: NSAppearance) -> CGColor {
    var resolved = color.cgColor
    appearance.performAsCurrentDrawingAppearance { resolved = color.cgColor }
    return resolved
  }

  static func font(_ style: AuroraDesign.TextStyle) -> NSFont {
    let weight = fontWeight(style.weight)
    let size = CGFloat(style.size)
    return style.monospaced
      ? .monospacedSystemFont(ofSize: size, weight: weight)
      : .systemFont(ofSize: size, weight: weight)
  }

  static func attributes(
    _ style: AuroraDesign.TextStyle, color: NSColor, alignment: NSTextAlignment = .left
  ) -> [NSAttributedString.Key: Any] {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = alignment
    paragraph.lineBreakMode = .byWordWrapping
    // The mockups' running text uses a line height of about 1.5.
    if style.size <= 15 { paragraph.lineHeightMultiple = 1.12 }
    var result: [NSAttributedString.Key: Any] = [
      .font: font(style), .foregroundColor: color, .paragraphStyle: paragraph,
    ]
    // NSNumber, not a boxed CGFloat: CGFloat's metadata is in the Swift
    // CoreFoundation overlay, which the macOS 13.5 Recovery stub lacks.
    if style.tracking != 0 { result[.kern] = NSNumber(value: Double(style.tracking)) }
    return result
  }

  static func text(
    _ string: String, _ style: AuroraDesign.TextStyle, color: NSColor,
    alignment: NSTextAlignment = .left
  ) -> NSAttributedString {
    NSAttributedString(
      string: string, attributes: attributes(style, color: color, alignment: alignment))
  }

  /// A wrapping label in one text style.
  static func label(
    _ string: String, _ style: AuroraDesign.TextStyle, color: NSColor,
    alignment: NSTextAlignment = .left, width: Double? = nil
  ) -> NSTextField {
    let field = NSTextField(labelWithString: string)
    field.font = font(style)
    field.textColor = color
    field.alignment = alignment
    field.lineBreakMode = .byWordWrapping
    field.maximumNumberOfLines = 0
    field.translatesAutoresizingMaskIntoConstraints = false
    if style.tracking != 0 {
      field.attributedStringValue = text(string, style, color: color, alignment: alignment)
    }
    if let width {
      field.preferredMaxLayoutWidth = CGFloat(width)
      field.widthAnchor.constraint(lessThanOrEqualToConstant: CGFloat(width)).isActive = true
    }
    return field
  }

  /// Reduce Motion, read live.
  static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

  static var easing: CAMediaTimingFunction {
    let (a, b, c, d) = AuroraDesign.Motion.easing
    return CAMediaTimingFunction(
      controlPoints: Float(a), Float(b), Float(c), Float(d))
  }

  static func fontWeight(_ weight: AuroraDesign.Weight) -> NSFont.Weight {
    switch weight {
    case .light: return .light
    case .regular: return .regular
    case .medium: return .medium
    case .semibold: return .semibold
    case .bold: return .bold
    }
  }

  /// An SF Symbol, or nil where the system lacks it (callers show words only).
  static func symbol(_ name: String, label: String) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: label)
  }
}

/// A view that paints its layer from the palette and repaints whenever its
/// appearance, size or state changes. Subclasses override `paint(_:)`, which
/// runs with the view's appearance current, so dynamic colours resolve right.
class AuroraLayerView: NSView {
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .onSetNeedsDisplay
    translatesAutoresizingMaskIntoConstraints = false
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

  override var wantsUpdateLayer: Bool { true }

  override func updateLayer() {
    guard let layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    effectiveAppearance.performAsCurrentDrawingAppearance { self.paint(layer) }
    CATransaction.commit()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }

  override func layout() {
    super.layout()
    needsDisplay = true
  }

  /// Sets the layer's colours and sublayer frames. The appearance is current.
  func paint(_ layer: CALayer) {}

  func cg(
    _ token: KeyPath<AuroraDesign.Palette, AuroraDesign.Pair>, alpha: Double = 1
  ) -> CGColor {
    AuroraStyle.cgColor(token, in: effectiveAppearance, alpha: alpha)
  }
}
