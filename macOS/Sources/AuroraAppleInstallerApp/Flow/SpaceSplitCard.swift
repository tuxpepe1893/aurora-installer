import AppKit
import AuroraInstallerUXCore
import SwiftUI

/// The Space screen's one card: what macOS keeps and what the new system
/// gets in two big numbers, the Light, Balanced, Half and Max presets between
/// them on the numbers' centre line (mockup Space), an exact-size edit pencil,
/// and the disk as a compact bar whose boundary is the handle. Drag the
/// boundary, click a preset, type an exact size, or focus the bar and press
/// the arrow keys. The size is checked (`onSizeChosen`) when a drag ends.
struct SpaceSplitCard: View {
  let plan: PlanDisplay
  let targetName: String
  var planRevision = 0
  var pendingAllocationBytes: UInt64? = nil
  let onSizeChosen: (UInt64) -> Void
  var onEditingChange: (Bool) -> Void = { _ in }
  var opensSizePromptForPreview = false

  @Environment(\.installerFlavour) private var flavour
  /// The size under the pointer while dragging or awaiting replan confirmation.
  @State private var draggedBytes: UInt64?
  @State private var isDragging = false
  @State private var sizeInput = DiskSizeInput()
  @State private var showsSizePrompt = false

  private nonisolated static let gigabyte: Double = 1_000_000_000
  /// Suggested minimum allocation when the person plans to install games.
  nonisolated static let gamesRecommendedBytes: UInt64 = 100_000_000_000

  private var shownBytes: UInt64 { draggedBytes ?? pendingAllocationBytes ?? plan.auroraBytes }
  private var macOSBytes: UInt64 { plan.macOSBytes(for: shownBytes) }
  private var otherBytes: UInt64 { plan.otherAllocatedBytes(for: shownBytes) }
  private var unallocatedBytes: UInt64 { plan.unallocatedBytes(for: shownBytes) }
  private var activePreset: Preset? { Self.selectedPreset(for: shownBytes, in: plan) }

  var body: some View {
    InstallerCard {
      VStack(alignment: .leading, spacing: Space.l) {
        if plan.allocationSource != .macOSResize {
          Text(plan.targetDescription)
            .font(InstallerTheme.caption)
            .foregroundStyle(flavour.palette.secondaryText.color)
        }
        HStack(alignment: .spaceFigureLine, spacing: Space.l) {
          figure("macOS keeps", bytes: macOSBytes, accent: false, alignment: .leading)
          Spacer(minLength: Space.m)
          if plan.isResizable {
            presets
              .alignmentGuide(.spaceFigureLine) { $0[VerticalAlignment.center] }
            Spacer(minLength: Space.m)
          }
          figure("\(targetName) gets", bytes: shownBytes, accent: true, alignment: .trailing)
        }
        SpaceSplitBar(
          macOSBytes: macOSBytes, macOSUsedBytes: macOSUsedBytes,
          otherBytes: otherBytes, unallocatedBytes: unallocatedBytes,
          newBytes: shownBytes, targetName: targetName, isResizable: plan.isResizable,
          isDragging: isDragging,
          macOSSpaceCaution: plan.macOSSpaceCaution(for: shownBytes),
          onDragStart: { beginDrag() },
          onDrag: { fraction in drag(to: fraction) },
          onDragEnd: { commit() },
          onStep: { direction in step(direction) }
        )
        if let fixedNote = Self.fixedFreeSpaceNote(
          for: plan, targetName: targetName, shownBytes: shownBytes, macOSBytes: macOSBytes)
        {
          Text(fixedNote)
            .font(InstallerTheme.caption)
            .foregroundStyle(flavour.palette.secondaryText.color)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("plan-fixed-extent")
        }
        if let guidance = Self.sizingGuidance(for: plan, targetName: targetName) {
          Text(guidance)
            .font(InstallerTheme.caption)
            .foregroundStyle(flavour.palette.secondaryText.color)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("plan-sizing-guidance")
        }
        ForEach(plan.spaceCautions(for: shownBytes), id: \.self) { caution in
          CautionCallout(text: caution)
        }
      }
    }
    .sheet(
      isPresented: $showsSizePrompt,
      onDismiss: {
        if sizeInput.isEditing { cancelSizeEdit() }
      }
    ) {
      DiskSizePrompt(
        input: $sizeInput, targetName: targetName,
        minimumBytes: plan.minimumBytes, maximumBytes: plan.maximumBytes,
        onApply: applySizeEdit, onCancel: cancelSizeEdit)
    }
    .onChange(of: plan.auroraBytes) { _, _ in draggedBytes = nil }
    // A fresh check can clamp the request back to the previous allocation.
    .onChange(of: planRevision) { _, _ in draggedBytes = nil }
    .onAppear {
      #if DEBUG
        if opensSizePromptForPreview { beginSizeEdit() }
      #endif
    }
  }

  /// What macOS already holds: the part of its share the bar draws darker.
  private var macOSUsedBytes: UInt64 {
    guard let free = plan.macOSFreeBeforeAllocationBytes else { return 0 }
    return plan.baselineMacOSBytes > free ? plan.baselineMacOSBytes - free : 0
  }

  private func figure(
    _ title: String, bytes: UInt64, accent: Bool, alignment: HorizontalAlignment
  ) -> some View {
    VStack(alignment: alignment, spacing: Space.xxs) {
      SectionLabel(text: title)
      HStack(alignment: .center, spacing: Space.xs) {
        if accent && plan.isResizable {
          Button(action: beginSizeEdit) {
            Image(systemName: "pencil")
              .font(Font.body.weight(.medium))
              .frame(width: 24, height: 24)
          }
          .buttonStyle(.plain)
          .foregroundStyle(flavour.palette.secondaryText.color)
          .accessibilityLabel("Enter exact size for \(targetName)")
          .help("Enter exact size")
        }
        Text(PlainLanguage.bytes(bytes))
          .font(.system(.largeTitle, design: .rounded).weight(.bold))
          .monospacedDigit()
          .foregroundStyle(accent ? flavour.palette.accent.color : flavour.palette.text.color)
          .lineLimit(1)
          .minimumScaleFactor(0.6)
      }
      .alignmentGuide(.spaceFigureLine) { $0[VerticalAlignment.center] }
    }
    .accessibilityElement(children: .combine)
  }

  private func beginSizeEdit() {
    guard plan.isResizable else { return }
    sizeInput.begin(
      bytes: shownBytes, minimum: plan.minimumBytes, maximum: plan.maximumBytes)
    onEditingChange(true)
    showsSizePrompt = true
  }

  private func applySizeEdit() {
    guard let chosen = sizeInput.apply() else { return }
    showsSizePrompt = false
    onEditingChange(false)
    choose(chosen)
  }

  private func cancelSizeEdit() {
    sizeInput.cancel()
    showsSizePrompt = false
    onEditingChange(false)
  }

  // MARK: Presets

  enum Preset: String, CaseIterable, Identifiable {
    case light = "Light"
    case balanced = "Balanced"
    case half = "Half"
    case max = "Max"
    var id: String { rawValue }
  }

  private var presets: some View {
    HStack(spacing: 2) {
      ForEach(Preset.allCases) { preset in
        let isSelected = activePreset == preset
        Button {
          choose(bytes(for: preset))
        } label: {
          Text(preset.rawValue)
            .font(Font.caption.weight(isSelected ? .semibold : .medium))
            .foregroundStyle(
              isSelected ? flavour.palette.text.color : flavour.palette.secondaryText.color
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background {
              if isSelected {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                  .fill(flavour.palette.background.color)
                  .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                      .strokeBorder(flavour.palette.border.color, lineWidth: 1)
                  )
              }
            }
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
      }
    }
    .padding(3)
    .background(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(flavour.palette.raised.color)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(flavour.palette.border.color, lineWidth: 1)
    )
    .disabled(!plan.isResizable)
  }

  /// Light: the least the system needs. Balanced: the installer's own
  /// recommendation, else a third of the disk. Half: half of the disk.
  /// Max: the largest Linux allocation, shrinking macOS to its minimum size.
  func bytes(for preset: Preset) -> UInt64 {
    Self.bytes(for: preset, in: plan)
  }

  nonisolated static func bytes(for preset: Preset, in plan: PlanDisplay) -> UInt64 {
    let total = Double(plan.diskTotalBytes)
    switch preset {
    case .light: return clamp(Double(plan.minimumBytes), in: plan)
    case .balanced:
      return clamp(plan.recommendedAuroraBytes.map { Double($0) } ?? total / 3, in: plan)
    case .half: return clamp(total / 2, in: plan)
    case .max: return plan.maximumBytes
    }
  }

  /// At most one preset matches the displayed whole-GB size, so tight disks
  /// never highlight two presets at once and aligned recommendations still
  /// highlight Balanced. When half of the disk exceeds `maximumBytes`, Max
  /// takes precedence over Half so clicking Max highlights Max.
  nonisolated static func selectedPreset(for shownBytes: UInt64, in plan: PlanDisplay) -> Preset? {
    let shownGB = UInt64((Double(shownBytes) / gigabyte).rounded())
    let halfFits = Double(plan.diskTotalBytes) / 2 <= Double(plan.maximumBytes)
    let order: [Preset] = halfFits ? Preset.allCases : [.light, .balanced, .max, .half]
    return order.first { preset in
      let presetGB = UInt64((Double(bytes(for: preset, in: plan)) / gigabyte).rounded())
      return presetGB == shownGB
    }
  }

  nonisolated static func clamp(_ bytes: Double, in plan: PlanDisplay) -> UInt64 {
    let rounded = (bytes / gigabyte).rounded() * gigabyte
    return min(plan.maximumBytes, max(plan.minimumBytes, UInt64(max(0, rounded))))
  }

  nonisolated static func draggedAllocationBytes(
    fraction: Double, in plan: PlanDisplay
  ) -> UInt64 {
    let total = Double(max(1, plan.diskTotalBytes))
    return clamp(total * (1 - min(1, max(0, fraction))), in: plan)
  }

  /// Target-named read-only reassurance shown only for fixed free-space extents
  /// (never for a tight `.macOSResize` or `.otherContainerResize` where
  /// `minimumBytes == maximumBytes`, which still shrinks its source container).
  nonisolated static func fixedFreeSpaceNote(
    for plan: PlanDisplay, targetName: String, shownBytes: UInt64, macOSBytes: UInt64
  ) -> String? {
    guard plan.allocationSource == .freeExtent, !plan.isResizable else { return nil }
    return
      "\(targetName) uses all \(PlainLanguage.bytes(shownBytes)) of this free space. "
      + "macOS stays \(PlainLanguage.bytes(macOSBytes)) and isn’t changed."
  }

  /// Permanent sizing guidance shown under the bar so people know before
  /// installing that Linux cannot be grown into space freed from macOS later,
  /// and how much space to leave for games.
  nonisolated static func sizingGuidance(
    for plan: PlanDisplay, targetName: String
  ) -> String? {
    guard plan.allocationSource != .freeExtent else { return nil }
    guard plan.isResizable else {
      return "You can’t make \(targetName) bigger later without reinstalling."
    }
    if plan.maximumBytes >= Self.gamesRecommendedBytes {
      return
        "You can’t make \(targetName) bigger later without reinstalling. "
        + "Choose at least 100 GB if you want room for games."
    }
    return
      "You can’t make \(targetName) bigger later without reinstalling. "
      + "Games can take 100 GB or more, so give \(targetName) as much room as you can spare."
  }

  // MARK: Changes

  private func beginDrag() {
    isDragging = true
    onEditingChange(true)
  }

  private func drag(to fraction: Double) {
    let next = Self.draggedAllocationBytes(fraction: fraction, in: plan)
    if draggedBytes != next { draggedBytes = next }
  }

  private func commit() {
    isDragging = false
    onEditingChange(false)
    guard let chosen = draggedBytes else { return }
    if chosen == plan.auroraBytes && pendingAllocationBytes == nil {
      draggedBytes = nil
    } else {
      // Hold `draggedBytes` until the checked plan arrives so the bar never
      // snaps back to the previous size while the replan task starts.
      onSizeChosen(chosen)
    }
  }

  private func step(_ direction: Int) {
    // Five gigabytes per press. The boundary moves with the arrow, so right
    // gives macOS more and the new system less.
    let current = Double(shownBytes)
    let next = Self.clamp(current - Double(direction) * Self.gigabyte * 5, in: plan)
    choose(next)
  }

  private func choose(_ bytes: UInt64) {
    if bytes == plan.auroraBytes && pendingAllocationBytes == nil {
      draggedBytes = nil
    } else {
      draggedBytes = bytes
      onSizeChosen(bytes)
    }
  }
}

/// The disk bar: macOS (with used space drawn darker), optional Other/Free
/// storage when present, and the new system (the brand gradient under a slowly
/// moving hatch). When resizable, the boundary is a draggable handle with grip
/// dots and arrow keys when focused; fixed free-space plans render read-only
/// with no grip handle.
struct SpaceSplitBar: View {
  let macOSBytes: UInt64
  let macOSUsedBytes: UInt64
  var otherBytes: UInt64 = 0
  var unallocatedBytes: UInt64 = 0
  let newBytes: UInt64
  let targetName: String
  var isResizable: Bool = true
  var isDragging: Bool = false
  var macOSSpaceCaution: String? = nil
  /// Called once on pointer down before drags begin.
  var onDragStart: () -> Void = {}
  /// The boundary's position, 0 at the left edge and 1 at the right.
  let onDrag: (Double) -> Void
  let onDragEnd: () -> Void
  /// -1 for left, 1 for right.
  let onStep: (Int) -> Void

  @Environment(\.installerFlavour) private var flavour
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @FocusState private var focused: Bool

  /// Compact split-bar height matching the signed-off Space mockup.
  static let height: CGFloat = 56
  private static let handleWidth: CGFloat = 14

  private var total: Double {
    Double(max(1, macOSBytes + otherBytes + unallocatedBytes + newBytes))
  }

  private var accessibilitySummary: String {
    var parts = [
      "macOS \(PlainLanguage.bytes(macOSBytes))",
      "\(targetName) \(PlainLanguage.bytes(newBytes))",
    ]
    if otherBytes > 0 { parts.append("Other \(PlainLanguage.bytes(otherBytes))") }
    if unallocatedBytes > 0 { parts.append("Free \(PlainLanguage.bytes(unallocatedBytes))") }
    var text = parts.joined(separator: ", ")
    if let macOSSpaceCaution { text += ". \(macOSSpaceCaution)" }
    return text
  }

  var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let macOSWidth = max(0, width * Double(macOSBytes) / total)
      let otherWidth = max(0, width * Double(otherBytes) / total)
      let freeWidth = max(0, width * Double(unallocatedBytes) / total)
      let newWidth = max(0, width - macOSWidth - otherWidth - freeWidth)
      let split = max(0, min(width, width - newWidth))
      ZStack(alignment: .leading) {
        HStack(spacing: 0) {
          macOSPart(width: macOSWidth)
          if otherBytes > 0 {
            middlePart(title: "Other", width: otherWidth, fill: flavour.palette.raised.color)
          }
          if unallocatedBytes > 0 {
            middlePart(title: "Free", width: freeWidth, fill: flavour.palette.background.color)
          }
          newPart(width: newWidth)
        }
        if isResizable {
          handle
            .offset(x: split - Self.handleWidth / 2)
            .allowsHitTesting(false)
          SpaceDragOverlay(
            splitFraction: width > 0 ? Double(split / width) : 0.5,
            onDragStart: onDragStart,
            onDrag: onDrag,
            onDragEnd: onDragEnd
          )
        } else {
          Rectangle()
            .fill(flavour.palette.background.color)
            .frame(width: 2)
            .frame(maxHeight: .infinity)
            .offset(x: max(0, split - 1))
            .accessibilityHidden(true)
        }
      }
      .transaction { $0.animation = nil }
    }
    .coordinateSpace(.named("space-bar"))
    .frame(height: Self.height)
    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    .focusable(isResizable, interactions: .activate)
    .focused($focused)
    .focusEffectDisabled()
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3)
        .padding(-3)
        .opacity(isResizable && focused ? 1 : 0)
    )
    .onMoveCommand { direction in
      guard isResizable else { return }
      switch direction {
      case .left: onStep(-1)
      case .right: onStep(1)
      default: break
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Space for \(targetName)")
    .accessibilityValue(accessibilitySummary)
    .modifier(ResizableAccessibilityAction(isResizable: isResizable, onStep: onStep))
  }

  private func macOSPart(width: CGFloat) -> some View {
    let used = Double(macOSUsedBytes) / max(1, Double(macOSBytes))
    return ZStack(alignment: .leading) {
      Rectangle().fill(flavour.palette.macOSSegment.color)
      Rectangle().fill(flavour.palette.macOSUsed.color)
        .frame(width: width * min(1, max(0, used)))
      Text("macOS")
        .font(Font.callout.weight(.semibold))
        .foregroundStyle(flavour.palette.text.color)
        .lineLimit(1)
        .padding(.leading, Space.m)
        .opacity(width > 90 ? 1 : 0)
    }
    .frame(width: width)
  }

  private func middlePart(title: String, width: CGFloat, fill: Color) -> some View {
    ZStack {
      Rectangle().fill(fill)
      Text(title)
        .font(Font.callout.weight(.medium))
        .foregroundStyle(flavour.palette.secondaryText.color)
        .lineLimit(1)
        .opacity(width > 68 ? 1 : 0)
    }
    .frame(width: width)
    .overlay(alignment: .leading) {
      Rectangle().fill(flavour.palette.border.color).frame(width: 1)
    }
  }

  private var newPartTextColor: Color {
    if flavour.id == .omarchy {
      return colorScheme == .dark ? Color.black.opacity(0.85) : .white
    }
    return flavour.palette.onPrimary.color
  }

  private func newPart(width: CGFloat) -> some View {
    return ZStack {
      LinearGradient(
        colors: flavour.palette.gradientColors, startPoint: .leading, endPoint: .trailing)
      MovingHatch(animated: !reduceMotion && !isDragging)
      Text(targetName)
        .font(Font.callout.weight(.semibold))
        .foregroundStyle(newPartTextColor)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.horizontal, Space.m)
        .opacity(width > 84 ? 1 : 0)
    }
    .frame(width: width)
  }

  private var handle: some View {
    ZStack {
      Rectangle()
        .fill(flavour.palette.background.color)
        .frame(width: Self.handleWidth)
      VStack(spacing: 3) {
        ForEach(0..<3, id: \.self) { _ in
          Circle().fill(flavour.palette.secondaryText.color).frame(width: 3, height: 3)
        }
      }
    }
    .frame(width: Self.handleWidth)
    .frame(maxHeight: .infinity)
  }
}

/// Native AppKit pointer tracker for `SpaceSplitBar`. Tracks `mouseDown` /
/// `mouseDragged` / `mouseUp` directly in the view's own coordinate space so
/// SwiftUI re-renders during drag can never jitter or interrupt pointer capture,
/// and preserves grab offset when starting on the handle so mouse-down never
/// jumps.
private struct SpaceDragOverlay: NSViewRepresentable {
  let splitFraction: Double
  let onDragStart: () -> Void
  let onDrag: (Double) -> Void
  let onDragEnd: () -> Void

  func makeNSView(context: Context) -> DragTrackerView {
    let view = DragTrackerView()
    view.splitFraction = splitFraction
    view.onDragStart = onDragStart
    view.onDrag = onDrag
    view.onDragEnd = onDragEnd
    return view
  }

  func updateNSView(_ nsView: DragTrackerView, context: Context) {
    nsView.splitFraction = splitFraction
    nsView.onDragStart = onDragStart
    nsView.onDrag = onDrag
    nsView.onDragEnd = onDragEnd
  }

  final class DragTrackerView: NSView {
    var splitFraction: Double = 0.5
    var onDragStart: (() -> Void)?
    var onDrag: ((Double) -> Void)?
    var onDragEnd: (() -> Void)?
    private var grabOffsetX: CGFloat = 0

    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
      let width = max(1, bounds.width)
      let x = convert(event.locationInWindow, from: nil).x
      let handleX = width * CGFloat(splitFraction)
      // Grabbing near the handle preserves pointer offset so mouse-down never jumps.
      grabOffsetX = abs(x - handleX) <= 24 ? (x - handleX) : 0
      onDragStart?()
      if grabOffsetX == 0 {
        let fraction = Double(min(width, max(0, x)) / width)
        onDrag?(fraction)
      }
    }

    override func mouseDragged(with event: NSEvent) {
      let width = max(1, bounds.width)
      let x = convert(event.locationInWindow, from: nil).x - grabOffsetX
      let fraction = Double(min(width, max(0, x)) / width)
      onDrag?(fraction)
    }

    override func mouseUp(with event: NSEvent) {
      grabOffsetX = 0
      onDragEnd?()
    }
  }
}

/// Diagonal stripes that drift slowly to show the space is new. Still with
/// Reduce Motion.
struct MovingHatch: View {
  var animated: Bool

  var body: some View {
    TimelineView(.animation(minimumInterval: 1 / 30, paused: !animated)) { context in
      let phase =
        animated
        ? context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2) / 2
        : 0
      Canvas { graphics, size in
        let spacing: CGFloat = 14
        let shift = CGFloat(phase) * spacing
        var path = Path()
        var x = -size.height + shift
        while x < size.width + size.height {
          path.move(to: CGPoint(x: x, y: size.height))
          path.addLine(to: CGPoint(x: x + size.height, y: 0))
          x += spacing
        }
        graphics.stroke(path, with: .color(.white.opacity(0.22)), lineWidth: 3)
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

private struct ResizableAccessibilityAction: ViewModifier {
  let isResizable: Bool
  let onStep: (Int) -> Void

  @ViewBuilder
  func body(content: Content) -> some View {
    if isResizable {
      content.accessibilityAdjustableAction { direction in
        switch direction {
        case .increment: onStep(-1)
        case .decrement: onStep(1)
        @unknown default: break
        }
      }
    } else {
      content
    }
  }
}

extension VerticalAlignment {
  /// The Space card's number row: the big numbers' centres and the preset
  /// chips' centre share one line.
  fileprivate enum SpaceFigureLine: AlignmentID {
    static func defaultValue(in context: ViewDimensions) -> CGFloat {
      context[VerticalAlignment.center]
    }
  }
  fileprivate static var spaceFigureLine: VerticalAlignment {
    VerticalAlignment(SpaceFigureLine.self)
  }
}
