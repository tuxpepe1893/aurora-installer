# SPDX-License-Identifier: MIT
"""Test the primary KDE onboarding contract without a login, keys, devices or privileges."""
from copy import deepcopy
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch
import xml.etree.ElementTree as ET

COMPANION = Path(__file__).resolve().parents[1] / "tools/linux-installer/firstlogin"


def module(name):
    spec = importlib.util.spec_from_file_location("companion_" + name, COMPANION / (name + ".py"))
    imported = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(imported)
    return imported


protection = module("protection")
setup = module("setup")


def metadata():
    # The offline recovery slot is separate from the enclave's two slots.
    common = {"type": "aurora-sep", "aurora_sep_mode": "password"}
    return {"keyslots": {str(i): {"type": "luks2"} for i in range(1, 4)},
            "tokens": {"1": dict(common, keyslots=["1"], aurora_sep_role="user",
                                 aurora_sep_owner=True, aurora_sep_user="fixture"),
                       "2": dict(common, keyslots=["2"], aurora_sep_role="recovery",
                                 aurora_sep_offline_keyslot=3)}}


class ProtectionTests(unittest.TestCase):
    def test_user_recovery_and_independent_offline_slot(self):
        valid = metadata()
        self.assertEqual(protection.tokens(valid, "fixture", True), "sealed")
        for role, values in (("1", {"aurora_sep_owner": False}), ("1", {"aurora_sep_owner": 1}),
                             ("1", {"aurora_sep_user": "another"}), ("2", {"keyslots": ["1"]}),
                             ("2", {"aurora_sep_offline_keyslot": 1}), ("2", {"aurora_sep_offline_keyslot": 9}),
                             ("2", {"keyslots": []}), ("2", {"aurora_sep_role": "user"}),
                             ("2", {"aurora_sep_mode": "unknown"}), ("1", {"type": "wrong"})):
            item = deepcopy(valid)
            item["tokens"][role].update(values)
            with self.subTest(role=role, values=values), self.assertRaises(ValueError):
                protection.tokens(item, "fixture", True)
        for meta, sealed in ((valid, False), (dict(valid, tokens={}), True),
                             (dict(valid, keyslots={"0": {"type": "luks2"}, **valid["keyslots"]}), True)):
            with self.assertRaises(ValueError):
                protection.tokens(meta, "fixture", sealed)

    def test_fallback_never_prepares_startup(self):
        body = b'{"tokens": {}, "keyslots": {"1": {"type":"luks2"}, "2": {"type":"luks2"}}}'
        with (tempfile.TemporaryDirectory() as tmp, patch.object(protection, "STATE", Path(tmp)),
              patch.object(protection, "target", return_value=Path("/fixture")),
              patch.object(protection, "output", return_value=body), patch.object(protection, "prepare") as prepare):
            self.assertEqual(protection.check("audit", "fixture"), "password")
            prepare.assert_not_called()

    def test_interactive_admin_policy_only(self):
        files = ET.parse(COMPANION / "org.aurorasilicon.setup.policy").findall("action")
        self.assertEqual(len(files), 2)
        actions = set()
        for action in files:
            defaults = action.find("defaults")
            self.assertEqual([defaults.findtext(status) for status in ("allow_active", "allow_any", "allow_inactive")],
                             ["auth_admin", "no", "no"])
            fields = {e.attrib["key"]: e.text for e in action.findall("annotate")}
            self.assertEqual(fields["org.freedesktop.policykit.exec.path"], setup.CHECKER)
            actions.add(fields["org.freedesktop.policykit.exec.argv1"])
        self.assertEqual(actions, {"check", "audit"})
        with self.assertRaises(ValueError), patch.object(protection, "output") as run:
            protection.active_owner("0")
        run.assert_not_called()

    def test_refuses_wrong_release_and_prior_keys_before_signing(self):
        with (tempfile.TemporaryDirectory() as tmp, patch.object(protection, "output") as run,
              patch.object(protection, "BOOT", Path(tmp)), patch.object(protection, "ESP", Path(tmp)),
              patch.object(protection, "KEYS", Path(tmp) / "keys"), patch.object(protection, "AUDIT", Path(tmp) / "work"),
              patch.object(protection, "read", return_value=b'{"kernels":{"test":"release"}, "stage2":"original"}'),
              patch.object(protection.os, "uname", return_value=Mock(release="test"))):
            with patch.object(protection, "fingerprint", return_value="changed"), self.assertRaises(ValueError):
                protection.prepare()
            protection.KEYS.mkdir()
            (protection.KEYS / "occupied").touch()
            with patch.object(protection, "fingerprint", side_effect=["release", "original"]), self.assertRaises(ValueError):
                protection.prepare()
            run.assert_not_called()

    def test_stage_only_verified_copies_without_switching_loader(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            audit = root / "setup-audit"
            release = "7.4.0-aurora22"
            stage = root / "m1n1/boot.bin"
            stage.parent.mkdir()
            stage.write_bytes(b"original")
            calls = []

            def command(*args):
                self.assertEqual(args[:3], (protection.SECBOOT, "--config", audit / "secboot.conf"))
                call = args[3:]
                calls.append(call)
                if call[:2] == ("uki", "build"):
                    self.assertEqual(call[-1], audit / "fedora.efi")
                    call[-1].write_bytes(b"fixture")
                if call[:2] == ("stage1", "build"):
                    self.assertEqual(call[2:], ("--audit", "--output-dir", audit))
                    for kind in ("audit", "stock"):
                        (audit / f"stage1-{kind}.macho").write_bytes(bytes(8192))

            with (patch.object(protection, "BASE", root), patch.object(protection, "STATE", root),
                  patch.object(protection, "ESP", root), patch.object(protection, "BOOT", root),
                  patch.object(protection, "AUDIT", audit), patch.object(protection, "KEYS", root / "empty"),
                  patch.object(protection, "fingerprint", return_value="pin"),
                  patch.object(protection.os, "uname", return_value=Mock(release=release)),
                  patch.object(protection.os, "sync"), patch.object(protection, "output", side_effect=command),
                  patch.object(protection.shutil, "disk_usage", return_value=Mock(free=4 << 30)),
                  patch.object(protection, "read", return_value=b'{"kernels":{"7.4.0-aurora22":"pin"},"stage2":"pin"}')):
                protection.prepare()
            self.assertEqual([args[:2] for args in calls], [
                ("keys", "create"), ("uki", "build"), ("uki", "verify"),
                ("stage2", "sign"), ("stage2", "verify"), ("stage1", "build")])
            self.assertEqual(calls[3][-2:], ("--path", audit / "boot.bin"))
            self.assertEqual(stage.read_bytes(), b"original")
            self.assertTrue((audit / "prepared.json").exists())


class DesktopTests(unittest.TestCase):
    @unittest.skipUnless(os.environ.get("AURORA_FPRINTD_CLI_TEST") == "1", "opt-in isolated fprintd CLI")
    def test_real_cli_on_private_bus(self):
        self.assertNotEqual(os.geteuid(), 0)
        fixture = Path(__file__).parent / "linux_installer_guest/fprint_fixture.py"
        with tempfile.TemporaryDirectory() as folder:
            etc = Path(folder)
            (etc / "machine-id").write_text("a6b7c8d9e0f14a6a83cbb33211223344\n")
            (etc / "passwd").write_text(f"fixture:x:{os.getuid()}:{os.getgid()}::/tmp:/bin/false\n")
            (etc / "group").write_text(f"fixture:x:{os.getgid()}:\n")
            command = ["/usr/bin/bwrap", "--die-with-parent", "--unshare-all", "--new-session",
                       "--cap-drop", "ALL", "--ro-bind", "/usr", "/usr", "--dev", "/dev",
                       "--tmpfs", "/run", "--tmpfs", "/sys", "--tmpfs", "/tmp", "--proc", "/proc",
                       "--ro-bind", etc, "/etc", "--ro-bind", fixture, "/fixture.py",
                       "--ro-bind", COMPANION / "setup.py", "/setup.py", "--clearenv",
                       "--setenv", "PATH", "/usr/bin", "--setenv", "HOME", "/tmp",
                       "--setenv", "USER", "fixture", "--setenv", "LC_ALL", "C", "--chdir", "/tmp"]
            for name in ("bin", "sbin", "lib", "lib64"):
                command.extend(["--symlink", "usr/" + name, "/" + name])
            subprocess.run(command + ["/usr/bin/dbus-run-session", "--",
                                      "/usr/bin/python3", "-IB", "/fixture.py"],
                           stdin=subprocess.DEVNULL, check=True, timeout=45)

    def test_desktop_requires_active_local_first_owner(self):
        fields = b"User=1000\nActive=yes\nSeat=seat0\nRemote=no\nType=wayland\n"
        for record, allowed in (
                (fields, True), (fields.replace(b"wayland", b"x11"), True),
                (fields.replace(b"1000", b"1001"), False),
                (fields.replace(b"Active=yes", b"Active=no"), False),
                (fields.replace(b"seat0", b"seat1"), False),
                (fields.replace(b"Remote=no", b"Remote=yes"), False),
                (fields.replace(b"wayland", b"tty"), False),
                (None, False)):
            with (patch.object(setup.os, "getuid", return_value=1000),
                  patch.object(setup.os, "geteuid", return_value=1000),
                  patch.object(setup, "run", side_effect=[b"c7\n", record]) as run):
                self.assertEqual(setup.local_session(), allowed)
                self.assertEqual(run.call_args.args[0][:3], ["/usr/bin/loginctl", "show-session", "c7"])
        for uid in (0, 1001):
            with patch.object(setup.os, "getuid", return_value=uid), patch.object(setup, "run") as run:
                self.assertFalse(setup.local_session())
                run.assert_not_called()
        for invalid in (None, b"", b"c7\nc8\n", b"--help"):
            with (patch.object(setup.os, "getuid", return_value=1000),
                  patch.object(setup.os, "geteuid", return_value=1000),
                  patch.object(setup, "run", return_value=invalid) as run):
                self.assertFalse(setup.local_session())
                self.assertEqual(run.call_count, 1)

    def test_autostart_waits_for_rekey_and_recovery_key_without_reading_it(self):
        with (patch.object(setup, "run", side_effect=[b"active", None, None, b"active",
                                                      None, None, None, None]) as run,
              patch.object(setup.time, "sleep") as sleep,
              patch.object(setup.os.path, "lexists", side_effect=[True, False]) as exists,
              patch.object(Path, "read_bytes") as read):
            self.assertTrue(setup.wait_for_owner())
            self.assertEqual(run.call_count, 8)
            self.assertEqual(sleep.call_count, 4)
            self.assertEqual(exists.call_args.args, ("/run/aurora-recovery-key/key",))
            read.assert_not_called()
        with (patch.object(setup, "run", return_value=None),
              patch.object(setup.time, "sleep"),
              patch.object(setup.os.path, "lexists", return_value=True)):
            self.assertFalse(setup.wait_for_owner())

    def test_autostart_rechecks_session_and_remembers_completion(self):
        with (tempfile.TemporaryDirectory() as tmp, patch.object(Path, "home", return_value=Path(tmp)),
              patch.object(Path, "read_bytes", return_value=b"apple,j313\0apple,t8103\0"),
              patch.object(setup.sys, "argv", ["security-setup", "--automatic"]),
              patch.object(setup, "local_session", side_effect=[True, False, True, True, True]),
              patch.object(setup, "wait_for_owner", return_value=True) as wait,
              patch.object(setup, "touch_id", return_value=True) as touch,
              patch.object(setup, "protection", return_value=True) as protection):
            setup.main()
            touch.assert_not_called()
            protection.assert_not_called()
            setup.main()
            setup.main()
            self.assertEqual(wait.call_count, 2)
            touch.assert_called_once_with()
            protection.assert_called_once_with()

    def test_session_only_uses_local_enrollment(self):
        with patch.object(setup, "fingerprints", return_value={b"left-thumb"}), patch.object(setup, "run") as run:
            self.assertTrue(setup.touch_id())
            run.assert_not_called()
        for result in (None, set()):
            with patch.object(setup, "fingerprints", return_value=result), patch.object(setup, "dialog", return_value=False):
                self.assertFalse(setup.touch_id())

    def test_requires_completion_and_listed_print(self):
        finger = "right-thumb"
        for output, enrolled, success in [(b"enroll-completed", set(), False), (b"cancel", {finger.encode()}, False),
                                          (b"enroll-completed", {finger.encode()}, True)]:
            ui, reader = Mock(), Mock()
            ui.poll.return_value = None
            reader.returncode = 0
            reader.communicate.return_value = (output, b"")
            contexts = [Mock(__enter__=Mock(return_value=item), __exit__=Mock(return_value=None)) for item in (ui, reader)]
            with (patch.object(setup, "fingerprints", side_effect=[set(), enrolled]),
                  patch.object(subprocess, "Popen", side_effect=contexts) as popen):
                self.assertEqual(setup.enroll(finger), success)
                self.assertEqual(popen.call_args_list[1].args[0], ["/usr/bin/fprintd-enroll", "-f", finger])
        with (patch.object(setup, "fingerprints", return_value={finger.encode()}),
              patch.object(subprocess, "Popen") as popen):
            self.assertFalse(setup.enroll(finger))
            popen.assert_not_called()

    def test_incomplete_or_declined_never_requests_signing(self):
        for result in (None, b"password\n", b"unexpected\n", b"sealed\n"):
            with (patch.object(setup, "authorized", return_value=result) as action,
                  patch.object(setup, "dialog", return_value=False)):
                self.assertFalse(setup.protection())
                action.assert_called_once_with("check")
        with (patch.object(setup, "authorized", side_effect=[b"sealed\n", b"prepared\n"]) as action,
              patch.object(setup, "dialog", return_value=True)):
            self.assertTrue(setup.protection())
            self.assertEqual([call.args for call in action.call_args_list], [("check",), ("audit",)])


if __name__ == "__main__":
    unittest.main()
