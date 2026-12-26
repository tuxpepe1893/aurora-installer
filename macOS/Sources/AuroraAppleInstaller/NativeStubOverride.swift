#if os(macOS)
  import AuroraFirmware
  import Foundation

  /// A macOS stub picked instead of the default the policy chooses for this
  /// Mac. It names one firmware entry the sealed policy lists, by version
  /// and build, whether or not the entry lists this board: it is a bypass of
  /// the qualified default. The engine never makes up an entry. The picked
  /// entry must still be at or above the chip's and board's minimum and pass
  /// its own boot firmware, macOS and Recovery minimums; its restore image
  /// must carry this board's identity and is checked against the entry's pin
  /// like any other.
  public struct StubOverrideChoice: Hashable, Sendable, Identifiable, Codable {
    /// The macOS version, for example "26.6".
    public let version: String
    /// The macOS build, for example "25G83". Empty only for an entry whose
    /// source names no build (an update archive).
    public let build: String
    /// Set only for a Custom stub the policy doesn't list: a public restore
    /// image on Apple's CDN (`https://updates.cdn-apple.com/.../*.ipsw`,
    /// from AppleRestoreImageIndex) or the full macOS installer Apple's
    /// Software Update catalog serves for this Mac
    /// (`https://swcdn.apple.com/.../InstallAssistant.pkg`). The engine
    /// still requires its BuildManifest to carry this board and this build.
    public let sourceURL: String?

    public init(version: String, build: String, sourceURL: String? = nil) {
      self.version = version
      self.build = build
      self.sourceURL = sourceURL
    }

    enum CodingKeys: String, CodingKey {
      case version, build
      case sourceURL = "source_url"
    }

    /// A Custom stub resolved from Apple's sources rather than the policy.
    public var isCustom: Bool { sourceURL != nil }

    public var id: String { version + " " + build }
    public var title: String { build.isEmpty ? "macOS \(version)" : "macOS \(version) (\(build))" }

    /// A version or build string that can be one of the policy's: short,
    /// ASCII letters, digits and dots.
    static func isWellFormed(_ value: String, allowsEmpty: Bool) -> Bool {
      (allowsEmpty || !value.isEmpty) && value.utf8.count <= 32
        && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".") }
    }

    var isWellFormed: Bool {
      Self.isWellFormed(version, allowsEmpty: false)
        && Self.isWellFormed(build, allowsEmpty: sourceURL == nil)
        && (sourceURL.map { Self.customSourceURL($0) != nil } ?? true)
    }

    /// Where a Custom stub may come from: a restore image on Apple's CDN or
    /// a full installer from Apple's Software Update catalog.
    static func customSourceURL(_ raw: String) -> URL? {
      AppleRestoreImageIndex.restoreImageURL(raw) ?? AppleFullInstallerCatalog.packageURL(raw)
    }
  }

  /// Why a requested stub override can't be used. Nothing is installed.
  public enum NativeStubOverrideError: Error, Equatable, Sendable {
    /// The request names no firmware entry the policy lists that this Mac
    /// can start.
    case unknown(requested: String, known: [String])
    /// The version names more than one entry for this Mac; name the build.
    case ambiguous(requested: String, builds: [String])
    /// The entry is known for this Mac, but the signed release doesn't list
    /// its version as firmware for its images.
    case notInRelease(String)
    /// Older than this Mac's chip and board can start at all.
    case belowMinimum(requested: String, minimum: String)

    public var message: String {
      switch self {
      case .unknown(let requested, let known):
        return "macOS stub \(requested) is not one this installer knows for this Mac’s chip. "
          + (known.isEmpty
            ? "The policy lists no stub for this Mac."
            : "Choose one of: \(known.joined(separator: ", ")).")
      case .ambiguous(let requested, let builds):
        return "macOS stub \(requested) names more than one build for this Mac. "
          + "Name the build instead: \(builds.joined(separator: ", "))."
      case .notInRelease(let title):
        return "This release doesn’t list \(title) as firmware for this Mac."
      case .belowMinimum(let requested, let minimum):
        return "\(requested) can’t start this Mac: it needs macOS \(minimum) or later."
      }
    }
  }

  extension NativeInspectionPolicy.Firmware {
    /// The build this entry installs: its pin's, else the one its restore
    /// image's file name carries. An update archive's name has none.
    var build: String { pin?.build ?? NativeStubOverride.build(inSourceURL: sourceURL) }

    var stubChoice: StubOverrideChoice { StubOverrideChoice(version: version, build: build) }
  }

  extension NativeFirmwareSelection {
    /// The policy entry this selection came from, as an override would name it.
    var stubChoice: StubOverrideChoice {
      StubOverrideChoice(
        version: version,
        build: pin?.build ?? NativeStubOverride.build(inSourceURL: sourceURL.absoluteString))
    }
  }

  /// One Custom stub lookup per session: every caller that asks while it
  /// runs, or after, gets the same result, so overlapping inspection and
  /// planning never publish different stubs.
  public final class CustomStubResolution: @unchecked Sendable {
    public let request: String
    private let resolve: @Sendable (String) async throws -> StubOverrideChoice
    private let lock = NSLock()
    private var task: Task<Result<StubOverrideChoice, any Error>, Never>?

    public init(
      request: String, resolve: @escaping @Sendable (String) async throws -> StubOverrideChoice
    ) {
      self.request = request
      self.resolve = resolve
    }

    public func value() async -> Result<StubOverrideChoice, any Error> {
      let running = lock.withLock { () -> Task<Result<StubOverrideChoice, any Error>, Never> in
        if let task { return task }
        let request = self.request
        let resolve = self.resolve
        let started = Task { () -> Result<StubOverrideChoice, any Error> in
          do { return .success(try await resolve(request)) } catch { return .failure(error) }
        }
        task = started
        return started
      }
      return await running.value
    }
  }

  /// Per-board stub policy derived from `NativeInspectionPolicy.sealed()`,
  /// shared by both the live Developer setup screen and the simulation preview.
  public struct BoardStubPolicy: Equatable, Sendable {
    /// Lowest macOS version this board (and its chip) can start.
    public let minimumVersion: String
    /// Compatible board-listed firmware entries in policy order.
    public let qualifiedChoices: [StubOverrideChoice]
    /// Qualified default stub for this board (last compatible listed entry).
    public let defaultChoice: StubOverrideChoice?
    /// Edge firmware choice when newer than `defaultChoice` and at or above
    /// `minimumVersion`.
    public let edgeChoice: StubOverrideChoice?
    /// Expected stub partition size in bytes for `defaultChoice`.
    public let defaultStubBytes: UInt64

    public var defaultStubSizeLabel: String {
      defaultStubBytes >= 5_000_000_000 ? "6.0 GB" : "2.5 GB"
    }
  }

  public enum NativeStubOverride {
    /// Derives the board's real stub policy (minimum macOS floor, qualified
    /// default, Edge candidate, and expected stub size) from the sealed policy.
    /// When `respectingHostFloors` is true and live host firmware facts can be
    /// read for the same board, entries whose boot/macOS/Recovery floors exceed
    /// the running host are excluded so the default matches `NativeFirmwareSelection`.
    public static func boardPolicy(
      for deviceIdentifier: String, respectingHostFloors: Bool = false
    ) -> BoardStubPolicy? {
      let liveHardware: NativeInspectionHardware? =
        if respectingHostFloors,
          let identity = try? AppleSiliconHostInspector().inspectIdentity(),
          identity.deviceIdentifier == deviceIdentifier,
          let hw = try? NativeInspectionHardware.live()
        {
          hw
        } else {
          nil
        }
      return boardPolicy(for: deviceIdentifier, hardware: liveHardware)
    }

    static func boardPolicy(
      for deviceIdentifier: String, hardware liveHardware: NativeInspectionHardware?,
      policy injectedPolicy: NativeInspectionPolicy? = nil
    ) -> BoardStubPolicy? {
      guard deviceIdentifier.hasPrefix("apple,"),
        let policy = injectedPolicy ?? (try? NativeInspectionPolicy.sealed())
      else { return nil }
      let model = String(deviceIdentifier.dropFirst(6))
      guard let device = policy.devices[model], !device.expert else { return nil }
      let chipMin = liveHardware.flatMap { policy.chipMinimum[String($0.chipID)] } ?? device.minimum
      guard
        let minimum = try? policy.hardwareMinimum(chip: chipMin, device: device),
        let defaultFloor = try? policy.defaultMinimum(chip: chipMin, device: device)
      else { return nil }
      let qualifiedCap = try? policy.qualifiedDefaultTargetVersion(
        for: model, chip: chipMin, device: device)
      let candidates = policy.firmware.filter { entry in
        guard !entry.expert,
          (try? NativeInspectionPolicy.Version.atLeast(entry.version, minimum)) == true
        else { return false }
        return true
      }
      let eligible = candidates.filter { entry in
        if let hw = liveHardware {
          guard let boot = hw.bootVersion, let macOS = hw.effectiveFirmwareMacOSVersion(),
            let recovery = hw.recoveryVersion,
            (try? NativeInspectionPolicy.Version.bootAtLeast(boot, entry.minimumBoot)) == true,
            (try? NativeInspectionPolicy.Version.atLeast(macOS, entry.minimumMacOS)) == true,
            (try? NativeInspectionPolicy.Version.atLeast(recovery, entry.minimumRecovery)) == true
          else { return false }
        }
        return true
      }
      let boardEntries = eligible.filter { $0.models?.contains(model) ?? true }
      var seen = Set<StubOverrideChoice>()
      let qualifiedChoices = boardEntries.map {
        StubOverrideChoice(version: $0.version, build: $0.build)
      }.filter { seen.insert($0).inserted }
      let requiredDefaultBuild: String? = {
        guard let required = device.requiredDefaultBuild,
          candidates.contains(where: {
            $0.pin?.build == required && ($0.models?.contains(model) ?? true)
          })
        else { return nil }
        return required
      }()
      // A host shortfall can leave older choices available for an explicit
      // override. Selecting Default sends no override, so never promise one
      // of those versions when the board's usual default is unavailable.
      let preferred =
        candidates.last { entry in
          guard entry.models?.contains(model) ?? true,
            requiredDefaultBuild == nil || entry.pin?.build == requiredDefaultBuild,
            (try? NativeInspectionPolicy.Version.atLeast(entry.version, defaultFloor)) == true
          else { return false }
          if let qualifiedCap {
            return (try? NativeInspectionPolicy.Version.atLeast(qualifiedCap, entry.version))
              == true
          }
          return true
        }?.stubChoice
      let defaultChoice = preferred.flatMap { qualifiedChoices.contains($0) ? $0 : nil }
      let latestQualified = policy.highestQualifiedFirmwareVersion
      let edgeEntry = eligible.last { entry in
        guard let latestQualified else { return false }
        return entry.version == latestQualified
          && (defaultChoice.map { $0.version != entry.version } ?? true)
      }
      let edgeChoice = edgeEntry.map {
        StubOverrideChoice(version: $0.version, build: $0.build)
      }
      let defaultVersion = defaultChoice?.version ?? defaultFloor
      let stubBytes: UInt64 =
        (try? NativeInspectionPolicy.Version.atLeast(defaultVersion, "26.0")) == true
        ? 5_999_951_872 : 2_499_805_184
      return BoardStubPolicy(
        minimumVersion: minimum, qualifiedChoices: qualifiedChoices,
        defaultChoice: defaultChoice, edgeChoice: edgeChoice,
        defaultStubBytes: stubBytes)
    }

    /// True when `requested` is a dotted numeric macOS version strictly below
    /// `deviceIdentifier`'s minimum supported macOS version. Build identifiers
    /// (containing letters, e.g. `"24D60"`) return false.
    public static func isVersionBelowMinimum(_ requested: String, deviceIdentifier: String) -> Bool
    {
      let trimmed = requested.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty,
        trimmed.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
        let policy = boardPolicy(for: deviceIdentifier),
        let ok = try? NativeInspectionPolicy.Version.atLeast(trimmed, policy.minimumVersion)
      else { return false }
      return !ok
    }

    /// True when `requested` is a dotted numeric macOS version strictly below
    /// `referenceVersion` (e.g. below the board's qualified default).
    public static func isVersionBelow(_ requested: String, reference referenceVersion: String)
      -> Bool
    {
      let trimmed = requested.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty,
        trimmed.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
        let ok = try? NativeInspectionPolicy.Version.atLeast(trimmed, referenceVersion)
      else { return false }
      return !ok
    }

    /// Every firmware entry this Mac may use at all: at or above its chip's
    /// and model's minimum, listed for its model, and not expert-only. The
    /// release and this Mac's own versions are checked when one is chosen.
    static func candidates(
      deviceIdentifier: String, hardware: NativeInspectionHardware, policy: NativeInspectionPolicy
    ) throws -> [StubOverrideChoice] {
      try knownEntries(deviceIdentifier: deviceIdentifier, hardware: hardware, policy: policy)
        .map(\.stubChoice)
    }

    /// The known entry a version or build names, as `--stub-version` and
    /// Developer setup ask for it. A build matches exactly (ignoring
    /// case); a version must name a single entry for this Mac.
    public static func resolve(_ requested: String, deviceIdentifier: String) throws
      -> StubOverrideChoice
    {
      try resolve(
        requested, deviceIdentifier: deviceIdentifier, hardware: NativeInspectionHardware.live(),
        policy: NativeInspectionPolicy.sealed())
    }

    static func resolve(
      _ requested: String, deviceIdentifier: String, hardware: NativeInspectionHardware,
      policy: NativeInspectionPolicy
    ) throws -> StubOverrideChoice {
      let known = try bypassCandidates(
        deviceIdentifier: deviceIdentifier, hardware: hardware, policy: policy)
      let wanted = requested.trimmingCharacters(in: .whitespaces)
      let byBuild = known.filter {
        !$0.build.isEmpty && $0.build.caseInsensitiveCompare(wanted) == .orderedSame
      }
      if let choice = byBuild.first { return choice }
      let byVersion = known.filter { $0.version == wanted }
      guard let choice = byVersion.first else {
        throw NativeStubOverrideError.unknown(requested: wanted, known: known.map(\.title))
      }
      guard byVersion.count > 1 else { return choice }
      // A version with several builds names the one this board's own entries
      // list. If none lists it, the last in policy order wins, as the engine
      // picks the last compatible entry: the general image after the
      // model-specific ones (27.2 is 26B123, not 26B7124 or 26B8125). The
      // warning line names the build either way.
      let listed = Set(
        try knownEntries(deviceIdentifier: deviceIdentifier, hardware: hardware, policy: policy)
          .map(\.stubChoice))
      let own = byVersion.filter { listed.contains($0) }
      guard own.count <= 1 else {
        throw NativeStubOverrideError.ambiguous(requested: wanted, builds: own.map(\.build))
      }
      return own.first ?? byVersion[byVersion.count - 1]
    }

    /// A Custom stub, only for a request the policy doesn't know. Apple's
    /// public restore images come first: they reach back to the first macOS
    /// each board shipped with (15.1 24B2083 for a J616s), where Apple's
    /// full-installer catalog starts much later. A version names its newest
    /// build for this board. Then the full-installer catalog. When neither
    /// has it, the refusal lists the nearest versions this board has. The
    /// chip and board minimum is checked when the stub is chosen.
    public static func customChoice(_ requested: String, deviceIdentifier: String) async throws
      -> StubOverrideChoice
    {
      try await customChoice(
        requested, deviceClass: String(deviceIdentifier.dropFirst(6)) + "ap",
        images: AppleRestoreImageIndex.images,
        catalog: { try await AppleFullInstallerCatalog.resolve($0, deviceClass: $1) })
    }

    static func customChoice(
      _ requested: String, deviceClass: String, images: [AppleRestoreImage],
      catalog: (String, String) async throws -> AppleFullInstaller
    ) async throws -> StubOverrideChoice {
      if let image = AppleRestoreImageIndex.resolve(
        requested, deviceClass: deviceClass, images: images)
      {
        return StubOverrideChoice(version: image.version, build: image.build, sourceURL: image.url)
      }
      do {
        let found = try await catalog(requested, deviceClass)
        return StubOverrideChoice(
          version: found.version, build: found.build, sourceURL: found.packageURL.absoluteString)
      } catch is AppleFullInstallerCatalog.NoMatch {
        let wanted = requested.trimmingCharacters(in: .whitespaces)
        let nearest = AppleRestoreImageIndex.nearest(
          wanted, deviceClass: deviceClass, images: images)
        throw RestoreFailure(
          "Apple has no macOS \(wanted) for this Mac, as a restore image or a full installer."
            + (nearest.isEmpty
              ? ""
              : " Versions this Mac can use include \(nearest.joined(separator: ", ")).")
        )
      }
    }

    /// The stub this Mac gets with no override, for the release's signed
    /// metadata; `nil` when none fits this Mac.
    public static func defaultChoice(
      deviceIdentifier: String, metadata: StagedInstallerArtifact
    ) -> StubOverrideChoice? {
      guard let facts = try? NativeFirmwareSelection.Facts.live(),
        let installation = try? NativeInstallationMetadata.authenticated(metadata),
        let policy = try? NativeInspectionPolicy.sealed(),
        let selection = try? NativeFirmwareSelection.choose(
          deviceIdentifier: deviceIdentifier, facts: facts, metadata: installation, policy: policy)
      else { return nil }
      return selection.stubChoice
    }

    /// What the Developer setup screen shows for a typed stub before the
    /// owner continues: the stub it resolves to, a refusal (only for a stub
    /// that provably can't start this Mac, or one nobody serves), or an
    /// amber caution that needs an explicit confirm.
    public struct StubCheck: Equatable, Sendable {
      public let choice: StubOverrideChoice?
      public let refusal: String?
      public let caution: String?
      /// True when the pick isn't the qualified default: the owner confirms.
      public let needsConfirm: Bool
    }

    /// Resolves `requested` as `--stub-version` would (policy first, then
    /// Apple's catalog) and checks it against this Mac's chip and board
    /// minimum and floors.
    public static func check(
      _ requested: String, deviceIdentifier: String, metadata: StagedInstallerArtifact
    ) async -> StubCheck {
      let choice: StubOverrideChoice
      do {
        choice = try resolve(requested, deviceIdentifier: deviceIdentifier)
      } catch NativeStubOverrideError.unknown {
        do {
          choice = try await customChoice(requested, deviceIdentifier: deviceIdentifier)
        } catch {
          return StubCheck(
            choice: nil, refusal: (error as? LocalizedError)?.errorDescription ?? "\(error)",
            caution: nil, needsConfirm: false)
        }
      } catch {
        return StubCheck(
          choice: nil,
          refusal: (error as? NativeStubOverrideError)?.message ?? "\(error)",
          caution: nil, needsConfirm: false)
      }
      let standard = defaultChoice(deviceIdentifier: deviceIdentifier, metadata: metadata)
      if let standard, standard == choice {
        return StubCheck(choice: choice, refusal: nil, caution: nil, needsConfirm: false)
      }
      guard let facts = try? NativeFirmwareSelection.Facts.live(),
        let installation = try? NativeInstallationMetadata.authenticated(metadata),
        let policy = try? NativeInspectionPolicy.sealed()
      else {
        return StubCheck(
          choice: choice, refusal: "This Mac’s firmware versions can’t be read.", caution: nil,
          needsConfirm: false)
      }
      do {
        let selection = try NativeFirmwareSelection.choose(
          deviceIdentifier: deviceIdentifier, facts: facts, metadata: installation,
          policy: policy, stubOverride: choice)
        let qualified = isListedForThisBoard(choice, deviceIdentifier: deviceIdentifier)
        let lines =
          (qualified ? [] : ["\(choice.title) is not qualified for this Mac"])
          + selection.cautions
        return StubCheck(
          choice: choice, refusal: nil,
          caution: lines.isEmpty ? nil : lines.joined(separator: "; "), needsConfirm: true)
      } catch let error as NativeFirmwareSelectionError {
        if case .stubOverride(let refusal) = error {
          return StubCheck(
            choice: choice, refusal: refusal.message, caution: nil, needsConfirm: false)
        }
        return StubCheck(choice: choice, refusal: "\(error)", caution: nil, needsConfirm: false)
      } catch {
        return StubCheck(choice: choice, refusal: "\(error)", caution: nil, needsConfirm: false)
      }
    }

    /// Why an override may not start this Mac (its missed floors, or that a
    /// Custom stub's floors aren't checked), for the amber warning.
    public static func cautions(
      for choice: StubOverrideChoice, deviceIdentifier: String, metadata: StagedInstallerArtifact
    ) -> [String] {
      guard let facts = try? NativeFirmwareSelection.Facts.live(),
        let installation = try? NativeInstallationMetadata.authenticated(metadata),
        let policy = try? NativeInspectionPolicy.sealed(),
        let selection = try? NativeFirmwareSelection.choose(
          deviceIdentifier: deviceIdentifier, facts: facts, metadata: installation,
          policy: policy, stubOverride: choice)
      else { return [] }
      return selection.cautions
    }

    /// The one line the install log and the plan show while an override is
    /// in effect. `qualified` is false when the policy doesn't list the stub
    /// for this board at all.
    public static func warning(
      chosen: StubOverrideChoice, default standard: StubOverrideChoice?, qualified: Bool = true
    ) -> String {
      "macOS stub override: \(describe(chosen)) instead of the default "
        + (standard.map(describe) ?? "(none fits this Mac)")
        + (qualified
          ? "; this combination is untested"
          : "; this stub is not qualified for this Mac, use it at your own risk")
    }

    /// Whether the sealed policy lists `choice` for this board itself, as
    /// opposed to a stub the bypass reaches on another board's entry.
    public static func isListedForThisBoard(_ choice: StubOverrideChoice, deviceIdentifier: String)
      -> Bool
    {
      guard let hardware = try? NativeInspectionHardware.live(),
        let policy = try? NativeInspectionPolicy.sealed(),
        let known = try? knownEntries(
          deviceIdentifier: deviceIdentifier, hardware: hardware, policy: policy)
      else { return false }
      return known.contains { $0.stubChoice == choice }
    }

    private static func describe(_ choice: StubOverrideChoice) -> String {
      choice.build.isEmpty ? choice.version : "\(choice.version) (\(choice.build))"
    }

    /// Every stub an override may name on this Mac: each entry the policy
    /// knows at or above the chip's and board's minimum, listed for this
    /// board or not, in policy order, one per version and build.
    static func bypassCandidates(
      deviceIdentifier: String, hardware: NativeInspectionHardware, policy: NativeInspectionPolicy
    ) throws -> [StubOverrideChoice] {
      var seen = Set<StubOverrideChoice>()
      return try knownEntries(
        deviceIdentifier: deviceIdentifier, hardware: hardware, policy: policy, anyBoard: true
      )
      .map(\.stubChoice).filter { seen.insert($0).inserted }
    }

    static func knownEntries(
      deviceIdentifier: String, hardware: NativeInspectionHardware, policy: NativeInspectionPolicy,
      anyBoard: Bool = false
    ) throws -> [NativeInspectionPolicy.Firmware] {
      guard policy.supports(deviceIdentifier, hardware: hardware),
        let chip = policy.chipMinimum[String(hardware.chipID)],
        let device = policy.devices[String(deviceIdentifier.dropFirst(6))]
      else { throw NativeFirmwareSelectionError.unsupportedDevice }
      let minimum = try policy.hardwareMinimum(chip: chip, device: device)
      let model = String(deviceIdentifier.dropFirst(6))
      return try policy.firmware.filter {
        try NativeInspectionPolicy.Version.atLeast($0.version, minimum)
          && (anyBoard || ($0.models?.contains(model) ?? true)) && !$0.expert
      }
    }

    /// `UniversalMac_26.6.2_25G83_Restore.ipsw` names build 25G83.
    static func build(inSourceURL sourceURL: String) -> String {
      let name = sourceURL.split(separator: "/").last.map(String.init) ?? ""
      let parts = name.split(separator: "_")
      guard parts.count >= 4, name.hasSuffix("_Restore.ipsw") else { return "" }
      let build = String(parts[parts.count - 2])
      return StubOverrideChoice.isWellFormed(build, allowsEmpty: false) ? build : ""
    }
  }
#endif
