# Disposable ARM64 deployment tests

Run as an ordinary Linux user. Start with a private J313 Fedora KDE USB image created by [the Linux builder](../../tools/linux-installer/README.md). Keep all media and firmware local. With no opt-in, only the launcher and signal checks run.

The host needs bubblewrap with support for unprivileged user namespaces and `--ro-bind-fd`, Python 3.12+ with cryptography, qemu-system-aarch64 and sfdisk. Allow 2 GiB of guest RAM plus temporary files. Each case runs in a separate namespace with no network or host block devices. Input files are bound read-only. KVM is used on ARM64 when accessible. Set `AURORA_DEPLOY_TCG=1` to force emulation.

From the repository root, supply the image and a private scratch directory.

```sh
export AURORA_DEPLOY_SCRATCH="$HOME/aurora-test-scratch"
mkdir -m 700 "$AURORA_DEPLOY_SCRATCH"
export AURORA_DEPLOY_IMAGE="$HOME/private/j313-kde.img"
```

## Apple Startup Options replay

Use the [J313 KDE Recovery image](../../tools/linux-installer/PICKER.md) and its recorded SHA-256 for this path. The replay uses regular files. Its simulated Apple reports and synthetic firmware are fixtures. Keep the output directory private and choose a path that does not exist. Allow room for a 32 GiB Root image, Boot, EFI, temporary files and the virtual machine's working disk.

Install the builder dependencies plus Swift for Linux with static standard libraries, OpenSSL and zlib development files, cpio, mtools, dosfstools, e2fsprogs and btrfs-progs. Run these commands at the repository root. The first two tests check assembly, signatures and local first-login logic. The third runs both debug and optimized Swift against negative cases and captured disk reports, then reads the full FAT payload and simulates a confirmed install.

```sh
AURORA_PICKER_BUILD_TEST=1 /usr/bin/python3 -IB tests/test_linux_picker.py -v
/usr/bin/python3 -IB tests/test_linux_firstlogin.py -v
export AURORA_DEPLOY_PICKER="$HOME/private/picker-replay"
/usr/bin/python3 -IB tests/linux_installer_guest/picker_replay.py \
  --image "$HOME/install-aurora-fedora.img" --image-sha256 "$IMAGE_SHA" \
  --output "$AURORA_DEPLOY_PICKER"
```

To exercise Fedora's real `fprintd-list` and `fprintd-enroll` clients, install fprintd, dbus-run-session, dbus-python and PyGObject on the Linux test host. This optional test uses an isolated bus and a synthetic reader with no access to the host bus or hardware. It covers the empty reader, cancellation, failure, successful retry and preservation of an enrolled finger. It replaces the progress dialog and never collects a biometric sample.

```sh
AURORA_FPRINTD_CLI_TEST=1 /usr/bin/python3 -IB tests/test_linux_firstlogin.py -v
```

Use the same trusted runtime and its recorded pin. The two guest cases consume the replay output directly. They do not require an EFI installer image or a separate manifest.

```sh
export AURORA_DEPLOY_RUNTIME="$HOME/aurora-runtime.zip"
export AURORA_DEPLOY_RUNTIME_SHA256="$RUNTIME_SHA"
export AURORA_DEPLOY_QEMU=1 AURORA_DEPLOY_REKEY_QEMU=1
/usr/bin/python3 -IB tests/test_linux_deploy_guest.py -v \
  DeployGuestTests.test_picker DeployGuestTests.test_picker_rekey
```

The guest receives a 4 KiB sector disk with no free gap, the restored primary filesystems and a synthetic firmware marker. The tests check the partition map and the primary boot path, including first-boot encryption. The rekey case drives the real text wizard with disposable guest credentials, checks that temporary unlock material was retired and tests two subsequent unlocks. The graphical case checks startup through the login prompt. The virtual machine cannot verify the Apple picker, app admission, LocalPolicy, physical disk access in Recovery, Apple owner enrollment, SEP or the Touch ID sensor.

An optional case checks the shipped Fedora signing tools. It mounts the replayed Root, Boot and EFI read-only, supplies synthetic J313 device-tree data and selects the Fedora kernel on Boot even if the test runtime uses another release. It runs the installed setup helper's preparation routine with temporary test keys and outputs in guest RAM. It checks the UKI, Stage 2, audit and rollback files, then discards the VM without enrolling anything. It does not assert that the target has passed the separate hardware and owner checks.

```sh
AURORA_DEPLOY_SIGNING_QEMU=1 /usr/bin/python3 -IB tests/test_linux_deploy_guest.py -v \
  DeployGuestTests.test_picker_signing
```

To check the installed loader with Fedora's EDK2 AArch64 firmware, run the following separate case. This starts the restored Linux disk in QEMU with fresh firmware variables, a synthetic EFI handoff and no injected kernel, initrd or command line. It checks that the installed loader reaches the Fedora login prompt and that the encryption journal, EFI and GPT agree afterward. The Apple picker itself remains a physical test.

```sh
AURORA_DEPLOY_EFI_QEMU=1 /usr/bin/python3 -IB tests/test_linux_deploy_guest.py -v \
  DeployGuestTests.test_picker_efi
```

The desktop case requires Tesseract with English data and 2.5 GiB of guest RAM. It checks the rendered English Plasma welcome heading, Begin Setup button and Aurora Fedora Remix label at 1280×800. It uses software OpenGL on the virtual GPU for that boot only. The test takes no input and discards its temporary guest frames inside the private namespace. It stops before account entry.

```sh
AURORA_DEPLOY_DESKTOP_QEMU=1 /usr/bin/python3 -IB tests/test_linux_deploy_guest.py -v \
  DeployGuestTests.test_picker_desktop
```

Unset `AURORA_DEPLOY_PICKER` after these tests if you run the rest of the suite without the replay files.

## Boot the finished USB image

Install Fedora's `edk2-aarch64` package for the ARM64 pflash firmware and variables template. Use `image_sha256` from the trusted image build. The test checks the entire image before boot. The UKI and manifest have separate hashes.

```sh
AURORA_DEPLOY_QEMU=1 AURORA_DEPLOY_IMAGE_SHA256="$image_sha256" \
  /usr/bin/python3 -IB tests/test_linux_deploy_guest.py -v DeployGuestTests.test_usb
```

EDK2 boots the fallback EFI file over a virtual xHCI USB controller. The only drive is the read-only image. The embedded installer must find its data partition, mount it read-only, verify the offline J313 KDE release, decline the unsupported virtual board and power off on request. This case requires no separate kernel, runtime ZIP or simulated Apple disk.

## Install alongside a synthetic primary system

For deployment, also install cpio, zstd, debugfs, fdtput and dracut's lsinitrd. Use a scratch filesystem supporting sparse files with at least 30 GiB free. The launcher creates and removes a temporary subdirectory with a sparse 251 GB logical disk per case. Supply `runtime_sha256` from the trusted ARM64 runtime builder and `manifest_sha256` from media preparation.

```sh
export AURORA_DEPLOY_RUNTIME="$HOME/private/arm64.zip"
export AURORA_DEPLOY_MANIFEST_SHA256="$manifest_sha256"
export AURORA_DEPLOY_RUNTIME_SHA256="$runtime_sha256"
AURORA_DEPLOY_QEMU=1 /usr/bin/python3 -IB tests/test_linux_deploy_guest.py -v
```

Each deployment starts with the 48 GiB gap from the dual-device Btrfs geometry in `test_linux_space.py`. The direct case installs once. The interrupted case stops QEMU after Boot was verified and before Root finished, confirms both GPT copies still mark exactly three staging entries, then requires a fresh plan and console confirmation to resume. Only the test console receives those confirmations. The synthetic target uses native 4 KiB sectors. The tests neither capture credentials nor publish serial logs.

The installer runs from this checkout in the trusted runtime. The guest supplies synthetic hardware facts, AC power, a virtual disk selector and paired Recovery file status. The test exercises the actual APFS role reads, signed payload and Recovery template checks, installation and remounts. On the new EFI filesystem it checks the GRUB entry against the Fedora FAT serial, the Limine entry against the GPT identity, and the 1TR checker against the Recovery application certificate inventory and CodeDirectory. It checks the original seven GPT entries, simulated Apple metadata, EFI files, Boot and Btrfs canaries after deployment and after booting.

In the two baseline cases QEMU starts the installed BLS kernel and initramfs directly, preserving their options and adding serial diagnostics. The first boot must encrypt the root and reach the graphical target and a login prompt. The second uses the regenerated initramfs and must reach those milestones without a second conversion. A final read-only boot compares the LUKS identity to the `configured` journal and verifies the Fedora boot, firmware and SEP isolation settings. If the virtual power key is ignored after login appears, QEMU stops and the test requires the guest to start again after power loss. User setup, rekeying and recovery-key handoff remain pending.

## Disposable owner setup and manual disk unlock

The separate rekey case requires both opt-ins. Use the same files and environment described above.

```sh
AURORA_DEPLOY_QEMU=1 AURORA_DEPLOY_REKEY_QEMU=1 \
  /usr/bin/python3 -IB tests/test_linux_deploy_guest.py -v DeployGuestTests.test_rekey
```

This case uses Aurora's supported text first-boot path, following the virtual keyboard approach in aurora-platform/tests/vm-firstboot.py. A new disposable guest receives a randomly generated test username and password. The test acknowledges the disposable recovery screen and declines the optional report. No host account, login session, password file, screen capture or recovery value is used. Do not reuse a test disk. It is discarded at the end of the test.

The first boot selects `aurora.firstboot=text` and requires the owner setup service to finish, the recovery display to be retired and any deferred initramfs build to complete. Two subsequent boots must prompt for disk unlock, accept the generated test input through the normal initrd and reach the graphical target and login prompt. Aurora maps a power-key tap to suspend. The harness holds the guest’s virtual power key for seven seconds to request shutdown, then starts QEMU again for each subsequent boot. Success requires a systemd shutdown and normal QEMU exit. A read-only check verifies the finished encryption journal, replacement LUKS slots and retirement of the temporary Boot key.

This does not exercise physical U-Boot or GRUB selection, Apple startup policy, Apple signature validation, APFS ownership, hardware SEP, login, desktop interaction, or native Recovery. No physical installation or partition deletion is authorized by these tests.
