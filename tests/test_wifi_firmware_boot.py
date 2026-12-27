# SPDX-License-Identifier: MIT
"""Association retries across boots, using only a synthetic ESP and boot IDs."""
from unittest import mock

from test_wifi_firmware_radios import Case, awf, macos_mt7932, neo_esp


class BootAccountingTest(Case):
    staged = "06d101cf-2321-4675-b317-fb7d10fde809"
    boots = [f"81c49693-4415-4042-826e-4078903432b{i}" for i in range(3)]

    def setUp(self):
        super().setUp()
        self.esp = neo_esp(self.root)
        self.old = awf.tree_hashes(self.esp)
        with mock.patch.object(awf, "boot_id", return_value=self.staged):
            awf.update(self.esp, macos_mt7932(ram=b"new RAM image"), None,
                       backup_root=self.backups, state_dir=self.state, out=self.out.append,
                       swap=lambda a, b: False, probe=lambda n, t: True, log_text="")

    def check(self, boot, down=("link:",), text="", missing=False):
        state = awf.read_state(self.state)
        expect = state["pending"]["expect"]
        with mock.patch.object(awf, "boot_id", return_value=boot):
            return awf.verify(state, self.esp, out=self.out.append, log_text=text, wait=0,
                              probe=lambda n, t: not n.startswith(down),
                              unpacked_sha=lambda n: None if missing else expect[n],
                              state_dir=self.state, swap=lambda a, b: False)

    def test_unavailable_repeated(self):
        before = awf.read_state(self.state)
        self.assertEqual([self.check(None) for _ in range(3)], ["waiting"] * 3)
        self.assertEqual(awf.read_state(self.state), before)

    def test_distinct_boot_limit(self):
        before = awf.read_state(self.state)
        self.assertEqual(self.check(self.staged, down=()), "waiting")
        self.assertEqual(awf.read_state(self.state), before)
        for count, boot in enumerate(self.boots[:2], 1):
            self.assertEqual(self.check(boot), "waiting")
            saved = awf.read_state(self.state)
            self.assertEqual(saved["pending"]["unlinked"], count)
            self.assertEqual(saved["pending"]["boot_id"], boot)
            for retry in (None, boot, None):
                self.assertEqual(self.check(retry), "waiting")
                self.assertEqual(awf.read_state(self.state), saved)
        self.assertEqual(self.check(self.boots[2]), "reverted")
        self.assertEqual(awf.tree_hashes(self.esp), self.old)

    def test_legacy_without_id(self):
        state = awf.read_state(self.state)
        del state["pending"]["boot_id"]
        state["pending"]["unlinked"] = 1
        awf.write_state(state, self.state)
        self.assertEqual(self.check(None), "waiting")
        self.assertEqual(awf.read_state(self.state), state)
        self.assertEqual(self.check(self.boots[0]), "waiting")
        self.assertEqual(awf.read_state(self.state)["pending"]["unlinked"], 2)
        self.assertEqual(self.check(self.boots[1]), "reverted")

    def test_reconnected_without_id(self):
        self.assertEqual(self.check(self.boots[0]), "waiting")
        self.assertEqual(self.check(None, down=()), "ok")
        self.assertNotIn("pending", awf.read_state(self.state))

    def test_connection_failed(self):
        self.assertEqual(self.check(None, text="mt7932-fullmac pci CONNECT_FAILED: -110"), "reverted")

    def test_interface_missing(self):
        self.assertEqual(self.check(None, down=("link:", "net:")), "reverted")

    def test_firmware_missing(self):
        self.assertEqual(self.check(None, missing=True), "reverted")

    def test_kernel_boot_id(self):
        with mock.patch.object(awf.pathlib.Path, "read_text") as read:
            read.return_value = self.staged + "\n"
            self.assertEqual(awf.boot_id(), self.staged)
            for raw in ("", "  \n", "invalid", self.staged.replace("-", "")):
                with self.subTest(raw=raw):
                    read.return_value = raw
                    self.assertIsNone(awf.boot_id())
            for error in (FileNotFoundError(), UnicodeError()):
                read.side_effect = error
                self.assertIsNone(awf.boot_id())
