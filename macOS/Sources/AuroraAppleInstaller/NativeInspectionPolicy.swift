#if os(macOS)
  import Darwin
  import Foundation

  enum NativeInspectionError: LocalizedError, Equatable, Sendable {
    case invalidMetadata
    case metadataChanged
    case invalidPolicy
    case invalidLayout
    /// A resize of the disk stopped between its steps, so an APFS container is
    /// smaller than the partition around it. No data is lost.
    case containerSmallerThanPartition(
      partition: String, partitionBytes: UInt64, containerBytes: UInt64, freeBytes: UInt64)
    case invalidFirmwareVersion
    case systemVolumeUnreadable
    case queryTimedOut
    case queryFailed

    var errorDescription: String? {
      switch self {
      case .metadataChanged:
        "The installation files changed. Check again to make a new plan."
      case .invalidMetadata: "Couldn’t verify how much space the installation needs."
      case .invalidPolicy, .invalidFirmwareVersion:
        "Couldn’t verify this Mac’s requirements."
      case .invalidLayout: "The internal disk changed or couldn’t be verified."
      case .containerSmallerThanPartition:
        "An earlier resize of this disk hasn’t finished, for example a shrink that was "
          + "interrupted. Nothing is lost: macOS and your files are intact, and this check "
          + "changed nothing."
      case .systemVolumeUnreadable: "Couldn’t safely check a system volume."
      case .queryTimedOut: "macOS took too long to check the disk. Try again."
      case .queryFailed: "macOS couldn’t finish the disk check."
      }
    }

    /// What the person can do, for an error with a way out of its own.
    var recoverySuggestion: String? {
      switch self {
      case .containerSmallerThanPartition(let partition, let size, let container, let free):
        let restart = """
          If a resize is still running, let it finish and choose Check again. \
          If it’s stuck or was interrupted, restart this Mac and open the installer again.
          """
        // The size that repaired the Mac of issue #781: 1 GiB above the
        // container's. It's for after the restart, which can rename partitions.
        let target = container + (1 << 30)
        let command = """
          If this page comes back, end the resize in Terminal: \
          run sudo diskutil apfs resizeContainer \(partition) \(target) and enter your password. \
          You can select and copy the command in Details. \
          When it finishes, choose Check again.
          """
        let log = """
          If the installer still stops, save the Installer Log (Command-L) \
          and share it on GitHub Issues.
          """
        // macOS cuts the partition to that size. So the size has to lie inside
        // it, and the container needs as much free as the partition loses
        // (otherwise error -69605).
        let applies = target < size && size - target <= free
        return (applies ? [restart, command, log] : [restart, log]).joined(separator: " ")
      default: return nil
      }
    }
  }

  /// The selected catalog authenticates these bytes before they influence a plan.
  /// Initial inspection uses only the small source-pinned baseline below.
  struct NativeInstallationMetadata: Decodable, Sendable {
    struct Template: Decodable, Sendable {
      struct Partition: Decodable, Sendable {
        let size: String
        let expand: Bool?
      }
      let target: String?
      let name: String
      let partitions: [Partition]
      let supportedFirmware: [String]?
      enum CodingKeys: String, CodingKey {
        // PublishedContractNames.osTargetKey: published payload metadata.
        case target = "omarchy_target"
        case name = "default_os_name"
        case supportedFirmware = "supported_fw"
        case partitions
      }
    }
    let templates: [Template]
    enum CodingKeys: String, CodingKey { case templates = "os_list" }

    private struct SelectedTemplate: Decodable {
      let value: Template?
      init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Template.CodingKeys.self)
        if (try? container.decode(String.self, forKey: .target)) == "apple-silicon-full-os" {
          value = try Template(from: decoder)
        } else {
          value = nil
        }
      }
    }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      templates = try container.decode([SelectedTemplate].self, forKey: .templates).compactMap(
        \.value)
    }

    init(data: Data) throws {
      guard !data.isEmpty, data.count <= 65_536 else { throw NativeInspectionError.invalidMetadata }
      self = try JSONDecoder().decode(Self.self, from: data)
      _ = try target()
    }

    static func authenticated(_ staged: StagedInstallerArtifact) throws -> Self {
      try Self(data: authenticatedData(staged))
    }

    /// The metadata's bytes, once they match the signed catalog.
    static func authenticatedData(_ staged: StagedInstallerArtifact) throws -> Data {
      guard staged.fileURL.isFileURL, staged.artifact.role == "metadata",
        staged.artifact.expectedSizeBytes <= 65_536
      else { throw NativeInspectionError.invalidMetadata }
      let fd = open(staged.fileURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
      guard fd >= 0 else { throw NativeInspectionError.metadataChanged }
      let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      var info = stat()
      guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
        info.st_size >= 0, UInt64(info.st_size) == staged.artifact.expectedSizeBytes
      else { throw NativeInspectionError.metadataChanged }
      let data = try file.read(upToCount: 65_537) ?? Data()
      guard UInt64(data.count) == staged.artifact.expectedSizeBytes,
        SHA256Digest(hashing: data).rawValue == staged.artifact.expectedDigest
      else { throw NativeInspectionError.metadataChanged }
      return data
    }

    func target() throws -> Template {
      let matching = templates.filter { $0.target == "apple-silicon-full-os" }
      guard matching.count == 1, let target = matching.first, !target.name.isEmpty,
        !target.partitions.isEmpty, target.partitions.count <= 128
      else { throw NativeInspectionError.invalidMetadata }
      return target
    }

    func bounds(stubBytes: UInt64) throws -> (floor: UInt64, recommended: UInt64) {
      let target = try target()
      var root: UInt64 = 0
      for partition in target.partitions {
        root = try NativeInspectionMath.add(
          root, NativeInspectionMath.alignUp(Self.bytes(partition.size)))
      }
      let recommended =
        target.partitions.contains { $0.expand == true }
        ? try NativeInspectionMath.add(root, root) : root
      return (
        try NativeInspectionMath.add(stubBytes, root),
        try NativeInspectionMath.add(stubBytes, recommended)
      )
    }

    static func bytes(_ string: String) throws -> UInt64 {
      var value = string.uppercased().replacingOccurrences(of: " ", with: "")
      var base: Double = 1000
      if value.hasSuffix("IB") {
        base = 1024
        value.remove(at: value.index(value.endIndex, offsetBy: -2))
      }
      for (suffix, power) in [("TB", 4), ("GB", 3), ("MB", 2), ("KB", 1), ("B", 0)] {
        guard value.hasSuffix(suffix) else { continue }
        guard let number = Double(value.dropLast(suffix.count)), number.isFinite, number > 0 else {
          throw NativeInspectionError.invalidMetadata
        }
        let result = number * pow(base, Double(power))
        guard result.isFinite, result >= 1, result < Double(UInt64.max) else {
          throw NativeInspectionError.invalidMetadata
        }
        return UInt64(result)
      }
      throw NativeInspectionError.invalidMetadata
    }
  }

  enum NativeInspectionMath {
    static let unit: UInt64 = 1_048_576
    static func add(_ left: UInt64, _ right: UInt64) throws -> UInt64 {
      let sum = left.addingReportingOverflow(right)
      guard !sum.overflow else { throw NativeInspectionError.invalidLayout }
      return sum.partialValue
    }
    static func alignUp(_ value: UInt64) throws -> UInt64 {
      try add(value, unit - 1) / unit * unit
    }
    static func alignDown(_ value: UInt64) -> UInt64 { value / unit * unit }
  }

  /// One restore image, named by more than its version. macOS 27.2 (26B123)
  /// and 27.2.1 (26B131) report the same iBoot version but carry different
  /// DCP and SEP firmware, so a stub built from the wrong one would look
  /// supported. The stub stage checks all three before it writes anything.
  struct NativeFirmwarePin: Decodable, Equatable, Sendable {
    /// `BuildNumber` of the selected build identity.
    let build: String
    /// The image's whole size, as the server reports it.
    let sourceBytes: UInt64
    /// SHA-256 of the image's `BuildManifest.plist`, as `sha256:<hex>`.
    let manifestSHA256: String

    func validate(sourceURL: URL) throws {
      guard !build.isEmpty, build.utf8.count <= 16,
        build.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
        sourceBytes > 0, SHA256Digest(rawValue: manifestSHA256) != nil,
        sourceURL.lastPathComponent.hasSuffix("_" + build + "_Restore.ipsw")
      else { throw NativeFirmwareSelectionError.invalidSource }
    }
  }

  struct NativeInspectionHardware: Decodable, Sendable {
    let chipID: UInt64
    let bootVersion: String?
    let macOSVersion: String?
    let recoveryVersion: String?
    /// System Fallback Recovery's `SystemVersion.plist` `ProductVersion`
    /// ("Main firmware version"). Optional so existing JSON fixtures and
    /// callers without it keep decoding and using `macOSVersion`.
    let mainFirmwareVersion: String?

    init(
      chipID: UInt64,
      bootVersion: String?,
      macOSVersion: String?,
      recoveryVersion: String?,
      mainFirmwareVersion: String? = nil
    ) {
      self.chipID = chipID
      self.bootVersion = bootVersion
      self.macOSVersion = macOSVersion
      self.recoveryVersion = recoveryVersion
      self.mainFirmwareVersion = mainFirmwareVersion
    }

    /// The effective macOS version for firmware admission: the newer of the
    /// running macOS (`macOSVersion`) and the Mac's Main firmware version
    /// (`mainFirmwareVersion`, `/System/Volumes/iSCPreboot/SFR/current/SystemVersion.plist`).
    /// A Mac currently booted into an older macOS volume (for example macOS 15)
    /// whose system firmware and SFR are already 27.3 (26C60) satisfies a 27.2
    /// entry's macOS floor because its system firmware is already newer.
    func effectiveFirmwareMacOSVersion() -> String? {
      guard let running = macOSVersion, !running.isEmpty else {
        return mainFirmwareVersion.flatMap { $0.isEmpty ? nil : $0 }
      }
      guard let main = mainFirmwareVersion, !main.isEmpty else { return running }
      if (try? NativeInspectionPolicy.Version.atLeast(main, running)) == true {
        return main
      }
      return running
    }
  }

  struct NativeInspectionPolicy: Decodable, Sendable {
    struct Device: Decodable, Sendable {
      /// Hardware minimum: the oldest macOS that can boot this board.
      let minimum: String
      /// Fresh-install default floor, when higher than the hardware minimum.
      let defaultMinimum: String?
      let expert: Bool
      /// A qualified default may have a higher floor than an explicit override.
      let requiredDefaultBuild: String?
    }
    struct Firmware: Decodable, Sendable {
      let version: String
      let minimumMacOS: String
      let minimumBoot: String
      let minimumRecovery: String
      let expert: Bool
      let models: [String]?
      let sourceURL: String
      /// The exact restore image, when the version can't name it alone.
      let pin: NativeFirmwarePin?
    }
    let runtimeVersion: String
    let sourceSHA256: String
    let chipMinimum: [String: String]
    let devices: [String: Device]
    let firmware: [Firmware]
    let baselineMetadata: NativeInstallationMetadata

    static func sealed() throws -> Self {
      try JSONDecoder().decode(Self.self, from: Data(NativeInspectionPolicySource.json.utf8))
    }

    func supports(_ identifier: String, hardware: NativeInspectionHardware) -> Bool {
      guard identifier.hasPrefix("apple,"), let chip = chipMinimum[String(hardware.chipID)],
        !chip.isEmpty, let device = devices[String(identifier.dropFirst(6))]
      else { return false }
      return !device.expert
    }

    func hardwareMinimum(chip: String, device: Device) throws -> String {
      try Version.atLeast(chip, device.minimum) ? chip : device.minimum
    }

    func defaultMinimum(chip: String, device: Device) throws -> String {
      let floor = try hardwareMinimum(chip: chip, device: device)
      guard let required = device.defaultMinimum else { return floor }
      return try Version.atLeast(floor, required) ? floor : required
    }

    /// The qualified default macOS stub version for `model`, derived strictly
    /// from the signed qualification table (`requiredDefaultBuild` or
    /// explicitly board-listed `models` entries at or above `defaultMinimum`),
    /// or `nil` when the policy carries no board-specific qualification entry
    /// for `model`.
    ///
    /// Generic entries (`models == nil`) do not raise a board's qualified
    /// default unless the board is explicitly listed, so a future
    /// qualification bump updates both the default picker and background stub
    /// prefetch automatically with zero code edits.
    func qualifiedDefaultTargetVersion(
      for model: String, chip: String, device: Device, supportedFirmware: [String]? = nil
    ) throws -> String? {
      let defaultFloor = try defaultMinimum(chip: chip, device: device)
      if let required = device.requiredDefaultBuild,
        let entry = firmware.last(where: {
          $0.pin?.build == required && !$0.expert && ($0.models?.contains(model) ?? true)
            && (supportedFirmware?.contains($0.version) ?? true)
        })
      {
        return entry.version
      }
      var highest: String?
      for entry in firmware {
        guard !entry.expert, let models = entry.models, models.contains(model),
          supportedFirmware?.contains(entry.version) ?? true,
          try Version.atLeast(entry.version, defaultFloor)
        else { continue }
        if let current = highest {
          if try Version.atLeast(entry.version, current) { highest = entry.version }
        } else {
          highest = entry.version
        }
      }
      return highest
    }

    /// Highest non-expert macOS stub version explicitly qualified for any
    /// board in the signed policy table.
    var highestQualifiedFirmwareVersion: String? {
      var highest: String?
      for entry in firmware where !entry.expert && entry.models != nil {
        if let current = highest {
          if (try? Version.atLeast(entry.version, current)) == true {
            highest = entry.version
          }
        } else {
          highest = entry.version
        }
      }
      return highest
    }

    func stubBytes(
      _ identifier: String, hardware: NativeInspectionHardware,
      metadata: NativeInstallationMetadata, stubOverride: StubOverrideChoice? = nil
    ) throws -> UInt64 {
      let small: UInt64 = 2_499_805_184
      let large: UInt64 = 5_999_951_872
      let model = String(identifier.dropFirst(6))
      guard let chip = chipMinimum[String(hardware.chipID)],
        let device = devices[model]
      else { throw NativeInspectionError.invalidPolicy }
      // An override sizes the stub it installs. One that can't be chosen is
      // refused when the plan is made; size it like the default until then.
      if let stubOverride,
        let selection = try? NativeFirmwareSelection.choose(
          deviceIdentifier: identifier,
          facts: .init(deviceIdentifier: identifier, hardware: hardware), metadata: metadata,
          policy: self, stubOverride: stubOverride)
      {
        return selection.stubBytes
      }
      if try Version.atLeast(chip, "26.0") { return large }
      let minimum = try hardwareMinimum(chip: chip, device: device)
      let fallbackLarge = try {
        guard try Version.atLeast(defaultMinimum(chip: chip, device: device), "26.0") else {
          return false
        }
        return try !firmware.contains { entry in
          guard !entry.expert, entry.models?.contains(model) ?? true else { return false }
          return try Version.atLeast(entry.version, minimum)
            && !Version.atLeast(entry.version, "26.0")
        }
      }()
      guard let boot = hardware.bootVersion, let macOS = hardware.effectiveFirmwareMacOSVersion(),
        let recovery = hardware.recoveryVersion
      else { return fallbackLarge ? large : small }
      let target = try metadata.target()
      // Size what this Mac can boot today, as Reset and Update Boot Loader
      // revalidate (chooseForPreservedInstall). A fresh install below a
      // board's required default build is refused with the macOS update
      // prompt before this size is used.
      do {
        var selected: Firmware?
        for entry in firmware {
          if try Version.atLeast(entry.version, minimum),
            target.supportedFirmware?.contains(entry.version) ?? true,
            entry.models?.contains(model) ?? true,
            !entry.expert,
            try Version.bootAtLeast(boot, entry.minimumBoot),
            try Version.atLeast(macOS, entry.minimumMacOS),
            try Version.atLeast(recovery, entry.minimumRecovery)
          {
            selected = entry
          }
        }
        if let selected {
          return try Version.atLeast(selected.version, "26.0") ? large : small
        }
        return fallbackLarge ? large : small
      } catch NativeInspectionError.invalidFirmwareVersion {
        // Match the retained inspection contract for unreadable recovery
        // versions. Installation still independently admits usable firmware.
        return fallbackLarge ? large : small
      }
    }

    struct Version {
      private enum Part: Equatable {
        case number(Int)
        case text(String)
      }
      private let parts: [Part]
      init(_ value: String) throws {
        guard !value.isEmpty, value.utf8.count <= 128 else {
          throw NativeInspectionError.invalidFirmwareVersion
        }
        var parts = value.components(separatedBy: CharacterSet(charactersIn: "-,. "))
          .map { Int($0).map(Part.number) ?? .text($0) }
        if parts.count > 3, parts[parts.count - 2] == .text("beta") {
          guard case .number(let number) = parts[parts.count - 3], number > Int.min else {
            throw NativeInspectionError.invalidFirmwareVersion
          }
          parts[parts.count - 3] = .number(number - 1)
          parts[parts.count - 2] = .number(99)
        }
        self.parts = parts
      }
      /// Boot firmware versions are one numbered train whatever Apple calls
      /// the loader: macOS 27 reports `mBoot-20457.41.3` where older releases
      /// said `iBoot-…`, and the policy carries both. Compare the numbers
      /// only, so the name can never decide the result (`iBoot` sorts before
      /// `mBoot` as text).
      static func bootAtLeast(_ lhs: String, _ rhs: String) throws -> Bool {
        try atLeast(bootNumber(lhs), bootNumber(rhs))
      }

      static func bootNumber(_ value: String) throws -> String {
        var number = Substring(value)
        if let dash = value.firstIndex(of: "-"), value[..<dash].hasSuffix("Boot") {
          number = value[value.index(after: dash)...]
        }
        guard !number.isEmpty,
          number.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
            !$0.isEmpty && $0.utf8.count <= 9 && $0.utf8.allSatisfy { (48...57).contains($0) }
          })
        else { throw NativeInspectionError.invalidFirmwareVersion }
        return String(number)
      }

      static func atLeast(_ lhs: String, _ rhs: String) throws -> Bool {
        let left = try Version(lhs)
        let right = try Version(rhs)
        for (a, b) in zip(left.parts, right.parts) where a != b {
          switch (a, b) {
          case (.number(let a), .number(let b)): return a > b
          case (.text(let a), .text(let b)): return a > b
          default: throw NativeInspectionError.invalidFirmwareVersion
          }
        }
        return left.parts.count >= right.parts.count
      }
    }
  }
#endif
