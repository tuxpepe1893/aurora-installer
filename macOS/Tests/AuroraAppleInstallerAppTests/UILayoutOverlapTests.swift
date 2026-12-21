#if os(macOS)
  import AppKit
  import AuroraAppleInstallerTrustCore
  import AuroraInstallerUXCore
  import SwiftUI
  import XCTest
  @testable import AuroraAppleInstallerApp

  /// Automated fit, clipping, and text/control overlap audit across both
  /// flavours (Aurora + Omarchy), light + dark appearances, at 800×580,
  /// 840×680, and 1024×768. Fails if any sibling text/control frames collide
  /// or extend outside the window bounds, or if a core page clips inside a
  /// scroll view at the default / large window sizes.
  @MainActor
  final class UILayoutOverlapTests: XCTestCase {
    private static let sizes: [CGSize] = [
      CGSize(width: 800, height: 580),
      CGSize(width: 840, height: 680),
      CGSize(width: 1024, height: 768),
    ]

    private static func makeSamplePlan(developerMode: Bool = false) -> PlanDisplay {
      var plan = PlanDisplay(
        diskTotalBytes: 994_662_584_320,
        auroraBytes: 137_438_953_472,
        bindingDigest: "sha256:" + String(repeating: "a", count: 64),
        isResizable: true,
        minimumBytes: 32_000_000_000,
        maximumBytes: 500_000_000_000,
        releaseDescription: "Nightly · verified image",
        macOSFreeBeforeAllocationBytes: 320_000_000_000,
        recommendedAuroraBytes: 137_438_953_472)
      plan.permitsHostProxy = developerMode
      return plan
    }

    private func audit<V: View>(
      _ label: String,
      size: CGSize,
      flavour: InstallerFlavour,
      dark: Bool,
      requireNoScrollOverflow: Bool = false,
      @ViewBuilder _ content: () -> V
    ) {
      let window = NSWindow(
        contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      window.appearance = appearance

      let root = content()
        .environment(\.installerFlavour, flavour)
        .environment(\.installerArtworkSettled, true)
        .environment(\.installerDrawsBorderedButtons, true)
        .environment(\.colorScheme, dark ? .dark : .light)
        .preferredColorScheme(dark ? .dark : .light)
        .frame(width: size.width, height: size.height)

      let host = NSHostingView(rootView: root)
      host.sizingOptions = []
      host.appearance = appearance
      host.frame = CGRect(origin: .zero, size: size)
      window.contentView = host

      for _ in 0..<8 {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.015))
      }
      defer {
        window.contentView = nil
        window.close()
      }

      let windowBounds = host.bounds.insetBy(dx: -2, dy: -2)
      var leafFrames: [(String, CGRect)] = []
      var scrollOverflows: [String] = []

      func walk(_ view: NSView, insideScroll: Bool) {
        guard !view.isHidden, view.alphaValue > 0.01 else { return }
        if let scroll = view as? NSScrollView, let doc = scroll.documentView {
          let docH = doc.frame.height
          let clipH = scroll.contentView.bounds.height
          if requireNoScrollOverflow && docH > clipH + 2 {
            scrollOverflows.append(
              "scroll overflow docHeight=\(Int(docH)) > clipHeight=\(Int(clipH))")
          }
          // Walk scroll content for sibling collisions, skipping bounds check if scroll allowed.
          for sub in view.subviews { walk(sub, insideScroll: true) }
          return
        }
        let isLeafControl = (view is NSTextField) || (view is NSButton)
        if isLeafControl {
          let rect = view.convert(view.bounds, to: host)
          if rect.width > 1, rect.height > 1 {
            let desc: String
            if let tf = view as? NSTextField {
              desc = "Text(\(tf.stringValue.prefix(24)))"
            } else if let btn = view as? NSButton {
              desc = "Button(\(btn.title.prefix(24)))"
            } else {
              desc = String(describing: type(of: view))
            }
            if !insideScroll {
              let ctx =
                "\(label) [\(flavour.id.rawValue) \(dark ? "dark" : "light") \(Int(size.width))x\(Int(size.height))]"
              XCTAssertTrue(
                windowBounds.contains(rect),
                "\(ctx): \(desc) frame \(rect) outside window \(windowBounds)")
            }
            leafFrames.append((desc, rect))
          }
          return
        }
        for sub in view.subviews { walk(sub, insideScroll: insideScroll) }
      }

      walk(host, insideScroll: false)

      let ctx =
        "\(label) [\(flavour.id.rawValue) \(dark ? "dark" : "light") \(Int(size.width))x\(Int(size.height))]"
      for overflow in scrollOverflows {
        XCTFail("\(ctx): \(overflow)")
      }

      // Check pairwise overlap of visible leaf controls/texts.
      for i in 0..<leafFrames.count {
        for j in (i + 1)..<leafFrames.count {
          let a = leafFrames[i]
          let b = leafFrames[j]
          let inter = a.1.intersection(b.1)
          if !inter.isNull, inter.width > 2, inter.height > 2 {
            XCTFail(
              "\(ctx): overlap between \(a.0) \(a.1) and \(b.0) \(b.1) (inter=\(inter))")
          }
        }
      }
    }

    func testInstallStatsSheetFitsTheSmallestWindowWithLargerText() throws {
      let smallest = Self.sizes[0]
      let preview = (1...24).map { "  \"field_\($0)\" : \"value\"" }.joined(separator: "\n")
      for textSize: CGFloat in [13, 17, 20, 28] {
        var frames: [String: CGRect] = [:]
        var sheet = InstallStatsSheet(preview: preview, system: "Fedora", onDone: {})
        sheet.textFont = .system(size: textSize)
        sheet.onFrame = { frames[$0] = $1 }
        let host = NSHostingView(rootView: sheet)
        let window = NSWindow(
          contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless],
          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for _ in 0..<8 {
          host.layoutSubtreeIfNeeded()
          RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
        XCTAssertLessThanOrEqual(host.fittingSize.width, smallest.width, "text \(textSize)")
        XCTAssertLessThanOrEqual(host.fittingSize.height, smallest.height - 24, "text \(textSize)")
        let content = try XCTUnwrap(frames["content"])
        let footer = try XCTUnwrap(frames["footer"])
        XCTAssertGreaterThanOrEqual(content.minY, -0.5, "text \(textSize)")
        XCTAssertGreaterThan(content.height, 200, "text \(textSize)")
        XCTAssertGreaterThanOrEqual(footer.minY, content.maxY, "text \(textSize)")
        XCTAssertLessThanOrEqual(
          footer.maxY, InstallStatsSheet.size.height - Space.l, "text \(textSize)")
        window.contentView = nil
        window.close()
      }
    }

    func testCoreScreensFitWithoutOverlapAcrossSizesAndFlavours() {
      let flavours: [InstallerFlavour] = [.omarchy, .aurora]
      for flavour in flavours {
        let target: DistributionDescriptor = flavour.id == .omarchy ? .omarchy : .fedora
        let selection = AuroraInstallationSelection(target)
        let plan = Self.makeSamplePlan(developerMode: false)
        let devPlan = Self.makeSamplePlan(developerMode: true)
        let progress = InstallProgressDisplay(
          phaseTitle: "Setting up the Aurora boot layer",
          stepIndex: 2,
          stepFractions: [1, 1, 0.65, 0],
          stepLabels: [
            "Preparing disk", "Creating macOS stub", "Copying Aurora",
            "Preparing first startup",
          ],
          feed: [],
          degraded: false,
          startedAt: Date(timeIntervalSinceReferenceDate: 0))

        for size in Self.sizes {
          let mustFitWithoutScroll = size.height >= 680
          for dark in [false, true] {
            // 1. Welcome / Chooser
            audit(
              "welcome", size: size, flavour: flavour, dark: dark,
              requireNoScrollOverflow: mustFitWithoutScroll
            ) {
              AuroraWelcomeView(
                selection: .constant(selection), device: .simulation, channel: .testing,
                distributions: flavour.offered(from: DistributionRegistry.installable),
                onContinue: {})
            }

            // 2. Space (macOS resize, other-container resize, and fixed free-space)
            let freePlan = PlanDisplay(
              diskTotalBytes: 512_000_000_000, auroraBytes: 192_000_000_000,
              bindingDigest: "sha256:" + String(repeating: "b", count: 64),
              isResizable: false, minimumBytes: 192_000_000_000, maximumBytes: 192_000_000_000,
              targetDescription: "Internal storage · Use free space",
              fixedMacOSBytes: 256_000_000_000, allocationSource: .freeExtent,
              baselineMacOSBytes: 256_000_000_000, otherAllocatedBytes: 64_000_000_000)
            let otherPlan = PlanDisplay(
              diskTotalBytes: 512_000_000_000, auroraBytes: 128_000_000_000,
              bindingDigest: "sha256:" + String(repeating: "c", count: 64),
              isResizable: true, minimumBytes: 32_000_000_000, maximumBytes: 160_000_000_000,
              targetDescription: "Internal storage · Resize Work",
              fixedMacOSBytes: 256_000_000_000, allocationSource: .otherContainerResize,
              baselineMacOSBytes: 256_000_000_000, otherAllocatedBytes: 208_000_000_000)
            for (spaceLabel, spacePlan) in [
              ("space", plan), ("space-free", freePlan), ("space-other", otherPlan),
            ] {
              audit(
                spaceLabel, size: size, flavour: flavour, dark: dark,
                requireNoScrollOverflow: true
              ) {
                InstallerPage(
                  header: InstallerPageHeader(device: .simulation, channel: .testing),
                  step: .space, title: "How much space for \(target.shortTitle)?"
                ) {
                  SpaceSplitCard(
                    plan: spacePlan, targetName: target.shortTitle,
                    onSizeChosen: { _ in })
                } note: {
                  Text(OmarchyStrings.current.diskIntro)
                } actions: {
                  Button(OmarchyStrings.current.back) {}.auroraSecondaryButton()
                  Button("Continue") {}.auroraPrimaryButton()
                }
              }
            }

            // 3. Review / Ready to install (the exact screen Ryan flagged for overlap!)
            for dev in [false, true] {
              let p = dev ? devPlan : plan
              audit(
                dev ? "review-dev" : "review", size: size, flavour: flavour, dark: dark,
                requireNoScrollOverflow: true
              ) {
                InstallerPage(
                  header: InstallerPageHeader(device: .simulation, channel: .testing),
                  step: .review,
                  title: flavour.id == .omarchy
                    ? OmarchyStrings.current.summaryPrompt : "Ready to install",
                  scrolls: true
                ) {
                  ReadyToInstallView(
                    plan: p, target: target, selection: selection,
                    allocationBytes: p.auroraBytes,
                    encryption: .constant(target.encryptsByDefault),
                    encryptionEnabled: true, developerMode: dev,
                    onChangeSystem: flavour.allowsDistributionPicker ? {} : nil,
                    onChangeSpace: {},
                    // A developer installation has no report to offer.
                    installStats: dev
                      ? nil
                      : InstallStatsChoice(
                        isOn: .constant(false), enabled: true, preview: "{}", system: nil)
                  ) {
                    EmptyView()
                  }
                } note: {
                  Text(p.releaseDescription)
                } actions: {
                  Button(OmarchyStrings.current.changeIt) {}.auroraSecondaryButton()
                  Button(OmarchyStrings.current.installYes) {}.auroraPrimaryButton()
                }
              }
            }

            // 4. Installing
            audit(
              "installing", size: size, flavour: flavour, dark: dark,
              requireNoScrollOverflow: true
            ) {
              InstallerPage(
                header: InstallerPageHeader(device: .simulation, channel: .testing),
                step: .install, centersContent: true, scrolls: true, grows: true
              ) {
                InstallPanel(progress: progress, targetName: target.shortTitle)
              } note: {
                EmptyView()
              } actions: {
                Text(PlainLanguage.installWarning)
                  .font(InstallerTheme.detail.weight(.medium))
                  .foregroundStyle(InstallerTheme.secondaryText)
              }
            }

            // 5. Done / Finish
            audit(
              "done", size: size, flavour: flavour, dark: dark,
              requireNoScrollOverflow: true
            ) {
              InstallerDoneView(
                headline: flavour.id == .omarchy
                  ? OmarchyStrings.current.finishTitle : "You’re all set",
                detail: "Restart your Mac to start \(target.shortTitle).",
                targetName: target.shortTitle, restartMessage: nil
              ) {
                Button(flavour.id == .omarchy ? OmarchyStrings.current.finishReboot : "Restart") {}
                  .auroraPrimaryButton()
              }
            }

            // 6. Developer setup
            audit("developer-setup", size: size, flavour: flavour, dark: dark) {
              DeveloperSetupView(
                device: .simulation, channel: .edge, backend: SimulatedDeveloperSetup(),
                onContinue: { _ in }, onErase: {})
            }
          }
        }
      }
    }
  }
#endif
