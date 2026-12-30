#if os(macOS)
  import AppKit
  import CoreImage
  import XCTest
  @testable import AuroraAppleInstallerApp

  @MainActor
  final class RecoveryHandoffViewTests: XCTestCase {
    func testGuideQRCodeEncodesAndDecodesRecoveryGuideURL() throws {
      let url = RecoveryHandoffView.Copy.guideURL
      XCTAssertEqual(url.absoluteString, "https://aurorasilicon.org/docs/recovery/")
      let image = try XCTUnwrap(RecoveryGuideQRCode.image(for: url))
      XCTAssertGreaterThanOrEqual(image.size.width, 200)
      XCTAssertEqual(image.size.width, image.size.height)

      let cgImage = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
      let ciImage = CIImage(cgImage: cgImage)
      let detector = try XCTUnwrap(
        CIDetector(
          ofType: CIDetectorTypeQRCode, context: nil,
          options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
      let decoded = detector.features(in: ciImage)
        .compactMap { ($0 as? CIQRCodeFeature)?.messageString }
      XCTAssertEqual(decoded, [url.absoluteString])
    }

    func testDeclinedShutdownIsAnInstructionWithOneLinePerIdea() {
      let lines = RecoveryHandoffView.declinedShutdownNote.split(separator: "\n")
      XCTAssertEqual(lines.count, 2)
      XCTAssertTrue(lines.last?.contains("Apple menu → Shut Down") ?? false)
    }

    func testReinstallNoteWarnsNotToReinstallAndGivesPowerButtonRecovery() {
      let note = RecoveryHandoffView.Copy.reinstallNote
      XCTAssertTrue(note.contains("“macOS needs to be reinstalled”"))
      XCTAssertTrue(note.contains("don’t reinstall"))
      XCTAssertTrue(note.contains("Hold the power button"))
      XCTAssertTrue(note.contains("Startup Options"))
    }

    func testTheDialogSaysWhatAShortPressDoes() {
      XCTAssertEqual(
        RecoveryHandoffView.Copy.dialogBody(pick: "Aurora"),
        "Once it’s off, hold the power button, then pick Aurora. "
          + "A short press shows “macOS needs to be reinstalled”. Don’t reinstall.")
      XCTAssertTrue(
        RecoveryHandoffView.Copy.steps(pick: "Aurora")[1].contains("don’t just press it"))
    }

    func testResolvedPickNameKeepsActualAuroraTargetVolume() {
      XCTAssertEqual(
        RecoveryHandoffView.resolvedPickName(
          resolvedTargetVolumeName: "Aurora",
          fallbackVolumeName: "Aurora",
          distributionName: "Fedora",
          targetDetail: "80 GB · ABCD1234"),
        "Aurora (80 GB · ABCD1234)")
      XCTAssertEqual(
        RecoveryHandoffView.resolvedPickName(
          resolvedTargetVolumeName: "Aurora",
          fallbackVolumeName: "Aurora",
          distributionName: "Fedora",
          targetDetail: nil),
        "Aurora")
    }

    func testResolvedPickNameFallsBackToDistributionOnlyWhenTargetIsUnknown() {
      XCTAssertEqual(
        RecoveryHandoffView.resolvedPickName(
          resolvedTargetVolumeName: nil,
          fallbackVolumeName: "Aurora",
          distributionName: "Fedora",
          targetDetail: nil),
        "Fedora")
      XCTAssertEqual(
        RecoveryHandoffView.resolvedPickName(
          resolvedTargetVolumeName: "",
          fallbackVolumeName: "Aurora",
          distributionName: "Arch",
          targetDetail: "64 GB · 11223344"),
        "Arch (64 GB · 11223344)")
      XCTAssertEqual(
        RecoveryHandoffView.resolvedPickName(
          resolvedTargetVolumeName: nil,
          fallbackVolumeName: "Aurora Fedora Remix",
          distributionName: "Fedora",
          targetDetail: nil),
        "Aurora Fedora Remix")
      XCTAssertEqual(
        RecoveryHandoffView.resolvedPickName(
          resolvedTargetVolumeName: "Fedora 2",
          fallbackVolumeName: "Aurora",
          distributionName: "Fedora",
          targetDetail: "96 GB · DEADBEEF"),
        "Fedora 2 (96 GB · DEADBEEF)")
    }
  }
#endif
