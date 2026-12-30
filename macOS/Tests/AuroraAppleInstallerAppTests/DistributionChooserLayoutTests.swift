#if os(macOS)
  import AppKit
  import AuroraAppleInstallerTrustCore
  import SwiftUI
  import XCTest
  @testable import AuroraAppleInstallerApp

  @MainActor
  final class DistributionChooserLayoutTests: XCTestCase {
    private typealias Layout = DistributionChooserLayout

    /// The window's minimum and default content sizes.
    private static let sizes = [CGSize(width: 800, height: 580), CGSize(width: 840, height: 680)]
    /// Today's four, plus Omarchy, plus repeats to stand in for later
    /// distributions, plus the test-only SteamOS and Omarchy Next. Repeats
    /// share a name, which is all layout needs.
    private static let lists: [[DistributionDescriptor]] = [
      [.fedora, .arch, .nixos, .debian],
      [.fedora, .arch, .nixos, .debian, .omarchy],
      [.fedora, .arch, .nixos, .debian, .omarchy, .fedora, .arch, .nixos],
      DistributionFixtures.registry,
    ]

    @MainActor private final class Hosted {
      let window: NSWindow
      let view: NSView
      var frames: [String: CGRect] = [:]
      /// The frames after further layout, unlike `frames`.
      var latestFrames: [String: CGRect] { box.frames }
      private let box = FrameBox()
      var bounds: CGRect { view.bounds }

      init(
        size: CGSize, distributions: [DistributionDescriptor],
        selection: AuroraInstallationSelection, flavour: InstallerFlavour = .featuringOmarchy,
        channel: ReleaseChannel? = nil,
        availability: [ReleaseChannel: ReleaseChannelAvailability] = [:]
      ) {
        window = NSWindow(
          contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        let box = self.box
        let hosting = NSHostingView(
          rootView: AuroraWelcomeView(
            selection: .constant(selection), device: .simulation,
            channel: channel, availability: availability,
            distributions: distributions, onContinue: {},
            onLayoutFrame: { id, frame in box.frames[id] = frame }
          )
          .environment(\.colorScheme, .light)
          // The chooser's layout, whichever flavour this build is.
          .environment(\.installerFlavour, flavour)
          .frame(width: size.width, height: size.height))
        // The window keeps its size, as the app's window does, instead of
        // growing to the page's ideal height: the page's scroll view would
        // otherwise ask for all of its content and push the footer off.
        hosting.sizingOptions = []
        hosting.frame = CGRect(origin: .zero, size: size)
        window.contentView = hosting
        view = hosting
        for _ in 0..<10 {
          hosting.layoutSubtreeIfNeeded()
          RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        frames = box.frames
      }
    }

    @MainActor private final class FrameBox {
      var frames: [String: CGRect] = [:]
    }

    private func host(
      _ size: CGSize, _ distributions: [DistributionDescriptor],
      selection: AuroraInstallationSelection = AuroraInstallationSelection(),
      flavour: InstallerFlavour = .featuringOmarchy
    ) -> Hosted {
      Hosted(size: size, distributions: distributions, selection: selection, flavour: flavour)
    }

    func testTilesAreEqualFixedSizeAndWrapFourToARow() throws {
      for size in Self.sizes {
        for list in Self.lists {
          let listed = AuroraWelcomeView.listDistributions(list, in: .featuringOmarchy)
          let hosted = host(size, list)
          defer { hosted.window.close() }
          let label = "\(listed.count) of \(list.count) at \(size)"
          let choices = try XCTUnwrap(hosted.frames["choices"], label)
          let tiles = try listed.indices.map {
            try XCTUnwrap(hosted.frames["tile-\($0)"], "\(label): tile \($0) not laid out")
          }
          let rows = Layout.rows(count: listed.count, maxPerRow: Layout.tilesPerRow)
          for row in rows {
            let expectedWidth =
              (choices.width - Layout.tileSpacing * CGFloat(row.count - 1)) / CGFloat(row.count)
            let tops = Set(row.map { tiles[$0].minY.rounded() })
            XCTAssertEqual(tops.count, 1, "\(label): a row's tiles share their top")
            XCTAssertEqual(
              tiles[row.first!].minX, choices.minX, accuracy: 1.0, "\(label): row leading-aligned")
            XCTAssertEqual(
              tiles[row.last!].maxX, choices.maxX, accuracy: 1.0, "\(label): row spans full width")
            for index in row {
              XCTAssertEqual(tiles[index].width, expectedWidth, accuracy: 1.0, label)
              XCTAssertEqual(tiles[index].height, Layout.tileHeight, accuracy: 0.5, label)
            }
          }
          // Every row stays within the window's edges.
          XCTAssertLessThanOrEqual(choices.maxX, size.width, label)
        }
      }
    }

    /// A scroll bar must not change the content's width: the desktop pictures
    /// follow the width, so the page would switch between fitting and not
    /// fitting without end (macOS then shows a beachball). Nor may the content
    /// leave the title's left edge when the bar takes no room.
    func testTheScrollBarNeverMovesOrNarrowsTheContent() throws {
      func scrollViews(_ view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
      }
      for style in [NSScroller.Style.legacy, .overlay] {
        for height in stride(from: CGFloat(600), through: 720, by: 3) {
          let label = "\(style == .legacy ? "permanent" : "automatic") at \(height)"
          let hosted = host(
            CGSize(width: 840, height: height), DistributionRegistry.all, flavour: .aurora)
          defer { hosted.window.close() }
          let scrolls = scrollViews(hosted.view)
          XCTAssertFalse(scrolls.isEmpty, label)
          for scroll in scrolls { scroll.scrollerStyle = style }
          for _ in 0..<5 {
            hosted.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
          }
          let choices = try XCTUnwrap(hosted.latestFrames["choices"], label)
          XCTAssertEqual(choices.width, 840 - 2 * 40, accuracy: 0.5, label)
          XCTAssertEqual(choices.minX, 40, accuracy: 0.5, label)
        }
      }
    }

    /// Omarchy's tile is one of the grid's, with the same size, and its name
    /// and note stay inside it.
    func testTheLinkTileSitsInTheGrid() throws {
      let list = DistributionRegistry.all
      let listed = AuroraWelcomeView.listDistributions(list, in: .aurora)
      XCTAssertEqual(listed.map(\.id), ["fedora", "arch", "nixos", "debian", "ubuntu"])
      for size in Self.sizes {
        for selection in [AuroraDistribution.fedora, .omarchy] {
          let hosted = host(
            size, list, selection: AuroraInstallationSelection(distribution: selection),
            flavour: .aurora)
          defer { hosted.window.close() }
          XCTAssertNil(hosted.frames["hero"], "\(size)")
          let tiles = try (0...listed.count).map { try XCTUnwrap(hosted.frames["tile-\($0)"]) }
          XCTAssertNil(hosted.frames["tile-\(listed.count + 1)"], "\(size)")
          for tile in tiles {
            XCTAssertEqual(tile.width, tiles[0].width, accuracy: 1, "\(size)")
            XCTAssertEqual(tile.height, Layout.tileHeight, accuracy: 0.5, "\(size)")
          }
          let title = try XCTUnwrap(hosted.frames["tile-title-\(listed.count)"])
          XCTAssertTrue(tiles[listed.count].contains(title), "\(size)")
        }
      }
    }

    func testOtherDistributionsOmitsFeaturedHeroAndCentersCards() throws {
      let withOmarchy: [DistributionDescriptor] = [.omarchy, .fedora, .arch, .nixos]
      let listed = AuroraWelcomeView.listDistributions(withOmarchy, in: .featuringOmarchy)
      XCTAssertEqual(listed.map(\.id), ["fedora", "arch", "nixos"])

      let hosted = host(Self.sizes[1], withOmarchy, selection: AuroraInstallationSelection(.fedora))
      defer { hosted.window.close() }
      let choices = try XCTUnwrap(hosted.frames["choices"])
      let tiles = try listed.indices.map { try XCTUnwrap(hosted.frames["tile-\($0)"]) }
      XCTAssertNil(hosted.frames["tile-3"], "Omarchy card omitted from Other distributions")
      XCTAssertEqual(
        tiles.first!.minX, choices.minX, accuracy: 1.0, "3 distribution cards leading-aligned")
      XCTAssertEqual(
        tiles.last!.maxX, choices.maxX, accuracy: 1.0, "3 distribution cards span column")

      // Fedora's 3 desktops and Omarchy Next's 2 desktops each fill the full column evenly.
      let kde = try XCTUnwrap(hosted.frames["desktop-kde"])
      let minimal = try XCTUnwrap(hosted.frames["desktop-minimal"])
      XCTAssertEqual(kde.width, minimal.width, accuracy: 1.0)
      XCTAssertEqual(kde.minX, choices.minX, accuracy: 1.0, "3 desktops leading-aligned")
      XCTAssertEqual(minimal.maxX, choices.maxX, accuracy: 1.0, "3 desktops span full width")

      let twoDesktopHost = host(
        Self.sizes[1], DistributionFixtures.registry,
        selection: AuroraInstallationSelection(DistributionFixtures.omarchyNext))
      defer { twoDesktopHost.window.close() }
      let twoChoices = try XCTUnwrap(twoDesktopHost.frames["choices"])
      let hypr = try XCTUnwrap(twoDesktopHost.frames["desktop-hyprland"])
      let niri = try XCTUnwrap(twoDesktopHost.frames["desktop-niri"])
      XCTAssertEqual(hypr.width, niri.width, accuracy: 1.0)
      XCTAssertEqual(hypr.minX, twoChoices.minX, accuracy: 1.0, "2 desktops leading-aligned")
      XCTAssertEqual(niri.maxX, twoChoices.maxX, accuracy: 1.0, "2 desktops span full width")
    }

    func testEveryTileTitleFitsItsTileWithoutTruncation() throws {
      // Body text in the medium weight, as InstallerTheme.label sets it.
      let font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
      for distribution in DistributionRegistry.all + DistributionFixtures.registry {
        let width = (distribution.shortTitle as NSString).size(withAttributes: [.font: font]).width
        XCTAssertLessThanOrEqual(width, Layout.tileTextWidth, distribution.shortTitle)
      }
      for size in Self.sizes {
        for list in Self.lists[2...] {
          try assertTitlesFit(list, at: size)
        }
      }
    }

    private func assertTitlesFit(_ list: [DistributionDescriptor], at size: CGSize) throws {
      let listed = AuroraWelcomeView.listDistributions(list, in: .featuringOmarchy)
      let hosted = host(size, list)
      defer { hosted.window.close() }
      for index in listed.indices {
        let tile = try XCTUnwrap(hosted.frames["tile-\(index)"])
        // The title is laid out at its ideal width, so it can only fit or
        // overflow the tile, never be cut short.
        let title = try XCTUnwrap(hosted.frames["tile-title-\(index)"])
        XCTAssertTrue(
          tile.insetBy(dx: Space.s - 0.5, dy: 0).contains(title),
          "\(listed[index].shortTitle) \(title) outside \(tile) at \(size)")
      }
    }

    func testNoticeAndContinueStayInTheWindow() throws {
      for size in Self.sizes {
        for list in Self.lists {
          for distribution in Set(list) {
            let hosted = host(size, list, selection: AuroraInstallationSelection(distribution))
            defer { hosted.window.close() }
            let label = "\(distribution.id) of \(list.count) at \(size)"
            let continueButton = try XCTUnwrap(hosted.frames["continue"], label)
            let notice = try XCTUnwrap(hosted.frames["notice"], label)
            XCTAssertGreaterThanOrEqual(continueButton.height, 28, label)
            XCTAssertTrue(hosted.bounds.contains(continueButton), "\(label): \(continueButton)")
            XCTAssertTrue(hosted.bounds.contains(notice), "\(label): \(notice)")
            // The footer is pinned: the notice and Continue are inside it,
            // and the content area (a scroll view when the list is long)
            // ends above it, so nothing is drawn under the legal text.
            let footer = try XCTUnwrap(hosted.frames["page-footer"], label)
            let content = try XCTUnwrap(hosted.frames["page-content"], label)
            XCTAssertTrue(hosted.bounds.contains(footer), "\(label): \(footer)")
            XCTAssertTrue(footer.insetBy(dx: -0.5, dy: -0.5).contains(notice), label)
            XCTAssertTrue(footer.insetBy(dx: -0.5, dy: -0.5).contains(continueButton), label)
            XCTAssertLessThanOrEqual(content.maxY, footer.minY + 0.5, label)
            // The footer: the notice at the left, Continue at the right.
            XCTAssertLessThanOrEqual(notice.maxX, continueButton.minX, label)
            // Branch on what is selected: a frame recorded before the
            // selection applied can linger in `frames`.
            if distribution.targetID == InstallerFlavour.featuringOmarchy.featuredTarget,
              let hero = hosted.frames["hero"]
            {
              // The featured entry's first screen fits above the footer.
              XCTAssertNil(hosted.frames["choices"], label)
              XCTAssertLessThanOrEqual(hero.maxY, notice.minY, label)
            } else {
              // The list starts above the footer and scrolls under the
              // title when it is taller than the room left.
              let choices = try XCTUnwrap(hosted.frames["choices"], label)
              XCTAssertLessThan(choices.minY, notice.minY, label)
            }
          }
        }
      }
    }

    func testTheNoBuildLineStaysInTheFooter() throws {
      for size in Self.sizes {
        for distribution in Self.lists[0] {
          let plain = host(
            size, Self.lists[0], selection: AuroraInstallationSelection(distribution))
          defer { plain.window.close() }
          let hosted = Hosted(
            size: size, distributions: Self.lists[0],
            selection: AuroraInstallationSelection(distribution), channel: .edge,
            availability: [.edge: .notPublished])
          defer { hosted.window.close() }
          let label = "\(distribution.id) at \(size)"
          let notice = try XCTUnwrap(hosted.frames["notice"], label)
          let footer = try XCTUnwrap(hosted.frames["page-footer"], label)
          let content = try XCTUnwrap(hosted.frames["page-content"], label)
          let button = try XCTUnwrap(hosted.frames["continue"], label)
          XCTAssertGreaterThan(
            notice.height, try XCTUnwrap(plain.frames["notice"], label).height, label)
          XCTAssertTrue(hosted.bounds.contains(footer), "\(label): \(footer)")
          XCTAssertTrue(footer.insetBy(dx: -0.5, dy: -0.5).contains(notice), label)
          XCTAssertLessThanOrEqual(notice.maxX, button.minX, label)
          XCTAssertLessThanOrEqual(content.maxY, footer.minY + 0.5, label)
        }
      }
    }

    func testTheChoicesFitAboveTheFooterAtTheDefaultSize() throws {
      // At the default size four distributions need no scrolling: the last
      // desktop and the content's bottom margin end above the notice. The
      // footer stays at the window's bottom edge.
      let hosted = host(Self.sizes[1], Self.lists[0])
      defer { hosted.window.close() }
      let choices = try XCTUnwrap(hosted.frames["choices"])
      let notice = try XCTUnwrap(hosted.frames["notice"])
      let lastDesktop = try XCTUnwrap(hosted.frames["desktop-minimal"])
      XCTAssertLessThanOrEqual(
        lastDesktop.maxY,
        choices.maxY + 0.5,
        "the desktops are not cut off"
      )
      XCTAssertLessThanOrEqual(lastDesktop.maxY + Space.l, notice.minY + 0.5)
    }

    /// The first screen has no empty band: the hero card grows into the room
    /// above the footer (Ryan 11-30) up to its maximum height, so its text
    /// half never stands half empty (Ryan 12-16); room past that is split
    /// evenly above and below the card and its chip row. It still fits with
    /// the footer at the minimum size.
    func testTheHeroFillsTheRoomAboveTheFooter() throws {
      for size in Self.sizes + [CGSize(width: 1280, height: 1000)] {
        let hosted = host(size, Self.lists[1], selection: AuroraInstallationSelection(.omarchy))
        defer { hosted.window.close() }
        let label = "\(size)"
        let hero = try XCTUnwrap(hosted.frames["hero"], label)
        let card = try XCTUnwrap(hosted.frames["hero-card"], label)
        let content = try XCTUnwrap(hosted.frames["page-content"], label)
        let footer = try XCTUnwrap(hosted.frames["page-footer"], label)
        XCTAssertNil(hosted.frames["choices"], label)
        XCTAssertLessThanOrEqual(hero.maxY, footer.minY + 0.5, label)
        XCTAssertGreaterThanOrEqual(card.height, Layout.heroMinHeight, label)
        XCTAssertLessThanOrEqual(card.height, Layout.heroMaxHeight + 0.5, label)
        if card.height < Layout.heroMaxHeight - 0.5 {
          // Only the content's bottom margin between the hero and the footer.
          XCTAssertLessThanOrEqual(footer.minY - hero.maxY, Space.l + 1, label)
        } else {
          XCTAssertEqual(
            hero.minY - content.minY, content.maxY - hero.maxY, accuracy: 1, label)
        }
      }
    }

    /// A flavour with its own target list shows only those targets: the
    /// Omarchy flavour never draws the list, tiles or other distributions,
    /// whatever it is handed.
    func testASingleTargetFlavourNeverShowsAList() throws {
      for size in Self.sizes {
        for list in Self.lists {
          let hosted = host(
            size, list, selection: AuroraInstallationSelection(.fedora), flavour: .omarchy)
          defer { hosted.window.close() }
          let label = "\(list.count) at \(size)"
          XCTAssertNil(hosted.frames["choices"], label)
          XCTAssertNil(hosted.frames["hero"], label)
          XCTAssertNil(hosted.frames["tile-0"], label)
          XCTAssertNil(hosted.frames["notice"], label)
        }
      }
      XCTAssertEqual(
        AuroraWelcomeView.shown(Self.lists[2], in: .omarchy).map(\.targetID), ["omarchy"])
      XCTAssertEqual(
        AuroraWelcomeView.shown(Self.lists[0], in: .omarchy).map(\.targetID), ["omarchy"])
      XCTAssertEqual(AuroraWelcomeView.shown(Self.lists[1], in: .featuringOmarchy), Self.lists[1])
    }

    func testOneDesktopIsARowNotALoneCard() throws {
      // SteamOS has one desktop. Omarchy has one too, but with Omarchy
      // selected the first screen is its hero card, not the list.
      let hosted = host(
        Self.sizes[0], DistributionFixtures.registry,
        selection: AuroraInstallationSelection(DistributionFixtures.steamOS))
      defer { hosted.window.close() }
      let row = try XCTUnwrap(hosted.frames["desktop-only"])
      XCTAssertLessThan(row.height, Layout.tileHeight)
      XCTAssertNil(hosted.frames["desktop-gamemode"])
    }

    func testDesktopCardsShareOneSize() throws {
      for size in Self.sizes {
        let hosted = host(size, Self.lists[0])
        defer { hosted.window.close() }
        let cards = try DistributionDescriptor.fedora.desktops.map {
          try XCTUnwrap(hosted.frames["desktop-\($0.desktop)"], "\($0.desktop) at \(size)")
        }
        for card in cards {
          XCTAssertEqual(card.size.width, cards[0].size.width, accuracy: 0.5)
          XCTAssertEqual(card.size.height, cards[0].size.height, accuracy: 0.5)
        }
      }
    }

    /// SteamOS and Omarchy Next exist only as test data, yet the unchanged
    /// chooser shows them: six equal tiles in rows of five and one (left-aligned),
    /// Game Mode as a single desktop row, and Omarchy Next's two desktops as
    /// cards, one of them a desktop no registered distribution offers.
    func testATestOnlyRegistryRendersWithoutViewChanges() throws {
      let list = DistributionFixtures.registry
      let steamOS = DistributionFixtures.steamOS
      let omarchyNext = DistributionFixtures.omarchyNext
      for size in Self.sizes {
        let hosted = host(size, list, selection: AuroraInstallationSelection(steamOS))
        defer { hosted.window.close() }
        let tiles = try list.indices.map { try XCTUnwrap(hosted.frames["tile-\($0)"]) }
        XCTAssertEqual(Set(tiles.map { $0.size.width.rounded() }).count, 1, "\(size)")
        XCTAssertEqual(Set(tiles[..<3].map { $0.minY.rounded() }).count, 1, "\(size)")
        XCTAssertEqual(Set(tiles[3...].map { $0.minY.rounded() }).count, 1, "\(size)")
        XCTAssertGreaterThan(tiles[3].minY, tiles[0].maxY, "\(size)")
        XCTAssertEqual(
          tiles[3].minX, tiles[0].minX, accuracy: 1.0, "\(size): second row leading-aligned")
        XCTAssertNotNil(hosted.frames["desktop-only"], "\(size): Game Mode is one row")
        XCTAssertNil(hosted.frames["desktop-gamemode"], "\(size)")
        XCTAssertNotNil(hosted.frames["notice"], "\(size)")

        let next = host(size, list, selection: AuroraInstallationSelection(omarchyNext))
        defer { next.window.close() }
        let cards = try ["hyprland", "niri"].map {
          try XCTUnwrap(next.frames["desktop-\($0)"], "\($0) at \(size)")
        }
        XCTAssertEqual(cards[0].width, cards[1].width, accuracy: 0.5, "\(size)")
        XCTAssertEqual(cards[0].height, cards[1].height, accuracy: 0.5, "\(size)")
        XCTAssertNil(next.frames["desktop-only"], "\(size)")
      }
      // The selection, profile ids, notice and VoiceOver come from the data.
      var selection = AuroraInstallationSelection(steamOS)
      XCTAssertEqual(selection.profileID, "steamos-gamemode")
      selection.select(omarchyNext)
      XCTAssertEqual(selection.profileID, "omarchynext-hyprland")
      selection.desktop = AuroraDesktop(id: "niri")
      selection.select(.fedora)
      XCTAssertEqual(selection.profileID, "fedora-gnome")
      XCTAssertEqual(omarchyNext.profileIDs, ["omarchynext-hyprland", "omarchynext-niri"])
      XCTAssertEqual(
        AuroraWelcomeView.notice(for: omarchyNext).runs.compactMap(\.link),
        [URL(string: "https://omarchy.org/")!])
      XCTAssertEqual(AuroraWelcomeView.tileAccessibilityLabel(for: steamOS), "SteamOS")
      XCTAssertEqual(AuroraWelcomeView.tileAccessibilityValue(for: steamOS), "SteamOS for Aurora")
      // Nothing leaks into what this build ships or installs.
      XCTAssertFalse(DistributionRegistry.all.contains(steamOS))
      XCTAssertFalse(AuroraInstallationSelection.allProfileIDs.contains("steamos-gamemode"))
      XCTAssertThrowsError(
        try AuroraInstallationSelection(steamOS).requireMatchingProfile("steamos-gamemode"))
    }
  }
#endif
