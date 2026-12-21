#if os(macOS)
  import AuroraFirmware
  import Darwin
  import Foundation
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  private struct PayloadFixtureSource: FirmwareRangeReading {
    let bytes: Data
    var sizeBytes: Int { bytes.count }
    func read(offset: Int, count: Int) async throws -> Data {
      guard offset >= 0, count > 0, offset <= bytes.count - count else {
        throw NativePayloadPreflightError.invalidPayload
      }
      return bytes.subdata(in: offset..<(offset + count))
    }
  }

  final class NativePayloadPreflightTests: XCTestCase, @unchecked Sendable {
    private struct Fixture: Decodable {
      struct Vector: Decodable {
        let name: String
        let metadata: String
        let archive: String
        let accepted: Bool
      }
      let archives: [String: Data]
      let vectors: [Vector]
    }

    private func fixture() throws -> Fixture {
      let url = try XCTUnwrap(
        Bundle.module.url(
          forResource: "native-payload-vectors", withExtension: "json", subdirectory: "Fixtures"))
      return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    func testAllDistributionLayoutsMatchTheLockedBackendReference() async throws {
      let fixture = try fixture()
      XCTAssertEqual(fixture.vectors.count, 38)
      for vector in fixture.vectors {
        let archive = try await IPSWArchive.open(
          PayloadFixtureSource(
            bytes: try XCTUnwrap(fixture.archives[vector.archive])))
        var accepted = false
        do {
          try await NativePayloadPreflight.validate(
            metadata: Data(vector.metadata.utf8), payloadName: "payload.zip", archive: archive)
          accepted = true
        } catch {}
        XCTAssertEqual(accepted, vector.accepted, vector.name)
      }
    }

    func testOmarchyReusesOnlyTheBoundAlarmBtrfsContract() async throws {
      let fixture = try fixture()
      let vector = try XCTUnwrap(fixture.vectors.first { $0.name == "alarm-btrfs-v1-kde" })
      var document = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(vector.metadata.utf8)) as? [String: Any])
      var templates = try XCTUnwrap(document["os_list"] as? [[String: Any]])
      templates[0]["installation_profile"] = "omarchy-hyprland"
      document["os_list"] = templates
      let archive = try await IPSWArchive.open(
        PayloadFixtureSource(bytes: try XCTUnwrap(fixture.archives[vector.archive])))
      let optedIn = ProcessInfo.processInfo.environment["AURORA_ENABLE_OMARCHY"] != "0"
      do {
        try await NativePayloadPreflight.validate(
          metadata: JSONSerialization.data(withJSONObject: document), payloadName: "payload.zip",
          archive: archive)
        XCTAssertTrue(optedIn, "Default builds must reject Omarchy")
      } catch NativePayloadPreflightError.invalidMetadata {
        XCTAssertFalse(optedIn, "Opt-in builds must admit the Omarchy ALARM layout")
      }
      templates[0]["installation_profile"] = "omarchy-kde"
      document["os_list"] = templates
      do {
        try await NativePayloadPreflight.validate(
          metadata: JSONSerialization.data(withJSONObject: document), payloadName: "payload.zip",
          archive: archive)
        XCTFail("An unsupported Omarchy desktop must be refused")
      } catch NativePayloadPreflightError.invalidMetadata {}
    }

    func testDebianHasItsOwnBtrfsLayoutContract() async throws {
      let fixture = try fixture()
      let vector = try XCTUnwrap(fixture.vectors.first { $0.name == "alarm-btrfs-v1-kde" })
      let document = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(vector.metadata.utf8)) as? [String: Any])
      let archive = try await IPSWArchive.open(
        PayloadFixtureSource(bytes: try XCTUnwrap(fixture.archives[vector.archive])))
      func validate(layout: String, profile: String) async throws {
        var document = document
        var templates = try XCTUnwrap(document["os_list"] as? [[String: Any]])
        templates[0]["layout_kind"] = layout
        templates[0]["installation_profile"] = profile
        document["os_list"] = templates
        try await NativePayloadPreflight.validate(
          metadata: JSONSerialization.data(withJSONObject: document), payloadName: "payload.zip",
          archive: archive)
      }
      for desktop in ["kde", "gnome", "minimal"] {
        try await validate(layout: "debian-btrfs-v1", profile: "debian-" + desktop)
      }
      for desktop in ["gnome", "minimal"] {
        try await validate(layout: "ubuntu-btrfs-v1", profile: "ubuntu-" + desktop)
      }
      for (layout, profile) in [
        ("debian-btrfs-v1", "debian-hyprland"), ("debian-btrfs-v1", "arch-kde"),
        ("alarm-btrfs-v1", "debian-kde"), ("debian-ext4-v1", "debian-kde"),
        ("ubuntu-btrfs-v1", "ubuntu-kde"), ("ubuntu-btrfs-v1", "ubuntu-hyprland"),
        ("ubuntu-btrfs-v1", "debian-gnome"), ("debian-btrfs-v1", "ubuntu-gnome"),
      ] {
        do {
          try await validate(layout: layout, profile: profile)
          XCTFail("\(profile) on \(layout) must be refused")
        } catch NativePayloadPreflightError.invalidMetadata {}
      }
    }

    func testNixOSRefusesAnEFILoaderTiedToTheSourcePartitionNumber() async throws {
      let fixture = try fixture()
      let vector = try XCTUnwrap(
        fixture.vectors.first { $0.name == "nixos-btrfs-v1-kde" })
      let oldArchive = try await IPSWArchive.open(
        PayloadFixtureSource(bytes: try XCTUnwrap(fixture.archives["btrfs"])))
      do {
        try await NativePayloadPreflight.validate(
          metadata: Data(vector.metadata.utf8), payloadName: "payload.zip",
          archive: oldArchive)
        XCTFail("Position-dependent GRUB loader admitted")
      } catch NativePayloadPreflightError.invalidPayload {}
    }

    func testNixOSGRUBMustSearchForItsExactBootFilesystemUUID() {
      var header = Data(repeating: 0, count: 0x478)
      header.replaceSubrange(
        0x468..<0x478,
        with: Data([
          0x41, 0xdc, 0x57, 0xcf, 0x2d, 0x07, 0x50, 0xf9,
          0xba, 0x96, 0x7c, 0x95, 0xcd, 0xe8, 0x5a, 0xda,
        ]))
      let portable = Data(
        "MZsearch.fs_uuid 41dc57cf-2d07-50f9-ba96-7c95cde85ada root\nset prefix=($root)/grub\n"
          .utf8)
      XCTAssertTrue(NativePayloadPreflight.portableGRUB(bootHeader: header, efi: portable))
      XCTAssertFalse(
        NativePayloadPreflight.portableGRUB(
          bootHeader: header, efi: Data("MZ(,gpt2)/grub".utf8)))
      XCTAssertFalse(
        NativePayloadPreflight.portableGRUB(
          bootHeader: header,
          efi: Data(
            "MZsearch.fs_uuid 00000000-0000-0000-0000-000000000001 root\nset prefix=($root)/grub\n"
              .utf8)))
      header.replaceSubrange(0x468..<0x478, with: Data(repeating: 0, count: 16))
      XCTAssertFalse(NativePayloadPreflight.portableGRUB(bootHeader: header, efi: portable))
    }

    /// Current Aurora NixOS images: GRUB has no built-in prefix and reads the
    /// hardened grub.cfg beside it, which finds Boot by UUID on its own disk.
    func testNixOSGRUBMayFindItsBootFilesystemThroughTheConfigBesideIt() {
      var header = Data(repeating: 0, count: 0x478)
      header.replaceSubrange(
        0x468..<0x478,
        with: Data([
          0x41, 0xdc, 0x57, 0xcf, 0x2d, 0x07, 0x50, 0xf9,
          0xba, 0x96, 0x7c, 0x95, 0xcd, 0xe8, 0x5a, 0xda,
        ]))
      let uuid = "41dc57cf-2d07-50f9-ba96-7c95cde85ada"
      func config(_ uuid: String, prefix: Bool = true) -> Data {
        Data(
          """
          if [ -n "$aurora_boot" ]; then
            search --no-floppy --fs-uuid --set=root --hint="$aurora_boot" \(uuid)
          \(prefix ? "  set prefix=($root)/grub\n" : "")  configfile ($root)/grub/grub.cfg
          fi
          """.utf8)
      }
      let grub = Data("MZ grub_search_fs_uuid partmap/gpt.c GPT entry %d".utf8)
      XCTAssertTrue(
        NativePayloadPreflight.portableGRUB(bootHeader: header, efi: grub, config: config(uuid)))
      let marker = """
        if test -f "($aurora_disk,gpt$aurora_number)/grub/aurora-boot-\(uuid)"; then
          set aurora_boot="$aurora_disk,gpt$aurora_number"
        fi
        if [ -n "$aurora_boot" ]; then
          set root="$aurora_boot"
          export aurora_boot
          set prefix=($root)/grub
          configfile ($root)/grub/grub.cfg
        fi
        """
      XCTAssertTrue(
        NativePayloadPreflight.portableGRUB(
          bootHeader: header, efi: grub, config: Data(marker.utf8)))
      for invalid in [
        marker.replacingOccurrences(of: uuid, with: "00000000-0000-0000-0000-000000000001"),
        marker.replacingOccurrences(of: "$aurora_number", with: "2"),
        marker.replacingOccurrences(of: "set root=", with: "# set root="),
        marker.replacingOccurrences(of: "export aurora_boot", with: ""),
      ] {
        XCTAssertFalse(
          NativePayloadPreflight.portableGRUB(
            bootHeader: header, efi: grub, config: Data(invalid.utf8)))
      }
      // The staged-marker stub (aurora-platform#123) names the marker through
      // aurora_marker, which an installed system's ID file may replace.
      let staged = """
        set aurora_boot=
        set aurora_marker=/grub/aurora-boot-\(uuid)
        set aurora_env="($aurora_esp)/aurora/grub-\(uuid).env"
        if [ -n "$aurora_esp" ]; then
          if test -f "$aurora_env"; then
            set aurora_install_boot=
            load_env --file="$aurora_env" aurora_install_boot
            set aurora_marker=/grub/aurora-boot-$aurora_install_boot
          fi
        fi
        if [ -n "$aurora_disk" ]; then
          for aurora_number in 1 2 3 4; do
            if test -f "($aurora_disk,gpt$aurora_number)$aurora_marker"; then
              if [ -n "$aurora_boot" ]; then
                set aurora_boot=
                break
              fi
              set aurora_boot="$aurora_disk,gpt$aurora_number"
            fi
          done
        fi
        if [ -n "$aurora_boot" ]; then
          set root="$aurora_boot"
          export aurora_boot
          set prefix=($root)/grub
          export prefix
          configfile ($root)/grub/grub.cfg
        fi
        """
      XCTAssertTrue(
        NativePayloadPreflight.portableGRUB(
          bootHeader: header, efi: grub, config: Data(staged.utf8)))
      for invalid in [
        staged.replacingOccurrences(
          of: "set aurora_marker=/grub/aurora-boot-\(uuid)",
          with: "set aurora_marker=/grub/aurora-boot-00000000-0000-0000-0000-000000000001"),
        staged.replacingOccurrences(
          of: "set aurora_marker=/grub/aurora-boot-\(uuid)\n", with: ""),
        staged.replacingOccurrences(
          of: "gpt$aurora_number)$aurora_marker", with: "gpt2)$aurora_marker"),
        staged.replacingOccurrences(of: "export aurora_boot", with: ""),
      ] {
        XCTAssertFalse(
          NativePayloadPreflight.portableGRUB(
            bootHeader: header, efi: grub, config: Data(invalid.utf8)))
      }
      // No config, another filesystem's UUID, or no prefix from the search.
      XCTAssertFalse(NativePayloadPreflight.portableGRUB(bootHeader: header, efi: grub))
      XCTAssertFalse(
        NativePayloadPreflight.portableGRUB(
          bootHeader: header, efi: grub,
          config: config("00000000-0000-0000-0000-000000000001")))
      XCTAssertFalse(
        NativePayloadPreflight.portableGRUB(
          bootHeader: header, efi: grub, config: config(uuid, prefix: false)))
      // A built-in slot prefix, or another built-in search, wins over the config.
      for efi in ["MZ(,gpt2)/grub", "MZ(hd0,gpt2)/grub", "MZsearch.fs_uuid 0000 root\n"] {
        XCTAssertFalse(
          NativePayloadPreflight.portableGRUB(
            bootHeader: header, efi: Data(efi.utf8), config: config(uuid)), efi)
      }
    }

    func testBooleanPartitionFieldsCannotBeStringsOrNumbers() async throws {
      let fixture = try fixture()
      let vector = try XCTUnwrap(fixture.vectors.first)
      let archive = try await IPSWArchive.open(
        PayloadFixtureSource(
          bytes: try XCTUnwrap(fixture.archives[vector.archive])))
      for value in [1 as Any, "true", NSNull()] {
        var document = try XCTUnwrap(
          JSONSerialization.jsonObject(with: Data(vector.metadata.utf8)) as? [String: Any])
        var templates = document["os_list"] as! [[String: Any]]
        var partitions = templates[0]["partitions"] as! [[String: Any]]
        partitions[2]["expand"] = value
        templates[0]["partitions"] = partitions
        document["os_list"] = templates
        do {
          try await NativePayloadPreflight.validate(
            metadata: JSONSerialization.data(withJSONObject: document),
            payloadName: "payload.zip", archive: archive)
          XCTFail("Non-Boolean partition flag admitted")
        } catch NativePayloadPreflightError.invalidPartitions {}
      }
    }

    func testBootObjectMayNameAuraOrTheLegacyM1n1Stage1() async throws {
      let fixture = try fixture()
      let vector = try XCTUnwrap(fixture.vectors.first { $0.accepted })
      let archive = try await IPSWArchive.open(
        PayloadFixtureSource(
          bytes: try XCTUnwrap(fixture.archives[vector.archive])))
      for (name, accepted) in [
        ("aura.bin", true), ("m1n1.bin", true), ("boot.bin", false), ("", false),
      ] {
        var document = try XCTUnwrap(
          JSONSerialization.jsonObject(with: Data(vector.metadata.utf8)) as? [String: Any])
        var templates = document["os_list"] as! [[String: Any]]
        templates[0]["boot_object"] = name
        document["os_list"] = templates
        do {
          try await NativePayloadPreflight.validate(
            metadata: JSONSerialization.data(withJSONObject: document),
            payloadName: "payload.zip", archive: archive)
          XCTAssertTrue(accepted, "boot_object \(name) admitted")
        } catch NativePayloadPreflightError.invalidMetadata {
          XCTAssertFalse(accepted, "boot_object \(name) refused")
        }
      }
    }

    func testMetadataBoundsAndTopLevelShapeFailClosed() async throws {
      let fixture = try fixture()
      let archive = try await IPSWArchive.open(
        PayloadFixtureSource(
          bytes: try XCTUnwrap(fixture.archives["btrfs"])))
      for metadata in [
        Data(), Data(repeating: 32, count: 65_537), Data("[]".utf8),
        Data("{\"os_list\":[]}".utf8),
      ] {
        do {
          try await NativePayloadPreflight.validate(
            metadata: metadata, payloadName: "payload.zip", archive: archive)
          XCTFail("Invalid metadata admitted")
        } catch {}
      }
    }
  }
#endif
