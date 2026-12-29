# SPDX-License-Identifier: MIT
"""Build and inspect the standalone arm64 Recovery application on Linux."""
import hashlib
from pathlib import Path
import plistlib
import re
import shutil
import struct
import subprocess

import catalog
from catalog import MIB, Refusal, require
import media
import recovery

HERE = Path(__file__).resolve().parent
TITLE = media.PICKER_NAME
BUNDLE = TITLE + ".app"
IDENTIFIER = "org.aurorasilicon.experimental.fedora.usb"
EXECUTABLE = "AuroraFedora"
MARKER = {"AppName": BUNDLE, "ProductBuildVersion": "00A191", "ProductVersion": "12.1"}
FRAMEWORKS = "/System/Library/Frameworks"
# A small allowlist of public Darwin arm64 imports. These are linker
# declarations, not an Apple SDK, library binaries or a runtime on the USB.
IMPORTS = {
    "/usr/lib/libSystem.B.dylib": (
        "dyld_stub_binder ___stack_chk_guard ___stack_chk_fail _free _memset _memcpy _memmove "
        "_memcmp _strlen _posix_memalign _CC_SHA256 _CC_SHA256_Init _CC_SHA256_Update "
        "_CC_SHA256_Final ___error _open _close _lseek _pread _pwrite _ioctl _lstat _fstat _geteuid "
        "_openat _rename _renamex_np _mkdir _fsync"
    ),
    "/usr/lib/libobjc.A.dylib": (
        "_objc_msgSend _sel_registerName _objc_getClass _objc_autoreleasePoolPush _objc_autoreleasePoolPop"
    ),
    "/usr/lib/libz.1.dylib": "_uncompress",
    FRAMEWORKS + "/Foundation.framework/Versions/C/Foundation": "",
    FRAMEWORKS + "/AppKit.framework/Versions/C/AppKit": "",
}


def _tool(name):
    path = shutil.which(name)
    require(path and Path(path).is_absolute(), f"install {name} in a trusted PATH directory")
    return path


def _libraries(directory):
    for index, (install_name, exports) in enumerate(IMPORTS.items()):
        path = directory / f"library{index}.tbd"
        content = ("--- !tapi-tbd-v3\narchs: [ arm64 ]\nplatform: macosx\n"
                   f"install-name: '{install_name}'\n")
        if exports:
            content += ("exports:\n  - archs: [ arm64 ]\n"
                        f"    symbols: [ {', '.join(exports.split())} ]\n")
        path.write_text(content + "...\n", encoding="ascii")
        yield "-needed_library"
        yield path


def _command(*args):
    result = subprocess.run(args, env=media.ENV, stdin=subprocess.DEVNULL,
                            capture_output=True, timeout=300)
    if result.returncode:
        lines = (result.stderr + result.stdout).decode(errors="replace").splitlines()
        message = "\n".join(line for line in lines if not line.startswith("swift runtime:"))
        raise Refusal(f"{Path(args[0]).name} failed ({result.returncode}) {message[:1200]}")
    return result.stdout


def _link(directory, binary, index):
    require(re.fullmatch("[a-f0-9]{64}", index), "invalid picker index pin")
    pin = directory / "Index.swift"
    pin.write_text("func publishedDigest() -> Bytes { [" +
                   ",".join(map(str, bytes.fromhex(index))) + "] }\n", encoding="ascii")
    obj = directory / "Recovery.o"
    sources = [HERE / "Picker" / f"{name}.swift" for name in
               ("Images", "Layout", "Inventory", "Runtime", "Raw", "Evidence", "Volumes",
                "Files", "Install", "Interface")]
    _command(_tool("swiftc"), "-enable-experimental-feature", "Embedded", "-enable-experimental-feature",
             "Extern", "-target", "arm64-apple-none-macho", "-wmo", "-Osize", "-parse-as-library",
             "-module-cache-path", directory / "cache", "-c", *sources, pin, "-o", obj)
    _command(_tool("ld64.lld"), "-arch", "arm64", "-platform_version", "macos", "13.0", "13.0",
             "-e", "_main", "-adhoc_codesign", "-o", binary, obj, *_libraries(directory))


def build(directory, volume, index):
    """Pin the image index in code. Use no identity, credentials or entitlements."""
    app = volume / BUNDLE
    contents = app / "Contents"
    resources = contents / "Resources"
    binary = contents / "MacOS" / EXECUTABLE
    binary.parent.mkdir(parents=True, mode=0o700)
    loc = resources / "en.lproj"
    loc.mkdir(parents=True, mode=0o700)
    info = {"CFBundleExecutable": EXECUTABLE, "CFBundleIdentifier": IDENTIFIER, "CFBundleName": TITLE,
            "CFBundleDisplayName": TITLE, "CFBundleIconFile": "AuroraInstaller.icns",
            "CFBundleDevelopmentRegion": "en", "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "1",
            "LSMinimumSystemVersion": "13.0", "NSHighResolutionCapable": True,
            "AuroraImageIndexSHA256": index}
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    (loc / "InfoPlist.strings").write_text(f'"CFBundleDisplayName" = "{TITLE}";\n', encoding="ascii")
    icon = catalog.ROOT / "macOS/Packaging/AuroraInstaller.icns"
    shutil.copyfile(icon, resources / icon.name)
    _link(directory, binary, index)
    signer = _tool("rcodesign")
    _command(signer, "sign", "--config-file", "/dev/null", app)
    (volume / ".IAPhysicalMedia").write_bytes(plistlib.dumps(MARKER))
    (volume / ".metadata_never_index").touch(exist_ok=False)
    shutil.copyfile(icon, volume / ".VolumeIcon.icns")
    return inspect(volume, index)


def _mach(data, info, resources):
    """Check linking and the hashes of an ad hoc test build. There is no publisher identity."""
    why = "invalid native arm64 Recovery executable or ad hoc seal"
    signature, slots = recovery.signature_slots(data, why)
    commands, = struct.unpack_from("<I", data, 16)
    pos = 32
    libraries, platforms, starts = [], [], []
    for _ in range(commands):
        cmd, length = struct.unpack_from("<II", data, pos)
        if cmd == 0xc:
            name, = struct.unpack_from("<I", data, pos + 8)
            libraries.append(data[pos + name:pos + length].split(b"\0")[0].decode("ascii"))
        elif cmd == 0x32:
            platforms.append(struct.unpack_from("<II", data, pos + 8))
        elif cmd == 0x80000028:
            starts.append(struct.unpack_from("<Q", data, pos + 8)[0])
        pos += length
    require(sorted(libraries) == sorted(IMPORTS) and platforms == [(1, 13 << 16)]
            and len(starts) == 1 and pos <= starts[0] < len(data) - len(signature), why)
    # rcodesign emits an empty CMS wrapper for ad hoc code. Check all the
    # CodeDirectory bytes against the files instead of expecting a CMS signer.
    require(set(slots) == {0, 2, 0x10000} and slots[0][0] == 0xfade0c02
            and slots[2][0] == 0xfade0c01 and slots[0x10000][0] == 0xfade0b01
            and len(slots[0x10000][1]) == 8, why)
    cd = slots[0][1]
    require(len(cd) >= 88, why)
    version, flags, offset, name, special, count, end = struct.unpack_from(">7I", cd, 8)
    identifier = IDENTIFIER.encode("ascii") + b"\0"
    require(version >= 0x20400 and flags == 2 and special == 3 and cd[36:40] == b"\x20\x02\0\x0c"
            and 88 <= name <= offset - 96 - len(identifier) and cd[name:name + len(identifier)] == identifier
            and end == len(data) - len(signature) and data[end:] == signature
            and count == (end + 4095) // 4096 and offset + count * 32 == len(cd), why)
    for n, block in enumerate((info, slots[2][1], resources), start=1):
        at = offset - 32 * n
        require(hashlib.sha256(block).digest() == cd[at:at + 32], why)
    for i in range(count):
        digest = hashlib.sha256(data[i * 4096:min(end, (i + 1) * 4096)]).digest()
        require(digest == cd[offset + i * 32:offset + (i + 1) * 32], why)


def inspect(volume, index):
    contents = volume / BUNDLE / "Contents"
    info = catalog.read(contents / "Info.plist", 64 * 1024)
    doc = plistlib.loads(info)
    resources = catalog.read(contents / "_CodeSignature/CodeResources", MIB)
    files = plistlib.loads(resources)["files2"]
    binary = catalog.read(contents / "MacOS" / EXECUTABLE, 8 * MIB)
    require(doc["CFBundleExecutable"] == EXECUTABLE and doc["CFBundleIdentifier"] == IDENTIFIER
            and doc["CFBundleDisplayName"] == doc["CFBundleName"] == TITLE
            and doc["AuroraImageIndexSHA256"] == index
            and plistlib.loads(catalog.read(volume / ".IAPhysicalMedia", 4096)) == MARKER,
            "Recovery bundle, index pin and picker marker must agree")
    localized = "Resources/en.lproj/InfoPlist.strings"
    require(set(files) == {"Resources/AuroraInstaller.icns", localized}
            and catalog.read(contents / localized, 4096) == f'"CFBundleDisplayName" = "{TITLE}";\n'.encode(),
            "missing localized Recovery display name or incorrect resources")
    for name, rule in files.items():
        require(hashlib.sha256(catalog.read(contents / name, 2 * MIB)).digest() == rule["hash2"],
                "incorrect Recovery app resource digest")
    _mach(binary, info, resources)
    return hashlib.sha256(binary).hexdigest()
