#!/usr/bin/python3 -I
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Aurora's Linux creator and the offline ARM64 installer entry point."""
import argparse
import io
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import zipfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.dont_write_bytecode = True
MODELS = {
    "j313": "MacBook Air M1 (MacBookAir10,1)",
    "j715": "MacBook Air M4 15-inch (Mac16,13)",
}
PROFILES = {
    "fedora-kde": "Aurora Fedora Remix KDE",
    "fedora-gnome": "Aurora Fedora Remix GNOME",
    "fedora-minimal": "Aurora Fedora Remix Minimal",
}
DT = Path("/sys/firmware/devicetree/base/compatible")


def host_board(path=DT, arch=None):
    """Only a native Apple silicon device tree can offer a local installation."""
    if (arch or platform.machine()) != "aarch64":
        return None
    try:
        with path.open("rb") as f:
            data = f.read(1025)
        values = data.decode("ascii").rstrip("\0").split("\0")
    except (OSError, UnicodeError):
        return None
    if (len(data) <= 1024 and len(values) >= 2
            and re.fullmatch("apple,j[0-9]{3,4}[a-z]{0,2}", values[0])
            and re.fullmatch("apple,t[0-9]{4}", values[1])):
        return values[0][6:]
    return None


def model(value):
    name = str(value).strip().lower()
    aliases = {"macbookair10,1": "j313", "mac16,13": "j715"}
    result = aliases.get(name, name.removeprefix("apple,").removesuffix("ap"))
    if result not in MODELS:
        raise ValueError("choose an available target Mac by board or model identifier")
    return result


def prompt_choice(title, options):
    print(title)
    for i, desc in enumerate(options.values(), 1):
        print(f"  {i}. {desc}")
    while True:
        reply = input("Choose a number, or Enter to cancel. ").strip()
        if not reply:
            return None
        if reply.isascii() and reply.isdigit() and len(reply) < 4 and 1 <= int(reply) <= len(options):
            return tuple(options)[int(reply) - 1]
        print("Choose one of the listed options.")


def menu():
    board = host_board()
    if board:
        print(f"Apple silicon detected ({board.upper()}).")
        modes = {"usb": "Create a USB installer for an Apple silicon Mac"}
        if board == "j313":
            modes["local"] = "Review a second Fedora installation on this Mac"
        action = prompt_choice("Aurora Linux installer", modes)
        if not action:
            return
        if action == "local":
            print("The review reads the existing layout. It never shrinks or writes a partition.")
            source = input("Prepared installer directory (Enter cancels) ").strip()
            if not source:
                return
            pin = input("Its separately saved manifest SHA-256 ").strip()
            return ["plan", "--source", source, "--manifest-sha256", pin]
    else:
        print("This computer is a USB creator only. The internal disk is never an installation target.")
        if not prompt_choice("Aurora Linux installer",
                             {"usb": "Create a USB installer for an Apple silicon Mac"}):
            return
    print("These installers require a working Apple-authorized Linux startup on the Mac.")
    target = prompt_choice("Target Mac", MODELS)
    if not target:
        return
    distro = prompt_choice("Distribution", PROFILES)
    if not distro:
        return
    print(f"Selected {MODELS[target]} / {PROFILES[distro]} ({target}, {distro}, Beta).")
    print("Internal side-by-side installation is being tested on the M1 Air.")
    print("Other models can prepare media and check its contents only.")
    modes = {"preview": "Check the signed release without downloading an OS",
             "build": "Build EFI media for an existing Linux boot manager"}
    if target == "j313" and distro == "fedora-kde":
        modes["picker-build"] = "Build Apple Startup Options media to replace Linux from paired Aurora Recovery"
    mode = prompt_choice("Next step", modes)
    if not mode:
        return
    argv = [mode] if mode == "picker-build" else [mode, "--model", target, "--profile", distro]
    if mode in ("build", "picker-build"):
        if mode == "picker-build":
            print("This experimental installer erases the existing Linux system after owner confirmation.")
            print("It needs working paired Recovery with a finalized Aurora owner and independent backups.")
        output = input("New disk image file (Enter cancels) ").strip()
        if not output:
            return
        argv += ["--output", output]
        runtime = "archive"
        if board and mode == "build":
            runtime = prompt_choice("Installer runtime", {
                "archive": "Use a trusted ARM64 runtime ZIP",
                "local": "Use the Fedora Aurora kernel and tools installed on this Mac",
            })
            if not runtime:
                return
        if runtime == "archive":
            path = input("Trusted ARM64 runtime ZIP (Enter cancels) ").strip()
            if not path:
                return
            pin = input("SHA-256 provided by the trusted runtime builder (Enter cancels) ").strip()
            if not pin:
                return
            argv += ["--runtime", path, "--runtime-sha256", pin]
        if input("Type BUILD to download and create a file. No USB will be erased. ") != "BUILD":
            return
    return argv


def arguments():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("detect", help="report the creator or target role without touching disks")
    for name, help_text in (
        ("preview", "check the current signed distribution catalog"),
        ("prepare", "fetch the authenticated OS and model firmware to a new directory"),
        ("build", "prepare and build an offline USB disk image in one step"),
        ("image", "build an offline disk image from a prepared directory"),
        ("picker-image", "create a J313 KDE installer for Apple Startup Options and Recovery"),
        ("picker-build", "download and build the J313 KDE Recovery reset image in one step"),
        ("verify", "verify the offline payload, firmware binding and Recovery app"),
        ("plan", "review space and Recovery for an add-only installation"),
        ("install", "confirm a reviewed plan and deploy into unallocated space"),
        ("live", "verify the USB in RAM and offer an installation review"),
        ("latest", "compare the latest Apple restore image to the reviewed input"),
        ("extract-latest", "extract model files privately from the latest Apple IPSW for validation"),
        ("extract-legacy", "inspect the exact 13.5 M1 input in a separate private directory"),
        ("verify-research", "recheck a private firmware report and every output"),
        ("export-runtime", "package an ARM64 runtime on a trusted Fedora Aurora builder"),
        ("flash-plan", "check a disposable USB against a previously built image"),
        ("flash", "confirm a reviewed USB plan and verify the write"),
    ):
        p = commands.add_parser(name, help=help_text)
        if name in ("preview", "prepare", "build", "latest", "extract-latest",
                    "extract-legacy", "verify-research"):
            p.add_argument("--model", help="J313AP, J715AP or Mac product identifier")
        if name in ("preview", "prepare", "build"):
            p.add_argument("--profile", choices=tuple(PROFILES), default="fedora-kde")
            p.add_argument("--channel", choices=("rc", "testing"), default="rc")
        if name in ("image", "picker-image", "verify", "plan", "install", "live"):
            p.add_argument("--source", type=Path, required=True)
            p.add_argument("--manifest-sha256", required=True)
        if name in ("prepare", "build", "image", "picker-image", "picker-build",
                    "export-runtime", "extract-legacy", "extract-latest"):
            p.add_argument("--output", type=Path, required=True)
        if name in ("image", "build", "picker-image", "picker-build"):
            p.add_argument("--runtime", type=Path, required=name.startswith("picker-"))
            p.add_argument("--runtime-sha256", required=name.startswith("picker-"))
        if name == "export-runtime":
            kernel = p.add_mutually_exclusive_group()
            kernel.add_argument("--kernel-release")
            kernel.add_argument("--kernel-dir", type=Path,
                                help="trusted, extracted usr/lib/modules/<release> including vmlinuz")
        if name in ("image", "build"):
            p.add_argument("--kernel-release")
        if name == "extract-latest":
            p.add_argument("--ipsw", type=Path, help="use an existing Apple download after verification")
        if name == "verify-research":
            p.add_argument("--directory", type=Path, required=True)
            p.add_argument("--report-sha256", required=True)
        if name in ("plan", "install"):
            p.add_argument("--size-gib", type=int, default=48)
        if name in ("install", "flash"):
            p.add_argument("--plan-sha256", required=True)
        if name in ("flash", "flash-plan"):
            p.add_argument("--image", type=Path, required=True)
            p.add_argument("--image-sha256", required=True)
            p.add_argument("--device", type=Path, required=True)
    return parser


def preview(board, profile, channel):
    import catalog
    buf = io.BytesIO()
    catalog.download(f"{catalog.FEEDS}/{profile}/channels/{channel}/{catalog.CATALOG}",
                     buf, 4 * catalog.MIB)
    row = catalog.release(buf.getvalue(), board, profile, channel)
    return {"board": board, "profile": profile, "channel": channel, "sequence": row["sequence"],
            "image": row["payloadArtifact"]["fileName"], "bytes": row["payloadArtifact"]["sizeBytes"],
            "catalog_signature": "verified", "payload_downloaded": False}


def prepare(directory, board, profile, channel):
    import catalog
    import firmware
    import media
    if os.geteuid() == 0:
        raise PermissionError("prepare installer files as an ordinary user")
    selected = firmware.resolve(board)
    print(f"Selected Apple {selected.version} ({selected.build}). Feed status {selected.feed_status}.")
    if "fedora" not in selected.distributions:
        print("This model firmware has no Fedora qualification. A local install needs target firmware.")
    catalog.fetch(directory, board, profile, channel)
    receipt = firmware.extract(selected, directory)
    pin = media.bind(directory, board, profile, channel, selected, receipt)
    return {"manifest_sha256": pin, "board": board, "profile": profile, "channel": channel,
            "pinned_firmware": selected.version, "apple_latest": selected.latest_version,
            "feed_status": selected.feed_status, "firmware_files": receipt["files"]}


def image(args, source, digest):
    import media
    return media.create_image(args.output, source, digest, args.kernel_release,
                              args.runtime, args.runtime_sha256)


def execute(args):
    name = args.action
    if name == "detect":
        board = host_board()
        return {"board": board, "usb_creator": True, "local_review": board == "j313"}
    if name in ("plan", "install") and host_board() != "j313":
        raise ValueError("only USB creation and verification are available on this host")
    if hasattr(args, "model"):
        board = model(args.model or host_board())
    if name == "preview":
        return preview(board, args.profile, args.channel)
    if name in ("latest", "extract-latest", "extract-legacy", "verify-research"):
        if name == "latest":
            import dataclasses
            import firmware
            return dataclasses.asdict(firmware.inspect_latest(board))
        import firmware_research
        if name == "verify-research":
            return firmware_research.verify_research(board, args.directory, args.report_sha256)
        if os.geteuid() == 0:
            raise PermissionError("create model bundles as an ordinary user")
        if name == "extract-latest":
            if args.ipsw is None:
                return firmware_research.latest_download(board, args.output)
            return firmware_research.stage_research(board, args.ipsw, args.output)
        return firmware_research.stage_legacy(board, args.output)
    if name == "export-runtime":
        import live
        return {"runtime_sha256": live.export_runtime(args.output, args.kernel_release, args.kernel_dir)}
    if name == "prepare":
        return prepare(args.output, board, args.profile, args.channel)
    if name in ("picker-image", "picker-build"):
        import picker
        if name == "picker-image":
            return picker.create_image(args.output, args.source, args.manifest_sha256,
                                       args.runtime, args.runtime_sha256)
        import tempfile
        picker.check_builder(args.output, args.runtime, args.runtime_sha256)
        with tempfile.TemporaryDirectory(dir=args.output.parent) as tmp:
            source = Path(tmp) / "source"
            result = prepare(source, "j313", "fedora-kde", "rc")
            return result | picker.create_image(args.output, source, result["manifest_sha256"],
                                                args.runtime, args.runtime_sha256)
    if name in ("image", "build"):
        if os.geteuid() == 0 or os.path.lexists(args.output):
            raise ValueError("choose a new image file and run as an ordinary user")
        import live
        live.check_runtime(args.runtime, args.runtime_sha256, args.kernel_release)
        if name == "image":
            return image(args, args.source, args.manifest_sha256)
        import tempfile
        with tempfile.TemporaryDirectory(dir=args.output.parent) as tmp:
            source = Path(tmp) / "source"
            result = prepare(source, board, args.profile, args.channel)
            return result | image(args, source, result["manifest_sha256"])
    if name in ("flash", "flash-plan"):
        import flash
        if name == "flash-plan":
            return flash.plan(args.image, args.device, args.image_sha256)
        return flash.write(args.image, args.device, args.image_sha256, args.plan_sha256)
    import media
    import recovery
    if name in ("verify", "live"):
        print("Checking all signed release parts, boot files and Recovery inventory.", flush=True)
        with media.opened(args.source, args.manifest_sha256) as (doc, (_, sizes, _, archive)):
            import hashlib
            verifier = recovery.verifier(recovery.template(archive))
            result = {"recovery_check_sha256": hashlib.sha256(verifier).hexdigest(),"board": doc["board"], "profile": doc["profile"], "image_bytes": sum(sizes),
                      "release": "verified", "recovery_inventory": "verified",
                      "firmware": doc["version"], "apple_authorization": "untested"}
        if name == "verify":
            return result
        print(f"Offline media verified for {result['board']} / {result['profile']}.", flush=True)
        if host_board() != result["board"] or host_board() != "j313":
            print("No compatible installation target. No disk was changed.", flush=True)
            return result
    import linux_target
    return linux_target.command(args)


def main(argv=None):
    os.umask(0o077)
    argv = sys.argv[1:] if argv is None else argv
    try:
        if not argv:
            argv = menu()
            if not argv:
                print("Cancelled. No disk was changed.")
                return 0
        result = execute(arguments().parse_args(argv))
        print(json.dumps(result, sort_keys=True, indent=2), flush=True)
        return 0
    except (KeyboardInterrupt, EOFError):
        print("Stopped by operator. Review the disk before restarting any interrupted write.", file=sys.stderr)
        return 130
    except ImportError as exc:
        print(f"Missing dependency ({exc.name}). See the Linux installer prerequisites.", file=sys.stderr)
    except (OSError, RuntimeError, ValueError, KeyError, subprocess.SubprocessError,
            zipfile.BadZipFile) as exc:
        print(f"Stopped. {exc}", file=sys.stderr)
    except Exception as exc:
        if type(exc).__module__ not in ("firmware", "firmware_research", "aurora_whole_disk", "apfs_ro"):
            raise
        print(f"Stopped. {exc}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
