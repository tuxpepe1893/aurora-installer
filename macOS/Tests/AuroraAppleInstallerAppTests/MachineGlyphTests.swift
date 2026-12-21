#if os(macOS)
  import AppKit
  import XCTest

  @testable import AuroraAppleInstallerApp

  /// The masthead's Mac glyph is one shared spec: Stage 1 and Recovery pick
  /// the same SF Symbol by the same rule and draw it at the same size and
  /// weight in the same box.
  final class MachineGlyphTests: XCTestCase {
    func testBothStagesPickTheSymbolByTheSameRule() {
      // Stage 1 names the family; Recovery reads the full product name.
      for name in [
        "MacBook Pro", "MacBook Air", "MacBook Neo", "MacBook Pro (14-inch, M4 Pro, 2024)",
      ] {
        XCTAssertEqual(MacHeaderDisplay.symbol(forMachine: name), "laptopcomputer", name)
      }
      XCTAssertEqual(MacHeaderDisplay.symbol(forMachine: "Mac mini"), "macmini")
      XCTAssertEqual(MacHeaderDisplay.symbol(forMachine: "Mac mini (2023)"), "macmini")
      XCTAssertEqual(MacHeaderDisplay.symbol(forMachine: "Mac Studio"), "macstudio")
      for name in ["iMac", "Mac Pro", "Mac"] {
        XCTAssertEqual(MacHeaderDisplay.symbol(forMachine: name), "desktopcomputer", name)
      }
      XCTAssertEqual(MacHeaderDisplay.unknown.symbol, "desktopcomputer")
      XCTAssertEqual(MacHeaderDisplay.simulation.symbol, "laptopcomputer")
    }

    func testStageOneDrawsTheSharedSizeAndWeight() {
      XCTAssertEqual(MachineIdentity.glyphPointSize, 17)
      XCTAssertEqual(MachineIdentity.glyphBox, 30)
      XCTAssertEqual(MachineIdentity.glyphSpacing, 12)
      XCTAssertEqual(MachineIdentity.glyphWeight, .light)
      for symbol in ["laptopcomputer", "macmini", "macstudio", "desktopcomputer"] {
        XCTAssertNotNil(
          NSImage(systemSymbolName: symbol, accessibilityDescription: nil), "\(symbol) missing")
      }
    }
  }
#endif
