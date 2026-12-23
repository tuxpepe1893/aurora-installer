import Foundation

public enum APFSSnapshotConstraint: Equatable, Sendable {
  case timeMachine
  case other
}

public enum InstallerAllocationRecommendationError:
  Error, Equatable, Sendable
{
  case noEligibleCandidate
  case snapshotConstrained(APFSSnapshotConstraint)
  /// A free extent or resizable container exists, but the most it can give
  /// Aurora is below the install minimum.
  case insufficientSpace(requiredBytes: UInt64, availableBytes: UInt64)
}

/// The space the person chose on the Partitions screen. Planning then
/// considers only the matching inventory candidate, never another one.
public enum InstallerPlanTarget: Hashable, Sendable {
  /// The unallocated extent that starts at this offset.
  case freeSpace(offsetBytes: UInt64)
  /// Shrinking the APFS container with this partition identifier.
  case shrink(sourceIdentifier: String)

  public func matches(_ candidate: ValidatedEngineCandidate) -> Bool {
    switch self {
    case .freeSpace(let offset):
      candidate.kind == "free" && candidate.offsetBytes == offset
    case .shrink(let source):
      candidate.kind == "resize" && candidate.sourceIdentifier == source
    }
  }
}

public struct InstallerAllocationRecommendation:
  Equatable, Sendable
{
  public static let balancedTargetBytes: UInt64 = 137_438_953_472

  /// `minimumContainerBytes` follows live macOS usage and the layout digest
  /// does not cover it, so writes the installer does not account for in
  /// `reservedBytes` still lower the ceiling the engine checks at admission.
  /// A resize candidate withholds this share of what remains, up to the cap.
  static let resizeDriftMarginDivisor: UInt64 = 20
  static let maximumResizeDriftMarginBytes: UInt64 = 8_589_934_592

  public let candidate: ValidatedEngineCandidate
  /// The candidate's own smallest install, before any recommended size.
  let floorBytes: UInt64
  public let minimumBytes: UInt64
  public let maximumBytes: UInt64
  public let requestedLengthBytes: UInt64

  /// A preserved reinstall uses the exact approved extent. There is no
  /// allocation choice and no reservation deducted from an existing partition.
  public init(preserved candidate: ValidatedEngineCandidate) throws {
    guard candidate.kind == "reinstall", candidate.lengthBytes > 0,
      candidate.lengthBytes >= candidate.minimumInstallBytes,
      candidate.lengthBytes % NativePlanRequest.allocationUnitBytes == 0
    else { throw InstallerAllocationRecommendationError.noEligibleCandidate }
    self.candidate = candidate
    floorBytes = candidate.lengthBytes
    minimumBytes = candidate.lengthBytes
    maximumBytes = candidate.lengthBytes
    requestedLengthBytes = candidate.lengthBytes
  }

  public init(
    inventory: ValidatedEngineInventory,
    targetBytes: UInt64 = Self.balancedTargetBytes,
    reservedBytes: UInt64 = 0,
    target: InstallerPlanTarget? = nil,
    snapshotConstraint: () -> APFSSnapshotConstraint? = { nil }
  ) throws {
    let unit = NativePlanRequest.allocationUnitBytes
    // A chosen target is the only candidate considered: nothing falls back to
    // other space the person did not choose.
    let eligible = inventory.candidates.filter { target?.matches($0) ?? true }
    let ranked = eligible.compactMap { candidate -> Ranked? in
      var minimum = Self.alignUp(
        candidate.minimumInstallBytes,
        unit: unit
      )
      let maximum: UInt64
      if candidate.kind == "free" {
        // A free extent is fixed on the partition map: nothing recomputes it
        // between planning and execution, so it needs no reserve or margin.
        maximum = candidate.lengthBytes
      } else if candidate.kind == "resize",
        candidate.lengthBytes > candidate.minimumContainerBytes
      {
        let available = candidate.lengthBytes - candidate.minimumContainerBytes
        guard available > reservedBytes else {
          return nil
        }
        // The engine's hard container floor already protects macOS. A second
        // recommendation threshold can shrink the range as free space grows.
        let usable = available - reservedBytes
        let margin = min(
          usable / Self.resizeDriftMarginDivisor,
          Self.maximumResizeDriftMarginBytes
        )
        let marginCeiling = usable - margin
        // The doubled size becomes the minimum only when it stays below the
        // margin, so the divider keeps a range and the engine its drift room.
        if let recommended = candidate.recommendedInstallBytes {
          let alignedRecommended = Self.alignUp(recommended, unit: unit)
          if alignedRecommended < marginCeiling - (marginCeiling % unit) {
            minimum = alignedRecommended
          }
        }
        // The margin is best effort: on a tight disk keep what fits above the
        // partition floor rather than dropping a candidate the reserve allows.
        maximum = min(usable, max(marginCeiling, minimum))
      } else {
        return nil
      }

      let alignedMaximum = maximum - (maximum % unit)
      guard minimum <= alignedMaximum else {
        return nil
      }
      // A free extent is fixed: Aurora takes all of it, and there is no
      // size to choose.
      return Ranked(
        candidate: candidate,
        minimum: candidate.kind == "free" ? alignedMaximum : minimum,
        maximum: alignedMaximum
      )
    }.sorted { left, right in
      if left.candidate.kind != right.candidate.kind {
        return left.candidate.kind == "free"
      }
      if left.maximum != right.maximum {
        return left.maximum > right.maximum
      }
      return left.candidate.sourceIdentifier
        < right.candidate.sourceIdentifier
    }

    guard let selected = ranked.first else {
      // Existing installations require an explicit choice before any space
      // diagnosis; a chosen target is that choice.
      let explicitChoice = target.map { _ in !eligible.isEmpty }
      guard
        explicitChoice
          ?? !inventory.candidates.contains(where: {
            ["repair", "replace", "reinstall"].contains($0.kind)
          })
      else {
        throw InstallerAllocationRecommendationError.noEligibleCandidate
      }
      if let constraint = snapshotConstraint() {
        throw InstallerAllocationRecommendationError.snapshotConstrained(constraint)
      }
      if let shortfall = Self.largestShortfall(
        in: eligible, reservedBytes: reservedBytes
      ) {
        throw InstallerAllocationRecommendationError.insufficientSpace(
          requiredBytes: shortfall.required,
          availableBytes: shortfall.available
        )
      }
      throw InstallerAllocationRecommendationError.noEligibleCandidate
    }
    let alignedTarget = targetBytes - (targetBytes % unit)
    candidate = selected.candidate
    floorBytes = Self.alignUp(selected.candidate.minimumInstallBytes, unit: unit)
    minimumBytes = selected.minimum
    maximumBytes = selected.maximum
    requestedLengthBytes = min(
      selected.maximum,
      max(selected.minimum, alignedTarget)
    )
  }

  init(
    candidate: ValidatedEngineCandidate, floorBytes: UInt64, minimumBytes: UInt64,
    maximumBytes: UInt64, requestedLengthBytes: UInt64
  ) {
    self.candidate = candidate
    self.floorBytes = floorBytes
    self.minimumBytes = minimumBytes
    self.maximumBytes = maximumBytes
    self.requestedLengthBytes = requestedLengthBytes
  }

  /// This recommendation with its largest size lowered to `limit`, rounded
  /// down to the allocation unit. A recommended minimum gives way to the
  /// candidate's own; nil when even that doesn't fit.
  public func limited(toMaximumBytes limit: UInt64) -> Self? {
    let unit = NativePlanRequest.allocationUnitBytes
    let aligned = limit - limit % unit
    guard aligned < maximumBytes else { return self }
    guard aligned >= floorBytes else { return nil }
    let minimum = aligned >= minimumBytes ? minimumBytes : floorBytes
    return Self(
      candidate: candidate, floorBytes: floorBytes, minimumBytes: minimum,
      maximumBytes: aligned,
      requestedLengthBytes: max(minimum, min(requestedLengthBytes, aligned)))
  }

  /// The free or resize candidate that comes closest to the install minimum,
  /// measured the way the ranking above admits candidates. Nil when the
  /// inventory offers no such candidate at all.
  private static func largestShortfall(
    in candidates: [ValidatedEngineCandidate],
    reservedBytes: UInt64
  ) -> (required: UInt64, available: UInt64)? {
    let unit = NativePlanRequest.allocationUnitBytes
    return candidates.compactMap { candidate -> (UInt64, UInt64)? in
      let usable: UInt64
      var deficit: UInt64 = 0
      switch candidate.kind {
      case "free":
        usable = candidate.lengthBytes
      case "resize":
        let shrinkable =
          candidate.lengthBytes - min(candidate.lengthBytes, candidate.minimumContainerBytes)
        usable = shrinkable - min(shrinkable, reservedBytes)
        deficit = Self.saturatingAdd(
          candidate.minimumContainerBytes
            - min(candidate.minimumContainerBytes, candidate.lengthBytes),
          reservedBytes - min(reservedBytes, shrinkable))
      default:
        return nil
      }
      return (
        Self.saturatingAdd(alignUp(candidate.minimumInstallBytes, unit: unit), deficit),
        usable - (usable % unit)
      )
    }.min { ($0.0 - min($0.0, $0.1)) < ($1.0 - min($1.0, $1.1)) }
  }

  private static func saturatingAdd(_ left: UInt64, _ right: UInt64) -> UInt64 {
    let (result, overflow) = left.addingReportingOverflow(right)
    return overflow ? UInt64.max : result
  }

  static func alignUp(
    _ value: UInt64,
    unit: UInt64
  ) -> UInt64 {
    let remainder = value % unit
    guard remainder != 0 else {
      return value
    }
    let adjustment = unit - remainder
    let (result, overflow) = value.addingReportingOverflow(adjustment)
    return overflow ? UInt64.max : result
  }

  private struct Ranked {
    let candidate: ValidatedEngineCandidate
    let minimum: UInt64
    let maximum: UInt64
  }
}
