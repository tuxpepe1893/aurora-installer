// SPDX-License-Identifier: MIT
// Only the test double opens outputs, all regular files in an exclusive test directory.
import Foundation
import Glibc

private func require(_ passed: Bool, line: Int = #line) {
  if !passed {
    print("Recovery replay stopped at line \(line)")
    exit(1)
  }
}

private func makePart(_ index: Int, kind: String, start: Int, size: Int) -> Partition {
  let id = Bytes(fixtureID(index).utf8)
  return Partition(name: "disk0s" + String(index), id: id, kind: kind, start: start, bytes: size)
}

@main struct PickerReplay {
  static func main() {
    require(geteuid() != 0)
    require(safePower(Bytes("Now drawing from 'AC Power'\n -InternalBattery-0 30%; charging".utf8)))
    for bad in [
      "'AC Power' 29%", "'AC Power' 99%; discharging", "'Battery Power' 90%",
      "'AC Power' 40% 70%", "'AC Power' 101%", "'AC Power'",
    ] {
      require(!safePower(Bytes(bad.utf8)))
    }
    require(
      externalVolume("/Volumes/AURORA_KDE/Install Aurora Fedora.app") == "/Volumes/AURORA_KDE")
    for bad in [
      "/Install Aurora Fedora.app", "/Volumes/../Install Aurora Fedora.app",
      "/Volumes/KDE/path/Install Aurora Fedora.app", "/Volumes/KDE/Other.app",
    ] {
      require(externalVolume(bad) == nil)
    }
    require(
      recoveryPaired(Bytes("Current OS environment: one true recoveryOS\nPairing: Paired".utf8)))
    for policy in [
      "OS Type: macOS\nPairing: Paired", "OS Type: one true recoveryOS\nPairing: Not Paired",
      "OS Type: one true recoveryOS\nCurrent OS environment: macOS\nPairing: Paired",
    ] {
      require(!recoveryPaired(Bytes(policy.utf8)))
    }
    let mib = 1 << 20
    let gib = 1 << 30
    var parts: [Partition] = []
    var at = 6 * 4096
    let kinds = [
      "Apple_APFS_ISC", "Apple_APFS", "Apple_APFS", "EFI", "Linux Filesystem",
      "Linux Filesystem", "Apple_APFS_Recovery",
    ]
    let sizes = [
      500 * mib, 101_064_310_784, 2_499_805_184, 500 * mib, 2 * gib, 32 * gib, 5_368_664_064,
    ]
    for i in sizes.indices {
      parts.append(makePart(i + 1, kind: kinds[i], start: at, size: sizes[i]))
      at += sizes[i]
    }
    let disk = Layout(device: "disk0", size: at + 5 * 4096, parts: parts)
    let plan = ResetPlan(disk, sizes: [gib, 14 * gib])!
    require(plan.root.end == plan.recovery.start)
    require(ResetPlan(disk, sizes: [gib, 32 * gib]) == nil)
    for i in parts.indices {
      var changed = parts
      changed[i] = makePart(i + 1, kind: "Other", start: parts[i].start, size: parts[i].bytes)
      let other = Layout(device: "disk0", size: disk.size, parts: changed)
      require(!disk.matches(other) && ResetPlan(other, sizes: [gib, 14 * gib]) == nil)
    }
    var btrfs = Bytes(repeating: 0, count: 17 * 4096)
    btrfs.replaceSubrange(0x10040..<0x10048, with: "_BHRfS_M".utf8)
    btrfs[0x10088] = 1
    require(linuxHeader(btrfs, boot: false))
    btrfs[0x10088] = 2
    require(!linuxHeader(btrfs, boot: false) && !linuxHeader(btrfs, boot: true))
    let args = CommandLine.arguments
    if args.count == 3, args[1] == "--reports" {
      require(checkReports(args[2]))
      print("PASS captured diskutil layout and APFS reports and changed-disk refusals")
      return
    }
    let fm = FileManager.default
    if args.count == 1 {
      let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try! fm.createDirectory(
        at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let old = fm.currentDirectoryPath
      require(fm.changeCurrentDirectoryPath(temp.path))
      simulate(
        disk, folder: ".", media: Images(fixture: "."), pin: Bytes(repeating: 1, count: 32),
        marker: [1, 2, 3], restore: false)
      require(fm.changeCurrentDirectoryPath(old))
      try! fm.removeItem(at: temp)
      return
    }
    require(args.count == 5)
    let folder = URL(fileURLWithPath: args[1]).standardizedFileURL.path
    let index = fileBytes(folder + "/Images/index.bin", limit: 2 << 20)!
    require(hexText(digest(index)) == Bytes(args[2].utf8))
    let images = Images(folder + "/Images", expected: digest(index))!
    require(Images(folder + "/Images", expected: Bytes(repeating: 0, count: 32)) == nil)
    let marker = fileBytes(args[3], limit: 4096)!
    let output = URL(fileURLWithPath: args[4])
    try! fm.createDirectory(
      at: output, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    require(fm.changeCurrentDirectoryPath(output.path))
    simulate(disk, folder: folder, media: images, pin: digest(index), marker: marker, restore: true)
  }
}
