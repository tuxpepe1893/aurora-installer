import CoreFoundation
import Foundation

/// Removing macOS so Aurora can use the whole internal disk.
///
/// This file is the pure part: it decides from one reading of the disk what
/// goes and what stays, and checks a later reading against that decision. It
/// runs no commands, so the same rules are tested without a Mac.
///
/// What stays, always: Apple's iSC container (the first partition: iSCPreboot
/// with every LocalPolicy, xART, Hardware), Apple's System Recovery container
/// (the last partition), this installation's startup container with its
/// paired Recovery, its EFI partition, every other startup container and
/// every non-APFS partition. What goes: exactly one APFS container that holds
/// a full macOS, which is a System volume with a Data volume in the same
/// volume group and an Update volume, and not an Aurora startup container
/// (startup containers may also acquire an Update volume during firmware
/// updates). Anything else is refused, never guessed.

/// JSON and property lists bridge booleans and floats through NSNumber.
/// Neither is a valid disk offset, byte count or record version.
private func diskInteger(_ value: Any?) -> UInt64? {
  guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
    !["f", "d"].contains(String(cString: number.objCType))
  else { return nil }
  return UInt64(number.stringValue)
}

struct WholeDiskPartition: Equatable {
  let identifier: String
  let uuid: String
  let type: String
  let offset: UInt64
  let size: UInt64
  var end: UInt64 { offset + size }
}

struct WholeDiskVolume: Equatable {
  let uuid: String
  let name: String
  let roles: [String]
  let group: String?
}

struct WholeDiskContainer: Equatable {
  let uuid: String
  let reference: String
  /// The partition UUID of the container's one physical store.
  let storeUUID: String
  let volumes: [WholeDiskVolume]
  /// True when this container's System volume holds an Aurora startup
  /// container marker (such as `Aurora/Recovery/State/installation.json` or
  /// `Finish Installation.app`), so an Update volume inside another Aurora
  /// startup slot can never be mistaken for macOS.
  let isStartupContainer: Bool

  init(
    uuid: String, reference: String, storeUUID: String, volumes: [WholeDiskVolume],
    isStartupContainer: Bool = false
  ) {
    self.uuid = uuid
    self.reference = reference
    self.storeUUID = storeUUID
    self.volumes = volumes
    self.isStartupContainer = isStartupContainer
  }

  /// The roles a macOS container holds, each at most once.
  static let macOSRoles: Set<String> = ["System", "Data", "Preboot", "Recovery", "VM", "Update"]

  /// Looks like a macOS container: a System volume and an Update volume,
  /// and not an Aurora startup container.
  var looksLikeMacOS: Bool {
    !isStartupContainer
      && volumes.contains { $0.roles.contains("System") }
      && volumes.contains { $0.roles.contains("Update") }
  }

  /// Why this container is more than exactly one macOS, or nil when it is
  /// one: one System and one Data volume in the same volume group, and
  /// nothing but macOS's own volumes beside them. Deleting the container
  /// deletes every volume in it, so a second macOS or a volume someone added
  /// must never ride along.
  var macOSProblem: String? {
    let systems = volumes.filter { $0.roles.contains("System") }
    guard systems.count == 1 else { return "it holds \(systems.count) System volumes" }
    let data = volumes.filter { $0.roles.contains("Data") }
    guard data.count == 1, let group = systems[0].group, data[0].group == group else {
      return "its System and Data volumes aren’t one volume group"
    }
    for v in volumes {
      guard v.roles.count == 1, Self.macOSRoles.contains(v.roles[0]) else {
        let roles = v.roles.isEmpty ? "no role" : v.roles.joined(separator: ", ")
        return "volume “\(v.name)” (\(roles)) isn’t part of macOS"
      }
    }
    for role in Self.macOSRoles.sorted()
    where volumes.filter({ $0.roles.contains(role) }).count > 1 {
      return "it holds more than one \(role) volume"
    }
    return nil
  }

  /// Exactly one full macOS and nothing else.
  var holdsMacOS: Bool { looksLikeMacOS && macOSProblem == nil }

  var systemName: String {
    volumes.first { $0.roles.contains("System") }?.name ?? "(no System volume)"
  }
}

struct WholeDiskLayout: Equatable {
  /// BSD name of the internal whole disk, e.g. `disk0`.
  let disk: String
  let diskSize: UInt64
  let partitions: [WholeDiskPartition]
  let containers: [WholeDiskContainer]
}

/// This installation, as `install-config.json` names it.
struct WholeDiskInstallation: Equatable {
  let systemUUID: String
  let groupUUID: String
  let espUUID: String
  var bootMode: BootMode = .dualBoot
}

struct MacOSRemovalPlan: Equatable {
  let disk: String
  /// The container to delete and its partition.
  let macOS: WholeDiskContainer
  let partition: WholeDiskPartition
  /// Every partition that must be unchanged afterwards, in disk order.
  let kept: [WholeDiskPartition]
  /// The startup container of this installation.
  let installationStoreUUID: String
  let espUUID: String
  /// Other startup containers kept (for example a firmware slot).
  let otherStartupContainers: [WholeDiskContainer]
  /// Retain APFS identities as well as GPT identities. A partition can stay
  /// in place while the container or its Recovery volume changes.
  let retainedRecovery: [String: String]
}

struct MacOSRemovalRefusal: Error, LocalizedError, Equatable {
  let message: String
  var errorDescription: String? { message }
}

/// Why this installation can't be the Mac's only owner yet. Removal stops
/// here and offers the account step instead of deleting anything.
struct MacOSRemovalNeedsOwner: Error, LocalizedError, Equatable {
  /// True when no recovery account was started: Create Recovery Account… fixes it.
  /// False when one waits for Startup Disk authorization.
  let canCreate: Bool
  /// True when the existing account form can resume this record.
  let canResume: Bool
  let message: String
  var errorDescription: String? { message }
}

/// Observed on-disk readiness of this installation's startup container for
/// standalone Recovery Assistant authentication once macOS is removed.
struct WholeDiskRecoveryReadiness: Equatable {
  /// `.IAPhysicalMedia` at the System volume root (must be absent).
  let hasInstallMarker: Bool
  /// `System/Library/CoreServices/SystemVersion.plist` (must be present).
  let hasSystemVersion: Bool
  /// `System/Library/CoreServices/SystemVersion-disabled.plist` (must be absent).
  let hasDisabledSystemVersion: Bool
  /// Required recovery metadata files present under `Preboot/<group>/var/db/`
  /// and verified for this owner (`AdminUserRecoveryInfo.plist`,
  /// `AllUsersInfo.plist`, `CryptoUserInfo.plist`, `secureaccesstoken.plist`).
  let missingPrebootFiles: [String]
}

struct MacOSRemovalOptions: Equatable {
  /// Explicit CLI opt-in to bypass the #423 feature gate on non-experimental builds.
  var acceptRecoveryLockoutRisk = false
  /// Explicit CLI opt-in to waive a missing PersonalRecovery / iCloudRecovery
  /// FileVault record on the startup Data volume while keeping all other
  /// ownership, metadata, Activation Lock, and confirmation checks enforced.
  var acceptMissingRecoveryKey = false
  /// Explicit CLI opt-in to proceed when `/usr/sbin/system_profiler` is genuinely
  /// absent (`ENOENT`) in Recovery OS while NVRAM confirms `fmm-mobileme-token-FMM`
  /// is absent. Never waives a dirty/unreadable NVRAM or a present/failing/enabled
  /// `system_profiler`.
  var acceptUnverifiedActivationLock = false
}

struct RecoveryReadinessResult: Equatable {
  let waivedMissingRecoveryKey: Bool
}

/// Observed state of `/usr/sbin/system_profiler SPHardwareDataType -xml`.
enum HardwareActivationLockProbe {
  /// `/usr/sbin/system_profiler` is genuinely absent (`ENOENT`) in this Recovery OS.
  case profilerAbsent
  /// `/usr/sbin/system_profiler` exists (or couldn't be stat'd), or failed/returned unusable output.
  case unreadable
  /// `/usr/sbin/system_profiler` ran and parsed into property list sections.
  case profile([[String: Any]])
}

struct ActivationLockCheckResult: Equatable {
  let waivedUnverifiedActivationLock: Bool
}

enum MacOSRemoval {
  /// Feature gate: Remove macOS is off by default until #423 is fixed and
  /// verified on hardware. Shared with the installer's Single Boot presentation.
  static let isEnabled = MacOSRemovalFeature.isEnabled
  static let disabledIssueURL = "https://github.com/aurora-silicon/aurora-installer/issues/423"
  static let disabledMessage =
    "Remove macOS is temporarily disabled: see issue #423 (\(disabledIssueURL)). macOS was not removed."
  static let experimentalWarning =
    """
    EXPERIMENTAL WHOLE-DISK MODE (issue #423): Removing macOS is still unproven on all hardware (\(disabledIssueURL)). Keep a backup first. To return to macOS later, a DFU erase and restore is required.
    """
  static let missingRecoveryKeyWarning =
    """
    WARNING — PAIRED 1TR LOCKOUT RISK (issue #423):
      This installation's Data volume has no PersonalRecovery or iCloudRecovery FileVault recovery record, and --accept-missing-recovery-key waived that check.
      Real-hardware tests showed that deleting macOS without a FileVault recovery key can leave paired 1TR (Options → Utilities → Terminal) locked at Recovery Assistant's "Your Mac has no volumes to recover." screen with only Erase Mac available, preventing future bputil/kmutil startup-security changes.
      System Recovery / DFU restore notice: if paired 1TR locks out, use Apple System Recovery (if available) or perform a DFU erase and restore from another Mac (Finder / Apple Configurator) or Linux (idevicerestore -e -R), which erases the Mac including Aurora.
    """
  static let unverifiedActivationLockWarning =
    """
    WARNING — ACTIVATION LOCK NOT HARDWARE-VERIFIED IN RECOVERY:
      /usr/sbin/system_profiler is absent in this Recovery environment, and --accept-unverified-activation-lock waived the hardware Activation Lock query.
      NVRAM confirmed fmm-mobileme-token-FMM is absent, but Apple silicon Activation Lock cannot always be detected from NVRAM alone.
      Confirm Find My Mac / Activation Lock is OFF in macOS (System Settings → Apple Account → iCloud → Find My Mac) or at icloud.com/find before removing macOS, or restoring this Mac later will require that Apple Account.
    """

  static func requireEnabled(_ options: MacOSRemovalOptions = MacOSRemovalOptions()) throws {
    guard isEnabled || options.acceptRecoveryLockoutRisk else {
      throw MacOSRemovalRefusal(message: disabledMessage)
    }
  }

  static func parseCLIArguments(_ arguments: [String]) throws
    -> (dryRun: Bool, options: MacOSRemovalOptions)
  {
    let usage =
      "Usage: aura remove-macos [--dry-run] [--accept-recovery-lockout-risk] [--accept-missing-recovery-key] [--accept-unverified-activation-lock]"
    var dryRun = false
    var options = MacOSRemovalOptions()
    for argument in arguments {
      switch argument {
      case "--dry-run":
        guard !dryRun else { throw MacOSRemovalRefusal(message: usage) }
        dryRun = true
      case "--accept-recovery-lockout-risk":
        guard !options.acceptRecoveryLockoutRisk else {
          throw MacOSRemovalRefusal(message: usage)
        }
        options.acceptRecoveryLockoutRisk = true
      case "--accept-missing-recovery-key":
        guard !options.acceptMissingRecoveryKey else {
          throw MacOSRemovalRefusal(message: usage)
        }
        options.acceptMissingRecoveryKey = true
      case "--accept-unverified-activation-lock":
        guard !options.acceptUnverifiedActivationLock else {
          throw MacOSRemovalRefusal(message: usage)
        }
        options.acceptUnverifiedActivationLock = true
      default:
        throw MacOSRemovalRefusal(message: usage)
      }
    }
    return (dryRun, options)
  }

  /// Preboot recovery metadata files expected under `Preboot/<group>/var/db/`.
  static let requiredPrebootFiles = [
    "AdminUserRecoveryInfo.plist",
    "AllUsersInfo.plist",
    "CryptoUserInfo.plist",
    "secureaccesstoken.plist",
  ]

  /// Typed in full to confirm. Lower case, so caps lock can't make it differ.
  static let phrase = "remove macos and all its data"

  /// The typed confirmation, ignoring spaces around it and nothing else.
  static func confirms(_ typed: String) -> Bool {
    typed.trimmingCharacters(in: .whitespaces) == phrase
  }

  /// Shell-quote one path for a command the owner can copy into Terminal.
  static func shellQuoted(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  /// The explicit finalization command for this installation's `aura` script.
  static func finishAccountCommand(volumeName: String) -> String {
    shellQuoted("/Volumes/" + volumeName + "/aura") + " finish-recovery-account"
  }

  /// The owner step before removal, from the recovery account's recorded
  /// phase (nil: never started). Only a finalized account, which Recovery has
  /// also read back as an APFS volume owner, may stand alone after macOS.
  static func ownerGate(phase: String?, volumeName: String = "Aurora") -> MacOSRemovalNeedsOwner? {
    let finish = finishAccountCommand(volumeName: volumeName)
    switch phase {
    case "finalized": return nil
    case nil:
      return MacOSRemovalNeedsOwner(
        canCreate: true, canResume: false,
        message:
          "This installation has no recovery account of its own yet. Create it first (Aurora Installer → Utilities → Create Recovery Account…), authorize it in Startup Disk, and finish it after that restart with `\(finish)`. macOS was not removed, because without that account nobody could change this Mac’s startup security afterwards."
      )
    case "allocating", "creating":
      return MacOSRemovalNeedsOwner(
        canCreate: false, canResume: true,
        message:
          "This installation’s recovery account wasn’t finished. Finish it in Aurora Installer (or with `\(finish)` in this Recovery’s Terminal), authorize it in Startup Disk, then run `\(finish)` once more after that restart. macOS was not removed."
      )
    case "prepared", "awaiting-ownership":
      return MacOSRemovalNeedsOwner(
        canCreate: false, canResume: true,
        message:
          "This installation’s recovery account still needs the finalization pass that follows Startup Disk authorization. If you have not authorized it yet, restart, choose this installation in Startup Disk and authorize the account there. Startup Disk restarts the Mac immediately: open this installation’s Recovery again and finish the account in Aurora Installer (or with `\(finish)` in Terminal) before trying removal again. macOS was not removed."
      )
    default:
      return MacOSRemovalNeedsOwner(
        canCreate: false, canResume: false,
        message:
          "This installation’s recovery account is in an unknown state. Save Window → Installer Log and ask for help before changing anything. macOS was not removed."
      )
    }
  }

  /// What the owner is told before typing the phrase, in the CLI and the app.
  static func consequences(owner: String) -> String {
    """
    This deletes macOS, its apps and every file in it, for good. After this:
      - macOS and macOS apps are gone. Aurora is the only system on this Mac.
      - Apple's macOS and firmware updates no longer arrive by themselves. The Mac's
        system firmware stays at its current version; Aurora's startup firmware is
        updated by Aurora Installer's startup-firmware path.
      - Startup security changes need \(owner)'s password, in this Recovery.
      - Make sure Find My Mac / Activation Lock is off in macOS (System Settings →
        Apple Account → iCloud → Find My Mac) or at icloud.com/find before removing
        macOS, as Apple silicon Activation Lock cannot always be detected from NVRAM alone.
      - To get macOS back you erase the Mac in DFU mode (a second Mac with Finder or
        Apple Configurator, or a Linux computer with idevicerestore) and restore it.
    """
  }

  /// Recognized APFS recovery records. Presence alone cannot establish login.
  static let recoveryKeyUserTypes: Set<String> = [
    "PersonalRecovery",
    "Personal Recovery Key",
    "iCloudRecovery",
    "iCloud Recovery",
  ]

  /// Read the owner and recovery records from the same Data volume inventory.
  /// A recovery user can itself have VolumeOwner set, but it cannot stand in
  /// for the finalized local account. Record presence does not prove that
  /// Recovery Assistant will authenticate the owner after removal.
  struct RecoveryUsers {
    let hasLocalOwner: Bool
    let hasRecoveryRecord: Bool

    init?(generatedUID: String, usersPlist: [String: Any]) {
      func identity(_ value: Any?) -> UUID? {
        guard let raw = value as? String, let id = UUID(uuidString: raw),
          raw.utf8.count == 36, id.uuidString == raw.uppercased(),
          id.uuidString != "00000000-0000-0000-0000-000000000000"
        else { return nil }
        return id
      }
      guard let owner = identity(generatedUID), let users = usersPlist["Users"] as? [[String: Any]],
        !users.isEmpty
      else { return nil }

      var seen = Set<UUID>()
      var localOwner = false
      var recoveryRecord = false
      for user in users {
        guard let id = identity(user["APFSCryptoUserUUID"]), seen.insert(id).inserted,
          let type = user["APFSCryptoUserType"] as? String, !type.isEmpty
        else { return nil }
        if id == owner {
          guard type == "LocalOpenDirectory" || type == "Local Open Directory User",
            let flag = user["VolumeOwner"] as? NSNumber,
            CFGetTypeID(flag) == CFBooleanGetTypeID()
          else { return nil }
          localOwner = flag.boolValue
        } else if MacOSRemoval.recoveryKeyUserTypes.contains(type) {
          recoveryRecord = true
        }
      }
      hasLocalOwner = localOwner
      hasRecoveryRecord = recoveryRecord
    }
  }

  /// Necessary metadata checks only. Keep the separate release gate in place
  /// until standalone Recovery has been demonstrated on hardware.
  @discardableResult
  static func requireRecoveryReady(
    _ readiness: WholeDiskRecoveryReadiness, owner: String, generatedUID: String,
    usersPlist: [String: Any], acceptMissingRecoveryKey: Bool = false
  ) throws -> RecoveryReadinessResult {
    if readiness.hasInstallMarker || !readiness.hasSystemVersion
      || readiness.hasDisabledSystemVersion
    {
      throw MacOSRemovalRefusal(
        message:
          "This installation’s startup container is still marked as installing (.IAPhysicalMedia present or SystemVersion.plist hidden). Finish recovery account setup in this Recovery first. macOS was not removed."
      )
    }
    if !readiness.missingPrebootFiles.isEmpty {
      let names = readiness.missingPrebootFiles.sorted().joined(separator: ", ")
      throw MacOSRemovalRefusal(
        message:
          "This installation’s Preboot recovery metadata is incomplete (missing or mismatched: \(names)). Finish recovery account setup in this Recovery first. macOS was not removed."
      )
    }
    guard let records = RecoveryUsers(generatedUID: generatedUID, usersPlist: usersPlist) else {
      throw MacOSRemovalRefusal(
        message:
          "The APFS user records on this installation’s Data volume are incomplete or ambiguous. Keep macOS and ask for help. macOS was not removed."
      )
    }
    guard records.hasLocalOwner else {
      throw MacOSRemovalRefusal(
        message:
          "\(owner) is not listed as an APFS volume owner of this installation’s Data volume. Authorize \(owner) in Startup Disk first. macOS was not removed."
      )
    }
    if !records.hasRecoveryRecord {
      guard acceptMissingRecoveryKey else {
        throw MacOSRemovalRefusal(
          message:
            "This installation’s Data volume has no recognized personal or iCloud FileVault recovery record. Removing macOS could leave only Erase Mac in Recovery Assistant and prevent future startup security changes. macOS was not removed."
        )
      }
      return RecoveryReadinessResult(waivedMissingRecoveryKey: true)
    }
    return RecoveryReadinessResult(waivedMissingRecoveryKey: false)
  }

  static func plan(_ layout: WholeDiskLayout, installation: WholeDiskInstallation) throws
    -> MacOSRemovalPlan
  {
    func refuse(_ message: String) -> MacOSRemovalRefusal { MacOSRemovalRefusal(message: message) }
    let parts = layout.partitions.sorted { $0.offset < $1.offset }
    guard parts.count >= 4, let first = parts.first, let last = parts.last else {
      throw refuse(
        "This disk doesn’t have the layout of an Apple silicon Mac with Aurora installed.")
    }
    for (a, b) in zip(parts, parts.dropFirst()) where a.end > b.offset {
      throw refuse("Partitions \(a.identifier) and \(b.identifier) overlap. Nothing was changed.")
    }
    guard first.type == "Apple_APFS_ISC" else {
      throw refuse("The first partition isn’t Apple’s system container (iSC). Nothing was changed.")
    }
    guard last.type == "Apple_APFS_Recovery" else {
      throw refuse("The last partition isn’t Apple’s System Recovery. Nothing was changed.")
    }
    guard
      parts.filter({ $0.type == "Apple_APFS_ISC" }).count == 1,
      parts.filter({ $0.type == "Apple_APFS_Recovery" }).count == 1
    else {
      throw refuse(
        "This disk has more than one Apple system or Recovery container. Nothing was changed.")
    }
    func container(of part: WholeDiskPartition) -> [WholeDiskContainer] {
      layout.containers.filter { $0.storeUUID == part.uuid }
    }
    // This installation: its System volume, in its own group.
    let own = layout.containers.filter { c in
      c.volumes.contains {
        $0.uuid == installation.systemUUID && $0.group == installation.groupUUID
          && $0.roles.contains("System")
      }
    }
    guard own.count == 1, let ownStore = parts.first(where: { $0.uuid == own[0].storeUUID })
    else {
      throw refuse("This installation’s startup container couldn’t be found on this disk.")
    }
    guard parts.contains(where: { $0.uuid == installation.espUUID && $0.type == "EFI" }) else {
      throw refuse("This installation’s EFI partition couldn’t be found on this disk.")
    }
    var macOS = [(WholeDiskContainer, WholeDiskPartition)]()
    var otherStartup = [WholeDiskContainer]()
    for part in parts.dropFirst().dropLast() where part.type == "Apple_APFS" {
      let found = container(of: part)
      guard found.count == 1 else {
        throw refuse(
          "\(part.identifier) couldn’t be listed as one APFS container, so its contents can’t be reviewed. Nothing was changed."
        )
      }
      let c = found[0]
      if c.uuid == own[0].uuid { continue }
      if c.looksLikeMacOS {
        if let problem = c.macOSProblem {
          let names = c.volumes.map { "“\($0.name)”" }.joined(separator: ", ")
          throw refuse(
            "\(part.identifier) holds macOS together with something else: \(problem). Deleting it would delete every volume in it (\(names)), so nothing was changed. Move or delete the extra volumes in macOS first."
          )
        }
        macOS.append((c, part))
      } else if c.volumes.contains(where: { $0.roles.contains("System") }) {
        otherStartup.append(c)
      }
    }
    guard !macOS.isEmpty else {
      throw refuse("There is no macOS on this disk to remove.")
    }
    guard macOS.count == 1 else {
      throw refuse(
        "This disk has \(macOS.count) macOS installations. Remove the extra ones with Aurora Installer’s Erase first, so it’s clear which one goes."
      )
    }
    let (target, partition) = macOS[0]
    guard partition.uuid != ownStore.uuid, partition.uuid != installation.espUUID else {
      throw refuse("The macOS container is this installation’s own. Nothing was changed.")
    }
    return MacOSRemovalPlan(
      disk: layout.disk, macOS: target, partition: partition,
      kept: parts.filter { $0.uuid != partition.uuid }, installationStoreUUID: ownStore.uuid,
      espUUID: installation.espUUID, otherStartupContainers: otherStartup,
      retainedRecovery: try recoveryIdentities(layout, startup: ownStore.uuid))
  }

  /// Bind both retained Recovery volumes to their own physical stores.
  /// diskutil can renumber synthesized disks. BSD names and display names
  /// are not stable identifiers. This does not establish owner access.
  private static func recoveryIdentities(_ layout: WholeDiskLayout, startup: String) throws
    -> [String: String]
  {
    let failure = MacOSRemovalRefusal(
      message: "Couldn’t uniquely identify Apple System Recovery and Aurora’s paired Recovery.")
    let fallback = layout.partitions.filter { $0.type == "Apple_APFS_Recovery" }
    guard fallback.count == 1, fallback[0].uuid != startup,
      layout.partitions.filter({ $0.uuid == startup && $0.type == "Apple_APFS" }).count == 1
    else { throw failure }

    let volumes = layout.containers.flatMap(\.volumes)
    let ids = (layout.partitions.map(\.uuid) + layout.containers.map(\.uuid) + volumes.map(\.uuid))
      .map { $0.uppercased() }
    let groups = volumes.compactMap(\.group).map { $0.uppercased() }
    func valid(_ id: String) -> Bool {
      UUID(uuidString: id)?.uuidString == id && id != "00000000-0000-0000-0000-000000000000"
    }
    var result = [String: String]()
    for (role, store) in [("system", fallback[0].uuid), ("aurora", startup)] {
      let matches = layout.containers.filter { $0.storeUUID == store }
      guard matches.count == 1, let container = matches.first else { throw failure }
      func only(_ role: String) throws -> WholeDiskVolume {
        let matches = container.volumes.filter { $0.roles.contains(role) }
        guard matches.count == 1, let volume = matches.first, volume.roles == [role] else {
          throw failure
        }
        return volume
      }
      let recovery = try only("Recovery")
      guard recovery.group == nil else { throw failure }
      var fields = ["Store": store, "Container": container.uuid, "Volume": recovery.uuid]
      if store == startup {
        // The paired environment also depends on this System/Data group
        // and its Preboot records. Some Macs use the Data UUID as the group.
        let system = try only("System")
        let data = try only("Data")
        let preboot = try only("Preboot")
        guard let group = system.group, valid(group), data.group == group, preboot.group == nil,
          groups.filter({ $0 == group }).count == 2,
          group == data.uuid || !ids.contains(group)
        else { throw failure }
        result["auroraGroup"] = group
        fields["System"] = system.uuid
        fields["Data"] = data.uuid
        fields["Preboot"] = preboot.uuid
      }
      for (field, identifier) in fields {
        guard valid(identifier), ids.filter({ $0 == identifier }).count == 1,
          !groups.contains(identifier) || (field == "Data" && identifier == result["auroraGroup"])
        else { throw failure }
        result[role + field] = identifier
      }
    }
    return result
  }

  /// A second reading of the disk must equal the planned one before deletion.
  static func requireUnchanged(
    _ reviewed: MacOSRemovalPlan, now layout: WholeDiskLayout,
    installation: WholeDiskInstallation
  ) throws {
    guard try plan(layout, installation: installation) == reviewed else {
      throw MacOSRemovalRefusal(
        message: "The disk changed since it was reviewed. Nothing was changed; review it again.")
    }
  }

  /// After deletion: the macOS partition is gone and every kept partition is
  /// exactly where and what it was. Nothing new appeared.
  static func verifyRemoved(_ plan: MacOSRemovalPlan, after layout: WholeDiskLayout) throws {
    let parts = layout.partitions.sorted { $0.offset < $1.offset }
    guard layout.disk == plan.disk else {
      throw MacOSRemovalRefusal(message: "The internal disk changed identity during removal.")
    }
    guard !parts.contains(where: { $0.uuid == plan.partition.uuid }),
      !layout.containers.contains(where: { $0.uuid == plan.macOS.uuid })
    else {
      throw MacOSRemovalRefusal(message: "The macOS container is still on the disk.")
    }
    guard
      parts.map({ [$0.uuid, $0.type, String($0.offset), String($0.size)] })
        == plan.kept.map({ [$0.uuid, $0.type, String($0.offset), String($0.size)] })
    else {
      throw MacOSRemovalRefusal(
        message:
          "The partitions that had to stay changed during removal. Don’t restart; save the Installer Log."
      )
    }
    guard
      (try? recoveryIdentities(layout, startup: plan.installationStoreUUID))
        == plan.retainedRecovery
    else {
      throw MacOSRemovalRefusal(
        message:
          "A retained Recovery identity is missing or changed. Don’t restart. Save the Installer Log."
      )
    }
  }

  /// The free extent the deletion leaves, joined with free space either side.
  static func freedExtent(_ plan: MacOSRemovalPlan) -> (offset: UInt64, size: UInt64) {
    let before = plan.kept.filter { $0.end <= plan.partition.offset }.map(\.end).max() ?? 0
    let after =
      plan.kept.filter { $0.offset >= plan.partition.end }.map(\.offset).min()
      ?? plan.partition.end
    return (before, after - before)
  }

  /// What `aura remove-macos --dry-run` prints, and what the confirmation shows.
  static func describe(_ plan: MacOSRemovalPlan) -> String {
    func gb(_ bytes: UInt64) -> String { String(format: "%.1f GB", Double(bytes) / 1e9) }
    var lines = [String]()
    lines.append("WILL BE DELETED, with all its data:")
    lines.append(
      "  \(plan.partition.identifier)  \(gb(plan.partition.size))  APFS container \(plan.macOS.uuid) (partition \(plan.partition.uuid))"
    )
    for v in plan.macOS.volumes.sorted(by: { $0.name < $1.name }) {
      lines.append("    volume “\(v.name)” (\(v.roles.joined(separator: ", ")))")
    }
    lines.append("KEPT, unchanged:")
    for p in plan.kept {
      var what = p.type
      if p.type == "Apple_APFS_ISC" {
        what = "Apple system container (iSC: LocalPolicy, xART, Hardware)"
      }
      if p.type == "Apple_APFS_Recovery" { what = "Apple System Recovery" }
      if p.uuid == plan.installationStoreUUID { what = "Aurora startup container and its Recovery" }
      if p.uuid == plan.espUUID { what = "Aurora EFI partition" }
      if plan.otherStartupContainers.contains(where: { $0.storeUUID == p.uuid }) {
        what = "another startup container"
      }
      lines.append("  \(p.identifier)  \(gb(p.size))  \(what)")
    }
    let free = freedExtent(plan)
    lines.append(
      "FREED: \(gb(free.size)) at byte offset \(free.offset). Restart into Fedora Aurora and run Step 3 (bash /run/media/$USER/AURORA1TR/3-FINISH-IN-FEDORA.sh) to reclaim it."
    )
    return lines.joined(separator: "\n")
  }

  /// Find My, from the firmware variables (`nvram -x -p`). Its token stays in
  /// NVRAM while Find My is on on Macs that store it there.
  static func findMyOn(nvram: [String: Any]) -> Bool {
    nvram.keys.contains {
      $0 == "fmm-mobileme-token-FMM" || $0.hasSuffix(":fmm-mobileme-token-FMM")
    }
  }

  /// Activation Lock / Find My status from both NVRAM and `system_profiler
  /// SPHardwareDataType -xml`. Fails closed whenever NVRAM shows a Find My
  /// token or the hardware data does not explicitly report
  /// `activation_lock_disabled`: a missing or unreadable status is not evidence
  /// that Activation Lock is off.
  static func activationLockBlocked(
    nvram: [String: Any], hardwareProfile: [[String: Any]]?
  ) -> Bool {
    if findMyOn(nvram: nvram) { return true }
    guard let hardwareProfile, !hardwareProfile.isEmpty else { return true }
    var explicitlyDisabled = false
    for section in hardwareProfile {
      guard let items = section["_items"] as? [[String: Any]], !items.isEmpty else {
        return true
      }
      for item in items {
        guard let raw = item["activation_lock_status"] as? String else { return true }
        if raw.lowercased() != "activation_lock_disabled" { return true }
        explicitlyDisabled = true
      }
    }
    return !explicitlyDisabled
  }

  /// Enforces Activation Lock / Find My safety for macOS removal.
  /// - NVRAM `fmm-mobileme-token-FMM` always blocks (never waivable).
  /// - A present `/usr/sbin/system_profiler` (`.profile` or `.unreadable`)
  ///   always fails closed unless every hardware item explicitly reports
  ///   `activation_lock_disabled` (never waivable).
  /// - Genuine absence of `/usr/sbin/system_profiler` (`.profilerAbsent`)
  ///   refuses unless `acceptUnverifiedActivationLock` is explicitly true.
  @discardableResult
  static func requireActivationLockOff(
    nvram: [String: Any],
    hardwareProbe: HardwareActivationLockProbe,
    acceptUnverifiedActivationLock: Bool = false
  ) throws -> ActivationLockCheckResult {
    guard !findMyOn(nvram: nvram) else {
      throw MacOSRemovalRefusal(
        message:
          "Find My is on for this Mac. Turn it off in macOS (System Settings → your name → iCloud → Find My Mac) or remove this Mac at icloud.com/find first: once macOS is gone, restoring this Mac would need that Apple Account. macOS was not removed."
      )
    }
    switch hardwareProbe {
    case .profile(let hardwareProfile):
      guard !activationLockBlocked(nvram: nvram, hardwareProfile: hardwareProfile) else {
        throw MacOSRemovalRefusal(
          message:
            "Find My / Activation Lock is enabled or could not be confirmed disabled on this Mac. Turn it off in macOS (System Settings → your name → iCloud → Find My Mac) or remove this Mac at icloud.com/find first: once macOS is gone, restoring this Mac would need that Apple Account. macOS was not removed."
        )
      }
      return ActivationLockCheckResult(waivedUnverifiedActivationLock: false)
    case .unreadable:
      throw MacOSRemovalRefusal(
        message:
          "This Mac’s Activation Lock status couldn’t be read. Confirm Find My Mac is off in macOS or at icloud.com/find, then try again in this Recovery. macOS was not removed."
      )
    case .profilerAbsent:
      guard acceptUnverifiedActivationLock else {
        throw MacOSRemovalRefusal(
          message:
            "/usr/sbin/system_profiler is absent in this Recovery environment (NVRAM fmm-mobileme-token-FMM is absent), so Activation Lock couldn’t be hardware-verified. Confirm Find My Mac / Activation Lock is off in macOS or at icloud.com/find, then re-run in CLI mode with --accept-unverified-activation-lock. macOS was not removed."
        )
      }
      return ActivationLockCheckResult(waivedUnverifiedActivationLock: true)
    }
  }

  /// The journal written just before `diskutil apfs deleteContainer`.
  static func journal(_ plan: MacOSRemovalPlan, removedAt: Date) -> [String: Any] {
    var journal = claimRecord(plan, removedAt: removedAt)
    journal["phase"] = "deleting"
    journal["disk"] = plan.disk
    journal["retainedRecovery"] = plan.retainedRecovery
    journal["kept"] = plan.kept.map { part -> [String: Any] in
      ["uuid": part.uuid, "type": part.type, "offset": part.offset, "size": part.size]
    }
    return journal
  }

  /// Why the exact one-boot/root layout in a removal journal cannot use the
  /// initramfs path, or nil when it can. This mirrors the Linux
  /// `v2_stage()`/`cmd_initramfs()` preconditions so Recovery never selects a
  /// one-shot marker that the initramfs would have to refuse.
  static func initramfsFallbackReason(_ journal: [String: Any]) -> String? {
    let unsupported = "layout-not-supported"
    let mib = UInt64(1024 * 1024)
    let minClaim = UInt64(1 << 30)
    func alignUp(_ value: UInt64) -> UInt64? {
      let (sum, overflow) = value.addingReportingOverflow(mib - 1)
      guard !overflow else { return nil }
      return sum / mib * mib
    }
    guard let kept = journal["kept"] as? [[String: Any]], kept.count == 6,
      let freeOffset = diskInteger(journal["freeOffset"]),
      let freeSize = diskInteger(journal["freeSize"]), freeSize > 0,
      let installationStore = journal["installationStoreUUID"] as? String,
      let espUUID = journal["espUUID"] as? String
    else { return unsupported }
    let (freeEnd, freeOverflow) = freeOffset.addingReportingOverflow(freeSize)
    guard !freeOverflow else { return unsupported }
    var parts = [WholeDiskPartition]()
    for part in kept {
      guard let type = part["type"] as? String, let uuid = part["uuid"] as? String,
        let offset = diskInteger(part["offset"]), let size = diskInteger(part["size"]), size > 0,
        !offset.addingReportingOverflow(size).overflow
      else { return unsupported }
      parts.append(
        WholeDiskPartition(
          identifier: "", uuid: uuid, type: type, offset: offset, size: size))
    }
    parts.sort { $0.offset < $1.offset }
    let types = [
      "Apple_APFS_ISC", "Apple_APFS", "EFI", "Linux Filesystem", "Linux Filesystem",
      "Apple_APFS_Recovery",
    ]
    guard parts.map(\.type) == types, parts[1].uuid == installationStore,
      parts[2].uuid == espUUID
    else { return unsupported }
    let isc = parts[0]
    let stub = parts[1]
    let esp = parts[2]
    let boot = parts[3]
    let root = parts[4]
    guard isc.end == freeOffset, freeEnd == stub.offset else { return unsupported }
    let chain = [stub, esp, boot, root]
    for (a, b) in zip(chain, chain.dropFirst()) {
      guard b.offset >= a.end, b.offset - a.end < mib else { return unsupported }
    }
    var at = isc.end
    for part in [stub, esp, boot] {
      guard let target = alignUp(at), target >= freeOffset else { return unsupported }
      let (end, overflow) = target.addingReportingOverflow(part.size)
      guard !overflow, end <= freeEnd, end <= part.offset else { return unsupported }
      at = end
    }
    guard let rootStart = alignUp(at), rootStart >= freeOffset, rootStart < root.offset else {
      return unsupported
    }
    let capacity = root.offset - rootStart
    guard capacity >= minClaim else { return unsupported }
    return root.size <= capacity ? nil : "root-too-large"
  }

  /// Whether the journal's layout can use the one-shot initramfs migration.
  static func initramfsRootFits(_ journal: [String: Any]) -> Bool {
    initramfsFallbackReason(journal) == nil
  }

  /// Linux's record (`removed.json`) from the journal, once the deletion verified.
  static func linuxRecord(_ journal: [String: Any], bootMode: BootMode) -> [String: Any] {
    // Never inherit an old one-shot boot request or fallback decision.
    let fields: Set<String> = [
      "schema", "removedPartitionUUID", "removedContainerUUID", "removedOffset", "removedSize",
      "freeOffset", "freeSize", "installationStoreUUID", "espUUID", "removedAt",
    ]
    var record = journal.filter { fields.contains($0.key) }
    record["phase"] = "removed"
    record["boot_mode"] = bootMode == .singleBoot ? "single_boot" : "dual_boot"
    if bootMode == .singleBoot {
      if let fallback = initramfsFallbackReason(journal) {
        record["one_shot_initramfs"] = nil
        record["initramfsFallback"] = fallback
      } else {
        record["one_shot_initramfs"] = true
      }
    }
    return record
  }

  enum Resume: Equatable {
    /// The removal finished before.
    case complete
    /// The container is still there and nothing else changed: the deletion
    /// never started. The journal can go.
    case notStarted
    /// The container is gone and every kept partition is exactly as planned:
    /// write Linux's record and finish.
    case finish

    /// A dry run may report the outcome, but never mutate the journal or ESP.
    func apply(
      dryRun: Bool, discardJournal: () throws -> Void, publishClaim: () throws -> Void
    ) rethrows -> String? {
      switch self {
      case .complete:
        return "macOS was already removed from this Mac."
      case .notStarted:
        if !dryRun { try discardJournal() }
        return nil
      case .finish:
        if dryRun {
          return "Dry run: macOS is gone. The removal record and EFI partition were left unchanged."
        }
        try publishClaim()
        return
          "The interrupted removal of macOS is complete. Restart into Fedora Aurora and run Step 3 (bash /run/media/$USER/AURORA1TR/3-FINISH-IN-FEDORA.sh)."
      }
    }
  }

  /// Result of reading one ESP handoff receipt file, keeping genuine absence
  /// (`ENOENT`) separate from unreadable or malformed files so a terminal
  /// `claimed.json` can never mask a corrupt or conflicting `removed.json`.
  enum ReceiptLoad {
    case absent
    case unreadable(String)
    case record([String: Any])
  }

  /// Strict canonical 36-byte non-zero UUID parsing (rejects embedded NULs,
  /// trailing bytes, or all-zero placeholder UUIDs).
  static func canonicalUUID(_ value: Any?) -> String? {
    guard let raw = value as? String, raw.utf8.count == 36,
      let id = UUID(uuidString: raw), id.uuidString == raw.uppercased(),
      id.uuidString != "00000000-0000-0000-0000-000000000000"
    else { return nil }
    return id.uuidString
  }

  /// Intermediate `claimed.json` phases that are legitimate while `removed.json`
  /// is still present on the EFI partition (synchronized with Fedora
  /// `aurora_whole_disk.py` and `3-FINISH-IN-FEDORA.sh`).
  static let validIntermediateClaimPhases: Set<String> = [
    "moving", "moving-stub", "moved-stub", "moving-esp", "moved-esp",
    "moving-boot", "moved-boot", "moving-root", "moved-root",
    "root-shrinking", "root-shrunk", "root-adding", "root-added",
    "root-removed", "grown",
  ]

  /// Rejects pre-existing or unreadable ESP whole-disk receipts (including an
  /// orphan `grow-luks.json` marker) before a fresh deletion begins so an
  /// existing migration state is never clobbered.
  static func requireNoPreRemovalReceipts(
    removed: ReceiptLoad, claimed: ReceiptLoad, growLuks: ReceiptLoad = .absent
  ) throws {
    if case .absent = removed, case .absent = claimed, case .absent = growLuks { return }
    throw MacOSRemovalRefusal(
      message:
        "An existing or unreadable aurora/whole-disk receipt is already on the EFI partition. Inspect the EFI partition before removing macOS; nothing was changed."
    )
  }

  /// Validates the ESP receipt set before publishing `removed.json` after
  /// deletion (or during `.finish` resume). Any pre-existing `claimed.json`,
  /// `grow-luks.json`, unreadable `removed.json`, or mismatched `removed.json`
  /// refuses.
  static func requireSafePublicationTarget(
    journal: [String: Any], removed: ReceiptLoad, claimed: ReceiptLoad,
    growLuks: ReceiptLoad = .absent
  ) throws {
    guard case .absent = claimed else {
      throw MacOSRemovalRefusal(
        message:
          "aurora/whole-disk/claimed.json already exists or couldn’t be checked on the EFI partition. Do not overwrite handoff state; inspect the EFI partition before rebooting."
      )
    }
    guard case .absent = growLuks else {
      throw MacOSRemovalRefusal(
        message:
          "aurora/whole-disk/grow-luks.json already exists or couldn’t be checked on the EFI partition. Do not overwrite handoff state; inspect the EFI partition before rebooting."
      )
    }
    switch removed {
    case .absent:
      return
    case .unreadable(let reason):
      throw MacOSRemovalRefusal(
        message:
          "aurora/whole-disk/removed.json on the EFI partition is unreadable or malformed (\(reason)). Inspect the EFI partition before rebooting."
      )
    case .record:
      try verifyCompletedHandoffReceipt(
        journal: journal, removed: removed, claimed: .absent, growLuks: .absent)
    }
  }

  /// Validates that an ESP handoff receipt set (`removed.json`, companion
  /// `claimed.json`, and `grow-luks.json`) matches a completed removal journal
  /// before announcing Step 3 readiness. Intermediate `claimed.json` phases are
  /// only valid while a full matching `removed.json` is still present and
  /// `grow-luks.json` is absent. Standalone terminal `claimed.json` is accepted
  /// ONLY when `removed.json` is genuinely absent (preserving post-claim
  /// `grow-luks.json`).
  static func verifyCompletedHandoffReceipt(
    journal: [String: Any], removed: ReceiptLoad, claimed: ReceiptLoad,
    growLuks: ReceiptLoad = .absent
  ) throws {
    guard diskInteger(journal["schema"]) == 1,
      let expectedRemoved = canonicalUUID(journal["removedPartitionUUID"]),
      let expectedContainer = canonicalUUID(journal["removedContainerUUID"]),
      let expectedStore = canonicalUUID(journal["installationStoreUUID"]),
      let expectedESP = canonicalUUID(journal["espUUID"]),
      let expectedRemovedOffset = diskInteger(journal["removedOffset"]),
      let expectedRemovedSize = diskInteger(journal["removedSize"]), expectedRemovedSize > 0,
      let expectedFreeOffset = diskInteger(journal["freeOffset"]),
      let expectedFreeSize = diskInteger(journal["freeSize"]), expectedFreeSize > 0
    else {
      throw MacOSRemovalRefusal(
        message:
          "The completed macOS removal journal is missing partition identity or extent fields. Inspect the EFI partition and disk layout before rebooting."
      )
    }
    switch removed {
    case .record(let removedRecord):
      guard case .absent = growLuks else {
        throw MacOSRemovalRefusal(
          message:
            "aurora/whole-disk/grow-luks.json exists or couldn’t be checked alongside removed.json on the EFI partition. Inspect the EFI partition before rebooting."
        )
      }
      guard diskInteger(removedRecord["schema"]) == 1,
        removedRecord["phase"] as? String == "removed",
        canonicalUUID(removedRecord["removedPartitionUUID"]) == expectedRemoved,
        canonicalUUID(removedRecord["removedContainerUUID"]) == expectedContainer,
        canonicalUUID(removedRecord["installationStoreUUID"]) == expectedStore,
        canonicalUUID(removedRecord["espUUID"]) == expectedESP,
        diskInteger(removedRecord["removedOffset"]) == expectedRemovedOffset,
        diskInteger(removedRecord["removedSize"]) == expectedRemovedSize,
        diskInteger(removedRecord["freeOffset"]) == expectedFreeOffset,
        diskInteger(removedRecord["freeSize"]) == expectedFreeSize
      else {
        throw MacOSRemovalRefusal(
          message:
            "aurora/whole-disk/removed.json on the EFI partition does not match the completed macOS removal journal. Do not assume Fedora is ready for Step 3; inspect the EFI partition and disk layout before rebooting."
        )
      }
      switch claimed {
      case .absent:
        return
      case .unreadable(let reason):
        throw MacOSRemovalRefusal(
          message:
            "aurora/whole-disk/claimed.json on the EFI partition is unreadable or malformed (\(reason)) alongside removed.json. Inspect the EFI partition before rebooting."
        )
      case .record(let claimedRecord):
        guard diskInteger(claimedRecord["schema"]) == 1,
          let phase = claimedRecord["phase"] as? String,
          validIntermediateClaimPhases.contains(phase),
          canonicalUUID(claimedRecord["removedPartitionUUID"]) == expectedRemoved,
          canonicalUUID(claimedRecord["espUUID"]) == expectedESP
        else {
          throw MacOSRemovalRefusal(
            message:
              "aurora/whole-disk/claimed.json on the EFI partition conflicts with removed.json or the completed macOS removal journal. Inspect the EFI partition before rebooting."
          )
        }
        return
      }
    case .unreadable(let reason):
      throw MacOSRemovalRefusal(
        message:
          "aurora/whole-disk/removed.json on the EFI partition is unreadable or malformed (\(reason)). Do not assume Fedora is ready for Step 3; inspect the EFI partition and disk layout before rebooting."
      )
    case .absent:
      break
    }
    if case .record(let claimedRecord) = claimed,
      diskInteger(claimedRecord["schema"]) == 1,
      claimedRecord["phase"] as? String == "claimed",
      canonicalUUID(claimedRecord["removedPartitionUUID"]) == expectedRemoved,
      canonicalUUID(claimedRecord["espUUID"]) == expectedESP
    {
      return
    }
    throw MacOSRemovalRefusal(
      message:
        "macOS was already removed according to the local journal, but no matching aurora/whole-disk/removed.json or terminal claimed.json receipt was found on the EFI partition. Do not assume Fedora is ready for Step 3; inspect the EFI partition and disk layout before rebooting."
    )
  }

  /// What an existing journal means for this installation and this disk.
  /// Anything that doesn't match exactly refuses; nothing is guessed.
  static func resume(
    journal: [String: Any], installation: WholeDiskInstallation, now layout: WholeDiskLayout
  ) throws -> Resume {
    func refuse(_ why: String) -> MacOSRemovalRefusal {
      MacOSRemovalRefusal(
        message:
          "The record of an earlier macOS removal \(why). Nothing more was changed; save Window → Installer Log and ask for help."
      )
    }
    func uuid(_ key: String) -> String? {
      canonicalUUID(journal[key])
    }
    guard diskInteger(journal["schema"]) == 1, let phase = journal["phase"] as? String,
      ["deleting", "complete"].contains(phase)
    else { throw refuse("is unreadable or from another version") }
    guard uuid("espUUID") == installation.espUUID.uppercased() else {
      throw refuse("belongs to another installation")
    }
    let own = layout.containers.filter { c in
      c.volumes.contains {
        $0.uuid == installation.systemUUID && $0.group == installation.groupUUID
          && $0.roles.contains("System")
      }
    }
    guard own.count == 1, uuid("installationStoreUUID") == own[0].storeUUID else {
      throw refuse("names another startup container")
    }
    guard let removed = uuid("removedPartitionUUID"), let container = uuid("removedContainerUUID"),
      let offset = diskInteger(journal["removedOffset"]),
      let size = diskInteger(journal["removedSize"]), size > 0,
      let freeOffset = diskInteger(journal["freeOffset"]),
      let freeSize = diskInteger(journal["freeSize"]), freeSize > 0,
      !offset.addingReportingOverflow(size).overflow,
      !freeOffset.addingReportingOverflow(freeSize).overflow
    else { throw refuse("is incomplete") }
    let parts = layout.partitions.sorted { $0.offset < $1.offset }
    let partition = parts.first { $0.uuid == removed }
    let target = layout.containers.first { $0.uuid == container }
    guard freeOffset <= offset, offset + size <= freeOffset + freeSize,
      freeOffset + freeSize <= layout.diskSize,
      parts.contains(where: { $0.type == "Apple_APFS" && $0.uuid == own[0].storeUUID }),
      parts.contains(where: { $0.type == "EFI" && $0.uuid == installation.espUUID })
    else { throw refuse("doesn’t match the disk") }
    // Never fill in an older journal from the disk it is meant to verify.
    guard let reviewed = journal["retainedRecovery"] as? [String: String] else {
      throw refuse("has no retained Recovery identities for automatic resume")
    }
    guard (try? recoveryIdentities(layout, startup: own[0].storeUUID)) == reviewed
    else { throw refuse("doesn’t match the retained Recovery identities") }
    if phase == "complete" {
      // Linux can move Aurora and grow the root. The two Apple partitions
      // at the outer edges must retain their original identities and extents.
      guard partition == nil, target == nil else { throw refuse("doesn’t match the disk") }
      guard let kept = journal["kept"] as? [[String: Any]], let first = parts.first,
        let last = parts.last
      else { throw refuse("is incomplete") }
      for (part, type) in [(first, "Apple_APFS_ISC"), (last, "Apple_APFS_Recovery")] {
        let saved = kept.filter { $0["type"] as? String == type }
        guard part.type == type, parts.filter({ $0.type == type }).count == 1,
          saved.count == 1, let entry = saved.first, entry["uuid"] as? String == part.uuid,
          diskInteger(entry["offset"]) == part.offset, diskInteger(entry["size"]) == part.size
        else { throw refuse("doesn’t match the retained Apple partitions") }
      }
      return .complete
    }
    guard journal["disk"] as? String == layout.disk,
      let keptRaw = journal["kept"] as? [[String: Any]], !keptRaw.isEmpty
    else { throw refuse("is incomplete") }
    var kept = [[String]]()
    for k in keptRaw {
      guard let id = k["uuid"] as? String, let type = k["type"] as? String,
        let offset = diskInteger(k["offset"]), let size = diskInteger(k["size"])
      else { throw refuse("is incomplete") }
      kept.append([id.uppercased(), type, String(offset), String(size)])
    }
    let remaining = parts.filter { $0.uuid != removed }
    let others = remaining.map {
      [$0.uuid, $0.type, String($0.offset), String($0.size)]
    }
    // Only the full gap between the two adjacent kept partitions can be
    // handed to Linux. Never publish offsets copied blindly from a journal.
    guard others == kept,
      zip(remaining, remaining.dropFirst()).contains(where: {
        $0.end == freeOffset && $1.offset == freeOffset + freeSize
      })
    else { throw refuse("doesn’t match the disk") }
    switch (partition, target) {
    case (let part?, let apfs?):
      guard part.type == "Apple_APFS", part.offset == offset, part.size == size,
        apfs.storeUUID == part.uuid, apfs.holdsMacOS
      else { throw refuse("doesn’t match the disk") }
      return .notStarted
    case (nil, nil): return .finish
    default: throw refuse("doesn’t match the disk (the macOS container is half there)")
    }
  }

  /// The record left on the EFI partition for Linux, at
  /// `aurora/whole-disk/removed.json`. Linux claims only this extent.
  static func claimRecord(_ plan: MacOSRemovalPlan, removedAt: Date) -> [String: Any] {
    let free = freedExtent(plan)
    return [
      "schema": 1,
      "removedPartitionUUID": plan.partition.uuid,
      "removedContainerUUID": plan.macOS.uuid,
      "removedOffset": plan.partition.offset,
      "removedSize": plan.partition.size,
      "freeOffset": free.offset,
      "freeSize": free.size,
      "installationStoreUUID": plan.installationStoreUUID,
      "espUUID": plan.espUUID,
      "removedAt": ISO8601DateFormatter().string(from: removedAt),
    ]
  }
}

extension WholeDiskLayout {
  /// Builds the layout from diskutil's own listings: `list -plist internal
  /// physical`, `info -plist` of every partition of `disk`, `apfs list -plist`
  /// and `apfs listVolumeGroups -plist`. Any missing or contradictory field
  /// refuses; nothing is inferred.
  static func parse(
    disk: String, diskSize: UInt64, list: [String: Any], infos: [String: [String: Any]],
    apfs: [String: Any], groups: [String: Any],
    checkStartupVolume: (String, String) throws -> Bool
  ) throws -> WholeDiskLayout {
    func bad(_ what: String) -> MacOSRemovalRefusal {
      MacOSRemovalRefusal(
        message: "diskutil’s listing of \(what) couldn’t be read. Nothing was changed.")
    }
    func uuid(_ value: Any?) -> String? {
      MacOSRemoval.canonicalUUID(value)
    }
    guard let whole = list["AllDisksAndPartitions"] as? [[String: Any]],
      whole.filter({ $0["DeviceIdentifier"] as? String == disk }).count == 1,
      let entry = whole.first(where: { $0["DeviceIdentifier"] as? String == disk }),
      entry["Content"] as? String == "GUID_partition_scheme",
      let records = entry["Partitions"] as? [[String: Any]], !records.isEmpty, records.count <= 32
    else { throw bad(disk) }
    var parts = [WholeDiskPartition]()
    for record in records {
      guard let id = record["DeviceIdentifier"] as? String, let info = infos[id],
        info["ParentWholeDisk"] as? String == disk, info["DeviceIdentifier"] as? String == id,
        let partUUID = uuid(info["DiskUUID"]), let type = info["Content"] as? String,
        let offset = diskInteger(info["PartitionMapPartitionOffset"]),
        let size = diskInteger(info["Size"]),
        size > 0, !offset.addingReportingOverflow(size).overflow
      else { throw bad(deviceName(record)) }
      parts.append(
        WholeDiskPartition(identifier: id, uuid: partUUID, type: type, offset: offset, size: size))
    }
    guard Set(parts.map(\.uuid)).count == parts.count else { throw bad("partition UUIDs") }
    guard let grouped = groups["Containers"] as? [[String: Any]] else { throw bad("volume groups") }
    guard let raw = apfs["Containers"] as? [[String: Any]] else { throw bad("APFS containers") }
    var containers = [WholeDiskContainer]()
    var storeIDs = Set<String>()
    var containerIDs = Set<String>()
    var references = Set<String>()
    var assigned = Set<String>()
    var groupIDs = Set<String>()
    var volumeIDs = Set<String>()
    for c in raw {
      guard let stores = c["PhysicalStores"] as? [[String: Any]] else {
        throw bad("APFS containers")
      }
      let onDisk = stores.compactMap { s in
        parts.first { $0.identifier == s["DeviceIdentifier"] as? String }
      }
      if onDisk.isEmpty {
        // Only ignore unrelated drives. A stale or missing BSD name must
        // not hide a store that also identifies itself as our partition.
        let designated = c["DesignatedPhysicalStore"] as? String
        let ids = stores.compactMap { uuid($0["DiskUUID"]) }
        guard !parts.contains(where: { $0.identifier == designated || ids.contains($0.uuid) })
        else { throw bad("APFS container stores") }
        continue
      }
      // The listings are separate diskutil calls. A reused BSD name alone
      // cannot bind an APFS container to a reviewed physical partition.
      guard onDisk.count == 1, let store = onDisk.first, stores.count == 1,
        ["Apple_APFS", "Apple_APFS_ISC", "Apple_APFS_Recovery"].contains(store.type),
        uuid(stores[0]["DiskUUID"]) == store.uuid, diskInteger(stores[0]["Size"]) == store.size,
        c["DesignatedPhysicalStore"] as? String == store.identifier,
        storeIDs.insert(store.uuid).inserted,
        let cid = uuid(c["APFSContainerUUID"]), containerIDs.insert(cid).inserted,
        let reference = c["ContainerReference"] as? String, !reference.isEmpty,
        references.insert(reference).inserted, let volumes = c["Volumes"] as? [[String: Any]]
      else { throw bad("APFS container \(c["ContainerReference"] as? String ?? "?")") }
      if let reported = infos[store.identifier]?["APFSContainerReference"] {
        guard reported as? String == reference else { throw bad("APFS container \(reference)") }
      }

      // Require a single row matching both identifiers, even when the store
      // has no groups. A missing or malformed list cannot prove absence.
      let matches = grouped.filter {
        uuid($0["APFSContainerUUID"]) == cid || $0["ContainerReference"] as? String == reference
      }
      guard matches.count == 1, let listing = matches.first,
        uuid(listing["APFSContainerUUID"]) == cid,
        listing["ContainerReference"] as? String == reference,
        let volumeGroups = listing["VolumeGroups"] as? [[String: Any]]
      else { throw bad("volume groups in \(reference)") }
      var groupOf = [String: String]()
      for group in volumeGroups {
        guard let gid = uuid(group["APFSVolumeGroupUUID"]), groupIDs.insert(gid).inserted,
          let members = group["Volumes"] as? [[String: Any]], !members.isEmpty
        else { throw bad("volume groups in \(reference)") }
        for member in members {
          guard let vid = uuid(member["DiskUUID"]), assigned.insert(vid).inserted else {
            throw bad("volume groups in \(reference)")
          }
          let found = volumes.filter { uuid($0["APFSVolumeUUID"]) == vid }
          guard found.count == 1, let volume = found.first else {
            throw bad("volume groups in \(reference)")
          }
          if let id = member["DeviceIdentifier"] {
            guard let name = id as? String, volume["DeviceIdentifier"] as? String == name else {
              throw bad("volume groups in \(reference)")
            }
          }
          if let role = member["Role"] {
            guard let name = role as? String, (volume["Roles"] as? [String])?.contains(name) == true
            else { throw bad("volume groups in \(reference)") }
          }
          groupOf[vid] = gid
        }
      }
      let parsed = try volumes.map { v -> WholeDiskVolume in
        guard let vid = uuid(v["APFSVolumeUUID"]), volumeIDs.insert(vid).inserted,
          let roles = v["Roles"] as? [String]
        else {
          throw bad("APFS volumes in \(reference)")
        }
        return WholeDiskVolume(
          uuid: vid, name: v["Name"] as? String ?? "", roles: roles.sorted(), group: groupOf[vid])
      }
      // Probe only after the physical store was matched to this disk. An
      // unreadable System volume must never be treated as an unmarked one.
      var isStartup = false
      if parsed.contains(where: { $0.roles.contains("Update") }) {
        for system in parsed where system.roles.contains("System") {
          if try checkStartupVolume(system.uuid, reference) { isStartup = true }
        }
      }
      containers.append(
        WholeDiskContainer(
          uuid: cid, reference: reference, storeUUID: store.uuid, volumes: parsed,
          isStartupContainer: isStartup))
    }
    return WholeDiskLayout(
      disk: disk, diskSize: diskSize, partitions: parts.sorted { $0.offset < $1.offset },
      containers: containers.sorted { $0.uuid < $1.uuid })
  }
  private static func deviceName(_ record: [String: Any]) -> String {
    record["DeviceIdentifier"] as? String ?? "a partition"
  }
}
