// SPDX-License-Identifier: MIT
// Linux test double for Darwin and AppKit. No diskutil calls or device access.
// All files are regular fixtures created in a private, exclusive directory.
import Foundation
import Glibc

func fixtureID(_ n: Int) -> String { String(format: "dec01222-abcd-4fff-beef-%012x", n) }
private let sys = "System"
private let efi = "ESP"
private let roles = ["Data", "System", "Preboot", "Recovery"]
private let group = fixtureID(43)

private struct Machine {
  let scenario: String
  let layout: Layout
  let pin: Bytes
  var espMode = 0
  var systemWritable = false
  var accepted = false
  var opens: [String] = []
  var message = ""
  var counter = 80

  func device(_ name: String, _ part: Partition? = nil) -> [String: Any] {
    let mounted = name == "disk0s4" && espMode != 0
    var result: [String: Any] = [
      "DeviceIdentifier": name, "DeviceNode": "/dev/" + name, "ParentWholeDisk": "disk0",
      "WholeDisk": part == nil, "Internal": true, "Removable": false,
      "DeviceBlockSize": 4096, "SolidState": true, "WritableMedia": true,
      "Writable": !mounted || espMode == 2, "WritableVolume": mounted && espMode == 2,
      "BusProtocol": "Apple Fabric", "Size": part?.bytes ?? layout.size,
      "TotalSize": part?.bytes ?? layout.size,
      "Content": part?.kind ?? "GUID_partition_scheme", "FilesystemType": "msdos",
      "VolumeName": "EFI - OMARC", "MountPoint": mounted ? efi : "",
      "FreeSpace": scenario == "full" ? 0 : 300 << 20,
    ]
    if let p = part {
      result["DiskUUID"] = utf8(p.id)
      result["PartitionMapPartition"] = true
      result["PartitionMapPartitionOffset"] = p.start
      if name == "disk0s6" {
        if scenario == "changed" && accepted { result["DiskUUID"] = group }
        if scenario == "automounted" { result["MountPoint"] = "/Volumes/Other" }
      }
    }
    return result
  }
}

private var host: Machine!
func publishedDigest() -> Bytes { host.pin }
func validMountPath(_ path: String) -> Bool { [sys, efi].contains(path) }
func defaultVolume() -> String? {
  host.scenario == "wrongDefault" ? "/dev/disk4s1" : "/dev/disk2s2"
}
func newIdentifier() -> Bytes? {
  host.counter += 1
  return Bytes(fixtureID(host.counter).utf8)
}

func commandBytes(_ path: String, _ args: [String], diagnostics: Bool = false) -> Bytes? {
  switch path {
  case "/usr/sbin/sysctl":
    precondition(args == ["-n", "hw.model"])
    return Bytes((host.scenario == "model" ? "Mac16,13\n" : "MacBookAir10,1\n").utf8)
  case "/usr/bin/pmset":
    precondition(args == ["-g", "batt"])
    let low = host.scenario == "low" || (host.scenario == "lostPower" && host.accepted)
    return Bytes((low ? "'Battery Power' 19%" : "'AC Power' 75%").utf8)
  case "/usr/bin/bputil":
    precondition(args == ["-d", "-v", group] && diagnostics)
    return Bytes(
      ("OS Type: one true recoveryOS\nPairing: "
        + (host.scenario == "unpaired" ? "Unpaired" : "Paired")).utf8)
  default: fatalError("unexpected command")
  }
}

func diskReport(_ args: [String]) -> Report? {
  let parts = host.layout.parts
  if args == ["list", "-plist", "internal", "physical"] {
    var top = host.device("disk0")
    top["Partitions"] = parts.map { host.device($0.name, $0) }
    return Report(["AllDisksAndPartitions": [top]])
  }
  if args == ["apfs", "list", "-plist"] {
    func container(_ n: Int, _ store: Partition, _ labels: [String]) -> [String: Any] {
      let volumes: [[String: Any]] = labels.enumerated().map { i, role in
        [
          "Roles": [role], "DeviceIdentifier": "disk\(n)s\(i+1)",
          "APFSVolumeUUID": fixtureID(n * 10 + i),
          "Name": "Omarchy", "Locked": false, "CryptoMigrationOn": false,
        ]
      }
      return [
        "ContainerReference": "disk\(n)", "APFSContainerUUID": fixtureID(n + 40),
        "CapacityCeiling": store.bytes, "CapacityFree": 256 << 20,
        "PhysicalStores": [
          [
            "DeviceIdentifier": store.name, "DiskUUID": utf8(store.id),
            "Size": store.bytes,
          ]
        ], "Volumes": volumes,
      ]
    }
    return Report([
      "Containers": [container(2, parts[2], roles), container(3, parts[6], ["Recovery"])]
    ])
  }
  if args == ["apfs", "listVolumeGroups", "-plist"] {
    let pair = (0...1).map {
      [
        "DeviceIdentifier": "disk2s\($0 + 1)", "Role": roles[$0],
        "DiskUUID": fixtureID(20 + $0),
      ]
    }
    return Report([
      "Containers": [
        [
          "ContainerReference": "disk2", "APFSContainerUUID": fixtureID(42),
          "VolumeGroups": [["APFSVolumeGroupUUID": group, "Volumes": pair]],
        ]
      ]
    ])
  }
  if args == ["apfs", "listUsers", "-plist", fixtureID(20)] {
    let owner: [String: Any] = [
      "APFSCryptoUserUUID": fixtureID(45), "VolumeOwner": host.scenario != "noOwner",
      "APFSCryptoUserType": host.scenario == "key" ? "PersonalRecovery" : "LocalOpenDirectory",
    ]
    return Report(["Users": host.scenario == "duplicate" ? [owner, owner] : [owner]])
  }
  precondition(args.count == 3 && args.prefix(2) == ["info", "-plist"])
  let name = args[2]
  if name == "disk0" { return Report(host.device(name)) }
  if name == efi { return Report(host.device("disk0s4", parts[3])) }
  if let part = parts.first(where: { $0.name == name }) { return Report(host.device(name, part)) }
  if [sys, "disk2s2", fixtureID(20)].contains(name) {
    return Report([
      "DeviceIdentifier": "disk2s2", "VolumeName": "Omarchy", "MountPoint": sys,
      "FilesystemType": "apfs", "APFSContainerReference": "disk2", "APFSVolumeGroupID": group,
      "VolumeUUID": name == fixtureID(20) ? name : fixtureID(21),
      "Internal": true, "WritableVolume": host.systemWritable,
    ])
  }
  precondition(!name.starts(with: "disk"))
  return Report([
    "MountPoint": name, "Internal": host.scenario == "internalUSB",
    "BusProtocol": "USB", "VolumeName": "AURORA_KDE", "Content": "Microsoft Basic Data",
    "FilesystemType": "msdos", "WholeDisk": false,
    "DiskUUID": host.scenario == "swappedUSB" && host.accepted ? group : fixtureID(71),
  ])
}

func diskCommand(_ args: [String]) -> Bool {
  if args == ["unmount", "disk0s4"] {
    precondition(host.espMode != 0)
    host.espMode = 0
    return true
  }
  precondition(host.espMode == 0)
  if args == ["mount", "readOnly", "nobrowse", "disk0s4"] {
    host.espMode = 1
  } else {
    precondition(host.accepted && args == ["mount", "nobrowse", "disk0s4"])
    host.espMode = 2
  }
  return true
}

func changeSystemMount(_ path: String, writable: Bool) -> Bool {
  precondition(path == sys && host.accepted)
  host.systemWritable = writable
  return true
}

func nodeType(_ path: String) -> Int {
  var st = stat()
  guard lstat(path, &st) == 0 else { return errno == ENOENT ? 0 : -1 }
  switch st.st_mode & 0xf000 {
  case 0x4000: return 1
  case 0x8000: return st.st_nlink == 1 ? 2 : -1
  default: return -1
  }
}

func children(_ path: String) -> [String]? {
  try? FileManager.default.contentsOfDirectory(atPath: path)
}
func fileDigest(_ path: String) -> Bytes? { fileBytes(path, limit: 32 << 20).map(digest) }

func createFile(_ path: String, executable: Bool) -> Int32 {
  precondition(host.accepted && host.systemWritable && host.espMode == 2)
  return Glibc.open(path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, executable ? 0o755 : 0o644)
}

@_extern(c, "renameat2") private func renameAt(
  _ a: Int32, _ from: UnsafePointer<CChar>,
  _ b: Int32, _ to: UnsafePointer<CChar>, _ flags: UInt32
) -> Int32
func exchangeApps(_ source: String, _ destination: String, replacing: Bool) -> Bool {
  precondition(host.accepted && host.systemWritable)
  return source.withCString { a in
    destination.withCString { b in renameAt(-100, a, -100, b, replacing ? 2 : 1) == 0 }
  }
}

func verifyApplication(_ path: String, team: String) -> Bool {
  // Apple signature verification remains a physical Recovery test.
  return host.scenario != "signature" && team.utf8.count == 10 && nodeType(path) == 1
}

func openPartition(_ part: Partition, plan: ResetPlan, write: Bool) -> Int32? {
  precondition(host.layout.matches(plan.disk))
  if write {
    precondition(host.accepted && host.espMode == 2 && host.systemWritable)
    precondition(plan.targets.contains(where: { $0.matches(part) }))
    host.opens.append(part.name)
  }
  let name: String
  switch part.name {
  case "disk0s4":
    precondition(!write && host.espMode == 0)
    name = "header.fat"
  case "disk0s5": name = "boot.img"
  case "disk0s6": name = "root.img"
  default: fatalError("wrong extent")
  }
  precondition(nodeType(name) == 2)
  let fd = Glibc.open(name, (write ? O_RDWR : O_RDONLY) | O_NOFOLLOW)
  return fd < 0 ? nil : fd
}

func ask(_ title: String, _ body: String, _ choices: [String]) -> Int {
  precondition(choices == ["Quit", "Check Only", "Review Erase"])
  return host.scenario == "quit" ? 0 : host.scenario == "check" ? 1 : 2
}

func confirm(_ title: String, _ body: String, _ phrase: String) -> Bool {
  precondition(phrase.hasPrefix("ERASE ") && phrase.count == 12 && body.contains(phrase))
  precondition(body.contains("disk0s5") && body.contains("disk0s6") && host.espMode == 0)
  host.accepted = host.scenario != "cancel"
  return host.accepted
}

func notice(_ title: String, _ body: String) { host.message = title }
func restartAfterInstall() -> Bool {
  precondition(
    host.accepted && host.opens == ["disk0s5", "disk0s6"] && host.espMode == 0
      && !host.systemWritable)
  return false
}
struct Progress {
  init(_ title: String) { print(title) }
  func update(_ value: Int, _ total: Int) { precondition((0...total).contains(value)) }
  func close() {}
}

private func fixtureFiles(_ layout: Layout, media: Images, marker: Bytes) {
  func put(_ path: String, _ bytes: Bytes, capacity: Int? = nil) {
    let url = URL(fileURLWithPath: path)
    try! FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let fd = Glibc.open(path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
    precondition(fd >= 0)
    precondition(
      bytes.withUnsafeBytes { Glibc.write(fd, $0.baseAddress!, $0.count) } == bytes.count)
    if let capacity {
      precondition(ftruncate(fd, capacity) == 0)
      var value: UInt8 = 0x53
      precondition(pwrite(fd, &value, 1, capacity - 1) == 1)
    }
    precondition(Glibc.close(fd) == 0)
  }
  func json(_ path: String, _ object: [String: Any]) {
    put(path, Bytes(try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])))
  }
  var data = Bytes(repeating: 0, count: 4096)
  data[0] = 0xeb
  data[12] = 16
  data[14] = 32
  data[16] = 2
  data[33] = 0xf4
  data[34] = 1
  data[36] = 128
  data[48] = 1
  data[50] = 6
  data[66] = 0x29
  data.replaceSubrange(67..<71, with: [0x44, 0x3b, 0x7d, 0x51])
  data.replaceSubrange(82..<90, with: "FAT32   ".utf8)
  data[510] = 0x55
  data[511] = 0xaa
  put("header.fat", data + Bytes(repeating: 0, count: 5 * 4096) + data)
  var boot = Bytes(repeating: 0, count: 17 * 4096)
  boot[0x438] = 0x53
  boot[0x439] = 0xef
  put("boot.img", boot, capacity: layout.parts[4].bytes)
  put("root.img", [0x4c, 0x55, 0x4b, 0x53, 0xba, 0xbe, 0, 2], capacity: layout.parts[5].bytes)
  let rec = sys + "/Aurora/Recovery"
  let input = rec + "/InstallData"
  let assets = input + "/AuraPayloads/"
  let target = [
    "volumeName": "Omarchy", "systemUUID": fixtureID(21), "groupUUID": group,
    "prebootUUID": fixtureID(22),
  ]
  var config: [String: Any] = target
  config["schema"] = 2
  config["espUUID"] = fixtureID(4)
  config["bootMode"] = "macho-standard"
  config["stage2Path"] = "m1n1/boot.bin"
  config["bootstrap"] = NSNull()
  json(input + "/install-config.json", config)
  var owner = target
  owner["dataUUID"] = fixtureID(20)
  json(
    rec + "/account-target.json",
    [
      "schema": 1, "phase": "finalized", "target": owner,
      "username": "fixture", "generatedUID": fixtureID(45),
    ])
  put(sys + "/aura", [1])
  put(sys + "/" + recoveryExecutable, [2])
  var fields = Bytes(repeating: 0, count: 240)
  fields[0] = 1
  fields.replaceSubrange(8..<44, with: fixtureID(4).utf8)
  let path = Bytes(";m1n1/boot.bin".utf8)
  fields.replaceSubrange(48..<(48 + path.count), with: path)
  var crc: UInt32 = 0xffff_ffff
  for byte in fields {
    crc ^= UInt32(byte)
    for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xedb8_8320) }
  }
  let first = Bytes("AURORA-S1-CFG01\u{0}".utf8) + fields + withUnsafeBytes(of: ~crc) { Bytes($0) }
  let second: Bytes = [6, 7, 8]
  let records = [
    "macho/aura-boot.macho": first, "raw/boot.bin": second, "vendorfw/firmware.cpio": marker,
    "vendorfw/firmware.tar": [1, 2], "vendorfw/manifest.txt": [3, 4],
  ]
  var inventory: [String: Any] = [:]
  for (file, bytes) in records {
    put(assets + file, bytes)
    inventory[file] = ["sha256": utf8(hexText(digest(bytes))), "bytes": bytes.count]
    if file.hasPrefix("vendorfw/") { put(efi + "/" + file, bytes) }
  }
  json(
    assets + "manifest.json",
    [
      "schema": 2, "defaultMode": "macho-standard",
      "modes": ["macho-standard": ["espPath": "m1n1/boot.bin"]], "files": inventory,
    ])
  json(
    rec + "/State/installation.json",
    [
      "schema": 1, "status": "installed", "mode": "macho-standard",
      "stage2Path": "m1n1/boot.bin", "stage1SHA256": utf8(hexText(digest(first))),
      "stage2SHA256": utf8(hexText(digest(second))),
    ])
  put(efi + "/m1n1/boot.bin", second)
  put(efi + "/EFI/BOOT/BOOTAA64.EFI", [9])
  put(efi + "/aurora/install-ids", [1])
  put(efi + "/aurora/grub-" + utf8(media.bootID) + ".env", [1])
  put(efi + "/omarchy/install.conf", Bytes("encrypt=0\n".utf8))
}

extension Images {
  init(fixture: String) {
    folder = fixture
    sizes = [1 << 30, 14 << 30]
    originalSerial = Bytes("6924-7B55".utf8)
    bootID = Bytes(fixtureID(51).utf8)
    rootID = Bytes(fixtureID(52).utf8)
    team = "ABCDEFGHIJ"
    assets = []
    pieces = []
  }
}

func simulate(
  _ layout: Layout, folder: String, media: Images, pin: Bytes, marker: Bytes, restore: Bool
) {
  fixtureFiles(layout, media: media, marker: marker)
  func reset(_ name: String) { host = Machine(scenario: name, layout: layout, pin: pin) }
  func safe(_ name: String) {
    reset(name)
    let initial = ["model", "internalUSB", "quit"].contains(name)
    if initial {
      startInstaller(folder)
    } else {
      reviewInstallation(
        media, folder: folder, usb: Bytes(fixtureID(71).utf8), review: name != "check")
    }
    precondition(host.opens.isEmpty && host.espMode == 0 && !host.systemWritable, name)
    if name == "check" { precondition(host.message == "USB and Mac checks passed", host.message) }
    if name == "cancel" || name == "quit" { precondition(host.message.isEmpty) }
    if ["changed", "swappedUSB", "lostPower"].contains(name) {
      precondition(host.accepted && host.message == "The reviewed configuration changed")
    } else {
      precondition(!host.accepted, name)
    }
  }
  for name in [
    "model", "internalUSB", "quit", "unpaired", "wrongDefault", "low", "changed",
    "lostPower", "swappedUSB", "automounted", "full", "signature", "noOwner", "key",
    "duplicate", "check", "cancel",
  ] { safe(name) }
  let fm = FileManager.default
  for path in [
    "ESP/m1n1/boot.bin.next", "ESP/aurora/sep-os-identity", "ESP/aurora/secboot/stage2.key",
    "ESP/aurora/secboot/policy", "System/Aurora/Recovery/State/installation.pending.json",
    "System/.IAPhysicalMedia",
  ] {
    try! fm.createDirectory(
      at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data("ENFORCE=on\n".utf8).write(
      to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    safe("pending")
    try! fm.removeItem(atPath: path)
  }
  try! fm.createSymbolicLink(atPath: "ESP/EFI/fedora", withDestinationPath: "../../System")
  precondition(!validParents("ESP", "EFI/fedora/grub.cfg", create: true))
  try! fm.removeItem(atPath: "ESP/EFI/fedora")
  print(
    "PASS cancellation, ownership, wrong target, power, policy, changed disk and pending operation refusals"
  )
  if !restore { return }
  reset("restore")
  startInstaller(folder)
  print(host.message)
  precondition(
    host.message == "Fedora and Aurora Recovery verified" && host.opens == ["disk0s5", "disk0s6"])
  precondition(host.espMode == 0 && !host.systemWritable)
  precondition(fileBytes(efi + "/vendorfw/firmware.cpio", limit: 4096) == marker)
  precondition(fileBytes(efi + "/aurora/install-ids", limit: 4096)!.starts(with: "format=1\n".utf8))
  print(
    "PASS full readback, GPT bindings, signed app payload, retained firmware and cleared Linux tails"
  )
}
