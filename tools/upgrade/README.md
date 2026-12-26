# aurora-upgrade

Upgrade the installed Aurora startup firmware stub from Linux using `aurora-stub`. See the [upgrade procedure](../../docs/upgrade.md) before you begin. Allow for two Recovery visits. Apple may ask for owner approval once to authorize the startup disk and again to enroll the bootloader.

Use an `aurora-stub` build whose `inspect` output advertises `update-firmware capability: preserve-recovery-image`. Each existing Recovery generation must still open its original disk image during a firmware change. The helper preserves those links in the image swap transaction. The installer checks for this support before changing disk layout or disarming Finish Installation. Cancellation remains available.

Keep the power adapter connected during the upgrade. On a Mac with a system battery, the installer checks for external power during preflight, after confirmation, after backup and after any container growth. A peripheral battery or charger does not count. If power is disconnected between steps, reconnect it and keep the backups. You can still run `--cancel` to undo a staged upgrade before Recovery.

## Usage

```sh
sudo aurora-upgrade --check                  # read-only preflight and plan
sudo aurora-upgrade --owners                 # read-only machine-owner discovery for this volume group
sudo aurora-upgrade                          # interactive breaking-change confirm, backup, stage, prepare Recovery
sudo aurora-upgrade --grow-stub              # also grow (or relocate+grow) a cramped stub in place before staging
sudo aurora-upgrade --cancel                 # restore old policy, startup volume, and firmware before Recovery
```

## Owner discovery and Recovery authorization

Linux never collects, stores, or transmits any macOS password:

1. `aurora_owner.py` (and `aurora-upgrade --owners`) reads the volume group's
   `LocalPolicy` presence in `iSCPreboot` and non-secret owner records in the
   unencrypted `Preboot` volumes (`AdminUserRecoveryInfo.plist` and
   `CryptoUserInfo.plist`, plus unencrypted `Data` Open Directory `name` /
   `generateduid` records when present) read-only via `apfuse`. It works
   identically whether FileVault is on or off and ignores authentication
   secrets.
2. When staging a Stage 1 job on the ESP (`stage1-job.json`), only the verified
   owner short name, owner UUID, volume group UUID, and Stage 1 digest are
   written — never any password or credential.
3. In One True recoveryOS (1TR), `aurora-stage1-enrol.sh` verifies the target
   volume group and displays one plain no-echo prompt:
   `Password for <owner> to authorise the Aurora update: `.
   It passes the password strictly in memory over an anonymous pipe into
   `aurora-auth-pty.sh` for Apple's `bputil` and `kmutil`, retries on wrong
   password, and aborts cleanly without writing the password to files, logs,
   environment variables, command-line arguments, or NVRAM.
4. Lab auto-fill (`--cred`) is refused by default and available only behind the
   explicit `--lab-autofill` CLI flag with a root-owned mode `600` credential
   file.

## How it works

### One upgrade at a time

If an upgrade or cancellation is already running, wait for it to finish. The command takes a lock before inspecting the startup volumes and keeps it through backup, staging, preparation and any rollback. This applies even when the two commands use different backup directories. Read-only checks and owner discovery do not take this lock.

The file at `/run/aurora-upgrade.lock` remains after the command exits. Its presence does not mean an operation is active. Leave it in place. Linux releases the lock when the command and its last helper holding the descriptor exit. Separate tools that modify the disk directly do not use this lock.

### Interrupted preparation

The preflight uses `apfuse info` and `apfuse walk` to check the iSCPreboot policy files. Install `apfuse` alongside `aurora-stub` before you start.

Leave the default startup volume unchanged while the upgrade runs. The installer checks its name again after confirmation and backup, before switching defaults or setting aside a policy, and before showing Recovery instructions. If that name changes or cannot be read after staging starts, stay in Linux. Keep the backups and recovery record. Verify which volume is selected before using the printed cancellation command. The checks cannot prevent another process from changing the default between a check and a write.

Before disarming or staging, the installer records the original firmware and startup policy inventory in the selected backup directory. This includes `--stage-only`, which leaves the startup selection alone. A failed stage triggers a fresh inspection before the command reports that the original firmware is back. If the journal is missing, the command only inspects the result. If staging stopped before the helper returned and a journal remains unidentified, stay in Linux and keep the backup directory and journal for inspection.

Before you enter Recovery, run `sudo aurora-upgrade --cancel` from the original Linux session to undo a staged upgrade. Use the same backup directory you selected for the upgrade. If cancellation itself stops during a policy rename, you can repeat the command in that session.

If you chose a custom backup directory or helper, use the cancellation command the installer printed. It includes those options and quotes paths with spaces. If growth required a fresh backup directory, select the directory used for staging. Keep the earlier backup of the smaller container as well.

Cancellation stops before rollback if it cannot find or read the recovery record. Check the path and whether the backup disk is mounted. Older full upgrades with a saved record can still be cancelled. Some older stage-only upgrades wrote a journal without a recovery record. In that case, stay in Linux and keep the journal and backups for manual review. The journal alone cannot tell the installer whether another directory holds a pending startup policy change.

If the firmware is back but the startup selection could not be restored, keep the backup directory and retry cancellation. The installer checks the firmware and policies again and skips a startup selection that already succeeded. A later journal or an unexpected startup selection stops the retry. Finish this recovery before starting another upgrade, even if you choose a different backup directory.

When the original startup volume needs restoring, the installer records the recovery path beside the firmware journal before rollback can remove the journal. This link keeps new attempts on the same Linux installation from overlooking unfinished work. If the backup disk is offline, mount it at the original location and retry cancellation with the staging directory. Keep the link and the recovery record until restoration finishes. Earlier interrupted upgrades may have only the record in their backup directory.

For new upgrades the installer records each intended rename before asking the helper to move the policy. On retry it checks the volume group, file hashes, firmware journal and current startup selection. If the original policy is already back in place, cancellation proceeds directly to firmware rollback. It restores the original startup selection last, after a fresh inspection confirms the original firmware, matching Preboot and Recovery directories, both policy bindings and an empty journal. When the helper lists several generations, each must have a matching boot and Recovery pair. Checks from different generations cannot be combined. An empty journal alone cannot distinguish a completed rollback from a lost journal. Upgrades started with an earlier installer lack these records and retain the earlier cancellation behavior.

Before undo starts, the installer records hashes of the complete journal steps that can remain after an interruption. It checks any pending undo against the last remaining step. A missing journal triggers read-only verification. An unrelated or unrecognized partial journal stops cancellation. Keep the original backup directory and journal if this happens. A partial rollback started before these hashes were saved may require manual review.

The final check also requires a usable startup state and an enrolled Stage 1 bound to its manifest and boot policy. An armed stub can pass if its original enrollment remains intact.

If the policy inventory is ambiguous or the journal or default has changed, keep the fallback selected and preserve the backups and journal for inspection. After Recovery has started, do not cancel or restore an earlier policy. A saved policy alongside a replacement blocks a new upgrade until the earlier upgrade is accounted for. Do not delete the saved policy to make the check pass.

### Upgrade steps

Before inspecting disks, the command checks the running volume group, OS firmware and system firmware in the Linux device tree. Older installations can supply only the legacy names. If multiple names exist for one property, their values must agree. If these checks stop an upgrade or cancellation, keep the backups and journal and verify which startup volume booted Linux before trying again.

1. Verifies the Mac's system firmware meets the `27.2` floor, the current stub
   is older than `27.2`, the bootloader is 16 KiB aligned, the stub container
   has enough free space (or plans an in-place grow / relocate-and-grow into an
   unallocated GPT extent when `--grow-stub` is passed, keeping the same
   partition, PARTUUID, container UUID, and volume group), and another startup
   volume (macOS or a second stub) is available as a fallback.
2. Takes SHA-256-verified compressed backups of the stub container and
   `iSCPreboot` under `/var/lib/aurora-upgrade` (mode `0600`), plus a GPT dump
   before growing if `--grow-stub` is used.
3. Disarms Finish Installation if armed, then stages the personalized `27.2`
   firmware beside the existing boot directory (`aurora-stub update-firmware
   --stage --personalize --commit`).
4. On a single-stub Mac, temporarily switches the default startup volume to
   macOS (or `--fallback`) and sets aside the stub's old boot policy
   (`aurora-stub policy-retire --from-this-stub --commit`) so Recovery can
   create a fresh `27.2` policy and enroll the bootloader. If preparation fails,
   the installer checks whether it can restore the old state
   automatically.
5. Prints instructions for authorizing the upgraded volume in Apple’s Startup Disk before entering paired Recovery.

## Recovery authorization

The runner checks the selected volume group and reads its pairing status before prompting. In unpaired Recovery, Apple’s Startup Disk is the only prompt. Select the named volume there. If it is missing or requires reinstallation, leave Recovery open. If the app is unavailable, use Apple menu → Startup Disk.

Closing the app returns status 75 to the caller. Enrollment is pending. Do not mark the operation complete, swap the installer markers, retry authentication or restart automatically. Verify the selected disk and the updated policy before entering paired power-button Recovery. Only a verified paired session proceeds to the Stage 1 prompt. An ordinary session cannot be converted to a power-button session by selecting a volume.

## Reading the preflight

Install an `aurora-stub` with `check-firmware` support before starting an upgrade. The installer checks the restore plan against the macOS 27.2 build for the running Mac’s board (26B123, 26B7124 or 26B8125) before confirmation and checks the selected release again during staging. A local `--ipsw` must contain that release. Cancellation does not require the restore image.

If the stub needs growth or is armed for Finish Installation, `--check` validates the restore plan but skips personalization and staging. If you proceed with growth and staging fails, restoring the old firmware leaves the larger container and any partition move in place. Keep the backups.

If inspection fails for the booted group, resolve the reported helper error before retrying. A partial inspection does not establish that an upgrade is in progress. The enrolled Stage 1 and the installer’s pending `boot.bin` are checked separately.

The preflight uses `apfuse` to check the Recovery app on the target and on other armed stubs, including with `--stage-only`. It reads the executable name from the app’s Info.plist and checks the launcher, step2.sh and boot.bin. An incomplete app can prevent Finish Installation from running even when the directory exists. If a check fails, inspect the named volume before retrying. Cancellation remains available independently.

The normal upgrade also checks fallback volumes, including when you specify `--fallback`. The tool matches startup names to APFS volume groups and looks for a pair of boot and recovery policy files from the same generation in iSCPreboot. A sibling stub also needs a successful inspection that links the active boot directory and enrolled object to its policy. Ambiguous names, missing policies and pending installations can prevent selection. These checks cannot prove that a fallback boots. Keep a tested recovery path available.

## Tests

```sh
make -C tools/upgrade check
```

## Making room for an upgrade

Run `sudo aurora-upgrade --check --grow-stub` to inspect the proposed layout. A container can grow into the unallocated sectors immediately after it. Relocation needs a separate aligned extent large enough for the entire new container. For example, a 2,384 MiB partition growing to 8,192 MiB needs 5,808 MiB directly after it or an 8,192 MiB extent elsewhere on the same disk. Deleting files inside another partition will not create this space.

The installer does not shrink other partitions. Leave disk management tools closed during the upgrade. If the layout changes during backup or relocation, stop and inspect the current layout before retrying. A stopped relocation can leave a copy in the destination extent.

### Preparing a slim Mach-O Stage 1 for a distribution

The optional `make install-stage1` target installs a Python module beside the Recovery helpers. It requires the pinned Aura submodule at build time. Run `make check-stage1` to exercise an isolated installation. The existing `aurora-upgrade` command does not invoke this module yet.

The optional package includes the MIT-licensed `aurora_stage1.py` and two GPL-2.0-only tools from Aura, `fill_stage1_config.py` and `macho_boot_object.py`. Include both licenses in the distribution package metadata and retain the source notices.

For an ordinary, unpadded Mach-O launcher, pass the archive bytes, an `aurora_stage1.Release`, the confirmed EFI partition UUID and the existing Stage 2 path to `aurora_stage1.prepare`. Use trusted distribution metadata for the exact build version, commit, archive SHA-256, and sizes and SHA-256 digests of both `aura.bin` and `aura-boot.macho`. Keep the build version separate from the release tag. The caller must verify the target against the enrolled Stage 1 and the Recovery application.

The module checks both members, fills the factory configuration in the raw image and rebuilds the matching wrapper with Aura's own tools. This also updates the identifiers derived from the raw bytes. Hash the returned bytes separately for the upgrade helper and retain the original release digests. The command must still check the installed version, destination and launcher before writing. Keep padded and secure installations on their existing paths.

### Testing a reset after saving the Recovery job

On Linux, the writer flushes the job file before renaming it, then flushes the filesystem before the directory and checks the saved bytes. On FAT32, flushing the directory first can leave a readable job on a free cluster if the machine resets between those calls. While it replaces a job, it also holds the old file open until both flushes are done, then lets it go and flushes both again. Otherwise the disk may store the freed cluster before the new directory entry. A reset in between can leave the old job's cluster unused. A flush or readback failure after rename leaves the result uncertain. Stay in Linux and check the EFI system partition before retrying.

From the repository root, run `bash tests/esp-job-reset.sh` for an optional synthetic FAT32 test. It uses an unprivileged x86_64 KVM guest with a disposable 128 MiB image and no network. The test expects an Arch Linux style host with merged /usr, a readable kernel at `/usr/lib/modules/$(uname -r)/vmlinuz`, matching VFAT modules, Python 3, Bash, make, GNU cpio, dosfstools, kmod, zstd and qemu-system-x86_64. Set TMPDIR to a directory with space for the test files.

Three trials each replace a job or create one in a new directory. The guest resets immediately after publication without unmounting. A second guest reads the image read-only and compares paths and whole-file hashes. A dirty FAT flag is expected after the reset. The fixture simulates owner discovery and APFS inputs. It does not test a physical power cut or an actual Recovery enrollment.

Run `bash tests/esp-job-reset.sh --matrix` for 90 resets. The test crosses three destinations (replacement, new directory and existing empty directory), five reset points, two FAT32 cluster sizes (512 and 1024 bytes) and three repetitions. After file fsync or rename, the job is still pending. These 36 observations check that the control file survives and report the cold inventory and read-only filesystem check. They may show temporary files or unused clusters. After the first post-rename flush, the second flush and successful return, the remaining 54 cases also require matching file inventories and reject allocation errors, except for the one unused cluster of a replaced job after the first two flushes. A digest match alone can miss a broken FAT chain.
