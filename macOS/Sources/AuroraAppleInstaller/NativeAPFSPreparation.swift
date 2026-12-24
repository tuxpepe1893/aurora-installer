#if os(macOS)
  import AuroraFirmware
  import CoreFoundation
  import Darwin
  import Foundation

  enum NativeAPFSError: Error, Equatable {
    case invalidPlan, changedLayout, changedTarget, ambiguousMutation, invalidLabel
  }

  /// Parses `diskutil apfs resizeContainer` standard output lines into short,
  /// plain-language status updates and drops consecutive duplicates.
  public struct APFSResizeProgressParser: Sendable {
    private enum Phase: Int, Comparable, Sendable {
      case idle
      case verifying
      case shrinking
      case updatingPartitionMap
      case finished

      static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
      }
    }

    private var phase: Phase = .idle
    private var lastStatus: String?
    private var highestShrinkPercent: Int?

    public init() {}

    /// Consumes one output line (or a `\r`-delimited progress rewrite) and
    /// returns the new human-readable status string when it changes.
    public mutating func parse(_ line: String) -> String? {
      var latest: String?
      for segment in line.split(whereSeparator: { $0 == "\r" || $0 == "\n" }) {
        let trimmed = segment.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let status = parseLine(trimmed) else { continue }
        if status != lastStatus {
          lastStatus = status
          latest = status
        }
      }
      return latest
    }

    private mutating func parseLine(_ line: String) -> String? {
      guard phase != .finished else { return nil }

      if let percent = Self.progressBarPercent(line) {
        switch phase {
        case .verifying:
          return percent > 0
            ? "Checking macOS container (\(percent)%)…" : "Checking macOS container…"
        case .updatingPartitionMap, .finished:
          return nil
        case .idle, .shrinking:
          phase = .shrinking
          if let highest = highestShrinkPercent, percent < highest {
            return nil
          }
          if percent > 0 {
            highestShrinkPercent = percent
            return "Shrinking macOS container (\(percent)%)…"
          }
          return highestShrinkPercent == nil ? "Shrinking macOS container…" : nil
        }
      }

      if line.hasPrefix("Started APFS operation") {
        guard phase == .idle else { return nil }
        return "Preparing to resize macOS container…"
      }
      if line.hasPrefix("Aligning shrink delta") || line.hasPrefix("Determined the minimum size") {
        guard phase == .idle else { return nil }
        return "Aligning container size…"
      }
      if line.hasPrefix("Verifying the startup volume")
        || line.hasPrefix("Verifying storage system")
        || line.hasPrefix("Verifying allocated space")
        || line.hasPrefix("Performing fsck_apfs")
        || line.hasPrefix("Checking the ")
        || line.hasPrefix("Checking volume")
      {
        guard phase <= .verifying else { return nil }
        phase = .verifying
        return "Checking macOS container…"
      }
      if line.hasPrefix("Shrinking APFS Physical Store")
        || line.hasPrefix("Shrinking APFS data structures")
        || line.hasPrefix("Shrinking APFS Container")
      {
        guard phase <= .shrinking else { return nil }
        phase = .shrinking
        return highestShrinkPercent == nil ? "Shrinking macOS container…" : nil
      }
      if line.hasPrefix("Modifying partition map") {
        guard phase <= .updatingPartitionMap else { return nil }
        phase = .updatingPartitionMap
        return "Updating partition map…"
      }
      if line.hasPrefix("Finished APFS operation") {
        phase = .finished
        return "Finished resizing macOS container"
      }
      return nil
    }

    private static func progressBarPercent(_ line: String) -> Int? {
      guard line.hasPrefix("["), line.hasSuffix("]"), line.contains("%") else { return nil }
      var highest: Int?
      var index = line.index(after: line.startIndex)
      let last = line.index(before: line.endIndex)
      while index < last {
        guard line[index] == "%" else {
          index = line.index(after: index)
          continue
        }
        var start = index
        while start > line.startIndex {
          let prev = line.index(before: start)
          guard line[prev].isASCII, line[prev].isNumber else { break }
          start = prev
        }
        guard start < index,
          hasValidPercentPrefix(before: start, in: line),
          hasValidPercentSuffix(after: index, in: line),
          let value = Int(line[start..<index]),
          (0...100).contains(value)
        else { return nil }
        highest = max(highest ?? 0, value)
        index = line.index(after: index)
      }
      return highest
    }

    private static func hasValidPercentPrefix(before start: String.Index, in line: String) -> Bool {
      guard start > line.startIndex else { return false }
      let prev = line.index(before: start)
      let prevChar = line[prev]
      if prevChar == "[" || prevChar == " " || prevChar == "\t" {
        return true
      }
      guard prevChar == ".", prev > line.startIndex, line[line.index(before: prev)] == "." else {
        return false
      }
      var dotStart = prev
      while dotStart > line.startIndex, line[line.index(before: dotStart)] == "." {
        dotStart = line.index(before: dotStart)
      }
      guard dotStart > line.startIndex else { return false }
      let beforeDots = line[line.index(before: dotStart)]
      return beforeDots == "%" || beforeDots == " " || beforeDots == "\t" || beforeDots == "["
    }

    private static func hasValidPercentSuffix(after percentIndex: String.Index, in line: String)
      -> Bool
    {
      let next = line.index(after: percentIndex)
      guard next < line.endIndex else { return false }
      let nextChar = line[next]
      if nextChar == "]" || nextChar == " " || nextChar == "\t" {
        return true
      }
      if nextChar == "." {
        let afterDot = line.index(after: next)
        return afterDot == line.endIndex || !line[afterDot].isNumber
      }
      return false
    }
  }

  private final class LockedAPFSResizeProgressParser: @unchecked Sendable {
    private let lock = NSLock()
    private var parser = APFSResizeProgressParser()

    func parse(_ line: String) -> String? {
      lock.withLock { parser.parse(line) }
    }
  }

  /// Right before the resize, macOS can no longer give up the size the person
  /// approved. The layout is the approved one; macOS's own minimum grew.
  public struct ApprovedSpaceShortfall: Error, Equatable, Sendable {
    public let approvedBytes: UInt64
    /// What macOS can give up now.
    public let availableBytes: UInt64
    /// How far APFS's preferred minimum is above macOS's used space and the
    /// installer's reserve; see `NativeDiskInventory.preferredMinimumExcess`.
    public let snapshotHeldBytes: UInt64

    /// Above this, snapshots are named as the likely cause.
    public static let snapshotThresholdBytes: UInt64 = 16_000_000_000

    public init(approvedBytes: UInt64, availableBytes: UInt64, snapshotHeldBytes: UInt64) {
      self.approvedBytes = approvedBytes
      self.availableBytes = availableBytes
      self.snapshotHeldBytes = snapshotHeldBytes
    }

    static let summaryPrefix = "macOS can now give up "
    static let snapshotSentence =
      " APFS snapshots, such as local Time Machine snapshots, hold about "

    /// At most two printable-ASCII sentences, under the notice limit. What
    /// macOS can give up rounds down and the approved size up, so the figures
    /// never read as if the plan still fit.
    public var summary: String {
      var text =
        "\(Self.summaryPrefix)\(Self.gigabytes(availableBytes, roundingUp: false)), less than "
        + "the \(Self.gigabytes(approvedBytes, roundingUp: true)) you approved."
      if snapshotHeldBytes > Self.snapshotThresholdBytes {
        text +=
          "\(Self.snapshotSentence)\(Self.gigabytes(snapshotHeldBytes, roundingUp: false)) "
          + "of what macOS keeps."
      }
      return text
    }

    /// Whether a notice summary has the shape `summary` produces.
    public static func isSummary(_ text: String) -> Bool {
      text.hasPrefix(summaryPrefix) && text.contains(" you approved.")
    }

    /// Whether such a summary names snapshots as the cause.
    public static func namesSnapshots(_ text: String) -> Bool {
      isSummary(text) && text.contains(snapshotSentence)
    }

    private static func gigabytes(_ bytes: UInt64, roundingUp: Bool) -> String {
      let unit: UInt64 = 100_000_000
      let tenths = bytes / unit + (roundingUp && bytes % unit != 0 ? 1 : 0)
      return "\(tenths / 10).\(tenths % 10) GB"
    }
  }

  /// macOS refused to resize the APFS container because APFS verification or
  /// repair failed (`diskutil` error `-69716`).
  public struct APFSResizeVerificationFailure: Error, Equatable, Sendable {
    /// True only when a post-failure partition/container snapshot matched the
    /// pre-resize layout. Kept separate from the journal-backed `diskUnchanged`
    /// bit because `apfs_preparation_started` has already been recorded.
    public let layoutUnchanged: Bool

    public init(layoutUnchanged: Bool) {
      self.layoutUnchanged = layoutUnchanged
    }

    public var summary: String {
      if layoutUnchanged {
        return
          "macOS APFS verification failed before resizing the disk (error -69716). "
          + "The partition layout still matches the pre-resize snapshot."
      }
      return "macOS APFS verification failed before resizing the disk (error -69716)."
    }

    static func matches(_ failure: RemovalFailure) -> Bool {
      failure.message.contains("-69716")
        || failure.message.localizedCaseInsensitiveContains(
          "storage system verify or repair failed")
    }
  }

  /// macOS failed while resizing APFS container structures (`diskutil` error
  /// `-69606`).
  public struct APFSResizeContainerFailure: Error, Equatable, Sendable {
    /// True only when a post-failure partition/container snapshot matched the
    /// pre-resize layout. Kept separate from the journal-backed `diskUnchanged`
    /// bit because `apfs_preparation_started` has already been recorded and
    /// APFS may have touched internal container structures before failing.
    public let layoutUnchanged: Bool

    public init(layoutUnchanged: Bool) {
      self.layoutUnchanged = layoutUnchanged
    }

    public var summary: String {
      if layoutUnchanged {
        return
          "macOS failed while resizing APFS container structures (error -69606). "
          + "Partition sizes match the pre-resize layout, but internal APFS structures could "
          + "not be confirmed unchanged."
      }
      return "macOS failed while resizing APFS container structures (error -69606)."
    }

    static func matches(_ failure: RemovalFailure) -> Bool {
      failure.message.range(of: #"(?<!\d)-69606(?!\d)"#, options: .regularExpression) != nil
        || failure.message.localizedCaseInsensitiveContains(
          "resizing apfs container structures")
    }
  }

  struct NativeAPFSFacts: Sendable {
    let deviceIdentifier: String
    let hardware: NativeInspectionHardware
    let disk: NativeCollectedDisk
  }

  struct NativeAPFSPlatform: Sendable {
    var collect: @Sendable () throws -> NativeAPFSFacts
    var snapshot: @Sendable () throws -> RemovalSnapshot
    var verifyPartition: @Sendable (RemovalPartition, String) throws -> Void
    /// The layout, when given, is one the caller read in the same pass and
    /// reads again before it changes the disk; see `NativeSourceOwnerAdmission`.
    var verifySourceOwner:
      @Sendable (
        ImportedEngineHandoffPackage, MachineOwnerAuthorization, NativeSourceBootstrap,
        RemovalSnapshot?
      ) throws -> Void
    var command: @Sendable ([String]) throws -> Void
    var containerReference: @Sendable (RemovalPartition, RemovalContainer) throws -> String
    var streamingCommand:
      (@Sendable ([String], @escaping @Sendable (String) -> Void) throws -> Void)? = nil

    static var live: Self {
      let disks = NativeDiskCollector().disks
      return Self(
        collect: {
          let host = try AppleSiliconHostInspector().inspect()
          return NativeAPFSFacts(
            deviceIdentifier: host.identity.deviceIdentifier,
            hardware: try NativeInspectionHardware.live(),
            disk: try NativeDiskCollector().collect(host: host))
        }, snapshot: { try disks.snapshot(maximumPartitions: 4096) },
        verifyPartition: { part, disk in
          guard
            let info = try PropertyListSerialization.propertyList(
              from: disks.commands(["info", "-plist", part.identifier]), format: nil)
              as? [String: Any],
            info["DeviceIdentifier"] as? String == part.identifier,
            (info["DiskUUID"] as? String).flatMap(UUID.init(uuidString:))?.uuidString == part.uuid,
            info["ParentWholeDisk"] as? String == disk, info["Content"] as? String == part.type,
            try number(info, "PartitionMapPartitionOffset") == part.offset,
            try number(info, "Size") == part.size
          else { throw NativeAPFSError.changedLayout }
        },
        verifySourceOwner: { package, authorization, expected, layout in
          guard
            try NativeSourceOwnerAdmission().check(
              package: package, authorization: authorization, layout: layout) == expected
          else {
            throw NativeHandoffValidationError.invalidOwner
          }
        },
        command: { arguments in
          _ = try MacRemovalDiskOperator.systemRun("/usr/sbin/diskutil", arguments)
        },
        containerReference: { part, container in
          guard
            let listing = try PropertyListSerialization.propertyList(
              from: disks.commands(["apfs", "list", "-plist"]), format: nil) as? [String: Any],
            let containers = listing["Containers"] as? [[String: Any]]
          else { throw NativeStubVolumeError.changedContainer }
          let matching = containers.filter {
            ($0["APFSContainerUUID"] as? String).flatMap(UUID.init(uuidString:))?.uuidString
              == container.uuid
          }
          guard matching.count == 1, let value = matching.first,
            let stores = value["PhysicalStores"] as? [[String: Any]], stores.count == 1,
            stores[0]["DeviceIdentifier"] as? String == part.identifier,
            let reference = value["ContainerReference"] as? String,
            reference.range(of: #"^disk[0-9]+$"#, options: .regularExpression) != nil
          else { throw NativeStubVolumeError.changedContainer }
          return reference
        },
        streamingCommand: { arguments, onLine in
          _ = try MacRemovalDiskOperator.systemRun(
            "/usr/sbin/diskutil", arguments, onOutputLine: onLine)
        })
    }

    private static func number(_ object: [String: Any], _ key: String) throws -> UInt64 {
      guard let number = object[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
        ["Q", "q", "I", "i", "L", "l", "S", "s", "C", "c"].contains(
          String(cString: number.objCType)),
        !number.stringValue.hasPrefix("-")
      else { throw NativeAPFSError.changedLayout }
      return number.uint64Value
    }
  }

  protocol NativeAPFSExecuting: Sendable {
    func prepareTarget(
      journal: URL, authorization: MachineOwnerAuthorization, sourceBootstrap: NativeSourceBootstrap
    ) throws

    func prepareTarget(
      journal: URL, authorization: MachineOwnerAuthorization,
      sourceBootstrap: NativeSourceBootstrap, onProgress: (@Sendable (String) -> Void)?
    ) throws

    func prepareTarget(
      journal: URL, authorization: MachineOwnerAuthorization,
      sourceBootstrap: NativeSourceBootstrap, onProgress: (@Sendable (String) -> Void)?,
      onResizeComplete: (@Sendable () -> Void)?
    ) throws
  }

  extension NativeAPFSExecuting {
    func prepareTarget(
      journal: URL, authorization: MachineOwnerAuthorization,
      sourceBootstrap: NativeSourceBootstrap, onProgress _: (@Sendable (String) -> Void)?
    ) throws {
      try prepareTarget(
        journal: journal, authorization: authorization, sourceBootstrap: sourceBootstrap)
    }

    func prepareTarget(
      journal: URL, authorization: MachineOwnerAuthorization,
      sourceBootstrap: NativeSourceBootstrap, onProgress: (@Sendable (String) -> Void)?,
      onResizeComplete _: (@Sendable () -> Void)?
    ) throws {
      try prepareTarget(
        journal: journal, authorization: authorization, sourceBootstrap: sourceBootstrap,
        onProgress: onProgress)
    }
  }

  protocol NativeAPFSPreparing: Sendable {
    func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
      any NativeAPFSExecuting
    )?
    func retireCompletedJournalIfRemoved(_ package: ImportedEngineHandoffPackage, journal: URL)
      -> Bool
  }

  extension NativeAPFSPreparing {
    func retireCompletedJournalIfRemoved(_ package: ImportedEngineHandoffPackage, journal: URL)
      -> Bool
    {
      false
    }
  }

  struct NativeAPFSPreparer: NativeAPFSPreparing {
    let owner: uid_t
    let platform: NativeAPFSPlatform
    let firmwareFacts: @Sendable () throws -> NativeFirmwareSelection.Facts
    let admitRestore: @Sendable (URL) async throws -> Void

    init(
      owner: uid_t = 0, platform: NativeAPFSPlatform = .live,
      firmwareFacts: @escaping @Sendable () throws -> NativeFirmwareSelection.Facts = {
        try NativeFirmwareSelection.Facts.live()
      },
      admitRestore: @escaping @Sendable (URL) async throws -> Void = { url in
        _ = try await IPSWArchive.open(FullInstallerArchive.stubSource(url))
      }
    ) {
      self.owner = owner
      self.platform = platform
      self.firmwareFacts = firmwareFacts
      self.admitRestore = admitRestore
    }

    func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
      any NativeAPFSExecuting
    )? {
      // Replacement and repair retain their existing execution contracts until
      // their separate native ports; never reinterpret either as fresh space.
      guard package.installationIntent == .fresh else { return nil }
      try Task.checkCancellation()
      let execution = try buildExecution(package)
      // Preserve the early archive-opening gate that preceded APFS work in the
      // backend. This is a bounded ZIP index read, never a whole restore fetch.
      try await admitRestore(execution.firmware.sourceURL)
      try Task.checkCancellation()
      return execution
    }

    func retireCompletedJournalIfRemoved(_ package: ImportedEngineHandoffPackage, journal: URL)
      -> Bool
    {
      guard package.installationIntent == .fresh else { return false }
      do {
        let file = try NativeInstallJournalFile(url: journal, package: package, owner: owner)
        return try file.transaction {
          let saved = try file.readJournal()
          guard !saved.isEmpty, saved.split(separator: 10).count > 3,
            let validated = try? AppleInstallerTrustCore().validateEngineTranscript(saved),
            validated.completion == .awaitingRecovery
          else { return false }
          let execution = try buildExecution(package)
          return try execution.retireCompletedJournalIfRemoved(
            file: file, transcript: saved, validated: validated) != nil
        }
      } catch {
        return false
      }
    }

    private func buildExecution(_ package: ImportedEngineHandoffPackage) throws
      -> NativeAPFSExecution
    {
      let plan = try EngineHandoffPackageImporter().executionPlan(package, owner: owner)
      let tree = try NativeHandoffFileTree(package.packageURL, protected: true, owner: owner)
      let bytes = try tree.read(package.metadataURL.lastPathComponent, maximum: 65536)
      guard SHA256Digest(hashing: bytes).rawValue == plan.metadataDigest else {
        throw NativeAPFSError.invalidPlan
      }
      let metadata = try NativeInstallationMetadata(data: bytes)
      let selection = try NativeFirmwareSelection.choose(
        deviceIdentifier: package.deviceIdentifier,
        facts: firmwareFacts(), metadata: metadata, policy: NativeInspectionPolicy.sealed(),
        stubOverride: package.stubOverride)
      return NativeAPFSExecution(
        package: package, owner: owner, approved: plan,
        metadata: metadata, firmware: selection, platform: platform)
    }
  }

  struct NativeAPFSTargetEvidence: Codable, Equatable, Sendable {
    let planDigest: String
    let partitionIdentifier: String
    let offsetBytes: UInt64
    let sizeBytes: UInt64
    let uuid: String
    enum CodingKeys: String, CodingKey {
      case planDigest = "plan_digest"
      case partitionIdentifier = "partition_identifier"
      case offsetBytes = "offset_bytes"
      case sizeBytes = "size_bytes"
      case uuid
    }
    var bytes: Data {
      get throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
      }
    }
    init(plan: String, partition: RemovalPartition) {
      planDigest = plan
      partitionIdentifier = partition.identifier
      offsetBytes = partition.offset
      sizeBytes = partition.size
      uuid = partition.uuid
    }
    static func read(_ bytes: Data) throws -> Self {
      let result = try JSONDecoder().decode(Self.self, from: bytes)
      guard try result.bytes == bytes else { throw NativeAPFSError.changedTarget }
      return result
    }
  }

  /// Only this object can cross from complete native preflight into APFS work.
  /// Its caller first admits the authenticated backend continuation capability.
  struct NativeAPFSExecution: NativeAPFSExecuting {
    let package: ImportedEngineHandoffPackage
    let owner: uid_t
    let approved: ValidatedEnginePlan
    let metadata: NativeInstallationMetadata
    let firmware: NativeFirmwareSelection
    let platform: NativeAPFSPlatform

    func prepareTarget(
      journal: URL, authorization: MachineOwnerAuthorization, sourceBootstrap: NativeSourceBootstrap
    ) throws {
      try prepareTarget(
        journal: journal, authorization: authorization, sourceBootstrap: sourceBootstrap,
        onProgress: nil, onResizeComplete: nil)
    }

    func prepareTarget(
      journal: URL, authorization: MachineOwnerAuthorization,
      sourceBootstrap: NativeSourceBootstrap,
      onProgress: (@Sendable (String) -> Void)?
    ) throws {
      try prepareTarget(
        journal: journal, authorization: authorization, sourceBootstrap: sourceBootstrap,
        onProgress: onProgress, onResizeComplete: nil)
    }

    func prepareTarget(
      journal: URL, authorization: MachineOwnerAuthorization,
      sourceBootstrap: NativeSourceBootstrap,
      onProgress: (@Sendable (String) -> Void)?,
      onResizeComplete: (@Sendable () -> Void)?
    ) throws {
      let file = try NativeInstallJournalFile(url: journal, package: package, owner: owner)
      try file.transaction {
        var saved = try file.readJournal()
        var prefetched: (NativeAPFSFacts, Data)?
        if let validated = try? AppleInstallerTrustCore().validateEngineTranscript(saved),
          validated.plan == approved, saved.split(separator: 10).count > 3
        {
          if let fresh = try retireCompletedJournalIfRemoved(
            file: file, transcript: saved, validated: validated)
          {
            prefetched = fresh
            saved = try file.readJournal()
          } else {
            try requireSourceOwner(
              file: file, authorization: authorization, bootstrap: sourceBootstrap, existing: true,
              layout: nil)
            try resume(file: file, transcript: saved)
            return
          }
        }
        let facts: NativeAPFSFacts
        let currentPlan: Data
        if let (collected, plan) = prefetched {
          facts = collected
          currentPlan = plan
        } else {
          facts = try InstallerPerformance.measure("apfs_collect") { try platform.collect() }
          currentPlan = try InstallerPerformance.measure("apfs_fresh_plan") {
            try freshPlan(facts)
          }
        }
        let transcript: Data
        if let validated = try? AppleInstallerTrustCore().validateEngineTranscript(saved),
          validated.plan == approved, saved.split(separator: 10).count == 3
        {
          // Fresh bounds must still admit the allocation, but bounds are not
          // part of the layout/plan digest. Preserve the original header when
          // ordinary source-volume usage changes the minimum between attempts.
          transcript = saved
        } else {
          transcript = currentPlan
          try file.initialize(transcript)
        }
        // A changed or partially written disk intent cannot match this header.
        let before = facts.disk.snapshot
        let requestedLabel =
          try package.developerStubName
          ?? DistributionRegistry.startupVolumeName(forPayloadName: metadata.target().name)
        guard (1...80).contains(requestedLabel.unicodeScalars.count),
          !requestedLabel.utf8.contains(UInt8(ascii: "/")),
          !requestedLabel.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
        else { throw NativeAPFSError.invalidLabel }
        let existingNames = Set(before.containers.flatMap { $0.volumes.map(\.name) })
        let label = Self.uniqueStubLabel(base: requestedLabel, existingNames: existingNames)
        var source: RemovalPartition?
        if approved.candidateKind == "resize" {
          let end = try NativeInspectionMath.add(approved.offsetBytes, approved.lengthBytes)
          let matching = before.partitions.filter { $0.identifier == approved.sourceIdentifier }
          guard matching.count == 1, let part = matching.first, part.type == "Apple_APFS",
            part.size > approved.lengthBytes,
            part.end == end
          else { throw NativeAPFSError.changedLayout }
          source = part
          try platform.verifyPartition(part, before.disk)
        } else {
          _ = try freeExtent(before)
        }
        try Task.checkCancellation()
        // The owner is resolved from the collected layout, which is read
        // again here before anything changes.
        try requireSourceOwner(
          file: file, authorization: authorization, bootstrap: sourceBootstrap, existing: false,
          layout: before)
        // Read from diskutil: the container is resized from this layout.
        guard
          NativeUpdateVolumeAdmission.matches(
            try DiskLayoutCache.fresh({ try platform.snapshot() }), recorded: before,
            stubStoreUUID: nil)
        else { throw NativeAPFSError.changedLayout }
        try file.append(
          type: "event",
          payload: [
            "plan_digest": approved.planDigest, "name": "apfs_preparation_started",
          ], before: transcript)
        var available = before
        if let source {
          try Task.checkCancellation()
          try platform.verifyPartition(source, before.disk)
          try Task.checkCancellation()
          let size = source.size - approved.lengthBytes
          let arguments = ["apfs", "resizeContainer", source.identifier, String(size)]
          do {
            if let streamingCommand = platform.streamingCommand {
              let parser = LockedAPFSResizeProgressParser()
              // Capture the task-local log buffer before entering the pipe's GCD callback.
              let logBuffer = InstallerLog.current
              let logSecrets = InstallerLog.secrets
              try streamingCommand(arguments) { line in
                guard let status = parser.parse(line) else { return }
                if let logBuffer {
                  logBuffer.append(.progress, source: "diskutil", status, secrets: logSecrets)
                } else {
                  InstallerLog.progress(status, source: "diskutil")
                }
                onProgress?(status)
              }
            } else {
              try platform.command(arguments)
            }
          } catch let failure as RemovalFailure
            where APFSResizeVerificationFailure.matches(failure)
          {
            let layoutUnchanged = (try? platform.snapshot()) == before
            throw APFSResizeVerificationFailure(layoutUnchanged: layoutUnchanged)
          } catch let failure as RemovalFailure
            where APFSResizeContainerFailure.matches(failure)
          {
            let layoutUnchanged = (try? platform.snapshot()) == before
            throw APFSResizeContainerFailure(layoutUnchanged: layoutUnchanged)
          }
          available = try platform.snapshot()
          var expected = before
          guard let index = expected.partitions.firstIndex(where: { $0.uuid == source.uuid }) else {
            throw NativeAPFSError.changedLayout
          }
          expected.partitions[index].size = size
          guard
            NativeUpdateVolumeAdmission.matches(
              available, recorded: expected, stubStoreUUID: nil)
          else { throw NativeAPFSError.changedLayout }
        }
        // Any macOS container shrink has finished; safe to warm restore ranges
        // into the host cache while the new stub container and volumes are built.
        onResizeComplete?()
        let free = try freeExtent(available)
        guard let predecessor = available.partitions.first(where: { $0.identifier == free.source })
        else {
          throw NativeAPFSError.changedLayout
        }
        try Task.checkCancellation()
        try platform.verifyPartition(predecessor, available.disk)
        try Task.checkCancellation()
        try platform.command([
          "addPartition", predecessor.identifier, "apfs", label, String(firmware.stubBytes),
        ])
        let after = try platform.snapshot()
        let target = try createdTarget(before: available, after: after, label: label)
        try platform.verifyPartition(target, after.disk)
        let volumes = try NativeStubVolumes.prepare(
          plan: approved.planDigest, target: target, label: label, snapshot: after,
          platform: platform)
        try file.publishEvidence(volumes.bytes, identifier: NativeStubVolumes.evidenceIdentifier)
        let evidence = try NativeAPFSTargetEvidence(plan: approved.planDigest, partition: target)
          .bytes
        try file.publishEvidence(evidence, identifier: "apfs-target-prepared")
        try file.append(
          type: "checkpoint",
          payload: [
            "plan_digest": approved.planDigest, "identifier": "apfs-target-prepared",
            "phase": "apfs_preparation",
            "evidence_digest": SHA256Digest(hashing: evidence).rawValue,
          ], before: file.readJournal())
      }
    }

    private func requireSourceOwner(
      file: NativeInstallJournalFile, authorization: MachineOwnerAuthorization,
      bootstrap: NativeSourceBootstrap, existing: Bool, layout: RemovalSnapshot?
    ) throws {
      let bytes = try JSONSerialization.data(
        withJSONObject: [
          "plan_digest": approved.planDigest, "bootstrap": bootstrap.configuration,
        ], options: [.sortedKeys, .withoutEscapingSlashes])
      if existing {
        guard try file.readEvidence("native-source-owner") == bytes else {
          throw NativeHandoffValidationError.invalidOwner
        }
      }
      try platform.verifySourceOwner(package, authorization, bootstrap, layout)
      if !existing { try file.publishEvidence(bytes, identifier: "native-source-owner") }
    }

    private func freshPlan(_ facts: NativeAPFSFacts) throws -> Data {
      // Other installations may stay on the disk, next to the new one: the
      // approved extent must not reach any of them. The inventory's free and
      // resize candidates never do; this is checked again on the fresh layout.
      guard facts.deviceIdentifier == approved.deviceIdentifier,
        facts.disk.snapshot.disk == approved.storeIdentifier,
        try !NativeKnownInstallations.recognize(facts.disk).contains(where: {
          $0.overlaps(offsetBytes: approved.offsetBytes, lengthBytes: approved.lengthBytes)
        }),
        try NativeFirmwareSelection.choose(
          deviceIdentifier: approved.deviceIdentifier,
          facts: .init(deviceIdentifier: facts.deviceIdentifier, hardware: facts.hardware),
          metadata: metadata, policy: NativeInspectionPolicy.sealed(),
          stubOverride: package.stubOverride) == firmware
      else { throw NativeAPFSError.changedLayout }
      let inspection = try AppleInstallerTrustCore().validateEngineTranscript(
        NativeDiskInventory.transcript(
          device: facts.deviceIdentifier, snapshot: facts.disk.snapshot,
          containers: facts.disk.containers, metadata: metadata, stubBytes: firmware.stubBytes))
      guard let inventory = inspection.inventory,
        inventory.layoutDigest == approved.layoutDigest,
        let candidate = inventory.candidates.first(where: {
          $0.kind == approved.candidateKind && $0.sourceIdentifier == approved.sourceIdentifier
        })
      else { throw NativeAPFSError.changedLayout }
      let request: NativePlanRequest
      do {
        request = try NativePlanRequest(
          inventory: inventory, candidate: candidate,
          requestedLengthBytes: approved.lengthBytes)
      } catch NativePlanValidationError.invalidRequestedLength where candidate.kind == "resize" {
        if let shortfall = approvedSpaceShortfall(candidate, facts) { throw shortfall }
        throw NativePlanValidationError.invalidRequestedLength
      }
      let identity = try NativePlanIdentity(
        engineVersion: approved.engineVersion,
        engineDigest: approved.engineDigest, metadataDigest: approved.metadataDigest,
        payloadDigest: approved.payloadDigest)
      let transcript = try NativeInstallerPlanner.transcript(
        inspection: inspection, request: request, identity: identity)
      guard try AppleInstallerTrustCore().validateEngineTranscript(transcript).plan == approved
      else {
        throw NativeAPFSError.invalidPlan
      }
      return transcript
    }

    /// The numbers for a resize whose approved size macOS can no longer give
    /// up, or nil when that isn't why the request was refused.
    private func approvedSpaceShortfall(
      _ candidate: ValidatedEngineCandidate, _ facts: NativeAPFSFacts
    )
      -> ApprovedSpaceShortfall?
    {
      let available =
        candidate.lengthBytes - min(candidate.lengthBytes, candidate.minimumContainerBytes)
      guard approved.lengthBytes > available else { return nil }
      let source = facts.disk.snapshot.partitions.first {
        $0.identifier == approved.sourceIdentifier
      }
      let container = facts.disk.containers.first { $0.storeUUID == source?.uuid }
      return ApprovedSpaceShortfall(
        approvedBytes: approved.lengthBytes, availableBytes: available,
        snapshotHeldBytes: container.map(NativeDiskInventory.preferredMinimumExcess) ?? 0)
    }

    private func freeExtent(_ snapshot: RemovalSnapshot) throws -> NativeDiskInventory.Extent {
      let matching = try NativeDiskInventory.extents(snapshot).filter {
        $0.partition == nil && $0.offset == approved.offsetBytes
          && $0.length >= approved.lengthBytes
      }
      guard matching.count == 1, let extent = matching.first,
        firmware.stubBytes < approved.lengthBytes
      else { throw NativeAPFSError.changedLayout }
      return extent
    }

    private func createdTarget(before: RemovalSnapshot, after: RemovalSnapshot, label: String)
      throws -> RemovalPartition
    {
      let known = Set(before.partitions.map(\.uuid))
      let added = after.partitions.filter { !known.contains($0.uuid) }
      guard added.count == 1, let target = added.first, target.type == "Apple_APFS",
        target.offset == approved.offsetBytes, target.size == firmware.stubBytes,
        let container = after.containers.first(where: { $0.storeUUID == target.uuid }),
        !before.containers.contains(where: { $0.uuid == container.uuid }),
        container.volumes.filter({ $0.roles.isEmpty && $0.name == label }).count == 1,
        // macOS 27.2 can give the new container an Update volume.
        container.volumes.allSatisfy({
          $0.group == nil
            && [[], ["Preboot"], ["Recovery"], ["VM"], ["Update"]].contains($0.roles)
        })
      else { throw NativeAPFSError.changedTarget }
      var remainder = after
      remainder.partitions.removeAll { $0.uuid == target.uuid }
      remainder.containers.removeAll { $0.storeUUID == target.uuid }
      guard
        NativeUpdateVolumeAdmission.matches(remainder, recorded: before, stubStoreUUID: nil)
      else { throw NativeAPFSError.changedLayout }
      return target
    }

    private func resume(file: NativeInstallJournalFile, transcript: Data) throws {
      do {
        try NativeInstallAdmission.check(
          package: package, journal: transcript,
          collect: { throw NativeAPFSError.ambiguousMutation }, readEvidence: file.readEvidence)
      } catch { throw NativeAPFSError.ambiguousMutation }
      let evidence = try NativeAPFSTargetEvidence.read(file.readEvidence("apfs-target-prepared"))
      let snapshot = try platform.snapshot()
      let matching = snapshot.partitions.filter {
        $0.identifier == evidence.partitionIdentifier && $0.uuid == evidence.uuid
          && $0.type == "Apple_APFS" && $0.offset == approved.offsetBytes
          && $0.size == firmware.stubBytes
      }
      guard snapshot.disk == approved.storeIdentifier, evidence.planDigest == approved.planDigest,
        evidence.offsetBytes == approved.offsetBytes, evidence.sizeBytes == firmware.stubBytes,
        matching.count == 1
      else { throw NativeAPFSError.changedTarget }
      try platform.verifyPartition(matching[0], snapshot.disk)
      let volumes = try NativeStubVolumes.read(
        file.readEvidence(NativeStubVolumes.evidenceIdentifier))
      try volumes.validate(plan: approved.planDigest, target: matching[0], snapshot: snapshot)
    }

    private struct CompletedInstalledEvidence: Decodable {
      struct Part: Decodable {
        let partitionUUID: String
        enum CodingKeys: String, CodingKey {
          case partitionUUID = "partition_uuid"
        }
      }
      let planDigest: String
      let group: String
      let efiPartition: String
      let parts: [Part]
      enum CodingKeys: String, CodingKey {
        case planDigest = "plan_digest"
        case group = "apfs_vgid"
        case efiPartition = "efi_partition"
        case parts = "populated_partitions"
      }
    }

    /// Retires a finished fresh-install journal only when all of its recorded
    /// partitions and volume groups are absent from the live disk and the live
    /// disk matches the fresh pre-install plan.
    func retireCompletedJournalIfRemoved(
      file: NativeInstallJournalFile, transcript: Data, validated: ValidatedEngineTranscript
    ) throws -> (NativeAPFSFacts, Data)? {
      guard validated.plan == approved, validated.completion == .awaitingRecovery else {
        return nil
      }
      var expectedDigests = [String: String]()
      for checkpoint in validated.checkpoints {
        guard expectedDigests[checkpoint.identifier] == nil else { return nil }
        expectedDigests[checkpoint.identifier] = checkpoint.evidenceDigest
      }
      let readRetirementEvidence: (String) throws -> Data = { identifier in
        guard let digest = expectedDigests[identifier] else {
          throw NativeRecoveryJournalError.evidenceChanged
        }
        return try file.readEvidenceForRetirement(identifier, expectedDigest: digest)
      }
      do {
        try NativeInstallAdmission.check(
          package: package, journal: transcript,
          collect: { throw NativeAPFSError.ambiguousMutation },
          readEvidence: readRetirementEvidence)
      } catch {
        return nil
      }
      guard let targetBytes = try? readRetirementEvidence("apfs-target-prepared"),
        let target = try? NativeAPFSTargetEvidence.read(targetBytes),
        target.planDigest == approved.planDigest,
        let installedBytes = try? readRetirementEvidence("stub-and-esp-installed"),
        let installed = try? JSONDecoder().decode(
          CompletedInstalledEvidence.self, from: installedBytes),
        installed.planDigest == approved.planDigest,
        UUID(uuidString: target.uuid) != nil,
        UUID(uuidString: installed.group) != nil,
        UUID(uuidString: installed.efiPartition) != nil,
        !installed.parts.isEmpty,
        installed.parts.allSatisfy({ UUID(uuidString: $0.partitionUUID) != nil })
      else {
        return nil
      }
      guard
        let facts = try? InstallerPerformance.measure("apfs_collect", { try platform.collect() })
      else {
        return nil
      }
      let recordedPartitionUUIDs = Set(
        ([target.uuid, installed.efiPartition] + installed.parts.map(\.partitionUUID))
          .map { $0.uppercased() })
      let recordedGroup = installed.group.uppercased()
      let targetUUID = target.uuid.uppercased()
      let snapshot = facts.disk.snapshot
      guard
        !snapshot.partitions.contains(where: {
          recordedPartitionUUIDs.contains($0.uuid.uppercased())
        }),
        !snapshot.containers.contains(where: { $0.storeUUID.uppercased() == targetUUID }),
        !snapshot.containers.flatMap(\.volumes).contains(where: {
          $0.group?.uppercased() == recordedGroup
        })
      else {
        return nil
      }
      guard
        let currentPlan = try? InstallerPerformance.measure(
          "apfs_fresh_plan", { try freshPlan(facts) })
      else {
        return nil
      }
      try file.retire()
      InstallerLog.record(
        .progress,
        "Retired completed installation journal for \(approved.planDigest.prefix(12)) after "
          + "verifying its partitions were removed and the disk matches the fresh plan")
      return (facts, currentPlan)
    }

    /// Ensures a newly created stub volume never collides with an existing APFS
    /// volume name (case-insensitive), so Startup Options never shows twins.
    static func uniqueStubLabel(base: String, existingNames: Set<String>) -> String {
      let taken = Set(existingNames.map { $0.lowercased() })
      func isTaken(_ candidate: String) -> Bool {
        if taken.contains(candidate.lowercased()) { return true }
        return taken.contains("\(candidate) - Data".lowercased())
      }
      if !isTaken(base) {
        return base
      }
      var suffix = 2
      while true {
        let tail = " \(suffix)"
        let limit = max(1, 80 - tail.unicodeScalars.count)
        let prefix = String(base.unicodeScalars.prefix(limit))
          .trimmingCharacters(in: .whitespaces)
        let candidate = (prefix.isEmpty ? "Aurora" : prefix) + tail
        if !isTaken(candidate) {
          return candidate
        }
        suffix += 1
      }
    }
  }
#endif
