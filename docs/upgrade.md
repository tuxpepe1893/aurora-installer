# Upgrade an installed Aurora startup volume from Linux

Use the Linux installation booted through the volume you intend to upgrade. Keep a separate working startup volume available. Connect power and check the exact name of the target. Two volumes with similar names can refer to different installations.

## Before changing the disk

1. Run `sudo aurora-upgrade --check`. Check the current volume, system firmware and fallback volume. For a 27.2 upgrade, stop if the system firmware is older than 27.2. The current volume's OS firmware can be older.
2. Check owner records with `sudo aurora-upgrade --owners`. Have an owner available at the Mac. Linux does not need the owner's password.
3. Use a compatible installer and APFS helper. The helper must preserve each Recovery generation's disk image. If a check refuses the hardware, bootloader, space or layout, stop before staging. A hardware trial that used a local build does not qualify a release.
4. Run `sudo aurora-upgrade` and read the breaking-change confirmation. Use `--grow-stub` only when the plan identifies an appropriate free extent. Check the verified backups of the container and iSCPreboot. Growth must also preserve the partition number, partition UUID, container and volume group. The command does not shrink Linux to make space.

On a laptop, keep the power adapter connected. Before growing the stub, charge the battery above 50%. If the command cannot detect the host battery, check that Linux reports the battery and its charge before retrying. A mouse or keyboard battery does not count.

## Staging and policy renewal

The installer stages the new firmware from the restore image and verifies personalized boot objects on Preboot and Recovery. Each existing Recovery directory must keep resolving to its own image throughout staging and rollback. Changing the common image while leaving an older signed root pointing to it breaks that guarantee.

**Retire the old target policy before the first Recovery boot.** The normal upgrade selects and verifies a working fallback, then sets aside only the target group's policy. Keep that fallback selected until Apple authorizes the upgraded volume. Never remove the policy of the current default. A successful `--stage-only` stops before this step. It is a diagnostic checkpoint. Stay in Linux and cancel staging before starting the normal upgrade.

Before entering Recovery, `sudo aurora-upgrade --cancel` can restore the staged state. Once Recovery has changed a policy, preserve the journal and backups. Do not manually restore an older iSCPreboot image over the new policies.

## Authorize and enroll

1. Shut down. Hold the power button until Startup Options loads. Select the exact volume shown by the installer. If Recovery is unpaired, authorize that volume using Apple's Startup Disk. If the disk is missing, requires reinstallation or authorization fails, leave Recovery open and record the message. A startup selection alone does not establish pairing.
2. After successful authorization, shut down. Hold power again, choose the same volume and continue. The installer checks the volume group and paired One True Recovery before attempting Stage 1 enrollment. Apple may need owner approval on both visits.
3. Let Finish Installation complete and restart. Check the running OS firmware, Stage 1 and Stage 2 versions in the chosen device tree. Confirm the selected startup volume and check that both policies match the active firmware and the enrolled object carries the expected manifest. Check the other policy groups as well. A changed policy signature can accompany unchanged boot hashes.
4. Verify normal startup, graphics, display, audio, radio devices and sleep separately. Keep the backups if any check fails. Never finalize while the staged bootloader and enrolled object disagree.

## Check which volume started Linux

Save the `aurora-upgrade --booted-from UUID` command printed after staging completes. Run it after returning to Linux with the volume group UUID from that command. A fallback can have the same firmware version. The check reads the running device tree without root privileges or disk access. It requires both the expected group and OS firmware 27.2. Missing or conflicting values stop the check.

If the check fails, keep the journal and backups and verify the startup selection before proceeding. A match still leaves Stage 1, Stage 2, policy and default startup checks to complete.

## Verify the EFI system partition after package updates

Package updates that upgrade `aura` or `uboot-aurora` can return exit code `0` even when `update-aura` did not replace the composed Stage 2 image on the EFI system partition (for example, Debian's `update-aura` dpkg trigger logs a warning and keeps the previous Stage 2). After updating boot packages, verify the actual ESP files before rebooting:

```sh
aurora-esp-check esp --esp /boot/efi
```

The check is read-only. It inspects `m1n1/boot.bin`, `m1n1/boot-ctxr.bin`, and any active Stage 2 path reported in the device tree, verifies the board device tree is present, and compares the embedded Aura Stage 2 and decompressed U-Boot payload against `/usr/lib/aurora-boot/aura.bin` and `/usr/lib/aurora-boot/u-boot-nodtb.bin`. If it reports a mismatch or a stale U-Boot commit, run `sudo update-aura` and run `aurora-esp-check esp` again before restarting. To inspect a fresh install payload archive before deploying it, run `aurora-esp-check zip --board <board> <payload.zip>`.

### Offline verification of an owner-signed Stage 2

Use `--owner-public-key` for an enforcing Aura build. This requires an independent trusted copy of the exact enforcing Aura executable, the exact decompressed U-Boot binary after its owner seed has been filled, and the owner's raw 32-byte **public** key. A distribution's empty U-Boot seed cannot be used for this comparison. Supply the minimum security version that the enrolled policy requires.

```sh
aurora-esp-check file ./boot.bin --board j713 \
  --owner-public-key /trusted/stage2.pub --min-secver 3 \
  --installed-aura /trusted/aura.bin --installed-uboot /trusted/u-boot-seeded.bin \
  --aura-dir /trusted/aura
```

The example board and version are illustrative. The same options work on `esp` and `zip`. The verifier executes `tools/secboot_sign.py` from the trusted Aura installation or checkout, defaulting to `/usr/share/aura`. Never point it at code from the input archive or candidate ESP. Missing verification support, a mismatched template, an unsigned or stale trial, or either invalid signature causes failure. Each board image must be signed after composition. The packager refuses to derive missing OLED board files by splitting a signed or enforcing image.

This checks the owner's signatures over the whole image and its appended payloads, the signed version, board DTBs and exact U-Boot bytes. It does not enroll Stage 1, validate the UKI against the seed's certificates or attest to what the machine booted. A signature trailer alone on a legacy image makes no authentication claim.

## Evidence boundary

A 13.5 to 27.2 conversion on an M1 Pro preserved the original group and booted Linux after policy renewal and two owner-led Recovery visits. It used a test build, manual preparation of free space, owner records and a local launcher. The trial temporarily selected a fallback and restored the target default before the first Recovery visit. That exception required an owner present to recover the machine. It is unsafe for unattended use. This run does not establish compatibility for another firmware generation or qualify the shipping installer.

## Check Wi-Fi and Bluetooth after the upgrade

Linux can report the new startup firmware while the radio drivers still use files from the previous release. On systems with [Aurora's radio firmware service](../tools/wifi-firmware/README.md), connect to the network and check the log for the current boot.

```sh
sudo journalctl -b -u aurora-wifi-firmware.service --no-pager
```

- **New files staged for the next boot.** Let the service finish. Verify that the intended startup volume is selected and safe to boot, save your work and restart normally. Check the log again. Avoid reloading radio drivers in a running session, especially over Wi-Fi.
- **Drivers started with the new files.** Test Wi-Fi and Bluetooth. If the service also confirms that the EFI system partition is current, leave its files in place. A message about the files on disk alone cannot confirm what the running drivers loaded.
- **Deferred, failed or restored previous files.** Keep the backups and the service log. A deferred download can retry on a later boot with network access. If the service reports a failure or restores files, resolve that result before treating the radios as upgraded.
- **No service or no log.** Follow the distribution's firmware verification procedure. Radio readiness is still unknown.

### When the firmware archive has warnings

If your distribution provides `aurora-firmware-refresh --check`, “no new files” means the comparison found nothing to add. The archive can include Bluetooth variants and camera tuning for many Macs. A skipped Bluetooth entry or a partial camera tuning count alone cannot tell you whether this Mac has the files it needs.

- For Bluetooth, use the radio service result above. On systems with the Aurora radio tool, `sudo aurora-wifi-firmware check` compares the proposed radio files with the installed set without replacing them. If it reports a missing file for your radio, keep the working files and save the diagnostic.
- For the camera, try a preview and check the current boot's kernel messages for a missing sensor tuning file or a fallback. A preview can work with fallback tuning. If you cannot confirm which tuning the driver loaded, leave that check open.

Keep the backups while investigating a device failure. An archive count alone is no reason to replace working firmware.
