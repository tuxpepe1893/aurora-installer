"""Small filesystem fixtures test packaging integrity without mounting disks."""
import hashlib
import gzip
import importlib.util
import json
import os
import re
from pathlib import Path
import plistlib
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

SCRIPT = Path(__file__).resolve().parents[1] / 'assemble-distribution-payload.py'
spec = importlib.util.spec_from_file_location('distribution_payload', SCRIPT)
payload = importlib.util.module_from_spec(spec)
spec.loader.exec_module(payload)
import supported_models  # noqa: E402  (on the path the payload module adds)

# Root compatibles: every board that needs its own Stage 2, an M1, and boards a
# published payload may also carry: A7 boards, whose tree names no apple,tNNNN,
# and future M4 or later boards the release does not admit, such as J999.
CHIPS = {'j604': 't8132', 'j623': 't8132', 'j624': 't8132', 'j713': 't8132', 'j715': 't8132',
         'j773g': 't8132', 'j614s': 't6040', 'j616s': 't6040', 'j773s': 't6040', 'j614c': 't6041',
         'j616c': 't6041', 'j575c': 't6041', 'j813': 't8142', 'j873g': 't8152', 'j700': 't8140',
         'j704': 't8142', 'j815': 't8142', 'j804': 't8152', 'j833ct': 't8152',
         'j274': 't8103', 'j999': 't6050',
         'j714c': 't6050', 'j714s': 't6050', 'j716c': 't6050', 'j716s': 't6050',
         'j775c': 't6050', 'j775d': 't6050', 'j873s': 't6050',
         'k114c': 't6050', 'k114s': 't6050', 'k116c': 't6050', 'k116s': 't6050'}
COMPATIBLES = {board: ['apple,' + board, 'apple,' + chip, 'apple,arm-platform']
               for board, chip in CHIPS.items()}
COMPATIBLES['j71'] = ['apple,j71', 'apple,s5l8960x', 'apple,arm-platform']
# Every supported M4 or later board, which a payload must carry a board Stage 2 for.
M4_OR_LATER = ('j700',) + payload.BOARD_STAGE2_REQUIRED


def device_tree(compatibles):
    """A minimal flattened device tree whose root has these compatibles."""
    strings = b'compatible\0'
    value = b''.join(item.encode() + b'\0' for item in compatibles)
    value += b'\0' * (-len(value) % 4)
    structure = (struct.pack('>I', 1) + b'\0' * 4 + struct.pack('>III', 3, len(value) - value.count(b'\0') + len(compatibles), 0)
                 + value + struct.pack('>II', 2, 9))
    header = 40
    total = header + len(structure) + len(strings)
    return struct.pack('>10I', 0xD00DFEED, total, header, header + len(structure), 0, 17, 16, 0,
                       len(strings), len(structure)) + structure + strings


class DistributionPayloadTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.bundle = self.root / 'bundle'; self.bundle.mkdir()
        images = {}
        for name in ('boot.img', 'root.img'):
            data = (name.encode() + b'\0') * 128
            (self.bundle / name).write_bytes(data)
            images[name] = {'bytes': len(data), 'sha256': hashlib.sha256(data).hexdigest()}
        self.image = {'installation_profile': 'fedora-kde', 'layout_kind': 'fedora-btrfs-v1',
                      'root_subvolume': 'root', 'efi_bytes': 524288000, 'efi_volume_id': 'A1B2C3D4', 'images': images}
        (self.bundle / 'image.json').write_text(json.dumps(self.image))
        for name in ('m1n1/boot.bin', 'm1n1/boot-ctxr.bin', 'EFI/BOOT/BOOTAA64.EFI', 'aurora/stage1.bin'):
            path = self.bundle / 'esp' / name; path.parent.mkdir(parents=True, exist_ok=True); path.write_bytes(name.encode())
        self.write_stage_one_macho()
        self.write_neo_stage_two()
        self.app = self.root / 'Aurora Installer.app'
        binary = self.app / 'Contents/MacOS/OmarchyRecovery'; binary.parent.mkdir(parents=True); binary.write_bytes(b'recovery-fixture')
        (self.app / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable':'OmarchyRecovery',
            'OmarchyRecoveryBuildMode':'recovery','OmarchyRecoveryDataLayout':'external-install-data-v1'}))

    def write_stage_one_macho(self):
        raw = (self.bundle / 'esp/aurora/stage1.bin').read_bytes()
        header = bytearray(0x10000)
        header[:4] = b'\xcf\xfa\xed\xfe'
        header[12:16] = (12).to_bytes(4, 'little')
        (self.bundle / 'esp/aurora/stage1.macho').write_bytes(bytes(header) + raw + bytes(0x4000 - len(raw)))

    def write_neo_stage_two(self, sha256=None, boards=M4_OR_LATER + ('j71', 'j999')):
        records = {}
        for board in boards:
            dedicated = self.bundle / ('esp/m1n1/boot-%s.bin' % board)
            dedicated.write_bytes(b'dedicated-stage-two-fixture-' + board.encode()
                                  + device_tree(COMPATIBLES[board]))
            records[board + 'ap'] = {'member': 'esp/m1n1/boot-%s.bin' % board,
                                     'bytes': dedicated.stat().st_size,
                                     'sha256': (sha256 if board == 'j700' else None) or payload.digest(dedicated)}
        manifest = {'schema': 1, 'sourceSha256': payload.digest(self.bundle / 'esp/m1n1/boot.bin'),
                    'boards': records}
        (self.bundle / 'stage2.json').write_text(json.dumps(manifest))

    def remove_neo_stage_two(self):
        (self.bundle / 'stage2.json').unlink()
        (self.bundle / 'esp/m1n1/boot-j700.bin').unlink()

    def test_generic_payload_binds_profile_volume_id_and_native_recovery(self):
        output = self.root / 'output'
        payload.assemble(self.bundle, self.app, output, release_id="fixture")
        metadata = json.loads((output / 'installer-data-fedora-kde.json').read_text())['os_list'][0]
        self.assertEqual(metadata['installation_profile'], 'fedora-kde')
        self.assertEqual(metadata['partitions'][0]['volume_id'], '0xA1B2C3D4')
        with zipfile.ZipFile(output / metadata['package']) as archive:
            payload.aurora_recovery.validate_payload(archive)

    def test_install_ids_are_offered_only_when_the_image_applies_them(self):
        output = self.root / 'output'
        payload.assemble(self.bundle, self.app, output, release_id="fixture")
        metadata = json.loads((output / 'installer-data-fedora-kde.json').read_text())['os_list'][0]
        self.assertNotIn('aurora_install_ids', metadata)
        self.image.update(install_ids=1, boot_uuid='B0000000-0000-4000-8000-00000000000B',
                          root_uuid='a0000000-0000-4000-8000-00000000000a', efi_volume_id='B2C3D4')
        (self.bundle / 'image.json').write_text(json.dumps(self.image))
        output = self.root / 'output-ids'
        payload.assemble(self.bundle, self.app, output, release_id="fixture")
        metadata = json.loads((output / 'installer-data-fedora-kde.json').read_text())['os_list'][0]
        self.assertEqual(metadata['aurora_install_ids'], {
            'kind': 'install-ids-v1', 'esp_serial': '00B2-C3D4',
            'boot_uuid': 'b0000000-0000-4000-8000-00000000000b',
            'root_uuid': 'a0000000-0000-4000-8000-00000000000a'})
        self.assertEqual(metadata['partitions'][0]['volume_id'], '0xB2C3D4')
        self.image['install_ids'] = 2
        (self.bundle / 'image.json').write_text(json.dumps(self.image))
        with self.assertRaisesRegex(ValueError, 'unknown install_ids'):
            payload.assemble(self.bundle, self.app, self.root / 'output-bad', release_id="fixture")

    def uefi_boot_files(self):
        # Exercise both lookup paths. The Neo takes the fallback, while the
        # remaining execute-window Macs have a board-specific confined file.
        directory = self.bundle / 'esp/m1n1'
        members = []
        for board in M4_OR_LATER:
            name = 'boot-ctxr.bin' if board == 'j700' else f'boot-ctxr-{board}.bin'
            (directory / name).write_bytes((directory / f'boot-{board}.bin').read_bytes())
            members.append('esp/m1n1/' + name)
        return sorted(members)

    def test_uefi_preview_needs_no_os_images_and_qualifies_no_machine(self):
        self.uefi_boot_files()
        for name in ('image.json', 'boot.img', 'root.img', 'esp/EFI/BOOT/BOOTAA64.EFI'):
            (self.bundle / name).unlink()
        output = self.root / 'preview'
        payload.assemble_uefi_only(self.bundle, output)
        metadata = output / 'installer-data-uefi-only.json'
        template, = json.loads(metadata.read_text())['os_list']
        self.assertEqual(template['omarchy_target'], 'apple-silicon-uefi-only')
        self.assertEqual(template['installation_profile'], 'uefi-only')
        self.assertEqual(template['layout_kind'], 'uefi-only-v1')
        self.assertEqual(template['aurora_stage1']['qualified_machines'], {})
        partition, = template['partitions']
        self.assertEqual([partition[key] for key in ('name', 'type', 'format', 'source', 'size')],
                         ['EFI', 'EFI', 'fat', 'esp', '524288000B'])
        self.assertIs(partition.get('expand', False), False)
        self.assertNotIn('image', partition)
        self.assertEqual(template['package'], 'uefi-only.zip')
        self.assertFalse((output / 'delivery.json').exists())
        preview = json.loads((output / 'preview.json').read_text())
        self.assertEqual(preview['artifacts'], {
            path.name: {'bytes': path.stat().st_size, 'sha256': hashlib.sha256(path.read_bytes()).hexdigest()}
            for path in (metadata, output / template['package'])})
        os.utime(self.bundle / 'esp/m1n1/boot.bin', (0, 0))
        other = self.root / 'second'
        payload.assemble_uefi_only(self.bundle, other)
        self.assertEqual(json.loads((other / 'preview.json').read_text()), preview)
        with self.assertRaises(ValueError):
            payload.assemble_uefi_only(self.bundle, output)

    def test_uefi_preview_never_completes_a_partial_bundle_in_place(self):
        self.common_with_missing_oled()
        manifest = (self.bundle / 'stage2.json').read_bytes()
        self.assert_uefi_refused()
        self.assertEqual((self.bundle / 'stage2.json').read_bytes(), manifest)
        self.assertFalse(list((self.bundle / 'esp/m1n1').glob('boot-*k*.bin')))

    def test_uefi_preview_copies_only_the_declared_boot_files_and_icon(self):
        confined = self.uefi_boot_files()
        self.write_secure_stage_one_macho()
        (self.bundle / 'esp/m1n1/boot-j274.bin').write_bytes(b'undeclared')
        (self.bundle / 'esp/aurora/notes.txt').write_bytes(b'unrelated')
        output = self.root / 'preview'
        payload.assemble_uefi_only(self.bundle, output)
        template, = json.loads((output / 'installer-data-uefi-only.json').read_text())['os_list']
        boards = json.loads((self.bundle / 'stage2.json').read_text())['boards']
        members = {board: record['member'] for board, record in boards.items()}
        self.assertEqual(template['aurora_stage2']['board_members'], members)
        self.assertEqual(template['aurora_macho_boot'], {
            'kind': 'padded-ctxr-v1', 'stage1_member': 'esp/aurora/stage1.macho',
            'confined_members': confined})
        files = ['esp/aurora/stage1.bin', 'esp/aurora/stage1.macho', 'esp/m1n1/boot.bin',
                 *confined, *members.values()]
        with zipfile.ZipFile(output / template['package']) as archive:
            self.assertCountEqual(archive.namelist(), ['aurora-volume.icns', *files])
            self.assertEqual(archive.read(template['icon']),
                             (payload.ROOT / 'Packaging/DistributionIcons/aurora.icns').read_bytes())
            for name in files:
                self.assertEqual(archive.read(name), (self.bundle / name).read_bytes(), name)

    def assert_uefi_refused(self):
        output = self.root / 'preview'
        with self.assertRaises(ValueError):
            payload.assemble_uefi_only(self.bundle, output)
        self.assertFalse(output.exists())

    def test_uefi_preview_rejects_incomplete_or_mismatched_boot_files(self):
        self.uefi_boot_files()
        for name in ('stage2.json', 'esp/aurora/stage1.bin', 'esp/aurora/stage1.macho',
                     'esp/m1n1/boot.bin', 'esp/m1n1/boot-j700.bin', 'esp/m1n1/boot-ctxr.bin'):
            path = self.bundle / name
            original = path.read_bytes()
            with self.subTest(missing=name):
                path.unlink()
                self.assert_uefi_refused()
            with self.subTest(empty=name):
                path.write_bytes(b'')
                self.assert_uefi_refused()
            path.write_bytes(original)
        for name in ('esp/aurora/stage1.bin', 'esp/m1n1/boot.bin', 'esp/m1n1/boot-j700.bin'):
            path = self.bundle / name
            original = path.read_bytes()
            with self.subTest(mismatched=name):
                path.write_bytes(b'x' * len(original))
                self.assert_uefi_refused()
            path.write_bytes(original)

    def test_uefi_preview_checks_the_confined_file_selected_for_each_board(self):
        self.uefi_boot_files()
        directory = self.bundle / 'esp/m1n1'
        for name in ('boot-ctxr-j713.bin', 'boot-ctxr.bin'):
            with self.subTest(member=name):
                path = directory / name
                original = path.read_bytes()
                path.write_bytes((directory / 'boot-j614s.bin').read_bytes())
                self.assert_uefi_refused()
                path.write_bytes(original)
        (directory / 'boot-ctxr-j713.bin').write_bytes(device_tree(['apple,j713', 'apple,t6040']))
        self.assert_uefi_refused()

    def test_uefi_preview_rejects_missing_or_older_chip_on_required_execute_window_boards(self):
        self.uefi_boot_files()
        directory = self.bundle / 'esp/m1n1'
        manifest_path = self.bundle / 'stage2.json'
        original_manifest = manifest_path.read_text()
        shared = directory / 'boot-ctxr.bin'
        original_shared = shared.read_bytes()

        # Required execute-window boards (J700 via shared fallback, and J713
        # via dedicated or shared lookup): with or without the shared confined
        # file, a missing or older chip compatible must be refused before
        # checking the selected confined file.
        for board, use_j700_dedicated in (('j700', False), ('j713', True)):
            stage2 = directory / f'boot-{board}.bin'
            original_stage2 = stage2.read_bytes()
            dedicated_board = directory / f'boot-ctxr-{board}.bin'
            original_dedicated_board = dedicated_board.read_bytes() if dedicated_board.exists() else None
            j700_dedicated = directory / 'boot-ctxr-j700.bin'
            if use_j700_dedicated:
                j700_dedicated.write_bytes((directory / 'boot-j700.bin').read_bytes())
                dedicated_board.unlink()
            for compatibles in (
                ['apple,' + board, 'apple,arm-platform'],
                ['apple,' + board, 'apple,t8103', 'apple,arm-platform'],
            ):
                for keep_shared in (False, True):
                    with self.subTest(board=board, compatibles=compatibles, keep_shared=keep_shared):
                        stage2.write_bytes(
                            f'dedicated-stage-two-fixture-{board}'.encode() + device_tree(compatibles)
                        )
                        manifest = json.loads(original_manifest)
                        manifest['boards'][board + 'ap'].update(
                            bytes=stage2.stat().st_size, sha256=payload.digest(stage2)
                        )
                        manifest_path.write_text(json.dumps(manifest))
                        if keep_shared:
                            shared.write_bytes(original_shared)
                        else:
                            shared.unlink(missing_ok=True)
                        output = self.root / 'preview'
                        with self.assertRaisesRegex(ValueError, f'execute-window chip for {board}'):
                            payload.assemble_uefi_only(self.bundle, output)
                        self.assertFalse(output.exists())
            stage2.write_bytes(original_stage2)
            shared.write_bytes(original_shared)
            j700_dedicated.unlink(missing_ok=True)
            if original_dedicated_board is not None:
                dedicated_board.write_bytes(original_dedicated_board)
            manifest_path.write_text(original_manifest)

        # A supported pre-M4 board in stage2.json is not required to carry an execute-window chip.
        self.write_neo_stage_two(boards=M4_OR_LATER + ('j71', 'j274', 'j999'))
        self.uefi_boot_files()
        output = self.root / 'preview-with-m1'
        payload.assemble_uefi_only(self.bundle, output)
        self.assertTrue((output / 'preview.json').is_file())

    def test_uefi_preview_keeps_output_outside_the_source(self):
        self.uefi_boot_files()
        alias = self.root / 'esp-link'
        alias.symlink_to(self.bundle / 'esp', target_is_directory=True)
        for directory in (self.bundle, self.bundle / 'esp', alias):
            with self.subTest(directory=directory):
                with self.assertRaises(ValueError):
                    payload.assemble_uefi_only(self.bundle, directory / 'preview')
                self.assertFalse((directory / 'preview').exists())

    def test_uefi_preview_rejects_linked_boot_directories(self):
        self.uefi_boot_files()
        for name in ('esp', 'esp/aurora', 'esp/m1n1'):
            path = self.bundle / name
            moved = path.rename(self.root / path.name)
            path.symlink_to(moved, target_is_directory=True)
            with self.subTest(directory=name):
                self.assert_uefi_refused()
            path.unlink()
            moved.rename(path)

    def test_uefi_preview_cli_rejects_distribution_options(self):
        self.uefi_boot_files()
        output = self.root / 'preview'
        command = [sys.executable, SCRIPT, '--uefi-only-bundle', self.bundle, '--output', output]
        for option in (['--filesystems', self.bundle], ['--recovery-app', self.app],
                       ['--release-id', 'fixture'], ['--reuse-payload']):
            with self.subTest(option=option):
                result = subprocess.run(command + option, capture_output=True)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertFalse(output.exists())
        result = subprocess.run([sys.executable, SCRIPT, '--filesystems', self.bundle, '--output', output],
                                capture_output=True)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertFalse(output.exists())
        subprocess.run(command, capture_output=True, check=True)
        self.assertTrue((output / 'preview.json').is_file())

    def assembled(self, name):
        output = self.root / name
        payload.assemble(self.bundle, self.app, output, release_id='fixture')
        return json.loads((output / 'installer-data-fedora-kde.json').read_text())['os_list'][0], output

    def common_with_missing_oled(self, omit_tree=None, wrong_chip=None):
        aura = b'authenticated-aura-fixture'
        trailer = gzip.compress(b'authenticated-u-boot-fixture', mtime=0)
        boards = M4_OR_LATER + ('j71', 'j999')
        trees = {}
        for board in boards:
            if board == omit_tree:
                continue
            compatible = COMPATIBLES[board]
            if board == wrong_chip:
                compatible = ['apple,' + board, 'apple,t8103', 'apple,arm-platform']
            trees[board] = device_tree(compatible)
        combined = aura + b''.join(trees.values()) + trailer
        (self.bundle / 'esp/m1n1/boot.bin').write_bytes(combined)
        (self.bundle / 'esp/m1n1/boot-ctxr.bin').write_bytes(combined)
        records = {}
        for board in boards:
            path = self.bundle / f'esp/m1n1/boot-{board}.bin'
            if board in payload.OLED_STAGE2_REQUIRED:
                path.unlink(missing_ok=True)
                continue
            data = aura + trees[board] + trailer
            path.write_bytes(data)
            records[board + 'ap'] = {'member': f'esp/m1n1/boot-{board}.bin',
                                     'bytes': len(data), 'sha256': payload.digest(path),
                                     'deviceTrees': 1}
        manifest = {'schema': 1, 'sourceSha256': hashlib.sha256(combined).hexdigest(),
                    'auraSha256': hashlib.sha256(aura).hexdigest(),
                    'nextStageSha256': hashlib.sha256(trailer).hexdigest(),
                    'deviceTreeCount': len(trees), 'boards': records}
        (self.bundle / 'stage2.json').write_text(json.dumps(manifest))
        return manifest

    def test_completes_oled_from_common_without_changing_existing_members(self):
        self.common_with_missing_oled()
        before = {str(p.relative_to(self.bundle)): p.read_bytes()
                  for p in self.bundle.rglob('*') if p.is_file() and p.name != 'stage2.json'}
        metadata, _ = self.assembled('oled')
        for name, data in before.items():
            self.assertEqual((self.bundle / name).read_bytes(), data, name)
        for board in payload.OLED_STAGE2_REQUIRED:
            member = f'esp/m1n1/boot-{board}.bin'
            self.assertEqual(metadata['aurora_stage2']['board_members'][board + 'ap'], member)
            data = (self.bundle / member).read_bytes()
            self.assertEqual(payload.board_chip(self.bundle / member, board), 0x6050)
            self.assertEqual((self.bundle / f'esp/m1n1/boot-ctxr-{board}.bin').read_bytes(), data)
            self.assertIn(f'esp/m1n1/boot-ctxr-{board}.bin',
                          metadata['aurora_macho_boot']['confined_members'])
            self.assertEqual(metadata['aurora_stage1']['qualified_machines'][board + 'ap'], ['27.2'])
        manifest = (self.bundle / 'stage2.json').read_bytes()
        self.assembled('oled-again')
        self.assertEqual((self.bundle / 'stage2.json').read_bytes(), manifest)

    def test_oled_never_resplits_signed_or_enforcing_stage2(self):
        manifest = self.common_with_missing_oled()
        original = (self.bundle / 'esp/m1n1/boot.bin').read_bytes()
        for data in (original + b'AURSIGT1', b'AURORA-S2-ENF01\0' + original):
            manifest['sourceSha256'] = hashlib.sha256(data).hexdigest()
            with self.assertRaisesRegex(ValueError, 'prebuilt OLED board images'):
                payload.oled_stage2_images(data, manifest)

    def test_missing_oled_tree_fails_without_writing_partial_members(self):
        self.common_with_missing_oled(omit_tree='k116s')
        with self.assertRaisesRegex(ValueError, 'no device tree for k116s'):
            self.assembled('missing-oled')
        self.assertFalse(list((self.bundle / 'esp/m1n1').glob('boot-k*.bin')))

    def test_oled_cannot_use_a_different_existing_board_build(self):
        manifest = self.common_with_missing_oled()
        path = self.bundle / 'esp/m1n1/boot-j614s.bin'
        path.write_bytes(path.read_bytes() + b'different-build')
        manifest['boards']['j614sap'].update(bytes=path.stat().st_size, sha256=payload.digest(path))
        (self.bundle / 'stage2.json').write_text(json.dumps(manifest))
        with self.assertRaisesRegex(ValueError, 'authenticated OLED Stage 2 components'):
            self.assembled('wrong-oled-source')
        self.assertFalse(list((self.bundle / 'esp/m1n1').glob('boot-k*.bin')))

    def test_oled_rejects_a_non_mach_o_chip(self):
        self.common_with_missing_oled(wrong_chip='k114c')
        with self.assertRaisesRegex(ValueError, 'Mach-O Mac chip'):
            self.assembled('wrong-oled-chip')

    def test_oled_rejects_a_stage_two_that_exceeds_its_slot(self):
        self.common_with_missing_oled()
        with patch.object(payload, 'MAX_CONFINED_STAGE2_BYTES', 64):
            with self.assertRaisesRegex(ValueError, '16 MiB slot'):
                self.assembled('large-oled')

    def test_reuse_cannot_label_an_old_archive_as_oled_complete(self):
        self.common_with_missing_oled()
        metadata, output = self.assembled('old-archive')
        path = output / metadata['package']
        replacement = path.with_suffix('.replacement.zip')
        with zipfile.ZipFile(path) as original, zipfile.ZipFile(replacement, 'w') as changed:
            for info in original.infolist():
                if '/boot-k' not in info.filename and '/boot-ctxr-k' not in info.filename:
                    changed.writestr(info, original.read(info.filename))
        replacement.replace(path)
        with self.assertRaisesRegex(ValueError, 'existing payload member inventory differs'):
            payload.assemble(self.bundle, self.app, output, reuse_payload=True, release_id='fixture')

    def test_a_payload_without_a_confined_stage2_still_serves_m1_to_m3(self):
        # One payload serves every Mac; the native installer refuses M4 and later on it.
        (self.bundle / 'esp/m1n1/boot-ctxr.bin').unlink()
        metadata, _ = self.assembled('no-ctxr')
        self.assertEqual(metadata['aurora_macho_boot'], {
            'kind': 'padded-ctxr-v1', 'stage1_member': 'esp/aurora/stage1.macho', 'confined_members': []})

    def test_a_common_stage1_without_its_boot_object_is_refused(self):
        # Every Mac enrolls the boot object; the raw image is never enrolled.
        (self.bundle / 'esp/m1n1/boot-ctxr.bin').unlink()
        (self.bundle / 'esp/aurora/stage1.macho').unlink()
        with self.assertRaisesRegex(ValueError, 'no Mach-O boot object'):
            self.assembled('no-macho')

    def write_secure_stage_one_macho(self, raw=b'secure-head' + b'AURORA-S1-CFG01\0' + bytes(244)
                                     + b'AURORA-S1-KEY01\0' + bytes(148)):
        header = bytearray(0x10000)
        header[:4] = b'\xcf\xfa\xed\xfe'
        header[12:16] = (12).to_bytes(4, 'little')
        path = self.bundle / 'esp/aurora/stage1-secure.macho'
        path.write_bytes(bytes(header) + raw + bytes(0x4000 - len(raw)))
        return path

    def test_the_secure_stage1_for_owner_keys_is_optional_and_checked(self):
        (self.bundle / 'esp/m1n1/boot-ctxr.bin').unlink()
        secure = self.write_secure_stage_one_macho()
        metadata, output = self.assembled('secure')
        with zipfile.ZipFile(output / metadata['package']) as archive:
            self.assertEqual(archive.read('esp/aurora/stage1-secure.macho'), secure.read_bytes())
        self.write_secure_stage_one_macho(b'secure-head' + b'AURORA-S1-CFG01\0' + bytes(244))
        with self.assertRaisesRegex(ValueError, 'key block'):
            self.assembled('secure-no-keys')
        self.write_secure_stage_one_macho()
        (self.bundle / 'esp/aurora/stage1.macho').unlink()
        (self.bundle / 'esp/aurora/stage1.bin').unlink()
        with self.assertRaisesRegex(ValueError, 'needs esp/aurora/stage1.macho'):
            self.assembled('secure-alone')

    def test_mach_o_files_that_are_present_are_checked(self):
        shared = self.bundle / 'esp/m1n1/boot-ctxr.bin'
        metadata, _ = self.assembled('shared')
        self.assertEqual(metadata['aurora_macho_boot']['confined_members'], ['esp/m1n1/boot-ctxr.bin'])
        (self.bundle / 'esp/aurora/stage1.macho').unlink()
        with self.assertRaisesRegex(ValueError, 'stage1.macho'):
            self.assembled('no-object')
        self.write_stage_one_macho()
        shared.write_bytes(b'')
        with self.assertRaisesRegex(ValueError, 'empty'):
            self.assembled('empty-stage-two')
        with shared.open('wb') as stream:
            stream.truncate((16 << 20) + 1)
        with self.assertRaisesRegex(ValueError, '16 MiB'):
            self.assembled('large-stage-two')
        shared.unlink()
        (self.bundle / 'esp/m1n1/boot-ctxr-j700.bin').symlink_to(self.bundle / 'esp/m1n1/boot-j700.bin')
        with self.assertRaisesRegex(ValueError, 'regular'):
            self.assembled('linked-stage-two')

    def test_board_files_must_cover_every_m4_or_later_board_as_the_installer_looks(self):
        shared = self.bundle / 'esp/m1n1/boot-ctxr.bin'
        shared.unlink()
        (self.bundle / 'esp/m1n1/boot-ctxr-j700.bin').write_bytes(b'board file')
        # The native installer would refuse every other M4 or later Mac on this
        # payload. The future J999 and the A7 J71 need nothing.
        others = sorted(payload.BOARD_STAGE2_REQUIRED)
        with self.assertRaisesRegex(ValueError, r'boards ' + ', '.join(others) + '$'):
            self.assembled('neo-only')
        for board in others:
            (self.bundle / ('esp/m1n1/boot-ctxr-%s.bin' % board)).write_bytes(b'board file')
        metadata, output = self.assembled('every-board')
        self.assertEqual(metadata['aurora_macho_boot']['confined_members'],
                         ['esp/m1n1/boot-ctxr-%s.bin' % board for board in sorted(M4_OR_LATER)])
        with zipfile.ZipFile(output / metadata['package']) as archive:
            self.assertEqual(archive.read('esp/m1n1/boot-ctxr-j700.bin'), b'board file')
        # A board the release doesn't support may carry its own file too.
        (self.bundle / 'esp/m1n1/boot-ctxr-j999.bin').write_bytes(b'board file')
        self.assembled('unsupported-board-file')
        # The shared file covers a board without its own.
        (self.bundle / 'esp/m1n1/boot-ctxr-j614s.bin').unlink()
        shared.write_bytes(b'shared')
        self.assembled('board-and-shared')

    def test_a_board_file_must_be_for_an_m4_or_later_board_here(self):
        self.write_neo_stage_two(boards=M4_OR_LATER + ('j274',))
        (self.bundle / 'esp/m1n1/boot-ctxr-j274.bin').write_bytes(b'board file')
        with self.assertRaisesRegex(ValueError, 'boot-ctxr-j274.bin'):
            self.assembled('m1-board')
        (self.bundle / 'esp/m1n1/boot-ctxr-j274.bin').unlink()
        (self.bundle / 'esp/m1n1/boot-ctxr-j71.bin').write_bytes(b'board file')
        with self.assertRaisesRegex(ValueError, 'boot-ctxr-j71.bin'):
            self.assembled('a7-board')
        (self.bundle / 'esp/m1n1/boot-ctxr-j71.bin').unlink()
        (self.bundle / 'esp/m1n1/boot-ctxr-j999.bin').write_bytes(b'board file')
        with self.assertRaisesRegex(ValueError, 'boot-ctxr-j999.bin'):
            self.assembled('unknown-board')
        (self.bundle / 'esp/m1n1/boot-ctxr-j999.bin').unlink()
        (self.bundle / 'esp/m1n1/boot-ctxr-other.bin').write_bytes(b'board file')
        with self.assertRaisesRegex(ValueError, 'unexpected'):
            self.assembled('odd-name')

    def test_an_a7_board_names_no_mac_chip(self):
        path = self.bundle / 'esp/m1n1/boot-j71.bin'
        self.assertIsNone(payload.board_chip(path, 'j71'))
        self.assertFalse(payload.uses_macho(None))
        self.assertEqual(payload.board_chip(self.bundle / 'esp/m1n1/boot-j713.bin', 'j713'), 0x8132)

    def test_the_chip_rule_is_the_shared_data_file(self):
        self.assertEqual(payload.EXECUTE_WINDOW_RANGES, ((0x8130, 0x8FFF), (0x6040, 0x6FFF)))
        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / 'window.json'
            bad.write_text('{"schema_version": 1, "chip_id_ranges": [{"first": "0x8fff", "last": "0x8130"}]}')
            with self.assertRaises(SystemExit):
                payload.execute_window_ranges(bad)
            bad.write_text('{"schema_version": 2, "chip_id_ranges": []}')
            with self.assertRaises(SystemExit):
                payload.execute_window_ranges(bad)

    def test_the_chip_rule_matches_the_installer(self):
        for chip in (0x8132, 0x6040, 0x6041, 0x8140, 0x8142, 0x6050, 0x8150):
            self.assertTrue(payload.uses_macho(chip), hex(chip))
        for chip in (0x8103, 0x6000, 0x8112, 0x6020, 0x8122, 0x6030, 0x6032, 0x6034):
            self.assertFalse(payload.uses_macho(chip), hex(chip))

    def test_mach_o_stage_one_must_carry_the_raw_stage_one(self):
        raw = (self.bundle / 'esp/aurora/stage1.bin').read_bytes()
        header = bytearray(0x10000)
        header[:4] = b'\xcf\xfa\xed\xfe'
        header[12:16] = (12).to_bytes(4, 'little')
        macho = self.bundle / 'esp/aurora/stage1.macho'
        output = self.root / 'output'
        payload.assemble(self.bundle, self.app, output, release_id='fixture')
        metadata = json.loads((output / 'installer-data-fedora-kde.json').read_text())['os_list'][0]
        with zipfile.ZipFile(output / metadata['package']) as archive:
            self.assertEqual(archive.read('esp/aurora/stage1.macho'), macho.read_bytes())
        for bad in (bytes(header) + b'another stage 1', bytes(header[:0x100]) + b'__TEXT_BOOT_EXEC'
                    + bytes(header[0x110:]) + raw, b'\0' * 0x10000 + raw):
            macho.write_bytes(bad)
            with self.assertRaises(ValueError):
                payload.assemble(self.bundle, self.app, self.root / ('bad-' + str(len(bad))), release_id='fixture')

    def test_public_payload_admits_the_neo_with_its_own_stage_two(self):
        output = self.root / 'output'
        payload.assemble(self.bundle, self.app, output, release_id='fixture')
        metadata = json.loads((output / 'installer-data-fedora-kde.json').read_text())['os_list'][0]
        supported, _ = supported_models.load()
        boards = {identifier.removeprefix('apple,') + 'ap' for identifier in supported}
        self.assertIn('j700ap', boards)
        self.assertEqual(set(metadata['aurora_stage1']['qualified_machines']), boards)
        self.assertEqual(metadata['aurora_stage2']['board_members']['j700ap'],
                         'esp/m1n1/boot-j700.bin')
        for key in ('excluded_device_classes', 'allowed_device_classes', 'supported_fw',
                    'required_neo_peripherals', 'neo_regulatory_policy'):
            self.assertNotIn(key, metadata)
        with zipfile.ZipFile(output / metadata['package']) as archive:
            names = archive.namelist()
        self.assertIn('esp/m1n1/boot-j700.bin', names)
        self.assertFalse(any(name.startswith('installer-inputs/') for name in names))
        receipt = json.loads((output / 'delivery.json').read_text())
        self.assertFalse(receipt['private_neo_inputs'])
        self.assertFalse(receipt['native_neo_reset_qa'])

    def test_every_supported_board_is_admitted_and_experimental_boards_are_cautioned(self):
        # Ryan 2026-10-30: M1 to M3 and the A18 Pro are supported. A board
        # whose Stage 1 is untried is warned about, not blocked. The M1 Pro,
        # Max and Ultra left the list once aura's Stage 1 shrank to 1.6 MB.
        output = self.root / 'output'
        payload.assemble(self.bundle, self.app, output, release_id='fixture')
        qualified = json.loads((output / 'installer-data-fedora-kde.json').read_text())['os_list'][0][
            'aurora_stage1']['qualified_machines']
        caution = supported_models.stage1_caution()
        t6050 = {'apple,' + board for board in payload.T6050_STAGE2_REQUIRED}
        firmware = json.loads((SCRIPT.parent / 'firmware-qualification.json').read_text())
        experimental = firmware['pins']['26B123']['experimental_boards']
        # K114s is a lab Mac: Fedora, NixOS, Arch, Debian and Omarchy have started on it.
        self.assertEqual(set(caution), (t6050 - {'apple,k114s'}) | {'apple,' + b for b in experimental}
                         | {'apple,j804', 'apple,j833ct', 'apple,j813'})
        for board, versions in qualified.items():
            self.assertIn('27.2', versions, board)
        for identifier in list(caution) + ['apple,j314s', 'apple,j316s', 'apple,j314c', 'apple,j316c',
                                           'apple,j375c', 'apple,j375d']:
            self.assertIn(identifier.removeprefix('apple,') + 'ap', qualified)
        self.assertIn('j413ap', qualified)
        self.assertIn('j700ap', qualified)
        self.assertIn('j614sap', qualified)
        self.assertIn('j616sap', qualified)
        # The M6 Mac mini's stub is the pinned macOS 27.2 (26B123), its device minimum.
        self.assertIn('27.2', qualified['j873gap'])
        # The M6 MacBook Pro and iMac shipped with macOS 27.2 (26B7124), their only firmware.
        self.assertIn('27.2', qualified['j804ap'])
        self.assertIn('27.2', qualified['j833ctap'])
        # The 16-inch M3 Pro, 16-inch M4 Max and 14-inch M5 MacBook Pros' and the M5
        # MacBook Airs' stub is the pinned macOS 27.2 (26B123), their device minimum.
        self.assertIn('27.2', qualified['j274ap'])
        self.assertIn('27.2', qualified['j313ap'])
        for board in ('j413', 'j415', 'j473', 'j493'):
            self.assertIn('27.2', qualified[board + 'ap'])
        self.assertIn('27.2', qualified['j514sap'])
        self.assertIn('27.2', qualified['j514cap'])
        self.assertIn('27.2', qualified['j516cap'])
        # The 15-inch M3 and 13-inch M4 MacBook Airs require the pinned 27.2 (26B123) stub.
        self.assertIn('27.2', qualified['j615ap'])
        self.assertIn('27.2', qualified['j713ap'])
        self.assertIn('27.2', qualified['j516sap'])
        self.assertIn('27.2', qualified['j616cap'])
        self.assertIn('27.2', qualified['j616sap'])
        self.assertIn('27.2', qualified['j704ap'])
        self.assertIn('27.2', qualified['j773gap'])
        self.assertIn('27.2', qualified['j813ap'])
        self.assertIn('27.2', qualified['j815ap'])
        # Every admitted T6050 board selects only the matching 27.2 firmware.
        for identifier in t6050:
            self.assertEqual(qualified[identifier.removeprefix('apple,') + 'ap'], ['27.2'])

    def test_public_payload_without_required_m4_stage_two_is_refused(self):
        self.write_neo_stage_two(boards=('j700',) + tuple(b for b in payload.BOARD_STAGE2_REQUIRED if b != 'j614s'))
        output = self.root / 'output'
        with self.assertRaisesRegex(ValueError, 'J614s requires a current board-specific'):
            payload.assemble(self.bundle, self.app, output, release_id='fixture')
        self.assertFalse(output.exists())

    def test_each_new_t6050_board_requires_its_stage_two(self):
        for board in ('j714c', 'j714s', 'j716c', 'j716s', 'j775c', 'j775d', 'j873s'):
            with self.subTest(board=board):
                self.write_neo_stage_two(
                    boards=tuple(item for item in M4_OR_LATER if item != board))
                output = self.root / ('missing-' + board)
                with self.assertRaisesRegex(
                    ValueError, f'J{board[1:]} requires a current board-specific'
                ):
                    payload.assemble(self.bundle, self.app, output, release_id='fixture')
                self.assertFalse(output.exists())

    def test_the_installer_warns_about_exactly_the_caution_boards(self):
        source = (SCRIPT.parents[1] / 'Sources/AuroraInstallerUXCore/ExperimentalMac.swift').read_text()
        table = source[source.index('static let boards'):source.index('public static func isExperimental')]
        swift = re.findall(r'"(apple,[jk][0-9]+[a-z]*)",', table)
        self.assertEqual(len(swift), len(set(swift)))
        self.assertEqual(set(swift), set(supported_models.stage1_caution()))

    def test_public_payload_without_the_neo_stage_two_is_refused(self):
        self.remove_neo_stage_two()
        output = self.root / 'output'
        with self.assertRaisesRegex(ValueError, 'MacBook Neo requires a current board-specific'):
            payload.assemble(self.bundle, self.app, output, release_id='fixture')
        self.assertFalse(output.exists())
        self.write_neo_stage_two(sha256='0' * 64)
        with self.assertRaisesRegex(ValueError, 'member identity mismatch'):
            payload.assemble(self.bundle, self.app, output, release_id='fixture')
        self.assertFalse(output.exists())

    def test_one_payload_serves_every_mac(self):
        # No option builds a board-only payload or narrows the boards a payload admits.
        source = SCRIPT.read_text()
        for fragment in ('--private-neo-policy-directory', '--native-neo-reset', 'neo-local',
                         'allowed_device_classes', 'excluded_device_classes'):
            self.assertNotIn(fragment, source)

    def test_all_profiles_use_the_selected_distribution_symbol(self):
        observed = {}
        provenance = json.loads((payload.ROOT / 'Packaging/DistributionIcons/provenance.json').read_text())['icons']
        for distribution, layout in [('fedora', 'fedora'), ('arch', 'alarm'), ('nixos', 'nixos'), ('omarchy', 'alarm'),
                                     ('debian', 'debian'), ('ubuntu', 'ubuntu')]:
            desktops = ('hyprland',) if distribution == 'omarchy' else (('gnome', 'minimal') if distribution == 'ubuntu' else ('kde', 'gnome', 'minimal'))
            for desktop in desktops:
                profile = distribution + '-' + desktop
                self.image.update(installation_profile=profile, layout_kind=layout + '-btrfs-v1')
                (self.bundle / 'image.json').write_text(json.dumps(self.image))
                output = self.root / profile
                payload.assemble(self.bundle, self.app, output, release_id="fixture")
                metadata = json.loads((output / ('installer-data-' + profile + '.json')).read_text())['os_list'][0]
                with zipfile.ZipFile(output / metadata['package']) as archive:
                    icon = archive.read(metadata['icon'])
                self.assertEqual(icon[:4], b'icns')
                self.assertEqual(int.from_bytes(icon[4:8], 'big'), len(icon))
                # The distribution's own logo, or the Aurora mark when it has none.
                name, = [key for key, record in provenance.items() if distribution in record['used_by']]
                self.assertEqual(name, distribution if distribution != 'ubuntu' else 'aurora')
                self.assertEqual(hashlib.sha256(icon).hexdigest(), provenance[name]['sha256'])
                self.assertEqual(len(icon), provenance[name]['bytes'])
                self.assertEqual(icon, payload.distribution_icon_path(distribution).read_bytes())
                if distribution in observed:
                    self.assertEqual(icon, observed[distribution])
                observed[distribution] = icon
        # Each distribution with a logo shows its own; only Ubuntu falls back.
        self.assertEqual(set(provenance), {'aurora', 'fedora', 'arch', 'nixos', 'omarchy', 'debian'})
        self.assertEqual(len(set(observed.values())), 6)
        self.assertEqual(observed['ubuntu'], payload.AURORA_ICON.read_bytes())
        for name, record in provenance.items():
            data = (payload.ROOT / 'Packaging/DistributionIcons' / (name + '.icns')).read_bytes()
            self.assertEqual(hashlib.sha256(data).hexdigest(), record['sha256'], name)

    def test_a_distribution_without_its_own_icon_shows_the_aurora_mark(self):
        self.assertEqual(payload.distribution_icon_path('ubuntu'), payload.AURORA_ICON)
        self.assertEqual(payload.distribution_icon_path('future'), payload.AURORA_ICON)
        self.assertEqual(payload.distribution_icon_path('fedora'),
                         payload.ROOT / 'Packaging/DistributionIcons/fedora.icns')

    def test_debian_profiles_require_the_debian_layout(self):
        for layout in ('alarm-btrfs-v1', 'fedora-btrfs-v1', 'debian-ext4-v1'):
            self.image.update(installation_profile='debian-kde', layout_kind=layout)
            (self.bundle / 'image.json').write_text(json.dumps(self.image))
            with self.assertRaisesRegex(ValueError, 'incompatible filesystem layout'):
                payload.assemble(self.bundle, self.app, self.root / layout, release_id='fixture')
        self.image.update(installation_profile='debian-hyprland', layout_kind='debian-btrfs-v1')
        (self.bundle / 'image.json').write_text(json.dumps(self.image))
        with self.assertRaisesRegex(ValueError, 'unknown installation profile'):
            payload.assemble(self.bundle, self.app, self.root / 'hyprland', release_id='fixture')
        self.image.update(installation_profile='debian-gnome', layout_kind='debian-btrfs-v1')
        (self.bundle / 'image.json').write_text(json.dumps(self.image))
        output = self.root / 'debian-gnome'
        payload.assemble(self.bundle, self.app, output, release_id='fixture')
        metadata = json.loads((output / 'installer-data-debian-gnome.json').read_text())['os_list'][0]
        self.assertEqual(metadata['default_os_name'], 'Aurora, based on Debian testing')
        self.assertEqual(metadata['name'], 'Aurora, based on Debian testing (gnome)')
        self.assertEqual(metadata['layout_kind'], 'debian-btrfs-v1')

    def test_ubuntu_profiles_require_the_ubuntu_layout(self):
        for layout in ('debian-btrfs-v1', 'alarm-btrfs-v1', 'ubuntu-ext4-v1'):
            self.image.update(installation_profile='ubuntu-gnome', layout_kind=layout)
            (self.bundle / 'image.json').write_text(json.dumps(self.image))
            with self.assertRaisesRegex(ValueError, 'incompatible filesystem layout'):
                payload.assemble(self.bundle, self.app, self.root / layout, release_id='fixture')
        for profile in ('ubuntu-kde', 'ubuntu-hyprland'):
            self.image.update(installation_profile=profile, layout_kind='ubuntu-btrfs-v1')
            (self.bundle / 'image.json').write_text(json.dumps(self.image))
            with self.assertRaisesRegex(ValueError, 'unknown installation profile'):
                payload.assemble(self.bundle, self.app, self.root / profile, release_id='fixture')
        self.image.update(installation_profile='ubuntu-minimal', layout_kind='ubuntu-btrfs-v1')
        (self.bundle / 'image.json').write_text(json.dumps(self.image))
        output = self.root / 'ubuntu-minimal'
        payload.assemble(self.bundle, self.app, output, release_id='fixture')
        metadata = json.loads((output / 'installer-data-ubuntu-minimal.json').read_text())['os_list'][0]
        self.assertEqual(metadata['default_os_name'], 'Aurora, based on Ubuntu 26.04')
        self.assertEqual(metadata['name'], 'Aurora, based on Ubuntu 26.04 (minimal)')
        self.assertEqual(metadata['layout_kind'], 'ubuntu-btrfs-v1')

    def test_resume_rejects_an_icon_from_another_distribution(self):
        from unittest.mock import patch
        output = self.root / 'output'
        payload.assemble(self.bundle, self.app, output, release_id="fixture")
        other = self.root / 'other.icns'
        other.write_bytes(b'icns' + (16).to_bytes(4, 'big') + b'not-aurora')
        with patch.dict(payload.DISTRIBUTION_ICONS, fedora=other):
            with self.assertRaisesRegex(ValueError, 'content differs: aurora-volume.icns'):
                payload.assemble(self.bundle, self.app, output, reuse_payload=True, release_id="fixture")

    def test_source_corruption_is_rejected_before_archive_creation(self):
        (self.bundle / 'root.img').write_bytes(b'corrupt')
        with self.assertRaisesRegex(ValueError, 'image identity mismatch'):
            payload.assemble(self.bundle, self.app, self.root / 'output')
        self.assertFalse((self.root / 'output').exists())

    def test_resume_verifies_every_existing_member_against_inputs(self):
        output = self.root / 'output'; payload.assemble(self.bundle, self.app, output, release_id="fixture")
        path = output / 'fedora-kde-fixture.zip'
        with zipfile.ZipFile(path) as archive:
            files = {name: archive.read(name) for name in archive.namelist()}
        files['root.img'] = b'x' * len(files['root.img'])
        with zipfile.ZipFile(path, 'w') as archive:
            for name, data in files.items(): archive.writestr(name, data)
        with self.assertRaisesRegex(ValueError, 'content differs: root.img'):
            payload.assemble(self.bundle, self.app, output, reuse_payload=True, release_id="fixture")

if __name__ == '__main__': unittest.main()
