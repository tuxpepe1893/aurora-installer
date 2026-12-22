import Foundation

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

// Pure checks for the fresh payload contract and Stage 1 fill, runnable on
// Linux and macOS without a Mac or a disk image.

func metadata(
  package: String = "payload.zip", firmware: String = "27.2",
  board: String = "j700ap", executeWindow: Bool = true
) -> Data {
  let confined = executeWindow ? ["esp/m1n1/boot-ctxr-\("j700").bin"] : []
  let value: [String: Any] = [
    "os_list": [
      [
        "omarchy_target": "apple-silicon-full-os",
        "name": "Aurora Test",
        "package": package,
        "icon": "aurora-volume.icns",
        "layout_kind": "alarm-btrfs-v1",
        "installation_profile": "omarchy-hyprland",
        "recovery_gui": "omarchy-native-v1",
        "boot_object": "aura.bin",
        "next_object": "m1n1/boot.bin",
        "partitions": [
          [
            "name": "EFI", "type": "EFI", "size": "500M", "format": "fat",
            "source": "esp", "copy_firmware": true, "copy_installer_data": true,
            "volume_id": "0x4f4d5801",
          ],
          ["name": "Boot", "type": "Linux", "size": "1G", "image": "boot.img"],
          [
            "name": "Root", "type": "Linux", "size": "30G", "image": "root.img",
            "expand": true,
          ],
        ],
        "aurora_stage1": [
          "kind": "common-raw-v1", "qualified_machines": [board: [firmware]],
        ],
        "aurora_stage2": [
          "kind": "board-file-v1", "board_members": [board: "esp/m1n1/boot-j700.bin"],
        ],
        "aurora_macho_boot": [
          "kind": "padded-ctxr-v1", "stage1_member": "esp/aurora/stage1.macho",
          "confined_members": confined,
        ],
      ]
    ]
  ]
  return try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
}

func syntheticStage1() -> Data {
  let magic = Data("AURORA-S1-CFG01\0".utf8)
  var image = Data("head".utf8)
  image.append(magic)
  image.append(Data([1, 0, 0, 0]))
  image.append(Data(repeating: 0, count: 236))
  image.append(Data(repeating: 0, count: 4))
  image.append(Data("STACKBOT".utf8))
  return image
}

@main struct FreshPayloadCheck {
  static func main() throws {
    let parsed = try FreshPayloadTemplate.parse(
      metadata: metadata(), payloadName: "payload.zip", deviceIdentifier: "apple,j700",
      firmware: "27.2", chipID: 0x8132)
    precondition(parsed.executeWindow, "M4 chip should use the execute window")
    precondition(parsed.board == "j700ap" && parsed.boardWithoutAP == "j700")
    precondition(parsed.stage2 == "esp/m1n1/boot-j700.bin")
    precondition(parsed.declaredConfined == ["esp/m1n1/boot-ctxr-j700.bin"])
    precondition(parsed.commonStage1 && parsed.declaredMachO)
    let m3 = try FreshPayloadTemplate.parse(
      metadata: metadata(executeWindow: false), payloadName: "payload.zip",
      deviceIdentifier: "apple,j700", firmware: "27.2", chipID: 0x8112)
    precondition(!m3.executeWindow)
    func refuses(_ label: String, _ body: () throws -> Void) {
      do {
        try body()
        fatalError("\(label) unexpectedly accepted")
      } catch {}
    }
    // The boot object is this Mac's chip's: a request may leave it out, but
    // can't name another chip or the other boot object.
    let named: [String: Any] = [
      "disk": "disk0", "stubBytes": 5_999_951_872, "espBytes": 524_288_000,
      "bootBytes": 2_147_483_648, "rootMinimumBytes": 34_359_738_368, "label": "Aurora",
      "payload": ["source": "/p", "size": 1, "sha256": String(repeating: "a", count: 64)],
      "metadata": ["source": "/m", "size": 1, "sha256": String(repeating: "b", count: 64)],
      "boot": ["source": "/b", "size": 1, "sha256": String(repeating: "c", count: 64)],
      "root": ["source": "/r", "size": 1, "sha256": String(repeating: "d", count: 64)],
      "deviceIdentifier": "apple,j700", "firmware": "27.2",
    ]
    func requestChip(_ extra: [String: Any], chip: UInt64?) -> UInt64? {
      FreshPayloadRequest.parse(
        named.merging(extra) { $1 }, vendorDirectory: nil, chipID: chip)?.request.chipID
    }
    if requestChip([:], chip: 0x8103) != nil {
      precondition(requestChip([:], chip: nil) == nil, "a request alone must say its boot object")
      precondition(requestChip([:], chip: 0x8132) == 0x8132, "the Mac's chip decides")
      precondition(requestChip(["executeWindow": false], chip: 0x8103) == 0x8103)
      precondition(
        requestChip(["executeWindow": true], chip: 0x8103) == nil, "wrong execute window")
      precondition(
        requestChip(["executeWindow": false], chip: 0x8132) == nil, "wrong execute window")
      precondition(requestChip(["chipID": 0x8132], chip: 0x8103) == nil, "another chip")
      precondition(requestChip(["chipID": 0x8103], chip: 0x8103) == 0x8103)
    } else {
      fatalError("the request fixture no longer parses")
    }
    refuses("wrong package") {
      _ = try FreshPayloadTemplate.parse(
        metadata: metadata(package: "other.zip"), payloadName: "payload.zip",
        deviceIdentifier: "apple,j700", firmware: "27.2", chipID: 0x8132)
    }
    refuses("wrong firmware") {
      _ = try FreshPayloadTemplate.parse(
        metadata: metadata(firmware: "26.6.2"), payloadName: "payload.zip",
        deviceIdentifier: "apple,j700", firmware: "27.2", chipID: 0x8132)
    }
    refuses("wrong board") {
      _ = try FreshPayloadTemplate.parse(
        metadata: metadata(), payloadName: "payload.zip", deviceIdentifier: "apple,j413",
        firmware: "27.2", chipID: 0x8132)
    }
    let raw = syntheticStage1()
    let uuid = "11111111-2222-4333-8444-555555555555"
    let filled = try FreshStage1.fill(
      raw, uuid: uuid, path: "m1n1/boot-ctxr.bin", windowMilliseconds: 0)
    precondition(filled != raw)
    let configuration = try Stage1Configuration.read(filled)
    precondition(configuration.espUUID == uuid)
    precondition(configuration.stage2Path == "m1n1/boot-ctxr.bin")
    let refilled = try FreshStage1.fill(
      raw, uuid: uuid, path: "m1n1/boot-ctxr.bin", windowMilliseconds: 0)
    precondition(refilled == filled)
    refuses("wrong uuid") {
      _ = try FreshStage1.fill(
        raw, uuid: "not-a-uuid", path: "m1n1/boot.bin", windowMilliseconds: 0)
    }
    refuses("wrong trailer") {
      _ = try FreshStage1.fill(
        raw.dropLast() + Data("BAD".utf8), uuid: uuid, path: "m1n1/boot.bin", windowMilliseconds: 0)
    }
    let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
      "aurora-fresh-writer-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }
    let writer = try FreshPayloadInstall.Writer(root: tempRoot, owner: geteuid())
    let relative = "Aurora Installer.app/Contents/MacOS/OmarchyRecovery"
    let parent = tempRoot.appendingPathComponent(
      "Aurora Installer.app/Contents/MacOS", isDirectory: true)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let original = Data("partial".utf8)
    func temporary(_ mode: Int) throws -> URL {
      let url = parent.appendingPathComponent(".aurora-fresh-" + UUID().uuidString.lowercased())
      try original.write(to: url)
      try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
      return url
    }
    let unrelated = [
      "notes", "b0d4e237-0a53-4205-ba32-4ede23fbf302.bak",
      "28B710C6-A42E-4A65-B5C8-3717A868E269", "714b2b7e-b589-11ef-b97d-acde48001122",
    ].map { parent.appendingPathComponent(".aurora-fresh-" + $0) }
    for file in unrelated { try original.write(to: file) }
    let stale = try temporary(0o600)
    _ = try writer.write(relative, data: Data("recovery".utf8), mode: 0o755)
    precondition(!FileManager.default.fileExists(atPath: stale.path), "stale temporary left")
    let output = tempRoot.appendingPathComponent(relative)
    func permissions(_ path: String) -> mode_t {
      var info = stat()
      precondition(lstat(path, &info) == 0)
      return info.st_mode & 0o777
    }
    precondition(permissions(output.path) == 0o755)
    let finalized = try temporary(0o755)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
    _ = try writer.write(relative, data: Data("recovery".utf8), mode: 0o755)
    precondition(permissions(output.path) == 0o755, "existing file mode was not repaired")
    precondition(!FileManager.default.fileExists(atPath: finalized.path))
    let esp = try FreshPayloadInstall.Writer(
      root: tempRoot, owner: geteuid() &+ 1, keepsOwnership: false)
    let fatTemporary = try temporary(0o777)
    _ = try esp.write(relative, data: Data("recovery".utf8))
    precondition(!FileManager.default.fileExists(atPath: fatTemporary.path))
    for target in [writer, esp] {
      let pending = try temporary(0o644)
      refuses("conflicting retry") { _ = try target.write(relative, data: original) }
      precondition(
        FileManager.default.contents(atPath: pending.path) == original,
        "conflicting destination must stop before cleanup")
      _ = try target.write(relative, data: Data("recovery".utf8), mode: 0o755)
      precondition(!FileManager.default.fileExists(atPath: pending.path))
      for file in unrelated {
        precondition(FileManager.default.contents(atPath: file.path) == original)
      }
    }
    let protected = try temporary(0o600)
    let protectedPath = "Aurora Installer.app/Contents/MacOS/" + protected.lastPathComponent
    refuses("destination mistaken for temporary") {
      _ = try writer.write(protectedPath, data: Data("different".utf8))
    }
    let other = try FreshPayloadInstall.Writer(root: tempRoot, owner: geteuid() &+ 1)
    let newFile = relative + ".new"
    refuses("foreign owner") { _ = try other.write(newFile, data: original) }
    try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: protected.path)
    refuses("unexpected mode") { _ = try writer.write(newFile, data: original) }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: protected.path)
    try FileManager.default.linkItem(at: protected, to: tempRoot.appendingPathComponent("alias"))
    refuses("multiple links") { _ = try writer.write(newFile, data: original) }
    precondition(FileManager.default.contents(atPath: protected.path) == original)
    print("fresh-payload: all checks passed")
  }
}
