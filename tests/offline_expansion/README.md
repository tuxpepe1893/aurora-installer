# Rehearsing an interrupted whole-disk relocation

These are isolated tests for Aurora's [whole-disk layout](../../macOS/docs/whole-disk.md). They do not enable installation, remove macOS, change boot policy or provide a device writer. [Issue 423](https://github.com/aurora-silicon/aurora-installer/issues/423) still blocks removal. Keep macOS installed.

The normal root mover needs space for a separate, non-overlapping copy. This experiment asks whether paired Recovery could move the closed encrypted root left by less than its length and leave Fedora to grow it after boot. The **resulting partition order** follows the project design. The **overlapping copy** is experimental and has no production entry point.

| Order on disk | Proposed result |
| --- | --- |
| Apple iSC | Keep the original start and end |
| Aurora startup container, including paired Recovery | Copy intact into the gap |
| EFI system partition and Linux boot partition | Move with the startup container |
| One encrypted Fedora root | Move left and retain the original end |
| Apple System Recovery | Keep the original start and end |

## Run the tests

From a checkout of this branch, as an ordinary user on Fedora Linux, run the following command.

```sh
tests/offline_expansion/run.sh
```

The runner uses Bash 5, a Swift 6 Linux toolchain including `swift-format`, a linker, `readelf`, `libcrypto.so.3`, Python 3 with Fedora's `python3-cryptography`, `cryptsetup` and Bubblewrap. The system must support nested unprivileged user namespaces. Select the Swift toolchain via `PATH` and set `AURORA_BUILD_JOBS` to a positive job count if needed. The default is 10. Allow memory for a 512 MiB anonymous test disk, a separate test header and the compiler.

The runner mounts just the required source and tools read-only inside an isolated namespace. It has a private device directory, temporary storage in RAM and no network access. It checks that both removal switches are off, then exercises the Swift fixtures and the Python suite under debug and optimized builds. A missing cross-language test or a skipped case fails the run.

## What the tests establish

1. **Recovery inventory.** The native removal tests and read-only diagnostics use invented records and the project's archived M1 Pro inventory fixtures. They distinguish the two retained Recovery volumes from any Recovery volume on iSC or macOS. A Data volume and its own group can share a UUID. The diagnostic never authorizes removal.
2. **Partition tables.** Both implementations derive the target partitions independently from a synthetic mirrored GPT. The Python reference calls the existing Aurora table helpers. The fixtures cover 512-byte and 4,096-byte sectors and both possible slot orderings after hypothetical removal. Unexpected partitions or unexplained table damage stop the simulation.
3. **Data movement.** The native fixtures verify a precomputed inventory before copying, after each write and on resumption. The copy proceeds from low to high addresses, with pieces no larger than the displacement. Reversal proceeds from high to low addresses. The expanded space past the copied payload must still match the original suffix, including when the boundary falls inside a piece.
4. **Cold restart.** A Swift process uses two private anonymous files. Python interrupts it during GPT updates and overlapping writes, then starts new processes against the same image and sealed inventory. It checks the partition boundaries, payload hashes and a fresh LUKS2 header using a disposable test input before movement, after movement, after reversal and after the final forward pass. No mapping is opened. The remaining payload consists of test patterns.
5. **Return to Fedora.** Before the first copy, the fixture pins a fresh Ed25519 public key and issues a random challenge for the plan. After verifying the destination, it signs a completion record covering the plan, inventory, both GPT copies and relocated root digest. A separate verifier checks the same evidence and signature on every transition. An EFI receipt alone grants no authority. Tests reject a changed payload, a new signer, inconsistent mapping or filesystem observations and replay after release. The project's grow logic runs with simulated commands and observations. No real filesystem is mounted, resized or booted.

## Where reversal ends

The relocation tests begin with a synthetic gap where macOS would have been. Reversal restores that starting layout and the original Fedora bytes. It cannot recover macOS or its paired Recovery. The intermediate GPT can point to a partly overwritten root. An ordinary boot or any competing writer during this phase would be unsafe.

The test harness supplies exclusive custody and a separate trusted identity. The signing key, challenge and verifier state live only in the test process. Restarting the verifier loses the challenge and invalidates the old completion. A physical implementation would need independent durable recovery records, protection against replay after release, a way to prevent normal boot during an incomplete move, verified data and header preservation, a trusted signer in paired Recovery and actual hardware recovery tests. Simulated write interruptions cover the modeled cuts and barriers. They cannot predict storage-controller behavior after power loss.

Owner access to both retained Recovery environments after removal, owner enrollment, effects of activation state, signed boot, SEP unlock and the expanded Btrfs filesystem still need separate hardware evidence. The Linux digest shim is test-only. Native macOS compilation and 1TR verification remain separate.
