import Foundation

@main struct RecoveryDiskTokenCheck {
  enum FixtureFailure: Error { case unavailable }

  static func main() throws {
    let database = URL(fileURLWithPath: "/fixture/data/private/var/db/dslocal/nodes/Default")
    let metadata = URL(fileURLWithPath: "/fixture/preboot/group/var/db")
    let source = database.appendingPathComponent("secureaccesstoken.plist")
    let destination = metadata.appendingPathComponent("secureaccesstoken.plist")

    func matches(_ original: Data?, _ copy: Data?) -> Bool {
      RecoveryDiskToken.matches(database: database, metadata: metadata) { path, limit in
        precondition(limit == 1 << 20)
        precondition(path == source || path == destination)
        guard let data = path == source ? original : copy else { throw FixtureFailure.unavailable }
        return data
      }
    }

    func plist(_ values: Any, format: PropertyListSerialization.PropertyListFormat = .binary)
      throws -> Data
    {
      try PropertyListSerialization.data(fromPropertyList: values, format: format, options: 0)
    }

    let payload = Data([1, 2, 3])
    let current = try plist(["SecureAccessToken": payload])
    let serializedAgain = try plist(
      ["SecureAccessToken": payload, "Other": "metadata"], format: .xml)
    let stale = try plist(["SecureAccessToken": Data([1, 2, 4])])
    precondition(matches(current, current))
    precondition(matches(current, serializedAgain))
    precondition(!matches(current, stale))

    // An equally invalid pair cannot count as a match.
    let invalid: [Data?] = [
      nil, Data(), Data("invalid".utf8), try plist([payload]),
      try plist(["SecureAccessToken": Data()]), try plist(["Other": payload]),
      try plist(["SecureAccessToken": "text"]),
      try plist(["SecureAccessToken": Data(repeating: 1, count: 1 << 20)]),
    ]
    for bad in invalid {
      precondition(!matches(bad, current))
      precondition(!matches(current, bad))
      precondition(!matches(bad, bad))
    }
    print("PASS Recovery disk token: matched, reserialized, stale and invalid copies")
  }
}
