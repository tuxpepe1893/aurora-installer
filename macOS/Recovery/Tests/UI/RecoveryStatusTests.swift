import Foundation
import XCTest

@testable import AuroraRecovery

final class RecoveryStatusTests: XCTestCase {
  private enum Failure: Error { case unreadable }

  private struct Fixture {
    let target: RecoveryAccountTarget
    let pointer: RecoveryAccountRecord
    let system = URL(fileURLWithPath: "/Volumes/Fixture")
    let data = "/Volumes/Fixture Data"
    let preboot = "/Volumes/Preboot"
    var saved: RecoveryAccountRecord
    var users: [[String: Any]]?
    var unavailable: Set<String> = []
    var changed = false
    var different = false
    var permissions = NSNumber(value: true)
    var unreadableToken = false

    init() {
      let group = UUID().uuidString
      target = RecoveryAccountTarget(
        volumeName: "Fixture", systemUUID: UUID().uuidString, dataUUID: group, groupUUID: group,
        prebootUUID: UUID().uuidString)
      pointer = RecoveryAccountRecord(
        target: target, username: "fixture", generatedUID: UUID().uuidString, phase: "finalized")
      saved = pointer
      users = [
        [
          "APFSCryptoUserUUID": pointer.generatedUID, "VolumeOwner": true,
          "APFSCryptoUserType": "LocalOpenDirectory",
        ]
      ]
    }

    func inspect() -> RecoveryStatus {
      var reads = 0
      func disk(_ query: String) throws -> [String: Any] {
        let isData = [data, target.dataUUID].contains(query)
        let id = isData ? target.dataUUID : target.prebootUUID
        let path = isData ? data : preboot
        guard [id, path].contains(query), !unavailable.contains(id) else {
          throw Failure.unreadable
        }
        if query == data { reads += 1 }
        return [
          "VolumeUUID": id, "APFSVolumeGroupID": target.groupUUID,
          "APFSContainerReference": changed && reads > 1 ? "changed" : "synthetic",
          "MountPoint": path, "GlobalPermissionsEnabled": permissions,
        ]
      }
      func read(_ path: URL, _ limit: Int) throws -> Data {
        if path.path == system.path + "/" + RecoveryAccountInstaller.pointerRelativePath {
          XCTAssertEqual(limit, 65536)
          return try JSONEncoder().encode(pointer)
        }
        XCTAssertFalse(unavailable.contains(target.dataUUID))
        XCTAssertTrue(permissions.boolValue)
        if path.path == data + "/" + RecoveryAccountInstaller.stateRelativePath {
          XCTAssertEqual(limit, 65536)
          return try JSONEncoder().encode(saved)
        }
        XCTAssertFalse(unavailable.contains(target.prebootUUID))
        XCTAssertEqual(limit, 1 << 20)
        if unreadableToken { throw Failure.unreadable }
        let original =
          path.path == data + "/private/var/db/dslocal/nodes/Default/secureaccesstoken.plist"
        XCTAssertTrue(
          original || path.path == preboot + "/\(target.groupUUID)/var/db/secureaccesstoken.plist")
        return try PropertyListSerialization.data(
          fromPropertyList: ["SecureAccessToken": Data([original || !different ? 1 : 2])],
          format: original ? .binary : .xml, options: 0)
      }
      return RecoveryStatus.inspect(
        target: target, system: system, container: "synthetic", disk: disk, users: users, read: read
      )
    }
  }

  func testIndependentEvidence() {
    var f = Fixture()
    let status = f.inspect()
    XCTAssertEqual(status.account, .confirmed)
    XCTAssertEqual(status.token, .match)
    XCTAssertEqual(status.owner, .confirmed)
    XCTAssertEqual(status.keys, .noneRecognized)
    XCTAssertFalse(MacOSRemoval.isEnabled)
    f.saved.phase = "prepared"
    f.different = true
    let stale = f.inspect()
    XCTAssertEqual(stale.account, .unconfirmed)
    XCTAssertEqual(stale.token, .different)
    XCTAssertEqual(stale.owner, .confirmed)
    for value in [
      f.pointer.generatedUID, f.pointer.username, f.target.dataUUID, f.data, "SecureAccessToken",
    ] {
      XCTAssertFalse(stale.report.contains(value))
    }
    XCTAssertTrue(stale.report.contains("Keep macOS"))
  }

  func testUnavailableMountsAndChangedBinding() {
    var f = Fixture()
    f.permissions = NSNumber(value: 1)
    XCTAssertEqual(f.inspect().account, .unavailable)
    XCTAssertEqual(f.inspect().token, .unavailable)
    f.permissions = NSNumber(value: true)
    f.unavailable.insert(f.target.prebootUUID)
    XCTAssertEqual(f.inspect().account, .confirmed)
    XCTAssertEqual(f.inspect().token, .unavailable)
    f.unavailable.insert(f.target.dataUUID)
    XCTAssertEqual(f.inspect().account, .unavailable)
    XCTAssertEqual(f.inspect().owner, .confirmed)
    f.unavailable.removeAll()
    f.permissions = NSNumber(value: false)
    XCTAssertEqual(f.inspect().token, .unavailable)
    f.permissions = true
    f.changed = true
    let changed = f.inspect()
    XCTAssertEqual(changed.account, .unavailable)
    XCTAssertEqual(changed.token, .unavailable)
    XCTAssertEqual(changed.owner, .unavailable)
    XCTAssertEqual(changed.keys, .unavailable)
  }

  func testPairingRequiresOneMatchingGroup() {
    let group = UUID().uuidString
    let other = UUID().uuidString
    let heading = "Operating on Volume Group UUID \(group.lowercased())"
    let policy = "Volume Group UUID (vuid): \(group)"
    let paired = "Current OS environment: One True RecoveryOS\nOS Pairing Status: Paired"
    let accepted = " \(heading)\r\nOS Type: macOS\r\n\(paired)\r\n\(policy)\t"
    XCTAssertTrue(RecoveryStatus.paired(policy: accepted, group: group))
    XCTAssertFalse(RecoveryStatus.paired(policy: accepted, group: other))
    for bad in [
      "\(paired)\n\(heading)", "\(paired)\n\(policy)",
      "\(accepted)\n\(policy)", "\(accepted)\n\(heading)",
      "\(accepted)\nVolume Group UUID (vuid): \(other)",
      "\(accepted)\nOperating on Volume Group UUID \(other)",
      "\(accepted)\nVolume Group UUID (vuid):", "\(accepted)\nPairing: Paired",
      "\(paired)\n\(heading)\nVolume Group UUID (vuid): \(other)",
      "\(paired)\nOperating on Volume Group UUID \(other)\n\(policy)",
      "Current OS environment: One True RecoveryOS\nNote: Paired\n\(heading)\n\(policy)",
    ] {
      XCTAssertFalse(RecoveryStatus.paired(policy: bad, group: group))
    }
  }

  func testKeysAndOwnerAreSeparate() {
    var f = Fixture()
    f.users?[0]["VolumeOwner"] = NSNumber(value: 1)
    XCTAssertEqual(f.inspect().owner, .unavailable)
    f.users?[0]["VolumeOwner"] = false
    XCTAssertEqual(f.inspect().owner, .unconfirmed)
    f.users?[0]["VolumeOwner"] = true
    XCTAssertEqual(f.inspect().owner, .confirmed)
    func user(_ type: String) -> [String: Any] {
      ["APFSCryptoUserUUID": UUID().uuidString, "APFSCryptoUserType": type]
    }
    for kind in MacOSRemoval.recoveryKeyUserTypes {
      f.users = [user(kind)]
      XCTAssertEqual(f.inspect().keys, kind.hasPrefix("Personal") ? .personal : .iCloud)
      XCTAssertEqual(f.inspect().owner, .unconfirmed)
    }
    let personal = user("PersonalRecovery")
    f.users = [personal, user("iCloud Recovery")]
    XCTAssertEqual(f.inspect().keys, .both)
    f.users = [personal, personal]
    XCTAssertEqual(f.inspect().keys, .unavailable)
    f.users = [personal, [:]]
    XCTAssertEqual(f.inspect().keys, .unavailable)
    f.users = nil
    XCTAssertEqual(f.inspect().owner, .unavailable)
    XCTAssertEqual(f.inspect().keys, .unavailable)
  }

  func testStaleOrUnreadableRecords() {
    var f = Fixture()
    f.saved.generatedUID = UUID().uuidString
    XCTAssertEqual(f.inspect().account, .unconfirmed)
    f.saved.schema = 0
    f.unreadableToken = true
    let incomplete = f.inspect()
    XCTAssertEqual(incomplete.account, .unavailable)
    XCTAssertEqual(incomplete.token, .unavailable)
    XCTAssertEqual(incomplete.owner, .confirmed)
    f.users?[0]["APFSCryptoUserType"] = "PersonalRecovery"
    XCTAssertEqual(f.inspect().owner, .unconfirmed)
    XCTAssertEqual(f.inspect().keys, .personal)
  }
}
