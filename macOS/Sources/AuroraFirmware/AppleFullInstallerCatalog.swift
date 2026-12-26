// SPDX-License-Identifier: MIT
import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// One full macOS installer Apple's Software Update catalog lists for a Mac.
public struct AppleFullInstaller: Equatable, Sendable {
  public let version: String
  public let build: String
  /// `https://swcdn.apple.com/.../InstallAssistant.pkg`
  public let packageURL: URL
  public let packageBytes: Int
  public let postDate: Date

  public init(version: String, build: String, packageURL: URL, packageBytes: Int, postDate: Date) {
    self.version = version
    self.build = build
    self.packageURL = packageURL
    self.packageBytes = packageBytes
    self.postDate = postDate
  }
}

/// Finds a full macOS installer by version or build in Apple's Software
/// Update catalog, for one board. Only Apple's catalog hosts are read, over
/// https, without redirects; the catalog and each product's distribution
/// file are size-capped. The board must be in the product's own
/// `supportedDeviceIDs` before its package is ever opened.
public enum AppleFullInstallerCatalog {
  /// Only a complete catalog search can establish that an installer is absent.
  public struct NoMatch: LocalizedError, CustomStringConvertible {
    let request: String
    public init(_ request: String) { self.request = request }
    public var description: String {
      "Apple's software catalog has no full macOS installer \(request) for this Mac."
    }
    public var errorDescription: String? { description }
  }

  /// Newest first. Apple names a merged catalog after every major it covers,
  /// and a newer one also lists the older installers; a name Apple doesn't
  /// serve yet answers 404 and the next one is tried.
  static let catalogs = [
    "28-27-26-15-14-13-12", "27-26-15-14-13-12", "26-15-14-13-12",
  ].map {
    "https://swscan.apple.com/content/catalogs/others/index-\($0)-10.16-10.15-10.14-10.13-10.12-"
      + "10.11-10.10-10.9-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog"
  }
  static let catalogCap = 64 << 20
  static let distributionCap = 1 << 20
  /// Distribution files read at once, and the whole lookup's time budget.
  static let fetchesInFlight = 6
  static let lookupBudget = Duration.seconds(120)

  /// An Apple Software Update host this resolver may read whole documents
  /// from.
  static func documentURL(_ raw: String) -> URL? {
    guard let parts = URLComponents(string: raw), parts.scheme == "https",
      parts.host == "swscan.apple.com" || parts.host == "swdist.apple.com",
      parts.port == nil, parts.user == nil, parts.password == nil, parts.query == nil,
      parts.fragment == nil, !parts.path.isEmpty
    else { return nil }
    return parts.url
  }

  /// The package location the range reader admits for a full installer.
  public static func packageURL(_ raw: String) -> URL? {
    guard let parts = URLComponents(string: raw), parts.scheme == "https",
      parts.host == "swcdn.apple.com", parts.port == nil, parts.user == nil,
      parts.password == nil, parts.query == nil, parts.fragment == nil,
      parts.path.hasPrefix("/content/downloads/"), parts.path.hasSuffix("/InstallAssistant.pkg")
    else { return nil }
    return parts.url
  }

  enum AppleFullInstallerInstallerMatch: Sendable {
    case found(AppleFullInstaller)
    case unreadable
  }

  struct Product: Sendable {
    let packageURL: URL
    let packageBytes: Int
    let distributionURL: URL
    let postDate: Date
  }

  /// `request` is a build (`25G342`, any case) or a version (`26.7.3`);
  /// `deviceClass` is the board's BuildManifest device class (`j413ap`).
  public static func resolve(_ request: String, deviceClass: String) async throws
    -> AppleFullInstaller
  {
    try await resolve(request, deviceClass: deviceClass, fetch: live)
  }

  /// One deadline covers the whole lookup, the catalog included. When it
  /// passes, every request still in flight is cancelled.
  static func resolve(
    _ request: String, deviceClass: String, budget: Duration = lookupBudget,
    fetch: @escaping @Sendable (URL, Int) async throws -> Data?
  ) async throws -> AppleFullInstaller {
    try await withThrowingTaskGroup(of: AppleFullInstaller?.self) { group in
      group.addTask { try await lookup(request, deviceClass: deviceClass, fetch: fetch) }
      group.addTask {
        try await Task.sleep(for: budget)
        return nil
      }
      defer { group.cancelAll() }
      guard let first = try await group.next(), let found = first else {
        throw RestoreFailure(
          "Apple's software catalog did not answer within \(budget.components.seconds) seconds. "
            + "Try again.")
      }
      return found
    }
  }

  static func lookup(
    _ request: String, deviceClass: String,
    fetch: @escaping @Sendable (URL, Int) async throws -> Data?
  ) async throws -> AppleFullInstaller {
    let wanted = request.trimmingCharacters(in: .whitespaces)
    try require(
      !wanted.isEmpty && wanted.utf8.count <= 32
        && wanted.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".") }),
      "A macOS version or build has only letters, digits and dots.")
    var catalog: Data?
    for raw in catalogs {
      guard let url = documentURL(raw) else { continue }
      if let data = try await fetch(url, catalogCap) {
        catalog = data
        break
      }
    }
    guard let catalog else {
      throw RestoreFailure("Apple's software catalog could not be read.")
    }
    let products = try Self.products(catalog)
    // Distribution files are small; read them a few at a time. One that
    // fails is counted, not fatal: an unrelated product must not hide the
    // one asked for. Cancellation still ends the lookup.
    var matches = [AppleFullInstallerInstallerMatch]()
    var unreadable = 0
    try await withThrowingTaskGroup(of: AppleFullInstallerInstallerMatch?.self) { group in
      var next = products.makeIterator()
      var running = 0
      func start() -> Bool {
        guard let product = next.next() else { return false }
        group.addTask {
          try Task.checkCancellation()
          do {
            guard let distribution = try await fetch(product.distributionURL, distributionCap),
              let facts = Self.facts(distribution)
            else { return AppleFullInstallerInstallerMatch.unreadable }
            let named =
              facts.build.caseInsensitiveCompare(wanted) == .orderedSame
              || facts.version == wanted
            guard named,
              facts.devices.contains(where: {
                $0.caseInsensitiveCompare(deviceClass) == .orderedSame
              })
            else { return nil }
            return .found(
              AppleFullInstaller(
                version: facts.version, build: facts.build, packageURL: product.packageURL,
                packageBytes: product.packageBytes, postDate: product.postDate))
          } catch is CancellationError {
            throw CancellationError()
          } catch {
            return AppleFullInstallerInstallerMatch.unreadable
          }
        }
        return true
      }
      while running < fetchesInFlight, start() { running += 1 }
      while let result = try await group.next() {
        running -= 1
        switch result {
        case .some(.found(let installer)): matches.append(.found(installer))
        case .some(.unreadable): unreadable += 1
        case .none: break
        }
        if start() { running += 1 }
      }
    }
    let found = matches.compactMap { match -> AppleFullInstaller? in
      if case .found(let installer) = match { return installer }
      return nil
    }
    guard let newest = found.max(by: { $0.postDate < $1.postDate }) else {
      if unreadable > 0 {
        throw RestoreFailure(
          "Apple's software catalog could not be checked completely (\(unreadable) of "
            + "\(products.count) installers unreadable), so macOS \(wanted) may still exist. "
            + "Try again.")
      }
      throw NoMatch(wanted)
    }
    return newest
  }

  static func products(_ catalog: Data) throws -> [Product] {
    guard
      let plist = try xmlPropertyList(catalog) as? [String: Any],
      let products = plist["Products"] as? [String: Any]
    else { throw RestoreFailure("Apple's software catalog is not readable.") }
    var out = [Product]()
    for case let product as [String: Any] in products.values {
      guard let packages = product["Packages"] as? [[String: Any]],
        let package = packages.first(where: {
          ($0["URL"] as? String)?.hasSuffix("/InstallAssistant.pkg") == true
        }),
        let raw = package["URL"] as? String, let url = packageURL(raw),
        let size = package["Size"] as? Int, size > 0,
        let distributions = product["Distributions"] as? [String: String],
        let distributionRaw = distributions["English"] ?? distributions.values.sorted().first,
        let distribution = documentURL(distributionRaw)
      else { continue }
      out.append(
        Product(
          packageURL: url, packageBytes: size, distributionURL: distribution,
          postDate: product["PostDate"] as? Date ?? .distantPast))
    }
    try require(out.count <= 512, "Apple's software catalog lists too many installers.")
    return out
  }

  /// BUILD and VERSION from the distribution's `auxinfo`, and its
  /// `supportedDeviceIDs` list.
  static func facts(_ distribution: Data) -> (version: String, build: String, devices: [String])? {
    guard let text = String(data: distribution, encoding: .utf8),
      let build = value(after: "<key>BUILD</key>", in: text),
      let version = value(after: "<key>VERSION</key>", in: text),
      let list = text.range(of: "supportedDeviceIDs = [")
    else { return nil }
    let tail = text[list.upperBound...]
    guard let end = tail.firstIndex(of: "]") else { return nil }
    let devices = tail[..<end].split(separator: ",").map {
      $0.trimmingCharacters(in: CharacterSet(charactersIn: " '\"\n\t"))
    }.filter { !$0.isEmpty }
    return (version, build, devices)
  }

  private static func value(after key: String, in text: String) -> String? {
    guard let at = text.range(of: key),
      let open = text.range(of: "<string>", range: at.upperBound..<text.endIndex),
      let close = text.range(of: "</string>", range: open.upperBound..<text.endIndex)
    else { return nil }
    let value = text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
    return value.isEmpty || value.utf8.count > 32 ? nil : value
  }

  /// A whole document, without redirects, up to `maximum` bytes; `nil` for
  /// a 404 (a catalog name Apple doesn't serve).
  static let live: @Sendable (URL, Int) async throws -> Data? = { url, maximum in
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    request.timeoutInterval = 30
    var missing = false
    let data = try await httpBytes(request, maximum: maximum) { response in
      if response.statusCode == 404 {
        missing = true
        return
      }
      try require(
        response.statusCode == 200, "Apple's software catalog answered \(response.statusCode).")
    }
    return missing ? nil : data
  }
}
