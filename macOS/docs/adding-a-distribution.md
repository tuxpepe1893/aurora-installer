# Adding a distribution

A distribution is data: one `DistributionDescriptor` in its own file and one line in the registry. The chooser, masthead, plan, logs, known-installation matching, ESP recognition, Developer mode and payload preflight all read the registry. No view or backend code names a distribution, so adding one changes no file under `Sources/AuroraAppleInstallerApp/` or `Recovery/`.

## Steps

1. Copy `Sources/AuroraAppleInstaller/Distributions/NixOS.swift` to `Distributions/<Name>.swift` and fill in the fields (below).
2. Add `.<name>` to `DistributionRegistry.all` in `Distributions/DistributionRegistry.swift`. The array order is the tile order.
3. Optional: add `public static let <name> = Self(id: "<id>")` to `AuroraDistribution` in `InstallationSelection.swift` so code and tests can write `.<name>`. A descriptor can also use `AuroraDistribution(id: "<id>")` directly.
4. A new desktop: add a `DesktopDescriptor` to `Distributions/Desktops.swift` (or inline in the descriptor if only this distribution offers it).
5. Publish its signed profiles: add `<id>-<desktop>` for each desktop to `scripts/prepare-distribution-release.py` (and its tests), and build its payload. The app only installs profiles that its bundled `Release/Profiles/<profile>/` signs.
6. Start at `availability: .developerOnly`. Make it `.everyone` once a signed catalog is live and a hardware row has passed.
7. Run the tests (below) and attach chooser screenshots at 800 x 580 and 840 x 680 to the PR.

## The fields

- `distribution`: the stable id, lower case, no hyphen (`steamos`). It is persisted in saved selections and install records and starts every profile id (`<id>-<desktop>`). Never rename it.
- `title`: the installation's full name ("Aurora Fedora Remix"). The plan, masthead, logs, volume and ESP names, and VoiceOver's value for the tile use it.
- `shortTitle`: the tile's name, the name the project's trademark terms allow ("Fedora Remix", "Arch Linux ARM"). It must fit the tile on one line; the layout test measures it. It starts the tile's VoiceOver label.
- `desktops`: in the order the chooser shows them. One desktop shows as a single row, not a lone card. Each has an id, a title, a blurb of a few words, an optional screenshot and a drawn illustration (`panel`, `topBar`, `shell`, `tiling`) used when there is no screenshot.
- `defaultDesktop`: omit to preselect the first desktop.
- `noticeMarkdown`: the legal line under the choices (rules below).
- `legacyTitles`: names earlier installers gave these installations, so Erase Linux and reinstall still find them.
- `payloadLayouts`: the signed `layout_kind` values its payload metadata may name, with the root filesystem (`btrfs`, `ext4`). Payload preflight admits a layout only for the profiles of the distributions that declare it. A new layout kind also needs the payload builder to emit it.
- `capabilities`: `desktopChoice` (default) shows the Desktop section; `requiresPortableGRUB` makes preflight require a GRUB that finds Boot by filesystem UUID. If the backend needs a new per-distribution behaviour, add a capability here and test it; never compare ids.
- `availability`: `.everyone`, `.developerOnly` (Developer mode only) or `.hidden` (not offered or installable in this build; its names still recognize old installations).

## Assets

- Desktop screenshots are PNGs in `Resources/` named by the descriptor's `screenshot`. Each needs a `Resources/BrandSources/manifest.json` entry (source, sha256, attribution, license, transformation) and a credit line in About Aurora Installer (`TrademarkNotice`). `DistributionNoticeTests` lists the bundled images, so update it too.
- A tile shows the descriptor's `logo` (`Resources/DistributionLogos/<logo>.png`, `<logo>@2x.png`, and `<logo>-dark.png` when the project's terms ask for a dark-background variant) only where the project's trademark or logo terms allow it; otherwise `logo` is nil and the tile draws a monogram (the first letter of `shortTitle`). Every logo file needs a `Resources/BrandSources/manifest.json` entry (source, source_sha256, sha256, attribution, license, license_basis with the policy URL, condition, transformation) and a credit line in `TrademarkNotice`; `DistributionNoticeTests` lists the files. Scale only: no recolouring, cropping or redrawing beyond what the project's guidelines prescribe. Record a refused or unasked mark under `DistributionLogos: not used`. A distribution with a logo also gets a startup volume icon, `Packaging/DistributionIcons/<id>.icns`, which shows in Startup Options as the Asahi Linux installer's distribution icons do: add its source to `scripts/render-distribution-volume-icons.py`, render it, record it in `Packaging/DistributionIcons/provenance.json`, and list it in `DISTRIBUTION_ICONS` in `scripts/assemble-distribution-payload.py`. Without one, the payload carries the Aurora mark.

## Legal notice rules

- Say plainly that the installation is not provided or endorsed by the upstream project; a test checks every notice for "not provided".
- Name the base as the project's trademark terms allow: Fedora requires "<name> Fedora Remix" and the link to official Fedora; Debian's mark may not be part of a product name. When unsure, ask before shipping.
- Attribute registered marks where the owner asks ("Fedora is a registered trademark of Red Hat, Inc. ...").
- Markdown links are rendered; keep the notice to two or three lines at the chooser's width.
- A placeholder notice may ship only at `.developerOnly`.

## Testing

- `swift test --filter DistributionRegistryTests` checks the registry: unique ids, a default desktop it offers, notices, subtitles, and that today's values (titles, notices byte for byte, desktops, profile ids, availability, layouts, persisted JSON) are unchanged. Add the new entry's expected values there.
- `swift test --filter DistributionChooserLayoutTests` lays the chooser out at 800 x 580 and 840 x 680: equal tiles, four to a row, names unclipped, notice and Continue in the window. `testATestOnlyRegistryRendersWithoutViewChanges` shows a test-only SteamOS and Omarchy Next from `Tests/AuroraAppleInstallerAppTests/DistributionFixtures.swift`; copy that pattern to try a descriptor before it is registered.
- `swift test --filter DistributionNoticeTests` checks the notices, tile names, VoiceOver label and value, and bundled images.
- Run the screenshot harness for the chooser and check the tile, the desktop row or cards and the notice by eye.
