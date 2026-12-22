# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Drive the ordinary Aurora text wizard on one private guest's virtual keyboard."""
import json
import re
import secrets
import socket
import subprocess
import time


def press(path, *keys, hold=40):
    """QEMU's send-key reaches tty1. Never forward host keyboard events."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as monitor:
        monitor.settimeout(10)
        monitor.connect(str(path))
        with monitor.makefile("rwb", buffering=0) as stream:
            assert "QMP" in json.loads(stream.readline())
            events = [{"type": "qcode", "data": key} for key in keys]
            for name, args in (("qmp_capabilities", {}), ("send-key", {"keys": events, "hold-time": hold})):
                monitor.sendall(json.dumps({"execute": name, "arguments": args}).encode() + b"\n")
                while True:
                    response = json.loads(stream.readline())
                    if "return" in response:
                        break
                    if "error" in response:
                        raise RuntimeError("virtual keyboard failed")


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


class Wizard:
    """A single throwaway guest, without a password argument or persisted state."""
    def __init__(self, qmp, slow):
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
        if b"Aurora secondary boot verified" not in log:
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
