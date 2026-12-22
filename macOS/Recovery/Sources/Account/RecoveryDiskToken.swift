import Foundation

/// Finalization copies the Data volume's native disk token into this
/// installation's Preboot directory. Compare only the value the finalizer
/// validates so a different plist encoding does not invalidate the copy.
enum RecoveryDiskToken {
  static let fileName = "secureaccesstoken.plist"
  static let maximumBytes = 1 << 20

  static func value(in bytes: Data) -> Data? {
    guard !bytes.isEmpty, bytes.count <= maximumBytes,
      let dictionary = try? PropertyListSerialization.propertyList(from: bytes, format: nil)
        as? [String: Any],
      let value = dictionary["SecureAccessToken"] as? Data, !value.isEmpty
    else { return nil }
    return value
  }

  static func matches(
    database: URL, metadata: URL, read: (URL, Int) throws -> Data
  ) -> Bool {
    compare(database: database, metadata: metadata, read: read) == .match
  }

  enum Comparison: String { case match, different, unavailable }

  static func compare(
    database: URL, metadata: URL, read: (URL, Int) throws -> Data
  ) -> Comparison {
    guard
      let source = try? read(database.appendingPathComponent(fileName), maximumBytes),
      let original = value(in: source),
      let destination = try? read(metadata.appendingPathComponent(fileName), maximumBytes),
      let copy = value(in: destination)
    else { return .unavailable }
    return original == copy ? .match : .different
  }
}
