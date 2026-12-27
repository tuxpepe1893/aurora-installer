# SPDX-License-Identifier: MIT
"""A configured helper can own UKI hooks even without a vendor pin."""
from unittest import mock

from test_wifi_firmware_refresh import Case, FakeSecboot, KVER, awf, make_esp, wifi_tree


class RebindRetryTest(Case):
    def setUp(self):
        super().setUp()
        self.esp = make_esp(self.root, wifi_tree("old"))
        self.sb = FakeSecboot(self, self.esp)
        self.sb.pin.unlink()
        self.absent = str(self.root / "missing")

    def change(self):
        return self.update(self.esp, self.macos(wifi_tree("new")))

    def fail_hook(self):
        self.sb.fail_hooks(True)
        with self.assertRaisesRegex(awf.Unbound, "not rebuilt"):
            self.change()
        self.sb.fail_hooks(False)

    def resume(self):
        return awf.resume_rebind(self.esp, awf.read_state(self.state), self.state, self.out.append)

    def retained(self):
        before = awf.read_state(self.state)
        self.assertIn("rebind", before)
        with self.assertRaises(awf.Unbound):
            self.resume()
        self.assertEqual(awf.read_state(self.state), before)

    def test_missing_after_failed_hook(self):
        self.fail_hook()
        with mock.patch.object(awf, "SECBOOT", self.absent):
            self.retained()
            self.retained()
        self.assertNotIn("rebind", self.resume())
        self.assertEqual(self.sb.hooks(), [f"hook add {KVER}"] * 2)
        self.assertFalse(self.sb.pin.exists())

    def test_interrupted_before_bind(self):
        with mock.patch.object(awf, "bind", side_effect=OSError("cut")), self.assertRaises(OSError):
            self.change()
        with mock.patch.object(awf, "SECBOOT", self.absent):
            self.retained()
        self.assertNotIn("rebind", self.resume())
        self.assertEqual(self.sb.hooks(), [f"hook add {KVER}"])

    def test_missing_only_during_hook_lookup(self):
        self.fail_hook()
        original = awf.rebind_secure_boot

        def unavailable(*args, **kwargs):
            with mock.patch.object(awf, "SECBOOT", self.absent):
                return original(*args, **kwargs)

        with mock.patch.object(awf, "rebind_secure_boot", unavailable):
            self.retained()

    def test_optional_helper_stays_optional(self):
        with mock.patch.object(awf, "SECBOOT", self.absent):
            self.assertEqual(self.change(), "updated")
            self.assertNotIn("rebind", awf.read_state(self.state))

    def test_explicit_reset(self):
        self.fail_hook()
        self.sb.status(str(self.esp), present=False)
        self.assertNotIn("rebind", self.resume())
        self.assertEqual(len(self.sb.hooks()), 1)

    def test_incomplete_status_or_different_esp(self):
        self.fail_hook()
        (self.sb.dir / "status.json").write_text("{}")
        self.retained()
        self.sb.status(str(self.root))
        self.retained()

    def test_revert_requires_hook_too(self):
        self.change()
        self.sb.fail_hooks(True)
        with self.assertRaisesRegex(awf.Unbound, "not rebuilt"):
            awf.revert(self.esp, backup_root=self.backups, state_dir=self.state,
                       swap=lambda a, b: False, out=self.out.append)
        with mock.patch.object(awf, "SECBOOT", self.absent):
            self.retained()
        self.sb.fail_hooks(False)
        self.assertNotIn("rebind", self.resume())
        self.assertEqual(len(self.sb.hooks()), 3)

    def test_older_journal_without_helper_context(self):
        self.fail_hook()
        state = awf.read_state(self.state)
        entry = state["rebind"]
        entry.pop("helper_required", None)
        del entry["check"]
        entry["check"] = awf.seal(entry)
        awf.write_state(state, self.state)
        with mock.patch.object(awf, "SECBOOT", self.absent):
            self.retained()
        self.assertNotIn("rebind", self.resume())
        self.assertEqual(len(self.sb.hooks()), 2)

    def test_pinned_retry(self):
        from test_wifi_firmware_refresh import archive_pin
        self.sb.pin.write_text(archive_pin(self.esp))
        self.fail_hook()
        with mock.patch.object(awf, "SECBOOT", self.absent):
            self.retained()
        self.assertNotIn("rebind", self.resume())
        self.assertEqual(self.sb.pinned(), archive_pin(self.esp))

    def test_cut_before_first_rename(self):
        with mock.patch.object(awf, "commit", side_effect=OSError("cut")), self.assertRaises(OSError):
            self.change()
        with mock.patch.object(awf, "SECBOOT", self.absent):
            self.retained()
        self.assertNotIn("rebind", self.resume())
        self.assertEqual(self.sb.hooks(), [f"hook add {KVER}"])

    def test_optional_interrupted(self):
        with mock.patch.object(awf, "SECBOOT", self.absent):
            with mock.patch.object(awf, "bind", side_effect=OSError("cut")), self.assertRaises(OSError):
                self.change()
            self.assertNotIn("rebind", self.resume())
        self.assertEqual(self.sb.hooks(), [])
