import AppKit

// The window chrome and page parts shared by every screen, after the 12-01
// mockups: backdrop glow, masthead, step bar, progress bar, checklist rows,
// fields and info cards. Colours resolve per appearance in `paint(_:)`.

/// The window background with a silky top-centered ambient glow matching
/// Stage 1's `InstallerBackdrop`. Fades seamlessly into pure black/white with
/// no visible edge, and breathes gently once on stage transitions.
final class RecoveryBackdrop: AuroraLayerView {
  private let glow = CAGradientLayer()
  /// The done page's slightly warmer ambient lift.
  var celebrating = false { didSet { needsDisplay = true } }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    translatesAutoresizingMaskIntoConstraints = true
    glow.type = .radial
    glow.startPoint = CGPoint(x: 0.5, y: 0.5)
    glow.endPoint = CGPoint(x: 1, y: 1)
    layer?.addSublayer(glow)
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

  /// One-shot subtle breathing pulse triggered only when switching screens.
  func pulseTransition() {
    guard !AuroraStyle.reduceMotion else { return }
    let pulse = CAKeyframeAnimation(keyPath: "opacity")
    pulse.values = [
      NSNumber(value: 1.0), NSNumber(value: 1.38), NSNumber(value: 1.0),
    ]
    pulse.keyTimes = [
      NSNumber(value: 0.0), NSNumber(value: 0.45), NSNumber(value: 1.0),
    ]
    pulse.duration = 1.2
    pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    glow.add(pulse, forKey: "transitionBreath")
  }

  override func paint(_ layer: CALayer) {
    layer.backgroundColor = cg(\.background)
    let isDark = AuroraStyle.isDark(effectiveAppearance)
    let strength = AuroraStyle.palette.glowStrength.colour(dark: isDark).alpha
    let peak = (celebrating ? 0.28 : 0.22) * (isDark ? 1.0 : 0.72) * strength
    let width = max(bounds.width * 1.15, 760)
    let height: CGFloat = celebrating ? 440 : 360
    glow.frame = CGRect(
      x: (bounds.width - width) / 2, y: bounds.height - height * 0.52,
      width: width, height: height)
    glow.colors = [
      cg(\.flowStart, alpha: peak),
      cg(\.flowStart, alpha: peak * 0.52),
      cg(\.flowStart, alpha: peak * 0.18),
      cg(\.flowStart, alpha: peak * 0.04),
      cg(\.background, alpha: 0),
    ]
    glow.locations = [
      NSNumber(value: 0.0), NSNumber(value: 0.24), NSNumber(value: 0.52),
      NSNumber(value: 0.76), NSNumber(value: 1.0),
    ]
  }
}

/// A brand or system mark: the image when there is one, else a monogram.
enum RecoveryMark {
  static func view(_ image: NSImage?, monogram: String, side: Double, label: String) -> NSView {
    let view: NSView
    if let image {
      let imageView = NSImageView()
      imageView.image = image
      imageView.imageScaling = .scaleProportionallyUpOrDown
      view = imageView
    } else {
      view = RecoveryMonogram(text: monogram, side: side)
    }
    view.translatesAutoresizingMaskIntoConstraints = false
    view.setAccessibilityElement(false)
    view.toolTip = nil
    view.setAccessibilityLabel(label)
    NSLayoutConstraint.activate([
      view.widthAnchor.constraint(equalToConstant: CGFloat(side)),
      view.heightAnchor.constraint(equalToConstant: CGFloat(side)),
    ])
    return view
  }

  /// One or two letters for a system without a bundled logo.
  static func monogram(_ name: String) -> String {
    let words = name.split(separator: " ").filter { $0.first?.isLetter == true }
    let letters = words.prefix(2).compactMap { $0.first.map(String.init) }.joined()
    return letters.isEmpty ? "?" : letters.uppercased()
  }
}

/// A rounded square holding a monogram, for marks without a bundled logo.
final class RecoveryMonogram: AuroraLayerView {
  private let side: Double

  init(text: String, side: Double) {
    self.side = side
    super.init(frame: .zero)
    let label = AuroraStyle.label(
      text, AuroraDesign.TextStyle(size: side * 0.4, weight: .semibold),
      color: AuroraTheme.text, alignment: .center)
    addSubview(label)
    NSLayoutConstraint.activate([
      label.centerXAnchor.constraint(equalTo: centerXAnchor),
      label.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

  override func paint(_ layer: CALayer) {
    layer.cornerRadius = CGFloat(side * 0.22)
    layer.backgroundColor = cg(\.surface)
    layer.borderWidth = 1
    layer.borderColor = cg(\.border)
  }
}

/// The release channel in a capsule beside the product name.
final class RecoveryChannelPill: AuroraLayerView {
  init(_ text: String) {
    super.init(frame: .zero)
    let label = AuroraStyle.label(
      text, AuroraDesign.Typography.pill, color: AuroraTheme.secondaryText)
    label.maximumNumberOfLines = 1
    label.setContentCompressionResistancePriority(.required, for: .horizontal)
    addSubview(label)
    NSLayoutConstraint.activate([
      label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
      label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
      label.topAnchor.constraint(equalTo: topAnchor, constant: 4),
      label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
    ])
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
    setAccessibilityLabel(text + " channel")
    label.setAccessibilityElement(false)
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

  override func paint(_ layer: CALayer) {
    layer.cornerRadius = bounds.height / 2
    layer.borderWidth = 1
    layer.borderColor = cg(\.pendingRing)
  }
}

/// This Mac's glyph: the SF Symbol, size and weight Stage 1's masthead
/// draws (`AuroraDesign.MachineGlyph`), in the text colour. A system
/// without the symbol shows no glyph; the name and chip still say which
/// Mac it is.
final class RecoveryMachineGlyph: NSImageView {
  /// The symbol name, for tests.
  let symbolName: String

  init(machineName: String) {
    symbolName = AuroraDesign.MachineGlyph.symbol(forMachine: machineName)
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    setAccessibilityElement(false)
    let configuration = NSImage.SymbolConfiguration(
      pointSize: CGFloat(AuroraDesign.MachineGlyph.pointSize),
      weight: AuroraStyle.fontWeight(AuroraDesign.MachineGlyph.weight))
    image = AuroraStyle.symbol(symbolName, label: machineName)?
      .withSymbolConfiguration(configuration)
    imageScaling = .scaleNone
    imageAlignment = .alignCenter
    contentTintColor = AuroraTheme.text
    let box = CGFloat(AuroraDesign.MachineGlyph.box)
    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: box),
      heightAnchor.constraint(equalToConstant: box),
    ])
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

  /// A symbol image view pads its frame past its alignment rectangle; the
  /// box is the frame, as in Stage 1, so the symbol stays centred in it.
  override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
}

/// Mark, product name, channel; this Mac's name and chip at the trailing edge.
final class RecoveryMasthead: NSView {
  init(
    flavour: AuroraDesign.Flavour, product: String, mark: NSImage?, channel: String?,
    machine: (name: String, chip: String)
  ) {
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false

    let side =
      flavour == .omarchy
      ? AuroraDesign.Size.omarchyMastheadMark : AuroraDesign.Size.mastheadMark
    let markView = RecoveryMark.view(
      mark, monogram: RecoveryMark.monogram(product), side: side, label: product)
    let name: NSTextField
    switch flavour {
    case .aurora:
      name = AuroraStyle.label(
        product, AuroraDesign.Typography.mastheadTitle, color: AuroraTheme.text)
    case .omarchy:
      let (word, suffix) = AuroraDesign.Copy.omarchyWordmark
      let style = AuroraDesign.Typography.omarchyWordmark
      let text = NSMutableAttributedString(
        attributedString: AuroraStyle.text(word, style, color: AuroraTheme.text))
      text.append(AuroraStyle.text(suffix, style, color: AuroraTheme.link))
      name = NSTextField(labelWithAttributedString: text)
      name.translatesAutoresizingMaskIntoConstraints = false
      name.setAccessibilityLabel(product)
    }
    name.maximumNumberOfLines = 1
    name.setContentCompressionResistancePriority(.required, for: .horizontal)
    let brand = NSStackView(views: [markView, name])
    brand.orientation = .horizontal
    brand.alignment = .centerY
    brand.spacing = CGFloat(AuroraDesign.Space.m)
    if let channel { brand.addArrangedSubview(RecoveryChannelPill(channel)) }
    brand.translatesAutoresizingMaskIntoConstraints = false
    brand.setHuggingPriority(.required, for: .horizontal)
    addSubview(brand)

    let machineName = AuroraStyle.label(
      machine.name, AuroraDesign.Typography.machineName, color: AuroraTheme.text)
    let chip = AuroraStyle.label(
      machine.chip, AuroraDesign.Typography.machineChip, color: AuroraTheme.secondaryText)
    for label in [machineName, chip] {
      label.maximumNumberOfLines = 1
      label.lineBreakMode = .byTruncatingMiddle
      label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      label.toolTip = label.stringValue
    }
    let lines = NSStackView(views: [machineName, chip])
    lines.orientation = .vertical
    lines.alignment = .leading
    lines.spacing = 1
    let glyph = RecoveryMachineGlyph(machineName: machine.name)
    let device = NSStackView(views: [glyph, lines])
    device.orientation = .horizontal
    device.alignment = .centerY
    device.spacing = CGFloat(AuroraDesign.MachineGlyph.spacing)
    device.translatesAutoresizingMaskIntoConstraints = false
    device.setAccessibilityElement(true)
    device.setAccessibilityRole(.staticText)
    device.setAccessibilityLabel(machine.name + ", " + machine.chip)
    addSubview(device)

    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: CGFloat(AuroraDesign.Size.mastheadHeight)),
      brand.leadingAnchor.constraint(equalTo: leadingAnchor),
      brand.centerYAnchor.constraint(equalTo: centerYAnchor),
      device.trailingAnchor.constraint(equalTo: trailingAnchor),
      device.centerYAnchor.constraint(equalTo: centerYAnchor),
      device.leadingAnchor.constraint(
        greaterThanOrEqualTo: brand.trailingAnchor, constant: CGFloat(AuroraDesign.Space.l)),
    ])
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }
}

/// One segment of the step bar: clean accent for done/current, muted track for
/// ahead (matching Stage 1's StepBar with no rainbow gradient).
final class RecoveryStepSegment: AuroraLayerView {
  enum State { case done, current, ahead }
  private let state: State
  private let radius: Double

  init(_ state: State, radius: Double) {
    self.state = state
    self.radius = radius
    super.init(frame: .zero)
    heightAnchor.constraint(equalToConstant: CGFloat(AuroraDesign.Size.stepBarHeight)).isActive =
      true
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

  override func paint(_ layer: CALayer) {
    layer.cornerRadius = CGFloat(radius)
    layer.masksToBounds = true
    switch state {
    case .done, .current:
      layer.backgroundColor = cg(\.flowStart)
    case .ahead:
      layer.backgroundColor = cg(\.stepTrack)
    }
  }
}

/// The four installer steps; Stage 2 is the last one.
final class RecoveryStepBar: NSView {
  init(flavour: AuroraDesign.Flavour, current: Int) {
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    let row = NSStackView()
    row.orientation = .horizontal
    row.distribution = .fillEqually
    row.spacing = CGFloat(AuroraDesign.Space.stepGap)
    row.translatesAutoresizingMaskIntoConstraints = false
    let steps = AuroraDesign.Copy.steps(flavour)
    for index in steps.indices {
      let state: RecoveryStepSegment.State =
        index < current ? .done : index == current ? .current : .ahead
      let segment = RecoveryStepSegment(
        state,
        radius: flavour == .omarchy ? AuroraDesign.Radius.omarchyBar : AuroraDesign.Radius.bar)
      let label = AuroraStyle.label(
        AuroraDesign.Copy.stepLabel(flavour, index: index),
        flavour == .omarchy
          ? AuroraDesign.Typography.omarchyStepLabel : AuroraDesign.Typography.stepLabel,
        color: index == current ? AuroraTheme.text : AuroraTheme.tertiaryText)
      label.maximumNumberOfLines = 1
      label.setAccessibilityElement(false)
      let column = NSStackView(views: [segment, label])
      column.orientation = .vertical
      column.alignment = .leading
      column.spacing = CGFloat(AuroraDesign.Space.stepGap)
      segment.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
      row.addArrangedSubview(column)
    }
    addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: leadingAnchor),
      row.trailingAnchor.constraint(equalTo: trailingAnchor),
      row.topAnchor.constraint(equalTo: topAnchor),
      row.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
    setAccessibilityLabel(AuroraDesign.Copy.stepAccessibility(flavour, index: current))
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }
}

/// Clean linear progress bar matching Stage 1's InstallPanel track.
final class RecoveryProgressBar: AuroraLayerView {
  var fraction: Double = 0 {
    didSet {
      guard fraction != oldValue else { return }
      needsDisplay = true
      setAccessibilityValue(String(Int((min(max(fraction, 0), 1) * 100).rounded())) + "%")
    }
  }
  private let fill = CALayer()

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    layer?.addSublayer(fill)
    heightAnchor.constraint(equalToConstant: CGFloat(AuroraDesign.Size.progressHeight)).isActive =
      true
    setAccessibilityElement(true)
    setAccessibilityRole(.progressIndicator)
    setAccessibilityValue("0%")
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

  override func paint(_ layer: CALayer) {
    let height = bounds.height
    let width = bounds.width
    layer.cornerRadius = height / 2
    layer.masksToBounds = true
    layer.backgroundColor = cg(\.progressTrack)
    let clamped = min(max(fraction, 0), 1)
    let done = clamped > 0 ? max(height, width * CGFloat(clamped)) : 0
    fill.frame = CGRect(x: 0, y: 0, width: done, height: height)
    fill.cornerRadius = height / 2
    fill.backgroundColor = cg(\.flowStart)
  }
}

/// Elevated rounded card container matching Stage 1's `InstallerCard`.
final class RecoveryCardBox: AuroraLayerView {
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

  override func paint(_ layer: CALayer) {
    layer.cornerRadius = CGFloat(AuroraDesign.Radius.card)
    layer.backgroundColor = cg(\.surface)
    layer.borderWidth = 1
    layer.borderColor = cg(\.border)
  }
}

/// Subtle hairline divider inside elevated cards.
final class RecoveryDivider: AuroraLayerView {
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    heightAnchor.constraint(equalToConstant: 1).isActive = true
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

  override func paint(_ layer: CALayer) {
    layer.backgroundColor = cg(\.border)
  }
}

/// One step row inside a `RecoveryChecklistCard`: crisp checkmark / active
/// indicator / waiting dot / muted ring at left and title beside it. Waiting
/// rows never show a spinner.
final class RecoveryChecklistRow: NSView {
  enum State { case done, current, waiting, ahead }

  private let mark = StepMark()
  private let label: NSTextField

  var state: State = .ahead {
    didSet { if state != oldValue { apply() } }
  }

  init(_ text: String, state: State) {
    label = AuroraStyle.label(text, AuroraDesign.Typography.checklist, color: AuroraTheme.text)
    self.state = state
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    addSubview(mark)
    addSubview(label)
    NSLayoutConstraint.activate([
      mark.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
      mark.centerYAnchor.constraint(equalTo: centerYAnchor),
      label.leadingAnchor.constraint(equalTo: mark.trailingAnchor, constant: 12),
      label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
      label.topAnchor.constraint(equalTo: topAnchor, constant: 11),
      label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -11),
    ])
    apply()
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

  private func apply() {
    mark.state = state
    switch state {
    case .done:
      label.font = AuroraStyle.font(AuroraDesign.Typography.checklist)
      label.textColor = AuroraTheme.text
      label.setAccessibilityValue("Done")
    case .current:
      label.font = AuroraStyle.font(AuroraDesign.Typography.checklistCurrent)
      label.textColor = AuroraTheme.text
      label.setAccessibilityValue("In progress")
    case .waiting:
      label.font = AuroraStyle.font(AuroraDesign.Typography.checklistCurrent)
      label.textColor = AuroraTheme.text
      label.setAccessibilityValue("Next")
    case .ahead:
      label.font = AuroraStyle.font(AuroraDesign.Typography.checklist)
      label.textColor = AuroraTheme.secondaryText
      label.setAccessibilityValue("Not started")
    }
  }

  final class StepMark: NSView {
    var state: State = .ahead { didSet { update() } }
    private let icon = NSImageView()
    private let spinner = NSProgressIndicator()

    override init(frame frameRect: NSRect) {
      super.init(frame: frameRect)
      translatesAutoresizingMaskIntoConstraints = false
      let side = CGFloat(AuroraDesign.Size.checklistDot)
      icon.translatesAutoresizingMaskIntoConstraints = false
      icon.imageScaling = .scaleProportionallyUpOrDown
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.isIndeterminate = true
      spinner.translatesAutoresizingMaskIntoConstraints = false
      addSubview(icon)
      addSubview(spinner)
      NSLayoutConstraint.activate([
        widthAnchor.constraint(equalToConstant: side),
        heightAnchor.constraint(equalToConstant: side),
        icon.centerXAnchor.constraint(equalTo: centerXAnchor),
        icon.centerYAnchor.constraint(equalTo: centerYAnchor),
        icon.widthAnchor.constraint(equalToConstant: side),
        icon.heightAnchor.constraint(equalToConstant: side),
        spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
        spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
      ])
      setAccessibilityElement(false)
      update()
    }

    required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

    private func update() {
      switch state {
      case .done:
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        icon.isHidden = false
        icon.image = AuroraStyle.symbol("checkmark.circle.fill", label: "Done")
        icon.contentTintColor = AuroraStyle.color(\.accent)
      case .current:
        icon.isHidden = true
        spinner.isHidden = false
        spinner.startAnimation(nil)
      case .waiting:
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        icon.isHidden = false
        icon.image = AuroraStyle.symbol("circle.inset.filled", label: "Next")
        icon.contentTintColor = AuroraStyle.color(\.accent)
      case .ahead:
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        icon.isHidden = false
        icon.image = AuroraStyle.symbol("circle", label: "Not started")
        icon.contentTintColor = AuroraStyle.color(\.pendingRing)
      }
    }
  }
}

/// Elevated card containing checklist rows separated by inset hairline dividers,
/// matching Stage 1's redesigned InstallPanel step card.
final class RecoveryChecklistCard: NSView {
  init(items: [String], current: Int, active: Bool = true) {
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    let card = RecoveryCardBox()
    addSubview(card)
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 0
    stack.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(stack)
    for (index, item) in items.enumerated() {
      if index > 0 {
        let divContainer = NSView()
        divContainer.translatesAutoresizingMaskIntoConstraints = false
        let div = RecoveryDivider()
        divContainer.addSubview(div)
        NSLayoutConstraint.activate([
          div.leadingAnchor.constraint(equalTo: divContainer.leadingAnchor, constant: 46),
          div.trailingAnchor.constraint(equalTo: divContainer.trailingAnchor),
          div.topAnchor.constraint(equalTo: divContainer.topAnchor),
          div.bottomAnchor.constraint(equalTo: divContainer.bottomAnchor),
        ])
        stack.addArrangedSubview(divContainer)
        divContainer.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
      }
      let rowState: RecoveryChecklistRow.State =
        index < current ? .done : index == current ? (active ? .current : .waiting) : .ahead
      let row = RecoveryChecklistRow(item, state: rowState)
      stack.addArrangedSubview(row)
      row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
    NSLayoutConstraint.activate([
      card.leadingAnchor.constraint(equalTo: leadingAnchor),
      card.trailingAnchor.constraint(equalTo: trailingAnchor),
      card.topAnchor.constraint(equalTo: topAnchor),
      card.bottomAnchor.constraint(equalTo: bottomAnchor),
      stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
      stack.topAnchor.constraint(equalTo: card.topAnchor),
      stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
    ])
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }
}

/// A text field in the mockups' style: a rounded box whose border takes the
/// accent while the field is being edited. The field itself stays an
/// ordinary (or secure) `NSTextField`.
final class RecoveryFieldBox: AuroraLayerView {
  let field: NSTextField
  private var editing = false
  private var enabled = true
  private var updateObserver: NSObjectProtocol?

  init(_ field: NSTextField, width: Double = AuroraDesign.Size.fieldWidth) {
    self.field = field
    super.init(frame: .zero)
    field.isBezeled = false
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.font = AuroraStyle.font(AuroraDesign.Typography.field)
    field.textColor = AuroraTheme.text
    field.usesSingleLineMode = true
    field.cell?.isScrollable = true
    field.cell?.wraps = false
    field.translatesAutoresizingMaskIntoConstraints = false
    addSubview(field)
    let inset = CGFloat(AuroraDesign.Space.m + 2)
    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: CGFloat(width)),
      heightAnchor.constraint(equalToConstant: CGFloat(AuroraDesign.Size.fieldHeight)),
      field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
      field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
      field.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

  deinit {
    if let updateObserver { NotificationCenter.default.removeObserver(updateObserver) }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let updateObserver { NotificationCenter.default.removeObserver(updateObserver) }
    updateObserver = nil
    guard let window else { return }
    // Follows focus and enabling without the controller telling it.
    updateObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didUpdateNotification, object: window, queue: .main
    ) { [weak self] _ in self?.track() }
    track()
  }

  private func track() {
    let nowEditing = field.currentEditor() != nil
    let nowEnabled = field.isEnabled
    guard nowEditing != editing || nowEnabled != enabled else { return }
    editing = nowEditing
    enabled = nowEnabled
    alphaValue = enabled ? 1 : CGFloat(AuroraDesign.Motion.disabledOpacity)
    needsDisplay = true
  }

  override func mouseDown(with event: NSEvent) {
    if field.isEnabled { window?.makeFirstResponder(field) }
  }

  override func paint(_ layer: CALayer) {
    layer.cornerRadius = CGFloat(AuroraDesign.Radius.control)
    layer.backgroundColor = cg(\.field)
    layer.borderWidth = 1.5
    layer.borderColor = editing ? cg(\.accent) : cg(\.fieldBorder)
  }
}
