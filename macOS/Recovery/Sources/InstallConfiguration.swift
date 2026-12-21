import Foundation

enum InstallConfigurationError: Error, LocalizedError {
  case invalid
  var errorDescription: String? {
    "This installer is missing valid configuration for its target volume. Run the first installation step again."
  }
}

struct InstallConfiguration: Decodable {
  let schema: Int
  let volumeName: String
  let systemUUID: String
  let groupUUID: String
  let prebootUUID: String
  let espUUID: String
  let bootMode: String
  private let installBootMode: BootMode?
  var installationBootMode: BootMode { installBootMode ?? .dualBoot }
  let stage2Path: String
  let bootstrap: BootstrapAuthorization?
  let allowCustomBootArguments: Bool?
  /// Who signs Stage 2 when setup doesn't choose otherwise; Aurora when absent.
  let secureBootKeys: StartupKeyOwner?
  /// A lab install also trusts Aurora's lab key. Set only by lab tooling.
  let secureBootLabKey: Bool?
  /// Measured boot and attestation; absent writes no policy, which is off.
  let measuredBoot: Bool?
  /// Enforcing startup security; only ever an explicit opt-in.
  let secureBootEnforce: Bool?
  // Presentation only, from Stage 1. Each is optional and must be a string; a
  // value Recovery doesn't know is ignored, so a cosmetic hint never stops
  // setup. Absent keeps today's look.
  /// The appearance Stage 1 ran in: "dark" or "light".
  let appearance: String?
  /// The installer front end: "aurora" or "omarchy".
  let flavour: String?
  /// The installed system as people know it, such as "Fedora Remix".
  let distributionName: String?
  /// The release channel, such as "nightly"; the masthead shows it unless stable.
  let channel: String?

  /// The optional keys that only change how Recovery looks.
  static let presentationKeys: Set<String> = [
    "appearance", "flavour", "distributionName", "channel",
  ]

  static func decode(_ data: Data) throws -> InstallConfiguration {
    let keys: Set<String> = [
      "schema", "volumeName", "systemUUID", "groupUUID", "prebootUUID", "espUUID",
      "bootMode", "stage2Path", "bootstrap",
    ]
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      Set(object.keys).subtracting([
        "allowCustomBootArguments", "secureBootKeys", "secureBootLabKey", "measuredBoot",
        "secureBootEnforce", "installBootMode",
      ]).subtracting(presentationKeys) == keys
        && (object["allowCustomBootArguments"] == nil || object["allowCustomBootArguments"] is Bool)
        && (object["secureBootKeys"] == nil || object["secureBootKeys"] is String)
        && (object["secureBootLabKey"] == nil || object["secureBootLabKey"] is Bool)
        && (object["measuredBoot"] == nil || object["measuredBoot"] is Bool)
        && (object["secureBootEnforce"] == nil || object["secureBootEnforce"] is Bool)
        && (object["installBootMode"] == nil || object["installBootMode"] is String)
        && presentationKeys.allSatisfy({ object[$0] == nil || object[$0] is String })
    else { throw InstallConfigurationError.invalid }
    let config = try JSONDecoder().decode(Self.self, from: data)
    // An unpadded Stage 1 loads the standard Stage 2, and a padded one the confined one.
    guard config.schema == 2, let mode = AuraBootMode(recorded: config.bootMode),
      config.stage2Path == AuraStage1Format.stage2Path(executeWindow: mode == .macho),
      !config.volumeName.isEmpty, config.volumeName.count <= 80,
      !config.volumeName.utf8.contains(UInt8(ascii: "/")),
      config.volumeName.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
    else { throw InstallConfigurationError.invalid }
    for identifier in [config.systemUUID, config.groupUUID, config.prebootUUID, config.espUUID] {
      guard let uuid = UUID(uuidString: identifier), uuid.uuidString == identifier,
        identifier != "00000000-0000-0000-0000-000000000000"
      else { throw InstallConfigurationError.invalid }
    }
    if let bootstrap = config.bootstrap {
      guard let values = object["bootstrap"] as? [String: Any],
        Set(values.keys) == ["mode", "sourceSystemUUID", "sourceGroupUUID", "ownerUUIDs"],
        bootstrap.sourceGroupUUID != config.groupUUID,
        bootstrap.sourceSystemUUID != config.systemUUID
      else { throw InstallConfigurationError.invalid }
      try bootstrap.validate()
    }
    return config
  }

  /// The installed system's name for the pages' words. A chooser title in
  /// the "Aurora, based on …" form reads as its startup name, the same name
  /// a new startup volume gets ("Aurora Debian Testing"); every other name
  /// reads as given. A volume made before the startup names, or kept by a
  /// reset, still carries the chooser title, and the done page would say
  /// "Aurora, based on Debian testing is ready". Keep this table in step
  /// with each `DistributionDescriptor`'s `title` and `startupName`.
  static func systemDisplayName(_ name: String) -> String {
    let startupNames = [
      "Aurora, based on Debian testing": "Aurora Debian Testing",
      "Aurora, based on Ubuntu 26.04": "Aurora Ubuntu 26.04",
    ]
    return startupNames[name] ?? name
  }

  /// A short single-line name with no control characters, for the
  /// presentation names.
  static func isDisplayName(_ value: String, limit: Int) -> Bool {
    !value.isEmpty && value.count <= limit
      && value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
  }
}
