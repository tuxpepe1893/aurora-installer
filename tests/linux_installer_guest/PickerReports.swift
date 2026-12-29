import CoreFoundation
// SPDX-License-Identifier: MIT
// Only the Linux replay harness links swift-corelibs-foundation.
import Foundation

struct Report {
  var object: [String: Any]
  init(_ dictionary: [String: Any]) { object = dictionary }
  init?(_ path: URL) {
    guard let data = try? Data(contentsOf: path),
      let dict = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any]
    else { return nil }
    object = dict
  }
  func integer(_ key: String) -> Int? { (object[key] as? NSNumber)?.intValue }
  func has(_ key: String) -> Bool { object[key] != nil }
  func field(_ key: String) -> Report? { (object[key] as? [String: Any]).map(Report.init) }
  func boolean(_ key: String) -> Bool? {
    guard let value = object[key] as? NSNumber,
      CFGetTypeID(value) == CFBooleanGetTypeID()
    else { return nil }
    return value.boolValue
  }
  func string(_ key: String) -> String? { object[key] as? String }
  func strings(_ key: String) -> [String]? { object[key] as? [String] }
  func rows(_ key: String) -> [Report]? { (object[key] as? [[String: Any]])?.map(Report.init) }
}

func jsonReport(_ bytes: Bytes) -> Report? {
  guard let object = try? JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any]
  else { return nil }
  return Report(object)
}

func checkReports(_ folder: String) -> Bool {
  let base = URL(fileURLWithPath: folder)
  func load(_ name: String) -> Report? { Report(base.appendingPathComponent(name + ".plist")) }
  func lookup(_ device: String) -> Report? { load("info/" + device) }
  guard let list = load("list"), let apfs = load("apfs-list"),
    let groups = load("apfs-volumegroups"),
    let layout = list.internalLayout(lookup), layout.parts.count == 7,
    let startup = layout.parts.first(where: { $0.name == "disk0s3" }),
    let recovery = layout.parts.last,
    let plan = ResetPlan(layout, sizes: [1 << 30, 14 << 30]),
    let pair = Startup(plan, apfs: apfs, groups: groups, selected: "/dev/disk2s2"),
    let system = lookup("disk2s2"), pair.bound(system),
    lookup("disk0s4")?.equals("VolumeName", pair.espLabel) == true,
    Startup(plan, apfs: apfs, groups: groups, selected: "/dev/disk4s1") == nil,
    pairedGroup(startup: startup, recovery: recovery, apfs: apfs, groups: groups) != nil,
    pairedGroup(startup: recovery, recovery: startup, apfs: apfs, groups: groups) == nil,
    pairedGroup(startup: startup, recovery: recovery, apfs: apfs, groups: list) == nil,
    list.internalLayout({ $0 == "disk0s4" ? nil : lookup($0) }) == nil
  else { return false }
  for (field, invalid) in [
    ("ParentWholeDisk", "disk1" as Any), ("DiskUUID", "00000000-0000-0000-0000-000000000000"),
    ("DeviceBlockSize", 512), ("Internal", false), ("SolidState", false), ("BusProtocol", "USB"),
    ("Writable", false), ("PartitionMapPartitionOffset", 1), ("DeviceNode", "/dev/disk0"),
    ("Size", 1), ("Content", "EFI"), ("WholeDisk", true),
  ] {
    let bad = list.internalLayout { device in
      var report = lookup(device)
      if device == startup.name { report?.object[field] = invalid }
      return report
    }
    if bad != nil { return false }
  }
  return true
}
