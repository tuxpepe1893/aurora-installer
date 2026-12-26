#if os(macOS)
  import AuroraFirmware
  import Foundation

  enum NativeFirmwareSelectionError: Error, Equatable {
    case deviceChanged
    case unsupportedDevice
    case unavailableVersion
    case noCompatibleFirmware
    /// The release allows OS firmware for this Mac, but its boot firmware,
    /// macOS or recovery version is older than every such entry needs.
    /// Updating macOS to `version` makes the lowest of them installable.
    case macOSUpdateRequired(version: String)
    /// This Mac already runs the macOS the release needs, but its boot
    /// firmware or Recovery is older than the entry asks. Updating macOS to
    /// the same version would not help, so this names what is short.
    case firmwareBelowRelease(NativeFirmwareShortfall)
    case invalidSource
    /// The selected firmware comes only as an OTA update archive whose
    /// Recovery image patches an earlier one. Only whole-image update
    /// archives, such as macOS 14.8.3's, have a native decoder.
    case updateArchiveOnly(version: String)
    /// The restore image isn't the build the policy pins: its size,
    /// manifest or build number differs.
    case pinnedSourceMismatch(build: String)
    /// A developer's stub override names no entry this Mac may use, or one
    /// the release doesn't list.
    case stubOverride(NativeStubOverrideError)
  }

  /// Which minimum of a firmware entry this Mac missed, with both values.
  struct NativeFirmwareShortfall: Equatable, Sendable {
    enum Check: String, Equatable, Sendable {
      case boot = "boot firmware"
      case macOS
      case recovery = "Recovery"
    }
    let version: String
    let check: Check
    let detected: String
    let required: String

    var summary: String {
      "macOS \(version) needs \(check.rawValue) \(required) or later; this Mac has \(detected)."
    }
  }

  struct NativeFirmwareSelection: Equatable, Sendable {
    struct Facts: Sendable {
      let deviceIdentifier: String
      let hardware: NativeInspectionHardware

      static func live() throws -> Self {
        Self(
          deviceIdentifier: try AppleSiliconHostInspector().inspectIdentity().deviceIdentifier,
          hardware: try NativeInspectionHardware.live())
      }
    }

    let version: String
    let sourceURL: URL
    let stubBytes: UInt64
    /// Set when the policy names one exact build for this version.
    var pin: NativeFirmwarePin? = nil
    /// A Custom stub's build: the source's BuildManifest must name it.
    var expectedBuild: String? = nil
    /// Why this override may not start this Mac, for the plan's amber
    /// warning. Empty for a stub that meets every floor.
    var cautions: [String] = []

    /// The image the server offers must be the pinned one, byte count first:
    /// it is known before any member is read.
    func requirePinnedSource(bytes: Int) throws {
      guard let pin else { return }
      guard bytes >= 0, UInt64(bytes) == pin.sourceBytes else {
        throw NativeFirmwareSelectionError.pinnedSourceMismatch(build: pin.build)
      }
    }

    /// The selected manifest and build identity must be the pinned ones.
    func requirePinnedManifest(_ manifest: Data, buildNumber: String) throws {
      if let expectedBuild {
        guard buildNumber.caseInsensitiveCompare(expectedBuild) == .orderedSame else {
          throw NativeFirmwareSelectionError.pinnedSourceMismatch(build: expectedBuild)
        }
      }
      guard let pin else { return }
      guard SHA256Digest(hashing: manifest).rawValue == pin.manifestSHA256,
        buildNumber == pin.build
      else { throw NativeFirmwareSelectionError.pinnedSourceMismatch(build: pin.build) }
    }

    /// Unrestricted metadata used when resolving a board's qualified default
    /// stub directly from the signed policy table before a release catalog has
    /// been fetched (for example, speculative stub prefetch on app open).
    private static let unrestrictedMetadata: NativeInstallationMetadata = {
      let payload =
        #"{"os_list":[{"omarchy_target":"apple-silicon-full-os","#
        + #""default_os_name":"Aurora","partitions":[{"size":"1GiB"}]}]}"#
      return try! NativeInstallationMetadata(data: Data(payload.utf8))
    }()

    /// Resolves this board's qualified default stub directly from the signed
    /// policy table without waiting for a release catalog, using zero hardcoded
    /// macOS versions.
    static func chooseQualifiedDefault(
      deviceIdentifier: String, facts: Facts, policy: NativeInspectionPolicy
    ) throws -> Self {
      try choose(
        deviceIdentifier: deviceIdentifier, facts: facts, metadata: Self.unrestrictedMetadata,
        policy: policy, stubOverride: nil, enforceDeviceMinimum: true)
    }

    /// Execution requires usable versions. Inspection's conservative size
    /// fallback is intentionally not an installation admission rule.
    ///
    /// `stubOverride` (Developer mode or `--stub-version`) limits the choice
    /// to that one known entry. It still has to pass the same release and
    /// boot firmware, macOS and Recovery checks, and an override that names
    /// no entry for this Mac is refused, never made up. `nil` is the default
    /// choice, unchanged.
    static func choose(
      deviceIdentifier: String, facts: Facts, metadata: NativeInstallationMetadata,
      policy: NativeInspectionPolicy, stubOverride: StubOverrideChoice? = nil,
      enforceDeviceMinimum: Bool = true
    ) throws -> Self {
      guard facts.deviceIdentifier == deviceIdentifier else {
        throw NativeFirmwareSelectionError.deviceChanged
      }
      guard policy.supports(deviceIdentifier, hardware: facts.hardware),
        let chip = policy.chipMinimum[String(facts.hardware.chipID)],
        let device = policy.devices[String(deviceIdentifier.dropFirst(6))]
      else { throw NativeFirmwareSelectionError.unsupportedDevice }
      guard let boot = facts.hardware.bootVersion,
        let macOS = facts.hardware.effectiveFirmwareMacOSVersion(),
        let recovery = facts.hardware.recoveryVersion,
        !boot.isEmpty, !macOS.isEmpty, !recovery.isEmpty
      else { throw NativeFirmwareSelectionError.unavailableVersion }
      let target = try metadata.target()
      let minimum =
        stubOverride == nil && enforceDeviceMinimum
        ? try policy.defaultMinimum(chip: chip, device: device)
        : try policy.hardwareMinimum(chip: chip, device: device)
      if let stubOverride, let raw = stubOverride.sourceURL {
        // A Custom stub from Apple's restore images or full-installer
        // catalog. Only a stub older than this
        // chip's and board's minimum provably can't start this Mac; its
        // other floors aren't known before its manifest is read, so it is an
        // amber warning, never a refusal.
        guard let url = StubOverrideChoice.customSourceURL(raw), !stubOverride.build.isEmpty
        else { throw NativeFirmwareSelectionError.invalidSource }
        guard try NativeInspectionPolicy.Version.atLeast(stubOverride.version, minimum) else {
          throw NativeFirmwareSelectionError.stubOverride(
            .belowMinimum(requested: stubOverride.title, minimum: minimum))
        }
        return Self(
          version: stubOverride.version, sourceURL: url,
          stubBytes: try NativeInspectionPolicy.Version.atLeast(stubOverride.version, "26.0")
            ? 5_999_951_872 : 2_499_805_184,
          expectedBuild: stubOverride.build,
          cautions: [
            "\(stubOverride.title) is an unqualified build from Apple's "
              + (AppleRestoreImageIndex.restoreImageURL(raw) != nil
                ? "restore images" : "catalog") + ": its boot "
              + "firmware and Recovery floors are not checked before installing"
          ])
      }
      var selected: NativeInspectionPolicy.Firmware?
      var cautions = [String]()
      var lowest: NativeInspectionPolicy.Firmware?
      var shortfall: NativeFirmwareShortfall?
      var verdicts = [String]()
      var overrideKnown = false
      let model = String(deviceIdentifier.dropFirst(6))
      let overrideHasModelMatch: Bool = {
        guard let stubOverride else { return false }
        return policy.firmware.contains { entry in
          guard entry.stubChoice == stubOverride, !entry.expert,
            (try? NativeInspectionPolicy.Version.atLeast(entry.version, minimum)) == true
          else { return false }
          return entry.models?.contains(model) ?? true
        }
      }()
      let requiredDefaultBuild: String? = {
        guard enforceDeviceMinimum, stubOverride == nil, let required = device.requiredDefaultBuild,
          policy.firmware.contains(where: {
            $0.pin?.build == required && !$0.expert && ($0.models?.contains(model) ?? true)
              && (target.supportedFirmware?.contains($0.version) ?? true)
          })
        else { return nil }
        return required
      }()
      let qualifiedDefaultCap: String? =
        stubOverride == nil && enforceDeviceMinimum
        ? try policy.qualifiedDefaultTargetVersion(
          for: model, chip: chip, device: device, supportedFirmware: target.supportedFirmware)
        : nil
      // Preserve source order: the backend chooses the last compatible entry,
      // not the entry with the numerically highest version.
      for entry in policy.firmware {
        if let stubOverride {
          // An override is a bypass: it may name any stub the policy knows,
          // listed for this board or not. Only the chip's and board's
          // minimum (older firmware can't start this Mac at all) and the
          // entry's own boot firmware, macOS and Recovery floors below still
          // apply; the restore image must still carry this board's identity
          // and match its pin. When this board already has its own entry for
          // the requested build, keep that entry rather than letting another
          // board's entry for the same build overwrite it or add a duplicate
          // caution.
          guard entry.stubChoice == stubOverride,
            try NativeInspectionPolicy.Version.atLeast(entry.version, minimum),
            !entry.expert,
            !overrideHasModelMatch || (entry.models?.contains(model) ?? true)
          else { continue }
          overrideKnown = true
        }
        let withinDefaultCap: Bool
        if let qualifiedDefaultCap {
          withinDefaultCap = try NativeInspectionPolicy.Version.atLeast(
            qualifiedDefaultCap, entry.version)
        } else {
          withinDefaultCap = true
        }
        guard try NativeInspectionPolicy.Version.atLeast(entry.version, minimum),
          withinDefaultCap,
          stubOverride != nil || (target.supportedFirmware?.contains(entry.version) ?? true),
          stubOverride != nil
            || (entry.models?.contains(model) ?? true),
          !entry.expert,
          requiredDefaultBuild == nil || entry.pin?.build == requiredDefaultBuild
        else { continue }
        // The lowest version this Mac and release may use at all names the
        // macOS update that makes one installable, as the backend's message does.
        if try lowest.map({ try entry.isOlder(than: $0) }) ?? true { lowest = entry }
        let bootOK = try NativeInspectionPolicy.Version.bootAtLeast(boot, entry.minimumBoot)
        let macOSOK = try NativeInspectionPolicy.Version.atLeast(macOS, entry.minimumMacOS)
        let recoveryOK = try NativeInspectionPolicy.Version.atLeast(
          recovery, entry.minimumRecovery)
        let macOSLabel: String
        if let running = facts.hardware.macOSVersion, !running.isEmpty, running != macOS {
          macOSLabel = "\(macOS) (running macOS \(running))"
        } else {
          macOSLabel = macOS
        }
        verdicts.append(
          "Firmware \(entry.version)\(entry.pin.map { " (\($0.build))" } ?? ""): boot \(boot) >= "
            + "\(entry.minimumBoot) \(bootOK), macOS \(macOSLabel) >= \(entry.minimumMacOS) "
            + "\(macOSOK), Recovery \(recovery) >= \(entry.minimumRecovery) \(recoveryOK)")
        if bootOK, macOSOK, recoveryOK {
          selected = entry
        } else if stubOverride != nil {
          // Warn before block: a developer's pick that misses a floor is
          // installed after an amber warning, not refused.
          selected = entry
          cautions.append(
            "\(entry.stubChoice.title) wants boot firmware \(entry.minimumBoot), macOS "
              + "\(entry.minimumMacOS) and Recovery \(entry.minimumRecovery); this Mac has "
              + "\(boot), \(macOSLabel) and \(recovery), so it may not start")
        } else if macOSOK, try NativeInspectionPolicy.Version.atLeast(macOS, entry.version) {
          // This Mac already runs this entry's macOS, so updating to it can't
          // help: say which of its other minimums is short. Below the entry's
          // version, installing that macOS brings its firmware and Recovery.
          shortfall =
            bootOK
            ? NativeFirmwareShortfall(
              version: entry.version, check: .recovery, detected: recovery,
              required: entry.minimumRecovery)
            : NativeFirmwareShortfall(
              version: entry.version, check: .boot, detected: boot, required: entry.minimumBoot)
        }
      }
      if let stubOverride, lowest == nil {
        guard overrideKnown else {
          let known =
            (try? NativeStubOverride.bypassCandidates(
              deviceIdentifier: deviceIdentifier, hardware: facts.hardware, policy: policy)) ?? []
          throw NativeFirmwareSelectionError.stubOverride(
            .unknown(requested: stubOverride.title, known: known.map(\.title)))
        }
        throw NativeFirmwareSelectionError.stubOverride(.notInRelease(stubOverride.title))
      }
      guard let selected else {
        // Named once, only when nothing fits: each entry's three checks.
        if !verdicts.isEmpty {
          InstallerLog.error("No boot firmware fits this Mac. " + verdicts.joined(separator: "; "))
        }
        guard let lowest else { throw NativeFirmwareSelectionError.noCompatibleFirmware }
        // Only a Mac below the macOS an entry needs is told to update macOS.
        if let shortfall { throw NativeFirmwareSelectionError.firmwareBelowRelease(shortfall) }
        throw NativeFirmwareSelectionError.macOSUpdateRequired(version: lowest.version)
      }
      guard let components = URLComponents(string: selected.sourceURL),
        components.scheme == "https", components.host == "updates.cdn-apple.com",
        components.user == nil, components.password == nil, components.port == nil,
        components.query == nil, components.fragment == nil,
        !components.path.isEmpty, let url = components.url
      else { throw NativeFirmwareSelectionError.invalidSource }
      try selected.pin?.validate(sourceURL: url)
      return Self(
        version: selected.version, sourceURL: url,
        stubBytes: try NativeInspectionPolicy.Version.atLeast(selected.version, "26.0")
          ? 5_999_951_872 : 2_499_805_184,
        pin: selected.pin, cautions: cautions)
    }

    /// Firmware context for Reset, which preserves the existing stub rather
    /// than installing a new one. Keeps the normal selection whenever the host
    /// satisfies the board's current floor; when a raised fresh-install device
    /// floor would refuse Reset on an older macOS, falls back to the chip floor
    /// so existing installations remain resettable with the same stub size that
    /// inspection recorded.
    static func chooseForPreservedInstall(
      deviceIdentifier: String, facts: Facts, metadata: NativeInstallationMetadata,
      policy: NativeInspectionPolicy
    ) throws -> Self {
      do {
        return try choose(
          deviceIdentifier: deviceIdentifier, facts: facts, metadata: metadata, policy: policy)
      } catch NativeFirmwareSelectionError.macOSUpdateRequired,
        NativeFirmwareSelectionError.noCompatibleFirmware,
        NativeFirmwareSelectionError.firmwareBelowRelease
      {
        return try choose(
          deviceIdentifier: deviceIdentifier, facts: facts, metadata: metadata, policy: policy,
          enforceDeviceMinimum: false)
      }
    }
  }

  extension NativeInspectionPolicy.Firmware {
    fileprivate func isOlder(than other: Self) throws -> Bool {
      try !NativeInspectionPolicy.Version.atLeast(version, other.version)
    }
  }
#endif
