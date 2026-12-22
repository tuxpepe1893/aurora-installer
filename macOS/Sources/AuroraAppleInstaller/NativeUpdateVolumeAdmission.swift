#if os(macOS)
  import Foundation

  /// macOS 27.2 can add an Update volume outside any volume group to the new
  /// startup container after the installer first records its layout. Admit at
  /// most one such volume in that container under the same rule as initial
  /// preparation; refuse a second Update volume, a grouped Update volume, or
  /// any other volume or container change.
  enum NativeUpdateVolumeAdmission {
    static func isUpdateVolume(_ volume: RemovalVolume) -> Bool {
      volume.roles == ["Update"] && volume.group == nil
        && UUID(uuidString: volume.uuid)?.uuidString == volume.uuid
    }

    /// Synthesized APFS volume BSD identifiers (such as `disk6s2` vs `disk2s2`)
    /// can renumber across a reboot while the underlying APFS volume identity,
    /// name, roles, and volume group stay identical.
    private static func matchesVolume(_ live: RemovalVolume, recorded: RemovalVolume) -> Bool {
      live.uuid == recorded.uuid && live.name == recorded.name
        && live.roles == recorded.roles && live.group == recorded.group
    }

    private static func sameVolumes(_ live: [RemovalVolume], _ recorded: [RemovalVolume]) -> Bool {
      guard live.count == recorded.count else { return false }
      let liveUUIDs = Set(live.map(\.uuid))
      let recordedUUIDs = Set(recorded.map(\.uuid))
      guard liveUUIDs.count == live.count, recordedUUIDs.count == recorded.count else {
        return false
      }
      let liveSorted = live.sorted { $0.uuid < $1.uuid }
      let recordedSorted = recorded.sorted { $0.uuid < $1.uuid }
      return zip(liveSorted, recordedSorted).allSatisfy { matchesVolume($0, recorded: $1) }
    }

    private static func sameContainer(
      _ live: RemovalContainer, _ recorded: RemovalContainer
    ) -> Bool {
      live.uuid == recorded.uuid && live.storeUUID == recorded.storeUUID
        && sameVolumes(live.volumes, recorded.volumes)
    }

    /// True when `live` matches `recorded` (tolerating renumbered synthesized
    /// APFS BSD identifiers), or matches `recorded` plus one new ungrouped
    /// Update volume when `recorded` had none.
    static func matches(_ live: [RemovalVolume], recorded: [RemovalVolume]) -> Bool {
      if sameVolumes(live, recorded) { return true }
      guard !recorded.contains(where: { $0.roles == ["Update"] }),
        live.count == recorded.count + 1
      else { return false }
      let known = Set(recorded.map(\.uuid))
      let added = live.filter { !known.contains($0.uuid) }
      guard added.count == 1, let update = added.first, isUpdateVolume(update) else {
        return false
      }
      return sameVolumes(live.filter { $0.uuid != update.uuid }, recorded)
    }

    static func matches(_ live: RemovalContainer, recorded: RemovalContainer) -> Bool {
      live.uuid == recorded.uuid && live.storeUUID == recorded.storeUUID
        && matches(live.volumes, recorded: recorded.volumes)
    }

    /// True when `live` matches `recorded`, allowing renumbered synthesized APFS
    /// container/volume BSD identifiers and at most one late-appearing ungrouped
    /// Update volume in the startup container named by `stubStoreUUID`.
    static func matches(
      _ live: RemovalSnapshot, recorded: RemovalSnapshot, stubStoreUUID: String
    ) -> Bool {
      guard live.disk == recorded.disk, live.devicePath == recorded.devicePath,
        live.diskSize == recorded.diskSize, live.macOSStoreUUID == recorded.macOSStoreUUID,
        live.macOSContainerUUID == recorded.macOSContainerUUID,
        live.partitions == recorded.partitions,
        live.containers.count == recorded.containers.count,
        Set(live.containers.map(\.uuid)).count == live.containers.count,
        Set(recorded.containers.map(\.uuid)).count == recorded.containers.count
      else { return false }
      let liveContainers = live.containers.sorted { $0.uuid < $1.uuid }
      let recordedContainers = recorded.containers.sorted { $0.uuid < $1.uuid }
      return zip(liveContainers, recordedContainers).allSatisfy { current, saved in
        saved.storeUUID == stubStoreUUID
          ? matches(current, recorded: saved)
          : sameContainer(current, saved)
      }
    }
  }
#endif
