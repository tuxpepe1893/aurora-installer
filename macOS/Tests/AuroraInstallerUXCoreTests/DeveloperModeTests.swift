#if os(macOS)
  import XCTest

  @testable import AuroraAppleInstallerTrustCore
  @testable import AuroraInstallerUXCore

  final class DeveloperModeTests: XCTestCase {
    func testRegularUsersSeeAllFourChannelsInOrder() {
      let expected: [ReleaseChannel] = [.stable, .rc, .testing, .edge]
      XCTAssertEqual(DeveloperMode.menuChannels(isOn: false, inUse: .testing), expected)
      XCTAssertEqual(DeveloperMode.menuChannels(isOn: false, inUse: nil), expected)
      XCTAssertEqual(DeveloperMode.menuChannels(isOn: true, inUse: .testing), expected)
      XCTAssertEqual(DeveloperMode.menuChannels(isOn: false, inUse: .edge), expected)
    }

    func testTurningItOffKeepsEveryPublicChannelPick() {
      XCTAssertNil(DeveloperMode.choiceAfterLeaving(nil))
      for channel in ReleaseChannel.allCases {
        XCTAssertFalse(DeveloperMode.isDeveloperChannel(channel))
        XCTAssertEqual(DeveloperMode.choiceAfterLeaving(channel), channel)
      }
    }

    func testEdgeDecidesTheDefaultWithoutDeveloperMode() {
      XCTAssertEqual(DeveloperMode.edgeDecidingDevice("apple,j700", isOn: false), "apple,j700")
      XCTAssertEqual(DeveloperMode.edgeDecidingDevice("apple,j700", isOn: true), "apple,j700")
      XCTAssertNil(DeveloperMode.edgeDecidingDevice(nil, isOn: false))
    }

    func testAMacWithoutDeveloperModeStillResolvesExplicitOrDefaultChannel() async {
      let preference = ReleaseChannelPreference(
        store: ReleaseChannelPreference.Store(),
        deviceIdentifier: DeveloperMode.edgeDecidingDevice("apple,j700", isOn: false))
      XCTAssertEqual(preference.resolve(descriptorDefault: .testing), .testing)
    }

    func testTheChooserHidesDeveloperOnlyDistributions() {
      XCTAssertEqual(DeveloperMode.developerOnlyDistributions, [])
      for distribution in DeveloperMode.developerOnlyDistributions {
        XCTAssertFalse(
          DeveloperMode.distributions(isOn: false).map(\.distribution).contains(distribution))
        XCTAssertTrue(
          DeveloperMode.distributions(isOn: true).map(\.distribution).contains(distribution))
      }
      XCTAssertTrue(DeveloperMode.distributions(isOn: false).map(\.distribution).contains(.debian))
      XCTAssertTrue(DeveloperMode.distributions(isOn: false).map(\.distribution).contains(.ubuntu))
      XCTAssertTrue(DeveloperMode.distributions(isOn: true).map(\.distribution).contains(.ubuntu))
      XCTAssertEqual(DeveloperMode.distributions(isOn: true), DistributionRegistry.installable)
      let regular = AuroraInstallationSelection()
      XCTAssertEqual(DeveloperMode.selectionAfterLeaving(regular), regular)
      let debian = AuroraInstallationSelection(distribution: .debian, desktop: .minimal)
      XCTAssertEqual(DeveloperMode.selectionAfterLeaving(debian), debian)
      let ubuntu = AuroraInstallationSelection(distribution: .ubuntu, desktop: .minimal)
      XCTAssertEqual(DeveloperMode.selectionAfterLeaving(ubuntu), ubuntu)
    }

    func testAStubOverrideExistsOnlyInDeveloperMode() {
      let mode = DeveloperMode()
      let choice = StubOverrideChoice(version: "26.6", build: "25G83")
      mode.stubOverride = choice
      XCTAssertNil(mode.stubOverride)
      mode.isOn = true
      mode.stubOverride = choice
      XCTAssertEqual(mode.stubOverride, choice)
      XCTAssertEqual(choice.title, "macOS 26.6 (25G83)")
      mode.isOn = false
      XCTAssertNil(mode.stubOverride)
      mode.isOn = true
      XCTAssertNil(mode.stubOverride, "turning it off forgets the pick")
    }

    func testTheStubVersionArgumentTakesBothForms() {
      XCTAssertEqual(DeveloperMode.stubVersionArgument(["app", "--stub-version", "26.6"]), "26.6")
      XCTAssertEqual(DeveloperMode.stubVersionArgument(["app", "--stub-version=25G83"]), "25G83")
      XCTAssertNil(DeveloperMode.stubVersionArgument(["app", "--stub-version"]))
      XCTAssertNil(DeveloperMode.stubVersionArgument(["app", "--stub-version", "--simulate"]))
      XCTAssertNil(DeveloperMode.stubVersionArgument(["app"]))
      // Outside Developer mode and without the argument nothing is asked for.
      XCTAssertNil(DeveloperMode().stubOverride)
    }

    func testTheStage2ArgumentAndModeLifecycle() {
      XCTAssertEqual(
        DeveloperMode.stage2Argument(["app", "--stage2", "/tmp/boot.bin"]), "/tmp/boot.bin")
      XCTAssertEqual(
        DeveloperMode.stage2Argument(["app", "--stage2=/tmp/boot.bin"]), "/tmp/boot.bin")
      XCTAssertNil(DeveloperMode.stage2Argument(["app", "--stage2"]))
      XCTAssertNil(DeveloperMode.stage2Argument(["app", "--stage2", "--simulate"]))
      XCTAssertNil(DeveloperMode.stage2Argument(["app"]))
      let mode = DeveloperMode()
      mode.customStage2Path = "/tmp/boot.bin"
      XCTAssertNil(mode.customStage2Path, "ignored while Developer mode is off")
      mode.isOn = true
      mode.customStage2Path = " /tmp/boot.bin "
      XCTAssertEqual(mode.customStage2Path, "/tmp/boot.bin")
      mode.isOn = false
      XCTAssertNil(mode.customStage2Path)
      mode.isOn = true
      XCTAssertNil(mode.customStage2Path, "turning it off forgets Stage 2")
    }

    func testHasActiveOverridesTracksEverySetupOverrideAndClearsOnOff() {
      let mode = DeveloperMode()
      XCTAssertFalse(mode.hasActiveOverrides)
      mode.isOn = true
      XCTAssertFalse(mode.hasActiveOverrides)
      mode.installMode = .installWithProxyMarker
      XCTAssertTrue(mode.hasActiveOverrides)
      mode.isOn = false
      XCTAssertFalse(mode.hasActiveOverrides)

      mode.isOn = true
      mode.stubName = "Aurora Lab"
      XCTAssertTrue(mode.hasActiveOverrides)
      mode.isOn = false
      XCTAssertFalse(mode.hasActiveOverrides)

      mode.isOn = true
      mode.customStage1Path = "/tmp/aura.macho"
      XCTAssertTrue(mode.hasActiveOverrides)
      mode.isOn = false
      XCTAssertFalse(mode.hasActiveOverrides)

      mode.isOn = true
      mode.customStage2Path = "/tmp/boot.bin"
      XCTAssertTrue(mode.hasActiveOverrides)
      mode.isOn = false
      XCTAssertFalse(mode.hasActiveOverrides)
    }

    func testTheModeIsNeverSaved() {
      XCTAssertFalse(DeveloperMode().isOn)
      let defaults = UserDefaults.standard.dictionaryRepresentation().keys
      XCTAssertFalse(defaults.contains { $0.localizedCaseInsensitiveContains("developermode") })
    }
  }
#endif
