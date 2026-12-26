#if os(macOS)
  import AuroraFirmware
  import Darwin
  import Foundation
  import RecoveryAccountCore

  struct NativeESPPayloadPlan: Sendable {
    struct Entry: Sendable {
      let member: IPSWArchiveMember
      let path: String
    }
    let archive: IPSWArchive
    var entries: [Entry]
    let icon: IPSWArchiveMember
    var stage1: Data
    /// aura's Mach-O boot object for `stage1`, enrolled instead of it. Every
    /// plan that installs a new Stage 1 has one.
    var stage1MachO: Data? = nil
    /// Whether that object is padded for the execute window.
    var executeWindow = false
    /// That object's whole size once padded.
    var expandedStage1Bytes: UInt64? = nil
    /// aura's secure-flavour Stage 1 object, which holds a key block, when the
    /// payload ships one. Recovery enrolls it for the owner's own key.
    var secureStage1MachO: Data? = nil
    /// Developer mode's local custom Aura Stage 2 binary written at `stage2Path`.
    var customStage2Data: Data? = nil
    let windowMilliseconds: UInt32
    let firmware: String
    let usesLegacyStage1: Bool

    /// The ESP file the Stage 1 this plan installs chainloads.
    var stage2Path: String { AuraStage1Format.stage2Path(executeWindow: executeWindow) }

    static func make(
      metadata: Data, archive: IPSWArchive, device: String, firmware: String,
      overrideVersion: String? = nil, executeWindow: Bool = false,
      legacyStage1: (@Sendable () throws -> Data)? = nil
    )
      async throws -> Self?
    {
      let template = try NativePayloadPreflight.target(metadata)
      if let value = template["extras"] {
        guard let extras = value as? [String] else {
          throw NativePayloadPreflightError.invalidMetadata
        }
        // Legacy extra downloads retain their existing execution contract.
        if !extras.isEmpty { return nil }
      }
      let boot = try await NativeBootChain.admit(
        metadata: metadata, archive: archive,
        deviceIdentifier: device, firmware: firmware, overrideVersion: overrideVersion,
        executeWindow: executeWindow,
        allowsLegacyStage1: legacyStage1 != nil)
      let bytes: Data
      var machO: Data?
      var secureMachO: Data?
      let legacy: Bool
      if let source = boot.stage1Member {
        guard let stage = archive.members.first(where: { $0.name == source }) else {
          throw NativeBootChainError.missingStage1
        }
        bytes = try await archive.read(stage, maximumBytes: 64 << 20)
        if let source = boot.stage1MachOMember {
          guard let object = archive.members.first(where: { $0.name == source }) else {
            throw NativeBootChainError.missingStage1
          }
          machO = try await archive.read(object, maximumBytes: 64 << 20)
          if let secure = archive.members.first(where: {
            $0.name == NativeBootChain.secureStage1MachO && !$0.isDirectory
          }) {
            secureMachO = try await archive.read(secure, maximumBytes: 64 << 20)
          }
        }
        legacy = false
      } else {
        guard let legacyStage1 else { return nil }
        bytes = try legacyStage1()
        try NativeLegacyStage1.validate(bytes)
        legacy = true
      }
      guard let name = template["icon"] as? String,
        let icon = archive.members.first(where: { $0.name == name && !$0.isDirectory }),
        let rows = template["partitions"] as? [[String: Any]],
        let row = rows.first, let size = row["size"] as? String
      else { throw NativeBootChainError.invalidQualification }
      try await archive.validateEntries()
      let members = Dictionary(uniqueKeysWithValues: archive.members.map { ($0.name, $0) })
      var entries = [Entry]()
      var names = Set<String>()
      var total: UInt64 = 0
      for (source, path) in boot.espLayout.sorted(by: {
        $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
      }) {
        guard let member = members[source], !member.isDirectory, member.sizeBytes <= 64 << 20,
          member.compressedSize <= 64 << 20,
          safeFATPath(path)
        else { throw NativeHandoffValidationError.unsafePath }
        let canonical = path.precomposedStringWithCanonicalMapping.lowercased()
        guard !names.contains(canonical),
          !names.contains(where: {
            canonical.hasPrefix($0 + "/") || $0.hasPrefix(canonical + "/")
          })
        else { throw NativeHandoffValidationError.unsafePath }
        names.insert(canonical)
        total = try NativeInspectionMath.add(total, UInt64(member.sizeBytes))
        entries.append(Entry(member: member, path: path))
      }
      guard entries.count <= 10000, total > 0,
        total < (try NativeInstallationMetadata.bytes(size)), icon.sizeBytes > 0,
        icon.sizeBytes <= 64 << 20
      else { throw NativePayloadPreflightError.invalidPartitions }
      return Self(
        archive: archive, entries: entries, icon: icon, stage1: bytes, stage1MachO: machO,
        executeWindow: boot.executeWindow, expandedStage1Bytes: boot.expandedStage1Bytes,
        secureStage1MachO: secureMachO, windowMilliseconds: boot.windowMilliseconds,
        firmware: firmware, usesLegacyStage1: legacy)
    }

    /// Developer mode's custom Mach-O Stage 1 in place of the release's. It
    /// gets the fill and Mach-O checks `NativeBootChain.admit` gives the
    /// bundled object, so the preflight refuses a bad one before any disk change.
    ///
    /// The release's secure-flavour object goes too, with its ESP file, which
    /// Recovery would otherwise put in its payload: it carries the bundled
    /// Stage 1, so an owner-key setup would enroll that instead of the one the
    /// developer chose. Recovery then gives the owner's key only to a custom
    /// object with its own key block, and refuses that choice otherwise.
    mutating func useCustomStage1(_ object: Data) throws {
      guard !usesLegacyStage1 else { throw NativeBootChainError.invalidStage1 }
      let raw = try MachOBootObject.extractRaw(object)
      let expanded = try NativeBootChain.checkStage1Object(
        object, raw: raw, path: stage2Path, windowMilliseconds: windowMilliseconds,
        executeWindow: executeWindow)
      stage1 = raw
      stage1MachO = object
      expandedStage1Bytes = expanded
      secureStage1MachO = nil
      let secure = String(NativeBootChain.secureStage1MachO.dropFirst(4))
      entries.removeAll {
        $0.member.name == NativeBootChain.secureStage1MachO || $0.path == secure
      }
    }

    /// Developer mode's custom Aura Stage 2 binary in place of the release's
    /// `stage2Path` ESP file.
    mutating func useCustomStage2(_ data: Data) throws {
      guard !data.isEmpty, UInt64(data.count) <= MachOBootObject.maximumCustomStage2Bytes else {
        throw NativeBootChainError.missingConfinedStage2
      }
      if executeWindow, UInt64(data.count) > ExecuteWindow.auraSlot {
        throw NativeBootChainError.confinedStage2TooLarge
      }
      let targetPath = stage2Path
      entries.removeAll { $0.path == targetPath }
      customStage2Data = data
    }

    static func safeFATPath(_ path: String) -> Bool {
      let forbidden = CharacterSet(charactersIn: "<>:\"\\|?*")
      return NativeHandoffEvidence.safeRelative(path)
        && path.split(separator: "/").allSatisfy { part in
          part.utf16.count <= 255 && part.last != "." && part.last != " "
            && part.unicodeScalars.allSatisfy {
              $0.isASCII && $0.value >= 32 && $0.value != 127 && !forbidden.contains($0)
            }
        }
    }

    /// Reuse the existing boot-policy target only when its installed Stage 1
    /// exactly matches the selected authenticated payload after ESP binding.
    /// `enrolledExecuteWindow` is the window Recovery's receipt records for the
    /// enrolled object (NativePreservedEnrolledWindow), nil when it records none.
    /// A Reset keeps that object, so on an execute-window chip it must be padded
    /// for the whole window or every new Stage 2 refuses to start.
    func admitPreservedStage1(
      _ installed: Data, espUUID: String, allowDifferentStage1Code: Bool = false,
      enrolledExecuteWindow: UInt64?
    ) throws
      -> NativeStubFileIdentity
    {
      guard !installed.isEmpty, installed.count <= 64 << 20,
        UUID(uuidString: espUUID) != nil
      else { throw NativeBootChainError.invalidStage1 }
      if executeWindow, (enrolledExecuteWindow ?? 0) < ExecuteWindow.size {
        throw NativePreservedInstallError.earlierStage1
      }
      let expected =
        usesLegacyStage1
        ? try NativeLegacyStage1.fill(stage1, uuid: espUUID.lowercased(), path: stage2Path)
        : try NativeBootChain.fillStage1(
          stage1, uuid: espUUID.lowercased(), path: stage2Path,
          windowMilliseconds: windowMilliseconds)
      if installed != expected {
        // An earlier installer enrolled Mach-O Stage 1s unpadded, loading m1n1/boot.bin.
        if executeWindow,
          (try? Stage1Configuration.read(installed).stage2Path)
            == AuraStage1Format.standardStage2Path
        {
          throw NativePreservedInstallError.earlierStage1
        }
        guard !usesLegacyStage1 else {
          throw NativeBootChainError.invalidStage1
        }
        try NativeBootChain.validateInstalledStage1(
          installed, uuid: espUUID.lowercased(), path: stage2Path)
        guard allowDifferentStage1Code else {
          // Intact Aurora Stage 1 for this ESP and mode, but from a different
          // revision than the selected release: direct the user to Update Boot
          // Loader instead of surfacing an unclassified invalidStage1 error.
          throw NativePreservedInstallError.earlierStage1
        }
      }
      return NativeStubFileIdentity(
        bytes: installed.count, sha256: NativeStubFileStore.hash(installed))
    }
  }

  /// The execute window Recovery recorded when it enrolled the kept Stage 1
  /// (Aurora/Recovery/State/installation.json). Only a finished padded
  /// enrollment records one; an unpadded or unfinished one reads as nil.
  enum NativePreservedEnrolledWindow {
    static let receiptPath = "Aurora/Recovery/State/installation.json"

    /// The enrolled window for an admission. Only execute-window chips read
    /// Recovery's receipt: M1 to M3 never open it, so a receipt the protected
    /// tree cannot read does not block their Reset.
    static func load(
      executeWindow: Bool, receipt: () throws -> Data?
    ) throws -> UInt64? {
      guard executeWindow else { return nil }
      return read(receipt: try receipt())
    }

    static func read(receipt: Data?) -> UInt64? {
      guard let receipt,
        let object = try? JSONSerialization.jsonObject(with: receipt) as? [String: Any],
        object["status"] as? String == "installed", object["mode"] as? String == "macho"
      else { return nil }
      return recorded(in: object)
    }

    /// The receipt's `executeWindowSize`, nil when absent or not a positive number.
    static func recorded(in receipt: [String: Any]) -> UInt64? {
      guard let size = receipt["executeWindowSize"] as? NSNumber,
        CFGetTypeID(size) != CFBooleanGetTypeID(), size.int64Value > 0
      else { return nil }
      return UInt64(size.int64Value)
    }
  }

  protocol NativeESPFilesExecuting: Sendable {
    var requiresNativeFinishing: Bool { get }
    /// What the padded Stage 1 needs room for on the stub, where one is enrolled.
    var expandedStage1Bytes: UInt64? { get }
    func prepare(
      journal: URL, authorization: MachineOwnerAuthorization,
      sourceBootstrap: NativeSourceBootstrap) async throws
  }
  extension NativeESPFilesExecuting {
    var requiresNativeFinishing: Bool { false }
    var expandedStage1Bytes: UInt64? { nil }
  }
  protocol NativeESPFilesPreparing: Sendable {
    func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
      any NativeESPFilesExecuting
    )?
  }

  struct NativeESPFilesPreparer: NativeESPFilesPreparing {
    var owner: uid_t = 0
    var environment: NativeHandoffEnvironment = .live
    var disks: NativeAPFSPlatform = .live
    var facts: @Sendable () throws -> NativeFirmwareSelection.Facts = { try .live() }
    func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
      any NativeESPFilesExecuting
    )? {
      guard package.installationIntent == .fresh else { return nil }
      let approved = try EngineHandoffPackageImporter().executionPlan(package, owner: owner)
      let tree = try NativeHandoffFileTree(package.packageURL, protected: true, owner: owner)
      let metadata = try tree.read(package.metadataURL.lastPathComponent, maximum: 65536)
      guard SHA256Digest(hashing: metadata).rawValue == approved.metadataDigest else {
        throw NativeStubFileError.invalidPlan
      }
      let facts = try facts()
      let firmware = try NativeFirmwareSelection.choose(
        deviceIdentifier: package.deviceIdentifier,
        facts: facts, metadata: NativeInstallationMetadata(data: metadata),
        policy: NativeInspectionPolicy.sealed(), stubOverride: package.stubOverride)
      let archive = try await IPSWArchive.open(
        NativePayloadRangeReader(package.payloadURL, owner: owner))
      guard
        var plan = try await NativeESPPayloadPlan.make(
          metadata: metadata, archive: archive,
          device: package.deviceIdentifier,
          firmware: firmware.version.components(separatedBy: " ")[0],
          overrideVersion: package.freshStubVersion,
          executeWindow: AuraStage1Format.usesExecuteWindow(chipID: facts.hardware.chipID))
      else { return nil }
      if let customURL = package.customStage1URL {
        try plan.useCustomStage1(tree.read(customURL.lastPathComponent, maximum: 64 << 20))
      }
      if let customStage2URL = package.customStage2URL {
        try plan.useCustomStage2(
          tree.read(
            customStage2URL.lastPathComponent,
            maximum: Int(MachOBootObject.maximumCustomStage2Bytes)))
      }
      return NativeESPFilesExecution(
        package: package, approved: approved, plan: plan,
        owner: owner, environment: environment, disks: disks)
    }
  }

  struct NativeESPFilesExecution: NativeESPFilesExecuting {
    struct Entry: Codable, Sendable {
      let member: String
      let path: String
      let identity: NativeStubFileIdentity
    }
    struct Receipt: Codable {
      let plan: String
      let firmware: String
      let groupUUID: String
      let espUUID: String
      let files: [Entry]
      let icon: NativeStubFileIdentity
      let stage1: NativeStubFileIdentity
      var legacyStage1: NativeLegacyStage1.Receipt? = nil
      /// The filled Mach-O Stage 1 (stage1MachOPath), which Recovery enrolls.
      var stage1MachO: NativeStubFileIdentity? = nil
      /// Whether it is padded for the execute window. Receipts from before every
      /// Mac enrolled the object leave it out; their object was always padded.
      var executeWindow: Bool? = nil
      /// Present only when a Developer mode install wrote `aura-proxy` at the ESP root.
      var auraProxyMarker: NativeStubFileIdentity? = nil
    }
    static let stage1Path = "Finish Installation.app/Contents/Resources/boot.bin"
    static let stage1MachOPath = "Finish Installation.app/Contents/Resources/boot.macho"
    let package: ImportedEngineHandoffPackage
    let approved: ValidatedEnginePlan
    let plan: NativeESPPayloadPlan
    let owner: uid_t
    let environment: NativeHandoffEnvironment
    let disks: NativeAPFSPlatform
    var admitESPFilesystem: @Sendable (Int32) throws -> Void = {
      try NativeESPFileStore.requireFAT($0)
    }
    var requiresNativeFinishing: Bool { plan.usesLegacyStage1 }
    var expandedStage1Bytes: UInt64? { plan.expandedStage1Bytes }

    func prepare(
      journal: URL, authorization: MachineOwnerAuthorization,
      sourceBootstrap: NativeSourceBootstrap
    ) async throws {
      let file = try NativeInstallJournalFile(url: journal, package: package, owner: owner)
      let transcript = try AppleInstallerTrustCore().validateEngineTranscript(file.readJournal())
      guard transcript.plan == approved else { throw NativeOSPartitionError.changedLayout }
      if transcript.checkpoints.contains(where: { $0.identifier == "stub-and-esp-installed" }) {
        return
      }
      guard transcript.checkpoints.map(\.identifier) == ["apfs-target-prepared"],
        try file.diskPreparationCanResume()
      else { throw NativeOSPartitionError.changedLayout }
      let parts = try JSONDecoder().decode(
        NativeOSPartitionsExecution.Receipt.self,
        from: file.readEvidence("native-os-partitions"))
      let snapshot = try disks.snapshot()
      _ = try NativeDiskInventory.extents(snapshot)
      var expected = try JSONDecoder().decode(
        RemovalSnapshot.self,
        from: file.readEvidence("native-os-partition-baseline"))
      expected.partitions.append(contentsOf: parts.partitions)
      expected.partitions.sort { $0.offset < $1.offset }
      guard parts.plan == approved.planDigest, parts.partitions.count == 3,
        parts.layout.parts.count == 3,
        NativeESPLabelAdmission.matches(
          snapshot, recorded: expected, espUUID: parts.partitions[0].uuid,
          label: parts.layout.parts[0].fatLabel, stubStoreUUID: parts.stubUUID),
        snapshot.disk == approved.storeIdentifier,
        let stub = snapshot.partitions.first(where: { $0.uuid == parts.stubUUID }),
        let esp = snapshot.partitions.first(where: { $0.uuid == parts.partitions[0].uuid }),
        esp.type == "EFI", esp.offset == stub.end,
        let container = snapshot.containers.first(where: { $0.storeUUID == stub.uuid }),
        let system = container.volumes.first(where: { $0.roles == ["System"] }),
        let group = system.group
      else { throw NativeOSPartitionError.changedLayout }
      let volumes = try NativeStubVolumes.read(
        file.readEvidence(NativeStubVolumes.evidenceIdentifier))
      try volumes.validate(plan: approved.planDigest, target: stub, snapshot: snapshot)
      for (index, name) in ["boot", "root"].enumerated() {
        let saved = try JSONDecoder().decode(
          NativeRawImageReceipt.self,
          from: file.readEvidence("native-image-" + name))
        guard saved.partitionUUID == parts.partitions[index + 1].uuid.lowercased(),
          saved.partitionSizeBytes == parts.partitions[index + 1].size,
          saved.verification == "source-sha256-write-flushed-v1"
        else { throw NativeRawImageError.invalidTarget }
      }
      // The owner is resolved from this pass's layout, read again right after.
      try disks.verifySourceOwner(package, authorization, sourceBootstrap, snapshot)
      try disks.verifyPartition(esp, snapshot.disk)
      // Read from diskutil: the ESP is mounted and written next.
      guard
        NativeESPLabelAdmission.matches(
          try DiskLayoutCache.fresh { try disks.snapshot() }, recorded: snapshot,
          espUUID: esp.uuid, label: parts.layout.parts[0].fatLabel, stubStoreUUID: stub.uuid)
      else { throw NativeOSPartitionError.changedLayout }
      let mounts = NativeHandoffMounts(environment)
      // Runs once `write` has returned, so every file and folder it opened
      // on these volumes is closed and nothing of ours keeps them busy.
      defer { mounts.unmountOwned() }
      let espURL = try mounts.mounted(
        esp.identifier, uuid: esp.uuid, key: "DiskUUID", writable: true, browsable: false)
      let systemURL = try mounts.mounted(system.identifier, uuid: system.uuid, writable: true)
      try await write(
        espURL: espURL, systemURL: systemURL, file: file, parts: parts, snapshot: snapshot,
        esp: esp, stub: stub, system: system.identifier, group: group)
    }

    /// Writes the ESP and stub files and publishes their receipt. Every file
    /// store, and the folder each holds open, ends when this returns.
    private func write(
      espURL: URL, systemURL: URL, file: NativeInstallJournalFile,
      parts: NativeOSPartitionsExecution.Receipt, snapshot: RemovalSnapshot,
      esp: RemovalPartition, stub: RemovalPartition, system: String, group: String
    ) async throws {
      func store(_ root: URL, device: String) throws -> NativeStubFileStore {
        try NativeStubFileStore(
          tree: NativeHandoffFileTree(
            root, protected: true, owner: owner,
            volumeRoot: true, volumeDevice: device, verifyMount: environment.verifyMount),
          owner: owner, namespace: approved.planDigest + "-esp")
      }
      let espStore = try NativeESPFileStore(
        root: espURL, volumeDevice: esp.identifier,
        namespace: approved.planDigest, verifyMount: environment.verifyMount,
        admitFilesystem: admitESPFilesystem)
      let systemStore = try store(systemURL, device: system)
      // Keep the ESP layout written in every Developer boot mode (including
      // proxy-only) so NativeRecoveryInstallation and Recovery's manifest stay
      // consistent with Stage 1's stage2Path while aura-proxy opens the proxy.
      var entries: [Entry]
      if plan.entries.count <= 1 {
        var single = [Entry]()
        for entry in plan.entries {
          let receiptName =
            "native-esp-member-" + NativeStubFileStore.hash(Data(entry.member.name.utf8))
          let identity: NativeStubFileIdentity
          if try file.containsEvidence(receiptName) {
            identity = try JSONDecoder().decode(
              NativeStubFileIdentity.self, from: file.readEvidence(receiptName))
            guard identity.bytes == entry.member.sizeBytes,
              try espStore.identity(entry.path, maximum: entry.member.sizeBytes) == identity
            else { throw NativeHandoffValidationError.changedContent }
          } else {
            identity = try await espStore.member(
              entry.member, archive: plan.archive, at: entry.path)
            try file.publishEvidence(Self.encode(identity), identifier: receiptName)
          }
          single.append(Entry(member: entry.member.name, path: entry.path, identity: identity))
        }
        entries = single
      } else {
        let plannedEntries = plan.entries
        let archive = plan.archive
        let maxConcurrency = 4
        let ordered = try await withThrowingTaskGroup(of: (Int, Entry).self) { group in
          var next = 0
          func submit(_ index: Int) {
            let entry = plannedEntries[index]
            group.addTask {
              try Task.checkCancellation()
              let receiptName =
                "native-esp-member-" + NativeStubFileStore.hash(Data(entry.member.name.utf8))
              let identity: NativeStubFileIdentity
              if try file.containsEvidence(receiptName) {
                identity = try JSONDecoder().decode(
                  NativeStubFileIdentity.self, from: file.readEvidence(receiptName))
                guard identity.bytes == entry.member.sizeBytes,
                  try espStore.identity(entry.path, maximum: entry.member.sizeBytes) == identity
                else { throw NativeHandoffValidationError.changedContent }
              } else {
                identity = try await espStore.member(entry.member, archive: archive, at: entry.path)
                try file.publishEvidence(Self.encode(identity), identifier: receiptName)
              }
              return (index, Entry(member: entry.member.name, path: entry.path, identity: identity))
            }
          }
          while next < min(maxConcurrency, plannedEntries.count) {
            submit(next)
            next += 1
          }
          var results = [Entry?](repeating: nil, count: plannedEntries.count)
          while let (index, resolved) = try await group.next() {
            results[index] = resolved
            if next < plannedEntries.count {
              submit(next)
              next += 1
            }
          }
          return results
        }
        entries = try ordered.map { entry in
          guard let entry else { throw NativeStubFileError.writeFailed }
          return entry
        }
      }
      if let customStage2 = plan.customStage2Data {
        let receiptName = "native-esp-custom-stage2"
        let identity: NativeStubFileIdentity
        if try file.containsEvidence(receiptName) {
          identity = try JSONDecoder().decode(
            NativeStubFileIdentity.self, from: file.readEvidence(receiptName))
          guard identity.bytes == customStage2.count,
            try espStore.identity(plan.stage2Path, maximum: customStage2.count) == identity
          else { throw NativeHandoffValidationError.changedContent }
        } else {
          identity = try await espStore.data(customStage2, at: plan.stage2Path)
          try file.publishEvidence(Self.encode(identity), identifier: receiptName)
        }
        entries.append(
          Entry(
            member: MachOBootObject.customStage2FileName, path: plan.stage2Path,
            identity: identity))
      }
      if let image = parts.layout.installIDs {
        let own = NativeInstallIDs(stubUUID: stub.uuid, planDigest: approved.planDigest)
        let document = try own.document(
          image: image, bootPartitionUUID: parts.partitions[1].uuid,
          rootPartitionUUID: parts.partitions[2].uuid)
        let identity: NativeStubFileIdentity
        if try file.containsEvidence(NativeInstallIDs.receiptName) {
          identity = try JSONDecoder().decode(
            NativeStubFileIdentity.self, from: file.readEvidence(NativeInstallIDs.receiptName))
          guard identity.bytes == document.count,
            identity.sha256 == NativeStubFileStore.hash(document),
            try espStore.identity(NativeInstallIDs.path, maximum: document.count) == identity
          else { throw NativeHandoffValidationError.changedContent }
        } else {
          identity = try await espStore.data(document, at: NativeInstallIDs.path)
          try file.publishEvidence(Self.encode(identity), identifier: NativeInstallIDs.receiptName)
        }
        entries.append(
          Entry(member: NativeInstallIDs.member, path: NativeInstallIDs.path, identity: identity))
      }
      // Aura overwrites this fixed-size checkpoint in place without editing FAT metadata.
      // Do not include the mutable log in the immutable installation receipt.
      let bootLogPath = "headless/aura.log"
      if !entries.contains(where: { $0.path.lowercased() == bootLogPath }) {
        _ = try await espStore.data(Data(count: 64 << 10), at: bootLogPath)
      }
      var proxyMarkerIdentity: NativeStubFileIdentity?
      if package.developerInstallMode?.writesAuraProxyMarker == true {
        proxyMarkerIdentity = try await espStore.data(Data(), at: AuraProxyMarker.fileName)
      }
      let icon = try await systemStore.member(
        plan.icon, archive: plan.archive, at: ".VolumeIcon.icns")
      let stage1: Data
      let legacy: NativeLegacyStage1.Receipt?
      if plan.usesLegacyStage1 {
        stage1 = try NativeLegacyStage1.fill(
          plan.stage1, uuid: esp.uuid.lowercased(), path: "m1n1/boot.bin")
        legacy = NativeLegacyStage1.Receipt(
          configuration: "legacy-text-v1",
          base: NativeStubFileIdentity(
            bytes: plan.stage1.count, sha256: NativeStubFileStore.hash(plan.stage1)))
      } else {
        stage1 = try NativeBootChain.fillStage1(
          plan.stage1, uuid: esp.uuid.lowercased(),
          path: plan.stage2Path, windowMilliseconds: plan.windowMilliseconds)
        legacy = nil
      }
      let stage1Identity = try await systemStore.data(stage1, at: Self.stage1Path)
      var machOIdentity: NativeStubFileIdentity?
      if let object = plan.stage1MachO {
        let machO = try MachOBootObject.fill(object, raw: plan.stage1, filled: stage1)
        machOIdentity = try await systemStore.data(machO, at: Self.stage1MachOPath)
      } else if !plan.usesLegacyStage1 {
        throw NativeBootChainError.missingMachOStage1
      }
      guard
        NativeESPLabelAdmission.matches(
          try disks.snapshot(), recorded: snapshot, espUUID: esp.uuid,
          label: parts.layout.parts[0].fatLabel, stubStoreUUID: stub.uuid)
      else { throw NativeOSPartitionError.changedLayout }
      try disks.verifyPartition(esp, snapshot.disk)
      try file.publishEvidence(
        Self.encode(
          Receipt(
            plan: approved.planDigest, firmware: plan.firmware,
            groupUUID: group, espUUID: esp.uuid, files: entries, icon: icon, stage1: stage1Identity,
            legacyStage1: legacy, stage1MachO: machOIdentity,
            executeWindow: machOIdentity == nil ? nil : plan.executeWindow,
            auraProxyMarker: proxyMarkerIdentity)
        ),
        identifier: "native-esp-files")
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      return try encoder.encode(value)
    }
  }
#endif
