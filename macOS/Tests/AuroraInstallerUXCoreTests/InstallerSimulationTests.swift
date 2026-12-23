#if DEBUG && os(macOS)
  import Foundation
  import AuroraAppleInstallerTrustCore
  import XCTest
  @testable import AuroraInstallerUXCore

  @MainActor
  final class InstallerSimulationTests: XCTestCase {
    func testReserveColorPreviewCrossesBoundaryAndClearsAgain() async {
      let session = InstallerSession(
        environment: InstallerSimulationEnvironment(scenario: .reserveColorPreview, delay: .zero))
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      for size: UInt64 in [42_000_000_000, 43_000_000_000, 42_000_000_000] {
        await session.replan(auroraBytes: size)
        guard case .planReview(let plan, _) = session.phase else {
          return XCTFail("Expected disk review")
        }
        XCTAssertEqual(plan.auroraBytes, size)
        XCTAssertEqual(plan.macOSSpaceCaution(for: size) != nil, size > 42_000_000_000)
      }
    }

    func testMacOSAlreadyBelowItsReserveIsRefusedWithTheDeficit() async {
      // As in the planner: no space can be taken from macOS, so the shortfall
      // is Aurora's 40 GB minimum plus the 3 GB below the 38 GB reserve.
      let session = InstallerSession(
        environment: InstallerSimulationEnvironment(scenario: .lowReserve, delay: .zero))
      await session.inspect()
      await session.continueToPlan()
      guard case .failed(let failure) = session.phase else {
        return XCTFail("Expected a refusal")
      }
      XCTAssertEqual(failure.headline, "Free up at least 43 GB to install Aurora")
      XCTAssertFalse(session.hasExecutionStarted)
    }

    func testTightDiskSimulationKeepsHardMacOSReserve() async {
      let session = InstallerSession(
        environment: InstallerSimulationEnvironment(scenario: .tightDisk, delay: .zero))
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      await session.replan(auroraBytes: 55_000_000_000)
      guard case .planReview(let plan, _) = session.phase else {
        return XCTFail("Expected disk review")
      }
      XCTAssertEqual(plan.maximumBytes, 42_000_000_000)
      XCTAssertEqual(plan.auroraBytes, plan.maximumBytes)
      XCTAssertEqual(plan.macOSFreeBeforeAllocationBytes! - plan.auroraBytes, 38_000_000_000)
    }

    func testGenericAndQuantifiedPlanningFailuresRemainDistinct() async {
      for (scenario, headline) in [
        (InstallerSimulationScenario.planFailure, "There isn’t enough usable disk space"),
        (.insufficientSpace, "Free up at least 6 GB to install Aurora"),
      ] {
        let session = InstallerSession(
          environment: InstallerSimulationEnvironment(scenario: scenario, delay: .zero))
        await session.inspect()
        await session.continueToPlan()
        guard case .failed(let failure) = session.phase else { return XCTFail(scenario.title) }
        XCTAssertEqual(failure.headline, headline)
        XCTAssertFalse(session.hasExecutionStarted)
      }
    }

    func testDiskAlignmentDoesNotClaimSelected180GBIsACapacityLimit() async throws {
      let environment = InstallerSimulationEnvironment(scenario: .allocationAligned, delay: .zero)
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      session.setAcknowledged(true)
      await session.replan(auroraBytes: 180_000_000_000)
      guard case .planReview(let plan, let acknowledged) = session.phase else {
        return XCTFail("Expected disk review")
      }
      XCTAssertNotEqual(plan.auroraBytes, 180_000_000_000)
      XCTAssertEqual(DiskSizeInput().display(plan.auroraBytes), "180")
      XCTAssertNil(session.allocationNotice)
      XCTAssertFalse(acknowledged)
    }

    func testTheThreeChannelStatesPreviewDistinctly() async throws {
      let expected: [(InstallerSimulationScenario, ReleaseChannelAvailability, String, String)] = [
        (
          .noMacRelease, .noRelease, "Nightly (No Mac release yet)",
          "No Mac release on this channel yet"
        ),
        (
          .modelNotOnChannel,
          .modelUnavailable(
            supportedDeviceIdentifiers: InstallerSimulationEnvironment.simulatedCatalogDevices),
          "Nightly (Not available for this Mac)", PlainLanguage.blockedHeadline
        ),
        (
          .channelUnreachable, .checkFailed(.network), "Nightly (Couldn’t load)",
          "This channel’s release list wasn’t found"
        ),
      ]
      for (scenario, availability, menuItem, headline) in expected {
        let session = InstallerSession(
          environment: InstallerSimulationEnvironment(scenario: scenario, delay: .zero))
        await session.inspect()
        await session.refreshChannelAvailability()
        XCTAssertEqual(session.channelAvailability[.testing], availability, scenario.title)
        XCTAssertEqual(session.channelAvailability[.stable], .noRelease, scenario.title)
        let item = PlainLanguage.channelMenuItem(.testing, availability: availability)
        XCTAssertEqual(item, menuItem, scenario.title)
        await session.continueToPlan()
        guard case .failed(let failure) = session.phase else {
          return XCTFail(scenario.title)
        }
        XCTAssertEqual(failure.headline, headline, scenario.title)
      }
    }

    func testTheSimulatedMacDefaultsToEdgeOnlyWhereEdgeProvesIt() async throws {
      // Today's simulated channels carry no Edge release, so the simulated Mac
      // opens on Nightly, as a Mac Edge doesn't support does.
      let today = InstallerSession(
        environment: InstallerSimulationEnvironment(scenario: .success, delay: .zero))
      await today.inspect()
      await today.refreshChannelAvailability()
      let todaysEdge = try XCTUnwrap(today.edgeCheck)
      XCTAssertEqual(todaysEdge, EdgeCatalogCheck(availability: .notPublished))
      XCTAssertEqual(today.channelAvailability[.edge], .notPublished)
      XCTAssertEqual(
        ReleaseChannelPreference.launchDefault(descriptorDefault: .testing, edge: todaysEdge),
        .testing)
      XCTAssertEqual(InstallerSimulationEnvironment.launchChannel, .testing)

      let expected: [(EdgeCatalogCheck, ReleaseChannel, String)] = [
        (EdgeCatalogCheck(availability: .available, qualifiesThisMac: true), .edge, "Edge"),
        // Listed but not family-qualified: selectable, not the default.
        (EdgeCatalogCheck(availability: .available), .testing, "Edge"),
        (EdgeCatalogCheck(availability: .noRelease), .testing, "Edge (No release)"),
        (
          EdgeCatalogCheck(
            availability: .modelUnavailable(supportedDeviceIdentifiers: ["apple,j700"])),
          .testing, "Edge (Not available for this Mac)"
        ),
        // A failed check keeps the descriptor default while Edge stays selectable.
        (
          EdgeCatalogCheck(availability: .checkFailed(.network)), .testing,
          "Edge (Couldn’t load)"
        ),
        (
          EdgeCatalogCheck(availability: .checkFailed(.verification)), .testing,
          "Edge (Couldn’t verify)"
        ),
      ]
      for (edge, channel, menuItem) in expected {
        let session = InstallerSession(
          environment: InstallerSimulationEnvironment(scenario: .success, edge: edge, delay: .zero))
        await session.inspect()
        await session.refreshChannelAvailability()
        // The menu and the default come from the same read.
        XCTAssertEqual(session.edgeCheck, edge, menuItem)
        XCTAssertEqual(session.channelAvailability[.edge], edge.availability, menuItem)
        XCTAssertEqual(session.channelAvailability[.testing], .available, menuItem)
        let decided = ReleaseChannelPreference.launchDefault(
          descriptorDefault: .testing, edge: try XCTUnwrap(session.edgeCheck))
        XCTAssertEqual(decided, channel, menuItem)
        XCTAssertEqual(
          PlainLanguage.channelMenuItem(.edge, availability: edge.availability), menuItem)
        XCTAssertTrue(
          PlainLanguage.channelMenuItemEnabled(
            .edge, selected: decided, availability: edge.availability),
          menuItem)
      }

      // The window's channel is the one the simulated preparation reads.
      let environment = InstallerSimulationEnvironment(
        scenario: .success, channel: .edge,
        edge: EdgeCatalogCheck(availability: .available, qualifiesThisMac: true), delay: .zero)
      let session = InstallerSession(environment: environment)
      await session.inspect()
      await session.continueToPlan()
      session.continueToPlanReview()
      guard case .planReview = session.phase else { return XCTFail("Expected disk review") }
      XCTAssertEqual(environment.channel, .edge)
    }

    func testChannelPickerIsEnabledWhenSignedEdgeCatalogExists() async throws {
      for qualifies in [false, true] {
        let edge = EdgeCatalogCheck(availability: .available, qualifiesThisMac: qualifies)
        let session = InstallerSession(
          environment: InstallerSimulationEnvironment(
            scenario: .success, edge: edge, delay: .zero))
        await session.inspect()
        await session.refreshChannelAvailability()

        XCTAssertTrue(session.canChangeChannel)
        let decided = ReleaseChannelPreference.launchDefault(
          descriptorDefault: .testing, edge: try XCTUnwrap(session.edgeCheck))
        XCTAssertEqual(decided, qualifies ? .edge : .testing)
        XCTAssertNil(
          PlainLanguage.channelMenuLockReason(
            choosingSystem: false, removalNeedsReview: false, showsRemoval: false,
            isSimulation: false, channelResolved: true,
            sessionCanChangeChannel: session.canChangeChannel,
            installationStarted: session.hasExecutionStarted || session.isExecuting,
            recoveryActive: session.recoveryAccount != nil,
            editingOrPromptActive: session.isEditingSize || session.credentialSheet.context != nil))

        let visible = DeveloperMode.menuChannels(isOn: false, inUse: decided)
        XCTAssertEqual(visible, [.stable, .rc, .testing, .edge])
        XCTAssertEqual(
          visible.map(PlainLanguage.badge(for:)), ["Stable", "Beta", "Nightly", "Edge"])
        for option in visible {
          XCTAssertTrue(
            PlainLanguage.channelMenuItemEnabled(
              option, selected: decided, availability: session.channelAvailability[option]))
        }
      }
    }

    func testAnExistingInstallationsPlanReadsTheChannelItCameFrom() async throws {
      // On a Mac Edge proves, a new installation opens on Edge, but Reset and
      // Update Boot Loader read the installation's recorded channel, or
      // Nightly when none was recorded.
      let proven = EdgeCatalogCheck(availability: .available, qualifiesThisMac: true)
      let cases: [(ReleaseChannel?, ReleaseChannel)] = [
        (nil, .testing), (.testing, .testing), (.edge, .edge),
      ]
      for (installed, expected) in cases {
        for updatingBootLoader in [true, false] {
          let label = "\(String(describing: installed)) update=\(updatingBootLoader)"
          let session = InstallerSession(
            environment: InstallerSimulationEnvironment(
              scenario: .partitions, edge: proven, installedChannel: installed, delay: .zero))
          await session.inspect()
          guard case .partitions(_, let layout) = session.phase,
            let row = layout.rows.first(where: { $0.reset?.isAvailable == true })
          else { return XCTFail("Expected an installation to reset: \(label)") }
          XCTAssertNil(session.existingInstallationChannel, label)
          if updatingBootLoader {
            await session.updateBootLoader(row.id)
          } else {
            await session.reset(row.id)
          }
          XCTAssertEqual(session.existingInstallationChannel, expected, label)
          // The masthead names it, so a Nightly plan for an Edge install shows.
          XCTAssertEqual(
            PlainLanguage.mastheadChannelLabel(
              session.existingInstallationChannel, existingInstallation: true),
            PlainLanguage.badge(for: expected), label)
        }
      }

      // A new installation beside it reads the window's channel.
      let session = InstallerSession(
        environment: InstallerSimulationEnvironment(
          scenario: .partitions, edge: proven, installedChannel: .testing, delay: .zero))
      await session.inspect()
      guard case .partitions(_, let layout) = session.phase, let option = layout.options.first
      else { return XCTFail("Expected space for a new installation") }
      await session.install(into: option.target)
      XCTAssertNil(session.existingInstallationChannel)
    }

    func testSyntheticJournalPassesRealDecoder() throws {
      let data = InstallerSimulationEnvironment.journalLines.reduce(into: Data()) { $0.append($1) }
      let transcript = try AppleInstallerTrustCore().validateEngineTranscript(data)
      XCTAssertEqual(transcript.checkpoints.count, 3)
      XCTAssertEqual(transcript.completion, .awaitingRecovery)
    }

    func testEveryScenarioReachesItsExpectedOutcome() async throws {
      for scenario in InstallerSimulationScenario.allCases {
        let environment = InstallerSimulationEnvironment(scenario: scenario, delay: .zero)
        XCTAssertTrue(environment.isSimulation)
        let session = InstallerSession(environment: environment)
        await session.inspect()
        switch scenario {
        case .unsupported, .engineUnavailable:
          guard case .unsupported(let failure) = session.phase else {
            return XCTFail(scenario.title)
          }
          if scenario == .unsupported {
            XCTAssertTrue(failure.isBlockedModel)
            XCTAssertTrue(failure.plainDetail.contains("apple,j999"), failure.plainDetail)
            let remedy = try XCTUnwrap(failure.remedy)
            XCTAssertTrue(remedy.contains("Supported Macs (65)"), remedy)
            XCTAssertTrue(
              remedy.contains("M5: Mac mini, Mac Studio, MacBook Air, MacBook Pro."), remedy)
            XCTAssertTrue(remedy.contains("A18 Pro: MacBook Neo"), remedy)
            XCTAssertTrue(remedy.contains("M3: iMac, Mac Studio, MacBook Air, MacBook Pro"), remedy)
            XCTAssertTrue(
              remedy.contains("M4: iMac, Mac mini, Mac Studio, MacBook Air, MacBook Pro"), remedy)
            XCTAssertTrue(
              remedy.contains("M5: Mac mini, Mac Studio, MacBook Air, MacBook Pro. M6:"),
              remedy)
          }
          XCTAssertFalse(session.canStartInstallation)
          continue
        case .existingInstall:
          guard case .existingInstallRefused = session.phase else { return XCTFail(scenario.title) }
          continue
        case .partitions, .partitionsFreeAfterMacOS, .partitionsTwoMacOS, .partitionsNoRoom,
          .partitionsMovedStartupVolume:
          // Each option goes through the usual size screen and install, then
          // Recovery; Reset ends installed, with no Recovery step.
          guard case .partitions(_, let layout) = session.phase else {
            return XCTFail(scenario.title)
          }
          XCTAssertTrue(layout.isComplex, scenario.title)
          XCTAssertEqual(layout.options.isEmpty, scenario == .partitionsNoRoom, scenario.title)
          XCTAssertEqual(layout.noRoomReason != nil, scenario == .partitionsNoRoom)
          let dummy = try MachineOwnerAuthorization(
            username: "simulation", password: Data("simulation-only".utf8))
          for option in layout.options {
            let attempt = InstallerSession(
              environment: InstallerSimulationEnvironment(scenario: scenario, delay: .zero))
            await attempt.inspect()
            await attempt.install(into: option.target)
            attempt.continueToPlanReview()
            guard case .planReview(let plan, _) = attempt.phase else {
              return XCTFail("\(scenario.title): \(option.title)")
            }
            XCTAssertLessThanOrEqual(plan.maximumBytes, option.maximumBytes)
            XCTAssertEqual(plan.allocationSource == .freeExtent, option.kind == .freeSpace)
            // A chosen free extent is fixed: no slider and no size to edit,
            // only the breakdown. Only a shrink has a size to choose, when its
            // range has room to move.
            XCTAssertEqual(
              plan.isResizable,
              option.kind == .shrink && plan.minimumBytes < plan.maximumBytes, option.title)
            if option.kind == .freeSpace {
              XCTAssertEqual(plan.auroraBytes, option.maximumBytes, option.title)
              XCTAssertEqual(plan.minimumBytes, plan.maximumBytes, option.title)
              XCTAssertNotNil(plan.fixedExtentSummary, option.title)
            } else {
              XCTAssertNil(plan.fixedExtentSummary, option.title)
            }
            attempt.setAcknowledged(true)
            attempt.approve()
            attempt.presentInstallCredentials()
            await attempt.submit(dummy)
            guard case .awaitingRecovery = attempt.phase else {
              return XCTFail("\(scenario.title): \(option.title)")
            }
          }
          if let row = layout.rows.first(where: { $0.reset?.isAvailable == true }) {
            await session.reset(row.id)
            session.continueToPlanReview()
            session.setAcknowledged(true)
            session.approve()
            session.presentInstallCredentials()
            await session.submit(dummy)
            guard case .done(let completion) = session.phase else {
              return XCTFail("\(scenario.title): reset")
            }
            XCTAssertEqual(completion.nextAction, .verifyInstalledSystem)
          }
          continue
        default: break
        }
        await session.continueToPlan()
        switch scenario {
        case .downloadFailure, .invalidDownload, .outdatedInstaller, .planFailure,
          .insufficientSpace, .lowReserve,
          .noMacRelease, .modelNotOnChannel, .channelUnreachable:
          guard case .failed = session.phase else { return XCTFail(scenario.title) }
          XCTAssertFalse(session.hasExecutionStarted)
          XCTAssertTrue(session.canInspect)
          continue
        default: break
        }
        session.continueToPlanReview()
        if scenario == .allocationClamped {
          session.setAcknowledged(true)
          await session.replan(auroraBytes: 650_000_000_000)
          guard case .planReview(let plan, let acknowledged) = session.phase else {
            return XCTFail(scenario.title)
          }
          XCTAssertEqual(plan.auroraBytes, 137_438_953_472)
          XCTAssertEqual(plan.maximumBytes, plan.auroraBytes)
          XCTAssertFalse(acknowledged)
          XCTAssertEqual(session.planRevision, 2)
          XCTAssertNotNil(session.allocationNotice)
        }
        session.setAcknowledged(true)
        session.approve()
        if scenario == .approvalChanged {
          guard case .failed = session.phase else { return XCTFail(scenario.title) }
          XCTAssertFalse(environment.hasApprovedPlan)
          continue
        }
        if scenario == .missingHelper {
          XCTAssertFalse(session.canStartInstallation)
          XCTAssertTrue(session.canEditPlan)
          continue
        }
        session.presentInstallCredentials()
        let dummy = try MachineOwnerAuthorization(
          username: "simulation", password: Data("simulation-only".utf8))
        await session.submit(dummy)
        if scenario == .credentialsRejected {
          XCTAssertEqual(session.credentialSheet.context?.error, .credentialsRejected)
          XCTAssertFalse(session.hasExecutionStarted)
          await session.submit(dummy)
        }
        if scenario == .spaceChanged {
          guard case .failed(let failure) = session.phase else { return XCTFail(scenario.title) }
          XCTAssertTrue(failure.replanAvailable)
          XCTAssertTrue(failure.plainDetail.contains("The disk wasn’t changed."))
          XCTAssertFalse(session.hasExecutionStarted)
          XCTAssertTrue(session.canInspect)
          await session.replanAfterEngineRefusal()
          guard case .planReview(let plan, let acknowledged) = session.phase else {
            return XCTFail(scenario.title)
          }
          XCTAssertEqual(plan.auroraBytes, 133_000_000_000)
          XCTAssertFalse(acknowledged)
          XCTAssertFalse(environment.hasApprovedPlan)
          XCTAssertEqual(
            session.allocationNotice,
            "Space for Aurora changed from 137 GB to 133 GB. Check the new size before you install."
          )
          session.setAcknowledged(true)
          session.approve()
          session.presentInstallCredentials()
          await session.submit(dummy)
        }
        if scenario == .recoveryRetry {
          XCTAssertTrue(session.canRetryRecoveryAuthorization)
          XCTAssertFalse(session.canInspect)
          session.presentRecoveryRetryCredentials()
          await session.submit(dummy)
        }
        switch scenario {
        case .connectionLost, .emptyReply, .helperFailure, .manualRecovery:
          guard case .failed(let failure) = session.phase else { return XCTFail(scenario.title) }
          XCTAssertFalse(failure.plainDetail.contains("Nothing was changed"))
          XCTAssertFalse(session.canInspect)
          XCTAssertFalse(session.canRetryRecoveryAuthorization)
          if scenario != .manualRecovery { XCTAssertEqual(session.journal.checkpoints.count, 1) }
        case .completed:
          guard case .done = session.phase else { return XCTFail(scenario.title) }
        default:
          guard case .awaitingRecovery = session.phase else { return XCTFail(scenario.title) }
          if scenario == .success { XCTAssertEqual(session.journal.checkpoints.count, 3) }
          XCTAssertEqual(session.shutDown(), scenario != .shutdownFailure)
          XCTAssertTrue(
            try XCTUnwrap(session.shutdownMessage).contains(
              scenario == .shutdownFailure ? "Simulated shutdown failed" : "Simulation complete"))
        }
      }
    }

    func testFreeExtentCanGrowWithoutChangingMacOSOrTotalCapacity() async throws {
      let environment = InstallerSimulationEnvironment(scenario: .freeSpace, delay: .zero)
      let first = try await environment.preparePlan(auroraBytes: nil, progress: { _ in })
      let next = try await environment.preparePlan(
        auroraBytes: 600_000_000_000, progress: { _ in })
      guard case .plan(let initial) = first, case .plan(let larger) = next else {
        return XCTFail("Expected plans")
      }
      XCTAssertEqual(initial.diskTotalBytes, larger.diskTotalBytes)
      XCTAssertEqual(larger.auroraBytes, 600_000_000_000)
      XCTAssertEqual(larger.macOSBytes(for: larger.auroraBytes), 100_000_000_000)
      XCTAssertEqual(larger.unallocatedBytes(for: larger.auroraBytes), 200_000_000_000)
      XCTAssertGreaterThan(larger.maximumBytes, initial.auroraBytes + 100_000_000_000)
    }

    func testCancelledSimulationCannotPrepareOrExecute() async throws {
      let environment = InstallerSimulationEnvironment(scenario: .success, delay: .zero)
      environment.cancel()
      do {
        _ = try await environment.inspect()
        XCTFail("Cancelled simulation should stop")
      } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testRecoveryRetryDoesNotReplayDiskWork() async throws {
      let environment = InstallerSimulationEnvironment(scenario: .recoveryRetry, delay: .zero)
      try environment.approve()
      let result = try await environment.execute(
        operation: .retryRecoveryAuthorization,
        authorization: MachineOwnerAuthorization(
          username: "simulation", password: Data("dummy".utf8)),
        encryptLinuxDisk: true,
        journal: { _ in XCTFail("Recovery retry must not simulate another disk write") })
      XCTAssertEqual(result.nextAction, .enterRecovery)
    }

    func testEmptyChannelsSwitchBackToNightlyAndLockedStates() async throws {
      // Locked menu states explain why changing channels is paused.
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
          choosingSystem: false, removalNeedsReview: false, showsRemoval: false,
          isSimulation: false, channelResolved: false, sessionCanChangeChannel: true),
        "Checking this Mac and available channels…")

      // Picking an empty channel (Stable, Beta, or Edge) stays selectable and
      // explains why nothing is available instead of silently disabling it.
      let store = ReleaseChannelPreference.Store()
      let preference = ReleaseChannelPreference(store: store, deviceIdentifier: "apple,j700")
      for emptyChannel in [ReleaseChannel.stable, .rc, .edge] {
        preference.select(emptyChannel)
        XCTAssertEqual(preference.resolve(descriptorDefault: .testing), emptyChannel)
        let session = InstallerSession(
          environment: InstallerSimulationEnvironment(
            scenario: .noMacRelease, channel: emptyChannel, delay: .zero))
        await session.inspect()
        await session.refreshChannelAvailability()
        XCTAssertTrue(session.canChangeChannel)
        XCTAssertTrue(
          PlainLanguage.channelMenuItemEnabled(
            emptyChannel, selected: emptyChannel,
            availability: session.channelAvailability[emptyChannel]))
        await session.continueToPlan()
        guard case .failed(let failure) = session.phase else {
          return XCTFail("Expected plain explanation for \(emptyChannel)")
        }
        XCTAssertEqual(failure.headline, "No Mac release on this channel yet")
      }

      // Switching back to Nightly clears the refusal and produces a plan.
      preference.select(.testing)
      XCTAssertEqual(preference.resolve(descriptorDefault: .testing), .testing)
      let nightly = InstallerSession(
        environment: InstallerSimulationEnvironment(
          scenario: .success, channel: .testing, delay: .zero))
      await nightly.inspect()
      await nightly.continueToPlan()
      nightly.continueToPlanReview()
      guard case .planReview = nightly.phase else {
        return XCTFail("Expected plan review after switching back to Nightly")
      }
      XCTAssertNil(
        PlainLanguage.channelMenuLockReason(
          choosingSystem: false, removalNeedsReview: false, showsRemoval: false,
          isSimulation: false, channelResolved: true,
          sessionCanChangeChannel: nightly.canChangeChannel,
          installationStarted: nightly.hasExecutionStarted || nightly.isExecuting,
          recoveryActive: nightly.recoveryAccount != nil,
          editingOrPromptActive: nightly.isEditingSize
            || nightly.credentialSheet.context != nil))
    }
  }
#endif
