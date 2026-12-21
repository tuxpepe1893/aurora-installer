#if os(macOS)
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  final class InstallConfTests: XCTestCase {
    func testBootModeDefaultsToDualAndRoundTripsSingleBoot() throws {
      let legacy = "format=1\nencrypt=1\nlane=stable\n"
      let defaultConf = try InstallConf(encrypt: true, lane: "stable")
      XCTAssertEqual(defaultConf.bootMode, .dualBoot)
      XCTAssertEqual(defaultConf.serialized, legacy)
      XCTAssertEqual(try InstallConf.parse(legacy).bootMode, .dualBoot)
      let single = try InstallConf(encrypt: true, lane: "stable", bootMode: .singleBoot)
      XCTAssertEqual(single.serialized, legacy + "boot_mode=single-boot\n")
      XCTAssertEqual(try InstallConf.parse(single.serializedData), single)
      XCTAssertThrowsError(try InstallConf.parse(legacy + "boot_mode=single_boot\n"))
      XCTAssertThrowsError(try InstallConf.parse(legacy + "boot_mode=\n"))
      let both = try InstallConf(
        encrypt: true, lane: "stable", bootMode: .singleBoot, sharesStats: true)
      XCTAssertEqual(both.serialized, legacy + "boot_mode=single-boot\nstats=1\n")
      XCTAssertEqual(try InstallConf.parse(both.serialized), both)
      XCTAssertThrowsError(
        try InstallConf.parse(legacy + "stats=1\nboot_mode=single-boot\n")
      ) {
        XCTAssertEqual($0 as? InstallConfError, .invalidDocument)
      }
    }

    func testSingleBootKeepsStatisticsChoiceLast() throws {
      let header = "format=1\nencrypt=1\nlane=stable\nkeyboard=us\n"
      let mode = "boot_mode=single-boot\n"
      for (choice, stats) in [(true, "stats=1\n"), (false, "stats=0\n")] {
        let conf = try InstallConf(
          encrypt: true, lane: "stable", keyboard: "us", bootMode: .singleBoot, sharesStats: choice)
        XCTAssertEqual(conf.serialized, header + mode + stats)
        XCTAssertEqual(try InstallConf.parse(conf.serializedData), conf)
        XCTAssertThrowsError(try InstallConf.parse(header + stats + mode))
        XCTAssertThrowsError(try InstallConf.parse(header + mode + mode + stats))
      }
      XCTAssertNil(try InstallConf.parse(header + mode).sharesStats)
      XCTAssertThrowsError(try InstallConf.parse(header + mode + "stats=yes\n"))
    }

    func testSerializesFormatEncryptAndLane() throws {
      let conf = try InstallConf(encrypt: true, lane: "rc")
      XCTAssertEqual(conf.serialized, "format=1\nencrypt=1\nlane=rc\n")
      XCTAssertEqual(try InstallConf.parse(conf.serialized), conf)
      XCTAssertEqual(try InstallConf.parse(conf.serializedData), conf)
    }

    func testSerializesOptOutAndEveryAppChannel() throws {
      XCTAssertEqual(InstallConf.allowedLanes, Set(ReleaseChannel.allCases.map(\.rawValue)))
      for lane in ["stable", "rc", "testing", "edge"] {
        let conf = try InstallConf(encrypt: false, lane: lane)
        XCTAssertEqual(conf.serialized, "format=1\nencrypt=0\nlane=\(lane)\n")
        XCTAssertEqual(try InstallConf.parse(conf.serialized).lane, lane)
        XCTAssertFalse(try InstallConf.parse(conf.serialized).encrypt)
      }
    }

    func testSerializesOptionalAuthorizedKey() throws {
      let ed25519 =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl owner@host"
      let conf = try InstallConf(encrypt: false, lane: "edge", authorizedKey: ed25519)
      XCTAssertEqual(
        conf.serialized,
        "format=1\nencrypt=0\nlane=edge\nauthorized_key=\(ed25519)\n")
      XCTAssertEqual(try InstallConf.parse(conf.serialized), conf)
      XCTAssertLessThanOrEqual(conf.serializedData.count, InstallConf.maximumBytes)

      let noComment =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
      let withoutComment = try InstallConf(encrypt: true, lane: "stable", authorizedKey: noComment)
      XCTAssertEqual(try InstallConf.parse(withoutComment.serialized), withoutComment)

      // A document without authorized_key stays three lines and parses as nil.
      XCTAssertNil(try InstallConf.parse("format=1\nencrypt=0\nlane=stable\n").authorizedKey)
    }

    func testRejectsInvalidAuthorizedKeysAndDocuments() {
      let validEd25519 =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
      let mismatchedType =
        "ssh-rsa AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
      for key in [
        "",
        "ssh-ed25519",
        "ssh-dss AAAAB3NzaC1kc3MAAACBAAAA",
        "command=\"/bin/sh\" \(validEd25519)",
        mismatchedType,
        "ssh-ed25519 not-valid-base64!!!",
        " \(validEd25519)",
        "\(validEd25519) ",
        "\(validEd25519)\nlane=edge",
        "\(validEd25519)\tcomment",
        "\(validEd25519) " + String(repeating: "a", count: InstallConf.maximumAuthorizedKeyBytes),
      ] {
        XCTAssertFalse(InstallConf.isValidAuthorizedKey(key), "Expected rejection for: \(key)")
        XCTAssertThrowsError(try InstallConf(encrypt: true, lane: "rc", authorizedKey: key)) {
          XCTAssertEqual($0 as? InstallConfError, .invalidAuthorizedKey)
        }
      }
      for text in [
        "format=1\nencrypt=1\nlane=rc\nauthorized_key=\n",
        "format=1\nencrypt=1\nlane=rc\nauthorized_key=\(mismatchedType)\n",
        "format=1\nencrypt=1\nlane=rc\nauthorized_key=\(validEd25519)\nauthorized_key=\(validEd25519)\n",
        "format=1\nencrypt=1\nlane=rc\nssh_key=\(validEd25519)\n",
      ] {
        XCTAssertThrowsError(try InstallConf.parse(text)) {
          XCTAssertEqual($0 as? InstallConfError, .invalidDocument)
        }
      }
    }

    func testCarriesMacOSKeyboardLayoutAsAFourthLine() throws {
      let conf = try InstallConf(
        encrypt: false, lane: "stable", keyboard: "com.apple.keylayout.Belgian")
      XCTAssertEqual(
        conf.serialized, "format=1\nencrypt=0\nlane=stable\nkeyboard=com.apple.keylayout.Belgian\n")
      XCTAssertEqual(try InstallConf.parse(conf.serialized), conf)
      // A document without the line is still valid and names no layout.
      XCTAssertNil(try InstallConf.parse("format=1\nencrypt=0\nlane=stable\n").keyboard)
    }

    func testRejectsKeyboardLayoutsAFirstBootCouldMisread() {
      for id in [
        "", "com.apple.keylayout.Swiss French", "a\nlane=edge", "-x",
        String(repeating: "a", count: 129),
      ] {
        XCTAssertFalse(InstallConf.isValidKeyboard(id))
        XCTAssertThrowsError(try InstallConf(encrypt: true, lane: "rc", keyboard: id)) {
          XCTAssertEqual($0 as? InstallConfError, .invalidKeyboard)
        }
      }
      for text in [
        "format=1\nencrypt=1\nlane=rc\nkeyboard=\n",
        "format=1\nencrypt=1\nlane=rc\nkeyboard=a b\n",
        "format=1\nencrypt=1\nlane=rc\nlayout=us\n",
        "format=1\nencrypt=1\nlane=rc\nkeyboard=us\nkeyboard=us\n",
      ] {
        XCTAssertThrowsError(try InstallConf.parse(text)) {
          XCTAssertEqual($0 as? InstallConfError, .invalidDocument)
        }
      }
    }

    func testCarriesTheLayoutsKeymapAfterItsName() throws {
      let keymap = "2:26,31,,b7 16:61,41,e6,c6 57:20,20,a0,"
      let conf = try InstallConf(
        encrypt: true, lane: "edge", keyboard: "com.apple.keylayout.Belgian", keymap: keymap)
      XCTAssertEqual(
        conf.serialized,
        "format=1\nencrypt=1\nlane=edge\nkeyboard=com.apple.keylayout.Belgian\nkeymap=\(keymap)\n")
      XCTAssertEqual(try InstallConf.parse(conf.serialized), conf)
      let alone = try InstallConf(encrypt: true, lane: "edge", keymap: keymap)
      XCTAssertEqual(try InstallConf.parse(alone.serialized), alone)
      // Every typing key at four levels, each U+EFFF, fits the helper's limit.
      let full = (1...64).map { "\(100 + $0):efff,efff,efff,efff" }.joined(separator: " ")
      let largest = try InstallConf(
        encrypt: true, lane: "testing", keyboard: String(repeating: "a", count: 128),
        keymap: full)
      XCTAssertLessThanOrEqual(largest.serializedData.count, InstallConf.maximumBytes)
    }

    func testCarriesTheStatisticsChoiceLast() throws {
      for (choice, line) in [(true, "stats=1\n"), (false, "stats=0\n")] {
        let conf = try InstallConf(
          encrypt: true, lane: "rc", keyboard: "com.apple.keylayout.US", sharesStats: choice)
        XCTAssertEqual(
          conf.serialized,
          "format=1\nencrypt=1\nlane=rc\nkeyboard=com.apple.keylayout.US\n" + line)
        XCTAssertEqual(try InstallConf.parse(conf.serialized), conf)
      }
      XCTAssertNil(try InstallConf.parse("format=1\nencrypt=1\nlane=rc\n").sharesStats)
      for tail in ["stats=\n", "stats=yes\n", "stats=1\nstats=1\n", "stats=1\nkeyboard=us\n"] {
        XCTAssertThrowsError(try InstallConf.parse("format=1\nencrypt=1\nlane=rc\n" + tail)) {
          XCTAssertEqual($0 as? InstallConfError, .invalidDocument)
        }
      }
    }

    func testRejectsKeymapsAFirstBootCouldMisread() {
      for keymap in [
        "", "16:61,41,e6", "16:61,41,e6,c6,", "0:61,,,", "1000:61,,,", "16:6A,,,",
        "16:61,,,  30:71,,,", "16:61,,, ", "16:12345,,,", "16:61,,,\nlane=edge",
        String(repeating: "16:61,41,e6,c6 ", count: 205) + "16:,,,",
      ] {
        XCTAssertFalse(InstallConf.isValidKeymap(keymap))
        XCTAssertThrowsError(try InstallConf(encrypt: true, lane: "rc", keymap: keymap)) {
          XCTAssertEqual($0 as? InstallConfError, .invalidKeymap)
        }
      }
      for text in [
        "format=1\nencrypt=1\nlane=rc\nkeymap=\n",
        "format=1\nencrypt=1\nlane=rc\nkeymap=16:61,,,\nkeyboard=us\n",
        "format=1\nencrypt=1\nlane=rc\nkeymap=16:61,,,\nkeymap=16:61,,,\n",
      ] {
        XCTAssertThrowsError(try InstallConf.parse(text)) {
          XCTAssertEqual($0 as? InstallConfError, .invalidDocument)
        }
      }
    }

    func testCarriesAnAuthorizedKeyAndTheKeyboardTogether() throws {
      let key =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl owner@host"
      let layout = "com.apple.keylayout.Belgian"
      let keymap = "2:26,31,,b7 16:61,41,e6,c6 57:20,20,a0,"
      let conf = try InstallConf(
        encrypt: true, lane: "rc", authorizedKey: key, keyboard: layout, keymap: keymap)
      let expected =
        "format=1\nencrypt=1\nlane=rc\nauthorized_key=\(key)\n"
        + "keyboard=\(layout)\nkeymap=\(keymap)\n"
      XCTAssertEqual(conf.serialized, expected)
      XCTAssertEqual(try InstallConf.parse(conf.serialized), conf)
      XCTAssertEqual(try InstallConf.parse(conf.serializedData), conf)
      // The optional lines come in one order only.
      let swapped = "format=1\nencrypt=1\nlane=rc\nkeyboard=\(layout)\nauthorized_key=\(key)\n"
      XCTAssertThrowsError(try InstallConf.parse(swapped)) {
        XCTAssertEqual($0 as? InstallConfError, .invalidDocument)
      }
    }

    func testRefusesADocumentOverItsLimit() throws {
      let ed25519 =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
      // Every optional line at its own limit: 23 two-digit and 106 three-digit keycodes.
      let comment = InstallConf.maximumAuthorizedKeyBytes - ed25519.utf8.count - 1
      let key = ed25519 + " " + String(repeating: "a", count: comment)
      let layout = String(repeating: "a", count: 128)
      let keymap = (1...129).map { "\($0 < 24 ? 10 + $0 : 100 + $0):efff,efff,efff,efff" }
        .joined(separator: " ")
      XCTAssertEqual(key.utf8.count, InstallConf.maximumAuthorizedKeyBytes)
      XCTAssertEqual(keymap.utf8.count, 3072)
      XCTAssertThrowsError(
        try InstallConf(
          encrypt: true, lane: "testing", authorizedKey: key, keyboard: layout, keymap: keymap)
      ) {
        XCTAssertEqual($0 as? InstallConfError, .documentTooLarge)
      }
      // Without the keymap, the same handover fits and keeps its key.
      let withoutKeymap = try InstallConf(
        encrypt: true, lane: "testing", authorizedKey: key, keyboard: layout)
      XCTAssertEqual(try InstallConf.parse(withoutKeymap.serialized).authorizedKey, key)

      // A document of exactly the limit is accepted; one byte more is not.
      let fits = (1...120).map { "\(100 + $0):efff,efff,efff,efff" }.joined(separator: " ")
      let largest = try InstallConf(
        encrypt: true, lane: "stable", authorizedKey: key, keyboard: layout, keymap: fits)
      XCTAssertEqual(largest.serializedData.count, InstallConf.maximumBytes)
      XCTAssertEqual(try InstallConf.parse(largest.serialized), largest)
      XCTAssertThrowsError(
        try InstallConf(
          encrypt: true, lane: "testing", authorizedKey: key, keyboard: layout, keymap: fits)
      ) {
        XCTAssertEqual($0 as? InstallConfError, .documentTooLarge)
      }
      let over = largest.serialized.replacingOccurrences(of: "lane=stable", with: "lane=testing")
      XCTAssertThrowsError(try InstallConf.parse(over)) {
        XCTAssertEqual($0 as? InstallConfError, .invalidDocument)
      }
    }

    func testRejectsUnknownLanesAndMalformedDocuments() {
      for lane in ["dev", "rc-aurora", ""] {
        XCTAssertThrowsError(try InstallConf(encrypt: true, lane: lane)) {
          XCTAssertEqual($0 as? InstallConfError, .invalidLane)
        }
      }
      XCTAssertThrowsError(try InstallConf.parse("format=1\nencrypt=1\n")) {
        XCTAssertEqual($0 as? InstallConfError, .invalidDocument)
      }
      XCTAssertThrowsError(try InstallConf.parse("format=2\nencrypt=1\nlane=rc\n")) {
        XCTAssertEqual($0 as? InstallConfError, .invalidDocument)
      }
      XCTAssertThrowsError(try InstallConf.parse("format=1\nencrypt=yes\nlane=rc\n")) {
        XCTAssertEqual($0 as? InstallConfError, .invalidDocument)
      }
    }
  }
#endif
