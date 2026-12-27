# SPDX-License-Identifier: MIT
"""Power cuts in synthetic ESP directories. Exit without running commit's undo."""
import os
import pathlib
import shutil
from unittest import mock

from test_wifi_firmware_refresh import Case, FakeSecboot, awf, make_esp, own_digests, wifi_tree


class TransactionTest(Case):
    def setUp(self):
        super().setUp()
        self.esp = make_esp(self.root, wifi_tree("old"))
        self.raw = awf.esp_all_firmware(self.esp)
        self.vendor = self.esp / "vendorfw"
        self.before = awf.tree_hashes(self.esp)

    def interrupt(self, boundary, exchange=False, rollback=False):
        def cut():
            nonlocal boundary
            boundary -= 1
            if not boundary:
                os._exit(77)

        rename = os.rename

        def move(a, b):
            rename(a, b)
            cut()

        def swap(a, b):
            if not exchange:
                return False
            if not awf.exchange(a, b):
                # Emulate a completed exchange when the scratch FS lacks renameat2.
                spare = self.root / "spare"
                rename(a, spare)
                rename(b, a)
                rename(spare, b)
            cut()
            return True

        pid = os.fork()
        if not pid:
            try:
                with mock.patch.object(awf.os, "rename", move):
                    if rollback:
                        state = awf.read_state(self.state)
                        state["pending"]["boot_id"] = "previous"
                        awf.verify(state, self.esp, out=self.out.append, log_text="", wait=0,
                                   unpacked_sha=lambda n: state["pending"]["expect"][n],
                                   state_dir=self.state, swap=swap)
                    else:
                        self.update(self.esp, self.macos(wifi_tree("new")), swap=swap)
            finally:
                os._exit(1)
        self.assertEqual(os.waitpid(pid, 0)[1], 77 << 8)

    def resume(self):
        return awf.resume_rebind(self.esp, awf.read_state(self.state), self.state, self.out.append)

    def test_cut_between_archives(self):
        self.interrupt(3)
        state = self.resume()
        self.assertEqual(state.get("result"), "updated")
        self.assertNotIn("rebind", state)
        self.assertEqual(awf.raw_wifi(self.raw), own_digests(wifi_tree("new")))
        self.assertIn(b"new hokkaido firmware", (self.vendor / "firmware.cpio").read_bytes())
        self.assertEqual(self.resume(), state)

    def test_every_publication_boundary_in_both_directions(self):
        for rollback in (False, True):
            for exchange in (False, True):
                for boundary in range(1, 3 if exchange else 7):
                    with self.subTest(rollback=rollback, exchange=exchange, boundary=boundary):
                        root = self.root / f"{rollback}-{exchange}-{boundary}"
                        self.esp = make_esp(root, wifi_tree("old"))
                        self.state, self.backups = root / "state", root / "backups"
                        old = awf.tree_hashes(self.esp)
                        if rollback:
                            self.update(self.esp, self.macos(wifi_tree("new")))
                        self.interrupt(boundary, exchange, rollback)
                        state = self.resume()
                        self.assertNotIn("rebind", state)
                        self.assertEqual(state, self.resume())
                        self.assertEqual(awf.leftovers(self.esp), [])
                        if rollback:
                            self.assertEqual(state["result"], "reverted")
                            self.assertNotIn("pending", state)
                            self.assertEqual(awf.tree_hashes(self.esp), old)
                        else:
                            self.assertEqual(state["result"], "updated")
                            self.assertEqual(awf.raw_wifi(awf.esp_all_firmware(self.esp)),
                                             own_digests(wifi_tree("new")))
                            self.assertIn(b"new hokkaido firmware",
                                          (self.esp / "vendorfw/firmware.cpio").read_bytes())

    def refused(self):
        before = awf.tree_hashes(self.esp)
        record = (self.state / "state.json").read_bytes()
        with mock.patch.object(awf, "rebind_secure_boot") as signer:
            with self.assertRaises(awf.Refused):
                self.resume()
            signer.assert_not_called()
        self.assertEqual(awf.tree_hashes(self.esp), before)
        self.assertEqual((self.state / "state.json").read_bytes(), record)

    def test_foreign_missing_and_tampered_copies(self):
        self.interrupt(1, exchange=True)
        for p in (self.raw, self.raw.with_name(self.raw.name + ".new"),
                  self.vendor / "manifest.txt", self.esp / "vendorfw.new/firmware.tar",
                  pathlib.Path(awf.read_state(self.state)["rebind"]["backup"]) / self.raw.name):
            with self.subTest(path=p):
                data = p.read_bytes()
                p.unlink()
                self.refused()
                p.write_bytes(b"unrelated")
                self.refused()
                p.write_bytes(data)
        (self.vendor / "additional").mkdir()
        self.refused()
        (self.vendor / "additional").rmdir()
        (self.esp / "vendorfw.old").mkdir()
        self.refused()
        (self.esp / "vendorfw.old").rmdir()
        (self.esp / "aurora").mkdir()
        shutil.copyfile(self.raw, self.esp / "aurora" / self.raw.name)
        self.refused()

    def test_missing_or_malformed_record_never_chooses_by_cpio(self):
        self.interrupt(3)
        path = self.state / "state.json"
        record = awf.read_state(self.state)
        for data in (b"{", b"[]", b'{"rebind":null}', b"{}", b"x" * (1 << 20) + b"x"):
            path.write_bytes(data)
            self.refused()
        entry = record["rebind"]
        awf.write_state({"rebind": {k: entry[k] for k in ("digest", "previous", "done")}}, self.state)
        self.refused()
        entry["done"]["result"] = "verified"
        awf.write_state(record, self.state)
        self.refused()

    def test_power_cut_during_recovery_then_retry(self):
        self.interrupt(3)
        original = os.rename

        def cut(src, dst):
            original(src, dst)
            raise OSError("cut")

        with mock.patch.object(awf.os, "rename", cut), self.assertRaisesRegex(OSError, "cut"):
            self.resume()
        self.assertIn("rebind", awf.read_state(self.state))
        self.assertEqual(self.resume()["result"], "updated")

    def test_completed_swap_with_missing_raw_is_not_bound(self):
        self.interrupt(2, exchange=True)
        self.raw.unlink()
        self.refused()

    def test_changed_backup_is_not_a_vendor_only_rollback(self):
        self.update(self.esp, self.macos(wifi_tree("new")))
        state = awf.read_state(self.state)
        backup = pathlib.Path(state["pending"]["backup"])
        (backup / self.raw.name).unlink()
        before = awf.tree_hashes(self.esp)
        with self.assertRaises(awf.Refused):
            awf.revert(self.esp, backup, state_dir=self.state)
        self.assertEqual(before, awf.tree_hashes(self.esp))

    def test_vendor_only_with_no_raw_stays_vendor_only(self):
        self.raw.unlink()
        self.interrupt(1, exchange=True)
        self.assertEqual(self.resume()["result"], "updated")
        self.assertFalse(self.raw.exists())

    def test_changed_pin_blocks_partial_repair(self):
        sb = FakeSecboot(self, self.esp)
        self.interrupt(1, exchange=True)
        sb.pin.write_text("none\n")
        self.refused()
        self.assertEqual(sb.hooks(), [])

    def test_failed_hook_cannot_complete_on_a_different_pair(self):
        sb = FakeSecboot(self, self.esp)
        sb.fail_hooks(True)
        with self.assertRaises(awf.Unbound):
            self.update(self.esp, self.macos(wifi_tree("new")))
        sb.fail_hooks(False)
        backup = pathlib.Path(awf.read_state(self.state)["pending"]["backup"])
        shutil.copyfile(backup / self.raw.name, self.raw)
        self.refused()

    def test_directory_sync_failure_after_rename_is_recoverable(self):
        original = awf.sync_dir

        def fail(path):
            if path == self.raw.parent and not self.raw.exists():
                raise OSError("simulated directory flush failure")
            original(path)

        with mock.patch.object(awf, "sync_dir", fail), self.assertRaises(awf.Transient):
            self.update(self.esp, self.macos(wifi_tree("new")))
        self.assertFalse(self.raw.exists())
        self.assertIn("rebind", awf.read_state(self.state))
        self.assertEqual(self.resume()["result"], "updated")

    def test_intent_sync_failure_precedes_any_esp_change(self):
        original = awf.sync_dir

        def fail(path):
            if path == self.state:
                raise OSError("state not durable")
            original(path)

        with mock.patch.object(awf, "sync_dir", fail), self.assertRaisesRegex(OSError, "not durable"):
            self.update(self.esp, self.macos(wifi_tree("new")))
        self.assertEqual(awf.tree_hashes(self.esp), self.before)
        self.assertNotIn("pending", self.resume())

    def test_missing_journal_with_partial_swap_keeps_evidence(self):
        self.interrupt(3)
        (self.state / "state.json").unlink()
        before = awf.tree_hashes(self.esp)
        with self.assertRaises(awf.Refused):
            self.resume()
        self.assertEqual(awf.tree_hashes(self.esp), before)

    def test_recovery_rejects_symlink_even_if_contents_match(self):
        self.interrupt(3)
        target = self.root / "unrelated"
        self.raw.rename(target)
        self.raw.symlink_to(target)
        self.refused()
        self.assertTrue(self.raw.is_symlink())

    def test_same_cpio_is_not_proof_of_a_raw_swap(self):
        # The ESP already holds the new package but its raw input is stale.
        other = make_esp(self.root / "other", wifi_tree("old"))
        self.update(other, self.macos(wifi_tree("new")))
        self.state = self.root / "different-state"
        self.backups = self.root / "different-backups"
        raw = self.raw.read_bytes()
        shutil.copytree(other / "vendorfw", self.vendor, dirs_exist_ok=True)
        with mock.patch.object(awf, "commit", side_effect=OSError("cut before staging")), \
                self.assertRaises(OSError):
            self.update(self.esp, self.macos(wifi_tree("new")))
        entry = awf.read_state(self.state)["rebind"]
        self.assertEqual(entry["previous"], entry["digest"])
        state = self.resume()
        self.assertNotIn("pending", state)
        self.assertEqual(self.raw.read_bytes(), raw)
        self.assertEqual(awf.tree_hashes(self.vendor), awf.tree_hashes(other / "vendorfw"))

    def test_signed_resume_checks_pair_before_hook(self):
        sb = FakeSecboot(self, self.esp)
        self.interrupt(3)
        self.assertEqual(sb.hooks(), [])
        state = self.resume()
        self.assertEqual(state["result"], "updated")
        self.assertEqual(sb.pinned().strip(), "sha256:" + awf.esp_archive(self.esp))
        self.assertEqual(awf.raw_wifi(self.raw), own_digests(wifi_tree("new")))
        self.assertEqual(len(sb.hooks()), 1)
        self.assertEqual(self.resume(), state)
        self.assertEqual(len(sb.hooks()), 1)

    def test_unknown_staging_files_without_an_intent_are_preserved(self):
        path = self.esp / "vendorfw.new"
        path.mkdir()
        (path / "foreign").write_text("other")
        self.refused_update()
        path.rename(self.esp / "vendorfw.old")
        self.refused_update()

    def refused_update(self):
        before = awf.tree_hashes(self.esp)
        with self.assertRaises(awf.Refused):
            self.update(self.esp, self.macos(wifi_tree("new")))
        self.assertEqual(before, awf.tree_hashes(self.esp))

    def test_single_file_commit_and_unchanged_update(self):
        self.assertEqual(self.update(self.esp, self.macos(wifi_tree("old"))), "identical")
        self.assertEqual(self.before, awf.tree_hashes(self.esp))
        self.assertFalse(self.state.exists())
        staged = self.root / "staged"
        staged.write_bytes(b"standalone synthetic file")
        awf.commit(self.esp, [(staged, self.raw)], self.backups, swap=lambda *_: False)
        self.assertEqual(self.raw.read_bytes(), staged.read_bytes())
        self.assertEqual(awf.leftovers(self.esp), [])

    def historical_update(self):
        self.update(self.esp, self.macos(wifi_tree("new")))
        state = awf.read_state(self.state)
        del state["rollback"]  # Both released helpers predate paired receipts.
        awf.write_state(state, self.state)
        return pathlib.Path(state["pending"]["backup"])

    def failed_boot(self):
        with mock.patch.object(awf, "boot_id", return_value="next"):
            return awf.verify(awf.read_state(self.state), self.esp, log_text="", wait=0,
                              probe=lambda *_: False, unpacked_sha=lambda _: None,
                              state_dir=self.state, swap=lambda *_: False, out=self.out.append)

    def test_legacy_loss_of_both_raw_backup_files_keeps_retry(self):
        backup = self.historical_update()
        raw, marker = backup / self.raw.name, backup / awf.ALL_FIRMWARE_PATH_FILE
        raw.rename(self.root / raw.name)
        marker.rename(self.root / marker.name)
        before = awf.tree_hashes(self.root)
        with mock.patch.object(awf, "rebind_secure_boot") as hook:
            for retry in (self.failed_boot, self.failed_boot,
                          lambda: awf.revert(self.esp, backup, state_dir=self.state)):
                with self.assertRaisesRegex(awf.Refused, "vendor-only rollback"):
                    retry()
                self.assertEqual(awf.tree_hashes(self.root), before)
            hook.assert_not_called()
        for path in (raw, marker):
            (self.root / path.name).rename(path)
        self.assertEqual(self.failed_boot(), "reverted")
        self.assertEqual(awf.tree_hashes(self.esp), self.before)

    def test_legacy_without_raw_can_still_revert(self):
        self.raw.unlink()
        before = awf.tree_hashes(self.esp)
        self.historical_update()
        self.assertEqual(self.failed_boot(), "reverted")
        self.assertEqual(awf.tree_hashes(self.esp), before)

    def test_legacy_rollback_checks_active_namespace(self):
        backup = self.historical_update()
        other = self.esp / "aurora" / self.raw.name
        other.parent.mkdir(exist_ok=True)
        shutil.copyfile(self.raw, other)
        marker = backup / awf.ALL_FIRMWARE_PATH_FILE
        for content in (marker.read_bytes(), None, b" " * 129 + b"aurora/all_firmware.tar.gz"):
            if content is None:
                marker.unlink()
            else:
                marker.write_bytes(content)
            before = awf.tree_hashes(self.root)
            with self.assertRaises(awf.Refused):
                self.failed_boot()
            self.assertEqual(awf.tree_hashes(self.root), before)

    def test_unrecognized_backup_sibling_is_preserved(self):
        backup = self.historical_update()
        (backup / "all_firmware.tar.gz.old").write_bytes(b"unknown")
        before = awf.tree_hashes(self.root)
        with self.assertRaisesRegex(awf.Refused, "unexpected firmware backup entry"):
            self.failed_boot()
        self.assertEqual(awf.tree_hashes(self.root), before)

    def test_legacy_mt7932_never_restores_unrelated_raw(self):
        from test_wifi_firmware_radios import macos_mt7932, neo_esp

        self.esp = neo_esp(self.root / "neo")
        raw = awf.esp_all_firmware(self.esp)
        raw.parent.mkdir()
        shutil.copyfile(self.raw, raw)
        original = awf.tree_hashes(self.esp)
        awf.update(self.esp, macos_mt7932(ram=b"new RAM image"), None,
                   backup_root=self.backups, state_dir=self.state, out=self.out.append,
                   swap=lambda *_: False, probe=lambda *_: True, log_text="")
        state = awf.read_state(self.state)
        del state["rollback"]
        awf.write_state(state, self.state)
        extra = pathlib.Path(state["pending"]["backup"]) / raw.name
        shutil.copyfile(raw, extra)
        before = awf.tree_hashes(self.root)
        with self.assertRaisesRegex(awf.Refused, "MT7932"):
            self.failed_boot()
        self.assertEqual(awf.tree_hashes(self.root), before)
        extra.unlink()
        self.assertEqual(self.failed_boot(), "reverted")
        self.assertEqual(awf.tree_hashes(self.esp), original)

    def test_receipt_covers_paths_even_when_raw_bytes_match(self):
        # The raw tree already converts to the target. Only vendorfw is updated.
        other = make_esp(self.root / "other", wifi_tree("new"))
        shutil.copyfile(awf.esp_all_firmware(other), self.raw)
        before = awf.tree_hashes(self.esp)
        self.update(self.esp, self.macos(wifi_tree("new")))
        state = awf.read_state(self.state)
        self.assertEqual(state["rollback"]["paths"], [awf.VENDOR])
        extra = pathlib.Path(state["pending"]["backup"]) / self.raw.name
        self.assertFalse(extra.exists())
        shutil.copyfile(self.raw, extra)
        for version in ("current", "first receipt"):
            if version == "first receipt":
                del state["rollback"]["paths"]
                awf.write_state(state, self.state)
            with self.assertRaisesRegex(awf.Unbound, "recorded pair"):
                self.failed_boot()
            self.assertEqual(awf.read_state(self.state), state)
        extra.unlink()
        self.assertEqual(self.failed_boot(), "reverted")
        self.assertEqual(awf.tree_hashes(self.esp), before)

    def rejected_legacy_boot(self):
        before = awf.tree_hashes(self.root)
        with mock.patch.object(awf, "rebind_secure_boot") as hook:
            with self.assertRaises(awf.Refused):
                self.failed_boot()
            hook.assert_not_called()
        self.assertEqual(awf.tree_hashes(self.root), before)

    def test_legacy_raw_must_convert_to_the_saved_package(self):
        backup = self.historical_update()
        saved = backup / self.raw.name
        original = saved.read_bytes()
        foreign = make_esp(self.root / "other", wifi_tree("foreign"))
        damaged = bytearray(original)
        damaged[-8] ^= 1  # gzip checksum, after the tar end marker
        for data in (self.raw.read_bytes(), awf.esp_all_firmware(foreign).read_bytes(), b"broken", damaged):
            saved.write_bytes(data)
            self.rejected_legacy_boot()
        saved.write_bytes(original)
        with mock.patch.object(awf, "WiFiFWCollection", side_effect=ValueError("no converter")):
            self.rejected_legacy_boot()
        self.assertEqual(self.failed_boot(), "reverted")
        self.assertEqual(awf.tree_hashes(self.esp), self.before)

    def test_legacy_duplicate_of_live_generation_is_not_a_rollback(self):
        backup = self.historical_update()
        shutil.copyfile(self.raw, backup / self.raw.name)
        shutil.copytree(self.vendor, backup / "vendorfw", dirs_exist_ok=True)
        self.rejected_legacy_boot()

    def test_legacy_live_archive_must_also_match(self):
        backup = self.historical_update()
        shutil.copyfile(backup / self.raw.name, self.raw)
        self.rejected_legacy_boot()

    def test_legacy_refresh_addition_survives_failed_boot(self):
        self.historical_update()
        name = "apple/audio-tuning/added.bin"
        staged = self.root / "refresh"
        staged.mkdir()
        awf.rebuild_vendorfw(self.vendor, staged, {name: awf.FWFile(name, b"added")}, lambda k: k == name)
        shutil.copytree(staged, self.vendor, dirs_exist_ok=True)
        self.assertIn(name, self.manifest(self.esp))
        self.rejected_legacy_boot()

    def test_legacy_unknown_parts_are_not_proof(self):
        self.historical_update()
        state = awf.read_state(self.state)
        state["parts"] = state["pending"]["parts"] = ["unknown"]
        awf.write_state(state, self.state)
        self.rejected_legacy_boot()
