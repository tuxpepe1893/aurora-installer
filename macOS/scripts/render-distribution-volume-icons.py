#!/usr/bin/env python3
"""Render each distribution's startup volume icon (.icns) from its logo source.

As the Asahi Linux installer does, a new startup volume shows the logo of the
distribution it holds in Startup Options. The sources are the ones the brand
manifest (Resources/BrandSources/manifest.json) records for the chooser, checked
against their recorded SHA-256; nothing else is fetched or drawn.

Usage: render-distribution-volume-icons.py SOURCES_DIR [OUTPUT_DIR]

SOURCES_DIR holds fedora-remix.svg, arch.svg, debian.svg and nixos.svg as
downloaded from the manifest's source URLs. Ubuntu's is our own drawing, in
Packaging/DistributionIcons. OUTPUT_DIR defaults to
Packaging/DistributionIcons. Needs rsvg-convert and Pillow.
"""
import hashlib
import io
import json
import re
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / 'Resources/BrandSources/manifest.json'
# ICNS PNG records, smallest first.
RECORDS = ((16, b'icp4'), (32, b'icp5'), (64, b'icp6'), (128, b'ic07'), (256, b'ic08'),
           (512, b'ic09'), (1024, b'ic10'))
# The logo fills at most this share of the square, centred, as Startup Options'
# own icons leave a margin.
FILL = 0.8

# icon -> (source file, manifest entry whose source it is)
SOURCES = {
    'fedora': ('fedora-remix.svg', 'DistributionLogos/fedora-dark.png'),
    'arch': ('arch.svg', 'DistributionLogos/arch.png'),
    'debian': ('debian.svg', 'DistributionLogos/debian.png'),
    'nixos': ('nixos.svg', 'DistributionLogos/nixos.png'),
    'omarchy': (None, 'DistributionLogos/omarchy.png'),
    # Our own artwork, kept beside the icons; not downloaded.
    'ubuntu': (ROOT / 'Packaging/DistributionIcons/ubuntu.svg', 'DistributionLogos/ubuntu.png'),
}


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def render_svg(svg, width):
    with tempfile.TemporaryDirectory() as scratch:
        out = Path(scratch) / 'out.png'
        subprocess.run(['rsvg-convert', '-w', str(width), '-o', str(out), str(svg)], check=True)
        return Image.open(out).convert('RGBA')


def fedora_remix_dark(svg):
    """The sheet's top-left Remix mark in the dark treatment the chooser's
    fedora-dark.png uses: Fedora Blue lozenge, white 'fedora', white 'remix'."""
    text = svg.read_text()
    blue, white = 'rgb(60, 110, 180)', 'rgb(255, 255, 255)'

    def recolour(element_id, colour):
        nonlocal text
        pattern = re.compile(r'(<(?:rect|path)\b[^>]*?id="' + element_id + r'"[^>]*?>)', re.S)
        match = pattern.search(text)
        if not match:
            raise ValueError('Fedora Remix sheet changed: ' + element_id)
        element = re.sub(r'fill:[^;"]+', 'fill:' + colour, match.group(1), count=1)
        text = text[:match.start()] + element + text[match.end():]

    recolour('rect2467', blue)
    for number in range(2417, 2428, 2):
        recolour('path%d' % number, white)
    with tempfile.TemporaryDirectory() as scratch:
        recoloured = Path(scratch) / 'sheet.svg'
        recoloured.write_text(text)
        # The sheet is 384x128 with 128x64 cells; the mark is the top-left cell.
        sheet = render_svg(recoloured, 384 * 16)
    return sheet.crop((0, 0, 128 * 16, 64 * 16))


def trimmed(image):
    box = image.getchannel('A').getbbox()
    if not box:
        raise ValueError('empty logo')
    return image.crop(box)


def square(logo, size):
    limit = max(1, round(size * FILL))
    scale = min(limit / logo.width, limit / logo.height)
    fitted = logo.resize(
        (max(1, round(logo.width * scale)), max(1, round(logo.height * scale))),
        Image.LANCZOS)
    canvas = Image.new('RGBA', (size, size), (0, 0, 0, 0))
    canvas.paste(fitted, ((size - fitted.width) // 2, (size - fitted.height) // 2), fitted)
    return canvas


def icns(logo, largest):
    records = b''
    for size, kind in RECORDS:
        if size > largest:
            continue
        png = io.BytesIO()
        square(logo, size).save(png, format='PNG', optimize=False)
        data = png.getvalue()
        records += kind + struct.pack('>I', len(data) + 8) + data
    return b'icns' + struct.pack('>I', len(records) + 8) + records


def main():
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    sources = Path(sys.argv[1])
    output = Path(sys.argv[2]) if len(sys.argv) == 3 else ROOT / 'Packaging/DistributionIcons'
    manifest = json.loads(MANIFEST.read_text())
    for name, (source, entry) in SOURCES.items():
        record = manifest[entry]
        if source is None:
            # Aurora Silicon's own artwork, bundled at 512 px.
            path = ROOT / 'Resources' / entry
            if sha256(path.read_bytes()) != record['sha256']:
                raise ValueError(entry + ' does not match the manifest')
            logo, largest = trimmed(Image.open(path).convert('RGBA')), 512
        else:
            path = sources / source
            if sha256(path.read_bytes()) != record['source_sha256']:
                raise ValueError(str(source) + ' does not match ' + entry + "'s recorded source")
            image = fedora_remix_dark(path) if name == 'fedora' else render_svg(path, 2048)
            logo, largest = trimmed(image), 1024
        data = icns(logo, largest)
        (output / (name + '.icns')).write_bytes(data)
        print(name + '.icns', len(data), sha256(data))


if __name__ == '__main__':
    main()
