# Install Aurora Fedora from Apple Startup Options

**Experimental reset for a MacBook Air (M1, 2020), J313, with working Aurora Recovery.** This USB offers Aurora Fedora Remix KDE in Apple Startup Options. Its installer runs inside Apple Recovery. It needs no full copy of macOS, U-Boot command or unused partition space. Use **Check Only** first. Reserve destructive testing for a backed-up, disposable installation.

## Before you start

- Check that the existing Aurora or Omarchy startup volume is the default. Verify you can enter its paired Recovery and know the existing recovery owner's password. Keep a working independent recovery copy and a verified backup disconnected from the installer.
- Keep the existing Apple startup security settings. The installer rejects recognized enforcement, owner-key, pending startup and custom SEP identity records on the startup volumes. It also refuses unfamiliar disks and missing owner or firmware records. It cannot initialize a blank SSD or restore a missing Apple recoveryOS.
- Stop if the old system used custom `apple_sep.os_uuid_hi` or `apple_sep.os_uuid_lo` boot arguments. Recovery cannot inspect every previous kernel argument or infer which identity enrolled a key. See Aurora's [SEP identity guidance](https://github.com/aurora-silicon/fedora-aurora/blob/main/packages/aurora-sep/OS-IDENTITY.md).
- Use an M1 Air with paired recoveryOS 13 or newer and a single recognized Linux installation. The expected internal layout is iSC, optional macOS APFS, the small Linux startup APFS group, EFI, ext4 Boot, Btrfs or LUKS2 Root, then Apple System Recovery.
- The Linux startup group (1–8 GiB), EFI (500 MiB–4 GiB), Boot (1–8 GiB) and Root must be adjacent. Root must fit the uncompressed Fedora image plus 8 GiB. EFI and the startup volume need room for staging. A separate gap after Root is unnecessary.
- Connect AC power and charge to at least 30%. Connect the USB directly or with a simple USB adapter. Disconnect other external storage.

## Use the USB

1. Shut down. Hold the power button until [startup options appear](https://support.apple.com/en-us/102518). Select **Install Aurora Fedora** and continue. Follow any Apple authentication prompts on the Mac.
2. Choose **Check Only**. The installer reads the USB payload, checks the Mac and examines the existing startup files. Allow time to read the entire payload. The expected result is **USB and Mac checks passed**. Close the app to end the test.
3. **Only for a deliberate replacement**, start the installer again and select **Review Erase**. Check the named partitions and size. Cancel if anything is unexpected. Type the displayed `ERASE` phrase and select **Install and Restart** to authorize permanent loss of the existing Linux installation, user data, keys and settings. The installer does not migrate Linux account credentials or fingerprint records.
4. Leave the USB and power connected during installation, readback and restart. The installer rechecks the reviewed target, stages the new signed Aurora Recovery app and startup files, overwrites and verifies Boot and Root, verifies the installed files and requests a restart. Follow the on-screen instructions if a manual restart is needed. Let the normal internal Linux entry start.
5. Keep power connected while the new system encrypts the disk. Complete Plasma Setup, choose your Linux user and password, then sign in with that password and save the recovery key offline. **Keep the Mac with you through this step.** Aurora uses a [temporary unlock key](https://github.com/aurora-silicon/aurora-platform#the-temporary-disk-key) until the first password sign-in completes the handoff. The existing Apple recovery owner is separate and stays in place.
6. **Aurora Security Setup** opens for the first local desktop owner. Choose a finger and follow the Touch ID prompts. Keep your password for disk unlock. A local administrator prompt allows checking the disk protection. Open the same tool from the application menu to retry or defer a step.

If the installer is missing, an authentication request is unexpected, or a check fails, stop and record the exact screen or message without sharing credentials or device identifiers. Keep startup security unchanged. If writing has already started, Linux may be incomplete. Keep the USB and use independent recovery. Never erase the Apple startup or Recovery partitions to make space.

## What changes

The installer retains the partition map, both Apple recovery paths, the authorized startup object, the recovery account and machine-specific firmware. It updates the Aurora Recovery application in the paired startup volume and the selected EFI startup files and install identifiers. It replaces the contents of the existing Linux Boot and Root partitions and zeros their logical tails. This does not sanitize SSD cells or remove data outside those partitions. The normal Linux boot chain may still run U-Boot after the installer exits.

The Fedora first-boot services request LUKS2 encryption with `encrypt=1`. The setup tool checks the live root device, first-boot completion, Secure Enclave user and recovery tokens and the separate offline recovery slot. If hardware sealing was unavailable it reports password-based encryption or an incomplete check. Fingerprint enrollment uses the installed fprintd service after account creation. The USB application never collects passwords, recovery keys or fingerprints. See Aurora's [J313 hardware report](https://aurorasilicon.org/devices/?device=j313) for the board's tested capabilities.

**Owner-signed startup has a separate approval process.** On a verified SEP installation the owner can authorize preparation of keys and signed copies on encrypted Root. Back up the keys in `/var/lib/aurora/secboot/keys` securely and privately. Files in `/var/lib/aurora/secboot/setup-audit` are inactive. The setup does not change LocalPolicy, select a new boot object or turn on enforcement. Aurora [refuses fresh enforcement](../../macOS/Recovery/Sources/RecoveryActions.swift) before a signed boot and fallback are available. The documented [existing-install procedure](https://github.com/aurora-silicon/aurora-platform/blob/main/secboot/stage1-existing-install.md) requires macOS with an administrator, a verified audit boot and a tested rollback. Do not attempt that procedure on a Linux-only Mac without its prerequisites.

## Build the image on Linux

Use a trusted checkout and a private Linux filesystem. Allow at least 50 GiB for this release's download, temporary files and completed image. Use an ordinary account, system Python 3.12+ with cryptography, the [Linux image tools and pinned ARM64 runtime](README.md#build-a-private-image), btrfs-progs, bubblewrap with user namespaces and QEMU for AArch64. The offline build guest uses KVM where available and can use emulation. The Swift compiler must support Embedded Swift and Extern for `arm64-apple-none-macho`. Put `swiftc`, `ld64.lld` and `rcodesign` on a trusted absolute PATH. The Linux build was exercised with Swift 6.4.4 and rcodesign 0.29.0.

Run `./aurora-linux` from the repository root and choose the M1 MacBook Air, Fedora KDE and **Build Apple Startup Options media**. Alternatively, set `RUNTIME_SHA` to the SHA-256 recorded by the trusted runtime builder and use the signed release channel directly.

```sh
umask 077
./aurora-linux picker-build \
  --runtime "$HOME/aurora-runtime.zip" --runtime-sha256 "$RUNTIME_SHA" \
  --output "$HOME/install-aurora-fedora.img"
```

To reuse an existing verified J313 KDE download, supply the directory and the separate manifest hash returned by `prepare` instead.

```sh
./aurora-linux picker-image \
  --source "$HOME/prepared" --manifest-sha256 "$MANIFEST_SHA" \
  --runtime "$HOME/aurora-runtime.zip" --runtime-sha256 "$RUNTIME_SHA" \
  --output "$HOME/install-aurora-fedora.img"
```

Keep the returned `image_sha256` separately. The creator verifies the Fedora inputs, installs the Linux first-login companion in an isolated ARM64 guest, builds the Swift app and reads back every file in the image. The single GPT data partition contains a FAT32 volume named `AURORA_KDE`, a root `.IAPhysicalMedia` plist, the application and its indexed payload. There is no EFI boot option on this USB. See the [Asahi boot picker description](https://asahilinux.org/docs/platform/introduction/#boot-picker) and [Apple startup policy](https://support.apple.com/en-ie/guide/security/sec7d92dc49f/web).

The launcher has a local ad hoc signature. It has no Apple distribution identity or notarization. The packaged Aurora Recovery application has its own Developer ID signature, checked again in recoveryOS. The image hash and trusted custody of the USB matter. Neither a valid file inventory nor a successful Linux simulation establishes that a given recoveryOS will launch the application.

## Write and verify the USB

Disconnect independent recovery media. Review `lsblk`, set `DISPOSABLE_USB` to the entire unmounted removable device you intend to erase and set `IMAGE_SHA` to the recorded image hash. The flasher requires 512-byte logical sectors and refuses protected disks.

```sh
sudo ./aurora-linux flash-plan --image "$HOME/install-aurora-fedora.img" \
  --image-sha256 "$IMAGE_SHA" --device "$DISPOSABLE_USB"
```

Check the destination, size and model. Set `PLAN_SHA` to the returned `plan_sha256`. **The next command destroys the contents of the USB after local confirmation.**

```sh
sudo ./aurora-linux flash --image "$HOME/install-aurora-fedora.img" \
  --image-sha256 "$IMAGE_SHA" --device "$DISPOSABLE_USB" --plan-sha256 "$PLAN_SHA"
```

Wait for `verified` to be true, then eject the USB. The flasher reads back all written bytes, including the backup GPT relocated to the end of a larger device. That change can make `written_sha256` differ from `image_sha256`.

See the [offline replay and ARM64 guest tests](../../tests/linux_installer_guest/README.md#apple-startup-options-replay) for the checks that can run away from the target Mac.
