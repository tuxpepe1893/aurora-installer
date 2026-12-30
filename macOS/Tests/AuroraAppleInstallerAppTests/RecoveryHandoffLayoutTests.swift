#if os(macOS)
  import AppKit
  import SwiftUI
  import XCTest
  import AuroraAppleInstallerTrustCore
  @testable import AuroraAppleInstallerApp

  /// The "One restart to finish" page at the window's minimum, default and a
  /// large size: the "Shut down this Mac now?" dialog sits low in the window,
  /// centred across it, under the art and the steps and above the footer.
  @MainActor
  final class RecoveryHandoffLayoutTests: XCTestCase {
    private static let sizes = [
      CGSize(width: 800, height: 580), CGSize(width: 840, height: 680),
      CGSize(width: 1440, height: 900),
    ]
    /// Short, typical, and the longest name the page shows (a twin disk's ID).
    private static let names = [
      "Aurora",
      "Aurora Debian Testing (236 GB)",
      "Aurora, based on Debian testing (236 GB)",
      "Aurora, based on Debian testing (236 GB · ID 1B7DC7DF)",
    ]

    func testAnotherStartupDiskAsksForThePassword() {
      typealias Copy = RecoveryHandoffView.Copy
      let name = "Aurora Debian Testing"
      XCTAssertTrue(Copy.needsStartupDisk(RecoveryStartupDiskRefusal.summary))
      XCTAssertTrue(
        Copy.failure(RecoveryStartupDiskRefusal.summary, pick: name).contains("chooses \(name)"))
      XCTAssertTrue(Copy.startupDisk(pick: name).description.contains("choose \(name) as"))
      for other in [
        nil, "Couldn’t verify the selected startup disk.", RecoveryStartupDiskRefusal.notChanged,
      ] {
        XCTAssertFalse(Copy.needsStartupDisk(other))
        XCTAssertTrue(Copy.failure(other, pick: name).contains("needs a fix first"))
      }
    }

    @MainActor private final class FrameBox {
      var frames: [String: CGRect] = [:]
    }

    private func layout(
      _ size: CGSize, name: String, dialog: Bool = true
    ) -> [String: CGRect] {
      let window = NSWindow(
        contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      let box = FrameBox()
      let hosting = NSHostingView(
        rootView: RecoveryHandoffView(
          volumeName: name, device: .simulation,
          onLayoutFrame: { id, frame in box.frames[id] = frame },
          showingShutdownConfirmation: dialog
        )
        .frame(width: size.width, height: size.height))
      hosting.sizingOptions = []
      hosting.frame = CGRect(origin: .zero, size: size)
      window.contentView = hosting
      for _ in 0..<10 {
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
      }
      window.orderOut(nil)
      return box.frames
    }

    func testTheDialogWaitsForShutDown() {
      let frames = layout(Self.sizes[1], name: Self.names[0], dialog: false)
      XCTAssertNotNil(frames["handoff-steps"])
      XCTAssertNil(frames["handoff-dialog"])
    }

    func testDialogSitsLowUnderTheArtAndTheSteps() throws {
      for size in Self.sizes {
        for name in Self.names {
          let frames = layout(size, name: name)
          let label = "\(Int(size.width))x\(Int(size.height)) \(name) \(frames)"
          let art = try XCTUnwrap(frames["handoff-art"], label)
          let steps = try XCTUnwrap(frames["handoff-steps"], label)
          let qr = try XCTUnwrap(frames["handoff-qr"], label)
          let dialog = try XCTUnwrap(frames["handoff-dialog"], label)
          let note = try XCTUnwrap(frames["handoff-note"], label)
          // SwiftUI's global space runs top down, from the window's corner.
          XCTAssertEqual(dialog.midX, size.width / 2, accuracy: 1, "not centred: \(label)")
          XCTAssertEqual(
            dialog.maxY, size.height - RecoveryHandoffView.dialogBottom, accuracy: 1,
            "not low: \(label)")
          XCTAssertEqual(
            dialog.width, RecoveryHandoffView.dialogWidth, accuracy: 1, "width: \(label)")
          // Nothing meets the dialog: the picture, QR code and step 3 end above
          // it, and the footer starts below it.
          XCTAssertLessThanOrEqual(
            art.maxY + Space.m, dialog.minY, "the dialog covers the art: \(label)")
          XCTAssertLessThanOrEqual(
            steps.maxY + Space.m, dialog.minY, "the dialog meets step 3: \(label)")
          XCTAssertLessThanOrEqual(
            qr.maxY + Space.m, dialog.minY, "the dialog covers the QR code: \(label)")
          XCTAssertEqual(qr.width, qr.height, accuracy: 1, "QR code not square: \(label)")
          XCTAssertGreaterThanOrEqual(qr.width, 56, "QR code too small to scan: \(label)")
          XCTAssertLessThanOrEqual(
            dialog.maxY + Space.l, note.minY, "the dialog meets the footer: \(label)")
          // The picture keeps a useful size and the steps stay on the page.
          XCTAssertGreaterThanOrEqual(art.width, 220, "the art is too small: \(label)")
          if size.height >= 680 {
            XCTAssertGreaterThanOrEqual(art.width, 400, "the art shrank: \(label)")
          }
          XCTAssertGreaterThan(art.minY, 100, "the art meets the step bar: \(label)")
          XCTAssertGreaterThan(steps.minY, 100, "the steps meet the step bar: \(label)")
          // The dialog's words keep their padding inside it.
          XCTAssertGreaterThanOrEqual(
            dialog.height, 2 * RecoveryHandoffView.dialogPadding + 32, "squeezed: \(label)")
        }
      }
    }
  }
#endif
