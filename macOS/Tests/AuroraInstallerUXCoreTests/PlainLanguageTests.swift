#if os(macOS)
  import Foundation
  import XCTest

  @testable import AuroraAppleInstallerTrustCore
  @testable import AuroraInstallerUXCore

  final class PlainLanguageTests: XCTestCase {
    func testAMessageShowsOneSentencePerLineAndKeepsEveryWord() {
      let detail =
        "macOS stub 27.2 is not one this Mac’s policy knows. Choose one of: macOS 13.5 (22G74). The disk wasn’t changed."
      XCTAssertEqual(
        PlainLanguage.messageLines(detail),
        [
          "macOS stub 27.2 is not one this Mac’s policy knows.",
          "Choose one of: macOS 13.5 (22G74).", "The disk wasn’t changed.",
        ])
      XCTAssertEqual(PlainLanguage.messageLines(detail).joined(separator: " "), detail)
      XCTAssertEqual(
        PlainLanguage.messageLines(
          "Install any update in Software Update. If there’s none, reinstall macOS 13.5 from Recovery."
        ),
        [
          "Install any update in Software Update.",
          "If there’s none, reinstall macOS 13.5 from Recovery.",
        ])
      // Version numbers, a lowercase continuation and one sentence stay whole.
      XCTAssertEqual(
        PlainLanguage.messageLines("Free up 3.7 GB, then try again."),
        ["Free up 3.7 GB, then try again."])
      XCTAssertEqual(
        PlainLanguage.messageLines("Update to 26.6.2. macOS keeps your files."),
        ["Update to 26.6.2. macOS keeps your files."])
      XCTAssertEqual(PlainLanguage.messageLines(""), [])
    }

    func testCheckAgainIsOfferedOnlyWhereItCanEndDifferently() {
      XCTAssertTrue(
        PlainLanguage.checkAgainCanHelp(
          FailureDisplay(headline: "macOS needs more free space", plainDetail: "Free up space.")))
      XCTAssertFalse(
        PlainLanguage.checkAgainCanHelp(
          FailureDisplay(
            headline: PlainLanguage.stubOverrideRefusedHeadline, plainDetail: "Not known.")))
      XCTAssertFalse(
        PlainLanguage.checkAgainCanHelp(
          FailureDisplay(
            headline: "This Mac isn’t supported yet", plainDetail: "Not yet.",
            isBlockedModel: true)))
    }

    func testAnUnfinishedResizeIsShownInItsOwnWordsWithTheWayOut() {
      func page(free: UInt64) -> [String] {
        let error = NativeInspectionError.containerSmallerThanPartition(
          partition: "disk0s2", partitionBytes: 1_995_165_736_960,
          containerBytes: 1_887_791_554_560, freeBytes: free)
        return PlainLanguage.messageLines(PlainLanguage.diskCheckFailure(error))
      }
      var lines = [
        "An earlier resize of this disk hasn’t finished, for example a shrink that was interrupted.",
        "Nothing is lost: macOS and your files are intact, and this check changed nothing.",
        "If a resize is still running, let it finish and choose Check again.",
        "If it’s stuck or was interrupted, restart this Mac and open the installer again.",
        "If this page comes back, end the resize in Terminal: run sudo diskutil apfs resizeContainer disk0s2 1888865296384 and enter your password.",
        "You can select and copy the command in Details.",
        "When it finishes, choose Check again.",
        "If the installer still stops, save the Installer Log (Command-L) and share it on GitHub Issues.",
      ]
      XCTAssertEqual(page(free: 200_000_000_000), lines)
      // Where macOS would refuse the command, everything about it goes.
      lines.removeSubrange(4...6)
      XCTAssertEqual(page(free: 50_000_000_000), lines)
      // An error without a way out of its own is named, as before.
      XCTAssertEqual(
        PlainLanguage.diskCheckFailure(NativeInspectionError.invalidLayout),
        "The disk compatibility check failed. Installation is unavailable. Details: invalidLayout")
    }

    func testDiskAccountingPreservesOtherStorageAndNamesTheActualAllocationSource() {
      let billion: UInt64 = 1_000_000_000
      for (source, macOS, other, free) in [
        (PlanAllocationSource.macOSResize, 350, 300, 300),
        (.otherContainerResize, 400, 250, 300),
        (.freeExtent, 400, 300, 250),
      ] {
        let plan = PlanDisplay(
          diskTotalBytes: 1000 * billion, auroraBytes: 50 * billion,
          bindingDigest: "geometry", minimumBytes: 20 * billion, maximumBytes: 100 * billion,
          macOSFreeBeforeAllocationBytes: 50 * billion, allocationSource: source,
          baselineMacOSBytes: 400 * billion, otherAllocatedBytes: 300 * billion)
        XCTAssertEqual(plan.macOSBytes(for: 50 * billion), UInt64(macOS) * billion)
        XCTAssertEqual(plan.otherAllocatedBytes(for: 50 * billion), UInt64(other) * billion)
        XCTAssertEqual(plan.unallocatedBytes(for: 50 * billion), UInt64(free) * billion)
        XCTAssertEqual(
          plan.macOSBytes(for: plan.auroraBytes) + plan.otherAllocatedBytes(for: plan.auroraBytes)
            + plan.unallocatedBytes(for: plan.auroraBytes) + plan.auroraBytes,
          plan.diskTotalBytes)
        XCTAssertEqual(plan.macOSSpaceCaution(for: 50 * billion) != nil, source == .macOSResize)
      }
    }

    func testSpaceCautionsFollowAllocationAndReserveBoundary() {
      let plan = PlanDisplay(
        diskTotalBytes: 245_000_000_000, auroraBytes: 40_000_000_000,
        bindingDigest: "test", macOSFreeBeforeAllocationBytes: 80_000_000_000,
        recommendedAuroraBytes: 77_000_000_000)
      XCTAssertEqual(
        plan.spaceCautions(for: 40_000_000_000),
        ["Aurora will use its minimum size, 40 GB, leaving little room for updates and snapshots."]
      )
      XCTAssertEqual(plan.spaceCautions(for: 42_000_000_000).count, 1)
      XCTAssertNil(plan.macOSSpaceCaution(for: 42_000_000_000))
      XCTAssertEqual(
        plan.macOSSpaceCaution(for: 42_000_000_001),
        plan.spaceCautions(for: 42_000_000_001).first)
      XCTAssertEqual(
        plan.spaceCautions(for: 42_000_000_001)[0],
        "macOS will have about 37 GB free, less than the recommended 38 GB. You may need to free up space in macOS before an update will install."
      )
      let warnings = plan.spaceCautions(for: 43_000_000_000)
      XCTAssertEqual(warnings.count, 2)
      XCTAssertEqual(
        warnings[1],
        "Aurora will use 43 GB, less than the recommended 77 GB, leaving limited room for updates and snapshots."
      )
      XCTAssertEqual(plan.spaceCautions(for: 77_000_000_000).count, 1)
      let free = PlanDisplay(
        diskTotalBytes: 245_000_000_000, auroraBytes: 40_000_000_000,
        bindingDigest: "free", fixedMacOSBytes: 180_000_000_000,
        recommendedAuroraBytes: 77_000_000_000)
      XCTAssertNil(free.macOSSpaceCaution(for: 77_000_000_000))
      XCTAssertEqual(free.spaceCautions(for: 40_000_000_000).count, 1)
      XCTAssertTrue(free.spaceCautions(for: 77_000_000_000).isEmpty)
    }

    func testASavedInstallationTheAppCannotReachSaysWhatHappened() {
      let generic = PlainLanguage.failure(for: CocoaError(.fileReadUnknown)).headline
      for error: InstallerJobError in [
        .unavailable, .identityMismatch, .interrupted, .invalidRequest, .unsafeState,
        .historyFull, .notAdmitted,
      ] {
        let failure = PlainLanguage.failure(for: error)
        XCTAssertNotEqual(failure.headline, generic, "\(error)")
        XCTAssertFalse(failure.plainDetail.isEmpty, "\(error)")
        XCTAssertEqual(failure.technicalDetail, String(describing: error))
      }
      let unreachable = PlainLanguage.failure(for: InstallerJobError.unavailable)
      XCTAssertEqual(unreachable.headline, "The installer helper isn’t answering")
      XCTAssertTrue(unreachable.remedy?.contains("open it again") == true)
    }

    func testHelperStepsFillThePreparationInTheOrderTheHelperRunsThem() {
      // The order the helper's preparation runs its measured steps in.
      let helperOrder = [
        "credential_validation", "helper_import", "recovery_template", "restore_helper_check",
        "source_owner", "owner_device", "owner_snapshot", "owner_resolve", "owner_recheck",
        "payload_preflight", "firmware_preparation", "peripheral_inputs", "apfs_preflight",
        "stub_files_preflight", "os_partitions_preflight", "payload_images_preflight",
        "esp_files_preflight", "finishing_preflight",
      ]
      let steps = helperOrder.compactMap(PlainLanguage.installPreparationStep(forHelperStep:))
      XCTAssertEqual(steps.count, helperOrder.count)
      XCTAssertEqual(steps, steps.sorted(), "The list never moves backwards.")
      XCTAssertEqual(
        Set(steps).union([0, PlainLanguage.installPreparationHandoffStep]),
        Set(PlainLanguage.installPreparationSteps.indices))
      for name in ["apfs_preparation", "apfs_collect", "stub_files", "payload_images", "finishing"]
      {
        XCTAssertNil(PlainLanguage.installPreparationStep(forHelperStep: name), name)
      }
    }

    func testHeaderNamesTheChosenSizeOnceThereIsOne() {
      let host = HostDisplay(
        chipAndSpace: "Apple M2 Max · 375 GB free · up to 314 GB for Aurora",
        chipAndFreeSpace: "Apple M2 Max · 375 GB free",
        supported: true)
      XCTAssertEqual(
        host.header(chosenAuroraBytes: nil),
        "Apple M2 Max · 375 GB free · up to 314 GB for Aurora")
      XCTAssertEqual(
        host.header(chosenAuroraBytes: 285_000_000_000),
        "Apple M2 Max · 375 GB free · \(PlainLanguage.bytes(285_000_000_000)) for Aurora")
    }

    func testHeaderWithoutSeparateFreeSpaceStillNamesTheChosenSize() {
      let host = HostDisplay(chipAndSpace: "Simulated Mac · 464 GB free", supported: true)
      XCTAssertEqual(
        host.header(chosenAuroraBytes: 100_000_000_000),
        "Simulated Mac · 464 GB free · \(PlainLanguage.bytes(100_000_000_000)) for Aurora")
    }

    func testChannelBadgesNameEveryChannel() {
      XCTAssertEqual(PlainLanguage.badge(for: .stable), "Stable")
      XCTAssertEqual(PlainLanguage.badge(for: .rc), "Beta")
      XCTAssertEqual(PlainLanguage.badge(for: .testing), "Nightly")
      XCTAssertEqual(PlainLanguage.badge(for: .edge), "Edge")
    }

    func testChannelMenuItemsNameTheThreeStatesApart() {
      XCTAssertEqual(PlainLanguage.channelMenuItem(.testing, availability: nil), "Nightly")
      XCTAssertEqual(PlainLanguage.channelMenuItem(.testing, availability: .available), "Nightly")
      XCTAssertEqual(
        PlainLanguage.channelMenuItem(.stable, availability: .noRelease),
        "Stable (No Mac release yet)")
      XCTAssertEqual(
        PlainLanguage.channelMenuItem(
          .rc, availability: .modelUnavailable(supportedDeviceIdentifiers: ["apple,j274"])),
        "Beta (Not available for this Mac)")
      XCTAssertEqual(
        PlainLanguage.channelMenuItem(.rc, availability: .checkFailed(.network)),
        "Beta (Couldn’t load)")
      XCTAssertEqual(
        PlainLanguage.channelMenuItem(.rc, availability: .checkFailed(.verification)),
        "Beta (Couldn’t verify)")
    }

    func testUnpublishedEdgeIsClearlyNamedAndStaysSelectable() {
      XCTAssertEqual(
        PlainLanguage.channelMenuItem(.edge, availability: .notPublished),
        "Edge (No release)")
      XCTAssertEqual(
        PlainLanguage.channelMenuItem(.edge, availability: .noRelease),
        "Edge (No release)")
      XCTAssertTrue(
        PlainLanguage.channelMenuItemEnabled(
          .edge, selected: .testing, availability: .notPublished))
      XCTAssertTrue(
        PlainLanguage.channelMenuItemEnabled(.edge, selected: .testing, availability: .available))
    }

    func testUnavailableEdgePointsToNightlyInTheChannelMenu() {
      // Edge is the default wherever its catalog admits this Mac, so the
      // remedy names the menu rather than calling Nightly the development pick.
      let failure = PlainLanguage.failure(
        for: InstallerReleaseConfigurationError.edgeAlphaUnavailable)
      XCTAssertEqual(failure.headline, "Edge isn’t available yet")
      XCTAssertEqual(
        failure.remedy,
        "Choose Nightly from the Release channel menu, or check Edge again later.")
    }

    func testTheMastheadNamesAPreservedPlansChannelWhicheverItIs() {
      // A new installation is labelled for every channel but Stable. A Reset
      // or boot loader update names its channel, Stable included, because it
      // may differ from what the installation has been following.
      func label(_ channel: ReleaseChannel?, existing: Bool) -> String? {
        PlainLanguage.mastheadChannelLabel(channel, existingInstallation: existing)
      }
      XCTAssertEqual(label(.testing, existing: false), "Nightly")
      XCTAssertEqual(label(.edge, existing: false), "Edge")
      XCTAssertEqual(label(.rc, existing: false), "Beta")
      XCTAssertNil(label(.stable, existing: false))
      XCTAssertNil(label(nil, existing: false))
      XCTAssertEqual(label(.testing, existing: true), "Nightly")
      XCTAssertEqual(label(.edge, existing: true), "Edge")
      XCTAssertEqual(label(.stable, existing: true), "Stable")
      XCTAssertEqual(label(.rc, existing: true), "Beta")
      XCTAssertNil(label(nil, existing: true))
    }

    func testAnUnreachableReleaseListPointsToTheChannelMenu() {
      // Offline, Edge stays chosen where it was the default; the failure says
      // how to reach another channel, while a failed download stays generic.
      let failure = PlainLanguage.failure(
        for: InstallerReleaseConfigurationError.catalogUnreachable(
          URLError.notConnectedToInternet.rawValue))
      XCTAssertEqual(failure.headline, "The release list couldn’t be downloaded")
      XCTAssertEqual(
        failure.remedy,
        "Check your internet connection and try again, or choose another channel from the "
          + "Release channel menu.")
      let download = PlainLanguage.failure(for: URLError(.networkConnectionLost))
      XCTAssertEqual(download.headline, "The network connection failed")
    }

    func testCertificateDateAndSignedCatalogTimeErrorsShowDateAndSecurityGuidance() {
      let sampleNow = Date(timeIntervalSince1970: 1_797_662_400)
      let utc = TimeZone(secondsFromGMT: 0)!
      let formattedDate = SystemClockCheck.formattedLocalDate(sampleNow, timeZone: utc)

      let untrustedPeerCertExpired = URLError(
        .serverCertificateUntrusted,
        userInfo: [
          "_kCFStreamErrorDomainKey": NSNumber(value: 3),
          "_kCFStreamErrorCodeKey": NSNumber(value: -9814),
        ])
      let untrustedNotYetValid = URLError(
        .serverCertificateUntrusted,
        userInfo: [
          NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -67819)
        ])
      let sslExpired = URLError(
        .secureConnectionFailed,
        userInfo: [
          NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -9828)
        ])

      let tlsFailures: [FailureDisplay] = [
        PlainLanguage.failure(
          for: URLError(.serverCertificateNotYetValid), now: sampleNow, timeZone: utc),
        PlainLanguage.failure(
          for: URLError(.serverCertificateHasBadDate), now: sampleNow, timeZone: utc),
        PlainLanguage.failure(for: untrustedPeerCertExpired, now: sampleNow, timeZone: utc),
        PlainLanguage.failure(for: untrustedNotYetValid, now: sampleNow, timeZone: utc),
        PlainLanguage.failure(for: sslExpired, now: sampleNow, timeZone: utc),
        PlainLanguage.failure(
          for: InstallerReleaseConfigurationError.catalogCertificateDateInvalid(
            URLError.serverCertificateUntrusted.rawValue),
          now: sampleNow, timeZone: utc),
        PlainLanguage.failure(
          for: InstallerReleaseConfigurationError.catalogUnreachable(
            URLError.serverCertificateNotYetValid.rawValue),
          now: sampleNow, timeZone: utc),
        PlainLanguage.failure(
          for: InstallerReleaseConfigurationError.catalogUnreachable(
            URLError.serverCertificateHasBadDate.rawValue),
          now: sampleNow, timeZone: utc),
      ]
      for failure in tlsFailures {
        XCTAssertEqual(failure.headline, PlainLanguage.certificateDateFailureHeadline)
        XCTAssertTrue(failure.plainDetail.contains("couldn’t verify"))
        XCTAssertTrue(failure.plainDetail.contains(formattedDate))
        XCTAssertTrue(failure.remedy?.contains("System Settings → General → Date & Time") == true)
        XCTAssertTrue(
          failure.remedy?.contains(
            "If this date and time is correct, do not change it — your network connection may not be secure."
          ) == true)
        XCTAssertFalse(failure.plainDetail.localizedCaseInsensitiveContains("sntp"))
        XCTAssertFalse(failure.remedy?.localizedCaseInsensitiveContains("sntp") == true)
        XCTAssertEqual(failure.actionURL, PlainLanguage.dateTimeSettingsURL)
        XCTAssertEqual(failure.actionTitle, PlainLanguage.openDateAndTime)
        XCTAssertTrue(PlainLanguage.checkAgainCanHelp(failure))
      }

      // Cryptographically signed catalog time failures also show clock + security guidance.
      for catalogError: SupportCatalogError in [.notYetValid, .expired] {
        let failure = PlainLanguage.failure(for: catalogError, now: sampleNow, timeZone: utc)
        XCTAssertEqual(failure.headline, PlainLanguage.catalogDateFailureHeadline)
        XCTAssertTrue(failure.plainDetail.contains("couldn’t be verified"))
        XCTAssertTrue(failure.plainDetail.contains(formattedDate))
        XCTAssertTrue(failure.remedy?.contains("System Settings → General → Date & Time") == true)
        XCTAssertTrue(
          failure.remedy?.contains(
            "If this date and time is correct, do not change it — your network connection may not be secure."
          ) == true)
        XCTAssertEqual(failure.technicalDetail, String(describing: catalogError))
        XCTAssertEqual(failure.actionURL, PlainLanguage.dateTimeSettingsURL)
        XCTAssertEqual(failure.actionTitle, PlainLanguage.openDateAndTime)
      }

      // Unrelated network/timeout errors and bare -1200/-1202 never show a clock hint.
      let unrelatedNetwork: [FailureDisplay] = [
        PlainLanguage.failure(for: URLError(.notConnectedToInternet)),
        PlainLanguage.failure(for: URLError(.timedOut)),
        PlainLanguage.failure(for: URLError(.secureConnectionFailed)),
        PlainLanguage.failure(for: URLError(.serverCertificateUntrusted)),
        PlainLanguage.failure(
          for: InstallerReleaseConfigurationError.catalogUnreachable(
            URLError.secureConnectionFailed.rawValue)),
        PlainLanguage.failure(
          for: InstallerReleaseConfigurationError.catalogUnreachable(
            URLError.serverCertificateUntrusted.rawValue)),
        PlainLanguage.failure(
          for: InstallerReleaseConfigurationError.catalogUnreachable(
            URLError.notConnectedToInternet.rawValue)),
      ]
      for failure in unrelatedNetwork {
        XCTAssertNotEqual(failure.headline, PlainLanguage.certificateDateFailureHeadline)
        XCTAssertNotEqual(failure.headline, PlainLanguage.catalogDateFailureHeadline)
        XCTAssertFalse(failure.remedy?.contains("Date & Time") == true)
        XCTAssertFalse(failure.remedy?.localizedCaseInsensitiveContains("sntp") == true)
        XCTAssertNil(failure.actionURL)
      }
    }

    func testACatalogBelowTheBuildFloorSaysTheInstallerIsNewerThanTheServer() {
      // A first run below the build's floor is not a rollback of anything
      // this Mac accepted; the card and the log say what it is.
      let failure = PlainLanguage.failure(
        for: SupportCatalogSequenceError.belowBuildFloor(floor: 10, candidate: 9))
      XCTAssertEqual(failure.headline, "This installer is newer than the release server")
      XCTAssertEqual(
        failure.remedy,
        "Check again later, or choose another channel from the Release channel menu.")
      XCTAssertEqual(failure.technicalDetail, "belowBuildFloor(floor: 10, candidate: 9)")
      let rollback = PlainLanguage.failure(
        for: SupportCatalogSequenceError.rollback(stored: 10, candidate: 9))
      XCTAssertNotEqual(rollback.headline, failure.headline)
    }

    func testEveryVisibleChannelStaysSelectableEvenWhenUnavailable() {
      func enabled(_ channel: ReleaseChannel, _ availability: ReleaseChannelAvailability?) -> Bool {
        PlainLanguage.channelMenuItemEnabled(
          channel, selected: .testing, availability: availability)
      }
      XCTAssertTrue(enabled(.stable, .noRelease))
      XCTAssertTrue(enabled(.rc, .modelUnavailable(supportedDeviceIdentifiers: [])))
      XCTAssertTrue(enabled(.rc, .checkFailed(.network)))
      XCTAssertTrue(enabled(.rc, .checkFailed(.verification)))
      XCTAssertTrue(enabled(.rc, .available))
      XCTAssertTrue(enabled(.rc, nil))
      XCTAssertTrue(enabled(.edge, .notPublished))
      XCTAssertTrue(enabled(.testing, .noRelease))
    }

    func testChannelMenuLockReasonExplainsEveryLockedStateAndClearsWhenReady() {
      // The Choose page has no session yet and needs none.
      XCTAssertNil(
        PlainLanguage.channelMenuLockReason(
          choosingSystem: true, removalNeedsReview: false, showsRemoval: false,
          isSimulation: false, channelResolved: true, sessionCanChangeChannel: nil))
      XCTAssertEqual(
        PlainLanguage.channelMenuLockReason(
          choosingSystem: true, removalNeedsReview: false, showsRemoval: false,
          isSimulation: false, channelResolved: false, sessionCanChangeChannel: nil),
        "Checking this Mac and available channels…")
      XCTAssertEqual(
        PlainLanguage.channelMenuLockReason(
          choosingSystem: false, removalNeedsReview: false, showsRemoval: true,
          isSimulation: false, channelResolved: true, sessionCanChangeChannel: true),
        "Finish or close Erase Linux to change channels")
      XCTAssertEqual(
        PlainLanguage.channelMenuLockReason(
          choosingSystem: false, removalNeedsReview: true, showsRemoval: false,
          isSimulation: false, channelResolved: true, sessionCanChangeChannel: true),
        "Finish or close Erase Linux to change channels")
      XCTAssertEqual(
        PlainLanguage.channelMenuLockReason(
          choosingSystem: false, removalNeedsReview: false, showsRemoval: false,
          isSimulation: true, channelResolved: true, sessionCanChangeChannel: true),
        "Use Simulation → Test Channel in simulation mode")
      XCTAssertEqual(
        PlainLanguage.channelMenuLockReason(
          choosingSystem: false, removalNeedsReview: false, showsRemoval: false,
          isSimulation: false, channelResolved: true, sessionCanChangeChannel: false,
          installationStarted: true),
        "Channel can’t be changed after installation starts")
      XCTAssertEqual(
        PlainLanguage.channelMenuLockReason(
          choosingSystem: false, removalNeedsReview: false, showsRemoval: false,
          isSimulation: false, channelResolved: true, sessionCanChangeChannel: false,
          recoveryActive: true),
        "Channel can’t be changed during Recovery setup")
      XCTAssertEqual(
        PlainLanguage.channelMenuLockReason(
          choosingSystem: false, removalNeedsReview: false, showsRemoval: false,
          isSimulation: false, channelResolved: true, sessionCanChangeChannel: false,
          editingOrPromptActive: true),
        "Finish the current prompt to change channels")
      XCTAssertEqual(
        PlainLanguage.channelMenuLockReason(
          choosingSystem: false, removalNeedsReview: false, showsRemoval: false,
          isSimulation: false, channelResolved: false, sessionCanChangeChannel: true),
        "Checking this Mac and available channels…")
      XCTAssertEqual(
        PlainLanguage.channelMenuLockReason(
          choosingSystem: false, removalNeedsReview: false, showsRemoval: false,
          isSimulation: false, channelResolved: true, sessionCanChangeChannel: false),
        "Checking this Mac and available channels…")
      XCTAssertNil(
        PlainLanguage.channelMenuLockReason(
          choosingSystem: false, removalNeedsReview: false, showsRemoval: false,
          isSimulation: false, channelResolved: true, sessionCanChangeChannel: true))
    }

    func testTheChoosePageSaysWhenAChannelHasNoBuild() {
      func line(_ availability: ReleaseChannelAvailability?) -> String? {
        var report: [ReleaseChannel: ReleaseChannelAvailability] = [.rc: .available]
        report[.edge] = availability
        return PlainLanguage.channelHasNoBuild(
          .edge, of: "Debian Testing", desktop: "GNOME", availability: report)
      }
      XCTAssertEqual(
        line(.notPublished),
        "Edge has no build of Debian Testing with GNOME yet. Choose another channel from the Release channel menu."
      )
      XCTAssertEqual(line(.noRelease), line(.notPublished))
      XCTAssertEqual(
        line(.modelUnavailable(supportedDeviceIdentifiers: ["apple,j274"])),
        "Edge has no build of Debian Testing with GNOME for this Mac yet. Choose another channel from the Release channel menu."
      )
      // Unknown is not "no build".
      XCTAssertNil(line(nil))
      XCTAssertNil(line(.available))
      XCTAssertNil(line(.checkFailed(.network)))
      XCTAssertNil(line(.checkFailed(.verification)))
    }

    func testChooserDoesNotSuggestSwitchingWhenEveryReleaseIsUnavailable() {
      let held = ReleaseChannelAvailability.modelUnavailable(
        supportedDeviceIdentifiers: ["apple,j516c"])
      var report: [ReleaseChannel: ReleaseChannelAvailability] = [
        .stable: .noRelease, .rc: held, .testing: held, .edge: .notPublished,
      ]
      func notice(_ channel: ReleaseChannel) -> String? {
        PlainLanguage.channelHasNoBuild(
          channel, of: "Arch Linux ARM", desktop: "KDE Plasma", availability: report)
      }
      let unavailable =
        "No release channel offers Arch Linux ARM with KDE Plasma for this Mac yet. Check again later."
      for channel in ReleaseChannel.allCases {
        XCTAssertEqual(notice(channel), unavailable)
      }
      report[.testing] = nil
      XCTAssertNotEqual(notice(.rc), unavailable)
      for reason in [ReleaseChannelCheckFailure.network, .verification] {
        report[.testing] = .checkFailed(reason)
        XCTAssertNotEqual(notice(.rc), unavailable)
      }
      report[.testing] = .available
      XCTAssertNil(notice(.testing))
      XCTAssertTrue(notice(.rc)?.contains("Choose another channel") == true)
    }

    func testChooserIdentifiesAPausedMacEvenOnAnEmptyChannelUntilAReleaseIsAvailable() throws {
      let paused = ReleaseChannelAvailability.modelPaused(deviceIdentifier: "apple,j514m")
      var report: [ReleaseChannel: ReleaseChannelAvailability] = [
        .stable: .noRelease, .rc: paused, .testing: paused, .edge: .notPublished,
      ]
      func notice(_ channel: ReleaseChannel) -> String? {
        PlainLanguage.channelHasNoBuild(
          channel, of: "Arch Linux ARM", desktop: "KDE Plasma", availability: report)
      }
      for channel in ReleaseChannel.allCases {
        let message = try XCTUnwrap(notice(channel))
        XCTAssertTrue(message.contains("J514M"))
        XCTAssertTrue(message.contains("M3 Max"))
        XCTAssertTrue(message.contains(PlainLanguage.channelMenuCheckAgain))
        XCTAssertFalse(message.contains("Choose another channel"))
      }
      report[.testing] = .checkFailed(.network)
      XCTAssertFalse(try XCTUnwrap(notice(.rc)).contains("all channels"))
      report[.testing] = .available
      XCTAssertTrue(try XCTUnwrap(notice(.rc)).contains("Nightly"))
      XCTAssertNil(notice(.testing))
    }

    func testAllFourPublicChannelsAppearInOrderAndStaySelectable() {
      let visible = DeveloperMode.menuChannels(isOn: false, inUse: .testing)
      XCTAssertEqual(visible, [.stable, .rc, .testing, .edge])
      XCTAssertEqual(visible.map(PlainLanguage.badge(for:)), ["Stable", "Beta", "Nightly", "Edge"])
      XCTAssertNil(
        PlainLanguage.channelMenuLockReason(
          choosingSystem: false, removalNeedsReview: false, showsRemoval: false,
          isSimulation: false, channelResolved: true, sessionCanChangeChannel: true))
      XCTAssertTrue(
        PlainLanguage.channelMenuItemEnabled(.rc, selected: .testing, availability: .available))
      XCTAssertEqual(PlainLanguage.channelMenuItem(.rc, availability: .available), "Beta")
      XCTAssertTrue(
        PlainLanguage.channelMenuItemEnabled(.edge, selected: .testing, availability: .available))
      XCTAssertEqual(PlainLanguage.channelMenuItem(.edge, availability: .available), "Edge")
      XCTAssertTrue(
        PlainLanguage.channelMenuItemEnabled(.testing, selected: .edge, availability: .available))
      XCTAssertEqual(PlainLanguage.channelMenuItem(.testing, availability: .available), "Nightly")
      XCTAssertTrue(
        PlainLanguage.channelMenuItemEnabled(.stable, selected: .edge, availability: .noRelease))
      XCTAssertEqual(
        PlainLanguage.channelMenuItem(.stable, availability: .noRelease),
        "Stable (No Mac release yet)")
    }

    func testNoMacReleaseReadsApartFromAMissingModelAndAServerFailure() {
      let noRelease = PlainLanguage.failure(for: InstallerAssetPreparationError.noMacRelease)
      XCTAssertEqual(noRelease.headline, "No Mac release on this channel yet")
      XCTAssertFalse(noRelease.isBlockedModel)
      XCTAssertTrue(try XCTUnwrap(noRelease.remedy).contains("Release channel menu"))

      let notListed = PlainLanguage.failure(
        for: InstallerAssetPreparationError.notInCatalog(
          deviceIdentifier: "apple,j504", modelIdentifier: "Mac15,3",
          supportedDeviceIdentifiers: ["apple,j274"]))
      XCTAssertTrue(notListed.isBlockedModel)

      let missing = PlainLanguage.failure(
        for: InstallerReleaseConfigurationError.unexpectedHTTPStatus(404))
      let unverified = PlainLanguage.failure(
        for: InstallerReleaseConfigurationError.invalidCatalogSignature)
      let headlines = [
        noRelease.headline, notListed.headline, missing.headline, unverified.headline,
      ]
      XCTAssertEqual(Set(headlines).count, headlines.count)
      // A missing channel object is a server problem, never "no release".
      XCTAssertFalse(missing.headline.localizedCaseInsensitiveContains("no release"))
      XCTAssertFalse(
        missing.plainDetail.localizedCaseInsensitiveContains("no downloadable release"))
    }

    func testAllocationNoticeIgnoresByteAlignmentAtDisplayedPrecision() {
      XCTAssertNil(
        PlainLanguage.allocationNotice(
          requestedBytes: 180_000_000_000, actualBytes: 179_999_604_736))
      XCTAssertNil(
        PlainLanguage.allocationNotice(
          requestedBytes: 180_000_000_000, actualBytes: 180_000_000_000))
    }

    func testAllocationNoticeDescribesActualChangeWithoutClaimingDiskIsFull() {
      XCTAssertEqual(
        PlainLanguage.allocationNotice(
          requestedBytes: 650_000_000_000, actualBytes: 137_438_953_472),
        "Space for Aurora changed from 650 GB to 137 GB. Check the new size before you install."
      )
      XCTAssertEqual(
        PlainLanguage.allocationNotice(requestedBytes: 70_000_000_000, actualBytes: 80_000_000_000),
        "Space for Aurora changed from 70 GB to 80 GB. Check the new size before you install.")
    }

    func testApprovedSpaceChangeOffersReplanOnlyWhenTheDiskIsProvenUnchanged() {
      let unchanged = PlainLanguage.failure(
        for: EngineXPCSubmissionError.engineFailed(
          EngineFailureNotice(
            reason: .approvedSpaceChanged, exitStatus: 1, diskUnchanged: true,
            summary: "aurora_execution.ExecutionAdmissionError: approved extent changed")))
      XCTAssertEqual(unchanged.headline, "The space available for Aurora changed")
      XCTAssertTrue(unchanged.plainDetail.contains("The disk wasn’t changed."))
      XCTAssertTrue(unchanged.replanAvailable)
      XCTAssertTrue(try XCTUnwrap(unchanged.technicalDetail).contains("approved extent changed"))

      let unknown = PlainLanguage.failure(
        for: EngineXPCSubmissionError.engineFailed(
          EngineFailureNotice(
            reason: .approvedSpaceChanged, exitStatus: 1, diskUnchanged: false, summary: "")))
      XCTAssertFalse(unknown.plainDetail.contains("The disk wasn’t changed."))
      XCTAssertFalse(unknown.replanAvailable)
    }

    func testAMeasuredSpaceChangeShowsTheSizesAndNamesSnapshotsOnlyWhenTheyHoldTheSpace() throws {
      func failure(_ shortfall: ApprovedSpaceShortfall) -> FailureDisplay {
        PlainLanguage.failure(
          for: EngineXPCSubmissionError.engineFailed(
            EngineFailureNotice(
              reason: .approvedSpaceChanged, exitStatus: 1, diskUnchanged: true,
              summary: shortfall.summary)))
      }
      let grown = failure(
        ApprovedSpaceShortfall(
          approvedBytes: 180_000_000_000, availableBytes: 175_349_000_000, snapshotHeldBytes: 0))
      XCTAssertEqual(grown.headline, "The space available for Aurora changed")
      XCTAssertTrue(
        grown.plainDetail.contains("macOS can now give up 175.3 GB, less than the 180.0 GB"))
      XCTAssertTrue(grown.plainDetail.hasSuffix("The disk wasn’t changed."))
      let grownRemedy = try XCTUnwrap(grown.remedy)
      XCTAssertFalse(grownRemedy.contains("Time Machine"))
      XCTAssertTrue(grownRemedy.hasPrefix("Choose \(PlainLanguage.replanAction)"))
      XCTAssertTrue(grown.replanAvailable)

      let held = failure(
        ApprovedSpaceShortfall(
          approvedBytes: 180_000_000_000, availableBytes: 139_999_999_999,
          snapshotHeldBytes: 41_250_000_000))
      XCTAssertTrue(held.plainDetail.contains("hold about 41.2 GB"))
      let heldRemedy = try XCTUnwrap(held.remedy)
      XCTAssertTrue(heldRemedy.contains("local Time Machine snapshots"))
      XCTAssertTrue(heldRemedy.contains("Don’t delete system or update snapshots."))
      XCTAssertTrue(heldRemedy.hasSuffix("then review it."))
    }

    func testAMacOnOlderFirmwareIsToldWhichMacOSToInstall() throws {
      let summary = try XCTUnwrap(EngineFailureReason.macOSUpdateSummary(version: "26.6.2"))
      let failure = PlainLanguage.failure(
        for: EngineXPCSubmissionError.engineFailed(
          EngineFailureNotice(
            reason: .macOSUpdateRequired, exitStatus: 1, diskUnchanged: true, summary: summary)))
      XCTAssertEqual(failure.headline, "Update macOS to install Aurora")
      XCTAssertEqual(
        failure.plainDetail,
        "This Mac’s firmware is older than macOS 26.6.2, which this release needs. The disk wasn’t changed."
      )
      XCTAssertTrue(
        try XCTUnwrap(failure.remedy).hasPrefix(
          "Install macOS 26.6.2 or later in System Settings → General → Software Update"))
      XCTAssertEqual(failure.actionURL, PlainLanguage.softwareUpdateSettingsURL)
      XCTAssertEqual(failure.actionTitle, PlainLanguage.openSoftwareUpdate)
      XCTAssertFalse(failure.replanAvailable)
      XCTAssertFalse(failure.isBlockedModel)

      let changed = PlainLanguage.failure(
        for: EngineXPCSubmissionError.engineFailed(
          EngineFailureNotice(
            reason: .macOSUpdateRequired, exitStatus: 1, diskUnchanged: false, summary: summary)))
      XCTAssertEqual(changed.headline, failure.headline)
      XCTAssertTrue(try XCTUnwrap(changed.remedy).hasPrefix("Copy the details"))
      XCTAssertNil(changed.actionURL)

      // A summary without a usable version still points to Software Update.
      let unnamed = PlainLanguage.engineFailure(
        EngineFailureNotice(
          reason: .macOSUpdateRequired, exitStatus: 1, diskUnchanged: true,
          summary: "This Mac needs macOS 26.6.2.1 or later."),
        technicalDetail: "detail")
      XCTAssertTrue(
        unnamed.plainDetail.hasPrefix("This Mac’s firmware is older than this release needs."))
      XCTAssertTrue(try XCTUnwrap(unnamed.remedy).hasPrefix("Install the latest macOS"))
    }

    func testAChosenFreeExtentIsShownReadOnlyWithItsBreakdown() {
      let gb: UInt64 = 1_000_000_000
      let free = PlanDisplay(
        diskTotalBytes: 1_000 * gb, auroraBytes: 208 * gb, bindingDigest: "free",
        isResizable: false, minimumBytes: 208 * gb, maximumBytes: 208 * gb,
        targetDescription: "Internal storage · Use free space", fixedMacOSBytes: 300 * gb,
        allocationSource: .freeExtent, baselineMacOSBytes: 300 * gb, otherAllocatedBytes: 400 * gb)
      XCTAssertFalse(free.isResizable)
      XCTAssertEqual(
        free.fixedExtentSummary,
        "Aurora uses all 208 GB of this free space. macOS stays 300 GB and isn’t changed.")
      // The bar's breakdown doesn't move with the allocation: macOS keeps its size.
      XCTAssertEqual(free.macOSBytes(for: free.auroraBytes), 300 * gb)
      XCTAssertEqual(free.unallocatedBytes(for: free.auroraBytes), 92 * gb)
      // A resize keeps its slider and has no fixed summary.
      let resize = PlanDisplay(
        diskTotalBytes: 1_000 * gb, auroraBytes: 128 * gb, bindingDigest: "resize",
        minimumBytes: 40 * gb, maximumBytes: 300 * gb)
      XCTAssertTrue(resize.isResizable)
      XCTAssertNil(resize.fixedExtentSummary)
    }

    func testEveryEngineFailureReasonHasPlainWording() {
      for reason in EngineFailureReason.allCases {
        for unchanged in [true, false] {
          let display = PlainLanguage.engineFailure(
            EngineFailureNotice(
              reason: reason, exitStatus: 1, diskUnchanged: unchanged, summary: ""),
            technicalDetail: "detail")
          XCTAssertFalse(display.headline.isEmpty)
          XCTAssertEqual(
            display.plainDetail.contains("The disk wasn’t changed."), unchanged, "\(reason)")
          XCTAssertEqual(
            display.replanAvailable,
            unchanged && (reason == .approvedSpaceChanged || reason == .diskLayoutChanged))
        }
      }
    }

    func testAnEarlierInstallationOfThisReleaseIsNamedAndNeverOfferedForErasing() throws {
      let summary =
        "This disk still holds an earlier install of this release: disk0s4 (EFI ID, 524.3 MB), "
        + "disk0s5 (Boot ID, 2.1 GB), disk0s6 (Root ID, 120.0 GB). "
        + "Start that one once, or choose another version."
      let display = PlainLanguage.engineFailure(
        EngineFailureNotice(
          reason: .earlierInstallationPresent, exitStatus: 1, diskUnchanged: true,
          summary: summary),
        technicalDetail: "detail")
      XCTAssertEqual(
        display.headline, "An earlier installation of this release is still on this Mac")
      XCTAssertEqual(display.plainDetail, summary + " The disk wasn’t changed.")
      let remedy = try XCTUnwrap(display.remedy)
      XCTAssertFalse(remedy.localizedCaseInsensitiveContains("erase"), remedy)
      XCTAssertTrue(remedy.contains("Check again"), remedy)
      XCTAssertFalse(display.replanAvailable)
    }

    func testAFailureAfterDiskChangesKeepsTheEarlierInstallationAndOffersNoRetry() throws {
      let summary =
        "This disk still holds an earlier install of this release: disk0s6 (Root ID, 120.0 GB). "
        + "Start that one once, or choose another version."
      let error = EngineXPCSubmissionError.engineFailed(
        EngineFailureNotice(
          reason: .earlierInstallationPresent, exitStatus: 1, diskUnchanged: false,
          summary: summary))
      let display = PlainLanguage.failure(for: error, retryRecoveryAvailable: true)
      XCTAssertEqual(
        display.headline, "An earlier installation of this release is still on this Mac")
      XCTAssertTrue(display.plainDetail.hasPrefix(summary), display.plainDetail)
      XCTAssertEqual(display.technicalDetail, String(describing: error))
      let remedy = try XCTUnwrap(display.remedy)
      XCTAssertFalse(remedy.localizedCaseInsensitiveContains("erase"), remedy)
      XCTAssertTrue(remedy.contains("Remove only what this attempt left"), remedy)
      XCTAssertTrue(display.plainDetail.contains("made its own partitions"), display.plainDetail)
      // Trying again would meet the same earlier installation.
      XCTAssertFalse(display.retryRecoveryAvailable)
    }

    func testAResetOnlyErasingFixesOffersEraseLinuxNotCheckAgain() throws {
      let summary =
        "This installation was set up by an earlier Aurora installer, and this one can't reset it."
      let display = PlainLanguage.engineFailure(
        EngineFailureNotice(
          reason: .reinstallRequired, exitStatus: 1, diskUnchanged: true, summary: summary),
        technicalDetail: "detail")
      XCTAssertEqual(display.plainDetail, summary + " The disk wasn’t changed.")
      let remedy = try XCTUnwrap(display.remedy)
      XCTAssertTrue(remedy.contains("Erase Linux"), remedy)
      XCTAssertFalse(remedy.contains("Check again"), remedy)
    }

    func testASpaceFailureShowsItsNumbersAndNeverAReleaseMismatch() throws {
      let summary =
        "macOS needs 11.5 GB free to prepare the installation and has 8.9 GB. "
        + "Free up 2.6 GB, then try again."
      let display = PlainLanguage.engineFailure(
        EngineFailureNotice(
          reason: .macOSSpaceRequired, exitStatus: 1, diskUnchanged: true, summary: summary),
        technicalDetail: "detail")
      XCTAssertEqual(display.headline, "macOS needs more free space")
      XCTAssertEqual(display.plainDetail, summary + " The disk wasn’t changed.")
      let remedy = try XCTUnwrap(display.remedy)
      XCTAssertTrue(remedy.contains("empty the Trash"), remedy)
      XCTAssertTrue(remedy.contains("Check again"), remedy)
      XCTAssertFalse(display.replanAvailable)
      // After disk changes, Try again continues from the last completed step.
      let resumed = PlainLanguage.engineFailure(
        EngineFailureNotice(
          reason: .macOSSpaceRequired, exitStatus: 1, diskUnchanged: false, summary: summary),
        technicalDetail: "detail")
      XCTAssertTrue(try XCTUnwrap(resumed.remedy).contains(PlainLanguage.retry))
      // Whatever a helper sends, no reason claims the plan didn't match the release.
      for reason in EngineFailureReason.allCases {
        for text in ["", summary, "Native disk preparation could not be verified."] {
          let shown = PlainLanguage.engineFailure(
            EngineFailureNotice(reason: reason, exitStatus: 1, diskUnchanged: true, summary: text),
            technicalDetail: "detail")
          XCTAssertFalse(shown.plainDetail.contains("verified release"), "\(reason)")
          XCTAssertFalse(shown.headline.contains("verified release"), "\(reason)")
        }
      }
    }

    func testARetryableSpaceFailureKeepsItsNumbersInsteadOfAGenericPause() {
      let summary =
        "macOS needs 23.1 GB free to prepare the installation and has 19.0 GB. "
        + "Free up 4.1 GB, then try again."
      let display = PlainLanguage.failure(
        for: EngineXPCSubmissionError.engineFailed(
          EngineFailureNotice(
            reason: .macOSSpaceRequired, exitStatus: 1, diskUnchanged: false, summary: summary)),
        retryRecoveryAvailable: true)
      XCTAssertEqual(display.headline, "macOS needs more free space")
      XCTAssertTrue(display.plainDetail.hasPrefix(summary), display.plainDetail)
      XCTAssertTrue(display.retryRecoveryAvailable)
    }

    func testEngineFailuresShowTheHelpersCause() {
      for (reason, summary) in [
        (
          EngineFailureReason.planIntegrity,
          "The macOS boot files check refused the approved plan (NativeStubFileError.invalidPlan)."
        ),
        (.unclassified, "Aurora stub files could not be copied (NativeStubFileError.writeFailed)."),
        (.firmwarePreparation, "The macOS restore image could not be read (RestoreFailure)."),
        (.peripheralInputs, "This Mac's own calibration and radio data could not be prepared."),
        (
          .recoveryPreparation,
          "The current macOS volume owner could not be verified: the check was canceled."
        ),
        (
          .deviceUnsupported,
          "This Mac needs boot firmware from macOS 14.8.3, which Apple ships only as an update "
            + "archive. This installer can't prepare that archive yet."
        ),
      ] {
        let display = PlainLanguage.engineFailure(
          EngineFailureNotice(reason: reason, exitStatus: 1, diskUnchanged: true, summary: summary),
          technicalDetail: "detail")
        XCTAssertEqual(display.plainDetail, summary + " The disk wasn’t changed.", "\(reason)")
      }
    }

    func testAPeripheralInputFailureDoesNotBlameTheNetwork() throws {
      // Issue #170: the downloads had finished; the advice must not send the
      // person to their connection or free space.
      let display = PlainLanguage.engineFailure(
        EngineFailureNotice(
          reason: .peripheralInputs, exitStatus: 1, diskUnchanged: true,
          summary: "This Mac's own calibration and radio data could not be prepared."),
        technicalDetail: "detail")
      let remedy = try XCTUnwrap(display.remedy)
      XCTAssertFalse(remedy.contains("Check your internet connection"), remedy)
      XCTAssertTrue(remedy.contains("report"), remedy)
      XCTAssertFalse(display.replanAvailable)
    }

    func testAPFSVerificationFailureGuidesToRecoveryFirstAid() throws {
      let matchedSummary =
        "macOS APFS verification failed before resizing the disk (error -69716). "
        + "The partition layout still matches the pre-resize snapshot."
      let matched = PlainLanguage.engineFailure(
        EngineFailureNotice(
          reason: .apfsVerificationFailed, exitStatus: 1, diskUnchanged: false,
          summary: matchedSummary),
        technicalDetail: "detail")
      XCTAssertEqual(matched.headline, "macOS couldn’t verify your disk before resizing")
      XCTAssertTrue(
        matched.plainDetail.contains("partition layout still matches"), matched.plainDetail)
      XCTAssertTrue(
        matched.plainDetail.contains("couldn’t confirm whether disk changes started"),
        matched.plainDetail)
      let matchedRemedy = try XCTUnwrap(matched.remedy)
      XCTAssertTrue(matchedRemedy.contains("Disk Utility"), matchedRemedy)
      XCTAssertTrue(matchedRemedy.contains("First Aid"), matchedRemedy)
      XCTAssertTrue(matchedRemedy.contains("macOS Recovery"), matchedRemedy)
      XCTAssertTrue(matchedRemedy.contains("Completed steps"), matchedRemedy)
      XCTAssertFalse(matched.replanAvailable)

      let summary = "macOS APFS verification failed before resizing the disk (error -69716)."
      let unchanged = PlainLanguage.engineFailure(
        EngineFailureNotice(
          reason: .apfsVerificationFailed, exitStatus: 1, diskUnchanged: true, summary: summary),
        technicalDetail: "detail")
      XCTAssertEqual(unchanged.plainDetail, summary + " The disk wasn’t changed.")
      let unchangedRemedy = try XCTUnwrap(unchanged.remedy)
      XCTAssertTrue(unchangedRemedy.contains("First Aid"), unchangedRemedy)
      XCTAssertFalse(unchanged.replanAvailable)
    }

    func testAPFSResizeFailureGuidesToBackupAndRecoveryFirstAid() throws {
      let matchedSummary =
        "macOS failed while resizing APFS container structures (error -69606). "
        + "Partition sizes match the pre-resize layout, but internal APFS structures could "
        + "not be confirmed unchanged."
      let matched = PlainLanguage.engineFailure(
        EngineFailureNotice(
          reason: .apfsResizeFailed, exitStatus: 1, diskUnchanged: false, summary: matchedSummary),
        technicalDetail: "detail")
      XCTAssertEqual(matched.headline, "macOS couldn’t resize your disk")
      XCTAssertTrue(
        matched.plainDetail.contains("Partition sizes match the pre-resize layout"),
        matched.plainDetail)
      XCTAssertTrue(
        matched.plainDetail.contains("internal APFS structures could not be confirmed unchanged"),
        matched.plainDetail)
      XCTAssertTrue(
        matched.plainDetail.contains("couldn’t confirm whether disk changes started"),
        matched.plainDetail)
      XCTAssertFalse(matched.plainDetail.contains("The disk wasn’t changed."), matched.plainDetail)
      let matchedRemedy = try XCTUnwrap(matched.remedy)
      XCTAssertTrue(matchedRemedy.contains("backup"), matchedRemedy)
      XCTAssertTrue(matchedRemedy.contains("macOS Recovery"), matchedRemedy)
      XCTAssertTrue(matchedRemedy.contains("Disk Utility"), matchedRemedy)
      XCTAssertTrue(matchedRemedy.contains("Show All Devices"), matchedRemedy)
      XCTAssertTrue(matchedRemedy.contains("First Aid"), matchedRemedy)
      XCTAssertTrue(matchedRemedy.contains("Completed steps"), matchedRemedy)
      XCTAssertFalse(matched.replanAvailable)

      let summary = "macOS failed while resizing APFS container structures (error -69606)."
      let changed = PlainLanguage.engineFailure(
        EngineFailureNotice(
          reason: .apfsResizeFailed, exitStatus: 1, diskUnchanged: false, summary: summary),
        technicalDetail: "detail")
      XCTAssertTrue(changed.plainDetail.contains("-69606"), changed.plainDetail)
      XCTAssertFalse(changed.plainDetail.contains("Partition sizes match"), changed.plainDetail)
      XCTAssertFalse(changed.replanAvailable)

      let unchanged = PlainLanguage.engineFailure(
        EngineFailureNotice(
          reason: .apfsResizeFailed, exitStatus: 1, diskUnchanged: true, summary: summary),
        technicalDetail: "detail")
      XCTAssertEqual(unchanged.plainDetail, summary + " The disk wasn’t changed.")
      let unchangedRemedy = try XCTUnwrap(unchanged.remedy)
      XCTAssertTrue(unchangedRemedy.contains("backup"), unchangedRemedy)
      XCTAssertTrue(unchangedRemedy.contains("First Aid"), unchangedRemedy)
      XCTAssertFalse(unchanged.replanAvailable)
    }

    func testAPrebootAdminListRefusalTellsHowMacOSRebuildsTheList() throws {
      let prefix = "The current macOS volume owner could not be verified: "
      for summary in [
        prefix + "the Recovery administrator list on Preboot could not be read safely: "
          + "var/db is writable by other users (mode 0777).",
        prefix + "the Preboot volume has no list of Recovery administrators.",
        prefix + "the Recovery administrator list on Preboot does not include this account.",
      ] {
        let display = PlainLanguage.engineFailure(
          EngineFailureNotice(
            reason: .recoveryPreparation, exitStatus: 1, diskUnchanged: true, summary: summary),
          technicalDetail: "detail")
        XCTAssertEqual(display.plainDetail, summary + " The disk wasn’t changed.")
        let remedy = try XCTUnwrap(display.remedy)
        XCTAssertTrue(remedy.contains("sudo diskutil apfs updatePreboot /"), remedy)
        XCTAssertTrue(remedy.contains("Check again"), remedy)
      }
      for summary in [
        prefix + "APFS does not list this account as a volume owner. Use the account that set up "
          + "this Mac.",
        "Native Recovery resources could not be verified.",
      ] {
        let display = PlainLanguage.engineFailure(
          EngineFailureNotice(
            reason: .recoveryPreparation, exitStatus: 1, diskUnchanged: true, summary: summary),
          technicalDetail: "detail")
        XCTAssertEqual(display.remedy, "Update the installer and choose Check again.")
      }
      // A non-credential bless startup selection failure keeps its own explanation
      // and stays retryable without claiming the macOS password was wrong.
      let startupNotice = EngineFailureNotice(
        reason: .recoveryPreparation, exitStatus: 1, diskUnchanged: false,
        summary: "macOS couldn't set Aurora as the startup disk: BYErrorDomain Code=410")
      let startupDisplay = PlainLanguage.failure(
        for: EngineXPCSubmissionError.engineFailed(startupNotice),
        retryRecoveryAvailable: true)
      XCTAssertEqual(
        startupDisplay.headline, "macOS couldn’t select Aurora as the startup disk")
      XCTAssertTrue(startupDisplay.retryRecoveryAvailable)
      XCTAssertTrue(startupDisplay.plainDetail.contains("password was accepted"))
      XCTAssertTrue(startupDisplay.plainDetail.contains("BYErrorDomain Code=410"))
      XCTAssertFalse(startupDisplay.remedy?.contains("password you used before") == true)

      // Post-reboot stopped helper messaging stays actionable without saying "Quit and open again".
      let stopped = PlainLanguage.savedInstallationHelperStopped(switchedOff: false)
      XCTAssertEqual(stopped.headline, "The installer helper stopped")
      XCTAssertTrue(stopped.remedy?.contains(PlainLanguage.startHelperToResumeAction) == true)
      let switchedOff = PlainLanguage.savedInstallationHelperStopped(switchedOff: true)
      XCTAssertEqual(switchedOff.headline, "The installer helper is turned off")
      XCTAssertTrue(switchedOff.remedy?.contains(PlainLanguage.startHelperToResumeAction) == true)

      // A run that may have changed the disk keeps the careful remedy.
      let changed = PlainLanguage.engineFailure(
        EngineFailureNotice(
          reason: .recoveryPreparation, exitStatus: 1, diskUnchanged: false,
          summary: prefix + "the Preboot volume has no list of Recovery administrators."),
        technicalDetail: "detail")
      XCTAssertFalse(try XCTUnwrap(changed.remedy).contains("updatePreboot"))
    }

    func testPlanningRefusesWhatTheInstallCouldNotFinishWithAnAction() throws {
      let space = PlainLanguage.failure(
        for: MacOSFreeSpaceShortfall(requiredBytes: 12_557_937_290, availableBytes: 8_944_269_393))
      XCTAssertEqual(space.headline, "macOS needs more free space")
      XCTAssertEqual(
        space.plainDetail,
        "macOS needs 12.6 GB free to prepare the installation and has 8.9 GB. "
          + "Free up 3.7 GB, then try again. The disk wasn’t changed.")
      XCTAssertTrue(try XCTUnwrap(space.remedy).contains("Check again"))

      let archive = PlainLanguage.failure(
        for: InstallerPlanPreparationError.firmwareArchiveUnsupported(version: "14.8.3"))
      XCTAssertTrue(archive.plainDetail.contains("macOS 14.8.3"), archive.plainDetail)
      XCTAssertTrue(archive.plainDetail.contains("can’t unpack"), archive.plainDetail)
      XCTAssertTrue(archive.plainDetail.hasSuffix("The disk wasn’t changed."))

      let update = PlainLanguage.failure(
        for: InstallerPlanPreparationError.macOSUpdateRequired(version: "13.5"))
      XCTAssertEqual(update.headline, "Update macOS to install Aurora")
      XCTAssertEqual(update.actionURL, PlainLanguage.softwareUpdateSettingsURL)

      let firmware = PlainLanguage.failure(for: InstallerPlanPreparationError.firmwareUnavailable)
      XCTAssertNotEqual(firmware.headline, "Couldn’t make an installation plan")

      let short = PlainLanguage.failure(
        for: InstallerPlanPreparationError.firmwareBelowRelease(
          version: "27.2", check: "Recovery", detected: "26.2.119.8.0,0",
          required: "26.2.125.8.0,0"))
      XCTAssertEqual(short.headline, "This Mac’s Recovery is older than Aurora needs")
      XCTAssertFalse(short.headline.contains("Update macOS"))
      for value in ["26.2.119.8.0,0", "26.2.125.8.0,0", "Recovery"] {
        XCTAssertTrue(short.plainDetail.contains(value), value)
      }
      XCTAssertTrue(short.plainDetail.hasSuffix("The disk wasn’t changed."))
      XCTAssertEqual(short.actionURL, PlainLanguage.softwareUpdateSettingsURL)
    }

    func testUnsupportedModelNamesTheMacAndTheCatalogFamilies() throws {
      let display = PlainLanguage.failure(
        for: InstallerAssetPreparationError.notInCatalog(
          deviceIdentifier: "apple,j504",
          modelIdentifier: "Mac15,3",
          supportedDeviceIdentifiers: ["apple,j314s", "apple,j416c", "apple,j274", "apple,j999"]))
      XCTAssertTrue(display.isBlockedModel)
      XCTAssertEqual(
        display.plainDetail,
        "This release doesn’t support this Mac (MacBook Pro 14-inch (M3, 2023) · Mac15,3 · apple,j504)."
      )
      let remedy = try XCTUnwrap(display.remedy)
      XCTAssertTrue(
        remedy.hasPrefix(
          "Supported Macs (4): M1: Mac mini, MacBook Pro. M2: MacBook Pro. also apple,j999."
        ), remedy)
    }

    func testUnsupportedModelWithoutACatalogStillNamesTheMac() {
      let display = PlainLanguage.failure(
        for: InstallerAssetPreparationError.notInCatalog(
          deviceIdentifier: "apple,j614s", modelIdentifier: "Mac16,8",
          supportedDeviceIdentifiers: []))
      XCTAssertTrue(display.isBlockedModel)
      XCTAssertTrue(display.plainDetail.contains("apple,j614s"), display.plainDetail)
      XCTAssertEqual(display.remedy, PlainLanguage.blockedExplainer)
      let unknown = PlainLanguage.unsupportedModel(
        deviceIdentifier: "apple,j999", modelIdentifier: "Mac99,1")
      XCTAssertEqual(
        unknown.plainDetail, "This release doesn’t support this Mac (Mac99,1 · apple,j999).")
    }

    func testFriendlyNamesCoverEveryModelTheReleaseTemplatesList() throws {
      let scripts = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("scripts")
      var identifiers = Set<String>()
      for name in ["release-inputs.template.json", "release-inputs-aurora.template.json"] {
        let text = try String(
          contentsOf: scripts.appendingPathComponent(name), encoding: .utf8)
        for match in text.matches(of: /"(apple,[jk][0-9a-z]+)"/) {
          identifiers.insert(String(match.1))
        }
      }
      let everySupportedMac = [
        "j274", "j293", "j313", "j456", "j457", "j314s", "j314c", "j316s", "j316c", "j375c",
        "j375d", "j413", "j415", "j473", "j493", "j414s", "j414c", "j416s", "j416c", "j474s",
        "j475c", "j475d", "j180d", "j433", "j434", "j504", "j613", "j615", "j514s", "j514c",
        "j514m", "j516s", "j516c", "j516m", "j575d", "j604", "j623", "j624", "j713", "j715",
        "j773g", "j614s", "j614c", "j616s", "j616c", "j773s", "j575c", "j813", "j873g", "j700",
        "j704", "j815", "j804", "j833ct",
        "j714c", "j714s", "j716c", "j716s", "j775c", "j775d", "j873s",
        "k114c", "k114s", "k116c", "k116s",
      ].map { "apple,\($0)" }
      XCTAssertEqual(identifiers, Set(everySupportedMac))
      let manifest = try JSONSerialization.jsonObject(
        with: Data(contentsOf: scripts.appendingPathComponent("supported-models.json")))
      let supported = try XCTUnwrap((manifest as? [String: Any])?["supported"] as? [String])
      XCTAssertEqual(Set(supported), Set(everySupportedMac))
      #if DEBUG
        XCTAssertEqual(
          InstallerSimulationEnvironment.simulatedCatalogDevices.sorted(),
          everySupportedMac.sorted())
      #endif
      for identifier in identifiers {
        XCTAssertNotNil(MacModelNames.name(for: identifier), identifier)
      }
    }

    func testTheMacBookNeoHasAName() {
      XCTAssertEqual(MacModelNames.name(for: "apple,j700"), "MacBook Neo (A18 Pro, 2026)")
      XCTAssertEqual(
        MacModelNames.supportedFamiliesSummary(["apple,j700"]), "A18 Pro: MacBook Neo")
    }

    func testEveryPhaseHasADistinctTitle() {
      let phases = [
        "preflight", "existing_removal", "apfs_preparation", "stub_and_esp",
        "awaiting_recovery", "boot_policy", "media_handoff", "omarchy_install",
      ]
      let titles = phases.map { PlainLanguage.installPhaseTitle(forPhase: $0) }

      XCTAssertEqual(Set(titles).count, phases.count)
      XCTAssertTrue(titles.allSatisfy { !$0.isEmpty })
      XCTAssertEqual(
        PlainLanguage.installPhaseTitle(forPhase: nil),
        PlainLanguage.installPreparing
      )
    }

    func testEveryStartedEventHasATitle() {
      for event in [
        "existing_removal_started", "apfs_preparation_started",
        "stub_and_esp_started", "recovery_handoff_started",
      ] {
        XCTAssertNotNil(PlainLanguage.installPhaseTitle(forEvent: event))
        XCTAssertFalse(PlainLanguage.eventSummary(event).isEmpty)
      }
      XCTAssertNil(PlainLanguage.installPhaseTitle(forEvent: "unknown_event"))
      XCTAssertEqual(
        PlainLanguage.eventSummary("odd_name"), "Other activity (odd_name)")
    }

    func testEveryCheckpointHasAPlainSummary() {
      let identifiers = [
        "existing-install-removed", "apfs-target-prepared",
        "stub-and-esp-installed", "recovery-handoff-prepared",
      ]
      let summaries = identifiers.map(PlainLanguage.checkpointSummary)

      XCTAssertEqual(Set(summaries).count, identifiers.count)
      XCTAssertTrue(summaries.allSatisfy { !$0.isEmpty })
      XCTAssertEqual(
        PlainLanguage.checkpointSummary("unknown"), "Other activity (unknown)")
    }

    func testEveryNextActionHasAMessage() {
      let actions: [InstallerNextAction] = [
        .continueInstallation, .enterRecovery, .attachInstallationMedia,
        .verifyInstalledSystem, .manualRecovery,
      ]
      let messages = actions.map { PlainLanguage.nextActionMessage($0) }

      XCTAssertEqual(Set(messages).count, actions.count)
      XCTAssertTrue(messages.allSatisfy { !$0.isEmpty })
    }

    func testRecoveryStepsCoverSignedTokensAndUnknowns() {
      let steps = PlainLanguage.recoverySteps(for: [
        "enterOneTrueRecovery", "authenticateMachineOwner",
      ])
      XCTAssertEqual(steps.count, 3)
      XCTAssertEqual(steps.map(\.number), [1, 2, 3])
      XCTAssertTrue(steps.allSatisfy { !($0.detail ?? "").isEmpty })

      let unknown = PlainLanguage.recoverySteps(for: ["somethingNew"])
      XCTAssertEqual(unknown.count, 1)
      XCTAssertEqual(unknown.first?.title, "Unknown Recovery step: somethingNew")
      XCTAssertEqual(
        unknown.first?.detail,
        "Save the Installer Log and get help before you continue."
      )

      XCTAssertEqual(PlainLanguage.recoverySteps(for: []), steps)
    }

    func testRecoveryStepsNameTheInstalledVolume() {
      let steps = PlainLanguage.recoverySteps(for: [], volumeName: "Aurora Fedora Remix")
      XCTAssertEqual(steps.map(\.title), PlainLanguage.recoverySteps(for: []).map(\.title))
      XCTAssertEqual(
        steps.last?.detail,
        "Choose Aurora Fedora Remix, then Finish Installation, and sign in with your macOS account."
      )
    }

    func testShutdownConfirmationIsOneShortLinePerStep() {
      let lines = PlainLanguage.shutdownConfirmationBody(volumeName: "Aurora Fedora Remix")
        .split(separator: "\n")
      XCTAssertEqual(lines.count, 4)
      XCTAssertEqual(lines.first, "Save your work first.")
      XCTAssertEqual(lines[2], "Choose Aurora Fedora Remix, then Finish Installation.")
      XCTAssertTrue(PlainLanguage.shutdownConfirmationBody().contains("Choose Aurora, then"))
    }

    func testShutdownConfirmationIncludesTargetSizeAndIDWhenProvided() {
      let lines = PlainLanguage.shutdownConfirmationBody(
        volumeName: "Aurora Fedora Remix 2", targetDetail: "80 GB · ID 791572EA"
      ).split(separator: "\n")
      XCTAssertEqual(lines.count, 4)
      XCTAssertEqual(
        lines[2],
        "Choose Aurora Fedora Remix 2 (80 GB · ID 791572EA), then Finish Installation.")
      let steps = PlainLanguage.recoverySteps(
        for: [], volumeName: "Aurora Fedora Remix 2", targetDetail: "80 GB · ID 791572EA")
      XCTAssertEqual(
        steps.last?.detail,
        "Choose Aurora Fedora Remix 2 (80 GB · ID 791572EA), then Finish Installation, and sign in with your macOS account."
      )
    }

    func testRecoveryTargetDetailIsTheSizeAloneWhenTheNameIsUnique() {
      let gb: UInt64 = 1_000_000_000
      let disks = [
        PlainLanguage.StartupDiskName(name: "Macintosh HD", bytes: 500 * gb),
        PlainLanguage.StartupDiskName(name: "Aurora Fedora Remix", bytes: 80 * gb),
      ]
      let detail = PlainLanguage.recoveryTargetDetail(
        volumeName: "Aurora, based on Debian testing", bytes: 236 * gb,
        groupUUID: "1b7dc7df-0000-4000-8000-000000000000", startupDisks: disks)
      XCTAssertEqual(detail, "236 GB")
      let name = PlainLanguage.recoveryTargetLabel(
        volumeName: "Aurora, based on Debian testing", targetDetail: detail)
      XCTAssertEqual(name, "Aurora, based on Debian testing (236 GB)")
      XCTAssertEqual(
        PlainLanguage.recoverySteps(
          for: ["authenticateMachineOwner"], volumeName: "Aurora, based on Debian testing",
          targetDetail: detail
        ).last?.detail,
        "Choose Aurora, based on Debian testing (236 GB), then Finish Installation, and sign in with your macOS account."
      )
      // The same name at another size is told apart by its size.
      XCTAssertEqual(
        PlainLanguage.recoveryTargetDetail(
          volumeName: "Aurora Fedora Remix", bytes: 120 * gb, groupUUID: "791572EA-1",
          startupDisks: disks),
        "120 GB")
      // A disk read after the target was made lists the target itself once.
      XCTAssertEqual(
        PlainLanguage.recoveryTargetDetail(
          volumeName: "Aurora Fedora Remix", bytes: 80 * gb, groupUUID: "791572EA-1",
          startupDisks: disks, listsTarget: true),
        "80 GB")
      XCTAssertNil(
        PlainLanguage.recoveryTargetDetail(
          volumeName: "Aurora", bytes: nil, groupUUID: "791572EA-1", startupDisks: disks))
    }

    func testRecoveryTargetDetailAddsTheShortIDOnlyForATwinNameAndSize() {
      let gb: UInt64 = 1_000_000_000
      let twin = [
        PlainLanguage.StartupDiskName(name: "Macintosh HD", bytes: 500 * gb),
        PlainLanguage.StartupDiskName(name: "aurora fedora remix ", bytes: 80 * gb),
      ]
      XCTAssertEqual(
        PlainLanguage.recoveryTargetDetail(
          volumeName: "Aurora Fedora Remix", bytes: 80 * gb,
          groupUUID: "791572ea-aaaa-4000-8000-000000000000", startupDisks: twin),
        "80 GB · ID 791572EA")
      // Read after the target was made: the target and its twin.
      XCTAssertEqual(
        PlainLanguage.recoveryTargetDetail(
          volumeName: "Aurora Fedora Remix", bytes: 80 * gb, groupUUID: "791572EA-1",
          startupDisks: twin + [.init(name: "Aurora Fedora Remix", bytes: 80 * gb)],
          listsTarget: true),
        "80 GB · ID 791572EA")
      // Without a known size, a twin name alone is ambiguous.
      XCTAssertEqual(
        PlainLanguage.recoveryTargetDetail(
          volumeName: "Aurora Fedora Remix", bytes: nil, groupUUID: "791572EA-1",
          startupDisks: twin),
        "ID 791572EA")
      // No ID is known: the size is all there is to say.
      XCTAssertEqual(
        PlainLanguage.recoveryTargetDetail(
          volumeName: "Aurora Fedora Remix", bytes: 80 * gb, groupUUID: nil, startupDisks: twin),
        "80 GB")
    }

    func testKnownErrorsMapToDistinctHeadlinesAndKeepTechnicalDetail() {
      let errors: [any Error] = [
        EngineXPCSubmissionError.machineOwnerCredentialsRejected,
        EngineXPCSubmissionError.connectionFailed,
        EngineXPCSubmissionError.recoveryAuthorizationFailed,
        ClosedEngineHelperError.busy,
        ClosedEngineHelperError.unsupportedDevice("apple,j999"),
        InstallerPlanPreparationError.inventoryUnavailable,
        ArtifactStageError.digestMismatch(expected: "a", actual: "b"),
        InstallerReleaseConfigurationError.releaseResourcesUnavailable,
        SupportCatalogError.expired,
        InstallerAssetPreparationError.hostBlocked("not enabled"),
        InstallerAssetPreparationError.unsupportedDevice("apple,j999"),
        InstallerAssetPreparationError.deliveryMetadataUnavailable,
        InstallerAppErrorStub.unknown,
      ]

      var headlines = Set<String>()
      for error in errors {
        let failure = PlainLanguage.failure(for: error)
        XCTAssertFalse(failure.headline.isEmpty)
        XCTAssertFalse(failure.plainDetail.isEmpty)
        XCTAssertEqual(failure.technicalDetail, String(describing: error))
        headlines.insert(failure.headline)
      }
      XCTAssertGreaterThanOrEqual(headlines.count, 8)
    }

    func testAnOutdatedInstallerOffersTheDownloadItNeeds() {
      let url = URL(
        string: "https://downloads.example.com/installer/stable/Installer.pkg"
      )!
      let failure = PlainLanguage.failure(
        for: InstallerAssetPreparationError.installerOutdated(
          current: InstallerVersion("1.9.9")!,
          minimum: InstallerVersion("2.0.0")!,
          downloadURL: url
        )
      )

      XCTAssertEqual(failure.headline, "This installer is out of date")
      XCTAssertTrue(failure.plainDetail.contains("2.0.0"))
      XCTAssertTrue(failure.plainDetail.contains("1.9.9"))
      XCTAssertTrue(failure.plainDetail.contains("needs installer"))
      XCTAssertEqual(failure.actionURL, url)
      XCTAssertEqual(failure.actionTitle, PlainLanguage.downloadInstaller)
      XCTAssertFalse(failure.retryRecoveryAvailable)
    }

    func testFailuresWithoutAnActionCarryNoLink() {
      let failure = PlainLanguage.failure(for: SupportCatalogError.invalidSignature)

      XCTAssertNil(failure.actionURL)
      XCTAssertNil(failure.actionTitle)
    }

    func testConfirmedSnapshotConstraintsOfferAppleGuidanceWithoutRecoveryAuthorization() {
      for constraint: APFSSnapshotConstraint in [.timeMachine, .other] {
        let failure = PlainLanguage.failure(
          for: InstallerAllocationRecommendationError.snapshotConstrained(constraint)
        )

        XCTAssertEqual(
          failure.actionURL,
          URL(string: "https://support.apple.com/en-us/102154")
        )
        XCTAssertFalse(failure.retryRecoveryAvailable)
        XCTAssertFalse(failure.isBlockedModel)
      }
    }

    func testUnconfirmedAllocationFailureDoesNotOfferSnapshotCleanupAsTheFix() {
      let failure = PlainLanguage.failure(
        for: InstallerAllocationRecommendationError.noEligibleCandidate
      )

      XCTAssertNil(failure.actionURL)
      XCTAssertFalse(failure.retryRecoveryAvailable)
    }

    /// An empty channel serves a signed empty catalog; a missing channel
    /// object is a server problem, reported without its status code.
    func testAMissingChannelObjectSaysSoInsteadOfShowingAStatusCode() {
      let failure = PlainLanguage.failure(
        for: InstallerReleaseConfigurationError.unexpectedHTTPStatus(404)
      )

      XCTAssertEqual(failure.headline, "This channel’s release list wasn’t found")
      XCTAssertTrue(failure.plainDetail.contains("has no release list for this channel"))
      XCTAssertFalse(failure.plainDetail.contains("404"))
      XCTAssertFalse(failure.headline.contains("404"))
      XCTAssertEqual(
        failure.technicalDetail,
        String(describing: InstallerReleaseConfigurationError.unexpectedHTTPStatus(404))
      )
      XCTAssertTrue(try XCTUnwrap(failure.remedy).contains("Release channel"))
    }

    func testOtherServerFailuresAreDistinctFromAnEmptyChannel() {
      let failure = PlainLanguage.failure(
        for: InstallerReleaseConfigurationError.unexpectedHTTPStatus(503)
      )

      XCTAssertEqual(failure.headline, "The release server returned an error")
      XCTAssertFalse(failure.plainDetail.contains("503"))
    }

    func testAnUnreadableReleaseIsExplainedPlainly() {
      let failure = PlainLanguage.failure(
        for: InstallerReleaseConfigurationError.invalidCatalogEnvelope
      )

      XCTAssertEqual(failure.headline, "The release couldn’t be verified")
    }

    func testACatalogForAnotherChannelIsAVerificationFailure() {
      // A catalog that doesn't declare the channel it was served on, or
      // declares another one, failed verification like a bad signature.
      let failure = PlainLanguage.failure(
        for: InstallerReleaseConfigurationError.invalidCatalogChannel
      )

      XCTAssertEqual(failure.headline, "The release couldn’t be verified")
      XCTAssertEqual(
        failure.plainDetail,
        PlainLanguage.failure(for: InstallerReleaseConfigurationError.invalidCatalogSignature)
          .plainDetail)
    }

    func testRetryEligibleFailureIsFlaggedAndExplained() {
      let failure = PlainLanguage.failure(
        for: EngineXPCSubmissionError.recoveryAuthorizationFailed,
        retryRecoveryAvailable: true
      )

      XCTAssertTrue(failure.retryRecoveryAvailable)
      XCTAssertEqual(failure.headline, "Installation paused")
      XCTAssertNotNil(failure.remedy)
      XCTAssertNotNil(failure.technicalDetail)
    }

    func testBlockedDeviceIsFlaggedAsBlockedModel() {
      let failure = PlainLanguage.failure(
        for: ClosedEngineHelperError.unsupportedDevice("apple,j999")
      )

      XCTAssertTrue(failure.isBlockedModel)
      XCTAssertEqual(failure.headline, PlainLanguage.blockedHeadline)
    }

    func testHostBlockedUsesNotReadyHeadlineWithoutClaimingUnsupportedModel() {
      let reason = "Start this installer from macOS on your Mac’s internal storage."
      let failure = PlainLanguage.failure(
        for: InstallerAssetPreparationError.hostBlocked(reason)
      )

      XCTAssertFalse(failure.isBlockedModel)
      XCTAssertEqual(failure.headline, PlainLanguage.notReadyHeadline)
      XCTAssertEqual(failure.plainDetail, reason)
    }

    func testDigestShorteningKeepsBothEnds() {
      let digest = "sha256:" + String(repeating: "a", count: 56) + "beefcafe"

      let short = PlainLanguage.shortDigest(digest)

      XCTAssertTrue(short.hasPrefix("aaaaaaaa"))
      XCTAssertTrue(short.hasSuffix("beefcafe"))
      XCTAssertTrue(short.contains("…"))
      XCTAssertEqual(PlainLanguage.shortDigest("short"), "short")
    }

    func testByteFormattingIsWholeNumbers() {
      XCTAssertEqual(PlainLanguage.bytes(137_438_953_472), "137 GB")
      XCTAssertEqual(PlainLanguage.bytes(18_400_000), "18 MB")
      XCTAssertEqual(PlainLanguage.bytes(512), "512 bytes")
    }

    func testDownloadProgressKeepsOneDecimalAndNeverReachesTheTotalEarly() {
      XCTAssertEqual(
        PlainLanguage.progressBytes(completed: 120_000_000, total: 5_300_000_000),
        "120 MB of 5.3 GB")
      XCTAssertEqual(
        PlainLanguage.progressBytes(completed: 4_960_000_000, total: 5_000_000_000),
        "4.9 GB of 5.0 GB")
      XCTAssertEqual(
        PlainLanguage.progressBytes(completed: 5_000_000_000, total: 5_000_000_000),
        "5.0 GB of 5.0 GB")
      // Space amounts elsewhere stay whole numbers.
      XCTAssertEqual(PlainLanguage.bytes(4_960_000_000), "5 GB")
    }

    func testPlanAcknowledgementOnlyMentionsAResizeWhenMacOSShrinks() {
      XCTAssertTrue(PlainLanguage.planAcknowledgement(resizesMacOS: true).contains("resizing"))
      XCTAssertFalse(PlainLanguage.planAcknowledgement(resizesMacOS: false).contains("resiz"))
      XCTAssertTrue(PlainLanguage.planAcknowledgement(resizesMacOS: false).contains("backup"))
    }

    func testEncryptionCopyNamesTheCheckboxAndDefaultOnFailure() {
      XCTAssertEqual(
        PlainLanguage.encryptLinuxDiskPassword,
        "Your Aurora password unlocks the disk. You create it the first time Aurora starts."
      )
      XCTAssertFalse(PlainLanguage.encryptLinuxDiskPassword.lowercased().contains("macos"))
      // As FileVault in Setup Assistant: a recovery key, shown once.
      XCTAssertEqual(
        PlainLanguage.encryptLinuxDiskRecoveryKey,
        "After setup, Aurora shows a recovery key once. Write it down: it unlocks the disk if you forget the password."
      )
      XCTAssertEqual(
        PlainLanguage.encryptionChoiceNotRecorded,
        "The encryption choice wasn’t saved, so Aurora will encrypt its disk at first boot."
      )
      XCTAssertTrue(
        PlainLanguage.nextActionMessage(.enterRecovery, installConf: .notRecorded)
          .contains(PlainLanguage.encryptionChoiceNotRecorded))
      XCTAssertEqual(
        PlainLanguage.installConfWarning(.unconfirmed(encrypt: false)),
        PlainLanguage.encryptionOptOutRecorded)
      XCTAssertFalse(
        PlainLanguage.nextActionMessage(.enterRecovery, installConf: .unconfirmed(encrypt: false))
          .contains(PlainLanguage.encryptionChoiceNotRecorded))
      XCTAssertTrue(
        PlainLanguage.nextActionMessage(.enterRecovery, installConf: .unconfirmed(encrypt: false))
          .contains(PlainLanguage.encryptionOptOutRecorded))
    }

    func testCompletionWarningSurfacesSpeakerTuningWarnings() throws {
      let tuningWarning =
        "Speaker tuning was not collected (no audio acoustic-id). Linux will keep the built-in speakers muted."
      XCTAssertNil(PlainLanguage.completionWarning(installConf: .recorded, warnings: []))
      XCTAssertEqual(
        PlainLanguage.completionWarning(installConf: .recorded, warnings: [tuningWarning]),
        tuningWarning)
      let combined = try XCTUnwrap(
        PlainLanguage.completionWarning(installConf: .notRecorded, warnings: [tuningWarning]))
      XCTAssertTrue(combined.contains(PlainLanguage.encryptionChoiceNotRecorded))
      XCTAssertTrue(combined.contains(tuningWarning))
      XCTAssertTrue(
        PlainLanguage.nextActionMessage(
          .enterRecovery, installConf: .recorded, warnings: [tuningWarning]
        ).contains(tuningWarning))
    }

    func testPrefetchMeteredWarningAndOfflineTitle() {
      XCTAssertEqual(
        PlainLanguage.prefetchTitle(for: .waitingForNetwork),
        "Waiting for an internet connection…")
      XCTAssertEqual(
        PlainLanguage.prefetchTitle(for: .awaitingMeteredConfirmation(total: 4_000_000_000)),
        "Hotspot or metered connection")
      XCTAssertNil(PlainLanguage.prefetchMeteredWarning(for: .waitingForNetwork))
      XCTAssertNil(
        PlainLanguage.prefetchMeteredWarning(
          for: .downloading(completed: 0, total: 4_000_000_000, metered: false)))
      XCTAssertNil(PlainLanguage.prefetchMeteredWarning(for: .verified))

      let confirmSized = PlainLanguage.prefetchMeteredWarning(
        for: .awaitingMeteredConfirmation(total: 4_000_000_000))
      XCTAssertNotNil(confirmSized)
      XCTAssertTrue(confirmSized?.contains("hotspot or metered") == true)
      XCTAssertTrue(confirmSized?.contains(PlainLanguage.bytes(4_000_000_000)) == true)
      XCTAssertTrue(confirmSized?.contains("Nothing downloads until you confirm") == true)

      let confirmUnsized = PlainLanguage.prefetchMeteredWarning(
        for: .awaitingMeteredConfirmation(total: 0))
      XCTAssertNotNil(confirmUnsized)
      XCTAssertTrue(confirmUnsized?.contains("gigabytes") == true)
      XCTAssertTrue(confirmUnsized?.contains("Nothing downloads until you confirm") == true)

      let sizedWarning = PlainLanguage.prefetchMeteredWarning(
        for: .downloading(completed: 500_000_000, total: 4_000_000_000, metered: true))
      XCTAssertNotNil(sizedWarning)
      XCTAssertTrue(sizedWarning?.contains("hotspot or metered") == true)
      XCTAssertTrue(sizedWarning?.contains(PlainLanguage.bytes(4_000_000_000)) == true)

      let unsizedWarning = PlainLanguage.prefetchMeteredWarning(
        for: .downloading(completed: 0, total: 0, metered: true))
      XCTAssertNotNil(unsizedWarning)
      XCTAssertTrue(unsizedWarning?.contains("hotspot or metered") == true)
      XCTAssertTrue(unsizedWarning?.contains("gigabytes") == true)
    }

    func testCopyAuditOmitsAsahiExceptTheInstallerEngine() throws {
      let tests = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
      let roots = [
        tests.appendingPathComponent("Sources/AuroraInstallerUXCore"),
        tests.appendingPathComponent("Sources/AuroraAppleInstallerApp"),
      ]
      var offenders = [String]()
      for root in roots {
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let file = files?.nextObject() as? URL {
          guard file.pathExtension == "swift" else { continue }
          let text = try String(contentsOf: file, encoding: .utf8)
          for snippet in swiftStringLiterals(in: text) {
            guard snippet.localizedCaseInsensitiveContains("asahi") else { continue }
            if snippet.localizedCaseInsensitiveContains("Asahi installer") {
              continue
            }
            offenders.append("\(file.lastPathComponent): \(snippet)")
          }
        }
      }
      XCTAssertTrue(offenders.isEmpty, offenders.joined(separator: "\n"))
    }

    private func swiftStringLiterals(in text: String) -> [String] {
      var literals = [String]()
      var index = text.startIndex
      while index < text.endIndex {
        if text[index] == "\"" {
          let start = index
          index = text.index(after: index)
          var escaped = false
          while index < text.endIndex {
            let character = text[index]
            if escaped {
              escaped = false
            } else if character == "\\" {
              escaped = true
            } else if character == "\"" {
              literals.append(String(text[start...index]))
              index = text.index(after: index)
              break
            }
            index = text.index(after: index)
          }
          continue
        }
        index = text.index(after: index)
      }
      return literals
    }
  }

  private enum InstallerAppErrorStub: Error {
    case unknown
  }
#endif
