#if os(macOS)
  import Foundation

  /// Every part of the internal disk in disk order, from the same snapshot as
  /// the inventory, for the Partitions screen. Render-only: planning still
  /// uses the inventory's candidates, and removal its own fresh scan.
  public struct NativeDiskLayout: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
      /// Apple's system container or its Recovery partition.
      case appleSystem
      /// An APFS container with a macOS installation.
      case macOS
      /// A Linux installation: its startup container, EFI and Linux partitions.
      case linux
      case free
      /// Anything else, such as an APFS data container.
      case other
    }

    public struct Region: Equatable, Sendable {
      public let kind: Kind
      /// The partition; for a Linux installation, its startup container, which
      /// may come after its EFI and Linux partitions. Nil for free space.
      public let identifier: String?
      public let uuid: String?
      public let offsetBytes: UInt64
      public let lengthBytes: UInt64
      /// The system volume's name, or the partition's.
      public let name: String
      /// Free space inside an APFS container.
      public let freeBytes: UInt64?
      /// The system volume, whose own icon is shown when it is mounted.
      public let systemVolumeUUID: String?
      /// A title and layout this installer recognizes as its own.
      public let recognized: Bool
      /// Only the startup container an unfinished installation left.
      public let partial: Bool
      /// A Linux data partition can belong to a system in another region.
      public let hasStartupVolume: Bool
      /// Derived from the first partition's type, independent of its name.
      public let startsWithEFI: Bool
      /// Another installer's startup container with no EFI or Linux partition
      /// on this disk that could belong to it.
      public internal(set) var isLeftover: Bool
      /// The macOS that is running now.
      public let isRunningMacOS: Bool
      /// The partitions in this region, in disk order. Erase deletes exactly
      /// these and leaves their extent unallocated.
      public internal(set) var memberUUIDs: [String] = []
      /// Why Erase may not delete this region's partitions; nil when it may.
      public internal(set) var eraseRefusal: String?
      /// Erase is offered for non-running installations and data partitions
      /// only when the shared erase rule admits them.
      public var isErasable: Bool {
        [.macOS, .linux, .other].contains(kind) && !isRunningMacOS && eraseRefusal == nil
      }

      public init(
        kind: Kind, identifier: String? = nil, uuid: String? = nil, offsetBytes: UInt64,
        lengthBytes: UInt64, name: String, freeBytes: UInt64? = nil,
        systemVolumeUUID: String? = nil, recognized: Bool = false, partial: Bool = false,
        hasStartupVolume: Bool = true, startsWithEFI: Bool = false, isRunningMacOS: Bool = false,
        memberUUIDs: [String] = [],
        eraseRefusal: String? = nil, isLeftover: Bool = false
      ) {
        self.isLeftover = isLeftover
        self.memberUUIDs = memberUUIDs
        self.eraseRefusal = eraseRefusal
        self.kind = kind
        self.identifier = identifier
        self.uuid = uuid
        self.offsetBytes = offsetBytes
        self.lengthBytes = lengthBytes
        self.name = name
        self.freeBytes = freeBytes
        self.systemVolumeUUID = systemVolumeUUID
        self.recognized = recognized
        self.partial = partial
        self.hasStartupVolume = hasStartupVolume
        self.startsWithEFI = startsWithEFI
        self.isRunningMacOS = isRunningMacOS
      }

      public var endBytes: UInt64 { offsetBytes &+ lengthBytes }
    }

    public let diskBytes: UInt64
    public let regions: [Region]
    /// The startup container the removal service's own recognition would
    /// delete now. Nil when it would refuse this layout. The removal service
    /// scans again and decides; this only says which row it would act on.
    public let removableStartupContainerUUID: String?

    public init(diskBytes: UInt64, regions: [Region], removableStartupContainerUUID: String? = nil)
    {
      self.diskBytes = diskBytes
      self.regions = regions
      self.removableStartupContainerUUID = removableStartupContainerUUID
    }

    init(_ disk: NativeCollectedDisk, deferPermissionDenied: Bool = false) throws {
      let snapshot = disk.snapshot
      let rows = try NativeDiskInventory.extents(snapshot)
      let windowsESPs = NativePartitionErase.possibleWindowsESPs(in: rows.compactMap(\.partition))
      let protectedESPs = windowsESPs.union(NativePartitionErase.unrecognizedESPs(in: disk))
      let known = try NativeKnownInstallations.recognize(disk)
      var regions = [Region]()
      var index = 0
      func systemVolume(_ part: RemovalPartition, named label: String?) -> RemovalVolume? {
        let volumes = snapshot.containers.first { $0.storeUUID == part.uuid }?.volumes ?? []
        return volumes.first { $0.roles == ["System"] && (label == nil || $0.name == label) }
      }
      while index < rows.count {
        let row = rows[index]
        index += 1
        guard let part = row.partition else {
          regions.append(
            Region(kind: .free, offsetBytes: row.offset, lengthBytes: row.length, name: "Free"))
          continue
        }
        let facts = disk.containers.first { $0.storeUUID == part.uuid }
        // Never fold a Windows or unrecognized EFI partition into a Linux erase row.
        if protectedESPs.contains(part.uuid) {
          regions.append(
            Region(
              kind: .other, identifier: part.identifier, uuid: part.uuid,
              offsetBytes: part.offset, lengthBytes: part.size,
              name: part.name.isEmpty ? "EFI partition" : "EFI partition “\(part.name)”"))
          continue
        }
        switch part.type {
        case "Apple_APFS_ISC", "Apple_APFS_Recovery":
          regions.append(
            Region(
              kind: .appleSystem, identifier: part.identifier, uuid: part.uuid,
              offsetBytes: part.offset, lengthBytes: part.size,
              name: part.type == "Apple_APFS_ISC" ? "Apple system" : "Recovery"))
        case "Apple_APFS":
          if let installation = known.first(where: { $0.sourceIdentifier == part.identifier }) {
            let label = facts?.systems.first { $0.stub }?.label ?? part.name
            let end = installation.offsetBytes &+ installation.lengthBytes
            while index < rows.count, let next = rows[index].partition, next.offset < end {
              index += 1
            }
            regions.append(
              Region(
                kind: .linux, identifier: part.identifier, uuid: part.uuid,
                offsetBytes: installation.offsetBytes, lengthBytes: installation.lengthBytes,
                name: label, systemVolumeUUID: systemVolume(part, named: label)?.uuid,
                recognized: true, partial: installation.partial))
          } else if let system = facts?.systems.first(where: {
            !$0.stub && $0.version?.isEmpty == false
          }) {
            regions.append(
              Region(
                kind: .macOS, identifier: part.identifier, uuid: part.uuid,
                offsetBytes: part.offset, lengthBytes: part.size, name: system.label,
                freeBytes: facts?.free,
                systemVolumeUUID: systemVolume(part, named: system.label)?.uuid,
                isRunningMacOS: part.uuid == snapshot.macOSStoreUUID))
          } else if let stub = facts?.systems.first(where: \.stub) {
            // Another installer's Linux: its startup container, then its own
            // EFI and Linux partitions. Stop before any second or trailing EFI.
            var end = part.end
            var sawESP = false
            var sawLinux = false
            while index < rows.count, let next = rows[index].partition,
              !protectedESPs.contains(next.uuid),
              next.type == "Linux Filesystem" || (next.type == "EFI" && !sawESP && !sawLinux)
            {
              sawESP = sawESP || next.type == "EFI"
              sawLinux = sawLinux || next.type == "Linux Filesystem"
              end = next.end
              index += 1
            }
            regions.append(
              Region(
                kind: .linux, identifier: part.identifier, uuid: part.uuid,
                offsetBytes: part.offset, lengthBytes: end - part.offset, name: stub.label,
                systemVolumeUUID: systemVolume(part, named: stub.label)?.uuid))
          } else {
            let volumes = snapshot.containers.first { $0.storeUUID == part.uuid }?.volumes ?? []
            regions.append(
              Region(
                kind: .other, identifier: part.identifier, uuid: part.uuid,
                offsetBytes: part.offset, lengthBytes: part.size,
                name: volumes.first(where: { $0.roles.isEmpty || $0.roles == ["Data"] })?.name
                  ?? (part.name.isEmpty ? "APFS container" : part.name),
                freeBytes: facts?.free))
          }
        case "EFI", "Linux Filesystem":
          // Linux partitions with no startup container of their own: not an
          // installation, whatever the EFI partition is called. Stop before
          // any following EFI partition so another system is never folded in.
          var end = part.end
          while index < rows.count, let next = rows[index].partition,
            next.type == "Linux Filesystem"
          {
            end = next.end
            index += 1
          }
          regions.append(
            Region(
              kind: .linux, identifier: part.identifier, uuid: part.uuid,
              offsetBytes: part.offset, lengthBytes: end - part.offset,
              name: part.name.isEmpty ? "Linux" : part.name, hasStartupVolume: false,
              startsWithEFI: part.type == "EFI"))
        default:
          regions.append(
            Region(
              kind: .other, identifier: part.identifier, uuid: part.uuid,
              offsetBytes: part.offset, lengthBytes: part.size,
              name: part.name.isEmpty ? "Other" : part.name))
        }
      }
      regions = Self.joiningStartupVolumes(
        regions, disk: disk, deferPermissionDenied: deferPermissionDenied)
      // Linux without a startup container of its own may be started by any.
      // A protected ESP may also serve an existing startup volume.
      let hasLooseLinux =
        !protectedESPs.isEmpty || regions.contains { $0.kind == .linux && !$0.hasStartupVolume }
      let present = Set(snapshot.partitions.map(\.uuid))
      func starts(_ region: Region) -> Bool {
        disk.containers.contains { container in
          container.storeUUID == region.uuid
            && container.systems.contains {
              $0.bootPartitions?.contains(where: present.contains) == true
            }
        }
      }
      // Each region's partitions, and whether Erase may delete them, by the
      // rule the helper applies again to its own scan.
      for index in regions.indices where regions[index].kind != .free {
        let region = regions[index]
        let members = snapshot.partitions.filter {
          $0.offset >= region.offsetBytes && $0.end <= region.endBytes
        }.sorted { $0.offset < $1.offset }
        regions[index].memberUUIDs = members.map(\.uuid)
        regions[index].isLeftover =
          region.kind == .linux && region.hasStartupVolume && !region.recognized
          && members.count == 1 && !hasLooseLinux && !starts(region)
        switch region.kind {
        case .appleSystem:
          regions[index].eraseRefusal = "Apple’s system partitions are never erased."
        default:
          regions[index].eraseRefusal = NativePartitionErase.refusal(
            members: members, disk: disk, deferPermissionDenied: deferPermissionDenied)
        }
      }
      let removable: String?
      switch try? RemovalLayout.recognize(snapshot) {
      case .installation(let found, _, _): removable = found.stub.uuid
      case .partialInstallation(let stub, _, _, _): removable = stub.uuid
      default: removable = nil
      }
      self.init(
        diskBytes: snapshot.diskSize, regions: regions, removableStartupContainerUUID: removable)
    }

    /// Growing a startup volume can move it behind the Linux it starts. The
    /// two are one system: one region, so Erase never deletes half of it.
    ///
    /// Joined only when the partitions before the startup container touch it,
    /// hold a single EFI partition, and no other startup volume uses that EFI
    /// partition. The bootloader must name it. Where only root can read the
    /// bootloader, the unprivileged screen joins on the position alone; the
    /// helper reads it and refuses an erase whose partitions differ.
    private static func joiningStartupVolumes(
      _ regions: [Region], disk: NativeCollectedDisk, deferPermissionDenied: Bool
    ) -> [Region] {
      let partitions = disk.snapshot.partitions
      func members(_ region: Region) -> [RemovalPartition] {
        partitions.filter { $0.offset >= region.offsetBytes && $0.end <= region.endBytes }
      }
      func starts(_ facts: NativeContainerFacts, _ esp: RemovalPartition) -> Bool {
        facts.systems.contains { $0.stub && $0.bootPartitions?.contains(esp.uuid) == true }
      }
      var result = [Region]()
      for region in regions {
        guard let linux = result.last, linux.kind == .linux, !linux.hasStartupVolume,
          linux.startsWithEFI, region.kind == .linux, region.hasStartupVolume,
          !region.recognized, members(region).count == 1,
          let facts = disk.containers.first(where: { $0.storeUUID == region.uuid })
        else {
          result.append(region)
          continue
        }
        let esps = members(linux).filter { $0.type == "EFI" }
        let unreadable =
          deferPermissionDenied
          && facts.systems.contains {
            $0.stub && $0.bootPartitions == nil && $0.bootPartitionsPermissionDenied == true
          }
        guard esps.count == 1, let esp = esps.first, starts(facts, esp) || unreadable,
          !disk.containers.contains(where: { $0.storeUUID != region.uuid && starts($0, esp) })
        else {
          result.append(region)
          continue
        }
        result[result.count - 1] = Region(
          kind: .linux, identifier: region.identifier, uuid: region.uuid,
          offsetBytes: linux.offsetBytes, lengthBytes: region.endBytes - linux.offsetBytes,
          name: region.name, systemVolumeUUID: region.systemVolumeUUID, startsWithEFI: true)
      }
      return result
    }
  }
#endif
