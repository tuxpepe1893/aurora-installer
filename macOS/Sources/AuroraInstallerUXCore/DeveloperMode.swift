#if os(macOS)
  import Foundation
  import AuroraAppleInstallerTrustCore

  /// Developer mode shows expert options that regular users never see.
  ///
  /// Command-D (Installation > Developer Mode) turns it on and off. It lasts
  /// for this launch only and is never saved, so a fresh launch always starts
  /// in the regular mode. While it is on, the window shows a "Developer mode"
  /// badge with a button that turns it off.
  ///
  /// All four release channels (Stable, Beta, Nightly, and Edge) are shown to
  /// everyone. Developer mode adds distributions that are not ready for
  /// everyone and the macOS stub override once the engine offers choices.
  /// It only chooses among channels and profiles already signed into this
  /// build, so it can never add a source the app was not built to trust.
  public final class DeveloperMode: @unchecked Sendable {
    public static let shared = DeveloperMode()

    private let lock = NSLock()
    private var on = false
    private var stub: StubOverrideChoice?
    private var mode: DeveloperInstallMode?
    private var customStubName: String?
    private var stage1Path: String?
    private var stage2Path: String?

    public init() {}

    public var isOn: Bool {
      get { lock.withLock { on } }
      set {
        lock.withLock {
          on = newValue
          if !newValue {
            stub = nil
            mode = nil
            customStubName = nil
            stage1Path = nil
            stage2Path = nil
          }
        }
      }
    }

    /// Whether any Developer setup override (stub, boot mode, stub name, or
    /// custom Stage 1/2) is active while Developer mode is on.
    public var hasActiveOverrides: Bool {
      lock.withLock {
        on
          && (stub != nil || mode != nil || customStubName != nil || stage1Path != nil
            || stage2Path != nil)
      }
    }

    /// The Developer boot mode chosen in Developer setup, or `nil` outside
    /// Developer mode.
    public var installMode: DeveloperInstallMode? {
      get { lock.withLock { on ? mode : nil } }
      set { lock.withLock { mode = on ? newValue : nil } }
    }

    /// Custom Startup Options stub name in Developer mode (defaults to
    /// "Aurora Developer" when a developer boot mode is active).
    public var stubName: String? {
      get { lock.withLock { on ? customStubName : nil } }
      set {
        lock.withLock {
          customStubName = on ? DeveloperStubLayout.sanitizedStubName(newValue) : nil
        }
      }
    }

    /// Custom Aura Stage 1 Mach-O boot object path in Developer mode, or
    /// `nil` to use the release's bundled Stage 1.
    public var customStage1Path: String? {
      get { lock.withLock { on ? stage1Path : nil } }
      set {
        lock.withLock {
          let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
          stage1Path = on && !trimmed.isEmpty ? trimmed : nil
        }
      }
    }

    /// Effective custom Stage 1 path: CLI `--stage1` wins, else Developer
    /// setup's choice.
    public var effectiveStage1Path: String? {
      Self.stage1Argument() ?? customStage1Path
    }

    /// `--stage1 PATH` or `--stage1=PATH`.
    public static func stage1Argument(
      _ arguments: [String] = CommandLine.arguments
    ) -> String? {
      for (index, argument) in arguments.enumerated() {
        if argument.hasPrefix("--stage1=") {
          let value = String(argument.dropFirst("--stage1=".count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
          return value.isEmpty ? nil : value
        }
        if argument == "--stage1", index + 1 < arguments.count {
          let value = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
          return value.isEmpty || value.hasPrefix("--") ? nil : value
        }
      }
      return nil
    }

    /// Custom Aura Stage 2 boot binary path in Developer mode, or `nil` to use
    /// the release's bundled Stage 2.
    public var customStage2Path: String? {
      get { lock.withLock { on ? stage2Path : nil } }
      set {
        lock.withLock {
          let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
          stage2Path = on && !trimmed.isEmpty ? trimmed : nil
        }
      }
    }

    /// Effective custom Stage 2 path: CLI `--stage2` wins, else Developer
    /// setup's choice.
    public var effectiveStage2Path: String? {
      Self.stage2Argument() ?? customStage2Path
    }

    /// `--stage2 PATH` or `--stage2=PATH`.
    public static func stage2Argument(
      _ arguments: [String] = CommandLine.arguments
    ) -> String? {
      for (index, argument) in arguments.enumerated() {
        if argument.hasPrefix("--stage2=") {
          let value = String(argument.dropFirst("--stage2=".count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
          return value.isEmpty ? nil : value
        }
        if argument == "--stage2", index + 1 < arguments.count {
          let value = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
          return value.isEmpty || value.hasPrefix("--") ? nil : value
        }
      }
      return nil
    }

    /// Effective developer boot mode: CLI flag (`--proxy`, `--chainload`,
    /// `--proxy-marker`) wins, else Developer setup's choice.
    public var effectiveInstallMode: DeveloperInstallMode? {
      Self.installModeArgument() ?? installMode
    }

    /// Effective developer stub name: `--stub-name` CLI argument, else
    /// Developer setup's name, else `"Aurora Developer"` when a developer mode
    /// is active.
    public var effectiveStubName: String? {
      if let cli = Self.stubNameArgument() { return cli }
      if let stubName { return stubName }
      return effectiveInstallMode != nil ? DeveloperStubLayout.defaultStubName : nil
    }

    /// `--proxy-marker` (install + `aura-proxy` ESP marker).
    /// `--proxy` and `--chainload` (no-Linux-root ESP-only partition layouts)
    /// stay private until their partition/payload executor lands.
    public static func installModeArgument(
      _ arguments: [String] = CommandLine.arguments
    ) -> DeveloperInstallMode? {
      if arguments.contains("--proxy-marker") { return .installWithProxyMarker }
      return nil
    }

    /// `--stub-name NAME` or `--stub-name=NAME`.
    public static func stubNameArgument(
      _ arguments: [String] = CommandLine.arguments
    ) -> String? {
      for (index, argument) in arguments.enumerated() {
        if argument.hasPrefix("--stub-name=") {
          return DeveloperStubLayout.sanitizedStubName(
            String(argument.dropFirst("--stub-name=".count)))
        }
        if argument == "--stub-name", index + 1 < arguments.count {
          let value = arguments[index + 1]
          return value.hasPrefix("--") ? nil : DeveloperStubLayout.sanitizedStubName(value)
        }
      }
      return nil
    }

    /// The stub picked instead of the qualified default, or `nil` for the
    /// default. Always `nil` outside Developer mode.
    public var stubOverride: StubOverrideChoice? {
      get { lock.withLock { on ? stub : nil } }
      set { lock.withLock { stub = on ? newValue : nil } }
    }

    /// The stub a fresh installation asks the engine for: `--stub-version`
    /// from the command line if given, which works whether or not Developer
    /// mode is on, else Developer setup's pick (`nil` outside
    /// Developer mode). A build is asked for by build, so it names one entry.
    public var requestedStubVersion: String? {
      Self.stubVersionArgument() ?? stubOverride.map { $0.build.isEmpty ? $0.version : $0.build }
    }

    /// `--stub-version VERSION-OR-BUILD` or `--stub-version=VERSION-OR-BUILD`.
    public static func stubVersionArgument(
      _ arguments: [String] = CommandLine.arguments
    ) -> String? {
      for (index, argument) in arguments.enumerated() {
        if argument.hasPrefix("--stub-version=") {
          let value = String(argument.dropFirst("--stub-version=".count))
          return value.isEmpty ? nil : value
        }
        if argument == "--stub-version", index + 1 < arguments.count {
          let value = arguments[index + 1]
          return value.isEmpty || value.hasPrefix("--") ? nil : value
        }
      }
      return nil
    }

    /// The channels everyone sees: Stable, Beta, Nightly, and Edge in menu order.
    public static let everyoneChannels: [ReleaseChannel] = ReleaseChannel.allCases

    public static func isDeveloperChannel(_ channel: ReleaseChannel) -> Bool {
      !everyoneChannels.contains(channel)
    }

    /// The Release channel menu's items in menu order: Stable, Beta, Nightly, Edge.
    public static func menuChannels(isOn: Bool, inUse: ReleaseChannel?) -> [ReleaseChannel] {
      ReleaseChannel.allCases.filter { isOn || !isDeveloperChannel($0) || $0 == inUse }
    }

    /// The channel choice to keep when Developer mode is turned off: a
    /// developer-only pick is dropped, so the profile's default applies again.
    public static func choiceAfterLeaving(_ stored: ReleaseChannel?) -> ReleaseChannel? {
      guard let stored, !isDeveloperChannel(stored) else { return nil }
      return stored
    }

    /// Distributions that only Developer mode offers, because they have no
    /// signed catalog for everyone yet: descriptors with `.developerOnly`
    /// availability.
    public static let developerOnlyDistributions = Set(
      DistributionRegistry.all.filter { $0.availability == .developerOnly }.map(\.distribution))

    /// The distributions the chooser shows.
    public static func distributions(isOn: Bool) -> [DistributionDescriptor] {
      DistributionRegistry.installable.filter { isOn || $0.availability != .developerOnly }
    }

    /// The selection to show when Developer mode is turned off: a
    /// developer-only distribution falls back to the default selection.
    public static func selectionAfterLeaving(
      _ selection: AuroraInstallationSelection
    ) -> AuroraInstallationSelection {
      developerOnlyDistributions.contains(selection.distribution)
        ? AuroraInstallationSelection() : selection
    }

    /// The Mac whose Edge support may make Edge the launch default. Edge is
    /// public, so any Mac listed in `edgeQualification.devices` qualifies
    /// regardless of Developer mode.
    public static func edgeDecidingDevice(_ deviceIdentifier: String?, isOn _: Bool) -> String? {
      deviceIdentifier
    }
  }

// StubOverrideChoice lives in the engine (AuroraAppleInstallerTrustCore,
// NativeStubOverride.swift), so the engine never depends on this module.
#endif
