# Developer mode

Developer mode shows options that regular users never need. Press **Command-D** in the installer window (or choose **Installation > Developer Mode**) to turn it on. Press Command-D again, or click **Turn Off** on the badge at the top of the window, to turn it off.

## Choose a profile and channel at launch

Start the installer app from Terminal with the distribution and desktop you want to review.

```sh
open -a "Aurora Installer" --args --profile nixos-gnome --channel nightly
```

Use the app executable for scripts that need the exit status. Quit a running copy first. The separate AuroraInstallerCLI utility handles offline tasks.

* `--profile` accepts a public profile ID offered by this build, such as `nixos-kde`, `fedora-gnome` or `arch-minimal`. The app loads its bundled release descriptor. The signed catalog still determines which payload this Mac can install.
* `--channel` accepts `stable`, `beta`, `nightly` or `edge`. The catalog names `rc` and `testing` also select Beta and Nightly. Omit this option to keep automatic channel selection for the profile.
* Both options accept a space or an equals sign. Missing values, unsupported choices and repeated options stop the launch. The chooser and channel menu remain available for reviewing and changing the initial selection. Installation still requires confirmation.

## What it shows

| Option | Regular | Developer mode |
| --- | --- | --- |
| Release channels | Stable, Beta, Nightly, Edge | Stable, Beta, Nightly, Edge |
| Beta as the launch default where its verified catalog admits this Mac | yes | yes |
| Edge as the launch default where a verified catalog qualifies this Mac (#176) | yes | yes |
| Distributions marked developer-only (no signed catalog yet) | hidden | shown |
| macOS stub override (Developer setup) | hidden | shown |

## Rules

- It is a key chord in the window, not a key held at launch. Holding Command-D while opening the app from the Finder would duplicate the app instead.
- It lasts for this launch only and is never saved. Every launch starts in the regular mode.
- It can be turned on or off while choosing a system or reviewing a plan, never while an installation or removal runs.
- Turning it on changes nothing on screen; it only adds choices.
- Turning it off drops a developer-only distribution or stub, and the plan on screen starts again with the regular defaults. Explicit channel picks stay for this launch, and an existing installation is still reset or updated from its recorded channel.
- The Installer Log records each change ("Developer mode is on." / "Developer mode is off.").
- It only chooses among channels and profiles already signed into the app. It never adds a source the app wasn't built to trust.

## macOS stub override

The default stub is the one the sealed firmware policy chooses for this Mac. In Developer mode, **Developer setup** lets you choose the qualified default, Edge, or a custom macOS version or build (`DeveloperMode.shared.stubOverride` is the pick, always `nil` outside Developer mode). Stub selection lives in Developer setup only and is not duplicated in the **Installation** menu.

`--stub-version VERSION-OR-BUILD` (or `--stub-version=...`) on the command line sets the same override and works whether or not Developer mode is on. It wins over Developer setup. `--stage1 PATH` (or `--stage1=PATH`) supplies a local Mach-O Aura Stage 1 binary, `--stage2 PATH` (or `--stage2=PATH`) supplies a local Aura Stage 2 binary written to the board's ESP `stage2Path`, and `--proxy-marker` / `--stub-name NAME` set Developer install options. There is no environment variable.

The override is a bypass of the qualified default, not a second allow-list: it may name any stub the sealed policy knows, whether or not that entry lists this board (for example `--stub-version 26B123` on an M2 MacBook Air, whose qualified default is 13.5). Only the checks that keep the Mac startable stay: the stub must be at or above the chip's and board's minimum, the Mac must meet the entry's boot firmware, macOS and Recovery minimums (otherwise it is asked to update macOS, as for the default), the restore image must carry this board's identity, and a pinned image must match its size and manifest digest. The release's `supported_fw` list does not hold an override back. When the policy doesn't list the stub for this board, the warning line says so: `macOS stub override: 27.2 (26B123) instead of the default 13.5 (22G74); this stub is not qualified for this Mac, use it at your own risk`.

How it flows:

1. `LiveInstallerEnvironment` resolves the request against every policy entry this Mac's chip and board can start (`NativeStubOverride.resolve`, `bypassCandidates`), listed for this board or not. A build matches exactly. A version with several builds takes the one this board's entries list, else the last in policy order (the general image: `27.2` is 26B123). Anything else is refused on the plan ("This macOS stub can't be used on this Mac") with the known choices.
2. Inspection sizes the stub it installs, and the staging estimate and plan use `NativeFirmwareSelection.choose(..., stubOverride:)`, which only considers that one entry, whether or not it lists this board, and still applies the chip's and board's minimum and the entry's boot firmware, macOS and Recovery minimums (the same messages as the default); the release's `supported_fw` doesn't hold it back.
3. The handoff's `request.json` carries `stub_override` (`version`, `build`) for a fresh installation only; the helper refuses it on any other operation and every helper stage chooses with it against its own sealed policy. Pins, digests and signatures are checked as always.
4. The plan shows one caution line and the Installer Log records it once: `macOS stub override: 26.6 (25G72) instead of the default 26.6.2 (25G83); this combination is untested`. Naming the default stub is the same as no override.

Reset and Update Boot Loader never use an override.

### Custom stub (any build Apple serves)

When the policy doesn't know the requested version or build at all, `--stub-version` (and the Custom pick) asks Apple's Software Update catalog instead (`AppleFullInstallerCatalog`): the newest full macOS installer (`InstallAssistant.pkg`) for that version or build whose own `supportedDeviceIDs` lists this board. The catalog (swscan.apple.com) and distribution files (swdist.apple.com) are read whole, size-capped and without redirects; the package (swcdn.apple.com, `/content/downloads/.../InstallAssistant.pkg` only) is read in ranges through xar, UDIF, GPT and HFS+ to its one MobileAsset update archive, which the stub planner reads as an update archive (`FullInstallerArchive`). Nothing is downloaded whole.

A Custom stub is unpinned, like the policy's 12.3 and 13.5 entries: its BuildManifest must carry this board's identity and name the requested build, and its manifest digest is logged. The request reaches the helper as `stub_override.source_url`; the helper accepts only an Apple installer package URL and chooses with it against its own policy.

Warn before block: only a stub older than this Mac's chip and board launch minimum is refused (it provably can't start the Mac), with the minimum named. Each board's sealed `minimum` records the oldest macOS that can boot that board; a higher fresh-install floor (`defaultMinimum`) governs the default selection only, never `--stub-version` or Developer mode. A pick that misses an entry's boot firmware, macOS or Recovery floor, and every Custom stub (whose floors aren't known before its manifest is read), is installed after the plan's amber warning line names why it may not start.
