#if os(macOS)
  import Foundation

  /// What one release channel offers this Mac, as the channel menu shows it.
  ///
  /// Only a verified catalog can say "no release" or "not for this Mac": a
  /// channel whose catalog cannot be fetched or verified is `checkFailed`,
  /// never mistaken for an empty one.
  public enum ReleaseChannelAvailability: Equatable, Sendable {
    /// The verified catalog admits this Mac.
    case available
    /// The verified catalog admits no Mac at all.
    case noRelease
    /// Edge has no published, qualified Alpha yet. No other channel is substituted.
    case notPublished
    /// The verified catalog admits other Macs but not this one.
    case modelUnavailable(supportedDeviceIdentifiers: [String])
    /// The signed catalog explicitly disables this model.
    case modelPaused(deviceIdentifier: String)
    case checkFailed(ReleaseChannelCheckFailure)

    init(support: ValidatedSupportCatalog, deviceIdentifier: String) {
      if support.isDisabled(deviceIdentifier) {
        self = .modelPaused(deviceIdentifier: deviceIdentifier)
      } else {
        self.init(
          admittedDeviceIdentifiers: support.deviceIdentifiers, deviceIdentifier: deviceIdentifier)
      }
    }

    public init(admittedDeviceIdentifiers: [String], deviceIdentifier: String) {
      if admittedDeviceIdentifiers.isEmpty {
        self = .noRelease
      } else if admittedDeviceIdentifiers.contains(deviceIdentifier) {
        self = .available
      } else {
        self = .modelUnavailable(supportedDeviceIdentifiers: admittedDeviceIdentifiers)
      }
    }

    public init(checkError error: any Error) {
      if error as? InstallerReleaseConfigurationError == .edgeAlphaUnavailable {
        self = .notPublished
        return
      }
      self = .checkFailed(ReleaseChannelCheckFailure(error))
    }

    /// Whether choosing this channel can lead anywhere. A channel that could
    /// not be checked stays selectable, so choosing it retries.
    public var isSelectable: Bool {
      switch self {
      case .available, .checkFailed: true
      case .noRelease, .notPublished, .modelUnavailable, .modelPaused: false
      }
    }
  }

  public enum ReleaseChannelCheckFailure: Equatable, Sendable {
    /// The catalog could not be downloaded.
    case network
    /// A catalog arrived but failed its signature, format, or rollback check,
    /// or this app's own release configuration could not be read.
    case verification

    public init(_ error: any Error) {
      if error is URLError {
        self = .network
        return
      }
      switch error as? InstallerReleaseConfigurationError {
      case .unexpectedHTTPStatus, .catalogUnreachable, .catalogCertificateDateInvalid:
        self = .network
      default:
        self = .verification
      }
    }
  }

  /// What one profile's Edge catalog says about this Mac when choosing the
  /// default channel. Being listed makes Edge selectable on a Mac; being
  /// family-qualified (the Mac's chip family passed the Edge rows on a named
  /// machine) makes Edge its default.
  public struct EdgeCatalogCheck: Equatable, Sendable {
    public let availability: ReleaseChannelAvailability
    /// The verified catalog admits this Mac and lists it as family-qualified
    /// in `edgeQualification.devices`.
    public let qualifiesThisMac: Bool

    public init(availability: ReleaseChannelAvailability, qualifiesThisMac: Bool = false) {
      self.availability = availability
      self.qualifiesThisMac = availability == .available && qualifiesThisMac
    }
  }

  extension InstallerReleaseAssetCoordinator {
    /// Reads one profile's Edge catalog once and says both what it offers this
    /// Mac and whether this Mac is family-qualified. Read-only, like
    /// `availability`.
    public func edgeCheck(
      configuration: InstallerReleaseConfiguration,
      deviceIdentifier: String,
      validationTime: Date,
      previouslyAcceptedCatalog: AcceptedCatalogIdentity?
    ) async -> EdgeCatalogCheck {
      do {
        let catalog = try await verifiedCatalog(
          configuration: configuration,
          channel: .edge,
          validationTime: validationTime,
          previouslyAcceptedCatalog: previouslyAcceptedCatalog
        )
        return EdgeCatalogCheck(
          availability: ReleaseChannelAvailability(
            support: catalog.support,
            deviceIdentifier: deviceIdentifier
          ),
          qualifiesThisMac: ReleaseCatalogChannelPolicy.qualifiedDeviceIdentifiers(
            edgePayload: catalog.payload
          ).contains(deviceIdentifier)
        )
      } catch {
        return EdgeCatalogCheck(availability: ReleaseChannelAvailability(checkError: error))
      }
    }

    /// Reads one channel's signed catalog and says what it offers this Mac.
    /// Read-only: it checks the rollback floor but records nothing.
    public func availability(
      configuration: InstallerReleaseConfiguration,
      channel: ReleaseChannel,
      deviceIdentifier: String,
      validationTime: Date,
      previouslyAcceptedCatalog: AcceptedCatalogIdentity?
    ) async -> ReleaseChannelAvailability {
      do {
        let catalog = try await verifiedCatalog(
          configuration: configuration,
          channel: channel,
          validationTime: validationTime,
          previouslyAcceptedCatalog: previouslyAcceptedCatalog
        )
        return ReleaseChannelAvailability(
          support: catalog.support,
          deviceIdentifier: deviceIdentifier
        )
      } catch {
        return ReleaseChannelAvailability(checkError: error)
      }
    }
  }
#endif
