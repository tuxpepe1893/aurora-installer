# SPDX-License-Identifier: MIT
"""Real fprintd CLI against a synthetic reader in an isolated test namespace only."""
import os
from pathlib import Path
import pwd
import runpy
import subprocess
import threading
from unittest.mock import Mock, patch

if (__file__ != "/fixture.py" or not __debug__ or os.geteuid() == 0 or Path("/sys/class").exists()
        or Path("/run/dbus").exists() or Path("/dev/sep-bio").exists() or Path("/dev/bus").exists()
        or pwd.getpwuid(os.getuid()).pw_name != "fixture"
        or Path("/etc/machine-id").read_text().strip() != "a6b7c8d9e0f14a6a83cbb33211223344"
        or not os.environ.get("DBUS_SESSION_BUS_ADDRESS", "").startswith("unix:")
        or "DBUS_SYSTEM_BUS_ADDRESS" in os.environ):
    raise SystemExit("only run through the unprivileged isolated test launcher")

# dbus-run-session started inside the new mount and network namespaces. No
# system or desktop socket is available here. Never connect to a host bus.
os.environ["DBUS_SYSTEM_BUS_ADDRESS"] = os.environ["DBUS_SESSION_BUS_ADDRESS"]
import dbus
import dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib

SERVICE = "net.reactivated.Fprint"
MANAGER = SERVICE + ".Manager"
DEVICE = SERVICE + ".Device"
READER = "/net/reactivated/Fprint/Device/0"
PROPERTIES = "org.freedesktop.DBus.Properties"


class Manager(dbus.service.Object):
    @dbus.service.method(MANAGER, out_signature="ao")
    def GetDevices(self):
        return [READER]

    @dbus.service.method(MANAGER, out_signature="o")
    def GetDefaultDevice(self):
        return READER


class Reader(dbus.service.Object):
    def __init__(self, name):
        super().__init__(name, READER)
        self.enrolled = []
        self.results = []
        self.claimed = False

    @dbus.service.method(PROPERTIES, in_signature="s", out_signature="a{sv}")
    def GetAll(self, interface):
        assert interface == DEVICE
        return {"name": "Synthetic fixture", "scan-type": "press", "num-enroll-stages": dbus.Int32(2)}

    @dbus.service.method(DEVICE, in_signature="s", out_signature="as")
    def ListEnrolledFingers(self, username):
        assert username == "fixture"
        if not self.enrolled:
            raise dbus.DBusException("Empty reader", name=SERVICE + ".Error.NoEnrolledPrints")
        return self.enrolled

    @dbus.service.method(DEVICE, in_signature="s")
    def Claim(self, username):
        assert not self.claimed and username == ""
        self.claimed = True

    @dbus.service.signal(DEVICE, signature="sb")
    def EnrollStatus(self, status, done):
        pass

    @dbus.service.method(DEVICE, in_signature="s")
    def EnrollStart(self, finger):
        assert self.claimed and finger == "right-index-finger" and not self.enrolled

        def complete():
            self.EnrollStatus("enroll-stage-passed", False)
            if self.results:
                self.enrolled.append(str(finger))
                self.results.append("enroll-completed")
            else:
                self.results.append("enroll-failed")
            self.EnrollStatus(self.results[-1], True)
            return False

        GLib.timeout_add(50, complete)

    @dbus.service.method(DEVICE)
    def EnrollStop(self):
        assert self.claimed

    @dbus.service.method(DEVICE)
    def Release(self):
        assert self.claimed
        self.claimed = False


def exercise():
    # Replace only the progress window. The reader commands, response parsing,
    # process termination and independent listing all run as on the image.
    companion = runpy.run_path("/setup.py")
    real = subprocess.Popen
    cancel = True

    def launch(args, *rest, **kwargs):
        if args[0] == "/usr/bin/zenity":
            panel = Mock()
            panel.poll.return_value = 0 if cancel else None
            return Mock(__enter__=Mock(return_value=panel), __exit__=Mock(return_value=None))
        assert args[0] in ("/usr/bin/fprintd-enroll", "/usr/bin/fprintd-list")
        return real(args, *rest, **kwargs)

    with patch.object(subprocess, "Popen", side_effect=launch):
        finger = "right-index-finger"
        assert companion["fingerprints"]() == set()
        assert not companion["enroll"](finger)
        cancel = False
        assert not companion["enroll"](finger)
        assert companion["fingerprints"]() == set()
        assert companion["enroll"](finger)
        assert companion["fingerprints"]() == {finger.encode()}
        assert not companion["enroll"](finger)
        assert companion["touch_id"]()


def main():
    DBusGMainLoop(set_as_default=True)
    bus = dbus.SessionBus(private=True)
    name = dbus.service.BusName(SERVICE, bus=bus, do_not_queue=True)
    manager = Manager(name, "/net/reactivated/Fprint/Manager")
    reader = Reader(name)
    loop = GLib.MainLoop()
    worker = threading.Thread(target=loop.run, daemon=True)
    worker.start()
    try:
        exercise()
        assert not reader.claimed and reader.results == ["enroll-failed", "enroll-completed"]
    finally:
        loop.quit()
        worker.join(timeout=2)
        manager.remove_from_connection()
        reader.remove_from_connection()
        del manager, reader, name
        bus.close()


if __name__ == "__main__":
    main()
