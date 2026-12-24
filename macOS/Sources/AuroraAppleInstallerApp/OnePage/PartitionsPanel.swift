import AppKit
import AuroraAppleInstallerTrustCore
import AuroraInstallerUXCore
import SwiftUI

private struct PartitionMenuPreviewRowKey: EnvironmentKey {
  static let defaultValue: String? = nil
}

extension EnvironmentValues {
  /// Debug renders only: the row whose ⋯ menu is drawn open.
  var partitionMenuPreviewRow: String? {
    get { self[PartitionMenuPreviewRowKey.self] }
    set { self[PartitionMenuPreviewRowKey.self] = newValue }
  }
}

// MARK: - The screen

/// Partitions on this Mac: every installation, then where another
/// installation can go. The page names the step ("Where should … go?"), so
/// the panel adds no title of its own; its sections use the Choose screen's
/// section labels, cards and selection cards. Actions only name a row or a
/// target; the session plans it and the removal service checks it again.
struct PartitionsPanel: View {
  @Environment(\.partitionMenuPreviewRow) private var menuPreviewRow
  @Environment(\.installerFlavour) private var flavour
  @FocusState private var focusedOption: String?
  let layout: DiskLayoutDisplay
  @Binding var selectedOption: String?
  var enabled = true
  var onErase: (DiskLayoutDisplay.Row) -> Void = { _ in }
  var onReset: (DiskLayoutDisplay.Row) -> Void = { _ in }
  var onUpdateBootLoader: (DiskLayoutDisplay.Row) -> Void = { _ in }
  var onOpenStartupDisk: () -> Void = {}

  var body: some View {
    VStack(alignment: .leading, spacing: Space.s) {
      Text(layout.subtitle)
        .font(InstallerTheme.body)
        .foregroundStyle(flavour.palette.secondaryText.color)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.bottom, Space.s)
      PartitionSectionTitle(
        text: PlainLanguage.partitionsTitle, trailing: PlainLanguage.bytes(layout.totalBytes))
      VStack(spacing: 0) {
        ForEach(Array(layout.entries.enumerated()), id: \.element.id) { index, entry in
          if index > 0 { Divider().padding(.leading, 52) }
          switch entry {
          case .row(let row):
            PartitionRowView(
              row: row, enabled: enabled, onErase: onErase, onReset: onReset,
              onUpdateBootLoader: onUpdateBootLoader, onOpenStartupDisk: onOpenStartupDisk
            )
            .zIndex(row.id == menuPreviewRow ? 1 : 0)
          case .free(_, let bytes, let installable):
            FreeSpaceRowView(bytes: bytes, installable: installable)
          }
        }
      }
      .partitionCard()
      if let note = eraseNote {
        Label(note, systemImage: "info.circle")
          .font(InstallerTheme.detail)
          .foregroundStyle(flavour.palette.secondaryText.color)
          .fixedSize(horizontal: false, vertical: true)
      }
      VStack(alignment: .leading, spacing: Space.s) {
        PartitionSectionTitle(text: PlainLanguage.partitionsAddHeading)
          .padding(.top, Space.l)
        if let reason = layout.noRoomReason {
          NoRoomCard(reason: reason)
        } else {
          VStack(alignment: .leading, spacing: Space.s) {
            ForEach(layout.options) { option in
              PartitionOptionCard(
                option: option, selected: selectedOption == option.id,
                onSelect: { selectedOption = option.id }
              )
              .focused($focusedOption, equals: option.id)
              .disabled(!enabled)
            }
          }
          .onMoveCommand { direction in
            let options = layout.options
            let currentID = focusedOption ?? selectedOption
            let current = options.firstIndex(where: { $0.id == currentID }) ?? 0
            let next =
              switch direction {
              case .up, .left: current - 1
              case .down, .right: current + 1
              @unknown default: current
              }
            guard next != current, options.indices.contains(next) else { return }
            selectedOption = options[next].id
            focusedOption = options[next].id
          }
          .accessibilityElement(children: .contain)
          .accessibilityLabel(PlainLanguage.partitionsAddHeading)
        }
      }
    }
  }

  /// One explanation under the list for every Erase that isn't available.
  private var eraseNote: String? {
    let reasons = layout.rows.compactMap { $0.erase?.reason }
    // Name a row that can be erased now before one that is held back itself.
    let open = layout.rows.filter { $0.erase?.isAvailable == true }
      .map { "Erase “\($0.leftoverVolumeName ?? $0.name)”" }
    return reasons.first { reason in open.contains { reason.contains($0) } } ?? reasons.first
  }
}

// MARK: - Rows

/// Free space in the list. It has no actions: installing into it is one of
/// the choices below.
struct FreeSpaceRowView: View {
  let bytes: UInt64
  let installable: Bool

  var body: some View {
    HStack(spacing: Space.m) {
      Image(systemName: "square.dashed")
        .font(InstallerTheme.body)
        .foregroundStyle(InstallerTheme.secondaryText)
        .frame(width: 28, height: 28)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: Space.xxs) {
        Text(PlainLanguage.partitionsFreeSpace).font(InstallerTheme.label).lineLimit(1)
        Text(
          installable
            ? PlainLanguage.bytes(bytes)
            : "\(PlainLanguage.bytes(bytes)) · \(PlainLanguage.partitionsFreeSpaceTooSmall)"
        )
        .font(InstallerTheme.caption).foregroundStyle(InstallerTheme.secondaryText)
        .monospacedDigit()
      }
      Spacer(minLength: 8)
    }
    .padding(.horizontal, Space.m)
    .frame(minHeight: 44)
    .accessibilityElement(children: .combine)
  }
}

struct PartitionRowView: View {
  @Environment(\.partitionMenuPreviewRow) private var menuPreviewRow
  let row: DiskLayoutDisplay.Row
  var enabled = true
  var onErase: (DiskLayoutDisplay.Row) -> Void = { _ in }
  var onReset: (DiskLayoutDisplay.Row) -> Void = { _ in }
  var onUpdateBootLoader: (DiskLayoutDisplay.Row) -> Void = { _ in }
  var onOpenStartupDisk: () -> Void = {}

  var body: some View {
    HStack(spacing: Space.m) {
      InstallationIcon(icon: row.icon, size: 28)
      VStack(alignment: .leading, spacing: Space.xxs) {
        Text(row.name).font(InstallerTheme.label).lineLimit(1)
          .foregroundStyle(
            row.leftoverVolumeName == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        Text(row.detail).font(InstallerTheme.caption).foregroundStyle(InstallerTheme.secondaryText)
          .monospacedDigit()
      }
      Spacer(minLength: 8)
      actions
    }
    .padding(.horizontal, Space.m)
    .frame(minHeight: 44)
    .accessibilityElement(children: .contain)
    .overlay(alignment: .topTrailing) {
      #if DEBUG
        if menuPreviewRow == row.id {
          PartitionRowMenuPreview(row: row).offset(x: -4, y: 40)
        }
      #endif
    }
  }

  @ViewBuilder private var actions: some View {
    switch row.kind {
    case .macOS:
      if row.erase != nil { eraseButton }
    case .aurora:
      eraseButton
      Menu {
        ForEach(PartitionRowMenu.items(for: row)) { item in
          if item.separatorBefore { Divider() }
          Button {
            switch item.action {
            case .reset: onReset(row)
            case .updateBootLoader: onUpdateBootLoader(row)
            case .openStartupDisk: onOpenStartupDisk()
            }
          } label: {
            Label(item.title, systemImage: item.systemImage)
          }
          .disabled(!enabled || !item.enabled)
          .help(item.help ?? "")
        }
      } label: {
        Image(systemName: "ellipsis")
          .font(InstallerTheme.detail.weight(.semibold))
          .frame(width: 22, height: 18)
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .modifier(PartitionRowButtonContainer(horizontalPadding: 6))
      .fixedSize()
      .accessibilityLabel("More actions for \(row.name)")
    case .otherLinux, .other:
      eraseButton
    }
  }

  private var eraseButton: some View {
    let erase = row.erase ?? .unavailable(DiskLayoutDisplay.eraseUnavailableReason)
    return Button(row.canReclaimSpace ? "Reclaim Space…" : "Erase…") { onErase(row) }
      .partitionRowButton()
      .disabled(!enabled || !erase.isAvailable)
      .help(
        erase.reason
          ?? (!row.canReclaimSpace
            ? "Erase \(row.name) and leave its space free."
            : "Delete these partitions and leave their space free."))
  }
}

/// The row's ⋯ menu, defined once for the menu and its rendered preview.
enum PartitionRowMenu {
  enum Action { case reset, updateBootLoader, openStartupDisk }

  struct Item: Identifiable {
    let title: String
    let systemImage: String
    let action: Action
    let enabled: Bool
    var help: String?
    var separatorBefore = false
    var id: String { title }
  }

  static func items(for row: DiskLayoutDisplay.Row) -> [Item] {
    let reset = row.reset ?? .unavailable(DiskLayoutDisplay.resetUnavailableReason)
    return [
      Item(
        title: "Reset…", systemImage: "arrow.counterclockwise", action: .reset,
        enabled: reset.isAvailable, help: reset.reason),
      // Needs the same recognized installation as Reset, and changes only Stage 1.
      Item(
        title: PlainLanguage.bootLoaderUpdateMenuItem, systemImage: "arrow.down.circle",
        action: .updateBootLoader, enabled: reset.isAvailable,
        help: reset.reason
          ?? "Install this release’s boot loader. Linux and its files stay."),
      Item(
        title: "Open Startup Disk Settings", systemImage: "externaldrive", action: .openStartupDisk,
        enabled: true, separatorBefore: true),
    ]
  }
}

// MARK: - Options

struct PartitionOptionCard: View {
  let option: DiskLayoutDisplay.Option
  let selected: Bool
  let onSelect: () -> Void
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var hovered = false
  private let shape = RoundedRectangle(
    cornerRadius: InstallerTheme.cardRadius, style: .continuous)

  var body: some View {
    Button(action: onSelect) {
      // The Choose screen's selection card: the accent border and the
      // check badge mark the choice; no radio button.
      HStack(alignment: .center, spacing: Space.m) {
        Image(systemName: option.kind == .shrink ? "arrow.left.and.right" : "square.dashed")
          .font(InstallerTheme.body)
          .foregroundStyle(
            selected ? flavour.palette.accent.color : flavour.palette.secondaryText.color
          )
          .frame(width: 28, height: 28)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: Space.xxs) {
          HStack(alignment: .center, spacing: Space.s) {
            Text(option.title).font(InstallerTheme.label)
              .foregroundStyle(flavour.palette.text.color)
            Spacer(minLength: 8)
            Text(option.sizeText).font(InstallerTheme.numeral)
              .foregroundStyle(flavour.palette.text.color)
            if selected {
              Image(systemName: "checkmark.circle.fill")
                .imageScale(.large)
                .symbolRenderingMode(.palette)
                .foregroundStyle(flavour.palette.onAccent.color, flavour.palette.accent.color)
                .accessibilityHidden(true)
            }
          }
          Text(option.detail).font(InstallerTheme.caption)
            .foregroundStyle(flavour.palette.secondaryText.color)
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.leading)
        }
      }
      .padding(.horizontal, Space.l).padding(.vertical, Space.m)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(flavour.palette.surface.color, in: shape)
      .overlay(
        shape.strokeBorder(
          selected
            ? flavour.palette.accent.color
            : (hovered
              ? Color.primary.opacity(0.25)
              : (contrast == .increased
                ? flavour.palette.strongBorder.color : flavour.palette.border.color)),
          lineWidth: selected ? 2 : (contrast == .increased ? 1.5 : 1))
      )
      .contentShape(shape)
    }
    .buttonStyle(.plain)
    .contentShape(.focusEffect, shape)
    .onHover { hovered = $0 }
    .animation(reduceMotion ? nil : .easeOut(duration: InstallerMotion.fast), value: hovered)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

struct NoRoomCard: View {
  let reason: String
  @Environment(\.installerFlavour) private var flavour

  var body: some View {
    HStack(alignment: .top, spacing: Space.s) {
      Image(systemName: "externaldrive.badge.exclamationmark")
        .imageScale(.large).foregroundStyle(flavour.palette.secondaryText.color)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: Space.xxs) {
        Text(PlainLanguage.partitionsNoRoomTitle).font(InstallerTheme.label)
          .foregroundStyle(flavour.palette.text.color)
        Text(reason).font(InstallerTheme.caption)
          .foregroundStyle(flavour.palette.secondaryText.color)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
    }
    .padding(Space.m)
    .frame(maxWidth: .infinity, alignment: .leading)
    .partitionCard()
    .accessibilityElement(children: .combine)
  }
}

struct PartitionSectionTitle: View {
  let text: String
  var trailing: String?
  @Environment(\.installerFlavour) private var flavour

  var body: some View {
    // The Choose screen's section label ("DISTRIBUTION"), with an optional
    // figure at the right.
    HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
      SectionLabel(text: text)
        .accessibilityAddTraits(.isHeader)
      Spacer(minLength: 0)
      if let trailing {
        Text(trailing).font(InstallerTheme.caption)
          .foregroundStyle(flavour.palette.secondaryText.color)
          .monospacedDigit()
      }
    }
  }
}

private struct PartitionCardModifier: ViewModifier {
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.colorSchemeContrast) private var contrast

  func body(content: Content) -> some View {
    content
      .background(
        flavour.palette.surface.color,
        in: RoundedRectangle(cornerRadius: InstallerTheme.cardRadius, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: InstallerTheme.cardRadius, style: .continuous)
          .strokeBorder(
            contrast == .increased
              ? flavour.palette.strongBorder.color : flavour.palette.border.color,
            lineWidth: contrast == .increased ? 1.5 : 1))
  }
}

/// Shared visual container for compact row actions (`Erase…` and the
/// `⋯` menu) so every button in a partition row has the exact same height,
/// corner radius, fill, and border.
private struct PartitionRowButtonContainer: ViewModifier {
  var horizontalPadding: CGFloat = 12
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.colorSchemeContrast) private var contrast
  @State private var hovered = false

  private let shape = RoundedRectangle(
    cornerRadius: InstallerTheme.controlRadius, style: .continuous)

  func body(content: Content) -> some View {
    content
      .font(InstallerTheme.detail.weight(.medium))
      .foregroundStyle(
        isEnabled ? flavour.palette.text.color : flavour.palette.tertiaryText.color
      )
      .padding(.horizontal, horizontalPadding)
      .frame(minHeight: 28)
      .background(
        shape.fill(
          isEnabled
            ? (hovered
              ? flavour.palette.raised.color : flavour.palette.raised.color.opacity(0.85))
            : flavour.palette.raised.color.opacity(0.45))
      )
      .overlay(
        shape.strokeBorder(
          contrast == .increased
            ? flavour.palette.strongBorder.color : flavour.palette.border.color,
          lineWidth: contrast == .increased ? 1.5 : 1)
      )
      .contentShape(shape)
      .onHover { hovered = $0 }
  }
}

private struct PartitionRowButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .modifier(PartitionRowButtonContainer())
      .opacity(configuration.isPressed ? 0.75 : 1)
  }
}

extension View {
  fileprivate func partitionCard() -> some View {
    modifier(PartitionCardModifier())
  }

  /// The compact buttons inside a row.
  func partitionRowButton() -> some View {
    buttonStyle(PartitionRowButtonStyle())
  }
}

// MARK: - The disk strip

/// Diagonal hatching for unallocated space, legible in light and dark.
struct PartitionHatch: View {
  var body: some View {
    Canvas { context, size in
      var path = Path()
      var x: CGFloat = -size.height
      while x < size.width {
        path.move(to: CGPoint(x: x, y: size.height))
        path.addLine(to: CGPoint(x: x + size.height, y: 0))
        x += 6
      }
      context.stroke(path, with: .color(.primary.opacity(0.16)), lineWidth: 1)
    }
  }
}

/// The whole disk in order. Every part gets at least a sliver, so Apple's
/// small system partitions stay visible.
struct PartitionStrip: View {
  static let spacing: CGFloat = 2
  static let minimumWidth: CGFloat = 3
  /// Parts narrower than this are named on leader lines below the strip.
  static let labelWidth: CGFloat = 118

  let segments: [DiskLayoutDisplay.Segment]
  var highlighted: String?
  var height: CGFloat = 40

  var body: some View {
    GeometryReader { geometry in
      let widths = Self.widths(segments.map(\.bytes), width: geometry.size.width)
      HStack(spacing: Self.spacing) {
        ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
          PartitionSegmentView(segment: segment, width: widths[index])
            .frame(width: widths[index])
            .overlay {
              if segment.id == highlighted {
                RoundedRectangle(cornerRadius: InstallerTheme.chipRadius).strokeBorder(
                  InstallerTheme.text, lineWidth: 2)
              }
            }
        }
      }
    }
    .frame(height: height)
    .clipShape(RoundedRectangle(cornerRadius: InstallerTheme.controlRadius))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Disk")
    .accessibilityValue(
      segments.map { "\($0.name) \(PlainLanguage.bytes($0.bytes))" }.joined(separator: ", "))
  }

  /// Proportional widths that fill the strip, with a visible minimum.
  static func widths(_ bytes: [UInt64], width: CGFloat) -> [CGFloat] {
    guard !bytes.isEmpty else { return [] }
    let available = max(0, width - spacing * CGFloat(bytes.count - 1))
    let total = max(1, bytes.reduce(0, +))
    var result = bytes.map { available * CGFloat($0) / CGFloat(total) }
    let small = result.indices.filter { result[$0] < minimumWidth }
    let reserved = minimumWidth * CGFloat(small.count)
    let largeTotal = result.indices.filter { !small.contains($0) }.map { result[$0] }.reduce(0, +)
    for index in result.indices {
      if small.contains(index) {
        result[index] = minimumWidth
      } else if largeTotal > 0 {
        result[index] = result[index] * max(0, available - reserved) / largeTotal
      }
    }
    return result
  }
}

struct PartitionSegmentView: View {
  let segment: DiskLayoutDisplay.Segment
  let width: CGFloat
  @Environment(\.installerFlavour) private var flavour

  var body: some View {
    switch segment.kind {
    case .macOS:
      GeometryReader { geometry in
        ZStack(alignment: .leading) {
          flavour.palette.raised.color
          PartitionColors.macOSUsed
            .frame(
              width: geometry.size.width * CGFloat(segment.usedBytes ?? 0)
                / CGFloat(max(1, segment.bytes)))
          label(
            segment.name,
            "\(PlainLanguage.bytes(segment.bytes)) · \(PlainLanguage.bytes(segment.bytes - min(segment.bytes, segment.usedBytes ?? 0))) free",
            color: flavour.palette.text.color)
        }
      }
    case .aurora:
      ZStack {
        flavour.palette.accent.color
        label(segment.name, size, color: flavour.palette.onAccent.color)
      }
    case .otherLinux:
      ZStack {
        PartitionColors.otherLinux
        label(segment.name, size, color: flavour.palette.onAccent.color)
      }
    case .free:
      ZStack {
        flavour.palette.raised.color.opacity(0.4)
        PartitionHatch()
        label("Free", size, color: flavour.palette.secondaryText.color)
      }
    case .appleSystem:
      PartitionColors.appleSystem
    case .other:
      ZStack {
        PartitionColors.other
        label(segment.name, size, color: flavour.palette.text.color)
      }
    }
  }

  private var size: String { PlainLanguage.bytes(segment.bytes) }

  @ViewBuilder
  private func label(_ name: String, _ detail: String, color: Color) -> some View {
    if width >= PartitionStrip.labelWidth {
      VStack(alignment: .leading, spacing: Space.xxs) {
        Text(name).font(InstallerTheme.caption.weight(.semibold)).lineLimit(1)
        Text(detail).font(InstallerTheme.caption).monospacedDigit().opacity(0.85).lineLimit(1)
      }
      .foregroundStyle(color)
      .padding(.horizontal, Space.s)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

enum PartitionColors {
  static let macOSUsed = Color.primary.opacity(0.16)
  static let otherLinux = Color.primary.opacity(0.55)
  static let appleSystem = Color.primary.opacity(0.28)
  static let other = InstallerTheme.secondaryText.opacity(0.25)
}

// MARK: - Sheets

/// Erase confirmation for one row, before the removal service's own review:
/// the disk now and after, and what is and isn't touched.
struct EraseInstallationSheet: View {
  let layout: DiskLayoutDisplay
  let row: DiskLayoutDisplay.Row
  let onCancel: () -> Void
  let onErase: () -> Void
  @Environment(\.installerFlavour) private var flavour
  @AccessibilityFocusState private var titleFocused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: Space.m) {
      HStack(alignment: .top, spacing: Space.m) {
        InstallationIcon(icon: row.icon, size: 44)
        VStack(alignment: .leading, spacing: Space.xxs) {
          Text(row.canReclaimSpace ? "Delete the unused Linux partitions?" : "Erase \(row.name)?")
            .font(InstallerTheme.sheetTitle)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($titleFocused)
          Text("Everything in it is deleted. This can’t be undone.")
            .font(InstallerTheme.detail).foregroundStyle(flavour.palette.secondaryText.color)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      VStack(alignment: .leading, spacing: Space.xs) {
        PartitionSectionTitle(text: "Now")
        PartitionStrip(segments: layout.segments, highlighted: row.id)
        PartitionSectionTitle(text: "After").padding(.top, Space.xs)
        PartitionStrip(segments: layout.afterErasing(row.id) ?? layout.segments)
      }
      VStack(alignment: .leading, spacing: Space.xs) {
        Label(EraseSheetText.removes(row), systemImage: "trash")
        if let freed = layout.freeBytesAfterErasing(row.id) {
          Label(EraseSheetText.leaves(freed), systemImage: "square.dashed")
        }
        if let keptText {
          Label(keptText, systemImage: "checkmark.circle")
        }
        Label(
          "Next, the removal service checks the disk again, shows exactly what it erases, and asks for your password.",
          systemImage: "lock")
      }
      .font(InstallerTheme.detail).foregroundStyle(flavour.palette.secondaryText.color)
      .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: Space.m) {
        Spacer()
        Button("Cancel", action: onCancel)
          .auroraSecondaryButton(size: .large).keyboardShortcut(.cancelAction)
        Button("Erase…", role: .destructive, action: onErase)
          .auroraDangerButton(size: .large)
      }
      .padding(.top, Space.xs)
    }
    .padding(Space.xl)
    .frame(width: 560)
    .foregroundStyle(flavour.palette.text.color)
    .background(flavour.palette.background.color)
    .onAppear { titleFocused = true }
  }

  /// Every other row, macOS included: nothing else changes.
  private var keptText: String? {
    let others = layout.rows.filter { $0.id != row.id }.map(\.name)
    guard !others.isEmpty else { return nil }
    let list =
      others.count == 1
      ? others[0] : others.dropLast().joined(separator: ", ") + " and " + others[others.count - 1]
    return "\(list) \(others.count == 1 ? "stays as it is" : "stay as they are")."
  }
}

/// Reset: the existing preserved Stage 1 reinstall for this row.
struct ResetInstallationSheet: View {
  let row: DiskLayoutDisplay.Row
  let selection: AuroraInstallationSelection
  let onCancel: () -> Void
  let onReset: () -> Void
  @Environment(\.installerFlavour) private var flavour
  @AccessibilityFocusState private var titleFocused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: Space.m) {
      HStack(alignment: .top, spacing: Space.m) {
        InstallationIcon(icon: row.icon, size: 44)
        VStack(alignment: .leading, spacing: Space.xxs) {
          Text("Reset \(row.name)?")
            .font(InstallerTheme.sheetTitle)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($titleFocused)
          Text(
            "Installs a fresh system in the same \(PlainLanguage.bytes(row.bytes)). The startup volume stays, so you don’t need Recovery again."
          )
          .font(InstallerTheme.detail).foregroundStyle(flavour.palette.secondaryText.color)
          .fixedSize(horizontal: false, vertical: true)
        }
      }
      VStack(alignment: .leading, spacing: Space.xs) {
        PartitionSectionTitle(text: "Installs")
        Text(systemName).font(InstallerTheme.label)
        Text("To install a different system, use Choose a system first.")
          .font(InstallerTheme.caption).foregroundStyle(flavour.palette.secondaryText.color)
      }
      CautionCallout(
        text: "Everything on this installation is erased, including home folders. Back up first.")
      // Return never starts an erase: Reset has no default shortcut.
      HStack(spacing: Space.m) {
        Spacer()
        Button("Cancel", action: onCancel)
          .auroraSecondaryButton(size: .large).keyboardShortcut(.cancelAction)
        Button("Reset…", role: .destructive, action: onReset)
          .auroraDangerButton(size: .large)
      }
    }
    .padding(Space.xl)
    .frame(width: 560)
    .foregroundStyle(flavour.palette.text.color)
    .background(flavour.palette.background.color)
    .onAppear { titleFocused = true }
  }

  private var systemName: String {
    selection.distribution.supportsDesktop
      ? "\(selection.distribution.title) with \(selection.desktop.title)"
      : selection.distribution.title
  }
}
