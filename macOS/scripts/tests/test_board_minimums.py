"""Sealed board and chip minimums never exceed each Mac's first Apple release."""
import importlib.util
import json
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
POLICY_SOURCE = ROOT / 'Sources/AuroraAppleInstaller/NativeInspectionPolicySource.swift'
LAUNCH_BUILDS = ROOT / 'scripts/board-launch-builds.json'
QUALIFICATION = ROOT / 'scripts/firmware-qualification.json'
RESTORE_FIRMWARE = ROOT / 'scripts/restore-image-firmware.json'
SUPPORTED = ROOT / 'scripts/supported-models.json'
spec = importlib.util.spec_from_file_location(
    'distribution_payload', ROOT / 'scripts/assemble-distribution-payload.py')
payload = importlib.util.module_from_spec(spec)
spec.loader.exec_module(payload)

BUILD = re.compile(r'^[0-9]{2}[A-Z][0-9]{1,5}[a-z]?$')
CHIP = re.compile(r'^0x[0-9a-f]{4}$')
BOARD_ID = re.compile(r'^0x[0-9a-f]{2}$')
DIGEST = re.compile(r'^sha256:[0-9a-f]{64}$')
VERSION = re.compile(r'^[0-9]+(\.[0-9]+){1,2}$')
APPLE_CDN = 'https://updates.cdn-apple.com/'


def version_key(value):
    return tuple(int(part) for part in value.split('.'))


def sealed_policy():
    text = POLICY_SOURCE.read_text()
    start = text.index('#"""') + len('#"""')
    end = text.index('"""#', start)
    return json.loads(text[start:end])


class BoardLaunchMinimumTests(unittest.TestCase):
    def setUp(self):
        self.policy = sealed_policy()
        self.record = json.loads(LAUNCH_BUILDS.read_text())
        self.boards = self.record['boards']

    def test_launch_record_covers_every_supported_board(self):
        self.assertEqual(self.record['schema_version'], 1)
        manifest = json.loads(SUPPORTED.read_text())
        supported = {identifier.removeprefix('apple,') for identifier in manifest['supported']}
        self.assertEqual(len(self.boards), 65)
        self.assertEqual(set(self.boards), set(self.policy['devices']))
        self.assertEqual(set(self.boards), supported)
        for board, info in self.boards.items():
            self.assertEqual(info['board_config'].lower(), board + 'ap', board)
            self.assertRegex(info['chip_id'], CHIP, board)
            self.assertRegex(info['board_id'], BOARD_ID, board)
            self.assertRegex(info['first_restore_version'], VERSION, board)
            self.assertRegex(info['first_restore_build'], BUILD, board)
            self.assertTrue(info['first_restore_url'].startswith(APPLE_CDN), board)
            self.assertTrue(
                info['first_restore_url'].endswith('_' + info['first_restore_build'] + '_Restore.ipsw'),
                board,
            )
            self.assertRegex(info['first_restore_manifest_sha256'], DIGEST, board)
            self.assertRegex(info['sucatalog_min_version'], VERSION, board)
            self.assertRegex(info['sucatalog_min_build'], BUILD, board)
            self.assertRegex(info['first_supported_version'], VERSION, board)
            self.assertRegex(info['first_supported_build'], BUILD, board)
            expected_min = min(
                (info['first_restore_version'], info['sucatalog_min_version']),
                key=version_key,
            )
            self.assertEqual(info['first_supported_version'], expected_min, board)

    def test_no_board_minimum_exceeds_its_first_supported_apple_build(self):
        for board, info in self.boards.items():
            device = self.policy['devices'][board]
            chip_decimal = str(int(info['chip_id'], 16))
            self.assertIn(chip_decimal, self.policy['chipMinimum'], board)
            chip_min = self.policy['chipMinimum'][chip_decimal]
            launch = info['first_supported_version']
            for label, bound in (
                ('first_supported_version', launch),
                ('first_restore_version', info['first_restore_version']),
                ('sucatalog_min_version', info['sucatalog_min_version']),
            ):
                self.assertLessEqual(
                    version_key(device['minimum']), version_key(bound),
                    f'{board}: device minimum {device["minimum"]} exceeds {label} {bound}')
                self.assertLessEqual(
                    version_key(chip_min), version_key(bound),
                    f'{board}: chipMinimum[{chip_decimal}] {chip_min} exceeds {label} {bound}')
            effective = max((chip_min, device['minimum']), key=version_key)
            self.assertLessEqual(
                version_key(effective), version_key(launch),
                f'{board}: effective hardware minimum {effective} exceeds launch {launch}')
            if 'defaultMinimum' in device:
                self.assertGreater(
                    version_key(device['defaultMinimum']), version_key(effective),
                    f'{board}: defaultMinimum {device["defaultMinimum"]} not above {effective}')

    def test_chip_minimums_never_exceed_earliest_board_on_each_chip(self):
        earliest_by_chip = {}
        for info in self.boards.values():
            chip_decimal = str(int(info['chip_id'], 16))
            launch = info['first_supported_version']
            prev = earliest_by_chip.get(chip_decimal)
            if prev is None or version_key(launch) < version_key(prev):
                earliest_by_chip[chip_decimal] = launch
        self.assertEqual(set(earliest_by_chip), set(self.policy['chipMinimum']))
        for chip_decimal, earliest in earliest_by_chip.items():
            chip_min = self.policy['chipMinimum'][chip_decimal]
            self.assertLessEqual(
                version_key(chip_min), version_key(earliest),
                f'chip {chip_decimal}: minimum {chip_min} exceeds earliest board {earliest}')

    def test_identities_agree_with_firmware_qualification_and_restore_records(self):
        qualification = json.loads(QUALIFICATION.read_text())
        for pin in qualification['pins'].values():
            for board, proof in pin.get('experimental_boards', {}).items():
                self.assertEqual(
                    self.boards[board]['chip_id'], proof['manifest_identity']['chip_id'], board)
                self.assertEqual(
                    self.boards[board]['board_id'], proof['manifest_identity']['board_id'], board)
        restore = json.loads(RESTORE_FIRMWARE.read_text())
        for image in restore['images']:
            for board, ident in image['identities'].items():
                if board in self.boards:
                    self.assertEqual(
                        self.boards[board]['chip_id'], ident['chip_id'].lower(), board)

    def test_the_payload_qualifies_every_stub_the_policy_names_for_a_board(self):
        # The installer refuses a stub version that the payload's own list leaves out.
        qualified = payload.qualified_machines(json.loads(SUPPORTED.read_text())['supported'])
        self.assertEqual(set(qualified), {board + 'ap' for board in self.boards})
        for entry in self.policy['firmware']:
            for board in entry.get('models') or ():
                self.assertIn(entry['version'], qualified[board + 'ap'], board)

    def test_j616s_allows_26_6_2_override_while_keeping_27_2_default(self):
        j616s = self.policy['devices']['j616s']
        self.assertEqual(j616s['minimum'], '15.1')
        self.assertEqual(j616s['defaultMinimum'], '27.2')
        self.assertEqual(self.policy['chipMinimum'][str(0x6040)], '15.1')

    def test_m3_ventura_boards_allow_13_7_8_from_live_catalog(self):
        self.assertEqual(self.policy['chipMinimum'][str(0x8122)], '13.7.8')
        for board in ('j433', 'j434', 'j504'):
            device = self.policy['devices'][board]
            self.assertEqual(device['minimum'], '13.7.8', board)
            self.assertEqual(device['defaultMinimum'], '14.8.3', board)


if __name__ == '__main__':
    unittest.main()
