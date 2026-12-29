# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Check Plasma welcome or drive the text wizard inside one disposable guest."""
import json
import os
from pathlib import Path
import re
import secrets
import socket
import subprocess
import time


def _request(path, action, params):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as monitor:
        monitor.settimeout(10)
        monitor.connect(str(path))
        with monitor.makefile("rwb", buffering=0) as stream:
            assert "QMP" in json.loads(stream.readline())
            for name, args in (("qmp_capabilities", {}), (action, params)):
                monitor.sendall(json.dumps({"execute": name, "arguments": args}).encode() + b"\n")
                while True:
                    response = json.loads(stream.readline())
                    if "return" in response:
                        break
                    if "error" in response:
                        raise RuntimeError("guest monitor command failed")


def press(path, *keys, hold=40):
    """QEMU's send-key reaches tty1. Never forward host keyboard events."""
    events = [{"type": "qcode", "data": key} for key in keys]
    _request(path, "send-key", {"keys": events, "hold-time": hold})


def _caption(pixels, x, y, width, height):
    """Extract white lettering from the fixed 1280x800 Fedora KDE welcome page."""
    data = bytearray(f"P5\n{width * 3} {height * 3}\n255\n".encode())
    for row in range(y, y + height):
        line = bytearray()
        for col in range(x, x + width):
            offset = (row * 1280 + col) * 3
            line.extend((b"\0" if min(pixels[offset:offset + 3]) > 230 else b"\xff") * 3)
        data.extend(line * 3)
    result = subprocess.run(["tesseract", "stdin", "stdout", "-l", "eng", "--psm", "6"],
                            input=data, capture_output=True, check=True, timeout=15,
                            env=dict(os.environ, OMP_THREAD_LIMIT="1"))
    return b" ".join(result.stdout.split())


def welcome(frame):
    header = b"P6\n1280 800\n255\n"
    if not frame.startswith(header) or len(frame) != len(header) + 1280 * 800 * 3:
        return False
    pixels = frame[len(header):]
    return (b"Welcome to Plasma Desktop" in _caption(pixels, 480, 295, 320, 80)
            and b"Begin Setup" in _caption(pixels, 565, 369, 150, 50)
            and b"Aurora Fedora Remix" in _caption(pixels, 518, 730, 244, 48))


class Plasma:
    """Only observe the initial guest screen. Never type or export a frame."""
    def __init__(self, qmp):
        self.qmp = qmp
        self.next_check = 0

    def exercise(self, stage, log, proc):
        assert stage == "firstboot"
        if not bound(log, True) or b"conversion finished" not in log:
            return False
        if b"first-boot mode: text" in log:
            raise RuntimeError("expected graphical setup")
        if b"first-boot mode: account" not in log or b"Finished plasma-setup.service" not in log:
            return False
        if time.monotonic() < self.next_check:
            return False
        self.next_check = time.monotonic() + 5
        frame = Path("/tmp/welcome.ppm")
        try:
            _request(self.qmp, "screendump", {"filename": str(frame)})
            return frame.stat().st_size < 4 << 20 and welcome(frame.read_bytes())
        finally:
            frame.unlink(missing_ok=True)


def completed(log):
    """Require owner setup, cleanup and any post-greeter initrd regeneration."""
    service = b"Finished aurora-firstboot.service" in log or b"Finished Aurora first-boot setup" in log
    if not service or b"the recovery key was shown and its stored copies are gone" not in log:
        return False
    if b"the initrd rebuild with this installation's IDs runs after the greeter starts" in log:
        return any(marker in log for marker in (b"rebuilt the initrd with this installation's IDs",
                                                 b"another initrd rebuild already carried this installation's IDs",
                                                 b"Finished Rebuild the Aurora initrd with this installation's IDs"))
    return True


PRIMARY = b"aurora.picker_fixture=dec01222-abcd-4fff-beef-000000000006"


def bound(log, primary):
    if primary:
        return PRIMARY in log and b"Aurora secondary boot verified" not in log
    return b"Aurora secondary boot verified" in log and PRIMARY not in log


class Wizard:
    """A single throwaway guest, without a password argument or persisted state."""
    def __init__(self, qmp, slow, primary=False):
        self.primary = primary
        self.qmp = qmp
        self.delay = 20 if slow else 5
        self.user = "test" + secrets.token_hex(4)
        self.value = secrets.token_hex(16)
        self.next_input = None
        self.step = 0
        self.unlocked = set()
        self.deadlines = {}
        self.clean_stops = 0

    def type_line(self, text):
        for char in text:
            press(self.qmp, char)
            time.sleep(.1)
        press(self.qmp, "ret")

    def exercise(self, stage, log, proc):
        if not bound(log, self.primary):
            return False
        if stage == "firstboot" and b"conversion finished" not in log:
            return False
        now = time.monotonic()
        if now > self.deadlines.setdefault(stage, now + self.delay * (60 if stage == "firstboot" else 30)):
            raise RuntimeError("timeout waiting for wizard or initrd prompt")
        if stage != "firstboot":
            return self.unlock(stage, log, proc)
        mode = re.search(rb"first-boot mode:\s+([a-z-]+)[^a-z-]", log)
        if not mode:
            return False
        if mode[1] != b"text":
            raise RuntimeError("the guest did not start its text wizard")
        if completed(log):
            return True
        if b"login:" in log or b"Finished aurora-firstboot.service" in log:
            # The wizard no longer owns tty1. Do not type at a login prompt.
            return False
        if self.next_input is None:
            print("Running the disposable guest's Aurora text wizard", flush=True)
            self.next_input = time.monotonic() + self.delay
        if time.monotonic() < self.next_input:
            return False
        if self.step >= 32:
            raise RuntimeError("text wizard did not complete")
        # Like aurora-platform/tests/vm-firstboot.py, use the virtual keyboard
        # only for this text wizard. Enter accepts the default hostname, then
        # acknowledges the disposable key display and declines telemetry.
        fields = (self.user, "", self.value, self.value)
        self.type_line(fields[self.step] if self.step < len(fields) else "")
        self.step += 1
        self.next_input = time.monotonic() + (max(self.delay, 20) if self.step == 4 else self.delay)
        return False

    def unlock(self, stage, log, proc):
        """One attempt at the real initrd prompt. Never type at a user login."""
        if b"first-boot mode: text" in log or b"conversion finished" in log:
            raise RuntimeError("unexpected second owner setup or root conversion")
        if stage in self.unlocked:
            return True
        if b"login:" in log or b"Switching root." in log:
            raise RuntimeError("guest skipped the expected manual disk unlock")
        if b"Unlock Aurora root:" in log:
            proc.stdin.write(self.value.encode() + b"\n")
            proc.stdin.flush()
            self.unlocked.add(stage)
            print("Answered the disposable guest's disk prompt", flush=True)
        return False

    def shutdown(self, proc):
        """Request an ordinary systemd stop with the guest's own virtual keyboard."""
        time.sleep(5)
        press(self.qmp, "ctrl", "alt", "f3", hold=150)
        time.sleep(2)
        # Aurora's logind policy suspends on a tap and powers down on a
        # five-second hold. Use a virtual key, never a physical power button.
        press(self.qmp, "power", hold=7000)
        # Some service stop jobs take 90 seconds each. Once systemd reports
        # shutdown, let it finish rather than pressing keys or forcing a reset.
        signals = (b"Reached target shutdown.target", b"Reached target reboot.target",
                   b"Reached target poweroff.target", b"Starting systemd-reboot.service",
                   b"Starting systemd-poweroff.service", b"systemd-shutdown[",
                   b"reboot: Restarting system", b"reboot: Power down")
        for attempt in range(12):
            try:
                log, _ = proc.communicate(timeout=15 if attempt < 2 else 45)
            except subprocess.TimeoutExpired as timeout:
                log = timeout.output or b""
                if any(marker in log for marker in signals):
                    print("Waiting for final guest shutdown", flush=True)
                elif any(marker in log for marker in (b"Stopping ", b"Stopped target ", b"stop job")):
                    print("Waiting for normal service shutdown", flush=True)
                elif attempt == 0:
                    print("Requesting shutdown from a second virtual terminal", flush=True)
                    press(self.qmp, "ctrl", "alt", "f4", hold=150)
                    time.sleep(2)
                    press(self.qmp, "ctrl", "alt", "delete", hold=150)
                else:
                    print("No guest shutdown signal observed", flush=True)
                    return
                continue
            if proc.returncode or not any(marker in log for marker in signals):
                raise RuntimeError("normal guest shutdown was not confirmed")
            self.clean_stops += 1
            print("PASS systemd shutdown and guest exit", flush=True)
            return
        print("Guest shutdown exceeded the test deadline", flush=True)
