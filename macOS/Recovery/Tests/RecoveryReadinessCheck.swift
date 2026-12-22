import Foundation

// Independent synthetic readings. A complete fixture still has no authority
// to remove macOS, and no actual Recovery session is involved.
@main struct RecoveryReadinessCheck {
  typealias Report = RecoveryReadiness
  typealias Issue = Report.Issue

  static func id(_ n: Int) -> String {
    String(format: "00000000-0000-4000-8000-%012X", n)
  }

  struct Fixture {
    let installation: WholeDiskInstallation
    var parts: [WholeDiskPartition]
    var stores: [WholeDiskContainer]
    var evidence = Report.Evidence()

    init(auroraGroup: Int = 32) {
      let groupID = id(auroraGroup)
      installation = WholeDiskInstallation(systemUUID: id(31), groupUUID: groupID, espUUID: id(4))
      let types = [
        "Apple_APFS_ISC", "Apple_APFS", "Apple_APFS", "EFI", "Linux Filesystem",
        "Linux Filesystem", "Apple_APFS_Recovery",
      ]
      parts = types.enumerated().map { index, type in
        WholeDiskPartition(
          identifier: "disk0s\(index + 1)", uuid: id(index + 1), type: type,
          offset: UInt64(index + 1) * 4096, size: 4096)
      }
      func container(_ store: Int, _ roles: [String]) -> WholeDiskContainer {
        let group = store == 3 ? groupID : id(10 * store + 2)
        let volumes = roles.enumerated().map { i, role in
          WholeDiskVolume(
            uuid: id(10 * store + i + 1), name: "private fixture", roles: [role],
            group: role == "System" || role == "Data" ? group : nil)
        }
        return WholeDiskContainer(
          uuid: id(100 + store), reference: "disk\(store)", storeUUID: id(store),
          volumes: volumes, isStartupContainer: store == 3 && roles.contains("Update"))
      }
      let paired = ["System", "Data", "Preboot", "Recovery"]
      stores = [
        container(1, ["Preboot", "xART", "Hardware", "Recovery"]),
        container(2, paired + ["Update"]), container(3, paired),
        container(7, ["Recovery", "Update"]),
      ]
      evidence.session = Report.Session(
        inRecovery: true, effectiveUID: 0,
        policy: """
          Operating on Volume Group UUID \(groupID)
          Current OS environment: one true recoveryOS
          OS Pairing Status: Paired
          Volume Group UUID (vuid): \(groupID)
          """)
      evidence.defaultGroupUUID = groupID
      evidence.account = Report.Account(
        phase: "finalized", generatedUID: id(81), systemUUID: id(31),
        groupUUID: groupID, dataUUID: id(32), prebootUUID: id(33),
        readiness: WholeDiskRecoveryReadiness(
          hasInstallMarker: false, hasSystemVersion: true, hasDisabledSystemVersion: false,
          missingPrebootFiles: []))
      evidence.users = Report.DataUsers(dataUUID: id(32), plist: ["Users": [Self.owner, Self.key]])
      evidence.nvramKeys = ["synthetic"]
      evidence.hardwareProfile = [
        ["_items": [["activation_lock_status": "activation_lock_disabled"]]]
      ]
    }

    static var owner: [String: Any] {
      [
        "APFSCryptoUserUUID": id(81), "APFSCryptoUserType": "LocalOpenDirectory",
        "VolumeOwner": true,
      ]
    }
    static var key: [String: Any] {
      ["APFSCryptoUserUUID": id(82), "APFSCryptoUserType": "PersonalRecovery"]
    }
    var layout: WholeDiskLayout {
      WholeDiskLayout(disk: "disk0", diskSize: 40960, partitions: parts, containers: stores)
    }
    mutating func modify(_ index: Int, _ edit: (inout [WholeDiskVolume]) -> Void) {
      let c = stores[index]
      var volumes = c.volumes
      edit(&volumes)
      stores[index] = WholeDiskContainer(
        uuid: c.uuid, reference: c.reference, storeUUID: c.storeUUID, volumes: volumes,
        isStartupContainer: c.isStartupContainer)
    }
    func report(reviewed: WholeDiskLayout? = nil) -> Report {
      Report.report(
        reviewed: reviewed ?? layout, current: layout, installation: installation,
        evidence: evidence)
    }
  }

  static let required: Set<Issue> = [.enrollment, .standalone, .confirmation, .release]

  static func check(_ report: Report, _ extra: Set<Issue> = []) {
    let reasons = Set(report.issues)
    let missing = required.union(extra).subtracting(reasons)
    precondition(missing.isEmpty, "Missing diagnostics \(missing)")
    precondition(report.issues.count == reasons.count)
    let text = report.description
    precondition(String(describing: report) == text)
    for forbidden in [
      "private", "disk0", "00000000-", "activation_lock_", "fmm-mobileme", ".plist",
    ] {
      precondition(!text.contains(forbidden))
    }
    for path in ["macOS", "Apple System Recovery", "Aurora", "paired Recovery"] {
      precondition(text.contains(path))
    }
  }

  static func expect(_ issue: Issue, _ edit: (inout Fixture) -> Void) {
    var fixture = Fixture()
    edit(&fixture)
    check(fixture.report(), [issue])
  }

  static func main() {
    let valid = Fixture()
    precondition(!MacOSRemoval.isEnabled)
    check(valid.report())
    precondition(Set(valid.report().issues) == required)

    // Public M1 Pro fixture roles with synthetic identities. A fourth
    // Recovery on iSC cannot substitute for any of the other three.
    var compact = valid
    compact.modify(0) { $0.removeAll { $0.roles == ["Recovery"] } }
    compact.modify(3) { $0.removeAll { $0.roles == ["Update"] } }
    precondition(Set(compact.report().issues) == required)
    var reversed = valid
    reversed.modify(3) { $0.reverse() }
    precondition(Set(reversed.report().issues) == required)
    expect(.system) {
      $0.modify(3) {
        $0.append(WholeDiskVolume(uuid: id(200), name: "private", roles: ["Update"], group: nil))
      }
    }
    expect(.system) {
      $0.modify(3) {
        $0[0] = WholeDiskVolume(uuid: id(71), name: "", roles: ["Recovery"], group: id(32))
      }
    }
    var misplaced = valid
    let iscRecovery = valid.stores[0].volumes[3]
    let appleRecovery = valid.stores[3].volumes[0]
    misplaced.modify(0) { $0[3] = appleRecovery }
    misplaced.modify(3) { $0[0] = iscRecovery }
    check(misplaced.report(reviewed: valid.layout), [.changed, .system])

    // Both a distinct group and a group that shares its own Data UUID work.
    // No other physical store, volume or group may supply that identity.
    precondition(Set(Fixture(auroraGroup: 250).report().issues) == required)
    for group in [2, 14, 21, 24, 31, 33, 34, 71, 72, 107] {
      check(Fixture(auroraGroup: group).report(), [.aurora])
    }
    check(Fixture(auroraGroup: 22).report(), [.macOS])

    // Both groups share their own Data UUID. A local owner and complete
    // Preboot metadata still leave the recovery record and activation gaps.
    var incomplete = valid
    incomplete.evidence.users?.plist = ["Users": [Fixture.owner]]
    incomplete.evidence.hardwareProfile = nil
    let observed = incomplete.report()
    check(observed, [.key, .activation])
    precondition(Set(observed.issues) == required.union([.key, .activation]))
    check(
      Report.report(
        reviewed: valid.layout, current: valid.layout, installation: valid.installation),
      [.startup, .pairing, .account, .activation])

    // A retained partition alone cannot establish a paired Recovery.
    for (index, role) in [(1, Issue.macOS), (2, .aurora), (3, .system)] {
      expect(role) { $0.modify(index) { $0.removeAll { $0.roles == ["Recovery"] } } }
      expect(role) {
        $0.modify(index) {
          $0.append(
            WholeDiskVolume(uuid: id(200), name: "private", roles: ["Recovery"], group: nil))
        }
      }
      expect(.identities) {
        $0.modify(index) {
          $0[0] = WholeDiskVolume(uuid: id(11), name: "", roles: ["System"], group: nil)
        }
      }
    }
    expect(.identities) {
      $0.modify(3) {
        $0[0] = WholeDiskVolume(uuid: id(34), name: "", roles: ["Recovery"], group: nil)
      }
    }
    expect(.layout) { $0.modify(1) { $0.removeFirst() } }
    expect(.layout) { $0.modify(2) { $0.removeFirst() } }
    expect(.aurora) { $0.modify(2) { $0.remove(at: 2) } }
    var secondMacOS = valid
    secondMacOS.modify(2) {
      $0.append(WholeDiskVolume(uuid: id(35), name: "private", roles: ["Update"], group: nil))
    }
    check(secondMacOS.report(), [.aurora])
    let marked = secondMacOS.stores[2]
    secondMacOS.stores[2] = WholeDiskContainer(
      uuid: marked.uuid, reference: marked.reference, storeUUID: marked.storeUUID,
      volumes: marked.volumes, isStartupContainer: true)
    precondition(Set(secondMacOS.report().issues) == required)
    expect(.aurora) {
      $0.modify(2) {
        $0.append(WholeDiskVolume(uuid: id(200), name: "private", roles: ["System"], group: id(32)))
      }
    }
    expect(.aurora) {
      $0.modify(2) {
        $0[3] = WholeDiskVolume(
          uuid: id(34), name: "private", roles: ["Recovery", "Data"], group: nil)
      }
    }
    expect(.macOS) {
      $0.modify(1) {
        $0[3] = WholeDiskVolume(uuid: id(24), name: "private", roles: ["Recovery"], group: id(32))
      }
    }
    expect(.layout) {
      $0.modify(0) {
        $0.append(WholeDiskVolume(uuid: id(200), name: "private", roles: ["Recovery"], group: nil))
      }
    }
    expect(.system) { $0.parts.removeLast() }
    var missing = valid
    missing.stores.removeLast()
    check(missing.report(reviewed: valid.layout), [.system, .changed])
    expect(.system) { $0.stores.removeLast() }
    expect(.identities) { $0.stores.append($0.stores[3]) }
    expect(.identities) { $0.parts.append($0.parts[6]) }
    expect(.layout) {
      $0.parts[0] = WholeDiskPartition(
        identifier: "disk0s1", uuid: id(1), type: "Apple_APFS_ISC", offset: 1, size: .max)
    }
    var swapped = valid
    let paired = swapped.stores[2].volumes[3]
    let fallback = swapped.stores[3].volumes[0]
    swapped.modify(2) { $0[3] = fallback }
    swapped.modify(3) { $0[0] = paired }
    check(swapped.report(reviewed: valid.layout), [.changed, .system, .aurora])
    var moved = valid
    moved.parts[6] = WholeDiskPartition(
      identifier: "disk0s7", uuid: id(7), type: "Apple_APFS_Recovery", offset: 32768, size: 4096)
    check(moved.report(reviewed: valid.layout), [.changed, .system])

    var replaced = valid
    replaced.modify(1) {
      $0[3] = WholeDiskVolume(uuid: id(204), name: "private", roles: ["Recovery"], group: nil)
    }
    check(replaced.report(reviewed: valid.layout), [.changed])
    expect(.pairing) { $0.evidence.session?.inRecovery = false }
    expect(.pairing) { $0.evidence.session?.effectiveUID = 501 }
    expect(.pairing) {
      $0.evidence.session?.policy =
        valid.evidence.session?.policy.replacingOccurrences(
          of: id(32), with: id(22)) ?? ""
    }
    expect(.pairing) {
      $0.evidence.session?.policy =
        valid.evidence.session?.policy.replacingOccurrences(
          of: "one true recoveryOS", with: "ordinary recoveryOS") ?? ""
    }
    expect(.pairing) { $0.evidence.session?.policy += "\nPairing: Unpaired" }
    expect(.pairing) { $0.evidence.session?.policy += "\nVolume Group UUID (vuid): " + id(22) }
    expect(.pairing) {
      $0.evidence.session?.policy = "OS Type: one true recoveryOS\nUnrelated: Paired"
    }
    expect(.startup) { $0.evidence.defaultGroupUUID = id(22) }
    expect(.account) { $0.evidence.account?.phase = "prepared" }
    expect(.account) { $0.evidence.account?.dataUUID = id(22) }
    expect(.account) { $0.evidence.account?.prebootUUID = id(23) }
    expect(.account) { $0.evidence.account?.systemUUID = id(21) }
    expect(.account) { $0.evidence.account?.groupUUID = id(22) }
    expect(.metadata) { $0.evidence.account?.readiness = nil }
    expect(.metadata) {
      $0.evidence.account?.readiness = WholeDiskRecoveryReadiness(
        hasInstallMarker: false, hasSystemVersion: true, hasDisabledSystemVersion: false,
        missingPrebootFiles: ["private.plist"])
    }
    expect(.inventory) { $0.evidence.users?.dataUUID = id(22) }
    expect(.inventory) { $0.evidence.users?.plist = ["Users": [Fixture.owner, Fixture.owner]] }
    expect(.inventory) {
      var malformed = Fixture.owner
      malformed["VolumeOwner"] = 1
      $0.evidence.users?.plist = ["Users": [malformed, Fixture.key]]
    }
    expect(.owner) { $0.evidence.users?.plist = ["Users": [Fixture.key]] }
    var cloud = valid
    var cloudRecord = Fixture.key
    cloudRecord["APFSCryptoUserType"] = "iCloudRecovery"
    cloud.evidence.users?.plist = ["Users": [Fixture.owner, cloudRecord]]
    precondition(Set(cloud.report().issues) == required)
    expect(.key) {
      var other = Fixture.key
      other["APFSCryptoUserType"] = "InstitutionalRecovery"
      $0.evidence.users?.plist = ["Users": [Fixture.owner, other]]
    }
    expect(.activation) { $0.evidence.nvramKeys = nil }
    expect(.activation) { $0.evidence.nvramKeys = [] }
    expect(.activation) { $0.evidence.nvramKeys = ["private:fmm-mobileme-token-FMM"] }
    expect(.activation) { $0.evidence.hardwareProfile = [["_items": []]] }
    expect(.activation) { $0.evidence.hardwareProfile?.append([:]) }
    expect(.activation) {
      $0.evidence.hardwareProfile = [
        ["_items": [["activation_lock_status": "activation_lock_enabled"]]]
      ]
    }
    print("Recovery readiness fixtures passed. The macOS removal hold remains in place.")
  }
}
