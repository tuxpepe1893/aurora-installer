# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""First-login safety in a private synthetic root. No host devices or credentials."""
from contextlib import redirect_stdout
from io import StringIO
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid

BASE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BASE / "tools/linux-installer"))
try:
    import security
finally:
    sys.path.pop(0)

PRIMARY, ESP, BOOT, ROOT, LUKS, BOOTFS, ROOTFS, OLD_BOOT, OLD_ROOT = (
    str(uuid.UUID(int=i)) for i in range(1, 10))
CONTEXT = {"schema": 1, "board": "j313", "chip": "t8103",
           "primary_esp": PRIMARY, "fedora_esp": ESP, "root_partuuid": ROOT}
TREE = security.DT[1:]
CHOSEN = TREE + "/chosen/"
BINDING = "etc/aurora/secondary/"
STATE = "var/lib/aurora/firstboot/"
JOURNAL = "boot/omarchy/encrypt.state"
ARGS = " ".join(security.KERNEL_ARGS)
MOUNTS = (
    "31 1 0:25 /root / rw - btrfs /dev/mapper/root rw,subvol=/root\n"
    "32 31 259:6 / /boot rw - ext4 /dev/nvme0n1p6 rw\n"
    "33 32 259:5 / /boot/efi rw - vfat /dev/nvme0n1p5 rw\n"
)


class SecurityTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        # Stand in for root ownership only within the unprivileged test tree.
        self.enterContext(patch.object(security, "_root_owned",
                                       lambda info: info.st_uid == os.getuid() and not info.st_mode & 0o022))
        self.write(security.CONTEXT, json.dumps(CONTEXT))
        for key, value, index in (("primary", PRIMARY, 3), ("esp", ESP, 5),
                                  ("boot", BOOT, 6), ("root", ROOT, 7)):
            self.write(BINDING + key, value)
            self.link("dev/disk/by-partuuid/" + value, f"../../nvme0n1p{index}")
            self.write(f"sys/class/block/nvme0n1p{index}/dev", f"259:{index}\n")
        self.write(BINDING + "serial", "CAFE-ABCD")
        self.write(BINDING + "install-ids",
                   "format=1\nimage_esp_serial=FADE-0123\nesp_serial=CAFE-ABCD\n"
                   f"image_boot_uuid={OLD_BOOT}\nimage_root_uuid={OLD_ROOT}\n"
                   f"boot_partuuid={BOOT}\nroot_partuuid={ROOT}\nboot_uuid={BOOTFS}\nroot_uuid={ROOTFS}\n")
        for value, name in (("CAFE-ABCD", "nvme0n1p5"), (BOOTFS, "nvme0n1p6"), (ROOTFS, "dm-0")):
            self.link("dev/disk/by-uuid/" + value, "../../" + name)
        self.write(TREE + "/compatible", "apple,j313\0apple,t8103\0apple,arm-platform\0")
        self.write(CHOSEN + "u-boot,version", "U-Boot synthetic\0")
        self.write(CHOSEN + "aurora,efi-system-partition", PRIMARY.upper() + "\0")
        self.write(CHOSEN + "aurora,boot-security/policy", "off\0")
        self.write(CHOSEN + "aurora,os-fw-version", "27.2\0")
        self.write("proc/cmdline", "root=UUID=" + ROOTFS + " " + ARGS + "\n")
        self.where("sys/bus/platform/devices").mkdir(parents=True)
        self.write("proc/self/mountinfo", MOUNTS)
        self.link("dev/mapper/root", "../dm-0")
        self.write("sys/class/block/dm-0/dm/uuid", "CRYPT-LUKS2-" + uuid.UUID(LUKS).hex + "-root\n")
        self.link("sys/class/block/dm-0/slaves/nvme0n1p7", "../../nvme0n1p7")
        self.write(JOURNAL, f"format=1\nphase=finished\npartition={ROOT}\nluks_uuid={LUKS}\n")
        self.write(STATE + "disk-rekeyed", "rekeyed\n")
        self.write(STATE + "recovery-key-shown", "shown\n")
        for unit in ("aurora-stage2-commit.service", "aurora-stage2-guard.service",
                     "aurora-stage2-guard.timer"):
            self.write("etc/systemd/system/" + unit, b"")
        self.write("etc/sysconfig/update-aura", "# AURA_UPDATE_DISABLED=1\n\nAURA_UPDATE_DISABLED=1\n")
        for path, data in security.files().items():
            self.write(path, data)

    def where(self, name):
        return self.root / name.lstrip("/")

    def write(self, name, data):
        file = self.where(name)
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(data if isinstance(data, bytes) else data.encode("ascii"))
        file.chmod(0o644)

    def link(self, name, target):
        file = self.where(name)
        file.parent.mkdir(parents=True, exist_ok=True)
        file.unlink(missing_ok=True)
        file.symlink_to(target)

    def check(self, reason="shared-startup"):
        result = security._report(self.root)
        self.assertEqual(result["reason"], reason)
        self.assertEqual(result["status"], "secondary" if reason == "shared-startup" else "inconclusive")
        for action in ("automatic_unlock", "touch_id", "strict_sep"):
            self.assertEqual(result[action], "blocked")
        self.assertEqual(result["verified_boot"], "not-established")
        for private in (PRIMARY, ESP, BOOT, ROOT, LUKS, "CAFE-ABCD", "private-device"):
            self.assertNotIn(private, json.dumps(result))
        return result

    def test_install_files(self):
        files = security.files()
        self.assertEqual(len(files), len(security.UNITS) + 2)
        for unit in ("aurora-sep.service", "aurora-sep-identity-mirror.service",
                     "aurora-sep-ready.service", "aurora-secboot-adopt.service",
                     "aurora-touchid-setup.service", "aurora-fido.service"):
            self.assertEqual(files["/etc/systemd/system/" + unit], b"")
        for unit in ("aurora-firstboot.service", "aurora-disk-rekey.service",
                     "aurora-recovery-key.service", "fprintd.service"):
            self.assertNotIn("/etc/systemd/system/" + unit, files)
        self.assertIn(b"omit_dracutmodules", files["/etc/dracut.conf.d/99-aurora-secondary.conf"])
        self.assertEqual(files["/etc/modprobe.d/90-aurora-secondary.conf"], b"blacklist apple_sep\n")
        self.assertFalse(any("pam.d" in p or "authselect" in p for p in files))

    def test_complete_firstboot_still_shares_startup(self):
        report = self.check()
        self.assertEqual(report["firstboot"], "rekey-and-recovery-handoff-recorded")
        self.assertEqual(report["root"], "luks2-mapped")
        self.assertEqual(report["firmware"], "27.2-fedora-unqualified")
        self.assertEqual(report["sep"], "driver-blocked")
        self.write("proc/self/mountinfo", MOUNTS.replace("/dev/mapper/root", "/dev/dm-0"))
        self.write(CHOSEN + "asahi,efi-system-partition", PRIMARY)
        self.check()

    def test_absent_owner_evidence(self):
        self.where(STATE + "recovery-key-shown").unlink()
        self.assertEqual(self.check()["firstboot"], "completion-not-observed")
        original = security._read

        def private(path, **kwargs):
            if path.name == "disk-rekeyed":
                raise PermissionError("private-device")
            return original(path, **kwargs)

        with patch.object(security, "_read", private):
            self.assertEqual(self.check()["firstboot"], "manual-confirmation-required")

    def text_report(self, expected):
        stream = StringIO()
        with patch.object(security, "assess", return_value=expected), redirect_stdout(stream):
            self.assertEqual(security.main([]), 0 if expected["status"] == "secondary" else 1)
        return stream.getvalue()

    def test_no_cli_override_and_status_only(self):
        for valid in (True, False):
            if not valid:
                self.where(security.CONTEXT).unlink()
            expected = self.check("shared-startup" if valid else "evidence-unavailable")
            stream = StringIO()
            with patch.object(security, "assess", return_value=expected), redirect_stdout(stream):
                self.assertEqual(security.main(["--json"]), 0 if valid else 1)
            self.assertEqual(json.loads(stream.getvalue()), expected)
            message = self.text_report(expected)
            if valid:
                self.assertIn("The SEP driver is blocked.", message)
                self.assertIn("installer policy", message)
                self.assertIn("manual disk unlock", message)
            else:
                self.assertIn("evidence-unavailable", message)
                self.assertNotIn("driver is blocked", message)
                self.assertNotIn("Finish Fedora account setup", message)
        with patch("sys.stderr", StringIO()), patch.object(security, "assess") as observe:
            with self.assertRaises(SystemExit):
                security.main(["--root", "/tmp"])
            observe.assert_not_called()

    def test_invalid_context(self):
        for changes, reason in (({"schema": True}, "unsupported-context"), ({"primary_esp": ESP}, "stale-partition-binding"),
                                ({"verified": True}, "unsupported-context"), ({"chip": "t8112"}, "unsupported-machine"),
                                ({"root_partuuid": "private-device"}, "invalid-partition-binding")):
            self.write(security.CONTEXT, json.dumps(CONTEXT | changes))
            self.check(reason)
        self.write(security.CONTEXT, '{"schema":1,' + json.dumps(CONTEXT)[1:])
        self.check("ambiguous-context")

    def test_alias_or_stale_boot(self):
        self.write(BINDING + "boot", ESP)
        self.check("stale-partition-binding")
        self.write(BINDING + "boot", ROOTFS)
        self.link("dev/disk/by-partuuid/" + ROOTFS, "../../nvme0n1p6")
        self.check("stale-installation-record")

    def test_primary_and_policy(self):
        self.write(CHOSEN + "asahi,efi-system-partition", ESP)
        self.check("different-primary-esp")
        self.where(CHOSEN + "asahi,efi-system-partition").unlink()
        self.write(CHOSEN + "aurora,boot-security/policy", "enforce")
        self.check("unexpected-boot-policy")
        self.write(CHOSEN + "asahi,trial", "")
        self.check("pending-trial")
        self.write(TREE + "/compatible", "apple,j715\0apple,t8132")
        self.check("different-hardware")

    def test_legacy_or_conflicting_firmware(self):
        path = CHOSEN + "aurora,os-fw-version"
        self.where(path).unlink()
        self.assertEqual(self.check()["firmware"], "unsupported-or-unknown")
        self.write(path, "legacy")
        self.assertEqual(self.check()["firmware"], "unsupported-or-unknown")
        self.write(CHOSEN + "asahi,os-fw-version", "27.2")
        self.check("ambiguous-firmware")

    def test_unsafe_cmdline(self):
        for arg in security.KERNEL_ARGS:
            for bad in (ARGS.replace(arg, ""), ARGS + " " + arg):
                self.write("proc/cmdline", bad)
                self.check("missing-or-ambiguous-driver-block")
        self.write("proc/cmdline", ARGS + " module-blacklist=unexpected")
        self.check("missing-or-ambiguous-driver-block")
        self.write("proc/cmdline", ARGS + " apple-sep.os_uuid_hi=private-device")
        self.check("unexpected-identity-override")

    def test_live_driver_or_missing_mask(self):
        for path in ("sys/module/apple_sep", "dev/sep-bio", "dev/sep-key", "dev/sep-bio-rearm",
                     "sys/bus/platform/devices/dummy.sep/diag/keystore"):
            self.where(path).parent.mkdir(parents=True, exist_ok=True)
            os.mkfifo(self.where(path))
            self.check("sep-active-on-secondary")
            self.where(path).unlink()
        self.write("/etc/systemd/system/aurora-sep.service", "changed")
        self.check("isolation-files-changed")

    def test_inconclusive_is_not_inactive(self):
        self.write("sys/module/apple_sep", "private-device")
        message = self.text_report(self.check("sep-active-on-secondary"))
        self.assertIn("sep-active-on-secondary", message)
        self.assertIn("Stop", message)
        self.assertNotIn("blocked", message)
        self.assertNotIn("Finish Fedora account setup", message)
        self.assertNotIn("private-device", message)

    def test_wrong_esp_or_stale_serial(self):
        self.write("proc/self/mountinfo", MOUNTS.replace("259:5", "259:3"))
        self.check("wrong-boot-mount")
        self.write("proc/self/mountinfo", MOUNTS)
        self.write(BINDING + "serial", "CAFE-ABCE")
        self.check("wrong-efi-filesystem")

    def test_no_secondary_control_of_stage2(self):
        for name in security.STAGE2_MASKS:
            path = "etc/systemd/system/" + name
            self.write(path, "[Service]\n")
            self.check("stage2-mask-changed")
            self.write(path, "")
        for setting in ("# AURA_UPDATE_DISABLED=1\n", "AURA_UPDATE_DISABLED=\n",
                        "AURA_UPDATE_DISABLED=1\nAURA_UPDATE_DISABLED=1\n",
                        "AURA_UPDATE_DISABLED=1\nsource /private-device\n"):
            self.write("etc/sysconfig/update-aura", setting)
            self.check("stage2-update-setting-changed")

    def test_unmounted_or_overmounted(self):
        self.write("proc/self/mountinfo", MOUNTS.split("33 32")[0])
        self.check("missing-boot-mount")
        self.write("proc/self/mountinfo", MOUNTS + MOUNTS)
        self.check("ambiguous-mount")

    def test_wrong_subvolume_or_plain_root(self):
        self.write("proc/self/mountinfo", MOUNTS.replace("/root / rw", "/backup / rw"))
        self.check("wrong-volume-root")
        self.write("proc/self/mountinfo", MOUNTS.replace("/dev/mapper/root", "/dev/nvme0n1p7"))
        self.check("encrypted-root-not-confirmed")

    def test_conflicting_stores(self):
        self.link("dev/disk/by-partuuid/" + BOOT, "../../nvme1n1p6")
        self.check("ambiguous-disk")
        self.link("dev/disk/by-partuuid/" + BOOT, "../../nvme0n1p5")
        self.check("ambiguous-disk")

    def test_root_binding(self):
        self.link("dev/disk/by-uuid/" + ROOTFS, "../../dm-9")
        self.check("stale-filesystem-binding")
        self.link("sys/class/block/dm-0/slaves/nvme0n1p9", "../../nvme0n1p9")
        self.check("wrong-root-partition")

    def test_missing_or_stale_journal(self):
        data = self.where(JOURNAL).read_text()
        for bad in (data.replace("finished", "started"), data.replace(ROOT, ESP), data.replace(LUKS, ROOTFS)):
            self.write(JOURNAL, bad)
            self.check("firstboot-incomplete-or-stale")
        self.write(JOURNAL, data + "format=1\n")
        self.check("ambiguous-context")
        self.where(JOURNAL).unlink()
        self.assertEqual(self.check()["firstboot"], "completion-not-observed")

    def test_untrusted_receipts(self):
        self.where(JOURNAL).chmod(0o664)
        self.check("untrusted-installation-file")
        self.link(JOURNAL, "unrelated")
        self.check("untrusted-installation-file")
        self.where(security.CONTEXT).chmod(0o666)
        self.check("untrusted-installation-file")

    def test_never_reads_key_or_claims_seal(self):
        # Only check for leftover temporary files. Never open one.
        for name in (STATE + "luks-key", STATE + "rekey-in-progress", STATE + "disk-sealed",
                     STATE + "pending", "boot/omarchy/luks-key"):
            os.mkfifo(self.where(name))
            self.check("unexpected-firstboot-state")
            self.where(name).unlink()


if __name__ == "__main__":
    unittest.main()
