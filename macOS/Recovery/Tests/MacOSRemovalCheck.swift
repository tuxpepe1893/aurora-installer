import Foundation

// The layout of a 251 GB M2 MacBook Air with macOS and one Aurora
// installation, as diskutil reports it (partition offsets and sizes from the
// Mac's GPT, 4096-byte sectors).
@main struct Check {
  static let isc = "A4F8108B-5947-4704-8443-270DA7A387F6"
  static let macStore = "BC0BE725-522A-482A-A65E-2920C3DCF8D8"
  static let stubStore = "19894DF2-B017-431A-90EB-F9D177CF75AC"
  static let esp = "764B2A84-F950-4D70-A95C-281C76B935D5"
  static let boot = "ED151AF0-50AD-44BE-AB84-72279BB58BBE"
  static let root = "36D0EBB8-8585-473E-8ACF-0E63AA658687"
  static let recovery = "BDEC1911-82EA-4D1E-BD69-BE51B7920694"
  static let macGroup = "1C4CD44A-0C57-46F1-A834-58808BFF3A68"
  static let stubGroup = "0E3F2FC4-18DE-42ED-955F-2CF407EB27E2"
  static let stubSystem = "A4514508-89A3-43F3-8DF8-0F6950D2FA3E"
  static let installation = WholeDiskInstallation(
    systemUUID: stubSystem, groupUUID: stubGroup, espUUID: esp)

  static func part(_ n: Int, _ uuid: String, _ type: String, _ start: UInt64, _ sectors: UInt64)
    -> (String, [String: Any])
  {
    (
      "disk0s\(n)",
      [
        "DeviceIdentifier": "disk0s\(n)", "ParentWholeDisk": "disk0", "DiskUUID": uuid,
        "Content": type, "PartitionMapPartitionOffset": start * 4096, "Size": sectors * 4096,
      ]
    )
  }
  static var basePartitions: [(String, [String: Any])] {
    [
      part(1, isc, "Apple_APFS_ISC", 6, 128000),
      part(2, macStore, "Apple_APFS", 128006, 43_972_388),
      part(3, stubStore, "Apple_APFS", 44_100_394, 610_304),
      part(4, esp, "EFI", 44_710_698, 128000),
      part(5, boot, "Linux Filesystem", 44_838_698, 262144),
      part(6, root, "Linux Filesystem", 45_100_842, 14_867_712),
      part(7, recovery, "Apple_APFS_Recovery", 59_968_630, 1_310_709),
    ]
  }
  static func vol(_ uuid: String, _ name: String, _ role: String) -> [String: Any] {
    ["APFSVolumeUUID": uuid, "Name": name, "Roles": [role], "DeviceIdentifier": "x"]
  }
  static func container(_ n: Int, _ uuid: String, _ store: String, _ vols: [[String: Any]])
    -> [String: Any]
  {
    [
      "APFSContainerUUID": uuid, "ContainerReference": "disk\(n)",
      "PhysicalStores": [["DeviceIdentifier": store]], "Volumes": vols,
    ]
  }
  static let macSystem = "289201F6-2691-4B71-8CB2-42C376C6986D"
  static var macVolumes: [[String: Any]] {
    [
      vol(macSystem, "Macintosh HD", "System"), vol(macGroup, "Data", "Data"),
      vol("B383A990-6E71-458A-880B-A18AA4CBD078", "Preboot", "Preboot"),
      vol("515CA90E-4695-49FD-A254-4EDA5A16FD34", "Recovery", "Recovery"),
      vol("F19BDFD6-EA36-4F24-A96E-083159C0319B", "Update", "Update"),
      vol("95FEA450-5D7B-480E-B582-09BDC69F8122", "VM", "VM"),
    ]
  }
  static var stubVolumes: [[String: Any]] {
    [
      vol(stubSystem, "Aurora", "System"), vol(stubGroup, "Aurora - Data", "Data"),
      vol("E82474F6-4007-4A8B-A931-6E938C151538", "Preboot", "Preboot"),
      vol("51D0B9F1-98AA-422D-82A8-012CD1EBC306", "Recovery", "Recovery"),
    ]
  }
  static var appleRecovery: [String: Any] {
    container(
      2, "44444444-4444-4444-8444-444444444444", "disk0s7",
      [
        vol("BEDC4AAE-2A98-4FD1-A663-55A8C9DD4321", "Recovery", "Recovery"),
        vol("58AEF347-E91A-497D-A223-AB0966493904", "Update", "Update"),
      ])
  }

  static var defaultGroups: [[String: Any]] {
    [
      [
        "APFSVolumeGroupUUID": macGroup,
        "Volumes": [["DiskUUID": macSystem], ["DiskUUID": macGroup]],
      ],
      [
        "APFSVolumeGroupUUID": stubGroup,
        "Volumes": [["DiskUUID": stubSystem], ["DiskUUID": stubGroup]],
      ],
    ]
  }
  static func layout(
    partitions: [(String, [String: Any])] = basePartitions,
    containers: [[String: Any]]? = nil, groups: [[String: Any]]? = nil,
    mutate: ((inout [[String: Any]], inout [[String: Any]]) -> Void)? = nil,
    checkStartupVolume: (String, String) throws -> Bool = { _, _ in false }
  ) throws -> WholeDiskLayout {
    let list: [String: Any] = [
      "AllDisksAndPartitions": [
        [
          "DeviceIdentifier": "disk0", "Content": "GUID_partition_scheme",
          "Partitions": partitions.map { ["DeviceIdentifier": $0.0] },
        ]
      ]
    ]
    var raw =
      containers ?? [
        container(
          1, "11111111-1111-4111-8111-111111111111", "disk0s1",
          [
            vol("08393B35-B9B9-4FC3-94C6-3D41B0F3F82C", "iSCPreboot", "Preboot"),
            vol("C3AB3355-5679-48DD-BE00-7A5B228D7CEE", "xART", "xART"),
            vol("6039D97A-18CD-4FDA-B6EA-C02650052F4D", "Hardware", "Hardware"),
            vol("83DBF329-2D48-4E41-8DC3-F93CD6D34A27", "Recovery", "Recovery"),
          ]),
        container(3, "22222222-2222-4222-8222-222222222222", "disk0s2", macVolumes),
        container(4, "33333333-3333-4333-8333-333333333333", "disk0s3", stubVolumes),
        appleRecovery,
        // An external drive's container is ignored.
        container(9, "55555555-5555-4555-8555-555555555555", "disk8s2", macVolumes),
      ]
    let infos = Dictionary(uniqueKeysWithValues: partitions)
    var listings = [[String: Any]]()
    for index in raw.indices {
      let stores = raw[index]["PhysicalStores"] as! [[String: Any]]
      let name = stores[0]["DeviceIdentifier"] as! String
      guard let part = infos[name] else { continue }
      raw[index]["DesignatedPhysicalStore"] = name
      raw[index]["PhysicalStores"] = [
        ["DeviceIdentifier": name, "DiskUUID": part["DiskUUID"]!, "Size": part["Size"]!]
      ]
      let vols = raw[index]["Volumes"] as! [[String: Any]]
      let ids = Set(vols.compactMap { $0["APFSVolumeUUID"] as? String })
      let local = (groups ?? defaultGroups).filter { group in
        let members = group["Volumes"] as! [[String: Any]]
        return members.contains { ids.contains($0["DiskUUID"] as! String) }
      }
      listings.append([
        "APFSContainerUUID": raw[index]["APFSContainerUUID"]!,
        "ContainerReference": raw[index]["ContainerReference"]!,
        "VolumeGroups": local,
      ])
    }
    mutate?(&raw, &listings)
    return try WholeDiskLayout.parse(
      disk: "disk0", diskSize: 251_000_193_024, list: list, infos: infos,
      apfs: ["Containers": raw], groups: ["Containers": listings],
      checkStartupVolume: checkStartupVolume)
  }
  static func refused(_ text: String, _ body: () throws -> Void) {
    do {
      try body()
      fatalError("expected refusal containing: \(text)")
    } catch let error as MacOSRemovalRefusal {
      precondition(error.message.contains(text), "unexpected refusal: \(error.message)")
    } catch { fatalError("unexpected error \(error)") }
  }

  /// Keep all GPT bytes fixed while one retained APFS volume changes.
  static func checkRetainedRecovery(
    _ before: WholeDiskLayout, _ after: WholeDiskLayout, _ plan: MacOSRemovalPlan,
    _ journal: [String: Any]
  ) throws {
    func replace(
      _ disk: WholeDiskLayout, _ store: String, _ role: String = "Recovery",
      _ change: (WholeDiskVolume) -> [WholeDiskVolume]
    ) -> WholeDiskLayout {
      let containers = disk.containers.map { c -> WholeDiskContainer in
        guard c.storeUUID == store else { return c }
        let volumes = c.volumes.flatMap { $0.roles == [role] ? change($0) : [$0] }
        return WholeDiskContainer(
          uuid: c.uuid, reference: c.reference, storeUUID: c.storeUUID, volumes: volumes)
      }
      return WholeDiskLayout(
        disk: disk.disk, diskSize: disk.diskSize, partitions: disk.partitions,
        containers: containers)
    }
    func changed(_ v: WholeDiskVolume) -> [WholeDiskVolume] {
      [
        WholeDiskVolume(
          uuid: "62D665B2-8441-49C6-87F3-29883C05936F", name: v.name, roles: v.roles, group: v.group
        )
      ]
    }
    var complete = journal
    complete["phase"] = "complete"
    for (store, role) in [
      (stubStore, "Recovery"), (recovery, "Recovery"), (stubStore, "Data"), (stubStore, "Preboot"),
    ] {
      let reviewed = replace(before, store, role, changed)
      let swapped = replace(after, store, role, changed)
      refused("disk changed") {
        try MacOSRemoval.requireUnchanged(plan, now: reviewed, installation: installation)
      }
      refused("Recovery") { try MacOSRemoval.verifyRemoved(plan, after: swapped) }
      for (record, now) in [(journal, reviewed), (journal, swapped), (complete, swapped)] {
        refused("Recovery") {
          _ = try MacOSRemoval.resume(journal: record, installation: installation, now: now)
        }
      }
      let missing = replace(after, store, role) { _ in [] }
      refused("Don’t restart") { try MacOSRemoval.verifyRemoved(plan, after: missing) }
      refused("Recovery") {
        _ = try MacOSRemoval.resume(journal: journal, installation: installation, now: missing)
      }
    }
    for store in [stubStore, recovery] {
      for invalid in [
        replace(before, store) { _ in [] },
        replace(before, store) { [$0] + changed($0) },
        replace(before, store) {
          [WholeDiskVolume(uuid: $0.uuid, name: $0.name, roles: $0.roles, group: stubGroup)]
        },
        replace(before, store) {
          [
            WholeDiskVolume(
              uuid: "00000000-0000-0000-0000-000000000000", name: $0.name, roles: $0.roles,
              group: nil)
          ]
        },
        replace(before, store) {
          [WholeDiskVolume(uuid: stubStore, name: $0.name, roles: $0.roles, group: nil)]
        },
        replace(before, store) {
          [
            WholeDiskVolume(
              uuid: $0.uuid, name: $0.name, roles: ["Recovery", "Preboot"], group: nil)
          ]
        },
      ] {
        refused("Recovery") { _ = try MacOSRemoval.plan(invalid, installation: installation) }
      }
    }
    let duplicated = replace(before, recovery) { _ in
      before.containers.first(where: { $0.storeUUID == stubStore })!.volumes.filter {
        $0.roles == ["Recovery"]
      }
    }
    refused("Recovery") { _ = try MacOSRemoval.plan(duplicated, installation: installation) }
    let conflicting = WholeDiskLayout(
      disk: before.disk, diskSize: before.diskSize, partitions: before.partitions,
      containers: before.containers + [before.containers.first { $0.storeUUID == recovery }!])
    refused("Recovery") { _ = try MacOSRemoval.plan(conflicting, installation: installation) }
    // Data/group may coincide, or be two different UUIDs. A third volume
    // cannot borrow a distinct group UUID as its own identity.
    let distinct = replace(before, stubStore, "Data", changed)
    let second = try MacOSRemoval.plan(distinct, installation: installation)
    precondition(second.retainedRecovery["auroraData"] != second.retainedRecovery["auroraGroup"])
    let alias = replace(distinct, recovery) {
      [WholeDiskVolume(uuid: stubGroup, name: $0.name, roles: $0.roles, group: nil)]
    }
    refused("Recovery") { _ = try MacOSRemoval.plan(alias, installation: installation) }
    let renumbered = WholeDiskLayout(
      disk: after.disk, diskSize: after.diskSize, partitions: after.partitions,
      containers: after.containers.reversed().enumerated().map { i, c in
        WholeDiskContainer(
          uuid: c.uuid, reference: "disk\(i + 12)", storeUUID: c.storeUUID,
          volumes: c.volumes.reversed())
      })
    try MacOSRemoval.verifyRemoved(plan, after: renumbered)
    let resume = try MacOSRemoval.resume(
      journal: journal, installation: installation, now: renumbered)
    precondition(resume == .finish)
    for (record, now) in [(journal, before), (journal, after), (complete, after)] {
      var legacy = record
      legacy.removeValue(forKey: "retainedRecovery")
      refused("no retained Recovery") {
        _ = try MacOSRemoval.resume(journal: legacy, installation: installation, now: now)
      }
      for key in plan.retainedRecovery.keys {
        var tampered = record
        var ids = plan.retainedRecovery
        ids[key] = macStore
        tampered["retainedRecovery"] = ids
        refused("Recovery") {
          _ = try MacOSRemoval.resume(journal: tampered, installation: installation, now: now)
        }
      }
    }
    for id in [isc, recovery, root] {
      let resized = WholeDiskLayout(
        disk: after.disk, diskSize: after.diskSize,
        partitions: after.partitions.map { p in
          p.uuid == id
            ? WholeDiskPartition(
              identifier: p.identifier, uuid: p.uuid, type: p.type, offset: p.offset,
              size: p.size - 4096) : p
        }, containers: after.containers)
      if id == root {
        let done = try MacOSRemoval.resume(
          journal: complete, installation: installation, now: resized)
        precondition(done == .complete)
      } else {
        refused("retained Apple") {
          _ = try MacOSRemoval.resume(journal: complete, installation: installation, now: resized)
        }
      }
    }
    for mode: BootMode in [.singleBoot, .dualBoot] {
      precondition(MacOSRemoval.linuxRecord(journal, bootMode: mode)["retainedRecovery"] == nil)
    }
  }

  static func checkListingBindings() throws {
    // Real diskutil reports UUID and size alongside each physical store.
    // Matching BSD names alone must never be enough.
    for (field, value) in [
      ("DiskUUID", macStore as Any), ("DiskUUID", NSNull() as Any), ("Size", 1 as Any),
      ("Size", true as Any), ("Size", 2.0 as Any), ("DeviceIdentifier", "disk9s3" as Any),
    ] {
      refused("APFS container") {
        _ = try layout(mutate: { apfs, _ in
          var stores = apfs[2]["PhysicalStores"] as! [[String: Any]]
          stores[0][field] = value
          apfs[2]["PhysicalStores"] = stores
        })
      }
    }
    refused("APFS container") {
      _ = try layout(mutate: { apfs, _ in apfs[2]["DesignatedPhysicalStore"] = "disk0s2" })
    }
    refused("APFS volumes") {
      _ = try layout(mutate: { apfs, _ in
        var volumes = apfs[3]["Volumes"] as! [[String: Any]]
        volumes[0]["APFSVolumeUUID"] = stubSystem
        apfs[3]["Volumes"] = volumes
      })
    }
    refused("APFS container") {
      var stale = basePartitions
      stale[2].1["APFSContainerReference"] = "disk99"
      _ = try layout(partitions: stale)
    }
    // No groups is an explicit empty array. Missing rows, stale references
    // and cross-container members cannot stand in for a matching inventory.
    for change: (inout [[String: Any]]) -> Void in [
      { $0.removeLast() },
      { $0[3].removeValue(forKey: "VolumeGroups") },
      { $0[3]["VolumeGroups"] = "malformed" },
      { $0[3]["APFSContainerUUID"] = stubStore },
      { $0[3]["ContainerReference"] = "disk99" },
      { $0.append($0[3]) },
      { $0[2]["VolumeGroups"] = $0[1]["VolumeGroups"] },
      { $0[2]["VolumeGroups"] = [defaultGroups[1], defaultGroups[1]] },
    ] {
      refused("volume groups") { _ = try layout(mutate: { _, listings in change(&listings) }) }
    }
    for extra in [["DiskUUID": macSystem], ["DeviceIdentifier": "disk99s1"], ["Role": "Recovery"]] {
      refused("volume groups") {
        _ = try layout(mutate: { _, listings in
          var group = defaultGroups[1]
          var members = group["Volumes"] as! [[String: String]]
          members[0].merge(extra) { _, replacement in replacement }
          group["Volumes"] = members
          listings[2]["VolumeGroups"] = [group]
        })
      }
    }
    let reordered = try layout(mutate: { _, listings in listings.reverse() })
    let canonical = try layout()
    precondition(reordered == canonical)
  }

  static func main() throws {
    try checkListingBindings()
    // The normal case: exactly macOS goes; six partitions stay.
    var probes = [String]()
    let before = try layout(checkStartupVolume: { id, reference in
      precondition(id == macSystem)
      probes.append(reference)
      return false
    })
    precondition(probes == ["disk3"])  // No external disk, no unrelated volume.
    refused("couldn’t check System") {
      _ = try layout(checkStartupVolume: { _, _ in
        throw MacOSRemovalRefusal(message: "couldn’t check System")
      })
    }
    refused("no macOS") {
      let startup = try layout(checkStartupVolume: { _, _ in true })
      _ = try MacOSRemoval.plan(startup, installation: installation)
    }
    let plan = try MacOSRemoval.plan(before, installation: installation)
    precondition(plan.partition.uuid == macStore && plan.partition.identifier == "disk0s2")
    precondition(plan.kept.map(\.uuid) == [isc, stubStore, esp, boot, root, recovery])
    precondition(plan.installationStoreUUID == stubStore && plan.otherStartupContainers.isEmpty)
    let free = MacOSRemoval.freedExtent(plan)
    precondition(free.offset == 128006 * 4096)
    precondition(free.size == 43_972_388 * 4096)
    let text = MacOSRemoval.describe(plan)
    precondition(text.contains("disk0s2") && text.contains("“Macintosh HD”"))
    precondition(
      text.contains("Aurora startup container") && text.contains("Apple System Recovery"))
    let record = MacOSRemoval.claimRecord(plan, removedAt: Date(timeIntervalSince1970: 0))
    precondition(record["removedPartitionUUID"] as? String == macStore)
    precondition(record["freeSize"] as? UInt64 == 43_972_388 * 4096)
    _ = try JSONSerialization.data(withJSONObject: record)
    try MacOSRemoval.requireUnchanged(plan, now: before, installation: installation)

    // After deletion: verified only when every kept partition is unchanged.
    let afterParts = basePartitions.filter { $0.0 != "disk0s2" }
    var afterContainers = (try layout()).containers
    afterContainers.removeAll { $0.storeUUID == macStore }
    let after = WholeDiskLayout(
      disk: "disk0", diskSize: before.diskSize,
      partitions: try layout(
        partitions: afterParts,
        containers: [
          container(4, "33333333-3333-4333-8333-333333333333", "disk0s3", stubVolumes)
        ]
      ).partitions, containers: afterContainers)
    try MacOSRemoval.verifyRemoved(plan, after: after)
    refused("still on the disk") { try MacOSRemoval.verifyRemoved(plan, after: before) }
    var moved = after
    moved = WholeDiskLayout(
      disk: "disk0", diskSize: after.diskSize,
      partitions: after.partitions.map {
        $0.uuid == root
          ? WholeDiskPartition(
            identifier: $0.identifier, uuid: $0.uuid, type: $0.type, offset: $0.offset,
            size: $0.size - 4096) : $0
      }, containers: after.containers)
    refused("had to stay changed") { try MacOSRemoval.verifyRemoved(plan, after: moved) }

    // Once macOS is gone there is nothing to remove.
    refused("no macOS") {
      _ = try MacOSRemoval.plan(after, installation: installation)
    }
    // A layout that changed between review and deletion is refused.
    let changed = try layout(
      partitions: basePartitions.map {
        $0.0 == "disk0s6"
          ? part(
            6, "66666666-6666-4666-8666-666666666666", "Linux Filesystem", 45_100_842, 14_867_712)
          : $0
      })
    refused("disk changed") {
      try MacOSRemoval.requireUnchanged(plan, now: changed, installation: installation)
    }
    // Apple's first and last partitions must be where Apple puts them.
    refused("first partition") {
      _ = try MacOSRemoval.plan(
        try layout(
          partitions: basePartitions.map {
            $0.0 == "disk0s1" ? part(1, isc, "Apple_APFS", 6, 128000) : $0
          }), installation: installation)
    }
    refused("last partition") {
      _ = try MacOSRemoval.plan(
        try layout(partitions: Array(basePartitions.dropLast())), installation: installation)
    }
    // Another installation's identity isn't this one.
    refused("startup container couldn’t be found") {
      _ = try MacOSRemoval.plan(
        before,
        installation: WholeDiskInstallation(
          systemUUID: macSystem, groupUUID: stubGroup, espUUID: esp))
    }
    refused("EFI partition couldn’t be found") {
      _ = try MacOSRemoval.plan(
        before,
        installation: WholeDiskInstallation(
          systemUUID: stubSystem, groupUUID: stubGroup, espUUID: boot))
    }
    // Without group membership a System volume is not a full macOS: refused,
    // not guessed.
    refused("aren’t one volume group") {
      _ = try MacOSRemoval.plan(
        try layout(groups: [
          [
            "APFSVolumeGroupUUID": stubGroup,
            "Volumes": [["DiskUUID": stubSystem], ["DiskUUID": stubGroup]],
          ]
        ]), installation: installation)
    }
    // Two macOS installations: ambiguous.
    let second = "77777777-7777-4777-8777-777777777777"
    let secondSystem = "DDDDDDDD-DDDD-4DDD-8DDD-DDDDDDDDDDDD"
    let secondData = "EEEEEEEE-EEEE-4EEE-8EEE-EEEEEEEEEEEE"
    let otherMac = [
      vol(secondSystem, "Second macOS", "System"), vol(secondData, "Second Data", "Data"),
      vol("D1099523-D30A-421C-B7BC-CDCF98BF434B", "Update", "Update"),
    ]
    let twoMac =
      basePartitions.prefix(6) + [
        part(8, second, "Apple_APFS", 59_968_554, 76),
        part(7, recovery, "Apple_APFS_Recovery", 59_968_630, 1_310_709),
      ]
    refused("2 macOS installations") {
      _ = try MacOSRemoval.plan(
        try layout(
          partitions: Array(twoMac),
          containers: [
            container(3, "22222222-2222-4222-8222-222222222222", "disk0s2", macVolumes),
            container(4, "33333333-3333-4333-8333-333333333333", "disk0s3", stubVolumes),
            container(5, "88888888-8888-4888-8888-888888888888", "disk0s8", otherMac),
          ],
          groups: defaultGroups + [
            [
              "APFSVolumeGroupUUID": secondData,
              "Volumes": [["DiskUUID": secondSystem], ["DiskUUID": secondData]],
            ]
          ]), installation: installation)
    }
    // A startup slot (System volume, no Update volume) is kept and named.
    let slotStore = "99999999-9999-4999-8999-999999999999"
    let slotSystem = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
    let withSlot =
      basePartitions.prefix(6) + [
        part(8, slotStore, "Apple_APFS", 59_968_554, 76),
        part(7, recovery, "Apple_APFS_Recovery", 59_968_630, 1_310_709),
      ]
    let slotPlan = try MacOSRemoval.plan(
      try layout(
        partitions: Array(withSlot),
        containers: [
          appleRecovery,
          container(3, "22222222-2222-4222-8222-222222222222", "disk0s2", macVolumes),
          container(4, "33333333-3333-4333-8333-333333333333", "disk0s3", stubVolumes),
          container(
            5, "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB", "disk0s8",
            [
              vol(slotSystem, "Aurora 27.2", "System")
            ]),
        ]), installation: installation)
    precondition(slotPlan.partition.uuid == macStore)
    precondition(slotPlan.otherStartupContainers.map(\.storeUUID) == [slotStore])
    precondition(slotPlan.kept.contains { $0.uuid == slotStore })
    // An APFS partition diskutil can't list as a container is refused.
    refused("couldn’t be listed") {
      _ = try MacOSRemoval.plan(
        try layout(containers: [
          container(4, "33333333-3333-4333-8333-333333333333", "disk0s3", stubVolumes)
        ]), installation: installation)
    }
    // Overlapping partitions and missing fields refuse.
    refused("overlap") {
      _ = try MacOSRemoval.plan(
        try layout(
          partitions: basePartitions.map {
            $0.0 == "disk0s3" ? part(3, stubStore, "Apple_APFS", 44_100_000, 610_304) : $0
          }), installation: installation)
    }
    refused("couldn’t be read") {
      var broken = basePartitions
      broken[3].1.removeValue(forKey: "PartitionMapPartitionOffset")
      _ = try layout(partitions: broken)
    }
    // deleteContainer deletes every volume in the container: a second macOS
    // or a volume someone added to macOS's container refuses, naming them.
    let withExtra: [[String: Any]] =
      macVolumes + [
        ["APFSVolumeUUID": "CCCCCCCC-CCCC-4CCC-8CCC-CCCCCCCCCCCC", "Name": "Photos", "Roles": []]
      ]
    refused("“Photos” (no role) isn’t part of macOS") {
      _ = try MacOSRemoval.plan(
        try layout(containers: [
          container(3, "22222222-2222-4222-8222-222222222222", "disk0s2", withExtra),
          container(4, "33333333-3333-4333-8333-333333333333", "disk0s3", stubVolumes),
        ]), installation: installation)
    }
    let dualMac =
      macVolumes + [
        vol(secondSystem, "Macintosh HD 2", "System"), vol(secondData, "Data 2", "Data"),
      ]
    refused("2 System volumes") {
      _ = try MacOSRemoval.plan(
        try layout(
          containers: [
            container(3, "22222222-2222-4222-8222-222222222222", "disk0s2", dualMac),
            container(4, "33333333-3333-4333-8333-333333333333", "disk0s3", stubVolumes),
          ],
          groups: [
            [
              "APFSVolumeGroupUUID": macGroup,
              "Volumes": [["DiskUUID": macSystem], ["DiskUUID": macGroup]],
            ],
            [
              "APFSVolumeGroupUUID": secondData,
              "Volumes": [["DiskUUID": secondSystem], ["DiskUUID": secondData]],
            ],
            [
              "APFSVolumeGroupUUID": stubGroup,
              "Volumes": [["DiskUUID": stubSystem], ["DiskUUID": stubGroup]],
            ],
          ]), installation: installation)
    }
    let twoVM = macVolumes + [vol("FFFFFFFF-FFFF-4FFF-8FFF-FFFFFFFFFFFF", "VM 2", "VM")]
    refused("more than one VM volume") {
      _ = try MacOSRemoval.plan(
        try layout(containers: [
          container(3, "22222222-2222-4222-8222-222222222222", "disk0s2", twoVM),
          container(4, "33333333-3333-4333-8333-333333333333", "disk0s3", stubVolumes),
        ]), installation: installation)
    }
    // Find My, from nvram -x -p and optional system_profiler SPHardwareDataType.
    precondition(MacOSRemoval.findMyOn(nvram: ["fmm-mobileme-token-FMM": Data([1])]))
    precondition(
      MacOSRemoval.findMyOn(nvram: [
        "4D1EDE05-38C7-4A6A-9CC6-4BCCA8B38C14:fmm-mobileme-token-FMM": Data([1])
      ]))
    precondition(!MacOSRemoval.findMyOn(nvram: ["boot-args": "", "fmm-computer-name": "Mac"]))
    precondition(
      MacOSRemoval.activationLockBlocked(
        nvram: ["boot-args": ""],
        hardwareProfile: [["_items": [["activation_lock_status": "activation_lock_enabled"]]]]))
    precondition(
      MacOSRemoval.activationLockBlocked(
        nvram: ["boot-args": ""],
        hardwareProfile: [["_items": [["activation_lock_status": "unknown_state"]]]]))
    precondition(
      !MacOSRemoval.activationLockBlocked(
        nvram: ["boot-args": ""],
        hardwareProfile: [["_items": [["activation_lock_status": "activation_lock_disabled"]]]]))
    precondition(
      MacOSRemoval.activationLockBlocked(nvram: ["boot-args": ""], hardwareProfile: nil))
    precondition(
      MacOSRemoval.activationLockBlocked(
        nvram: ["boot-args": ""], hardwareProfile: [["_items": [["hw_model": "Mac17,3"]]]]))
    precondition(
      MacOSRemoval.activationLockBlocked(
        nvram: ["boot-args": ""], hardwareProfile: [["_items": []]]))
    precondition(
      MacOSRemoval.activationLockBlocked(
        nvram: ["fmm-mobileme-token-FMM": Data([1])],
        hardwareProfile: [["_items": [["activation_lock_status": "activation_lock_disabled"]]]]))
    // R5-08: Malformed/mixed-type or empty _items in any section must fail closed!
    precondition(
      MacOSRemoval.activationLockBlocked(
        nvram: ["boot-args": ""],
        hardwareProfile: [
          ["_items": [["activation_lock_status": "activation_lock_disabled"]]],
          ["_items": [["activation_lock_status": "activation_lock_enabled"], "malformed"]],
        ]))
    precondition(
      MacOSRemoval.activationLockBlocked(
        nvram: ["boot-args": ""],
        hardwareProfile: [
          ["_items": [["activation_lock_status": "activation_lock_disabled"]]],
          ["_items": []],
        ]))

    // P0-02: requireActivationLockOff handles genuinely absent /usr/sbin/system_profiler
    // via explicit opt-in while staying strictly fail-closed on dirty NVRAM or present profiler.
    let cleanNVRAM: [String: Any] = ["boot-args": ""]
    let dirtyNVRAM: [String: Any] = ["fmm-mobileme-token-FMM": Data([1])]
    let disabledProfile: [[String: Any]] = [
      ["_items": [["activation_lock_status": "activation_lock_disabled"]]]
    ]
    let enabledProfile: [[String: Any]] = [
      ["_items": [["activation_lock_status": "activation_lock_enabled"]]]
    ]
    let corruptProfile: [[String: Any]] = [["_items": []]]
    // Present + disabled -> passes without waiver (even if flag supplied).
    let alPresentNoFlag = try MacOSRemoval.requireActivationLockOff(
      nvram: cleanNVRAM, hardwareProbe: .profile(disabledProfile),
      acceptUnverifiedActivationLock: false)
    precondition(
      alPresentNoFlag == ActivationLockCheckResult(waivedUnverifiedActivationLock: false))
    let alPresentWithFlag = try MacOSRemoval.requireActivationLockOff(
      nvram: cleanNVRAM, hardwareProbe: .profile(disabledProfile),
      acceptUnverifiedActivationLock: true)
    precondition(
      alPresentWithFlag == ActivationLockCheckResult(waivedUnverifiedActivationLock: false))
    // Present + enabled -> ALWAYS refuses (even with flag).
    for flag in [false, true] {
      refused("Find My / Activation Lock is enabled") {
        _ = try MacOSRemoval.requireActivationLockOff(
          nvram: cleanNVRAM, hardwareProbe: .profile(enabledProfile),
          acceptUnverifiedActivationLock: flag)
      }
    }
    // Present + corrupt/empty _items or unreadable -> ALWAYS refuses (even with flag).
    for flag in [false, true] {
      refused("Find My / Activation Lock is enabled or could not be confirmed disabled") {
        _ = try MacOSRemoval.requireActivationLockOff(
          nvram: cleanNVRAM, hardwareProbe: .profile(corruptProfile),
          acceptUnverifiedActivationLock: flag)
      }
      refused("Activation Lock status couldn’t be read") {
        _ = try MacOSRemoval.requireActivationLockOff(
          nvram: cleanNVRAM, hardwareProbe: .unreadable,
          acceptUnverifiedActivationLock: flag)
      }
    }
    // Absent without flag -> refuses with clear instructions naming --accept-unverified-activation-lock.
    refused("/usr/sbin/system_profiler is absent") {
      _ = try MacOSRemoval.requireActivationLockOff(
        nvram: cleanNVRAM, hardwareProbe: .profilerAbsent,
        acceptUnverifiedActivationLock: false)
    }
    refused("--accept-unverified-activation-lock") {
      _ = try MacOSRemoval.requireActivationLockOff(
        nvram: cleanNVRAM, hardwareProbe: .profilerAbsent,
        acceptUnverifiedActivationLock: false)
    }
    // Absent with flag + clean NVRAM -> passes with waivedUnverifiedActivationLock == true.
    let alAbsentWithFlag = try MacOSRemoval.requireActivationLockOff(
      nvram: cleanNVRAM, hardwareProbe: .profilerAbsent,
      acceptUnverifiedActivationLock: true)
    precondition(
      alAbsentWithFlag == ActivationLockCheckResult(waivedUnverifiedActivationLock: true))
    // Absent with flag + dirty NVRAM -> ALWAYS refuses!
    refused("Find My is on for this Mac") {
      _ = try MacOSRemoval.requireActivationLockOff(
        nvram: dirtyNVRAM, hardwareProbe: .profilerAbsent,
        acceptUnverifiedActivationLock: true)
    }
    refused("Find My is on for this Mac") {
      _ = try MacOSRemoval.requireActivationLockOff(
        nvram: dirtyNVRAM, hardwareProbe: .profile(disabledProfile),
        acceptUnverifiedActivationLock: true)
    }
    precondition(
      MacOSRemoval.unverifiedActivationLockWarning.contains(
        "ACTIVATION LOCK NOT HARDWARE-VERIFIED"))
    precondition(
      MacOSRemoval.unverifiedActivationLockWarning.contains(
        "--accept-unverified-activation-lock"))
    precondition(MacOSRemoval.unverifiedActivationLockWarning.contains("icloud.com/find"))

    // Another Aurora startup container that has acquired an Update volume must
    // be kept as another startup container, never misclassified as macOS.
    let slotWithUpdateCID = "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB"
    let slotWithUpdate = WholeDiskLayout(
      disk: "disk0", diskSize: before.diskSize,
      partitions: Array(withSlot).map {
        WholeDiskPartition(
          identifier: $0.0, uuid: $0.1["DiskUUID"] as! String, type: $0.1["Content"] as! String,
          offset: ($0.1["PartitionMapPartitionOffset"] as! NSNumber).uint64Value,
          size: ($0.1["Size"] as! NSNumber).uint64Value)
      },
      containers: [
        before.containers.first(where: { $0.storeUUID == recovery })!,
        WholeDiskContainer(
          uuid: "22222222-2222-4222-8222-222222222222", reference: "disk3", storeUUID: macStore,
          volumes: before.containers.first(where: { $0.storeUUID == macStore })!.volumes),
        WholeDiskContainer(
          uuid: "33333333-3333-4333-8333-333333333333", reference: "disk4", storeUUID: stubStore,
          volumes: before.containers.first(where: { $0.storeUUID == stubStore })!.volumes),
        WholeDiskContainer(
          uuid: slotWithUpdateCID, reference: "disk5", storeUUID: slotStore,
          volumes: [
            WholeDiskVolume(
              uuid: slotSystem, name: "Aurora 27.2", roles: ["System"], group: slotSystem),
            WholeDiskVolume(
              uuid: "12345678-1234-4123-8123-1234567890AB", name: "Update", roles: ["Update"],
              group: nil),
          ], isStartupContainer: true),
      ])
    let slotWithUpdatePlan = try MacOSRemoval.plan(slotWithUpdate, installation: installation)
    precondition(slotWithUpdatePlan.partition.uuid == macStore)
    precondition(slotWithUpdatePlan.otherStartupContainers.map(\.uuid) == [slotWithUpdateCID])

    // Recovery Assistant readiness: promoted stub, complete Preboot metadata,
    // APFS volume owner, and a FileVault recovery key.
    let ownerGUID = "99999999-1111-4222-8333-444444444444"
    let readyStub = WholeDiskRecoveryReadiness(
      hasInstallMarker: false, hasSystemVersion: true, hasDisabledSystemVersion: false,
      missingPrebootFiles: [])
    let ownerOnlyUsers: [String: Any] = [
      "Users": [
        [
          "APFSCryptoUserUUID": ownerGUID, "APFSCryptoUserType": "LocalOpenDirectory",
          "VolumeOwner": true,
        ]
      ]
    ]
    let ownerAndPRKUsers: [String: Any] = [
      "Users": [
        [
          "APFSCryptoUserUUID": ownerGUID, "APFSCryptoUserType": "LocalOpenDirectory",
          "VolumeOwner": true,
        ],
        [
          "APFSCryptoUserUUID": "EBC6C064-0000-11AA-AA11-00306543ECAC",
          "APFSCryptoUserType": "PersonalRecovery", "VolumeOwner": false,
        ],
      ]
    ]
    try MacOSRemoval.requireRecoveryReady(
      readyStub, owner: "aurora-owner", generatedUID: ownerGUID, usersPlist: ownerAndPRKUsers)
    let pair = ownerAndPRKUsers["Users"] as! [[String: Any]]
    let local = pair[0]
    let personal = pair[1]
    func ambiguous(_ rows: [[String: Any]], uid: String = ownerGUID) {
      refused("incomplete or ambiguous") {
        try MacOSRemoval.requireRecoveryReady(
          readyStub, owner: "aurora-owner", generatedUID: uid, usersPlist: ["Users": rows])
      }
    }
    func with(_ row: [String: Any], _ key: String, _ value: Any?) -> [String: Any] {
      var copy = row
      copy[key] = value
      return copy
    }

    // A record with both a recovery type and a true VolumeOwner flag must
    // never satisfy both tests. Recovery records may carry that flag when
    // they are distinct from the local owner.
    let recoveryOwner = with(personal, "VolumeOwner", true)
    ambiguous([recoveryOwner], uid: personal["APFSCryptoUserUUID"] as! String)
    ambiguous([with(local, "APFSCryptoUserType", "PersonalRecovery"), personal])
    ambiguous([with(local, "APFSCryptoUserType", nil), personal])
    ambiguous([with(local, "VolumeOwner", nil), personal])
    for fakeFlag in [0, 1, 2] {
      ambiguous([with(local, "VolumeOwner", fakeFlag), personal])
    }
    ambiguous([])
    ambiguous([local, local, personal])
    ambiguous([local, personal, personal])
    ambiguous([local, personal, with(personal, "APFSCryptoUserType", "iCloudRecovery")])
    let prkID = personal["APFSCryptoUserUUID"] as! String
    ambiguous([local, personal, with(personal, "APFSCryptoUserUUID", prkID.lowercased())])
    ambiguous([local, with(personal, "APFSCryptoUserUUID", ownerGUID)])
    ambiguous([local, with(personal, "APFSCryptoUserUUID", nil)])
    ambiguous([local, with(personal, "APFSCryptoUserType", nil)])
    for bad in ["", "invalid", "00000000-0000-0000-0000-000000000000", prkID + "\0hidden"] {
      ambiguous([with(local, "APFSCryptoUserUUID", bad), personal], uid: bad)
      ambiguous([local, with(personal, "APFSCryptoUserUUID", bad)])
    }
    for kind in ["PersonalRecovery", "Personal Recovery Key", "iCloudRecovery", "iCloud Recovery"] {
      let accountID = "ABCDEF01-3456-4789-8ABC-DEF012345678"
      let account = with(
        with(local, "APFSCryptoUserUUID", accountID.lowercased()),
        "APFSCryptoUserType", "Local Open Directory User")
      let recovery = with(recoveryOwner, "APFSCryptoUserType", kind)
      try MacOSRemoval.requireRecoveryReady(
        readyStub, owner: "aurora-owner", generatedUID: accountID,
        usersPlist: ["Users": [recovery, account]])
    }
    refused("no recognized personal or iCloud FileVault recovery record") {
      try MacOSRemoval.requireRecoveryReady(
        readyStub, owner: "aurora-owner", generatedUID: ownerGUID,
        usersPlist: [
          "Users": [local, with(personal, "APFSCryptoUserType", "InstitutionalRecovery")]
        ])
    }
    refused("still marked as installing") {
      try MacOSRemoval.requireRecoveryReady(
        WholeDiskRecoveryReadiness(
          hasInstallMarker: true, hasSystemVersion: true, hasDisabledSystemVersion: false,
          missingPrebootFiles: []),
        owner: "aurora-owner", generatedUID: ownerGUID, usersPlist: ownerAndPRKUsers)
    }
    refused("still marked as installing") {
      try MacOSRemoval.requireRecoveryReady(
        WholeDiskRecoveryReadiness(
          hasInstallMarker: false, hasSystemVersion: false, hasDisabledSystemVersion: true,
          missingPrebootFiles: []),
        owner: "aurora-owner", generatedUID: ownerGUID, usersPlist: ownerAndPRKUsers)
    }
    refused("Preboot recovery metadata is incomplete") {
      try MacOSRemoval.requireRecoveryReady(
        WholeDiskRecoveryReadiness(
          hasInstallMarker: false, hasSystemVersion: true, hasDisabledSystemVersion: false,
          missingPrebootFiles: ["CryptoUserInfo.plist", "secureaccesstoken.plist"]),
        owner: "aurora-owner", generatedUID: ownerGUID, usersPlist: ownerAndPRKUsers)
    }
    refused("not listed as an APFS volume owner") {
      try MacOSRemoval.requireRecoveryReady(
        readyStub, owner: "aurora-owner", generatedUID: ownerGUID,
        usersPlist: [
          "Users": [
            [
              "APFSCryptoUserUUID": ownerGUID, "APFSCryptoUserType": "LocalOpenDirectory",
              "VolumeOwner": false,
            ],
            [
              "APFSCryptoUserUUID": "EBC6C064-0000-11AA-AA11-00306543ECAC",
              "APFSCryptoUserType": "PersonalRecovery", "VolumeOwner": false,
            ],
          ]
        ])
    }
    refused("no recognized personal or iCloud FileVault recovery record") {
      try MacOSRemoval.requireRecoveryReady(
        readyStub, owner: "aurora-owner", generatedUID: ownerGUID, usersPlist: ownerOnlyUsers)
    }

    // An interrupted removal resumes only on an exact match.
    let journal = MacOSRemoval.journal(plan, removedAt: Date(timeIntervalSince1970: 0))
    let roundTrip =
      try JSONSerialization.jsonObject(
        with: try JSONSerialization.data(withJSONObject: journal)) as! [String: Any]
    let notStarted = try MacOSRemoval.resume(
      journal: roundTrip, installation: installation, now: before)
    precondition(notStarted == .notStarted)
    let finish = try MacOSRemoval.resume(journal: roundTrip, installation: installation, now: after)
    precondition(finish == .finish)
    var complete = roundTrip
    complete["phase"] = "complete"
    let done = try MacOSRemoval.resume(journal: complete, installation: installation, now: after)
    precondition(done == .complete)
    // Completed journal must verify matching ESP handoff receipt (removed.json or claimed.json).
    let matchingRemoved = MacOSRemoval.linuxRecord(roundTrip, bootMode: .dualBoot)
    try MacOSRemoval.verifyCompletedHandoffReceipt(
      journal: complete, removed: .record(matchingRemoved), claimed: .absent)
    // Intermediate claimed.json is valid ONLY while full matching removed.json is still present.
    try MacOSRemoval.verifyCompletedHandoffReceipt(
      journal: complete,
      removed: .record(matchingRemoved),
      claimed: .record([
        "schema": 1,
        "phase": "moved-root",
        "removedPartitionUUID": macStore,
        "espUUID": esp,
      ]))
    // Standalone claimed.json is valid ONLY when removed.json is genuinely absent (ENOENT),
    // with terminal phase == "claimed", schema 1, and matching canonical UUIDs.
    let validClaimed: [String: Any] = [
      "schema": 1,
      "phase": "claimed",
      "removedPartitionUUID": macStore,
      "espUUID": esp,
    ]
    try MacOSRemoval.verifyCompletedHandoffReceipt(
      journal: complete, removed: .absent, claimed: .record(validClaimed))
    refused("no matching aurora/whole-disk/removed.json or terminal claimed.json receipt") {
      try MacOSRemoval.verifyCompletedHandoffReceipt(
        journal: complete, removed: .absent, claimed: .absent)
    }
    // Terminal claimed.json MUST NEVER mask a conflicting or unreadable removed.json (R3-24).
    var mismatchedRemoved = matchingRemoved
    mismatchedRemoved["espUUID"] = boot
    refused("does not match the completed macOS removal journal") {
      try MacOSRemoval.verifyCompletedHandoffReceipt(
        journal: complete,
        removed: .record(mismatchedRemoved),
        claimed: .record(validClaimed))
    }
    refused("unreadable or malformed") {
      try MacOSRemoval.verifyCompletedHandoffReceipt(
        journal: complete,
        removed: .unreadable("corrupt JSON"),
        claimed: .record(validClaimed))
    }
    // Companion claimed.json alongside valid removed.json MUST also validate (R4-05):
    // terminal claimed, unreadable claimed, or mismatched intermediate claimed MUST refuse.
    refused("conflicts with removed.json") {
      try MacOSRemoval.verifyCompletedHandoffReceipt(
        journal: complete,
        removed: .record(matchingRemoved),
        claimed: .record(validClaimed))
    }
    refused("unreadable or malformed") {
      try MacOSRemoval.verifyCompletedHandoffReceipt(
        journal: complete,
        removed: .record(matchingRemoved),
        claimed: .unreadable("truncated claimed.json"))
    }
    refused("conflicts with removed.json") {
      try MacOSRemoval.verifyCompletedHandoffReceipt(
        journal: complete,
        removed: .record(matchingRemoved),
        claimed: .record([
          "schema": 1,
          "phase": "root-shrunk",
          "removedPartitionUUID": macStore,
          "espUUID": boot,
        ]))
    }
    // Pre-removal and publication receipt checks (R4-05, R5-03, R5-04).
    for phase in MacOSRemoval.validIntermediateClaimPhases {
      try MacOSRemoval.verifyCompletedHandoffReceipt(
        journal: complete,
        removed: .record(matchingRemoved),
        claimed: .record([
          "schema": 1,
          "phase": phase,
          "removedPartitionUUID": macStore,
          "espUUID": esp,
        ]))
    }
    precondition(MacOSRemoval.validIntermediateClaimPhases.count == 15)
    // Orphan grow-luks.json MUST refuse pre-removal, publication, and removed-pair verification,
    // while legitimate post-claim growth (removed absent + terminal claimed) stays allowed (R5-04).
    let growRecord: [String: Any] = ["schema": 1, "phase": "grow"]
    try MacOSRemoval.verifyCompletedHandoffReceipt(
      journal: complete, removed: .absent, claimed: .record(validClaimed),
      growLuks: .record(growRecord))
    refused("grow-luks.json exists") {
      try MacOSRemoval.verifyCompletedHandoffReceipt(
        journal: complete, removed: .record(matchingRemoved), claimed: .absent,
        growLuks: .record(growRecord))
    }
    try MacOSRemoval.requireNoPreRemovalReceipts(
      removed: .absent, claimed: .absent, growLuks: .absent)
    refused("existing or unreadable aurora/whole-disk receipt") {
      try MacOSRemoval.requireNoPreRemovalReceipts(
        removed: .absent, claimed: .absent, growLuks: .record(growRecord))
    }
    refused("existing or unreadable aurora/whole-disk receipt") {
      try MacOSRemoval.requireNoPreRemovalReceipts(
        removed: .absent, claimed: .record(validClaimed))
    }
    refused("existing or unreadable aurora/whole-disk receipt") {
      try MacOSRemoval.requireNoPreRemovalReceipts(
        removed: .unreadable("EIO"), claimed: .absent)
    }
    try MacOSRemoval.requireSafePublicationTarget(
      journal: complete, removed: .absent, claimed: .absent, growLuks: .absent)
    try MacOSRemoval.requireSafePublicationTarget(
      journal: complete, removed: .record(matchingRemoved), claimed: .absent, growLuks: .absent)
    refused("grow-luks.json already exists") {
      try MacOSRemoval.requireSafePublicationTarget(
        journal: complete, removed: .absent, claimed: .absent, growLuks: .record(growRecord))
    }
    refused("claimed.json already exists") {
      try MacOSRemoval.requireSafePublicationTarget(
        journal: complete, removed: .absent, claimed: .record(validClaimed))
    }
    refused("does not match the completed macOS removal journal") {
      try MacOSRemoval.requireSafePublicationTarget(
        journal: complete, removed: .record(mismatchedRemoved), claimed: .absent)
    }
    // WholeDiskLayout.parse must reject all-zero container/partition UUIDs (R4-01).
    precondition(MacOSRemoval.canonicalUUID("00000000-0000-0000-0000-000000000000") == nil)
    precondition(MacOSRemoval.canonicalUUID(macStore) == macStore)
    // Truncated 4-field removed.json missing mandatory store/container UUIDs or extents MUST refuse.
    refused("does not match the completed macOS removal journal") {
      try MacOSRemoval.verifyCompletedHandoffReceipt(
        journal: complete,
        removed: .record([
          "schema": 1, "phase": "removed", "removedPartitionUUID": macStore, "espUUID": esp,
        ]),
        claimed: .absent)
    }
    for key in [
      "removedPartitionUUID", "removedContainerUUID", "installationStoreUUID", "espUUID",
      "removedOffset", "removedSize", "freeOffset", "freeSize",
    ] {
      var badRemoved = matchingRemoved
      badRemoved[key] = (badRemoved[key] is String) ? boot : UInt64(4096)
      refused("does not match the completed macOS removal journal") {
        try MacOSRemoval.verifyCompletedHandoffReceipt(
          journal: complete, removed: .record(badRemoved), claimed: .absent)
      }
    }
    // Embedded NUL / trailing bytes in UUIDs MUST refuse in both removed and claimed receipts (R3-23).
    var nulRemoved = matchingRemoved
    nulRemoved["removedPartitionUUID"] = macStore + "\0hidden"
    refused("does not match the completed macOS removal journal") {
      try MacOSRemoval.verifyCompletedHandoffReceipt(
        journal: complete, removed: .record(nulRemoved), claimed: .absent)
    }
    refused("no matching aurora/whole-disk/removed.json or terminal claimed.json receipt") {
      try MacOSRemoval.verifyCompletedHandoffReceipt(
        journal: complete,
        removed: .absent,
        claimed: .record([
          "schema": 1,
          "phase": "claimed",
          "removedPartitionUUID": macStore + "\0hidden",
          "espUUID": esp,
        ]))
    }
    // Standalone intermediate claimed.json phases (without removed.json) MUST refuse.
    for intermediatePhase in ["root-shrunk", "moved-root", "moving-boot", "moving-root"] {
      refused("no matching aurora/whole-disk/removed.json or terminal claimed.json receipt") {
        try MacOSRemoval.verifyCompletedHandoffReceipt(
          journal: complete,
          removed: .absent,
          claimed: .record([
            "schema": 1,
            "phase": intermediatePhase,
            "removedPartitionUUID": macStore,
            "espUUID": esp,
          ]))
      }
    }
    // Standalone terminal claimed.json missing schema, boolean schema, or missing espUUID MUST refuse.
    for badClaimed: [String: Any] in [
      ["phase": "claimed", "removedPartitionUUID": macStore, "espUUID": esp],
      ["schema": true, "phase": "claimed", "removedPartitionUUID": macStore, "espUUID": esp],
      ["schema": 1, "phase": "claimed", "removedPartitionUUID": macStore],
      ["schema": 1, "phase": "claimed", "removedPartitionUUID": macStore, "espUUID": boot],
    ] {
      refused("no matching aurora/whole-disk/removed.json or terminal claimed.json receipt") {
        try MacOSRemoval.verifyCompletedHandoffReceipt(
          journal: complete, removed: .absent, claimed: .record(badClaimed))
      }
    }
    try checkRetainedRecovery(before, after, plan, roundTrip)
    for outcome in [notStarted, finish, done] {
      var writes = [String]()
      let preview = outcome.apply(
        dryRun: true, discardJournal: { writes.append("discard") },
        publishClaim: { writes.append("publish") })
      precondition(writes.isEmpty)
      if outcome == .finish { precondition(preview?.contains("Dry run") == true) }
      _ = outcome.apply(
        dryRun: false, discardJournal: { writes.append("discard") },
        publishClaim: { writes.append("publish") })
      switch outcome {
      case .notStarted: precondition(writes == ["discard"])
      case .finish: precondition(writes == ["publish"])
      case .complete: precondition(writes.isEmpty)
      }
    }
    refused("doesn’t match the disk") {
      _ = try MacOSRemoval.resume(journal: complete, installation: installation, now: before)
    }
    // An unrelated EFI claim flag in a journal must never schedule a migration.
    var stale = roundTrip
    stale["one_shot_initramfs"] = true
    stale["initramfsFallback"] = "stale"
    stale["unknown"] = true
    let clean = MacOSRemoval.linuxRecord(stale, bootMode: .dualBoot)
    precondition(
      clean["one_shot_initramfs"] == nil && clean["initramfsFallback"] == nil
        && clean["unknown"] == nil)
    let cleanSingle = MacOSRemoval.linuxRecord(stale, bootMode: .singleBoot)
    precondition(
      cleanSingle["boot_mode"] as? String == "single_boot"
        && cleanSingle["one_shot_initramfs"] as? Bool == true
        && cleanSingle["initramfsFallback"] == nil && cleanSingle["unknown"] == nil)

    // Single Boot must recompute eligibility and preserve only the original claim fields.
    var retry = roundTrip
    retry["boot_mode"] = "dual_boot"
    retry["one_shot_initramfs"] = false
    retry["initramfsFallback"] = "root-too-large"
    retry["unknown"] = true
    let retried = MacOSRemoval.linuxRecord(retry, bootMode: .singleBoot)
    var expected = record
    expected["phase"] = "removed"
    expected["boot_mode"] = "single_boot"
    expected["one_shot_initramfs"] = true
    let actualJSON = try JSONSerialization.data(withJSONObject: retried, options: .sortedKeys)
    let expectedJSON = try JSONSerialization.data(withJSONObject: expected, options: .sortedKeys)
    precondition(actualJSON == expectedJSON)

    for (change, problem) in [
      (["schema": true], "unreadable"),
      (["freeSize": 123.75], "incomplete"),
      (["freeOffset": false], "incomplete"),
      (["removedSize": 0], "incomplete"),
      (["removedOffset": UInt64.max], "incomplete"),
      (["freeSize": UInt64.max], "incomplete"),
      (["freeOffset": free.offset - 4096, "freeSize": free.size + 4096], "doesn’t match"),
      (["freeSize": free.size + 4096], "doesn’t match"),
      (["removedSize": free.size + 4096], "doesn’t match"),
    ] as [([String: Any], String)] {
      refused(problem) {
        _ = try MacOSRemoval.resume(
          journal: roundTrip.merging(change) { $1 }, installation: installation, now: after)
      }
    }
    var shrunken = roundTrip
    shrunken["removedSize"] = plan.partition.size - 4096
    refused("doesn’t match") {
      _ = try MacOSRemoval.resume(journal: shrunken, installation: installation, now: before)
    }
    let linux = MacOSRemoval.linuxRecord(roundTrip, bootMode: .dualBoot)
    precondition(
      linux["phase"] as? String == "removed" && linux["kept"] == nil && linux["disk"] == nil)
    precondition(linux["boot_mode"] as? String == "dual_boot" && linux["one_shot_initramfs"] == nil)
    precondition(MacOSRemoval.initramfsRootFits(journal))
    let single = MacOSRemoval.linuxRecord(roundTrip, bootMode: .singleBoot)
    precondition(
      single["boot_mode"] as? String == "single_boot"
        && single["one_shot_initramfs"] as? Bool == true)
    var largeRoot = roundTrip
    largeRoot["kept"] = (roundTrip["kept"] as! [[String: Any]]).map { part in
      var part = part
      if part["uuid"] as? String == root {
        part["size"] = UInt64(43_972_388 * 4096)
      }
      return part
    }
    let largeSingle = MacOSRemoval.linuxRecord(largeRoot, bootMode: .singleBoot)
    precondition(
      largeSingle["boot_mode"] as? String == "single_boot"
        && largeSingle["one_shot_initramfs"] == nil
        && largeSingle["initramfsFallback"] as? String == "root-too-large")
    var extraPart = roundTrip
    var extraKept = roundTrip["kept"] as! [[String: Any]]
    extraKept.append([
      "uuid": "77777777-7777-4777-8777-777777777777", "type": "Linux Filesystem",
      "offset": UInt64(60_000_000_000), "size": UInt64(1024 * 1024),
    ])
    extraPart["kept"] = extraKept
    precondition(!MacOSRemoval.initramfsRootFits(extraPart))
    let extraSingle = MacOSRemoval.linuxRecord(extraPart, bootMode: .singleBoot)
    precondition(
      extraSingle["one_shot_initramfs"] == nil
        && extraSingle["initramfsFallback"] as? String == "layout-not-supported")

    var gapped = roundTrip
    var gappedKept = roundTrip["kept"] as! [[String: Any]]
    let bootIndex = gappedKept.firstIndex { $0["uuid"] as? String == boot }!
    let bootSize = gappedKept[bootIndex]["size"] as! UInt64
    gappedKept[bootIndex]["size"] = bootSize - UInt64(2 * 1024 * 1024)
    gapped["kept"] = gappedKept
    precondition(!MacOSRemoval.initramfsRootFits(gapped))

    var reordered = roundTrip
    var reorderedKept = roundTrip["kept"] as! [[String: Any]]
    let espIndex = reorderedKept.firstIndex { $0["uuid"] as? String == esp }!
    reorderedKept[espIndex]["type"] = "Linux Filesystem"
    reordered["kept"] = reorderedKept
    precondition(!MacOSRemoval.initramfsRootFits(reordered))

    let mib = UInt64(1024 * 1024)
    func keptPart(_ uuid: String, _ type: String, _ offset: UInt64, _ size: UInt64)
      -> [String: Any]
    {
      ["uuid": uuid, "type": type, "offset": offset, "size": size]
    }
    let tooLittleRootSpace: [String: Any] = [
      "installationStoreUUID": stubStore,
      "espUUID": esp,
      "freeOffset": 17 * mib,
      "freeSize": 63 * mib,
      "kept": [
        keptPart(isc, "Apple_APFS_ISC", 1 * mib, 16 * mib),
        keptPart(stubStore, "Apple_APFS", 80 * mib, 16 * mib),
        keptPart(esp, "EFI", 96 * mib, 8 * mib),
        keptPart(boot, "Linux Filesystem", 104 * mib, 16 * mib),
        keptPart(root, "Linux Filesystem", 120 * mib, 16 * mib),
        keptPart(recovery, "Apple_APFS_Recovery", 144 * mib, 16 * mib),
      ],
    ]
    precondition(!MacOSRemoval.initramfsRootFits(tooLittleRootSpace))
    let smallSingle = MacOSRemoval.linuxRecord(tooLittleRootSpace, bootMode: .singleBoot)
    precondition(
      smallSingle["one_shot_initramfs"] == nil
        && smallSingle["initramfsFallback"] as? String == "layout-not-supported")
    for (change, why) in [
      (["phase": "deletin"], "unreadable"), (["espUUID": boot], "another installation"),
      (["installationStoreUUID": root], "another startup container"),
      (["disk": "disk4"], "incomplete"),
    ] as [([String: Any], String)] {
      refused(why) {
        _ = try MacOSRemoval.resume(
          journal: roundTrip.merging(change) { $1 }, installation: installation, now: after)
      }
    }
    for key in [
      "removedPartitionUUID", "removedContainerUUID", "kept", "removedOffset", "removedSize",
      "freeOffset", "freeSize",
    ] {
      var missing = roundTrip
      missing.removeValue(forKey: key)
      refused("incomplete") {
        _ = try MacOSRemoval.resume(journal: missing, installation: installation, now: after)
      }
    }
    var noType = roundTrip
    noType["kept"] = (roundTrip["kept"] as! [[String: Any]]).map { k in
      k.filter { $0.key != "type" }
    }
    refused("incomplete") {
      _ = try MacOSRemoval.resume(journal: noType, installation: installation, now: after)
    }
    refused("doesn’t match the disk") {
      _ = try MacOSRemoval.resume(journal: roundTrip, installation: installation, now: moved)
    }
    // Partition gone but its container still listed, or the reverse: refused.
    let half = WholeDiskLayout(
      disk: "disk0", diskSize: after.diskSize, partitions: after.partitions,
      containers: before.containers)
    refused("half there") {
      _ = try MacOSRemoval.resume(journal: roundTrip, installation: installation, now: half)
    }

    #if AURORA_EXPERIMENTAL_WHOLE_DISK
      precondition(MacOSRemoval.isEnabled)
      try MacOSRemoval.requireEnabled()
    #else
      precondition(!MacOSRemoval.isEnabled)
      refused("temporarily disabled: see issue #423") { try MacOSRemoval.requireEnabled() }
      refused("temporarily disabled: see issue #423") {
        try MacOSRemoval.requireEnabled(MacOSRemovalOptions(acceptMissingRecoveryKey: true))
      }
      refused("temporarily disabled: see issue #423") {
        try MacOSRemoval.requireEnabled(
          MacOSRemovalOptions(acceptUnverifiedActivationLock: true))
      }
    #endif
    precondition(MacOSRemoval.disabledMessage.contains("temporarily disabled: see issue #423"))
    try MacOSRemoval.requireEnabled(MacOSRemovalOptions(acceptRecoveryLockoutRisk: true))

    // Explicit opt-in can waive only the missing FileVault recovery key check
    // while keeping every other readiness and ownership safety gate enforced.
    let prkPresent = try MacOSRemoval.requireRecoveryReady(
      readyStub, owner: "aurora-owner", generatedUID: ownerGUID, usersPlist: ownerAndPRKUsers,
      acceptMissingRecoveryKey: true)
    precondition(!prkPresent.waivedMissingRecoveryKey)
    let waived = try MacOSRemoval.requireRecoveryReady(
      readyStub, owner: "aurora-owner", generatedUID: ownerGUID, usersPlist: ownerOnlyUsers,
      acceptMissingRecoveryKey: true)
    precondition(waived.waivedMissingRecoveryKey)
    refused("still marked as installing") {
      _ = try MacOSRemoval.requireRecoveryReady(
        WholeDiskRecoveryReadiness(
          hasInstallMarker: true, hasSystemVersion: true, hasDisabledSystemVersion: false,
          missingPrebootFiles: []),
        owner: "aurora-owner", generatedUID: ownerGUID, usersPlist: ownerOnlyUsers,
        acceptMissingRecoveryKey: true)
    }
    refused("Preboot recovery metadata is incomplete") {
      _ = try MacOSRemoval.requireRecoveryReady(
        WholeDiskRecoveryReadiness(
          hasInstallMarker: false, hasSystemVersion: true, hasDisabledSystemVersion: false,
          missingPrebootFiles: ["secureaccesstoken.plist"]),
        owner: "aurora-owner", generatedUID: ownerGUID, usersPlist: ownerOnlyUsers,
        acceptMissingRecoveryKey: true)
    }
    refused("not listed as an APFS volume owner") {
      _ = try MacOSRemoval.requireRecoveryReady(
        readyStub, owner: "aurora-owner", generatedUID: ownerGUID,
        usersPlist: [
          "Users": [
            [
              "APFSCryptoUserUUID": ownerGUID, "APFSCryptoUserType": "LocalOpenDirectory",
              "VolumeOwner": false,
            ]
          ]
        ],
        acceptMissingRecoveryKey: true)
    }
    refused("incomplete or ambiguous") {
      _ = try MacOSRemoval.requireRecoveryReady(
        readyStub, owner: "aurora-owner", generatedUID: ownerGUID, usersPlist: ["Users": []],
        acceptMissingRecoveryKey: true)
    }

    precondition(MacOSRemoval.missingRecoveryKeyWarning.contains("#423"))
    precondition(MacOSRemoval.missingRecoveryKeyWarning.contains("PAIRED 1TR LOCKOUT RISK"))
    precondition(MacOSRemoval.missingRecoveryKeyWarning.contains("Erase Mac"))
    precondition(MacOSRemoval.missingRecoveryKeyWarning.contains("System Recovery"))
    precondition(MacOSRemoval.missingRecoveryKeyWarning.contains("DFU"))
    precondition(MacOSRemoval.experimentalWarning.contains("#423"))

    let parsedDefault = try MacOSRemoval.parseCLIArguments([])
    precondition(!parsedDefault.dryRun && parsedDefault.options == MacOSRemovalOptions())
    let parsedAll = try MacOSRemoval.parseCLIArguments([
      "--dry-run", "--accept-recovery-lockout-risk", "--accept-missing-recovery-key",
      "--accept-unverified-activation-lock",
    ])
    precondition(
      parsedAll.dryRun
        && parsedAll.options
          == MacOSRemovalOptions(
            acceptRecoveryLockoutRisk: true, acceptMissingRecoveryKey: true,
            acceptUnverifiedActivationLock: true)
    )
    for badArgs in [
      ["--unknown"],
      ["--dry-run", "--dry-run"],
      ["--accept-recovery-lockout-risk", "--accept-recovery-lockout-risk"],
      ["--accept-missing-recovery-key", "--accept-missing-recovery-key"],
      ["--accept-unverified-activation-lock", "--accept-unverified-activation-lock"],
      ["extra"],
    ] {
      refused("Usage: aura remove-macos") { _ = try MacOSRemoval.parseCLIArguments(badArgs) }
    }
    precondition(MacOSRemoval.phrase == "remove macos and all its data")
    precondition(MacOSRemoval.confirms("remove macos and all its data"))
    precondition(MacOSRemoval.confirms("  remove macos and all its data "))
    for wrong in [
      "", "Remove macOS and all its data", "remove macos", "remove macos and all its data.",
    ] {
      precondition(!MacOSRemoval.confirms(wrong), wrong)
    }
    // Owner step: only a finalized account lets removal go ahead; none at all
    // offers account creation, and a started one offers its resumption form.
    precondition(
      MacOSRemoval.finishAccountCommand(volumeName: "Aurora Test")
        == "'/Volumes/Aurora Test/aura' finish-recovery-account")
    precondition(
      MacOSRemoval.finishAccountCommand(volumeName: " owner's ")
        == "'/Volumes/ owner'\\''s /aura' finish-recovery-account")
    precondition(MacOSRemoval.ownerGate(phase: "finalized", volumeName: "Aurora") == nil)
    precondition(MacOSRemoval.ownerGate(phase: nil, volumeName: "Aurora")?.canCreate == true)
    for phase in ["creating", "allocating"] {
      let gate = MacOSRemoval.ownerGate(phase: phase, volumeName: "Aurora")
      precondition(gate?.canCreate == false && gate?.canResume == true)
      precondition(gate?.message.contains("wasn’t finished") == true)
      precondition(gate?.message.contains("finish-recovery-account") == true)
    }
    for phase in ["prepared", "awaiting-ownership"] {
      let gate = MacOSRemoval.ownerGate(phase: phase, volumeName: "Aurora")
      precondition(gate?.canCreate == false && gate?.canResume == true)
      precondition(gate?.message.contains("Startup Disk") == true)
      precondition(
        gate?.message.contains("'/Volumes/Aurora/aura' finish-recovery-account") == true)
    }
    let unknownGate = MacOSRemoval.ownerGate(phase: "unknown", volumeName: "Aurora")
    precondition(unknownGate?.canCreate == false && unknownGate?.canResume == false)
    precondition(unknownGate?.message.contains("unknown state") == true)
    precondition(
      MacOSRemoval.ownerGate(phase: nil, volumeName: "Aurora")?.message.contains(
        "macOS was not removed") == true)
    precondition(MacOSRemoval.consequences(owner: "user").contains("need user's password"))
    print(
      "PASS macOS removal: plan keeps iSC/stub/ESP/Linux/System Recovery; freed extent; dry-run text; claim record; unchanged/changed review; post-delete verification; phrase; owner step; recovery readiness (promoted, Preboot plists, VolumeOwner, FileVault recovery key); Aurora stub with Update volume kept; extra volume, dual macOS, duplicate role refusals; Find My + Activation Lock; resume (not started, finish, complete, identity/incomplete/mismatch/half refusals); no-macOS, two-macOS, slot kept, unlisted container, overlap, bad first/last, foreign identity, missing field refusals"
    )
  }
}
