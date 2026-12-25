import Foundation

/// A distribution's stable id. Its raw value is persisted in selections and
/// install records and starts every profile id, so it never changes. All
/// other facts live in its `DistributionDescriptor`.
public struct AuroraDistribution: RawRepresentable, Hashable, Codable, Identifiable, Sendable,
  CaseIterable, CustomStringConvertible
{
  public let rawValue: String

  /// Names a distribution for its descriptor. Decoding and
  /// `init?(rawValue:)` accept only ids in `DistributionRegistry.all`.
  public init(id: String) { rawValue = id }

  public init?(rawValue: String) {
    guard DistributionRegistry.all.contains(where: { $0.distribution.rawValue == rawValue })
    else { return nil }
    self.rawValue = rawValue
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    let value = try container.decode(String.self)
    guard let distribution = Self(rawValue: value) else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "Unknown distribution \(value)")
    }
    self = distribution
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }

  public static let fedora = Self(id: "fedora")
  public static let arch = Self(id: "arch")
  public static let nixos = Self(id: "nixos")
  public static let omarchy = Self(id: "omarchy")
  public static let debian = Self(id: "debian")
  public static let ubuntu = Self(id: "ubuntu")

  /// Every registered distribution, hidden ones included, in chooser order.
  public static var allCases: [Self] { DistributionRegistry.all.map(\.distribution) }
  public static var installable: [Self] { DistributionRegistry.installable.map(\.distribution) }

  public var id: String { rawValue }
  public var description: String { rawValue }
  public var descriptor: DistributionDescriptor? { DistributionRegistry.descriptor(for: self) }

  public var title: String { descriptor?.title ?? rawValue }
  /// The name on the chooser's tile, which names the base distribution.
  public var shortTitle: String { descriptor?.shortTitle ?? rawValue }
  public var supportsDesktop: Bool { descriptor?.supportsDesktop ?? false }
  /// The desktops this distribution offers, in the order the chooser shows
  /// them.
  public var availableDesktops: [AuroraDesktop] { descriptor?.desktops.map(\.desktop) ?? [] }
  /// The desktop preselected for a new installation. It is independent of
  /// the list order: Aurora Fedora Remix defaults to GNOME.
  public var defaultDesktop: AuroraDesktop { descriptor?.defaultDesktop ?? .minimal }
}

/// A desktop's stable id, the second half of a profile id. Its title and
/// preview live in its `DesktopDescriptor`.
public struct AuroraDesktop: RawRepresentable, Hashable, Codable, Identifiable, Sendable,
  CaseIterable, CustomStringConvertible
{
  public let rawValue: String

  /// Names a desktop for its descriptor. Decoding and `init?(rawValue:)`
  /// accept only desktops a registered distribution offers.
  public init(id: String) { rawValue = id }

  public init?(rawValue: String) {
    guard DistributionRegistry.desktops.contains(where: { $0.desktop.rawValue == rawValue })
    else { return nil }
    self.rawValue = rawValue
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    let value = try container.decode(String.self)
    guard let desktop = Self(rawValue: value) else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "Unknown desktop \(value)")
    }
    self = desktop
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }

  public static let kde = Self(id: "kde")
  public static let gnome = Self(id: "gnome")
  public static let minimal = Self(id: "minimal")
  public static let hyprland = Self(id: "hyprland")

  public static var allCases: [Self] { DistributionRegistry.desktops.map(\.desktop) }

  public var id: String { rawValue }
  public var description: String { rawValue }
  public var descriptor: DesktopDescriptor? { DistributionRegistry.desktop(for: self) }
  public var title: String {
    DistributionRegistry.desktops.first { $0.desktop == self }?.title ?? rawValue
  }
}

/// The profile is bound to a distinct signed catalog, payload and staging area.
/// Each distribution exposes only the desktops its signed profiles offer.
public struct AuroraInstallationSelection: Equatable, Codable, Sendable {
  public var distribution: AuroraDistribution
  public var desktop: AuroraDesktop

  public init(distribution: AuroraDistribution = .fedora, desktop: AuroraDesktop? = nil) {
    self.distribution = distribution
    self.desktop = desktop ?? distribution.defaultDesktop
  }

  /// A selection of a descriptor that need not be registered, as the chooser
  /// shows it.
  public init(_ descriptor: DistributionDescriptor, desktop: AuroraDesktop? = nil) {
    self.distribution = descriptor.distribution
    self.desktop = desktop ?? descriptor.defaultDesktop
  }

  public var effectiveDesktop: AuroraDesktop? {
    distribution.availableDesktops.contains(desktop) ? desktop : nil
  }
  public var profileID: String {
    Self.profileID(distribution, desktop)
  }
  /// `<distribution>-<desktop>`: the signed catalog's profile key and the
  /// `Release/Profiles/` directory name.
  public static func profileID(_ distribution: AuroraDistribution, _ desktop: AuroraDesktop)
    -> String
  {
    distribution.rawValue + "-" + desktop.rawValue
  }
  public var summary: String {
    distribution.title + " · " + desktop.title
  }
  public static var allProfileIDs: Set<String> {
    Set(DistributionRegistry.installable.flatMap(\.profileIDs))
  }

  /// Every profile this app knows, hidden ones included, for finishing or
  /// removing what an earlier version installed.
  static var knownProfileIDs: Set<String> {
    Set(DistributionRegistry.all.flatMap(\.profileIDs))
  }

  public mutating func selectDistribution(_ distribution: AuroraDistribution) {
    self.distribution = distribution
    if !distribution.availableDesktops.contains(desktop) {
      desktop = distribution.defaultDesktop
    }
  }

  /// Selects a descriptor's distribution, keeping the desktop if it offers
  /// it.
  public mutating func select(_ descriptor: DistributionDescriptor) {
    distribution = descriptor.distribution
    if descriptor.desktop(desktop) == nil {
      desktop = descriptor.defaultDesktop
    }
  }

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    let distribution = try values.decode(AuroraDistribution.self, forKey: .distribution)
    let desktop = try values.decode(AuroraDesktop.self, forKey: .desktop)
    guard distribution.availableDesktops.contains(desktop) else {
      throw DecodingError.dataCorruptedError(
        forKey: .desktop, in: values, debugDescription: "Unsupported distribution and desktop pair")
    }
    self.init(distribution: distribution, desktop: desktop)
  }

  public func requireMatchingProfile(_ profileID: String?) throws {
    guard effectiveDesktop != nil, profileID == self.profileID,
      AuroraDistribution.installable.contains(distribution)
    else {
      throw AuroraProfileError.selectionMismatch
    }
  }
}

public enum AuroraProfileError: LocalizedError {
  case selectionMismatch
  case unavailable(String)
  public var errorDescription: String? {
    switch self {
    case .selectionMismatch:
      "The release doesn’t match the system and desktop you chose. Nothing was installed."
    case .unavailable(let title):
      "This build doesn’t include \(title)."
    }
  }
}
