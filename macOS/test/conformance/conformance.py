#!/usr/bin/env python3
"""Installer conformance matrix: every recorded Mac x distribution x install mode.

For each cell it replays the machine through the native installer's own
inspection, firmware selection, planning and boot-chain admission
(Development/InstallerDryRun), then checks the pinned boot chain, the
distribution payload and the One True Recovery step against that result.

    conformance.py --dry-run PATH/TO/InstallerDryRun \
        [--distro fedora=DIR --distro arch=DIR --distro nixos=DIR] \
        [--catalogs URL_OR_DIR] [--digests DIR] [--cache DIR] \
        [--markdown OUT.md] [--json OUT.json]

Modes:
  fresh         every existing non-macOS install removed first (macOS only)
  side-by-side  the machine as captured, with its existing install kept

Verdicts: PASS (everything a dry run can prove holds), FAIL (a check failed,
with the reason) and UNTESTED-ON-HW (all software checks hold; the listed
hardware test is still needed). Nothing here writes to a disk, signs, or
talks to a Mac.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import time
import sys
import tempfile
import unicodedata
import urllib.error
import urllib.request
import zipfile
import zlib

HERE = Path(__file__).resolve().parent
MACOS = HERE.parents[1]
REPO = MACOS.parent
DISTROS = {'fedora': 'fedora-aurora', 'arch': 'alarm-aurora', 'nixos': 'nixos-aurora'}
ALL_DISTROS = dict(DISTROS, omarchy='omarchy-aurora', debian='debian-aurora', ubuntu='ubuntu-aurora')
DESKTOPS = ('gnome', 'kde', 'minimal')
DESKTOPS_BY_DISTRO = {distro: DESKTOPS for distro in DISTROS}
DESKTOPS_BY_DISTRO['debian'] = DESKTOPS
DESKTOPS_BY_DISTRO['ubuntu'] = ('gnome', 'minimal')
DESKTOPS_BY_DISTRO['omarchy'] = ('hyprland',)
MODES = ('fresh', 'side-by-side')


def identity_value(name):
    """A hosting value from Packaging/identity.conf, the one place it is set."""
    conf = HERE.parents[1] / 'Packaging/identity.conf'
    for line in conf.read_text().splitlines():
        key, _, value = line.partition('=')
        if key.strip() == name:
            return value.strip().strip('"')
    raise KeyError(name)


DEFAULT_CATALOGS = identity_value('INSTALLER_PUBLIC_BASE') + '/installer/Profiles'
TYPE_NAMES = {
    '69646961-6700-11aa-aa11-00306543ecac': 'Apple_APFS_ISC',
    '7c3457ef-0000-11aa-aa11-00306543ecac': 'Apple_APFS',
    '52637672-7900-11aa-aa11-00306543ecac': 'Apple_APFS_Recovery',
    'c12a7328-f81f-11d2-ba4b-00a0c93ec93b': 'EFI',
    '0fc63daf-8483-4772-8e79-3d69d8477de4': 'Linux Filesystem',
}
STUB_FILE_LIMIT = 10000  # a stub System volume holds tens of files, macOS hundreds of thousands
TRUST_ROOT_DER_PREFIX = bytes.fromhex('302a300506032b6570032100')


# ---------------------------------------------------------------- pins

def stage2_pin(workflow, gitlink):
    """Use the gitlink for a shared checkout. An independent checkout needs a full SHA."""
    if 'aura-stage2' not in workflow and 'repository: aurora-silicon/aura' not in workflow:
        return gitlink
    checkouts = re.split(r'(?m)^\s*- uses: actions/checkout@', workflow)[1:]
    matches = [step for step in checkouts if re.search(r'(?m)^\s*path: aura-stage2\s*$', step)]
    if len(matches) == 1 and re.search(r'(?m)^\s*repository: aurora-silicon/aura\s*$', matches[0]):
        refs = re.findall(r'(?m)^\s*ref: (\S+)\s*$', matches[0])
        if len(refs) == 1 and re.fullmatch('[0-9a-f]{40}', refs[0]):
            return refs[0]
    raise ValueError('Expected a pinned aura-stage2 checkout')


def installer_pins():
    """The pins this installer tree ships: the aura submodule and U-Boot ref."""
    aura = subprocess.run(['git', '-C', str(REPO), 'ls-tree', 'HEAD', 'aura'], capture_output=True,
                          text=True, check=True).stdout.split()
    workflow = (REPO / '.github/workflows/uefi-only-build.yaml').read_text()
    uboot = re.search(r'repository:\s*aurora-silicon/u-boot\s*\n(?:.*\n){0,3}?\s*ref:\s*([0-9a-f]{40})', workflow)
    label = re.search(r'Aurora U-Boot (\S+)', workflow)
    gitlink = aura[2] if len(aura) > 2 else None
    return {'aura': gitlink, 'aura_stage2': stage2_pin(workflow, gitlink),
            'u_boot': uboot.group(1) if uboot else None,
            'u_boot_label': label.group(1) if label else None}


def aura_label(version, commit, cache):
    """The name of an aura build of `commit`: the bare release label when the
    commit is that release's tag, otherwise VERSION-g<8 hex>."""
    return aura_labels(version, commit, cache)[0]


def aura_labels(version, commit, cache, *, stage2=False):
    """Every version marker an aura build of `commit` may carry, preferred name
    first. A tagged commit built with AURA_VERSION_TAG says VERSION; the distro
    packages build the release tarball without it and say VERSION-g<8 hex>, so
    both name the pinned build."""
    tags = json.loads(fetch('https://api.github.com/repos/aurora-silicon/aura/tags?per_page=100', cache,
                            github_headers()))
    described = '%s-g%s' % (version, commit[:8])
    names = [tag['name'] for tag in tags if tag['commit']['sha'] == commit]
    labels = [version, described] if 'v' + version in names else [described]
    if stage2:
        # Stage 2 patch releases keep the base VERSION in the source tree.
        # Accept only a numeric patch tag on the exact pinned commit.
        patch = re.compile('v' + re.escape(version) + r'\.[0-9]+')
        for name in names:
            if patch.fullmatch(name):
                # Debian appends the pinned short commit to the upstream package version.
                labels.extend((name[1:], '%s-g%s' % (name[1:], commit[:8])))
    return labels


def stage2_aura_labels(version, commit, cache, base, base_labels):
    """A full checkout, as used by ALARM, also records the distance from the release."""
    labels = aura_labels(version, commit, cache, stage2=True)
    if base != commit and version in base_labels:
        comparison = json.loads(fetch('https://api.github.com/repos/aurora-silicon/aura/compare/%s...%s' %
                                      (base, commit), cache, github_headers()))
        count = comparison.get('ahead_by', 0)
        if comparison['status'] == 'ahead' and comparison['behind_by'] == 0 and count > 0:
            labels.append('%s-%d-g%s' % (version, count, commit[:8]))
    return labels


def is_pinned_aura(marker, labels):
    """Whether a `##aura_ver##LABEL` marker names one of the pinned labels."""
    return any(marker.endswith('##' + label) for label in labels)


def distro_sources(path):
    return distro_sources_from(json.loads((Path(path) / 'sources.json').read_text()))


def published_sources(repo, sha, cache):
    return json.loads(fetch('https://raw.githubusercontent.com/aurora-silicon/%s/%s/sources.json' % (repo, sha),
                            cache).decode())


# ---------------------------------------------------------------- network

TRANSIENT_HTTP = (429, 500, 502, 503, 504)


def urlopen(request, timeout, attempts=4, pause=5):
    """urlopen that retries a server's transient refusal (429 and 5xx) or a
    dropped connection, so a CDN hiccup is not reported as an install fault."""
    for attempt in range(attempts):
        try:
            return urllib.request.urlopen(request, timeout=timeout)
        except urllib.error.HTTPError as error:
            if error.code not in TRANSIENT_HTTP or attempt == attempts - 1:
                raise
        except urllib.error.URLError:
            if attempt == attempts - 1:
                raise
        time.sleep(pause * (attempt + 1))

def fetch(url, cache, headers=None):
    key = hashlib.sha256((url + json.dumps(headers or {}, sort_keys=True)).encode()).hexdigest()
    path = Path(cache) / key
    if path.exists():
        return path.read_bytes()
    request = urllib.request.Request(url, headers=headers or {})
    with urlopen(request, timeout=120) as response:
        data = response.read()
    path.write_bytes(data)
    return data


def public(url):
    """True when the URL downloads without credentials (HEAD, following redirects)."""
    request = urllib.request.Request(url, method='HEAD')
    try:
        with urlopen(request, timeout=60) as response:
            return response.status == 200, int(response.headers.get('Content-Length') or -1)
    except Exception as error:  # report, never guess
        return False, repr(error)


class RemoteZip:
    """Reads members of a ZIP that may be published as several parts, by HTTP range."""

    def __init__(self, parts, cache):
        self.parts, self.cache = parts, cache
        self.size = sum(size for _, size in parts)

    def read(self, offset, count):
        out, base = b'', 0
        for url, size in self.parts:
            if offset + count <= base:
                break
            if offset < base + size:
                a, b = max(offset, base) - base, min(offset + count, base + size) - base
                out += fetch(url, self.cache, {'Range': 'bytes=%d-%d' % (a, b - 1)})
            base += size
        if len(out) != count:
            raise ValueError('short range read')
        return out

    def members(self):
        tail = self.read(max(0, self.size - 65557), min(self.size, 65557))
        end = tail.rfind(b'PK\x05\x06')
        count = struct.unpack('<H', tail[end + 10:end + 12])[0]
        size, offset = struct.unpack('<II', tail[end + 12:end + 20])
        if 0xffffffff in (size, offset) or count == 0xffff:
            locator = tail.rfind(b'PK\x06\x07')
            record = self.read(struct.unpack('<Q', tail[locator + 8:locator + 16])[0], 56)
            count, size, offset = struct.unpack('<QQQ', record[32:56])
        directory = self.read(offset, size)
        position, result = 0, {}
        while directory[position:position + 4] == b'PK\x01\x02':
            method = struct.unpack('<H', directory[position + 10:position + 12])[0]
            crc, csize, usize = struct.unpack('<III', directory[position + 16:position + 28])
            nlen, elen, clen = struct.unpack('<HHH', directory[position + 28:position + 34])
            header = struct.unpack('<I', directory[position + 42:position + 46])[0]
            name = directory[position + 46:position + 46 + nlen].decode()
            extra = directory[position + 46 + nlen:position + 46 + nlen + elen]
            q = 0
            while q < len(extra):
                tag, length = struct.unpack('<HH', extra[q:q + 4])
                if tag == 1:
                    field, k = extra[q + 4:q + 4 + length], 0
                    if usize == 0xffffffff:
                        usize = struct.unpack('<Q', field[k:k + 8])[0]; k += 8
                    if csize == 0xffffffff:
                        csize = struct.unpack('<Q', field[k:k + 8])[0]; k += 8
                    if header == 0xffffffff:
                        header = struct.unpack('<Q', field[k:k + 8])[0]; k += 8
                q += 4 + length
            result[name] = {'method': method, 'crc': crc, 'csize': csize, 'usize': usize, 'header': header}
            position += 46 + nlen + elen + clen
        return result

    def extract(self, member):
        header = self.read(member['header'], 30)
        nlen, elen = struct.unpack('<HH', header[26:30])
        data = self.read(member['header'] + 30 + nlen + elen, member['csize'])
        if member['method'] == 8:
            data = zlib.decompressobj(-15).decompress(data)
        if zlib.crc32(data) != member['crc'] or len(data) != member['usize']:
            raise ValueError('ZIP member CRC mismatch')
        return data


# ---------------------------------------------------------------- catalogs

def shared_model(models, profile):
    """A single archive and metadata file can represent only matching enabled models."""
    enabled = [m for m in models if m['status'] == 'enabled']
    if not enabled:
        raise ValueError('%s: no enabled models' % profile)
    first = enabled[0]
    for model in enabled[1:]:
        for key in ('payloadArtifact', 'payloadDigest', 'metadataArtifact', 'metadataDigest', 'evidenceRevision'):
            if model.get(key) != first.get(key):
                raise ValueError('%s: cannot share %s between %s and %s' % (
                    profile, key, first['deviceIdentifier'], model['deviceIdentifier']))
    return first


def load_catalog(base, profile, cache, trust_root=None):
    """Fetch and authenticate a profile's signed catalog with the app's trust root
    (or, for a simulated catalog set, the root named by --trust-root)."""
    root = Path(trust_root or MACOS / 'Release/trust-root.ed25519.pub').read_bytes()
    if base.startswith('http'):
        catalog = fetch('%s/%s/catalog.json' % (base, profile), cache)
        signature = fetch('%s/%s/catalog.json.sig' % (base, profile), cache)
    else:
        catalog = (Path(base) / profile / 'catalog.json').read_bytes()
        signature = (Path(base) / profile / 'catalog.json.sig').read_bytes()
    with tempfile.TemporaryDirectory() as temporary:
        key, body, sig = (Path(temporary) / n for n in ('key.der', 'catalog.json', 'catalog.sig'))
        key.write_bytes(TRUST_ROOT_DER_PREFIX + root)
        body.write_bytes(catalog)
        sig.write_bytes(signature)
        verified = subprocess.run(['openssl', 'pkeyutl', '-verify', '-pubin', '-keyform', 'DER', '-inkey', str(key),
                                   '-rawin', '-in', str(body), '-sigfile', str(sig)],
                                  capture_output=True).returncode == 0
    return json.loads(catalog), verified


# ---------------------------------------------------------------- machines

def swift_machine(fixture, mode, constraints):
    """The NativeInstallerDryRunMachine document for one fixture and mode."""
    firmware = fixture['firmware']
    recovery = constraints['recovery_long_versions'].get(firmware['system_os'])
    hardware = {'chipID': constraints['chip_ids'][fixture['soc']], 'bootVersion': firmware['system_iboot'],
                'macOSVersion': firmware['system_os'], 'recoveryVersion': recovery}
    disk = fixture['disk'] or synthetic_disk()
    parts = [dict(p) for p in disk['partitions']]
    macos = macos_partition(parts)
    if mode == 'fresh':
        keep = {'Apple_APFS_ISC', 'Apple_APFS_Recovery'}
        parts = [p for p in parts if TYPE_NAMES[p['type']] in keep or p is macos]
    snapshot_parts, containers, facts = [], [], []
    for number, part in enumerate(parts):
        kind = TYPE_NAMES[part['type']]
        snapshot_parts.append({'identifier': 'disk0s%d' % part['index'], 'uuid': part['uuid'].upper(), 'type': kind,
                               'offset': part['offset'], 'size': part['size'], 'name': part.get('fat_label', '')})
        apfs = part.get('apfs')
        if not apfs:
            continue
        volumes = []
        for index, volume in enumerate(apfs['volumes']):
            row = {'uuid': volume['uuid'].upper(), 'name': volume['name'], 'roles': [volume['role']] if volume['role'] else [],
                   'identifier': 'disk%ds%d' % (number + 1, index + 1)}
            if volume['group'] and volume['role'] in ('System', 'Data'):
                row['group'] = volume['group'].upper()
            volumes.append(row)
        containers.append({'uuid': apfs['uuid'].upper(), 'storeUUID': part['uuid'].upper(), 'volumes': volumes})
        systems = []
        for volume in apfs['volumes']:
            if volume['role'] != 'System':
                continue
            stub = volume['files'] < STUB_FILE_LIMIT
            systems.append({'group': volume['group'].upper(), 'label': volume['name'], 'stub': stub,
                            'version': None if stub else firmware['system_os']})
        # diskutil's MinimumSizePreferred is not readable from Linux; the used
        # bytes are its floor, and the inspection's own reserve (used + 38 GB)
        # is larger, so the estimate cannot widen a plan.
        facts.append({'storeUUID': part['uuid'].upper(), 'capacity': apfs['capacity'], 'free': apfs['free'],
                      'preferredMinimum': apfs['capacity'] - apfs['free'], 'systems': systems})
    return {'deviceIdentifier': fixture['device_identifier'], 'hardware': hardware,
            'snapshot': {'disk': 'disk0', 'devicePath': '/dev/disk0', 'diskSize': disk['size'],
                         'macOSStoreUUID': macos['uuid'].upper(), 'macOSContainerUUID': macos['apfs']['uuid'].upper(),
                         'partitions': snapshot_parts, 'containers': containers},
            'containers': facts}


def macos_partition(parts):
    found = [p for p in parts if p.get('apfs') and TYPE_NAMES[p['type']] == 'Apple_APFS' and any(
        v['role'] == 'System' and v['files'] >= STUB_FILE_LIMIT for v in p['apfs']['volumes'])]
    if len(found) != 1:
        raise ValueError('expected exactly one macOS container')
    return found[0]


def synthetic_disk():
    """A placeholder disk for identity-only fixtures: it exercises support,
    firmware and boot-chain admission, never a plan verdict."""
    gib = 1 << 30
    return {'size': 1000 * gib, 'block_size': 4096, 'synthetic': True, 'partitions': [
        {'index': 1, 'type': '69646961-6700-11aa-aa11-00306543ecac', 'uuid': '00000000-0000-4000-8000-0000000000f1',
         'offset': 24576, 'size': 500 * 1024 * 1024, 'apfs': None},
        {'index': 2, 'type': '7c3457ef-0000-11aa-aa11-00306543ecac', 'uuid': '00000000-0000-4000-8000-0000000000f2',
         'offset': 524312576, 'size': 400 * gib, 'apfs': {
             'uuid': '00000000-0000-4000-8000-0000000000f3', 'capacity': 400 * gib, 'free': 300 * gib, 'volumes': [
                 {'name': 'Macintosh HD', 'role': 'System', 'uuid': '00000000-0000-4000-8000-0000000000f4',
                  'group': '00000000-0000-4000-8000-0000000000f5', 'files': 300000, 'alloc_bytes': 0},
                 {'name': 'Data', 'role': 'Data', 'uuid': '00000000-0000-4000-8000-0000000000f6',
                  'group': '00000000-0000-4000-8000-0000000000f5', 'files': 1, 'alloc_bytes': 0},
                 {'name': 'Preboot', 'role': 'Preboot', 'uuid': '00000000-0000-4000-8000-0000000000f7',
                  'group': None, 'files': 1, 'alloc_bytes': 0},
                 {'name': 'Recovery', 'role': 'Recovery', 'uuid': '00000000-0000-4000-8000-0000000000f8',
                  'group': None, 'files': 1, 'alloc_bytes': 0}]}},
    ]}


# ---------------------------------------------------------------- payload

def stage2_contents(data):
    """The aura version marker, device trees and U-Boot carried by a Stage 2 file."""
    marker = data.rfind(b'STACKBOT')
    if marker < 0:
        raise ValueError('missing Stage 2 STACKBOT marker')
    end = marker + 8
    version = set(m.decode() for m in re.findall(rb'##(?:aura|m1n1)_ver##[ -~]*', data[:end]))
    trees, uboot, position = [], None, end
    while 0 < position < len(data):
        if data[position:position + 2] == b'\x1f\x8b':
            stream = zlib.decompressobj(16 + 15)
            try:
                blob = stream.decompress(data[position:])
            except zlib.error as error:
                raise ValueError('invalid Stage 2 gzip member') from error
            if not stream.eof:
                raise ValueError('truncated Stage 2 gzip member')
            used = len(data) - position - len(stream.unused_data)
            if blob[:4] == b'\xd0\x0d\xfe\xed':
                trees.append(fdt_root(blob[:fdt_size(blob, 0)]))
            elif blob[0x38:0x3c] == b'ARM\x64':
                found = re.search(rb'U-Boot (20[0-9.]+[-+A-Za-z0-9._]*)', blob)
                uboot = found.group(1).decode() if found else 'unlabelled'
            position += used
        elif data[position:position + 4] == b'\xd0\x0d\xfe\xed':
            size = fdt_size(data, position)
            trees.append(fdt_root(data[position:position + size]))
            position += size
        elif data[position:position + 1] == b'\0':
            position += 1
        else:
            break
    return {'versions': sorted(version), 'device_trees': trees, 'u_boot': uboot}


def check_uefi_archive(path, supported):
    """Verify the actual ZIP member. Several device trees may serve the same board."""
    with zipfile.ZipFile(path) as archive:
        data = archive.read('esp/m1n1/boot.bin')
    contents = stage2_contents(data)
    if not contents['versions'] or not contents['u_boot']:
        raise ValueError('UEFI archive lacks Aura or U-Boot')
    boards = {tree.get('compatible') for tree in contents['device_trees']}
    missing = set(supported) - boards
    if missing:
        raise ValueError('UEFI archive lacks device trees for ' + ', '.join(sorted(missing)))


def fdt_size(data, offset):
    size = int.from_bytes(data[offset + 4:offset + 8], 'big')
    # The root parser needs at least the first four header fields.
    if size < 16 or size > len(data) - offset:
        raise ValueError('invalid Stage 2 device tree length')
    return size


def fdt_root(blob):
    structure, strings = int.from_bytes(blob[8:12], 'big'), int.from_bytes(blob[12:16], 'big')
    # FDT v17 added size_dt_struct. Older trees end the block before strings.
    end = strings
    version = int.from_bytes(blob[20:24], 'big')
    if version >= 17:
        end = structure + int.from_bytes(blob[36:40], 'big')
    if not structure < end <= strings <= len(blob):
        raise ValueError('invalid device tree structure length')
    strings_end = strings + int.from_bytes(blob[32:36], 'big') if version >= 3 else len(blob)
    if strings_end > len(blob):
        raise ValueError('invalid device tree strings length')
    position, depth, props = structure, 0, {}
    while position + 4 <= end:
        token = int.from_bytes(blob[position:position + 4], 'big')
        position += 4
        if token == 1:
            position = (blob.index(b'\0', position, end) + 4) & ~3
            depth += 1
        elif token == 2:
            depth -= 1
            if depth == 0:
                return props
        elif token == 3:
            if position + 8 > end:
                raise ValueError('truncated device tree property header')
            length, name = struct.unpack('>II', blob[position:position + 8])
            if position + 8 + length > end:
                raise ValueError('invalid device tree property length')
            position += 8
            terminator = blob.find(b'\0', strings + name, strings_end)
            if terminator < 0:
                raise ValueError('invalid device tree property name')
            key = blob[strings + name:terminator].decode()
            if depth == 1 and key in ('compatible', 'model'):
                props[key] = blob[position:position + length].split(b'\0')[0].decode()
            position = (position + length + 3) & ~3
        elif token == 9:
            break
    raise ValueError('unterminated device tree root')


def stage1_version(data):
    return sorted(set(m.decode() for m in re.findall(rb'##(?:aura|m1n1)_ver##[ -~]*', data)))


def esp_archive(remote, members, wanted, path):
    """A local ZIP with every ESP member name; the members the dry run reads hold
    their real CRC-checked bytes and the rest a one-byte placeholder."""
    with zipfile.ZipFile(path, 'w', compression=zipfile.ZIP_STORED) as archive:
        for name in sorted(members):
            if not name.startswith('esp/') and name != 'aurora-volume.icns':
                continue
            if name.endswith('/'):
                continue
            archive.writestr(name, remote.extract(members[name]) if name in wanted else b'\0')


# ---------------------------------------------------------------- cells

def check(name, ok, detail, hardware=None, scope=None):
    """scope 'published' marks checks of today's signed images; 'distro' marks
    floating distro-branch pin and parity checks."""
    return {'check': name, 'ok': ok, 'detail': detail, 'hardware': hardware, 'scope': scope}


def evaluate(machine, mode, distro, dry, context):
    """Every check for one cell. `dry` maps desktop -> dry-run result."""
    desktops = tuple(dry)
    checks = []
    board = machine['device_identifier'].removeprefix('apple,') + 'ap'
    sample = dry[desktops[0]]
    profiles = context['profiles'][distro]

    # 1. machine support: native inspection policy and every signed catalog
    enabled = [d for d in desktops if machine['device_identifier'] in profiles[d]['enabled']]
    unsigned = [d for d in desktops if not profiles[d]['verified']]
    ok = sample['supported'] and len(enabled) == len(desktops) and not unsigned
    reason = []
    if not sample['supported']:
        reason.append('native inspection refuses %s: %s' % (machine['device_identifier'], sample.get('unsupported_reason')))
    if len(enabled) != len(desktops):
        reason.append('signed catalog enables it for %s of %s desktops' % (len(enabled), len(desktops)))
    if unsigned:
        reason.append('catalog signature did not verify for %s' % ', '.join(unsigned))
    checks.append(check('supported', ok, '; '.join(reason) or 'inspection policy and all selected signed catalogs admit it'))
    if not sample['supported']:
        return checks

    # 2. stub firmware selection
    missing = ['%s: no stub firmware: %s' % (d, result.get('firmware_error'))
               for d, result in dry.items() if not result.get('firmware')]
    if missing:
        checks.append(check('stub firmware', False, '; '.join(missing)))
        return checks
    fw = sample['firmware']
    checks.append(check('stub firmware', True, 'selects macOS %s stub (%d B container) from %s' % (
        fw['version'], fw['stub_bytes'], fw['source_url'])))

    # 3. Stage 1: filled by the installer, the pinned aura, and within iBoot's known limits
    problems, notes, published = [], [], []
    for desktop in desktops:
        chain, payload = dry[desktop].get('boot_chain'), profiles[desktop]['payload']
        if not chain:
            problems.append('%s: boot chain refused (%s)' % (desktop, dry[desktop].get('boot_chain_error')))
            continue
        if 'stage1_member' not in chain:
            problems.append('%s: no Stage 1 for %s on the %s stub' % (desktop, board, fw['version']))
            continue
        versions = payload['stage1_versions']
        if not any(is_pinned_aura(v, context['pins']['aura_labels']) for v in versions):
            published.append('%s %s' % (desktop, ', '.join(v.split('##')[-1] for v in versions) or 'unlabelled'))
        notes.append('%s %d B' % (desktop, chain['stage1_bytes']))
    checks.append(check('published stage1', not published, 'payload Stage 1 is not aura %s: %s' % (
        context['pins']['aura_label'], '; '.join(published)) if published else 'payload Stage 1 is aura ' +
        context['pins']['aura_label'], scope='published'))
    limit = context['constraints']['stage1_iboot'].get(board)
    # Without the pinned Stage 1 at hand, the payload's own Stage 1 is the size iBoot sees.
    size = context['pins'].get('stage1_bytes') or max(
        [dry[d]['boot_chain']['stage1_bytes'] for d in desktops if 'stage1_bytes' in (dry[d].get('boot_chain') or {})],
        default=None)
    if limit and fw['version'] in limit['stub_os'] and size and size >= min(limit['rejected_bytes']):
        problems.append('iBoot on %s (%s stub) rejects the pinned %d B aura Stage 1: %s' % (
            board, fw['version'], size, limit['evidence']))
    proven = any(label in context['constraints']['proven_stage1'].get(board, {}).get('aura', [])
                 for label in context['pins']['aura_labels'])
    caution = stage1_caution(machine, dry, context)
    if caution and caution['ok'] and problems:
        problems.append('the installer warns and goes ahead, so this install would not start')
    checks.append(check('stage1', not problems, '; '.join(problems) or 'filled for ' + ', '.join(notes),
                        None if proven else 'boot the pinned Stage 1 on this board through a real 1TR install'))
    if caution:
        checks.append(caution)

    # 4. Stage 2 composition for this board
    pins = context['pins']
    stage2_labels = pins.get('aura_stage2_labels', pins['aura_labels'])
    problems, published, notes2 = [], [], set()
    for desktop in desktops:
        chain, payload = dry[desktop].get('boot_chain'), profiles[desktop]['payload']
        if not chain:
            continue
        selected = [k for k, v in chain['esp_layout'].items() if v == 'm1n1/boot.bin']
        if selected != ['esp/m1n1/boot-%s.bin' % board.removesuffix('ap')]:
            problems.append('%s: Stage 2 for %s is %s, not its board file' % (desktop, board, selected))
            continue
        contents = payload['stage2'].get(board)
        trees = [t.get('compatible') for t in contents['device_trees']]
        # A board file may carry several trees for its own board (aura boots
        # the last one of the highest profile rank); another board's tree is wrong.
        if not trees or set(trees) != {machine['device_identifier']}:
            problems.append('%s: Stage 2 carries device trees %s' % (desktop, trees))
        elif len(trees) > 1:
            notes2.add('%s carries %d %s trees; aura boots the last' % (desktop, len(trees), machine['device_identifier']))
        if not contents['u_boot']:
            problems.append('%s: Stage 2 carries no U-Boot' % desktop)
        if not any(is_pinned_aura(v, stage2_labels) for v in contents['versions']):
            published.append('%s %s with U-Boot %s' % (
                desktop, ', '.join(v.split('##')[-1] for v in contents['versions']), contents['u_boot']))
    checks.append(check('stage2', not problems, '; '.join(problems) or
                        'board Stage 2 carries only %s device trees and U-Boot' % machine['device_identifier'] +
                        ''.join('; ' + n for n in sorted(notes2))))
    checks.append(check('published stage2', not published, 'payload Stage 2 is not aura %s: %s' % (
        stage2_labels[0], '; '.join(published)) if published else 'payload Stage 2 is aura ' +
        stage2_labels[0], scope='published'))
    if sample.get('uses_execute_window'):
        checks.extend(confined_stage2_checks(machine, dry, profiles, stage2_labels))

    # 5. U-Boot and aura pins: the distro branch, and the published image's sources
    stage2 = pins.get('aura_stage2', pins['aura'])
    matched = 'Stage 1 %s, Stage 2 %s and U-Boot %s' % (pins['aura'][:12], stage2[:12], pins['u_boot'][:12])

    def pin_problems(sources):
        if sources is None:
            return ['missing image source revision']
        problems = []
        if sources['u_boot'] != pins['u_boot']:
            problems.append('U-Boot %s, pin %s' % ((sources['u_boot'] or '?')[:12], pins['u_boot'][:12]))
        stage1 = sources.get('aura_stage1', sources['aura'])
        if stage1 != pins['aura']:
            problems.append('Stage 1 %s, pin %s' % ((stage1 or '?')[:12], pins['aura'][:12]))
        if sources['aura'] != stage2:
            problems.append('Stage 2 %s, pin %s' % ((sources['aura'] or '?')[:12], stage2[:12]))
        return problems

    branch = context['branches'][distro]
    if branch is not None:
        problems = pin_problems(branch)
        checks.append(check('branch pins', not problems, '; '.join(problems) or matched, scope='distro'))
    problems = ['%s: %s' % (d, problem) for d in desktops for problem in pin_problems(profiles[d]['sources'])]
    checks.append(check('published image pins', not problems, '; '.join(problems) or matched, scope='published'))
    parity = context['parity']
    lag = parity['lagging'].get(distro)
    checks.append(check('distro parity', not lag, lag or 'kernel, aura and U-Boot match the other distributions',
                        scope='distro'))

    # 6. the distribution image: public, sized and digest-checked
    problems, digests = [], []
    for desktop in desktops:
        payload = profiles[desktop]['payload']
        for url, ok in payload['public'].items():
            if ok is not True:
                problems.append('%s: %s is not publicly downloadable (%s)' % (desktop, url.rsplit('/', 1)[-1], ok))
        result = payload.get('digest')
        if result is None:
            digests.append(desktop)
        elif not result['ok']:
            problems.append('%s: %s' % (desktop, result['detail']))
    detail = '; '.join(problems) or 'all parts public; ' + (
        'all part digests match the signed catalog' if not digests else 'digests not checked in this run for ' + ', '.join(digests))
    checks.append(check('published image', False if problems else (None if digests else True), detail, scope='published'))

    # 7. kernel: built from the pinned source, with this board's device tree
    kernel = context['kernels'][distro]
    checks.append(check('kernel', kernel['has_board'].get(machine['device_identifier'], False) and kernel['ok'],
                        kernel['detail'] % {'board': machine['device_identifier']}))
    ran = context['constraints'].get('proven_kernels', {}).get(board, {}).get(kernel['commit'])
    checks.append(check('kernel on hardware', True, ran or 'this board has not run kernel %s' % kernel['commit'][:12],
                        None if ran else 'boot the pinned kernel on this board'))

    # 8. partition plan for this mode
    if machine['disk'] is None:
        checks.append(check('plan', None, 'no disk capture for this machine (down); run collect-machine-profile.py when it is up',
                            'capture the disk read-only, then re-run'))
    else:
        # Desktop image sizes differ. A valid plan for one cannot cover the others.
        plans = {d: plan_check(machine, mode, result, result['firmware']) for d, result in dry.items()}
        failures = {d: p.get('reason', 'invalid extent') for d, p in plans.items() if not p['ok']}
        plan = check('plan', not failures, '; '.join('%s: %s' % (d, p['detail']) for d, p in plans.items()))
        plan['failed_desktops'] = failures
        checks.append(plan)

    # 9. One True Recovery step
    expected = ['-nca'] if machine['device_identifier'] == 'apple,j700' else ['-nc']
    selection = (MACOS / 'Recovery/Sources/BootSelection.swift').read_text()
    enrollment, how = enrollment_check(selection, sample.get('uses_execute_window', False),
                                       [dry[d].get('boot_chain') or {} for d in desktops])
    # Every new installation pairs Stage 1 in 1TR. Repairing or reinstalling
    # a recognized installation keeps its enrolled Stage 1 and needs no 1TR.
    steps = [c.get('plan', {}).get('required_human_steps') for c in sample.get('candidates', [])
             if c.get('kind') not in ('repair', 'reinstall')]
    fresh_steps = all(s is None or 'enterOneTrueRecovery' in s for s in steps)
    ok = sample['one_true_recovery_boot_policy'] == expected and enrollment and fresh_steps
    checks.append(check('1tr', ok, 'bputil %s -v <group>, %s' % (' '.join(sample['one_true_recovery_boot_policy']), how)
                        if ok else 'boot policy %s (expected %s), expected enrollment %s: %s' % (
                            sample['one_true_recovery_boot_policy'], expected, how, enrollment),
                        'run the paired 1TR step on this machine'))
    return checks


CONFINED_STAGE2 = 'm1n1/boot-ctxr.bin'
STANDARD_STAGE2 = 'm1n1/boot.bin'
CONFINED_MEMBER = re.compile(r'esp/m1n1/boot-ctxr(-[a-z0-9]+)?\.bin')


def enrollment_check(selection, uses_window, chains):
    """What the Recovery enrollment does on this chip. Every Mac enrolls aura's
    Mach-O boot object and nothing enrolls the raw image: execute-window chips the
    padded object with --compress loading the confined Stage 2, the others the
    unpadded object loading the standard one."""
    if '"--raw"' in selection:
        return False, 'no raw Stage 1 enrollment (BootSelection.swift names --raw)'
    if uses_window:
        how = 'kmutil configure-boot --compress of the padded Mach-O Stage 1, which loads ' + CONFINED_STAGE2
        return ('"--compress"' in selection and 'ExecuteWindow.size' in selection and all(
            c.get('stage1_mode') == 'macho' and c.get('stage2_path') == CONFINED_STAGE2 for c in chains)), how
    how = 'kmutil configure-boot of the unpadded Mach-O Stage 1, which loads ' + STANDARD_STAGE2
    return ('case standard = "macho-standard"' in selection
            and all(c == {} or (c.get('stage1_mode') == 'macho-standard' and c.get('stage2_path') == STANDARD_STAGE2)
                    for c in chains)), how


def confined_stage2_checks(machine, dry, profiles, aura_labels):
    """The Stage 2 a padded Stage 1 loads holds this board's trees and U-Boot, at the pin.
    Today's images may not carry one yet, which only a published-scope check reports."""
    desktops = tuple(dry)
    problems, published, checked = [], [], 0
    for desktop in desktops:
        chain = dry[desktop].get('boot_chain')
        if not chain:
            continue
        if chain.get('confined_stage2_missing'):
            published.append('%s has no %s' % (desktop, CONFINED_STAGE2))
            continue
        checked += 1
        members = [k for k, v in chain['esp_layout'].items() if v == CONFINED_STAGE2]
        contents = profiles[desktop]['payload'].get('confined_stage2', {}).get(members[0]) if members else None
        if not contents:
            problems.append('%s: no contents for %s' % (desktop, CONFINED_STAGE2))
            continue
        trees = {t.get('compatible') for t in contents['device_trees']}
        if trees != {machine['device_identifier']}:
            problems.append('%s: %s carries device trees %s' % (desktop, members[0], sorted(map(str, trees))))
        if not contents['u_boot']:
            problems.append('%s: %s carries no U-Boot' % (desktop, members[0]))
        if not any(is_pinned_aura(v, aura_labels) for v in contents['versions']):
            published.append('%s %s is not aura %s' % (desktop, members[0], aura_labels[0]))
    if problems:
        confined = check('confined stage2', False, '; '.join(problems))
    elif not checked:
        # Nothing to read, so nothing proven: the published check reports the gap.
        confined = check('confined stage2', None, '%s not present in any payload, so not checked' % CONFINED_STAGE2)
    else:
        confined = check('confined stage2', True, '%s carries only %s device trees and U-Boot' % (
            CONFINED_STAGE2, machine['device_identifier']))
    return [confined,
            check('published confined stage2', not published, '; '.join(published) or
                  'payload carries %s from aura %s' % (CONFINED_STAGE2, aura_labels[0]), scope='published')]


EXPERIMENTAL_HEADLINE = 'Experimental on this Mac'
EXPERIMENTAL_NOTE = ('Support for this Mac is experimental and may be untested. '
                     'Please report bugs or successes on GitHub Issues.')
EXPERIMENTAL_LINK = 'https://github.com/aurora-silicon/aurora-installer/issues'
EXPERIMENTAL_ACKNOWLEDGEMENT = 'I understand support for this Mac is experimental.'


def stage1_caution(machine, dry, context):
    """The warn-not-block path for an experimental board (scripts/supported-models.json
    stage1_caution): the plan screen must show the one generic experimental note
    with its GitHub Issues link and the checkbox's separate experimental line, and
    the install must still go ahead. No per-Mac text and no recovery steps: the
    note is the same for every experimental Mac. None for any other board, unless
    the dry run warns where the list does not."""
    desktops = tuple(dry)
    listed = context['stage1_caution'].get(machine['device_identifier'])
    shown = {d: dry[d].get('stage1_caution') for d in desktops}
    if not listed:
        extra = [d for d, c in shown.items() if c]
        return check('stage1 caution', False, 'warns on a board stage1_caution does not list (%s)' % ', '.join(
            extra)) if extra else None
    problems = []
    for desktop, caution in shown.items():
        if not caution:
            problems.append('%s: no experimental note on the plan' % desktop)
            continue
        if (caution.get('headline'), caution.get('reason'), caution.get('link')) != (
                EXPERIMENTAL_HEADLINE, EXPERIMENTAL_NOTE, EXPERIMENTAL_LINK):
            problems.append('%s: not the generic experimental note' % desktop)
        if 'recovery' in caution:
            problems.append('%s: the note carries recovery steps' % desktop)
        if caution.get('acknowledgement_experimental') != EXPERIMENTAL_ACKNOWLEDGEMENT:
            problems.append('%s: the checkbox lacks its separate experimental line' % desktop)
        if any(EXPERIMENTAL_ACKNOWLEDGEMENT in caution.get(k, '') or 'may not start' in caution.get(k, '')
               for k in ('acknowledgement', 'acknowledgement_resize')):
            problems.append('%s: the experimental line is joined onto the acknowledgement' % desktop)
        # Warn, never block: supported, qualified for Stage 1, and planned.
        chain = dry[desktop].get('boot_chain') or {}
        if not dry[desktop]['supported'] or 'stage1_member' not in chain:
            problems.append('%s: the install is blocked (%s)' % (desktop, dry[desktop].get(
                'unsupported_reason') or dry[desktop].get('boot_chain_error') or 'no Stage 1'))
        if machine['disk'] is not None and not any('plan' in c for c in dry[desktop].get('candidates', [])):
            problems.append('%s: no plan to go ahead with' % desktop)
    first = shown[desktops[0]] or {}
    return check('stage1 caution', not problems, '; '.join(problems) or 'notes, then goes ahead: "%s" %s %s' % (
        first['headline'], first['reason'], first['link']))


def plan_check(machine, mode, result, firmware):
    parts = machine['disk']['partitions']
    macos = macos_partition(parts)
    kinds = ('free', 'resize')
    candidates = [c for c in result['candidates'] if c['kind'] in kinds]
    planned = [c for c in candidates if 'plan' in c]
    if not candidates:
        return dict(check('plan', False, 'no free or resize candidates'), reason='no candidates')
    for candidate in candidates:
        if 'plan' not in candidate and candidate.get('insufficient_space') is not True:
            detail = '%s %s: %s' % (candidate['kind'], candidate['source'], candidate.get('plan_error', 'missing plan'))
            return dict(check('plan', False, detail), reason='planner error')
    if not planned:
        refused = '; '.join('%s %s: %s' % (c['kind'], c['source'], c.get('plan_error')) for c in candidates)
        a = macos['apfs']
        floor = min((c['minimum_install_bytes'] for c in candidates), default=0)
        short = (a['capacity'] - a['free']) + 38_000_000_000 + floor - a['capacity']
        refusal = check('plan', False, 'no space for a new install: ' + refused +
                        container_summary(macos) + ('; free about %.1f GB more in macOS to fit the smallest install' % (
                            short / 1e9) if short > 0 else ''))
        refusal['reason'] = 'no plan'
        return refusal
    # Every offered plan must preserve the fixture partitions, including
    # alternatives that lose the recommendation tie-break.
    kept = [p for p in parts if mode == 'side-by-side' or TYPE_NAMES[p['type']] in (
        'Apple_APFS_ISC', 'Apple_APFS_Recovery') or p is macos]
    for candidate in planned:
        plan = candidate['plan']
        start = plan['offset_bytes']
        end = start + plan['length_bytes']
        source = candidate['source']
        if not 0 <= start < end <= machine['disk']['size']:
            return check('plan', False, '%s: invalid extent for this disk' % source)
        if candidate['kind'] == 'resize':
            minimum = macos['offset'] + candidate['minimum_container_bytes']
            if start < minimum or end != macos['offset'] + macos['size']:
                return check('plan', False, '%s: resize must use the removable end of macOS' % source)
        for part in kept:
            if part is macos and candidate['kind'] == 'resize':
                continue
            if start < part['offset'] + part['size'] and part['offset'] < end:
                return check('plan', False, '%s: plan overlaps kept partition %d' % (source, part['index']))

    best = max(planned, key=lambda c: (c['kind'] == 'free', c['plan']['length_bytes']))
    plan = best['plan']
    start = plan['offset_bytes']
    sizes = ', '.join('%s %.1f GB' % (p['name'], p['bytes'] / 1e9) for p in plan.get('os_partitions', []))
    room = best['length_bytes'] - (best['minimum_container_bytes'] if best['kind'] == 'resize' else 0)
    return check('plan', True, '%s %s: recommended %.1f GB of %.1f GB available, at %.1f GB (stub %.1f GB, %s); '
                 'macOS untouched%s' % (
        best['kind'], best['source'], plan['length_bytes'] / 1e9, room / 1e9, start / 1e9,
        firmware['stub_bytes'] / 1e9, sizes,
        ' except shrinking its free space' if best['kind'] == 'resize' else ''))


def container_summary(macos):
    a = macos['apfs']
    used = a['capacity'] - a['free']
    return ' (macOS container %.1f GB, %.1f GB used; a resize keeps used + 38 GB)' % (a['capacity'] / 1e9, used / 1e9)


def at_pin_checks(checks, strict_distro):
    ignored = {'published'} if strict_distro else {'published', 'distro'}
    return [c for c in checks if c.get('scope') not in ignored]


def verdict(checks, at_pin=False, strict_distro=False):
    if at_pin:
        checks = at_pin_checks(checks, strict_distro)
    if any(c['ok'] is False for c in checks):
        return 'FAIL'
    if any(c['ok'] is None for c in checks) or any(c['hardware'] for c in checks):
        return 'UNTESTED-ON-HW'
    return 'PASS'


# ---------------------------------------------------------------- driver

def run_dry(binary, machine, metadata, digest, archive):
    with tempfile.TemporaryDirectory() as temporary:
        m, md = Path(temporary) / 'machine.json', Path(temporary) / 'metadata.json'
        m.write_text(json.dumps(machine))
        md.write_bytes(metadata)
        arguments = [binary, '--machine', str(m), '--metadata', str(md), '--payload-digest', digest]
        if archive:
            arguments += ['--esp-archive', str(archive)]
        out = subprocess.run(arguments, capture_output=True, text=True)
        if out.returncode:
            raise RuntimeError('InstallerDryRun failed: ' + out.stderr.strip())
        return json.loads(out.stdout)


def kernel_facts(distro, sources, cache):
    repository = (sources['kernel_repository'] or '').removeprefix('https://github.com/')
    commit = sources['kernel']
    listing = json.loads(fetch('https://api.github.com/repos/%s/contents/arch/arm64/boot/dts/apple?ref=%s' % (
        repository, commit), cache, github_headers()))
    names = {item['name'] for item in listing}
    boards = {}
    for name in names:
        found = re.fullmatch(r't[0-9]+-([jk][0-9]+[a-z]*)\.dts', name)
        if found:
            boards['apple,' + found.group(1)] = True
    return {'commit': commit, 'has_board': boards, 'ok': True,
            'detail': 'kernel %s (%s) has the %%(board)s device tree' % (commit[:12], repository)}


def distro_parity(sources, cache):
    """Which distributions pin an older kernel, aura or U-Boot than another."""
    lagging = {}
    for key, label in (('kernel', 'kernel'), ('aura', 'aura'), ('u_boot', 'U-Boot')):
        commits = {d: s[key] for d, s in sources.items() if s and s[key]}
        repo = {'kernel': 'linux', 'aura': 'aura', 'u_boot': 'u-boot'}[key]
        for d, commit in commits.items():
            for other, theirs in commits.items():
                if theirs == commit:
                    continue
                compare = json.loads(fetch('https://api.github.com/repos/aurora-silicon/%s/compare/%s...%s' % (
                    repo, commit, theirs), cache, github_headers()))
                if compare.get('ahead_by', 0) > 0:
                    lagging.setdefault(d, [])
                    lagging[d].append('%s %s is %d commits behind %s %s' % (
                        label, commit[:12], compare['ahead_by'], other, theirs[:12]))
    return {'lagging': {d: '; '.join(v) for d, v in lagging.items()}}


def stage1_caution_list():
    """Boards the installer warns about instead of blocking, from scripts/supported-models.json."""
    manifest = json.loads((MACOS / 'scripts/supported-models.json').read_text())
    return manifest.get('stage1_caution', {})


TIP_BRANCHES = (('aura', 'aura', 'main'), ('U-Boot', 'u-boot', 'main'), ('kernel', 'linux', 'aurora-wip'))


def tip_lag(branches, pins):
    """How far each pin sits behind the branch it ships from. Read live (branch
    heads move), and reported beside the matrix rather than failing a cell."""
    pinned = {'aura': pins['aura_stage2'], 'U-Boot': pins['u_boot'],
              'kernel': next((b['kernel'] for b in branches.values() if b and b.get('kernel')), None)}
    rows = []
    for label, repo, branch in TIP_BRANCHES:
        row = {'component': label, 'branch': '%s %s' % (repo, branch), 'pin': pinned[label]}
        try:
            head = json.loads(urlopen(urllib.request.Request(
                'https://api.github.com/repos/aurora-silicon/%s/branches/%s' % (repo, branch),
                headers=github_headers()), 60).read())['commit']['sha']
            row['head'] = head
            if pinned[label] == head:
                row['behind'] = 0
            elif pinned[label]:
                compare = json.loads(urlopen(urllib.request.Request(
                    'https://api.github.com/repos/aurora-silicon/%s/compare/%s...%s?per_page=1' % (
                        repo, pinned[label], head), headers=github_headers()), 120).read())
                row['behind'] = compare['ahead_by'] if compare.get('status') in ('ahead', 'identical') else None
                row['ahead'] = compare['behind_by'] if compare.get('status') == 'behind' else None
                row['diverged'] = compare.get('status') == 'diverged'
        except (urllib.error.URLError, KeyError, ValueError) as error:
            row['error'] = str(error)
        rows.append(row)
    return rows


def github_headers():
    token = os.environ.get('GITHUB_TOKEN')
    return {'Authorization': 'Bearer ' + token} if token else {}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--dry-run', required=True, help='InstallerDryRun executable')
    parser.add_argument('--distro', action='append', default=[], help='NAME=CHECKOUT of a distro branch under test')
    parser.add_argument('--catalogs', default=DEFAULT_CATALOGS)
    parser.add_argument('--trust-root', help='raw Ed25519 public key for --catalogs made by simulate-catalogs.py; '
                        'the default is the app trust root')
    parser.add_argument('--digests', help='directory of payload digest results (*.result); with --verify-digests, '
                        'where to write them')
    parser.add_argument('--verify-digests', action='store_true',
                        help='download every payload part and check its SHA-256 against the signed catalog')
    parser.add_argument('--expect', help='expected at-pin verdicts; exit 1 only when a cell does worse')
    parser.add_argument('--strict-distro-pins', action='store_true',
                        help='count distro branch pins and distro parity in at-pin verdicts')
    parser.add_argument('--stage1', help='the pinned aura raw Stage 1, to apply known iBoot size limits')
    parser.add_argument('--machines', default=str(HERE / 'fixtures/machines'))
    parser.add_argument('--cache', default=os.path.join(tempfile.gettempdir(), 'installer-conformance-cache'))
    parser.add_argument('--markdown')
    parser.add_argument('--json')
    parser.add_argument('--distributions', nargs='+', choices=tuple(ALL_DISTROS), default=tuple(DISTROS))
    args = parser.parse_args()
    distros = {name: ALL_DISTROS[name] for name in args.distributions}
    Path(args.cache).mkdir(parents=True, exist_ok=True)
    constraints = json.loads((HERE / 'fixtures/constraints.json').read_text())
    pins = installer_pins()
    def version(commit):
        return fetch('https://raw.githubusercontent.com/aurora-silicon/aura/%s/VERSION' % commit,
                     args.cache).decode().strip()

    pins['aura_labels'] = aura_labels(version(pins['aura']), pins['aura'], args.cache)
    pins['aura_label'] = pins['aura_labels'][0]
    pins['aura_stage2_labels'] = stage2_aura_labels(
        version(pins['aura_stage2']), pins['aura_stage2'], args.cache, pins['aura'], pins['aura_labels'])
    if args.stage1:
        pins['stage1_bytes'] = Path(args.stage1).stat().st_size
    else:
        pins['stage1_bytes'] = constraints.get('pinned_stage1_bytes', {}).get(pins['aura'], {}).get('bytes')
    branches = {name: None for name in distros}
    for item in args.distro:
        name, path = item.split('=', 1)
        branches[name] = distro_sources(path)
    machines = [json.loads(p.read_text()) for p in sorted(Path(args.machines).glob('*.json'))]
    boards = {m['device_identifier'].removeprefix('apple,') for m in machines}

    profiles, built, kernels, dry = {}, {}, {}, {}
    for distro, repo in distros.items():
        profiles[distro] = {}
        for desktop in DESKTOPS_BY_DISTRO[distro]:
            profile = '%s-%s' % (distro, desktop)
            catalog, verified = load_catalog(args.catalogs, profile, args.cache, args.trust_root)
            enabled = {m['deviceIdentifier'] for m in catalog['models'] if m['status'] == 'enabled'}
            model = shared_model(catalog['models'], profile)
            artifact = model['payloadArtifact']
            artifacts = payload_parts(model)
            parts = [(p['sourceURL'], p['sizeBytes']) for p in artifacts]
            remote = RemoteZip(parts, args.cache)
            members = remote.members()
            metadata = fetch(model['metadataArtifact']['sourceURL'], args.cache)
            if 'sha256:' + hashlib.sha256(metadata).hexdigest() != model['metadataDigest']:
                raise SystemExit('metadata digest mismatch: ' + profile)
            # M4 and later Macs enroll the Mach-O Stage 1, which the dry run fills from
            # stage1.bin, so it needs that object's real bytes too, and what it loads.
            wanted = {'esp/aurora/stage1.bin', 'esp/aurora/stage1.macho', 'aurora-volume.icns'} | {
                'esp/m1n1/boot-%s.bin' % b for b in boards} | {
                name for name in members if CONFINED_MEMBER.fullmatch(name)}
            archive = Path(args.cache) / (profile + '-' + model['payloadDigest'][7:19] + '-esp-v3.zip')
            if not archive.exists():
                esp_archive(remote, members, wanted, archive)
            with zipfile.ZipFile(archive) as z:
                stage1 = z.read('esp/aurora/stage1.bin')
                stage2 = {b + 'ap': stage2_contents(z.read('esp/m1n1/boot-%s.bin' % b)) for b in boards
                          if 'esp/m1n1/boot-%s.bin' % b in z.namelist()}
                confined = {name: stage2_contents(z.read(name)) for name in z.namelist()
                            if CONFINED_MEMBER.fullmatch(name)}
            public_state = {url: (lambda r: True if r[0] and r[1] in (size, -1) else r)(public(url)) for url, size in parts}
            if args.verify_digests:
                verify_parts(profile, artifacts, args.digests)
            digest = digest_summary(artifacts, args.digests) if args.digests else None
            source = model.get('evidenceRevision', '')
            run = re.search(r'(\d+)$', source)
            image = json.loads(fetch('https://api.github.com/repos/aurora-silicon/%s/actions/runs/%s' % (repo, run.group(1)),
                                     args.cache, github_headers())) if run else {}
            sha = image.get('head_sha')
            sources = distro_sources_from(published_sources(repo, sha, args.cache)) if sha else None
            profiles[distro][desktop] = {
                'enabled': enabled, 'verified': verified, 'metadata': metadata, 'digest_id': model['payloadDigest'],
                'archive': archive, 'payload': {'stage1_versions': stage1_version(stage1), 'stage2': stage2,
                                                'confined_stage2': confined, 'public': public_state,
                                                'digest': digest},
                'image_source': sha, 'sources': sources, 'payload_name': artifact['fileName'],
            }
        # The distro-wide fallback is valid only when the desktops agree.
        values = [p['sources'] for p in profiles[distro].values()]
        built[distro] = values[0] if all(v == values[0] for v in values) else None
        if not branches[distro] and not built[distro]:
            raise SystemExit('%s: no common image sources for kernel and parity checks; supply --distro' % distro)
        kernels[distro] = kernel_facts(distro, branches[distro] or built[distro], args.cache)

    parity = distro_parity({d: branches[d] or built[d] for d in distros}, args.cache)
    context = {'parity': parity, 'pins': pins, 'constraints': constraints, 'profiles': profiles, 'branches': branches,
               'kernels': kernels, 'stage1_caution': stage1_caution_list()}
    cells = []
    for machine in machines:
        for mode in MODES:
            swift = swift_machine(machine, mode, constraints)
            for distro in distros:
                results = {d: run_dry(args.dry_run, swift, profiles[distro][d]['metadata'],
                                      profiles[distro][d]['digest_id'], profiles[distro][d]['archive'])
                           for d in DESKTOPS_BY_DISTRO[distro]}
                checks = evaluate(machine, mode, distro, results, context)
                cells.append({'machine': machine['name'], 'device': machine['device_identifier'], 'mode': mode,
                              'distro': distro, 'verdict': verdict(checks),
                              'at_pin': verdict(checks, True, strict_distro=args.strict_distro_pins),
                              'checks': checks})
    report = {'pins': pins, 'branches': branches, 'built': built, 'tips': tip_lag(branches, pins),
              'images': {d: {k: {'payload': v['payload_name'], 'source': v['image_source']} for k, v in p.items()}
                         for d, p in profiles.items()},
              'cells': cells}
    if args.json:
        Path(args.json).write_text(json.dumps(report, indent=1, sort_keys=True, default=str))
    text = markdown(report)
    if args.markdown:
        Path(args.markdown).write_text(text)
    print(text)
    if not args.expect:
        return 1 if any(c['verdict'] == 'FAIL' for c in cells) else 0
    return compare_expected(cells, json.loads(Path(args.expect).read_text()), strict_distro=args.strict_distro_pins)


RANK = {'PASS': 0, 'UNTESTED-ON-HW': 1, 'FAIL': 2}


def compare_expected(cells, expected, strict_distro=False):
    """Fail only on regressions against the recorded at-pin verdicts."""
    worse = []
    for cell in cells:
        key = '%s/%s/%s' % (cell['machine'], cell['mode'], cell['distro'])
        baseline = expected['cells'].get(key, {})
        want = baseline.get('verdict', 'PASS')
        if RANK[cell['at_pin']] > RANK[want]:
            worse.append('%s: %s, expected %s' % (key, cell['at_pin'], want))
        elif cell['at_pin'] == want == 'FAIL' and 'failing' in baseline:
            # A known plan failure must not hide a new failure in another check.
            failures = {c['check'] for c in at_pin_checks(cell['checks'], strict_distro) if c['ok'] is False}
            unexpected = failures.difference(baseline['failing'])
            if unexpected:
                worse.append('%s: new failing checks: %s' % (key, ', '.join(sorted(unexpected))))
            if 'plan' in failures and 'no_plan' in baseline:
                plan = next(c for c in cell['checks'] if c['check'] == 'plan')
                desktops = plan.get('failed_desktops')
                if not desktops:
                    worse.append('%s: missing desktop plan failures' % key)
                for desktop, reason in (desktops or {}).items():
                    if reason != 'no plan' or desktop not in baseline['no_plan']:
                        worse.append('%s: %s: %s' % (key, desktop, reason))
        elif RANK[cell['at_pin']] < RANK[want]:
            print('improved: %s: %s, was %s; update fixtures/expected.json' % (key, cell['at_pin'], want))
    for line in worse:
        print('REGRESSION ' + line, file=sys.stderr)
    return 1 if worse else 0


def payload_parts(model):
    """The files a payload is published as, each with the digest the catalog
    gives it. An unsplit payload is one file whose digest is payloadDigest."""
    artifact = model['payloadArtifact']
    # Match SignedSupportCatalog and PinnedInstallerArtifact before any range
    # requests or digest cache lookups. The ZIP reader only sees the part sum.
    parts = artifact.get('parts')
    if parts is not None and (not isinstance(parts, list) or not 2 <= len(parts) <= 16):
        raise ValueError('invalid payload part count')
    names = set()
    for item in [artifact] + (parts or []):
        name, size = item['fileName'], item['sizeBytes']
        if (not isinstance(name, str) or name in ('', '.', '..') or len(name.encode()) > 255
                or any(c in name for c in ('/', '\\', '\x00'))):
            raise ValueError('invalid payload file name')
        key = unicodedata.normalize('NFC', name)
        if key in names:
            raise ValueError('duplicate payload file name: ' + name)
        names.add(key)
        if type(size) is not int or not 0 < size < 2**64:
            raise ValueError('invalid payload size: ' + name)
    if parts is None:
        return [{'sourceURL': artifact['sourceURL'], 'fileName': artifact['fileName'],
                 'sizeBytes': artifact['sizeBytes'], 'sha256': model['payloadDigest']}]
    if sum(p['sizeBytes'] for p in parts) != artifact['sizeBytes']:
        raise ValueError('payload part sizes do not match the archive size')
    return parts


def digest_path(part, directory):
    # A catalog file name can already occupy the entire 255-byte component.
    # Keep short legacy names and isolate hashed keys from literal names.
    name = part['fileName']
    result = name + '.result'
    if len(result.encode()) <= 255:
        return Path(directory) / result
    return Path(directory) / 'by-name' / (hashlib.sha256(name.encode()).hexdigest() + '.result')


def cached_digest(part, directory):
    """Return a measured match, mismatch, or None for missing or stale evidence."""
    path = digest_path(part, directory)
    try:
        result = json.loads(path.read_text())
    except (FileNotFoundError, ValueError):
        return None
    if not isinstance(result, dict) or (
            result.get('file') != part['fileName'] or result.get('sourceURL') != part['sourceURL']
            or result.get('expected') != part['sha256'] or result.get('expected_bytes') != part['sizeBytes']):
        return None
    return result.get('sha256') == part['sha256'] and result.get('bytes') == part['sizeBytes']


def digest_summary(parts, directory):
    results = [(p['fileName'], cached_digest(p, directory)) for p in parts]
    bad = [name for name, ok in results if ok is False]
    if bad:
        return {'ok': False, 'detail': 'digest mismatch: ' + ', '.join(bad)}
    if not results or any(ok is None for _, ok in results):
        return None
    return {'ok': True, 'detail': 'all part digests match'}


def verify_parts(profile, parts, directory):
    """Stream each payload part once and record whether it matches the catalog."""
    for part in parts:
        out = digest_path(part, directory)
        out.parent.mkdir(parents=True, exist_ok=True)
        if cached_digest(part, directory):
            continue
        digest, count = hashlib.sha256(), 0
        with urlopen(part['sourceURL'], timeout=300) as response:
            while True:
                block = response.read(1 << 20)
                if not block:
                    break
                digest.update(block)
                count += len(block)
        got = 'sha256:' + digest.hexdigest()
        out.write_text(json.dumps({'profile': profile, 'file': part['fileName'], 'bytes': count, 'sha256': got,
                                   'sourceURL': part['sourceURL'],
                                   'expected': part['sha256'], 'expected_bytes': part['sizeBytes'],
                                   'ok': got == part['sha256'] and count == part['sizeBytes']}))


def distro_sources_from(data):
    uboot = data.get('uboot-aurora') or data.get('uboot-asahi') or {}
    aura = data.get('aura', {})
    stage1 = aura.get('extra_sources', {}).get('aura-stage1', aura)
    return {'aura': aura.get('commit'), 'aura_stage1': stage1.get('commit'), 'aura_version': aura.get('version'),
            'u_boot': uboot.get('commit'), 'kernel': data.get('kernel-aurora', {}).get('commit'),
            'kernel_repository': data.get('kernel-aurora', {}).get('repository')}


def markdown(report):
    titles = {'fedora': 'Fedora', 'arch': 'Arch', 'nixos': 'NixOS', 'omarchy': 'Omarchy', 'debian': 'Debian', 'ubuntu': 'Ubuntu'}
    columns = ['Machine', 'Mode'] + [titles[d] + ' (today / at pin)' for d in report['built']]
    lines = ['Today: the installer with the signed catalogs it downloads now and live distro branches. At the pin:',
             'the installer against its own pins (checks of today\'s images left out, and floating distro-branch',
             'pins/parity left out unless --strict-distro-pins is set).', '',
             '| ' + ' | '.join(columns) + ' |', '| ' + ' | '.join(['---'] * len(columns)) + ' |']
    index = {(c['machine'], c['mode'], c['distro']): c for c in report['cells']}
    for machine in dict.fromkeys(c['machine'] for c in report['cells']):
        for mode in MODES:
            row = [machine, mode] + ['%s / %s' % (index[(machine, mode, d)]['verdict'], index[(machine, mode, d)]['at_pin'])
                                     for d in report['built']]
            lines.append('| ' + ' | '.join(row) + ' |')
    lines.append('')
    if report.get('tips'):
        lines += ['Pins against the branches they ship from (live; reported, not a cell failure):', '',
                  '| Component | Branch | Pin | Head | Behind |', '| --- | --- | --- | --- | --- |']
        for row in report['tips']:
            behind = row.get('error') and 'unknown (%s)' % row['error'] or (
                'diverged' if row.get('diverged') else
                'ahead by %s (not merged yet)' % row['ahead'] if row.get('ahead') else '%s commits' % row.get('behind'))
            lines.append('| %s | %s | %s | %s | %s |' % (row['component'], row['branch'], (row['pin'] or '?')[:12],
                                                      (row.get('head') or '?')[:12], behind))
        lines.append('')
    for cell in report['cells']:
        lines.append('### %s, %s, %s: %s today, %s at the pin' % (
            cell['machine'], cell['mode'], cell['distro'], cell['verdict'], cell['at_pin']))
        for c in cell['checks']:
            mark = {True: 'ok', False: 'FAIL', None: 'untested'}[c['ok']]
            lines.append('- %s %s: %s%s' % (mark, c['check'], c['detail'],
                                           ' (hardware: %s)' % c['hardware'] if c['hardware'] else ''))
        lines.append('')
    return '\n'.join(lines) + '\n'


if __name__ == '__main__':
    sys.exit(main())
