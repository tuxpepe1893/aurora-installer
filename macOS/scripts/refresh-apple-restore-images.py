#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Refresh the list of Apple's public macOS restore images for Custom stubs.

Build-time only; the installer never runs this. It reads the public
ipsw.me index for every Apple silicon Mac, keeps only restore images that
Apple's own CDN serves (https://updates.cdn-apple.com/.../*.ipsw), and
rewrites the JSON between the markers in
Sources/AuroraFirmware/AppleRestoreImageIndex.swift. The index only names
where an image is: when one is used, the installer still requires the
image's own BuildManifest to carry this Mac's board and the named build.

Review the diff before committing it, as for any change to a source list.
"""
import argparse
import json
from pathlib import Path
import re
import sys
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
TARGET = ROOT / 'Sources/AuroraFirmware/AppleRestoreImageIndex.swift'
API = 'https://api.ipsw.me/v4'
BEGIN = '  static let source = #"""\n'
END = '\n    """#\n'
# swift-format indents a multi-line string's lines and its closing delimiter.
INDENT = '    '
MAC = re.compile(r'^(Mac[0-9]+,[0-9]+|MacBookAir[0-9]+,[0-9]+|MacBookPro[0-9]+,[0-9]+|Macmini[0-9]+,[0-9]+|iMac[0-9]+,[0-9]+)$')
BUILD = re.compile(r'^[0-9]{2}[A-Z][0-9]{1,5}[a-z]?$')
VERSION = re.compile(r'^[0-9]+(\.[0-9]+){1,2}$')
BOARD = re.compile(r'^[a-z][0-9a-z]+ap$')
URL = re.compile(r'^https://updates\.cdn-apple\.com/[A-Za-z0-9._/-]+\.ipsw$')
DATE = re.compile(r'^[0-9]{4}-[0-9]{2}-[0-9]{2}$')


def fetch(path):
    request = urllib.request.Request(API + path, headers={'User-Agent': 'aurora-installer-build'})
    with urllib.request.urlopen(request, timeout=60) as response:
        return json.load(response)


def collect(devices, firmwares_for):
    images = {}
    for device in devices:
        identifier = device['identifier']
        if not MAC.match(identifier):
            continue
        boards = [b['boardconfig'].lower() for b in device.get('boards', []) if 'boardconfig' in b]
        for firmware in firmwares_for(identifier):
            url, build, version = firmware['url'], firmware['buildid'], firmware['version']
            released = (firmware.get('releasedate') or '')[:10]
            if not (URL.match(url) and BUILD.match(build) and VERSION.match(version) and DATE.match(released)):
                continue
            entry = images.setdefault(url, {'version': version, 'build': build, 'released': released, 'url': url, 'boards': set()})
            if (entry['version'], entry['build']) != (version, build):
                raise SystemExit(f'{url} is listed as two builds')
            entry['boards'].update(b for b in boards if BOARD.match(b))
    out = []
    for entry in images.values():
        if entry['boards']:
            entry['boards'] = sorted(entry['boards'])
            out.append(entry)
    return sorted(out, key=lambda e: (e['released'], e['build'], e['url']))


def render(images):
    lines = ['{"schema":1,"images":[']
    lines.append(',\n'.join(json.dumps(image, separators=(',', ':'), sort_keys=True) for image in images))
    lines.append(']}')
    return '\n'.join(INDENT + line for line in '\n'.join(lines).split('\n'))


def write(images, target=TARGET):
    text = target.read_text()
    start = text.index(BEGIN) + len(BEGIN)
    end = text.index(END, start)
    target.write_text(text[:start] + render(images) + text[end:])


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.parse_args(argv)
    devices = fetch('/devices')
    images = collect(devices, lambda identifier: fetch(f'/device/{identifier}?type=ipsw')['firmwares'])
    write(images)
    print(f'{len(images)} restore images written to {TARGET.relative_to(ROOT)}')


if __name__ == '__main__':
    main(sys.argv[1:])
