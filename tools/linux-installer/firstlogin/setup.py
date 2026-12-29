#!/usr/bin/python3 -I
# SPDX-License-Identifier: MIT
"""Run after Plasma created the owner. All biometric operations belong to fprintd."""
import os
from pathlib import Path
import pwd
import re
import subprocess
import sys
import time

TITLE = "Aurora Security Setup"
CHECKER = "/usr/libexec/aurora/check-protection"
FINGERS = ("right-index-finger", "left-index-finger", "right-thumb", "left-thumb")


def dialog(*args):
    return subprocess.run(["/usr/bin/kdialog", "--title", TITLE, *args],
                          stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL).returncode == 0


def run(args, timeout=35):
    try:
        result = subprocess.run(args, capture_output=True, timeout=timeout, stdin=subprocess.DEVNULL,
                                env={**os.environ, "LC_ALL": "C"})
        return result.stdout if result.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired):
        return None


def local_session():
    """Plasma can launch autostart units without exporting XDG_SEAT."""
    if os.getuid() != 1000 or os.geteuid() != os.getuid():
        return False
    session = run(["/usr/bin/loginctl", "show-user", "1000", "-p", "Display", "--value"])
    if not session or not re.fullmatch(rb"[A-Za-z0-9]{1,32}", session.strip()):
        return False
    fields = run(["/usr/bin/loginctl", "show-session", session.strip().decode("ascii"),
                  "-p", "User", "-p", "Active", "-p", "Remote", "-p", "Seat", "-p", "Type"])
    active = set((fields or b"").splitlines())
    return ({b"User=1000", b"Seat=seat0", b"Active=yes", b"Remote=no"} <= active
            and bool({b"Type=wayland", b"Type=x11"} & active))


def wait_for_owner():
    # The stock password hook can still be rekeying when the desktop opens.
    # Let it show and retire its recovery key first. Never read the key.
    time.sleep(5)
    for _ in range(150):
        working = run(["/usr/bin/systemctl", "is-active", "aurora-disk-rekey.service"])
        showing = run(["/usr/bin/systemctl", "--user", "is-active", "aurora-recovery-key-show.service"])
        if (working is None and showing is None
                and not os.path.lexists("/run/aurora-recovery-key/key")):
            return True
        time.sleep(2)
    return False


def fingerprints():
    user = pwd.getpwuid(os.getuid()).pw_name
    data = run(["/usr/bin/fprintd-list", user])
    if not data or b"No devices available" in data:
        return None
    return set(re.findall(rb"\b(?:left|right)-(?:thumb|(?:index|middle|ring|little)-finger)\b", data))


def enroll(finger):
    """A cancelled dialog ends the current fprintd request. Never replace an existing print."""
    previous = fingerprints()
    if previous is None or finger.encode() in previous:
        return False
    with subprocess.Popen(["/usr/bin/zenity", "--progress", "--pulsate", "--auto-close",
                           "--title=Set up Touch ID", "--width=430",
                           "--text=Touch the sensor lightly, lift your finger, then repeat.\n"
                           "Move your finger a little each time. Do not press the power button."],
                          stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as ui:
        try:
            with subprocess.Popen(["/usr/bin/fprintd-enroll", "-f", finger],
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                  env={**os.environ, "LC_ALL": "C"}) as reader:
                try:
                    end = time.monotonic() + 100
                    while ui.poll() is None and time.monotonic() < end:
                        try:
                            output = reader.communicate(timeout=0.25)[0]
                            return (reader.returncode == 0 and b"enroll-completed" in output
                                    and finger.encode() in (fingerprints() or set()))
                        except subprocess.TimeoutExpired:
                            continue
                    return False
                finally:
                    if reader.poll() is None:
                        reader.kill()
        finally:
            if ui.poll() is None:
                ui.terminate()


def touch_id():
    if fingerprints():
        return True
    while dialog("--yes-label", "Set up Touch ID", "--no-label", "Later", "--yesno",
                 "Use your fingerprint for supported authorization prompts in Fedora?\n\n"
                 "Keep your password. You still need it to unlock the disk."):
        choice = run(["/usr/bin/kdialog", "--title", "Set up Touch ID", "--menu", "Choose a finger",
                      *[s for name in FINGERS for s in (name, name.replace("-", " ").capitalize())]], 300)
        if choice is None:
            return False
        finger = choice.decode("ascii", "ignore").strip()
        if finger in FINGERS and enroll(finger):
            dialog("--msgbox", "Touch ID is ready. Manage fingerprints in System Settings under Users.")
            return True
        dialog("--sorry", "Enrollment could not be confirmed. Check the Touch ID sensor and try again. "
               "Any existing fingerprints are preserved.")
    return False


def authorized(action):
    args = ["/usr/bin/pkexec", "--disable-internal-agent", CHECKER, action]
    if action != "audit":
        return run(args, 180)
    with subprocess.Popen(["/usr/bin/zenity", "--progress", "--pulsate", "--auto-close", "--no-cancel",
                           "--title=" + TITLE, "--width=440",
                           "--text=Preparing and verifying owner-signed files on the encrypted disk…"],
                          stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as ui:
        try:
            return run(args, 900)
        finally:
            if ui.poll() is None:
                ui.terminate()


def protection():
    result = authorized("check")
    if result == b"password\n":
        dialog("--sorry", "This disk uses password-based LUKS2. Secure Enclave protection is unavailable. "
               "Keep the recovery key offline. Check the SEP service before relying on hardware protection.")
        return False
    if result not in (b"sealed\n", b"prepared\n"):
        dialog("--sorry", "Disk protection could not be confirmed. Finish the password and recovery key steps "
               "and reopen Aurora Security Setup. No startup changes were requested.")
        return False
    if result == b"sealed\n":
        if not dialog("--yes-label", "Prepare audit", "--no-label", "Later", "--yesno",
                      "LUKS2 has Secure Enclave tokens for your account and recovery key.\n\n"
                      "Prepare owner signing keys, a signed kernel and startup software on this encrypted disk? "
                      "Continue only on a trusted first boot with a verified backup and independent Recovery. "
                      "The Mac will keep its current startup policy."):
            return False
        if authorized("audit") != b"prepared\n":
            dialog("--sorry", "Startup preparation stopped. Check your backup and Aurora security status. "
                   "Keep the existing boot policy and any local keys.")
            return False
    dialog("--msgbox", "Secure Enclave disk tokens verified. Keep your recovery key and a separate offline "
           "backup of your owner keys.\n\nSigned files are prepared for review. Secure Boot enforcement is "
           "still off. It requires owner approval in Recovery, a verified audit boot and a tested fallback.")
    return True


def main():
    if (not local_session()
            or b"apple,j313" not in Path("/sys/firmware/devicetree/base/compatible").read_bytes().split(b"\0")
            or sys.argv[1:] not in ([], ["--automatic"])):
        return
    marker = Path.home() / ".local/state/aurora/security-setup-dismissed"
    if sys.argv[1:] and (marker.exists() or not wait_for_owner() or not local_session()):
        return
    enrolled = touch_id()
    complete = protection() and enrolled
    if not complete and dialog("--yes-label", "Remind me", "--no-label", "Dismiss", "--yesno",
                               "Continue setup the next time you sign in? You can also open Aurora Security Setup "
                               "from the application menu."):
        marker.unlink(missing_ok=True)
    else:
        marker.parent.mkdir(parents=True, exist_ok=True)
        marker.touch(mode=0o600, exist_ok=True)


if __name__ == "__main__":
    main()
