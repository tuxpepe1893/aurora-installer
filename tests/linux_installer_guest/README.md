# Disposable ARM64 deployment tests

Run as an ordinary Linux user. Use a trusted Fedora Aurora ARM64 runtime from `aurora_linux.py export-runtime` and a private J313 Fedora KDE USB image from `aurora_linux.py build` or `image`. Take `runtime_sha256` from the trusted runtime builder and `manifest_sha256` from the media preparation result. The image hash and UKI hash serve other purposes. Keep all media and firmware local.

The host needs bubblewrap with support for unprivileged user namespaces and `--ro-bind-fd`, Python 3.12+ with cryptography, qemu-system-aarch64, sfdisk, cpio, zstd, debugfs, fdtput, and dracut's lsinitrd. Allow 2 GiB of guest RAM plus temporary files. Use a private directory on a filesystem supporting sparse files, with at least 30 GiB free. Each test creates a fresh temporary subdirectory and a sparse 251 GB logical disk. The launcher removes that subdirectory on exit. KVM is used on ARM64 when accessible. Set `AURORA_DEPLOY_TCG=1` to force emulation.

From the repository root, supply the two trusted digest values and file names for your own build.

```sh
export AURORA_DEPLOY_SCRATCH="$HOME/aurora-test-scratch"
mkdir -m 700 "$AURORA_DEPLOY_SCRATCH"
export AURORA_DEPLOY_IMAGE="$HOME/private/j313-kde.img"
export AURORA_DEPLOY_RUNTIME="$HOME/private/arm64.zip"
export AURORA_DEPLOY_MANIFEST_SHA256="$manifest_sha256"
export AURORA_DEPLOY_RUNTIME_SHA256="$runtime_sha256"
AURORA_DEPLOY_QEMU=1 /usr/bin/python3 -IB tests/test_linux_deploy_guest.py -v
```

With no opt-in, only the launcher and signal checks run. Each deployment runs in a separate namespace with no network or host block devices. All input files are mounted read-only. QEMU gets a synthetic target and the read-only installer disk. The tests neither capture credentials nor publish serial logs.

All cases start with the 48 GiB gap from the dual-device Btrfs geometry in `test_linux_space.py`. The direct case installs once. The interrupted case stops QEMU after Boot was verified and before Root finished, confirms both GPT copies still mark exactly three staging entries, then requires a fresh plan and console confirmation to resume. Only the test console receives those confirmations. The kernel sees native 4 KiB sectors throughout.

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
