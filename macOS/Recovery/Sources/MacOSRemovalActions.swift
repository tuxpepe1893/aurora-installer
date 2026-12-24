import Darwin
import Foundation
import RecoveryAuthorization

/// Error thrown after `diskutil apfs deleteContainer` has begun, so callers
/// (including the GUI) never tell the operator that macOS survived untouched.
struct MacOSRemovalIncompleteFailure: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

/// `aura remove-macos [--dry-run]`: deletes the Mac's macOS so Aurora can use
/// the whole internal disk. Runs only in this installation's paired Recovery,
/// and only once this installation has its own working owner: with macOS gone,
/// every later startup-security change (bputil, kmutil, bless, a new Stage 1 or
/// startup firmware) needs that owner's password, and nothing else can supply it.
extension RecoveryActions {
  static var wholeDiskJournal: URL { state.appendingPathComponent("whole-disk-removal.json") }
  static let claimRecordPath = "aurora/whole-disk/removed.json"
  static let claimedRecordPath = "aurora/whole-disk/claimed.json"
  static let growLuksRecordPath = "aurora/whole-disk/grow-luks.json"

  static func wholeDiskInstallation() throws -> WholeDiskInstallation {
    let config = try configuration.get()
    return WholeDiskInstallation(
      systemUUID: config.systemUUID.uppercased(), groupUUID: config.groupUUID.uppercased(),
      espUUID: config.espUUID.uppercased(), bootMode: config.installationBootMode)
  }

  private static func plist(_ arguments: [String]) throws -> [String: Any] {
    let data = try run("/usr/sbin/diskutil", arguments, timeout: 120)
    guard
      let value = try PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any]
    else {
      throw RecoveryFailure(
        message: "diskutil \(arguments.joined(separator: " ")) returned no listing.")
    }
    return value
  }

  /// One reading of the internal disk that holds this installation.
  static func readWholeDisk() throws -> WholeDiskLayout {
    let system = try disk(systemUUID)
    guard let stores = system["APFSPhysicalStores"] as? [[String: Any]], stores.count == 1,
      let store = stores[0]["APFSPhysicalStore"] as? String
    else {
      throw RecoveryFailure(
        message: "This installation’s startup container couldn’t be identified.")
    }
    let wholeName = try disk(store)["ParentWholeDisk"] as? String ?? ""
    let whole = try disk(wholeName)
    try check(
      whole["Internal"] as? Bool == true && whole["WholeDisk"] as? Bool == true
        && whole["Content"] as? String == "GUID_partition_scheme",
      "This installation isn’t on the Mac’s internal disk. Nothing was changed.")
    let list = try plist(["list", "-plist", "internal", "physical"])
    let entries = (list["AllDisksAndPartitions"] as? [[String: Any]] ?? []).filter {
      $0["DeviceIdentifier"] as? String == wholeName
    }
    var infos = [String: [String: Any]]()
    for record in entries.first?["Partitions"] as? [[String: Any]] ?? [] {
      if let id = record["DeviceIdentifier"] as? String { infos[id] = try disk(id) }
    }
    let apfs = try plist(["apfs", "list", "-plist"])
    let groups = try plist(["apfs", "listVolumeGroups", "-plist"])
    return try WholeDiskLayout.parse(
      disk: wholeName, diskSize: (whole["Size"] as? NSNumber)?.uint64Value ?? 0, list: list,
      infos: infos, apfs: apfs, groups: groups, checkStartupVolume: isAuroraStartupVolume)
  }

  /// Only a missing entry is evidence of absence. FileManager.fileExists
  /// would also return false on a failed read or a permission error.
  private static func entryExists(_ url: URL) throws -> Bool {
    var info = stat()
    if lstat(url.path, &info) == 0 { return true }
    if errno == ENOENT { return false }
    throw RecoveryFailure(message: "Couldn’t inspect \(url.lastPathComponent).")
  }

  /// Fast fail-closed journal presence probe for launch interlock and error
  /// handlers: returns `false` ONLY on genuine `ENOENT`, `true` if a journal
  /// exists or `lstat` fails.
  static func hasJournalEntryOrLookupError() -> Bool {
    (try? entryExists(wholeDiskJournal)) ?? true
  }

  /// Full read-only check used at GUI launch and immediately before restart.
  /// Returns `true` whenever an incomplete/unreadable journal or invalid ESP
  /// handoff receipt pair makes restarting unsafe.
  static func hasIncompleteMacOSRemoval() -> Bool {
    do {
      guard try entryExists(wholeDiskJournal) else { return false }
      let data = try RecoveryAccountInstaller.readConfinedRecord(wholeDiskJournal, limit: 1 << 16)
      guard let journal = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return true
      }
      let installation = try wholeDiskInstallation()
      let layout = try readWholeDisk()
      let outcome = try MacOSRemoval.resume(
        journal: journal, installation: installation, now: layout)
      guard outcome == .complete else { return true }
      let espURL = try esp()
      let removedReceipt = readReceipt(at: espURL.appendingPathComponent(claimRecordPath))
      let claimedReceipt = readReceipt(at: espURL.appendingPathComponent(claimedRecordPath))
      let growReceipt = readReceipt(at: espURL.appendingPathComponent(growLuksRecordPath))
      try MacOSRemoval.verifyCompletedHandoffReceipt(
        journal: journal, removed: removedReceipt, claimed: claimedReceipt, growLuks: growReceipt)
      return false
    } catch {
      return true
    }
  }

  /// Refuses restart whenever an incomplete or unverifiable macOS removal
  /// journal exists on this stub.
  static func requireNoIncompleteMacOSRemoval() throws {
    if hasIncompleteMacOSRemoval() {
      throw MacOSRemovalIncompleteFailure(
        message:
          "An earlier macOS removal is incomplete or its handoff record couldn’t be verified. Don’t restart: run Utilities → Remove macOS… (or `aura remove-macos`) to inspect or finish the handoff first."
      )
    }
  }

  /// Enforces both EnrollmentGate and strict target-group `RecoveryStatus.paired`
  /// matching (heading + VUID + named pairing field) before macOS removal.
  private static func requireRemovalEnrollmentEnvironment() throws {
    let policyText: String
    do {
      policyText = try requireEnrollmentEnvironment()
    } catch EnrollmentGateIssue.wrongPair {
      throw RecoveryFailure(
        message:
          "This Recovery session isn’t paired to this installation’s volume group (\(groupUUID)). Shut down, hold Power for Startup Options, and open Utilities from Aurora’s paired Recovery. macOS was not removed."
      )
    }
    guard RecoveryStatus.paired(policy: policyText, group: groupUUID.uppercased()) else {
      let summary = EnrollmentGate.diagnosticSummary(policy: policyText)
      InstallerLog.shared.append(
        "Remove macOS pairing check failed (target=\(groupUUID), \(summary)).", level: .error)
      throw RecoveryFailure(
        message:
          "This Recovery session isn’t paired to this installation’s volume group (\(groupUUID)). Shut down, hold Power for Startup Options, and open Utilities from Aurora’s paired Recovery. macOS was not removed."
      )
    }
  }

  /// Check both the device and the path before trusting a negative result.
  /// A mount disappearing halfway through a probe would also give ENOENT.
  private static func isAuroraStartupVolume(_ id: String, container: String) throws -> Bool {
    if id == systemUUID { return true }
    func verify(_ info: [String: Any]) throws {
      try check(
        (info["VolumeUUID"] as? String)?.uppercased() == id
          && info["APFSContainerReference"] as? String == container,
        "The System volume being checked doesn’t match its APFS container.")
    }
    var info = try disk(id)
    try verify(info)
    if (info["MountPoint"] as? String)?.isEmpty != false {
      try run("/usr/sbin/diskutil", ["mount", "readOnly", id], timeout: 30)
      info = try disk(id)
      try verify(info)
    }
    guard let mount = info["MountPoint"] as? String, mount.hasPrefix("/") else {
      throw RecoveryFailure(message: "The System volume couldn’t be mounted for review.")
    }
    try verify(disk(mount))
    let root = URL(fileURLWithPath: mount, isDirectory: true)
    let markers = ["Aurora/Recovery/State/installation.json", "Finish Installation.app"]
    let marked = try markers.contains { try entryExists(root.appendingPathComponent($0)) }
    try verify(disk(mount))
    return marked
  }

  /// Find My / Activation Lock keeps Activation Lock on this Mac after macOS
  /// is gone, and then only the Apple Account's password can restore it. Turn
  /// it off first. Fails closed when NVRAM cannot be read, when NVRAM contains
  /// the Find My token, when `/usr/sbin/system_profiler` exists (or cannot be
  /// stat'd) and fails or reports anything other than `activation_lock_disabled`,
  /// or when `/usr/sbin/system_profiler` is genuinely absent (`ENOENT`) without
  /// explicit CLI waiver (`--accept-unverified-activation-lock`).
  static func verifyActivationLockOff(acceptUnverifiedActivationLock: Bool = false) throws
    -> ActivationLockCheckResult
  {
    let unknown = RecoveryFailure(
      message:
        "This Mac’s firmware variables couldn’t be read, so it isn’t known whether Find My is on. macOS was not removed."
    )
    guard let data = try? run("/usr/sbin/nvram", ["-x", "-p"]),
      let values = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any], !values.isEmpty
    else { throw unknown }

    if MacOSRemoval.findMyOn(nvram: values) {
      return try MacOSRemoval.requireActivationLockOff(
        nvram: values, hardwareProbe: .unreadable, acceptUnverifiedActivationLock: false)
    }

    let profilerURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
    let profilerExists: Bool
    do {
      profilerExists = try entryExists(profilerURL)
    } catch {
      return try MacOSRemoval.requireActivationLockOff(
        nvram: values, hardwareProbe: .unreadable, acceptUnverifiedActivationLock: false)
    }

    let hardwareProbe: HardwareActivationLockProbe
    if !profilerExists {
      hardwareProbe = .profilerAbsent
    } else if FileManager.default.isExecutableFile(atPath: profilerURL.path),
      let result = try? AccountNativeCommand.run(
        profilerURL.path, ["SPHardwareDataType", "-xml"], timeout: 30),
      result.status == 0,
      let hardwareProfile = try? PropertyListSerialization.propertyList(
        from: result.output, format: nil) as? [[String: Any]]
    {
      hardwareProbe = .profile(hardwareProfile)
    } else {
      hardwareProbe = .unreadable
    }

    return try MacOSRemoval.requireActivationLockOff(
      nvram: values, hardwareProbe: hardwareProbe,
      acceptUnverifiedActivationLock: acceptUnverifiedActivationLock)
  }

  private static func plistContainsUUID(_ value: Any, _ expected: String) -> Bool {
    if let text = value as? String { return text.uppercased() == expected }
    if let array = value as? [Any] { return array.contains { plistContainsUUID($0, expected) } }
    if let dictionary = value as? [String: Any] {
      return dictionary.contains {
        $0.key.uppercased() == expected || plistContainsUUID($0.value, expected)
      }
    }
    return false
  }

  /// Reads the live stub metadata, Preboot recovery plists and APFS crypto
  /// users, and enforces `MacOSRemoval.requireRecoveryReady`.
  private static func verifyRecoveryReadiness(
    _ owner: RecoveryAccountRecord, acceptMissingRecoveryKey: Bool = false
  ) throws -> RecoveryReadinessResult {
    let core = volume.appendingPathComponent("System/Library/CoreServices", isDirectory: true)
    let hasInstallMarker = try entryExists(volume.appendingPathComponent(".IAPhysicalMedia"))
    let hasSystemVersion = try entryExists(core.appendingPathComponent("SystemVersion.plist"))
    let hasDisabledSystemVersion = try entryExists(
      core.appendingPathComponent("SystemVersion-disabled.plist"))
    // Use the same group, Data and Preboot bindings used by finalization.
    let context = try RecoveryAccountInstaller.context(owner.target, writable: false)
    let expectedUUID = owner.generatedUID.uppercased()
    var missing = [String]()
    for name in MacOSRemoval.requiredPrebootFiles {
      if name == RecoveryDiskToken.fileName {
        if !RecoveryDiskToken.matches(
          database: context.database, metadata: context.metadata,
          read: RecoveryAccountInstaller.readConfinedRecord)
        {
          missing.append(name)
        }
        continue
      }
      let path = context.metadata.appendingPathComponent(name)
      guard let bytes = try? RecoveryAccountInstaller.protectedRead(path, limit: 4 << 20),
        let plist = try? PropertyListSerialization.propertyList(from: bytes, format: nil)
      else {
        missing.append(name)
        continue
      }
      switch name {
      case "AdminUserRecoveryInfo.plist":
        let admins = plist as? [String: Any]
        let entry = admins?[owner.username] as? [String: Any]
        if (entry?["GeneratedUID"] as? String)?.uppercased() != expectedUUID {
          missing.append(name)
        }
      case "AllUsersInfo.plist", "CryptoUserInfo.plist":
        if !plistContainsUUID(plist, expectedUUID) { missing.append(name) }
      default:
        break
      }
    }
    let usersPlist = try plist(["apfs", "listUsers", "-plist", owner.target.dataUUID])
    let readiness = WholeDiskRecoveryReadiness(
      hasInstallMarker: hasInstallMarker,
      hasSystemVersion: hasSystemVersion,
      hasDisabledSystemVersion: hasDisabledSystemVersion,
      missingPrebootFiles: missing)
    return try MacOSRemoval.requireRecoveryReady(
      readiness, owner: owner.username, generatedUID: owner.generatedUID, usersPlist: usersPlist,
      acceptMissingRecoveryKey: acceptMissingRecoveryKey)
  }

  /// The journal holds what the deletion was about to do; only root may
  /// change it, so `protectedRead` accepts it on resume.
  static func saveJournal(_ object: [String: Any]) throws {
    try saveJSON(object, to: wholeDiskJournal)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: wholeDiskJournal.path)
    try check(
      chown(wholeDiskJournal.path, 0, 0) == 0,
      "The macOS removal record couldn’t be protected. Nothing was changed.")
  }

  /// The owner that authorizes this installation's startup security from now
  /// on: the recovery account, finalized and an APFS volume owner.
  static func wholeDiskOwner() throws -> RecoveryAccountRecord {
    let record: RecoveryAccountRecord?
    do { record = try recoveryAccount() } catch {
      throw RecoveryFailure(
        message:
          "This installation’s recovery account isn’t a working owner yet: \(error.localizedDescription) macOS was not removed."
      )
    }
    if let gate = MacOSRemoval.ownerGate(phase: record?.phase, volumeName: volumeName) {
      throw gate
    }
    guard let record else {
      throw RecoveryFailure(
        message: "This installation has no recovery account. macOS was not removed.")
    }
    return record
  }

  static func verifyOwnerPassword(_ record: RecoveryAccountRecord, _ password: Data) throws {
    var secret = password
    secret.append(10)
    defer { secret.resetBytes(in: 0..<secret.count) }
    let args = [
      "apfs", "unlockVolume", record.target.dataUUID, "-user", record.generatedUID, "-verify",
      "-stdinpassphrase",
    ]
    let verified = try AccountNativeCommand.run("/usr/sbin/diskutil", args, input: secret)
    try check(
      verified.status == 0
        && String(decoding: verified.output, as: UTF8.self).contains("Passphrase valid"),
      "That isn’t \(record.username)’s password. macOS was not removed.")
  }

  private static func readLineTrimmed() -> String {
    (readLine(strippingNewline: true) ?? "").trimmingCharacters(in: .whitespaces)
  }
  /// What the owner reviews before removal: one reading of the disk, planned,
  /// and the owner who stays. Nothing is written to get it.
  struct MacOSRemovalReview {
    let installation: WholeDiskInstallation
    let plan: MacOSRemovalPlan
    let owner: RecoveryAccountRecord
    let options: MacOSRemovalOptions
    let waivedMissingRecoveryKey: Bool
    let waivedUnverifiedActivationLock: Bool
    var text: String {
      var summary =
        MacOSRemoval.describe(plan)
        + "\nOwner for future startup changes: \(owner.username) (verified volume owner of \(RecoveryActions.volumeName))."
      if waivedMissingRecoveryKey {
        summary += "\n\n" + MacOSRemoval.missingRecoveryKeyWarning
      }
      if waivedUnverifiedActivationLock {
        summary += "\n\n" + MacOSRemoval.unverifiedActivationLockWarning
      }
      return summary
    }
  }

  enum MacOSRemovalPreparation {
    /// An interrupted removal was checked and finished; nothing to review.
    case resumed(String)
    case review(MacOSRemovalReview)
  }

  /// Every check before the confirmation, shared by `aura remove-macos` and
  /// Utilities → Remove macOS…. Throws `MacOSRemovalNeedsOwner` when the owner
  /// step comes first.
  static func prepareMacOSRemoval(
    dryRun: Bool = false, options: MacOSRemovalOptions = MacOSRemovalOptions()
  ) throws -> MacOSRemovalPreparation {
    try MacOSRemoval.requireEnabled(options)
    try recoveryOnly()
    _ = try installed()
    // Paired Recovery of this installation: after removal it is the Mac's
    // only paired Recovery, so prove it works by running in it.
    try requireRemovalEnrollmentEnvironment()
    // The journal lives on this volume; the app may get here before its
    // background setup made the volume writable.
    if !dryRun { try run("/sbin/mount", ["-u", "-w", volume.path]) }
    let installation = try wholeDiskInstallation()
    if let resumed = try resumeWholeDiskRemoval(installation, dryRun: dryRun) {
      return .resumed(resumed)
    }
    let espURL = try esp()
    try MacOSRemoval.requireNoPreRemovalReceipts(
      removed: readReceipt(at: espURL.appendingPathComponent(claimRecordPath)),
      claimed: readReceipt(at: espURL.appendingPathComponent(claimedRecordPath)),
      growLuks: readReceipt(at: espURL.appendingPathComponent(growLuksRecordPath)))
    let (owner, readiness, activationLock) = try verifiedWholeDiskOwner(options: options)
    let plan = try MacOSRemoval.plan(try readWholeDisk(), installation: installation)
    return .review(
      MacOSRemovalReview(
        installation: installation, plan: plan, owner: owner, options: options,
        waivedMissingRecoveryKey: readiness.waivedMissingRecoveryKey,
        waivedUnverifiedActivationLock: activationLock.waivedUnverifiedActivationLock))
  }

  private static func verifiedWholeDiskOwner(options: MacOSRemovalOptions) throws
    -> (RecoveryAccountRecord, RecoveryReadinessResult, ActivationLockCheckResult)
  {
    _ = try installed()
    try check(
      pendingStage1Update() == nil,
      "A startup software update is waiting. Open Aurora Installer to finish it first.")
    let owner = try wholeDiskOwner()
    let readiness = try verifyRecoveryReadiness(
      owner, acceptMissingRecoveryKey: options.acceptMissingRecoveryKey)
    try check(
      try targetIsDefaultBoot(),
      "Choose \(volumeName) as the startup disk first (Apple menu → Startup Disk), so the Mac starts Aurora without macOS. macOS was not removed."
    )
    let activationLock = try verifyActivationLockOff(
      acceptUnverifiedActivationLock: options.acceptUnverifiedActivationLock)
    return (owner, readiness, activationLock)
  }

  /// Deletes the reviewed macOS container. The phrase and the owner's password
  /// are checked here, and the disk must still be the one reviewed.
  static func performMacOSRemoval(_ review: MacOSRemovalReview, phrase: String, password: Data)
    throws -> String
  {
    try MacOSRemoval.requireEnabled(review.options)
    guard MacOSRemoval.confirms(phrase) else {
      throw RecoveryFailure(message: "The confirmation didn’t match. macOS was not removed.")
    }
    // A confirmation window can stay open while ownership, Startup Disk,
    // Activation Lock or the Recovery metadata changes. Recheck them all.
    try recoveryOnly()
    try requireRemovalEnrollmentEnvironment()
    let installation = try wholeDiskInstallation()
    let (currentOwner, currentReadiness, currentActivationLock) = try verifiedWholeDiskOwner(
      options: review.options)
    try check(
      installation == review.installation && currentOwner == review.owner
        && !(currentReadiness.waivedMissingRecoveryKey && !review.waivedMissingRecoveryKey)
        && !(currentActivationLock.waivedUnverifiedActivationLock
          && !review.waivedUnverifiedActivationLock),
      "The installation or its owner changed during review. macOS was not removed.")
    try verifyOwnerPassword(review.owner, password)
    let plan = review.plan
    // The disk must still be the one reviewed, immediately before deletion.
    let before = try readWholeDisk()
    try MacOSRemoval.requireUnchanged(plan, now: before, installation: installation)
    // Delete by the partition's UUID, not its position: resolve it once more
    // and require it to be the reviewed partition of the reviewed disk.
    let target = try disk(plan.partition.uuid)
    try check(
      target["DeviceIdentifier"] as? String == plan.partition.identifier
        && target["ParentWholeDisk"] as? String == plan.disk,
      "The macOS partition’s identity changed since it was reviewed. Nothing was changed; review it again."
    )
    try check(
      try !entryExists(wholeDiskJournal),
      "A removal record appeared during review. Check the disk again before continuing.")
    let espURL = try esp()
    try MacOSRemoval.requireNoPreRemovalReceipts(
      removed: readReceipt(at: espURL.appendingPathComponent(claimRecordPath)),
      claimed: readReceipt(at: espURL.appendingPathComponent(claimedRecordPath)),
      growLuks: readReceipt(at: espURL.appendingPathComponent(growLuksRecordPath)))
    let journal = MacOSRemoval.journal(plan, removedAt: Date())
    try check(
      try MacOSRemoval.resume(journal: journal, installation: installation, now: before)
        == .notStarted,
      "The removal record didn’t validate against the reviewed disk. Nothing was changed."
    )
    try saveJournal(journal)
    InstallerLog.shared.append("Removing macOS: deleting container \(plan.macOS.uuid).")
    do {
      try run(
        "/usr/sbin/diskutil", ["apfs", "deleteContainer", plan.partition.uuid],
        timeout: 600)
    } catch {
      let deleteError = error.localizedDescription
      let unchanged: Bool
      do {
        let now = try readWholeDisk()
        try MacOSRemoval.requireUnchanged(plan, now: now, installation: installation)
        unchanged = true
      } catch {
        unchanged = false
      }
      if unchanged {
        try FileManager.default.removeItem(at: wholeDiskJournal)
        throw RecoveryFailure(
          message:
            "diskutil couldn’t delete macOS (\(deleteError)). Nothing was changed.")
      }
      throw MacOSRemovalIncompleteFailure(
        message:
          "diskutil stopped part way (\(deleteError)). Don’t restart: run `sh /Volumes/AURORA1TR/go` (or `aura remove-macos`) again to check the disk, and save Window → Installer Log (or Terminal output)."
      )
    }
    do {
      let after = try readWholeDisk()
      try MacOSRemoval.verifyRemoved(plan, after: after)
      // Apply the same startup-volume and gap checks on the first run and resume.
      try check(
        try MacOSRemoval.resume(journal: journal, installation: installation, now: after)
          == .finish,
        "The removal could not be verified. Don’t restart. Save Window → Installer Log (or Terminal output)."
      )
      try publishWholeDiskClaim(journal, bootMode: installation.bootMode)
    } catch let incomplete as MacOSRemovalIncompleteFailure {
      throw incomplete
    } catch {
      throw MacOSRemovalIncompleteFailure(
        message:
          "macOS deletion already started, but post-deletion verification or EFI handoff failed (\(error.localizedDescription)). Don’t restart: re-run `sh /Volumes/AURORA1TR/go` (or `aura remove-macos`) to check or complete the handoff, and save Window → Installer Log (or Terminal output)."
      )
    }
    InstallerLog.shared.append("macOS was removed; every kept partition verified.")
    return
      "macOS was removed. Restart into Fedora Aurora and run Step 3 from your USB (bash /run/media/$USER/AURORA1TR/3-FINISH-IN-FEDORA.sh) to prepare swap/Btrfs and reclaim the freed space (whole-disk services are disabled by default until Step 3 enables them)."
  }

  static func removeMacOS(arguments: [String]) throws {
    let parsed = try MacOSRemoval.parseCLIArguments(arguments)
    try removeMacOS(dryRun: parsed.dryRun, options: parsed.options)
  }

  static func removeMacOS(
    dryRun: Bool, options: MacOSRemovalOptions = MacOSRemovalOptions()
  ) throws {
    try MacOSRemoval.requireEnabled(options)
    let review: MacOSRemovalReview
    switch try prepareMacOSRemoval(dryRun: dryRun, options: options) {
    case .resumed(let message):
      print(message)
      return
    case .review(let value): review = value
    }
    if review.waivedMissingRecoveryKey {
      InstallerLog.shared.append(
        "Remove macOS: waiving missing PersonalRecovery/iCloudRecovery key check under explicit opt-in (--accept-missing-recovery-key).",
        level: .progress)
    }
    if review.waivedUnverifiedActivationLock {
      InstallerLog.shared.append(
        "Remove macOS: waiving hardware Activation Lock check because /usr/sbin/system_profiler is absent in this Recovery (NVRAM clean; --accept-unverified-activation-lock).",
        level: .progress)
    }
    if MacOSRemoval.isEnabled || options.acceptRecoveryLockoutRisk {
      print(MacOSRemoval.experimentalWarning + "\n")
    }
    print(review.text)
    if dryRun {
      print("Dry run: nothing was changed.")
      return
    }
    print("\n" + MacOSRemoval.consequences(owner: review.owner.username))
    print("To continue, type: \(MacOSRemoval.phrase)")
    let typed = readLineTrimmed()
    guard MacOSRemoval.confirms(typed) else {
      throw RecoveryFailure(message: "The confirmation didn’t match. macOS was not removed.")
    }
    var password = readSecret("Password for \(review.owner.username): ")
    defer { password.resetBytes(in: 0..<password.count) }
    print(try performMacOSRemoval(review, phrase: typed, password: password))
  }

  /// The record Linux reads, written only after the deletion verified.
  private static func publishWholeDiskClaim(_ journal: [String: Any], bootMode: BootMode) throws {
    let espURL = try esp()
    let removedURL = espURL.appendingPathComponent(claimRecordPath)
    let claimedURL = espURL.appendingPathComponent(claimedRecordPath)
    let growURL = espURL.appendingPathComponent(growLuksRecordPath)
    try MacOSRemoval.requireSafePublicationTarget(
      journal: journal,
      removed: readReceipt(at: removedURL),
      claimed: readReceipt(at: claimedURL),
      growLuks: readReceipt(at: growURL))
    try saveJSON(
      MacOSRemoval.linuxRecord(journal, bootMode: bootMode),
      to: removedURL)
    var done = journal
    done["phase"] = "complete"
    try saveJournal(done)
  }

  private static func readReceipt(at url: URL) -> MacOSRemoval.ReceiptLoad {
    do {
      guard try entryExists(url) else { return .absent }
      let data = try Data(contentsOf: url)
      guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return .unreadable("not a JSON object")
      }
      return .record(object)
    } catch {
      return .unreadable(error.localizedDescription)
    }
  }

  /// A deletion interrupted after its journal was written: finish it only when
  /// the disk shows exactly the planned result (MacOSRemoval.resume).
  private static func resumeWholeDiskRemoval(_ installation: WholeDiskInstallation, dryRun: Bool)
    throws
    -> String?
  {
    let journal: [String: Any]
    do {
      guard try entryExists(wholeDiskJournal) else { return nil }
      let data = try RecoveryAccountInstaller.readConfinedRecord(wholeDiskJournal, limit: 1 << 16)
      guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw RecoveryFailure(message: "not an object")
      }
      journal = object
    } catch {
      throw MacOSRemovalIncompleteFailure(
        message:
          "The macOS removal record couldn’t be checked or read (\(error.localizedDescription)). Do not assume macOS survived untouched: inspect the disk layout, save Window → Installer Log (or Terminal output), and ask for help."
      )
    }
    let now: WholeDiskLayout
    do {
      now = try readWholeDisk()
    } catch {
      throw MacOSRemovalIncompleteFailure(
        message:
          "An earlier macOS removal record exists, and the disk couldn’t be read (\(error.localizedDescription)). Don’t restart: inspect the disk layout and save Window → Installer Log (or Terminal output)."
      )
    }
    let outcome: MacOSRemoval.Resume
    do {
      outcome = try MacOSRemoval.resume(journal: journal, installation: installation, now: now)
    } catch {
      throw MacOSRemovalIncompleteFailure(message: error.localizedDescription)
    }
    if outcome == .complete {
      do {
        let espURL = try esp()
        let removedReceipt = readReceipt(at: espURL.appendingPathComponent(claimRecordPath))
        let claimedReceipt = readReceipt(at: espURL.appendingPathComponent(claimedRecordPath))
        let growReceipt = readReceipt(at: espURL.appendingPathComponent(growLuksRecordPath))
        try MacOSRemoval.verifyCompletedHandoffReceipt(
          journal: journal, removed: removedReceipt, claimed: claimedReceipt, growLuks: growReceipt)
      } catch let incomplete as MacOSRemovalIncompleteFailure {
        throw incomplete
      } catch {
        throw MacOSRemovalIncompleteFailure(message: error.localizedDescription)
      }
    }
    return try outcome.apply(
      dryRun: dryRun,
      discardJournal: {
        try FileManager.default.removeItem(at: wholeDiskJournal)
        InstallerLog.shared.append("Removing macOS: the earlier attempt never started deleting.")
      },
      publishClaim: {
        do {
          try publishWholeDiskClaim(journal, bootMode: installation.bootMode)
        } catch let incomplete as MacOSRemovalIncompleteFailure {
          throw incomplete
        } catch {
          throw MacOSRemovalIncompleteFailure(
            message:
              "macOS is already gone, but publishing the EFI handoff record failed (\(error.localizedDescription)). Don’t restart: inspect the EFI partition, re-run `sh /Volumes/AURORA1TR/go` (or `aura remove-macos`), and save Window → Installer Log (or Terminal output)."
          )
        }
      })
  }
}
