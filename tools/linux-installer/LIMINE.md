# Optional Fedora menu entry for Omarchy on the M1 Air

Run this separate step from the original Omarchy desktop after the Linux installer has published all three Fedora partitions. The installer leaves the primary menu alone. This helper appends one top-level **Aurora Fedora Remix** entry to `/boot/efi/limine.conf`. Omarchy remains the default. The helper leaves boot policy, both EFI programs, the partition table, SEP, firmware and NVRAM unchanged. It never reboots the Mac.

## Check the installation

Use the trusted installer checkout, the original prepared directory or mounted `AURORA_MEDIA` data partition, and the `manifest_sha256` saved when building that media. Use the directory containing `aurora-media.json`. Keep the Fedora ESP unmounted. Run from the repository root with the system Python and its `cryptography` module. Replace the placeholders before running.

```sh
tool=tools/linux-installer/limine_menu.py
source_dir=/absolute/path/to/AURORA_MEDIA
manifest=REPLACE_WITH_ORIGINAL_MANIFEST_SHA256
sudo /usr/bin/python3 -IB "$tool" plan --source "$source_dir" --manifest-sha256 "$manifest"
```

The plan opens the internal disk read-only. In a private mount namespace it briefly mounts the new FAT filesystem read-only. It reconstructs the install from the signed catalog and payload, current Apple firmware handoff and original GPT entries. It compares the final GPT, unique secondary EFI partition GUID, FAT serial, exact `aurora/install-ids`, generated stanza and Fedora ARM64 GRUB file. A different startup group, firmware, U-Boot build or payload can invalidate the plan. Keep the existing boot path if any check fails.

The supported primary layout is the J313 non-enforcing U-Boot path, packaged Limine 12.11.3, one expanded Omarchy group with the hashed `linux-aurora` UKI first, default index 2, a one-second quiet timeout and no remembered selection. The helper refuses a competing menu, an enrolled configuration hash, another top-level entry or an existing Fedora target. A successful plan checks the boot files and installation records. It cannot certify the first Fedora startup, Apple Recovery or verified boot.

## Add the entry

Connect AC power, charge to at least 30 percent, finish any running boot trial and let updates and snapshot jobs finish. Keep a separate working recovery path available. Review the requested operation and menu digest. Use the entire `plan_sha256` from the matching read-only plan.

```sh
sudo /usr/bin/python3 -IB "$tool" add --source "$source_dir" --manifest-sha256 "$manifest" --plan-sha256 REPLACE_WITH_PLAN_SHA256
```

Type the displayed `ADD LIMINE` confirmation with its digest prefix on the local terminal. The helper takes the same `/run/lock/boot-partition.lock` advisory lock as [limine-entry-tool](https://gitlab.com/Zesko/limine-entry-tool/-/blob/1.41.0/install/arch-linux/limine-entry-tool/usr/bin/limine-entry-tool), checks the approved state again and saves a private backup under `/var/lib/aurora-limine/`. It stages the menu beside the original, preserving every original byte, then renames it into place and checks the readback. The lock coordinates cooperating writers. Avoid other changes during this step. A rename cannot make FAT immune to power loss. If a write is interrupted or verification fails, inspect the menu before restarting.

At startup press **Space** during the quiet timeout to show [Limine's menu](https://github.com/Limine-Bootloader/Limine/blob/v12.11.3/CONFIG.md#L87-L132). Select **Aurora Fedora Remix** and press **Enter**. In the test layout with a single UKI and collapsed Snapshots, two presses of **Down** reach it. Select by name if the menu differs. The entry uses the [EFI chainloader](https://github.com/Limine-Bootloader/Limine/blob/v12.11.3/CONFIG.md#L350-L358) to load the new ESP's `/EFI/fedora/grubaa64.efi` by GPT GUID. Without input the original Omarchy entry starts.

## Restore the original menu

Return to the original desktop. The Fedora partitions and installer media are unnecessary for this step. Get a fresh restore digest, pass it to the second command and type the displayed `RESTORE LIMINE` confirmation.

```sh
sudo /usr/bin/python3 -IB "$tool" plan-restore
sudo /usr/bin/python3 -IB "$tool" restore --plan-sha256 REPLACE_WITH_RESTORE_PLAN_SHA256
```

Restore requires the exact appended menu and its matching private backup. A later kernel update, snapshot or [Omarchy menu reset](https://github.com/omacom/omarchy/blob/quattro/bin/omarchy-refresh-limine) may change or replace the file. In that case the helper stops and preserves the newer configuration. Do not force an older menu over new kernel entries. The backup contains the original local configuration and identifiers. Keep it private. This menu rollback does not uninstall Fedora.

## Reproduce the tests

```sh
/usr/bin/python3 -IB tests/test_linux_limine_menu.py
AURORA_LIMINE_EFI=/absolute/path/to/BOOTAA64.EFI /usr/bin/python3 -IB tests/test_linux_limine_guest.py
```

The second test is opt-in. Extract `limine-binary/BOOTAA64.EFI` from the [official signed 12.11.3 release](https://github.com/Limine-Bootloader/Limine/releases/tag/v12.11.3) after verifying its detached signature against the [release fingerprint](https://github.com/Limine-Bootloader/Limine/blob/v12.11.3/AUTHORS.md). The test pins the binary SHA-256. Run as an ordinary user on Linux with bubblewrap, util-linux, mtools, ARM64 GRUB modules, `grub2-mkimage`, `qemu-system-aarch64` and Fedora's `edk2-aarch64` pflash images. It uses a synthetic 4 KiB-sector disk and generated GRUB probes. It tests manual selection, the original default and refusal of a missing target despite an identically named decoy. No Mac, USB device or proprietary firmware is involved.
