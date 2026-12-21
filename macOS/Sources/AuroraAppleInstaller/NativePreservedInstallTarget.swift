#if os(macOS)
  import Foundation

  enum NativePreservedInstallError: Error, Equatable, Sendable {
    case unavailable
    case changedLayout
    case imageTooLarge
    /// The kept ESP lacks room for the payload's files and their rollback copies.
    case espFull(requiredBytes: UInt64, availableBytes: UInt64)
    /// The installed Stage 1 is incompatible with keeping on Reset: either a
    /// Mach-O object an earlier installer enrolled unpadded (loading
    /// `m1n1/boot.bin`, or with no full execute window in Recovery's receipt),
    /// or an intact modern Stage 1 from an earlier revision whose code differs
    /// from the selected release on a same-distro Reset. Update Boot Loader
    /// re-enrolls the current Stage 1.
    case earlierStage1
    /// The Linux root partition belongs to a multi-device Btrfs filesystem,
    /// so Reset would overwrite only one member and orphan the others.
    case multiDeviceRoot(rootIdentifier: String, deviceCount: UInt64, peerIdentifiers: [String])
  }

  /// Read-only admission of an existing compatible installation for a future
  /// Stage-1-preserving rewrite. This value alone never authorizes a disk write.
  struct NativePreservedInstallTarget: Equatable, Sendable {
    let disk: String
    let title: String
    let group: String
    let stub: RemovalPartition
    let esp: RemovalPartition
    let boot: RemovalPartition
    let root: RemovalPartition
    let identityDigest: String

    static func admit(
      _ collected: NativeCollectedDisk, sourceIdentifier: String, title: String,
      bootImageBytes: UInt64, rootImageBytes: UInt64
    ) throws -> Self {
      let target = try recognize(collected, sourceIdentifier: sourceIdentifier, title: title)
      try target.admitImages(bootImageBytes: bootImageBytes, rootImageBytes: rootImageBytes)
      return target
    }

    static func recognize(
      _ collected: NativeCollectedDisk, sourceIdentifier: String, title: String? = nil
    ) throws -> Self {
      let snapshot = collected.snapshot
      _ = try NativeDiskInventory.extents(snapshot)
      let ordered = snapshot.partitions.sorted { $0.offset < $1.offset }
      guard let index = ordered.firstIndex(where: { $0.identifier == sourceIdentifier }),
        index + 3 < ordered.count,
        ordered[index].type == "Apple_APFS",
        ordered[index].uuid != snapshot.macOSStoreUUID,
        ordered[index + 1].type == "EFI",
        ordered[index + 2].type == "Linux Filesystem",
        ordered[index + 3].type == "Linux Filesystem"
      else { throw NativePreservedInstallError.unavailable }
      let parts = Array(ordered[index...index + 3])
      guard
        zip(parts, parts.dropFirst()).allSatisfy({ pair in
          pair.0.end == pair.1.offset
        }), Set(parts.map(\.uuid)).count == 4
      else { throw NativePreservedInstallError.changedLayout }
      let matchingFacts = collected.containers.filter { $0.storeUUID == parts[0].uuid }
      let matchingContainers = snapshot.containers.filter { $0.storeUUID == parts[0].uuid }
      guard matchingFacts.count == 1, matchingContainers.count == 1,
        matchingFacts[0].capacity == parts[0].size,
        matchingFacts[0].free <= matchingFacts[0].capacity,
        matchingFacts[0].systems.count == 1,
        let system = matchingFacts[0].systems.first,
        system.stub,
        NativeKnownInstallations.recognizedTitles.contains(system.label),
        title.map({ $0 == system.label }) ?? true,
        parts[1].name == NativeKnownInstallations.espLabel(for: system.label),
        UUID(uuidString: system.group) != nil,
        matchingContainers[0].volumes.filter({
          $0.roles == ["System"] && $0.group == system.group && $0.name == system.label
        }).count == 1,
        matchingContainers[0].volumes.filter({
          $0.roles == ["Data"] && $0.group == system.group
        }).count == 1,
        matchingContainers[0].volumes.filter({ $0.roles == ["Preboot"] }).count == 1,
        matchingContainers[0].volumes.filter({ $0.roles == ["Recovery"] }).count == 1
      else { throw NativePreservedInstallError.changedLayout }
      let container = matchingContainers[0]
      let roles = ["System", "Data", "Preboot", "Recovery"]
      let volumes = roles.compactMap { role in
        container.volumes.first { $0.roles == [role] }
      }
      guard UUID(uuidString: container.uuid) != nil,
        volumes.count == roles.count,
        Set(volumes.map(\.uuid)).count == volumes.count,
        volumes.allSatisfy({ UUID(uuidString: $0.uuid) != nil })
      else { throw NativePreservedInstallError.changedLayout }
      var fields = [
        "aurora.preserve-stage1-target", "1", snapshot.disk, system.label, system.group,
        container.uuid,
      ]
      for part in parts {
        fields += [
          part.identifier, part.type, part.name, part.uuid,
          String(part.offset), String(part.size),
        ]
      }
      for volume in volumes {
        fields += [volume.roles[0], volume.name, volume.uuid, volume.group ?? ""]
      }
      return Self(
        disk: snapshot.disk, title: system.label, group: system.group,
        stub: parts[0], esp: parts[1], boot: parts[2], root: parts[3],
        identityDigest: InstallerDigest.lengthPrefixedSHA256(fields).rawValue)
    }

    func admitImages(bootImageBytes: UInt64, rootImageBytes: UInt64) throws {
      guard bootImageBytes > 0, rootImageBytes > 0,
        bootImageBytes % 4096 == 0, rootImageBytes % 4096 == 0,
        bootImageBytes <= boot.size, rootImageBytes <= root.size
      else { throw NativePreservedInstallError.imageTooLarge }
    }
  }
#endif
