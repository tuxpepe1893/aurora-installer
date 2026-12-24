#!/usr/bin/env python3
"""Package a finalized distro filesystem bundle or preview a UEFI-only payload.

One payload serves every supported Mac. It carries no per-Mac firmware,
calibration or radio policy: the native installer collects and derives those
on the Mac being installed.
"""
import argparse
import datetime
import hashlib
import gzip
import io
import json
from pathlib import Path
import plistlib
import re
import struct
import sys
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))
import recovery_payload as aurora_recovery

# As the Asahi Linux installer does, a startup volume shows the logo of the
# distribution it holds in Startup Options (Ryan, 2026-12-20). A distribution
# without its own icon, and the UEFI-only payload, show the Aurora mark.
# provenance.json records each icon; scripts/render-distribution-volume-icons.py
# renders them from the brand manifest's sources.
ICONS = ROOT / 'Packaging/DistributionIcons'
AURORA_ICON = ICONS / 'aurora.icns'
DISTRIBUTION_ICONS = {
    distribution: ICONS / (distribution + '.icns')
    for distribution in ('fedora', 'arch', 'nixos', 'omarchy', 'debian', 'ubuntu')
}


def distribution_icon_path(distribution):
    return DISTRIBUTION_ICONS.get(distribution, AURORA_ICON)


# The M4 and later Macs the payload must carry a board Stage 2 for, besides the Neo.
OLED_STAGE2_REQUIRED = ('k114c', 'k114s', 'k116c', 'k116s')
T6050_STAGE2_REQUIRED = (
    'j714c', 'j714s', 'j716c', 'j716s', 'j775c', 'j775d', 'j873s',
) + OLED_STAGE2_REQUIRED
BOARD_STAGE2_REQUIRED = ('j604', 'j623', 'j624', 'j713', 'j715', 'j773g', 'j614s', 'j614c',
                         'j616s', 'j616c', 'j773s', 'j575c', 'j813', 'j873g', 'j704', 'j815',
                         'j804', 'j833ct') + T6050_STAGE2_REQUIRED


def qualified_machines(identifiers):
    """The macOS versions of the stub firmware each Mac may start the common Stage 1 from.

    The manifest uses apple,jXXX identifiers; Stage 1 qualification uses jXXXap classes.
    The admitted T6050 policy selects macOS 27.2. The serialized field name
    qualified_machines is the existing boot-chain contract; admission here
    does not claim physical qualification of an experimental board.
    """
    return {
        identifier.removeprefix('apple,') + 'ap':
            ['27.2'] if identifier.removeprefix('apple,') in T6050_STAGE2_REQUIRED
            else ['13.5', '14.8.3', '26.6', '26.6.2', '27.0', '27.2']
        for identifier in identifiers
    }


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def regular(path):
    if not path.is_file() or path.is_symlink():
        raise ValueError('expected regular input: ' + str(path))
    return path


MAX_CONFINED_STAGE2_BYTES = 16 << 20
CONFINED_STAGE2 = re.compile(r'boot-ctxr(?:-([jk][0-9]+[a-z]*))?\.bin')
FDT_MAGIC = b'\xd0\x0d\xfe\xed'


EXECUTE_WINDOW = ROOT / 'scripts/stage1-execute-window.json'


def execute_window_ranges(path=EXECUTE_WINDOW):
    """The chip-ID ranges whose CPUs confine kernel code to an execute window,
    from the one data file the installer's Swift and aurora-secboot also follow."""
    document = json.loads(path.read_text())
    if document.get('schema_version') != 1:
        raise SystemExit(f'{path}: unsupported schema')
    ranges = tuple((int(entry['first'], 16), int(entry['last'], 16))
                   for entry in document['chip_id_ranges'])
    if not ranges or any(first > last for first, last in ranges):
        raise SystemExit(f'{path}: invalid chip_id_ranges')
    return ranges


EXECUTE_WINDOW_RANGES = execute_window_ranges()


def uses_macho(chip):
    """The native installer's AuraStage1Format.usesExecuteWindow: the chip's CPUs
    run kernel code only inside an execute window, so Stage 1 is the padded
    Mach-O and the board needs a confined Stage 2. A board whose tree names no
    Apple silicon Mac chip (an A7 iPhone's s5l8960x) is not."""
    return chip is not None and any(first <= chip <= last for first, last in EXECUTE_WINDOW_RANGES)


def fdt_root_compatible(blob):
    """The root node's compatible strings of the device tree at the start of blob."""
    if len(blob) < 40:
        raise ValueError('short device tree')
    magic, total, structure, strings = struct.unpack_from('>4I', blob)
    strings_size, structure_size = struct.unpack_from('>2I', blob, 32)
    if (magic != 0xD00DFEED or total > len(blob) or structure + structure_size > total
            or strings + strings_size > total):
        raise ValueError('invalid device tree header')
    end = structure + structure_size
    if struct.unpack_from('>I', blob, structure)[0] != 1:
        raise ValueError('device tree has no root node')
    name_end = blob.find(b'\0', structure + 4, end)
    if name_end < 0 or name_end != structure + 4:
        raise ValueError('invalid device tree root name')
    cursor = (name_end + 4) & ~3
    while cursor + 4 <= end:
        token = struct.unpack_from('>I', blob, cursor)[0]
        cursor += 4
        if token == 4:
            continue
        if token != 3 or cursor + 8 > end:
            break
        size, name = struct.unpack_from('>II', blob, cursor)
        cursor += 8
        key = blob[strings + name:blob.find(b'\0', strings + name)]
        value = blob[cursor:cursor + size]
        cursor = (cursor + size + 3) & ~3
        if key == b'compatible':
            return [item.decode('ascii', 'replace') for item in value.split(b'\0') if item]
    raise ValueError('device tree root has no compatible')


def board_chip(path, board):
    """The chip that a board Stage 2's own device tree names as apple,tNNNN, or
    None for a tree that names none (an A7 board names apple,s5l8960x)."""
    data = regular(path).read_bytes()
    cursor = data.find(FDT_MAGIC)
    while cursor >= 0:
        try:
            compatible = fdt_root_compatible(data[cursor:])
        except (ValueError, struct.error):
            compatible = []
        if compatible and compatible[0] == 'apple,' + board:
            for entry in compatible:
                found = re.fullmatch(r'apple,t([0-9a-f]{4})', entry)
                if found:
                    return int(found[1], 16)
            return None
        cursor = data.find(FDT_MAGIC, cursor + 1)
    raise ValueError(path.name + ' has no device tree for ' + board)


def oled_stage2_images(combined, manifest):
    """Derive missing OLED board images from the authenticated common image.

    Earlier image builders kept K-board DTBs in boot.bin but their j-only
    splitters omitted board files. Match every existing board digest before
    using the same Aura prefix and compressed next stage for the missing ones.
    """
    records = manifest['boards']
    missing = [board for board in OLED_STAGE2_REQUIRED if board + 'ap' not in records]
    if not missing:
        return {}
    if len(combined) > 64 << 20 or hashlib.sha256(combined).hexdigest() != manifest['sourceSha256']:
        raise ValueError('OLED Stage 2 common image identity mismatch')
    # Splitting changes the payload bytes. An owner-signed image needs a
    # separately composed and signed member for each missing board.
    if b'AURORA-S2-ENF01\0' in combined or combined.endswith(b'AURSIGT1'):
        raise ValueError('signed or enforcing Stage 2 needs prebuilt OLED board images')
    candidates = []
    start = combined.find(FDT_MAGIC)
    while start >= 0:
        prefix = combined[:start]
        if manifest.get('auraSha256') and hashlib.sha256(prefix).hexdigest() != manifest['auraSha256']:
            start = combined.find(FDT_MAGIC, start + 1)
            continue
        cursor, trees, count = start, {}, 0
        try:
            while combined[cursor:cursor + 4] == FDT_MAGIC:
                if cursor + 8 > len(combined):
                    raise ValueError('truncated OLED device tree')
                size = struct.unpack_from('>I', combined, cursor + 4)[0]
                if size < 40 or cursor + size > len(combined) or count >= 512:
                    raise ValueError('invalid OLED device tree length')
                blob = combined[cursor:cursor + size]
                compatible = fdt_root_compatible(blob)
                if compatible and re.fullmatch(r'apple,[jk][0-9]+[a-z]*', compatible[0]):
                    board = compatible[0].removeprefix('apple,')
                    trees.setdefault(board, []).append(blob)
                cursor += size
                count += 1
            trailer = combined[cursor:]
            if not trees or not trailer.startswith(b'\x1f\x8b\x08'):
                raise ValueError('missing compressed OLED next stage')
            with gzip.GzipFile(fileobj=io.BytesIO(trailer)) as stream:
                if len(stream.read((64 << 20) + 1)) > 64 << 20:
                    raise ValueError('OLED next stage is too large')
            if manifest.get('deviceTreeCount', count) != count:
                raise ValueError('OLED device tree count differs')
            if manifest.get('nextStageSha256', hashlib.sha256(trailer).hexdigest()) != hashlib.sha256(trailer).hexdigest():
                raise ValueError('OLED next stage identity differs')
            for name, record in records.items():
                board = name.removesuffix('ap')
                if board not in trees:
                    raise ValueError('existing board is absent from common Stage 2')
                image = prefix + b''.join(trees[board]) + trailer
                if len(image) != record['bytes'] or hashlib.sha256(image).hexdigest() != record['sha256']:
                    raise ValueError('existing board differs from common Stage 2')
            candidates.append((prefix, trees, trailer))
        except (ValueError, EOFError, OSError, struct.error):
            pass
        start = combined.find(FDT_MAGIC, start + 1)
    if len(candidates) != 1:
        raise ValueError('cannot identify the authenticated OLED Stage 2 components')
    prefix, trees, trailer = candidates[0]
    images = {}
    for board in missing:
        if board not in trees:
            raise ValueError('common Stage 2 has no device tree for ' + board)
        compatible = fdt_root_compatible(trees[board][0])
        chips = [int(match[1], 16) for value in compatible
                 if (match := re.fullmatch(r'apple,t([0-9a-f]{4})', value))]
        if not chips or not uses_macho(chips[0]):
            raise ValueError('OLED device tree does not name a Mach-O Mac chip')
        data = prefix + b''.join(trees[board]) + trailer
        if not data or len(data) > MAX_CONFINED_STAGE2_BYTES:
            raise ValueError('OLED Stage 2 exceeds its 16 MiB slot')
        images[board] = (data, len(trees[board]))
    return images


def complete_oled_stage2(bundle, manifest):
    combined = regular(bundle / 'esp/m1n1/boot.bin').read_bytes()
    images = oled_stage2_images(combined, manifest)
    if not images:
        return {}
    regular(bundle / 'esp/aurora/stage1.macho')
    additions = {}
    # Validate every target before writing any new member. Existing board
    # files and the common image are never replaced.
    for board, (data, count) in images.items():
        for name in (f'boot-{board}.bin', f'boot-ctxr-{board}.bin'):
            path = bundle / 'esp/m1n1' / name
            if (path.exists() or path.is_symlink()) and regular(path).read_bytes() != data:
                raise ValueError('OLED Stage 2 target already differs: ' + name)
        additions[board + 'ap'] = {'member': f'esp/m1n1/boot-{board}.bin',
                                 'bytes': len(data), 'sha256': hashlib.sha256(data).hexdigest(),
                                 'deviceTrees': count}
    for board, (data, _) in images.items():
        for name in (f'boot-{board}.bin', f'boot-ctxr-{board}.bin'):
            path = bundle / 'esp/m1n1' / name
            if not path.exists():
                with path.open('xb') as stream:
                    stream.write(data)
    manifest['boards'].update(additions)
    (bundle / 'stage2.json').write_text(json.dumps(manifest, sort_keys=True, indent=2) + '\n')
    return additions


def check_confined_stage2(bundle, stage2_members):
    """The Stage 2 that a padded Mach-O Stage 1 loads, where the payload has one.

    One payload serves every Mac, so a payload without these files still
    assembles, and the native installer refuses M4 and later Macs on it. Where
    they are present, each supported M4 or later board (scripts/supported-models.json,
    which the signed catalogs enable models from) must find one the way the native
    installer looks: its own boot-ctxr-<board>.bin, else boot-ctxr.bin. A board
    the release doesn't support may have a file or not.
    Returns the members, for the metadata to declare.
    """
    esp = bundle / 'esp'
    confined = sorted((esp / 'm1n1').glob('boot-ctxr*.bin'))
    if not confined:
        return []
    if not (esp / 'aurora/stage1.macho').exists():
        raise ValueError('boot-ctxr files need esp/aurora/stage1.macho, the Stage 1 that loads them')
    boards = {member.removeprefix('esp/m1n1/boot-').removesuffix('.bin'): bundle / member
              for member in stage2_members.values()}
    shared, own = False, set()
    for path in confined:
        found = CONFINED_STAGE2.fullmatch(path.name)
        if not found:
            raise ValueError('unexpected Stage 2 file ' + path.name)
        size = regular(path).stat().st_size
        if not size:
            raise ValueError(path.name + ' is empty')
        if size > MAX_CONFINED_STAGE2_BYTES:
            raise ValueError(path.name + ' is larger than the 16 MiB slot aura keeps for it')
        board = found[1]
        if board is None:
            shared = True
        elif board in boards and uses_macho(board_chip(boards[board], board)):
            own.add(board)
        else:
            raise ValueError(path.name + ' is for a board without an M4 or later Stage 2 here')
    if not shared:
        import supported_models
        supported = {identifier.removeprefix('apple,') for identifier in supported_models.load()[0]}
        missing = sorted(board for board, path in boards.items()
                         if board in supported and board not in own and uses_macho(board_chip(path, board)))
        if missing:
            raise ValueError('no boot-ctxr file for the M4 or later boards ' + ', '.join(missing))
    return ['esp/m1n1/' + path.name for path in confined]


def check_stage1_macho(esp):
    """Every Mac enrolls aura's Mach-O boot object for the common Stage 1, so a
    payload with the common Stage 1 must carry it: the native installer never
    enrolls the raw image.

    aura's tools/macho_boot_object.py carries the raw image unchanged at the
    start of __TEXT_EXEC, file offset 0x10000, with no __TEXT_BOOT_EXEC.
    """
    check_secure_stage1_macho(esp)
    path = esp / 'aurora/stage1.macho'
    if not path.exists():
        if (esp / 'aurora/stage1.bin').exists():
            raise ValueError('esp/aurora/stage1.bin has no Mach-O boot object (esp/aurora/stage1.macho)')
        return
    raw = regular(esp / 'aurora/stage1.bin').read_bytes()
    obj = regular(path).read_bytes()
    if (obj[:4] != b'\xcf\xfa\xed\xfe' or int.from_bytes(obj[12:16], 'little') != 12
            or b'__TEXT_BOOT_EXEC' in obj[:0x8000] or obj[0x10000:0x10000 + len(raw)] != raw):
        raise ValueError('esp/aurora/stage1.macho is not the Mach-O boot object for esp/aurora/stage1.bin')


def check_secure_stage1_macho(esp):
    """aura's secure-flavour Stage 1 object, which Recovery enrolls when the
    owner chooses their own key, is optional. When it is there it must be a
    Mach-O boot object like the common one whose Stage 1 has exactly one
    configuration block and one key block (aura SECBOOT=audit), and it needs the
    common object beside it: Recovery copies that object's configuration into it.
    """
    path = esp / 'aurora/stage1-secure.macho'
    if not path.exists():
        return
    if not (esp / 'aurora/stage1.macho').exists():
        raise ValueError('esp/aurora/stage1-secure.macho needs esp/aurora/stage1.macho beside it')
    obj = regular(path).read_bytes()
    if (obj[:4] != b'\xcf\xfa\xed\xfe' or int.from_bytes(obj[12:16], 'little') != 12
            or b'__TEXT_BOOT_EXEC' in obj[:0x8000]
            or obj.count(b'AURORA-S1-CFG01\0') != 1 or obj.count(b'AURORA-S1-KEY01\0') != 1):
        raise ValueError('esp/aurora/stage1-secure.macho is not a Mach-O boot object of a Stage 1 with a key block')


def boot_chain(bundle, *, complete_oled):
    """Verify the common Stage 1 and Stage 2 manifest before packaging any files."""
    stage2_members = {}
    manifest_path = bundle / 'stage2.json'
    if manifest_path.exists():
        source_manifest_sha256 = digest(regular(manifest_path))
        manifest = json.loads(regular(manifest_path).read_text())
        if manifest.get('schema') != 1 or manifest.get('sourceSha256') != digest(regular(bundle / 'esp/m1n1/boot.bin')):
            raise ValueError('Stage 2 source identity mismatch')
        records = manifest.get('boards')
        if not isinstance(records, dict) or not records:
            raise ValueError('missing Stage 2 board records')
        for board, record in records.items():
            if not re.fullmatch(r'[jk][0-9]+[a-z]*ap', board):
                raise ValueError('invalid Stage 2 board')
            member = record.get('member')
            if member != 'esp/m1n1/boot-' + board.removesuffix('ap') + '.bin':
                raise ValueError('invalid Stage 2 member')
            path = regular(bundle / member)
            if path.stat().st_size != record.get('bytes') or digest(path) != record.get('sha256'):
                raise ValueError('Stage 2 member identity mismatch')
            stage2_members[board] = member
    if 'j700ap' not in stage2_members:
        # The MacBook Neo cannot load the combined Stage 2 that carries every
        # board's device trees, so the shared payload must carry its own.
        raise ValueError('the MacBook Neo requires a current board-specific Stage 2')
    # The M4 and later Macs boot only their own board Stage 2 as well. A board missing
    # here has no device tree in the image's kernel.
    for board in BOARD_STAGE2_REQUIRED:
        if board not in OLED_STAGE2_REQUIRED and board + 'ap' not in stage2_members:
            raise ValueError('the J' + board[1:] + ' requires a current board-specific Stage 2')
    check_stage1_macho(bundle / 'esp')
    additions = complete_oled_stage2(bundle, manifest) if complete_oled else {}
    stage2_members.update({board: record['member'] for board, record in additions.items()})
    for board in OLED_STAGE2_REQUIRED:
        if board + 'ap' not in stage2_members:
            raise ValueError('the ' + board.upper() + ' requires a current board-specific Stage 2')
    confined = check_confined_stage2(bundle, stage2_members)
    completion = None
    if additions:
        completion = {
            'schema': 1, 'source_common_sha256': manifest['sourceSha256'],
            'source_manifest_sha256': source_manifest_sha256, 'added_boards': additions,
            'existing_board_members_changed': False}
    return stage2_members, confined, completion


# Match the 500 MiB ESP in NativeInspectionPolicySource's baseline. Only
# a full OS installation can expand Root into a larger free extent.
UEFI_ESP_BYTES = 500 << 20


def assemble_uefi_only(bundle, output):
    """Build an unsigned candidate from a completed boot bundle, without editing it."""
    esp = bundle / 'esp'
    for directory in (bundle, esp, esp / 'aurora', esp / 'm1n1'):
        if directory.is_symlink() or not directory.is_dir():
            raise ValueError('expected boot directory: ' + str(directory))
    if output.exists() or output.is_symlink() or output.resolve().is_relative_to(bundle.resolve()):
        raise ValueError('UEFI preview requires a new output directory outside the bundle')

    # NativeBootChain and NativeESPPayloadPlan cap each input at 64 MiB.
    def boot_file(name):
        path = regular(bundle / name)
        if not 0 < path.stat().st_size <= 64 << 20:
            raise ValueError('invalid boot file size: ' + name)
        return path

    # Never copy a distro's EFI loader, configuration or private installer inputs.
    # A workflow ZIP containing only the combined Stage 2 cannot supply Stage 1.
    names = ('esp/aurora/stage1.bin', 'esp/aurora/stage1.macho', 'esp/m1n1/boot.bin')
    files = {name: boot_file(name) for name in names}
    stage2_members, confined, _ = boot_chain(bundle, complete_oled=False)
    if not confined:
        raise ValueError('UEFI preview requires a confined Stage 2 for execute-window Macs')
    for name in [*stage2_members.values(), *confined]:
        files[name] = boot_file(name)
    files['aurora-volume.icns'] = regular(AURORA_ICON)

    # NativeESPLayout selects a board's own confined file before the shared
    # fallback. Check the tree in the selected file, even when both exist.
    import supported_models
    supported = set(supported_models.load()[0])
    required_execute_window = {'j700', *BOARD_STAGE2_REQUIRED}
    for device_class, member in stage2_members.items():
        board = device_class.removesuffix('ap')
        dedicated = files.get(f'esp/m1n1/boot-ctxr-{board}.bin')
        if dedicated is None and board not in required_execute_window and 'apple,' + board not in supported:
            continue
        chip = board_chip(files[member], board)
        if board in required_execute_window and not uses_macho(chip):
            raise ValueError('Stage 2 does not name an execute-window chip for ' + board)
        selected = dedicated or files.get('esp/m1n1/boot-ctxr.bin')
        if uses_macho(chip) and (not selected or board_chip(selected, board) != chip):
            raise ValueError('confined Stage 2 does not match ' + board)

    # A distinct target keeps this outside the published full-OS contract.
    # Boot files alone establish no machine or firmware qualification.
    payload = output / 'uefi-only.zip'
    template = {
        'omarchy_target': 'apple-silicon-uefi-only', 'name': 'UEFI environment only',
        'default_os_name': 'Aurora UEFI', 'installation_profile': 'uefi-only',
        'layout_kind': 'uefi-only-v1', 'package': payload.name, 'icon': 'aurora-volume.icns',
        'boot_object': 'aura.bin', 'next_object': 'm1n1/boot.bin',
        'recovery_gui': 'omarchy-native-v1',
        'partitions': [
            {'name': 'EFI', 'type': 'EFI', 'size': f'{UEFI_ESP_BYTES}B', 'format': 'fat',
             'source': 'esp', 'copy_firmware': True, 'copy_installer_data': True, 'expand': False},
        ],
        'aurora_stage1': {'kind': 'common-raw-v1', 'qualified_machines': {}},
        'aurora_stage2': {'kind': 'board-file-v1', 'board_members': stage2_members},
        'aurora_macho_boot': {'kind': 'padded-ctxr-v1', 'stage1_member': 'esp/aurora/stage1.macho',
                              'confined_members': confined},
    }
    output.mkdir(parents=True)
    with zipfile.ZipFile(payload, 'x') as archive:
        for name, path in sorted(files.items()):
            # Pin ZIP timestamps and modes so checkout times don't affect the digest.
            info = zipfile.ZipInfo(name)
            info.external_attr = 0o100644 << 16
            archive.writestr(info, path.read_bytes(), compress_type=zipfile.ZIP_DEFLATED)
    metadata = output / 'installer-data-uefi-only.json'
    metadata.write_text(json.dumps({'os_list': [template]}, sort_keys=True, indent=2) + '\n')
    records = {p.name: {'bytes': p.stat().st_size, 'sha256': digest(p)} for p in (payload, metadata)}
    # Never write a delivery.json that release adoption could pick up.
    preview = {'schema': 1, 'installation_profile': 'uefi-only', 'artifacts': records}
    (output / 'preview.json').write_text(json.dumps(preview, sort_keys=True, indent=2) + '\n')


def assemble(bundle, recovery, output, reuse_payload=False, release_id=None):
    release_id = release_id or datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d")
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.-]{0,79}", release_id):
        raise ValueError("invalid delivery release identifier")
    image = json.loads(regular(bundle / 'image.json').read_text())
    profile = image['installation_profile']
    if not re.fullmatch(r'(?:fedora|arch|nixos|debian)-(?:kde|gnome|minimal)|ubuntu-(?:gnome|minimal)|omarchy-hyprland', profile):
        raise ValueError('unknown installation profile')
    stage2_members, confined, completion = boot_chain(bundle, complete_oled=True)
    distribution_icon = regular(distribution_icon_path(profile.split('-')[0]))
    expected_layout = {'fedora': 'fedora', 'arch': 'alarm', 'nixos': 'nixos', 'omarchy': 'alarm',
                       'debian': 'debian', 'ubuntu': 'ubuntu'}[profile.split('-')[0]] + '-btrfs-v1'
    if image['layout_kind'] != expected_layout or image['root_subvolume'] != 'root':
        raise ValueError('incompatible filesystem layout')
    for name in ('boot.img', 'root.img'):
        path = regular(bundle / name)
        if image['images'][name] != {'bytes': path.stat().st_size, 'sha256': digest(path)}:
            raise ValueError('filesystem image identity mismatch: ' + name)
    recovery_manifest = aurora_recovery.app_inventory(recovery)
    info = plistlib.loads(regular(recovery / 'Contents/Info.plist').read_bytes())
    if info.get('OmarchyRecoveryBuildMode') != 'recovery' or info.get('OmarchyRecoveryDataLayout') != 'external-install-data-v1':
        raise ValueError('requires the real native Recovery build')
    if output.exists() and not reuse_payload:
        raise ValueError('output exists; use a new release directory')
    output.mkdir(parents=True, exist_ok=reuse_payload)
    payload = output / (profile + '-' + release_id + '.zip')
    files = {'boot.img': bundle / 'boot.img', 'root.img': bundle / 'root.img',
             'aurora-volume.icns': distribution_icon}
    for path in sorted((bundle / 'esp').rglob('*')):
        if path.is_symlink():
            raise ValueError('ESP contains a symbolic link')
        if path.is_file():
            files['esp/' + path.relative_to(bundle / 'esp').as_posix()] = path
    prefix = 'esp/' + aurora_recovery.PAYLOAD_DIRECTORY + '/'
    for path in sorted(recovery.rglob('*')):
        if path.is_file():
            files[prefix + aurora_recovery.APP_NAME + '/' + path.relative_to(recovery).as_posix()] = path
    manifest_name = prefix + aurora_recovery.MANIFEST_NAME
    manifest_data = (json.dumps(recovery_manifest, sort_keys=True, indent=2) + '\n').encode()
    if reuse_payload:
        # Interrupted metadata assembly can reuse only a closed, fully verified ZIP.
        with zipfile.ZipFile(payload) as archive:
            if set(archive.namelist()) != set(files) | {manifest_name}:
                raise ValueError('existing payload member inventory differs')
            if archive.read(manifest_name) != manifest_data:
                raise ValueError('existing Recovery manifest differs')
            for name, path in files.items():
                with archive.open(name) as stream:
                    observed = hashlib.file_digest(stream, 'sha256').hexdigest()
                if observed != digest(path):
                    raise ValueError('existing payload content differs: ' + name)
    else:
        with zipfile.ZipFile(payload, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=3, allowZip64=True) as archive:
            for name, path in sorted(files.items()):
                regular(path)
                archive.write(path, name)
            archive.writestr(prefix + aurora_recovery.MANIFEST_NAME, json.dumps(recovery_manifest, sort_keys=True, indent=2) + '\n')
    with zipfile.ZipFile(payload) as archive:
        aurora_recovery.validate_payload(archive)
    title = {'fedora': 'Aurora Fedora Remix', 'arch': 'Aurora Alarm', 'nixos': 'Aurora NixOS', 'omarchy': 'Omarchy Aurora',
             'debian': 'Aurora, based on Debian testing', 'ubuntu': 'Aurora, based on Ubuntu 26.04'}[profile.split('-')[0]]
    # omarchy_target and omarchy-native-v1 are the published metadata contract
    # every released installer reads; they predate the Aurora name.
    template = {
        'omarchy_target': 'apple-silicon-full-os', 'name': title + ' (' + profile.split('-')[1] + ')',
        'default_os_name': title, 'boot_object': 'm1n1.bin', 'next_object': 'm1n1/boot.bin',
        'package': payload.name, 'icon': 'aurora-volume.icns', 'layout_kind': image['layout_kind'],
        'installation_profile': profile, 'recovery_gui': 'omarchy-native-v1',
        # Developer machine/firmware admission; device qualification is separate.
        'partitions': [
            {'name': 'EFI', 'type': 'EFI', 'size': str(image['efi_bytes']) + 'B', 'format': 'fat',
             'copy_firmware': True, 'copy_installer_data': True, 'source': 'esp',
             'volume_id': '0x' + image['efi_volume_id']},
            {'name': 'Boot', 'type': 'Linux', 'size': str(image['images']['boot.img']['bytes']) + 'B', 'image': 'boot.img'},
            {'name': 'Root', 'type': 'Linux', 'size': str(image['images']['root.img']['bytes']) + 'B', 'image': 'root.img', 'expand': True},
        ],
    }
    # The image's first boot gives each installation its own filesystem IDs
    # (aurora-platform aurora-initrd-root, image.json install_ids). The
    # installer then formats the EFI partition with its own serial and hands
    # these image IDs, with new ones, to that first boot.
    if image.get('install_ids', 0) == 1:
        serial = image['efi_volume_id'].upper().rjust(8, '0')
        template['aurora_install_ids'] = {
            'kind': 'install-ids-v1', 'esp_serial': serial[:4] + '-' + serial[4:],
            'boot_uuid': image['boot_uuid'].lower(), 'root_uuid': image['root_uuid'].lower()}
    elif image.get('install_ids', 0) != 0:
        raise ValueError('unknown install_ids')
    import supported_models
    identifiers, _ = supported_models.load()
    # Every supported Mac is admitted for the common Stage 1. Boards with an
    # unqualified installer composition (stage1_caution) stay installable
    # after the owner acknowledges the installer's experimental note.
    supported_models.stage1_caution()
    template['aurora_stage1'] = {'kind': 'common-raw-v1', 'qualified_machines': qualified_machines(identifiers)}
    if stage2_members:
        template['aurora_stage2'] = {'kind': 'board-file-v1', 'board_members': stage2_members}
    # What M4 and later Macs start from, so the installer can refuse one before
    # the payload and the restore image download. It checks the payload against this later.
    template['aurora_macho_boot'] = {
        'kind': 'padded-ctxr-v1',
        'stage1_member': 'esp/aurora/stage1.macho' if (bundle / 'esp/aurora/stage1.macho').exists() else None,
        'confined_members': confined}
    # The payload admits every supported Mac, including the MacBook Neo. The
    # native installer derives the Neo's firmware, calibration and radio
    # policy on the Mac itself; the payload carries none of them.
    metadata = output / ('installer-data-' + profile + '.json')
    metadata.write_text(json.dumps({'os_list': [template]}, indent=2) + '\n')
    records = {p.name: {'bytes': p.stat().st_size, 'sha256': digest(p)} for p in (payload, metadata)}
    (output / 'delivery.json').write_text(json.dumps({'schema': 1, 'installation_profile': profile,
        # Kept for adoption, which refuses private inputs and Neo-only QA sets.
        'release_id': release_id, 'private_neo_inputs': False, 'native_neo_reset_qa': False,
        'physical_qualification': 'pending', 'artifacts': records}, indent=2) + '\n')
    if completion:
        (output / 'stage2-completion.json').write_text(json.dumps(completion, indent=2) + '\n')
    print(json.dumps(records, indent=2))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument('--filesystems', type=Path)
    source.add_argument('--uefi-only-bundle', type=Path,
                        help='preview only: finalized boot files and stage2.json, no OS images')
    parser.add_argument('--recovery-app', type=Path, help='required with --filesystems')
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--reuse-payload', action='store_true')
    parser.add_argument('--release-id')
    args = parser.parse_args()
    if args.uefi_only_bundle is not None:
        if args.recovery_app is not None or args.reuse_payload or args.release_id is not None:
            parser.error('--uefi-only-bundle accepts only --output')
        assemble_uefi_only(args.uefi_only_bundle, args.output)
    else:
        if args.recovery_app is None:
            parser.error('--filesystems requires --recovery-app')
        assemble(args.filesystems, args.recovery_app, args.output, args.reuse_payload, args.release_id)
