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
    var changedPreboot = false
    var adminGroup: [String: Any]?
    var prebootAdmins: [String: Any]?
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
      adminGroup = ["users": [pointer.username], "groupmembers": [pointer.generatedUID]]
      prebootAdmins = [pointer.username: ["GeneratedUID": pointer.generatedUID.lowercased()]]
      users = [
        [
          "APFSCryptoUserUUID": pointer.generatedUID, "VolumeOwner": true,
          "APFSCryptoUserType": "LocalOpenDirectory",
        ]
      ]
    }

    func inspect() -> RecoveryStatus {
      var reads = 0
      var prebootReads = 0
      func disk(_ query: String) throws -> [String: Any] {
        let isData = [data, target.dataUUID].contains(query)
        let id = isData ? target.dataUUID : target.prebootUUID
        let path = isData ? data : preboot
        guard [id, path].contains(query), !unavailable.contains(id) else {
          throw Failure.unreadable
        }
        if query == data { reads += 1 }
        if query == preboot { prebootReads += 1 }
        let rebound =
          (isData && changed && reads > 1)
          || (!isData && changedPreboot && prebootReads > 1)
        return [
          "VolumeUUID": id, "APFSVolumeGroupID": target.groupUUID,
          "APFSContainerReference": rebound ? "changed" : "synthetic",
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
        if path.path == data + "/private/var/db/dslocal/nodes/Default/groups/admin.plist" {
          XCTAssertEqual(limit, 1 << 20)
          XCTAssertEqual(saved, pointer)
          guard let adminGroup else { throw Failure.unreadable }
          return try PropertyListSerialization.data(
            fromPropertyList: adminGroup, format: .binary, options: 0)
        }
        XCTAssertFalse(unavailable.contains(target.prebootUUID))
        if path.path == preboot + "/\(target.groupUUID)/var/db/AdminUserRecoveryInfo.plist" {
          XCTAssertEqual(limit, 4 << 20)
          XCTAssertEqual(saved, pointer)
          guard let prebootAdmins else { throw Failure.unreadable }
          return try PropertyListSerialization.data(
            fromPropertyList: prebootAdmins, format: .xml, options: 0)
        }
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
    XCTAssertEqual(status.dataAdmin, .confirmed)
    XCTAssertEqual(status.prebootAdmin, .confirmed)
    XCTAssertEqual(status.keys, .noneRecognized)
    XCTAssertTrue(status.report.contains("Data admin group  confirmed"))
    XCTAssertTrue(status.report.contains("administrator in Preboot  confirmed"))
    XCTAssertFalse(MacOSRemoval.isEnabled)
    f.saved.phase = "prepared"
    f.different = true
    let stale = f.inspect()
    XCTAssertEqual(stale.account, .unconfirmed)
    XCTAssertEqual(stale.token, .different)
    XCTAssertEqual(stale.owner, .confirmed)
    XCTAssertEqual(stale.dataAdmin, .unavailable)
    XCTAssertEqual(stale.prebootAdmin, .unavailable)
    for value in [
      f.pointer.generatedUID, f.pointer.username, f.target.dataUUID, f.data, "SecureAccessToken",
    ] {
      XCTAssertFalse(stale.report.contains(value))
    }
    XCTAssertTrue(stale.report.contains("Keep macOS"))
  }

  func testAdministratorRecordsAreIndependentOfOwnershipAndTokens() {
    var f = Fixture()
    let other = UUID().uuidString
    f.adminGroup?["groupmembers"] = [other]
    XCTAssertEqual(f.inspect().dataAdmin, .unconfirmed)
    XCTAssertEqual(f.inspect().prebootAdmin, .confirmed)
    f.adminGroup = ["users": ["another"], "groupmembers": [f.pointer.generatedUID]]
    XCTAssertEqual(f.inspect().dataAdmin, .unconfirmed)
    f.prebootAdmins = [f.pointer.username: ["GeneratedUID": other]]
    let stale = f.inspect()
    XCTAssertEqual(stale.prebootAdmin, .unconfirmed)
    XCTAssertEqual(stale.owner, .confirmed)
    XCTAssertEqual(stale.token, .match)
    XCTAssertFalse(stale.report.contains(other))
    f.prebootAdmins = ["another": ["GeneratedUID": f.pointer.generatedUID]]
    XCTAssertEqual(f.inspect().prebootAdmin, .unconfirmed)
    f.adminGroup = ["users": [f.pointer.username], "groupmembers": true]
    f.prebootAdmins = [f.pointer.username: ["GeneratedUID": "invalid"]]
    XCTAssertEqual(f.inspect().dataAdmin, .unavailable)
    XCTAssertEqual(f.inspect().prebootAdmin, .unavailable)
    f.adminGroup = nil
    f.prebootAdmins = nil
    XCTAssertEqual(f.inspect().dataAdmin, .unavailable)
    XCTAssertEqual(f.inspect().prebootAdmin, .unavailable)
    XCTAssertEqual(f.inspect().account, .confirmed)
    f = Fixture()
    f.users?[0]["VolumeOwner"] = false
    let member = f.inspect()
    XCTAssertEqual(member.owner, .unconfirmed)
    XCTAssertEqual(member.dataAdmin, .confirmed)
    XCTAssertEqual(member.prebootAdmin, .confirmed)
    f.adminGroup?["extra"] = Data(count: 1 << 20)
    f.prebootAdmins?["extra"] = Data(count: 4 << 20)
    let oversized = f.inspect()
    XCTAssertEqual(oversized.dataAdmin, .unavailable)
    XCTAssertEqual(oversized.prebootAdmin, .unavailable)
  }

  func testUnavailableMountsAndChangedBinding() {
    var f = Fixture()
    f.permissions = NSNumber(value: 1)
    XCTAssertEqual(f.inspect().account, .unavailable)
    XCTAssertEqual(f.inspect().dataAdmin, .unavailable)
    XCTAssertEqual(f.inspect().token, .unavailable)
    f.permissions = NSNumber(value: true)
    f.unavailable.insert(f.target.prebootUUID)
    XCTAssertEqual(f.inspect().account, .confirmed)
    XCTAssertEqual(f.inspect().dataAdmin, .confirmed)
    XCTAssertEqual(f.inspect().prebootAdmin, .unavailable)
    XCTAssertEqual(f.inspect().token, .unavailable)
    f.unavailable.insert(f.target.dataUUID)
    XCTAssertEqual(f.inspect().account, .unavailable)
    XCTAssertEqual(f.inspect().owner, .confirmed)
    f.unavailable.removeAll()
    f.permissions = NSNumber(value: false)
    XCTAssertEqual(f.inspect().token, .unavailable)
    f.permissions = true
    f.changedPreboot = true
    let rebound = f.inspect()
    XCTAssertEqual(rebound.dataAdmin, .confirmed)
    XCTAssertEqual(rebound.prebootAdmin, .unavailable)
    XCTAssertEqual(rebound.token, .unavailable)
    f.changedPreboot = false
    f.changed = true
    let changed = f.inspect()
    XCTAssertEqual(changed.account, .unavailable)
    XCTAssertEqual(changed.dataAdmin, .unavailable)
    XCTAssertEqual(changed.prebootAdmin, .unavailable)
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
