# SPDX-License-Identifier: MIT
import struct, os, re, stat, logging
from collections import namedtuple
from .core import FWFile, is_macos_sidecar

SetFile = namedtuple('SetFile', ['sensor', 'magic', 'name', 'size', 'file_size'], defaults=[None])

ISP_PREFIX = "apple/isp_"
ISP_ANE_BOARD_RE = re.compile(r"\A[a-z][a-z0-9]{0,31}\Z")
ISP_ANE_FILENAME = "ispane.afpp"
ISP_ANE_MAX_BYTES = 64 << 20
ISP_SETFILE_ALIGNMENT = 0x1000
ISP_SETFILES = [
    SetFile(0x248, 0x18200103, "1820_01XX", 0x442c),
    SetFile(0x248, 0x18220201, "1822_02XX", 0x442c),
    # SetFile(0x343, 0x52210211, "5221_02XX", 0x4870),
    # SetFile(0x354, 0x92510208, "9251_02XX", 0xa5ec),
    # SetFile(0x356, 0x48200107, "4820_01XX", 0x9324),
    # SetFile(0x356, 0x48200206, "4820_02XX", 0x9324),
    SetFile(0x364, 0x87200103, "8720_01XX", 0x36ac),
    SetFile(0x364, 0x87230101, "8723_01XX", 0x361c),
    # SetFile(0x372, 0x38200108, "3820_01XX", 0xfdb0),
    # SetFile(0x372, 0x38200205, "3820_02XX", 0xfdb0),
    # SetFile(0x372, 0x38201104, "3820_11XX", 0xfdb0),
    # SetFile(0x372, 0x38201204, "3820_12XX", 0xfdb0),
    # SetFile(0x405, 0x97200102, "9720_01XX", 0x92c8),
    # SetFile(0x405, 0x97210102, "9721_01XX", 0x9818),
    # SetFile(0x405, 0x97230101, "9723_01XX", 0x92c8),
    # SetFile(0x414, 0x25200102, "2520_01XX", 0xa444),
    # SetFile(0x503, 0x78200109, "7820_01XX", 0xb268),
    # SetFile(0x503, 0x78200206, "7820_02XX", 0xb268),
    # SetFile(0x505, 0x39210102, "3921_01XX", 0x89b0),
    # SetFile(0x514, 0x28200108, "2820_01XX", 0xa198),
    # SetFile(0x514, 0x28200205, "2820_02XX", 0xa198),
    # SetFile(0x514, 0x28200305, "2820_03XX", 0xa198),
    # SetFile(0x514, 0x28200405, "2820_04XX", 0xa198),
    SetFile(0x558, 0x19210106, "1921_01XX", 0xad40),
    SetFile(0x558, 0x19220201, "1922_02XX", 0xad40),
    SetFile(0x558, 0x19250306, "1925_03XX", 0xcbc0, 0xcba6),
    SetFile(0x958, 0x22240106, "2224_01XX", 0x6ff4),
    SetFile(0x958, 0x22260101, "2226_01XX", 0x7040),
    SetFile(0x958, 0x22260201, "2226_02XX", 0x7000),
    # SetFile(0x603, 0x79200109, "7920_01XX", 0xad2c),
    # SetFile(0x603, 0x79200205, "7920_02XX", 0xad2c),
    # SetFile(0x603, 0x79210104, "7921_01XX", 0xad90),
    # SetFile(0x613, 0x49200108, "4920_01XX", 0x9324),
    # SetFile(0x613, 0x49200204, "4920_02XX", 0x9324),
    # SetFile(0x614, 0x29210107, "2921_01XX", 0xed6c),
    # SetFile(0x614, 0x29210202, "2921_02XX", 0xed6c),
    # SetFile(0x614, 0x29220201, "2922_02XX", 0xed6c),
    # SetFile(0x633, 0x36220111, "3622_01XX", 0x100d4),
    # SetFile(0x703, 0x77210106, "7721_01XX", 0x936c),
    # SetFile(0x703, 0x77220106, "7722_01XX", 0xac20),
    # SetFile(0x713, 0x47210107, "4721_01XX", 0x936c),
    # SetFile(0x713, 0x47220109, "4722_01XX", 0x9218),
    # SetFile(0x714, 0x20220107, "2022_01XX", 0xa198),
    # SetFile(0x772, 0x37210106, "3721_01XX", 0xfdf8),
    # SetFile(0x772, 0x37211106, "3721_11XX", 0xfe14),
    # SetFile(0x772, 0x37220104, "3722_01XX", 0xfca4),
    # SetFile(0x772, 0x37230106, "3723_01XX", 0xfca4),
    # SetFile(0x814, 0x21230101, "2123_01XX", 0xed54),
    # SetFile(0x853, 0x76220112, "7622_01XX", 0x247f8),
    # SetFile(0x913, 0x75230107, "7523_01XX", 0x247f8),
    # SetFile(0xd56, 0x62210102, "6221_01XX", 0x1b80),
    # SetFile(0xd56, 0x62220102, "6222_01XX", 0x1b80),
]
ISP_SETFILE_MAP = {s.magic: s for s in ISP_SETFILES}
ISP_SETFILE_COUNT = len(ISP_SETFILES)
assert len(ISP_SETFILE_MAP) == ISP_SETFILE_COUNT

log = logging.getLogger("asahi_firmware.isp")

def round_up(x, y):
    return ((x + (y - 1)) & (-y))

def isp_setfile_header_check(hdr):
    return (
        (hdr[2] == 0x0) and
        (hdr[3] == 0x0) and
        (hdr[4] & 0xff000000 == hdr[4]) and (hdr[4]) and
        (hdr[5] & 0xffff0000 == hdr[5]) and (hdr[5]) and
        (hdr[6] == 0x0) and
        (hdr[7] == 0x3c00000)
    )

def isp_ane_firmware_name(board):
    return f"apple/ispane-{board}.afpp"

class ISPFWCollection(object):
    def __init__(self, source_path):
        self.fwfiles = []
        self.sources = {}
        self.ane_sources = {}
        self.load(source_path)

    def extract_isp(self, data):
        for offset in range(0, len(data), ISP_SETFILE_ALIGNMENT):
            hdrdata = data[offset:offset + 8*4]
            if len(hdrdata) < 8*4:
                break

            # search for valid header and magic constant at 4K boundary
            header = struct.unpack(">8L", hdrdata)
            if not isp_setfile_header_check(header): continue
            setfile = ISP_SETFILE_MAP.get(header[0], None)
            if not setfile:
                continue

            length = setfile.file_size or setfile.size
            if length > len(data) - offset:
                log.warning("isp-extract: Truncated sensor tuning, skipping %s", setfile.name)
                continue
            # Padding belongs to the firmware buffer, not to the next object
            # in the camera daemon. In particular, J700 has a short file.
            dat = data[offset:offset + length]
            dat += bytes(round_up(setfile.size, 64) - length)
            sensor_name = f"{setfile.sensor:x}_{setfile.name}"

            log.info(f"isp-extract: Found sensor {sensor_name} data at offset {offset:#x}")
            yield FWFile(f"apple/isp_{setfile.name}.dat", dat)

    def load(self, source_path):
        if os.path.isdir(source_path):
            paths = [os.path.join(source_path, directory, name)
                     for directory in ("", "usr/sbin", "usr/libexec")
                     for name in ("appleh13camerad", "appleh16camerad")]
        else:
            paths = [source_path]

        files = {}
        for bin_path in paths:
            if not os.path.isfile(bin_path):
                continue

            log.debug("Extracting firmware from camera daemon at %s", bin_path)
            with open(bin_path, "rb") as fd:
                data = fd.read()
            name = os.path.basename(bin_path)
            if name in self.sources and self.sources[name] != data:
                raise ValueError("Conflicting camera daemon inputs")
            self.sources[name] = data
            for fwf in self.extract_isp(data):
                if fwf.name in files and files[fwf.name] != fwf:
                    raise ValueError("Conflicting camera sensor tuning")
                files[fwf.name] = fwf

        # The daemons may contain overlapping sets. Count the distinct outputs
        # before adding camera network files, which are separate from tuning.
        if not self.sources:
            log.warning("Camera source missing. Could not check sensor tuning for this Mac.")
        elif len(files) < ISP_SETFILE_COUNT:
            log.warning(
                "The archive provided %d/%d known camera tuning files across all models. "
                "This count cannot tell whether this Mac's sensor needs a missing file.",
                len(files), ISP_SETFILE_COUNT,
            )

        if os.path.isdir(source_path):
            self._load_ane(source_path, files)

        self.fwfiles = sorted(files.items())

    def _load_ane(self, source_path, files):
        isp_dir = os.path.join(source_path, "isp")
        afpp_dir = os.path.join(isp_dir, "afpp")
        try:
            if not stat.S_ISDIR(os.lstat(isp_dir).st_mode):
                return
            if not stat.S_ISDIR(os.lstat(afpp_dir).st_mode):
                return
        except OSError:
            return

        for board in sorted(os.listdir(afpp_dir)):
            if is_macos_sidecar(board):
                continue
            if not ISP_ANE_BOARD_RE.match(board):
                log.warning("isp-ane: Skipping an invalid board directory.")
                continue
            board_dir = os.path.join(afpp_dir, board)
            try:
                if not stat.S_ISDIR(os.lstat(board_dir).st_mode):
                    continue
            except OSError:
                continue
            afpp_path = os.path.join(board_dir, ISP_ANE_FILENAME)
            try:
                st = os.lstat(afpp_path)
            except OSError:
                continue
            if not stat.S_ISREG(st.st_mode):
                log.warning("isp-ane: Skipping a non-regular file.")
                continue
            if st.st_size <= 0 or st.st_size > ISP_ANE_MAX_BYTES:
                log.warning("isp-ane: Skipping a file with invalid size %d", st.st_size)
                continue
            with open(afpp_path, "rb") as fd:
                data = fd.read(ISP_ANE_MAX_BYTES + 1)
            if not data or len(data) > ISP_ANE_MAX_BYTES:
                log.warning("isp-ane: Skipping a file with invalid length %d", len(data))
                continue
            fw_name = isp_ane_firmware_name(board)
            fwf = FWFile(fw_name, data)
            if fw_name in files and files[fw_name] != fwf:
                raise ValueError("Conflicting camera ANE network firmware")
            self.ane_sources[board] = data
            files[fw_name] = fwf
            log.info("isp-ane: Collected %s (%d bytes)", fw_name, len(data))

    def files(self):
        return self.fwfiles
