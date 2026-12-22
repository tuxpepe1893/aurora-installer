#if os(macOS)
  import AuroraAppleInstallerTrustCore
  import CryptoKit
  import XCTest
  @testable import AuroraAppleInstallerApp

  final class DistributionNoticeTests: XCTestCase {
    func testEveryDistributionSaysItIsNotFromItsUpstream() {
      for distribution in DistributionRegistry.all {
        let text = String(AuroraWelcomeView.notice(for: distribution).characters)
        XCTAssertTrue(text.contains("not provided"), distribution.id)
        XCTAssertFalse(text.contains("]("), "markdown left unparsed for \(distribution.id)")
      }
    }

    func testTheFedoraNoticeLinksToOfficialFedoraAndAttributesTheMark() {
      let notice = AuroraWelcomeView.notice(for: .fedora)
      let links = notice.runs.compactMap(\.link)
      XCTAssertEqual(links, [URL(string: "https://fedoraproject.org/")!])
      let text = String(notice.characters)
      XCTAssertTrue(text.contains("not provided or supported by the Fedora Project"))
      XCTAssertTrue(text.contains("Fedora is a registered trademark of Red Hat, Inc."))
    }

    func testTheAboutPanelCarriesTheTrademarkNotices() {
      let credits = TrademarkNotice.credits.string
      XCTAssertTrue(credits.contains("Fedora® is a registered trademark of Red Hat, Inc."))
      XCTAssertTrue(
        credits.contains("GNOME is a registered trademark or trademark of the GNOME Foundation"))
      XCTAssertTrue(credits.contains("KDE® is a registered trademark of KDE e.V."))
      XCTAssertTrue(
        credits.contains(
          "Debian is a registered trademark owned by Software in the Public Interest, Inc."))
      XCTAssertTrue(credits.contains("Ubuntu is a registered trademark of Canonical Ltd."))
      XCTAssertTrue(credits.contains("not provided, supported or endorsed"))
    }

    func testOnlyTheAuroraLogoAndLicensedScreenshotsAreBundled() throws {
      let resources = Self.packageRoot.appendingPathComponent("Resources")
      let images = try FileManager.default.contentsOfDirectory(atPath: resources.path)
        .filter { $0.hasSuffix(".png") || $0.hasSuffix(".svg") }
      XCTAssertEqual(
        Set(images),
        [
          "AuroraLogo.png", "KDE-Desktop.png", "GNOME-Desktop.png",
          "Omarchy-Desktop.png", "Omarchy-Desktop-dark.png",
        ])
      let manifest = try Self.brandManifest()
      for screenshot in [
        "KDE-Desktop.png", "GNOME-Desktop.png", "Omarchy-Desktop.png", "Omarchy-Desktop-dark.png",
      ] {
        XCTAssertNotNil(manifest[screenshot]?["license"], screenshot)
        XCTAssertNotNil(manifest[screenshot]?["attribution"], screenshot)
      }
      let credits = TrademarkNotice.credits.string
      XCTAssertTrue(credits.contains("KDE Plasma screenshot by the KDE Community, CC BY 4.0"))
      XCTAssertTrue(credits.contains("GNOME screenshot by the GNOME Project, CC BY-SA 4.0"))
      let brand = try FileManager.default.contentsOfDirectory(
        atPath: resources.appendingPathComponent("BrandSources").path)
      XCTAssertEqual(brand, ["manifest.json"])
      // A startup volume shows the logo of the distribution it holds, as the
      // Asahi Linux installer does (Ryan, 2026-12-20): one icon per entry
      // with a logo, and the Aurora mark for the rest.
      let icons = try FileManager.default.contentsOfDirectory(
        atPath: Self.packageRoot.appendingPathComponent("Packaging/DistributionIcons").path
      ).filter { $0.hasSuffix(".icns") }
      XCTAssertEqual(
        Set(icons),
        Set(["aurora.icns"] + DistributionRegistry.all.compactMap { $0.logo.map { $0 + ".icns" } }))
    }

    func testEveryDistributionLogoHasARecordedSourceLicenceAndCondition() throws {
      // Each logo is one its project's terms allow; the manifest records where
      // it came from, the licence or permission and the condition of use.
      let directory = Self.packageRoot.appendingPathComponent("Resources/DistributionLogos")
      let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        .filter { !$0.hasPrefix(".") }
      XCTAssertEqual(
        Set(files),
        [
          "omarchy.png", "fedora.png", "fedora@2x.png", "fedora-dark.png", "fedora-dark@2x.png",
          "arch.png", "arch@2x.png", "arch-dark.png", "arch-dark@2x.png",
          "nixos.png", "nixos@2x.png", "debian.png", "debian@2x.png",
          "ubuntu.png", "ubuntu@2x.png", "ubuntu-dark.png", "ubuntu-dark@2x.png",
        ])
      let manifest = try Self.brandManifest()
      for file in files {
        let record = manifest["DistributionLogos/" + file]
        XCTAssertNotNil(record?["source"], file)
        XCTAssertNotNil(record?["license"], file)
        XCTAssertNotNil(record?["attribution"], file)
        XCTAssertEqual(
          record?["sha256"], try Self.sha256(directory.appendingPathComponent(file)), file)
        if file != "omarchy.png" {
          XCTAssertNotNil(record?["license_basis"], file)
          XCTAssertNotNil(record?["condition"], file)
          XCTAssertNotNil(record?["source_sha256"], file)
        }
      }
      // Every descriptor logo is bundled; Arch Linux ARM's logo is used under
      // written permission (2026-12-02) and Fedora's is the Remix mark.
      for distribution in DistributionRegistry.all {
        guard let logo = distribution.logo else { continue }
        XCTAssertTrue(files.contains(logo + ".png"), distribution.id)
      }
      XCTAssertTrue(
        manifest["DistributionLogos/fedora.png"]?["source"]?.hasSuffix(
          "Fedora_Remix_secondary_mark.svg") ?? false)
      XCTAssertNotNil(manifest["DistributionLogos/arch.png"]?["permission"])
      XCTAssertNotNil(manifest["DistributionLogos: not used"]?["steamos"])
      // Ubuntu's tile is our own drawing until Canonical permits its logo.
      XCTAssertNotNil(manifest["DistributionLogos: not used"]?["canonical"])
      XCTAssertEqual(
        manifest["DistributionLogos/ubuntu.png"]?["license"],
        "Original artwork by Aurora Silicon, placeholder pending Canonical permission")
      let credits = TrademarkNotice.credits.string
      XCTAssertTrue(credits.contains("Fedora Remix mark"))
      XCTAssertTrue(credits.contains("NixOS Logo\u{201D} by Simon Frankau"))
      XCTAssertTrue(credits.contains("from github.com/NixOS/branding, CC BY 4.0"))
      XCTAssertTrue(credits.contains("Debian Open Use Logo, Copyright (c) 1999 Software in the"))
    }

    private static let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()

    /// Recovery's pages say "<name> is ready" with the startup name, never a
    /// chooser title in the "based on" form. Recovery is its own package, so
    /// its table is checked against the registry here.
    func testRecoveryNamesEveryBasedOnTitleByItsStartupName() throws {
      let source = try String(
        contentsOf: Self.packageRoot.appendingPathComponent(
          "Recovery/Sources/InstallConfiguration.swift"),
        encoding: .utf8)
      let basedOn = DistributionRegistry.all.filter { $0.title.contains(", based on ") }
      XCTAssertFalse(basedOn.isEmpty)
      for entry in basedOn {
        XCTAssertFalse(entry.startupName.contains("based on"), entry.id)
        XCTAssertTrue(
          source.contains("\"\(entry.title)\": \"\(entry.startupName)\""),
          "Recovery/Sources/InstallConfiguration.swift lacks \(entry.title) -> \(entry.startupName)"
        )
      }
    }

    private static func brandManifest() throws -> [String: [String: String]] {
      let url = packageRoot.appendingPathComponent("Resources/BrandSources/manifest.json")
      return try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: String]])
    }

    private static func sha256(_ url: URL) throws -> String {
      SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    func testTheChooserNamesUpstreamsOnlyAsTheirTermsAllow() {
      // Fedora's Remix mark follows the brand ("<name> Fedora Remix"); the
      // chooser names Arch as Asahi Alarm is and Debian and Ubuntu as Aurora
      // with a factual description; the notices say "based on".
      XCTAssertEqual(AuroraDistribution.fedora.title, "Aurora Fedora Remix")
      XCTAssertEqual(AuroraDistribution.arch.title, "Aurora Alarm")
      XCTAssertEqual(AuroraDistribution.nixos.title, "Aurora NixOS")
      XCTAssertEqual(AuroraDistribution.debian.title, "Aurora, based on Debian testing")
      XCTAssertEqual(AuroraDistribution.ubuntu.title, "Aurora, based on Ubuntu 26.04")
      XCTAssertEqual(
        DistributionRegistry.all.flatMap(\.legacyTitles),
        ["Fedora Aurora Remix", "Aurora ALARM", "Omarchy"])
      // The startup disk names the distribution it holds: Ryan's decision of
      // 2026-12-20, with Arch Linux ARM's permission for its name.
      XCTAssertEqual(AuroraDistribution.arch.descriptor?.startupName, "Aurora Arch Linux ARM")
      XCTAssertEqual(AuroraDistribution.debian.descriptor?.startupName, "Aurora Debian Testing")
    }

    func testTilesNameTheBaseWhileTheFullNameStaysForHeadersAndVoiceOver() {
      // The tile names only the base; the installation keeps its full name,
      // which the tile's accessibility value, the notice and the masthead use.
      XCTAssertEqual(
        DistributionRegistry.installable.filter { $0.distribution != .omarchy }.map(\.shortTitle),
        ["Fedora Remix", "Arch Linux ARM", "NixOS", "Debian Testing", "Ubuntu 26.04"])
      XCTAssertEqual(AuroraDistribution.omarchy.shortTitle, "Omarchy")
      for distribution in DistributionRegistry.all {
        XCTAssertFalse(distribution.shortTitle.contains("Aurora"), distribution.id)
        // Label in name: the spoken label starts with the visible name.
        XCTAssertTrue(
          AuroraWelcomeView.tileAccessibilityLabel(for: distribution)
            .hasPrefix(distribution.shortTitle), distribution.id)
        XCTAssertEqual(
          AuroraWelcomeView.tileAccessibilityValue(for: distribution), distribution.title)
      }
      XCTAssertEqual(AuroraWelcomeView.tileAccessibilityLabel(for: .fedora), "Fedora Remix")
      // One line, the same name everywhere: tile, chip and VoiceOver.
      XCTAssertEqual(AuroraWelcomeView.tileAccessibilityLabel(for: .debian), "Debian Testing")
      XCTAssertEqual(AuroraDistribution.debian.shortTitle, "Debian Testing")
    }
  }
#endif
