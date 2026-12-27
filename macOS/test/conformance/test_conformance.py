"""Offline checks of the conformance harness: fixture privacy, mode derivation,
Stage 2 parsing and the plan and verdict rules. No network, no Swift build."""
import gzip
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import re
import struct
import tempfile
import unittest
import zipfile
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('conformance', HERE / 'conformance.py')
conformance = importlib.util.module_from_spec(spec)
spec.loader.exec_module(conformance)
CONSTRAINTS = json.loads((HERE / 'fixtures/constraints.json').read_text())
MACHINES = {p.stem: json.loads(p.read_text()) for p in (HERE / 'fixtures/machines').glob('*.json')}


def fdt(compatible):
    strings = b'compatible\0'
    value = compatible.encode() + b'\0'
    value += b'\0' * (-len(value) % 4)
    body = struct.pack('>I', 1) + b'\0\0\0\0' + struct.pack('>III', 3, len(compatible) + 1, 0) + value
    body += struct.pack('>II', 2, 9)
    header_size = 40
    total = header_size + len(body) + len(strings)
    header = struct.pack('>IIIIIIIIII', 0xd00dfeed, total, header_size, header_size + len(body), 0, 17, 16, 0,
                         len(strings), len(body))
    return header + body + strings


class EnrollmentTests(unittest.TestCase):
    SELECTION = (HERE.parent.parent / 'Recovery/Sources/BootSelection.swift').read_text()
    MACHO = {'stage1_mode': 'macho', 'stage2_path': 'm1n1/boot-ctxr.bin'}
    STANDARD = {'stage1_mode': 'macho-standard', 'stage2_path': 'm1n1/boot.bin'}
    RAW = {'stage1_mode': 'raw', 'stage2_path': 'm1n1/boot.bin'}

    def test_a_window_chip_expects_the_padded_compressed_path(self):
        ok, how = conformance.enrollment_check(self.SELECTION, True, [self.MACHO])
        self.assertTrue(ok)
        self.assertIn('--compress', how)
        self.assertNotIn('--raw', how)
        for chain in (self.RAW, self.STANDARD, {'stage1_mode': 'macho', 'stage2_path': 'm1n1/boot.bin'}, {}):
            self.assertFalse(conformance.enrollment_check(self.SELECTION, True, [self.MACHO, chain])[0], chain)
        self.assertFalse(conformance.enrollment_check(self.SELECTION.replace('--compress', ''), True, [self.MACHO])[0])

    def test_other_chips_expect_the_unpadded_mach_o_object(self):
        ok, how = conformance.enrollment_check(self.SELECTION, False, [self.STANDARD, {}])
        self.assertTrue(ok)
        self.assertNotIn('--raw', how)
        self.assertNotIn('--compress', how)
        for chain in (self.RAW, self.MACHO):
            self.assertFalse(conformance.enrollment_check(self.SELECTION, False, [chain])[0], chain)

    def test_any_raw_enrollment_fails_every_chip(self):
        self.assertNotIn('"--raw"', self.SELECTION)
        raw = self.SELECTION.replace(
            'var arguments = ["configure-boot", "-c", stage1, "-v", volume]',
            'var arguments = ["configure-boot", "-c", stage1, "-v", volume, "--raw"]')
        self.assertNotEqual(raw, self.SELECTION)
        for window, chain in ((True, self.MACHO), (False, self.STANDARD)):
            self.assertFalse(conformance.enrollment_check(raw, window, [chain])[0])

    def confined(self, chain, stage2=None):
        machine = {'device_identifier': 'apple,j700'}
        dry = {d: {'boot_chain': chain} for d in conformance.DESKTOPS}
        profiles = {d: {'payload': {'confined_stage2': stage2 or {}}} for d in conformance.DESKTOPS}
        return {c['check']: c for c in conformance.confined_stage2_checks(machine, dry, profiles, ['1.0.0b6'])}

    def test_a_payload_without_it_fails_only_the_published_scope(self):
        checks = self.confined({'confined_stage2_missing': True, 'esp_layout': {}})
        self.assertIsNone(checks['confined stage2']['ok'])
        self.assertIn('not present', checks['confined stage2']['detail'])
        self.assertFalse(checks['published confined stage2']['ok'])
        self.assertEqual(checks['published confined stage2']['scope'], 'published')
        # Not a failure at the pin, and not a pass either: nothing was read.
        self.assertEqual(conformance.verdict(list(checks.values()), True), 'UNTESTED-ON-HW')
        self.assertEqual(conformance.verdict(list(checks.values())), 'FAIL')

    def test_a_payload_with_it_is_checked_like_a_board_stage_two(self):
        layout = {'esp/m1n1/boot-ctxr-j700.bin': 'm1n1/boot-ctxr.bin'}
        good = {'device_trees': [{'compatible': 'apple,j700'}], 'u_boot': '2026.07',
                'versions': ['##aura_ver##1.0.0b6']}
        chain = {'confined_stage2_missing': False, 'esp_layout': layout}
        checks = self.confined(chain, {'esp/m1n1/boot-ctxr-j700.bin': good})
        self.assertTrue(checks['confined stage2']['ok'])
        self.assertTrue(checks['published confined stage2']['ok'])
        other = dict(good, device_trees=[{'compatible': 'apple,j700'}, {'compatible': 'apple,j413'}])
        self.assertFalse(self.confined(chain, {'esp/m1n1/boot-ctxr-j700.bin': other})['confined stage2']['ok'])
        self.assertFalse(self.confined(chain)['confined stage2']['ok'])
        self.assertTrue(conformance.CONFINED_MEMBER.fullmatch('esp/m1n1/boot-ctxr.bin'))
        self.assertFalse(conformance.CONFINED_MEMBER.fullmatch('esp/m1n1/boot-j700.bin'))


class FixtureTests(unittest.TestCase):
    def test_fixtures_are_scrubbed(self):
        for name, machine in MACHINES.items():
            text = json.dumps(machine)
            for value in re.findall(r'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', text):
                self.assertTrue(value.startswith('00000000-0000-4000-8000-') or value in conformance.TYPE_NAMES,
                                '%s carries a real UUID' % name)
            for word in ('serial', 'ecid', 'unique-chip', 'mac-address'):
                self.assertNotIn(word, text.lower(), name)

    def test_every_fixture_chip_is_known(self):
        for machine in MACHINES.values():
            self.assertIn(machine['soc'], CONSTRAINTS['chip_ids'])

    def test_expected_cells_cover_the_default_matrix(self):
        expected = json.loads((HERE / 'fixtures/expected.json').read_text())['cells']
        keys = [f"{machine['name']}/{mode}/{distro}" for machine in MACHINES.values()
                for mode in conformance.MODES for distro in conformance.DISTROS]
        self.assertCountEqual(keys, expected.keys())

    def test_m3_max_dry_run_inputs(self):
        for board in ('j514c', 'j516c'):
            machine = MACHINES[board + '-synthetic']
            for mode in ('fresh', 'side-by-side'):
                with self.subTest(board=board, mode=mode):
                    request = conformance.swift_machine(machine, mode, CONSTRAINTS)
                    self.assertEqual(request['deviceIdentifier'], 'apple,' + board)
                    self.assertEqual(request['hardware']['chipID'], 0x6031)
                    self.assertEqual(request['hardware']['macOSVersion'], '27.2')

    def test_fresh_mode_keeps_only_macos(self):
        for name, machine in MACHINES.items():
            if not machine['disk']:
                continue
            fresh = conformance.swift_machine(machine, 'fresh', CONSTRAINTS)
            kinds = [p['type'] for p in fresh['snapshot']['partitions']]
            # The M1 Pro's disk has no recoveryOS container: its Linux root runs to the end.
            captured = {conformance.TYPE_NAMES[p['type']] for p in machine['disk']['partitions']}
            want = ['Apple_APFS_ISC', 'Apple_APFS'] + ['Apple_APFS_Recovery'] * ('Apple_APFS_Recovery' in captured)
            self.assertEqual(sorted(kinds), sorted(want), name)
            kept = conformance.swift_machine(machine, 'side-by-side', CONSTRAINTS)
            self.assertEqual(len(kept['snapshot']['partitions']), len(machine['disk']['partitions']))
            systems = [s for c in kept['containers'] for s in c['systems']]
            self.assertEqual(len([s for s in systems if not s['stub']]), 1, name)

    def test_identity_only_fixture_gets_a_synthetic_disk(self):
        machine = dict(MACHINES['m1pro'], disk=None)
        result = conformance.swift_machine(machine, 'fresh', CONSTRAINTS)
        self.assertEqual(result['hardware']['chipID'], 0x6000)
        self.assertEqual(result['snapshot']['partitions'][1]['type'], 'Apple_APFS')

    def test_j773g_identity_only_profile_resolves_the_t8132_chip(self):
        machine = {
            'device_identifier': 'apple,j773g',
            'soc': 't8132',
            'firmware': {'system_iboot': 'mBoot-18000.161.10', 'system_os': '27.0'},
            'disk': None,
        }
        result = conformance.swift_machine(machine, 'fresh', CONSTRAINTS)
        self.assertEqual(result['deviceIdentifier'], 'apple,j773g')
        self.assertEqual(result['hardware']['chipID'], 0x8132)
        self.assertEqual(result['snapshot']['partitions'][1]['type'], 'Apple_APFS')


class Stage2Tests(unittest.TestCase):
    def test_uefi_archive_checks_distinct_boards(self):
        uboot = bytearray(0x100)
        uboot[0x38:0x3c] = b'ARM\x64'
        uboot += b'U-Boot 2026.07'
        aura = b'##aura_ver##1.0.0b21\0STACKBOT'
        trees = fdt('apple,j514c') * 2 + fdt('apple,j516c')

        def archive(data):
            result = io.BytesIO()
            with zipfile.ZipFile(result, 'w') as z:
                z.writestr('esp/m1n1/boot.bin', data)
            return result

        blob = aura + trees + gzip.compress(bytes(uboot))
        models = ['apple,j514c', 'apple,j516c']
        conformance.check_uefi_archive(archive(blob), models)
        with self.assertRaisesRegex(ValueError, 'apple,k114s'):
            conformance.check_uefi_archive(archive(blob), models + ['apple,k114s'])
        with self.assertRaisesRegex(ValueError, 'U-Boot'):
            conformance.check_uefi_archive(archive(aura + trees), models)
        with self.assertRaisesRegex(ValueError, 'Aura'):
            conformance.check_uefi_archive(archive(blob.replace(b'aura_ver', b'no_label')), models)

    def test_uefi_archive_requires_the_whole_compressed_member(self):
        aura = b'##aura_ver##1.0.0b21\0STACKBOT'
        tree = gzip.compress(fdt('apple,j514c'))
        uboot = gzip.compress(bytes(0x38) + b'ARM\x64U-Boot 2026.07')

        def verify(data):
            stream = io.BytesIO()
            with zipfile.ZipFile(stream, 'w') as archive:
                archive.writestr('esp/m1n1/boot.bin', data)
            conformance.check_uefi_archive(stream, ['apple,j514c'])

        verify(aura + tree + uboot)
        with self.assertRaisesRegex(ValueError, 'STACKBOT'):
            verify(tree + uboot)
        with self.assertRaisesRegex(ValueError, 'gzip'):
            verify(aura + tree + uboot[:-1] + bytes([uboot[-1] ^ 1]))
        for missing in range(1, 9):
            with self.subTest(missing=missing), self.assertRaisesRegex(ValueError, 'gzip'):
                verify(aura + tree + uboot[:-missing])

    def test_stage2_rejects_incomplete_device_trees(self):
        aura = b'##aura_ver##1.0.0b21\0STACKBOT'
        tree = fdt('apple,j514c')
        for data in (tree[:-1], gzip.compress(tree[:-1]), tree[:4] + bytes(4)):
            with self.subTest(length=len(data)), self.assertRaisesRegex(ValueError, 'device tree'):
                conformance.stage2_contents(aura + data)

    def test_stage2_rejects_property_outside_structure(self):
        aura = b'##aura_ver##1.0.0b21\0STACKBOT'
        tree = fdt('apple,j514c')
        # The first property starts at offset 48, its value at 60.
        end = int.from_bytes(tree[12:16], 'big')
        for bad in (tree[:52] + struct.pack('>I', end - 60) + tree[56:],
                    tree[:52] + struct.pack('>I', end - 60 + 1) + tree[56:],
                    tree[:52] + struct.pack('>I', 4096) + tree[56:],
                    tree[:36] + struct.pack('>I', 16) + tree[40:]):
            for data in (bad, gzip.compress(bad)):
                with self.subTest(size=len(data)), self.assertRaisesRegex(ValueError, 'device tree'):
                    conformance.stage2_contents(aura + data)

    def test_stage2_bounds_property_names_by_the_strings_block(self):
        aura = b'##aura_ver##1.0.0b21\0STACKBOT'
        tree = fdt('apple,j514c')

        def field(offset, value):
            return tree[:offset] + struct.pack('>I', value) + tree[offset + 4:]

        for bad in (field(32, 10), field(32, 4096), field(56, 11), field(36, 41)):
            for data in (bad, gzip.compress(bad)):
                with self.subTest(size=len(data)), self.assertRaisesRegex(ValueError, 'device tree'):
                    conformance.stage2_contents(aura + data)
        # Version 16 has no structure block size field.
        older = field(20, 16)
        older = older[:36] + bytes(4) + older[40:]
        self.assertEqual(conformance.stage2_contents(aura + older), conformance.stage2_contents(aura + tree))

    def test_stage2_preserves_the_full_uboot_build_label(self):
        for label in ('2026.07-aurora-src.20261223153824-ge42101402032',
                      '2026.07-aurora-src.20261223153824-g123456789abc+RC_1'):
            with self.subTest(label=label):
                image = bytes(0x38) + b'ARM\x64U-Boot ' + label.encode() + b'\0'
                contents = conformance.stage2_contents(b'STACKBOT' + gzip.compress(image))
                self.assertEqual(contents['u_boot'], label)

    def test_reads_device_trees_uboot_and_version(self):
        uboot = bytearray(0x100)
        uboot[0x38:0x3c] = b'ARM\x64'
        uboot += b'U-Boot 2026.07-g2409ad5a25f8 (Oct 29 2026)'
        blob = b'##aura_ver##1.0.0b1\0' + b'\0' * 12 + b'STACKBOT' + fdt('apple,j413') + gzip.compress(bytes(uboot))
        contents = conformance.stage2_contents(blob)
        self.assertEqual(contents['versions'], ['##aura_ver##1.0.0b1'])
        self.assertEqual(contents['device_trees'], [{'compatible': 'apple,j413'}])
        self.assertEqual(contents['u_boot'], '2026.07-g2409ad5a25f8')


class RuleTests(unittest.TestCase):
    def test_known_plan_failure_does_not_hide_other_at_pin_failures(self):
        expected = {'cells': {'mac/fresh/arch': {'verdict': 'FAIL', 'failing': ['plan']}}}
        plan = conformance.check('plan', False, '')
        other = conformance.check('supported', False, '')
        published = conformance.check('image', False, '', scope='published')
        distro = conformance.check('branch pins', False, '', scope='distro')

        def compare(checks, strict=False):
            cell = dict(machine='mac', mode='fresh', distro='arch', checks=checks,
                        at_pin=conformance.verdict(checks, at_pin=True, strict_distro=strict))
            return conformance.compare_expected([cell], expected, strict_distro=strict)

        with mock.patch('sys.stderr', new_callable=io.StringIO) as errors:
            self.assertEqual(compare([plan, published, distro]), 0)
            self.assertEqual(compare([plan, published], strict=True), 0)
            self.assertEqual(compare([plan, other]), 1)
            self.assertEqual(compare([other]), 1)
            self.assertEqual(compare([plan, distro], strict=True), 1)
            self.assertEqual(errors.getvalue().count('mac/fresh/arch: new failing checks: supported'), 2)
            self.assertIn('new failing checks: branch pins', errors.getvalue())


    def test_published_checks_do_not_change_the_at_pin_verdict(self):
        checks = [conformance.check('stage1', True, ''),
                  conformance.check('published stage1', False, '', scope='published')]
        self.assertEqual(conformance.verdict(checks), 'FAIL')
        self.assertEqual(conformance.verdict(checks, at_pin=True), 'PASS')
        checks.append(conformance.check('1tr', True, '', 'run it'))
        self.assertEqual(conformance.verdict(checks, at_pin=True), 'UNTESTED-ON-HW')

    def test_distro_pin_checks_fail_at_pin_only_when_strict(self):
        checks = [conformance.check('stage1', True, ''),
                  conformance.check('branch pins', False, 'aura 56299352d9f4, pin 3ff778945672', scope='distro'),
                  conformance.check('distro parity', False, 'aura lag', scope='distro'),
                  conformance.check('published stage1', False, '', scope='published')]
        self.assertEqual(conformance.verdict(checks), 'FAIL')
        self.assertEqual(conformance.verdict(checks, at_pin=True), 'PASS')
        self.assertEqual(conformance.verdict(checks, at_pin=True, strict_distro=True), 'FAIL')
        # Published-only failures stay out of at-pin even under strict_distro.
        published_only = [conformance.check('stage1', True, ''),
                          conformance.check('published stage1', False, '', scope='published')]
        self.assertEqual(conformance.verdict(published_only, at_pin=True, strict_distro=True), 'PASS')

    def boot_fixture(self):
        machine = MACHINES['neo']
        board = 'j700ap'
        pin_aura = '3ff77894567239362a116e7fcbb214c55dccf5a4'
        pin_uboot = '250385f8c8aa0000000000000000000000000000'
        dry_entry = {
            'supported': True,
            'firmware': {'version': '26.6.2', 'stub_bytes': 1, 'source_url': 'https://example.invalid/ipsw'},
            'uses_execute_window': False,
            'boot_chain': {
                'stage1_member': 'esp/aurora/stage1.bin',
                'stage1_bytes': 1638400,
                'stage1_mode': 'macho-standard',
                'stage2_path': 'm1n1/boot.bin',
                'esp_layout': {'esp/m1n1/boot-j700.bin': 'm1n1/boot.bin'},
            },
            'one_true_recovery_boot_policy': ['-nca'],
            'candidates': [],
        }
        dry = {d: dry_entry for d in conformance.DESKTOPS}
        payload = {
            'stage1_versions': ['##aura_ver##1.0.0b14-g3ff77894'],
            'stage2': {board: {'device_trees': [{'compatible': 'apple,j700'}], 'u_boot': '2026.07',
                               'versions': ['##aura_ver##1.0.0b14-g3ff77894']}},
            'confined_stage2': {},
            'public': {'https://example.invalid/p.zip': True},
            'digest': {'ok': True, 'detail': 'ok'},
        }
        context = {
            'pins': {'aura': pin_aura, 'u_boot': pin_uboot, 'aura_label': '1.0.0b14-g3ff77894',
                     'aura_labels': ['1.0.0b14-g3ff77894'], 'stage1_bytes': 1638400},
            'constraints': CONSTRAINTS,
            'profiles': {'arch': {d: {'enabled': {'apple,j700'}, 'verified': True, 'payload': payload}
                                  for d in conformance.DESKTOPS}},
            'branches': {'arch': {'aura': '56299352d9f4e4569de188700ead26544a2b37b4', 'u_boot': pin_uboot}},
            'parity': {'lagging': {'arch': 'aura 56299352d9f4 is 95 commits behind fedora 5a244b5bcbaf'}},
            'kernels': {'arch': {'commit': '9125b3147583', 'has_board': {'apple,j700': True}, 'ok': True,
                                 'detail': 'kernel 9125b3147583 has %(board)s'}},
            'stage1_caution': {},
        }
        for profile in context['profiles']['arch'].values():
            profile['sources'] = {'aura': pin_aura, 'u_boot': pin_uboot}
        return machine, dry, context

    def test_independent_checkout_requires_an_immutable_aura_ref(self):
        gitlink, commit = '1' * 40, '2' * 40
        workflow = ('- uses: actions/checkout@v5\n  with:\n    repository: aurora-silicon/aura\n'
                    '    persist-credentials: false\n    ref: %s\n    path: aura-stage2\n' % commit)
        self.assertEqual(conformance.stage2_pin('', gitlink), gitlink)
        self.assertEqual(conformance.stage2_pin(workflow, gitlink), commit)
        for bad in (workflow.replace(commit, 'main'), workflow.replace('silicon/aura', 'silicon/other'),
                    workflow.replace('path: aura-stage2', 'path: other'), workflow * 2):
            with self.assertRaises(ValueError):
                conformance.stage2_pin(bad, gitlink)

    def test_published_pins_cover_every_desktop(self):
        for desktop in conformance.DESKTOPS:
            for field in ('aura_stage1', 'aura', 'u_boot', None):
                with self.subTest(desktop=desktop, field=field):
                    machine, dry, context = self.boot_fixture()
                    profile = context['profiles']['arch'][desktop]
                    if field:
                        profile['sources'][field] = 'bad'
                    else:
                        profile['sources'] = None
                    checks = conformance.evaluate(machine, 'fresh', 'arch', dry, context)
                    result = next(c for c in checks if c['check'] == 'published image pins')
                    self.assertFalse(result['ok'])
                    self.assertIn(desktop, result['detail'])
                    self.assertNotIn(result, conformance.at_pin_checks(checks, True))

    def test_distinct_stage_pins(self):
        machine, dry, context = self.boot_fixture()
        pins = context['pins']
        stage2 = 'ab12cd34' * 5
        pins.update(aura_stage2=stage2, aura_stage2_labels=['1.0.0b14-gab12cd34'])
        sources = conformance.distro_sources_from({
            'aura': {'commit': stage2, 'extra_sources': {'aura-stage1': {'commit': pins['aura']}}},
            'uboot-aurora': {'commit': pins['u_boot']},
        })
        for profile in context['profiles']['arch'].values():
            profile['sources'] = sources
        context['branches']['arch'] = dict(sources)
        payload = next(iter(context['profiles']['arch'].values()))['payload']
        normal = payload['stage2']['j700ap']
        normal['versions'] = ['##aura_ver##1.0.0b14-gab12cd34']
        member = 'esp/m1n1/boot-ctxr-j700.bin'
        payload['confined_stage2'][member] = dict(normal)
        entry = next(iter(dry.values()))
        entry['uses_execute_window'] = True
        entry['boot_chain']['esp_layout'][member] = conformance.CONFINED_STAGE2
        entry['boot_chain'].update(stage1_mode='macho', stage2_path=conformance.CONFINED_STAGE2)

        def results():
            return {c['check']: c['ok'] for c in conformance.evaluate(machine, 'fresh', 'arch', dry, context)}

        checks = results()
        for key in ('published stage1', 'published stage2', 'published confined stage2',
                    'published image pins', 'branch pins'):
            with self.subTest(check=key):
                self.assertTrue(checks[key])
        normal['versions'], payload['stage1_versions'] = payload['stage1_versions'], normal['versions']
        sources['aura_stage1'] = stage2
        context['branches']['arch']['aura'] = pins['aura']
        checks = results()
        self.assertFalse(checks['published stage1'])
        self.assertFalse(checks['published stage2'])
        self.assertTrue(checks['published confined stage2'])
        self.assertFalse(checks['published image pins'])
        self.assertFalse(checks['branch pins'])
        payload['confined_stage2'][member]['versions'] = normal['versions']
        self.assertFalse(results()['published confined stage2'])

    def test_implicit_and_explicit_stage1_sources(self):
        commit = 'ab12cd34' * 5
        src = {'aura': {'commit': commit}}
        self.assertEqual(conformance.distro_sources_from(src)['aura_stage1'], commit)
        src['aura']['extra_sources'] = {'aura-stage1': {}}
        self.assertIsNone(conformance.distro_sources_from(src)['aura_stage1'])

    def test_evaluate_marks_branch_pins_and_distro_parity_with_distro_scope(self):
        machine, dry, context = self.boot_fixture()
        checks = {c['check']: c for c in conformance.evaluate(machine, 'fresh', 'arch', dry, context)}
        self.assertFalse(checks['branch pins']['ok'])
        self.assertEqual(checks['branch pins']['scope'], 'distro')
        self.assertFalse(checks['distro parity']['ok'])
        self.assertEqual(checks['distro parity']['scope'], 'distro')
        self.assertTrue(checks['published image pins']['ok'])
        self.assertEqual(checks['published image pins']['scope'], 'published')

    def test_missing_firmware_is_reported_for_any_desktop(self):
        machine, dry, context = self.boot_fixture()
        for desktop in dry:
            with self.subTest(desktop=desktop):
                refused = dict(dry[desktop], firmware=None, firmware_error='no match')
                checks = conformance.evaluate(machine, 'fresh', 'arch', {**dry, desktop: refused}, context)
                self.assertEqual(checks[-1]['check'], 'stub firmware')
                self.assertFalse(checks[-1]['ok'])
                self.assertIn(desktop + ': no stub firmware: no match', checks[-1]['detail'])

    def test_partition_plan_checks_each_desktop(self):
        machine, dry, context = self.boot_fixture()
        macos = conformance.macos_partition(machine['disk']['partitions'])
        start = macos['offset'] + macos['size']
        free = {'kind': 'free', 'source': 'gap', 'length_bytes': 40 << 30,
                'plan': {'offset_bytes': start, 'length_bytes': 30 << 30}}
        good = {d: dict(entry, candidates=[free]) for d, entry in dry.items()}

        def plan(results):
            checks = conformance.evaluate(machine, 'fresh', 'arch', results, context)
            return next(c for c in checks if c['check'] == 'plan')

        self.assertTrue(plan(good)['ok'])
        overlap = dict(free, plan=dict(free['plan'], offset_bytes=start - 4096))
        for desktop in good:
            for candidates in ([], [overlap], [{'kind': 'repair', 'plan': {}}]):
                with self.subTest(desktop=desktop, candidates=candidates):
                    result = plan({**good, desktop: dict(good[desktop], candidates=candidates)})
                    self.assertFalse(result['ok'])
                    self.assertIn(desktop, result['detail'])
                    reason = 'invalid extent' if candidates == [overlap] else 'no candidates'
                    self.assertEqual(result['failed_desktops'], {desktop: reason})

    def test_expected_refusal_only_covers_the_recorded_desktop_and_reason(self):
        expected = {'cells': {'mac/fresh/arch': {'verdict': 'FAIL', 'failing': ['plan'], 'no_plan': ['kde']}}}

        def compare(failures):
            plan = dict(conformance.check('plan', False, ''), failed_desktops=failures)
            cell = dict(machine='mac', mode='fresh', distro='arch', checks=[plan], at_pin='FAIL')
            return conformance.compare_expected([cell], expected)

        with mock.patch('sys.stderr', new_callable=io.StringIO):
            self.assertEqual(compare({'kde': 'no plan'}), 0)
            self.assertEqual(compare({'kde': 'no plan', 'gnome': 'no plan'}), 1)
            self.assertEqual(compare({'kde': 'invalid extent'}), 1)
            self.assertEqual(compare({}), 1)

    def test_each_planned_extent_must_fit_the_fixture_disk(self):
        machine = MACHINES['neo']
        disk = machine['disk']
        macos = conformance.macos_partition(disk['partitions'])
        end = macos['offset'] + macos['size']
        gib = 1 << 30

        def free(start, length, source):
            return dict(kind='free', source=source, length_bytes=length, offset_bytes=start,
                        plan=dict(offset_bytes=start, length_bytes=length))

        best = free(end, 40 * gib, 'gap')
        resize = dict(kind='resize', source='macOS', length_bytes=macos['size'],
                      minimum_container_bytes=macos['size'] - 20 * gib,
                      plan=dict(offset_bytes=end - 20 * gib, length_bytes=20 * gib))

        def check(*choices):
            return conformance.plan_check(machine, 'fresh', {'candidates': choices}, {'stub_bytes': gib})

        self.assertTrue(check(best, resize)['ok'])
        refused = dict(kind='resize', source='macOS', plan_error='refused')
        self.assertTrue(check(best, dict(refused, insufficient_space=True))['ok'])
        self.assertEqual(check(best, refused)['reason'], 'planner error')
        self.assertEqual(check(refused, best)['reason'], 'planner error')
        for bad in (free(end - 4096, 20 * gib, 'overlap'), free(disk['size'], 20 * gib, 'outside'),
                    dict(resize, minimum_container_bytes=resize['minimum_container_bytes'] + 4096),
                    dict(resize, plan=dict(resize['plan'], offset_bytes=end + 40 * gib))):
            for choices in ((best, bad), (bad, best)):
                with self.subTest(choices=choices):
                    result = check(*choices)
                    self.assertFalse(result['ok'])
                    self.assertIn(bad['source'], result['detail'])

    def test_plan_may_use_removed_space_only_in_fresh_mode(self):
        machine = MACHINES['neo']
        kept = next(p for p in machine['disk']['partitions'] if p['index'] == 3)
        free = dict(kind='free', source='gap', offset_bytes=kept['offset'], length_bytes=30 << 30,
                    plan=dict(offset_bytes=kept['offset'], length_bytes=30 << 30))
        result = {'candidates': [free]}
        firmware = {'stub_bytes': 1 << 30}
        self.assertTrue(conformance.plan_check(machine, 'fresh', result, firmware)['ok'])
        refusal = conformance.plan_check(machine, 'side-by-side', result, firmware)
        self.assertFalse(refusal['ok'])
        self.assertIn('overlaps kept partition 3', refusal['detail'])

    def test_plan_that_overlaps_a_kept_partition_fails(self):
        machine = MACHINES['m2']
        macos = conformance.macos_partition(machine['disk']['partitions'])
        firmware = {'stub_bytes': 2499805184}
        start = macos['offset'] + macos['size'] - 4096 * 256
        result = {'candidates': [{'kind': 'free', 'source': 'disk0s2', 'length_bytes': 30 << 30,
                                  'minimum_container_bytes': 0, 'minimum_install_bytes': 0,
                                  'plan': {'offset_bytes': start, 'length_bytes': 30 << 30, 'os_partitions': []}}]}
        self.assertFalse(conformance.plan_check(machine, 'fresh', result, firmware)['ok'])

    def test_only_typed_space_refusals_are_expected(self):
        machine = MACHINES['m2']
        refusal = dict(kind='resize', source='disk0s2', minimum_install_bytes=14 << 30,
                       plan_error='insufficientSpace(requiredBytes: 1, availableBytes: 0)')
        short = dict(refusal, insufficient_space=True)
        for error in (refusal, dict(refusal, insufficient_space=1), dict(refusal, plan_error='invalidRequestedLength')):
            for choices in ([error], [short, error], [error, short]):
                with self.subTest(choices=choices):
                    result = conformance.plan_check(machine, 'side-by-side', {'candidates': choices}, {'stub_bytes': 0})
                    self.assertEqual(result.get('reason'), 'planner error')
                    self.assertIn(error['plan_error'], result['detail'])

    def test_space_refusal_reports_the_shortfall(self):
        machine = MACHINES['m2']
        result = {'candidates': [{'kind': 'resize', 'source': 'disk0s2', 'length_bytes': 1, 'minimum_install_bytes':
                                  14 << 30, 'minimum_container_bytes': 0, 'plan_error': 'shortfall', 'insufficient_space': True}]}
        check = conformance.plan_check(machine, 'side-by-side', result, {'stub_bytes': 0})
        self.assertFalse(check['ok'])
        self.assertIn('free about', check['detail'])


class CautionTests(unittest.TestCase):
    """A stage1_caution board is warned, then goes ahead; any other board is never warned."""

    CAUTION = {'headline': conformance.EXPERIMENTAL_HEADLINE, 'reason': conformance.EXPERIMENTAL_NOTE,
               'link': conformance.EXPERIMENTAL_LINK,
               'acknowledgement': 'I have a current backup, and I approve this disk layout.',
               'acknowledgement_resize': 'I have a current backup, and I approve resizing the disk.',
               'acknowledgement_experimental': conformance.EXPERIMENTAL_ACKNOWLEDGEMENT}

    def dry(self, caution, supported=True, stage1=True):
        row = {'supported': supported, 'boot_chain': {'stage1_member': 'esp/aurora/stage1.bin'} if stage1 else {},
               'candidates': [{'plan': {}}]}
        if caution:
            row['stage1_caution'] = caution
        return {d: row for d in conformance.DESKTOPS}

    def run_check(self, device, dry):
        context = {'stage1_caution': {'apple,j316s': 'refused', 'apple,j575d': 'untried'}}
        return conformance.stage1_caution({'device_identifier': device, 'disk': {}}, dry, context)

    def test_a_listed_board_is_warned_and_goes_ahead(self):
        result = self.run_check('apple,j316s', self.dry(self.CAUTION))
        self.assertTrue(result['ok'], result)
        self.assertIn('GitHub Issues', result['detail'])

    def test_a_per_mac_blurb_recovery_steps_or_a_joined_acknowledgement_fail(self):
        for change in ({'reason': 'Its touchscreen does not work yet.'}, {'recovery': 'Choose Always Use.'},
                       {'acknowledgement': 'I approve this disk layout, and I understand Aurora may not start.'},
                       {'acknowledgement_experimental': None}):
            with self.subTest(change=change):
                caution = {k: v for k, v in {**self.CAUTION, **change}.items() if v is not None}
                self.assertFalse(self.run_check('apple,j316s', self.dry(caution))['ok'])

    def test_a_listed_board_without_the_warning_or_blocked_fails(self):
        self.assertFalse(self.run_check('apple,j575d', self.dry(None))['ok'])
        self.assertIn('blocked', self.run_check('apple,j316s', self.dry(self.CAUTION, stage1=False))['detail'])
        self.assertIn('blocked', self.run_check('apple,j316s', self.dry(self.CAUTION, supported=False))['detail'])

    def test_any_other_board_is_never_warned(self):
        self.assertIsNone(self.run_check('apple,j413', self.dry(None)))
        self.assertFalse(self.run_check('apple,j413', self.dry(self.CAUTION))['ok'])


class PayloadPartTests(unittest.TestCase):
    def test_an_unsplit_payload_is_one_part_checked_against_the_payload_digest(self):
        model = {'payloadDigest': 'sha256:' + 'a' * 64, 'payloadArtifact': {
            'sourceURL': 'https://example.invalid/p.zip', 'fileName': 'p.zip', 'sizeBytes': 3}}
        self.assertEqual(conformance.payload_parts(model), [{'sourceURL': 'https://example.invalid/p.zip',
                                                             'fileName': 'p.zip', 'sizeBytes': 3,
                                                             'sha256': 'sha256:' + 'a' * 64}])

    def split_model(self, count):
        parts = [dict(sourceURL='https://example.invalid/%d' % i, fileName='p.zip.part%d' % i,
                      sizeBytes=1, sha256='sha256:' + 'b' * 64) for i in range(count)]
        return dict(payloadDigest='sha256:' + 'a' * 64, payloadArtifact=dict(
            sourceURL='https://example.invalid/p.zip', fileName='p.zip', sizeBytes=count, parts=parts))

    def test_split_count_matches_the_signed_catalog_reader(self):
        for count in range(18):
            with self.subTest(count=count):
                model = self.split_model(count)
                if 2 <= count <= 16:
                    self.assertEqual(conformance.payload_parts(model), model['payloadArtifact']['parts'])
                else:
                    model['payloadArtifact']['sizeBytes'] = max(1, count)
                    with self.assertRaises(ValueError):
                        conformance.payload_parts(model)

    def test_split_files_are_distinct_and_fit_the_declared_archive(self):
        for change in (dict(fileName='p.zip'), dict(fileName='p.zip.part0'), dict(fileName='../a'),
                       dict(fileName='a' * 256), dict(sizeBytes=0), dict(sizeBytes=True), dict(sizeBytes=2)):
            with self.subTest(change=change):
                model = self.split_model(2)
                model['payloadArtifact']['parts'][1].update(change)
                with self.assertRaises(ValueError):
                    conformance.payload_parts(model)


class CatalogEvidenceTests(unittest.TestCase):
    def test_only_share_matching_enabled_payloads(self):
        first = dict(deviceIdentifier='a', status='enabled', payloadArtifact={'parts': [1]},
                     metadataArtifact={'sourceURL': 'url'}, payloadDigest='p', metadataDigest='m', evidenceRevision='r')
        second = dict(first, deviceIdentifier='b')
        disabled = dict(status='disabled', deviceIdentifier='c')
        self.assertEqual(conformance.shared_model([disabled, first, second], 'sample'), first)
        for key in ('payloadArtifact', 'metadataArtifact', 'payloadDigest', 'metadataDigest', 'evidenceRevision'):
            other = dict(second, **{key: 'changed'})
            for models in ([first, other], [other, first]):
                with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                    conformance.shared_model(models, 'sample')
        with self.assertRaisesRegex(ValueError, 'no enabled'):
            conformance.shared_model([disabled], 'sample')


class PayloadDigestTests(unittest.TestCase):
    part = dict(fileName='image.zip', sourceURL='https://example.invalid/image.zip',
                sizeBytes=3, sha256='sha256:' + hashlib.sha256(b'old').hexdigest())

    def test_digest_cache_handles_the_full_payload_name_limit(self):
        with tempfile.TemporaryDirectory() as directory:
            for size in range(248, 256):
                for prefix in ('', 'é'):
                    name = prefix + 'a' * (size - len(prefix.encode()) - 4) + '.zip'
                    part = dict(self.part, fileName=name)
                    with self.subTest(size=size, prefix=prefix):
                        self.assertIsNone(conformance.digest_summary([part], directory))
                        with mock.patch.object(conformance, 'urlopen', return_value=io.BytesIO(b'old')) as get:
                            conformance.verify_parts('desktop', [part], directory)
                            conformance.verify_parts('desktop', [part], directory)
                            get.assert_called_once()
                        self.assertTrue(conformance.digest_summary([part], directory)['ok'])
                        if size == 248:
                            self.assertTrue((Path(directory) / (name + '.result')).is_file())
                        changed = dict(part, sourceURL='https://example.invalid/other')
                        self.assertIsNone(conformance.digest_summary([changed], directory))

    def test_same_name_only_reuses_matching_payload_evidence(self):
        for change in (dict(sourceURL='https://example.invalid/new.zip'), dict(sizeBytes=4),
                       dict(sha256='sha256:' + hashlib.sha256(b'new').hexdigest())):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as directory:
                updated = dict(self.part, **change)
                with mock.patch.object(conformance, 'urlopen', side_effect=[io.BytesIO(b'old'), io.BytesIO(b'new')]) as get:
                    conformance.verify_parts('desktop', [self.part], directory)
                    conformance.verify_parts('desktop', [self.part], directory)
                    self.assertEqual(get.call_count, 1)
                    conformance.verify_parts('desktop', [updated], directory)
                    self.assertEqual(get.call_count, 2)
                self.assertIsNone(conformance.digest_summary([self.part], directory))
                self.assertEqual(conformance.digest_summary([updated], directory)['ok'], 'sha256' in change)

    def test_legacy_result_and_failed_measurement_are_rechecked(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'image.zip.result'
            path.write_text(json.dumps({'file': 'image.zip', 'ok': True}))
            self.assertIsNone(conformance.digest_summary([self.part], directory))
            with mock.patch.object(conformance, 'urlopen', side_effect=[io.BytesIO(b'bad'), io.BytesIO(b'old')]):
                for expected in (False, True):
                    conformance.verify_parts('desktop', [self.part], directory)
                    self.assertEqual(conformance.digest_summary([self.part], directory)['ok'], expected)

    def test_incomplete_results_cannot_hide_a_measured_mismatch(self):
        missing = dict(self.part, fileName='missing')
        with tempfile.TemporaryDirectory() as directory:
            with mock.patch.object(conformance, 'urlopen', return_value=io.BytesIO(b'bad')):
                conformance.verify_parts('desktop', [self.part], directory)
            path = Path(directory) / 'image.zip.result'
            result = json.loads(path.read_text())
            result['ok'] = True
            path.write_text(json.dumps(result))
            summary = conformance.digest_summary([missing, self.part], directory)
            self.assertFalse(summary['ok'])
            self.assertIn('image.zip', summary['detail'])
            path.write_text('{')
            self.assertIsNone(conformance.digest_summary([self.part], directory))


class UrlopenRetryTests(unittest.TestCase):
    def test_a_transient_503_is_retried_and_a_404_is_not(self):
        import urllib.error
        from unittest import mock
        calls = []

        def fake(request, timeout):
            calls.append(request)
            if len(calls) == 1:
                raise urllib.error.HTTPError('u', 503, 'Service Unavailable', {}, None)
            return 'ok'
        with mock.patch('urllib.request.urlopen', fake), mock.patch('time.sleep'):
            self.assertEqual(conformance.urlopen('u', timeout=1), 'ok')
        self.assertEqual(len(calls), 2)

        def missing(request, timeout):
            calls.append(request)
            raise urllib.error.HTTPError('u', 404, 'Not Found', {}, None)
        calls.clear()
        with mock.patch('urllib.request.urlopen', missing), mock.patch('time.sleep'):
            with self.assertRaises(urllib.error.HTTPError):
                conformance.urlopen('u', timeout=1)
        self.assertEqual(len(calls), 1)


class PinLabelTests(unittest.TestCase):
    TAG = '0ca7bf85c9946a7ec90a5701c126b70ed144bd34'
    MAIN = '32dccf0297e90e66deac7cf252478b2af9e71d27'

    def label(self, commit):
        tags = json.dumps([{'name': 'v1.0.0b1', 'commit': {'sha': self.TAG}}]).encode()
        with mock.patch.object(conformance, 'fetch', lambda url, cache, headers=None: tags):
            return conformance.aura_label('1.0.0b1', commit, '/nonexistent')

    def test_only_the_tagged_commit_carries_the_bare_release_label(self):
        self.assertEqual(self.label(self.TAG), '1.0.0b1')
        self.assertEqual(self.label(self.MAIN), '1.0.0b1-g32dccf02')

    def labels(self, commit):
        tags = json.dumps([{'name': 'v1.0.0b1', 'commit': {'sha': self.TAG}}]).encode()
        with mock.patch.object(conformance, 'fetch', lambda url, cache, headers=None: tags):
            return conformance.aura_labels('1.0.0b1', commit, '/nonexistent')

    def test_a_packaged_build_of_the_tag_matches_the_pin(self):
        labels = self.labels(self.TAG)
        self.assertEqual(labels, ['1.0.0b1', '1.0.0b1-g0ca7bf85'])
        self.assertTrue(conformance.is_pinned_aura('##aura_ver##1.0.0b1-g0ca7bf85', labels))
        self.assertTrue(conformance.is_pinned_aura('##aura_ver##1.0.0b1', labels))
        self.assertFalse(conformance.is_pinned_aura('##aura_ver##1.0.0b10', labels))

    def test_stage2_patch_tag_must_match_the_commit_and_version_family(self):
        tags = [{'name': name, 'commit': {'sha': sha}} for name, sha in (
            ('v1.0.0b1.3', self.MAIN), ('v1.0.0b1.4', self.TAG),
            ('v1.0.0b10.3', self.MAIN), ('v1.0.0b1.3-rc1', self.MAIN))]
        with mock.patch.object(conformance, 'fetch', return_value=json.dumps(tags).encode()):
            labels = conformance.stage2_aura_labels('1.0.0b1', self.MAIN, '', self.TAG, [])
            self.assertEqual(labels, ['1.0.0b1-g32dccf02', '1.0.0b1.3', '1.0.0b1.3-g32dccf02'])
            self.assertEqual(conformance.aura_labels('1.0.0b1', self.MAIN, ''), labels[:1])

    def test_stage2_distro_patch_markers_require_the_exact_tag(self):
        commit = 'a20f83509823f349ed27460166d2e54b02e7c40f'
        version = '1.0.0b22'
        markers = {
            'ALARM': '##aura_ver##1.0.0b22.1',
            'Fedora 44': '##aura_ver##1.0.0b22.1',
            'Fedora 45': '##aura_ver##1.0.0b22.1',
            'NixOS': '##aura_ver##1.0.0b22.1',
            'Debian': '##aura_ver##1.0.0b22.1-ga20f8350',
        }
        for tagged in (None, commit, self.TAG):
            tags = [{'name': 'v1.0.0b22.1', 'commit': {'sha': tagged}}] if tagged else []
            with mock.patch.object(conformance, 'fetch', return_value=json.dumps(tags).encode()):
                labels = conformance.stage2_aura_labels(version, commit, '', self.TAG, [])
                stage1 = conformance.aura_labels(version, commit, '')
            for distro, marker in markers.items():
                with self.subTest(distro=distro, tagged=tagged):
                    self.assertEqual(conformance.is_pinned_aura(marker, labels), tagged == commit)
                    self.assertFalse(conformance.is_pinned_aura(marker, stage1))
            self.assertFalse(conformance.is_pinned_aura('##aura_ver##1.0.0b22.1-ga20f8351', labels))
            self.assertFalse(conformance.is_pinned_aura('##aura_ver##1.0.0b22.2-ga20f8350', labels))

    def test_stage2_patch_tag_on_a_shared_or_release_commit_stays_stage2_only(self):
        version = '1.0.0b1'
        patch = version + '.3'
        for shared, release in ((True, False), (False, True), (True, True)):
            names = ['v' + patch] + (['v' + version] if release else [])
            tags = [{'name': name, 'commit': {'sha': self.MAIN}} for name in names]
            with self.subTest(shared=shared, release=release), mock.patch.object(
                    conformance, 'fetch', return_value=json.dumps(tags).encode()):
                base = self.MAIN if shared else self.TAG
                stage1 = conformance.aura_labels(version, base, '')
                labels = conformance.stage2_aura_labels(version, self.MAIN, '', base, stage1)
                self.assertIn(patch, labels)
                self.assertNotIn(patch, stage1)
                self.assertEqual(labels[0], version if release else version + '-g32dccf02')

    def test_post_tag_count_must_match_git_history(self):
        compare = {'status': 'ahead', 'ahead_by': 4, 'behind_by': 0}

        def response(url, cache, headers=None):
            if '/compare/' in url:
                self.assertTrue(url.endswith(self.TAG + '...' + self.MAIN))
                return json.dumps(compare).encode()
            return b'[]'

        with mock.patch.object(conformance, 'fetch', response):
            def labels():
                return conformance.stage2_aura_labels('1.0.0b1', self.MAIN, '', self.TAG, ['1.0.0b1'])

            self.assertEqual(labels(), ['1.0.0b1-g32dccf02', '1.0.0b1-4-g32dccf02'])
            self.assertFalse(conformance.is_pinned_aura('##aura_ver##1.0.0b1-3-g32dccf02', labels()))
            compare.update(status='diverged', behind_by=1)
            self.assertEqual(labels(), ['1.0.0b1-g32dccf02'])

    def test_an_untagged_pin_matches_only_its_own_commit(self):
        labels = self.labels(self.MAIN)
        self.assertEqual(labels, ['1.0.0b1-g32dccf02'])
        self.assertFalse(conformance.is_pinned_aura('##aura_ver##1.0.0b1', labels))

    def test_stage1_proofs_name_the_build_that_booted(self):
        constraints = json.loads((HERE / 'fixtures/constraints.json').read_text())
        for board, proof in constraints['proven_stage1'].items():
            self.assertTrue(proof['aura'] and proof['evidence'], board)
        for commit, record in constraints['pinned_stage1_bytes'].items():
            self.assertRegex(commit, r'\A[0-9a-f]{40}\Z')
            self.assertGreater(record['bytes'], 0)
        limit = constraints['stage1_iboot']['j316sap']
        self.assertLess(max(limit['booted_bytes']), min(limit['rejected_bytes']))



class SimulateCatalogsTests(unittest.TestCase):
    def test_boards_are_qualified_as_the_assembler_writes_them(self):
        spec = importlib.util.spec_from_file_location('simulate_catalogs', HERE / 'simulate-catalogs.py')
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        supported, _ = mod.supported_models.load()
        catalog = json.dumps({'sequence': 1, 'models': [
            {'deviceIdentifier': supported[0], 'status': 'enabled', 'metadataArtifact': {'sourceURL': 'https://m'}}]})
        metadata = json.dumps({'os_list': [{'aurora_stage1': {'qualified_machines': {}}}]}).encode()
        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch('sys.argv', ['simulate-catalogs.py', '--cache', tmp, '--output', tmp]), \
                mock.patch.object(mod.conformance, 'load_catalog', lambda *a: (json.loads(catalog), True)), \
                mock.patch.object(mod.conformance, 'fetch', return_value=metadata), \
                mock.patch.object(mod.subprocess, 'run', return_value=mock.Mock(stdout=bytes(44))), \
                mock.patch('builtins.print'):
            mod.main()
            written = json.loads((Path(tmp) / 'fedora-kde/metadata.json').read_text())
        self.assertEqual(written['os_list'][0]['aurora_stage1']['qualified_machines'],
                         mod.distribution_payload.qualified_machines(supported))


class ImportChosenNamesTests(unittest.TestCase):
    # import-machine-profile reads aura's aurora, /chosen names first; LEGACY-ASAHI(2027-02-28):
    # profiles captured under aura builds before the rename carry only asahi, (m1n1) names.
    def convert(self, chosen):
        spec = importlib.util.spec_from_file_location('import_profile', HERE / 'import-machine-profile.py')
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        raw = {'compatible': ['apple,j413', 'apple,t8112'], 'model': 'm', 'kernel': 'k', 'chosen': chosen,
               'disk': {'size': 1, 'block_size': 4096, 'partitions': []}}
        return mod.convert(raw, 'n', 'd', 'c')

    def test_aurora_names_first_then_legacy(self):
        legacy = {'asahi,iboot1-version': 'a1', 'asahi,system-fw-version': 'a2', 'asahi,iboot2-version': 'a3',
                  'asahi,os-fw-version': 'a4', 'asahi,m1n1-stage1-version': 'a5',
                  'asahi,m1n1-stage2-version': 'a6'}
        out = self.convert(legacy)
        self.assertEqual(list(out['firmware'].values()), ['a1', 'a2', 'a3', 'a4'])
        self.assertEqual((out['running']['stage1'], out['running']['stage2']), ('a5', 'a6'))
        new = {'aurora,iboot1-version': 'n1', 'aurora,system-fw-version': 'n2', 'aurora,iboot2-version': 'n3',
               'aurora,os-fw-version': 'n4', 'aurora,aura-stage1-version': 'n5',
               'aurora,aura-stage2-version': 'n6'}
        for chosen in (new, dict(legacy, **new)):
            out = self.convert(chosen)
            self.assertEqual(list(out['firmware'].values()), ['n1', 'n2', 'n3', 'n4'])
            self.assertEqual((out['running']['stage1'], out['running']['stage2']), ('n5', 'n6'))
        with self.assertRaises(KeyError):
            self.convert({})

    def test_empty_or_whitespace_aurora_falls_back_to_legacy(self):
        legacy = {'asahi,iboot1-version': 'a1', 'asahi,system-fw-version': 'a2', 'asahi,iboot2-version': 'a3',
                  'asahi,os-fw-version': 'a4', 'asahi,m1n1-stage1-version': 'a5',
                  'asahi,m1n1-stage2-version': 'a6'}
        for bad in ('', '   \n', None):
            chosen = dict(legacy, **{
                'aurora,iboot1-version': bad, 'aurora,system-fw-version': bad,
                'aurora,iboot2-version': bad, 'aurora,os-fw-version': bad,
                'aurora,aura-stage1-version': bad, 'aurora,aura-stage2-version': bad,
            })
            out = self.convert(chosen)
            self.assertEqual(list(out['firmware'].values()), ['a1', 'a2', 'a3', 'a4'])
            self.assertEqual((out['running']['stage1'], out['running']['stage2']), ('a5', 'a6'))

    def test_collect_dt_str_and_uuid_reject_degenerate_values(self):
        import pathlib, tempfile
        spec = importlib.util.spec_from_file_location('collect_profile', HERE / 'collect-machine-profile.py')
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp)
            for name, raw in (('empty', b''), ('nul', b'\0'), ('ws', b' \t\n\0'),
                              ('leadnul', b'\0trailing'), ('baduuid', b'not-a-uuid\0'),
                              ('gooduuid', b'11111111-2222-3333-4444-555555555555\0')):
                (p / name).write_bytes(raw)
            self.assertIsNone(mod.dt_str(p / 'empty'))
            self.assertIsNone(mod.dt_str(p / 'nul'))
            self.assertIsNone(mod.dt_str(p / 'ws'))
            self.assertIsNone(mod.dt_str(p / 'leadnul'))
            self.assertIsNone(mod.dt_uuid(p / 'baduuid'))
            self.assertEqual(mod.dt_uuid(p / 'gooduuid'), '11111111-2222-3333-4444-555555555555')


if __name__ == '__main__':
    unittest.main()
