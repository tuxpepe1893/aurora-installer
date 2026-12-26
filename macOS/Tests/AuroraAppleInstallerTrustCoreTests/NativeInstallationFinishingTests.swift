#if os(macOS)
  import AuroraFirmware
  import Darwin
  import Foundation
  import XCTest
  @testable import AuroraAppleInstallerTrustCore

  final class NativeInstallationFinishingTests: XCTestCase, @unchecked Sendable {
    final class Fixture: @unchecked Sendable {
      let esp: NativeESPFileTests.Fixture
      let inputs: NativeNeoPeripheralInputTests.InputFixture
      let peripherals: PreparedNativePeripheralInputs?
      let machine: String
      let touchCalibration: Data
      let plan: NativeStubFilePlan
      let template: PreparedNativeRecoveryTemplate
      var recoveryCamera: Data?
      var imageOpens = 0
      var rejectDetach = false
      var attachment: URL?
      var cameraCalibration: Data?
      /// The ADT Wi-Fi board, and the board's files from the stub restore
      /// image's System volume, a tree with a `wifi` directory. Without a
      /// tree the stub's image is one the recipes do not cover; with
      /// `stubLacksBoard` it is covered but names no files for the board.
      var wifiBoard: String?
      var systemFirmware: URL?
      var stubLacksBoard = false
      /// More Bluetooth files of the Recovery image: name to contents.
      var otherBluetooth: [String: Data] = [:]
      var base: NativeStubFileTests.ExecutionFixture { esp.images.base }
      init(
        machine: String = "j700", machO: Bool = false, secureStage1StandIn: Bool = false,
        customStage1: Data? = nil, installIDs: Bool = false,
        preparedSource: URL = URL(string: "https://example.test/restore.ipsw")!
      ) async throws {
        self.machine = machine
        let esp = try await NativeESPFileTests.Fixture(
          deviceIdentifier: "apple," + machine, machO: machO,
          secureStage1StandIn: secureStage1StandIn, customStage1: customStage1,
          installIDs: installIDs)
        self.esp = esp
        try await esp.prepare()
        let inputs = try NativeNeoPeripheralInputTests.InputFixture()
        self.inputs = inputs
        let peripherals =
          machine == "j700"
          ? try await inputs.preparer(sourceURL: preparedSource).prepare(
            package: inputs.package, rawDirectory: inputs.raw)
          : nil
        self.peripherals = peripherals
        let url = try XCTUnwrap(
          Bundle.module.url(
            forResource: "native-finishing", withExtension: "json", subdirectory: "Fixtures"))
        let document = try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: url))
        touchCalibration = try XCTUnwrap(document["touch-calibration"])
        let archive = try await IPSWArchive.open(
          NativeStubFileTests.Source(
            bytes: XCTUnwrap(document[machine == "j700" ? "archive" : "archive-" + machine])))
        let plan = try await NativeStubFilePlan(
          archive: archive,
          source: .init(
            version: "26.6.2", sourceURL: URL(string: "https://example.test/restore.ipsw")!,
            stubBytes: 8 << 20),
          deviceClass: machine + "ap", boardID: 1, chipID: 2)
        self.plan = plan
        let base = esp.images.base
        try await NativeStubFilesExecution(
          package: base.package, approved: base.approved, plan: plan,
          owner: geteuid(), platform: base.platform, cache: nil
        ).prepare(
          journal: base.journal, authorization: base.authorization, sourceBootstrap: base.bootstrap)
        let vectors =
          try JSONSerialization.jsonObject(
            with: Data(
              contentsOf: XCTUnwrap(
                Bundle.module.url(
                  forResource: "native-handoff-vectors", withExtension: "json",
                  subdirectory: "Fixtures")))) as! [String: Any]
        let metadata = ((vectors["vectors"] as! [[String: Any]])[0]["metadata"] as! String)
        try Data(metadata.utf8).write(to: base.package.metadataURL)
        if let peripherals {
          let manifestURL = peripherals.directory.appendingPathComponent("manifest.json")
          var manifest =
            try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as! [String: Any]
          manifest["binding_digest"] = base.package.bindingDigest
          manifest["plan_digest"] = base.approved.planDigest
          manifest["metadata_digest"] = base.approved.metadataDigest
          manifest["payload_digest"] = base.approved.payloadDigest
          try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]).write(
            to: manifestURL)
        }
        let app = base.directory.appendingPathComponent("Template.app")
        try FileManager.default.createDirectory(
          at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        try PropertyListSerialization.data(
          fromPropertyList: [
            "CFBundleExecutable": "OmarchyRecovery",
            "CFBundleDisplayName": InstallerProductIdentity.appName,
            "OmarchyRecoveryBuildMode": "recovery",
            "OmarchyRecoveryDataLayout": "external-install-data-v1",
          ], format: .xml, options: 0
        ).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let executable = app.appendingPathComponent("Contents/MacOS/OmarchyRecovery")
        try Data("synthetic Recovery executable".utf8).write(to: executable)
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o700], ofItemAtPath: executable.path)
        template = try NativeRecoveryTemplate.prepare(
          source: app, in: base.directory, owner: geteuid(), requirement: "fixture",
          verify: { _ in })
      }
      deinit {
        try? peripherals?.remove()
        inputs.remove()
        template.remove()
      }
      var environment: NativeHandoffEnvironment {
        let original = esp.environment
        return NativeHandoffEnvironment(
          snapshot: original.snapshot, device: original.device,
          command: { executable, args in
            let data = try original.command(executable, args)
            if args == ["info", "-plist", "disk8s1"] {
              var object =
                try PropertyListSerialization.propertyList(from: data, format: nil)
                as! [String: Any]
              object["VolumeName"] = "Fedora Aurora Remix"
              return try PropertyListSerialization.data(
                fromPropertyList: object, format: .xml, options: 0)
            }
            return data
          }, ownerUUID: original.ownerUUID, rawDigest: esp.images.platform.digest,
          verifyRecovery: { _, _ in }, owner: geteuid(), mountRoot: original.mountRoot,
          sourcePrebootMount: original.sourcePrebootMount, verifyMount: original.verifyMount)
      }
      var vendor: NativeVendorFirmware {
        NativeVendorFirmware(
          package: base.package, approved: base.approved, plan: plan, peripherals: peripherals,
          owner: geteuid(), environment: environment, disks: esp.images.platform.disks,
          ambientLight: { self.machine == "j314s" ? Data("synthetic generic ALS".utf8) : nil },
          openImage: { _, parent in
            self.imageOpens += 1
            let directory = parent.appendingPathComponent("firmware-image-" + UUID().uuidString)
            self.attachment = directory
            let root = directory.appendingPathComponent("recovery")
            for path in [
              "usr/share/firmware/wifi", "usr/share/firmware/bluetooth", "usr/sbin", "usr/libexec",
            ] {
              try FileManager.default.createDirectory(
                at: root.appendingPathComponent(path), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            }
            let camera =
              self.machine == "j700"
              ? (self.recoveryCamera ?? Data("raw camera fallback".utf8))
              : try XCTUnwrap(
                self.inputs.value.rawFiles.first { $0.key.hasPrefix("camera/") }?.value)
            try camera.write(to: root.appendingPathComponent("usr/sbin/appleh13camerad"))
            var h17 = Data(repeating: 0, count: 0x6ff4)
            let header = [0x2224_0106, 0x2100_0000, 0, 0, 0x0100_0000, 0x0100_0000, 0, 0x03c0_0000]
            for (index, word) in header.enumerated() {
              for byte in 0..<4 {
                h17[index * 4 + byte] = UInt8(truncatingIfNeeded: word >> (24 - byte * 8))
              }
            }
            try h17.write(to: root.appendingPathComponent("usr/libexec/appleh16camerad"))
            if self.machine != "j700" {
              let url = try XCTUnwrap(
                Bundle.module.url(
                  forResource: "native-finishing", withExtension: "json", subdirectory: "Fixtures"))
              let document = try JSONDecoder().decode(
                [String: Data].self, from: Data(contentsOf: url))
              for (name, data) in document where name.hasPrefix("radio/") {
                let path = root.appendingPathComponent("usr/share/firmware/" + name.dropFirst(6))
                try FileManager.default.createDirectory(
                  at: path.deletingLastPathComponent(), withIntermediateDirectories: true,
                  attributes: [.posixPermissions: 0o700])
                try data.write(to: path)
              }
              for (name, data) in self.otherBluetooth {
                try data.write(
                  to: root.appendingPathComponent("usr/share/firmware/bluetooth/" + name))
              }
            }
            return NativeFirmwareMountedImage(
              directory: directory, root: root, device: "disk99s1",
              command: { _, args in
                XCTAssertEqual(args, ["detach", "/dev/disk99s1"])
                if self.rejectDetach { throw NativeFirmwareInputFailure.detachFailed }
                return Data()
              })
          },
          factoryFiles: { _ in
            var records = [
              "BWC2-synthetic": self.inputs.value.local["factory"]!,
              "HmCA-synthetic": Data("synthetic factory ALS".utf8),
              "trustobject-current": Data("synthetic trust record".utf8),
            ]
            records["iCCl-synthetic"] = self.cameraCalibration
            if self.machine == "j314s" {
              func der(_ tag: UInt8, _ body: Data) -> Data {
                Data([tag, UInt8(body.count)]) + body
              }
              func img4(_ kind: String, _ payload: Data) -> Data {
                let im4p = der(
                  0x30,
                  der(0x16, Data("IM4P".utf8)) + der(0x16, Data(kind.utf8))
                    + der(0x16, Data("1.0".utf8)) + der(0x04, payload))
                return der(0x30, der(0x16, Data("IMG4".utf8)) + im4p)
              }
              let adcl =
                Data("LCDA".utf8) + Data([0, 0, 3, 0, 4, 0, 0, 0])
                + Data("synthetic-adcl".utf8)
              let dcfg = der(0x30, der(0x04, Data("synthetic-dcfg".utf8)))
              records["ADCL-synthetic"] = img4("ADCL", adcl)
              records["dCfg-synthetic"] = img4("dCfg", dcfg)
            }
            return records
          },
          admitESPFilesystem: { _ in },
          wifiBoard: { self.wifiBoard },
          stubWiFi: { owner, _, _, _, _ in
            if self.stubLacksBoard { throw NativeFirmwareInputFailure.invalidSource }
            guard let root = self.systemFirmware else { return nil }
            let snapshot = try NativeFirmwareInputFiles.snapshot(
              root: root, prefix: "wifi",
              tree: NativeHandoffFileTree(root, protected: true, owner: owner), owner: owner)
            return NativeSystemWiFiFirmware.Extracted(build: "26B123", snapshot: snapshot)
          },
          stubISPANE: { _, _, machine, _ in
            guard machine == "j314s" else { return nil }
            return NativeISPANEInputs.Extracted(
              build: "26B123", board: machine, data: Data("synthetic ispane".utf8))
          },
          stubDisplayCalibration: { _, _, machine, _ in
            guard machine == "j314s" else { return nil }
            return NativeDisplayCalibrationInputs.Extracted(
              build: "26B123", machine: machine,
              files: [
                "238-od.bin": Data("LCDA".utf8) + Data([0, 0, 3, 0, 4, 0, 0, 0])
                  + Data("synthetic display od".utf8)
              ])
          },
          audioTuning: { _, _ in
            // Synthetic tuning: a laptop with speaker calibration, and a
            // desktop without it that still gets its tuning folder.
            NativeAudioTuningInputs.Snapshot(
              acousticID: self.machine == "j314s" ? 8 : 1,
              thieleSmall: self.machine == "j314s" ? Data("synthetic SpTS".utf8) : nil,
              files: [
                "DSP/Graphs/builtin_speaker_out.dspg": Data("graphName \"synthetic\"\n".utf8),
                "DSP/Strips/builtin_speaker_out_general.austrip": Data("synthetic strip".utf8),
              ], build: "00A000",
              selection: [
                "DeviceDSPDatabase.plist": Data("synthetic database entry".utf8),
                "Config/AID\(self.machine == "j314s" ? 8 : 1).plist": Data("synthetic config".utf8),
              ], maskLattice: SyntheticLattice.table)
          })
      }
      var recovery: NativeRecoveryInstallation {
        NativeRecoveryInstallation(
          package: base.package, approved: base.approved, template: template,
          owner: geteuid(), environment: environment, disks: esp.images.platform.disks,
          verifyApp: { _, requirement in XCTAssertEqual(requirement, "fixture") },
          admitESPFilesystem: { _ in })
      }
      var completion: NativeInstallationCompletion {
        NativeInstallationCompletion(
          package: base.package, approved: base.approved, owner: geteuid(),
          environment: environment, disks: esp.images.platform.disks, admitESPFilesystem: { _ in })
      }
      func prepareVendor() async throws -> NativeVendorFirmware.Receipt {
        try await vendor.prepare(
          journal: base.journal, authorization: base.authorization, bootstrap: base.bootstrap)
      }
      func prepareRecovery() async throws {
        try await recovery.prepare(
          journal: base.journal, authorization: base.authorization, bootstrap: base.bootstrap)
      }
      var vendorEvidence: URL {
        URL(fileURLWithPath: base.journal.path + ".native-vendor-firmware.evidence")
      }
      var system: URL { base.mounts.appendingPathComponent("disk8s1") }
    }

    func testPreparedCameraFollowsTheSelectedRestoreImage() async throws {
      let matched = try await Fixture()
      _ = try await matched.prepareVendor()
      let original = try vendorOutputs(matched).manifest
      XCTAssertTrue(
        original.split(separator: "\n").contains {
          $0.contains("apple/isp_1921_01XX.dat") && $0.hasSuffix(" SOURCE peripherals:neo-v1")
        })

      let different = try XCTUnwrap(URL(string: "https://example.test/other.ipsw"))
      let fixture = try await Fixture(preparedSource: different)
      fixture.recoveryCamera = try XCTUnwrap(
        fixture.inputs.value.rawFiles.first { $0.key.hasPrefix("camera/") }?.value)
      _ = try await fixture.prepareVendor()
      let lines = try vendorOutputs(fixture).manifest.split(separator: "\n")
      let camera = lines.filter { $0.contains("apple/isp_") }
      XCTAssertTrue(camera.contains { $0.contains("apple/isp_1921_01XX.dat") })
      XCTAssertTrue(camera.contains { $0.contains("apple/isp_2224_01XX.dat") })
      XCTAssertTrue(camera.allSatisfy { $0.hasSuffix(" SOURCE stub:recovery") })
      XCTAssertTrue(
        lines.contains {
          $0.contains("mediatek/") && $0.hasSuffix(" SOURCE peripherals:neo-v1")
        })
    }

    func testIncompleteRecoveryCameraCannotBorrowFromAnotherImage() async throws {
      let different = try XCTUnwrap(URL(string: "https://example.test/other.ipsw"))
      let fixture = try await Fixture(preparedSource: different)
      do {
        _ = try await fixture.prepareVendor()
        XCTFail("A required camera setfile came from another image")
      } catch NativeFirmwareInputFailure.invalidSource {
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.vendorEvidence.path))
        XCTAssertFalse(
          FileManager.default.fileExists(
            atPath: fixture.esp.esp.appendingPathComponent("vendorfw/firmware.tar").path))
      }
    }

    func testGenericLaptopAndSensorlessDesktopFinishWithoutNeoInputs() async throws {
      for machine in ["j314s", "j274"] {
        let fixture = try await Fixture(machine: machine)
        XCTAssertNil(fixture.peripherals)
        _ = try await fixture.prepareVendor()
        let manifest = try String(
          contentsOf: fixture.esp.esp.appendingPathComponent("vendorfw/manifest.txt"),
          encoding: .utf8)
        XCTAssertTrue(manifest.contains("apple/isp_1921_01XX.dat"))
        XCTAssertTrue(manifest.contains("apple/isp_2224_01XX.dat"))
        XCTAssertEqual(manifest.contains("apple/ispane-j314s.afpp"), machine == "j314s")
        XCTAssertFalse(manifest.contains("apple/ispane-j274.afpp"))
        XCTAssertEqual(manifest.contains("apple/display/j314s/238-od.bin"), machine == "j314s")
        XCTAssertEqual(manifest.contains("apple/display/adcl.bin"), machine == "j314s")
        XCTAssertEqual(manifest.contains("apple/display/dcfg.bin"), machine == "j314s")
        XCTAssertFalse(manifest.contains("apple/display/j274/"))
        XCTAssertTrue(manifest.contains("asmedia/asm2214a-apple.bin"))
        XCTAssertTrue(manifest.contains("brcm/brcmfmac4355c1-pcie.apple,j314s.bin"))
        XCTAssertTrue(manifest.contains("brcm/brcmbt4388b0-apple,tokara-a.bin"))
        XCTAssertFalse(manifest.contains("mediatek/"))
        XCTAssertFalse(manifest.contains("j700"))
        XCTAssertEqual(manifest.contains("apple/tpmtfw-j314s.bin"), machine == "j314s")
        XCTAssertEqual(manifest.contains("apple/tpkiwifw-"), machine == "j314s")
        XCTAssertEqual(manifest.contains("apple/aop-als-cal.bin"), machine == "j314s")
        XCTAssertEqual(manifest.contains("apple/HmCA-synthetic"), machine == "j314s")
        XCTAssertFalse(manifest.contains("apple/tpmtfw-j274.bin"))
        let aid = machine == "j314s" ? "AID8" : "AID1"
        XCTAssertTrue(
          manifest.contains("apple/audio-tuning/" + aid + "/DSP/Graphs/builtin_speaker_out.dspg"))
        XCTAssertTrue(manifest.contains("apple/audio-tuning/manifest.json"))
        XCTAssertEqual(
          manifest.contains("apple/audio-tuning/speaker-thiele-small.bin"), machine == "j314s")
        let outputs = try vendorOutputs(fixture)
        XCTAssertEqual(
          outputs.fallback.contains("isp/afpp/j314s/ispane.afpp"), machine == "j314s")
        XCTAssertFalse(outputs.fallback.contains("isp/afpp/j274/ispane.afpp"))
        XCTAssertEqual(
          outputs.fallback.contains("display/j314s/238-od.bin"), machine == "j314s")
        XCTAssertFalse(outputs.fallback.contains("display/j274/"))
        XCTAssertTrue(outputs.fallback.contains("audio-tuning/manifest.json"))
        XCTAssertTrue(
          outputs.fallback.contains(
            "audio-tuning/" + aid + "/DSP/Strips/builtin_speaker_out_general.austrip"))
        // These boards' fixture Stage 1 is the legacy one, which has no boot
        // object, so Recovery is never handed it to enroll raw.
        do {
          try await fixture.prepareRecovery()
          XCTFail("\(machine): Recovery was prepared for a Stage 1 without a boot object")
        } catch {
          XCTAssertEqual(error as? NativeHandoffValidationError, .invalidEvidence, machine)
        }
      }
    }

    /// One board's Wi-Fi files from a 26.6.2 (25G83) System volume, as its
    /// sealed recipe extracts them: only that board's names, each alias a
    /// copy of the file it names.
    static func stubWiFi(in parent: URL, board: String) throws -> URL {
      let root = parent.appendingPathComponent("stub-wifi-" + UUID().uuidString)
      let c2 = root.appendingPathComponent("wifi/C-4388__s-C2")
      try FileManager.default.createDirectory(
        at: c2, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
      func file(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: c2.appendingPathComponent(name))
      }
      try file(board + ".trx", "synthetic C2 firmware")
      try file(board + ".clmb", board + " clm")
      for vendor in ["a", "u"] {
        try file("P-" + board + "_M-WLMT_V-" + vendor + "__m-4.9.txt", "vendor=" + vendor + "\n")
      }
      for sku in BroadcomFirmware.antennaSKUs {
        try file(board + "-" + sku + ".trx", "synthetic C2 firmware")
        try file(board + "-" + sku + ".clmb", board + " clm")
      }
      return root
    }

    func vendorOutputs(_ fixture: Fixture) throws -> (manifest: String, fallback: [String]) {
      let manifest = try String(
        contentsOf: fixture.esp.esp.appendingPathComponent("vendorfw/manifest.txt"),
        encoding: .utf8)
      let listing = try tarOutput(fixture, ["-tzf", "asahi/all_firmware.tar.gz"])
      return (
        manifest, String(decoding: listing, as: UTF8.self).split(separator: "\n").map(String.init)
      )
    }

    private func tarOutput(_ fixture: Fixture, _ arguments: [String]) throws -> Data {
      let tar = Process()
      tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
      tar.currentDirectoryURL = fixture.esp.esp
      tar.arguments = arguments
      let pipe = Pipe()
      tar.standardOutput = pipe
      try tar.run()
      let output = pipe.fileHandleForReading.readDataToEndOfFile()
      tar.waitUntilExit()
      XCTAssertEqual(tar.terminationStatus, 0)
      return output
    }

    func testTouchscreenPublicationWithAndWithoutFactoryCalibration() async throws {
      for hasRecord in [true, false] {
        let fixture = try await Fixture(machine: "j314s")
        let name = "GpCD-synthetic"
        let record = hasRecord ? fixture.touchCalibration : nil
        var vendor = fixture.vendor
        let snapshot = vendor.factoryFiles
        vendor.factoryFiles = { store in
          var files = try snapshot(store)
          files[name] = record
          return files
        }
        let base = fixture.base
        _ = try await vendor.prepare(
          journal: base.journal, authorization: base.authorization, bootstrap: base.bootstrap)

        let raw = "asahi/all_firmware.tar.gz"
        let factory = "com.apple.factorydata/" + name
        let outputs = try vendorOutputs(fixture)
        XCTAssertTrue(outputs.fallback.contains("fud_firmware/j314s/Ap,TouchASICFW.im4p"))
        XCTAssertEqual(outputs.fallback.contains(factory), hasRecord)
        if let record {
          XCTAssertEqual(try tarOutput(fixture, ["-xzOf", raw, factory]), record)
        }
        let image = try tarOutput(fixture, ["-xzOf", raw, "fud_firmware/Firmware/touch.im4p"])
        let expected = try KiwiFirmware.convert(
          image, machine: fixture.machine, factory: record.map { [name: $0] } ?? [:])
        XCTAssertEqual(expected.unitTags, hasRecord ? ["TEST"] : [])
        XCTAssertEqual(expected.defaultTags, hasRecord ? [] : ["TEST"])
        let path = "apple/tpkiwifw-j314s.bin"
        XCTAssertTrue(outputs.manifest.contains(path))
        let published = try tarOutput(fixture, ["-xOf", "vendorfw/firmware.tar", path])
        XCTAssertEqual(published, try XCTUnwrap(expected.files[path]))
      }
    }

    func testStubSystemWiFiReplacesTheBoardAndIsKeptInTheFallbackArchive() async throws {
      let fixture = try await Fixture(machine: "j314s")
      fixture.wifiBoard = "hostomel"
      fixture.systemFirmware = try Self.stubWiFi(in: fixture.base.directory, board: "hostomel")
      _ = try await fixture.prepareVendor()
      let (manifest, fallback) = try vendorOutputs(fixture)
      // When the IPSW provides this board's Wi-Fi, no Wi-Fi files come from
      // the stub's Recovery image and every Wi-Fi line records the IPSW build.
      XCTAssertFalse(manifest.contains("brcm/brcmfmac4355c1-pcie.apple,j314s.bin"))
      let wifiLines = manifest.split(separator: "\n").filter { $0.contains("brcm/brcmfmac") }
      XCTAssertFalse(wifiLines.isEmpty)
      XCTAssertTrue(wifiLines.allSatisfy { $0.hasSuffix(" SOURCE ipsw:26B123") })
      for ext in ["bin", "clm_blob"] {
        XCTAssertTrue(manifest.contains("brcm/brcmfmac4388c2-pcie.apple,hostomel." + ext))
      }
      XCTAssertTrue(manifest.contains("brcm/brcmfmac4388c2-pcie.apple,hostomel-WLMT-u.txt"))
      XCTAssertFalse(manifest.contains("mriya"))
      XCTAssertTrue(manifest.contains("brcm/brcmbt4388b0-apple,tokara-a.bin"))
      XCTAssertTrue(
        manifest.split(separator: "\n").contains {
          $0.contains("asmedia/asm2214a-apple.bin") && $0.hasSuffix(" SOURCE stub:kernel")
        })
      // A later conversion on Linux reads only the IPSW Wi-Fi files.
      XCTAssertTrue(fallback.contains { $0.hasSuffix("firmware/wifi/C-4388__s-C2/hostomel.trx") })
      XCTAssertFalse(fallback.contains { $0.contains("firmware/wifi/") && $0.contains("j314s") })
      XCTAssertTrue(fallback.contains { $0.contains("firmware/bluetooth/") })
    }

    func testBluetoothIsThisBoardsOnlyInThePackageAndTheFallbackArchive() async throws {
      for (board, trimmed) in [("tokara", true), ("j314s", false)] {
        let fixture = try await Fixture(machine: "j314s")
        fixture.wifiBoard = board
        fixture.otherBluetooth = [
          "BCM4388C2_1_PCIE_macOS_Willamette_Garden_OS_USI_1.bin": Data("other board".utf8)
        ]
        _ = try await fixture.prepareVendor()
        let (manifest, fallback) = try vendorOutputs(fixture)
        XCTAssertTrue(manifest.contains("brcm/brcmbt4388b0-apple,tokara-a.bin"), board)
        XCTAssertTrue(manifest.contains("brcm/brcmbt4388b0-apple,tokara-a.ptb"), board)
        XCTAssertTrue(fallback.contains { $0.contains("firmware/bluetooth/BCM4388B0") }, board)
        // An image without this board's Bluetooth keeps its whole set.
        XCTAssertEqual(!manifest.contains("apple,garden"), trimmed, board)
        XCTAssertEqual(!fallback.contains { $0.contains("_Garden_") }, trimmed, board)
      }
    }

    func testRecoveryWiFiStaysForUncoveredStubsAndACoveredStubMustHaveTheBoard() async throws {
      let fixture = try await Fixture(machine: "j314s")
      fixture.wifiBoard = "j314s"
      _ = try await fixture.prepareVendor()
      let (manifest, fallback) = try vendorOutputs(fixture)
      XCTAssertTrue(manifest.contains("brcm/brcmfmac4355c1-pcie.apple,j314s.bin"))
      XCTAssertFalse(manifest.contains("brcmfmac4388c2"))
      XCTAssertFalse(fallback.contains { $0.contains("C-4388__s-C2") })
      // A covered image without this board's files is an error, never the
      // running macOS or a partial set.
      let missing = try await Fixture(machine: "j314s")
      missing.wifiBoard = "hostomel"
      missing.stubLacksBoard = true
      do {
        _ = try await missing.prepareVendor()
        XCTFail("a covered stub image without the board must fail")
      } catch {}
      // Files of another board are refused.
      let other = try await Fixture(machine: "j314s")
      other.wifiBoard = "hostomel"
      other.systemFirmware = try Self.stubWiFi(in: other.base.directory, board: "mriya")
      do {
        _ = try await other.prepareVendor()
        XCTFail("another board's Wi-Fi files must be refused")
      } catch {}
    }

    func testFactoryArchivePreservesThisUnitsRecordsWithOrWithoutCameraCalibration() async throws {
      for hasRecord in [true, false] {
        let fixture = try await Fixture(machine: "j314s")
        if hasRecord { fixture.cameraCalibration = Data("synthetic camera record".utf8) }
        _ = try await fixture.prepareVendor()
        let outputs = try vendorOutputs(fixture)
        var expected = [
          "ADCL-synthetic", "BWC2-synthetic", "HmCA-synthetic", "dCfg-synthetic",
          "trustobject-current",
        ]
        if hasRecord { expected.append("iCCl-synthetic") }
        XCTAssertEqual(
          outputs.fallback.filter { $0.hasPrefix("com.apple.factorydata/") }.sorted(),
          expected.map { "com.apple.factorydata/" + $0 }.sorted())
        XCTAssertTrue(outputs.manifest.contains("apple/isp_1921_01XX.dat"))
      }
    }

    func testAmbientLightAbsenceAndCalibrationPublicationHaveSeparateContracts() throws {
      let factory = ["HmCA-local": Data([1, 2, 3]), "BWC2-local": Data([4, 5, 6])]
      XCTAssertEqual(try NativeAmbientLightInputs.files(calibration: nil, factory: factory), [:])
      XCTAssertEqual(
        try NativeAmbientLightInputs.files(calibration: Data([7]), factory: factory),
        ["apple/aop-als-cal.bin": Data([7]), "apple/HmCA-local": Data([1, 2, 3])])
      XCTAssertThrowsError(
        try NativeAmbientLightInputs.files(calibration: Data(), factory: factory))
      XCTAssertThrowsError(
        try NativeAmbientLightInputs.files(
          calibration: Data([7]), factory: ["HmCA/../outside": Data([1])]))
    }

    func testNativeFirmwareRecoveryAndFinalCheckpointAreAcceptedTogether() async throws {
      let fixture = try await Fixture()
      let receipt = try await fixture.prepareVendor()
      XCTAssertTrue(receipt.installerData.keys.contains("asahi/SystemVersion.plist"))
      XCTAssertTrue(receipt.installerData.keys.contains("asahi/BuildManifest.plist"))
      let second = try await fixture.prepareVendor()
      XCTAssertEqual(receipt, second)
      XCTAssertEqual(fixture.imageOpens, 1)
      try await fixture.prepareRecovery()
      try await fixture.completion.prepare(
        journal: fixture.base.journal, authorization: fixture.base.authorization,
        bootstrap: fixture.base.bootstrap)
      let file = try NativeInstallJournalFile(
        url: fixture.base.journal, package: fixture.base.package, owner: geteuid())
      let snapshot = try NativeRecoveryJournalSnapshot.decode(
        file.readJournal(), package: fixture.base.package, evidence: file.readEvidence)
      XCTAssertEqual(snapshot.state, .ready)
      let evidence = try NativeHandoffEvidence(
        snapshot: snapshot, metadata: Data(contentsOf: fixture.base.package.metadataURL))
      XCTAssertEqual(
        evidence.installed.apfsVgid, fixture.base.snapshot.containers[1].volumes[0].group)
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: fixture.system.appendingPathComponent("Aurora Installer.app").path))
    }

    func testSingleBootIsPublishedInRecoveryConfiguration() async throws {
      let fixture = try await Fixture()
      _ = try await fixture.prepareVendor()
      try await fixture.recovery.prepare(
        journal: fixture.base.journal, authorization: fixture.base.authorization,
        bootstrap: fixture.base.bootstrap, bootMode: .singleBoot)
      let url = fixture.system.appendingPathComponent(
        "Aurora/Recovery/InstallData/install-config.json")
      let object = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
      XCTAssertEqual(object["installBootMode"] as? String, "single-boot")
    }

    func testRecoveryReadsBackTheGeneratedInstallIDsInTheCompletedTree() async throws {
      let fixture = try await Fixture(installIDs: true)
      _ = try await fixture.prepareVendor()
      try await fixture.prepareRecovery()
      try await fixture.completion.prepare(
        journal: fixture.base.journal, authorization: fixture.base.authorization,
        bootstrap: fixture.base.bootstrap)
      let file = try NativeInstallJournalFile(
        url: fixture.base.journal, package: fixture.base.package, owner: geteuid())
      let snapshot = try NativeRecoveryJournalSnapshot.decode(
        file.readJournal(), package: fixture.base.package, evidence: file.readEvidence)
      let evidence = try NativeHandoffEvidence(
        snapshot: snapshot, metadata: Data(contentsOf: fixture.base.package.metadataURL))
      // The finishing vector pins its original metadata digest. Supply the
      // same opt-in partition metadata the ESP fixture used.
      let image = try XCTUnwrap(
        NativeOSPartitionPlan.imageIDs(NativeOSPartitionTests.imageIDs, volumeID: "1234ABCD"))
      let document = try evidence.installIDsDocument(for: image)
      let plan = fixture.esp.plan
      let tree = try NativeHandoffFileTree(fixture.esp.esp, protected: false, owner: geteuid())
      func verify(_ ids: Data?) async throws {
        try await NativeRecoveryHandoffPlatform.verifyESP(
          archive: plan.archive,
          espMembers: plan.archive.members.filter { $0.name.hasPrefix("esp/") && !$0.isDirectory },
          layout: Dictionary(uniqueKeysWithValues: plan.entries.map { ($0.member.name, $0.path) }),
          espTree: tree, esp: evidence.installed.populatedPartitions[0], installIDs: ids)
      }
      try await verify(document)
      try await verify(document)
      do {
        try await verify(nil)
        XCTFail("An incomplete tree matched the completion receipt")
      } catch NativeHandoffValidationError.changedContent {}
      var changed = document
      changed[0] ^= 1
      try changed.write(
        to: fixture.esp.esp.appendingPathComponent(NativeInstallIDs.path), options: .atomic)
      do {
        try await verify(document)
        XCTFail("Changed install IDs passed Recovery readback")
      } catch NativeHandoffValidationError.changedContent {}
    }

    func testFATLabelReportedAfterPartitioningStillFinishes() async throws {
      let fixture = try await Fixture()
      fixture.esp.images.espLabel = "EFI - FEDOR"
      _ = try await fixture.prepareVendor()
      try await fixture.prepareRecovery()
      try await fixture.completion.prepare(
        journal: fixture.base.journal, authorization: fixture.base.authorization,
        bootstrap: fixture.base.bootstrap)
      let file = try NativeInstallJournalFile(
        url: fixture.base.journal, package: fixture.base.package, owner: geteuid())
      let snapshot = try NativeRecoveryJournalSnapshot.decode(
        file.readJournal(), package: fixture.base.package, evidence: file.readEvidence)
      XCTAssertEqual(snapshot.state, .ready)
    }

    func testForeignESPLabelStillRefusesFinishing() async throws {
      let fixture = try await Fixture()
      fixture.esp.images.espLabel = "FOREIGN EFI"
      do {
        _ = try await fixture.prepareVendor()
        XCTFail("A foreign ESP label must refuse the installation target")
      } catch let error as NativeHandoffValidationError {
        XCTAssertEqual(error, .changedLayout)
      }
    }

    func testInterruptedVendorPublicationRebuildsExactlyAndAdoptsExistingFiles() async throws {
      let fixture = try await Fixture()
      let expected = try await fixture.prepareVendor()
      try FileManager.default.removeItem(at: fixture.vendorEvidence)
      // Some files were committed before a crash; the rest were not.
      try FileManager.default.removeItem(
        at: fixture.esp.esp.appendingPathComponent("vendorfw/manifest.txt"))
      let restored = try await fixture.prepareVendor()
      XCTAssertEqual(restored, expected)
      XCTAssertEqual(fixture.imageOpens, 2)
      let fallback = fixture.esp.esp.appendingPathComponent("asahi/all_firmware.tar.gz")
      XCTAssertEqual(
        try NativeStubFileStore.hash(Data(contentsOf: fallback)),
        expected.installerData["asahi/all_firmware.tar.gz"]?.sha256)
    }

    func testRecoveryResumesPartialDataAndMissingAppWithoutReplacingSystem() async throws {
      let fixture = try await Fixture()
      _ = try await fixture.prepareVendor()
      try await fixture.prepareRecovery()
      let sentinel = fixture.system.appendingPathComponent("retain")
      try Data("preserve System".utf8).write(to: sentinel)
      let app = fixture.system.appendingPathComponent(
        InstallerProductIdentity.recoveryAppBundleName)
      try FileManager.default.removeItem(at: app)
      let data = fixture.system.appendingPathComponent("Aurora/Recovery/InstallData")
      let candidate = data.deletingLastPathComponent().appendingPathComponent(
        ".native-install-data-" + String(fixture.base.approved.planDigest.dropFirst(7)))
      try FileManager.default.moveItem(at: data, to: candidate)
      try FileManager.default.removeItem(
        at: candidate.appendingPathComponent("AuraPayloads/raw/boot.bin"))
      try await fixture.prepareRecovery()
      XCTAssertEqual(try Data(contentsOf: sentinel), Data("preserve System".utf8))
      XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.path))
      XCTAssertTrue(FileManager.default.fileExists(atPath: app.path))
      try Data("changed".utf8).write(to: data.appendingPathComponent("AuraPayloads/raw/boot.bin"))
      do {
        try await fixture.prepareRecovery()
        XCTFail("Changed Recovery data was adopted")
      } catch {}
    }

    func testFailedImageDetachDoesNotLetOuterCleanupDeleteTheAttachment() async throws {
      let fixture = try await Fixture()
      fixture.rejectDetach = true
      do {
        _ = try await fixture.prepareVendor()
        XCTFail("Detach failure was ignored")
      } catch {}
      let attachment = try XCTUnwrap(fixture.attachment)
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: attachment.appendingPathComponent("recovery/usr/sbin/appleh13camerad").path))
      XCTAssertFalse(
        try FileManager.default.contentsOfDirectory(atPath: fixture.base.directory.path).contains {
          $0.hasPrefix("vendor-firmware-")
        })
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.vendorEvidence.path))
    }

    func testSkippedSpeakerTuningRecordsWarningInReceiptAndInstallerLog() async throws {
      let okFixture = try await Fixture()
      let okLog = InstallerLogBuffer(capacity: 64)
      let okReceipt = try await InstallerLog.logging(into: okLog) {
        try await okFixture.prepareVendor()
      }
      XCTAssertNil(okReceipt.audioTuningWarning)
      XCTAssertTrue(
        okLog.snapshot().contains {
          $0.level == .progress && $0.message.contains("Speaker tuning collected:")
        })

      let skippedFixture = try await Fixture()
      var skippedVendor = skippedFixture.vendor
      skippedVendor.audioTuning = { _, _ in
        throw NativeAudioTuningInputs.SkipFailure.noAudioNode
      }
      let skipLog = InstallerLogBuffer(capacity: 64)
      let skippedReceipt = try await InstallerLog.logging(into: skipLog) {
        try await skippedVendor.prepare(
          journal: skippedFixture.base.journal, authorization: skippedFixture.base.authorization,
          bootstrap: skippedFixture.base.bootstrap)
      }
      let warning = try XCTUnwrap(skippedReceipt.audioTuningWarning)
      XCTAssertTrue(warning.contains("no audio acoustic-id"))
      XCTAssertTrue(warning.contains("aurora-speaker-upgrade"))
      XCTAssertTrue(warning.contains("/lib/firmware/vendor/apple/audio-tuning/"))
      XCTAssertTrue(
        skipLog.snapshot().contains {
          $0.level == .error && $0.message.contains("Speaker tuning not collected:")
        })
      // Resuming reads the persisted receipt with the same warning intact.
      let resumed = try await skippedVendor.prepare(
        journal: skippedFixture.base.journal, authorization: skippedFixture.base.authorization,
        bootstrap: skippedFixture.base.bootstrap)
      XCTAssertEqual(resumed, skippedReceipt)
    }
  }
#endif
