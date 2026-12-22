# Make Aurora USB media on Linux

**Very early work in progress. Use disposable test systems only.** This experiment is for an Apple silicon Mac that already starts Linux through an Apple-authorized U-Boot installation. A Linux PC can prepare the USB. The target can start it without a working desktop if its existing startup chain still accepts the EFI image. The Mac's internal Apple startup volumes and authorization must still work.

The USB contains an unsigned ARM64 unified kernel image. It cannot initialize a blank Mac from Apple Startup Options. Keep security enforcement enabled where it is already configured. Such a Mac is outside this installation test. The [native macOS installer](../../README.md) remains the supported starting point. This experiment leaves [macOS removal](https://github.com/aurora-silicon/aurora-installer/issues/423) disabled.

| Operation | Scope |
| --- | --- |
| Create media | Linux on an Apple silicon Mac or a PC with a trusted ARM64 runtime |
| Target selection | M1 Air J313 or 15-inch M4 Air J715 |
| Distributions | Aurora Fedora Remix KDE, GNOME or Minimal, Beta or testing |
| Install alongside Linux | J313 only, with an existing non-enforcing startup path, recognized Apple layout and unused space before System Recovery |
| Start the second system | Select the second EFI loader with the existing boot manager. See [the optional Limine entry](LIMINE.md) for the tested menu layout. |
| Recovery | Verify the included app inventory and the selected startup container. Owner authorization and actual entry into paired Recovery still need hardware tests. |

## Start without writing a disk

Use a trusted checkout and run from its root. The Linux wrapper invokes system Python in isolated mode. Use Python 3.12 or later with the system cryptography module and current CA certificates. Run the creator as an ordinary user. A host without a recognized Apple device tree is offered only the USB workflow.

```sh
./aurora-linux
./aurora-linux detect
./aurora-linux preview --model j313 --profile fedora-kde --channel rc
```

The menu offers a preview before any large download. The command line also accepts `MacBookAir10,1` and `Mac16,13`. Choose `fedora-gnome` or `fedora-minimal` for the other desktops or `testing` for the development channel. Preview checks the signed release catalog. It does not prove the target can boot or that a particular firmware build works.

## Build a private image

Use an empty working directory on a Linux filesystem with space for the download, unpacked inputs, temporary files and a second copy of the final image. Image creation uses util-linux, dosfstools, mtools, e2fsprogs, cpio, zstd and systemd-ukify with ARM64 support. Firmware processing needs the repository extraction helpers and liblzfse. On Linux `AURORA_LZFSE_LIB` can point to a trusted absolute library path. Keep all firmware, runtime archives and media private.

On a trusted ARM64 Fedora Aurora builder with the selected kernel, its modules, dracut, the ARM64 systemd stub and the programs listed in [live.py](live.py), export the generic runtime. Preserve the returned `runtime_sha256` separately. A trusted ARM64 builder creating its own image may omit both runtime arguments and use its local inputs.

```sh
./aurora-linux export-runtime --output "$HOME/aurora-runtime.zip"
```

On the creator, put the runtime in the indicated location and set `RUNTIME_SHA` to the digest from the trusted builder. Never accept a replacement digest from an untrusted download. The creator checks the archive and digest before downloading Fedora and verifies a private copy again before extracting it.

In the menu on Omarchy or another Apple silicon Linux desktop, choose **Use a trusted ARM64 runtime ZIP** unless you have the Fedora Aurora builder inputs installed. This command creates a regular file only.

```sh
./aurora-linux build --model j313 --profile fedora-kde --channel rc \
  --runtime "$HOME/aurora-runtime.zip" --runtime-sha256 "$RUNTIME_SHA" \
  --output "$HOME/aurora-j313.img"
```

To keep the verified inputs for a second build, use these three steps instead. Set `MANIFEST_SHA` from the first command's `manifest_sha256`. Use fresh output paths.

```sh
./aurora-linux prepare --model j313 --profile fedora-kde --output "$HOME/aurora-source"
./aurora-linux verify --source "$HOME/aurora-source" --manifest-sha256 "$MANIFEST_SHA"
./aurora-linux image --source "$HOME/aurora-source" --manifest-sha256 "$MANIFEST_SHA" \
  --runtime "$HOME/aurora-runtime.zip" --runtime-sha256 "$RUNTIME_SHA" \
  --output "$HOME/aurora-offline.img"
```

The catalog signature, release sequence floor, part lengths and hashes protect the OS download. The locally generated manifest binds the selected release, board and firmware files. Keep independent copies of the manifest digest, final `image_sha256` and `recovery_check_sha256` from a trusted build. These hashes do not sign the USB boot program.

The installer requests signed files larger than 64 MiB in 64 MiB ranges. It accepts a whole file only at the first offset. A timeout, connection reset or abort retries the interrupted range, with two retries total per file. The installer keeps completed ranges only during that run and checks the full signed size and SHA-256 before publishing each file. Incorrect ranges, short responses and digest mismatches stop the download.

### Apple firmware

The normal builder uses the installer’s reviewed restore-image inputs and checks the target identity. Hardware-specific calibration and authorization belong on the target Mac. Keep its existing firmware and boot setup. A newer IPSW can be evaluated separately without changing the selected install firmware.

```sh
./aurora-linux latest --model j313
./aurora-linux extract-latest --model j313 --output "$HOME/aurora-firmware-check"
./aurora-linux verify-research --model j313 --directory "$HOME/aurora-firmware-check" \
  --report-sha256 "$REPORT_SHA"
```

Use the report hash returned by extraction. The separate research path can require a full IPSW download. A successful extraction establishes file integrity and board selection. Hardware qualification is a separate step. Do not publish the extracted files.

## Review a disposable USB

The image has a FAT EFI partition named `AURORA_EFI` with an ARM64 boot program and a Recovery checker, followed by an ext4 `AURORA_MEDIA` partition holding the offline payload. Keep your independent recovery drive disconnected during flashing. Inspect the removable device's identity and size yourself. Use a whole, unmounted disposable USB disk with 512-byte logical sectors.

```sh
sudo ./aurora-linux flash-plan --image "$HOME/aurora-j313.img" \
  --image-sha256 "$IMAGE_SHA" --device "$DISPOSABLE_USB"
```

`flash-plan` reviews only. **The separate privileged `flash` command destroys the destination partition table and data.** It requires the same arguments, the reviewed `--plan-sha256` value and local typed confirmation. It checks the device again, handles the backup GPT on larger media and verifies the write. This is not a secure erase. Stop if the identity changes or validation fails.

## Review the target

Keep AC connected. Preserve a known working boot and Recovery route plus independent backup media before any storage changes. On a compatible target, the live installer checks the media before offering a plan. An empty response cancels. From an existing Linux desktop, use an independently saved manifest hash and the directory containing `aurora-media.json`.

```sh
sudo ./aurora-linux plan --source "$HOME/aurora-source" \
  --manifest-sha256 "$MANIFEST_SHA" --size-gib 48
```

The default request is 48 GiB with a minimum of 32 GiB. Free space inside a filesystem does not create an unallocated partition gap. [space.py](space.py) has a separate read-only `plan` for the supported Omarchy layout. Its `apply` step changes the running filesystem and GPT and needs an external checkpoint, a separate confirmation and a restart. Keep it out of the normal installation path.

Before a shrink, the space review runs the same paired Recovery, System Recovery and primary boot file checks as deployment. It reads the existing EFI mount and stops if the mount is unavailable. A change to the Recovery result or to the primary Stage 2, EFI loader or firmware archive invalidates the plan. The metadata checks cannot confirm that Recovery starts or accepts the owner login. Verify both Recovery paths independently before changing the disk.

A reviewed `install` requires the matching plan hash and confirmation at the local console. It stages a second ESP, boot filesystem and encrypted Fedora root in unused space. Retrying an incomplete stage can replace those three staging filesystems. Keep the original OS and its default boot selection. If interrupted, preserve the original disk and review a fresh plan before proceeding.

### Recovery and disk unlock

Complete Fedora first-boot setup privately. Save its recovery key offline and verify that its own disk passphrase unlocks Fedora on a later boot. Preserve the primary boot path and both Apple Recovery paths. A legacy startup receives no native Recovery installation. The Fedora EFI partition holds a template. Linux can inspect existing System and Preboot records. Neither that inspection nor the included Recovery checker verifies the Data account record, agreement between Data and Preboot tokens, or interactive owner login.

[Apple supports separate startup policies](https://support.apple.com/en-euro/guide/security/secc745a0845/web). With this layout U-Boot already uses the primary Apple startup volume when Limine offers Fedora. Another EFI partition cannot establish a distinct [SEP identity](https://github.com/aurora-silicon/linux/blob/main/tools/aurora-sep/OS-IDENTITY.md). Enrolling on a shared identity can invalidate the primary system’s enrollments. Leave the primary unchanged and use manual Fedora disk unlock.

The installed `/usr/libexec/aurora/installer-security --json` check is observational. The `blocked` fields describe installer policy for Touch ID, automatic unlock and strict SEP. Only a `secondary` result with `sep` set to `driver-blocked` confirms the expected isolation checks passed on this boot. If the result is `inconclusive`, stop and investigate the reported reason. Verified boot for the second system remains unproven.

## Tests and limits

```sh
/usr/bin/python3 -IB -m unittest discover -s tests -p 'test_linux_*.py'
/usr/bin/python3 -IB -m unittest discover -s tests -p 'test_img4.py'
```

See [the disposable ARM64 tests](../../tests/linux_installer_guest/README.md) for opt-in QEMU runs. A guest can exercise the EFI program, media verification, simulated device selection, partition handling and startup. It cannot certify Apple authorization, USB behavior on a physical Mac, actual speaker or display support, or owner access in paired Recovery. Report aggregate results only. Keep identifiers, logs, credentials and firmware private.
