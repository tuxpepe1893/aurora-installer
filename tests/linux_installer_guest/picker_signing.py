# SPDX-License-Identifier: MIT
"""Only in the isolated VM's read-only Fedora chroot. Rehearse signing, never enrollment."""
import json
import os
from pathlib import Path
import runpy
import subprocess
import traceback
from unittest.mock import patch


def desktop():
    """Read installed files through the kernel, including compressed inline extents."""
    system = Path("/usr/lib/systemd/system")
    wanted = Path("/etc/systemd/system/multi-user.target.wants/plasma-setup.service")
    assert wanted.samefile(system / "plasma-setup.service")
    for name in ("plasma-setup", "aurora-firstboot", "aurora-touchid-setup",
                 "aurora-sep", "aurora-disk-rekey", "../user/aurora-recovery-key-show"):
        unit = (system / (name + ".service")).read_bytes()
        assert b"[Service]" in unit and b"ExecStart=" in unit
    assert not Path("/etc/plasma-setup-done").exists()
    automatic = Path("/etc/xdg/autostart/aurora-security.desktop").read_bytes()
    manual = Path("/usr/share/applications/aurora-security.desktop").read_bytes()
    assert b"Exec=/usr/libexec/aurora/security-setup --automatic\n" in automatic
    assert automatic.replace(b" --automatic\n", b"\n") == manual
    for binary in ("security-setup", "check-protection"):
        path = Path("/usr/libexec/aurora") / binary
        assert os.access(path, os.X_OK)
        compile(path.read_bytes(), str(path), "exec")
    print("PASS GUEST PLASMA SERVICES", flush=True)


def main():
    if not __debug__ or os.geteuid() != 0 or os.getppid() != 1 or __file__ != "/tmp/signing.py":
        raise SystemExit("synthetic signing guest only")
    assert "aurora_guest_deploy=signing" in Path("/proc/cmdline").read_text().split()
    assert not Path("/dev/nvme0n1").exists()
    for path in ("/", "/boot", "/boot/efi"):
        assert os.statvfs(path).f_flag & os.ST_RDONLY
    mounts = Path("/proc/self/mountinfo").read_text().splitlines()
    assert any(line.split()[4] == "/var/lib/aurora" and " - tmpfs " in line for line in mounts)
    assert not Path("/var/lib/aurora/secboot").exists()
    assert not Path("/proc/swaps").read_text().splitlines()[1:]
    desktop()
    module = runpy.run_path("/usr/libexec/aurora/check-protection")
    assert module["KEYS"] == Path("/var/lib/aurora/secboot/keys")
    assert module["AUDIT"] == Path("/var/lib/aurora/secboot/setup-audit")
    module["isolated"]()
    # The generic test runtime can be a newer kernel than the shipped Fedora
    # release. Select the one release present in the read-only Boot image.
    kernel, = Path("/boot").glob("vmlinuz-*")
    release = kernel.name.removeprefix("vmlinuz-")
    actual = os.uname()
    with patch.object(os, "uname", return_value=os.uname_result(
            (actual.sysname, actual.nodename, release, actual.version, actual.machine))):
        module["prepare"]()
    audit = module["AUDIT"]
    files = json.loads((audit / "prepared.json").read_bytes())
    assert set(files) == {"stage1-audit.macho", "stage1-stock.macho", "fedora.efi", "boot.bin"}
    assert all(module["fingerprint"](audit / name) == value for name, value in files.items())
    assert files["stage1-audit.macho"] != files["stage1-stock.macho"]
    assert files["boot.bin"] != module["fingerprint"](Path("/boot/efi/m1n1/boot.bin"))
    assert all((module["KEYS"] / name).stat().st_mode & 0o777 == 0o600
               for name in ("PK.key", "KEK.key", "db.key", "stage2.key"))
    module["isolated"]()


if __name__ == "__main__":
    try:
        main()
    except BaseException as error:
        # Report the failing line or known tool name only. No logs or keys leave the guest.
        site = traceback.extract_tb(error.__traceback__)[-1]
        line = site.lineno
        name = "protection" if site.filename.endswith("check-protection") else "signing"
        if isinstance(error, subprocess.CalledProcessError):
            name = {("status", "--json"): "status", ("keys", "create"): "keys",
                    ("uki", "build"): "uki", ("uki", "verify"): "verify_uki",
                    ("stage2", "sign"): "stage_two", ("stage2", "verify"): "verify_stage_two",
                    ("stage1", "build"): "stage_one"}.get(tuple(error.cmd[3:5]), name)
        print(f"STOP GUEST {name}.py:{line}", flush=True)
        raise SystemExit(1) from None
