"""The embedded list of Apple's public restore images for Custom stubs."""
import importlib.util
import json
from pathlib import Path
import re
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
INDEX = ROOT / 'Sources/AuroraFirmware/AppleRestoreImageIndex.swift'
LAUNCH_BUILDS = ROOT / 'scripts/board-launch-builds.json'
SCRIPT = ROOT / 'scripts/refresh-apple-restore-images.py'

BUILD = re.compile(r'^[0-9]{2}[A-Z][0-9]{1,5}[a-z]?$')
VERSION = re.compile(r'^[0-9]+(\.[0-9]+){1,2}$')
URL = re.compile(r'^https://updates\.cdn-apple\.com/[A-Za-z0-9._/-]+\.ipsw$')


def load_script():
    spec = importlib.util.spec_from_file_location('refresh_apple_restore_images', SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def embedded():
    text = INDEX.read_text()
    start = text.index('static let source = #"""\n') + len('static let source = #"""\n')
    end = text.index('\n    """#\n', start)
    return json.loads(text[start:end])


class EmbeddedListTests(unittest.TestCase):
    def setUp(self):
        self.document = embedded()
        self.images = self.document['images']

    def test_entries_are_apple_restore_images(self):
        self.assertEqual(self.document['schema'], 1)
        self.assertGreater(len(self.images), 50)
        urls = [image['url'] for image in self.images]
        self.assertEqual(len(urls), len(set(urls)))
        for image in self.images:
            with self.subTest(url=image['url']):
                self.assertEqual(set(image), {'version', 'build', 'released', 'url', 'boards'})
                self.assertRegex(image['url'], URL)
                self.assertNotIn('..', image['url'])
                self.assertRegex(image['build'], BUILD)
                self.assertRegex(image['version'], VERSION)
                self.assertIn(image['build'], image['url'])
                self.assertTrue(image['boards'])
                self.assertEqual(image['boards'], sorted(set(image['boards'])))

    def test_every_boards_first_restore_image_is_listed_for_it(self):
        # The reviewed launch record, checked against Apple's manifests, and
        # this list must agree: "as old as the Mac permits" reaches each
        # board's first public restore image.
        boards = json.loads(LAUNCH_BUILDS.read_text())['boards']
        by_url = {image['url']: image for image in self.images}
        for name, board in boards.items():
            with self.subTest(board=name):
                image = by_url.get(board['first_restore_url'])
                self.assertIsNotNone(image, board['first_restore_url'])
                self.assertEqual(image['build'], board['first_restore_build'])
                self.assertEqual(image['version'], board['first_restore_version'])
                self.assertIn(board['board_config'].lower(), image['boards'])

    def test_j616s_reaches_its_launch_build(self):
        own = [image for image in self.images if 'j616sap' in image['boards']]
        self.assertIn(('15.1', '24B2083'), {(i['version'], i['build']) for i in own})
        self.assertIn(('15.2', '24C101'), {(i['version'], i['build']) for i in own})


class GeneratorTests(unittest.TestCase):
    def setUp(self):
        self.script = load_script()

    def test_collect_keeps_only_apple_cdn_restore_images_and_merges_boards(self):
        good = 'https://updates.cdn-apple.com/2024FallFCS/fullrestores/072-12302/X/UniversalMac_15.1_24B2083_Restore.ipsw'
        devices = [
            {'identifier': 'Mac16,7', 'boards': [{'boardconfig': 'J616sAP'}]},
            {'identifier': 'Mac16,5', 'boards': [{'boardconfig': 'J616cAP'}]},
            {'identifier': 'VirtualMac2,1', 'boards': [{'boardconfig': 'VMA2MACOSAP'}]},
            {'identifier': 'iPhone17,1', 'boards': [{'boardconfig': 'D93AP'}]},
        ]
        firmwares = {
            'Mac16,7': [
                {'url': good, 'buildid': '24B2083', 'version': '15.1', 'releasedate': '2024-10-31T00:00:00Z'},
                {'url': 'https://example.com/UniversalMac_15.1_24B2083_Restore.ipsw', 'buildid': '24B2083',
                 'version': '15.1', 'releasedate': '2024-10-31T00:00:00Z'},
                {'url': 'https://updates.cdn-apple.com/x/thing.zip', 'buildid': '24B2083', 'version': '15.1',
                 'releasedate': '2024-10-31T00:00:00Z'},
            ],
            'Mac16,5': [{'url': good, 'buildid': '24B2083', 'version': '15.1', 'releasedate': '2024-10-31T00:00:00Z'}],
        }
        images = self.script.collect(devices, lambda identifier: firmwares[identifier])
        self.assertEqual(images, [{'version': '15.1', 'build': '24B2083', 'released': '2024-10-31', 'url': good,
                                   'boards': ['j616cap', 'j616sap']}])

    def test_one_url_named_as_two_builds_stops(self):
        url = 'https://updates.cdn-apple.com/a/UniversalMac_15.1_24B2083_Restore.ipsw'
        devices = [{'identifier': 'Mac16,7', 'boards': [{'boardconfig': 'J616sAP'}]},
                   {'identifier': 'Mac16,5', 'boards': [{'boardconfig': 'J616cAP'}]}]
        firmwares = {'Mac16,7': [{'url': url, 'buildid': '24B2083', 'version': '15.1', 'releasedate': '2024-10-31'}],
                     'Mac16,5': [{'url': url, 'buildid': '24B2082', 'version': '15.1', 'releasedate': '2024-10-31'}]}
        with self.assertRaises(SystemExit):
            self.script.collect(devices, lambda identifier: firmwares[identifier])

    def test_write_replaces_only_the_list(self):
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder) / 'Index.swift'
            target.write_text('head\n  static let source = #"""\n    old\n    """#\ntail\n')
            self.script.write([{'version': '15.1', 'build': '24B2083', 'released': '2024-10-31',
                                'url': 'https://updates.cdn-apple.com/a.ipsw', 'boards': ['j616sap']}], target)
            text = target.read_text()
            self.assertTrue(text.startswith('head\n  static let source = #"""\n    {"schema":1,"images":[\n    {'))
            self.assertTrue(text.endswith('\n    ]}\n    """#\ntail\n'))


if __name__ == '__main__':
    unittest.main()
