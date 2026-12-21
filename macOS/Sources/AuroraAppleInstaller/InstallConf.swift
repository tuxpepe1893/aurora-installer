import Foundation

public enum BootMode: String, Codable, Sendable {
  case dualBoot = "dual-boot"
  case singleBoot = "single-boot"
}

public enum InstallConfError: Error, Equatable, Sendable {
  case invalidLane
  case invalidAuthorizedKey
  case invalidKeyboard
  case invalidKeymap
  case documentTooLarge
  case invalidDocument
}

/// First-boot handover written to `omarchy/install.conf` on the target ESP
/// after the engine finishes. The signed payload zip is never modified.
/// The distributions' first-boot code reads this path, so the `omarchy`
/// directory name is a published contract and stays as is.
///
/// `authorized_key`, when present, is a single OpenSSH public key line
/// (`<type> <base64>[ <comment>]`, no options prefix) installed into the Linux
/// owner account's `~/.ssh/authorized_keys` during first boot. Documents
/// without it keep their three lines.
///
/// `keyboard`, when present, is macOS's keyboard layout (its input source ID,
/// such as `com.apple.keylayout.Belgian`): a Mac's keyboard doesn't tell
/// Linux its layout, so a first boot that asks for typing can start with the
/// one the owner uses. It follows `authorized_key` when both are present.
///
/// `keymap`, when present, is what that layout types on each key, so a first
/// boot can load it as the console's keymap whatever the layout is. Entries
/// are space-separated `KEYCODE:PLAIN,SHIFT,OPTION,SHIFT_OPTION`: a Linux
/// keycode, then the four levels' Unicode code points in hex, empty for none.
/// It follows `keyboard` when both are present.
///
/// `boot_mode`, when present, is `single-boot` or `dual-boot`, choosing the
/// install's boot mode. It follows `keymap` when both are present.
///
/// `stats`, when present, is whether the owner chose to share anonymous
/// statistics (`1` or `0`), so the first boot doesn't ask again. Without it
/// the first boot asks before it sends anything. It comes last.
///
/// The lines' own limits add up to more than `maximumBytes`, which bounds the
/// whole document: a bigger one is refused (`documentTooLarge`), and the app
/// then hands over without the keymap, which `keyboard` still names.
public struct InstallConf: Equatable, Sendable {
  public static let relativePath = "omarchy/install.conf"
  public static let directoryName = "omarchy"
  public static let fileName = "install.conf"
  public static let allowedLanes: Set<String> = ["stable", "rc", "testing", "edge"]
  public static let allowedAuthorizedKeyTypes: Set<String> = [
    "ssh-ed25519",
    "sk-ssh-ed25519@openssh.com",
    "ecdsa-sha2-nistp256",
    "ecdsa-sha2-nistp384",
    "ecdsa-sha2-nistp521",
    "sk-ecdsa-sha2-nistp256@openssh.com",
    "ssh-rsa",
  ]
  /// The largest document, here and in the helper's request.
  public static let maximumBytes = 4096
  /// Maximum UTF-8 byte length of a single `authorized_key` value.
  public static let maximumAuthorizedKeyBytes = 1024

  public let encrypt: Bool
  public let lane: String
  public let authorizedKey: String?
  public let keyboard: String?
  public let keymap: String?
  public let bootMode: BootMode
  public let sharesStats: Bool?

  public init(
    encrypt: Bool, lane: String, authorizedKey: String? = nil, keyboard: String? = nil,
    keymap: String? = nil, bootMode: BootMode = .dualBoot, sharesStats: Bool? = nil
  ) throws {
    guard Self.allowedLanes.contains(lane) else {
      throw InstallConfError.invalidLane
    }
    if let authorizedKey, !Self.isValidAuthorizedKey(authorizedKey) {
      throw InstallConfError.invalidAuthorizedKey
    }
    if let keyboard, !Self.isValidKeyboard(keyboard) {
      throw InstallConfError.invalidKeyboard
    }
    if let keymap, !Self.isValidKeymap(keymap) {
      throw InstallConfError.invalidKeymap
    }
    self.encrypt = encrypt
    self.lane = lane
    self.authorizedKey = authorizedKey
    self.keyboard = keyboard
    self.keymap = keymap
    self.bootMode = bootMode
    self.sharesStats = sharesStats
    guard serialized.utf8.count <= Self.maximumBytes else {
      throw InstallConfError.documentTooLarge
    }
  }

  /// A single-line OpenSSH public key without options: `<type> <base64>[ <comment>]`.
  public static func isValidAuthorizedKey(_ key: String) -> Bool {
    guard !key.isEmpty, key.utf8.count <= maximumAuthorizedKeyBytes else {
      return false
    }
    guard key.first != " ", key.last != " " else {
      return false
    }
    for scalar in key.unicodeScalars {
      if scalar.value < 0x20 || scalar.value == 0x7F {
        return false
      }
    }
    let parts = key.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
    guard parts.count >= 2 else {
      return false
    }
    let keyType = String(parts[0])
    let blobText = String(parts[1])
    guard allowedAuthorizedKeyTypes.contains(keyType),
      !blobText.isEmpty,
      blobText.wholeMatch(of: /[A-Za-z0-9+\/]+={0,2}/) != nil,
      let blob = Data(base64Encoded: blobText),
      blob.count > 4
    else {
      return false
    }
    let typeLength =
      (Int(blob[0]) << 24) | (Int(blob[1]) << 16) | (Int(blob[2]) << 8) | Int(blob[3])
    guard typeLength == keyType.utf8.count,
      blob.count > 4 + typeLength,
      blob[4..<(4 + typeLength)] == Data(keyType.utf8)
    else {
      return false
    }
    if parts.count == 3, parts[2].isEmpty {
      return false
    }
    return true
  }

  /// A reverse-DNS input source ID on one line: nothing a first boot could misread.
  public static func isValidKeyboard(_ id: String) -> Bool {
    id.utf8.count <= 128 && id.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]*/) != nil
  }

  /// Keycodes and hex code points only, at most 3072 bytes.
  public static func isValidKeymap(_ keymap: String) -> Bool {
    let entry = /[1-9][0-9]{0,2}:[0-9a-f]{0,4}(?:,[0-9a-f]{0,4}){3}/
    let entries = keymap.split(separator: " ", omittingEmptySubsequences: false)
    return keymap.utf8.count <= 3072 && entries.allSatisfy { $0.wholeMatch(of: entry) != nil }
  }

  public var serialized: String {
    var lines = ["format=1", "encrypt=\(encrypt ? "1" : "0")", "lane=\(lane)"]
    if let authorizedKey {
      lines.append("authorized_key=\(authorizedKey)")
    }
    if let keyboard {
      lines.append("keyboard=\(keyboard)")
    }
    if let keymap {
      lines.append("keymap=\(keymap)")
    }
    if bootMode != .dualBoot {
      lines.append("boot_mode=\(bootMode.rawValue)")
    }
    if let sharesStats {
      lines.append("stats=\(sharesStats ? "1" : "0")")
    }
    return lines.map { $0 + "\n" }.joined()
  }

  public var serializedData: Data {
    Data(serialized.utf8)
  }

  public static func parse(_ text: String) throws -> InstallConf {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
      .map(String.init)
    let body = lines.last == "" ? Array(lines.dropLast()) : lines
    guard body.count >= 3, body[0] == "format=1" else {
      throw InstallConfError.invalidDocument
    }
    let encrypt: Bool
    switch body[1] {
    case "encrypt=1":
      encrypt = true
    case "encrypt=0":
      encrypt = false
    default:
      throw InstallConfError.invalidDocument
    }
    guard body[2].hasPrefix("lane=") else {
      throw InstallConfError.invalidDocument
    }
    let lane = String(body[2].dropFirst("lane=".count))
    // The optional lines, each at most once and in this order.
    var rest = body.dropFirst(3)
    func optional(_ key: String) -> String? {
      guard let line = rest.first, line.hasPrefix(key + "=") else { return nil }
      rest = rest.dropFirst()
      return String(line.dropFirst(key.count + 1))
    }
    let authorizedKey = optional("authorized_key")
    let keyboard = optional("keyboard")
    let keymap = optional("keymap")
    let recordedMode = optional("boot_mode") ?? BootMode.dualBoot.rawValue
    let stats = optional("stats")
    guard rest.isEmpty, [nil, "0", "1"].contains(stats),
      let bootMode = BootMode(rawValue: recordedMode)
    else {
      throw InstallConfError.invalidDocument
    }
    do {
      return try InstallConf(
        encrypt: encrypt, lane: lane, authorizedKey: authorizedKey, keyboard: keyboard,
        keymap: keymap, bootMode: bootMode, sharesStats: stats.map { $0 == "1" })
    } catch let error as InstallConfError where error != .invalidLane {
      throw InstallConfError.invalidDocument
    }
  }

  public static func parse(_ data: Data) throws -> InstallConf {
    guard let text = String(data: data, encoding: .utf8) else {
      throw InstallConfError.invalidDocument
    }
    return try parse(text)
  }
}
