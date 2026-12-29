#!/usr/bin/python3 -I
# SPDX-License-Identifier: MIT
"""Exercise the Recovery reset on regular files only. Never open a physical disk."""
import argparse
import concurrent.futures
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
LINUX = ROOT / "tools/linux-installer"
FIXTURE = ROOT / "macOS/Tests/AuroraAppleInstallerTrustCoreTests/Fixtures/m1-pro-2026-09-28/converged-before"
sys.path.insert(0, str(LINUX))
import flash
import media
import picker_app
from catalog import MIB, require


def compile_replay(directory, level):
    executable = directory / ("replay-" + level)
    sources = [LINUX / "Picker" / (name + ".swift")
               for name in ("Images", "Layout", "Inventory", "Evidence", "Volumes", "Files", "Install")]
    doubles = [HERE / ("Picker" + name + ".swift") for name in ("Replay", "Reports", "Simulation")]
    subprocess.run(["swiftc", "-parse-as-library", "-enable-experimental-feature", "Extern", "-" + level,
                    "-static-stdlib", "-lcrypto", "-lz", *sources, *doubles, "-o", executable], check=True)
    subprocess.run([executable], check=True)
    subprocess.run([executable, "--reports", FIXTURE], check=True)
    return executable


def restore(directory, binary, image, expected, output):
    """Read the actual FAT and replay its pinned application inputs."""
    volume = directory / "volume"
    volume.mkdir()
    with flash._source(image, expected) as source:
        require(flash.wd.entry_info(source["table"]["entries"][0])["name"] == media.PICKER_NAME,
                "expected the Apple Recovery image")
        fd = source["fd"]
        subprocess.run(["mcopy", "-s", "-i", f"/proc/self/fd/{fd}@@{MIB}", "::/*", volume],
                       check=True, pass_fds=(fd,))
    index = media.file_hash(volume / "Images/index.bin", 2 * MIB)
    app = volume / picker_app.BUNDLE
    require(plistlib.loads((app / "Contents/Info.plist").read_bytes())["AuroraImageIndexSHA256"] == index,
            "wrong picker payload")
    picker_app.inspect(volume, index)
    (directory / "vendorfw").mkdir()
    (directory / "vendorfw/marker").write_bytes(b"synthetic fixture\n")
    marker = directory / "marker.cpio"
    with marker.open("xb") as dest:
        subprocess.run(["cpio", "--quiet", "-o", "-H", "newc", "--owner=0:0"],
                       cwd=directory, input=b"vendorfw/marker\n", stdout=dest, check=True)
    subprocess.run([binary, volume, index, marker, output], check=True)
    shutil.copyfile(marker, output / marker.name)
    esp = output / "esp.img"
    with esp.open("xb") as file:
        file.truncate(500 * MIB)
    media.run("mkfs.fat", "-g", "64/32", "-F", "32", "-S", "4096",
              "-i", "517D3B44", "-n", "EFI - OMARC", esp)
    media.run("mcopy", "-s", "-i", esp, *sorted((output / "ESP").iterdir()), "::/")
    media.run("fsck.fat", "-n", esp)
    media.run("e2fsck", "-fn", output / "boot.img")
    media.run("btrfs", "check", "--readonly", "--check-data-csum", output / "root.img")
    print("PASS restored Boot, Root and EFI filesystems")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image", type=Path)
    parser.add_argument("--image-sha256")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    require(os.geteuid() != 0 and sys.platform == "linux" and __debug__, "run unprivileged on Linux without -O")
    os.umask(0o077)
    if args.image or args.image_sha256 or args.output:
        require(args.image and re.fullmatch("[a-f0-9]{64}", args.image_sha256 or "") and args.output
                and not os.path.lexists(args.output), "supply the image, its trusted pin and a new output directory")
        require(shutil.disk_usage(args.output.parent).free > 42 << 30, "need 42 GiB for full replay")
    with tempfile.TemporaryDirectory(dir=args.output.parent if args.output else None) as temp:
        directory = Path(temp).absolute()
        jobs = max(1, min(int(os.getenv("AURORA_BUILD_JOBS", "10")), 2))
        with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
            debug, release = [pool.submit(compile_replay, directory, level) for level in ("Onone", "O")]
            debug.result()
            binary = release.result()
        if args.image:
            restore(directory, binary, args.image, args.image_sha256, args.output.absolute())


if __name__ == "__main__":
    main()
