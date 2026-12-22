# aurora-restore

Puts macOS back on an Apple silicon Mac from a running Aurora system: pick a version, and Apple's own installer installs it from Recovery. The reverse of [aurora-whole-disk](../whole-disk/README.md).

```sh
aurora-restore list                       # versions Apple offers for this Mac
sudo aurora-restore plan 27.2.1           # dry run: every change, in Aurora and in Recovery
sudo aurora-restore apply 27.2.1          # prepare it (typed confirmation)
sudo aurora-restore plan 27.2.1 --replace # give macOS Aurora's Linux space instead
sudo aurora-restore cancel                # remove a prepared request
aurora-restore dfu-help                   # restore from a second computer (erases everything)
sudo aurora-restore media 27.2.1 --device /dev/sda  # write a bootable macOS installer USB disk
```

## Why it works this way

A Mac starts only a macOS that Apple's installer set up. The installer creates the APFS volume group, has Apple's signing server personalize the boot files for this Mac, and asks a machine owner to approve the new startup policy, which the Secure Enclave then signs. Linux can't do any of that. So the work is split:

- **In Aurora** the tool reads this Mac's board from the device tree (the first `compatible` entry, `apple,<target-type>`). It looks up that board in each full installer's `supportedDeviceIDs` in Apple's Software Update catalog, and checks the installer's own BuildManifest on Apple's server with a few range requests (about 9 MB). It then plans the disk and writes `aurora/restore/request.json` and a generated `restore.sh` to Aurora's EFI partition. In the default `alongside` mode it first shrinks the btrfs root online (file system, then partition) to leave a free gap before Apple's System Recovery. If the disk already has a large enough gap, nothing is shrunk. With an encrypted root (btrfs on LUKS2) it shrinks the file system inside the volume and then the partition in the table on disk, leaving the LUKS header where it is and asking for no passphrase. The open volume keeps its old size until the restart into Recovery and is never written past the new end. `cancel --regrow` after such a restart grows the partition, asks for one more restart so the volume is opened at that size, and then grows the file system.
- **In Recovery** (hold the power button, Options, Terminal) the user runs the one line `apply` prints. `restore.sh` has every value written in. It checks each partition is where the plan put it, the partition count and the network, and stops with no change if anything differs. It asks for the confirmation phrase again, and with `--replace` it deletes exactly the listed Linux partitions. It then creates the APFS container (`diskutil addPartition`), downloads `InstallAssistant.pkg` from Apple (resumable, size checked), installs it with `installer` (Apple's signature check) and starts the installer app. If `installer` fails after installing the app (seen with 27.2.1 in System Recovery: the package's script copies the package to `/Volumes/<label>Applications/…`, without the slash, which is Recovery's RAM disk and fills up), the script removes that stray folder and moves the downloaded package into the app as `SharedSupport.dmg` itself. `restore.sh --check` runs only the checks. Every value from the disk or Apple's catalog that goes into `restore.sh` is refused if it holds a control character and is written single-quoted (numbers and identifiers must match a strict pattern), so a volume name or title can't add commands.

`restore.sh` is an unsigned script that Recovery runs as root from Aurora's EFI partition: its trust rests on nobody else having write access to that partition.

The tool never writes APFS, the startup security policy, NVRAM or the boot loader. `list`, `plan` and `apply --dry-run` write nothing.

A gap on the disk can still belong to a whole-disk migration. Before reusing space, `apply` (including `--dry-run`) and `cancel --regrow` check both the mounted EFI partition and this installation’s startup System volume. Recovery writes its removal journal before deleting macOS. A power loss can leave that journal pending even when Linux has no record yet.

An unfinished or unreadable removal journal, a pending `removed.json` or `grow-luks.json` under `aurora/whole-disk/`, or an ambiguous `claimed.json` stops the request. Leave those records in place. You can still inspect the layout with `plan` and withdraw the restore request with plain `cancel`. After an interrupted restore, use `cancel --dry-run` to list the request files. Plain `cancel` removes only `restore.sh`, `request.json` and their two `.tmp` files under `aurora/restore/`. It leaves the whole-disk records alone.

If an older installer already removed macOS and Linux could never start the migration, you can choose to give up the Linux claim. Review `sudo aurora-restore retire-removal --dry-run`. It requires the completed Recovery journal to match the EFI record and every retained partition. The original area must still be free, or a single recognized macOS container must have returned there. An outstanding claim, grow, restore request, changed layout or incomplete record stops the operation.

The retained list must match the GPT in order, partition UUID, offset and size. Linux also compares known partition types and raw type GUIDs, including swap and XBOOTLDR. When both the name recorded by Recovery and the corresponding GPT type are unknown, a type-only change cannot be detected. Check those entries before confirming.

Only if that is your intent, run `sudo aurora-restore retire-removal` and type the confirmation shown for this record. This saves a verified copy as `aurora/whole-disk/retired-<partition UUID>.json` on the EFI partition before withdrawing `removed.json`. A retry can use an identical saved copy. Leave both files in place if the saved copy differs. The operation leaves the partition table, System journal, any reinstalled macOS and all Linux filesystems as they are. It cannot undo deletion, recover files or repair Recovery login. Review a fresh plan afterward. A separate `cancel --regrow --dry-run` can check for free space immediately after the Linux root.

Space: the installer package size twice (package and installed app) plus 35 GB for macOS, about 66 GiB for 27.2.1. With `--replace`, Aurora's small startup container stays until macOS is installed, because its recovery account is the owner that approves the new macOS. Remove it afterwards from macOS with Aurora Installer.

It refuses: a board Apple's catalog doesn't list for the version; an older build than the newest of its major (Apple usually won't personalize those) unless `--older` is given; a root that isn't a single btrfs partition, plain or one LUKS volume, followed by System Recovery (`alongside`); a shrink that would leave Linux under its used size plus 10 GiB; and a Mac with no macOS and no recovery account, where nobody can approve a new macOS. In that last case it points to `dfu-help`.

## Run on a real Mac

One run, J700AP, system firmware 27.2, encrypted btrfs root, macOS removed before with `aura remove-macos` (Omarchy build of these tools, 2026-12-13):

- `apply 27.2.1` shrank the encrypted root online from 236.4 GB to 165.5 GB; scrub clean, and the next start unlocked it with the mapping at the new size.
- The installation's own Recovery (one long hold, Options) opened Recovery Assistant with “Your Mac has no volumes to recover”: no Utilities menu, no Terminal, only Erase Mac. The recovery account was `finalized` and listed in Preboot's `AdminUserRecoveryInfo.plist`. Cause unknown. `apply` now names System Recovery when the disk has no macOS.
- System Recovery (27.2) gave a Terminal. `restore.sh --check` passed there; the run created the 70.9 GB container in the planned gap and downloaded the package (resumed once).
- `installer -pkg … -target "/Volumes/macOS 27.2.1"` installed the app, then failed: the package's script copied the package to `/Volumes/macOS 27.2.1Applications/…` and filled Recovery's RAM disk. Finished by hand (stray folder removed, package moved in as `SharedSupport.dmg`); the script now does the same.
- The script's own message for that failure stopped it with `LABEL?: unbound variable` (bash 3.2 and a curly quote after `$LABEL`); fixed.
- Apple's installer app, started from Terminal, offered the recovery account as the owner of the new volume and took its password. macOS 27.2.1 installed and starts; it became the default startup disk. The Linux root still unlocks, scrub clean, every kept partition in place.
- After the restore macOS lies after Linux on the disk, where an APFS container can't grow back over it. The Omarchy installer's Remove Omarchy refused that layout (it expects macOS before Linux) and changed nothing. The way back to macOS alone on that Mac: the Linux partitions and the startup container were deleted from macOS (`diskutil eraseVolume free none`, `diskutil apfs deleteContainer`), then Recovery's Erase Mac, after an Apple Account sign-in, laid the disk out afresh and reinstalled macOS. The owner reported this; the layout after it was not recorded.

Not run on a Mac: `--replace`, `--unattended`, `cancel --regrow`, the fixed script from start to end, Apple's installer started from the installation's own Recovery, and setup without an iPhone or Apple ID.

## Installer USB disk (`media`)

`media` writes what `createinstallmedia` writes on a Mac: GPT, a 200 MiB EFI partition and an HFS+ volume with the Install macOS app from `InstallAssistant.pkg`'s Payload, its `SharedSupport.dmg` (streamed from Apple, SHA-1 from the package's checked table of contents, read back after writing), `/.IAPhysicalMedia`, the update's boot plists and a blessed `System/Library/CoreServices`. Started from Startup Options on the target Mac, the USB disk boots into recoveryOS and launches the macOS installer (a full macOS installer, not a firmware-only mode). Only a USB whole disk with nothing mounted or in use is accepted, after a typed confirmation. Needs `mkfs.hfsplus` (hfsplus-tools/hfsprogs), `mkfs.vfat` and the kernel's hfsplus. User steps: [firmware-update-usb.md](../../macOS/docs/firmware-update-usb.md).

## Development

`sudo make media-test` writes installer media from a synthetic package to a 1 GiB loop device and checks it (layout, files, bless, `fsck.hfsplus`); `HFSPLUS_BIN=<dir>` if `mkfs.hfsplus` isn't on PATH. `make check` (unprivileged; needs `sfdisk` and `unshare` for the Recovery-script tests, which run `restore.sh` in a user and mount namespace against stand-ins for `diskutil`, `curl` and `installer`). `sudo make image-test DIR=<scratch> LOGS=<dir>` runs the real `plan`/`apply`/`cancel`/`apply --replace` on a loop device with 4096-byte sectors, synthetic Apple containers and a 100 GiB sparse btrfs root. It reads Apple's catalog, so it needs the network. A fourth argument `crypt` (`image-test.sh <scratch> <logs> <version> crypt`) runs it with the root on LUKS2 and stands in for each restart by closing and reopening the volume.

`make install DESTDIR=... PREFIX=/usr` installs the tool with `apple_remote.py` (range reads: HTTP, xar, UDIF, GPT, HFS+), WHOLE-DISK's disk rules (`aurora_whole_disk.py`) and `apfs_ro.py`. `make install PRODUCT=<name>` also writes the one-line `product` file that makes the messages and the confirmation phrase say that name instead of Aurora (see [aurora-whole-disk](../whole-disk/README.md)). Runtime: Python 3, util-linux (`sfdisk`, `partx`, `findmnt`, `lsblk`, `blockdev`), btrfs-progs, and `cryptsetup` when shrinking a LUKS2 root (which must have a single, dynamically sized encrypted segment).
