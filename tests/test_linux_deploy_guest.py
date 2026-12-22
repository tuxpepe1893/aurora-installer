# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Opt-in ARM64 Fedora deployment. See linux_installer_guest/README.md."""
from contextlib import contextmanager
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
try:
    from linux_installer_guest import drive, wizard
finally:
    sys.path.pop(0)


@contextmanager
def regular(path):
    """Accept only unambiguous local input files, never a device or a symlink."""
    path = Path(path).absolute()
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or path.resolve(strict=True) != path:
        raise ValueError("supply a regular file with no symlinks")
    fd = os.open(path, os.O_PATH | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        if not os.path.samestat(info, os.fstat(fd)):
            raise ValueError("input changed before use")
        yield fd
    finally:
        os.close(fd)


def pin(value):
    if not re.fullmatch("[a-f0-9]{64}", value):
        raise ValueError("supply the trusted lower-case SHA-256")
    return value


class HarnessTests(unittest.TestCase):
    @unittest.skipUnless(hasattr(os, "O_PATH"), "Linux file descriptor binding")
    def test_files_only(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            file = root / "input"
            file.touch()
            (root / "link").symlink_to(file)
            (root / "parent").symlink_to(root)
            with regular(file) as fd:
                original = file.stat()
                file.unlink()
                file.touch()
                self.assertTrue(os.path.samestat(os.fstat(fd), original))
                self.assertFalse(os.path.samestat(os.fstat(fd), file.stat()))
            for invalid in (root, root / "link", root / "parent/input", "/dev/null"):
                with self.assertRaises(ValueError), regular(invalid):
                    self.fail("accepted an unsafe input")

    def test_fingerprints(self):
        self.assertEqual(pin("a" * 64), "a" * 64)
        for invalid in ("", "a" * 63, "a" * 65, "z" * 64):
            with self.assertRaises(ValueError):
                pin(invalid)

    def test_setup_signals(self):
        done = (b"Finished aurora-firstboot.service\n"
                b"the recovery key was shown and its stored copies are gone")
        self.assertFalse(wizard.completed(b"Finished aurora-firstboot.service"))
        self.assertTrue(wizard.completed(done))
        deferred = done + b"the initrd rebuild with this installation's IDs runs after the greeter starts"
        self.assertFalse(wizard.completed(deferred))
        self.assertTrue(wizard.completed(deferred + b"rebuilt the initrd with this installation's IDs"))

    def test_no_input_at_login(self):
        setup = wizard.Wizard(None, False)
        for activity in (b"login:", b"Switching root.", b"first-boot mode: text"):
            with self.assertRaises(RuntimeError):
                setup.unlock("thirdboot", b"Unlock Aurora root:" + activity, None)

    def test_wizard_requires_verified_guest_and_text_mode(self):
        setup = wizard.Wizard(None, False)
        self.assertFalse(setup.exercise("firstboot", b"first-boot mode: text\n", None))
        self.assertFalse(setup.exercise("secondboot", b"Unlock Aurora root:", None))
        signals = b"Aurora secondary boot verified\nconversion finished\n"
        with self.assertRaises(RuntimeError):
            setup.exercise("firstboot", signals + b"first-boot mode: account\n", None)

    def test_shutdown_needs_guest_confirmation(self):
        setup = wizard.Wizard(None, False)
        proc = Mock(returncode=0)
        proc.communicate.return_value = (b"", None)
        with patch.object(wizard, "press"), patch.object(wizard.time, "sleep"):
            with self.assertRaises(RuntimeError):
                setup.shutdown(proc)
        self.assertEqual(setup.clean_stops, 0)

    def test_boot_signals(self):
        first = b"encrypting in place\nconversion finished\n"
        second = (b"Aurora secondary boot verified\nReached target graphical.target\n"
                  b"Startup finished\nlogin: ")
        self.assertFalse(drive.booted(first, True))
        self.assertFalse(drive.booted(second, True))
        self.assertTrue(drive.booted(first + second, True))
        self.assertTrue(drive.booted(second, False))
        with self.assertRaises(RuntimeError):
            drive.booted(first + second, False)


@unittest.skipUnless(os.environ.get("AURORA_DEPLOY_QEMU") == "1", "opt-in Fedora ARM64 deployment")
class DeployGuestTests(unittest.TestCase):
    def test_direct(self):
        self.exercise("direct")

    def test_interrupted(self):
        self.exercise("interrupted")

    @unittest.skipUnless(os.environ.get("AURORA_DEPLOY_REKEY_QEMU") == "1", "opt-in text wizard and rekey")
    def test_rekey(self):
        self.exercise("rekey")

    def exercise(self, mode):
        self.assertNotEqual(os.geteuid(), 0, "run unprivileged")
        scratch = Path(os.environ["AURORA_DEPLOY_SCRATCH"]).absolute()
        self.assertEqual(scratch.resolve(strict=True), scratch)
        self.assertTrue(scratch.is_dir())
        self.assertEqual(scratch.stat().st_uid, os.geteuid())
        self.assertFalse(scratch.stat().st_mode & 0o077, "use a private scratch directory")
        self.assertGreater(shutil.disk_usage(scratch).free, 30 << 30, "need 30 GiB in scratch")
        manifest_pin = pin(os.environ["AURORA_DEPLOY_MANIFEST_SHA256"])
        runtime_pin = pin(os.environ["AURORA_DEPLOY_RUNTIME_SHA256"])
        # A new mount, network, user and PID namespace for each case. No host
        # disk nodes, system configuration, home directory or network mounts.
        command = ["/usr/bin/bwrap", "--die-with-parent", "--unshare-all", "--new-session",
                   "--cap-drop", "ALL", "--ro-bind", "/usr", "/usr", "--tmpfs", "/usr/lib/sysimage",
                   "--dev", "/dev", "--proc", "/proc", "--size", str(2 << 30), "--tmpfs", "/tmp",
                   "--tmpfs", "/sys", "--tmpfs", "/etc", "--tmpfs", "/var", "--tmpfs", "/run",
                   "--clearenv", "--setenv", "PATH", "/usr/bin:/usr/sbin:/bin:/sbin",
                   "--setenv", "HOME", "/tmp", "--setenv", "LC_ALL", "C.UTF-8",
                   "--setenv", "TMPDIR", "/tmp"]
        for directory in ("bin", "sbin", "lib", "lib64"):
            command.extend(["--symlink", "usr/" + directory, "/" + directory])
        for file in ("/etc/ld.so.cache", "/etc/alternatives"):
            if Path(file).exists():
                command.extend(["--ro-bind", file, file])
        if (os.uname().machine == "aarch64" and os.access("/dev/kvm", os.R_OK | os.W_OK)
                and os.environ.get("AURORA_DEPLOY_TCG") != "1"):
            command.extend(["--dev-bind", "/dev/kvm", "/dev/kvm"])
        with (regular(os.environ["AURORA_DEPLOY_IMAGE"]) as media,
              regular(os.environ["AURORA_DEPLOY_RUNTIME"]) as runtime,
              tempfile.TemporaryDirectory(dir=scratch) as work):
            command.extend(["--ro-bind", ROOT, "/src", "--dir", "/in",
                            "--ro-bind-fd", str(media), "/in/media.img",
                            "--ro-bind-fd", str(runtime), "/in/runtime.zip",
                            "--bind", work, "/lab", "--chdir", "/lab",
                            "/usr/bin/python3", "-IB", "/src/tests/linux_installer_guest/drive.py",
                            mode, manifest_pin, runtime_pin])
            result = subprocess.run(command, stdin=subprocess.DEVNULL, pass_fds=(media, runtime))
            self.assertEqual(result.returncode, 0, "isolated deployment failed")


if __name__ == "__main__":
    unittest.main()
