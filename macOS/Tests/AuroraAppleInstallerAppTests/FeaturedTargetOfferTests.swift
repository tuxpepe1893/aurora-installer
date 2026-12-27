#if os(macOS)
  import AuroraAppleInstallerTrustCore
  import AuroraInstallerUXCore
  import CryptoKit
  import XCTest

  @testable import AuroraAppleInstallerApp

  extension InstallerFlavour {
    /// Aurora's look with a hero card, which no shipped flavour with a list
    /// uses now.
    static var featuringOmarchy: InstallerFlavour {
      let base = InstallerFlavour.aurora
      return InstallerFlavour(
        id: base.id, productName: base.productName, logo: base.logo,
        logoSubdirectory: base.logoSubdirectory, palette: base.palette, tagline: base.tagline,
        website: base.website, sourceCode: base.sourceCode, credit: base.credit,
        aboutLinks: base.aboutLinks, targetOrder: nil, alternates: nil,
        featuredTarget: "omarchy", featuredNote: "A note.", steps: base.steps,
        stepBar: base.stepBar, stepBarStyle: base.stepBarStyle, showsChannels: base.showsChannels,
        allowsDeveloperMode: base.allowsDeveloperMode, hiddenOptions: base.hiddenOptions,
        updateFeed: base.updateFeed, artwork: base.artwork)
    }
  }

  /// A flavour offers and features a target only when this build can install
  /// it. v0.2.0-alpha.2 showed Omarchy as the hero card while the app carried
  /// no omarchy-hyprland release, so Install could only fail. The Aurora
  /// flavour now only links to Omarchy's own installer.
  @MainActor
  final class FeaturedTargetOfferTests: XCTestCase {
    func testATargetIsFeaturedOnlyWhenTheBuildCanInstallIt() {
      let flavour = InstallerFlavour.featuringOmarchy
      let without = flavour.offered(from: [.fedora, .arch])
      XCTAssertEqual(without.map(\.targetID), ["fedora", "arch"])
      XCTAssertNil(flavour.featured(in: without))
      let with = flavour.offered(from: [.fedora, .arch, .omarchy])
      XCTAssertEqual(with.map(\.targetID), ["omarchy", "fedora", "arch"])
      XCTAssertEqual(flavour.featured(in: with)?.targetID, "omarchy")
    }

    func testAuroraLinksToOmarchyAndNeverOffersIt() throws {
      let aurora = InstallerFlavour.aurora
      let link = try XCTUnwrap(aurora.externalTargets.first)
      XCTAssertEqual(aurora.externalTargets.map(\.id), ["omarchy"])
      XCTAssertEqual(link.page.absoluteString, "https://omarchy.org/#install")
      XCTAssertEqual(aurora.inDeveloperMode.externalTargets.map(\.id), ["omarchy"])
      XCTAssertTrue(InstallerFlavour.omarchy.externalTargets.isEmpty)
      for list in [
        DistributionRegistry.all, DeveloperMode.distributions(isOn: true),
        DeveloperMode.distributions(isOn: false),
      ] {
        for offered in [aurora.offered(from: list), AuroraWelcomeView.shown(list, in: aurora)] {
          XCTAssertEqual(offered.map(\.targetID), ["fedora", "arch", "nixos", "debian", "ubuntu"])
          XCTAssertNil(aurora.featured(in: offered))
        }
      }
    }

    /// Omarchy's list changes without this app, so no Mac is told that it is
    /// refused.
    func testTheLinkSaysWhenThisMacMayBeMissing() throws {
      let link = try XCTUnwrap(InstallerFlavour.aurora.externalTargets.first)
      let listed = [
        nil, "Apple M1", "Apple M1 Ultra", "Apple M2", "Apple M2 Max", "Apple M3", "Apple M3 Max",
      ]
      for chip in listed {
        XCTAssertEqual(link.note(chip: chip), "Opens omarchy.org", chip ?? "unknown")
      }
      for chip in ["Apple M4", "Apple M4 Pro", "Apple M4 Max"] {
        XCTAssertEqual(link.note(chip: chip), "Choose the edge version", chip)
        XCTAssertEqual(
          link.explanation(chip: chip), "On this Mac, choose Omarchy’s edge version", chip)
      }
      for chip in ["Apple M5", "Apple M5 Pro", "Apple M6 Max"] {
        XCTAssertEqual(link.note(chip: chip), "Being added to edge", chip)
        XCTAssertEqual(
          link.explanation(chip: chip),
          "Omarchy is adding this Mac to its edge version. Look at omarchy.org for the current state.",
          chip)
      }
      XCTAssertEqual(link.explanation(chip: "Apple M2"), "Opens omarchy.org")
      XCTAssertEqual(link.note(chip: "Apple A18 Pro"), "Please wait on this Mac")
      XCTAssertEqual(
        link.explanation(chip: "Apple A18 Pro"),
        "Omarchy from omarchy.org can stop at the logo on this Mac. Please wait until it has the fix."
      )
      for chip in ["Apple M3 Ultra", "Apple M10", "Apple M40"] {
        XCTAssertEqual(link.note(chip: chip), "May not list this Mac yet", chip)
      }
    }

    /// An earlier version may have left an unfinished Omarchy installation.
    /// Its helper is found without the Omarchy release; other missing
    /// releases are still an error.
    func testAHiddenSystemsSavedJobStillFindsTheHelper() throws {
      let resources = try makeResources()
      defer { try? FileManager.default.removeItem(at: resources) }
      let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
      try writeRelease(profile: "fedora-gnome", key: key, in: resources)
      let omarchy = AuroraInstallationSelection(.omarchy)
      if DistributionDescriptor.omarchy.availability == .hidden {
        XCTAssertEqual(
          try LiveInstallerEnvironment.helperConfiguration(for: omarchy, resources: resources)
            .helperMachServiceName, InstallerProductIdentity.helperIdentifier)
      } else {
        XCTAssertThrowsError(
          try LiveInstallerEnvironment.helperConfiguration(for: omarchy, resources: resources))
      }
      XCTAssertThrowsError(
        try LiveInstallerEnvironment.releaseConfiguration(for: omarchy, resources: resources))
      XCTAssertThrowsError(
        try LiveInstallerEnvironment.helperConfiguration(
          for: AuroraInstallationSelection(.arch), resources: resources))
    }

    func testTheOmarchyFlavourStillOffersOmarchyFromItsOwnConfig() {
      for installable in [[], [DistributionDescriptor.fedora], DistributionRegistry.all] {
        let offered = InstallerFlavour.omarchy.offered(from: installable)
        XCTAssertEqual(offered.map(\.targetID), ["omarchy"])
        XCTAssertEqual(InstallerFlavour.omarchy.featured(in: offered)?.targetID, "omarchy")
      }
    }

    /// The failure alpha.2 users reached: no release for the profile.
    func testWithoutItsReleaseTheTargetIsNotCarriedAndCannotBePrepared() throws {
      let resources = try makeResources()
      defer { try? FileManager.default.removeItem(at: resources) }
      XCTAssertFalse(LiveInstallerEnvironment.carriesRelease(for: .omarchy, resources: resources))
      XCTAssertFalse(LiveInstallerEnvironment.carriesRelease(for: .omarchy, resources: nil))
      XCTAssertThrowsError(
        try LiveInstallerEnvironment.releaseConfiguration(
          for: AuroraInstallationSelection(.omarchy), resources: resources)
      ) { error in
        XCTAssertEqual(
          (error as? LocalizedError)?.errorDescription,
          "This build doesn’t include Omarchy Aurora · Hyprland.")
      }
    }

    func testATargetIsCarriedOnlyWithAVerifiedReleaseForEveryProfile() throws {
      let resources = try makeResources()
      defer { try? FileManager.default.removeItem(at: resources) }
      let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation

      try writeRelease(profile: "omarchy-hyprland", key: key, in: resources)
      XCTAssertTrue(LiveInstallerEnvironment.carriesRelease(for: .omarchy, resources: resources))

      try writeRelease(profile: "fedora-gnome", key: key, in: resources)
      XCTAssertFalse(LiveInstallerEnvironment.carriesRelease(for: .fedora, resources: resources))
      try writeRelease(profile: "fedora-kde", key: key, in: resources)
      try writeRelease(profile: "fedora-minimal", key: key, in: resources)
      XCTAssertTrue(LiveInstallerEnvironment.carriesRelease(for: .fedora, resources: resources))

      // A descriptor without its trust root is not a verified release.
      let arch = try writeRelease(profile: "arch-kde", key: key, in: resources)
      try FileManager.default.removeItem(at: arch.appendingPathComponent("trust-root.ed25519.pub"))
      try writeRelease(profile: "arch-gnome", key: key, in: resources)
      try writeRelease(profile: "arch-minimal", key: key, in: resources)
      XCTAssertFalse(LiveInstallerEnvironment.carriesRelease(for: .arch, resources: resources))
    }

    private func makeResources() throws -> URL {
      let resources = FileManager.default.temporaryDirectory.appendingPathComponent(
        "aurora-featured-offer-\(UUID().uuidString.lowercased())", isDirectory: true)
      try FileManager.default.createDirectory(
        at: resources, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      return resources
    }

    /// A profile's release as the app bundles it:
    /// `Release/Profiles/<profile>/release.json` and its trust root.
    @discardableResult
    private func writeRelease(profile: String, key: Data, in resources: URL) throws -> URL {
      let directory = resources.appendingPathComponent("Release/Profiles/\(profile)")
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      let fingerprint =
        "sha256:" + SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
      let helper = InstallerProductIdentity.helperIdentifier
      let base = "https://releases.aurora.example/Profiles/\(profile)/channels"
      let paths = ["stable": "stable", "rc": "rc", "testing": "testing", "edge": "edge-alpha"]
      let channels = paths.mapValues { ["catalog_url": "\(base)/\($0)/catalog.signed.json"] }
      let descriptor: [String: Any] = [
        "schema_version": 3, "default_channel": "testing", "channels": channels,
        "trust_root_fingerprint": fingerprint, "helper_mach_service_name": helper,
        "helper_code_signing_requirement": "identifier \"\(helper)\"",
      ]
      try JSONSerialization.data(withJSONObject: descriptor).write(
        to: directory.appendingPathComponent("release.json"))
      try key.write(to: directory.appendingPathComponent("trust-root.ed25519.pub"))
      return directory
    }
  }
#endif
