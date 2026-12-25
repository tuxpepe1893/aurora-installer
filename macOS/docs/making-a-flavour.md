# Making a flavour

A flavour is one front end of the installer: the same app, engine, flow and components, with its own name, colours, type, artwork and a little configuration. **Aurora Installer** (the main product: Fedora Remix, Arch Linux ARM, NixOS, Debian and Ubuntu, and a link to Omarchy) is the default build; **Omarchy Mac Installer** is an Omarchy-only flavour built from the same codebase.

A flavour never forks a screen or the engine. If a flavour seems to need a different screen, change the shared screen so both can use it, or add a seam to `FlavourArtwork`.

## What a flavour is

`InstallerFlavour` (`Sources/AuroraAppleInstallerApp/Flavour/InstallerFlavour.swift`) holds:

- `productName`, `logo` (+ `logoSubdirectory`): the window title, the masthead and About.
- `palette`: an `InstallerPalette` (`DesignSystem/InstallerPalette.swift`), every colour as a light and a dark value. Nothing else in the app names a hex value.
- `tagline`, `website`, `sourceCode`, `credit`, `aboutLinks`: About and legal. `palette.developer` and `onDeveloper` colour Developer mode (`inDeveloperMode`).
- `targetOrder`: the targets on offer, by id, in order (nil: every installable registry entry).
- `featuredTarget`, `featuredNote`: the chooser's hero card, preselected. A flavour with a distribution picker offers and features a target only when this build can install it: the registry lists it as installable (Omarchy needs `AURORA_ENABLE_OMARCHY=1`) and, in a live launch, the app carries a verified release for each of its profiles under `Release/Profiles/`. Otherwise there is no hero and the list is the first screen. A single-target flavour (no picker) offers its own target from its config; the Omarchy flavour always builds with Omarchy enabled.
- `steps` and `stepBar`: which screens exist (`InstallerFlowStep`) and how the step bar groups them; `stepBarStyle` for its type.
- `showsChannels`, `allowsDeveloperMode`.
- `externalTargets`: systems with their own installer. Each one is a tile after the flavour's targets that opens a page in the browser; the flavour never offers it as a target.
- `hiddenOptions`: options kept off screen and toggled with a Command-key shortcut plus a toast (Omarchy: Command-E for encryption).
- `updateFeed`: reserved for a flavour's own update feed; nil uses the bundled release descriptor.
- `artwork`: a `FlavourArtwork` value for the pieces a flavour draws itself (masthead title, welcome, installing picture, footer mark). Every member has a default.

Targets are `InstallTarget` values, not distributions. `DistributionDescriptor` conforms; a future Windows target would conform with `family: .windows` and bring its own engine path.

## Choosing a flavour at build time

`AURORA_FLAVOUR=omarchy` in the environment of `swift build` defines `AURORA_FLAVOUR_OMARCHY` (see `Package.swift`) and also `AURORA_ENABLE_OMARCHY`. Unset or any other value builds Aurora. `InstallerFlavour.current` reads the define; previews and the screenshot tests set `\.installerFlavour` to draw either flavour.

`Packaging/build-aurora-preview.sh` honours the same variable: it names the app (`Aurora Installer` or `Omarchy Mac Installer`), its bundle id and executable, and copies the flavour's icon and PNGs.

## Playground builds

`AURORA_PLAYGROUND=1` defines `AURORA_PLAYGROUND`: a release build that includes the simulation, starts in it, shows a Simulation badge and offers Use Real Disk… (a confirmation, then a relaunch into the live installer). Normal release builds never define it; `Tests/AuroraAppleInstallerAppTests/PlaygroundGateTests.swift` checks that.

## Adding a flavour

1. Add a case to `InstallerFlavour.Name` and a `static let` value next to `.aurora`.
2. Add its palette to `InstallerPalette`.
3. Put its assets under `Resources/Flavours/<Name>/` and its own views under `Sources/AuroraAppleInstallerApp/Flavours/<Name>/`, with a `FlavourArtwork` type.
4. Record every third-party asset in `Resources/BrandSources/manifest.json` with its licence.
5. Add the define to `Package.swift` and the name, bundle id and icon to `build-aurora-preview.sh`.
6. Run the screenshot harness for the flavour; shots are written as `<appearance>-<W>x<H>/<flavour>-<screen>.png`.
