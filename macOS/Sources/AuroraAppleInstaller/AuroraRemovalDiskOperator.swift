#if os(macOS)
  import Darwin
  import Foundation
  import OpenDirectory

  enum RemovalStartupTool: Sendable {
    case blessGetBoot
    case nvramPrint
  }

  /// All executable paths and verbs are fixed here, never supplied by the XPC peer.
  struct MacRemovalDiskOperator: RemovalDiskOperating {
    var commands: @Sendable ([String]) throws -> Data = {
      try Self.systemRun("/usr/sbin/diskutil", $0, timeout: Self.isQuery($0) ? 120 : nil)
    }
    /// Cleanup must still unmount an inspection-owned volume after cancellation.
    var cleanupCommands: (@Sendable ([String]) throws -> Data)?
    var targetType: @Sendable () throws -> String = {
      try SysctlHardwarePropertyReader().string(named: "hw.targettype")
    }
    var startupTools: @Sendable (RemovalStartupTool) throws -> Data = { tool in
      switch tool {
      case .blessGetBoot: try Self.systemRun("/usr/sbin/bless", ["--getBoot"], timeout: 120)
      case .nvramPrint: try Self.systemRun("/usr/sbin/nvram", ["-p"], timeout: 120)
      }
    }
    /// Runs `/usr/sbin/bless` with these arguments and the password line on
    /// stdin; throws RemovalStartupRefusal when it fails.
    var blessSetBoot:
      @Sendable (_ arguments: [String], _ input: Data, _ secret: Data) throws -> Void =
        { try Self.runBless($0, input: $1, secret: $2) }
    var openTree: @Sendable (_ mountPoint: String, _ device: String) throws -> RemovalFileTree = {
      try RemovalFileTree(mountPoint: $0, device: $1)
    }
    var makeMountPoint: @Sendable () throws -> URL = Self.privateMountPoint
    /// Opens an unmounted EFI partition's FAT32 file system for reading from its
    /// raw device; it is never mounted (see RemovalFATVolume).
    var openFAT:
      @Sendable (_ device: String, _ blockSize: Int, _ size: UInt64) throws ->
        any RemovalFileReading = { try RemovalFATVolume.rawDevice($0, blockSize: $1, size: $2) }
    /// Reads a Linux partition's primary Btrfs superblock from its raw device.
    var readBtrfsSuperblock: @Sendable (RemovalPartition) -> NativeBtrfsSuperblock? = {
      NativeBtrfsSuperblock.read(identifier: $0.identifier, size: $0.size)
    }

    /// Keeps the last snapshot while nothing could have changed the disk
    /// (see `DiskLayoutCache`). Nil reads the layout every time, as removal
    /// does.
    var layoutCache: DiskLayoutCache?

    func btrfsSuperblock(of partition: RemovalPartition) -> NativeBtrfsSuperblock? {
      readBtrfsSuperblock(partition)
    }

    func snapshot() throws -> RemovalSnapshot {
      try snapshot(maximumPartitions: 32)
    }

    /// Native installation inspection uses the same neutral disk graph without
    /// imposing the removal workflow's small, deliberately bounded layout.
    func snapshot(maximumPartitions: Int) throws -> RemovalSnapshot {
      if let layoutCache,
        let kept = layoutCache.snapshot(maximumPartitions: maximumPartitions)
      {
        InstallerLog.record(
          .debug, source: "diskutil",
          "Disk layout unchanged since it was read "
            + InstallerLog.duration(nanoseconds: kept.age) + " ago; no disk changed since")
        return kept.snapshot
      }
      let token = layoutCache?.begin()
      let snapshot: RemovalSnapshot
      do {
        snapshot = try readSnapshot(maximumPartitions: maximumPartitions)
      } catch {
        // A read that fails, fresh or not, says the kept layout can no longer
        // be trusted: forget it, and keep no read that started before.
        layoutCache?.invalidate()
        throw error
      }
      layoutCache?.keep(snapshot, maximumPartitions: maximumPartitions, since: token)
      return snapshot
    }

    private func readSnapshot(maximumPartitions: Int) throws -> RemovalSnapshot {
      _ = try targetType().lowercased()
      // The queries below run on other threads, which don't inherit the
      // task's log; each takes it along so every query is recorded.
      let log = InstallerLog.carried()
      // Wave 1: root volume info, internal physical disk listing, and both
      // APFS listings are independent read-only queries.
      let initial = ParallelReads(count: 4)
      DispatchQueue.concurrentPerform(iterations: 4) { index in
        initial.set(
          index,
          Result { () throws -> Any in
            try log.run { () throws -> Any in
              switch index {
              case 0: return try plist(["info", "-plist", "/"])
              case 1: return try plist(["list", "-plist", "internal", "physical"])
              case 2: return try volumeGroups()
              default: return try plist(["apfs", "list", "-plist"])
              }
            }
          })
      }
      guard let root = try initial.value(0) as? [String: Any],
        root["Internal"] as? Bool == true
      else { throw unreadable("D01", "macOS doesn’t report its startup volume as internal") }
      guard let stores = root["APFSPhysicalStores"] as? [[String: Any]], stores.count == 1,
        let store = stores.first?["APFSPhysicalStore"] as? String,
        let rootReference = root["APFSContainerReference"] as? String
      else {
        throw unreadable("D02", "the startup volume doesn’t name exactly one APFS store")
      }
      // Apple NVMe disks can report VirtualOrPhysical=Unknown in `info`.
      // Require membership in diskutil's independent internal/physical listing;
      // never infer that Unknown alone means a physical disk.
      guard let list = try initial.value(1) as? [String: Any],
        let whole = list["AllDisksAndPartitions"] as? [[String: Any]]
      else { throw unreadable("D03", "the list of internal disks is missing") }
      let matchingEntries = whole.filter { candidate in
        (candidate["Partitions"] as? [[String: Any]] ?? []).contains {
          $0["DeviceIdentifier"] as? String == store
        }
      }
      guard matchingEntries.count == 1, let entry = matchingEntries.first else {
        throw unreadable(
          "D04", "\(store) is on \(matchingEntries.count) listed internal disks, not on one")
      }
      let disk = try string(entry, "DeviceIdentifier")
      guard whole.filter({ $0["DeviceIdentifier"] as? String == disk }).count == 1,
        entry["Content"] as? String == "GUID_partition_scheme",
        let records = entry["Partitions"] as? [[String: Any]]
      else { throw unreadable("D05", "\(disk) isn’t listed once with a GUID partition map") }
      guard records.count <= maximumPartitions else {
        throw unreadable(
          "D06", "\(disk) has \(records.count) partitions, more than \(maximumPartitions)")
      }
      let identifiers = try records.map { try string($0, "DeviceIdentifier") }
      let storeMatches = identifiers.indices.filter { identifiers[$0] == store }
      guard Set(identifiers).count == identifiers.count,
        storeMatches.count == 1, let storeIndex = storeMatches.first
      else { throw unreadable("D07", "\(disk) lists a partition twice") }
      // Wave 2: whole-disk info and each partition's info (including the root
      // APFS physical store, queried once instead of twice) are independent.
      let diskIndex = identifiers.count
      let reads = ParallelReads(count: identifiers.count + 1)
      DispatchQueue.concurrentPerform(iterations: identifiers.count + 1) { index in
        reads.set(
          index,
          Result { () throws -> Any in
            try log.run { () throws -> Any in
              if index == diskIndex {
                return try plist(["info", "-plist", disk])
              }
              return try plist(["info", "-plist", identifiers[index]])
            }
          })
      }
      guard let diskInfo = try reads.value(diskIndex) as? [String: Any] else {
        throw unreadable("D10", "\(disk) has no details")
      }
      let kind = diskInfo["VirtualOrPhysical"] as? String ?? "missing"
      try requireMatch(
        "D08", disk,
        [
          ("DeviceIdentifier", string(diskInfo, "DeviceIdentifier", of: disk), disk),
          (
            "Size", "\(number(diskInfo, "Size", of: disk))",
            "\(number(entry, "Size", of: "\(disk) in the disk list"))"
          ),
          ("Internal", "\(diskInfo["Internal"] as? Bool == true)", "true"),
          ("WholeDisk", "\(diskInfo["WholeDisk"] as? Bool == true)", "true"),
          ("VirtualOrPhysical", kind, kind == "Unknown" ? kind : "Physical"),
          ("Content", diskInfo["Content"] as? String ?? "missing", "GUID_partition_scheme"),
        ])
      guard let physical = try reads.value(storeIndex) as? [String: Any],
        try string(physical, "ParentWholeDisk") == disk
      else { throw unreadable("D09", "\(store) isn’t reported as part of \(disk)") }
      let parts = try records.indices.map { index -> RemovalPartition in
        let part = identifiers[index]
        guard let info = try reads.value(index) as? [String: Any] else {
          throw unreadable("D10", "\(part) has no details")
        }
        // A BSD name may have been reassigned between list and info.
        let listed = records[index]
        try requireMatch(
          "D11", part,
          [
            ("ParentWholeDisk", string(info, "ParentWholeDisk", of: part), disk),
            ("DeviceIdentifier", string(info, "DeviceIdentifier", of: part), part),
            (
              "DiskUUID", uuid(info, "DiskUUID", of: part),
              uuid(listed, "DiskUUID", of: "\(part) in the disk list")
            ),
            (
              "Content", string(info, "Content", of: part),
              string(listed, "Content", of: "\(part) in the disk list")
            ),
            (
              "Size", "\(number(info, "Size", of: part))",
              "\(number(listed, "Size", of: "\(part) in the disk list"))"
            ),
          ])
        let offset = try number(info, "PartitionMapPartitionOffset", of: part)
        let size = try number(info, "Size", of: part)
        guard size > 0, !offset.addingReportingOverflow(size).overflow else {
          throw unreadable("D12", "\(part) has an impossible size or position")
        }
        return RemovalPartition(
          identifier: try string(info, "DeviceIdentifier", of: part),
          uuid: try uuid(info, "DiskUUID", of: part),
          type: try string(info, "Content", of: part), offset: offset, size: size,
          name: info["VolumeName"] as? String ?? "")
      }.sorted { $0.offset < $1.offset }
      guard Set(parts.map(\.uuid)).count == parts.count,
        try parts.last?.end ?? 0 <= number(diskInfo, "Size"),
        zip(parts, parts.dropFirst()).allSatisfy({ $0.end <= $1.offset })
      else {
        throw unreadable(
          "D13", "partitions of \(disk) overlap, share an ID or end behind the disk")
      }
      guard let groups = try initial.value(2) as? VolumeGroups,
        let apfs = try initial.value(3) as? [String: Any],
        let rawContainers = apfs["Containers"] as? [[String: Any]]
      else { throw unreadable("D14", "the list of APFS containers is missing") }
      var containers = [RemovalContainer]()
      var rootUUID: String?
      for raw in rawContainers {
        let container = raw["ContainerReference"] as? String ?? "an APFS container"
        guard let physicalStores = raw["PhysicalStores"] as? [[String: Any]] else {
          throw unreadable("D15", "\(container) has no list of stores")
        }
        let matching = physicalStores.compactMap { item in
          parts.first { $0.identifier == item["DeviceIdentifier"] as? String }
        }
        if matching.isEmpty { continue }
        do {
          let parsed = try parse(raw, reference: container, matching: matching, groups: groups)
          if raw["ContainerReference"] as? String == rootReference { rootUUID = parsed.uuid }
          containers.append(parsed)
        } catch let failure as RemovalFailure
          where raw["ContainerReference"] as? String != rootReference
        {
          // Only the running macOS has to be readable to go on. Without its
          // container, a partition is still listed and still in the way, and
          // Erase refuses it because its contents can't be reviewed.
          InstallerLog.record(
            .error, source: "diskutil", "\(container) is left out. \(failure.message)")
        }
      }
      guard let rootUUID else {
        throw unreadable("D18", "the running macOS isn’t in an APFS container of \(disk)")
      }
      return RemovalSnapshot(
        disk: disk, devicePath: try string(diskInfo, "DeviceTreePath"),
        diskSize: try number(diskInfo, "Size"), macOSStoreUUID: try uuid(physical, "DiskUUID"),
        macOSContainerUUID: rootUUID, partitions: parts,
        containers: containers.sorted { $0.uuid < $1.uuid })
    }

    private func parse(
      _ raw: [String: Any], reference: String, matching: [RemovalPartition], groups: VolumeGroups
    ) throws -> RemovalContainer {
      guard matching.count == 1, let volumes = raw["Volumes"] as? [[String: Any]],
        (raw["PhysicalStores"] as? [[String: Any]])?.count == 1
      else {
        throw unreadable("D16", "\(reference) has several stores or no list of volumes")
      }
      let containerUUID = try uuid(raw, "APFSContainerUUID", of: reference)
      if let failure = groups.failures[containerUUID] { throw failure }
      let parsed = try volumes.map { item -> RemovalVolume in
        let volume = "a volume of \(reference)"
        guard let roles = item["Roles"] as? [String] else {
          throw unreadable("D17", "\(volume) has no roles")
        }
        let volumeUUID = try uuid(item, "APFSVolumeUUID", of: volume)
        return RemovalVolume(
          uuid: volumeUUID, name: try string(item, "Name", of: volume), roles: roles.sorted(),
          group: groups.groupOfVolume[volumeUUID],
          identifier: try string(item, "DeviceIdentifier", of: volume))
      }.sorted { $0.uuid < $1.uuid }
      return RemovalContainer(uuid: containerUUID, storeUUID: matching[0].uuid, volumes: parsed)
    }

    /// Volume UUID → volume-group UUID, and why a container's groups can't be
    /// used, by container UUID.
    private struct VolumeGroups {
      var groupOfVolume = [String: String]()
      var failures = [String: RemovalFailure]()
    }

    /// A volume listed in two groups is invalid.
    private func volumeGroups() throws -> VolumeGroups {
      let listing = try plist(["apfs", "listVolumeGroups", "-plist"])
      guard let containers = listing["Containers"] as? [[String: Any]] else {
        throw unreadable("D19", "the list of APFS volume groups is missing")
      }
      var result = VolumeGroups()
      for container in containers {
        do {
          for group in container["VolumeGroups"] as? [[String: Any]] ?? [] {
            let groupUUID = try uuid(group, "APFSVolumeGroupUUID", of: "a volume group")
            guard let volumes = group["Volumes"] as? [[String: Any]] else {
              throw unreadable("D20", "an APFS volume group has no list of volumes")
            }
            for volume in volumes {
              let volumeUUID = try uuid(volume, "DiskUUID", of: "a volume in a group")
              guard result.groupOfVolume[volumeUUID] == nil else {
                throw unreadable("D21", "an APFS volume is in two volume groups")
              }
              result.groupOfVolume[volumeUUID] = groupUUID
            }
          }
        } catch let failure as RemovalFailure {
          // Without a container to pin it on, it could be the running macOS.
          result.failures[try uuid(container, "APFSContainerUUID", of: "a volume group list")] =
            failure
        }
      }
      return result
    }

    func evidence(for installation: RemovalInstallation, disk: String) throws -> RemovalEvidence {
      let esp = try withEFIPartition(installation.esp.identifier, uuid: installation.esp.uuid) {
        info in
        try string(info, "ParentWholeDisk") == disk && info["Content"] as? String == "EFI"
      } read: { tree in
        (
          try tree.read(["m1n1", "boot.bin"], limit: 64 << 20),
          try tree.read(["asahi", "stub_info.json"], limit: 1 << 20),
          try tree.read(["asahi", "installer.log"], limit: 32 << 20)
        )
      }
      let stub = try withVolume(installation.system.identifier, uuid: installation.system.uuid) {
        info in
        let stores = (info["APFSPhysicalStores"] as? [[String: Any]])?.compactMap {
          $0["APFSPhysicalStore"] as? String
        }
        return stores == [installation.stub.identifier]
      } read: { tree in
        (
          try tree.exists("Library"),
          try tree.read(
            ["Finish Installation.app", "Contents", "Resources", "boot.bin"],
            limit: RemovalEvidence.maximumStubBootObjectBytes)
        )
      }
      return RemovalEvidence(
        files: RemovalInstallFiles(
          espBootObject: esp.0, stubInfo: esp.1, installerLog: esp.2, stubHasLibrary: stub.0,
          stubBootObject: stub.1))
    }

    /// Reads an EFI partition in place when macOS already mounted it, otherwise
    /// straight from its raw device. It must be the one the approved snapshot
    /// names, by BSD identifier and UUID, before and after it is read.
    private func withEFIPartition<T>(
      _ identifier: String, uuid expected: String, belongs: ([String: Any]) throws -> Bool,
      read body: (any RemovalFileReading) throws -> T
    ) throws -> T {
      let info = try reviewed(identifier, uuid: expected, belongs: belongs)
      if let mounted = info["MountPoint"] as? String, !mounted.isEmpty {
        return try body(openTree(mounted, identifier))
      }
      let volume: any RemovalFileReading
      do {
        volume = try openFAT(
          identifier, Int(try number(info, "DeviceBlockSize")), try number(info, "Size"))
      } catch {
        throw RemovalFailure(message: "\(identifier) couldn’t be read without mounting it.")
      }
      let result = try body(volume)
      _ = try reviewed(identifier, uuid: expected, belongs: belongs)
      return result
    }

    private func reviewed(
      _ identifier: String, uuid expected: String, belongs: ([String: Any]) throws -> Bool
    ) throws -> [String: Any] {
      let info = try plist(["info", "-plist", identifier])
      guard try string(info, "DeviceIdentifier") == identifier,
        try uuid(info, "DiskUUID") == expected, try belongs(info)
      else { throw RemovalFailure(message: "\(identifier) isn’t the volume that was reviewed.") }
      return info
    }

    /// Reads a volume in place when macOS already mounted it, otherwise mounts it
    /// read-only at a private directory and unmounts it again. The volume must be
    /// the one the approved snapshot names, by BSD identifier and UUID.
    func withVolume<T>(
      _ identifier: String, uuid expected: String,
      belongs: ([String: Any]) throws -> Bool, read body: (RemovalFileTree) throws -> T
    ) throws -> T {
      let info = try reviewed(identifier, uuid: expected, belongs: belongs)
      if let mounted = info["MountPoint"] as? String, !mounted.isEmpty {
        return try body(openTree(mounted, identifier))
      }
      let directory = try makeMountPoint()
      let path = directory.resolvingSymlinksInPath().path
      func release() {
        if let data = try? cleanupRun(["info", "-plist", identifier]),
          let info = try? PropertyListSerialization.propertyList(from: data, format: nil)
            as? [String: Any],
          info["MountPoint"] as? String == path
        {
          _ = try? cleanupRun(["unmount", identifier])
        }
      }
      do {
        _ = try run(["mount", "readOnly", "nobrowse", "-mountPoint", path, identifier])
      } catch {
        release()
        _ = Darwin.rmdir(path)
        if error is CancellationError { throw error }
        throw RemovalFailure(message: "\(identifier) couldn’t be mounted read-only.")
      }
      let result = Result<T, any Error>(catching: {
        let mounted = try plist(["info", "-plist", identifier])
        guard let actual = mounted["MountPoint"] as? String,
          URL(fileURLWithPath: actual).resolvingSymlinksInPath().path == path,
          mounted["WritableVolume"] as? Bool == false
        else { throw RemovalFailure(message: "\(identifier) wasn’t mounted read-only.") }
        return try body(openTree(path, identifier))
      })
      do { _ = try cleanupRun(["unmount", identifier]) } catch {
        throw RemovalFailure(message: "\(identifier) couldn’t be unmounted after checking it.")
      }
      _ = Darwin.rmdir(path)
      return try result.get()
    }

    /// The persistent choice comes from `bless --getBoot`. A one-time choice
    /// (alt-boot-volume) counts only when it and boot-volume both name the
    /// running macOS: its APFS store and its volume group.
    func startup(_ snapshot: RemovalSnapshot) throws -> RemovalStartup {
      guard let variables = try? startupTools(.nvramPrint) else { return .unknown }
      var values = [String: [String]]()
      for line in String(decoding: variables, as: UTF8.self).split(whereSeparator: \.isNewline) {
        let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        values[String(fields[0]), default: []].append(fields.count > 1 ? String(fields[1]) : "")
      }
      guard let group = try? bootedGroup(snapshot) else { return .unknown }
      let macOS = RemovalBootTarget(store: snapshot.macOSStoreUUID, group: group)
      func target(_ name: String) -> RemovalBootTarget? {
        guard let found = values[name], found.count == 1 else { return nil }
        return RemovalBootTarget(nvram: found[0])
      }
      if values["alt-boot-volume"] != nil {
        guard target("alt-boot-volume") == macOS, target("boot-volume") == macOS else {
          return .nextStartupOverride
        }
      }
      guard let raw = try? startupTools(.blessGetBoot) else { return .unknown }
      let device = String(decoding: raw, as: UTF8.self).trimmingCharacters(
        in: .whitespacesAndNewlines)
      guard device.hasPrefix("/dev/disk"), !device.contains(" ") else { return .unknown }
      let identifier = String(device.dropFirst(5))
      guard let info = try? plist(["info", "-plist", identifier]),
        let stores = info["APFSPhysicalStores"] as? [[String: Any]], stores.count == 1,
        let store = stores[0]["APFSPhysicalStore"] as? String,
        let storeInfo = try? plist(["info", "-plist", store]),
        let storeUUID = try? uuid(storeInfo, "DiskUUID"),
        let parent = try? string(storeInfo, "ParentWholeDisk")
      else { return .unknown }
      if storeUUID == snapshot.macOSStoreUUID, parent == snapshot.disk {
        // Another macOS can share the container; the group tells them apart.
        guard (try? uuid(info, "APFSVolumeGroupID")) == group else { return .unknown }
        if values["boot-volume"] != nil, target("boot-volume") != macOS { return .unknown }
        return .macOS
      }
      let name = info["VolumeName"] as? String ?? ""
      return .other(name.isEmpty ? identifier : name)
    }

    func startupStores(_ snapshot: RemovalSnapshot) throws -> [String]? {
      guard let variables = try? startupTools(.nvramPrint) else { return nil }
      var stores = [String]()
      for line in String(decoding: variables, as: UTF8.self).split(whereSeparator: \.isNewline) {
        let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        guard fields[0] == "alt-boot-volume" else { continue }
        // A one-time choice can't be read: the next startup is unknown.
        guard fields.count > 1, let target = RemovalBootTarget(nvram: String(fields[1])) else {
          return nil
        }
        stores.append(target.store)
      }
      guard let raw = try? startupTools(.blessGetBoot) else { return nil }
      let device = String(decoding: raw, as: UTF8.self).trimmingCharacters(
        in: .whitespacesAndNewlines)
      guard device.hasPrefix("/dev/disk"), !device.contains(" "),
        let info = try? plist(["info", "-plist", String(device.dropFirst(5))]),
        let found = info["APFSPhysicalStores"] as? [[String: Any]], found.count == 1,
        let store = found[0]["APFSPhysicalStore"] as? String,
        let storeInfo = try? plist(["info", "-plist", store]),
        let persistent = try? uuid(storeInfo, "DiskUUID")
      else { return nil }
      return [persistent] + stores
    }

    func unmountVolumes(of partition: RemovalPartition, in snapshot: RemovalSnapshot) throws
      -> [String]
    {
      let targets: [(identifier: String, name: String)] =
        partition.type == "Apple_APFS"
        ? (snapshot.containers.first { $0.storeUUID == partition.uuid }?.volumes ?? []).filter {
          !$0.identifier.isEmpty
        }.map { ($0.identifier, $0.name) }
        : [(partition.identifier, partition.name.isEmpty ? partition.identifier : partition.name)]
      var unmounted = [String]()
      for target in targets {
        guard let info = try? plist(["info", "-plist", target.identifier]),
          let mount = info["MountPoint"] as? String, !mount.isEmpty
        else { continue }
        do { _ = try run(["unmount", target.identifier]) } catch {
          throw RemovalVolumeBusy(
            volume: target.name, stillUnmounted: remountVolumes(unmounted))
        }
        unmounted.append(target.identifier)
      }
      return unmounted
    }

    func remountVolumes(_ identifiers: [String]) -> [String] {
      identifiers.filter { (try? run(["mount", $0])) == nil }
    }

    /// The volume group of the running macOS, after proving `/` is still on
    /// the macOS store that removal returns the space to.
    private func bootedGroup(_ snapshot: RemovalSnapshot) throws -> String {
      let root = try plist(["info", "-plist", "/"])
      guard let stores = root["APFSPhysicalStores"] as? [[String: Any]], stores.count == 1,
        let store = stores[0]["APFSPhysicalStore"] as? String,
        let storeInfo = try? plist(["info", "-plist", store]),
        (try? uuid(storeInfo, "DiskUUID")) == snapshot.macOSStoreUUID,
        (try? string(storeInfo, "ParentWholeDisk")) == snapshot.disk
      else {
        throw RemovalFailure(
          message: "The macOS you’re running isn’t the one that gets the space back.")
      }
      return try uuid(root, "APFSVolumeGroupID")
    }

    func setMacOSStartup(
      _ snapshot: RemovalSnapshot, nextOnly: Bool, authorization: MachineOwnerAuthorization
    ) throws {
      _ = try bootedGroup(snapshot)
      let arguments =
        ["--mount", "/", "--setBoot"] + (nextOnly ? ["--nextonly"] : [])
        + ["--user", authorization.username, "--stdinpass"]
      try blessSetBoot(arguments, authorization.password + Data([10]), authorization.password)
    }

    static func runBless(
      _ arguments: [String], input: Data, secret: Data, executable: String = "/usr/sbin/bless"
    ) throws {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: executable)
      process.arguments = arguments
      process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
      let inputPipe = Pipe()
      let outputPipe = Pipe()
      process.standardInput = inputPipe
      process.standardOutput = outputPipe
      process.standardError = outputPipe
      let output = BoundedStandardErrorCollector(limit: 16_384)
      do { try output.start(reading: outputPipe.fileHandleForReading) } catch {
        throw RemovalStartupRefusal(reason: "bless couldn’t be started")
      }
      defer { output.cancel() }
      let exited = DispatchSemaphore(value: 0)
      process.terminationHandler = { _ in exited.signal() }
      let change = DiskLayoutCache.shared.starting(executable, arguments)
      defer { change?.finish() }
      let log = InstallerProcessLog.begin(executable, arguments, secrets: [secret, input])
      do { try process.run() } catch {
        log?.failed("Couldn't start")
        throw RemovalStartupRefusal(reason: "bless couldn’t be started")
      }
      let writer = inputPipe.fileHandleForWriting
      _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
      try? writer.write(contentsOf: input)
      try? writer.close()
      if exited.wait(timeout: .now() + 120) == .timedOut {
        process.terminate()
        _ = exited.wait(timeout: .now() + 5)
        log?.failed("Stopped: no answer within two minutes")
        throw RemovalStartupRefusal(reason: "bless didn’t finish within two minutes")
      }
      let captured = output.finish()
      log?.end(process, standardError: captured.data, truncated: captured.truncated)
      guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        let text = EngineStandardErrorRedactor.redact(
          captured.data, truncated: captured.truncated, secrets: [secret])
        let last = text.split(whereSeparator: \.isNewline)
          .map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }
        throw RemovalStartupRefusal(
          reason: String(
            (last ?? "bless stopped with code \(process.terminationStatus)").prefix(300)),
          output: String(text.suffix(4_096)))
      }
    }

    func growLimit(_ macOS: RemovalPartition, disk: String) throws -> UInt64 {
      try requireIdentity(macOS, disk: disk)
      let limits = try plist(["apfs", "resizeContainer", macOS.identifier, "limits", "-plist"])
      return try number(limits, "MaximumSize")
    }

    func deleteContainer(_ stub: RemovalPartition, disk: String) throws {
      try requireIdentity(stub, disk: disk)
      try mutate(["apfs", "deleteContainer", stub.identifier])
    }
    func erasePartition(_ partition: RemovalPartition, disk: String) throws {
      try requireIdentity(partition, disk: disk)
      try mutate(["eraseVolume", "free", "none", partition.identifier])
    }
    func growContainer(_ macOS: RemovalPartition, disk: String) throws {
      try requireIdentity(macOS, disk: disk)
      try mutate(["apfs", "resizeContainer", macOS.identifier, "0"])
    }

    /// Commands take the BSD identifier from the snapshot just validated, after
    /// proving it is still that partition on that disk. A UUID argument could
    /// resolve to an attached clone.
    private func requireIdentity(_ part: RemovalPartition, disk: String) throws {
      let info = try plist(["info", "-plist", part.identifier])
      guard try string(info, "DeviceIdentifier") == part.identifier,
        try uuid(info, "DiskUUID") == part.uuid, try string(info, "ParentWholeDisk") == disk,
        try string(info, "Content") == part.type,
        try number(info, "PartitionMapPartitionOffset") == part.offset,
        try number(info, "Size") == part.size
      else { throw RemovalFailure(message: "The disk identity changed. Removal stopped.") }
    }

    private func mutate(_ arguments: [String]) throws {
      try Task.checkCancellation()
      _ = try run(arguments)
    }
    private func plist(_ arguments: [String]) throws -> [String: Any] {
      guard
        let value = try PropertyListSerialization.propertyList(from: run(arguments), format: nil)
          as? [String: Any]
      else {
        throw unreadable("D22", "diskutil \(arguments.first ?? "") gave an unexpected answer")
      }
      return value
    }
    private func run(_ arguments: [String]) throws -> Data { try commands(arguments) }
    private func cleanupRun(_ arguments: [String]) throws -> Data {
      try (cleanupCommands ?? commands)(arguments)
    }

    /// Reading the disk, and mounting or unmounting the startup container to
    /// read it, may be given up on. A change to the partition map never is.
    static func isQuery(_ arguments: [String]) -> Bool {
      switch arguments.first {
      case "info", "list", "mount", "unmount": return true
      case "apfs":
        return ["list", "listVolumeGroups"].contains(arguments.dropFirst().first ?? "")
          || (arguments.count == 5 && arguments[1] == "resizeContainer"
            && arguments[3] == "limits")
      default: return false
      }
    }

    /// Runs a fixed tool. With `timeout`, a tool that hasn't finished in that
    /// many seconds is stopped and removal refuses, rather than waiting on a
    /// disk service that stopped answering. A failure quotes the tool's last
    /// line of standard error. When `onOutputLine` is provided, each non-empty
    /// trimmed line of standard output (split on `\n` and `\r`) is delivered
    /// incrementally while the tool runs.
    static func systemRun(
      _ executable: String, _ arguments: [String], timeout: Int? = nil,
      onOutputLine: (@Sendable (String) -> Void)? = nil
    )
      throws -> Data
    {
      let limit = 8 * 1_024 * 1_024
      let process = Process()
      process.executableURL = URL(fileURLWithPath: executable)
      process.arguments = arguments
      process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
      let outputPipe = Pipe()
      let errorPipe = Pipe()
      process.standardOutput = outputPipe
      process.standardError = errorPipe
      process.standardInput = FileHandle.nullDevice
      let output = BoundedStandardErrorCollector(limit: limit, onLine: onOutputLine)
      let errors = BoundedStandardErrorCollector(limit: 16_384)
      do {
        try output.start(reading: outputPipe.fileHandleForReading)
        try errors.start(reading: errorPipe.fileHandleForReading)
      } catch {
        throw RemovalFailure(message: "macOS could not start the disk operation.")
      }
      defer {
        output.cancel()
        errors.cancel()
      }
      let exited = DispatchSemaphore(value: 0)
      process.terminationHandler = { _ in exited.signal() }
      let change = DiskLayoutCache.shared.starting(executable, arguments)
      defer { change?.finish() }
      let log = InstallerProcessLog.begin(executable, arguments)
      do { try process.run() } catch {
        log?.failed("Couldn't start")
        throw error
      }
      if let timeout {
        if exited.wait(timeout: .now() + .seconds(timeout)) == .timedOut {
          process.terminate()
          _ = exited.wait(timeout: .now() + 5)
          log?.failed("Stopped: no answer within \(timeout) s")
          throw RemovalFailure(
            message: "macOS didn’t finish the disk operation within \(timeout) seconds.")
        }
      } else {
        exited.wait()
      }
      let result = output.finish()
      // Standard error is read only when it is quoted: after a failure.
      let failed = process.terminationReason != .exit || process.terminationStatus != 0
      let standardError = failed ? errors.finish() : (data: Data(), truncated: false)
      log?.end(process, standardError: standardError.data, truncated: standardError.truncated)
      guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        let said = String(decoding: standardError.data, as: UTF8.self)
          .split(whereSeparator: \.isNewline)
          .map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }
        throw RemovalFailure(
          message: "macOS could not complete the disk operation (code \(process.terminationStatus))"
            + (said.map { ": \($0.prefix(300))" } ?? "."))
      }
      guard !result.truncated else {
        throw RemovalFailure(message: "The disk response was too large.")
      }
      return result.data
    }
    static func privateMountPoint() throws -> URL {
      var template = Array(
        FileManager.default.temporaryDirectory.appendingPathComponent("aurora-removal-XXXXXX")
          .path.utf8CString)
      let path: String? = template.withUnsafeMutableBufferPointer { buffer in
        guard let base = buffer.baseAddress, let created = mkdtemp(base) else { return nil }
        return String(cString: created)
      }
      guard let path, !path.isEmpty else {
        throw RemovalFailure(
          message: "A private folder for checking the installation couldn’t be made.")
      }
      return URL(fileURLWithPath: path, isDirectory: true)
    }
    private func string(
      _ value: [String: Any], _ key: String, of subject: String = "the answer"
    ) throws -> String {
      guard let result = value[key] as? String, !result.isEmpty else {
        throw unreadable("D23", "\(subject) has no \(key)")
      }
      return result
    }
    private func uuid(
      _ value: [String: Any], _ key: String, of subject: String = "the answer"
    ) throws -> String {
      guard let result = UUID(uuidString: try string(value, key, of: subject)) else {
        throw unreadable("D24", "\(key) of \(subject) isn’t a UUID")
      }
      return result.uuidString
    }
    private func number(
      _ value: [String: Any], _ key: String, of subject: String = "the answer"
    ) throws -> UInt64 {
      guard let result = value[key] as? NSNumber, result.int64Value >= 0 else {
        throw unreadable("D25", "\(subject) has no valid \(key)")
      }
      return result.uint64Value
    }

    /// Refuses when two answers about one disk or partition differ, naming the
    /// first field that does and both of its values.
    private func requireMatch(
      _ code: String, _ subject: String, _ fields: [(name: String, found: String, listed: String)]
    ) throws {
      guard let field = fields.first(where: { $0.found != $0.listed }) else { return }
      // The first part of an ID tells two of them apart; the page may be posted.
      let shown = { (value: String) in
        UUID(uuidString: value) == nil ? value : "\(value.prefix(8))…"
      }
      throw unreadable(
        code, "\(field.name) of \(subject) is \(shown(field.found)), not \(shown(field.listed))")
    }

    /// A refusal while reading the disk. The code stands for one check, so a
    /// report or a photo of the page is enough to know which one refused. The
    /// reason names partitions and fields, never a volume's name.
    private func unreadable(_ code: String, _ reason: String) -> RemovalFailure {
      RemovalFailure(
        message: "Couldn’t verify the macOS disk layout (\(code): \(reason)).")
    }
  }

  /// Read-only access below one mount root: every component is opened with
  /// O_NOFOLLOW and must stay on the root's device, so a link can't lead the
  /// helper elsewhere. Only ENOENT counts as "absent".
  final class RemovalFileTree: @unchecked Sendable {
    private let root: Int32
    private let device: dev_t

    /// Opens a mount root and proves it is the root of `device`'s mount.
    convenience init(mountPoint: String, device: String) throws {
      guard let resolved = realpath(mountPoint, nil) else { throw Self.failure(mountPoint) }
      let path = String(cString: resolved)
      free(resolved)
      let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard descriptor >= 0 else { throw Self.failure(path) }
      var filesystem = statfs()
      var opened = stat()
      var named = stat()
      guard fstatfs(descriptor, &filesystem) == 0, fstat(descriptor, &opened) == 0,
        Self.text(&filesystem.f_mntfromname) == "/dev/\(device)",
        Self.text(&filesystem.f_mntonname) == path,
        lstat(path, &named) == 0, named.st_dev == opened.st_dev, named.st_ino == opened.st_ino
      else {
        close(descriptor)
        throw RemovalFailure(message: "\(device) isn’t mounted where macOS reported it.")
      }
      try self.init(descriptor: descriptor)
    }

    /// Takes ownership of an open directory descriptor.
    init(descriptor: Int32) throws {
      var info = stat()
      guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
        close(descriptor)
        throw RemovalFailure(message: "A checked volume couldn’t be opened.")
      }
      root = descriptor
      device = info.st_dev
    }

    deinit { close(root) }

    func exists(_ name: String) throws -> Bool {
      var info = stat()
      if fstatat(root, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
      guard errno == ENOENT else { throw Self.failure(name) }
      return false
    }

    func read(_ components: [String], limit: Int) throws -> Data? {
      try read(components, limit: limit, allowPermissionDenied: false)
    }

    func read(_ components: [String], limit: Int, allowPermissionDenied: Bool) throws -> Data? {
      let path = components.joined(separator: "/")
      var directory = dup(root)
      guard directory >= 0 else { throw Self.failure(path) }
      defer { close(directory) }
      for (index, component) in components.enumerated() {
        let last = index == components.count - 1
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (last ? 0 : O_DIRECTORY)
        let next = openat(directory, component, flags)
        if next < 0 {
          if errno == ENOENT || (allowPermissionDenied && errno == EACCES) { return nil }
          if errno == EACCES {
            throw RemovalFailure(
              message: "\(path) couldn’t be read safely.", permissionDenied: true)
          }
          throw Self.failure(path)
        }
        var info = stat()
        guard fstat(next, &info) == 0, info.st_dev == device,
          (info.st_mode & S_IFMT) == (last ? S_IFREG : S_IFDIR)
        else {
          close(next)
          throw Self.failure(path)
        }
        if !last {
          close(directory)
          directory = next
          continue
        }
        defer { close(next) }
        guard info.st_size >= 0, info.st_size <= off_t(limit) else { throw Self.failure(path) }
        var data = Data()
        if info.st_size > 0 { data.reserveCapacity(Int(info.st_size)) }
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
          let count = Darwin.read(next, &buffer, buffer.count)
          guard count >= 0 else { throw Self.failure(path) }
          if count == 0 { break }
          data.append(buffer, count: count)
          guard data.count <= limit else { throw Self.failure(path) }
        }
        return data
      }
      return nil
    }

    private static func failure(_ path: String) -> RemovalFailure {
      RemovalFailure(message: "\(path) couldn’t be read safely.")
    }

    private static func text<T>(_ value: inout T) -> String {
      withUnsafeBytes(of: &value) { bytes in
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
      }
    }
  }

  /// Where boot-volume and alt-boot-volume point: "<APFS type GUID>:<partition
  /// GUID, first three fields byte-swapped>:<volume group UUID>".
  struct RemovalBootTarget: Equatable, Sendable {
    let store: String
    let group: String

    init(store: String, group: String) {
      self.store = store
      self.group = group
    }

    init?(nvram value: String) {
      let fields = value.split(separator: ":", omittingEmptySubsequences: false)
      guard fields.count == 3, fields[0].uppercased() == "EF57347C-0000-AA11-AA11-00306543ECAC",
        let stored = UUID(uuidString: String(fields[1])),
        let group = UUID(uuidString: String(fields[2]))
      else { return nil }
      let b = stored.uuid
      store =
        UUID(
          uuid: (
            b.3, b.2, b.1, b.0, b.5, b.4, b.7, b.6, b.8, b.9, b.10, b.11, b.12, b.13, b.14, b.15
          )
        ).uuidString
      self.group = group.uuidString
    }
  }

  func requireRemovalAdministrator(_ authorization: MachineOwnerAuthorization) throws {
    let node = try ODNode(session: ODSession.default(), type: UInt32(kODNodeTypeLocalNodes))
    let user = try node.record(
      withRecordType: kODRecordTypeUsers, name: authorization.username, attributes: nil)
    let admin = try node.record(withRecordType: kODRecordTypeGroups, name: "admin", attributes: nil)
    do { try admin.isMemberRecord(user) } catch {
      throw RemovalFailure(message: "Use a macOS administrator account to remove Aurora.")
    }
  }

  /// Results of independent reads made on several threads at once.
  private final class ParallelReads: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Result<Any, any Error>?]
    init(count: Int) { results = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ result: Result<Any, any Error>) {
      lock.withLock { results[index] = result }
    }
    func value(_ index: Int) throws -> Any {
      guard let result = lock.withLock({ results[index] }) else {
        throw RemovalFailure(message: "The disk layout couldn’t be read.")
      }
      return try result.get()
    }
  }
#endif
