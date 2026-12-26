#if os(macOS)
  import AuroraFirmware
  import Foundation
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  final class NativeStubOverrideTests: XCTestCase {
    func testHostShortfallDoesNotAdvertiseAnOlderOverrideAsDefault() throws {
      let board = "apple,j616s"
      let older = NativeInspectionHardware(
        chipID: 0x6040, bootVersion: "mBoot-18000.161.10", macOSVersion: "26.6.2",
        recoveryVersion: "25.7.83.0.0,0")
      let preview = try XCTUnwrap(NativeStubOverride.boardPolicy(for: board, hardware: nil))
      XCTAssertEqual(preview.minimumVersion, "15.1")
      XCTAssertEqual(preview.defaultChoice?.version, "27.2")
      let live = try XCTUnwrap(NativeStubOverride.boardPolicy(for: board, hardware: older))
      XCTAssertNil(live.defaultChoice)
      XCTAssertEqual(live.minimumVersion, preview.minimumVersion)
      XCTAssertFalse(NativeStubOverride.isVersionBelowMinimum("26.6.2", deviceIdentifier: board))
      XCTAssertFalse(NativeStubOverride.isVersionBelowMinimum("15.1", deviceIdentifier: board))
      XCTAssertTrue(NativeStubOverride.isVersionBelowMinimum("14.8.3", deviceIdentifier: board))
    }

    private let neo = NativeInspectionHardware(
      chipID: 0x8140, bootVersion: "mBoot-18000.161.10", macOSVersion: "26.6.2",
      recoveryVersion: "25.7.83.0.0,0")
    private let oldNeo = NativeInspectionHardware(
      chipID: 0x8140, bootVersion: "mBoot-18000.161.9", macOSVersion: "26.6",
      recoveryVersion: "25.7.72.0.0,0")

    private func metadata(supported: [String]?) throws -> NativeInstallationMetadata {
      var template: [String: Any] = [
        "omarchy_target": "apple-silicon-full-os", "default_os_name": "Fixture",
        "partitions": [["size": "1GiB"]],
      ]
      if let supported { template["supported_fw"] = supported }
      return try NativeInstallationMetadata(
        data: JSONSerialization.data(withJSONObject: ["os_list": [template]]))
    }

    private func choose(
      _ hardware: NativeInspectionHardware, supported: [String]? = nil,
      override: StubOverrideChoice?
    ) throws -> NativeFirmwareSelection {
      try NativeFirmwareSelection.choose(
        deviceIdentifier: "apple,j700",
        facts: .init(deviceIdentifier: "apple,j700", hardware: hardware),
        metadata: metadata(supported: supported), policy: NativeInspectionPolicy.sealed(),
        stubOverride: override)
    }

    func testTheCandidatesAreThisMacsPolicyEntriesOnly() throws {
      let policy = try NativeInspectionPolicy.sealed()
      XCTAssertEqual(
        try NativeStubOverride.candidates(
          deviceIdentifier: "apple,j700", hardware: neo, policy: policy),
        [
          StubOverrideChoice(version: "26.6", build: "25G72"),
          StubOverrideChoice(version: "26.6.2", build: "25G83"),
          StubOverrideChoice(version: "27.2", build: "26B123"),
        ])
      // Every candidate of every Mac the policy knows is one of its entries.
      let known = Set(policy.firmware.map(\.stubChoice))
      for (model, _) in policy.devices {
        for (chip, _) in policy.chipMinimum {
          let hardware = NativeInspectionHardware(
            chipID: UInt64(chip)!, bootVersion: nil, macOSVersion: nil, recoveryVersion: nil)
          let choices =
            (try? NativeStubOverride.candidates(
              deviceIdentifier: "apple," + model, hardware: hardware, policy: policy)) ?? []
          XCTAssertTrue(Set(choices).isSubset(of: known), model)
        }
      }
    }

    func testNoOverrideKeepsTheDefault() throws {
      let current = NativeInspectionHardware(
        chipID: 0x8140, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2.1",
        recoveryVersion: "26.2.131.0.0,0")
      let standard = try choose(current, override: nil)
      XCTAssertEqual(standard.version, "27.2")
      XCTAssertEqual(standard.stubChoice, StubOverrideChoice(version: "27.2", build: "26B123"))
      // Naming the default is the default.
      XCTAssertEqual(try choose(current, override: standard.stubChoice), standard)
    }

    func testTheOverridePicksTheNamedEntryAndKeepsItsChecks() throws {
      let picked = try choose(neo, override: StubOverrideChoice(version: "26.6", build: "25G72"))
      XCTAssertEqual(picked.version, "26.6")
      XCTAssertTrue(picked.sourceURL.lastPathComponent.hasSuffix("_25G72_Restore.ipsw"))
      XCTAssertEqual(picked.stubBytes, 5_999_951_872)
      XCTAssertEqual(picked.cautions, [])
      // Warn before block: an older Neo below the entry's floors still gets
      // the pick, with the missed floors as the amber warning.
      let short = try choose(
        oldNeo, override: StubOverrideChoice(version: "26.6.2", build: "25G83"))
      XCTAssertEqual(short.version, "26.6.2")
      XCTAssertEqual(short.cautions.count, 1)
      XCTAssertTrue(short.cautions[0].contains("may not start"))
      // Without an override the floors still choose for the owner.
      XCTAssertThrowsError(try choose(oldNeo, override: nil))
    }

    func testTheOverrideWarnsBelowTheDefaultFloors() throws {
      let early = try choose(neo, override: StubOverrideChoice(version: "27.2", build: "26B123"))
      XCTAssertEqual(early.pin?.build, "26B123")
      XCTAssertEqual(early.cautions.count, 1)
      // The release's firmware list doesn't hold an override back either.
      XCTAssertEqual(
        try choose(
          neo, supported: ["26.6"], override: StubOverrideChoice(version: "26.6.2", build: "25G83")
        ).version, "26.6.2")
    }

    func testACustomStubComesFromApplesCatalogWithItsBuildChecked() throws {
      let url =
        "https://swcdn.apple.com/content/downloads/57/06/142-52990-A_M5PDCSKEVA/"
        + "zkg1s5t3ro2xe0lskvh7wyyc6cf37j4i4f/InstallAssistant.pkg"
      let custom = StubOverrideChoice(version: "27.2.1", build: "26B131", sourceURL: url)
      XCTAssertTrue(custom.isWellFormed)
      XCTAssertTrue(custom.isCustom)
      let picked = try choose(neo, override: custom)
      XCTAssertEqual(picked.version, "27.2.1")
      XCTAssertEqual(picked.sourceURL.absoluteString, url)
      XCTAssertNil(picked.pin)
      XCTAssertEqual(picked.expectedBuild, "26B131")
      XCTAssertEqual(picked.cautions.count, 1)
      XCTAssertEqual(NativeRestoreSourceLayout(sourceURL: picked.sourceURL), .updateArchive)
      // Its manifest must name the requested build.
      XCTAssertNoThrow(try picked.requirePinnedManifest(Data(), buildNumber: "26B131"))
      XCTAssertThrowsError(try picked.requirePinnedManifest(Data(), buildNumber: "26B123"))
      // Below the chip's minimum it provably can't start: refused.
      XCTAssertThrowsError(
        try choose(
          neo, override: StubOverrideChoice(version: "15.7", build: "24G1", sourceURL: url))
      ) {
        guard case .stubOverride(.belowMinimum)? = $0 as? NativeFirmwareSelectionError else {
          return XCTFail("\($0)")
        }
      }
      // Only Apple's installer packages are a source.
      for bad in [
        "https://example.com/content/downloads/x/InstallAssistant.pkg",
        "http://swcdn.apple.com/content/downloads/x/InstallAssistant.pkg",
        "https://swcdn.apple.com/content/downloads/x/Other.pkg",
        "https://swcdn.apple.com/content/downloads/x/InstallAssistant.pkg?x=1",
      ] {
        let choice = StubOverrideChoice(version: "27.2.1", build: "26B131", sourceURL: bad)
        XCTAssertFalse(choice.isWellFormed, bad)
        XCTAssertThrowsError(try choose(neo, override: choice), bad)
      }
      // The helper's request carries it as source_url.
      let encoded = try JSONEncoder().encode(custom)
      let object = try JSONSerialization.jsonObject(with: encoded) as? [String: String]
      XCTAssertEqual(object?["source_url"], url)
      XCTAssertEqual(try JSONDecoder().decode(StubOverrideChoice.self, from: encoded), custom)
      let plain = try JSONDecoder().decode(
        StubOverrideChoice.self, from: Data(#"{"version":"26.6","build":"25G72"}"#.utf8))
      XCTAssertNil(plain.sourceURL)
    }

    func testOverlappingCustomLookupsResolveOnce() async throws {
      final class Calls: @unchecked Sendable {
        let lock = NSLock()
        var count = 0
      }
      let calls = Calls()
      let url =
        "https://swcdn.apple.com/content/downloads/57/06/142-52990-A_M5PDCSKEVA/"
        + "zkg1s5t3ro2xe0lskvh7wyyc6cf37j4i4f/InstallAssistant.pkg"
      let resolution = CustomStubResolution(request: "27.2.1") { request in
        let call = calls.lock.withLock { () -> Int in
          calls.count += 1
          return calls.count
        }
        try await Task.sleep(for: .milliseconds(50))
        // A second lookup, if one ran, would answer differently.
        return StubOverrideChoice(
          version: request, build: call == 1 ? "26B131" : "26B999", sourceURL: url)
      }
      let results = await withTaskGroup(of: String?.self) { group in
        for _ in 0..<8 { group.addTask { try? await resolution.value().get().build } }
        var builds = [String?]()
        for await build in group { builds.append(build) }
        return builds
      }
      XCTAssertEqual(Set(results), ["26B131"])
      XCTAssertEqual(calls.count, 1)
      let later = try await resolution.value().get().build
      XCTAssertEqual(later, "26B131")
    }

    func testAnUnknownOverrideOrOneBelowTheChipIsRefused() throws {
      let policy = try NativeInspectionPolicy.sealed()
      let known = try NativeStubOverride.bypassCandidates(
        deviceIdentifier: "apple,j700", hardware: neo, policy: policy
      ).map(\.title)
      XCTAssertTrue(known.contains("macOS 27.2 (26B123)"))
      // Below the chip's minimum (the T8140 needs 26.0) is never offered.
      XCTAssertFalse(known.contains { $0.hasPrefix("macOS 13.5") })
      XCTAssertThrowsError(
        try choose(neo, override: StubOverrideChoice(version: "13.5", build: "22G74"))
      ) {
        guard
          case .stubOverride(.unknown(let requested, let listed))? =
            $0 as? NativeFirmwareSelectionError
        else { return XCTFail("\($0)") }
        XCTAssertEqual(requested, "macOS 13.5 (22G74)")
        XCTAssertEqual(listed, known)
      }
    }

    /// A board the pinned 27.2 entry names is stopped below 27.2 by default,
    /// but an expert override to one of its older entries is the owner's
    /// explicit choice and selects that entry.
    func testAnOverrideIsNotStoppedByThePinnedBoardRule() throws {
      let policy = try NativeInspectionPolicy.sealed()
      let j615 = NativeInspectionHardware(
        chipID: 0x8122, bootVersion: "mBoot-18000.161.10", macOSVersion: "26.6.2",
        recoveryVersion: "25.7.83.0.0,0")
      func choose(_ override: StubOverrideChoice?) throws -> NativeFirmwareSelection {
        try NativeFirmwareSelection.choose(
          deviceIdentifier: "apple,j615",
          facts: .init(deviceIdentifier: "apple,j615", hardware: j615),
          metadata: metadata(supported: nil), policy: policy, stubOverride: override)
      }
      XCTAssertThrowsError(try choose(nil)) {
        XCTAssertEqual(
          $0 as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"))
      }
      let older = try XCTUnwrap(policy.firmware.first { $0.version == "14.8.3" }).stubChoice
      XCTAssertEqual(try choose(older).version, "14.8.3")
    }

    func testResolveTakesAVersionOrABuildAndRefusesTheRest() throws {
      let policy = try NativeInspectionPolicy.sealed()
      func resolve(_ text: String) throws -> StubOverrideChoice {
        try NativeStubOverride.resolve(
          text, deviceIdentifier: "apple,j700", hardware: neo, policy: policy)
      }
      XCTAssertEqual(try resolve("26.6"), StubOverrideChoice(version: "26.6", build: "25G72"))
      XCTAssertEqual(try resolve("25g83"), StubOverrideChoice(version: "26.6.2", build: "25G83"))
      // 27.2 has three builds and the J700's entries list none of them: the
      // general image, last in policy order, wins.
      XCTAssertEqual(try resolve("27.2"), StubOverrideChoice(version: "27.2", build: "26B123"))
      XCTAssertEqual(try resolve("26B8125"), StubOverrideChoice(version: "27.2", build: "26B8125"))
      XCTAssertThrowsError(try resolve("26.7")) {
        XCTAssertTrue(
          ($0 as? NativeStubOverrideError)?.message.contains("not one this installer knows")
            ?? false)
      }
    }

    func testTheWarningNamesBothStubs() {
      XCTAssertEqual(
        NativeStubOverride.warning(
          chosen: StubOverrideChoice(version: "26.6", build: "25G72"),
          default: StubOverrideChoice(version: "26.6.2", build: "25G83")),
        "macOS stub override: 26.6 (25G72) instead of the default 26.6.2 (25G83); this combination is untested"
      )
      XCTAssertEqual(
        NativeStubOverride.warning(
          chosen: StubOverrideChoice(version: "27.2", build: "26B123"),
          default: StubOverrideChoice(version: "13.5", build: "22G74"), qualified: false),
        "macOS stub override: 27.2 (26B123) instead of the default 13.5 (22G74); this stub is not qualified for this Mac, use it at your own risk"
      )
    }

    func testTheBuildComesFromThePinOrTheRestoreImageName() {
      XCTAssertEqual(
        NativeStubOverride.build(
          inSourceURL: "https://updates.cdn-apple.com/x/UniversalMac_26.6.2_25G83_Restore.ipsw"),
        "25G83")
      XCTAssertEqual(
        NativeStubOverride.build(inSourceURL: "https://updates.cdn-apple.com/x/f6d1.zip"), "")
    }

    func testJ616sAllowsOlderStubOverridesDownToLaunchWhileKeeping272Default() throws {
      let policy = try NativeInspectionPolicy.sealed()
      let device = try XCTUnwrap(policy.devices["j616s"])
      XCTAssertEqual(device.minimum, "15.1")
      XCTAssertEqual(device.defaultMinimum, "27.2")
      XCTAssertEqual(policy.chipMinimum[String(0x6040)], "15.1")
      let j616s272 = NativeInspectionHardware(
        chipID: 0x6040, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
        recoveryVersion: "26.2.123.0.0,0")
      let j616s2662 = NativeInspectionHardware(
        chipID: 0x6040, bootVersion: "mBoot-18000.161.10", macOSVersion: "26.6.2",
        recoveryVersion: "25.7.83.0.0,0")
      let meta = try metadata(supported: nil)
      func select(
        _ hardware: NativeInspectionHardware, override: StubOverrideChoice?
      ) throws -> NativeFirmwareSelection {
        try NativeFirmwareSelection.choose(
          deviceIdentifier: "apple,j616s",
          facts: .init(deviceIdentifier: "apple,j616s", hardware: hardware),
          metadata: meta, policy: policy, stubOverride: override)
      }
      // Fresh install still defaults to 27.2 and asks 26.6.2 hosts to update.
      let standard = try select(j616s272, override: nil)
      XCTAssertEqual(standard.version, "27.2")
      XCTAssertEqual(standard.pin?.build, "26B123")
      XCTAssertThrowsError(try select(j616s2662, override: nil)) { error in
        XCTAssertEqual(
          error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"))
      }
      // Initial inspection with baselineMetadata still sizes J616s at 6 GB.
      XCTAssertEqual(
        try policy.stubBytes(
          "apple,j616s", hardware: j616s272, metadata: policy.baselineMetadata),
        5_999_951_872)
      // --stub-version 26.6.2 / 25G83 is offered, resolves, and selects 25G83.
      let expected2662 = StubOverrideChoice(version: "26.6.2", build: "25G83")
      let candidates = try NativeStubOverride.candidates(
        deviceIdentifier: "apple,j616s", hardware: j616s272, policy: policy)
      XCTAssertTrue(candidates.contains(expected2662))
      XCTAssertEqual(
        try NativeStubOverride.resolve(
          "26.6.2", deviceIdentifier: "apple,j616s", hardware: j616s272, policy: policy),
        expected2662)
      XCTAssertEqual(
        try NativeStubOverride.resolve(
          "25G83", deviceIdentifier: "apple,j616s", hardware: j616s272, policy: policy),
        expected2662)
      for host in [j616s272, j616s2662] {
        let picked = try select(host, override: expected2662)
        XCTAssertEqual(picked.version, "26.6.2")
        XCTAssertEqual(picked.stubBytes, 5_999_951_872)
        XCTAssertEqual(picked.cautions, [])
        XCTAssertTrue(
          picked.sourceURL.lastPathComponent.hasSuffix("UniversalMac_26.6.2_25G83_Restore.ipsw"))
      }
      XCTAssertEqual(
        NativeStubOverride.warning(chosen: expected2662, default: standard.stubChoice),
        "macOS stub override: 26.6.2 (25G83) instead of the default 27.2 (26B123);"
          + " this combination is untested")
      // Custom stubs down to J616s launch (15.1) are allowed; older builds are refused.
      let pkg =
        "https://swcdn.apple.com/content/downloads/00/00/000-00000-A_TEST/"
        + "fixture/InstallAssistant.pkg"
      let launch = StubOverrideChoice(version: "15.1", build: "24B2083", sourceURL: pkg)
      let custom = try select(j616s272, override: launch)
      XCTAssertEqual(custom.version, "15.1")
      XCTAssertEqual(custom.stubBytes, 2_499_805_184)
      XCTAssertEqual(custom.cautions.count, 1)
      XCTAssertEqual(
        try policy.stubBytes(
          "apple,j616s", hardware: j616s272, metadata: meta, stubOverride: launch),
        2_499_805_184)
      let tooOld = StubOverrideChoice(version: "14.8.3", build: "23J220", sourceURL: pkg)
      XCTAssertThrowsError(try select(j616s272, override: tooOld)) { error in
        XCTAssertEqual(
          error as? NativeFirmwareSelectionError,
          .stubOverride(.belowMinimum(requested: tooOld.title, minimum: "15.1")))
      }
    }

    /// Ryan's 12-17 J616s report: Custom "15.1" found nothing, because only
    /// the full-installer catalog was asked, and it starts at 15.7.9 there.
    func testACustomJ616sStubReachesItsLaunchBuildThroughApplesRestoreImages() async throws {
      func noCatalog(_: String, _: String) async throws -> AppleFullInstaller {
        XCTFail("A restore image was listed; the catalog must not be asked")
        throw CancellationError()
      }
      let images = AppleRestoreImageIndex.images
      let launch = try await NativeStubOverride.customChoice(
        "15.1", deviceClass: "j616sap", images: images, catalog: noCatalog)
      XCTAssertEqual(launch.version, "15.1")
      XCTAssertEqual(launch.build, "24B2083")
      let url = try XCTUnwrap(launch.sourceURL)
      XCTAssertTrue(url.hasPrefix("https://updates.cdn-apple.com/"), url)
      XCTAssertTrue(url.hasSuffix("/UniversalMac_15.1_24B2083_Restore.ipsw"), url)
      XCTAssertTrue(launch.isWellFormed)
      XCTAssertTrue(launch.isCustom)
      // The build names the same image; a version takes its newest build.
      let byBuild = try await NativeStubOverride.customChoice(
        "24b2083", deviceClass: "j616sap", images: images, catalog: noCatalog)
      XCTAssertEqual(byBuild, launch)
      let fifteenTwo = try await NativeStubOverride.customChoice(
        "15.2", deviceClass: "j616sap", images: images, catalog: noCatalog)
      XCTAssertEqual(fifteenTwo.build, "24C101")

      // The engine reads it as a restore image and checks its build.
      let policy = try NativeInspectionPolicy.sealed()
      let hardware = NativeInspectionHardware(
        chipID: 0x6040, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
        recoveryVersion: "26.2.123.0.0,0")
      let picked = try NativeFirmwareSelection.choose(
        deviceIdentifier: "apple,j616s",
        facts: .init(deviceIdentifier: "apple,j616s", hardware: hardware),
        metadata: try metadata(supported: nil), policy: policy, stubOverride: launch)
      XCTAssertEqual(picked.version, "15.1")
      XCTAssertEqual(picked.expectedBuild, "24B2083")
      XCTAssertEqual(picked.stubBytes, 2_499_805_184)
      XCTAssertEqual(NativeRestoreSourceLayout(sourceURL: picked.sourceURL), .restoreImage)
      XCTAssertEqual(picked.cautions.count, 1)
      XCTAssertTrue(picked.cautions[0].contains("restore images"), picked.cautions[0])
      XCTAssertThrowsError(try picked.requirePinnedManifest(Data(), buildNumber: "24B2082"))

      // Only restore images on Apple's CDN are a source.
      for bad in [
        "http://updates.cdn-apple.com/2024FallFCS/x/UniversalMac_15.1_24B2083_Restore.ipsw",
        "https://example.com/2024FallFCS/x/UniversalMac_15.1_24B2083_Restore.ipsw",
        "https://updates.cdn-apple.com/2024FallFCS/x/UniversalMac_15.1_24B2083_Restore.zip",
        "https://updates.cdn-apple.com/2024FallFCS/x/UniversalMac_15.1_24B2083_Restore.ipsw?a=1",
        "https://updates.cdn-apple.com:8443/x/UniversalMac_15.1_24B2083_Restore.ipsw",
      ] {
        let choice = StubOverrideChoice(version: "15.1", build: "24B2083", sourceURL: bad)
        XCTAssertFalse(choice.isWellFormed, bad)
      }
    }

    func testACustomStubNobodyServesListsTheNearestVersionsForThisMac() async throws {
      let images = [
        AppleRestoreImage(
          version: "15.1", build: "24B2083", released: "2024-10-31",
          url: "https://updates.cdn-apple.com/a/UniversalMac_15.1_24B2083_Restore.ipsw",
          boards: ["j616sap"]),
        AppleRestoreImage(
          version: "15.2", build: "24C2101", released: "2024-12-11",
          url: "https://updates.cdn-apple.com/b/UniversalMac_15.2_24C2101_Restore.ipsw",
          boards: ["j616sap"]),
        AppleRestoreImage(
          version: "15.2", build: "24C101", released: "2024-12-12",
          url: "https://updates.cdn-apple.com/c/UniversalMac_15.2_24C101_Restore.ipsw",
          boards: ["j616sap"]),
        AppleRestoreImage(
          version: "14.6", build: "23G80", released: "2024-07-29",
          url: "https://updates.cdn-apple.com/d/UniversalMac_14.6_23G80_Restore.ipsw",
          boards: ["j413ap"]),
      ]
      var asked = [String]()
      do {
        _ = try await NativeStubOverride.customChoice(
          "14.6", deviceClass: "j616sap", images: images,
          catalog: { request, board in
            asked.append(request + " " + board)
            throw AppleFullInstallerCatalog.NoMatch("14.6")
          })
        XCTFail("A stub nobody serves for this Mac was accepted")
      } catch let failure as RestoreFailure {
        XCTAssertEqual(asked, ["14.6 j616sap"])
        XCTAssertEqual(
          failure.message,
          "Apple has no macOS 14.6 for this Mac, as a restore image or a full installer."
            + " Versions this Mac can use include 15.1 (24B2083), 15.2 (24C101).")
      }
      for message in [
        "Apple's software catalog could not be checked completely.",
        "Apple's software catalog did not answer within 120 seconds. Try again.",
      ] {
        do {
          _ = try await NativeStubOverride.customChoice(
            "14.6", deviceClass: "j616sap", images: images,
            catalog: { _, _ in throw RestoreFailure(message) })
          XCTFail("An unreadable catalog was taken as a no")
        } catch let failure as RestoreFailure {
          XCTAssertEqual(failure.message, message)
        }
      }
      do {
        _ = try await NativeStubOverride.customChoice(
          "14.6", deviceClass: "j616sap", images: images,
          catalog: { _, _ in throw URLError(.notConnectedToInternet) })
        XCTFail("An offline lookup returned a choice")
      } catch let failure as URLError {
        XCTAssertEqual(failure.code, .notConnectedToInternet)
      }
      // A version the list doesn't have still reaches the full-installer catalog.
      let fromCatalog = try await NativeStubOverride.customChoice(
        "15.7.9", deviceClass: "j616sap", images: images,
        catalog: { _, _ in
          AppleFullInstaller(
            version: "15.7.9", build: "24G830",
            packageURL: URL(
              string: "https://swcdn.apple.com/content/downloads/00/00/x/y/InstallAssistant.pkg")!,
            packageBytes: 1, postDate: Date())
        })
      XCTAssertEqual(fromCatalog.build, "24G830")
      XCTAssertTrue(fromCatalog.isWellFormed)
      XCTAssertEqual(
        AppleRestoreImageIndex.nearest("15.1.1", deviceClass: "j616sap", images: images),
        ["15.1 (24B2083)", "15.2 (24C101)"])
      XCTAssertEqual(
        AppleRestoreImageIndex.nearest("not-a-version", deviceClass: "J616SAP", images: images),
        ["15.2 (24C101)", "15.1 (24B2083)"])
    }

    func testOverridesAllowDownToLaunchBuildAcrossGenerationsAndRefuseBelow() throws {
      let policy = try NativeInspectionPolicy.sealed()
      let meta = try metadata(supported: nil)
      let pkg =
        "https://swcdn.apple.com/content/downloads/00/00/000-00000-A_TEST/"
        + "fixture/InstallAssistant.pkg"
      let cases:
        [(board: String, chip: UInt64, launch: String, below: String, defaultVer: String)] =
          [
            ("j413", 0x8112, "12.4", "12.3.1", "27.2"),
            ("j433", 0x8122, "13.7.8", "13.5", "27.2"),
            ("j473", 0x8112, "13.2", "13.1", "27.2"),
            ("j504", 0x8122, "13.7.8", "13.5", "27.2"),
            ("j516s", 0x6030, "14.1", "13.7.8", "27.2"),
            ("j613", 0x8122, "14.4", "14.3.1", "27.2"),
            ("j616s", 0x6040, "15.1", "14.8.3", "27.2"),
            ("j713", 0x8132, "15.3.2", "15.3.1", "27.2"),
            ("j704", 0x8142, "26.0.1", "15.7.9", "27.2"),
            ("j700", 0x8140, "26.3.1", "26.3", "27.2"),
            ("j714s", 0x6050, "26.3.1", "26.3", "27.2"),
            ("j873g", 0x8152, "27.0", "26.6.2", "27.2"),
            ("k114s", 0x6050, "27.2", "27.1", "27.2"),
          ]
      for item in cases {
        let deviceID = "apple," + item.board
        let hw = NativeInspectionHardware(
          chipID: item.chip, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
          recoveryVersion: "26.2.125.8.0,0")
        let facts = NativeFirmwareSelection.Facts(deviceIdentifier: deviceID, hardware: hw)
        let standard = try NativeFirmwareSelection.choose(
          deviceIdentifier: deviceID, facts: facts, metadata: meta, policy: policy)
        XCTAssertEqual(standard.version, item.defaultVer, item.board)
        let atLaunch = StubOverrideChoice(version: item.launch, build: "20A1", sourceURL: pkg)
        let picked = try NativeFirmwareSelection.choose(
          deviceIdentifier: deviceID, facts: facts, metadata: meta, policy: policy,
          stubOverride: atLaunch)
        XCTAssertEqual(picked.version, item.launch, item.board)
        let under = StubOverrideChoice(version: item.below, build: "20A0", sourceURL: pkg)
        XCTAssertThrowsError(
          try NativeFirmwareSelection.choose(
            deviceIdentifier: deviceID, facts: facts, metadata: meta, policy: policy,
            stubOverride: under),
          item.board
        ) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError,
            .stubOverride(.belowMinimum(requested: under.title, minimum: item.launch)),
            item.board)
        }
      }
    }
  }
#endif
