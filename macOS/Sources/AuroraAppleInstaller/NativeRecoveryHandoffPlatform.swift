#if os(macOS)
  import AuroraFirmware
  import CryptoKit
  import Darwin
  import Foundation
  import OpenDirectory
  import RecoveryAccountCore

  struct NativeHandoffEnvironment: Sendable {
    let snapshot: @Sendable () throws -> RemovalSnapshot
    let device: @Sendable () throws -> String
    let command: @Sendable (String, [String]) throws -> Data
    let ownerUUID: @Sendable (String) throws -> String
    let rawDigest: @Sendable (String, UInt64) throws -> String
    let verifyRecovery: @Sendable (URL, String) throws -> Void
    let owner: uid_t
    let mountRoot: URL
    let sourcePrebootMount: URL
    let verifyMount: @Sendable (Int32, URL, String) throws -> Void
    /// Whether a volume mounted at this directory is one Finder, Spotlight
    /// and the Trash can reach. Fixtures mount nothing, so they say no.
    var mountIsBrowsable: @Sendable (URL) -> Bool = { _ in false }
    /// Whether `disk("/")` answers from the first read in this process
    /// (`RunningSystemInfo`). Its readers use only the running system's
    /// volume group and container, which can't change while macOS runs.
    var keepsRunningSystem = false
    /// The account's own short name for the name the person typed.
    /// OpenDirectory matches names without regard to case and accepts an
    /// account's aliases, so "Mina" signs in as "mina"; macOS keys its
    /// Preboot list of Recovery administrators by the short name.
    var ownerName: @Sendable (String) throws -> String = { $0 }
    /// Runs a read-only diskutil query whose standard output is a property
    /// list. Unlike `command`, which captures standard error with the output,
    /// this keeps them apart as the disk snapshot and the inspection runner
    /// do, so a line diskutil writes to standard error can't make a valid
    /// reply unreadable. Without it, queries go through `command`.
    var query: (@Sendable ([String]) throws -> Data)?
    /// Runs a fixed tool whose failure the caller handles itself, such as an
    /// unmount it tries again. Its failure and what the tool said are logged
    /// as detail; the caller logs the outcome. Without it, `command` runs it.
    var tolerantCommand: (@Sendable (String, [String]) throws -> Data)?

    static var live: Self {
      Self(
        snapshot: {
          var disks = MacRemovalDiskOperator()
          disks.layoutCache = .shared
          return try disks.snapshot(maximumPartitions: 4096)
        },
        device: { try AppleSiliconHostInspector().inspectIdentity().deviceIdentifier },
        command: { try InstallerLoggedCommand.checked($0, $1) },
        ownerUUID: { name in
          let user = try localUser(name, attributes: [kODAttributeTypeGUID])
          let values = try user.values(forAttribute: kODAttributeTypeGUID) as? [String]
          guard values?.count == 1, let value = values?.first, let id = UUID(uuidString: value)
          else {
            throw NativeHandoffValidationError.invalidOwner
          }
          return id.uuidString
        }, rawDigest: { try NativeHandoffRawReader.digest(partition: $0, bytes: $1) },
        verifyRecovery: { try NativeRecoveryTemplate.verify($0, requirement: $1) }, owner: 0,
        mountRoot: URL(fileURLWithPath: "/Volumes"),
        sourcePrebootMount: URL(fileURLWithPath: "/System/Volumes/Preboot"),
        verifyMount: NativeHandoffFileTree.verifyVolumeRoot,
        mountIsBrowsable: NativeHandoffMounts.isBrowsable,
        keepsRunningSystem: true,
        ownerName: { name in
          guard let recordName = try localUser(name, attributes: []).recordName,
            !recordName.isEmpty
          else { throw NativeHandoffValidationError.invalidOwner }
          return recordName
        },
        query: {
          try MacRemovalDiskOperator.systemRun("/usr/sbin/diskutil", $0, timeout: 120)
        },
        tolerantCommand: { try InstallerLoggedCommand.checked($0, $1, failureLevel: .debug) })
    }

    private static func localUser(_ name: String, attributes: [String]) throws -> ODRecord {
      let node = try ODNode(
        session: ODSession.default(), type: ODNodeType(kODNodeTypeLocalNodes))
      return try node.record(
        withRecordType: kODRecordTypeUsers, name: name, attributes: attributes)
    }

    func plist(_ arguments: [String]) throws -> [String: Any] {
      try Self.dictionary(try query?(arguments) ?? command("/usr/sbin/diskutil", arguments))
    }
    func disk(_ identifier: String) throws -> [String: Any] {
      let arguments = ["info", "-plist", identifier]
      guard keepsRunningSystem, identifier == "/" else { return try plist(arguments) }
      return try RunningSystemInfo.read { try plist(arguments) }
    }
    private static func dictionary(_ output: Data) throws -> [String: Any] {
      guard
        let value = try PropertyListSerialization.propertyList(from: output, format: nil)
          as? [String: Any]
      else {
        throw NativeHandoffValidationError.invalidTarget
      }
      return value
    }
  }

  /// The running system's volume group and APFS container, from the first
  /// `diskutil info -plist /` in this process that names both validly, for
  /// `NativeHandoffEnvironment.keepsRunningSystem`. Neither can change while
  /// macOS runs; the owner check used to read them three times a step. Only
  /// that validated identity is kept: a reply without it is handed back as
  /// it came, for the caller to refuse, and the next call reads again.
  enum RunningSystemInfo {
    struct Identity: Equatable, Sendable {
      let volumeGroup: String
      let containerReference: String

      init?(_ info: [String: Any]) {
        guard let group = info["APFSVolumeGroupID"] as? String,
          let uuid = UUID(uuidString: group),
          let reference = info["APFSContainerReference"] as? String,
          NativeInspectionCommands.identifier(reference)
        else { return nil }
        volumeGroup = uuid.uuidString
        containerReference = reference
      }

      var info: [String: Any] {
        ["APFSVolumeGroupID": volumeGroup, "APFSContainerReference": containerReference]
      }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var kept: Identity?

    static func read(_ query: () throws -> [String: Any]) throws -> [String: Any] {
      if let kept = lock.withLock({ kept }) { return kept.info }
      let info = try query()
      guard let identity = Identity(info) else { return info }
      lock.withLock { kept = kept ?? identity }
      return identity.info
    }

    /// For tests.
    static func forget() { lock.withLock { kept = nil } }
  }

  final class NativeHandoffMounts: @unchecked Sendable {
    private struct Owned {
      let identifier: String
      let uuidKey: String
      let uuid: String
      let mountPath: String
      /// Mounted out of sight (`nobrowse`), as only the installation's own
      /// Linux ESP is: nothing of the person's can be open on it, so a
      /// forced unmount is the last resort when diskutil refuses.
      let forceable: Bool
    }
    private enum MountIdentity {
      case unmounted
      case matching(URL)
      case changed(String)
      case unknown
    }
    let environment: NativeHandoffEnvironment
    private let lock = NSLock()
    private var owned = [Owned]()
    /// Pauses before each further unmount attempt. A volume that was just
    /// written can stay busy for a moment (macOS's file system service still
    /// flushing it, fseventsd), and diskutil refuses to unmount it then.
    var retryDelays: [TimeInterval] = [0.2, 0.5, 1.0]
    var pause: @Sendable (TimeInterval) -> Void = { usleep(useconds_t($0 * 1_000_000)) }
    init(_ environment: NativeHandoffEnvironment) { self.environment = environment }
    deinit { unmountOwned() }

    /// Unmounts every volume these mounts mounted, newest first. A caller
    /// calls this once nothing it opened on them is open any more; otherwise
    /// it runs when the mounts are released. diskutil's refusal is logged with
    /// its reason; a refused unmount is tried again after a short pause, and
    /// an out-of-sight ESP is finally unmounted with `force`.
    func unmountOwned() {
      let volumes = lock.withLock {
        defer { owned.removeAll() }
        return owned
      }
      for volume in volumes.reversed() { unmount(volume) }
    }

    private func mountIdentity(of volume: Owned) -> MountIdentity {
      guard let info = try? environment.disk(volume.identifier) else { return .unknown }
      guard let mount = info["MountPoint"] as? String, !mount.isEmpty else { return .unmounted }
      guard (info[volume.uuidKey] as? String)?.uppercased() == volume.uuid else {
        return .changed("its \(volume.uuidKey) changed")
      }
      let url = URL(fileURLWithPath: mount, isDirectory: true)
      guard url.standardizedFileURL.path == volume.mountPath else {
        return .changed("it moved to another mount point")
      }
      return .matching(url)
    }

    private func unmount(_ volume: Owned) {
      let identifier = volume.identifier
      let run = environment.tolerantCommand ?? environment.command
      let plainAttempts = 1 + retryDelays.count
      for attempt in 0..<plainAttempts {
        if attempt > 0 {
          switch mountIdentity(of: volume) {
          case .unmounted:
            InstallerLog.record(
              .debug, source: "diskutil", "\(identifier) is no longer mounted")
            return
          case .changed(let reason):
            InstallerLog.record(
              .progress, source: "diskutil",
              "Stopped unmounting \(identifier): \(reason)")
            return
          case .matching, .unknown:
            break
          }
          pause(retryDelays[attempt - 1])
        }
        switch mountIdentity(of: volume) {
        case .unmounted:
          InstallerLog.record(
            .debug, source: "diskutil", "\(identifier) is no longer mounted")
          return
        case .changed(let reason):
          InstallerLog.record(
            .progress, source: "diskutil",
            "Stopped unmounting \(identifier): \(reason)")
          return
        case .unknown:
          InstallerLog.record(
            .debug, source: "diskutil",
            "Skipped unmounting \(identifier) on attempt \(attempt + 1): "
              + "couldn't verify its identity")
          continue
        case .matching:
          break
        }
        do {
          _ = try run("/usr/sbin/diskutil", ["unmount", identifier])
          if attempt > 0 {
            InstallerLog.record(
              .progress, source: "diskutil",
              "Unmounted \(identifier) on attempt \(attempt + 1)")
          }
          return
        } catch {
          continue
        }
      }
      if volume.forceable {
        switch mountIdentity(of: volume) {
        case .unmounted:
          InstallerLog.record(
            .debug, source: "diskutil", "\(identifier) is no longer mounted")
          return
        case .changed(let reason):
          InstallerLog.record(
            .progress, source: "diskutil",
            "Skipped forced unmount of \(identifier): \(reason)")
          return
        case .unknown:
          InstallerLog.record(
            .error, source: "diskutil",
            "Skipped forced unmount of \(identifier): couldn't verify its identity")
          return
        case .matching(let mountPoint):
          if environment.mountIsBrowsable(mountPoint) {
            InstallerLog.record(
              .progress, source: "diskutil",
              "Skipped forced unmount of \(identifier): it is now mounted browsably")
            return
          }
          do {
            _ = try run("/usr/sbin/diskutil", ["unmount", "force", identifier])
            InstallerLog.record(
              .progress, source: "diskutil",
              "Unmounted \(identifier) on attempt \(plainAttempts + 1) (forced: it stayed busy)")
            return
          } catch {
            break
          }
        }
      }
      let totalAttempts = plainAttempts + (volume.forceable ? 1 : 0)
      InstallerLog.record(
        .error, source: "diskutil",
        "Couldn't unmount \(identifier) after \(totalAttempts) attempts; it stays mounted "
          + "until it is unmounted or the Mac restarts")
    }
    /// `browsable: false` mounts the volume out of sight of Finder,
    /// Spotlight, the Trash and fseventsd, so none of them writes its own
    /// files onto it, as for the Linux ESP. A volume already mounted where
    /// they can reach it, as Disk Arbitration mounts a newly formatted one,
    /// is mounted again that way first; if it can't be unmounted, it is
    /// used where it is, as before.
    func mounted(
      _ identifier: String, uuid: String, key: String = "VolumeUUID", sourcePreboot: Bool = false,
      writable: Bool = false, browsable: Bool = true
    ) throws -> URL {
      var info = try environment.disk(identifier)
      guard (info[key] as? String)?.uppercased() == uuid.uppercased() else {
        throw NativeHandoffValidationError.invalidTarget
      }
      if !browsable, let existing = info["MountPoint"] as? String, !existing.isEmpty,
        environment.mountIsBrowsable(URL(fileURLWithPath: existing, isDirectory: true))
      {
        _ = try? environment.command("/usr/sbin/diskutil", ["unmount", identifier])
        info = try environment.disk(identifier)
      }
      var didMount = false
      if (info["MountPoint"] as? String)?.isEmpty != false {
        var arguments = ["mount"]
        if !writable { arguments.append("readOnly") }
        if !browsable { arguments.append("nobrowse") }
        _ = try environment.command("/usr/sbin/diskutil", arguments + [identifier])
        didMount = true
        do {
          info = try environment.disk(identifier)
        } catch {
          _ = try? (environment.tolerantCommand ?? environment.command)(
            "/usr/sbin/diskutil", ["unmount", identifier])
          throw error
        }
      }
      guard (info[key] as? String)?.uppercased() == uuid.uppercased(),
        let mount = info["MountPoint"] as? String,
        mount.hasPrefix(environment.mountRoot.path + "/")
          || (sourcePreboot && mount == environment.sourcePrebootMount.path),
        URL(fileURLWithPath: mount).standardizedFileURL.path == mount
      else {
        if didMount {
          let actualMount = (info["MountPoint"] as? String).map {
            URL(fileURLWithPath: $0).standardizedFileURL.path
          }
          if let actualMount, !actualMount.isEmpty, actualMount != "/" {
            _ = try? (environment.tolerantCommand ?? environment.command)(
              "/usr/sbin/diskutil", ["unmount", identifier])
          }
        }
        throw NativeHandoffValidationError.invalidTarget
      }
      let mountURL = URL(fileURLWithPath: mount, isDirectory: true)
      let isWritable =
        info["WritableVolume"] as? Bool == true || info["ReadOnlyVolume"] as? Bool == false
      if didMount {
        let actualBrowsable = environment.mountIsBrowsable(mountURL)
        lock.withLock {
          owned.append(
            Owned(
              identifier: identifier, uuidKey: key, uuid: uuid.uppercased(),
              mountPath: mountURL.standardizedFileURL.path,
              forceable: !browsable && writable && isWritable && !actualBrowsable))
        }
      }
      if writable {
        guard isWritable else {
          throw NativeHandoffValidationError.invalidTarget
        }
      }
      return mountURL
    }

    /// Whether the volume at `mountPoint` was mounted without `nobrowse`.
    /// Anything that can't be checked counts as browsable.
    static func isBrowsable(_ mountPoint: URL) -> Bool {
      var status = statfs()
      guard statfs(mountPoint.path, &status) == 0 else { return true }
      return status.f_flags & UInt32(MNT_DONTBROWSE) == 0
    }
  }

  struct NativePreparedRecoveryHandoff: Sendable {
    let target: RecoveryAccountTarget
    let systemIdentifier: String
    let systemURL: URL
    let evidence: NativeHandoffEvidence
    let mounts: NativeHandoffMounts
  }

  protocol NativeRecoveryHandoffOperating: Sendable {
    func prepare(
      package: ImportedEngineHandoffPackage, snapshot: NativeRecoveryJournalSnapshot,
      authorization: MachineOwnerAuthorization, requirement: String, fullReadback: Bool
    ) async throws
      -> NativePreparedRecoveryHandoff
    func select(_ target: NativePreparedRecoveryHandoff, authorization: MachineOwnerAuthorization)
      throws
  }

  struct NativeRecoveryHandoffPlatform: NativeRecoveryHandoffOperating {
    let environment: NativeHandoffEnvironment
    let bless: @Sendable ([String], Data, Data) throws -> Void
    init() {
      environment = .live
      bless = { try MacRemovalDiskOperator.runBless($0, input: $1, secret: $2) }
    }
    init(
      environment: NativeHandoffEnvironment,
      bless: @escaping @Sendable ([String], Data, Data) throws -> Void
    ) {
      self.environment = environment
      self.bless = bless
    }

    func prepare(
      package: ImportedEngineHandoffPackage, snapshot: NativeRecoveryJournalSnapshot,
      authorization: MachineOwnerAuthorization, requirement: String, fullReadback: Bool
    ) async throws
      -> NativePreparedRecoveryHandoff
    {
      guard try environment.device() == package.deviceIdentifier else {
        throw NativeHandoffValidationError.invalidTarget
      }
      let metadata = try privateBytes(package.metadataURL, maximum: 65_536)
      let evidence = try NativeHandoffEvidence(snapshot: snapshot, metadata: metadata)
      let before = try environment.snapshot()
      let liveParts = try evidence.requireLayout(before)
      guard
        let container = before.containers.first(where: {
          $0.storeUUID.lowercased() == evidence.target.uuid.lowercased()
        })
      else { throw NativeHandoffValidationError.invalidTarget }
      let group = try uuid(evidence.installed.apfsVgid)
      let systems = container.volumes.filter { $0.roles == ["System"] && $0.group == group }
      let data = container.volumes.filter { $0.roles == ["Data"] && $0.group == group }
      let preboot = container.volumes.filter { $0.roles == ["Preboot"] }
      guard systems.count == 1, data.count == 1, preboot.count == 1,
        container.volumes.filter({ $0.roles == ["Recovery"] }).count == 1
      else {
        throw NativeHandoffValidationError.invalidTarget
      }
      let mounts = NativeHandoffMounts(environment)
      let systemURL = try mounts.mounted(systems[0].identifier, uuid: systems[0].uuid)
      let systemInfo = try environment.disk(systems[0].identifier)
      guard (systemInfo["APFSVolumeGroupID"] as? String)?.uppercased() == group,
        let reference = systemInfo["APFSContainerReference"] as? String,
        try environment.disk(data[0].uuid)["APFSContainerReference"] as? String == reference,
        try environment.disk(preboot[0].uuid)["APFSContainerReference"] as? String == reference
      else {
        throw NativeHandoffValidationError.invalidTarget
      }
      let system = try NativeHandoffFileTree(
        systemURL, protected: true, owner: environment.owner,
        volumeRoot: true, volumeDevice: systems[0].identifier, verifyMount: environment.verifyMount)
      let configuration = try system.read(
        "Aurora/Recovery/InstallData/install-config.json", maximum: 65_536)
      guard let config = try JSONSerialization.jsonObject(with: configuration) as? [String: Any],
        config["schema"] as? Int == 2,
        config["systemUUID"] as? String == systems[0].uuid,
        config["groupUUID"] as? String == group,
        config["prebootUUID"] as? String == preboot[0].uuid,
        (config["espUUID"] as? String)?.lowercased()
          == evidence.installed.efiPartition.lowercased(),
        let bootMode = config["bootMode"] as? String,
        let mode = NativeRecoveryBootMode(recorded: bootMode),
        let stage2Path = config["stage2Path"] as? String,
        stage2Path == AuraStage1Format.stage2Path(executeWindow: mode.executeWindow),
        let name = config["volumeName"] as? String
      else {
        throw NativeHandoffValidationError.invalidTarget
      }
      let target = RecoveryAccountTarget(
        volumeName: name, systemUUID: systems[0].uuid,
        dataUUID: data[0].uuid, groupUUID: group, prebootUUID: preboot[0].uuid)
      try target.validate()
      try NativeSourceOwnerAdmission(environment: environment).requireExpected(
        config: config, snapshot: before, authorization: authorization, mounts: mounts)
      try environment.verifyRecovery(
        systemURL.appendingPathComponent(InstallerProductIdentity.recoveryAppBundleName),
        requirement)

      guard
        let version = try PropertyListSerialization.propertyList(
          from: system.handoffVersion(), format: nil) as? [String: Any],
        let firmware = version["ProductVersion"] as? String, !firmware.isEmpty
      else {
        throw NativeHandoffValidationError.invalidTarget
      }
      let archive = try await IPSWArchive.open(
        NativePayloadRangeReader(package.payloadURL, owner: environment.owner))
      let icon = evidence.installed.startupVolumeIcon
      guard let iconMember = archive.members.first(where: { $0.name == icon.member }),
        iconMember.sizeBytes == icon.installedBytes
      else { throw NativeHandoffValidationError.changedContent }
      let expectedIcon = try await archive.read(
        iconMember, maximumBytes: 64 << 20,
        expectedSHA256: icon.contentSha256)
      guard try system.read(".VolumeIcon.icns", maximum: 64 << 20) == expectedIcon else {
        throw NativeHandoffValidationError.changedContent
      }
      let esp = evidence.installed.populatedPartitions[0]
      let liveESP = liveParts[0]
      let espURL = try mounts.mounted(
        liveESP.identifier, uuid: esp.partitionUuid, key: "DiskUUID", browsable: false)
      let espTree = try NativeHandoffFileTree(
        espURL, protected: false, owner: environment.owner,
        volumeRoot: true, volumeDevice: liveESP.identifier,
        verifyMount: environment.verifyMount)
      let espMembers = archive.members.filter {
        $0.name.hasPrefix("esp/") && !$0.name.hasSuffix("/")
      }
      // Only a padded configuration names the confined Stage 2 (checked above).
      let layout = try evidence.espLayout(
        members: Set(espMembers.map(\.name)), firmware: firmware,
        overrideVersion: package.freshStubVersion,
        executeWindow: stage2Path == AuraStage1Format.confinedStage2Path)
      try await Self.verifyESP(
        archive: archive, espMembers: espMembers, layout: layout, espTree: espTree, esp: esp,
        installIDs: try evidence.imageIDs.map { try evidence.installIDsDocument(for: $0) })
      for (part, livePart) in zip(
        evidence.installed.populatedPartitions.dropFirst(), liveParts.dropFirst())
      {
        guard let member = archive.members.first(where: { $0.name == part.population }),
          UInt64(member.sizeBytes) == part.installedBytes
        else {
          throw NativeHandoffValidationError.changedContent
        }
        // A fresh root write already has a flushed source-hash receipt. Retry
        // always reads back all images, including that fast initial-write path.
        if fullReadback || part.verification == "raw-prefix-sha256" {
          guard
            try environment.rawDigest(livePart.identifier, part.installedBytes)
              == part.contentSha256
          else {
            throw NativeHandoffValidationError.changedContent
          }
        }
      }
      let after = try environment.snapshot()
      // Mounting the ESP on a post-reboot retry can let Disk Arbitration
      // populate its FAT volume label between `before` and `after`.
      let layoutMatches: Bool
      if let espLabel = evidence.espLabel {
        layoutMatches = NativeESPLabelAdmission.matches(
          after, recorded: before, espUUID: liveESP.uuid, label: espLabel,
          stubStoreUUID: container.storeUUID)
      } else {
        layoutMatches = NativeUpdateVolumeAdmission.matches(
          after, recorded: before, stubStoreUUID: container.storeUUID)
      }
      guard layoutMatches else {
        throw NativeHandoffValidationError.changedLayout
      }
      return NativePreparedRecoveryHandoff(
        target: target, systemIdentifier: systems[0].identifier,
        systemURL: systemURL, evidence: evidence, mounts: mounts)
    }

    static func verifyESP(
      archive: IPSWArchive, espMembers: [IPSWArchiveMember], layout: [String: String],
      espTree: NativeHandoffFileTree, esp: NativeHandoffEvidence.Partition, installIDs: Data?
    ) async throws {
      var treeHash = SHA256()
      var installedBytes: UInt64 = 0
      func include(_ member: String, _ expected: Data) {
        let name = Data(member.utf8)
        var length = UInt64(name.count).bigEndian
        treeHash.update(data: withUnsafeBytes(of: &length) { Data($0) })
        treeHash.update(data: name)
        treeHash.update(data: Data(SHA256.hash(data: expected)))
        installedBytes += UInt64(expected.count)
      }
      for member in espMembers.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) })
      {
        guard let relative = layout[member.name] else {
          if !layout.values.contains(String(member.name.dropFirst(4))),
            try !espTree.isAbsent(String(member.name.dropFirst(4)))
          {
            throw NativeHandoffValidationError.changedContent
          }
          continue
        }
        let expected = try await archive.read(member, maximumBytes: 64 << 20)
        guard try espTree.read(relative, maximum: 64 << 20) == expected else {
          throw NativeHandoffValidationError.changedContent
        }
        include(member.name, expected)
      }
      // Completion hashes receipt members in UTF-8 order. The generated
      // "install-ids" member sorts after every "esp/" archive member.
      if let installIDs {
        guard try espTree.read(NativeInstallIDs.path, maximum: installIDs.count) == installIDs
        else {
          throw NativeHandoffValidationError.changedContent
        }
        include(NativeInstallIDs.member, installIDs)
      }
      guard installedBytes == esp.installedBytes,
        treeHash.finalize().map({ String(format: "%02x", $0) }).joined() == esp.contentSha256
      else {
        throw NativeHandoffValidationError.changedContent
      }
    }

    func select(_ prepared: NativePreparedRecoveryHandoff, authorization: MachineOwnerAuthorization)
      throws
    {
      // Read from diskutil: the startup disk is chosen from this layout.
      _ = try prepared.evidence.requireLayout(DiskLayoutCache.fresh { try environment.snapshot() })
      let info = try environment.disk(prepared.systemIdentifier)
      guard (info["VolumeUUID"] as? String)?.uppercased() == prepared.target.systemUUID,
        (info["APFSVolumeGroupID"] as? String)?.uppercased() == prepared.target.groupUUID,
        info["MountPoint"] as? String == prepared.systemURL.path
      else {
        throw NativeHandoffValidationError.invalidTarget
      }
      _ = try environment.command("/sbin/mount", ["-u", "-w", prepared.systemURL.path])
      let system = try NativeHandoffFileTree(
        prepared.systemURL, protected: true, owner: environment.owner,
        volumeRoot: true, volumeDevice: prepared.systemIdentifier,
        verifyMount: environment.verifyMount)
      try system.prepareForAuthorization()
      do {
        try bless(
          [
            "--setBoot", "--device", "/dev/" + prepared.systemIdentifier,
            "--user", authorization.username, "--stdinpass",
          ], authorization.password + Data([10]), authorization.password)
      } catch { throw Self.classifyBlessFailure(error) }
      let selectedBytes = try environment.command("/usr/sbin/bless", ["--getBoot", "--plist"])
      guard
        let selection = try PropertyListSerialization.propertyList(from: selectedBytes, format: nil)
          as? [String: Any], let volume = selection["Boot Volume"] as? String
      else {
        throw NativeHandoffValidationError.invalidTarget
      }
      try RecoveryAccountHandoff.requireStartupSelection(
        prepared.target, info: environment.disk(volume))
      try system.prepareForRecovery()
    }

    /// Distinguishes a rejected administrator password from a non-credential
    /// `bless` / `BootabilityService` refusal (such as `BYErrorDomain Code=410`
    /// / `SEP command 82 returned 6 (image4)`).
    static func classifyBlessFailure(_ error: any Error) -> NativeHandoffValidationError {
      if let validation = error as? NativeHandoffValidationError {
        return validation
      }
      guard let refusal = error as? RemovalStartupRefusal else {
        return .authorizationFailed
      }
      let text = (refusal.output + "\n" + refusal.reason).lowercased()
      let credentialIndicators = [
        "password", "credential", "authenticat", "secure token", "securetoken",
        "not an admin", "not authorized", "permission denied", "volume owner",
        "odnode", "bad user", "unknown user", "user not found", "no such user",
        "invalid user", "account", "login failed", "incorrect",
      ]
      if credentialIndicators.contains(where: { text.contains($0) }) {
        return .authorizationFailed
      }
      let bootPolicyIndicators = [
        "byerrordomain", "bootpolicy", "localpolicy", "local policy",
        "sep command", "image4", "personalization", "bootability",
        "apticket", "paired recovery", "manifest",
      ]
      if bootPolicyIndicators.contains(where: { text.contains($0) }) {
        return .startupSelectionFailed(refusal.reason)
      }
      return .authorizationFailed
    }

    private func uuid(_ value: String) throws -> String {
      guard let id = UUID(uuidString: value),
        id.uuidString != "00000000-0000-0000-0000-000000000000"
      else {
        throw NativeHandoffValidationError.invalidTarget
      }
      return id.uuidString
    }
    private func privateBytes(_ url: URL, maximum: Int) throws -> Data {
      try NativeHandoffFileTree(
        url.deletingLastPathComponent(), protected: true,
        owner: environment.owner
      ).read(url.lastPathComponent, maximum: maximum)
    }
  }
#endif
