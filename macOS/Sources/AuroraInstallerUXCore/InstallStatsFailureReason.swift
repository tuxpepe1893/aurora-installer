/// Why an installation stopped, as one word from this fixed list. The
/// statistics service accepts these and nothing else, so an error's text, a
/// name or a path can never be part of a report.
enum InstallStatsFailureReason: String, CaseIterable, Codable, Sendable {
  // What the helper knows about the failure.
  case approvedSpaceChanged = "approved_space_changed"
  case diskLayoutChanged = "disk_layout_changed"
  case deviceUnsupported = "device_unsupported"
  case planIntegrity = "plan_integrity"
  case firmwarePreparation = "firmware_preparation"
  case recoveryPreparation = "recovery_preparation"
  case macOSUpdateRequired = "macos_update_required"
  case networkUnavailable = "network_unavailable"
  case startOverRequired = "start_over_required"
  case macOSSpaceRequired = "macos_space_required"
  case reinstallRequired = "reinstall_required"
  case bootLoaderUpdateRefused = "boot_loader_update_refused"
  case peripheralInputs = "peripheral_inputs"
  case apfsVerificationFailed = "apfs_verification_failed"
  case apfsResizeFailed = "apfs_resize_failed"
  case earlierInstallationPresent = "earlier_installation_present"

  // Stopped in the app, before the helper had anything to do.
  case download
  case handoff

  // The Mac restarted or the helper stopped in the middle.
  case interrupted

  // Otherwise, before the first disk change, the check the helper was on.
  case credentialValidation = "credential_validation"
  case helperImport = "helper_import"
  case recoveryTemplate = "recovery_template"
  case restoreHelperCheck = "restore_helper_check"
  case sourceOwner = "source_owner"
  case ownerDevice = "owner_device"
  case ownerSnapshot = "owner_snapshot"
  case ownerResolve = "owner_resolve"
  case ownerRecheck = "owner_recheck"
  case payloadPreflight = "payload_preflight"
  case apfsPreflight = "apfs_preflight"
  case stubFilesPreflight = "stub_files_preflight"
  case osPartitionsPreflight = "os_partitions_preflight"
  case payloadImagesPreflight = "payload_images_preflight"
  case espFilesPreflight = "esp_files_preflight"
  case finishingPreflight = "finishing_preflight"

  case other
}

#if os(macOS)
  import AuroraAppleInstallerTrustCore
  import Foundation

  extension InstallStatsFailureReason {
    /// `helperStep` is the last preparation step the helper reported.
    init(error: any Error, helperStep: String?) {
      if let failure = error as? InstallerPreSubmissionFailure {
        self = Self.beforeSubmission(failure.underlying) ?? .handoff
      } else if let reason = Self.beforeSubmission(error) {
        self = reason
      } else if error as? InstallerJobError == .interrupted {
        self = .interrupted
      } else if case .engineFailed(let notice) = error as? EngineXPCSubmissionError,
        let reason = Self(notice.reason) ?? (notice.diskUnchanged ? nil : .other)
      {
        self = reason
      } else {
        self = helperStep.flatMap(Self.init(rawValue:)) ?? .other
      }
    }

    private static func beforeSubmission(_ error: any Error) -> Self? {
      switch error {
      case is URLError: .networkUnavailable
      case let error as PayloadPrefetchError:
        switch error {
        case .meteredNetwork, .networkUnavailable: .networkUnavailable
        case .insufficientSpace: .macOSSpaceRequired
        case .capacityUnavailable, .cancelled, .failed: .download
        }
      default: nil
      }
    }

    private init?(_ reason: EngineFailureReason) {
      switch reason {
      case .unclassified: return nil
      case .approvedSpaceChanged: self = .approvedSpaceChanged
      case .diskLayoutChanged: self = .diskLayoutChanged
      case .deviceUnsupported: self = .deviceUnsupported
      case .planIntegrity: self = .planIntegrity
      case .firmwarePreparation: self = .firmwarePreparation
      case .recoveryPreparation: self = .recoveryPreparation
      case .macOSUpdateRequired: self = .macOSUpdateRequired
      case .networkUnavailable: self = .networkUnavailable
      case .startOverRequired: self = .startOverRequired
      case .macOSSpaceRequired: self = .macOSSpaceRequired
      case .reinstallRequired: self = .reinstallRequired
      case .bootLoaderUpdateRefused: self = .bootLoaderUpdateRefused
      case .peripheralInputs: self = .peripheralInputs
      case .apfsVerificationFailed: self = .apfsVerificationFailed
      case .apfsResizeFailed: self = .apfsResizeFailed
      case .earlierInstallationPresent: self = .earlierInstallationPresent
      }
    }
  }
#endif
