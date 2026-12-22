import Foundation

// aurora-fresh-install: the disk stage of a fresh whole-disk installation,
// run as root in System Recovery (macOS's own Recovery lives in the container
// being deleted, and the stage refuses to run from it). It removes macOS and
// lays out
// [iSC][startup container][EFI][Boot][Root][System Recovery], writing the
// release's pinned boot and root images.
//
//   aurora-fresh-install --request REQUEST.json --journal PATH
//       --startup-request STARTUP.json --payload-request PAYLOAD.json
//       [--release-key PKCS8_PEM | --archive-key RAW_KEY] [--vendorfw-dir DIR]
//       [--dry-run]
//
// STARTUP and PAYLOAD are the request files aurora-fresh-startup and
// aurora-fresh-payload will be given. While the disk still holds macOS they
// are required: before macOS is deleted the stage checks, read-only, the
// restore image and its release key, the payload and metadata pins, and that
// both are for this Mac's chip, board and system firmware (read from the
// device tree and iSCPreboot, not from a request).
//
// REQUEST holds disk (the internal disk, e.g. disk0), stubBytes, espBytes,
// bootBytes, rootMinimumBytes, label, espLabel, espVolumeID and boot/root
// {source, size, sha256}: the values the release's signed metadata gives.
// The phrase is read from standard input. The journal is kept at PATH until
// the startup container exists, then on its volume as well, at
// Aurora/Recovery/State/fresh-whole-disk.json, which is where a run after a
// restart of recoveryOS finds it. Find My must be off.
// Exit 0 laid out (or dry run), 1 failed, 2 refused (nothing changed).

@main struct FreshWholeDiskInstallTool {
  static func main() {
    var args = Array(CommandLine.arguments.dropFirst())
    func value(_ flag: String) -> String? {
      guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
      let v = args[i + 1]
      args.removeSubrange(i...i + 1)
      return v
    }
    let dryRun = args.contains("--dry-run")
    args.removeAll { $0 == "--dry-run" }
    var tools = FreshWholeDiskTools()
    #if FRESH_WHOLE_DISK_TEST
      // Disk-image tests only: stand-in tools and an image file for disk0.
      if let dir = value("--test-tools"), let image = value("--test-image") {
        tools.diskutil = dir + "/diskutil"
        tools.newfsMSDOS = dir + "/newfs_msdos"
        tools.curl = dir + "/curl"
        tools.nvram = dir + "/nvram"
        tools.bputil = dir + "/bputil"
        tools.systemProfiler = dir + "/system_profiler"
        tools.mount = dir + "/mount"
        tools.device = { (image, $0.offset) }
      }
      let testHardware = value("--test-hardware")
      let skipPreflight = args.contains("--test-skip-preflight")
      args.removeAll { $0 == "--test-skip-preflight" }
    #endif
    let startupPath = value("--startup-request")
    let payloadPath = value("--payload-request")
    let releaseKeyPath = value("--release-key")
    let archiveKeyPath = value("--archive-key")
    let vendorDirectory = value("--vendorfw-dir")
    let usageText =
      "usage: aurora-fresh-install --request REQUEST.json --journal PATH "
      + "--startup-request STARTUP.json --payload-request PAYLOAD.json "
      + "[--release-key PEM | --archive-key PATH] [--vendorfw-dir DIR] [--dry-run]\n"
    guard let requestPath = value("--request"), let journal = value("--journal"), args.isEmpty,
      let data = FileManager.default.contents(atPath: requestPath),
      let r = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else {
      FileHandle.standardError.write(Data(usageText.utf8))
      exit(64)
    }
    guard (startupPath == nil) == (payloadPath == nil),
      releaseKeyPath == nil || archiveKeyPath == nil
    else {
      FileHandle.standardError.write(Data(usageText.utf8))
      exit(64)
    }
    func object(_ path: String) -> [String: Any]? {
      guard let data = FileManager.default.contents(atPath: path) else { return nil }
      return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    func key(_ path: String?, _ valid: (Data) -> Bool, _ what: String) -> Data? {
      guard let path else { return nil }
      guard let data = FileManager.default.contents(atPath: path), valid(data) else {
        FileHandle.standardError.write(
          Data("aurora-fresh-install: \(path) must be \(what)\n".utf8))
        exit(1)
      }
      return data
    }
    let releaseKey = key(releaseKeyPath, { !$0.isEmpty && $0.count <= 16384 }, "a release key")
    let archiveKey = key(archiveKeyPath, { $0.count == 32 }, "a 32-byte archive key")
    // Every value comes from the release's metadata; a missing or negative
    // one is 0, which the planner refuses.
    func n(_ v: Any?) -> UInt64 {
      guard let x = v as? NSNumber, x.int64Value > 0 else { return 0 }
      return x.uint64Value
    }
    guard let disk = r["disk"] as? String, let label = r["label"] as? String, !label.isEmpty,
      let espLabel = r["espLabel"] as? String, !espLabel.isEmpty
    else {
      FileHandle.standardError.write(Data("The request needs disk, label and espLabel.\n".utf8))
      exit(64)
    }
    func image(_ v: Any?) -> FreshWholeDiskImage {
      let d = v as? [String: Any] ?? [:]
      return FreshWholeDiskImage(
        source: d["source"] as? String ?? "", size: n(d["size"]),
        sha256: d["sha256"] as? String ?? "")
    }
    let request = FreshWholeDiskRequest(
      stubBytes: n(r["stubBytes"]), espBytes: n(r["espBytes"]), bootBytes: n(r["bootBytes"]),
      rootMinimumBytes: n(r["rootMinimumBytes"]), label: label)
    func say(_ s: String) { print(s) }
    do {
      // This Mac, from its own firmware. A disk-image test names it instead.
      func hardware() throws -> FreshHardwareIdentity {
        #if FRESH_WHOLE_DISK_TEST
          if let path = testHardware {
            return try FreshHardware.parse(FileManager.default.contents(atPath: path) ?? Data())
          }
        #endif
        return try FreshHardware.live()
      }
      var preflight: ((FreshWholeDiskPlan, WholeDiskLayout) throws -> Void)?
      if let startupPath, let payloadPath {
        preflight = { plan, layout in
          let identity = try hardware()
          guard let startupObject = object(startupPath),
            let startup = FreshStartupRequest.parse(startupObject), startup.disk == disk,
            let payloadObject = object(payloadPath),
            let payload = FreshPayloadRequest.parse(
              payloadObject, vendorDirectory: vendorDirectory, chipID: identity.chipID),
            payload.disk == disk
          else {
            throw FreshWholeDiskRefusal(
              message:
                "The startup-container or payload request is unreadable, incomplete or for another disk. Nothing was changed."
            )
          }
          // Keep both the invocation path (possibly a link) and its executable
          // available if this command needs to be resumed after removal.
          guard let executable = Bundle.main.executableURL, executable.isFileURL,
            !executable.path.isEmpty
          else {
            throw FreshWholeDiskRefusal(
              message: "The running installer’s location is unknown. Nothing was changed.")
          }
          var paths = [
            executable.path, CommandLine.arguments[0],
            requestPath, journal, tools.diskutil, tools.newfsMSDOS, tools.curl, tools.nvram,
            tools.bputil, tools.systemProfiler, tools.mount,
          ]
          paths.append(contentsOf: [startupPath, payloadPath])
          if let releaseKeyPath { paths.append(releaseKeyPath) }
          if let archiveKeyPath { paths.append(archiveKeyPath) }
          if let vendorDirectory { paths.append(vendorDirectory) }
          #if FRESH_WHOLE_DISK_TEST
            if let testHardware { paths.append(testHardware) }
          #endif
          try FreshPreflight.check(
            request: request, boot: image(r["boot"]), root: image(r["root"]),
            stages: FreshLaterStages(
              startup: startup.request, image: startup.image,
              archiveKey: FreshStartupInstall.keyProvider(
                archiveKey: archiveKey, releaseKey: releaseKey),
              payload: payload.request),
            hardware: identity,
            systemFirmware: FreshWholeDiskInstall.systemFirmwareVersion(
              plan, layout: layout, tools: tools),
            plan: plan, tools: tools, paths: paths)
        }
      }
      #if FRESH_WHOLE_DISK_TEST
        // Disk-image tests of the partition steps alone carry no release.
        if skipPreflight { preflight = { _, _ in } }
      #endif
      if dryRun {
        let plan = try FreshWholeDisk.plan(
          FreshWholeDiskInstall.read(disk, tools: tools), request: request)
        say(FreshWholeDisk.describe(plan))
        say("Dry run: nothing was changed.")
        exit(0)
      }
      try FreshWholeDiskInstall.install(
        disk: disk, request: request, boot: image(r["boot"]), root: image(r["root"]),
        espLabel: espLabel, espVolumeID: r["espVolumeID"] as? String,
        journalURL: URL(fileURLWithPath: journal),
        confirmed: { plan in
          say(FreshWholeDisk.consequences())
          say("Type “\(FreshWholeDisk.phrase)” to continue:")
          return FreshWholeDisk.phrase == (readLine() ?? "").trimmingCharacters(in: .whitespaces)
        }, tools: tools, preflight: preflight, log: say)
      say("Disk stage finished.")
    } catch let refusal as FreshHardwareRefusal {
      FileHandle.standardError.write(Data(("Refused: " + refusal.message + "\n").utf8))
      exit(2)
    } catch let refusal as FreshWholeDiskRefusal {
      FileHandle.standardError.write(Data(("Refused: " + refusal.message + "\n").utf8))
      exit(2)
    } catch {
      FileHandle.standardError.write(Data(("Failed: " + error.localizedDescription + "\n").utf8))
      exit(1)
    }
  }
}
