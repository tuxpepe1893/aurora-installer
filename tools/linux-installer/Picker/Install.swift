// SPDX-License-Identifier: MIT
// Replace exactly one existing Aurora Linux installation. Never partition,
// erase an Apple volume, modify LocalPolicy or change the default boot disk.
private func modelMatches() -> Bool {
  commandBytes("/usr/sbin/sysctl", ["-n", "hw.model"]) == Bytes("MacBookAir10,1\n".utf8)
}

private func powerConnected() -> Bool {
  guard let power = commandBytes("/usr/bin/pmset", ["-g", "batt"]) else { return false }
  return safePower(power)
}

private func usbID(_ folder: String) -> Bytes? {
  guard let media = info(folder), media.equals("MountPoint", folder),
    media.integer("Internal") == 0, media.integer("WholeDisk") == 0,
    media.equals("BusProtocol", "USB"), media.equals("FilesystemType", "msdos"),
    media.equals("VolumeName", "AURORA_KDE"), media.equals("Content", "Microsoft Basic Data")
  else { return nil }
  return media.uuid("DiskUUID")
}

private struct Review {
  let plan: ResetPlan
  let usb: Bytes
  let startup: Startup
  let serial: Bytes
  let files: [Bytes]
  let headers: [Bytes]

  func current(_ folder: String) -> Bool {
    guard modelMatches(), powerConnected(), usbID(folder) == usb,
      let latest = snapshot(), latest.matches(plan.disk),
      let boot = pairing(plan), startup.matches(boot),
      plan.targets.allSatisfy({ unmounted($0, plan: plan) })
    else { return false }
    return true
  }

  func accepted() -> Bool {
    var summary = usb + startup.group + serial + publishedDigest()
    for part in plan.disk.parts {
      summary += part.id
      summary += Bytes(" \(part.start) \(part.bytes) ".utf8)
    }
    for data in files + headers { summary += data }
    let code = utf8(Bytes(hexText(digest(summary)).prefix(6)))
    guard code.utf8.count == 6 else { return false }
    let phrase = "ERASE " + code
    let amount = String((plan.boot.bytes + plan.root.bytes) >> 30)
    return confirm(
      "Erase Linux and install Fedora KDE?",
      "This permanently replaces all Linux files on \(plan.boot.name) and \(plan.root.name) (\(amount) GiB on the internal SSD). It updates Fedora startup files on \(plan.esp.name) and the signed Aurora Recovery app on \(startup.name).\n\nThe Apple startup group, recovery account, firmware, partition map and Apple Recovery stay in place. Keep a verified backup and independent Recovery. Existing Linux passwords and fingerprints do not transfer.\n\nAfter verification the Mac restarts automatically. Complete Plasma Setup, save your recovery key offline and follow the Touch ID prompts.\n\nType \(phrase) to confirm.",
      phrase)
  }
}

private func inspect(_ media: Images, _ usb: Bytes) -> Review? {
  guard powerConnected() else {
    notice("Connect the power adapter", "This Mac must be on AC power with at least 30% charge.")
    return nil
  }
  guard let disk = snapshot(), let plan = ResetPlan(disk, sizes: media.sizes),
    plan.targets.allSatisfy({ unmounted($0, plan: plan) })
  else {
    notice(
      "Cannot verify the existing Linux installation",
      "Expected one internal Apple SSD with a Linux startup group, EFI, Boot, Root and Apple Recovery. The Linux partitions must be unmounted. No free gap is required."
    )
    return nil
  }
  guard let boot = pairing(plan) else {
    notice(
      "Paired Recovery could not be confirmed",
      "Your existing Linux startup must be the default volume with working paired Recovery. Start with the power button and keep startup security unchanged."
    )
    return nil
  }
  guard unmounted(plan.esp, plan: plan), let serial = espSerial(plan),
    serial != media.originalSerial,
    let first = linuxEvidence(plan, part: plan.boot),
    let second = linuxEvidence(plan, part: plan.root)
  else {
    notice(
      "Cannot confirm the Linux filesystems",
      "Expected an unmounted EFI partition, ext4 Boot and a single Linux Root using Btrfs or LUKS2. No installation changes were made."
    )
    return nil
  }
  var files: [Bytes]?
  let ready = withVolumes(plan, boot: boot, write: false) { volumes in
    files = volumes.evidence(media)
    return files != nil && volumes.enoughSpace(media)
  }
  guard ready, let verified = files, let after = snapshot(), disk.matches(after) else {
    notice(
      "Aurora Recovery or startup checks failed",
      "The signed Recovery app, finalized local owner, startup records, firmware and available space must match this Mac. Owner-key installations, enforced startup and pending changes require separate recovery. No installation changes were made."
    )
    return nil
  }
  return Review(
    plan: plan, usb: usb, startup: boot, serial: serial,
    files: verified, headers: [first, second])
}

private func writeLinux(_ request: Review, media: Images, folder: String, mounts: Mounted) -> Bool {
  let plan = request.plan
  for i in plan.targets.indices {
    let part = plan.targets[i]
    guard request.current(folder), mounts.current(),
      mounts.evidence(media) == request.files,
      let fd = openPartition(part, plan: plan, write: true)
    else { return false }
    var stage = Progress(
      i == 0 ? "Replacing and checking Linux Boot" : "Replacing and checking Linux Root")
    let header = readPiece(fd, 0, 17 * 4096)
    let verified =
      header.map(digest) == request.headers[i] && unmounted(part, plan: plan)
      && media.transfer(i, fd: fd, capacity: part.bytes) { stage.update($0, $1) }
    let closed = closeFile(fd)
    stage.close()
    guard verified, closed == 0 else { return false }
  }
  return true
}

private func deploy(_ request: Review, _ media: Images, _ folder: String) -> Bool {
  let plan = request.plan
  guard request.current(folder), unmounted(plan.esp, plan: plan), espSerial(plan) == request.serial,
    linuxEvidence(plan, part: plan.boot) == request.headers[0],
    linuxEvidence(plan, part: plan.root) == request.headers[1],
    let bootID = newIdentifier(), let rootID = newIdentifier(),
    let ids = media.installIDs(plan, serial: request.serial, boot: bootID, root: rootID)
  else { return false }
  let complete = withVolumes(plan, boot: request.startup, write: true) { mounts in
    guard request.current(folder), mounts.evidence(media) == request.files,
      mounts.enoughSpace(media),
      let staged = StagedFiles(
        esp: mounts.esp, system: mounts.system, media: media, identifiers: ids),
      writeLinux(request, media: media, folder: folder, mounts: mounts),
      request.current(folder), mounts.evidence(media) == request.files,
      staged.activate()
    else { return false }
    return installedFiles(media, esp: mounts.esp, system: mounts.system, identifiers: ids)
  }
  guard complete, request.current(folder), espSerial(plan) == request.serial else { return false }
  return withVolumes(plan, boot: request.startup, write: false) { mounts in
    mounts.evidence(media) != nil
      && installedFiles(media, esp: mounts.esp, system: mounts.system, identifiers: ids)
  }
}

func startInstaller(_ folder: String) {
  guard modelMatches() else {
    notice(
      "M1 MacBook Air required",
      "Recovery could not confirm model MacBookAir10,1. This build supports only that Mac.")
    return
  }
  guard let usb = usbID(folder) else {
    notice(
      "Cannot identify the installer USB",
      "Connect the original AURORA_KDE USB directly and restart from Apple Startup Options.")
    return
  }
  let choice = ask(
    "Install Aurora Fedora",
    "KDE Plasma  •  M1 MacBook Air\n\nCheck this Mac and the USB without writing, or review a complete replacement of the current Linux system. After you confirm, installation and verification are automatic. Keep AC power connected.",
    ["Quit", "Check Only", "Review Erase"])
  guard choice == 1 || choice == 2 else { return }
  var status = Progress("Checking Fedora and Aurora Recovery on the USB")
  let data = Images(folder + "/Images", expected: publishedDigest())
  let valid = data?.preflight { status.update($0, $1) } == true
  status.close()
  guard let media = data, valid, usbID(folder) == usb else {
    notice(
      "USB verification failed",
      "Check the USB connection or rebuild the installer from verified inputs. No partitions were changed."
    )
    return
  }
  reviewInstallation(media, folder: folder, usb: usb, review: choice == 2)
}

func reviewInstallation(_ media: Images, folder: String, usb: Bytes, review: Bool) {
  guard let request = inspect(media, usb) else { return }
  if !review {
    notice(
      "USB and Mac checks passed",
      "The existing Linux system can be replaced in place. The Aurora Recovery owner and startup files were found. No installation changes were made."
    )
    return
  }
  guard request.accepted() else { return }
  guard request.current(folder) else {
    notice(
      "The reviewed configuration changed",
      "No installation changes were made. Check power and restart the review.")
    return
  }
  guard deploy(request, media, folder) else {
    notice(
      "Installation stopped",
      "Linux may be partially erased. Keep this USB and your backup. Shut down and use your independent Recovery. Do not change startup security or erase any Apple volume."
    )
    return
  }
  if !restartAfterInstall() {
    notice(
      "Fedora and Aurora Recovery verified",
      "Automatic restart was unavailable. Shut down, unplug the USB and start the Mac normally. Use the existing Linux startup volume if prompted. Leave power connected during encryption.\n\nComplete Plasma Setup and save the recovery key offline. After sign-in, Aurora Security Setup offers Touch ID and checks disk protection. Owner-signed startup still requires a verified audit boot and approval in Recovery."
    )
  }
}
