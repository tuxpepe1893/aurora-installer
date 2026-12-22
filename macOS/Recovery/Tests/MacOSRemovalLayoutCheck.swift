import Foundation

/// Replay only the four public diskutil captures tracked in aurora-installer.
@main struct MacOSRemovalLayoutCheck {
  static func main() throws {
    let root = URL(
      fileURLWithPath:
        "../Tests/AuroraAppleInstallerTrustCoreTests/Fixtures/m1-pro-2026-09-28",
      isDirectory: true)
    var stores = 0
    var grouped = 0
    for (name, count) in [
      ("legacy", 4), ("legacy-removed", 3), ("converged-before", 4), ("after-make-space", 3),
    ] {
      let fixture = root.appendingPathComponent(name)
      func plist(_ key: String) throws -> [String: Any] {
        let data = try Data(contentsOf: fixture.appendingPathComponent(key + ".plist"))
        return try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
      }
      let list = try plist("list")
      let disks = list["AllDisksAndPartitions"] as! [[String: Any]]
      let parts = disks[0]["Partitions"] as! [[String: Any]]
      var infos = [String: [String: Any]]()
      for p in parts {
        let id = p["DeviceIdentifier"] as! String
        precondition(id.range(of: #"^disk0s[1-9][0-9]*$"#, options: .regularExpression) != nil)
        infos[id] = try plist("info/" + id)
      }
      let size = (try plist("info/disk0")["Size"] as! NSNumber).uint64Value
      let apfs = try plist("apfs-list")
      let groups = try plist("apfs-volumegroups")
      var probes = 0
      let result = try WholeDiskLayout.parse(
        disk: "disk0", diskSize: size, list: list, infos: infos, apfs: apfs,
        groups: groups,
        checkStartupVolume: { _, _ in
          probes += 1
          return false
        })
      precondition(probes == 1 && result.containers.count == count)
      let source = apfs["Containers"] as! [[String: Any]]
      for c in result.containers {
        let row = source.first { $0["APFSContainerUUID"] as? String == c.uuid }!
        let physical = (row["PhysicalStores"] as! [[String: Any]])[0]
        precondition(physical["DiskUUID"] as? String == c.storeUUID)
        let roles = c.volumes.filter { $0.roles == ["Recovery"] }
        precondition(roles.count == 1 && roles[0].group == nil)
        let pair = c.volumes.filter { $0.roles == ["System"] || $0.roles == ["Data"] }
        if !pair.isEmpty {
          precondition(pair.count == 2 && pair[0].group != nil && pair[1].group == pair[0].group)
          grouped += 1
        }
        stores += 1
      }
    }
    precondition(stores == 14 && grouped == 6)
    print("PASS 4 public diskutil captures, 14 stores, 6 System/Data groups, 14 Recovery volumes")
  }
}
