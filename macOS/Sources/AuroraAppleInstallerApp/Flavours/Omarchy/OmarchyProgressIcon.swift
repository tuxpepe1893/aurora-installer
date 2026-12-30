import AuroraInstallerUXCore
import SwiftUI

/// Exact Swift port of Omarchy's real installer progress mark from
/// `omacom/omarchy @885482ad install/provisioning/progress-icon.sh` (MIT, ©
/// David Heinemeier Hansson), driven by `omacom/omarchy-iso @7483a22d
/// omarchy-install-dashboard` (MIT, © Anton Hvornum).
///
/// The 15×15 `iconMask` and the 16 trace segments match `progress_icon_build()`
/// verbatim: starting at the bottom-middle gap `(7, 14)`, tracing left along
/// the bottom, up the outer left edge, across to the top cross `(7, 0)`, down
/// into the inner maze with its left and bottom bridges, then finishing from
/// `(7, 0)` around the outer right edge down to `(9, 14)`.
///
/// Progress is monotonic per-mille (`0...1000`) with upstream's easing step
/// `(target - display + 3) / 4` and <=5-frame finish, rendered as crisp vector
/// pixels in a SwiftUI `Canvas`. Untraced pixels draw in theme indigo and
/// traced pixels repaint in mint-jade (matching the real Omarchy installer
/// recording). With Reduce Motion or settled artwork (screenshot harness),
/// the mark renders statically at the current progress with no timer.
struct OmarchyProgressIconTrace: Sendable, Equatable {
  /// Upstream 15×15 `ICON_MASK`, one row per line.
  static let mask: [String] = [
    "111111111111111",
    "100000010000001",
    "101111110001101",
    "101000000000101",
    "101000000000101",
    "101000000000101",
    "101000000000101",
    "111000000000101",
    "101000000000101",
    "101000000000101",
    "101000000000101",
    "101000000000101",
    "101111111111101",
    "100000010000001",
    "111111110111111",
  ]

  static let gridSize = 15

  /// The 16 ordered trace segments from upstream `progress_icon_build()`.
  static let segments: [(x1: Int, y1: Int, x2: Int, y2: Int)] = [
    (7, 14, 0, 14),
    (0, 14, 0, 0),
    (0, 0, 7, 0),
    (7, 0, 7, 2),
    (7, 2, 2, 2),
    (2, 2, 2, 7),
    (2, 7, 0, 7),
    (2, 7, 2, 12),
    (2, 12, 7, 12),
    (7, 12, 7, 14),
    (7, 12, 12, 12),
    (12, 12, 12, 2),
    (12, 2, 11, 2),
    (7, 0, 14, 0),
    (14, 0, 14, 14),
    (14, 14, 9, 14),
  ]

  struct Cell: Sendable, Equatable {
    let x: Int
    let y: Int
  }

  /// Resolution multiplier per 15×15 grid cell (subdivisions = 1 reproduces
  /// the exact 15×15 cells; subdivisions = 4 gives smooth 60×60 stroke fill).
  let subdivisions: Int
  let resolution: Int
  /// Ordered subgrid pixels visited along the 16 segments (deduplicated on
  /// first visit, matching `progress_icon_pixel()`).
  let orderedPixels: [Cell]
  /// Every filled pixel from `mask` (drawn solid when per-mille == 1000).
  let filledPixels: [Cell]

  var totalSteps: Int { orderedPixels.count }

  /// Number of traced pixels for a per-mille progress `0...1000`.
  func drawnCount(forPerMille pm: Int) -> Int {
    let clamped = min(1000, max(0, pm))
    return clamped * totalSteps / 1000
  }

  static func build(subdivisions: Int = 4) -> OmarchyProgressIconTrace {
    let scale = max(1, subdivisions)
    let size = gridSize * scale
    var seen = Array(repeating: false, count: size * size)
    var order: [Cell] = []
    order.reserveCapacity(120 * scale * scale)

    func visit(_ x: Int, _ y: Int) {
      let index = y * size + x
      guard !seen[index] else { return }
      seen[index] = true
      order.append(Cell(x: x, y: y))
    }

    for seg in segments {
      if seg.y1 == seg.y2 {
        let forward = seg.x2 >= seg.x1
        let fromX = forward ? seg.x1 * scale : (seg.x1 + 1) * scale - 1
        let toX = forward ? (seg.x2 + 1) * scale : seg.x2 * scale - 1
        let step = forward ? 1 : -1
        var x = fromX
        while x != toX {
          for y in (seg.y1 * scale)..<((seg.y1 + 1) * scale) {
            visit(x, y)
          }
          x += step
        }
      } else {
        let forward = seg.y2 >= seg.y1
        let fromY = forward ? seg.y1 * scale : (seg.y1 + 1) * scale - 1
        let toY = forward ? (seg.y2 + 1) * scale : seg.y2 * scale - 1
        let step = forward ? 1 : -1
        var y = fromY
        while y != toY {
          for x in (seg.x1 * scale)..<((seg.x1 + 1) * scale) {
            visit(x, y)
          }
          y += step
        }
      }
    }

    var filled: [Cell] = []
    for (row, line) in mask.enumerated() {
      for (col, ch) in line.enumerated() where ch == "1" {
        for dy in 0..<scale {
          for dx in 0..<scale {
            filled.append(Cell(x: col * scale + dx, y: row * scale + dy))
          }
        }
      }
    }

    return OmarchyProgressIconTrace(
      subdivisions: scale, resolution: size, orderedPixels: order, filledPixels: filled)
  }

  /// Cached smooth trace (60×60) for rendering.
  static let standard = build(subdivisions: 4)
  /// Cached 1× trace (15×15) matching upstream's exact unit grid.
  static let unit = build(subdivisions: 1)
}

/// Monotonic per-mille progress easing matching `progress_icon_frame()` and
/// `progress_icon_finish()` from upstream `progress-icon.sh`.
struct OmarchyProgressEasing: Sendable, Equatable {
  private(set) var targetPerMille: Int = 0
  private(set) var displayPerMille: Int = 0
  /// Fixed step locked when finishing (`target == 1000`), matching upstream
  /// `progress_icon_finish()` so completion always takes at most 5 frames.
  private var finishStep: Int?

  /// Sets a new target per-mille; clamped to `0...1000` and never moves backwards.
  mutating func setTarget(_ perMille: Int) {
    let clamped = min(1000, max(0, perMille))
    if clamped > targetPerMille {
      targetPerMille = clamped
      if clamped >= 1000, finishStep == nil {
        let remaining = max(0, 1000 - displayPerMille)
        finishStep = max(50, (remaining + 4) / 5)
      }
    }
  }

  /// Advances one 10 Hz frame toward `targetPerMille` using upstream's formula:
  /// normal step `(target - display + 3) / 4`; finish (`target == 1000`) uses
  /// the fixed `finishStep` so completion finishes in <= 5 frames.
  mutating func advanceFrame() {
    guard displayPerMille < targetPerMille else { return }
    if targetPerMille >= 1000 {
      let step = finishStep ?? max(50, (1000 - displayPerMille + 4) / 5)
      finishStep = step
      displayPerMille = min(1000, displayPerMille + step)
    } else {
      let step = (targetPerMille - displayPerMille + 3) / 4
      displayPerMille = min(targetPerMille, displayPerMille + step)
    }
  }

  /// Jumps directly to `targetPerMille` (Reduce Motion / settled snapshot mode).
  mutating func settleImmediately() {
    displayPerMille = targetPerMille
  }

  var percentage: Int { displayPerMille / 10 }
  var isSolidComplete: Bool { displayPerMille >= 1000 }
}

/// The vector Omarchy progress icon Canvas (15×15 maze traced from indigo to
/// jade), sized squarely and crisp at every Retina scale.
struct OmarchyProgressMark: View {
  /// Per-mille `0...1000` progress to draw.
  let perMille: Int
  var trace: OmarchyProgressIconTrace = .standard

  @Environment(\.colorScheme) private var colorScheme

  /// Untraced stroke: vibrant theme indigo (matches Ryan's reference video).
  private var untracedColor: Color {
    colorScheme == .dark ? OmarchyPalette.rgb(0x2E3ACF) : OmarchyPalette.rgb(0x3B47C4)
  }

  /// Traced stroke: bright mint-jade in dark mode, Osaka Jade ink in light mode.
  private var tracedColor: Color {
    colorScheme == .dark ? OmarchyPalette.rgb(0xB8ECC8) : OmarchyPalette.jadeInk
  }

  var body: some View {
    Canvas { context, size in
      let side = min(size.width, size.height)
      let cell = side / CGFloat(trace.resolution)
      let originX = (size.width - side) / 2
      let originY = (size.height - side) / 2
      // Slight overlap prevents hairline seams at non-integer scale factors.
      let bleed: CGFloat = 0.35

      let solid = perMille >= 1000
      let drawn = trace.drawnCount(forPerMille: perMille)

      if solid {
        var path = Path()
        for p in trace.filledPixels {
          path.addRect(
            CGRect(
              x: originX + CGFloat(p.x) * cell - bleed / 2,
              y: originY + CGFloat(p.y) * cell - bleed / 2,
              width: cell + bleed,
              height: cell + bleed))
        }
        context.fill(path, with: .color(tracedColor))
      } else {
        var untracedPath = Path()
        var tracedPath = Path()
        for (index, p) in trace.orderedPixels.enumerated() {
          let rect = CGRect(
            x: originX + CGFloat(p.x) * cell - bleed / 2,
            y: originY + CGFloat(p.y) * cell - bleed / 2,
            width: cell + bleed,
            height: cell + bleed)
          if index < drawn {
            tracedPath.addRect(rect)
          } else {
            untracedPath.addRect(rect)
          }
        }
        context.fill(untracedPath, with: .color(untracedColor))
        if drawn > 0 {
          context.fill(tracedPath, with: .color(tracedColor))
        }
      }
    }
    .aspectRatio(1, contentMode: .fit)
    .accessibilityElement()
    .accessibilityLabel("Omarchy install progress")
    .accessibilityValue("\(min(100, max(0, perMille / 10))) percent")
  }
}

/// Complete Omarchy Installing screen panel: the traced 15×15 progress icon,
/// centered percentage in jade, dim current status line, and dim rotating
/// `Tip: ...` line from upstream `progress.tip.*`. Fits cleanly inside
/// 800×580, 840×680, and larger windows without clipping.
struct OmarchyInstallingView: View {
  let progress: InstallProgressDisplay
  let targetName: String
  var strings: OmarchyStrings = .current

  @Environment(\.installerFlavour) private var flavour
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.installerArtworkSettled) private var settled
  @State private var easing = OmarchyProgressEasing()

  /// Computes a smooth per-mille (`0...1000`) value from the engine's step
  /// fractions so the trace advances continuously as each step runs.
  nonisolated static func perMille(for progress: InstallProgressDisplay) -> Int {
    let count = max(progress.stepLabels.count, 1)
    let sum: Double = (0..<count).reduce(0) { total, idx in
      if progress.stepFractions.indices.contains(idx) {
        return total + min(1, max(0, progress.stepFractions[idx]))
      }
      return total + (idx < progress.stepIndex ? 1 : 0)
    }
    // Keep at least 10‰ once started (matches upstream POS=10) and cap at
    // 990‰ until every step reaches 1.0.
    let raw = Int((sum / Double(count) * 1000).rounded())
    if raw >= 1000 { return 1000 }
    return max(10, min(990, raw))
  }

  private var targetPerMille: Int { Self.perMille(for: progress) }

  private var shownPerMille: Int {
    (reduceMotion || settled) ? targetPerMille : max(easing.displayPerMille, 10)
  }

  private var currentStatusLine: String {
    if progress.stepLabels.indices.contains(progress.stepIndex) {
      let raw = progress.stepLabels[progress.stepIndex]
      return InstallPanel.label(raw, targetName: targetName, flavour: .omarchy)
    }
    return InstallPanel.phaseLine(progress.phaseTitle)
  }

  func guidance(at date: Date, reduceMotion: Bool) -> String {
    if let note = progress.resizeNote(at: date) { return note }
    let elapsed = reduceMotion ? 0 : max(0, Int(date.timeIntervalSince(progress.startedAt)))
    return strings.tipLine(at: elapsed)
  }

  var body: some View {
    VStack(spacing: Space.l) {
      OmarchyProgressMark(perMille: shownPerMille)
        .frame(width: 176, height: 176)

      VStack(spacing: Space.s) {
        Text("\(shownPerMille / 10)%")
          .font(.system(.title2, design: .monospaced).weight(.bold))
          .monospacedDigit()
          .foregroundStyle(flavour.palette.accent.color)
          .accessibilityAddTraits(.updatesFrequently)

        Text(currentStatusLine)
          .font(InstallerTheme.body)
          .foregroundStyle(flavour.palette.secondaryText.color)
          .lineLimit(1)
          .truncationMode(.tail)
          .accessibilityAddTraits(.isHeader)

        Group {
          // Reduce Motion freezes rotating tips, but the disk guidance still changes with time.
          if settled || (reduceMotion && !progress.isMakingRoomOnDisk) {
            Text(guidance(at: progress.startedAt, reduceMotion: true))
          } else {
            TimelineView(.periodic(from: progress.startedAt, by: 8)) { context in
              Text(guidance(at: context.date, reduceMotion: reduceMotion))
            }
          }
        }
        .font(InstallerTheme.detail)
        .foregroundStyle(flavour.palette.tertiaryText.color)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 560)
      }

      if progress.degraded {
        VStack(spacing: Space.xs) {
          Text(PlainLanguage.installDegraded).auroraHelpText()
          InstallerDetailsButton(
            title: "Show activity",
            text: progress.feed.isEmpty
              ? "No activity yet." : progress.feed.map(\.text).joined(separator: "\n"))
        }
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, Space.s)
    .onAppear {
      easing.setTarget(targetPerMille)
      if reduceMotion || settled {
        easing.settleImmediately()
      }
    }
    .onChange(of: targetPerMille) { _, newValue in
      easing.setTarget(newValue)
      if reduceMotion || settled {
        easing.settleImmediately()
      }
    }
    .task(id: reduceMotion || settled) {
      guard !reduceMotion && !settled else {
        easing.setTarget(targetPerMille)
        easing.settleImmediately()
        return
      }
      while !Task.isCancelled {
        easing.setTarget(targetPerMille)
        easing.advanceFrame()
        try? await Task.sleep(for: .milliseconds(100))
      }
    }
  }
}

#Preview("Omarchy progress mark") {
  HStack(spacing: 24) {
    OmarchyProgressMark(perMille: 0).frame(width: 120, height: 120)
    OmarchyProgressMark(perMille: 260).frame(width: 120, height: 120)
    OmarchyProgressMark(perMille: 730).frame(width: 120, height: 120)
    OmarchyProgressMark(perMille: 1000).frame(width: 120, height: 120)
  }
  .padding(30)
  .background(OmarchyPalette.ink)
  .environment(\.colorScheme, .dark)
}
