#if os(macOS)
  import Foundation
  import RecoveryAccountCore
  import XCTest
  @testable import AuroraAppleInstallerTrustCore

  extension NativeESPPayloadPlan {
    /// Admission behind a receipt recording a finished padded enrollment.
    fileprivate func admitWithPaddedReceipt(
      _ installed: Data, espUUID: String, allowDifferentStage1Code: Bool = false
    ) throws -> NativeStubFileIdentity {
      try admitPreservedStage1(
        installed, espUUID: espUUID, allowDifferentStage1Code: allowDifferentStage1Code,
        enrolledExecuteWindow: ExecuteWindow.size)
    }
  }

  final class NativePreservedStage1Tests: XCTestCase {
    func testModernAndLegacyStageOneRequireAnExactExistingBootImage() async throws {
      for device in ["apple,j700", "apple,j314s"] {
        let plan = try await NativeESPFileTests.plan(deviceIdentifier: device)
        let uuid = UUID().uuidString.lowercased()
        let installed =
          plan.usesLegacyStage1
          ? try NativeLegacyStage1.fill(
            plan.stage1, uuid: uuid, path: "m1n1/boot.bin")
          : try NativeBootChain.fillStage1(
            plan.stage1, uuid: uuid, path: "m1n1/boot.bin",
            windowMilliseconds: plan.windowMilliseconds)
        let admitted = try plan.admitWithPaddedReceipt(installed, espUUID: uuid)
        XCTAssertEqual(admitted.bytes, installed.count)
        XCTAssertEqual(admitted.sha256, NativeStubFileStore.hash(installed))

        var changed = installed
        changed[0] ^= 1
        XCTAssertThrowsError(try plan.admitWithPaddedReceipt(changed, espUUID: uuid))
        XCTAssertThrowsError(
          try plan.admitWithPaddedReceipt(installed, espUUID: UUID().uuidString))
      }
    }

    func testAResetAdmitsOnlyTheStage2PathOfItsMode() async throws {
      var plan = try await NativeESPFileTests.plan(deviceIdentifier: "apple,j700")
      let uuid = UUID().uuidString.lowercased()
      func filled(_ path: String) throws -> Data {
        try NativeBootChain.fillStage1(
          plan.stage1, uuid: uuid, path: path, windowMilliseconds: plan.windowMilliseconds)
      }
      let standard = try filled(AuraStage1Format.standardStage2Path)
      let confined = try filled(AuraStage1Format.confinedStage2Path)
      let other = try filled("m1n1/other.bin")
      // An unpadded Stage 1 loads m1n1/boot.bin; a padded one loads m1n1/boot-ctxr.bin.
      for (machO, own, foreign) in [(false, standard, confined), (true, confined, standard)] {
        plan.executeWindow = machO
        let admitted = try plan.admitWithPaddedReceipt(own, espUUID: uuid)
        XCTAssertEqual(admitted.sha256, NativeStubFileStore.hash(own))
        var rebuilt = own
        rebuilt[0] ^= 1
        XCTAssertThrowsError(try plan.admitWithPaddedReceipt(rebuilt, espUUID: uuid))
        _ = try plan.admitWithPaddedReceipt(rebuilt, espUUID: uuid, allowDifferentStage1Code: true)
        for refused in [foreign, other] {
          XCTAssertThrowsError(try plan.admitWithPaddedReceipt(refused, espUUID: uuid))
          XCTAssertThrowsError(
            try plan.admitWithPaddedReceipt(refused, espUUID: uuid, allowDifferentStage1Code: true))
        }
      }
    }

    func testAnEarlierInstallersUnpaddedMachOStage1IsRefusedWithWhatToDo() async throws {
      var plan = try await NativeESPFileTests.plan(deviceIdentifier: "apple,j700")
      plan.executeWindow = true
      let uuid = UUID().uuidString.lowercased()
      let unpadded = try NativeBootChain.fillStage1(
        plan.stage1, uuid: uuid, path: AuraStage1Format.standardStage2Path,
        windowMilliseconds: plan.windowMilliseconds)
      for different in [false, true] {
        XCTAssertThrowsError(
          try plan.admitWithPaddedReceipt(
            unpadded, espUUID: uuid, allowDifferentStage1Code: different)
        ) {
          XCTAssertEqual($0 as? NativePreservedInstallError, .earlierStage1)
        }
      }
      let summary = try XCTUnwrap(
        NativeInstallerExecutor.preservedSummary(for: NativePreservedInstallError.earlierStage1))
      XCTAssertTrue(summary.contains("Update its boot loader first"), summary)
      // Its screen leads with Update Boot Loader rather than Check again.
      XCTAssertEqual(
        NativeInstallerExecutor.preservedReason(for: NativePreservedInstallError.earlierStage1),
        .reinstallRequired)
      // On M1 to M3 the unpadded Stage 1 on that path is its own, and is admitted.
      plan.executeWindow = false
      _ = try plan.admitWithPaddedReceipt(unpadded, espUUID: uuid)
    }

    func testCrossDistroResetKeepsAValidEnrolledModernStageOne() async throws {
      let plan = try await NativeESPFileTests.plan(deviceIdentifier: "apple,j700")
      XCTAssertFalse(plan.usesLegacyStage1)
      let uuid = UUID().uuidString.lowercased()
      var installed = try NativeBootChain.fillStage1(
        plan.stage1, uuid: uuid, path: "m1n1/boot.bin",
        windowMilliseconds: plan.windowMilliseconds)
      installed[0] ^= 1  // Another distro built the enrolled code differently.
      XCTAssertThrowsError(try plan.admitWithPaddedReceipt(installed, espUUID: uuid))
      let admitted = try plan.admitWithPaddedReceipt(
        installed, espUUID: uuid, allowDifferentStage1Code: true)
      XCTAssertEqual(admitted.sha256, NativeStubFileStore.hash(installed))
      XCTAssertThrowsError(
        try plan.admitWithPaddedReceipt(
          installed, espUUID: UUID().uuidString, allowDifferentStage1Code: true))

      let magic = Data("AURORA-S1-CFG01\0".utf8)
      let offset = try XCTUnwrap(installed.range(of: magic)?.upperBound)
      installed[offset + 48] ^= 1
      XCTAssertThrowsError(
        try plan.admitWithPaddedReceipt(
          installed, espUUID: uuid, allowDifferentStage1Code: true))
    }

    func testSameDistroResetWithEarlierValidStage1AsksForBootLoaderUpdate() async throws {
      var plan = try await NativeESPFileTests.plan(deviceIdentifier: "apple,j700")
      let uuid = UUID().uuidString.lowercased()
      for (machO, path) in [
        (false, AuraStage1Format.standardStage2Path),
        (true, AuraStage1Format.confinedStage2Path),
      ] {
        plan.executeWindow = machO
        var installed = try NativeBootChain.fillStage1(
          plan.stage1, uuid: uuid, path: path, windowMilliseconds: plan.windowMilliseconds)
        installed[0] ^= 1  // Intact Aurora Stage 1 from an earlier revision (e.g. b20 vs b23).
        XCTAssertThrowsError(try plan.admitWithPaddedReceipt(installed, espUUID: uuid)) {
          XCTAssertEqual($0 as? NativePreservedInstallError, .earlierStage1)
        }
        // Wrong ESP UUID or damaged config still fails closed as invalidStage1.
        XCTAssertThrowsError(
          try plan.admitWithPaddedReceipt(installed, espUUID: UUID().uuidString)
        ) {
          XCTAssertEqual($0 as? NativeBootChainError, .invalidStage1)
        }
        var tampered = installed
        let magic = Data("AURORA-S1-CFG01\0".utf8)
        let offset = try XCTUnwrap(tampered.range(of: magic)?.upperBound)
        tampered[offset + 48] ^= 1
        XCTAssertThrowsError(try plan.admitWithPaddedReceipt(tampered, espUUID: uuid)) {
          XCTAssertEqual($0 as? NativeBootChainError, .invalidStage1)
        }
      }
      // Legacy text Stage 1 with modified code still fails as invalidStage1.
      let legacyPlan = try await NativeESPFileTests.plan(deviceIdentifier: "apple,j314s")
      XCTAssertTrue(legacyPlan.usesLegacyStage1)
      var legacy = try NativeLegacyStage1.fill(
        legacyPlan.stage1, uuid: uuid, path: AuraStage1Format.standardStage2Path)
      legacy[0] ^= 1
      XCTAssertThrowsError(try legacyPlan.admitWithPaddedReceipt(legacy, espUUID: uuid)) {
        XCTAssertEqual($0 as? NativeBootChainError, .invalidStage1)
      }
    }

    func testAResetRefusesAnEnrolledObjectWithoutTheFullExecuteWindow() async throws {
      var plan = try await NativeESPFileTests.plan(deviceIdentifier: "apple,j700")
      plan.executeWindow = true
      let uuid = UUID().uuidString.lowercased()
      // The bytes match exactly: only the receipt says how it was enrolled.
      let own = try NativeBootChain.fillStage1(
        plan.stage1, uuid: uuid, path: AuraStage1Format.confinedStage2Path,
        windowMilliseconds: plan.windowMilliseconds)
      for different in [false, true] {
        for window: UInt64? in [nil, 0, 4 << 20, ExecuteWindow.size - 1] {
          XCTAssertThrowsError(
            try plan.admitPreservedStage1(
              own, espUUID: uuid, allowDifferentStage1Code: different,
              enrolledExecuteWindow: window)
          ) {
            XCTAssertEqual($0 as? NativePreservedInstallError, .earlierStage1)
          }
        }
        for window in [ExecuteWindow.size, ExecuteWindow.size + (2 << 20)] {
          _ = try plan.admitPreservedStage1(
            own, espUUID: uuid, allowDifferentStage1Code: different,
            enrolledExecuteWindow: window)
        }
      }
      // M1 to M3 enroll no window, so their receipts never record one.
      plan.executeWindow = false
      let standard = try NativeBootChain.fillStage1(
        plan.stage1, uuid: uuid, path: AuraStage1Format.standardStage2Path,
        windowMilliseconds: plan.windowMilliseconds)
      _ = try plan.admitPreservedStage1(standard, espUUID: uuid, enrolledExecuteWindow: nil)
    }

    func testTheEnrolledWindowComesOnlyFromAFinishedPaddedReceipt() throws {
      func receipt(_ fields: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: fields)
      }
      let padded: [String: Any] = [
        "schema": 1, "mode": "macho", "status": "installed",
        "stage2Path": AuraStage1Format.confinedStage2Path,
        "executeWindowSize": ExecuteWindow.size,
      ]
      XCTAssertEqual(
        NativePreservedEnrolledWindow.read(receipt: try receipt(padded)), ExecuteWindow.size)
      XCTAssertNil(NativePreservedEnrolledWindow.read(receipt: nil))
      XCTAssertNil(NativePreservedEnrolledWindow.read(receipt: Data("{".utf8)))
      var unpadded = padded
      unpadded.removeValue(forKey: "executeWindowSize")
      XCTAssertNil(NativePreservedEnrolledWindow.read(receipt: try receipt(unpadded)))
      var standard = padded
      standard["mode"] = "macho-standard"
      XCTAssertNil(NativePreservedEnrolledWindow.read(receipt: try receipt(standard)))
      var pending = padded
      pending["status"] = "pending"
      XCTAssertNil(NativePreservedEnrolledWindow.read(receipt: try receipt(pending)))
      var wrongType = padded
      wrongType["executeWindowSize"] = true
      XCTAssertNil(NativePreservedEnrolledWindow.read(receipt: try receipt(wrongType)))
      wrongType["executeWindowSize"] = "134217728"
      XCTAssertNil(NativePreservedEnrolledWindow.read(receipt: try receipt(wrongType)))
    }

    /// M1 to M3 Reset never opens Recovery's receipt, so one the protected
    /// tree cannot read does not abort it; execute-window chips still fail closed.
    func testOnlyExecuteWindowChipsReadTheReceipt() throws {
      struct Unreadable: Error {}
      var reads = 0
      let legacy = try NativePreservedEnrolledWindow.load(executeWindow: false) {
        reads += 1
        throw Unreadable()
      }
      XCTAssertNil(legacy)
      XCTAssertEqual(reads, 0)
      XCTAssertThrowsError(
        try NativePreservedEnrolledWindow.load(executeWindow: true) {
          reads += 1
          throw Unreadable()
        }
      ) { XCTAssertTrue($0 is Unreadable) }
      XCTAssertEqual(reads, 1)
      let padded = try JSONSerialization.data(withJSONObject: [
        "mode": "macho", "status": "installed", "executeWindowSize": ExecuteWindow.size,
      ])
      XCTAssertEqual(
        try NativePreservedEnrolledWindow.load(executeWindow: true) { padded },
        ExecuteWindow.size)
      XCTAssertNil(try NativePreservedEnrolledWindow.load(executeWindow: true) { nil })
    }
  }
#endif
