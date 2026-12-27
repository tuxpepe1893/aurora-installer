#if os(macOS)
  import Darwin
  import Foundation
  import XCTest
  @testable import AuroraAppleInstallerTrustCore

  final class AuroraRemovalDiskOperatorTests: XCTestCase {
    typealias F = RemovalFixtures

    func testNativePlistParserMatchesTheModelAndUsesFixedCommands() throws {
      for model in [F.converged(), F.alarm(), F.fedora(), F.freeSpaceOnly(), F.windows()] {
        let disk = FakeDiskutil(model).makeOperator()
        XCTAssertEqual(try disk.snapshot(), model)
      }
    }

    func testOlderInstallIsPlannedEndToEndFromDiskutilAndFilesReadInPlace() throws {
      let model = F.alarm()
      let fake = FakeDiskutil(model)
      let esp = try temporaryDirectory()
      let stub = try temporaryDirectory()
      defer {
        try? FileManager.default.removeItem(at: esp)
        try? FileManager.default.removeItem(at: stub)
      }
      try write(F.files(for: F.alarmInstall, in: model), esp: esp, stub: stub)
      fake.mountPoints = ["disk0s4": esp.path, "disk4s2": stub.path]
      let plan = try AuroraRemovalPlan(disks: fake.makeOperator())
      XCTAssertEqual(plan.installation?.name, "Asahi Alarm Minimal")
      XCTAssertEqual(plan.reclaimBytes, 32_800_505_856)
      XCTAssertTrue(
        fake.log.allSatisfy {
          $0[0] == "info" || $0[0] == "list"
            || ($0[0] == "apfs" && ["list", "listVolumeGroups"].contains($0[1]))
        }, "\(fake.log)")
    }

    func testUnmountedStubIsMountedReadOnlyPrivatelyAndUnmountedAgain() throws {
      let model = F.alarm()
      let fake = FakeDiskutil(model)
      let files = F.files(for: F.alarmInstall, in: model)
      fake.espFiles = files
      fake.onMount = { _, path in try self.write(files, esp: nil, stub: URL(fileURLWithPath: path))
      }
      let plan = try AuroraRemovalPlan(disks: fake.makeOperator())
      XCTAssertEqual(plan.members.count, 3)
      let mounts = fake.log.filter { $0.first == "mount" }
      XCTAssertEqual(
        mounts.map { Array($0.prefix(3)) }, [["mount", "readOnly", "nobrowse"]])
      XCTAssertEqual(mounts.map(\.last), ["disk4s2"])
      XCTAssertEqual(fake.log.filter { $0.first == "unmount" }, [["unmount", "disk4s2"]])
      for path in fake.createdMountPoints {
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
      }
    }

    /// A dirty FAT made removal refuse (DiskArbitration won't mount it) or hang
    /// (FSKit mounted it but never finished unmounting it) on the M2 Max,
    /// macOS 26.6.2. The EFI partition is now read from its raw device.
    func testUnmountedEFIPartitionIsReadFromItsRawDeviceAndNeverMounted() throws {
      let model = F.alarm()
      let fake = FakeDiskutil(model)
      let files = F.files(for: F.alarmInstall, in: model)
      fake.espFiles = files
      fake.dirtyESP = true
      fake.refuseDiskutilMount = ["disk0s4"]
      fake.onMount = { _, path in try self.write(files, esp: nil, stub: URL(fileURLWithPath: path))
      }
      let esp = try XCTUnwrap(model.partitions.first { $0.identifier == "disk0s4" })
      let plan = try AuroraRemovalPlan(disks: fake.makeOperator())
      XCTAssertEqual(plan.installation?.name, "Asahi Alarm Minimal")
      XCTAssertEqual(
        fake.log.filter { $0.first == "openFAT" }, [["openFAT", "disk0s4", "4096", "\(esp.size)"]])
      XCTAssertFalse(
        fake.log.contains { ["mount", "unmount"].contains($0.first) && $0.last == "disk0s4" },
        "\(fake.log)")
      let opened = try XCTUnwrap(fake.log.firstIndex { $0.first == "openFAT" })
      XCTAssertEqual(fake.log[opened - 1], ["info", "-plist", "disk0s4"], "checked before")
      XCTAssertEqual(fake.log[opened + 1], ["info", "-plist", "disk0s4"], "and after it is read")
    }

    func testUnreadableEFIPartitionOrStubRefusesWithoutMountingTheEFIPartition() throws {
      let model = F.alarm()
      let files = F.files(for: F.alarmInstall, in: model)
      func attempt(_ configure: (FakeDiskutil) -> Void) -> (FakeDiskutil, String) {
        let fake = FakeDiskutil(model)
        fake.espFiles = files
        fake.onMount = { _, path in
          try self.write(files, esp: nil, stub: URL(fileURLWithPath: path))
        }
        configure(fake)
        var message = ""
        XCTAssertThrowsError(try AuroraRemovalPlan(disks: fake.makeOperator())) { error in
          message = (error as? RemovalFailure)?.message ?? ""
        }
        XCTAssertFalse(fake.log.contains { $0.first == "mount" && $0.last == "disk0s4" })
        return (fake, message)
      }
      let (_, stubMessage) = attempt { $0.refuseDiskutilMount = ["disk4s2"] }
      XCTAssertTrue(stubMessage.contains("disk4s2 couldn’t be mounted read-only"), stubMessage)
      let (unreadable, unreadableMessage) = attempt { $0.espFiles = nil }
      XCTAssertTrue(
        unreadableMessage.contains("disk0s4 couldn’t be read without mounting it"),
        unreadableMessage)
      XCTAssertFalse(unreadable.log.contains { $0.first == "mount" }, "stopped before the stub")
      let (_, corruptMessage) = attempt { $0.corruptESP = true }
      XCTAssertTrue(
        corruptMessage.contains("m1n1/boot.bin couldn’t be read safely"), corruptMessage)
    }

    func testWritableMountOrFailedUnmountRefuses() throws {
      let model = F.alarm()
      for failure in ["writable", "unmount"] {
        let fake = FakeDiskutil(model)
        let files = F.files(for: F.alarmInstall, in: model)
        fake.espFiles = files
        fake.onMount = { _, path in
          try self.write(files, esp: nil, stub: URL(fileURLWithPath: path))
        }
        if failure == "writable" { fake.mountWritable = true } else { fake.failUnmount = true }
        XCTAssertThrowsError(try AuroraRemovalPlan(disks: fake.makeOperator())) { error in
          let message = (error as? RemovalFailure)?.message ?? ""
          XCTAssertTrue(message.contains("couldn’t check its files: disk4s2"), message)
        }
        XCTAssertEqual(fake.log.filter { $0.first == "unmount" }.count, 1)
      }
    }

    func testEvidenceIsReadOnlyFromTheReviewedDevice() throws {
      let model = F.alarm()
      let fake = FakeDiskutil(model)
      fake.espFiles = F.files(for: F.alarmInstall, in: model)
      let disk = fake.makeOperator()
      guard case .installation(let found, _, _) = try RemovalLayout.recognize(model) else {
        return XCTFail("installation expected")
      }
      let esp = found.esp
      let clone = RemovalInstallation(
        name: found.name, stub: found.stub, system: found.system,
        esp: RemovalPartition(
          identifier: esp.identifier, uuid: F.id(99), type: esp.type, offset: esp.offset,
          size: esp.size, name: esp.name), linux: found.linux)
      XCTAssertThrowsError(try disk.evidence(for: clone, disk: "disk0")) { error in
        XCTAssertEqual(
          (error as? RemovalFailure)?.message, "disk0s4 isn’t the volume that was reviewed.")
      }
      let otherStore = RemovalInstallation(
        name: found.name, stub: found.linux[0], system: found.system, esp: found.esp,
        linux: [])
      fake.onMount = { _, _ in }
      XCTAssertThrowsError(try disk.evidence(for: otherStore, disk: "disk0")) { error in
        XCTAssertEqual(
          (error as? RemovalFailure)?.message, "disk4s2 isn’t the volume that was reviewed.")
      }
      XCTAssertThrowsError(try disk.evidence(for: found, disk: "disk7"))
    }

    func testStartupIsReadFromBlessAndNVRAM() throws {
      let model = F.alarm()
      let fake = FakeDiskutil(model)
      let disk = fake.makeOperator()
      let macOS = F.bootVolume(store: model.macOSStoreUUID, group: F.macGroup)
      let stub = F.bootVolume(store: F.alarmInstall.stub, group: F.alarmInstall.group)
      XCTAssertEqual(try disk.startup(model), .macOS)
      fake.nvram = "auto-boot\ttrue\nboot-volume\t\(macOS)\nalt-boot-volume\t\(stub)\n"
      XCTAssertEqual(try disk.startup(model), .nextStartupOverride)
      fake.nvram =
        "boot-volume\t\(macOS)\nalt-boot-volume\tEF57347C-0000-AA11-AA11-00306543ECAC:X\n"
      XCTAssertEqual(try disk.startup(model), .nextStartupOverride)
      fake.nvram = "boot-volume\t\(macOS)\nalt-boot-volume\t\(macOS)\nalt-boot-volume\t\(macOS)\n"
      XCTAssertEqual(try disk.startup(model), .nextStartupOverride, "listed twice")
      fake.nvram = "boot-volume\t\(stub)\nalt-boot-volume\t\(macOS)\n"
      XCTAssertEqual(
        try disk.startup(model), .nextStartupOverride,
        "a one-time macOS choice doesn’t hide a startup disk that is about to be deleted")
      fake.nvram = "boot-volume\t\(macOS)\nalt-boot-volume\t\(macOS)\n"
      XCTAssertEqual(try disk.startup(model), .macOS, "both choices name the running macOS")
      fake.nvram = "boot-volume\t\(F.bootVolume(store: model.macOSStoreUUID, group: F.id(1)))\n"
      XCTAssertEqual(try disk.startup(model), .unknown, "another macOS in the same container")
      fake.nvram = "boot-volume\tgarbage\n"
      XCTAssertEqual(try disk.startup(model), .unknown)
      fake.nvram = "auto-boot\ttrue\n"
      XCTAssertEqual(try disk.startup(model), .macOS)
      fake.bless = "/dev/disk4s2\n"
      XCTAssertEqual(try disk.startup(model), .other("Asahi Alarm Minimal"))
      fake.bless = nil
      XCTAssertEqual(try disk.startup(model), .unknown)
      fake.bless = "garbage"
      XCTAssertEqual(try disk.startup(model), .unknown)
      fake.bless = "/dev/disk3s1\n"
      fake.rootGroup = nil
      XCTAssertEqual(try disk.startup(model), .unknown)
      fake.rootGroup = F.id(1)
      XCTAssertEqual(try disk.startup(model), .unknown, "the startup volume isn’t the running one")
    }

    func testBootTargetReadsThePartitionGUIDAsNVRAMStoresIt() {
      // boot-volume on the M1 Pro lab Mac (macOS 27.0, 2026-09-28): disk0s2 is
      // 1EDFBFBF-3123-4142-BF27-A7215B874733, its macOS group 3EE75828-….
      XCTAssertEqual(
        RemovalBootTarget(
          nvram:
            "EF57347C-0000-AA11-AA11-00306543ECAC:BFBFDF1E-2331-4241-BF27-A7215B874733:3EE75828-1F54-4365-9BA7-E7217E81D869"
        ),
        RemovalBootTarget(
          store: "1EDFBFBF-3123-4142-BF27-A7215B874733",
          group: "3EE75828-1F54-4365-9BA7-E7217E81D869"))
      for value in [
        "", "EF57347C-0000-AA11-AA11-00306543ECAC:X",
        "EF57347C-0000-AA11-AA11-00306543ECAC:BFBFDF1E-2331-4241-BF27-A7215B874733",
        "C12A7328-F81F-11D2-BA4B-00A0C93EC93B:BFBFDF1E-2331-4241-BF27-A7215B874733:3EE75828-1F54-4365-9BA7-E7217E81D869",
        "EF57347C-0000-AA11-AA11-00306543ECAC:BFBFDF1E-2331-4241-BF27-A7215B874733:3EE75828-1F54-4365-9BA7-E7217E81D869:x",
      ] {
        XCTAssertNil(RemovalBootTarget(nvram: value), value)
      }
    }

    func testStartupIsSetOnTheRunningMacOSWithTheOwnerPasswordOnStdin() throws {
      let model = F.alarm()
      let fake = FakeDiskutil(model)
      let disk = fake.makeOperator()
      let owner = try MachineOwnerAuthorization(
        username: "test-admin", password: Data("test-password".utf8))
      try disk.setMacOSStartup(model, nextOnly: false, authorization: owner)
      try disk.setMacOSStartup(model, nextOnly: true, authorization: owner)
      XCTAssertEqual(
        fake.blessed.map(\.arguments),
        [
          ["--mount", "/", "--setBoot", "--user", "test-admin", "--stdinpass"],
          ["--mount", "/", "--setBoot", "--nextonly", "--user", "test-admin", "--stdinpass"],
        ])
      XCTAssertEqual(
        fake.blessed.map(\.input), Array(repeating: Data("test-password\n".utf8), count: 2))
      fake.blessRefusal = "Failed to authenticate owner"
      XCTAssertThrowsError(try disk.setMacOSStartup(model, nextOnly: false, authorization: owner)) {
        XCTAssertEqual(($0 as? RemovalStartupRefusal)?.reason, "Failed to authenticate owner")
      }
      XCTAssertTrue(fake.log.allSatisfy { !$0.contains("--setBoot") })
    }

    func testStartupIsNeverSetWhenTheRunningSystemIsntThisMacOS() throws {
      let model = F.alarm()
      let fake = FakeDiskutil(model)
      let owner = try MachineOwnerAuthorization(
        username: "test-admin", password: Data("test-password".utf8))
      fake.override["info -plist /"] = [
        "APFSPhysicalStores": [["APFSPhysicalStore": "disk0s3"]]
      ]
      XCTAssertThrowsError(
        try fake.makeOperator().setMacOSStartup(model, nextOnly: false, authorization: owner)
      ) {
        XCTAssertEqual(
          ($0 as? RemovalFailure)?.message,
          "The macOS you’re running isn’t the one that gets the space back.")
      }
      XCTAssertTrue(fake.blessed.isEmpty)
    }

    func testDiskToolsReturnOutputQuoteTheirErrorAndAreStoppedWhenTheyHang() throws {
      let run: (String, [String], Int?) throws -> Data = {
        try MacRemovalDiskOperator.systemRun($0, $1, timeout: $2)
      }
      XCTAssertEqual(try run("/bin/sh", ["-c", "printf ok; printf noise >&2"], 5), Data("ok".utf8))
      XCTAssertThrowsError(try run("/bin/sh", ["-c", "echo first >&2; echo busy >&2; exit 3"], 5)) {
        XCTAssertEqual(
          ($0 as? RemovalFailure)?.message,
          "macOS could not complete the disk operation (code 3): busy")
      }
      let started = Date()
      XCTAssertThrowsError(try run("/bin/sleep", ["30"], 1)) {
        XCTAssertEqual(
          ($0 as? RemovalFailure)?.message,
          "macOS didn’t finish the disk operation within 1 seconds.")
      }
      XCTAssertLessThan(Date().timeIntervalSince(started), 10)
      XCTAssertEqual(try run("/bin/sh", ["-c", "sleep 1; printf done"], nil), Data("done".utf8))
    }

    func testSystemRunStreamsLinesSplitOnNewlineAndCarriageReturnAndFlushesEOF() throws {
      let recorder = StreamedLineRecorder()
      let script =
        "printf '  first line  \\n\\n[ - 0%%..10%% ]\\r[ + 0%%..10%%..20%% ]\\r\\npartial'; printf ' tail'"
      let output = try MacRemovalDiskOperator.systemRun(
        "/bin/sh", ["-c", script], timeout: 5,
        onOutputLine: { recorder.append($0) })
      XCTAssertEqual(
        recorder.lines,
        ["first line", "[ - 0%..10% ]", "[ + 0%..10%..20% ]", "partial tail"])
      XCTAssertTrue(String(decoding: output, as: UTF8.self).contains("partial tail"))
    }

    func testOnlyReadsAndTheStubMountMayTimeOut() {
      let queries = [
        ["info", "-plist", "disk0s4"], ["list", "-plist", "internal", "physical"],
        ["apfs", "list", "-plist"], ["apfs", "listVolumeGroups", "-plist"],
        ["apfs", "resizeContainer", "disk0s2", "limits", "-plist"],
        ["mount", "readOnly", "nobrowse", "-mountPoint", "/private/x", "disk4s2"],
        ["unmount", "disk4s2"],
      ]
      let changes = [
        ["apfs", "deleteContainer", "disk0s3"], ["eraseVolume", "free", "none", "disk0s4"],
        ["apfs", "resizeContainer", "disk0s2", "0"],
      ]
      for argv in queries { XCTAssertTrue(MacRemovalDiskOperator.isQuery(argv), "\(argv)") }
      for argv in changes { XCTAssertFalse(MacRemovalDiskOperator.isQuery(argv), "\(argv)") }
    }

    func testBlessRunnerQuotesItsLastLineWithoutThePassword() throws {
      XCTAssertNoThrow(
        try MacRemovalDiskOperator.runBless(
          ["-c", "read line; [ \"$line\" = secret ]"], input: Data("secret\n".utf8),
          secret: Data("secret".utf8), executable: "/bin/sh"))
      XCTAssertThrowsError(
        try MacRemovalDiskOperator.runBless(
          ["-c", "read line; echo start; echo \"Failed for $line\" >&2; echo; exit 3"],
          input: Data("secret\n".utf8), secret: Data("secret".utf8), executable: "/bin/sh")
      ) { error in
        let reason = (error as? RemovalStartupRefusal)?.reason ?? ""
        XCTAssertTrue(reason.hasPrefix("Failed for"), reason)
        XCTAssertFalse(reason.contains("secret"), reason)
      }
      XCTAssertThrowsError(
        try MacRemovalDiskOperator.runBless(
          ["-c", "exit 4"], input: Data("secret\n".utf8), secret: Data("secret".utf8),
          executable: "/bin/sh")
      ) { error in
        XCTAssertEqual((error as? RemovalStartupRefusal)?.reason, "bless stopped with code 4")
      }
    }

    func testReusedPartitionNameOrChangedExtentStopsBeforeMutation() throws {
      let model = F.alarm()
      let esp = model.partitions[3]
      for change: [String: Any] in [
        ["DeviceIdentifier": "disk0s9"], ["ParentWholeDisk": "disk1"],
        ["Content": "Apple_APFS_Recovery"], ["DiskUUID": F.id(98)],
        ["PartitionMapPartitionOffset": model.partitions[2].offset],
        ["Size": esp.size - 4096],
      ] {
        let fake = FakeDiskutil(model)
        fake.override["info -plist disk0s4"] = change
        let disk = fake.makeOperator()
        XCTAssertThrowsError(try disk.snapshot())
        XCTAssertThrowsError(try disk.erasePartition(esp, disk: model.disk))
        XCTAssertFalse(fake.log.contains { $0.first == "eraseVolume" })
      }
    }

    func testCancellationDuringIdentityLookupStopsBeforeMutation() async throws {
      let task = Task {
        let model = F.alarm()
        let fake = FakeDiskutil(model)
        var disk = fake.makeOperator()
        let command = disk.commands
        disk.commands = { arguments in
          let result = try command(arguments)
          if arguments.first == "info" { withUnsafeCurrentTask { $0?.cancel() } }
          return result
        }
        do {
          try disk.erasePartition(model.partitions[3], disk: model.disk)
          XCTFail("Cancelled removal continued")
        } catch is CancellationError {}
        XCTAssertEqual(fake.log, [["info", "-plist", "disk0s4"]])
      }
      try await task.value
    }

    func testMutationsUseTheValidatedBSDIdentifierOnlyAfterProvingIdentity() throws {
      let model = F.alarm()
      let fake = FakeDiskutil(model)
      let disk = fake.makeOperator()
      try disk.deleteContainer(model.partitions[2], disk: "disk0")
      try disk.erasePartition(model.partitions[3], disk: "disk0")
      try disk.growContainer(model.partitions[1], disk: "disk0")
      XCTAssertEqual(
        fake.log.filter { $0.first != "info" },
        [
          ["apfs", "deleteContainer", "disk0s3"], ["eraseVolume", "free", "none", "disk0s4"],
          ["apfs", "resizeContainer", "disk0s2", "0"],
        ])
      fake.log = []
      fake.override["info -plist disk0s4"] = ["DiskUUID": F.id(98)]
      XCTAssertThrowsError(try disk.erasePartition(model.partitions[3], disk: "disk0"))
      XCTAssertThrowsError(try disk.deleteContainer(model.partitions[2], disk: "disk9"))
      XCTAssertEqual(fake.log.filter { $0.first != "info" }, [])
    }

    func testUnmountNamesTheBusyVolumeAndMountsTheOthersAgain() throws {
      let model = F.converged()
      let fake = FakeDiskutil(model)
      let stub = try XCTUnwrap(model.partitions.first { $0.uuid == F.convergedInstall.stub })
      let volumes = try XCTUnwrap(model.containers.first { $0.storeUUID == stub.uuid }).volumes
      for volume in volumes { fake.mountPoints[volume.identifier] = "/Volumes/\(volume.name)" }
      let busy = try XCTUnwrap(volumes.last)
      fake.refuseUnmount = [busy.identifier]
      XCTAssertThrowsError(try fake.makeOperator().unmountVolumes(of: stub, in: model)) {
        let error = $0 as? RemovalVolumeBusy
        XCTAssertEqual(error?.volume, busy.name)
        XCTAssertEqual(error?.stillUnmounted, [])
      }
      // The ones unmounted before it are mounted again.
      for volume in volumes.dropLast() {
        XCTAssertTrue(fake.log.contains(["mount", volume.identifier]), volume.identifier)
        XCTAssertNotNil(fake.mountPoints[volume.identifier])
      }
    }

    func testStartupStoresIncludeThePersistentTargetBesideAOneTimeChoice() throws {
      let model = F.converged()
      let fake = FakeDiskutil(model)
      let stub = try XCTUnwrap(model.partitions.first { $0.uuid == F.convergedInstall.stub })
      let system = try XCTUnwrap(
        model.containers.first { $0.storeUUID == stub.uuid }?.volumes.first {
          $0.roles == ["System"]
        })
      // Persistent startup from the installation, a one-time choice of macOS.
      fake.bless = "/dev/\(system.identifier)\n"
      fake.nvram +=
        "alt-boot-volume\t"
        + RemovalFixtures.bootVolume(store: model.macOSStoreUUID, group: RemovalFixtures.macGroup)
        + "\n"
      let stores = try XCTUnwrap(try fake.makeOperator().startupStores(model))
      XCTAssertEqual(Set(stores), [stub.uuid, model.macOSStoreUUID])
      // An unreadable target is unknown.
      fake.bless = nil
      XCTAssertNil(try fake.makeOperator().startupStores(model))
    }

    func testGrowLimitReadsResizeLimits() throws {
      let model = F.freeSpaceOnly()
      let fake = FakeDiskutil(model)
      XCTAssertEqual(
        try fake.makeOperator().growLimit(model.partitions[1], disk: "disk0"), 494_384_793_600)
      XCTAssertEqual(fake.log.last, ["apfs", "resizeContainer", "disk0s2", "limits", "-plist"])
    }

    func testM4UsesTheNormalRemovalDiskPath() throws {
      let fake = FakeDiskutil(F.converged())
      let disk = MacRemovalDiskOperator(commands: fake.run, targetType: { "j614s" })
      XCTAssertNoThrow(try disk.snapshot())
      XCTAssertFalse(fake.log.isEmpty)
    }

    func testNativeParserAcceptsAppleSSDReportedAsUnknownWhenListedPhysical() throws {
      let fake = FakeDiskutil(F.converged())
      fake.override["info -plist disk0"] = ["VirtualOrPhysical": "Unknown"]
      XCTAssertNoThrow(try fake.makeOperator().snapshot())
      fake.override["list -plist internal physical"] = ["AllDisksAndPartitions": [Any]()]
      XCTAssertThrowsError(try fake.makeOperator().snapshot())
    }

    func testExplicitlyVirtualDiskIsRejectedDespiteConflictingListing() {
      let fake = FakeDiskutil(F.converged())
      fake.override["info -plist disk0"] = ["VirtualOrPhysical": "Virtual"]
      XCTAssertThrowsError(try fake.makeOperator().snapshot())
    }

    func testNativeParserRejectsExternalAndMultiplePhysicalStores() {
      for root: [String: Any] in [
        ["Internal": false],
        [
          "APFSPhysicalStores": [
            ["APFSPhysicalStore": "disk0s2"], ["APFSPhysicalStore": "disk9s2"],
          ]
        ],
      ] {
        let fake = FakeDiskutil(F.converged())
        fake.override["info -plist /"] = root
        XCTAssertThrowsError(try fake.makeOperator().snapshot())
      }
    }

    /// A container next to the running macOS that can't be read is left out.
    /// Its partition stays in the layout, so its space is never taken for
    /// free, and Erase refuses it.
    func testUnreadableContainerNextToMacOSIsLeftOutButItsPartitionStays() throws {
      let model = F.alarm()
      let stub = try XCTUnwrap(
        model.containers.first {
          $0.uuid != model.macOSContainerUUID && $0.volumes.contains { $0.roles == ["System"] }
        })
      let changes: [(FakeDiskutil) -> Void] = [
        { $0.duplicateGroupMembership = true },
        { $0.volumesWithoutRoles = [stub.uuid] },
      ]
      for change in changes {
        let fake = FakeDiskutil(model)
        change(fake)
        let snapshot = try fake.makeOperator().snapshot()
        XCTAssertEqual(snapshot.partitions, model.partitions.sorted { $0.offset < $1.offset })
        XCTAssertFalse(snapshot.containers.contains { $0.uuid == stub.uuid })
        XCTAssertTrue(snapshot.containers.contains { $0.uuid == model.macOSContainerUUID })
        XCTAssertThrowsError(try RemovalLayout.recognize(snapshot))
        let part = try XCTUnwrap(snapshot.partitions.first { $0.uuid == stub.storeUUID })
        XCTAssertNotNil(
          NativePartitionErase.refusal(
            members: [part], disk: NativeCollectedDisk(snapshot: snapshot, containers: [])))
      }
    }

    func testUnreadableRunningMacOSStillRefuses() {
      let model = F.alarm()
      let fake = FakeDiskutil(model)
      fake.volumesWithoutRoles = [model.macOSContainerUUID]
      XCTAssertThrowsError(try fake.makeOperator().snapshot())
    }

    /// Each refusal says which check it was and on which partition, never a
    /// volume's name: a photo of the page has to be enough to find the cause.
    func testUnreadableLayoutNamesTheCheckAndThePartition() {
      func refusal(_ change: (FakeDiskutil) -> Void) -> String {
        let fake = FakeDiskutil(F.converged())
        change(fake)
        do {
          _ = try fake.makeOperator().snapshot()
          return "accepted"
        } catch { return (error as? RemovalFailure)?.message ?? "\(error)" }
      }
      func says(_ text: String) -> String {
        "Couldn’t verify the macOS disk layout (\(text))."
      }
      XCTAssertEqual(
        refusal { $0.override["info -plist /"] = ["Internal": false] },
        says("D01: macOS doesn’t report its startup volume as internal"))
      XCTAssertEqual(
        refusal { $0.override["info -plist disk0"] = ["VirtualOrPhysical": "Virtual"] },
        says("D08: VirtualOrPhysical of disk0 is Virtual, not Physical"))
      XCTAssertEqual(
        refusal { $0.override["info -plist disk0s2"] = ["Size": 4096] },
        says(
          "D11: Size of disk0s2 is 4096, not "
            + "\(F.converged().partitions.first { $0.identifier == "disk0s2" }!.size)"))
      XCTAssertEqual(
        refusal { $0.override["info -plist disk0s2"] = ["DiskUUID": ""] },
        says("D23: disk0s2 has no DiskUUID"))
      XCTAssertEqual(
        refusal {
          $0.override["info -plist disk0s2"] = [
            "DiskUUID": "0B000000-0000-4000-8000-000000000001"
          ]
        },
        says(
          "D11: DiskUUID of disk0s2 is 0B000000…, not "
            + "\(F.converged().partitions.first { $0.identifier == "disk0s2" }!.uuid.prefix(8))…"))
    }

    // MARK: Safe file access

    func testFileTreeRefusesLinksAndOversizeAndReportsOnlyENOENTAsAbsent() throws {
      let root = try temporaryDirectory()
      defer {
        chmod(root.appendingPathComponent("locked").path, 0o755)
        try? FileManager.default.removeItem(at: root)
      }
      let manager = FileManager.default
      try manager.createDirectory(
        at: root.appendingPathComponent("asahi"), withIntermediateDirectories: true)
      try Data("{}".utf8).write(to: root.appendingPathComponent("asahi/stub_info.json"))
      try Data(count: 2048).write(to: root.appendingPathComponent("big"))
      try manager.createSymbolicLink(
        atPath: root.appendingPathComponent("linked").path, withDestinationPath: "asahi")
      try manager.createSymbolicLink(
        atPath: root.appendingPathComponent("Library").path, withDestinationPath: "missing")
      try manager.createDirectory(
        at: root.appendingPathComponent("locked"), withIntermediateDirectories: true)
      chmod(root.appendingPathComponent("locked").path, 0)
      let tree = try directoryTree(root)
      XCTAssertEqual(try tree.read(["asahi", "stub_info.json"], limit: 1024), Data("{}".utf8))
      XCTAssertNil(try tree.read(["asahi", "installer.log"], limit: 1024))
      XCTAssertNil(try tree.read(["nothing", "here"], limit: 1024))
      XCTAssertThrowsError(try tree.read(["linked", "stub_info.json"], limit: 1024))
      XCTAssertThrowsError(try tree.read(["big"], limit: 1024))
      XCTAssertThrowsError(try tree.read(["asahi"], limit: 1024))
      XCTAssertThrowsError(try tree.read(["locked", "file"], limit: 1024))
      XCTAssertNil(try tree.read(["locked", "file"], limit: 1024, allowPermissionDenied: true))
      XCTAssertTrue(try tree.exists("Library"))
      XCTAssertTrue(try tree.exists("asahi"))
      XCTAssertFalse(try tree.exists("System"))
    }

    func testMountRootMustBeTheReportedDevice() throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      XCTAssertThrowsError(try RemovalFileTree(mountPoint: root.path, device: "disk0s4"))
    }

    // MARK: Helpers

    private func directoryTree(_ url: URL) throws -> RemovalFileTree {
      try RemovalFileTree(descriptor: open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW))
    }

    private func write(_ files: RemovalInstallFiles, esp: URL?, stub: URL?) throws {
      let manager = FileManager.default
      func put(_ data: Data?, _ root: URL, _ path: String) throws {
        guard let data else { return }
        let url = root.appendingPathComponent(path)
        try manager.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
      }
      if let esp {
        try put(files.espBootObject, esp, "m1n1/boot.bin")
        try put(files.stubInfo, esp, "asahi/stub_info.json")
        try put(files.installerLog, esp, "asahi/installer.log")
      }
      if let stub {
        try put(
          files.stubBootObject, stub, "Finish Installation.app/Contents/Resources/boot.bin")
        try put(Data("stub".utf8), stub, "System/Library/CoreServices/SystemVersion.plist")
      }
    }

    private func temporaryDirectory() throws -> URL {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "removal-operator-\(UUID())")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      return root.resolvingSymlinksInPath()
    }
  }

  /// Answers diskutil, bless and nvram from a model snapshot, in the key shapes
  /// those tools print on Apple silicon (`info -plist`, `list -plist`,
  /// `apfs list -plist`, `apfs listVolumeGroups -plist`).
  final class FakeDiskutil: @unchecked Sendable {
    let model: RemovalSnapshot
    var override = [String: [String: Any]]()
    var mountPoints = [String: String]()
    var onMount: ((String, String) throws -> Void)?
    var mountWritable = false
    var failUnmount = false
    /// `diskutil unmount` refuses these, as it does a volume in use.
    var refuseUnmount = Set<String>()
    /// `diskutil mount` refuses these, as it does a dirty FAT.
    var refuseDiskutilMount = Set<String>()
    /// The EFI partition's files, served from a FAT32 image read in place of
    /// its raw device; nil makes opening it fail.
    var espFiles: RemovalInstallFiles?
    var dirtyESP = false
    /// Points m1n1/boot.bin's cluster chain back at itself.
    var corruptESP = false
    var duplicateGroupMembership = false
    /// Containers whose volumes `diskutil` lists without their roles.
    var volumesWithoutRoles = Set<String>()
    var nvram: String
    var bless: String? = "/dev/disk3s1\n"
    var rootGroup: String? = RemovalFixtures.macGroup
    var blessed = [(arguments: [String], input: Data)]()
    var blessRefusal: String?
    var log = [[String]]()
    var createdMountPoints = [String]()
    private let lock = NSLock()

    init(_ model: RemovalSnapshot) {
      self.model = model
      nvram =
        "auto-boot\ttrue\nboot-volume\t"
        + RemovalFixtures.bootVolume(store: model.macOSStoreUUID, group: RemovalFixtures.macGroup)
        + "\n"
    }

    func makeOperator() -> MacRemovalDiskOperator {
      MacRemovalDiskOperator(
        commands: { try self.run($0) }, targetType: { "j314s" },
        startupTools: { tool in
          switch tool {
          case .nvramPrint: return Data(self.nvram.utf8)
          case .blessGetBoot:
            guard let bless = self.bless else { throw RemovalFailure(message: "bless failed") }
            return Data(bless.utf8)
          }
        },
        blessSetBoot: { arguments, input, _ in
          self.lock.lock()
          defer { self.lock.unlock() }
          self.blessed.append((arguments, input))
          if let refusal = self.blessRefusal { throw RemovalStartupRefusal(reason: refusal) }
        },
        openTree: { path, _ in
          try RemovalFileTree(descriptor: open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW))
        },
        makeMountPoint: {
          let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "removal-mount-\(UUID())")
          try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
          self.createdMountPoints.append(url.resolvingSymlinksInPath().path)
          return url
        },
        openFAT: { device, blockSize, size in
          self.lock.lock()
          defer { self.lock.unlock() }
          self.log.append(["openFAT", device, "\(blockSize)", "\(size)"])
          guard let files = self.espFiles else { throw RemovalFailure(message: "no device") }
          var image = FATImageBuilder.esp(files, dirty: self.dirtyESP)
          if self.corruptESP, let first = image.firstCluster["m1n1/boot.bin"] {
            image.setFAT(first, first)
          }
          return try AuroraRemovalFATVolumeTests.volume(image.data)
        })
    }

    func run(_ arguments: [String]) throws -> Data {
      lock.lock()
      defer { lock.unlock() }
      log.append(arguments)
      let key = arguments.joined(separator: " ")
      if arguments.first == "mount" {
        let identifier = arguments.last!
        let path = arguments.count == 2 ? "/Volumes/\(identifier)" : arguments[arguments.count - 2]
        if refuseDiskutilMount.contains(identifier) {
          throw RemovalFailure(message: "Volume on \(identifier) failed to mount")
        }
        try onMount?(identifier, path)
        mountPoints[identifier] = path
        return Data()
      }
      if arguments.first == "unmount" {
        if failUnmount || refuseUnmount.contains(arguments[1]) {
          throw RemovalFailure(message: "busy")
        }
        if let path = mountPoints.removeValue(forKey: arguments[1]) {
          for item in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
            try? FileManager.default.removeItem(atPath: path + "/" + item)
          }
        }
        return Data()
      }
      if ["deleteContainer", "eraseVolume"].contains(arguments.count > 1 ? arguments[1] : "")
        || arguments.first == "eraseVolume"
        || (arguments.count == 4 && arguments[1] == "resizeContainer")
      {
        return Data()
      }
      guard var object = response(arguments) else {
        throw RemovalFailure(message: "unexpected command \(key)")
      }
      for (name, value) in override[key] ?? [:] { object[name] = value }
      return try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
    }

    private func response(_ arguments: [String]) -> [String: Any]? {
      let key = arguments.joined(separator: " ")
      let macOS = model.partitions.first { $0.uuid == model.macOSStoreUUID }!
      switch key {
      case "info -plist /":
        var root: [String: Any] = [
          "Internal": true, "APFSContainerReference": "disk3",
          "APFSPhysicalStores": [["APFSPhysicalStore": macOS.identifier]],
        ]
        root["APFSVolumeGroupID"] = rootGroup
        return root
      case "info -plist \(model.disk)":
        return [
          "DeviceIdentifier": model.disk,
          "Internal": true, "WholeDisk": true, "VirtualOrPhysical": "Physical",
          "Content": "GUID_partition_scheme", "DeviceTreePath": model.devicePath,
          "Size": model.diskSize,
        ]
      case "list -plist internal physical":
        return [
          "AllDisksAndPartitions": [
            [
              "DeviceIdentifier": model.disk, "Content": "GUID_partition_scheme",
              "Size": model.diskSize,
              "Partitions": model.partitions.map { part -> [String: Any] in
                [
                  "DeviceIdentifier": part.identifier, "Content": part.type,
                  "Size": part.size, "DiskUUID": part.uuid,
                ]
              },
            ]
          ]
        ]
      case "apfs list -plist":
        return [
          "Containers": model.containers.map { container -> [String: Any] in
            let store = model.partitions.first { $0.uuid == container.storeUUID }!
            return [
              "ContainerReference": reference(container), "APFSContainerUUID": container.uuid,
              "PhysicalStores": [["DeviceIdentifier": store.identifier]],
              "Volumes": container.volumes.map { volume -> [String: Any] in
                var listed: [String: Any] = [
                  "APFSVolumeUUID": volume.uuid, "Name": volume.name, "Roles": volume.roles,
                  "DeviceIdentifier": volume.identifier,
                ]
                if volumesWithoutRoles.contains(container.uuid) { listed["Roles"] = nil }
                return listed
              },
            ]
          }
        ]
      case "apfs listVolumeGroups -plist":
        return [
          "Containers": model.containers.map { container -> [String: Any] in
            let groups = Dictionary(grouping: container.volumes.filter { $0.group != nil }) {
              $0.group!
            }
            var listed = groups.map { group, volumes -> [String: Any] in
              [
                "APFSVolumeGroupUUID": group,
                "Volumes": volumes.map {
                  [
                    "DiskUUID": $0.uuid, "DeviceIdentifier": $0.identifier,
                    "Role": $0.roles.first ?? "",
                  ]
                },
              ]
            }
            if duplicateGroupMembership, let first = listed.first,
              container.uuid != model.macOSContainerUUID
            {
              var copy = first
              copy["APFSVolumeGroupUUID"] = RemovalFixtures.id(990)
              listed.append(copy)
            }
            return ["APFSContainerUUID": container.uuid, "VolumeGroups": listed]
          }
        ]
      default: break
      }
      if arguments.count == 5, arguments[1] == "resizeContainer", arguments[3] == "limits" {
        let part = model.partitions.first { $0.identifier == arguments[2] }!
        let next = model.partitions.filter { $0.offset > part.offset }.map(\.offset).min()!
        return ["CurrentSize": part.size, "MaximumSize": next - part.offset]
      }
      guard arguments.count == 3, arguments[0] == "info", arguments[1] == "-plist" else {
        return nil
      }
      let identifier = arguments[2]
      if let part = model.partitions.first(where: { $0.identifier == identifier }) {
        return [
          "DeviceIdentifier": part.identifier, "ParentWholeDisk": model.disk,
          "DiskUUID": part.uuid, "Content": part.type,
          "PartitionMapPartitionOffset": part.offset, "Size": part.size,
          "VolumeName": part.name, "MountPoint": mountPoints[identifier] ?? "",
          "DeviceBlockSize": 4096,
          "WritableVolume": !mountWritable ? mountPoints[identifier] == nil : true,
        ]
      }
      for container in model.containers {
        guard let volume = container.volumes.first(where: { $0.identifier == identifier }) else {
          continue
        }
        let store = model.partitions.first { $0.uuid == container.storeUUID }!
        var info: [String: Any] = [
          "DeviceIdentifier": identifier, "DiskUUID": volume.uuid, "VolumeName": volume.name,
          "APFSPhysicalStores": [["APFSPhysicalStore": store.identifier]],
          "MountPoint": mountPoints[identifier] ?? "",
          "WritableVolume": !mountWritable ? mountPoints[identifier] == nil : true,
        ]
        info["APFSVolumeGroupID"] = volume.group
        return info
      }
      return nil
    }

    private func reference(_ container: RemovalContainer) -> String {
      if container.uuid == model.macOSContainerUUID { return "disk3" }
      guard let identifier = container.volumes.first?.identifier,
        let end = identifier.dropFirst(4).firstIndex(of: "s")
      else { return "disk9" }
      return String(identifier[..<end])
    }
  }

  private final class StreamedLineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var lines: [String] { lock.withLock { items } }
    func append(_ line: String) { lock.withLock { items.append(line) } }
  }
#endif
