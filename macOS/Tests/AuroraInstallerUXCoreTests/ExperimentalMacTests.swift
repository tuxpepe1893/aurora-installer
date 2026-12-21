#if os(macOS)
  import XCTest

  @testable import AuroraInstallerUXCore

  final class ExperimentalMacTests: XCTestCase {
    func testExperimentalBoardsAreMarkedAndOthersAreNot() {
      let experimental = [
        "j180d", "j293", "j314c", "j314s", "j316c", "j375c", "j375d", "j414c", "j414s",
        "j415", "j416c", "j416s", "j433", "j434", "j456", "j457", "j474s", "j475c", "j475d",
        "j493", "j504", "j514c", "j514m", "j516c", "j516m", "j516s", "j575c", "j575d", "j604",
        "j613", "j614c", "j614s", "j616c", "j623", "j624", "j704", "j714c", "j714s", "j715",
        "j716c", "j716s", "j773g", "j773s", "j775c", "j775d", "j804", "j813", "j815", "j833ct",
        "j873g", "j873s", "k114c", "k116c", "k116s",
      ]
      for board in experimental {
        XCTAssertTrue(ExperimentalMac.isExperimental("apple," + board), board)
        XCTAssertTrue(ExperimentalMac.isExperimental("Apple," + board.uppercased()), board)
      }
      XCTAssertEqual(ExperimentalMac.boards.count, experimental.count)
      let others = [
        "j274", "j313", "j316s", "j413", "j473", "j514s", "j615", "j616s", "j700", "j713",
        "k114s",
      ]
      for board in others {
        XCTAssertFalse(ExperimentalMac.isExperimental("apple," + board), board)
      }
    }

    func testTheExperimentalNoteIsOneGenericLineWithTheIssuesLink() {
      XCTAssertEqual(PlainLanguage.experimentalTitle, "Experimental on this Mac")
      XCTAssertEqual(
        PlainLanguage.experimentalNote,
        "Support for this Mac is experimental and may be untested. Please report bugs or successes on GitHub Issues."
      )
      XCTAssertEqual(
        PlainLanguage.experimentalIssuesURL.absoluteString,
        "https://github.com/aurora-silicon/aurora-installer/issues")
      // No hardware details and no recovery steps in the box.
      for word in ["Always Use", "Erase Linux", "touchscreen", "GPU", "Wi-Fi", "27.2", "#"] {
        XCTAssertFalse(PlainLanguage.experimentalNote.contains(word), word)
      }
    }

    func testTheCheckboxKeepsItsSentenceAndTheExperimentalLineIsSeparate() {
      XCTAssertEqual(
        PlainLanguage.planAcknowledgement(resizesMacOS: false),
        "I have a current backup, and I approve this disk layout.")
      XCTAssertEqual(
        PlainLanguage.planExperimentalAcknowledgement,
        "I understand support for this Mac is experimental.")
      for resizes in [false, true] {
        let sentence = PlainLanguage.planAcknowledgement(resizesMacOS: resizes)
        XCTAssertFalse(sentence.contains("experimental"))
        XCTAssertFalse(sentence.contains("may not start"))
      }
    }
  }
#endif
