# SPDX-License-Identifier: MIT
"""Pending radio checks across publication, recovery and the next boot."""
from unittest import mock

from test_wifi_firmware_refresh import Case, awf, make_esp, wifi_tree


class PendingTest(Case):
    def setUp(self):
        super().setUp()
        self.esp = make_esp(self.root, wifi_tree("old"))

    def stage(self, boot="original"):
        with mock.patch.object(awf, "boot_id", return_value=boot):
            self.update(self.esp, self.macos(wifi_tree("new")))

    def interrupt(self):
        with mock.patch.object(awf, "bind", side_effect=OSError("cut")), self.assertRaises(OSError):
            self.stage()

    def resume(self):
        with mock.patch.object(awf, "boot_id", return_value=None):
            return awf.resume_rebind(self.esp, awf.read_state(self.state), self.state, self.out.append)

    def verify(self, state, boot, matches=False):
        with mock.patch.object(awf, "boot_id", return_value=boot):
            return awf.verify(state, self.esp, wait=0, log_text="", probe=lambda *_: True,
                              unpacked_sha=lambda n: state["pending"]["expect"][n] if matches else None,
                              state_dir=self.state, out=self.out.append, swap=lambda *_: False)

    def test_unknown_recovery_boot_is_not_a_failed_load(self):
        self.interrupt()
        state = self.resume()
        self.assertNotIn("rebind", state)
        before = awf.tree_hashes(self.esp)
        saved = (self.state / "state.json").read_bytes()
        for matches in (False, True):
            self.assertEqual(self.verify(state, None, matches), "waiting")
            self.assertEqual((self.state / "state.json").read_bytes(), saved)
        self.assertEqual(awf.tree_hashes(self.esp), before)
        self.assertIn("Boot ID", self.out[-1])
        for boot in ("first", "first", None):
            self.assertEqual(self.verify(awf.read_state(self.state), boot), "waiting")
        self.assertNotIn("unlinked", awf.read_state(self.state)["pending"])
        self.assertEqual(self.verify(awf.read_state(self.state), "next", True), "ok")

    def test_unknown_publication_boot_then_real_mismatch(self):
        self.stage(None)
        for boot in (None, "first", "first"):
            self.assertEqual(self.verify(awf.read_state(self.state), boot), "waiting")
        self.assertEqual(self.verify(awf.read_state(self.state), "second"), "reverted")

    def test_invalid_pending_does_not_verify_or_resume(self):
        self.stage()
        state = awf.read_state(self.state)
        before = awf.tree_hashes(self.esp)
        invalid = [False, "incomplete", [], {}, None]
        for key, value in (("expect", []), ("expect", {"file": 1}), ("expect", "without-name"),
                           ("probes", "link:brcmfmac"), ("probes", [None]), ("parts", [[]]),
                           ("unlinked", True), ("unlinked", -1), ("unlinked", awf.LINK_BOOTS),
                           ("backup", None), ("boot_id", [])):
            invalid.append(dict(state["pending"], **{key: value}))
        for pending in invalid:
            with self.subTest(pending=pending):
                bad = dict(state, pending=pending)
                awf.write_state(bad, self.state)
                saved = (self.state / "state.json").read_bytes()
                with self.assertRaises(awf.Unbound):
                    self.verify(bad, "next", True)
                with self.assertRaises(awf.Unbound):
                    self.resume()
                self.assertEqual((self.state / "state.json").read_bytes(), saved)
                self.assertEqual(awf.tree_hashes(self.esp), before)

    def test_invalid_completion_stops_before_repair_or_hook(self):
        self.interrupt()
        state = awf.read_state(self.state)
        entry = state["rebind"]
        entry["done"]["pending"] = "incomplete"
        del entry["check"]
        entry["check"] = awf.seal(entry)
        awf.write_state(state, self.state)
        with mock.patch.object(awf, "rebind_secure_boot") as hook, \
                mock.patch.object(awf, "move") as move, self.assertRaises(awf.Unbound):
            self.resume()
        hook.assert_not_called()
        move.assert_not_called()
        self.assertEqual(awf.read_state(self.state), state)
