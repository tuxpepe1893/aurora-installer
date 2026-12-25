#if os(macOS)
  import AuroraAppleInstallerTrustCore
  import XCTest
  @testable import AuroraAppleInstallerApp

  /// The simulation reaches a release build only through AURORA_PLAYGROUND.
  final class PlaygroundGateTests: XCTestCase {
    func testOnlyAPlaygroundBuildStartsInTheSimulation() {
      #if AURORA_PLAYGROUND
        XCTAssertTrue(Playground.isAvailable)
        XCTAssertTrue(Playground.isSimulating)
      #else
        XCTAssertFalse(Playground.isAvailable)
        XCTAssertFalse(Playground.isSimulating)
      #endif
    }

    func testANormalReleaseBuildHasNoSimulation() {
      #if !DEBUG && !AURORA_PLAYGROUND
        // InstallerSimulationEnvironment is compiled out; this file would
        // not build if a release target could name it.
        XCTAssertFalse(Playground.isAvailable)
      #endif
    }

    func testTheFlavourOffersItsFeaturedTargetFirst() {
      let aurora = InstallerFlavour.featuringOmarchy
      let offered = aurora.offered(from: [.fedora, .arch, .omarchy])
      XCTAssertEqual(offered.first?.targetID, "omarchy")
      XCTAssertEqual(aurora.featured(in: offered)?.targetID, "omarchy")
      XCTAssertEqual(InstallerFlavour.omarchy.offered(from: [.fedora]).map(\.targetID), ["omarchy"])
    }

    func testEncryptionStartsOffExceptForOmarchy() {
      for entry in DistributionRegistry.all {
        XCTAssertEqual(entry.encryptsByDefault, entry.targetID == "omarchy", entry.id)
      }
    }
  }
#endif
