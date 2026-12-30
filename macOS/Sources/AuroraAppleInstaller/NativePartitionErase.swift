#if os(macOS)
  import Foundation

  /// What Erase on the Partitions screen may delete. The screen and the
  /// helper apply this one rule to their own scans of the same disk, so a row
  /// offered as erasable is one the helper accepts, and the helper decides.
  ///
  /// Erase deletes a row's partitions and leaves their extent unallocated.
  /// It preserves Apple's system container and Recovery partition, the
  /// running macOS, and EFI partitions needed by startup containers that stay.
  enum NativePartitionErase {
    /// GPT partition types used by Windows, matched both by macOS MediaKit
    /// content names and by raw GPT Type GUIDs (case-insensitive).
    private static let windowsPartitionTypes: Set<String> = [
      "microsoft basic data",
      "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7",
      "microsoft reserved",
      "e3c9e316-0b5c-4db8-817d-f92df00215ae",
      "windows recovery",
      "de94bba4-06d1-4d40-a16a-bfd50179d6ac",
      "microsoft ldm metadata",
      "5808c8aa-7e8f-42e0-85d2-e1e90434cfb3",
      "microsoft ldm data",
      "af9b60a0-1431-4f62-bc68-3311714a69ad",
    ]

    static func isWindowsPartitionType(_ type: String) -> Bool {
      windowsPartitionTypes.contains(type.lowercased())
    }

    /// Windows may put a reserved or recovery partition between its EFI and
    /// data partitions. Use physical partition order, ignoring labels and gaps.
    static func possibleWindowsESPs(in diskOrder: [RemovalPartition]) -> Set<String> {
      Set(
        zip(diskOrder, diskOrder.dropFirst()).compactMap { esp, next in
          guard esp.type == "EFI", isWindowsPartitionType(next.type) else { return nil }
          return esp.uuid
        })
    }

    /// EFI partitions that neither immediately precede a Linux Filesystem
    /// partition nor are claimed by a startup container on disk. What the
    /// installer doesn't recognize as Linux is never erasable.
    static func unrecognizedESPs(in disk: NativeCollectedDisk) -> Set<String> {
      let diskOrder = disk.snapshot.partitions.sorted { $0.offset < $1.offset }
      let claimedByStub = Set(
        disk.containers.flatMap { container in
          container.systems.filter(\.stub).flatMap { $0.bootPartitions ?? [] }
        })
      var result = Set<String>()
      for (index, part) in diskOrder.enumerated() where part.type == "EFI" {
        if claimedByStub.contains(part.uuid) { continue }
        if index + 1 < diskOrder.count {
          let next = diskOrder[index + 1]
          if next.type == "Linux Filesystem", next.offset == part.end { continue }
        }
        result.insert(part.uuid)
      }
      return result
    }

    static func refusal(
      members: [RemovalPartition], disk: NativeCollectedDisk, deferPermissionDenied: Bool = false
    ) -> String? {
      let snapshot = disk.snapshot
      guard !members.isEmpty else { return "There’s nothing to erase here." }
      // The running store must be identifiable even when the selected row
      // contains another full macOS installation.
      let parts = snapshot.partitions.sorted { $0.offset < $1.offset }
      guard parts.contains(where: { $0.uuid == snapshot.macOSStoreUUID }) else {
        return "The macOS you’re running couldn’t be identified, so nothing can be erased."
      }
      for part in members {
        if part.uuid == snapshot.macOSStoreUUID {
          return "The macOS you’re running is never erased."
        }
        // Position still protects Apple's first and last partitions when a
        // damaged partition table reports an unexpected type.
        if ["Apple_APFS_ISC", "Apple_APFS_Recovery"].contains(part.type)
          || part.uuid == parts.first?.uuid || part.uuid == parts.last?.uuid
        {
          return "Apple’s system partitions are never erased."
        }
        if part.type == "Apple_APFS",
          !snapshot.containers.contains(where: { $0.storeUUID == part.uuid })
        {
          return
            "\(part.identifier) couldn’t be listed as an APFS container, so its contents can’t be reviewed for erasure."
        }
      }
      // An EFI partition stays while a kept container may start from it.
      let erased = Set(members.map(\.uuid))
      guard members.contains(where: { $0.type == "EFI" }) else { return nil }
      if !possibleWindowsESPs(in: parts).isDisjoint(with: erased) {
        return "This EFI partition may be needed to start Windows. The installer will keep it."
      }
      func unknown(_ name: String) -> String {
        "The installer can’t tell which EFI partition \(name) starts from, so it won’t erase any while \(name) is there. Erase \(name) first."
      }
      let strandsNothing = holdsAllLinux(
        members, disk: disk, deferPermissionDenied: deferPermissionDenied)
      // The row brings its own startup volume, so its EFI partition is that
      // one's. A kept startup volume that never got a boot object can't start
      // from it, and must not hold back every other installation.
      let hasOwnStub = members.contains { part in
        part.type == "Apple_APFS"
          && disk.containers.contains {
            $0.storeUUID == part.uuid && $0.systems.contains(where: \.stub)
          }
      }
      for part in parts
      where part.type == "Apple_APFS" && !erased.contains(part.uuid)
        && part.uuid != snapshot.macOSStoreUUID
      {
        guard let container = snapshot.containers.first(where: { $0.storeUUID == part.uuid })
        else { return unknown(part.identifier) }
        guard container.volumes.contains(where: { $0.roles == ["System"] }) else { continue }
        guard let facts = disk.containers.first(where: { $0.storeUUID == part.uuid }),
          !facts.systems.isEmpty
        else { return unknown(part.identifier) }
        for system in facts.systems where system.stub {
          guard let boot = system.bootPartitions else {
            if deferPermissionDenied, system.bootPartitionsPermissionDenied == true { continue }
            if strandsNothing { continue }
            if hasOwnStub, system.bootObjectMissing == true { continue }
            return unknown("“\(system.label)”")
          }
          if let part = members.first(where: { $0.type == "EFI" && boot.contains($0.uuid) }) {
            return
              "“\(system.label)” starts Linux from the EFI partition \(part.identifier). Erase “\(system.label)” together with it."
          }
        }
      }
      if !unrecognizedESPs(in: disk).isDisjoint(with: erased) {
        return
          "The installer can’t tell which operating system starts from this EFI partition, so it will keep it."
      }
      return nil
    }

    /// Whether `members` are one system with the disk's only EFI partition,
    /// which its own startup container names, and every partition that isn't
    /// Apple's. Another startup container, such as one left by an old
    /// installation, then has no Linux on this disk that it could start.
    private static func holdsAllLinux(
      _ members: [RemovalPartition], disk: NativeCollectedDisk, deferPermissionDenied: Bool
    ) -> Bool {
      let erased = Set(members.map(\.uuid))
      let esps = members.filter { $0.type == "EFI" }
      guard esps.count == 1, let esp = esps.first,
        disk.snapshot.partitions.allSatisfy({
          erased.contains($0.uuid) || $0.type.hasPrefix("Apple_APFS")
        })
      else { return false }
      return disk.containers.contains { container in
        erased.contains(container.storeUUID)
          && container.systems.contains { system in
            guard system.stub else { return false }
            // The helper reads what the unprivileged screen can't, and decides.
            return system.bootPartitions?.contains(esp.uuid)
              ?? (deferPermissionDenied && system.bootPartitionsPermissionDenied == true)
          }
      }
    }

    /// The disk once `members` are gone: the free extent their space joins,
    /// with the free space on either side, as inspection will then find it.
    static func freedExtent(members: [RemovalPartition], snapshot: RemovalSnapshot)
      -> (offset: UInt64, length: UInt64)?
    {
      let erased = Set(members.map(\.uuid))
      guard let first = members.map(\.offset).min(), let last = members.map(\.end).max() else {
        return nil
      }
      var after = snapshot
      after.partitions.removeAll { erased.contains($0.uuid) }
      after.containers.removeAll { erased.contains($0.storeUUID) }
      guard !after.partitions.isEmpty, let rows = try? NativeDiskInventory.extents(after),
        let free = rows.first(where: {
          $0.partition == nil && $0.offset <= first && $0.offset + $0.length >= last
        })
      else { return nil }
      return (free.offset, NativeInspectionMath.alignDown(free.length))
    }
  }
#endif
