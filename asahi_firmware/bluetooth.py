# SPDX-License-Identifier: MIT
import logging, os, os.path, re, sys
from collections import namedtuple, defaultdict

from .core import FWFile, is_macos_sidecar

log = logging.getLogger("asahi_firmware.bluetooth")

BluetoothChip = namedtuple(
    "BluetoothChip", ("chip", "stepping", "board_type", "vendor")
)

# 13.5 is missing PTBs for these. 4388B0 probably never shipped to end users here.
INCOMPLETE_CHIPS = set([
    ('4388', 'b0', 'apple,tokara'),
    ('4388', 'b0', 'apple,amami'),
])

class BluetoothFWCollection(object):
    # The module vendor is the OTP value brcm,bt names the firmware by. M4
    # Pro and M4 Max (BCM4388C2) modules come from AMKOR or USI; the native
    # collector (BroadcomFirmware.bluetooth) maps the same names.
    VENDORMAP = {
        "AMKOR": "a",
        "MUR": "m",
        "USI": "u",
        "GEN": None,
    }
    STRIP_SUFFIXES = [
        "ES2"
    ]

    def __init__(self, source_path):
        self.fwfiles = defaultdict(lambda: [None, None])
        self.load(source_path)

    def load(self, source_path):
        for fname in os.listdir(source_path):
            if is_macos_sidecar(fname):
                continue
            root, ext = os.path.splitext(fname)

            # index for bin and ptb inside self.fwfiles
            if ext == ".bin":
                idx = 0
            elif ext == ".ptb":
                idx = 1
            else:
                # skip firmware for older (UART) chips
                continue

            # skip T2 _DEV firmware
            if "_DEV" in root:
                continue

            chip = self.parse_fname(root)
            if chip is None:
                continue

            if self.fwfiles[chip][idx] is not None:
                log.warning("Skipping a duplicate Bluetooth archive entry.")
                continue

            path = os.path.join(source_path, fname)
            if not os.path.isfile(path):
                log.warning("Skipping a Bluetooth archive entry that is not a regular file.")
                continue
            with open(path, "rb") as f:
                data = f.read()

            self.fwfiles[chip][idx] = FWFile(fname, data)

    def parse_fname(self, fname):
        fname = fname.split("_")

        match = re.fullmatch("bcm(43[0-9]{2})([a-z][0-9])", fname[0].lower())
        if not match:
            log.warning("Skipping an unrecognized Bluetooth archive entry. The converter cannot check requirements for this Mac.")
            return None
        chip, stepping = match.groups()

        # board type is either preceded by PCIE_macOS or by PCIE
        try:
            pcie_offset = fname.index("PCIE")
        except:
            log.warning("Skipping a Bluetooth archive entry with no board type.")
            return None

        bt_offset = pcie_offset + 1
        if fname[bt_offset:bt_offset + 1] == ["macOS"]:
            bt_offset += 1

        # 4388 has this extra prefix, meh
        if fname[bt_offset:bt_offset + 1] == ["Willamette"]:
            bt_offset += 1

        if bt_offset >= len(fname) or not fname[bt_offset]:
            log.warning("Skipping a Bluetooth archive entry with no board type.")
            return None

        board_type = fname[bt_offset]

        # Remove the suffix as a whole. (str.rstrip() takes a set of
        # characters: it also ate the end of names like MALDIVES.)
        for i in self.STRIP_SUFFIXES:
            if board_type.endswith(i) and len(board_type) > len(i):
                board_type = board_type[:-len(i)]
        board_type = "apple," + board_type.lower()

        # make sure we can identify exactly one vendor
        otp_values = set()
        for vendor, otp_value in self.VENDORMAP.items():
            if vendor in fname:
                otp_values.add(otp_value)
        if len(otp_values) != 1:
            log.warning("Skipping a Bluetooth archive entry with an unknown or ambiguous vendor.")
            return None
        vendor = otp_values.pop()

        return BluetoothChip(
            chip=chip, stepping=stepping, board_type=board_type, vendor=vendor
        )

    def files(self):
        for chip, (bin, ptb) in self.fwfiles.items():
            fname_base = f"brcm/brcmbt{chip.chip}{chip.stepping}-{chip.board_type}"
            if chip.vendor is not None:
                fname_base += f"-{chip.vendor}"

            if bin is None:
                log.warning("A Bluetooth variant in the archive lacks a firmware image.")
                continue
            else:
                yield fname_base + ".bin", bin

            if ptb is None:
                if (chip.chip, chip.stepping, chip.board_type) not in INCOMPLETE_CHIPS:
                    log.warning("A Bluetooth variant in the archive lacks a PTB file.")
                continue
            else:
                yield fname_base + ".ptb", ptb


if __name__ == "__main__":
    col = BluetoothFWCollection(sys.argv[1])

    if len(sys.argv) > 2:
        from . import FWPackage

        pkg = FWPackage(sys.argv[2])
        pkg.add_files(sorted(col.files()))
        pkg.close()

        for i in pkg.manifest:
            print(i)
    else:
        for name, fwfile in col.files():
            print(name, f"{fwfile.name} ({len(fwfile.data)} bytes)")
