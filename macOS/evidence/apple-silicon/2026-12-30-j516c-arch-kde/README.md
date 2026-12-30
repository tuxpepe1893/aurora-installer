# J516c Arch Linux ARM KDE fresh install

On 30 December 2026 a 16-inch MacBook Pro (Mac15,9, J516c, T6031, M3 Max, 16 CPU cores) completed a fresh install from macOS 27.2 build 26B123. This records one successful combination. Keep the board experimental.

## Release

- [Aurora Installer 0.2.0 Beta 4.1](https://github.com/aurora-silicon/aurora-installer/releases/tag/v0.2.0-beta.4.1), build 2612270609, notarized Developer ID.
- DMG SHA-256 `779f7b70425622aa6b0bb738fb2a32bef5fc92c7b797439105b151bbaafd4f0e`.
- Signed Beta profile `arch-kde`, payload `arch-kde-build-52066594743.zip`, Aura Stage 2 `1.0.0b23.2-2-gf9939cd4`.
- Linux `7.4.0-aurora22`, Plasma `6.8.4`, Mesa `27.0.0-devel` at `6e98bc6c87`.

## Install and verification

1. On a 2 TB multiboot disk, the existing Linux root was backed up and freed separately before using the installer’s free-space path. Its original EFI and boot partitions, macOS, Windows EFI, Windows, WinPE, Aura and Apple system partitions stayed in place.
2. Selected Arch Linux ARM with KDE Plasma, Beta. The installer verified the payload and proposed 499 GB for Arch while keeping 989 GB for macOS. The review showed Linux encryption off. The macOS phase finished in 156.5 seconds with the journal at `awaiting_recovery`.
3. Used the physical power button to reach Startup Options, selected Aurora Arch Linux ARM and completed Recovery setup. Plasma Setup appeared on first boot. The signed release was used throughout the physical install.
4. From the installed system, verified `apple,j516c` and `apple,t6031`, all 13 partition GUIDs and sizes against the macOS post-install map, and all nine preserved GUIDs, types and sizes against the original map. The new root was Btrfs on partition 8, with ext4 boot on partition 7 and the EFI partition on partition 6.
5. A local KDE Wayland session ran with hardware compositing. KWin reported OpenGL ES 3.2 on Apple M3 Max (G15C B1). The internal eDP panel was active at 3456 × 2160, 120 Hz, scale 2. Vulkan reported Borealis on the integrated Apple GPU. In that session, `vkcube --wsi wayland --width 420 --height 300 --suppress_popups --c 120` completed successfully.
6. Wi-Fi reached full connectivity. The tethered Mac exposed two USB Ethernet interfaces without DHCP leases. NetworkManager’s boot wait timed out once. Its wait-only service passed when rerun after startup. No network configuration was changed. Both system and user service managers reported running with zero failed units.

The test covers first boot into KDE and a short render check. It does not establish suspend behavior, encryption, automatic removal of the previous installation, a subsequent boot of Windows, or the status of the J514m, J514c or J516m variants. Recheck signed image eligibility for each board.
