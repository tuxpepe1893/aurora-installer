#if os(macOS)
  import CoreFoundation
  import Darwin
  import Foundation

  public struct AppleSiliconHostInspection: Equatable, Sendable {
    public let identity: AppleMacIdentity
    public let eligibility: AppleSiliconInstallEligibility
    public let macOSVersion: String
    public let powerSource: MacPowerSource
    public let fileVaultEnabled: Bool
    public let storage: APFSStorageInspection
  }

  public struct AppleMacIdentity: Equatable, Sendable {
    public let model: String
    public let chip: String
    public let deviceIdentifier: String
  }

  public enum AppleSiliconInstallEligibility: Equatable, Sendable {
    case requiresSignedCatalog
    case blocked(reason: String)
  }

  public enum MacPowerSource: String, Equatable, Sendable {
    case ac = "AC Power"
    case battery = "Battery Power"
  }

  public struct APFSStorageInspection: Equatable, Sendable {
    public let containerIdentifier: String
    public let physicalStoreIdentifier: String
    public let isInternal: Bool
    public let containerSizeBytes: UInt64
    public let containerFreeBytes: UInt64
    public let minimumPreferredSizeBytes: UInt64

    public var shrinkableBytes: UInt64 {
      containerSizeBytes - minimumPreferredSizeBytes
    }
  }

  public enum AppleSiliconHostInspectionError: Error, Equatable, Sendable {
    case hardwarePropertyUnavailable(String)
    case invalidHardwareProperty(String)
    case commandFailed(String, Int32)
    case commandTimedOut(String)
    case invalidCommandResponse(String)
    case unsafeContainerIdentifier(String)
    case unsupportedStorage(String)
  }

  public struct AppleSiliconHostInspector: Sendable {

    /// Models refused before any catalog is read.
    public static func isExplicitlyUnsupported(_ deviceIdentifier: String) -> Bool {
      false
    }

    private let hardware: any HardwarePropertyReading
    private let commands: any ReadOnlyMacCommandRunning
    private let operatingSystem: any OperatingSystemVersionReading

    public init() {
      hardware = SysctlHardwarePropertyReader()
      commands = FoundationReadOnlyMacCommandRunner()
      operatingSystem = ProcessInfoOperatingSystemVersionReader()
    }

    init(
      hardware: any HardwarePropertyReading,
      commands: any ReadOnlyMacCommandRunning,
      operatingSystem: any OperatingSystemVersionReading
    ) {
      self.hardware = hardware
      self.commands = commands
      self.operatingSystem = operatingSystem
    }

    /// Just the model check, without the storage and power probes: whether
    /// this Mac is one the installer refuses outright. Used before anything
    /// privileged is set up, such as the removal sheet's helper.
    public func isBlockedModel() throws -> Bool {
      false
    }

    public func inspect() throws -> AppleSiliconHostInspection {
      let identity = try inspectIdentity()
      let storageProbe = ReadOnlyStorageProbe(commands: commands)
      let storageResult = LockedSlot<
        Result<
          (inspection: APFSStorageInspection, fileVaultEnabled: Bool, isInternal: Bool), any Error
        >
      >()
      let powerResult = LockedSlot<Result<MacPowerSource, any Error>>()
      DispatchQueue.concurrentPerform(iterations: 2) { index in
        if index == 0 {
          storageResult.set(Result { try storageProbe.inspect() })
        } else {
          powerResult.set(Result { try self.readPowerSource() })
        }
      }
      guard let storageValue = storageResult.get() else {
        throw AppleSiliconHostInspectionError.invalidCommandResponse("diskutil-info-root")
      }
      let storage = try storageValue.get()
      guard let powerValue = powerResult.get() else {
        throw AppleSiliconHostInspectionError.invalidCommandResponse("pmset-power")
      }
      let powerSource = try powerValue.get()
      let eligibility: AppleSiliconInstallEligibility

      if !storage.isInternal {
        eligibility = .blocked(
          reason: "Start this installer from macOS on your Mac’s internal storage."
        )
      } else {
        eligibility = .requiresSignedCatalog
      }

      return AppleSiliconHostInspection(
        identity: identity,
        eligibility: eligibility,
        macOSVersion: operatingSystem.versionString(),
        powerSource: powerSource,
        fileVaultEnabled: storage.fileVaultEnabled,
        storage: storage.inspection
      )
    }

    /// Hardware labels only, without disk, power or installation probes.
    public func inspectIdentity() throws -> AppleMacIdentity {
      let model = try nonemptyHardwareProperty("hw.model")
      let chip = try nonemptyHardwareProperty("machdep.cpu.brand_string")
      let rawTarget = try nonemptyHardwareProperty("hw.targettype").lowercased()
      let target =
        rawTarget.hasPrefix("apple,")
        ? String(rawTarget.dropFirst(6))
        : rawTarget

      guard !target.isEmpty,
        target.utf8.allSatisfy({ byte in
          (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 122)
        })
      else {
        throw AppleSiliconHostInspectionError.invalidHardwareProperty(
          "hw.targettype"
        )
      }

      return AppleMacIdentity(
        model: model,
        chip: chip,
        deviceIdentifier: "apple,\(target)"
      )
    }

    private func nonemptyHardwareProperty(_ name: String) throws -> String {
      let value = try hardware.string(named: name).trimmingCharacters(
        in: .whitespacesAndNewlines
      )
      guard !value.isEmpty else {
        throw AppleSiliconHostInspectionError.invalidHardwareProperty(name)
      }
      return value
    }

    private func readPowerSource() throws -> MacPowerSource {
      let output = String(
        decoding: try commands.run(.powerSource),
        as: UTF8.self
      )
      if output.contains("'AC Power'") {
        return .ac
      }
      if output.contains("'Battery Power'") {
        return .battery
      }
      throw AppleSiliconHostInspectionError.invalidCommandResponse("pmset-power")
    }
  }

  protocol HardwarePropertyReading: Sendable {
    func string(named name: String) throws -> String
  }

  struct SysctlHardwarePropertyReader: HardwarePropertyReading {
    func string(named name: String) throws -> String {
      var byteCount = 0
      guard sysctlbyname(name, nil, &byteCount, nil, 0) == 0,
        byteCount > 1
      else {
        throw AppleSiliconHostInspectionError.hardwarePropertyUnavailable(name)
      }

      var bytes = [CChar](repeating: 0, count: byteCount)
      guard sysctlbyname(name, &bytes, &byteCount, nil, 0) == 0 else {
        throw AppleSiliconHostInspectionError.hardwarePropertyUnavailable(name)
      }

      return String(
        decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
        as: UTF8.self
      )
    }
  }

  protocol OperatingSystemVersionReading: Sendable {
    func versionString() -> String
  }

  struct ProcessInfoOperatingSystemVersionReader: OperatingSystemVersionReading {
    func versionString() -> String {
      ProcessInfo.processInfo.operatingSystemVersionString
    }
  }

  /// Diagnoses resize failures without changing snapshots or allocation limits.
  public struct APFSSnapshotInspector: Sendable {
    private let commands: any ReadOnlyMacCommandRunning

    public init() {
      commands = FoundationReadOnlyMacCommandRunner()
    }

    init(commands: any ReadOnlyMacCommandRunning) {
      self.commands = commands
    }

    public func constraint(in storage: APFSStorageInspection) -> APFSSnapshotConstraint? {
      guard storage.isInternal,
        let container = APFSContainerIdentifier(storage.containerIdentifier),
        let listing = dictionary(for: .apfsVolumes(container)),
        let containers = listing["Containers"] as? [[String: Any]],
        let current = containers.first(where: {
          $0["ContainerReference"] as? String == container.rawValue
        }),
        let volumes = current["Volumes"] as? [[String: Any]]
      else {
        return nil
      }

      let identifiers = volumes.compactMap { volume -> APFSVolumeIdentifier? in
        guard let name = volume["DeviceIdentifier"] as? String else { return nil }
        return APFSVolumeIdentifier(name)
      }
      if identifiers.isEmpty { return nil }
      let findings = LockedSnapshotFindings(count: identifiers.count)
      DispatchQueue.concurrentPerform(iterations: identifiers.count) { index in
        findings.set(index, self.volumeConstraint(for: identifiers[index]))
      }
      var constraint: APFSSnapshotConstraint?
      for index in identifiers.indices {
        switch findings.value(index) {
        case .timeMachine:
          return .timeMachine
        case .other:
          constraint = .other
        case nil:
          break
        }
      }
      return constraint
    }

    private func volumeConstraint(for identifier: APFSVolumeIdentifier) -> APFSSnapshotConstraint? {
      guard let listing = dictionary(for: .apfsSnapshots(identifier)),
        let snapshots = listing["Snapshots"] as? [[String: Any]]
      else {
        // An unmounted or locked volume must not hide evidence from other volumes.
        return nil
      }
      var constraint: APFSSnapshotConstraint?
      for snapshot in snapshots {
        guard let limiting = snapshot["LimitingContainerShrink"] as? NSNumber,
          CFGetTypeID(limiting) == CFBooleanGetTypeID(),
          limiting.boolValue
        else {
          continue
        }
        if let name = snapshot["SnapshotName"] as? String,
          name.hasPrefix("com.apple.TimeMachine."),
          name.hasSuffix(".local")
        {
          return .timeMachine
        }
        constraint = .other
      }
      return constraint
    }

    private func dictionary(for command: ReadOnlyMacCommand) -> [String: Any]? {
      guard let data = try? commands.run(command) else {
        return nil
      }
      return try? PropertyListSerialization.propertyList(
        from: data, options: [], format: nil
      ) as? [String: Any]
    }
  }

  enum ReadOnlyMacCommand: Equatable, Sendable {
    case rootDiskInfo
    case apfsResizeLimits(APFSContainerIdentifier)
    case apfsVolumes(APFSContainerIdentifier)
    case apfsSnapshots(APFSVolumeIdentifier)
    case powerSource

    var executableURL: URL {
      switch self {
      case .rootDiskInfo, .apfsResizeLimits, .apfsVolumes, .apfsSnapshots:
        URL(fileURLWithPath: "/usr/sbin/diskutil")
      case .powerSource:
        URL(fileURLWithPath: "/usr/bin/pmset")
      }
    }

    var arguments: [String] {
      switch self {
      case .rootDiskInfo:
        ["info", "-plist", "/"]
      case .apfsResizeLimits(let container):
        ["apfs", "resizeContainer", container.rawValue, "limits", "-plist"]
      case .apfsVolumes(let container):
        ["apfs", "list", container.rawValue, "-plist"]
      case .apfsSnapshots(let volume):
        ["apfs", "listSnapshots", volume.rawValue, "-plist"]
      case .powerSource:
        ["-g", "batt"]
      }
    }

    /// How a failure is logged. `listSnapshots` refuses a volume that isn't
    /// mounted (-69854); the inspector reads that as "no evidence here" and
    /// goes on, so it is detail, not an error.
    var failureLevel: InstallerLogLevel {
      switch self {
      case .apfsSnapshots: .debug
      default: .error
      }
    }

    var auditName: String {
      switch self {
      case .rootDiskInfo:
        "diskutil-info-root"
      case .apfsResizeLimits:
        "diskutil-apfs-resize-limits"
      case .apfsVolumes:
        "diskutil-apfs-list"
      case .apfsSnapshots:
        "diskutil-apfs-list-snapshots"
      case .powerSource:
        "pmset-power"
      }
    }
  }

  struct APFSContainerIdentifier: Equatable, Sendable {
    let rawValue: String

    init?(_ rawValue: String) {
      guard rawValue.hasPrefix("disk") else {
        return nil
      }
      let suffix = rawValue.dropFirst(4)
      guard !suffix.isEmpty, suffix.allSatisfy(\.isNumber) else {
        return nil
      }
      self.rawValue = rawValue
    }
  }

  struct APFSVolumeIdentifier: Equatable, Sendable {
    let rawValue: String

    init?(_ rawValue: String) {
      guard rawValue.hasPrefix("disk"),
        let separator = rawValue.lastIndex(of: "s"),
        separator > rawValue.index(rawValue.startIndex, offsetBy: 4)
      else {
        return nil
      }
      let disk = rawValue[rawValue.index(rawValue.startIndex, offsetBy: 4)..<separator]
      let partition = rawValue[rawValue.index(after: separator)...]
      guard !disk.isEmpty, !partition.isEmpty,
        disk.allSatisfy({ $0.isASCII && $0.isNumber }),
        partition.allSatisfy({ $0.isASCII && $0.isNumber })
      else {
        return nil
      }
      self.rawValue = rawValue
    }
  }

  protocol ReadOnlyMacCommandRunning: Sendable {
    func run(_ command: ReadOnlyMacCommand) throws -> Data
  }

  struct FoundationReadOnlyMacCommandRunner: ReadOnlyMacCommandRunning {
    func run(_ command: ReadOnlyMacCommand) throws -> Data {
      let process = Process()
      process.executableURL = command.executableURL
      process.arguments = command.arguments
      return try Self.collect(
        process: process, auditName: command.auditName, failureLevel: command.failureLevel)
    }

    /// Internal fixture entry point; production callers use the fixed command enum.
    static func collect(
      process: Process, auditName: String, timeout: DispatchTimeInterval = .seconds(120),
      failureLevel: InstallerLogLevel = .error, onStarted: @Sendable () -> Void = {}
    ) throws -> Data {
      try Task.checkCancellation()
      let output = Pipe()
      let error = Pipe()
      process.standardOutput = output
      process.standardError = error
      process.standardInput = FileHandle.nullDevice
      process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
      let bytes = BoundedStandardErrorCollector(limit: 8 << 20)
      let errors = BoundedStandardErrorCollector(limit: 16 << 10)
      try bytes.start(reading: output.fileHandleForReading)
      defer { bytes.cancel() }
      try errors.start(reading: error.fileHandleForReading)
      defer { errors.cancel() }
      let exited = DispatchSemaphore(value: 0)
      process.terminationHandler = { _ in exited.signal() }
      let log = InstallerProcessLog.begin(
        process.executableURL?.path ?? auditName, process.arguments ?? [])
      do { try process.run() } catch {
        log?.failed("Couldn't start")
        throw error
      }
      try? output.fileHandleForWriting.close()
      try? error.fileHandleForWriting.close()
      onStarted()
      let deadline = DispatchTime.now() + timeout
      while exited.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
        let cancelled = Task.isCancelled
        if cancelled || DispatchTime.now() >= deadline {
          if process.isRunning { process.terminate() }
          if exited.wait(timeout: .now() + .seconds(5)) == .timedOut, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + .seconds(2))
          }
          log?.failed(cancelled ? "Stopped when the task was cancelled" : "Stopped: no answer")
          if cancelled { throw CancellationError() }
          throw AppleSiliconHostInspectionError.commandTimedOut(auditName)
        }
      }
      if let log {
        let failed = process.terminationReason != .exit || process.terminationStatus != 0
        let captured = failed ? errors.finish() : (data: Data(), truncated: false)
        log.end(
          process, standardError: captured.data, truncated: captured.truncated,
          failureLevel: failureLevel)
      }
      try Task.checkCancellation()
      guard process.terminationReason == .exit,
        process.terminationStatus == 0
      else {
        throw AppleSiliconHostInspectionError.commandFailed(
          auditName,
          process.terminationStatus
        )
      }
      let result = bytes.finish()
      guard !result.truncated else {
        throw AppleSiliconHostInspectionError.invalidCommandResponse(auditName)
      }
      return result.data
    }
  }

  private struct ReadOnlyStorageProbe: Sendable {
    let commands: any ReadOnlyMacCommandRunning

    func inspect() throws -> (
      inspection: APFSStorageInspection,
      fileVaultEnabled: Bool,
      isInternal: Bool
    ) {
      let root = try propertyList(
        try commands.run(.rootDiskInfo),
        command: "diskutil-info-root"
      )
      let containerName = try string("APFSContainerReference", in: root)
      guard let container = APFSContainerIdentifier(containerName) else {
        throw AppleSiliconHostInspectionError.unsafeContainerIdentifier(
          containerName
        )
      }
      guard let stores = root["APFSPhysicalStores"] as? [[String: Any]],
        stores.count == 1,
        let physicalStore = stores[0]["APFSPhysicalStore"] as? String,
        APFSVolumeIdentifier(physicalStore) != nil
      else {
        throw AppleSiliconHostInspectionError.invalidCommandResponse(
          "diskutil-info-root.APFSPhysicalStores"
        )
      }

      let limits = try propertyList(
        try commands.run(.apfsResizeLimits(container)),
        command: "diskutil-apfs-resize-limits"
      )
      let size = try unsignedInteger("APFSContainerSize", in: root)
      let free = try unsignedInteger("APFSContainerFree", in: root)
      let minimum = try unsignedInteger("MinimumSizePreferred", in: limits)
      let isInternal = try boolean("Internal", in: root)
      let fileVault = try boolean("FileVault", in: root)

      guard size > 0, free <= size, minimum <= size else {
        throw AppleSiliconHostInspectionError.unsupportedStorage(
          "invalid-apfs-size-relationship"
        )
      }

      return (
        inspection: APFSStorageInspection(
          containerIdentifier: container.rawValue,
          physicalStoreIdentifier: physicalStore,
          isInternal: isInternal,
          containerSizeBytes: size,
          containerFreeBytes: free,
          minimumPreferredSizeBytes: minimum
        ),
        fileVaultEnabled: fileVault,
        isInternal: isInternal
      )
    }

    private func propertyList(
      _ data: Data,
      command: String
    ) throws -> [String: Any] {
      guard
        let value = try? PropertyListSerialization.propertyList(
          from: data,
          options: [],
          format: nil
        ) as? [String: Any]
      else {
        throw AppleSiliconHostInspectionError.invalidCommandResponse(command)
      }
      return value
    }

    private func string(
      _ key: String,
      in values: [String: Any]
    ) throws -> String {
      guard let value = values[key] as? String else {
        throw AppleSiliconHostInspectionError.invalidCommandResponse(
          "diskutil.\(key)"
        )
      }
      return value
    }

    private func unsignedInteger(
      _ key: String,
      in values: [String: Any]
    ) throws -> UInt64 {
      guard let value = values[key] as? NSNumber else {
        throw AppleSiliconHostInspectionError.invalidCommandResponse(
          "diskutil.\(key)"
        )
      }
      return value.uint64Value
    }

    private func boolean(
      _ key: String,
      in values: [String: Any]
    ) throws -> Bool {
      guard let value = values[key] as? NSNumber else {
        throw AppleSiliconHostInspectionError.invalidCommandResponse(
          "diskutil.\(key)"
        )
      }
      return value.boolValue
    }

  }

  private final class LockedSlot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?

    func set(_ value: Value) {
      lock.withLock { stored = value }
    }

    func get() -> Value? {
      lock.withLock { stored }
    }
  }

  private final class LockedSnapshotFindings: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [APFSSnapshotConstraint?]

    init(count: Int) {
      results = Array(repeating: nil, count: count)
    }

    func set(_ index: Int, _ value: APFSSnapshotConstraint?) {
      lock.withLock { results[index] = value }
    }

    func value(_ index: Int) -> APFSSnapshotConstraint? {
      lock.withLock { results[index] }
    }
  }
#endif
