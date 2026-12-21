#if os(macOS)
  import Darwin
  import Foundation
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  final class NativeHandoffMountsTests: XCTestCase {
    /// One FAT volume that diskutil mounts at `/Volumes/EFI`, as recorded.
    private final class FakeVolume: @unchecked Sendable {
      let lock = NSLock()
      var uuid = UUID().uuidString
      let root: URL
      var mountPoint: String?
      var browsable = true
      var commands: [[String]] = []
      /// How many plain unmounts diskutil refuses, as for a volume in use.
      var busyUnmounts = 0
      var refuseForce = false
      /// diskutil refuses, yet the volume is gone by the time it answers.
      var goneWhenRefused = false
      /// Every `diskutil info` query fails while true.
      var failInfo = false
      /// Called inside `lock` right after a busy unmount refusal.
      var onBusyRefusal: ((Int) -> Void)?
      /// Called inside `lock` right after a mount succeeds.
      var onMount: (() -> Void)?
      private var busyRefusals = 0

      init(root: URL, mountedBrowsable: Bool) {
        self.root = root
        if mountedBrowsable { mountPoint = root.appendingPathComponent("EFI").path }
      }

      func command(_ executable: String, _ arguments: [String]) throws -> Data {
        XCTAssertEqual(executable, "/usr/sbin/diskutil")
        return try lock.withLock {
          if arguments == ["info", "-plist", "disk0s9"] {
            if failInfo { throw NativeHandoffValidationError.invalidTarget }
            var info: [String: Any] = ["DiskUUID": uuid, "WritableVolume": true]
            info["MountPoint"] = mountPoint ?? ""
            return try PropertyListSerialization.data(
              fromPropertyList: info, format: .xml, options: 0)
          }
          commands.append(arguments)
          switch arguments.first {
          case "unmount":
            if arguments.contains("force") {
              if refuseForce { throw NativeHandoffValidationError.invalidTarget }
            } else if busyUnmounts > 0 {
              busyUnmounts -= 1
              busyRefusals += 1
              if goneWhenRefused { mountPoint = nil }
              onBusyRefusal?(busyRefusals)
              throw NativeHandoffValidationError.invalidTarget
            }
            mountPoint = nil
          case "mount":
            browsable = !arguments.contains("nobrowse")
            mountPoint = root.appendingPathComponent("EFI").path
            onMount?()
          default: XCTFail("Unexpected disk command \(arguments)")
          }
          return Data()
        }
      }

      func isBrowsable(_ url: URL) -> Bool {
        lock.withLock { url.path == mountPoint && browsable }
      }

      func environment() -> NativeHandoffEnvironment {
        NativeHandoffEnvironment(
          snapshot: { throw NativeHandoffValidationError.invalidTarget },
          device: { "apple,j700" }, command: { try self.command($0, $1) },
          ownerUUID: { _ in UUID().uuidString }, rawDigest: { _, _ in "" },
          verifyRecovery: { _, _ in }, owner: geteuid(), mountRoot: root,
          sourcePrebootMount: root.appendingPathComponent("Preboot"),
          verifyMount: { _, _, _ in }, mountIsBrowsable: { self.isBrowsable($0) })
      }
    }

    private func volumes() throws -> URL {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "handoff-mounts-\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      return root
    }

    func testTheLinuxESPIsMountedOutOfSightOfFinderSpotlightAndTheTrash() throws {
      let root = try volumes()
      defer { try? FileManager.default.removeItem(at: root) }
      let volume = FakeVolume(root: root, mountedBrowsable: false)
      do {
        let mounts = NativeHandoffMounts(volume.environment())
        let url = try mounts.mounted(
          "disk0s9", uuid: volume.uuid, key: "DiskUUID", writable: true, browsable: false)
        XCTAssertEqual(url.path, root.appendingPathComponent("EFI").path)
        XCTAssertEqual(volume.commands, [["mount", "nobrowse", "disk0s9"]])
      }
      XCTAssertEqual(volume.commands.last, ["unmount", "disk0s9"])
    }

    func testABrowsableMountIsMountedAgainOutOfSight() throws {
      let root = try volumes()
      defer { try? FileManager.default.removeItem(at: root) }
      // Disk Arbitration mounts a newly formatted ESP where Finder sees it.
      let volume = FakeVolume(root: root, mountedBrowsable: true)
      let mounts = NativeHandoffMounts(volume.environment())
      _ = try mounts.mounted(
        "disk0s9", uuid: volume.uuid, key: "DiskUUID", writable: true, browsable: false)
      XCTAssertEqual(
        volume.commands, [["unmount", "disk0s9"], ["mount", "nobrowse", "disk0s9"]])
      XCTAssertFalse(volume.browsable)
    }

    private func quickMounts(_ volume: FakeVolume) -> (NativeHandoffMounts, Pauses) {
      let mounts = NativeHandoffMounts(volume.environment())
      let pauses = Pauses()
      mounts.pause = { pauses.append($0) }
      return (mounts, pauses)
    }

    private final class Pauses: @unchecked Sendable {
      private let lock = NSLock()
      private var values = [TimeInterval]()
      func append(_ value: TimeInterval) { lock.withLock { values.append(value) } }
      var all: [TimeInterval] { lock.withLock { values } }
    }

    func testABusyESPIsUnmountedOnALaterTryAfterAPause() throws {
      let root = try volumes()
      defer { try? FileManager.default.removeItem(at: root) }
      let volume = FakeVolume(root: root, mountedBrowsable: false)
      volume.busyUnmounts = 2
      let (mounts, pauses) = quickMounts(volume)
      _ = try mounts.mounted(
        "disk0s9", uuid: volume.uuid, key: "DiskUUID", writable: true, browsable: false)
      mounts.unmountOwned()
      XCTAssertEqual(
        volume.commands,
        [
          ["mount", "nobrowse", "disk0s9"], ["unmount", "disk0s9"], ["unmount", "disk0s9"],
          ["unmount", "disk0s9"],
        ])
      XCTAssertEqual(pauses.all, [0.2, 0.5])
      XCTAssertNil(volume.mountPoint)
      // Released once: dropping the mounts later changes nothing.
      mounts.unmountOwned()
      XCTAssertEqual(volume.commands.count, 4)
    }

    func testAnESPThatStaysBusyIsForcedAndNothingElseIs() throws {
      let root = try volumes()
      defer { try? FileManager.default.removeItem(at: root) }
      let esp = FakeVolume(root: root, mountedBrowsable: false)
      esp.busyUnmounts = .max
      let (espMounts, _) = quickMounts(esp)
      _ = try espMounts.mounted(
        "disk0s9", uuid: esp.uuid, key: "DiskUUID", writable: true, browsable: false)
      espMounts.unmountOwned()
      XCTAssertEqual(esp.commands.filter { $0.first == "unmount" }.count, 5)
      XCTAssertEqual(esp.commands.last, ["unmount", "force", "disk0s9"])
      XCTAssertNil(esp.mountPoint)

      // A volume mounted where Finder sees it may hold the person's open
      // files: it is never forced, and stays mounted if diskutil refuses.
      let other = FakeVolume(root: root, mountedBrowsable: false)
      other.busyUnmounts = .max
      let (otherMounts, _) = quickMounts(other)
      _ = try otherMounts.mounted("disk0s9", uuid: other.uuid, key: "DiskUUID")
      otherMounts.unmountOwned()
      XCTAssertFalse(other.commands.contains { $0.contains("force") })
      XCTAssertEqual(other.commands.filter { $0.first == "unmount" }.count, 4)
      XCTAssertNotNil(other.mountPoint)
    }

    func testAnUnmountSomeoneElseFinishedEndsTheRetries() throws {
      let root = try volumes()
      defer { try? FileManager.default.removeItem(at: root) }
      let volume = FakeVolume(root: root, mountedBrowsable: false)
      volume.busyUnmounts = 1
      volume.goneWhenRefused = true
      let (mounts, pauses) = quickMounts(volume)
      _ = try mounts.mounted(
        "disk0s9", uuid: volume.uuid, key: "DiskUUID", writable: true, browsable: false)
      mounts.unmountOwned()
      XCTAssertEqual(volume.commands.filter { $0.first == "unmount" }, [["unmount", "disk0s9"]])
      XCTAssertEqual(pauses.all, [])
      XCTAssertNil(volume.mountPoint)
    }

    func testAChangedUUIDStopsUnmountAndNeverForces() throws {
      let root = try volumes()
      defer { try? FileManager.default.removeItem(at: root) }
      let volume = FakeVolume(root: root, mountedBrowsable: false)
      volume.busyUnmounts = .max
      let (mounts, pauses) = quickMounts(volume)
      _ = try mounts.mounted(
        "disk0s9", uuid: volume.uuid, key: "DiskUUID", writable: true, browsable: false)
      volume.uuid = UUID().uuidString
      mounts.unmountOwned()
      XCTAssertEqual(volume.commands.filter { $0.first == "unmount" }, [])
      XCTAssertEqual(pauses.all, [])
      XCTAssertNotNil(volume.mountPoint)

      // A UUID change right before force stops the forced unmount too.
      let switched = FakeVolume(root: root, mountedBrowsable: false)
      switched.busyUnmounts = .max
      let (switchedMounts, _) = quickMounts(switched)
      _ = try switchedMounts.mounted(
        "disk0s9", uuid: switched.uuid, key: "DiskUUID", writable: true, browsable: false)
      switched.onBusyRefusal = { count in
        if count == 4 { switched.uuid = UUID().uuidString }
      }
      switchedMounts.unmountOwned()
      XCTAssertFalse(switched.commands.contains { $0.contains("force") })
      XCTAssertEqual(switched.commands.filter { $0.first == "unmount" }.count, 4)
      XCTAssertNotNil(switched.mountPoint)
    }

    func testABrowsableRemountNeverForces() throws {
      let root = try volumes()
      defer { try? FileManager.default.removeItem(at: root) }
      let volume = FakeVolume(root: root, mountedBrowsable: false)
      volume.busyUnmounts = .max
      let (mounts, _) = quickMounts(volume)
      _ = try mounts.mounted(
        "disk0s9", uuid: volume.uuid, key: "DiskUUID", writable: true, browsable: false)
      volume.onBusyRefusal = { count in
        if count == 4 { volume.browsable = true }
      }
      mounts.unmountOwned()
      XCTAssertFalse(volume.commands.contains { $0.contains("force") })
      XCTAssertEqual(volume.commands.filter { $0.first == "unmount" }.count, 4)
      XCTAssertNotNil(volume.mountPoint)
    }

    func testAFailedIdentityQuerySkipsUnmountAndNeverForces() throws {
      let root = try volumes()
      defer { try? FileManager.default.removeItem(at: root) }
      let volume = FakeVolume(root: root, mountedBrowsable: false)
      volume.busyUnmounts = .max
      let (mounts, _) = quickMounts(volume)
      _ = try mounts.mounted(
        "disk0s9", uuid: volume.uuid, key: "DiskUUID", writable: true, browsable: false)
      volume.failInfo = true
      mounts.unmountOwned()
      XCTAssertEqual(volume.commands.filter { $0.first == "unmount" }, [])
      XCTAssertNotNil(volume.mountPoint)

      // If `diskutil info` fails right before force, force is skipped.
      let beforeForce = FakeVolume(root: root, mountedBrowsable: false)
      beforeForce.busyUnmounts = .max
      let (beforeForceMounts, _) = quickMounts(beforeForce)
      _ = try beforeForceMounts.mounted(
        "disk0s9", uuid: beforeForce.uuid, key: "DiskUUID", writable: true, browsable: false)
      beforeForce.onBusyRefusal = { count in
        if count == 4 { beforeForce.failInfo = true }
      }
      beforeForceMounts.unmountOwned()
      XCTAssertFalse(beforeForce.commands.contains { $0.contains("force") })
      XCTAssertEqual(beforeForce.commands.filter { $0.first == "unmount" }.count, 4)
      XCTAssertNotNil(beforeForce.mountPoint)
    }

    func testAPostMountUUIDMismatchUnmountsPlainWithoutForcingOrRecordingOwnership() throws {
      let root = try volumes()
      defer { try? FileManager.default.removeItem(at: root) }
      let volume = FakeVolume(root: root, mountedBrowsable: false)
      let expectedUUID = volume.uuid
      volume.onMount = { volume.uuid = UUID().uuidString }
      let (mounts, _) = quickMounts(volume)
      XCTAssertThrowsError(
        try mounts.mounted(
          "disk0s9", uuid: expectedUUID, key: "DiskUUID", writable: true, browsable: false))
      XCTAssertNil(volume.mountPoint)
      mounts.unmountOwned()
      XCTAssertEqual(
        volume.commands, [["mount", "nobrowse", "disk0s9"], ["unmount", "disk0s9"]])

      // Even if the mismatched mount refuses plain unmount, it is never forced.
      let busy = FakeVolume(root: root, mountedBrowsable: false)
      let busyUUID = busy.uuid
      busy.busyUnmounts = .max
      busy.onMount = { busy.uuid = UUID().uuidString }
      let (busyMounts, _) = quickMounts(busy)
      XCTAssertThrowsError(
        try busyMounts.mounted(
          "disk0s9", uuid: busyUUID, key: "DiskUUID", writable: true, browsable: false))
      busyMounts.unmountOwned()
      XCTAssertEqual(
        busy.commands, [["mount", "nobrowse", "disk0s9"], ["unmount", "disk0s9"]])
      XCTAssertFalse(busy.commands.contains { $0.contains("force") })
    }

    func testOtherVolumesKeepTheirMountsAndOptions() throws {
      let root = try volumes()
      defer { try? FileManager.default.removeItem(at: root) }
      let mounted = FakeVolume(root: root, mountedBrowsable: true)
      _ = try NativeHandoffMounts(mounted.environment()).mounted(
        "disk0s9", uuid: mounted.uuid, key: "DiskUUID", writable: true)
      XCTAssertEqual(mounted.commands, [])

      let unmounted = FakeVolume(root: root, mountedBrowsable: false)
      do {
        let mounts = NativeHandoffMounts(unmounted.environment())
        _ = try mounts.mounted("disk0s9", uuid: unmounted.uuid, key: "DiskUUID")
      }
      XCTAssertEqual(unmounted.commands.first, ["mount", "readOnly", "disk0s9"])
    }
  }
#endif
